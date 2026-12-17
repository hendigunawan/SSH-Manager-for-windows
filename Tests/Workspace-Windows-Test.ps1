[CmdletBinding()]
param()
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Uji ini membutuhkan Windows dan WPF native.' }
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Jalankan powershell.exe -STA -File Tests\Workspace-Windows-Test.ps1.' }
Add-Type -AssemblyName @('PresentationFramework','PresentationCore','WindowsBase','System.Xaml','System.Windows.Forms')
$script:ApplicationRoot=Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $script:ApplicationRoot 'Modules/SSHManager.Core.psm1') -Force -DisableNameChecking
. (Join-Path $script:ApplicationRoot 'UI/WorkspaceModel.ps1')
. (Join-Path $script:ApplicationRoot 'UI/Workspace.ps1')
. (Join-Path $script:ApplicationRoot 'UI/RemoteEditor.ps1')
. (Join-Path $script:ApplicationRoot 'UI/RdpManager.ps1')
. (Join-Path $script:ApplicationRoot 'UI/ScpExplorer.ps1')
# Use real WPF, real controllers and the real dispatcher; no persistent config or server I/O.
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $script:ApplicationRoot 'SSHManager.ps1'),[ref]$null,[ref]$null)
foreach ($name in @('Read-XamlWindow','Get-NamedControl','Apply-DarkComboBoxTheme','Get-SelectedHostEntries','Show-ScpDialog','Show-VpnManager','Show-SettingsDialog','Get-VpnById')) {
 $functionAst=$ast.Find({param($node);$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
 . ([scriptblock]::Create($functionAst.Extent.Text))
}
function Assert-Native { param([bool]$Value,[string]$Message);if (-not $Value) { throw $Message } }
function Set-Status {}
function Show-ErrorMessage { param($Message,$Title);throw $Message }
function Save-CurrentConfig { $script:SaveCount++ }
function Refresh-AllViews {}
function Ensure-SSHManagerVpnForHost {}
function Show-AppError { param($Summary,$Detail) throw "$Summary $Detail" }
function Register-ScpStatusFile { param($StatusFile) }
function Start-SSHManagerRemoteScript { param($HostEntry,$Paths,$Script,$TimeoutSeconds) $script:RemoteOps.Add($Script); return [pscustomobject]@{Process=[pscustomobject]@{HasExited=$true}} }
function Receive-SSHManagerRemoteScript {
 param($Job)
 # One simulated dropped connection (ssh exit 255): the explorer must retry the listing.
 if ($script:DropNextListing) { $script:DropNextListing=$false; $script:DroppedListings++; throw 'SSH berhenti dengan exit code 255.' }
 return "__PSM_PATH__`t/srv`n__PSM_ITEM__`td`t4096`t1700000000.5`tlogs`n__PSM_ITEM__`tf`t2048`t1700000000`tapp.conf`n"
}
function New-SSHManagerRemoteScriptStartInfo { param($HostEntry,$Paths,$Script,$TimeoutSeconds,$Compression) $script:ScpRemoteScript=$Script; return (New-Object Diagnostics.ProcessStartInfo 'ssh.exe') }
$script:DropNextListing=$false; $script:DroppedListings=0; $script:EditorPopup=$null; $script:RemoteOps=New-Object Collections.Generic.List[string]
function Start-SSHManagerStreamTransfer {
 param($Direction,$RemoteStartInfo,[string[]]$TarArguments,$TarPath,$TotalBytes)
 $script:ScpLaunch=[pscustomobject]@{Direction=$Direction;TarArguments=$TarArguments;RemoteScript=$script:ScpRemoteScript;Total=$TotalBytes;PopupOpen=$false;ProgressText=''}
 # Finishes after a few popup ticks, so the real OnTick/Update path runs (it broke once inside GetNewClosure).
 $sync=[hashtable]::Synchronized(@{Done=$false;Bytes=[long]5;Total=[long]10;Cancel=$false;Error='';Started=[DateTime]::UtcNow;Remote=$null;Tar=$null})
 $script:FakeTransfer=$sync
 $timer=New-Object Windows.Threading.DispatcherTimer; $timer.Interval=[TimeSpan]::FromMilliseconds(700)
 $timer.Add_Tick({ $timer.Stop(); $sync.Done=$true }.GetNewClosure()); $timer.Start()
 return $sync
}
function Complete-SSHManagerStreamTransfer {
 param($Transfer)
 $popup=@($script:MainWindow.OwnedWindows | Where-Object { $_.Title -eq $script:ScpLaunch.Direction })
 $script:ScpLaunch.PopupOpen=($popup.Count -eq 1)
 if ($popup.Count -eq 1) { $script:ScpLaunch.ProgressText=$popup[0].FindName('ProgressText').Text }
 return $true
}
function Invoke-SSHManagerRemoteTextFile {
 param($Operation,$RemotePath,$Bytes,$OnProgress)
 Assert-Native (-not (Test-WorkspaceCanLeave)) 'Editor allowed navigation during server work.'
 & $OnProgress 100
 if ($Operation -eq 'read') {
  return [pscustomobject]@{ok=$true;path=$RemotePath;content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("first`nsecond`n"));size=13;version=('a'*64)}
 }
 return [pscustomobject]@{ok=$true;path=$RemotePath;size=$Bytes.Length;version=('b'*64);backup='/tmp/fixture-backup'}
}
function Find-NativeCheckbox {
 param($Element)
 if ($Element -is [Windows.Controls.CheckBox]) { return $Element }
 for ($i=0;$i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($Element);$i++) {
  $found=Find-NativeCheckbox ([Windows.Media.VisualTreeHelper]::GetChild($Element,$i))
  if ($null -ne $found) { return $found }
 }
 return $null
}
function Invoke-NativePageProbe {
 param([string]$Page)
 $script:ProbePage=$Page;$script:ProbeFailure=$null;$script:ProbeVisited=$false
 $operation=$script:MainWindow.Dispatcher.BeginInvoke([Windows.Threading.DispatcherPriority]::Background,[Action]{
  try {
   $script:ProbeVisited=$true
   $feature=$script:WorkspaceState.ActiveFeature
   $expectedFeature=if ($script:ProbePage -eq 'ScpBatch') { 'Scp' } else { $script:ProbePage }
   Assert-Native ($null -ne $feature -and $feature.Page -eq $expectedFeature) 'Requested page is not active.'
   $view=$feature.View
   $script:MainWindow.UpdateLayout()
   Assert-Native ($view -is [Windows.Controls.UserControl]) 'Feature is a separate window.'
   Assert-Native ([Windows.Window]::GetWindow($view) -eq $script:MainWindow) 'Feature not hosted in the main window.'
   Assert-Native ($script:MainWindow.OwnedWindows.Count -eq 0) 'Opening a page created an owned feature window.'
   Assert-Native ($view.ActualWidth -gt 0 -and $view.ActualHeight -gt 0) 'Page has no layout size.'
   Assert-Native (-not $script:MainWindow.FindName('MainMenu').IsEnabled) 'Host mutation menu remained enabled.'
   switch ($script:ProbePage) {
    'Scp' {
     # Two-panel explorer: real local listing, faked ssh listing, upload goes to the open server folder.
     Assert-Native ($view.FindName('NodeCombo').Items.Count -eq 3) 'Explorer does not offer the SSH hosts.'
     $localNames=@($view.FindName('LocalGrid').ItemsSource | ForEach-Object { $_.Name })
     Assert-Native ($localNames -contains 'local file.txt' -and $localNames[0] -eq '..') ('Local panel wrong: ' + ($localNames -join ','))
     $view.FindName('NodeCombo').SelectedValue='test-1'
     $view.FindName('RemotePathBox').Text='/srv'
     $script:DropNextListing=$true; $script:DroppedListings=0
     $view.FindName('RemoteGoButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     $remote=@($view.FindName('RemoteGrid').ItemsSource)
     Assert-Native ($view.FindName('RemotePathBox').Text -eq '/srv' -and ($remote.Name -join ',') -eq '..,logs,app.conf') ('Remote panel wrong: ' + ($remote.Name -join ','))
     Assert-Native ($remote[2].SizeText -eq '2 KB' -and $remote[1].IsDirectory) 'Remote size/type columns wrong.'
     Assert-Native ($script:DroppedListings -eq 1) 'Dropped listing (exit 255) was not retried.'
     $localGrid=$view.FindName('LocalGrid')
     $localGrid.SelectedItem=@($localGrid.ItemsSource | Where-Object { $_.Name -eq 'local file.txt' })[0]
     $view.FindName('UploadButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     # In-app transfer: tar from the open local folder into the open server folder, progress popup owned by the main window.
     Assert-Native ($null -ne $script:ScpLaunch -and $script:ScpLaunch.Direction -eq 'Upload' -and $script:ScpLaunch.RemoteScript -like "cd -- '/srv' *tar xf -*" -and ($script:ScpLaunch.TarArguments -join '|') -eq ('-cf|-|-C|' + $script:ExplorerRoot + '|./local file.txt') -and $script:ScpLaunch.Total -eq (Get-Item -LiteralPath (Join-Path $script:ExplorerRoot 'local file.txt')).Length -and $script:ScpLaunch.PopupOpen -and $script:ScpLaunch.ProgressText -like '50%*') ('Upload did not target the open server folder: ' + ($script:ScpLaunch | ConvertTo-Json -Compress))
     Assert-Native ($script:MainWindow.OwnedWindows.Count -eq 0) 'Progress popup stayed open after the upload.'
     $remoteGrid=$view.FindName('RemoteGrid')
     # The upload refreshed the server panel, so pick the row from the new listing.
     $remoteGrid.SelectedItem=@($remoteGrid.ItemsSource | Where-Object { $_.Name -eq 'logs' })[0]
     $view.FindName('DownloadButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native ($script:ScpLaunch.Direction -eq 'Download' -and $script:ScpLaunch.RemoteScript -like "cd -- '/srv' *tar cf - './logs'" -and ($script:ScpLaunch.TarArguments -join '|') -eq ('-xf|-|-C|' + $script:ExplorerRoot + $(if ($view.FindName('PreserveBox').IsChecked) { '' } else { '|-m' })) -and $script:ScpLaunch.PopupOpen) ('Download did not target the open local folder: ' + ($script:ScpLaunch | ConvertTo-Json -Compress))
     # Double-click a server file: editor opens as a modal popup over the explorer (page stays 'Scp'), loads the file, closes cleanly.
     $remoteGrid.SelectedItem=@($remoteGrid.ItemsSource | Where-Object { $_.Name -eq 'app.conf' })[0]
     $script:EditorPopup=$null
     $closer=New-Object Windows.Threading.DispatcherTimer; $closer.Interval=[TimeSpan]::FromMilliseconds(300)
     $probe=@{ Ticks=0; Result=$null; Main=$script:MainWindow; Workspace=$script:WorkspaceState }
     $closer.Add_Tick({
      $probe.Ticks++
      $editor=@($probe.Main.OwnedWindows | Where-Object { $_.Title -like 'Edit file*' })
      $box=if ($editor.Count -gt 0) { $editor[0].Content.FindName('EditorBox') } else { $null }
      $loaded=$null -ne $box -and -not [string]::IsNullOrEmpty($box.Text)
      if (-not $loaded -and $probe.Ticks -lt 20) { return }
      $closer.Stop()
      $status=if ($editor.Count -gt 0) { $editor[0].Content.FindName('EditorStatus').Text } else { '' }
      $probe.Result=[pscustomobject]@{Title=$(if ($editor.Count -gt 0) { $editor[0].Title } else { 'none: ' + (@($probe.Main.OwnedWindows | ForEach-Object { $_.Title }) -join ',') });Text=$(if ($box) { $box.Text } else { '' });Status=$status;Page=$probe.Workspace.ActiveFeature.Page}
      if ($editor.Count -gt 0) { $editor[0].Close() }
      # A dialog left open (e.g. an error box) must not hang the suite.
      foreach ($w in @($probe.Main.OwnedWindows)) { try { $w.Close() } catch {} }
     }.GetNewClosure())
     $closer.Start()
     $doubleClick=[Windows.Input.MouseButtonEventArgs]::new([Windows.Input.Mouse]::PrimaryDevice,0,[Windows.Input.MouseButton]::Left)
     $doubleClick.RoutedEvent=[Windows.Controls.Control]::MouseDoubleClickEvent
     $remoteGrid.RaiseEvent($doubleClick)
     $closer.Stop()
     $script:EditorPopup=$probe.Result
     Assert-Native ($null -ne $script:EditorPopup -and $script:EditorPopup.Title -eq 'Edit file - /srv/app.conf' -and ($script:EditorPopup.Text -replace "`r", '') -eq "first`nsecond`n" -and $script:EditorPopup.Page -eq 'Scp') ('Editor popup wrong: ' + ($script:EditorPopup | ConvertTo-Json -Compress))
     Assert-Native ($script:MainWindow.OwnedWindows.Count -eq 0) 'Editor popup stayed open.'
     # Copy/paste through the right-click menu: same panel copies there, the other panel transfers.
     $menuClick={ param($Grid,[string]$Header) $item=@($Grid.ContextMenu.Items | Where-Object { $_.Header -eq $Header })[0]; $item.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.MenuItem]::ClickEvent)) }
     $remoteGrid.SelectedItem=@($remoteGrid.ItemsSource | Where-Object { $_.Name -eq 'app.conf' })[0]
     $script:RemoteOps.Clear()
     & $menuClick $remoteGrid 'Copy'; & $menuClick $remoteGrid 'Paste'
     Assert-Native (@($script:RemoteOps | Where-Object { $_ -like "dest='/srv';*'/srv/app.conf'*cp -R -- *" }).Count -eq 1) ('Remote paste did not copy into the open folder.')
     $localGrid.SelectedItem=@($localGrid.ItemsSource | Where-Object { $_.Name -eq 'local file.txt' })[0]
     & $menuClick $localGrid 'Copy'; & $menuClick $localGrid 'Paste'
     Assert-Native (Test-Path -LiteralPath (Join-Path $script:ExplorerRoot 'local file - copy.txt')) 'Local paste did not create "local file - copy.txt".'
     $script:ScpLaunch=$null
     & $menuClick $remoteGrid 'Paste'
     Assert-Native ($null -ne $script:ScpLaunch -and $script:ScpLaunch.Direction -eq 'Upload' -and ($script:ScpLaunch.TarArguments -join '|') -like '*|./local file.txt') ('Local copy pasted on the server panel did not upload: ' + ($script:ScpLaunch | ConvertTo-Json -Compress))
    }
    'ScpBatch' {
     $nodes=$view.FindName('NodeList')
     Assert-Native ($nodes.Items.Count -eq 3 -and -not $view.FindName('StartButton').IsEnabled) 'SCP did not open with all nodes and zero selection.'
     $checkbox=Find-NativeCheckbox ($nodes.ItemContainerGenerator.ContainerFromIndex(0))
     Assert-Native ($null -ne $checkbox) 'Node checkbox template missing.'
     $checkbox.IsChecked=$true
     $checkbox.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native ($view.FindName('NodeCombo').Items.Count -eq 1 -and $view.FindName('StartButton').IsEnabled) 'Direct node checkbox did not update transfer controls.'
     $view.FindName('SelectAllNodesButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native ($view.FindName('NodeCombo').Items.Count -eq 3) 'Select all failed with WPF binding.'
     $view.FindName('ClearNodesButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native (-not $view.FindName('StartButton').IsEnabled) 'Clear selection failed with WPF binding.'
    }
    'Editor' {
     Assert-Native ($view.FindName('NodeCombo').Items.Count -eq 3) 'Editor does not offer all hosts.'
     $view.FindName('RemotePathBox').Text='/tmp/fixture.txt'
     $view.FindName('OpenButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     $box=$view.FindName('EditorBox')
     Assert-Native ($box.IsEnabled -and $box.Text -match 'first') 'Real editor open handler failed.'
     $box.Text="updated`r`ntext`r`n"
     Assert-Native $view.FindName('SaveButton').IsEnabled 'Dirty editor did not enable save.'
     $view.FindName('SaveButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native (-not $view.FindName('SaveButton').IsEnabled) 'Save handler failed.'
     $script:MainWindow.UpdateLayout()
     Assert-Native ($view.FindName('LineNumberGutter').Children.Count -gt 0) 'Editor line gutter empty.'
    }
    'Settings' {
     $script:SaveCount=0
     $view.FindName('TimeoutBox').Text='12'
     $view.FindName('SaveButton').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
     Assert-Native ($script:Config.App.ConnectTimeoutSeconds -eq 12 -and $script:SaveCount -eq 1) 'Settings handler did not save.'
     Assert-Native ($script:WorkspaceState.ActiveFeature.View -eq $view) 'Saving settings left the current page.'
    }
    'Vpn' { Assert-Native ($view.FindName('VpnList').Items.Count -eq 1) 'VPN profile list did not render.' }
   }
   Invoke-WorkspaceNavigation 'Connections'
  }
  catch { $script:ProbeFailure=$_ }
  finally { Complete-WorkspaceFeature -Destination 'Connections' }
 })
 Invoke-WorkspaceNavigation $Page
 if (-not $script:ProbeVisited) { [void]$operation.Abort();throw "Page $Page did not enter its dispatcher frame." }
 if ($script:ProbeFailure) { throw $script:ProbeFailure }
 Assert-Native ($null -eq $script:WorkspaceState.ActiveFeature -and $null -eq $script:MainWindow.FindName('FeatureHost').Content) 'Page did not release its frame/content.'
 Assert-Native $script:MainWindow.FindName('MainMenu').IsEnabled 'Main menu was not restored.'
}
$script:Config=New-SSHManagerDefaultConfig
$script:Config.Hosts=@(1..3 | ForEach-Object { [pscustomobject]@{Id="test-$_";Name="Test node $_";HostName="test-$_.invalid";Username='demo';Port=22;AuthType='Agent';VpnProfileId=''} })
$script:Config.Hosts[0] | Add-Member NoteProperty RdpEnabled $true
$script:Config.Hosts[0] | Add-Member NoteProperty RdpPort 3389
$script:Config.Hosts=@($script:Config.Hosts)+[pscustomobject]@{Id='test-rdp';Name='Windows only';HostName='win.invalid';Username='';Port=22;AuthType='Agent';VpnProfileId='';SshEnabled=$false;RdpEnabled=$true;RdpPort=3390}
$script:Config.VpnProfiles=@([pscustomobject]@{Id='test-vpn';Name='Fixture VPN';Type='WindowsRas'})
$script:ExplorerRoot=Join-Path ([IO.Path]::GetTempPath()) ('psm-explorer-'+[guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $script:ExplorerRoot)
Set-Content -LiteralPath (Join-Path $script:ExplorerRoot 'local file.txt') -Value 'x'
$script:ScpExplorerMemory.LocalPath=$script:ExplorerRoot
$script:Paths=[pscustomobject]@{ScpStatusRoot=$script:ExplorerRoot};$script:SaveCount=0
$script:MainWindow=Read-XamlWindow (Get-Content (Join-Path $script:ApplicationRoot 'UI/MainWindow.xaml') -Raw -Encoding UTF8)
$script:HostGrid=Get-NamedControl $script:MainWindow 'HostGrid'
$script:LayoutCombo=Get-NamedControl $script:MainWindow 'LayoutCombo'
Initialize-WorkspaceUi
try {
 $script:HostGrid.ItemsSource=@($script:Config.Hosts | Select-Object -First 3 | ForEach-Object {
  [pscustomobject]@{Id=$_.Id;IsChecked=$true;FavoriteMark='';Name=$_.Name;HostName=$_.HostName;Username=$_.Username;Port=$_.Port;GroupLabel='Test';GroupBrush='#174D7A';Source=$_}
 })
 $script:LayoutCombo.SelectedValue='FourGrid'
 $script:MainWindow.Show();$script:MainWindow.Width=$script:MainWindow.MinWidth;$script:MainWindow.Height=$script:MainWindow.MinHeight
 foreach ($page in @('Connections','Layout','ScpActivity')) { Set-WorkspacePage $page;$script:MainWindow.UpdateLayout();[Windows.Forms.Application]::DoEvents() }
 Assert-Native ($script:MainWindow.FindName('LayoutPreviewGrid').Children.Count -eq 3) 'Partial layout preview differs from terminal.'
 foreach ($row in $script:HostGrid.ItemsSource) { $row.IsChecked=$false }
 $script:HostGrid.SelectedItems.Clear()
 foreach ($page in @('Scp','ScpBatch','Editor','Vpn','Settings','Scp')) { Invoke-NativePageProbe $page }
 # RDP Manager is a built-in page: repeated visits must reuse one view and one set of handlers.
 $rdpView=$script:MainWindow.FindName('RdpPage').Content
 foreach ($visit in 1..3) {
  Invoke-WorkspaceNavigation 'Rdp'; $script:MainWindow.UpdateLayout(); [Windows.Forms.Application]::DoEvents()
  Assert-Native ($script:MainWindow.FindName('RdpPage').Visibility -eq 'Visible' -and $script:MainWindow.FindName('ConnectionsPage').Visibility -eq 'Collapsed') 'RDP page not shown in the main content.'
  Assert-Native ($script:MainWindow.FindName('RdpPage').Content -eq $rdpView) 'RDP view was recreated on navigation.'
  Invoke-WorkspaceNavigation 'Connections'
 }
 Invoke-WorkspaceNavigation 'Rdp'; $script:MainWindow.UpdateLayout()
 Assert-Native ($rdpView.FindName('RdpGrid').Items.Count -eq 2) 'RDP grid does not list exactly the RDP-enabled hosts.'
 Assert-Native ($script:MainWindow.OwnedWindows.Count -eq 0) 'RDP Manager opened a separate window.'
 $script:RdpTestCalls=0
 function Test-RdpHosts { param($Hosts) $script:RdpTestCalls++ }
 $rdpView.FindName('BtnRdpTest').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
 Assert-Native ($script:RdpTestCalls -eq 1) "Test RDP handler ran $($script:RdpTestCalls) times for one click."
 Initialize-WorkspaceUi
 Initialize-RdpManagerView
 $rdpView.FindName('BtnRdpTest').RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
 Assert-Native ($script:RdpTestCalls -eq 2) 'Re-initialisation attached a duplicate handler.'
 $rdpRow=@($rdpView.FindName('RdpGrid').Items)[0]
 Assert-Native ($rdpRow.Port -eq 3389 -or $rdpRow.Port -eq 3390) 'RDP row port missing.'
 Invoke-WorkspaceNavigation 'Connections'
 Write-Host 'PASS native WPF: single window, RDP page reuse/no duplicate handlers, real dispatcher/controller lifetime, SCP two-panel explorer (local/server listing, upload/download targets), batch SCP checkboxes, settings save, editor open/save/gutter, page cleanup.' -ForegroundColor Green
}
finally { Complete-WorkspaceFeature -Destination ''; $script:MainWindow.Close(); Remove-Item -LiteralPath $script:ExplorerRoot -Recurse -Force -ErrorAction SilentlyContinue }
