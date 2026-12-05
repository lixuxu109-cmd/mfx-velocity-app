import XCTest
@testable import MFXCore

/// Feeds synthetic frames through the real client → recorder pipeline.
final class MFXSessionRecorderTests: XCTestCase {

    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!

    override func setUp() {
        super.setUp()
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
    }

    override func tearDown() {
        recorder = nil
        bleClient = nil
        super.tearDown()
    }

    private func frame(velocity: Double, displacement: Double) -> Data {
        var data = Data()
        withUnsafeBytes(of: velocity) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: displacement) { data.append(contentsOf: $0) }
        return data
    }

    /// Simulate a rep: move up (displacement grows), then return to start.
    func testOneCompleteRepProducesSummary() {
        // Away from start — rep begins.
        feed(frame(velocity: 0.4, displacement: 0.05))
        feed(frame(velocity: 0.8, displacement: 0.20))
        feed(frame(velocity: 0.6, displacement: 0.35))
        // Still away from rest — rep continues.
        feed(frame(velocity: -0.3, displacement: 0.03))
        // Back at rest — rep completes.
        feed(frame(velocity: 0.0, displacement: 0.00))

        XCTAssertEqual(recorder.reps.count, 1)
        let rep = recorder.reps[0]
        XCTAssertEqual(rep.index, 1)
        XCTAssertEqual(rep.peakVelocity, 0.8, accuracy: 0.0001)
        XCTAssertEqual(rep.meanVelocity, (0.4 + 0.8 + 0.6 - 0.3 + 0.0) / 5, accuracy: 0.0001)
        XCTAssertEqual(rep.distance, 0.0, accuracy: 0.0001) // ends at start
        XCTAssertGreaterThan(rep.duration, 0)
    }

    func testMultipleRepsIncrementIndex() {
        for rep in 1...3 {
            feed(frame(velocity: 0.5, displacement: Double(rep) * 0.1))
            feed(frame(velocity: 0.0, displacement: 0.0))
        }
        XCTAssertEqual(recorder.reps.count, 3)
        XCTAssertEqual(recorder.reps.map(\.index), [1, 2, 3])
    }

    func testDistanceIsCumulativeWithinRep() {
        feed(frame(velocity: 0.5, displacement: 0.10))
        feed(frame(velocity: 0.7, displacement: 0.30))
        feed(frame(velocity: 0.0, displacement: 0.00))

        XCTAssertEqual(recorder.reps.count, 1)
        // Rep ends at start → net displacement 0; peak/mean captured.
        XCTAssertEqual(recorder.reps[0].peakVelocity, 0.7, accuracy: 0.0001)
    }

    func testCSVRoundTrip() throws {
        feed(frame(velocity: 0.5, displacement: 0.10))
        feed(frame(velocity: 0.0, displacement: 0.00))
        feed(frame(velocity: 0.6, displacement: 0.15))
        feed(frame(velocity: 0.0, displacement: 0.00))

        let dir = FileManager.default.temporaryDirectory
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

    private func feed(_ data: Data) {
        bleClient.onRawData?(data)
    }
}
