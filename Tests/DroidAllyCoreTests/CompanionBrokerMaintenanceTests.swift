#if DEBUG
import Darwin
import Foundation
import XCTest
@testable import DroidAllyCore

final class CompanionBrokerMaintenanceTests: XCTestCase {
    private struct Phone {
        let serial: String
        let peer: BrokerAdmissionTLSPeer

        var savedDevice: [String: Any] {
            ["deviceID": peer.deviceID, "name": "Maintenance fixture", "aliases": [serial], "preferredSerial": serial,
             "trustID": peer.trustID, "epoch": peer.deviceID, "sequence": 0, "profile": "responsive",
             "exportSelection": [:], "enabled": true]
        }
    }
    private struct Fixture {
        let broker: CompanionBrokerEngine
        let state: URL
        let owner: CompanionBrokerOwner

        func request(_ operation: String, _ payload: [String: CompanionJSON] = [:]) async -> CompanionBrokerReply {
            await broker.exchange(.init(operation: operation, payload: payload, nonce: "maintenance-fixture"), owner: owner)
        }
        func connect(_ phone: Phone) async throws {
            let reply = await request("connect", ["serial": .string(phone.serial)])
            XCTAssertNil(reply.error)
            XCTAssertEqual(reply.data["paired"]?.bool, true)
        }
        func device(_ phone: Phone) async -> [String: CompanionJSON]? {
            let reply = await request("status")
            return reply.data["devices"]?.array?.compactMap(\.object).first { $0["device_id"]?.string == phone.peer.deviceID }
        }
        func readJournal() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        }
    }
    private final class JournalCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func observe(_ point: String) { lock.withLock { counts[point, default: 0] += 1 } }
        func count(_ point: String) -> Int { lock.withLock { counts[point, default: 0] } }
    }

    private func fixture(
        phones: [Phone] = [], commands: [[String: Any]] = [], aggregates: [[String: Any]] = [],
        discover: Bool = false, counter: JournalCounter? = nil,
        _ action: (Fixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("broker-maintenance-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        defer { for phone in phones { try? CompanionCredentialStore.remove(deviceID: phone.peer.deviceID) } }
        for phone in phones {
            let peer = phone.peer
            try CompanionCredentialStore.save(.init(deviceID: peer.deviceID, trustID: peer.trustID, credential: String(repeating: "A", count: 43), serverPin: peer.serverPin))
        }
        let endpoints = Dictionary(uniqueKeysWithValues: phones.map { ($0.serial, $0.peer.url) })
        let visible = phones.map { AndroidDevice(serial: $0.serial, model: "Maintenance fixture") }
        let listDevices: (@Sendable () async throws -> [AndroidDevice])?
        if discover { listDevices = { visible } } else { listDevices = nil }
        let hooks = CompanionBrokerTestingHooks(endpoint: { serial in
            guard let url = endpoints[serial] else { throw CompanionBoundaryError("fixture_endpoint", "No isolated peer for this fixture serial.") }
            return url
        }, discoverDevices: listDevices, fault: { counter?.observe($0) })
        let state = root.appendingPathComponent("state.json")
        let initial: [String: Any] = [
            "macID": UUID().uuidString, "devices": phones.map(\.savedDevice), "inbox": [], "stopAll": aggregates,
            "registry": ["hosts": [], "sessions": [], "commands": commands]
        ]
        try JSONSerialization.data(withJSONObject: initial).write(to: state)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.path)
        let paths = ManagedAppsPaths(privateRoot: root.appendingPathComponent("Managed.noindex"), activeRoot: root.appendingPathComponent("Apps"))
        let broker = CompanionBrokerEngine(directory: root, automaticReconnect: discover, managedPaths: paths, testingHooks: hooks)
        let box = Fixture(broker: broker, state: state, owner: try XCTUnwrap(CompanionBrokerOwner.live(getpid())))
        await broker.start()
        do { try await action(box); await broker.shutdown() }
        catch { await broker.shutdown(); throw error }
    }

    private func terminal(_ id: String, deviceID: String) -> [String: Any] {
        ["id": id, "deviceID": deviceID, "kind": "open_app", "payload": [:], "owner": ["pid": getpid(), "start": 1],
         "generation": 1, "expires": Date().timeIntervalSinceReferenceDate, "status": "applied", "result": ["verified": true]]
    }

    private func waitFor(_ message: String, milliseconds: Double = 2200, until predicate: () async throws -> Bool) async throws {
        let deadline = CompanionClock.nowMS() + milliseconds
        repeat {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        } while CompanionClock.nowMS() < deadline
        XCTFail(message)
        throw CompanionBoundaryError("fixture_timeout", message)
    }

    func testBlockedHeartbeatAndOfflineReceiptBacklogCannotStarveAnOnlinePhone() async throws {
        let slow = Phone(serial: "qa-maint-slow", peer: try .init(blockedPath: "/v1/state"))
        let healthy = Phone(serial: "qa-maint-healthy", peer: try .init(heartbeat: true))
        defer { slow.peer.releaseBlocked(); slow.peer.close(); healthy.peer.close() }
        let id = UUID().uuidString.lowercased()
        let offline = UUID().uuidString.lowercased()
        let backlog = (0..<16).map { _ in terminal(UUID().uuidString.lowercased(), deviceID: offline) }
        try await fixture(phones: [slow, healthy], commands: backlog + [terminal(id, deviceID: healthy.peer.deviceID)]) { box in
            try await box.connect(slow)
            try await waitFor("Slow peer must hold its state request") { slow.peer.blockedRequestSeen }
            let start = CompanionClock.nowMS()
            try await box.connect(healthy)
            let path = "/v1/commands/\(id)/receipt"
            try await waitFor("Healthy peer must receive a state and terminal receipt before the slow peer unblocks") {
                guard healthy.peer.requestedPaths.contains(path), !healthy.peer.stateBodies.isEmpty else { return false }
                let registry = try box.readJournal()["registry"] as? [String: Any]
                let commands = registry?["commands"] as? [[String: Any]]
                return commands?.first { $0["id"] as? String == id }?["receiptDelivered"] as? Bool == true
            }
            print("Healthy pinned peer published state and persisted its receipt in \(Int(CompanionClock.nowMS() - start)) ms while another peer was blocked and 16 receipts were offline")
            XCTAssertEqual(healthy.peer.requestedPaths.filter { $0 == path }.count, 1)
            XCTAssertEqual(slow.peer.requestedPaths.filter { $0 == "/v1/state" }.count, 1)
        }
    }

    func testBlockedAggregateReceiptCannotStopHealthyPeerMaintenance() async throws {
        let aggregateID = UUID().uuidString.lowercased()
        let path = "/v1/commands/\(aggregateID)/receipt"
        let slow = Phone(serial: "qa-maint-aggregate", peer: try .init(blockedPath: path))
        let healthy = Phone(serial: "qa-maint-other", peer: try .init(heartbeat: true))
        defer { slow.peer.releaseBlocked(); slow.peer.close(); healthy.peer.close() }
        let aggregate: [String: Any] = ["id": aggregateID, "deviceID": slow.peer.deviceID, "children": [],
                                        "expires": Date().timeIntervalSinceReferenceDate, "delivered": false, "phoneReceipt": true]
        try await fixture(phones: [slow, healthy], aggregates: [aggregate]) { box in
            try await box.connect(slow)
            try await waitFor("Slow peer should hold its aggregate terminal receipt") { slow.peer.blockedRequestSeen }
            let persisted = try box.readJournal()["stopAll"] as? [[String: Any]]
            XCTAssertEqual(persisted?.first?["terminalStatus"] as? String, "applied")
            XCTAssertEqual(persisted?.first?["delivered"] as? Bool, false)
            try await box.connect(healthy)
            try await waitFor("Healthy peer should publish while aggregate is unconfirmed") { !healthy.peer.stateBodies.isEmpty }
            XCTAssertEqual(slow.peer.requestedPaths.filter { $0 == path }.count, 1)
        }
    }

    func testAutomaticDiscoveryAdmitsHealthyPeerWhileOtherHelloIsBlockedAndDisconnectWins() async throws {
        let slow = Phone(serial: "qa-reconnect-slow", peer: try .init(blockedPath: "/v1/hello"))
        let healthy = Phone(serial: "qa-reconnect-healthy", peer: try .init())
        defer { slow.peer.releaseBlocked(); slow.peer.close(); healthy.peer.close() }
        try await fixture(phones: [slow, healthy], discover: true) { box in
            try await waitFor("One automatic reconnect should hold its hello") { slow.peer.blockedRequestSeen }
            let start = CompanionClock.nowMS()
            try await waitFor("Another automatic reconnect must complete while hello is blocked") {
                await box.device(healthy)?["connected"]?.bool == true && !healthy.peer.stateBodies.isEmpty
            }
            print("Healthy automatic reconnect and first state publication took \(Int(CompanionClock.nowMS() - start)) ms while another TLS hello was blocked")
            let reply = await box.request("disconnect", ["device_id": .string(slow.peer.deviceID)])
            XCTAssertNil(reply.error)
            slow.peer.releaseBlocked()
            try await Task.sleep(nanoseconds: 650_000_000)
            let disconnected = await box.device(slow)
            XCTAssertEqual(disconnected?["connected"]?.bool, false)
            XCTAssertEqual(disconnected?["enabled"]?.bool, false)
            XCTAssertFalse(slow.peer.requestedPaths.contains("/v1/identity"))
            try await box.connect(slow)
        }
    }

    func testForgetRetiresReceiptButKeepsTheLocalTerminalOutcome() async throws {
        let id = UUID().uuidString.lowercased()
        let receiptPath = "/v1/commands/\(id)/receipt"
        let phone = Phone(serial: "qa-maint-repaired", peer: try .init(blockedPath: receiptPath))
        defer { phone.peer.releaseBlocked(); phone.peer.close() }
        try await fixture(phones: [phone], commands: [terminal(id, deviceID: phone.peer.deviceID)]) { box in
            try await box.connect(phone)
            try await waitFor("The original trust should send its receipt") { phone.peer.blockedRequestSeen }
            let forgotten = await box.request("forget", ["device_id": .string(phone.peer.deviceID)])
            XCTAssertNil(forgotten.error)
            let registry = try box.readJournal()["registry"] as? [String: Any]
            let saved = (registry?["commands"] as? [[String: Any]])?.first { $0["id"] as? String == id }
            XCTAssertEqual(saved?["phoneReceiptSuppressed"] as? Bool, true)
            XCTAssertEqual(saved?["status"] as? String, "applied")
            XCTAssertNotEqual(saved?["receiptDelivered"] as? Bool, true)
            phone.peer.releaseBlocked()
            let initialStates = phone.peer.stateBodies.count
            let started = await box.request("begin_pair", ["serial": .string(phone.serial), "expected_device_id": .string(phone.peer.deviceID),
                                                            "server_pin": .string(phone.peer.serverPin), "secret": .string(String(repeating: "Q", count: 43)),
                                                            "pairing_expires": .number(Date().timeIntervalSince1970.rounded(.down) + 120)])
            XCTAssertNil(started.error)
            let approved = await box.request("poll_pair", ["pairing_id": .string(phone.peer.pairingID.uuidString.lowercased())])
            XCTAssertNil(approved.error)
            XCTAssertEqual(approved.data["status"]?.string, "approved")
            try await waitFor("Replacement connection should publish its own snapshot") { phone.peer.stateBodies.count > initialStates }
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(phone.peer.requestedPaths.filter { $0 == receiptPath }.count, 1)
        }
    }

    func testIdleMaintenanceSkipsJournalEncodingButDetectsExternalReplacementAndUnsafeMode() async throws {
        let counter = JournalCounter()
        try await fixture(counter: counter) { box in
            try await Task.sleep(nanoseconds: 1_100_000_000)
            XCTAssertEqual(counter.count("persist_before_encoding"), 1)
            XCTAssertEqual(counter.count("persist_before_write"), 1)
            print("Idle maintenance ran for 1100 ms with one journal encode and write at startup")
            let bytes = try Data(contentsOf: box.state)
            try bytes.write(to: box.state, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: box.state.path)
            try await waitFor("Maintenance must validate an externally replaced journal") { counter.count("persist_before_write") == 2 }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: box.state.path)
            try await waitFor("Unsafe production journal must fail closed") {
                await box.request("status").error?.code == "broker_storage_unavailable"
            }
        }
    }
}
#endif
