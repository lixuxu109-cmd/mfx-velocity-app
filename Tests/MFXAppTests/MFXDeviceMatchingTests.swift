import XCTest
@testable import MFXCore

/// Pure-logic tests for the hardware-connection helpers: device name matching
/// and the GATT tree model. No CoreBluetooth traffic involved.
final class MFXDeviceMatchingTests: XCTestCase {

    func testRecognisesMFXDeviceNames() {
        let names = ["MFX", "MFX-1234", "Move FactorX", "move factor x", "MFX-Sport", "VBT-Sensor-01"]
        for name in names {
            XCTAssertTrue(MFXBLEClient.looksLikeMFX(name), "should match: \(name)")
        }
    }

    func testIgnoresUnrelatedDeviceNames() {
        let names = ["AirPods Pro", "Polar H10", "未命名设备", "DESKTOP-ABC", ""]
        for name in names {
            XCTAssertFalse(MFXBLEClient.looksLikeMFX(name), "should not match: \(name)")
        }
    }

    func testGATTServiceNotifiableCount() {
        let service = MFXGATTService(
            uuid: "0000FFE0-0000-1000-8000-00805F9B34FB",
            characteristics: [
                MFXGATTCharacteristic(uuid: "A", properties: ["read"]),
                MFXGATTCharacteristic(uuid: "B", properties: ["notify"]),
                MFXGATTCharacteristic(uuid: "C", properties: ["indicate", "write"])
            ]
        )
        XCTAssertEqual(service.notifiableCount, 2)
        XCTAssertFalse(service.isStandardAppleService)
    }

    func testStandardAppleServiceDetection() {
        let genericAccess = MFXGATTService(uuid: "00001800-0000-1000-8000-00805F9B34FB")
        let vendor = MFXGATTService(uuid: "6E40FFF0-B5A3-F393-E0A9-E50E24DCCA9E")
        XCTAssertTrue(genericAccess.isStandardAppleService)
        XCTAssertFalse(vendor.isStandardAppleService)
        XCTAssertTrue(vendor.characteristics.isEmpty)
    }

    /// The reconnect helper persists the last peripheral identifier.
    func testLastDeviceIDRoundTrip() {
        let defaults = UserDefaults.standard
        let original = defaults.string(forKey: MFXBLEClient.lastDeviceDefaultsKey)
        defer {
            if let original {
                defaults.set(original, forKey: MFXBLEClient.lastDeviceDefaultsKey)
            } else {
                defaults.removeObject(forKey: MFXBLEClient.lastDeviceDefaultsKey)
            }
        }

        XCTAssertNil(MFXBLEClient.lastDeviceID)
        let id = UUID()
        defaults.set(id.uuidString, forKey: MFXBLEClient.lastDeviceDefaultsKey)
        XCTAssertEqual(MFXBLEClient.lastDeviceID, id)
    }
}