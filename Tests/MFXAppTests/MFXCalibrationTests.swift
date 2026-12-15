import XCTest
@testable import MFXCore

/// Tape-measure travel calibration: the scale is stored per device, applied to
/// velocity *and* displacement, and can be reset.
final class MFXCalibrationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var bleClient: MFXBLEClient!
    private var recorder: MFXSessionRecorder!
    private var archiveBase: URL!
    private var fakeTime: TimeInterval = 0
    private var packetCounter: UInt16 = 0

    override func setUp() {
        super.setUp()
        suiteName = "mfx-calibration-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        bleClient = MFXBLEClient()
        recorder = MFXSessionRecorder(bleClient: bleClient)
        recorder.calibrationDefaults = defaults
        recorder.clock = { [weak self] in self?.fakeTime ?? 0 }
        archiveBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-cal-archive-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: archiveBase, withIntermediateDirectories: true)
        recorder.archiveBaseDirectory = archiveBase
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: archiveBase)
        recorder = nil
        bleClient = nil
        super.tearDown()
    }

    private func feedDemo(seconds: Double) {
        let step = 1.0 / 25.0
        var time = 0.0
        while time < seconds {
            let sample = MFXDemoPlayback.sample(at: time)
            fakeTime = time
            packetCounter &+= 1
            recorder.simulate(MFXProtocol.encodeAccelerometer(
                counter: packetCounter, x: sample.x, y: sample.y, z: sample.z
            ))
            time += step
        }
    }

    func testCalibrationRescalesSessionAndPersists() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2)
        let measured = try XCTUnwrap(recorder.medianDistance)
        XCTAssertGreaterThan(measured, 0.1)

        let trueDistance = measured * 1.02
        let calibration = try XCTUnwrap(recorder.calibrate(trueDistance: trueDistance))

        XCTAssertEqual(calibration.scale, 1.02, accuracy: 0.0005)
        XCTAssertEqual(calibration.trueDistance, trueDistance)
        XCTAssertEqual(try XCTUnwrap(recorder.medianDistance), trueDistance, accuracy: 0.0005)
        XCTAssertEqual(recorder.calibration.scale, 1.02, accuracy: 0.0005)

        // Persisted for this device.
        let stored = MFXCalibrationStore.load(device: nil, defaults: defaults)
        XCTAssertEqual(stored.scale, 1.02, accuracy: 0.0005)

        // Reset restores as-measured values.
        recorder.resetCalibration()
        XCTAssertEqual(recorder.calibration.scale, 1, accuracy: 0.0000001)
        XCTAssertEqual(try XCTUnwrap(recorder.medianDistance), measured, accuracy: 0.001)
        XCTAssertEqual(MFXCalibrationStore.load(device: nil, defaults: defaults).scale, 1, accuracy: 0.0000001)
    }

    func testCalibrationAlsoScalesVelocity() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2)
        let rep = try XCTUnwrap(recorder.reps.first)
        let peakBefore = rep.peakVelocity
        let meanBefore = rep.meanVelocity

        _ = recorder.calibrate(trueDistance: try XCTUnwrap(recorder.medianDistance) * 1.05)

        let after = try XCTUnwrap(recorder.reps.first)
        XCTAssertEqual(after.peakVelocity, peakBefore * 1.05, accuracy: 0.001)
        XCTAssertEqual(after.meanVelocity, meanBefore * 1.05, accuracy: 0.001)
        // The whole waveform scales too.
        let firstSample = try XCTUnwrap(after.waveform.first)
        XCTAssertEqual(firstSample.velocity, 0, accuracy: 0.0001)
        let peakSample = after.waveform.max { $0.velocity < $1.velocity }
        XCTAssertEqual(try XCTUnwrap(peakSample).velocity, after.peakVelocity, accuracy: 0.001)
    }

    func testNeedsRepsToCalibrate() {
        XCTAssertNil(recorder.medianDistance)
        XCTAssertNil(recorder.calibrate(trueDistance: 0.5))
        XCTAssertEqual(recorder.calibration.scale, 1)
    }

    func testStoreRoundTrip() {
        let calibration = MFXCalibration(
            scale: 1.031,
            trueDistance: 0.5,
            measuredDistance: 0.485,
            calibratedAt: Date(timeIntervalSince1970: 1_797_000_000),
            sampleCount: 3
        )
        MFXCalibrationStore.save(calibration, device: "MFX-S-004666", defaults: defaults)
        let loaded = MFXCalibrationStore.load(device: "MFX-S-004666", defaults: defaults)
        XCTAssertEqual(loaded.scale, 1.031, accuracy: 0.0000001)
        XCTAssertEqual(loaded.sampleCount, 3)
        XCTAssertEqual(try XCTUnwrap(loaded.residualError), 0, accuracy: 0.0001)

        // Different device keeps its own value.
        XCTAssertEqual(MFXCalibrationStore.load(device: "other", defaults: defaults).scale, 1)

        MFXCalibrationStore.reset(device: "MFX-S-004666", defaults: defaults)
        XCTAssertEqual(MFXCalibrationStore.load(device: "MFX-S-004666", defaults: defaults).scale, 1)
    }

    func testCSVKeepsSixDecimals() throws {
        feedDemo(seconds: MFXDemoPlayback.cycle + 2)
        let url = try XCTUnwrap(recorder.lastArchiveURL)
        let row = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .dropFirst()
            .first.map(String.init) ?? ""
        let fields = row.split(separator: ",")
        XCTAssertEqual(fields.count, 6)
        for field in fields.suffix(4) {
            let decimals = field.split(separator: ".").last?.count ?? 0
            XCTAssertEqual(decimals, 6, "field \(field) should carry six decimals")
        }
    }
}
