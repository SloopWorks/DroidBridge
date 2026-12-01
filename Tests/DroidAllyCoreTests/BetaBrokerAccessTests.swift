import CryptoKit
import Foundation
import Security
import XCTest
@testable import DroidAllyCore

final class BetaBrokerAccessTests: XCTestCase {
    func testAuthenticatedXPCActivationRetryRenewalAndRevocation() async throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let wire = BetaBrokerWireFixture(signingKey: signingKey)
        let clock = BrokerTestClock()
        let owner = try BetaAccessOwner(
            storage: .init(load: { nil }, save: { _ in }),
            build: 948, signingKeys: ["beta-test": signingKey.publicKey.rawRepresentation],
            monotonicTime: { clock.read() }
        )
        let broker = BetaBrokerAccess(owner: owner, transport: wire)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let nonce = UUID().uuidString
        let service = CompanionBrokerService(
            directory: path, nonce: nonce, automaticReconnect: false, managedPaths: .userDefault, betaAccess: broker
        )
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }
        let client = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: nonce)
        let unauthenticated = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: "wrong")
        await expectFailure("unauthorized_ipc") { try await unauthenticated.betaAccessStatus() }

        let statusID = UUID()
        let first = try await awaitBrokerStart(client, requestID: statusID)
        XCTAssertEqual(first.data, ["state": .string("activation_required")])
        let cancelledStart = UUID()
        _ = try await client.request(operation: "cancel", payload: ["request_id": .string(cancelledStart.uuidString)])
        let cancelledCallback = "http://127.0.0.1:49152/droidally/callback"
        await expectFailure("beta_activation_cancelled") {
            try await client.request(
                operation: BetaBrokerOperation.start.rawValue,
                payload: ["callback_url": .string(cancelledCallback)], requestID: cancelledStart
            )
        }
        let dispatchedFlows = await wire.flowRequests()
        XCTAssertEqual(dispatchedFlows, 0)
        await expectFailure("beta_callback_invalid") {
            try await client.betaStartActivation(callbackURL: URL(string: "http://localhost:49151/droidally/callback")!)
        }
        let unknownProcess = CompanionBrokerOwner(pid: getpid(), start: 0)
        let unrelatedCancellation = UUID()
        await broker.cancelStartRequest(unrelatedCancellation, process: unknownProcess)
        let start = try await client.request(
            operation: BetaBrokerOperation.start.rawValue,
            payload: ["callback_url": .string(BetaBrokerWireFixture.redirect.absoluteString)],
            requestID: unrelatedCancellation
        )
        let actualFlowID = try XCTUnwrap(start.data["flow_id"]?.string)
        let flow = try await client.betaStartActivation(callbackURL: BetaBrokerWireFixture.redirect)
        XCTAssertEqual(flow.flowID.uuidString, actualFlowID)
        XCTAssertTrue(flow.authorizationURL.absoluteString.hasPrefix("https://sloopworks.com/droidally/beta/activate?flow="))
        let callback = try await wire.callback()
        let pendingFields: [String: CompanionJSON] = [
            "flow_id": .string(flow.flowID.uuidString), "callback_url": .string(callback.absoluteString),
        ]
        await expectFailure("beta_activation_expired") {
            try await broker.exchange(.finish, pendingFields, process: unknownProcess)
        }
        _ = try await broker.exchange(.cancel, ["flow_id": .string(flow.flowID.uuidString)], process: unknownProcess)
        let invalid = try await wire.callback(badState: true)
        await expectFailure("beta_callback_invalid") { try await client.betaFinishActivation(flowID: flow.flowID, callbackURL: invalid) }
        await expectFailure("beta_activation_retry") { try await client.betaFinishActivation(flowID: flow.flowID, callbackURL: callback) }
        await expectFailure("beta_callback_invalid") { try await client.betaFinishActivation(flowID: flow.flowID, callbackURL: invalid) }

        let active = try await client.betaFinishActivation(flowID: flow.flowID, callbackURL: callback)
        XCTAssertEqual(active, .init(.active, expiresAt: BetaBrokerWireFixture.time + 172_800))
        let live = try await client.request(operation: BetaBrokerOperation.status.rawValue, requestID: statusID)
        XCTAssertEqual(live.data, ["state": .string("active"), "expires_at": .number(Double(BetaBrokerWireFixture.time + 172_800))])
        let attempts = await wire.activationRequests()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)

        clock.advance(86_401)
        async let firstAdmission = client.betaAdmitSession()
        async let secondAdmission = client.betaAdmitSession()
        let admissions = try await [firstAdmission, secondAdmission]
        XCTAssertEqual(admissions, [active, active])
        let revoked = try await awaitRevocation(client)
        XCTAssertEqual(revoked, .init(.revoked))
        let requests = await wire.renewalRequests()
        XCTAssertEqual(requests, ["challenges", "renew"])
        let refused = try await client.betaAdmitSession()
        XCTAssertEqual(refused.state, .revoked)
        await service.shutdown()
    }

    func testClientReplyGateRefusesDispatchAfterCancellationBeforeInstall() async throws {
        let gate = CompanionBrokerReplyGate()
        XCTAssertFalse(gate.cancel(), "An unsent request does not need an XPC cancellation")
        do {
            let _: Data = try await withCheckedThrowingContinuation { continuation in
                if gate.install(continuation) {
                    XCTFail("A canceled request would dispatch to the XPC endpoint")
                    gate.finish(Data())
                }
            }
            XCTFail("Cancellation returned an IPC reply")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testDefaultPackagedPolicyUsesNoCredentialsOrNetworkAndRequirementParses() async throws {
        let process = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        let broker = BetaAccessPackagedPolicy.makeBroker(storage: .init(load: { nil }, save: { _ in }))
        let status = try await broker.exchange(.status, [:], process: process)
        if BetaAccessPackagedPolicy.requiresActivation {
            XCTAssertTrue(["unavailable", "activation_required"].contains(status["state"]?.string))
        } else {
            XCTAssertEqual(status, ["state": .string("unrestricted")])
        }
        XCTAssertFalse(BetaAccessPackagedPolicy.validatesPackage(build: "0"))
        var requirement: SecRequirement?
        XCTAssertEqual(
            SecRequirementCreateWithString(BetaAccessPackagedPolicy.brokerSigningRequirement as CFString, [], &requirement),
            errSecSuccess
        )
        XCTAssertNotNil(requirement)
    }

    private func awaitBrokerStart(_ client: CompanionBrokerIPCClient, requestID: UUID) async throws -> CompanionBrokerReply {
        for _ in 0..<50 {
            do { return try await client.request(operation: BetaBrokerOperation.status.rawValue, requestID: requestID) }
            catch let error as CompanionBoundaryError where error.code == "broker_starting" {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        throw CocoaError(.executableLoad)
    }

    private func awaitRevocation(_ client: CompanionBrokerIPCClient) async throws -> BetaAccessSnapshot {
        for _ in 0..<100 {
            let status = try await client.betaAccessStatus()
            if status.state == .revoked { return status }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CocoaError(.executableLoad)
    }

    private func expectFailure<T>(
        _ code: String, file: StaticString = #filePath, line: UInt = #line, action: () async throws -> T
    ) async {
        do {
            _ = try await action()
            XCTFail("Expected broker failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? CompanionBoundaryError)?.code, code, file: file, line: line)
        }
    }
}

private final class BrokerTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1
    func read() -> UInt64 { lock.withLock { value } }
    func advance(_ seconds: UInt64) { lock.withLock { value += seconds } }
}

private actor BetaBrokerWireFixture: BetaNativeActivationTransport {
    static let time: UInt64 = 1_800_000_000
    static let redirect = URL(string: "http://127.0.0.1:49151/droidally/callback")!
    private let signingKey: Curve25519.Signing.PrivateKey
    private let flowID = encodeBase64URL(Data(repeating: 1, count: 16))
    private let activation = encodeBase64URL(Data(repeating: 2, count: 16))
    private let challenge = encodeBase64URL(Data(repeating: 3, count: 16))
    private let nonce = encodeBase64URL(Data(repeating: 4, count: 32))
    private let code = encodeBase64URL(Data(repeating: 5, count: 32))
    private var install: String?
    private var state: String?
    private var flows = 0
    private var activationBodies: [Data] = []
    private var renewalRoutes: [String] = []

    init(signingKey: Curve25519.Signing.PrivateKey) { self.signingKey = signingKey }

    func callback(badState: Bool = false) throws -> URL {
        let actual = try XCTUnwrap(state)
        return URL(string: Self.redirect.absoluteString + "?code=" + code + "&state=" + (badState ? nonce : actual))!
    }
    func activationRequests() -> [Data] { activationBodies }
    func flowRequests() -> Int { flows }
    func renewalRequests() -> [String] { renewalRoutes }

    func send(_ request: URLRequest) async throws -> BetaNativeHTTPResponse {
        let url = try XCTUnwrap(request.url)
        let body = try XCTUnwrap(request.httpBody)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        var output: [String: Any] = [:]
        var time = Self.time
        var status = 200
        switch url.lastPathComponent {
        case "flows":
            flows += 1
            state = try XCTUnwrap(input["state"] as? String)
            let raw = try XCTUnwrap(input["installation_public_key"] as? String)
            let publicKey = try XCTUnwrap(decodeBase64URL(raw))
            install = encodeBase64URL(Data(SHA256.hash(data: publicKey)))
            output = [
                "flow_id": flowID, "proof_nonce": nonce, "expires_at": time + 600,
                "authorize_url": "https://sloopworks.com/droidally/beta/activate?flow=" + flowID,
            ]
        case "activate":
            activationBodies.append(body)
            XCTAssertEqual(input["code"] as? String, code)
            if activationBodies.count == 1 {
                status = 503
            } else {
                var claims = try subject(time: time, revision: 1)
                claims["channel"] = "beta"
                claims["jti"] = challenge
                claims["nbf"] = time
                claims["exp"] = time + 172_800
                claims["beta_ends_at"] = time + 172_800
                claims["min_build"] = 948
                output = [
                    "activation_id": activation,
                    "lease": try sign(claims, type: "droidally-beta-lease+jwt"),
                    "refresh_after": time + 86_400,
                ]
            }
        case "challenges":
            renewalRoutes.append("challenges")
            time += 86_401
            output = ["challenge_id": challenge, "nonce": nonce, "expires_at": time + 100]
        case "renew":
            renewalRoutes.append("renew")
            try await Task.sleep(for: .milliseconds(50))
            time += 86_401
            var claims = try subject(time: time, revision: 2)
            claims["request_id"] = try XCTUnwrap(input["request_id"])
            claims["decision"] = "revoked"
            output = ["status": try sign(claims, type: "droidally-access-status+jwt")]
        default:
            throw CocoaError(.featureUnsupported)
        }
        return BetaNativeHTTPResponse(
            url: url, statusCode: status, contentType: "application/json", serverTime: time,
            body: try JSONSerialization.data(withJSONObject: output)
        )
    }

    private func subject(time: UInt64, revision: UInt64) throws -> [String: Any] {
        [
            "v": 1, "iss": BetaNativeActivationClient.origin, "aud": "droidally-desktop",
            "sub": activation, "installation": try XCTUnwrap(install), "iat": time, "revision": revision,
        ]
    }

    private func sign(_ fields: [String: Any], type: String) throws -> String {
        let header = ["alg": "Ed25519", "typ": type, "kid": "beta-test"]
        let head = encodeBase64URL(try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
        let payload = encodeBase64URL(try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]))
        let input = head + "." + payload
        return input + "." + encodeBase64URL(try signingKey.signature(for: Data(input.utf8)))
    }
}
