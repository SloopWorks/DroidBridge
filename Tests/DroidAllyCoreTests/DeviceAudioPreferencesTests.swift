import XCTest
import Darwin
@testable import DroidAllyCore

final class DeviceAudioPreferencesTests:XCTestCase {
    private enum AdmissionProbeError: Error {
        case refused
        case lockWasNotHeld
        case bytesWerePublished
    }

    private func temporary() throws ->URL {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("audio-preferences-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        return directory
    }
    func testConcurrentIndependentChoicesMergeAndKeepAcceptedPhone() async throws {
        let directory=try temporary();defer {try? FileManager.default.removeItem(at:directory)}
        let url=directory.appendingPathComponent("audio-preferences.json")
        try DeviceAudioPreferences.setRoute(.phone,for:"phone-kept",url:url)
        async let first: [String:DeviceAudioRoute] = Task.detached {try DeviceAudioPreferences.setRoute(.mac,for:"device-first",url:url)}.value
        async let second: [String:DeviceAudioRoute] = Task.detached {try DeviceAudioPreferences.setRoute(.macAndPhone,for:"device-second",url:url)}.value
        _ = try await (first,second)
        XCTAssertEqual(try DeviceAudioPreferences.loadRoutes(url:url),["phone-kept":.phone,"device-first":.mac,"device-second":.macAndPhone])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? Int,0o600)
    }
    func testMissingStoreStartsEmptyAndMalformedStoreNeverFallsBackToGlobal() throws {
        let directory=try temporary();defer {try? FileManager.default.removeItem(at:directory)}
        let audio=directory.appendingPathComponent("audio-preferences.json")
        let global=directory.appendingPathComponent("preferences.json")
        try DroidAllyPreferences.update(url:global) {$0.deviceAudioRoutes["device-a"] = .mac}
        XCTAssertEqual(try DeviceAudioPreferences.loadRoutes(url:audio),[:])
        let invalid=Data("{\"deviceAudioRoutes\":{\"device-a\":\"unsupported-future-route\"}}".utf8)
        try invalid.write(to:audio)
        XCTAssertThrowsError(try DeviceAudioPreferences.loadRoutes(url:audio))
        XCTAssertThrowsError(try DeviceAudioPreferences.setRoute(.phone,for:"device-a",url:audio))
        XCTAssertEqual(try Data(contentsOf:audio),invalid)
        XCTAssertEqual(try DroidAllyPreferences.load(url:global).deviceAudioRoutes,["device-a":.mac])
    }
    func testInvalidSerialNeverCreatesOrChangesAudioStore() throws {
        let directory=try temporary();defer {try? FileManager.default.removeItem(at:directory)}
        let audio=directory.appendingPathComponent("audio-preferences.json")
        XCTAssertThrowsError(try DeviceAudioPreferences.setRoute(.phone,for:"bad serial",url:audio))
        XCTAssertFalse(FileManager.default.fileExists(atPath:audio.path))
        try DeviceAudioPreferences.setRoute(.phone,for:"accepted",url:audio)
        let accepted=try Data(contentsOf:audio)
        XCTAssertThrowsError(try DeviceAudioPreferences.setRoute(.mac,for:"bad serial",url:audio))
        XCTAssertEqual(try Data(contentsOf:audio),accepted)
    }

    func testSnapshotCountsCanonicalDevicesAndSharesTheirRoutingKey() throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ManagedAppsPaths(privateRoot: directory.appendingPathComponent("Private.noindex"), activeRoot: directory.appendingPathComponent("Apps"))
        let catalog = ManagedAppCatalog(paths: paths)
        let usb = "fixture-usb", wifi = "127.0.0.1:45971"
        try catalog.bindCompanionExportAuthority(deviceID: UUID().uuidString, trustID: UUID().uuidString, aliases: [usb, wifi])
        let url = directory.appendingPathComponent("audio-preferences.json")
        try DroidAllyPreferences.update(url: url) {
            for index in 0..<30 { $0.deviceAudioRoutes["standalone-\(index)"] = .mac }
            $0.deviceAudioRoutes[usb] = .macAndPhone
            $0.deviceAudioRoutes[wifi] = .phone
        }

        let legacy = try DeviceAudioPreferences.loadSnapshot(url: url, paths: paths)
        XCTAssertEqual(legacy.routes.count, 32)
        XCTAssertEqual(legacy.occupiedDeviceCount, 31)
        XCTAssertEqual(legacy.route(for: usb), .phone)
        XCTAssertEqual(legacy.route(for: wifi), .phone)
        XCTAssertEqual(legacy.route(for: "unknown"), .mac)
        XCTAssertEqual(try legacy.audioKey(for: usb), try legacy.audioKey(for: wifi))
        XCTAssertEqual(try legacy.audioKey(for: usb), try CanonicalAliasAdmission.audioKey(for: usb, paths: paths))

        let full = try DeviceAudioPreferences.saveSnapshot(.macAndPhone, for: "standalone-30", url: url, paths: paths)
        XCTAssertEqual(full.routes.count, 33)
        XCTAssertEqual(full.occupiedDeviceCount, 32)
        XCTAssertEqual(full.route(for: "unknown"), .phone)
        XCTAssertEqual(full.route(for: "standalone-30"), .macAndPhone)
        XCTAssertEqual(full.route(for: usb), .phone)
        XCTAssertEqual(try DroidAllyPreferences.load(url: url).deviceAudioRoutes.count, 32)
        XCTAssertThrowsError(try DeviceAudioPreferences.saveSnapshot(.mac, for: "unknown", url: url, paths: paths))

        let updated = try DeviceAudioPreferences.saveSnapshot(.macAndPhone, for: wifi, url: url, paths: paths)
        XCTAssertEqual(updated.route(for: usb), .macAndPhone)
        XCTAssertEqual(updated.route(for: wifi), .macAndPhone)
        XCTAssertEqual(updated, try DeviceAudioPreferences.loadSnapshot(url: url, paths: paths))
        XCTAssertEqual(legacy.route(for: usb), .phone)
    }

    func testCommitAdmissionStillHoldsLockAndRefusalPreservesAcceptedBytes() throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ManagedAppsPaths(privateRoot: directory.appendingPathComponent("private"), activeRoot: directory.appendingPathComponent("active"))
        let url = directory.appendingPathComponent("audio-preferences.json")
        try DeviceAudioPreferences.saveSnapshot(.phone, for: "fixture", url: url, paths: paths)
        let before = try Data(contentsOf: url)
        let lockPath = url.appendingPathExtension("lock").path

        XCTAssertThrowsError(try DeviceAudioPreferences.saveSnapshot(.mac, for: "fixture", url: url, paths: paths, beforeCommit: {
            let probe = open(lockPath, O_RDWR | O_CLOEXEC)
            guard probe >= 0 else { throw AdmissionProbeError.lockWasNotHeld }
            defer { close(probe) }
            guard flock(probe, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else { throw AdmissionProbeError.lockWasNotHeld }
            guard try Data(contentsOf: url) == before else { throw AdmissionProbeError.bytesWerePublished }
            throw AdmissionProbeError.refused
        })) { XCTAssertEqual($0 as? AdmissionProbeError, .refused) }

        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasSuffix(".tmp") })
        XCTAssertEqual(try DeviceAudioPreferences.saveSnapshot(.mac, for: "fixture", url: url, paths: paths).route(for: "fixture"), .mac)
    }

    func testCurrentSnapshotKeepsACompetingWriterOutUntilCheckedEffectReturns() throws {
        let directory = try temporary()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ManagedAppsPaths(privateRoot: directory.appendingPathComponent("private"), activeRoot: directory.appendingPathComponent("active"))
        let url = directory.appendingPathComponent("audio-preferences.json")
        try DeviceAudioPreferences.saveSnapshot(.phone, for: "fixture", url: url, paths: paths)
        let lockPath = url.appendingPathExtension("lock").path

        try DeviceAudioPreferences.withCurrentSnapshot(url: url, paths: paths) { snapshot in
            XCTAssertEqual(snapshot.route(for: "fixture"), .phone)
            let competing = open(lockPath, O_RDWR | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(competing, 0)
            guard competing >= 0 else { return }
            defer { close(competing) }
            XCTAssertEqual(flock(competing, LOCK_EX | LOCK_NB), -1)
            XCTAssertEqual(errno, EWOULDBLOCK)
            XCTAssertEqual(flock(competing, LOCK_SH | LOCK_NB), 0)
        }
        XCTAssertEqual(try DeviceAudioPreferences.saveSnapshot(.mac, for: "fixture", url: url, paths: paths).route(for: "fixture"), .mac)
    }
}
