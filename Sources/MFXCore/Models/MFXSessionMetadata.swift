import Foundation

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
        recordedAt: String? = nil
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
    }
}
