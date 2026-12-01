import Darwin
import Foundation
import XCTest
import DroidAllyCore
@testable import DroidAllyStreaming

#if DEBUG
final class NativeSessionDrainTests: XCTestCase {
    @MainActor func testLiveInputDrainsBeforeOwnedProcessAndForwardCleanup() async throws {
        try await verifyInputDrain(duringDisplayAdmission: false)
    }

    @MainActor func testLiveInputDrainsWhenStoppedDuringDisplayAdmission() async throws {
        try await verifyInputDrain(duringDisplayAdmission: true)
    }

    @MainActor private func verifyInputDrain(duringDisplayAdmission: Bool) async throws {
        let peer = try StartupLoopback()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-session-drain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = root.appendingPathComponent("fixture-tool")
        let trace = root.appendingPathComponent("cleanup")
        let displayRelease = root.appendingPathComponent("display-release")
        try makeTool(at: tool, root: root, port: peer.port)
        let session = BridgeSession(
            descriptor: SessionDescriptor(device: AndroidDevice(serial: "qa-native-drain", model: "Loopback"),
                                          application: AndroidApplication(packageName: "com.sloopworks.fixture", name: "Fixture"),
                                          configuration: SessionConfiguration(mirrorDeviceScreen: !duringDisplayAdmission)),
            toolchain: Toolchain(adb: tool.path, scrcpy: tool.path, server: tool.path)
        )
        session.testingAliasAdmission = { nil }
        let startup = Task { try await session.start() }
        do {
            let video = try await peer.accept()
            defer { Darwin.close(video) }
            try peer.send(Data([0]), to: video)
            let control = try await peer.accept()
            defer { Darwin.close(control) }
            try peer.send(Data(repeating: 0, count: 64) + Data("h264".utf8) + initialFrame(), to: video)
            if duringDisplayAdmission {
                let startApp = ScrcpyControl.startApp(session.descriptor.application.packageName)
                let received = try await peer.read(startApp.count, from: control)
                XCTAssertEqual(received, startApp)
                try await waitForMarker(root.appendingPathComponent("display-entered"))
            } else {
                try await startup.value
            }
            XCTAssertEqual(session.state, .running)
            XCTAssertGreaterThan(session.metrics.frames, 0)

            let down = AndroidInputEvent.key(action: 0, keycode: 66, metastate: 0)
            let up = AndroidInputEvent.key(action: 1, keycode: 66, metastate: 0)
            session.sendInput(down)
            let receivedDown = try await peer.read(ScrcpyControl.encode(down).count, from: control)
            XCTAssertEqual(receivedDown, ScrcpyControl.encode(down))

            let stoppedAt = ContinuousClock.now
            session.stop()
            if duringDisplayAdmission {
                try Data().write(to: displayRelease)
                switch await startup.result {
                case .failure(let error): XCTAssertTrue(error is CancellationError)
                case .success: XCTFail("A stopped session completed display admission")
                }
            }
            let receivedUp = try await peer.read(ScrcpyControl.encode(up).count, from: control)
            let controlEnded = try await peer.observedClose(of: control)
            XCTAssertEqual(receivedUp, ScrcpyControl.encode(up))
            XCTAssertTrue(controlEnded)
            if duringDisplayAdmission {
                while !FileManager.default.fileExists(atPath: trace.path), ContinuousClock.now < stoppedAt + .milliseconds(145) {
                    try await Task.sleep(for: .milliseconds(3))
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: trace.path), "Process termination and ADB cleanup must wait for the input drain")
            try Data().write(to: root.appendingPathComponent("peer-ack"))
            XCTAssertEqual(Darwin.shutdown(control, SHUT_WR), 0)
            await session.stopAndWait()
            let videoEnded = try await peer.observedClose(of: video)
            XCTAssertTrue(videoEnded)
            let actions = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
            XCTAssertTrue(actions.contains("process:ack"), actions.description)
            XCTAssertTrue(actions.contains("remove-forward:ack"), actions.description)
            XCTAssertTrue(actions.allSatisfy { $0.hasSuffix(":ack") }, actions.description)
            XCTAssertEqual(session.state, .stopped)
            print("Decoded a local H.264 frame and delivered the held key release before supervisor termination and exact forward cleanup.")
        } catch {
            try? Data().write(to: displayRelease)
            startup.cancel()
            await session.stopAndWait()
            throw error
        }
    }

    @MainActor func testAbortedStartupCleansExactStagingOnceAfterAllocationReturns() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("droidally-session-staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = root.appendingPathComponent("fixture-tool")
        let trace = root.appendingPathComponent("cleanup")
        let release = root.appendingPathComponent("forward-release")
        try Data().write(to: root.appendingPathComponent("hold-forward"))
        try makeTool(at: tool, root: root, port: 46_127)
        let session = BridgeSession(
            descriptor: SessionDescriptor(device: AndroidDevice(serial: "qa-native-drain", model: "Private fixture"),
                                          application: AndroidApplication(packageName: "com.sloopworks.fixture", name: "Fixture"),
                                          configuration: SessionConfiguration(mirrorDeviceScreen: true)),
            toolchain: Toolchain(adb: tool.path, scrcpy: tool.path, server: tool.path)
        )
        let aliasPaths = ManagedAppsPaths(privateRoot: root.appendingPathComponent("Private.noindex"), activeRoot: root.appendingPathComponent("Apps"))
        let otherAlias = "qa-native-retry"
        try ManagedAppCatalog(paths: aliasPaths).bindCompanionExportAuthority(
            deviceID: UUID().uuidString, trustID: UUID().uuidString, aliases: ["qa-native-drain", otherAlias]
        )
        session.testingAliasAdmission = { try await CanonicalAliasAdmission.acquire(serial: "qa-native-drain", paths: aliasPaths) }
        let startup = Task { try await session.start() }
        do {
            try await waitForMarker(root.appendingPathComponent("forward-entered"))
            session.stop()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertFalse(FileManager.default.fileExists(atPath: trace.path), "A suspended allocation still owns its staged file")
            do {
                _ = try await CanonicalAliasAdmission.acquire(serial: otherAlias, paths: aliasPaths)
                XCTFail("Another alias acquired the transport before staging cleanup")
            } catch {
                XCTAssertEqual((error as? CompanionBoundaryError)?.code, "transport_in_use")
            }
            try Data().write(to: root.appendingPathComponent("peer-ack"))
            try Data().write(to: release)
            switch await startup.result {
            case .failure(let error): XCTAssertTrue(error is CancellationError)
            case .success: XCTFail("A stopped allocation completed startup")
            }
            await session.stopAndWait()
            let actions = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
            XCTAssertEqual(actions, ["remove-forward:ack", "remove-jar:ack"])
            let retry = try await CanonicalAliasAdmission.acquire(serial: otherAlias, paths: aliasPaths)
            XCTAssertNotNil(retry)
        } catch {
            try? Data().write(to: release)
            startup.cancel()
            await session.stopAndWait()
            throw error
        }
    }

    private func waitForMarker(_ url: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(3))
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw BridgeError.message("The private fixture did not enter \(url.lastPathComponent).") }
    }

    private func initialFrame() throws -> Data {
        // A 32×32 H.264 intra frame with its Annex-B SPS/PPS. No image or device I/O.
        let frame = try XCTUnwrap(Data(base64Encoded: "AAAAAWdCwAraJbARAAADAAEAAAMAAo8SJqAAAAABaM4PyAAAAWWIhDoRigAHY4AAgrRwABCNk668"))
        var header = Data([0x80, 0, 0, 0])
        header.be(UInt32(32))
        header.be(UInt32(32))
        header.be(UInt64(1))
        header.be(UInt32(frame.count))
        return header + frame
    }

    private func makeTool(at tool: URL, root: URL, port: UInt16) throws {
        let script = """
        #!/bin/sh
        root='\(root.path)'
        record() {
          if [ -f "$root/peer-ack" ]; then result=ack; else result=early; fi
          printf '%s:%s\\n' "$1" "$result" >> "$root/cleanup"
        }
        list() {
          if [ ! -f "$root/removed" ]; then
            printf 'qa-native-drain tcp:\(port) %s\\n' "$(cat "$root/remote")"
          fi
        }
        if [ "$*" = '--version' ]; then printf 'scrcpy 5.0.1\\n'; exit 0; fi
        if [ "$*" = 'forward --list' ]; then list; exit 0; fi
        [ "$1" = '-s' ] && [ "$2" = 'qa-native-drain' ] || exit 7
        case "$3/$4" in
          shell/getprop) printf '35\\n' ;;
          shell/cmd) printf 'com.sloopworks.fixture/.Activity\\n' ;;
          shell/dumpsys)
            if [ "$5" = activity ]; then
              touch "$root/display-entered"
              while [ ! -f "$root/display-release" ]; do /bin/sleep 0.005; done
              printf 'ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)\\nDisplay #3\\n'
            else printf 'mWakefulness=Awake\\n'; fi ;;
          push/*) ;;
          forward/tcp:0)
            if [ -f "$root/hold-forward" ]; then
              touch "$root/forward-entered"
              while [ ! -f "$root/forward-release" ]; do /bin/sleep 0.005; done
            fi
            printf '%s' "$5" > "$root/remote"; printf '\(port)\\n' ;;
          forward/--list) list ;;
          forward/--remove) [ "$5" = 'tcp:\(port)' ] || exit 7; record remove-forward; touch "$root/removed" ;;
          shell/rm) record remove-jar ;;
          shell/CLASSPATH=*)
            printf '[server] INFO: Starting app [com.sloopworks.fixture] on display 3...\\n'
            trap 'record process; exit 0' TERM
            while :; do /bin/sleep 0.02; done ;;
          *) exit 7 ;;
        esac
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
    }
}
#endif
