import Darwin
import Foundation
import XCTest
@testable import DroidAllyCore

final class CompanionLocalStopTests: XCTestCase {
    private struct Phone {
        let id: String
        let trust: String
        let aliases = ["broker-fixture-usb", "broker-fixture-wifi"]
        let enabled: Bool

        init(enabled: Bool, id: String = UUID().uuidString.lowercased(), trust: String = UUID().uuidString.lowercased()) {
            self.enabled = enabled
            self.id = id
            self.trust = trust
        }

        var saved: [String: Any] {
            ["deviceID": id, "trustID": trust, "name": "Private fixture phone", "aliases": aliases,
             "preferredSerial": aliases[0], "enabled": enabled, "sequence": 0, "profile": "balanced", "exportSelection": [:]]
        }
    }

    private func withBroker(_ phone: Phone, registry: CompanionBrokerRegistry = .init(),
                            _ action: (CompanionBrokerIPCClient, NSXPCListenerEndpoint, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-local-stop-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appendingPathComponent("state.json")
        let registryObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registry))
        let initial: [String: Any] = ["macID": UUID().uuidString, "devices": [phone.saved], "registry": registryObject, "inbox": []]
        try JSONSerialization.data(withJSONObject: initial).write(to: state)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.path)
        let paths = ManagedAppsPaths(privateRoot: directory.appendingPathComponent("Managed.noindex"), activeRoot: directory.appendingPathComponent("Apps"))
        let nonce = UUID().uuidString
        let service = CompanionBrokerService(directory: directory, nonce: nonce, automaticReconnect: false, managedPaths: paths)
        let listener = NSXPCListener.anonymous(); listener.delegate = service; listener.resume()
        let client = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: nonce)
        do {
            for attempt in 0..<50 {
                do { _ = try await client.request(operation: "status"); break }
                catch let error as CompanionBoundaryError where error.code == "broker_starting" && attempt < 49 {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            try await action(client, listener.endpoint, state)
        } catch {
            await client.invalidate(); listener.invalidate(); await service.shutdown()
            throw error
        }
        await client.invalidate(); listener.invalidate(); await service.shutdown()
    }

    private func row(_ session: UUID) -> [String: CompanionJSON] {
        ["session_id": .string(session.uuidString), "package_name": .string("com.sloopworks.local.stop.fixture"),
         "label": .string("Owned fixture app"), "backend": .string("native"), "phase": .string("running")]
    }

    private func publish(_ client: CompanionBrokerIPCClient, phone: Phone, sessions: [UUID], generation: Int = 1,
                         commandProtocol: Int = 2, supportsLocal: Bool = true) async throws {
        _ = try await client.request(operation: "session_publish", payload: ["device_id": .string(phone.id),
            "serial": .string(phone.aliases[0]), "role": .string("wrapper"), "generation": .number(Double(generation)),
            "command_protocol": .number(Double(commandProtocol)), "supports_local_session_stop": .bool(supportsLocal),
            "sessions": .array(sessions.map { .object(row($0)) })])
    }

    private func stopPayload(phone: Phone, session: UUID, owner: CompanionBrokerOwner, generation: Int = 1) -> [String: CompanionJSON] {
        ["device_id": .string(phone.id), "session_id": .string(session.uuidString.lowercased()),
         "expected_trust_id": .string(phone.trust), "expected_generation": .number(Double(generation)),
         "expected_owner": .object(["pid": .number(Double(owner.pid)), "start": .number(Double(owner.start))])]
    }

    private func expect(_ code: String, _ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected broker error \(code)", file: file, line: line) }
        catch { XCTAssertEqual((error as? CompanionBoundaryError)?.code, code, file: file, line: line) }
    }

    func testPairedDisabledPhonePublishesAndGrantsExactLocalStopThroughRealIPC() async throws {
        let phone = Phone(enabled: false), session = UUID(), sibling = UUID()
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        try await withBroker(phone) { client, endpoint, state in
            let initial = try await client.request(operation: "status")
            XCTAssertEqual(initial.data["supports_local_session_stop"]?.bool, true)
            XCTAssertEqual(initial.data["devices"]?.array?.first?.object?["connected"]?.bool, false)
            await expect("unverified_alias") { try await self.publish(client, phone: phone, sessions: [session], supportsLocal: false) }
            await expect("unverified_alias") { try await self.publish(client, phone: phone, sessions: [session], commandProtocol: 1) }
            try await publish(client, phone: phone, sessions: [session, sibling])
            let registered = try await client.request(operation: "status")
            let rows = try XCTUnwrap(registered.data["sessions"]?.array)
            XCTAssertEqual(rows.count, 2)
            for value in rows {
                let row = try XCTUnwrap(value.object)
                XCTAssertEqual(row["local_stop_supported"]?.bool, true)
                XCTAssertEqual(row["owner_command_protocol"]?.number, 2)
                XCTAssertEqual(row["owner"]?.object?["pid"]?.number, Double(owner.pid))
                XCTAssertEqual(row["owner"]?.object?["start"]?.number, Double(owner.start))
            }

            let target = stopPayload(phone: phone, session: session, owner: owner)
            let wrongNonce = CompanionBrokerIPCClient(endpoint: endpoint, nonce: "invalid-local-stop-fixture-nonce")
            await expect("unauthorized_ipc") { _ = try await wrongNonce.request(operation: "host_stop_session", payload: target) }
            await wrongNonce.invalidate()
            let requestID = UUID()
            let queued = try await client.request(operation: "host_stop_session", payload: target, requestID: requestID)
            let retried = try await client.request(operation: "host_stop_session", payload: target, requestID: requestID)
            XCTAssertEqual(queued.data, retried.data)
            XCTAssertEqual(queued.data["status"]?.string, "accepted")
            let polled = try await client.request(operation: "command_poll", payload: ["generation": .number(1)])
            let commands = try XCTUnwrap(polled.data["commands"]?.array)
            XCTAssertEqual(commands.count, 1)
            let pending = try XCTUnwrap(commands.first?.object)
            XCTAssertNil(pending["local_session_stop"])
            XCTAssertNil(pending["local_stop_trust_id"])
            XCTAssertEqual(pending["payload"]?.object, ["session_id": .string(session.uuidString)])
            let commandID = requestID.uuidString.lowercased()
            let admissionPayload: [String: CompanionJSON] = ["command_id": .string(commandID), "generation": .number(1)]
            let admissionID = UUID()
            let admitted = try await client.request(operation: "command_admit", payload: admissionPayload, requestID: admissionID)
            XCTAssertEqual(admitted.data["execution_granted"]?.bool, true)
            XCTAssertEqual(admitted.data["local_session_stop"]?.object, ["device_id": .string(phone.id),
                           "session_id": .string(session.uuidString), "trust_id": .string(phone.trust),
                           "aliases": .array(phone.aliases.map(CompanionJSON.string))])
            let replayed = try await client.request(operation: "command_admit", payload: admissionPayload, requestID: admissionID)
            XCTAssertEqual(replayed.data["execution_granted"]?.bool, false)
            XCTAssertNil(replayed.data["local_session_stop"])
            let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            let registry = try XCTUnwrap(saved["registry"] as? [String: Any])
            let journalRows = try XCTUnwrap(registry["commands"] as? [[String: Any]])
            let command = try XCTUnwrap(journalRows.first { $0["id"] as? String == commandID })
            XCTAssertEqual(command["localStopTrustID"] as? String, phone.trust)
            XCTAssertEqual(command["phoneReceiptSuppressed"] as? Bool, true)
            let completed = try await client.request(operation: "command_ack", payload: ["command_id": .string(commandID),
                "generation": .number(1), "status": .string("applied"), "result": .object(["phase": .string("stopped")])])
            XCTAssertEqual(completed.data["status"]?.string, "applied")
            try await publish(client, phone: phone, sessions: [sibling])
            let final = try await client.request(operation: "status")
            XCTAssertEqual(final.data["sessions"]?.array?.compactMap { $0.object?["session_id"]?.string }, [sibling.uuidString])
        }
    }

    func testLocalStopRejectsStaleRowsAndCallerSuppliedScope() async throws {
        let phone = Phone(enabled: true), session = UUID()
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        try await withBroker(phone) { client, _, _ in
            try await publish(client, phone: phone, sessions: [session])
            let target = stopPayload(phone: phone, session: session, owner: owner)
            var staleTrust = target; staleTrust["expected_trust_id"] = .string(UUID().uuidString)
            await expect("trust_changed") { _ = try await client.request(operation: "host_stop_session", payload: staleTrust) }
            let staleOwner = CompanionBrokerOwner(pid: owner.pid, start: owner.start + 1)
            await expect("session_unavailable") { _ = try await client.request(operation: "host_stop_session", payload: self.stopPayload(phone: phone, session: session, owner: staleOwner)) }
            await expect("session_unavailable") { _ = try await client.request(operation: "host_stop_session", payload: self.stopPayload(phone: phone, session: session, owner: owner, generation: 2)) }
            var suppliedScope = target; suppliedScope["aliases"] = .array([.string("unrelated-phone")])
            await expect("invalid_request") { _ = try await client.request(operation: "host_stop_session", payload: suppliedScope) }
            let queued = try await client.request(operation: "host_stop_session", payload: target)
            let id = try XCTUnwrap(queued.data["request_id"]?.string)
            try await publish(client, phone: phone, sessions: [session], generation: 2)
            await expect("stale_owner") { _ = try await client.request(operation: "command_admit", payload: ["command_id": .string(id), "generation": .number(1)]) }
            let replaced = try await client.request(operation: "command_status", payload: ["device_id": .string(phone.id), "request_id": .string(id)])
            XCTAssertEqual(replaced.data["status"]?.string, "rejected")
            let current = stopPayload(phone: phone, session: session, owner: owner, generation: 2)
            let another = try await client.request(operation: "host_stop_session", payload: current)
            let pendingID = try XCTUnwrap(another.data["request_id"]?.string)
            try await publish(client, phone: phone, sessions: [], generation: 2)
            await expect("session_unavailable") { _ = try await client.request(operation: "command_admit", payload: ["command_id": .string(pendingID), "generation": .number(2)]) }
        }
    }

    func testOrdinaryCommandPayloadAndLegacyOwnerCannotAuthorizeOfflineStop() async throws {
        let phone = Phone(enabled: true), session = UUID()
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        var registry = CompanionBrokerRegistry()
        try registry.publish(owner: owner, generation: 1, role: "wrapper", deviceID: phone.id, serial: phone.aliases[0], values: [row(session)])
        let command = try registry.enqueue(id: UUID().uuidString, deviceID: phone.id, kind: "stop_session", payload: [
            "session_id": .string(session.uuidString), "local_session_stop": .object(["aliases": .array([.string("unrelated-phone")])])])
        try await withBroker(phone, registry: registry) { client, _, _ in
            let status = try await client.request(operation: "status")
            let row = try XCTUnwrap(status.data["sessions"]?.array?.first?.object)
            XCTAssertEqual(row["owner_command_protocol"]?.number, 2)
            XCTAssertEqual(row["local_stop_supported"]?.bool, false)
            await expect("owner_update_required") { _ = try await client.request(operation: "host_stop_session", payload: self.stopPayload(phone: phone, session: session, owner: owner)) }
            let ordinary = try await client.request(operation: "command_admit", payload: ["command_id": .string(command.id), "generation": .number(1)])
            XCTAssertEqual(ordinary.data["execution_granted"]?.bool, true)
            XCTAssertNil(ordinary.data["local_session_stop"])
            try await publish(client, phone: phone, sessions: [session], commandProtocol: 1)
            let older = try await client.request(operation: "status")
            XCTAssertEqual(older.data["sessions"]?.array?.first?.object?["owner_command_protocol"]?.number, 1)
            XCTAssertEqual(older.data["sessions"]?.array?.first?.object?["local_stop_supported"]?.bool, false)
        }
    }

    func testDurableLocalScopeWorksWithoutSideListAndSettlesOnTrustChange() async throws {
        let phone = Phone(enabled: false), session = UUID(), requestID = UUID()
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        var registry = CompanionBrokerRegistry()
        try registry.publish(owner: owner, generation: 1, role: "wrapper", deviceID: phone.id, serial: phone.aliases[0],
                             values: [row(session)], supportsLocalSessionStop: true)
        let original = try registry.enqueueLocalStop(requestID: requestID, deviceID: phone.id, sessionID: session, expectedOwner: owner,
            expectedGeneration: 1, trustID: phone.trust, aliases: phone.aliases, phoneOnline: false)
        XCTAssertTrue(registry.isLocalStop(requestID: original.id))
        XCTAssertEqual(original.phoneReceiptSuppressed, true)
        XCTAssertThrowsError(try registry.enqueue(id: original.id, deviceID: phone.id, kind: "stop_session", payload: original.payload)) {
            XCTAssertEqual(($0 as? CompanionBoundaryError)?.code, "request_conflict")
        }
        try await withBroker(phone, registry: registry) { client, _, _ in
            // The seed journal contains the queued command and omits localCommands.
            await expect("request_conflict") {
                _ = try await client.request(operation: "host_command", payload: ["device_id": .string(phone.id), "kind": .string("stop_session"), "payload": .object(original.payload)], requestID: requestID)
            }
            let granted = try await client.request(operation: "command_admit", payload: ["command_id": .string(original.id), "generation": .number(1)])
            XCTAssertEqual(granted.data["execution_granted"]?.bool, true)
            XCTAssertEqual(granted.data["local_session_stop"]?.object?["trust_id"]?.string, phone.trust)
        }
        let replacement = Phone(enabled: true, id: phone.id)
        registry.retireLocalStops(deviceID: replacement.id, retainingTrust: replacement.trust)
        try await withBroker(replacement, registry: registry) { client, _, _ in
            let receipt = try await client.request(operation: "command_status", payload: ["device_id": .string(phone.id), "request_id": .string(original.id)])
            XCTAssertEqual(receipt.data["status"]?.string, "rejected")
            XCTAssertEqual(receipt.data["result"]?.object?["code"]?.string, "trust_changed")
            XCTAssertTrue(receipt.data["result"]?.object?["message"]?.string?.contains("Refresh Sessions") == true)
        }
    }

    func testLocalStopUsesExactOwnerAndExpiresAtItsOriginalDeadline() throws {
        let phone = Phone(enabled: true), session = UUID(), requestID = UUID(), bootID = UUID().uuidString
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        var registry = CompanionBrokerRegistry()
        try registry.publish(owner: owner, generation: 1, role: "wrapper", deviceID: phone.id, serial: phone.aliases[0],
                             values: [row(session)], supportsLocalSessionStop: true)
        let command = try registry.enqueueLocalStop(requestID: requestID, deviceID: phone.id, sessionID: session, expectedOwner: owner,
            expectedGeneration: 1, trustID: phone.trust, aliases: phone.aliases, phoneOnline: false, nowMS: 1_000, bootID: bootID)
        let replay = try registry.enqueueLocalStop(requestID: requestID, deviceID: phone.id, sessionID: session, expectedOwner: owner,
            expectedGeneration: 1, trustID: phone.trust, aliases: phone.aliases, phoneOnline: false, nowMS: 15_000, bootID: bootID)
        XCTAssertEqual(replay.continuousDeadline?.expiresMS, command.continuousDeadline?.expiresMS)
        let wrongProcess = CompanionBrokerOwner(pid: owner.pid, start: owner.start + 1)
        XCTAssertThrowsError(try registry.admit(id: command.id, owner: wrongProcess, generation: 1, nowMS: 2_000, bootID: bootID)) {
            XCTAssertEqual(($0 as? CompanionBoundaryError)?.code, "stale_owner")
        }
        XCTAssertThrowsError(try registry.admit(id: command.id, owner: owner, generation: 1, nowMS: 31_000, bootID: bootID)) {
            XCTAssertEqual(($0 as? CompanionBoundaryError)?.code, "command_expired")
        }
    }
}
