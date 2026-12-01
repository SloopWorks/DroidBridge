import Foundation
import Darwin

/// Shared across the launcher, independent wrappers and availability agent.
/// Atomic replacement allows readers to observe a complete version without
/// holding a lock; writers merge under a short, per-user file lock.
public struct DroidAllyPreferences: Codable, Equatable, Sendable {
    public var bulkWrapperOnboardingEnabled: Bool
    public var showAndroidSystemDecorations: Bool
    public var screenOffDeviceSerials: Set<String>
    public static let maximumAudioDevices = 32
    public var deviceAudioRoutes: [String:DeviceAudioRoute]
    public init(bulkWrapperOnboardingEnabled: Bool = true, showAndroidSystemDecorations: Bool = true, screenOffDeviceSerials: Set<String> = [], deviceAudioRoutes: [String:DeviceAudioRoute] = [:]) {
        self.bulkWrapperOnboardingEnabled = bulkWrapperOnboardingEnabled
        self.showAndroidSystemDecorations = showAndroidSystemDecorations
        self.screenOffDeviceSerials = screenOffDeviceSerials
        self.deviceAudioRoutes = deviceAudioRoutes
    }
    public static var defaultURL: URL {
        CompanionQAScope.current?.preferencesURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DroidAlly/preferences.json")
    }
    private enum CodingKeys: String, CodingKey { case bulkWrapperOnboardingEnabled, showAndroidSystemDecorations, screenOffDeviceSerials, deviceAudioRoutes }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bulkWrapperOnboardingEnabled = try values.decodeIfPresent(Bool.self, forKey: .bulkWrapperOnboardingEnabled) ?? true
        showAndroidSystemDecorations = try values.decodeIfPresent(Bool.self, forKey: .showAndroidSystemDecorations) ?? true
        screenOffDeviceSerials = try values.decodeIfPresent(Set<String>.self,forKey:.screenOffDeviceSerials) ?? []
        deviceAudioRoutes = try values.decodeIfPresent([String:DeviceAudioRoute].self,forKey:.deviceAudioRoutes) ?? [:]
        try validate()
    }
    public func audioRoute(for serial:String) -> DeviceAudioRoute { deviceAudioRoutes[serial] ?? (deviceAudioRoutes.count >= Self.maximumAudioDevices ? .phone : .mac) }
    private func validate() throws {
        guard deviceAudioRoutes.count<=Self.maximumAudioDevices else {throw BridgeError.message("Audio preferences support at most 32 devices")}
        for serial in deviceAudioRoutes.keys {try AndroidDiscovery.validateSerial(serial)}
        guard screenOffDeviceSerials.count<=32 else {throw BridgeError.message("Phone screen preferences support at most 32 devices")}
        for serial in screenOffDeviceSerials {try AndroidDiscovery.validateSerial(serial)}
    }
    public static func load(url: URL = defaultURL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
        let data = try file.read(upToCount:16_385) ?? Data()
        guard data.count <= 16_384 else { throw BridgeError.message("DroidAlly preferences exceed the supported size") }
        return try JSONDecoder().decode(Self.self, from: data)
    }
    public static func loadOffMain(url: URL = defaultURL) async throws -> Self {
        try await Task.detached(priority: .utility) { try Self.load(url: url) }.value
    }

    /// The lock and atomic write run away from the caller's actor. Callers
    /// still own admission order and publish the persisted result after await.
    public static func updateOffMain(url: URL = defaultURL, _ change: @escaping @Sendable (inout Self) -> Void) async throws -> Self {
        try await Task.detached(priority: .userInitiated) { try Self.update(url: url, change) }.value
    }
    @discardableResult public static func update(url: URL = defaultURL, _ change: (inout Self) -> Void) throws -> Self {
        try update(url: url, beforeCommit: {}, change)
    }

    static func update(url: URL, beforeCommit: () throws -> Void, _ change: (inout Self) throws -> Void) throws -> Self {
        try withStorageLock(url: url, operation: LOCK_EX) {
            var preferences = try load(url: url)
            try change(&preferences)
            try preferences.validate()
            let data = try JSONEncoder().encode(preferences)
            guard data.count <= 16_384 else {
                throw BridgeError.message("DroidAlly preferences exceed the supported size")
            }
            try publish(data, to: url, beforeCommit: beforeCommit)
            return preferences
        }
    }

    static func withStorageLock<Value>(url: URL, operation: Int32, _ body: () throws -> Value) throws -> Value {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = url.appendingPathExtension("lock").path
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeError.message("Cannot open DroidAlly preference lock") }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.1
        while flock(descriptor, operation | LOCK_NB) != 0 {
            let lockError = errno
            try Task.checkCancellation()
            guard (lockError == EWOULDBLOCK || lockError == EINTR), ProcessInfo.processInfo.systemUptime < deadline else {
                throw BridgeError.message("DroidAlly preferences are busy. Try again.")
            }
            usleep(1_000)
        }
        try Task.checkCancellation()
        return try body()
    }

    private static func publish(_ data: Data, to url: URL, beforeCommit: () throws -> Void) throws {
        let staged = url.deletingLastPathComponent().appendingPathComponent(".droidally-preferences-\(UUID().uuidString).tmp")
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeError.message("Cannot stage DroidAlly preferences") }
        defer { close(descriptor); unlink(staged.path) }
        guard fchmod(descriptor, 0o600) == 0 else { throw BridgeError.message("Cannot set DroidAlly preference permissions") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try file.write(contentsOf: data)
        guard fsync(descriptor) == 0 else { throw BridgeError.message("Cannot synchronize DroidAlly preferences") }
        try Task.checkCancellation()
        // Serialization, permissions, and file writes are finished. An admission
        // failure leaves the existing file in place, and nothing can throw after
        // a successful atomic replacement.
        try beforeCommit()
        guard rename(staged.path, url.path) == 0 else { throw BridgeError.message("Cannot publish DroidAlly preferences") }
    }
}
