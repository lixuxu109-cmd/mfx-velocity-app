import SwiftUI
import MFXCore

// MARK: - Zone strip

/// Five equally spaced velocity-zone segments with a marker at the current
/// velocity. Shared by the live screen (dark) and the log screen (paper).
struct ZoneScale: View {
    struct Style {
        let active: Color
        let inactive: Color
        let marker: Color
        let labels: Color
        let activeLabel: Color

        static let instrument = Style(
            active: Instrument.accent,
            inactive: Color.white.opacity(0.16),
            marker: Instrument.accent,
            labels: Instrument.dim2,
            activeLabel: Instrument.accent
        )

        static let paper = Style(
            active: Paper.ink,
            inactive: Paper.line,
            marker: Paper.red,
            labels: Paper.dim,
            activeLabel: Paper.ink
        )
    }

    let velocity: Double
    let style: Style

    private var zone: VelocityZone { VelocityZone.zone(for: velocity) }

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    HStack(spacing: 2) {
                        ForEach(VelocityZone.allCases) { candidate in
                            Capsule()
                                .fill(candidate == zone ? style.active : style.inactive)
                        }
                    }

                    Capsule()
                        .fill(style.marker)
                        .frame(width: 2)
                        .offset(x: geometry.size.width * VelocityZone.position(for: velocity))
                        .shadow(color: style.marker.opacity(0.7), radius: 5)
                }
            }
            .frame(height: 7)

            HStack(spacing: 0) {
                ForEach(VelocityZone.allCases) { candidate in
                    Text(candidate.label)
                        .font(.system(size: 9.5, weight: candidate == zone ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(candidate == zone ? style.activeLabel : style.labels)
                        .frame(maxWidth: .infinity, alignment: alignment(for: candidate))
                }
            }
        }
    }

    private func alignment(for zone: VelocityZone) -> Alignment {
        switch zone {
        case .maximumStrength: return .leading
        case .speed: return .trailing
        default: return .center
        }
    }
}

// MARK: - Live absolute-speed scale

/// Neutral magnitude ruler for the live (signed, instantaneous) velocity.
///
/// `ZoneScale` encodes barbell mean-velocity coaching bands. Those bands are
/// defined for a completed concentric mean, not for an eccentric sample or a
/// horizontal push, so the live screen must not colour an arbitrary instant
/// with a zone label. This view only shows |v| and neutral m/s ticks; it makes
/// no strength/speed interpretation.
struct LiveVelocityScale: View {
    /// Signed instantaneous velocity; the view uses its magnitude.
    let velocity: Double
    var upperBound: Double = 2.0

    private let ticks: [Double] = [0, 0.5, 1.0, 1.5, 2.0]

    private var magnitude: Double {
        let value = velocity.isFinite ? abs(velocity) : 0
        return min(max(value, 0), upperBound)
    }

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geometry in
                let ratio = upperBound > 0 ? magnitude / upperBound : 0
                let markerX = min(
                    max(geometry.size.width * ratio - 1, 0),
                    max(geometry.size.width - 2, 0)
                )
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(Instrument.accent.opacity(0.45))
                        .frame(width: geometry.size.width * ratio)
                    HStack(spacing: 0) {
                        ForEach(ticks.indices, id: \.self) { index in
                            Rectangle()
                                .fill(Instrument.lineStrong)
                                .frame(width: 1, height: 6)
                            if index != ticks.count - 1 { Spacer(minLength: 0) }
                        }
                    }
                    Capsule()
                        .fill(Instrument.accent)
                        .frame(width: 2, height: 12)
                        .offset(x: markerX)
                }
            }
            .frame(height: 12)

            HStack(spacing: 0) {
                ForEach(Array(ticks.enumerated()), id: \.offset) { index, tick in
                    Text(index == ticks.count - 1
                         ? String(format: "%.1f m/s", tick)
                         : String(format: "%.1f", tick))
                        .font(.system(size: 9, weight: .regular, design: .monospaced))
                        .foregroundStyle(Instrument.dim2)
                        .frame(
                            maxWidth: .infinity,
                            alignment: index == 0
                                ? .leading
                                : (index == ticks.count - 1 ? .trailing : .center)
                        )
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("实时速度绝对值 \(String(format: "%.2f", magnitude)) 米每秒")
    }
}

// MARK: - Velocity trace

/// Recent-velocity bars: concentric in the accent colour, eccentric in the
/// quiet steel tone, rest samples almost invisible.
struct VelocitySparkline: View {
    struct Style {
        let positive: Color
        let negative: Color
        let rest: Color

        static let instrument = Style(
            positive: Instrument.accent,
            negative: Instrument.ecc,
            rest: Color.white.opacity(0.12)
        )

        static let paper = Style(
            positive: Paper.ink,
            negative: Paper.dim2,
            rest: Paper.line
        )
    }

    let samples: [Double]
    let style: Style

    var body: some View {
        GeometryReader { geometry in
            let window = Array(samples.suffix(40))
            let peak = max(0.5, window.map { abs($0) }.max() ?? 0.5)
            let barWidth = max(
                1,
                (geometry.size.width - CGFloat(max(window.count - 1, 0)) * 2)
                    / CGFloat(max(window.count, 1))
            )

            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(window.enumerated()), id: \.offset) { _, sample in
                    let ratio = min(abs(sample) / peak, 1)
                    let color: Color = sample > 0.02
                        ? style.positive
                        : (sample < -0.02 ? style.negative : style.rest)
                    Capsule()
                        .fill(color)
                        .frame(width: barWidth, height: max(2, geometry.size.height * ratio))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomLeading)
        }
    }
}
