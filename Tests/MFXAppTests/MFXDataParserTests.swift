import XCTest
@testable import MFXCore

final class MFXDataParserTests: XCTestCase {

    private func frame(velocity: Double, displacement: Double) -> Data {
        var data = Data()
        withUnsafeBytes(of: velocity) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: displacement) { data.append(contentsOf: $0) }
        return data
    }

    func testParsesLittleEndianDoubles() {
        let parser = MFXPlaceholderParser()
        let data = frame(velocity: 1.234, displacement: 0.567)
        let parsed = parser.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed!.velocity.velocity, 1.234, accuracy: 0.0001)
        XCTAssertEqual(parsed!.distance.displacement, 0.567, accuracy: 0.0001)
    }

    func testShortFrameIsIgnored() {
        let parser = MFXPlaceholderParser()
        let data = Data([0x00, 0x00, 0x00]) // header / keep-alive
        XCTAssertNil(parser.parse(data))
    }

    func testZeroVelocityAndDisplacement() {
        let parser = MFXPlaceholderParser()
        let parsed = parser.parse(frame(velocity: 0, displacement: 0))
        XCTAssertEqual(parsed!.velocity.velocity, 0)
        XCTAssertEqual(parsed!.distance.displacement, 0)
    }
}
