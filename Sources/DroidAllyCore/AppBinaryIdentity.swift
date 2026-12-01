import Foundation
import CryptoKit
import Darwin
import MachO

/// A generated app is a distinct app, even when its code comes from the same
/// release. macOS networking uses LC_UUID as an identity shortcut (TN3178).
/// Change only private staged copies, then sign them; never patch running code.
public enum AppBinaryIdentity {
    public static let format = 1

    public static func personalize(_ executable: URL, identifier: String) throws {
        var metadata = stat()
        guard lstat(executable.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_nlink == 1,
              metadata.st_size > 0, metadata.st_size <= 256 * 1024 * 1024 else {
            throw BridgeError.message("Unsafe staged app executable")
        }
        let original = try Data(contentsOf: executable)
        let result = try personalized(original, identifier: identifier)
        // Packaged scrcpy is 0555. Only this owned, non-hardlinked staging copy
        // becomes writable, and its original permissions are restored on exit.
        let permissions = metadata.st_mode & 0o7777
        guard chmod(executable.path, permissions | S_IWUSR) == 0 else { throw BridgeError.message("Cannot prepare staged executable permissions") }
        defer { _ = chmod(executable.path, permissions) }
        let handle = try FileHandle(forWritingTo: executable)
        defer { try? handle.close() }
        try handle.write(contentsOf: result)
        try handle.synchronize()
    }

    public static func personalized(_ original: Data, identifier: String) throws -> Data {
        guard !identifier.isEmpty, identifier.utf8.count <= 1024 else { throw invalid() }
        var bytes = original
        let offsets = try uuidOffsets(original)
        for offset in offsets {
            let start = original.startIndex + offset
            var seed = Data("DroidAlly.app-uuid.v1\u{0}\(identifier)\u{0}".utf8)
            seed.append(original[start..<(start + 16)])
            var uuid = Array(SHA256.hash(data: seed).prefix(16))
            uuid[6] = (uuid[6] & 0x0f) | 0x80 // RFC 9562 version 8, application-defined hash.
            uuid[8] = (uuid[8] & 0x3f) | 0x80
            let destination = bytes.startIndex + offset
            bytes.replaceSubrange(destination..<(destination + 16), with: uuid)
        }
        return bytes
    }

    /// Compare actual code, not a self-reported source hash in Info.plist.
    /// codesign normalizes the signature-dependent LINKEDIT fields on removal.
    public static func matches(_ executable: URL, source: URL, identifier: String) async throws -> Bool {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("droidally-code-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let expected = root.appendingPathComponent("expected"), actual = root.appendingPathComponent("actual")
        try ManagedAppCloneCopy.copy(source, to: expected)
        try ManagedAppCloneCopy.copy(executable, to: actual)
        for file in [expected, actual] {
            _ = try await ProcessRunner.run("/usr/bin/codesign", arguments: ["--remove-signature", file.path], timeout: 10)
        }
        try personalize(expected, identifier: identifier)
        return try Data(contentsOf: expected) == Data(contentsOf: actual)
    }

    static func uuidOffsets(_ bytes: Data) throws -> [Int] {
        let binary = MachOBinary(bytes: bytes)
        do {
            var offsets: [Int] = []
            for slice in try binary.slices() {
                var offset: Int?
                try binary.forEachCommand(in: slice) { command in
                    guard command.identifier == LC_UUID else { return }
                    guard command.range.count == MemoryLayout<uuid_command>.size, offset == nil else { throw invalid() }
                    offset = command.range.lowerBound + MemoryLayout<load_command>.size
                }
                guard let offset else { throw invalid() }
                offsets.append(offset)
            }
            return offsets
        } catch is MachOBinary.ParseError {
            throw invalid()
        }
    }
    private static func invalid() -> BridgeError { .message("Invalid or unsupported Mach-O app identity") }
}
