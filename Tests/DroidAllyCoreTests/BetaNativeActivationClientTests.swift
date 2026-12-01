import CryptoKit
import DroidAllyCore
import Foundation
import XCTest

final class BetaNativeActivationClientTests: XCTestCase {
    func testBrowserFlowPKCEAndActivationProofStayStableAcrossRetry() async throws {
        let wire = try BetaAccessWireFixture()
        let transport = BetaAccessWireTransport { request, count in
            switch request.url?.lastPathComponent {
            case "flows":
                return try wire.flowResponse(request)
            case "activate":
                let fields = try wire.requestFields(request, endpoint: "activate")
                try wire.verifyRemoteProof(fields, purpose: "activate", id: wire.flowID, nonce: wire.nonce)
                XCTAssertEqual(fields["flow_id"] as? String, wire.flowID)
                XCTAssertEqual(fields["code"] as? String, wire.code)
                XCTAssertEqual(fields["redirect_uri"] as? String, wire.callback.absoluteString)
                if count == 1 {
                    return try wire.response(request, status: 429, retryAfter: 11, fields: [:])
                }
                return try wire.grantResponse(request)
            default:
                throw TestWireError.unexpectedRequest
            }
        }
        let client = try wire.client(using: transport)
        let flow = try await client.startFlow(callbackURL: wire.callback)
        let flowRequests = await transport.requests(to: "flows")
        let request = try XCTUnwrap(flowRequests.first)
        let sent = try wire.requestFields(request, endpoint: "flows")
        XCTAssertEqual(Set(sent.keys), ["build", "code_challenge", "state", "redirect_uri", "installation_public_key"])
        XCTAssertEqual(sent["build"] as? Int, wire.build)
        XCTAssertEqual(sent["redirect_uri"] as? String, wire.callback.absoluteString)
        XCTAssertEqual(sent["installation_public_key"] as? String, wire.rawPublicKey.base64URL)
        XCTAssertEqual(flow.authorizationURL.absoluteString, wire.authorization)
        XCTAssertEqual(flow.expiresAt, wire.time + 600)
        XCTAssertFalse(flow.description.contains(wire.flowID))

        let callback = try wire.callbackURL(flowRequest: request)
        let attempt = try await client.prepareActivation(flow: flow, callback: callback)
        await assertError(BetaNativeActivationError.temporarilyUnavailable(retryAfterSeconds: 11)) {
            try await client.activate(attempt)
        }
        let grant = try await client.activate(attempt)
        XCTAssertEqual(grant.lease.activationID, wire.activationID)
        XCTAssertEqual(grant.lease.installationThumbprint, wire.installation)
        XCTAssertEqual(grant.lease.revision, 8)
        XCTAssertEqual(grant.refreshAfter, wire.time + 80)
        XCTAssertEqual(grant.serverTime, wire.time)

        let activationRequests = await transport.requests(to: "activate")
        XCTAssertEqual(activationRequests.count, 2)
        XCTAssertEqual(activationRequests.first?.httpBody, activationRequests.last?.httpBody)
        let activation = try wire.requestFields(try XCTUnwrap(activationRequests.first), endpoint: "activate")
        let verifier = try XCTUnwrap(activation["code_verifier"] as? String)
        XCTAssertEqual(Data.fromBase64URL(verifier)?.count, 32)
        XCTAssertEqual(Data(SHA256.hash(data: Data(verifier.utf8))).base64URL, sent["code_challenge"] as? String)
    }

    func testLoopbackAndCallbackStateRejectAliasesAndDuplicates() async throws {
        let wire = try BetaAccessWireFixture()
        let transport = BetaAccessWireTransport { request, _ in try wire.flowResponse(request) }
        let client = try wire.client(using: transport)
        for raw in [
            "https://127.0.0.1:44771/droidally/callback", "http://localhost:44771/droidally/callback",
            "http://127.0.0.1:044771/droidally/callback", "http://127.0.0.1:80/droidally/callback",
            "http://user@127.0.0.1:44771/droidally/callback", "http://127.0.0.1:44771/droidally/callback?x=1",
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            await assertError(BetaNativeActivationError.invalidCallback) {
                try await client.startFlow(callbackURL: url)
            }
        }
        let badRequests = await transport.requests(to: "flows")
        XCTAssertTrue(badRequests.isEmpty)

        let flow = try await client.startFlow(callbackURL: wire.callback)
        let requests = await transport.requests(to: "flows")
        let callback = try wire.callbackURL(flowRequest: XCTUnwrap(requests.first))
        let query = try XCTUnwrap(URLComponents(url: callback, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        let stateEnd = query.last == "A" ? "B" : "A"
        for raw in [
            wire.callback.absoluteString + "?" + query + "&state=" + wire.nonce,
            wire.callback.absoluteString + "?" + query + "#unexpected",
            wire.callback.absoluteString + "?" + String(query.dropLast()) + stateEnd,
            wire.callback.absoluteString + "?code=" + wire.code + "&state=" + wire.nonce,
            "http://127.0.0.1:44770/droidally/callback?" + query,
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            await assertError(BetaNativeActivationError.invalidCallback) {
                try await client.prepareActivation(flow: flow, callback: url)
            }
        }
        let premature = await transport.requests(to: "activate")
        XCTAssertTrue(premature.isEmpty)
    }

    func testAuthorizationAndHTTPResponseStayOnPinnedEndpoint() async throws {
        let wire = try BetaAccessWireFixture()
        for url in [
            "https://sloopworks.com.example.invalid/droidally/beta/activate?flow=" + wire.flowID,
            "https://sloopworks.com/droidally/beta/activate?flow=" + wire.flowID + "&redirect=other",
            "https://sloopworks.com/droidally/beta/activate?flow=" + wire.activationID,
        ] {
            let transport = BetaAccessWireTransport { request, _ in try wire.flowResponse(request, authorization: url) }
            let client = try wire.client(using: transport)
            await assertError(BetaNativeActivationError.invalidResponse) { try await client.startFlow(callbackURL: wire.callback) }
        }

        let redirected = BetaAccessWireTransport { request, _ in
            let safe = try wire.flowResponse(request)
            return BetaNativeHTTPResponse(
                url: URL(string: "https://example.invalid/flows")!, statusCode: 200,
                contentType: safe.contentType, serverTime: safe.serverTime, body: safe.body
            )
        }
        let client = try wire.client(using: redirected)
        await assertError(BetaNativeActivationError.invalidResponse) { try await client.startFlow(callbackURL: wire.callback) }
    }

    func testRenewalConfirmsSignedDecisionForThatExactRequest() async throws {
        let wire = try BetaAccessWireFixture()
        let transport = BetaAccessWireTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "challenges":
                return try wire.challengeResponse(request)
            case "renew":
                let fields = try wire.requestFields(request, endpoint: "renew")
                try wire.verifyRemoteProof(fields, purpose: "renew", id: wire.challengeID, nonce: wire.nonce)
                XCTAssertEqual(fields["activation_id"] as? String, wire.activationID)
                let requestID = try XCTUnwrap(fields["request_id"] as? String)
                return try wire.decisionResponse(request, requestID: requestID, decision: "revoked")
            default:
                throw TestWireError.unexpectedRequest
            }
        }
        let client = try wire.client(using: transport)
        let attempt = try await client.prepareRenewal(activationID: wire.activationID)
        let result = try await client.renew(attempt, persistedServerTime: wire.time - 1, minimumRevision: 8)
        guard case let .denied(denial) = result else { return XCTFail("Expected a verified decision") }
        XCTAssertEqual(denial.status.decision, .revoked)
        XCTAssertEqual(denial.status.activationID, wire.activationID)
        XCTAssertEqual(denial.status.installationThumbprint, wire.installation)
        XCTAssertEqual(denial.status.issuedAt, wire.time - 10)
        XCTAssertEqual(denial.status.revision, 9)
        XCTAssertEqual(denial.serverTime, wire.time)

        await assertError(BetaLeaseError.staleRevision) {
            try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 10)
        }
    }

    func testBareOrMixedResponsesCannotRevokeLease() async throws {
        let wire = try BetaAccessWireFixture()
        for responseCode in [403, 200, 503] {
            let transport = BetaAccessWireTransport { request, _ in
                if request.url?.lastPathComponent == "challenges" { return try wire.challengeResponse(request) }
                return try wire.response(request, status: responseCode, fields: ["status": "revoked"])
            }
            let client = try wire.client(using: transport)
            let attempt = try await client.prepareRenewal(activationID: wire.activationID)
            if responseCode == 200 {
                await assertError(BetaLeaseError.malformedToken) {
                    try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
                }
            } else {
                let expected: BetaNativeActivationError = responseCode == 403
                    ? .requestRejected : .temporarilyUnavailable(retryAfterSeconds: nil)
                await assertError(expected) {
                    try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
                }
            }
        }

        let mixed = BetaAccessWireTransport { request, _ in
            if request.url?.lastPathComponent == "challenges" { return try wire.challengeResponse(request) }
            let grant = try wire.grantResponse(request)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: grant.body) as? [String: Any])
            fields["status"] = "revoked"
            return try wire.response(request, fields: fields)
        }
        let mixedClient = try wire.client(using: mixed)
        let mixedAttempt = try await mixedClient.prepareRenewal(activationID: wire.activationID)
        await assertError(BetaNativeActivationError.invalidResponse) {
            try await mixedClient.renew(mixedAttempt, persistedServerTime: wire.time, minimumRevision: 8)
        }
    }

    func testDecisionMustMatchRenewalRequestAndKnownType() async throws {
        let wire = try BetaAccessWireFixture()
        for decision in ["revoked", "purchase_failed"] {
            let transport = BetaAccessWireTransport { request, _ in
                if request.url?.lastPathComponent == "challenges" { return try wire.challengeResponse(request) }
                return try wire.decisionResponse(
                    request, requestID: "5af88cb7-a6df-4a43-8765-56789a1f2c55", decision: decision
                )
            }
            let client = try wire.client(using: transport)
            let attempt = try await client.prepareRenewal(activationID: wire.activationID)
            let expected: BetaLeaseError = decision == "revoked" ? .requestMismatch : .unsupportedClaims
            await assertError(expected) {
                try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
            }
        }
    }

    func testGrantRejectsMismatchedRefreshAndDuplicateEnvelopeField() async throws {
        let wire = try BetaAccessWireFixture()
        for duplicate in [false, true] {
            let transport = BetaAccessWireTransport { request, _ in
                if request.url?.lastPathComponent == "challenges" { return try wire.challengeResponse(request) }
                let grant = try wire.grantResponse(request, refreshAfter: duplicate ? wire.time + 80 : wire.time + 900)
                guard duplicate else { return grant }
                let original = try XCTUnwrap(String(data: grant.body, encoding: .utf8))
                let body = Data((original.dropLast() + ",\"activation_id\":\"" + wire.activationID + "\"}").utf8)
                return BetaNativeHTTPResponse(
                    url: grant.url, statusCode: 200, contentType: grant.contentType, serverTime: grant.serverTime, body: body
                )
            }
            let client = try wire.client(using: transport)
            let attempt = try await client.prepareRenewal(activationID: wire.activationID)
            await assertError(BetaNativeActivationError.invalidResponse) {
                try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
            }
        }
    }

    func testRenewedGrantExpiresAtCutoffEvenWhenTheHTTPResponseIsDelayed() async throws {
        let wire = try BetaAccessWireFixture()
        let clock = BetaAccessTestClock()
        let transport = BetaAccessWireTransport { request, count in
            if request.url?.lastPathComponent == "challenges" { return try wire.challengeResponse(request) }
            if count == 2 { clock.advance(seconds: 80) }
            return try wire.grantResponse(request)
        }
        let client = try wire.client(using: transport, monotonicNow: { clock.now })
        let attempt = try await client.prepareRenewal(activationID: wire.activationID)
        let result = try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
        guard case let .grant(grant) = result else { return XCTFail("Expected a verified renewed lease") }
        XCTAssertEqual(grant.lease.activationID, wire.activationID)
        XCTAssertEqual(grant.lease.expiresAt, wire.time + 80)
        await assertError(BetaLeaseError.expired) {
            try await client.renew(attempt, persistedServerTime: wire.time, minimumRevision: 8)
        }
    }

    func testMissingServerTimeAndOversizedBodyAreRefused() async throws {
        let wire = try BetaAccessWireFixture()
        for missingDate in [false, true] {
            let transport = BetaAccessWireTransport { request, _ in
                let valid = try wire.flowResponse(request)
                return BetaNativeHTTPResponse(
                    url: valid.url, statusCode: 200, contentType: valid.contentType,
                    serverTime: missingDate ? nil : valid.serverTime,
                    body: missingDate ? valid.body : Data(repeating: 0x61, count: 8_193)
                )
            }
            let client = try wire.client(using: transport)
            await assertError(BetaNativeActivationError.invalidResponse) {
                try await client.startFlow(callbackURL: wire.callback)
            }
        }
    }

    private func assertError<Value, Failure: Error & Equatable>(
        _ expected: Failure, _ operation: () async throws -> Value
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? Failure, expected)
        }
    }
}

private enum TestWireError: Error {
    case unexpectedRequest
}

private final class BetaAccessTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { current } }

    func advance(seconds: Int) {
        lock.withLock { current = current.advanced(by: .seconds(seconds)) }
    }
}

private actor BetaAccessWireTransport: BetaNativeActivationTransport {
    private var history: [URLRequest] = []
    private let response: @Sendable (URLRequest, Int) throws -> BetaNativeHTTPResponse

    init(response: @escaping @Sendable (URLRequest, Int) throws -> BetaNativeHTTPResponse) {
        self.response = response
    }

    func send(_ request: URLRequest) async throws -> BetaNativeHTTPResponse {
        history.append(request)
        let count = requests(to: request.url?.lastPathComponent ?? "").count
        return try self.response(request, count)
    }

    func requests(to endpoint: String) -> [URLRequest] {
        history.filter { $0.url?.lastPathComponent == endpoint }
    }
}

private struct BetaAccessWireFixture: Sendable {
    let time: UInt64 = 1_796_102_600
    let build = 947
    let activationID = Data(repeating: 71, count: 16).base64URL
    let code = Data(repeating: 22, count: 32).base64URL
    let nonce = Data(repeating: 36, count: 32).base64URL
    let flowID = Data(repeating: 25, count: 16).base64URL
    let challengeID = Data(repeating: 82, count: 16).base64URL
    let callback = URL(string: "http://127.0.0.1:44771/droidally/callback")!
    let origin = "https://sloopworks.com"
    private let installKey: P256.Signing.PrivateKey
    private let issuerKey: Curve25519.Signing.PrivateKey

    init() throws {
        installKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([1]))
        issuerKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 34, count: 32))
    }

    var rawPublicKey: Data { installKey.publicKey.x963Representation }
    var installation: String { Data(SHA256.hash(data: rawPublicKey)).base64URL }
    var authorization: String { origin + "/droidally/beta/activate?flow=" + flowID }

    func client(
        using transport: BetaAccessWireTransport,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) throws -> BetaNativeActivationClient {
        try BetaNativeActivationClient(
            installationPublicKey: rawPublicKey, build: UInt64(build),
            signingKeys: ["beta-test": issuerKey.publicKey.rawRepresentation], transport: transport,
            monotonicNow: monotonicNow
        ) { try installKey.signature(for: $0).rawRepresentation }
    }

    func requestFields(_ request: URLRequest, endpoint: String) throws -> [String: Any] {
        XCTAssertEqual(request.url?.absoluteString, origin + "/api/droidally/access/v1/" + endpoint)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let body = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    func callbackURL(flowRequest: URLRequest) throws -> URL {
        let sent = try requestFields(flowRequest, endpoint: "flows")
        let state = try XCTUnwrap(sent["state"] as? String)
        XCTAssertEqual(Data.fromBase64URL(state)?.count, 32)
        return try XCTUnwrap(URL(string: callback.absoluteString + "?code=" + code + "&state=" + state))
    }

    func verifyRemoteProof(_ fields: [String: Any], purpose: String, id: String, nonce: String) throws {
        let requestID = try XCTUnwrap(fields["request_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: requestID))
        XCTAssertEqual(requestID, requestID.lowercased())
        let rawProof = try XCTUnwrap(Data.fromBase64URL(XCTUnwrap(fields["proof"] as? String)))
        let proof = try P256.Signing.ECDSASignature(rawRepresentation: rawProof)
        let independentTranscript = "droidally-access-v1\n" + origin + "\n" + purpose + "\n" + id + "\n" +
            nonce + "\n" + requestID + "\n" + installation + "\n" + String(build) + "\n"
        XCTAssertTrue(installKey.publicKey.isValidSignature(proof, for: Data(independentTranscript.utf8)))
    }

    func flowResponse(_ request: URLRequest, authorization: String? = nil) throws -> BetaNativeHTTPResponse {
        try response(request, fields: [
            "flow_id": flowID, "authorize_url": authorization ?? self.authorization, "proof_nonce": nonce, "expires_at": time + 600,
        ])
    }

    func challengeResponse(_ request: URLRequest) throws -> BetaNativeHTTPResponse {
        let fields = try requestFields(request, endpoint: "challenges")
        XCTAssertEqual(Set(fields.keys), ["activation_id", "build", "purpose"])
        XCTAssertEqual(fields["activation_id"] as? String, activationID)
        XCTAssertEqual(fields["purpose"] as? String, "renew")
        return try response(request, fields: ["challenge_id": challengeID, "nonce": nonce, "expires_at": time + 120])
    }

    func grantResponse(_ request: URLRequest, refreshAfter: UInt64? = nil) throws -> BetaNativeHTTPResponse {
        let compact = try token(type: "droidally-beta-lease+jwt", claims: [
            "v": 1, "iss": origin, "aud": "droidally-desktop", "channel": "beta", "sub": activationID,
            "installation": installation, "jti": Data(repeating: 18, count: 16).base64URL, "iat": time - 10,
            "nbf": time - 10, "exp": time + 80, "beta_ends_at": time + 1000, "revision": 8, "min_build": build,
        ])
        return try response(request, fields: [
            "activation_id": activationID, "lease": compact, "refresh_after": refreshAfter ?? time + 80,
        ])
    }

    func decisionResponse(_ request: URLRequest, requestID: String, decision: String) throws -> BetaNativeHTTPResponse {
        let compact = try token(type: "droidally-access-status+jwt", claims: [
            "v": 1, "iss": origin, "aud": "droidally-desktop", "sub": activationID, "installation": installation,
            "request_id": requestID, "decision": decision, "revision": 9, "iat": time - 10,
        ])
        return try response(request, fields: ["status": compact])
    }

    func response(
        _ request: URLRequest, status: Int = 200, retryAfter: UInt64? = nil, fields: [String: Any]
    ) throws -> BetaNativeHTTPResponse {
        BetaNativeHTTPResponse(
            url: try XCTUnwrap(request.url), statusCode: status, contentType: "application/json; charset=utf-8",
            serverTime: time, retryAfterSeconds: retryAfter, body: try JSONSerialization.data(withJSONObject: fields)
        )
    }

    private func token(type: String, claims: [String: Any]) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["typ": type, "alg": "Ed25519", "kid": "beta-test"])
        let payload = try JSONSerialization.data(withJSONObject: claims)
        let input = header.base64URL + "." + payload.base64URL
        return input + "." + (try issuerKey.signature(for: Data(input.utf8))).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64URL(_ value: String) -> Data? {
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4))
    }
}
