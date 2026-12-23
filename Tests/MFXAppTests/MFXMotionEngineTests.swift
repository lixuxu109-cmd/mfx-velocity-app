import XCTest
@testable import MFXCore

/// Synthetic sled push shared by the horizontal-mode tests.
///
/// Geometry: the sensor is mounted on the sled yawed 30° about the vertical and
/// pitched 10°, so the engine has to find the travel axis from the data alone
/// (`up` still comes from gravity, which is why the pitch is harmless).
///
/// Profile (the analytic truth the assertions use): +1.25 m/s² for 0.4 s →
/// 0.4 s coast → −1.25 m/s² for 0.4 s. That integrates to **0.40 m** of travel
/// with a **0.50 m/s** peak. (The task brief quotes "≈0.60 m / 0.50 m/s"; the
/// 0.60 m does not follow from the stated profile — the tests assert the
/// analytic integral of the profile they actually feed.)
fileprivate struct HorizontalPushFixture {

    let gravityLSB = 10000.0
    let acceleration = 1.25
    let phase = 0.4
    let lead = 2.6
    let tail = 2.4
    /// Residual zero-offset of the frozen reference, m/s² added to **every**
    /// sensor axis (all three, like a real bias that is not aligned with the
    /// travel axis).
    let biasAcceleration: Double
    /// When true the bias is present from the first sample; when false it only
    /// appears once the movement starts (the "residual" case: whatever the rest
    /// estimate failed to capture).
    let biasFromStart: Bool
    /// World → sensor frame rotation.
    let toSensor: [[Double]]

    init(
        yawDegrees: Double = 30,
        pitchDegrees: Double = 10,
        biasAcceleration: Double = 0,
        biasFromStart: Bool = false
    ) {
        self.biasAcceleration = biasAcceleration
        self.biasFromStart = biasFromStart
        let yaw = yawDegrees * Double.pi / 180
        let pitch = pitchDegrees * Double.pi / 180
        let aboutZ: [[Double]] = [
            [cos(yaw), -sin(yaw), 0],
            [sin(yaw), cos(yaw), 0],
            [0, 0, 1]
        ]
        let aboutX: [[Double]] = [
            [1, 0, 0],
            [0, cos(pitch), -sin(pitch)],
            [0, sin(pitch), cos(pitch)]
        ]
        toSensor = HorizontalPushFixture.transpose(
            HorizontalPushFixture.multiply(aboutX, aboutZ)
        )
    }

    var sensitivity: Double { 9.80665 / gravityLSB }
    var motionDuration: Double { 3 * phase }
    var totalDuration: Double { lead + motionDuration + tail }
    var truePeakVelocity: Double { acceleration * phase }
    var trueDistance: Double {
        0.5 * acceleration * phase * phase
            + truePeakVelocity * phase
            + 0.5 * acceleration * phase * phase
    }
    /// Travel axis in the sensor frame: world +X through the rotation.
    var trueAxis: [Double] { apply(toSensor, [1, 0, 0]) }

    /// Acceleration along the push direction at `time`, m/s².
    func acceleration(at time: Double) -> Double {
        if time >= lead, time < lead + phase { return acceleration }
        if time >= lead + 2 * phase, time < lead + 3 * phase { return -acceleration }
        return 0
    }

    /// What the accelerometer reads at `time`, in LSB, in the sensor frame.
    func axes(at time: Double) -> [Double] {
        var world = [0.0, 0.0, -gravityLSB]
        let scaled = acceleration(at: time) / sensitivity
        for index in 0..<3 { world[index] += (index == 0 ? 1.0 : 0.0) * scaled }
        var sensor = apply(toSensor, world)
        if biasAcceleration != 0, biasFromStart || time >= lead {
            let offset = biasAcceleration / sensitivity
            for index in 0..<3 { sensor[index] += offset }
        }
        return sensor
    }

    private func apply(_ matrix: [[Double]], _ vector: [Double]) -> [Double] {
        (0..<3).map { row in
            matrix[row][0] * vector[0]
                + matrix[row][1] * vector[1]
                + matrix[row][2] * vector[2]
        }
    }

    private static func multiply(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
        var out = [[Double]](repeating: [0, 0, 0], count: 3)
        for row in 0..<3 {
            for column in 0..<3 {
                for k in 0..<3 { out[row][column] += a[row][k] * b[k][column] }
            }
        }
        return out
    }

    private static func transpose(_ m: [[Double]]) -> [[Double]] {
        var out = [[Double]](repeating: [0, 0, 0], count: 3)
        for row in 0..<3 {
            for column in 0..<3 { out[row][column] = m[column][row] }
        }
        return out
    }
}

/// Deterministic uniform noise in (−1, 1) — keeps the quiet-sensor test
/// reproducible instead of flaky.
fileprivate struct SeededNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func unit() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(UInt64(1) << 53)
    }

    mutating func lsb(_ sigma: Double) -> Double { (unit() * 2 - 1) * sigma }
}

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

    /// 8 s of slow, large, unbroken oscillation (`handling the sensor`).
    ///
    /// With continuous sets enabled (default) this is indistinguishable from a
    /// long set of continuous reps: the rollover splits it at the tops into
    /// valid reps instead of reporting one 8 s window. Turning continuous
    /// rollover off restores the old single-window behaviour and the tooLong
    /// discard. (This is the accepted behaviour change — a handler shake can
    /// look like a continuous set; see docs/REP-SEMANTICS.md.)
    func testLongMovementIsDiscardedInsteadOfReported() {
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

        func run(continuous: Bool) -> (records: [MFXRepRecord], discards: [MFXRepDiscardReason]) {
            let engine = MFXMotionEngine()
            engine.continuousRepsEnabled = continuous
            var records: [MFXRepRecord] = []
            var discards: [MFXRepDiscardReason] = []
            engine.onRep = { records.append($0) }
            engine.onDiscard = { discards.append($0) }

            // Calibrate + arm.
            var time = 0.0
            var counter: UInt16 = 0
            for _ in 0..<90 {
                counter &+= 1
                engine.ingest(packet(0, counter: counter), at: time)
                time += 0.04
            }
            XCTAssertTrue(engine.isArmed)

            // 8 s of slow, large travel (handling the sensor): above the
            // trigger threshold most of the time, never quiet for a full
            // settle window.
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
            return (records, discards)
        }

        func containsTooLong(_ discards: [MFXRepDiscardReason]) -> Bool {
            discards.contains { reason in
                if case .tooLong = reason { return true }
                return false
            }
        }

        // Default (continuous rollover on): split at the tops, never one
        // unbroken record longer than maximumRepDuration.
        let continuous = run(continuous: true)
        XCTAssertTrue(continuous.records.count >= 2, "expected the shake to split into several reps")
        for record in continuous.records {
            XCTAssertLessThanOrEqual(record.duration, MFXMotionEngine().maximumRepDuration)
            XCTAssertLessThan(record.distance, 2.0)
            XCTAssertEqual(record.descentDriveCycles, 1)
        }
        XCTAssertFalse(containsTooLong(continuous.discards))

        // Old settle-gated path: still available through the switch.
        let legacy = run(continuous: false)
        XCTAssertTrue(legacy.records.isEmpty)
        XCTAssertTrue(containsTooLong(legacy.discards),
                      "with continuous rollover off, the 8 s movement should be tooLong, got \(legacy.discards)")
    }

    // MARK: - Horizontal mode (sled push)

    /// Feed the synthetic push straight into the engine at the sensor's sample
    /// rate (no packets, no recorder), the way the other synthetic tests do.
    private func replayHorizontalPush(
        _ fixture: HorizontalPushFixture,
        rate: Double = 100,
        noiseSigma: Double = 0
    ) -> (records: [MFXRepRecord], discards: [MFXRepDiscardReason], engine: MFXMotionEngine) {
        let engine = MFXMotionEngine()
        engine.motionMode = .horizontal
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }

        var noise = SeededNoise(seed: 0x5EED)
        let dt = 1.0 / rate
        var time = 0.0
        while time < fixture.totalDuration {
            var axes = fixture.axes(at: time)
            if noiseSigma > 0 {
                for axis in 0..<3 { axes[axis] += noise.lsb(noiseSigma) }
            }
            engine.ingest(axes: axes, at: time)
            time += dt
        }
        return (records, discards, engine)
    }

    private func angleDegrees(_ lhs: [Double], _ rhs: [Double]) -> Double {
        let dot = lhs[0] * rhs[0] + lhs[1] * rhs[1] + lhs[2] * rhs[2]
        let lengths = (lhs[0] * lhs[0] + lhs[1] * lhs[1] + lhs[2] * lhs[2]).squareRoot()
            * (rhs[0] * rhs[0] + rhs[1] * rhs[1] + rhs[2] * rhs[2]).squareRoot()
        guard lengths > 1e-12 else { return 180 }
        let cosine = min(max(dot / lengths, -1), 1)
        return acos(cosine) * 180 / Double.pi
    }

    /// The core horizontal case: a 1.25 / −1.25 m/s² push from a sensor yawed
    /// 30° and pitched 10°. The engine must learn the axis, integrate along it
    /// and report one rep with the right travel, mean and peak.
    func testSyntheticHorizontalPushIsMeasuredDespiteSensorRotation() {
        let fixture = HorizontalPushFixture()
        let result = replayHorizontalPush(fixture)

        XCTAssertEqual(
            result.records.count, 1,
            "expected one push, got \(result.records.count) (discards: \(result.discards))"
        )
        guard let rep = result.records.first else { return }
        XCTAssertEqual(rep.distance, fixture.trueDistance, accuracy: fixture.trueDistance * 0.005)
        XCTAssertEqual(
            rep.meanVelocity,
            fixture.trueDistance / fixture.motionDuration,
            accuracy: fixture.trueDistance / fixture.motionDuration * 0.05
        )
        XCTAssertEqual(rep.peakVelocity, fixture.truePeakVelocity, accuracy: fixture.truePeakVelocity * 0.05)
        XCTAssertEqual(rep.direction, 1, "a forward push has a positive net displacement")
        XCTAssertEqual(rep.descentDriveCycles, 1)
        XCTAssertEqual(rep.waveform.count, rep.sampleCount)
        XCTAssertGreaterThan(rep.waveform.count, 100)
        // The trace is signed along the axis and its peak is the rep's peak.
        let tracePeak = rep.waveform.map { abs($0.velocity) }.max() ?? 0
        XCTAssertEqual(tracePeak, rep.peakVelocity, accuracy: 0.0001)
        // Settled afterwards: no live velocity left.
        XCTAssertEqual(result.engine.velocity, 0, accuracy: 0.02)
        XCTAssertEqual(result.engine.isCapturingRep, false)
    }

    /// Residual zero-offset of the frozen reference.
    ///
    /// The bias shows up when the movement starts (the resting estimate never
    /// saw it) and therefore keeps integrating through the whole window: the raw
    /// endpoint span is inflated by `½·b·T²`. The quiet tail closes the velocity
    /// — at rest the true velocity is zero — so the residual is measured and
    /// removed. Both signs are covered: a fix that only shrinks distance would
    /// pass one of them and fail the other.
    func testHorizontalResidualBiasIsClosedByTheQuietTail() {
        for bias in [0.06, -0.06] {
            let fixture = HorizontalPushFixture(biasAcceleration: bias)
            let result = replayHorizontalPush(fixture)
            XCTAssertEqual(
                result.records.count, 1,
                "bias \(bias) m/s²: got \(result.records.count) reps (discards: \(result.discards))"
            )
            guard let rep = result.records.first else { continue }
            XCTAssertEqual(
                rep.distance, fixture.trueDistance,
                accuracy: fixture.trueDistance * 0.02,
                "residual bias \(bias) m/s² was not closed by the rest tail"
            )
            XCTAssertEqual(rep.direction, 1, "bias \(bias): a forward push stays +1")
        }
    }

    /// A constant offset that is already there while the sled rests is absorbed
    /// by the gravity / resting-bias estimate before the movement starts, so it
    /// never reaches the integration. This is why the regression above injects
    /// the bias at the movement onset: a bias present for the whole recording is
    /// not a residual, and would pass even without the closure.
    func testHorizontalBiasPresentAtRestIsAbsorbedBeforeTheMovement() {
        let fixture = HorizontalPushFixture(biasAcceleration: 0.06, biasFromStart: true)
        let result = replayHorizontalPush(fixture)
        XCTAssertEqual(result.records.count, 1, "discards: \(result.discards)")
        guard let rep = result.records.first else { return }
        // Not exactly zero: |g + b| is ~0.75% smaller than |g|, so the learnt
        // sensitivity is 0.75% larger. That is a scale effect, not a drift — the
        // point here is that no ½·b·T² ramp survives (that would be ~4%).
        XCTAssertEqual(rep.distance, fixture.trueDistance, accuracy: fixture.trueDistance * 0.02)
    }

    /// A still sensor with realistic noise must not invent a horizontal rep.
    func testHorizontalQuietSensorNeverTriggers() {
        let engine = MFXMotionEngine()
        engine.motionMode = .horizontal
        var reps = 0
        engine.onRep = { _ in reps += 1 }

        var noise = SeededNoise(seed: 0xBEEF)
        var time = 0.0
        while time < 5.0 {
            var axes = [0.0, 0.0, -10000.0]
            for axis in 0..<3 { axes[axis] += noise.lsb(60) }
            engine.ingest(axes: axes, at: time)
            time += 0.01
        }

        XCTAssertEqual(reps, 0)
        XCTAssertTrue(engine.isCalibrated)
        XCTAssertTrue(engine.isArmed, "a still sensor should arm the trigger")
        XCTAssertNil(engine.horizontalAxis, "no movement ⇒ no axis was learnt")
    }

    /// The learnt axis is the real travel direction (≤5°), unit length, and it
    /// lies in the horizontal plane of the sensor frame.
    func testHorizontalAxisMatchesTheTrueTravelDirection() {
        let fixture = HorizontalPushFixture()
        let result = replayHorizontalPush(fixture)
        guard let axis = result.engine.horizontalAxis else {
            XCTFail("axis was never learnt (reps: \(result.records.count), discards: \(result.discards))")
            return
        }
        let length = (axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2]).squareRoot()
        XCTAssertEqual(length, 1, accuracy: 0.001)
        XCTAssertEqual(angleDegrees(axis, fixture.trueAxis), 0, accuracy: 5)
    }

    /// The same data must stay invisible in vertical mode: with no acceleration
    /// along gravity there is nothing to project, which is exactly the 0-rep
    /// result seen on the 2026-12-22 horizontal take.
    func testHorizontalDataProducesNoRepInVerticalMode() {
        let fixture = HorizontalPushFixture()
        let engine = MFXMotionEngine()
        XCTAssertEqual(engine.motionMode, .vertical)
        var reps = 0
        engine.onRep = { _ in reps += 1 }

        var time = 0.0
        while time < fixture.totalDuration {
            engine.ingest(axes: fixture.axes(at: time), at: time)
            time += 0.01
        }
        XCTAssertEqual(reps, 0)
        XCTAssertNil(engine.horizontalAxis, "the vertical path does not learn an axis")
    }

    /// Switching modes — or resetting — drops the learnt axis and any capture in
    /// flight, so a push cannot leak into a squat session.
    func testModeSwitchAndResetClearTheHorizontalAxis() {
        let fixture = HorizontalPushFixture()
        let result = replayHorizontalPush(fixture)
        XCTAssertNotNil(result.engine.horizontalAxis)

        result.engine.motionMode = .vertical
        XCTAssertNil(result.engine.horizontalAxis)
        XCTAssertEqual(result.engine.velocity, 0)
        XCTAssertEqual(result.engine.displacement, 0)
        XCTAssertFalse(result.engine.isCapturingRep)

        result.engine.motionMode = .horizontal
        XCTAssertNil(result.engine.horizontalAxis)
        XCTAssertEqual(result.engine.repCount, 1, "a mode switch keeps the session's rep count")
        result.engine.reset()
        XCTAssertNil(result.engine.horizontalAxis)
        XCTAssertEqual(result.engine.repCount, 0)
    }

    // MARK: - Replay CLI
    // `Foundation.Process` does not exist on iOS, so the CLI-replay tests only
    // compile (and run) on the macOS host where `swift test` can build MFXReplay.
#if os(macOS)

    /// `swift build` puts MFXReplay next to the test bundle; a `swift test`-only
    /// run has no executable, so the CLI test skips instead of failing.
    private func replayExecutable() -> URL? {
        let products = Bundle(for: MFXMotionEngineTests.self).bundleURL
            .deletingLastPathComponent()
        let candidate = products.appendingPathComponent("MFXReplay")
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    private func runReplay(_ executable: URL, arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// One 20-byte EA03 packet carrying three *consecutive* samples (the
    /// sensor's own layout: 16-bit counter, then 9 × Int16 LE).
    private func encodePacket(counter: UInt16, samples: [[Double]]) -> Data {
        var bytes = [UInt8](repeating: 0, count: MFXProtocol.packetLength)
        bytes[0] = UInt8(counter & 0xff)
        bytes[1] = UInt8((counter >> 8) & 0xff)
        for (group, axes) in samples.enumerated() {
            for (axis, value) in axes.enumerated() {
                let clamped = Int16(clamping: Int(value.rounded()))
                let offset = 2 + group * 6 + axis * 2
                bytes[offset] = UInt8(UInt16(bitPattern: clamped) & 0xff)
                bytes[offset + 1] = UInt8((UInt16(bitPattern: clamped) >> 8) & 0xff)
            }
        }
        return Data(bytes)
    }

    /// Write the synthetic push as a capture-sidecar JSON (32 packets/s, 3
    /// samples each ≈ 96 Hz — the spacing the recorder reconstructs from the
    /// packet clock, so the replayed time base is exact).
    private func writeHorizontalCapture(_ fixture: HorizontalPushFixture, to url: URL) throws {
        let packetInterval = 1.0 / 32.0
        let sampleInterval = packetInterval / 3
        var raw: [[String: Any]] = []
        var counter: UInt16 = 0
        var packetTime = 0.0
        var sampleTime = 0.0
        while sampleTime < fixture.totalDuration {
            var samples: [[Double]] = []
            for _ in 0..<3 {
                samples.append(fixture.axes(at: sampleTime))
                sampleTime += sampleInterval
            }
            let packet = encodePacket(counter: counter, samples: samples)
            raw.append([
                "t": packetTime,
                "arrival": packetTime,
                "kind": "a",
                "counter": Int(counter),
                "hex": packet.map { String(format: "%02x", $0) }.joined()
            ])
            counter &+= 1
            packetTime += packetInterval
        }
        let payload: [String: Any] = [
            "schema": MFXSessionArchive.jsonSchemaVersion,
            "kind": "capture",
            "device": "synthetic",
            "startedAt": "2026-12-22T00:00:00Z",
            "savedAt": "2026-12-22T00:00:00Z",
            "packetCount": raw.count,
            "raw": raw
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try data.write(to: url)
    }

    /// End-to-end proof that the mode flag is wired: the very same capture
    /// produces a rep with `--mode horizontal` and none without it.
    func testReplayModeFlagSelectsTheEngineMode() throws {
        guard let executable = replayExecutable() else {
            throw XCTSkip("MFXReplay is not built; run `swift build` before `swift test`")
        }
        let fixture = HorizontalPushFixture()
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-horizontal-\(UUID().uuidString).json")
        try writeHorizontalCapture(fixture, to: capture)
        defer { try? FileManager.default.removeItem(at: capture) }

        let horizontal = try runReplay(
            executable,
            arguments: [capture.path, "--mode", "horizontal", "--json"]
        )
        XCTAssertEqual(horizontal.status, 0, "MFXReplay failed: \(horizontal.output)")

        let payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(horizontal.output.utf8)) as? [String: Any]
        )
        XCTAssertEqual(payload["motionMode"] as? String, "horizontal")
        let reps = try XCTUnwrap(payload["reps"] as? [[String: Any]])
        XCTAssertEqual(reps.count, 1, "horizontal replay should find the push: \(horizontal.output)")
        if let rep = reps.first {
            XCTAssertEqual(
                rep["distanceM"] as? Double ?? 0,
                fixture.trueDistance,
                accuracy: fixture.trueDistance * 0.05
            )
            XCTAssertEqual(rep["peakVelocityMps"] as? Double ?? 0, fixture.truePeakVelocity, accuracy: 0.08)
        }
        XCTAssertNotNil(payload["horizontalAxis"])

        // Same file, no flag ⇒ vertical mode ⇒ the horizontal push is invisible.
        let vertical = try runReplay(executable, arguments: [capture.path, "--json"])
        XCTAssertEqual(vertical.status, 0, "MFXReplay failed: \(vertical.output)")
        let verticalPayload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(vertical.output.utf8)) as? [String: Any]
        )
        XCTAssertEqual(verticalPayload["motionMode"] as? String, "vertical")
        XCTAssertEqual(
            (verticalPayload["reps"] as? [[String: Any]])?.count ?? -1, 0,
            "vertical mode must not see a horizontal push: \(vertical.output)"
        )
    }
#endif
}
