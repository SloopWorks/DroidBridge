# ADR-001 — DroidAlly product identity

Accepted on November 30, 2026.

DroidAlly is the public beta name. The macOS launcher bundle ID and Android
release application ID are both `com.sloopworks.droidally`. Android development
uses `com.sloopworks.droidally.dev`. macOS helper, player and wrapper identities
use separate suffixes under the same namespace. The package, executables, APK,
DMG, installer metadata, pairing links and development tooling use DroidAlly.

Existing DroidBridge installations belong to a different app identity on both
platforms. Android installs DroidAlly separately and gives it fresh app storage
and a new Keystore identity. macOS also starts with fresh settings, local
network permission and Keychain trust. Users who tested DroidBridge should
stop its companion service, quit its Mac launcher and wrappers, and pair
DroidAlly from scratch. Recreate generated app launchers from DroidAlly and
reapply preferences explicitly. See [the setup and removal guide](../../BUILD.md).

Copying old trust, queued commands or wrapper ownership into the new namespace
would let the new app assume authority granted to a different application.
The beta uses separate ownership and keeps the old installation available to
export user files and retire its trust through its own controls.

The Android signer still comes from the existing owner-local signing
configuration. The signing credential path and the dedicated QA AVD
`DroidBridge_API35` identify preexisting local resources. Historical receipts
retain the identities and bytes they tested.

The published Git repository currently remains `SloopWorks/DroidBridge`.
Support and release discovery use that existing repository and expect
DroidAlly asset names. A future repository move must update the pinned
producer and both consumer URL policies together.

Shipyard Deploy configuration targets the `droidally` project with `NOTIFY`
channel rules. See [administrator registration](../companion/SLOOPWORKS_INTEGRATION.md#administrator-registration)
for the development server setup. Android diagnostics use SWIP's local-only
`droidally` source. The opt-in desktop aggregate contract uses
`/v1/droidally/usage` with the same counters and consent semantics. Default
desktop builds ship with remote usage delivery disabled.
