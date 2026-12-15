import Foundation

/// Synthesises a realistic squat stream so the app can be demonstrated (and
/// the rep pipeline exercised) without the MFX hardware.
///
/// It emits the same 20-byte accelerometer packets the sensor sends (packet
/// counter + three (X, Y, Z) samples in 0.1 mg LSB, see `MFXProtocol`), so demo
/// data travels the exact production path: client → engine → UI. The waveform
/// is the one the validated web prototype used: a tilted resting gravity
/// vector, a fast drop, a slower drive back, then rest.
public final class MFXDemoPlayback {

    /// Packets per second (the hardware streams at 22–33 Hz).
    public static let sampleRate: Double = 25

    /// Length of one rest + squat + settle cycle in seconds.
    public static let cycle: Double = 6.2
    /// Quiet lead-in: long enough for the engine to learn gravity (1.2 s) and
    /// arm the trigger (0.6 s).
    static let leadQuiet: Double = 2.0
    /// Down-and-up movement.
    private static let movement: Double = 3.0
    /// Resting gravity vector in LSB, as measured on a real unit clamped to a
    /// bar (≈1.39 g in LSB terms, tilted: the vertical axis dominates channel 2).
    /// The magnitude matters: the engine calibrates its sensitivity from it
    /// (s = 981/|g| mg/LSB), exactly as it does on hardware.
    public static let restingGravity: [Double] = [-5400, 500, 12800]

    private let emit: (Data) -> Void
    private var timer: DispatchSourceTimer?
    private var startedAt: Date?
    private var counter: UInt16 = 0
    private var emittedSamples = 0

    public init(emit: @escaping (Data) -> Void) {
        self.emit = emit
    }

    public var isRunning: Bool { timer != nil }

    public func start() {
        guard timer == nil else { return }
        startedAt = Date()
        counter = 0
        emittedSamples = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now(),
            repeating: 1.0 / Self.sampleRate,
            leeway: .milliseconds(4)
        )
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        startedAt = nil
    }

    private func tick() {
        // Follow the wall clock and catch up when the timer is coalesced: each
        // emitted packet carries the sample for its own synthetic time, so the
        // waveform is not stretched or skipped while the device clock (packet
        // counter) stays aligned with real time even across a stall.
        guard let startedAt else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        while Double(emittedSamples + 1) / Self.sampleRate <= elapsed {
            emittedSamples += 1
            let syntheticTime = Double(emittedSamples) / Self.sampleRate
            let sample = Self.sample(at: syntheticTime)
            counter &+= 1
            emit(MFXProtocol.encodeAccelerometer(
                counter: counter,
                x: sample.x,
                y: sample.y,
                z: sample.z
            ))
        }
    }

    // MARK: - Kinematics

    /// Movement profile in LSB, relative to the resting gravity: a short drop
    /// impulse, an unaccelerated coast down, a drive impulse that reverses the
    /// bar, a coast up, and a brake that stops it at the top. This is the shape
    /// a real IMU trace has (hard turnaround shocks, near-zero coast), and it
    /// produces a squat around 0.5 m of travel at ~0.5 m/s mean velocity.
    static func movementProfile(at u: Double) -> Double {
        func shock(_ start: Double, _ duration: Double, _ amplitude: Double) -> Double {
            guard u >= start, u < start + duration else { return 0 }
            return amplitude * sin((u - start) / duration * Double.pi)
        }
        // Sign convention of the engine: positive `vertical` acceleration is
        // up (concentric), negative is down (eccentric). The squat starts with
        // a downward acceleration, reverses, then brakes at the top.
        // Long enough (0.20–0.30 s) that the shape survives 25–35 Hz sampling.
        return shock(0.00, 0.22, -15000)     // drop: builds downward velocity
            + shock(0.55, 0.28, 19000)       // drive: brake, then reverse upward
            + shock(1.30, 0.30, -9000)       // stop at the top
    }

    /// One (X, Y, Z) sample in LSB for a given time, in device-fixed axes: only
    /// the first channel carries the movement, all three carry gravity.
    public static func sample(at time: Double) -> (x: Double, y: Double, z: Double) {
        let phase = time.truncatingRemainder(dividingBy: cycle)
        var vertical = 40 * sin(time * 30)  // sensor noise at rest

        if phase >= leadQuiet, phase < leadQuiet + movement {
            vertical += movementProfile(at: phase - leadQuiet)
        } else if phase >= leadQuiet + movement {
            vertical = 40 * sin(phase * 24)
        }

        // The bar moves along the sensor's measuring axis, which on a real
        // mount is the gravity direction: the movement is added along that
        // unit vector so the engine's projection sees the full amplitude.
        let norm = (restingGravity[0] * restingGravity[0]
            + restingGravity[1] * restingGravity[1]
            + restingGravity[2] * restingGravity[2]).squareRoot()
        return (
            x: restingGravity[0] + vertical * restingGravity[0] / norm,
            y: restingGravity[1] + vertical * restingGravity[1] / norm,
            z: restingGravity[2] + vertical * restingGravity[2] / norm
        )
    }
}