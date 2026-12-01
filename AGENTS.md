# DroidAlly agent guide

The architecture and ownership contracts live in ARCHITECTURE.md. Preserve concurrent changes and coordinate API changes. Source modules are Core (discovery/process), Streaming (scrcpy/native transport), and DroidAlly (AppKit UI). Android applications execute on Android. Native means actual decoded video inside an AppKit NSView; an empty window or screenshot stream does not qualify.

Use argument arrays, validate package names and serials, keep I/O off MainActor, fence late session callbacks, and clean up exact owned forwards/processes/displays. Never kill a shared ADB server or unrelated emulator. Dedicated test AVD is DroidBridge_API35 on port 5580. User's emulator-5554 must remain untouched.

Pin client/server protocol to scrcpy 5.0.1. Test with actual emulator and deterministic test app. Record executed commands and outputs under verification/. Do not mark acceptance passed on compilation or assertions alone. Physical Pixel 10 Pro verification is deferred to the owner.

Build with `swift build` and run unit tests with `swift test`. Package releases with `scripts/package.sh`. Follow the [DroidAlly release runbook](docs/DROIDALLY_RELEASE_RUNBOOK.md) for signing, publishing, and pilot verification. Independent QA may reject milestones until executable evidence exists. Copy the final artifact outside the build directory and run it there. No push, public upload, production actions, or notarization claims without authorization and credentials.

Local release signing: Developer ID Application for SloopWorks LLC, team
`2XAXFD3872`, identity SHA-1 `46853838A1DD06FC62F7C4473FF727C39FF46C3E` is
installed in the login Keychain. The public certificate and local signing notes
are under `/Users/patrick/Library/Application Support/DroidBridge/ReleaseSigning/`
(`developer-id-application-2026-11-03.cer`, `README.txt`). Keep private material
outside Git, chat, and verification logs. The local folder holds operating notes
and the public certificate. Verify signing with a real signed package and use
the `DroidAlly-notary` Keychain profile for Apple submission. For each release,
verify Apple's accepted app and disk image receipts and the final stapled copies.
