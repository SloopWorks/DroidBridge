import Foundation
import Darwin
import Security

/// Small same-user control messages. Screen frames, PCM and phone credentials never cross this API.
public enum CompanionBrokerIPC {
    public static var serviceName: String { "com.sloopworks.droidally.broker" + (CompanionQAScope.current.map { ".qa." + $0.serviceSuffix } ?? "") }
    public static var launchAgentURL: URL {
        let directory = CompanionQAScope.current?.launchAgentDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return directory.appendingPathComponent(serviceName + ".plist")
    }
    public static let maximumBytes = 262_144
    public static var directory: URL { if let scope = CompanionQAScope.current { return scope.brokerDirectory }; return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DroidAlly/CompanionBroker", isDirectory: true) }
    public static var nonceURL: URL { directory.appendingPathComponent("ipc-nonce") }
    public static func prepareDirectory(_ url: URL = directory) throws {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            try makeDirectory(url)
            guard lstat(url.path, &st) == 0 else { throw CompanionBoundaryError("unsafe_ipc_directory", "Companion storage is unavailable.") }
        }
        guard st.st_uid == geteuid(), (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & 0o077 == 0 else { throw CompanionBoundaryError("unsafe_ipc_directory", "Companion storage must be a private directory owned by this user.") }
    }
    private static func makeDirectory(_ url: URL) throws {
        // Set permissions during creation so another process never validates a
        // newly published directory before its mode is applied.
        let path = url.path
        if mkdir(path, 0o700) == 0 || errno == EEXIST { return }
        let error = errno
        let parent = url.deletingLastPathComponent()
        guard error == ENOENT, parent.path != path else { throw CompanionBoundaryError("unsafe_ipc_directory", "Companion storage is unavailable.") }
        try makeDirectory(parent)
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw CompanionBoundaryError("unsafe_ipc_directory", "Companion storage is unavailable.") }
    }
    public static func nonce(create: Bool = false) throws -> String {
        try prepareDirectory()
        if create {
            let fd = open(nonceURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                defer { close(fd) }
                var random = [UInt8](repeating: 0, count: 32)
                guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw CompanionBoundaryError("random_unavailable", "Secure random generation failed.") }
                let bytes = Array(Data(random).base64EncodedString().utf8)
                guard write(fd, bytes, bytes.count) == bytes.count else { throw CompanionBoundaryError("ipc_unavailable", "Companion IPC setup failed.") }
            } else if errno != EEXIST { throw CompanionBoundaryError("ipc_unavailable", "Companion IPC setup failed.") }
        }
        let fd = open(nonceURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw CompanionBoundaryError("broker_unavailable", "Start DroidAlly to install the companion connection service.", retryable: true) }
        defer { close(fd) }
        var st = stat(); guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0, st.st_size == 44 else { throw CompanionBoundaryError("unsafe_ipc_nonce", "Companion IPC credentials have unsafe permissions.") }
        var bytes = [UInt8](repeating: 0, count: 45)
        guard read(fd, &bytes, bytes.count) == 44, let value = String(bytes: bytes.prefix(44), encoding: .utf8) else { throw CompanionBoundaryError("unsafe_ipc_nonce", "Companion IPC credentials are invalid.") }
        return value
    }
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

public struct CompanionBrokerRequest: Codable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let nonce: String
    public let operation: String
    public let payload: [String: CompanionJSON]
    public init(operation: String, payload: [String: CompanionJSON] = [:], requestID: UUID = UUID(), nonce: String) {
        version = 1; self.requestID = requestID; self.nonce = nonce; self.operation = operation; self.payload = payload
    }
}
public struct CompanionBrokerFailure: Codable, Sendable {
    public let code: String; public let message: String; public let retryable: Bool
    public init(_ error: CompanionBoundaryError) { code = error.code; message = String(error.message.prefix(512)); retryable = error.retryable }
}
public struct CompanionBrokerReply: Codable, Sendable {
    public let requestID: UUID
    public let status: String
    public let data: [String: CompanionJSON]
    public let error: CompanionBrokerFailure?
    public init(requestID: UUID, status: String = "ok", data: [String: CompanionJSON] = [:], error: CompanionBoundaryError? = nil) {
        self.requestID = requestID; self.status = error == nil ? status : "error"; self.data = data; self.error = error.map(CompanionBrokerFailure.init)
    }
}
@objc public protocol CompanionBrokerXPCProtocol {
    func exchange(_ request: Data, reply: @escaping (Data) -> Void)
}

/// Keeps one XPC connection so process identity and owner generation remain stable.
public actor CompanionBrokerIPCClient {
    private var connection: NSXPCConnection?
    private var connectionGeneration = UUID()
    private let serviceName: String
    private let explicitNonce: String?
    public init(serviceName: String = CompanionBrokerIPC.serviceName) { self.serviceName = serviceName; explicitNonce = nil }
    public init(endpoint: NSXPCListenerEndpoint, nonce: String) {
        serviceName = CompanionBrokerIPC.serviceName; explicitNonce = nonce
        let c = NSXPCConnection(listenerEndpoint: endpoint)
        c.remoteObjectInterface = NSXPCInterface(with: CompanionBrokerXPCProtocol.self); c.resume(); connection = c
    }
    public func request(operation: String, payload: [String: CompanionJSON] = [:], requestID: UUID = UUID()) async throws -> CompanionBrokerReply {
        try Task.checkCancellation()
        let request = CompanionBrokerRequest(operation: operation, payload: payload, requestID: requestID, nonce: try explicitNonce ?? CompanionBrokerIPC.nonce())
        let bytes = try JSONEncoder().encode(request)
        guard bytes.count <= CompanionBrokerIPC.maximumBytes else { throw CompanionBoundaryError("payload_too_large", "Companion operation exceeds its byte limit.") }
        if connection == nil {
            let c = NSXPCConnection(machServiceName: serviceName)
            if BetaAccessPackagedPolicy.requiresActivation {
                c.setCodeSigningRequirement(BetaAccessPackagedPolicy.brokerSigningRequirement)
            }
            c.remoteObjectInterface = NSXPCInterface(with: CompanionBrokerXPCProtocol.self)
            let generation = UUID(); connectionGeneration = generation
            c.interruptionHandler = { [weak self] in Task { await self?.clearConnection(generation) } }
            c.invalidationHandler = { [weak self] in Task { await self?.clearConnection(generation) } }
            c.resume(); connection = c
        }
        guard let connection else { throw CompanionBoundaryError("broker_unavailable", "Companion service is unavailable.", retryable: true) }
        let gate = CompanionBrokerReplyGate()
        let output: Data = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else { return }
                let proxy = connection.remoteObjectProxyWithErrorHandler { _ in gate.fail() } as? CompanionBrokerXPCProtocol
                guard let proxy else { gate.fail(); return }
                proxy.exchange(bytes) { gate.finish($0) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 35) { gate.fail() }
            }
        }, onCancel: {
            guard gate.cancel() else { return }
            Task.detached { [weak self] in _ = try? await self?.request(operation: "cancel", payload: ["request_id": .string(requestID.uuidString)]) }
        })
        guard output.count <= CompanionBrokerIPC.maximumBytes else { throw CompanionBoundaryError("response_too_large", "Companion service response exceeds its byte limit.") }
        let result = try JSONDecoder().decode(CompanionBrokerReply.self, from: output)
        guard result.requestID == requestID else { throw CompanionBoundaryError("receipt_mismatch", "Companion service returned an unrelated receipt.") }
        if let error = result.error { throw CompanionBoundaryError(error.code, error.message, retryable: error.retryable) }
        return result
    }
    public func icon(deviceID: String, hash: String) async throws -> Data {
        var result = Data(); var offset = 0
        repeat {
            let response = try await request(operation: "icon", payload: ["device_id": .string(deviceID), "hash": .string(hash), "offset": .number(Double(offset))])
            guard let encoded = response.data["bytes"]?.string, let bytes = Data(base64Encoded: encoded), bytes.count <= 65_536,
                  let total = response.data["total_bytes"]?.number, total >= 0, total <= 262_144,
                  let next = response.data["next_offset"]?.number, next == Double(offset + bytes.count), Int(next) <= Int(total), !bytes.isEmpty else { throw CompanionBoundaryError("invalid_icon", "Invalid companion icon chunk.") }
            result.append(bytes); offset += bytes.count
            if offset == Int(total) { break }
        } while offset < 262_144
        guard CompanionClient.sha256(result) == hash else { throw CompanionBoundaryError("invalid_icon", "Companion icon integrity check failed.") }
        return result
    }
    private func clearConnection(_ generation: UUID) { if connectionGeneration == generation { connection?.invalidate(); connection = nil; connectionGeneration = UUID() } }
    public func invalidate() { connection?.invalidate(); connection = nil; connectionGeneration = UUID() }
}

extension CompanionBrokerIPCClient {
    public func betaAccessStatus() async throws -> BetaAccessSnapshot {
        try await betaSnapshot(.status)
    }

    public func betaAdmitSession() async throws -> BetaAccessSnapshot {
        try await betaSnapshot(.admit)
    }

    public func betaStartActivation(callbackURL: URL) async throws -> BetaActivationStart {
        let reply = try await request(
            operation: BetaBrokerOperation.start.rawValue, payload: ["callback_url": .string(callbackURL.absoluteString)]
        )
        guard Set(reply.data.keys) == ["flow_id", "authorization_url", "expires_at"],
              let rawID = reply.data["flow_id"]?.string, let id = UUID(uuidString: rawID),
              let rawURL = reply.data["authorization_url"]?.string, rawURL.utf8.count <= 128,
              let url = URL(string: rawURL), url.absoluteString == rawURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let flow = components.queryItems?.first?.value,
              BetaNativeActivationClient.isBinary(flow, length: 16),
              rawURL == BetaNativeActivationClient.origin + "/droidally/beta/activate?flow=" + flow,
              let expiresAt = betaUnixTime(reply.data["expires_at"])
        else { throw invalidBetaReply }
        return .init(flowID: id, authorizationURL: url, expiresAt: expiresAt)
    }

    public func betaFinishActivation(flowID: UUID, callbackURL: URL) async throws -> BetaAccessSnapshot {
        try await betaSnapshot(.finish, fields: [
            "flow_id": .string(flowID.uuidString), "callback_url": .string(callbackURL.absoluteString),
        ])
    }

    public func betaCancelActivation(flowID: UUID) async throws {
        let reply = try await request(
            operation: BetaBrokerOperation.cancel.rawValue, payload: ["flow_id": .string(flowID.uuidString)]
        )
        guard reply.data.isEmpty else { throw invalidBetaReply }
    }

    private func betaSnapshot(
        _ operation: BetaBrokerOperation, fields: [String: CompanionJSON] = [:]
    ) async throws -> BetaAccessSnapshot {
        let reply = try await request(operation: operation.rawValue, payload: fields)
        guard let raw = reply.data["state"]?.string, let state = BetaAccessState(rawValue: raw) else {
            throw invalidBetaReply
        }
        if state == .active {
            guard reply.data.count == 2, let expiresAt = betaUnixTime(reply.data["expires_at"]) else {
                throw invalidBetaReply
            }
            return .init(state, expiresAt: expiresAt)
        }
        guard reply.data.count == 1 else { throw invalidBetaReply }
        return .init(state)
    }

    private func betaUnixTime(_ value: CompanionJSON?) -> UInt64? {
        guard let number = value?.number, (1...9_007_199_254_740_991).contains(number) else { return nil }
        return UInt64(exactly: number)
    }

    private var invalidBetaReply: CompanionBoundaryError {
        .init("invalid_beta_reply", "The Mac could not verify the DroidAlly activation status.", retryable: true)
    }
}

final class CompanionBrokerReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var completed = false
    func install(_ value: CheckedContinuation<Data, Error>) -> Bool {
        lock.lock()
        guard !completed else {
            lock.unlock()
            value.resume(throwing: CancellationError())
            return false
        }
        continuation = value
        lock.unlock()
        return true
    }
    func finish(_ data: Data) { lock.lock(); guard !completed else { lock.unlock(); return }; completed = true; let c = continuation; continuation = nil; lock.unlock(); c?.resume(returning: data) }
    func fail() { lock.lock(); guard !completed else { lock.unlock(); return }; completed = true; let c = continuation; continuation = nil; lock.unlock(); c?.resume(throwing: CompanionBoundaryError("broker_unavailable", "Companion service did not respond. Retry the connection.", retryable: true)) }
    func cancel() -> Bool {
        lock.lock()
        guard !completed else { lock.unlock(); return false }
        completed = true
        let value = continuation
        continuation = nil
        lock.unlock()
        value?.resume(throwing: CancellationError())
        return value != nil
    }
}
