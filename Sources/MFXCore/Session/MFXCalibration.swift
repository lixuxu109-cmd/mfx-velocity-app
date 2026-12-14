import Foundation

/// Per-unit travel calibration.
///
/// The accelerometer's effective scale depends on the unit, the mounting angle
/// and the temperature; the motion engine can only estimate it from gravity
/// (s = 981/|g|), which leaves a few percent of error — exactly the error that
/// matters when the user cares about millimetres. Measuring one known travel
/// with a tape measure and storing the ratio removes that bias:
///
///     scale = trueDistance / measuredDistance
///
/// The same factor is applied to velocity, because a gain error in the
/// accelerometer scales the integral (/), not the timing.
public struct MFXCalibration: Codable, Equatable, Sendable {
    /// Gain applied to velocity / displacement. 1 = as measured.
    public var scale: Double
    /// Tape-measured travel the scale was derived from, in metres.
    public var trueDistance: Double?
    /// What the app measured for that travel before the correction, in metres.
    public var measuredDistance: Double?
    public var calibratedAt: Date?
    /// How many reps the measured distance was based on.
    public var sampleCount: Int?

    public init(
        scale: Double = 1,
        trueDistance: Double? = nil,
        measuredDistance: Double? = nil,
        calibratedAt: Date? = nil,
        sampleCount: Int? = nil
    ) {
        self.scale = scale
        self.trueDistance = trueDistance
        self.measuredDistance = measuredDistance
        self.calibratedAt = calibratedAt
        self.sampleCount = sampleCount
    }

    public var isCalibrated: Bool {
        trueDistance != nil && abs(scale - 1) > 0.0001
    }

    /// Residual error of the reference measurement after applying the scale.
    public var residualError: Double? {
        guard let trueDistance, let measuredDistance, scale > 0 else { return nil }
        return measuredDistance * scale - trueDistance
    }
}

/// Persists one `MFXCalibration` per device name.
public enum MFXCalibrationStore {

    static let keyPrefix = "com.mfx.calibration."

    public static func key(for device: String?) -> String {
        let name = (device?.isEmpty == false ? device! : "default")
        return keyPrefix + name
    }

    public static func load(device: String?, defaults: UserDefaults = .standard) -> MFXCalibration {
        guard let data = defaults.data(forKey: key(for: device)),
              let calibration = try? JSONDecoder().decode(MFXCalibration.self, from: data)
        else {
            return MFXCalibration()
        }
        return calibration
    }

    public static func save(
        _ calibration: MFXCalibration,
        device: String?,
        defaults: UserDefaults = .standard
    ) {
        guard let data = try? JSONEncoder().encode(calibration) else { return }
        defaults.set(data, forKey: key(for: device))
    }

    public static func reset(device: String?, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: device))
    }
}
