# Testing DroidAlly

Use the dedicated `DroidBridge_API35` emulator on port 5580. The user's existing emulator-5554 is outside the test boundary and must never be stopped or reset. Coordinate exclusive use of the dedicated emulator before operating Android system permissions or Wireless debugging. The owner performs the physical Pixel 10 Pro checks in `PIXEL_VERIFICATION.md`.

The [DroidAlly readiness index](verification/rename-port/REPORT.md) records the exact builds, fixtures, device runs and remaining distribution checks for the renamed app.

## Reproduce

```sh
scripts/android-emulator.sh # run in a separate persistent terminal; foreground emulator supervisor
scripts/android-build-testapp.sh
scripts/build-icon-helper.sh
android/icon-helper/fixture/build.sh
swift test
scripts/verify-wrapper-failure.sh # no-device shipping launcher/video fixture, failure retention and presentation
DROIDALLY_TEST_ICONS=1 DROIDALLY_TEST_SERIAL=emulator-5580 swift test --filter AndroidIconProviderTests
DROIDALLY_TEST_HOST="$HOME/Applications/DroidAlly.app" scripts/test-macos-wrappers.sh # actual creator, live signed wrappers, Android icons and update safety
scripts/verify-launch-race.sh # deterministic no-device startup cancellation race
DROIDALLY_INTEGRATION=1 DROIDALLY_TEST_SERIAL=emulator-5580 swift test --filter StreamingTests
DROIDALLY_QA_LIFECYCLE=1 DROIDALLY_TEST_SERIAL=emulator-5580 swift test --filter QALifecycleTests
scripts/verify-appkit.sh
python3 scripts/verify-sdl-input.py "$HOME/Applications/DroidAlly.app" # test-only client events; no locked-host OS-focus claim
python3 scripts/verify-package.py "$HOME/Applications/DroidAlly.app"
python3 scripts/verify-installed.py "$HOME/Applications/DroidAlly.app" # exclusive DroidAlly GUI/emulator sessions
python3 scripts/verify-wrapper-close.py "$HOME/Applications/DroidAlly.app"
python3 scripts/verify-reconnect.py "$HOME/Applications/DroidAlly.app" # restarts only DroidBridge_API35/5580
```

Run emulator-dependent tests serially. Probe apps have single Android package identities; simultaneous independent test runners launching the same package can move the task to a different display. Close GUI probe sessions before running integration tests. Lifecycle tests compare forward/display baseline snapshots and therefore require exclusive ownership of DroidAlly sessions on the dedicated emulator, while retaining unrelated baseline sessions. Never globally remove ADB forwards or kill the ADB server.

`scripts/android-verify.py` verifies the actual scrcpy virtual-display path and stores Android display/task/input evidence. Read its command-line help before invoking it. `StreamingTests` verifies scrcpy's pinned binary protocol, actual VideoToolbox frame decode, changing pixels, input receipts, concurrent displays, resize and forward cleanup. Default `swift test` explicitly skips hardware-dependent tests; a green unit suite alone does not certify streaming.

`QALifecycleTests` adds invalid package/serial/display admission, nonexistent application refusal, cancellation during startup, repeated decoded start/stop cycles, terminal state checks, owned forward cleanup and virtual-display count restoration. An isolated delayed-forward regression checks cleanup admitted after shutdown begins; SessionRecoveryTests checks exact cleanup ownership and offline retry receipts. `scripts/verify-supervisor.py` independently kills a real helper parent and verifies exact child/cleanup behavior.

`scripts/verify-appkit.sh` compiles the shipping `NativeWindow.swift` against the current core/streaming objects, creates two actual AppKit NSWindows, renders decoded Android frames through the shipping NSView, dispatches mouse and keyboard NSEvents through NSWindow, checks Android log receipts, resizes and repeats input. It captures rendered NSView bitmap PNGs without requiring screen-recording permission. This harness complements GUI launcher automation; it does not substitute for selecting apps and backend controls in the installed launcher.

`scripts/verify-package.py` validates deep/strict ad-hoc signatures, arm64 Mach-O dependency paths and bundled runtime executables with PATH limited to system tools. Ad-hoc signature validity is not Developer ID trust or notarization. Separately launch the copied application outside `dist` and verify GUI sessions using its bundled runtime; capture screenshots and exact installation path. `verify-installed.py` starts live sessions with isolated PATH and tests SIGKILL of the host, graceful AppKit termination, and exact supervised-child failure for both backends; it checks process, ADB forward/reverse, and virtual-display cleanup and records CPU/RSS samples. `verify-wrapper-close.py` copies the installed Mach-O into a QA wrapper and injects a test-only public-API NSWindow close action, then requires live decoded video, normal app exit and cleanup. `verify-reconnect.py` shuts down and boots only the dedicated AVD, checks that the same host PID survives six seconds without the device, and requires a new running session after reconnection for each backend.

## Evidence policy

See verification/REPORT.md for the acceptance matrix, verification/review/ for independent results, verification/android/ for emulator evidence and verification/streaming/ for decoded-frame and input receipts. A screenshot is accepted only when it visibly contains real application content. Black screen-capture images are failed evidence and must be replaced with permitted UI screenshots or actual AppKit view captures. Input pass claims require Android receipts tied to the intended display; ADB-injected input alone does not prove Mac window event routing.

A release must rerun the unit and actual integration tests after code changes, rebuild the package, verify its exact bundle, mount/copy the installer outside the build directory, and launch that installed copy. Record blocked/unexecuted scenarios explicitly. Cmd+Tab and Spotlight behavior must be observed; independent bundle IDs alone are insufficient evidence.

## Device app onboarding and display decorations

See [the onboarding report](verification/onboarding/REPORT.md) and [Android display review](verification/desktop-mode/ANDROID_REVIEW.md). `scripts/verify-managed-apps.sh` exercises the shipping factory, signatures, actual Spotlight friendly-name/index queries, noindex transitions, per-device identities, cross-process contention and measured COW copies. Its 1000-record benchmark is synthetic catalog metadata, not a claim that 1000 real Android apps were installed or indexed.

`scripts/verify-device-onboarding.sh` exercises the shipping bounded coordinator against the entire real dedicated-emulator catalog, including Android icon extraction and current-record resume. It installs the real per-user helper, so coordinate exclusive ownership and preserve prior shared preferences/catalog state. Tests must distinguish the harness process exiting from main GUI and wrapper lifetime checks.

Run `scripts/fixtures/desktop-mode/run-native.sh` and `scripts/fixtures/desktop-mode/run-external.sh` sequentially with `DROIDALLY_TEST_SERIAL=emulator-5580` or the dedicated API 37 serial `emulator-5582`. They verify both decoration values, actual changing frames, Android input, activity transitions, resize and exact selected-device cleanup. Never overlap clients using the same Android package on one device: task affinity can move a task and invalidate input/frame results. Wait for observed frame/input conditions rather than treating a fixed delay as evidence of navigation failure.

The focused launch-race harness compiles the shipping launcher and delays a fake ADB resolve command, then checks that polling interruption survives the late startup catch. It complements actual emulator reboot tests. The SDL test injects only public client events into two unchanged bundled Players, validates separate Android mouse/text/raw-key receipts, inspects real recorded frames, and verifies cleanup; it does not establish OS focus under a locked desktop.

The 0.1.1 wrapper report is [verification/launcher-fix/REPORT.md](verification/launcher-fix/REPORT.md). `verify-wrapper-failure.sh` compiles the shipping launcher and uses bounded fake transports, including a real VideoToolbox-decoded H.264 frame. It verifies retained clean exits before/after running, precise error preservation, replacement-session quit-timer fencing, bounded/drained icon work, native window restoration at first frame, and reopening without duplicate sessions. It complements actual Android tests and is not a ChatGPT package test.

`test-macos-wrappers.sh` uses the actual creator and installed runtime on dedicated emulator-5580. It checks PNG/ICNS content, atomic updates and backups, unrelated/destination-race refusal, live native video and fallback Texture/display binding, and separate regular native/Player application identities. ICNS pixels are compared with Android's source bitmap; running icons are compared with macOS's presented bundle icon, which may add a platform container. The generated code must match the installed executable after removing only signatures from temporary comparison copies; signatures differ because they seal distinct bundles. Direct Cmd+Tab interaction remains a separate unlocked-desktop check.

## Clean managed app names

`swift test --filter ManagedAppsTests.testNaming` checks collision reservations, Unicode/case behavior, foreign paths, two-phase compatibility and late Launch Services effects. The installed-app migration and actual Spotlight evidence are recorded under `verification/clean-app-names/`. A metadata name assertion does not establish a running copied executable; acceptance must launch a final clean-name wrapper with the current executable and receive a real frame.

## Physical phone screen control

`swift test --filter PhoneDisplayPower` covers parser certainty, command capability changes, latest-intent races, per-device mutexes and preferences. Real Android 15/17 streams, input, display-state evidence and final installed GUI checks live under `verification/screen-off/`. Test primary display0OFF separately from virtual-display liveness; command exit0 and window existence alone are insufficient. Preserve user emulator5554 and all unrelated devices.

## Launch presentation

`scripts/verify-launch-ux.sh` verifies immediate branded loading, prior geometry, same-window frame handoff, input gating, close cancellation and reopen using shipping UI and an actual decoded fixture frame. `verification/launch-ux/` separately records actual emulator and exact installed-bundle loading-to-video evidence. Public AppKit instrumentation under a locked desktop does not prove an interactive Spotlight/Dock click or OS focus. Android splash pixels are app-controlled; DroidAlly manufactures only the local loading screen from the saved Android launcher icon.

## Launcher redesign

`scripts/verify-launcher-redesign.sh` compiles shipping launcher/UI sources and exercises 1000 apps, 40 session cards, exact selection/search behavior, readiness/error states, actual target/actions, Return/menu routing, scroll/control reachability at default/minimum sizes in Aqua/Dark, unchanged-session focus retention and superseded discovery-task draining. Menu context is explicitly simulated on locked desktops; it does not certify physical focus. Installed real Android, setup/cancel, preference, multi-session and fallback evidence is recorded under `verification/launcher-redesign/`.

## Hidden Android software keyboard

`swift test --filter HiddenIMEArgumentTests` verifies both actual subprocess argument paths, new/restored configuration and decoration choices, and refusal of unsupported or unreadable Android API levels before staging. These tool fixtures prove policy wiring, not Android behavior. Actual installed local-policy reproduction, per-display IME visibility/insets, host text/raw-key input with the physical panel on/off, resizing and cleanup are recorded under `verification/hidden-ime/`. `scripts/verify-hidden-ime-state.py` checks explicit display-bound evidence and rejects a visible-keyboard positive control; absence of one global `mInputShown` flag is insufficient.

Audio verification lives in `verification/audio/`. Unit tests exercise route
admission, decoder-only refusal, ownership transfer, explicit retry/failure latch,
poisoned locks and bounded preferences. Separate real-supervisor tests hold
cleanup open across GUI death and reject foreign ADB mapping deletion. The
shipping AppKit UI fixture tests actual controls with an isolated router/store.
Live tests must use actual installed GUI launches and synthetic Android AudioTrack
tones; positive audio evidence requires nonzero PCM submitted successfully to SDL,
tone frequency/ON-OFF contrast and initialized output, not process/window presence.
The test-only observer records aggregate metrics, never PCM payload. Physical
speaker audibility and hardware Pixel behavior remain manual acceptance.

## Companion verification

The historical production-source checkpoint (`0b4b3e3`) passed 335 Swift tests,
with four explicit live opt-in skips and zero failures in 158.232 s. A subsequent
**test-only** supervisor identity/cleanup guard has a separate seven-test passing
run; those final test bytes are not relabeled as part of the 335 run. Independent
binding: `verification/companion/security/source10-final-gates-independent.json`.
The first interrupted full attempt and its process sample are retained.

Android 0.2/code 12 actual signed-release tests on owned API 35 passed 36 full,
three focused pinned-TLS Unicode/routing tests, nine large-text/320dp tests and
eight JVM units. Same-signer 11→12 upgrade retained installation UUID, pin and
settings. See `verification/companion/unicode-catalog/REPORT.md`. These API 35
results do not certify physical Pixel behavior or an installed Mac interaction.

Focused local checks, without live Android operations:

```sh
swift test --filter 'CompanionCatalogReadScopeTests|CompanionCatalogSignalTests|CompanionNotificationSecurityTests'
AndroidCompanion/build.sh :app:testDebugUnitTest
scripts/verify-companion-catalog-sync.sh
scripts/verify-companion-gui.sh
```

The Core tests use real pinned TLS fixture peers for hostile/late/replayed
responses, command clocks and trust changes. The catalog engine fixture tests
bounded full/delta merge, Unicode boundaries, stale snapshots, hidden views,
one-pass coalescing and retry starvation. The AppKit/anonymous-NSXPC fixture
executes shipping UI and injected permission callbacks. None substitutes for
actual Android, OS permission delivery, Spotlight activation or OS-routed input.

For signed Android instrumentation, build the release and release-test APKs with
one persistent signer and `DROIDALLY_TEST_BUILD_TYPE=release`, install only on
the explicitly handed-off serial, then invoke
`com.sloopworks.droidally.test/androidx.test.runner.AndroidJUnitRunner` through
that exact device's ADB. Do not run broad device-discovery Gradle tests while
other emulators or a physical phone are attached. Preserve font/density,
permissions, service state and exact resource baseline; restore only owned
changes. Test APKs/attacker modules never ship in the product.

Installed flows follow `docs/companion/INSTALLED_QA_RUNBOOK.md`, with the current
artifact/scope supplied by the coordinator. Use a private mode 700
`--companion-qa-root` and exact `--serial`; scoped helpers, wrappers and broker
must not touch production state. Coordinate exclusive GUI/device ownership.
Verify the copied read-only-DMG artifact, then exercise real QR approval, retained
trust/update, live input on both backends, phone commands/main-quit bootstrap,
exports, shares, explicit clipboard, notification reply/dismiss/revoke,
service/emulator recovery and exact cleanup. Commands with unknown outcomes must
not be retried as new effects just to get a green result.

Mac build 10 / Android code 12 installed C04 evidence records five package mutations updating
both visible catalog surfaces without Refresh. Its raw timing/screenshots are in
`installed-api37-tls-build10-final/automatic-catalog/`; independent/final-cohort
acceptance and final-candidate checks are tracked by the ledger. Installed
Unicode label/icon and service-restart evidence is separate from the source gate.
Earlier Mac build 9 failed automatic updates because Android's JSON-null broadcast
recipient was filtered as the string `null`; Android code 12 fixes that without widening
notification recipients. Preserve the failed attempt, not just the later result.

After builds and GUI work stop, run the precommitted 20-per-cohort paired/unpaired
installed preview/video test and standalone AppKit controls. Capture distributions,
load and exact child cleanup. The original 100 ms preview target and first-video
regression limits remain in force; prior failures are retained. Configured
15/30/60 ceilings and sustained decoded motion are separate from one-second
arrival jitter, guaranteed 60 fps or power savings.

The final release gate also needs actual public versioned metadata/download
hashes, corresponding-source review and a downloaded installed-copy smoke.
Current native banners (Denied), Spotlight activation, fallback automation and
performance limitations are listed in `KNOWN_ISSUES.md`. Read
`verification/companion/RELEASE_CANDIDATE.json` and `PROGRAM_STATUS.md` for the
earlier companion cohort. Each build in the readiness index identifies its own
evidence. The owner performs the physical Pixel acceptance separately.
