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

    // MARK: - History (record page)

    private func packet(_ index: Int) -> MFXSessionArchive.RawPacket {
        MFXSessionArchive.RawPacket(
            t: Double(index) * 0.01,
            arrival: Double(index) * 0.01,
            kind: "a",
            counter: index,
            hex: String(repeating: "00", count: 20)
        )
    }

    func testArchivedSessionsListsRepsAndCaptureNewestFirst() throws {
        _ = try MFXSessionArchive.save([rep(1)], startedAt: start, in: base, deviceName: "MFX-A")
        _ = try MFXSessionArchive.save(
            [rep(1), rep(2)],
            startedAt: start.addingTimeInterval(3600),
            in: base
        )
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start.addingTimeInterval(7200),
            in: base,
            deviceName: "MFX-A",
            raw: (0..<4).map(packet)
        )

        let sessions = MFXSessionArchive.archivedSessions(in: base)
        XCTAssertEqual(sessions.count, 3)
        XCTAssertEqual(sessions[0].repCount, 0)
        XCTAssertTrue(sessions[0].isCaptureOnly)
        XCTAssertEqual(sessions[1].repCount, 2)
        XCTAssertEqual(sessions[2].repCount, 1)

        // Newest first.
        XCTAssertEqual(sessions[0].startedAt, start.addingTimeInterval(7200))
        XCTAssertEqual(sessions[2].startedAt, start)

        // A session's files are grouped into one row.
        let newestRepSession = sessions[1]
        XCTAssertNotNil(newestRepSession.csvURL)
        XCTAssertNotNil(newestRepSession.jsonURL)
        XCTAssertTrue(newestRepSession.hasReps)
        XCTAssertEqual(newestRepSession.peakVelocity, 1.3, accuracy: 0.0001)
        XCTAssertEqual(newestRepSession.totalDistance, 0.88, accuracy: 0.0001)
    }

    func testFirstRepRemovesCaptureSidecarOfTheSameSession() throws {
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start,
            in: base,
            raw: (0..<4).map(packet)
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: MFXSessionArchive.directory(in: base)
                    .appendingPathComponent(MFXSessionArchive.captureFileName(for: start))
                    .path
            )
        )

        _ = try MFXSessionArchive.save([rep(1)], startedAt: start, in: base)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: MFXSessionArchive.directory(in: base)
                    .appendingPathComponent(MFXSessionArchive.captureFileName(for: start))
                    .path
            ),
            "the JSON sidecar carries the raw packets now"
        )
        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(session.repCount, 1)
        XCTAssertNil(session.captureURL)
    }

    func testArchivedSessionRestoresRepsFromJSONSidecar() throws {
        _ = try MFXSessionArchive.save([rep(1), rep(2)], startedAt: start, in: base)
        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        let reps = MFXSessionArchive.reps(for: session)
        XCTAssertEqual(reps.count, 2)
        XCTAssertEqual(reps[0].index, 1)
        XCTAssertEqual(reps[0].peakVelocity, 1.3, accuracy: 0.0001)
        XCTAssertEqual(reps[0].waveform.count, 5)
        XCTAssertEqual(
            reps[0].startTime.timeIntervalSince1970,
            start.addingTimeInterval(4).timeIntervalSince1970,
            accuracy: 1
        )
    }

    func testArchivedSessionExposesDeviceFromSidecar() throws {
        _ = try MFXSessionArchive.save(
            [rep(1)],
            startedAt: start,
            in: base,
            deviceName: "MFX-S-004666"
        )
        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(MFXSessionArchive.deviceName(for: session), "MFX-S-004666")
    }

    func testArchivedSessionRestoresRepsFromLegacyCSVOnly() throws {
        let csvURL = try XCTUnwrap(
            MFXSessionArchive.save([rep(1), rep(2)], startedAt: start, in: base)
        )
        // Emulates a session saved by an older build (no JSON sidecar).
        try FileManager.default.removeItem(
            at: csvURL.deletingLastPathComponent()
                .appendingPathComponent(MFXSessionArchive.jsonFileName(for: start))
        )

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertNotNil(session.csvURL)
        XCTAssertNil(session.jsonURL)
        let reps = MFXSessionArchive.reps(for: session)
        XCTAssertEqual(reps.count, 2)
        XCTAssertEqual(reps[1].index, 2)
    }

    func testMergedCSVHasRepsAndCaptureMarker() throws {
        _ = try MFXSessionArchive.save([rep(1), rep(2)], startedAt: start, in: base)
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start.addingTimeInterval(3600),
            in: base,
            raw: (0..<4).map(packet)
        )
        let sessions = MFXSessionArchive.archivedSessions(in: base)
        let csv = MFXSessionArchive.mergedCSV(for: sessions)
        let lines = csv.split(separator: "\n")
        XCTAssertEqual(lines.first.map(String.init), MFXSessionArchive.historyCSVHeader)
        XCTAssertEqual(lines.count, 4, "header + 2 reps + 1 capture marker")
        XCTAssertEqual(lines[1].split(separator: ",").count, 8)
        XCTAssertTrue(lines[1].contains(",rep,"))
        XCTAssertTrue(lines[3].contains(",capture,"))
    }

    func testExportMergedCSVWritesIntoExportsFolder() throws {
        _ = try MFXSessionArchive.save([rep(1)], startedAt: start, in: base)
        let url = try MFXSessionArchive.exportMergedCSV(
            sessions: MFXSessionArchive.archivedSessions(in: base),
            in: base
        )
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "exports")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(MFXSessionArchive.historyCSVHeader))
    }

    func testExportArchiveZipContainsAllSessionFiles() throws {
        _ = try MFXSessionArchive.save([rep(1)], startedAt: start, in: base)
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start.addingTimeInterval(3600),
            in: base,
            raw: (0..<3).map(packet)
        )
        let url = try MFXSessionArchive.exportArchiveZip(in: base)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B], "ZIP magic bytes")
        XCTAssertGreaterThan(data.count, 100)
    }

    func testRetentionTreatsCaptureAndRepsAsOneSession() throws {
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start,
            in: base,
            raw: (0..<3).map(packet)
        )
        _ = try MFXSessionArchive.save(
            [rep(1)],
            startedAt: start.addingTimeInterval(3600),
            in: base,
            retention: 1
        )
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: MFXSessionArchive.directory(in: base),
            includingPropertiesForKeys: nil
        ).map(\.lastPathComponent)
        XCTAssertEqual(leftovers.count, 2, "only the newest session's csv + json")
        XCTAssertFalse(leftovers.contains(MFXSessionArchive.captureFileName(for: start)))
    }

    /// The sidecar records which axis the session was measured along. The field
    /// is optional so every session written before it existed still reads as
    /// vertical; the CSV stays untouched (bench/export depend on its columns).
    func testMotionModeIsRecordedAndLegacyFilesReadAsVertical() throws {
        let url = try XCTUnwrap(
            MFXSessionArchive.save(
                [rep(1)],
                startedAt: start,
                in: base,
                motionMode: .horizontal
            )
        )
        let jsonURL = url.deletingLastPathComponent()
            .appendingPathComponent(MFXSessionArchive.jsonFileName(for: start))
        var payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        XCTAssertEqual(payload["motionMode"] as? String, "horizontal")
        XCTAssertEqual(payload["schema"] as? Int, MFXSessionArchive.jsonSchemaVersion)

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(MFXSessionArchive.motionMode(for: session), .horizontal)

        // The CSV columns are unchanged: mode lives only in the sidecar.
        let csv = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(csv.hasPrefix(MFXSessionArchive.csvHeader + "\n"))

        // A sidecar written before the field existed (or by an older build).
        payload.removeValue(forKey: "motionMode")
        let legacy = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try legacy.write(to: jsonURL)
        let legacySession = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(
            MFXSessionArchive.motionMode(for: legacySession), .vertical,
            "a missing motionMode must read as vertical"
        )
    }

    func testCaptureSidecarRecordsMotionMode() throws {
        _ = try MFXSessionArchive.saveCapture(
            startedAt: start,
            in: base,
            raw: (0..<3).map(packet),
            motionMode: .horizontal
        )
        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(MFXSessionArchive.motionMode(for: session), .horizontal)
        XCTAssertTrue(session.isCaptureOnly)
    }
}
