import Foundation

/// A single velocity sample streamed from the MFX device.
struct VelocityReading: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    /// Instantaneous velocity in m/s. Sign convention: positive = concentric (up/away).
    let velocity: Double
}

/// Cumulative displacement from the start of the current rep.
struct DistanceReading: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    /// Displacement in meters, relative to the rep start position.
    let displacement: Double
}

/// Summary of one completed rep.
struct RepSummary: Identifiable, Sendable {
    let id = UUID()
    let index: Int
    let startTime: Date
    let endTime: Date
    let peakVelocity: Double
    let meanVelocity: Double
    let distance: Double
    let duration: Double
}
