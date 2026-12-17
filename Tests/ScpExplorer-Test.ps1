[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
# Two-panel SCP explorer: listing parser, path guards, operation scripts, row model.
# The generated shell scripts are executed for real with Git's sh.exe on a temp folder (no server needed).
$script:ApplicationRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $script:ApplicationRoot 'Modules/SSHManager.Core.psm1') -Force -DisableNameChecking
. (Join-Path $script:ApplicationRoot 'UI/ScpExplorer.ps1')
function Assert-Explorer { param([bool]$Value, [string]$Message) if (-not $Value) { throw $Message } }

# 1. Listing parser (find -printf format and fallback format).
$parsed = ConvertFrom-SSHManagerRemoteList -Output "noise`n__PSM_PATH__`t/home/ops`n__PSM_ITEM__`tf`t1536`t1700000000.25`tb file.txt`n__PSM_ITEM__`td`t4096`t1700000000`tetc`n__PSM_ITEM__`tf`t-`t-`tname`twith tab`n"
Assert-Explorer ($parsed.Path -eq '/home/ops' -and @($parsed.Items).Count -eq 3) 'Listing parse count/path wrong.'
Assert-Explorer ($parsed.Items[0].Name -eq 'etc' -and $parsed.Items[0].IsDirectory -and $parsed.Items[0].Size -eq -1) 'Folders must sort first and carry no size.'
$file = @($parsed.Items | Where-Object { $_.Name -eq 'b file.txt' })[0]
Assert-Explorer ($file.Size -eq 1536 -and $file.FullPath -eq '/home/ops/b file.txt' -and $null -ne $file.Modified) 'File size/path/date wrong.'
$tabbed = @($parsed.Items | Where-Object { $_.Name -eq "name`twith tab" })
Assert-Explorer ($tabbed.Count -eq 1 -and $tabbed[0].Size -eq -1 -and $null -eq $tabbed[0].Modified) 'Fallback row or tab in name mishandled.'
$root = ConvertFrom-SSHManagerRemoteList -Output "__PSM_PATH__`t/`n__PSM_ITEM__`td`t1`t1`tvar`n"
Assert-Explorer ($root.Items[0].FullPath -eq '/var') 'Root child path wrong.'
$failed = $false; try { [void](ConvertFrom-SSHManagerRemoteList -Output 'garbage') } catch { $failed = $true }
Assert-Explorer $failed 'Listing without a path accepted.'

# 2. Destructive operations only accept absolute listing paths.
foreach ($bad in @('/', '//', '~/x', 'relative', '/a/../b', '/a/.', "/a`nb", '')) {
    $failed = $false; try { [void](New-SSHManagerRemoteOperationScript -Operation Delete -Path @($bad)) } catch { $failed = $true }
    Assert-Explorer $failed ("Unsafe delete target accepted: [{0}]" -f $bad)
}
Assert-Explorer ((New-SSHManagerRemoteOperationScript -Operation Delete -Path @('/srv/a b', "/srv/it's")) -eq "rm -rf -- '/srv/a b' '/srv/it'""'""'s'") 'Delete script quoting wrong.'

# 3. Row model / helpers.
Assert-Explorer ((Format-ScpExplorerSize 0) -eq '0 B' -and (Format-ScpExplorerSize 2048) -eq '2 KB' -and (Format-ScpExplorerSize 1572864) -eq '1.5 MB' -and (Format-ScpExplorerSize -1) -eq '') 'Size formatting wrong.'
Assert-Explorer ((Get-ScpExplorerRemoteParent '/srv/logs') -eq '/srv' -and (Get-ScpExplorerRemoteParent '/srv') -eq '/' -and (Get-ScpExplorerRemoteParent '/') -eq '/') 'Remote parent wrong.'
Assert-Explorer ((Join-ScpExplorerRemotePath '/' 'x') -eq '/x' -and (Join-ScpExplorerRemotePath '/srv/' 'x') -eq '/srv/x') 'Remote join wrong.'
$rows = @(Get-ScpExplorerRemoteRows -Listing $parsed)
Assert-Explorer (($rows.Name -join '|') -eq "..|etc|b file.txt|name`twith tab" -and $rows[0].IsParent -and $rows[0].FullPath -eq '/home') 'Remote rows order/parent wrong.'
Assert-Explorer (@(Get-ScpExplorerRemoteRows -Listing $root)[0].Name -eq 'var') 'Root listing must not offer a parent row.'
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('psm-explorer-test-' + [guid]::NewGuid().ToString('N'))
try {
    [void](New-Item -ItemType Directory -Path (Join-Path $tempRoot 'sub dir'))
    Set-Content -LiteralPath (Join-Path $tempRoot 'a.txt') -Value 'abc'
    $hidden = Join-Path $tempRoot 'hidden.txt'; Set-Content -LiteralPath $hidden -Value 'h'; (Get-Item -LiteralPath $hidden).Attributes = 'Hidden'
    $local = Get-ScpExplorerLocalRows -Path $tempRoot
    Assert-Explorer (($local.Rows.Name -join '|') -eq '..|sub dir|a.txt') ('Local rows wrong: ' + ($local.Rows.Name -join '|'))

    # 4. Real shell execution of the generated scripts (Git for Windows sh + GNU find).
    $sh = @((Get-Command sh.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source), 'C:\Program Files\Git\bin\sh.exe', 'C:\Program Files\Git\usr\bin\sh.exe') | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if (-not $sh) { Write-Host 'SKIP shell execution: sh.exe (Git for Windows) not found.' -ForegroundColor Yellow }
    else {
        $runSh = {
            param([string]$Body)
            $file = Join-Path $tempRoot '_probe.sh'
            [IO.File]::WriteAllText($file, $Body.Replace("`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
            $ErrorActionPreference = 'Continue'  # stderr of an expected failure must not throw here
            $out = & $sh $file 2>&1 | Out-String
            $code = $LASTEXITCODE
            Remove-Item -LiteralPath $file -Force
            return [pscustomobject]@{ Output = $out; Exit = $code }
        }
        $posixRoot = (& $sh -c ('cd ''{0}'' && pwd' -f ($tempRoot -replace '\\', '/'))).Trim()
        $odd = "q'uote name"
        [void](New-Item -ItemType File -Path (Join-Path $tempRoot $odd))
        $result = & $runSh (New-SSHManagerRemoteListScript -RemotePath $posixRoot)
        $listing = ConvertFrom-SSHManagerRemoteList -Output $result.Output
        Assert-Explorer ($result.Exit -eq 0 -and $listing.Path -eq $posixRoot) ('List script failed: ' + $result.Output)
        Assert-Explorer (@($listing.Items | Where-Object { $_.Name -eq 'sub dir' -and $_.IsDirectory }).Count -eq 1 -and @($listing.Items | Where-Object { $_.Name -eq 'a.txt' -and $_.Size -gt 0 -and $null -ne $_.Modified }).Count -eq 1 -and @($listing.Items | Where-Object { $_.Name -eq $odd }).Count -eq 1) ('find listing incomplete: ' + $result.Output)
        $result = & $runSh ("find() { return 1; }`n" + (New-SSHManagerRemoteListScript -RemotePath $posixRoot))
        $fallback = ConvertFrom-SSHManagerRemoteList -Output $result.Output
        Assert-Explorer (@($fallback.Items | Where-Object { $_.Name -eq 'sub dir' -and $_.IsDirectory }).Count -eq 1 -and @($fallback.Items | Where-Object { $_.Name -eq $odd }).Count -eq 1) ('Fallback listing incomplete: ' + $result.Output)
        $result = & $runSh (New-SSHManagerRemoteListScript -RemotePath ($posixRoot + '/missing'))
        Assert-Explorer ($result.Exit -eq 21) 'Missing folder did not fail with exit 21.'

        $newFolder = "$posixRoot/new 'folder'"
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Mkdir -Path $newFolder)).Exit -eq 0 -and (Test-Path -LiteralPath (Join-Path $tempRoot "new 'folder'") -PathType Container)) 'Mkdir script failed.'
        $result = & $runSh (New-SSHManagerRemoteOperationScript -Operation Rename -Path "$posixRoot/a.txt" -NewPath "$posixRoot/sub dir")
        Assert-Explorer ($result.Exit -eq 22 -and (Test-Path -LiteralPath (Join-Path $tempRoot 'a.txt'))) 'Rename onto an existing name was not refused.'
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Rename -Path "$posixRoot/a.txt" -NewPath "$posixRoot/b c.txt")).Exit -eq 0 -and (Test-Path -LiteralPath (Join-Path $tempRoot 'b c.txt'))) 'Rename script failed.'
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Delete -Path @($newFolder, "$posixRoot/$odd"))).Exit -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $tempRoot "new 'folder'")) -and -not (Test-Path -LiteralPath (Join-Path $tempRoot $odd)) -and (Test-Path -LiteralPath (Join-Path $tempRoot 'sub dir'))) 'Delete script removed the wrong items.'

        # Copy never overwrites ("name - copy (n).ext"); move refuses a clash and skips an item already in place.
        $copy = New-SSHManagerRemoteOperationScript -Operation Copy -Path @("$posixRoot/b c.txt", "$posixRoot/sub dir") -NewPath $posixRoot
        Assert-Explorer ((& $runSh $copy).Exit -eq 0 -and (& $runSh $copy).Exit -eq 0) 'Copy script failed.'
        Assert-Explorer ((Test-Path -LiteralPath (Join-Path $tempRoot 'b c - copy.txt')) -and (Test-Path -LiteralPath (Join-Path $tempRoot 'b c - copy (2).txt')) -and (Test-Path -LiteralPath (Join-Path $tempRoot 'sub dir - copy') -PathType Container)) ('Copy names wrong: ' + (@(Get-ChildItem -LiteralPath $tempRoot -Name) -join ','))
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Move -Path "$posixRoot/b c - copy.txt" -NewPath "$posixRoot/sub dir")).Exit -eq 0 -and (Test-Path -LiteralPath (Join-Path $tempRoot 'sub dir\b c - copy.txt')) -and -not (Test-Path -LiteralPath (Join-Path $tempRoot 'b c - copy.txt'))) 'Move script failed.'
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Move -Path "$posixRoot/b c.txt" -NewPath $posixRoot)).Exit -eq 0) 'Move onto its own folder was not skipped.'
        [void](New-Item -ItemType File -Path (Join-Path $tempRoot 'sub dir\b c.txt'))
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Move -Path "$posixRoot/b c.txt" -NewPath "$posixRoot/sub dir")).Exit -eq 22 -and (Test-Path -LiteralPath (Join-Path $tempRoot 'b c.txt'))) 'Move onto an existing name was not refused.'
        Assert-Explorer ((& $runSh (New-SSHManagerRemoteOperationScript -Operation Copy -Path "$posixRoot/b c.txt" -NewPath "$posixRoot/missing")).Exit -eq 21) 'Copy to a missing folder did not fail with exit 21.'

        # Local copy/move: same naming rules.
        $localRoot = Join-Path $tempRoot 'local cp'
        [void](New-Item -ItemType Directory -Path (Join-Path $localRoot 'dir\inner') -Force)
        Set-Content -LiteralPath (Join-Path $localRoot 'f.txt') -Value 'x'
        Copy-ScpExplorerLocalItems -Paths @((Join-Path $localRoot 'f.txt'), (Join-Path $localRoot 'dir')) -Destination $localRoot
        Copy-ScpExplorerLocalItems -Paths @((Join-Path $localRoot 'f.txt')) -Destination $localRoot
        Assert-Explorer ((Test-Path -LiteralPath (Join-Path $localRoot 'f - copy.txt')) -and (Test-Path -LiteralPath (Join-Path $localRoot 'f - copy (2).txt')) -and (Test-Path -LiteralPath (Join-Path $localRoot 'dir - copy\inner') -PathType Container)) ('Local copy names wrong: ' + (@(Get-ChildItem -LiteralPath $localRoot -Name) -join ','))
        Copy-ScpExplorerLocalItems -Paths @((Join-Path $localRoot 'f - copy.txt')) -Destination (Join-Path $localRoot 'dir') -Move
        Assert-Explorer ((Test-Path -LiteralPath (Join-Path $localRoot 'dir\f - copy.txt')) -and -not (Test-Path -LiteralPath (Join-Path $localRoot 'f - copy.txt'))) 'Local move failed.'
        $failed = $false; try { Copy-ScpExplorerLocalItems -Paths @((Join-Path $localRoot 'dir')) -Destination (Join-Path $localRoot 'dir\inner') } catch { $failed = $true }
        Assert-Explorer $failed 'Copying a folder into itself was not refused.'

        # 5. In-app transfer engine: Windows tar.exe <-> sh running the generated remote script (stands in for ssh).
        $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (-not (Test-Path -LiteralPath $tarExe)) { Write-Host 'SKIP transfer: Windows tar.exe not found.' -ForegroundColor Yellow }
        else {
            $shBin = Split-Path -Parent $sh
            $newShInfo = {
                param([string]$Body)
                $info = New-Object Diagnostics.ProcessStartInfo $sh
                $info.Arguments = Join-WindowsCommandLine -Arguments @('-c', $Body)
                $info.UseShellExecute = $false; $info.CreateNoWindow = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
                # Git's own tar must win over System32\tar.exe inside the fake remote shell.
                $info.EnvironmentVariables['PATH'] = ((Join-Path (Split-Path -Parent $shBin) 'usr\bin') + ';' + $shBin + ';' + $env:PATH)
                return $info
            }
            $runTransfer = {
                param([string]$Direction, $Plan, [long]$Total = -1)
                $transfer = Start-SSHManagerStreamTransfer -Direction $Direction -RemoteStartInfo (& $newShInfo $Plan.RemoteScript) -TarArguments $Plan.TarArguments -TotalBytes $Total
                $watch = [Diagnostics.Stopwatch]::StartNew()
                while (-not $transfer.Done -and $watch.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 50 }
                [void](Complete-SSHManagerStreamTransfer $transfer)
                return $transfer
            }
            $src = Join-Path $tempRoot 'src'; $dst = Join-Path $tempRoot 'dst'; $back = Join-Path $tempRoot 'back'
            [void](New-Item -ItemType Directory -Path $src, $dst, $back, (Join-Path $src "nested 'dir'"))
            $payload = New-Object byte[] (2MB + 123); (New-Object Random 7).NextBytes($payload)
            [IO.File]::WriteAllBytes((Join-Path $src 'big.bin'), $payload)
            Set-Content -LiteralPath (Join-Path $src "nested 'dir'\-dash.txt") -Value 'inner'
            $dstPosix = "$posixRoot/dst"
            $up = & $runTransfer 'Upload' (New-SSHManagerTarTransferPlan -Direction Upload -LocalFolder $src -RemoteFolder $dstPosix -Names @('big.bin', "nested 'dir'")) $payload.Length
            Assert-Explorer ((Get-FileHash (Join-Path $dst 'big.bin')).Hash -eq (Get-FileHash (Join-Path $src 'big.bin')).Hash -and (Get-Content -LiteralPath (Join-Path $dst "nested 'dir'\-dash.txt")) -eq 'inner') 'Upload stream did not reproduce the files (BOM or quoting?).'
            Assert-Explorer ($up.Bytes -ge $payload.Length) 'Upload progress did not count the bytes.'
            $down = & $runTransfer 'Download' (New-SSHManagerTarTransferPlan -Direction Download -LocalFolder $back -RemoteFolder $dstPosix -Names @('big.bin', "nested 'dir'"))
            Assert-Explorer ((Get-FileHash (Join-Path $back 'big.bin')).Hash -eq (Get-FileHash (Join-Path $src 'big.bin')).Hash -and (Test-Path -LiteralPath (Join-Path $back "nested 'dir'\-dash.txt"))) 'Download stream did not reproduce the files.'
            Assert-Explorer ($down.Total -ge $payload.Length -and $down.Bytes -ge $payload.Length) ('Download total from du not reported: ' + $down.Total)
            $failed = $false
            try { [void](& $runTransfer 'Download' (New-SSHManagerTarTransferPlan -Direction Download -LocalFolder $back -RemoteFolder "$posixRoot/missing" -Names @('x'))) } catch { $failed = $_.Exception.Message -like '*missing*' }
            Assert-Explorer $failed 'Missing remote folder did not surface the server error.'
            $hung = Start-SSHManagerStreamTransfer -Direction Download -RemoteStartInfo (& $newShInfo 'sleep 30') -TarArguments @('-xf', '-', '-C', $back)
            Start-Sleep -Milliseconds 300
            Stop-SSHManagerStreamTransfer $hung
            $watch = [Diagnostics.Stopwatch]::StartNew(); while (-not $hung.Done -and $watch.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
            Assert-Explorer ($hung.Done -and -not (Complete-SSHManagerStreamTransfer $hung)) 'Cancel did not stop the transfer promptly.'
            foreach ($bad in @('', '..', 'a/b', "a`nb")) {
                $failed = $false; try { [void](New-SSHManagerTarTransferPlan -Direction Upload -LocalFolder $src -RemoteFolder '/srv' -Names @($bad)) } catch { $failed = $true }
                Assert-Explorer $failed ("Unsafe transfer name accepted: [{0}]" -f $bad)
            }
        }
    }
}
finally { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host 'PASS SCP explorer: listing parse (find/fallback/tab names), path guards, delete quoting, size/rows/parent, local listing, real sh list/mkdir/rename-conflict/rename/delete, in-app tar stream upload/download/error/cancel.' -ForegroundColor Green
