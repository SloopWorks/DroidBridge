# Original desktop input verification applications

These test-only APKs provide two independent packages, readable editable echoes,
tap/key counters, actual drag and scrolling targets, explicit clipboard sentinels
and an optional 60 Hz changing view. Their normal IME behavior stays enabled so
the host must enforce its virtual-display keyboard policy. Activity recreation
preserves text and counters. They request no permissions and have no network
client. The `DroidAllyInput` log tag records display identity and pointer results
without recording typed text or clipboard contents.

Build with `python3 scripts/build-desktop-input-fixture.py`. This builds only;
installation requires an explicit handoff of the owned emulator. Outputs under
`.build/desktop-input-fixture/` include:

- `InputAlpha-v1.apk`: `com.sloopworks.droidally.inputalpha`, blue icon.
- `InputAlpha-v2.apk`: same package/signature, changed label and green icon for
  real catalog-delta and wrapper-update checks.
- `InputBeta-v1.apk`: `com.sloopworks.droidally.inputbeta`, red icon.

Pass `--preview` to also build `PreviewReady-v1.apk`. It uses the separate
package `com.sloopworks.droidally.readinesspreview920` and the fixed Android label
`DroidAlly Preview Fixture` for artifact-specific launcher verification.

Use actual Mac window activation and typing to enter different strings into
Alpha and Beta, then inspect each visible echo and tap count. Below each Tap
button, a pressed drag of at least 24 Android dp updates the left panel's count
and direction. Wheel input over the separate right list shifts the numbered rows
and increments its wheel count when the scroll offset changes. Scroll the page
outside the list to see the clipboard and motion controls in a smaller window.
Clicking Copy or Read is required for each clipboard operation. The motion view
reports Android's Choreographer count. Use Mac video receipts to measure the Mac
decoder's frame rate or verify the encoder ceiling.

See the [two-window hardware pointer procedure](../../verification/rename-port/performance/pointer-fallback-runbook.md)
for display scoping, expected results, and bounded Android receipts.

Never distribute these fixtures as part of the product. Their local debug key is
only a disposable verification identity. The source and artwork are original.
