import XCTest
@testable import MFXCore

/// Automatic per-session CSV archive: one file per session, rewritten after
/// every rep, oldest files pruned.
final class MFXSessionArchiveTests: XCTestCase {

    private var base: URL!
    private let start = Date(timeIntervalSince1970: 1_797_231_661) // 2026-12-14T06:58:…Z-ish

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func rep(_ index: Int) -> RepSummary {
        let trace = (0..<5).map { step in
            MFXRepSample(
                id: step,
                timeOffset: Double(step) * 0.04,
                velocity: Double(step) * 0.2 - 0.2,
                acceleration: Double(step) * 0.5 - 1.0
            )
        }
        return RepSummary(
            index: index,
            startTime: start.addingTimeInterval(Double(index * 4)),
            endTime: start.addingTimeInterval(Double(index * 4) + 2),
            peakVelocity: 1.3,
            meanVelocity: 0.9,
            distance: 0.44,
            duration: 2,
            waveform: trace,
            descentDriveCycles: 1
        )
    }

    private func csvFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: MFXSessionArchive.directory(in: base),
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "csv" }
    }

    func testNoRepMeansNoFile() throws {
        let url = try MFXSessionArchive.save([], startedAt: start, in: base)
        XCTAssertNil(url)
        let dir = MFXSessionArchive.directory(in: base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testWritesHeaderAndRows() throws {
        let url = try XCTUnwrap(
            MFXSessionArchive.save(
                [rep(1), rep(2)],
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666"
            )
        )
        XCTAssertEqual(url.lastPathComponent, MFXSessionArchive.fileName(for: start))
        XCTAssertTrue(url.pathExtension == "csv")

        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.first.map(String.init), MFXSessionArchive.csvHeader)
        XCTAssertEqual(lines.count, 3) // header + 2 reps
        XCTAssertTrue(lines[1].hasPrefix("1,"))
        XCTAssertTrue(lines[2].hasPrefix("2,"))

        // The JSON sidecar carries the trace next to the summary.
        let jsonURL = url.deletingLastPathComponent()
            .appendingPathComponent(MFXSessionArchive.jsonFileName(for: start))
        let payload = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        let session = try XCTUnwrap(payload)
        XCTAssertEqual(session["schema"] as? Int, MFXSessionArchive.jsonSchemaVersion)
        XCTAssertEqual(session["device"] as? String, "MFX-S-004666")
        let reps = try XCTUnwrap(session["reps"] as? [[String: Any]])
        XCTAssertEqual(reps.count, 2)
        XCTAssertEqual(reps[0]["index"] as? Int, 1)
        XCTAssertEqual(reps[0]["descentDriveCycles"] as? Int, 1)
        let samples = try XCTUnwrap(reps[0]["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.count, 5)
        XCTAssertEqual(samples[1]["t"] as? Double ?? -1, 0.04, accuracy: 0.0001)
    }

    func testRewriteKeepsSameFileAndAddsRows() throws {
        _ = try MFXSessionArchive.save([rep(1)], startedAt: start, in: base)
        let url = try XCTUnwrap(
            MFXSessionArchive.save([rep(1), rep(2), rep(3)], startedAt: start, in: base)
        )
        XCTAssertEqual(try csvFiles().count, 1, "the session keeps one CSV as reps accumulate")
        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 4)
    }

    func testRetentionPrunesOldestSessions() throws {
        for offset in 0..<4 {
            let sessionStart = start.addingTimeInterval(Double(offset) * 3600)
            _ = try MFXSessionArchive.save(
                [rep(1)],
                startedAt: sessionStart,
                in: base,
                retention: 2
            )
        }
        let names = try csvFiles().map(\.lastPathComponent).sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(names[0], MFXSessionArchive.fileName(for: start.addingTimeInterval(2 * 3600)))
        XCTAssertEqual(names[1], MFXSessionArchive.fileName(for: start.addingTimeInterval(3 * 3600)))

        // The pruned sessions' JSON sidecars go with them.
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: MFXSessionArchive.directory(in: base),
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(leftovers.count, 4, "two sessions × (csv + json)")
        XCTAssertFalse(leftovers.contains(MFXSessionArchive.jsonFileName(for: start)))
    }

    func testCSVTextMatchesManualExportColumns() {
        let text = MFXSessionArchive.csvText(for: [rep(1), rep(2)])
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].split(separator: ",").count, 6)
    }
}