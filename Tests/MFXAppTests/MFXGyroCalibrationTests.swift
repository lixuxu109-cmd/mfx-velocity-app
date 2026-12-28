import XCTest
@testable import MFXCore

/// The guided-tilt calibrator must recover a known gyroscope scale from the
/// gravity direction change and the integrated EA04 rotation.
final class MFXGyroCalibrationTests: XCTestCase {

    private func rotate(_ v: [Double], w: [Double], dt: Double) -> [Double] {
        let angle = (w[0]*w[0] + w[1]*w[1] + w[2]*w[2]).squareRoot() * dt
        guard angle > 1e-15 else { return v }
        let mag = angle / dt
        let axis = w.map { $0 / mag }
        let c = cos(angle), s = sin(angle)
        let dot = axis[0]*v[0] + axis[1]*v[1] + axis[2]*v[2]
        let cross = [axis[1]*v[2] - axis[2]*v[1], axis[2]*v[0] - axis[0]*v[2], axis[0]*v[1] - axis[1]*v[0]]
        return [v[0]*c + cross[0]*s + axis[0]*dot*(1-c),
                v[1]*c + cross[1]*s + axis[1]*dot*(1-c),
                v[2]*c + cross[2]*s + axis[2]*dot*(1-c)]
    }

    func testGuidedTiltRecoversKnownGyroscopeScale() throws {
        let calibrator = MFXGyroCalibrator()
        let trueScale = 0.0305
        let angleDegrees = 30.0
        let rotateDuration = 1.0
        let rate = angleDegrees / rotateDuration
        let rawGyro = rate / trueScale
        let dt = 0.03

        calibrator.start(at: 0)
        var gravity = [0.0, 0.0, -10000.0]
        var time = 0.0
        while time <= 5.0 {
            var gyro = [0.0, 0.0, 0.0]
            if time >= 2.0 && time < 2.0 + rotateDuration {
                gyro[1] = rawGyro
                // The engine/calibrator rotates gravity by -omega.
                gravity = rotate(gravity, w: [0, -rate * Double.pi / 180, 0], dt: dt)
            }
            calibrator.ingestAccelerometer(axes: gravity, at: time)
            calibrator.ingestGyro(axes: gyro, at: time)
            time += dt
        }
        let result = try XCTUnwrap(calibrator.finish(at: 5.0))
        XCTAssertTrue(result.isValid, "residual \(result.residualDegrees), angle \(result.angleDegrees)")
        XCTAssertEqual(result.scale, trueScale, accuracy: 0.001)
        XCTAssertEqual(result.angleDegrees, angleDegrees, accuracy: 1.0)
        XCTAssertLessThan(result.residualDegrees, 1.0)
    }


    func testRecorderDrivesTheGuidedCalibrationWithRealPackets() throws {
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
        let suite = "mfx.gyro.recorder.\(UUID().uuidString)"
        recorder.calibrationDefaults = UserDefaults(suiteName: suite)!
        recorder.archiveBaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-gyro-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: recorder.archiveBaseDirectory,
            withIntermediateDirectories: true
        )

        var fakeTime = 0.0
        recorder.clock = { fakeTime }
        let trueScale = 0.0305
        let rate = 30.0
        let rawGyro = rate / trueScale
        let dt = 0.03
        var gravity = [0.0, 0.0, -10000.0]
        var accelCounter: UInt16 = 100
        var gyroCounter: UInt16 = 500

        recorder.startGyroscopeCalibration()
        var time = 0.0
        while time <= 5.0 {
            var gyro = [0.0, 0.0, 0.0]
            if time >= 2.0 && time < 3.0 {
                gyro[1] = rawGyro
                gravity = rotate(gravity, w: [0, -rate * Double.pi / 180, 0], dt: dt)
            }
            fakeTime = time
            accelCounter &+= 1
            gyroCounter &+= 1
            recorder.simulate(MFXProtocol.encodeAccelerometer(
                counter: accelCounter, x: gravity[0], y: gravity[1], z: gravity[2]
            ))
            fakeTime = time
            recorder.simulateGyroscope(MFXProtocol.encodeAccelerometer(
                counter: gyroCounter, x: gyro[0], y: gyro[1], z: gyro[2]
            ))
            time += dt
        }
        fakeTime = 5.0
        let result = try XCTUnwrap(recorder.finishGyroscopeCalibration())
        XCTAssertTrue(result.isValid, "residual \(result.residualDegrees)")
        XCTAssertEqual(result.scale, trueScale, accuracy: 0.001)
        XCTAssertTrue(recorder.engine.gyroscopeEnabled)
        XCTAssertEqual(recorder.engine.gyroscopeScale, trueScale, accuracy: 0.001)
    }

    func testCalibrationPersistsPerDevice() throws {
        let defaults = UserDefaults(suiteName: "mfx.gyro.tests.\(UUID().uuidString)")!
        let result = MFXGyroCalibrationResult(
            scale: 0.028,
            residualDegrees: 0.4,
            angleDegrees: 30,
            sampleCount: 60
        )
        MFXGyroCalibrationStore.save(result, device: "MFX-S-1", defaults: defaults)
        let loaded = try XCTUnwrap(MFXGyroCalibrationStore.load(device: "MFX-S-1", defaults: defaults))
        XCTAssertEqual(loaded.scale, 0.028, accuracy: 1e-9)
        XCTAssertNil(MFXGyroCalibrationStore.load(device: "MFX-S-2", defaults: defaults))
        MFXGyroCalibrationStore.reset(device: "MFX-S-1", defaults: defaults)
        XCTAssertNil(MFXGyroCalibrationStore.load(device: "MFX-S-1", defaults: defaults))
    }

    /// The offline fit (Tools/gyro_calibrate.py) is delivered as a JSON file in
    /// the app's Documents folder. Importing it must store the scale *and* the
    /// resolved axis signs, and must consume the file so a stale calibration is
    /// not applied again after a reset.
    func testImportsOfflineCalibrationEnvelope() throws {
        let defaults = UserDefaults(suiteName: "mfx.gyro.import.\(UUID().uuidString)")!
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-gyro-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = MFXGyroCalibrationResult(
            scale: 0.0291,
            residualDegrees: 0.7,
            angleDegrees: 29.6,
            sampleCount: 180,
            axisSigns: [1, -1, 1],
            biasLSB: [12.5, -3.0, 0.5],
            source: "offline-fit"
        )
        let envelope = MFXGyroCalibrationStore.ImportEnvelope(device: "MFX-S-1", result: result)
        let data = try JSONEncoder().encode(envelope)
        let fileURL = directory.appendingPathComponent(MFXGyroCalibrationStore.importFileName)
        try data.write(to: fileURL)

        let device = MFXGyroCalibrationStore.importFromDocuments(in: directory, defaults: defaults)
        XCTAssertEqual(device, "MFX-S-1")
        let loaded = try XCTUnwrap(
            MFXGyroCalibrationStore.load(device: "MFX-S-1", defaults: defaults),
            "imported calibration should be loaded for the device"
        )
        XCTAssertEqual(loaded.scale, 0.0291, accuracy: 1e-9)
        XCTAssertEqual(loaded.axisSigns, [1, -1, 1])
        XCTAssertEqual(loaded.source, "offline-fit")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fileURL.path),
            "the imported file must be moved away so it is not applied twice"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("gyro_calibration.imported.json").path
            )
        )
    }

    func testRejectsAnInvalidImportedCalibration() throws {
        let defaults = UserDefaults(suiteName: "mfx.gyro.import.bad.\(UUID().uuidString)")!
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-gyro-import-bad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = MFXGyroCalibrationResult(
            scale: 0.0291,
            residualDegrees: 5.0,  // above the 2 deg acceptance limit
            angleDegrees: 29.6,
            sampleCount: 180
        )
        let envelope = MFXGyroCalibrationStore.ImportEnvelope(device: "MFX-S-1", result: result)
        try JSONEncoder().encode(envelope).write(
            to: directory.appendingPathComponent(MFXGyroCalibrationStore.importFileName)
        )
        XCTAssertNil(MFXGyroCalibrationStore.importFromDocuments(in: directory, defaults: defaults))
        XCTAssertNil(MFXGyroCalibrationStore.load(device: "MFX-S-1", defaults: defaults))
    }

    /// A stored calibration with axis signs must reach the engine: the offline
    /// fit can resolve a chip axis convention that is not [+1, +1, +1].
    func testRecorderAppliesImportedAxisSigns() throws {
        let defaults = UserDefaults(suiteName: "mfx.gyro.apply.\(UUID().uuidString)")!
        let result = MFXGyroCalibrationResult(
            scale: 0.0291,
            residualDegrees: 0.5,
            angleDegrees: 29.0,
            sampleCount: 120,
            axisSigns: [-1, 1, -1],
            source: "offline-fit"
        )
        MFXGyroCalibrationStore.save(result, device: nil, defaults: defaults)
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient(), calibrationDefaults: defaults)
        XCTAssertTrue(recorder.engine.gyroscopeEnabled)
        XCTAssertEqual(recorder.engine.gyroscopeScale, 0.0291, accuracy: 1e-9)
        XCTAssertEqual(recorder.engine.gyroscopeAxisSigns, [-1, 1, -1])
    }

    /// The controlled-roll fit also carries per-axis accelerometer gains:
    /// without them a rotated sensor leaves a constant projected residual and
    /// the settle detector never re-arms (12-28 gyro-on capture: 0 reps).
    func testAccelerometerAxisGainsReachEngine() throws {
        let defaults = UserDefaults(suiteName: "mfx.gyro.gains.\(UUID().uuidString)")!
        let result = MFXGyroCalibrationResult(
            scale: 0.05825,
            residualDegrees: 0.2886,
            angleDegrees: 94.76,
            sampleCount: 683,
            axisSigns: [1, 1, 1],
            biasLSB: [26.184, -2.318, -0.522],
            accelerometerAxisGains: [1.1143, 1, 1],
            source: "offline-fit"
        )
        XCTAssertTrue(result.isValid)
        MFXGyroCalibrationStore.save(result, device: nil, defaults: defaults)
        let recorder = MFXSessionRecorder(bleClient: MFXBLEClient(), calibrationDefaults: defaults)
        XCTAssertEqual(recorder.engine.accelerometerAxisGains, [1.1143, 1, 1])
        XCTAssertEqual(recorder.engine.gyroscopeScale, 0.05825, accuracy: 1e-9)

        // Out-of-range gains are rejected rather than applied.
        XCTAssertFalse(MFXGyroCalibrationResult(
            scale: 0.05825, residualDegrees: 0.29, angleDegrees: 94.76,
            accelerometerAxisGains: [3.0, 1, 1]
        ).isValid)
        // Old calibration files (no gains field) keep identity gains.
        let old = MFXGyroCalibrationResult(
            scale: 0.05825, residualDegrees: 0.29, angleDegrees: 94.76
        )
        XCTAssertNil(old.accelerometerAxisGains)
        XCTAssertTrue(old.isValid)
    }

    /// A controlled roll on the bar reaches ~90°, which is a better pose than
    /// the in-app 30° tilt. The old 60° cap rejected exactly this calibration
    /// (real 12-27 capture: scale 0.05825, angle 94.76°, residual 0.29°).
    func testAcceptsA90DegreeRollCalibration() {
        let result = MFXGyroCalibrationResult(
            scale: 0.05825,
            residualDegrees: 0.2886,
            angleDegrees: 94.76,
            sampleCount: 683,
            axisSigns: [1, 1, 1],
            biasLSB: [26.184, -2.318, -0.522],
            source: "offline-fit"
        )
        XCTAssertTrue(result.isValid)
        // Absurd angles / residuals must still be rejected.
        XCTAssertFalse(MFXGyroCalibrationResult(
            scale: 0.05825, residualDegrees: 0.29, angleDegrees: 130
        ).isValid)
        XCTAssertFalse(MFXGyroCalibrationResult(
            scale: 0.05825, residualDegrees: 2.5, angleDegrees: 94.76
        ).isValid)
    }
}
