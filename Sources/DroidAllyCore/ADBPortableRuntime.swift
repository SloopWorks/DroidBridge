import Foundation
import CryptoKit
import Darwin
import MachO

/// A relocatable ADB cohort has a bounded, flat inventory. Keeping every dylib
/// beside adb makes its @loader_path references valid in an app or a helper's
/// immutable generation without rewriting signed bytes during installation.
public struct ADBPortableRuntime: Sendable {
    public static let manifestName = "adb-runtime.json"
    public static let maximumFiles = 16
    public static let maximumFileBytes: Int64 = 64 * 1_048_576
    public static let maximumTotalBytes: Int64 = 128 * 1_048_576
    public struct File: Codable, Equatable, Sendable {
        public let name: String
        public let sha256: String
        public let size: Int64
        public init(name: String, sha256: String, size: Int64) {
            self.name = name; self.sha256 = sha256; self.size = size
        }
    }
    private struct Manifest: Codable { let version: Int; let files: [File] }
    public let directory: URL
    private let adbURL: URL
    /// Includes adb and, for a portable cohort, the manifest itself.
    public let files: [File]
    public let isPortable: Bool
    public var extraFiles: [File] { files.filter { $0.name != "adb" } }
    /// Empty for historical, standalone ADB. This preserves existing identities.
    public var identitySuffix: String {
        guard isPortable else { return "" }
        return extraFiles.sorted { $0.name < $1.name }.map { "\n\($0.name):\($0.sha256):\($0.size)" }.joined()
    }
    public static func inventory(adb: URL, requireOwned: Bool = false) throws -> ADBPortableRuntime {
        let directory = adb.deletingLastPathComponent()
        let manifestURL = directory.appendingPathComponent(manifestName)
        var metadata = stat()
        if lstat(manifestURL.path, &metadata) != 0 {
            guard errno == ENOENT else { throw invalid("ADB runtime manifest is unreadable.") }
            let file = try inspect(adb, name: "adb", requireOwned: requireOwned)
            return ADBPortableRuntime(directory: directory, adbURL: adb, files: [file], isPortable: false)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              metadata.st_uid == geteuid() || (!requireOwned && metadata.st_uid == 0),
              metadata.st_mode & 0o022 == 0, metadata.st_size > 0, metadata.st_size <= 16_384 else { throw invalid("ADB runtime manifest ownership or size is unsafe.") }
        let data = try Data(contentsOf: manifestURL)
        guard data.count <= 16_384 else { throw invalid("ADB runtime manifest exceeds its byte budget.") }
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.version == 1, (2..<maximumFiles).contains(manifest.files.count),
              Set(manifest.files.map(\.name)).count == manifest.files.count,
              manifest.files.filter({ $0.name == "adb" }).count == 1 else { throw invalid("ADB runtime inventory has an unsupported version or file count.") }
        var total: Int64 = Int64(data.count)
        for expected in manifest.files {
            guard validName(expected.name), validHash(expected.sha256), expected.size > 0,
                  expected.size <= maximumFileBytes else { throw invalid("ADB runtime inventory contains an invalid file.") }
            total += expected.size
            guard total <= maximumTotalBytes else { throw invalid("ADB runtime inventory exceeds its byte budget.") }
            let url = expected.name == "adb" ? adb : directory.appendingPathComponent(expected.name)
            guard try inspect(url, name: expected.name, requireOwned: requireOwned) == expected else { throw invalid("ADB runtime bytes differ from the signed cohort inventory.") }
        }
        let manifestFile = File(name: manifestName, sha256: hash(data), size: Int64(data.count))
        return ADBPortableRuntime(directory: directory, adbURL: adb, files: manifest.files + [manifestFile], isPortable: true)
    }
    public func copy(to destination: URL) throws {
        for file in files {
            try FileManager.default.copyItem(at: file.name == "adb" ? adbURL : directory.appendingPathComponent(file.name), to: destination.appendingPathComponent(file.name))
        }
    }
    /// The cohort must have no absolute Homebrew paths, ambient @rpath lookup,
    /// or unlisted dylib. This also rejects a dynamic binary with no manifest.
    public func verifyLoadClosure() async throws {
        let libraries = Set(files.map(\.name).filter { $0.hasSuffix(".dylib") })
        for file in files where file.name != Self.manifestName {
            let url = file.name == "adb" ? adbURL : directory.appendingPathComponent(file.name)
            _ = try await ProcessRunner.run("/usr/bin/codesign", arguments: ["--verify", "--strict", url.path], timeout: 10)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: Int(file.size) + 1), bytes.count == file.size,
                  Self.hash(bytes) == file.sha256 else {
                throw Self.invalid("ADB runtime bytes differ from the signed cohort inventory.")
            }
            try Self.validateLoadCommands(bytes, named: file.name, libraries: libraries)
        }
    }

    private static let libraryCommands: Set<UInt32> = [UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB),
                                                       UInt32(LC_LAZY_LOAD_DYLIB), UInt32(LC_LOAD_UPWARD_DYLIB), UInt32(LC_ID_DYLIB)]

    static func validateLoadCommands(_ bytes: Data, named name: String, libraries: Set<String>) throws {
        let binary = MachOBinary(bytes: bytes)
        let library = name != "adb"
        let loaderPrefix = "@loader_path/"
        do {
            let arm64 = try binary.slices().filter { $0.cpuType == CPU_TYPE_ARM64 }
            guard !arm64.isEmpty else { throw MachOBinary.ParseError.invalid }
            for slice in arm64 {
                guard slice.is64Bit, slice.littleEndian, slice.fileType == (library ? MH_DYLIB : MH_EXECUTE) else {
                    throw MachOBinary.ParseError.invalid
                }
                var dependencyCount = 0
                var hasLibraryIdentity = false
                try binary.forEachCommand(in: slice) { command in
                    guard command.range.count.isMultiple(of: 8) else { throw MachOBinary.ParseError.invalid }
                    guard libraryCommands.contains(command.identifier) else { return }
                    dependencyCount += 1
                    guard dependencyCount <= 64 else { throw invalid("ADB dependency count exceeds its bound.") }
                    let path = try binary.dylibName(in: command, slice: slice)
                    if command.identifier == LC_ID_DYLIB {
                        guard library, !hasLibraryIdentity, path == loaderPrefix + name else {
                            throw invalid("An ADB library has an unexpected install name.")
                        }
                        hasLibraryIdentity = true
                    } else {
                        let bundledName = String(path.dropFirst(loaderPrefix.count))
                        guard isSystemLibrary(path) || (path.hasPrefix(loaderPrefix) && validName(bundledName) && libraries.contains(bundledName)) else {
                            throw invalid("ADB has a dependency outside its portable runtime inventory.")
                        }
                    }
                }
                guard !library || hasLibraryIdentity else { throw MachOBinary.ParseError.invalid }
            }
        } catch is MachOBinary.ParseError {
            throw invalid("ADB runtime file has invalid or unsupported Apple silicon load commands: \(name).")
        }
    }

    private static func isSystemLibrary(_ path: String) -> Bool {
        guard path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/Library/") else { return false }
        return path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    static func validName(_ name: String) -> Bool {
        if name == "adb" { return true }
        return name.utf8.count <= 120 && name.hasPrefix("adb-lib") && name.hasSuffix(".dylib") &&
            name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }
    }
    static func validHash(_ hash: String) -> Bool { hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func inspect(_ url: URL, name: String, requireOwned: Bool) throws -> File {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              metadata.st_uid == geteuid() || (!requireOwned && metadata.st_uid == 0),
              metadata.st_mode & 0o022 == 0, metadata.st_size > 0, metadata.st_size <= maximumFileBytes else { throw invalid("ADB runtime file ownership or size is unsafe.") }
        return File(name: name, sha256: try AvailabilityRuntimeStore.digest(url), size: Int64(metadata.st_size))
    }
    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func invalid(_ message: String) -> BridgeError { .message(message) }
}
