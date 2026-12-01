import XCTest
import Foundation
import Darwin
import DroidAllyCore
@testable import DroidAllyStreaming

final class SessionRecoveryTests: XCTestCase {
    @MainActor
    func testRecoveryScopesExactDeadOwnerResourcesAndRetainsOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let calls = root.appendingPathComponent("calls")
        let adb = root.appendingPathComponent("adb")
        let fixtures = root.appendingPathComponent("receipts")
        let script = """
        #!/bin/sh
        echo "$*" >> '\(calls.path)'
        if [ "$1" = "devices" ]; then
          printf 'List of devices attached\nqa-dead device\n[fe80::12%%en0]:37129 device\nqa-live device\nqa-offline offline\n'
        elif [ "$1" = "forward" ]; then
          echo 'qa-dead tcp:12345 localabstract:scrcpy_1234abcd'
          echo 'qa-dead tcp:23456 localabstract:scrcpy_7654abcd'
          echo 'other-device tcp:34567 localabstract:scrcpy_1234abcd'
          echo '[fe80::12%en0]:37129 tcp:45678 localabstract:scrcpy_1234abc1'
        elif [ "$2" = "qa-offline" ]; then
          echo offline >&2
          exit 1
        fi
        """
        try script.write(to:adb,atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:adb.path)
        let dead = SessionReceipt(ownerPID:Int32.max,serial:"qa-dead",scid:"1234abcd")
        let ipv6 = SessionReceipt(ownerPID:Int32.max,serial:"[fe80::12%en0]:37129",scid:"1234abc1")
        let live = SessionReceipt(ownerPID:getpid(),serial:"qa-live",scid:"1234abce")
        let offline = SessionReceipt(ownerPID:Int32.max,serial:"qa-offline",scid:"1234abcf")
        let malformed = SessionReceipt(ownerPID:Int32.max,serial:"qa-dead",scid:"../bad")
        let deadURL = try dead.save(directory:fixtures)
        let ipv6URL = try ipv6.save(directory:fixtures)
        let liveURL = try live.save(directory:fixtures)
        let offlineURL = try offline.save(directory:fixtures)
        let malformedURL = fixtures.appendingPathComponent("invalid.json")
        try JSONEncoder().encode(malformed).write(to:malformedURL)
        let tools = Toolchain(adb:adb.path,scrcpy:"/unused",server:"/unused")
        let messages = await BridgeSession.recoverAbandonedSessions(toolchain:tools,receiptsDirectory:fixtures)
        let output = try String(contentsOf:calls)
        XCTAssertTrue(output.contains("-s qa-dead forward --remove tcp:12345"))
        XCTAssertTrue(output.contains("-s qa-dead shell rm -f /data/local/tmp/droidally-1234abcd.jar"))
        XCTAssertTrue(output.contains("-s [fe80::12%en0]:37129 forward --remove tcp:45678"))
        XCTAssertTrue(output.contains("-s [fe80::12%en0]:37129 shell rm -f /data/local/tmp/droidally-1234abc1.jar"))
        XCTAssertFalse(output.contains("--remove tcp:23456"))
        XCTAssertFalse(output.contains("--remove tcp:34567"))
        XCTAssertFalse(output.contains("qa-live"))
        XCTAssertFalse(output.contains("-s qa-offline"))
        XCTAssertFalse(output.contains("../bad"))
        XCTAssertFalse(FileManager.default.fileExists(atPath:deadURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:ipv6URL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:liveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:offlineURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:malformedURL.path))
        XCTAssertEqual(messages.filter{$0.hasPrefix("Recovered")}.count,2)
        XCTAssertEqual(messages.filter{$0.hasPrefix("Deferred")}.count,1)
    }

    func testUnrelatedReceiptsDoNotKeepAnEligibleSessionOutOfTheBatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-recovery-batch-\(UUID().uuidString)")
        let receipts = root.appendingPathComponent("receipts")
        let adb = root.appendingPathComponent("adb")
        let calls = root.appendingPathComponent("calls")
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...80 {
            let device = index.isMultiple(of: 2) ? "qa-live" : "qa-offline"
            let owner = device == "qa-live" ? getpid() : Int32.max
            let identity = String(format: "%08x", index)
            _ = try SessionReceipt(ownerPID: owner, serial: device, scid: identity).save(directory: receipts)
        }
        // Rewrite the last directory entry in place. The old prefix counted it
        // after its cap regardless of the filesystem's enumeration order.
        let files = try FileManager.default.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil)
        let eligible = try XCTUnwrap(files.last)
        let session = SessionReceipt(ownerPID: Int32.max, serial: "qa-healthy", scid: eligible.deletingPathExtension().lastPathComponent)
        try JSONEncoder().encode(session).write(to: eligible)
        let script = """
        #!/bin/sh
        printf '%s\n' "$*" >> '\(calls.path)'
        case "$1" in
          devices) printf 'List of devices attached\nqa-healthy device\nqa-offline offline\n';;
          forward|-s) ;;
          *) exit 99;;
        esac
        """
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let tools = Toolchain(adb: adb.path, scrcpy: "/unused", server: "/unused")
        _ = await BridgeSession.recoverAbandonedSessions(toolchain: tools, receiptsDirectory: receipts)
        let commands = try String(contentsOf: calls, encoding: .utf8).components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(commands, ["devices -l", "forward --list", "-s qa-healthy shell rm -f \(session.remote)"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: receipts.path).count, 79)
        XCTAssertFalse(FileManager.default.fileExists(atPath: eligible.path))
    }

    func testGlobalBudgetStopsAnInFlightCommandAndRetainsRemainingReceipts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-recovery-deadline-\(UUID().uuidString)")
        let receipts = root.appendingPathComponent("receipts")
        let adb = root.appendingPathComponent("adb")
        let calls = root.appendingPathComponent("calls")
        try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for identity in ["10000001", "10000002"] {
            _ = try SessionReceipt(ownerPID: Int32.max, serial: "qa-slow", scid: identity).save(directory: receipts)
        }
        let script = """
        #!/bin/sh
        printf '%s\n' "$*" >> '\(calls.path)'
        case "$1" in
          devices) printf 'List of devices attached\nqa-slow device\n';;
          forward) exec /bin/sleep 30;;
          *) exit 99;;
        esac
        """
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let tools = Toolchain(adb: adb.path, scrcpy: "/unused", server: "/unused")
        let start = ProcessInfo.processInfo.systemUptime
        let messages = await BridgeSession.recoverAbandonedSessions(toolchain: tools, receiptsDirectory: receipts, timeBudget: 2)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 2.5)
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "devices -l\nforward --list\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: receipts.path).count, 2)
        XCTAssertTrue(messages.contains { $0.contains("time") && $0.hasPrefix("Deferred") })
    }

    func testReusedPIDDoesNotProtectAbandonedSessionAndExactLiveOwnerIsKept() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-owner-recovery-\(UUID().uuidString)")
        let receipts = root.appendingPathComponent("receipts")
        let calls = root.appendingPathComponent("calls")
        let adb = root.appendingPathComponent("fixture-tool")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = try XCTUnwrap(CompanionBrokerOwner.live(getpid()))
        XCTAssertGreaterThan(current.start, 1)
        let abandoned = SessionReceipt(ownerPID: current.pid, serial: "fixture-reused", scid: "1111aaaa", ownerStart: current.start - 1)
        let live = SessionReceipt(ownerPID: current.pid, serial: "fixture-live", scid: "1111bbbb", ownerStart: current.start)
        let legacy = SessionReceipt(ownerPID: current.pid, serial: "fixture-legacy", scid: "1111cccc")
        let abandonedURL = try abandoned.save(directory: receipts)
        let liveURL = try live.save(directory: receipts)
        let legacyURL = try legacy.save(directory: receipts)
        XCTAssertEqual(try JSONDecoder().decode(SessionReceipt.self, from: Data(contentsOf: liveURL)).ownerStart, current.start)
        XCTAssertNil(try JSONDecoder().decode(SessionReceipt.self, from: Data(contentsOf: legacyURL)).ownerStart)
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(calls.path)'
        case "$*" in
          'devices -l') printf 'List of devices attached\\nfixture-reused device\\nfixture-live device\\nfixture-legacy device\\n' ;;
          'forward --list') printf 'fixture-reused tcp:42000 localabstract:scrcpy_1111aaaa\\nfixture-live tcp:42001 localabstract:scrcpy_1111bbbb\\nfixture-legacy tcp:42002 localabstract:scrcpy_1111cccc\\n' ;;
          '-s fixture-reused forward --remove tcp:42000' | '-s fixture-reused shell rm -f /data/local/tmp/droidally-1111aaaa.jar') ;;
          *) exit 90 ;;
        esac
        """
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let tools = Toolchain(adb: adb.path, scrcpy: "/usr/bin/false", server: "/usr/bin/false")
        let messages = await BridgeSession.recoverAbandonedSessions(toolchain: tools, receiptsDirectory: receipts)
        XCTAssertEqual(messages, ["Recovered abandoned session 1111aaaa on fixture-reused."])
        let commands = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(commands, ["devices -l", "forward --list", "-s fixture-reused forward --remove tcp:42000",
                                  "-s fixture-reused shell rm -f /data/local/tmp/droidally-1111aaaa.jar"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testReceiptValidationRejectsTraversalAndShellCharacters() {
        for scid in ["../bad","ffffffff","1234abcd;rm","1234ABCd",""] { XCTAssertFalse(SessionReceipt(ownerPID:123,serial:"qa",scid:scid).valid) }
        XCTAssertFalse(SessionReceipt(ownerPID:1,serial:"qa",scid:"1234abcd").valid)
        XCTAssertFalse(SessionReceipt(ownerPID:123,serial:"qa;reboot",scid:"1234abcd").valid)
        XCTAssertTrue(SessionReceipt(ownerPID:123,serial:"emulator-5580",scid:"1234abcd").valid)
        XCTAssertFalse(SessionReceipt(ownerPID: 123, serial: "emulator-5580", scid: "1234abcd", ownerStart: 0).valid)
    }
}
