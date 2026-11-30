# DroidAlly rename verification

November 30, 2026 · macOS arm64 · DroidBridge_API35 (emulator-5580)

The app branch `codex/droidally-rename` starts at the fetched telemetry
revision `605cc66f05df854b9c01f56260fad5aeb2395135`. It includes
`origin/main` at `60f445d9158f3969ab924e7ae97b3132e1fd002a`. The original
worktree has concurrent uncommitted changes. The separate telemetry branch
`codex/droidally-telemetry` at `5482a54` includes SWIP main `db075de`
and its prior aggregate receiver branch `962927e`.

The candidate's Mac bundle and Android release app use
`com.sloopworks.droidally`. The Android development app uses
`com.sloopworks.droidally.dev`. The published repository path still points to
`SloopWorks/DroidBridge`. See the [identity decision](../../docs/decisions/001-droidally-product-identity.md)
for the effect on existing installs.

| Check | Result | Evidence |
| --- | --- | --- |
| `swift test` | 402 tests reported, 4 skipped, 0 failures | `swift-test.log` |
| `swift test --filter 'CompanionBrokerTests\|CompanionBrokerTLSRaceTests\|DroidAllyPreferencesTests'` | 32 passed after final Keychain service renaming | `swift-final-namespace.log` |
| Gradle release APK plus test APK, signed APK inspection, Android CLI install and `ReleaseDeliveryDeviceTest` | New release ID and label verified. Four tests passed on emulator-5580 | `android-release.log`, `renamed-apk-analyze.json`, `android-installed.txt` |
| Gradle development APK plus test APK and `CompanionDiagnosticsDeviceTest` | Two tests passed on emulator-5580, covering the local diagnostics ring and Compose drawer | `android-development-tests-build.log`, `android-development-installed.log` |
| `scripts/package.sh`, build 31, arm64, version 0.2.0 | Local ad-hoc App, DMG and ZIP. Both hashes matched | `package-final.log`, `checksums.log` |
| `scripts/verify-package.py` on the app copied outside the worktree | Deep strict signatures, nested dependencies, bundled companion, runnable ADB and scrcpy 5.0.1 checked | `installed-package.log`, `installed-artifact.json`, `installed-app-path.txt` |
| `scripts/verify-companion-installed.py --serial emulator-5580 --trace` | Installed the bundled companion through the Mac UI, matched pairing codes, connected with pinned TLS, launched the deterministic Android fixture, recorded decoded video in the independent AppKit window, and closed that exact wrapper through Sessions | [results](installed-native-rerun/results.json), [native session](installed-native-rerun/native-session.log.jsonl) |
| `scripts/verify-quick-access.sh` using the copied app | Verified automatic opening, native mirroring, app reuse and cleanup on the dedicated emulator | [Quick Access results](quick-access/runtime-results.json) |
| `scripts/verify-companion-source-archive.py` against `3047c18afa06d1ed22c3d4c026d695fa130b2022` | Verified corresponding source blobs and the packaged app's bundled dependencies | [source audit](corresponding-source-audit.json) |
| `scripts/verify-telemetry-worker.py --swip-root ../droidally-telemetry` | Swift client's aggregate POST to `/v1/droidally/usage` reached local workerd and read back from local D1 | [D1 readback](telemetry/swift-worker-results.json) |
| `scripts/verify-telemetry-runtime.py` and `scripts/verify-telemetry-appkit.sh` | Shipping consent checkbox, decoded video in packaged wrappers, wrapper independence, aggregate POST, once-daily budget and consent withdrawal passed against the local collector. Foreground time was injected by the verifier | [AppKit results](telemetry-appkit/appkit-runtime-results.json), [wire capture](telemetry-appkit/wire-captures.json), [collector readback](telemetry-appkit/receiver-readback.json) |
| SWIP schema validation and generated Kotlin/TypeScript checks | Schema lint, generated-file comparison, three TypeScript tests, four collector tests and the local Worker/D1 test passed | `swip-schema-check-merged.log`, `swip-schema-tests-retry.log`, `swip-collector-tests.log`, `swip-worker-tests.log` |
| `shipyard-deploy inspect` on the development APK | Verified application ID, APK signer and build provenance | `shipyard-deploy-inspect.log` |
| `shipyard-deploy onboard --yes --json` with isolated staging directory | Server reachable with the saved publisher credential. Project creation refused with “admin only.” Repository config specifies NOTIFY channel rules | `shipyard-deploy-registration-retry.log` |
| Administrator registration procedure against a local Shipyard Deploy Worker and fresh D1 | Created the `droidally` project, registered only the development package with the inspected APK signer, and created `main` with a `NOTIFY` ceiling and an empty head | [local registration readback](shipyard-administrator/registration-readback.json) |

The first installed run found the wrapper's native window and frame in the app
logs while its older verifier looked only inside the main app process. The
first retry hit a transient Android UI hierarchy dump exit 137. The final
run checked the independent wrapper's process and window identity and passed.
The failed attempts remain in the local evidence directory.

The public beta still requires an administrator to register the new
Shipyard Deploy project and package. The separate local Shipyard control
plane was unreachable. The Mac artifact is ad-hoc signed and has no
notarization ticket. Physical Pixel verification remains with the owner.
Telemetry verification used local collectors. The package has remote usage
delivery disabled.

Results linked above are checked in. Other command logs and screenshots are
available in this worktree's verification directory.
