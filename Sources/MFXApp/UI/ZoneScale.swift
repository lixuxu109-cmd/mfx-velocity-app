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