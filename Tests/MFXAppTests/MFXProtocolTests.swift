import XCTest
@testable import MFXCore

/// The byte layout of the real device: 20-byte accelerometer packets with a
/// 16-bit counter and three (X, Y, Z) int16 samples at 0.1 mg per LSB.
final class MFXProtocolTests: XCTestCase {

    /// First packet of a real capture (`web_20261207012048389.json`).
    private let realPacket = Data([
        0xeb, 0x50,                                     // counter 20715
        0x01, 0xfa, 0x31, 0xf6, 0x9f, 0x20,             // sample 1
        0x31, 0x17, 0xd1, 0x00, 0xbf, 0x3e,             // sample 2
        0x30, 0x17, 0xd0, 0x00, 0xc0, 0x3e              // sample 3
    ])

    func testDecodesRealPacket() throws {
        let packet = try XCTUnwrap(MFXProtocol.decodeAccelerometer(realPacket))
        XCTAssertEqual(packet.counter, 20715)
        // Each axis is the mean of the three samples in the packet.
        XCTAssertEqual(packet.x, 3446, accuracy: 0.0001)
        XCTAssertEqual(packet.y, -698, accuracy: 0.0001)
        XCTAssertEqual(packet.z, 13492.6667, accuracy: 0.0001)
        XCTAssertEqual(packet.sampleCount, 3)
        // ≈ 0.87 g in LSB — plausible for a unit clamped at an angle.
        XCTAssertEqual(packet.magnitude, 13943.5, accuracy: 1.0)
    }

    func testRejectsShortFrames() {
        XCTAssertNil(MFXProtocol.decodeAccelerometer(Data()))
        XCTAssertNil(MFXProtocol.decodeAccelerometer(Data([0x01])))
        XCTAssertNil(MFXProtocol.decodeAccelerometer(realPacket.prefix(19)))
    }

    func testEncodeDecodeRoundTrip() throws {
        let encoded = MFXProtocol.encodeAccelerometer(counter: 42, x: -5400, y: 500, z: 6400)
        XCTAssertEqual(encoded.count, MFXProtocol.packetLength)
        let decoded = try XCTUnwrap(MFXProtocol.decodeAccelerometer(encoded))
        XCTAssertEqual(decoded.counter, 42)
        XCTAssertEqual(decoded.x, -5400, accuracy: 0.0001)
        XCTAssertEqual(decoded.y, 500, accuracy: 0.0001)
        XCTAssertEqual(decoded.z, 6400, accuracy: 0.0001)
    }

    func testCharacteristicClassification() {
        XCTAssertTrue(MFXProtocol.isAccelerometer(MFXProtocol.accelerometerCharacteristicUUID.lowercased()))
        XCTAssertTrue(MFXProtocol.isGyroscope(MFXProtocol.gyroscopeCharacteristicUUID))
        XCTAssertFalse(MFXProtocol.isAccelerometer(MFXProtocol.gyroscopeCharacteristicUUID))
        XCTAssertTrue(MFXProtocol.isLiveStream(MFXProtocol.accelerometerCharacteristicUUID))
        XCTAssertTrue(MFXProtocol.isStreamControl("9949ea01-2199-11e5-b753-0002a5d5c51b"))
        XCTAssertFalse(MFXProtocol.isStreamControl(MFXProtocol.accelerometerCharacteristicUUID))
        XCTAssertTrue(MFXProtocol.isVendorService(MFXProtocol.dataServiceUUID))
        XCTAssertFalse(MFXProtocol.isVendorService("0000180A-0000-1000-8000-00805F9B34FB"))
    }
}