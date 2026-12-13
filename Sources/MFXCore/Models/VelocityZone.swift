import Foundation

/// VBT velocity zones, based on the widely used mean-velocity table popularised
/// by Bryan Mann / GymAware. These are coaching guidelines (what quality the
/// current mean bar speed is training), not physiological boundaries — the
/// exact m/s values shift with exercise and athlete.
public enum VelocityZone: Int, CaseIterable, Sendable, Identifiable {
    /// `< 0.50 m/s` — maximal / absolute strength.
    case maximumStrength = 0
    /// `0.50 – 0.75 m/s` — accelerative strength / hypertrophy.
    case accelerative = 1
    /// `0.75 – 1.00 m/s` — strength-speed.
    case strengthSpeed = 2
    /// `1.00 – 1.30 m/s` — speed-strength.
    case speedStrength = 3
    /// `≥ 1.30 m/s` — speed.
    case speed = 4

    public var id: Int { rawValue }

    /// Upper bound of each band, in m/s, for the four lower zones.
    public static let upperBounds: [Double] = [0.50, 0.75, 1.00, 1.30]

    /// Full scale used by the zone strip (m/s).
    public static let scaleDomain: ClosedRange<Double> = 0...1.50

    public static func zone(for meanVelocity: Double) -> VelocityZone {
        guard meanVelocity.isFinite, meanVelocity > 0 else { return .maximumStrength }
        if meanVelocity < upperBounds[0] { return .maximumStrength }
        if meanVelocity < upperBounds[1] { return .accelerative }
        if meanVelocity < upperBounds[2] { return .strengthSpeed }
        if meanVelocity < upperBounds[3] { return .speedStrength }
        return .speed
    }

    /// Where a velocity sits on the strip, 0 (left) … 1 (right). Zones take an
    /// equal share of the strip so the labels stay legible, and the marker is
    /// interpolated inside its own zone.
    public static func position(for velocity: Double) -> Double {
        let clamped = min(max(velocity, 0), scaleDomain.upperBound)
        let zone = zone(for: clamped)
        let index = Double(zone.rawValue)

        let lower: Double
        let upper: Double
        switch zone {
        case .maximumStrength:
            lower = 0; upper = upperBounds[0]
        case .accelerative:
            lower = upperBounds[0]; upper = upperBounds[1]
        case .strengthSpeed:
            lower = upperBounds[1]; upper = upperBounds[2]
        case .speedStrength:
            lower = upperBounds[2]; upper = upperBounds[3]
        case .speed:
            lower = upperBounds[3]; upper = scaleDomain.upperBound
        }

        let width = max(upper - lower, 0.0001)
        let within = min(max((clamped - lower) / width, 0), 1)
        return (index + within) / Double(VelocityZone.allCases.count)
    }

    /// Chinese label shown under the zone strip.
    public var label: String {
        switch self {
        case .maximumStrength: return "力量"
        case .accelerative: return "加速力量"
        case .strengthSpeed: return "力量速度"
        case .speedStrength: return "速度力量"
        case .speed: return "速度"
        }
    }

    /// One-character tag for dense tables.
    public var shortLabel: String {
        switch self {
        case .maximumStrength: return "力"
        case .accelerative: return "加"
        case .strengthSpeed: return "力速"
        case .speedStrength: return "速力"
        case .speed: return "速"
        }
    }

    /// `0.50–0.75` style range text (unit omitted).
    public var rangeText: String {
        switch self {
        case .maximumStrength: return "< 0.50"
        case .accelerative: return "0.50–0.75"
        case .strengthSpeed: return "0.75–1.00"
        case .speedStrength: return "1.00–1.30"
        case .speed: return "≥ 1.30"
        }
    }

    /// Longer label used in the live readout, e.g. `加速力量区`.
    public var zoneLabel: String { "\(label)区" }
}