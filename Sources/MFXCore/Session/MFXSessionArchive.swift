import Foundation

/// Keeps a copy of every session on disk, without waiting for the user to
/// press "导出".
///
/// Each session writes two files into `<Documents>/sessions/`:
///
/// * `mfx_yyyyMMdd_HHmmss.csv` — the five-number summary, one row per rep,
///   same columns as the manual export (Excel-friendly);
/// * `mfx_yyyyMMdd_HHmmss.json` — the same session plus the **full trace** of
///   every rep (time / velocity / acceleration) and the raw EA03/EA04 packets
///   with their arrival times, so the movement can be replayed/analysed offline.
///
/// Files are rewritten after every rep, so a session is complete even if the
/// app is killed, and only the newest `retentionLimit` sessions are kept.
public enum MFXSessionArchive {

    /// Sub-directory of Documents that holds the session files.
    public static let directoryName = "sessions"

    /// How many session files to keep.
    public static let retentionLimit = 30

    /// Header line shared by the archive and the manual export.
    public static let csvHeader =
        "rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s"

    /// Version of the JSON sidecar layout.
    public static let jsonSchemaVersion = 2

    /// One raw notification captured during the session. Kept so the motion
    /// engine can be re-run offline and compared with video ground truth.
    public struct RawPacket: Codable, Equatable, Sendable {
        /// Device time (seconds since the first accelerometer packet).
        public let t: Double
        /// Wall-clock-relative arrival time (seconds since the session start).
        public let arrival: Double
        /// "a" = accelerometer (9949EA03), "g" = gyroscope (9949EA04).
        public let kind: String
        /// 16-bit packet counter.
        public let counter: Int
        /// Raw 20-byte payload, hex.
        public let hex: String

        public init(t: Double, arrival: Double, kind: String, counter: Int, hex: String) {
            self.t = t
            self.arrival = arrival
            self.kind = kind
            self.counter = counter
            self.hex = hex
        }
    }

    // MARK: - Paths

    public static func directory(in base: URL) -> URL {
        base.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// App Documents directory — the place the Files app and `devicectl` can see.
    public static var appDocumentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static let fileNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    public static func fileName(for start: Date) -> String {
        baseName(for: start) + ".csv"
    }

    /// Same name, JSON sidecar extension.
    public static func jsonFileName(for start: Date) -> String {
        baseName(for: start) + ".json"
    }

    private static func baseName(for start: Date) -> String {
        "mfx_\(fileNameFormatter.string(from: start))"
    }

    // MARK: - CSV

    /// The full CSV text for a list of reps (header + one row per rep).
    public static func csvText(for reps: [RepSummary]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        // Six decimals: the summary must not be the precision bottleneck — the
        // engine carries full Double precision and the JSON sidecar keeps it.
        var lines = [csvHeader]
        for rep in reps {
            lines.append(String(
                format: "%d,%@,%.6f,%.6f,%.6f,%.6f",
                rep.index,
                formatter.string(from: rep.startTime),
                rep.peakVelocity,
                rep.meanVelocity,
                rep.distance,
                rep.duration
            ))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Saving

    /// Rewrite the session files for `reps` (CSV summary + JSON trace).
    /// Returns the CSV URL, or nil when there is nothing to save yet (no rep ⇒
    /// no file). Throws only on real I/O failures.
    @discardableResult
    public static func save(
        _ reps: [RepSummary],
        startedAt: Date,
        in base: URL = appDocumentsDirectory,
        retention: Int = retentionLimit,
        deviceName: String? = nil,
        raw: [RawPacket] = []
    ) throws -> URL? {
        guard !reps.isEmpty else { return nil }

        let directory = directory(in: base)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let csvURL = directory.appendingPathComponent(fileName(for: startedAt))
        let csv = Data((csvText(for: reps) + "\n").utf8)
        try csv.write(to: csvURL, options: .atomic)

        if let json = try? jsonData(
            reps: reps,
            startedAt: startedAt,
            deviceName: deviceName,
            raw: raw
        ) {
            let jsonURL = directory.appendingPathComponent(jsonFileName(for: startedAt))
            try? json.write(to: jsonURL, options: .atomic)
        }

        prune(in: directory, keeping: retention)
        return csvURL
    }

    // MARK: - JSON sidecar

    struct SessionFile: Codable {
        struct Sample: Codable {
            let t: Double
            let v: Double
            let a: Double
        }

        struct Rep: Codable {
            let index: Int
            let start: String
            let end: String
            let peakVelocity: Double
            let meanVelocity: Double
            let distance: Double
            let duration: Double
            let descentDriveCycles: Int
            let samples: [Sample]
        }

        let schema: Int
        let device: String
        let startedAt: String
        let savedAt: String
        let reps: [Rep]
        let raw: [RawPacket]
    }

    /// Build the JSON sidecar payload. Internal + separate so the tests can
    /// check the trace without going through the file system.
    static func sessionFile(
        reps: [RepSummary],
        startedAt: Date,
        deviceName: String?,
        savedAt: Date = Date(),
        raw: [RawPacket] = []
    ) -> SessionFile {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return SessionFile(
            schema: jsonSchemaVersion,
            device: deviceName ?? "unknown",
            startedAt: formatter.string(from: startedAt),
            savedAt: formatter.string(from: savedAt),
            reps: reps.map { rep in
                SessionFile.Rep(
                    index: rep.index,
                    start: formatter.string(from: rep.startTime),
                    end: formatter.string(from: rep.endTime),
                    peakVelocity: rep.peakVelocity,
                    meanVelocity: rep.meanVelocity,
                    distance: rep.distance,
                    duration: rep.duration,
                    descentDriveCycles: rep.descentDriveCycles,
                    samples: rep.waveform.map {
                        SessionFile.Sample(t: $0.timeOffset, v: $0.velocity, a: $0.acceleration)
                    }
                )
            },
            raw: raw
        )
    }

    static func jsonData(
        reps: [RepSummary],
        startedAt: Date,
        deviceName: String?,
        raw: [RawPacket] = []
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(sessionFile(
            reps: reps,
            startedAt: startedAt,
            deviceName: deviceName,
            raw: raw
        ))
    }

    /// Delete the oldest sessions beyond `keeping`, removing each session's
    /// CSV and JSON sidecar together.
    private static func prune(in directory: URL, keeping: Int) {
        guard keeping > 0 else { return }
        let sessions = Dictionary(grouping: (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []) { $0.deletingPathExtension().lastPathComponent }
        let names = sessions.keys.sorted()

        guard names.count > keeping else { return }
        for name in names.prefix(names.count - keeping) {
            for url in sessions[name] ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}