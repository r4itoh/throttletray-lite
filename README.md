# ThrottleTray Lite

Keep your game's connection smooth by capping how fast the other apps on your PC can upload.

ThrottleTray Lite sits in the system tray. Pick an app (Discord, a browser, a game launcher, cloud
sync), give it an upload limit, and choose whether the limit is always on or only on while you're
gaming. It uses Windows' built-in traffic rules (QoS policies), so there's no driver to install.

## Download

**[Download ThrottleTrayLite-Setup.exe](https://github.com/r4itoh/throttletray-lite/releases/latest/download/ThrottleTrayLite-Setup.exe)**
(Windows 10 or 11, about 85 KB). All versions are on the [Releases](https://github.com/r4itoh/throttletray-lite/releases) page.

1. Run the file and click **Yes** when Windows asks for administrator rights.
2. Click **Install**.

The installer isn't code-signed, so Windows may show **"Windows protected your PC"**. Click
**More info**, then **Run anyway**. Only download it from this repo's Releases page.

## Using it

The window lists every app that has a network connection open right now.

1. Select an app.
2. Set **Upload limit (Mbps)**.
3. Choose **Apply**:
   - **Always**: the limit stays on, even after you restart.
   - **Only while gaming**: the limit turns on when your priority game starts and off when it
     closes. ThrottleTray Lite has to be running for this, so minimize it to the tray instead of
     closing it.
4. Click **Set limit**.

**Priority game** is the game you want to protect. It's VALORANT by default; type the `.exe` name
of any other game to change it. With **Tag its packets as high priority (DSCP 46)** checked, the
game's traffic is marked as high priority. That only helps if your router uses those marks; many
home routers ignore them.

**Remove limit** clears one app's limit, and **Remove all limits** clears all of them.

## What it can't do

- **Downloads.** Windows' QoS rules can only slow down outgoing traffic. Limiting downloads needs a
  network driver, which ThrottleTray Lite avoids on purpose: anti-cheat software such as Riot
  Vanguard may flag those.
- **Separate copies of one app.** Limits match a program's file name (for example `Discord.exe`), so
  they apply to every copy of it.
- **Changes without admin rights.** Without administrator rights it opens view-only.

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
- Settings are saved in `%ProgramData%\ThrottleTray Lite\settings.json`.
- The app installs to `C:\Program Files\ThrottleTray Lite`. "Start with Windows" is a scheduled
  task that runs it in the tray at sign-in with admin rights, so you don't get a prompt every time.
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

[MIT](LICENSE). ThrottleTray Lite isn't affiliated with Riot Games.
