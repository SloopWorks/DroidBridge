import Foundation
import Darwin

public struct ProcessResult {
    public let output: String
    public let status: Int32
}

/// Execute an argument array without a shell. Drain combined output asynchronously
/// and reap exactly our child, even when the caller cancels.
public enum ProcessRunner {
    public static func run(_ executable: String, arguments: [String], environment: [String: String] = [:], timeout: TimeInterval = 20, allowNonZeroExit: Bool = false) async throws -> ProcessResult {
        let command = Command(executable, arguments: arguments, environment: environment, timeout: timeout, allowNonZeroExit: allowNonZeroExit)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                Command.queue.async { command.start(continuation) }
            }
        } onCancel: {
            Command.queue.async { command.cancel() }
        }
    }

    private final class Command: @unchecked Sendable {
        // The queue owns all mutable state. Its handlers never wait for I/O or a child.
        static let queue = DispatchQueue(label: "com.sloopworks.droidally.process-runner", qos: .userInitiated)
        private static let outputLimit = 4 * 1024 * 1024
        private let executable: URL
        private let arguments: [String]
        private let environment: [String: String]
        private let deadline: DispatchTime
        private let allowNonZeroExit: Bool
        private var continuation: CheckedContinuation<ProcessResult, Error>?
        private var pid: pid_t?
        private var childSource: DispatchSourceProcess?
        private var outputSource: DispatchSourceRead?
        private var timer: DispatchSourceTimer?
        private var output = Data()
        private var cancelled = false
        private var stopReason: StopReason?
        private enum StopReason {
            case cancelled
            case limit
            case error(POSIXError)
        }

        init(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, allowNonZeroExit: Bool) {
            self.executable = URL(fileURLWithPath: executable)
            self.arguments = arguments
            self.environment = environment
            self.allowNonZeroExit = allowNonZeroExit
            deadline = .now() + (timeout.isFinite ? min(Double(Int32.max), max(0.1, timeout)) : 20)
        }

        func start(_ continuation: CheckedContinuation<ProcessResult, Error>) {
            self.continuation = continuation
            guard !cancelled else { finish(.failure(CancellationError())); return }
            guard DispatchTime.now() < deadline else { finish(.failure(limitError())); return }
            do {
                let (pid, fd) = try spawn()
                self.pid = pid
                let outputSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.queue)
                outputSource.setEventHandler { self.drainOutput() }
                outputSource.setCancelHandler { _ = Darwin.close(fd) }
                self.outputSource = outputSource
                outputSource.activate()

                let childSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.queue)
                childSource.setEventHandler { _ = self.reap() }
                self.childSource = childSource
                childSource.activate()

                let timer = DispatchSource.makeTimerSource(queue: Self.queue)
                timer.setEventHandler { self.deadlineReached() }
                timer.schedule(deadline: deadline)
                self.timer = timer
                timer.activate()
                // A short-lived child can have already exited before sources were active.
                _ = reap()
            } catch {
                finish(.failure(error))
            }
        }

        func cancel() {
            cancelled = true
            stop(.cancelled)
        }

        private func deadlineReached() {
            if reap() { return }
            if stopReason == nil { stop(.limit) }
            else if let pid {
                // The kernel cannot reuse the PID until this owner reaps it.
                _ = Darwin.kill(pid, SIGKILL)
                timer?.schedule(deadline: .now() + .milliseconds(100))
            }
        }

        private func stop(_ reason: StopReason) {
            guard stopReason == nil else { return }
            stopReason = reason
            if !reap(), let pid {
                _ = Darwin.kill(pid, SIGTERM)
                timer?.schedule(deadline: .now() + .milliseconds(500))
            }
        }

        private func reap() -> Bool {
            guard let pid else { return true }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
            if result == 0 { return false }
            self.pid = nil
            guard result == pid else { finish(.failure(Self.failure(errno))); return true }
            // A descendant may still hold stdout/stderr open. Take the bytes
            // available at direct child exit without waiting for descendant EOF.
            drainOutput()
            switch stopReason {
            case .cancelled: finish(.failure(CancellationError()))
            case .limit: finish(.failure(limitError()))
            case .error(let error): finish(.failure(error))
            case nil:
                let signal = status & 0x7f
                let exit = signal == 0 ? (status >> 8) & 0xff : signal
                let text = String(decoding: output, as: UTF8.self)
                if allowNonZeroExit || exit == 0 { finish(.success(ProcessResult(output: text, status: exit))) }
                else { finish(.failure(BridgeError.message("\(executable.lastPathComponent) failed (\(exit)): \(text.suffix(3000))"))) }
            }
            return true
        }

        private func drainOutput() {
            guard let source = outputSource else { return }
            if stopReason != nil { closeOutput(); return }
            let fd = Int32(source.handle)
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let remaining = Self.outputLimit - output.count
                let count = Darwin.read(fd, &buffer, min(buffer.count, remaining + 1))
                if count > 0 {
                    output.append(contentsOf: buffer.prefix(min(count, remaining)))
                    if count > remaining { closeOutput(); stop(.limit); return }
                } else if count == 0 { closeOutput(); return }
                else if errno == EAGAIN || errno == EWOULDBLOCK { return }
                else if errno != EINTR { let error = Self.failure(errno); closeOutput(); stop(.error(error)); return }
            }
        }

        private func limitError() -> BridgeError {
            let text = String(decoding: output, as: UTF8.self)
            return .message("Command exceeded its time or output limit: \(executable.lastPathComponent). \(text.suffix(1000))")
        }

        private func closeOutput() { outputSource?.cancel(); outputSource = nil }

        private func finish(_ result: Result<ProcessResult, Error>) {
            closeOutput()
            childSource?.cancel(); childSource = nil
            timer?.cancel(); timer = nil
            output = Data()
            let waiter = continuation; continuation = nil
            waiter?.resume(with: result)
        }

        private func spawn() throws -> (pid_t, Int32) {
            var descriptors: [Int32] = [-1, -1]
            try Self.check(pipe(&descriptors) == 0 ? 0 : errno)
            var keepReader = false
            defer {
                if !keepReader { _ = Darwin.close(descriptors[0]) }
                _ = Darwin.close(descriptors[1])
            }
            for index in descriptors.indices {
                let fd = descriptors[index]
                if fd <= STDERR_FILENO {
                    let copy = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                    try Self.check(copy < 0 ? errno : 0)
                    _ = Darwin.close(fd)
                    descriptors[index] = copy
                } else {
                    try Self.check(fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ? errno : 0)
                }
            }
            try Self.check(fcntl(descriptors[0], F_SETFL, O_NONBLOCK) < 0 ? errno : 0)

            var argv = try Self.cStrings([executable.path] + arguments)
            defer { argv.forEach { free($0) } }
            var childEnvironment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            // This only applies to a server started by this ADB invocation.
            // An existing shared server is never restarted or reconfigured.
            if executable.lastPathComponent == "adb" { childEnvironment["ADB_MDNS"] = "0" }
            var envp = try Self.cStrings(childEnvironment.map { "\($0.key)=\($0.value)" })
            defer { envp.forEach { free($0) } }

            var actions: posix_spawn_file_actions_t?
            try Self.check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try Self.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            for fd in [STDOUT_FILENO, STDERR_FILENO] {
                try Self.check(posix_spawn_file_actions_adddup2(&actions, descriptors[1], fd))
            }
            var attributes: posix_spawnattr_t?
            try Self.check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            // GCD workers can inherit blocked signals, and long-lived hosts
            // can ignore SIGTERM to handle it through a dispatch source.
            var signalMask = sigset_t()
            var defaults = sigset_t()
            sigemptyset(&signalMask)
            sigemptyset(&defaults)
            sigaddset(&defaults, SIGTERM)
            try Self.check(posix_spawnattr_setsigmask(&attributes, &signalMask))
            try Self.check(posix_spawnattr_setsigdefault(&attributes, &defaults))
            try Self.check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
            var child: pid_t = 0
            try Self.check(posix_spawn(&child, executable.path, &actions, &attributes, &argv, &envp))
            keepReader = true
            return (child, descriptors[0])
        }

        private static func cStrings(_ strings: [String]) throws -> [UnsafeMutablePointer<CChar>?] {
            var pointers: [UnsafeMutablePointer<CChar>?] = []
            do {
                for string in strings {
                    guard !string.utf8.contains(0) else { throw BridgeError.message("A subprocess argument contains a null byte.") }
                    guard let pointer = strdup(string) else { throw failure(ENOMEM) }
                    pointers.append(pointer)
                }
                pointers.append(nil)
                return pointers
            } catch {
                pointers.forEach { free($0) }
                throw error
            }
        }

        private static func check(_ code: Int32) throws {
            if code != 0 { throw failure(code) }
        }

        private static func failure(_ code: Int32) -> POSIXError {
            POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
