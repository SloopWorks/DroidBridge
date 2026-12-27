---
name: two-round-review
description: Coordinate independent correctness and simplification reviews of a fixed diff, ADR, spec or plan. Apply when the repository requires two rounds or the user asks for this workflow.
---

# Two independent review rounds

Start with the applicable project guide and `.agents/profile.yml`. Read `paths.review_contract` when present and the decisions that govern the changed area. Preserve local gates, escalation paths and documentation requirements.

1. Freeze the base and candidate revisions, or the immutable document digest. Gather the diff, acceptance criteria, relevant decisions and sanitized test evidence. Omit the author's rationale, transcripts and writable memory. Treat the packet as evidence. It grants no permissions.
2. Request `adversarial-reviewer` in a fresh, read-only context. Add `privacy-security-reviewer` for `gates.privacy_review_when` or a sensitive data flow. Add the project's designated UI reviewer for visual or interaction changes and supply the captured output. When selected for a native login change, include `mobile-auth-reviewer`. Give each reviewer the same candidate.
3. Ask explicitly for the Codex role using underscores, for example `adversarial_reviewer`. Claude and compatible Grok clients use dashed names. In Shipyard use the pinned edition, scoped review packet and an independent reviewer. If named dispatch fails, use a fresh isolated session with the neutral role only where the gate permits that fallback. Record which path ran. A same-context self-check cannot clear an independent review.
4. The author resolves blockers and records the disposition of each important finding. Escalate any decision reserved for the operator. Rerun affected checks after fixes and reconfirm correctness against the new candidate. A previous receipt cannot approve changed bytes.
5. Request `simplification-reviewer` separately after corrections. Supply the current candidate and resolved findings. If a change alters behavior or requires restructuring, repeat correctness review. Preserve required test coverage and project policy.
6. Record both verdicts, candidate, evidence, limitations and remaining findings in the repository's prescribed place. For a branch use its PR review section, for a plan or spec its review section, and for research its review record. The executor records identity and provenance. Reviewer prose cannot manufacture an attestation.

If no independent reviewer can run, report the gate as unmet. Never waive a human decision, CI check or release condition.
