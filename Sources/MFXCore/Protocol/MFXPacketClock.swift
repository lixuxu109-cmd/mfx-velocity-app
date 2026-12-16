import Foundation

/// Reconstructs a uniform sample clock from the sensor's packet counter.
///
/// Why: CoreBluetooth delivers notifications in bursts — the reference capture
/// has 769 of 1800 arrival deltas below 2 ms and gaps up to 135 ms — so
/// integrating acceleration on arrival timestamps (what the app did) is wrong
/// by several percent and can double-count or drop time. The sensor's own
/// 16-bit counter is the device clock: it increments once per packet, and the
/// average packet rate is measured over a window of recent arrivals.
///
/// The returned time is seconds since the first packet of the session; the
/// caller maps it to wall-clock dates through the timestamp of the first
/// packet. A repeat of the previous counter (duplicate notification) returns
/// nil so the caller can ignore it.
///
/// Counter width: the protocol describes a 16-bit counter, but the
/// MFX-S-004666 firmware 2.12 packets observed on 2026-12-15 keep the high
/// byte constant (`0x50` for EA03, `0x00` for EA04) and wrap only the low
/// byte every 256 packets. `step` accepts both conventions: a genuine 16-bit
/// wrap is a small forward delta (for example `0xFFFF → 0x0000`), while an
/// 8-bit wrap with dropped packets shows up as a near-`0xFF00` 16-bit delta
/// whose low byte preserves the true gap (for example `0x50FF → 0x5000` is
/// one interval, `0x50FE → 0x5000` is two). Treating all near-`0xFF00` jumps
/// as one packet would hide a dropped packet at the wrap.
///
/// Rate estimation: a plain "span / packets" over a sliding window is easy to
/// bias — one BLE delivery stall inflates the whole window, and the error then
/// rides into every later timestamp (the 2026-12-15 capture was +0.43% during
/// the first rep because of exactly that). The interval is therefore the
/// median slope of pairs of packets separated by a fixed number of packets
/// (about 1–3 s): a stall spoils the pairs that straddle it, the median over
/// the rest ignores them, and a periodic burst pattern still averages out
/// because every long pair covers the gaps.
public final class MFXPacketClock {

    /// Current estimate of the interval between packets.
    public private(set) var packetInterval: TimeInterval
    /// Device time (seconds since the first packet) of the last accepted packet.
    public private(set) var deviceTime: TimeInterval = 0
    /// True once at least one packet was accepted.
    public private(set) var isStarted = false
    /// When set, the interval is taken from this value instead of the arrival
    /// times (used by the synthetic demo, whose packet bursts are artificial).
    public private(set) var fixedInterval: TimeInterval?

    private var lastCounter: UInt16?
    /// Cumulative packet count (handles the 16-bit wrap).
    private var cumulativeCount: Int64 = 0
    /// Recent (arrival, cumulativeCount) pairs, used to estimate the packet rate.
    private var history: [(arrival: TimeInterval, count: Int64)] = []
    private let historyLimit = 800
    /// Window the pairwise slopes are drawn from. Long enough to outvote a
    /// multi-second delivery stall, short enough to follow real clock drift.
    private let historyWindow: TimeInterval = 12.0
    /// Packet separations (about 1 s, 2 s and 3 s at the sensor's ~33 pkt/s)
    /// whose slopes are pooled. Short separations are noisy; long ones reject
    /// bursts. The median takes whatever separation is not distorted.
    private let slopeSeparations = [33, 66, 100]
    /// Fewest pooled slopes before the estimate is updated.
    private let minimumSlopes = 8
    /// Weight of a new median estimate.
    private let estimateSmoothing = 0.25

    public init(initialInterval: TimeInterval = 1.0 / 32.0) {
        self.packetInterval = initialInterval
    }

    public func reset(initialInterval: TimeInterval = 1.0 / 32.0) {
        packetInterval = initialInterval
        fixedInterval = nil
        deviceTime = 0
        isStarted = false
        lastCounter = nil
        cumulativeCount = 0
        history.removeAll()
    }

    /// Force a known interval (nil returns to estimating from arrivals).
    public func setFixedInterval(_ interval: TimeInterval?) {
        fixedInterval = interval
        if let interval { packetInterval = interval }
    }

    /// Feed one packet's counter and arrival time (seconds, monotonic).
    /// Returns the device time of the packet, or nil for a duplicate packet.
    public func step(counter: UInt16, arrival: TimeInterval) -> TimeInterval? {
        guard isStarted, let last = lastCounter else {
            isStarted = true
            lastCounter = counter
            cumulativeCount = 0
            deviceTime = 0
            history = [(arrival, 0)]
            return 0
        }

        lastCounter = counter
        let rawDelta = Int((counter &- last) & 0xFFFF)
        if rawDelta == 0 {
            // Same counter: duplicate delivery, not a new sample. With an
            // 8-bit counter, losing a complete 256-packet cycle (~7.7 s at
            // 33 pkt/s) also lands on the same low byte; that case cannot be
            // distinguished here and must be caught by session-level QA.
            return nil
        }
        // Counter width is inferred from the delta:
        // - small forward delta: normal 8-bit or 16-bit advance/wrap;
        // - near-0xFF00 with an unchanged high byte: an 8-bit wrap, where the
        //   low byte is the true gap (this also recovers a dropped packet
        //   that straddles the wrap);
        // - any other huge jump: counter restarted (reconnect/another unit).
        let delta: Int
        let sameHighByte = (counter >> 8) == (last >> 8)
        if rawDelta >= 0xFF00, sameHighByte {
            let lowDelta = rawDelta & 0xFF
            delta = lowDelta > 0 ? lowDelta : 1
        } else if rawDelta > 30_000 {
            delta = 1
        } else {
            delta = rawDelta
        }

        cumulativeCount += Int64(delta)

        // Keep a window of recent packets for the rate estimate.
        history.append((arrival, cumulativeCount))
        while history.count > historyLimit {
            history.removeFirst()
        }
        while history.count > 2,
              let first = history.first,
              arrival - first.arrival > historyWindow {
            history.removeFirst()
        }

        if let fixed = fixedInterval {
            packetInterval = fixed
        } else if let measured = pairwiseMedianInterval() {
            if measured >= 0.008, measured <= 0.08 {
                packetInterval += (measured - packetInterval) * estimateSmoothing
            }
        } else if let measured = spanInterval(), measured >= 0.008, measured <= 0.08 {
            // Session start: too few packets for the pairwise median yet.
            // Converge quickly so the first movement is not mis-timed.
            packetInterval += (measured - packetInterval) * 0.5
        }

        deviceTime += Double(delta) * packetInterval
        return deviceTime
    }

    /// Median slope of packet pairs separated by a fixed packet count.
    ///
    /// A delivery stall or a counter drop distorts only the pairs that straddle
    /// it, so the median across the window stays on the true sensor rate. The
    /// slope uses the packet-count difference (not the pair count) so dropped
    /// packets keep the time base honest.
    private func pairwiseMedianInterval() -> TimeInterval? {
        let count = history.count
        guard count >= (slopeSeparations.first ?? 1) + 1 else { return nil }
        var slopes: [Double] = []
        slopes.reserveCapacity(count * slopeSeparations.count)
        for separation in slopeSeparations where separation < count {
            for index in separation..<count {
                let later = history[index]
                let earlier = history[index - separation]
                let packets = Double(later.count - earlier.count)
                guard packets > 0 else { continue }
                let span = later.arrival - earlier.arrival
                guard span > 0 else { continue }
                slopes.append(span / packets)
            }
        }
        guard slopes.count >= minimumSlopes else { return nil }
        slopes.sort()
        let middle = slopes.count / 2
        if slopes.count % 2 == 0 {
            return (slopes[middle - 1] + slopes[middle]) / 2
        }
        return slopes[middle]
    }

    /// Bootstrap estimate over the short history available at session start.
    ///
    /// The pairwise median needs ~1.5 s of packets; before that the device
    /// time would run on the initial interval (1/32 s), which is a few percent
    /// off a 25–40 ms stream and shifts what the engine sees as "start". This
    /// span estimate is the same quantity the clock always used, restricted to
    /// the short window where it is the best information available.
    private func spanInterval() -> TimeInterval? {
        guard let first = history.first, let last = history.last,
              history.count >= 8,
              last.count > first.count else {
            return nil
        }
        let span = last.arrival - first.arrival
        let packets = Double(last.count - first.count)
        guard span > 0, packets >= 8 else { return nil }
        return span / packets
    }
}
