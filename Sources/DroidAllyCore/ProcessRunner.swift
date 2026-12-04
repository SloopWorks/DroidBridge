import Foundation
import Darwin

public struct ProcessResult {
    public let output: String
    public let status: Int32
}

/// Bounded subprocess execution without a shell. Combined stdout/stderr is staged to
/// a temporary file so a verbose child cannot deadlock a pipe or exhaust memory.
public enum ProcessRunner {
    public static func run(_ executable: String, arguments: [String], environment: [String: String] = [:], timeout: TimeInterval = 20, allowNonZeroExit: Bool = false, standardInput: Data? = nil, cancelOnTaskCancellation: Bool = false) async throws -> ProcessResult {
        if cancelOnTaskCancellation { try Task.checkCancellation() }
        let command = Task.detached(priority: .userInitiated) {
            try runBlocking(executable, arguments: arguments, environment: environment, timeout: timeout, allowNonZeroExit: allowNonZeroExit, standardInput: standardInput)
        }
        return try await withTaskCancellationHandler {
            try await command.value
        } onCancel: {
            if cancelOnTaskCancellation { command.cancel() }
        }
    }

    private static func inputHandle(_ data: Data) throws -> FileHandle {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-input-\(UUID().uuidString)").path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BridgeError.message("Couldn’t open private command input.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // The child inherits the descriptor only as stdin. No named file
        // contains the input, even if DroidAlly or the child is terminated.
        guard unlink(path) == 0 else { throw BridgeError.message("Couldn’t secure private command input.") }
        try handle.write(contentsOf: data)
        try handle.seek(toOffset: 0)
        return handle
    }

    private static func runBlocking(_ executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval, allowNonZeroExit: Bool, standardInput: Data?) throws -> ProcessResult {
            try Task.checkCancellation()
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("droidally-\(UUID().uuidString).log")
            FileManager.default.createFile(atPath: path.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: path) }
            let handle = try FileHandle(forWritingTo: path)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            // USB and explicit `adb pair/connect` do not require ambient Bonjour
            // browsing. This affects only a server newly started by our child;
            // an existing shared server is never restarted or reconfigured.
            if URL(fileURLWithPath: executable).lastPathComponent == "adb" {
                process.environment?["ADB_MDNS"] = "0"
            }
            process.standardOutput = handle
            process.standardError = handle
            process.standardInput = try standardInput.map(inputHandle) ?? FileHandle.nullDevice
            try Task.checkCancellation()
            try process.run()
            let deadline = Date().addingTimeInterval(max(0.1, timeout))
            while process.isRunning && Date() < deadline && !Task.isCancelled {
                Thread.sleep(forTimeInterval: 0.02)
                if let size = try? FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber, size.intValue > 4 * 1024 * 1024 { break }
            }
            let exceeded = process.isRunning
            if exceeded {
                process.terminate()
                let grace = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.02) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            try Task.checkCancellation()
            let reader = try FileHandle(forReadingFrom: path)
            defer { try? reader.close() }
            let data = try reader.read(upToCount: 4 * 1024 * 1024) ?? Data()
            let output = String(decoding: data, as: UTF8.self)
            if exceeded { throw BridgeError.message("Command exceeded its time or output limit: \(URL(fileURLWithPath: executable).lastPathComponent). \(output.suffix(1000))") }
            guard allowNonZeroExit || process.terminationStatus == 0 else { throw BridgeError.message("\(URL(fileURLWithPath: executable).lastPathComponent) failed (\(process.terminationStatus)): \(output.suffix(3000))") }
            return ProcessResult(output: output, status: process.terminationStatus)
    }
}
