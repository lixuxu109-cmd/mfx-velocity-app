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

// MARK: - 1B: workout → set → rep, VL, and voice cues

/// Reasons that a set has left the verified operating envelope for VL advice.
///
/// These are explicit, observable failure modes — not a generic confidence
/// score. The gate is fail-closed: once a set has any reason, its remaining
/// reps never update the VL baseline and never speak a VL suggestion.
public enum MFXVLQualityFailure: String, Codable, Equatable, Hashable, Sendable {
    case missingCalibration
    case unknownConfiguration
    case unsupportedExercise
    case unsupportedMode
    case unsupportedConfiguration
    case invalidMeasurement
    case streamGap
    case attitudeReferenceUnavailable
    case attitudeExceeded
    case configurationChanged
    case setAdviceSuspended

    public var explanation: String {
        switch self {
        case .missingCalibration:
            return "缺少有效的陀螺/三轴增益标定"
        case .unknownConfiguration:
            return "测量配置未知"
        case .unsupportedExercise:
            return "当前仅标准深蹲启用 VL 建议"
        case .unsupportedMode:
            return "当前仅竖直模式启用 VL 建议"
        case .unsupportedConfiguration:
            return "当前配置尚未验证（连续组/向心优先等）"
        case .invalidMeasurement:
            return "本次 MCV 不是有效的正数"
        case .streamGap:
            return "本组内出现断流"
        case .attitudeReferenceUnavailable:
            return "姿态基准不可用"
        case .attitudeExceeded:
            return "姿态变化超过门限"
        case .configurationChanged:
            return "本组内测量配置发生变化"
        case .setAdviceSuspended:
            return "本组已暂停 VL 建议"
        }
    }
}

/// Policy frozen at the start of a set. Defaults are deliberately explicit:
/// 20% VL threshold, a 5 percentage-point near band, and a provisional 10°
/// attitude-drift envelope. The latter must be calibrated by the thin
/// validation before VL voice is exposed as a validated product feature.
public struct MFXVLPolicy: Codable, Equatable, Sendable {
    public static let defaultThresholdPercent = 20.0
    public static let defaultNearThresholdMarginPercent = 5.0
    public static let defaultMaxAttitudeChangeDegrees = 10.0

    public let thresholdPercent: Double
    public let nearThresholdMarginPercent: Double
    public let maxAttitudeChangeDegrees: Double

    public init(
        thresholdPercent: Double = MFXVLPolicy.defaultThresholdPercent,
        nearThresholdMarginPercent: Double = MFXVLPolicy.defaultNearThresholdMarginPercent,
        maxAttitudeChangeDegrees: Double = MFXVLPolicy.defaultMaxAttitudeChangeDegrees
    ) {
        let threshold = thresholdPercent.isFinite
            ? min(max(thresholdPercent, 1), 100)
            : Self.defaultThresholdPercent
        let margin = nearThresholdMarginPercent.isFinite
            ? min(max(nearThresholdMarginPercent, 0), threshold)
            : Self.defaultNearThresholdMarginPercent
        let angle = maxAttitudeChangeDegrees.isFinite
            ? min(max(maxAttitudeChangeDegrees, 0), 180)
            : Self.defaultMaxAttitudeChangeDegrees
        self.thresholdPercent = threshold
        self.nearThresholdMarginPercent = margin
        self.maxAttitudeChangeDegrees = angle
    }
}

/// A voice cue is generated only at a rep completion or a state change.
/// Nothing here reads the live instantaneous velocity.
public enum MFXVoiceCueKind: String, Codable, Equatable, Sendable {
    case nearThreshold
    case suggestEndSet
    /// A completed set's count, spoken only after the archive write succeeds.
    case setSummary

    public var spokenText: String {
        switch self {
        case .nearThreshold: return "接近阈值"
        case .suggestEndSet: return "建议结束本组"
        case .setSummary: return "本组已记录"
        }
    }

    /// These two cues depend on the VL gate and the still-pending validation
    /// gate; set summaries do not.
    public var isVLAdvice: Bool {
        self == .nearThreshold || self == .suggestEndSet
    }
}

public struct MFXVoiceCue: Codable, Equatable, Sendable {
    public let kind: MFXVoiceCueKind
    public let setID: UUID
    public let repIndex: Int?
    public let velocityLossPercent: Double?
    public let thresholdPercent: Double?
    public let setIndex: Int?
    public let repCount: Int?

    public init(
        kind: MFXVoiceCueKind,
        setID: UUID,
        repIndex: Int? = nil,
        velocityLossPercent: Double? = nil,
        thresholdPercent: Double? = nil,
        setIndex: Int? = nil,
        repCount: Int? = nil
    ) {
        self.kind = kind
        self.setID = setID
        self.repIndex = repIndex
        self.velocityLossPercent = velocityLossPercent
        self.thresholdPercent = thresholdPercent
        self.setIndex = setIndex
        self.repCount = repCount
    }

    /// Dynamic text for a set summary; the older VL cues use their fixed kind
    /// text. A summary without a count is never spoken by the recorder.
    public var spokenText: String {
        guard kind == .setSummary, let setIndex, let repCount else {
            return kind.spokenText
        }
        return "第\(setIndex)组，已记录\(repCount)次"
    }
}

public struct MFXVoiceCueBatch: Codable, Equatable, Sendable {
    public let sequence: Int
    public let cues: [MFXVoiceCue]
}

/// Per-rep training evaluation. `repIndex` links back to the flat
/// `reps[].index` / CSV rep column; `mcv` is nil when the motion mode does not
/// produce a concentric mean velocity (e.g. horizontal pushes).
public struct MFXTrainingRep: Codable, Equatable, Sendable {
    public let repIndex: Int
    public let completedAt: String
    public let mcv: Double?
    public let baselineMCV: Double?
    public let baselineRepIndex: Int?
    /// Signed relative change from the previous best valid rep:
    /// `(baseline − MCV) / baseline × 100`. Negative means a new best.
    public let velocityLossPercent: Double?
    public let isNewBest: Bool
    public let voiceEligible: Bool
    public let qualityReasons: [MFXVLQualityFailure]
    public let attitudeChangeDegrees: Double?
}

public struct MFXTrainingSet: Codable, Equatable, Sendable {
    public var id: UUID
    public let workoutID: UUID
    public var setIndex: Int
    public var startedAt: String
    public var endedAt: String?
    public var boundarySource: MFXTrainingSetBoundarySource?
    public var closeReason: MFXTrainingSetCloseReason?
    public var closedAt: String?
    public var autoCloseGapSeconds: Double?
    public let exercise: String?
    public let targetReps: Int?
    public let policy: MFXVLPolicy
    public let measurementConfigID: String?
    public let measurementConfiguration: MFXMeasurementConfiguration?
    public let streamGapCountAtStart: Int
    public let attitudeBaseline: [Double]?
    /// Set-level gate failures. The first failure also appears on its rep;
    /// later reps carry `.setAdviceSuspended` without being blamed for the
    /// original sensor condition.
    public var gateReasons: [MFXVLQualityFailure]
    public var reps: [MFXTrainingRep]
    public var bestValidMCV: Double?
    public var bestValidRepIndex: Int?
    public var nearThresholdAnnounced: Bool
    public var endSetSuggested: Bool

    public var isEnded: Bool { endedAt != nil }
    public var completedReps: Int { reps.count }
    public var targetReached: Bool {
        guard let targetReps else { return false }
        return reps.count >= targetReps
    }
    public var isVLAdviceSuspended: Bool { !gateReasons.isEmpty }
    public var startedAtDate: Date? { trainingDate(from: startedAt) }
    public var endedAtDate: Date? { endedAt.flatMap(trainingDate(from:)) }
    public var closedAtDate: Date? { closedAt.flatMap(trainingDate(from:)) }
    public var lastRep: MFXTrainingRep? { reps.last }
    public var lastRepDate: Date? {
        lastRep.flatMap { trainingDate(from: $0.completedAt) }
    }
}

public enum MFXTrainingBoundaryMode: String, Codable, Equatable, Sendable {
    case automatic
    case manual
}

public enum MFXTrainingSetBoundarySource: String, Codable, Equatable, Sendable {
    case automatic
    case manual
    case corrected
}

public enum MFXTrainingSetCloseReason: String, Codable, Equatable, Sendable {
    case inactivity
    case manual
    case workoutBoundary
    case corrected
}

public enum MFXTrainingBoundaryCorrectionKind: String, Codable, Equatable, Sendable {
    case merge
    case split
    case excludeSet
    case excludeRep
}

/// Append-only audit record. `beforeSets` is the complete visible set tree
/// immediately before the correction, so the automatic grouping and each
/// subsequent edit remain recoverable without touching raw packets.
public struct MFXTrainingBoundaryRevision: Codable, Equatable, Sendable {
    public let sequence: Int
    public let at: String
    public let kind: MFXTrainingBoundaryCorrectionKind
    public let note: String?
    public let beforeSets: [MFXTrainingSet]
}

public enum MFXTrainingCorrectionError: Error, LocalizedError, Equatable {
    case notAutomaticWorkout
    case setNotFound
    case setStillOpen
    case setsNotAdjacent
    case invalidSplitPosition
    case lastRepOfSet
    case wouldRemoveAllTraining

    public var errorDescription: String? {
        switch self {
        case .notAutomaticWorkout:
            return "只有自动切组的训练才能修正组边界"
        case .setNotFound:
            return "找不到这一组"
        case .setStillOpen:
            return "这一组还在进行中，结束后才能修正"
        case .setsNotAdjacent:
            return "只能合并相邻的两组"
        case .invalidSplitPosition:
            return "拆分点必须让两侧都至少保留一次动作"
        case .lastRepOfSet:
            return "这一组只剩一次动作，请直接删除整组"
        case .wouldRemoveAllTraining:
            return "至少要保留一次动作；不能把训练清空"
        }
    }
}

public struct MFXTrainingWorkout: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public let schema: Int
    public let id: UUID
    public let startedAt: String
    public var endedAt: String?
    public var boundaryMode: MFXTrainingBoundaryMode?
    public var autoSetGapSeconds: Double?
    public var autoWorkoutEndGapSeconds: Double?
    /// Append-only correction audit. Old 1B archives have no revisions.
    public var boundaryRevisions: [MFXTrainingBoundaryRevision]?
    public var sets: [MFXTrainingSet]

    public var activeSet: MFXTrainingSet? {
        sets.last(where: { $0.endedAt == nil })
    }
    public var lastEndedSet: MFXTrainingSet? {
        sets.last(where: { $0.endedAt != nil })
    }
    public var startedAtDate: Date? { trainingDate(from: startedAt) }
    public var endedAtDate: Date? { endedAt.flatMap(trainingDate(from:)) }
    public var effectiveBoundaryMode: MFXTrainingBoundaryMode {
        boundaryMode ?? .manual
    }
    public var latestReviewRevision: Int? {
        boundaryRevisions?.last?.sequence
    }
    public var allTrainingRepIndices: [Int] {
        sets.flatMap { $0.reps.map(\.repIndex) }
    }
    public var lastRepDate: Date? {
        sets.compactMap(\.lastRepDate).max()
    }
}

extension MFXTrainingWorkout {
    /// Merge the adjacent `laterSetID` into the preceding `earlierSetID`.
    /// All numbers come from existing rep records; raw packets are untouched.
    public mutating func mergeSet(
        _ laterSetID: UUID,
        into earlierSetID: UUID,
        at date: Date = Date(),
        note: String? = nil
    ) throws {
        try requireAutomaticEditing()
        guard let firstIndex = sets.firstIndex(where: { $0.id == earlierSetID }) else {
            throw MFXTrainingCorrectionError.setNotFound
        }
        guard let secondIndex = sets.firstIndex(where: { $0.id == laterSetID }),
              secondIndex == firstIndex + 1 else {
            throw MFXTrainingCorrectionError.setsNotAdjacent
        }
        guard sets[firstIndex].isEnded, sets[secondIndex].isEnded else {
            throw MFXTrainingCorrectionError.setStillOpen
        }

        appendRevision(.merge, at: date, note: note)
        var merged = sets[firstIndex]
        let later = sets[secondIndex]
        merged.reps.append(contentsOf: later.reps)
        merged.endedAt = later.endedAt ?? merged.endedAt
        merged.closedAt = later.closedAt ?? merged.closedAt
        merged.closeReason = later.closeReason ?? merged.closeReason
        merged.boundarySource = .corrected
        merged.bestValidMCV = nil
        merged.bestValidRepIndex = nil
        merged.nearThresholdAnnounced = false
        merged.endSetSuggested = false
        sets[firstIndex] = merged
        sets.remove(at: secondIndex)
        renumberSets()
    }

    /// Split a closed automatic set after the first `position` reps.
    public mutating func splitSet(
        _ setID: UUID,
        afterRepPosition position: Int,
        at date: Date = Date(),
        note: String? = nil
    ) throws {
        try requireAutomaticEditing()
        guard let index = sets.firstIndex(where: { $0.id == setID }) else {
            throw MFXTrainingCorrectionError.setNotFound
        }
        guard sets[index].isEnded else {
            throw MFXTrainingCorrectionError.setStillOpen
        }
        let original = sets[index]
        guard position > 0, position < original.reps.count else {
            throw MFXTrainingCorrectionError.invalidSplitPosition
        }

        appendRevision(.split, at: date, note: note)
        var first = original
        var second = original
        let prefix = Array(original.reps.prefix(position))
        let suffix = Array(original.reps.dropFirst(position))
        first.reps = prefix
        first.endedAt = prefix.last?.completedAt
        first.closedAt = prefix.last?.completedAt
        first.closeReason = .corrected
        first.boundarySource = .corrected
        first.bestValidMCV = nil
        first.bestValidRepIndex = nil
        first.nearThresholdAnnounced = false
        first.endSetSuggested = false

        second.id = UUID()
        second.reps = suffix
        second.startedAt = suffix.first?.completedAt ?? original.startedAt
        second.boundarySource = .corrected
        second.closeReason = .corrected
        second.bestValidMCV = nil
        second.bestValidRepIndex = nil
        second.nearThresholdAnnounced = false
        second.endSetSuggested = false

        sets.replaceSubrange(index...index, with: [first, second])
        renumberSets()
    }

    public mutating func excludeSet(
        _ setID: UUID,
        at date: Date = Date(),
        note: String? = nil
    ) throws {
        try requireAutomaticEditing()
        guard let index = sets.firstIndex(where: { $0.id == setID }) else {
            throw MFXTrainingCorrectionError.setNotFound
        }
        guard sets[index].isEnded else {
            throw MFXTrainingCorrectionError.setStillOpen
        }
        guard sets.count > 1 else {
            throw MFXTrainingCorrectionError.wouldRemoveAllTraining
        }
        appendRevision(.excludeSet, at: date, note: note)
        sets.remove(at: index)
        renumberSets()
    }

    public mutating func excludeRep(
        repIndex: Int,
        inSetID setID: UUID,
        at date: Date = Date(),
        note: String? = nil
    ) throws {
        try requireAutomaticEditing()
        guard let index = sets.firstIndex(where: { $0.id == setID }) else {
            throw MFXTrainingCorrectionError.setNotFound
        }
        guard sets[index].isEnded else {
            throw MFXTrainingCorrectionError.setStillOpen
        }
        guard sets[index].reps.count > 1 else {
            throw MFXTrainingCorrectionError.lastRepOfSet
        }
        guard let repPosition = sets[index].reps.firstIndex(where: { $0.repIndex == repIndex }) else {
            throw MFXTrainingCorrectionError.setNotFound
        }
        appendRevision(.excludeRep, at: date, note: note)
        sets[index].reps.remove(at: repPosition)
        sets[index].boundarySource = .corrected
        sets[index].bestValidMCV = nil
        sets[index].bestValidRepIndex = nil
        sets[index].nearThresholdAnnounced = false
        sets[index].endSetSuggested = false
    }

    private mutating func requireAutomaticEditing() throws {
        guard effectiveBoundaryMode == .automatic else {
            throw MFXTrainingCorrectionError.notAutomaticWorkout
        }
    }

    private mutating func appendRevision(
        _ kind: MFXTrainingBoundaryCorrectionKind,
        at date: Date,
        note: String?
    ) {
        let history = boundaryRevisions ?? []
        let revision = MFXTrainingBoundaryRevision(
            sequence: (history.last?.sequence ?? 0) + 1,
            at: trainingTimestamp(date),
            kind: kind,
            note: note,
            beforeSets: sets
        )
        boundaryRevisions = history + [revision]
    }

    private mutating func renumberSets() {
        for index in sets.indices {
            sets[index].setIndex = index + 1
        }
    }
}

public struct MFXTrainingRepReading: Equatable, Sendable {
    public let repIndex: Int
    public let completedAt: Date
    public let mcv: Double?
    public let configuration: MFXMeasurementConfiguration?
    public let attitudeDirection: [Double]?
    public let streamGapCount: Int

    public init(
        repIndex: Int,
        completedAt: Date,
        mcv: Double?,
        configuration: MFXMeasurementConfiguration?,
        attitudeDirection: [Double]?,
        streamGapCount: Int
    ) {
        self.repIndex = repIndex
        self.completedAt = completedAt
        self.mcv = mcv
        self.configuration = configuration
        self.attitudeDirection = attitudeDirection
        self.streamGapCount = streamGapCount
    }
}

/// Pure workout/set state and VL evaluator. It never feeds the motion engine;
/// the recorder snapshots engine observations into this layer after a rep.
public final class MFXTrainingWorkoutTracker {
    public private(set) var workout: MFXTrainingWorkout?
    public private(set) var activeSetID: UUID?

    public init() {}

    public var activeSet: MFXTrainingSet? {
        workout?.activeSet
    }

    /// Explicitly start a set. Never auto-starts, never auto-ends.
    @discardableResult
    public func beginSet(
        at date: Date = Date(),
        exercise: String?,
        targetReps: Int?,
        configuration: MFXMeasurementConfiguration?,
        attitudeBaseline: [Double]?,
        streamGapCount: Int,
        policy: MFXVLPolicy = MFXVLPolicy(),
        boundaryMode: MFXTrainingBoundaryMode = .manual,
        autoSetGapSeconds: Double? = nil,
        autoWorkoutEndGapSeconds: Double? = nil
    ) -> Bool {
        guard activeSetID == nil else { return false }
        if workout == nil {
            workout = MFXTrainingWorkout(
                schema: MFXTrainingWorkout.schemaVersion,
                id: UUID(),
                startedAt: trainingTimestamp(date),
                endedAt: nil,
                boundaryMode: boundaryMode,
                autoSetGapSeconds: autoSetGapSeconds,
                autoWorkoutEndGapSeconds: autoWorkoutEndGapSeconds,
                boundaryRevisions: nil,
                sets: []
            )
        }
        guard let workoutID = workout?.id else { return false }
        let normalizedExercise = exercise?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedAttitude = normalizedAttitude(attitudeBaseline)
        var reasons: [MFXVLQualityFailure] = []

        if configuration == nil {
            reasons.append(.unknownConfiguration)
        } else if let configuration {
            if normalizedExercise != "squat" && normalizedExercise != "深蹲" {
                reasons.append(.unsupportedExercise)
            }
            if configuration.motionMode != MFXMotionMode.vertical.rawValue {
                reasons.append(.unsupportedMode)
            }
            if configuration.continuousRepsEnabled
                || configuration.concentricFirstAllowed
                || configuration.reversalSplit {
                reasons.append(.unsupportedConfiguration)
            }
            if !validCalibration(in: configuration) {
                reasons.append(.missingCalibration)
            }
        }
        if normalizedAttitude == nil {
            reasons.append(.attitudeReferenceUnavailable)
        }

        let set = MFXTrainingSet(
            id: UUID(),
            workoutID: workoutID,
            setIndex: (workout?.sets.count ?? 0) + 1,
            startedAt: trainingTimestamp(date),
            endedAt: nil,
            boundarySource: boundaryMode == .automatic ? .automatic : .manual,
            closeReason: nil,
            closedAt: nil,
            autoCloseGapSeconds: boundaryMode == .automatic ? autoSetGapSeconds : nil,
            exercise: exercise,
            targetReps: targetReps.flatMap { $0 > 0 ? $0 : nil },
            policy: policy,
            measurementConfigID: configuration?.configID,
            measurementConfiguration: configuration,
            streamGapCountAtStart: streamGapCount,
            attitudeBaseline: normalizedAttitude,
            gateReasons: reasons,
            reps: [],
            bestValidMCV: nil,
            bestValidRepIndex: nil,
            nearThresholdAnnounced: false,
            endSetSuggested: false
        )
        workout?.sets.append(set)
        activeSetID = set.id
        return true
    }

    /// Close the active set. The returned summary cue must only be spoken by
    /// the recorder after the archive write succeeds.
    @discardableResult
    public func endSet(
        at date: Date = Date(),
        detectedAt: Date? = nil,
        reason: MFXTrainingSetCloseReason = .manual
    ) -> [MFXVoiceCue] {
        guard let index = activeSetIndex() else { return [] }
        workout?.sets[index].endedAt = trainingTimestamp(date)
        workout?.sets[index].closedAt = trainingTimestamp(detectedAt ?? date)
        workout?.sets[index].closeReason = reason
        let set = workout!.sets[index]
        activeSetID = nil
        guard !set.reps.isEmpty else { return [] }
        return [MFXVoiceCue(
            kind: .setSummary,
            setID: set.id,
            repIndex: nil,
            velocityLossPercent: nil,
            thresholdPercent: nil,
            setIndex: set.setIndex,
            repCount: set.reps.count
        )]
    }

    /// Close an active set and workout when the recorder archives/reset a
    /// workout. This is an explicit session boundary, not an automatic set
    /// end from a rep count or VL threshold, and deliberately emits no speech.
    public func finishWorkout(at date: Date = Date()) {
        guard var workout else { return }
        if let index = workout.sets.lastIndex(where: { $0.endedAt == nil }) {
            workout.sets[index].endedAt = trainingTimestamp(date)
            workout.sets[index].closedAt = trainingTimestamp(date)
            workout.sets[index].closeReason = .workoutBoundary
        }
        if workout.endedAt == nil {
            workout.endedAt = trainingTimestamp(date)
        }
        self.workout = workout
        activeSetID = nil
    }

    public func reset() {
        workout = nil
        activeSetID = nil
    }

    /// Evaluate one completed rep. Only a rep that passes the gate (and an
    /// un-suspended set) may become the MCV baseline or speak VL advice.
    public func recordRep(_ reading: MFXTrainingRepReading) -> [MFXVoiceCue] {
        guard let index = activeSetIndex(), var set = workout?.sets[index] else {
            return []
        }
        let wasSuspended = !set.gateReasons.isEmpty
        var currentReasons: [MFXVLQualityFailure] = []

        if let startConfig = set.measurementConfiguration {
            if let current = reading.configuration {
                if current.configID != startConfig.configID {
                    currentReasons.append(.configurationChanged)
                }
            } else {
                currentReasons.append(.unknownConfiguration)
            }
        } else {
            currentReasons.append(.unknownConfiguration)
        }
        if reading.streamGapCount > set.streamGapCountAtStart {
            currentReasons.append(.streamGap)
        }

        let attitudeChange = attitudeChangeDegrees(
            from: set.attitudeBaseline,
            to: reading.attitudeDirection
        )
        if reading.attitudeDirection == nil || set.attitudeBaseline == nil {
            currentReasons.append(.attitudeReferenceUnavailable)
        } else if let attitudeChange {
            if attitudeChange > set.policy.maxAttitudeChangeDegrees {
                currentReasons.append(.attitudeExceeded)
            }
        } else {
            currentReasons.append(.attitudeReferenceUnavailable)
        }

        if let mcv = reading.mcv {
            if !mcv.isFinite || mcv <= 0 {
                currentReasons.append(.invalidMeasurement)
            }
        }

        let valid = currentReasons.isEmpty && !wasSuspended
        if !currentReasons.isEmpty {
            for reason in currentReasons where !set.gateReasons.contains(reason) {
                set.gateReasons.append(reason)
            }
        }

        var repReasons = currentReasons
        if wasSuspended && !repReasons.contains(.setAdviceSuspended) {
            repReasons.append(.setAdviceSuspended)
        }

        let priorBest = set.bestValidMCV
        let priorBestIndex = set.bestValidRepIndex
        let velocityLoss: Double?
        if let mcv = reading.mcv, mcv.isFinite, mcv > 0,
           let priorBest, priorBest > 0 {
            velocityLoss = (priorBest - mcv) / priorBest * 100
        } else {
            velocityLoss = nil
        }

        var isNewBest = false
        if valid, let mcv = reading.mcv, mcv.isFinite, mcv > 0 {
            if let priorBest {
                if mcv > priorBest {
                    isNewBest = true
                    set.bestValidMCV = mcv
                    set.bestValidRepIndex = reading.repIndex
                }
            } else {
                set.bestValidMCV = mcv
                set.bestValidRepIndex = reading.repIndex
            }
        }

        // Group-internal training is silent. Only the VL gate's advice cues
        // remain here, and the app's evidence gate keeps those off by default.
        var cues: [MFXVoiceCue] = []

        if valid, let velocityLoss {
            let threshold = set.policy.thresholdPercent
            let nearLower = max(0, threshold - set.policy.nearThresholdMarginPercent)
            if !set.endSetSuggested, velocityLoss >= threshold {
                set.endSetSuggested = true
                cues.append(MFXVoiceCue(
                    kind: .suggestEndSet,
                    setID: set.id,
                    repIndex: reading.repIndex,
                    velocityLossPercent: velocityLoss,
                    thresholdPercent: threshold
                ))
            } else if !set.endSetSuggested,
                      !set.nearThresholdAnnounced,
                      velocityLoss > 0,
                      velocityLoss < threshold,
                      velocityLoss >= nearLower {
                set.nearThresholdAnnounced = true
                cues.append(MFXVoiceCue(
                    kind: .nearThreshold,
                    setID: set.id,
                    repIndex: reading.repIndex,
                    velocityLossPercent: velocityLoss,
                    thresholdPercent: threshold
                ))
            }
        }

        let rep = MFXTrainingRep(
            repIndex: reading.repIndex,
            completedAt: trainingTimestamp(reading.completedAt),
            mcv: reading.mcv,
            baselineMCV: priorBest,
            baselineRepIndex: priorBestIndex,
            velocityLossPercent: velocityLoss,
            isNewBest: isNewBest,
            voiceEligible: valid,
            qualityReasons: repReasons,
            attitudeChangeDegrees: attitudeChange
        )
        set.reps.append(rep)
        workout?.sets[index] = set
        return cues
    }

    // MARK: Helpers

    private func activeSetIndex() -> Int? {
        guard let activeSetID else { return nil }
        return workout?.sets.firstIndex(where: { $0.id == activeSetID && $0.endedAt == nil })
    }

    private func validCalibration(in configuration: MFXMeasurementConfiguration) -> Bool {
        configuration.gyroscopeEnabled
            && configuration.gyroscopeCalibrationSource != nil
            && configuration.gyroscopeScale.isFinite
            && configuration.gyroscopeScale > 0
            && configuration.gyroscopeAxisSigns.count == 3
            && configuration.accelerometerAxisGains.count == 3
            && (configuration.gyroscopeCalibrationResidualDegrees ?? .infinity) <= 2
            && (configuration.gyroscopeCalibrationAngleDegrees ?? .infinity) >= 5
            && (configuration.gyroscopeCalibrationAngleDegrees ?? .infinity) <= 120
    }
}

private func trainingTimestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func trainingDate(from text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
}

private func normalizedAttitude(_ vector: [Double]?) -> [Double]? {
    guard let vector, vector.count == 3, vector.allSatisfy(\.isFinite) else { return nil }
    let length = (vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]).squareRoot()
    guard length > 1e-9 else { return nil }
    return vector.map { $0 / length }
}

private func attitudeChangeDegrees(
    from baseline: [Double]?,
    to current: [Double]?
) -> Double? {
    guard let baseline = normalizedAttitude(baseline),
          let current = normalizedAttitude(current) else { return nil }
    let dot = min(max(
        baseline[0] * current[0] + baseline[1] * current[1] + baseline[2] * current[2],
        -1
    ), 1)
    return acos(dot) * 180 / Double.pi
}
