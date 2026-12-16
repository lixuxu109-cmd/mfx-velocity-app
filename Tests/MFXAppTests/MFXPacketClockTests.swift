import XCTest
@testable import MFXCore

/// The sensor's packet counter is the device clock: arrival timestamps are
/// bursty (BLE notification batching), the counter is not.
final class MFXPacketClockTests: XCTestCase {

    func testDeviceTimeIsUniformAcrossBursts() {
        let clock = MFXPacketClock(initialInterval: 0.03125)
        // Arrival pattern with bursts and gaps, counter advancing once per packet.
        var arrival = 0.0
        var counter: UInt16 = 100
        // Ten packets over ~0.28 s = ~31 ms/packet, delivered in bursts and gaps.
        let pattern: [Double] = [0, 0.001, 0.001, 0.055, 0.055, 0.002, 0.055, 0.055, 0.054, 0.001]
        var times: [Double] = []
        for delta in pattern {
            arrival += delta
            counter &+= 1
            if let t = clock.step(counter: counter, arrival: arrival) {
                times.append(t)
            }
        }
        XCTAssertEqual(times.count, pattern.count)
        XCTAssertEqual(times[0], 0, accuracy: 1e-9)
        // Device time advances ~one packet interval per packet, regardless of
        // the bursty arrival pattern.
        let steps = zip(times.dropFirst(), times).map { $0 - $1 }
        for step in steps {
            XCTAssertGreaterThan(step, 0.02)
            XCTAssertLessThan(step, 0.045)
        }
        XCTAssertEqual(times.last ?? 0, 9 * 0.031, accuracy: 0.02)
        XCTAssertGreaterThan(clock.packetInterval, 0.025)
        XCTAssertLessThan(clock.packetInterval, 0.04)
    }

    func testDuplicateCounterIsIgnored() {
        let clock = MFXPacketClock()
        XCTAssertEqual(clock.step(counter: 5, arrival: 0), 0)
        XCTAssertNil(clock.step(counter: 5, arrival: 0.03))
        let t = clock.step(counter: 6, arrival: 0.031)
        XCTAssertNotNil(t)
    }

    func testCounterGapAdvancesTimeForDroppedPackets() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 1, arrival: 0)
        let t2 = try XCTUnwrap(clock.step(counter: 4, arrival: 0.1))
        // Three packet intervals for a counter jump of 3.
        XCTAssertEqual(t2, clock.packetInterval * 3, accuracy: 0.02)
    }

    func testCounterWrapIsHandled() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0xFFFE, arrival: 0)
        _ = clock.step(counter: 0xFFFF, arrival: 0.03)
        let t = try XCTUnwrap(clock.step(counter: 0x0000, arrival: 0.06))
        XCTAssertEqual(t, clock.packetInterval * 2, accuracy: 0.02)
    }

    func testEightBitHighByteStaysConstantAcrossWrap() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0x50FF, arrival: 0)
        // MFX-S-004666 keeps 0x50 in the high byte and wraps only the low byte.
        let t = try XCTUnwrap(clock.step(counter: 0x5000, arrival: 0.03))
        XCTAssertEqual(t, clock.packetInterval, accuracy: 0.02)
    }

    func testDroppedPacketAtEightBitWrapStillAdvancesTheGap() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0x50FE, arrival: 0)
        // The 0x50FF packet (last before the 8-bit wrap) is missing: 0x50FE -> 0x5000.
        // Treating 0xFF02 as a restart would compress 60 ms into 30 ms.
        let t = try XCTUnwrap(clock.step(counter: 0x5000, arrival: 0.06))
        XCTAssertEqual(t, clock.packetInterval * 2, accuracy: 0.02)
    }

    func testMultipleDroppedPacketsAtEightBitWrapKeepTheWholeGap() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0x50FD, arrival: 0)
        // 0x50FE and 0x50FF are missing; the low byte difference is 3.
        let t = try XCTUnwrap(clock.step(counter: 0x5000, arrival: 0.09))
        XCTAssertEqual(t, clock.packetInterval * 3, accuracy: 0.02)
    }

    func testBackwardJumpIsNotTreatedAsAnEightBitWrap() {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0x5000, arrival: 0)
        // A backward/reordered counter changes the high byte; it is a restart,
        // not a forward 8-bit wrap with 255 lost packets.
        let t = clock.step(counter: 0x4FFF, arrival: 0.03) ?? -1
        XCTAssertEqual(t, clock.packetInterval, accuracy: 0.02)
    }

    func testSixteenBitWrapWithDroppedPacketsKeepsTheGap() throws {
        let clock = MFXPacketClock(initialInterval: 0.03)
        _ = clock.step(counter: 0xFFFE, arrival: 0)
        // 0xFFFF is missing; next is 0x0001 => three intervals.
        let t = try XCTUnwrap(clock.step(counter: 0x0001, arrival: 0.09))
        XCTAssertEqual(t, clock.packetInterval * 3, accuracy: 0.02)
    }

    func testResetStartsANewSession() throws {
        let clock = MFXPacketClock()
        _ = clock.step(counter: 1000, arrival: 5)
        clock.reset()
        XCTAssertEqual(clock.step(counter: 1, arrival: 10), 0)
        XCTAssertTrue(clock.isStarted)
    }
}
