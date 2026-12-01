import CryptoKit
import Foundation
import XCTest
@testable import DroidAllyCore

final class BetaAccessOwnerTests: XCTestCase {
    private let issuer = Curve25519.Signing.PrivateKey()
    private let now: UInt64 = 1_800_000_000
    private let id = base64URL(Data(repeating: 7, count: 16))

    func testOnlyVerifiedGrantAdmitsAndSurvivesRestart() async throws {
        let memory = Memory()
        let owner = try makeOwner(memory)
        await assertThrows(.notActivated) { _ = try await owner.admitSession() }
        _ = try await owner.makeClient()
        let grant = try grant(memory)
        try await owner.acceptActivation(grant)
        let verified = try await owner.admitSession()
        XCTAssertEqual(verified.activationID, id)
        let restarted = try makeOwner(memory)
        let restored = try await restarted.admitSession()
        XCTAssertEqual(restored.tokenID, verified.tokenID)
        let sameBootAfterSleep = try makeOwner(memory, wall: now, monotonic: 10_080)
        do {
            _ = try await sameBootAfterSleep.admitSession()
            XCTFail("A broker restart reset the sleep-inclusive lease clock")
        } catch let error as BetaLeaseError {
            XCTAssertEqual(error, .expired)
        }
        let rolledBack = try makeOwner(memory, wall: now - 120, bootID: UUID().uuidString)
        do {
            _ = try await rolledBack.admitSession()
            XCTFail("Clock rollback on restart admitted a cached grant")
        } catch let error as BetaLeaseError {
            XCTAssertEqual(error, .clockRequiresOnlineValidation)
        }
    }

    func testRevocationPersistsAndAnEqualRevisionCannotRelaunch() async throws {
        let memory = Memory()
        let owner = try makeOwner(memory)
        _ = try await owner.makeClient()
        let oldGrant = try grant(memory)
        try await owner.acceptActivation(oldGrant)
        let denial = BetaNativeDenial(status: VerifiedBetaAccessDecision(
            signingKeyID: "beta-test", activationID: id, installationThumbprint: oldGrant.lease.installationThumbprint,
            requestID: UUID().uuidString.lowercased(), decision: .revoked, issuedAt: now + 1, revision: oldGrant.lease.revision
        ), serverTime: now + 1)
        try await owner.acceptDenial(denial)
        let restarted = try makeOwner(memory, wall: now + 1)
        await assertThrows(.refused(.revoked)) { _ = try await restarted.admitSession() }
        let replay = try grant(memory, at: now + 2, revision: oldGrant.lease.revision)
        await assertThrows(.inconsistentResponse) { try await restarted.acceptRenewal(replay) }
        let newGrant = try grant(memory, at: now + 3, revision: oldGrant.lease.revision + 1)
        try await restarted.acceptRenewal(newGrant)
        let renewed = try await restarted.admitSession()
        XCTAssertEqual(renewed.revision, oldGrant.lease.revision + 1)
    }

    func testFailedPersistenceAndForeignInstallationFailClosed() async throws {
        let memory = Memory()
        let owner = try makeOwner(memory)
        _ = try await owner.makeClient()
        let other = Memory()
        _ = try await makeOwner(other).makeClient()
        let foreign = try grant(other)
        do {
            try await owner.acceptActivation(foreign)
            XCTFail("Foreign installation accepted")
        } catch let error as BetaLeaseError {
            XCTAssertEqual(error, .installationMismatch)
        }
        let current = try grant(memory)
        memory.failWrites()
        await assertThrows(.credentialUnavailable) { try await owner.acceptActivation(current) }
        await assertThrows(.notActivated) { _ = try await owner.admitSession() }
    }

    private func makeOwner(
        _ memory: Memory, wall: UInt64? = nil, monotonic: UInt64 = 10_000, bootID: String = CompanionClock.bootID
    ) throws -> BetaAccessOwner {
        let time = wall ?? now
        return try BetaAccessOwner(
            storage: .init(load: { memory.read() }, save: { try memory.write($0) }),
            build: 947, signingKeys: ["beta-test": issuer.publicKey.rawRepresentation],
            wallTime: { time }, monotonicTime: { monotonic }, bootID: bootID
        )
    }

    private func grant(_ memory: Memory, at firstTime: UInt64? = nil, revision: UInt64 = 7) throws -> BetaNativeGrant {
        let storage = try XCTUnwrap(memory.read())
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: storage) as? [String: Any])
        let privateKey = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(record["key"] as? String)))
        let key = try P256.Signing.PrivateKey(rawRepresentation: privateKey)
        let thumbprint = base64URL(Data(SHA256.hash(data: key.publicKey.x963Representation)))
        let time = firstTime ?? now
        let jti = base64URL(Data(repeating: 4, count: 16))
        let header = ["alg": "Ed25519", "typ": "droidally-beta-lease+jwt", "kid": "beta-test"]
        let claims: [String: Any] = [
            "v": 1, "iss": BetaNativeActivationClient.origin, "aud": "droidally-desktop", "channel": "beta",
            "sub": id, "jti": jti, "installation": thumbprint, "iat": time, "nbf": time, "exp": time + 80,
            "beta_ends_at": time + 160, "revision": revision, "min_build": 947,
        ]
        let head = base64URL(try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        let body = base64URL(try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        let input = head + "." + body
        let compact = input + "." + base64URL(try issuer.signature(for: Data(input.utf8)))
        let view = VerifiedBetaLease(
            signingKeyID: "beta-test", activationID: id, tokenID: jti, installationThumbprint: thumbprint,
            issuedAt: time, expiresAt: time + 80, betaEndsAt: time + 160, revision: revision, minimumBuild: 947
        )
        return BetaNativeGrant(lease: view, compactLease: compact, refreshAfter: time + 30, serverTime: time)
    }

    private func assertThrows(
        _ expected: BetaAccessOwnerError, file: StaticString = #filePath, line: UInt = #line,
        _ action: () async throws -> Void
    ) async {
        do {
            try await action()
            XCTFail("Expected entitlement refusal", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BetaAccessOwnerError, expected, file: file, line: line)
        }
    }

    private final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var rejected = false

        func read() -> Data? { lock.withLock { data } }
        func write(_ bytes: Data) throws {
            try lock.withLock {
                if rejected { throw BetaAccessOwnerError.credentialUnavailable }
                data = bytes
            }
        }
        func failWrites() { lock.withLock { rejected = true } }
    }
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
