import Foundation
public struct AndroidDevice: Identifiable, Codable, Hashable, Sendable {
    public var id: String { serial }
    public let serial: String
    public let model: String
    public let state: String
    public let usb: Bool?
    public init(serial: String, model: String, state: String = "device", usb: Bool? = nil) { self.serial = serial; self.model = model; self.state = state; self.usb = usb }
}
public struct AndroidApplication: Identifiable, Codable, Hashable, Sendable {
    public var id: String { packageName }
    public let packageName: String
    public let name: String
    public init(packageName: String, name: String) { self.packageName = packageName; self.name = name }
}
public enum BackendKind: String, CaseIterable, Codable, Sendable { case scrcpy, native }
public struct SessionConfiguration: Codable {
    public var width: Int
    public var height: Int
    public var density: Int
    public var backend: BackendKind
    /// Encoder ceiling for this session. Profile changes apply to new sessions.
    public var maximumFramesPerSecond: Int
    /// Capture physical display 0 without launching or moving an Android task.
    public var mirrorDeviceScreen: Bool
    /// Applies only to this virtual display. App-drawn controls are separate;
    /// the session always hides Android's software keyboard on this display.
    /// The phone's system UI and global keyboard settings are never changed.
    public var showSystemDecorations: Bool
    public init(width: Int = 720, height: Int = 1080, density: Int = 240, backend: BackendKind = .native, showSystemDecorations: Bool = true, maximumFramesPerSecond: Int = 30, mirrorDeviceScreen: Bool = false) {
        self.width = width; self.height = height; self.density = density; self.backend = backend
        self.mirrorDeviceScreen = mirrorDeviceScreen
        self.showSystemDecorations = showSystemDecorations
        self.maximumFramesPerSecond = maximumFramesPerSecond
    }
    private enum CodingKeys: String, CodingKey { case width, height, density, backend, showSystemDecorations, maximumFramesPerSecond, mirrorDeviceScreen }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mirrorDeviceScreen = try values.decodeIfPresent(Bool.self, forKey: .mirrorDeviceScreen) ?? false
        width = try values.decode(Int.self, forKey: .width)
        height = try values.decode(Int.self, forKey: .height)
        density = try values.decode(Int.self, forKey: .density)
        backend = try values.decode(BackendKind.self, forKey: .backend)
        // Existing persisted sessions retain the previous decorated behavior.
        showSystemDecorations = try values.decodeIfPresent(Bool.self, forKey: .showSystemDecorations) ?? true
        maximumFramesPerSecond = try values.decodeIfPresent(Int.self, forKey: .maximumFramesPerSecond) ?? 30
        guard (15...60).contains(maximumFramesPerSecond) else {
            throw DecodingError.dataCorruptedError(forKey: .maximumFramesPerSecond, in: values, debugDescription: "Frame rate must be between 15 and 60 fps")
        }
    }
}
public enum SessionState: String, Codable { case starting, running, stopping, stopped, failed }
public struct SessionDescriptor: Identifiable, Codable {
    public let id: UUID
    public let device: AndroidDevice
    public let application: AndroidApplication
    public var configuration: SessionConfiguration
    public init(id: UUID = UUID(), device: AndroidDevice, application: AndroidApplication, configuration: SessionConfiguration) { self.id = id; self.device = device; self.application = application; self.configuration = configuration }
}
public enum BridgeError: LocalizedError {
    case message(String)
    case adbServerProtocolMismatch

    public var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .adbServerProtocolMismatch:
            return "An Android tool is running an incompatible Android Debug Bridge (ADB) server. End its active device sessions and stop its ADB server in that tool, then choose Refresh Devices."
        }
    }
}
