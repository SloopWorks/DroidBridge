import Foundation

public enum DesktopUpdateIneligibility: Equatable, Sendable {
    case architecture
    case operatingSystem(minimum: String)
    case unapprovedInstaller
    case buildOrder
}

public enum DesktopUpdateStatus: Equatable, Sendable {
    case current
    case ineligible(DesktopUpdateIneligibility)
    case available(CompanionReleaseMetadata)
}

public enum DesktopUpdateCheck {
    public static func shouldAutomaticallyCheck(lastAttempt: Date?, now: Date) -> Bool {
        guard let lastAttempt else { return true }
        let elapsed = now.timeIntervalSince(lastAttempt)
        return elapsed < 0 || elapsed >= 86_400
    }

    public static func evaluate(
        _ release: CompanionReleaseMetadata,
        installedVersion: String,
        installedBuild: String,
        architecture: String,
        operatingSystem: OperatingSystemVersion
    ) throws -> DesktopUpdateStatus {
        try release.validate()
        guard release.architecture == architecture else { return .ineligible(.architecture) }

        let minimum = try components(release.minimumMacOS, count: 2)
        let runningOS = [operatingSystem.majorVersion, operatingSystem.minorVersion].map { UInt64(max(0, $0)) }
        guard !runningOS.lexicographicallyPrecedes(minimum) else {
            return .ineligible(.operatingSystem(minimum: release.minimumMacOS))
        }

        guard release.signing == "developer_id_notarized", let offeredBuild = release.build else {
            return .ineligible(.unapprovedInstaller)
        }
        let currentVersion = try components(installedVersion, count: 3)
        let publishedVersion = try components(release.version, count: 3)
        let currentBuild = try buildNumber(installedBuild)
        let publishedBuild = try buildNumber(offeredBuild)

        guard !publishedVersion.lexicographicallyPrecedes(currentVersion) else { return .current }
        if publishedVersion == currentVersion && publishedBuild <= currentBuild { return .current }
        guard publishedBuild > currentBuild else { return .ineligible(.buildOrder) }
        return .available(release)
    }

    private static func components(_ value: String, count: Int) throws -> [UInt64] {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap(decimal)
        guard parts.count == count, numbers.count == count else { throw invalidVersion }
        return numbers
    }

    private static func buildNumber(_ value: String) throws -> UInt64 {
        guard let number = decimal(value[...]), number > 0 else { throw invalidVersion }
        return number
    }

    private static func decimal(_ value: Substring) -> UInt64? {
        guard !value.isEmpty,
              value.count == 1 || value.first != "0",
              value.utf8.allSatisfy({ (48...57).contains($0) })
        else { return nil }
        return UInt64(value)
    }

    private static var invalidVersion: CompanionBoundaryError {
        CompanionBoundaryError("invalid_update_version", "DroidAlly could not compare the installed and published version details.")
    }
}
