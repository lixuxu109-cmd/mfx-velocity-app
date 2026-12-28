import Foundation
import XCTest
@testable import MFXCore

#if os(macOS)
/// CLI-level regression tests for `MFXReplay`'s argument parsing.
///
/// They launch the built replay executable (`.build/debug/MFXReplay`) so the
/// real command line is exercised, then decode the `--json` payload and check
/// that option flags never shift or replace the positional arguments.
final class MFXReplayArgumentTests: XCTestCase {

    private struct ReplayResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private struct ReplaySummary: Decodable {
        struct Config: Decodable {
            let gyroScale: Double
            let gyroEnabled: Bool
            let gyroAxisSigns: [Double]
            let gyroOrderShift: Double
            let travelScale: Double
            let motionMode: String
            let continuousRepsEnabled: Bool
            let concentricFirstAllowed: Bool
            let configSource: String?
            let measurementProfileID: String?
            let measurementConfigID: String?
            let accelerometerAxisGains: [Double]?
        }
        struct Rep: Decodable {
            let index: Int
            let startS: Double?
            let endS: Double?
            let distanceM: Double
            let meanVelocityMps: Double
            let peakVelocityMps: Double
            let durationS: Double
        }
        let schema: Int
        let motionMode: String
        let config: Config
        let reps: [Rep]
    }

    private struct MissingReplayBinaryError: Error, CustomStringConvertible {
        let searched: [String]
        var description: String {
            "MFXReplay binary not found (searched: \(searched.joined(separator: ", "))). "
                + "Run `swift build --product MFXReplay` in the repo root first."
        }
    }

    // A tiny session JSON built from the first few real accelerometer/gyro
    // packets of bench/data/2026-12-15b/mfx_20261215_155337.json. The parser
    // tests only need a valid archive with a `raw` array; replaying real
    // packets keeps the recorder path exercised without touching the big
    // fixture on every process launch.
    private static let tinySessionJSON = """
    {
      "schema": 3,
      "device": {"model": "MFX-S-004666"},
      "startedAt": "2026-12-15T07:53:37Z",
      "savedAt": "2026-12-15T07:53:37Z",
      "reps": [],
      "raw": [
        {"arrival": 0, "counter": 20713, "hex": "e950011f5100ef08a11141fd4fc3a01140fd50c3", "kind": "a", "t": 0},
        {"arrival": 0.027813076972961426, "counter": 20714, "hex": "ea50a01140fd50c3a01140fd50c3e10bf1fd6fe6", "kind": "a", "t": 0.03125},
        {"arrival": 0.05679309368133545, "counter": 20715, "hex": "eb50210c01fe3fe6210c11feefe5310c21fedfe5", "kind": "a", "t": 0.0625},
        {"arrival": 0.05705904960632324, "counter": 235, "hex": "eb001a00ceff08000000c5fffdfffeffd0fffeff", "kind": "g", "t": 0.05705904960632324},
        {"arrival": 0.08808004856109619, "counter": 20716, "hex": "ec50510c21fe8fe5410c11fe5fe5410c11fe2fe5", "kind": "a", "t": 0.09375},
        {"arrival": 0.08838999271392822, "counter": 236, "hex": "ec00ffffd8fffbff0100d8fffbfffeffd6fffaff", "kind": "g", "t": 0.08838999271392822},
        {"arrival": 0.11829805374145508, "counter": 20717, "hex": "ed50510c01fe1fe5410cf1fd0fe5410cf1fd0fe5", "kind": "a", "t": 0.125},
        {"arrival": 0.11860299110412598, "counter": 237, "hex": "ed00f8ffccfff7fff7ffcbfff2fff7ffccfff0ff", "kind": "g", "t": 0.11860299110412598}
      ]
    }
    """

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/MFXAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private func replayBinary() throws -> URL {
        var searched: [String] = []
        let standard = repoRoot.appendingPathComponent(".build/debug/MFXReplay")
        searched.append(standard.path)
        if FileManager.default.isExecutableFile(atPath: standard.path) {
            return standard
        }
        // Some SwiftPM layouts materialize the binary under an explicit
        // triple instead of the `.build/debug` symlink.
        let buildDir = repoRoot.appendingPathComponent(".build", isDirectory: true)
        if let children = try? FileManager.default.contentsOfDirectory(
            at: buildDir, includingPropertiesForKeys: nil
        ) {
            for child in children {
                let candidate = child
                    .appendingPathComponent("debug", isDirectory: true)
                    .appendingPathComponent("MFXReplay")
                searched.append(candidate.path)
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        throw MissingReplayBinaryError(searched: searched)
    }

    private func makeTinySession() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-replay-args-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tiny_session.json")
        try Data(Self.tinySessionJSON.utf8).write(to: url)
        return url
    }

    /// Build a schema-3 archive from the existing real accelerometer fixture
    /// and attach the complete measurement snapshot. This lets the CLI prove
    /// that its recorded-config path and the explicit-flags path replay the
    /// same raw packets to the same reps.
    private func makeFixtureSessionWithRecordedConfig() throws
        -> (url: URL, config: MFXMeasurementConfiguration)
    {
        let config = MFXMeasurementConfiguration(engine: MFXMotionEngine())
        let provenance = MFXSessionProvenance(
            appVersion: "0.4.7",
            appBuild: "10",
            travelScale: config.travelScale,
            motionMode: config.motionMode,
            gyroscopeEnabled: config.gyroscopeEnabled,
            gyroscopeScale: config.gyroscopeScale,
            gyroscopeAxisSigns: config.gyroscopeAxisSigns,
            settleQuietTime: config.settleQuietTime,
            armingQuietTime: config.armingQuietTime,
            continuousRepsEnabled: config.continuousRepsEnabled,
            concentricFirstAllowed: config.concentricFirstAllowed,
            recordedAt: "2026-12-28T08:00:00Z",
            measurementConfig: config
        )
        let provenanceObject = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(provenance)
        )
        var raw: [[String: Any]] = []
        for frame in MFXReplayFixture.frames {
            guard let packet = MFXProtocol.decodeAccelerometer(frame.data) else { continue }
            raw.append([
                "t": frame.t,
                "arrival": frame.t,
                "kind": "a",
                "counter": Int(packet.counter),
                "hex": frame.data.map { String(format: "%02x", $0) }.joined()
            ])
        }
        XCTAssertFalse(raw.isEmpty)
        let payload: [String: Any] = [
            "schema": MFXSessionArchive.jsonSchemaVersion,
            "device": "MFX-S-004666",
            "motionMode": config.motionMode,
            "startedAt": "2026-12-28T08:00:00Z",
            "savedAt": "2026-12-28T08:01:00Z",
            "reps": [],
            "raw": raw,
            "provenance": provenanceObject
        ]
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mfx-replay-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("recorded_config.json")
        try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            .write(to: url)
        return (url, config)
    }

    private func runReplay(_ binary: URL, _ arguments: [String]) throws -> ReplayResult {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = repoRoot
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ReplayResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private func decodeSummary(_ result: ReplayResult) throws -> ReplaySummary {
        XCTAssertEqual(
            result.status, 0,
            "MFXReplay exited \(result.status)\nstderr: \(result.stderr)\nstdout: \(result.stdout.prefix(400))"
        )
        return try JSONDecoder().decode(ReplaySummary.self, from: Data(result.stdout.utf8))
    }

    // MARK: - Positional / option order independence

    func testDefaultsPreservedWhenNoOptionsPassed() throws {
        let session = try makeTinySession()
        let out = try decodeSummary(try runReplay(try replayBinary(), ["--json", session.path]))
        XCTAssertEqual(out.schema, 1)
        XCTAssertEqual(out.motionMode, "vertical")
        XCTAssertEqual(out.config.gyroScale, 0.0305, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
        XCTAssertEqual(out.config.travelScale, 1.0, accuracy: 1e-12)
        XCTAssertEqual(out.config.motionMode, "vertical")
        XCTAssertFalse(out.config.continuousRepsEnabled)
        XCTAssertFalse(out.config.concentricFirstAllowed)
        XCTAssertTrue(out.reps.isEmpty)
    }

    func testAccelGainsValueIsNotReadAsGyroSigns() throws {
        // The wild failure: `<session> <gyroScale> <gyroEnabled> --accel-gains
        // x,y,z` left the flag in positional slot 4, so the gains value was
        // parsed as gyroAxisSigns ([1.1143, 1, 1]). It must now stay [1, 1, 1].
        let session = try makeTinySession()
        let result = try runReplay(
            try replayBinary(),
            [session.path, "0.05825", "1", "--accel-gains", "1.1143,1,1", "--json"]
        )
        let out = try decodeSummary(result)
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
        XCTAssertEqual(out.config.travelScale, 1.0, accuracy: 1e-12)
        XCTAssertFalse(out.config.continuousRepsEnabled)
        XCTAssertFalse(out.config.concentricFirstAllowed)
    }

    func testAccelGainsFlagBeforePositionalsKeepsAllPositionals() throws {
        let session = try makeTinySession()
        let result = try runReplay(
            try replayBinary(),
            [
                "--accel-gains", "1.1143,1,1", "--continuous", "1",
                session.path, "0.05825", "1", "0", "1,1,1", "0", "--json"
            ]
        )
        let out = try decodeSummary(result)
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
        XCTAssertEqual(out.config.travelScale, 1.0, accuracy: 1e-12)
        XCTAssertTrue(out.config.continuousRepsEnabled)
        XCTAssertFalse(out.config.concentricFirstAllowed)
    }

    func testFlagsAfterDocumentedPositionals() throws {
        let session = try makeTinySession()
        let result = try runReplay(
            try replayBinary(),
            [
                session.path, "0.05825", "1", "0", "1,1,1", "0",
                "--accel-gains", "1.1143,1,1", "--json"
            ]
        )
        let out = try decodeSummary(result)
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
        XCTAssertFalse(out.config.continuousRepsEnabled)
        XCTAssertFalse(out.config.concentricFirstAllowed)
    }

    func testOptionsInterleavedEverywhereKeepPositionalSlots() throws {
        let session = try makeTinySession()
        let result = try runReplay(
            try replayBinary(),
            [
                "--json",
                "--accel-gains", "1.1143,1,1",
                session.path,
                "--travel-scale", "1.0",
                "--continuous", "1",
                "0.05825",
                "--mode", "vertical",
                "1",
                "--settle-quiet", "1.2",
                "0",
                "--arming-quiet", "0.6",
                "1,1,1",
                "--concentric-first", "1",
                "--quiet-threshold", "800",
                "0",
                "--debug", "--discards"
            ]
        )
        let out = try decodeSummary(result)
        XCTAssertEqual(out.schema, 1)
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
        XCTAssertEqual(out.config.travelScale, 1.0, accuracy: 1e-12)
        XCTAssertEqual(out.config.motionMode, "vertical")
        XCTAssertTrue(out.config.continuousRepsEnabled)
        XCTAssertTrue(out.config.concentricFirstAllowed)
    }

    func testModeTravelScaleAndGyroOrderShiftParsedFromAnyOrder() throws {
        let session = try makeTinySession()
        let out = try decodeSummary(try runReplay(
            try replayBinary(),
            [
                session.path,
                "--mode", "HORIZONTAL",
                "0.05825", "--travel-scale", "1.5",
                "1", "0",
                "--json", "1,1,1", "--accel-gains", "1.1143,1,1", "0"
            ]
        ))
        XCTAssertEqual(out.motionMode, "horizontal")
        XCTAssertEqual(out.config.motionMode, "horizontal")
        XCTAssertEqual(out.config.travelScale, 1.5, accuracy: 1e-12)
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
        XCTAssertEqual(out.config.gyroOrderShift, 0, accuracy: 1e-12)
    }

    func testDoubleDashEndsOptionParsing() throws {
        let session = try makeTinySession()
        let out = try decodeSummary(try runReplay(
            try replayBinary(),
            ["--json", "--", session.path, "0.05825", "1", "0", "1,1,1", "0"]
        ))
        XCTAssertEqual(out.config.gyroScale, 0.05825, accuracy: 1e-12)
        XCTAssertTrue(out.config.gyroEnabled)
        XCTAssertEqual(out.config.gyroAxisSigns, [1, 1, 1])
    }

    func testHelpExitsZeroAndMissingSessionExitsTwo() throws {
        let binary = try replayBinary()
        let help = try runReplay(binary, ["--help"])
        XCTAssertEqual(help.status, 0)
        XCTAssertTrue(help.stdout.contains("usage: MFXReplay"))

        let noArgs = try runReplay(binary, [])
        XCTAssertEqual(noArgs.status, 2)
        XCTAssertTrue((noArgs.stdout + noArgs.stderr).contains("usage: MFXReplay"))
    }

    // MARK: - Recorded measurement configuration

    func testRecordedConfigReplaysSameRepsAsExplicitFlags() throws {
        let fixture = try makeFixtureSessionWithRecordedConfig()
        let binary = try replayBinary()

        let recorded = try decodeSummary(try runReplay(
            binary,
            [fixture.url.path, "--recorded-config", "--json"]
        ))
        XCTAssertEqual(recorded.config.configSource, "provenance")
        XCTAssertEqual(recorded.config.measurementConfigID, fixture.config.configID)
        XCTAssertEqual(
            recorded.config.measurementProfileID,
            fixture.config.measurementProfileID
        )
        XCTAssertFalse(recorded.config.gyroEnabled)

        // Explicit flags with exactly the same effective configuration.
        let explicit = try decodeSummary(try runReplay(
            binary,
            [fixture.url.path, "0.0305", "0", "0", "1,1,1", "0", "--json"]
        ))
        XCTAssertEqual(explicit.config.configSource, "flags")
        XCTAssertEqual(explicit.config.measurementConfigID, fixture.config.configID)
        XCTAssertEqual(explicit.config.measurementProfileID, fixture.config.measurementProfileID)

        XCTAssertEqual(recorded.config.gyroScale, explicit.config.gyroScale, accuracy: 1e-12)
        XCTAssertEqual(recorded.config.gyroEnabled, explicit.config.gyroEnabled)
        XCTAssertEqual(recorded.config.gyroAxisSigns, explicit.config.gyroAxisSigns)
        XCTAssertEqual(recorded.config.travelScale, explicit.config.travelScale, accuracy: 1e-12)
        XCTAssertEqual(recorded.config.motionMode, explicit.config.motionMode)
        XCTAssertEqual(
            recorded.config.continuousRepsEnabled,
            explicit.config.continuousRepsEnabled
        )
        XCTAssertEqual(
            recorded.config.concentricFirstAllowed,
            explicit.config.concentricFirstAllowed
        )
        XCTAssertEqual(
            recorded.config.accelerometerAxisGains,
            explicit.config.accelerometerAxisGains
        )

        XCTAssertEqual(recorded.reps.count, explicit.reps.count)
        XCTAssertFalse(recorded.reps.isEmpty, "real fixture used for the replay must yield reps")
        for (lhs, rhs) in zip(recorded.reps, explicit.reps) {
            XCTAssertEqual(lhs.index, rhs.index)
            XCTAssertEqual(lhs.startS ?? 0, rhs.startS ?? 0, accuracy: 1e-12)
            XCTAssertEqual(lhs.endS ?? 0, rhs.endS ?? 0, accuracy: 1e-12)
            XCTAssertEqual(lhs.distanceM, rhs.distanceM, accuracy: 1e-12)
            XCTAssertEqual(lhs.meanVelocityMps, rhs.meanVelocityMps, accuracy: 1e-12)
            XCTAssertEqual(lhs.peakVelocityMps, rhs.peakVelocityMps, accuracy: 1e-12)
            XCTAssertEqual(lhs.durationS, rhs.durationS, accuracy: 1e-12)
        }
    }

    func testRecordedConfigFailsClosedOnOldArchiveAndConflictingOverrides() throws {
        let session = try makeTinySession()
        let binary = try replayBinary()

        let oldArchive = try runReplay(
            binary,
            [session.path, "--recorded-config", "--json"]
        )
        XCTAssertEqual(oldArchive.status, 2)
        XCTAssertTrue(
            oldArchive.stderr.contains("no provenance.measurementConfig"),
            oldArchive.stderr
        )

        let conflict = try runReplay(
            binary,
            [session.path, "--recorded-config", "--continuous", "1", "--json"]
        )
        XCTAssertEqual(conflict.status, 2)
        XCTAssertTrue(
            conflict.stderr.contains("--recorded-config cannot be combined with"),
            conflict.stderr
        )
        XCTAssertTrue(conflict.stderr.contains("--continuous"), conflict.stderr)
    }

    // MARK: - Invalid option values

    func testMissingOrInvalidOptionValuesExitTwoWithClearError() throws {
        let session = try makeTinySession()
        let binary = try replayBinary()
        let cases: [(args: [String], message: String)] = [
            (["--accel-gains"], "--accel-gains requires x,y,z"),
            (["--accel-gains", "1,2"], "--accel-gains requires x,y,z"),
            (["--accel-gains", "1,2,x"], "--accel-gains requires x,y,z"),
            (["--accel-gains", "1,2,3,4"], "--accel-gains requires x,y,z"),
            (["--continuous"], "--continuous requires 0 or 1"),
            (["--continuous", "2"], "--continuous requires 0 or 1"),
            (["--continuous", "true"], "--continuous requires 0 or 1"),
            (["--concentric-first"], "--concentric-first requires 0 or 1"),
            (["--concentric-first", "yes"], "--concentric-first requires 0 or 1"),
            (["--travel-scale"], "--travel-scale requires a positive number"),
            (["--travel-scale", "0"], "--travel-scale requires a positive number"),
            (["--travel-scale", "-1"], "--travel-scale requires a positive number"),
            (["--travel-scale", "abc"], "--travel-scale requires a positive number"),
            (["--mode"], "--mode requires horizontal or vertical"),
            (["--mode", "sideways"], "--mode requires horizontal or vertical"),
            (["--settle-quiet"], "--settle-quiet requires a number"),
            (["--settle-quiet", "abc"], "--settle-quiet requires a number"),
            (["--arming-quiet"], "--arming-quiet requires a number"),
            (["--arming-quiet", "nan"], "--arming-quiet requires a number"),
            (["--quiet-threshold"], "--quiet-threshold requires a number"),
            (["--quiet-threshold", "loud"], "--quiet-threshold requires a number"),
            (["--unknown-option", "1"], "unknown option --unknown-option")
        ]
        for testCase in cases {
            let result = try runReplay(binary, [session.path] + testCase.args + ["--json"])
            XCTAssertEqual(
                result.status, 2,
                "args \(testCase.args) should exit 2, got \(result.status); stdout: \(result.stdout.prefix(200))"
            )
            XCTAssertTrue(
                result.stderr.contains(testCase.message),
                "args \(testCase.args) stderr should contain '\(testCase.message)', got: \(result.stderr)"
            )
        }

        // Invalid values are rejected even when they appear before the session.
        let beforeSession = try runReplay(binary, ["--mode", "sideways", session.path, "--json"])
        XCTAssertEqual(beforeSession.status, 2)
        XCTAssertTrue(beforeSession.stderr.contains("--mode requires horizontal or vertical"))
    }
}
#endif
