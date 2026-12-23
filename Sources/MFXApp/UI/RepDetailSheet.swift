import SwiftUI
import MFXCore

/// One rep, opened from the session ledger.
///
/// The point of the trace is diagnosis: a single squat has exactly one
/// "down → up" velocity cycle. Seeing two cycles (or a suspiciously high peak)
/// in a recorded rep tells you it was two movements merged, or that the sensor
/// was bumped — the two things a peak/mean/ROM table cannot show.
struct RepDetailSheet: View {
    let rep: RepSummary
    /// Horizontal reps have no eccentric phase and are signed by net travel.
    var isHorizontal: Bool = false

    @Environment(\.dismiss) private var dismiss

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// The zone table describes a completed vertical rep's mean concentric
    /// velocity; horizontal pushes have no validated band mapping.
    private var zone: VelocityZone? {
        isHorizontal ? nil : VelocityZone.zone(for: abs(rep.meanVelocity))
    }

    private var peakIndex: Int? {
        rep.waveform.indices.max {
            abs(rep.waveform[$0].velocity) < abs(rep.waveform[$1].velocity)
        }
    }

    private var peak: Double {
        isHorizontal ? abs(rep.peakVelocity) : rep.peakVelocity
    }

    private var mean: Double {
        isHorizontal ? abs(rep.meanVelocity) : rep.meanVelocity
    }

    private var meanPropulsive: Double {
        isHorizontal ? abs(rep.meanPropulsiveVelocity) : rep.meanPropulsiveVelocity
    }

    /// MPV equals MCV when there is no braking phase (and in horizontal mode),
    /// so the extra row is only useful when the two differ visibly.
    private var showsMPV: Bool {
        guard !isHorizontal, rep.meanPropulsiveVelocity > 0 else { return false }
        return abs(rep.meanPropulsiveVelocity - rep.meanVelocity) >= 0.005
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    stats
                    chart
                    cycles
                    footnote
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .background {
                ZStack {
                    Paper.bg
                    RuledPaper().opacity(0.45)
                }
                .ignoresSafeArea()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.light)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(String(format: "第 %02d 组", rep.index))
                    .font(Typeface.paperChinese(22, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(Paper.ink)
                if let zone {
                    Text(zone.label)
                        .font(Typeface.paperChinese(10, weight: .bold))
                        .foregroundStyle(Paper.red)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .overlay(Rectangle().stroke(Paper.red.opacity(0.5), lineWidth: 1))
                }
                if rep.concentricFirst {
                    ConcentricFirstTag()
                }
                if isHorizontal {
                    HorizontalModeTag()
                }
                Spacer()
            }

            Text("\(Self.clock.string(from: rep.startTime)) – \(Self.clock.string(from: rep.endTime)) · \(String(format: "%.2f", rep.duration)) s")
                .font(Typeface.paperChinese(11))
                .foregroundStyle(Paper.dim)

            Rectangle()
                .fill(Paper.rule)
                .frame(height: 2)
                .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    // MARK: - Stats

    private var stats: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                statCell(String(format: "%.2f", peak), "峰值 m/s")
                verticalRule
                statCell(
                    String(format: "%.2f", mean),
                    isHorizontal ? "均速 m/s" : "MCV 向心均速 m/s"
                )
            }
            HStack(spacing: 0) {
                statCell(String(format: "%.3f", rep.distance), "幅度 m")
                verticalRule
                statCell(String(format: "%.2f", rep.duration), "时长 s")
            }
            if showsMPV {
                HStack(spacing: 0) {
                    statCell(String(format: "%.2f", meanPropulsive), "MPV 推进段均速 m/s")
                    verticalRule
                    statCell(
                        rep.propulsiveTime > 0
                            ? String(format: "%.2f", rep.propulsiveTime)
                            : "—",
                        "推进时长 s"
                    )
                }
            }
        }
        .padding(.top, 6)
    }

    private func statCell(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(Typeface.paperNumber(26))
                .foregroundStyle(Paper.ink)
            Text(label)
                .font(Typeface.paperChinese(10))
                .foregroundStyle(Paper.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
    }

    private var verticalRule: some View {
        Rectangle().fill(Paper.line).frame(width: 1, height: 34)
    }

    // MARK: - Trace

    private var chart: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("速度曲线")
                    .font(Typeface.paperChinese(11, weight: .bold))
                    .foregroundStyle(Paper.ink2)
                Spacer()
                Text(isHorizontal ? "水平 Beta · 只看速度" : "向心 + / 离心 −")
                    .font(Typeface.paperChinese(9))
                    .foregroundStyle(Paper.dim2)
            }

            if rep.waveform.count < 2 {
                Text("这一组没有保存波形（旧版本记录）。")
                    .font(Typeface.paperChinese(11))
                    .foregroundStyle(Paper.dim)
                    .padding(.vertical, 24)
            } else {
                RepVelocityChart(
                    samples: rep.waveform,
                    peakIndex: peakIndex,
                    isHorizontal: isHorizontal
                )
                .frame(height: 168)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
    }

    // MARK: - Cycles badge

    private var cycles: some View {
        let merged = rep.descentDriveCycles >= 2
        let concentricFirst = rep.concentricFirst && !isHorizontal
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(merged ? "⚠︎" : "✓")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(merged ? Paper.red : Paper.ink)
                Text(merged
                     ? mergedCycleHeadline
                     : (concentricFirst ? concentricFirstHeadline : completeCycleHeadline))
                    .font(Typeface.paperChinese(11, weight: .bold))
                    .foregroundStyle(merged ? Paper.red : Paper.ink2)
            }
            Text(merged
                 ? mergedCycleFootnote
                 : (concentricFirst ? concentricFirstFootnote : completeCycleFootnote))
                .font(Typeface.paperChinese(10))
                .lineSpacing(4)
                .foregroundStyle(Paper.dim)
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    private var completeCycleHeadline: String {
        isHorizontal
            ? "静置分隔的 \(rep.descentDriveCycles) 段推进，记为 1 组"
            : "下降 → 上升循环 \(rep.descentDriveCycles) 次，是一次完整动作"
    }

    private var concentricFirstHeadline: String {
        "向心优先：测量窗从起杠上升开始，记为 1 组"
    }

    private var mergedCycleHeadline: String {
        isHorizontal
            ? "这条记录里有 \(rep.descentDriveCycles) 段被并在一起的推进"
            : "这条记录里有 \(rep.descentDriveCycles) 次「下降 → 上升」，疑似两次动作被合并"
    }

    private var completeCycleFootnote: String {
        isHorizontal
            ? "水平 v1 只认单向净位移：静置 1.2 s 结算、单段运动不超过 6 s，往返动作不在支持范围内。"
            : "引擎以静置 1.2 s 结算、单次动作时长不超过 6 s；出现 2 次循环会被自动丢弃，这里能保留说明通过了合并门。"
    }

    private var concentricFirstFootnote: String {
        "本条没有离心下降段（例如硬拉第一次起杠）；峰值、均速与幅度按上升段计。"
    }

    private var mergedCycleFootnote: String {
        isHorizontal
            ? "两次推进之间静置不足 0.8 s 时会被并成一条，本条的速度/幅度按合计值显示，不代表单次成绩。"
            : "两组之间静置不足 0.8 s 时会被并成一条，本条的速度/幅度都按两次动作合计，不代表单次成绩。"
    }

    private var footnote: some View {
        Text(isHorizontal
             ? "水平 Beta：已接线，尚未 validation，不承诺精度。速度由水平面内的一根轴积分而来（轴由静置时的重力方向定义，绕竖直轴任意装夹、俯仰不影响）。幅度取整段净位移，均速 = 净位移 / 时长；水平模式不区分向心/离心。不支持往返/滚杆。"
             : "速度由 9949EA03 的加速度积分而来（包计数器均匀时钟 + 动作起点开窗 + 梯形积分）。零线以上为向心 / 以下为离心；幅度取上升段位移，均速（MCV）= 上升段位移 / 上升段时间；MPV = 推进段均速（加速度低于 −g 的制动段之前），没有制动段时与 MCV 相同。")
            .font(Typeface.paperChinese(9))
            .lineSpacing(4)
            .foregroundStyle(Paper.dim2)
            .padding(.horizontal, 24)
            .padding(.top, 14)
    }
}

/// Editorial line chart of one rep's velocity: zero line, filled positive area,
/// the concentric peak, and the bar's lowest point (first upward zero crossing).
struct RepVelocityChart: View {
    let samples: [MFXRepSample]
    let peakIndex: Int?
    /// Hide the "first upward zero crossing" marker: there is no such landmark
    /// in a horizontal push.
    var isHorizontal: Bool = false

    private struct Layout {
        let inset: CGFloat
        let width: CGFloat
        let height: CGFloat
        let timeSpan: Double
        let velocitySpan: Double

        var zeroY: CGFloat { inset + height / 2 }

        func point(time: Double, velocity: Double) -> CGPoint {
            let tx = inset + width * CGFloat(time / timeSpan)
            let ty = inset + height * 0.5 - height * CGFloat(velocity / velocitySpan)
            return CGPoint(x: tx, y: ty)
        }

        func point(_ sample: MFXRepSample) -> CGPoint {
            point(time: sample.timeOffset, velocity: sample.velocity)
        }
    }

    private func layout(in size: CGSize) -> Layout {
        let inset: CGFloat = 8
        let width = max(size.width - inset * 2, 1)
        let height = max(size.height - inset * 2, 1)
        let timeSpan = max(samples.last?.timeOffset ?? 1, 0.2)
        let peak = samples.map { abs($0.velocity) }.max() ?? 0.1
        return Layout(
            inset: inset,
            width: width,
            height: height,
            timeSpan: timeSpan,
            velocitySpan: max(peak, 0.1) * 2
        )
    }

    /// First sample where velocity turns positive after being negative — the
    /// bottom of the squat.
    private var bottomIndex: Int? {
        guard samples.count > 1 else { return nil }
        for index in 1..<samples.count {
            if samples[index].velocity > 0, samples[index - 1].velocity <= 0 {
                return index - 1
            }
        }
        return nil
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = layout(in: geometry.size)
            ZStack {
                baselinePath(layout)
                    .stroke(Paper.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                positiveAreaPath(layout)
                    .fill(Paper.red.opacity(0.12))
                tracePath(layout)
                    .stroke(Paper.ink, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                if let bottomIndex, !isHorizontal {
                    bottomPath(layout, index: bottomIndex)
                        .stroke(Paper.dim2, style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                }
                if let peakIndex, samples.indices.contains(peakIndex) {
                    Circle()
                        .fill(Paper.red)
                        .frame(width: 5, height: 5)
                        .position(layout.point(samples[peakIndex]))
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Text(String(format: "%.2f s", max(samples.last?.timeOffset ?? 1, 0.2)))
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.dim2)
        }
        .overlay(alignment: .topLeading) {
            Text(String(format: "+%.1f m/s", (samples.map { abs($0.velocity) }.max() ?? 0.1)))
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.dim2)
        }
    }

    private func baselinePath(_ layout: Layout) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: layout.inset, y: layout.zeroY))
        path.addLine(to: CGPoint(x: layout.inset + layout.width, y: layout.zeroY))
        return path
    }

    private func tracePath(_ layout: Layout) -> Path {
        var path = Path()
        guard let first = samples.first else { return path }
        path.move(to: layout.point(first))
        for sample in samples.dropFirst() {
            path.addLine(to: layout.point(sample))
        }
        return path
    }

    /// Fill each contiguous positive run separately, so a valley between two
    /// positive humps does not turn into one big polygon.
    private func positiveAreaPath(_ layout: Layout) -> Path {
        var path = Path()
        var inRun = false
        var lastPositiveX = layout.inset
        for sample in samples {
            let point = layout.point(sample)
            if sample.velocity > 0 {
                if !inRun {
                    path.move(to: CGPoint(x: point.x, y: layout.zeroY))
                    inRun = true
                }
                path.addLine(to: point)
                lastPositiveX = point.x
            } else if inRun {
                path.addLine(to: CGPoint(x: point.x, y: layout.zeroY))
                path.closeSubpath()
                inRun = false
            }
        }
        if inRun {
            path.addLine(to: CGPoint(x: lastPositiveX, y: layout.zeroY))
            path.closeSubpath()
        }
        return path
    }

    private func bottomPath(_ layout: Layout, index: Int) -> Path {
        var path = Path()
        let point = layout.point(samples[index])
        path.move(to: CGPoint(x: point.x, y: layout.inset))
        path.addLine(to: CGPoint(x: point.x, y: layout.inset + layout.height))
        return path
    }
}
