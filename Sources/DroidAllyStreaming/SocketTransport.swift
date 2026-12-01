import Foundation
import Darwin
import CoreGraphics

import DroidAllyCore

private struct SocketDeadlineExceeded: Error {}

private struct SocketBudget: Sendable {
    let deadline: DispatchTime
    let isStopped: @Sendable () -> Bool

    func check() throws {
        if isStopped() { throw CancellationError() }
        if DispatchTime.now() >= deadline { throw SocketDeadlineExceeded() }
    }

    func waitForIO(_ fd: Int32, events: Int16) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            try check()
            let remaining = deadline.uptimeNanoseconds - min(deadline.uptimeNanoseconds, DispatchTime.now().uptimeNanoseconds)
            // Loopback connect may still be in progress when shutdown is
            // called. Check cancellation even if that socket does not wake poll.
            let milliseconds = Int32((min(remaining, 100_000_000) + 999_999) / 1_000_000)
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result > 0 { return }
            if result < 0 && errno != EINTR {
                throw SessionConnectionError.interrupted("Android transport polling failed (socket error \(errno))")
            }
        }
    }
}

/// A socket owns its descriptor for its entire lifetime. Shutdown interrupts
/// readers immediately; close waits for queue references to disappear, avoiding
/// descriptor reuse races between a closing session and a newly opened one.
private final class SocketChannel: @unchecked Sendable {
    private let fd: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw BridgeError.message("Cannot create Android transport socket") }
        var noSignal: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            throw BridgeError.message("Cannot configure Android transport socket")
        }
        fd = descriptor
    }

    func connect(port: UInt16, budget: SocketBudget) throws {
        try budget.check()
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw BridgeError.message("Cannot prepare Android transport socket")
        }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let connectError = errno
            guard connectError == EINPROGRESS || connectError == EINTR else {
                throw BridgeError.message("Cannot connect Android transport (socket error \(connectError))")
            }
            try budget.waitForIO(fd, events: Int16(POLLOUT))
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                throw BridgeError.message("Cannot confirm Android transport connection (socket error \(errno))")
            }
            guard socketError == 0 else {
                throw BridgeError.message("Cannot connect Android transport (socket error \(socketError))")
            }
        }
        try budget.check()
        guard fcntl(fd, F_SETFL, flags) == 0 else {
            throw BridgeError.message("Cannot configure Android transport for streaming")
        }
    }

    deinit { Darwin.close(fd) }
    func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }
    func finishWriting() -> Bool { Darwin.shutdown(fd, SHUT_WR) == 0 }

    func read(_ size: Int, budget: SocketBudget? = nil) throws -> Data {
        guard size >= 0, size <= 16_777_216 else { throw BridgeError.message("Invalid video packet size") }
        var data = Data(count: size)
        var received = 0
        let flags = budget == nil ? 0 : MSG_DONTWAIT
        try data.withUnsafeMutableBytes { bytes in
            while received < size {
                try budget?.check()
                let count = recv(fd, bytes.baseAddress!.advanced(by: received), size - received, flags)
                if count < 0 {
                    let readError = errno
                    if readError == EINTR { continue }
                    if let budget, readError == EAGAIN || readError == EWOULDBLOCK {
                        try budget.waitForIO(fd, events: Int16(POLLIN))
                        continue
                    }
                    throw SessionConnectionError.interrupted("Android transport disconnected (socket error \(readError))")
                }
                guard count > 0 else {
                    throw SessionConnectionError.interrupted("Android transport disconnected (peer closed the socket)")
                }
                received += count
            }
        }
        return data
    }
    typealias SendResult = (count: Int, error: Int32)

    // Admission and the nonblocking send of the first bytes must be atomic
    // with respect to a requested close. An admitted partial frame must then
    // finish in order, or the channel must close before sending anything else.
    @discardableResult
    func write(_ data: Data, budget: SocketBudget,
               admitFirstSend: ((() -> SendResult) -> SendResult?)? = nil) throws -> Bool {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < data.count {
                try budget.check()
                let send: () -> SendResult = { [fd] in
                    let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), data.count - sent, MSG_DONTWAIT)
                    return (count, errno)
                }
                let result: SendResult
                if sent == 0, let admitFirstSend {
                    guard let admitted = admitFirstSend(send) else { return false }
                    result = admitted
                } else {
                    result = send()
                }
                if result.count > 0 {
                    sent += result.count
                    continue
                }
                if result.count < 0 && result.error == EINTR { continue }
                if result.count < 0 && (result.error == EAGAIN || result.error == EWOULDBLOCK) {
                    try budget.waitForIO(fd, events: Int16(POLLOUT))
                    continue
                }
                throw SessionConnectionError.interrupted("Android input transport disconnected (socket error \(result.error))")
            }
            return true
        }
    }
}

private struct ControlPacket {
    enum Replacement: Equatable {
        case drag(width: Int, height: Int)
        case resize
    }
    let bytes: Data
    let replacement: Replacement?
    let transition: AndroidInputEvent?

    init(bytes: Data, replacement: Replacement? = nil) {
        self.bytes = bytes
        self.replacement = replacement
        transition = nil
    }

    init(_ event: AndroidInputEvent) {
        bytes = ScrcpyControl.encode(event)
        switch event {
        case .touch(let action, _, _, let width, let height):
            replacement = action == 2 ? .drag(width: width, height: height) : nil
            transition = event
        case .key:
            replacement = nil
            transition = event
        default:
            replacement = nil
            transition = nil
        }
    }
}

private enum ControlWriterWork {
    case packet(ControlPacket)
    case finish(Data, NativeControlClose?)
}

private struct HeldInput {
    private var keys: [(code: UInt32, meta: UInt32)] = []
    private var touch: (x: Int, y: Int, width: Int, height: Int)?

    func canWrite(_ transition: AndroidInputEvent?) -> Bool {
        guard case let .key(0, code, _)? = transition else { return true }
        return keys.count < 64 || keys.contains { $0.code == code }
    }

    mutating func record(_ transition: AndroidInputEvent?) {
        switch transition {
        case let .key(0, code, meta)?:
            if let index = keys.firstIndex(where: { $0.code == code }) { keys[index].meta = meta }
            else { keys.append((code, meta)) }
        case let .key(1, code, _)?:
            keys.removeAll { $0.code == code }
        case let .touch(0, x, y, width, height)?:
            touch = (x, y, width, height)
        case let .touch(2, x, y, width, height)? where touch != nil:
            touch = (x, y, width, height)
        case .touch(1, _, _, _, _)?, .touch(3, _, _, _, _)?:
            touch = nil
        default:
            break
        }
    }

    func releasePackets(width: Int?, height: Int?) -> Data {
        var bytes = Data()
        if let touch {
            let currentWidth = max(1, min(8192, width ?? touch.width))
            let currentHeight = max(1, min(8192, height ?? touch.height))
            let x = project(touch.x, from: touch.width, to: currentWidth)
            let y = project(touch.y, from: touch.height, to: currentHeight)
            bytes.append(ScrcpyControl.encode(.touch(action: 1, x: x, y: y, width: currentWidth, height: currentHeight)))
        }
        for key in keys.reversed() {
            bytes.append(ScrcpyControl.encode(.key(action: 1, keycode: key.code, metastate: key.meta)))
        }
        return bytes
    }

    private func project(_ position: Int, from original: Int, to current: Int) -> Int {
        let bounded = max(0, min(position, max(1, original) - 1))
        if original == current { return bounded }
        let progress = Double(bounded) / Double(max(1, original))
        return Int(progress * Double(current))
    }
}

struct NativeVideoDiagnostics {
    var packets = 0
    var bytes = 0
    var decodedFrames = 0
    var width: Int?
    var height: Int?
    var decoderErrors = 0
    var lastDecoderStatus: Int32?
    var summary: String {
        let size = width.flatMap { w in height.map { "\(w)x\($0)" } } ?? "unavailable"
        let status = lastDecoderStatus.map(String.init) ?? "unavailable"
        return "video packets=\(packets), bytes=\(bytes), decoded frames=\(decodedFrames), announced size=\(size), decoder errors=\(decoderErrors), last decoder status=\(status)"
    }
}

private final class NativeControlClose: Sendable {
    let deadline: DispatchTime
    let completion: Task<Void, Never>
    private let closed = DispatchGroup()

    init(deadline: DispatchTime) {
        self.deadline = deadline
        closed.enter()
        completion = Task.detached(priority: .utility) { [closed] in
            await withCheckedContinuation { continuation in
                closed.notify(queue: DispatchQueue.global(qos: .utility)) { continuation.resume() }
            }
        }
    }

    func complete() { closed.leave() }
}

final class NativeTransport: @unchecked Sendable {
    private let lock = NSLock()
    private let retryWakeup = DispatchSemaphore(value: 0)
    private var started = false
    private var stopped = false
    private var gracefulClose: NativeControlClose?
    private var video: SocketChannel?
    private var control: SocketChannel?
    private var diagnostics = NativeVideoDiagnostics()
    private let inputQueue = DispatchQueue(label: "DroidAlly.input", qos: .userInitiated)
    private var pendingInput: [ControlPacket] = []
    private var pendingInputBytes = 0
    private var writingInputBytes = 0
    private var drainingInput = false
    private var inputSaturated = false
    private var heldInput = HeldInput()
    private static let maxInputPackets = 128
    private static let maxInputBytes = 512 * 1024
    private static let releaseTimeout: DispatchTimeInterval = .milliseconds(200)
    #if DEBUG
    var testingBeforeControlWrite: (() -> Void)?
    #endif
    var onFrame: ((CGImage,Int) -> Void)?
    var onSize: ((Int,Int) -> Void)?
    var onFailure: ((Error) -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var startupDiagnostic: String { lock.lock(); defer { lock.unlock() }; return diagnostics.summary }
    func stop() { shutdownChannels() }

    /// Fence new input synchronously. The task completes when the owned sockets
    /// have shut down, even if the control writer or peer cannot make progress.
    @discardableResult
    func stopGracefully() -> Task<Void, Never>? {
        let request: (close: NativeControlClose, startWriter: SocketChannel?, new: Bool)? = lock.withLock {
            if let gracefulClose { return (gracefulClose, nil, false) }
            guard !stopped, let control else { return nil }
            let close = NativeControlClose(deadline: .now() + Self.releaseTimeout)
            gracefulClose = close
            discardPendingInput()
            guard !drainingInput else { return (close, nil, true) }
            drainingInput = true
            return (close, control, true)
        }
        guard let request else { stop(); return nil }
        if request.new {
            // A separate timer owns the deadline even while a send or the
            // serial writer is blocked. Shutdown interrupts their socket I/O.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: request.close.deadline) { [weak self] in self?.stop() }
            if let channel = request.startWriter {
                inputQueue.async { [self, channel] in drainInput(channel) }
            }
        }
        return request.close.completion
    }

    private func shutdownChannels(reporting error: Error? = nil) {
        let channels: (SocketChannel?, SocketChannel?, NativeControlClose?)? = lock.withLock {
            guard !stopped else { return nil }
            stopped = true
            let channels = (video, control, gracefulClose)
            video = nil
            control = nil
            discardPendingInput()
            writingInputBytes = 0
            heldInput = HeldInput()
            return channels
        }
        guard let (video, control, close) = channels else { return }
        retryWakeup.signal()
        video?.shutdown()
        control?.shutdown()
        close?.complete()
        if close == nil, let error { onFailure?(error) }
    }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func fail(_ error: Error) {
        shutdownChannels(reporting: error)
    }

    func send(_ event: AndroidInputEvent) { enqueue(ControlPacket(event)) }

    func resize(width: Int, height: Int) {
        enqueue(ControlPacket(bytes: ScrcpyControl.resize(width: width, height: height), replacement: .resize))
    }

    private func enqueue(_ packet: ControlPacket) {
        let channel: SocketChannel? = lock.withLock {
            guard !stopped, gracefulClose == nil, !inputSaturated, let control else { return nil }
            let tail = pendingInput.last
            let replacesTail = packet.replacement != nil && packet.replacement == tail?.replacement
            let replacedBytes = replacesTail ? tail?.bytes.count ?? 0 : 0
            let bytes = pendingInputBytes + writingInputBytes + packet.bytes.count - replacedBytes
            let count = pendingInput.count + (writingInputBytes == 0 ? 0 : 1) + (replacesTail ? 0 : 1)
            if bytes > Self.maxInputBytes || count > Self.maxInputPackets {
                inputSaturated = true
                discardPendingInput()
            } else {
                if replacesTail { pendingInput.removeLast() }
                pendingInput.append(packet)
                pendingInputBytes = bytes - writingInputBytes
            }
            guard !drainingInput else { return nil }
            drainingInput = true
            return control
        }
        guard let channel else { return }
        inputQueue.async { [self, channel] in drainInput(channel) }
    }

    // Caller holds lock.
    private func discardPendingInput() {
        pendingInput.removeAll()
        pendingInputBytes = 0
    }

    private func drainInput(_ channel: SocketChannel) {
        let overload = BridgeError.message("Android input fell behind and this session closed. Reopen the app to reconnect. Check Android before repeating an action.")
        while true {
            guard let work = nextControlWork() else { return }
            let packet: ControlPacket
            switch work {
            case .packet(let next): packet = next
            case let .finish(releases, close):
                finishControl(channel, releases: releases, request: close, overload: overload)
                return
            }

            #if DEBUG
            testingBeforeControlWrite?()
            #endif
            let budget = SocketBudget(deadline: .now() + .seconds(2), isStopped: { [self] in isStopped })
            do {
                let transmitted = try channel.write(packet.bytes, budget: budget) { [self] send in
                    lock.withLock { !stopped && gracefulClose == nil ? send() : nil }
                }
                lock.withLock {
                    guard !stopped else { return }
                    writingInputBytes = 0
                    if transmitted { heldInput.record(packet.transition) }
                }
            } catch {
                let saturated = lock.withLock { inputSaturated }
                if saturated || error is SocketDeadlineExceeded { fail(overload) }
                else { fail(error) }
                return
            }
        }
    }

    private func nextControlWork() -> ControlWriterWork? {
        lock.withLock {
            if !stopped {
                if gracefulClose == nil, !inputSaturated, let packet = pendingInput.first {
                    if heldInput.canWrite(packet.transition) {
                        pendingInput.removeFirst()
                        pendingInputBytes -= packet.bytes.count
                        writingInputBytes = packet.bytes.count
                        return .packet(packet)
                    }
                    inputSaturated = true
                    discardPendingInput()
                }
                if gracefulClose != nil || inputSaturated {
                    // Keep writer admission closed while the final bytes are sent.
                    return .finish(heldInput.releasePackets(width: diagnostics.width, height: diagnostics.height), gracefulClose)
                }
            }
            drainingInput = false
            return nil
        }
    }

    private func finishControl(_ channel: SocketChannel, releases: Data, request: NativeControlClose?, overload: Error) {
        let deadline = request?.deadline ?? (.now() + Self.releaseTimeout)
        let budget = SocketBudget(deadline: deadline, isStopped: { [self] in isStopped })
        if request == nil {
            _ = try? channel.write(releases, budget: budget)
            fail(overload)
            return
        }
        do {
            try channel.write(releases, budget: budget)
            try budget.check()
            // The pinned server reads CONTROL to EOF. Send FIN in order after
            // the releases and let the peer finish before closing its video.
            if channel.finishWriting() { return }
        } catch { /* The deadline or broken socket can end the grace period. */ }
        stop()
    }

    func start(port: UInt16, package: String?, timeout: DispatchTimeInterval = .seconds(6)) async throws {
        try lock.withLock {
            if stopped { throw CancellationError() }
            guard !started else { throw BridgeError.message("Android transport startup has already been attempted") }
            started = true
        }
        let budget = SocketBudget(deadline: .now() + timeout, isStopped: { [self] in isStopped })
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    let video: SocketChannel
                    let control: SocketChannel
                    do {
                        (video, control) = try handshake(port: port, budget: budget)
                    } catch {
                        let cancelled = isStopped
                        stop()
                        continuation.resume(throwing: cancelled ? CancellationError() : error)
                        return
                    }
                    if let package { enqueue(ControlPacket(bytes: ScrcpyControl.startApp(package))) }
                    continuation.resume()
                    stream(video: video, control: control)
                }
            }
        }, onCancel: { self.stop() })
    }

    private func connect(port: UInt16, budget: SocketBudget, storingAt keyPath: ReferenceWritableKeyPath<NativeTransport, SocketChannel?>) throws -> SocketChannel {
        try budget.check()
        let socket = try SocketChannel()
        try lock.withLock {
            if stopped { throw CancellationError() }
            self[keyPath: keyPath] = socket
        }
        try socket.connect(port: port, budget: budget)
        return socket
    }

    private func findVideoSocket(port: UInt16, budget: SocketBudget) throws -> SocketChannel {
        while true {
            try budget.check()
            do {
                let socket = try connect(port: port, budget: budget, storingAt: \.video)
                if try socket.read(1, budget: budget).first == 0 { return socket }
            } catch {
                // ADB can accept then close connections while scrcpy starts.
                // Retrying never renews the original handshake deadline.
                try budget.check()
            }
            lock.withLock { video = nil }
            _ = retryWakeup.wait(timeout: min(.now() + .milliseconds(150), budget.deadline))
        }
    }

    private func handshake(port: UInt16, budget: SocketBudget) throws -> (SocketChannel, SocketChannel) {
        let video: SocketChannel
        do {
            video = try findVideoSocket(port: port, budget: budget)
        } catch is SocketDeadlineExceeded {
            throw BridgeError.message("The Android video service didn’t respond before its connection deadline. Reconnect the device and try again.")
        }
        do {
            // The pinned server waits for the control connection before
            // sending the device name and H.264 codec identifier on video.
            let control = try connect(port: port, budget: budget, storingAt: \.control)
            _ = try video.read(64, budget: budget)
            guard try video.read(4, budget: budget).number(0, 4) == 0x68323634 else {
                throw BridgeError.message("Expected pinned H.264 video codec")
            }
            try budget.check()
            return (video, control)
        } catch is SocketDeadlineExceeded {
            throw BridgeError.message("The Android video service didn’t finish its startup handshake before its connection deadline. Reconnect the device and try again.")
        }
    }

    private func stream(video: SocketChannel, control: SocketChannel) {
        // Device messages are drained so clipboard notifications can never
        // fill the control socket and stall Android input processing.
        DispatchQueue.global(qos: .utility).async { [self, control] in
            do { while !isStopped { _ = try control.read(1) } }
            catch { fail(error) }
        }
        let decoder = H264Decoder()
        var packetBytes = 0
        decoder.output = { [weak self] frame in
            guard let self else { return }
            self.lock.withLock { self.diagnostics.decodedFrames += 1 }
            self.onFrame?(frame, packetBytes)
        }
        decoder.onDecodeError = { [weak self] status in
            guard let self else { return }
            let count = self.lock.withLock {
                self.diagnostics.decoderErrors += 1
                self.diagnostics.lastDecoderStatus = status
                return self.diagnostics.decoderErrors
            }
            // A damaged stream must not produce an unbounded log.
            if count <= 4 { self.onDiagnostic?("VideoToolbox output status \(status), callback error \(count)") }
        }
        do {
            while !isStopped {
                let header = try video.read(12)
                if header[0] & 0x80 != 0 {
                    let width = Int(header.number(4, 4)), height = Int(header.number(8, 4))
                    guard width > 0, height > 0, width <= 8192, height <= 8192 else {
                        throw BridgeError.message("Invalid Android frame dimensions")
                    }
                    lock.withLock { diagnostics.width = width; diagnostics.height = height }
                    onSize?(width, height)
                    continue
                }
                let size = Int(header.number(8, 4)), packet = try video.read(size)
                packetBytes = size
                lock.withLock { diagnostics.packets += 1; diagnostics.bytes += size }
                try decoder.decode(packet, pts: header.number(0, 8) & 0x1fff_ffff_ffff_ffff)
            }
        } catch { fail(error) }
        decoder.finish()
    }
}
