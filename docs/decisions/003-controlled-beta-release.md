# ADR-003 — Installation-bound access for the DroidAlly beta

Accepted for the beta design on December 1, 2026.

## Context

DroidAlly runs Android sessions locally. A tester needs offline use during a short outage, an easy way to replace a Mac, and a known end date. The beta needs a cohort cap and a way to withdraw access. Manually issued keys add support work, and access enforced only on the download page can be lost as soon as someone shares the installer. A permanent local license would also outlive the cohort.

## Decision

Distribute Developer ID signed and notarized macOS builds through versioned GitHub Releases. Bind the macOS app and the matching Android Companion to an exact source commit and check the finalized release manifest and installer hashes. Apple’s signatures and tickets establish installer trust. The access service controls use of the installed beta.

Use verified email and a Cloudflare Worker backed by a dedicated D1 database for timed beta access. The public waitlist records interest separately. The access authority enforces the cohort cap and one active Mac per verified account in the seat transaction. Verified-email recovery retires the old seat only after the replacement Mac proves ownership of its installation key. Each account can replace a Mac once per rolling 24 hours.

The Mac’s signed broker owns a P-256 installation key in the login Keychain and checks a lease before admitting controlled activity. The Worker signs leases with Ed25519, and the package pins the permitted verification keys. A lease binds to the installation, beta channel, minimum build, and entitlement revision. Activation and renewal require proof of the installation key. The broker verifies signature, expiry, and clock and revision state before reusing a lease.

An active Mac is eligible to refresh after 24 hours, or sooner if the lease expires first. Cached access lasts until the earlier of seven days from issue or the cohort cutoff. A signed revocation blocks new work on receipt. An offline Mac reaches the same limit at its signed expiry. The launcher closes its own sessions when access is lost and preserves recovery intent.

## Consequences

A copied installer or lease alone confers no beta use on another installation. A person who can patch the client or restore local state can bypass some local enforcement. The server still controls genuine grants, renewals, and revocation, and the official macOS signing identity distinguishes the distributed package from modified copies. Earlier ungated development builds carry their own behavior.

Android pairing remains the authorization for local device communication. Beta activation applies to the signed Mac. Paid checkout, refunds, and paid entitlements need their own verified rollout and terms.

[Release runbook](../DROIDALLY_RELEASE_RUNBOOK.md) · [Access contract](https://github.com/SloopWorks/sloopworks/blob/main/web/DROIDALLY-BETA-ACCESS.md)
