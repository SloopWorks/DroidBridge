import Foundation

public struct AndroidCapabilities: Codable {
    public let apiLevel: Int
    public let androidVersion: String
    public let scrcpyVersion: String
    public let virtualDisplays: Bool
    public let adaptiveResize: Bool
    public let limitations: [String]
}

public struct AndroidDiscovery {
    public static let minimumStreamingAPI = 33
    private let toolchain: Toolchain
    public init(toolchain: Toolchain = Toolchain()) { self.toolchain = toolchain }

    public func devices() async throws -> [AndroidDevice] {
        do {
            let result = try await ProcessRunner.run(toolchain.adb, arguments: ["devices", "-l"])
            return Self.parseDevices(result.output)
        } catch let error as BridgeError where error.localizedDescription.contains("adb: failed to check server version: DroidAlly ADB server protocol mismatch:") {
            throw BridgeError.adbServerProtocolMismatch
        }
    }

    public func applications(device: AndroidDevice) async throws -> [AndroidApplication] {
        try Self.validateSerial(device.serial)
        let result = try await ProcessRunner.run(toolchain.scrcpy, arguments: ["--serial", device.serial, "--list-apps"], environment: toolchain.environment, timeout: 45)
        let apps = Self.parseApplications(result.output)
        guard !apps.isEmpty else { throw BridgeError.message("No launchable applications were returned. Check Android authorization and scrcpy 5.0.1 compatibility.") }
        return apps
    }

    public func apiLevel(device: AndroidDevice) async throws -> Int? {
        try Self.validateSerial(device.serial)
        let result = try await ProcessRunner.run(toolchain.adb, arguments: ["-s", device.serial, "shell", "getprop", "ro.build.version.sdk"], environment: toolchain.environment, timeout: 2)
        guard let level = Int(result.output.trimmingCharacters(in: .whitespacesAndNewlines)), level > 0 else { return nil }
        return level
    }

    public static func streamingUpgradeGuidance(apiLevel: Int) -> String {
        "DroidAlly app windows require Android 13 or later. This device reports Android API \(apiLevel). Update Android or connect a supported device."
    }

    public func capabilities(device: AndroidDevice) async throws -> AndroidCapabilities {
        try Self.validateSerial(device.serial)
        let level = try await apiLevel(device: device) ?? 0
        let release = try await ProcessRunner.run(toolchain.adb, arguments: ["-s", device.serial, "shell", "getprop", "ro.build.version.release"])
        let version = try await ProcessRunner.run(toolchain.scrcpy, arguments: ["--version"], environment: toolchain.environment)
        let help = try await ProcessRunner.run(toolchain.scrcpy, arguments: ["--help"], environment: toolchain.environment)
        return AndroidCapabilities(apiLevel: level, androidVersion: release.output.trimmingCharacters(in: .whitespacesAndNewlines), scrcpyVersion: version.output.components(separatedBy: .newlines).first ?? "unknown", virtualDisplays: level >= Self.minimumStreamingAPI && help.output.contains("--new-display"), adaptiveResize: help.output.contains("--flex-display"), limitations: ["DroidAlly requires Android 13 (API 33) or later for display-scoped hidden software keyboard policy.", "Capability support must be confirmed by a launch; apps may prohibit secondary displays or secure video.", "SDK keyboard text injection supports Android's character map; complex text and IME behavior depend on the app.", "Android task affinity or singleTask activities may move an existing task between displays."])
    }

    public static func validatePackage(_ value: String) throws {
        guard value.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$"#, options: .regularExpression) != nil, value.utf8.count <= 255 else { throw BridgeError.message("Invalid Android package name: \(value)") }
    }

    public static func validateSerial(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 256, value.range(of: #"^[A-Za-z0-9_.:\[\]%-]+$"#, options: .regularExpression) != nil else { throw BridgeError.message("Invalid ADB device serial") }
    }

    /// The pinned scrcpy server accepts the Android front-door activity and the
    /// Android TV fallback. Check the common launcher category first.
    public static let launchActivityCategories = [
        "android.intent.category.LAUNCHER", "android.intent.category.INFO", "android.intent.category.LEANBACK_LAUNCHER"
    ]

    public static func hasActivityComponent(_ output: String, package: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            let component = line.trimmingCharacters(in: .whitespaces)
            let fields = component.split(separator: "/", omittingEmptySubsequences: false)
            return fields.count == 2 && fields[0] == package
                && !fields[1].isEmpty && !fields[1].contains(where: \.isWhitespace)
        }
    }

    public static func parseDevices(_ output: String) -> [AndroidDevice] {
        output.components(separatedBy: .newlines).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, ["device", "unauthorized", "offline", "recovery", "sideload", "bootloader"].contains(fields[1]), (try? validateSerial(fields[0])) != nil else { return nil }
            let model = fields.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") } ?? fields[0]
            let usb = fields.dropFirst(2).contains { $0.hasPrefix("usb:") && $0.count > 4 }
            return AndroidDevice(serial: fields[0], model: model, state: fields[1], usb: usb ? true : nil)
        }
    }

    public static func parseApplications(_ output: String) -> [AndroidApplication] {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var result: [AndroidApplication] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("* ") || trimmed.hasPrefix("- ") else { continue }
            let body = String(trimmed.dropFirst(2))
            // scrcpy 5.0.1 puts the package in column 35 of the following
            // line when the label reaches 30 UTF-16 units.
            if body.utf16.count >= 30, index + 1 < lines.count {
                let continuation = lines[index + 1]
                let package = continuation.trimmingCharacters(in: .whitespaces)
                if continuation.prefix(while: { $0 == " " }).count == 34,
                   (try? validatePackage(package)) != nil {
                    result.append(AndroidApplication(packageName: package, name: body))
                    continue
                }
            }
            if let last = body.split(whereSeparator: \.isWhitespace).last, (try? validatePackage(String(last))) != nil {
                let package = String(last)
                let label = String(body.dropLast(package.count)).trimmingCharacters(in: .whitespaces)
                result.append(AndroidApplication(packageName: package, name: label.isEmpty ? package : label))
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.packageName).inserted }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
