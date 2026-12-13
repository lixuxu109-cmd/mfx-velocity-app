import Foundation

/// Converts raw BLE payloads into `VelocityReading` / `DistanceReading`.
///
/// **REVERSE-ENGINEERING HOOK.**
/// The byte layout below is a documented guess based on common IMU-stream
/// conventions. Once the device is available, run the sniffing session
/// (see REVERSE_ENGINEERING.md) and replace this implementation with the
/// confirmed frame format. The rest of the app is untouched.
public protocol MFXDataParser: AnyObject {
    /// Parse one raw notification payload.
    /// Returns nil when the payload is a header/keep-alive frame with no sample.
    func parse(_ data: Data) -> (velocity: VelocityReading, distance: DistanceReading)?
}

/// Placeholder parser: expects little-endian doubles for velocity (m/s)
/// and cumulative displacement (m) at offsets 0 and 8.
public final class MFXPlaceholderParser: MFXDataParser {
    /// Frames shorter than this are treated as headers, not samples.
    private let minFrameLength = 16

    public init() {}

    public func parse(_ data: Data) -> (velocity: VelocityReading, distance: DistanceReading)? {
        guard data.count >= minFrameLength else { return nil }
        let velocity = data.withUnsafeBytes { raw -> Double in
            raw.loadUnaligned(fromByteOffset: 0, as: Double.self)
        }
        let displacement = data.withUnsafeBytes { raw -> Double in
            raw.loadUnaligned(fromByteOffset: 8, as: Double.self)
        }
        let now = Date()
        return (
            velocity: VelocityReading(timestamp: now, velocity: velocity),
            distance: DistanceReading(timestamp: now, displacement: displacement)
        )
    }
}
