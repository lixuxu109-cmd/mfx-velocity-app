import Foundation
import MFXCore

// Standalone verification runner for machines where `swift test` / XCTest is
// not available (no full Xcode). Mirrors the XCTest suite in
// Tests/MFXAppTests and runs the same assertions against the real
// client → parser → recorder pipeline.
//
//   swift run VerifyCore

// MARK: — Assertions —

var failures: [(name: String, detail: String)] = []
var failedAssertNames: [String] = []

@inline(never) func assert(_ cond: Bool, _ name: String, _ detail: String = "") {
    if !cond { failures.append((name, detail)); failedAssertNames.append(name) }
}

func ne(_ a: Double, _ b: Double, _ tol: Double) -> Bool { return abs(a - b) <= tol }

func feedFrame(_ vel: Double, _ disp: Double, into r: MFXSessionRecorder) {
    r.simulate(MFXDemoPlayback.frame(velocity: vel, displacement: disp))
}

func feedRest(into r: MFXSessionRecorder, n: Int = 5) {
    for _ in 0..<n { feedFrame(0.0, 0.0, into: r) }
}

func makeRecorder() -> MFXSessionRecorder {
    MFXSessionRecorder(bleClient: MFXBLEClient())
}

func runBlock(_ name: String, _ block: () -> Void) {
    block()
    let rel = failures.filter { $0.name == name || $0.detail == name }
    if rel.isEmpty {
        print("    PASS")
    } else {
        print("    FAIL(\(rel.count))")
        for f in rel {
            print("      FAIL: name=\(f.name) detail=\(f.detail)")
        }
    }
}

// MARK: — Run tests —

runBlock("complete-rep", {
    let r = makeRecorder()
    feedFrame(0.4, 0.05, into: r)
    feedFrame(0.8, 0.20, into: r)
    feedFrame(0.6, 0.35, into: r)
    feedFrame(-0.3, 0.03, into: r)
    feedRest(into: r)
    assert(r.reps.count == 1, "complete-rep", "reps.count")
    guard let rep = r.reps.first else { return }
    assert(rep.index == 1, "complete-rep", "index")
    assert(ne(rep.peakVelocity, 0.8, 0.0001), "complete-rep", "peak")
    // Mean of concentric velocities: (0.4 + 0.8 + 0.6) / 3
    assert(ne(rep.meanVelocity, 0.6, 0.0001), "complete-rep", "mean")
    // Range of motion = deepest displacement
    assert(ne(rep.distance, 0.35, 0.0001), "complete-rep", "distance")
    assert(rep.duration >= 0, "complete-rep", "duration")
})

runBlock("range-of-motion", {
    let r = makeRecorder()
    feedFrame(0.5, 0.10, into: r)
    feedFrame(0.7, 0.30, into: r)
    feedFrame(0.2, 0.12, into: r)
    feedRest(into: r)
    assert(r.reps.count == 1, "range-of-motion", "reps")
    guard let rep = r.reps.first else { return }
    assert(ne(rep.distance, 0.30, 0.0001), "range-of-motion", "distance")
    assert(ne(rep.peakVelocity, 0.7, 0.0001), "range-of-motion", "peak")
})

runBlock("multiple-reps", {
    let r = makeRecorder()
    for i in 1...3 {
        feedFrame(0.5, Double(i) * 0.1, into: r)
        feedRest(into: r)
    }
    assert(r.reps.count == 3, "multiple-reps", "count")
    assert(r.reps.map { $0.index } == [1, 2, 3], "multiple-reps", "indices")
})

runBlock("no-rep-noise", {
    let r = makeRecorder()
    feedFrame(0.0, 0.01, into: r)
    feedFrame(0.0, -0.005, into: r)
    feedFrame(0.0, 0.001, into: r)
    assert(r.reps.count == 0, "no-rep-noise", "threshold")
})

runBlock("dwell", {
    let r = makeRecorder()
    feedFrame(0.5, 0.05, into: r)
    for _ in 0..<4 { feedFrame(0.0, 0.0, into: r) }
    assert(r.reps.count == 0, "dwell", "premature-end")
    feedRest(into: r, n: 1)
    assert(r.reps.count == 1, "dwell", "ends-after-dwell")
})

runBlock("spike", {
    let r = makeRecorder()
    feedFrame(0.4, 0.10, into: r)
    feedFrame(0.4, 0.20, into: r)
    feedFrame(0.4, 0.30, into: r)
    feedFrame(20.0, 0.40, into: r)
    feedFrame(0.4, 0.50, into: r)
    feedRest(into: r)
    assert(r.reps.count == 1, "spike", "reps")
    guard let rep = r.reps.first else { return }
    assert(ne(rep.meanVelocity, 0.4, 0.0001), "spike", "mean")
    assert(ne(rep.peakVelocity, 0.4, 0.0001), "spike", "peak")
})

runBlock("demo-playback", {
    let r = makeRecorder()
    let step = 1.0 / MFXDemoPlayback.sampleRate
    var t = 0.0
    while t < 7.0 {
        let sample = MFXDemoPlayback.sample(at: t)
        feedFrame(sample.velocity, sample.displacement, into: r)
        t += step
    }
    assert(r.reps.count == 2, "demo-playback", "two-reps")
    for rep in r.reps {
        assert(rep.peakVelocity > 0.3 && rep.peakVelocity < 1.2, "demo-playback", "peak-range")
        assert(ne(rep.distance, 0.55, 0.02), "demo-playback", "rom")
    }
})

// MARK: — Summary —

print("\n=== Results ===")
let total = 22
print("Assertions attempted: \(total)")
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
