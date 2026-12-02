#Requires -Version 5.1
<#
    PowerGuard - warns you when mains electricity goes out and your PC is running on the IPS/UPS,
    and hibernates the PC automatically if you don't respond within the grace period (default 3 min).

    Runs in the system tray. Right-click the tray icon for Settings / Test alert / Exit.
    Settings are stored in PowerGuard.config.json next to this script; a log goes to PowerGuard.log.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------- paths & single instance
$ScriptPath = $MyInvocation.MyCommand.Path
$AppDir     = Split-Path -Parent $ScriptPath
$ConfigPath = Join-Path $AppDir 'PowerGuard.config.json'
$LogPath    = Join-Path $AppDir 'PowerGuard.log'
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'PowerGuard.lnk'

$createdNew = $false
$script:Mutex = New-Object System.Threading.Mutex($true, 'Local\PowerGuard_SingleInstance', [ref]$createdNew)
if (-not $createdNew) {
    [System.Windows.Forms.MessageBox]::Show('PowerGuard is already running (look for the icon in the system tray).',
        'PowerGuard', 'OK', 'Information') | Out-Null
    exit
}

# Hide the console window if one was opened
Add-Type -Namespace PG -Name Win32 -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")]   public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
$hwnd = [PG.Win32]::GetConsoleWindow()
if ($hwnd -ne [IntPtr]::Zero) { [PG.Win32]::ShowWindow($hwnd, 0) | Out-Null }

# ---------------------------------------------------------------- logging
function Write-Log([string]$msg) {
    try {
        $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
        # keep the log small
        if ((Get-Item $LogPath).Length -gt 1MB) {
            $keep = Get-Content $LogPath -Tail 2000
            Set-Content -Path $LogPath -Value $keep -Encoding UTF8
        }
    } catch { }
}

# ---------------------------------------------------------------- configuration
$Defaults = [ordered]@{
    DetectionMode       = 'Auto'       # Auto | PowerStatus | Ping
    PingHost            = ''           # IP of a device plugged straight into the wall (NOT on the IPS)
    PingTimeoutMs       = 700
    FailuresBeforeAlert = 3            # consecutive failed pings before declaring an outage
    PollSeconds         = 2
    GraceMinutes        = 3
    Action              = 'Hibernate'  # Hibernate | Sleep | Shutdown
    PlaySound           = $true
}

function Load-Config {
    $cfg = [ordered]@{}
    foreach ($k in $Defaults.Keys) { $cfg[$k] = $Defaults[$k] }
    if (Test-Path $ConfigPath) {
        try {
            $j = Get-Content $ConfigPath -Raw | ConvertFrom-Json
            foreach ($k in $Defaults.Keys) {
                if ($j.PSObject.Properties[$k]) { $cfg[$k] = $j.$k }
            }
        } catch { Write-Log "Could not read config, using defaults: $_" }
    }
    return $cfg
}

function Save-Config {
    try { $script:Config | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding UTF8 }
    catch { Write-Log "Could not save config: $_" }
}

$FirstRun = -not (Test-Path $ConfigPath)
$script:Config = Load-Config

# ---------------------------------------------------------------- startup shortcut
function Get-StartupEnabled { Test-Path $StartupLnk }
function Set-StartupEnabled([bool]$on) {
    try {
        if ($on) {
            $sh  = New-Object -ComObject WScript.Shell
            $lnk = $sh.CreateShortcut($StartupLnk)
            $lnk.TargetPath       = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$ScriptPath`""
            $lnk.WorkingDirectory = $AppDir
            $lnk.Description      = 'PowerGuard - power outage monitor'
            $lnk.Save()
        } elseif (Test-Path $StartupLnk) {
            Remove-Item $StartupLnk -Force
        }
    } catch { Write-Log "Startup shortcut error: $_" }
}

# ---------------------------------------------------------------- power detection
function Get-HasBattery {
    # True for laptops and for UPS/IPS units connected by USB (Windows shows them as a battery)
    $s = [System.Windows.Forms.SystemInformation]::PowerStatus.BatteryChargeStatus
    $noBatt  = [System.Windows.Forms.BatteryChargeStatus]::NoSystemBattery
    $unknown = [System.Windows.Forms.BatteryChargeStatus]::Unknown
    return (($s -band $noBatt) -eq 0) -and ($s -ne $unknown)
}

function Get-EffectiveMode {
    switch ($script:Config.DetectionMode) {
        'PowerStatus' { return 'PowerStatus' }
        'Ping'        { if ($script:Config.PingHost) { return 'Ping' } else { return 'None' } }
        default {
            if (Get-HasBattery)          { return 'PowerStatus' }
            if ($script:Config.PingHost) { return 'Ping' }
            return 'None'
        }
    }
}

$script:Pinger       = New-Object System.Net.NetworkInformation.Ping
$script:PingFailures = 0

function Test-PingHost([string]$hostName) {
    try {
        $r = $script:Pinger.Send($hostName, [int]$script:Config.PingTimeoutMs)
        return ($r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
    } catch { return $false }
}

# Returns 'Mains', 'Battery' or 'Unknown'
function Get-PowerState {
    switch (Get-EffectiveMode) {
        'PowerStatus' {
            switch ([System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus) {
                'Online'  { return 'Mains' }
                'Offline' { return 'Battery' }
                default   { return 'Unknown' }
            }
        }
        'Ping' {
            if (Test-PingHost $script:Config.PingHost) {
                $script:PingFailures = 0
                return 'Mains'
            }
            $script:PingFailures++
            if ($script:PingFailures -ge [int]$script:Config.FailuresBeforeAlert) { return 'Battery' }
            if ($script:OnBattery) { return 'Battery' } else { return 'Mains' }   # not sure yet - keep last state
        }
        default { return 'Unknown' }
    }
}

# ---------------------------------------------------------------- tray icon
function New-DotIcon([System.Drawing.Color]$color) {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush $color), 3, 3, 26, 26)
    $g.DrawEllipse((New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 2), 3, 3, 26, 26)
    # lightning bolt
    $pts = [System.Drawing.Point[]]@(
        (New-Object System.Drawing.Point 18, 6),  (New-Object System.Drawing.Point 10, 17),
        (New-Object System.Drawing.Point 15, 17), (New-Object System.Drawing.Point 13, 26),
        (New-Object System.Drawing.Point 22, 14), (New-Object System.Drawing.Point 17, 14))
    $g.FillPolygon([System.Drawing.Brushes]::White, $pts)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$IconOk      = New-DotIcon ([System.Drawing.Color]::FromArgb(34, 160, 80))
$IconOutage  = New-DotIcon ([System.Drawing.Color]::FromArgb(215, 40, 40))
$IconUnknown = New-DotIcon ([System.Drawing.Color]::FromArgb(130, 130, 130))

$Tray = New-Object System.Windows.Forms.NotifyIcon
$Tray.Icon    = $IconUnknown
$Tray.Text    = 'PowerGuard - starting'
$Tray.Visible = $true

function Show-Balloon([string]$title, [string]$text, [string]$kind = 'Info') {
    $Tray.ShowBalloonTip(8000, $title, $text, [System.Windows.Forms.ToolTipIcon]::$kind)
}

function Set-TrayText([string]$t) {
    if ($t.Length -gt 63) { $t = $t.Substring(0, 63) }   # NotifyIcon limit
    $Tray.Text = $t
}

# ---------------------------------------------------------------- alarm sound
$script:Sound = $null
foreach ($f in @('Alarm01.wav', 'Windows Critical Stop.wav', 'Windows Exclamation.wav')) {
    $p = Join-Path $env:WINDIR "Media\$f"
    if (Test-Path $p) { $script:Sound = New-Object System.Media.SoundPlayer $p; break }
}
function Play-Alarm {
    if (-not $script:Config.PlaySound) { return }
    try { if ($script:Sound) { $script:Sound.Play() } else { [System.Media.SystemSounds]::Hand.Play() } } catch { }
}
function Stop-Alarm { try { if ($script:Sound) { $script:Sound.Stop() } } catch { } }

# ---------------------------------------------------------------- the power action
function Invoke-PowerAction {
    $action = $script:Config.Action
    Write-Log "Performing action: $action"
    Stop-Alarm
    try {
        switch ($action) {
            'Sleep' {
                [System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Suspend, $false, $false) | Out-Null
            }
            'Shutdown' {
                Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s /t 0' -WindowStyle Hidden
            }
            default {
                $ok = [System.Windows.Forms.Application]::SetSuspendState([System.Windows.Forms.PowerState]::Hibernate, $false, $false)
                if (-not $ok) {
                    Write-Log 'Hibernate failed (is hibernation enabled? run "powercfg /hibernate on" as admin). Trying shutdown.exe /h, then normal shutdown.'
                    $p = Start-Process -FilePath 'shutdown.exe' -ArgumentList '/h' -WindowStyle Hidden -PassThru -Wait
                    if ($p.ExitCode -ne 0) {
                        Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s /t 0' -WindowStyle Hidden
                    }
                }
            }
        }
    } catch { Write-Log "Power action failed: $_" }
    # When the PC wakes up again, start fresh: the next poll decides whether we are still on the IPS.
    $script:OnBattery = $false
    $script:PingFailures = 0
}

# ---------------------------------------------------------------- alert window
$script:AlertForm  = $null
$script:AlertIsTest = $false
$script:Verb       = 'hibernate'
$script:Deadline   = $null
$script:Dismissed  = $false
$script:OnBattery  = $false
$script:Paused     = $false
$script:SoundTicks = 0

function Close-AlertForm {
    Stop-Alarm
    $script:AlertIsTest = $false
    if ($script:AlertForm) {
        $script:AlertTimer.Stop()
        $f = $script:AlertForm
        $script:AlertForm = $null
        $f.Close()
        $f.Dispose()
    }
}

# Countdown finished or "now" clicked: do the real action, or nothing if this was a test alert
function Complete-Alert {
    $wasTest = $script:AlertIsTest
    Close-AlertForm
    if ($wasTest) {
        Show-Balloon 'PowerGuard test finished' "In a real outage the PC would $($script:Verb) now." 'Info'
    } else {
        Invoke-PowerAction
    }
}

function Show-AlertForm([bool]$isTest = $false) {
    if ($script:AlertForm) { return }
    $script:AlertIsTest = $isTest
    $grace = [double]$script:Config.GraceMinutes
    $script:Deadline  = (Get-Date).AddSeconds([math]::Max(10, $grace * 60))
    $script:Dismissed = $false
    $script:Verb = switch ($script:Config.Action) { 'Sleep' { 'sleep' } 'Shutdown' { 'shut down' } default { 'hibernate' } }
    $verb = $script:Verb

    $f = New-Object System.Windows.Forms.Form
    $f.Text            = 'PowerGuard - ELECTRICITY IS GONE'
    if ($isTest) { $f.Text = 'PowerGuard - TEST ALERT (nothing will happen)' }
    $f.Size            = New-Object System.Drawing.Size 520, 300
    $f.StartPosition   = 'CenterScreen'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox     = $false
    $f.MinimizeBox     = $false
    $f.TopMost         = $true
    $f.ShowInTaskbar   = $true
    $f.BackColor       = [System.Drawing.Color]::FromArgb(180, 20, 20)
    $f.ForeColor       = [System.Drawing.Color]::White
    $f.Icon            = $IconOutage

    $title = New-Object System.Windows.Forms.Label
    $title.Text      = 'Electricity is gone - running on IPS'
    $title.Font      = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
    $title.AutoSize  = $false
    $title.TextAlign = 'MiddleCenter'
    $title.SetBounds(10, 15, 485, 40)
    $f.Controls.Add($title)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Font      = New-Object System.Drawing.Font('Segoe UI', 12)
    $lbl.AutoSize  = $false
    $lbl.TextAlign = 'MiddleCenter'
    $lbl.SetBounds(10, 60, 485, 30)
    $lbl.Text      = "Save your work. The PC will $verb in:"
    $f.Controls.Add($lbl)

    $script:CountdownLabel = New-Object System.Windows.Forms.Label
    $script:CountdownLabel.Font      = New-Object System.Drawing.Font('Segoe UI', 32, [System.Drawing.FontStyle]::Bold)
    $script:CountdownLabel.AutoSize  = $false
    $script:CountdownLabel.TextAlign = 'MiddleCenter'
    $script:CountdownLabel.SetBounds(10, 92, 485, 65)
    $f.Controls.Add($script:CountdownLabel)

    $btnNow = New-Object System.Windows.Forms.Button
    $btnNow.Text      = ($verb.Substring(0,1).ToUpper() + $verb.Substring(1) + ' now')
    $btnNow.Font      = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $btnNow.BackColor = [System.Drawing.Color]::White
    $btnNow.ForeColor = [System.Drawing.Color]::Black
    $btnNow.SetBounds(30, 180, 210, 50)
    $btnNow.Add_Click({ Complete-Alert })
    $f.Controls.Add($btnNow)

    $btnStay = New-Object System.Windows.Forms.Button
    $btnStay.Text      = "I'm here - don't $verb"
    $btnStay.Font      = New-Object System.Drawing.Font('Segoe UI', 11)
    $btnStay.BackColor = [System.Drawing.Color]::White
    $btnStay.ForeColor = [System.Drawing.Color]::Black
    $btnStay.SetBounds(265, 180, 210, 50)
    $btnStay.Add_Click({
        $script:Dismissed = $true
        Write-Log 'User cancelled the automatic action for this outage.'
        Close-AlertForm
        if ($script:OnBattery) {
            Show-Balloon 'PowerGuard' "Auto-$($script:Verb) cancelled for this outage. You are still on IPS power!" 'Warning'
        }
    })
    $f.Controls.Add($btnStay)

    # Closing the window with X counts as "I'm here"
    $f.Add_FormClosing({
        param($s, $e)
        if ($script:AlertForm -and $e.CloseReason -eq 'UserClosing') {
            $script:Dismissed = $true
            Write-Log 'Alert window closed by user - automatic action cancelled for this outage.'
            $script:AlertTimer.Stop()
            Stop-Alarm
            $script:AlertForm = $null
        }
    })

    $script:AlertForm  = $f
    $script:SoundTicks = 0
    Update-Countdown
    $script:AlertTimer.Start()
    $f.Show()
    $f.Activate()
    Play-Alarm
}

function Update-Countdown {
    if (-not $script:AlertForm) { return }
    $left = [math]::Ceiling(($script:Deadline - (Get-Date)).TotalSeconds)
    if ($left -le 0) {
        $script:CountdownLabel.Text = '0:00'
        Complete-Alert
        return
    }
    $script:CountdownLabel.Text = '{0}:{1:00}' -f [math]::Floor($left / 60), ($left % 60)
    # flash the window so it gets noticed
    if ($left % 2 -eq 0) { $script:AlertForm.BackColor = [System.Drawing.Color]::FromArgb(180, 20, 20) }
    else                 { $script:AlertForm.BackColor = [System.Drawing.Color]::FromArgb(120, 10, 10) }
    # repeat the alarm every 5 seconds
    $script:SoundTicks++
    if ($script:SoundTicks % 5 -eq 0) { Play-Alarm }
    # keep it on top of fullscreen apps
    $script:AlertForm.TopMost = $true
}

$script:AlertTimer = New-Object System.Windows.Forms.Timer
$script:AlertTimer.Interval = 1000
$script:AlertTimer.Add_Tick({ try { Update-Countdown } catch { Write-Log "Countdown error: $_" } })

# ---------------------------------------------------------------- main monitoring loop
function Invoke-Poll {
    if ($script:Paused) { return }
    $mode  = Get-EffectiveMode
    $state = Get-PowerState

    if ($mode -eq 'None') {
        $Tray.Icon = $IconUnknown
        Set-TrayText 'PowerGuard - NOT CONFIGURED (open Settings)'
        return
    }

    if ($state -eq 'Battery' -and -not $script:OnBattery) {
        $script:OnBattery = $true
        Write-Log "POWER OUTAGE detected (mode: $mode). Starting $($script:Config.GraceMinutes)-minute countdown."
        if ($script:AlertIsTest) { Close-AlertForm }   # a real outage replaces a test alert
        $Tray.Icon = $IconOutage
        Show-Balloon 'Electricity is gone!' 'Your PC is running on the IPS. Save your work now.' 'Error'
        Show-AlertForm
    }
    elseif ($state -eq 'Mains' -and $script:OnBattery) {
        $script:OnBattery = $false
        Write-Log 'Power restored.'
        Close-AlertForm
        $script:Dismissed = $false
        Show-Balloon 'Electricity is back' 'Mains power restored. Countdown cancelled.' 'Info'
    }

    if ($script:OnBattery) {
        $Tray.Icon = $IconOutage
        if ($script:Dismissed) { Set-TrayText 'PowerGuard - ON IPS (auto action cancelled)' }
        else                   { Set-TrayText 'PowerGuard - ON IPS! Countdown running' }
    } elseif ($state -eq 'Unknown') {
        $Tray.Icon = $IconUnknown
        Set-TrayText 'PowerGuard - power status unknown'
    } else {
        $Tray.Icon = $IconOk
        Set-TrayText "PowerGuard - mains power OK ($mode)"
    }
}

$PollTimer = New-Object System.Windows.Forms.Timer
$PollTimer.Interval = [math]::Max(1, [int]$script:Config.PollSeconds) * 1000
$PollTimer.Add_Tick({ try { Invoke-Poll } catch { Write-Log "Poll error: $_" } })

# ---------------------------------------------------------------- settings window
function Show-Settings([bool]$welcome = $false) {
    $f = New-Object System.Windows.Forms.Form
    $f.Text            = 'PowerGuard Settings'
    $f.Size            = New-Object System.Drawing.Size 560, 520
    $f.StartPosition   = 'CenterScreen'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox     = $false
    $f.MinimizeBox     = $false
    $f.TopMost         = $true
    $f.Icon            = $IconOk
    $f.Font            = New-Object System.Drawing.Font('Segoe UI', 9.5)

    $y = 12
    $info = New-Object System.Windows.Forms.Label
    $info.AutoSize = $false
    $info.SetBounds(15, $y, 515, 95)
    $hasBatt = Get-HasBattery
    $line = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
    $intro = ''
    if ($welcome) { $intro = "Welcome! Let's set up how PowerGuard detects an outage.`r`n" }
    if ($hasBatt) {
        $info.Text = $intro + "Good news: Windows sees a battery / UPS on this PC (power line: $line). " +
                     "'Auto' will use it directly - no extra setup needed."
        $info.ForeColor = [System.Drawing.Color]::DarkGreen
    } else {
        $info.Text = $intro + "This PC has no battery and no USB-connected UPS, so Windows can't tell mains from IPS by itself. " +
                     "Enter the IP address of a network device that is plugged straight into the wall (NOT into the IPS), " +
                     "e.g. a Wi-Fi router, smart plug or TV box. When it stops answering, PowerGuard knows the electricity is gone."
        $info.ForeColor = [System.Drawing.Color]::DarkRed
    }
    $f.Controls.Add($info)
    $y += 105

    function Add-Label($text, $yy) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text; $l.AutoSize = $false; $l.SetBounds(15, $yy + 3, 210, 22)
        $f.Controls.Add($l)
    }

    Add-Label 'Detection method:' $y
    $cmbMode = New-Object System.Windows.Forms.ComboBox
    $cmbMode.DropDownStyle = 'DropDownList'
    [void]$cmbMode.Items.AddRange(@('Auto', 'PowerStatus', 'Ping'))
    $cmbMode.SelectedItem = [string]$script:Config.DetectionMode
    if ($cmbMode.SelectedIndex -lt 0) { $cmbMode.SelectedIndex = 0 }
    $cmbMode.SetBounds(230, $y, 140, 24)
    $f.Controls.Add($cmbMode)
    $y += 36

    Add-Label 'Mains-only device IP (ping):' $y
    $txtHost = New-Object System.Windows.Forms.TextBox
    $txtHost.Text = [string]$script:Config.PingHost
    $txtHost.SetBounds(230, $y, 170, 24)
    $f.Controls.Add($txtHost)
    $btnTest = New-Object System.Windows.Forms.Button
    $btnTest.Text = 'Test'
    $btnTest.SetBounds(410, $y - 1, 70, 27)
    $f.Controls.Add($btnTest)
    $y += 30
    $lblTest = New-Object System.Windows.Forms.Label
    $lblTest.AutoSize = $false
    $lblTest.SetBounds(230, $y, 300, 22)
    $f.Controls.Add($lblTest)
    $btnTest.Add_Click({
        $h = $txtHost.Text.Trim()
        if (-not $h) { $lblTest.Text = 'Enter an IP address first.'; $lblTest.ForeColor = [System.Drawing.Color]::DarkRed; return }
        $lblTest.Text = 'Pinging...'; $lblTest.Refresh()
        $ok = $false
        for ($i = 0; $i -lt 3 -and -not $ok; $i++) { $ok = Test-PingHost $h }
        if ($ok) { $lblTest.Text = "OK - $h answers."; $lblTest.ForeColor = [System.Drawing.Color]::DarkGreen }
        else     { $lblTest.Text = "No answer from $h."; $lblTest.ForeColor = [System.Drawing.Color]::DarkRed }
    })
    $y += 30

    Add-Label 'Failed pings before alert:' $y
    $numFail = New-Object System.Windows.Forms.NumericUpDown
    $numFail.Minimum = 1; $numFail.Maximum = 30
    $numFail.Value = [decimal][math]::Min(30, [math]::Max(1, [int]$script:Config.FailuresBeforeAlert))
    $numFail.SetBounds(230, $y, 70, 24)
    $f.Controls.Add($numFail)
    $y += 36

    Add-Label 'Countdown (minutes):' $y
    $numGrace = New-Object System.Windows.Forms.NumericUpDown
    $numGrace.DecimalPlaces = 1; $numGrace.Increment = 0.5
    $numGrace.Minimum = 0.5; $numGrace.Maximum = 60
    $numGrace.Value = [decimal][math]::Min(60, [math]::Max(0.5, [double]$script:Config.GraceMinutes))
    $numGrace.SetBounds(230, $y, 70, 24)
    $f.Controls.Add($numGrace)
    $y += 36

    Add-Label 'When countdown ends:' $y
    $cmbAction = New-Object System.Windows.Forms.ComboBox
    $cmbAction.DropDownStyle = 'DropDownList'
    [void]$cmbAction.Items.AddRange(@('Hibernate', 'Sleep', 'Shutdown'))
    $cmbAction.SelectedItem = [string]$script:Config.Action
    if ($cmbAction.SelectedIndex -lt 0) { $cmbAction.SelectedIndex = 0 }
    $cmbAction.SetBounds(230, $y, 140, 24)
    $f.Controls.Add($cmbAction)
    $y += 36

    $chkSound = New-Object System.Windows.Forms.CheckBox
    $chkSound.Text = 'Play alarm sound'
    $chkSound.Checked = [bool]$script:Config.PlaySound
    $chkSound.SetBounds(230, $y, 250, 24)
    $f.Controls.Add($chkSound)
    $y += 28

    $chkStartup = New-Object System.Windows.Forms.CheckBox
    $chkStartup.Text = 'Start PowerGuard with Windows'
    $chkStartup.Checked = (Get-StartupEnabled) -or $welcome
    $chkStartup.SetBounds(230, $y, 280, 24)
    $f.Controls.Add($chkStartup)
    $y += 40

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Save'
    $btnSave.SetBounds(310, $y, 100, 32)
    $btnSave.DialogResult = 'OK'
    $f.Controls.Add($btnSave)
    $f.AcceptButton = $btnSave

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.SetBounds(420, $y, 100, 32)
    $btnCancel.DialogResult = 'Cancel'
    $f.Controls.Add($btnCancel)
    $f.CancelButton = $btnCancel

    if ($f.ShowDialog() -eq 'OK') {
        $script:Config.DetectionMode       = [string]$cmbMode.SelectedItem
        $script:Config.PingHost            = $txtHost.Text.Trim()
        $script:Config.FailuresBeforeAlert = [int]$numFail.Value
        $script:Config.GraceMinutes        = [double]$numGrace.Value
        $script:Config.Action              = [string]$cmbAction.SelectedItem
        $script:Config.PlaySound           = [bool]$chkSound.Checked
        Save-Config
        Set-StartupEnabled $chkStartup.Checked
        $script:PingFailures = 0
        Write-Log ("Settings saved: " + ($script:Config | ConvertTo-Json -Compress))
        Invoke-Poll
    } elseif ($welcome) {
        Save-Config   # so we don't show the welcome screen every time
    }
    $f.Dispose()
}

# ---------------------------------------------------------------- tray menu
$menu = New-Object System.Windows.Forms.ContextMenuStrip

$miStatus = $menu.Items.Add('Status...')
$miStatus.Add_Click({
    $mode = Get-EffectiveMode
    $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
    $msg = "Detection mode in use: $mode`r`n" +
           "Battery/UPS seen by Windows: $(Get-HasBattery)`r`n" +
           "Windows power line status: $($ps.PowerLineStatus)`r`n" +
           "Ping device: $(if ($script:Config.PingHost) { $script:Config.PingHost } else { '(none)' })`r`n" +
           "Currently on IPS: $($script:OnBattery)`r`n" +
           "Action after $($script:Config.GraceMinutes) min: $($script:Config.Action)`r`n`r`nLog file: $LogPath"
    [System.Windows.Forms.MessageBox]::Show($msg, 'PowerGuard status', 'OK', 'Information') | Out-Null
})

$miSettings = $menu.Items.Add('Settings...')
$miSettings.Add_Click({ Show-Settings $false })

$miTest = $menu.Items.Add('Test alert (does NOT hibernate)')
$miTest.Add_Click({
    if ($script:AlertForm) { return }
    Show-Balloon 'PowerGuard test' 'This is what an outage alert looks like. Nothing will happen when it reaches 0.' 'Info'
    Show-AlertForm $true
})

$miPause = $menu.Items.Add('Pause monitoring')
$miPause.Add_Click({
    $script:Paused = -not $script:Paused
    if ($script:Paused) {
        $miPause.Text = 'Resume monitoring'
        Close-AlertForm
        $Tray.Icon = $IconUnknown
        Set-TrayText 'PowerGuard - PAUSED'
        Write-Log 'Monitoring paused.'
    } else {
        $miPause.Text = 'Pause monitoring'
        $script:OnBattery = $false; $script:PingFailures = 0
        Write-Log 'Monitoring resumed.'
        Invoke-Poll
    }
})

$miLog = $menu.Items.Add('Open log')
$miLog.Add_Click({ if (Test-Path $LogPath) { Start-Process notepad.exe $LogPath } })

[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('Exit')
$miExit.Add_Click({
    Write-Log 'PowerGuard stopped by user.'
    $PollTimer.Stop()
    Close-AlertForm
    $Tray.Visible = $false
    $Tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

$Tray.ContextMenuStrip = $menu
$Tray.Add_DoubleClick({ Show-Settings $false })

# ---------------------------------------------------------------- go
Write-Log 'PowerGuard started.'
if ($FirstRun) { Show-Settings $true }
Invoke-Poll
$PollTimer.Start()

$ctx = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($ctx)

$script:Mutex.ReleaseMutex()
