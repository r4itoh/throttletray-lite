# Changelog

All notable changes to ThrottleTray Lite are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

[Unreleased]: https://github.com/r4itoh/throttletray-lite/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/r4itoh/throttletray-lite/releases/tag/v1.0.0
