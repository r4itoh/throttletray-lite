<#
  ThrottleTray Lite install/uninstall steps. ThrottleTrayLite-Setup.exe unpacks this next to the
  app files and runs it as administrator. Every line of output is shown to the user on failure.

  Install:   copies the app to C:\Program Files\ThrottleTray Lite, adds a Start menu entry,
             registers it in Settings > Apps, and (optionally) starts it in the tray at sign-in.
  Uninstall: removes all of that, every limit the app set, and its settings, and puts the power
             plan back if the app had switched it for a game.
  Update:    the app updating itself: installs like above, keeps the start-with-Windows choice,
             and starts the app again in the tray (also if something went wrong).
#>
param(
    [switch]$Uninstall,
    [string]$SetupExe,
    [switch]$StartWithWindows,
    [switch]$Launch,
    [switch]$Update,
    [string]$Version = '0.0.0'   # passed in by Setup.exe, from the VERSION file at build time
)

$ErrorActionPreference = 'Stop'
$src          = Split-Path -Parent $MyInvocation.MyCommand.Path
$appName      = 'ThrottleTray Lite'
$dest         = Join-Path $env:ProgramFiles $appName
$dataDir      = Join-Path $env:ProgramData $appName
$programs     = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'
$shortcut     = Join-Path $programs "$appName.lnk"
$exe          = Join-Path $dest 'ThrottleTrayLite.exe'
$uninstallExe = Join-Path $dest 'Uninstall.exe'
$regKey       = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\ThrottleTrayLite'
$files        = 'ThrottleTrayLite.exe', 'ThrottleTrayLite.ps1', 'ThrottleTrayLite.ico', 'NetMonitor.cs'

$ourPolicies  = 'ThrottleTray_*', 'ThrottleTrayGame_*', 'ThrottleTrayPriority_*'
$eventSession = 'ThrottleTrayLite-NetMonitor'   # the app's live-speed event session (NetMonitor.cs)

function Stop-AppCopies {
    $running = @(Get-Process | Where-Object { $_.Id -ne $PID -and $_.Path -and $_.Path.StartsWith("$dest\", [StringComparison]::OrdinalIgnoreCase) })
    if ($running.Count -eq 0) { return }
    # Ask it to close first (1.4.0 and later listen for this), so it puts calmed apps and the power
    # plan back and takes its tray icon away. Whatever is still running after 30 seconds is ended.
    # (It usually takes a second or two; with a game running, up to about 10.)
    try {
        $exitSignal = [Threading.EventWaitHandle]::OpenExisting('Local\ThrottleTrayLite.Exit')
        [void]$exitSignal.Set(); $exitSignal.Dispose()
        for ($i = 0; $i -lt 120 -and @($running | Where-Object { -not $_.HasExited }).Count; $i++) { Start-Sleep -Milliseconds 250 }
    } catch { }
    $running | Where-Object { -not $_.HasExited } | Stop-Process -Force -ErrorAction SilentlyContinue
    # A force-closed app can't stop its live-speed event session, so stop it here.
    try {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\logman.exe') -ArgumentList 'stop', $eventSession, '-ets' `
            -WindowStyle Hidden -Wait -ErrorAction Stop
    } catch { }
    Start-Sleep -Milliseconds 500
}

function Remove-Policies([string[]]$Patterns) {
    foreach ($store in 'GPO:localhost', 'ActiveStore') {
        foreach ($p in @(Get-NetQosPolicy -PolicyStore $store -ErrorAction SilentlyContinue)) {
            foreach ($pattern in $Patterns) {
                if ($p.Name -like $pattern) {
                    Remove-NetQosPolicy -Name $p.Name -PolicyStore $store -Confirm:$false -ErrorAction SilentlyContinue
                    break
                }
            }
        }
    }
}

function Remove-Folder([string]$Path) {
    for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $Path); $i++) {
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 500 }
    }
    if (Test-Path -LiteralPath $Path) { throw "Couldn't delete $Path. Close anything using it and try again." }
}

try {
    if ($Update) { $StartWithWindows = [bool](Get-ScheduledTask -TaskName $appName -ErrorAction SilentlyContinue) }
    Stop-AppCopies

    if ($Uninstall) {
        if (Get-ScheduledTask -TaskName $appName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $appName -Confirm:$false }
        if (Test-Path -LiteralPath $shortcut) { Remove-Item -LiteralPath $shortcut -Force }
        Remove-Policies $ourPolicies
        # If it switched the power plan for a game and couldn't switch it back, do it now.
        try {
            $cfg = Get-Content -LiteralPath (Join-Path $dataDir 'settings.json') -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($cfg.PlanBefore -match '^[0-9a-fA-F-]{36}$') { & powercfg.exe /setactive $cfg.PlanBefore | Out-Null }
        } catch { }
        if (Test-Path -LiteralPath $regKey) { Remove-Item -LiteralPath $regKey -Recurse -Force }
        Remove-Folder $dest
        Remove-Folder $dataDir
        "Removed $appName and every limit it set."
        return
    }

    foreach ($f in $files) {
        if (-not (Test-Path -LiteralPath (Join-Path $src $f))) { throw "Setup is missing $f." }
    }

    # Settings folder: only administrators (and Windows) can change it; everyone can read it.
    New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
    & icacls.exe $dataDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null

    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    foreach ($f in $files) { Copy-Item -LiteralPath (Join-Path $src $f) -Destination $dest -Force }
    if ($SetupExe -and (Test-Path -LiteralPath $SetupExe) -and ($SetupExe -ne $uninstallExe)) {
        Copy-Item -LiteralPath $SetupExe -Destination $uninstallExe -Force
    }

    $wsh = New-Object -ComObject WScript.Shell
    $lnk = $wsh.CreateShortcut($shortcut)
    $lnk.TargetPath = $exe
    $lnk.WorkingDirectory = $dest
    $lnk.IconLocation = "$exe,0"
    $lnk.Description = 'Per-app upload limits and processor rules'
    $lnk.Save()

    if ($StartWithWindows) {
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action    = New-ScheduledTaskAction -Execute $exe -Argument '/startup' -WorkingDirectory $dest
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $taskSet   = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $appName -Action $action -Trigger $trigger -Principal $principal -Settings $taskSet `
            -Description "Starts $appName in the tray when you sign in." -Force | Out-Null
    } elseif (Get-ScheduledTask -TaskName $appName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $appName -Confirm:$false
    }

    $sizeKb = [int]((Get-ChildItem -LiteralPath $dest -File | Measure-Object -Property Length -Sum).Sum / 1KB)
    New-Item -Path $regKey -Force | Out-Null
    $values = [ordered]@{
        DisplayName          = $appName
        DisplayVersion       = $version
        DisplayIcon          = "$exe,0"
        Publisher            = $appName
        InstallLocation      = $dest
        UninstallString      = "`"$uninstallExe`" /uninstall"
        QuietUninstallString = "`"$uninstallExe`" /uninstall /silent"
    }
    foreach ($k in $values.Keys) { New-ItemProperty -Path $regKey -Name $k -Value $values[$k] -PropertyType String -Force | Out-Null }
    foreach ($k in 'NoModify', 'NoRepair') { New-ItemProperty -Path $regKey -Name $k -Value 1 -PropertyType DWord -Force | Out-Null }
    New-ItemProperty -Path $regKey -Name EstimatedSize -Value $sizeKb -PropertyType DWord -Force | Out-Null

    if ($Launch) { Start-Process -FilePath $exe -WorkingDirectory $dest }
    "Installed $appName $version."
} catch {
    "ERROR: $($_.Exception.Message)"
} finally {
    # An update: start the app again in the tray. If the install went wrong, that's the old
    # version, which then says the update didn't work.
    if ($Update -and -not $Uninstall -and (Test-Path -LiteralPath $exe)) {
        try { Start-Process -FilePath $exe -ArgumentList '/startup' -WorkingDirectory $dest } catch { }
    }
}
