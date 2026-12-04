import CryptoKit
import Darwin
import Foundation

public enum ImageClipboardLimits {
    public static let maximumBytes = 12 * 1024 * 1024
    public static let maximumDimension = 2560
}

public enum ImageClipboardError: LocalizedError {
    case companionUnavailable
    case androidFocusChanged
    case busy
    case rejected
    case transport

    public var errorDescription: String? {
        switch self {
        case .companionUnavailable: return "Install or update DroidAlly for Android in Devices to paste images."
        case .androidFocusChanged: return "Focus the Android message field or editor, then paste again."
        case .busy: return "Another image paste is in progress on this device. Try again in a moment."
        case .rejected: return "Android couldn’t prepare this image. Try copying it again or use a smaller image."
        case .transport: return "Couldn’t deliver the image to Android. Check the device connection and try again."
        }
    }
}

/// A focused Android window on a specific display and Android user. Window
/// names are excluded from paste errors and receipts.
public struct AndroidClipboardFocus: Equatable, Sendable {
    private let window: String
    public let package: String
    public let user: Int32

    init?(display: Int32, dump: String) {
        var currentDisplay: Int32?
        for raw in dump.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Display: mDisplayId=") {
                currentDisplay = Int32(line.dropFirst("Display: mDisplayId=".count).prefix(while: \.isNumber))
                continue
            }
            let prefix = "mCurrentFocus=Window{"
            guard currentDisplay == display, line.hasPrefix(prefix), line.hasSuffix("}") else { continue }
            let fields = line.dropFirst(prefix.count).dropLast().split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[1].hasPrefix("u"),
                  let user = Int32(fields[1].dropFirst()), user >= 0,
                  let slash = fields[2].firstIndex(of: "/") else { return nil }
            let package = String(fields[2][..<slash])
            guard (try? AndroidDiscovery.validatePackage(package)) != nil else { return nil }
            self.window = line
            self.user = user
            self.package = package
            return
        }
        return nil
    }
}

/// Carries one explicitly requested paste over the session's authorized ADB
/// transport. Android supplies the readable URI and owns its expiration.
public struct AndroidImageClipboard: Sendable {
    private let toolchain: Toolchain
    private let serial: String
    private let user: Int32
    private let authority: String
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    private init(toolchain: Toolchain, serial: String, user: Int32, authority: String) {
        self.toolchain = toolchain
        self.serial = serial
        self.user = user
        self.authority = authority
    }

    public static func focus(toolchain: Toolchain, serial: String, display: Int32) async throws -> AndroidClipboardFocus {
        try AndroidDiscovery.validateSerial(serial)
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(toolchain.adb, arguments: [
                "-s", serial, "shell", "dumpsys", "window", "displays"
            ], environment: toolchain.environment, timeout: 3, cancelOnTaskCancellation: true)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ImageClipboardError.transport }
        try Task.checkCancellation()
        guard let focus = AndroidClipboardFocus(display: display, dump: result.output) else {
            throw ImageClipboardError.androidFocusChanged
        }
        return focus
    }

    public static func connect(toolchain: Toolchain, serial: String, user: Int32) async throws -> Self {
        try AndroidDiscovery.validateSerial(serial)
        guard user >= 0 else { throw ImageClipboardError.androidFocusChanged }
        let release = "com.sloopworks.droidally"
        let packages = CompanionQAScope.current == nil ? [release] : [release, "com.sloopworks.droidally.dev"]
        for package in packages {
            try Task.checkCancellation()
            let providers = try? await ProcessRunner.run(toolchain.adb, arguments: [
                "-s", serial, "shell", "dumpsys", "package", package
            ], environment: toolchain.environment, timeout: 3, cancelOnTaskCancellation: true)
            guard let providers, ownsClipboardProviders(package: package, dump: providers.output) else { continue }
            let clipboard = Self(toolchain: toolchain, serial: serial, user: user, authority: package + ".clipboard-command")
            if (try? await clipboard.call("status")) == "ready" {
                try Task.checkCancellation()
                return clipboard
            }
        }
        try Task.checkCancellation()
        throw ImageClipboardError.companionUnavailable
    }

    static func ownsClipboardProviders(package: String, dump: String) -> Bool {
        let lines = dump.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func owns(_ suffix: String, className: String) -> Bool {
            guard let header = lines.firstIndex(of: "[\(package).\(suffix)]:"), header + 1 < lines.count else { return false }
            let provider = lines[header + 1].split(whereSeparator: \.isWhitespace)
            return provider.count == 2 && provider[0].hasPrefix("Provider{")
                && provider[1] == "\(package)/com.sloopworks.droidally.\(className)}"
        }
        return owns("clipboard-command", className: "ClipboardImageCommandProvider")
            && owns("clipboard-image", className: "ClipboardImageProvider")
    }

    public func stage(_ png: Data) async throws {
        guard png.count <= ImageClipboardLimits.maximumBytes,
              png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw ImageClipboardError.rejected }
        try Task.checkCancellation()
        do {
            let result = try await ProcessRunner.run(toolchain.adb, arguments: [
                "-s", serial, "shell", "-T", "content", "write", "--user", String(user),
                "--uri", "content://\(authority)/stage/\(token)"
            ], environment: toolchain.environment, timeout: 12, standardInput: png, cancelOnTaskCancellation: true)
            // The content CLI can report a Binder error without a non-zero exit.
            guard result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ImageClipboardError.rejected
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw ImageClipboardError.rejected }
        try Task.checkCancellation()
    }

    public func publish(_ png: Data, validateTarget: @MainActor () throws -> Void) async throws {
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let argument = "\(token):\(png.count):\(digest)"
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            try Task.checkCancellation()
            try await validateTarget()
            switch try await call("publish", argument: argument) {
            case "published": return
            case "pending": try await Task.sleep(for: .milliseconds(80))
            default: throw ImageClipboardError.rejected
            }
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw ImageClipboardError.rejected
    }

    public func discardUnpublished() async {
        _ = try? await call("discard", argument: token, cancelOnTaskCancellation: false)
    }

    /// Android's input command waits for the display-targeted key dispatch.
    /// The editor remains responsible for accepting the clipboard item.
    public func dispatchPaste(on display: Int32) async throws {
        try Task.checkCancellation()
        guard display >= 0 else { throw ImageClipboardError.androidFocusChanged }
        do {
            _ = try await ProcessRunner.run(toolchain.adb, arguments: [
                "-s", serial, "shell", "input", "-d", String(display), "keyevent", "KEYCODE_PASTE"
            ], environment: toolchain.environment, timeout: 3, cancelOnTaskCancellation: true)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ImageClipboardError.transport }
    }

    private func call(_ method: String, argument: String? = nil, cancelOnTaskCancellation: Bool = true) async throws -> String {
        var arguments = [
            "-s", serial, "shell", "-T", "content", "call", "--user", String(user),
            "--uri", "content://\(authority)", "--method", method
        ]
        if let argument { arguments += ["--arg", argument] }
        let result: ProcessResult
        do {
            result = try await ProcessRunner.run(toolchain.adb, arguments: arguments, environment: toolchain.environment, timeout: 3, cancelOnTaskCancellation: cancelOnTaskCancellation)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ImageClipboardError.transport }
        let response = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Result: Bundle[{droidally_clipboard="
        if response.hasPrefix(prefix), response.hasSuffix("}]") {
            return String(response.dropFirst(prefix.count).dropLast(2))
        }
        throw ImageClipboardError.rejected
    }
}

/// Android's clipboard is per user, not per DroidAlly window. Serialize the
/// publication and key dispatch across the desktop and generated Mac apps.
public final class AndroidImageClipboardLease: @unchecked Sendable {
    private let descriptor: Int32
    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    public static func acquire(serial: String, user: Int32) async throws -> AndroidImageClipboardLease {
        try AndroidDiscovery.validateSerial(serial)
        let root = CompanionQAScope.current?.root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DroidAlly", isDirectory: true)
        let directory = root.appendingPathComponent("ImageClipboard.noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0, metadata.st_uid == geteuid(),
              metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_mode & 0o077 == 0 else {
            throw ImageClipboardError.transport
        }
        let key = SHA256.hash(data: Data("\(serial):\(user)".utf8)).map { String(format: "%02x", $0) }.joined()
        let lockPath = directory.appendingPathComponent(key + ".lock")
        let fd = open(lockPath.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ImageClipboardError.transport }
        let lease = AndroidImageClipboardLease(fd)
        guard fstat(fd, &metadata) == 0, metadata.st_uid == geteuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o077 == 0 else {
            throw ImageClipboardError.transport
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return lease }
            guard errno == EWOULDBLOCK || errno == EINTR else { throw ImageClipboardError.transport }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw ImageClipboardError.busy }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
