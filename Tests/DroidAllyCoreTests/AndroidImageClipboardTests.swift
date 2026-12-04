import Foundation
import XCTest
@testable import DroidAllyCore

final class AndroidImageClipboardTests: XCTestCase {
    func testFocusIsScopedToDisplayAndAndroidUser() throws {
        let dump = """
        WINDOW MANAGER DISPLAYS (dumpsys window displays)
          Display: mDisplayId=0 (organized)
          mCurrentFocus=Window{4e81c2c u0 com.android.launcher3/.Launcher}

          Display: mDisplayId=7 (organized)
          mCurrentFocus=Window{a89ef02 u10 com.google.android.apps.messaging/.ConversationActivity}
        """
        let focus = try XCTUnwrap(AndroidClipboardFocus(display: 7, dump: dump))
        XCTAssertEqual(focus.package, "com.google.android.apps.messaging")
        XCTAssertEqual(focus.user, 10)
        XCTAssertEqual(AndroidClipboardFocus(display: 0, dump: dump)?.package, "com.android.launcher3")
        XCTAssertNil(AndroidClipboardFocus(display: 5, dump: dump))
        let replacement = dump.replacingOccurrences(of: "a89ef02", with: "3cd564b")
        XCTAssertNotEqual(focus, AndroidClipboardFocus(display: 7, dump: replacement))
    }

    func testNoFocusedApplicationFailsClosed() {
        let dump = """
          Display: mDisplayId=0 (organized)
          mCurrentFocus=Window{4e81c2c u0 com.android.launcher3/.Launcher}

          Display: mDisplayId=7 (organized)
          mCurrentFocus=null
        """
        XCTAssertNil(AndroidClipboardFocus(display: 7, dump: dump))
        let systemWindow = dump.replacingOccurrences(of: "null", with: "Window{e3754f0 u0 StatusBar}")
        XCTAssertNil(AndroidClipboardFocus(display: 7, dump: systemWindow))
    }

    func testProcessRunnerPreservesBinaryStandardInput() async throws {
        let bytes = Data([0, 10, 13, 128, 255])
        let result = try await ProcessRunner.run("/usr/bin/od", arguments: ["-An", "-v", "-tx1"], standardInput: bytes)
        XCTAssertEqual(result.output.split(whereSeparator: \.isWhitespace).map(String.init), ["00", "0a", "0d", "80", "ff"])
    }

    func testCompanionAuthorityMustResolveToBothExpectedComponents() {
        let package = "com.sloopworks.droidally.dev"
        let dump = """
        ContentProvider Authorities:
          [\(package).clipboard-command]:
            Provider{e7e068d \(package)/com.sloopworks.droidally.ClipboardImageCommandProvider}
          [\(package).clipboard-image]:
            Provider{e45db10 \(package)/com.sloopworks.droidally.ClipboardImageProvider}
        """
        XCTAssertTrue(AndroidImageClipboard.ownsClipboardProviders(package: package, dump: dump))
        let foreign = dump.replacingOccurrences(of: "\(package)/", with: "example.unrelated/")
        XCTAssertFalse(AndroidImageClipboard.ownsClipboardProviders(package: package, dump: foreign))
        XCTAssertFalse(AndroidImageClipboard.ownsClipboardProviders(package: "com.sloopworks.droidally", dump: dump))
    }

    func testClipboardCommandCancellationStopsTheChild() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let command = Task {
            try await ProcessRunner.run("/bin/sleep", arguments: ["10"], cancelOnTaskCancellation: true)
        }
        try await Task.sleep(for: .milliseconds(100))
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("Cancelled command returned normally")
        } catch is CancellationError {}
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
    }
}
