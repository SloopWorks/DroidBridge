import Foundation
import Darwin
import DroidAllyCore

/// A receipt is written before any remote staging. It contains no command or
/// arbitrary deletion path: every cleanup target is derived from a validated
/// scrcpy session ID. Active application/wrapper owners are never reconciled.
struct SessionReceipt: Codable {
    let ownerPID: Int32
    let ownerStart: UInt64?
    let serial: String
    let scid: String
    init(ownerPID: Int32, serial: String, scid: String, ownerStart: UInt64? = nil) {
        self.ownerPID = ownerPID
        self.ownerStart = ownerStart
        self.serial = serial
        self.scid = scid
    }
    static var directory: URL { CompanionQAScope.current?.receiptDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DroidAlly/Receipts",isDirectory:true) }
    var remote: String { "/data/local/tmp/droidally-\(scid).jar" }
    var socket: String { "localabstract:scrcpy_\(scid)" }
    var valid: Bool {
        ownerPID > 1 && (ownerStart.map { $0 > 0 } ?? true) &&
            (try? AndroidDiscovery.validateSerial(serial)) != nil &&
            scid.range(of: "^[0-7][0-9a-f]{7}$", options: .regularExpression) != nil
    }
    var hasLiveOwner: Bool {
        if let ownerStart, let current = CompanionBrokerOwner.live(ownerPID) { return current.start == ownerStart }
        // Older receipts have only a PID. Also retain the receipt if a live
        // process is present but its kernel identity could not be inspected.
        return kill(ownerPID, 0) == 0 || errno == EPERM
    }
    func save(directory: URL = Self.directory) throws -> URL {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let url = directory.appendingPathComponent(scid+".json")
        try JSONEncoder().encode(self).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        return url
    }
}

extension BridgeSession {
    /// Called before discovering devices. Offline failures retain their receipt
    /// for the next launch; cleanup never kills ADB or touches another owner.
    public nonisolated static func recoverAbandonedSessions(toolchain: Toolchain) async -> [String] {
        await recoverAbandonedSessions(toolchain:toolchain,receiptsDirectory:SessionReceipt.directory)
    }

    nonisolated static func recoverAbandonedSessions(toolchain: Toolchain, receiptsDirectory: URL, timeBudget: TimeInterval = 15) async -> [String] {
        // Leave time for ProcessRunner to terminate and reap an overdue child.
        let workDeadline = ProcessInfo.processInfo.systemUptime + max(0, timeBudget - 1)
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(
            at: receiptsDirectory, includingPropertiesForKeys: Array(keys),
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else { return [] }
        var messages: [String] = []
        var connectedSerials: Set<String>?
        var attempts = 0
        func report(_ message: String) {
            if messages.count < 15 { messages.append(message) }
            else if messages.count == 15 { messages.append("Additional session recovery details omitted.") }
        }
        func run(_ arguments: [String]) async throws -> ProcessResult {
            let remaining = workDeadline - ProcessInfo.processInfo.systemUptime
            guard remaining >= 0.1 else { throw BridgeError.message("Session recovery reached its time limit.") }
            return try await ProcessRunner.run(toolchain.adb, arguments: arguments, environment: toolchain.environment, timeout: min(5, remaining))
        }

        while let next = files.nextObject() {
            if Task.isCancelled { break }
            if ProcessInfo.processInfo.systemUptime >= workDeadline {
                report("Deferred remaining abandoned sessions until next launch.")
                break
            }
            guard let file = next as? URL, file.pathExtension == "json",
                  let attributes = try? file.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink != true, (attributes.fileSize ?? 4097) <= 4096,
                  let bytes = try? Data(contentsOf: file), bytes.count <= 4096,
                  let receipt = try? JSONDecoder().decode(SessionReceipt.self, from: bytes), receipt.valid,
                  file.lastPathComponent == receipt.scid + ".json" else { continue }
            if receipt.hasLiveOwner { continue }

            if connectedSerials == nil {
                do {
                    let inventory = try await run(["devices", "-l"])
                    connectedSerials = Set(AndroidDiscovery.parseDevices(inventory.output).filter { $0.state == "device" }.map(\.serial))
                } catch is CancellationError {
                    break
                } catch {
                    report("Deferred abandoned session recovery. Couldn’t read the Android device list: \(error.localizedDescription.prefix(240))")
                    break
                }
            }
            guard connectedSerials?.contains(receipt.serial) == true else {
                report("Deferred abandoned session \(receipt.scid). Reconnect and authorize its Android device, then reopen DroidAlly.")
                continue
            }
            guard attempts < 64 else {
                report("Deferred additional abandoned sessions until next launch.")
                break
            }
            attempts += 1
            do {
                // Inspect the exact forward immediately before removing it.
                let list = try await run(["forward", "--list"])
                let owned = list.output.components(separatedBy:.newlines).compactMap { line -> String? in
                    let columns = line.split(whereSeparator:{$0.isWhitespace}).map(String.init)
                    return columns.count == 3 && columns[0] == receipt.serial && columns[2] == receipt.socket ? columns[1] : nil
                }
                guard owned.count <= 1 else { throw BridgeError.message("Multiple Android forwards matched this session.") }
                if let endpoint = owned.first {
                    guard endpoint.hasPrefix("tcp:"), let port = UInt16(endpoint.dropFirst(4)), port > 0 else {
                        throw BridgeError.message("The Android forward did not use a local TCP port.")
                    }
                    _ = try await run(["-s", receipt.serial, "forward", "--remove", endpoint])
                }
                _ = try await run(["-s", receipt.serial, "shell", "rm", "-f", receipt.remote])
                try? FileManager.default.removeItem(at:file)
                report("Recovered abandoned session \(receipt.scid) on \(receipt.serial).")
            } catch is CancellationError {
                break
            } catch {
                report("Deferred abandoned session \(receipt.scid): \(error.localizedDescription.prefix(240))")
            }
        }
        return messages
    }
}
