import XCTest
@testable import DroidAllyCore

final class CompanionAudioPublicationTests: XCTestCase {
    func testCapacityFallbackSuppressesAnOwnersOldMacOutput() {
        let preferences = DeviceAudioPreferences.Snapshot(routes: [:], occupiedDeviceCount: DroidAllyPreferences.maximumAudioDevices)
        let previousOwner: [String: CompanionJSON] = ["route": .string("mac"), "phase": .string("ready")]
        let published = CompanionBrokerEngine.publishedAudioSettings(serial: "fixture", preferences: preferences, reportedStatus: previousOwner)

        XCTAssertEqual(published.route, "phone")
        XCTAssertEqual(published.status["phase"], .string("unavailable"))
        XCTAssertEqual(published.status["message"], .string("Waiting for the Mac to report output on the current audio route."))
    }

    func testOwnerStatusMustMatchThePublishedRoute() {
        let preferences = DeviceAudioPreferences.Snapshot(routes: ["fixture": .macAndPhone], occupiedDeviceCount: 1)
        let currentOwner: [String: CompanionJSON] = ["route": .string("mac_and_phone"), "phase": .string("shared")]
        let published = CompanionBrokerEngine.publishedAudioSettings(serial: "fixture", preferences: preferences, reportedStatus: currentOwner)

        XCTAssertEqual(published.route, "mac_and_phone")
        XCTAssertEqual(published.status, currentOwner)
    }

    func testUnreadableSettingsAndValidEmptySettingsPublishDifferentStates() {
        let available = CompanionBrokerEngine.publishedAudioSettings(serial: "fixture", preferences: .init(routes: [:], occupiedDeviceCount: 0), reportedStatus: nil)
        XCTAssertEqual(available.route, "mac")

        let unreadable = CompanionBrokerEngine.publishedAudioSettings(serial: "fixture", preferences: nil, reportedStatus: ["route": .string("mac"), "phase": .string("ready")])
        XCTAssertNil(unreadable.route)
        XCTAssertEqual(unreadable.status["phase"], .string("unavailable"))
        XCTAssertTrue(unreadable.status["message"]?.string?.contains("audio settings") == true)
    }
}
