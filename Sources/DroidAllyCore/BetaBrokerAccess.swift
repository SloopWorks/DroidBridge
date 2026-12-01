import CryptoKit
import Foundation

public enum BetaAccessState: String, Equatable, Sendable {
    case unrestricted
    case active
    case activationRequired = "activation_required"
    case expired
    case revoked
    case updateRequired = "update_required"
    case unavailable
}

public struct BetaAccessSnapshot: Equatable, Sendable {
    public let state: BetaAccessState
    public let expiresAt: UInt64?

    init(_ state: BetaAccessState, expiresAt: UInt64? = nil) {
        self.state = state
        self.expiresAt = expiresAt
    }
}

public struct BetaActivationStart: Sendable {
    public let flowID: UUID
    public let authorizationURL: URL
    public let expiresAt: UInt64
}

public enum BetaAccessPackagedPolicy {
    public static var requiresActivation: Bool {
        #if DROIDALLY_CONTROLLED_BETA
        true
        #else
        false
        #endif
    }

    // Freeze the exact distributed build and raw Ed25519 public keys as
    // standard base64. A controlled build with an unset freeze refuses access.
    private static let brokerBuild: UInt64 = 954
    private static let trustedSigningKeys: [String: String] = [
        "droidally-beta-2026-v1": "QZA55WH7VaLFQzsxol3gYVUMvxFOWVBv2dUGwuyU91w=",
    ]
    static let brokerSigningRequirement = [
        #"identifier "DroidAllyCompanionBroker""#, "anchor apple generic",
        "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
        "certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
        #"certificate leaf[subject.OU] = "2XAXFD3872""#,
    ].joined(separator: " and ")

    public static func validatesPackage(build: String) -> Bool {
        requiresActivation && build == String(brokerBuild) && validSigningKeys != nil
    }

    private static var validSigningKeys: [String: Data]? {
        guard (1...2_147_483_647).contains(brokerBuild) else { return nil }
        let keys = trustedSigningKeys.compactMapValues { raw -> Data? in
            guard let bytes = Data(base64Encoded: raw), bytes.base64EncodedString() == raw else { return nil }
            return bytes
        }
        guard keys.count == trustedSigningKeys.count,
              (try? BetaLeaseVerifier(issuer: BetaNativeActivationClient.origin, signingKeys: keys)) != nil else {
            return nil
        }
        return keys
    }

    static func makeBroker(storage: BetaAccessOwnerStorage = .brokerKeychain()) -> BetaBrokerAccess {
        guard requiresActivation else { return .unrestricted() }
        guard CompanionQAScope.current == nil else { return .unavailable() }
        guard let keys = validSigningKeys, let owner = try? BetaAccessOwner(
            storage: storage, build: brokerBuild, signingKeys: keys
        ) else { return .unavailable() }
        return .init(owner: owner)
    }
}

enum BetaBrokerOperation: String {
    case status = "beta_access_status"
    case admit = "beta_admit_session"
    case start = "beta_activation_start"
    case finish = "beta_activation_finish"
    case cancel = "beta_activation_cancel"
}

actor BetaBrokerAccess {
    private struct CancelledStart {
        let requestID: UUID
        let process: CompanionBrokerOwner
        let expires: ContinuousClock.Instant
    }

    private struct PendingFlow {
        let id: UUID
        let requestID: UUID
        let process: CompanionBrokerOwner
        let callbackURL: URL
        var deadline: ContinuousClock.Instant
        var client: BetaNativeActivationClient?
        var flow: BetaNativeFlow?
        var attempt: BetaNativeActivationAttempt?
        var callbackDigest: SHA256.Digest?
        var finishing = false
        var committing = false
    }

    private let owner: BetaAccessOwner?
    private let transport: (any BetaNativeActivationTransport)?
    private let idleState: BetaAccessState
    private var pending: PendingFlow?
    private var cancelledStarts: [CancelledStart] = []
    private var flowExpiry: Task<Void, Never>?
    private var renewal: Task<Void, Never>?
    private var retryRenewalAfter: ContinuousClock.Instant?
    private var stopped = false

    private init(_ idleState: BetaAccessState) {
        owner = nil
        transport = nil
        self.idleState = idleState
    }

    init(owner: BetaAccessOwner, transport: any BetaNativeActivationTransport = BetaNativeURLSessionTransport()) {
        self.owner = owner
        self.transport = transport
        idleState = .unavailable
    }

    static func unrestricted() -> BetaBrokerAccess { .init(.unrestricted) }
    static func unavailable() -> BetaBrokerAccess { .init(.unavailable) }

    func shutdown() async {
        stopped = true
        clearFlow()
        cancelledStarts.removeAll()
        renewal?.cancel()
        await renewal?.value
    }

    func exchange(
        _ operation: BetaBrokerOperation, _ fields: [String: CompanionJSON],
        requestID: UUID = UUID(), process: CompanionBrokerOwner
    ) async throws -> [String: CompanionJSON] {
        switch operation {
        case .status, .admit:
            guard fields.isEmpty else { throw invalidRequest }
            return await (operation == .admit ? admit() : snapshot()).wire
        case .start:
            guard fields.count == 1, let url = Self.callbackURL(fields) else { throw invalidRequest }
            return try await start(callbackURL: url, requestID: requestID, process: process).wire
        case .finish:
            guard fields.count == 2, let id = Self.flowID(fields), let url = Self.callbackURL(fields) else {
                throw invalidRequest
            }
            return try await finish(id, callbackURL: url, process: process).wire
        case .cancel:
            guard fields.count == 1, let id = Self.flowID(fields) else { throw invalidRequest }
            if pending?.process == process, pending?.id == id, pending?.committing == false { clearFlow() }
            return [:]
        }
    }

    func cancelStartRequest(_ requestID: UUID, process: CompanionBrokerOwner) {
        guard !stopped, owner != nil else { return }
        let now = ContinuousClock.now
        cancelledStarts.removeAll { $0.expires <= now }
        if !cancelledStarts.contains(where: { $0.requestID == requestID && $0.process == process }) {
            // XPC dispatch can deliver cancellation ahead of an already sent
            // start. Keep a short, process-bound fence through the IPC timeout.
            if cancelledStarts.count == 128 { cancelledStarts.removeFirst() }
            cancelledStarts.append(.init(requestID: requestID, process: process, expires: now.advanced(by: .seconds(35))))
        }
        if let flow = pending, flow.requestID == requestID, flow.process == process, !flow.committing {
            clearFlow()
        }
    }

    private func snapshot() async -> BetaAccessSnapshot {
        guard !stopped else { return .init(.unavailable) }
        guard let owner else { return .init(idleState) }
        do {
            let lease = try await owner.admitSession()
            guard !stopped else { return .init(.unavailable) }
            return .init(.active, expiresAt: min(lease.expiresAt, lease.betaEndsAt))
        } catch BetaAccessOwnerError.notActivated {
            return .init(.activationRequired)
        } catch BetaAccessOwnerError.refused(.revoked) {
            return .init(.revoked)
        } catch BetaAccessOwnerError.refused(.updateRequired), BetaLeaseError.updateRequired {
            return .init(.updateRequired)
        } catch BetaAccessOwnerError.refused(.betaEnded), BetaLeaseError.expired {
            return .init(.expired)
        } catch {
            return .init(.unavailable)
        }
    }

    private func admit() async -> BetaAccessSnapshot {
        let existing = await snapshot()
        guard !stopped, let owner, pending?.committing != true else { return existing }
        switch existing.state {
        case .active:
            if (try? await owner.refreshIsDue()) == true { _ = scheduleRenewal() }
            // A concurrent authoritative denial can race the freshness check.
            return await snapshot()
        case .expired, .unavailable:
            guard let activation = try? await owner.currentActivation(), activation.refusal == nil,
                  let flight = scheduleRenewal() else {
                return existing
            }
            await flight.value
            return await snapshot()
        case .unrestricted, .activationRequired, .revoked, .updateRequired:
            return existing
        }
    }

    private func scheduleRenewal() -> Task<Void, Never>? {
        if let renewal { return renewal }
        guard !stopped, pending?.committing != true, let owner, let transport,
              retryRenewalAfter.map({ $0 <= ContinuousClock.now }) ?? true else { return nil }
        let task = Task { [weak self] in
            do {
                guard let activation = try await owner.currentActivation(), activation.refusal == nil else {
                    await self?.finishRenewal(retryAfter: nil)
                    return
                }
                let client = try await owner.makeClient(transport: transport)
                let proof = try await client.prepareRenewal(activationID: activation.id)
                let result = try await client.renew(
                    proof, persistedServerTime: activation.persistedServerTime,
                    minimumRevision: activation.minimumRevision
                )
                try Task.checkCancellation()
                try await self?.applyRenewal(result, owner: owner)
                await self?.finishRenewal(retryAfter: nil)
            } catch BetaNativeActivationError.temporarilyUnavailable(let delay) {
                await self?.finishRenewal(retryAfter: max(delay ?? 60, 60))
            } catch {
                await self?.finishRenewal(retryAfter: 60)
            }
        }
        renewal = task
        return task
    }

    private func applyRenewal(_ result: BetaNativeRenewalResult, owner: BetaAccessOwner) async throws {
        guard !stopped, pending?.committing != true else { throw CancellationError() }
        switch result {
        case .grant(let grant): try await owner.acceptRenewal(grant)
        case .denied(let denial): try await owner.acceptDenial(denial)
        }
    }

    private func finishRenewal(retryAfter: UInt64?) {
        renewal = nil
        retryRenewalAfter = retryAfter.map { ContinuousClock.now.advanced(by: .seconds(Int64($0))) }
    }

    private func start(
        callbackURL: URL, requestID: UUID, process: CompanionBrokerOwner
    ) async throws -> BetaActivationStart {
        guard !stopped, let owner, let transport else { throw accessUnavailable }
        let now = ContinuousClock.now
        cancelledStarts.removeAll { $0.expires <= now }
        guard !cancelledStarts.contains(where: { $0.requestID == requestID && $0.process == process }) else {
            throw CompanionBoundaryError("beta_activation_cancelled", "The DroidAlly activation was cancelled.")
        }
        guard BetaNativeActivationClient.isLoopbackCallback(callbackURL) else { throw callbackInvalid }
        discardStaleFlow()
        if let current = pending {
            guard current.process == process, current.callbackURL.absoluteString == callbackURL.absoluteString,
                  let flow = current.flow else { throw activationBusy }
            return .init(flowID: current.id, authorizationURL: flow.authorizationURL, expiresAt: flow.expiresAt)
        }
        let id = UUID()
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(25))
        pending = .init(id: id, requestID: requestID, process: process, callbackURL: callbackURL, deadline: startupDeadline)
        scheduleExpiry(id, at: startupDeadline)
        do {
            let client = try await owner.makeClient(transport: transport)
            let flow = try await client.startFlow(callbackURL: callbackURL)
            guard validFlow(id, process: process) else { throw activationExpired }
            pending?.deadline = flow.deadline
            pending?.client = client
            pending?.flow = flow
            scheduleExpiry(id, at: flow.deadline)
            return .init(flowID: id, authorizationURL: flow.authorizationURL, expiresAt: flow.expiresAt)
        } catch {
            if pending?.id == id { clearFlow() }
            if error as? BetaNativeActivationError == .requestRejected { throw accessUnavailable }
            throw sanitized(error)
        }
    }

    private func finish(_ id: UUID, callbackURL: URL, process: CompanionBrokerOwner) async throws -> BetaAccessSnapshot {
        discardStaleFlow()
        guard !stopped, let owner, validFlow(id, process: process), let current = pending,
              let client = current.client, let flow = current.flow else { throw activationExpired }
        let digest = SHA256.hash(data: Data(callbackURL.absoluteString.utf8))
        if let expected = current.callbackDigest, digest != expected { throw callbackInvalid }
        guard !current.finishing else { throw activationBusy }
        pending?.finishing = true
        defer { if pending?.id == id { pending?.finishing = false } }

        do {
            let attempt: BetaNativeActivationAttempt
            if let existing = current.attempt {
                attempt = existing
            } else {
                attempt = try await client.prepareActivation(flow: flow, callback: callbackURL)
                guard validFlow(id, process: process) else { throw activationExpired }
                pending?.callbackDigest = digest
                pending?.attempt = attempt
            }
            let prior = try await owner.currentActivation()
            let grant = try await client.activate(attempt, persistedServerTime: prior?.persistedServerTime)
            guard validFlow(id, process: process) else { throw activationExpired }
            pending?.committing = true
            defer {
                if pending?.id == id {
                    pending?.committing = false
                    discardStaleFlow()
                }
            }
            renewal?.cancel()
            await renewal?.value
            guard validFlow(id, process: process) else { throw activationExpired }
            try await owner.acceptActivation(grant)
            clearFlow()
            retryRenewalAfter = nil
            return await snapshot()
        } catch {
            if error as? BetaNativeActivationError == .requestRejected, pending?.id == id {
                pending?.attempt = nil
                pending?.callbackDigest = nil
                throw callbackInvalid
            }
            let failure = sanitized(error)
            if pending?.id == id, failure.code == "beta_activation_expired" { clearFlow() }
            throw failure
        }
    }

    private func scheduleExpiry(_ id: UUID, at deadline: ContinuousClock.Instant) {
        flowExpiry?.cancel()
        flowExpiry = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
                await self?.expireFlow(id, at: deadline)
            } catch {}
        }
    }

    private func expireFlow(_ id: UUID, at deadline: ContinuousClock.Instant) {
        if let flow = pending, flow.id == id, flow.deadline == deadline, !flow.committing { clearFlow() }
    }

    private func clearFlow() {
        flowExpiry?.cancel()
        flowExpiry = nil
        pending = nil
    }

    private func discardStaleFlow() {
        if let flow = pending, !flow.committing, !validFlow(flow.id, process: flow.process) { clearFlow() }
    }

    private func validFlow(_ id: UUID, process: CompanionBrokerOwner) -> Bool {
        guard let pending, pending.id == id, pending.process == process else { return false }
        return !stopped && pending.deadline > .now && process.isAlive
    }

    private static func callbackURL(_ fields: [String: CompanionJSON]) -> URL? {
        guard let raw = fields["callback_url"]?.string, raw.utf8.count <= 256,
              let url = URL(string: raw), url.absoluteString == raw else { return nil }
        return url
    }

    private static func flowID(_ fields: [String: CompanionJSON]) -> UUID? {
        guard let id = fields["flow_id"]?.string, id.utf8.count == 36 else { return nil }
        return UUID(uuidString: id)
    }

    private var invalidRequest: CompanionBoundaryError {
        .init("invalid_beta_request", "DroidAlly activation received an invalid request.")
    }
    private var accessUnavailable: CompanionBoundaryError {
        .init("beta_access_unavailable", "DroidAlly activation is temporarily unavailable.", retryable: true)
    }
    private var activationBusy: CompanionBoundaryError {
        .init("beta_activation_busy", "DroidAlly activation is already in progress.", retryable: true)
    }
    private var activationExpired: CompanionBoundaryError {
        .init("beta_activation_expired", "Start a new DroidAlly activation.")
    }
    private var callbackInvalid: CompanionBoundaryError {
        .init("beta_callback_invalid", "This browser response does not match the DroidAlly activation.")
    }
    private func sanitized(_ error: any Error) -> CompanionBoundaryError {
        switch error {
        case let known as CompanionBoundaryError: return known
        case BetaNativeActivationError.invalidCallback: return callbackInvalid
        case BetaNativeActivationError.expiredAttempt: return activationExpired
        case BetaNativeActivationError.invalidConfiguration, BetaAccessOwnerError.credentialUnavailable:
            return accessUnavailable
        default:
            return .init("beta_activation_retry", "DroidAlly could not verify activation. Please retry.", retryable: true)
        }
    }
}

extension BetaAccessSnapshot {
    fileprivate var wire: [String: CompanionJSON] {
        var result: [String: CompanionJSON] = ["state": .string(state.rawValue)]
        if let expiresAt { result["expires_at"] = .number(Double(expiresAt)) }
        return result
    }
}

extension BetaActivationStart {
    fileprivate var wire: [String: CompanionJSON] {
        ["flow_id": .string(flowID.uuidString), "authorization_url": .string(authorizationURL.absoluteString),
         "expires_at": .number(Double(expiresAt))]
    }
}
