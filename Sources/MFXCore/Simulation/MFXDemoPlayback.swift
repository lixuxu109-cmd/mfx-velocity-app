import Foundation

/// Synthesises a realistic squat stream so the app can be demonstrated (and
/// the rep pipeline exercised) without the MFX hardware.
///
/// The generator emits the same 16-byte frame layout the placeholder parser
/// expects (two little-endian doubles: velocity, displacement), so demo data
/// travels the exact production path: client → parser → recorder → UI.
public final class MFXDemoPlayback {

    /// Frames per second of the synthetic stream (~60 Hz, close to an IMU stream).
    public static let sampleRate: Double = 60

    /// Length of one rest + squat cycle in seconds.
    private static let cycle: Double = 3.0
    /// Rest before the movement starts.
    private static let restLead: Double = 0.8
    /// Duration of the down-and-up movement.
    private static let movement: Double = 2.2
    /// Eccentric depth of the squat in metres.
    private static let depth: Double = 0.55

    private let emit: (Data) -> Void
    private var timer: DispatchSourceTimer?
    private var elapsed: Double = 0
    private var startedAt: Date?

    public init(emit: @escaping (Data) -> Void) {
        self.emit = emit
    }

    public var isRunning: Bool { timer != nil }

    public func start() {
        guard timer == nil else { return }
        elapsed = 0
        startedAt = Date()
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
        // Follow the wall clock: a coalesced timer tick must not stretch the
        // synthetic reps in time (the app shows real durations).
        guard let startedAt else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        let sample = Self.sample(at: elapsed)
        emit(Self.frame(velocity: sample.velocity, displacement: sample.displacement))
    }

    // MARK: - Kinematics

    /// Squat kinematics for a given time: a rest period, then a smooth
    /// eccentric down / concentric up movement, then rest again.
    /// Displacement is relative to the standing position (down is negative).
    public static func sample(at time: Double) -> (velocity: Double, displacement: Double) {
        let phase = time.truncatingRemainder(dividingBy: cycle)

        guard phase >= restLead else {
            // Standing still, with a whisper of sensor noise.
            return (velocity: 0.003 * sin(time * 5.1), displacement: 0.001 * sin(time * 2.3))
        }

        let u = (phase - restLead) / movement
        guard u < 1 else {
            return (velocity: 0.0, displacement: 0.0)
        }

        let angle = Double.pi * u
        let displacement = -depth * sin(angle)
        // d/dt of the displacement curve, in metres per second.
        let velocity = -depth * Double.pi / movement * cos(angle)
        // Small deterministic wobble keeps the stream from looking synthetic.
        let wobble = 0.02 * sin(time * 23.0) + 0.01 * sin(time * 7.0)
        return (velocity: velocity + wobble, displacement: displacement + 0.002 * sin(time * 11.0))
    }

    // MARK: - Frame encoding

    /// Encode one frame in the placeholder wire format (16 bytes, two LE doubles).
    public static func frame(velocity: Double, displacement: Double) -> Data {
        var buffer = Data(capacity: 16)
        var v = velocity.bitPattern.littleEndian
        var d = displacement.bitPattern.littleEndian
        withUnsafeBytes(of: &v) { buffer.append(contentsOf: $0) }
        withUnsafeBytes(of: &d) { buffer.append(contentsOf: $0) }
        return buffer
    }
}
