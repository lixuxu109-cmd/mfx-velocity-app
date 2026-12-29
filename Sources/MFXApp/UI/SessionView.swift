import SwiftUI
import MFXCore

extension Notification.Name {
    static let mfxArchiveDidChange = Notification.Name("mfxArchiveDidChange")
}

#if canImport(UIKit)
import UIKit
#endif

/// Direction B · 训练日志 — the completed session as a page of a training log.
///
/// Warm paper, ink numerals, a ruled ledger of every rep, the velocity-zone
/// distribution written into the margin, and a coach-style note computed from
/// the session instead of decorative copy.
///
/// The page also lists every session archived under `Documents/sessions/`, so
/// the record survives a relaunch and a capture that never produced a rep (a
/// `_capture.json` sidecar) still has a row. Export lives in the header and
/// covers the current session, the combined CSV, or a ZIP of the archive.
struct SessionView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var shareItems: [Any] = []
    @State private var isSharing = false
    @State private var errorMessage: String?
    /// Rep opened from the ledger → wave-form review sheet.
    @State private var selectedRep: RepSummary?
    /// Archived session opened from the history list.
    @State private var selectedArchive: MFXSessionArchive.ArchivedSession?
    @State private var showCalibration = false
    /// Sessions found on disk; reloaded whenever the archive is rewritten.
    @State private var history: [MFXSessionArchive.ArchivedSession] = []
    /// Sessions whose JSON sidecar records `motionMode: horizontal`.
    @State private var horizontalBaseNames: Set<String> = []
    /// Post-hoc exercise-labeling state per archive base name.
    @State private var labelingStates: [String: MFXTrainingLabelingStatus] = [:]
    /// Exercise-labeling card target opened from a history row.
    @State private var labelTarget: ArchiveLabelTarget?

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

    private static let historyDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private static let historyDateWithYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()

    private var reps: [RepSummary] { session.reps }

    /// Direction of the session being captured. The training screen switches
    /// per set, so this is the newest choice; archived rows read their own tag
    /// from the JSON sidecar.
    private var currentIsHorizontal: Bool { session.engine.motionMode == .horizontal }

    /// Horizontal reps are signed by their net travel; tables show magnitude.
    private func speed(_ value: Double) -> Double {
        currentIsHorizontal ? abs(value) : value
    }

    /// The session currently being captured; it is shown in the live section
    /// and excluded from the history list so it does not appear twice.
    private var currentBaseName: String {
        MFXSessionArchive.baseName(for: session.sessionStartDate)
    }

    /// True while the sensor (or the demo stream) is still feeding packets.
    private var isLiveCapture: Bool {
        session.isSimulating || bleClient.state.isLive
    }

    /// The in-progress capture is shown above the list; once the stream has
    /// stopped it belongs in the history like any other session.
    private var showsLiveCaptureCard: Bool {
        reps.isEmpty && session.rawPacketCount > 0 && isLiveCapture
    }

    private var pastSessions: [MFXSessionArchive.ArchivedSession] {
        let currentIsShownAbove = !reps.isEmpty || showsLiveCaptureCard
        return history.filter { !(currentIsShownAbove && $0.baseName == currentBaseName) }
    }

    private var hasAnyRecord: Bool {
        !reps.isEmpty || !history.isEmpty || session.rawPacketCount > 0
    }

    private var hasExportableData: Bool {
        hasAnyRecord
    }

    private var peakOfSession: Double {
        reps.map { speed($0.peakVelocity) }.max() ?? 0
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
            (zone, reps.filter { VelocityZone.zone(for: abs($0.meanVelocity)) == zone }.count)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                if !session.metadata.isEmpty {
                    sessionContext
                }

                if !hasAnyRecord {
                    emptyState
                } else {
                    if !reps.isEmpty {
                        currentSession
                    } else if showsLiveCaptureCard {
                        liveCaptureCard
                    }

                    if !pastSessions.isEmpty {
                        historySection
                    }
                }

                archiveNote
                footnote
                Color.clear.frame(height: 104) // clears the floating tab bar
            }
        }
        .scrollIndicators(.hidden)
        .background {
            ZStack {
                Paper.bg
                RuledPaper()
                    .opacity(0.55)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $isSharing) {
            ShareSheet(items: shareItems)
        }
        .sheet(item: $selectedRep) { rep in
            RepDetailSheet(rep: rep, isHorizontal: currentIsHorizontal)
        }
        .sheet(item: $selectedArchive) { entry in
            ArchivedSessionDetailView(
                entry: entry,
                onArchiveChanged: { refreshHistory() }
            )
        }
        .sheet(item: $labelTarget) { target in
            ExerciseLabelSheet(jsonURL: target.url, onDone: {
                refreshHistory()
            })
            .preferredColorScheme(.light)
        }
        .sheet(isPresented: $showCalibration) {
            CalibrationSheet(session: session, isHorizontal: currentIsHorizontal)
        }
        .onAppear {
            refreshHistory()
            // Screenshot hook: open the newest archived session on launch.
            if ProcessInfo.processInfo.arguments.contains("-mfx-show-archive-detail") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if selectedArchive == nil { selectedArchive = history.first }
                }
            }
        }
        .onChange(of: session.archiveRevision) { _, _ in refreshHistory() }
        .onReceive(NotificationCenter.default.publisher(for: .mfxArchiveDidChange)) { _ in
            refreshHistory()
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

    // MARK: - Header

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

            HStack(alignment: .center, spacing: 10) {
                Text(headerSubtitle)
                    .font(Typeface.paperChinese(11))
                    .foregroundStyle(Paper.dim)
                    .lineLimit(1)

                Spacer(minLength: 4)
                exportMenu
            }

            Rectangle()
                .fill(Paper.rule)
                .frame(height: 2)
                .padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
    }

    private var headerSubtitle: String {
        if !reps.isEmpty {
            return "本次训练 · \(reps.count) 次 · \(timeRangeText)\(currentModeSuffix)"
        }
        if showsLiveCaptureCard {
            return "本次采集 · \(session.rawPacketCount) 包 · 尚未识别动作\(currentModeSuffix)"
        }
        if !pastSessions.isEmpty {
            let latest = pastSessions[0]
            return "已存档 \(pastSessions.count) 场 · 最近 \(Self.historyDateFormatter.string(from: latest.startedAt))"
        }
        return "还没有训练记录"
    }

    private var currentModeSuffix: String {
        currentIsHorizontal ? " · 水平 Beta" : ""
    }

    /// What the athlete/coach entered for this session. The recorder owns the
    /// metadata lifecycle; the record page only reads it back.
    private var sessionContext: some View {
        let summary = SessionExercisePresentation.summary(session.metadata, includeNotes: true)
        return Group {
            if let summary {
                Text("本场信息 · \(summary)")
                    .font(Typeface.paperChinese(10))
                    .lineSpacing(3)
                    .foregroundStyle(Paper.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
            }
        }
    }

    private var exportMenu: some View {
        Menu {
            Button {
                exportMergedCSV()
            } label: {
                Label("全部记录 · CSV 汇总", systemImage: "tablecells")
            }

            Button {
                exportArchiveZip()
            } label: {
                Label("全部存档 · ZIP 原始文件", systemImage: "archivebox")
            }

            if !reps.isEmpty {
                Button {
                    exportCurrentSession()
                } label: {
                    Label("本次训练 CSV", systemImage: "doc.text")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                Text("导出数据")
                    .font(Typeface.paperChinese(11, weight: .bold))
                    .tracking(1)
            }
            .foregroundStyle(Paper.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .overlay(Rectangle().stroke(Paper.rule, lineWidth: 1))
        }
        .disabled(!hasExportableData)
        .opacity(hasExportableData ? 1 : 0.35)
        .accessibilityLabel("导出训练数据")
    }

    // MARK: - Current session

    private var currentSession: some View {
        VStack(alignment: .leading, spacing: 0) {
            totals
            ledger
            zoneDistribution
            marginNote
            exportStamp
            calibrationStamp
        }
    }

    private var totals: some View {
        HStack(spacing: 0) {
            totalCell(String(format: "%02d", reps.count), "次数")
            verticalRule
            totalCell(String(format: "%.2f", peakOfSession), "最高峰值 m/s")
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
            RepLedgerHeader(showsZone: !currentIsHorizontal)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Paper.rule).frame(height: 1)
                }

            ForEach(reps) { rep in
                Button {
                    selectedRep = rep
                } label: {
                    RepLedgerRow(rep: rep, isHorizontal: currentIsHorizontal)
                }
                .buttonStyle(.plain)
            }

            Text("点任一次查看速度曲线与循环次数")
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.dim2)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    // MARK: - Zone distribution

    @ViewBuilder
    private var zoneDistribution: some View {
        if currentIsHorizontal {
            horizontalZoneNote
        } else {
            verticalZoneDistribution
        }
    }

    /// The classic velocity-zone table is a barbell coaching guideline. It is
    /// only shown for completed vertical reps' mean velocity; horizontal push
    /// thresholds have not been validated, so that mode gets no zone labels.
    private var verticalZoneDistribution: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("强度分区 · 完成次均速")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim)
                Spacer()
                Text("\(reps.count) 次")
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

            Text("阈值来自常用杠铃速度分区表（Bryan Mann / GymAware），只作训练处方参考，不是生理边界；未对水平模式验证。")
                .font(Typeface.paperChinese(9))
                .lineSpacing(3)
                .foregroundStyle(Paper.dim2)
                .padding(.top, 2)
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    private var horizontalZoneNote: some View {
        Text("水平 Beta 不显示力量/速度分区：分区阈值来自竖直杠铃动作，尚未对水平推进验证。")
            .font(Typeface.paperChinese(9))
            .lineSpacing(3)
            .foregroundStyle(Paper.dim2)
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

    /// A plain restatement of the recorded numbers — no coaching advice.
    ///
    /// The app does not know the load, exercise, prescribed target, RPE or
    /// previous sets, so "add 2.5–5 kg" or "you are fatigued" would not be
    /// evidence. A peak difference is only reported as a peak difference.
    private var sessionNote: String {
        guard let fastest = reps.max(by: { speed($0.peakVelocity) < speed($1.peakVelocity) }),
              let last = reps.last else { return "" }

        let fastestPeak = speed(fastest.peakVelocity)
        var sentences = [
            "本场最快峰值 \(String(format: "%.2f", fastestPeak)) m/s（第 \(fastest.index) 次）。"
        ]

        if !currentIsHorizontal,
           let dominant = zoneCounts.max(by: { $0.count < $1.count }),
           dominant.count > 0 {
            sentences.append("\(dominant.count) 次落在\(dominant.zone.label)区（按完成次均速）。")
        }

        if last.index != fastest.index {
            let lastPeak = speed(last.peakVelocity)
            let drop = fastestPeak - lastPeak
            if drop > 0.005 {
                sentences.append(
                    "末次（第 \(last.index) 次）峰值比本场最快低 \(String(format: "%.2f", drop)) m/s（峰值差，不等同于疲劳证据）。"
                )
            } else if drop < -0.005 {
                sentences.append(
                    "末次（第 \(last.index) 次）峰值比本场最快高 \(String(format: "%.2f", -drop)) m/s（峰值差，不等同于疲劳证据）。"
                )
            } else {
                sentences.append("末次（第 \(last.index) 次）峰值与本场最快基本持平。")
            }
        }

        sentences.append("以上只陈述已记录数据，不构成加重量或疲劳判断。")
        return sentences.joined()
    }

    private var exportStamp: some View {
        Button {
            exportCurrentSession()
        } label: {
            Text("导出 CSV · \(reps.count) 次")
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

    // MARK: - Live capture (no rep yet)

    private var liveCaptureCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Paper.red)
                        .frame(width: 5, height: 5)
                    Text("本次采集 · 进行中")
                        .font(Typeface.paperChinese(12, weight: .bold))
                        .foregroundStyle(Paper.ink)
                }
                Spacer()
                Text("\(session.rawPacketCount) 包 · \(session.frameCount) 帧")
                    .font(Typeface.paperNumber(11))
                    .foregroundStyle(Paper.dim)
            }

            Text("传感器数据正在写入记录，暂时还没有识别出完整动作。")
                .font(Typeface.paperChinese(11))
                .lineSpacing(4)
                .foregroundStyle(Paper.ink2)

            Text("原始包每 5 秒自动存档；结束后会出现在下方「历史记录」里，可单独导出或回放。")
                .font(Typeface.paperChinese(10))
                .lineSpacing(3)
                .foregroundStyle(Paper.dim)

            if let discard = session.lastDiscardMessage {
                Text("上一段动作被丢弃：\(discard)")
                    .font(Typeface.paperChinese(9))
                    .foregroundStyle(Paper.red)
            }
        }
        .padding(14)
        .background(Paper.bg2)
        .overlay(Rectangle().stroke(Paper.line, lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.top, 18)
    }

    // MARK: - History

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("历史记录")
                    .font(Typeface.paperChinese(12, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(Paper.ink)
                Spacer()
                Text("\(pastSessions.count) 场 · 自动存档")
                    .font(Typeface.paperChinese(9))
                    .foregroundStyle(Paper.dim2)
            }
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Paper.rule).frame(height: 1)
            }

            ForEach(pastSessions) { entry in
                historyRow(entry)
            }

            Text("点一场看明细；↗ 直接分享该场的 CSV / JSON。")
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.dim2)
                .padding(.top, 8)
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
    }

    private func historyRow(_ entry: MFXSessionArchive.ArchivedSession) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                selectedArchive = entry
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(historyDateText(entry.startedAt))
                                .font(Typeface.paperNumber(13))
                                .foregroundStyle(Paper.ink)
                            if horizontalBaseNames.contains(entry.baseName) {
                                HorizontalModeTag()
                            }
                            if entry.isCaptureOnly {
                                Text("原始记录")
                                    .font(Typeface.paperChinese(8, weight: .bold))
                                    .tracking(1)
                                    .foregroundStyle(Paper.red)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .overlay(Rectangle().stroke(Paper.red.opacity(0.5), lineWidth: 0.5))
                            }
                            if let state = labelingStates[entry.baseName],
                               state != .labeled {
                                Text(state == .partiallyLabeled ? "待标注 · 部分" : "待标注")
                                    .font(Typeface.paperChinese(8, weight: .bold))
                                    .tracking(1)
                                    .foregroundStyle(Paper.red)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .overlay(Rectangle().stroke(Paper.red.opacity(0.5), lineWidth: 0.5))
                            }
                        }

                        if entry.hasReps {
                            Text(String(
                                format: "%d 次 · 峰值 %.2f m/s · 幅度 %.3f m",
                                entry.repCount,
                                entry.peakVelocity,
                                entry.totalDistance
                            ))
                            .font(Typeface.paperChinese(10))
                            .foregroundStyle(Paper.dim)
                        } else {
                            Text(captureRowDetail(entry))
                                .font(Typeface.paperChinese(10))
                                .foregroundStyle(Paper.dim)
                        }
                    }

                    Spacer(minLength: 0)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Paper.dim2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let jsonURL = entry.jsonURL,
               entry.hasReps,
               labelingStates[entry.baseName] != nil {
                Button(labelingStates[entry.baseName] == .labeled ? "改标注" : "标注") {
                    labelTarget = ArchiveLabelTarget(url: jsonURL)
                }
                .font(Typeface.paperChinese(10, weight: .bold))
                .foregroundStyle(Paper.red)
                .buttonStyle(.plain)
                .accessibilityLabel(labelingStates[entry.baseName] == .labeled
                                    ? "修改这一场的动作标注"
                                    : "标注这一场的动作")
            }

            Button {
                share(entry.fileURLs, failure: "这场记录没有可导出的文件")
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Paper.red)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("导出这场训练")
        }
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Paper.line).frame(height: 1)
        }
    }

    private func historyDateText(_ date: Date) -> String {
        let year = Calendar.current.component(.year, from: date)
        let now = Calendar.current.component(.year, from: Date())
        return year == now
            ? Self.historyDateFormatter.string(from: date)
            : Self.historyDateWithYearFormatter.string(from: date)
    }

    private func captureRowDetail(_ entry: MFXSessionArchive.ArchivedSession) -> String {
        guard let url = entry.captureURL,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        else { return "未识别动作 · 原始包已存档" }
        let text = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        return "未识别动作 · 原始包 \(text)"
    }

    // MARK: - Archive status

    /// Live status of the automatic archive: every rep is written to
    /// Documents/sessions, so a session survives the app being killed.
    private var archiveNote: some View {
        Group {
            if let url = session.lastArchiveURL {
                Text("已自动存档 · \(url.lastPathComponent)")
            } else if let error = session.archiveError {
                Text("自动存档失败：\(error)")
            } else {
                Text("采集到的原始数据会每 5 秒自动存档，完成第一次后同时写入 CSV / JSON")
            }
        }
        .font(Typeface.paperChinese(9))
        .foregroundStyle(session.archiveError == nil ? Paper.dim2 : Paper.red)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    private var footnote: some View {
        Text("记录来自 MFX 传感器；每场训练自动写入 App 文稿（sessions/），导出文件在（exports/）。ZIP 里含 CSV 汇总与全分辨率原始包，可离线回放。界面速度保留 2 位小数、时长 2 位小数、位移 3 位小数，CSV/JSON 保留全精度。数值来自加速度积分，精度未验证；当前 L1 基线为单次受控深蹲开发集（参考等级 C），不能用于验收，详见 docs/L1-BASELINE.md。")
            .font(Typeface.paperChinese(10))
            .foregroundStyle(Paper.dim2)
            .padding(.horizontal, 24)
            .padding(.top, 10)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("还没有训练记录")
                .font(Typeface.paperChinese(18, weight: .bold))
                .foregroundStyle(Paper.ink)
                .padding(.top, 10)

            Text("在「训练」页连接设备或打开模拟数据，\n完成的每一次动作都会记录在这里。\n没有识别出动作的采集也会以原始包留档。")
                .font(Typeface.paperChinese(12))
                .lineSpacing(5)
                .foregroundStyle(Paper.dim)

            Text("每场结束后，用右上角「导出数据」带走 CSV 或 ZIP。")
                .font(Typeface.paperChinese(11))
                .lineSpacing(4)
                .foregroundStyle(Paper.dim2)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    // MARK: - Actions

    /// Reload the on-disk session list. Cheap: it reads the small CSVs and the
    /// file names, not the raw-packet JSON.
    private func refreshHistory() {
        history = MFXSessionArchive.archivedSessions(in: session.archiveBaseDirectory)
        horizontalBaseNames = Set(
            history.filter { SessionMotionModeProbe.isHorizontal($0) }.map(\.baseName)
        )
        var states: [String: MFXTrainingLabelingStatus] = [:]
        for entry in history {
            guard let jsonURL = entry.jsonURL,
                  let workout = MFXSessionArchive.trainingWorkout(in: jsonURL),
                  !workout.sets.isEmpty else { continue }
            states[entry.baseName] = workout.exerciseLabelingStatus
        }
        labelingStates = states
    }

    private func presentShare(_ items: [Any], failure: String? = nil) {
        guard !items.isEmpty else {
            if let failure { errorMessage = failure }
            return
        }
        shareItems = items
        isSharing = true
    }

    private func share(_ items: [URL], failure: String? = nil) {
        presentShare(items, failure: failure)
    }

    private func exportCurrentSession() {
        do {
            let url = try session.exportCSV()
            presentShare([url])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportMergedCSV() {
        session.flushArchive()
        refreshHistory()
        guard !history.isEmpty else {
            errorMessage = "还没有可导出的存档"
            return
        }
        do {
            let url = try MFXSessionArchive.exportMergedCSV(
                sessions: history,
                in: session.archiveBaseDirectory
            )
            presentShare([url])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportArchiveZip() {
        session.flushArchive()
        refreshHistory()
        do {
            let url = try MFXSessionArchive.exportArchiveZip(in: session.archiveBaseDirectory)
            presentShare([url])
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Ledger rows (shared with the archived-session sheet)

/// Small 「水平 Beta」 stamp for rows and headers of a horizontal session.
struct HorizontalModeTag: View {
    var body: some View {
        Text("水平 Beta")
            .font(Typeface.paperChinese(8, weight: .bold))
            .tracking(1)
            .foregroundStyle(Paper.red)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(Rectangle().stroke(Paper.red.opacity(0.5), lineWidth: 0.5))
            .accessibilityLabel("水平模式 Beta，已接线但尚未 validation，不承诺精度")
    }
}

/// Compact flag for a rep measured from an ascent with no prior descent
/// (deadlift-style concentric-first movement).
struct ConcentricFirstTag: View {
    enum Style {
        case instrument
        case paper
    }

    var style: Style = .paper

    private var color: Color {
        style == .instrument ? Instrument.ecc : Paper.red
    }

    var body: some View {
        Text("向心优先")
            .font(style == .instrument
                  ? .system(size: 8, weight: .bold)
                  : Typeface.paperChinese(8, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(Rectangle().stroke(color.opacity(0.5), lineWidth: 0.5))
            .accessibilityLabel("向心优先：测量窗从上升开始，没有离心下降段")
    }
}

struct RepLedgerHeader: View {
    var showsZone: Bool = true

    var body: some View {
        HStack(spacing: 0) {
            headerCell("次", width: 40, alignment: .leading)
            headerCell(showsZone ? "区" : "", width: 26, alignment: .center)
            headerCell("峰值", width: nil, alignment: .trailing)
            headerCell("均值", width: 62, alignment: .trailing)
            headerCell("幅度", width: 56, alignment: .trailing)
            headerCell("时长", width: 50, alignment: .trailing)
        }
    }

    private func headerCell(_ text: String, width: CGFloat?, alignment: Alignment) -> some View {
        Text(text)
            .font(Typeface.paperChinese(9))
            .foregroundStyle(Paper.dim2)
            .frame(width: width, alignment: alignment)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: alignment)
    }
}

struct RepLedgerRow: View {
    let rep: RepSummary
    /// Horizontal reps are signed by net travel; the ledger shows magnitude.
    var isHorizontal: Bool = false

    private var peak: Double { isHorizontal ? abs(rep.peakVelocity) : rep.peakVelocity }
    private var mean: Double { isHorizontal ? abs(rep.meanVelocity) : rep.meanVelocity }
    private var showsZone: Bool { !isHorizontal }

    var body: some View {
        let zone = VelocityZone.zone(for: abs(rep.meanVelocity))
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: "%02d", rep.index))
                    .font(Typeface.paperNumber(12))
                    .foregroundStyle(Paper.ink)
                if rep.concentricFirst {
                    Text("向心优先")
                        .font(Typeface.paperChinese(7, weight: .bold))
                        .foregroundStyle(Paper.red)
                }
            }
            .frame(width: 40, alignment: .leading)

            Text(showsZone ? zone.shortLabel : "")
                .font(Typeface.paperChinese(9))
                .foregroundStyle(Paper.red)
                .frame(width: 26, alignment: .center)

            Text(String(format: "%.2f", peak))
                .font(Typeface.paperNumber(13))
                .foregroundStyle(Paper.ink)
                .frame(maxWidth: .infinity, alignment: .trailing)

            Text(String(format: "%.2f", mean))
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
}

// MARK: - Archived session detail

/// One session from the history list: its ledger (or capture note) and a
/// share action that exports exactly this session's files.
struct ArchivedSessionDetailView: View {
    let entry: MFXSessionArchive.ArchivedSession
    var onArchiveChanged: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var reps: [RepSummary] = []
    @State private var capture: MFXSessionArchive.CaptureSummary?
    @State private var deviceName: String?
    @State private var isHorizontal = false
    @State private var trainingWorkout: MFXTrainingWorkout?
    @State private var showTrainingEditor = false
    @State private var shareItems: [Any] = []
    @State private var isSharing = false
    @State private var errorMessage: String?

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()

    private var peak: Double {
        let raw = reps.map(\.peakVelocity).max() ?? entry.peakVelocity
        return isHorizontal ? abs(raw) : raw
    }
    private var totalDistance: Double {
        reps.isEmpty ? entry.totalDistance : reps.reduce(0) { $0 + $1.distance }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header

                    if entry.hasReps {
                        totals
                        ledger
                        shareButton(
                            title: entry.jsonURL != nil
                                ? "导出本场 · CSV + JSON"
                                : "导出本场 · CSV"
                        )
                    } else {
                        captureNote
                        shareButton(title: "导出本场 · 原始包")
                    }

                    Color.clear.frame(height: 24)
                }
            }
            .scrollIndicators(.hidden)
            .background {
                ZStack {
                    Paper.bg
                    RuledPaper().opacity(0.5)
                }
                .ignoresSafeArea()
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Paper.red)
                }
            }
        }
        .preferredColorScheme(.light)
        .task {
            reloadFromDisk()
        }
        .sheet(isPresented: $isSharing) {
            ShareSheet(items: shareItems)
        }
        .sheet(isPresented: $showTrainingEditor) {
            if let jsonURL = entry.jsonURL,
               let trainingWorkout,
               trainingWorkout.effectiveBoundaryMode == .automatic {
                TrainingSetEditorView(
                    jsonURL: jsonURL,
                    initialWorkout: trainingWorkout
                ) {
                    reloadFromDisk()
                    onArchiveChanged?()
                    NotificationCenter.default.post(
                        name: .mfxArchiveDidChange,
                        object: nil
                    )
                }
            }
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.hasReps ? "训练明细" : "原始采集")
                    .font(Typeface.paperChinese(20, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(Paper.ink)
                if isHorizontal {
                    HorizontalModeTag()
                }
                if let trainingWorkout,
                   trainingWorkout.effectiveBoundaryMode == .automatic {
                    Button("组修正 / 动作") {
                        showTrainingEditor = true
                    }
                    .font(Typeface.paperChinese(10, weight: .bold))
                    .foregroundStyle(Paper.red)
                    .buttonStyle(.plain)
                }
                Spacer()
                if entry.isCaptureOnly {
                    Text("未识别动作")
                        .font(Typeface.paperChinese(9, weight: .bold))
                        .foregroundStyle(Paper.red)
                }
            }

            Text(Self.dateFormatter.string(from: entry.startedAt))
                .font(Typeface.paperChinese(11))
                .foregroundStyle(Paper.dim)

            if let exerciseSummary {
                Text(exerciseSummary)
                    .font(Typeface.paperChinese(10, weight: .semibold))
                    .foregroundStyle(Paper.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let recognition = latestRecognition {
                Text("识别依据：\(recognition.basis)")
                    .font(Typeface.paperChinese(9.5))
                    .foregroundStyle(Paper.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isHorizontal {
                Text("水平 Beta · 单向推，幅度按净位移计。已接线，尚未 validation，不承诺精度；不支持往返/滚杆。")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let name = deviceName ?? capture?.deviceName ?? entry.deviceName, !name.isEmpty {
                Text("设备 \(name)")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim2)
            }

            Rectangle()
                .fill(Paper.rule)
                .frame(height: 2)
                .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    private var totals: some View {
        HStack(spacing: 0) {
            totalCell(String(format: "%02d", reps.count), "次数")
            Rectangle().fill(Paper.line).frame(width: 1, height: 40)
            totalCell(String(format: "%.2f", peak), "最高峰值 m/s")
            Rectangle().fill(Paper.line).frame(width: 1, height: 40)
            totalCell(String(format: "%.3f", totalDistance), "总幅度 m")
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Paper.line).frame(height: 1)
        }
        .padding(.horizontal, 24)
    }

    private func totalCell(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(Typeface.paperNumber(26))
                .foregroundStyle(Paper.ink)
            Text(label)
                .font(Typeface.paperChinese(10))
                .foregroundStyle(Paper.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private var ledger: some View {
        VStack(spacing: 0) {
            RepLedgerHeader(showsZone: !isHorizontal)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Paper.rule).frame(height: 1)
                }
            ForEach(reps) { rep in
                RepLedgerRow(rep: rep, isHorizontal: isHorizontal)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    private var captureNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("这场采集没有识别出完整动作，但原始包已经完整留档。")
                .font(Typeface.paperChinese(12))
                .lineSpacing(4)
                .foregroundStyle(Paper.ink2)
            Text("原始包可用于离线重放引擎：时间戳、包计数器与 20 字节原始负载都在 JSON 里。")
                .font(Typeface.paperChinese(10))
                .lineSpacing(4)
                .foregroundStyle(Paper.dim)
            if let capture {
                Text("共 \(capture.packetCount) 个包 · 设备 \(capture.deviceName)")
                    .font(Typeface.paperNumber(11))
                    .foregroundStyle(Paper.dim)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 18)
    }

    private func shareButton(title: String) -> some View {
        Button {
            guard !entry.fileURLs.isEmpty else {
                errorMessage = "这场记录没有可导出的文件"
                return
            }
            shareItems = entry.fileURLs
            isSharing = true
        } label: {
            Text(title)
                .font(Typeface.paperChinese(12, weight: .bold))
                .tracking(2)
                .foregroundStyle(Paper.ink)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .overlay(Rectangle().stroke(Paper.rule, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24)
        .padding(.top, 20)
    }

    private func reloadFromDisk() {
        reps = MFXSessionArchive.reps(for: entry)
        deviceName = MFXSessionArchive.deviceName(for: entry)
        isHorizontal = SessionMotionModeProbe.isHorizontal(entry)
        trainingWorkout = entry.jsonURL.flatMap {
            MFXSessionArchive.trainingWorkout(in: $0)
        }
        capture = entry.hasReps ? nil : MFXSessionArchive.captureSummary(for: entry)
    }

    private var exerciseSummary: String? {
        guard let workout = trainingWorkout, !workout.sets.isEmpty else { return nil }
        var labels: [String] = []
        for set in workout.sets {
            guard let exercise = set.exercise ?? set.exerciseRecognition?.exercise else { continue }
            let label = SessionExercisePresentation.label(for: exercise) ?? exercise
            if !labels.contains(label) { labels.append(label) }
        }
        let status = workout.exerciseLabelingStatus
        if status == .labeled {
            let prefix = labels.count > 1 ? "动作（混合）" : "动作"
            return "\(prefix)：\(labels.joined(separator: " / ")) · 已标注"
        }
        guard !labels.isEmpty else { return "待标注" }
        let progress = "\(workout.labeledSetCount)/\(workout.sets.count)"
        return "待标注（\(progress) 组已确认）· 自动建议：\(labels.joined(separator: " / "))"
    }

    private var latestRecognition: MFXExerciseRecognition? {
        trainingWorkout?.sets.last?.exerciseRecognition
    }
}

// MARK: - Training boundary corrections

/// Post-hoc correction for automatic set boundaries. Every operation is a
/// training-layer edit: measurements are never recomputed from modified
/// settings, raw packets stay in the JSON, and each old set tree is appended
/// to `boundaryRevisions` before the write.
struct TrainingSetEditorView: View {
    let jsonURL: URL
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var workout: MFXTrainingWorkout?
    @State private var errorMessage: String?
    @State private var pendingRemoval: PendingRemoval?
    @State private var pendingExerciseChange: PendingExerciseChange?

    private enum PendingRemoval {
        case set(UUID)
        case rep(UUID, Int)
    }

    private struct PendingExerciseChange {
        let setID: UUID
        let exerciseKey: String
        let label: String
    }

    init(
        jsonURL: URL,
        initialWorkout: MFXTrainingWorkout,
        onChanged: @escaping () -> Void
    ) {
        self.jsonURL = jsonURL
        self.onChanged = onChanged
        _workout = State(initialValue: initialWorkout)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("修正自动切分与动作类型。原始 raw 保留；每次修正前会把完整组树写入 boundaryRevisions 审计。改动作会用 raw 按新类型重算并重分段本组。")
                        .font(.footnote)
                        .foregroundStyle(Paper.dim)
                    if let workout {
                        Text("当前 \(workout.sets.count) 组 · 已做 \(workout.boundaryRevisions?.count ?? 0) 次修正")
                            .font(.footnote)
                            .foregroundStyle(Paper.ink2)
                    }
                }

                if let workout {
                    ForEach(Array(workout.sets.enumerated()), id: \.element.id) { setOffset, set in
                        Section {
                            exerciseRow(for: set)

                            ForEach(Array(set.reps.enumerated()), id: \.element.repIndex) {
                                repOffset, rep in
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("组内第 \(repOffset + 1) 次 · 原始 #\(rep.repIndex)")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(Paper.ink)
                                        Text(String(
                                            format: "MCV %.3f m/s%@",
                                            rep.mcv ?? 0,
                                            rep.voiceEligible ? "" : " · VL 仅显示"
                                        ))
                                        .font(.caption)
                                        .foregroundStyle(Paper.dim)
                                    }
                                    Spacer()
                                    Button("剔除") {
                                        pendingRemoval = .rep(set.id, rep.repIndex)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Paper.red)
                                    .buttonStyle(.plain)
                                    .disabled(set.reps.count <= 1)
                                    .opacity(set.reps.count <= 1 ? 0.35 : 1)
                                }
                            }

                            HStack(spacing: 14) {
                                if setOffset > 0 {
                                    Button("并入上一组") {
                                        apply { workout in
                                            let previousID = workout.sets[setOffset - 1].id
                                            let currentID = workout.sets[setOffset].id
                                            try workout.mergeSet(currentID, into: previousID)
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Paper.ink)
                                    .buttonStyle(.plain)
                                }

                                if set.reps.count >= 2 {
                                    Menu("拆分") {
                                        ForEach(1..<set.reps.count, id: \.self) { position in
                                            Button("在第 \(position) 次后拆成两组") {
                                                apply { workout in
                                                    try workout.splitSet(
                                                        set.id,
                                                        afterRepPosition: position
                                                    )
                                                }
                                            }
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Paper.ink)
                                }

                                Spacer()

                                Button("删除整组") {
                                    pendingRemoval = .set(set.id)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Paper.red)
                                .buttonStyle(.plain)
                                .disabled(workout.sets.count <= 1)
                                .opacity(workout.sets.count <= 1 ? 0.35 : 1)
                            }
                            .padding(.top, 2)
                        } header: {
                            Text("第 \(set.setIndex) 组 · \(set.completedReps) 次\(boundaryTag(set))")
                        }
                    }
                }

                Section {
                    Text("动作改类型会按新配置重放这一组时间窗内的 raw，重算/重分段本组的 rep，并把所有 rep 编号按顺序重排；其他组保持原测量。只移除当前的可见组/次，并在 CSV 和 JSON 中同步；要恢复到修正前，请使用审计记录或上一版导出备份。单次组允许；最后一组、组内最后一次不能移除，直接删除整组或保留。")
                        .font(.footnote)
                        .foregroundStyle(Paper.dim)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Paper.bg.ignoresSafeArea())
            .navigationTitle("组修正 / 动作修正")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Paper.red)
                }
            }
            .alert("修正失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .confirmationDialog(
                "确认移除？",
                isPresented: Binding(
                    get: { pendingRemoval != nil },
                    set: { if !$0 { pendingRemoval = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("确认移除", role: .destructive) {
                    performPendingRemoval()
                }
                Button("取消", role: .cancel) {
                    pendingRemoval = nil
                }
            } message: {
                Text("只改变分组和可见次数；raw 保留，修正前后写入 boundaryRevisions。")
            }
            .confirmationDialog(
                "按新动作类型重算并重分段？",
                isPresented: Binding(
                    get: { pendingExerciseChange != nil },
                    set: { if !$0 { pendingExerciseChange = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("确认重算") {
                    performPendingExerciseChange()
                }
                Button("取消", role: .cancel) {
                    pendingExerciseChange = nil
                }
            } message: {
                Text("动作改为 \(pendingExerciseChange?.label ?? "")：会用原始 raw 按新类型的配置重放并重算/重分段本组，原组树写入 boundaryRevisions；raw 不改，rep 编号可能重排。")
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            if workout == nil {
                workout = MFXSessionArchive.trainingWorkout(in: jsonURL)
            }
        }
    }

    private func boundaryTag(_ set: MFXTrainingSet) -> String {
        var parts: [String] = []
        if let exercise = set.exercise ?? set.exerciseRecognition?.exercise {
            parts.append(SessionExercisePresentation.label(for: exercise) ?? exercise)
        }
        if !set.isExerciseLabeled {
            parts.append("待标注")
        }
        if set.boundarySource == .corrected {
            parts.append("已修正")
        }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func exerciseRow(for set: MFXTrainingSet) -> some View {
        let current = set.exercise ?? set.exerciseRecognition?.exercise ?? ""
        let label = SessionExercisePresentation.label(for: current) ?? (current.isEmpty ? "未指定" : current)
        let menuLabel = set.exercise == nil && !current.isEmpty
            ? "建议 " + label + " · 待标注"
            : label
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("动作类型")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                Spacer()
                Menu(menuLabel + " ▾") {
                    ForEach(exerciseOptions(including: current), id: \.key) { choice in
                        Button(choice.label) {
                            pendingExerciseChange = PendingExerciseChange(
                                setID: set.id,
                                exerciseKey: choice.key,
                                label: choice.label
                            )
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Paper.red)
            }
            if let recognition = set.exerciseRecognition {
                Text("\(confidenceLabel(recognition.confidence)) · \(set.isExerciseLabeled ? "已标注" : "待标注") · \(recognition.basis)")
                    .font(.caption2)
                    .foregroundStyle(Paper.dim)
                    .fixedSize(horizontal: false, vertical: true)
                if !set.isExerciseLabeled {
                    Button("确认当前动作") {
                        confirmExercise(setID: set.id)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Paper.ink)
                    .buttonStyle(.plain)
                }
            } else {
                Text("旧记录没有自动识别结果；可直接选择新类型并按 raw 重算。")
                    .font(.caption2)
                    .foregroundStyle(Paper.dim)
            }
        }
    }

    private func exerciseOptions(including current: String) -> [(key: String, label: String)] {
        var choices = SessionExercisePresentation.options
        if !current.isEmpty, !choices.contains(where: { $0.key == current }) {
            choices.append((
                current,
                SessionExercisePresentation.label(for: current) ?? current
            ))
        }
        return choices
    }

    private func confidenceLabel(
        _ confidence: MFXExerciseRecognitionConfidence
    ) -> String {
        switch confidence {
        case .high: return "高置信"
        case .medium: return "中置信"
        case .low: return "低置信"
        }
    }

    private func performPendingExerciseChange() {
        guard let pending = pendingExerciseChange else { return }
        pendingExerciseChange = nil
        do {
            _ = try MFXSessionArchive.reanalyzeSetExercise(
                in: jsonURL,
                setID: pending.setID,
                to: pending.exerciseKey
            )
            workout = MFXSessionArchive.trainingWorkout(in: jsonURL)
            errorMessage = nil
            onChanged()
            NotificationCenter.default.post(name: .mfxArchiveDidChange, object: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func confirmExercise(setID: UUID) {
        do {
            _ = try MFXSessionArchive.confirmSetExercise(
                in: jsonURL,
                setID: setID
            )
            workout = MFXSessionArchive.trainingWorkout(in: jsonURL)
            errorMessage = nil
            onChanged()
            NotificationCenter.default.post(name: .mfxArchiveDidChange, object: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func apply(_ change: (inout MFXTrainingWorkout) throws -> Void) {
        guard var copy = workout else { return }
        do {
            try change(&copy)
            _ = try MFXSessionArchive.saveCorrectedTraining(copy, in: jsonURL)
            workout = copy
            errorMessage = nil
            onChanged()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func performPendingRemoval() {
        guard let pendingRemoval else { return }
        self.pendingRemoval = nil
        switch pendingRemoval {
        case .set(let setID):
            apply { workout in
                try workout.excludeSet(setID)
            }
        case .rep(let setID, let repIndex):
            apply { workout in
                try workout.excludeRep(repIndex: repIndex, inSetID: setID)
            }
        }
    }
}

// MARK: - Post-workout exercise labeling card

struct ArchiveLabelTarget: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// The card that appears after a workout ends (or when the record page's
/// 标注 button is used). It lists every set with its automatic suggestion
/// prefilled, supports range assignment (sets 1–3 = squat, load 100; sets
/// 4–6 = deadlift, load 140) and one-tap “confirm all suggestions”.
struct ExerciseLabelSheet: View {
    let jsonURL: URL
    var onDone: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var workout: MFXTrainingWorkout?
    @State private var metadata: MFXSessionMetadata?
    @State private var selections: [UUID: String] = [:]
    @State private var loadTexts: [UUID: String] = [:]
    @State private var rangeStart = 1
    @State private var rangeEnd = 1
    @State private var rangeExercise = "squat"
    @State private var rangeLoadText = ""
    @State private var errorMessages: [String] = []
    @State private var validationMessage: String?
    @State private var loaded = false

    private var sets: [MFXTrainingSet] { workout?.sets ?? [] }

    private var exerciseOptions: [(key: String, label: String)] {
        var options = SessionExercisePresentation.options
        for set in sets {
            for key in [set.exercise, set.exerciseRecognition?.exercise].compactMap({ $0 }) {
                if !key.isEmpty, !options.contains(where: { $0.key == key }) {
                    options.append((
                        key,
                        SessionExercisePresentation.label(for: key) ?? key
                    ))
                }
            }
        }
        return options
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            Form {
                if let workout {
                    Section {
                        Text("\(workout.sets.count) 组 · \(workout.sets.reduce(0) { $0 + $1.completedReps }) 次")
                            .font(.footnote.weight(.semibold))
                        Text(labelingSummary(workout))
                            .font(.caption)
                            .foregroundStyle(Paper.dim)
                        Text("训练中不会打断。现在按组确认动作与负荷：可逐组选，也可用上方范围一次性归类多组；自动识别仅作为建议预填，确认前不算最终动作。")
                            .font(.caption2)
                            .foregroundStyle(Paper.dim)
                    } header: {
                        Text("待标注训练")
                    }

                    Section("批量选范围归类") {
                        Stepper("从第 \(rangeStart) 组", value: $rangeStart, in: 1...max(1, workout.sets.count))
                        Picker("到第几组", selection: $rangeEnd) {
                            ForEach(1...max(1, workout.sets.count), id: \.self) { index in
                                Text("第 \(index) 组").tag(index)
                            }
                        }
                        Picker("动作", selection: $rangeExercise) {
                            ForEach(exerciseOptions, id: \.key) { choice in
                                Text(choice.label).tag(choice.key)
                            }
                        }
                        TextField("负荷 kg（可选，留空=无）", text: $rangeLoadText)
                            .keyboardType(.decimalPad)
                        Button("应用到第 \(rangeStart)–\(rangeEnd) 组") {
                            applyRange(workout)
                        }
                        .fontWeight(.semibold)
                    }

                    Section("逐组确认（建议已预填）") {
                        ForEach(workout.sets, id: \.id) { set in
                            let heading = setHeading(set)
                            let suggestion = suggestionText(for: set)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(heading)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Paper.ink)
                                if let recognition = set.exerciseRecognition {
                                    Text(suggestion)
                                        .font(.caption)
                                        .foregroundStyle(Paper.dim)
                                    Text(recognition.basis)
                                        .font(.caption2)
                                        .foregroundStyle(Paper.dim2)
                                        .fixedSize(horizontal: false, vertical: true)
                                } else if let exercise = set.exercise {
                                    let label = SessionExercisePresentation.label(for: exercise) ?? exercise
                                    Text("当前动作：" + label)
                                        .font(.caption)
                                        .foregroundStyle(Paper.dim)
                                } else {
                                    Text("没有自动建议，请选择动作")
                                        .font(.caption)
                                        .foregroundStyle(Paper.dim)
                                }
                                Picker("动作", selection: selectionBinding(for: set)) {
                                    ForEach(exerciseOptions, id: \.key) { choice in
                                        Text(choice.label).tag(choice.key)
                                    }
                                }
                                TextField("负荷 kg（可选）", text: loadBinding(for: set))
                                    .keyboardType(.decimalPad)
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    Section {
                        Button("一键确认全部建议并保存") {
                            confirmAllSuggestionsAndSave(workout)
                        }
                        .fontWeight(.semibold)
                        .disabled(sets.isEmpty)
                        Button("保存标注并按所选动作重算") {
                            save(workout)
                        }
                        .fontWeight(.semibold)
                    } footer: {
                        Text("确认后会按每组所选动作的配置，从保存的 raw 重放重算/重分段该组；raw 不会改变。重放失败的组保留原记录并在此提示。已标注且未改动的组不会重复重算。")
                    }
                } else {
                    Section {
                        Text("正在读取训练记录…")
                            .foregroundStyle(Paper.dim)
                    }
                }

                if !errorMessages.isEmpty {
                    Section("重算提示") {
                        ForEach(errorMessages, id: \.self) { message in
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Paper.bg.ignoresSafeArea())
            .tint(Paper.red)
            .navigationTitle("标注动作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Paper.dim)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(Paper.red)
                }
            }
        }
        .preferredColorScheme(.light)
        .onAppear {
            if !loaded { loadFromDisk() }
        }
    }

    private func loadFromDisk() {
        guard let fresh = MFXSessionArchive.trainingWorkout(in: jsonURL) else {
            errorMessages = ["这场记录没有组结构，无法标注动作"]
            return
        }
        let freshMetadata = MFXSessionArchive.metadata(in: jsonURL)
        var newSelections: [UUID: String] = [:]
        var newLoads: [UUID: String] = [:]
        for set in fresh.sets {
            newSelections[set.id] = set.exercise
                ?? set.exerciseRecognition?.exercise
                ?? "squat"
            let load = set.loadKg ?? freshMetadata?.loadKg
            newLoads[set.id] = load.map(SessionExercisePresentation.weightText) ?? ""
        }
        workout = fresh
        metadata = freshMetadata
        selections = newSelections
        loadTexts = newLoads
        rangeStart = 1
        rangeEnd = max(1, fresh.sets.count)
        if let first = fresh.sets.first,
           let key = first.exercise ?? first.exerciseRecognition?.exercise {
            rangeExercise = key
        }
        loaded = true
    }

    private func labelingSummary(_ workout: MFXTrainingWorkout) -> String {
        let labeled = workout.labeledSetCount
        switch workout.exerciseLabelingStatus {
        case .unlabeled:
            return "待标注 · 0/\(workout.sets.count) 组已确认"
        case .partiallyLabeled:
            return "待标注（部分）· \(labeled)/\(workout.sets.count) 组已确认"
        case .labeled:
            return "已标注 · \(labeled)/\(workout.sets.count) 组已确认，仍可修改后重新标注"
        }
    }

    private func timeRange(_ set: MFXTrainingSet) -> String {
        guard let started = set.startedAtDate else { return "—" }
        let ended = set.endedAtDate ?? set.lastRepDate ?? started
        return "\(Self.timeFormatter.string(from: started))–\(Self.timeFormatter.string(from: ended))"
    }

    private func setHeading(_ set: MFXTrainingSet) -> String {
        "第 " + String(set.setIndex) + " 组 · "
            + String(set.completedReps) + " 次 · " + timeRange(set)
    }

    private func suggestionText(for set: MFXTrainingSet) -> String {
        guard let recognition = set.exerciseRecognition else { return "" }
        let label = SessionExercisePresentation.label(for: recognition.exercise)
            ?? recognition.exercise
        let status = set.isExerciseLabeled ? "已标注" : "待标注"
        return "自动建议：" + label + " · "
            + confidenceText(recognition.confidence) + " · " + status
    }

    private func confidenceText(
        _ confidence: MFXExerciseRecognitionConfidence
    ) -> String {
        switch confidence {
        case .high: return "高置信"
        case .medium: return "中置信"
        case .low: return "低置信"
        }
    }

    private func selectionBinding(for set: MFXTrainingSet) -> Binding<String> {
        Binding(
            get: { selections[set.id] ?? set.exercise ?? set.exerciseRecognition?.exercise ?? "squat" },
            set: { selections[set.id] = $0 }
        )
    }

    private func loadBinding(for set: MFXTrainingSet) -> Binding<String> {
        Binding(
            get: { loadTexts[set.id] ?? "" },
            set: { loadTexts[set.id] = $0 }
        )
    }

    private func applyRange(_ workout: MFXTrainingWorkout) {
        validationMessage = nil
        guard rangeStart <= rangeEnd,
              rangeStart >= 1,
              rangeEnd <= workout.sets.count else {
            validationMessage = "范围需在 1–\(workout.sets.count) 组内，且起始不大于结束"
            return
        }
        let loadText = rangeLoadText.trimmingCharacters(in: .whitespacesAndNewlines)
        for position in (rangeStart - 1)...(rangeEnd - 1) {
            let set = workout.sets[position]
            selections[set.id] = rangeExercise
            loadTexts[set.id] = loadText
        }
    }

    private func confirmAllSuggestionsAndSave(_ workout: MFXTrainingWorkout) {
        for set in workout.sets {
            if let suggestion = set.exerciseRecognition?.exercise {
                selections[set.id] = suggestion
            } else if let existing = set.exercise {
                selections[set.id] = existing
            }
        }
        save(workout)
    }

    private func save(_ workout: MFXTrainingWorkout) {
        validationMessage = nil
        errorMessages = []
        guard !workout.sets.isEmpty else {
            validationMessage = "没有可标注的组"
            return
        }
        var labels: [MFXSetExerciseLabel] = []
        for set in workout.sets {
            let key = selections[set.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else {
                validationMessage = "第 \(set.setIndex) 组还没有选择动作"
                return
            }
            let rawLoad = (loadTexts[set.id] ?? "")
                .replacingOccurrences(of: ",", with: ".")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let loadKg: Double?
            if rawLoad.isEmpty {
                loadKg = nil
            } else if let value = Double(rawLoad), value.isFinite, value >= 0 {
                loadKg = value
            } else {
                validationMessage = "第 \(set.setIndex) 组负荷需为非负数字（kg）"
                return
            }
            let changed = !set.isExerciseLabeled
                || set.exercise != key
                || set.loadKg != loadKg
            if changed {
                labels.append(MFXSetExerciseLabel(
                    setID: set.id,
                    exercise: key,
                    loadKg: loadKg
                ))
            }
        }
        guard !labels.isEmpty else {
            validationMessage = "所有组都已标注且没有改动"
            return
        }
        do {
            let result = try MFXSessionArchive.applyExerciseLabels(
                in: jsonURL,
                labels: labels
            )
            errorMessages = result.failed.map {
                "第 \($0.setIndex) 组重算失败：\($0.message)"
            }
            if let fresh = result.workout {
                self.workout = fresh
            } else {
                self.workout = MFXSessionArchive.trainingWorkout(in: jsonURL)
            }
            metadata = MFXSessionArchive.metadata(in: jsonURL)
            // Reload selections from the saved state so failed groups keep
            // their original records and can be retried with another type.
            var newSelections: [UUID: String] = [:]
            var newLoads: [UUID: String] = [:]
            if let fresh = self.workout {
                for set in fresh.sets {
                    newSelections[set.id] = set.exercise
                        ?? set.exerciseRecognition?.exercise
                        ?? selections[set.id]
                        ?? "squat"
                    let load = set.loadKg ?? metadata?.loadKg
                    newLoads[set.id] = load.map(SessionExercisePresentation.weightText) ?? ""
                }
            }
            selections = newSelections
            loadTexts = newLoads
            onDone?()
            NotificationCenter.default.post(name: .mfxArchiveDidChange, object: nil)
            if result.failed.isEmpty {
                dismiss()
            }
        } catch {
            errorMessages = ["标注失败：\(error.localizedDescription)；原记录未改变"]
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

/// Reads the optional top-level `motionMode` flag from a session JSON sidecar
/// (`schema: 2`). Old sidecars have no key and stay vertical.
///
/// Only the head and tail are read: the sidecar can be tens of megabytes of raw
/// packets. With the archive's sorted keys the flag sits before `raw`; the tail
/// read keeps this working if a future writer puts it last.
private enum SessionMotionModeProbe {
    static func isHorizontal(_ session: MFXSessionArchive.ArchivedSession) -> Bool {
        [session.jsonURL, session.captureURL]
            .compactMap { $0 }
            .contains { containsHorizontalFlag(in: $0) }
    }

    private static func containsHorizontalFlag(in url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }

        var data = (try? handle.read(upToCount: 512)) ?? Data()
        if let size = try? handle.seekToEnd(), size > 512 {
            try? handle.seek(toOffset: max(0, size - 512))
            data.append((try? handle.read(upToCount: 512)) ?? Data())
        }
        let text = String(decoding: data, as: UTF8.self)
        let compact = text.filter { !$0.isWhitespace }
        return compact.contains("\"motionMode\":\"horizontal\"")
    }
}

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
