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

    private func feedFrame(_ data: Data) {
        fakeTime += 0.04
        recorder.simulate(data)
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
}
