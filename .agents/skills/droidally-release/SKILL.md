---
name: droidally-release
description: Prepare or review a DroidAlly macOS release, resume notarization, verify published installers or evaluate an installed pilot. Covers the Android Companion bundled with the Mac app.
---

# DroidAlly release

Start with [the project rules](../../../AGENTS.md), [the release runbook](../../../docs/DROIDALLY_RELEASE_RUNBOOK.md) and [open acceptance items](../../../KNOWN_ISSUES.md). Use the runbook from the reviewed revision. This skill grants no approval to sign, submit, publish or change production.

1. Match the clean commit, Mac version and build to the intended release. Check the Companion application ID, version, signer, APK digest and corresponding source. Keep [Companion development distribution](../../../AndroidCompanion/AGENTS.md) separate from the bundled release.
2. For an authorized notarization retry, resume the original private stage. Match the original upload digest to Apple's accepted submission before recovering a lost response. Check the app and disk image separately. Preserve the stage if either match is missing.
3. Verify both staples, nested signatures and checksums. Compare the mounted disk image and extracted archive with the approved app. Run the distribution checks on a fresh copy outside the build directory.
4. Before authorized publication, verify the version tag points to the exact reviewed commit. Keep each release immutable. Verify all six published assets by anonymous download before changing installer links or the release manifest pointer.
5. Follow the installed pilot in the runbook. Native acceptance needs real decoded Android video in AppKit. Record the revision, executed checks, sanitized results, missing evidence and next approval. Keep credentials, private staging data and submission records out of public output.
