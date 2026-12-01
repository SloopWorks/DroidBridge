import Darwin
import Foundation
import XCTest
@testable import DroidAllyCore

final class CompanionCommandPollTests: XCTestCase {
    func testAnonymousXPCDeliversByteBoundFIFOAcrossRepeatedPolls() async throws {
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        let device = UUID().uuidString.lowercased()
        var registry = try registered(owner: owner, device: device)
        let expected = try (0..<8).map { index in
            if [2, 5, 7].contains(index) {
                return try registry.enqueue(id: UUID().uuidString, deviceID: device, kind: "diagnostics_request", payload: [:])
            }
            // Exercise escaping with payloads that individually fit the phone's
            // payload bound, plus one maximum-length text accepted by the Mac.
            let text = index == 4
                ? String(repeating: "雪", count: 21_844) + "/\\\"\(index)"
                : String(repeating: "a", count: 33_000) + String(repeating: "/\\\"", count: 5_000) + "雪\(index)"
            XCTAssertLessThanOrEqual(text.utf8.count, 65_536)
            return try registry.enqueue(id: UUID().uuidString, deviceID: device, kind: "share_text", payload: ["action": .string("copy"), "text": .string(text)])
        }
        let expectedWire = try expected.map(wire)
        let pollID = UUID()
        XCTAssertGreaterThan(try replySize(id: pollID, values: expectedWire), CompanionBrokerIPC.maximumBytes)
        try await withMailbox(device: device, registry: journalObject(registry)) { client, _ in
            var delivered = 0
            var pageCount = 0
            let pollPayload: [String: CompanionJSON] = ["generation": .number(1)]
            while delivered < expected.count {
                pageCount += 1
                let poll = try await client.request(operation: "command_poll", payload: pollPayload, requestID: pollID)
                let page = try XCTUnwrap(poll.data["commands"]?.array)
                XCTAssertFalse(page.isEmpty)
                guard !page.isEmpty else { break }
                XCTAssertLessThanOrEqual(try JSONEncoder().encode(poll).count, CompanionBrokerIPC.maximumBytes)
                XCTAssertEqual(page, Array(expectedWire[delivered..<delivered + page.count]))
                delivered += page.count
                if delivered < expectedWire.count {
                    XCTAssertGreaterThan(try replySize(id: pollID, values: page + [expectedWire[delivered]]), CompanionBrokerIPC.maximumBytes)
                }
                let retryBeforeAdmission = try await client.request(operation: "command_poll", payload: pollPayload, requestID: pollID)
                XCTAssertEqual(retryBeforeAdmission.data["commands"]?.array, page)
                for row in page {
                    let id = try XCTUnwrap(row.object?["id"]?.string)
                    let admissionPayload: [String: CompanionJSON] = ["generation": .number(1), "command_id": .string(id)]
                    let admissionID = UUID()
                    let first = try await client.request(operation: "command_admit", payload: admissionPayload, requestID: admissionID)
                    let duplicate = try await client.request(operation: "command_admit", payload: admissionPayload, requestID: admissionID)
                    XCTAssertEqual(first.data["execution_granted"]?.bool, true)
                    XCTAssertEqual(duplicate.data["execution_granted"]?.bool, false)
                    var ack = admissionPayload
                    ack["status"] = .string("applied")
                    _ = try await client.request(operation: "command_ack", payload: ack)
                }
            }
            XCTAssertEqual(delivered, expected.count)
            XCTAssertGreaterThan(pageCount, 1)
            let empty = try await client.request(operation: "command_poll", payload: pollPayload, requestID: pollID)
            XCTAssertEqual(empty.data["commands"]?.array, [])
        }
    }

    func testSingleCommandExactBoundaryAndCompactRejectionAcrossReload() throws {
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        let device = UUID().uuidString.lowercased(), commandID = UUID()
        let initial = try registered(owner: owner, device: device)
        let now = Date(timeIntervalSinceReferenceDate: 200_000)
        let bootID = UUID().uuidString
        func enqueue(_ registry: inout CompanionBrokerRegistry, text: String) throws -> CompanionBrokerCommand {
            try registry.enqueue(id: commandID.uuidString, deviceID: device, kind: "share_text", payload: ["text": .string(text), "action": .string("copy")], now: now, nowMS: 1_000, bootID: bootID)
        }
        var probe = initial
        let emptyText = try enqueue(&probe, text: "")
        let padding = CompanionBrokerIPC.maximumBytes - (try replySize(id: commandID, values: [wire(emptyText)]))
        let fits = String(repeating: "x", count: padding)
        var exact = initial
        let accepted = try enqueue(&exact, text: fits)
        XCTAssertEqual(accepted.status, "accepted")
        XCTAssertEqual(try replySize(id: commandID, values: [wire(accepted)]), CompanionBrokerIPC.maximumBytes)

        var oversized = initial
        let body = fits + "x"
        let rejected = try enqueue(&oversized, text: body)
        XCTAssertEqual(rejected.status, "rejected")
        XCTAssertEqual(rejected.result["code"]?.string, "command_payload_too_large")
        XCTAssertTrue(rejected.result["message"]?.string?.contains("Shorten") == true)
        XCTAssertTrue(rejected.payload.isEmpty)
        let bytes = try JSONEncoder().encode(oversized)
        XCTAssertLessThan(bytes.count, 4_096)
        var reloaded = try JSONDecoder().decode(CompanionBrokerRegistry.self, from: bytes)
        XCTAssertEqual(try enqueue(&reloaded, text: body).status, "rejected")
        XCTAssertThrowsError(try enqueue(&reloaded, text: fits)) { error in
            XCTAssertEqual((error as? CompanionBoundaryError)?.code, "request_conflict")
        }
        let receipt = try reloaded.admit(id: commandID.uuidString, owner: owner, generation: 1, nowMS: 1_001, bootID: bootID)
        XCTAssertEqual(receipt.status, "rejected")
        XCTAssertNotEqual(receipt.admitted, true)
    }

    func testAnonymousXPCRejectsLegacyUndeliverableRowWithoutBlockingItsSuccessor() async throws {
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        let device = UUID().uuidString.lowercased()
        var registry = try registered(owner: owner, device: device)
        let legacy = try registry.enqueue(id: UUID().uuidString, deviceID: device, kind: "share_text", payload: ["text": .string("previously queued")])
        let next = try registry.enqueue(id: UUID().uuidString, deviceID: device, kind: "diagnostics_request", payload: [:])
        var journal = try journalObject(registry)
        var rows = try XCTUnwrap(journal["commands"] as? [[String: Any]])
        rows[0]["payload"] = ["text": String(repeating: "\"", count: 135_000)]
        journal["commands"] = rows
        try await withMailbox(device: device, registry: journal) { client, stateURL in
            let poll = try await client.request(operation: "command_poll", payload: ["generation": .number(1)])
            let ids = poll.data["commands"]?.array?.compactMap { $0.object?["id"]?.string }
            XCTAssertEqual(ids, [next.id])
            // The poll reply must follow persistence of the rejection.
            let storage = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
            let persisted = try XCTUnwrap(storage["registry"] as? [String: Any])
            let persistedRows = try XCTUnwrap(persisted["commands"] as? [[String: Any]])
            let persistedLegacy = try XCTUnwrap(persistedRows.first { $0["id"] as? String == legacy.id })
            XCTAssertEqual(persistedLegacy["status"] as? String, "rejected")
            XCTAssertEqual((persistedLegacy["result"] as? [String: String])?["code"], "command_payload_too_large")
            XCTAssertTrue((persistedLegacy["payload"] as? [String: Any])?.isEmpty == true)
            let refusal = try await client.request(operation: "command_admit", payload: ["command_id": .string(legacy.id), "generation": .number(1)])
            XCTAssertEqual(refusal.data["status"]?.string, "rejected")
            XCTAssertEqual(refusal.data["execution_granted"]?.bool, false)
        }
    }

    private func registered(owner: CompanionBrokerOwner, device: String) throws -> CompanionBrokerRegistry {
        var registry = CompanionBrokerRegistry()
        try registry.publish(owner: owner, generation: 1, role: "launcher", deviceID: device, serial: "qa-command-poll", values: [])
        return registry
    }
    private func journalObject(_ registry: CompanionBrokerRegistry) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(registry)) as? [String: Any])
    }
    private func wire(_ command: CompanionBrokerCommand) throws -> CompanionJSON {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONDecoder().decode(CompanionJSON.self, from: encoder.encode(command))
    }
    private func replySize(id: UUID, values: [CompanionJSON]) throws -> Int {
        try JSONEncoder().encode(CompanionBrokerReply(requestID: id, data: ["commands": .array(values)])).count
    }
    private func withMailbox(device: String, registry: [String: Any], _ run: (CompanionBrokerIPCClient, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("command-page-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let state: [String: Any] = [
            "macID": UUID().uuidString, "inbox": [], "registry": registry,
            "devices": [["deviceID": device, "name": "Command queue test", "aliases": ["qa-command-poll"], "preferredSerial": "qa-command-poll",
                         "trustID": UUID().uuidString.lowercased(), "sequence": 0, "profile": "balanced", "exportSelection": [:], "enabled": true]]
        ]
        let stateURL = root.appendingPathComponent("state.json")
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        let paths = ManagedAppsPaths(privateRoot: root.appendingPathComponent("Managed.noindex"), activeRoot: root.appendingPathComponent("Apps"))
        let nonce = UUID().uuidString
        let service = CompanionBrokerService(directory: root, nonce: nonce, automaticReconnect: false, managedPaths: paths)
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }
        let client = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: nonce)
        do {
            for _ in 0..<40 {
                do { _ = try await client.request(operation: "status"); break }
                catch let error as CompanionBoundaryError where error.code == "broker_starting" {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            try await run(client, stateURL)
        } catch {
            await client.invalidate()
            await service.shutdown()
            throw error
        }
        await client.invalidate()
        await service.shutdown()
    }
}
