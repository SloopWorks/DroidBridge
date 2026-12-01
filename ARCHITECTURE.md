# DroidAlly as-built architecture

DroidAlly is a Swift/AppKit application. Android executes every application on an authorized USB ADB device or emulator. App sessions create their own Android virtual display and task; explicit current-screen sessions mirror physical display 0 without launching an Android task. Device video remains on the local Android/Mac connection; no external service receives screen content or input.

## Modules

### Companion quick access, saved library and desktop effects

Android Quick Settings, launcher shortcuts, the widget and the connection
notification are alternate explicit entry points into the existing companion
service and trust-targeted command journal. Their UI never grants ADB permission
or changes its independent video lifetime. Sensitive operations enter an unlocked
foreground review; exact trust identities are checked again before admission.
Widget historical state includes its observation time. See
`docs/companion/QUICK_ACCESS.md`.

`CompanionLibrary` atomically publishes bounded encrypted snippets and presets.
Saved content has an explicit user-controlled lifetime separate from received
inbox expiry. `run_preset` is one owner-fenced command, with confirmed performance
profile publication before audio/app steps. Every child launch checks the same
live admission deadline; partial completion remains visible and cannot silently
replay after restart. New `command_profile_commit` broker mutation requires the
exact admitted command, owning process/generation, live transport and applied
phone receipt before changing the serving profile.

Shares bind their selected recipient independently of the dashboard selection.
The default action only stores content in the Mac inbox. Explicit copy/open
requests cross the normal durable host-admission fence; URL opening accepts only
HTTP(S) URLs with a host and no embedded credentials. `TransferProvider` exposes
only complete verified received transfers through scoped Android read grants;
cancellation/expiry prevents new opens. Thumbnail decoding has bounded dimensions
and sampling. Mac downloads retain their verified saved destination for an
explicit Finder reveal, independent of pending completion acknowledgment.
Android reserves an inbound transfer's declared size and a staging reader's
maximum size. The reservation covers outstanding writes as well as bytes
already on disk. When opening an older journal, Android preserves verified
received files and marks excess incomplete uploads as failed.

After durable command publication, the broker posts a payload-free process-bound
distributed notification. The desktop adapter coalesces wakeups with a 100 ms
floor and one in-flight poll; its regular 500 ms poll remains missed-wakeup
recovery. Notifications convey no command, content, authority or execution grant.
Each poll returns an ordered prefix that fits the encoded XPC reply limit.
An undeliverable command receives a durable rejection so later requests can
reach their owners. Execution still requires the existing one-time admission.
When that wake precedes the periodic connected-device snapshot after reconnect,
the adapter refreshes broker status once before refusing a cached unavailable
phone. It validates the admitted deadline before and after that await and still
requires an independently authorized current ADB device. No effect is replayed.
Phone receipt timing uses one monotonic process epoch; unavailable intervals are
not fabricated. Debug-only categorical SWIP events respect explicit consent and
DebugDrawer privacy; release collectors are absent. Development distribution uses
Shipyard Deploy's separate `.dev` package. See
`docs/companion/SLOOPWORKS_INTEGRATION.md`.

`DroidAllyCore` contains Codable device/application/session descriptors, backend selection, strict external-input validation, aspect-fit coordinate transforms, bundled-first tool resolution, and asynchronous bounded subprocess execution. The process runner drains combined output from a nonblocking pipe with a 4 MiB limit. A monotonic deadline and cancellation reap the exact direct child without waiting on inherited pipes or stopping an existing shared ADB server.

`DroidAllyStreaming` owns `@MainActor BridgeSession`, state transitions, logs and metrics, startup fencing, scrcpy protocol serialization, socket transport, H.264 decoding, and recovery receipts. The public session operations are async `start()`, synchronous `resize(width:height:)`, `sendInput(_:)`, `stop(reason:releasingInput:)`, and async `stopAndWait()`. Frame, state and metric callbacks return to the main actor. Socket and decoder work runs on background queues. A stopped session is terminal and restoration creates a new session.

`LauncherUI` composes one native split-view management window: Apps, Sessions, Handoff, Notifications and Devices share a live ADB selection and one visible application catalog. `CompanionWindowController` supplies retained embedded task views without creating a second management NSWindow. It receives explicit host visibility, route and selected-transport context; close/navigation cancels or fences selection-bound work. Devices retains an explicit Saved Pairing selector for offline local trust management without retargeting live ADB actions. Local session cards and independent broker registrations share Sessions; exact local IDs are excluded from the independent list. Session presentation and restore intent are scoped to the selected device's authenticated aliases, with all-device recovery when no device is selected.

Mac Sessions Stop names the rendered device, saved trust, session and process
generation. The local broker revalidates the row and issues a one-time local
stop grant to the registered owner. An updated owner can close its local Mac
session while the saved phone is offline. Phone-origin commands still require
their existing trust and Android transport admission. Offline owners publish
changes to their local session rows so a stopped session drops from the list.

Release Information fetches the public GitHub manifest on explicit refresh using the shared release validator in Core. Its progress, failure and download eligibility are independent of the selected phone and local broker. The lookup sends no pairing or device data. The existing broker operation can still serve earlier local clients.

`DesktopSettingsWindowController` owns a conventional Command-Comma Settings window for General, Integration and About; device audio/screen/profile controls remain contextual in Device Settings. Settings reuses controller-owned controls and existing shared preferences, with scoped QA defaults for backend, reconnect and remembered pane. No cloud account or licensing UI is invented. Diagnostics and manual release information are Help destinations.

Mac and Android release information reads the official repository's latest
manifest asset. Both clients bind the manifest to the selected release tag
when the official redirect identifies it and require that release's exact
versioned installer and repository URLs. The user chooses whether to download.

Notifications presents Mac permission above phone sharing and filters.
`MacNotificationPermissionView` reads on entry and application reactivation,
independently of pairing and phone actions. Check only reads; a separate explicit
Allow action requests initial authorization, and Open Mac Notification Settings
opens the system Notifications pane with manual directions if opening fails.
Read deadlines and generation fences discard timed-out, hidden and shutdown
callbacks. Mac banner permission never grants phone sharing or Android access.
The phone owns the saved notification policy for each authenticated pairing.
The Mac loads that policy before allowing edits and passes its revision when
applying a draft. Missing, offline and older companions show the recovery action
and leave the saved phone policy intact. Only a confirmed policy allows filtered
banners, subject to Mac authorization and the current Android permission.

Presentation refresh performs no network, catalog or process admission. Sidebar and session documents track their own scroll viewport widths. A per-session presentation fingerprint preserves control identity and keyboard focus during unchanged polling. App discovery uses explicit loading/error serials plus a request-generation fence; superseded selection tasks are retained and all are drained on shutdown. Launch and Spotlight setup enablement share their action predicates, and numeric app counts require an authorized, ready, matching loaded catalog. Return routes only from search/table; Find App and workspace navigation shortcuts leave Android-window shortcuts alone.

`DroidAlly` owns the native launcher, device/app search, session registry, native rendering views/windows, keyboard/mouse mapping, persistence, reconnect polling, menus and application wrappers. No video decoding or blocking ADB command runs in UI composition.

`DroidAllySupervisor` is a small C executable outside the GUI's lifetime. It launches each session in a dedicated process group. For a session with an authenticated alias lease, the guard is the real client's direct parent and keeps the group's original identity reserved through cleanup. A private pipe carries explicit stop requests. Its closure lets the guard finish cleanup if the public supervisor exits. Native sessions supply the exact ADB forward and remote-JAR cleanup arguments. Group cleanup is bounded and ADB cleanup uses argument arrays.

Native scrcpy startup has a six-second monotonic budget for connecting video and
control, reading the greeting and validating stream metadata. Retrying the
socket never restarts the budget. Stop and caller cancellation interrupt the
owned channels. The first decoded frame retains its separate deadline.


## Desktop usage instrumentation

The `AnonymousUsage` Swift module accepts foreground transitions and a native
first-frame signal. AppKit owns window, activation and sleep semantics. Control and
wrapper processes share a private aggregate ledger, consent and a daily send
budget. The app carries no default receiver. See
[the measurement contract and rollout plan](docs/DESKTOP_USAGE.md) for scope,
privacy, deployment dependencies and verification.

## Open on device connection

General Settings owns an opt-in automatic-opening choice, off by default, bound
to an explicitly saved ADB device and one target: the DroidAlly control window,
a specific Android app, or the current device screen. The same action is available
in Window → Quick Access and through Command-Shift-D while the main app runs.
Shortcut reservation failures remain actionable in Settings and do not disable
automatic connection opening. The helper checks the saved phone independently of managed catalog work while
enabled; the running GUI checks once per second, coalescing in-flight discovery. Neither path unlocks a phone.

`QuickOpenPreferences` stores a bounded, atomically published independent policy.
An explicit Settings save can recover a malformed policy by retaining its bytes
in a uniquely named local backup before atomic replacement; automatic reads fail
closed. The availability helper observes only the saved serial and opens the exact
user-owned saved main bundle when no copy at that exact URL is running. The GUI
checks the background service when it loads an enabled choice for this same
installation. It upgrades only the existing running job with the verified
generation. A disabled or unverified job requires an explicit Settings retry.
Once a replacement begins, the saved configuration points to the new generation
for the next login, even if launchd cannot complete the current switch. The GUI
owns presentation when already running. Each observer consumes one authorized,
ready connection edge; missing/offline/unauthorized transport re-arms it, while a
readiness fluctuation alone does not. Starting DroidAlly with its saved device
already connected counts as its initial connection. Failed effects are visible
and require explicit retry or a new connection; polling never repeats an uncertain
app launch. Disabling or changing the target fences pending admission.

Current-screen capture uses `SessionConfiguration.mirrorDeviceScreen`, defaulting
to false for existing saved sessions. Both pinned backends capture display 0,
omit app-start/new-display/IME/keep-active options, suppress virtual resize and
app-placement monitoring, and preserve the existing owned stream cleanup. The
native window displays decoded live video and accepts normal input; Android lock
and secure-content policy still apply. Closing it stops capture without deleting
phone tasks or changing the phone display configuration.

## Two backends, one session model

The **scrcpy** backend starts the pinned upstream 5.0.1 client with `--new-display`, `--start-app`, `--flex-display`, H.264 and no audio. Upstream SDL windows own their event and resize handling. DroidAlly tracks the supervised client lifecycle and offers launch/close controls. Concurrent fallback clients receive distinct host TCP ports from cross-process leases. The supervisor inherits each lease through stdin and retains it through parent-crash cleanup, avoiding the pinned client’s reverse-tunnel/bind startup race. Foreign listeners are skipped. External windows have standard upstream controls; the launcher's native Focus action is disabled for this backend.

The **native** backend pushes the matching scrcpy 5.0.1 server, obtains a random session ID and dynamic loopback ADB forward, and starts the server on Android. Separate video/control connections use scrcpy's version-specific protocol. Session/codec headers and bounded packet lengths are validated. Android MediaCodec emits H.264 Annex-B data; VideoToolbox decodes it, CoreImage creates CGImages, and an AppKit NSView renders those live frames. The native Swift process does not link FFmpeg.

The fallback always adds pinned scrcpy's `--no-mouse-hover`. Buttonless motion caused an InputDispatcher crash on Android 15/API 35 and prevented clicks on Android 17/API 37 in actual tests; suppressing it restored input. Clicks, drags and scrolling remain enabled. Hover-only tooltips are unavailable. The native backend also does not forward hover events. Argument-policy tests cover API 33–37; actual device evidence is limited to the tested emulator versions.

The view uses the same aspect-fit transform for drawing and pointer coordinates. Letterbox clicks are rejected; an active drag can finish outside the image with coordinates clamped to the edge. Mouse, drag, scroll, keys, text, Back and Mac-to-Android clipboard paste become scrcpy control messages. Native resize is debounced, bounded, and sends scrcpy's virtual-display resize message. Initial session startup requires an actual decoded frame, rather than merely a process or empty window.

## Lifetime, failure and recovery

Every startup has a generation fence; late frame, process and transport callbacks cannot revive a closed session. Serial/package and dimensions are validated before work. Startup cancellation retains ownership of late ADB allocations. `stopAndWait()` waits for in-flight startup completion and drains cleanup work, including cleanup registered after cancellation. AppKit delayed termination waits for active and recently closed sessions before exiting.

Deliberate close of a running native session fences new input and discards
unstarted control packets. The serialized writer finishes any partially sent
packet within the same 200 ms drain deadline and releases the keys and touch
already written to the connection. A control write half-close gives Android
the ordered releases before the video channel closes. If the wire or peer
cannot make progress within the deadline, both channels close. Supervisor
termination and exact forward verification follow the drain. Startup
cancellation and confirmed transport loss use immediate abort.

Native and fallback display initialization share a short cross-process lease for the selected Android device. Closing a queued window cancels its wait before it allocates stream resources. After native video starts, a bounded package-scoped activity check lets Android finish drawing before the next window initializes. Unknown activity telemetry leaves playback available and the display watcher continues independently.

Wrapper startup creates a local icon/name loading host before recovery or Android I/O. The immutable bundle launch identity bypasses full app enumeration; authorization, readiness and managed admission still run. The same native NSWindow is attached after admission, retains its loading content through startup, and swaps to decoded frames after a bounded 8×8 thumbnail detects visible content. Initial solid-black frames retain the local splash; after 5 seconds they show a blank-video explanation and an explicit reveal control, which permits interaction with legitimate dark content. The explanation clears automatically when visible video arrives. Early-close cancellation is checked again at final admission; reopen reuses the loading host. AppKit autosave keys bind device/package and restore points separately from Android pixels. Programmatic setup cannot overwrite a saved frame; restored geometry is clamped to the visible screen. First-frame presentation respects a deliberate minimize. Fallback handoff requires both the expected package launch receipt and the pinned client’s video-texture log. The supervisor uses a raw PTY for fallback output and relays a bounded nonblocking diagnostic batch, making the unchanged client’s readiness lines observable before it exits. Public CGWindow bounds are sampled at most twice per second for the receipt-bound client. DroidAlly verifies its kernel identity and either the direct parent or the guard-to-supervisor parent chain before using window metadata. WindowServer optical insets are calibrated against the loading host’s own same-style AppKit frame before handoff, and SDL position uses content top, avoiding titlebar/optical drift. Unknown/minimized metadata preserves the last size; no pixels or unrelated window titles are captured.

Before native staging, an immutable session receipt records owner PID, device serial and random scrcpy session ID. Recovery skips active owners (including independent wrappers), validates identities, and removes only abandoned matching forwards and the derived remote JAR. Offline cleanup retains the receipt for a later retry. The launcher completes recovery before beginning discovery polling or new admission. The supervisor handles running-child crash cleanup; receipts cover the earlier staging interval.

Closing a session destroys its virtual display and its tasks under scrcpy's default content policy. Android controls persistent app state, task affinity, orientation and activity recreation. Saved session intent supports explicit restore after relaunch. Typed native socket failures (including control-channel closure) and unexpected supervised process exits enqueue recovery independently of device enumeration; a brief USB interruption between four-second polls cannot strand a failed session. A normal upstream SDL-window exit, invalid configuration, protocol or decoder failure does not initiate automatic recovery.

Android can move an existing task to another display while the virtual display and video connection remain healthy. Both backends bind the pinned server's launch receipt to the owned display, then read package-scoped Android activity placement off the UI thread. Two consecutive observations must find the same user/task on a different display and no app task on the owned display. Unreadable output, static video and independent phone instances do not count. A confirmed move ends only the owned stream and shows **Move to Mac**. It preserves the task on its new display until the user explicitly launches it back; it does not enter automatic reconnect. Native reuse retains the existing Mac window. Android still decides whether to reuse or recreate the task on return.

Enabled recovery waits for boot/package-service readiness and positively detected system sleep to end. `DeviceVideoReadiness` reads system wakefulness rather than physical panel state, preserving explicit phone-screen-off use; unknown OEM output does not fabricate sleep. Sleeping waits retain intent without staging a server, consuming retries or waking/unlocking the phone. Each recovery chain admits at most three automatic launches, with at least eight seconds between admissions. A briefly running successor carries the same budget; a stable minute permits a fresh budget on the next interruption. Manual Retry starts a fresh budget. Turning automatic recovery off preserves an explicit Retry action. Close and Quit fence every admission continuation.

Native replacements drain predecessor cleanup and transfer the same NSWindow only after admission, preserving window position and minimized state. Reattachment clears old image/input/loading state and fences callbacks against the new session. A native Retry button and categorical wake/recovery/pause messages replace the generic backend-switch advice. Session logs include exact native resource identity and recovery admission/success/wait events. Concurrent supervisor/GUI cleanup verifies an owned forward is absent after an already-removed error and never retries deletion against a foreign mapping. Discovery results remain fenced against selection changes and shutdown.

## Native application experience

Launcher button, Return and double-click launches resolve an exact phone/package/backend
wrapper before opening video. All matching live wrappers take precedence over stopped
managed/manual candidates. Current stopped wrappers are signature- and executable-checked;
otherwise a device/backend-specific application is built under
`~/Library/Application Support/DroidAlly/Launchers.noindex`. These on-demand apps
do not enable Spotlight or alter saved manual launch settings. Android's full-size
launcher icon supplies each independent Mac application's Dock and switcher identity.
Captured launch intent has a tracked cancellation/drain task and a persistent progress
banner across workspace navigation; cancellation ends at Launch Services handoff.
Successful handoff confirms opening, never that Android video is running.

Independent wrappers publish bounded atomic presentation snapshots through
`DesktopAppSessionStore`, separately from companion trust/commands. Main discovers live
owned wrapper applications through AppKit and reads only their exact PID/start-time,
bundle URL/identifier snapshots off-main, including after management-app restart.
Missing/stale status is explicit, actual session states/backends are retained, and
paired broker rows are deduplicated by session UUID. Snapshot metadata grants no
launch, control or process authority. Open/Close App actions target the observed exact
NSRunningApplication; quitting the management app leaves independent apps running.

AppKit windows supply move/resize/minimize/full-screen controls, focus and Mission Control integration. Windows in the main launcher process share one Cmd+Tab identity. Generated wrappers copy the Mach-O executable into separate bundles with package-specific application identities and launch parameters. They use isolated intent stores and copy the pinned runtime into each wrapper, so each wrapper is independently portable and can pass strict signature verification. Explicitly closing the final wrapper session ends that wrapper process; unexpected termination retains visible diagnostics and retry/fallback controls.

`AndroidIconProvider` runs the bundled original DEX helper through authorized ADB shell. Android prefers the MAIN/LAUNCHER activity or alias and falls back to info-only and Leanback activities before rendering a bounded 512-pixel PNG. It awaits exact temporary-file cleanup. Wrapper creation runs off the main actor, converts that PNG to ICNS, signs and verifies a complete staged bundle, and atomically publishes it. Updates retain original launch settings and a recoverable previous generation. Each wrapper declares its own Android icon and loads it as the running NSApplication icon. See `WRAPPER_DESIGN.md` for failure policy and boundaries. Spotlight indexing and switching behavior must be reported from observed tests.

For fallback wrappers the copied Player bundle also receives a package-specific identity and Android name/icon. The wrapper host uses accessory activation while a Player owns the live window, and restores regular activation when showing terminal diagnostics. Launcher icon loading has two active requests, a 64-entry queue and a 128-entry cache; application termination cancels and awaits icon and wrapper-creation tasks alongside session cleanup.

Icon requests persist an ownership receipt before any remote staging. The tracked device-refresh task performs finite, time-budgeted recovery before discovery: live PID owners and exact active producer commands are preserved; abandoned request UUIDs derive exact temporary JAR/PNG paths; unavailable devices retain their receipts. Subsequent polls retry retained requests with a rotating capped batch, and shutdown cancels and awaits refresh work. This covers abrupt host death as well as awaited normal cleanup. Native wrapper presentation is repeated at first decoded frame and on application reopen, with bounded visibility/activation facts and caller-specific stop reasons in the session log.

## Managed device applications

Bulk onboarding is explicit and controlled by a default-enabled shared preference. A captured device/application cohort runs with at most two workers; completed wrappers persist across cancellation. `ManagedAppCatalog` in Core owns a bounded local manifest, cross-process locking, generation-fenced reservations/publication and durable Launch Services actions. The off-main wrapper factory clones runtime files using copy-on-write where available, signs/verifies a private generation and publishes only complete bundles. Existing matching manual wrappers require ownership validation before migration; unrelated or running apps remain protected.

Bulk onboarding, manual creation, name repair and companion Spotlight updates
share one Mac app setup claim. The short metadata lock and preference checks
run off the main actor. New claims bind the PID, process birth and random token.
Older PID-only claims remain readable. Completion or cancellation releases the
exact token acquired for the operation.

Managed identities include a device hash and Android package. Public bundles live below `~/Applications/DroidAlly Apps/Devices`; unavailable bundles and previous generations live below `~/Library/Application Support/DroidAlly/ManagedApps.noindex`. Availability is positive authorization plus boot/package-service readiness. Missing, unauthorized, failed probes and feature-off state fail closed. Exact owned bundles move atomically; Launch Services work runs outside catalog locks and is reconciled through durable receipts. Launch admission checks also protect against stale indexed results.

`DroidAllyAvailability` is a Core-only executable installed as an owned per-user LaunchAgent after the first explicit onboarding. Its stable helper/runtime survives host-bundle movement and GUI quit. It probes only device/catalog readiness and reconciles the same catalog, with bounded work and retries. Shared atomic preferences are read by the GUI, wrappers and helper. The Mac settings controls publish saved values after file work completes off the main actor. While a change is saving, the controls show the last saved values and wait before accepting another change. A failed save preserves the previous values and provides retry guidance. Turning bulk onboarding off retains history while hiding managed apps and stopping Android polling. See `APP_ONBOARDING_DESIGN.md` for contracts and `BUILD.md` for uninstall steps.

Managed wrapper filenames contain only the Android label, with readable package disambiguation for actual same-device collisions. A main-GUI-only bounded maintenance controller upgrades incompatible copied executables before changing any hashed paths, then republishes signed clean-name bundles using saved icons and launch options. Durable retired-path ownership compensates delayed Launch Services callbacks after filename changes; IDs and offline admission remain stable.

Session configuration pins `showSystemDecorations`; older JSON defaults to true. The fallback maps false to `--no-vd-system-decorations`, while native passes `vd_system_decorations` to the matching scrcpy server. This controls the virtual display only and does not remove application-drawn UI.

## Physical phone display control

Both backends enable pinned scrcpy virtual-display keep-active behavior and disable startup power-on. Every session uses the owned virtual display's hidden IME policy: `--display-ime-policy=hide` for the fallback and `display_ime_policy=hide` for the native server. This is a runtime invariant, independent of decorations or persisted session configuration. Android's software keyboard cannot be requested locally or redirected to the phone by old saved settings. Shared startup refuses Android versions before API 33, or an unreadable API level, before staging or launching anything, because older Android either lacks the hide policy or lacks trusted displays in the pinned runtime. Mac key/text injection still targets the Android display directly. Activity signals target the virtual display every four seconds; no global keyboard, stay-awake or timeout setting changes. Per-device screen-off intent is an opt-in serial set in shared preferences. The launcher and independent wrappers apply it only to their running devices, with finite polling, backoff and a separate short-lived actuation task. Explicit Phone-menu Off/On controls also work without a running session. Pending failed On actions retry while their host remains open; a newer Off intent supersedes them.

Core `PhoneDisplayPower` serializes actuation across processes with per-device filesystem locks, outside catalog/preference critical sections. Only authorized serials and physical display 0 are addressed. It detects advertised Android 15+ commands, handles nonzero read-only help exits, reads actual display state, and verifies effects. Android 17 uses power-reset and, if normal policy is asleep, the advertised display-scoped power wakeup command. Fresh intent checks before/after asynchronous boundaries compensate superseded effects in either direction. Closing any or all sessions never implicitly wakes the phone; explicit user intent persists. Lock/PIN and secure-content policy remain Android behavior.

## Build and evidence

The runtime is pinned to scrcpy 5.0.1 and the captured Homebrew versions. Packaging recursively bundles and relinks Mach-O dependencies, collects notices, ad-hoc signs the application, verifies signatures, and emits a DMG, ZIP and SHA-256 checksums. The packaged runtime requires Apple Silicon/macOS 26; the Swift source's lower deployment target is not a portability claim for those bundled dependencies.

The nested Player has a real internal `Contents/lib` directory containing only its bounded transitive library closure, with a signed hash inventory. Its libraries retain the relocated loader paths and signed bytes. Packaging independently verifies the nested bundle, each Mach-O signature and dependency containment before publishing the outer app; wrappers preserve this self-contained layout when cloning the runtime.

Unit, actual emulator, AppKit event/rendering, lifecycle, recovery, supervisor, installed-bundle and GUI checks are separate evidence layers. See `TESTING.md`, `verification/REPORT.md`, and independent review in `verification/review/`. The physical Pixel 10 Pro stage is explicitly deferred to its owner.

## Device-wide audio

Both video backends keep their own audio disabled and share DeviceAudioRouter.
For each active device, it starts a separate audio-only pinned scrcpy 5.0.1 client
(raw PCM) with no video, input, window, clipboard or power-on. CoreAudio confirms
an available output; a tracked client patch emits readiness only after successful
SDL output open/resume. Mac uses output capture; Mac + Phone uses playback+dup;
Phone has no capture. No per-app isolation or physical audibility is inferred.

A supervisor-held per-serial lease spans playback and teardown, including GUI
crashes. Per-attempt receipts are followed through the UUID in that lease inode;
late old-GUI status cannot publish over a successor. A route/retry-scoped failure
latch is fenced by the supervisor, preventing wrappers repeatedly restarting a
failed capture. Explicit Retry, a route change, or a deliberate new app launch
after audio failure admits a new attempt. Polling and automatic video recovery
retain the failure latch. Port
leases persist through exact serial/local/remote forward cleanup. The custom
client uses no-rebind and delegates supervised forward cleanup to the owner.
Launcher and native-wrapper menus share atomic audio-preferences.json
independently of the older screen/Spotlight settings file. Legacy wrappers
cannot erase audio intent. The Mac reads a route and canonical capacity snapshot
away from the main actor. A picker save keeps the previous selection visible
until the new value is committed, then publishes that exact result. The audio
control worker checks durable intent and the canonical device key before
changing a control token. Companion results distinguish a saved setting from
confirmed output on that route. Audio work and failure are independent of video
sessions. See AUDIO_DESIGN.md and
verification/audio/ for contracts, limits and executable evidence.

## Android companion boundary (0.2)

The companion extends discovery, explicit sharing and controls; scrcpy remains
the video, input, display-power and audio implementation. No video or PCM crosses
the companion API. The ordinary Android foreground service listens only on
`127.0.0.1:37841` using TLS1.2/1.3 and an installation-stable Android Keystore
P-256 identity. Mac transport uses an exact-owned ADB forward over USB/emulator
or Android's authenticated wireless-debugging transport. It never opens an
unauthenticated LAN listener or enables debugging silently.

Enrollment starts with the complete phone-generated URI: a short-lived secret,
expiry, installation UUID and exact certificate fingerprint. The Mac verifies
that pin, certificate validity and loopback hostname before sending HTTP bytes,
then matches the installation UUID before submitting the secret. The phone
requires explicit approval of the named Mac and comparison code. Saved trust
binds installation UUID, trust ID, credential and pin in one Keychain record;
Android persists sensitive state encrypted with Keystore-backed AES-GCM. No
TOFU, bare-secret enrollment or plaintext fallback is supported. Ad-hoc updates
can make an old Mac Keychain ACL inaccessible; the store fails promptly without
UI, and explicit Forget/re-pair preserves separate export/profile intent.

`DroidAllyCompanionBroker` is a per-user NSXPC service and the single owner of
companion credentials, pinned connections and event polling. Its private runtime
is installed independently of the GUI bundle. Requests are bounded JSON,
authenticated by same-user peer identity plus a private nonce. The broker owns a
private, bounded journal published through file fsync, rename and directory
fsync. Immutable request IDs and canonical receipts distinguish accepted,
applied, rejected and unknown outcomes; an uncertain external effect is not
reported as exactly-once execution. Per-trust event epochs/cursors force a
snapshot after expiry and fence revocation. Read-only status does not start a
new phone operation.

Verified phone installation UUIDs are canonical identities; ADB serials are
transport aliases. Cross-process filesystem leases admit concurrent video/audio
sessions on one selected alias and refuse another alias until cleanup drains.
Supervisors retain ownership through GUI crashes and exact process/forward/JAR
teardown. Session registry entries bind process start identity and generation.
This protocol applies to updated hosts; close old 0.1 hosts/audio and update
wrappers before pairing or switching aliases. Old executables cannot acquire the
new canonical leases. Companion revocation does not revoke ADB authorization or
terminate an otherwise independent ADB capture.

Transport reservation registers a recoverable ownership receipt before ADB
allocation. Failed close remains owned and retries with finite backoff even
when journal publication is unavailable. Removal checks the exact
serial/local/remote tuple and preserves a replaced mapping. Shutdown fences late
hello/identity/admission replies, policy/credential publication and journal
writes. The owner lock remains until accepted requests drain; it cannot authorize
a second writer while late work can still publish.

Control scheduling permits one request per canonical phone and four globally,
with bounded fair eligible queues. Bulk work has a separate global limit of two
and profile-specific per-phone capacity. Catalog pages contain at most64 apps;
JSON, icons, file sizes, staged bytes, transfer slots and event retention have
hard bounds in `docs/companion/BOUNDARY_CONTRACT.md`. Files use64KiB raw chunks,
SHA-256 verification and explicit Open/Save decisions. Shared files are not
executed or automatically opened; received Mac files retain quarantine. Clipboard
handoff is an explicit user action with foreground Android access. Optional
notification access is granted through Android settings; replies bind the current
notification generation and actual RemoteInput action.

Notification controls require the `notification_scope_v2` capability and an exact
expected trust UUID in both IPC and the hashed phone command. The broker fences
queue admission, original inbox origin and transport generation; the phone checks
scope before receipt lookup or execution. A reset/changed event epoch or an event
poll's authorization refusal clears only the affected device's active notification
projection, preserving shares. Cancelled pollers carry generation/token fences
and cannot tear down a newer authenticated connection. AppKit permission callbacks
also bind the current intent, window lifetime, phone, trust and edited filters.

Phone export selections bind monotonic policy revisions to managed Mac wrapper
admission. Reconciliation preserves names/icons, offline hiding and stale-result
refusal. The phone dashboard uses the cross-process host registry, so typed
Open/Stop/Audio/Screen requests can target independent wrappers. Profiles select
15/30/60fps for new streams,1/2/5s publication/status cadence and bounded asset
work without changing global Android settings. Unchanged peer-state heartbeats
are capability-negotiated; older protocol1 peers receive complete state.

The phone offers an explicit official Mac release lookup. Its versioned manifest
pins architecture, minimum OS, artifact size, SHA-256 and fixed GitHub URLs.
Missing or invalid metadata disables download controls. An ordinary phone app
cannot install or approve a Mac application. Publication and installed-flow
acceptance are tracked separately from implementation in
`verification/companion/PROGRAM_STATUS.md` and `docs/companion/ROADMAP.md`.

Source-built ADB37 ships as a separately signed flat cohort with a hash-bound
inventory, exact sibling dynamic dependencies and upstream notices. Private
broker and availability generations copy and verify that complete cohort
without changing bytes. Availability keeps its eight-generation cap; broker
keeps four. Their bounded recovery journals preserve validated current plist
pins, live process/lease owners and unverified bytes rather than deleting an
unknown generation. Exact source archives, patches, build recipes and provenance
are prepared alongside release artifacts; see `docs/companion/ADB_RUNTIME.md`.

### Catalog publication and command deadlines

`CompanionCatalogSync` is one host-owned synchronizer shared by visible launcher
and Companion catalog surfaces. It observes bounded local broker status once per
second while a surface is visible; hidden surfaces and independent wrappers do
not perform catalog HTTP. Broker status exposes an opaque per-trust change token
produced by authenticated catalog events, reconnect/reset and actual export-map
changes. The last accepted event ID deduplicates an immediately repeated hint;
event IDs are not UI generations or a retained deduplication history. Status reads
neither fetch a catalog nor advance the hint.

The synchronizer retains a complete catalog generation, merges deltas atomically,
falls back to bounded snapshots on stale/missing bases, and reuses unchanged icon
hashes. One in-flight pass coalesces newer hints into one successor without
resetting its retry budget. Device/trust/selection/task generations fence late
publication. Visible catalog callers include expected trust; the broker checks
that supplied origin before catalog/export-policy reads. Even legacy network
reads without that field recheck current trust epoch and transport generation
before HTTP, after HTTP and after lane release. Exact read retries re-evaluate
those facts rather than returning cached data after Forget. Mutation receipts
retain their canonical replay/conflict behavior.

Catalog labels are bounded to 256 Unicode scalars without splitting surrogate
pairs; optional activity metadata is omitted when it exceeds its UTF8 limit,
never truncated into a different identity. JSON-null broadcast control metadata
is distinct from a targeted event. Notifications still require the exact current
trust recipient; nullable catalog hints cannot broaden notification disclosure.

Android batches package changes on a background catalog worker. Package and
resource lookups and icon rendering run outside the pairing and command lock.
The worker reuses unchanged package metadata and publishes the rows and revision
together. Catalog pages capture the published snapshot and exact trust selection
before encoding. The package scan covers launcher, info-only and Android TV
activities accepted by the pinned scrcpy launch path.

The pinned hello negotiates `clock_anchor_v1`: service epoch and elapsed uptime
anchor command deadlines without assuming equal phone/Mac wall clocks. Samples
have bounded age/RTT. Local queues use sleep-inclusive continuous ticks bound to
host boot identity. New effects have a fixed 30-second admission budget. An
owner's execution grant is delivered once, fenced by process start/generation;
admitted work can complete truthfully later. An unresolved admission becomes
unknown after 120 seconds, cannot be replayed, and cannot be revived by retry or
clock/epoch reset. Selection policy commit is durable intent admission; wrapper
materialization can remain explicitly pending. No receipt proves exactly-once
execution of an uncertain external effect.

Implementation, source/fixture proof, installed interoperability and public
release acceptance are distinct. The current cohort is recorded under
`verification/companion/`; unresolved OS/host/performance gates remain in
`KNOWN_ISSUES.md` and are not waived by this as-built architecture.

Generated application identities follow `AppBinaryIdentity` (Core): every wrapper
and nested Player main Mach-O receives a unique per-bundle UUID before signing.
`WrapperBackup` (Core) retires retained application metadata without deleting
rollback bytes; managed catalog publication and maintenance serialize migration.
ADB children disable unused automatic mDNS browsing while explicit wireless
pair/connect and existing shared servers retain their behavior. Per-user agents
associate with the main desktop bundle for macOS local-network attribution. See
WRAPPER_DESIGN.md for provenance verification, recovery and signing limits.

The main app owns wireless debugging discovery. Android's Settings QR scanner
starts the pairing service for a fresh, one-use Mac invitation. Bonjour locates
the exact invitation, ADB authenticates the pairing, and the app retains the
returned service locator, a hashed Android identity and verified connection
aliases only after connecting. The USB shortcut reads a WLAN address and the
identity from the exact authorized USB transport; it never enables debugging.
Saved-phone recovery uses fresh DNS-SD, bounded retry and read-only transport
identity checks. Generated wrappers do not browse. Numeric aliases are not
stable device identities; do not redirect an app session to another alias
without stronger identity or explicit user action. The pinned companion TLS
protocol continues to authorize companion operations separately.
