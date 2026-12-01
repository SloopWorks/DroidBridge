import XCTest
@testable import DroidAllyCore

final class CompanionReleaseMetadataTests: XCTestCase {
    func metadata(_ changes: [String: Any] = [:]) throws -> CompanionReleaseMetadata {
        var value: [String: Any] = ["version": "0.2.0", "architecture": "arm64", "minimum_macos": "26.0", "size_bytes": 30_000_000, "sha256": String(repeating: "a", count: 64), "signing": "ad_hoc_not_notarized", "download_url": "https://github.com/SloopWorks/DroidBridge/releases/download/v0.2.0/DroidAlly-0.2.0-arm64.dmg", "release_url": "https://github.com/SloopWorks/DroidBridge/releases/tag/v0.2.0"]
        value.merge(changes) { _, new in new }
        return try JSONDecoder().decode(CompanionReleaseMetadata.self, from: JSONSerialization.data(withJSONObject: value))
    }
    func testReleaseMetadataBindsExactVersionPlatformAndOfficialArtifact() throws {
        let value = try metadata(); try value.validate()
        XCTAssertEqual(value.brokerPayload["size_bytes"]?.number, 30_000_000)
        XCTAssertEqual(value.brokerPayload["download_url"]?.string, value.downloadURL)
        XCTAssertEqual(CompanionReleaseMetadata.manifestURL.absoluteString, "https://github.com/SloopWorks/DroidBridge/releases/latest/download/release-manifest.json")
    }
    func testNewLatestVersionIsBoundToItsRepositoryAndRedirectTag() throws {
        let base = "https://github.com/SloopWorks/DroidBridge/releases"
        let version = "1.14.2"
        let value = try metadata(["version": version, "download_url": base + "/download/v1.14.2/DroidAlly-1.14.2-arm64.dmg",
                                  "release_url": base + "/tag/v1.14.2"])
        let tag = CompanionReleaseMetadata.manifestTagVersion(URL(string: base + "/download/v1.14.2/release-manifest.json")!)
        XCTAssertEqual(tag, version)
        let bytes = try JSONEncoder().encode(value)
        XCTAssertEqual(try CompanionReleaseMetadata.decode(bytes, expectedVersion: tag).version, version)
        XCTAssertThrowsError(try CompanionReleaseMetadata.decode(bytes, expectedVersion: "1.14.1"))
        for url in [base + "/download/v01.14.2/release-manifest.json", base + "/download/v1.14.2/release-manifest.json?next=1",
                    "https://github.com/another-org/DroidAlly/releases/download/v1.14.2/release-manifest.json"] {
            XCTAssertNil(CompanionReleaseMetadata.manifestTagVersion(URL(string: url)!))
        }
    }
    func testReleaseMetadataRefusesSubstitutedURLsUnknownSigningAndUnsafeBounds() throws {
        for changes: [String: Any] in [
            ["download_url": "https://github.com/attacker/DroidAlly/releases/download/v0.2.0/DroidAlly-0.2.0-arm64.dmg"],
            ["download_url": "http://github.com/SloopWorks/DroidBridge/releases/download/v0.2.0/DroidAlly-0.2.0-arm64.dmg"],
            ["release_url": "https://github.com/SloopWorks/DroidBridge/releases"],
            ["version": "0.3.0"], ["architecture": "x86_64"], ["minimum_macos": "13.0"],
            ["signing": "notarized"], ["size_bytes": 0], ["size_bytes": 268_435_457], ["sha256": String(repeating: "A", count: 64)]
        ] { XCTAssertThrowsError(try metadata(changes).validate(), "Accepted \(changes.keys)") }
    }
    func testWireMetadataRejectsDuplicateEscapedKeysNestedValuesAndByteAbuse() throws {
        let original = try JSONEncoder().encode(metadata())
        XCTAssertEqual(try CompanionReleaseMetadata.decode(original).version, "0.2.0")
        for bytes in [
            Data("{\"version\":\"0.2.0\",\"ver\\u0073ion\":\"0.2.0\"}".utf8),
            Data("{\"unknown\":{\"nested\":true}}".utf8),
            Data("{\"unknown\":[]}".utf8),
            Data(repeating: 32, count: 16_385),
            Data([0xc3, 0x28])
        ] { XCTAssertThrowsError(try CompanionReleaseMetadata.decode(bytes)) }
    }

    func testNotarizedMetadataRequiresReviewedTeamSourceAndBuild() throws {
        let fields: [String: Any] = ["signing": "developer_id_notarized", "schema_version": 2,
            "team_id": CompanionReleaseMetadata.releaseTeamID, "source_commit": String(repeating: "b", count: 40),
            "source_dirty": false, "build": "17"]
        let valid = try metadata(fields)
        try valid.validate()
        XCTAssertTrue(valid.brokerPayload["installation"]?.string?.contains("macOS verifies") == true)
        for change: [String: Any] in [["team_id": "AAAAAAAAAA"], ["schema_version": 1],
            ["source_dirty": true], ["source_commit": "main"], ["build": "0"], ["build": "1.5"],
            ["team_id": NSNull()], ["source_dirty": NSNull()], ["build": NSNull()]] {
            XCTAssertThrowsError(try metadata(fields.merging(change) { _, new in new }).validate())
        }
        XCTAssertThrowsError(try metadata(fields.merging(["signing": "ad_hoc_not_notarized"]) { _, new in new }).validate())
    }
}
