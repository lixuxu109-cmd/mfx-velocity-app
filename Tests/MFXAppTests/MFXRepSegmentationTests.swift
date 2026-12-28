import XCTest
@testable import MFXCore

/// Rep-segmentation semantics on analytic half-sine squat profiles:
///
/// * continuous sets (no pause between reps) split at the top turnaround,
/// * concentric-first (deadlift-style) reps are opt-in,
/// * mean propulsive velocity (MPV) removes the braking part of the concentric.
///
/// The synthetic profile is a half-sine velocity for each limb
/// (`a = v_peak·π/T · cos(πt/T)`), so the true distance is exactly the depth
/// and the true mean velocity is `depth / ascent`. The acceleration peaks are
/// chosen around `g = 9.80665` to cover both the no-braking (MPV == MCV) and
/// the braking (`a_lin < −g`, MPV > MCV) cases.
final class MFXRepSegmentationTests: XCTestCase {

    private let gravityLSB: Double = 10000
    private var sensitivity: Double { 9.80665 / gravityLSB }

    // MARK: - Synthetic profiles

    private func makeEngine(continuous: Bool = true, concentricFirst: Bool = false) -> MFXMotionEngine {
        let engine = MFXMotionEngine()
        engine.continuousRepsEnabled = continuous
        engine.concentricFirstAllowed = concentricFirst
        return engine
    }

    private func feed(_ engine: MFXMotionEngine, vertical: Double, at time: Double) {
        engine.ingest(MFXProtocol.AccelerometerPacket(
            counter: 0, x: 0, y: 0, z: gravityLSB + vertical / sensitivity
        ), at: time)
    }

    /// `reps` consecutive down-up squats (half-sine velocity per limb) with an
    /// optional pause after each one, then a quiet tail so the last rep settles.
    private func feedCycles(
        into engine: MFXMotionEngine,
        reps: Int,
        depth: Double,
        descent: Double,
        ascent: Double,
        pause: Double = 0,
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        let cycle = descent + ascent
        let vd = depth * Double.pi / (2 * descent)
        let va = depth * Double.pi / (2 * ascent)
        let total = lead + Double(reps) * cycle + Double(reps - 1) * pause + tail
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            for rep in 0..<reps {
                let start = lead + Double(rep) * (cycle + pause)
                if time >= start, time < start + descent {
                    let u = time - start
                    acceleration = -vd * Double.pi / descent * cos(Double.pi * u / descent)
                } else if time >= start + descent, time < start + cycle {
                    let u = time - start - descent
                    acceleration = va * Double.pi / ascent * cos(Double.pi * u / ascent)
                }
            }
            feed(engine, vertical: acceleration, at: time)
            time += dt
        }
    }

    /// Down-up cycles with per-cycle shape, for mixed streams (e.g. tiny
    /// handling wobble followed by real reps).
    private func feedCycles(
        into engine: MFXMotionEngine,
        sequence: [(depth: Double, descent: Double, ascent: Double, pause: Double)],
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        var starts: [(t: Double, depth: Double, descent: Double, ascent: Double)] = []
        var cursor = lead
        for item in sequence {
            starts.append((cursor, item.depth, item.descent, item.ascent))
            cursor += item.descent + item.ascent + item.pause
        }
        let total = cursor + tail
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            for cycle in starts {
                if time >= cycle.t, time < cycle.t + cycle.descent {
                    let u = time - cycle.t
                    let vd = cycle.depth * Double.pi / (2 * cycle.descent)
                    acceleration = -vd * Double.pi / cycle.descent * cos(Double.pi * u / cycle.descent)
                } else if time >= cycle.t + cycle.descent, time < cycle.t + cycle.descent + cycle.ascent {
                    let u = time - cycle.t - cycle.descent
                    let va = cycle.depth * Double.pi / (2 * cycle.ascent)
                    acceleration = va * Double.pi / cycle.ascent * cos(Double.pi * u / cycle.ascent)
                }
            }
            feed(engine, vertical: acceleration, at: time)
            time += dt
        }
    }

    /// A concentric-first movement: an ascent from rest (bottom → top) followed
    /// by a descent back down, then quiet. No descent before the drive.
    private func feedAscentFirst(
        into engine: MFXMotionEngine,
        depth: Double,
        ascent: Double = 0.5,
        descent: Double = 0.5,
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        let va = depth * Double.pi / (2 * ascent)
        let vd = depth * Double.pi / (2 * descent)
        let total = lead + ascent + descent + tail
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            if time >= lead, time < lead + ascent {
                let u = time - lead
                acceleration = va * Double.pi / ascent * cos(Double.pi * u / ascent)
            } else if time >= lead + ascent, time < lead + ascent + descent {
                let u = time - lead - ascent
                acceleration = -vd * Double.pi / descent * cos(Double.pi * u / descent)
            }
            feed(engine, vertical: acceleration, at: time)
            time += dt
        }
    }

    /// A continuous deadlift-style set: `reps` ascent/descent pairs starting
    /// with the concentric ascent (no descent before the first drive).
    private func feedAscentFirstCycles(
        into engine: MFXMotionEngine,
        reps: Int,
        depth: Double,
        ascent: Double = 0.5,
        descent: Double = 0.5,
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        let va = depth * Double.pi / (2 * ascent)
        let vd = depth * Double.pi / (2 * descent)
        let cycle = ascent + descent
        let total = lead + Double(reps) * cycle + tail
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            for rep in 0..<reps {
                let start = lead + Double(rep) * cycle
                if time >= start, time < start + ascent {
                    let u = time - start
                    acceleration = va * Double.pi / ascent * cos(Double.pi * u / ascent)
                } else if time >= start + ascent, time < start + cycle {
                    let u = time - start - ascent
                    acceleration = -vd * Double.pi / descent * cos(Double.pi * u / descent)
                }
            }
            feed(engine, vertical: acceleration, at: time)
            time += dt
        }
    }

    /// A continuous set with a small positive acceleration bias during motion
    /// and a short quiet plateau at each top. The bias leaves integrated
    /// velocity positive at the top (as bar roll does on a real deadlift set),
    /// so the legacy negative-velocity rollover cannot fire; only a quiet top
    /// after deceleration can close the rep.
    private func feedDriftingCycles(
        into engine: MFXMotionEngine,
        reps: Int,
        depth: Double = 0.45,
        descent: Double = 0.5,
        ascent: Double = 0.5,
        drift: Double = 0.35,
        topPause: Double = 0.35,
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        let vd = depth * Double.pi / (2 * descent)
        let va = depth * Double.pi / (2 * ascent)
        let cycle = descent + ascent + topPause
        let total = lead + Double(reps) * cycle + tail
        let dt = 1.0 / rate
        var time = 0.0
        while time < total {
            var acceleration = 0.0
            for rep in 0..<reps {
                let start = lead + Double(rep) * cycle
                if time >= start, time < start + descent {
                    let u = time - start
                    acceleration = -vd * Double.pi / descent
                        * cos(Double.pi * u / descent) + drift
                } else if time >= start + descent, time < start + descent + ascent {
                    let u = time - start - descent
                    acceleration = va * Double.pi / ascent
                        * cos(Double.pi * u / ascent) + drift
                }
            }
            feed(engine, vertical: acceleration, at: time)
            time += dt
        }
    }

    /// One down-up squat with the sensor rotated 90° (gravity and movement
    /// along x instead of z), starting at `startTime` on the device clock.
    private func feedRotatedCycle(
        into engine: MFXMotionEngine,
        startTime: Double,
        depth: Double,
        descent: Double = 0.5,
        ascent: Double = 0.5,
        lead: Double = 2.5,
        tail: Double = 1.6,
        rate: Double = 33
    ) {
        let vd = depth * Double.pi / (2 * descent)
        let va = depth * Double.pi / (2 * ascent)
        let total = lead + descent + ascent + tail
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
            engine.ingest(
                axes: [gravityLSB + acceleration / sensitivity, 0, 0],
                at: startTime + time
            )
            time += dt
        }
    }

    // MARK: - Helpers

    private func run(
        _ engine: MFXMotionEngine,
        _ feedStream: (MFXMotionEngine) -> Void
    ) -> (records: [MFXRepRecord], discards: [MFXRepDiscardReason]) {
        var records: [MFXRepRecord] = []
        var discards: [MFXRepDiscardReason] = []
        engine.onRep = { records.append($0) }
        engine.onDiscard = { discards.append($0) }
        feedStream(engine)
        return (records, discards)
    }

    /// Recompute the concentric (bottom → summit) window of a *squat-style*
    /// record from its published waveform, using the same detrend / biggest-rise
    /// / first-peak rules as the engine. Used to assert the MPV phase against
    /// the same ascent that defines MCV.
    private func ascentWindow(of record: MFXRepRecord)
        -> (bottom: Int, summit: Int, time: Double, distance: Double, detrended: [Double])
    {
        let wave = record.waveform
        let count = wave.count
        var positions = [Double](repeating: 0, count: count)
        for index in 1..<count {
            let step = max(0.002, wave[index].timeOffset - wave[index - 1].timeOffset)
            positions[index] = positions[index - 1]
                + 0.5 * (wave[index - 1].velocity + wave[index].velocity) * step
        }
        let span = Double(max(count - 1, 1))
        let first = positions[0]
        let last = positions[count - 1]
        let detrended = positions.enumerated().map { index, value in
            value - (first + (last - first) * Double(index) / span)
        }
        var valley = 0
        var bottom = 0
        var summit = 0
        var bestRise = 0.0
        for index in 1..<count {
            if detrended[index] < detrended[valley] { valley = index }
            guard valley < index else { continue }
            let rise = detrended[index] - detrended[valley]
            if rise > bestRise { bestRise = rise; bottom = valley; summit = index }
        }
        if summit <= bottom { bottom = 0; summit = count - 1 }
        if summit - bottom > 3, bestRise > 0 {
            let threshold = bestRise * 0.8
            for index in (bottom + 1)...(summit - 1) {
                let localMax = detrended[index] >= detrended[index - 1]
                    && detrended[index] >= detrended[index + 1]
                if localMax, detrended[index] - detrended[bottom] >= threshold {
                    summit = index
                    break
                }
            }
        }
        return (
            bottom,
            summit,
            wave[summit].timeOffset - wave[bottom].timeOffset,
            detrended[summit] - detrended[bottom],
            detrended
        )
    }

    private func hasMergedCycles(_ discards: [MFXRepDiscardReason]) -> Int? {
        for reason in discards {
            if case .mergedCycles(let cycles) = reason { return cycles }
        }
        return nil
    }

    // MARK: - Defaults

    func testNewSwitchesAndTheirDefaults() {
        let engine = MFXMotionEngine()
        XCTAssertFalse(engine.continuousRepsEnabled, "continuous sets are opt-in after the 12-15b regression")
        XCTAssertFalse(engine.concentricFirstAllowed, "upward-only reps stay opt-in")
        XCTAssertEqual(engine.rolloverConfirmTime, 0.10, accuracy: 1e-9)
        XCTAssertEqual(engine.rolloverMinimumDistance, 0.30, accuracy: 1e-9)
        XCTAssertEqual(engine.rolloverQuietTopTime, 0.20, accuracy: 1e-9)
        XCTAssertEqual(engine.rolloverQuietTopVelocityFraction, 0.7, accuracy: 1e-9)
        XCTAssertEqual(engine.motionMode, .vertical)
    }

    /// A descent→small-rise fragment (rack/unrack, bar adjustment) must not be
    /// a rep: peak drive below the 0.3 m/s cycle gate means there was no real
    /// concentric drive. Real 12-28 data had such a 0.209 m / 0.29 m/s rep.
    func testFragmentWithoutCompleteDriveCycleIsRejected() {
        let engine = makeEngine(continuous: false)
        let result = run(engine) { engine in
            // v_peak = depth·π/(2T) = 0.283 m/s < mergeVelocityGate (0.3);
            // distance = 0.09 m still passes minimumDistance (0.08).
            feedCycles(into: engine, reps: 1, depth: 0.09, descent: 0.5, ascent: 0.5)
        }
        XCTAssertTrue(result.records.isEmpty, "a 0.09 m / 0.28 m/s fragment is not a rep")
        XCTAssertTrue(result.discards.contains(.noCompleteCycle), "discards: \(result.discards)")
    }

    // MARK: - Continuous sets

    func testFiveContinuousSquatsBecomeFiveReps() {
        let engine = makeEngine()
        let depth = 0.45
        let result = run(engine) { engine in
            feedCycles(into: engine, reps: 5, depth: depth, descent: 0.5, ascent: 0.5)
        }

        XCTAssertEqual(result.records.count, 5, "discards: \(result.discards)")
        XCTAssertEqual(result.records.map(\.index), [1, 2, 3, 4, 5])
        XCTAssertTrue(result.discards.isEmpty)

        for record in result.records {
            XCTAssertEqual(record.distance, depth, accuracy: depth * 0.02)
            XCTAssertGreaterThan(record.peakVelocity, record.meanVelocity)
            // No individual rep may be allowed to swallow its neighbour.
            XCTAssertLessThan(record.duration, 1.2)
            XCTAssertEqual(record.descentDriveCycles, 1)
            XCTAssertFalse(record.concentricFirst, "a squat window starts with a descent")
            // a_peak = depth·π²/(2·T²) = 8.9 m/s² < g: no braking, so MPV == MCV.
            XCTAssertEqual(record.meanPropulsiveVelocity, record.meanVelocity, accuracy: 1e-9)
        }
    }

    /// 12-15b regression: continuous rollover sliced setup/unracking wobble
    /// (0.139–0.230 m in the real file) into false reps because it passed the
    /// legacy 0.08 m floor. Rollover-emitted tiny fragments must be rejected
    /// as `.tooSmall` while the real reps that follow are still produced.
    func testContinuousRolloverRejectsTinySetupWobbleAndKeepsLaterReps() {
        let engine = makeEngine()
        let wobble = 0.15
        let depth = 0.45
        var sequence: [(depth: Double, descent: Double, ascent: Double, pause: Double)] =
            Array(repeating: (depth: wobble, descent: 0.25, ascent: 0.25, pause: 0),
                  count: 3)
        // Leaving a pause after the last wobble closes that segment through the
        // settle path (still rollover-opened); the real reps that follow start
        // cleanly from the newly armed idle state.
        sequence[2].pause = 1.5
        sequence.append((depth: depth, descent: 0.5, ascent: 0.5, pause: 0))
        sequence.append((depth: depth, descent: 0.5, ascent: 0.5, pause: 0))

        let result = run(engine) { engine in
            feedCycles(into: engine, sequence: sequence)
        }

        XCTAssertEqual(result.records.count, 2, "discards: \(result.discards)")
        XCTAssertEqual(result.records.map(\.index), [1, 2])
        for record in result.records {
            XCTAssertEqual(record.distance, depth, accuracy: depth * 0.02)
            XCTAssertFalse(record.concentricFirst)
            XCTAssertEqual(record.descentDriveCycles, 1)
            XCTAssertLessThan(record.duration, 1.5)
        }
        XCTAssertEqual(result.discards.count, 3, "discards: \(result.discards)")
        for reason in result.discards {
            guard case .tooSmall(let distance, _) = reason else {
                XCTFail("unexpected discard for a setup fragment: \(reason)")
                continue
            }
            XCTAssertLessThan(distance, engine.rolloverMinimumDistance)
        }
    }

    func testContinuousSquatsAreStillMergedAndDiscardedWithRolloverOff() {
        let engine = makeEngine(continuous: false)
        let result = run(engine) { engine in
            feedCycles(into: engine, reps: 5, depth: 0.45, descent: 0.5, ascent: 0.5)
        }

        XCTAssertTrue(result.records.isEmpty, "old settle-gated path must not split a continuous set")
        XCTAssertEqual(hasMergedCycles(result.discards), 5)
    }

    func testFivePausedSquatsStillProduceFiveReps() {
        let engine = makeEngine()
        let depth = 0.45
        let result = run(engine) { engine in
            // 1.3 s pause: longer than settleQuietTime (1.2 s) — the legacy
            // quiet-separated path, not the rollover, must close each rep.
            feedCycles(into: engine, reps: 5, depth: depth, descent: 0.5, ascent: 0.5, pause: 1.3)
        }

        XCTAssertEqual(result.records.count, 5, "discards: \(result.discards)")
        XCTAssertTrue(result.discards.isEmpty)
        for record in result.records {
            XCTAssertEqual(record.distance, depth, accuracy: depth * 0.02)
            XCTAssertFalse(record.concentricFirst)
            XCTAssertEqual(record.descentDriveCycles, 1)
        }
    }

    /// A single paused squat must not leave a phantom second capture behind
    /// just because the integration's smoothing tail nudges the velocity a
    /// little below zero at the top.
    func testSinglePausedSquatLeavesNoExtraDiscard() {
        let engine = makeEngine()
        let result = run(engine) { engine in
            // depth 0.70 / ascent 0.60: a_peak ≈ 9.59 m/s², just under g. The
            // 25–33 Hz smoothing leaves velocity ~ −0.11 m/s after the top.
            feedCycles(into: engine, reps: 1, depth: 0.70, descent: 0.60, ascent: 0.60)
        }

        XCTAssertEqual(result.records.count, 1)
        XCTAssertEqual(result.records.first?.distance ?? 0, 0.70, accuracy: 0.02)
        XCTAssertTrue(
            result.discards.isEmpty,
            "a settled single squat must not create a phantom rollover candidate: \(result.discards)"
        )
    }

    // MARK: - Concentric-first (deadlift-style)

    func testAscentOnlyMovementIsNotARepByDefault() {
        let engine = makeEngine()
        XCTAssertFalse(engine.concentricFirstAllowed)
        let result = run(engine) { engine in
            feedAscentFirst(into: engine, depth: 0.45)
        }
        XCTAssertTrue(result.records.isEmpty, "default stays descent-first: \(result.discards)")
    }

    func testConcentricFirstAllowedMakesAnAscentOnlyMovementOneRep() {
        let engine = makeEngine(concentricFirst: true)
        let depth = 0.45
        let result = run(engine) { engine in
            feedAscentFirst(into: engine, depth: depth, ascent: 0.5, descent: 0.5)
        }

        XCTAssertEqual(result.records.count, 1, "discards: \(result.discards)")
        guard let record = result.records.first else { return }
        XCTAssertTrue(record.concentricFirst, "window began with the ascent, no descent before the drive")
        XCTAssertEqual(record.distance, depth, accuracy: depth * 0.02)
        XCTAssertEqual(record.meanVelocity, depth / 0.5, accuracy: 0.05)
        XCTAssertEqual(record.descentDriveCycles, 0, "there is no descent→drive cycle in an ascent-only window")
        XCTAssertGreaterThan(record.peakVelocity, record.meanVelocity)
        // The window starts at the last quiet sample (bottom); no descent is
        // trimmed away, so the concentric phase is the bottom → top rise.
        XCTAssertEqual(record.waveform.first?.velocity ?? -1, 0, accuracy: 0.001)
    }

    func testConcentricFirstAllowedLeavesANormalSquatDescentFirst() {
        let engine = makeEngine(concentricFirst: true)
        let result = run(engine) { engine in
            feedCycles(into: engine, reps: 1, depth: 0.45, descent: 0.5, ascent: 0.5)
        }
        XCTAssertEqual(result.records.count, 1, "discards: \(result.discards)")
        XCTAssertEqual(result.records.first?.concentricFirst, false,
                       "a squat has a descent inside its window, so it is not concentric-first")
    }

    /// A continuous deadlift set: the first rep is the floor-to-top ascent
    /// (concentric-first), then each further rep is the descent/ascent pair
    /// opened at the previous top. All reps measure the same amplitude.
    func testContinuousDeadliftSetKeepsConcentricFirstOnlyForTheFirstRep() {
        let engine = makeEngine(continuous: true, concentricFirst: true)
        let depth = 0.45
        let result = run(engine) { engine in
            feedAscentFirstCycles(into: engine, reps: 3, depth: depth, ascent: 0.5, descent: 0.5)
        }

        XCTAssertEqual(result.records.count, 3, "discards: \(result.discards)")
        XCTAssertEqual(result.records.map(\.index), [1, 2, 3])
        XCTAssertEqual(result.records.map(\.concentricFirst), [true, false, false])
        XCTAssertEqual(result.records.map(\.descentDriveCycles), [0, 1, 1])
        for record in result.records {
            XCTAssertEqual(record.distance, depth, accuracy: depth * 0.02)
        }
        let amplitudes = result.records.map(\.distance)
        if let minimum = amplitudes.min(), let maximum = amplitudes.max() {
            XCTAssertLessThan(maximum - minimum, depth * 0.05,
                              "amplitudes should be consistent: \(amplitudes)")
        }
    }

    /// 2026-12-28 16:13 real deadlift set: bar roll leaves a positive velocity
    /// offset at each top, so the negative-velocity rollover never fires. A
    /// quiet plateau at the top after the ascent has decelerated must still
    /// split every rep.
    func testContinuousSetWithPositiveVelocityOffsetCutsAtQuietTop() {
        let engine = makeEngine(continuous: true)
        let depth = 0.45
        let result = run(engine) { engine in
            feedDriftingCycles(into: engine, reps: 4, depth: depth)
        }

        XCTAssertEqual(result.records.count, 4, "discards: \(result.discards)")
        XCTAssertEqual(result.records.map(\.index), [1, 2, 3, 4])
        for record in result.records {
            // The injected bias also shifts the measured rise slightly; this
            // test locks segmentation, not accuracy of a drift-free waveform.
            XCTAssertEqual(record.distance, depth, accuracy: depth * 0.20)
            XCTAssertGreaterThan(record.distance, engine.rolloverMinimumDistance)
            XCTAssertFalse(record.concentricFirst)
            XCTAssertEqual(record.descentDriveCycles, 1)
            XCTAssertLessThan(record.duration, 1.5)
        }
    }

    // MARK: - Stream resume after a wall-clock gap

    /// 2026-12-28 deadlift capture: the phone archive resumed after a 537 s
    /// wall-clock gap while the device packet clock had advanced only ~0.06 s
    /// and the sensor had been re-oriented. `resumeAfterStreamGap()` must
    /// forget the stale gravity/calibration/capture state so the new
    /// orientation is learnt fresh, while preserving rep numbering and config.
    func testResumeAfterStreamGapRelearnsGravityAndContinuesRepIndices() {
        // Control: without resume, the stale z-up gravity cannot detect an
        // x-axis rep after the phone-side gap (this is the real failure).
        let stale = makeEngine(continuous: false, concentricFirst: true)
        var staleRecords: [MFXRepRecord] = []
        stale.onRep = { staleRecords.append($0) }
        feedCycles(into: stale, reps: 1, depth: 0.45, descent: 0.5, ascent: 0.5)
        XCTAssertEqual(staleRecords.count, 1)
        feedRotatedCycle(into: stale, startTime: 600, depth: 0.45)
        XCTAssertEqual(staleRecords.count, 1,
                       "without resume the stale z-up gravity cannot see the x-axis rep")

        let engine = makeEngine(continuous: false, concentricFirst: true)
        var records: [MFXRepRecord] = []
        engine.onRep = { records.append($0) }
        // Old orientation: sensor z-up, one ordinary squat (index 1).
        feedCycles(into: engine, reps: 1, depth: 0.45, descent: 0.5, ascent: 0.5)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.index, 1)
        XCTAssertTrue(engine.isCalibrated)

        engine.resumeAfterStreamGap()
        XCTAssertFalse(engine.isCalibrated, "gravity/calibration must be re-learnt")
        XCTAssertFalse(engine.isArmed)
        XCTAssertEqual(engine.repCount, 1, "rep numbering must survive the gap")
        XCTAssertFalse(engine.continuousRepsEnabled)
        XCTAssertTrue(engine.concentricFirstAllowed)
        XCTAssertEqual(engine.rolloverMinimumDistance, 0.30, accuracy: 1e-9)

        // Nine minutes later on the wall clock, with the sensor rotated 90°
        // (gravity and movement now along x); the packet timestamp is far
        // ahead of the previous sample as well.
        feedRotatedCycle(into: engine, startTime: 600, depth: 0.45)
        XCTAssertEqual(records.count, 2, "a rep in the new orientation should be detected")
        guard records.count == 2 else { return }
        XCTAssertEqual(records[1].index, 2, "rep indices continue across the resumed stream")
        XCTAssertEqual(records[1].distance, 0.45, accuracy: 0.45 * 0.02)
        XCTAssertTrue(engine.isCalibrated)
        XCTAssertEqual(engine.repCount, 2)
    }

    // MARK: - MPV

    func testMPVEqualsMCVWhenThereIsNoBrakingPhase() {
        let engine = makeEngine()
        let result = run(engine) { engine in
            feedCycles(into: engine, reps: 1, depth: 0.70, descent: 0.60, ascent: 0.60)
        }
        guard let record = result.records.first else {
            XCTFail("no rep: \(result.discards)")
            return
        }
        // a_peak = 0.70·π²/(2·0.60²) = 9.59 m/s²: never below −g.
        let minimumAcceleration = record.waveform.map(\.acceleration).min() ?? 0
        XCTAssertGreaterThan(minimumAcceleration, -engine.gravityConstant)

        let ascent = ascentWindow(of: record)
        XCTAssertEqual(record.meanPropulsiveVelocity, record.meanVelocity, accuracy: 1e-9)
        XCTAssertEqual(record.propulsiveTime, ascent.time, accuracy: 1e-9)
        XCTAssertGreaterThan(record.propulsiveTime, 0)
    }

    func testMPVExcludesTheBrakingPhaseWhenAccelerationDropsBelowGravity() {
        let engine = makeEngine()
        // Faster concentric: a_peak = 0.70·π²/(2·0.40²) = 21.6 m/s² > g, so the
        // latter part of the ascent (a_lin < −g) is braking and is excluded.
        let result = run(engine) { engine in
            feedCycles(into: engine, reps: 1, depth: 0.70, descent: 0.60, ascent: 0.40)
        }
        guard let record = result.records.first else {
            XCTFail("no rep: \(result.discards)")
            return
        }
        let wave = record.waveform
        let ascent = ascentWindow(of: record)
        let minimumAcceleration = wave.map(\.acceleration).min() ?? 0
        XCTAssertLessThan(minimumAcceleration, -engine.gravityConstant,
                          "the profile must actually enter braking (a_lin < −g)")

        // The propulsive phase ends at the first sample with a_lin < −g inside
        // the concentric window, and the time/distance are that prefix.
        guard let braking = (ascent.bottom...ascent.summit).first(where: {
            wave[$0].acceleration < -engine.gravityConstant
        }) else {
            XCTFail("no braking sample inside the ascent")
            return
        }
        XCTAssertGreaterThan(braking, ascent.bottom)
        XCTAssertEqual(
            record.propulsiveTime,
            wave[braking].timeOffset - wave[ascent.bottom].timeOffset,
            accuracy: 1e-9
        )
        XCTAssertLessThan(record.propulsiveTime, ascent.time)
        XCTAssertGreaterThan(record.propulsiveTime, 0)

        let expectedMPV = (ascent.detrended[braking] - ascent.detrended[ascent.bottom])
            / record.propulsiveTime
        XCTAssertEqual(record.meanPropulsiveVelocity, expectedMPV, accuracy: 1e-9)

        // The propulsive phase is the faster prefix, so removing the braking
        // tail raises the mean above MCV (but it can never exceed the peak).
        XCTAssertGreaterThan(record.meanPropulsiveVelocity, record.meanVelocity)
        XCTAssertLessThanOrEqual(record.meanPropulsiveVelocity, record.peakVelocity)
        XCTAssertGreaterThan(record.meanPropulsiveVelocity, 0)
    }

    // MARK: - Horizontal contract

    /// Horizontal mode fills the new fields with the documented constants and
    /// leaves the measured values untouched.
    func testHorizontalRepFillsMPVFieldsWithoutChangingItsAlgorithm() {
        let engine = MFXMotionEngine()
        engine.motionMode = .horizontal
        var records: [MFXRepRecord] = []
        engine.onRep = { records.append($0) }

        // Same analytic sled push the horizontal tests use, at 100 Hz.
        let gravity: Double = 10000
        let sens = 9.80665 / gravity
        let accel = 1.25
        let phase = 0.4
        var time = 0.0
        while time < 2.6 + 3 * phase + 2.4 {
            var a = 0.0
            if time >= 2.6, time < 2.6 + phase { a = accel }
            if time >= 2.6 + 2 * phase, time < 2.6 + 3 * phase { a = -accel }
            engine.ingest(axes: [a / sens, 0, -gravity], at: time)
            time += 0.01
        }
        guard let record = records.first else {
            XCTFail("no horizontal rep")
            return
        }
        XCTAssertEqual(record.meanPropulsiveVelocity, abs(record.meanVelocity), accuracy: 1e-12)
        XCTAssertEqual(record.propulsiveTime, record.duration, accuracy: 1e-12)
        XCTAssertFalse(record.concentricFirst)
    }
}
