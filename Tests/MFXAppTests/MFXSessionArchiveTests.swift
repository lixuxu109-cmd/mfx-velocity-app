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

    // MARK: - Schema 3: metadata, provenance, MPV

    private func repWithPropulsiveFields() -> RepSummary {
        RepSummary(
            index: 1,
            startTime: start,
            endTime: start.addingTimeInterval(2),
            peakVelocity: 1.3,
            meanVelocity: 0.9,
            distance: 0.44,
            duration: 2,
            waveform: [],
            descentDriveCycles: 1,
            meanPropulsiveVelocity: 1.01,
            propulsiveTime: 0.63,
            concentricFirst: true
        )
    }

    private func sampleMetadata() -> MFXSessionMetadata {
        MFXSessionMetadata(
            athlete: "A-01",
            exercise: "back-squat",
            loadKg: 102.5,
            setIndex: 3,
            repsTarget: 5,
            notes: "belt"
        )
    }

    private func sampleProvenance(
        measurementConfig: MFXMeasurementConfiguration? = nil
    ) -> MFXSessionProvenance {
        MFXSessionProvenance(
            appVersion: "0.4.0",
            appBuild: "7",
            appCommit: "abc123",
            deviceModel: "A2P-BarSen-NPE1",
            deviceFirmware: "2.12",
            deviceSerial: "88c255AEAD4C0",
            travelScale: 1.0234,
            motionMode: "vertical",
            gyroscopeEnabled: true,
            gyroscopeScale: 0.0305,
            gyroscopeAxisSigns: [1, -1, 1],
            settleQuietTime: 1.2,
            armingQuietTime: 0.6,
            continuousRepsEnabled: true,
            concentricFirstAllowed: true,
            recordedAt: "2026-12-23T12:00:00Z",
            measurementConfig: measurementConfig
        )
    }

    private func sessionPayload(
        for session: MFXSessionArchive.ArchivedSession
    ) throws -> [String: Any] {
        let url = try XCTUnwrap(session.jsonURL)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
    }

    func testSchema3WritesMetadataProvenanceAndPropulsiveFieldsInJSONOnly() throws {
        let metadata = sampleMetadata()
        let provenance = sampleProvenance()
        let rep = repWithPropulsiveFields()
        let url = try XCTUnwrap(
            MFXSessionArchive.save(
                [rep],
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                metadata: metadata,
                provenance: provenance
            )
        )
        XCTAssertEqual(MFXSessionArchive.jsonSchemaVersion, 3)
        XCTAssertEqual(MFXSessionArchive.csvHeader,
                       "rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s")

        // The CSV columns are frozen: new contract fields stay in the JSON.
        let csv = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(csv.hasPrefix(MFXSessionArchive.csvHeader + "\n"))
        XCTAssertFalse(csv.contains("propulsive"))

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        let payload = try sessionPayload(for: session)
        XCTAssertEqual(payload["schema"] as? Int, 3)
        XCTAssertEqual((payload["metadata"] as? [String: Any])?["loadKg"] as? Double, 102.5)
        XCTAssertEqual((payload["metadata"] as? [String: Any])?["setIndex"] as? Int, 3)
        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        XCTAssertEqual(prov["appVersion"] as? String, "0.4.0")
        XCTAssertEqual(prov["deviceFirmware"] as? String, "2.12")
        XCTAssertEqual(prov["travelScale"] as? Double, 1.0234)
        XCTAssertEqual(prov["concentricFirstAllowed"] as? Bool, true)
        let reps = try XCTUnwrap(payload["reps"] as? [[String: Any]])
        XCTAssertEqual(reps[0]["meanPropulsiveVelocity"] as? Double, 1.01)
        XCTAssertEqual(reps[0]["propulsiveTime"] as? Double, 0.63)
        XCTAssertEqual(reps[0]["concentricFirst"] as? Bool, true)

        // Typed round trip through the public accessors.
        XCTAssertEqual(MFXSessionArchive.metadata(for: session), metadata)
        XCTAssertEqual(MFXSessionArchive.provenance(for: session), provenance)
        let restored = try XCTUnwrap(MFXSessionArchive.reps(for: session).first)
        XCTAssertEqual(restored.meanPropulsiveVelocity, 1.01, accuracy: 0.000001)
        XCTAssertEqual(restored.propulsiveTime, 0.63, accuracy: 0.000001)
        XCTAssertTrue(restored.concentricFirst)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(
            MFXSessionArchive.SessionFile.self,
            from: Data(contentsOf: try XCTUnwrap(session.jsonURL))
        )
        XCTAssertEqual(decoded.schema, 3)
        XCTAssertEqual(decoded.metadata, metadata)
        XCTAssertEqual(decoded.provenance, provenance)
        XCTAssertEqual(decoded.reps.first?.meanPropulsiveVelocity, 1.01)
    }

    func testSchema3CaptureCarriesMetadataAndProvenance() throws {
        let metadata = sampleMetadata()
        let provenance = sampleProvenance()
        let url = try XCTUnwrap(
            MFXSessionArchive.saveCapture(
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                raw: (0..<3).map(packet),
                metadata: metadata,
                provenance: provenance
            )
        )
        let decoded = try JSONDecoder().decode(
            MFXSessionArchive.CaptureFile.self,
            from: Data(contentsOf: url)
        )
        XCTAssertEqual(decoded.schema, 3)
        XCTAssertEqual(decoded.metadata, metadata)
        XCTAssertEqual(decoded.provenance, provenance)

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertTrue(session.isCaptureOnly)
        XCTAssertEqual(MFXSessionArchive.metadata(for: session), metadata)
        XCTAssertEqual(MFXSessionArchive.provenance(for: session)?.deviceSerial, "88c255AEAD4C0")
        XCTAssertEqual(
            MFXSessionArchive.provenance(for: session)?.travelScale ?? 0, 1.0234, accuracy: 0.000001
        )
    }

    func testSchema2SidecarWithoutV3FieldsStillReads() throws {
        _ = try MFXSessionArchive.save(
            [repWithPropulsiveFields()],
            startedAt: start,
            in: base,
            deviceName: "MFX-S-004666",
            metadata: sampleMetadata(),
            provenance: sampleProvenance()
        )
        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        let jsonURL = try XCTUnwrap(session.jsonURL)
        var payload = try sessionPayload(for: session)
        payload["schema"] = 2
        payload.removeValue(forKey: "metadata")
        payload.removeValue(forKey: "provenance")
        payload.removeValue(forKey: "motionMode")
        if var reps = payload["reps"] as? [[String: Any]] {
            for index in reps.indices {
                reps[index].removeValue(forKey: "meanPropulsiveVelocity")
                reps[index].removeValue(forKey: "propulsiveTime")
                reps[index].removeValue(forKey: "concentricFirst")
            }
            payload["reps"] = reps
        }
        let legacy = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try legacy.write(to: jsonURL)

        let legacySession = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertNil(MFXSessionArchive.metadata(for: legacySession))
        XCTAssertNil(MFXSessionArchive.provenance(for: legacySession))
        XCTAssertEqual(MFXSessionArchive.motionMode(for: legacySession), .vertical)
        let restored = try XCTUnwrap(MFXSessionArchive.reps(for: legacySession).first)
        XCTAssertEqual(restored.meanPropulsiveVelocity, restored.meanVelocity, accuracy: 0.000001)
        XCTAssertEqual(restored.propulsiveTime, 0)
        XCTAssertFalse(restored.concentricFirst)
    }

    func testSchema2REPSWithoutV3FieldsDecodes() throws {
        // A literal schema-2 rep object: no MPV / propulsiveTime /
        // concentricFirst keys at all.
        let json = """
        {
          "schema": 2,
          "device": "MFX-S-004666",
          "motionMode": "vertical",
          "startedAt": "2026-12-14T06:58:00Z",
          "savedAt": "2026-12-14T06:58:02Z",
          "reps": [{
            "index": 1,
            "start": "2026-12-14T06:58:00Z",
            "end": "2026-12-14T06:58:02Z",
            "peakVelocity": 1.3,
            "meanVelocity": 0.9,
            "distance": 0.44,
            "duration": 2,
            "descentDriveCycles": 1,
            "samples": [{"t": 0, "v": 0.1, "a": 0.2}]
          }],
          "raw": []
        }
        """
        let file = try JSONDecoder().decode(
            MFXSessionArchive.SessionFile.self,
            from: Data(json.utf8)
        )
        XCTAssertEqual(file.schema, 2)
        XCTAssertNil(file.metadata)
        XCTAssertNil(file.provenance)
        XCTAssertNil(file.reps[0].meanPropulsiveVelocity)
        XCTAssertNil(file.reps[0].propulsiveTime)
        XCTAssertNil(file.reps[0].concentricFirst)
    }

    // MARK: - Measurement configuration snapshot

    func testMeasurementConfigIDChangesWithEveryEffectiveEngineSetting() {
        let baseline = MFXMeasurementConfiguration(engine: MFXMotionEngine())
        XCTAssertEqual(baseline.configID.count, 64)
        XCTAssertEqual(baseline.measurementProfileID, "mfx.motion-engine.v1.vertical")
        XCTAssertTrue(baseline.isConfigIDConsistent)
        XCTAssertEqual(
            baseline.configID,
            MFXMeasurementConfiguration(engine: MFXMotionEngine()).configID
        )

        // Each closure changes exactly one effective measurement setting. If a
        // snapshot property is added without participating in the ID, the
        // corresponding case falls back to the baseline ID and fails here.
        let mutations: [(String, (MFXMotionEngine) -> Void)] = [
            ("motionMode", { $0.motionMode = .horizontal }),
            ("travelScale", { $0.scale = 1.0234 }),
            ("gyroscopeEnabled", { $0.gyroscopeEnabled = true }),
            ("gyroscopeScale", { $0.gyroscopeScale = 0.05825 }),
            ("gyroscopeAxisSigns", { $0.gyroscopeAxisSigns = [1, -1, 1] }),
            ("accelerometerAxisGains", { $0.accelerometerAxisGains = [1.1143, 1, 1] }),
            ("quietThreshold", { $0.quietThreshold = 900 }),
            ("triggerThreshold", { $0.triggerThreshold = 3100 }),
            ("velocityTrigger", { $0.velocityTrigger = 0.09 }),
            ("gravityTimeConstant", { $0.gravityTimeConstant = 0.6 }),
            ("calibrationDuration", { $0.calibrationDuration = 1.3 }),
            ("armingQuietTime", { $0.armingQuietTime = 0.7 }),
            ("gravityUpdateDelay", { $0.gravityUpdateDelay = 0.2 }),
            ("settleQuietTime", { $0.settleQuietTime = 1.3 }),
            ("continuousRepsEnabled", { $0.continuousRepsEnabled = true }),
            ("rolloverConfirmTime", { $0.rolloverConfirmTime = 0.11 }),
            ("concentricFirstAllowed", { $0.concentricFirstAllowed = true }),
            ("candidateQuietTimeout", { $0.candidateQuietTimeout = 0.4 }),
            ("biasTimeConstant", { $0.biasTimeConstant = 1.1 }),
            ("gyroscopeBiasTimeConstant", { $0.gyroscopeBiasTimeConstant = 11 }),
            ("gyroscopeStillGate", { $0.gyroscopeStillGate = 61 }),
            ("smoothingTimeConstant", { $0.smoothingTimeConstant = 0.011 }),
            ("maximumRepDuration", { $0.maximumRepDuration = 6.1 }),
            ("mergeVelocityGate", { $0.mergeVelocityGate = 0.31 }),
            ("minimumRepSamples", { $0.minimumRepSamples = 11 }),
            ("minimumDistance", { $0.minimumDistance = 0.09 }),
            ("minimumPeakVelocity", { $0.minimumPeakVelocity = 0.13 }),
            ("rolloverMinimumDistance", { $0.rolloverMinimumDistance = 0.31 }),
            ("rolloverQuietTopTime", { $0.rolloverQuietTopTime = 0.21 }),
            ("rolloverQuietTopVelocityFraction", {
                $0.rolloverQuietTopVelocityFraction = 0.71
            }),
            ("reversalSplit", { $0.reversalSplit = true }),
            ("plausibleGravityRange", { $0.plausibleGravityRange = 3001...19999 }),
            ("gravityConstant", { $0.gravityConstant = 9.81 }),
            ("horizontalAxisLearnWindow", { $0.horizontalAxisLearnWindow = 0.31 }),
            ("horizontalAxisLearnTimeout", { $0.horizontalAxisLearnTimeout = 0.61 }),
            ("horizontalAxisLearnMinimum", { $0.horizontalAxisLearnMinimum = 161 })
        ]

        for (name, mutate) in mutations {
            let engine = MFXMotionEngine()
            mutate(engine)
            let changed = MFXMeasurementConfiguration(engine: engine)
            XCTAssertNotEqual(
                changed.configID, baseline.configID,
                "\(name) is not represented in configID"
            )
            XCTAssertTrue(changed.isConfigIDConsistent, name)
        }
    }

    func testMeasurementConfigIDIncludesCalibrationDescriptorNotAppVersion() {
        let engine = MFXMotionEngine()
        engine.gyroscopeEnabled = true
        engine.gyroscopeScale = 0.05825
        engine.accelerometerAxisGains = [1.1143, 1, 1]
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let first = MFXGyroCalibrationResult(
            scale: 0.05825,
            residualDegrees: 0.29,
            angleDegrees: 94.76,
            calibratedAt: timestamp,
            sampleCount: 180,
            axisSigns: [1, 1, 1],
            biasLSB: [26.18, -2.32, -0.52],
            accelerometerAxisGains: [1.1143, 1, 1],
            source: "offline-fit"
        )
        let second = MFXGyroCalibrationResult(
            scale: 0.05825,
            residualDegrees: 0.30,
            angleDegrees: 94.76,
            calibratedAt: timestamp,
            sampleCount: 180,
            axisSigns: [1, 1, 1],
            biasLSB: [26.18, -2.32, -0.52],
            accelerometerAxisGains: [1.1143, 1, 1],
            source: "offline-fit"
        )
        let config = MFXMeasurementConfiguration(engine: engine, calibration: first)
        let changed = MFXMeasurementConfiguration(engine: engine, calibration: second)
        XCTAssertEqual(config.accelerometerAxisGains, [1.1143, 1, 1])
        XCTAssertEqual(config.gyroscopeCalibrationSource, "offline-fit")
        XCTAssertEqual(config.gyroscopeCalibrationSampleCount, 180)
        XCTAssertEqual(config.gyroscopeCalibrationResidualDegrees, 0.29)
        XCTAssertNotEqual(config.configID, changed.configID)

        // App/build strings describe the binary, not the measurement identity.
        let olderBuild = MFXSessionProvenance(
            appVersion: "0.4.7", appBuild: "10",
            measurementConfig: config
        )
        let newerBuild = MFXSessionProvenance(
            appVersion: "0.9.0", appBuild: "99",
            measurementConfig: config
        )
        XCTAssertEqual(olderBuild.configID, newerBuild.configID)
        XCTAssertEqual(olderBuild.measurementProfileID, config.measurementProfileID)
    }

    func testMeasurementConfigIsPersistedAndRoundTripsInProvenance() throws {
        let engine = MFXMotionEngine()
        engine.gyroscopeEnabled = true
        engine.gyroscopeScale = 0.05825
        engine.gyroscopeAxisSigns = [1, -1, 1]
        engine.accelerometerAxisGains = [1.1143, 1, 1]
        engine.rolloverMinimumDistance = 0.30
        engine.rolloverQuietTopTime = 0.20
        engine.rolloverQuietTopVelocityFraction = 0.7
        engine.continuousRepsEnabled = true
        engine.concentricFirstAllowed = true
        let config = MFXMeasurementConfiguration(engine: engine)
        let provenance = sampleProvenance(measurementConfig: config)

        let url = try XCTUnwrap(
            MFXSessionArchive.saveCapture(
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                raw: (0..<3).map(packet),
                provenance: provenance
            )
        )
        let decoded = try JSONDecoder().decode(
            MFXSessionArchive.CaptureFile.self,
            from: Data(contentsOf: url)
        )
        XCTAssertEqual(decoded.provenance?.measurementConfig, config)
        XCTAssertEqual(decoded.provenance?.configID, config.configID)

        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let stored = try XCTUnwrap(
            (payload["provenance"] as? [String: Any])?["measurementConfig"]
                as? [String: Any]
        )
        XCTAssertEqual(stored["configID"] as? String, config.configID)
        XCTAssertEqual(stored["measurementProfileID"] as? String, config.measurementProfileID)
        XCTAssertEqual(stored["accelerometerAxisGains"] as? [Double], [1.1143, 1, 1])
        XCTAssertEqual(stored["rolloverMinimumDistance"] as? Double, 0.30)
        XCTAssertEqual(stored["rolloverQuietTopTime"] as? Double, 0.20)
        XCTAssertEqual(stored["gyroscopeAxisSigns"] as? [Double], [1, -1, 1])

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertEqual(MFXSessionArchive.provenance(for: session)?.measurementConfig, config)
    }

    func testLegacySchema3ProvenanceWithoutSnapshotDoesNotInventConfig() throws {
        // A real pre-1A provenance (0.4.6 / build 9) with the old flat fields:
        // enough for display, but not enough to reconstruct gains, rollover
        // tuning or a complete config ID.
        let json = """
        {
          "schema": 3,
          "device": "MFX-S-004666",
          "startedAt": "2026-12-28T08:13:05Z",
          "savedAt": "2026-12-28T08:13:06Z",
          "motionMode": "vertical",
          "provenance": {
            "appVersion": "0.4.6",
            "appBuild": "9",
            "motionMode": "vertical",
            "travelScale": 1.0,
            "gyroscopeEnabled": true,
            "gyroscopeScale": 0.05825,
            "gyroscopeAxisSigns": [1, 1, 1],
            "settleQuietTime": 1.2,
            "armingQuietTime": 0.6,
            "continuousRepsEnabled": true,
            "concentricFirstAllowed": true,
            "recordedAt": "2026-12-28T08:13:06Z"
          },
          "reps": [],
          "raw": []
        }
        """
        let file = try JSONDecoder().decode(
            MFXSessionArchive.SessionFile.self,
            from: Data(json.utf8)
        )
        let provenance = try XCTUnwrap(file.provenance)
        XCTAssertEqual(provenance.gyroscopeScale, 0.05825)
        XCTAssertNil(provenance.measurementConfig)
        XCTAssertNil(provenance.configID)
        XCTAssertNil(provenance.measurementProfileID)
    }

    func testTamperedMeasurementConfigFailsConsistencyAndReplay() throws {
        let config = MFXMeasurementConfiguration(engine: MFXMotionEngine())
        let encoded = try JSONEncoder().encode(config)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object["accelerometerAxisGains"] = [2.0, 2.0, 2.0]
        let tamperedData = try JSONSerialization.data(withJSONObject: object)
        let tampered = try JSONDecoder().decode(
            MFXMeasurementConfiguration.self,
            from: tamperedData
        )
        XCTAssertFalse(tampered.isConfigIDConsistent)
        XCTAssertThrowsError(try MFXMotionEngine().apply(tampered)) { error in
            XCTAssertEqual(
                error as? MFXMeasurementConfigurationError,
                .inconsistentConfigID
            )
        }
    }

    // MARK: - 1B: workout → set → rep archive

    func testTrainingWorkoutRoundTripsInSessionAndCapture() throws {
        let tracker = MFXTrainingWorkoutTracker()
        let config = MFXMeasurementConfiguration(engine: MFXMotionEngine())
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_000),
            exercise: "squat",
            targetReps: 3,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20)
        ))
        _ = tracker.recordRep(MFXTrainingRepReading(
            repIndex: 1,
            completedAt: Date(timeIntervalSince1970: 1_800_000_100),
            mcv: 1.0,
            configuration: config,
            attitudeDirection: [0, 0, 1],
            streamGapCount: 0
        ))
        _ = tracker.endSet(at: Date(timeIntervalSince1970: 1_800_000_200))
        let workout = try XCTUnwrap(tracker.workout)
        XCTAssertEqual(workout.sets.count, 1)
        XCTAssertEqual(workout.sets[0].reps.count, 1)

        let captureURL = try XCTUnwrap(
            MFXSessionArchive.saveCapture(
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                raw: (0..<3).map(packet),
                provenance: sampleProvenance(),
                training: workout
            )
        )
        let capture = try JSONDecoder().decode(
            MFXSessionArchive.CaptureFile.self,
            from: Data(contentsOf: captureURL)
        )
        XCTAssertEqual(capture.training, workout)

        let csvURL = try XCTUnwrap(
            MFXSessionArchive.save(
                [rep(1)],
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                provenance: sampleProvenance(),
                training: workout
            )
        )
        let jsonURL = csvURL
            .deletingPathExtension()
            .appendingPathExtension("json")
        let session = try JSONDecoder().decode(
            MFXSessionArchive.SessionFile.self,
            from: Data(contentsOf: jsonURL)
        )
        XCTAssertEqual(session.training, workout)
        XCTAssertEqual(session.training?.sets.first?.setIndex, 1)
        XCTAssertEqual(session.training?.sets.first?.reps.first?.repIndex, 1)
        // This synthetic config deliberately has no gyro calibration, so the
        // enforced gate records the suspension reason in the archived rep.
        XCTAssertEqual(
            session.training?.sets.first?.reps.first?.qualityReasons,
            [.setAdviceSuspended]
        )
        XCTAssertTrue(
            session.training?.sets.first?.gateReasons.contains(.missingCalibration) == true
        )

        // Legacy archives without `training` still decode; nil is the truth.
        let archived = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: base).first)
        XCTAssertNotNil(MFXSessionArchive.provenance(for: archived))
    }

    func testCorrectedAutomaticTrainingFiltersCSVAndKeepsRawAndAudit() throws {
        let tracker = MFXTrainingWorkoutTracker()
        let config = MFXMeasurementConfiguration(engine: MFXMotionEngine())
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(tracker.beginSet(
            at: at,
            exercise: "squat",
            targetReps: 3,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(),
            boundaryMode: .automatic,
            autoSetGapSeconds: 20
        ))
        _ = tracker.recordRep(MFXTrainingRepReading(
            repIndex: 1,
            completedAt: at.addingTimeInterval(1),
            mcv: 1.0,
            configuration: config,
            attitudeDirection: [0, 0, 1],
            streamGapCount: 0
        ))
        _ = tracker.recordRep(MFXTrainingRepReading(
            repIndex: 2,
            completedAt: at.addingTimeInterval(2),
            mcv: 0.9,
            configuration: config,
            attitudeDirection: [0, 0, 1],
            streamGapCount: 0
        ))
        _ = tracker.endSet(at: at.addingTimeInterval(3), reason: .inactivity)
        let original = try XCTUnwrap(tracker.workout)
        var corrected = original
        try corrected.excludeRep(
            repIndex: 2,
            inSetID: corrected.sets[0].id,
            at: at.addingTimeInterval(60)
        )
        XCTAssertEqual(corrected.sets[0].reps.map(\.repIndex), [1])
        XCTAssertEqual(corrected.boundaryRevisions?.last?.kind, .excludeRep)
        XCTAssertEqual(corrected.boundaryRevisions?.last?.beforeSets[0].reps.count, 2)

        let csvURL = try XCTUnwrap(
            MFXSessionArchive.save(
                [rep(1), rep(2)],
                startedAt: start,
                in: base,
                deviceName: "MFX-S-004666",
                raw: (0..<3).map(packet),
                provenance: sampleProvenance(),
                training: original
            )
        )
        let jsonURL = csvURL.deletingPathExtension().appendingPathExtension("json")

        _ = try MFXSessionArchive.saveCorrectedTraining(corrected, in: jsonURL)
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        XCTAssertEqual((payload["reps"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((payload["raw"] as? [[String: Any]])?.count, 3)
        XCTAssertEqual(
            MFXSessionArchive.trainingWorkout(in: jsonURL),
            corrected
        )
        let training = try XCTUnwrap(payload["training"] as? [String: Any])
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        XCTAssertEqual((sets[0]["reps"] as? [[String: Any]])?.count, 1)
        let revisions = try XCTUnwrap(training["boundaryRevisions"] as? [[String: Any]])
        XCTAssertEqual(revisions.count, 1)
        XCTAssertEqual(revisions[0]["kind"] as? String, "excludeRep")
        let before = try XCTUnwrap(revisions[0]["beforeSets"] as? [[String: Any]])
        XCTAssertEqual((before[0]["reps"] as? [[String: Any]])?.count, 2)

        let csv = try String(contentsOf: csvURL, encoding: .utf8)
        XCTAssertEqual(csv.split(separator: "\n").count, 2, "header plus one remaining rep")
        XCTAssertTrue(csv.hasPrefix(MFXSessionArchive.csvHeader + "\n1,"))
    }
}
