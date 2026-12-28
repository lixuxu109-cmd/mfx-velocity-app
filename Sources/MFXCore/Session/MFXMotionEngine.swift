import Foundation

/// One sample of a rep's waveform, kept for the post-session review screen.
public struct MFXRepSample: Equatable, Sendable, Identifiable {
    public let id: Int
    /// Seconds since the start of the detection window (first sample = 0).
    public let timeOffset: TimeInterval
    /// Bar velocity in m/s (signed: + concentric/up, − eccentric/down).
    public let velocity: Double
    /// Linear acceleration in m/s².
    public let acceleration: Double

    public init(id: Int, timeOffset: TimeInterval, velocity: Double, acceleration: Double) {
        self.id = id
        self.timeOffset = timeOffset
        self.velocity = velocity
        self.acceleration = acceleration
    }
}

/// One completed rep, as measured by `MFXMotionEngine`.
///
/// Times are relative to the engine's time base (the caller feeds sample
/// timestamps in seconds; the recorder maps them onto wall-clock dates).
public struct MFXRepRecord: Equatable, Sendable, Identifiable {
    public let index: Int
    /// Start of the movement window (the last quiet sample before motion).
    public let startTime: TimeInterval
    /// End of the movement (the last sample above the rest band).
    public let endTime: TimeInterval
    /// Mean concentric velocity in m/s: ascent distance / ascent time.
    public let meanVelocity: Double
    /// Range of motion in metres: the bar's travel from the bottom to the top
    /// of the concentric phase.
    public let distance: Double
    /// Peak concentric velocity in m/s.
    public let peakVelocity: Double
    /// Packets that contributed to the rep window.
    public let sampleCount: Int
    /// Velocity/acceleration trace of the rep (oldest first), for the review UI.
    public let waveform: [MFXRepSample]
    /// Descent→drive cycles found inside the window. 1 = a single rep;
    /// 2 or more would have been discarded as merged, so a kept rep should be 1.
    public let descentDriveCycles: Int
    /// Sign of the net displacement along the measurement axis: `+1` or `-1`.
    /// Vertical mode always reports `+1` (the rep is one eccentric→concentric
    /// cycle, its ROM is by definition positive). Horizontal mode reports the
    /// sign of `x_end − x_start` along the learned travel axis, so a UI can
    /// tell a forward push from a backward one.
    public let direction: Double
    /// Mean propulsive velocity (m/s) of the concentric phase — the average
    /// from the start of the concentric to the end of the propulsive phase
    /// (where linear acceleration drops below −g, i.e. braking starts).
    /// Equals `meanVelocity` when no braking phase is detected, in horizontal
    /// mode, or for concentric-first reps whose propulsive phase ends the
    /// ascent. See docs/METRIC-CONTRACT.md.
    public let meanPropulsiveVelocity: Double
    /// Duration of the propulsive phase, seconds (0 when not computed).
    public let propulsiveTime: Double
    /// True when the measurement window began with an ascent — the rep had no
    /// descent before the drive (deadlift from the floor, first rep only on
    /// squat-style lifts). Only produced when `concentricFirstAllowed`.
    public let concentricFirst: Bool

    public var id: Int { index }
    public var duration: TimeInterval { max(0, endTime - startTime) }

    public init(
        index: Int,
        startTime: TimeInterval,
        endTime: TimeInterval,
        meanVelocity: Double,
        distance: Double,
        peakVelocity: Double,
        sampleCount: Int,
        waveform: [MFXRepSample] = [],
        descentDriveCycles: Int = 1,
        direction: Double = 1,
        meanPropulsiveVelocity: Double? = nil,
        propulsiveTime: Double = 0,
        concentricFirst: Bool = false
    ) {
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.meanVelocity = meanVelocity
        self.distance = distance
        self.peakVelocity = peakVelocity
        self.sampleCount = sampleCount
        self.waveform = waveform
        self.descentDriveCycles = descentDriveCycles
        self.direction = direction
        self.meanPropulsiveVelocity = meanPropulsiveVelocity ?? meanVelocity
        self.propulsiveTime = propulsiveTime
        self.concentricFirst = concentricFirst
    }
}

/// Which axis the engine integrates along.
///
/// * `.vertical` — project the linear acceleration onto gravity (`up = g/|g|`).
///   Squat / press / overhead. This is the behaviour every earlier build had,
///   and it stays bit-for-bit identical in this mode.
/// * `.horizontal` — v1 of horizontal pushing (sled push, prowler, turf push).
///   The sensor is mounted rigidly on the sled and does **not** rotate with the
///   wheels, so the travel axis is learnt per movement from the push's own
///   impulse and the integration runs along it. Yaw of the sensor about the
///   vertical is irrelevant (the axis is horizontal by construction), and a
///   pitched sensor is handled because `up` still comes from gravity.
///
/// v1 deliberately does **not** cover: reversing moves (rower: out and back —
/// the return trip would merge into one window; `reversalSplit` is the hook for
/// v1.1), and a sensor that spins about a horizontal axis (a rolling bar): the
/// attitude is treated as fixed within a movement, so a rotating sensor makes
/// the travel axis swing and the projection meaningless (the 2026-12-22 T01
/// take: 3.3 rad/s roll, gravity swept 170°). See `docs/MFX-PROTOCOL.md` §4.
public enum MFXMotionMode: String, Codable, Equatable, Sendable {
    /// Squat / press: integrate along gravity. Default, unchanged behaviour.
    case vertical
    /// Sled push: integrate along a per-movement learnt horizontal axis.
    case horizontal
}

/// Why a detected movement was thrown away instead of being reported as a rep.
public enum MFXRepDiscardReason: Equatable, Sendable {
    /// The movement lasted longer than a rep plausibly can (handling the
    /// sensor, walking around, a connection bump).
    case tooLong(duration: TimeInterval)
    /// Too few packets to integrate.
    case tooFewSamples(Int)
    /// Two or more descent→drive cycles inside one detection window: two reps
    /// merged because the rest between them was shorter than the settle gate.
    case mergedCycles(Int)
    /// The detected movement was too small to be a rep (sensor handling, a
    /// nudge, or a twitch): less travel / lower peak than the acceptance gate.
    case tooSmall(distance: Double, peak: Double)
    /// A descent happened, but the drive never reached the rep gate: no
    /// complete descent→ascent cycle. Seen on real 12-28 data: lifting the bar
    /// off the rack (descent −0.48 m/s, rise only +0.29 m/s, 0.21 m) passed
    /// the old amplitude/peak gates and was counted as a rep. The 12-25 set
    /// also had two such non-cycle fragments (0.56 m and 0.14 m) that this
    /// filter removes, leaving exactly the 5 real squats.
    case noCompleteCycle

    public var message: String {
        switch self {
        case .tooLong(let duration):
            return String(format: "时长 %.1f s 过长，按非动作丢弃", duration)
        case .tooFewSamples(let count):
            return "样本过少（\(count) 包），按噪声丢弃"
        case .mergedCycles(let cycles):
            return "记录内含 \(cycles) 次下降→上升，判为两次动作被合并，丢弃"
        case .tooSmall(let distance, let peak):
            return String(format: "幅度 %.3f m / 峰值 %.2f m/s 低于动作门限，按碰撞丢弃", distance, peak)
        case .noCompleteCycle:
            return "没有完整的下降→上升循环（驱动峰值未过 0.3 m/s 门），按非完整动作丢弃"
        }
    }
}

/// Turns the accelerometer stream into bar velocity, displacement and reps.
///
/// Physics:
///
/// 1. **Gravity tracking** — an EMA of the raw acceleration gives the gravity
///    vector ("up" in the sensor frame: an accelerometer at rest reads the
///    reaction to gravity). It follows the sensor while the bar is at rest.
/// 2. **Projection** — linear acceleration = (raw − gravity), projected onto
///    the gravity direction. Positive = up = concentric. The scale is taken
///    from `1 g / |gravity|` LSB (the device reports |g| in its own units),
///    which also absorbs the unit-to-unit sensitivity difference.
/// 3. **Frozen movement snapshot** — when a movement starts, gravity, scale
///    and resting bias are frozen for the whole movement; the live trackers
///    keep running only for the settle detector. Letting the reference follow
///    a slow lift's constant-velocity coast tilted the projection and lost
///    ~8–14% of the ascent.
/// 4. **Motion-onset window** — the rep window starts at the last quiet sample
///    before the bar leaves the rest band. The old trigger on the smoothed
///    acceleration fired ~0.1 s late and lost the initial velocity (the bar is
///    already moving ~0.4 m/s by then). A rep requires a descent first
///    (eccentric → concentric); an upward-only movement is not a rep.
/// 5. **Integration** — trapezoid at the packet rate; light smoothing (10 ms)
///    and a resting-bias estimate (frozen during the movement). A high-pass
///    was tried and rejected: it took ~12% off a 1.2 s squat.
/// 6. **Settlement** — the rep closes after the bar has been quiet for a
///    while; the measurement window is trimmed at the last moving sample, so
///    the quiet tail cannot contribute bias. The position is detrended between
///    the rest endpoints; the concentric phase is the biggest rise of the
///    position curve (bottom → top). Mean velocity = ascent distance / ascent
///    time; ROM = that ascent distance; peak = max velocity in the ascent.
///
/// Analytic ground-truth tests (half-sine squat profiles) recover distance,
/// mean and peak within ~2%, including a slow lift whose acceleration stays
/// below the old 0.3 g trigger.
///
/// All callers feed `ingest(packet:at:)`; the engine publishes live values for
/// the UI and hands finished reps to `onRep`.
public final class MFXMotionEngine {

    /// Semantic version of the motion measurement algorithm. Increment this
    /// whenever a change can alter a reported speed/distance/rep for the same
    /// raw packets and settings. It is part of a provenance snapshot's
    /// `measurementProfileID`, independent of app/build version strings.
    public static let measurementProfileVersion = "mfx.motion-engine.v1"

    // MARK: Mode

    /// Which axis the engine integrates along. Default `.vertical`.
    ///
    /// Switching modes resets the capture state to idle and forgets the learnt
    /// horizontal axis (the velocity of one mode means nothing in the other, and
    /// the sensor may have been re-mounted). Calibration and the gravity
    /// reference are kept: the device itself has not moved. In practice the UI
    /// flips this while idle, so the abort path is only a safety net.
    public var motionMode: MFXMotionMode = .vertical {
        didSet {
            guard motionMode != oldValue else { return }
            abortMovementForModeChange()
        }
    }

    /// Unit vector, in the sensor frame, that horizontal mode integrated along.
    /// Learnt from the first impulse of the latest candidate movement; `nil`
    /// until one has been learnt and after `reset()` / a mode change.
    /// Diagnostic only (UI / offline analysis): the engine does not read it back.
    public private(set) var horizontalAxis: [Double]?

    /// v1.1 hook: split an out-and-back movement (rower) at the reversal into
    /// two reps. v1 keeps it `false` and does **not** split — an out-and-back is
    /// measured as one window, which is why reversing moves are out of scope.
    public var reversalSplit: Bool = false

    // MARK: Tuning

    /// "At rest" band around zero linear acceleration, in LSB (0.08 g).
    public var quietThreshold: Double = 800
    /// Gravity EMA time constant, seconds.
    public var gravityTimeConstant: Double = 0.5
    /// Gravity learning duration before reps can trigger, seconds.
    public var calibrationDuration: Double = 1.2
    /// Quiet time required before a movement can start, seconds.
    public var armingQuietTime: Double = 0.6
    /// The gravity/bias trackers only update after this much *continuous* quiet.
    /// An acceleration waveform crosses zero during a movement; updating on
    /// those brief quiet moments corrupted the reference (the demo's gravity
    /// magnitude dropped from 13900 to 11100 LSB and the bar then never looked
    /// at rest again).
    public var gravityUpdateDelay: Double = 0.15
    /// Quiet time that closes a rep, seconds. Longer than the rest of a slow
    /// lift's constant-velocity coast, and shorter than the pause between reps.
    public var settleQuietTime: Double = 1.2
    /// Continuous sets: once a captured rep has shown a real concentric ascent
    /// and the bar turns downward again (the next repetition starts without a
    /// quiet pause), close the current rep at the top and open the next
    /// candidate from that top sample. `false` restores the old behaviour: the
    /// whole movement stays one settle-gated window and two or more
    /// descent→drive cycles in it are discarded as merged.
    ///
    /// **Opt-in on v0.4.** Default off: replaying the 2026-12-15b real
    /// session with it on turned 5 reps into 12 (7 extra, all pairs mismatched,
    /// amplitude MAE 32 mm → 572 mm) because setup wobble and the quiet tail
    /// of a lift are split into sessions. Only enable it for a clean
    /// continuous-set protocol once that has been validated on real data.
    public var continuousRepsEnabled: Bool = false
    /// Continuous-set rollover confirmation, seconds. After an ascent the
    /// negative velocity (or braking acceleration) must persist this long
    /// before the rep is cut at the top; a single noisy dip does not split.
    /// 0.10 s is longer than the integration's own smoothing tail (10 ms) and
    /// shorter than any plausible turnaround, at 25–100 Hz.
    public var rolloverConfirmTime: Double = 0.10
    /// Concentric-first reps (deadlift from the floor: an upward-only movement
    /// with no descent). When `true`, an ascent alone can promote a candidate
    /// to a rep; the window still starts at the last quiet sample, so the
    /// bottom→top rise is the concentric phase. `false` keeps the validated
    /// squat rule that a rep needs a descent first.
    public var concentricFirstAllowed: Bool = false
    /// Acceleration/velocity that promotes a candidate movement to a rep.
    public var triggerThreshold: Double = 3000
    public var velocityTrigger: Double = 0.08
    /// A candidate that goes quiet without meeting the trigger is dropped
    /// after this long (a nudge, not a movement).
    public var candidateQuietTimeout: Double = 0.3
    /// Time constant of the resting bias estimate, seconds. The bias is
    /// measured while the bar is at rest and frozen during the movement, so a
    /// constant offset is removed without distorting the motion waveform.
    public var biasTimeConstant: Double = 1.0
    /// Gyroscope scale in degrees/second per LSB. Fitted on the
    /// 2026-12-15 MFX-S-004666 session by integrating EA04 through the whole
    /// session and matching the gravity direction at the rest windows
    /// (minimum ~2.8° mean error at this value; the common ±1000 °/s / 16-bit
    /// range is 0.0305 °/s/LSB, so this is also the physically plausible unit).
    public var gyroscopeScale: Double = 0.0305
    /// Per-axis sign for the EA04 raw readings (tests different chip axis conventions).
    public var gyroscopeAxisSigns: [Double] = [1, 1, 1]
    /// Off by default until the EA04 axis/scale is calibrated with a
    /// controlled rotation. The 2026-12-15 session showed a fuse at
    /// 0.0305 improving reps 1–2 but over-correcting reps 3–5.
    public var gyroscopeEnabled: Bool = false
    /// Slow bias learning while the bar is stationary.
    public var gyroscopeBiasTimeConstant: Double = 10.0
    /// Only readings below this magnitude (LSB) are treated as still for bias learning.
    public var gyroscopeStillGate: Double = 60
    /// Light smoothing time constant of the integration signal, seconds.
    /// Kept very short: a longer filter delays the acceleration and shortens
    /// the measured ascent time (0.02 s already biased the mean by ~5%).
    public var smoothingTimeConstant: Double = 0.01
    /// Longer detections are discarded as non-rep movement, seconds.
    public var maximumRepDuration: Double = 6.0
    /// Descent→drive velocity that counts as a rep cycle, m/s.
    public var mergeVelocityGate: Double = 0.3
    /// Fewest packets a rep may contain.
    public var minimumRepSamples = 10
    /// Smallest travel (metres) that counts as a rep.
    public var minimumDistance: Double = 0.08
    /// Smallest travel (metres) for a continuous-set rollover segment. Applied
    /// to segments cut and emitted at a rollover top and to a continuation
    /// candidate opened there (even when it later closes through the quiet
    /// settle path). Reps that start from idle quiet keep `minimumDistance`,
    /// so the default-off path is untouched. Real 12-15b setup/unracking
    /// wobble was sliced by rollover into 0.139–0.230 m segments that still
    /// passed 0.08 m; those are handling fragments, not reps. A 0.288 m
    /// setup fragment on the 2026-12-28 16:13 deadlift take is the next
    /// largest offender; genuine continuous reps in the real sessions are
    /// 0.596–0.956 m, far above this floor.
    public var rolloverMinimumDistance: Double = 0.30
    /// Smallest peak concentric velocity (m/s) that counts as a rep.
    public var minimumPeakVelocity: Double = 0.12
    /// Resting |g| range that makes a unit calibration plausible, in LSB.
    public var plausibleGravityRange: ClosedRange<Double> = 3000...20000
    /// Standard gravity, m/s².
    public var gravityConstant: Double = 9.80665
    /// Per-axis accelerometer gain correction (x, y, z; default identity).
    /// Cheap MEMS accelerometers can differ by ~10% between axes: on the 12-27
    /// controlled roll the raw |a| was 8789 LSB with z up but 7900 LSB with x
    /// up. Without this, a rotated sensor leaves a constant ~900 LSB bias in
    /// the projected acceleration, which keeps the settle detector from ever
    /// seeing "quiet" (the gyro-on 12-28 capture produced 0 reps this way).
    /// Calibrated from the same roll capture; applies before gravity learning.
    public var accelerometerAxisGains: [Double] = [1, 1, 1]
    /// Horizontal mode: length of the axis-learning window, seconds. The push's
    /// own impulse over this window (`Σ a_h·dt`) defines the travel axis.
    public var horizontalAxisLearnWindow: Double = 0.30
    /// Horizontal mode: if the impulse is too weak to trust by the end of the
    /// learning window, keep learning up to this long and then fall back to the
    /// dominant direction of the buffered horizontal energy, seconds.
    public var horizontalAxisLearnTimeout: Double = 0.60
    /// Horizontal mode: mean |a_h| over the learning window (LSB) that makes the
    /// impulse direction trustworthy. 160 LSB ≈ 0.16 m/s² — well under a real
    /// sled push's 1 m/s², well over the resting noise (0.05 m/s²).
    public var horizontalAxisLearnMinimum: Double = 160
    /// Gain applied to every published velocity / displacement / position.
    /// 1.0 = as-measured; a tape/video calibration sets it to
    /// `trueDistance / measuredDistance`, which also corrects velocity.
    public var scale: Double = 1.0

    // MARK: Output

    /// Called for every accepted rep (main-thread safe as long as the caller
    /// feeds frames on one queue — the BLE client delivers on `.main`).
    public var onRep: ((MFXRepRecord) -> Void)?
    /// Called when a detected movement is rejected.
    public var onDiscard: ((MFXRepDiscardReason) -> Void)?
    /// Optional diagnostics hook for tuning (MFXReplay --debug). Not used by
    /// the app; nil has no cost beyond one nil check per event.
    public var debugEvent: ((String) -> Void)?

    /// Signed instantaneous velocity in m/s; positive = concentric/up.
    public private(set) var velocity: Double = 0
    /// Integrated displacement since the rep start, in metres.
    public private(set) var displacement: Double = 0
    /// True while a movement is being captured.
    public private(set) var isCapturingRep = false
    /// True once the gravity reference has been learned.
    public private(set) var isCalibrated = false
    /// True once the sensor has been still long enough for a rep to trigger.
    public private(set) var isArmed = false
    /// Reps produced so far.
    public private(set) var repCount = 0
    /// Unit gravity direction in the current sensor frame, when the engine has
    /// learned one. Read-only observation for the 1B set-quality gate; it does
    /// not feed back into measurement or change any feed/update order.
    public var gravityDirection: [Double]? {
        guard let gravity else { return nil }
        let length = magnitude(gravity)
        guard length > 1e-9 else { return nil }
        return gravity.map { $0 / length }
    }
    // MARK: Internal state

    private var gravity: [Double]?
    private var lastSampleTime: TimeInterval = 0
    private var hasLastSample = false
    private var lastGyroTime: TimeInterval?
    /// Resting gyro offset in raw LSB, subtracted before integrating rotation.
    private var gyroBias: [Double] = [0, 0, 0]
    private var hasGyroSample = false
    private var calibrationSeconds: Double = 0
    private var quietSeconds: Double = 0
    private var smoothedAcceleration: Double = 0
    /// Projected-acceleration residual measured while at rest.
    private var restBias: Double = 0
    private var liveQuietRun: Double = 0
    /// Smoothed linear acceleration of the previous sample.
    private var previousLinear: Double = 0
    /// m/s² per LSB, frozen at the start of each rep.
    private var sensitivity: Double = 0.1
    /// Frozen measurement snapshot for the current movement: gravity vector,
    /// sensitivity and resting bias are captured when the candidate starts so
    /// the movement is projected against a fixed reference. The live gravity /
    /// bias keep tracking during quiet periods for the settle detector.
    private var captureGravity: [Double] = [0, 0, 0]
    private var captureSensitivity: Double = 0.1
    private var captureRestBias: Double = 0

    // Horizontal mode state. Kept apart from the vertical trackers so a vertical
    // session is unaffected by this mode's extra work.
    /// Resting horizontal zero offset, in LSB, in the sensor frame. Learnt while
    /// quiet (same τ/gate as the vertical bias) and frozen for each movement.
    private var horizontalBias: [Double] = [0, 0, 0]
    private var captureHorizontalBias: [Double] = [0, 0, 0]
    /// Raw (x, y, z) samples since the last quiet sample. The axis is learnt from
    /// them and the start of the push is integrated retroactively, so the buffer
    /// has to reach back to the window origin and hold at least the learning
    /// window (1.5 s / 200 samples at the sensor's 66–100 Hz).
    private var horizontalBuffer: [(t: TimeInterval, raw: [Double])] = []
    /// Σ a_h·dt since the candidate started, and how long that sum covers.
    private var horizontalAxisSum: [Double] = [0, 0, 0]
    private var horizontalAxisSumTime: Double = 0
    /// Smoothed along-axis acceleration of the previous sample (horizontal twin
    /// of `smoothedAcceleration`).
    private var horizontalSmoothed: Double = 0
    /// Upper bound of `horizontalBuffer` (8 s at 100 Hz — longer than
    /// `maximumRepDuration`, so the origin of any kept window survives).
    private static let horizontalBufferLimit = 800

    /// 0 = idle, 1 = candidate motion (not yet a rep), 2 = capturing a rep.
    private var repPhase = 0
    private var repBuffer: [(t: TimeInterval, a: Double, v: Double)] = []
    /// Index of the last sample in `repBuffer` that was outside the rest band.
    private var motionEndIndex = 0
    private var integratedVelocity: Double = 0
    private var integratedPosition: Double = 0
    private var repQuietSeconds: Double = 0
    private var candidateQuietSeconds: Double = 0
    /// True once the current capture has produced a real concentric ascent
    /// (integrated velocity or linear acceleration past the existing trigger).
    /// Only then can a later negative velocity be the next rep's descent.
    private var ascentSeen = false
    /// Largest integrated velocity seen since `ascentSeen` was set. A top can
    /// be recognised from a quiet plateau after the ascent has decelerated
    /// well below this peak even when drift leaves absolute velocity positive.
    private var ascentPeakVelocity = 0.0
    /// Quiet plateau duration at the top that closes a continuous-set rep when
    /// the velocity never turns negative because of integration drift.
    public var rolloverQuietTopTime: Double = 0.20
    /// Fraction of the post-ascent peak velocity below which a quiet plateau
    /// is accepted as the top. A coasting lift at constant velocity sits near
    /// 1.0, whereas the top has decelerated to roughly 0.4–0.6 of the peak.
    public var rolloverQuietTopVelocityFraction: Double = 0.7
    /// True when the current rep was promoted by an upward movement: its window
    /// has no descent before the concentric phase.
    private var repConcentricFirst = false
    /// Pending continuous-set turnaround: the negative-velocity condition has
    /// held for `rolloverPendingSeconds` since `rolloverTopIndex` (the first
    /// sample after the top). Rollover only happens once the confirmation time
    /// is reached, so a single noisy sample cannot split a rep.
    private var rolloverPending = false
    private var rolloverPendingSeconds = 0.0
    /// Throttle for the optional debug state trace (debugEvent nil = unused).
    private var lastDebugSeconds: TimeInterval = 0
    private var lastIdleDebugSeconds: TimeInterval = 0
    private var rolloverTopIndex = 0
    /// True for a candidate opened at a rollover top: it waits for the next
    /// ascent instead of promoting on the descent. A residual negative
    /// velocity after a paused rep must not start a phantom rep; a real next
    /// rep has a descent *and* an ascent.
    private var rolloverCandidate = false
    /// True while the current candidate/capture window was opened at a
    /// continuous-set rollover top. Such a window is a continuation inside a
    /// continuous set; if it ends through the quiet settle path it still
    /// belongs to the rollover segment family and uses the rollover floor.
    private var rolloverOpenedSegment = false


    public init() {}

    // MARK: - Ingestion

    /// Feed one accelerometer packet (averaged over the readings it carries).
    /// `time` must be monotonic, in seconds.
    public func ingest(_ packet: MFXProtocol.AccelerometerPacket, at time: TimeInterval) {
        ingest(axes: packet.axes, at: time)
    }

    /// Feed one (x, y, z) sample in LSB. Split out from the packet form so
    /// tests and tools can drive the engine directly.
    public func ingest(axes channels: [Double], at time: TimeInterval) {
        guard channels.count == 3 else { return }
        let gains = accelerometerAxisGains.count == 3 ? accelerometerAxisGains : [1, 1, 1]
        let correctedChannels = [
            channels[0] * gains[0], channels[1] * gains[1], channels[2] * gains[2]
        ]

        let previousTime = lastSampleTime
        let dt: Double
        if hasLastSample {
            dt = max(0.002, time - previousTime)
        } else {
            dt = 0.002
            hasLastSample = true
        }
        lastSampleTime = time

        if gravity == nil {
            gravity = channels
        }
        guard var currentGravity = gravity else { return }

        // Calibration: learn the gravity vector for the first second or so.
        if calibrationSeconds < calibrationDuration {
            for i in 0..<3 {
                currentGravity[i] += (correctedChannels[i] - currentGravity[i]) * (dt / gravityTimeConstant)
            }
            gravity = currentGravity
            calibrationSeconds += dt
            if calibrationSeconds >= calibrationDuration {
                isCalibrated = true
                let g = magnitude(currentGravity)
                if plausibleGravityRange.contains(g) {
                    sensitivity = gravityConstant / g
                } else {
                    // Nominal 0.1 mg/LSB = 0.000980665 m/s² per LSB.
                    sensitivity = gravityConstant / 10000.0
                }
            }
            previousLinear = smoothedAcceleration
            return
        }

        guard isCalibrated, let g = gravity else { return }

        // Horizontal mode projects onto a per-movement learnt axis instead of
        // gravity. It shares gravity / calibration / the sample clock with the
        // vertical path but keeps its own trackers, so the vertical numbers
        // below stay bit-identical (the existing squat tests depend on that).
        if motionMode == .horizontal {
            ingestHorizontal(channels, at: time, dt: dt)
            return
        }

        let gravityMagnitude = max(magnitude(g), 1)
        let up = [g[0] / gravityMagnitude, g[1] / gravityMagnitude, g[2] / gravityMagnitude]

        // Live (rest-tracking) projection, used for arming and for the settle
        // detector. It keeps following gravity/bias during quiet periods so the
        // bar is recognised as at rest after every movement.
        var liveLinear = 0.0
        for i in 0..<3 {
            liveLinear += (correctedChannels[i] - g[i]) * up[i]
        }
        liveLinear -= restBias
        let liveQuiet = abs(liveLinear) <= quietThreshold

        if liveQuiet {
            liveQuietRun += dt
        } else {
            liveQuietRun = 0
        }
        if liveQuiet, liveQuietRun >= gravityUpdateDelay {
            for i in 0..<3 {
                currentGravity[i] += (correctedChannels[i] - currentGravity[i]) * (dt / gravityTimeConstant)
            }
            gravity = currentGravity
            restBias += (dt / biasTimeConstant) * (liveLinear)
        }
        let liveLinearAfterUpdate = liveLinear

        // Snapshot for a movement that is about to start.
        var useSnapshot = repPhase != 0
        if repPhase == 0, !liveQuiet, isArmed {
            captureGravity = gravity ?? [0, 0, 0]
            let cgMag = max(magnitude(captureGravity), 1)
            captureSensitivity = gravityConstant / cgMag
            captureRestBias = restBias
            useSnapshot = true
        }

        // Measurement acceleration (frozen reference during a movement, live
        // reference while idle) projected with the same convention: up +.
        var linear: Double
        if useSnapshot {
            let cgMag = max(magnitude(captureGravity), 1)
            var raw = 0.0
            for i in 0..<3 {
                raw += (correctedChannels[i] - captureGravity[i]) * (captureGravity[i] / cgMag)
            }
            linear = raw - captureRestBias
        } else {
            linear = liveLinearAfterUpdate
        }

        // Light smoothing for the integration signal.
        let alpha = 1 - exp(-dt / smoothingTimeConstant)
        let smoothed = smoothedAcceleration + alpha * (linear - smoothedAcceleration)
        smoothedAcceleration = smoothed

        switch repPhase {
        case 0:
            handleIdle(
                linear: smoothed,
                at: time,
                dt: dt,
                previousTime: previousTime,
                isQuiet: liveQuiet
            )
        default:
            handleMoving(
                linear: smoothed,
                at: time,
                dt: dt,
                isQuiet: liveQuiet
            )
        }
        previousLinear = smoothed
    }

    /// Feed one gyroscope sample (raw LSB). The recorder feeds the three
    /// consecutive samples of each EA04 packet, about 66–100 Hz in total.
    /// While the bar moves, the gyro propagates the gravity direction so the
    /// projection stays aligned with world-up when the bar rolls about its own
    /// axis; a frozen gravity vector otherwise biases a fast rep (the
    /// 2026-12-15 video showed the ascent velocity losing ~0.5 m/s when the
    /// bar rolled ~15-20 degrees).
    public func ingestGyro(axes channels: [Double], at time: TimeInterval) {
        guard channels.count == 3, gyroscopeEnabled else { return }
        if !hasGyroSample {
            hasGyroSample = true
            lastGyroTime = time
            // Seed the bias from the first reading only when it looks still.
            if channels.reduce(0, { $0 + $1 * $1 }).squareRoot() < gyroscopeStillGate {
                gyroBias = channels
            }
            return
        }
        guard let previous = lastGyroTime else { lastGyroTime = time; return }
        let dt = min(max(time - previous, 0.002), 0.1)
        lastGyroTime = time

        let signs = gyroscopeAxisSigns.count == 3 ? gyroscopeAxisSigns : [1, 1, 1]
        let corrected = [
            (channels[0] - gyroBias[0]) * signs[0],
            (channels[1] - gyroBias[1]) * signs[1],
            (channels[2] - gyroBias[2]) * signs[2]
        ]
        let stillMagnitude = magnitude(corrected)

        // Initial calibration: the bar should be still, so learn the bias
        // quickly while the readings are small. After that only a very slow
        // update is allowed; a slow bar roll must not be mistaken for bias.
        if !isCalibrated {
            if magnitude(channels) < gyroscopeStillGate {
                let alpha = 1 - exp(-dt / 0.5)
                for i in 0..<3 { gyroBias[i] += (channels[i] - gyroBias[i]) * alpha }
            }
        } else if repPhase == 0, quietSeconds >= 0.3, stillMagnitude < gyroscopeStillGate {
            let alpha = 1 - exp(-dt / gyroscopeBiasTimeConstant)
            for i in 0..<3 { gyroBias[i] += (channels[i] - gyroBias[i]) * alpha }
        }

        guard let current = gravity else { return }
        let radiansPerSecond = gyroscopeScale * Double.pi / 180
        let rotation = [
            -corrected[0] * radiansPerSecond * dt,
            -corrected[1] * radiansPerSecond * dt,
            -corrected[2] * radiansPerSecond * dt
        ]
        let rotated = rotate(current, by: rotation)
        gravity = rotated
        if repPhase != 0 {
            captureGravity = rotate(captureGravity, by: rotation)
        }
    }

    // MARK: - Idle / capture start

    private func handleIdle(
        linear: Double,
        at time: TimeInterval,
        dt: Double,
        previousTime: TimeInterval,
        isQuiet: Bool
    ) {
        if let debugEvent, time - lastIdleDebugSeconds >= 1.0 {
            lastIdleDebugSeconds = time
            debugEvent(String(format: "idle t=%.1f quiet=%@ q=%.2f armed=%@ linear=%.1f", time, isQuiet ? "1" : "0", quietSeconds, isArmed ? "1" : "0", linear))
        }
        guard isQuiet else {
            // A motion candidate begins on the first sample outside the rest
            // band, but only after the bar has been still long enough to arm.
            if isArmed {
                startCandidate(linear: linear, at: time, dt: dt, previousTime: previousTime)
            } else {
                quietSeconds = 0
            }
            return
        }

        // At rest: freeze velocity/displacement, learn the gravity direction.
        quietSeconds += dt
        if quietSeconds >= armingQuietTime {
            isArmed = true
        }
        velocity = 0
        displacement = 0
    }

    private func startCandidate(
        linear: Double,
        at time: TimeInterval,
        dt: Double,
        previousTime: TimeInterval
    ) {
        repPhase = 1
        isArmed = false
        isCapturingRep = false
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        rolloverOpenedSegment = false
        repConcentricFirst = false
        integratedVelocity = 0.5 * (previousLinear + linear) * dt * sensitivity
        integratedPosition = 0.5 * integratedVelocity * dt
        repBuffer = [
            (t: previousTime, a: previousLinear, v: 0),
            (t: time, a: linear, v: integratedVelocity)
        ]
        motionEndIndex = 1
        velocity = integratedVelocity * scale
        displacement = integratedPosition * scale
        quietSeconds = 0

        promoteIfTriggered(linear: linear)
    }

    private func promoteIfTriggered(linear: Double) {
        guard repPhase == 1 else { return }
        // A rep is an eccentric→concentric cycle: it starts when the bar moves
        // DOWN (negative velocity/acceleration). An upward-only movement (the
        // tail of a previous rep, or a setup) must not start a rep.
        let downward = integratedVelocity <= -velocityTrigger || linear <= -triggerThreshold
        // Concentric-first (opt-in): an upward-only movement may itself start
        // the rep. The window keeps its original origin (the last quiet
        // sample), so the bottom→top ascent is the concentric phase.
        let upward = concentricFirstAllowed
            && (integratedVelocity >= velocityTrigger || linear >= triggerThreshold)
        guard downward || upward else { return }
        if !downward {
            repPhase = 2
            isCapturingRep = true
            candidateQuietSeconds = 0
            repConcentricFirst = true
            ascentSeen = true
            ascentPeakVelocity = integratedVelocity
            rolloverPending = false
            rolloverPendingSeconds = 0
            rolloverCandidate = false
            return
        }
        repPhase = 2
        isCapturingRep = true
        candidateQuietSeconds = 0
        repConcentricFirst = false
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        trimCandidateToTop()
    }

    /// Drop any upward movement before the descent so the rep window starts at
    /// the top of the bar's travel (the last point where velocity was ≥ 0).
    private func trimCandidateToTop() {
        guard repBuffer.count > 2 else { return }
        var trim = 0
        var found = false
        if repBuffer.count >= 2 {
            for index in stride(from: repBuffer.count - 2, through: 0, by: -1) {
                if repBuffer[index].v >= 0 {
                    trim = index
                    found = true
                    break
                }
            }
        }
        guard found, trim > 0 else { return }
        let startVelocity = repBuffer[trim].v
        var rebased: [(t: TimeInterval, a: Double, v: Double)] = []
        rebased.reserveCapacity(repBuffer.count - trim)
        for index in trim..<repBuffer.count {
            rebased.append((
                t: repBuffer[index].t,
                a: repBuffer[index].a,
                v: repBuffer[index].v - startVelocity
            ))
        }
        repBuffer = rebased
        motionEndIndex = rebased.count - 1
        integratedVelocity = rebased.last?.v ?? 0
        // Re-integrate the position of the rebased window from zero.
        var position = 0.0
        for index in 1..<rebased.count {
            let step = max(0.002, rebased[index].t - rebased[index - 1].t)
            position += 0.5 * (rebased[index - 1].v + rebased[index].v) * step
        }
        integratedPosition = position
    }

    // MARK: - Moving

    private func handleMoving(
        linear: Double,
        at time: TimeInterval,
        dt: Double,
        isQuiet: Bool
    ) {
        if let debugEvent, time - lastDebugSeconds >= 1.0 {
            lastDebugSeconds = time
            debugEvent(String(format: "state t=%.1f phase=%d v=%.3f q=%.2f rq=%.2f asc=%@ quiet=%@",
                              time, repPhase, integratedVelocity, quietSeconds, repQuietSeconds,
                              ascentSeen ? "1" : "0", isQuiet ? "1" : "0"))
        }
        let velocityBefore = integratedVelocity
        integratedVelocity += 0.5 * (previousLinear + linear) * dt * captureSensitivity

        // No zero-velocity update during the movement: a quiet acceleration
        // over a long coast (slow lifts) means constant velocity, not rest.
        if isQuiet {
        } else {
            }

        integratedPosition += 0.5 * (velocityBefore + integratedVelocity) * dt
        repBuffer.append((t: time, a: linear, v: integratedVelocity))
        if !isQuiet {
            motionEndIndex = repBuffer.count - 1
        }

        velocity = integratedVelocity * scale
        displacement = integratedPosition * scale

        if repPhase == 1 {
            // Candidate motion: wait for a real movement signature.
            if isQuiet {
                candidateQuietSeconds += dt
                quietSeconds += dt
                if candidateQuietSeconds >= candidateQuietTimeout {
                    debugEvent?(String(format: "candidate-timeout t=%.2f v=%.3f", time, integratedVelocity))
                    // A nudge, not a rep: drop the candidate and go back to idle.
                    repPhase = 0
                    repBuffer = []
                    motionEndIndex = 0
                    integratedVelocity = 0
                    integratedPosition = 0
                                candidateQuietSeconds = 0
                    repQuietSeconds = 0
                    velocity = 0
                    displacement = 0
                    isCapturingRep = false
                    isArmed = quietSeconds >= armingQuietTime
                    ascentSeen = false
                    rolloverPending = false
                    rolloverPendingSeconds = 0
                    rolloverCandidate = false
                    rolloverOpenedSegment = false
                    repConcentricFirst = false
                    return
                }
            } else {
                candidateQuietSeconds = 0
                quietSeconds = 0
            }
            if rolloverCandidate {
                // A candidate opened at the previous rep's top waits for the
                // next ascent: the post-top negative velocity may just be the
                // integration's residual drift when the bar paused there. The
                // window still starts at the top (descent included); once the
                // ascent passes the trigger, capture it without trimming.
                if integratedVelocity >= velocityTrigger
                    || (integratedVelocity > 0 && linear >= triggerThreshold) {
                    repPhase = 2
                    isCapturingRep = true
                    candidateQuietSeconds = 0
                    rolloverCandidate = false
                    rolloverOpenedSegment = true
                    repConcentricFirst = false
                    ascentSeen = true
                    ascentPeakVelocity = integratedVelocity
                    rolloverPending = false
                    rolloverPendingSeconds = 0
                }
            } else {
                promoteIfTriggered(linear: linear)
            }
            return
        }

        // Capturing a promoted rep.
        if continuousRepsEnabled {
            if !ascentSeen, integratedVelocity >= velocityTrigger
                || (integratedVelocity > 0 && linear >= triggerThreshold) {
                ascentSeen = true
                ascentPeakVelocity = integratedVelocity
                debugEvent?("ascentSeen t=\(time) v=\(integratedVelocity) phase=\(repPhase)")
            }
            if ascentSeen {
                ascentPeakVelocity = max(ascentPeakVelocity, integratedVelocity)
            }
            // A deadlift touch-and-go set rolls the bar every rep. The frozen
            // attitude integration can leave a positive velocity offset at the
            // top, so `integratedVelocity` never crosses zero and the normal
            // turnaround below never fires (2026-12-28 16:13: 2 of 5 reps).
            // A real top is also visible as a short quiet plateau after the
            // ascent has fallen well below its peak velocity. Cut there,
            // rebase the continuation to zero, and keep the existing
            // negative-velocity path as the primary trigger.
            let quietTopTurning = ascentSeen
                && repQuietSeconds >= rolloverQuietTopTime
                && ascentPeakVelocity >= velocityTrigger
                && integratedVelocity > velocityTrigger
                && integratedVelocity <= ascentPeakVelocity * rolloverQuietTopVelocityFraction
            if quietTopTurning {
                rolloverTopIndex = max(min(motionEndIndex, repBuffer.count - 1), 0)
                debugEvent?("rollover-quiet-top t=\(time) v=\(integratedVelocity) peak=\(ascentPeakVelocity) top=\(rolloverTopIndex) len=\(repBuffer.count)")
                rolloverPending = false
                rolloverPendingSeconds = 0
                rolloverToNextCandidate()
                return
            }
            // After a real ascent, a negative velocity is the bar turning at
            // the top and starting the next repetition. Close this rep at the
            // top instead of waiting for a 1.2 s quiet pause. The linear
            // trigger can fire while still braking the ascent (a < −g), so it
            // only counts once the velocity has actually stopped going up.
            let turning = ascentSeen
                && (integratedVelocity <= -velocityTrigger
                    || (integratedVelocity <= 0 && linear <= -triggerThreshold))
            if turning {
                if !rolloverPending {
                    rolloverPending = true
                    rolloverPendingSeconds = 0
                    debugEvent?("turning-first t=\(time) v=\(integratedVelocity) len=\(repBuffer.count) ascentSeen=\(ascentSeen)")
                    // Pick the top sample: the last sample with v ≥ 0, or the
                    // first descending sample when the zero crossing happened
                    // inside their interval so its integrated position is
                    // still the higher one (position, not the sign of one
                    // velocity sample, defines the turnaround). Samples still
                    // to come during confirmation are the next descent.
                    let triggerIndex = repBuffer.count - 1
                    var top = triggerIndex
                    while top >= 0, repBuffer[top].v < 0 { top -= 1 }
                    if top >= 0, top < triggerIndex,
                       repBuffer[top].v + repBuffer[triggerIndex].v > 0 {
                        top = triggerIndex
                    }
                    rolloverTopIndex = max(top, 0)
                }
                rolloverPendingSeconds += dt
                if rolloverPendingSeconds >= rolloverConfirmTime {
                    debugEvent?("rollover-confirm t=\(time) v=\(integratedVelocity) top=\(rolloverTopIndex) len=\(repBuffer.count)")
                    rolloverToNextCandidate()
                    return
                }
            } else {
                rolloverPending = false
                rolloverPendingSeconds = 0
            }
        }
        if isQuiet {
            repQuietSeconds += dt
        } else {
            repQuietSeconds = 0
        }
        if repQuietSeconds >= settleQuietTime {
            finishRep()
        }
    }

    // MARK: - Rep settlement

    /// Close the current rep at its top and immediately open the next candidate
    /// from that same top sample (the next descent is inside its window).
    ///
    /// Called when a captured rep has already shown a real concentric ascent
    /// and velocity turns negative again: the bar reached the top and started
    /// the next repetition without a quiet pause. The current rep's window is
    /// cut at the recorded top sample (the first sample after the ascent), so
    /// the ascent endpoint is not counted twice; the next window starts there
    /// with v = 0 and includes the whole next descent.
    private func rolloverToNextCandidate() {
        let buffer = repBuffer
        let topIndex = rolloverTopIndex
        rolloverPending = false
        rolloverPendingSeconds = 0
        guard buffer.count > 2, topIndex > 0, topIndex < buffer.count - 1
        else { debugEvent?("rollover-guard-fail top=\(topIndex) count=\(buffer.count)"); return }
        let wasConcentricFirst = repConcentricFirst
        let segment = Array(buffer[0...topIndex])
        let topVelocity = buffer[topIndex].v
        debugEvent?("rollover t=\(buffer[topIndex].t) top=\(topIndex) count=\(buffer.count) v=\(topVelocity)")
        var rebased: [(t: TimeInterval, a: Double, v: Double)] = []
        rebased.reserveCapacity(buffer.count - topIndex)
        for index in topIndex..<buffer.count {
            rebased.append((
                t: buffer[index].t,
                a: buffer[index].a,
                v: buffer[index].v - topVelocity
            ))
        }
        var position = 0.0
        for index in 1..<rebased.count {
            let step = max(0.002, rebased[index].t - rebased[index - 1].t)
            position += 0.5 * (rebased[index - 1].v + rebased[index].v) * step
        }

        // The next candidate starts at the top sample with velocity zero.
        repPhase = 1
        isCapturingRep = false
        isArmed = false
        repBuffer = rebased
        motionEndIndex = rebased.count - 1
        integratedVelocity = rebased.last?.v ?? 0
        integratedPosition = position
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = true
        rolloverOpenedSegment = true
        repConcentricFirst = false

        emitVerticalRep(
            from: segment,
            endIndex: segment.count - 1,
            concentricFirst: wasConcentricFirst,
            rollover: true
        )

        // Do not promote from the descent here: the candidate waits for the
        // next ascent (a paused rep's residual negative velocity would
        // otherwise start a phantom rep that settles as a discard).
        velocity = integratedVelocity * scale
        displacement = integratedPosition * scale
    }

    private func finishRep() {
        let buffer = repBuffer
        let endIndex = min(motionEndIndex, buffer.count - 1)
        let quietUsed = repQuietSeconds
        let wasConcentricFirst = repConcentricFirst
        let wasRolloverOpened = rolloverOpenedSegment
        // Carry the quiet tail into the idle arming counter.
        resetAfterSettlement(quietUsed: quietUsed)
        emitVerticalRep(
            from: buffer,
            endIndex: endIndex,
            concentricFirst: wasConcentricFirst,
            rollover: wasRolloverOpened
        )
    }

    /// Drop the capture state after a settled rep, keeping the quiet run that
    /// armed the next movement.
    private func resetAfterSettlement(quietUsed: Double) {
        repPhase = 0
        isCapturingRep = false
        isArmed = false
        velocity = 0
        displacement = 0
        repBuffer = []
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        integratedVelocity = 0
        integratedPosition = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        rolloverOpenedSegment = false
        repConcentricFirst = false
        quietSeconds = quietUsed
        if quietSeconds >= armingQuietTime { isArmed = true }
    }

    /// Measure and publish one vertical rep window `buffer[0...endIndex]`.
    /// Settled reps and continuous-set rollover share this path; it leaves the
    /// capture state alone (except `repCount` and the published distance on
    /// acceptance).
    private func emitVerticalRep(
        from buffer: [(t: TimeInterval, a: Double, v: Double)],
        endIndex: Int,
        concentricFirst: Bool,
        rollover: Bool
    ) {
        guard endIndex >= 1 else {
            onDiscard?(.tooFewSamples(buffer.count))
            return
        }
        let window = Array(buffer[0...endIndex])
        let start = window[0].t
        let end = window[endIndex].t
        let duration = end - start

        guard duration <= maximumRepDuration else {
            onDiscard?(.tooLong(duration: duration))
            return
        }
        guard window.count >= minimumRepSamples else {
            onDiscard?(.tooFewSamples(window.count))
            return
        }

        // Two descent→drive cycles means two reps merged by a rest shorter
        // than the settle gate.
        var mergeCycles = 0
        var inDescent = false
        for sample in window {
            if sample.v <= -mergeVelocityGate {
                inDescent = true
            } else if sample.v >= mergeVelocityGate, inDescent {
                mergeCycles += 1
                inDescent = false
            }
        }
        guard mergeCycles < 2 else {
            onDiscard?(.mergedCycles(mergeCycles))
            return
        }
        // A non-concentric-first vertical rep must contain at least one real
        // descent→drive cycle. Without this, racking / unracking fragments
        // (descent then a small rise below the drive gate) pass the amplitude
        // and peak gates: 12-28 rep 1 was 0.209 m / peak 0.29 m/s, cycles 0.
        // Concentric-first (deadlift) reps are the opt-in exception.
        if !concentricFirst, mergeCycles == 0 {
            onDiscard?(.noCompleteCycle)
            return
        }

        // Position over the trimmed window (trapezoid on velocity).
        var positions = [Double](repeating: 0, count: window.count)
        var last = window[0].t
        for index in 1..<window.count {
            let step = max(0.002, window[index].t - last)
            last = window[index].t
            positions[index] = positions[index - 1]
                + 0.5 * (window[index - 1].v + window[index].v) * step
        }

        // Detrend between the rest endpoints to remove residual drift. A
        // concentric-first window starts at rest (the bottom) and ends at the
        // top, so its endpoint line would subtract the very ascent being
        // measured; keep the integrated position curve for that case.
        let count = positions.count
        let detrended: [Double]
        if concentricFirst {
            detrended = positions
        } else {
            let firstPosition = positions[0]
            let lastPosition = positions[count - 1]
            let span = Double(max(count - 1, 1))
            detrended = positions.enumerated().map { index, value -> Double in
                value - (firstPosition + (lastPosition - firstPosition) * Double(index) / span)
            }
        }

        // Concentric phase = the biggest rise of the position curve (bottom →
        // top). With positive = up this is the ascent.
        var valleyIndex = 0
        var bottom = 0
        var summit = 0
        var bestRise = 0.0
        for index in 1..<count {
            if detrended[index] < detrended[valleyIndex] { valleyIndex = index }
            guard valleyIndex < index else { continue }
            let rise = detrended[index] - detrended[valleyIndex]
            if rise > bestRise {
                bestRise = rise
                bottom = valleyIndex
                summit = index
            }
        }
        if summit <= bottom {
            bottom = 0
            summit = count - 1
        }

        // The global "biggest rise" can pick up a slow second lobe after the
        // bar has already stopped at the top (visible with gyro attitude
        // correction on the 2026-12-15 session). The real concentric phase
        // ends at the first local maximum after the bottom that is already
        // near the global top. Stop there; a later settling lobe must not
        // lengthen the ascent time or inflate ROM.
        if summit - bottom > 3, bestRise > 0 {
            let threshold = bestRise * 0.8
            for index in (bottom + 1)...(summit - 1) {
                let isLocalMax = detrended[index] >= detrended[index - 1]
                    && detrended[index] >= detrended[index + 1]
                if isLocalMax, detrended[index] - detrended[bottom] >= threshold {
                    summit = index
                    break
                }
            }
        }

        let ascentDistance = detrended[summit] - detrended[bottom]
        let ascentTime = window[summit].t - window[bottom].t
        // Mean concentric velocity = ascent distance / ascent time (the VBT
        // mean-velocity definition), consistent with the reported ROM.
        let meanVelocity = (ascentTime > 0 ? ascentDistance / ascentTime : 0) * scale

        // Mean propulsive velocity: from the bottom to the first sample of the
        // concentric phase whose linear acceleration reaches −g (braking
        // begins). `a` in the buffer is LSB: convert with the frozen capture
        // sensitivity (never the published, scale-multiplied waveform).
        var propulsiveEnd = summit
        if bottom <= summit {
            for index in bottom...summit
            where window[index].a * captureSensitivity < -gravityConstant {
                propulsiveEnd = index
                break
            }
        }
        let propulsiveSpan = window[propulsiveEnd].t - window[bottom].t
        let meanPropulsiveVelocity: Double
        let propulsiveTime: Double
        if propulsiveEnd > bottom, propulsiveSpan > 0 {
            meanPropulsiveVelocity =
                (detrended[propulsiveEnd] - detrended[bottom]) / propulsiveSpan * scale
            propulsiveTime = propulsiveSpan
        } else {
            meanPropulsiveVelocity = meanVelocity
            propulsiveTime = ascentTime
        }

        var peak = 0.0
        if bottom < summit {
            for index in (bottom + 1)...summit where window[index].v > 0 {
                peak = max(peak, window[index].v)
            }
        }
        peak *= scale

        let distance = ascentDistance * scale

        let accelerationScale = captureSensitivity * scale
        let waveform = window.enumerated().map { offset, sample in
            MFXRepSample(
                id: offset,
                timeOffset: sample.t - start,
                velocity: sample.v * scale,
                acceleration: sample.a * accelerationScale
            )
        }

        // Rollover cuts happen at every turnaround inside continuous-set
        // motion, so handling wobble can be sliced into tiny segments that
        // still pass the legacy 0.08 m floor. A `rollover` segment is either
        // emitted by a rollover cut or started at a rollover top; require a
        // full repetition's travel for those. Reps that start from idle quiet
        // (and the whole default-off path) keep the legacy gate.
        let requiredDistance = rollover
            ? max(minimumDistance, rolloverMinimumDistance)
            : minimumDistance
        guard distance >= requiredDistance, peak >= minimumPeakVelocity else {
            onDiscard?(.tooSmall(distance: distance, peak: peak))
            return
        }

        repCount += 1
        displacement = distance
        velocity = 0

        let record = MFXRepRecord(
            index: repCount,
            startTime: start,
            endTime: end,
            meanVelocity: meanVelocity,
            distance: distance,
            peakVelocity: peak,
            sampleCount: window.count,
            waveform: waveform,
            descentDriveCycles: mergeCycles,
            meanPropulsiveVelocity: meanPropulsiveVelocity,
            propulsiveTime: propulsiveTime,
            concentricFirst: concentricFirst
        )
        onRep?(record)
    }

    // MARK: - Horizontal mode

    /// Horizontal-mode twin of the vertical pipeline in `ingest`.
    ///
    /// Differences from the vertical path, all deliberate:
    ///
    /// * the measurement is the vector `a_h` = `(raw − g)` minus its component
    ///   along `up` (so it lives in the horizontal plane of the sensor frame),
    ///   minus a resting bias vector; `|a_h|` against `quietThreshold` is the
    ///   rest/settle detector, exactly like the scalar projection vertically;
    /// * the travel axis `f` is **not** known before the push starts, so a
    ///   candidate first buffers its raw samples (from the last quiet sample)
    ///   and learns `f` from the impulse of its first ~0.3 s; once `f` is known
    ///   the buffered window is integrated retroactively ("回溯"), so the
    ///   initial ~0.3 s of velocity is not lost;
    /// * any push starts a rep (no "descent first" rule): a rep is promoted by
    ///   `|v| > velocityTrigger` or `|a_h·f| > triggerThreshold`;
    /// * settlement takes the net travel along `f` (position at the last moving
    ///   sample minus position at the window origin), so mean = distance / time
    ///   and the sign of the travel is the record's `direction`.
    private func ingestHorizontal(_ channels: [Double], at time: TimeInterval, dt: Double) {
        guard let g = gravity else { return }

        // Live (rest-tracking) horizontal acceleration: used for arming, the
        // settle detector and bias learning. It keeps following gravity between
        // movements; the measurement itself uses the frozen snapshot.
        let liveHorizontal = horizontalVector(
            channels,
            reference: g,
            bias: horizontalBias
        )
        let liveQuiet = magnitude(liveHorizontal) <= quietThreshold

        if liveQuiet {
            liveQuietRun += dt
        } else {
            liveQuietRun = 0
        }
        if liveQuiet, liveQuietRun >= gravityUpdateDelay {
            var updatedGravity = g
            for i in 0..<3 {
                updatedGravity[i] += (channels[i] - updatedGravity[i])
                    * (dt / gravityTimeConstant)
            }
            gravity = updatedGravity
            let biasAlpha = dt / biasTimeConstant
            for i in 0..<3 { horizontalBias[i] += biasAlpha * liveHorizontal[i] }
        }

        if repPhase == 0 {
            if liveQuiet {
                // At rest: freeze the published values and remember this sample
                // as the window origin of the next movement.
                quietSeconds += dt
                if quietSeconds >= armingQuietTime { isArmed = true }
                velocity = 0
                displacement = 0
                horizontalBuffer = [(t: time, raw: channels)]
                horizontalAxisSum = [0, 0, 0]
                horizontalAxisSumTime = 0
                return
            }
            guard isArmed else {
                // Moving, but not still long enough before it: not a rep. Keep
                // the latest sample so arming can still use a real origin.
                quietSeconds = 0
                horizontalBuffer = [(t: time, raw: channels)]
                return
            }
            // Motion candidate: freeze the reference for the whole movement
            // (the same reason as vertically — a slow push's coast must not
            // tilt the projection). The buffer still ends at the last quiet
            // sample, which is where the measurement window will start.
            repPhase = 1
            isArmed = false
            isCapturingRep = false
            repQuietSeconds = 0
            candidateQuietSeconds = 0
            integratedVelocity = 0
            integratedPosition = 0
            horizontalSmoothed = 0
            repBuffer = []
            motionEndIndex = 0
            quietSeconds = 0
            // The sensor may have been re-aimed between movements, so the axis
            // is re-learnt from this movement's own impulse.
            horizontalAxis = nil
            horizontalAxisSum = [0, 0, 0]
            horizontalAxisSumTime = 0
            captureGravity = gravity ?? [0, 0, 0]
            let captureMagnitude = max(magnitude(captureGravity), 1)
            captureSensitivity = gravityConstant / captureMagnitude
            captureHorizontalBias = horizontalBias
        }

        // Measurement acceleration against the frozen reference.
        let frozenHorizontal = horizontalVector(
            channels,
            reference: captureGravity,
            bias: captureHorizontalBias
        )
        horizontalBuffer.append((t: time, raw: channels))
        if horizontalBuffer.count > Self.horizontalBufferLimit {
            horizontalBuffer.removeFirst(horizontalBuffer.count - Self.horizontalBufferLimit)
        }

        // Learn the travel axis from the impulse of the movement's start. Until
        // it is known nothing is integrated; the buffered start is caught up
        // afterwards.
        var projection = 0.0
        if horizontalAxis == nil {
            horizontalAxisSumTime += dt
            for i in 0..<3 { horizontalAxisSum[i] += frozenHorizontal[i] * dt }
            if let learned = learnHorizontalAxis() {
                horizontalAxis = learned
                backfillHorizontal()
                projection = dot(frozenHorizontal, learned)
            } else {
                velocity = 0
                displacement = 0
            }
        } else if let axis = horizontalAxis {
            projection = dot(frozenHorizontal, axis)
            integrateHorizontal(
                acceleration: projection,
                at: time,
                dt: dt,
                isQuiet: liveQuiet
            )
            velocity = integratedVelocity * scale
            displacement = integratedPosition * scale
        }

        if repPhase == 1 {
            // Any real push is a rep (horizontal has no eccentric limb).
            if abs(integratedVelocity) > velocityTrigger
                || abs(projection) > triggerThreshold
                || abs(horizontalSmoothed) > triggerThreshold {
                repPhase = 2
                isCapturingRep = true
                candidateQuietSeconds = 0
            } else if liveQuiet {
                // A nudge, not a push: drop the candidate.
                candidateQuietSeconds += dt
                quietSeconds += dt
                if candidateQuietSeconds >= candidateQuietTimeout {
                    repPhase = 0
                    repBuffer = []
                    motionEndIndex = 0
                    integratedVelocity = 0
                    integratedPosition = 0
                    horizontalSmoothed = 0
                    horizontalAxis = nil
                    horizontalBuffer = []
                    candidateQuietSeconds = 0
                    repQuietSeconds = 0
                    velocity = 0
                    displacement = 0
                    isCapturingRep = false
                    isArmed = quietSeconds >= armingQuietTime
                    return
                }
            } else {
                candidateQuietSeconds = 0
                quietSeconds = 0
            }
            return
        }

        // Capturing a promoted push.
        if liveQuiet {
            repQuietSeconds += dt
        } else {
            repQuietSeconds = 0
        }
        if repQuietSeconds >= settleQuietTime {
            finishHorizontalRep()
        }
    }

    /// `(raw − reference)` without its component along `reference`, minus the
    /// resting bias: the horizontal line acceleration in the sensor frame.
    private func horizontalVector(
        _ channels: [Double],
        reference: [Double],
        bias: [Double]
    ) -> [Double] {
        let referenceMagnitude = max(magnitude(reference), 1)
        let up = reference.map { $0 / referenceMagnitude }
        let along = (channels[0] - reference[0]) * up[0]
            + (channels[1] - reference[1]) * up[1]
            + (channels[2] - reference[2]) * up[2]
        var horizontal = [0.0, 0.0, 0.0]
        for i in 0..<3 {
            horizontal[i] = (channels[i] - reference[i]) - along * up[i] - bias[i]
        }
        return horizontal
    }

    /// The travel axis for the current candidate, or nil while the evidence is
    /// still too thin.
    ///
    /// A push starts with one coherent acceleration, so the direction of the
    /// accumulated impulse `Σ a_h·dt` over the first ~0.3 s points along the
    /// travel — and, because `a_h` is horizontal by construction, an arbitrary
    /// yaw of the sensor (or a pitched mount, `up` is gravity) does not affect
    /// the result. If that impulse is too weak (a very gentle ramp), keep
    /// listening up to the timeout and then fall back to the principal direction
    /// of the buffered horizontal energy.
    private func learnHorizontalAxis() -> [Double]? {
        guard horizontalAxisSumTime >= horizontalAxisLearnWindow else { return nil }
        let meanAcceleration = magnitude(horizontalAxisSum)
            / max(horizontalAxisSumTime, 1e-6)
        if meanAcceleration >= horizontalAxisLearnMinimum {
            let axis = normalize(horizontalAxisSum)
            return magnitude(axis) > 0.5 ? axis : nil
        }
        guard horizontalAxisSumTime >= horizontalAxisLearnTimeout else { return nil }
        if let dominant = dominantHorizontalDirection() { return dominant }
        // Last resort: the single strongest sample of the buffer (it must have
        // energy — the sensor left the rest band).
        var strongest = [0.0, 0.0, 0.0]
        var bestEnergy = 0.0
        for entry in horizontalBuffer {
            let vector = horizontalVector(
                entry.raw,
                reference: captureGravity,
                bias: captureHorizontalBias
            )
            let energy = dot(vector, vector)
            if energy > bestEnergy {
                bestEnergy = energy
                strongest = vector
            }
        }
        return bestEnergy > 0 ? normalize(strongest) : nil
    }

    /// Principal direction of the buffered `a_h` energy (power iteration on the
    /// 3×3 covariance), signed to agree with the accumulated impulse.
    private func dominantHorizontalDirection() -> [Double]? {
        var covariance = [Double](repeating: 0, count: 9)
        var seed = [0.0, 0.0, 0.0]
        var bestEnergy = -1.0
        for entry in horizontalBuffer {
            let vector = horizontalVector(
                entry.raw,
                reference: captureGravity,
                bias: captureHorizontalBias
            )
            for row in 0..<3 {
                for column in 0..<3 {
                    covariance[row * 3 + column] += vector[row] * vector[column]
                }
            }
            let energy = vector[0] * vector[0] + vector[1] * vector[1]
                + vector[2] * vector[2]
            if energy > bestEnergy {
                bestEnergy = energy
                seed = vector
            }
        }
        guard bestEnergy > 0 else { return nil }
        var direction = normalize(seed)
        for _ in 0..<24 {
            var next = [0.0, 0.0, 0.0]
            for row in 0..<3 {
                next[row] = covariance[row * 3] * direction[0]
                    + covariance[row * 3 + 1] * direction[1]
                    + covariance[row * 3 + 2] * direction[2]
            }
            let nextMagnitude = magnitude(next)
            guard nextMagnitude > 1e-9 else { break }
            direction = next.map { $0 / nextMagnitude }
        }
        if dot(direction, horizontalAxisSum) < 0 {
            direction = direction.map { -$0 }
        }
        return direction
    }

    /// Re-integrate the buffered movement from the last quiet sample once the
    /// axis is known. This is what keeps the start of the push: the axis cannot
    /// be known before the push has begun, and waiting for it would throw away
    /// up to ~0.5 m/s of initial velocity (and the corresponding travel).
    private func backfillHorizontal() {
        guard let axis = horizontalAxis, horizontalBuffer.count >= 2 else { return }
        var window: [(t: TimeInterval, a: Double, v: Double)] = []
        window.reserveCapacity(horizontalBuffer.count)
        // Window origin: the last quiet sample, still at rest.
        window.append((t: horizontalBuffer[0].t, a: 0, v: 0))
        var velocity = 0.0
        var position = 0.0
        var smoothed = 0.0
        var lastMovingIndex = 0
        for index in 1..<horizontalBuffer.count {
            let entry = horizontalBuffer[index]
            let dt = max(0.002, entry.t - horizontalBuffer[index - 1].t)
            let horizontal = horizontalVector(
                entry.raw,
                reference: captureGravity,
                bias: captureHorizontalBias
            )
            if magnitude(horizontal) > quietThreshold {
                lastMovingIndex = index
            }
            let projected = dot(horizontal, axis)
            let alpha = 1 - exp(-dt / smoothingTimeConstant)
            smoothed += alpha * (projected - smoothed)
            let velocityBefore = velocity
            velocity += 0.5 * (window[index - 1].a + smoothed)
                * dt * captureSensitivity
            position += 0.5 * (velocityBefore + velocity) * dt
            window.append((t: entry.t, a: smoothed, v: velocity))
        }
        repBuffer = window
        motionEndIndex = lastMovingIndex
        integratedVelocity = velocity
        integratedPosition = position
        horizontalSmoothed = smoothed
        horizontalBuffer = []
    }

    /// One live sample of an already-aimed movement: light smoothing (same
    /// τ as vertically), trapezoid integration, no zero-velocity update.
    private func integrateHorizontal(
        acceleration: Double,
        at time: TimeInterval,
        dt: Double,
        isQuiet: Bool
    ) {
        let alpha = 1 - exp(-dt / smoothingTimeConstant)
        let smoothed = horizontalSmoothed + alpha * (acceleration - horizontalSmoothed)
        let velocityBefore = integratedVelocity
        integratedVelocity += 0.5 * (horizontalSmoothed + smoothed)
            * dt * captureSensitivity
        integratedPosition += 0.5 * (velocityBefore + integratedVelocity) * dt
        horizontalSmoothed = smoothed
        repBuffer.append((t: time, a: smoothed, v: integratedVelocity))
        if !isQuiet {
            motionEndIndex = repBuffer.count - 1
        }
    }

    /// Constant acceleration still left in the rest tail, in m/s².
    ///
    /// Least-squares slope of the tail's velocity against time: while the sled
    /// is still, the only thing that can move the velocity is the residual
    /// zero-offset of the frozen reference, and it moves it linearly. `0` when
    /// the tail has fewer than 5 samples (the caller then keeps the uncorrected
    /// endpoint span). The slope is clamped to the rest band: a larger residual
    /// could not have looked still in the first place, and a short noisy tail
    /// must not extrapolate into a wild correction.
    private func horizontalTailResidualBias(
        tail: [(t: TimeInterval, a: Double, v: Double)],
        start: TimeInterval
    ) -> Double {
        guard tail.count >= 5 else { return 0 }
        let times = tail.map { $0.t - start }
        let velocities = tail.map(\.v)
        let meanTime = times.reduce(0, +) / Double(times.count)
        let meanVelocity = velocities.reduce(0, +) / Double(velocities.count)
        var covariance = 0.0
        var variance = 0.0
        for index in times.indices {
            let offset = times[index] - meanTime
            covariance += offset * (velocities[index] - meanVelocity)
            variance += offset * offset
        }
        var slope = variance > 1e-9
            ? covariance / variance
            // Degenerate (all tail samples at one timestamp): fall back to the
            // through-origin estimate b = mean(v) / mean(t), which is the same
            // model with the origin (v = 0 at the window start) as an anchor.
            : meanVelocity / max(meanTime, 1e-9)
        let restBand = quietThreshold * captureSensitivity
        slope = min(max(slope, -restBand), restBand)
        return slope
    }

    /// Settlement of a horizontal rep.
    ///
    /// `distance` is the net travel along the axis: the position at the last
    /// moving sample minus the position at the window origin (the last quiet
    /// sample). No ascent/descent limb is extracted — a push is monotonic — so
    /// mean velocity is `distance / duration` and `peakVelocity` is the largest
    /// absolute velocity in the window.
    ///
    /// Note on detrending: the vertical path removes a straight line between the
    /// two rest endpoints of its window. That line cannot be subtracted here,
    /// because for a monotonic push the two endpoints *are* the extremes of the
    /// travel — the endpoint line would zero out exactly the distance being
    /// measured. What the vertical detrend really buys is that the velocity is
    /// closed at the rest ends; horizontal mode gets the same closure by fitting
    /// the residual acceleration out of the quiet tail (see
    /// `horizontalTailResidualBias`), which removes `½·b·T²` from the travel
    /// without touching the endpoint span itself.
    private func finishHorizontalRep() {
        let buffer = repBuffer
        let endIndex = min(motionEndIndex, buffer.count - 1)
        let quietUsed = repQuietSeconds
        let hasAxis = horizontalAxis != nil

        repPhase = 0
        isCapturingRep = false
        isArmed = false
        velocity = 0
        displacement = 0
        repBuffer = []
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        integratedVelocity = 0
        integratedPosition = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        rolloverOpenedSegment = false
        repConcentricFirst = false
        horizontalSmoothed = 0
        // Carry the quiet tail into the idle arming counter.
        quietSeconds = quietUsed
        if quietSeconds >= armingQuietTime { isArmed = true }

        guard hasAxis, endIndex >= 1 else {
            onDiscard?(.tooFewSamples(buffer.count))
            return
        }
        let window = Array(buffer[0...endIndex])
        let start = window[0].t
        let end = window[endIndex].t
        let duration = end - start

        guard duration <= maximumRepDuration else {
            onDiscard?(.tooLong(duration: duration))
            return
        }
        guard window.count >= minimumRepSamples else {
            onDiscard?(.tooFewSamples(window.count))
            return
        }

        // Position over the trimmed window (trapezoid on the velocity).
        var positions = [Double](repeating: 0, count: window.count)
        var previousTime = window[0].t
        for index in 1..<window.count {
            let step = max(0.002, window[index].t - previousTime)
            previousTime = window[index].t
            positions[index] = positions[index - 1]
                + 0.5 * (window[index - 1].v + window[index].v) * step
        }
        let rawTravel = positions[window.count - 1] - positions[0]

        // Residual-bias closure from the quiet tail.
        //
        // The window ends at the last *moving* sample, but the buffer keeps
        // appending the settle tail (1.2 s of stillness — `motionEndIndex` only
        // advances while the sled moves). At rest the true velocity is zero, so
        // whatever velocity is left in that tail is the residual zero-offset of
        // the frozen reference, and it ramps linearly: `v(t) = v_end + b·t`.
        // That leaked constant acceleration inflates the travel by `½·b·T²`
        // (28 mm for b = 0.04 m/s² over T = 1.2 s — 7% of a 0.4 m push), and it
        // does **not** cancel at the window endpoints: unlike the vertical path
        // there is no endpoint-line detrend here (for a monotonic push that
        // would zero out the travel being measured). Fitting the slope over the
        // tail and removing `½·b·T²` is the velocity closure the vertical path
        // gets implicitly from its two quiet window ends.
        //
        // `0` when the tail is unusable (fewer than 5 samples, e.g. a capture
        // that ended right at the movement): the raw endpoint span is reported.
        let residualBias = horizontalTailResidualBias(
            tail: Array(buffer[(endIndex + 1)...]),
            start: start
        )
        let travel = rawTravel - 0.5 * residualBias * duration * duration
        let signedDistance = travel * scale
        let distance = abs(signedDistance)
        let direction: Double = travel >= 0 ? 1 : -1

        var peak = 0.0
        for sample in window { peak = max(peak, abs(sample.v)) }
        peak *= scale
        let meanVelocity = duration > 0 ? distance / duration : 0

        guard distance >= minimumDistance, peak >= minimumPeakVelocity else {
            onDiscard?(.tooSmall(distance: distance, peak: peak))
            return
        }

        let accelerationScale = captureSensitivity * scale
        let waveform = window.enumerated().map { offset, sample in
            MFXRepSample(
                id: offset,
                timeOffset: sample.t - start,
                velocity: sample.v * scale,
                acceleration: sample.a * accelerationScale
            )
        }

        repCount += 1
        displacement = signedDistance
        velocity = 0

        let record = MFXRepRecord(
            index: repCount,
            startTime: start,
            endTime: end,
            meanVelocity: meanVelocity,
            distance: distance,
            peakVelocity: peak,
            sampleCount: window.count,
            waveform: waveform,
            descentDriveCycles: 1,
            direction: direction,
            meanPropulsiveVelocity: abs(meanVelocity),
            propulsiveTime: duration,
            concentricFirst: false
        )
        onRep?(record)
    }

    /// Reset the capture state after a mode switch, keeping the calibration and
    /// the gravity reference (the device has not moved). The horizontal axis is
    /// dropped because it belongs to the old mode's mounting.
    private func abortMovementForModeChange() {
        repPhase = 0
        isCapturingRep = false
        repBuffer = []
        motionEndIndex = 0
        integratedVelocity = 0
        integratedPosition = 0
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        velocity = 0
        displacement = 0
        previousLinear = 0
        smoothedAcceleration = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        rolloverOpenedSegment = false
        repConcentricFirst = false
        horizontalAxis = nil
        horizontalBias = [0, 0, 0]
        captureHorizontalBias = [0, 0, 0]
        horizontalBuffer = []
        horizontalAxisSum = [0, 0, 0]
        horizontalAxisSumTime = 0
        horizontalSmoothed = 0
    }

    // MARK: - Reset

    /// Forget everything (new session / new connection).
    public func reset() {
        gravity = nil
        lastSampleTime = 0
        hasLastSample = false
        lastGyroTime = nil
        gyroBias = [0, 0, 0]
        hasGyroSample = false
        calibrationSeconds = 0
        quietSeconds = 0
        smoothedAcceleration = 0
        restBias = 0
        liveQuietRun = 0
        previousLinear = 0
        sensitivity = 0.1
        repPhase = 0
        repBuffer = []
        motionEndIndex = 0
        integratedVelocity = 0
        integratedPosition = 0
        repQuietSeconds = 0
        candidateQuietSeconds = 0
        velocity = 0
        displacement = 0
        ascentSeen = false
        rolloverPending = false
        rolloverPendingSeconds = 0
        rolloverCandidate = false
        rolloverOpenedSegment = false
        repConcentricFirst = false
        isCapturingRep = false
        isCalibrated = false
        isArmed = false
        repCount = 0
        horizontalAxis = nil
        horizontalBias = [0, 0, 0]
        captureHorizontalBias = [0, 0, 0]
        horizontalBuffer = []
        horizontalAxisSum = [0, 0, 0]
        horizontalAxisSumTime = 0
        horizontalSmoothed = 0
    }

    /// Resume the stream after a wall-clock gap while keeping this session's
    /// rep numbering and configuration. The device packet clock can keep
    /// running across a phone-side gap (the 2026-12-28 deadlift capture had a
    /// 537 s gap with only 0.06 s of device time), so the engine does not know
    /// the stream was interrupted and keeps projecting against the stale bar
    /// orientation from before the gap: velocity ran to −345 m/s and the
    /// deadlift set produced no reps. (A gap in the packet clock itself would
    /// also arrive as a huge `dt`.) This forgets gravity, calibration,
    /// capture/candidate/settling state, gyro timing/bias and arming (exactly
    /// like `reset()`), then restores `repCount` so the next packets re-learn
    /// gravity in the new orientation and later reps continue the existing
    /// indices. Every configuration property (continuous reps, concentric-
    /// first, gyro scale/signs, accel gains, mode, gates, ...) is left
    /// untouched.
    public func resumeAfterStreamGap() {
        let preservedRepCount = repCount
        reset()
        repCount = preservedRepCount
    }

    /// Rodrigues rotation of a vector by a small rotation vector.
    private func rotate(_ vector: [Double], by rotation: [Double]) -> [Double] {
        guard vector.count == 3, rotation.count == 3 else { return vector }
        let angle = magnitude(rotation)
        guard angle > 1e-12 else { return vector }
        let axis = rotation.map { $0 / angle }
        let c = cos(angle)
        let s = sin(angle)
        let dot = axis[0] * vector[0] + axis[1] * vector[1] + axis[2] * vector[2]
        let cross = [
            axis[1] * vector[2] - axis[2] * vector[1],
            axis[2] * vector[0] - axis[0] * vector[2],
            axis[0] * vector[1] - axis[1] * vector[0]
        ]
        return [
            vector[0] * c + cross[0] * s + axis[0] * dot * (1 - c),
            vector[1] * c + cross[1] * s + axis[1] * dot * (1 - c),
            vector[2] * c + cross[2] * s + axis[2] * dot * (1 - c)
        ]
    }

    private func magnitude(_ values: [Double]) -> Double {
        values.reduce(0) { $0 + $1 * $1 }.squareRoot()
    }

    /// Dot product of two 3-vectors (0 when either is malformed).
    private func dot(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == 3, rhs.count == 3 else { return 0 }
        return lhs[0] * rhs[0] + lhs[1] * rhs[1] + lhs[2] * rhs[2]
    }

    /// Unit vector; returns the zero vector when the input is ~zero (the caller
    /// treats that as "no direction yet").
    private func normalize(_ vector: [Double]) -> [Double] {
        let length = magnitude(vector)
        guard length > 1e-9 else { return [0, 0, 0] }
        return vector.map { $0 / length }
    }
}

/// Errors raised when a recorded measurement configuration cannot be applied
/// to this engine. Replaying with an unknown algorithm version or a corrupted
/// snapshot must fail loudly rather than silently use today's defaults.
public enum MFXMeasurementConfigurationError: Error, LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case inconsistentConfigID
    case unsupportedProfile(String)
    case unknownMotionMode(String)
    case invalidValue(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let schema):
            return "unsupported measurement configuration schema \(schema)"
        case .inconsistentConfigID:
            return "measurement configuration contents do not match its configID"
        case .unsupportedProfile(let profile):
            return "unsupported measurement profile \(profile)"
        case .unknownMotionMode(let mode):
            return "unknown motion mode \(mode)"
        case .invalidValue(let detail):
            return "invalid measurement configuration: \(detail)"
        }
    }
}

extension MFXMotionEngine {
    /// Apply a recorded measurement configuration before feeding packets.
    ///
    /// Only the effective engine parameters are restored. Calibration
    /// descriptors (source, residual, timestamp, sample count) are retained in
    /// provenance for auditing but are not engine state. The method fails
    /// closed when the snapshot belongs to another algorithm version/profile,
    /// has a mismatched configID, or carries malformed values.
    public func apply(_ configuration: MFXMeasurementConfiguration) throws {
        guard configuration.schema == MFXMeasurementConfiguration.schemaVersion else {
            throw MFXMeasurementConfigurationError.unsupportedSchema(configuration.schema)
        }
        guard configuration.isConfigIDConsistent else {
            throw MFXMeasurementConfigurationError.inconsistentConfigID
        }
        guard let mode = MFXMotionMode(rawValue: configuration.motionMode) else {
            throw MFXMeasurementConfigurationError.unknownMotionMode(configuration.motionMode)
        }
        guard configuration.measurementProfileID ==
                MFXMeasurementConfiguration.profileID(for: configuration.motionMode) else {
            throw MFXMeasurementConfigurationError.unsupportedProfile(
                configuration.measurementProfileID
            )
        }
        guard configuration.gyroscopeAxisSigns.count == 3,
              configuration.gyroscopeAxisSigns.allSatisfy(\.isFinite),
              configuration.accelerometerAxisGains.count == 3,
              configuration.accelerometerAxisGains.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw MFXMeasurementConfigurationError.invalidValue(
                "axis signs/gains must contain three finite values"
            )
        }
        guard configuration.travelScale.isFinite, configuration.travelScale > 0,
              configuration.gyroscopeScale.isFinite, configuration.gyroscopeScale >= 0,
              configuration.plausibleGravityMinimum <= configuration.plausibleGravityMaximum else {
            throw MFXMeasurementConfigurationError.invalidValue(
                "travelScale, gyroscopeScale or plausible gravity range is invalid"
            )
        }

        self.motionMode = mode
        self.scale = configuration.travelScale
        self.gyroscopeEnabled = configuration.gyroscopeEnabled
        self.gyroscopeScale = configuration.gyroscopeScale
        self.gyroscopeAxisSigns = configuration.gyroscopeAxisSigns
        self.accelerometerAxisGains = configuration.accelerometerAxisGains
        self.quietThreshold = configuration.quietThreshold
        self.triggerThreshold = configuration.triggerThreshold
        self.velocityTrigger = configuration.velocityTrigger
        self.gravityTimeConstant = configuration.gravityTimeConstant
        self.calibrationDuration = configuration.calibrationDuration
        self.armingQuietTime = configuration.armingQuietTime
        self.gravityUpdateDelay = configuration.gravityUpdateDelay
        self.settleQuietTime = configuration.settleQuietTime
        self.continuousRepsEnabled = configuration.continuousRepsEnabled
        self.rolloverConfirmTime = configuration.rolloverConfirmTime
        self.concentricFirstAllowed = configuration.concentricFirstAllowed
        self.candidateQuietTimeout = configuration.candidateQuietTimeout
        self.biasTimeConstant = configuration.biasTimeConstant
        self.gyroscopeBiasTimeConstant = configuration.gyroscopeBiasTimeConstant
        self.gyroscopeStillGate = configuration.gyroscopeStillGate
        self.smoothingTimeConstant = configuration.smoothingTimeConstant
        self.maximumRepDuration = configuration.maximumRepDuration
        self.mergeVelocityGate = configuration.mergeVelocityGate
        self.minimumRepSamples = configuration.minimumRepSamples
        self.minimumDistance = configuration.minimumDistance
        self.minimumPeakVelocity = configuration.minimumPeakVelocity
        self.rolloverMinimumDistance = configuration.rolloverMinimumDistance
        self.rolloverQuietTopTime = configuration.rolloverQuietTopTime
        self.rolloverQuietTopVelocityFraction =
            configuration.rolloverQuietTopVelocityFraction
        self.reversalSplit = configuration.reversalSplit
        self.plausibleGravityRange =
            configuration.plausibleGravityMinimum...configuration.plausibleGravityMaximum
        self.gravityConstant = configuration.gravityConstant
        self.horizontalAxisLearnWindow = configuration.horizontalAxisLearnWindow
        self.horizontalAxisLearnTimeout = configuration.horizontalAxisLearnTimeout
        self.horizontalAxisLearnMinimum = configuration.horizontalAxisLearnMinimum
    }
}
