import Foundation
import Combine

/// Turns the raw frame stream into live values and completed reps.
///
/// Rep detection: a rep starts when the displacement leaves the rest band
/// (|d| > 2 cm) and ends once the bar has returned to rest for a short dwell
/// (5 consecutive samples). Per rep we report peak velocity, mean concentric
/// velocity (VBT convention), range of motion and duration.
///
/// The recorder owns the demo playback, so the app can be shown on the
/// simulator without hardware.
public final class MFXSessionRecorder: ObservableObject {

    // MARK: Tuning

    /// Rest band around zero displacement, in metres.
    private let restThreshold: Double = 0.02
    /// Consecutive rest samples required before a rep is closed.
    private let restDwellSamples = 5
    /// …or this much wall-clock time at rest, whichever comes first. The time
    /// fallback keeps reps closing correctly when the frame rate dips (the
    /// sensor can slow its stream, and the simulator's timer coalesces).
    private let restDwellTime: TimeInterval = 0.2
    /// Velocities above this are treated as sensor spikes, not movement.
    private let maxPlausibleVelocity: Double = 5.0
    /// Live history retained for the sparkline / debugging (≈5 s at 60 Hz).
    private let historyLimit = 300

    // MARK: Dependencies

    public let bleClient: MFXBLEClient
    public let parser: MFXDataParser

    // MARK: Live state (published for SwiftUI)

    /// Latest instantaneous velocity in m/s (signed: + concentric, − eccentric).
    @Published public private(set) var liveVelocity: Double = 0
    /// Latest displacement in metres, relative to the rep start position.
    @Published public private(set) var liveDisplacement: Double = 0
    /// Fastest concentric velocity seen in this session.
    @Published public private(set) var peakVelocity: Double = 0
    /// Completed reps, oldest first.
    @Published public private(set) var reps: [RepSummary] = []
    /// True while synthetic frames are being played back.
    @Published public private(set) var isSimulating = false
    /// Frames received (from the device or the demo playback).
    @Published public private(set) var frameCount: Int = 0
    /// Recent velocity samples for the live sparkline.
    @Published public private(set) var recentVelocities: [Double] = []

    // MARK: Private rep state

    private struct ActiveRep {
        var start: Date
        var lastTimestamp: Date
        var peak: Double = 0
        var velocitySum: Double = 0
        var velocityCount: Int = 0
        var maxAbsDisplacement: Double = 0
    }

    private var currentRep: ActiveRep?
    private var restSamples = 0
    private var restSince: Date?
    private var repIndex = 0
    private var playback: MFXDemoPlayback?

    public init(bleClient: MFXBLEClient, parser: MFXDataParser = MFXPlaceholderParser()) {
        self.bleClient = bleClient
        self.parser = parser
        bleClient.onRawData = { [weak self] data in
            self?.ingest(data)
        }
    }

    deinit {
        playback?.stop()
    }

    // MARK: - Frame ingestion

    /// Inject a raw frame (tests / external tools). Also available via the client.
    public func simulate(_ data: Data) {
        bleClient.simulate(data)
    }

    private func ingest(_ data: Data) {
        guard let parsed = parser.parse(data) else { return }

        let velocity = parsed.velocity.velocity
        let displacement = parsed.distance.displacement
        let timestamp = parsed.distance.timestamp

        frameCount += 1
        liveVelocity = velocity
        liveDisplacement = displacement
        recentVelocities.append(velocity)
        if recentVelocities.count > historyLimit {
            recentVelocities.removeFirst(recentVelocities.count - historyLimit)
        }

        let magnitude = abs(displacement)
        let plausibleVelocity = velocity > 0 && velocity <= maxPlausibleVelocity

        if var rep = currentRep {
            rep.lastTimestamp = timestamp
            rep.maxAbsDisplacement = max(rep.maxAbsDisplacement, magnitude)
            if plausibleVelocity {
                rep.peak = max(rep.peak, velocity)
                rep.velocitySum += velocity
                rep.velocityCount += 1
                peakVelocity = max(peakVelocity, velocity)
            }
            currentRep = rep

            if magnitude <= restThreshold {
                restSamples += 1
                if restSince == nil { restSince = timestamp }
                let restedLongEnough = restSamples >= restDwellSamples
                    || (restSamples >= 2 && timestamp.timeIntervalSince(restSince ?? timestamp) >= restDwellTime)
                if restedLongEnough {
                    finalizeRep()
                }
            } else {
                restSamples = 0
                restSince = nil
            }
        } else if magnitude > restThreshold {
            restSamples = 0
            restSince = nil
            currentRep = ActiveRep(
                start: timestamp,
                lastTimestamp: timestamp,
                peak: plausibleVelocity ? velocity : 0,
                velocitySum: plausibleVelocity ? velocity : 0,
                velocityCount: plausibleVelocity ? 1 : 0,
                maxAbsDisplacement: magnitude
            )
            if plausibleVelocity {
                peakVelocity = max(peakVelocity, velocity)
            }
        }
    }

    private func finalizeRep() {
        guard let rep = currentRep else { return }

        let mean = rep.velocityCount > 0 ? rep.velocitySum / Double(rep.velocityCount) : 0
        let duration = max(0, rep.lastTimestamp.timeIntervalSince(rep.start))

        let summary = RepSummary(
            index: repIndex + 1,
            startTime: rep.start,
            endTime: rep.lastTimestamp,
            peakVelocity: rep.peak,
            meanVelocity: mean,
            distance: rep.maxAbsDisplacement,
            duration: duration
        )
        reps.append(summary)
        repIndex += 1

        currentRep = nil
        restSamples = 0
        restSince = nil
    }

    // MARK: - Demo playback

    /// Start synthesising squat reps (used when no sensor is at hand).
    public func startSimulation() {
        guard !isSimulating else { return }
        isSimulating = true
        let playback = MFXDemoPlayback { [weak self] frame in
            self?.bleClient.simulate(frame)
        }
        self.playback = playback
        playback.start()
    }

    /// Stop the synthetic stream; live values keep their last sample.
    public func stopSimulation() {
        guard isSimulating else { return }
        isSimulating = false
        playback?.stop()
        playback = nil
        liveVelocity = 0
    }

    // MARK: - Session management

    /// Clear the session (reps, live values, counters).
    public func reset() {
        stopSimulation()
        reps.removeAll()
        currentRep = nil
        restSamples = 0
        restSince = nil
        repIndex = 0
        frameCount = 0
        peakVelocity = 0
        liveVelocity = 0
        liveDisplacement = 0
        recentVelocities.removeAll()
    }

    // MARK: - Export

    /// Columns: rep, timestamp, peak_velocity_mps, mean_velocity_mps,
    /// distance_m, duration_s.
    public func exportCSV(to directory: URL) throws -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var lines = ["rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s"]
        for rep in reps {
            lines.append(
                "\(rep.index),\(formatter.string(from: rep.startTime)),"
                + "\(rep.peakVelocity),\(rep.meanVelocity),\(rep.distance),\(rep.duration)"
            )
        }

        let data = Data(lines.joined(separator: "\n").utf8)
        let fileURL = directory.appendingPathComponent(
            "mfx_session_\(Int(Date().timeIntervalSince1970)).csv"
        )
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Export into the app's Documents directory (visible in Files app).
    public func exportCSV() throws -> URL {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return try exportCSV(to: directory)
    }
}
