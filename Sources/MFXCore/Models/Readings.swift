import Foundation

/// A single velocity sample streamed from the MFX device.
public struct VelocityReading: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    /// Instantaneous velocity in m/s. Sign convention: positive = concentric (up/away).
    public let velocity: Double
}

/// Cumulative displacement from the start of the current rep.
public struct DistanceReading: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    /// Displacement in meters, relative to the rep start position.
    public let displacement: Double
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
}
