import Foundation

public enum MFXSessionArchiveError: Error, LocalizedError, Equatable {
    case trainingMissing
    case emptyTraining
    case unknownTrainingRep
    case configurationUnknown
    case setNotFound
    case noRepsForExercise
    case labelingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .trainingMissing:
            return "这场记录没有组结构，不能修正"
        case .emptyTraining:
            return "至少要保留一次动作"
        case .unknownTrainingRep:
            return "组数据引用了不存在的原始动作"
        case .configurationUnknown:
            return "这场记录缺少可用的测量配置，无法按新动作类型重算"
        case .setNotFound:
            return "找不到要修正的这一组"
        case .noRepsForExercise:
            return "按新动作类型重放未识别到动作，已取消修改；raw 仍保留"
        case .labelingFailed(let message):
            return message
        }
    }
}

/// One set's post-hoc label chosen in the labeling card / history editor.
public struct MFXSetExerciseLabel: Equatable, Sendable {
    public let setID: UUID
    public let exercise: String
    public let loadKg: Double?

    public init(setID: UUID, exercise: String, loadKg: Double? = nil) {
        self.setID = setID
        self.exercise = exercise
        self.loadKg = loadKg
    }
}

public struct MFXExerciseLabelingFailure: Equatable, Sendable {
    public let setID: UUID
    public let setIndex: Int
    public let message: String

    public init(setID: UUID, setIndex: Int, message: String) {
        self.setID = setID
        self.setIndex = setIndex
        self.message = message
    }
}

public struct MFXExerciseLabelingResult: Sendable {
    public let labeledSetIDs: [UUID]
    public let failed: [MFXExerciseLabelingFailure]
    public let csvURL: URL?
    public let workout: MFXTrainingWorkout?

    public init(
        labeledSetIDs: [UUID],
        failed: [MFXExerciseLabelingFailure],
        csvURL: URL?,
        workout: MFXTrainingWorkout?
    ) {
        self.labeledSetIDs = labeledSetIDs
        self.failed = failed
        self.csvURL = csvURL
        self.workout = workout
    }
}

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
    public static let jsonSchemaVersion = 3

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

    // MARK: - History

    /// One session as it exists on disk. The record page lists these instead
    /// of the in-memory `reps`, so the history survives a relaunch and a
    /// capture that never produced a rep still shows up (as a capture row).
    public struct ArchivedSession: Identifiable, Equatable, Sendable {
        /// `mfx_yyyyMMdd_HHmmss` — the identity shared by a session's files.
        public let baseName: String
        /// Session start, recovered from the file name (local time when saved).
        public let startedAt: Date
        public let repCount: Int
        public let peakVelocity: Double
        public let totalDistance: Double
        /// `MFX-S-…` when the JSON sidecar is present.
        public let deviceName: String?
        public let csvURL: URL?
        public let jsonURL: URL?
        /// Raw-packet sidecar written when the engine did not detect a rep.
        public let captureURL: URL?

        public var id: String { baseName }
        public var hasReps: Bool { repCount > 0 }
        public var isCaptureOnly: Bool { captureURL != nil && csvURL == nil }

        /// Every file that belongs to this session (for sharing/export).
        public var fileURLs: [URL] {
            [csvURL, jsonURL, captureURL].compactMap { $0 }
        }
    }

    /// Header of the combined export (all sessions in one spreadsheet).
    public static let historyCSVHeader =
        "session,kind,rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s"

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

    /// Session key used by every file of one session (`mfx_yyyyMMdd_HHmmss`).
    public static func baseName(for start: Date) -> String {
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
        raw: [RawPacket] = [],
        motionMode: MFXMotionMode = .vertical,
        metadata: MFXSessionMetadata? = nil,
        provenance: MFXSessionProvenance? = nil,
        training: MFXTrainingWorkout? = nil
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
            raw: raw,
            motionMode: motionMode,
            metadata: metadata,
            provenance: provenance,
            training: training
        ) {
            let jsonURL = directory.appendingPathComponent(jsonFileName(for: startedAt))
            do {
                try json.write(to: jsonURL, options: .atomic)
                // The JSON sidecar now carries the raw packets; the
                // capture-only file written before the first rep would
                // otherwise be an orphan (and would count as a second session
                // in the retention pass).
                try? FileManager.default.removeItem(
                    at: directory.appendingPathComponent(captureFileName(for: startedAt))
                )
            } catch {
                // Keep the capture sidecar if the sidecar could not be written.
            }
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
            /// v0.4 metric contract; absent in schema ≤2, where the readers
            /// fall back to `meanVelocity` / 0 / false (see `reps(for:)`).
            let meanPropulsiveVelocity: Double?
            let propulsiveTime: Double?
            let concentricFirst: Bool?
        }

        let schema: Int
        let device: String
        /// Which axis the engine integrated along. Optional on purpose: files
        /// written before 2026-12-22 do not carry it and mean `.vertical`.
        let motionMode: String?
        let startedAt: String
        let savedAt: String
        /// Optional on purpose: schema 1/2 files predate both blocks.
        let metadata: MFXSessionMetadata?
        let provenance: MFXSessionProvenance?
        let training: MFXTrainingWorkout?
        let reps: [Rep]
        let raw: [RawPacket]
    }

    /// Decode-only view of a sidecar: skips `raw`, which can be tens of
    /// thousands of packets. The detail sheet only needs the rep summaries.
    private struct SessionRepsFile: Decodable {
        let reps: [SessionFile.Rep]
    }

    /// Build the JSON sidecar payload. Internal + separate so the tests can
    /// check the trace without going through the file system.
    static func sessionFile(
        reps: [RepSummary],
        startedAt: Date,
        deviceName: String?,
        savedAt: Date = Date(),
        raw: [RawPacket] = [],
        motionMode: MFXMotionMode = .vertical,
        metadata: MFXSessionMetadata? = nil,
        provenance: MFXSessionProvenance? = nil,
        training: MFXTrainingWorkout? = nil
    ) -> SessionFile {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return SessionFile(
            schema: jsonSchemaVersion,
            device: deviceName ?? "unknown",
            motionMode: motionMode.rawValue,
            startedAt: formatter.string(from: startedAt),
            savedAt: formatter.string(from: savedAt),
            metadata: metadata,
            provenance: provenance,
            training: training,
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
                    },
                    meanPropulsiveVelocity: rep.meanPropulsiveVelocity,
                    propulsiveTime: rep.propulsiveTime,
                    concentricFirst: rep.concentricFirst
                )
            },
            raw: raw
        )
    }

    static func jsonData(
        reps: [RepSummary],
        startedAt: Date,
        deviceName: String?,
        raw: [RawPacket] = [],
        motionMode: MFXMotionMode = .vertical,
        metadata: MFXSessionMetadata? = nil,
        provenance: MFXSessionProvenance? = nil,
        training: MFXTrainingWorkout? = nil
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(sessionFile(
            reps: reps,
            startedAt: startedAt,
            deviceName: deviceName,
            raw: raw,
            motionMode: motionMode,
            metadata: metadata,
            provenance: provenance,
            training: training
        ))
    }

    // MARK: - Capture sidecar（没有 rep 也要落盘）

    /// A session that never produced a rep (the engine did not see a complete
    /// movement) still has to reach disk: otherwise the take is lost and the
    /// video cannot be aligned with the sensor. This sidecar keeps the raw
    /// packets of the current capture so the offline engine can replay it.
    struct CaptureFile: Codable {
        let schema: Int
        let kind: String
        let device: String
        /// See `SessionFile.motionMode`: optional, absent ⇒ vertical.
        let motionMode: String?
        let startedAt: String
        let savedAt: String
        let metadata: MFXSessionMetadata?
        let provenance: MFXSessionProvenance?
        let training: MFXTrainingWorkout?
        let packetCount: Int
        let raw: [RawPacket]
    }

    private struct DeviceHeader: Decodable {
        let device: String
    }

    private struct CaptureHeader: Decodable {
        let packetCount: Int
        let device: String
        let startedAt: String
    }

    /// File name for a capture sidecar: `mfx_<yyyyMMdd_HHmmss>_capture.json`.
    public static func captureFileName(for start: Date) -> String {
        baseName(for: start) + "_capture.json"
    }

    static func captureData(
        startedAt: Date,
        deviceName: String?,
        savedAt: Date = Date(),
        raw: [RawPacket],
        motionMode: MFXMotionMode = .vertical,
        metadata: MFXSessionMetadata? = nil,
        provenance: MFXSessionProvenance? = nil,
        training: MFXTrainingWorkout? = nil
    ) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let payload = CaptureFile(
            schema: jsonSchemaVersion,
            kind: "capture",
            device: deviceName ?? "unknown",
            motionMode: motionMode.rawValue,
            startedAt: formatter.string(from: startedAt),
            savedAt: formatter.string(from: savedAt),
            metadata: metadata,
            provenance: provenance,
            training: training,
            packetCount: raw.count,
            raw: raw
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    /// Write (or rewrite) the capture sidecar for a session that has no rep yet.
    @discardableResult
    public static func saveCapture(
        startedAt: Date,
        in base: URL = appDocumentsDirectory,
        deviceName: String? = nil,
        raw: [RawPacket],
        motionMode: MFXMotionMode = .vertical,
        metadata: MFXSessionMetadata? = nil,
        provenance: MFXSessionProvenance? = nil,
        training: MFXTrainingWorkout? = nil
    ) throws -> URL? {
        guard !raw.isEmpty else { return nil }
        let directory = directory(in: base)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let url = directory.appendingPathComponent(captureFileName(for: startedAt))
        let data = try captureData(
            startedAt: startedAt,
            deviceName: deviceName,
            raw: raw,
            motionMode: motionMode,
            metadata: metadata,
            provenance: provenance,
            training: training
        )
        try data.write(to: url, options: .atomic)
        prune(in: directory, keeping: retentionLimit)
        return url
    }

    // MARK: - Reading history

    /// List the sessions stored under `<base>/sessions/`, newest first.
    ///
    /// A session can contribute up to three files (CSV, JSON sidecar and the
    /// capture sidecar). They are grouped by the `mfx_<timestamp>` prefix so
    /// the record page shows one row per training session. CSV-only sessions
    /// from older builds are supported; the summary is read from the CSV.
    public static func archivedSessions(in base: URL = appDocumentsDirectory) -> [ArchivedSession] {
        let directory = directory(in: base)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var groups: [String: [URL]] = [:]
        for url in files {
            let ext = url.pathExtension.lowercased()
            guard ext == "csv" || ext == "json" else { continue }
            groups[baseKey(for: url), default: []].append(url)
        }

        let sessions = groups.compactMap { key, urls -> ArchivedSession? in
            guard key.hasPrefix("mfx_") else { return nil }
            let csv = urls.first { $0.pathExtension.lowercased() == "csv" }
            let capture = urls.first { $0.lastPathComponent.hasSuffix("_capture.json") }
            let json = urls.first {
                $0.pathExtension.lowercased() == "json"
                    && !$0.lastPathComponent.hasSuffix("_capture.json")
            }
            let startedAt = date(fromBaseName: key)
                ?? modificationDate(of: csv ?? json ?? capture)
                ?? Date.distantPast

            var repCount = 0
            var peak = 0.0
            var distance = 0.0
            if let csv, let rows = csvRows(at: csv) {
                repCount = rows.count
                peak = rows.compactMap { $0.count > 2 ? Double($0[2]) : nil }.max() ?? 0
                distance = rows.reduce(0) { $0 + ($1.count > 4 ? Double($1[4]) ?? 0 : 0) }
            }

            return ArchivedSession(
                baseName: key,
                startedAt: startedAt,
                repCount: repCount,
                peakVelocity: peak,
                totalDistance: distance,
                deviceName: nil,
                csvURL: csv,
                jsonURL: json,
                captureURL: capture
            )
        }

        return sessions.sorted {
            if $0.startedAt == $1.startedAt { return $0.baseName > $1.baseName }
            return $0.startedAt > $1.startedAt
        }
    }

    /// Rebuild the rep list of an archived session (detail sheet).
    ///
    /// The JSON sidecar keeps the waveform and the exact timestamps; a
    /// CSV-only session (older builds) is reconstructed from its rows.
    public static func reps(for session: ArchivedSession) -> [RepSummary] {
        if let jsonURL = session.jsonURL,
           let data = try? Data(contentsOf: jsonURL),
           let file = try? JSONDecoder().decode(SessionRepsFile.self, from: data) {
            return file.reps.map { rep in
                RepSummary(
                    index: rep.index,
                    startTime: isoDate(rep.start) ?? session.startedAt,
                    endTime: isoDate(rep.end) ?? session.startedAt,
                    peakVelocity: rep.peakVelocity,
                    meanVelocity: rep.meanVelocity,
                    distance: rep.distance,
                    duration: rep.duration,
                    waveform: rep.samples.map {
                        MFXRepSample(id: 0, timeOffset: $0.t, velocity: $0.v, acceleration: $0.a)
                    },
                    descentDriveCycles: rep.descentDriveCycles,
                    meanPropulsiveVelocity: rep.meanPropulsiveVelocity,
                    propulsiveTime: rep.propulsiveTime ?? 0,
                    concentricFirst: rep.concentricFirst ?? false
                )
            }
        }

        guard let csvURL = session.csvURL, let rows = csvRows(at: csvURL) else { return [] }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return rows.compactMap { row in
            guard row.count >= 6,
                  let index = Int(row[0]),
                  let peak = Double(row[2]),
                  let mean = Double(row[3]),
                  let distance = Double(row[4]),
                  let duration = Double(row[5])
            else { return nil }
            let start = formatter.date(from: row[1]) ?? session.startedAt
            return RepSummary(
                index: index,
                startTime: start,
                endTime: start.addingTimeInterval(duration),
                peakVelocity: peak,
                meanVelocity: mean,
                distance: distance,
                duration: duration
            )
        }
    }

    /// Raw packet count / device of a capture-only session (for its row).
    public struct CaptureSummary: Equatable, Sendable {
        public let packetCount: Int
        public let deviceName: String
        public let startedAt: Date?
    }

    public static func captureSummary(for session: ArchivedSession) -> CaptureSummary? {
        guard let url = session.captureURL,
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CaptureHeader.self, from: data)
        else { return nil }
        return CaptureSummary(
            packetCount: file.packetCount,
            deviceName: file.device,
            startedAt: isoDate(file.startedAt)
        )
    }

    /// Device recorded in the JSON sidecar. Reads the payload only when the
    /// detail sheet is opened (the history list itself stays cheap).
    public static func deviceName(for session: ArchivedSession) -> String? {
        let decoder = JSONDecoder()
        for url in [session.jsonURL, session.captureURL].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url),
                  let header = try? decoder.decode(DeviceHeader.self, from: data)
            else { continue }
            return header.device
        }
        return nil
    }

    /// Motion mode a session was recorded in.
    ///
    /// The field is optional in the sidecar: sessions written before
    /// 2026-12-22 (and any CSV-only session) never had it, and they are all
    /// vertical, so a missing field reads as `.vertical`.
    public static func motionMode(for session: ArchivedSession) -> MFXMotionMode {
        struct ModeHeader: Decodable {
            let motionMode: String?
        }
        let decoder = JSONDecoder()
        for url in [session.jsonURL, session.captureURL].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url),
                  let header = try? decoder.decode(ModeHeader.self, from: data)
            else { continue }
            return header.motionMode.flatMap(MFXMotionMode.init(rawValue:)) ?? .vertical
        }
        return .vertical
    }

    private struct ContextHeader: Decodable {
        let metadata: MFXSessionMetadata?
        let provenance: MFXSessionProvenance?
        let training: MFXTrainingWorkout?
    }

    /// Decode only the two small context blocks of a sidecar (rep/capture).
    private static func context(for session: ArchivedSession) -> ContextHeader? {
        let decoder = JSONDecoder()
        for url in [session.jsonURL, session.captureURL].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url),
                  let header = try? decoder.decode(ContextHeader.self, from: data)
            else { continue }
            return header
        }
        return nil
    }

    /// Training context stored by schema 3. `nil` for schema ≤2 or a session
    /// written without metadata.
    public static func metadata(for session: ArchivedSession) -> MFXSessionMetadata? {
        context(for: session)?.metadata
    }

    /// Self-describing acquisition context stored by schema 3. `nil` for
    /// schema ≤2 or a capture written without provenance.
    public static func provenance(for session: ArchivedSession) -> MFXSessionProvenance? {
        context(for: session)?.provenance
    }

    /// Explicit workout/set/rep structure, if the archive was written after
    /// 1B. Old archives return `nil` (never guessed from flat reps).
    public static func trainingWorkout(for session: ArchivedSession) -> MFXTrainingWorkout? {
        context(for: session)?.training
    }

    public static func trainingWorkout(in jsonURL: URL) -> MFXTrainingWorkout? {
        guard let data = try? Data(contentsOf: jsonURL) else { return nil }
        return try? JSONDecoder().decode(ContextHeader.self, from: data).training
    }

    public static func metadata(in jsonURL: URL) -> MFXSessionMetadata? {
        guard let data = try? Data(contentsOf: jsonURL) else { return nil }
        return try? JSONDecoder().decode(ContextHeader.self, from: data).metadata
    }

    /// Persist corrected automatic boundaries without touching raw packets.
    ///
    /// The top-level flat rep list, CSV and JSON are rebuilt from the reps
    /// still present in the corrected `training` tree, so a deleted false rep
    /// disappears from visible counts/exports while the raw capture and the
    /// complete pre-correction set tree (in `boundaryRevisions`) remain.
    @discardableResult
    public static func saveCorrectedTraining(
        _ training: MFXTrainingWorkout,
        in jsonURL: URL
    ) throws -> URL {
        guard training.effectiveBoundaryMode == .automatic else {
            throw MFXTrainingCorrectionError.notAutomaticWorkout
        }
        let input = try Data(contentsOf: jsonURL)
        let file = try JSONDecoder().decode(SessionFile.self, from: input)
        guard file.training != nil else {
            throw MFXSessionArchiveError.trainingMissing
        }
        let trainingIndices = Set(training.allTrainingRepIndices)
        let existingIndices = Set(file.reps.map(\.index))
        guard trainingIndices.isSubset(of: existingIndices) else {
            throw MFXSessionArchiveError.unknownTrainingRep
        }
        guard !trainingIndices.isEmpty else {
            throw MFXSessionArchiveError.emptyTraining
        }

        let fallbackDate = isoDate(file.startedAt) ?? Date()
        let keptReps: [RepSummary] = file.reps
            .filter { trainingIndices.contains($0.index) }
            .map { rep in
                let start = isoDate(rep.start) ?? fallbackDate
                let end = isoDate(rep.end) ?? start.addingTimeInterval(rep.duration)
                return RepSummary(
                    index: rep.index,
                    startTime: start,
                    endTime: end,
                    peakVelocity: rep.peakVelocity,
                    meanVelocity: rep.meanVelocity,
                    distance: rep.distance,
                    duration: rep.duration,
                    waveform: rep.samples.map {
                        MFXRepSample(id: 0, timeOffset: $0.t, velocity: $0.v, acceleration: $0.a)
                    },
                    descentDriveCycles: rep.descentDriveCycles,
                    meanPropulsiveVelocity: rep.meanPropulsiveVelocity,
                    propulsiveTime: rep.propulsiveTime ?? 0,
                    concentricFirst: rep.concentricFirst ?? false
                )
            }
        guard !keptReps.isEmpty else {
            throw MFXSessionArchiveError.emptyTraining
        }
        let motionMode = file.motionMode.flatMap(MFXMotionMode.init(rawValue:)) ?? .vertical
        let output = try jsonData(
            reps: keptReps,
            startedAt: fallbackDate,
            deviceName: file.device,
            raw: file.raw,
            motionMode: motionMode,
            metadata: file.metadata,
            provenance: file.provenance,
            training: training
        )
        try output.write(to: jsonURL, options: .atomic)
        let csvURL = jsonURL.deletingPathExtension().appendingPathExtension("csv")
        try Data((csvText(for: keptReps) + "\n").utf8).write(to: csvURL, options: .atomic)
        return csvURL
    }

    // MARK: - Post-hoc exercise correction (replay raw)

    /// Batch label all or some sets of a workout (the post-workout labeling
    /// card). Each successful set is replayed from raw with its chosen
    /// exercise profile, recomputed and re-segmented; a set whose replay yields
    /// no rep is left exactly as it was and reported in `failed`.
    ///
    /// One JSON/CSV write happens at the end. The raw array is never modified.
    /// Audit revisions are appended in label order, each carrying the complete
    /// set tree just before that set changed.
    @discardableResult
    public static func applyExerciseLabels(
        in jsonURL: URL,
        labels: [MFXSetExerciseLabel],
        at date: Date = Date()
    ) throws -> MFXExerciseLabelingResult {
        let input = try Data(contentsOf: jsonURL)
        let file = try JSONDecoder().decode(SessionFile.self, from: input)
        guard let oldWorkout = file.training, !oldWorkout.sets.isEmpty else {
            throw MFXSessionArchiveError.trainingMissing
        }
        let oldSets = oldWorkout.sets
        let oldRepByIndex = Dictionary(
            uniqueKeysWithValues: file.reps.map { ($0.index, $0) }
        )
        let startedAtDate = isoDate(file.startedAt) ?? Date()
        var labelsBySetID: [UUID: MFXSetExerciseLabel] = [:]
        for label in labels {
            guard oldSets.contains(where: { $0.id == label.setID }) else {
                throw MFXSessionArchiveError.setNotFound
            }
            labelsBySetID[label.setID] = label
        }

        var sets = oldSets
        var revisions = oldWorkout.boundaryRevisions ?? []
        var replacementSources: [UUID: [RepSummary]] = [:]
        var labeledIDs: [UUID] = []
        var failures: [MFXExerciseLabelingFailure] = []
        var replayCache: [String: ReplayResult] = [:]

        for oldSet in oldSets {
            guard let label = labelsBySetID[oldSet.id] else { continue }
            let index = sets.firstIndex(where: { $0.id == oldSet.id }) ?? 0
            var currentSet = sets[index]
            // A session archived from a killed/backgrounded app can still have
            // an open set in its JSON. Since it is no longer being recorded,
            // close it at its last rep when the user labels it post-hoc.
            if currentSet.endedAt == nil, let lastRep = currentSet.lastRepDate {
                let stamp = rawTimestamp(lastRep)
                currentSet.endedAt = stamp
                currentSet.closedAt = stamp
                currentSet.closeReason = .workoutBoundary
                sets[index] = currentSet
            }
            guard currentSet.isEnded else {
                failures.append(MFXExerciseLabelingFailure(
                    setID: oldSet.id,
                    setIndex: currentSet.setIndex,
                    message: "这一组还在进行中，结束后才能标注"
                ))
                continue
            }
            let normalizedExercise = label.exercise
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedExercise.isEmpty else {
                failures.append(MFXExerciseLabelingFailure(
                    setID: oldSet.id,
                    setIndex: currentSet.setIndex,
                    message: "动作不能为空"
                ))
                continue
            }

            var windowStart = Double.infinity
            var windowEnd = -Double.infinity
            for trainingRep in oldSet.reps {
                guard let rep = oldRepByIndex[trainingRep.repIndex],
                      let start = isoDate(rep.start),
                      let end = isoDate(rep.end) else { continue }
                windowStart = min(windowStart, start.timeIntervalSince(startedAtDate))
                windowEnd = max(windowEnd, end.timeIntervalSince(startedAtDate))
            }
            guard windowStart.isFinite, windowEnd.isFinite else {
                failures.append(MFXExerciseLabelingFailure(
                    setID: oldSet.id,
                    setIndex: currentSet.setIndex,
                    message: "找不到这组对应的原始 rep 时间窗，保留原记录"
                ))
                continue
            }

            let replay: ReplayResult
            if let cached = replayCache[normalizedExercise] {
                replay = cached
            } else {
                do {
                    let computed = try replayForExercise(
                        file: file,
                        exercise: normalizedExercise,
                        boundaryMode: oldWorkout.effectiveBoundaryMode
                    )
                    replayCache[normalizedExercise] = computed
                    replay = computed
                } catch {
                    failures.append(MFXExerciseLabelingFailure(
                        setID: oldSet.id,
                        setIndex: currentSet.setIndex,
                        message: "按 \(normalizedExercise) 重放失败：\(error.localizedDescription)；保留原记录"
                    ))
                    continue
                }
            }

            let paddedStart = windowStart - 1.0
            let paddedEnd = windowEnd + 1.0
            let selected = replay.reps
                .filter { rep in
                    let start = rep.startTime.timeIntervalSince(startedAtDate)
                    let end = rep.endTime.timeIntervalSince(startedAtDate)
                    return start <= paddedEnd && end >= paddedStart
                }
                .sorted { $0.index < $1.index }
            guard !selected.isEmpty else {
                failures.append(MFXExerciseLabelingFailure(
                    setID: oldSet.id,
                    setIndex: currentSet.setIndex,
                    message: "按新动作类型重放未识别到动作，已保留原记录"
                ))
                continue
            }

            let confirmed = MFXExerciseRecognitionRule.manual(
                exercise: normalizedExercise,
                source: .postHocCorrection,
                basis: "用户事后标注为 \(normalizedExercise)；按所选动作配置重放 raw 重算/重分段",
                previous: currentSet.exerciseRecognition,
                at: date
            )
            let tracker = MFXTrainingWorkoutTracker()
            let autoSetGap = oldWorkout.autoSetGapSeconds
                ?? MFXSessionRecorder.defaultAutoSetGapSeconds
            _ = tracker.beginSet(
                at: selected[0].endTime,
                exercise: normalizedExercise,
                recognition: confirmed,
                targetReps: currentSet.targetReps,
                configuration: replay.configuration,
                attitudeBaseline: currentSet.attitudeBaseline,
                streamGapCount: currentSet.streamGapCountAtStart,
                policy: currentSet.policy,
                boundaryMode: .automatic,
                autoSetGapSeconds: autoSetGap,
                autoWorkoutEndGapSeconds: oldWorkout.autoWorkoutEndGapSeconds
            )
            for rep in selected {
                _ = tracker.recordRep(MFXTrainingRepReading(
                    repIndex: rep.index,
                    completedAt: rep.endTime,
                    mcv: replay.configuration.motionMode == MFXMotionMode.vertical.rawValue
                        ? rep.meanVelocity
                        : nil,
                    configuration: replay.configuration,
                    attitudeDirection: currentSet.attitudeBaseline,
                    streamGapCount: currentSet.streamGapCountAtStart
                ))
            }
            let lastCompleted = selected[selected.count - 1].endTime
            _ = tracker.endSet(
                at: lastCompleted,
                detectedAt: lastCompleted.addingTimeInterval(autoSetGap),
                reason: .inactivity
            )
            guard var replacement = tracker.workout?.sets.first else {
                failures.append(MFXExerciseLabelingFailure(
                    setID: oldSet.id,
                    setIndex: currentSet.setIndex,
                    message: "按新动作类型重算失败，已保留原记录"
                ))
                continue
            }
            replacement.id = currentSet.id
            replacement.workoutID = oldWorkout.id
            replacement.setIndex = currentSet.setIndex
            replacement.boundarySource = .corrected
            replacement.closeReason = .corrected
            replacement.autoCloseGapSeconds = currentSet.autoCloseGapSeconds
            replacement.exercise = normalizedExercise
            replacement.loadKg = label.loadKg ?? currentSet.loadKg
            replacement.exerciseRecognition = confirmed
            for repIndex in replacement.reps.indices {
                replacement.reps[repIndex].repIndex = repIndex + 1
            }

            let sequence = (revisions.last?.sequence ?? 0) + 1
            let revision = MFXTrainingBoundaryRevision(
                sequence: sequence,
                at: rawTimestamp(date),
                kind: .exerciseChange,
                note: "事后标注动作 \(currentSet.exercise ?? "未标注") → \(normalizedExercise)；按新动作配置重放 raw 重算/重分段",
                beforeSets: sets,
                previousExercise: currentSet.exercise,
                newExercise: normalizedExercise,
                previousRecognition: currentSet.exerciseRecognition,
                newRecognition: confirmed,
                previousMeasurementConfigID: currentSet.measurementConfigID,
                newMeasurementConfigID: replay.configuration.configID
            )
            revisions.append(revision)
            sets[index] = replacement
            replacementSources[oldSet.id] = selected
            labeledIDs.append(oldSet.id)
        }

        guard !labeledIDs.isEmpty else {
            return MFXExerciseLabelingResult(
                labeledSetIDs: [],
                failed: failures,
                csvURL: nil,
                workout: oldWorkout
            )
        }

        // Renumber all reps in set/rep order.
        var counter = 0
        for setIndex in sets.indices {
            for repIndex in sets[setIndex].reps.indices {
                counter += 1
                sets[setIndex].reps[repIndex].repIndex = counter
            }
        }

        var workout = oldWorkout
        workout.sets = sets
        workout.boundaryRevisions = revisions
        if workout.endedAt == nil {
            workout.endedAt = sets.compactMap(\.endedAt).last ?? rawTimestamp(date)
        }
        let fullyLabeled = workout.exerciseLabelingStatus == .labeled
        workout.exerciseLabeledAt = fullyLabeled ? rawTimestamp(date) : nil

        // Rebuild flat reps from the old summaries (unchanged sets) and replay
        // summaries (changed sets), keeping the final training rep indices.
        var flatReps: [RepSummary] = []
        for (setPosition, finalSet) in sets.enumerated() {
            let originalSet = oldSets[setPosition]
            let sources = replacementSources[finalSet.id]
            for (repPosition, trainingRep) in finalSet.reps.enumerated() {
                let source: RepSummary
                if let sources {
                    guard repPosition < sources.count else {
                        throw MFXSessionArchiveError.unknownTrainingRep
                    }
                    source = sources[repPosition]
                } else {
                    guard repPosition < originalSet.reps.count,
                          let old = oldRepByIndex[originalSet.reps[repPosition].repIndex] else {
                        throw MFXSessionArchiveError.unknownTrainingRep
                    }
                    source = repSummary(from: old, fallbackDate: startedAtDate)
                }
                flatReps.append(RepSummary(
                    index: trainingRep.repIndex,
                    startTime: source.startTime,
                    endTime: source.endTime,
                    peakVelocity: source.peakVelocity,
                    meanVelocity: source.meanVelocity,
                    distance: source.distance,
                    duration: source.duration,
                    waveform: source.waveform,
                    descentDriveCycles: source.descentDriveCycles,
                    meanPropulsiveVelocity: source.meanPropulsiveVelocity,
                    propulsiveTime: source.propulsiveTime,
                    concentricFirst: source.concentricFirst
                ))
            }
        }
        guard !flatReps.isEmpty else { throw MFXSessionArchiveError.emptyTraining }

        let lastSet = sets.last
        var newMetadata = file.metadata
        newMetadata?.exercise = fullyLabeled ? lastSet?.exercise : nil
        newMetadata?.exerciseRecognition = lastSet?.exerciseRecognition
        if fullyLabeled {
            newMetadata?.loadKg = lastSet?.loadKg
        } else if let lastLoad = lastSet?.loadKg {
            newMetadata?.loadKg = lastLoad
        }
        let newProvenance = updatedProvenance(file.provenance, lastSet: lastSet)
        let mode = MFXMotionMode(rawValue: newProvenance?.motionMode ?? "")
            ?? MFXMotionMode(rawValue: lastSet?.measurementConfiguration?.motionMode ?? "")
            ?? .vertical
        let output = try jsonData(
            reps: flatReps,
            startedAt: startedAtDate,
            deviceName: file.device,
            raw: file.raw,
            motionMode: mode,
            metadata: newMetadata,
            provenance: newProvenance,
            training: workout
        )
        try output.write(to: jsonURL, options: .atomic)
        let csvURL = jsonURL.deletingPathExtension().appendingPathExtension("csv")
        try Data((csvText(for: flatReps) + "\n").utf8).write(to: csvURL, options: .atomic)
        return MFXExerciseLabelingResult(
            labeledSetIDs: labeledIDs,
            failed: failures,
            csvURL: csvURL,
            workout: workout
        )
    }

    /// Change one set's exercise type and recompute/re-segment that set from
    /// the archived raw packets with the new type's existing engine switches.
    ///
    /// * raw packets are never modified;
    /// * the old complete set tree is appended to `boundaryRevisions` with
    ///   kind `exerciseChange` (old/new type, recognition and config IDs);
    /// * the edited set is replaced by rep(s) produced by replaying the raw
    ///   window through `MFXSessionRecorder`/`MFXMotionEngine` with the new
    ///   type config; unchanged sets keep their existing reps;
    /// * the flat reps/CSV are rebuilt and all rep indices renumbered.
    ///
    /// Fails closed (file untouched) when the archive has no measurement
    /// config, no training tree, or the replay produces no rep in the set's
    /// time window.
    @discardableResult
    public static func reanalyzeSetExercise(
        in jsonURL: URL,
        setID: UUID,
        to newExercise: String,
        at date: Date = Date()
    ) throws -> URL {
        let input = try Data(contentsOf: jsonURL)
        let file = try JSONDecoder().decode(SessionFile.self, from: input)
        guard let oldWorkout = file.training,
              let oldSetIndex = oldWorkout.sets.firstIndex(where: { $0.id == setID })
        else {
            throw MFXSessionArchiveError.setNotFound
        }
        let oldSets = oldWorkout.sets
        let oldSet = oldSets[oldSetIndex]
        guard oldSet.isEnded else { throw MFXTrainingCorrectionError.setStillOpen }

        let startedAtDate = isoDate(file.startedAt) ?? Date()
        let oldRepByIndex = Dictionary(uniqueKeysWithValues: file.reps.map { ($0.index, $0) })
        var oldWindowStart = Double.infinity
        var oldWindowEnd = -Double.infinity
        for trainingRep in oldSet.reps {
            guard let rep = oldRepByIndex[trainingRep.repIndex],
                  let start = isoDate(rep.start),
                  let end = isoDate(rep.end) else { continue }
            oldWindowStart = min(oldWindowStart, start.timeIntervalSince(startedAtDate))
            oldWindowEnd = max(oldWindowEnd, end.timeIntervalSince(startedAtDate))
        }
        guard oldWindowStart.isFinite, oldWindowEnd.isFinite else {
            throw MFXSessionArchiveError.unknownTrainingRep
        }

        let replay = try replayForExercise(
            file: file,
            exercise: newExercise,
            boundaryMode: oldWorkout.effectiveBoundaryMode
        )
        let paddedStart = oldWindowStart - 1.0
        let paddedEnd = oldWindowEnd + 1.0
        let selected = replay.reps.filter { rep in
            let start = rep.startTime.timeIntervalSince(startedAtDate)
            let end = rep.endTime.timeIntervalSince(startedAtDate)
            return start <= paddedEnd && end >= paddedStart
        }
        guard !selected.isEmpty else {
            throw MFXSessionArchiveError.noRepsForExercise
        }

        let confirmed = MFXExerciseRecognitionRule.manual(
            exercise: newExercise,
            source: .postHocCorrection,
            basis: "历史中改为 \(newExercise)；按新类型重放原始包重算/重分段",
            previous: oldSet.exerciseRecognition,
            at: date
        )

        // Build the replacement set with the same VL policy/target and the
        // replayed reps, through the same tracker used by live recording.
        let tracker = MFXTrainingWorkoutTracker()
        let autoSetGap = oldWorkout.autoSetGapSeconds
            ?? MFXSessionRecorder.defaultAutoSetGapSeconds
        _ = tracker.beginSet(
            at: selected[0].endTime,
            exercise: newExercise,
            recognition: confirmed,
            targetReps: oldSet.targetReps,
            configuration: replay.configuration,
            attitudeBaseline: oldSet.attitudeBaseline,
            streamGapCount: oldSet.streamGapCountAtStart,
            policy: oldSet.policy,
            boundaryMode: .automatic,
            autoSetGapSeconds: autoSetGap,
            autoWorkoutEndGapSeconds: oldWorkout.autoWorkoutEndGapSeconds
        )
        for rep in selected {
            _ = tracker.recordRep(MFXTrainingRepReading(
                repIndex: rep.index,
                completedAt: rep.endTime,
                mcv: replay.configuration.motionMode == MFXMotionMode.vertical.rawValue
                    ? rep.meanVelocity
                    : nil,
                configuration: replay.configuration,
                attitudeDirection: oldSet.attitudeBaseline,
                streamGapCount: oldSet.streamGapCountAtStart
            ))
        }
        guard let produced = tracker.workout?.sets.first else {
            throw MFXSessionArchiveError.noRepsForExercise
        }
        let lastCompleted = selected[selected.count - 1].endTime
        _ = tracker.endSet(
            at: lastCompleted,
            detectedAt: lastCompleted.addingTimeInterval(autoSetGap),
            reason: .inactivity
        )
        var replacement = tracker.workout?.sets.first ?? produced
        replacement.id = oldSet.id
        replacement.workoutID = oldWorkout.id
        replacement.setIndex = oldSet.setIndex
        replacement.boundarySource = .corrected
        replacement.closeReason = .corrected
        replacement.autoCloseGapSeconds = oldSet.autoCloseGapSeconds
        replacement.exercise = newExercise
        replacement.exerciseRecognition = confirmed

        for index in replacement.reps.indices {
            // The tracker recorded the replay's rep.index; after the final
            // renumbering below we map flat reps by the same order instead.
            replacement.reps[index].repIndex = index + 1
        }
        // Map replacement training reps to replay summaries in order.
        let selectedInOrder = selected.sorted { $0.index < $1.index }

        var sets = oldSets
        sets[oldSetIndex] = replacement

        // Renumber all rep indices globally in set/rep order.
        var counter = 0
        for setIndex in sets.indices {
            for repIndex in sets[setIndex].reps.indices {
                counter += 1
                sets[setIndex].reps[repIndex].repIndex = counter
            }
        }

        // Rebuild flat reps: unchanged sets reuse the old summaries; the
        // edited set uses the replayed summaries in order.
        var flatReps: [RepSummary] = []
        var changedCursor = 0
        for set in sets {
            let isReplacement = set.id == oldSet.id
            for trainingRep in set.reps {
                let source: RepSummary
                if isReplacement {
                    guard changedCursor < selectedInOrder.count else {
                        throw MFXSessionArchiveError.unknownTrainingRep
                    }
                    source = selectedInOrder[changedCursor]
                    changedCursor += 1
                } else {
                    guard let old = oldRepByIndex[trainingRep.repIndex] else {
                        throw MFXSessionArchiveError.unknownTrainingRep
                    }
                    source = repSummary(from: old, fallbackDate: startedAtDate)
                }
                flatReps.append(RepSummary(
                    index: trainingRep.repIndex,
                    startTime: source.startTime,
                    endTime: source.endTime,
                    peakVelocity: source.peakVelocity,
                    meanVelocity: source.meanVelocity,
                    distance: source.distance,
                    duration: source.duration,
                    waveform: source.waveform,
                    descentDriveCycles: source.descentDriveCycles,
                    meanPropulsiveVelocity: source.meanPropulsiveVelocity,
                    propulsiveTime: source.propulsiveTime,
                    concentricFirst: source.concentricFirst
                ))
            }
        }
        guard !flatReps.isEmpty else { throw MFXSessionArchiveError.emptyTraining }

        var workout = oldWorkout
        workout.sets = sets
        let sequence = (oldWorkout.boundaryRevisions?.last?.sequence ?? 0) + 1
        let revision = MFXTrainingBoundaryRevision(
            sequence: sequence,
            at: rawTimestamp(date),
            kind: .exerciseChange,
            note: "动作 \(oldSet.exercise ?? "未知") → \(newExercise)；按新类型重放 raw 重算并重分段",
            beforeSets: oldSets,
            previousExercise: oldSet.exercise,
            newExercise: newExercise,
            previousRecognition: oldSet.exerciseRecognition,
            newRecognition: confirmed,
            previousMeasurementConfigID: oldSet.measurementConfigID,
            newMeasurementConfigID: replay.configuration.configID
        )
        workout.boundaryRevisions = (oldWorkout.boundaryRevisions ?? []) + [revision]
        let fullyLabeled = workout.exerciseLabelingStatus == .labeled
        workout.exerciseLabeledAt = fullyLabeled ? rawTimestamp(date) : nil

        let lastSet = sets.last
        var newMetadata = file.metadata
        newMetadata?.exercise = fullyLabeled ? lastSet?.exercise : nil
        newMetadata?.exerciseRecognition = lastSet?.exerciseRecognition
        let newProvenance = updatedProvenance(
            file.provenance,
            lastSet: lastSet
        )
        let mode = MFXMotionMode(rawValue: newProvenance?.motionMode ?? "")
            ?? MFXMotionMode(rawValue: lastSet?.measurementConfiguration?.motionMode ?? "")
            ?? .vertical
        let output = try jsonData(
            reps: flatReps,
            startedAt: startedAtDate,
            deviceName: file.device,
            raw: file.raw,
            motionMode: mode,
            metadata: newMetadata,
            provenance: newProvenance,
            training: workout
        )
        try output.write(to: jsonURL, options: .atomic)
        let csvURL = jsonURL.deletingPathExtension().appendingPathExtension("csv")
        try Data((csvText(for: flatReps) + "\n").utf8).write(to: csvURL, options: .atomic)
        return csvURL
    }

    /// Confirm a set's exercise label without replaying. Appends an
    /// `exerciseConfirm` audit revision; reps and raw are untouched.
    @discardableResult
    public static func confirmSetExercise(
        in jsonURL: URL,
        setID: UUID,
        at date: Date = Date()
    ) throws -> URL {
        let input = try Data(contentsOf: jsonURL)
        let file = try JSONDecoder().decode(SessionFile.self, from: input)
        guard var workout = file.training,
              let setIndex = workout.sets.firstIndex(where: { $0.id == setID }) else {
            throw MFXSessionArchiveError.setNotFound
        }
        let oldSets = workout.sets
        let oldSet = oldSets[setIndex]
        guard let exercise = oldSet.exercise ?? oldSet.exerciseRecognition?.exercise else {
            throw MFXSessionArchiveError.setNotFound
        }
        if !oldSet.isExerciseLabeled {
            // Finalizing a suggestion is still a labeling action: replay the
            // raw with the chosen profile and keep the failure semantics.
            let result = try applyExerciseLabels(
                in: jsonURL,
                labels: [MFXSetExerciseLabel(
                    setID: setID,
                    exercise: exercise,
                    loadKg: oldSet.loadKg
                )],
                at: date
            )
            if let failure = result.failed.first {
                throw MFXSessionArchiveError.labelingFailed(failure.message)
            }
            guard let url = result.csvURL else {
                throw MFXSessionArchiveError.noRepsForExercise
            }
            return url
        }
        let confirmed = MFXExerciseRecognitionRule.manual(
            exercise: exercise,
            source: .postHocCorrection,
            basis: "历史中确认动作类型",
            previous: oldSet.exerciseRecognition,
            at: date
        )
        var newSet = oldSet
        newSet.exerciseRecognition = confirmed
        workout.sets[setIndex] = newSet
        let sequence = (workout.boundaryRevisions?.last?.sequence ?? 0) + 1
        let revision = MFXTrainingBoundaryRevision(
            sequence: sequence,
            at: rawTimestamp(date),
            kind: .exerciseConfirm,
            note: "确认动作类型 \(exercise)",
            beforeSets: oldSets,
            previousExercise: oldSet.exercise,
            newExercise: exercise,
            previousRecognition: oldSet.exerciseRecognition,
            newRecognition: confirmed,
            previousMeasurementConfigID: oldSet.measurementConfigID,
            newMeasurementConfigID: oldSet.measurementConfigID
        )
        workout.boundaryRevisions = (workout.boundaryRevisions ?? []) + [revision]
        let lastSet = workout.sets.last
        let fullyLabeled = workout.exerciseLabelingStatus == .labeled
        if fullyLabeled {
            workout.exerciseLabeledAt = rawTimestamp(date)
        }
        var newMetadata = file.metadata
        newMetadata?.exercise = fullyLabeled ? lastSet?.exercise : nil
        newMetadata?.exerciseRecognition = lastSet?.exerciseRecognition
        if let lastLoad = lastSet?.loadKg {
            newMetadata?.loadKg = lastLoad
        }
        let newProvenance = updatedProvenance(
            file.provenance,
            lastSet: lastSet
        )
        let startedAtDate = isoDate(file.startedAt) ?? Date()
        let keptReps: [RepSummary] = file.reps.map { rep in
            repSummary(from: rep, fallbackDate: startedAtDate)
        }
        let mode = MFXMotionMode(rawValue: newProvenance?.motionMode ?? "")
            ?? MFXMotionMode(rawValue: lastSet?.measurementConfiguration?.motionMode ?? "")
            ?? .vertical
        let output = try jsonData(
            reps: keptReps,
            startedAt: startedAtDate,
            deviceName: file.device,
            raw: file.raw,
            motionMode: mode,
            metadata: newMetadata,
            provenance: newProvenance,
            training: workout
        )
        try output.write(to: jsonURL, options: .atomic)
        return jsonURL
    }

    private struct ReplayResult {
        let reps: [RepSummary]
        let configuration: MFXMeasurementConfiguration
    }

    private static func replayForExercise(
        file: SessionFile,
        exercise: String,
        boundaryMode: MFXTrainingBoundaryMode
    ) throws -> ReplayResult {
        guard let recorded = file.provenance?.measurementConfig else {
            throw MFXSessionArchiveError.configurationUnknown
        }
        let startedAtDate = isoDate(file.startedAt) ?? Date()
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        recorder.archiveWritesSuppressed = true
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-reanalyze-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        recorder.archiveBaseDirectory = scratch
        try recorder.engine.apply(recorded)
        recorder.engine.motionMode = MFXExerciseProfile.motionMode(for: exercise)
        recorder.engine.continuousRepsEnabled = MFXExerciseProfile.continuousRepsEnabled(
            for: exercise,
            boundaryMode: boundaryMode
        )
        recorder.engine.concentricFirstAllowed = MFXExerciseProfile.concentricFirstAllowed(
            for: exercise
        )
        var fakeTime: TimeInterval = 0
        recorder.clock = { fakeTime }

        struct Event {
            let arrival: Double
            let kind: String
            let hex: String
            let sequence: Int
        }
        var events: [Event] = []
        for (sequence, entry) in file.raw.enumerated() {
            events.append(Event(
                arrival: entry.arrival,
                kind: entry.kind,
                hex: entry.hex,
                sequence: sequence
            ))
        }
        events.sort {
            if $0.arrival != $1.arrival { return $0.arrival < $1.arrival }
            return $0.sequence < $1.sequence
        }
        for event in events {
            guard let data = decodeHex(event.hex) else { continue }
            fakeTime = event.arrival
            if event.kind == "a" {
                recorder.simulate(data)
            } else if event.kind == "g" {
                recorder.simulateGyroscope(data)
            }
        }
        let calibration = reconstructedCalibration(from: recorded)
        let configuration = MFXMeasurementConfiguration(
            engine: recorder.engine,
            calibration: calibration
        )
        let delta = startedAtDate.timeIntervalSince(recorder.sessionStartDate)
        let reps = recorder.reps.map { rep in
            RepSummary(
                index: rep.index,
                startTime: rep.startTime.addingTimeInterval(delta),
                endTime: rep.endTime.addingTimeInterval(delta),
                peakVelocity: rep.peakVelocity,
                meanVelocity: rep.meanVelocity,
                distance: rep.distance,
                duration: rep.duration,
                waveform: rep.waveform,
                descentDriveCycles: rep.descentDriveCycles,
                meanPropulsiveVelocity: rep.meanPropulsiveVelocity,
                propulsiveTime: rep.propulsiveTime,
                concentricFirst: rep.concentricFirst
            )
        }
        return ReplayResult(reps: reps, configuration: configuration)
    }

    private static func reconstructedCalibration(
        from configuration: MFXMeasurementConfiguration
    ) -> MFXGyroCalibrationResult? {
        guard let source = configuration.gyroscopeCalibrationSource,
              let residual = configuration.gyroscopeCalibrationResidualDegrees,
              let angle = configuration.gyroscopeCalibrationAngleDegrees,
              let dateText = configuration.gyroscopeCalibratedAt,
              let calibratedAt = isoDate(dateText),
              let sampleCount = configuration.gyroscopeCalibrationSampleCount else {
            return nil
        }
        return MFXGyroCalibrationResult(
            scale: configuration.gyroscopeScale,
            residualDegrees: residual,
            angleDegrees: angle,
            calibratedAt: calibratedAt,
            sampleCount: sampleCount,
            axisSigns: configuration.gyroscopeAxisSigns,
            biasLSB: configuration.gyroscopeBiasLSB,
            accelerometerAxisGains: configuration.accelerometerAxisGains,
            source: source
        )
    }

    private static func updatedProvenance(
        _ old: MFXSessionProvenance?,
        lastSet: MFXTrainingSet?
    ) -> MFXSessionProvenance? {
        guard var provenance = old else { return nil }
        if let configuration = lastSet?.measurementConfiguration {
            provenance.motionMode = configuration.motionMode
            provenance.travelScale = configuration.travelScale
            provenance.gyroscopeEnabled = configuration.gyroscopeEnabled
            provenance.gyroscopeScale = configuration.gyroscopeScale
            provenance.gyroscopeAxisSigns = configuration.gyroscopeAxisSigns
            provenance.settleQuietTime = configuration.settleQuietTime
            provenance.armingQuietTime = configuration.armingQuietTime
            provenance.continuousRepsEnabled = configuration.continuousRepsEnabled
            provenance.concentricFirstAllowed = configuration.concentricFirstAllowed
            provenance.measurementConfig = configuration
        }
        provenance.exerciseRecognition = lastSet?.exerciseRecognition
            ?? provenance.exerciseRecognition
        return provenance
    }

    private static func repSummary(
        from rep: SessionFile.Rep,
        fallbackDate: Date
    ) -> RepSummary {
        let start = isoDate(rep.start) ?? fallbackDate
        let end = isoDate(rep.end) ?? start.addingTimeInterval(rep.duration)
        return RepSummary(
            index: rep.index,
            startTime: start,
            endTime: end,
            peakVelocity: rep.peakVelocity,
            meanVelocity: rep.meanVelocity,
            distance: rep.distance,
            duration: rep.duration,
            waveform: rep.samples.map {
                MFXRepSample(id: 0, timeOffset: $0.t, velocity: $0.v, acceleration: $0.a)
            },
            descentDriveCycles: rep.descentDriveCycles,
            meanPropulsiveVelocity: rep.meanPropulsiveVelocity,
            propulsiveTime: rep.propulsiveTime ?? 0,
            concentricFirst: rep.concentricFirst ?? false
        )
    }

    private static func decodeHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data()
        data.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func rawTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: - Export

    /// All sessions in one spreadsheet: one row per rep, plus a marker row for
    /// captures that never produced a rep. Oldest first.
    public static func mergedCSV(for sessions: [ArchivedSession]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var lines = [historyCSVHeader]

        for session in sessions.sorted(by: { $0.startedAt < $1.startedAt }) {
            let sessionStamp = formatter.string(from: session.startedAt)
            if let csvURL = session.csvURL, let rows = csvRows(at: csvURL) {
                for row in rows where row.count >= 6 {
                    // session,kind,rep,timestamp,peak,mean,distance,duration
                    lines.append(
                        [sessionStamp, "rep", row[0], row[1], row[2], row[3], row[4], row[5]]
                            .joined(separator: ",")
                    )
                }
            } else if session.captureURL != nil {
                lines.append("\(sessionStamp),capture,,,,,,")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Write the combined CSV into `<base>/exports/` and return its URL.
    @discardableResult
    public static func exportMergedCSV(
        sessions: [ArchivedSession],
        in base: URL = appDocumentsDirectory
    ) throws -> URL {
        let folder = exportsDirectory(in: base)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = exportStamp()
        let url = folder.appendingPathComponent("mfx_export_\(stamp).csv")
        try Data((mergedCSV(for: sessions) + "\n").utf8).write(to: url, options: .atomic)
        pruneExports(in: folder)
        return url
    }

    /// Zip the entire `sessions/` folder (CSV + JSON + capture) into one file.
    /// Uses the system's coordinated for-uploading copy, so no ZIP dependency
    /// is needed.
    public static func exportArchiveZip(in base: URL = appDocumentsDirectory) throws -> URL {
        let source = directory(in: base)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw NSError(
                domain: "MFXSessionArchive",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "还没有可导出的存档"]
            )
        }

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var destination: URL?
        var copyError: Error?

        coordinator.coordinate(
            readingItemAt: source,
            options: .forUploading,
            error: &coordinationError
        ) { zipped in
            let folder = exportsDirectory(in: base)
            let target = folder.appendingPathComponent("mfx_sessions_\(exportStamp()).zip")
            do {
                try FileManager.default.createDirectory(
                    at: folder,
                    withIntermediateDirectories: true
                )
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.copyItem(at: zipped, to: target)
                destination = target
            } catch {
                copyError = error
            }
        }

        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
        guard let destination else {
            throw NSError(
                domain: "MFXSessionArchive",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "打包失败"]
            )
        }
        pruneExports(in: destination.deletingLastPathComponent())
        return destination
    }

    /// Folder inside Documents that receives user-facing exports.
    public static func exportsDirectory(in base: URL) -> URL {
        base.appendingPathComponent("exports", isDirectory: true)
    }

    private static func exportStamp() -> String {
        fileNameFormatter.string(from: Date())
    }

    private static func pruneExports(in folder: URL) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        guard files.count > 20 else { return }
        let sorted = files.sorted {
            modificationDate(of: $0) ?? .distantPast < modificationDate(of: $1) ?? .distantPast
        }
        for url in sorted.prefix(sorted.count - 20) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Small parsers

    /// CSV body rows (header skipped), split on commas with whitespace intact.
    private static func csvRows(at url: URL) -> [[String]]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard !lines.isEmpty else { return nil }
        return lines.dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
    }

    private static func date(fromBaseName name: String) -> Date? {
        guard name.hasPrefix("mfx_") else { return nil }
        let stamp = String(name.dropFirst("mfx_".count))
        return fileNameFormatter.date(from: stamp)
    }

    private static func modificationDate(of url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Delete the oldest sessions beyond `keeping`, removing each session's
    /// CSV and JSON sidecar together.
    private static func prune(in directory: URL, keeping: Int) {
        guard keeping > 0 else { return }
        let sessions = Dictionary(grouping: (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []) { baseKey(for: $0) }
        let names = sessions.keys.sorted()

        guard names.count > keeping else { return }
        for name in names.prefix(names.count - keeping) {
            for url in sessions[name] ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// `mfx_…_capture.json` and `mfx_….json` belong to the same session.
    private static func baseKey(for url: URL) -> String {
        var name = url.deletingPathExtension().lastPathComponent
        if name.hasSuffix("_capture") {
            name = String(name.dropLast("_capture".count))
        }
        return name
    }
}
