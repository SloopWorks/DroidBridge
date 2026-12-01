import Foundation

/// The phone's saved policy for a single authenticated pairing.
public struct CompanionNotificationPolicy: Equatable, Sendable {
    public static let capability = "notification_policy_v1"
    public static let packageLimit = 256

    public let deviceID: String
    public let trustID: String
    public let enabled: Bool
    public let packages: [String]
    public let revision: String
    public let phoneSharingEnabled: Bool
    public let androidAccessGranted: Bool

    public init(snapshot: [String: CompanionJSON], deviceID: String, trustID: String) throws {
        guard let device = snapshot["device_id"]?.string.flatMap(UUID.init(uuidString:)),
              let trust = snapshot["trust_id"]?.string.flatMap(UUID.init(uuidString:)),
              device == UUID(uuidString: deviceID), trust == UUID(uuidString: trustID) else {
            throw CompanionBoundaryError("trust_changed", "The phone pairing changed. Reconnect and reload its saved notification settings.")
        }
        guard let enabled = snapshot["enabled"]?.bool,
              let packages = snapshot["packages"]?.array,
              packages.allSatisfy({ $0.string != nil }),
              let revision = snapshot["revision"]?.string,
              revision.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let phoneSharingEnabled = snapshot["phone_sharing_enabled"]?.bool,
              let androidAccessGranted = snapshot["android_access_granted"]?.bool else {
            throw CompanionBoundaryError("invalid_notification_policy", "The phone sent incomplete notification settings. Reload them before applying changes.")
        }
        self.deviceID = device.uuidString.lowercased()
        self.trustID = trust.uuidString.lowercased()
        self.enabled = enabled
        let normalized = try Self.validatedPackages(packages.compactMap(\.string))
        guard revision == Self.revision(trustID: trust.uuidString.lowercased(), enabled: enabled, packages: normalized) else {
            throw CompanionBoundaryError("invalid_notification_policy", "The phone sent inconsistent notification settings. Reload them before applying changes.")
        }
        self.packages = normalized
        self.revision = revision
        self.phoneSharingEnabled = phoneSharingEnabled
        self.androidAccessGranted = androidAccessGranted
    }

    public static func validatedPackages(_ values: [String]) throws -> [String] {
        guard values.count <= packageLimit, values.allSatisfy({ (try? AndroidDiscovery.validatePackage($0)) != nil }) else {
            throw CompanionBoundaryError("invalid_notification_packages", "Enter up to \(packageLimit) valid Android package names, separated by commas.")
        }
        return Set(values).sorted()
    }

    static func revision(trustID: String, enabled: Bool, packages: [String]) -> String {
        CompanionClient.sha256(Data(([trustID, String(enabled)] + packages).joined(separator: "\n").utf8))
    }

    public func permitsBanner(from package: String) -> Bool {
        enabled && phoneSharingEnabled && androidAccessGranted && (packages.isEmpty || packages.contains(package))
    }
}
