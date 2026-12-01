import XCTest
@testable import DroidAllyCore

final class DeviceSelectionTests: XCTestCase {
    let devices = [AndroidDevice(serial: "emulator-5554", model: "Existing"), AndroidDevice(serial: "emulator-5580", model: "Test")]
    func testExplicitSerialWinsOverFirstDevice() {
        XCTAssertEqual(DeviceSelection.index(in: devices, currentSerial: nil, preferredSerial: "emulator-5580"), 1)
    }
    func testMissingExplicitSerialDoesNotQueryAnotherDevice() {
        XCTAssertNil(DeviceSelection.index(in: devices, currentSerial: nil, preferredSerial: "pixel-unplugged"))
    }
    func testUserSelectionAndDefault() {
        XCTAssertEqual(DeviceSelection.index(in: devices, currentSerial: "emulator-5554", preferredSerial: "emulator-5580"), 0)
        XCTAssertEqual(DeviceSelection.index(in: devices, currentSerial: nil, preferredSerial: nil), 0)
        XCTAssertNil(DeviceSelection.index(in: [], currentSerial: nil, preferredSerial: nil))
    }

    func testRestoreUsesOnlyTheOriginalOrCurrentlyAuthenticatedTransport() {
        let usb = AndroidDevice(serial: "phone-usb", model: "Pixel")
        let wifi = AndroidDevice(serial: "192.0.2.1:37000", model: "Pixel")
        let other = AndroidDevice(serial: "other-phone", model: "Pixel")
        let offlineUSB = AndroidDevice(serial: usb.serial, model: usb.model, state: "offline")
        XCTAssertEqual(DeviceSelection.restoreCandidates(in: [other, usb, wifi], savedSerial: usb.serial,
            selectedSerial: wifi.serial, authenticatedAlias: wifi.serial), [wifi, usb])
        XCTAssertEqual(DeviceSelection.restoreCandidates(in: [other, usb, wifi], savedSerial: usb.serial,
            selectedSerial: nil, authenticatedAlias: wifi.serial), [usb, wifi])
        XCTAssertEqual(DeviceSelection.restoreCandidates(in: [other, offlineUSB, wifi], savedSerial: usb.serial,
            selectedSerial: wifi.serial, authenticatedAlias: wifi.serial), [wifi])
        XCTAssertEqual(DeviceSelection.restoreCandidates(in: [other, wifi], savedSerial: usb.serial,
            selectedSerial: wifi.serial, authenticatedAlias: nil), [])
    }
}
