import Foundation

/// Result of a controlled-tilt gyroscope calibration.
///
/// The sensor is held level for ~2 s, then rolled about its long axis to
/// roughly 30° and held. The accelerometer gives the gravity direction in the
/// two poses, and the gyroscope integrates the rotation between them. The
/// fitted scale is in degrees/second per raw EA04 LSB.
public struct MFXGyroCalibrationResult: Codable, Equatable, Sendable {
    public let scale: Double
    public let residualDegrees: Double
    public let angleDegrees: Double
    public let calibratedAt: Date
    public let sampleCount: Int
    /// Per-axis sign applied to the raw EA04 readings. Optional so that a
    /// calibration saved before this field existed still decodes (missing key
    /// → nil → the engine keeps its default `[+1, +1, +1]`).
    public let axisSigns: [Double]?
    /// Resting gyroscope offset in raw LSB, if the fit produced one.
    public let biasLSB: [Double]?
    /// Per-axis accelerometer gain correction (x, y, z) measured from the
    /// same controlled roll (raw |a| differs between axes by ~10%; see the
    /// engine's `accelerometerAxisGains`). Optional: old calibration files
    /// decode with nil and the engine keeps the identity gains.
    public let accelerometerAxisGains: [Double]?
    /// `app-5s` for the guided in-app tilt, `offline-fit` for a
    /// `Tools/gyro_calibrate.py` fit imported through Documents.
    public let source: String?

    public init(
        scale: Double,
        residualDegrees: Double,
        angleDegrees: Double,
        calibratedAt: Date = Date(),
        sampleCount: Int = 0,
        axisSigns: [Double]? = nil,
        biasLSB: [Double]? = nil,
        accelerometerAxisGains: [Double]? = nil,
        source: String? = nil
    ) {
        self.scale = scale
        self.residualDegrees = residualDegrees
        self.angleDegrees = angleDegrees
        self.calibratedAt = calibratedAt
        self.sampleCount = sampleCount
        self.axisSigns = axisSigns
        self.biasLSB = biasLSB
        self.accelerometerAxisGains = accelerometerAxisGains
        self.source = source
    }

    /// A usable calibration must have moved enough and left a small residual.
    public var isValid: Bool {
        scale >= 0.001 && scale <= 0.2
            // The original in-app path rolls ~30°; a controlled roll on the
            // barbell reaches ~90° and is a better calibration pose (more
            // signal, less relative error). Accept both.
            && angleDegrees >= 5 && angleDegrees <= 120
            && residualDegrees <= 2
            && (axisSigns == nil || axisSigns?.count == 3)
            && (accelerometerAxisGains == nil
                || (accelerometerAxisGains?.count == 3
                    && accelerometerAxisGains!.allSatisfy { $0 >= 0.5 && $0 <= 2.0 }))
    }
}

/// Rises the gravity vector by a small rotation vector (Rodrigues).
private func rotateGravity(_ v: [Double], by w: [Double], dt: Double) -> [Double] {
    let angle = (w[0] * w[0] + w[1] * w[1] + w[2] * w[2]).squareRoot() * dt
    guard angle > 1e-15 else { return v }
    let magnitude = angle / dt
    let axis = w.map { $0 / magnitude }
    let c = cos(angle), s = sin(angle)
    let dot = axis[0] * v[0] + axis[1] * v[1] + axis[2] * v[2]
    let cross = [
        axis[1] * v[2] - axis[2] * v[1],
        axis[2] * v[0] - axis[0] * v[2],
        axis[0] * v[1] - axis[1] * v[0]
    ]
    return [
        v[0] * c + cross[0] * s + axis[0] * dot * (1 - c),
        v[1] * c + cross[1] * s + axis[1] * dot * (1 - c),
        v[2] * c + cross[2] * s + axis[2] * dot * (1 - c)
    ]
}

private func magnitude(_ v: [Double]) -> Double {
    (v[0] * v[0] + v[1] * v[1] + v[2] * v[2]).squareRoot()
}

private func normalized(_ v: [Double]) -> [Double] {
    let m = max(magnitude(v), 1e-12)
    return v.map { $0 / m }
}

/// Captures one guided 5-second tilt: 0–2 s hold level, 2–5 s roll to ~30°
/// and hold. `finish(at:)` uses the last 1.2 s of the level phase and the last
/// 0.9 s of the tilt phase, so it tolerates the movement in between.
public final class MFXGyroCalibrator {
    public private(set) var isCapturing = false
    private var startTime: TimeInterval?
    private var accelerometer: [(t: TimeInterval, axes: [Double])] = []
    private var gyroscope: [(t: TimeInterval, axes: [Double])] = []

    public init() {}

    public func start(at time: TimeInterval) {
        startTime = time
        accelerometer.removeAll()
        gyroscope.removeAll()
        isCapturing = true
    }

    public func cancel() {
        isCapturing = false
        startTime = nil
        accelerometer.removeAll()
        gyroscope.removeAll()
    }

    public func ingestAccelerometer(axes: [Double], at time: TimeInterval) {
        guard isCapturing, axes.count == 3 else { return }
        accelerometer.append((time, axes))
    }

    public func ingestGyro(axes: [Double], at time: TimeInterval) {
        guard isCapturing, axes.count == 3 else { return }
        gyroscope.append((time, axes))
    }

    public func finish(at time: TimeInterval) -> MFXGyroCalibrationResult? {
        guard isCapturing, let start = startTime else { return nil }
        isCapturing = false
        defer { startTime = nil }
        guard accelerometer.count >= 20, gyroscope.count >= 20 else { return nil }

        func meanAccel(_ from: TimeInterval, _ to: TimeInterval) -> [Double] {
            let rows = accelerometer.filter { $0.t >= from && $0.t <= to }
            guard !rows.isEmpty else { return [] }
            var sum = [0.0, 0.0, 0.0]
            for row in rows {
                for i in 0..<3 { sum[i] += row.axes[i] }
            }
            return sum.map { $0 / Double(rows.count) }
        }

        // Phase windows are relative to the start of the guided capture.
        let levelCenter = start + 1.2
        let tiltCenter = start + 4.45
        let levelGravity = meanAccel(start + 0.6, start + 1.8)
        let tiltGravity = meanAccel(start + 4.0, start + 4.9)
        guard levelGravity.count == 3, tiltGravity.count == 3 else { return nil }
        let g0 = normalized(levelGravity)
        let g1 = normalized(tiltGravity)
        let angle = acos(max(-1, min(1, g0[0] * g1[0] + g0[1] * g1[1] + g0[2] * g1[2]))) * 180 / Double.pi
        guard angle >= 5 else { return nil }

        // Gyro bias from the level phase, then integrate to the tilt centre.
        let biasRows = gyroscope.filter { $0.t >= start + 0.5 && $0.t <= start + 1.8 }
        guard !biasRows.isEmpty else { return nil }
        var bias = [0.0, 0.0, 0.0]
        for row in biasRows {
            for i in 0..<3 { bias[i] += row.axes[i] }
        }
        bias = bias.map { $0 / Double(biasRows.count) }

        let samples = gyroscope.filter { $0.t > levelCenter && $0.t < tiltCenter }
        guard samples.count >= 10 else { return nil }

        func residual(for scale: Double) -> Double {
            var up = g0
            var previous = levelCenter
            for sample in samples {
                let dt = sample.t - previous
                if dt > 0 {
                    let w = [
                        -(sample.axes[0] - bias[0]) * scale * Double.pi / 180,
                        -(sample.axes[1] - bias[1]) * scale * Double.pi / 180,
                        -(sample.axes[2] - bias[2]) * scale * Double.pi / 180
                    ]
                    up = rotateGravity(up, by: w, dt: dt)
                    previous = sample.t
                }
            }
            up = normalized(up)
            let dot = max(-1, min(1, up[0] * g1[0] + up[1] * g1[1] + up[2] * g1[2]))
            return acos(dot) * 180 / Double.pi
        }

        var bestScale = 0.0
        var bestResidual = Double.greatestFiniteMagnitude
        var scale = 0.001
        while scale <= 0.2 {
            let r = residual(for: scale)
            if r < bestResidual {
                bestResidual = r
                bestScale = scale
            }
            scale += 0.0005
        }

        return MFXGyroCalibrationResult(
            scale: bestScale,
            residualDegrees: bestResidual,
            angleDegrees: angle,
            calibratedAt: Date(),
            sampleCount: samples.count
        )
    }
}

/// Persists one gyroscope calibration per device name.
public enum MFXGyroCalibrationStore {
    static let keyPrefix = "com.mfx.gyrocalibration."
    /// Drop-in file name in the app's Documents folder. `Tools/gyro_calibrate.py
    /// --json-out` writes exactly this envelope; the operator copies it into
    /// the app through Files/AirDrop and the next launch imports it.
    public static let importFileName = "gyro_calibration.json"

    /// Envelope written by the offline fit: which unit the calibration belongs
    /// to, plus the result itself.
    public struct ImportEnvelope: Codable, Sendable {
        public let device: String?
        public let result: MFXGyroCalibrationResult

        public init(device: String?, result: MFXGyroCalibrationResult) {
            self.device = device
            self.result = result
        }
    }

    public static func key(for device: String?) -> String {
        let name = (device?.isEmpty == false ? device! : "default")
        return keyPrefix + name
    }

    public static func load(device: String?, defaults: UserDefaults = .standard) -> MFXGyroCalibrationResult? {
        guard let data = defaults.data(forKey: key(for: device)),
              let result = try? JSONDecoder().decode(MFXGyroCalibrationResult.self, from: data),
              result.isValid else { return nil }
        return result
    }

    public static func save(
        _ result: MFXGyroCalibrationResult,
        device: String?,
        defaults: UserDefaults = .standard
    ) {
        guard let data = try? JSONEncoder().encode(result) else { return }
        defaults.set(data, forKey: key(for: device))
    }

    public static func reset(device: String?, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: device))
    }

    /// Import `Documents/gyro_calibration.json` if it is there.
    ///
    /// The file is validated exactly like an in-app calibration (scale range,
    /// tilt size, residual ≤ 2°) and then renamed to
    /// `gyro_calibration.imported.json`, so a broken file is not re-read on
    /// every launch and a good one cannot silently re-apply after a reset.
    /// Returns the device name it was stored for, or nil when there was
    /// nothing to import.
    @discardableResult
    public static func importFromDocuments(
        in directory: URL = MFXSessionArchive.appDocumentsDirectory,
        defaults: UserDefaults = .standard
    ) -> String? {
        let fileURL = directory.appendingPathComponent(importFileName)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        // The in-app store encodes Date with the default strategy (seconds
        // since 2001); accept an ISO-8601 string too so a hand-edited file
        // still imports.
        var envelope = try? decoder.decode(ImportEnvelope.self, from: data)
        if envelope == nil {
            decoder.dateDecodingStrategy = .iso8601
            envelope = try? decoder.decode(ImportEnvelope.self, from: data)
        }
        guard let envelope else {
            moveImportedFile(fileURL, in: directory)
            return nil
        }
        guard envelope.result.isValid else {
            moveImportedFile(fileURL, in: directory)
            return nil
        }
        let device = envelope.device?.isEmpty == false ? envelope.device : nil
        save(envelope.result, device: device, defaults: defaults)
        moveImportedFile(fileURL, in: directory)
        return device ?? "default"
    }

    private static func moveImportedFile(_ fileURL: URL, in directory: URL) {
        let imported = directory.appendingPathComponent("gyro_calibration.imported.json")
        try? FileManager.default.removeItem(at: imported)
        try? FileManager.default.moveItem(at: fileURL, to: imported)
    }
}
