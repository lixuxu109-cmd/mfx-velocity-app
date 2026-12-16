import Foundation
import MFXCore

// Standalone verification runner for machines where `swift test` / XCTest is
// not available (no full Xcode). It mirrors the XCTest suite in
// Tests/MFXAppTests and drives the real pipeline:
//
//   accelerometer packets → MFXMotionEngine → MFXSessionRecorder → reps / CSV
//
//   swift run VerifyCore

// MARK: — Assertions —

var checks = 0
var failures: [(name: String, detail: String)] = []
var failedAssertNames: [String] = []

@inline(never) func assert(_ cond: Bool, _ name: String, _ detail: String = "") {
    checks += 1
    if !cond { failures.append((name, detail)); failedAssertNames.append(name) }
}

func ne(_ a: Double, _ b: Double, _ tol: Double) -> Bool { return abs(a - b) <= tol }

func makeRecorder() -> MFXSessionRecorder {
    MFXSessionRecorder(bleClient: MFXBLEClient())
}

/// Deterministic frame clock so a synthetic stream advances at its real rate
/// instead of as fast as the loop runs.
var fakeTime: TimeInterval = 0
/// Incrementing packet counter so the recorder's device clock advances.
var fakeCounter: UInt16 = 0

func useDeterministicClock(_ r: MFXSessionRecorder) {
    fakeTime = 0
    r.clock = { fakeTime }
}

func feedDemo(_ seconds: Double, into r: MFXSessionRecorder, samplesPerSecond: Double = 25) {
    let step = 1.0 / samplesPerSecond
    var t = 0.0
    while t < seconds {
        let sample = MFXDemoPlayback.sample(at: t)
        fakeTime = t
        fakeCounter &+= 1
        r.simulate(MFXProtocol.encodeAccelerometer(
            counter: fakeCounter, x: sample.x, y: sample.y, z: sample.z
        ))
        t += step
    }
}

func feedQuiet(_ packets: Int, into r: MFXSessionRecorder) {
    let gravity = MFXDemoPlayback.restingGravity
    var t = fakeTime
    for _ in 0..<packets {
        t += 0.04
        fakeTime = t
        fakeCounter &+= 1
        r.simulate(MFXProtocol.encodeAccelerometer(
            counter: fakeCounter, x: gravity[0], y: gravity[1], z: gravity[2]
        ))
    }
}

func runBlock(_ name: String, _ block: () -> Void) {
    let before = failures.count
    block()
    if failures.count == before {
        print("    PASS")
    } else {
        print("    FAIL(\(failures.count - before))")
        for f in failures.dropFirst(before) {
            print("      FAIL: name=\(f.name) detail=\(f.detail)")
        }
    }
}

// MARK: — Protocol —

runBlock("protocol-decode", {
    // First packet of a real capture.
    let packet = Data([
        0xeb, 0x50, 0x01, 0xfa, 0x31, 0xf6, 0x9f, 0x20,
        0x31, 0x17, 0xd1, 0x00, 0xbf, 0x3e, 0x30, 0x17,
        0xd0, 0x00, 0xc0, 0x3e
    ])
    guard let decoded = MFXProtocol.decodeAccelerometer(packet) else {
        assert(false, "protocol-decode", "decode")
        return
    }
    assert(decoded.counter == 20715, "protocol-decode", "counter")
    assert(ne(decoded.x, 3446, 0.0001), "protocol-decode", "x")
    assert(ne(decoded.y, -698, 0.0001), "protocol-decode", "y")
    assert(ne(decoded.z, 13492.6667, 0.0001), "protocol-decode", "z")
    assert(ne(decoded.magnitude, 13943.5, 1.0), "protocol-decode", "magnitude")
    assert(MFXProtocol.decodeAccelerometer(packet.prefix(19)) == nil, "protocol-decode", "short")
})

runBlock("protocol-roundtrip", {
    let data = MFXProtocol.encodeAccelerometer(counter: 7, x: -5400, y: 500, z: 6400)
    guard let decoded = MFXProtocol.decodeAccelerometer(data) else {
        assert(false, "protocol-roundtrip", "decode")
        return
    }
    assert(data.count == 20, "protocol-roundtrip", "length")
    assert(decoded.counter == 7, "protocol-roundtrip", "counter")
    assert(ne(decoded.x, -5400, 0.0001), "protocol-roundtrip", "x")
    assert(ne(decoded.y, 500, 0.0001), "protocol-roundtrip", "y")
    assert(ne(decoded.z, 6400, 0.0001), "protocol-roundtrip", "z")
})

// MARK: — Packet clock —

runBlock("packet-clock-wrap-gap", {
    // MFX-S-004666 firmware 2.12: high byte stays 0x50, low byte wraps at
    // 256. Losing the 0x50FF packet across the wrap must still count as two
    // intervals, not one (0x50FE → 0x5000).
    let clock = MFXPacketClock(initialInterval: 0.03)
    _ = clock.step(counter: 0x50FE, arrival: 0)
    let t = clock.step(counter: 0x5000, arrival: 0.06) ?? -1
    assert(ne(t, clock.packetInterval * 2, 0.02), "packet-clock-wrap-gap", "two intervals after drop")
    assert(t > clock.packetInterval * 1.5, "packet-clock-wrap-gap", "not compressed to one interval")
})

// MARK: — Engine —

runBlock("engine-quiet-no-rep", {
    let engine = MFXMotionEngine()
    var reps = 0
    engine.onRep = { _ in reps += 1 }
    let gravity = MFXDemoPlayback.restingGravity
    for index in 0..<300 {
        let packet = MFXProtocol.AccelerometerPacket(
            counter: UInt16(index), x: gravity[0], y: gravity[1], z: gravity[2]
        )
        engine.ingest(packet, at: Double(index) * 0.04)
    }
    assert(reps == 0, "engine-quiet-no-rep", "reps")
    assert(engine.isCalibrated, "engine-quiet-no-rep", "calibrated")
    assert(engine.isArmed, "engine-quiet-no-rep", "armed")
})

runBlock("engine-synthetic-squat", {
    let engine = MFXMotionEngine()
    var records: [MFXRepRecord] = []
    engine.onRep = { records.append($0) }
    let step = 1.0 / 25.0
    var t = 0.0
    var counter: UInt16 = 0
    while t < MFXDemoPlayback.cycle + 1.5 {
        let sample = MFXDemoPlayback.sample(at: t)
        counter &+= 1
        engine.ingest(MFXProtocol.AccelerometerPacket(
            counter: counter, x: sample.x, y: sample.y, z: sample.z
        ), at: t)
        t += step
    }
    assert(records.count == 1, "engine-synthetic-squat", "count")
    guard let rep = records.first else { return }
    assert(rep.distance > 0.25 && rep.distance < 1.2, "engine-synthetic-squat", "rom")
    assert(rep.meanVelocity > 0.05, "engine-synthetic-squat", "mean")
    assert(rep.peakVelocity >= rep.meanVelocity, "engine-synthetic-squat", "peak")
})

runBlock("engine-one-rep-at-a-time", {
    let engine = MFXMotionEngine()
    var records: [MFXRepRecord] = []
    engine.onRep = { records.append($0) }
    let step = 1.0 / 25.0
    var t = 0.0
    var counter: UInt16 = 0
    while t < MFXDemoPlayback.cycle * 2 + 1.5 {
        let sample = MFXDemoPlayback.sample(at: t)
        counter &+= 1
        engine.ingest(MFXProtocol.AccelerometerPacket(
            counter: counter, x: sample.x, y: sample.y, z: sample.z
        ), at: t)
        t += step
    }
    assert(records.count == 2, "engine-one-rep-at-a-time", "count")
    assert(records.map(\.index) == [1, 2], "engine-one-rep-at-a-time", "indices")
})

// MARK: — Recorder wiring —

runBlock("recorder-frames", {
    let r = makeRecorder()
    useDeterministicClock(r)
    feedQuiet(60, into: r)
    assert(r.frameCount == 60, "recorder-frames", "count")
    assert(r.isCalibrated, "recorder-frames", "calibrated")
    assert(!r.recentVelocities.isEmpty, "recorder-frames", "history")
})

runBlock("recorder-rep", {
    let r = makeRecorder()
    useDeterministicClock(r)
    feedDemo(MFXDemoPlayback.cycle + 2.0, into: r)
    assert(r.frameCount > 100, "recorder-rep", "frames")
    assert(r.reps.count == 1, "recorder-rep", "count")
    guard let rep = r.reps.first else { return }
    assert(rep.distance > 0.05, "recorder-rep", "rom")
    assert(rep.peakVelocity > 0, "recorder-rep", "peak")
    assert(rep.duration > 0, "recorder-rep", "duration")
})

runBlock("recorder-quiet", {
    let r = makeRecorder()
    useDeterministicClock(r)
    feedQuiet(400, into: r)
    assert(r.reps.isEmpty, "recorder-quiet", "no-reps")
})

runBlock("recorder-reset", {
    let r = makeRecorder()
    useDeterministicClock(r)
    feedDemo(MFXDemoPlayback.cycle + 2.0, into: r)
    assert(!r.reps.isEmpty, "recorder-reset", "precondition")
    r.reset()
    assert(r.reps.isEmpty, "recorder-reset", "reps")
    assert(r.frameCount == 0, "recorder-reset", "frames")
    assert(r.peakVelocity == 0, "recorder-reset", "peak")
    assert(!r.isCalibrated, "recorder-reset", "calibration")
})

runBlock("rep-trace", {
    let engine = MFXMotionEngine()
    var records: [MFXRepRecord] = []
    engine.onRep = { records.append($0) }
    let step = 1.0 / 25.0
    var t = 0.0
    var counter: UInt16 = 0
    while t < MFXDemoPlayback.cycle + 1.0 {
        let sample = MFXDemoPlayback.sample(at: t)
        counter &+= 1
        engine.ingest(MFXProtocol.AccelerometerPacket(
            counter: counter, x: sample.x, y: sample.y, z: sample.z
        ), at: t)
        t += step
    }
    guard let rep = records.first else {
        assert(false, "rep-trace", "no-rep")
        return
    }
    assert(rep.waveform.count >= 12, "rep-trace", "samples")
    assert(ne(rep.waveform.first?.timeOffset ?? -1, 0, 0.0001), "rep-trace", "starts-at-zero")
    let times = rep.waveform.map(\.timeOffset)
    assert(times == times.sorted(), "rep-trace", "chronological")
    assert(ne(rep.waveform.map(\.velocity).max() ?? 0, rep.peakVelocity, 0.0001), "rep-trace", "peak")
    assert(rep.descentDriveCycles == 1, "rep-trace", "cycles")
    assert((rep.waveform.map { abs($0.acceleration) }.max() ?? 0) < 30, "rep-trace", "accel-scale")
})

runBlock("recorder-archive", {
    let r = makeRecorder()
    useDeterministicClock(r)
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("mfx-verify-archive-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    do {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    } catch {
        assert(false, "recorder-archive", "mkdir \(error)")
        return
    }
    r.archiveBaseDirectory = base
    feedDemo(MFXDemoPlayback.cycle + 2.0, into: r)

    guard let url = r.lastArchiveURL else {
        assert(false, "recorder-archive", "no-url")
        return
    }
    assert(url.path.contains("sessions/"), "recorder-archive", "directory")
    let rows = (try? String(contentsOf: url, encoding: .utf8).split(separator: "\n")) ?? []
    assert(rows.count == r.reps.count + 1, "recorder-archive", "rows")
    assert(rows.first.map(String.init) == MFXSessionArchive.csvHeader, "recorder-archive", "header")

    // JSON sidecar with the full trace.
    let sidecars = (try? FileManager.default.contentsOfDirectory(
        at: url.deletingLastPathComponent(),
        includingPropertiesForKeys: nil
    ))?.filter { $0.pathExtension == "json" } ?? []
    assert(sidecars.count == 1, "recorder-archive", "json")
    if let jsonURL = sidecars.first,
       let payload = try? JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any] {
        assert(payload["schema"] as? Int == MFXSessionArchive.jsonSchemaVersion, "recorder-archive", "schema")
        let jsonReps = payload["reps"] as? [[String: Any]] ?? []
        assert(jsonReps.count == r.reps.count, "recorder-archive", "json-reps")
        assert(!(jsonReps.first?["samples"] as? [[String: Any]] ?? []).isEmpty, "recorder-archive", "samples")
    } else {
        assert(false, "recorder-archive", "json-read")
    }
})

runBlock("recorder-csv", {
    let r = makeRecorder()
    useDeterministicClock(r)
    feedDemo(MFXDemoPlayback.cycle + 2.0, into: r)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("mfx-verify-\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try r.exportCSV(to: directory)
        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
        assert(lines.count == r.reps.count + 1, "recorder-csv", "rows")
        assert(lines.first?.hasPrefix("rep,timestamp") == true, "recorder-csv", "header")
    } catch {
        assert(false, "recorder-csv", "threw \(error)")
    }
})

// MARK: — Summary —

print("\n=== Results ===")
print("Assertions attempted: \(checks)")
print("Assertion failures: \(failures.count)")
if failures.isEmpty {
    print("ALL TESTS PASSED")
    exit(0)
} else {
    for f in failures {
        print("  FAIL: block=\(f.name) check=\(f.detail)")
    }
    print("Failed assertion names: \(failedAssertNames)")
    exit(1)
}
