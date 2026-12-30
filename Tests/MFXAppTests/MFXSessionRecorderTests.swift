import XCTest
@testable import MFXCore

/// Wiring tests: real 20-byte accelerometer packets in through the client,
/// motion engine, recorder, rep list and CSV out.
final class MFXSessionRecorderTests: XCTestCase {

    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!
    /// Deterministic frame clock, advanced by the feed helpers.
    private var fakeTime: TimeInterval = 0
    /// Incrementing packet counter so the recorder's device clock advances.
    private var packetCounter: UInt16 = 0
    /// Archive target for this test (never the app's real Documents folder).
    private var archiveBase: URL!

    override func setUp() {
        super.setUp()
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
        fakeTime = 0
        recorder.clock = { [weak self] in self?.fakeTime ?? 0 }
        archiveBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-recorder-archive-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: archiveBase, withIntermediateDirectories: true)
        recorder.archiveBaseDirectory = archiveBase
    }

    override func tearDown() {
        recorder.stopSimulation()
        if let archiveBase { try? FileManager.default.removeItem(at: archiveBase) }
        recorder = nil
        bleClient = nil
        archiveBase = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func feed(_ x: Double, _ y: Double, _ z: Double, at time: TimeInterval? = nil) {
        if let time { fakeTime = time } else { fakeTime += 0.04 }
        packetCounter &+= 1
        let packet = MFXProtocol.encodeAccelerometer(counter: packetCounter, x: x, y: y, z: z)
        recorder.simulate(packet)
    }

    /// Feed a stretch of the demo waveform. The engine clamps a zero time step
    /// to 20 ms, so a tight loop still advances a plausible amount of time.
    private func feedDemo(seconds: Double, samplesPerSecond: Double = 25) {
        let step = 1.0 / samplesPerSecond
        var time = 0.0
        while time < seconds {
            let sample = MFXDemoPlayback.sample(at: time)
            feed(sample.x, sample.y, sample.z, at: time)
            time += step
        }
    }

    private func feedQuiet(packets: Int) {
        let gravity = MFXDemoPlayback.restingGravity
        for _ in 0..<packets {
            feed(gravity[0], gravity[1], gravity[2])
        }
    }

    /// Like `feedDemo`, but starts at the current test clock instead of
    /// rewinding to zero (needed after a quiet lead-in / set start).
    private func feedDemoStartingNow(seconds: Double) {
        let start = fakeTime
        var time = 0.0
        while time < seconds {
            let sample = MFXDemoPlayback.sample(at: time)
            fakeTime = start + time
            feed(sample.x, sample.y, sample.z, at: fakeTime)
            time += 0.04
        }
    }

    private func validGyroCalibration() -> MFXGyroCalibrationResult {
        MFXGyroCalibrationResult(
            scale: 0.05825,
            residualDegrees: 0.29,
            angleDegrees: 94.76,
            calibratedAt: Date(timeIntervalSince1970: 1_800_000_000),
            sampleCount: 180,
            axisSigns: [1, 1, 1],
            biasLSB: [26.18, -2.32, -0.52],
            accelerometerAxisGains: [1, 1, 1],
            source: "offline-fit"
        )
    }

    private func validTrainingConfiguration() -> MFXMeasurementConfiguration {
        let engine = MFXMotionEngine()
        engine.gyroscopeEnabled = true
        engine.gyroscopeScale = validGyroCalibration().scale
        engine.gyroscopeAxisSigns = [1, 1, 1]
        engine.accelerometerAxisGains = [1, 1, 1]
        return MFXMeasurementConfiguration(
            engine: engine,
            calibration: validGyroCalibration()
        )
    }

    private func trainingReading(
        index: Int,
        mcv: Double,
        configuration: MFXMeasurementConfiguration,
        attitude: [Double] = [0, 0, 1],
        streamGapCount: Int = 0
    ) -> MFXTrainingRepReading {
        MFXTrainingRepReading(
            repIndex: index,
            completedAt: Date(timeIntervalSince1970: 1_800_000_100 + Double(index)),
            mcv: mcv,
            configuration: configuration,
            attitudeDirection: attitude,
            streamGapCount: streamGapCount
        )
    }

    private func feedFrame(_ data: Data) {
        fakeTime += 0.04
        recorder.simulate(data)
    }

    private func jsonSidecar(for csvURL: URL) throws -> [String: Any] {
        let jsonURL = csvURL.deletingLastPathComponent()
            .appendingPathComponent(
                MFXSessionArchive.jsonFileName(for: recorder.sessionStartDate)
            )
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
    }

    // MARK: - Frame ingestion

    func testPacketsReachTheEngineAndBringItLive() {
        XCTAssertEqual(recorder.frameCount, 0)
        XCTAssertFalse(recorder.isCalibrated)

        feedQuiet(packets: 60)

        XCTAssertEqual(recorder.frameCount, 60)
        XCTAssertTrue(recorder.isCalibrated)
        XCTAssertFalse(recorder.recentVelocities.isEmpty)
        XCTAssertEqual(bleClient.frameCounts[MFXProtocol.accelerometerCharacteristicUUID], 60)
        XCTAssertTrue(bleClient.dataStreamIsLive)
    }

    func testNonAccelerometerFramesAreIgnored() {
        let gyro = MFXProtocol.gyroscopeCharacteristicUUID
        bleClient.onFrame?(gyro, MFXProtocol.encodeAccelerometer(counter: 1, x: 1, y: 2, z: 3))
        XCTAssertEqual(recorder.frameCount, 0)
        XCTAssertTrue(recorder.reps.isEmpty)
    }

    func testUndecodableFrameIsIgnored() {
        feedFrame(Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(recorder.frameCount, 0)
    }

    // MARK: - Reps

    func testSyntheticSquatProducesARep() {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)

        XCTAssertGreaterThan(recorder.frameCount, 100)
        XCTAssertEqual(recorder.reps.count, 1, "discard: \(recorder.lastDiscardMessage ?? "none")")

        guard let rep = recorder.reps.first else { return }
        XCTAssertEqual(rep.index, 1)
        XCTAssertGreaterThan(rep.distance, 0.05)
        XCTAssertGreaterThan(rep.peakVelocity, 0)
        XCTAssertGreaterThanOrEqual(rep.peakVelocity, rep.meanVelocity)
        XCTAssertGreaterThan(rep.duration, 0)
        XCTAssertLessThan(rep.endTime.timeIntervalSinceNow, 60)
    }

    func testStillSensorProducesNoReps() {
        feedQuiet(packets: 400)
        XCTAssertTrue(recorder.reps.isEmpty)
    }

    /// The sensor can pause for minutes while its 16-bit packet clock advances
    /// only a few counts. On resume the old bar orientation is stale; the
    /// recorder must re-learn gravity yet keep the session's rep numbering.
    func testLongWallGapRecalibratesAndPreservesRepNumbering() {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertTrue(recorder.isCalibrated)
        XCTAssertEqual(recorder.engine.repCount, 1)

        fakeTime += 537.0
        feedQuiet(packets: 1)
        XCTAssertFalse(recorder.isCalibrated, "a long silence must invalidate the frozen gravity")
        XCTAssertFalse(recorder.engine.isArmed)
        XCTAssertEqual(recorder.engine.repCount, 1, "session numbering must survive the gap")
        XCTAssertEqual(recorder.reps.count, 1)

        // 1.2 s of quiet packets is enough to re-learn gravity from the new pose.
        feedQuiet(packets: 40)
        XCTAssertTrue(recorder.isCalibrated)
        XCTAssertEqual(recorder.engine.repCount, 1)
        XCTAssertEqual(recorder.reps.count, 1)
    }

    // MARK: - Session management

    func testResetClearsEverything() {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertFalse(recorder.reps.isEmpty)

        recorder.reset()

        XCTAssertTrue(recorder.reps.isEmpty)
        XCTAssertEqual(recorder.frameCount, 0)
        XCTAssertEqual(recorder.peakVelocity, 0)
        XCTAssertEqual(recorder.liveVelocity, 0)
        XCTAssertEqual(recorder.liveDisplacement, 0)
        XCTAssertTrue(recorder.recentVelocities.isEmpty)
        XCTAssertFalse(recorder.isCalibrated)
    }

    func testPeakVelocitySurvivesResetFreeSession() {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertGreaterThan(recorder.peakVelocity, 0)
        XCTAssertEqual(recorder.reps.count, 1)
    }

    // MARK: - Auto archive

    func testRepAutoArchivesSessionCSV() throws {
        XCTAssertNil(recorder.lastArchiveURL)
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)

        let url = try XCTUnwrap(recorder.lastArchiveURL, "a rep should archive the session")
        XCTAssertNil(recorder.archiveError)
        XCTAssertTrue(url.path.contains("sessions/"))
        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, recorder.reps.count + 1)
        XCTAssertEqual(lines.first, Substring(MFXSessionArchive.csvHeader))

        // Trace sidecar lands next to the summary.
        let sidecars = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        XCTAssertEqual(sidecars.count, 1)
        let session = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecars[0])) as? [String: Any]
        let reps = try XCTUnwrap(session?["reps"] as? [[String: Any]])
        XCTAssertEqual(reps.count, recorder.reps.count)
        XCTAssertFalse((reps[0]["samples"] as? [[String: Any]])?.isEmpty ?? true)

        // Raw packets are kept for offline validation against video truth.
        let raw = try XCTUnwrap(session?["raw"] as? [[String: Any]])
        XCTAssertGreaterThan(raw.count, 100)
        XCTAssertEqual(raw.first?["kind"] as? String, "a")
        XCTAssertEqual((raw.first?["hex"] as? String)?.count, 40)
        XCTAssertNotNil(raw.first?["counter"] as? Int)

        // The rep's trace is the movement window: descent negative, ascent positive.
        let samples = try XCTUnwrap(reps[0]["samples"] as? [[String: Any]])
        let velocities = samples.compactMap { $0["v"] as? Double }
        XCTAssertLessThan(velocities.min() ?? 0, 0)
        XCTAssertGreaterThan(velocities.max() ?? 0, 0)
    }

    func testArchiveKeepsOneFileForTheSession() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        let first = try XCTUnwrap(recorder.lastArchiveURL)
        feedDemo(seconds: MFXDemoPlayback.cycle * 2)

        let second = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertEqual(first, second, "the session keeps one file as reps accumulate")
        let rows = try String(contentsOf: second, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(rows.count, recorder.reps.count + 1)
    }

    func testFlushArchiveWritesCaptureWithoutWaitingForThrottle() throws {
        feedQuiet(packets: 10)
        XCTAssertEqual(recorder.rawPacketCount, 10)
        XCTAssertNil(recorder.lastArchiveURL, "the 5 s throttle has not fired yet")

        recorder.flushArchive()

        let url = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_capture.json"))
        let data = try Data(contentsOf: url)
        let capture = try JSONDecoder().decode(MFXSessionArchive.CaptureFile.self, from: data)
        XCTAssertEqual(capture.packetCount, 10)
        XCTAssertEqual(capture.raw.count, 10)
    }

    func testResetSavesTheTailOfACaptureOnlySession() throws {
        feedQuiet(packets: 40)
        XCTAssertEqual(recorder.rawPacketCount, 40)

        recorder.reset()

        let files = try FileManager.default.contentsOfDirectory(
            at: MFXSessionArchive.directory(in: archiveBase),
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasSuffix("_capture.json") }
        let url = try XCTUnwrap(files.first)
        let data = try Data(contentsOf: url)
        let capture = try JSONDecoder().decode(MFXSessionArchive.CaptureFile.self, from: data)
        XCTAssertEqual(capture.packetCount, 40, "reset flushes the last packets before clearing")
        XCTAssertEqual(recorder.rawPacketCount, 0)
    }

    /// The recorder archives the axis it measured along, and horizontal mode
    /// genuinely ignores a vertical movement (the demo squat has no horizontal
    /// component). This is the wiring `engine.motionMode → sidecar`.
    func testHorizontalModeArchivesItsModeAndIgnoresVerticalMovement() throws {
        recorder.engine.motionMode = .horizontal
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)

        XCTAssertEqual(recorder.reps.count, 0, "a vertical squat has no horizontal projection")
        recorder.flushArchive()
        let url = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_capture.json"))
        let payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        XCTAssertEqual(payload["motionMode"] as? String, "horizontal")
        XCTAssertEqual(payload["schema"] as? Int, MFXSessionArchive.jsonSchemaVersion)

        let session = try XCTUnwrap(MFXSessionArchive.archivedSessions(in: archiveBase).first)
        XCTAssertEqual(MFXSessionArchive.motionMode(for: session), .horizontal)
    }

    // MARK: - CSV

    func testCSVExportWritesHeaderAndRows() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-csv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = try recorder.exportCSV(to: directory)
        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n")

        XCTAssertEqual(lines.first, "rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s")
        XCTAssertEqual(lines.count, 2, "one rep → header + one row")
        XCTAssertTrue(lines[1].hasPrefix("1,"))
    }

    // MARK: - Schema 3: metadata & provenance

    func testSetMetadataRewritesRepArchiveAndProvenance() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)

        let metadata = MFXSessionMetadata(
            athlete: "A-01",
            exercise: "back-squat",
            loadKg: 100,
            setIndex: 2,
            repsTarget: 5,
            notes: "first working set"
        )
        recorder.setMetadata(metadata)
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertNil(recorder.archiveError)
        var payload = try jsonSidecar(for: csvURL)
        XCTAssertEqual(payload["schema"] as? Int, 3)
        let stored = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(stored["athlete"] as? String, "A-01")
        XCTAssertEqual(stored["loadKg"] as? Double, 100)
        XCTAssertEqual(stored["setIndex"] as? Int, 2)
        XCTAssertEqual(recorder.metadata, metadata)

        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        XCTAssertFalse((prov["appVersion"] as? String ?? "").isEmpty)
        XCTAssertNotNil(prov["appBuild"] as? String)
        XCTAssertEqual(prov["travelScale"] as? Double, recorder.engine.scale)
        XCTAssertEqual(prov["motionMode"] as? String, recorder.engine.motionMode.rawValue)
        XCTAssertEqual(prov["gyroscopeEnabled"] as? Bool, recorder.engine.gyroscopeEnabled)
        XCTAssertEqual(prov["gyroscopeScale"] as? Double, recorder.engine.gyroscopeScale)
        XCTAssertEqual(prov["settleQuietTime"] as? Double, recorder.engine.settleQuietTime)
        XCTAssertEqual(prov["armingQuietTime"] as? Double, recorder.engine.armingQuietTime)
        XCTAssertFalse((prov["recordedAt"] as? String ?? "").isEmpty)
        let reps = try XCTUnwrap(payload["reps"] as? [[String: Any]])
        XCTAssertNotNil(reps[0]["meanPropulsiveVelocity"] as? Double)
        XCTAssertNotNil(reps[0]["propulsiveTime"] as? Double)
        XCTAssertNotNil(reps[0]["concentricFirst"] as? Bool)

        // The in-place edit also rewrites the archive immediately.
        recorder.updateMetadata {
            $0.loadKg = 102.5
            $0.notes = "second attempt"
        }
        payload = try jsonSidecar(for: csvURL)
        let updated = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(updated["loadKg"] as? Double, 102.5)
        XCTAssertEqual(updated["notes"] as? String, "second attempt")
        XCTAssertEqual(updated["athlete"] as? String, "A-01")
    }

    func testSetMetadataFlushesCaptureOnlySession() throws {
        feedQuiet(packets: 10)
        XCTAssertNil(recorder.lastArchiveURL, "capture throttle has not fired")

        let metadata = MFXSessionMetadata(
            athlete: "A-01", exercise: "back-squat", loadKg: 80, setIndex: 1
        )
        recorder.setMetadata(metadata)
        let url = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_capture.json"))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        XCTAssertEqual(payload["schema"] as? Int, 3)
        XCTAssertEqual((payload["metadata"] as? [String: Any])?["loadKg"] as? Double, 80)
        XCTAssertEqual((payload["metadata"] as? [String: Any])?["setIndex"] as? Int, 1)
        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        XCTAssertFalse((prov["appVersion"] as? String ?? "").isEmpty)
        XCTAssertEqual(prov["travelScale"] as? Double, recorder.engine.scale)
        XCTAssertEqual(payload["packetCount"] as? Int, 10)
    }

    /// Switching from one named exercise to another must not rewrite the
    /// finished lift's archive as the next lift or carry its reps over.
    func testChangingExerciseArchivesSessionAndStartsFresh() throws {
        recorder.setMetadata(MFXSessionMetadata(
            athlete: "A-01", exercise: "squat", loadKg: 20, setIndex: 1
        ))
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertEqual(recorder.reps.first?.index, 1)

        recorder.setMetadata(MFXSessionMetadata(
            athlete: "A-01", exercise: "deadlift", loadKg: 60, setIndex: 1
        ))
        XCTAssertTrue(recorder.reps.isEmpty, "new exercise starts a fresh session")
        XCTAssertEqual(recorder.rawPacketCount, 0)
        XCTAssertEqual(recorder.frameCount, 0)
        XCTAssertEqual(recorder.engine.repCount, 0)
        XCTAssertFalse(recorder.isCalibrated)
        XCTAssertEqual(recorder.metadata.exercise, "deadlift")
        XCTAssertEqual(recorder.metadata.loadKg, 60)

        fakeTime = 0
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertEqual(recorder.reps.first?.index, 1, "indices restart with the new session")
        let url = try XCTUnwrap(recorder.lastArchiveURL)
        let payload = try jsonSidecar(for: url)
        let stored = try XCTUnwrap(payload["metadata"] as? [String: Any])
        XCTAssertEqual(stored["exercise"] as? String, "deadlift")
        XCTAssertEqual(stored["loadKg"] as? Double, 60)
    }

    func testResetCarriesAthleteAndExerciseButClearsPerSetFields() {
        let metadata = MFXSessionMetadata(
            athlete: "A-01",
            exercise: "back-squat",
            loadKg: 100,
            setIndex: 2,
            repsTarget: 5,
            notes: "belt"
        )
        recorder.setMetadata(metadata)
        recorder.reset()

        XCTAssertEqual(recorder.metadata.athlete, "A-01")
        XCTAssertEqual(recorder.metadata.exercise, "back-squat")
        XCTAssertEqual(recorder.metadata.repsTarget, 5)
        XCTAssertNil(recorder.metadata.loadKg)
        XCTAssertNil(recorder.metadata.setIndex)
        XCTAssertNil(recorder.metadata.notes)
    }

    func testTravelCalibrationRescalesMPVAndKeepsPropulsiveMetadata() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        let before = try XCTUnwrap(recorder.reps.first)
        let oldScale = recorder.engine.scale
        let measured = try XCTUnwrap(recorder.medianDistance)
        let calibration = try XCTUnwrap(
            recorder.calibrate(trueDistance: measured * 2.0)
        )
        let correction = calibration.scale / oldScale
        let after = try XCTUnwrap(recorder.reps.first)

        XCTAssertEqual(after.meanVelocity, before.meanVelocity * correction, accuracy: 0.000001)
        XCTAssertEqual(
            after.meanPropulsiveVelocity,
            before.meanPropulsiveVelocity * correction,
            accuracy: 0.000001
        )
        XCTAssertEqual(after.distance, before.distance * correction, accuracy: 0.000001)
        XCTAssertEqual(after.peakVelocity, before.peakVelocity * correction, accuracy: 0.000001)
        XCTAssertEqual(after.propulsiveTime, before.propulsiveTime)
        XCTAssertEqual(after.concentricFirst, before.concentricFirst)

        // Provenance is rewritten with the new scale.
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)
        let payload = try jsonSidecar(for: csvURL)
        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        XCTAssertEqual(prov["travelScale"] as? Double, recorder.engine.scale)
        XCTAssertEqual(recorder.engine.scale, calibration.scale)

        // Reset calibration scales MPV back by the same rule.
        let mid = try XCTUnwrap(recorder.reps.first)
        let scaleBeforeReset = recorder.engine.scale
        recorder.resetCalibration()
        let restored = try XCTUnwrap(recorder.reps.first)
        let factor = 1.0 / scaleBeforeReset
        XCTAssertEqual(restored.meanPropulsiveVelocity,
                       mid.meanPropulsiveVelocity * factor, accuracy: 0.000001)
        XCTAssertEqual(restored.meanVelocity, mid.meanVelocity * factor, accuracy: 0.000001)
        XCTAssertEqual(restored.propulsiveTime, mid.propulsiveTime)
        XCTAssertEqual(restored.concentricFirst, mid.concentricFirst)
    }

    // MARK: - 1A: effective measurement configuration in provenance

    private func measurementConfig(
        inProvenanceOf payload: [String: Any]
    ) throws -> MFXMeasurementConfiguration {
        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        let object = try XCTUnwrap(prov["measurementConfig"] as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(MFXMeasurementConfiguration.self, from: data)
    }

    func testSessionProvenanceRecordsEffectiveGainsAndRolloverConfig() throws {
        recorder.engine.accelerometerAxisGains = [1.1143, 1, 1]
        recorder.engine.rolloverMinimumDistance = 0.30
        recorder.engine.rolloverQuietTopTime = 0.20
        recorder.engine.rolloverQuietTopVelocityFraction = 0.70
        recorder.engine.continuousRepsEnabled = true
        recorder.engine.concentricFirstAllowed = true

        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(
            recorder.reps.count, 1,
            "demo should still produce a rep: \(recorder.lastDiscardMessage ?? "none")"
        )
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)
        let payload = try jsonSidecar(for: csvURL)
        let config = try measurementConfig(inProvenanceOf: payload)

        XCTAssertEqual(config.accelerometerAxisGains, [1.1143, 1, 1])
        XCTAssertEqual(config.rolloverMinimumDistance, 0.30)
        XCTAssertEqual(config.rolloverQuietTopTime, 0.20)
        XCTAssertEqual(config.rolloverQuietTopVelocityFraction, 0.70)
        XCTAssertTrue(config.continuousRepsEnabled)
        XCTAssertTrue(config.concentricFirstAllowed)
        XCTAssertEqual(config.measurementProfileID, "mfx.motion-engine.v1.vertical")
        XCTAssertTrue(config.isConfigIDConsistent)
        XCTAssertEqual(config.configID.count, 64)

        // The snapshot sits beside the legacy flat fields (kept for old
        // readers); its ID is stored inside the snapshot.
        let prov = try XCTUnwrap(payload["provenance"] as? [String: Any])
        let stored = try XCTUnwrap(prov["measurementConfig"] as? [String: Any])
        XCTAssertEqual(stored["configID"] as? String, config.configID)
        XCTAssertEqual(stored["measurementProfileID"] as? String, config.measurementProfileID)
    }

    func testCaptureOnlyProvenanceCarriesMeasurementConfig() throws {
        recorder.engine.accelerometerAxisGains = [1.1143, 1, 1]
        recorder.engine.rolloverMinimumDistance = 0.31
        recorder.engine.rolloverQuietTopTime = 0.21
        recorder.engine.rolloverQuietTopVelocityFraction = 0.68

        feedQuiet(packets: 60)
        recorder.setMetadata(MFXSessionMetadata(notes: "capture config check"))
        let url = try XCTUnwrap(recorder.lastArchiveURL)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_capture.json"))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        let config = try measurementConfig(inProvenanceOf: payload)
        XCTAssertEqual(config.accelerometerAxisGains, [1.1143, 1, 1])
        XCTAssertEqual(config.rolloverMinimumDistance, 0.31)
        XCTAssertEqual(config.rolloverQuietTopTime, 0.21)
        XCTAssertEqual(config.rolloverQuietTopVelocityFraction, 0.68)
        XCTAssertTrue(config.isConfigIDConsistent)
    }

    // MARK: - 1B: VL evaluator, quality gate, set lifecycle

    func testVLUsesPreviousBestValidMCVAndEachThresholdCueFiresOnce() {
        let tracker = MFXTrainingWorkoutTracker()
        let config = validTrainingConfiguration()
        XCTAssertEqual(MFXVLPolicy().thresholdPercent, 20.0)
        XCTAssertEqual(MFXVoiceCueKind.nearThreshold.spokenText, "接近阈值")
        XCTAssertEqual(MFXVoiceCueKind.suggestEndSet.spokenText, "建议结束本组")
        XCTAssertEqual(
            MFXVoiceCue(
                kind: .setSummary,
                setID: UUID(),
                setIndex: 2,
                repCount: 7
            ).spokenText,
            "第2组，已记录7次"
        )
        XCTAssertFalse(MFXVoiceCueKind.setSummary.isVLAdvice)
        XCTAssertTrue(MFXVoiceCueKind.nearThreshold.isVLAdvice)
        XCTAssertTrue(MFXVoiceCueKind.suggestEndSet.isVLAdvice)
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_000),
            exercise: "squat",
            targetReps: 5,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20)
        ))
        // A second start while active is refused; it does not implicitly end
        // the first set.
        XCTAssertFalse(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_001),
            exercise: "squat",
            targetReps: 5,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0
        ))
        XCTAssertEqual(tracker.workout?.sets.count, 1)

        var cues = tracker.recordRep(trainingReading(index: 1, mcv: 1.0, configuration: config))
        XCTAssertTrue(cues.isEmpty, "group-internal training must be silent")
        XCTAssertNil(tracker.activeSet?.reps.last?.velocityLossPercent)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
        XCTAssertEqual(tracker.activeSet?.bestValidRepIndex, 1)

        cues = tracker.recordRep(trainingReading(index: 2, mcv: 0.84, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.nearThreshold])
        XCTAssertEqual(
            tracker.activeSet?.reps.last?.velocityLossPercent ?? 0,
            16.0,
            accuracy: 1e-9
        )
        XCTAssertTrue(tracker.activeSet?.nearThresholdAnnounced == true)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)

        cues = tracker.recordRep(trainingReading(index: 3, mcv: 0.84, configuration: config))
        XCTAssertTrue(cues.isEmpty)
        XCTAssertFalse(tracker.activeSet?.endSetSuggested == true)

        cues = tracker.recordRep(trainingReading(index: 4, mcv: 0.79, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.suggestEndSet])
        XCTAssertEqual(
            tracker.activeSet?.reps.last?.velocityLossPercent ?? 0,
            21.0,
            accuracy: 1e-9
        )
        XCTAssertTrue(tracker.activeSet?.endSetSuggested == true)

        cues = tracker.recordRep(trainingReading(index: 5, mcv: 0.79, configuration: config))
        XCTAssertTrue(cues.isEmpty)
        XCTAssertTrue(tracker.activeSet?.targetReached == true)
        XCTAssertNotNil(tracker.activeSet, "target reached must not auto-end the set")
        XCTAssertEqual(tracker.workout?.sets.count, 1)

        let endCues = tracker.endSet(at: Date(timeIntervalSince1970: 1_800_000_200))
        XCTAssertEqual(endCues.map(\.kind), [.setSummary])
        XCTAssertEqual(endCues.first?.setIndex, 1)
        XCTAssertEqual(endCues.first?.repCount, 5)
        XCTAssertEqual(endCues.first?.spokenText, "第1组，已记录5次")
        XCTAssertNil(tracker.activeSet)
        XCTAssertNotNil(tracker.workout?.lastEndedSet?.endedAtDate)
        XCTAssertNil(tracker.workout?.endedAt, "ending a set must not end the workout")
        XCTAssertTrue(tracker.endSet().isEmpty)
        XCTAssertEqual(tracker.workout?.sets.first?.bestValidMCV, 1.0)

        // A new set resets baseline and both "announce once" latches, while
        // remaining in the same workout with an incremented set index.
        let firstWorkoutID = tracker.workout?.id
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_300),
            exercise: "squat",
            targetReps: 2,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0
        ))
        XCTAssertEqual(tracker.workout?.sets.count, 2)
        XCTAssertEqual(tracker.workout?.sets.last?.setIndex, 2)
        XCTAssertEqual(tracker.workout?.id, firstWorkoutID)
        XCTAssertEqual(tracker.activeSet?.gateReasons, [])
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, nil)

        cues = tracker.recordRep(trainingReading(index: 6, mcv: 0.85, configuration: config))
        XCTAssertTrue(cues.isEmpty)
        XCTAssertTrue(tracker.activeSet?.reps.last?.voiceEligible == true)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 0.85)
    }

    func testVLPromptIsFrozenAfterGateFailureAndReasonsArePerRep() {
        let tracker = MFXTrainingWorkoutTracker()
        let config = validTrainingConfiguration()
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_000),
            exercise: "squat",
            targetReps: 2,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20)
        ))
        _ = tracker.recordRep(trainingReading(index: 1, mcv: 1.0, configuration: config))

        let radians = 11.0 * Double.pi / 180
        let tilted = [sin(radians), 0, cos(radians)]
        let badCues = tracker.recordRep(trainingReading(
            index: 2,
            mcv: 0.70,
            configuration: config,
            attitude: tilted
        ))
        XCTAssertTrue(badCues.isEmpty)
        let failed = tracker.activeSet?.reps.last
        XCTAssertEqual(failed?.qualityReasons, [.attitudeExceeded])
        XCTAssertEqual(failed?.voiceEligible, false)
        XCTAssertEqual(failed?.attitudeChangeDegrees ?? 0, 11.0, accuracy: 0.001)
        XCTAssertEqual(failed?.velocityLossPercent ?? 0, 30.0, accuracy: 1e-9)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
        XCTAssertEqual(tracker.activeSet?.gateReasons, [.attitudeExceeded])
        XCTAssertFalse(tracker.activeSet?.endSetSuggested == true)

        // The next rep is technically clean, but this set's VL advice stays
        // suspended and the baseline never moves. The rep records why.
        let cleanCues = tracker.recordRep(trainingReading(index: 3, mcv: 0.80, configuration: config))
        XCTAssertTrue(cleanCues.isEmpty)
        let clean = tracker.activeSet?.reps.last
        XCTAssertEqual(clean?.qualityReasons, [.setAdviceSuspended])
        XCTAssertEqual(clean?.voiceEligible, false)
        XCTAssertEqual(clean?.velocityLossPercent ?? 0, 20.0, accuracy: 1e-9)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
        XCTAssertEqual(tracker.activeSet?.bestValidRepIndex, 1)
        XCTAssertTrue(tracker.activeSet?.targetReached == true)
        XCTAssertNotNil(tracker.activeSet, "target reached is not an auto-stop")

        // A fresh set starts clean: gates and baseline reset only by a new
        // explicit set boundary.
        _ = tracker.endSet()
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_600),
            exercise: "squat",
            targetReps: 2,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0
        ))
        XCTAssertEqual(tracker.activeSet?.gateReasons, [])
        _ = tracker.recordRep(trainingReading(index: 4, mcv: 0.80, configuration: config))
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 0.80)
        XCTAssertEqual(tracker.activeSet?.reps.last?.qualityReasons, [])
    }

    func testVLGateRecordsConfigurationGapAndScopeFailures() {
        let config = validTrainingConfiguration()

        func reasons(
            exercise: String? = "squat",
            configuration: MFXMeasurementConfiguration?,
            attitude: [Double]? = [0, 0, 1]
        ) -> [MFXVLQualityFailure] {
            let tracker = MFXTrainingWorkoutTracker()
            XCTAssertTrue(tracker.beginSet(
                at: Date(timeIntervalSince1970: 1_800_000_000),
                exercise: exercise,
                targetReps: 5,
                configuration: configuration,
                attitudeBaseline: attitude,
                streamGapCount: 0
            ))
            return tracker.activeSet?.gateReasons ?? []
        }

        XCTAssertEqual(reasons(configuration: config), [])
        XCTAssertTrue(reasons(exercise: "deadlift", configuration: config)
            .contains(.unsupportedExercise))
        XCTAssertTrue(reasons(configuration: config, attitude: nil)
            .contains(.attitudeReferenceUnavailable))
        XCTAssertTrue(reasons(
            configuration: MFXMeasurementConfiguration(engine: MFXMotionEngine()),
            attitude: nil
        ).contains(.missingCalibration))
        XCTAssertTrue(reasons(configuration: nil).contains(.unknownConfiguration))

        let horizontal = MFXMotionEngine()
        horizontal.motionMode = .horizontal
        horizontal.gyroscopeEnabled = true
        horizontal.gyroscopeScale = config.gyroscopeScale
        horizontal.accelerometerAxisGains = [1, 1, 1]
        let horizontalConfig = MFXMeasurementConfiguration(
            engine: horizontal,
            calibration: validGyroCalibration()
        )
        XCTAssertTrue(reasons(configuration: horizontalConfig).contains(.unsupportedMode))

        let continuous = MFXMotionEngine()
        continuous.gyroscopeEnabled = true
        continuous.gyroscopeScale = config.gyroscopeScale
        continuous.accelerometerAxisGains = [1, 1, 1]
        continuous.continuousRepsEnabled = true
        let continuousConfig = MFXMeasurementConfiguration(
            engine: continuous,
            calibration: validGyroCalibration()
        )
        XCTAssertTrue(reasons(configuration: continuousConfig)
            .contains(.unsupportedConfiguration))
    }

    func testVLGateFailsOnStreamGapAndMidSetConfigChange() {
        let tracker = MFXTrainingWorkoutTracker()
        let config = validTrainingConfiguration()
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_000),
            exercise: "squat",
            targetReps: 5,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20)
        ))
        _ = tracker.recordRep(trainingReading(index: 1, mcv: 1.0, configuration: config))

        let changedEngine = MFXMotionEngine()
        changedEngine.gyroscopeEnabled = true
        changedEngine.gyroscopeScale = config.gyroscopeScale
        changedEngine.gyroscopeAxisSigns = [1, 1, 1]
        changedEngine.accelerometerAxisGains = [1.1143, 1, 1]
        let changedConfig = MFXMeasurementConfiguration(
            engine: changedEngine,
            calibration: validGyroCalibration()
        )
        XCTAssertNotEqual(config.configID, changedConfig.configID)

        let cues = tracker.recordRep(trainingReading(
            index: 2,
            mcv: 0.70,
            configuration: changedConfig,
            streamGapCount: 1
        ))
        XCTAssertTrue(cues.isEmpty)
        let rep = tracker.activeSet?.reps.last
        XCTAssertEqual(Set(rep?.qualityReasons ?? []),
                       Set([.streamGap, .configurationChanged]))
        XCTAssertEqual(rep?.voiceEligible, false)
        XCTAssertEqual(rep?.qualityReasons.contains(.setAdviceSuspended), false)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
        XCTAssertTrue(tracker.activeSet?.gateReasons.contains(.streamGap) == true)
        XCTAssertTrue(tracker.activeSet?.gateReasons.contains(.configurationChanged) == true)
        XCTAssertFalse(tracker.activeSet?.endSetSuggested == true)

        // Later clean readings still cannot recover this set.
        let later = tracker.recordRep(trainingReading(index: 3, mcv: 0.60, configuration: config))
        XCTAssertTrue(later.isEmpty)
        XCTAssertEqual(tracker.activeSet?.reps.last?.qualityReasons, [.setAdviceSuspended])
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
    }

    func testRecorderPublishesCuesAndArchivesTheTrainingWorkout() throws {
        let suiteName = "mfx-1b-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        MFXGyroCalibrationStore.save(
            validGyroCalibration(),
            device: nil,
            defaults: defaults
        )

        let client = MFXBLEClient()
        let local = MFXSessionRecorder(
            bleClient: client,
            calibrationDefaults: defaults
        )
        local.clock = { [weak self] in self?.fakeTime ?? 0 }
        local.archiveBaseDirectory = archiveBase
        local.setManualSetBoundariesEnabled(true)
        self.bleClient = client
        self.recorder = local
        fakeTime = 0
        local.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 2))

        feedQuiet(packets: 60)
        XCTAssertTrue(local.isCalibrated)
        XCTAssertNotNil(local.gyroCalibration)
        XCTAssertTrue(local.beginTrainingSet(vlThresholdPercent: 20))
        let firstSetID = try XCTUnwrap(local.activeTrainingSet?.id)
        let firstSetConfigID = try XCTUnwrap(local.activeTrainingSet?.measurementConfigID)

        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertEqual(
            local.reps.count, 1,
            "demo should produce a rep: \(local.lastDiscardMessage ?? "none")"
        )
        XCTAssertEqual(local.trainingWorkout?.sets.count, 1)
        XCTAssertEqual(local.activeTrainingSet?.id, firstSetID)
        XCTAssertEqual(local.activeTrainingSet?.reps.count, 1)
        XCTAssertEqual(local.activeTrainingSet?.reps.first?.repIndex, 1)
        XCTAssertEqual(local.activeTrainingSet?.reps.first?.qualityReasons, [])
        XCTAssertEqual(local.activeTrainingSet?.reps.first?.voiceEligible, true)
        XCTAssertEqual(local.activeTrainingSet?.measurementConfigID, firstSetConfigID)
        XCTAssertNil(local.voiceCueBatch, "no per-rep voice cue")
        XCTAssertTrue(local.endTrainingSet())
        XCTAssertNil(local.activeTrainingSet)
        XCTAssertEqual(local.lastEndedTrainingSet?.id, firstSetID)
        XCTAssertEqual(local.voiceCueBatch?.cues.map(\.kind), [.setSummary])
        XCTAssertEqual(local.voiceCueBatch?.cues.first?.spokenText, "第1组，已记录1次")
        XCTAssertEqual(local.voiceCueBatch?.sequence, 1)

        let csvURL = try XCTUnwrap(local.lastArchiveURL)
        let jsonURL = csvURL
            .deletingPathExtension()
            .appendingPathExtension("json")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let training = try XCTUnwrap(payload["training"] as? [String: Any])
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        XCTAssertEqual(sets.count, 1)
        XCTAssertEqual(sets[0]["setIndex"] as? Int, 1)
        XCTAssertNotNil(sets[0]["endedAt"] as? String)
        let storedReps = try XCTUnwrap(sets[0]["reps"] as? [[String: Any]])
        XCTAssertEqual(storedReps.count, 1)
        XCTAssertEqual(storedReps[0]["repIndex"] as? Int, 1)
        XCTAssertEqual(storedReps[0]["voiceEligible"] as? Bool, true)
        XCTAssertEqual(storedReps[0]["qualityReasons"] as? [String], [])

        // The same archive still has the legacy flat rep list and the complete
        // 1A measurement config alongside the workout/set/rep tree.
        XCTAssertEqual((payload["reps"] as? [[String: Any]])?.count, 1)
        XCTAssertNotNil(
            (payload["provenance"] as? [String: Any])?["measurementConfig"]
                as? [String: Any]
        )
    }

    func testWholeWorkoutResetFinalizesOpenSetInArchiveWithoutVoice() throws {
        recorder.setManualSetBoundariesEnabled(true)
        XCTAssertTrue(recorder.beginTrainingSet())
        feedDemo(seconds: MFXDemoPlayback.cycle + 2.0)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertNotNil(recorder.activeTrainingSet)
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)
        let jsonURL = csvURL
            .deletingPathExtension()
            .appendingPathExtension("json")

        recorder.reset()
        XCTAssertNil(recorder.trainingWorkout)
        XCTAssertNil(recorder.activeTrainingSet)
        XCTAssertNil(recorder.voiceCueBatch)
        XCTAssertEqual(recorder.streamGapCount, 0)

        // Reset is an explicit whole-workout boundary (no spoken set-end cue):
        // the old archive is finalized with both set and workout endedAt set.
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let training = try XCTUnwrap(payload["training"] as? [String: Any])
        XCTAssertNotNil(training["endedAt"] as? String)
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        XCTAssertEqual(sets.count, 1)
        XCTAssertNotNil(sets[0]["endedAt"] as? String)
        XCTAssertEqual(recorder.voiceCueBatch, nil)
    }

    // MARK: - Automatic workout / set lifecycle

    func testAutomaticRepOpensWorkoutAndInactivityClosesSetWithSavedSummary() throws {
        recorder.autoSetGapSeconds = 1.0
        recorder.autoWorkoutEndGapSeconds = 100.0
        recorder.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 3))
        XCTAssertTrue(recorder.engine.continuousRepsEnabled,
                      "standard squat auto recording uses the existing continuous configuration")
        XCTAssertNil(recorder.trainingWorkout)

        feedQuiet(packets: 60)
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertEqual(
            recorder.reps.count, 1,
            "demo should produce a rep: \(recorder.lastDiscardMessage ?? "none")"
        )
        var workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.boundaryMode, .automatic)
        XCTAssertEqual(workout.sets.count, 1)
        XCTAssertEqual(workout.sets[0].boundarySource, .automatic)
        XCTAssertEqual(workout.sets[0].setIndex, 1)
        XCTAssertEqual(workout.sets[0].completedReps, 1)
        XCTAssertEqual(workout.sets[0].reps.first?.repIndex, 1)
        XCTAssertNil(recorder.voiceCueBatch, "there is no per-rep voice")

        // No packets for > set gap: auto-close and announce only after save.
        feedQuiet(packets: 30)
        recorder.evaluateAutoBoundaries()
        XCTAssertNil(recorder.activeTrainingSet)
        workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.count, 1)
        XCTAssertEqual(workout.sets[0].closeReason, .inactivity)
        XCTAssertNotNil(workout.sets[0].endedAt)
        XCTAssertNotNil(workout.sets[0].closedAt)
        XCTAssertEqual(recorder.voiceCueBatch?.cues.map(\.kind), [.setSummary])
        XCTAssertEqual(recorder.voiceCueBatch?.cues.first?.setIndex, 1)
        XCTAssertEqual(recorder.voiceCueBatch?.cues.first?.repCount, 1)
        XCTAssertEqual(recorder.voiceCueBatch?.cues.first?.spokenText, "第1组，已记录1次")

        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)
        let payload = try jsonSidecar(for: csvURL)
        let sets = try XCTUnwrap((payload["training"] as? [String: Any])?["sets"]
            as? [[String: Any]])
        XCTAssertEqual(sets.count, 1)
        XCTAssertEqual(sets[0]["closeReason"] as? String, "inactivity")
        XCTAssertNotNil(sets[0]["closedAt"] as? String)

        // The next rep, without any button, opens set 2 in the same workout.
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertEqual(recorder.reps.count, 2)
        workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.count, 2)
        XCTAssertEqual(recorder.activeTrainingSet?.setIndex, 2)
        XCTAssertEqual(recorder.activeTrainingSet?.boundarySource, .automatic)
        XCTAssertEqual(recorder.activeTrainingSet?.completedReps, 1)
    }

    func testLongInactivityFinalizesWorkoutAndNextRepStartsNewWorkout() throws {
        recorder.autoSetGapSeconds = 0.5
        recorder.autoWorkoutEndGapSeconds = 10.0
        recorder.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 3))

        feedQuiet(packets: 60)
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        let oldWorkoutID = try XCTUnwrap(recorder.trainingWorkout?.id)

        feedQuiet(packets: 30)
        recorder.evaluateAutoBoundaries()
        XCTAssertNil(recorder.activeTrainingSet)
        XCTAssertNotNil(recorder.trainingWorkout)
        let oldCSV = try XCTUnwrap(recorder.lastArchiveURL)

        // Constant packet flow keeps the stream alive while real idle time
        // passes the 10-second workout timeout.
        feedQuiet(packets: 260)
        recorder.evaluateAutoBoundaries()
        XCTAssertNil(recorder.trainingWorkout)
        XCTAssertTrue(recorder.reps.isEmpty)
        XCTAssertNil(recorder.lastArchiveURL)

        let oldJSON = oldCSV.deletingPathExtension().appendingPathExtension("json")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: oldJSON)) as? [String: Any]
        )
        let storedTraining = try XCTUnwrap(payload["training"] as? [String: Any])
        XCTAssertNotNil(storedTraining["endedAt"] as? String)
        let storedSets = try XCTUnwrap(storedTraining["sets"] as? [[String: Any]])
        XCTAssertNotNil(storedSets[0]["endedAt"] as? String)

        // The next action has no old open workout, so it opens a fresh one.
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        let newWorkout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertNotEqual(newWorkout.id, oldWorkoutID)
        XCTAssertEqual(newWorkout.boundaryMode, .automatic)
        XCTAssertEqual(newWorkout.sets.count, 1)
        XCTAssertEqual(recorder.activeTrainingSet?.setIndex, 1)
    }

    func testConnectionLossFinalizesWorkoutInArchive() throws {
        recorder.autoSetGapSeconds = 100.0
        recorder.autoWorkoutEndGapSeconds = 1000.0
        recorder.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 3))

        feedQuiet(packets: 60)
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertNotNil(recorder.activeTrainingSet)
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)

        recorder.finishWorkoutForConnectionEnd()
        XCTAssertNil(recorder.trainingWorkout)
        XCTAssertTrue(recorder.reps.isEmpty)
        XCTAssertNil(recorder.lastArchiveURL)

        let jsonURL = csvURL.deletingPathExtension().appendingPathExtension("json")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let training = try XCTUnwrap(payload["training"] as? [String: Any])
        XCTAssertNotNil(training["endedAt"] as? String)
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        XCTAssertNotNil(sets[0]["endedAt"] as? String)
    }

    func testAppBackgroundFinalizesWorkoutInArchive() throws {
        recorder.autoSetGapSeconds = 100.0
        recorder.autoWorkoutEndGapSeconds = 1000.0
        recorder.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 3))

        feedQuiet(packets: 60)
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertNotNil(recorder.activeTrainingSet)
        let csvURL = try XCTUnwrap(recorder.lastArchiveURL)

        recorder.finishWorkoutForAppLifecycle()
        XCTAssertNil(recorder.trainingWorkout)
        XCTAssertTrue(recorder.reps.isEmpty)

        let jsonURL = csvURL.deletingPathExtension().appendingPathExtension("json")
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        XCTAssertNotNil((payload["training"] as? [String: Any])?["endedAt"] as? String)
    }

    func testManualBoundaryModeDisablesAutoOpenAndAutoContinuousForSquat() {
        recorder.setManualSetBoundariesEnabled(true)
        recorder.setMetadata(MFXSessionMetadata(exercise: "squat", repsTarget: 3))
        XCTAssertFalse(recorder.engine.continuousRepsEnabled)
        XCTAssertEqual(recorder.boundaryModeForCurrentWorkout, .manual)

        feedQuiet(packets: 60)
        feedDemoStartingNow(seconds: MFXDemoPlayback.cycle + 1.9)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertNil(recorder.trainingWorkout)
    }

    // MARK: - Boundary corrections and audit

    func testAutomaticWorkoutCorrectionsMergeSplitExcludeAndKeepAudit() throws {
        let tracker = MFXTrainingWorkoutTracker()
        let config = validTrainingConfiguration()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(tracker.beginSet(
            at: base,
            exercise: "squat",
            targetReps: 3,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20),
            boundaryMode: .automatic,
            autoSetGapSeconds: 20
        ))
        _ = tracker.recordRep(trainingReading(index: 1, mcv: 1.0, configuration: config))
        _ = tracker.recordRep(trainingReading(index: 2, mcv: 0.9, configuration: config))
        _ = tracker.endSet(at: base.addingTimeInterval(10), reason: .inactivity)
        XCTAssertTrue(tracker.beginSet(
            at: base.addingTimeInterval(40),
            exercise: "squat",
            targetReps: 3,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(thresholdPercent: 20),
            boundaryMode: .automatic,
            autoSetGapSeconds: 20
        ))
        _ = tracker.recordRep(trainingReading(index: 3, mcv: 0.8, configuration: config))
        _ = tracker.recordRep(trainingReading(index: 4, mcv: 0.78, configuration: config))
        _ = tracker.recordRep(trainingReading(index: 5, mcv: 0.77, configuration: config))
        _ = tracker.endSet(at: base.addingTimeInterval(50), reason: .inactivity)
        var workout = try XCTUnwrap(tracker.workout)
        let first = workout.sets[0]
        let second = workout.sets[1]
        XCTAssertEqual(workout.boundaryMode, .automatic)
        XCTAssertEqual(workout.sets.map(\.completedReps), [2, 3])

        try workout.mergeSet(second.id, into: first.id, at: base.addingTimeInterval(60))
        XCTAssertEqual(workout.sets.count, 1)
        XCTAssertEqual(workout.sets[0].setIndex, 1)
        XCTAssertEqual(workout.sets[0].reps.map(\.repIndex), [1, 2, 3, 4, 5])
        XCTAssertEqual(workout.sets[0].boundarySource, .corrected)
        XCTAssertEqual(workout.boundaryRevisions?.last?.kind, .merge)
        XCTAssertEqual(workout.boundaryRevisions?.last?.beforeSets.count, 2)

        try workout.splitSet(
            workout.sets[0].id,
            afterRepPosition: 2,
            at: base.addingTimeInterval(61)
        )
        XCTAssertEqual(workout.sets.map(\.completedReps), [2, 3])
        XCTAssertEqual(workout.sets.map(\.setIndex), [1, 2])
        XCTAssertEqual(workout.sets.flatMap { $0.reps.map(\.repIndex) }, [1, 2, 3, 4, 5])
        XCTAssertEqual(workout.boundaryRevisions?.last?.kind, .split)

        try workout.excludeRep(
            repIndex: 1,
            inSetID: workout.sets[0].id,
            at: base.addingTimeInterval(62)
        )
        XCTAssertEqual(workout.sets[0].reps.map(\.repIndex), [2])
        XCTAssertEqual(workout.boundaryRevisions?.last?.kind, .excludeRep)

        try workout.excludeSet(
            workout.sets[1].id,
            at: base.addingTimeInterval(63)
        )
        XCTAssertEqual(workout.sets.count, 1)
        XCTAssertEqual(workout.boundaryRevisions?.last?.kind, .excludeSet)
        XCTAssertEqual(workout.boundaryRevisions?.count, 4)

        XCTAssertThrowsError(try workout.excludeSet(
            workout.sets[0].id,
            at: base.addingTimeInterval(64)
        )) { error in
            XCTAssertEqual(error as? MFXTrainingCorrectionError, .wouldRemoveAllTraining)
        }
        XCTAssertThrowsError(try workout.excludeRep(
            repIndex: 2,
            inSetID: workout.sets[0].id,
            at: base.addingTimeInterval(65)
        )) { error in
            XCTAssertEqual(error as? MFXTrainingCorrectionError, .lastRepOfSet)
        }

        let data = try JSONEncoder().encode(workout)
        let decoded = try JSONDecoder().decode(MFXTrainingWorkout.self, from: data)
        XCTAssertEqual(decoded.boundaryRevisions?.count, 4)
        XCTAssertEqual(decoded.boundaryRevisions?.first?.beforeSets.count, 2)
        XCTAssertEqual(decoded.boundaryRevisions?.first?.beforeSets[0].reps.count, 2)
    }

    func testManualWorkoutCannotUseAutomaticBoundaryCorrections() {
        let tracker = MFXTrainingWorkoutTracker()
        let config = validTrainingConfiguration()
        XCTAssertTrue(tracker.beginSet(
            at: Date(timeIntervalSince1970: 1_800_000_000),
            exercise: "squat",
            targetReps: 3,
            configuration: config,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            policy: MFXVLPolicy(),
            boundaryMode: .manual
        ))
        _ = tracker.recordRep(trainingReading(index: 1, mcv: 1.0, configuration: config))
        var workout = tracker.workout!
        XCTAssertThrowsError(try workout.excludeRep(
            repIndex: 1,
            inSetID: workout.sets[0].id
        )) { error in
            XCTAssertEqual(error as? MFXTrainingCorrectionError, .notAutomaticWorkout)
        }
    }
}


// MARK: - Automatic exercise recognition tests (kept in this Xcode target file)

final class MFXExerciseRecognitionTests: XCTestCase {
    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!
    private var fakeTime: TimeInterval = 0
    private var packetCounter: UInt16 = 0
    private var archiveBase: URL!

    override func setUp() {
        super.setUp()
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
        fakeTime = 0
        recorder.clock = { [weak self] in self?.fakeTime ?? 0 }
        recorder.autoSetGapSeconds = 0.5
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        archiveBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-recognition-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: archiveBase, withIntermediateDirectories: true)
        recorder.archiveBaseDirectory = archiveBase
    }

    override func tearDown() {
        recorder.stopSimulation()
        if let archiveBase { try? FileManager.default.removeItem(at: archiveBase) }
        recorder = nil
        bleClient = nil
        archiveBase = nil
        super.tearDown()
    }

    // MARK: - Feed helpers

    private func feed(_ x: Double, _ y: Double, _ z: Double, at time: TimeInterval) {
        fakeTime = time
        packetCounter &+= 1
        recorder.simulate(MFXProtocol.encodeAccelerometer(
            counter: packetCounter, x: x, y: y, z: z
        ))
    }

    /// Vertical squat demo stream starting at the current clock.
    private func feedSquat(seconds: Double) {
        let start = fakeTime
        var t = 0.0
        while t < seconds {
            let sample = MFXDemoPlayback.sample(at: t)
            feed(sample.x, sample.y, sample.z, at: start + t)
            t += 0.04
        }
        fakeTime = start + seconds
    }

    private static let gravity = MFXDemoPlayback.restingGravity

    private static var gravityUnit: [Double] {
        let length = (gravity[0] * gravity[0] + gravity[1] * gravity[1]
            + gravity[2] * gravity[2]).squareRoot()
        return gravity.map { $0 / length }
    }

    /// A horizontal unit vector orthogonal to gravity (gravity × +x).
    private static var horizontalUnit: [Double] {
        let cross = [
            gravity[1] * 0 - gravity[2] * 0,
            gravity[2] * 1 - gravity[0] * 0,
            gravity[0] * 0 - gravity[1] * 1
        ]
        let length = (cross[0] * cross[0] + cross[1] * cross[1]
            + cross[2] * cross[2]).squareRoot()
        return cross.map { $0 / length }
    }

    private func pulse(_ u: Double, start: Double, duration: Double, amplitude: Double) -> Double {
        guard u >= start, u < start + duration else { return 0 }
        return amplitude * sin((u - start) / duration * Double.pi)
    }

    /// Vertical ascent-first (deadlift-like) then lowering, with quiet lead.
    private func feedDeadlift() {
        let start = fakeTime
        let unit = Self.gravityUnit
        let lead = 2.2
        let total = lead + 2.4 + 1.8
        var t = 0.0
        while t < total {
            let u = t - lead
            var vertical = 30 * sin(t * 27)
            if u >= 0, u < 2.4 {
                vertical += pulse(u, start: 0.0, duration: 0.27, amplitude: 15000)
                    + pulse(u, start: 0.60, duration: 0.32, amplitude: -14000)
                    + pulse(u, start: 1.45, duration: 0.27, amplitude: -12000)
                    + pulse(u, start: 1.85, duration: 0.30, amplitude: 12000)
            }
            feed(
                Self.gravity[0] + vertical * unit[0],
                Self.gravity[1] + vertical * unit[1],
                Self.gravity[2] + vertical * unit[2],
                at: start + t
            )
            t += 0.04
        }
        fakeTime = start + total
    }

    /// Pure horizontal push with quiet lead (acceleration along a horizontal
    /// unit vector orthogonal to gravity).
    private func feedHorizontalPush() {
        let start = fakeTime
        let unit = Self.horizontalUnit
        let lead = 2.4
        let total = lead + 1.3 + 2.0
        var t = 0.0
        while t < total {
            let u = t - lead
            var horizontal = 0.0
            if u >= 0, u < 1.3 {
                horizontal += pulse(u, start: 0.0, duration: 0.30, amplitude: 12000)
                    + pulse(u, start: 0.72, duration: 0.34, amplitude: -12000)
            }
            feed(
                Self.gravity[0] + horizontal * unit[0],
                Self.gravity[1] + horizontal * unit[1],
                Self.gravity[2] + horizontal * unit[2],
                at: start + t
            )
            t += 0.04
        }
        fakeTime = start + total
    }

    private func feedQuiet(seconds: Double) {
        let start = fakeTime
        var t = 0.0
        while t < seconds {
            feed(Self.gravity[0], Self.gravity[1], Self.gravity[2], at: start + t)
            t += 0.04
        }
        fakeTime = start + seconds
    }

    private func closeActiveSet() {
        guard let workout = recorder.trainingWorkout,
              let last = workout.lastRepDate else {
            XCTFail("no active set to close")
            return
        }
        recorder.evaluateAutoBoundaries(at: last.addingTimeInterval(1.0))
    }

    // MARK: - Rule tests

    private func record(from velocities: [Double], concentricFirst: Bool) -> MFXRepRecord {
        let waveform = velocities.enumerated().map { index, velocity in
            MFXRepSample(
                id: index,
                timeOffset: Double(index) * 0.02,
                velocity: velocity,
                acceleration: 0
            )
        }
        return MFXRepRecord(
            index: 1,
            startTime: 0,
            endTime: waveform.last?.timeOffset ?? 0,
            meanVelocity: 0.6,
            distance: 0.5,
            peakVelocity: velocities.map(abs).max() ?? 0,
            sampleCount: velocities.count,
            waveform: waveform,
            concentricFirst: concentricFirst
        )
    }

    func testClassifierSquatFromDescentFirstWaveform() {
        let rep = record(
            from: Array(repeating: -0.3, count: 15) + Array(repeating: 0.5, count: 15),
            concentricFirst: false
        )
        let result = MFXExerciseRecognitionRule.classify(record: rep, motionMode: .vertical)
        XCTAssertEqual(result.exercise, "squat")
        XCTAssertEqual(result.initialDirection, "down")
        XCTAssertEqual(result.status, .pendingConfirmation)
        XCTAssertTrue(result.needsConfirmation)
        XCTAssertEqual(result.confidence, .medium)
    }

    func testClassifierDeadliftFromAscentFirstWaveform() {
        let rep = record(
            from: Array(repeating: 0.4, count: 15) + Array(repeating: -0.2, count: 15),
            concentricFirst: true
        )
        let result = MFXExerciseRecognitionRule.classify(record: rep, motionMode: .vertical)
        XCTAssertEqual(result.exercise, "deadlift")
        XCTAssertEqual(result.initialDirection, "up")
        XCTAssertEqual(result.confidence, .medium)
        XCTAssertTrue(result.needsConfirmation)
    }

    func testClassifierMarksWeakOrConflictingPatternLowConfidence() {
        let weak = record(from: [0.01, -0.01, 0.01], concentricFirst: true)
        let result = MFXExerciseRecognitionRule.classify(record: weak, motionMode: .vertical)
        XCTAssertEqual(result.confidence, .low)
        XCTAssertTrue(result.needsConfirmation)
    }

    func testClassifierHorizontalReturnsSledPushPending() {
        let rep = record(from: Array(repeating: 0.4, count: 20), concentricFirst: false)
        let result = MFXExerciseRecognitionRule.classify(
            record: rep,
            motionMode: .horizontal,
            horizontalDominance: 0.95
        )
        XCTAssertEqual(result.exercise, "sledPush")
        XCTAssertEqual(result.initialDirection, "horizontal")
        XCTAssertEqual(result.confidence, .medium)
        XCTAssertTrue(result.needsConfirmation)
    }

    func testProfileMappingAndConfigIDsDiffer() {
        XCTAssertEqual(MFXExerciseProfile.motionMode(for: "squat"), .vertical)
        XCTAssertEqual(MFXExerciseProfile.motionMode(for: "deadlift"), .vertical)
        XCTAssertEqual(MFXExerciseProfile.motionMode(for: "sledPush"), .horizontal)
        XCTAssertTrue(MFXExerciseProfile.continuousRepsEnabled(
            for: "bench", boundaryMode: .automatic
        ))
        XCTAssertTrue(MFXExerciseProfile.concentricFirstAllowed(for: "highClean"))
        XCTAssertFalse(MFXExerciseProfile.concentricFirstAllowed(for: "bench"))

        let a = MFXMotionEngine()
        a.continuousRepsEnabled = true
        a.concentricFirstAllowed = true
        let b = MFXMotionEngine()
        b.continuousRepsEnabled = true
        b.concentricFirstAllowed = false
        XCTAssertNotEqual(
            MFXMeasurementConfiguration(engine: a).configID,
            MFXMeasurementConfiguration(engine: b).configID
        )
    }

    // MARK: - Live recognition

    func testAutomaticSquatRecognitionRecordsPendingSetAndProvenance() throws {
        feedSquat(seconds: 6.4)
        XCTAssertEqual(recorder.reps.count, 1, "squat demo should produce one rep")
        XCTAssertEqual(recorder.exerciseRecognition?.exercise, "squat")
        XCTAssertEqual(recorder.exerciseRecognition?.confidence, .medium)
        XCTAssertEqual(recorder.exerciseRecognition?.needsConfirmation, true)
        XCTAssertNil(recorder.metadata.exercise, "live recognition is only a suggestion")
        XCTAssertEqual(recorder.metadata.exerciseRecognition?.exercise, "squat")
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        XCTAssertNil(set.exercise, "no final action label before post-hoc confirmation")
        XCTAssertFalse(set.isExerciseLabeled)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "squat")
        XCTAssertEqual(set.exerciseRecognition?.source, .automatic)
        XCTAssertEqual(set.exerciseRecognition?.needsConfirmation, true)
        XCTAssertEqual(set.measurementConfiguration?.motionMode, "vertical")
        XCTAssertEqual(set.measurementConfiguration?.concentricFirstAllowed, false)
        XCTAssertEqual(recorder.engine.continuousRepsEnabled, true)
        XCTAssertEqual(recorder.engine.concentricFirstAllowed, false)

        let jsonURL = try XCTUnwrap(archiveBase.map {
            MFXSessionArchive.directory(in: $0)
        }.flatMap { dir in
            try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil
            ).first { $0.pathExtension == "json" }
        })
        let root = try JSONSerialization.jsonObject(
            with: Data(contentsOf: jsonURL)
        ) as? [String: Any]
        let provenance = root?["provenance"] as? [String: Any]
        let recognition = provenance?["exerciseRecognition"] as? [String: Any]
        XCTAssertEqual(recognition?["exercise"] as? String, "squat")
        XCTAssertEqual(recognition?["needsConfirmation"] as? Bool, true)
        let metadata = root?["metadata"] as? [String: Any]
        XCTAssertNil(metadata?["exercise"])
        XCTAssertEqual((metadata?["exerciseRecognition"] as? [String: Any])?["exercise"] as? String, "squat")
        let training = root?["training"] as? [String: Any]
        let rawSets = training?["sets"] as? [[String: Any]]
        XCTAssertNil(rawSets?.first?["exercise"])
    }

    func testAutomaticDeadliftRecognition() throws {
        feedDeadlift()
        XCTAssertEqual(recorder.reps.count, 1, "deadlift stream should produce one rep")
        XCTAssertEqual(recorder.exerciseRecognition?.exercise, "deadlift")
        XCTAssertEqual(recorder.exerciseRecognition?.initialDirection, "up")
        XCTAssertEqual(recorder.exerciseRecognition?.needsConfirmation, true)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        XCTAssertNil(set.exercise)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "deadlift")
        XCTAssertFalse(set.isExerciseLabeled)
        XCTAssertEqual(set.exerciseRecognition?.source, .automatic)
        XCTAssertEqual(set.measurementConfiguration?.concentricFirstAllowed, true)
        XCTAssertEqual(recorder.engine.concentricFirstAllowed, true)
        XCTAssertEqual(recorder.engine.continuousRepsEnabled, true)
    }

    func testAutomaticHorizontalRecognitionViaShadowEngine() throws {
        feedHorizontalPush()
        XCTAssertEqual(recorder.reps.count, 0, "one isolated horizontal candidate must stay raw-only until confirmed")
        XCTAssertNil(recorder.activeTrainingSet)
        feedHorizontalPush()
        XCTAssertEqual(recorder.reps.count, 2, "two qualifying horizontal reps open a formal horizontal set")
        XCTAssertEqual(recorder.exerciseRecognition?.exercise, "sledPush")
        XCTAssertEqual(recorder.exerciseRecognition?.source, .automatic)
        XCTAssertEqual(recorder.exerciseRecognition?.needsConfirmation, true)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        XCTAssertNil(set.exercise)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "sledPush")
        XCTAssertEqual(set.reps.count, 2)
        XCTAssertEqual(set.measurementConfiguration?.motionMode, "horizontal")
        XCTAssertEqual(recorder.engine.motionMode, .horizontal)
        XCTAssertNil(recorder.metadata.exercise)
        let summary = try XCTUnwrap(recorder.reps.first)
        XCTAssertGreaterThan(summary.distance, 0.08)
        XCTAssertGreaterThan(summary.peakVelocity, 0.12)
    }

    func testShadowEngineDoesNotMislabelSquatAsHorizontal() {
        feedSquat(seconds: 12.6)
        XCTAssertEqual(recorder.reps.count, 2)
        XCTAssertEqual(recorder.exerciseRecognition?.exercise, "squat")
        XCTAssertEqual(recorder.engine.motionMode, .vertical)
        XCTAssertNil(recorder.activeTrainingSet?.exercise)
        XCTAssertEqual(recorder.activeTrainingSet?.exerciseRecognition?.exercise, "squat")
    }

    // MARK: - Re-identification between sets in one workout

    func testSameWorkoutReidentifiesBetweenSets() throws {
        feedSquat(seconds: 6.4)
        XCTAssertEqual(recorder.reps.count, 1)
        let workoutID = try XCTUnwrap(recorder.trainingWorkout?.id)
        closeActiveSet()
        XCTAssertNil(recorder.activeTrainingSet)
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)
        XCTAssertEqual(recorder.engine.concentricFirstAllowed, true, "back to dual-direction identification")

        feedDeadlift()
        XCTAssertEqual(recorder.reps.count, 2, "second set should be captured")
        XCTAssertEqual(recorder.trainingWorkout?.id, workoutID)
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 2)
        XCTAssertEqual(recorder.trainingWorkout?.sets[0].exerciseRecognition?.exercise, "squat")
        XCTAssertEqual(recorder.trainingWorkout?.sets[1].exerciseRecognition?.exercise, "deadlift")
        XCTAssertNil(recorder.trainingWorkout?.sets[0].exercise)
        XCTAssertNil(recorder.trainingWorkout?.sets[1].exercise)
        XCTAssertNil(recorder.activeTrainingSet?.exercise)
        XCTAssertEqual(recorder.activeTrainingSet?.exerciseRecognition?.exercise, "deadlift")
        XCTAssertEqual(recorder.exerciseRecognition?.exercise, "deadlift")
        XCTAssertEqual(recorder.trainingWorkout?.sets[1].exerciseRecognition?.source, .automatic)
        closeActiveSet()
        XCTAssertEqual(recorder.trainingWorkout?.sets[1].endedAt != nil, true)
        XCTAssertEqual(recorder.engine.motionMode, .vertical)
    }

    // MARK: - Manual override

    func testManualOverrideAppliesToNextSetWithoutResettingWorkout() throws {
        feedSquat(seconds: 6.4)
        let workoutID = try XCTUnwrap(recorder.trainingWorkout?.id)
        closeActiveSet()
        recorder.setManualExerciseOverride("press")
        XCTAssertNil(recorder.metadata.exercise, "manual prefill is still not a final label")
        XCTAssertEqual(recorder.metadata.exerciseRecognition?.source, .manualOverride)
        XCTAssertEqual(recorder.metadata.exerciseRecognition?.needsConfirmation, true)
        XCTAssertEqual(recorder.metadata.exerciseRecognition?.exercise, "press")
        XCTAssertEqual(recorder.engine.motionMode, .vertical)
        feedSquat(seconds: 6.4)
        XCTAssertEqual(recorder.reps.count, 2)
        XCTAssertEqual(recorder.trainingWorkout?.id, workoutID)
        XCTAssertNil(recorder.activeTrainingSet?.exercise)
        XCTAssertEqual(recorder.activeTrainingSet?.exerciseRecognition?.exercise, "press")
        XCTAssertEqual(recorder.activeTrainingSet?.exerciseRecognition?.source, .manualOverride)
        recorder.setManualExerciseOverride(nil)
        XCTAssertNil(recorder.manualExerciseOverride)
    }

    // MARK: - Post-hoc correction replays raw and keeps audit

    func testPostHocExerciseChangeReplaysRawKeepsRawAndAudit() throws {
        feedSquat(seconds: 6.4)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        let rawBefore = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])?["raw"]
                as? [[String: Any]]
        )
        XCTAssertNil(recorder.trainingWorkout?.sets.first?.exercise)
        XCTAssertEqual(
            recorder.trainingWorkout?.sets.first?.exerciseRecognition?.exercise,
            "squat"
        )
        _ = try MFXSessionArchive.reanalyzeSetExercise(
            in: jsonURL,
            setID: set.id,
            to: "deadlift"
        )
        let data = try Data(contentsOf: jsonURL)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let rawAfter = try XCTUnwrap(root["raw"] as? [[String: Any]])
        XCTAssertEqual(
            rawBefore.map { $0["hex"] as? String ?? "" },
            rawAfter.map { $0["hex"] as? String ?? "" },
            "raw packets must be byte-for-byte unchanged"
        )
        let training = try XCTUnwrap(root["training"] as? [String: Any])
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        XCTAssertEqual(sets.first?["exercise"] as? String, "deadlift")
        let recognition = sets.first?["exerciseRecognition"] as? [String: Any]
        XCTAssertEqual(recognition?["exercise"] as? String, "deadlift")
        XCTAssertEqual(recognition?["needsConfirmation"] as? Bool, false)
        XCTAssertEqual(recognition?["source"] as? String, "postHocCorrection")
        let revisions = try XCTUnwrap(training["boundaryRevisions"] as? [[String: Any]])
        let last = try XCTUnwrap(revisions.last)
        XCTAssertEqual(last["kind"] as? String, "exerciseChange")
        XCTAssertNil(last["previousExercise"] as? String)
        XCTAssertEqual(last["newExercise"] as? String, "deadlift")
        XCTAssertNil((last["beforeSets"] as? [[String: Any]])?.first?["exercise"] as? String)
        let metadata = try XCTUnwrap(root["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["exercise"] as? String, "deadlift")
        XCTAssertEqual(
            (metadata["exerciseRecognition"] as? [String: Any])?["exercise"] as? String,
            "deadlift"
        )
        let provenance = try XCTUnwrap(root["provenance"] as? [String: Any])
        XCTAssertEqual(
            (provenance["exerciseRecognition"] as? [String: Any])?["exercise"] as? String,
            "deadlift"
        )
        let config = try XCTUnwrap(provenance["measurementConfig"] as? [String: Any])
        XCTAssertEqual(config["concentricFirstAllowed"] as? Bool, true)
        let reps = try XCTUnwrap(root["reps"] as? [[String: Any]])
        XCTAssertFalse(reps.isEmpty)
        XCTAssertEqual(
            try MFXSessionArchive.trainingWorkout(in: jsonURL)?.sets.first?.exercise,
            "deadlift"
        )
    }

    func testPostHocChangeToTypeWithNoRepsFailsClosedAndLeavesFileUntouched() throws {
        feedSquat(seconds: 6.4)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        let before = try Data(contentsOf: jsonURL)
        XCTAssertThrowsError(
            try MFXSessionArchive.reanalyzeSetExercise(
                in: jsonURL, setID: set.id, to: "sledPush"
            )
        ) { error in
            XCTAssertEqual(
                error as? MFXSessionArchiveError,
                .noRepsForExercise
            )
        }
        XCTAssertEqual(try Data(contentsOf: jsonURL), before)
    }

    func testConfirmExerciseAddsAuditWithoutReplaying() throws {
        feedSquat(seconds: 6.4)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        _ = try MFXSessionArchive.applyExerciseLabels(
            in: jsonURL,
            labels: [MFXSetExerciseLabel(setID: set.id, exercise: "squat", loadKg: 60)]
        )
        let before = try Data(contentsOf: jsonURL)
        _ = try MFXSessionArchive.confirmSetExercise(in: jsonURL, setID: set.id)
        let afterRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let beforeRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: before) as? [String: Any]
        )
        XCTAssertEqual(
            (beforeRoot["reps"] as? [[String: Any]])?.count,
            (afterRoot["reps"] as? [[String: Any]])?.count
        )
        let training = try XCTUnwrap(afterRoot["training"] as? [String: Any])
        let sets = try XCTUnwrap(training["sets"] as? [[String: Any]])
        let recognition = sets.first?["exerciseRecognition"] as? [String: Any]
        XCTAssertEqual(recognition?["needsConfirmation"] as? Bool, false)
        XCTAssertEqual(recognition?["confidence"] as? String, "high")
        let revisions = try XCTUnwrap(training["boundaryRevisions"] as? [[String: Any]])
        XCTAssertEqual(revisions.last?["kind"] as? String, "exerciseConfirm")
    }

    // MARK: - Post-workout batch labeling card

    func testRecordingStaysUnlabeledAndWorkoutEndPublishesPromptURL() throws {
        feedSquat(seconds: 6.4)
        XCTAssertNil(recorder.trainingWorkout?.sets.first?.exercise)
        XCTAssertFalse(try XCTUnwrap(recorder.trainingWorkout).isFullyLabeled)
        XCTAssertNil(recorder.lastClosedWorkoutArchiveURL)
        closeActiveSet()
        XCTAssertNil(recorder.lastClosedWorkoutArchiveURL, "set close must not pop a card")
        let lastRep = try XCTUnwrap(recorder.trainingWorkout?.lastRepDate)
        recorder.evaluateAutoBoundaries(at: lastRep.addingTimeInterval(901))
        let url = try XCTUnwrap(recorder.lastClosedWorkoutArchiveURL)
        XCTAssertEqual(url.pathExtension, "json")
        let workout = try XCTUnwrap(MFXSessionArchive.trainingWorkout(in: url))
        XCTAssertEqual(workout.exerciseLabelingStatus, .unlabeled)
        XCTAssertNil(MFXSessionArchive.metadata(in: url)?.exercise)
        recorder.acknowledgeClosedWorkoutArchiveURL()
        XCTAssertNil(recorder.lastClosedWorkoutArchiveURL)
    }

    func testBatchLabelRangesReplaysRawAndKeepsAuditAndLoads() throws {
        feedSquat(seconds: 6.4)
        closeActiveSet()
        feedSquat(seconds: 6.4)
        closeActiveSet()
        feedSquat(seconds: 6.4)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        let rootBefore = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let rawBefore = try XCTUnwrap(rootBefore["raw"] as? [[String: Any]])
        let workoutBefore = try XCTUnwrap(
            MFXSessionArchive.trainingWorkout(in: jsonURL)
        )
        XCTAssertEqual(workoutBefore.sets.count, 3)
        XCTAssertEqual(workoutBefore.exerciseLabelingStatus, .unlabeled)
        let labels = [
            MFXSetExerciseLabel(
                setID: workoutBefore.sets[0].id,
                exercise: "squat",
                loadKg: 100
            ),
            MFXSetExerciseLabel(
                setID: workoutBefore.sets[1].id,
                exercise: "squat",
                loadKg: 100
            ),
            MFXSetExerciseLabel(
                setID: workoutBefore.sets[2].id,
                exercise: "deadlift",
                loadKg: 140
            )
        ]
        let result = try MFXSessionArchive.applyExerciseLabels(
            in: jsonURL,
            labels: labels
        )
        XCTAssertEqual(result.labeledSetIDs.count, 3)
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertNotNil(result.csvURL)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let rawAfter = try XCTUnwrap(root["raw"] as? [[String: Any]])
        XCTAssertEqual(
            rawBefore.map { $0["hex"] as? String ?? "" },
            rawAfter.map { $0["hex"] as? String ?? "" }
        )
        let after = try XCTUnwrap(MFXSessionArchive.trainingWorkout(in: jsonURL))
        XCTAssertEqual(after.sets.map(\.exercise), ["squat", "squat", "deadlift"])
        XCTAssertEqual(after.sets.map(\.loadKg), [100, 100, 140])
        XCTAssertEqual(after.exerciseLabelingStatus, .labeled)
        XCTAssertNotNil(after.exerciseLabeledAt)
        for set in after.sets {
            XCTAssertTrue(set.isExerciseLabeled)
            XCTAssertEqual(set.exerciseRecognition?.status, .confirmed)
            XCTAssertEqual(set.exerciseRecognition?.source, .postHocCorrection)
            XCTAssertEqual(set.exerciseRecognition?.needsConfirmation, false)
        }
        let revisions = try XCTUnwrap(after.boundaryRevisions)
        XCTAssertEqual(revisions.count, 3)
        XCTAssertTrue(revisions.allSatisfy { $0.kind == .exerciseChange })
        XCTAssertEqual(revisions.last?.newExercise, "deadlift")
        XCTAssertEqual(revisions.last?.beforeSets.count, 3)
        let metadata = try XCTUnwrap(MFXSessionArchive.metadata(in: jsonURL))
        XCTAssertEqual(metadata.exercise, "deadlift")
        XCTAssertEqual(metadata.loadKg, 140)
        let provenance = try XCTUnwrap(
            root["provenance"] as? [String: Any]
        )
        XCTAssertEqual(
            (provenance["exerciseRecognition"] as? [String: Any])?["exercise"] as? String,
            "deadlift"
        )
        let reps = try XCTUnwrap(root["reps"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(reps.count, 3)
    }

    func testBatchLabelFailurePreservesOriginalSetAndReportsIt() throws {
        feedSquat(seconds: 6.4)
        closeActiveSet()
        feedSquat(seconds: 6.4)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        let before = try XCTUnwrap(MFXSessionArchive.trainingWorkout(in: jsonURL))
        XCTAssertEqual(before.sets.count, 2)
        let rawBefore = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])?["raw"]
                as? [[String: Any]]
        )
        let result = try MFXSessionArchive.applyExerciseLabels(
            in: jsonURL,
            labels: [
                MFXSetExerciseLabel(
                    setID: before.sets[0].id,
                    exercise: "squat",
                    loadKg: 90
                ),
                MFXSetExerciseLabel(
                    setID: before.sets[1].id,
                    exercise: "sledPush",
                    loadKg: 50
                )
            ]
        )
        XCTAssertEqual(result.labeledSetIDs, [before.sets[0].id])
        XCTAssertEqual(result.failed.count, 1)
        XCTAssertEqual(result.failed.first?.setIndex, 2)
        XCTAssertNotNil(result.csvURL)
        let after = try XCTUnwrap(MFXSessionArchive.trainingWorkout(in: jsonURL))
        XCTAssertEqual(after.sets[0].exercise, "squat")
        XCTAssertEqual(after.sets[0].loadKg, 90)
        XCTAssertEqual(after.sets[1].exercise, nil)
        XCTAssertEqual(after.sets[1].exerciseRecognition?.exercise, "squat")
        XCTAssertEqual(after.sets[1].reps.count, before.sets[1].reps.count)
        XCTAssertEqual(after.exerciseLabelingStatus, .partiallyLabeled)
        XCTAssertNil(after.exerciseLabeledAt)
        XCTAssertNil(MFXSessionArchive.metadata(in: jsonURL)?.exercise)
        let rawAfter = try XCTUnwrap(
            (try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])?["raw"]
                as? [[String: Any]]
        )
        XCTAssertEqual(
            rawBefore.map { $0["hex"] as? String ?? "" },
            rawAfter.map { $0["hex"] as? String ?? "" }
        )
    }

    func testConfirmSuggestionInHistoryReplaysAndFinalizesLabel() throws {
        feedSquat(seconds: 6.4)
        let set = try XCTUnwrap(recorder.activeTrainingSet)
        closeActiveSet()
        let jsonURL = try XCTUnwrap(findSessionJSON())
        _ = try MFXSessionArchive.confirmSetExercise(in: jsonURL, setID: set.id)
        let workout = try XCTUnwrap(MFXSessionArchive.trainingWorkout(in: jsonURL))
        XCTAssertEqual(workout.sets.first?.exercise, "squat")
        XCTAssertEqual(workout.sets.first?.exerciseRecognition?.status, .confirmed)
        XCTAssertEqual(workout.exerciseLabelingStatus, .labeled)
        XCTAssertEqual(workout.boundaryRevisions?.last?.kind, .exerciseChange)
    }

    // MARK: - Helpers

    private func findSessionJSON() -> URL? {
        let dir = MFXSessionArchive.directory(in: archiveBase)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil
        )) ?? []
        return files.first { $0.pathExtension == "json" }
    }
}

// MARK: - 2026-12-29 real-capture recovery regression

final class MFXRecoveryRegressionTests: XCTestCase {
    private struct Event {
        let arrival: Double
        let kind: String
        let hex: String
        let sequence: Int
    }

    /// Minimal deterministic synthetic squats/deadlifts/runaways using the
    /// same resting gravity and movement profile as the demo stream.
    private final class SyntheticFeed {
        let recorder: MFXSessionRecorder
        var time: TimeInterval = 0
        var counter: UInt16 = 0
        var gravity = MFXDemoPlayback.restingGravity
        var unit: [Double]

        init(_ recorder: MFXSessionRecorder) {
            self.recorder = recorder
            let g = MFXDemoPlayback.restingGravity
            let length = (g[0] * g[0] + g[1] * g[1] + g[2] * g[2]).squareRoot()
            self.unit = g.map { $0 / length }
            recorder.clock = { [weak self] in self?.time ?? 0 }
        }

        func send(_ vertical: Double, at time: TimeInterval) {
            self.time = time
            counter &+= 1
            recorder.simulate(MFXProtocol.encodeAccelerometer(
                counter: counter,
                x: gravity[0] + vertical * unit[0],
                y: gravity[1] + vertical * unit[1],
                z: gravity[2] + vertical * unit[2]
            ))
        }

        func quiet(seconds: TimeInterval) {
            let start = time
            var offset = 0.0
            while offset < seconds {
                send(0, at: start + offset)
                offset += 0.04
            }
            time = start + seconds
        }

        func squat(
            amplitude: Double = 1.0,
            timeScale: Double = 1.0
        ) {
            let start = time
            let movement = 1.6 * timeScale
            let settle = 1.8
            var offset = 0.0
            while offset < movement + settle {
                var vertical = 40 * sin((start + offset) * 30)
                if offset < movement {
                    vertical += amplitude
                        * MFXDemoPlayback.movementProfile(at: offset / timeScale)
                }
                send(vertical, at: start + offset)
                offset += 0.04
            }
            time = start + movement + settle
        }

        func deadlift(amplitude: Double = 1.0) {
            quiet(seconds: 2.2)
            let start = time
            let movement = 2.4
            let settle = 1.8
            var offset = 0.0
            while offset < movement + settle {
                var vertical = 30 * sin((start + offset) * 27)
                if offset < movement {
                    vertical += pulse(offset, start: 0.00, duration: 0.27, amplitude: 15000 * amplitude)
                        + pulse(offset, start: 0.60, duration: 0.32, amplitude: -14000 * amplitude)
                        + pulse(offset, start: 1.45, duration: 0.27, amplitude: -12000 * amplitude)
                        + pulse(offset, start: 1.85, duration: 0.30, amplitude: 12000 * amplitude)
                }
                send(vertical, at: start + offset)
                offset += 0.04
            }
            time = start + movement + settle
        }

        /// A rep promotion followed by a sustained negative acceleration
        /// (about −8.5 m/s²) that drives velocity past the runaway limit
        /// before a still-window can accumulate.
        func runaway(seconds: TimeInterval = 2.4) {
            let start = time
            var offset = 0.0
            while offset < 0.22 {
                send(
                    -15000 * sin(Double.pi * offset / 0.22),
                    at: start + offset
                )
                offset += 0.04
            }
            while offset < seconds {
                send(-12000, at: start + offset)
                offset += 0.04
            }
            time = start + seconds
        }

        /// Simulates a rerack/handling motion followed by the bar lying still
        /// while the frozen capture gravity no longer matches the live
        /// gravity (~19° roll): raw acceleration is constant (still) but the
        /// capture-frame velocity keeps drifting. The old recorder accepted
        /// this as a rep once the live-quiet detector settled.
        func rerackWithQuietDrift(
            angleDegrees: Double = 19,
            holdSeconds: TimeInterval = 3.2
        ) {
            let start = time
            var offset = 0.0
            while offset < 0.22 {
                send(
                    -15000 * sin(Double.pi * offset / 0.22),
                    at: start + offset
                )
                offset += 0.04
            }
            rotateGravity(degrees: angleDegrees)
            while offset < holdSeconds {
                send(0, at: start + offset)
                offset += 0.04
            }
            time = start + holdSeconds
        }

        private func rotateGravity(degrees: Double) {
            let g = gravity
            var axis = [
                g[1] * 0 - g[2] * 0,
                g[2] * 1 - g[0] * 0,
                g[0] * 0 - g[1] * 1
            ]
            var axisLength = (axis[0] * axis[0] + axis[1] * axis[1]
                + axis[2] * axis[2]).squareRoot()
            if axisLength < 1e-9 {
                axis = [1, 0, 0]
                axisLength = 1
            }
            axis = axis.map { $0 / axisLength }
            let angle = degrees * Double.pi / 180
            let c = cos(angle)
            let s = sin(angle)
            let dot = axis[0] * g[0] + axis[1] * g[1] + axis[2] * g[2]
            let cross = [
                axis[1] * g[2] - axis[2] * g[1],
                axis[2] * g[0] - axis[0] * g[2],
                axis[0] * g[1] - axis[1] * g[0]
            ]
            gravity = [
                g[0] * c + cross[0] * s + axis[0] * dot * (1 - c),
                g[1] * c + cross[1] * s + axis[1] * dot * (1 - c),
                g[2] * c + cross[2] * s + axis[2] * dot * (1 - c)
            ]
            let length = (gravity[0] * gravity[0] + gravity[1] * gravity[1]
                + gravity[2] * gravity[2]).squareRoot()
            unit = gravity.map { $0 / length }
        }

        private func pulse(
            _ u: Double,
            start: Double,
            duration: Double,
            amplitude: Double
        ) -> Double {
            guard u >= start, u < start + duration else { return 0 }
            return amplitude * sin((u - start) / duration * Double.pi)
        }
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func loadFixture(
        _ relativePath: String
    ) throws -> (events: [Event], configuration: MFXMeasurementConfiguration) {
        let url = repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let provenance = try XCTUnwrap(root["provenance"] as? [String: Any])
        let configObject = try XCTUnwrap(
            provenance["measurementConfig"] as? [String: Any]
        )
        let configuration = try JSONDecoder().decode(
            MFXMeasurementConfiguration.self,
            from: JSONSerialization.data(withJSONObject: configObject)
        )
        let raw = try XCTUnwrap(root["raw"] as? [[String: Any]])
        var events: [Event] = []
        for (sequence, entry) in raw.enumerated() {
            guard let arrival = entry["arrival"] as? Double,
                  let kind = entry["kind"] as? String,
                  let hex = entry["hex"] as? String else { continue }
            events.append(Event(
                arrival: arrival,
                kind: kind,
                hex: hex,
                sequence: sequence
            ))
        }
        events.sort {
            if $0.arrival != $1.arrival { return $0.arrival < $1.arrival }
            return $0.sequence < $1.sequence
        }
        return (events, configuration)
    }

    private func replay(
        _ fixture: String,
        enableRecognition: Bool = true
    ) throws -> (recorder: MFXSessionRecorder, archiveBase: URL) {
        let loaded = try loadFixture(fixture)
        let ble = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: ble)
        var fakeTime: TimeInterval = 0
        recorder.clock = { fakeTime }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        try recorder.engine.apply(loaded.configuration)
        if enableRecognition {
            recorder.setAutomaticExerciseRecognitionEnabled(true)
        }
        for event in loaded.events {
            guard let data = Data(hexStringForTests: event.hex) else { continue }
            fakeTime = event.arrival
            if event.kind == "a" {
                recorder.simulate(data)
            } else if event.kind == "g" {
                recorder.simulateGyroscope(data)
            }
            recorder.evaluateAutoBoundaries()
        }
        if let last = recorder.trainingWorkout?.lastRepDate {
            recorder.evaluateAutoBoundaries(at: last.addingTimeInterval(21))
        }
        return (recorder, base)
    }

    func testRealMixedCaptureRecoversWithRollingCalibration() throws {
        let result = try replay(
            "bench/data/2026-12-29-mixed-workout/mfx_20261229_163012_capture.json"
        )
        defer { try? FileManager.default.removeItem(at: result.archiveBase) }
        let recorder = result.recorder
        XCTAssertGreaterThanOrEqual(
            recorder.calibrationRetryCount, 1,
            "initial motion must trigger rolling calibration instead of zeroing the session"
        )
        XCTAssertEqual(
            recorder.reps.count, 18,
            "rolling calibration restores the valid reps in the real capture"
        )
        let workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.map(\.completedReps), [8, 4, 6])
        XCTAssertEqual(
            workout.sets.compactMap { $0.exerciseRecognition?.exercise },
            ["squat", "squat", "deadlift"]
        )
        XCTAssertTrue(
            workout.sets.allSatisfy { $0.exercise == nil },
            "replay suggestions stay pending until the labeling card"
        )
        XCTAssertNil(recorder.installationWarning)
        XCTAssertNil(workout.exerciseLabeledAt)
    }

    func testRealPrecheckSessionIsOneSetThreeSquatRepsWithoutWarning() throws {
        let result = try replay(
            "bench/data/2026-12-30-precheck/mfx_20261230_105818.json"
        )
        defer { try? FileManager.default.removeItem(at: result.archiveBase) }
        let recorder = result.recorder
        XCTAssertGreaterThanOrEqual(recorder.calibrationRetryCount, 1)
        XCTAssertNil(
            recorder.installationWarning,
            "normal bar axial rotation before the set must not produce a global warning"
        )
        XCTAssertEqual(recorder.reps.count, 3)
        let workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.count, 1)
        let set = try XCTUnwrap(workout.sets.first)
        XCTAssertEqual(set.completedReps, 3)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "squat")
        XCTAssertNil(set.exercise)
        XCTAssertNil(set.installationWarning)
        XCTAssertFalse(set.gateReasons.contains(.attitudeExceeded))
        XCTAssertEqual(set.closeReason, .inactivity)
        XCTAssertNotNil(set.closedAt)
    }

    func testRealPrecheck1326RecoversThreeSquatsAfterCaptureAbort() throws {
        let result = try replay(
            "bench/data/2026-12-30-precheck/mfx_20261230_132636_capture.json"
        )
        defer { try? FileManager.default.removeItem(at: result.archiveBase) }
        let recorder = result.recorder
        XCTAssertGreaterThanOrEqual(
            recorder.captureAbortCount, 1,
            "the runaway in-flight capture must be aborted instead of locking the session"
        )
        XCTAssertNotNil(recorder.lastCaptureAbortReason)
        XCTAssertGreaterThanOrEqual(recorder.calibrationRetryCount, 1)
        XCTAssertEqual(recorder.reps.count, 3)
        for rep in recorder.reps {
            let start = rep.startTime.timeIntervalSince(recorder.sessionStartDate)
            let end = rep.endTime.timeIntervalSince(recorder.sessionStartDate)
            XCTAssertGreaterThanOrEqual(start, 9.0, "unrack/bar-roll motion must not be counted")
            XCTAssertLessThanOrEqual(end, 16.5, "rerack must not be counted")
            XCTAssertGreaterThan(rep.distance, 0.45)
            XCTAssertLessThan(rep.distance, 1.0)
            XCTAssertLessThan(rep.peakVelocity, 3.5)
        }
        let workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.count, 1)
        let set = try XCTUnwrap(workout.sets.first)
        XCTAssertEqual(set.completedReps, 3)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "squat")
        XCTAssertNil(set.exercise)
        XCTAssertNil(recorder.installationWarning)
        XCTAssertNil(set.installationWarning)
        XCTAssertFalse(set.gateReasons.contains(.attitudeExceeded))
        XCTAssertEqual(set.closeReason, .inactivity)
        XCTAssertNotNil(set.closedAt)
    }

    func testRealPrecheck1426CountsThreeSquatsWithoutRerackFalseRep() throws {
        let result = try replay(
            "bench/data/2026-12-30-precheck/mfx_20261230_142643.json"
        )
        defer { try? FileManager.default.removeItem(at: result.archiveBase) }
        let recorder = result.recorder
        XCTAssertGreaterThanOrEqual(recorder.captureAbortCount, 3)
        XCTAssertEqual(recorder.lastCaptureAbortReason, "quiet-tail-drift")
        XCTAssertGreaterThanOrEqual(recorder.calibrationRetryCount, 3)
        XCTAssertEqual(recorder.reps.count, 3)
        for rep in recorder.reps {
            let start = rep.startTime.timeIntervalSince(recorder.sessionStartDate)
            let end = rep.endTime.timeIntervalSince(recorder.sessionStartDate)
            XCTAssertGreaterThanOrEqual(start, 11.5)
            XCTAssertLessThanOrEqual(end, 18.0, "the rerack window must not produce a rep")
            XCTAssertGreaterThan(rep.distance, 0.6)
            XCTAssertLessThan(rep.distance, 1.0)
            XCTAssertLessThan(rep.peakVelocity, 3.2)
        }
        let workout = try XCTUnwrap(recorder.trainingWorkout)
        XCTAssertEqual(workout.sets.count, 1)
        let set = try XCTUnwrap(workout.sets.first)
        XCTAssertEqual(set.completedReps, 3)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "squat")
        XCTAssertNil(set.exercise)
        XCTAssertNil(recorder.installationWarning)
        XCTAssertNil(set.installationWarning)
        XCTAssertFalse(set.gateReasons.contains(.attitudeExceeded))
        XCTAssertEqual(set.closeReason, .inactivity)
        XCTAssertNotNil(set.closedAt)
    }

    func testSyntheticRunawayCaptureAbortsAndSessionContinues() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-runaway-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        let feed = SyntheticFeed(recorder)
        feed.quiet(seconds: 2.5)
        feed.runaway(seconds: 2.4)
        XCTAssertGreaterThanOrEqual(
            recorder.captureAbortCount, 1,
            "velocity runaway must abort the implausible capture"
        )
        XCTAssertEqual(recorder.lastCaptureAbortReason, "velocity-runaway")
        XCTAssertFalse(recorder.isCapturingRep)
        XCTAssertTrue(recorder.reps.isEmpty, "the runaway must not become a rep")

        feed.quiet(seconds: 5.0)
        XCTAssertTrue(recorder.isCalibrated)
        XCTAssertTrue(recorder.isArmed, "quiet re-calibration must re-arm the session")
        XCTAssertTrue(recorder.reps.isEmpty, "the runaway backfill must not fabricate a rep")

        feed.squat()
        XCTAssertEqual(recorder.reps.count, 1, "a normal squat after recovery must be recorded")
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)
        XCTAssertEqual(recorder.trainingWorkout?.sets.first?.completedReps, 1)
        XCTAssertNil(recorder.installationWarning)
        recorder.archiveWritesSuppressed = false
        XCTAssertTrue(recorder.flushArchive())
        let jsonURL = MFXSessionArchive.directory(in: base)
            .appendingPathComponent(
                MFXSessionArchive.jsonFileName(for: recorder.sessionStartDate)
            )
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL))
                as? [String: Any]
        )
        let provenance = try XCTUnwrap(root["provenance"] as? [String: Any])
        XCTAssertEqual(provenance["captureAbortCount"] as? Int, recorder.captureAbortCount)
        XCTAssertEqual(provenance["lastCaptureAbortReason"] as? String, "velocity-runaway")
    }

    func testSyntheticSlowSquatAndDeadliftDoNotTriggerCaptureAbort() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-slow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        let feed = SyntheticFeed(recorder)
        feed.quiet(seconds: 2.5)
        feed.squat(amplitude: 0.55, timeScale: 1.4)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertEqual(
            recorder.trainingWorkout?.sets.first?.exerciseRecognition?.exercise,
            "squat"
        )
        XCTAssertEqual(recorder.captureAbortCount, 0)
        XCTAssertNil(recorder.installationWarning)
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)

        let deadliftBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-deadlift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: deadliftBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: deadliftBase) }
        let deadliftRecorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        deadliftRecorder.archiveBaseDirectory = deadliftBase
        deadliftRecorder.archiveWritesSuppressed = true
        deadliftRecorder.setAutomaticExerciseRecognitionEnabled(true)
        let deadliftFeed = SyntheticFeed(deadliftRecorder)
        deadliftFeed.quiet(seconds: 1.0)
        deadliftFeed.deadlift()
        XCTAssertEqual(deadliftRecorder.reps.count, 1)
        XCTAssertEqual(
            deadliftRecorder.trainingWorkout?.sets.first?.exerciseRecognition?.exercise,
            "deadlift"
        )
        XCTAssertEqual(deadliftRecorder.captureAbortCount, 0)
        XCTAssertNil(deadliftRecorder.installationWarning)
        XCTAssertEqual(deadliftRecorder.trainingWorkout?.sets.count, 1)
    }

    func testSyntheticTenSecondPauseInsideSetDoesNotSplitOrAbort() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-pause-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        let feed = SyntheticFeed(recorder)
        feed.quiet(seconds: 2.5)
        feed.squat()
        feed.quiet(seconds: 10.0)
        feed.squat()
        feed.quiet(seconds: 2.0)
        XCTAssertEqual(recorder.reps.count, 2)
        XCTAssertEqual(recorder.captureAbortCount, 0)
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)
        let set = try XCTUnwrap(recorder.trainingWorkout?.sets.first)
        XCTAssertEqual(set.completedReps, 2)
        XCTAssertEqual(set.exerciseRecognition?.exercise, "squat")
        XCTAssertNil(recorder.installationWarning)
        XCTAssertFalse(set.gateReasons.contains(.attitudeExceeded))
        recorder.evaluateAutoBoundaries(at: try XCTUnwrap(recorder.trainingWorkout?.lastRepDate).addingTimeInterval(21))
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)
        XCTAssertEqual(recorder.trainingWorkout?.sets.first?.closeReason, .inactivity)
    }

    func testSyntheticRerackQuietDriftDoesNotProduceAnExtraRep() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-rerack-drift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        let feed = SyntheticFeed(recorder)
        feed.quiet(seconds: 2.5)
        feed.squat()
        feed.squat()
        feed.squat()
        XCTAssertEqual(recorder.reps.count, 3)
        feed.quiet(seconds: 0.5)
        feed.rerackWithQuietDrift()
        feed.quiet(seconds: 3.5)
        XCTAssertEqual(
            recorder.reps.count, 3,
            "the rerack/quiet-drift capture must not become a 4th rep"
        )
        XCTAssertGreaterThanOrEqual(recorder.captureAbortCount, 1)
        XCTAssertEqual(recorder.lastCaptureAbortReason, "quiet-tail-drift")
        XCTAssertFalse(recorder.isCapturingRep)
        XCTAssertEqual(recorder.trainingWorkout?.sets.count, 1)
        XCTAssertEqual(recorder.trainingWorkout?.sets.first?.completedReps, 3)
        XCTAssertNil(recorder.installationWarning)
    }

    func testImmediateSquatBeforeRearmIsBackfilledWithFirstRep() throws {
        let ble = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: ble)
        var fakeTime: TimeInterval = 0
        recorder.clock = { fakeTime }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-immediate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        recorder.archiveBaseDirectory = base
        recorder.archiveWritesSuppressed = true
        recorder.setAutomaticExerciseRecognitionEnabled(true)
        var counter: UInt16 = 0
        let gravity = MFXDemoPlayback.restingGravity
        let norm = (gravity[0] * gravity[0] + gravity[1] * gravity[1]
            + gravity[2] * gravity[2]).squareRoot()
        let up = gravity.map { $0 / norm }
        var t = 0.0
        while t < 8.6 {
            let sample: (x: Double, y: Double, z: Double)
            if t < 2.2 {
                sample = (gravity[0], gravity[1], gravity[2])
            } else if t < 2.30 {
                // Short non-rep disturbance: arms -> candidate, then the
                // candidate times out with too little quiet to re-arm.
                let nudge = 2000 * sin(Double.pi * (t - 2.2) / 0.10)
                sample = (
                    gravity[0] + nudge * up[0],
                    gravity[1] + nudge * up[1],
                    gravity[2] + nudge * up[2]
                )
            } else if t < 2.65 {
                sample = (gravity[0], gravity[1], gravity[2])
            } else {
                var vertical = 0.0
                let u = t - 2.65
                if u >= 0, u < 2.0 {
                    vertical = MFXDemoPlayback.movementProfile(at: u)
                }
                sample = (
                    gravity[0] + vertical * up[0],
                    gravity[1] + vertical * up[1],
                    gravity[2] + vertical * up[2]
                )
            }
            fakeTime = t
            counter &+= 1
            let packet = MFXProtocol.encodeAccelerometer(
                counter: counter,
                x: sample.x,
                y: sample.y,
                z: sample.z
            )
            recorder.simulate(packet)
            t += 0.04
        }
        XCTAssertGreaterThanOrEqual(
            recorder.reps.count, 1,
            "the first rep starting while unarmed must be backfilled from the raw ring buffer"
        )
        XCTAssertEqual(
            recorder.trainingWorkout?.sets.first?.exerciseRecognition?.exercise,
            "squat"
        )
        XCTAssertNil(recorder.installationWarning)
    }

    func testTrackerWarnsWhenAttitudeExceedsIntraSetBaseline() throws {
        let tracker = MFXTrainingWorkoutTracker()
        let engine = MFXMotionEngine()
        engine.continuousRepsEnabled = false
        engine.concentricFirstAllowed = false
        let configuration = MFXMeasurementConfiguration(engine: engine)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(tracker.beginSet(
            at: date,
            exercise: "squat",
            targetReps: 3,
            configuration: configuration,
            attitudeBaseline: [0, 0, 1],
            streamGapCount: 0,
            boundaryMode: .manual
        ))
        let tilted: [Double] = [sin(20 * Double.pi / 180), 0, cos(20 * Double.pi / 180)]
        _ = tracker.recordRep(MFXTrainingRepReading(
            repIndex: 1,
            completedAt: date,
            mcv: 1.0,
            configuration: configuration,
            attitudeDirection: tilted,
            streamGapCount: 0
        ))
        let set = try XCTUnwrap(tracker.activeSet)
        XCTAssertTrue(set.gateReasons.contains(.attitudeExceeded))
        XCTAssertNotNil(set.installationWarning)
    }

    func testRealWarmupSessionDoesNotCreateFormalSledPushSet() throws {
        let result = try replay(
            "bench/data/2026-12-29-mixed-workout/mfx_20261229_162817_warmup.json"
        )
        defer { try? FileManager.default.removeItem(at: result.archiveBase) }
        let recorder = result.recorder
        let workout = recorder.trainingWorkout
        let sets = workout?.sets ?? []
        XCTAssertFalse(
            sets.contains { $0.exerciseRecognition?.exercise == "sledPush" },
            "small warm-up fragments must not become a formal horizontal set"
        )
    }
}

private extension Data {
    init?(hexStringForTests hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
