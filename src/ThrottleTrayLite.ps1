<#
  ThrottleTray Lite
  Per-app upload limits for Windows, built on Windows' own QoS policies. No drivers.
  Shows each app's live download and upload speed, and how much of your connection is in use.
  Normally started by ThrottleTrayLite.exe (from the Start menu, or in the tray at sign-in).
  Settings live in %ProgramData%\ThrottleTray Lite\settings.json.
  Live speeds, the speed test and list sorting come from NetMonitor.cs (built into the exe).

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
$script:AvgSeconds     = 10                         # speeds are averaged over this many seconds
$script:Columns        = 'App', 'Download', 'Upload', 'TCP connections', 'UDP sockets', 'Upload limit', 'When'
$script:rows           = @{}                        # lower-case exe name -> its row in the list
$script:pidNames       = @{}                        # process ID -> exe name
$script:monitorOn      = $false

# ---------------------------------------------------------------- helpers

# Live speeds, the speed test and list sorting (NetMonitor.cs). ThrottleTrayLite.exe has them
# built in; when this script runs on its own, they're compiled from the .cs file next to it.
function Initialize-Helpers {
    if ('ThrottleTray.NetMonitor' -as [type]) { return }
    $cs = Join-Path $script:AppDir 'NetMonitor.cs'
    if (-not (Test-Path -LiteralPath $cs)) { throw "NetMonitor.cs is missing from $($script:AppDir)." }
    Add-Type -Path $cs -ReferencedAssemblies System.Windows.Forms, System.Drawing
}

function Format-Rate([double]$Mbps, [switch]$ShowZero) {
    if ($Mbps -le 0) { if ($ShowZero) { return '0 Mbps' } else { return '' } }
    if ($Mbps -ge 10) { return ('{0:0} Mbps' -f $Mbps) }
    if ($Mbps -ge 1) { return ('{0:0.0} Mbps' -f $Mbps) }
    $kbps = $Mbps * 1000
    if ($kbps -ge 1) { return ('{0:0} kbps' -f $kbps) }
    '<1 kbps'
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:0.0} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:0} MB' -f ($Bytes / 1MB)) }
    '{0:0} KB' -f ($Bytes / 1KB)
}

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
    # PoolDownMbps / PoolUpMbps: the user's normal connection speed (their "pool"), 0 = unknown.
    $cfg = [pscustomobject]@{ PriorityApp = 'VALORANT-Win64-Shipping.exe'; TagPriority = $true; Rules = @()
                              PoolDownMbps = 0.0; PoolUpMbps = 0.0; PoolTestedAt = '' }
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $j = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
            if ($j.PriorityApp) { $cfg.PriorityApp = [string]$j.PriorityApp }
            if ($null -ne $j.TagPriority) { $cfg.TagPriority = [bool]$j.TagPriority }
            if ([double]$j.PoolDownMbps -gt 0) { $cfg.PoolDownMbps = [double]$j.PoolDownMbps }
            if ([double]$j.PoolUpMbps -gt 0) { $cfg.PoolUpMbps = [double]$j.PoolUpMbps }
            if ($j.PoolTestedAt) { $cfg.PoolTestedAt = [string]$j.PoolTestedAt }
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
    $out = [ordered]@{ PriorityApp = $Cfg.PriorityApp; TagPriority = [bool]$Cfg.TagPriority; Rules = @($Cfg.Rules)
                       PoolDownMbps = [double]$Cfg.PoolDownMbps; PoolUpMbps = [double]$Cfg.PoolUpMbps; PoolTestedAt = [string]$Cfg.PoolTestedAt }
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

function Get-PidName([int]$Id) {
    if ($Id -le 4) { return $null }   # Idle and System
    if ($script:pidNames.ContainsKey($Id)) { return $script:pidNames[$Id] }
    $name = try { [Diagnostics.Process]::GetProcessById($Id).ProcessName + '.exe' } catch { $null }
    $script:pidNames[$Id] = $name
    $name
}

# Average speed per app over the last AvgSeconds: lower-case exe name -> @(download Mbps, upload Mbps, exe name).
function Get-AppRates {
    $rates = @{}
    if (-not $script:monitorOn) { return $rates }
    foreach ($kv in ([ThrottleTray.NetMonitor]::Rates($script:AvgSeconds)).GetEnumerator()) {
        $name = Get-PidName ([int]$kv.Key)
        if (-not $name) { continue }
        $key = $name.ToLowerInvariant()
        if (-not $rates.ContainsKey($key)) { $rates[$key] = @(0.0, 0.0, $name) }
        $rates[$key][0] += $kv.Value[0] * 8 / 1e6
        $rates[$key][1] += $kv.Value[1] * 8 / 1e6
    }
    $rates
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
    Update-TrayText
}

# Tray tooltip: limits status, plus live speeds when they're available (Windows allows 63 characters).
function Update-TrayText {
    if (-not $script:tray) { return }
    $t = if (-not $script:canEdit) { 'ThrottleTray Lite (view only)' }
         elseif ($script:gameOn) { 'ThrottleTray Lite: gaming limits ON' }
         else { 'ThrottleTray Lite: gaming limits off' }
    if ($script:monitorOn) {
        $r = [ThrottleTray.NetMonitor]::TotalRate($script:AvgSeconds)
        $t += "`nDown $(Format-Rate ($r[0] * 8 / 1e6) -ShowZero), up $(Format-Rate ($r[1] * 8 / 1e6) -ShowZero)"
    }
    if ($t.Length -gt 63) { $t = $t.Substring(0, 63) }
    $script:tray.Text = $t
}

# ---- the app list. Rows are updated in place, so the selection and scroll position stay put.

function New-Row([string]$App) {
    $item = New-Object Windows.Forms.ListViewItem($App)
    for ($i = 1; $i -lt $script:Columns.Count; $i++) { [void]$item.SubItems.Add('') }
    $item
}

# Sets a cell's text, and the number it sorts by (kept in the cell's Tag).
function Set-Cell($Item, [int]$Column, [string]$Text, $Value) {
    $cell = $Item.SubItems[$Column]
    if ($cell.Text -ne $Text) { $cell.Text = $Text }
    $cell.Tag = $Value
}

function Update-Row($Item, [string]$App, $Tcp, $Udp) {
    if ($null -eq $Tcp) { Set-Cell $Item 3 '-' $null } else { Set-Cell $Item 3 ([string]$Tcp) ([double]$Tcp) }
    if ($null -eq $Udp) { Set-Cell $Item 4 '-' $null } else { Set-Cell $Item 4 ([string]$Udp) ([double]$Udp) }
    $rule = Find-Rule $App
    if ($App -ieq $script:cfg.PriorityApp) {
        Set-Cell $Item 5 'Priority game' $null
        Set-Cell $Item 6 $(if ($script:cfg.TagPriority) { 'Tagged high priority' } else { '' }) $null
        $color = [Drawing.Color]::ForestGreen
    } elseif ($rule) {
        Set-Cell $Item 5 ('{0:0.#} Mbps' -f $rule.LimitMbps) ([double]$rule.LimitMbps)
        $when = if ($rule.Mode -eq 'Always') { 'Always' } elseif ($script:gameOn) { 'While gaming (on now)' } else { 'While gaming' }
        Set-Cell $Item 6 $when $null
        $color = [Drawing.Color]::DarkOrange
    } else {
        Set-Cell $Item 5 '' $null
        Set-Cell $Item 6 '' $null
        $color = [Drawing.SystemColors]::WindowText
    }
    if ($Item.ForeColor -ne $color) { $Item.ForeColor = $color }
}

function Add-Row([string]$App) {
    $item = New-Row $App
    $script:rows[$App.ToLowerInvariant()] = $item
    if (Test-RowMatch $item) { [void]$script:list.Items.Add($item) }
    $item
}

# Whether a row matches the search box: its app name contains the text, in any letter case.
function Test-RowMatch($Item) {
    $q = if ($script:search) { $script:search.Text.Trim() } else { '' }
    (-not $q) -or $Item.Text.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

# Shows only the rows that match the search box. The others stay in $script:rows, so their
# speeds and limits keep updating, but leave the list (and its selection).
function Update-Filter {
    $list = $script:list
    $list.BeginUpdate()
    try {
        foreach ($item in @($script:rows.Values)) {
            $show = Test-RowMatch $item
            if ($show -and -not $item.ListView) { [void]$list.Items.Add($item) }
            elseif (-not $show -and $item.ListView) { $item.Selected = $false; $list.Items.Remove($item) }
        }
        $list.Sort()
    } finally { $list.EndUpdate() }
    Update-MatchCount
}

# "Showing 3 of 18 apps" next to the search box while it has text in it.
function Update-MatchCount {
    if (-not $script:lblMatches) { return }
    $q = $script:search.Text.Trim()
    $shown = $script:list.Items.Count
    $script:lblMatches.Text = if (-not $q) { '' }
        elseif ($shown -eq 0) { "No apps match `"$q`"." }
        else { "Showing $shown of $($script:rows.Count) apps" }
}

# Full refresh: which apps are listed, their connections and limits. Runs every 15 seconds.
# The apps running right now, spelled the way the list spells them ("Discord.exe").
function Get-RunningApps {
    $set = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in [Diagnostics.Process]::GetProcesses()) { [void]$set.Add($p.ProcessName + '.exe'); $p.Dispose() }
    , $set
}

function Remove-Row([string]$Key) {
    $old = $script:rows[$Key]
    if ($old.ListView) { $script:list.Items.Remove($old) }   # rows hidden by the search aren't in the list
    $script:rows.Remove($Key)
}

# Apps with a limit, and the priority game: listed while they run, even with no connections.
function Get-WatchedApps { @(@($script:cfg.Rules) | ForEach-Object { $_.App }) + @($script:cfg.PriorityApp) | Where-Object { $_ } }

function Update-List {
    $script:pidNames = @{}   # process IDs get reused, so look names up afresh
    $running = Get-RunningApps
    $want = @{}
    foreach ($a in @(Get-NetworkApps)) { $want[$a.App.ToLowerInvariant()] = $a }
    $extra = @(Get-WatchedApps)
    foreach ($r in @((Get-AppRates).Values)) { $extra += $r[2] }
    foreach ($app in $extra) {
        # Closed apps leave the list, however they were closed (Task Manager included). Their
        # limits stay, and they're listed again when they start.
        if ($running.Contains($app) -and -not $want.ContainsKey($app.ToLowerInvariant())) {
            $want[$app.ToLowerInvariant()] = [pscustomobject]@{ App = $app; TCP = $null; UDP = $null }
        }
    }

    $list = $script:list
    $list.BeginUpdate()
    try {
        foreach ($key in @($script:rows.Keys)) {
            if (-not $want.ContainsKey($key)) { Remove-Row $key }
        }
        foreach ($key in $want.Keys) {
            $row = $want[$key]
            $item = if ($script:rows.ContainsKey($key)) { $script:rows[$key] } else { Add-Row $row.App }
            Update-Row $item $row.App $row.TCP $row.UDP
        }
    } finally { $list.EndUpdate() }
    Update-Speeds
    # Keep the game dropdown's choices current, but never while someone is using it.
    if ($script:cmbGame -and -not $script:cmbGame.ContainsFocus -and -not $script:cmbGame.DroppedDown) { Update-GameChoices }
}

# Live speeds in the list and the connection section, and apps starting or closing. Runs every
# 2 seconds, so a closed app leaves the list within about 2 seconds.
function Update-Speeds {
    $rates = Get-AppRates
    $running = Get-RunningApps
    $list = $script:list
    $list.BeginUpdate()
    try {
        foreach ($key in @($script:rows.Keys)) {
            if (-not $running.Contains($script:rows[$key].Text)) { Remove-Row $key }
        }
        foreach ($app in @(Get-WatchedApps)) {
            if ($running.Contains($app) -and -not $script:rows.ContainsKey($app.ToLowerInvariant())) { Update-Row (Add-Row $app) $app $null $null }
        }
        foreach ($key in $rates.Keys) {
            $app = $rates[$key][2]
            if ($running.Contains($app) -and -not $script:rows.ContainsKey($key)) { Update-Row (Add-Row $app) $app $null $null }
        }
        foreach ($key in $script:rows.Keys) {
            $item = $script:rows[$key]
            $r = $rates[$key]
            $down = if ($r) { [double]$r[0] } else { 0.0 }
            $up = if ($r) { [double]$r[1] } else { 0.0 }
            if ($script:monitorOn) {
                Set-Cell $item 1 (Format-Rate $down) $down
                Set-Cell $item 2 (Format-Rate $up) $up
            } else {
                Set-Cell $item 1 '' $null
                Set-Cell $item 2 '' $null
            }
        }
        $list.Sort()
    } finally { $list.EndUpdate() }
    Update-MatchCount
    Update-Pool
    Update-TrayText
}

function Update-SortArrows {
    for ($i = 0; $i -lt $script:Columns.Count; $i++) {
        $text = $script:Columns[$i]
        if ($i -eq $script:sorter.Column) { $text += ' ' + $(if ($script:sorter.Descending) { [char]0x25BC } else { [char]0x25B2 }) }
        $script:list.Columns[$i].Text = $text
    }
}

# ---- the "Your connection" section

# One usage bar: green, then yellow past 70% of the pool and red past 90%.
function Set-Bar($Bar, $Label, [double]$Mbps, [double]$Pool) {
    $state = 1
    if ($Pool -gt 0) {
        $pct = $Mbps / $Pool * 100
        $Bar.Value = [int][math]::Min(1000, [math]::Round($pct * 10))
        $state = if ($pct -ge 90) { 2 } elseif ($pct -ge 70) { 3 } else { 1 }
        $share = if ($pct -gt 0 -and $pct -lt 1) { '<1%' } else { '{0:0}%' -f $pct }
        $Label.Text = "$(Format-Rate $Mbps -ShowZero) of your $(Format-Rate $Pool) ($share)"
    } else {
        $Bar.Value = 0
        $Label.Text = "$(Format-Rate $Mbps -ShowZero)   (test your speed to see how much of your pool this is)"
    }
    # Colour it only once the bar is on screen, and only when the colour changes.
    if ($Bar.IsHandleCreated -and $Bar.Tag -ne $state) {
        [ThrottleTray.Ui]::SetBarState($Bar, $state)
        $Bar.Tag = $state
    }
}

function Update-Pool {
    if ($script:monitorOn) {
        $t = [ThrottleTray.NetMonitor]::TotalRate($script:AvgSeconds)
        Set-Bar $script:barDown $script:lblDown ($t[0] * 8 / 1e6) ([double]$script:cfg.PoolDownMbps)
        Set-Bar $script:barUp $script:lblUp ($t[1] * 8 / 1e6) ([double]$script:cfg.PoolUpMbps)
        $b = [ThrottleTray.NetMonitor]::TotalBytes()
        $script:lblUsed.Text = "Speeds are $($script:AvgSeconds)-second averages. Used since ThrottleTray Lite started: $(Format-Size $b[0]) down, $(Format-Size $b[1]) up."
    } else {
        $script:barDown.Value = 0
        $script:barUp.Value = 0
        $script:lblDown.Text = if ($script:canEdit -and $script:monitorError) { "Live speeds are unavailable: $($script:monitorError)" } else { 'Live speeds need administrator rights.' }
        $script:lblUp.Text = ''
        $script:lblUsed.Text = ''
    }

    # Upload budget: how much of the upload pool the limited apps can take right now.
    $on = @($script:cfg.Rules | Where-Object { $_.Mode -eq 'Always' -or $script:gameOn })
    $pool = [double]$script:cfg.PoolUpMbps
    if ($on.Count -eq 0) {
        $script:lblBudget.Text = 'Upload budget: no limits are on right now, so any app can use all of your upload.'
    } else {
        $sum = [double](($on | Measure-Object -Property LimitMbps -Sum).Sum)
        $apps = if ($on.Count -eq 1) { '1 limited app' } else { "$($on.Count) limited apps" }
        $script:lblBudget.Text = if ($pool -gt 0) {
            "Upload budget: the $apps can use at most $(Format-Rate $sum) ({0:0}%) of your $(Format-Rate $pool) upload." -f [math]::Min(999, $sum / $pool * 100)
        } else {
            "Upload budget: the $apps can use at most $(Format-Rate $sum) in total."
        }
    }
}

function Update-Tested {
    $when = $null
    if ($script:cfg.PoolTestedAt) {
        try { $when = [datetime]::Parse($script:cfg.PoolTestedAt, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime() } catch { }
    }
    $script:lblTested.Text = if ($when) { 'Tested ' + $when.ToString('g') } elseif ($script:cfg.PoolDownMbps -gt 0) { 'Set by hand' } else { 'Not tested yet' }
}

# Asks a yes/no question. (Its own function so the tests can answer it.)
function Show-Question([string]$Text) {
    [Windows.Forms.MessageBox]::Show($Text, 'ThrottleTray Lite', 'YesNo', 'Question') -eq 'Yes'
}

# The apps selected in the list. Ctrl+click and Shift+click select several, like in File Explorer.
function Get-SelectedApps {
    @($script:list.SelectedItems | ForEach-Object { $_.Text })
}

# The Set and Remove buttons say how many apps they'll change when several are selected.
function Update-SelectionButtons {
    $n = $script:list.SelectedItems.Count
    $script:btnSet.Text = if ($n -gt 1) { "Set $n limits" } else { 'Set limit' }
    $script:btnRemove.Text = if ($n -gt 1) { "Remove $n limits" } else { 'Remove limit' }
    $script:btnEnd.Text = if ($n -gt 1) { "End $n tasks" } else { 'End task' }
}

# Shows a message. (Its own function so the tests can read it instead of clicking OK.)
function Show-Message([string]$Text, [string]$Icon = 'Information') {
    [Windows.Forms.MessageBox]::Show($Text, 'ThrottleTray Lite', 'OK', $Icon) | Out-Null
}

# Apps End task won't touch. Windows needs these: ending one can crash or restart the PC.
$script:SystemApps = @('system', 'registry', 'idle', 'secure system', 'memory compression', 'smss.exe', 'csrss.exe',
    'wininit.exe', 'winlogon.exe', 'services.exe', 'lsass.exe', 'lsaiso.exe', 'svchost.exe', 'dwm.exe',
    'fontdrvhost.exe', 'msmpeng.exe', 'spoolsv.exe', 'sihost.exe', 'ctfmon.exe')

# End task: closes every running copy of the selected apps right away, like Task Manager.
function Stop-SelectedApps {
    $apps = @(Get-SelectedApps)
    if ($apps.Count -eq 0) { Show-Message 'Select one or more apps in the list first.'; return }
    $self = [Diagnostics.Process]::GetCurrentProcess()
    $skipped = @(); $notRunning = @(); $targets = @(); $procs = @()
    foreach ($app in $apps) {
        $base = Get-ExeBaseName $app
        if ($app.ToLowerInvariant() -in $script:SystemApps -or $base -ieq $self.ProcessName) { $skipped += $app; continue }
        $p = @([Diagnostics.Process]::GetProcesses() | Where-Object { $_.ProcessName -ieq $base -and $_.Id -ne $self.Id })
        if ($p.Count) { $targets += $app; $procs += $p } else { $notRunning += $app }
    }

    $notes = @()
    if ($skipped) { $notes += "Skipped, because Windows needs it or it's ThrottleTray Lite itself: $($skipped -join ', ')." }
    if ($notRunning) { $notes += "Not running: $($notRunning -join ', ')." }
    if ($targets.Count -eq 0) { Show-Message ("Nothing to end.`n`n" + ($notes -join "`n")); return }

    if ($targets.Count -eq 1) {
        $closes = if ($procs.Count -eq 1) { 'it' } else { "all $($procs.Count) of its processes" }
        $text = "End $($targets[0])?`n`nThis closes $closes right away. Anything unsaved in it is lost."
    } else {
        $text = "End these $($targets.Count) apps?`n`n$($targets -join "`n")`n`n" +
                "This closes their $($procs.Count) processes right away. Anything unsaved in them is lost."
    }
    if ($notes) { $text += "`n`n" + ($notes -join "`n") }
    if (-not (Show-Question $text)) { return }

    $failed = @()
    foreach ($p in $procs) {
        try { $p.Kill() }
        catch {
            $err = $_.Exception
            if ($err.InnerException) { $err = $err.InnerException }
            if ($err -is [InvalidOperationException]) { continue }   # it had already closed
            $failed += "$($p.ProcessName).exe: $($err.Message)"
        }
    }
    Start-Sleep -Milliseconds 300   # let Windows close them before the list refreshes
    Update-List; Update-Status
    if ($failed) {
        Show-Message ("Windows wouldn't let ThrottleTray Lite end:`n`n" + (($failed | Select-Object -Unique) -join "`n")) 'Warning'
    }
}

# Fills the priority game dropdown with the apps in the list, A to Z.
function Update-GameChoices {
    $box = $script:cmbGame
    if (-not $box) { return }
    $names = @(@($script:rows.Values | ForEach-Object { $_.Text }) + @($script:cfg.PriorityApp) |
        Where-Object { $_ } | Sort-Object -Unique)
    if ((@($box.Items) -join '|') -eq ($names -join '|')) { return }
    $text = $box.Text
    $box.BeginUpdate()
    try {
        $box.Items.Clear()
        $box.Items.AddRange([object[]]$names)
    } finally { $box.EndUpdate() }
    $box.Text = $text
}

# Makes an app the priority game: one picked from the dropdown, or a typed .exe name.
function Set-PriorityGame([string]$Name) {
    if ($script:settingGame) { return }
    $box = $script:cmbGame
    $v = $Name.Trim()
    if ($v -and -not $v.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $v += '.exe' }
    if (-not $v -or $v -eq $script:cfg.PriorityApp) { $box.Text = $script:cfg.PriorityApp; return }
    $row = $script:rows[$v.ToLowerInvariant()]
    if ($row) { $v = $row.Text }   # use the name as the list spells it
    $script:settingGame = $true
    try {
        # A game can't be limited and prioritized at once.
        if (Find-Rule $v) {
            if (-not (Show-Question "$v has an upload limit. Remove the limit and make it your priority game?")) {
                $box.Text = $script:cfg.PriorityApp
                return
            }
            $script:cfg.Rules = @($script:cfg.Rules | Where-Object { $_.App -ine $v })
        }
        $script:cfg.PriorityApp = $v
        $box.Text = $v
        $script:gameOn = Test-GameRunning $script:cfg
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    } finally { $script:settingGame = $false }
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

    # Live speeds need administrator rights (they read Windows' network events).
    $script:monitorError = $null
    if (Test-Admin) {
        $script:monitorOn = [ThrottleTray.NetMonitor]::Start()
        if (-not $script:monitorOn) { $script:monitorError = [ThrottleTray.NetMonitor]::LastError }
    }

    $form = New-Object Windows.Forms.Form
    $form.Text = 'ThrottleTray Lite'
    $form.ClientSize = New-Object Drawing.Size(920, 708)
    $form.MinimumSize = New-Object Drawing.Size(940, 592)
    $form.KeyPreview = $true   # for Ctrl+F
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)
    if (Test-Path -LiteralPath $script:IconPath) { $form.Icon = New-Object Drawing.Icon($script:IconPath) }
    $script:form = $form
    $tips = New-Object Windows.Forms.ToolTip
    $tips.AutoPopDelay = 15000

    $status = New-Object Windows.Forms.Label
    $status.Dock = 'Top'; $status.Height = 36; $status.TextAlign = 'MiddleLeft'
    $status.Padding = New-Object Windows.Forms.Padding(10, 0, 10, 0)
    $status.Font = New-Object Drawing.Font('Segoe UI Semibold', 10)
    $script:status = $status

    # --- "Your connection": live totals against your pool (your normal speed), and the upload budget.
    # Sized to the window before anything goes in it, so the anchored controls start in place.
    $poolPanel = New-Object Windows.Forms.Panel
    $poolPanel.Size = New-Object Drawing.Size($form.ClientSize.Width, 140)
    $poolPanel.Padding = New-Object Windows.Forms.Padding(8, 0, 8, 6)
    $poolPanel.Dock = 'Top'
    $group = New-Object Windows.Forms.GroupBox
    $group.Text = 'Your connection'
    $group.Size = New-Object Drawing.Size(($form.ClientSize.Width - 16), 134)
    $group.Dock = 'Fill'
    $poolPanel.Controls.Add($group)
    $poolPanel.PerformLayout()
    $right = $group.Width - 300   # left edge of the pool controls, which stay on the right

    function Add-ToGroup($Ctl, $X, $Y, $W, $H, [string]$Anchor = 'Top, Left') {
        $Ctl.Location = New-Object Drawing.Point($X, $Y)
        $Ctl.Size = New-Object Drawing.Size($W, $H)
        $Ctl.Anchor = $Anchor
        $group.Controls.Add($Ctl)
        $Ctl
    }
    function New-Label([string]$Text, [string]$Align = 'MiddleLeft') {
        $l = New-Object Windows.Forms.Label; $l.Text = $Text; $l.TextAlign = $Align; $l.AutoEllipsis = $true; $l
    }

    # Usage bars. Windows forgets a bar's colour if it rebuilds the bar, so it's re-applied then.
    $reapplyColour = { param($s, $e) if ($s.Tag) { [ThrottleTray.Ui]::SetBarState($s, [int]$s.Tag) } }
    [void](Add-ToGroup (New-Label 'Download') 12 24 72 22)
    $bar = New-Object Windows.Forms.ProgressBar; $bar.Maximum = 1000; $bar.Style = 'Continuous'
    $bar.Add_HandleCreated($reapplyColour)
    $script:barDown = Add-ToGroup $bar 86 27 250 16
    $script:lblDown = Add-ToGroup (New-Label '') 346 24 ($right - 356) 22 'Top, Left, Right'

    [void](Add-ToGroup (New-Label 'Upload') 12 50 72 22)
    $bar = New-Object Windows.Forms.ProgressBar; $bar.Maximum = 1000; $bar.Style = 'Continuous'
    $bar.Add_HandleCreated($reapplyColour)
    $script:barUp = Add-ToGroup $bar 86 53 250 16
    $script:lblUp = Add-ToGroup (New-Label '') 346 50 ($right - 356) 22 'Top, Left, Right'

    $script:lblBudget = Add-ToGroup (New-Label '') 12 78 ($right - 22) 22 'Top, Left, Right'
    $lbl = New-Label ''; $lbl.ForeColor = [Drawing.Color]::DimGray
    $script:lblUsed = Add-ToGroup $lbl 12 102 ($right - 22) 22 'Top, Left, Right'

    $lbl = New-Label 'Your pool (your normal speed)'; $lbl.Font = New-Object Drawing.Font('Segoe UI Semibold', 9)
    [void](Add-ToGroup $lbl $right 20 290 22 'Top, Right')
    [void](Add-ToGroup (New-Label 'Download') $right 47 70 22 'Top, Right')
    $n = New-Object Windows.Forms.NumericUpDown; $n.Maximum = [decimal]10000; $n.Minimum = [decimal]0; $n.TextAlign = 'Right'
    $script:numPoolDown = Add-ToGroup $n ($right + 72) 47 72 24 'Top, Right'
    [void](Add-ToGroup (New-Label 'Mbps') ($right + 148) 47 40 22 'Top, Right')
    [void](Add-ToGroup (New-Label 'Upload') $right 73 70 22 'Top, Right')
    $n = New-Object Windows.Forms.NumericUpDown; $n.Maximum = [decimal]10000; $n.Minimum = [decimal]0; $n.TextAlign = 'Right'
    $script:numPoolUp = Add-ToGroup $n ($right + 72) 73 72 24 'Top, Right'
    [void](Add-ToGroup (New-Label 'Mbps') ($right + 148) 73 40 22 'Top, Right')
    $btnTest = New-Object Windows.Forms.Button; $btnTest.Text = 'Test my speed'
    $script:btnTest = Add-ToGroup $btnTest ($right + 192) 46 98 52 'Top, Right'
    $lbl = New-Label ''; $lbl.ForeColor = [Drawing.Color]::DimGray
    $script:lblTested = Add-ToGroup $lbl $right 100 290 22 'Top, Right'

    $script:settingPool = $true
    $script:numPoolDown.Value = [decimal][math]::Min(10000, [math]::Round([double]$script:cfg.PoolDownMbps))
    $script:numPoolUp.Value = [decimal][math]::Min(10000, [math]::Round([double]$script:cfg.PoolUpMbps))
    $script:settingPool = $false
    Update-Tested

    $poolTip = 'Your pool is the speed your connection normally gets. Test it, or type the numbers from any speed test.'
    foreach ($c in @($script:numPoolDown, $script:numPoolUp)) { $tips.SetToolTip($c, $poolTip) }
    $tips.SetToolTip($script:btnTest, 'Measures your download and upload speed with Cloudflare''s speed test (about 20 seconds).')
    $tips.SetToolTip($script:barDown, 'How much of your download pool all apps are using right now.')
    $tips.SetToolTip($script:barUp, 'How much of your upload pool all apps are using right now.')
    $tips.SetToolTip($script:lblBudget, 'The most the apps you''ve limited can upload in total. Whatever is left over is free for your game.')

    # --- Search box: shows only the apps whose name contains what you type.
    $searchPanel = New-Object Windows.Forms.Panel
    $searchPanel.Size = New-Object Drawing.Size($form.ClientSize.Width, 32)
    $searchPanel.Dock = 'Top'
    $search = New-Object Windows.Forms.TextBox
    $search.Location = New-Object Drawing.Point(9, 3)
    $search.Size = New-Object Drawing.Size(300, 24)
    [ThrottleTray.Ui]::SetCue($search, 'Search apps (Ctrl+F)')
    $tips.SetToolTip($search, 'Type part of an app''s name to show only the apps that match. Esc clears it.')
    $searchPanel.Controls.Add($search)
    $script:search = $search
    $lblMatches = New-Object Windows.Forms.Label
    $lblMatches.Location = New-Object Drawing.Point(320, 3)
    $lblMatches.Size = New-Object Drawing.Size(420, 23)
    $lblMatches.TextAlign = 'MiddleLeft'
    $lblMatches.ForeColor = [Drawing.Color]::DimGray
    $searchPanel.Controls.Add($lblMatches)
    $script:lblMatches = $lblMatches

    $list = New-Object Windows.Forms.ListView
    $list.View = 'Details'; $list.FullRowSelect = $true; $list.MultiSelect = $true
    $list.HideSelection = $false; $list.Dock = 'Fill'
    $widths = 240, 90, 90, 115, 95, 100, 160
    for ($i = 0; $i -lt $script:Columns.Count; $i++) {
        $col = $list.Columns.Add($script:Columns[$i], $widths[$i])
        if ($i -in 1, 2) { $col.TextAlign = 'Right' }
    }
    [ThrottleTray.Ui]::DoubleBuffer($list)
    $script:sorter = New-Object ThrottleTray.ListSorter
    $list.ListViewItemSorter = $script:sorter
    $script:list = $list
    Update-SortArrows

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

    # Wide enough for "Remove 12 limits" when several apps are selected.
    $btnSet = New-Object Windows.Forms.Button; $btnSet.Text = 'Set limit'
    $script:btnSet = Add-Control $btnSet 430 9 100 28
    $btnRemove = New-Object Windows.Forms.Button; $btnRemove.Text = 'Remove limit'
    $script:btnRemove = Add-Control $btnRemove 536 9 116 28
    $btnRefresh = New-Object Windows.Forms.Button; $btnRefresh.Text = 'Refresh'
    [void](Add-Control $btnRefresh 658 9 104 28)
    # Set a little apart from the limit buttons: it closes apps rather than limiting them.
    $btnEnd = New-Object Windows.Forms.Button; $btnEnd.Text = 'End task'
    $script:btnEnd = Add-Control $btnEnd 778 9 110 28
    $tips.SetToolTip($btnEnd, 'Closes the selected apps right away, like Task Manager. You can also right-click an app or press Delete.')

    # Right-click menu for the list.
    $menuList = New-Object Windows.Forms.ContextMenuStrip
    $script:miEnd = $menuList.Items.Add('End task', $null, { Stop-SelectedApps })
    $menuList.Add_Opening({ param($s, $e) $e.Cancel = ($script:list.SelectedItems.Count -eq 0); $script:miEnd.Text = $script:btnEnd.Text })
    $list.ContextMenuStrip = $menuList

    # Pick the game from the apps in the list, or type the .exe name of one that isn't running.
    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Priority game:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-Control $lbl 10 46 130 26)
    $cmbGame = New-Object Windows.Forms.ComboBox
    $cmbGame.DropDownStyle = 'DropDown'
    $cmbGame.MaxDropDownItems = 16
    $cmbGame.AutoCompleteMode = 'SuggestAppend'
    $cmbGame.AutoCompleteSource = 'ListItems'
    $script:cmbGame = Add-Control $cmbGame 140 48 278 24
    $cmbGame.Text = $script:cfg.PriorityApp
    $tips.SetToolTip($cmbGame, "Pick your game from the apps in the list, or type its .exe name if it isn't running yet.")
    $chkTag = New-Object Windows.Forms.CheckBox; $chkTag.Text = 'Tag its packets as high priority (DSCP 46)'
    $chkTag.Checked = [bool]$script:cfg.TagPriority
    $script:chkTag = Add-Control $chkTag 430 47 332 26

    $note = New-Object Windows.Forms.Label
    $note.ForeColor = [Drawing.Color]::DimGray
    $note.Text = "Select an app (Ctrl+click or Shift+click for several, Ctrl+A for all), pick a limit and click Set limit. Limits cap how fast an app can upload. " +
                 "'Only while gaming' limits turn on when your game starts and off when it closes, so keep the app running: minimizing sends it to the tray. " +
                 "'Always' limits stay on even after you exit. Downloads are shown but can't be limited: that needs a packet driver, which Riot Vanguard may flag. " +
                 "Click a column to sort."
    [void](Add-Control $note 10 84 610 78)
    $btnClear = New-Object Windows.Forms.Button; $btnClear.Text = 'Remove all limits'
    [void](Add-Control $btnClear 632 86 130 28)

    # Docking order: the panel at the bottom, then the status line, the connection section and the
    # search box at the top, and the list fills the rest.
    $form.Controls.Add($list)
    $form.Controls.Add($searchPanel)
    $form.Controls.Add($poolPanel)
    $form.Controls.Add($status)
    $form.Controls.Add($panel)
    $list.BringToFront()

    if (-not $script:canEdit) {
        foreach ($c in @($num, $cmb, $btnSet, $btnRemove, $btnClear, $cmbGame, $chkTag, $script:numPoolDown, $script:numPoolUp, $script:btnTest)) { $c.Enabled = $false }
    }

    # --- events
    $list.Add_ColumnClick({
        param($s, $e)
        if ($script:sorter.Column -eq $e.Column) { $script:sorter.Descending = -not $script:sorter.Descending }
        else { $script:sorter.Column = $e.Column; $script:sorter.Descending = ($e.Column -in 1, 2, 3, 4, 5) }   # numbers: biggest first
        Update-SortArrows
        $script:list.Sort()
    })

    # Double-click an app to jump straight to its limit.
    $list.Add_DoubleClick({ $script:num.Focus(); $script:num.Select(0, $script:num.Text.Length) })

    # Search: filters as you type. Esc clears it; Down or Enter moves into the list.
    $script:search.Add_TextChanged({ Update-Filter })
    $script:search.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq 'Escape') { $e.SuppressKeyPress = $true; $s.Clear() }
        elseif (($e.KeyCode -eq 'Down' -or $e.KeyCode -eq 'Return') -and $script:list.Items.Count -gt 0) {
            $e.SuppressKeyPress = $true
            $script:list.Focus() | Out-Null
            if ($script:list.SelectedItems.Count -eq 0) {
                $first = $script:list.Items[0]
                $first.Selected = $true; $first.Focused = $true
            }
        }
    })
    # Ctrl+F jumps to the search box from anywhere in the window.
    $form.Add_KeyDown({
        param($s, $e)
        if ($e.Control -and $e.KeyCode -eq 'F') { $e.SuppressKeyPress = $true; $script:search.Focus() | Out-Null; $script:search.SelectAll() }
    })

    # Ctrl+A selects every app shown, like in File Explorer. Delete ends the selected apps, like
    # in Task Manager (it asks first).
    $list.Add_KeyDown({
        param($s, $e)
        if ($e.Control -and $e.KeyCode -eq 'A') {
            $e.SuppressKeyPress = $true
            $s.BeginUpdate()
            try { foreach ($i in $s.Items) { $i.Selected = $true } } finally { $s.EndUpdate() }
        } elseif ($e.KeyCode -eq 'Delete' -and $s.SelectedItems.Count -gt 0) {
            $e.SuppressKeyPress = $true
            Stop-SelectedApps
        }
    })

    $savePool = {
        if ($script:settingPool) { return }
        $script:cfg.PoolDownMbps = [double]$script:numPoolDown.Value
        $script:cfg.PoolUpMbps = [double]$script:numPoolUp.Value
        $script:cfg.PoolTestedAt = ''
        try { Save-Config $script:cfg } catch { }
        Update-Tested; Update-Pool
    }
    $script:numPoolDown.Add_ValueChanged($savePool)
    $script:numPoolUp.Add_ValueChanged($savePool)

    $script:btnTest.Add_Click({
        if (Test-GameRunning $script:cfg) {
            $g = (Get-ExeBaseName $script:cfg.PriorityApp) -replace '-Win64-Shipping$', ''
            $answer = [Windows.Forms.MessageBox]::Show("$g is running. The speed test uses your whole connection for about 20 seconds, which can cause lag. Run it anyway?", 'ThrottleTray Lite', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
        }
        [ThrottleTray.SpeedTest]::Start()
        $script:btnTest.Enabled = $false
        $script:lblTested.Text = [ThrottleTray.SpeedTest]::Status
        $script:testTimer.Start()
    })

    # Checks on the speed test while it runs.
    $testTimer = New-Object Windows.Forms.Timer
    $testTimer.Interval = 500
    $testTimer.Add_Tick({
        if ([ThrottleTray.SpeedTest]::Running) { $script:lblTested.Text = [ThrottleTray.SpeedTest]::Status; return }
        $script:testTimer.Stop()
        $script:btnTest.Enabled = $true
        if ([ThrottleTray.SpeedTest]::Error) {
            Update-Tested
            [Windows.Forms.MessageBox]::Show("The speed test didn't work:`n$([ThrottleTray.SpeedTest]::Error)", 'ThrottleTray Lite', 'OK', 'Warning') | Out-Null
            return
        }
        $script:cfg.PoolDownMbps = [math]::Round([ThrottleTray.SpeedTest]::DownloadMbps, 1)
        $script:cfg.PoolUpMbps = [math]::Round([ThrottleTray.SpeedTest]::UploadMbps, 1)
        $script:cfg.PoolTestedAt = (Get-Date).ToUniversalTime().ToString('o')
        try { Save-Config $script:cfg } catch { }
        $script:settingPool = $true
        $script:numPoolDown.Value = [decimal][math]::Min(10000, [math]::Round($script:cfg.PoolDownMbps))
        $script:numPoolUp.Value = [decimal][math]::Min(10000, [math]::Round($script:cfg.PoolUpMbps))
        $script:settingPool = $false
        Update-Tested; Update-Pool
    })
    $script:testTimer = $testTimer
    # Show the limit of the app you clicked last, and how many apps the buttons will change.
    $list.Add_SelectedIndexChanged({
        Update-SelectionButtons
        if ($script:list.SelectedItems.Count -eq 0) { return }
        $item = $script:list.FocusedItem
        if (-not ($item -and $item.Selected)) { $item = $script:list.SelectedItems[0] }
        $rule = Find-Rule $item.Text
        if ($rule) {
            $v = [math]::Min(1000, [math]::Max(0.1, [double]$rule.LimitMbps))
            $script:num.Value = [decimal]$v
            $script:cmb.SelectedIndex = $(if ($rule.Mode -eq 'Always') { 0 } else { 1 })
        }
    })

    # Sets the same limit on every selected app. The priority game itself is never limited.
    $btnSet.Add_Click({
        $apps = @(Get-SelectedApps)
        if ($apps.Count -eq 0) { Show-Message 'Select one or more apps in the list first. Ctrl+click or Shift+click selects several.'; return }
        $apps = @($apps | Where-Object { $_ -ine $script:cfg.PriorityApp })
        if ($apps.Count -eq 0) { Show-Message "That's your priority game. Limit the other apps instead."; return }
        $mode = if ($script:cmb.SelectedIndex -eq 0) { 'Always' } else { 'Gaming' }
        $rules = @($script:cfg.Rules | Where-Object { $_.App -notin $apps })
        foreach ($app in $apps) { $rules += New-Rule $app ([double]$script:num.Value) $mode }
        $script:cfg.Rules = $rules
        Save-Config $script:cfg
        Invoke-Sync; Update-List; Update-Status
    })

    $btnRemove.Add_Click({
        $apps = @(Get-SelectedApps)
        if ($apps.Count -eq 0) { return }
        $script:cfg.Rules = @($script:cfg.Rules | Where-Object { $_.App -notin $apps })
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
    $btnEnd.Add_Click({ Stop-SelectedApps })

    # Priority game: a pick from the dropdown applies at once; a typed name applies on Enter or
    # when you click away.
    $script:cmbGame.Add_DropDown({ Update-GameChoices })
    $script:cmbGame.Add_DropDownClosed({
        # Run after the pick has landed in the box.
        [void]$script:form.BeginInvoke([Action]{ Set-PriorityGame $script:cmbGame.Text })
    })
    $script:cmbGame.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq 'Return') { $e.SuppressKeyPress = $true; Set-PriorityGame $s.Text }
    })
    $script:cmbGame.Add_Leave({ Set-PriorityGame $script:cmbGame.Text })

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

    # Every 2 s: live speeds. While the window is in the tray, only the tray tooltip is updated.
    $speedTimer = New-Object Windows.Forms.Timer
    $speedTimer.Interval = 2000
    $speedTimer.Add_Tick({ if ($script:form.Visible) { Update-Speeds } else { Update-TrayText } })
    $script:speedTimer = $speedTimer

    # Closing the window turns off the gaming-only limits; 'Always' limits stay.
    $form.Add_FormClosing({
        $script:timer.Stop()
        $script:speedTimer.Stop()
        [ThrottleTray.NetMonitor]::Stop()
        if ($script:canEdit) {
            try { Sync-Policies $script:cfg $false -DryRun:$script:dryRun | Out-Null } catch { }
        }
    })

    Invoke-Sync
    Update-List
    Update-Status

    if ($script:Snapshot) {
        # Picture of the window, drawn off-screen: no focus stealing, nothing on the taskbar.
        function Initialize-Handles($Ctl) { [void]$Ctl.Handle; foreach ($child in $Ctl.Controls) { Initialize-Handles $child } }
        $form.ShowInTaskbar = $false   # before the window exists: changing it later rebuilds the window
        Initialize-Handles $form
        $form.PerformLayout()
        if ($script:monitorOn) { Start-Sleep -Seconds 4 }   # collect a few seconds of live speeds first
        Update-List
        [ThrottleTray.NetMonitor]::Stop()
        $bmp = [ThrottleTray.Ui]::Capture($form)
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
    $speedTimer.Start()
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
    "Pool:                 download $($cfg.PoolDownMbps) Mbps, upload $($cfg.PoolUpMbps) Mbps (tested: $(if ($cfg.PoolTestedAt) { $cfg.PoolTestedAt } else { 'no' }))"
    if (-not (Test-Admin)) { "Live speeds:          need administrator rights"; return }
    $script:monitorOn = [ThrottleTray.NetMonitor]::Start()
    if (-not $script:monitorOn) { "Live speeds:          unavailable: $([ThrottleTray.NetMonitor]::LastError)"; return }
    Start-Sleep -Seconds 5
    $rates = Get-AppRates
    $t = [ThrottleTray.NetMonitor]::TotalRate($script:AvgSeconds)
    [ThrottleTray.NetMonitor]::Stop()
    "Live speeds (5-second sample): all apps download $(Format-Rate ($t[0] * 8 / 1e6) -ShowZero), upload $(Format-Rate ($t[1] * 8 / 1e6) -ShowZero)"
    ($rates.Values | Sort-Object { $_[0] + $_[1] } -Descending | Select-Object -First 10 |
        ForEach-Object { [pscustomobject]@{ App = $_[2]; Download = Format-Rate $_[0]; Upload = Format-Rate $_[1] } } |
        Format-Table -AutoSize | Out-String).TrimEnd()
}

# ---------------------------------------------------------------- main

if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced for testing: load functions only

try {
    if ($SelfTest) { Initialize-Helpers; Invoke-SelfTest; return }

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
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    Initialize-Helpers
    Show-App
} catch {
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.MessageBox]::Show("ThrottleTray Lite hit an error:`n$($_.Exception.Message)", 'ThrottleTray Lite', 'OK', 'Error') | Out-Null
}
