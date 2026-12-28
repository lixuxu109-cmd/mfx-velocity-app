import Foundation
import MFXCore

// Replay an App session JSON (raw EA03/EA04 packets) through the full
// recorder → engine pipeline, for checking a fix against a recorded session.
//
// Positional usage (unchanged; options may appear before, after, or between
// these positionals without shifting them):
//   MFXReplay <session.json> [gyroScale] [gyroEnabled 0/1] [dumpIndex]
//            [gyroAxisSigns x,y,z] [gyroOrderShift]
//
// Options:
//   --travel-scale N            integrated travel scale (default 1.0)
//   --mode horizontal|vertical  engine axis (default vertical, i.e. the squat
//                               behaviour of every earlier build; horizontal
//                               is the sled-push mode)
//   --continuous 0|1            override continuousRepsEnabled
//   --concentric-first 0|1      override concentricFirstAllowed
//   --accel-gains x,y,z         per-axis accelerometer gains
//   --settle-quiet N            settleQuietTime in seconds
//   --arming-quiet N            armingQuietTime in seconds
//   --quiet-threshold N         quietThreshold in LSB
//   --recorded-config           replay using provenance.measurementConfig
//                               (fails on archives that do not carry it)
//   --json                      print one machine-readable JSON object
//   --debug                     engine debug events to stderr
//   --discards                  print discard events (human output)
//   --help, -h                  print this usage
//   --                          end option parsing; the rest is positional
//
// `--json` is what the accuracy bench uses so engine results never have to be
// scraped. When a switch is not passed the engine's own default applies
// (continuousRepsEnabled is off by default after the 2026-12-15b regression).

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

func optionError(_ message: String) -> Never {
    FileHandle.standardError.write(Data(message.utf8))
    exit(2)
}

struct ReplayOptions {
    var positional: [String] = []
    var travelScale = 1.0
    var motionMode = MFXMotionMode.vertical
    var json = false
    var debug = false
    var wantsHelp = false
    var showDiscards = false
    var continuous: Bool?
    var concentricFirst: Bool?
    var accelGains: [Double]?
    var settleQuiet: Double?
    var armingQuiet: Double?
    var quietThreshold: Double?
    var travelScaleSpecified = false
    var motionModeSpecified = false
    var recordedConfig = false
}

// Parse options and positionals in one pass so option order never shifts the
// positional slots. Every value-taking option consumes exactly the next
// token (which must be a valid value for that option); anything else starting
// with `--` is an unknown option rather than a surprise positional.
func parseReplayOptions(_ argv: [String]) -> ReplayOptions {
    var options = ReplayOptions()
    var index = 0

    func nextValue(for flag: String, _ requirement: String) -> String {
        guard index + 1 < argv.count else {
            optionError("\(flag) \(requirement)\n")
        }
        index += 1
        return argv[index]
    }

    func finiteNumber(for flag: String, _ value: String) -> Double {
        guard let number = Double(value), number.isFinite else {
            optionError("\(flag) requires a number\n")
        }
        return number
    }

    while index < argv.count {
        let arg = argv[index]
        switch arg {
        case "--":
            options.positional.append(contentsOf: argv[(index + 1)...])
            index = argv.count
            continue
        case "--json":
            options.json = true
        case "--debug":
            options.debug = true
        case "--help", "-h":
            options.wantsHelp = true
        case "--discards":
            options.showDiscards = true
        case "--travel-scale":
            let raw = nextValue(for: arg, "requires a positive number")
            guard let value = Double(raw), value.isFinite, value > 0 else {
                optionError("--travel-scale requires a positive number\n")
            }
            options.travelScale = value
            options.travelScaleSpecified = true
        case "--mode":
            let raw = nextValue(for: arg, "requires horizontal or vertical")
            guard let mode = MFXMotionMode(rawValue: raw.lowercased()) else {
                optionError("--mode requires horizontal or vertical\n")
            }
            options.motionMode = mode
            options.motionModeSpecified = true
        case "--recorded-config":
            options.recordedConfig = true
        case "--continuous", "--concentric-first":
            let raw = nextValue(for: arg, "requires 0 or 1")
            guard raw == "0" || raw == "1" else {
                optionError("\(arg) requires 0 or 1\n")
            }
            if arg == "--continuous" {
                options.continuous = (raw == "1")
            } else {
                options.concentricFirst = (raw == "1")
            }
        case "--accel-gains":
            let raw = nextValue(for: arg, "requires x,y,z")
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            var gains: [Double] = []
            if parts.count == 3 {
                for part in parts {
                    guard let value = Double(String(part)), value.isFinite else {
                        gains = []
                        break
                    }
                    gains.append(value)
                }
            }
            guard gains.count == 3 else {
                optionError("--accel-gains requires x,y,z\n")
            }
            options.accelGains = gains
        case "--settle-quiet":
            options.settleQuiet = finiteNumber(
                for: arg, nextValue(for: arg, "requires a number")
            )
        case "--arming-quiet":
            options.armingQuiet = finiteNumber(
                for: arg, nextValue(for: arg, "requires a number")
            )
        case "--quiet-threshold":
            options.quietThreshold = finiteNumber(
                for: arg, nextValue(for: arg, "requires a number")
            )
        default:
            if arg.hasPrefix("--") {
                optionError("unknown option \(arg)\n")
            }
            options.positional.append(arg)
        }
        index += 1
    }
    return options
}

let options = parseReplayOptions(Array(CommandLine.arguments.dropFirst()))
let jsonMode = options.json
let usage = """
usage: MFXReplay <session.json> [gyroScale] [gyroEnabled 0/1] [dumpIndex] [gyroAxisSigns x,y,z] [gyroOrderShift] [options]
options (any order, before/after/interleaved with the positionals):
  --travel-scale N            integrated travel scale (default 1.0)
  --mode horizontal|vertical  engine axis (default vertical)
  --continuous 0|1            override continuousRepsEnabled
  --concentric-first 0|1      override concentricFirstAllowed
  --accel-gains x,y,z         per-axis accelerometer gains
  --settle-quiet N            settleQuietTime in seconds (default 1.2)
  --arming-quiet N            armingQuietTime in seconds (default 0.6)
  --quiet-threshold N         quietThreshold in LSB (default 800)
  --recorded-config           replay using provenance.measurementConfig; fails on old archives
  --json                      print one machine-readable JSON object
  --debug                     engine debug events to stderr
  --discards                  print discard events (human output only)
  --help, -h                  print this usage
  --                          end option parsing; the rest is positional

"""
if options.wantsHelp || options.positional.isEmpty {
    FileHandle.standardOutput.write(Data(usage.utf8))
    exit(options.wantsHelp ? 0 : 2)
}
let positionals = options.positional
guard let inputData = try? Data(contentsOf: URL(fileURLWithPath: positionals[0])),
      let root = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any],
      let raw = root["raw"] as? [[String: Any]] else {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}

let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())

// `--recorded-config` is an exact-replay path: it refuses to guess a config
// for old archives, and it refuses to mix the recorded config with overrides.
// That keeps "same raw + same recorded config" reproducible without silently
// changing one field while reporting another.
var recordedConfiguration: MFXMeasurementConfiguration?
if options.recordedConfig {
    guard positionals.count == 1 else {
        optionError("--recorded-config takes only the session path as a positional\n")
    }
    let conflicts: [String] = [
        options.travelScaleSpecified ? "--travel-scale" : nil,
        options.motionModeSpecified ? "--mode" : nil,
        options.continuous != nil ? "--continuous" : nil,
        options.concentricFirst != nil ? "--concentric-first" : nil,
        options.accelGains != nil ? "--accel-gains" : nil,
        options.settleQuiet != nil ? "--settle-quiet" : nil,
        options.armingQuiet != nil ? "--arming-quiet" : nil,
        options.quietThreshold != nil ? "--quiet-threshold" : nil
    ].compactMap { $0 }
    guard conflicts.isEmpty else {
        optionError("--recorded-config cannot be combined with: \(conflicts.joined(separator: ", "))\n")
    }
    guard let provenance = root["provenance"] as? [String: Any],
          let object = provenance["measurementConfig"] as? [String: Any] else {
        optionError("--recorded-config: session has no provenance.measurementConfig (old archive; configuration unknown)\n")
    }
    do {
        let data = try JSONSerialization.data(withJSONObject: object)
        recordedConfiguration = try JSONDecoder().decode(
            MFXMeasurementConfiguration.self,
            from: data
        )
    } catch {
        optionError("--recorded-config: cannot decode provenance.measurementConfig: \(error)\n")
    }
}

let gyroOrderShift: Double
if let recordedConfiguration {
    do {
        try recorder.engine.apply(recordedConfiguration)
    } catch {
        optionError("--recorded-config: \(error.localizedDescription)\n")
    }
    gyroOrderShift = 0
} else {
    let inputScale = positionals.count > 1 ? (Double(positionals[1]) ?? 0.0305) : 0.0305
    let inputGyroEnabled = positionals.count > 2 ? (positionals[2] != "0") : true
    let inputSigns: [Double] = {
        guard positionals.count > 4 else { return [1, 1, 1] }
        let parts = positionals[4].split(separator: ",").compactMap { Double($0) }
        return parts.count == 3 ? parts : [1, 1, 1]
    }()
    gyroOrderShift = positionals.count > 5 ? (Double(positionals[5]) ?? 0) : 0

    recorder.engine.gyroscopeScale = inputScale
    recorder.engine.gyroscopeEnabled = inputGyroEnabled
    recorder.engine.gyroscopeAxisSigns = inputSigns
    recorder.engine.scale = options.travelScale
    recorder.engine.motionMode = options.motionMode

    // Optional engine switches that a validation manifest can override. When
    // the flag is absent the engine's own default applies.
    if let continuous = options.continuous {
        recorder.engine.continuousRepsEnabled = continuous
    }
    if let concentricFirst = options.concentricFirst {
        recorder.engine.concentricFirstAllowed = concentricFirst
    }
    if let settle = options.settleQuiet { recorder.engine.settleQuietTime = settle }
    if let arm = options.armingQuiet { recorder.engine.armingQuietTime = arm }
    if let quiet = options.quietThreshold { recorder.engine.quietThreshold = quiet }
    if let gains = options.accelGains { recorder.engine.accelerometerAxisGains = gains }
}

// Everything below reports the values actually active in the engine.
let scale = recorder.engine.gyroscopeScale
let gyroEnabled = recorder.engine.gyroscopeEnabled
let signs = recorder.engine.gyroscopeAxisSigns
let travelScale = recorder.engine.scale
let motionMode = recorder.engine.motionMode
let activeConfiguration = recordedConfiguration
    ?? MFXMeasurementConfiguration(engine: recorder.engine)
if options.debug {
    recorder.engine.debugEvent = { message in
        FileHandle.standardError.write(Data(("DEBUG " + message + "\n").utf8))
    }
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

let dumpIndex = positionals.count > 3 ? (Int(positionals[3]) ?? 0) : 0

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
            "configSource": recordedConfiguration == nil ? "flags" : "provenance",
            "measurementProfileID": activeConfiguration.measurementProfileID,
            "measurementConfigID": activeConfiguration.configID,
            "gyroScale": scale,
            "gyroEnabled": gyroEnabled,
            "gyroAxisSigns": signs,
            "gyroOrderShift": gyroOrderShift,
            "travelScale": travelScale,
            "motionMode": motionMode.rawValue,
            "continuousRepsEnabled": recorder.engine.continuousRepsEnabled,
            "concentricFirstAllowed": recorder.engine.concentricFirstAllowed,
            "accelerometerAxisGains": recorder.engine.accelerometerAxisGains,
            "rolloverMinimumDistance": recorder.engine.rolloverMinimumDistance,
            "rolloverQuietTopTime": recorder.engine.rolloverQuietTopTime,
            "rolloverQuietTopVelocityFraction": recorder.engine.rolloverQuietTopVelocityFraction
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
    if options.showDiscards {
        for event in discardEvents {
            let t = event["tS"] as? Double ?? 0
            print(String(format: "  discard t=%.2f %@", t, event["message"] as? String ?? ""))
        }
    }
}
