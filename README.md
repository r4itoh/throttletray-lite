# ThrottleTray Lite

Keep your game's connection smooth by capping how fast the other apps on your PC can upload.

ThrottleTray Lite sits in the system tray. Pick an app (Discord, a browser, a game launcher, cloud
sync), give it an upload limit, and choose whether the limit is always on or only on while you're
gaming. It shows every app's live download and upload speed, and how much of your connection is in
use. It uses Windows' built-in traffic rules (QoS policies), so there's no driver to install.

The **Processor** tab is a free, open-source take on what Process Lasso does: set an app's
priority, the CPU cores it runs on (for example, the cache cores of a Ryzen X3D chip) and efficiency
mode, every time it starts. Auto-balance keeps the PC responsive when a background app hogs the
processor. It can also switch power plans while you play.

![ThrottleTray Lite while VALORANT is running: live download and upload speeds for each app, upload limits on Discord, Steam, Epic Games Launcher and OneDrive, and two apps selected to limit together](docs/screenshot.png)

*VALORANT is running, so its "only while gaming" limits are on. The list is sorted by upload, and
Chrome and Spotify are selected to get the same limit.*

## Download

**[Download ThrottleTrayLite-Setup.exe](https://github.com/r4itoh/throttletray-lite/releases/latest/download/ThrottleTrayLite-Setup.exe)**
(Windows 10 or 11, about 290 KB). All versions are on the [Releases](https://github.com/r4itoh/throttletray-lite/releases) page.

1. Run the file and click **Yes** when Windows asks for administrator rights.
2. Click **Install**.

The installer isn't code-signed, so Windows may show **"Windows protected your PC"**. Click
**More info**, then **Run anyway**. Only download it from this repo's Releases page.

### Updates

From 1.6.0 on, ThrottleTray Lite keeps itself up to date. Every 6 hours it checks this repo's
latest release. When there's a newer version, it downloads the installer and checks it against the
SHA-256 that GitHub lists for it. Then it waits until your game isn't running and the window is
closed to the tray, and installs it. That takes about 10 seconds, and the app comes back in the
tray on its own. Your limits stay on throughout. A notification says when it's done; click it to
see what's new.

Right-click the tray icon for **Update automatically** (on by default) and **Check for updates**.
With **Update automatically** off, the app doesn't contact GitHub at all until you click **Check
for updates**. Version 1.5.1 and older can't update themselves: install 1.6.0 once with the
installer above.

## Using it

### Your connection

The section at the top shows how much of your connection all apps are using right now. The
**Download** and **Upload** bars turn yellow past 70% and red past 90%.

- **Your pool** is the speed your connection normally gets: your budget. Click **Test my speed**
  to measure it, or type the numbers from any speed test. The test uses Cloudflare's speed test
  (speed.cloudflare.com) and takes about 20 seconds, so don't run it mid-match.
- **Upload budget** shows the most the apps you've limited can upload in total, compared with your
  upload pool. Whatever is left over is free for your game.

Speeds are averages over the last 10 seconds. They need administrator rights, like the limits do.

### The app list

The list shows every app that has a network connection open right now, with its icon and its
**Download** and **Upload** speed. Click a column header to sort by it; for example, click **Upload** to find what's
using your upload.

Apps you've limited are listed while they run, even when they're quiet. When an app closes, however
it was closed (Task Manager included), it leaves the list within about 2 seconds. Its limit is kept
and it's back in the list the next time it starts.

To find an app quickly, type part of its name in the search box above the list (or press Ctrl+F).
Only the apps that match are shown. Esc clears the search.

To limit apps:

1. Select an app. To select several, use Ctrl+click or Shift+click like in File Explorer, or
   Ctrl+A for all of them. You can double-click an app to jump straight to the limit box.
2. Set **Upload limit (Mbps)**.
3. Choose **Apply**:
   - **Always**: the limit stays on, even after you restart.
   - **Only while gaming**: the limit turns on when your priority game starts and off when it
     closes. ThrottleTray Lite has to be running for this, so minimize it to the tray instead of
     closing it.
4. Click **Set limit**. With several apps selected, each of them gets the same limit.

**Priority game** is the game you want to protect. It's VALORANT by default. To change it, pick
your game from the dropdown, which lists the apps in the list, or type its `.exe` name if it isn't
running yet. With **Tag its packets as high priority (DSCP 46)** checked, the
game's traffic is marked as high priority. That only helps if your router uses those marks; many
home routers ignore them.

**Remove limit** clears the limit of the selected apps, and **Remove all limits** clears every
limit.

**End task** closes the selected apps right away, like Task Manager. You can also right-click an
app or press Delete. It asks first, and it won't end apps Windows needs, such as `svchost.exe` or
`lsass.exe`.

### The Processor tab

The list shows every running app, with its icon, its processor use (**CPU**, as a share of the
whole processor), **Memory**, number of **Processes**, **Priority** and the **CPU cores** it may run
on. Apps are grouped like in Task Manager:

- **Apps**: programs with a window open.
- **Background apps**: other programs, such as launchers, tray apps and driver services.
- **Windows processes**: parts of Windows (Microsoft programs from the Windows folder, and Microsoft
  Defender). This group starts folded away.

Click a group's header to fold it away or open it again; ThrottleTray Lite remembers which groups
are folded. Searching opens every group, so no match is hidden. Each group is sorted busiest first;
click a column to sort by it instead. Search, multi-select, Ctrl+A (everything that isn't folded
away), End task and Delete work as on the Network tab.

To give apps a rule:

1. Select one or more apps.
2. Choose any of:
   - **Priority**: Low, Below normal, Normal, Above normal or High.
   - **CPU cores**: all cores, one of the groups of cores that share a cache, or **Choose cores...**
     to tick them one by one. On chips with two kinds of cores, like the Ryzen 7950X3D and 7900X3D,
     the groups are labelled: the cores with the big 3D V-Cache are usually best for games, and the
     others have the higher clock speed.
   - **Efficiency mode**, as in Task Manager: Windows runs the app slowly and power-efficiently.
3. Choose **Apply**: **Always**, or **Only while gaming** (while your priority game runs).
4. Click **Set rule**.

Rules apply every time the app starts (within a second), and again if the app changes its own
priority back. Remove a rule and running apps go back to how they were. **All rules...** lists every
rule, including ones for apps that aren't running, to look over or remove.

**Auto-balance** is on by default. When the processor is over 70% busy, a background app using 8% or
more of it for 2 seconds drops to Below normal, until it calms down. Your priority game, the window
you're using, apps with a rule and the parts of Windows that keep the desktop responsive are never
touched.

**While your game runs, switch the power plan to** switches to the plan you pick (Ultimate or High
performance, say) when your priority game starts, and back to the plan you had when it closes.

**Import from Process Lasso** shows up when Process Lasso is installed. It copies Process Lasso's
priority and CPU core rules, including rules for whole folders such as `*\steamapps\common\*`
(every Steam game). Process Lasso itself isn't changed. While Process Lasso is running,
auto-balance pauses and the tab says so, because the two would undo each other's changes: import
its rules, then quit it.

Anti-cheat software may block changes to some games. The list then shows the rule as blocked.

## What it can't do

- **Limit downloads.** It shows each app's download speed, but Windows' QoS rules can only slow down
  outgoing traffic. Limiting downloads needs a network driver, which ThrottleTray Lite avoids on
  purpose: anti-cheat software such as Riot Vanguard may flag those. Many download-heavy apps,
  like Steam, Epic Games Launcher and Battle.net, have their own download limit setting.
- **Separate copies of one app.** Limits match a program's file name (for example `Discord.exe`), so
  they apply to every copy of it.
- **Changes without admin rights.** Without administrator rights it opens view-only.
- **Everything Process Lasso does.** The Processor tab covers priorities, CPU cores, efficiency
  mode, auto-balance and a power plan while gaming. It doesn't do I/O or memory priority, CPU sets,
  Realtime priority, blocking or restarting apps, or limits on how many copies of an app run. It
  handles up to 64 cores.
- **Rules while it's closed.** Processor rules and auto-balance work while ThrottleTray Lite runs
  (in the tray is fine). When you exit it, calmed apps and "only while gaming" rules go back to
  normal, and "always" rules stay on the apps that are already running.

## Uninstall

**Settings > Apps > Installed apps > ThrottleTray Lite > Uninstall.** This removes the app, its
settings and every limit it set.

## How it works

- Every limit is a Windows QoS policy that matches the app's file name and caps its sending rate.
  - **Always** limits are named `ThrottleTray_*` and kept in the local Group Policy store, so they
    survive restarts.
  - **Only while gaming** limits are named `ThrottleTrayGame_*` and kept in the active store. The
    app adds them when the game starts and removes them when it closes. A restart also clears them.
  - The priority tag is `ThrottleTrayPriority_*`, which sets DSCP 46 on the game's traffic.
- Live speeds come from Windows' own network events (the `Microsoft-Windows-Kernel-Network`
  provider, the same source Resource Monitor uses), read through an event session named
  `ThrottleTrayLite-NetMonitor`. This only watches traffic; it doesn't change it. Traffic inside
  your PC (to 127.0.0.1) isn't counted. The code is in [src/NetMonitor.cs](src/NetMonitor.cs).
- The Processor tab reads every process's processor time once a second with the same Windows call
  Task Manager uses, and makes changes with Windows' documented process functions
  (`SetPriorityClass`, `SetProcessAffinityMask` and `SetProcessInformation` for efficiency mode).
  Power plans are switched with Windows' own `powercfg`. Each app's program path, for its icon (on
  both tabs) and its group, is asked from Windows without opening the app, so games with anti-cheat
  aren't touched.
  The code is in the `Processor` class of [src/NetMonitor.cs](src/NetMonitor.cs).
- Settings, including your pool and processor rules, are saved in
  `%ProgramData%\ThrottleTray Lite\settings.json`.
- The app installs to `C:\Program Files\ThrottleTray Lite`. "Start with Windows" is a scheduled
  task that runs it in the tray at sign-in with admin rights, so you don't get a prompt every time.
- Update checks ask GitHub's API for this repo's latest release, sending nothing but the request
  itself (its user agent is `ThrottleTrayLite/<version>`). Only full releases count, and only an
  installer from this repo's Releases page is used. It's downloaded to
  `%ProgramData%\ThrottleTray Lite\Update`, where only administrators can change files, and must
  match the SHA-256 GitHub lists for it and say it's ThrottleTray Lite of that version. The file
  is checked again, and held open so nothing can change it, until it has started.
- The app itself is a PowerShell and Windows Forms script ([src/ThrottleTrayLite.ps1](src/ThrottleTrayLite.ps1))
  that runs inside a small C# exe, so it shows up as ThrottleTray Lite rather than PowerShell.

## Building

You only need Windows: the C# compiler that ships with .NET Framework 4 builds both exes.

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

This creates `dist\ThrottleTrayLite-Setup.exe`, with the app packed inside it.

Installer switches:

- `/silent` installs without a window.
  - Add `/nostartup` to skip starting with Windows.
  - Add `/launch` to open the app afterwards.
- `/update` is what the app uses to update itself. It installs without a window, keeps the
  start-with-Windows choice, starts the app again in the tray, and leaves a log in
  `%ProgramData%\ThrottleTray Lite\Update\setup.log`.
- `"C:\Program Files\ThrottleTray Lite\Uninstall.exe" /uninstall /silent` removes it without asking.

## Versions and releases

ThrottleTray Lite uses [Semantic Versioning](https://semver.org). The current version is in
[VERSION](VERSION), and the changes are in [CHANGELOG.md](CHANGELOG.md).

| Change                                  | Bump  | Example      |
| --------------------------------------- | ----- | ------------ |
| Bug fixes only                          | PATCH | 1.0.0 → 1.0.1 |
| New features                            | MINOR | 1.0.1 → 1.1.0 |
| Breaks existing setups                  | MAJOR | 1.1.0 → 2.0.0 |
| Test build (published as pre-release)   | -     | 1.1.0-beta.1 |

To publish a release:

1. Update `VERSION` and add the version's section to `CHANGELOG.md`.
2. Commit.
3. Run `.\release.ps1`. It builds the installer, tags the commit `vX.Y.Z`, and creates the GitHub
   release with the installer attached.

## License

[MIT](LICENSE). ThrottleTray Lite isn't affiliated with Riot Games, or with Bitsum, the maker of
Process Lasso.
