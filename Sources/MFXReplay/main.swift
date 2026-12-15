import Foundation
import MFXCore

// Replay an App session JSON (raw EA03/EA04 packets) through the full
// recorder → engine pipeline, for checking a fix against a recorded session.
// Usage: MFXReplay <session.json> [gyroScale] [gyroEnabled 0/1]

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

let args = CommandLine.arguments
guard args.count >= 2,
      let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as? [String: Any],
      let raw = root["raw"] as? [[String: Any]] else {
    FileHandle.standardError.write(Data("usage: MFXReplay <session.json> [gyroScale] [gyroEnabled]\n".utf8))
    exit(2)
}
let scale = args.count > 2 ? (Double(args[2]) ?? 0.0305) : 0.0305
let gyroEnabled = args.count > 3 ? (args[3] != "0") : true
let signs: [Double] = {
    guard args.count > 5 else { return [1, 1, 1] }
    let parts = args[5].split(separator: ",").compactMap { Double($0) }
    return parts.count == 3 ? parts : [1, 1, 1]
}()

let gyroOrderShift = args.count > 6 ? (Double(args[6]) ?? 0) : 0

let recorder = MFXSessionRecorder(bleClient: MFXBLEClient())
recorder.engine.gyroscopeScale = scale
recorder.engine.gyroscopeEnabled = gyroEnabled
recorder.engine.gyroscopeAxisSigns = signs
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
}
var events: [Event] = []
for entry in raw {
    guard let kind = entry["kind"] as? String,
          let hex = entry["hex"] as? String,
          let arrival = entry["arrival"] as? Double,
          let data = Data(hexString: hex) else { continue }
    events.append(Event(arrival: arrival, kind: kind, data: data))
}
events.sort { ($0.arrival + ($0.kind == "g" ? gyroOrderShift : 0)) < ($1.arrival + ($1.kind == "g" ? gyroOrderShift : 0)) }

for event in events {
    fakeTime = event.arrival
    if event.kind == "a" {
        recorder.simulate(event.data)
    } else {
        recorder.simulateGyroscope(event.data)
    }
}

print(String(format: "gyroScale=%.4f gyroEnabled=%@ reps=%d discards=%@",
             scale, gyroEnabled ? "1" : "0",
             recorder.reps.count, recorder.lastDiscardMessage ?? "-"))
let dumpIndex = args.count > 4 ? (Int(args[4]) ?? 0) : 0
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
