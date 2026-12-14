import Foundation

/// One sample of a rep's waveform, kept for the post-session review screen.
public struct MFXRepSample: Equatable, Sendable, Identifiable {
    public let id: Int
    /// Seconds since the start of the detection window (first sample = 0).
    public let timeOffset: TimeInterval
    /// Bar velocity in m/s (signed: + concentric).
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
    /// Timestamp of the detection trigger (start of the rep window).
    public let startTime: TimeInterval
    /// Timestamp at which the bar came back to rest.
    public let endTime: TimeInterval
    /// Mean concentric velocity in m/s (the "mean velocity" VBT convention).
    public let meanVelocity: Double
    /// Range of motion in metres (descent to drive, from the detrended
    /// integrated position).
    public let distance: Double
    /// Peak concentric velocity in m/s.
    public let peakVelocity: Double
    /// Packets that contributed to the rep window.
    public let sampleCount: Int
    /// Velocity/acceleration trace of the rep (oldest first), for the review UI.
    public let waveform: [MFXRepSample]
    /// Descent→drive cycles found inside the window. 1 = a single rep;
    /// 2 or more would have been discarded as merged, so a kept rep should be 1
    /// (0 when the movement never crossed the velocity gate).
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
/// This is a Swift port of the engine that was validated against the vendor
/// app and against slow-motion video in the web prototype
/// (`mfx-web/mfx.html`). The physics is deliberately the same:
///
/// 1. **Gravity tracking** — an EMA of the raw acceleration gives the current
///    gravity vector; it is frozen while the bar moves so a hard pull cannot
///    pollute the reference direction.
/// 2. **Projection** — linear acceleration is the raw vector minus gravity,
///    projected onto the (inverted) resting gravity direction, so the sign is
///    "up = concentric".
/// 3. **High-pass + smoothing** — removes the slow offset left by the gravity
///    estimate and temperature drift.
/// 4. **Integration with ZUPT** — velocity integrates the linear acceleration;
///    while at rest it is decayed to zero (zero-velocity update), which keeps
///    the drift of a double integration in check.
/// 5. **Rep detection** — arm after a quiet dwell, trigger on a strong
///    vertical acceleration, settle after the bar has been quiet for a while,
///    then detrend the integrated position between its endpoints (both ends
///    are at rest) and report mean concentric velocity + range of motion.
///
/// All callers feed `ingest(packet:at:)`; the engine publishes live values for
/// the UI and hands finished reps to `onRep`.
public final class MFXMotionEngine {

    // MARK: Tuning (identical to the validated JS engine)

    /// Vertical acceleration that arms the trigger, in LSB (0.1 mg → 0.3 g).
    public var triggerThreshold: Double = 3000
    /// "At rest" band, in LSB (0.08 g).
    public var quietThreshold: Double = 800
    /// Gravity EMA time constant, seconds.
    public var gravityTimeConstant: Double = 0.5
    /// High-pass time constant for the slow drift estimate, seconds.
    public var highPassTimeConstant: Double = 1.0
    /// Zero-velocity decay time constant, seconds.
    public var zeroVelocityTimeConstant: Double = 2.0
    /// After this much continuous quiet the velocity is hard-zeroed. The plain
    /// exponential decay is too slow: a few tenths of a m/s of integration
    /// residual survive the settle window and integrate into a phantom
    /// displacement (0.2–0.4 m), which also dilutes the mean velocity.
    public var hardZeroQuietTime: Double = 0.25
    /// Gravity learning duration before reps can trigger, in seconds. Time
    /// based (not a sample count) so the warm-up is identical at 22 Hz and at
    /// 100 Hz — a sample count would end 3× earlier once the app feeds all
    /// three samples a packet carries, and a handling bump would trigger.
    public var calibrationDuration: Double = 1.2
    /// Quiet time required before a movement can trigger, seconds.
    public var armingQuietTime: Double = 0.6
    /// Quiet time that closes a rep, seconds.
    public var settleQuietTime: Double = 0.8
    /// Single-pole smoothing time constant of the linear acceleration, in
    /// seconds (0.35 per-sample at 25 Hz). Expressed as a time constant so the
    /// response does not change when the sample rate does — the app feeds
    /// 66–100 Hz, where a fixed per-sample alpha would filter 3× faster.
    public var smoothingTimeConstant: Double = 0.0926
    /// Longer detections are discarded as non-rep movement, seconds.
    public var maximumRepDuration: Double = 6.0
    /// Descent→drive velocity that counts as a rep cycle, m/s.
    public var mergeVelocityGate: Double = 0.3
    /// Fewest packets a rep may contain.
    public var minimumRepSamples = 12
    /// Smallest travel (metres) that counts as a rep. A handling bump can
    /// clear the trigger threshold but only produces a few centimetres; the
    /// gate drops it after settlement instead of loosening the trigger.
    public var minimumDistance: Double = 0.08
    /// Smallest peak concentric velocity (m/s) that counts as a rep.
    public var minimumPeakVelocity: Double = 0.12
    /// Resting |g| range that makes a unit calibration plausible, in LSB.
    public var plausibleGravityRange: ClosedRange<Double> = 3000...20000
    /// Gain applied to every published velocity / displacement / position.
    /// 1.0 = as-measured; a tape-measured travel calibration sets it to
    /// `trueDistance / measuredDistance`, which also corrects velocity (a
    /// scale error in the accelerometer scales the integral, not the timing).
    public var scale: Double = 1.0

    // MARK: Output

    /// Called for every accepted rep (main-thread safe as long as the caller
    /// feeds frames on one queue — the BLE client delivers on `.main`).
    public var onRep: ((MFXRepRecord) -> Void)?
    /// Called when a detected movement is rejected.
    public var onDiscard: ((MFXRepDiscardReason) -> Void)?

    /// Signed instantaneous velocity in m/s; positive = concentric.
    public private(set) var velocity: Double = 0
    /// Integrated displacement since the rep started, in metres.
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
    private var restDirection: [Double]?
    private var lastSampleTime: TimeInterval = 0
    private var calibrationSeconds: Double = 0
    private var quietSeconds: Double = 0
    private var smoothedAcceleration: Double = 0
    private var driftBaseline: Double = 0
    private var integratedVelocity: Double = 0
    private var integratedPosition: Double = 0
    /// Acceleration of the previous sample, for trapezoidal integration.
    private var previousLinear: Double = 0
    /// Continuous quiet time inside the rep (drives the hard zero-velocity update).
    private var stillSeconds: Double = 0
    private var repPhase = 0
    private var repStart: TimeInterval = 0
    private var repWindowStart: TimeInterval = 0
    private var repQuietSeconds: Double = 0
    private var sensitivity: Double = 0.1
    private var restingMagnitudes: [Double] = []
    private var repBuffer: [(t: TimeInterval, a: Double, v: Double)] = []

    private static let restingMagnitudeSamples = 300
    private static let restingMagnitudeMinimum = 30
    private static let gravityToMetresPerSecondSquared = 0.00981

    public init() {}

    // MARK: - Ingestion

    /// Feed one accelerometer packet. `time` must be monotonic, in seconds.
    public func ingest(_ packet: MFXProtocol.AccelerometerPacket, at time: TimeInterval) {
        ingest(axes: packet.axes, at: time)
    }

    /// Feed one averaged (x, y, z) sample in LSB. Split out from the packet
    /// form so tests and tools can drive the engine directly.
    public func ingest(axes channels: [Double], at time: TimeInterval) {
        guard channels.count == 3 else { return }

        let dt = max(0.02, time - lastSampleTime)
        let previousTime = lastSampleTime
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
            restingMagnitudes.append(magnitude(channels))
            if restingMagnitudes.count > Self.restingMagnitudeSamples {
                restingMagnitudes.removeFirst()
            }
            calibrationSeconds += dt
            if calibrationSeconds >= calibrationDuration {
                restDirection = currentGravity
                isCalibrated = true
            }
            return
        }

        guard let rest = restDirection else { return }
        let restNorm = max(magnitude(rest), 0.0001)

        // Linear acceleration projected onto the gravity direction.
        var linear = 0.0
        for i in 0..<3 {
            linear += (channels[i] - currentGravity[i]) * (-rest[i] / restNorm)
        }

        // Keep tracking gravity only while at rest, so a hard pull does not
        // corrupt the reference direction.
        if abs(linear) <= quietThreshold {
            for i in 0..<3 {
                currentGravity[i] += (channels[i] - currentGravity[i]) * (dt / gravityTimeConstant)
            }
            gravity = currentGravity
        }

        // Remove the slow drift, then smooth.
        let drift = driftBaseline + (dt / highPassTimeConstant) * (linear - driftBaseline)
        driftBaseline = drift
        linear -= drift
        let smoothingAlpha = 1 - exp(-dt / smoothingTimeConstant)
        linear = smoothedAcceleration + smoothingAlpha * (linear - smoothedAcceleration)
        smoothedAcceleration = linear


        switch repPhase {
        case 0:
            handleIdle(linear: linear, at: time, dt: dt, channels: channels, previousTime: previousTime)
        default:
            handleMoving(linear: linear, at: time, dt: dt)
        }
    }

    private func handleIdle(
        linear: Double,
        at time: TimeInterval,
        dt: Double,
        channels: [Double],
        previousTime: TimeInterval
    ) {
        if abs(linear) > triggerThreshold, isArmed {
            // Start a rep: anchor gravity for this rep, then calibrate the
            // sensitivity from the resting |g| (units differ per mounting).
            if let currentGravity = gravity {
                restDirection = currentGravity
                let gravityMagnitude = magnitude(currentGravity)
                if plausibleGravityRange.contains(gravityMagnitude) {
                    sensitivity = 981 / gravityMagnitude
                } else {
                    sensitivity = 0.1
                }
            }
            if restingMagnitudes.count < Self.restingMagnitudeMinimum {
                // Only a confidence warning: the anchor is per-rep by design.
            }
            repPhase = 1
            repStart = time
            repWindowStart = previousTime > 0 ? previousTime : time
            repQuietSeconds = 0
            stillSeconds = 0
            driftBaseline = 0
            integratedVelocity = 0
            integratedPosition = 0
            previousLinear = linear
            repBuffer = [(t: repWindowStart, a: 0, v: 0), (t: time, a: linear, v: 0)]
            isArmed = false
            isCapturingRep = true
            velocity = 0
            displacement = 0
            return
        }

        if abs(linear) <= quietThreshold {
            quietSeconds += dt
            restingMagnitudes.append(magnitude(channels))
            if restingMagnitudes.count > Self.restingMagnitudeSamples {
                restingMagnitudes.removeFirst()
            }
        } else {
            quietSeconds = 0
        }
        if quietSeconds >= armingQuietTime {
            isArmed = true
        }
        velocity = 0
        displacement = 0
    }

    private func handleMoving(linear: Double, at time: TimeInterval, dt: Double) {
        // Trapezoidal integration: the mean of the two endpoint accelerations
        // for velocity, then the mean of the two endpoint velocities for
        // position. Rectangle integration is first-order; at 66–100 Hz this
        // cuts the integration error by roughly another order of magnitude.
        let velocityBefore = integratedVelocity
        let accelerationScale = sensitivity * Self.gravityToMetresPerSecondSquared
        integratedVelocity += 0.5 * (previousLinear + linear) * dt * accelerationScale
        previousLinear = linear

        if abs(linear) <= quietThreshold {
            // Zero-velocity update while the bar sits still: decay first, then
            // clamp to zero once it has clearly stopped.
            stillSeconds += dt
            if stillSeconds >= hardZeroQuietTime {
                integratedVelocity = 0
            } else {
                integratedVelocity *= exp(-dt / zeroVelocityTimeConstant)
            }
            repQuietSeconds += dt
        } else {
            stillSeconds = 0
            repQuietSeconds = 0
        }

        integratedPosition += 0.5 * (velocityBefore + integratedVelocity) * dt

        repBuffer.append((t: time, a: linear, v: integratedVelocity))
        velocity = integratedVelocity * scale
        displacement = integratedPosition * scale

        if repQuietSeconds > settleQuietTime {
            finishRep(at: time)
        }
    }

    // MARK: - Rep settlement

    private func finishRep(at endTime: TimeInterval) {
        let buffer = repBuffer
        let start = repStart
        let count = buffer.count
        let duration = endTime - (buffer.first?.t ?? start)

        repBuffer = []
        repPhase = 0
        repQuietSeconds = 0
        stillSeconds = 0
        smoothedAcceleration = 0
        quietSeconds = 0
        isArmed = false
        isCapturingRep = false
        velocity = 0

        guard duration <= maximumRepDuration else {
            displacement = 0
            onDiscard?(.tooLong(duration: duration))
            return
        }
        guard count >= minimumRepSamples else {
            displacement = 0
            onDiscard?(.tooFewSamples(count))
            return
        }

        // Two descent→drive cycles in one window means the rest between two
        // reps was shorter than the settle gate — the record is not one rep.
        var mergeCycles = 0
        var inDescent = false
        for sample in buffer {
            if sample.v <= -mergeVelocityGate {
                inDescent = true
            } else if sample.v >= mergeVelocityGate, inDescent {
                mergeCycles += 1
                inDescent = false
            }
        }
        guard mergeCycles < 2 else {
            displacement = 0
            onDiscard?(.mergedCycles(mergeCycles))
            return
        }

        // Integrate position over the settlement window only.
        var positions: [Double] = []
        var velocities: [Double] = []
        var position = 0.0
        var last = repWindowStart
        for sample in buffer {
            guard sample.t >= repWindowStart, sample.t <= endTime else { continue }
            let step = max(0.02, sample.t - last)
            last = sample.t
            position += sample.v * step
            positions.append(position)
            velocities.append(sample.v)
        }
        guard positions.count >= 2 else {
            displacement = 0
            onDiscard?(.tooFewSamples(positions.count))
            return
        }

        // Detrend between the endpoints (both are at rest) to kill the
        // residual integration drift.
        let first = positions[0]
        let lastPosition = positions[positions.count - 1]
        let span = Double(positions.count - 1)
        let detrended = positions.enumerated().map { index, value -> Double in
            value - (first + (lastPosition - first) * Double(index) / span)
        }

        // Concentric phase = the biggest rise of the position curve (the
        // ascending limb). Two shapes must both work:
        //   * top → bottom → top (the descent crossed the trigger threshold),
        //   * bottom → top → bottom (it did not; the window starts at the drive).
        // Anchoring on "the first upward velocity zero crossing" mis-fires on
        // the second shape (the leading 0→positive sample looks like a bottom)
        // and averages the return + settle tail into the mean velocity.
        // Taking the global maximum mis-fires on the first shape when the
        // window starts at the top (the maximum is sample 0). The maximum
        // draw-up between any valley and a later summit is the one definition
        // that gives the real ascending limb in both cases.
        var valleyIndex = 0
        var bottom = 0
        var summit = 0
        var bestRise = 0.0
        for index in 1..<detrended.count {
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
            // No rise at all (monotonic record): fall back to every positive
            // sample rather than reporting a zero rep.
            bottom = 0
            summit = detrended.count - 1
        }

        var velocitySum = 0.0
        var velocitySamples = 0
        var peak = 0.0
        for index in (bottom + 1)...summit where velocities[index] > 0 {
            velocitySum += velocities[index]
            velocitySamples += 1
            peak = max(peak, velocities[index])
        }
        peak *= scale
        let meanVelocity = (velocitySamples > 0 ? velocitySum / Double(velocitySamples) : 0) * scale

        var lowest = 0.0
        var highest = 0.0
        for value in detrended {
            lowest = min(lowest, value)
            highest = max(highest, value)
        }
        let rangeOfMotion = (highest - lowest) * scale

        // Keep the trace for the review screen: sample times relative to the
        // trigger, velocity as integrated (already ZUPT-decayed), acceleration
        // converted from LSB to m/s².
        let accelerationScale = sensitivity * Self.gravityToMetresPerSecondSquared
        let waveform = buffer.enumerated().map { offset, sample in
            MFXRepSample(
                id: offset,
                timeOffset: sample.t - repWindowStart,
                velocity: sample.v * scale,
                acceleration: sample.a * accelerationScale * scale
            )
        }

        guard rangeOfMotion >= minimumDistance, peak >= minimumPeakVelocity else {
            displacement = 0
            onDiscard?(.tooSmall(distance: rangeOfMotion, peak: peak))
            return
        }

        repCount += 1
        if let currentGravity = gravity {
            restDirection = currentGravity
        }
        displacement = rangeOfMotion
        velocity = 0

        let record = MFXRepRecord(
            index: repCount,
            startTime: start,
            endTime: endTime,
            meanVelocity: meanVelocity,
            distance: rangeOfMotion,
            peakVelocity: peak,
            sampleCount: count,
            waveform: waveform,
            descentDriveCycles: mergeCycles
        )
        onRep?(record)
    }

    // MARK: - Reset

    /// Forget everything (new session / new connection).
    public func reset() {
        gravity = nil
        restDirection = nil
        lastSampleTime = 0
        calibrationSeconds = 0
        quietSeconds = 0
        smoothedAcceleration = 0
        driftBaseline = 0
        integratedVelocity = 0
        integratedPosition = 0
        repPhase = 0
        repStart = 0
        repWindowStart = 0
        repQuietSeconds = 0
        stillSeconds = 0
        sensitivity = 0.1
        restingMagnitudes = []
        repBuffer = []
        velocity = 0
        displacement = 0
        isCapturingRep = false
        isCalibrated = false
        isArmed = false
        repCount = 0
    }

    private func magnitude(_ values: [Double]) -> Double {
        values.reduce(0) { $0 + $1 * $1 }.squareRoot()
    }
}