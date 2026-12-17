# Remote file operations for the two-panel SCP explorer: listing with size/date, mkdir, rename, delete.
# Each call is one ssh.exe process (Windows OpenSSH has no connection reuse). Start-* returns at once;
# the UI waits on .Process.HasExited with a pumped dispatcher frame, then calls Receive-*.

function New-SSHManagerRemoteListScript {
    param([string]$RemotePath = '~/')
    $requested = $RemotePath.Trim()
    if ([string]::IsNullOrWhiteSpace($requested)) { $requested = '~/' }
    if ($requested.Contains("`r") -or $requested.Contains("`n")) { throw 'Path remote tidak boleh mengandung baris baru.' }
    $body = @'
path=__PSM_PATH_LITERAL__
case "$path" in
  "~") path="$HOME" ;;
  "~/"*) path="$HOME/${path#??}" ;;
esac
if ! cd -- "$path" 2>/dev/null; then
  printf 'Folder remote tidak dapat dibuka: %s\n' "$path" >&2
  exit 21
fi
printf '__PSM_PATH__\t%s\n' "$PWD"
if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
  find . -mindepth 1 -maxdepth 1 -printf '__PSM_ITEM__\t%Y\t%s\t%T@\t%f\n' 2>/dev/null
else
  for item in ./* ./.[!.]* ./..?*; do
    if [ ! -e "$item" ] && [ ! -L "$item" ]; then continue; fi
    if [ -d "$item" ]; then kind=d; else kind=f; fi
    printf '__PSM_ITEM__\t%s\t-\t-\t%s\n' "$kind" "${item#./}"
  done
fi
'@
    return $body.Replace('__PSM_PATH_LITERAL__', (ConvertTo-SSHManagerPosixLiteral -Value $requested))
}

function ConvertFrom-SSHManagerRemoteList {
    param([AllowEmptyString()][string]$Output)
    $resolvedPath = ''
    $items = New-Object 'Collections.Generic.List[object]'
    foreach ($line in @($Output -split "`r?`n")) {
        if ($line.StartsWith("__PSM_PATH__`t", [StringComparison]::Ordinal)) { $resolvedPath = $line.Substring(13); continue }
        if (-not $line.StartsWith("__PSM_ITEM__`t", [StringComparison]::Ordinal)) { continue }
        $parts = @($line.Substring(13) -split "`t", 4)
        if ($parts.Count -ne 4 -or [string]::IsNullOrEmpty($parts[3])) { continue }
        $isDirectory = ($parts[0] -eq 'd')
        $size = [long]0
        # TryParse writes 0 on failure; the fallback listing sends '-' for unknown sizes.
        if (-not [long]::TryParse($parts[1], [ref]$size)) { $size = [long]-1 }
        $modified = $null
        $epoch = 0.0
        if ([double]::TryParse($parts[2], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$epoch)) {
            $modified = [DateTimeOffset]::FromUnixTimeMilliseconds([long]($epoch * 1000)).LocalDateTime
        }
        $items.Add([pscustomobject]@{
            Name        = $parts[3]
            IsDirectory = $isDirectory
            Size        = $(if ($isDirectory) { [long]-1 } else { $size })
            Modified    = $modified
        })
    }
    if ([string]::IsNullOrWhiteSpace($resolvedPath)) { throw 'Server tidak mengembalikan path folder remote yang valid.' }
    foreach ($item in $items) {
        $item | Add-Member -NotePropertyName FullPath -NotePropertyValue $(if ($resolvedPath -eq '/') { '/' + $item.Name } else { '{0}/{1}' -f $resolvedPath.TrimEnd('/'), $item.Name })
    }
    return [pscustomobject]@{
        Path  = $resolvedPath
        Items = @($items | Sort-Object -Property @{ Expression = 'IsDirectory'; Descending = $true }, Name)
    }
}

function Assert-SSHManagerRemoteTarget {
    param([string]$Path)
    # Operations only accept absolute paths taken from a listing; never the root or a bare home shortcut.
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.Contains("`n") -or $Path.Contains("`r")) { throw 'Path remote tidak valid.' }
    if (-not $Path.StartsWith('/') -or $Path.TrimEnd('/') -eq '' -or $Path -match '(^|/)\.\.?(/|$)') { throw ("Path remote ditolak: {0}" -f $Path) }
}

function New-SSHManagerRemoteOperationScript {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Mkdir', 'Rename', 'Delete', 'Copy', 'Move')][string]$Operation,
        [Parameter(Mandatory = $true)][string[]]$Path,
        [string]$NewPath = ''
    )
    foreach ($target in $Path) { Assert-SSHManagerRemoteTarget $target }
    $quoted = @($Path | ForEach-Object { ConvertTo-SSHManagerPosixLiteral -Value $_ })
    if ($Operation -in 'Copy', 'Move') {
        # NewPath = destination folder. Copy never overwrites: a clash becomes "name - copy[ (n)]" (before the extension
        # for files), like Explorer. Move refuses a clash and skips items already in that folder.
        Assert-SSHManagerRemoteTarget $NewPath
        $head = 'dest={0}; [ -d "$dest" ] || {{ printf ''Folder tujuan tidak ada: %s\n'' "$dest" >&2; exit 21; }}; for src in {1}; do src=${{src%/}}; name=${{src##*/}}; target="$dest/$name"; ' -f (ConvertTo-SSHManagerPosixLiteral -Value $NewPath.TrimEnd('/')), ($quoted -join ' ')
        if ($Operation -eq 'Move') {
            return $head + '[ "$src" = "$target" ] && continue; if [ -e "$target" ] || [ -L "$target" ]; then printf ''Nama sudah dipakai: %s\n'' "$target" >&2; exit 22; fi; mv -- "$src" "$target" || exit 23; done'
        }
        return $head + 'stem=$name; ext=; case $name in ?*.*) [ -d "$src" ] || { stem=${name%.*}; ext=.${name##*.}; } ;; esac; n=1; while [ -e "$target" ] || [ -L "$target" ]; do if [ $n -eq 1 ]; then target="$dest/$stem - copy$ext"; else target="$dest/$stem - copy ($n)$ext"; fi; n=$((n+1)); done; cp -R -- "$src" "$target" || exit 23; done'
    }
    switch ($Operation) {
        'Mkdir' { return ('mkdir -- {0}' -f $quoted[0]) }
        'Rename' {
            Assert-SSHManagerRemoteTarget $NewPath
            $destination = ConvertTo-SSHManagerPosixLiteral -Value $NewPath
            return ('if [ -e {1} ] || [ -L {1} ]; then printf ''Nama sudah dipakai: %s\n'' {1} >&2; exit 22; fi; mv -- {0} {1}' -f $quoted[0], $destination)
        }
        'Delete' { return ('rm -rf -- {0}' -f ($quoted -join ' ')) }
    }
}

function New-SSHManagerRemoteScriptStartInfo {
    param(
        [Parameter(Mandatory = $true)]$HostEntry,
        [Parameter(Mandatory = $true)]$Paths,
        [Parameter(Mandatory = $true)][string]$Script,
        [ValidateRange(3, 120)][int]$TimeoutSeconds = 30,
        [bool]$Compression = $false
    )
    $remoteCommand = 'sh -c ' + (ConvertTo-SSHManagerPosixLiteral -Value $Script)
    $startInfo = New-SSHManagerRemoteProcessStartInfo -HostEntry $HostEntry -Paths $Paths -RemoteCommand $remoteCommand -TimeoutSeconds $TimeoutSeconds
    if ($Compression) { $startInfo.Arguments = '-C ' + $startInfo.Arguments }
    return $startInfo
}

function Start-SSHManagerRemoteScript {
    param(
        [Parameter(Mandatory = $true)]$HostEntry,
        [Parameter(Mandatory = $true)]$Paths,
        [Parameter(Mandatory = $true)][string]$Script,
        [ValidateRange(3, 120)][int]$TimeoutSeconds = 30
    )
    $startInfo = New-SSHManagerRemoteScriptStartInfo -HostEntry $HostEntry -Paths $Paths -Script $Script -TimeoutSeconds $TimeoutSeconds
    $process = [Diagnostics.Process]::Start($startInfo)
    if ($null -eq $process) { throw 'Proses SSH gagal dimulai.' }
    return [pscustomobject]@{
        Process    = $process
        OutputTask = $process.StandardOutput.ReadToEndAsync()
        ErrorTask  = $process.StandardError.ReadToEndAsync()
    }
}

function Stop-SSHManagerRemoteScript {
    param($Job)
    if ($null -eq $Job -or $null -eq $Job.Process) { return }
    try { if (-not $Job.Process.HasExited) { $Job.Process.Kill(); [void]$Job.Process.WaitForExit(2000) } } catch {}
    $Job.Process.Dispose()
}

# ---- In-app transfer (no terminal): tar stream over one ssh connection, byte progress counted here ----

function New-SSHManagerTarTransferPlan {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Upload', 'Download')][string]$Direction,
        [Parameter(Mandatory = $true)][string]$LocalFolder,
        [Parameter(Mandatory = $true)][string]$RemoteFolder,
        [Parameter(Mandatory = $true)][string[]]$Names,
        [bool]$PreserveTimes = $true
    )
    # Names are single entries inside the source folder; './' keeps names starting with '-' away from option parsing.
    foreach ($name in $Names) {
        if ([string]::IsNullOrWhiteSpace($name) -or $name -in @('.', '..') -or $name.IndexOfAny([char[]]"/\`r`n") -ge 0) { throw ("Nama item tidak valid: {0}" -f $name) }
    }
    if ($RemoteFolder.Contains("`n") -or $RemoteFolder.Contains("`r") -or -not $RemoteFolder.StartsWith('/')) { throw ("Folder server tidak valid: {0}" -f $RemoteFolder) }
    $relative = @($Names | ForEach-Object { './' + $_ })
    $remoteFolderLiteral = ConvertTo-SSHManagerPosixLiteral -Value $RemoteFolder
    $keepTimes = if ($PreserveTimes) { '' } else { ' -m' }
    if ($Direction -eq 'Upload') {
        return [pscustomobject]@{
            TarArguments = [string[]](@('-cf', '-', '-C', $LocalFolder) + $relative)
            RemoteScript = ('cd -- {0} || exit 21; tar xf -{1}' -f $remoteFolderLiteral, $keepTimes)
        }
    }
    $remoteNames = (@($relative | ForEach-Object { ConvertTo-SSHManagerPosixLiteral -Value $_ }) -join ' ')
    # First stderr line carries the total size (KiB) so the popup can show a percentage.
    $script = 'cd -- {0} || exit 21; printf ''__PSM_TOTAL__\t%s\n'' "$(du -sk {1} 2>/dev/null | awk ''{{s+=$1}} END {{print s+0}}'')" >&2; tar cf - {1}' -f $remoteFolderLiteral, $remoteNames
    $localArguments = @('-xf', '-', '-C', $LocalFolder)
    if (-not $PreserveTimes) { $localArguments += '-m' }
    return [pscustomobject]@{ TarArguments = [string[]]$localArguments; RemoteScript = $script }
}

function Start-SSHManagerStreamTransfer {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Upload', 'Download')][string]$Direction,
        [Parameter(Mandatory = $true)][Diagnostics.ProcessStartInfo]$RemoteStartInfo,
        [Parameter(Mandatory = $true)][string[]]$TarArguments,
        [string]$TarPath = (Join-Path $env:SystemRoot 'System32\tar.exe'),
        [long]$TotalBytes = -1
    )
    if (-not (Test-Path -LiteralPath $TarPath -PathType Leaf)) { throw ("tar.exe tidak ditemukan: {0}" -f $TarPath) }
    $tarInfo = New-Object Diagnostics.ProcessStartInfo
    $tarInfo.FileName = $TarPath
    $tarInfo.Arguments = Join-WindowsCommandLine -Arguments $TarArguments
    $tarInfo.UseShellExecute = $false
    $tarInfo.CreateNoWindow = $true
    $tarInfo.RedirectStandardError = $true
    $tarInfo.RedirectStandardInput = ($Direction -eq 'Download')
    $tarInfo.RedirectStandardOutput = ($Direction -eq 'Upload')
    $RemoteStartInfo.RedirectStandardInput = $true
    $sync = [hashtable]::Synchronized(@{ Bytes = [long]0; Total = $TotalBytes; Done = $false; Cancel = $false; Error = ''; Remote = $null; Tar = $null; Started = [DateTime]::UtcNow })
    # .NET Framework opens a redirected stdin with Console.InputEncoding and AutoFlush, which writes a UTF-8 BOM
    # before any data when the console is UTF-8. Those 3 bytes corrupt the tar stream, so start with a BOM-less encoding.
    $originalInputEncoding = $null
    try { $originalInputEncoding = [Console]::InputEncoding; [Console]::InputEncoding = New-Object Text.UTF8Encoding $false } catch {}
    try {
        $sync.Remote = [Diagnostics.Process]::Start($RemoteStartInfo)
        $sync.Tar = [Diagnostics.Process]::Start($tarInfo)
    }
    catch { Stop-SSHManagerStreamTransfer $sync; throw }
    finally { if ($null -ne $originalInputEncoding) { try { [Console]::InputEncoding = $originalInputEncoding } catch {} } }
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({
        param($sync, $upload)
        $errors = New-Object 'Collections.Generic.List[string]'
        try {
            $remote = $sync.Remote
            $tar = $sync.Tar
            $tarError = $tar.StandardError.ReadToEndAsync()
            if ($upload) {
                $source = $tar.StandardOutput.BaseStream; $target = $remote.StandardInput.BaseStream
                $remoteError = $remote.StandardError.ReadToEndAsync()
            }
            else {
                $remote.StandardInput.Close()
                $first = $remote.StandardError.ReadLine()
                $prefix = "__PSM_TOTAL__`t"
                $leading = ''
                if ($null -ne $first -and $first.StartsWith($prefix)) { $kib = [long]0; if ([long]::TryParse($first.Substring($prefix.Length), [ref]$kib) -and $kib -gt 0) { $sync.Total = $kib * 1024 } }
                elseif ($null -ne $first) { $leading = $first + "`n" }
                $remoteError = $remote.StandardError.ReadToEndAsync()
                $source = $remote.StandardOutput.BaseStream; $target = $tar.StandardInput.BaseStream
            }
            $buffer = New-Object byte[] 262144
            try {
                while (-not $sync.Cancel) {
                    $read = $source.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $target.Write($buffer, 0, $read)
                    $sync.Bytes += $read
                }
            }
            catch { if (-not $sync.Cancel) { $errors.Add($_.Exception.Message) } }
            finally { try { $target.Close() } catch {} }
            [void]$remote.WaitForExit(); [void]$tar.WaitForExit()
            if (-not $sync.Cancel) {
                $remoteText = ''
                if (-not $upload) { $remoteText = $leading }
                $remoteText = ($remoteText + $remoteError.Result).Trim()
                if ($remote.ExitCode -ne 0) { $errors.Insert(0, $(if ($remoteText) { $remoteText } else { "SSH berhenti dengan exit code $($remote.ExitCode)." })) }
                if ($tar.ExitCode -ne 0) { $errors.Add(('tar lokal: {0}' -f $(if ($tarError.Result.Trim()) { $tarError.Result.Trim() } else { "exit code $($tar.ExitCode)" }))) }
            }
        }
        catch { $errors.Add($_.Exception.Message) }
        finally {
            $sync.Error = ($errors | Select-Object -Unique) -join "`n"
            $sync.Done = $true
        }
    }).AddArgument($sync).AddArgument($Direction -eq 'Upload')
    $sync.Worker = $worker
    $sync.Handle = $worker.BeginInvoke()
    return $sync
}

function Stop-SSHManagerStreamTransfer {
    param($Transfer)
    if ($null -eq $Transfer) { return }
    $Transfer.Cancel = $true
    # Killing both trees closes the pipes and unblocks the worker's Read/Write (a child such as askpass could hold a pipe open).
    foreach ($process in @($Transfer.Remote, $Transfer.Tar)) { if ($null -ne $process) { Stop-SSHManagerProcessTree -Process $process } }
}

function Complete-SSHManagerStreamTransfer {
    param([Parameter(Mandatory = $true)]$Transfer)
    try { [void]$Transfer.Worker.EndInvoke($Transfer.Handle) } catch {}
    finally {
        $Transfer.Worker.Dispose()
        foreach ($process in @($Transfer.Remote, $Transfer.Tar)) { if ($null -ne $process) { $process.Dispose() } }
    }
    if ($Transfer.Cancel) { return $false }
    if ($Transfer.Error) { throw $Transfer.Error }
    return $true
}

function Receive-SSHManagerRemoteScript {
    param([Parameter(Mandatory = $true)]$Job)
    try {
        [void]$Job.Process.WaitForExit()
        $output = $Job.OutputTask.Result
        $errorOutput = $Job.ErrorTask.Result
        $exitCode = $Job.Process.ExitCode
    }
    finally { $Job.Process.Dispose() }
    if ($exitCode -ne 0) {
        $message = ([string]$errorOutput).Trim()
        if ([string]::IsNullOrWhiteSpace($message)) { $message = "SSH berhenti dengan exit code $exitCode." }
        if ($exitCode -eq 255) { $message += ' Koneksi SSH terputus saat dibuka; server atau firewall mungkin membatasi koneksi baru yang terlalu rapat.' }
        throw $message
    }
    return [string]$output
}
