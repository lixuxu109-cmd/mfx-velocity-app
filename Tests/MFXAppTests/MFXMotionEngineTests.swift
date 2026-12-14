import XCTest
@testable import MFXCore

/// The motion engine is a Swift port of the engine that was validated against
/// the vendor app and against slow-motion video in the web prototype. These
/// tests lock it to that reference:
///
/// * replaying a **real capture** must reproduce the same reps the JS engine
///   reported on the same file (golden values below),
/// * a still sensor must not invent reps,
/// * a synthetic squat must be detected with a plausible range of motion.
final class MFXMotionEngineTests: XCTestCase {

    // MARK: - Real capture replay

    /// Golden output of the current engine in `mfx-web/mfx.html` replayed on
    /// the very same capture (`web_20261207012048389.json`, first 54 s, 1801
    /// packets). The numbers in the first version of this file came from the
    /// stale copy in `Tools/extract_reps.js`, which predates the anchor-window
    /// and per-rep sensitivity fixes.
    private let goldenReps: [(t0: Double, distance: Double, meanVelocity: Double)] = [
        (40.862, 0.5718, 0.7164),
        (50.081, 0.7909, 0.4936)
    ]

    func testReplaysRealCaptureIntoTheSameReps() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }

        for frame in MFXReplayFixture.frames {
            guard let packet = MFXProtocol.decodeAccelerometer(frame.data) else {
                XCTFail("fixture produced an undecodable frame at t=\(frame.t)")
                return
            }
            engine.ingest(packet, at: frame.t)
        }

        XCTAssertEqual(records.count, goldenReps.count,
                       "expected \(goldenReps.count) reps, got \(records.count) (discards: \(discards))")

        for (index, expected) in goldenReps.enumerated() where index < records.count {
            let record = records[index]
            XCTAssertEqual(record.startTime, expected.t0, accuracy: 0.02,
                           "rep \(index + 1) trigger time")
            XCTAssertEqual(record.distance, expected.distance, accuracy: 0.005,
                           "rep \(index + 1) range of motion")
            XCTAssertEqual(record.meanVelocity, expected.meanVelocity, accuracy: 0.005,
                           "rep \(index + 1) mean concentric velocity")
            XCTAssertGreaterThan(record.duration, 0.5)
            XCTAssertGreaterThan(record.sampleCount, 10)
            XCTAssertGreaterThan(record.waveform.count, 10)
            XCTAssertEqual(record.descentDriveCycles, 1)
        }
    }

    // MARK: - Quiet sensor

    func testStillSensorNeverTriggers() {
        let engine = MFXMotionEngine()
        var reps = 0
        engine.onRep = { _ in reps += 1 }

        let gravity = MFXDemoPlayback.restingGravity
        for index in 0..<300 {
            let packet = MFXProtocol.AccelerometerPacket(
                counter: UInt16(index),
                x: gravity[0],
                y: gravity[1],
                z: gravity[2]
            )
            engine.ingest(packet, at: Double(index) * 0.04)
        }

        XCTAssertEqual(reps, 0)
        XCTAssertTrue(engine.isCalibrated)
        XCTAssertTrue(engine.isArmed, "a still sensor should arm the trigger")
    }

    // MARK: - Synthetic squat

    private func squatPackets(
        cycles: Int,
        samplesPerSecond: Double = 25
    ) -> [(packet: MFXProtocol.AccelerometerPacket, time: Double)] {
        var output: [(MFXProtocol.AccelerometerPacket, Double)] = []
        let total = Double(cycles) * MFXDemoPlayback.cycle + MFXDemoPlayback.leadQuiet + 1.0
        let step = 1.0 / samplesPerSecond
        var time = 0.0
        var counter: UInt16 = 0
        while time < total {
            let sample = MFXDemoPlayback.sample(at: time)
            counter &+= 1
            output.append((MFXProtocol.AccelerometerPacket(
                counter: counter, x: sample.x, y: sample.y, z: sample.z
            ), time))
            time += step
        }
        return output
    }

    func testSyntheticSquatProducesOneRep() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        engine.onRep = { records.append($0) }

        for sample in squatPackets(cycles: 1) {
            engine.ingest(sample.packet, at: sample.time)
        }

        XCTAssertEqual(records.count, 1)
        guard let rep = records.first else { return }
        // The synthesised squat travels ~0.5–0.8 m on the vertical channel.
        XCTAssertGreaterThan(rep.distance, 0.25)
        XCTAssertLessThan(rep.distance, 1.2)
        XCTAssertGreaterThan(rep.meanVelocity, 0.05)
        XCTAssertGreaterThan(rep.peakVelocity, rep.meanVelocity)
    }

    func testRepKeepsTraceAndCycleCount() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        engine.onRep = { records.append($0) }

        for sample in squatPackets(cycles: 1) {
            engine.ingest(sample.packet, at: sample.time)
        }

        guard let rep = records.first else {
            XCTFail("no rep produced")
            return
        }
        XCTAssertGreaterThanOrEqual(rep.waveform.count, 12)
        XCTAssertEqual(rep.waveform.first?.timeOffset ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(rep.waveform.first?.velocity ?? -1, 0, accuracy: 0.0001)

        // Trace is chronological and its peak is the rep's peak velocity.
        let times = rep.waveform.map(\.timeOffset)
        XCTAssertEqual(times, times.sorted())
        let tracePeak = rep.waveform.map(\.velocity).max() ?? 0
        XCTAssertEqual(tracePeak, rep.peakVelocity, accuracy: 0.0001)

        // A single squat = one descent→drive cycle.
        XCTAssertEqual(rep.descentDriveCycles, 1)
        // Acceleration is stored in m/s²: a squat's turnaround is well under 3 g.
        let maxAcceleration = rep.waveform.map { abs($0.acceleration) }.max() ?? 0
        XCTAssertGreaterThan(maxAcceleration, 0.1)
        XCTAssertLessThan(maxAcceleration, 30)
    }

    func testTwoSyntheticRepsAreCountedSeparately() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        engine.onRep = { records.append($0) }

        for sample in squatPackets(cycles: 2) {
            engine.ingest(sample.packet, at: sample.time)
        }

        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.map(\.index), [1, 2])
    }

    // MARK: - Handling noise

    func testLongMovementIsDiscardedInsteadOfReported() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }

        let gravity = MFXDemoPlayback.restingGravity
        let magnitude = (gravity[0] * gravity[0] + gravity[1] * gravity[1]
            + gravity[2] * gravity[2]).squareRoot()
        let unit = gravity.map { $0 / magnitude }

        func packet(_ vertical: Double, counter: UInt16) -> MFXProtocol.AccelerometerPacket {
            MFXProtocol.AccelerometerPacket(
                counter: counter,
                x: gravity[0] + vertical * unit[0],
                y: gravity[1] + vertical * unit[1],
                z: gravity[2] + vertical * unit[2]
            )
        }

        // Calibrate + arm.
        var time = 0.0
        var counter: UInt16 = 0
        for _ in 0..<90 {
            counter &+= 1
            engine.ingest(packet(0, counter: counter), at: time)
            time += 0.04
        }
        XCTAssertTrue(engine.isArmed)

        // 8 s of slow, large travel (handling the sensor): above the trigger
        // threshold most of the time, never quiet for a full settle window.
        for _ in 0..<200 {
            counter &+= 1
            let shake = 8000.0 * sin(time * 2 * Double.pi / 2.0)
            engine.ingest(packet(shake, counter: counter), at: time)
            time += 0.04
        }
        // Settle.
        for _ in 0..<40 {
            counter &+= 1
            engine.ingest(packet(0, counter: counter), at: time)
            time += 0.04
        }

        XCTAssertTrue(records.isEmpty || records.allSatisfy { $0.distance < 2.0 })
        XCTAssertTrue(discards.contains { reason in
            if case .tooLong = reason { return true }
            return false
        }, "a 8 s movement should be discarded as too long, got \(discards)")
    }
}
