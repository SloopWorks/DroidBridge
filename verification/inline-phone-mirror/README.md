# Phone Screen verification

December 3, 2026. The feature branch `codex/inline-phone-mirror` starts at
`2f623cc`, fetched from `origin/main`, in a separate worktree. The [design
review](DESIGN.md) compares three placements and describes the selected
workspace.

## Live Android and AppKit

`scripts/verify-inline-phone-mirror.sh verification/inline-phone-mirror/live-emulator`
ran the shipping AppKit views against `DroidBridge_API35` on `emulator-5580`.
LaunchServices made the isolated test window key for AppKit input dispatch.

- The first automatic 1080 × 1920 frame appeared in 1.29 seconds on this run.
  Two AppKit captures produced different pixel hashes while the Android fixture
  remained on display 0.
- Android recorded the counter click and typed text on display 0. Tab returned
  focus to the Mac controls. The switch passed both directions through AppKit
  mouse dispatch.
- The Android Settings window opened on its own task display while Phone Screen
  was live. Browse Apps stopped the display-0 stream and left Settings running.
- The off preference survived recreating the launcher. Closing the enabled
  launcher cleared the frame immediately and returned Android display devices
  and ADB forwards to baseline.
- Both light and dark layouts kept the switch and Browse Apps visible at the
  minimum window size. Resizing the Mac window preserved the Android dimensions.

[Live run](live-emulator/run.log) · [Results](live-emulator/results.json) ·
[Android commands and receipts](live-emulator/android-commands.json)

## Build, desktop regression and installed preview

- `swift build` succeeded. `swift test` reported 402 tests, including four
  skips, with zero failures. [Build](swift-build.log) · [Unit tests](swift-test.log)
- `scripts/verify-unified-desktop.sh` passed against the isolated desktop
  fixture with Android tools disabled. [Desktop run](unified-desktop/run.log)
- `scripts/package.sh` built an ad-hoc local preview with the existing Companion
  APK and portable ADB runtime. The installed copy passed deep signature
  verification and the DMG and ZIP passed checksum verification.
  [Package build](package.log) · [Installed verification](installed-package.log)
- The copy under `~/Applications/DroidAlly Inline Mirror Preview/` launched
  outside the build tree against the dedicated emulator. Its own session log
  records the inline presentation and macOS captured the visible native window.
  An installed smoke run also used macOS Accessibility to switch capture off
  and back on and observed the emulator's ADB forward count change from one to
  zero and back to one. [Switch smoke test](installed-accessibility.log)
  [Installed launch](installed-preview.json) · [Session](installed-session.jsonl) ·
  [Live window](installed-phone-screen.png)

Physical Pixel 10 Pro verification remains with the owner.
