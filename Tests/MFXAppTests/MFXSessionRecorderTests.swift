import XCTest
@testable import MFXCore

/// Wiring tests: real 20-byte accelerometer packets in through the client,
/// motion engine, recorder, rep list and CSV out.
final class MFXSessionRecorderTests: XCTestCase {

    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!
    /// Deterministic frame clock, advanced by the feed helpers.
    private var fakeTime: TimeInterval = 0

    override func setUp() {
        super.setUp()
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
        fakeTime = 0
        recorder.clock = { [weak self] in self?.fakeTime ?? 0 }
    }

    override func tearDown() {
        recorder.stopSimulation()
        recorder = nil
        bleClient = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func feed(_ x: Double, _ y: Double, _ z: Double, at time: TimeInterval? = nil) {
        if let time { fakeTime = time } else { fakeTime += 0.04 }
        let packet = MFXProtocol.encodeAccelerometer(counter: 0, x: x, y: y, z: z)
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