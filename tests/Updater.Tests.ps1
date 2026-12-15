param([switch]$Live, [string]$PublishedZip, [string]$CandidateZip, [string]$InstalledExe, [switch]$Ui)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$tokens = $null; $errors = $null
$workerAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'UpdateWorker.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
. (Join-Path $root 'UpdateWorker.ps1') -FunctionsOnly
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
    Write-Host "PASS $Message"
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $differentAccount = $false
    try { Assert-UpdateElevation $identity 'S-1-0-0' } catch { $differentAccount = $_.Exception.Message -match 'different account' }
    Assert $differentAccount 'updater reports a different Windows account separately'
    $permissionIssue = ''
    try { Assert-UpdateElevation $identity $identity.User.Value } catch { $permissionIssue = $_.Exception.Message }
    $isAdmin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole(
        [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    if ($isAdmin) {
        Assert (-not $permissionIssue) 'updater accepts an elevated token from the same account'
    } else {
        Assert ($permissionIssue -match 'did not receive administrator permission') 'updater reports a non-elevated token separately'
    }
} finally { $identity.Dispose() }
function New-TestZip($Path, $Names) {
    $archive = [IO.Compression.ZipFile]::Open($Path, 'Create')
    try {
        foreach ($name in $Names) {
            $entry = $archive.CreateEntry($name)
            $stream = $entry.Open()
            try { $stream.WriteByte(97) } finally { $stream.Dispose() }
        }
    } finally { $archive.Dispose() }
}
function Test-UpdateSuccessDialog($Exe, [switch]$Long) {
    $owner = [Windows.Forms.Form]::new()
    $timer = [Windows.Forms.Timer]::new()
    $testState = @{ Step=0; Error=$null; Height=0 }
    function Get-UpdateReleaseNotes([string]$Tag) {
        if ($Tag -notin @('v3.3.0', 'v3.3.1')) { throw 'Wrong changelog version' }
        $rows = @('## Highlights', '- Added **presets**.', '- Fixed rotation and [OLED details](https://example.test) so both lines can keep showing their widgets during heavy system usage.', '', '-', '  *  ', '')
        if ($Tag -eq 'v3.3.1') { $rows += @(1..30 | ForEach-Object { "- Additional change $_." }) }
        return ($rows -join "`r`n") + "`r`n"
    }
    $tick = [Diagnostics.Stopwatch]::StartNew()
    $timer.Interval = 125
    $timer.add_Tick({
        $dialog = [Windows.Forms.Application]::OpenForms | Where-Object Text -eq 'GGSystemMonitor Update' | Select-Object -First 1
        if (-not $dialog) { return }
        $toggle = $dialog.Controls.Find('ToggleChangelog', $true)[0]
        $notes = $dialog.Controls.Find('ReleaseNotes', $true)[0]
        try {
            if ($tick.Elapsed.TotalSeconds -gt 10) { throw 'Update success dialog did not finish testing.' }
            if ($testState.Step -eq 0) {
                Assert (-not $notes.Visible -and $toggle.AccessibleName -eq 'Show changelog' -and
                    ($dialog.Controls | Where-Object Text -eq 'Updated successfully to 3.3.0!')) 'success opens with its changelog collapsed'
                $testState.Height = $dialog.Height
                $toggle.PerformClick()
                $testState.Step = 1
            } elseif ($testState.Step -eq 1 -and $notes.Controls.Find('ChangelogEntry', $false).Length) {
                $bands = $notes.Controls.Find('ChangelogEntry', $false)
                $labels = @(foreach ($band in $bands) { $band.Controls | Where-Object { $_ -is [Windows.Forms.Label] } })
                $expectedCount = if ($Long) { 32 } else { 2 }
                Assert ($notes.Visible -and $dialog.Height -gt $testState.Height -and $toggle.Text.EndsWith([char]0x25B4) -and
                    $labels.Count -eq $expectedCount -and $labels[1].Text.Contains('OLED details') -and
                    $notes.Controls.Count -eq ($expectedCount + 1)) 'changelog renders headings and text but no empty bullet rows'
                $alternating = $bands[0].BackColor -ne $bands[1].BackColor -and ($bands[0].BackColor -ne $notes.BackColor)
                for ($i = 2; $i -lt $bands.Count; $i++) { $alternating = $alternating -and $bands[$i].BackColor -eq $bands[$i % 2].BackColor }
                Assert $alternating 'every changelog bullet alternates between two tints'
                Assert ($labels[0].Font.Size -gt 9 -and $labels[1].Height -gt $labels[0].Height) 'larger changelog text wraps at the dialog width'
                Assert ($notes.VerticalScroll.Visible -eq $Long.IsPresent -and -not $notes.HorizontalScroll.Visible) 'only an overflowing changelog shows a vertical scrollbar'
                if ($Long) {
                    $wheel = $notes.GetType().GetMethod('OnMouseWheel', [Reflection.BindingFlags]'Instance,NonPublic')
                    [void]$wheel.Invoke($notes, @([Windows.Forms.MouseEventArgs]::new('None', 0, 0, 0, -120)))
                    Assert ($notes.AutoScrollPosition.Y -lt 0) 'mouse wheel scrolls a long changelog vertically'
                    $notes.AutoScrollPosition = [Drawing.Point]::new(0, $notes.DisplayRectangle.Height)
                    Assert ($bands[-1].Bottom -le $notes.ClientSize.Height) 'the last changelog item is reachable'
                } else {
                    $bitmap = [Drawing.Bitmap]::new($dialog.Width, $dialog.Height)
                    try {
                        $dialog.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $bitmap.Width, $bitmap.Height))
                        $bitmap.Save((Join-Path $root 'obj\update-success.png'))
                    } finally { $bitmap.Dispose() }
                }
                $toggle.PerformClick()
                Assert (-not $notes.Visible -and $dialog.Height -eq $testState.Height -and $toggle.Text.EndsWith([char]0x25BE)) 'a second click retracts the dialog and flips the arrow back'
                $testState.Step = 2
                $toggle.PerformClick()
                Assert ($notes.Visible -and $notes.Controls.Find('ChangelogEntry', $false).Length -eq $expectedCount) 'opening the changelog again reuses the loaded notes'
                $dialog.CancelButton.PerformClick()
            }
        } catch {
            $testState.Error = $_
            $dialog.Close()
        }
    })
    try {
        $owner.Show()
        $timer.Start()
        $tag = if ($Long) { 'v3.3.1' } else { 'v3.3.0' }
        Show-UpdateSuccess '3.3.0' $tag $Exe $owner.Handle
        if ($testState.Error) { throw $testState.Error }
        Assert ($testState.Step -eq 2 -and $owner.Visible) 'Close dismisses only the success dialog'
    } finally {
        $timer.Dispose()
        $owner.Dispose()
    }
}

$tempParent = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $env:TEMP).ProviderPath)
$temp = Join-Path $tempParent ('GGSystemMonitor-updater-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
try {
    $workspaceProbe = Join-Path $temp 'not-a-real-update-workspace'
    [void][IO.Directory]::CreateDirectory($workspaceProbe)
    $refused = $false
    try { Remove-UpdateWorkspace $workspaceProbe } catch { $refused = $_.Exception.Message -match 'outside' }
    Assert ($refused -and [IO.Directory]::Exists($workspaceProbe)) 'cleanup refuses a folder outside the update staging area'
    $archive = Join-Path $temp 'allowed.zip'
    $source = Join-Path $temp 'extracted'
    New-TestZip $archive @('GGSystemMonitor/GGSystemMonitor.exe','GGSystemMonitor/settings.json','GGSystemMonitor/GGSystemMonitor.sys','Install.bat')
    $digest = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
    Confirm-ReleaseZip $archive $digest
    $failed = $false
    try { Confirm-ReleaseZip $archive ('0' * 64) } catch { $failed = $_.Exception.Message -match 'SHA-256' }
    Assert $failed 'mismatched ZIP digest prevents installation'
    Expand-ReleaseZip $archive $source
    Assert ((Get-ChildItem -LiteralPath $source -File).Name -eq 'GGSystemMonitor.exe') 'extraction never applies settings or legacy driver files'
    foreach ($badEntries in @(
        @{ Names=@('GGSystemMonitor/../outside.dll'); Text='unsafe' },
        @{ Names=@('GGSystemMonitor/c:payload.dll'); Text='unsafe' },
        @{ Names=@('GGSystemMonitor/CON.dll'); Text='unsafe' },
        @{ Names=@('GGSystemMonitor/x.dll','GGSystemMonitor/X.dll'); Text='duplicate' }
    )) {
        $badZip = Join-Path $temp ([guid]::NewGuid().ToString('N') + '.zip')
        New-TestZip $badZip $badEntries.Names
        $bad = $false
        try { Expand-ReleaseZip $badZip (Join-Path $temp ([guid]::NewGuid().ToString('N'))) } catch { $bad = $_.Exception.Message -match $badEntries.Text }
        Assert $bad ('rejects unsafe archive layout: ' + ($badEntries.Names -join ', '))
    }
    if ($Ui) {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        [Windows.Forms.Application]::EnableVisualStyles()
        $fakeOptions = @{ TargetDir=(Join-Path $root 'tests\bin\Release\net472'); Version='3.3.0' }
        foreach ($fail in $false, $true) {
            $messages = [Collections.Concurrent.ConcurrentQueue[object]]::new()
            $pipeline = [PowerShell]::Create()
            $layoutProbe = [Windows.Forms.Timer]::new()
            $layoutProbe.Interval = 50
            $layout = @{ Observed = $false; Centered = $false; AfterResize = $false }
            $layoutProbe.add_Tick({
                $window = [Windows.Forms.Application]::OpenForms | Where-Object Text -eq 'GGSystemMonitor Update' | Select-Object -First 1
                if (-not $window) { return }
                $track = $window.Controls | Where-Object { $_ -is [Windows.Forms.ProgressBar] }
                if (-not $track) { return }
                $layoutProbe.Stop()
                $layout.Observed = $true
                $layout.Centered = [Math]::Abs($track.Left - ($window.ClientSize.Width - $track.Right)) -le 1
                $original = $window.ClientSize
                $window.ClientSize = [Drawing.Size]::new($original.Width + 64, $original.Height)
                $layout.AfterResize = [Math]::Abs($track.Left - ($window.ClientSize.Width - $track.Right)) -le 1
                $window.ClientSize = $original
                if (-not $fail) {
                    $bitmap = [Drawing.Bitmap]::new($window.Width, $window.Height)
                    try {
                        $window.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0, 0, $bitmap.Width, $bitmap.Height))
                        $bitmap.Save((Join-Path $root 'obj\update-progress.png'))
                    } finally { $bitmap.Dispose() }
                }
            })
            try {
                [void]$pipeline.AddScript({
                    param($Messages, $Fail)
                    $Messages.Enqueue(@{ Percent=30; Message='Downloading the update...' })
                    Start-Sleep -Milliseconds 650
                    if ($Fail) { throw 'Simulated download error' }
                    [pscustomobject]@{ Version='3.3.0'; RestartRequired=$false }
                }).AddArgument($messages).AddArgument($fail)
                $layoutProbe.Start()
                if ($fail) {
                    $failed = $false
                    try { Show-UpdateProgress $fakeOptions $pipeline $messages | Out-Null }
                    catch { $failed = $_.Exception.Message -match 'Simulated download error' }
                    Assert $failed 'progress dialog closes and reports background errors'
                } else {
                    $result = Show-UpdateProgress $fakeOptions $pipeline $messages
                    Assert ($result.Version -eq '3.3.0' -and $messages.IsEmpty) 'progress dialog starts automatically, consumes progress, and closes on success'
                }
                Assert ($layout.Observed -and $layout.Centered -and $layout.AfterResize) 'the live progress track keeps equal left and right margins after sizing'
            } finally { $layoutProbe.Dispose(); $pipeline.Dispose() }
        }
        Test-UpdateSuccessDialog (Join-Path $fakeOptions.TargetDir 'GGSystemMonitor.exe')
        Test-UpdateSuccessDialog (Join-Path $fakeOptions.TargetDir 'GGSystemMonitor.exe') -Long
    }

    if ($Live -or $PublishedZip -or $CandidateZip) {
        if (-not $InstalledExe) { throw 'Pass -InstalledExe with a fixture executable older than the update.' }
        if ($CandidateZip -and ($Live -or $PublishedZip)) { throw 'Test either a candidate ZIP or the published release, not both.' }
        $testExe = (Resolve-Path -LiteralPath $InstalledExe).ProviderPath
        $target = Join-Path $temp 'Existing install'
        [void][IO.Directory]::CreateDirectory($target)
        $exe = Join-Path $target 'GGSystemMonitor.exe'
        [IO.File]::Copy($testExe, $exe)
        [IO.File]::WriteAllText((Join-Path $target 'Uninstall.bat'), 'fixture')
        $settings = '{"ActiveDisplayPresetId":"custom-example","DisplayPresets":[],"OledFont":"Courier New"}'
        [IO.File]::WriteAllText((Join-Path $target 'settings.json'), $settings)

        if ($CandidateZip) {
            $file = Get-Item -LiteralPath $CandidateZip
            if ($file.Name -notmatch '^GGSystemMonitorRelease-V([0-9]+\.[0-9]+\.[0-9]+)\.zip$') { throw 'Use the Windows x64 release ZIP for a candidate test.' }
            $next = $Matches[1]
            $options = @{ TargetDir=$target; Version=$next; Size=$file.Length
                Sha256=(Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
                AssetUrl="https://github.com/DaveTheTopDev/GGSystemMonitor/releases/download/$next/$($file.Name)" }
        } else {
            $release = Invoke-RestMethod 'https://api.github.com/repos/DaveTheTopDev/GGSystemMonitor/releases/tags/3.3.0' -UserAgent 'GGSystemMonitor-Updater-Tests'
            $asset = $release.assets | Where-Object name -eq 'GGSystemMonitorRelease-V3.3.0.zip'
            if (-not $asset -or $asset.digest -notmatch '^sha256:[a-f0-9]{64}$') { throw 'Published 3.3.0 ZIP or digest missing.' }
            Assert ((Get-UpdateReleaseNotes $release.tag_name) -ceq $release.body) 'changelog fetches the real GitHub notes for the version being installed'
            $options = @{
                TargetDir=$target; Version='3.3.0'; AssetUrl=$asset.browser_download_url; Size=$asset.size; Sha256=$asset.digest.Substring(7)
            }
        }
        $messages = [Collections.Concurrent.ConcurrentQueue[object]]::new()
        $workspace = Join-Path $temp ('staging-' + [guid]::NewGuid().ToString('N'))
        function New-UpdateWorkspace { [IO.Directory]::CreateDirectory($workspace).FullName }
        function Remove-UpdateWorkspace([string]$Path) {
            $full = [IO.Path]::GetFullPath($Path)
            if ($full -ne $workspace -or [IO.Path]::GetDirectoryName($full) -ne $temp) { throw 'Invalid test workspace' }
            [IO.Directory]::Delete($full, $true)
        }
        if (-not $Live) {
            $zipPath = if ($CandidateZip) { $CandidateZip } else { $PublishedZip }
            $localZip = (Resolve-Path -LiteralPath $zipPath).ProviderPath
            function Save-ReleaseZip([uri]$Uri, [long]$Size, [string]$Path, $Messages) { [IO.File]::Copy($localZip, $Path) }
        }
        # Run the release's installation copy pipeline with OS-changing
        # operations stubbed out. Do not touch a real install or shortcuts.
        function Install-VerifiedRelease($Source, $Target, $Messages) {
            . (Join-Path $Source 'SetupOperations.ps1')
            function Invoke-OfflinePrerequisites($Path, $OnStatus) {
                [pscustomobject]@{ RestartRequired = $false; Notice = $null }
            }
            function Stop-InstalledMonitor($ExePath, $OnStatus) {}
            function Clear-LegacyAppDriver($InstallDir, $OnStatus) {}
            function New-Item($Path, $ItemType, [switch]$Force) {
                if ($Path -notlike 'HKCU:*') { Microsoft.PowerShell.Management\New-Item @PSBoundParameters }
            }
            function Set-ItemProperty($Path, $Name, $Value, $Type) {}
            function Test-Path($Path, $LiteralPath, $PathType) {
                if ($LiteralPath -notlike '*.lnk') { Microsoft.PowerShell.Management\Test-Path @PSBoundParameters }
            }
            Invoke-AppInstallation @{ SourceDir=$Source; InstallDir=$Target; IsUpdate=$true; IsSameVersion=$false } $Messages
        }
        $oldVersion = Get-UpdateFileVersion $exe
        $oldDigest = $options.Sha256
        if (-not $Live) {
            $options.Sha256 = '0' * 64
            $failed = $false
            try { Invoke-ReleaseUpdate $options $messages | Out-Null } catch { $failed = $_.Exception.Message -match 'SHA-256' }
            Assert ($failed -and (Get-UpdateFileVersion $exe) -eq $oldVersion -and -not [IO.Directory]::Exists($workspace)) 'failed verification leaves the old install untouched and cleans the download'
            $options.Sha256 = $oldDigest
        }
        $result = Invoke-ReleaseUpdate $options $messages
        $expected = [version]$options.Version
        Assert ($oldVersion -lt $expected -and (Get-UpdateFileVersion $exe) -eq $expected -and $result.Version -eq $options.Version) "$oldVersion updates to $expected in an isolated installation"
        Assert ([IO.File]::ReadAllText((Join-Path $target 'settings.json')) -eq $settings) 'update retains the original settings and preset bytes'
        Assert (-not [IO.Directory]::Exists($workspace) -and $messages.Count -ge 8) 'successful update reports progress and removes ZIP and extracted files'
        if ($Live) { Assert ($messages.Count -gt 20) 'updater downloaded the published ZIP through the production GitHub download path' }
    }
} finally {
    $full = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $temp).ProviderPath)
    if ($full -eq $temp -and [IO.Path]::GetDirectoryName($full) -eq $tempParent -and
        [IO.Path]::GetFileName($full) -like 'GGSystemMonitor-updater-test-*') {
        [IO.Directory]::Delete($full, $true)
    }
}
