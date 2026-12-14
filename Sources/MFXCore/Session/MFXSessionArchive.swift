import Foundation

/// Keeps a CSV copy of every session on disk, without waiting for the user to
/// press "导出".
///
/// Sessions land in `<Documents>/sessions/mfx_yyyyMMdd_HHmmss.csv` (the session
/// start time). The file is rewritten after every rep, so it is complete even
/// if the app is killed or the phone dies mid-session, and only the newest
/// `retentionLimit` sessions are kept.
public enum MFXSessionArchive {

    /// Sub-directory of Documents that holds the session files.
    public static let directoryName = "sessions"

    /// How many session files to keep.
    public static let retentionLimit = 30

    /// Header line shared by the archive and the manual export.
    public static let csvHeader =
        "rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s"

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
        "mfx_\(fileNameFormatter.string(from: start)).csv"
    }

    // MARK: - CSV

    /// The full CSV text for a list of reps (header + one row per rep).
    public static func csvText(for reps: [RepSummary]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var lines = [csvHeader]
        for rep in reps {
            lines.append(
                "\(rep.index),\(formatter.string(from: rep.startTime)),"
                + "\(rep.peakVelocity),\(rep.meanVelocity),\(rep.distance),\(rep.duration)"
            )
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Saving

    /// Rewrite the session file for `reps`. Returns nil when there is nothing
    /// to save yet (no rep ⇒ no file), and throws only on real I/O failures.
    @discardableResult
    public static func save(
        _ reps: [RepSummary],
        startedAt: Date,
        in base: URL = appDocumentsDirectory,
        retention: Int = retentionLimit
    ) throws -> URL? {
        guard !reps.isEmpty else { return nil }

        let directory = directory(in: base)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        let url = directory.appendingPathComponent(fileName(for: startedAt))
        let data = Data((csvText(for: reps) + "\n").utf8)
        try data.write(to: url, options: .atomic)

        prune(in: directory, keeping: retention)
        return url
    }

    /// Delete the oldest session files beyond `keeping`.
    private static func prune(in directory: URL, keeping: Int) {
        guard keeping > 0 else { return }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ))?.filter { $0.pathExtension.lowercased() == "csv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

        guard files.count > keeping else { return }
        for url in files.prefix(files.count - keeping) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}