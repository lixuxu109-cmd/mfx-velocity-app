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
}
