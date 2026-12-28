import Foundation
import CryptoKit

/// Per-session training context entered by the athlete/coach.
///
/// These fields are what turn raw bar-speed measurements into a training
/// decision: without load there is no power, without exercise there is no
/// velocity profile, and without a set identity velocity loss cannot be
/// tracked across reps. Every field is optional — old sessions simply have no
/// metadata and must keep decoding.
public struct MFXSessionMetadata: Codable, Equatable, Sendable {
    public var athlete: String?
    public var exercise: String?
    public var loadKg: Double?
    public var setIndex: Int?
    public var repsTarget: Int?
    public var notes: String?

    public init(
        athlete: String? = nil,
        exercise: String? = nil,
        loadKg: Double? = nil,
        setIndex: Int? = nil,
        repsTarget: Int? = nil,
        notes: String? = nil
    ) {
        self.athlete = athlete
        self.exercise = exercise
        self.loadKg = loadKg
        self.setIndex = setIndex
        self.repsTarget = repsTarget
        self.notes = notes
    }

    public var isEmpty: Bool {
        (athlete ?? "").isEmpty && (exercise ?? "").isEmpty && loadKg == nil
            && setIndex == nil && repsTarget == nil && (notes ?? "").isEmpty
    }
}

/// Immutable snapshot of the effective measurement configuration.
///
/// This is deliberately separate from the free-form training context and from
/// the app/build fields in `MFXSessionProvenance`: changing a screen or a
/// version string must not change the measurement identity, while changing an
/// engine parameter, calibration value or the measurement algorithm version
/// must.
///
/// `configID` is a SHA-256 over every stored property except itself, including
/// calibration descriptors. `measurementProfileID` names the algorithm
/// semantics (currently the engine's profile version plus motion mode); bump
/// `MFXMotionEngine.measurementProfileVersion` whenever measurement semantics
/// change. Omission of this whole object in an older archive means the
/// configuration is unknown — never infer an ID from the old flat fields.
public struct MFXMeasurementConfiguration: Codable, Equatable, Sendable {

    /// Version of this snapshot's schema (not the app version).
    public static let schemaVersion = 1

    public let schema: Int
    public let measurementProfileID: String
    /// SHA-256 over the canonical contents of this snapshot, excluding itself.
    public private(set) var configID: String

    // MARK: Effective engine configuration

    public let motionMode: String
    public let travelScale: Double
    public let gyroscopeEnabled: Bool
    public let gyroscopeScale: Double
    public let gyroscopeAxisSigns: [Double]
    public let accelerometerAxisGains: [Double]

    // Calibration descriptors. The engine applies scale/signs/gains; bias and
    // the fit diagnostics are kept so a calibration can be audited later.
    public let gyroscopeBiasLSB: [Double]?
    public let gyroscopeCalibrationSource: String?
    public let gyroscopeCalibrationResidualDegrees: Double?
    public let gyroscopeCalibrationAngleDegrees: Double?
    public let gyroscopeCalibratedAt: String?
    public let gyroscopeCalibrationSampleCount: Int?

    // Every public tuning property that can affect motion detection or the
    // reported rep values. Keep this list complete: the config ID is computed
    // from all stored properties, so a newly added property participates
    // automatically, and old snapshots stay valid because their ID was hashed
    // with their own (smaller) set of fields at write time.
    public let quietThreshold: Double
    public let triggerThreshold: Double
    public let velocityTrigger: Double
    public let gravityTimeConstant: Double
    public let calibrationDuration: Double
    public let armingQuietTime: Double
    public let gravityUpdateDelay: Double
    public let settleQuietTime: Double
    public let continuousRepsEnabled: Bool
    public let rolloverConfirmTime: Double
    public let concentricFirstAllowed: Bool
    public let candidateQuietTimeout: Double
    public let biasTimeConstant: Double
    public let gyroscopeBiasTimeConstant: Double
    public let gyroscopeStillGate: Double
    public let smoothingTimeConstant: Double
    public let maximumRepDuration: Double
    public let mergeVelocityGate: Double
    public let minimumRepSamples: Int
    public let minimumDistance: Double
    public let minimumPeakVelocity: Double
    public let rolloverMinimumDistance: Double
    public let rolloverQuietTopTime: Double
    public let rolloverQuietTopVelocityFraction: Double
    public let reversalSplit: Bool
    public let plausibleGravityMinimum: Double
    public let plausibleGravityMaximum: Double
    public let gravityConstant: Double
    public let horizontalAxisLearnWindow: Double
    public let horizontalAxisLearnTimeout: Double
    public let horizontalAxisLearnMinimum: Double

    /// Snapshot the engine as it is right now, together with the calibration
    /// that was actually applied to it.
    public init(
        engine: MFXMotionEngine,
        calibration: MFXGyroCalibrationResult? = nil
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        self.schema = Self.schemaVersion
        self.measurementProfileID = Self.profileID(for: engine.motionMode.rawValue)
        self.configID = ""

        self.motionMode = engine.motionMode.rawValue
        self.travelScale = engine.scale
        self.gyroscopeEnabled = engine.gyroscopeEnabled
        self.gyroscopeScale = engine.gyroscopeScale
        self.gyroscopeAxisSigns = engine.gyroscopeAxisSigns
        self.accelerometerAxisGains = engine.accelerometerAxisGains

        self.gyroscopeBiasLSB = calibration?.biasLSB
        self.gyroscopeCalibrationSource = calibration?.source
        self.gyroscopeCalibrationResidualDegrees = calibration?.residualDegrees
        self.gyroscopeCalibrationAngleDegrees = calibration?.angleDegrees
        self.gyroscopeCalibratedAt = calibration.map {
            formatter.string(from: $0.calibratedAt)
        }
        self.gyroscopeCalibrationSampleCount = calibration?.sampleCount

        self.quietThreshold = engine.quietThreshold
        self.triggerThreshold = engine.triggerThreshold
        self.velocityTrigger = engine.velocityTrigger
        self.gravityTimeConstant = engine.gravityTimeConstant
        self.calibrationDuration = engine.calibrationDuration
        self.armingQuietTime = engine.armingQuietTime
        self.gravityUpdateDelay = engine.gravityUpdateDelay
        self.settleQuietTime = engine.settleQuietTime
        self.continuousRepsEnabled = engine.continuousRepsEnabled
        self.rolloverConfirmTime = engine.rolloverConfirmTime
        self.concentricFirstAllowed = engine.concentricFirstAllowed
        self.candidateQuietTimeout = engine.candidateQuietTimeout
        self.biasTimeConstant = engine.biasTimeConstant
        self.gyroscopeBiasTimeConstant = engine.gyroscopeBiasTimeConstant
        self.gyroscopeStillGate = engine.gyroscopeStillGate
        self.smoothingTimeConstant = engine.smoothingTimeConstant
        self.maximumRepDuration = engine.maximumRepDuration
        self.mergeVelocityGate = engine.mergeVelocityGate
        self.minimumRepSamples = engine.minimumRepSamples
        self.minimumDistance = engine.minimumDistance
        self.minimumPeakVelocity = engine.minimumPeakVelocity
        self.rolloverMinimumDistance = engine.rolloverMinimumDistance
        self.rolloverQuietTopTime = engine.rolloverQuietTopTime
        self.rolloverQuietTopVelocityFraction = engine.rolloverQuietTopVelocityFraction
        self.reversalSplit = engine.reversalSplit
        self.plausibleGravityMinimum = engine.plausibleGravityRange.lowerBound
        self.plausibleGravityMaximum = engine.plausibleGravityRange.upperBound
        self.gravityConstant = engine.gravityConstant
        self.horizontalAxisLearnWindow = engine.horizontalAxisLearnWindow
        self.horizontalAxisLearnTimeout = engine.horizontalAxisLearnTimeout
        self.horizontalAxisLearnMinimum = engine.horizontalAxisLearnMinimum

        self.configID = Self.computeConfigID(for: self)
    }

    /// The profile currently implemented by this build for the given mode.
    public static func profileID(for motionMode: String) -> String {
        "\(MFXMotionEngine.measurementProfileVersion).\(motionMode)"
    }

    /// A decoded snapshot is only accepted if its stored ID matches its
    /// contents. This prevents an edited/corrupt archive from presenting
    /// altered parameters under the old identity.
    public var isConfigIDConsistent: Bool {
        configID == Self.computeConfigID(for: self)
    }

    private static func computeConfigID(for configuration: Self) -> String {
        let parts: [String] = Mirror(reflecting: configuration).children.compactMap { child in
            guard let label = child.label, label != "configID" else { return nil }
            let value = canonicalString(child.value)
            return "\(label.utf8.count):\(label)\(value.utf8.count):\(value)"
        }.sorted()
        let payload = parts.joined(separator: "|")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Exact, type-tagged representation used by the identity hash. Doubles
    /// use their bit pattern so equal values cannot hash differently and
    /// textual number formatting/runtime locale cannot influence the ID.
    private static func canonicalString(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional:
            guard let child = mirror.children.first else { return "nil" }
            return "some(\(canonicalString(child.value)))"
        case .collection:
            let items = mirror.children.map { canonicalString($0.value) }
            return "[\(items.joined(separator: ","))]"
        default:
            if let value = value as? Bool {
                return value ? "b:1" : "b:0"
            }
            if let value = value as? Int {
                return "i:\(value)"
            }
            if let value = value as? Double {
                return "d:\(String(value.bitPattern, radix: 16))"
            }
            if let value = value as? String {
                let bytes = Data(value.utf8)
                return "s:\(bytes.count):\(value)"
            }
            return "x:\(String(reflecting: value))"
        }
    }
}

/// Self-describing provenance stored inside every archive written by this
/// build. Older readers ignore unknown JSON fields; new readers can tell
/// exactly which engine parameters and calibration produced a number.
public struct MFXSessionProvenance: Codable, Equatable, Sendable {
    public var appVersion: String
    public var appBuild: String
    public var appCommit: String?
    public var deviceModel: String?
    public var deviceFirmware: String?
    public var deviceSerial: String?
    public var travelScale: Double
    public var motionMode: String
    public var gyroscopeEnabled: Bool
    public var gyroscopeScale: Double
    public var gyroscopeAxisSigns: [Double]
    public var settleQuietTime: Double
    public var armingQuietTime: Double
    public var continuousRepsEnabled: Bool
    public var concentricFirstAllowed: Bool
    public var recordedAt: String?
    /// Complete effective measurement configuration. `nil` on archives
    /// written before this object existed: those configurations are unknown
    /// and must not be reconstructed from the legacy flat fields.
    public var measurementConfig: MFXMeasurementConfiguration?

    public init(
        appVersion: String,
        appBuild: String,
        appCommit: String? = nil,
        deviceModel: String? = nil,
        deviceFirmware: String? = nil,
        deviceSerial: String? = nil,
        travelScale: Double = 1,
        motionMode: String = MFXMotionMode.vertical.rawValue,
        gyroscopeEnabled: Bool = false,
        gyroscopeScale: Double = 0.0305,
        gyroscopeAxisSigns: [Double] = [1, 1, 1],
        settleQuietTime: Double = 1.2,
        armingQuietTime: Double = 0.6,
        continuousRepsEnabled: Bool = true,
        concentricFirstAllowed: Bool = false,
        recordedAt: String? = nil,
        measurementConfig: MFXMeasurementConfiguration? = nil
    ) {
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.appCommit = appCommit
        self.deviceModel = deviceModel
        self.deviceFirmware = deviceFirmware
        self.deviceSerial = deviceSerial
        self.travelScale = travelScale
        self.motionMode = motionMode
        self.gyroscopeEnabled = gyroscopeEnabled
        self.gyroscopeScale = gyroscopeScale
        self.gyroscopeAxisSigns = gyroscopeAxisSigns
        self.settleQuietTime = settleQuietTime
        self.armingQuietTime = armingQuietTime
        self.continuousRepsEnabled = continuousRepsEnabled
        self.concentricFirstAllowed = concentricFirstAllowed
        self.recordedAt = recordedAt
        self.measurementConfig = measurementConfig
    }

    /// Convenience accessors for the new snapshot. They stay `nil` for old
    /// archives, which is the truthful "configuration unknown" state.
    public var configID: String? { measurementConfig?.configID }
    public var measurementProfileID: String? {
        measurementConfig?.measurementProfileID
    }
}
