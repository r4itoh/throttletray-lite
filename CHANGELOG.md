# Changelog

All notable changes to ThrottleTray Lite are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.6.0] - 2026-12-13

### Added

- **Automatic updates.** Every 6 hours (first 2 minutes after it starts) the app checks this
  project's latest GitHub release. A newer version's installer is downloaded to
  `%ProgramData%\ThrottleTray Lite\Update`, where only administrators can change files, and must
  match the SHA-256 GitHub lists for it. It installs once your game isn't running and the window is
  in the tray, takes about 10 seconds, and the app comes back in the tray with your limits still on.
  A notification says when it's done, or why it couldn't.
- Tray menu: **Update automatically** (on by default; off means the app never contacts GitHub on
  its own) and **Check for updates**, which asks before installing.
- Installer switch `/update`, which the app uses: no window, keeps the start-with-Windows choice,
  starts the app again in the tray (also if the install went wrong), and leaves a log.

### Changed

- The installer waits up to 30 seconds, instead of 10, for the app to close when asked. With a
  game running the app can take 7 to 9 seconds to close, which came close to the old limit.

## [1.5.1] - 2026-12-13

### Changed

- The Network tab's list shows each app's icon too, like the Processor tab. Both tabs share the
  icons, read from each app's program file without opening the app. A program that starts while
  ThrottleTray Lite is open gets its icon within a couple of seconds.

## [1.5.0] - 2026-12-13

### Added

- **App icons** in the Processor tab's list.
- **Groups** in the Processor tab, like in Task Manager: **Apps** (programs with a window open),
  **Background apps** and **Windows processes**, each with a count. Click a group's header to fold
  it away; folds are remembered, and Windows processes start folded. Searching opens every group.
  Each group is sorted by the chosen column (busiest first to start with).

### Changed

- Ctrl+A in the Processor list selects only the apps that are showing, not the ones in folded groups.

## [1.4.2] - 2026-12-13

### Fixed

- **Exit** in the tray menu now quits the app even if you haven't opened its window since it
  started at sign-in. Before, it only threw the hidden window away: the app kept running in the
  tray, and its gaming limits and rules stayed on.
- Updating or uninstalling now closes the running app properly. The 1.4.1 fix wasn't enough: an
  app started at sign-in ignored the installer's request for the same reason as Exit, so the
  installer still ended it after 10 seconds. Now it quits within a second.

## [1.4.1] - 2026-12-13

### Fixed

- Updating or uninstalling closes the running app properly again. 1.4.0 asked the app to close,
  but the app first removed your gaming limits one at a time, which took longer than the 10 seconds
  the installer waits, so the installer ended it. Now it closes within about a second, after
  putting calmed apps and the power plan back. The installer takes care of the limits: an uninstall
  removes them, and after an update the new version applies them again when it starts.

## [1.4.0] - 2026-12-13

### Added

- **Processor tab**: a free, open-source take on what Process Lasso does, next to the Network tab.
  - A list of every running app with its processor use, memory, number of processes, priority and
    CPU cores, busiest first. Search, multi-select and End task work as on the Network tab.
  - **Rules** set an app's priority (Low to High), the CPU cores it runs on and efficiency mode,
    every time it starts. They apply **Always** or **Only while gaming**. Removing a rule puts
    running apps back the way they were. Rules can match a whole folder, such as
    `*\steamapps\common\*`.
  - **CPU cores** offers the groups of cores that share a cache, labelled on chips like the Ryzen
    7950X3D (the 3D V-Cache cores for games, the others for clock speed), or **Choose cores...**
  - **Auto-balance**: when the processor is over 70% busy, a background app using 8% or more drops
    to Below normal until it calms down. Never your game, the window you're using, or apps with a
    rule.
  - **Switch the power plan** to the one you pick while your game runs, and back afterwards.
  - **Import from Process Lasso** copies its priority and CPU core rules. While Process Lasso runs,
    auto-balance pauses and the tab says so, since the two would undo each other's changes.
  - **All rules...** lists every rule, including ones for apps that aren't running.

### Changed

- Updating or uninstalling now asks the running app to close first, so it can put calmed apps and
  the power plan back. Uninstalling also puts the power plan back if the app had switched it.

## [1.3.2] - 2026-12-13

### Fixed

- Closed apps no longer stay in the app list. Before, an app with a limit stayed listed after it
  closed (for example with Task Manager's End task), and other apps stayed for up to 15 seconds.
  Now a closed app leaves the list within about 2 seconds. Its limit is kept, and it's listed again
  when it starts.

### Changed

- Sharper README screenshot, without the black edges.

## [1.3.1] - 2026-12-13

### Added

- **End task**: closes the selected apps right away, like Task Manager. Use the button, right-click
  an app, or press Delete. It asks first, works on several apps at once, and skips apps Windows
  needs (such as `svchost.exe` and `lsass.exe`) and ThrottleTray Lite itself.

## [1.3.0] - 2026-12-13

### Added

- Search box above the app list: type part of an app's name to show only the apps that match.
  Ctrl+F jumps to it, Esc clears it, and Down or Enter moves into the list. Ctrl+A and the Set and
  Remove buttons only affect the apps shown.

## [1.2.0] - 2026-12-13

### Added

- Select several apps at once, like files in File Explorer (Ctrl+click, Shift+click, Ctrl+A), and
  set or remove the same limit on all of them. The buttons say how many apps they'll change.

### Changed

- **Priority game** is now a dropdown of the apps in the list. You can still type the `.exe` name
  of a game that isn't running yet. Picking an app that has a limit asks before removing the limit.

## [1.1.0] - 2026-12-13

### Added

- **Download** and **Upload** columns: each app's live speed, averaged over the last 10 seconds.
- **Your connection** section above the list:
  - Download and upload bars showing how much of your connection all apps are using. They turn
    yellow past 70% and red past 90%.
  - **Your pool**: your normal download and upload speed. Set it with **Test my speed**, which uses
    Cloudflare's speed test for about 20 seconds, or type it in.
  - **Upload budget**: how much of your upload the limited apps can take at most.
  - Data used since the app started.
- Click a column header to sort by it (biggest first for numbers). Double-click an app to jump to
  its limit.
- The tray icon's tooltip shows your current download and upload speed.

### Changed

- The window is a little larger to fit the new section and columns.
- The list updates in place, so the selected app no longer jumps when it refreshes.

## [1.0.0] - 2026-12-13

### Added

- Per-app upload limits, set from a list of every app with an open network connection.
- Two kinds of limit: **Always** (stays on, even after a restart) and **Only while gaming** (on
  while your priority game runs, off when it closes).
- Priority game setting (VALORANT by default) with optional DSCP 46 high-priority tagging of its
  traffic.
- System tray icon: minimizing sends the window to the tray.
- Opens view-only when it doesn't have administrator rights.
- `ThrottleTrayLite-Setup.exe` installer: Start menu entry, optional start with Windows, and
  uninstall from Settings > Apps.

[Unreleased]: https://github.com/r4itoh/throttletray-lite/compare/v1.6.0...HEAD
[1.6.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/r4itoh/throttletray-lite/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.4.2...v1.5.0
[1.4.2]: https://github.com/r4itoh/throttletray-lite/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/r4itoh/throttletray-lite/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.2...v1.4.0
[1.3.2]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/r4itoh/throttletray-lite/releases/tag/v1.0.0
