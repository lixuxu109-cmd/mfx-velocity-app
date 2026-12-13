import XCTest
@testable import MFXCore

/// Feeds synthetic frames through the real client → parser → recorder pipeline.
final class MFXSessionRecorderTests: XCTestCase {

    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!

    override func setUp() {
        super.setUp()
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
    }

    override func tearDown() {
        recorder.stopSimulation()
        recorder = nil
        bleClient = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func frame(velocity: Double, displacement: Double) -> Data {
        MFXDemoPlayback.frame(velocity: velocity, displacement: displacement)
    }

    /// Feed a rep-motion frame, then 5 consecutive rest frames
    /// (satisfies the dwell requirement and completes the rep).
    private func feedRep(velocity: Double = 0.5, displacement: Double = 0.05) {
        feed(frame(velocity: velocity, displacement: displacement))
        for _ in 0..<5 {
            feed(frame(velocity: 0.0, displacement: 0.0))
        }
    }

    private func feed(_ data: Data) {
        bleClient.simulate(data)
    }

    // MARK: - Single rep

    func testOneCompleteRepProducesSummary() {
        feed(frame(velocity: 0.4, displacement: 0.05))
        feed(frame(velocity: 0.8, displacement: 0.20))
        feed(frame(velocity: 0.6, displacement: 0.35))
        // Still away from rest — rep continues.
        feed(frame(velocity: -0.3, displacement: 0.03))
        // Back at rest — rep completes after 5 dwell samples.
        for _ in 0..<5 {
            feed(frame(velocity: 0.0, displacement: 0.0))
        }

        XCTAssertEqual(recorder.reps.count, 1)
        let rep = recorder.reps[0]
        XCTAssertEqual(rep.index, 1)
        XCTAssertEqual(rep.peakVelocity, 0.8, accuracy: 0.0001)
        // Mean of the concentric (positive) velocities: (0.4 + 0.8 + 0.6) / 3 = 0.6
        XCTAssertEqual(rep.meanVelocity, 0.6, accuracy: 0.0001)
        // Range of motion = deepest point of the rep = 0.35 m
        XCTAssertEqual(rep.distance, 0.35, accuracy: 0.0001)
        XCTAssertGreaterThan(rep.duration, 0)
        XCTAssertGreaterThanOrEqual(rep.endTime, rep.startTime)
        XCTAssertLessThan(rep.endTime.timeIntervalSinceNow, 60)
    }

    /// The rep distance is the range of motion, not a sum of sample deltas.
    func testDistanceIsRangeOfMotion() {
        feed(frame(velocity: 0.5, displacement: 0.10))
        feed(frame(velocity: 0.7, displacement: 0.30))
        feed(frame(velocity: 0.2, displacement: 0.12))
        for _ in 0..<5 {
            feed(frame(velocity: 0.0, displacement: 0.0))
        }

        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertEqual(recorder.reps[0].distance, 0.30, accuracy: 0.0001)
        XCTAssertEqual(recorder.reps[0].peakVelocity, 0.7, accuracy: 0.0001)
    }

    // MARK: - Multiple reps

    func testMultipleRepsIncrementIndex() {
        for rep in 1...3 {
            feedRep(velocity: 0.5, displacement: Double(rep) * 0.1)
        }
        XCTAssertEqual(recorder.reps.count, 3)
        XCTAssertEqual(recorder.reps.map(\.index), [1, 2, 3])
    }

    // MARK: - Trigger conditions

    func testNoRepTriggerOnRestNoise() {
        // Noise at rest below the 2 cm band — should NOT start a rep.
        feed(frame(velocity: 0.0, displacement: 0.01))
        feed(frame(velocity: 0.0, displacement: -0.005))
        feed(frame(velocity: 0.0, displacement: 0.001))

        XCTAssertEqual(recorder.reps.count, 0)
    }

    func testRepDoesNotEndBeforeDwell() {
        feed(frame(velocity: 0.5, displacement: 0.05))
        // Only 4 rest samples: dwell of 5 not met, rep stays open.
        for _ in 0..<4 {
            feed(frame(velocity: 0.0, displacement: 0.0))
        }
        XCTAssertEqual(recorder.reps.count, 0)

        feed(frame(velocity: 0.0, displacement: 0.0))
        XCTAssertEqual(recorder.reps.count, 1)
    }

    func testRepTriggerAboveThreshold() {
        feed(frame(velocity: 0.0, displacement: 0.01))
        XCTAssertEqual(recorder.reps.count, 0)

        feedRep(velocity: 0.5, displacement: 0.05)
        XCTAssertEqual(recorder.reps.count, 1)
        XCTAssertEqual(recorder.reps[0].index, 1)
    }

    // MARK: - Spike handling

    /// A single impossible sample (20 m/s) must not pollute peak or mean.
    func testSpikeVelocityIgnored() {
        feed(frame(velocity: 0.4, displacement: 0.10))
        feed(frame(velocity: 0.4, displacement: 0.20))
        feed(frame(velocity: 0.4, displacement: 0.30))
        feed(frame(velocity: 20.0, displacement: 0.40)) // sensor spike
        feed(frame(velocity: 0.4, displacement: 0.50))
        for _ in 0..<5 {
            feed(frame(velocity: 0.0, displacement: 0.0))
        }

        let rep = recorder.reps[0]
        XCTAssertEqual(rep.meanVelocity, 0.4, accuracy: 0.0001)
        XCTAssertEqual(rep.peakVelocity, 0.4, accuracy: 0.0001)
        XCTAssertEqual(recorder.peakVelocity, 0.4, accuracy: 0.0001)
    }

    // MARK: - Demo playback

    /// The synthetic stream must travel the whole pipeline and produce reps.
    func testDemoPlaybackProducesCompleteReps() {
        let duration = 7.0 // two full 3 s squat cycles
        let step = 1.0 / MFXDemoPlayback.sampleRate
        var t = 0.0
        while t < duration {
            let sample = MFXDemoPlayback.sample(at: t)
            feed(MFXDemoPlayback.frame(velocity: sample.velocity, displacement: sample.displacement))
            t += step
        }

        XCTAssertEqual(recorder.reps.count, 2)
        for rep in recorder.reps {
            XCTAssertGreaterThan(rep.peakVelocity, 0.3)
            XCTAssertLessThanOrEqual(rep.peakVelocity, 1.2)
            XCTAssertEqual(rep.distance, 0.55, accuracy: 0.02)
            // Frames are fed synchronously here, so wall-clock duration is not
            // meaningful; it is covered by the timed demo playback in the app.
            XCTAssertGreaterThanOrEqual(rep.duration, 0)
        }
    }

    // MARK: - CSV

    func testCSVRoundTrip() throws {
        feedRep(velocity: 0.5, displacement: 0.10)
        feedRep(velocity: 0.6, displacement: 0.15)

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mfx_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = try recorder.exportCSV(to: dir)
        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.components(separatedBy: "\n")

        XCTAssertEqual(lines.first, "rep,timestamp,peak_velocity_mps,mean_velocity_mps,distance_m,duration_s")
        XCTAssertEqual(lines.count, 3) // header + 2 reps
        XCTAssertTrue(lines[1].hasPrefix("1,"))
        XCTAssertTrue(lines[2].hasPrefix("2,"))
    }
}
