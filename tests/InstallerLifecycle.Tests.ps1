$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot
function Import-TestFunction($File, $Name) {
    $tokens=$null; $errors=$null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $File),[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
    $function = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
    if (-not $function) { throw "Missing function: $Name" }
    return [scriptblock]::Create($function.Extent.Text.Replace(".AddSeconds(15)", ".AddSeconds(1)"))
}
. (Import-TestFunction "Install.ps1" "Get-ExistingInstallDir")
. (Import-TestFunction "UninstallWorker.ps1" "Remove-GGInstallation")
. (Join-Path $root "SetupOperations.ps1")
$count = 0
function Assert($Value, $Message, $Details = "") {
    if (-not $Value) { throw "$Message $Details".TrimEnd() }
    $script:count++
    Write-Host "PASS $Message"
}
# Windows can expose TEMP using an 8.3 alias (for example RUNNER~1).
# Install detection returns a full path, so build the fixture from the same
# canonical temp root rather than comparing different spellings of one folder.
$tempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $env:TEMP).ProviderPath)
$temp = Join-Path $tempRoot ("GGSystemMonitor-lifecycle-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $temp | Out-Null
$oldLocal = $env:LOCALAPPDATA
$AppName="GGSystemMonitor"; $ExeName="GGSystemMonitor.exe"; $TaskName=$AppName
$UninstallRegKey=Join-Path $temp "registration"
$regKey=$UninstallRegKey
$install=Join-Path $temp "GGSystemMonitor"
$script:taskPresent=$false
function Get-ScheduledTask { param($TaskName,$ErrorAction) if ($script:taskPresent) { return [pscustomobject]@{TaskName=$TaskName} } }
function Unregister-ScheduledTask { param($TaskName,$Confirm,$ErrorAction) $script:taskPresent=$false }
function Find-LegacyDriverServices { param($ExpectedPath,$Pulse) @() }
function Get-Process { param($Name,$ErrorAction) @() }
function Set-Progress { param($Value) }
function Write-UninstallLog { param($Message) }
function Show-UninstallStatus { param($Message) }
function Get-UninstallShortcuts { @(Join-Path $temp "shortcut.lnk") }
try {
    $env:LOCALAPPDATA=$temp
    Assert ((Get-ExistingInstallDir) -eq "") "Missing installation is fresh install"
    New-Item -ItemType Directory -Path $install | Out-Null
    [IO.File]::WriteAllText((Join-Path $install $ExeName), "fixture")
    Assert ((Get-ExistingInstallDir) -eq "") "Stray executable alone does not trigger update"
    [IO.File]::WriteAllText((Join-Path $install "Uninstall.bat"), "fixture")
    $detected = Get-ExistingInstallDir
    Assert ($detected -eq $install) "Existing application with uninstall marker triggers update" "Expected '$install'; detected '$detected'."
    New-Item -ItemType Directory -Path $regKey | Out-Null
    [IO.File]::WriteAllText((Join-Path $temp "shortcut.lnk"), "fixture")
    $script:taskPresent=$true
    Remove-GGInstallation $install
    Assert (-not (Test-Path $install)) "Uninstall removes application folder before success"
    Assert (-not (Test-Path $regKey)) "Uninstall removes registration"
    Assert (-not $script:taskPresent) "Uninstall removes startup task"
    Assert (-not (Test-Path (Join-Path $temp "shortcut.lnk"))) "Uninstall removes shortcuts"
    Assert ((Get-ExistingInstallDir) -eq "") "Install after successful uninstall is fresh install"

    New-Item -ItemType Directory -Path $install,$regKey | Out-Null
    [IO.File]::WriteAllText((Join-Path $install $ExeName), "fixture")
    $driverPath=Join-Path $install 'GGSystemMonitor.sys'
    [IO.File]::WriteAllText($driverPath, "legacy fixture")
    [IO.File]::WriteAllText((Join-Path $install 'Uninstall.bat'), "fixture")
    $script:taskPresent=$true
    $lock=[IO.File]::Open($driverPath,"Open","Read","None")
    $failed=$false
    try { Remove-GGInstallation $install } catch { $failed=$_.Exception.Message -match 'GGSystemMonitor.sys.*Restart Windows' }
    finally { $lock.Dispose() }
    Assert ($failed -and (Test-Path -LiteralPath (Join-Path $install 'Uninstall.bat'))) "Locked legacy driver reports incomplete uninstall and keeps its launcher"
    Assert ((Test-Path -LiteralPath $regKey) -and $script:taskPresent) "Legacy driver failure leaves registration and task intact"
    Remove-GGInstallation $install
    Assert (-not (Test-Path -LiteralPath $install)) "Uninstall retry succeeds after legacy lock is released"
    New-Item -ItemType Directory -Path $install,$regKey | Out-Null
    [IO.File]::WriteAllText((Join-Path $install $ExeName), "fixture")
    $lock = [IO.File]::Open((Join-Path $install $ExeName), "Open", "Read", "None")
    $failed=$false
    try { Remove-GGInstallation $install } catch { $failed=$true } finally { $lock.Dispose() }
    Assert $failed "Locked executable produces failure, not false success"
    Assert (Test-Path $regKey) "Failed deletion retains registration for recovery"

    # Exercise the shipped batch file with harmless scripts. No UAC or system changes.
    $bundle = Join-Path $temp 'extracted release (test) & setup!'
    $payload = New-Item -ItemType Directory -Path (Join-Path $bundle "GGSystemMonitor")
    $entry = Join-Path $payload.FullName "Install.ps1"
    Copy-Item -LiteralPath (Join-Path $root "Install.bat") -Destination $bundle
    Push-Location -LiteralPath $bundle
    try {
        $output = & $env:ComSpec /d /c 'Install.bat <nul 2>&1' | Out-String
        Assert ($LASTEXITCODE -eq 1 -and $output.Contains($entry)) "Missing setup reports the full path and fails"
        Set-Content -LiteralPath $entry -Value 'Write-Output "Wizard fixture"; exit 0'
        $output = & $env:ComSpec /d /c 'Install.bat <nul 2>&1' | Out-String
        Assert ($LASTEXITCODE -eq 0 -and $output.Contains("Wizard fixture")) "Successful launch runs setup and returns success"
        Set-Content -LiteralPath $entry -Value 'Write-Output "Startup failure fixture"; exit 37'
        $output = & $env:ComSpec /d /c 'Install.bat <nul 2>&1' | Out-String
        Assert ($LASTEXITCODE -eq 37 -and $output.Contains("Startup failure fixture") -and $output.Contains("GGSystemMonitor-install.log")) "Setup failure retains diagnostics and the child exit code"
        Set-Content -LiteralPath $entry -Value 'if ('
        $output = & $env:ComSpec /d /c 'Install.bat <nul 2>&1' | Out-String
        Assert ($LASTEXITCODE -ne 0 -and $output.Contains("Install.ps1") -and $output.Contains("exited with code")) "PowerShell startup errors reach the launcher before setup can log"
    } finally { Pop-Location }

    # Launch a self-closing WinForms fixture with the release launcher's actual
    # PowerShell options. This exercises the window boundary without elevation.
    $launcher = Join-Path $bundle "Setup.exe"
    $compiler = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe"
    & $compiler /nologo /target:winexe /platform:anycpu /reference:System.Windows.Forms.dll "/out:$launcher" (Join-Path $root "InstallerLauncher.cs")
    Assert ($LASTEXITCODE -eq 0) "Windowed setup launcher builds"
    foreach ($version in @('3.3.0.0', '3.3.0.1')) {
        $metadata = Join-Path $temp 'Version.cs'
        $versionFile = Join-Path $temp "$version.dll"
        Set-Content -LiteralPath $metadata -Value ('[assembly: System.Reflection.AssemblyFileVersion("' + $version + '")]')
        & $compiler /nologo /target:library "/out:$versionFile" $metadata
        if ($LASTEXITCODE) { throw "Version fixture build failed" }
    }
    Assert ((Get-AppVersion (Join-Path $temp '3.3.0.0.dll')) -eq '3.3.0' -and
        (Get-AppVersion (Join-Path $temp '3.3.0.1.dll')) -eq '3.3.0.1') "Update and Repair distinguish nonzero fork revisions from legacy builds"
    $image = [IO.File]::ReadAllBytes($launcher)
    $pe = [BitConverter]::ToInt32($image, 60)
    Assert ([BitConverter]::ToUInt16($image, $pe + 24 + 68) -eq 2) "Setup.exe uses the Windows GUI subsystem"
    @'
param([string]$ExpectedUserSid)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type 'public static class ConsoleProbe { [System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow(); }'
$form = New-Object Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.StartPosition = 'Manual'
$form.Location = New-Object Drawing.Point(-10000,-10000)
$form.Add_Shown({
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'wizard-check.txt'), "$($form.Visible)|$([ConsoleProbe]::GetConsoleWindow())|$ExpectedUserSid")
    $form.Close()
})
$form.ShowDialog() | Out-Null
$form.Dispose()
'@ | Set-Content -LiteralPath $entry
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $launcherType = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($launcher)).GetType("InstallerLauncher")
    $runWizard = $launcherType.GetMethod("RunWizard", [Reflection.BindingFlags]'Static,NonPublic')
    Assert ($runWizard.Invoke($null, [string[]]@($entry, $sid)) -eq 0) "Windowed launcher waits for the wizard"
    Assert ([IO.File]::ReadAllText((Join-Path $payload.FullName 'wizard-check.txt')) -eq "True|0|$sid") "Wizard appears with no attached console and receives the initiating user's SID"

    & {
        . (Import-TestFunction "Install.ps1" "Start-ElevatedSetup")
        $windowsPowerShell = "fixture"
        $child = [pscustomobject]@{ Waited = $false; ExitCode = 37 }
        $child | Add-Member ScriptMethod WaitForExit { $this.Waited = $true }
        $child | Add-Member ScriptMethod Dispose {}
        function Start-Process { param($FilePath, $ArgumentList, $Verb, [switch]$PassThru, $ErrorAction) $child }
        Assert ((Start-ElevatedSetup "test" -WaitForWizard) -eq 37 -and $child.Waited) "Elevated wizard exit status reaches the launcher"
        $child.Waited = $false
        Assert ((Start-ElevatedSetup "test") -eq 0 -and -not $child.Waited) "Background uninstall still detaches"
    }
    $worker=Get-Content (Join-Path $root "UninstallWorker.ps1") -Raw
    Assert ($worker -notmatch 'cmd.exe|rmdir') "No delayed cross-shell cleanup"

    # Exercise the actual setup pipeline in a separate runspace. Fake system
    # registration/driver operations; use real files/locks in temporary folders.
    $tokens=$null; $errors=$null
    $setupAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root "Install.ps1"), [ref]$tokens, [ref]$errors)
    $addScript = $setupAst.Find({ param($n)
        $n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq "AddScript"
    }, $true)
    $workerScript = $addScript.Arguments[0].ScriptBlock.GetScriptBlock().ToString()
    $source = Join-Path $temp "offline bundle"
    $target = Join-Path $temp "test install"
    New-Item -ItemType Directory -Path $source,$target | Out-Null
    Copy-Item (Join-Path $root "SetupOperations.ps1") $source
    Set-Content -LiteralPath (Join-Path $source $ExeName) "new version"
    Set-Content -LiteralPath (Join-Path $target $ExeName) "old version"
    Set-Content -LiteralPath (Join-Path $source "settings.json") "defaults"
    Set-Content -LiteralPath (Join-Path $target "settings.json") "user settings"
    @'
function Invoke-OfflinePrerequisites($Path,$OnStatus) {
    & $OnStatus "Mock PawnIO is running"
    if ($Options.FailPrerequisite) { throw "Simulated prerequisite timeout" }
    Start-Sleep -Milliseconds 500
    [pscustomobject]@{ RestartRequired=$false; Notice="Simulated PawnIO conflict" }
}
function Get-Process { param($Name,$ErrorAction) @() }
function Test-Path {
    param($Path,$LiteralPath,$PathType)
    if ($LiteralPath -like '*.lnk' -or $LiteralPath -like 'HKLM:*') { return $false }
    Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}
function New-Item {
    param($Path,$ItemType,[switch]$Force)
    if ($Path -like 'HKCU:*') { return }
    Microsoft.PowerShell.Management\New-Item @PSBoundParameters
}
function Set-ItemProperty { param($Path,$Name,$Value,$Type) }
'@ | Set-Content -LiteralPath (Join-Path $source "Prerequisites.ps1")

    function Invoke-TestSetup([bool]$FailPrerequisite) {
        $options=@{ SourceDir=$source; InstallDir=$target; IsUpdate=$true; IsSameVersion=$false; FailPrerequisite=$FailPrerequisite }
        $messages = New-Object 'Collections.Concurrent.ConcurrentQueue[object]'
        $runspace = [RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = "STA"
        $runspace.ThreadOptions = "ReuseThread"
        $runspace.Open()
        $pipeline = [PowerShell]::Create()
        $pipeline.Runspace = $runspace
        try {
            [void]$pipeline.AddScript($workerScript).AddArgument($options).AddArgument($messages)
            $pending = $pipeline.BeginInvoke()
            if (-not $pending.AsyncWaitHandle.WaitOne(10000)) { throw "Test worker took too long" }
            $result = @($pipeline.EndInvoke($pending))
            if ($pipeline.Streams.Error.Count) { throw $pipeline.Streams.Error[0] }
            if ($result.Count -ne 1) { throw "Expected one result from setup" }
            return @{ Result=$result[0]; StageCount=$messages.Count }
        } finally { $pipeline.Dispose(); $runspace.Dispose() }
    }
    $workerFailed=$false
    try { Invoke-TestSetup $true | Out-Null } catch { $workerFailed = $_.Exception.Message -match "Simulated prerequisite timeout" }
    Assert $workerFailed "Prerequisite failure reaches setup as a terminating error"
    Assert ((Get-Content -LiteralPath (Join-Path $target $ExeName) -Raw).Trim() -eq "old version") "Prerequisite failure does not modify the installed app"
    $locked = [IO.File]::Open((Join-Path $target $ExeName), "Open", "Read", "None")
    $workerFailed=$false
    try { Invoke-TestSetup $false | Out-Null } catch { $workerFailed = $_.Exception.Message -match 'Cannot replace' }
    finally { $locked.Dispose() }
    Assert $workerFailed "Update detects a locked EXE before copy"
    $completed = Invoke-TestSetup $false
    Assert ($completed.StageCount -ge 7 -and $completed.Result.Notice -eq "Simulated PawnIO conflict") "Background setup returns stage progress and preserves the nonfatal notice"
    Assert ((Get-Content -LiteralPath (Join-Path $target $ExeName) -Raw).Trim() -eq "new version") "Background update actually replaces the payload"
    Assert ((Get-Content -LiteralPath (Join-Path $target "settings.json") -Raw).Trim() -eq "user settings") "Background update preserves settings"
    $oldDriver=Join-Path $target 'GGSystemMonitor.sys'
    Set-Content -LiteralPath $oldDriver 'old legacy file'
    Set-Content -LiteralPath (Join-Path $source 'GGSystemMonitor.sys') 'must not be copied'
    Set-Content -LiteralPath (Join-Path $target 'other.sys') 'do not remove'
    $locked=[IO.File]::Open($oldDriver,"Open","Read","None")
    try { $completed=Invoke-TestSetup $false } finally { $locked.Dispose() }
    Assert ($completed.Result.Notice -match 'Legacy driver cleanup is incomplete.*GGSystemMonitor.sys') "Update completes with warning when the obsolete driver cannot be deleted"
    Assert (((Get-Content -LiteralPath $oldDriver -Raw).Trim() -eq 'old legacy file') -and (Test-Path -LiteralPath (Join-Path $target 'other.sys'))) "Update does not copy legacy driver or touch unrelated drivers"
    $completed=Invoke-TestSetup $false
    Assert (-not (Test-Path -LiteralPath $oldDriver)) "Update retries and removes obsolete driver after the lock clears"
    Write-Host "PASS TOTAL $count installer lifecycle tests"
} finally {
    $env:LOCALAPPDATA=$oldLocal
    $resolved = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $temp).ProviderPath)
    if ($resolved -eq $temp -and (Split-Path $resolved -Parent) -eq $tempRoot -and
        (Split-Path $resolved -Leaf) -like "GGSystemMonitor-lifecycle-*") {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
