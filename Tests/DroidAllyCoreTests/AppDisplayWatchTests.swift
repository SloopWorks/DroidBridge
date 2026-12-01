import XCTest
@testable import DroidAllyStreaming

final class AppDisplayWatchTests: XCTestCase {
    private let package = "com.sloopworks.droidally.testapp7"

    private func snapshot(_ phone: String = "", _ mac: String = "") -> AppDisplayWatch.Snapshot? {
        AppDisplayWatch.Snapshot("""
        ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)
        Display #0 (activities from top to bottom):
        \(phone)
        Display #2 (activities from top to bottom):
        \(mac)
        """, package: package)
    }

    func testConfirmsSameTaskMovedAcrossDisplays() {
        var watch = AppDisplayWatch()
        let task = "    * Hist  #0: ActivityRecord{3c98123 u0 \(package)/.MainActivity t1475}"
        XCTAssertNil(watch.observe(snapshot("", task), ownedDisplay: 2))
        XCTAssertNil(watch.observe(snapshot(task), ownedDisplay: 2))
        XCTAssertEqual(watch.observe(snapshot(task), ownedDisplay: 2), .init(task: .init(user: 0, id: 1475), display: 0))
    }

    func testDoesNotReportAnotherInstanceUserOrPackageAsTheMovedTask() {
        var watch = AppDisplayWatch()
        let task = "    * Hist  #0: ActivityRecord{123abcd u0 \(package)/.MainActivity t1475}"
        let others = """
            * Hist  #0: ActivityRecord{456abcd u0 \(package)/.MainActivity t1476}
            * Hist  #0: ActivityRecord{789abcd u10 \(package)/.MainActivity t1475}
            * Hist  #0: ActivityRecord{012abcd u0 \(package).clone/.MainActivity t1475}
        """
        XCTAssertNil(watch.observe(snapshot("", task), ownedDisplay: 2))
        for _ in 0..<2 { XCTAssertNil(watch.observe(snapshot(others), ownedDisplay: 2)) }
        let stillOnMac = "    * Hist  #0: ActivityRecord{456abcd u0 \(package)/.MainActivity t1476}"
        for _ in 0..<2 { XCTAssertNil(watch.observe(snapshot(task, stillOnMac), ownedDisplay: 2)) }
    }

    func testUnknownOrTransientSampleDoesNotConfirmMove() {
        var watch = AppDisplayWatch()
        let task = "    * Hist  #0: ActivityRecord{123abcd u0 \(package)/.MainActivity t1475}"
        XCTAssertNil(watch.observe(snapshot("", task), ownedDisplay: 2))
        XCTAssertNil(watch.observe(snapshot(task), ownedDisplay: 2))
        XCTAssertNil(watch.observe(nil, ownedDisplay: 2))
        XCTAssertNil(watch.observe(snapshot(task), ownedDisplay: 2))
        XCTAssertNil(watch.observe(snapshot("", task), ownedDisplay: 2))
        XCTAssertNil(watch.observe(snapshot(task), ownedDisplay: 2))
    }

    private func makeLog(_ bytes: Data = Data()) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: url, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func append(_ bytes: Data, to url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: bytes)
    }

    func testLaunchReceiptUsesExactPackageAndOneValidVirtualDisplay() async throws {
        let receipt = "[server] INFO: Starting app \"Test app\" [\(package)] on display "
        let wrongPackage = "[server] INFO: Starting app \"Test app\" [\(package).clone] on display 8...\n"
        let url = try makeLog(Data((wrongPackage + receipt + "0...\n" + receipt + "+4...\n").utf8))
        let log = AppDisplayWatch.LaunchLog(url: url, package: package)
        let invalid = try await log.poll()
        XCTAssertNil(invalid.display)
        try append(Data((receipt + "3...\n" + receipt + "3...\n").utf8), to: url)
        let exact = try await log.poll()
        XCTAssertEqual(exact.display, 3)
        try append(Data((receipt + "4...\n").utf8), to: url)
        let conflict = try await log.poll()
        XCTAssertNil(conflict.display)
    }

    func testLaunchReadinessReadsPastFixedPrefixAndKeepsEarlierFacts() async throws {
        let bytesPerPoll = AppDisplayWatch.LaunchLog.bytesPerPoll
        var bytes = Data("INFO: Texture (VideoToolbox): 468x702\r\n".utf8)
        bytes.append(Data(repeating: 0x61, count: bytesPerPoll * 2))
        bytes.append(Data("\r\n[server] INFO: Starting app \"DroidAlly Test\" [\(package)] on display 14...\r\n".utf8))
        let log = AppDisplayWatch.LaunchLog(url: try makeLog(bytes), package: package)
        for _ in 0..<2 {
            let pending = try await log.poll()
            XCTAssertEqual(pending, .init())
        }
        let ready = try await log.poll()
        XCTAssertEqual(ready, .init(display: 14, rendered: true))
        let unchanged = try await log.poll()
        XCTAssertEqual(unchanged, ready)
    }

    func testBufferedConflictingDisplayIsConsideredBeforeAdmission() async throws {
        let receipt = "[server] INFO: Starting app \"Test app\" [\(package)] on display "
        var bytes = Data((receipt + "3...\nINFO: Texture: 720x1080\n").utf8)
        bytes.append(Data(repeating: 0x61, count: AppDisplayWatch.LaunchLog.bytesPerPoll))
        bytes.append(Data(("\n" + receipt + "4...\n").utf8))
        let log = AppDisplayWatch.LaunchLog(url: try makeLog(bytes), package: package)
        let pending = try await log.poll()
        XCTAssertEqual(pending, .init())
        let conflict = try await log.poll()
        XCTAssertEqual(conflict, .init(display: nil, rendered: true))
    }

    func testLaunchReadinessCarriesSplitUTF8NewlinesAndOSC() async throws {
        let url = try makeLog(Data("\u{1b}".utf8))
        let log = AppDisplayWatch.LaunchLog(url: url, package: package)
        let chunks: [Data] = [
            Data("]0;DroidAlly\u{1b}".utf8),
            Data("\\[server] INFO: Starting app \"Caf".utf8) + Data([0xc3]),
            Data([0xa9]) + Data("\" [\(package)] on display 7...".utf8)
        ]
        for chunk in chunks {
            let pending = try await log.poll()
            XCTAssertEqual(pending, .init())
            try append(chunk, to: url)
        }
        let incompleteReceipt = try await log.poll()
        XCTAssertEqual(incompleteReceipt, .init())
        try append(Data("\r".utf8), to: url)
        let exactDisplay = try await log.poll()
        XCTAssertEqual(exactDisplay, .init(display: 7, rendered: false))
        try append(Data("\n\u{1b}]0;DroidAlly · Café".utf8), to: url)
        let incompleteTitle = try await log.poll()
        XCTAssertEqual(incompleteTitle, exactDisplay)
        try append(Data("\u{7}INFO: Te\u{1b}]0;interleaved\u{7}xture: 720x1080\r\n".utf8), to: url)
        let ready = try await log.poll()
        XCTAssertEqual(ready, .init(display: 7, rendered: true))
    }
}
