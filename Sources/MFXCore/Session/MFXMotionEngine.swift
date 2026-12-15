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
        descentDriveCycles: Int = 1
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
    }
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
    /// Smallest peak concentric velocity (m/s) that counts as a rep.
    public var minimumPeakVelocity: Double = 0.12
    /// Resting |g| range that makes a unit calibration plausible, in LSB.
    public var plausibleGravityRange: ClosedRange<Double> = 3000...20000
    /// Standard gravity, m/s².
    public var gravityConstant: Double = 9.80665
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

    /// 0 = idle, 1 = candidate motion (not yet a rep), 2 = capturing a rep.
    private var repPhase = 0
    private var repBuffer: [(t: TimeInterval, a: Double, v: Double)] = []
    /// Index of the last sample in `repBuffer` that was outside the rest band.
    private var motionEndIndex = 0
    private var integratedVelocity: Double = 0
    private var integratedPosition: Double = 0
    private var repQuietSeconds: Double = 0
    private var candidateQuietSeconds: Double = 0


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
                currentGravity[i] += (channels[i] - currentGravity[i]) * (dt / gravityTimeConstant)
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
        let gravityMagnitude = max(magnitude(g), 1)
        let up = [g[0] / gravityMagnitude, g[1] / gravityMagnitude, g[2] / gravityMagnitude]

        // Live (rest-tracking) projection, used for arming and for the settle
        // detector. It keeps following gravity/bias during quiet periods so the
        // bar is recognised as at rest after every movement.
        var liveLinear = 0.0
        for i in 0..<3 {
            liveLinear += (channels[i] - g[i]) * up[i]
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
                currentGravity[i] += (channels[i] - currentGravity[i]) * (dt / gravityTimeConstant)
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
                raw += (channels[i] - captureGravity[i]) * (captureGravity[i] / cgMag)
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
        guard integratedVelocity <= -velocityTrigger || linear <= -triggerThreshold else {
            return
        }
        repPhase = 2
        isCapturingRep = true
        candidateQuietSeconds = 0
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
                    return
                }
            } else {
                candidateQuietSeconds = 0
                quietSeconds = 0
            }
            promoteIfTriggered(linear: linear)
            return
        }

        // Capturing a promoted rep.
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

    private func finishRep() {
        let buffer = repBuffer
        let endIndex = min(motionEndIndex, buffer.count - 1)
        let quietUsed = repQuietSeconds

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
        // Carry the quiet tail into the idle arming counter.
        quietSeconds = quietUsed
        if quietSeconds >= armingQuietTime { isArmed = true }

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

        // Position over the trimmed window (trapezoid on velocity).
        var positions = [Double](repeating: 0, count: window.count)
        var last = window[0].t
        for index in 1..<window.count {
            let step = max(0.002, window[index].t - last)
            last = window[index].t
            positions[index] = positions[index - 1]
                + 0.5 * (window[index - 1].v + window[index].v) * step
        }

        // Detrend between the rest endpoints to remove residual drift.
        let count = positions.count
        let firstPosition = positions[0]
        let lastPosition = positions[count - 1]
        let span = Double(max(count - 1, 1))
        let detrended = positions.enumerated().map { index, value -> Double in
            value - (firstPosition + (lastPosition - firstPosition) * Double(index) / span)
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

        guard distance >= minimumDistance, peak >= minimumPeakVelocity else {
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
            descentDriveCycles: mergeCycles
        )
        onRep?(record)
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
        isCapturingRep = false
        isCalibrated = false
        isArmed = false
        repCount = 0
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
}