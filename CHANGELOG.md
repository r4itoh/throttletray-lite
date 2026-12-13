# Changelog

All notable changes to ThrottleTray Lite are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.2...HEAD
[1.3.2]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/r4itoh/throttletray-lite/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/r4itoh/throttletray-lite/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/r4itoh/throttletray-lite/releases/tag/v1.0.0
