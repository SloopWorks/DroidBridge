import CryptoKit
import Foundation
import Security

public enum BetaNativeActivationError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidCallback
    case expiredAttempt
    case invalidInstallationProof
    case invalidResponse
    case requestRejected
    case temporarilyUnavailable(retryAfterSeconds: UInt64?)
    case transportFailure
}

public struct BetaNativeHTTPResponse: Sendable {
    public let url: URL
    public let statusCode: Int
    public let contentType: String?
    public let serverTime: UInt64?
    public let retryAfterSeconds: UInt64?
    public let body: Data

    public init(
        url: URL, statusCode: Int, contentType: String?, serverTime: UInt64?,
        retryAfterSeconds: UInt64? = nil, body: Data
    ) {
        self.url = url
        self.statusCode = statusCode
        self.contentType = contentType
        self.serverTime = serverTime
        self.retryAfterSeconds = retryAfterSeconds
        self.body = body
    }
}

public protocol BetaNativeActivationTransport: Sendable {
    func send(_ request: URLRequest) async throws -> BetaNativeHTTPResponse
}

/// HTTPS transport with no cookies, response cache or redirects across access routes.
public struct BetaNativeURLSessionTransport: BetaNativeActivationTransport {
    fileprivate static let responseLimit = 8_192
    private let session: URLSession

    public init() {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForRequest = 15
        settings.timeoutIntervalForResource = 20
        settings.tlsMinimumSupportedProtocolVersion = .TLSv12
        session = URLSession(configuration: settings)
    }

    public func send(_ request: URLRequest) async throws -> BetaNativeHTTPResponse {
        let (bytes, response) = try await session.bytes(for: request, delegate: BetaNativeNoRedirect())
        guard let http = response as? HTTPURLResponse, let url = http.url, url == request.url else {
            bytes.task.cancel()
            throw BetaNativeActivationError.invalidResponse
        }

        var body = Data()
        if http.statusCode == 200 {
            guard http.expectedContentLength <= Self.responseLimit else {
                bytes.task.cancel()
                throw BetaNativeActivationError.invalidResponse
            }
            for try await byte in bytes {
                guard body.count < Self.responseLimit else {
                    bytes.task.cancel()
                    throw BetaNativeActivationError.invalidResponse
                }
                body.append(byte)
            }
        } else {
            bytes.task.cancel()
        }

        return BetaNativeHTTPResponse(
            url: url, statusCode: http.statusCode,
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            serverTime: Self.parseHTTPDate(http.value(forHTTPHeaderField: "Date")),
            retryAfterSeconds: http.value(forHTTPHeaderField: "Retry-After").flatMap(UInt64.init),
            body: body
        )
    }

    private static func parseHTTPDate(_ value: String?) -> UInt64? {
        guard let value, value.utf8.count == 29 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), formatter.string(from: date) == value,
              date.timeIntervalSince1970 > 0 else { return nil }
        return UInt64(exactly: date.timeIntervalSince1970)
    }
}

private final class BetaNativeNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public struct BetaNativeFlow: Sendable, CustomStringConvertible {
    public let authorizationURL: URL
    public let expiresAt: UInt64

    fileprivate let flowID: String
    fileprivate let proofNonce: String
    fileprivate let callbackURL: URL
    fileprivate let codeVerifier: String
    fileprivate let state: String
    fileprivate let installation: String
    fileprivate let build: UInt64
    fileprivate let deadline: ContinuousClock.Instant

    public var description: String { "DroidAlly beta browser flow" }
}

public struct BetaNativeActivationAttempt: Sendable, CustomStringConvertible {
    fileprivate let context: BetaNativeAttemptContext
    fileprivate let fields: [String: BetaAccessJSONObject.Value]

    public var description: String { "DroidAlly beta activation attempt" }
}

public struct BetaNativeRenewalAttempt: Sendable, CustomStringConvertible {
    fileprivate let context: BetaNativeAttemptContext
    fileprivate let activationID: String
    fileprivate let fields: [String: BetaAccessJSONObject.Value]

    public var description: String { "DroidAlly beta renewal attempt" }
}

private struct BetaNativeAttemptContext: Sendable {
    let requestID: String
    let installation: String
    let build: UInt64
    let deadline: ContinuousClock.Instant
}

public struct BetaNativeGrant: Sendable, CustomStringConvertible {
    public let lease: VerifiedBetaLease
    public let compactLease: String
    public let refreshAfter: UInt64
    public let serverTime: UInt64

    public var description: String { "Verified DroidAlly beta grant" }
}

public struct BetaNativeDenial: Sendable {
    public let status: VerifiedBetaAccessDecision
    public let serverTime: UInt64
}

public enum BetaNativeRenewalResult: Sendable {
    case grant(BetaNativeGrant)
    case denied(BetaNativeDenial)
}

public struct BetaNativeActivationClient: Sendable {
    public static let origin = "https://sloopworks.com"
    private static let maximumBuild: UInt64 = 2_147_483_647
    private static let callbackPath = "/droidally/callback"
    private static let serverTimeMaximum: UInt64 = 9_007_199_254_740_991

    private let transport: any BetaNativeActivationTransport
    private let verifier: BetaLeaseVerifier
    private let publicKey: P256.Signing.PublicKey
    private let installation: String
    private let build: UInt64
    private let sign: @Sendable (Data) async throws -> Data
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    /// Use the local signing owner for `sign`. It returns raw P-256 signatures.
    public init(
        installationPublicKey: Data, build: UInt64, signingKeys: [String: Data],
        transport: any BetaNativeActivationTransport = BetaNativeURLSessionTransport(),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sign: @escaping @Sendable (Data) async throws -> Data
    ) throws {
        guard (1...Self.maximumBuild).contains(build), installationPublicKey.count == 65,
              installationPublicKey.first == 4,
              let key = try? P256.Signing.PublicKey(x963Representation: installationPublicKey)
        else {
            throw BetaNativeActivationError.invalidConfiguration
        }
        self.transport = transport
        self.verifier = try BetaLeaseVerifier(issuer: Self.origin, signingKeys: signingKeys)
        self.publicKey = key
        self.installation = encodeBase64URL(Data(SHA256.hash(data: installationPublicKey)))
        self.build = build
        self.sign = sign
        self.monotonicNow = monotonicNow
    }

    /// Start the listener on this exact IPv4 loopback URI before opening the browser.
    public func startFlow(callbackURL: URL) async throws -> BetaNativeFlow {
        guard Self.isLoopbackCallback(callbackURL) else { throw BetaNativeActivationError.invalidCallback }
        let codeVerifier = encodeBase64URL(try Self.randomBytes())
        let state = encodeBase64URL(try Self.randomBytes())
        let challenge = encodeBase64URL(Data(SHA256.hash(data: Data(codeVerifier.utf8))))
        let reply = try await post([
            "build": .integer(build), "code_challenge": .string(challenge), "state": .string(state),
            "redirect_uri": .string(callbackURL.absoluteString),
            "installation_public_key": .string(encodeBase64URL(publicKey.x963Representation)),
        ], .flows)
        let fields = reply.fields
        guard Set(fields.keys) == ["flow_id", "authorize_url", "proof_nonce", "expires_at"],
              case let .string(flowID)? = fields["flow_id"], Self.isBinary(flowID, length: 16),
              case let .string(proofNonce)? = fields["proof_nonce"], Self.isBinary(proofNonce, length: 32),
              case let .string(authorization)? = fields["authorize_url"],
              authorization == Self.origin + "/droidally/beta/activate?flow=" + flowID,
              let authorizationURL = URL(string: authorization)
        else {
            throw BetaNativeActivationError.invalidResponse
        }
        let expiry = try expiration(of: reply, maximumSeconds: 600)
        return BetaNativeFlow(
            authorizationURL: authorizationURL, expiresAt: expiry.time, flowID: flowID, proofNonce: proofNonce,
            callbackURL: callbackURL, codeVerifier: codeVerifier, state: state, installation: installation,
            build: build, deadline: expiry.deadline
        )
    }

    /// Keep the returned attempt for transient retries so the request ID and proof stay stable.
    public func prepareActivation(flow: BetaNativeFlow, callback: URL) async throws -> BetaNativeActivationAttempt {
        guard flow.installation == installation, flow.build == build else {
            throw BetaNativeActivationError.invalidConfiguration
        }
        guard monotonicNow() < flow.deadline else { throw BetaNativeActivationError.expiredAttempt }
        let code = try Self.authorizationCode(from: callback, flow: flow)
        let context = attemptContext(deadline: flow.deadline)
        let proof = try await signedProof(purpose: "activate", id: flow.flowID, nonce: flow.proofNonce, context: context)
        try checkAttempt(context)
        return BetaNativeActivationAttempt(context: context, fields: [
            "flow_id": .string(flow.flowID), "code": .string(code), "code_verifier": .string(flow.codeVerifier),
            "redirect_uri": .string(flow.callbackURL.absoluteString), "request_id": .string(context.requestID),
            "proof": .string(proof),
        ])
    }

    public func activate(
        _ attempt: BetaNativeActivationAttempt, persistedServerTime: UInt64? = nil, minimumRevision: UInt64 = 0
    ) async throws -> BetaNativeGrant {
        try checkAttempt(attempt.context)
        let reply = try await post(attempt.fields, .activate)
        return try await verifiedGrant(
            reply, expectedActivationID: nil, persistedServerTime: persistedServerTime, minimumRevision: minimumRevision
        )
    }

    public func prepareRenewal(activationID: String) async throws -> BetaNativeRenewalAttempt {
        guard Self.isBinary(activationID, length: 16) else { throw BetaNativeActivationError.invalidConfiguration }
        let reply = try await post([
            "activation_id": .string(activationID), "build": .integer(build), "purpose": .string("renew"),
        ], .challenges)
        let fields = reply.fields
        guard Set(fields.keys) == ["challenge_id", "nonce", "expires_at"],
              case let .string(id)? = fields["challenge_id"], Self.isBinary(id, length: 16),
              case let .string(nonce)? = fields["nonce"], Self.isBinary(nonce, length: 32)
        else {
            throw BetaNativeActivationError.invalidResponse
        }
        let expiry = try expiration(of: reply, maximumSeconds: 120)
        let context = attemptContext(deadline: expiry.deadline)
        let proof = try await signedProof(purpose: "renew", id: id, nonce: nonce, context: context)
        try checkAttempt(context)
        return BetaNativeRenewalAttempt(context: context, activationID: activationID, fields: [
            "activation_id": .string(activationID), "challenge_id": .string(id), "request_id": .string(context.requestID),
            "proof": .string(proof),
        ])
    }

    public func renew(
        _ attempt: BetaNativeRenewalAttempt, persistedServerTime: UInt64?, minimumRevision: UInt64
    ) async throws -> BetaNativeRenewalResult {
        try checkAttempt(attempt.context)
        let reply = try await post(attempt.fields, .renew)
        if Set(reply.fields.keys) == ["status"], case let .string(status)? = reply.fields["status"] {
            let identity = try await localInstallation()
            let clock = try verifiedClock(reply, persistedServerTime: persistedServerTime)
            let decision = try verifier.verifyDecision(
                status, activationID: attempt.activationID, installation: identity, requestID: attempt.context.requestID,
                minimumRevision: minimumRevision, clock: clock
            )
            return .denied(BetaNativeDenial(status: decision, serverTime: max(reply.serverTime, persistedServerTime ?? 0)))
        }
        return .grant(try await verifiedGrant(
            reply, expectedActivationID: attempt.activationID, persistedServerTime: persistedServerTime,
            minimumRevision: minimumRevision
        ))
    }

    private enum Endpoint: String {
        case flows, activate, challenges, renew
    }

    private struct TimedReply {
        let fields: [String: BetaAccessJSONObject.Value]
        let serverTime: UInt64
        let requestedAt: ContinuousClock.Instant
    }

    private func post(_ fields: [String: BetaAccessJSONObject.Value], _ endpoint: Endpoint) async throws -> TimedReply {
        let url = URL(string: Self.origin + "/api/droidally/access/v1/" + endpoint.rawValue)!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        request.httpBody = try encoder.encode(fields)

        let requestedAt = monotonicNow()
        let reply: BetaNativeHTTPResponse
        do {
            reply = try await transport.send(request)
        } catch {
            try Task.checkCancellation()
            if let error = error as? BetaNativeActivationError { throw error }
            throw BetaNativeActivationError.transportFailure
        }
        guard reply.url.absoluteString == url.absoluteString else { throw BetaNativeActivationError.invalidResponse }
        if reply.statusCode == 429 || (500...599).contains(reply.statusCode) {
            throw BetaNativeActivationError.temporarilyUnavailable(retryAfterSeconds: reply.retryAfterSeconds.map { min($0, 3_600) })
        }
        guard reply.statusCode == 200 else { throw BetaNativeActivationError.requestRejected }
        guard reply.contentType?.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() == "application/json",
              reply.body.count <= BetaNativeURLSessionTransport.responseLimit,
              let serverTime = reply.serverTime, (1...Self.serverTimeMaximum).contains(serverTime),
              let result = try? BetaAccessJSONObject.parse(reply.body)
        else {
            throw BetaNativeActivationError.invalidResponse
        }
        return TimedReply(fields: result, serverTime: serverTime, requestedAt: requestedAt)
    }

    private func verifiedGrant(
        _ reply: TimedReply, expectedActivationID: String?, persistedServerTime: UInt64?, minimumRevision: UInt64
    ) async throws -> BetaNativeGrant {
        let fields = reply.fields
        guard Set(fields.keys) == ["activation_id", "lease", "refresh_after"],
              case let .string(activationID)? = fields["activation_id"], Self.isBinary(activationID, length: 16),
              case let .string(compact)? = fields["lease"],
              case let .integer(refreshAfter)? = fields["refresh_after"]
        else {
            throw BetaNativeActivationError.invalidResponse
        }
        let identity = try await localInstallation()
        let clock = try verifiedClock(reply, persistedServerTime: persistedServerTime)
        let lease = try verifier.verify(
            compact, activationID: expectedActivationID ?? activationID, installation: identity, build: build,
            minimumRevision: minimumRevision, clock: clock
        )
        guard lease.activationID == activationID, refreshAfter == min(lease.issuedAt + 86_400, lease.expiresAt) else {
            throw BetaNativeActivationError.invalidResponse
        }
        return BetaNativeGrant(
            lease: lease, compactLease: compact, refreshAfter: refreshAfter,
            serverTime: max(reply.serverTime, persistedServerTime ?? 0)
        )
    }

    private func verifiedClock(_ reply: TimedReply, persistedServerTime: UInt64?) throws -> BetaLeaseClock {
        let now = monotonicNow()
        guard now >= reply.requestedAt else { throw BetaNativeActivationError.invalidResponse }
        // The Date header comes from within the request interval. Measuring
        // from the earlier boundary avoids adding network time to the lease.
        let elapsed = UInt64(reply.requestedAt.duration(to: now).components.seconds)
        return BetaLeaseClock(
            wallTime: reply.serverTime, persistedServerTime: persistedServerTime,
            currentBootAnchor: .init(serverTime: reply.serverTime, monotonicAtServerTime: 0, monotonicNow: elapsed)
        )
    }

    private func localInstallation() async throws -> BetaLeaseInstallation {
        do {
            return try await BetaLeaseInstallation.prove(publicKey: publicKey.x963Representation, sign: sign)
        } catch {
            try Task.checkCancellation()
            throw BetaNativeActivationError.invalidInstallationProof
        }
    }

    private func expiration(of reply: TimedReply, maximumSeconds: UInt64) throws -> (time: UInt64, deadline: ContinuousClock.Instant) {
        guard case let .integer(expirationTime)? = reply.fields["expires_at"], expirationTime > reply.serverTime,
              expirationTime - reply.serverTime <= maximumSeconds
        else {
            throw BetaNativeActivationError.invalidResponse
        }
        let deadline = reply.requestedAt.advanced(by: .seconds(Int64(expirationTime - reply.serverTime)))
        guard monotonicNow() < deadline else { throw BetaNativeActivationError.expiredAttempt }
        return (expirationTime, deadline)
    }

    private func attemptContext(deadline: ContinuousClock.Instant) -> BetaNativeAttemptContext {
        BetaNativeAttemptContext(
            requestID: UUID().uuidString.lowercased(), installation: installation, build: build, deadline: deadline
        )
    }

    private func checkAttempt(_ context: BetaNativeAttemptContext) throws {
        guard context.installation == installation, context.build == build else {
            throw BetaNativeActivationError.invalidConfiguration
        }
        guard monotonicNow() < context.deadline else { throw BetaNativeActivationError.expiredAttempt }
    }

    private func signedProof(
        purpose: String, id: String, nonce: String, context: BetaNativeAttemptContext
    ) async throws -> String {
        let transcript = Data([
            "droidally-access-v1", Self.origin, purpose, id, nonce,
            context.requestID, installation, String(build), "",
        ].joined(separator: "\n").utf8)
        do {
            let bytes = try await sign(transcript)
            guard bytes.count == 64, let signature = try? P256.Signing.ECDSASignature(rawRepresentation: bytes),
                  publicKey.isValidSignature(signature, for: transcript)
            else {
                throw BetaNativeActivationError.invalidInstallationProof
            }
            return encodeBase64URL(bytes)
        } catch {
            try Task.checkCancellation()
            throw BetaNativeActivationError.invalidInstallationProof
        }
    }

    private static func isBinary(_ value: String, length: Int) -> Bool {
        value.utf8.count == (length * 4 + 2) / 3 && decodeBase64URL(value)?.count == length
    }

    private static func isLoopbackCallback(_ url: URL) -> Bool {
        guard let port = url.port, (1_024...65_535).contains(port) else { return false }
        return url.absoluteString == "http://127.0.0.1:\(port)" + Self.callbackPath
    }

    private static func authorizationCode(from callback: URL, flow: BetaNativeFlow) throws -> String {
        let url = callback.absoluteString
        let prefix = flow.callbackURL.absoluteString + "?"
        guard url.utf8.prefix(257).count <= 256, url.hasPrefix(prefix) else {
            throw BetaNativeActivationError.invalidCallback
        }
        let parts = url.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw BetaNativeActivationError.invalidCallback }
        var fields: [String: String] = [:]
        for part in parts {
            let tokens = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard tokens.count == 2, fields.updateValue(String(tokens[1]), forKey: String(tokens[0])) == nil else {
                throw BetaNativeActivationError.invalidCallback
            }
        }
        guard let state = fields["state"], let code = fields["code"],
              isBinary(state, length: 32), isBinary(code, length: 32),
              zip(state.utf8, flow.state.utf8).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0
        else {
            throw BetaNativeActivationError.invalidCallback
        }
        return code
    }

    private static func randomBytes() throws -> Data {
        var bytes = Data(repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let address = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, buffer.count, address)
        }
        guard result == errSecSuccess else { throw BetaNativeActivationError.invalidConfiguration }
        return bytes
    }
}
