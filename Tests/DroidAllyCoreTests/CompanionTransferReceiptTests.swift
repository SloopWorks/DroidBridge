import XCTest
@testable import DroidAllyCore

#if DEBUG
final class CompanionTransferReceiptTests: XCTestCase {
    private struct Fixture {
        let engine: CompanionBrokerEngine
        let owner: CompanionBrokerOwner
        let peer: BrokerAdmissionTLSPeer
        let serial: String

        func call(_ operation: String, _ payload: [String: CompanionJSON], id: UUID = UUID()) async -> CompanionBrokerReply {
            await engine.exchange(.init(operation: operation, payload: payload, requestID: id, nonce: "transfer-receipt-test"), owner: owner)
        }

        func connect() async {
            let reply = await call("connect", ["serial": .string(serial)])
            XCTAssertNil(reply.error)
            XCTAssertEqual(reply.data["paired"]?.bool, true)
        }
    }

    private func withFixture(_ run: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("transfer-receipt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try BrokerAdmissionTLSPeer()
        defer { peer.close(); try? CompanionCredentialStore.remove(deviceID: peer.deviceID) }
        try CompanionCredentialStore.save(.init(deviceID: peer.deviceID, trustID: peer.trustID, credential: String(repeating: "A", count: 43), serverPin: peer.serverPin))
        let serial = "qa-transfer-receipt"
        let state: [String: Any] = [
            "macID": UUID().uuidString,
            "devices": [["deviceID": peer.deviceID, "name": "Transfer fixture", "aliases": [serial], "preferredSerial": serial,
                         "trustID": peer.trustID, "epoch": peer.deviceID, "sequence": 0, "profile": "balanced", "exportSelection": [:], "enabled": true]],
            "registry": ["hosts": [], "sessions": [], "commands": []],
            "inbox": [["id": UUID().uuidString.lowercased(), "deviceID": peer.deviceID, "kind": "share_text",
                       "created": Date().timeIntervalSinceReferenceDate, "payload": ["text": "Fixture handoff"]]]
        ]
        let stateURL = root.appendingPathComponent("state.json")
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        let paths = ManagedAppsPaths(privateRoot: root.appendingPathComponent("Managed.noindex"), activeRoot: root.appendingPathComponent("Apps"))
        let engine = CompanionBrokerEngine(directory: root, managedPaths: paths, testingHooks: .init(endpoint: { _ in peer.url }))
        await engine.start()
        do {
            try await run(.init(engine: engine, owner: try XCTUnwrap(.live(getpid())), peer: peer, serial: serial))
        } catch {
            await engine.shutdown()
            throw error
        }
        await engine.shutdown()
    }

    func testUnconfirmedReceiptCanRetryExactRequestAndConfirmedReceiptReplays() async throws {
        try await withFixture { fixture in
            let id = UUID(), transfer = UUID().uuidString.lowercased()
            let payload: [String: CompanionJSON] = [
                "device_id": .string(fixture.peer.deviceID), "transfer_id": .string(transfer), "accepted_bytes": .number(23),
                "sha256": .string(String(repeating: "a", count: 64)), "status": .string("downloaded")
            ]
            let unavailable = await fixture.call("transfer_receipt", payload, id: id)
            XCTAssertEqual(unavailable.error?.code, "phone_unavailable")
            XCTAssertTrue(fixture.peer.transferReceiptBodies.isEmpty)

            await fixture.connect()
            var conflicting = payload
            conflicting["accepted_bytes"] = .number(24)
            let conflict = await fixture.call("transfer_receipt", conflicting, id: id)
            XCTAssertEqual(conflict.error?.code, "request_conflict")
            XCTAssertTrue(fixture.peer.transferReceiptBodies.isEmpty)

            try fixture.peer.setTransferReceiptStatus("unavailable")
            let busy = await fixture.call("transfer_receipt", payload, id: id)
            XCTAssertEqual(busy.error?.code, "unavailable")
            try fixture.peer.setTransferReceiptStatus("ready")
            let incomplete = await fixture.call("transfer_receipt", payload, id: id)
            XCTAssertEqual(incomplete.error?.code, "transfer_receipt_mismatch")

            try fixture.peer.setTransferReceiptStatus("downloaded")
            let confirmed = await fixture.call("transfer_receipt", payload, id: id)
            XCTAssertNil(confirmed.error)
            XCTAssertEqual(confirmed.data["transfer_id"]?.string, transfer)
            XCTAssertEqual(confirmed.data["accepted_bytes"]?.number, 23)
            XCTAssertEqual(confirmed.data["status"]?.string, "downloaded")
            XCTAssertEqual(fixture.peer.transferReceiptBodies.count, 3)
            for body in fixture.peer.transferReceiptBodies {
                XCTAssertEqual(body["request_id"] as? String, id.uuidString)
                XCTAssertEqual(body["header_request_id"] as? String, id.uuidString)
                XCTAssertEqual(body["accepted_bytes"] as? Int, 23)
                XCTAssertEqual(body["sha256"] as? String, payload["sha256"]?.string)
            }

            let replay = await fixture.call("transfer_receipt", payload, id: id)
            XCTAssertEqual(replay.data, confirmed.data)
            let completedConflict = await fixture.call("transfer_receipt", conflicting, id: id)
            XCTAssertEqual(completedConflict.error?.code, "request_conflict")
            XCTAssertEqual(fixture.peer.transferReceiptBodies.count, 3)
        }
    }

    func testInboxAndDownloadReadsDoNotReplayOldContent() async throws {
        try await withFixture { fixture in
            let device: [String: CompanionJSON] = ["device_id": .string(fixture.peer.deviceID)]
            let inboxID = UUID()
            let inbox = await fixture.call("inbox_list", device, id: inboxID)
            XCTAssertEqual(inbox.data["items"]?.array?.first?.object?["payload"]?.object?["text"]?.string, "Fixture handoff")
            let cleared = await fixture.call("inbox_clear", device)
            XCTAssertNil(cleared.error)
            let current = await fixture.call("inbox_list", device, id: inboxID)
            XCTAssertEqual(current.data["items"]?.array?.count, 0)

            await fixture.connect()
            var download = device
            download["transfer_id"] = .string(UUID().uuidString.lowercased())
            download["index"] = .number(0)
            let downloadID = UUID()
            let data = await fixture.call("transfer_download", download, id: downloadID)
            XCTAssertEqual(data.data["bytes"]?.string, Data("DroidAlly fixture chunk".utf8).base64EncodedString())
            let disconnected = await fixture.call("disconnect", device)
            XCTAssertNil(disconnected.error)
            let offline = await fixture.call("transfer_download", download, id: downloadID)
            XCTAssertEqual(offline.error?.code, "phone_unavailable")
            XCTAssertTrue(offline.data.isEmpty)
        }
    }

    func testGenericShareRetryPreservesPhoneRequestWithoutBrokerReplay() async throws {
        try await withFixture { fixture in
            await fixture.connect()
            let id = UUID(), payload: [String: CompanionJSON] = [
                "device_id": .string(fixture.peer.deviceID), "kind": .string("share_text"), "payload": .object(["text": .string("Fixture share")])
            ]
            let first = await fixture.call("command", payload, id: id)
            let retry = await fixture.call("command", payload, id: id)
            XCTAssertNil(first.error)
            XCTAssertEqual(retry.data, first.data)
            let bodies = fixture.peer.commandBodies
            XCTAssertEqual(bodies.count, 2)
            XCTAssertEqual(bodies.first?["request_id"] as? String, id.uuidString)
            XCTAssertEqual(bodies.first as NSDictionary?, bodies.last as NSDictionary?)
        }
    }
}
#endif
