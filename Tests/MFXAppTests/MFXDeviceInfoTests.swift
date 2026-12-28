import XCTest
@testable import MFXCore

/// Parsing of the standard Bluetooth Device Information service (0x180A).
/// CoreBluetooth itself cannot be exercised on the macOS test host, so the
/// string/UUID parsing is factored into a pure static function.
final class MFXDeviceInfoTests: XCTestCase {

    func testParsesModelFirmwareSerialAndManufacturer() {
        var info = MFXDeviceInfo()
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: "2A24", data: Data("A2P-BarSen-NPE1".utf8), into: &info
        ))
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: "2A26", data: Data("2.12".utf8), into: &info
        ))
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: "2A25", data: Data("88c255AEAD4C0".utf8), into: &info
        ))
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: "2A29", data: Data("MoveFactorX".utf8), into: &info
        ))

        XCTAssertEqual(info.model, "A2P-BarSen-NPE1")
        XCTAssertEqual(info.firmware, "2.12")
        XCTAssertEqual(info.serial, "88c255AEAD4C0")
        XCTAssertEqual(info.manufacturer, "MoveFactorX")
        XCTAssertFalse(info.isEmpty)
    }

    func testAcceptsFull128BitUUIDsAndStripsNULPadding() {
        var info = MFXDeviceInfo()
        let fullModel = "00002A24-0000-1000-8000-00805F9B34FB"
        let fullFirmware = "00002A26-0000-1000-8000-00805F9B34FB"
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: fullModel, data: Data("A2P-BarSen-NPE1\u{0}\n".utf8), into: &info
        ))
        XCTAssertTrue(MFXBLEClient.parseDeviceInformation(
            uuid: fullFirmware, data: Data("2.12\u{0}".utf8), into: &info
        ))
        XCTAssertEqual(info.model, "A2P-BarSen-NPE1")
        XCTAssertEqual(info.firmware, "2.12")
    }

    func testUnknownCharacteristicIsIgnored() {
        var info = MFXDeviceInfo(model: "keep-me")
        XCTAssertFalse(MFXBLEClient.parseDeviceInformation(
            uuid: "2A19", data: Data("100".utf8), into: &info
        ))
        XCTAssertEqual(info.model, "keep-me")
        XCTAssertNil(info.firmware)
    }

    func testShortAndServiceUUIDMatching() {
        XCTAssertEqual(MFXBLEClient.shortUUID("2A24"), "2A24")
        XCTAssertEqual(MFXBLEClient.shortUUID("00002a24-0000-1000-8000-00805f9b34fb"), "2A24")
        XCTAssertEqual(MFXBLEClient.shortUUID("180A"), "180A")
        XCTAssertTrue(MFXBLEClient.isDeviceInformationService(
            "0000180A-0000-1000-8000-00805F9B34FB"
        ))
        XCTAssertFalse(MFXBLEClient.isDeviceInformationService("9949EB00-2199-11E5-B753-0002A5D5C51B"))
        XCTAssertNil(MFXBLEClient.deviceInfoField(for: "EA03"))
    }

    func testDeviceInfoIsCodable() throws {
        let info = MFXDeviceInfo(
            model: "A2P-BarSen-NPE1",
            firmware: "2.12",
            serial: "88c255AEAD4C0",
            manufacturer: "MoveFactorX"
        )
        let data = try JSONEncoder().encode(info)
        XCTAssertEqual(try JSONDecoder().decode(MFXDeviceInfo.self, from: data), info)
        // Every field is optional, so a partial object decodes too.
        let partial = try JSONDecoder().decode(
            MFXDeviceInfo.self,
            from: Data("{\"firmware\":\"2.12\"}".utf8)
        )
        XCTAssertNil(partial.model)
        XCTAssertEqual(partial.firmware, "2.12")
    }
}