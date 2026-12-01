import CryptoKit
import Foundation
import XCTest
import DroidAllyCore

final class BetaLeaseVerifierTests: XCTestCase {
    func testValidLeaseAndOverlappingKeys() async throws {
        let fixtures = try Fixtures.load()
        let installation = try await proveInstallation()
        let verifier = try fixtures.verifier()

        XCTAssertEqual(installation.thumbprint, fixtures.installationThumbprint)
        let valid = try fixtures.verify("valid", using: verifier, installation: installation)
        XCTAssertEqual(valid.activationID, fixtures.activationID)
        XCTAssertEqual(valid.installationThumbprint, fixtures.installationThumbprint)
        XCTAssertEqual(valid.issuedAt, fixtures.now - 100)
        XCTAssertEqual(valid.expiresAt, fixtures.now + 900)
        XCTAssertEqual(valid.betaEndsAt, fixtures.now + 10_000)
        XCTAssertEqual(valid.revision, 7)
        XCTAssertEqual(valid.minimumBuild, 945)
        XCTAssertEqual(valid.signingKeyID, "beta-primary")
        XCTAssertEqual(try fixtures.verify("rotation", using: verifier, installation: installation).signingKeyID, "beta-next")
        XCTAssertNoThrow(try fixtures.verify("validEscapedJSON", using: verifier, installation: installation))
        XCTAssertNoThrow(try fixtures.verify("lifetimeExact", using: verifier, installation: installation))
    }

    func testStrictJOSEAndClaimParsing() async throws {
        let fixtures = try Fixtures.load()
        let installation = try await proveInstallation()
        let verifier = try fixtures.verifier()

        let groups: [(BetaLeaseError, [String])] = [
            (.malformedToken, [
                "duplicateHeader", "duplicatePayload", "nonCanonicalSignature", "unsafeInteger",
                "negativeInteger", "decimalInteger", "exponentInteger", "leadingZero", "arrayValue",
                "unicodeWhitespace", "trailingObject",
            ]),
            (.unsupportedHeader, ["wrongPhase", "wrongAlgorithm", "remoteKey"]),
            (.unknownSigningKey, ["unknownKey"]),
            (.invalidSignature, ["tamperedPayload"]),
            (.unsupportedClaims, [
                "wrongIssuer", "wrongAudience", "wrongChannel", "wrongVersion", "legacyActivationID",
                "shortTokenID", "invalidThumbprint", "unknownField",
            ]),
            (.expired, ["expired"]),
            (.notYetValid, ["future"]),
            (.invalidLeaseWindow, ["beforeIssue", "pastCutoff", "lifetimeOver"]),
        ]
        for (expected, names) in groups {
            for name in names {
                XCTAssertThrowsError(try fixtures.verify(name, using: verifier, installation: installation), name) {
                    XCTAssertEqual($0 as? BetaLeaseError, expected, name)
                }
            }
        }

        let oversized = String(repeating: "A", count: BetaLeaseVerifier.maximumCompactBytes + 1)
        let padded = try XCTUnwrap(fixtures.cases["valid"]) + "="
        for compact in [oversized, padded, "abc..def", "abc.def.ghi.jkl"] {
            XCTAssertThrowsError(try verifier.verify(
                compact, activationID: fixtures.activationID, installation: installation,
                build: 945, minimumRevision: 0, clock: fixtures.normalClock
            )) {
                XCTAssertEqual($0 as? BetaLeaseError, .malformedToken)
            }
        }
    }

    func testCopiedLeaseCannotActivateAnotherInstallation() async throws {
        let fixtures = try Fixtures.load()
        let verifier = try fixtures.verifier()
        let other = try await proveInstallation(scalar: 2)
        XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: other)) {
            XCTAssertEqual($0 as? BetaLeaseError, .installationMismatch)
        }

        let original = try fixedPrivateKey(scalar: 1)
        let stranger = try fixedPrivateKey(scalar: 2)
        do {
            _ = try await BetaLeaseInstallation.prove(publicKey: original.publicKey.x963Representation) {
                try stranger.signature(for: $0).rawRepresentation
            }
            XCTFail("Proof from a different key was accepted")
        } catch let error as BetaLeaseError {
            XCTAssertEqual(error, .invalidInstallationProof)
        }
    }

    func testAnOldInstallationProofCannotAnswerANewChallenge() async throws {
        let key = try fixedPrivateKey(scalar: 1)
        var oldProof: Data?
        _ = try await BetaLeaseInstallation.prove(publicKey: key.publicKey.x963Representation) { challenge in
            let signature = try key.signature(for: challenge).rawRepresentation
            oldProof = signature
            return signature
        }
        let replay = try XCTUnwrap(oldProof)
        do {
            _ = try await BetaLeaseInstallation.prove(publicKey: key.publicKey.x963Representation) { _ in replay }
            XCTFail("Proof of possession was replayed")
        } catch let error as BetaLeaseError {
            XCTAssertEqual(error, .invalidInstallationProof)
        }
    }

    func testCurrentActivationBuildAndRevision() async throws {
        let fixtures = try Fixtures.load()
        let verifier = try fixtures.verifier()
        let installation = try await proveInstallation()

        XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: installation,
                                                 activationID: "another-activation")) {
            XCTAssertEqual($0 as? BetaLeaseError, .activationMismatch)
        }
        XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: installation, build: 944)) {
            XCTAssertEqual($0 as? BetaLeaseError, .updateRequired(minimumBuild: 945))
        }
        XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: installation, minimumRevision: 8)) {
            XCTAssertEqual($0 as? BetaLeaseError, .staleRevision)
        }
    }

    func testRebootClockAndMonotonicExpiry() async throws {
        let fixtures = try Fixtures.load()
        let verifier = try fixtures.verifier()
        let installation = try await proveInstallation()
        let now = fixtures.now
        let tolerance = BetaLeaseClock.rebootRollbackToleranceSeconds

        let smallRollback = BetaLeaseClock(wallTime: now - tolerance, persistedServerTime: now)
        XCTAssertNoThrow(try fixtures.verify("valid", using: verifier, installation: installation, clock: smallRollback))

        let boot = BetaLeaseClock.CurrentBootAnchor(serverTime: now, monotonicAtServerTime: 1000, monotonicNow: 1000)
        let fresh = BetaLeaseClock(wallTime: 1, persistedServerTime: nil, currentBootAnchor: boot)
        XCTAssertNoThrow(try fixtures.verify("valid", using: verifier, installation: installation, clock: fresh))

        let expiredBoot = BetaLeaseClock.CurrentBootAnchor(serverTime: now, monotonicAtServerTime: 1000, monotonicNow: 1900)
        let expired = BetaLeaseClock(wallTime: 1, persistedServerTime: now, currentBootAnchor: expiredBoot)
        let expiredReboot = BetaLeaseClock(wallTime: now + 875, persistedServerTime: now + 900)
        for clock in [expired, expiredReboot] {
            XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: installation, clock: clock)) {
                XCTAssertEqual($0 as? BetaLeaseError, .expired)
            }
        }

        let reboot = BetaLeaseClock(wallTime: now - tolerance - 1, persistedServerTime: now)
        let absent = BetaLeaseClock(wallTime: now, persistedServerTime: nil)
        let oldAnchor = BetaLeaseClock.CurrentBootAnchor(serverTime: now, monotonicAtServerTime: 1000, monotonicNow: 20)
        let backwardsUptime = BetaLeaseClock(wallTime: now, persistedServerTime: now, currentBootAnchor: oldAnchor)
        let overflow = BetaLeaseClock.CurrentBootAnchor(serverTime: now, monotonicAtServerTime: 0, monotonicNow: UInt64.max)
        let overflowClock = BetaLeaseClock(wallTime: now, persistedServerTime: now, currentBootAnchor: overflow)
        for clock in [reboot, absent, backwardsUptime, overflowClock] {
            XCTAssertThrowsError(try fixtures.verify("valid", using: verifier, installation: installation, clock: clock)) {
                XCTAssertEqual($0 as? BetaLeaseError, .clockRequiresOnlineValidation)
            }
        }
    }

    func testVerifierRequiresConfiguredOriginAndPinnedKeys() throws {
        let fixtures = try Fixtures.load()
        for issuer in [
            "http://sloopworks.com", "https://sloopworks.com/path", "https://user@sloopworks.com",
            "https://sloopworks.com?key=one", "https://sloopworks.com#candidate",
        ] {
            XCTAssertThrowsError(try fixtures.verifier(issuer: issuer)) {
                XCTAssertEqual($0 as? BetaLeaseError, .invalidConfiguration)
            }
        }
        for keys: [String: Data] in [[:], ["beta-key": Data(repeating: 0, count: 31)]] {
            XCTAssertThrowsError(try BetaLeaseVerifier(issuer: fixtures.issuer, signingKeys: keys)) {
                XCTAssertEqual($0 as? BetaLeaseError, .invalidConfiguration)
            }
        }
    }

    private func fixedPrivateKey(scalar: UInt8) throws -> P256.Signing.PrivateKey {
        try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([scalar]))
    }

    private func proveInstallation(scalar: UInt8 = 1) async throws -> BetaLeaseInstallation {
        let key = try fixedPrivateKey(scalar: scalar)
        return try await BetaLeaseInstallation.prove(publicKey: key.publicKey.x963Representation) {
            try key.signature(for: $0).rawRepresentation
        }
    }
}

private struct Fixtures: Decodable {
    let now: UInt64
    let issuer: String
    let activationID: String
    let installationThumbprint: String
    let signingKeys: [String: String]
    let cases: [String: String]

    static func load() throws -> Self {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/beta-lease-v1.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    var normalClock: BetaLeaseClock {
        BetaLeaseClock(wallTime: now, persistedServerTime: now)
    }

    func verifier(issuer overrideIssuer: String? = nil) throws -> BetaLeaseVerifier {
        let keys = try signingKeys.mapValues { key in
            let base64 = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return try XCTUnwrap(Data(base64Encoded: base64 + "="))
        }
        return try BetaLeaseVerifier(issuer: overrideIssuer ?? issuer, signingKeys: keys)
    }

    func verify(
        _ name: String, using verifier: BetaLeaseVerifier, installation: BetaLeaseInstallation,
        activationID: String? = nil, build: UInt64 = 945, minimumRevision: UInt64 = 7, clock: BetaLeaseClock? = nil
    ) throws -> VerifiedBetaLease {
        try verifier.verify(
            XCTUnwrap(cases[name]), activationID: activationID ?? self.activationID, installation: installation,
            build: build, minimumRevision: minimumRevision, clock: clock ?? normalClock
        )
    }
}
