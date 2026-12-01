import Darwin
import Foundation
import XCTest
@testable import DroidAllyStreaming

final class NativeSocketStartupTests: XCTestCase {
    func testSilentGreetingHonorsDeadlineAndClosesVideoSocket() async throws {
        let peer = try StartupLoopback()
        let transport = NativeTransport()
        defer { transport.stop() }
        let clock = ContinuousClock()
        let started = clock.now
        let startup = Task { try await transport.start(port: peer.port, package: nil, timeout: .milliseconds(250)) }
        let video = try await peer.accept()
        defer { Darwin.close(video) }

        do {
            try await startup.value
            XCTFail("A silent video socket cannot complete startup")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("didn’t respond before its connection deadline"), error.localizedDescription)
        }
        let elapsed = clock.now - started
        XCTAssertLessThan(elapsed, .milliseconds(700))
        let videoTail = try await peer.read(1, from: video)
        XCTAssertTrue(videoTail.isEmpty, "The timed-out video descriptor must be closed")
        XCTAssertTrue(transport.isStopped)
        print("Silent video greeting stopped after \(elapsed)")
    }

    func testGreetingAndSparseMetadataShareOneStartupBudget() async throws {
        let peer = try StartupLoopback()
        let transport = NativeTransport()
        defer { transport.stop() }
        let clock = ContinuousClock()
        let started = clock.now
        let startup = Task { try await transport.start(port: peer.port, package: nil, timeout: .milliseconds(600)) }
        let video = try await peer.accept()
        defer { Darwin.close(video) }
        try await clock.sleep(until: started + .milliseconds(330))
        try peer.send(Data([0]), to: video)
        let control = try await peer.accept()
        defer { Darwin.close(control) }
        try peer.send(Data(repeating: 0, count: 32), to: video)
        try await clock.sleep(until: started + .milliseconds(470))
        try peer.send(Data(repeating: 0, count: 32) + Data([0x68, 0x32]), to: video)

        do {
            try await startup.value
            XCTFail("A partial codec identifier cannot complete startup")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("didn’t finish its startup handshake"), error.localizedDescription)
        }
        let elapsed = clock.now - started
        XCTAssertLessThan(elapsed, .milliseconds(840), "Progress through the device name and codec cannot renew the budget")
        let videoTail = try await peer.read(1, from: video)
        let controlTail = try await peer.read(1, from: control)
        XCTAssertTrue(videoTail.isEmpty)
        XCTAssertTrue(controlTail.isEmpty)
        print("Delayed greeting and partial metadata stopped at the shared deadline after \(elapsed)")
    }

    func testExplicitStopInterruptsUnansweredGreeting() async throws {
        let peer = try StartupLoopback()
        let transport = NativeTransport()
        defer { transport.stop() }
        let startup = Task { try await transport.start(port: peer.port, package: nil, timeout: .seconds(5)) }
        let video = try await peer.accept()
        defer { Darwin.close(video) }

        let stopped = ContinuousClock.now
        transport.stop()
        do {
            try await startup.value
            XCTFail("A stopped native transport cannot finish startup")
        } catch {
            XCTAssertTrue(error is CancellationError, error.localizedDescription)
        }
        let elapsed = ContinuousClock.now - stopped
        XCTAssertLessThan(elapsed, .milliseconds(500))
        let videoTail = try await peer.read(1, from: video)
        XCTAssertTrue(videoTail.isEmpty)
        print("Explicit stop interrupted a pending greeting after \(elapsed)")
    }

    func testCallerCancellationClosesBothSocketsDuringMetadata() async throws {
        let peer = try StartupLoopback()
        let transport = NativeTransport()
        defer { transport.stop() }
        let startup = Task { try await transport.start(port: peer.port, package: nil, timeout: .seconds(5)) }
        let video = try await peer.accept()
        defer { Darwin.close(video) }
        try peer.send(Data([0]), to: video)
        let control = try await peer.accept()
        defer { Darwin.close(control) }
        try peer.send(Data([0x41, 0x42]), to: video)

        let cancelled = ContinuousClock.now
        startup.cancel()
        do {
            try await startup.value
            XCTFail("A cancelled native transport cannot finish startup")
        } catch {
            XCTAssertTrue(error is CancellationError, error.localizedDescription)
        }
        let elapsed = ContinuousClock.now - cancelled
        XCTAssertLessThan(elapsed, .milliseconds(500))
        let videoClosed = try await peer.observedClose(of: video)
        let controlClosed = try await peer.observedClose(of: control)
        XCTAssertTrue(videoClosed)
        XCTAssertTrue(controlClosed)
        print("Caller cancellation interrupted the metadata read and closed both channels after \(elapsed)")
    }

    func testEarlyDisconnectRetriesAndValidStartupDoesNotExpireTheStream() async throws {
        let peer = try StartupLoopback()
        let transport = NativeTransport()
        defer { transport.stop() }
        let announcedSize = expectation(description: "Video reader remains active beyond startup deadline")
        transport.onSize = { width, height in
            XCTAssertEqual(width, 640)
            XCTAssertEqual(height, 480)
            announcedSize.fulfill()
        }
        let package = "com.sloopworks.droidally.testapp"
        let clock = ContinuousClock()
        let started = clock.now
        let startup = Task { try await transport.start(port: peer.port, package: package, timeout: .milliseconds(700)) }
        let disconnected = try await peer.accept()
        Darwin.close(disconnected)
        let video = try await peer.accept()
        defer { Darwin.close(video) }
        try peer.send(Data([0]), to: video)
        let control = try await peer.accept()
        defer { Darwin.close(control) }
        try peer.send(Data(repeating: 0, count: 64) + Data([0x68, 0x32, 0x36, 0x34]), to: video)

        try await startup.value
        let expected = ScrcpyControl.startApp(package)
        let startApp = try await peer.read(expected.count, from: control)
        XCTAssertEqual(startApp, expected)
        try await clock.sleep(until: started + .milliseconds(800))
        try peer.send(Data([0x80, 0, 0, 0, 0, 0, 2, 0x80, 0, 0, 1, 0xe0]), to: video)
        await fulfillment(of: [announcedSize], timeout: 1)
        transport.stop()
        let videoTail = try await peer.read(1, from: video)
        let controlTail = try await peer.read(1, from: control)
        XCTAssertTrue(videoTail.isEmpty)
        XCTAssertTrue(controlTail.isEmpty)
        print("Pinned H.264 handshake retried an early close and delivered video metadata beyond the startup deadline")
    }
}

#if DEBUG
final class NativeInputQueueTests: XCTestCase {
    func testBlockedWriterCoalescesAdjacentDragAndResizeWithoutCrossingTransitions() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 1)
        transport.testingBeforeControlWrite = gate.pause
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        let down = touch(0, x: 1)
        transport.send(down)
        await fulfillment(of: [gate.entered], timeout: 2)

        for input in 0..<10_000 { transport.send(touch(2, x: input % 600)) }
        let keyDown = AndroidInputEvent.key(action: 0, keycode: 66, metastate: 0)
        transport.send(keyDown)
        let beforeNewFrame = touch(2, x: 101)
        let onNewFrame = touch(2, x: 102, width: 800)
        transport.send(beforeNewFrame)
        transport.send(onNewFrame)
        for input in 0..<10_000 { transport.resize(width: 640 + input % 800, height: 480) }
        let up = touch(1, x: 103, width: 800)
        let scroll = AndroidInputEvent.scroll(x: 10, y: 10, width: 800, height: 480, horizontal: 0, vertical: 1)
        let keyUp = AndroidInputEvent.key(action: 1, keycode: 66, metastate: 0)
        let last = AndroidInputEvent.text("end of blocked-writer fixture")
        for event in [up, scroll, scroll, keyUp, last] { transport.send(event) }
        gate.open()

        let expected = encoded([down, touch(2, x: 9_999 % 600), keyDown, beforeNewFrame, onNewFrame])
            + ScrcpyControl.resize(width: 640 + 9_999 % 800, height: 480)
            + encoded([up, scroll, scroll, keyUp, last])
        let observed = try await connection.peer.read(expected.count, from: connection.control)
        XCTAssertEqual(observed, expected)
        XCTAssertFalse(transport.isStopped)
        print("A blocked control writer received 20,000 drag/resize updates as two final packets; wire order and the frame boundary were preserved.")
    }

    func testPacketLimitReleasesWrittenInputAndEndsOnlyTheOverloadedSession() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 3)
        transport.testingBeforeControlWrite = gate.pause
        let failure = overloadExpectation(for: transport)
        let size = expectation(description: "Peer announced new video dimensions")
        transport.onSize = { _, _ in size.fulfill() }
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        let keyDown = AndroidInputEvent.key(action: 0, keycode: 66, metastate: 0)
        let down = touch(0, x: 100)
        let alreadyStarted = AndroidInputEvent.text("in-flight")
        transport.send(keyDown)
        transport.send(down)
        transport.send(alreadyStarted)
        await fulfillment(of: [gate.entered], timeout: 2)
        try connection.peer.send(Data([0x80, 0, 0, 0, 0, 0, 3, 0x20, 0, 0, 2, 0x58]), to: connection.video)
        await fulfillment(of: [size], timeout: 2)
        for _ in 0..<128 { transport.send(.back) }
        transport.send(.text("must never execute"))
        gate.open()

        let releaseTouch = AndroidInputEvent.touch(action: 1, x: 125, y: 100, width: 800, height: 600)
        let releaseKey = AndroidInputEvent.key(action: 1, keycode: 66, metastate: 0)
        let expected = encoded([keyDown, down, alreadyStarted, releaseTouch, releaseKey])
        let observed = try await connection.peer.read(expected.count, from: connection.control)
        XCTAssertEqual(observed, expected)
        await fulfillment(of: [failure], timeout: 2)
        let controlClosed = try await connection.peer.observedClose(of: connection.control)
        let videoClosed = try await connection.peer.observedClose(of: connection.video)
        XCTAssertTrue(controlClosed && videoClosed && transport.isStopped)
        print("The 128-packet limit fenced later input, sent the written touch/key releases, and closed both owned sockets.")
    }

    func testByteLimitCountsTheInFlightPacketAndDiscardsUnstartedClipboard() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 1)
        transport.testingBeforeControlWrite = gate.pause
        let failure = overloadExpectation(for: transport)
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        let keyDown = AndroidInputEvent.key(action: 0, keycode: 67, metastate: 0)
        transport.send(keyDown)
        await fulfillment(of: [gate.entered], timeout: 2)
        let clipboard = AndroidInputEvent.clipboard(String(repeating: "x", count: 262_130), paste: true)
        transport.send(clipboard)
        transport.send(clipboard)
        gate.open()

        let expected = encoded([keyDown, .key(action: 1, keycode: 67, metastate: 0)])
        let observed = try await connection.peer.read(expected.count, from: connection.control)
        XCTAssertEqual(observed, expected)
        await fulfillment(of: [failure], timeout: 2)
        let closed = try await connection.peer.observedClose(of: connection.control)
        XCTAssertTrue(closed)
        print("Two 256 KiB clipboard packets exceeded the byte limit with one in-flight key; no clipboard bytes reached the peer.")
    }

    func testStoppingWhileWriterIsBlockedDropsPendingInputWithoutReportingFailure() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 1)
        transport.testingBeforeControlWrite = gate.pause
        transport.onFailure = { error in XCTFail("Explicit stop reported a failure: \(error)") }
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        transport.send(touch(0, x: 1))
        await fulfillment(of: [gate.entered], timeout: 2)
        transport.send(.back)
        transport.stop()
        gate.open()
        let closed = try await connection.peer.observedClose(of: connection.control)
        let videoClosed = try await connection.peer.observedClose(of: connection.video)
        XCTAssertTrue(closed && videoClosed)
    }

    func testGracefulStopSendsOnlyWireHeldReleasesAfterBlockedWriterResumes() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 3)
        transport.testingBeforeControlWrite = gate.pause
        transport.onFailure = { error in XCTFail("Graceful stop reported a failure: \(error)") }
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        let keyDown = AndroidInputEvent.key(action: 0, keycode: 66, metastate: 0)
        let touchDown = touch(0, x: 100)
        let touchUp = touch(1, x: 100)
        let keyUp = AndroidInputEvent.key(action: 1, keycode: 66, metastate: 0)
        let downs = encoded([keyDown, touchDown])
        let ups = encoded([touchUp, keyUp])

        transport.send(keyDown)
        transport.send(touchDown)
        transport.send(.text("Unstarted even though the writer selected it"))
        await fulfillment(of: [gate.entered], timeout: 2)
        let observedDowns = try await connection.peer.read(downs.count, from: connection.control)
        XCTAssertEqual(observedDowns, downs)
        transport.send(touchUp)
        transport.send(keyUp)
        transport.send(.back)
        let closing = try XCTUnwrap(transport.stopGracefully())
        let repeated = try XCTUnwrap(transport.stopGracefully())
        transport.send(.text("Fenced by user stop"))
        transport.resize(width: 800, height: 600)

        gate.open()
        let observedUps = try await connection.peer.read(ups.count, from: connection.control)
        XCTAssertEqual(observedUps, ups)
        let controlWriteClosed = try await connection.peer.observedClose(of: connection.control)
        XCTAssertTrue(controlWriteClosed)
        XCTAssertFalse(transport.isStopped, "Keep video alive while the peer consumes the ordered control FIN")
        XCTAssertEqual(Darwin.shutdown(connection.control, SHUT_WR), 0)
        let completions = expectation(description: "Both callers observe closed channels")
        Task { await closing.value; await repeated.value; completions.fulfill() }
        await fulfillment(of: [completions], timeout: 1)
        let videoClosed = try await connection.peer.observedClose(of: connection.video)
        XCTAssertTrue(videoClosed && transport.isStopped)
        print("Graceful stop delivered the \(observedUps.count) expected release bytes and no other input before closing both channels.")
    }

    func testGracefulStopDeadlineClosesSocketsWhenWriterNeverResumes() async throws {
        let transport = NativeTransport()
        let gate = ControlWriteGate(blockedWrite: 2)
        transport.testingBeforeControlWrite = gate.pause
        transport.onFailure = { error in XCTFail("Graceful deadline reported a failure: \(error)") }
        defer { transport.stop(); gate.open() }
        let connection = try await connect(transport)
        let keyDown = AndroidInputEvent.key(action: 0, keycode: 66, metastate: 0)
        let down = encoded([keyDown])
        transport.send(keyDown)
        transport.send(.text("Held for the whole deadline"))
        await fulfillment(of: [gate.entered], timeout: 2)
        let observed = try await connection.peer.read(down.count, from: connection.control)
        XCTAssertEqual(observed, down)

        let requested = ProcessInfo.processInfo.systemUptime
        let closing = try XCTUnwrap(transport.stopGracefully())
        let completed = expectation(description: "Deadline completed stop without the writer")
        Task { await closing.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 1)
        let elapsed = ProcessInfo.processInfo.systemUptime - requested
        let controlClosed = try await connection.peer.observedClose(of: connection.control)
        let videoClosed = try await connection.peer.observedClose(of: connection.video)
        XCTAssertTrue(controlClosed && videoClosed && transport.isStopped)
        XCTAssertGreaterThanOrEqual(elapsed, 0.15)
        XCTAssertLessThan(elapsed, 1)
        print("Graceful stop closed both channels with the writer still blocked after \(elapsed) seconds.")
    }

    func testGracefulStopDeadlineClosesVideoWhenPeerDoesNotAnswerControlFIN() async throws {
        let transport = NativeTransport()
        transport.onFailure = { error in XCTFail("Graceful deadline reported a failure: \(error)") }
        defer { transport.stop() }
        let connection = try await connect(transport)
        let requested = ProcessInfo.processInfo.systemUptime
        let closing = try XCTUnwrap(transport.stopGracefully())
        let controlWriteClosed = try await connection.peer.observedClose(of: connection.control)
        XCTAssertTrue(controlWriteClosed)
        XCTAssertFalse(transport.isStopped, "The peer may still be processing its final control input")

        let completed = expectation(description: "Deadline completed stop without a peer reply")
        Task { await closing.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 1)
        let elapsed = ProcessInfo.processInfo.systemUptime - requested
        let videoClosed = try await connection.peer.observedClose(of: connection.video)
        XCTAssertTrue(videoClosed && transport.isStopped)
        XCTAssertGreaterThanOrEqual(elapsed, 0.15)
        XCTAssertLessThan(elapsed, 1)
        print("Graceful stop received no peer reply to the control FIN and closed video after \(elapsed) seconds.")
    }

    func testTooManyHeldKeysReleasesOnlyTheWrittenKeysInReversePressOrder() async throws {
        let transport = NativeTransport()
        let failure = overloadExpectation(for: transport)
        defer { transport.stop() }
        let connection = try await connect(transport)
        let held = (100..<164).map { UInt32($0) }
        let downs = held.map { AndroidInputEvent.key(action: 0, keycode: $0, metastate: 0) }
        for event in downs { transport.send(event) }
        transport.send(.key(action: 0, keycode: 164, metastate: 0))

        let releases = held.reversed().map { AndroidInputEvent.key(action: 1, keycode: $0, metastate: 0) }
        let expected = encoded(downs + releases)
        let observed = try await connection.peer.read(expected.count, from: connection.control)
        XCTAssertEqual(observed, expected)
        await fulfillment(of: [failure], timeout: 2)
        let closed = try await connection.peer.observedClose(of: connection.control)
        XCTAssertTrue(closed)
    }

    private func touch(_ action: UInt8, x: Int, width: Int = 640) -> AndroidInputEvent {
        .touch(action: action, x: x, y: 80, width: width, height: 480)
    }

    private func encoded(_ events: [AndroidInputEvent]) -> Data {
        events.reduce(into: Data()) { $0.append(ScrcpyControl.encode($1)) }
    }

    private func overloadExpectation(for transport: NativeTransport) -> XCTestExpectation {
        let failed = expectation(description: "Transport reports one terminal overload")
        failed.assertForOverFulfill = true
        transport.onFailure = { error in
            XCTAssertTrue(error.localizedDescription.contains("input fell behind"))
            failed.fulfill()
        }
        return failed
    }

    private func connect(_ transport: NativeTransport) async throws -> InputConnection {
        let peer = try StartupLoopback()
        let startup = Task { try await transport.start(port: peer.port, package: nil) }
        var video: Int32?
        var control: Int32?
        do {
            let videoSocket = try await peer.accept()
            video = videoSocket
            try peer.send(Data([0]), to: videoSocket)
            let controlSocket = try await peer.accept()
            control = controlSocket
            try peer.send(Data(repeating: 0, count: 64) + Data([0x68, 0x32, 0x36, 0x34]), to: videoSocket)
            try await startup.value
            return InputConnection(peer: peer, video: videoSocket, control: controlSocket)
        } catch {
            startup.cancel()
            if let video { Darwin.close(video) }
            if let control { Darwin.close(control) }
            throw error
        }
    }
}

private final class InputConnection {
    let peer: StartupLoopback
    let video: Int32
    let control: Int32

    init(peer: StartupLoopback, video: Int32, control: Int32) {
        self.peer = peer
        self.video = video
        self.control = control
    }

    deinit { Darwin.close(video); Darwin.close(control) }
}

private final class ControlWriteGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "Writer paused before socket send")
    private let blockedWrite: Int
    private let lock = NSLock()
    private let permit = DispatchSemaphore(value: 0)
    private var calls = 0

    init(blockedWrite: Int) { self.blockedWrite = blockedWrite }

    func pause() {
        let shouldPause = lock.withLock {
            calls += 1
            return calls == blockedWrite
        }
        guard shouldPause else { return }
        entered.fulfill()
        _ = permit.wait(timeout: .now() + .seconds(5))
    }

    func open() { permit.signal() }
}
#endif

final class StartupLoopback: @unchecked Sendable {
    private enum Failure: Error { case socket(Int32), timeout }
    private let listener: Int32
    let port: UInt16

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.socket(errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard bound == 0, listen(descriptor, 2) == 0, withUnsafeMutablePointer(to: &address, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }) == 0 else {
            let error = errno
            Darwin.close(descriptor)
            throw Failure.socket(error)
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { Darwin.close(listener) }

    func accept() async throws -> Int32 {
        try await Self.io { [self] in
            try Self.waitForRead(listener)
            let client = Darwin.accept(listener, nil, nil)
            guard client >= 0 else { throw Failure.socket(errno) }
            var noSignal: Int32 = 1
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                let error = errno
                Darwin.close(client)
                throw Failure.socket(error)
            }
            return client
        }
    }

    func send(_ payload: Data, to descriptor: Int32) throws {
        try payload.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw Failure.socket(errno) }
                offset += written
            }
        }
    }

    func read(_ count: Int, from descriptor: Int32) async throws -> Data {
        try await Self.io {
            var data = Data(count: count)
            let received = try data.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try Self.waitForRead(descriptor)
                    let length = Darwin.recv(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                    if length == 0 { break }
                    if length < 0 && errno == EINTR { continue }
                    guard length > 0 else { throw Failure.socket(errno) }
                    offset += length
                }
                return offset
            }
            return Data(data.prefix(received))
        }
    }

    func observedClose(of descriptor: Int32) async throws -> Bool {
        do {
            return try await read(1, from: descriptor).isEmpty
        } catch Failure.socket(let error) where error == ECONNRESET {
            // TCP can reset a connection closed with unread metadata.
            return true
        }
    }

    private static func io<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }

    private static func waitForRead(_ fd: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = Darwin.poll(&descriptor, 1, 2_000)
        if result < 0 { throw Failure.socket(errno) }
        if result == 0 { throw Failure.timeout }
    }
}
