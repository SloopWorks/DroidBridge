import XCTest
@testable import DroidAllyStreaming

final class DeviceAudioReadinessTests:XCTestCase {
    private let marker="INFO: DROIDALLY_AUDIO_OUTPUT_READY"
    func testActualPinnedClientOSCWindowTitleBeforeOutputReady() {
        let actual="\u{1b}]0;scrcpy - Android SDK built for arm64\u{7}"+marker+"\n"
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput(actual))
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput("\u{1b}]0;window title\u{1b}\\"+marker+"\n"))
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput(marker+"\n"))
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput("\u{1b}[32m"+marker+"\u{1b}[0m\n"))
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput(marker+"\n\u{1b}]0;unfinished later title"))
    }
    func testIncompleteOrPayloadMarkersNeverClaimReadiness() {
        for value in [marker, "\u{1b}]0;"+marker+"\n", "\u{1b}[31", "\u{1b}",
                      "\u{1b}]0;"+marker+"\u{7}\n", "\u{1b}]0;"+marker+"\u{1b}\\\n",
                      "[server] "+marker+"\n", "prefix "+marker+"\n",marker+" extra\n",
                      "DEBUG: Decoder 'audio': pcm_s16le\n", "\u{1b}]0;title\n"+marker+"\n\u{7}"] {
            XCTAssertFalse(DeviceAudioRouter.hasInitializedOutput(value),String(reflecting:value))
        }
    }
    func testBoundedInputAndCompleteLineRequirement() {
        XCTAssertFalse(DeviceAudioRouter.hasInitializedOutput(String(repeating:"x",count:262_145)+"\n"+marker+"\n"))
        XCTAssertFalse(DeviceAudioRouter.hasInitializedOutput("\u{1b}["+marker+"\n"))
        XCTAssertTrue(DeviceAudioRouter.hasInitializedOutput("other diagnostics\n"+marker+"\r\nmore diagnostics\n"))
    }

    func testCompleteReceiptBeyondStartupBudgetIsRetainedOnlyAsDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = try DeviceAudioTranscript(log: directory.appendingPathComponent("audio.log"))
        let prefix = Data("{\"event\":\"supervisor_owner_acquired\"}\n".utf8)
        let backlog = Data(repeating: 0x61, count: 1_048_576)
        let receipt = Data(("\n" + marker + "\n").utf8)
        try await Task.detached {
            try output.pipe.fileHandleForWriting.write(contentsOf: prefix + backlog + receipt)
            output.finishLaunching()
        }.value
        let startup = await output.poll(starting: true)
        XCTAssertTrue(startup.acquired)
        XCTAssertTrue(startup.exceeded)
        XCTAssertFalse(startup.ready)
        let diagnostics = await output.finish()
        XCTAssertTrue(diagnostics.contains(marker), "The real pipe delivered the too-late receipt")
        XCTAssertLessThan(diagnostics.utf8.count, 65_536)
    }
}
