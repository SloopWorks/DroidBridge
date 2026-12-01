import Foundation
import Security
import CryptoKit
import Darwin

/// A phone never supplies a path. Only an already running, signed main host may
/// register its exact executable; every subsequent bootstrap revalidates bytes.
public struct CompanionBrokerHostApplication: Codable, Sendable {
    public let path: String
    public let executableSHA256: String
    public let bundleIdentifier: String
    public static func register(path: String, owner: CompanionBrokerOwner) throws -> Self {
        let value = try validate(path: path)
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard owner.isAlive, proc_pidpath(owner.pid, &buffer, UInt32(buffer.count)) > 0 else { throw CompanionBoundaryError("host_identity_unavailable", "The running Mac host identity is unavailable.") }
        let executable = URL(fileURLWithPath: value.path, isDirectory: true).appendingPathComponent("Contents/MacOS/DroidAlly")
        guard let actual = canonicalPath(String(cString: buffer)),
              let expected = canonicalPath(executable.path), actual == expected else {
            throw CompanionBoundaryError("host_identity_mismatch", "Only the running DroidAlly main application can register its installed path.")
        }
        return value
    }
    public static func validate(path: String) throws -> Self {
        guard path.hasSuffix(".app"), let physical = canonicalPath(path),
              physical == path || isSystemDirectoryAlias(path, for: physical) else {
            throw CompanionBoundaryError("invalid_host_path", "DroidAlly must be installed at a canonical application path.")
        }
        let url = URL(fileURLWithPath: physical, isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let bin = contents.appendingPathComponent("MacOS", isDirectory: true)
        let plistURL = contents.appendingPathComponent("Info.plist")
        guard let installation = protectedEntry(url, type: S_IFDIR),
              protectedEntry(contents, type: S_IFDIR, rootOwned: installation.st_uid == 0) != nil,
              protectedEntry(bin, type: S_IFDIR, rootOwned: installation.st_uid == 0) != nil,
              protectedEntry(plistURL, type: S_IFREG, rootOwned: installation.st_uid == 0) != nil else {
            throw CompanionBoundaryError("unsafe_host_path", "The installed DroidAlly application has unsafe ownership or permissions. Reinstall DroidAlly and open that copy.")
        }
        let file = try? FileHandle(forReadingFrom: plistURL)
        defer { try? file?.close() }
        guard let data = try? file?.read(upToCount: 65_537), data.count <= 65_536,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.sloopworks.droidally", plist["CFBundleExecutable"] as? String == "DroidAlly", plist["CFBundlePackageType"] as? String == "APPL" else { throw CompanionBoundaryError("invalid_host_bundle", "Only the installed DroidAlly main application can be started.") }
        let executable = bin.appendingPathComponent("DroidAlly")
        guard let info = protectedEntry(executable, type: S_IFREG, rootOwned: installation.st_uid == 0),
              info.st_size > 0, info.st_size <= 134_217_728,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CompanionBoundaryError("invalid_host_executable", "The installed DroidAlly executable is unavailable. Reinstall DroidAlly.")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), nil) == errSecSuccess else { throw CompanionBoundaryError("invalid_host_signature", "The installed DroidAlly signature could not be verified. Reinstall DroidAlly.") }
        let hash = SHA256.hash(data: try Data(contentsOf: executable, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        return .init(path: path, executableSHA256: hash, bundleIdentifier: "com.sloopworks.droidally")
    }
    static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 2048, !path.utf8.contains(0),
              let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
    private static func isSystemDirectoryAlias(_ path: String, for physical: String) -> Bool {
        // macOS may present temporary and per-user data paths without /private.
        // Preserve those spellings only when every remaining component agrees.
        (path.hasPrefix("/tmp/") || path.hasPrefix("/var/")) && physical == "/private" + path
    }
    static func permitsEntry(mode: mode_t, owner: uid_t, type: mode_t, user: uid_t, rootOwned: Bool = false) -> Bool {
        mode & S_IFMT == type && mode & 0o022 == 0 && (owner == 0 || (!rootOwned && owner == user))
    }
    private static func protectedEntry(_ url: URL, type: mode_t, rootOwned: Bool = false) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              permitsEntry(mode: info.st_mode, owner: info.st_uid, type: type, user: geteuid(), rootOwned: rootOwned) else { return nil }
        return info
    }
    public func revalidate() throws {
        let current = try Self.validate(path: path)
        guard current.executableSHA256 == executableSHA256, current.bundleIdentifier == bundleIdentifier else { throw CompanionBoundaryError("host_updated", "Open the updated DroidAlly application once before launching from the phone.") }
    }
    public func openArguments(scope: CompanionQAScope? = .current) -> [String] {
        var arguments = ["-n", path]
        if let scope { arguments += ["--args", "--companion-qa-root", scope.root.path, "--serial", scope.serial] }
        return arguments
    }
}
