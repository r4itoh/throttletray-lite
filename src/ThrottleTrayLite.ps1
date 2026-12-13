<#
  ThrottleTray Lite
  Per-app upload limits for Windows, built on Windows' own QoS policies. No drivers.
  Normally started by ThrottleTrayLite.exe (from the Start menu, or in the tray at sign-in).
  Settings live in %ProgramData%\ThrottleTray Lite\settings.json.

  Switches:
    -Minimized  start in the tray
    -ReadOnly   open without admin rights, view only
    -SelfTest   print what the app sees and what it would change, then exit (changes nothing)
    -Snapshot   save a picture of the window to the given .png path, then exit (changes nothing)
#>
param(
    [switch]$Minimized,
    [switch]$ReadOnly,
    [switch]$SelfTest,
    [string]$Snapshot
)

$ErrorActionPreference = 'Stop'
$script:ScriptFile     = $MyInvocation.MyCommand.Path
$script:AppDir         = Split-Path -Parent $script:ScriptFile
$script:ConfigPath     = Join-Path $env:ProgramData 'ThrottleTray Lite\settings.json'
$script:IconPath       = Join-Path $script:AppDir 'ThrottleTrayLite.ico'
$script:AlwaysPrefix   = 'ThrottleTray_'           # limits that stay on (survive reboots)
$script:GamingPrefix   = 'ThrottleTrayGame_'       # limits that are on only while the game runs (cleared on reboot)
$script:PriorityPrefix = 'ThrottleTrayPriority_'   # high-priority tag for the game
$script:PersistentStore = 'GPO:localhost'

# ---------------------------------------------------------------- data

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ExeBaseName([string]$Exe) { [IO.Path]::GetFileNameWithoutExtension($Exe) }

function New-Rule([string]$App, [double]$LimitMbps, [string]$Mode) {
    [pscustomobject]@{ App = $App; LimitMbps = $LimitMbps; Mode = $Mode }
}

function Read-Config {
    $cfg = [pscustomobject]@{ PriorityApp = 'VALORANT-Win64-Shipping.exe'; TagPriority = $true; Rules = @() }
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $j = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
            if ($j.PriorityApp) { $cfg.PriorityApp = [string]$j.PriorityApp }
            if ($null -ne $j.TagPriority) { $cfg.TagPriority = [bool]$j.TagPriority }
            $cfg.Rules = @(foreach ($r in @($j.Rules)) {
                if ($r -and $r.App -and [double]$r.LimitMbps -gt 0) {
                    $mode = if ($r.Mode -eq 'Gaming') { 'Gaming' } else { 'Always' }
                    New-Rule ([string]$r.App) ([double]$r.LimitMbps) $mode
                }
            })
        } catch { }
    }
    $cfg
}

function Save-Config($Cfg) {
    $dir = Split-Path -Parent $script:ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $out = [ordered]@{ PriorityApp = $Cfg.PriorityApp; TagPriority = [bool]$Cfg.TagPriority; Rules = @($Cfg.Rules) }
    ConvertTo-Json -InputObject $out -Depth 4 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
}

function Test-GameRunning($Cfg) {
    if (-not $Cfg.PriorityApp) { return $false }
    [bool](Get-Process -Name (Get-ExeBaseName $Cfg.PriorityApp) -ErrorAction SilentlyContinue)
}

# Apps that currently have network connections, with connection counts.
function Get-NetworkApps {
    $counts = @{}
    foreach ($c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        $k = [int]$c.OwningProcess
        if (-not $counts.ContainsKey($k)) { $counts[$k] = [int[]](0, 0) }
        $counts[$k][0] += 1
    }
    foreach ($u in @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)) {
        $k = [int]$u.OwningProcess
        if (-not $counts.ContainsKey($k)) { $counts[$k] = [int[]](0, 0) }
        $counts[$k][1] += 1
    }
    $names = @{}
    foreach ($p in Get-Process) { $names[[int]$p.Id] = $p.ProcessName }

    $apps = @{}
    foreach ($k in $counts.Keys) {
        if ($k -le 4 -or -not $names.ContainsKey($k)) { continue }   # skip Idle/System
        $exe = $names[$k] + '.exe'
        $key = $exe.ToLowerInvariant()
        if (-not $apps.ContainsKey($key)) { $apps[$key] = [pscustomobject]@{ App = $exe; TCP = 0; UDP = 0 } }
        $apps[$key].TCP += $counts[$k][0]
        $apps[$key].UDP += $counts[$k][1]
    }
    @($apps.Values | Sort-Object App)
}

# QoS policies this app created.
function Get-OurPolicies {
    $found = @()
    try {
        $found += @(Get-NetQosPolicy -PolicyStore $script:PersistentStore -ErrorAction Stop |
            Where-Object { $_.Name -like "$($script:AlwaysPrefix)*" -or $_.Name -like "$($script:PriorityPrefix)*" } |
            ForEach-Object { [pscustomobject]@{ Name = $_.Name; Store = 'Persistent'; App = $_.AppPathNameMatchCondition; Bits = [uint64]$_.ThrottleRateAction; Dscp = [int]$_.DSCPAction } })
    } catch { }
    try {
        $found += @(Get-NetQosPolicy -PolicyStore ActiveStore -ErrorAction Stop |
            Where-Object { $_.Name -like "$($script:GamingPrefix)*" } |
            ForEach-Object { [pscustomobject]@{ Name = $_.Name; Store = 'Active'; App = $_.AppPathNameMatchCondition; Bits = [uint64]$_.ThrottleRateAction; Dscp = [int]$_.DSCPAction } })
    } catch { }
    $found
}

# The policies that should exist right now, given the rules and whether the game is running.
function Get-DesiredPolicies($Cfg, [bool]$GameOn) {
    $want = @{}
    foreach ($r in @($Cfg.Rules)) {
        $bits = [uint64][math]::Round([double]$r.LimitMbps * 1000000)
        if ($r.Mode -eq 'Always') {
            $n = $script:AlwaysPrefix + $r.App
            $want[$n] = [pscustomobject]@{ Name = $n; Store = 'Persistent'; App = $r.App; Bits = $bits; Dscp = -1 }
        } elseif ($GameOn) {
            $n = $script:GamingPrefix + $r.App
            $want[$n] = [pscustomobject]@{ Name = $n; Store = 'Active'; App = $r.App; Bits = $bits; Dscp = -1 }
        }
    }
    if ($Cfg.TagPriority -and $Cfg.PriorityApp) {
        $n = $script:PriorityPrefix + $Cfg.PriorityApp
        $want[$n] = [pscustomobject]@{ Name = $n; Store = 'Persistent'; App = $Cfg.PriorityApp; Bits = [uint64]0; Dscp = 46 }
    }
    $want
}

# Make Windows' QoS policies match the rules. Returns a line per change.
function Sync-Policies($Cfg, [bool]$GameOn, [switch]$DryRun) {
    $want = Get-DesiredPolicies $Cfg $GameOn
    $log = New-Object System.Collections.Generic.List[string]

    foreach ($p in @(Get-OurPolicies)) {
        $w = $want[$p.Name]
        $same = $w -and $w.Store -eq $p.Store -and $w.App -ieq $p.App -and
                ($w.Bits -eq 0 -or $w.Bits -eq $p.Bits) -and ($w.Dscp -lt 0 -or $w.Dscp -eq $p.Dscp)
        if ($same) { $want.Remove($p.Name); continue }
        $log.Add("remove $($p.Name) [$($p.Store)]")
        if (-not $DryRun) {
            if ($p.Store -eq 'Active') { Remove-NetQosPolicy -Name $p.Name -PolicyStore ActiveStore -Confirm:$false }
            else { Remove-NetQosPolicy -Name $p.Name -PolicyStore $script:PersistentStore -Confirm:$false }
        }
    }

    foreach ($w in @($want.Values)) {
        $what = if ($w.Bits) { "upload limit $($w.Bits) bit/s" } else { "DSCP $($w.Dscp)" }
        $log.Add("create $($w.Name) [$($w.Store)] for $($w.App): $what")
        if (-not $DryRun) {
            $splat = @{ Name = $w.Name; AppPathNameMatchCondition = $w.App; NetworkProfile = 'All' }
            if ($w.Bits) { $splat.ThrottleRateActionBitsPerSecond = $w.Bits } else { $splat.DSCPAction = [sbyte]$w.Dscp }
            $splat.PolicyStore = if ($w.Store -eq 'Active') { 'ActiveStore' } else { $script:PersistentStore }
            New-NetQosPolicy @splat | Out-Null
        }
    }
    $log
}

# ---------------------------------------------------------------- window

function Invoke-Sync {
    if (-not $script:canEdit) { return }
    try {
        Sync-Policies $script:cfg $script:gameOn -DryRun:$script:dryRun | Out-Null
    } catch {
        [Windows.Forms.MessageBox]::Show("Couldn't update Windows' QoS rules:`n$($_.Exception.Message)", 'ThrottleTray Lite', 'OK', 'Warning') | Out-Null
    }
}

function Find-Rule([string]$App) {
    @($script:cfg.Rules | Where-Object { $_.App -ieq $App }) | Select-Object -First 1
}

function Show-MainWindow {
    $f = $script:form
    $f.Show()
    if ($f.WindowState -eq [Windows.Forms.FormWindowState]::Minimized) { $f.WindowState = [Windows.Forms.FormWindowState]::Normal }
    $f.Activate()
}

function Update-Status {
    $g = (Get-ExeBaseName $script:cfg.PriorityApp) -replace '-Win64-Shipping$', ''
    $gaming = @($script:cfg.Rules | Where-Object { $_.Mode -eq 'Gaming' }).Count
    $always = @($script:cfg.Rules | Where-Object { $_.Mode -eq 'Always' }).Count
    if (-not $script:canEdit) {
        $script:status.Text = 'View only: start ThrottleTray Lite as administrator to change limits.'
        $script:status.ForeColor = [Drawing.Color]::DarkRed
    } elseif ($script:gameOn) {
        $script:status.Text = "$g is running: $gaming gaming limit(s) ON, $always always-on limit(s)"
        $script:status.ForeColor = [Drawing.Color]::ForestGreen
    } else {
        $script:status.Text = "$g is not running: gaming limits off, $always always-on limit(s)"
        $script:status.ForeColor = [Drawing.Color]::DimGray
    }
    if ($script:tray) {
        $script:tray.Text = if (-not $script:canEdit) { 'ThrottleTray Lite (view only)' }
                            elseif ($script:gameOn) { 'ThrottleTray Lite: gaming limits ON' }
                            else { 'ThrottleTray Lite: gaming limits off' }
    }
}

function Update-List {
    $list = $script:list
    $selected = if ($list.SelectedItems.Count) { $list.SelectedItems[0].Text } else { $null }

    $rows = @{}
    foreach ($a in @(Get-NetworkApps)) { $rows[$a.App.ToLowerInvariant()] = $a }
    foreach ($r in @($script:cfg.Rules)) {
        if (-not $rows.ContainsKey($r.App.ToLowerInvariant())) { $rows[$r.App.ToLowerInvariant()] = [pscustomobject]@{ App = $r.App; TCP = '-'; UDP = '-' } }
    }
    $p = $script:cfg.PriorityApp
    if ($p -and -not $rows.ContainsKey($p.ToLowerInvariant())) { $rows[$p.ToLowerInvariant()] = [pscustomobject]@{ App = $p; TCP = '-'; UDP = '-' } }

    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($row in @($rows.Values | Sort-Object App)) {
        $item = New-Object Windows.Forms.ListViewItem([string]$row.App)
        [void]$item.SubItems.Add([string]$row.TCP)
        [void]$item.SubItems.Add([string]$row.UDP)
        $rule = Find-Rule $row.App
        if ($row.App -ieq $p) {
            [void]$item.SubItems.Add('Priority game')
            [void]$item.SubItems.Add($(if ($script:cfg.TagPriority) { 'Tagged high priority' } else { '' }))
            $item.ForeColor = [Drawing.Color]::ForestGreen
        } elseif ($rule) {
            [void]$item.SubItems.Add(('{0:0.#} Mbps' -f $rule.LimitMbps))
            $when = if ($rule.Mode -eq 'Always') { 'Always' } elseif ($script:gameOn) { 'While gaming (on now)' } else { 'While gaming' }
            [void]$item.SubItems.Add($when)
            $item.ForeColor = [Drawing.Color]::DarkOrange
        } else {
            [void]$item.SubItems.Add('')
            [void]$item.SubItems.Add('')
        }
        [void]$list.Items.Add($item)
        if ($selected -and $row.App -ieq $selected) { $item.Selected = $true; $item.EnsureVisible() }
    }
    $list.EndUpdate()
}

function Show-App {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [Windows.Forms.Application]::EnableVisualStyles()

    if (-not $script:Snapshot) {
        # One copy at a time: launching it again just brings this copy's window up.
        $created = $false
        try { $script:instanceMutex = [Threading.Mutex]::new($true, 'Local\ThrottleTrayLite.Instance', [ref]$created) } catch { $created = $false }
        if (-not $created) {
            try { [void][Threading.EventWaitHandle]::OpenExisting('Local\ThrottleTrayLite.Show').Set() } catch { }
            return
        }
        $script:showSignal = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, 'Local\ThrottleTrayLite.Show')
    }

    $script:cfg = Read-Config
    $script:gameOn = Test-GameRunning $script:cfg

    $form = New-Object Windows.Forms.Form
    $form.Text = 'ThrottleTray Lite'
    $form.ClientSize = New-Object Drawing.Size(780, 540)
    $form.MinimumSize = New-Object Drawing.Size(800, 420)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)
    if (Test-Path -LiteralPath $script:IconPath) { $form.Icon = New-Object Drawing.Icon($script:IconPath) }
    $script:form = $form

    $status = New-Object Windows.Forms.Label
    $status.Dock = 'Top'; $status.Height = 36; $status.TextAlign = 'MiddleLeft'
    $status.Padding = New-Object Windows.Forms.Padding(10, 0, 10, 0)
    $status.Font = New-Object Drawing.Font('Segoe UI Semibold', 10)
    $script:status = $status

    $list = New-Object Windows.Forms.ListView
    $list.View = 'Details'; $list.FullRowSelect = $true; $list.MultiSelect = $false
    $list.HideSelection = $false; $list.Dock = 'Fill'
    [void]$list.Columns.Add('App', 270)
    [void]$list.Columns.Add('TCP connections', 110)
    [void]$list.Columns.Add('UDP sockets', 95)
    [void]$list.Columns.Add('Upload limit', 110)
    [void]$list.Columns.Add('When', 170)
    $script:list = $list

    $panel = New-Object Windows.Forms.Panel
    $panel.Dock = 'Bottom'; $panel.Height = 168

    function Add-Control($Ctl, $X, $Y, $W, $H) {
        $Ctl.Location = New-Object Drawing.Point($X, $Y)
        $Ctl.Size = New-Object Drawing.Size($W, $H)
        $panel.Controls.Add($Ctl)
        $Ctl
    }

    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Upload limit (Mbps):'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-Control $lbl 10 10 130 26)
    $num = New-Object Windows.Forms.NumericUpDown
    $num.DecimalPlaces = 1; $num.Minimum = [decimal]0.1; $num.Maximum = [decimal]1000; $num.Increment = [decimal]0.5; $num.Value = [decimal]1
    $script:num = Add-Control $num 140 11 70 24

    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Apply:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-Control $lbl 222 10 45 26)
    $cmb = New-Object Windows.Forms.ComboBox
    $cmb.DropDownStyle = 'DropDownList'
    [void]$cmb.Items.Add('Always'); [void]$cmb.Items.Add('Only while gaming'); $cmb.SelectedIndex = 1
    $script:cmb = Add-Control $cmb 268 11 150 24
    $form.Add_Shown({ if ($script:cmb.SelectedIndex -lt 0) { $script:cmb.SelectedIndex = 1 } })

    $btnSet = New-Object Windows.Forms.Button; $btnSet.Text = 'Set limit'
    [void](Add-Control $btnSet 430 9 90 28)
    $btnRemove = New-Object Windows.Forms.Button; $btnRemove.Text = 'Remove limit'
    [void](Add-Control $btnRemove 526 9 100 28)
    $btnRefresh = New-Object Windows.Forms.Button; $btnRefresh.Text = 'Refresh'
    [void](Add-Control $btnRefresh 632 9 130 28)

    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Priority game:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-Control $lbl 10 46 130 26)
    $txtGame = New-Object Windows.Forms.TextBox; $txtGame.Text = $script:cfg.PriorityApp
    $script:txtGame = Add-Control $txtGame 140 48 278 24
    $chkTag = New-Object Windows.Forms.CheckBox; $chkTag.Text = 'Tag its packets as high priority (DSCP 46)'
    $chkTag.Checked = [bool]$script:cfg.TagPriority
    $script:chkTag = Add-Control $chkTag 430 47 332 26

    $note = New-Object Windows.Forms.Label
    $note.ForeColor = [Drawing.Color]::DimGray
    $note.Text = "Select an app, pick a limit and click Set limit. Limits cap how fast an app can upload. " +
                 "'Only while gaming' limits turn on when your game starts and off when it closes, so keep the app running: minimizing sends it to the tray. " +
                 "'Always' limits stay on even after you exit. There are no download limits: those need a packet driver, which Riot Vanguard may flag."
    [void](Add-Control $note 10 84 610 78)
    $btnClear = New-Object Windows.Forms.Button; $btnClear.Text = 'Remove all limits'
    [void](Add-Control $btnClear 632 86 130 28)

    $form.Controls.Add($list)
    $form.Controls.Add($status)
    $form.Controls.Add($panel)
    $list.BringToFront()

    if (-not $script:canEdit) {
        foreach ($c in @($num, $cmb, $btnSet, $btnRemove, $btnClear, $txtGame, $chkTag)) { $c.Enabled = $false }
    }

    # --- events
    $list.Add_SelectedIndexChanged({
        if ($script:list.SelectedItems.Count -eq 0) { return }
        $rule = Find-Rule $script:list.SelectedItems[0].Text
        if ($rule) {
            $v = [math]::Min(1000, [math]::Max(0.1, [double]$rule.LimitMbps))
            $script:num.Value = [decimal]$v
            $script:cmb.SelectedIndex = $(if ($rule.Mode -eq 'Always') { 0 } else { 1 })
        }
    })

    $btnSet.Add_Click({
        if ($script:list.SelectedItems.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Select an app in the list first.', 'ThrottleTray Lite') | Out-Null; return
        }
        $app = $script:list.SelectedItems[0].Text
        if ($app -ieq $script:cfg.PriorityApp) {
            [Windows.Forms.MessageBox]::Show("That's your priority game. Limit the other apps instead.", 'ThrottleTray Lite') | Out-Null; return
        }
        $mode = if ($script:cmb.SelectedIndex -eq 0) { 'Always' } else { 'Gaming' }
        $rules = @($script:cfg.Rules | Where-Object { $_.App -ine $app })
        $rules += New-Rule $app ([double]$script:num.Value) $mode
        $script:cfg.Rules = $rules
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    })

    $btnRemove.Add_Click({
        if ($script:list.SelectedItems.Count -eq 0) { return }
        $app = $script:list.SelectedItems[0].Text
        $script:cfg.Rules = @($script:cfg.Rules | Where-Object { $_.App -ine $app })
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    })

    $btnClear.Add_Click({
        $answer = [Windows.Forms.MessageBox]::Show('Remove every limit ThrottleTray Lite has set?', 'ThrottleTray Lite', 'YesNo', 'Question')
        if ($answer -ne 'Yes') { return }
        $script:cfg.Rules = @()
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    })

    $btnRefresh.Add_Click({ Update-List; Update-Status })

    $script:txtGame.Add_Leave({
        $v = $script:txtGame.Text.Trim()
        if ($v -and -not $v.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $v += '.exe' }
        if (-not $v -or $v -eq $script:cfg.PriorityApp) { $script:txtGame.Text = $script:cfg.PriorityApp; return }
        $script:cfg.PriorityApp = $v
        $script:txtGame.Text = $v
        $script:gameOn = Test-GameRunning $script:cfg
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    })

    $script:chkTag.Add_CheckedChanged({
        $script:cfg.TagPriority = $script:chkTag.Checked
        Save-Config $script:cfg
        Invoke-Sync; Update-List
    })

    # Every 3 s: watch for the game starting or closing. Every 15 s: refresh the app list.
    $script:tick = 0
    $timer = New-Object Windows.Forms.Timer
    $timer.Interval = 3000
    $timer.Add_Tick({
        $now = Test-GameRunning $script:cfg
        if ($now -ne $script:gameOn) {
            $script:gameOn = $now
            Invoke-Sync; Update-List; Update-Status
        }
        $script:tick++
        if ($script:tick % 5 -eq 0) { Update-List }
    })
    $script:timer = $timer

    # Closing the window turns off the gaming-only limits; 'Always' limits stay.
    $form.Add_FormClosing({
        $script:timer.Stop()
        if ($script:canEdit) {
            try { Sync-Policies $script:cfg $false -DryRun:$script:dryRun | Out-Null } catch { }
        }
    })

    Invoke-Sync
    Update-List
    Update-Status

    if ($script:Snapshot) {
        # Draw the window to a picture without ever showing it (no focus stealing).
        function Initialize-Handles($Ctl) { [void]$Ctl.Handle; foreach ($child in $Ctl.Controls) { Initialize-Handles $child } }
        Initialize-Handles $form
        $form.PerformLayout()
        Update-List
        $bmp = New-Object Drawing.Bitmap($form.Width, $form.Height)
        $form.DrawToBitmap($bmp, (New-Object Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
        $bmp.Save($script:Snapshot, [Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        $form.Dispose()
        return
    }

    # Tray icon: minimizing hides the window to the tray; clicking the icon brings it back.
    $tray = New-Object Windows.Forms.NotifyIcon
    $tray.Icon = if (Test-Path -LiteralPath $script:IconPath) { New-Object Drawing.Icon($script:IconPath, [Windows.Forms.SystemInformation]::SmallIconSize) } else { [Drawing.SystemIcons]::Application }
    $menu = New-Object Windows.Forms.ContextMenuStrip
    [void]$menu.Items.Add('Open ThrottleTray Lite', $null, { Show-MainWindow })
    [void]$menu.Items.Add('Exit', $null, { $script:form.Close() })
    $tray.ContextMenuStrip = $menu
    $tray.Add_MouseClick({ param($s, $e) if ($e.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-MainWindow } })
    $script:tray = $tray
    Update-Status

    $form.Add_Resize({ if ($script:form.WindowState -eq [Windows.Forms.FormWindowState]::Minimized) { $script:form.Hide() } })

    # A second launch signals this copy to show its window.
    $sig = New-Object Windows.Forms.Timer
    $sig.Interval = 400
    $sig.Add_Tick({ if ($script:showSignal -and $script:showSignal.WaitOne(0)) { Show-MainWindow } })
    $script:sigTimer = $sig

    $script:appContext = New-Object Windows.Forms.ApplicationContext
    $form.Add_FormClosed({
        $script:sigTimer.Stop()
        $script:tray.Visible = $false
        $script:tray.Dispose()
        $script:appContext.ExitThread()
    })

    $timer.Start()
    $sig.Start()
    $tray.Visible = $true
    if (-not $script:Minimized) { $form.Show() }
    [Windows.Forms.Application]::Run($script:appContext)
}

function Invoke-SelfTest {
    $cfg = Read-Config
    $game = Test-GameRunning $cfg
    "Admin:                $(Test-Admin)"
    "QoS Packet Scheduler: " + ((@(Get-NetAdapterBinding -ComponentID ms_pacer -ErrorAction SilentlyContinue | Where-Object Enabled) | ForEach-Object Name) -join ', ')
    "Config:               $($script:ConfigPath) (exists: $(Test-Path -LiteralPath $script:ConfigPath))"
    "Priority game:        $($cfg.PriorityApp) (running: $game, tag: $($cfg.TagPriority))"
    "Rules:                $(@($cfg.Rules).Count)"
    $apps = @(Get-NetworkApps)
    "Apps on the network:  $($apps.Count)"
    ($apps | Format-Table App, TCP, UDP -AutoSize | Out-String).TrimEnd()
    "Policies we own:      $(@(Get-OurPolicies).Count)"
    "Plan (not applied):"
    Sync-Policies $cfg $game -DryRun | ForEach-Object { "  $_" }
}

# ---------------------------------------------------------------- main

if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced for testing: load functions only

try {
    if ($SelfTest) { Invoke-SelfTest; return }

    $isAdmin = Test-Admin
    if (-not $isAdmin -and -not $ReadOnly -and -not $Snapshot) {
        try {
            Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$($script:ScriptFile)`"")
            return
        } catch {
            # Admin prompt declined: open view-only.
        }
    }
    $script:canEdit = $isAdmin -or [bool]$Snapshot
    $script:dryRun  = -not $isAdmin
    Show-App
} catch {
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.MessageBox]::Show("ThrottleTray Lite hit an error:`n$($_.Exception.Message)", 'ThrottleTray Lite', 'OK', 'Error') | Out-Null
}
