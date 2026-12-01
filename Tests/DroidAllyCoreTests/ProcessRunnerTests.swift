import Darwin
import Foundation
import XCTest
@testable import DroidAllyCore

final class ProcessRunnerTests: XCTestCase {
    func testCancellationReapsTheExactChildEvenWhenItIgnoresTerminate() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("child")
        let command = Task {
            try await ProcessRunner.run("/bin/sh", arguments: [
                "-c", #"trap '' TERM; printf '%s\n' "$$" > "$1"; exec /bin/sleep 8"#, "fixture", marker.path
            ], timeout: 10)
        }
        defer { command.cancel() }
        try await waitFor { Int32((try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") != nil }
        let pid = try XCTUnwrap(Int32(String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0)
        let started = ContinuousClock.now
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("A running cancelled command must throw")
        } catch is CancellationError {}
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        let result = kill(pid, 0)
        let failure = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(failure, ESRCH)
    }

    func testConcurrentWaitsLeaveNewCommandsResponsive() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let commands = (0..<12).map { index in
            Task { try await ProcessRunner.run("/bin/sh", arguments: [
                "-c", #": > "$1"; exec /bin/sleep 8"#, "fixture", directory.appendingPathComponent(String(index)).path
            ], timeout: 10) }
        }
        defer { commands.forEach { $0.cancel() } }
        try await waitFor {
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) == commands.count
        }
        let started = ContinuousClock.now
        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "printf stdout; printf stderr >&2"])
        XCTAssertEqual(result.output, "stdoutstderr")
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        commands.forEach { $0.cancel() }
        for command in commands {
            do { _ = try await command.value; XCTFail("Cancelled fixture returned success") }
            catch is CancellationError {}
        }
    }

    func testOutputLimitIsExactEvenForAnImmediatelyExitingChild() async throws {
        let maximum = 4 * 1024 * 1024
        let allowed = try await ProcessRunner.run("/usr/bin/head", arguments: ["-c", String(maximum), "/dev/zero"])
        XCTAssertEqual(allowed.output.utf8.count, maximum)
        do {
            _ = try await ProcessRunner.run("/usr/bin/head", arguments: ["-c", String(maximum + 1), "/dev/zero"], allowNonZeroExit: true)
            XCTFail("An over-limit child must not return truncated success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("time or output limit"))
        }
    }

    func testDeadlineAllowsChildToHandleTerminateWithoutReportingSuccess() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("terminated")
        let started = ContinuousClock.now
        do {
            _ = try await ProcessRunner.run("/bin/sh", arguments: [
                "-c", #"trap 'printf handled > "$1"; exit 0' TERM; while :; do /bin/sleep 0.02; done"#, "fixture", marker.path
            ], timeout: 0.2)
            XCTFail("A child that exits after the deadline must not return success")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("time or output limit"))
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "handled")
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testDirectChildExitDoesNotWaitForInheritedOutputHandles() async throws {
        let started = ContinuousClock.now
        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "/bin/sleep 2 & printf done; exit 7"], allowNonZeroExit: true)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.output, "done")
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("process-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        if !condition() { throw BridgeError.message("Subprocess fixture did not start.") }
    }
}
