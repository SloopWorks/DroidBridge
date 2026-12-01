import Darwin
import Foundation
import XCTest
@testable import DroidAllyCore

final class CompanionForwardRecoveryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let receipts: URL
        let locks: URL
        let tool: URL
        let calls: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("droidally-forward-recovery-\(UUID().uuidString)")
            receipts = root.appendingPathComponent("Receipts.noindex")
            locks = root.appendingPathComponent("Locks.noindex")
            tool = root.appendingPathComponent("fixture-tool")
            calls = root.appendingPathComponent("calls")
            for directory in [receipts, locks] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let script = """
            #!/bin/sh
            root='\(root.path)'
            printf '%s\\n' "$*" >> "$root/calls"
            if [ "$*" = 'forward --list' ]; then
              cat "$root/listing"
            elif [ "$1" = '-s' ] && [ "$3" = 'forward' ] && [ "$4" = '--remove' ]; then
              if [ "$2" = 'fixture-offline' ] && [ -f "$root/slow" ]; then
                touch "$root/entered"
                exec /bin/sleep 30
              fi
              if [ "$2" = 'fixture-offline' ] && [ -f "$root/unavailable" ]; then exit 1; fi
            else exit 90; fi
            """
            try script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        }

        func seed(_ rows: [(serial: String, port: Int, owner: Int32)]) throws -> [URL] {
            for index in rows.indices { try Data().write(to: receipts.appendingPathComponent("receipt-\(index).json")) }
            // Pin the order used by this filesystem without relying on its
            // enumeration order. Rewrite existing entries in place.
            let files = try FileManager.default.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil)
            for (file, row) in zip(files, rows) {
                let bytes = try JSONEncoder().encode(["owner": CompanionJSON.number(Double(row.owner)), "port": .number(Double(row.port)), "serial": .string(row.serial)])
                try bytes.write(to: file)
                let lock = try openPort(row.port)
                close(lock)
            }
            let listing = rows.map { "\($0.serial) tcp:\($0.port) tcp:37841" }.joined(separator: "\n")
            try setListing(listing)
            return files
        }

        func setListing(_ text: String) throws {
            try (text + "\n").write(to: root.appendingPathComponent("listing"), atomically: true, encoding: .utf8)
        }
        func openPort(_ port: Int) throws -> Int32 {
            let descriptor = open(locks.appendingPathComponent("\(port).lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw BridgeError.message("Missing fixture port lock.") }
            return descriptor
        }
        func flag(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name)) }
        func clear(_ name: String) throws { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
        var commands: [String] {
            ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func recover(budget: TimeInterval = 5) async throws {
            try await CompanionForward.recoverAbandoned(adbPath: tool.path, receipts: receipts, locks: locks, timeBudget: budget)
        }
    }

    func testFailureDefersOnlyThatPhoneAndNextSweepRetriesItsReceipts() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let dead = Int32.max
        let rows = try fixture.seed([("fixture-offline", 46_000, dead), ("fixture-offline", 46_002, dead),
                                     ("fixture-healthy", 46_001, dead), ("fixture-live", 46_003, getpid()),
                                     ("fixture-held", 46_004, dead)])
        let held = try fixture.openPort(46_004)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        try fixture.flag("unavailable")

        try await fixture.recover()
        XCTAssertTrue(fixture.exists(rows[0]))
        XCTAssertTrue(fixture.exists(rows[1]))
        XCTAssertFalse(fixture.exists(rows[2]))
        XCTAssertEqual(fixture.commands, ["forward --list", "-s fixture-offline forward --remove tcp:46000",
                                          "forward --list", "-s fixture-healthy forward --remove tcp:46001"])

        try fixture.clear("unavailable")
        try await fixture.recover()
        XCTAssertFalse(fixture.exists(rows[0]))
        XCTAssertFalse(fixture.exists(rows[1]))
        XCTAssertTrue(fixture.exists(rows[3]))
        XCTAssertTrue(fixture.exists(rows[4]))
        XCTAssertFalse(fixture.commands.contains { $0.contains("fixture-live") || $0.contains("fixture-held") })
    }

    func testAmbiguousExactTupleIsRetainedAndForeignListenersAreUntouched() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try fixture.seed([("fixture-ambiguous", 46_000, Int32.max), ("fixture-replaced", 46_001, Int32.max)])
        try fixture.setListing("""
        fixture-ambiguous tcp:46000 tcp:37841
        fixture-other tcp:46000 localabstract:scrcpy_01234567
        fixture-other tcp:46001 tcp:37841
        """)
        try await fixture.recover()
        XCTAssertTrue(fixture.exists(rows[0]))
        XCTAssertFalse(fixture.exists(rows[1]))
        XCTAssertEqual(fixture.commands, ["forward --list", "forward --list"])
    }

    func testVerySlowReceiptUsesOnlyRemainingSweepBudget() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try fixture.seed([("fixture-offline", 46_000, Int32.max), ("fixture-healthy", 46_001, Int32.max)])
        try fixture.flag("slow")
        let began = ContinuousClock.now
        try await fixture.recover(budget: 1)
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(1.5))
        XCTAssertTrue(rows.allSatisfy(fixture.exists))
        XCTAssertEqual(fixture.commands, ["forward --list", "-s fixture-offline forward --remove tcp:46000"])
        try fixture.clear("slow")
        try await fixture.recover()
        XCTAssertFalse(rows.contains(where: fixture.exists))
    }

    func testCancellationReapsPendingCommandAndKeepsReceiptsForRetry() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let rows = try fixture.seed([("fixture-offline", 46_000, Int32.max), ("fixture-healthy", 46_001, Int32.max)])
        try fixture.flag("slow")
        let pending = Task { try await fixture.recover() }
        let marker = fixture.root.appendingPathComponent("entered")
        let deadline = ContinuousClock.now + .seconds(1)
        while !fixture.exists(marker), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(fixture.exists(marker))
        pending.cancel()
        switch await pending.result {
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        case .success: XCTFail("A cancelled sweep acknowledged recovery")
        }
        XCTAssertTrue(rows.allSatisfy(fixture.exists))
        XCTAssertEqual(fixture.commands, ["forward --list", "-s fixture-offline forward --remove tcp:46000"])
        let released = try fixture.openPort(46_000)
        defer { close(released) }
        XCTAssertEqual(flock(released, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(flock(released, LOCK_UN), 0)
        try fixture.clear("slow")
        try await fixture.recover()
        XCTAssertFalse(rows.contains(where: fixture.exists))
    }
}
