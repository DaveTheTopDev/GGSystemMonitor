param(
    [string]$TargetDir, [int]$ParentPid, [string]$ExpectedUserSid, [string]$Version,
    [string]$AssetUrl, [string]$Sha256, [long]$Size, [string]$Tag, [switch]$FunctionsOnly
)

function New-UpdateWorkspace {
    $root = Join-Path ([Environment]::GetFolderPath('Windows')) 'Temp'
    if ((Get-Item -LiteralPath $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Windows Temp is redirected. Update using the installer instead.'
    }
    $path = Join-Path $root ('GGSystemMonitor.Update.' + [guid]::NewGuid().ToString('N'))
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-32-544', 'S-1-5-18') {
        $admin = [Security.Principal.SecurityIdentifier]::new($sid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $admin, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    [IO.Directory]::CreateDirectory($path, $acl).FullName
}

function Remove-UpdateWorkspace([string]$Path) {
    $root = [IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath('Windows')) 'Temp'))
    $full = [IO.Path]::GetFullPath($Path)
    if ([IO.Path]::GetDirectoryName($full) -ne $root -or
        ((Get-Item -LiteralPath $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        [IO.Path]::GetFileName($full) -notmatch '\AGGSystemMonitor\.Update\.[a-f0-9]{32}\z' -or
        ((Get-Item -LiteralPath $full -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Refused to clean a path outside the update workspace.'
    }
    [IO.Directory]::Delete($full, $true)
}

function Save-ReleaseZip([uri]$Uri, [long]$Size, [string]$Path, $Messages) {
    if ($Size -le 0 -or $Size -gt 512MB -or
        $Uri.OriginalString -cnotmatch '\Ahttps://github\.com/DaveTheTopDev/GGSystemMonitor/releases/download/[vV]?[0-9]+\.[0-9]+\.[0-9]+/GGSystemMonitor[A-Za-z0-9.-]+\.zip\z') {
        throw 'The release download address or size is invalid.'
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $response = $null
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        for ($i = 0; $i -lt 5; $i++) {
            if ($Uri.Scheme -ne 'https' -or -not $Uri.IsDefaultPort -or $Uri.UserInfo -or
                $Uri.Host -notin @('github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com')) {
                throw 'GitHub redirected the download to an unexpected server.'
            }
            $request = [Net.HttpWebRequest][Net.WebRequest]::Create($Uri)
            $request.AllowAutoRedirect = $false
            $request.UserAgent = 'GGSystemMonitor-Updater'
            $request.Timeout = 20000
            $request.ReadWriteTimeout = 20000
            $response = $request.GetResponse()
            $status = [int]$response.StatusCode
            if ($status -eq 200) { break }
            if ($status -notin @(301, 302, 303, 307, 308) -or -not $response.Headers['Location']) {
                throw "Unexpected download response: HTTP $status."
            }
            $Uri = [uri]::new($Uri, $response.Headers['Location'])
            $response.Dispose()
            $response = $null
        }
        if (-not $response) { throw 'Too many GitHub download redirects.' }
        if ($response.ContentLength -ge 0 -and $response.ContentLength -ne $Size) { throw 'Unexpected download size.' }
        $inputStream = $response.GetResponseStream()
        $file = $null
        try {
            $file = [IO.File]::Open($Path, 'CreateNew', 'Write', 'None')
            $buffer = New-Object byte[] 65536
            $received = 0L
            $last = -1
            while (($n = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $received += $n
                if ($received -gt $Size -or $clock.Elapsed.TotalMinutes -gt 10) { throw 'The download exceeded its size or time limit.' }
                $file.Write($buffer, 0, $n)
                $percent = [int][Math]::Floor(45.0 * $received / $Size)
                if ($percent -ne $last) {
                    $last = $percent
                    $Messages.Enqueue(@{ Percent = $percent; Message = ("Downloading update ({0:N0} / {1:N0} MB)..." -f ($received/1MB), ($Size/1MB)) })
                }
            }
            if ($received -ne $Size) { throw 'The download ended before the complete ZIP was received.' }
        } finally {
            if ($file) { $file.Dispose() }
            $inputStream.Dispose()
        }
    } finally { if ($response) { $response.Dispose() } }
}

function Confirm-ReleaseZip([string]$Zip, [string]$Sha256) {
    if ($Sha256 -notmatch '\A[0-9a-f]{64}\z' -or (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash -ne $Sha256) {
        throw 'The update ZIP did not match the SHA-256 digest published by GitHub. Nothing was installed.'
    }
}

function Expand-ReleaseZip([string]$Zip, [string]$Destination) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $root = [IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $total = 0L
        if ($archive.Entries.Count -gt 512) { throw 'The update contains too many files.' }
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if ($name -notmatch '\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*/?\z' -or
                $name -match '(?:^|/)(?:\.|\.\.|[^/]+\.)(?:/|$)' -or
                $name -match '(?:^|/)(?:CON|AUX|PRN|NUL|COM[0-9]|LPT[0-9])(?:[./]|$)' -or
                (($entry.ExternalAttributes -shr 16) -band 61440) -eq 40960 -or
                ($entry.ExternalAttributes -band 1024)) {
                throw 'The update contains an unsafe archive entry.'
            }
            if ($name.EndsWith('/') -or -not $name.StartsWith('GGSystemMonitor/', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $relative = $name.Substring('GGSystemMonitor/'.Length)
            if ($relative -notmatch '\A(?:GGSystemMonitor\.exe(?:\.config)?|[A-Za-z0-9._-]+\.(?:dll|ico|ps1)|LICENSE|README\.md|THIRD-PARTY-NOTICES\.md|Prerequisites/[A-Za-z0-9._-]+\.(?:exe|zip))\z') {
                continue # Do not install settings, legacy drivers, logs or unrelated archive files.
            }
            $file = [IO.Path]::GetFullPath((Join-Path $root $relative))
            $total += $entry.Length
            if (-not $file.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or -not $seen.Add($file) -or $total -gt 1GB) {
                throw 'The update contains duplicate files or exceeds the extraction limit.'
            }
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $file, $false)
        }
    } finally { $archive.Dispose() }
}

function Get-UpdateFileVersion([string]$Exe) {
    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($Exe)
    [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart)
}

function Get-UpdateBinaryMachine([string]$Exe) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Exe))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw 'Invalid update executable.' }
        $reader.BaseStream.Position = 0x3c
        $reader.BaseStream.Position = $reader.ReadInt32()
        if ($reader.ReadUInt32() -ne 0x4550) { throw 'Invalid update executable.' }
        $reader.ReadUInt16()
    } finally { $reader.Dispose() }
}

function Assert-UpdateTarget([string]$Target, [version]$Next) {
    if ($Target -notmatch '^[A-Za-z]:\\') { throw 'Updates require an installation on a local drive.' }
    $exe = Join-Path $Target 'GGSystemMonitor.exe'
    foreach ($path in @($exe, (Join-Path $Target 'Uninstall.bat'))) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'The installation path is invalid.' }
    }
    for ($dir = [IO.DirectoryInfo]::new($Target); $dir; $dir = $dir.Parent) {
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The installation is in a redirected folder. Use the installer instead.' }
    }
    if ((Get-UpdateFileVersion $exe) -ge $Next) { throw 'This installation is already up to date.' }
}

function Install-VerifiedRelease($Source, $Target, $Messages) {
    . (Join-Path $Source 'Prerequisites.ps1')
    . (Join-Path $Source 'SetupOperations.ps1')
    Invoke-AppInstallation @{
        SourceDir = $Source; InstallDir = $Target; IsUpdate = $true; IsSameVersion = $false
        AutoStart = $false; StartMenu = $false; Desktop = $false
    } $Messages
}

function Invoke-ReleaseUpdate($Options, $Messages) {
    $ErrorActionPreference = 'Stop'
    $target = [IO.Path]::GetFullPath($Options.TargetDir)
    $next = [version]$Options.Version
    Assert-UpdateTarget $target $next
    $workspace = New-UpdateWorkspace
    try {
        $zip = Join-Path $workspace 'release.zip'
        $source = Join-Path $workspace 'Payload'
        Save-ReleaseZip $Options.AssetUrl $Options.Size $zip $Messages
        $Messages.Enqueue(@{ Percent = 46; Message = 'Verifying the downloaded ZIP...' })
        Confirm-ReleaseZip $zip $Options.Sha256
        $Messages.Enqueue(@{ Percent = 50; Message = 'Extracting the verified update...' })
        Expand-ReleaseZip $zip $source
        foreach ($name in 'GGSystemMonitor.exe', 'GGSystemMonitor.exe.config', 'Install.ps1', 'Prerequisites.ps1', 'SetupOperations.ps1', 'UninstallWorker.ps1') {
            if (-not [IO.File]::Exists((Join-Path $source $name))) { throw "The update is missing $name." }
        }
        $newExe = Join-Path $source 'GGSystemMonitor.exe'
        $currentExe = Join-Path $target 'GGSystemMonitor.exe'
        if ((Get-UpdateFileVersion $newExe) -ne $next) { throw 'The update ZIP contains the wrong app version.' }
        Assert-UpdateTarget $target $next
        if ((Get-UpdateBinaryMachine $newExe) -ne (Get-UpdateBinaryMachine $currentExe)) {
            throw 'The downloaded update is for a different CPU architecture.'
        }
        $Messages.Enqueue(@{ Percent = 55; Message = 'Installing the update...' })
        $result = Install-VerifiedRelease $source $target $Messages
        if ((Get-UpdateFileVersion (Join-Path $target 'GGSystemMonitor.exe')) -ne $next) { throw 'The installed version could not be verified.' }
        $result
    } finally { Remove-UpdateWorkspace $workspace }
}

function Show-UpdateProgress($Options, $Power, $Messages) {
    $title = 'GGSystemMonitor Update'
    $form = $null
    $timer = $null
    $bodyFont = $null
    $headerFont = $null
    $icon = $null
    try {
        $state = @{ Busy = $true; Result = $null; Failure = $null }
        $form = [Windows.Forms.Form]::new()
        $form.Text = $title
        $form.StartPosition = 'CenterScreen'
        $form.FormBorderStyle = 'FixedDialog'
        $form.MinimizeBox = $false
        $form.MaximizeBox = $false
        $form.BackColor = [Drawing.Color]::FromArgb(245, 245, 248)
        $bodyFont = [Drawing.Font]::new('Segoe UI', 9)
        $form.Font = $bodyFont
        $form.AutoScaleMode = 'Font'
        $form.ClientSize = [Drawing.Size]::new(466, 193)
        $innerWidth = $form.ClientSize.Width - 36
        $icon = [Drawing.Icon]::ExtractAssociatedIcon((Join-Path $Options.TargetDir 'GGSystemMonitor.exe'))
        $form.Icon = $icon
        $header = [Windows.Forms.Label]::new()
        $header.Text = "Updating to version $($Options.Version)"
        $header.Dock = 'Top'
        $header.Height = 62
        $header.Padding = [Windows.Forms.Padding]::new(18, 0, 0, 0)
        $header.TextAlign = 'MiddleLeft'
        $headerFont = [Drawing.Font]::new('Segoe UI', 13, [Drawing.FontStyle]::Bold)
        $header.Font = $headerFont
        $header.BackColor = [Drawing.Color]::FromArgb(18, 18, 28)
        $header.ForeColor = [Drawing.Color]::White
        $status = [Windows.Forms.Label]::new()
        $status.SetBounds(18, 81, $innerWidth, 28)
        $status.Text = 'Connecting to GitHub...'
        $bar = [Windows.Forms.ProgressBar]::new()
        $bar.SetBounds(18, 112, $innerWidth, 16)
        $bar.AccessibleName = 'Update progress'
        $note = [Windows.Forms.Label]::new()
        $note.SetBounds(18, 146, $innerWidth, 29)
        $note.Text = 'Settings and presets will be kept.'
        $note.ForeColor = [Drawing.Color]::FromArgb(75, 75, 95)
        $form.Controls.AddRange(@($header, $status, $bar, $note))
        foreach ($control in $status, $bar, $note) { $control.Anchor = 'Top, Left, Right' }
        $form.add_FormClosing({ param($sender, $eventArgs) if ($state.Busy) { $eventArgs.Cancel = $true } })

        $job = $power.BeginInvoke()
        $timer = [Windows.Forms.Timer]::new()
        $timer.Interval = 125
        $timer.add_Tick({
            $entry = $null
            while ($messages.TryDequeue([ref]$entry)) {
                $percent = if ($bar.Value -ge 55) { 55 + [int]($entry.Percent * 0.44) } else { $entry.Percent }
                $bar.Value = [Math]::Max($bar.Value, [Math]::Min(99, $percent))
                $status.Text = $entry.Message
            }
            if ($job.IsCompleted) {
                $timer.Stop()
                try {
                    $state.Result = $power.EndInvoke($job) | Select-Object -Last 1
                    if (-not $state.Result) { throw 'The updater did not return a result.' }
                    $bar.Value = 100
                } catch { $state.Failure = $_ }
                $state.Busy = $false
                $form.Close()
            }
        })
        $timer.Start()
        [void]$form.ShowDialog()
        if ($state.Failure) { throw $state.Failure }
        $state.Result
    } finally {
        if ($timer) { $timer.Dispose() }
        if ($form) { $form.Dispose() }
        if ($icon) { $icon.Dispose() }
        if ($headerFont) { $headerFont.Dispose() }
        if ($bodyFont) { $bodyFont.Dispose() }
    }
}


function Get-UpdateReleaseNotes([string]$Tag) {
    if ($Tag -cnotmatch '\A[vV]?[0-9]+\.[0-9]+\.[0-9]+\z') { return '' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/DaveTheTopDev/GGSystemMonitor/releases/tags/$Tag" `
        -UserAgent 'GGSystemMonitor-Updater' -TimeoutSec 8 -MaximumRedirection 0 -UseBasicParsing -ErrorAction Stop
    if ($release.tag_name -ceq $Tag -and $release.body -is [string]) { $release.body }
}

function Format-UpdateNotes($Box, [string]$Markdown, $Bold) {
    $Box.SuspendLayout()
    while ($Box.Controls.Count) { $Box.Controls[0].Dispose() }
    $Box.AutoScrollPosition = [Drawing.Point]::Empty
    $width = $Box.Width - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth - 6
    $y = 0
    $stripeIndex = 0
    foreach ($row in ($Markdown -split '\r?\n')) {
        $line = $row.Trim()
        $heading = $line -match '^#{1,6}(?:\s+|$)'
        $bullet = $line -match '^[-*+](?:\s+|$)'
        $line = $line -replace '^(?:#{1,6}|[-*+])(?:\s+|$)', '' -replace '\[([^\]]+)\]\([^)]+\)', '$1' `
            -replace '\*\*([^*]+)\*\*|__([^_]+)__|`([^`]+)`', '$1$2$3'
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $x = if ($bullet) { 22 } else { 3 }
        $parent = $Box
        $rowTop = $y
        if ($bullet) {
            $parent = [Windows.Forms.Panel]::new()
            $parent.Name = 'ChangelogEntry'
            $parent.SetBounds(0, $y, $width, 1)
            $parent.BackColor = if ($stripeIndex++ % 2 -eq 0) { [Drawing.Color]::FromArgb(237, 240, 246) } else { [Drawing.Color]::FromArgb(229, 235, 244) }
            $Box.Controls.Add($parent)
            $rowTop = 6
            $dot = [Windows.Forms.Panel]::new()
            $dot.BackColor = [Drawing.Color]::FromArgb(39, 108, 174)
            $dot.SetBounds(8, $rowTop + [int]($Box.Font.Height / 2) - 2, 5, 5)
            $parent.Controls.Add($dot)
        }
        $label = [Windows.Forms.Label]::new()
        $label.AutoSize = $true
        $label.UseMnemonic = $false
        $label.Location = [Drawing.Point]::new($x, $rowTop)
        $label.MaximumSize = [Drawing.Size]::new([Math]::Max(1, $width - $x - 8), 0)
        $label.Text = $line
        if ($heading) {
            $label.Font = $Bold
            $label.ForeColor = [Drawing.Color]::FromArgb(26, 68, 110)
        }
        $parent.Controls.Add($label)
        $height = $label.PreferredHeight + 11
        if ($bullet) { $parent.Height = $height; $height += 3 }
        $y += $height
    }
    $Box.AutoScrollMinSize = [Drawing.Size]::new(0, $y)
    $Box.ResumeLayout()
}

function Show-UpdateSuccess([string]$Version, [string]$Tag, [string]$Exe, [IntPtr]$OwnerHandle) {
    $form = [Windows.Forms.Form]::new()
    $form.Text = 'GGSystemMonitor Update'
    $form.FormBorderStyle = 'FixedDialog'
    $form.StartPosition = 'CenterScreen'
    $form.MinimizeBox = $false
    $form.MaximizeBox = $false
    $form.ShowInTaskbar = $false
    $form.BackColor = [Drawing.Color]::FromArgb(245, 245, 248)
    $bodyFont = [Drawing.Font]::new('Segoe UI', 9)
    $titleFont = [Drawing.Font]::new('Segoe UI', 13, [Drawing.FontStyle]::Bold)
    $notesFont = [Drawing.Font]::new('Segoe UI', 10.5)
    $bold = [Drawing.Font]::new('Segoe UI', 11.5, [Drawing.FontStyle]::Bold)
    $icon = [Drawing.Icon]::ExtractAssociatedIcon($Exe)
    $form.Icon = $icon
    $form.Font = $bodyFont
    $form.AutoScaleMode = 'Font'
    $form.ClientSize = [Drawing.Size]::new(474, 116)
    $header = [Windows.Forms.Label]::new()
    $header.Text = "Updated successfully to $Version!"
    $header.Dock = 'Top'
    $header.Height = 64
    $header.Padding = [Windows.Forms.Padding]::new(16, 0, 0, 0)
    $header.TextAlign = 'MiddleLeft'
    $header.BackColor = [Drawing.Color]::FromArgb(18, 18, 28)
    $header.ForeColor = [Drawing.Color]::White
    $header.Font = $titleFont
    $notes = [Windows.Forms.UserControl]::new()
    $notes.Name = 'ReleaseNotes'
    $notes.AccessibleName = 'Release notes'
    $notes.Visible = $false
    $notes.AutoScroll = $true
    $notes.Font = $notesFont
    $notes.Dock = 'Fill'
    $notes.ForeColor = [Drawing.Color]::FromArgb(34, 38, 54)
    $content = [Windows.Forms.Panel]::new()
    $content.Dock = 'Fill'
    $content.Padding = [Windows.Forms.Padding]::new(16, 12, 16, 12)
    $content.Controls.Add($notes)
    $footer = [Windows.Forms.Panel]::new()
    $footer.Dock = 'Bottom'
    $footer.Height = 50
    $footer.Width = $form.ClientSize.Width
    $footer.BackColor = [Drawing.Color]::FromArgb(232, 234, 240)
    $toggle = [Windows.Forms.Button]::new()
    $toggle.Name = 'ToggleChangelog'
    $toggle.Text = 'Changelog  ' + [char]0x25BE
    $toggle.AccessibleName = 'Show changelog'
    $toggle.SetBounds(16, 10, 116, 30)
    $close = [Windows.Forms.Button]::new()
    $close.Text = 'Close'
    $close.DialogResult = 'Cancel'
    $close.SetBounds(364, 10, 94, 30)
    $close.Anchor = 'Top, Right'
    $close.FlatStyle = 'Flat'
    $close.FlatAppearance.BorderSize = 0
    $close.BackColor = [Drawing.Color]::FromArgb(0, 100, 185)
    $close.ForeColor = [Drawing.Color]::White
    $footer.Controls.AddRange(@($toggle, $close))
    $form.Controls.AddRange(@($content, $header, $footer))
    $form.CancelButton = $close
    $form.ActiveControl = $close

    $state = @{ Expanded = $false; Power = $null; Job = $null; CollapsedHeight = 0 }
    $fitNotes = {
        $area = [Windows.Forms.Screen]::FromControl($form).WorkingArea
        $wanted = [Math]::Max(64, $notes.AutoScrollMinSize.Height + $content.Padding.Vertical)
        $limit = $area.Height - ($form.Height - $form.ClientSize.Height) - 12
        $height = [Math]::Min($state.CollapsedHeight + [Math]::Min(318, $wanted), $limit)
        $form.ClientSize = [Drawing.Size]::new($form.ClientSize.Width, [Math]::Max($state.CollapsedHeight, $height))
        $form.Top = [Math]::Max($area.Top, [Math]::Min($form.Top, $area.Bottom - $form.Height))
    }
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 100
    $timer.add_Tick({
        if (-not $state.Job.IsCompleted) { return }
        $timer.Stop()
        try {
            $text = [string]($state.Power.EndInvoke($state.Job) | Select-Object -First 1)
            Format-UpdateNotes $notes $text $bold
            if (-not $notes.Controls.Count) { Format-UpdateNotes $notes 'No release notes were published for this update.' $bold }
        } catch { Format-UpdateNotes $notes 'Release notes could not be loaded from GitHub.' $bold }
        if ($state.Expanded) { & $fitNotes }
    })
    $toggle.add_Click({
        $state.Expanded = -not $state.Expanded
        $toggle.Text = 'Changelog  ' + [char]$(if ($state.Expanded) { 0x25B4 } else { 0x25BE })
        $toggle.AccessibleName = if ($state.Expanded) { 'Hide changelog' } else { 'Show changelog' }
        if ($state.Expanded) {
            $state.CollapsedHeight = $form.ClientSize.Height
            $notes.Visible = $true
            if (-not $state.Power) {
                Format-UpdateNotes $notes 'Loading release notes...' $bold
                $state.Power = [PowerShell]::Create()
                $definition = (Get-Command Get-UpdateReleaseNotes -CommandType Function).Definition
                [void]$state.Power.AddScript(('param($Tag); function Get-UpdateReleaseNotes {' + $definition + '}; Get-UpdateReleaseNotes $Tag')).AddArgument($Tag)
                $state.Job = $state.Power.BeginInvoke()
                $timer.Start()
            }
            & $fitNotes
        } else {
            $notes.Visible = $false
            $form.ClientSize = [Drawing.Size]::new($form.ClientSize.Width, $state.CollapsedHeight)
        }
    })
    try {
        $owner = $null
        if ($OwnerHandle -ne [IntPtr]::Zero) {
            try {
                Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @'
public sealed class GGUpdateOwner : System.Windows.Forms.IWin32Window {
    public System.IntPtr Handle { get; private set; }
    public GGUpdateOwner(System.IntPtr handle) { Handle = handle; }
}
'@
                $owner = [GGUpdateOwner]::new($OwnerHandle)
                $form.StartPosition = 'CenterParent'
            } catch { $owner = $null }
        }
        if ($owner) { [void]$form.ShowDialog($owner) } else { [void]$form.ShowDialog() }
    } finally {
        $timer.Dispose()
        if ($state.Power) { $state.Power.Dispose() }
        $form.Dispose()
        $icon.Dispose()
        $bold.Dispose()
        $notesFont.Dispose()
        $titleFont.Dispose()
        $bodyFont.Dispose()
    }
}

function Assert-UpdateElevation([Security.Principal.WindowsIdentity]$Identity, [string]$ExpectedUserSid) {
    if ($Identity.User.Value -ne $ExpectedUserSid) {
        throw 'Windows approved the update under a different account. Use the release installer instead.'
    }
    $principal = [Security.Principal.WindowsPrincipal]::new($Identity)
    # The string "Administrator" refers to a user account, not the Administrators group.
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'The updater did not receive administrator permission. Reopen Settings and approve the Windows prompt.'
    }
}

function Start-UpdateWindow($Options, [int]$ParentPid, [string]$ExpectedUserSid) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()
    $title = 'GGSystemMonitor Update'
    $mutex = $null
    $ownsMutex = $false
    $power = $null
    $result = $null
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        try { Assert-UpdateElevation $identity $ExpectedUserSid }
        finally { $identity.Dispose() }
        $mutex = [Threading.Mutex]::new($false, 'Local\GGSystemMonitor.Setup')
        try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw 'Another GGSystemMonitor setup is running. Close it and try again.' }
        $parent = Get-Process -Id $ParentPid -ErrorAction SilentlyContinue
        if ($parent) {
            try {
                if (-not $parent.WaitForExit(15000)) { throw 'Settings did not close. Close it and try the update again.' }
            } finally { $parent.Dispose() }
        }
        $messages = [Collections.Concurrent.ConcurrentQueue[object]]::new()
        $power = [PowerShell]::Create()
        $definitions = foreach ($name in 'New-UpdateWorkspace', 'Remove-UpdateWorkspace', 'Save-ReleaseZip', 'Confirm-ReleaseZip',
            'Expand-ReleaseZip', 'Get-UpdateFileVersion', 'Get-UpdateBinaryMachine', 'Assert-UpdateTarget', 'Install-VerifiedRelease', 'Invoke-ReleaseUpdate') {
            'function ' + $name + ' {' + (Get-Command $name -CommandType Function).Definition + '}'
        }
        [void]$power.AddScript(('param($Options, $Messages)' + "`n" + ($definitions -join "`n") + "`n" +
            'Invoke-ReleaseUpdate $Options $Messages')).AddArgument($Options).AddArgument($messages)
        $result = Show-UpdateProgress $Options $power $messages
        if ($result.Notice -or $result.RestartRequired) {
            $notice = $result.Notice
            if ($result.RestartRequired) { $notice = "$notice Restart Windows to finish the update, then reopen GGSystemMonitor." }
            [void][Windows.Forms.MessageBox]::Show($notice.Trim(), $title, 'OK', 'Information')
        }
    } catch {
        [void][Windows.Forms.MessageBox]::Show("Could not finish the update. You can retry from Settings or use the GitHub installer.`r`n`r`n$($_.Exception.Message)", $title, 'OK', 'Warning')
    } finally {
        if ($power) { $power.Dispose() }
        if ($ownsMutex) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
    }
    if ($result -and -not $result.RestartRequired) {
        $exe = Join-Path $result.InstallDir 'GGSystemMonitor.exe'
        $settings = $null
        try {
            Start-Process -FilePath $exe -WorkingDirectory $result.InstallDir -ErrorAction Stop
            $settings = Start-Process -FilePath $exe -ArgumentList '--settings' -WorkingDirectory $result.InstallDir -PassThru -ErrorAction Stop
        } catch {
            [void][Windows.Forms.MessageBox]::Show('GGSystemMonitor could not reopen. Try the Start Menu shortcut.', $title, 'OK', 'Warning')
        }
        if ($settings) {
            $ownerHandle = [IntPtr]::Zero
            try {
                $clock = [Diagnostics.Stopwatch]::StartNew()
                while (-not $settings.HasExited -and $clock.ElapsedMilliseconds -lt 5000) {
                    $settings.Refresh()
                    $ownerHandle = $settings.MainWindowHandle
                    if ($ownerHandle -ne [IntPtr]::Zero) { break }
                    Start-Sleep -Milliseconds 80
                }
            } finally { $settings.Dispose() }
            Show-UpdateSuccess $result.Version $Options.Tag $exe $ownerHandle
        }
    }
}

if (-not $FunctionsOnly) {
    Start-UpdateWindow @{
        TargetDir = $TargetDir; Version = $Version; AssetUrl = $AssetUrl; Sha256 = $Sha256; Size = $Size; Tag = $Tag
    } $ParentPid $ExpectedUserSid
}
