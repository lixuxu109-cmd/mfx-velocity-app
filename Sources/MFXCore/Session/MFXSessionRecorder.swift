import Foundation

/// Records a training session: live samples, rep detection, and CSV export.
///
/// Rep detection policy: a rep starts when displacement leaves the rest
/// position and ends when the bar returns to it (displacement ≈ 0).
/// Peak/mean velocity and total distance are computed per rep.
public final class MFXSessionRecorder: ObservableObject {

    private let bleClient: MFXBLEClient
    private let parser: MFXDataParser

    /// Live velocity samples (append-only, capped for UI performance).
    public private(set) var liveVelocity: [VelocityReading] = []
    /// Live displacement samples.
    public private(set) var liveDistance: [DistanceReading] = []
    /// Completed reps (published so the session list updates live).
    @Published public private(set) var reps: [RepSummary] = []

    /// Emits on every ingested velocity sample; UI subscribes for live updates.
    public var velocityStream: AsyncStream<VelocityReading>!
    private var velocityContinuation: AsyncStream<VelocityReading>.Continuation!

    /// Current rep being tracked; nil between reps.
    private var currentRepStart: Date?
    private var currentRepSamples: [VelocityReading] = []
    private var currentRepDisplacement: [DistanceReading] = []
    private var repIndex = 0

    public init(bleClient: MFXBLEClient, parser: MFXDataParser = MFXPlaceholderParser()) {
        self.bleClient = bleClient
        self.parser = parser
        let (stream, continuation) = AsyncStream.makeStream(of: VelocityReading.self)
        velocityStream = stream
        velocityContinuation = continuation
        bleClient.onRawData = { [weak self] data in
            self?.ingest(data)
        }
    }

    // MARK: - Ingestion

    private func ingest(_ data: Data) {
        guard let parsed = parser.parse(data) else { return }
        liveVelocity.append(parsed.velocity)
        liveDistance.append(parsed.distance)
        velocityContinuation.yield(parsed.velocity)

        // Cap live arrays for UI performance; reps history is unbounded.
        if liveVelocity.count > 5000 {
            liveVelocity.removeFirst(liveVelocity.count - 5000)
            liveDistance.removeFirst(liveDistance.count - 5000)
        }

        if currentRepStart == nil {
            // Start a new rep on first motion away from the origin.
            currentRepStart = parsed.distance.timestamp
            currentRepSamples = [parsed.velocity]
            currentRepDisplacement = [parsed.distance]
        } else {
            currentRepSamples.append(parsed.velocity)
            currentRepDisplacement.append(parsed.distance)

            // Rep ends when displacement returns near the start.
            if isRepComplete(parsed.distance) {
                finalizeRep()
            }
        }
    }

    /// A rep completes when displacement returns to the rest position
    /// (within this band of zero). Tunable per movement type later.
    private func isRepComplete(_ reading: DistanceReading) -> Bool {
        return abs(reading.displacement) < 0.02
    }

    private func finalizeRep() {
        guard let start = currentRepStart else { return }
        let velocities = currentRepSamples.map(\.velocity)
        let peak = velocities.max() ?? 0
        let mean = velocities.isEmpty ? 0
            : velocities.reduce(0, +) / Double(velocities.count)
        let lastDisplacement = currentRepDisplacement.last?.displacement ?? 0
        let end = currentRepDisplacement.last?.timestamp ?? start

        let summary = RepSummary(
            index: repIndex + 1,
            startTime: start,
            endTime: end,
            peakVelocity: peak,
            meanVelocity: mean,
            distance: lastDisplacement,
            duration: end.timeIntervalSince(start)
        )
        reps.append(summary)
        repIndex += 1

        // Reset for the next rep.
        currentRepStart = nil
        currentRepSamples = []
        currentRepDisplacement = []
    }

    // MARK: - Export

    /// Export the whole session to CSV and return the file URL.
    /// Columns: rep, timestamp, peak_velocity_mps, mean_velocity_mps,
    /// distance_m, duration_s.
    public func exportCSV(to directory: URL) throws -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var lines = ["rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s"]
        for rep in reps {
            lines.append("\(rep.index),\(formatter.string(from: rep.startTime)),\(rep.peakVelocity),\(rep.meanVelocity),\(rep.distance),\(rep.duration)")
        }
        let data = lines.joined(separator: "\n").data(using: .utf8)!
        let fileURL = directory.appendingPathComponent("mfx_session_\(Int(Date().timeIntervalSince1970)).csv")
        try data.write(to: fileURL)
        return fileURL
    }
}
