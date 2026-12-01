import Foundation
import Network

/// Listens only for the browser handoff. The broker validates the OAuth state,
/// exchanges the code and decides whether access has been granted.
public final class BetaActivationLoopback: @unchecked Sendable {
    public static let callbackPath = "/droidally/callback"
    private static let returnPath = "/droidally/return"
    private static let maximumHeaderBytes = 4_096
    private static let maximumConnections = 8

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.sloopworks.droidally.beta-loopback")
    private let onCallback: @Sendable (URL) -> Void
    // Mutable state is confined to queue.
    private var starting: CheckedContinuation<URL, Error>?
    private var started = false
    private var stopped = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    public init(onCallback: @escaping @Sendable (URL) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        self.onCallback = onCallback
    }

    public func start() async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.stopped, !self.started else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.started = true
                    self.starting = continuation
                    self.listener.stateUpdateHandler = { [weak self] state in
                        self?.handleListenerState(state)
                    }
                    self.listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    self.listener.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self, self.starting != nil else { return }
                        self.stopOnQueue()
                    }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    public func stop() {
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        starting?.resume(throwing: CancellationError())
        starting = nil
        listener.cancel()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let starting, let port = listener.port?.rawValue,
                  port > 0, let url = URL(string: "http://127.0.0.1:\(port)\(Self.callbackPath)")
            else { return }
            self.starting = nil
            starting.resume(returning: url)
        case .failed(let error):
            starting?.resume(throwing: error)
            starting = nil
            stopOnQueue()
        case .cancelled:
            stopOnQueue()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < Self.maximumConnections,
              case let .hostPort(host, _) = connection.endpoint,
              case let .ipv4(address) = host, address == .loopback,
              let port = listener.port?.rawValue else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.close(id) }
        receive(id, port: port, data: Data())
    }

    private func receive(_ id: ObjectIdentifier, port: UInt16, data: Data) {
        guard let connection = connections[id] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumHeaderBytes - data.count) {
            [weak self] bytes, _, ended, error in
            guard let self, self.connections[id] != nil else { return }
            var request = data
            if let bytes { request.append(bytes) }
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let headers = request[..<end.lowerBound]
                let response = Self.parse(headers, port: port)
                self.respond(id, response: response)
            } else if ended || error != nil || request.count >= Self.maximumHeaderBytes {
                self.respond(id, response: .missing)
            } else {
                self.receive(id, port: port, data: request)
            }
        }
    }

    private enum Reply {
        case callback(URL)
        case returnPage
        case missing
    }

    private static func parse(_ bytes: Data, port: UInt16) -> Reply {
        guard let head = String(data: bytes, encoding: .ascii) else { return .missing }
        let lines = head.components(separatedBy: "\r\n")
        guard let request = lines.first else { return .missing }
        let parts = request.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1" else { return .missing }

        let expectedHost = "127.0.0.1:\(port)"
        var sawHost = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .missing }
            let name = line[..<colon].lowercased()
            switch name {
            case "host":
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !sawHost, value == expectedHost else { return .missing }
                sawHost = true
            case "content-length", "transfer-encoding":
                return .missing
            default:
                break
            }
        }
        guard sawHost else { return .missing }
        let path = String(parts[1])
        if path == Self.returnPath { return .returnPage }
        let prefix = Self.callbackPath + "?"
        guard path.utf8.count <= 230, path.hasPrefix(prefix) else { return .missing }
        let fields = path.dropFirst(prefix.count).split(separator: "&", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return .missing }
        var names = Set<Substring>()
        for field in fields {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, ["code", "state"].contains(pair[0]), names.insert(pair[0]).inserted,
                  pair[1].utf8.count == 43, pair[1].utf8.allSatisfy(isBase64URL)
            else { return .missing }
        }
        guard let url = URL(string: "http://" + expectedHost + path) else { return .missing }
        return .callback(url)
    }

    private static func isBase64URL(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    private func respond(_ id: ObjectIdentifier, response: Reply) {
        guard let connection = connections[id] else { return }
        let status: String
        let location: String
        let body: String
        switch response {
        case .callback:
            status = "303 See Other"
            location = "Location: \(Self.returnPath)\r\n"
            body = ""
        case .returnPage:
            status = "200 OK"
            location = ""
            body = """
            <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
            <title>Return to DroidAlly</title><main><h1>Return to DroidAlly</h1>
            <p>DroidAlly will finish checking your beta access. You can close this tab.</p></main></html>
            """
        case .missing:
            status = "404 Not Found"
            location = ""
            body = ""
        }
        let reply = "HTTP/1.1 \(status)\r\n\(location)Content-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\nX-Content-Type-Options: nosniff\r\n\r\n\(body)"
        connection.send(content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in self?.close(id) })
        if case .callback(let url) = response { onCallback(url) }
    }

    private func close(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)?.cancel()
    }
}
