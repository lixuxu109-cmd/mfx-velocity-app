import Foundation

/// A single velocity sample streamed from the MFX device.
public struct VelocityReading: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    /// Instantaneous velocity in m/s. Sign convention: positive = concentric (up/away).
    public let velocity: Double

    public init(timestamp: Date = Date(), velocity: Double) {
        self.timestamp = timestamp
        self.velocity = velocity
    }
}

/// Cumulative displacement from the start of the current rep.
public struct DistanceReading: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    /// Displacement in meters, relative to the rep start position.
    public let displacement: Double

    public init(timestamp: Date = Date(), displacement: Double) {
        self.timestamp = timestamp
        self.displacement = displacement
    }
}

/// Summary of one completed rep.
public struct RepSummary: Identifiable, Sendable {
    public let id = UUID()
    public let index: Int
    public let startTime: Date
    public let endTime: Date
    public let peakVelocity: Double
    public let meanVelocity: Double
    public let distance: Double
    public let duration: Double
    /// Velocity/acceleration trace of the rep, kept for the review screen.
    public let waveform: [MFXRepSample]
    /// Descent→drive cycles inside the rep. 1 = one movement; ≥2 would have
    /// been rejected as merged by the engine, so a recorded rep should be 1.
    public let descentDriveCycles: Int
    /// Mean propulsive velocity (m/s): the concentric phase up to the point
    /// where linear acceleration drops below −g (braking starts). Equals
    /// `meanVelocity` when there is no braking phase or in horizontal mode.
    public let meanPropulsiveVelocity: Double
    /// Duration of the propulsive phase, seconds (0 when not computed).
    public let propulsiveTime: Double
    /// True when the measurement window began with an ascent and had no
    /// prior descent (first rep of a deadlift-style concentric-first move).
    public let concentricFirst: Bool

    public init(index: Int, startTime: Date, endTime: Date,
                peakVelocity: Double, meanVelocity: Double,
                distance: Double, duration: Double,
                waveform: [MFXRepSample] = [],
                descentDriveCycles: Int = 1,
                meanPropulsiveVelocity: Double? = nil,
                propulsiveTime: Double = 0,
                concentricFirst: Bool = false) {
        self.index = index
        self.startTime = startTime
        self.endTime = endTime
        self.peakVelocity = peakVelocity
        self.meanVelocity = meanVelocity
        self.distance = distance
        self.duration = duration
        self.waveform = waveform
        self.descentDriveCycles = descentDriveCycles
        self.meanPropulsiveVelocity = meanPropulsiveVelocity ?? meanVelocity
        self.propulsiveTime = propulsiveTime
        self.concentricFirst = concentricFirst
    }
}
