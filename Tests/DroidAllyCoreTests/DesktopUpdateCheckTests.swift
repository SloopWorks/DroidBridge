import CryptoKit
import XCTest
@testable import DroidAllyCore

final class DesktopUpdateCheckTests: XCTestCase {
    private let supportedOS = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    func testNewerNumericVersionAndBuildOfferExactOfficialInstaller() throws {
        let release = try makeRelease(version: "0.10.0", build: "946")
        XCTAssertEqual(try evaluate(release, version: "0.9.2"), .available(release))
        XCTAssertEqual(
            release.downloadURL,
            "https://github.com/SloopWorks/DroidBridge/releases/download/v0.10.0/DroidAlly-0.10.0-arm64.dmg"
        )
        let sameVersionNewerBuild = try makeRelease(version: "0.2.1", build: "946")
        XCTAssertEqual(try evaluate(sameVersionNewerBuild), .available(sameVersionNewerBuild))
    }

    func testSameAndOlderReleaseAreCurrent() throws {
        XCTAssertEqual(try evaluate(makeRelease(version: "0.2.1", build: "945")), .current)
        XCTAssertEqual(try evaluate(makeRelease(version: "0.2.1", build: "944")), .current)
        XCTAssertEqual(try evaluate(makeRelease(version: "0.2.0", build: "956")), .current)
    }

    func testDoesNotOfferWrongPlatformOrNonMonotonicBuild() throws {
        let release = try makeRelease(version: "0.2.2", build: "946")
        XCTAssertEqual(try evaluate(release, architecture: "x86_64"), .ineligible(.architecture))
        let olderOS = OperatingSystemVersion(majorVersion: 15, minorVersion: 7, patchVersion: 8)
        XCTAssertEqual(try evaluate(release, os: olderOS), .ineligible(.operatingSystem(minimum: "26.0")))
        XCTAssertEqual(try evaluate(makeRelease(version: "0.2.2", build: "945")), .ineligible(.buildOrder))
    }

    func testDevelopmentInstallerIsNeverOffered() throws {
        let development = try makeRelease(version: "0.2.2", build: nil)
        XCTAssertEqual(try evaluate(development), .ineligible(.unapprovedInstaller))
    }

    func testRejectsUntrustedInstallerAndUnknownInstalledVersion() throws {
        let release = try makeRelease(version: "0.2.2", build: "946")
        XCTAssertThrowsError(try evaluate(release, version: "0.02.1"))
        XCTAssertThrowsError(try evaluate(release, build: "0"))
        let substituted = try makeRelease(version: "0.2.2", build: "946", url: "https://example.invalid/DroidAlly.dmg")
        XCTAssertThrowsError(try evaluate(substituted))
    }

    func testAutomaticChecksAreDueDailyFromLastAttempt() {
        let now = Date(timeIntervalSince1970: 1_797_049_600)
        XCTAssertTrue(DesktopUpdateCheck.shouldAutomaticallyCheck(lastAttempt: nil, now: now))
        XCTAssertFalse(DesktopUpdateCheck.shouldAutomaticallyCheck(lastAttempt: now, now: now))
        XCTAssertFalse(DesktopUpdateCheck.shouldAutomaticallyCheck(lastAttempt: now.addingTimeInterval(-86_399), now: now))
        XCTAssertTrue(DesktopUpdateCheck.shouldAutomaticallyCheck(lastAttempt: now.addingTimeInterval(-86_400), now: now))
        XCTAssertTrue(DesktopUpdateCheck.shouldAutomaticallyCheck(lastAttempt: now.addingTimeInterval(60), now: now))
    }

    func testBetaPointerBindsExactGitHubTagAndManifestBytes() throws {
        let release = try makeRelease(version: "0.2.2", build: "948")
        let manifest = try JSONEncoder().encode(release)
        let pointer = try DesktopBetaReleasePointer.decode(makePointer(manifest: manifest))
        XCTAssertEqual(pointer.version, "0.2.2")
        XCTAssertEqual(try evaluate(pointer.decodeManifest(manifest)), .available(release))

        let changed = manifest + Data("\n".utf8)
        XCTAssertThrowsError(try pointer.decodeManifest(changed))
        let wrongVersion = try DesktopBetaReleasePointer.decode(makePointer(manifest: manifest, version: "0.2.3"))
        XCTAssertThrowsError(try wrongVersion.decodeManifest(manifest))
    }

    func testBetaPointerRejectsOtherChannelsLocationsAndDuplicateKeys() throws {
        let manifest = try JSONEncoder().encode(makeRelease(version: "0.2.2", build: "948"))
        for changes in [
            ["channel": "stable"], ["schema_version": 2], ["manifest_sha256": "unverified"], ["unexpected": 1],
            ["manifest_url": "https://github.com/SloopWorks/DroidBridge/releases/latest/download/release-manifest.json"],
            ["manifest_url": "https://github.com/SloopWorks/DroidBridge/releases/download/v0.2.2/release-manifest.json?another=1"],
            ["manifest_url": "https://github.com/another-org/DroidBridge/releases/download/v0.2.2/release-manifest.json"],
        ] {
            XCTAssertThrowsError(try DesktopBetaReleasePointer.decode(makePointer(manifest: manifest, changes: changes)))
        }
        let encoded = try makePointer(manifest: manifest)
        let duplicate = Data("{\"ch\\u0061nnel\":\"beta\",".utf8) + encoded.dropFirst()
        XCTAssertThrowsError(try DesktopBetaReleasePointer.decode(duplicate))
        XCTAssertThrowsError(try DesktopBetaReleasePointer.decode(encoded + Data(repeating: 32, count: 1_024)))
    }

    private func evaluate(
        _ release: CompanionReleaseMetadata,
        version: String = "0.2.1",
        build: String = "945",
        architecture: String = "arm64",
        os: OperatingSystemVersion? = nil
    ) throws -> DesktopUpdateStatus {
        try DesktopUpdateCheck.evaluate(
            release, installedVersion: version, installedBuild: build,
            architecture: architecture, operatingSystem: os ?? supportedOS
        )
    }

    private func makeRelease(version: String, build: String?, url: String? = nil) throws -> CompanionReleaseMetadata {
        let releases = "https://github.com/SloopWorks/DroidBridge/releases"
        var json: [String: Any] = [
            "version": version,
            "architecture": "arm64",
            "minimum_macos": "26.0",
            "size_bytes": 55_000_000,
            "sha256": String(repeating: "a", count: 64),
            "signing": "ad_hoc_not_notarized",
            "download_url": url ?? "\(releases)/download/v\(version)/DroidAlly-\(version)-arm64.dmg",
            "release_url": "\(releases)/tag/v\(version)",
        ]
        if let build {
            json["signing"] = "developer_id_notarized"
            json["schema_version"] = 2
            json["team_id"] = CompanionReleaseMetadata.releaseTeamID
            json["source_commit"] = String(repeating: "a", count: 40)
            json["source_dirty"] = false
            json["build"] = build
        }
        return try JSONDecoder().decode(CompanionReleaseMetadata.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func makePointer(manifest: Data, version: String = "0.2.2", changes: [String: Any] = [:]) throws -> Data {
        let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        let fields: [String: Any] = [
            "schema_version": 1,
            "channel": "beta",
            "manifest_url": "https://github.com/SloopWorks/DroidBridge/releases/download/v\(version)/release-manifest.json",
            "manifest_sha256": digest,
        ]
        return try JSONSerialization.data(withJSONObject: fields.merging(changes) { _, supplied in supplied })
    }
}
