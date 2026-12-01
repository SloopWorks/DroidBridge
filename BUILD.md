# Build and install

## Toolchain

Development host: Apple Silicon, macOS 26.2, Xcode 26.2, Swift 6.2.3. The Swift source targets macOS 13+, but the bundled Homebrew runtime binaries require macOS 26; the packaged release is for Apple Silicon/macOS 26. Source builds targeting older macOS need compatible scrcpy runtime libraries.

Pinned Android streaming protocol: **scrcpy 5.0.1**, client and server together. ADB tested: 37.0.0. Android emulator: dedicated API 35 arm64. See `verification/environment/` for actual host records.

```sh
brew install scrcpy meson ninja pkg-config cmake protobuf brotli lz4 zstd libusb
scripts/build-adb-runtime.sh
scripts/build-audio-client.sh
scripts/build-icon-helper.sh
swift test
DROIDALLY_VERSION=0.2.0 DROIDALLY_BUILD_NUMBER=10 scripts/package.sh
```

Build numbers identify a cohort; increment the example for a new release candidate.
The [Package check workflow](.github/workflows/package-check.yml) runs Swift,
Android and release-fixture tests on a clean Apple silicon runner, then
assembles and verifies the ad-hoc QA archives with usage delivery off.
The workflow verifies its archives on the runner and leaves distribution to
the separate Developer ID release process.

The packaging script builds and signs the Android release with the persistent local signing identity or verifies an explicit `DROIDALLY_COMPANION_APK`. It builds the Swift app, DEX icon helper, pinned ADB runtime, and both scrcpy host clients. It copies the pinned upstream server JAR and relocates dynamic libraries in private staging before signing and assembling the DMG and ZIP. Packaging requires Android SDK platform 35, build-tools 35.0.0 and JDK 17. Building the public companion from source also requires SDK platform 36 and uses the checked-in Gradle wrapper. The internal diagnostics variant uses SDK platform 37. The installed bundle includes its runtime tools.

For local QA, point `DROIDALLY_OUTPUT_DIR` at a fresh or empty directory to
get `DroidAlly.app`, the DMG and ZIP, checksums, and evidence together in that
directory. Complete development cohorts can be rebuilt in place as one atomic
exchange. The command prints the location of the retained previous cohort. An
output directory with pre-existing files outside a managed development cohort
keeps those files and gets the new development build under
`adhoc/<version>-<build>/`. Use the exact app path printed by the command.

The nested fallback Player owns a bounded, hash-inventoried copy of its transitive libraries in `Player.app/Contents/lib`. Packaging verifies the Player independently and every Mach-O signature before publishing the bundle; an outer `codesign --deep` result alone is insufficient. `scripts/verify-package.py <app> --signatures-only` repeats these checks without executing bundled code.

Packaging preserves the caller's Python 3 interpreter ahead of Homebrew tools and checks its required standard-library imports before building. Use a working Python installation with `plistlib`/XML support; a broken Homebrew Python must not silently replace the caller's interpreter.

For an update, quit the old DroidAlly main application before replacing it. Open the new main app once to repair existing managed app names automatically, even with the phone disconnected. Running wrappers wait until they quit; do not run old and new main app versions concurrently during migration. Progress and retry errors appear in the onboarding area and Onboarding Details.

Install by dragging `DroidAlly.app` from the DMG to `/Applications` or `~/Applications`. Launch it, refresh devices, select an authorized Android device or emulator, choose a backend, and launch an app. USB authorization is an Android security prompt and must be accepted on the device.

## Signing

The current candidate is locally ad-hoc signed. No Developer ID signature or notarization was used or is claimed. A valid development/distribution identity is not itself a Developer ID/notarization credential. Gatekeeper behavior for downloaded ad-hoc builds may require Finder's Open or Privacy & Security approval. Do not disable Gatekeeper globally.

## Developer ID release packaging

The default `scripts/package.sh` produces an ad-hoc development artifact. The
public signing lane requires an installed Developer ID Application identity and
a working notarization credential stored with `notarytool store-credentials` in
the local Keychain. Keep credentials and private signing keys outside Git.

```sh
export DROIDALLY_SIGNING_MODE=developer-id
export DROIDALLY_SIGNING_IDENTITY='<40-character identity SHA-1 fingerprint>'
export DROIDALLY_DEVELOPMENT_TEAM=2XAXFD3872
export DROIDALLY_NOTARY_PROFILE='<local Keychain profile name>'
export DROIDALLY_VERSION=0.2.0
export DROIDALLY_BUILD_NUMBER='<positive build number>'
export DROIDALLY_COMPANION_APK='/absolute/path/to/approved-companion.apk'
export DROIDALLY_ANDROID_RELEASE_VERSION_CODE='<approved Android versionCode>'
export DROIDALLY_ANDROID_RELEASE_CERT_SHA256='<approved production signing certificate SHA-256>'
export DROIDALLY_ANDROID_RELEASE_APK_SHA256='<approved APK SHA-256>'
export DROIDALLY_CORRESPONDING_SOURCES='/absolute/path/to/verified-runtime-sources'
scripts/package.sh
```

Before building, the script signs and verifies a temporary executable using the
selected Developer ID key, then checks access to Apple’s submission history. If
the probe times out, unlock the login Keychain and authorize codesign to use that
key before retrying. The probe uses a local signature without a secure timestamp.
The release signs nested code with hardened runtime and a secure timestamp,
notarizes and staples the app and DMG, and checks Gatekeeper.
The release manifest requires committed source inputs. Commit the reviewed
candidate before running this lane; verification records may remain untracked.
The app embeds the frozen source commit before signing. Packaging refuses a
changed source tree or revision, and release metadata/source archives must match
that signed identity.
Use the previously approved Android signing certificate for upgrade continuity
and the approved hash for the exact APK selected for this Mac release.
Packaging checks the APK signature, production package name, versionCode and
release build type on the same bytes it embeds. The public lane requires this
input explicitly. The local signing helper is used only by the development lane.

Successful local checks publish one immutable candidate at
`dist/developer-id/<version>-<build>/`. `DROIDALLY_OUTPUT_DIR` changes the local
parent directory. Choose a new build number for a new signed candidate. The app,
DMG, ZIP, standalone companion APK, corresponding-source archive, manifest,
checksums and verification evidence appear together. The manifest binds the
read-only mounted DMG and the extracted ZIP to the exact app bundle and verifies
their signatures and stapled tickets. Use the versioned directory when reviewing
or publishing assets. The packaging command performs local publication only.

The release lane clones the source-built ADB cohort before signing it and updates
its hashes and provenance. Use the exact `adb` parent directory recorded in
`release-evidence-<version>-<build>/package-inputs.json` as `--adb-runtime` when
packaging corresponding source. Preserve that directory until source delivery is
verified. The original development ADB cohort remains independently usable.

Retain `release-evidence-*`, `release-manifest.json` and `SHA256SUMS` with the
candidate. Once the signed app and corresponding source are staged, the
packager prints a resume command. If notarization or local verification
is interrupted, keep that stage and rerun from the same source checkout with
the same signing identity and a working notary profile.

To prepare while the notary profile is pending, use the same release inputs
and run `scripts/package.sh --prepare-signed` with `DROIDALLY_NOTARY_PROFILE`
unset. The Developer ID key and secure timestamp service are still required.
The command retains the verified signed
app, the exact app upload ZIP, the companion APK and matching corresponding
source in a private staging directory. It produces no delivery installer or
public release manifest. Keep the stage in its original checkout.

```sh
export DROIDALLY_NOTARY_PROFILE='<working local Keychain profile name>'
scripts/package.sh --resume "/absolute/path/to/.build/droidally-package.…"
```

The resume command reuses the exact submitted archive and its saved ID.
It staples the accepted app and disk image, verifies the final artifacts, and
publishes locally to the original output directory. Installed runtime and
clean-Mac acceptance use the final copied package.

If the upload ended before its submission ID was recorded, keep the original
private stage. Use Apple’s notarization history and the retained upload log to
identify the accepted submission UUID. Recover the app ZIP with `app` or the
disk image with `dmg`.

```sh
scripts/package.sh --resume "/absolute/path/to/retained/stage" \
  --recover-submission app "<accepted-submission-uuid>"
```

Recovery checks the UUID, acceptance status and SHA-256 in Apple’s log against
the retained upload. It records the verified ID and exits. Then run the normal
`--resume` command to continue the candidate. If Apple is still processing the
upload, wait for its result. Preserve the original upload and journal if the
UUID or digest differs.
[Apple notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)

## Moving from DroidBridge development builds

DroidAlly installs alongside DroidBridge with a new Mac app identity and
Android package. It starts with its own settings, permissions and pairing.

1. Open the old apps while their pairing still works. In Handoff on the Mac and
   Sharing on Android, save any received files you want to keep to a folder
   outside the app's private storage. Copy received text and saved Android
   snippets into a document in another app. Files already saved outside the
   apps stay at their original destinations.
2. Stop the DroidBridge connection service on Android before starting the new
   one. Quit DroidBridge, its generated Mac app launchers and its audio hosts.
   To stop the old Mac helpers for this login, run these commands in Terminal.

   ```sh
   launchctl bootout "gui/$(id -u)/dev.droidbridge.companion.broker"
   launchctl bootout "gui/$(id -u)/app.droidbridge.availability"
   ```

   If a job is absent, there is nothing to unload. Investigate other errors
   before continuing. Keep the old apps and their data until you have checked
   DroidAlly.
3. Install DroidAlly on both devices. In DroidAlly on Android, start the
   connection service and choose **Pair a new Mac**. On the Mac, open
   **Devices → Pair Companion** and approve the matching request on Android.
   Check that both apps show the connection. Restore your settings manually,
   review sharing and notification permissions, and recreate the Mac app
   launchers you still use. Private inbox items, snippets, session history,
   launcher selections and saved trust remain with the old installation.
4. When you are ready to retire DroidBridge, use **Forget Pairing on This Mac**
   in the old Mac app and remove its trust in the old Android app's **Trusted
   Macs**. Revocation can remove inbox items and staged transfers associated
   with that trust. Quit the old app again and follow its uninstall guide to
   remove its exact jobs and files. Keep a shared ADB server running.

## Uninstall

First use **Devices → Forget Pairing on This Mac** in the main window for
each saved phone, then remove this Mac from the phone's Trusted Macs. Stop the
phone connection service. Quit DroidAlly, all wrappers and audio hosts. The
broker can outlive the GUI, so unload **both** owned per-user services before
removing shared data:

```sh
launchctl bootout "gui/$(id -u)/com.sloopworks.droidally.broker"
launchctl bootout "gui/$(id -u)/com.sloopworks.droidally.availability"
rm "$HOME/Library/LaunchAgents/com.sloopworks.droidally.broker.plist"
rm "$HOME/Library/LaunchAgents/com.sloopworks.droidally.availability.plist"
```

Ignore an absent job/plist; investigate any other failure before deleting its
runtime. These are production labels. QA scopes have distinct labels/storage and
must remove only their own jobs. Do not stop a shared ADB server.

Remove the host application and generated wrappers under
`~/Applications/DroidAlly Apps`. Back up wrappers/settings you want to keep.
Removing `~/Library/Application Support/DroidAlly` deletes inactive managed
apps, helper/broker runtime generations, shared settings, companion staging and
saved intent/recovery data. Remove `~/Library/Logs/DroidAlly` for video logs.
User-saved files outside these locations remain. Pairing credentials should have
been removed by Forget before deleting support data.

Optionally uninstall the Android companion through Android App info. Other
Android applications remain installed. Forget/Revoke and uninstall do not revoke
USB/wireless debugging access: remove those authorizations separately in Android
developer settings if no longer wanted. Retain SDK/ADB tools used by other apps.

The helper retains at most eight immutable runtime generations. Upgrades preserve the configured generation, live process leases and unknown/in-use files. Verified unused generations can retire through a recoverable journal; interrupted copies and deletions are resumed only after their exact file identities are checked. A capacity refusal remains visible when safe reclamation cannot make room. Keep the helper store for automatic retry rather than deleting generations manually. Availability logs rotate with a 1 MiB current file and one previous file.

## Dependencies and redistribution

See [THIRD_PARTY.md](THIRD_PARTY.md). The release includes GPL-enabled FFmpeg libraries used by the separate upstream scrcpy executable. This local artifact is not a notarized public release. Public redistribution requires preserving notices and fulfilling corresponding-source obligations for every bundled library; do not describe a set of download links alone as complete GPL compliance.

Both host clients build from scrcpy commit
`a60891aea193d92e7e5c3942700eca63f9d19a5f`. The fallback Player uses
`scripts/patches/fallback-wheel-position.patch` to use the pointer coordinates
recorded with the wheel event. The server JAR remains pinned to the upstream
5.0.1 release. Use `scripts/build-scrcpy-client.sh fallback <output-directory>`
to build or inspect the client from the checkout. `SCRCPY_PATH` is a local
development override. The Developer ID lane builds the tracked fallback.

The separate audio client uses `scripts/patches/audio-output-ready.patch` for
positive output readiness and supervised transport cleanup. Run
`scripts/build-audio-client.sh` to build it into `.build/audio-client`.
Developer overrides use `DROIDALLY_AUDIO_CLIENT`. Installed applications use
the bundled tools.

For an offline fallback rebuild from the corresponding-source archive, run
these commands from its `DroidAlly/` directory after preparing the enclosed
runtime dependencies with their recorded recipes.

```sh
fallback_build=$(mktemp -d "${TMPDIR:-/tmp}/droidally-fallback.XXXXXX")
fallback_patch="$PWD/scripts/patches/fallback-wheel-position.patch"
tar -xf ../scrcpy-5.0.1.tar -C "$fallback_build"
(cd "$fallback_build/scrcpy-5.0.1" && /usr/bin/patch -p1 -F 0 < "$fallback_patch")
export PATH="/opt/homebrew/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=26.0
meson setup "$fallback_build/build" "$fallback_build/scrcpy-5.0.1" \
    --buildtype=release -Dcompile_server=false -Dusb=true
meson compile -C "$fallback_build/build"
```

The result is `$fallback_build/build/app/scrcpy`. The packaged fallback receipt
at `Contents/Resources/licenses/scrcpy-host-build/build-provenance.json` binds
the upstream commit, tracked recipe and patch, the compiled client before
relocation, and the signed standalone and nested Player binaries. The source
archive records the identical receipt and its hash in `BUILD_IDENTITIES.json`.


## Companion service and release source

The companion broker is an independent per-user LaunchAgent. See the ordered
uninstall procedure above; quitting the GUI alone does not remove its service or
trust. Upgrade/re-pair behavior is described below.

The source ADB recipe pins four archives and builds protobuf/Abseil statically
while retaining dynamic libusb. Its patches include protection for an existing
ADB server when the client sees an incompatible protocol. It emits
`.build/adb-runtime/adb-runtime.json`, notices, source inputs and
BUILD_PROVENANCE.json. Packaging verifies each signed binary and exact relative
load closure, copies those bytes unchanged and verifies them again. The installed
application and private background services need no Homebrew paths. Packaging
selects a build cache for its current recipe and patches. An `ADB_PATH` override
must point to a runtime built with that recipe.

For public source delivery, collect the exact installed Homebrew recipes and
sources with `scripts/collect-corresponding-source.py --runtime <packaged Runtime>`.
The Developer ID lane reads `DROIDALLY_CORRESPONDING_SOURCES` or the default
`.build/corresponding-source`, builds the matching source archive and checks it
against the signed app and committed recipes before notarization. When running
installer verification separately, pass the exact `--app`, `--dmg` and `--zip`
to `scripts/create-release-manifest.py`. Independent distribution and license
review remain required.

### Build the Android companion separately

```sh
AndroidCompanion/build.sh :app:testDebugUnitTest :app:assembleDebug
DROIDALLY_ANDROID_SIGNING="$(AndroidCompanion/prepare-local-signing.py)" \
  AndroidCompanion/build.sh :app:assembleRelease
```

The installable release is
`AndroidCompanion/app/build/outputs/apk/release/app-release.apk`. Packaging can
instead accept an already verified signed APK via `DROIDALLY_COMPANION_APK`;
it checks that signature and records the exact bytes. The private local Android
signing material lives outside Git under
`~/Library/Application Support/DroidBridge/AndroidSigning`. Back it up securely:
another signer cannot update the existing app in place. Never publish the key or
signing properties. Unsigned APK output is not an installable release.

After installation use **Devices → Install / Update Android
Companion** through an authorized device. Start the phone service explicitly and
pair separately. Android 13+ is required. See `AndroidCompanion/README.md` and
`docs/companion/BOUNDARY_CONTRACT.md` for build/protocol details.

### Update and removal details

Before an update quit every old main app, copied wrapper and audio host. Replace
the installed app, open it once, and allow managed maintenance to finish. Update
manual wrappers with Create / Update Mac App. A new ad-hoc broker can be refused
by an old Keychain ACL: the app reports that promptly. Forget local pairing,
remove its phone Trusted Mac entry, and approve a fresh QR/full-link pairing.
Export/profile settings are retained separately; do not delete the support folder
to repair credentials. Same-signed Android updates preserve installation identity;
uninstall/data-clear replaces identity and requires pairing again.

To fully remove the companion, first Forget each phone from Mac Connection and
remove the Mac from each phone's Trusted Macs. Stop the phone service. The broker
may remain alive after quitting the GUI; unload its exact job as described above
before deleting support files. Remove the Android companion through Android App
info if desired. This does not remove other Android apps, saved received files,
USB authorizations or wireless-debugging pairings. Revoke those debugging grants
separately if access is no longer wanted. Do not kill the shared ADB server or
manually prune runtime generations.

For a public release, publish only the exact reviewed artifact and source cohort,
including its manifest and checksums. The delivery controls look for the manifest
of the latest official release, then validate its canonical version and installer
URL. A missing public asset is shown as unavailable.
Validate the actual unauthenticated HTTPS download and a fresh installed copy
before marking delivery accepted. Current publication/install status belongs to
`verification/companion/RELEASE_CANDIDATE.json`, not this build recipe.
