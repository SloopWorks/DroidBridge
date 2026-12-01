import XCTest
@testable import DroidAllyCore

final class CompanionInboxClearTests: XCTestCase {
    func testScopedInboxClearRefusesAReplacementPairingAndClearsOnlyTheExactOfflineInbox() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-inbox-clear-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let device = UUID().uuidString.lowercased()
        let otherDevice = UUID().uuidString.lowercased()
        let trust = UUID().uuidString.lowercased()
        let otherTrust = UUID().uuidString.lowercased()
        let oldTrust = UUID().uuidString.lowercased()
        func phone(_ id: String, trust: String, serial: String) -> [String: Any] {
            ["deviceID": id, "trustID": trust, "name": "Offline fixture", "aliases": [serial], "preferredSerial": serial,
             "sequence": 0, "profile": "balanced", "exportSelection": [:], "enabled": false]
        }
        func item(_ id: String, trust: String) -> [String: Any] {
            ["id": UUID().uuidString.lowercased(), "deviceID": id, "trustID": trust, "kind": "share_text",
             "created": Date().timeIntervalSinceReferenceDate, "payload": ["text": "Private fixture"]]
        }
        let state: [String: Any] = ["macID": UUID().uuidString,
            "devices": [phone(device, trust: trust, serial: "fixture-1"), phone(otherDevice, trust: otherTrust, serial: "fixture-2")],
            "registry": ["hosts": [], "sessions": [], "commands": []],
            "inbox": [item(device, trust: trust), item(device, trust: oldTrust), item(otherDevice, trust: otherTrust)]]
        let journal = root.appendingPathComponent("state.json")
        try JSONSerialization.data(withJSONObject: state).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        let paths = ManagedAppsPaths(privateRoot: root.appendingPathComponent("Managed.noindex"), activeRoot: root.appendingPathComponent("Apps"))
        let engine = CompanionBrokerEngine(directory: root, automaticReconnect: false, managedPaths: paths)
        let owner = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        await engine.start()

        func request(_ operation: String, _ target: String, expected: String? = nil) async -> CompanionBrokerReply {
            var payload: [String: CompanionJSON] = ["device_id": .string(target)]
            if let expected { payload["expected_trust_id"] = .string(expected) }
            return await engine.exchange(.init(operation: operation, payload: payload, requestID: UUID(), nonce: "inbox-clear-test"), owner: owner)
        }

        let rejected = await request("inbox_clear_scoped", device, expected: oldTrust)
        let missing = await request("inbox_clear_scoped", device)
        let afterRefusal = await request("inbox_list", device)
        let accepted = await request("inbox_clear_scoped", device, expected: trust)
        let cleared = await request("inbox_list", device)
        let remaining = await request("inbox_list", otherDevice)
        await engine.shutdown()

        XCTAssertEqual(rejected.error?.code, "trust_changed")
        XCTAssertNotNil(missing.error)
        XCTAssertEqual(afterRefusal.data["items"]?.array?.count, 2)
        XCTAssertNil(accepted.error)
        XCTAssertEqual(accepted.data["status"]?.string, "cleared")
        XCTAssertEqual(cleared.data["items"]?.array?.count, 0)
        XCTAssertEqual(remaining.data["items"]?.array?.count, 1)
    }
}
