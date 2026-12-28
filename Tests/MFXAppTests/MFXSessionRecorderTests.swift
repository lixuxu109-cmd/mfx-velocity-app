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
        XCTAssertEqual(MFXVoiceCueKind.repCompleted.spokenText, "本次完成")
        XCTAssertEqual(MFXVoiceCueKind.nearThreshold.spokenText, "接近阈值")
        XCTAssertEqual(MFXVoiceCueKind.suggestEndSet.spokenText, "建议结束本组")
        XCTAssertEqual(MFXVoiceCueKind.setEnded.spokenText, "本组结束")
        XCTAssertFalse(MFXVoiceCueKind.repCompleted.isVLAdvice)
        XCTAssertFalse(MFXVoiceCueKind.setEnded.isVLAdvice)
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
        XCTAssertEqual(cues.map(\.kind), [.repCompleted])
        XCTAssertNil(tracker.activeSet?.reps.last?.velocityLossPercent)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)
        XCTAssertEqual(tracker.activeSet?.bestValidRepIndex, 1)

        cues = tracker.recordRep(trainingReading(index: 2, mcv: 0.84, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.repCompleted, .nearThreshold])
        XCTAssertEqual(
            tracker.activeSet?.reps.last?.velocityLossPercent ?? 0,
            16.0,
            accuracy: 1e-9
        )
        XCTAssertTrue(tracker.activeSet?.nearThresholdAnnounced == true)
        XCTAssertEqual(tracker.activeSet?.bestValidMCV, 1.0)

        cues = tracker.recordRep(trainingReading(index: 3, mcv: 0.84, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.repCompleted])
        XCTAssertFalse(tracker.activeSet?.endSetSuggested == true)

        cues = tracker.recordRep(trainingReading(index: 4, mcv: 0.79, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.repCompleted, .suggestEndSet])
        XCTAssertEqual(
            tracker.activeSet?.reps.last?.velocityLossPercent ?? 0,
            21.0,
            accuracy: 1e-9
        )
        XCTAssertTrue(tracker.activeSet?.endSetSuggested == true)

        cues = tracker.recordRep(trainingReading(index: 5, mcv: 0.79, configuration: config))
        XCTAssertEqual(cues.map(\.kind), [.repCompleted])
        XCTAssertTrue(tracker.activeSet?.targetReached == true)
        XCTAssertNotNil(tracker.activeSet, "target reached must not auto-end the set")
        XCTAssertEqual(tracker.workout?.sets.count, 1)

        XCTAssertEqual(
            tracker.endSet(at: Date(timeIntervalSince1970: 1_800_000_200)).map(\.kind),
            [.setEnded]
        )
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
        XCTAssertEqual(cues.map(\.kind), [.repCompleted])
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
        XCTAssertEqual(badCues.map(\.kind), [.repCompleted])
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
        XCTAssertEqual(cleanCues.map(\.kind), [.repCompleted])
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
        XCTAssertEqual(cues.map(\.kind), [.repCompleted])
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
        XCTAssertEqual(later.map(\.kind), [.repCompleted])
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
        XCTAssertEqual(
            local.voiceCueBatch?.cues.map(\.kind),
            [.repCompleted],
            "first rep has no VL cue; target=2 is not reached"
        )

        let firstSequence = try XCTUnwrap(local.voiceCueBatch?.sequence)
        XCTAssertTrue(local.endTrainingSet())
        XCTAssertNil(local.activeTrainingSet)
        XCTAssertEqual(local.lastEndedTrainingSet?.id, firstSetID)
        XCTAssertEqual(local.voiceCueBatch?.cues.map(\.kind), [.setEnded])
        XCTAssertEqual(local.voiceCueBatch?.sequence, firstSequence + 1)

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
}
