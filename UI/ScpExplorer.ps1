# Two-panel SCP explorer (WinSCP style): local folder on the left, server folder on the right.
# Listing/mkdir/rename/delete on the server are one ssh.exe call each and never block the UI thread
# (Wait-WorkspaceCondition pumps the dispatcher). Transfers run in-app: a tar stream over one ssh connection
# with a progress popup (Start-SSHManagerStreamTransfer); only "Batch multi-node" still uses Windows Terminal.
# Handlers are plain scriptblocks (no GetNewClosure): the feature DispatcherFrame keeps this scope alive (DEC-006).

$script:ScpExplorerMemory = @{ LocalPath = ''; HostId = ''; RemotePaths = @{} }

function Format-ScpExplorerSize {
    param([long]$Size)
    if ($Size -lt 0) { return '' }
    if ($Size -lt 1024) { return ('{0} B' -f $Size) }
    $units = @('KB', 'MB', 'GB', 'TB')
    $value = [double]$Size
    foreach ($unit in $units) {
        $value = $value / 1024
        if ($value -lt 1024 -or $unit -eq 'TB') { return ('{0:0.#} {1}' -f $value, $unit) }
    }
}

function New-ScpExplorerRow {
    param([string]$Name, [string]$FullPath, [bool]$IsDirectory, [long]$Size = -1, $Modified = $null, [bool]$IsParent = $false)
    return [pscustomobject]@{
        Name         = $Name
        FullPath     = $FullPath
        IsDirectory  = $IsDirectory
        IsParent     = $IsParent
        Size         = $Size
        Modified     = $Modified
        SizeText     = $(if ($IsDirectory) { '' } else { Format-ScpExplorerSize $Size })
        ModifiedText = $(if ($null -ne $Modified) { ([datetime]$Modified).ToString('yyyy-MM-dd HH:mm') } else { '' })
        Icon         = $(if ($IsParent) { [string][char]0xE74A } elseif ($IsDirectory) { [string][char]0xE8B7 } else { [string][char]0xE8A5 })
        IconBrush    = $(if ($IsDirectory) { '#F5C451' } else { '#91A5BF' })
        # Parent first, then folders, then files (DataGrid sorts by this column's SortMemberPath).
        SortKey      = $(if ($IsParent) { '0' } elseif ($IsDirectory) { '1' + $Name } else { '2' + $Name })
    }
}

function Get-ScpExplorerRemoteParent {
    param([string]$Path)
    $trimmed = $Path.TrimEnd('/')
    if ([string]::IsNullOrEmpty($trimmed)) { return '/' }
    $index = $trimmed.LastIndexOf('/')
    if ($index -le 0) { return '/' }
    return $trimmed.Substring(0, $index)
}

function Join-ScpExplorerRemotePath {
    param([string]$Folder, [string]$Name)
    if ($Folder -eq '/') { return '/' + $Name }
    return '{0}/{1}' -f $Folder.TrimEnd('/'), $Name
}

function Get-ScpExplorerLocalRows {
    param([Parameter(Mandatory = $true)][string]$Path)
    $directory = New-Object IO.DirectoryInfo $Path
    if (-not $directory.Exists) { throw ("Folder lokal tidak ditemukan: {0}" -f $Path) }
    $rows = New-Object 'Collections.Generic.List[object]'
    if ($null -ne $directory.Parent) { $rows.Add((New-ScpExplorerRow -Name '..' -FullPath $directory.Parent.FullName -IsDirectory $true -IsParent $true)) }
    foreach ($entry in $directory.EnumerateFileSystemInfos()) {
        # Hidden/system entries are skipped like WinSCP's default local view.
        if ($entry.Attributes -band ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)) { continue }
        $isDirectory = [bool]($entry.Attributes -band [IO.FileAttributes]::Directory)
        $size = if ($isDirectory) { [long]-1 } else { [long]$entry.Length }
        $rows.Add((New-ScpExplorerRow -Name $entry.Name -FullPath $entry.FullName -IsDirectory $isDirectory -Size $size -Modified $entry.LastWriteTime))
    }
    return [pscustomobject]@{ Path = $directory.FullName; Rows = @($rows | Sort-Object SortKey) }
}

function Get-ScpExplorerRemoteRows {
    param([Parameter(Mandatory = $true)]$Listing)
    $rows = New-Object 'Collections.Generic.List[object]'
    if ($Listing.Path -ne '/') { $rows.Add((New-ScpExplorerRow -Name '..' -FullPath (Get-ScpExplorerRemoteParent $Listing.Path) -IsDirectory $true -IsParent $true)) }
    foreach ($item in @($Listing.Items)) {
        $rows.Add((New-ScpExplorerRow -Name $item.Name -FullPath $item.FullPath -IsDirectory ([bool]$item.IsDirectory) -Size ([long]$item.Size) -Modified $item.Modified))
    }
    return @($rows | Sort-Object SortKey)
}

function Read-ScpExplorerName {
    param([string]$Title, [string]$Prompt, [string]$Initial = '')
    $dialog = Read-XamlWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="420" SizeToContent="Height" WindowStartupLocation="CenterOwner" ResizeMode="NoResize" ShowInTaskbar="False" Background="#0B1220" Foreground="#E5E7EB">
 <StackPanel Margin="18">
  <TextBlock x:Name="PromptText" Margin="0,0,0,8"/>
  <TextBox x:Name="NameBox"/>
  <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
   <Button x:Name="OkButton" Content="OK" IsDefault="True" MinWidth="80" Margin="0,0,8,0"/>
   <Button Content="Batal" IsCancel="True" MinWidth="80"/>
  </StackPanel>
 </StackPanel>
</Window>
'@
    $dialog.Title = $Title
    $dialog.Owner = $script:MainWindow
    (Get-NamedControl $dialog 'PromptText').Text = $Prompt
    $box = Get-NamedControl $dialog 'NameBox'
    $box.Text = $Initial
    (Get-NamedControl $dialog 'OkButton').Add_Click({ $dialog.DialogResult = $true })
    $dialog.Add_ContentRendered({ $box.Focus() | Out-Null; $box.SelectAll() })
    if (-not $dialog.ShowDialog()) { return $null }
    $name = $box.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($name)) { return $null }
    if ($name -in @('.', '..') -or $name.IndexOfAny([char[]]'/\:*?"<>|') -ge 0 -or $name.IndexOfAny([char[]]"`r`n") -ge 0) {
        throw ("Nama tidak valid: {0}" -f $name)
    }
    return $name
}

function New-ScpTransferPopup {
    param([string]$Title, [string]$Detail)
    $popup = Read-XamlWindow @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="460" SizeToContent="Height" WindowStartupLocation="CenterOwner" ResizeMode="NoResize" ShowInTaskbar="False" Background="#0B1220" Foreground="#E5E7EB">
 <StackPanel Margin="18">
  <TextBlock x:Name="DetailText" TextTrimming="CharacterEllipsis" Margin="0,0,0,10"/>
  <ProgressBar x:Name="Bar" Height="16" Minimum="0" Maximum="100"/>
  <TextBlock x:Name="ProgressText" Foreground="#91A5BF" Margin="0,8,0,0"/>
  <Button x:Name="CancelButton" Content="Batal" HorizontalAlignment="Right" MinWidth="90" Margin="0,14,0,0"/>
 </StackPanel>
</Window>
'@
    $popup.Title = $Title
    if ($script:MainWindow -is [Windows.Window] -and $script:MainWindow.IsVisible) { $popup.Owner = $script:MainWindow }
    (Get-NamedControl $popup 'DetailText').Text = $Detail
    return [pscustomobject]@{
        Window       = $popup
        Bar          = Get-NamedControl $popup 'Bar'
        ProgressText = Get-NamedControl $popup 'ProgressText'
        CancelButton = Get-NamedControl $popup 'CancelButton'
    }
}

function Update-ScpTransferPopup {
    param([Parameter(Mandatory = $true)]$Popup, [Parameter(Mandatory = $true)]$Transfer)
    $bytes = [long]$Transfer.Bytes
    $total = [long]$Transfer.Total
    $seconds = [Math]::Max(0.5, ([DateTime]::UtcNow - $Transfer.Started).TotalSeconds)
    $speed = '{0}/s' -f (Format-ScpExplorerSize ([long]($bytes / $seconds)))
    if ($total -gt 0) {
        # tar headers make the stream a little larger than the files; hold at 99 until the processes finish.
        $Popup.Bar.IsIndeterminate = $false
        $Popup.Bar.Value = [Math]::Min(99, [Math]::Floor($bytes * 100.0 / $total))
        $Popup.ProgressText.Text = '{0:0}%  |  {1} dari {2}  |  {3}' -f $Popup.Bar.Value, (Format-ScpExplorerSize $bytes), (Format-ScpExplorerSize $total), $speed
    }
    else {
        $Popup.Bar.IsIndeterminate = $true
        $Popup.ProgressText.Text = '{0}  |  {1}' -f (Format-ScpExplorerSize $bytes), $speed
    }
}

function Get-ScpExplorerLocalSize {
    param([string[]]$Paths)
    # shortcut: walks folders on the UI thread before the upload starts; fine for normal trees, slow for millions of files.
    $total = [long]0
    foreach ($path in $Paths) {
        $item = Get-Item -LiteralPath $path -Force
        if ($item.PSIsContainer) { foreach ($file in @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue)) { $total += $file.Length } }
        else { $total += $item.Length }
    }
    return $total
}

function Copy-ScpExplorerLocalItems {
    # Same rules as the remote Copy/Move script: copy never overwrites ("name - copy (n).ext"), move refuses a clash.
    param([string[]]$Paths, [string]$Destination, [switch]$Move)
    foreach ($path in $Paths) {
        $source = $path.TrimEnd('\')
        $name = [IO.Path]::GetFileName($source)
        $target = Join-Path $Destination $name
        if ($Move) {
            if ($target -eq $source) { continue }
            if (Test-Path -LiteralPath $target) { throw ('Nama sudah dipakai: {0}' -f $target) }
            Move-Item -LiteralPath $source -Destination $target -ErrorAction Stop
            continue
        }
        $isDir = Test-Path -LiteralPath $source -PathType Container
        if ($isDir -and ($Destination.TrimEnd('\') + '\').StartsWith($source + '\', [StringComparison]::OrdinalIgnoreCase)) { throw ('Folder tidak bisa disalin ke dalam dirinya sendiri: {0}' -f $source) }
        $stem = if ($isDir) { $name } else { [IO.Path]::GetFileNameWithoutExtension($name) }
        $ext = if ($isDir) { '' } else { [IO.Path]::GetExtension($name) }
        for ($n = 1; Test-Path -LiteralPath $target; $n++) {
            $target = Join-Path $Destination ('{0} - copy{1}{2}' -f $stem, $(if ($n -gt 1) { " ($n)" } else { '' }), $ext)
        }
        Copy-Item -LiteralPath $source -Destination $target -Recurse -Force -ErrorAction Stop
    }
}

function Show-ScpExplorer {
    $view = $null
    $refreshTimer = $null
    try {
        $sshHosts = @($script:Config.Hosts | Where-Object { Test-SSHManagerSshEnabled $_ } | Sort-Object Name)
        $view = Read-WorkspaceView (Get-Content -LiteralPath (Join-Path $script:ApplicationRoot 'UI\ScpExplorer.xaml') -Raw -Encoding UTF8)
        $c = @{}
        foreach ($name in @('BatchButton', 'ActivityButton', 'LocalDriveCombo', 'LocalPathBox', 'LocalGoButton', 'LocalUpButton', 'LocalHomeButton', 'LocalRefreshButton', 'LocalNewFolderButton', 'LocalRenameButton', 'LocalDeleteButton', 'LocalStatusText', 'LocalGrid', 'UploadButton', 'DownloadButton', 'NodeCombo', 'RemotePathBox', 'RemoteGoButton', 'RemoteUpButton', 'RemoteHomeButton', 'RemoteRefreshButton', 'RemoteNewFolderButton', 'RemoteRenameButton', 'RemoteDeleteButton', 'RemoteStatusText', 'RemoteGrid', 'PreserveBox', 'CompressionBox')) {
            $c[$name] = Get-NamedControl $view $name
        }
        $state = [pscustomobject]@{ LocalPath = ''; RemotePath = ''; HostEntry = $null; Busy = $false; DragStart = $null; ChangingNode = $false; InitialLoad = $false; SyncingDrive = $false; Clipboard = $null }

        $showError = {
            param([string]$Summary, $ErrorRecord)
            $hostName = if ($state.HostEntry) { [string]$state.HostEntry.HostName } else { '' }
            Show-AppError -Summary $Summary -Detail $ErrorRecord.Exception.Message -Component 'SCP' -Action 'Explorer' -HostName $hostName -ErrorRecord $ErrorRecord
        }
        $selectedRows = {
            param($Grid)
            return @($Grid.SelectedItems | Where-Object { $null -ne $_ -and -not $_.IsParent })
        }

        # ---- Local panel ----
        $loadLocal = {
            param([string]$Path)
            try {
                $result = Get-ScpExplorerLocalRows -Path ([Environment]::ExpandEnvironmentVariables($Path.Trim()))
                $state.LocalPath = $result.Path
                $script:ScpExplorerMemory.LocalPath = $result.Path
                $c.LocalPathBox.Text = $result.Path
                $state.SyncingDrive = $true
                $c.LocalDriveCombo.SelectedItem = [IO.Path]::GetPathRoot($result.Path)
                $state.SyncingDrive = $false
                $c.LocalGrid.ItemsSource = @($result.Rows)
                $c.LocalStatusText.Text = ('{0} item' -f @($result.Rows | Where-Object { -not $_.IsParent }).Count)
            }
            catch {
                $c.LocalPathBox.Text = $state.LocalPath
                & $showError 'Folder lokal tidak dapat dibuka.' $_
            }
        }

        # ---- Remote panel ----
        $runRemote = {
            param([string]$ScriptText, [string]$Activity, [int]$Attempts = 1)
            if ($null -eq $state.HostEntry) { throw 'Pilih node server terlebih dahulu.' }
            $timeout = [Math]::Min(120, [Math]::Max(10, [int]$script:Config.App.ConnectTimeoutSeconds))
            for ($attempt = 1; ; $attempt++) {
                $c.RemoteStatusText.Text = $(if ($attempt -gt 1) { '{0} (mencoba lagi {1}/{2})' -f $Activity, $attempt, $Attempts } else { $Activity })
                $job = Start-SSHManagerRemoteScript -HostEntry $state.HostEntry -Paths $script:Paths -Script $ScriptText -TimeoutSeconds $timeout
                try { Wait-WorkspaceCondition -TimeoutSeconds ($timeout + 10) -Until { $job.Process.HasExited }.GetNewClosure() }
                catch { Stop-SSHManagerRemoteScript $job; throw }
                try { return Receive-SSHManagerRemoteScript -Job $job }
                catch {
                    # Exit 255 = ssh itself failed (connection dropped/refused during setup, e.g. sshd MaxStartups or a
                    # firewall limiting new connections). Only read-only calls pass Attempts > 1, so a retry is safe.
                    if ($attempt -ge $Attempts -or $_.Exception.Message -notmatch 'exit code 255|kex_exchange|Connection (reset|closed|timed out)') { throw }
                    $pause = [Diagnostics.Stopwatch]::StartNew()
                    Wait-WorkspaceCondition -Until { $pause.ElapsedMilliseconds -ge 1500 }.GetNewClosure()
                }
            }
        }
        $loadRemote = {
            param([string]$Path)
            if ($null -eq $state.HostEntry) { return }
            $state.Busy = $true
            try {
                $output = & $runRemote (New-SSHManagerRemoteListScript -RemotePath $Path) ('Membaca {0}...' -f $Path) 3
                $listing = ConvertFrom-SSHManagerRemoteList -Output $output
                $state.RemotePath = $listing.Path
                $script:ScpExplorerMemory.RemotePaths[[string]$state.HostEntry.Id] = $listing.Path
                $c.RemotePathBox.Text = $listing.Path
                $rows = @(Get-ScpExplorerRemoteRows -Listing $listing)
                $c.RemoteGrid.ItemsSource = $rows
                $c.RemoteStatusText.Text = ('{0} item  |  {1}@{2}:{3}' -f @($listing.Items).Count, $state.HostEntry.Username, $state.HostEntry.HostName, $state.HostEntry.Port)
            }
            catch {
                $c.RemotePathBox.Text = $state.RemotePath
                $c.RemoteStatusText.Text = 'Gagal membaca folder server.'
                & $showError 'Folder server tidak dapat dibuka.' $_
            }
            finally { $state.Busy = $false }
        }
        $remoteOperation = {
            param([string]$ScriptText, [string]$Activity, [string]$Summary)
            $state.Busy = $true
            try { [void](& $runRemote $ScriptText $Activity) }
            catch { & $showError $Summary $_; return }
            finally { $state.Busy = $false }
            & $loadRemote $state.RemotePath
        }
        $selectNode = {
            param($HostEntry)
            $state.HostEntry = $HostEntry
            $state.RemotePath = ''
            $c.RemoteGrid.ItemsSource = @()
            if ($null -eq $HostEntry) { $c.RemoteStatusText.Text = 'Belum ada host SSH. Tambahkan host di Connections.'; return }
            $script:ScpExplorerMemory.HostId = [string]$HostEntry.Id
            try { Ensure-SSHManagerVpnForHost -HostEntry $HostEntry }
            catch { & $showError 'VPN untuk host ini belum tersambung.' $_; return }
            $remembered = [string]$script:ScpExplorerMemory.RemotePaths[[string]$HostEntry.Id]
            & $loadRemote $(if ($remembered) { $remembered } else { '~/' })
        }

        # ---- Transfers ----
        # In-app transfer: one ssh connection carrying a tar stream, progress popup, no terminal window.
        $updatePopup = ${function:Update-ScpTransferPopup}
        $stopTransfer = ${function:Stop-SSHManagerStreamTransfer}
        $startTransfer = {
            param([ValidateSet('Upload', 'Download')][string]$Direction, [string]$LocalFolder, [string]$RemoteFolder, [string[]]$Names)
            if ($null -eq $state.HostEntry) { Show-Warning 'Pilih node server terlebih dahulu.'; return }
            if (@($Names).Count -eq 0) { Show-Warning ('Pilih file atau folder di panel {0} terlebih dahulu.' -f $(if ($Direction -eq 'Upload') { 'kiri' } else { 'kanan' })); return }
            if ([string]::IsNullOrWhiteSpace($state.LocalPath) -or [string]::IsNullOrWhiteSpace($state.RemotePath)) { Show-Warning 'Buka folder lokal dan folder server terlebih dahulu.'; return }
            $run = @{ Transfer = $null; Popup = $null; Finished = $false }
            # GetNewClosure only captures variables of this scope, so copy the function references in here.
            $updatePopup = $updatePopup
            $stopTransfer = $stopTransfer
            $outcome = $false
            $state.Busy = $true
            try {
                Ensure-SSHManagerVpnForHost -HostEntry $state.HostEntry
                $plan = New-SSHManagerTarTransferPlan -Direction $Direction -LocalFolder $LocalFolder -RemoteFolder $RemoteFolder -Names $Names -PreserveTimes ([bool]$c.PreserveBox.IsChecked)
                $total = if ($Direction -eq 'Upload') { Get-ScpExplorerLocalSize -Paths @($Names | ForEach-Object { Join-Path $LocalFolder $_ }) } else { [long]-1 }
                $timeout = [Math]::Min(120, [Math]::Max(10, [int]$script:Config.App.ConnectTimeoutSeconds))
                $startInfo = New-SSHManagerRemoteScriptStartInfo -HostEntry $state.HostEntry -Paths $script:Paths -Script $plan.RemoteScript -TimeoutSeconds $timeout -Compression ([bool]$c.CompressionBox.IsChecked)
                $label = if (@($Names).Count -eq 1) { $Names[0] } else { '{0} item' -f @($Names).Count }
                $detail = if ($Direction -eq 'Upload') { '{0}  ->  {1}:{2}' -f $label, $state.HostEntry.Name, $RemoteFolder } else { '{0}:{1}/{2}  ->  {3}' -f $state.HostEntry.Name, $RemoteFolder.TrimEnd('/'), $label, $LocalFolder }
                $run.Popup = New-ScpTransferPopup -Title $(if ($Direction -eq 'Upload') { 'Upload' } else { 'Download' }) -Detail $detail
                $run.Transfer = Start-SSHManagerStreamTransfer -Direction $Direction -RemoteStartInfo $startInfo -TarArguments $plan.TarArguments -TotalBytes $total
                $run.Popup.CancelButton.Add_Click({ $run.Popup.CancelButton.IsEnabled = $false; & $stopTransfer $run.Transfer }.GetNewClosure())
                # Closing the popup while running means cancel; it closes itself once the transfer has ended.
                $run.Popup.Window.Add_Closing({ param($sender, $e) if (-not $run.Finished) { $e.Cancel = $true; & $stopTransfer $run.Transfer } }.GetNewClosure())
                $run.Popup.Window.Show()
                Wait-WorkspaceCondition -Until { $run.Transfer.Done }.GetNewClosure() -OnTick { & $updatePopup $run.Popup $run.Transfer }.GetNewClosure() -IntervalMilliseconds 200
                $outcome = Complete-SSHManagerStreamTransfer $run.Transfer
                $state.HostEntry | Add-Member -NotePropertyName LastConnectedAt -NotePropertyValue (Get-Date).ToString('o') -Force
                Save-CurrentConfig
                if ($outcome) { Set-Status ('{0} selesai: {1} ({2}).' -f $Direction, $label, (Format-ScpExplorerSize ([long]$run.Transfer.Bytes))) '#22C55E' }
                else { Set-Status ('{0} dibatalkan: {1}. File yang sudah terkirim sebagian bisa tertinggal di tujuan.' -f $Direction, $label) '#F59E0B' }
            }
            catch {
                if ($null -ne $run.Transfer -and -not $run.Transfer.Done) { & $stopTransfer $run.Transfer }
                & $showError ('{0} gagal.' -f $Direction) $_
            }
            finally {
                $state.Busy = $false
                $run.Finished = $true
                if ($null -ne $run.Popup) { $run.Popup.Window.Close() }
            }
            if ($null -ne $run.Transfer) { if ($Direction -eq 'Upload') { & $loadRemote $state.RemotePath } else { & $loadLocal $state.LocalPath } }
        }
        $uploadPaths = {
            param([string[]]$Paths)
            if (@($Paths | Where-Object { $_ }).Count -eq 0) { & $startTransfer 'Upload' $state.LocalPath $state.RemotePath @(); return }
            # tar works on names inside one folder; drops from Explorer can mix folders, so send one stream per parent.
            foreach ($group in @($Paths | Where-Object { $_ } | Group-Object { [IO.Path]::GetDirectoryName($_.TrimEnd('\')) })) {
                & $startTransfer 'Upload' $group.Name $state.RemotePath ([string[]]@($group.Group | ForEach-Object { [IO.Path]::GetFileName($_.TrimEnd('\')) }))
            }
        }
        $downloadRows = {
            param($Rows)
            & $startTransfer 'Download' $state.LocalPath $state.RemotePath ([string[]]@($Rows | ForEach-Object { $_.Name }))
        }
        # One-shot timer for the first server listing once the page is mounted.
        $refreshTimer = New-Object Windows.Threading.DispatcherTimer
        $refreshTimer.Interval = [TimeSpan]::FromMilliseconds(150)
        $refreshTimer.Add_Tick({
            $refreshTimer.Stop()
            if ($state.InitialLoad) {
                $state.InitialLoad = $false
                if ($state.HostEntry -and -not $state.RemotePath) { & $selectNode $state.HostEntry }
            }
        })

        # ---- Local actions ----
        $localNewFolder = {
            try {
                $name = Read-ScpExplorerName -Title 'Folder baru' -Prompt ('Folder baru di {0}' -f $state.LocalPath)
                if ($null -eq $name) { return }
                [void][IO.Directory]::CreateDirectory((Join-Path $state.LocalPath $name))
                & $loadLocal $state.LocalPath
            }
            catch { & $showError 'Folder lokal tidak dapat dibuat.' $_ }
        }
        $localRename = {
            $row = @(& $selectedRows $c.LocalGrid) | Select-Object -First 1
            if ($null -eq $row) { return }
            try {
                $name = Read-ScpExplorerName -Title 'Rename' -Prompt ('Nama baru untuk {0}' -f $row.Name) -Initial $row.Name
                if ($null -eq $name -or $name -ceq $row.Name) { return }
                Rename-Item -LiteralPath $row.FullPath -NewName $name -ErrorAction Stop
                & $loadLocal $state.LocalPath
            }
            catch { & $showError 'Item lokal tidak dapat di-rename.' $_ }
        }
        $localDelete = {
            $rows = @(& $selectedRows $c.LocalGrid)
            if ($rows.Count -eq 0) { return }
            $names = (@($rows | Select-Object -First 10 | ForEach-Object { $_.Name }) -join "`n")
            if (-not (Confirm-Action ("Pindahkan {0} item ke Recycle Bin?`n`n{1}" -f $rows.Count, $names) 'Hapus lokal')) { return }
            try {
                Add-Type -AssemblyName Microsoft.VisualBasic
                foreach ($row in $rows) {
                    # Recycle Bin, not a permanent delete: a misclick on the local side stays recoverable.
                    if ($row.IsDirectory) { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($row.FullPath, 'OnlyErrorDialogs', 'SendToRecycleBin') }
                    else { [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($row.FullPath, 'OnlyErrorDialogs', 'SendToRecycleBin') }
                }
            }
            catch { & $showError 'Item lokal tidak dapat dihapus.' $_ }
            & $loadLocal $state.LocalPath
        }
        $localOpen = {
            param($Row)
            if ($null -eq $Row) { return }
            if ($Row.IsDirectory) { & $loadLocal $Row.FullPath; return }
            try { Start-Process -FilePath $Row.FullPath } catch { & $showError 'File tidak dapat dibuka.' $_ }
        }

        # ---- Remote actions ----
        $remoteNewFolder = {
            if ($null -eq $state.HostEntry -or -not $state.RemotePath) { return }
            try { $name = Read-ScpExplorerName -Title 'Folder baru' -Prompt ('Folder baru di {0}' -f $state.RemotePath) } catch { & $showError 'Nama folder tidak valid.' $_; return }
            if ($null -eq $name) { return }
            $target = Join-ScpExplorerRemotePath $state.RemotePath $name
            & $remoteOperation (New-SSHManagerRemoteOperationScript -Operation Mkdir -Path $target) ('Membuat {0}...' -f $target) 'Folder server tidak dapat dibuat.'
        }
        $remoteRename = {
            $row = @(& $selectedRows $c.RemoteGrid) | Select-Object -First 1
            if ($null -eq $row) { return }
            try { $name = Read-ScpExplorerName -Title 'Rename' -Prompt ('Nama baru untuk {0}' -f $row.Name) -Initial $row.Name } catch { & $showError 'Nama tidak valid.' $_; return }
            if ($null -eq $name -or $name -ceq $row.Name) { return }
            $target = Join-ScpExplorerRemotePath (Get-ScpExplorerRemoteParent $row.FullPath) $name
            & $remoteOperation (New-SSHManagerRemoteOperationScript -Operation Rename -Path $row.FullPath -NewPath $target) ('Rename {0}...' -f $row.Name) 'Item server tidak dapat di-rename.'
        }
        $remoteDelete = {
            $rows = @(& $selectedRows $c.RemoteGrid)
            if ($rows.Count -eq 0) { return }
            $names = (@($rows | Select-Object -First 10 | ForEach-Object { $_.Name }) -join "`n")
            if (-not (Confirm-Action ("Hapus PERMANEN {0} item di {1}?`nFolder dihapus beserta seluruh isinya.`n`n{2}" -f $rows.Count, $state.HostEntry.Name, $names) 'Hapus di server')) { return }
            try { $scriptText = New-SSHManagerRemoteOperationScript -Operation Delete -Path ([string[]]@($rows | ForEach-Object { $_.FullPath })) }
            catch { & $showError 'Item server tidak dapat dihapus.' $_; return }
            & $remoteOperation $scriptText ('Menghapus {0} item...' -f $rows.Count) 'Item server tidak dapat dihapus.'
        }

        # ---- Copy / cut / paste (Ctrl+C / Ctrl+X / Ctrl+V or right-click) ----
        # Paste goes into the folder the panel shows. Same panel = copy/move there; other panel = upload/download.
        $clipboardAction = {
            param([string]$Action, [bool]$IsLocal)
            if ($Action -ne 'Paste') {
                $rows = @(& $selectedRows $(if ($IsLocal) { $c.LocalGrid } else { $c.RemoteGrid }))
                if ($rows.Count -eq 0) { return }
                $state.Clipboard = [pscustomobject]@{ IsLocal = $IsLocal; Move = ($Action -eq 'Cut'); Paths = [string[]]@($rows | ForEach-Object { $_.FullPath }); HostId = $(if ($state.HostEntry) { [string]$state.HostEntry.Id } else { '' }) }
                Set-Status ('{0} item di-{1}. Buka folder tujuan lalu Ctrl+V.' -f $rows.Count, $Action.ToLowerInvariant()) '#38BDF8'
                return
            }
            $clip = $state.Clipboard
            if ($null -eq $clip -or $state.Busy) { return }
            $paths = $clip.Paths
            $remoteMatches = ($clip.IsLocal -or ($null -ne $state.HostEntry -and [string]$state.HostEntry.Id -eq $clip.HostId))
            if (-not $remoteMatches) { Show-Warning 'Item yang di-copy berasal dari node lain. Pilih node itu dulu.'; return }
            if ($clip.IsLocal -ne $IsLocal) {
                # Across panels a paste is a transfer and the source stays, also after Cut.
                if ($IsLocal) {
                    foreach ($group in @($paths | Group-Object { Get-ScpExplorerRemoteParent $_ })) { & $startTransfer 'Download' $state.LocalPath $group.Name ([string[]]@($group.Group | ForEach-Object { $_.TrimEnd('/') -replace '^.*/', '' })) }
                }
                else { & $uploadPaths $paths }
                return
            }
            if ($IsLocal) {
                try { Copy-ScpExplorerLocalItems -Paths $paths -Destination $state.LocalPath -Move:$clip.Move }
                catch { & $showError 'Paste lokal gagal.' $_ }
                & $loadLocal $state.LocalPath
            }
            else {
                if (-not $state.RemotePath) { return }
                try { $scriptText = New-SSHManagerRemoteOperationScript -Operation $(if ($clip.Move) { 'Move' } else { 'Copy' }) -Path $paths -NewPath $state.RemotePath }
                catch { & $showError 'Paste di server gagal.' $_; return }
                & $remoteOperation $scriptText ('Paste {0} item ke {1}...' -f @($paths).Count, $state.RemotePath) 'Paste di server gagal.'
            }
            # Moved items are no longer at the source, so the clipboard is spent.
            if ($clip.Move) { $state.Clipboard = $null }
        }

        # ---- Wiring ----
        $c.LocalGoButton.Add_Click({ & $loadLocal $c.LocalPathBox.Text })
        $c.LocalUpButton.Add_Click({ $parent = [IO.Directory]::GetParent($state.LocalPath); if ($parent) { & $loadLocal $parent.FullName } })
        $c.LocalHomeButton.Add_Click({ & $loadLocal ([Environment]::GetFolderPath('UserProfile')) })
        $c.LocalRefreshButton.Add_Click({ & $loadLocal $state.LocalPath })
        $c.LocalNewFolderButton.Add_Click({ & $localNewFolder })
        $c.LocalRenameButton.Add_Click({ & $localRename })
        $c.LocalDeleteButton.Add_Click({ & $localDelete })
        $c.LocalDriveCombo.ItemsSource = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } | ForEach-Object { $_.Name })
        $c.LocalDriveCombo.Add_SelectionChanged({ if ($c.LocalDriveCombo.SelectedItem -and -not $state.SyncingDrive) { & $loadLocal ([string]$c.LocalDriveCombo.SelectedItem) } })
        $c.RemoteGoButton.Add_Click({ & $loadRemote $c.RemotePathBox.Text })
        $c.RemoteUpButton.Add_Click({ if ($state.RemotePath) { & $loadRemote (Get-ScpExplorerRemoteParent $state.RemotePath) } })
        $c.RemoteHomeButton.Add_Click({ & $loadRemote '~/' })
        $c.RemoteRefreshButton.Add_Click({ if ($state.RemotePath) { & $loadRemote $state.RemotePath } })
        $c.RemoteNewFolderButton.Add_Click({ & $remoteNewFolder })
        $c.RemoteRenameButton.Add_Click({ & $remoteRename })
        $c.RemoteDeleteButton.Add_Click({ & $remoteDelete })
        $c.UploadButton.Add_Click({ & $uploadPaths ([string[]]@(@(& $selectedRows $c.LocalGrid) | ForEach-Object { $_.FullPath })) })
        $c.DownloadButton.Add_Click({ & $downloadRows @(& $selectedRows $c.RemoteGrid) })
        $c.BatchButton.Add_Click({ if (-not $state.Busy) { Complete-WorkspaceFeature -Destination 'ScpBatch' } })
        $c.ActivityButton.Add_Click({ if (-not $state.Busy) { Complete-WorkspaceFeature -Destination 'ScpActivity' } })
        foreach ($box in @($c.LocalPathBox, $c.RemotePathBox)) {
            $box.Add_KeyDown({
                param($sender, $keyArgs)
                if ($keyArgs.Key -ne [Windows.Input.Key]::Return) { return }
                if ($sender -eq $c.LocalPathBox) { & $loadLocal $sender.Text } else { & $loadRemote $sender.Text }
                $keyArgs.Handled = $true
            })
        }
        $c.NodeCombo.ItemsSource = @($sshHosts | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Label = ('{0}   {1}@{2}' -f $_.Name, $_.Username, $_.HostName); Source = $_ } })
        $c.NodeCombo.Add_SelectionChanged({
            if ($state.ChangingNode) { return }
            $item = $c.NodeCombo.SelectedItem
            & $selectNode $(if ($item) { $item.Source } else { $null })
        })

        # Double-click / keyboard: same verbs as WinSCP (Enter open, Backspace up, F2 rename, F5 refresh, F7 mkdir, Del delete).
        $c.LocalGrid.Add_MouseDoubleClick({ & $localOpen $c.LocalGrid.SelectedItem })
        $c.RemoteGrid.Add_MouseDoubleClick({
            $row = $c.RemoteGrid.SelectedItem
            if ($row -and $row.IsDirectory) { & $loadRemote $row.FullPath }
            elseif ($row -and -not $state.Busy) {
                # Edit in a popup over this page; refresh afterwards so size/date follow a save.
                $state.Busy = $true
                try { Show-RemoteTextEditor -HostEntry $state.HostEntry -RemotePath $row.FullPath -AsDialog }
                catch { & $showError 'Editor tidak dapat dibuka.' $_ }
                finally { $state.Busy = $false }
                & $loadRemote $state.RemotePath
            }
        })
        foreach ($grid in @($c.LocalGrid, $c.RemoteGrid)) {
            # Tag carries action + side: PlacementTarget is unset when an item is invoked without opening the menu.
            $menu = New-Object Windows.Controls.ContextMenu
            foreach ($entry in @(@('Copy', 'Ctrl+C'), @('Cut', 'Ctrl+X'), @('Paste', 'Ctrl+V'))) {
                $item = New-Object Windows.Controls.MenuItem
                $item.Header = $entry[0]
                $item.InputGestureText = $entry[1]
                $item.Tag = @{ Action = $entry[0]; IsLocal = ($grid -eq $c.LocalGrid) }
                $item.Add_Click({ param($sender, $clickArgs) & $clipboardAction $sender.Tag.Action $sender.Tag.IsLocal })
                [void]$menu.Items.Add($item)
            }
            $menu.Add_Opened({ param($sender) $sender.Items[2].IsEnabled = ($null -ne $state.Clipboard) })
            $grid.ContextMenu = $menu
            $grid.Add_PreviewKeyDown({
                param($sender, $keyArgs)
                $isLocal = ($sender -eq $c.LocalGrid)
                $clipKey = @{ C = 'Copy'; X = 'Cut'; V = 'Paste' }[[string]$keyArgs.Key]
                if ($clipKey -and [Windows.Input.Keyboard]::Modifiers -eq [Windows.Input.ModifierKeys]::Control) {
                    & $clipboardAction $clipKey $isLocal
                    $keyArgs.Handled = $true
                    return
                }
                $handled = $true
                switch ($keyArgs.Key) {
                    'Return' { if ($isLocal) { & $localOpen $sender.SelectedItem } elseif ($sender.SelectedItem -and $sender.SelectedItem.IsDirectory) { & $loadRemote $sender.SelectedItem.FullPath } }
                    'Back' { if ($isLocal) { $parent = [IO.Directory]::GetParent($state.LocalPath); if ($parent) { & $loadLocal $parent.FullName } } elseif ($state.RemotePath) { & $loadRemote (Get-ScpExplorerRemoteParent $state.RemotePath) } }
                    'F2' { if ($isLocal) { & $localRename } else { & $remoteRename } }
                    'F5' { if ($isLocal) { & $loadLocal $state.LocalPath } elseif ($state.RemotePath) { & $loadRemote $state.RemotePath } }
                    'F7' { if ($isLocal) { & $localNewFolder } else { & $remoteNewFolder } }
                    'Delete' { if ($isLocal) { & $localDelete } else { & $remoteDelete } }
                    default { $handled = $false }
                }
                if ($handled) { $keyArgs.Handled = $true }
            })
            # Drag from either grid; the payload names its side so a drop on the same side is ignored.
            $grid.Add_PreviewMouseLeftButtonDown({ param($sender, $mouseArgs) $state.DragStart = $mouseArgs.GetPosition($null) })
            $grid.Add_PreviewMouseMove({
                param($sender, $mouseArgs)
                if ($mouseArgs.LeftButton -ne [Windows.Input.MouseButtonState]::Pressed -or $null -eq $state.DragStart) { return }
                $point = $mouseArgs.GetPosition($null)
                if ([Math]::Abs($point.X - $state.DragStart.X) -lt 6 -and [Math]::Abs($point.Y - $state.DragStart.Y) -lt 6) { return }
                # Only start from a row, not from the scrollbar or header.
                $element = $mouseArgs.OriginalSource
                while ($null -ne $element -and $element -isnot [Windows.Controls.DataGridRow]) {
                    if ($element -isnot [Windows.Media.Visual]) { $element = $null; break }
                    $element = [Windows.Media.VisualTreeHelper]::GetParent($element)
                }
                if ($null -eq $element) { return }
                $rows = @(& $selectedRows $sender)
                if ($rows.Count -eq 0) { return }
                $state.DragStart = $null
                $paths = [string[]]@($rows | ForEach-Object { $_.FullPath })
                $data = New-Object Windows.DataObject
                if ($sender -eq $c.LocalGrid) {
                    $data.SetData('ProperSSHManager.Local', $paths)
                    # Also a normal file drop, so local items can be dragged to Explorer as well.
                    $collection = New-Object Collections.Specialized.StringCollection
                    $collection.AddRange($paths)
                    $data.SetFileDropList($collection)
                }
                else { $data.SetData('ProperSSHManager.Remote', $paths) }
                [void][Windows.DragDrop]::DoDragDrop($sender, $data, [Windows.DragDropEffects]::Copy)
            })
            $grid.Add_DragOver({
                param($sender, $dragArgs)
                $accepts = if ($sender -eq $c.LocalGrid) { $dragArgs.Data.GetDataPresent('ProperSSHManager.Remote') } else { -not $dragArgs.Data.GetDataPresent('ProperSSHManager.Remote') -and ($dragArgs.Data.GetDataPresent('ProperSSHManager.Local') -or $dragArgs.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) }
                $dragArgs.Effects = if ($accepts) { [Windows.DragDropEffects]::Copy } else { [Windows.DragDropEffects]::None }
                $dragArgs.Handled = $true
            })
            $grid.Add_Drop({
                param($sender, $dragArgs)
                $dragArgs.Handled = $true
                if ($sender -eq $c.LocalGrid) {
                    if (-not $dragArgs.Data.GetDataPresent('ProperSSHManager.Remote')) { return }
                    $wanted = [string[]]$dragArgs.Data.GetData('ProperSSHManager.Remote')
                    & $downloadRows @(@($c.RemoteGrid.ItemsSource) | Where-Object { $_.FullPath -in $wanted })
                    return
                }
                if ($dragArgs.Data.GetDataPresent('ProperSSHManager.Remote')) { return }
                $paths = if ($dragArgs.Data.GetDataPresent('ProperSSHManager.Local')) { [string[]]$dragArgs.Data.GetData('ProperSSHManager.Local') } else { [string[]]$dragArgs.Data.GetData([Windows.DataFormats]::FileDrop) }
                if (@($paths).Count -gt 0) { & $uploadPaths $paths }
            })
        }

        # ---- Initial state ----
        $initialLocal = $script:ScpExplorerMemory.LocalPath
        if (-not $initialLocal -or -not (Test-Path -LiteralPath $initialLocal -PathType Container)) {
            $downloads = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads'
            $initialLocal = if (Test-Path -LiteralPath $downloads -PathType Container) { $downloads } else { [Environment]::GetFolderPath('UserProfile') }
        }
        & $loadLocal $initialLocal
        $preferred = @(Get-WorkspacePreferredHosts | Where-Object { Test-SSHManagerSshEnabled $_ }) | Select-Object -First 1
        $initialId = if ($preferred) { [string]$preferred.Id } elseif ($script:ScpExplorerMemory.HostId) { $script:ScpExplorerMemory.HostId } else { '' }
        if ($sshHosts.Count -eq 0) { & $selectNode $null }
        elseif ($initialId -and @($sshHosts | Where-Object { [string]$_.Id -eq $initialId }).Count -gt 0) {
            $state.ChangingNode = $true
            $c.NodeCombo.SelectedValue = $initialId
            $state.ChangingNode = $false
            $state.HostEntry = $c.NodeCombo.SelectedItem.Source
            # First server listing runs on the page timer once mounted (visible while ssh connects).
            # Not BeginInvoke: that could fire after the page closed, when this scope is gone.
            $state.InitialLoad = $true
            $refreshTimer.Start()
        }
        else { $c.RemoteStatusText.Text = 'Pilih node server di atas.' }
        [void](Show-WorkspaceFeature -View $view -Page 'Scp' -CanLeave { return -not $state.Busy })
    }
    catch { Show-AppError -Summary 'Halaman SCP tidak dapat dibuka.' -Detail $_.Exception.Message -Component 'SCP' -Action 'Explorer' -ErrorRecord $_ }
    finally { if ($null -ne $refreshTimer) { $refreshTimer.Stop() } }
}
