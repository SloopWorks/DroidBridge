# DroidAlly beta broker verification

## Swift tests on macOS

```sh
swift test --scratch-path /tmp/droidally-beta-948-integration/beta-broker-build -j 4 \
  --filter 'Beta(AccessOwner|BrokerAccess|NativeActivationClient|LeaseVerifier)Tests|CompanionBrokerTests.testActual'
```

The test run executed 24 tests with zero failures. The access broker used a real anonymous NSXPC listener, an injected transport, signed fixture leases and decisions, and an in-memory owner store. The tests exercised process and nonce checks, mismatched callbacks, retrying activation with identical proof, avoiding stale IPC receipts, and one signed renewal across concurrent admissions. The XPC test delivered cancellation ahead of activation, verified that no outbound activation began, and confirmed that cancellation could only fence the initiating process. The reply gate test verified that cancellation before continuation installation prevented dispatch. The owner test verified expiry after the monotonic clock advanced across a broker restart, and rejected wall-clock rollback on a new boot.

```text
BetaAccessOwnerTests             3 tests, 0 failures
BetaBrokerAccessTests            3 tests, 0 failures
BetaLeaseVerifierTests           7 tests, 0 failures
BetaNativeActivationClientTests  9 tests, 0 failures
CompanionBrokerTests             2 tests, 0 failures
```

## Package validation

An isolated package containing the same Core and broker sources was built with `swift build --product DroidAllyCompanionBroker -Xswiftc -DDROIDALLY_CONTROLLED_BETA`. The fixture build used the public RFC 8032 Ed25519 test key. The actual helper was invoked with `--check-beta-package`.

```text
Controlled build 948 with empty pin config    rejected
Controlled fixture with matching build 948    accepted
Controlled fixture with 0, 947, 949, 0948     rejected
Controlled fixture with extra arguments       rejected
Default local broker with requested build 948 rejected
```

The Swift tests parsed the same Developer ID requirement set on the controlled mach-service XPC client. A packaged broker identity handshake and Keychain continuity across two Developer ID signed generations remain release checks. The tests used no Android emulator, production Keychain entries, or production service.
