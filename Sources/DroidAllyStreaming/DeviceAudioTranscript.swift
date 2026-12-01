import Darwin
import Foundation
import DroidAllyCore

/// Drains the real supervisor PTY relay without tying playback to log volume.
/// Startup retains a fixed prefix for the protocol receipts. Failure evidence
/// retains the initial supervisor identity and a bounded tail of recent output.
final class DeviceAudioTranscript: @unchecked Sendable {
    struct Startup: Sendable {
        var acquired = false
        var busy = false
        var latched = false
        var ready = false
        var exceeded = false
    }

    private static let startupLimit = 256 * 1024
    private static let headLimit = 12 * 1024
    private static let tailLimit = 48 * 1024
    private let queue = DispatchQueue(label: "DroidAlly.audio-transcript", qos: .utility)
    let pipe = Pipe()
    private let source: DispatchSourceRead
    private let log: URL
    private var prefix = Data()
    private var tail = Data()
    private var total = 0
    private var startup = Startup()
    private var startupDirty = false
    private var logDirty = false
    private var nextPublication: TimeInterval = 0
    private var buffer = [UInt8](repeating: 0, count: 16 * 1024)

    init(log: URL) throws {
        self.log = log
        let readHandle = pipe.fileHandleForReading
        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw BridgeError.message("Cannot prepare the audio diagnostics pipe.")
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.collect() }
        source.setCancelHandler { try? readHandle.close() }
        source.activate()
    }

    deinit { source.cancel() }

    /// A child or exec failure cannot leave an extra writer in the Mac host.
    func finishLaunching() { try? pipe.fileHandleForWriting.close() }

    func poll(starting: Bool) async -> Startup {
        await withCheckedContinuation { continuation in
            queue.async {
                self.collect()
                self.persistIfChanged()
                if starting, self.startupDirty {
                    let text = String(decoding: self.prefix, as: UTF8.self)
                    self.startup.acquired = text.contains("\"event\":\"supervisor_owner_acquired\"")
                    self.startup.busy = text.contains("\"event\":\"supervisor_owner_busy\"")
                    self.startup.latched = text.contains("\"event\":\"supervisor_failure_latched\"")
                    self.startup.ready = DeviceAudioRouter.hasInitializedOutput(text)
                    self.startup.exceeded = self.total > Self.startupLimit
                    self.startupDirty = false
                }
                continuation.resume(returning: self.startup)
            }
        }
    }

    func diagnostics() async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                self.collect()
                continuation.resume(returning: String(decoding: self.retainedOutput(), as: UTF8.self))
            }
        }
    }

    func finish() async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                self.collect()
                self.source.cancel()
                continuation.resume(returning: String(decoding: self.retainedOutput(), as: UTF8.self))
            }
        }
    }

    private func collect() {
        guard !source.isCancelled else { return }
        let fd = pipe.fileHandleForReading.fileDescriptor
        // Yield the utility queue whenever a client produces continuous output.
        for _ in 0..<4 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                let remaining = Self.startupLimit - prefix.count
                if remaining > 0 { prefix.append(contentsOf: buffer.prefix(min(count, remaining))) }
                total = min(Self.startupLimit + 1, total + count)
                let discard = tail.count + count - Self.tailLimit
                if discard > 0 { tail.removeFirst(discard) }
                tail.append(contentsOf: buffer.prefix(count))
                startupDirty = true
                logDirty = true
                continue
            }
            if count == 0 { source.cancel() }
            else if errno == EINTR { continue }
            else if errno != EAGAIN && errno != EWOULDBLOCK { source.cancel() }
            return
        }
    }

    private func retainedOutput() -> Data {
        if total <= Self.headLimit + Self.tailLimit { return prefix }
        var output = Data(prefix.prefix(Self.headLimit))
        output.append(Data("\n[Older audio diagnostics omitted]\n".utf8))
        output.append(tail)
        return output
    }

    private func persistIfChanged() {
        let now = ProcessInfo.processInfo.systemUptime
        guard logDirty, now >= nextPublication else { return }
        nextPublication = now + 1
        do {
            try retainedOutput().write(to: log, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
            logDirty = false
        } catch {
            // The in-memory protocol receipts still govern the audio session.
        }
    }
}
