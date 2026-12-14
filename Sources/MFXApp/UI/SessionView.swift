import SwiftUI
import MFXCore

#if canImport(UIKit)
import UIKit
#endif

/// Direction B · 训练日志 — the completed session as a page of a training log.
///
/// Warm paper, ink numerals, a ruled ledger of every rep, the velocity-zone
/// distribution written into the margin, and a coach-style note computed from
/// the session instead of decorative copy.
struct SessionView: View {
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var exportedURL: URL?
    @State private var isSharing = false
    @State private var errorMessage: String?
    /// Rep opened from the ledger → wave-form review sheet.
    @State private var selectedRep: RepSummary?
    @State private var showCalibration = false

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日 EEEE"
        return formatter
    }()

    private var reps: [RepSummary] { session.reps }

    private var peakOfSession: Double {
        reps.map(\.peakVelocity).max() ?? 0
    }

    private var totalRangeOfMotion: Double {
        reps.reduce(0) { $0 + $1.distance }
    }

    private var timeRangeText: String {
        guard let first = reps.first, let last = reps.last else { return "—" }
        return "\(Self.clock.string(from: first.startTime)) – \(Self.clock.string(from: last.endTime))"
    }

    private var zoneCounts: [(zone: VelocityZone, count: Int)] {
        VelocityZone.allCases.map { zone in
            (zone, reps.filter { VelocityZone.zone(for: $0.meanVelocity) == zone }.count)
        }
    }

    var body: some View {
        GeometryReader { _ in
            ScrollView {
                if reps.isEmpty {
                    emptyState
                } else {
                    journal
                }
            }
            .scrollIndicators(.hidden)
        }
        .background {
            ZStack {
                Paper.bg
                RuledPaper()
                    .opacity(0.55)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $isSharing) {
            if let url = exportedURL {
                ShareSheet(items: [url])
            }
        }
        .sheet(item: $selectedRep) { rep in
            RepDetailSheet(rep: rep)
        }
        .sheet(isPresented: $showCalibration) {
            CalibrationSheet(session: session)
        }
        .onChange(of: session.reps.count) { _, count in
            // Screenshot hook: open the newest rep's trace once a second rep
            // has landed, so the review sheet can be captured headlessly.
            guard ProcessInfo.processInfo.arguments.contains("-mfx-show-rep-detail"),
                  count >= 2, selectedRep == nil,
                  let newest = session.reps.last
            else { return }
            selectedRep = newest
        }
        .alert("导出失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Journal

    private var journal: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            totals
            ledger
            zoneDistribution
            marginNote
            exportStamp
            calibrationStamp
            archiveNote
            footnote
        }
        .padding(.bottom, 104) // clears the floating tab bar
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("训练记录")
                    .font(Typeface.paperChinese(24, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(Paper.ink)
                Spacer()
                Text(Self.dayFormatter.string(from: Date()))
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim2)
            }

            Text("本次训练 · \(reps.count) 组 · \(timeRangeText)")
                .font(Typeface.paperChinese(11))
                .foregroundStyle(Paper.dim)

            Rectangle()
                .fill(Paper.rule)
                .frame(height: 2)
                .padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
    }

    private var totals: some View {
        HStack(spacing: 0) {
            totalCell(String(format: "%02d", reps.count), "组数")
            verticalRule
            totalCell(String(format: "%.3f", peakOfSession), "最高峰值 m/s")
            verticalRule
            totalCell(String(format: "%.3f", totalRangeOfMotion), "总幅度 m")
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Paper.line).frame(height: 1)
        }
        .padding(.horizontal, 24)
    }

    private func totalCell(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(Typeface.paperNumber(28))
                .foregroundStyle(Paper.ink)
            Text(label)
                .font(Typeface.paperChinese(10))
                .foregroundStyle(Paper.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private var verticalRule: some View {
        Rectangle().fill(Paper.line).frame(width: 1, height: 40)
    }

    // MARK: - Ledger

    private var ledger: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ledgerHeader("组", width: 34, alignment: .leading)
                ledgerHeader("", width: 26, alignment: .center)
                ledgerHeader("峰值", width: nil, alignment: .trailing)
                ledgerHeader("均值", width: 62, alignment: .trailing)
                ledgerHeader("幅度", width: 56, alignment: .trailing)
                ledgerHeader("时长", width: 50, alignment: .trailing)
            }
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Paper.rule).frame(height: 1)
            }

            ForEach(reps) { rep in
                Button {
                    selectedRep = rep
                } label: {
                    ledgerRow(rep)
                }
                .buttonStyle(.plain)
            }

            Text("点任一组查看速度曲线与循环次数")
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.dim2)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    private func ledgerHeader(_ text: String, width: CGFloat?, alignment: Alignment) -> some View {
        Text(text)
            .font(Typeface.paperChinese(9))
            .foregroundStyle(Paper.dim2)
            .frame(width: width, alignment: alignment)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: alignment)
    }

    private func ledgerRow(_ rep: RepSummary) -> some View {
        let zone = VelocityZone.zone(for: rep.meanVelocity)
        return HStack(spacing: 0) {
            Text(String(format: "%02d", rep.index))
                .font(Typeface.paperNumber(12))
                .foregroundStyle(Paper.ink)
                .frame(width: 34, alignment: .leading)

            Text(zone.shortLabel)
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.red)
                .frame(width: 26, alignment: .center)

            Text(String(format: "%.3f", rep.peakVelocity))
                .font(Typeface.paperNumber(13))
                .foregroundStyle(Paper.ink)
                .frame(maxWidth: .infinity, alignment: .trailing)

            Text(String(format: "%.3f", rep.meanVelocity))
                .font(Typeface.paperNumber(13))
                .foregroundStyle(Paper.ink)
                .frame(width: 62, alignment: .trailing)

            Text(String(format: "%.3f", rep.distance))
                .font(Typeface.paperNumber(12))
                .foregroundStyle(Paper.dim)
                .frame(width: 56, alignment: .trailing)

            Text(String(format: "%.2f", rep.duration))
                .font(Typeface.paperNumber(12))
                .foregroundStyle(Paper.dim2)
                .frame(width: 50, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Paper.line).frame(height: 1)
        }
    }

    // MARK: - Zone distribution

    private var zoneDistribution: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("强度分区 · 按均值速度")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim)
                Spacer()
                Text("\(reps.count) 组")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim2)
            }

            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(zoneCounts, id: \.zone.id) { entry in
                        if entry.count > 0 {
                            Rectangle()
                                .fill(zoneColor(entry.zone))
                                .frame(
                                    width: max(
                                        3,
                                        geometry.size.width
                                            * CGFloat(entry.count)
                                            / CGFloat(max(reps.count, 1))
                                    )
                                )
                        }
                    }
                }
            }
            .frame(height: 11)

            HStack(spacing: 12) {
                ForEach(zoneCounts, id: \.zone.id) { entry in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(zoneColor(entry.zone))
                            .frame(width: 7, height: 7)
                        Text("\(entry.zone.label) \(entry.count)")
                            .font(Typeface.paperChinese(9))
                            .foregroundStyle(entry.count > 0 ? Paper.dim : Paper.dim2.opacity(0.6))
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    private func zoneColor(_ zone: VelocityZone) -> Color {
        switch zone {
        case .maximumStrength: return Paper.dim
        case .accelerative: return Paper.dim2
        case .strengthSpeed: return Paper.ink
        case .speedStrength: return Paper.red
        case .speed: return Paper.red.opacity(0.65)
        }
    }

    // MARK: - Note + export

    private var marginNote: some View {
        HStack(alignment: .top, spacing: 8) {
            Rectangle()
                .fill(Paper.red)
                .frame(width: 2)
            Text(sessionNote)
                .font(Typeface.paperChinese(11))
                .lineSpacing(4)
                .foregroundStyle(Paper.ink2)
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
    }

    /// Coach-style note computed from the reps that were actually recorded.
    private var sessionNote: String {
        guard let fastest = reps.max(by: { $0.peakVelocity < $1.peakVelocity }),
              let last = reps.last else { return "" }

        let dominant = zoneCounts.max(by: { $0.count < $1.count })
        let dominantText = dominant.map { "\($0.count) 组落在\($0.zone.label)区" } ?? ""
        let drop = fastest.peakVelocity - last.peakVelocity
        let dropText = drop > 0.03
            ? String(format: "最后一组比最快一组慢 %.2f m/s，注意疲劳。", drop)
            : "组间速度稳定，可以继续加 2.5–5 kg。"

        return "本场最快峰值 \(String(format: "%.2f", fastest.peakVelocity)) m/s（第 \(fastest.index) 组）；\(dominantText)。\(dropText)"
    }

    private var exportStamp: some View {
        Button(action: export) {
            Text("导出 CSV · \(reps.count) 组")
                .font(Typeface.paperChinese(12, weight: .bold))
                .tracking(3)
                .foregroundStyle(Paper.ink)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .overlay(
                    Rectangle().stroke(Paper.rule, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.top, 20)
    }

    /// Opens the tape-measure travel calibration.
    private var calibrationStamp: some View {
        Button {
            showCalibration = true
        } label: {
            HStack(spacing: 6) {
                Text(session.calibration.isCalibrated
                     ? String(format: "行程标定 ×%.4f", session.calibration.scale)
                     : "行程标定（未标定）")
                Spacer()
                Text("卷尺 →")
                    .foregroundStyle(Paper.red)
            }
            .font(Typeface.paperChinese(10))
            .foregroundStyle(Paper.dim)
            .padding(.horizontal, 24)
            .padding(.top, 10)
        }
        .buttonStyle(.plain)
    }

    /// Live status of the automatic archive: every rep is written to
    /// Documents/sessions, so a session survives the app being killed.
    private var archiveNote: some View {
        Group {
            if let url = session.lastArchiveURL {
                Text("已自动存档 · \(url.lastPathComponent)")
            } else if let error = session.archiveError {
                Text("自动存档失败：\(error)")
            } else {
                Text("完成第一组后会自动存档到 App 文稿")
            }
        }
        .font(Typeface.paperChinese(9))
        .foregroundStyle(session.archiveError == nil ? Paper.dim2 : Paper.red)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }

    private var footnote: some View {
        Text("记录来自 MFX 传感器；每完成一组都会自动写入 App 文稿（sessions/），CSV 导出后可继续在表格软件中做周/月对比。")
            .font(Typeface.paperChinese(10))
            .foregroundStyle(Paper.dim2)
            .padding(.horizontal, 24)
            .padding(.top, 14)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("训练记录")
                .font(Typeface.paperChinese(24, weight: .bold))
                .tracking(2)
                .foregroundStyle(Paper.ink)

            Rectangle().fill(Paper.rule).frame(height: 2).padding(.top, 6)

            Text("还没有训练记录")
                .font(Typeface.paperChinese(18, weight: .bold))
                .foregroundStyle(Paper.ink)
                .padding(.top, 10)

            Text("在「训练」页连接设备或打开模拟数据，\n完成的每一组动作都会记录在这里。")
                .font(Typeface.paperChinese(12))
                .lineSpacing(5)
                .foregroundStyle(Paper.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 10)
    }

    // MARK: - Export

    private func export() {
        do {
            exportedURL = try session.exportCSV()
            isSharing = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Minimal UIKit share sheet wrapper (SwiftUI's ShareLink needs a non-optional
/// item; the CSV only exists after the export button is pressed).
#if canImport(UIKit)
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#else
struct ShareSheet: View {
    let items: [Any]
    var body: some View { EmptyView() }
}
#endif

struct SessionView_Previews: PreviewProvider {
    static var previews: some View {
        let client = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: client)
        return SessionView()
            .environmentObject(client)
            .environmentObject(recorder)
            .preferredColorScheme(.light)
    }
}

/// Faint ruled lines under the journal, like a training notebook page.
struct RuledPaper: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            var y: CGFloat = 0
            while y < size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += 26
            }
            context.stroke(path, with: .color(Paper.line.opacity(0.5)), lineWidth: 0.5)
        }
    }
}
