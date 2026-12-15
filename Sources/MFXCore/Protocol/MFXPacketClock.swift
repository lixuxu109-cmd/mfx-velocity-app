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
    private let historyLimit = 240
    private let historyWindow: TimeInterval = 6.0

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
            // Same counter: duplicate delivery, not a new sample.
            return nil
        }
        // A backward wrap is fine (rawDelta small). A huge jump means the
        // counter restarted (reconnect / another unit): treat as one packet.
        let delta = rawDelta > 30_000 ? 1 : rawDelta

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
        } else if let first = history.first, cumulativeCount > first.count {
            let span = arrival - first.arrival
            let packets = Double(cumulativeCount - first.count)
            // Require a long span so a burst (buffered packets with the same
            // arrival time) cannot pull the interval down.
            if span > 0.5, span < historyWindow + 0.5, packets >= 8 {
                let measured = span / packets
                if measured >= 0.008, measured <= 0.08 {
                    packetInterval = packetInterval * 0.8 + measured * 0.2
                }
            }
        }

        deviceTime += Double(delta) * packetInterval
        return deviceTime
    }
}