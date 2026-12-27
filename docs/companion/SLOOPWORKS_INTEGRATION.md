# Android companion integration contract

The companion remains an ordinary Android app reached through exact ADB loopback
forwarding and pinned TLS. SloopWorks tooling adds local development diagnostics
and development build distribution; it never becomes a second phone control
transport, discovers untrusted Macs, or carries screen/file/clipboard content.

## Dependency order and ownership

1. SWIP owns `registry/products/droidally.yaml`,
   `schemas/droidally/companion_action_finished.v1.yaml`, and generated
   `schema-droidally` Kotlin/TypeScript. Generate with `pnpm swip schema gen`.
2. DroidAlly consumes an exact copy of that generated Kotlin contract in its
   debug source set. To compare without building, run only `prepare-sloopworks.py`
   with `--check-generated` and the [workspace arguments](#source-build-and-distribution).
   This is a consumer snapshot of generated code, not a second schema authority.
3. `CompanionDiagnostics` wires the generated product factory to SWIP core
   0.1.12, SWIP debug 0.1.1, and DebugDrawer/core+SWIP adapter 0.1.1. The debug
   Activity hosts the real Compose drawer; the production UI uses Material
   Components Views 1.13.0 and AndroidX Activity 1.11.0.
4. Shipyard Deploy's Gradle plugin 0.1.0 embeds metadata into `development` only.
   The app ID is `com.sloopworks.droidally.dev`. Release and ordinary debug use `com.sloopworks.droidally`. `.shipyard-deploy.yaml` lives beside the Android Gradle settings.
5. The Deploy CLI verifies signed APK/package/provenance and the trusted server
   before upload. Device enrollment/policy owns installation; publishing is not
   proof that a device installed it.

The SDK AARs require compileSdk37 and core-library desugaring 2.1.5; runtime
minSdk33 and targetSdk35 remain explicit app policy. AGP8.13.2 warns that its
verified compile SDK ceiling is36.1; successful build/device evidence must remain
separate from vendor toolchain support. No warning suppression is used.

## Privacy and lifecycle

Diagnostics boot OFF each process. Explicit consent in the debug-only Diagnostics
screen enables anonymous, memory-only local collection. Events have only an
operation enum, outcome enum, and integer duration 0–300000ms. No Mac/package/trust
or request identity, text, paths, URLs, filenames, screenshots, or payload enters
SWIP. The generated manifest is `delivery: local_only`, with no service endpoint,
production source, vendor, uploader, or persistent analytics queue.

SWIP anonymous mode stamps a rotating per-UTC-day `anon_` identity in memory,
with no persistent installation ID or session ID; the inspector hides identifiers.
The ring has 200 records. A host sink gates records while collection is disabled;
turning collection off first gates observation, sets mode OFF, denies consent,
and synchronously clears the ring. DebugDrawer masks records and uses a secure
window for detail reveal. Release contains only the no-op host twin and excludes
SWIP, generated source keys, drawer, inspector, and diagnostic Activity. The
Compose compiler's release compile-only runtime is not an APK runtime dependency.

The `record(operation, outcome, durationMs)` seam belongs at actual command receipt
boundaries. `requested`, `accepted`, `applied`, `failed`, `unknown` remain distinct.
Transport receipt IDs stay in the product ledger, never the analytics payload.
Unknown elapsed data is omitted by not recording; it must not become zero.

## Source build and distribution

On 2026-10-30, private package reads returned HTTP 401. The verified workaround
builds SWIP and DebugDrawer from source into an ignored, isolated Maven repository.

On a new machine, make Python 3 and Git available and export `JAVA_HOME` for
JDK 17 and `ANDROID_HOME` for an Android SDK with platform 37. Development builds
also need the Shipyard Deploy Gradle plugin in Maven Local. If missing, follow
the `shipyard-deploy/gradle-plugin` instructions for `publishToMavenLocal`.

Set the shell variable `SLOOPWORKS_WORKSPACE` to the directory containing
`debugdrawer/` and `sloopworksinstrumentationplatform/`. For a different SWIP
location, add `--swip-root` to the preparation command and pass the checkout
root containing `sdk-kmp/`, for example `--swip-root "$SLOOPWORKS_WORKSPACE/swip"`.
Run both commands from the DroidAlly repository root.

```sh
./AndroidCompanion/prepare-sloopworks.py \
  --workspace "${SLOOPWORKS_WORKSPACE:?Set the sibling checkout root}" &&
./AndroidCompanion/build.sh \
  -PsloopworksLocalMaven="$PWD/AndroidCompanion/build/sloopworks-maven" \
  :app:assembleDebug :app:assembleDevelopment :app:assembleRelease
```

Without that explicit property, pins resolve against the configured GitHub
Packages repositories. Local source artifacts and receipt are below
`AndroidCompanion/build/`. Their hashes and source revisions distinguish them from
published versions. Assembly alone does not authorize distribution. Follow the
[companion signing instructions](../../AndroidCompanion/README.md) and never
distribute an unsigned release.

`shipyard-deploy doctor --json` selects an already authenticated development
control plane, `https://shipyard-deploy-dev.patjackson52.workers.dev`. Repository
configuration does not grant trust or hold credentials. Both channel rules use
`NOTIFY`. Publication keeps the build instance UUID, provenance SHA, Git
commit and APK SHA separate.

## Evidence map

| Requirement | Authoritative evidence |
|---|---|
| Closed event fields and no private text | SWIP schema check and schema-droidally tests |
| Exact generated consumer contract | [Source preparation](#source-build-and-distribution) with `--check-generated` |
| Actual library integration | Source staging logs, resolved graph and Android compilation |
| No collectors in release | releaseRuntimeClasspath and APK DEX/manifest inspection |
| Explicit consent and clear | Debug instrumentation test + runtime diagnostics Activity |
| Development identity and signature | Deploy `inspect` and generated provenance asset |
| Development upload | Canonical Deploy publish receipt |
| Device install | Separate enrollment/install reconciliation receipt, never inferred |
| Product e2e | Dedicated emulator5580 and Mac broker feature evidence |

Physical Pixel installation and acceptance are tracked by the delivery report;
this integration's diagnostics evidence uses the dedicated emulator. Product
Atlas acceptance is a different authority and is not implied by this integration.

## Registration status (2026-11-30)

The development APK for `com.sloopworks.droidally.dev` passed Deploy inspection.
The development server refused creation of the `droidally` project with the
current publisher token. A Deploy administrator must create the project and
register the package and its inspected signer. The repository requests NOTIFY
for both channel rules. Keep the server's main-channel ceiling at NOTIFY.

See the [registration and inspection logs](../../verification/rename-2026-11-30/).
The earlier evidence below describes DroidBridge artifacts under their original
identities.

### Administrator registration

Run these commands from `AndroidCompanion` using a development APK signed with
the certificate this project will use for updates. A per-developer debug key
will accept updates only from builds signed with that same key. Supply
`SHIPYARD_DROIDALLY_ADMIN_TOKEN` in the operator's shell through the approved
credential store. The commands pass it through standard input to curl.

Set the main channel to `NOTIFY` when creating it. The CLI's `onboard --yes`
would create it with `AUTO_INSTALL_WHEN_ALLOWED` on this server version.

```bash
set -euo pipefail
: "${SHIPYARD_DROIDALLY_ADMIN_TOKEN:?Load the development administrator credential}"
deploy_url=${SHIPYARD_DROIDALLY_URL:-https://shipyard-deploy-dev.patjackson52.workers.dev}
application_id=com.sloopworks.droidally.dev
apk=app/build/outputs/apk/development/app-development.apk
inspected=$(shipyard-deploy inspect "$apk" --json)
signer=$(jq -er --arg app "$application_id" '
  select(.build.application_id == $app and .build.variant == "development")
  | .signing.cert_sha256 | select(test("^[a-f0-9]{64}$"))
' <<< "$inspected")

deploy_api() {
    printf 'header = "Authorization: Bearer %s"\n' "$SHIPYARD_DROIDALLY_ADMIN_TOKEN" |
        curl --config - -fsS --max-time 20 -H 'Content-Type: application/json' "$@"
}

deploy_api -X POST "$deploy_url/v1/projects" \
  --data '{"slug":"droidally","display_name":"DroidAlly"}'
deploy_api -X POST "$deploy_url/v1/projects/droidally/packages" \
  --data "$(jq -nc --arg app "$application_id" --arg signer "$signer" \
    '{application_id:$app,display_name:"DroidAlly Development",expected_signer_sha256:[$signer]}')"
deploy_api -X POST "$deploy_url/v1/projects/droidally/packages/$application_id/channels" \
  --data '{"name":"main","max_requested_mode":"NOTIFY"}'

deploy_api "$deploy_url/v1/projects/droidally" |
  jq -e --arg app "$application_id" --arg signer "$signer" '
    .slug == "droidally" and .status == "active" and any(.packages[];
      .application_id == $app and (.expected_signer_sha256 | index($signer) != null)
      and any(.channels[]; .name == "main" and .max_requested_mode == "NOTIFY"))
  '
```

If a create request returns HTTP 409, use the final GET to inspect the existing
project, package, or channel. Resume with the missing requests after confirming
that the registered signer and channel ceiling match the desired values.
Verify with a publisher credential authorized for `droidally` using
`shipyard-deploy status --json` and `shipyard-deploy channels list --json`.

## Current operational result (2026-10-30)

Actual source staging, generated-contract check, strict SWIP schema tests, Android
development APK assembly, and Deploy APK inspection passed. The authenticated
development service refused onboarding because project `droidbridge` does not
exist and the available publisher token cannot create projects (admin-only).
No package/channel/build was published and no device enrollment was changed.
This is an authorization gap, separate from private Maven read HTTP401; the latter
has a verified source-build path while administrative registration still requires
an authorized operator. Receipts are in
`verification/companion-improvements/integrations/`.

The latest development artifact was rebuilt with all 41 tasks executed from the
current final Android source/config inputs, checked stable across assembly, and
copied outside the build directory to
`dist/companion-improvements/DroidBridge-Companion-Development.apk`. Its SHA-256
is `d73d3754dcd91b0c15715c0c2599bc9e9600e3bdcaf904929ad93163aa276f6e`;
Deploy inspection and independent APK v2 signature verification pass. The exact
build UUID, canonical provenance digest, source hashes and existing development
signer certificate are recorded in `development-final-*` evidence, with stable
source inputs in `development-current-source-inputs.json`. The development test
build regenerated metadata, superseding the earlier `a1721e55...` candidate.
The final copied APK and separate `.dev.test` APK were installed on emulator5580;
both diagnostics tests pass in 2.056 seconds against these exact installed hashes.
Release product and test APKs remain `b6277fb9...` and `b1aee0e0...`, with no release
data operations. Neither companion service ran; the development process was
stopped after screenshots were collected. Nothing was published, no credentials
changed and the missing project was not provisioned. The last read-only doctor
check passes and project status is HTTP404.

Dedicated emulator5580 runtime verification passed both diagnostics tests: explicit
consent admits the generated bounded event, anonymous session ID stays absent,
disabling collection synchronously clears the ring, and new disabled calls stay
absent. The second test waits for rendered Compose accessibility nodes and uses
actual injected touches to open the library bubble and SWIP inspector. Screenshots
were visually inspected. Runtime verification found and fixed the debug host's
edge-to-edge system-navigation overlap with `safeDrawingPadding`; the final bubble
is fully touchable above navigation. The separate `.dev` test provider now binds
its authority to the resolved test application ID, preserving the existing
release test installation while permitting side-by-side diagnostics.

Share-onward acceptance additionally uses a separate ordinary fixture UID:
actual product touch opens Android Sharesheet, the selected receiver confirms
its temporary URI grant and exact PNG byte count/SHA, and a direct ungranted URI
read refuses with SecurityException. The fixture is test-only and excluded from
both production APK and Mac package. Final proof and artifact bindings are in
`verification/companion-improvements/integrations/share-onward*`.
