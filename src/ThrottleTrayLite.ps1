<#
  ThrottleTray Lite
  Per-app upload limits for Windows, built on Windows' own QoS policies. No drivers.
  Shows each app's live download and upload speed, and how much of your connection is in use.
  The Processor tab sets apps' priority, CPU cores and efficiency mode, balances busy background
  apps, and can switch the power plan while the game runs.
  Normally started by ThrottleTrayLite.exe (from the Start menu, or in the tray at sign-in).
  Settings live in %ProgramData%\ThrottleTray Lite\settings.json. It updates itself from this
  project's GitHub releases (see "updates" below; it can be turned off in the tray menu).
  Live speeds, the speed test, the Processor tab's engine and list sorting come from NetMonitor.cs
  (built into the exe).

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
# The Processor tab
$script:CpuColumns     = 'App', 'CPU', 'Memory', 'Processes', 'Priority', 'CPU cores', 'Rule', 'When'
$script:cpuRows        = @{}                        # lower-case exe name -> its row in the Processor list
$script:CpuGroupKeys   = 'apps', 'background', 'windows'                     # the list's groups, by AppUse.Kind
$script:CpuGroupNames  = 'Apps', 'Background apps', 'Windows processes'
$script:cpuGroupState  = @('', '', '')               # what each group's header and fold were last set to
$script:cpuIconPath    = @{}                        # lower-case exe name -> the program file its icon came from
$script:PriorityClasses = [ordered]@{ Idle = 0x40; BelowNormal = 0x4000; Normal = 0x20; AboveNormal = 0x8000; High = 0x80 }
$script:PriorityLabels = [ordered]@{ '' = "Don't change"; Idle = 'Low'; BelowNormal = 'Below normal'; Normal = 'Normal'; AboveNormal = 'Above normal'; High = 'High' }
$script:LassoConfig    = Join-Path $env:ProgramData 'ProcessLasso\config\prolasso.ini'
# Updates (see "updates" below)
$script:UpdateRepo     = 'r4itoh/throttletray-lite'
$script:UpdateApi      = "https://api.github.com/repos/$($script:UpdateRepo)/releases/latest"
$script:UpdateDownloads = "https://github.com/$($script:UpdateRepo)/releases/download/"   # installers come only from here
$script:UpdateEvery    = [TimeSpan]::FromHours(6)
$script:UpdateFirstWait = [TimeSpan]::FromMinutes(2)
$script:AppVersion     = ''
$script:canUpdate      = $false                     # installing updates needs admin rights

# ---------------------------------------------------------------- helpers

# Live speeds, the speed test, the processor engine and list sorting (NetMonitor.cs). ThrottleTrayLite.exe has them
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

# A Processor tab rule. Priority is one of the $script:PriorityClasses keys, or '' to leave it;
# Cores is like '0-15' or '' to leave them; App is an exe name or a pattern (see Processor.SetRules).
function New-CpuRule([string]$App, [string]$Priority, [string]$Cores, [bool]$Efficiency, [string]$Mode) {
    [pscustomobject]@{ App = $App; Priority = $Priority; Cores = $Cores; Efficiency = $Efficiency; Mode = $Mode }
}

function Read-Config {
    # PoolDownMbps / PoolUpMbps: the user's normal connection speed (their "pool"), 0 = unknown.
    # GamePlan: power plan to switch to while the game runs ('' = don't). PlanBefore: the plan to go
    # back to afterwards, kept here so it's put back even if ThrottleTray Lite was closed meanwhile.
    $cfg = [pscustomobject]@{ PriorityApp = 'VALORANT-Win64-Shipping.exe'; TagPriority = $true; Rules = @()
                              PoolDownMbps = 0.0; PoolUpMbps = 0.0; PoolTestedAt = ''
                              CpuRules = @(); AutoBalance = $true; GamePlan = ''; PlanBefore = ''; CpuFolded = @('windows')
                              AutoUpdate = $true; UpdateCheckedAt = ''; UpdateTried = ''; UpdateFailed = '' }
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
            if ($null -ne $j.AutoBalance) { $cfg.AutoBalance = [bool]$j.AutoBalance }
            if ($j.GamePlan) { $cfg.GamePlan = [string]$j.GamePlan }
            if ($j.PlanBefore) { $cfg.PlanBefore = [string]$j.PlanBefore }
            if ($null -ne $j.AutoUpdate) { $cfg.AutoUpdate = [bool]$j.AutoUpdate }
            foreach ($k in 'UpdateCheckedAt', 'UpdateTried', 'UpdateFailed') { if ($j.$k) { $cfg.$k = [string]$j.$k } }
            if ($null -ne $j.CpuFolded) { $folded = @($j.CpuFolded | ForEach-Object { [string]$_ }); $cfg.CpuFolded = @($script:CpuGroupKeys | Where-Object { $_ -in $folded }) }
            $cfg.CpuRules = @(foreach ($r in @($j.CpuRules)) {
                if (-not ($r -and $r.App)) { continue }
                $pri = if ([string]$r.Priority -in $script:PriorityClasses.Keys) { [string]$r.Priority } else { '' }
                $mask = [ThrottleTray.Processor]::ParseCores([string]$r.Cores)
                $cores = if ($mask) { [ThrottleTray.Processor]::FormatCores($mask) } else { '' }
                if (-not $pri -and -not $cores -and -not $r.Efficiency) { continue }
                $mode = if ($r.Mode -eq 'Gaming') { 'Gaming' } else { 'Always' }
                New-CpuRule ([string]$r.App) $pri $cores ([bool]$r.Efficiency) $mode
            })
        } catch { }
    }
    $cfg
}

function Save-Config($Cfg) {
    $dir = Split-Path -Parent $script:ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $out = [ordered]@{ PriorityApp = $Cfg.PriorityApp; TagPriority = [bool]$Cfg.TagPriority; Rules = @($Cfg.Rules)
                       PoolDownMbps = [double]$Cfg.PoolDownMbps; PoolUpMbps = [double]$Cfg.PoolUpMbps; PoolTestedAt = [string]$Cfg.PoolTestedAt
                       CpuRules = @($Cfg.CpuRules); AutoBalance = [bool]$Cfg.AutoBalance; GamePlan = [string]$Cfg.GamePlan; PlanBefore = [string]$Cfg.PlanBefore
                       CpuFolded = @($Cfg.CpuFolded)
                       AutoUpdate = [bool]$Cfg.AutoUpdate; UpdateCheckedAt = [string]$Cfg.UpdateCheckedAt
                       UpdateTried = [string]$Cfg.UpdateTried; UpdateFailed = [string]$Cfg.UpdateFailed }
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
    Set-RowIcon $Item $App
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
            if ($item.ImageKey -eq '*') { Set-RowIcon $item $item.Text }   # its path may be known by now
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

# The apps selected in the list (of the tab that's open). Ctrl+click and Shift+click select
# several, like in File Explorer.
function Get-SelectedApps {
    if ($script:tabs -and $script:tabs.SelectedTab -eq $script:tabCpu) { return @(Get-SelectedCpuApps) }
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
    if ($script:cpuList) { [ThrottleTray.Processor]::Refresh(); Update-CpuList }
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

# ---------------------------------------------------------------- the Processor tab

# The apps' processor use (its own function so the picture for the README can use example data).
function Get-CpuApps { [ThrottleTray.Processor]::Apps($true) }

function Format-Cpu([double]$Pct) {
    if ($Pct -lt 0.05) { return '' }
    if ($Pct -lt 10) { return ('{0:0.0}%' -f $Pct) }
    '{0:0}%' -f $Pct
}

function Find-CpuRule([string]$App) {
    @($script:cfg.CpuRules | Where-Object { $_.App -ieq $App }) | Select-Object -First 1
}

# "High, cores 0-15, efficiency mode"
function Get-CpuRuleText($Rule) {
    $parts = @()
    if ($Rule.Priority) { $parts += $script:PriorityLabels[$Rule.Priority] }
    if ($Rule.Cores) { $parts += "cores $($Rule.Cores)" }
    if ($Rule.Efficiency) { $parts += 'efficiency mode' }
    $parts -join ', '
}

function Test-LassoRunning { [bool](Get-Process -Name ProcessGovernor -ErrorAction SilentlyContinue) }

# Hands the rules that apply right now to the engine: 'Always' ones, plus 'Only while gaming'
# ones while the game runs. Auto-balance pauses while Process Lasso runs, so the two don't fight.
function Push-CpuRules([bool]$GameOn = $script:gameOn) {
    $P = [ThrottleTray.Processor]
    $P::Game = ([string]$script:cfg.PriorityApp).ToLowerInvariant()
    $P::Balance = [bool]$script:cfg.AutoBalance -and -not $script:lassoOn
    $list = foreach ($r in @($script:cfg.CpuRules)) {
        if ($r.Mode -ne 'Always' -and -not $GameOn) { continue }
        $class = if ($r.Priority) { [int]$script:PriorityClasses[$r.Priority] } else { 0 }
        [ThrottleTray.ProcRule]::new($r.App, $class, [ThrottleTray.Processor]::ParseCores($r.Cores), [bool]$r.Efficiency)
    }
    $P::SetRules([ThrottleTray.ProcRule[]]@($list))
}

function Test-CpuRowMatch($Item) {
    $q = if ($script:cpuSearch) { $script:cpuSearch.Text.Trim() } else { '' }
    (-not $q) -or $Item.Text.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Update-CpuFilter {
    $list = $script:cpuList
    $list.BeginUpdate()
    try {
        foreach ($item in @($script:cpuRows.Values)) {
            $show = Test-CpuRowMatch $item
            if ($show -and -not $item.ListView) { [void]$list.Items.Add($item) }
            elseif (-not $show -and $item.ListView) { $item.Selected = $false; $list.Items.Remove($item) }
        }
        $list.Sort()
    } finally { $list.EndUpdate() }
    Update-CpuGroups
    Update-CpuMatchCount
}

# The icon of a program file, kept in the image list both tabs' lists share (apps from the same
# file share it). Windows' plain program icon when there's no path.
function Get-AppIconKey([string]$Path) {
    $key = if ($Path) { $Path.ToLowerInvariant() } else { '*' }
    if (-not $script:appIcons.Images.ContainsKey($key)) {
        $bmp = try { [ThrottleTray.Ui]::SmallIcon($Path) } catch { $null }
        if (-not $bmp) { if ($key -eq '*') { return '' } else { return (Get-AppIconKey '') } }
        $script:appIcons.Images.Add($key, $bmp)
    }
    $key
}

# A running app's program file, by name (its own function so the README picture can use examples).
function Get-AppPath([string]$App) { [ThrottleTray.Processor]::PathOfApp($App) }

# A Network list row's icon. Until the app's path is known (the Processor engine sees a new
# program within a second) it gets the plain program icon, and the next refresh tries again.
function Set-RowIcon($Item, [string]$App) {
    if ($Item.ImageKey -and $Item.ImageKey -ne '*') { return }
    $key = Get-AppIconKey (Get-AppPath $App)
    if ($Item.ImageKey -ne $key) { $Item.ImageKey = $key }
}

function Test-CpuFolded([int]$Kind) { $script:CpuGroupKeys[$Kind] -in @($script:cfg.CpuFolded) }

# Group headers with their counts ("Background apps (28)"), and which groups are folded away.
# Clicking a group's header folds it, and that's saved. While searching every group is open, so
# no match is hidden. Headers are set directly: ListViewGroup.Header would unfold the group.
function Update-CpuGroups([switch]$Force) {
    $list = $script:cpuList
    if (-not $list -or -not $list.IsHandleCreated) { return }
    $searching = $script:cpuSearch -and [bool]$script:cpuSearch.Text.Trim()
    if (-not $script:cpuGroupsSet) { $Force = $true }   # a new list: set every group before reading folds back
    if (-not $searching -and -not $Force) {
        # A group the user clicked is one whose fold isn't what this last set it to.
        $folded = @($script:cfg.CpuFolded)
        $changed = $false
        for ($k = 0; $k -lt 3; $k++) {
            $now = [ThrottleTray.Ui]::IsGroupCollapsed($list, $script:cpuGroups[$k])
            if ($now -eq $script:cpuGroupState[$k].EndsWith('|True')) { continue }
            $changed = $true
            $folded = if ($now) { @($folded) + $script:CpuGroupKeys[$k] } else { @($folded | Where-Object { $_ -ne $script:CpuGroupKeys[$k] }) }
        }
        if ($changed) {
            $script:cfg.CpuFolded = @($script:CpuGroupKeys | Where-Object { $_ -in $folded })
            if ($script:canEdit) { try { Save-Config $script:cfg } catch { } }
        }
    }
    $counts = @(0, 0, 0)
    foreach ($item in $list.Items) { $k = [array]::IndexOf($script:cpuGroups, $item.Group); if ($k -ge 0) { $counts[$k]++ } }
    for ($k = 0; $k -lt 3; $k++) {
        $header = "$($script:CpuGroupNames[$k]) ($($counts[$k]))"
        $fold = (-not $searching) -and (Test-CpuFolded $k)
        $state = "$header|$fold"
        if ($Force -or $script:cpuGroupState[$k] -ne $state) {
            [ThrottleTray.Ui]::SetGroup($list, $script:cpuGroups[$k], $header, $fold)
            $script:cpuGroupState[$k] = $state
        }
    }
    $script:cpuGroupsSet = $true
}

function Update-CpuSortArrows {
    for ($i = 0; $i -lt $script:CpuColumns.Count; $i++) {
        $text = $script:CpuColumns[$i]
        if ($i -eq $script:cpuSorter.Column) { $text += ' ' + $(if ($script:cpuSorter.Descending) { [char]0x25BC } else { [char]0x25B2 }) }
        $script:cpuList.Columns[$i].Text = $text
    }
}

function Update-CpuMatchCount {
    if (-not $script:lblCpuMatches) { return }
    $q = $script:cpuSearch.Text.Trim()
    $shown = $script:cpuList.Items.Count
    $script:lblCpuMatches.Text = if (-not $q) { '' }
        elseif ($shown -eq 0) { "No apps match `"$q`"." }
        else { "Showing $shown of $($script:cpuRows.Count) apps" }
}

# Every running app, with its processor use, memory, priority, cores and rule. Runs every 2
# seconds while the tab is open. Rows are updated in place, like the Network list.
function Update-CpuList {
    $list = $script:cpuList
    if (-not $list) { return }
    $seen = @{}
    $list.BeginUpdate()
    try {
        foreach ($a in @(Get-CpuApps)) {
            $key = $a.Name.ToLowerInvariant()
            $seen[$key] = $true
            $item = $script:cpuRows[$key]
            $group = $script:cpuGroups[[int]$a.Kind]
            if (-not $item) {
                $item = New-Object Windows.Forms.ListViewItem($a.Name)
                for ($i = 1; $i -lt $script:CpuColumns.Count; $i++) { [void]$item.SubItems.Add('') }
                $item.Group = $group
                $script:cpuRows[$key] = $item
                if (Test-CpuRowMatch $item) { [void]$list.Items.Add($item) }
            } elseif ($item.Group -ne $group) { $item.Group = $group }   # e.g. it opened or closed its window
            $path = [string]$a.Path
            if (-not $item.ImageKey -or ($path -and $script:cpuIconPath[$key] -ne $path)) {
                $item.ImageKey = Get-AppIconKey $path
                $script:cpuIconPath[$key] = $path
            }
            Set-Cell $item 1 (Format-Cpu $a.Cpu) ([double]$a.Cpu)
            Set-Cell $item 2 (Format-Size $a.Memory) ([double]$a.Memory)
            Set-Cell $item 3 ([string]$a.Count) ([double]$a.Count)
            $pri = $a.Priority
            if ($a.Calmed) { $pri += ' (calmed)' }
            if ($a.Efficiency) { $pri += ', efficiency mode' }
            Set-Cell $item 4 $pri $null
            Set-Cell $item 5 $a.Cores $null

            $rule = if ($a.RuleApp) { Find-CpuRule $a.RuleApp } else { Find-CpuRule $a.Name }
            if ($rule) {
                $text = Get-CpuRuleText $rule
                if ($rule.App -ine $a.Name) { $text += " (via $($rule.App))" }
                if ($a.Blocked) { $text += ': blocked' }
                Set-Cell $item 6 $text $null
                $when = if ($rule.Mode -eq 'Always') { 'Always' } elseif ($script:gameOn) { 'While gaming (on now)' } else { 'While gaming' }
                Set-Cell $item 7 $when $null
            } else {
                Set-Cell $item 6 '' $null
                Set-Cell $item 7 '' $null
            }
            $color = if ($a.Blocked) { [Drawing.Color]::DarkRed }
                     elseif ($rule) { [Drawing.Color]::DarkOrange }
                     elseif ($a.Name -ieq $script:cfg.PriorityApp) { [Drawing.Color]::ForestGreen }
                     elseif ($a.Calmed) { [Drawing.Color]::FromArgb(0, 102, 204) }
                     else { [Drawing.SystemColors]::WindowText }
            if ($item.ForeColor -ne $color) { $item.ForeColor = $color }
        }
        foreach ($key in @($script:cpuRows.Keys)) {
            if ($seen.ContainsKey($key)) { continue }
            $old = $script:cpuRows[$key]
            if ($old.ListView) { $list.Items.Remove($old) }
            $old.Group = $null
            $script:cpuRows.Remove($key)
            $script:cpuIconPath.Remove($key)
        }
        $list.Sort()
    } finally { $list.EndUpdate() }
    Update-CpuGroups
    Update-CpuMatchCount
}

# The status line, the usage bar and the auto-balance line.
function Update-CpuStatus {
    if (-not $script:cpuStatus) { return }
    $P = [ThrottleTray.Processor]
    $on = @($script:cfg.CpuRules | Where-Object { $_.Mode -eq 'Always' -or $script:gameOn }).Count
    $all = @($script:cfg.CpuRules).Count
    if (-not $script:canEdit) {
        $script:cpuStatus.Text = 'View only: start ThrottleTray Lite as administrator to change priorities.'
        $script:cpuStatus.ForeColor = [Drawing.Color]::DarkRed
    } elseif ($script:lassoOn) {
        $script:cpuStatus.Text = 'Process Lasso is running too: auto-balance is paused, and its rules can undo these. Quit it to use this tab.'
        $script:cpuStatus.ForeColor = [Drawing.Color]::DarkOrange
    } else {
        $rulesText = if ($all -eq 0) { 'No processor rules yet' } elseif ($on -eq $all) { "$all processor rule(s) on" } else { "$on of $all processor rule(s) on ($($all - $on) only while gaming)" }
        $script:cpuStatus.Text = $rulesText + $(if ($script:cfg.AutoBalance) { ', auto-balance on' } else { ', auto-balance off' })
        $script:cpuStatus.ForeColor = if ($on) { [Drawing.Color]::ForestGreen } else { [Drawing.Color]::DimGray }
    }

    $total = [double]$P::Total
    $script:barCpu.Value = [int][math]::Min(1000, [math]::Round($total * 10))
    $state = if ($total -ge 90) { 2 } elseif ($total -ge 70) { 3 } else { 1 }
    if ($script:barCpu.IsHandleCreated -and $script:barCpu.Tag -ne $state) { [ThrottleTray.Ui]::SetBarState($script:barCpu, $state); $script:barCpu.Tag = $state }
    $script:lblCpu.Text = '{0:0}% busy ({1} threads)' -f $total, [Environment]::ProcessorCount

    $calmedNow = @($script:cpuRows.Values | Where-Object { $_.SubItems[4].Text -like '*(calmed)*' } | ForEach-Object { $_.Text })
    $script:lblCalmed.Text = if ($script:lassoOn) { 'Auto-balance is paused while Process Lasso is running.' }
        elseif (-not $script:cfg.AutoBalance) { 'Auto-balance is off.' }
        else { "Calmed $($P::CalmedCount) time(s) since ThrottleTray Lite started. Calmed now: $(if ($calmedNow) { $calmedNow -join ', ' } else { 'none' })." }
    $script:lblPlanNow.Text = "Power plan now: $((Get-PowerPlans | Where-Object Active | Select-Object -First 1).Name)"
}

# ---- power plans (powercfg is part of Windows)

function Get-PowerPlans {
    $now = [Environment]::TickCount
    if ($script:plans -and ($now - $script:plansAt) -lt 5000) { return $script:plans }   # cached a few seconds
    $script:plans = @(foreach ($line in @(powercfg.exe /list)) {
        if ($line -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((.*)\)\s*(\*)?\s*$') {
            [pscustomobject]@{ Guid = $Matches[1].ToLowerInvariant(); Name = $Matches[2]; Active = [bool]$Matches[3] }
        }
    })
    $script:plansAt = $now
    $script:plans
}

function Get-ActivePlan { [string](Get-PowerPlans | Where-Object Active | Select-Object -First 1).Guid }

function Set-PowerPlan([string]$Guid) {
    $script:plans = $null
    if ($script:dryRun) { $script:planLog += , $Guid; return }
    powercfg.exe /setactive $Guid | Out-Null
}

# While the game runs, switch to the chosen power plan; afterwards, back to the one before.
function Update-GamePlan([bool]$GameOn) {
    if (-not $script:canEdit -or $script:Snapshot) { return }
    $want = if ($GameOn -and $script:cfg.GamePlan) { $script:cfg.GamePlan } else { '' }
    $active = Get-ActivePlan
    if ($want) {
        if ($active -ne $want -and @(Get-PowerPlans | Where-Object Guid -eq $want).Count) {
            if (-not $script:cfg.PlanBefore) { $script:cfg.PlanBefore = $active; Save-Config $script:cfg }
            Set-PowerPlan $want
        }
    } elseif ($script:cfg.PlanBefore) {
        if ($active -ne $script:cfg.PlanBefore) { Set-PowerPlan $script:cfg.PlanBefore }
        $script:cfg.PlanBefore = ''
        Save-Config $script:cfg
    }
}

# ---- CPU cores choices: all, each group of cores that shares a cache, or your own pick

function Initialize-CoreChoices {
    $P = [ThrottleTray.Processor]
    $all = $P::AllCores
    $choices = @([pscustomobject]@{ Text = "Don't change"; Mask = [uint64]0 },
                 [pscustomobject]@{ Text = "All cores ($($P::FormatCores($all)))"; Mask = [uint64]$all })
    $groups = @($P::CacheGroups())
    if ($groups.Count -gt 1) {
        $biggest = ($groups | Measure-Object CacheBytes -Maximum).Maximum
        $sameSize = @($groups | Where-Object CacheBytes -eq $biggest).Count -eq $groups.Count
        foreach ($g in $groups) {
            $text = 'Cores {0} ({1:0} MB cache)' -f $P::FormatCores($g.Mask), ($g.CacheBytes / 1MB)
            if (-not $sameSize -and $g.CacheBytes -eq $biggest) { $text += ': best for most games' }
            elseif (-not $sameSize) { $text += ': fastest clock speed' }
            $choices += [pscustomobject]@{ Text = $text; Mask = [uint64]$g.Mask }
        }
    }
    $choices += [pscustomobject]@{ Text = 'Choose cores...'; Mask = [uint64]::MaxValue }
    $script:coreChoices = $choices
    $box = $script:cmbCores
    $box.Items.Clear()
    foreach ($c in $choices) { [void]$box.Items.Add($c.Text) }
    $script:coreIndex = 0
    $box.SelectedIndex = 0
}

function Get-CoreMask { [uint64]$script:coreChoices[$script:cmbCores.SelectedIndex].Mask }

# Selects the choice for a mask, adding "Cores 0-3, 8" just above "Choose cores..." when it isn't
# one of the usual ones (replacing an earlier pick of your own).
function Set-CoreChoice([uint64]$Mask) {
    $choices = @($script:coreChoices | Where-Object { -not $_.Custom })
    $i = -1
    for ($k = 0; $k -lt $choices.Count - 1; $k++) { if ($choices[$k].Mask -eq $Mask) { $i = $k; break } }
    if ($i -lt 0) {
        $i = $choices.Count - 1
        $custom = [pscustomobject]@{ Text = "Cores $([ThrottleTray.Processor]::FormatCores($Mask))"; Mask = $Mask; Custom = $true }
        $choices = @($choices[0..($i - 1)]) + @($custom) + @($choices[-1])
    }
    $script:settingCores = $true
    try {
        if ((@($script:cmbCores.Items) -join '|') -ne (@($choices | ForEach-Object { $_.Text }) -join '|')) {
            $script:cmbCores.Items.Clear()
            foreach ($c in $choices) { [void]$script:cmbCores.Items.Add($c.Text) }
        }
        $script:coreChoices = $choices
        $script:cmbCores.SelectedIndex = $i
        $script:coreIndex = $i
    } finally { $script:settingCores = $false }
}

# The cores box: picking "Choose cores..." opens the picker; Cancel goes back to the earlier choice.
function Invoke-CoreChoice {
    if ($script:settingCores) { return }
    $box = $script:cmbCores
    if ($box.SelectedIndex -ne $box.Items.Count - 1) { $script:coreIndex = $box.SelectedIndex; return }
    $before = [uint64]$script:coreChoices[$script:coreIndex].Mask
    $m = Show-CorePicker $before
    if ($null -ne $m) { Set-CoreChoice ([uint64]$m) } else { Set-CoreChoice $before }
}

# A small window with a box per core. Returns the cores picked, or $null for Cancel.
function Show-CorePicker([uint64]$Mask) {
    $P = [ThrottleTray.Processor]
    $all = [uint64]$P::AllCores
    if ($Mask -eq 0) { $Mask = $all }
    $n = [Environment]::ProcessorCount
    $cols = 8
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = 'Choose CPU cores'; $dlg.FormBorderStyle = 'FixedDialog'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $dlg.StartPosition = 'CenterParent'; $dlg.Font = $script:form.Font; $dlg.ShowInTaskbar = $false
    $rows = [math]::Ceiling($n / $cols)
    $dlg.ClientSize = New-Object Drawing.Size(($cols * 74 + 24), (96 + $rows * 26))
    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = 'The app may only run on the cores you tick. Windows numbers them the way Task Manager does.'
    $lbl.Location = New-Object Drawing.Point(12, 10); $lbl.Size = New-Object Drawing.Size(($cols * 74), 34)
    $dlg.Controls.Add($lbl)
    $boxes = @()
    for ($i = 0; $i -lt $n -and $i -lt 64; $i++) {
        $cb = New-Object Windows.Forms.CheckBox
        $cb.Text = "CPU $i"; $cb.Checked = ($Mask -band ([uint64]1 -shl $i)) -ne 0
        $cb.Location = New-Object Drawing.Point((12 + ($i % $cols) * 74), (48 + [math]::Floor($i / $cols) * 26))
        $cb.Size = New-Object Drawing.Size(72, 24)
        $dlg.Controls.Add($cb); $boxes += $cb
    }
    $y = 56 + $rows * 26
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'OK'; $ok.DialogResult = 'OK'
    $ok.Location = New-Object Drawing.Point(($dlg.ClientSize.Width - 180), $y); $ok.Size = New-Object Drawing.Size(80, 28)
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Cancel'; $cancel.DialogResult = 'Cancel'
    $cancel.Location = New-Object Drawing.Point(($dlg.ClientSize.Width - 92), $y); $cancel.Size = New-Object Drawing.Size(80, 28)
    $dlg.Controls.AddRange(@($ok, $cancel)); $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
    try {
        if ($dlg.ShowDialog($script:form) -ne 'OK') { return $null }
        $m = [uint64]0
        for ($i = 0; $i -lt $boxes.Count; $i++) { if ($boxes[$i].Checked) { $m = $m -bor ([uint64]1 -shl $i) } }
        if ($m -eq 0) { Show-Message 'Pick at least one core.'; return $null }
        $m
    } finally { $dlg.Dispose() }
}

# ---- rules

function Get-SelectedCpuApps { @($script:cpuList.SelectedItems | ForEach-Object { $_.Text }) }

function Update-CpuButtons {
    $n = $script:cpuList.SelectedItems.Count
    $script:btnCpuSet.Text = if ($n -gt 1) { "Set $n rules" } else { 'Set rule' }
    $script:btnCpuRemove.Text = if ($n -gt 1) { "Remove $n rules" } else { 'Remove rule' }
    $script:btnCpuEnd.Text = if ($n -gt 1) { "End $n tasks" } else { 'End task' }
}

function Save-CpuRules {
    Save-Config $script:cfg
    Push-CpuRules
    Update-CpuList; Update-CpuStatus
}

# Gives every selected app the priority, cores and efficiency mode chosen below the list.
function Set-CpuRules {
    $apps = @(Get-SelectedCpuApps)
    if ($apps.Count -eq 0) { Show-Message 'Select one or more apps in the list first. Ctrl+click or Shift+click selects several.'; return }
    $pri = @($script:PriorityLabels.Keys)[$script:cmbPri.SelectedIndex]
    $mask = Get-CoreMask
    $cores = if ($mask -and $mask -ne [uint64]::MaxValue) { [ThrottleTray.Processor]::FormatCores($mask) } else { '' }
    $eco = [bool]$script:chkEco.Checked
    if (-not $pri -and -not $cores -and -not $eco) { Show-Message 'Choose a priority, CPU cores or efficiency mode first.'; return }
    $skipped = @($apps | Where-Object { [ThrottleTray.Processor]::WindowsApps.ContainsKey($_) })
    $apps = @($apps | Where-Object { $_ -notin $skipped })
    $mode = if ($script:cmbCpuMode.SelectedIndex -eq 0) { 'Always' } else { 'Gaming' }
    if ($apps.Count) {
        $rules = @($script:cfg.CpuRules | Where-Object { $_.App -notin $apps })
        foreach ($app in $apps) { $rules += New-CpuRule $app $pri $cores $eco $mode }
        $script:cfg.CpuRules = $rules
        Save-CpuRules
    }
    if ($skipped) { Show-Message "Skipped, because Windows needs them: $($skipped -join ', ')." }
}

function Remove-CpuRules([string[]]$Apps) {
    if (-not $Apps) { return }
    $script:cfg.CpuRules = @($script:cfg.CpuRules | Where-Object { $_.App -notin $Apps })
    Save-CpuRules
}

# Brings Process Lasso's priority and CPU core rules over (from its settings file; Process Lasso
# itself isn't changed). Apps that already have a rule here keep it.
function Import-LassoRules {
    if (-not (Test-Path -LiteralPath $script:LassoConfig)) { Show-Message "Process Lasso's settings weren't found on this PC."; return }
    $lines = @(Get-Content -LiteralPath $script:LassoConfig)
    $values = {
        param([string]$Key)
        $line = $lines | Where-Object { $_ -like "$Key=*" } | Select-Object -First 1
        if ($line) { @($line.Substring($Key.Length + 1) -split ',' | ForEach-Object { $_.Trim() }) } else { @() }
    }
    $found = [ordered]@{}
    $names = @{ idle = 'Idle'; belownormal = 'BelowNormal'; normal = 'Normal'; abovenormal = 'AboveNormal'; high = 'High'; realtime = 'High' }
    $pri = & $values 'DefaultPriorities'
    for ($i = 0; $i + 1 -lt $pri.Count; $i += 2) {
        $p = $names[$pri[$i + 1].ToLowerInvariant()]
        if (-not $pri[$i] -or -not $p) { continue }
        if (-not $found.Contains($pri[$i])) { $found[$pri[$i]] = @{ Priority = ''; Cores = '' } }
        $found[$pri[$i]].Priority = $p
    }
    $aff = & $values 'DefaultAffinitiesEx'
    $allCores = 0
    for ($i = 0; $i + 2 -lt $aff.Count; $i += 3) {
        $mask = [ThrottleTray.Processor]::ParseCores($aff[$i + 2])
        if (-not $aff[$i] -or $aff[$i + 1] -ne '0' -or -not $mask) { continue }
        if (($mask -band [ThrottleTray.Processor]::AllCores) -eq [ThrottleTray.Processor]::AllCores) { $allCores++; continue }   # all cores: nothing to change
        if (-not $found.Contains($aff[$i])) { $found[$aff[$i]] = @{ Priority = ''; Cores = '' } }
        $found[$aff[$i]].Cores = [ThrottleTray.Processor]::FormatCores($mask)
    }
    $new = @(foreach ($app in $found.Keys) { if (-not (Find-CpuRule $app)) { New-CpuRule $app $found[$app].Priority $found[$app].Cores $false 'Always' } })
    $have = $found.Count - $new.Count
    if ($new.Count -eq 0) { Show-Message "Nothing new to import: Process Lasso has no priority or CPU core rules that aren't here already."; return }
    $shown = @($new | Select-Object -First 12 | ForEach-Object { "$($_.App): $(Get-CpuRuleText $_)" })
    if ($new.Count -gt 12) { $shown += "... and $($new.Count - 12) more" }
    $text = "Import $($new.Count) rule(s) from Process Lasso?`n`n$($shown -join "`n")`n`n" +
            "They apply every time those apps run. Rules with a backslash match folders, like every game in a Steam library."
    if ($have) { $text += " $have app(s) already have a rule here and keep it." }
    if ($allCores) { $text += " $allCores rule(s) that allow all cores are left out, as they change nothing." }
    $text += "`n`nProcess Lasso itself isn't changed. Quit it afterwards, so the two don't both manage your apps."
    if (-not (Show-Question $text)) { return }
    $script:cfg.CpuRules = @($script:cfg.CpuRules) + $new
    Save-CpuRules
}

# Every rule, including ones for apps that aren't running and folder patterns, to look over or remove.
function Update-RulesView {
    $lv = $script:rulesView
    $lv.BeginUpdate()
    try {
        $lv.Items.Clear()
        foreach ($r in @($script:cfg.CpuRules | Sort-Object App)) {
            $it = New-Object Windows.Forms.ListViewItem($r.App)
            [void]$it.SubItems.Add((Get-CpuRuleText $r))
            [void]$it.SubItems.Add($(if ($r.Mode -eq 'Always') { 'Always' } else { 'While gaming' }))
            [void]$lv.Items.Add($it)
        }
    } finally { $lv.EndUpdate() }
}

function Remove-RulesViewSelection {
    $apps = @($script:rulesView.SelectedItems | ForEach-Object { $_.Text })
    if ($apps) { Remove-CpuRules $apps; Update-RulesView }
}

function Show-CpuRules {
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = 'Processor rules'; $dlg.StartPosition = 'CenterParent'; $dlg.ShowInTaskbar = $false
    $dlg.MinimizeBox = $false; $dlg.Font = $script:form.Font
    $dlg.ClientSize = New-Object Drawing.Size(720, 420); $dlg.MinimumSize = New-Object Drawing.Size(560, 300)
    $lv = New-Object Windows.Forms.ListView
    $lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $true; $lv.HideSelection = $false
    $lv.Location = New-Object Drawing.Point(10, 10); $lv.Size = New-Object Drawing.Size(700, 356); $lv.Anchor = 'Top, Bottom, Left, Right'
    [void]$lv.Columns.Add('App, or folder pattern', 300); [void]$lv.Columns.Add('Rule', 260); [void]$lv.Columns.Add('When', 120)
    $dlg.Controls.Add($lv)
    $script:rulesView = $lv
    Update-RulesView

    $buttons = @()
    foreach ($b in @(@('Remove', 10, 'Bottom, Left'), @('Remove all rules', 146, 'Bottom, Left'), @('Close', 580, 'Bottom, Right'))) {
        $btn = New-Object Windows.Forms.Button
        $btn.Text = $b[0]; $btn.Size = New-Object Drawing.Size(130, 28); $btn.Location = New-Object Drawing.Point($b[1], 378); $btn.Anchor = $b[2]
        $dlg.Controls.Add($btn); $buttons += $btn
    }
    $buttons[0].Enabled = $script:canEdit
    $buttons[1].Enabled = $script:canEdit
    $buttons[0].Add_Click({ Remove-RulesViewSelection })
    $buttons[1].Add_Click({
        if (@($script:cfg.CpuRules).Count -and (Show-Question 'Remove every processor rule? Running apps go back to how they were.')) {
            $script:cfg.CpuRules = @(); Save-CpuRules; Update-RulesView
        }
    })
    $buttons[2].DialogResult = 'Cancel'; $dlg.CancelButton = $buttons[2]
    $lv.Add_KeyDown({ param($s, $e) if ($e.KeyCode -eq 'Delete' -and $script:canEdit) { Remove-RulesViewSelection } })
    try { [void]$dlg.ShowDialog($script:form) } finally { $script:rulesView = $null; $dlg.Dispose() }
}

# ---------------------------------------------------------------- updates
# Unless "Update automatically" is off (tray menu), the app looks at this project's latest GitHub
# release 2 minutes after it starts and then every 6 hours. A newer version's installer is
# downloaded to the settings folder (only administrators can change files there) and checked
# against the SHA-256 GitHub lists for it. Once the game isn't running and the window isn't open,
# it runs with /update: that closes this copy, installs, and starts the new version in the tray.
# Limits stay on meanwhile (they're Windows policies). Nothing is sent but the requests themselves.

# This copy's version, from ThrottleTrayLite.exe ('' when the script runs without it).
function Get-AppVersion {
    $exe = Join-Path $script:AppDir 'ThrottleTrayLite.exe'
    try { if (Test-Path -LiteralPath $exe) { return ([string](Get-Item -LiteralPath $exe).VersionInfo.ProductVersion).Trim() } } catch { }
    ''
}

# Whether version $New is newer than $Old (semantic versions; 1.6.0-beta.1 is older than 1.6.0).
# An unknown version is never older, so a copy that can't tell its version never updates.
function Test-NewerVersion([string]$New, [string]$Old) {
    $re = '^v?(\d{1,9})\.(\d{1,9})\.(\d{1,9})(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$'
    if ($New -notmatch $re) { return $false }
    $n = [version]('{0}.{1}.{2}' -f $Matches[1], $Matches[2], $Matches[3]); $nPre = [string]$Matches[4]
    if ($Old -notmatch $re) { return $false }
    $o = [version]('{0}.{1}.{2}' -f $Matches[1], $Matches[2], $Matches[3]); $oPre = [string]$Matches[4]
    if ($n -ne $o) { return $n -gt $o }
    [bool]$oPre -and -not $nPre
}

function Get-UpdateDir { Join-Path (Split-Path -Parent $script:ConfigPath) 'Update' }
function Get-UpdateAgent { "ThrottleTrayLite/$(if ($script:AppVersion) { $script:AppVersion } else { '0' })" }
function Get-ReleasePage([string]$Version) { "https://github.com/$($script:UpdateRepo)/releases/tag/v$Version" }

function Get-Sha256($Data) {   # bytes, or an open file
    $sha = [Security.Cryptography.SHA256]::Create()
    try { -join ($sha.ComputeHash($Data) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
}

# Reads GitHub's answer about the latest release: its version, whether it's newer than this copy,
# and where its installer is and what its SHA-256 must be. Throws, in plain words, if something's off.
function Read-UpdateRelease([byte[]]$Json) {
    $rel = [Text.Encoding]::UTF8.GetString($Json) | ConvertFrom-Json
    $version = ([string]$rel.tag_name) -replace '^v', ''
    $u = [pscustomobject]@{ Version = $version; Newer = $false; Url = ''; Hash = ''; Setup = ''; Page = '' }
    if ($rel.draft -or $rel.prerelease -or $version -notmatch '^\d{1,9}\.\d{1,9}\.\d{1,9}$') { return $u }   # full releases only
    $u.Page = Get-ReleasePage $version
    $u.Newer = Test-NewerVersion $version $script:AppVersion
    if (-not $u.Newer) { return $u }
    $asset = @($rel.assets | Where-Object { $_.name -eq 'ThrottleTrayLite-Setup.exe' }) | Select-Object -First 1
    if (-not $asset) { throw "Version $version has no installer on GitHub yet." }
    $u.Url = [string]$asset.browser_download_url
    if (-not $u.Url.StartsWith($script:UpdateDownloads, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Version $version's installer isn't on this project's GitHub page, so it wasn't used."
    }
    # The SHA-256 GitHub worked out for the file, or else the one in the release notes.
    $u.Hash = if ([string]$asset.digest -match '^sha256:([0-9a-f]{64})$') { $Matches[1].ToLowerInvariant() }
              elseif ([string]$rel.body -match 'SHA-256 of ThrottleTrayLite-Setup\.exe:\W*([0-9a-f]{64})') { $Matches[1].ToLowerInvariant() }
              else { throw "Version $version's installer has no SHA-256 listed, so it can't be checked." }
    $u
}

# Empties and re-creates the download folder: administrators and Windows can change it, everyone
# can read it. (Its parent, the settings folder, is set up the same way by the installer.)
function New-UpdateFolder([string]$Dir) {
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($r in @(('S-1-5-32-544', 'FullControl'), ('S-1-5-18', 'FullControl'), ('S-1-5-32-545', 'ReadAndExecute'))) {
        $sid = New-Object Security.Principal.SecurityIdentifier($r[0])
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, $r[1], 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    [void][IO.Directory]::CreateDirectory($Dir, $acl)
}

# Checks a downloaded installer and keeps it for Start-UpdateInstall.
function Save-UpdateSetup($Update, [byte[]]$Data) {
    if ((Get-Sha256 $Data) -ne $Update.Hash) { throw "The downloaded installer doesn't match the SHA-256 GitHub lists for it, so it wasn't used." }
    $dir = Get-UpdateDir
    New-UpdateFolder $dir
    $file = Join-Path $dir "ThrottleTrayLite-Setup-$($Update.Version).exe"
    [IO.File]::WriteAllBytes($file, $Data)
    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
    if ($info.ProductName -ne 'ThrottleTray Lite' -or ([string]$info.ProductVersion).Trim() -ne $Update.Version) {
        Remove-Item -LiteralPath $file -Force
        throw "The downloaded installer isn't ThrottleTray Lite $($Update.Version), so it wasn't used."
    }
    $Update.Setup = $file
}

# Starts a check (one at a time). -Manual: the user asked, so say what was found.
function Start-UpdateCheck([switch]$Manual) {
    if ($Manual) { $script:updateManual = $true }
    if ($script:updateFetch) { Update-UpdateMenu; return }
    if (-not $script:AppVersion) {
        if ($Manual) { $script:updateManual = $false; Show-Message "This copy of ThrottleTray Lite doesn't know its version, so it can't update. Install it with ThrottleTrayLite-Setup.exe." }
        return
    }
    $script:updateFetchFor = $null
    $script:updateFetch = [ThrottleTray.Download]::Start($script:UpdateApi, (Get-UpdateAgent), 'application/vnd.github+json', 1MB)
    $script:nextUpdateCheck = [DateTime]::UtcNow + $script:UpdateEvery
    if ($script:canUpdate) {
        $script:cfg.UpdateCheckedAt = [DateTime]::UtcNow.ToString('o')
        try { Save-Config $script:cfg } catch { }
    }
    Update-UpdateMenu
}

# A download of the check finished: read the release, then download its installer if it's newer
# (and this copy can install it), then check that.
function Complete-UpdateFetch {
    $fetch = $script:updateFetch; $u = $script:updateFetchFor
    $script:updateFetch = $null; $script:updateFetchFor = $null
    try {
        if ($fetch.Error) { throw $fetch.Error }
        if (-not $u) {
            $u = Read-UpdateRelease $fetch.Data
            if ($u.Newer -and $script:canUpdate) {
                $script:updateFetchFor = $u
                $script:updateFetch = [ThrottleTray.Download]::Start($u.Url, (Get-UpdateAgent), 'application/octet-stream', 20MB)
                return
            }
        } else {
            Save-UpdateSetup $u $fetch.Data
        }
        $script:updateError = ''
        Complete-UpdateCheck $u
    } catch {
        $script:updateError = $_.Exception.Message
        $script:nextUpdateCheck = [DateTime]::UtcNow.AddHours(1)
        $manual = $script:updateManual; $script:updateManual = $false
        Update-UpdateMenu
        if ($manual) { Show-Message "Couldn't check for updates: $($script:updateError)" 'Warning' }
    }
}

function Complete-UpdateCheck($u) {
    $manual = $script:updateManual; $script:updateManual = $false
    $script:updatePending = if ($u.Newer) { $u } else { $null }
    Update-UpdateMenu
    if (-not $manual) { return }   # Invoke-UpdateTick installs it when the time is right
    if (-not $u.Newer) { Show-Message "You have the latest version, $($script:AppVersion)."; return }
    $q = "ThrottleTray Lite $($u.Version) is out (you have $($script:AppVersion))."
    if (-not $u.Setup) {
        if (Show-Question "$q`n`nUpdating needs administrator rights. Open its download page?") { Open-Page $u.Page }
        return
    }
    if (Show-Question "$q`n`nUpdate now? ThrottleTray Lite closes for a few seconds and comes back in the tray. Your limits stay on.") {
        Invoke-UpdateInstall $u -Manual
    } else {
        $script:updateDeclined = $u.Version   # not on its own this time, then
    }
}

# Runs a downloaded installer with /update. The file is checked again, and kept open so nothing can
# change it, until the installer has started. The installer then closes this copy (Invoke-Signals).
function Start-UpdateInstall($Update) {
    $fs = [IO.File]::Open($Update.Setup, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ((Get-Sha256 $fs) -ne $Update.Hash) { throw 'the downloaded installer changed after it was checked.' }
        $script:cfg.UpdateTried = $Update.Version   # the new version reads this to say how it went
        Save-Config $script:cfg
        $psi = New-Object Diagnostics.ProcessStartInfo($Update.Setup, '/update')
        $psi.UseShellExecute = $false
        $psi.WorkingDirectory = Split-Path -Parent $Update.Setup
        $script:updateProcess = [Diagnostics.Process]::Start($psi)
        Update-UpdateMenu
    } catch {
        $script:cfg.UpdateTried = ''
        throw
    } finally {
        $fs.Dispose()
    }
}

function Invoke-UpdateInstall($Update, [switch]$Manual) {
    try { Start-UpdateInstall $Update }
    catch {
        $msg = "ThrottleTray Lite couldn't start the update to $($Update.Version): $($_.Exception.Message)"
        if ($Manual) { $script:updatePending = $null; Update-UpdateMenu; Show-Message $msg 'Warning' }
        else { Set-UpdateFailed $Update.Version $msg }
    }
}

# An update didn't work: say so once, and don't try that version again on its own.
function Set-UpdateFailed([string]$Version, [string]$Text) {
    $script:cfg.UpdateTried = ''
    $script:cfg.UpdateFailed = $Version
    try { Save-Config $script:cfg } catch { }
    $script:updatePending = $null
    Update-UpdateMenu
    Show-TrayNote "$Text To try again, right-click the tray icon and choose Check for updates." 'Warning'
}

# After an update the new version starts in the tray, and says once how it went (10 seconds in,
# when the installer has written its log).
function Show-UpdateResult {
    $v = [string]$script:cfg.UpdateTried
    if (-not $v -or -not $script:canUpdate) { return }
    if ($v -eq $script:AppVersion) {
        $script:cfg.UpdateTried = ''; $script:cfg.UpdateFailed = ''
        try { Save-Config $script:cfg } catch { }
        Show-TrayNote "Updated to $v. Click here to see what's new." 'Info' (Get-ReleasePage $v)
    } else {
        $why = ''
        try { $why = [string](@(Get-Content -LiteralPath (Join-Path (Get-UpdateDir) 'setup.log') -ErrorAction Stop | Where-Object { $_ -like 'ERROR*' }) | Select-Object -First 1) } catch { }
        Set-UpdateFailed $v ("ThrottleTray Lite couldn't update to $v." + $(if ($why) { " $($why -replace '^ERROR:\s*', '')" } else { '' }))
    }
}

# Every second: the check's downloads, the next check, and installing a waiting update once the
# game isn't running and the window isn't open.
function Invoke-UpdateTick {
    if ($script:updateResultDue -and [DateTime]::UtcNow -ge $script:updateResultDue) { $script:updateResultDue = $null; Show-UpdateResult }
    if ($script:updateFetch) { if ($script:updateFetch.Done) { Complete-UpdateFetch }; return }
    if ($script:updateProcess) {
        # The installer closes this copy when it starts installing; ending with this copy still
        # here means it couldn't.
        if ($script:updateProcess.HasExited) {
            $code = $script:updateProcess.ExitCode; $v = [string]$script:cfg.UpdateTried
            $script:updateProcess = $null
            Set-UpdateFailed $v "ThrottleTray Lite couldn't update to $v (its installer stopped with code $code)."
        }
        return
    }
    if (-not $script:canUpdate -or -not $script:cfg.AutoUpdate) { return }
    if ([DateTime]::UtcNow -ge $script:nextUpdateCheck) { Start-UpdateCheck; return }
    $u = $script:updatePending
    if ($u -and $u.Setup -and $u.Version -ne $script:cfg.UpdateFailed -and $u.Version -ne $script:updateDeclined -and
        -not $script:gameOn -and -not ($script:form -and $script:form.Visible)) {
        Invoke-UpdateInstall $u
    }
}

# When the first check is due: 2 minutes after start, but not sooner than 6 hours after the last one.
function Initialize-UpdateSchedule {
    $last = [DateTime]::MinValue
    try { if ($script:cfg.UpdateCheckedAt) { $last = [DateTime]::Parse($script:cfg.UpdateCheckedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() } } catch { }
    $now = [DateTime]::UtcNow
    $script:updateResultDue = $now.AddSeconds(10)
    if ($last -gt $now) { $last = [DateTime]::MinValue }   # the clock was changed
    $script:nextUpdateCheck = $now + $script:UpdateFirstWait
    if ($last -ne [DateTime]::MinValue -and $last + $script:UpdateEvery -gt $script:nextUpdateCheck) { $script:nextUpdateCheck = $last + $script:UpdateEvery }
}

function Set-AutoUpdate([bool]$On) {
    if ([bool]$script:cfg.AutoUpdate -eq $On) { return }
    $script:cfg.AutoUpdate = $On
    try { Save-Config $script:cfg } catch { }
}

# The tray menu's update item: Check for updates, or Update to x.y.z once one is waiting.
function Update-UpdateMenu {
    if (-not $script:miUpdate) { return }
    $script:miUpdate.Text = if ($script:updateFetch -and $script:updateManual) { 'Checking for updates...' }
                            elseif ($script:updatePending) { "Update to $($script:updatePending.Version)" }
                            else { 'Check for updates' }
    $script:miUpdate.Enabled = -not ($script:updateFetch -and $script:updateManual) -and -not $script:updateProcess
}

function Invoke-UpdateMenu {
    $u = $script:updatePending
    if (-not $u) { Start-UpdateCheck -Manual }
    elseif ($u.Setup) { Invoke-UpdateInstall $u -Manual }
    else { Open-Page $u.Page }
}

# A note from the tray icon (a notification; it never takes the focus). Clicking it opens $Page.
function Show-TrayNote([string]$Text, [string]$Icon = 'Info', [string]$Page = '') {
    if (-not $script:tray) { return }
    $script:trayNotePage = $Page
    $script:tray.ShowBalloonTip(10000, 'ThrottleTray Lite', $Text, [Windows.Forms.ToolTipIcon]$Icon)
}

# Opens one of this project's GitHub pages in the browser, as the signed-in user rather than as
# administrator (Explorer hands it to the browser).
function Open-Page([string]$Url) {
    if (-not $Url -or -not $Url.StartsWith("https://github.com/$($script:UpdateRepo)/", [StringComparison]::OrdinalIgnoreCase)) { return }
    try { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList "`"$Url`"" } catch { }
}

# Quits the app the normal way, so FormClosing turns gaming limits and rules off.
function Close-App {
    # Started in the tray, the window may never have been created, and Close() on it then only
    # throws it away: no FormClosing, no FormClosed, and the app keeps running in the tray.
    # Creating it first (it stays hidden) makes Close() go through them.
    if (-not $script:form.IsHandleCreated) { [void]$script:form.Handle }
    $script:form.Close()
}

# A second launch asks this copy to show its window; the installer asks it to close.
function Invoke-Signals {
    if ($script:showSignal -and $script:showSignal.WaitOne(0)) { Show-MainWindow }
    if ($script:exitSignal -and $script:exitSignal.WaitOne(0)) {
        $script:closingForSetup = $true   # see FormClosing
        Close-App
    }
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
        # The installer sets this to close the app properly before an update or uninstall.
        $script:exitSignal = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, 'Local\ThrottleTrayLite.Exit')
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
    $form.ClientSize = New-Object Drawing.Size(928, 740)   # room for the tabs around the same layout as before
    $form.MinimumSize = New-Object Drawing.Size(948, 624)
    $form.KeyPreview = $true   # for Ctrl+F
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)
    if (Test-Path -LiteralPath $script:IconPath) { $form.Icon = New-Object Drawing.Icon($script:IconPath) }
    $script:form = $form
    $tips = New-Object Windows.Forms.ToolTip
    $tips.AutoPopDelay = 15000

    # Tabs first, at full size, so everything placed in them below starts at its real width.
    # Pages keep the window's own background, so the Network tab looks the way it always has.
    $tabs = New-Object Windows.Forms.TabControl
    $tabs.Dock = 'Fill'
    $form.Controls.Add($tabs)
    $tabNet = New-Object Windows.Forms.TabPage('Network')
    $tabCpu = New-Object Windows.Forms.TabPage('Processor')
    # Until the window exists, pages stay at 200x100, which would squash what goes in them: give
    # them their real size now (the tabs take 8 pixels across and 26 down).
    $pageSize = New-Object Drawing.Size(($form.ClientSize.Width - 8), ($form.ClientSize.Height - 26))
    foreach ($t in @($tabNet, $tabCpu)) {
        $t.UseVisualStyleBackColor = $false; $t.BackColor = [Drawing.SystemColors]::Control
        [void]$tabs.TabPages.Add($t)
        $t.Size = $pageSize
    }
    $script:tabs = $tabs; $script:tabNet = $tabNet; $script:tabCpu = $tabCpu
    $pageWidth = $pageSize.Width

    $status = New-Object Windows.Forms.Label
    $status.Dock = 'Top'; $status.Height = 36; $status.TextAlign = 'MiddleLeft'
    $status.Padding = New-Object Windows.Forms.Padding(10, 0, 10, 0)
    $status.Font = New-Object Drawing.Font('Segoe UI Semibold', 10)
    $script:status = $status

    # --- "Your connection": live totals against your pool (your normal speed), and the upload budget.
    # Sized to the window before anything goes in it, so the anchored controls start in place.
    $poolPanel = New-Object Windows.Forms.Panel
    $poolPanel.Size = New-Object Drawing.Size($pageWidth, 140)
    $poolPanel.Padding = New-Object Windows.Forms.Padding(8, 0, 8, 6)
    $poolPanel.Dock = 'Top'
    $group = New-Object Windows.Forms.GroupBox
    $group.Text = 'Your connection'
    $group.Size = New-Object Drawing.Size(($pageWidth - 16), 134)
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
    $searchPanel.Size = New-Object Drawing.Size($pageWidth, 32)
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

    # Apps' icons, shared by the Network and Processor lists.
    $script:appIcons = New-Object Windows.Forms.ImageList
    $script:appIcons.ColorDepth = 'Depth32Bit'
    $script:appIcons.ImageSize = New-Object Drawing.Size(16, 16)

    $list = New-Object Windows.Forms.ListView
    $list.View = 'Details'; $list.FullRowSelect = $true; $list.MultiSelect = $true
    $list.HideSelection = $false; $list.Dock = 'Fill'
    $list.SmallImageList = $script:appIcons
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

    # ================================================================ the Processor tab
    # Same layout as the Network tab: status line, "Your processor", search box, list, and the
    # controls for rules at the bottom.
    $cpuStatus = New-Object Windows.Forms.Label
    $cpuStatus.Dock = 'Top'; $cpuStatus.Height = 36; $cpuStatus.TextAlign = 'MiddleLeft'
    $cpuStatus.Padding = New-Object Windows.Forms.Padding(10, 0, 10, 0)
    $cpuStatus.Font = New-Object Drawing.Font('Segoe UI Semibold', 10)
    $script:cpuStatus = $cpuStatus

    $procPanel = New-Object Windows.Forms.Panel
    $procPanel.Size = New-Object Drawing.Size($pageWidth, 140)
    $procPanel.Padding = New-Object Windows.Forms.Padding(8, 0, 8, 6)
    $procPanel.Dock = 'Top'
    $script:cpuName = try { ([string](Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' -ErrorAction Stop).ProcessorNameString).Trim() } catch { '' }
    $group = New-Object Windows.Forms.GroupBox   # Add-ToGroup now adds to this one
    $group.Text = if ($script:cpuName) { "Your processor: $($script:cpuName)" } else { 'Your processor' }
    $group.Size = New-Object Drawing.Size(($pageWidth - 16), 134)
    $group.Dock = 'Fill'
    $procPanel.Controls.Add($group)
    $procPanel.PerformLayout()
    $right = $group.Width - 300

    [void](Add-ToGroup (New-Label 'Usage') 12 24 72 22)
    $bar = New-Object Windows.Forms.ProgressBar; $bar.Maximum = 1000; $bar.Style = 'Continuous'
    $bar.Add_HandleCreated($reapplyColour)
    $script:barCpu = Add-ToGroup $bar 86 27 250 16
    $script:lblCpu = Add-ToGroup (New-Label '') 346 24 ($right - 356) 22 'Top, Left, Right'
    $chk = New-Object Windows.Forms.CheckBox; $chk.Text = 'Auto-balance: calm busy background apps'
    $chk.Checked = [bool]$script:cfg.AutoBalance
    $script:chkBalance = Add-ToGroup $chk 12 50 ($right - 22) 24 'Top, Left, Right'
    $lbl = New-Label ("Over {0}% busy, a background app using {1}% or more of the processor drops to Below normal until it calms down. Never your game or the window you're using." -f [ThrottleTray.Processor]::BusyTotal, [ThrottleTray.Processor]::BusyApp) 'TopLeft'
    $lbl.ForeColor = [Drawing.Color]::DimGray; $lbl.AutoEllipsis = $false
    [void](Add-ToGroup $lbl 30 74 ($right - 40) 32 'Top, Left, Right')
    $script:lblCalmed = Add-ToGroup (New-Label '') 30 104 ($right - 40) 22 'Top, Left, Right'

    $lbl = New-Label 'While your game runs'; $lbl.Font = New-Object Drawing.Font('Segoe UI Semibold', 9)
    [void](Add-ToGroup $lbl $right 20 290 22 'Top, Right')
    $chk = New-Object Windows.Forms.CheckBox; $chk.Text = 'Switch the power plan to:'
    $script:chkPlan = Add-ToGroup $chk $right 46 290 24 'Top, Right'
    $cmbPlan = New-Object Windows.Forms.ComboBox; $cmbPlan.DropDownStyle = 'DropDownList'
    $script:cmbPlan = Add-ToGroup $cmbPlan ($right + 18) 72 272 24 'Top, Right'
    $lbl = New-Label ''; $lbl.ForeColor = [Drawing.Color]::DimGray
    $script:lblPlanNow = Add-ToGroup $lbl $right 100 290 22 'Top, Right'
    $script:settingPlan = $true
    $script:planList = @(Get-PowerPlans)
    foreach ($plan in $script:planList) { [void]$cmbPlan.Items.Add($plan.Name) }
    $pick = $script:cfg.GamePlan
    if (-not $pick) { $pick = ($script:planList | Where-Object { $_.Name -match 'Ultimate' } | Select-Object -First 1).Guid }
    if (-not $pick) { $pick = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }   # Windows' High performance plan
    for ($i = 0; $i -lt $script:planList.Count; $i++) { if ($script:planList[$i].Guid -eq $pick) { $cmbPlan.SelectedIndex = $i } }
    if ($cmbPlan.SelectedIndex -lt 0 -and $cmbPlan.Items.Count) { $cmbPlan.SelectedIndex = 0 }
    $script:chkPlan.Checked = [bool]$script:cfg.GamePlan
    $cmbPlan.Enabled = $script:chkPlan.Checked
    $script:settingPlan = $false
    $tips.SetToolTip($script:chkBalance, 'Like Process Lasso''s ProBalance: keeps the PC responsive when something in the background hogs the processor. Apps go back to Normal on their own.')
    $tips.SetToolTip($script:chkPlan, 'Switches to this power plan when your priority game starts, and back to the plan you had when it closes.')

    $cpuSearchPanel = New-Object Windows.Forms.Panel
    $cpuSearchPanel.Size = New-Object Drawing.Size($pageWidth, 32)
    $cpuSearchPanel.Dock = 'Top'
    $cpuSearch = New-Object Windows.Forms.TextBox
    $cpuSearch.Location = New-Object Drawing.Point(9, 3)
    $cpuSearch.Size = New-Object Drawing.Size(300, 24)
    [ThrottleTray.Ui]::SetCue($cpuSearch, 'Search apps (Ctrl+F)')
    $tips.SetToolTip($cpuSearch, 'Type part of an app''s name to show only the apps that match. Esc clears it.')
    $cpuSearchPanel.Controls.Add($cpuSearch)
    $script:cpuSearch = $cpuSearch
    $lblCpuMatches = New-Object Windows.Forms.Label
    $lblCpuMatches.Location = New-Object Drawing.Point(320, 3)
    $lblCpuMatches.Size = New-Object Drawing.Size(420, 23)
    $lblCpuMatches.TextAlign = 'MiddleLeft'
    $lblCpuMatches.ForeColor = [Drawing.Color]::DimGray
    $cpuSearchPanel.Controls.Add($lblCpuMatches)
    $script:lblCpuMatches = $lblCpuMatches

    $cpuList = New-Object Windows.Forms.ListView
    $cpuList.View = 'Details'; $cpuList.FullRowSelect = $true; $cpuList.MultiSelect = $true
    $cpuList.HideSelection = $false; $cpuList.Dock = 'Fill'
    $widths = 200, 54, 68, 64, 128, 70, 176, 130
    for ($i = 0; $i -lt $script:CpuColumns.Count; $i++) {
        $col = $cpuList.Columns.Add($script:CpuColumns[$i], $widths[$i])
        if ($i -in 1, 2, 3) { $col.TextAlign = 'Right' }
    }
    # Groups like Task Manager's (apps with a window, background apps, parts of Windows), each
    # sorted by the chosen column, and each app's icon.
    $cpuList.ShowGroups = $true
    $script:cpuGroups = @(for ($k = 0; $k -lt 3; $k++) {
        $g = New-Object Windows.Forms.ListViewGroup($script:CpuGroupKeys[$k], $script:CpuGroupNames[$k])
        [void]$cpuList.Groups.Add($g)
        $g
    })
    $cpuList.SmallImageList = $script:appIcons
    # Windows Forms adds the groups to a new list only after HandleCreated: the next refresh sets them up.
    $cpuList.Add_HandleCreated({ $script:cpuGroupsSet = $false })
    [ThrottleTray.Ui]::DoubleBuffer($cpuList)
    $script:cpuSorter = New-Object ThrottleTray.ListSorter
    $script:cpuSorter.Column = 1; $script:cpuSorter.Descending = $true   # busiest first
    $cpuList.ListViewItemSorter = $script:cpuSorter
    $script:cpuList = $cpuList
    Update-CpuSortArrows

    $cpuPanel = New-Object Windows.Forms.Panel
    $cpuPanel.Dock = 'Bottom'; $cpuPanel.Height = 168
    function Add-CpuControl($Ctl, $X, $Y, $W, $H) {
        $Ctl.Location = New-Object Drawing.Point($X, $Y)
        $Ctl.Size = New-Object Drawing.Size($W, $H)
        $cpuPanel.Controls.Add($Ctl)
        $Ctl
    }
    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Priority:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-CpuControl $lbl 10 10 70 26)
    $cmbPri = New-Object Windows.Forms.ComboBox; $cmbPri.DropDownStyle = 'DropDownList'
    foreach ($v in $script:PriorityLabels.Values) { [void]$cmbPri.Items.Add($v) }
    $cmbPri.SelectedIndex = 0
    $script:cmbPri = Add-CpuControl $cmbPri 80 11 140 24
    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'CPU cores:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-CpuControl $lbl 232 10 72 26)
    $cmbCores = New-Object Windows.Forms.ComboBox; $cmbCores.DropDownStyle = 'DropDownList'; $cmbCores.DropDownWidth = 380
    $script:cmbCores = Add-CpuControl $cmbCores 304 11 300 24
    Initialize-CoreChoices
    $chkEco = New-Object Windows.Forms.CheckBox; $chkEco.Text = 'Efficiency mode'
    $script:chkEco = Add-CpuControl $chkEco 618 10 150 26
    $tips.SetToolTip($chkEco, 'Like Task Manager''s efficiency mode: Windows runs the app slowly and power-efficiently, leaving the processor to everything else.')
    $tips.SetToolTip($cmbCores, 'Which cores the app may run on. Pinning a game to the cores with the most cache often helps on chips that have two kinds.')

    $lbl = New-Object Windows.Forms.Label; $lbl.Text = 'Apply:'; $lbl.TextAlign = 'MiddleLeft'
    [void](Add-CpuControl $lbl 10 46 70 26)
    $cmbCpuMode = New-Object Windows.Forms.ComboBox; $cmbCpuMode.DropDownStyle = 'DropDownList'
    [void]$cmbCpuMode.Items.Add('Always'); [void]$cmbCpuMode.Items.Add('Only while gaming'); $cmbCpuMode.SelectedIndex = 0
    $script:cmbCpuMode = Add-CpuControl $cmbCpuMode 80 48 140 24
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'Set rule'
    $script:btnCpuSet = Add-CpuControl $btn 232 45 100 28
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'Remove rule'
    $script:btnCpuRemove = Add-CpuControl $btn 338 45 116 28
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'All rules...'
    $script:btnCpuRules = Add-CpuControl $btn 460 45 104 28
    $tips.SetToolTip($btn, 'Every processor rule, including ones for apps that aren''t running, to look over or remove.')
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'End task'
    $script:btnCpuEnd = Add-CpuControl $btn 778 45 110 28
    $tips.SetToolTip($btn, 'Closes the selected apps right away, like Task Manager. You can also right-click an app or press Delete.')

    $note = New-Object Windows.Forms.Label
    $note.ForeColor = [Drawing.Color]::DimGray
    $note.Text = "Select an app (Ctrl+click or Shift+click for several), choose a priority, CPU cores or efficiency mode, and click Set rule. " +
                 "Rules apply every time the app starts, and are undone when you remove them. 'Only while gaming' rules apply while your game runs. " +
                 "Keep ThrottleTray Lite running for rules and auto-balance: minimizing sends it to the tray. Anti-cheat may block changes to some games. Click a column to sort, or a group to fold it."
    [void](Add-CpuControl $note 10 84 610 78)
    $btn = New-Object Windows.Forms.Button; $btn.Text = 'Import from Process Lasso'
    $script:btnImport = Add-CpuControl $btn 632 86 180 28
    $btn.Visible = Test-Path -LiteralPath $script:LassoConfig
    $tips.SetToolTip($btn, 'Copies Process Lasso''s priority and CPU core rules here. Process Lasso itself isn''t changed.')

    $menuCpu = New-Object Windows.Forms.ContextMenuStrip
    $script:miCpuEnd = $menuCpu.Items.Add('End task', $null, { Stop-SelectedApps })
    $menuCpu.Add_Opening({ param($s, $e) $e.Cancel = ($script:cpuList.SelectedItems.Count -eq 0); $script:miCpuEnd.Text = $script:btnCpuEnd.Text })
    $cpuList.ContextMenuStrip = $menuCpu

    # Docking order: the panel at the bottom, then the status line, the connection section and the
    # search box at the top, and the list fills the rest.
    $tabNet.Controls.Add($list)
    $tabNet.Controls.Add($searchPanel)
    $tabNet.Controls.Add($poolPanel)
    $tabNet.Controls.Add($status)
    $tabNet.Controls.Add($panel)
    $list.BringToFront()
    $tabCpu.Controls.Add($cpuList)
    $tabCpu.Controls.Add($cpuSearchPanel)
    $tabCpu.Controls.Add($procPanel)
    $tabCpu.Controls.Add($cpuStatus)
    $tabCpu.Controls.Add($cpuPanel)
    $cpuList.BringToFront()

    if (-not $script:canEdit) {
        foreach ($c in @($num, $cmb, $btnSet, $btnRemove, $btnClear, $cmbGame, $chkTag, $script:numPoolDown, $script:numPoolUp, $script:btnTest,
                         $cmbPri, $cmbCores, $chkEco, $cmbCpuMode, $script:btnCpuSet, $script:btnCpuRemove, $script:btnImport,
                         $script:chkBalance, $script:chkPlan, $cmbPlan)) { $c.Enabled = $false }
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
    # Ctrl+F jumps to the search box of the tab that's open, from anywhere in the window.
    $form.Add_KeyDown({
        param($s, $e)
        if ($e.Control -and $e.KeyCode -eq 'F') {
            $e.SuppressKeyPress = $true
            $box = if ($script:tabs.SelectedTab -eq $script:tabCpu) { $script:cpuSearch } else { $script:search }
            $box.Focus() | Out-Null; $box.SelectAll()
        }
    })

    # Ctrl+A selects every app shown, like in File Explorer. Delete ends the selected apps, like
    # in Task Manager (it asks first). Both lists work the same way.
    $listKeys = {
        param($s, $e)
        if ($e.Control -and $e.KeyCode -eq 'A') {
            $e.SuppressKeyPress = $true
            $s.BeginUpdate()
            try {
                # Everything showing: not the apps in a folded group of the Processor list.
                $hidden = @{}
                if ($s -eq $script:cpuList) { foreach ($g in $script:cpuGroups) { if ([ThrottleTray.Ui]::IsGroupCollapsed($s, $g)) { $hidden[$g.Name] = $true } } }
                foreach ($i in $s.Items) { $i.Selected = -not ($i.Group -and $hidden[$i.Group.Name]) }
            } finally { $s.EndUpdate() }
        } elseif ($e.KeyCode -eq 'Delete' -and $s.SelectedItems.Count -gt 0) {
            $e.SuppressKeyPress = $true
            Stop-SelectedApps
        }
    }
    $list.Add_KeyDown($listKeys)
    $cpuList.Add_KeyDown($listKeys)

    # ---- Processor tab events
    $cpuList.Add_ColumnClick({
        param($s, $e)
        if ($script:cpuSorter.Column -eq $e.Column) { $script:cpuSorter.Descending = -not $script:cpuSorter.Descending }
        else { $script:cpuSorter.Column = $e.Column; $script:cpuSorter.Descending = ($e.Column -in 1, 2, 3) }   # numbers: biggest first
        Update-CpuSortArrows
        $script:cpuList.Sort()
    })
    $cpuList.Add_DoubleClick({ $script:cmbPri.Focus() | Out-Null })
    # Show the rule of the app you clicked last, and how many apps the buttons will change.
    $cpuList.Add_SelectedIndexChanged({
        Update-CpuButtons
        if ($script:cpuList.SelectedItems.Count -eq 0) { return }
        $item = $script:cpuList.FocusedItem
        if (-not ($item -and $item.Selected)) { $item = $script:cpuList.SelectedItems[0] }
        $rule = Find-CpuRule $item.Text
        if ($rule) {
            $script:cmbPri.SelectedIndex = [array]::IndexOf(@($script:PriorityLabels.Keys), [string]$rule.Priority)
            Set-CoreChoice $(if ($rule.Cores) { [ThrottleTray.Processor]::ParseCores($rule.Cores) } else { [uint64]0 })
            $script:chkEco.Checked = [bool]$rule.Efficiency
            $script:cmbCpuMode.SelectedIndex = $(if ($rule.Mode -eq 'Always') { 0 } else { 1 })
        }
    })
    $script:cpuSearch.Add_TextChanged({ Update-CpuFilter })
    $script:cpuSearch.Add_KeyDown({
        param($s, $e)
        if ($e.KeyCode -eq 'Escape') { $e.SuppressKeyPress = $true; $s.Clear() }
        elseif (($e.KeyCode -eq 'Down' -or $e.KeyCode -eq 'Return') -and $script:cpuList.Items.Count -gt 0) {
            $e.SuppressKeyPress = $true
            $script:cpuList.Focus() | Out-Null
            if ($script:cpuList.SelectedItems.Count -eq 0) {
                $first = $script:cpuList.Items[0]
                $first.Selected = $true; $first.Focused = $true
            }
        }
    })
    $script:cmbCores.Add_SelectedIndexChanged({ Invoke-CoreChoice })
    $script:btnCpuSet.Add_Click({ Set-CpuRules })
    $script:btnCpuRemove.Add_Click({ Remove-CpuRules @(Get-SelectedCpuApps) })
    $script:btnCpuRules.Add_Click({ Show-CpuRules })
    $script:btnCpuEnd.Add_Click({ Stop-SelectedApps })
    $script:btnImport.Add_Click({ Import-LassoRules })
    $script:chkBalance.Add_CheckedChanged({
        $script:cfg.AutoBalance = $script:chkBalance.Checked
        Save-Config $script:cfg
        Push-CpuRules; Update-CpuStatus
    })
    $savePlan = {
        if ($script:settingPlan) { return }
        $script:cmbPlan.Enabled = $script:chkPlan.Checked
        $i = $script:cmbPlan.SelectedIndex
        $script:cfg.GamePlan = if ($script:chkPlan.Checked -and $i -ge 0) { $script:planList[$i].Guid } else { '' }
        Save-Config $script:cfg
        Update-GamePlan $script:gameOn
        Update-CpuStatus
    }
    $script:chkPlan.Add_CheckedChanged($savePlan)
    $script:cmbPlan.Add_SelectedIndexChanged($savePlan)
    $tabs.Add_SelectedIndexChanged({ if ($script:tabs.SelectedTab -eq $script:tabCpu) { Update-CpuList; Update-CpuStatus } })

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
            Push-CpuRules; Update-GamePlan $now
            if ($script:form.Visible -and $script:tabs.SelectedTab -eq $script:tabCpu) { Update-CpuList; Update-CpuStatus }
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

    # Every second: processor use, rules for apps that just started, and auto-balance; also while
    # the window is in the tray. The Processor list itself updates every 2 s while it's on screen.
    # Every 10 s: whether Process Lasso is running (auto-balance pauses while it is).
    $script:cpuTick = 0
    $cpuTimer = New-Object Windows.Forms.Timer
    $cpuTimer.Interval = 1000
    $cpuTimer.Add_Tick({
        try { [ThrottleTray.Processor]::Tick() } catch { }
        $script:cpuTick++
        if ($script:cpuTick % 10 -eq 0) {
            $lasso = Test-LassoRunning
            if ($lasso -ne $script:lassoOn) { $script:lassoOn = $lasso; Push-CpuRules }
        }
        if ($script:cpuTick % 2 -eq 0 -and $script:form.Visible -and $script:tabs.SelectedTab -eq $script:tabCpu) { Update-CpuList; Update-CpuStatus }
    })
    $script:cpuTimer = $cpuTimer

    # Every second: update checks and installing a waiting update (see "updates").
    Initialize-UpdateSchedule
    $updateTimer = New-Object Windows.Forms.Timer
    $updateTimer.Interval = 1000
    $updateTimer.Add_Tick({ Invoke-UpdateTick })
    $script:updateTimer = $updateTimer

    # Closing the window turns off the gaming-only limits and rules, puts calmed apps back and
    # the power plan back; 'Always' limits stay, and 'Always' rules stay on the apps they changed.
    $form.Add_FormClosing({
        $script:timer.Stop()
        $script:speedTimer.Stop()
        $script:cpuTimer.Stop()
        $script:updateTimer.Stop()
        [ThrottleTray.NetMonitor]::Stop()
        if ($script:canEdit) {
            try { Push-CpuRules $false; [ThrottleTray.Processor]::RestoreCalmed() } catch { }
            try { Update-GamePlan $false } catch { }
            # Removing limits one at a time takes seconds. When the installer closes the app, it
            # skips this: an uninstall removes every limit itself, and an update's new version
            # syncs them when it starts. (The installer waits 30 seconds at most.)
            if (-not $script:closingForSetup) {
                try { Sync-Policies $script:cfg $false -DryRun:$script:dryRun | Out-Null } catch { }
            }
        }
    })

    # The Processor tab's engine: it changes apps only with admin rights, and never in a test.
    [ThrottleTray.Processor]::Act = $script:canEdit -and -not $script:dryRun -and -not $script:Snapshot
    $script:lassoOn = Test-LassoRunning
    try { [ThrottleTray.Processor]::Tick() } catch { }
    Push-CpuRules
    Update-GamePlan $script:gameOn   # also puts the plan back if the app was closed mid-game last time

    Invoke-Sync
    Update-List
    Update-Status
    Update-CpuStatus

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
    [void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    $script:miAutoUpdate = New-Object Windows.Forms.ToolStripMenuItem('Update automatically')
    $script:miAutoUpdate.CheckOnClick = $true
    $script:miAutoUpdate.Checked = [bool]$script:cfg.AutoUpdate
    $script:miAutoUpdate.Enabled = [bool]$script:canUpdate
    $script:miAutoUpdate.Add_CheckedChanged({ Set-AutoUpdate $script:miAutoUpdate.Checked })
    [void]$menu.Items.Add($script:miAutoUpdate)
    $script:miUpdate = $menu.Items.Add('Check for updates', $null, { Invoke-UpdateMenu })
    [void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
    [void]$menu.Items.Add('Exit', $null, { Close-App })
    $tray.ContextMenuStrip = $menu
    $tray.Add_MouseClick({ param($s, $e) if ($e.Button -eq [Windows.Forms.MouseButtons]::Left) { Show-MainWindow } })
    $tray.Add_BalloonTipClicked({ Open-Page $script:trayNotePage })
    $script:tray = $tray
    Update-Status

    $form.Add_Resize({ if ($script:form.WindowState -eq [Windows.Forms.FormWindowState]::Minimized) { $script:form.Hide() } })

    # A second launch signals this copy to show its window; the installer signals it to close.
    $sig = New-Object Windows.Forms.Timer
    $sig.Interval = 400
    $sig.Add_Tick({ Invoke-Signals })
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
    $cpuTimer.Start()
    $sig.Start()
    $updateTimer.Start()
    $tray.Visible = $true
    Update-UpdateMenu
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
    $script:canUpdate = $isAdmin -and -not $Snapshot
    $script:AppVersion = Get-AppVersion
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    Initialize-Helpers
    Show-App
} catch {
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.MessageBox]::Show("ThrottleTray Lite hit an error:`n$($_.Exception.Message)", 'ThrottleTray Lite', 'OK', 'Error') | Out-Null
}
