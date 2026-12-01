import CryptoKit
import Foundation
import LocalAuthentication
import Security

public enum BetaAccessOwnerError: Error, Equatable, Sendable {
    case credentialUnavailable
    case corruptState
    case notActivated
    case refused(BetaAccessDecision)
    case inconsistentResponse
}

/// Use the Keychain implementation only in the single, authenticated beta
/// owner process. Wrapper processes should request a decision from the owner.
public struct BetaAccessOwnerStorage: Sendable {
    fileprivate let load: @Sendable () throws -> Data?
    fileprivate let save: @Sendable (Data) throws -> Void

    public init(load: @escaping @Sendable () throws -> Data?, save: @escaping @Sendable (Data) throws -> Void) {
        self.load = load
        self.save = save
    }

    private static let nonInteractive = SecKeychainSetUserInteractionAllowed(false)

    public static func brokerKeychain() -> Self {
        @Sendable func query() throws -> [String: Any] {
            guard nonInteractive == errSecSuccess else { throw BetaAccessOwnerError.credentialUnavailable }
            let context = LAContext()
            context.interactionNotAllowed = true
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.sloopworks.droidally.beta-owner.v1",
                kSecAttrAccount as String: "installation",
                kSecUseAuthenticationContext as String: context,
            ]
        }
        return Self(load: {
            var request = try query()
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else {
                throw BetaAccessOwnerError.credentialUnavailable
            }
            return data
        }, save: { bytes in
            var request = try query()
            // The detached broker uses the local file-based login Keychain
            // and its signed-code ACL. Accessibility classes require a
            // data-protection entitlement for which this helper has no profile.
            let value: [String: Any] = [kSecValueData as String: bytes]
            let status = SecItemUpdate(request as CFDictionary, value as CFDictionary)
            if status == errSecItemNotFound {
                request.merge(value) { _, new in new }
                guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else {
                    throw BetaAccessOwnerError.credentialUnavailable
                }
            } else if status != errSecSuccess {
                throw BetaAccessOwnerError.credentialUnavailable
            }
        })
    }
}

public struct BetaOwnedActivation: Sendable {
    public let id: String
    public let minimumRevision: UInt64
    public let persistedServerTime: UInt64
    public let refreshAfter: UInt64?
    let refusal: BetaAccessDecision?
}

public actor BetaAccessOwner {
    private struct Record: Codable {
        var format = 1
        let key: Data
        var activationID: String?
        var compactLease: String?
        var serverTime: UInt64 = 0
        var minimumRevision: UInt64 = 0
        var refreshAfter: UInt64?
        var refusal: String?
        var bootID: String?
        var monotonicAtServerTime: UInt64?
    }

    private let storage: BetaAccessOwnerStorage
    private let verifier: BetaLeaseVerifier
    private let signingKeys: [String: Data]
    private let build: UInt64
    private let wall: @Sendable () -> UInt64
    private let monotonic: @Sendable () -> UInt64
    private let bootID: String
    private var record: Record?

    public init(
        storage: BetaAccessOwnerStorage, build: UInt64, signingKeys: [String: Data],
        wallTime: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) },
        monotonicTime: @escaping @Sendable () -> UInt64 = {
            let milliseconds = CompanionClock.nowMS()
            return milliseconds.isFinite && milliseconds >= 0 ? UInt64(milliseconds / 1_000) : 0
        },
        bootID: String = CompanionClock.bootID
    ) throws {
        guard (1...2_147_483_647).contains(build) else { throw BetaLeaseError.invalidConfiguration }
        self.storage = storage
        self.build = build
        self.signingKeys = signingKeys
        self.verifier = try BetaLeaseVerifier(issuer: BetaNativeActivationClient.origin, signingKeys: signingKeys)
        self.wall = wallTime
        self.monotonic = monotonicTime
        self.bootID = bootID
    }

    private func read() throws -> Record? {
        if let record { return record }
        guard let data = try storage.load() else { return nil }
        guard data.count <= 8_192, let value = try? JSONDecoder().decode(Record.self, from: data),
              value.format == 1, value.key.count == 32,
              (try? P256.Signing.PrivateKey(rawRepresentation: value.key)) != nil,
              value.refusal.map({ BetaAccessDecision(rawValue: $0) != nil }) ?? true,
              value.refusal == nil || value.compactLease == nil,
              (value.bootID == nil) == (value.monotonicAtServerTime == nil),
              value.bootID.map({ UUID(uuidString: $0) != nil }) ?? true
        else { throw BetaAccessOwnerError.corruptState }
        record = value
        return value
    }

    private func persist(_ value: Record) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 8_192 else { throw BetaAccessOwnerError.corruptState }
        try storage.save(data)
        record = value
    }

    public func makeClient(transport: any BetaNativeActivationTransport = BetaNativeURLSessionTransport()) throws -> BetaNativeActivationClient {
        let current: Record
        if let existing = try read() {
            current = existing
        } else {
            current = Record(key: P256.Signing.PrivateKey().rawRepresentation)
            try persist(current)
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: current.key)
        return try BetaNativeActivationClient(
            installationPublicKey: key.publicKey.x963Representation, build: build, signingKeys: signingKeys,
            transport: transport, sign: { [weak self] message in
                guard let self else { throw BetaAccessOwnerError.credentialUnavailable }
                return try await self.signWireProof(message)
            }
        )
    }

    private func signWireProof(_ message: Data) throws -> Data {
        let wire = Data("droidally-access-v1\n".utf8)
        let local = Data("droidally-beta-local-possession-v1\n".utf8)
        guard (message.count <= 1_024 && message.starts(with: wire))
                || (message.count == local.count + 32 && message.starts(with: local)),
              let record = try read() else { throw BetaAccessOwnerError.inconsistentResponse }
        return try P256.Signing.PrivateKey(rawRepresentation: record.key).signature(for: message).rawRepresentation
    }

    public func currentActivation() throws -> BetaOwnedActivation? {
        guard let current = try read(), let id = current.activationID else { return nil }
        return BetaOwnedActivation(
            id: id, minimumRevision: current.minimumRevision,
            persistedServerTime: current.serverTime, refreshAfter: current.refreshAfter,
            refusal: current.refusal.flatMap(BetaAccessDecision.init(rawValue:))
        )
    }

    private func installation(_ record: Record) async throws -> BetaLeaseInstallation {
        let key = try P256.Signing.PrivateKey(rawRepresentation: record.key)
        return try await BetaLeaseInstallation.prove(publicKey: key.publicKey.x963Representation) { challenge in
            try key.signature(for: challenge).rawRepresentation
        }
    }

    private func clock(for current: Record) -> BetaLeaseClock {
        let anchor: BetaLeaseClock.CurrentBootAnchor?
        if !bootID.isEmpty, current.bootID == bootID, let then = current.monotonicAtServerTime {
            anchor = .init(serverTime: current.serverTime, monotonicAtServerTime: then, monotonicNow: monotonic())
        } else {
            anchor = nil
        }
        return .init(wallTime: wall(), persistedServerTime: current.serverTime, currentBootAnchor: anchor)
    }

    func refreshIsDue() throws -> Bool {
        guard let current = try read(), let refreshAfter = current.refreshAfter else { return false }
        return try clock(for: current).effectiveTime() >= refreshAfter
    }

    public func admitSession() async throws -> VerifiedBetaLease {
        guard let current = try read(), let id = current.activationID else { throw BetaAccessOwnerError.notActivated }
        if let refusal = current.refusal.flatMap(BetaAccessDecision.init(rawValue:)) {
            throw BetaAccessOwnerError.refused(refusal)
        }
        guard let compact = current.compactLease else { throw BetaAccessOwnerError.notActivated }
        let local = try await installation(current)
        // Proof generation can suspend. Do not admit a grant replaced or revoked
        // while this request was proving the installation key.
        guard try read()?.compactLease == compact else { throw BetaAccessOwnerError.inconsistentResponse }
        let trustedClock = clock(for: current)
        let lease = try verifier.verify(
            compact, activationID: id, installation: local, build: build, minimumRevision: current.minimumRevision,
            clock: trustedClock
        )
        if trustedClock.currentBootAnchor == nil, !bootID.isEmpty {
            var anchored = current
            anchored.serverTime = try trustedClock.effectiveTime()
            anchored.bootID = bootID
            anchored.monotonicAtServerTime = monotonic()
            try persist(anchored)
        }
        return lease
    }

    /// Call only for a still-current verified activation intent from this owner.
    public func acceptActivation(_ grant: BetaNativeGrant) async throws {
        try await accept(grant, allowReplacement: true)
    }

    public func acceptRenewal(_ grant: BetaNativeGrant) async throws {
        try await accept(grant, allowReplacement: false)
    }

    private func accept(_ grant: BetaNativeGrant, allowReplacement: Bool) async throws {
        guard let initial = try read() else { throw BetaAccessOwnerError.notActivated }
        let local = try await installation(initial)
        guard var current = try read(), current.key == initial.key else { throw BetaAccessOwnerError.inconsistentResponse }
        let sameActivation = current.activationID == grant.lease.activationID
        guard allowReplacement || sameActivation,
              grant.serverTime >= current.serverTime,
              initial.activationID == current.activationID,
              initial.minimumRevision == current.minimumRevision,
              initial.compactLease == current.compactLease,
              initial.refusal == current.refusal,
              !sameActivation || current.refusal == nil || grant.lease.revision > current.minimumRevision
        else { throw BetaAccessOwnerError.inconsistentResponse }

        let received = monotonic()
        let previousFloor = (try? clock(for: current).effectiveTime()) ?? current.serverTime
        let lease = try verifier.verify(
            grant.compactLease, activationID: grant.lease.activationID, installation: local, build: build,
            minimumRevision: sameActivation ? current.minimumRevision : 0,
            clock: BetaLeaseClock(
                wallTime: wall(), persistedServerTime: previousFloor,
                currentBootAnchor: .init(serverTime: grant.serverTime, monotonicAtServerTime: received, monotonicNow: received)
            )
        )
        current.activationID = lease.activationID
        current.compactLease = grant.compactLease
        current.serverTime = max(grant.serverTime, previousFloor)
        current.minimumRevision = lease.revision
        current.refreshAfter = grant.refreshAfter
        current.refusal = nil
        current.bootID = bootID.isEmpty ? nil : bootID
        current.monotonicAtServerTime = bootID.isEmpty ? nil : received
        try persist(current)
    }

    public func acceptDenial(_ denial: BetaNativeDenial) async throws {
        guard let initial = try read() else { throw BetaAccessOwnerError.notActivated }
        let local = try await installation(initial)
        guard var current = try read(), current.key == initial.key,
              current.activationID == denial.status.activationID,
              local.thumbprint == denial.status.installationThumbprint,
              denial.status.revision >= current.minimumRevision,
              denial.serverTime >= current.serverTime else { throw BetaAccessOwnerError.inconsistentResponse }
        current.minimumRevision = denial.status.revision
        current.serverTime = max(denial.serverTime, (try? clock(for: current).effectiveTime()) ?? current.serverTime)
        current.compactLease = nil
        current.refusal = denial.status.decision.rawValue
        current.refreshAfter = nil
        current.bootID = bootID.isEmpty ? nil : bootID
        current.monotonicAtServerTime = bootID.isEmpty ? nil : monotonic()
        try persist(current)
    }
}
