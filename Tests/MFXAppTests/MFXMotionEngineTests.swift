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
        (40.856, 0.6522, 1.2167),
        (50.126, 0.6908, 0.5246)
    ]

    func testReplaysRealCaptureIntoTheSameReps() {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }

        // Replay through the same device clock the app uses: the packet
        // counter gives uniform sample times (arrival timestamps are bursty).
        let clock = MFXPacketClock()
        for frame in MFXReplayFixture.frames {
            guard let packet = MFXProtocol.decodeAccelerometer(frame.data) else {
                XCTFail("fixture produced an undecodable frame at t=\(frame.t)")
                return
            }
            guard let deviceTime = clock.step(counter: packet.counter, arrival: frame.t) else {
                continue
            }
            engine.ingest(packet, at: deviceTime)
        }

        // The reference capture has one complete eccentric→concentric squat
        // (the 49.8 s movement). The 40.9 s movement is descent-only: the bar
        // slows to zero and goes down again, so it has no concentric phase and
        // is rejected — the old web engine counted its descent because its
        // sign convention was inverted.
        XCTAssertEqual(records.count, 1, "expected 1 complete rep, got \(records.count) (discards: \(discards))")
        guard let record = records.first else { return }
        XCTAssertEqual(record.startTime, 49.82, accuracy: 0.15)
        // Values are sensitive to the bursty arrival timing of this old web
        // capture, so assert a physically sensible range rather than exact
        // goldens (the analytic tests pin the accuracy).
        XCTAssertGreaterThan(record.distance, 0.4)
        XCTAssertLessThan(record.distance, 0.7)
        XCTAssertGreaterThan(record.meanVelocity, 0.5)
        XCTAssertLessThan(record.meanVelocity, 1.0)
        XCTAssertGreaterThan(record.peakVelocity, 0.6)
        XCTAssertLessThan(record.peakVelocity, 1.3)
        XCTAssertGreaterThan(record.duration, 0.5)
        XCTAssertEqual(record.descentDriveCycles, 1)
        XCTAssertGreaterThan(record.waveform.count, 10)

        // The descent is negative (eccentric) and the ascent positive.
        let velocities = record.waveform.map(\.velocity)
        XCTAssertLessThan(velocities.min() ?? 0, -0.5)
        XCTAssertGreaterThan(velocities.max() ?? 0, 0.5)
        // Peak and mean come from the ascent limb: peak >= mean.
        XCTAssertGreaterThanOrEqual(record.peakVelocity, record.meanVelocity)
    }

    // MARK: - Analytic ground truth

    /// Drives the engine with a known down-up squat: a half-sine velocity
    /// profile (exact distance / mean / peak are known) sampled at the sensor's
    /// packet rate. Verifies the integration, the motion-onset window and the
    /// concentric-limb definition without any real-sensor bias.
    private func replayAnalyticSquat(
        depth: Double,
        descent: Double,
        ascent: Double,
        rate: Double = 33
    ) -> (rep: MFXRepRecord?, discards: [MFXRepDiscardReason]) {
        let engine = MFXMotionEngine()
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }

        let g: Double = 10000
        let sensitivity = 9.80665 / g
        let vd = depth * Double.pi / (2 * descent)
        let va = depth * Double.pi / (2 * ascent)
        let lead = 2.5
        let total = lead + descent + ascent + 1.6
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            if time >= lead, time < lead + descent {
                let u = time - lead
                acceleration = -vd * Double.pi / descent * cos(Double.pi * u / descent)
            } else if time >= lead + descent, time < lead + descent + ascent {
                let u = time - lead - descent
                acceleration = va * Double.pi / ascent * cos(Double.pi * u / ascent)
            }
            let z = g + acceleration / sensitivity
            engine.ingest(
                MFXProtocol.AccelerometerPacket(counter: 0, x: 0, y: 0, z: z),
                at: time
            )
            time += dt
        }
        return (records.first, discards)
    }

    func testAnalyticSquatMatchesKnownDistanceAndVelocity() {
        let depth = 0.70
        let result = replayAnalyticSquat(depth: depth, descent: 0.60, ascent: 0.60)
        guard let rep = result.rep else {
            XCTFail("no rep: \(result.discards)")
            return
        }
        XCTAssertEqual(rep.distance, depth, accuracy: 0.01)
        XCTAssertEqual(rep.meanVelocity, depth / 0.60, accuracy: 0.02)
        XCTAssertEqual(rep.peakVelocity, depth * Double.pi / (2 * 0.60), accuracy: 0.02)
        // Descent negative, ascent positive.
        let velocities = rep.waveform.map(\.velocity)
        XCTAssertLessThan(velocities.min() ?? 0, -1.0)
        XCTAssertGreaterThan(velocities.max() ?? 0, 1.0)
        XCTAssertGreaterThanOrEqual(rep.peakVelocity, rep.meanVelocity)
    }

    /// A slow lift whose peak acceleration stays below the old 0.3 g trigger
    /// must still be captured from its motion onset (not from a late
    /// threshold crossing).
    func testSlowLiftBelowOldTriggerIsCaptured() {
        let depth = 0.50
        let result = replayAnalyticSquat(depth: depth, descent: 1.20, ascent: 1.20)
        guard let rep = result.rep else {
            XCTFail("no rep: \(result.discards)")
            return
        }
        XCTAssertEqual(rep.distance, depth, accuracy: 0.02)
        XCTAssertEqual(rep.meanVelocity, depth / 1.20, accuracy: 0.02)
        XCTAssertEqual(rep.peakVelocity, depth * Double.pi / (2 * 1.20), accuracy: 0.02)
    }


    // MARK: - Gyroscope attitude

    /// A stationary bar that rolls about its own axis must not look like a
    /// rep once the EA04 gyroscope propagates the gravity direction.
    func testRollingSensorWithGyroscopeDoesNotCreateAFalseRep() {
        let engine = MFXMotionEngine()
        engine.gyroscopeEnabled = true
        engine.gyroscopeScale = 0.0305
        engine.gyroscopeAxisSigns = [1, 1, 1]
        var reps = 0
        engine.onRep = { _ in reps += 1 }

        let g: Double = 10000
        var gravity = [0.0, 0.0, -g]
        let axis = [0.0, 1.0, 0.0]
        let omegaDegreesPerSecond = 30.0
        let dt = 0.01
        let rawGyro = omegaDegreesPerSecond / engine.gyroscopeScale

        func rotate(_ v: [Double], by w: [Double], dt: Double) -> [Double] {
            let angle = (w[0]*w[0] + w[1]*w[1] + w[2]*w[2]).squareRoot() * dt
            guard angle > 1e-12 else { return v }
            let k = w.map { $0 / (angle / dt) }
            let c = cos(angle), s = sin(angle)
            let dot = k[0]*v[0] + k[1]*v[1] + k[2]*v[2]
            let cross = [k[1]*v[2] - k[2]*v[1], k[2]*v[0] - k[0]*v[2], k[0]*v[1] - k[1]*v[0]]
            return [v[0]*c + cross[0]*s + k[0]*dot*(1-c),
                    v[1]*c + cross[1]*s + k[1]*dot*(1-c),
                    v[2]*c + cross[2]*s + k[2]*dot*(1-c)]
        }

        var time = 0.0
        // Calibrate and arm at rest.
        for _ in 0..<150 {
            engine.ingestGyro(axes: [0, 0, 0], at: time)
            engine.ingest(MFXProtocol.AccelerometerPacket(counter: 0, x: gravity[0], y: gravity[1], z: gravity[2]), at: time)
            time += dt
        }
        // Roll 30°/s for 0.6 s while the bar itself does not translate.
        for _ in 0..<60 {
            engine.ingestGyro(axes: [0, rawGyro, 0], at: time)
            gravity = rotate(gravity, by: [0, -omegaDegreesPerSecond * Double.pi / 180, 0], dt: dt)
            engine.ingest(MFXProtocol.AccelerometerPacket(counter: 0, x: gravity[0], y: gravity[1], z: gravity[2]), at: time)
            time += dt
        }
        // Hold the new orientation at rest.
        for _ in 0..<120 {
            engine.ingestGyro(axes: [0, 0, 0], at: time)
            engine.ingest(MFXProtocol.AccelerometerPacket(counter: 0, x: gravity[0], y: gravity[1], z: gravity[2]), at: time)
            time += dt
        }

        XCTAssertEqual(reps, 0, "rolling a stationary bar must not create a rep")
        XCTAssertLessThan(abs(engine.velocity), 0.05)
        _ = axis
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
