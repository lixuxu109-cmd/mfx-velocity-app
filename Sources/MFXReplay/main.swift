import Foundation
import MFXCore

// Replay an App session JSON (raw EA03/EA04 packets) through the full
// recorder → engine pipeline, for checking a fix against a recorded session.
// Usage: MFXReplay <session.json> [gyroScale] [gyroEnabled 0/1] [dumpIndex]
//                  [gyroAxisSigns x,y,z] [gyroOrderShift]
//                  [--travel-scale 1.0] [--mode horizontal|vertical] [--json]
// `--json` prints one machine-readable JSON object instead of the human text;
// the accuracy bench uses it so engine results never have to be scraped.
// `--mode` picks the engine's integration axis (default vertical, i.e. the
// squat behaviour of every earlier build); horizontal is the sled-push mode.

extension Data {
    init?(hexString: String) {
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

var rawArgs = Array(CommandLine.arguments.dropFirst())
var travelScale = 1.0
if let flagIndex = rawArgs.firstIndex(of: "--travel-scale") {
    guard flagIndex + 1 < rawArgs.count,
          let value = Double(rawArgs[flagIndex + 1]),
          value > 0 else {
        FileHandle.standardError.write(Data("--travel-scale requires a positive number\n".utf8))
        exit(2)
    }
    travelScale = value
    rawArgs.removeSubrange(flagIndex...flagIndex + 1)
}
// `--mode horizontal|vertical`: which axis the engine integrates along. Set on
// the engine before the first packet, so the whole file is replayed in it.
var motionMode = MFXMotionMode.vertical
if let flagIndex = rawArgs.firstIndex(of: "--mode") {
    guard flagIndex + 1 < rawArgs.count,
          let mode = MFXMotionMode(rawValue: rawArgs[flagIndex + 1].lowercased()) else {
        FileHandle.standardError.write(
            Data("--mode requires horizontal or vertical\n".utf8)
        )
        exit(2)
    }
    motionMode = mode
    rawArgs.removeSubrange(flagIndex...flagIndex + 1)
}
let jsonMode = rawArgs.contains("--json")
let wantsHelp = rawArgs.contains("--help") || rawArgs.contains("-h")
let args = rawArgs.filter { $0 != "--json" && $0 != "--help" && $0 != "-h" }
let usage = "usage: MFXReplay <session.json> [gyroScale] [gyroEnabled 0/1] [dumpIndex] [gyroAxisSigns x,y,z] [gyroOrderShift] [--travel-scale 1.0] [--mode horizontal|vertical] [--continuous 0|1] [--concentric-first 0|1] [--json]\n"
if wantsHelp || args.isEmpty {
    FileHandle.standardOutput.write(Data(usage.utf8))
    exit(wantsHelp ? 0 : 2)
}
guard let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[0]))) as? [String: Any],
      let raw = root["raw"] as? [[String: Any]] else {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}
let scale = args.count > 1 ? (Double(args[1]) ?? 0.0305) : 0.0305
let gyroEnabled = args.count > 2 ? (args[2] != "0") : true
let signs: [Double] = {
    guard args.count > 4 else { return [1, 1, 1] }
    let parts = args[4].split(separator: ",").compactMap { Double($0) }
    return parts.count == 3 ? parts : [1, 1, 1]
}()

let gyroOrderShift = args.count > 5 ? (Double(args[5]) ?? 0) : 0

let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
recorder.engine.gyroscopeScale = scale
recorder.engine.gyroscopeEnabled = gyroEnabled
recorder.engine.gyroscopeAxisSigns = signs
recorder.engine.scale = travelScale
recorder.engine.motionMode = motionMode

// Optional engine switches that a validation manifest can override. When the
// flag is absent the engine's own default applies (continuousRepsEnabled is
// off by default after the 2026-12-15b regression).
var continuousOverride: Bool?
var concentricFirstOverride: Bool?
func boolFlag(_ name: String) -> Bool? {
    guard let flagIndex = rawArgs.firstIndex(of: name) else { return nil }
    guard flagIndex + 1 < rawArgs.count else {
        FileHandle.standardError.write(Data("\(name) requires 0 or 1\n".utf8))
        exit(2)
    }
    let value = rawArgs[flagIndex + 1]
    rawArgs.removeSubrange(flagIndex...flagIndex + 1)
    return value == "1"
}
continuousOverride = boolFlag("--continuous")
concentricFirstOverride = boolFlag("--concentric-first")
if let continuousOverride {
    recorder.engine.continuousRepsEnabled = continuousOverride
}
if let concentricFirstOverride {
    recorder.engine.concentricFirstAllowed = concentricFirstOverride
}
// Tuning experiments: override the quiet gates (defaults: settle 1.2 s, arm 0.6 s).
func numberFlag(_ name: String) -> Double? {
    guard let flagIndex = rawArgs.firstIndex(of: name) else { return nil }
    guard flagIndex + 1 < rawArgs.count, let value = Double(rawArgs[flagIndex + 1]) else {
        FileHandle.standardError.write(Data("\(name) requires a number\n".utf8))
        exit(2)
    }
    rawArgs.removeSubrange(flagIndex...flagIndex + 1)
    return value
}
if let settle = numberFlag("--settle-quiet") { recorder.engine.settleQuietTime = settle }
if let arm = numberFlag("--arming-quiet") { recorder.engine.armingQuietTime = arm }
if let quiet = numberFlag("--quiet-threshold") { recorder.engine.quietThreshold = quiet }
if rawArgs.contains("--debug") {
    recorder.engine.debugEvent = { message in
        FileHandle.standardError.write(Data(("DEBUG " + message + "\n").utf8))
    }
}
if let gainsIndex = rawArgs.firstIndex(of: "--accel-gains") {
    guard gainsIndex + 1 < rawArgs.count else {
        FileHandle.standardError.write(Data("--accel-gains requires x,y,z\n".utf8))
        exit(2)
    }
    let parts = rawArgs[gainsIndex + 1].split(separator: ",").compactMap { Double($0) }
    guard parts.count == 3 else {
        FileHandle.standardError.write(Data("--accel-gains requires x,y,z\n".utf8))
        exit(2)
    }
    recorder.engine.accelerometerAxisGains = parts
    rawArgs.removeSubrange(gainsIndex...gainsIndex + 1)
}
let archive = FileManager.default.temporaryDirectory
    .appendingPathComponent("mfx-replay-\(UUID().uuidString)", isDirectory: true)
try? FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
recorder.archiveBaseDirectory = archive

var fakeTime: TimeInterval = 0
recorder.clock = { fakeTime }

struct Event {
    let arrival: Double
    let kind: String
    let data: Data
    let sequence: Int
}
var events: [Event] = []
for (sequence, entry) in raw.enumerated() {
    guard let kind = entry["kind"] as? String,
          let hex = entry["hex"] as? String,
          let arrival = entry["arrival"] as? Double,
          let data = Data(hexString: hex) else { continue }
    events.append(Event(arrival: arrival, kind: kind, data: data, sequence: sequence))
}
events.sort {
    let lhs = $0.arrival + ($0.kind == "g" ? gyroOrderShift : 0)
    let rhs = $1.arrival + ($1.kind == "g" ? gyroOrderShift : 0)
    if lhs != rhs { return lhs < rhs }
    return $0.sequence < $1.sequence
}

// Optional diagnostics: MFXReplay also reports every discard reason with its
// session-relative time. The bench uses the reps; this is for tuning (why did
// a burst produce no rep?).
var discardEvents: [[String: Any]] = []
var lastDiscardSeen: String?
let firstArrival = events.first?.arrival ?? 0
for event in events {
    fakeTime = event.arrival
    if event.kind == "a" {
        recorder.simulate(event.data)
    } else {
        recorder.simulateGyroscope(event.data)
    }
    if let message = recorder.lastDiscardMessage, message != lastDiscardSeen {
        discardEvents.append(["tS": fakeTime - firstArrival, "message": message])
        lastDiscardSeen = message
    } else if recorder.lastDiscardMessage == nil {
        lastDiscardSeen = nil
    }
}

let dumpIndex = args.count > 3 ? (Int(args[3]) ?? 0) : 0

if jsonMode {
    let repObjects: [[String: Any]] = recorder.reps.map { rep in
        [
            "index": rep.index,
            "distanceM": rep.distance,
            "meanVelocityMps": rep.meanVelocity,
            "peakVelocityMps": rep.peakVelocity,
            "durationS": rep.duration,
            "waveformSamples": rep.waveform.count,
            "descentDriveCycles": rep.descentDriveCycles,
            "meanPropulsiveVelocityMps": rep.meanPropulsiveVelocity,
            "propulsiveTimeS": rep.propulsiveTime,
            "concentricFirst": rep.concentricFirst,
            "startS": rep.startTime.timeIntervalSince(recorder.sessionStartDate),
            "endS": rep.endTime.timeIntervalSince(recorder.sessionStartDate)
        ]
    }
    let payload: [String: Any] = [
        "schema": 1,
        "motionMode": motionMode.rawValue,
        "horizontalAxis": recorder.engine.horizontalAxis ?? NSNull(),
        "config": [
            "gyroScale": scale,
            "gyroEnabled": gyroEnabled,
            "gyroAxisSigns": signs,
            "gyroOrderShift": gyroOrderShift,
            "travelScale": travelScale,
            "motionMode": motionMode.rawValue,
            "continuousRepsEnabled": recorder.engine.continuousRepsEnabled,
            "concentricFirstAllowed": recorder.engine.concentricFirstAllowed
        ],
        "reps": repObjects,
        "discardReason": recorder.lastDiscardMessage ?? NSNull(),
        "discards": discardEvents
    ]
    let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
} else {
    print(String(format: "mode=%@ gyroScale=%.4f gyroEnabled=%@ travelScale=%.4f reps=%d discards=%@",
                 motionMode.rawValue, scale, gyroEnabled ? "1" : "0", travelScale,
                 recorder.reps.count, recorder.lastDiscardMessage ?? "-"))
    for rep in recorder.reps {
        print(String(format: "  rep %d dist=%.3f mean=%.3f peak=%.3f dur=%.2f samples=%d",
                     rep.index, rep.distance, rep.meanVelocity, rep.peakVelocity,
                     rep.duration, rep.waveform.count))
        if rep.index == dumpIndex {
            let w = rep.waveform
            var pos = [Double](repeating: 0, count: w.count)
            for i in 1..<w.count {
                pos[i] = pos[i-1] + 0.5 * (w[i-1].velocity + w[i].velocity) * (w[i].timeOffset - w[i-1].timeOffset)
            }
            let first = pos[0], last = pos[pos.count-1]
            let span = Double(max(pos.count-1, 1))
            let det = pos.enumerated().map { idx, val in val - (first + (last-first) * Double(idx)/span) }
            var valley = 0, bottom = 0, summit = 0, best = 0.0
            for i in 1..<det.count {
                if det[i] < det[valley] { valley = i }
                if valley < i {
                    let rise = det[i] - det[valley]
                    if rise > best { best = rise; bottom = valley; summit = i }
                }
            }
            print(String(format: "  dump rep %d bottom t=%.2f summit t=%.2f rise=%.3f ascent=%.2f",
                         rep.index, w[bottom].timeOffset, w[summit].timeOffset, best,
                         w[summit].timeOffset - w[bottom].timeOffset))
            for i in stride(from: max(0, bottom-5), to: min(w.count, summit+15), by: 2) {
                print(String(format: "    t=%.2f v=%.3f det=%.3f", w[i].timeOffset, w[i].velocity, det[i]))
            }
        }
    }
    if rawArgs.contains("--discards") {
        for event in discardEvents {
            let t = event["tS"] as? Double ?? 0
            print(String(format: "  discard t=%.2f %@", t, event["message"] as? String ?? ""))
        }
    }
}
