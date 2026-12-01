import AppKit
import Darwin
import DroidAllyCore

/// Passive startup observation for the privately scoped native wrapper probe.
enum CompanionPreviewObservation {
    private static let flag = "--companion-preview-observer"
    private static let title = "Startup Performance Probe"
    private static let packagePrefix = "com.sloopworks.droidally.readinesspreview"

    @MainActor
    static func registerAtEntryIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.contains(flag) else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            start(arguments: arguments, constructorUptime: uptime) { NSApp?.windows ?? [] }
        }
    }

    static func matchesProbe(arguments: [String], scope: CompanionQAScope?) -> Bool {
        guard scope?.serial == "emulator-5580",
              arguments.filter({ $0 == "--wrapper" }).count == 1,
              value(for: "--backend", in: arguments) == "native",
              value(for: "--name", in: arguments) == title,
              let package = value(for: "--launch", in: arguments), package.hasPrefix(packagePrefix) else { return false }
        let suffix = package.dropFirst(packagePrefix.count).utf8
        return (1...48).contains(suffix.count) && suffix.allSatisfy { (48...57).contains($0) || (97...122).contains($0) }
    }

    @MainActor
    @discardableResult
    static func start(arguments: [String], constructorUptime: TimeInterval, windows: @escaping @MainActor () -> [NSWindow]) -> Timer? {
        guard let token = value(for: flag, in: arguments), token.utf8.count == 32,
              token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let scope = try? CompanionQAScope.parse(arguments: arguments),
              matchesProbe(arguments: arguments, scope: scope) else { return nil }
        let observation = WindowObservation(root: scope.root, token: token, title: title, constructorUptime: constructorUptime)
        let timer = Timer(timeInterval: 0.01, repeats: true) { timer in
            MainActor.assumeIsolated {
                if observation.sample(windows: windows()) { timer.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return timer
    }

    private static func value(for flag: String, in arguments: [String]) -> String? {
        let matches = arguments.indices.filter { arguments[$0] == flag }
        guard matches.count == 1, let index = matches.first, arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

@MainActor
private final class WindowObservation {
    private let observer = ProcessInfo.processInfo
    private let constructorUptime: TimeInterval
    private let title: String
    private let screenLabel: String
    private let writer: ObservationWriter
    private weak var window: NSWindow?
    private var firstWindow: (number: Int, uptime: TimeInterval)?

    init(root: URL, token: String, title: String, constructorUptime: TimeInterval) {
        self.title = title
        screenLabel = "\(title) Android screen"
        self.constructorUptime = constructorUptime
        writer = ObservationWriter(root: root, token: token)
    }

    func sample(windows: [NSWindow]) -> Bool {
        guard observer.systemUptime < constructorUptime + 30 else { return true }
        let observed: NSWindow
        let recordedVisibility = firstWindow == nil
        if let firstWindow {
            guard let window, windows.contains(where: { $0 === window }), window.isVisible, window.title == title,
                  window.windowNumber == firstWindow.number else { return false }
            observed = window
        } else {
            guard let match = windows.first(where: { $0.isVisible && $0.title == title && $0.windowNumber > 0 }) else {
                return false
            }
            firstWindow = (match.windowNumber, observer.systemUptime)
            window = match
            observed = match
        }
        guard let firstWindow else { return false }
        let videoUptime = isInputReady(in: observed.contentView) ? observer.systemUptime : nil
        if recordedVisibility || videoUptime != nil {
            writer.enqueue(constructor: constructorUptime, visible: firstWindow.uptime, video: videoUptime, window: firstWindow.number)
        }
        return videoUptime != nil
    }

    private func isInputReady(in view: NSView?) -> Bool {
        guard let view else { return false }
        if let video = view as? AndroidVideoView, video.accessibilityLabel() == screenLabel, video.acceptsFirstResponder {
            return true
        }
        return view.subviews.contains { isInputReady(in: $0) }
    }
}

/// The serial queue owns both publications and their file identity. Sampling
/// takes its timestamps before this queue does any encoding or file I/O.
private final class ObservationWriter: @unchecked Sendable {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private let root: URL
    private let token: String
    private let queue = DispatchQueue(label: "com.sloopworks.droidally.preview-observation", qos: .utility)
    private var published: FileIdentity?
    private var failed = false

    init(root: URL, token: String) {
        self.root = root
        self.token = token
    }

    func enqueue(constructor: TimeInterval, visible: TimeInterval, video: TimeInterval?, window: Int) {
        queue.async { [self] in
            guard !failed else { return }
            let result: [String: Any] = [
                "schema": 1, "observer": "native_appkit_v1", "token": token, "pid": Int(getpid()),
                "window_number": window, "constructor_uptime": constructor, "first_visible_window_uptime": visible,
                "first_presented_video_uptime": video.map { $0 as Any } ?? NSNull()
            ]
            guard let bytes = try? JSONSerialization.data(withJSONObject: result), publish(bytes) else {
                failed = true
                FileHandle.standardError.write(Data("Could not publish the private startup observation.\n".utf8))
                return
            }
        }
    }

    private func publish(_ bytes: Data) -> Bool {
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o777 == 0o700 else { return false }
        let name = "preview-observation-\(token).json"
        let temporary = ".preview-observation-\(UUID().uuidString).tmp"
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return false }
        defer { close(file); unlinkat(directory, temporary, 0) }
        guard fchmod(file, 0o600) == 0, fstat(file, &info) == 0, writeAll(bytes, to: file) else { return false }
        let identity = FileIdentity(info)
        if let published {
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600, info.st_uid == geteuid(),
                  info.st_nlink == 1, FileIdentity(info) == published,
                  renameat(directory, temporary, directory, name) == 0 else { return false }
        } else {
            guard renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else { return false }
        }
        published = identity
        return true
    }

    private func writeAll(_ bytes: Data, to file: Int32) -> Bool {
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = write(file, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
