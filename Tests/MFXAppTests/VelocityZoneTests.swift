import XCTest
@testable import MFXCore

final class VelocityZoneTests: XCTestCase {

    func testZoneBoundaries() {
        XCTAssertEqual(VelocityZone.zone(for: 0.0), .maximumStrength)
        XCTAssertEqual(VelocityZone.zone(for: 0.49), .maximumStrength)
        XCTAssertEqual(VelocityZone.zone(for: 0.50), .accelerative)
        XCTAssertEqual(VelocityZone.zone(for: 0.66), .accelerative)
        XCTAssertEqual(VelocityZone.zone(for: 0.74), .accelerative)
        XCTAssertEqual(VelocityZone.zone(for: 0.75), .strengthSpeed)
        XCTAssertEqual(VelocityZone.zone(for: 0.99), .strengthSpeed)
        XCTAssertEqual(VelocityZone.zone(for: 1.00), .speedStrength)
        XCTAssertEqual(VelocityZone.zone(for: 1.29), .speedStrength)
        XCTAssertEqual(VelocityZone.zone(for: 1.30), .speed)
        XCTAssertEqual(VelocityZone.zone(for: 2.10), .speed)
    }

    func testNonPhysicalVelocitiesFallBackToStrengthZone() {
        XCTAssertEqual(VelocityZone.zone(for: -0.4), .maximumStrength)
        XCTAssertEqual(VelocityZone.zone(for: .nan), .maximumStrength)
    }

    func testStripPositionIsMonotonicAndBounded() {
        XCTAssertEqual(VelocityZone.position(for: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(VelocityZone.position(for: 1.5), 1, accuracy: 0.0001)
        // 0.66 is 64% through the 0.50–0.75 band → zone 1 of 5 at 0.64.
        XCTAssertEqual(VelocityZone.position(for: 0.66), (1 + 0.64) / 5, accuracy: 0.0001)

        var previous = -1.0
        for step in stride(from: 0.0, through: 1.5, by: 0.05) {
            let position = VelocityZone.position(for: step)
            XCTAssertGreaterThanOrEqual(position, previous)
            previous = position
        }
    }

    func testLabelsAndRanges() {
        XCTAssertEqual(VelocityZone.accelerative.label, "加速力量")
        XCTAssertEqual(VelocityZone.accelerative.rangeText, "0.50–0.75")
        XCTAssertEqual(VelocityZone.speed.rangeText, "≥ 1.30")
        XCTAssertEqual(VelocityZone.maximumStrength.shortLabel, "力")
    }
}