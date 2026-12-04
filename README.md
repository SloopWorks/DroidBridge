# DroidAlly

Previously developed as DroidBridge. See [the identity change](docs/decisions/001-droidally-product-identity.md)
if you have an earlier development build.

DroidAlly runs Android applications on Android while presenting them in separate macOS windows. The launcher discovers authorized USB ADB devices and running emulators, enumerates launchable apps, and offers two session backends:

- **Native**: scrcpy 5.0.1 server, H.264 transport, VideoToolbox decoding, and AppKit windows with per-session input.
- **scrcpy**: the upstream scrcpy client manages each app's virtual display and interactive window.

Use the packaged application in `dist/` after building. See [BUILD.md](BUILD.md) for reproducible build and installation steps, [TESTING.md](TESTING.md) for executed checks, and [verification/REPORT.md](verification/REPORT.md) for evidence and outstanding acceptance items. Physical Pixel verification is described in [PIXEL_VERIFICATION.md](PIXEL_VERIFICATION.md).

Device content stays on the Mac and Android device. Development builds need no account or cloud service. Device sessions require neither root nor Android system modification. USB debugging grants broad device access. Authorize only Macs you trust. Apps that prohibit capture, secondary displays, or additional tasks may have limited support. [Compatibility](COMPATIBILITY.md)

The controlled beta is distributed as a notarized GitHub prerelease and uses
verified email for time-limited access. The optional Android Companion supports
pairing, phone controls, explicit sharing, and app integration. Details on
available builds, setup and the remaining pilot checks are in the release
runbook. [Beta prerelease](https://github.com/SloopWorks/DroidBridge/releases/tag/v0.2.1) · [Waitlist](https://sloopworks.com/droidally/beta/) · [Release runbook](docs/DROIDALLY_RELEASE_RUNBOOK.md)

## Use

Open DroidAlly and choose a device in the toolbar. **Phone Screen** automatically mirrors the selected Android device as soon as debugging is authorized and Android is ready. Click the live screen to use it with your mouse and keyboard. Press Tab to return to DroidAlly controls. Turn off **Mirror screen** to stop automatic mirroring and save that choice for next time. Capture pauses when you leave Phone Screen, close or minimize the window, or hide DroidAlly. **Browse Apps** opens the app catalog, and ⌘6 returns to Phone Screen.

Copy an image on the Mac, click an Android message field or editor in **Phone Screen** or a native Android app window, then press **⌘V** or choose **Edit → Paste**. In apps that accept images from the Android clipboard, the image can appear as an attachment in the current draft. Use the app's Send control when the draft is ready. If image paste asks for an update, select **Devices → Install / Update Android Companion** and try again. Android debugging authorization is enough for this action. The scrcpy fallback window supports text paste.

In **Apps**, search by name or package, select an app, and click **Launch App** (or double-click it). Launch another app the same way. Close a native window or use the session's Close button to release its display. **Restore Previous Sessions** in **Sessions** restores saved sessions for the selected device. Use **Handoff**, **Notifications** and **Devices** from the same sidebar. **Settings…** (⌘,) contains **Native AppKit** / **scrcpy fallback**, new-window defaults, reconnect and global Spotlight integration. **Device Settings** contains audio, phone-screen policy, performance and bulk app setup. **Create / Update Mac App…** creates a separate launchable wrapper under `~/Applications/DroidAlly Apps` for Finder, Dock, and Spotlight indexing.

Created Mac apps use the launcher activity's icon rendered by Android, including adaptive and vector icons. Each wrapper is a separate Mac application with its own name, icon and process. Run **Create / Update Mac App…** again to update an existing matching wrapper after installing a new DroidAlly version; quit that wrapper first. Updates preserve its launch settings and keep the previous bundle under `~/Applications/DroidAlly Apps/.DroidAlly Backups`. The main launcher's app list loads Android icons asynchronously; unavailable icons have a diagnostic tooltip.

Spotlight and Dock wrapper launches immediately show an app-branded loading window using the saved Android icon. The window restores its previous size and position and reports connection progress, then becomes the live native app window when decoded content is visible. Initial solid-black Android frames retain the loading screen; prolonged blank video gets an explanation and a **Show Android Screen** control. Wrappers launch their saved package directly without waiting for the full Android app list. Closing during loading cancels the launch; offline or denied launches retain an explanation. The fallback keeps the loading window until its client reports a video texture, and remembers its window bounds through public macOS metadata when available.

Unexpected session exits keep the wrapper's diagnostics visible instead of silently quitting. Use its retry or fallback controls to start a fresh session. Explicitly closing the session still releases its resources and ends the wrapper.

**Enable device apps in Spotlight** is on by default. Click **Add All Device Apps to Spotlight** to prepare the selected device's apps. The operation runs with bounded background work and progress; use **Cancel** to stop admission, then click Add Device Apps again to resume. **Onboarding Details** retains individual errors; apps whose Android icons cannot be extracted are reported for retry. Managed apps are available only while their device is authorized and ready. A per-user availability helper maintains their visibility even after the launcher closes; offline apps move to a private `.noindex` store, and stale results cannot start an Android session. See [APP_ONBOARDING_DESIGN.md](APP_ONBOARDING_DESIGN.md) for ownership, migration and availability behavior.

Existing managed Mac apps are repaired automatically after installing this update and opening DroidAlly. A compatibility pass updates their copied code at the original paths before a second pass removes the visible hash suffixes. Android icons, backend choices and launch settings are retained; no phone connection is needed for this maintenance. Quit running wrappers to let their updates finish. Later releases also refresh accepted wrappers’ copied runtime from the new host using these saved assets. Unique apps use `App Name.app`; only name collisions on the same device receive a readable package suffix.

**Keep phone screen off during Mac sessions** is an opt-in setting saved separately for each device (Android 15+). Select the device, enable the checkbox in **Device Settings**, and open an Android app. Use **Devices → Turn Phone Screen Off / On** for immediate control; native wrappers expose the same menu. For an SDL fallback window, use DroidAlly’s main launcher/menu. The Mac windows keep receiving video and input while only the physical Android display is off. Closing a Mac app does not turn the phone screen back on; use the explicit On action. Android 17 uses its supported display-reset/wake commands, detected at runtime. This does not unlock the phone, bypass a PIN or remove secure-content restrictions.

**Show Android system decorations** applies to new sessions on either backend. Turn it off to remove Android's virtual-display navigation/launcher surfaces when using Mac app switching. App-drawn controls remain controlled by the app. The setting does not change the phone screen or global Android settings.

Android's on-screen keyboard is hidden in Mac app windows on both backends. Type with the Mac keyboard; this also works while the phone screen is off. DroidAlly requires Android 13 or newer because the pinned runtime needs trusted virtual displays to enforce this policy. After installing an update, open the main DroidAlly app and let managed Mac apps finish updating; quit running wrappers first. For independently created unmanaged wrappers, use **Create / Update Mac App…** again to replace their copied runtime.

**Audio** in the launcher selects **Mac**, **Phone**, or **Mac + Phone**, saved per device in a separate audio settings file that older wrappers cannot overwrite. Mac is the default when an app runs. Audio is **device-wide**, shared across both rendering backends and independent Mac wrappers; it is not isolated to the selected Android app. Mac routing silences normal Android playback; Mac + Phone captures only playback Android apps permit. Phone uses the normal Android output (including attached headphones).

Audio status distinguishes connection, initialized Mac output and failure. Initialized does not guarantee a particular app is producing audible sound. Check Mac Sound output/volume and app playback; use **Retry Audio** or **Use Phone** if capture/output fails. Audio failure does not close video windows. Native wrappers expose the same choices in the **Audio** menu; SDL fallback users can use the main launcher/menu. No microphone capture or automatic switch to a different capture source occurs.

It includes its runtime tools, dedicated pinned audio client and icon helper, so the installed application does not require Homebrew or an Android SDK installation. Video diagnostics are local under `~/Library/Logs/DroidAlly`; bounded audio failure logs are under `~/Library/Application Support/DroidAlly/AudioRoutes.noindex`. See [WRAPPER_DESIGN.md](WRAPPER_DESIGN.md) for the implementation and verification boundaries.

The [0.1.1 verification report](verification/launcher-fix/REPORT.md) covers the wrapper fixes, Android icons and independent review. The focused [Pixel wrapper retest](verification/launcher-fix/PIXEL_RETEST.md) explains the one-time update for existing copied wrappers and the additional window/stop diagnostics.

The [0.1.2 onboarding verification report](verification/onboarding/REPORT.md) records bulk creation, Spotlight availability, helper recovery, performance and independent review. [Android display evidence](verification/desktop-mode/ANDROID_REVIEW.md) covers the system-decoration option on Android 15 and 17.

After a device reboot, discovery and restoration wait for Android boot completion and package services. Interrupted sessions are checked on later four-second polls. Automatic restoration permits three failed launches per outage, with at least eight seconds after each failed attempt; the session remains visible if retries pause. Closing it cancels retry. Turn the reconnect checkbox off to hold interrupted sessions without admitting new ones.

There is one Mac management app and one app catalog. Local sessions and independent launchers appear in **Sessions** with their existing owner-specific controls. **Apps → Find App…** (⌘F) searches while the main window is active; **Window → DroidAlly** (⌘L) returns from an Android window. **View** offers sidebar destinations and Toggle Sidebar. Empty, unauthorized, booting and failed-discovery states offer specific next steps. No app count is shown until a ready device’s catalog has loaded. Closing the management window leaves running Android app windows intact; Quit waits for owned session cleanup.

## Optional Android companion

Streaming works through authorized ADB without companion pairing. To add the
companion, select the authorized phone in the toolbar, open **Devices**, click
**Install / Update Android Companion**, then **Open Android Companion**. On the
phone explicitly start the connection service. Its foreground notification makes
that service visible; stopping it disconnects companion features without
implicitly stopping independent ADB video sessions.

On the phone choose **Pair a new Mac**. In **Pair Phone…** scan/import the QR or
paste the **complete pairing link**, compare the displayed Mac name and code,
and approve on the phone before the two-minute window expires. The link includes
the phone's TLS identity; a bare code or old pinless link cannot pair. Camera
access is optional: image import and full-link entry are alternatives. Treat the
QR/link as a secret and do not include it in screenshots or reports.

These features are integrated into the same DroidAlly Mac window; there is no separate Mac Companion dashboard:

- **Apps:** names/icons, search, favorites, Launch App and per-app Spotlight
  export choices. Visible catalog surfaces consume phone change hints and merge
  bounded deltas; Refresh remains a recovery action. Start bulk wrapper creation
  with **Add All Device Apps…** in Device Settings. Selection saved
  with a wrapper still pending is reported separately; use explicit Retry when
  offered. Wrapper creation does not prove Spotlight has indexed it.
- **Sessions:** live registered main/wrapper sessions, targeted Stop/Stop All,
  phone-side Open on Mac, device-wide audio and phone-screen controls. Open the
  installed main app once so the broker can register its location for phone
  launches after the main GUI quits. Updated wrappers participate independently.
- **Handoff:** deliberate text/link/file/image sharing, verified transfers and
  explicit clipboard send/copy in both directions. Phone clipboard reads require
  foreground user action. Received files need explicit Save/Open; nothing runs
  automatically. Cancel stops a transfer; inspect an uncertain result before retry.
- **Notifications:** optional Android notification access, per-Mac opt-in and app
  filters, current in-app notifications, dismissal and supported replies. Enable
  only the apps you want. An empty filter permits all otherwise allowed apps.
  Sensitive/unsupported notifications are excluded or have no Reply action.
  Denied Mac notification permission leaves the in-app list available.
- **Device Settings / Help → Diagnostics:** battery, thermal and network observations,
  explicit redacted export, and Battery (15 fps) / Balanced (30 fps) / Responsive (60 fps) frame-rate
  ceilings for **new** app windows. Existing streams keep their settings; actual
  rate depends on content, phone and host. No battery-saving guarantee is made.
- **Help → Release Information:** explicit official release metadata lookup and download link,
  including version/platform, size, SHA-256 and signing status. An unpublished
  version stays unavailable. The phone cannot install or approve software on Mac.

For Wi-Fi, open **Devices → Connect over Wi-Fi** in DroidAlly. On the same
network, turn on **Wireless debugging** in Android Developer options, choose
**Pair device with QR code**, and scan the Mac's code. Allow local network access
on the Mac if prompted. If a phone already authorizes this Mac over USB, try
**Use Connected USB Phone** with Wireless debugging enabled. Keep USB connected
until DroidAlly confirms Wi-Fi is ready. **Manual Setup** is available if the
network blocks discovery.

DroidAlly remembers paired phones and rediscovers their current Wi-Fi address
while the main Mac app is open. Keep Wireless debugging on; **Reconnect Saved
Phone** retries immediately. **Forget Saved Phone** stops DroidAlly reconnecting;
forget the Mac in Android's Wireless debugging settings to revoke debugging.
Companion QR trust is separate. Close active USB app windows before reopening
them on Wi-Fi; an address change may require reopening an app on the new connection.

## Companion quick access and saved content

The companion improvements candidate adds Material controls, a connection Quick
Settings tile, an operations tile/panel, exact-Mac pinned app shortcuts and a home
widget. Connection controls start/stop the companion service; independent ADB app
video retains its separate lifetime. The notification offers connection actions
and transfer progress. Tiles require the appropriate unlocked foreground flow
for sensitive operations; historical widget data is timestamped rather than
presented as a fresh connection guarantee. See
[Quick access](docs/companion/QUICK_ACCESS.md).

Android Share now chooses the named trusted Mac inside the share flow. Text may
be deliberately sent to the inbox or copied on Mac; valid web links can explicitly
request Open on Mac. Receiving a normal share does not automatically open it.
Two-file batches retain separate verified transfer identities and grouped status.
Verified received images offer bounded previews and received files can be shared
onward through temporary Android read grants. A saved Mac download offers Reveal
Saved File, including when its final phone confirmation needs a retry.

Saved snippets are separate from the 30-minute inbox: the user explicitly saves,
searches, pins, copies or removes them. Up to 64 snippets share a 512 KiB encrypted
journal with up to eight desktop presets. A preset binds one trusted Mac, up to
eight apps, audio and a performance profile, plus optional physical-screen off.
Each explicit run has one durable command receipt; profile confirmation precedes
audio and app launches. Partial runs preserve completed effects and require
inspection instead of automatic replay. Action receipts show observed acceptance
and completion latency, without promising app startup or frame-rate targets.
Fast commands after reconnect refresh an unavailable cached Mac phone snapshot
once before refusing; the original command deadline and ADB authorization still
apply.

SWIP and DebugDrawer are integrated into debug/development builds with explicit
in-memory opt-in, categorical events and no content upload. Production release
builds have no diagnostic collectors or inspector. Shipyard Deploy targets a
separate development application ID; provisioning/publication status is recorded
with the candidate evidence. See
[Sloopworks integration](docs/companion/SLOOPWORKS_INTEGRATION.md) and
[the acceptance map](verification/companion-improvements/REQUIREMENTS.md).

## Trust, updates and privacy

Quit old main apps, wrappers and audio hosts before upgrading. Open the new main
app and let managed wrappers update; recreate/update manual wrappers explicitly.
Old copied hosts do not participate in the new dashboard/USB–Wi-Fi ownership
protocol. See [COMPATIBILITY.md](COMPATIBILITY.md).

The candidate is **ad-hoc signed, not Developer ID signed or notarized**. An
ad-hoc helper update can lose access to its old Keychain record; DroidAlly fails
promptly instead of repeatedly prompting. Use **Forget Pairing on This Mac**,
remove the old Mac in the phone's Trusted Macs, and pair with a fresh complete
link. Saved export/profile intent is retained separately. Reinstalling the
Android app replaces its identity and requires new trust; a same-signed update
preserves its data. Preserve the Android signing identity when building updates.

Companion traffic uses certificate-pinned TLS over an exact-owned loopback ADB
forward. There is no raw LAN listener, account, hidden cloud relay, background
clipboard collection, video or PCM in this channel. Explicit Get Mac App lookup
contacts the official public GitHub release service without device/trust/content
payload. Pairing does not grant Android debugging, and Forget/Revoke does not
revoke it. To remove all access, close sessions and revoke USB/wireless debugging
separately. User-saved files and already delivered content are not erased remotely.

An expired/unknown request is not proof nothing happened: inspect the inbox,
selection or session before starting a new deliberate request. The app preserves
receipts and does not automatically replay uncertain effects. For installation,
removal and local data locations see [BUILD.md](BUILD.md); for a concise full
physical-phone check see [PIXEL_VERIFICATION.md](PIXEL_VERIFICATION.md).

### Open automatically when a device connects

In **Settings → General → Quick Access**, enable automatic opening, choose what
comes forward, and use **Use Selected Device** (or **Use Selected Device and App**)
to save the exact phone and app. Choose DroidAlly’s control window, a specific
Android app, or a live mirror of the phone’s current screen. The choice is off by
default. The saved phone must be authorized for Android debugging and ready;
DroidAlly does not unlock it.

The background availability helper can open the saved installed DroidAlly app.
Opening occurs once per connection, including an already connected phone when
DroidAlly starts. Brief Android readiness changes do not repeatedly bring windows
forward. Use **Window → Quick Access**, **Open Now**, or **⇧⌘D** while DroidAlly is
running to retry; Settings explains a shortcut conflict or unavailable device.
A current-screen mirror shares the phone’s current task and keyboard. Closing the
Mac mirror ends capture and leaves that Android task on the phone.
