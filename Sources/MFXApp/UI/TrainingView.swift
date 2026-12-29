import SwiftUI
import MFXCore

/// Direction A · 仪器盘 — the live training screen.
///
/// A giant live instantaneous-speed reading (clearly not a rep result), a
/// neutral absolute speed scale, the last completed rep's mean/peak, the
/// current displacement, a short trace, and the last reps. Built for glancing
/// at the phone between reps: one accent colour, tabular digits, no decoration.
struct TrainingView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var showDevicePicker = false
    @State private var showGATTInspector = false
    @State private var showSessionInfo = false
    @AppStorage("mfx.vlThresholdPercent") private var vlThresholdPercent = 20.0
    @AppStorage("mfx.coachVoiceMuted") private var isCoachVoiceMuted = false
    @AppStorage("mfx.manualSetBoundaries") private var manualSetBoundaries = false

    /// Action direction, persisted as "vertical" / "horizontal". Defaults to
    /// vertical (squat / press), the only direction the first engine shipped.
    @AppStorage(MFXMotionModePreference.key)
    private var storedMotionMode = MFXMotionMode.vertical.rawValue

    /// Direction picked while a rep was being captured. The engine keeps the
    /// basis it started with, so the change lands when that rep closes.
    @State private var pendingMotionMode: MFXMotionMode?

    private var motionMode: MFXMotionMode {
        MFXMotionMode(rawValue: storedMotionMode) ?? .vertical
    }

    private var isHorizontal: Bool {
        session.automaticExerciseRecognitionEnabled
            ? session.engine.motionMode == .horizontal
            : motionMode == .horizontal
    }

    /// The engine must not change its measurement axis mid-rep. Read the
    /// engine's own flag (updated synchronously per frame) rather than the
    /// recorder's published copy, which trails by one frame.
    private var isRecording: Bool { session.engine.isCapturingRep }

    private var sessionMeanVelocity: Double {
        guard !session.reps.isEmpty else { return 0 }
        // Horizontal mean velocities carry the sign of net travel; the
        // completed-group average shows magnitudes, not a signed sum that
        // could cancel out opposite pushes.
        let total = session.reps.reduce(0) {
            $0 + (isHorizontal ? abs($1.meanVelocity) : $1.meanVelocity)
        }
        return total / Double(session.reps.count)
    }

    /// Horizontal pushes are signed by the net travel; the live screen only
    /// reports magnitude and leaves the sign out of the readout.
    private var displayedPeak: Double {
        isHorizontal ? abs(session.peakVelocity) : session.peakVelocity
    }

    private var displayedMean: Double {
        sessionMeanVelocity
    }

    /// Most recently completed rep. The "本组" readout uses the recorded
    /// summary, never the running integral shown in the giant number.
    private var lastCompletedRep: RepSummary? { session.reps.last }

    /// Horizontal reps are signed by net travel; completed-rep displays keep
    /// magnitude (vertical reps are positive by construction).
    private func displayedSpeed(_ value: Double) -> Double {
        isHorizontal ? abs(value) : value
    }

    /// Full scale of the displacement bar: a sled push is 1–2 m, a squat 0.7 m.
    private var displacementFullScale: Double { isHorizontal ? 2.0 : 0.70 }

    private var hasGATTData: Bool {
        !bleClient.gattServices.isEmpty || bleClient.state.isLive
    }

    var body: some View {
        GeometryReader { _ in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 22)
                        .padding(.top, 8)

                    connectionRow
                        .padding(.horizontal, 22)
                        .padding(.top, 14)

                    if session.automaticExerciseRecognitionEnabled,
                       (session.isSimulating || bleClient.state.isLive || session.rawPacketCount > 0),
                       session.armingState == .calibrating || session.armingState == .unarmed {
                        armingNotice
                            .padding(.horizontal, 22)
                            .padding(.top, 8)
                    }

                    if let warning = session.installationWarning {
                        qualityNotice(warning)
                            .padding(.horizontal, 22)
                            .padding(.top, 8)
                    }

                    setPanel
                        .padding(.horizontal, 22)
                        .padding(.top, 10)

                    if hasGATTData {
                        gattRow
                            .padding(.horizontal, 22)
                            .padding(.top, 8)
                    }

                    Spacer(minLength: 10)

                    liveReadout
                        .padding(.horizontal, 22)

                    VelocitySparkline(samples: session.recentVelocities, style: sparklineStyle)
                        .frame(height: 30)
                        .padding(.horizontal, 26)
                        .padding(.top, 10)

                    Spacer(minLength: 8)

                    simulationRow
                        .padding(.horizontal, 22)

                    recentReps
                        .padding(.horizontal, 22)
                        .padding(.top, 12)

                    Color.clear.frame(height: 84) // clears the floating tab bar
                }
            }
        }
        .background(Instrument.bg.ignoresSafeArea())
        .sheet(isPresented: $showDevicePicker) {
            DevicePickerSheet(client: bleClient)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showGATTInspector) {
            GATTInspectorSheet(client: bleClient)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSessionInfo) {
            SessionInfoSheet()
                .preferredColorScheme(.dark)
        }
        .onAppear {
            // Screenshot / demo hook: open the device list straight away.
            if ProcessInfo.processInfo.arguments.contains("-mfx-show-picker") {
                showDevicePicker = true
            }
            session.setManualSetBoundariesEnabled(manualSetBoundaries)
            session.setVLThresholdPercent(vlThresholdPercent)
            session.setAutomaticExerciseRecognitionEnabled(true)
            session.applyExerciseConfiguration()
            syncMotionMode()
        }
        .onChange(of: storedMotionMode) { _, newValue in
            applyRequestedMode(MFXMotionMode(rawValue: newValue) ?? .vertical)
        }
        .onChange(of: session.isCapturingRep) { _, capturing in
            guard !capturing,
                  session.activeTrainingSet == nil,
                  let pending = pendingMotionMode else { return }
            activate(pending)
        }
        .onChange(of: session.activeTrainingSet?.id) { _, activeID in
            guard activeID == nil, let pending = pendingMotionMode else { return }
            activate(pending)
        }
        // The recorder owns reset / session switching; mirror whichever
        // exercise context it ends up with into the engine's deadlift opt-ins.
        .onChange(of: session.metadata) { _, _ in
            session.applyExerciseConfiguration()
        }
        .onChange(of: manualSetBoundaries) { _, enabled in
            session.setManualSetBoundariesEnabled(enabled)
        }
        .onChange(of: vlThresholdPercent) { _, percent in
            session.setVLThresholdPercent(percent)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Text("MFX")
                    .font(.system(size: 15, weight: .bold))
                    .tracking(1.2)
                    .foregroundStyle(Instrument.accent)

                Rectangle()
                    .fill(Instrument.lineStrong)
                    .frame(width: 1, height: 13)

                Text(session.automaticExerciseRecognitionEnabled
                     ? "速度训练 · 自动识别"
                     : "速度训练 · \(title(for: motionMode))\(isHorizontal ? " Beta" : "")")
                    .font(.system(size: 11))
                    .foregroundStyle(Instrument.dim2)

                Spacer()

                Button {
                    showSessionInfo = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 10, weight: .semibold))
                        Text("本场信息")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Instrument.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Instrument.accent.opacity(0.10), in: Capsule())
                }
                .accessibilityLabel("填写本场信息：动作、负荷、运动员等")

                if session.boundaryModeForCurrentWorkout == .manual {
                    Button {
                        session.reset()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Instrument.accent)
                            .frame(width: 36, height: 36)
                            .background(Instrument.surface, in: Circle())
                    }
                    .disabled(session.reps.isEmpty && session.frameCount == 0)
                    .opacity(session.reps.isEmpty && session.frameCount == 0 ? 0.4 : 1)
                    .accessibilityLabel("结束本次训练并开始新一场")
                }
            }

            if !session.automaticExerciseRecognitionEnabled {
                motionModeBar
            }

            if isHorizontal {
                Text("水平 Beta：已接线，尚未 validation，不承诺精度。只支持单向推，不支持往返/滚杆。")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Instrument.dim2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let summary = SessionExercisePresentation.summary(session.metadata) {
                Text(summary)
                    .font(.system(size: 10))
                    .foregroundStyle(Instrument.dim)
                    .lineLimit(2)
            }
        }
    }

    /// Compact two-way direction switch. It stays tappable while a rep is
    /// being captured — the choice is queued and applied when the rep closes,
    /// so a set that is already moving is never re-axed halfway.
    private var motionModeBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                modeSegment(.vertical)
                modeSegment(.horizontal)
            }
            .padding(2)
            .background(Instrument.surface, in: Capsule())
            .overlay(Capsule().stroke(Instrument.line, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("动作方向")

            Group {
                if let pending = pendingMotionMode {
                    Text("\(title(for: pending)) · 本组结束后生效")
                } else if isRecording {
                    Text("录制中")
                } else if isHorizontal {
                    Text("Beta · 未验证")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(Instrument.dim2)
            .lineLimit(1)

            Spacer(minLength: 0)
        }
    }

    private func modeSegment(_ mode: MFXMotionMode) -> some View {
        let selected = motionMode == mode
        return Button {
            storedMotionMode = mode.rawValue
        } label: {
            Text(mode == .horizontal ? "水平 Beta" : "竖直")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(selected ? Instrument.bg : Instrument.dim)
                .padding(.horizontal, 13)
                .padding(.vertical, 5)
                .background {
                    if selected {
                        Capsule().fill(Instrument.accent)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode == .horizontal
                            ? "水平动作方向（Beta，尚未 validation）"
                            : "竖直动作方向")
        .accessibilityHint(
            (isRecording || session.activeTrainingSet != nil)
                ? "本组进行中，切换将在本组结束后生效"
                : "切换动作方向"
        )
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func title(for mode: MFXMotionMode) -> String {
        mode == .horizontal ? "水平" : "竖直"
    }

    // MARK: - Connection row

    /// Explicit arming/calibration status: a user must never think reps are
    /// being recorded while the engine is still calibrating or unarmed.
    private var armingNotice: some View {
        let isCalibrating = session.armingState == .calibrating
        let title = isCalibrating
            ? "标定中 · 尚未开始记录动作"
            : "未武装 · 静置后自动重标定并开始记录"
        let detail = isCalibrating
            ? "请保持传感器静止片刻；期间原始包仍保留，可回放恢复。"
            : "已自动重标定 \(session.calibrationRetryCount) 次；此前原始包保留可回放。"
        return VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
            Text(detail)
                .font(.system(size: 9.5))
                .foregroundStyle(Instrument.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)。\(detail)")
    }

    private func qualityNotice(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 9.5))
                .foregroundStyle(Instrument.dim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Instrument.surface2, in: RoundedRectangle(cornerRadius: 12))
    }

    private var connectionRow: some View {
        HStack(spacing: 10) {
            statusChip
            Spacer()

            if session.isSimulating {
                Text("\(session.frameCount) 帧")
                    .font(Typeface.instrumentMono(12, weight: .medium))
                    .foregroundStyle(Instrument.dim2)
            } else if bleClient.state.isLive {
                Button("断开") { bleClient.disconnect() }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Instrument.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Instrument.accent.opacity(0.10), in: Capsule())
            } else {
                Button {
                    showDevicePicker = true
                } label: {
                    HStack(spacing: 6) {
                        if bleClient.state.isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Instrument.accent)
                        }
                        Text("连接设备")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Instrument.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(Instrument.accent)
                }
                .disabled(bleClient.state.isBusy)
            }
        }
    }

    private var statusChip: some View {
        let display = statusDisplay
        return HStack(spacing: 7) {
            Circle()
                .fill(display.color)
                .frame(width: 6, height: 6)
            Text(display.text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Instrument.dim)
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Instrument.surface, in: Capsule())
    }

    private var statusDisplay: (text: String, color: Color) {
        if session.isSimulating { return ("模拟中", Instrument.accent) }
        switch bleClient.state {
        case .idle: return ("未连接", Instrument.dim2)
        case .scanning:
            return (bleClient.devices.isEmpty ? "扫描中…" : "发现 \(bleClient.devices.count) 台", Color.yellow)
        case .connecting(let name): return ("连接 \(name)…", Color.yellow)
        case .discoveringServices: return ("握手…", Color.yellow)
        case .subscribing: return ("订阅数据…", Color.yellow)
        case .ready:
            if bleClient.dataStreamIsLive { return ("数据流已开", Instrument.accent) }
            if bleClient.streamActivationAttempts > 0 { return ("已发启动命令", Color.yellow) }
            return ("已连接 · 等数据", Color.yellow)
        case .disconnected: return ("已断开", Instrument.dim2)
        case .failed: return ("连接异常", Color.red)
        }
    }

    /// Compact GATT summary; tap for the full service/characteristic dump.
    private var gattRow: some View {
        let notifyCount = bleClient.gattServices.reduce(0) { $0 + $1.notifiableCount }
        let vendorCount = bleClient.gattServices.filter(\.isVendorService).count
        let dataFrames = bleClient.frameCounts[MFXProtocol.accelerometerCharacteristicUUID] ?? 0
        let live = bleClient.dataStreamIsLive
        return Button {
            showGATTInspector = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 10, weight: .semibold))
                Text("GATT \(bleClient.gattServices.count) 服务 · \(vendorCount) 厂商 · \(notifyCount) 可订阅")
                    .font(Typeface.instrumentMono(10.5, weight: .medium))
                Spacer()
                Text(live ? "EA03 \(dataFrames) 帧" : "无数据帧")
                    .font(Typeface.instrumentMono(10.5, weight: .medium))
                    .foregroundStyle(live ? Instrument.accent : Color.orange)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(Instrument.dim2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Training set panel (1B)

    private var activeTrainingSet: MFXTrainingSet? {
        session.activeTrainingSet
    }

    private var visibleTrainingSet: MFXTrainingSet? {
        session.activeTrainingSet
            ?? session.lastEndedTrainingSet
            ?? session.trainingWorkout?.sets.last
    }

    /// Compact, glanceable set context. Automatic recording is the default:
    /// no start/end buttons. Manual set controls appear only in the advanced
    /// manual mode. Reaching a target or VL threshold never changes the state.
    private var setPanel: some View {
        let set = visibleTrainingSet
        let active = activeTrainingSet
        let isAutomatic = session.boundaryModeForCurrentWorkout == .automatic
        let quality = qualitySummary(
            for: set,
            isActive: active != nil,
            isAutomatic: isAutomatic
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(setTitle(
                        for: set,
                        isActive: active != nil,
                        isAutomatic: isAutomatic
                    ))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Instrument.ink)
                        .lineLimit(1)

                    if let set,
                       let exercise = set.exercise ?? set.exerciseRecognition?.exercise {
                        exerciseLine(for: set, exercise: exercise)
                    }

                    HStack(spacing: 7) {
                        Text(targetText(for: set, isAutomatic: isAutomatic))
                            .font(.system(size: 10))
                            .foregroundStyle(
                                set?.targetReached == true ? Instrument.accent : Instrument.dim
                            )
                            .lineLimit(1)
                        if active == nil,
                           let set,
                           set.isEnded,
                           let endedAt = set.endedAtDate {
                            RestTimerText(startedAt: endedAt)
                        }
                    }
                }

                Spacer(minLength: 4)

                if isAutomatic {
                    Text("自动记录")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Instrument.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Instrument.accent.opacity(0.12), in: Capsule())
                } else {
                    Button(active == nil ? "开始本组" : "结束本组") {
                        if active == nil {
                            _ = session.beginTrainingSet(
                                vlThresholdPercent: MFXVLPolicy(
                                    thresholdPercent: vlThresholdPercent
                                ).thresholdPercent
                            )
                        } else {
                            _ = session.endTrainingSet()
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(active == nil ? Instrument.bg : Instrument.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(
                        active == nil ? Instrument.accent : Instrument.accent.opacity(0.12),
                        in: Capsule()
                    )
                    .buttonStyle(.plain)
                    .disabled(isRecording)
                    .opacity(isRecording ? 0.55 : 1)
                    .accessibilityHint(isRecording ? "本次动作识别完成后可用" : "显式开始或结束当前组")
                }

                Button {
                    isCoachVoiceMuted.toggle()
                } label: {
                    Image(systemName: isCoachVoiceMuted
                          ? "speaker.slash.fill"
                          : "speaker.wave.2.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isCoachVoiceMuted ? Instrument.dim2 : Instrument.accent)
                        .frame(width: 30, height: 30)
                        .background(Instrument.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCoachVoiceMuted ? "开启语音提示" : "静音")
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(vlText(for: set))
                    .font(Typeface.instrumentMono(12, weight: .semibold))
                    .foregroundStyle(vlColor(for: set))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Text("阈值 \(thresholdText(for: set))")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Instrument.dim2)
                    .lineLimit(1)
            }

            Text(quality.text)
                .font(.system(size: 9.5))
                .foregroundStyle(quality.color)
                .lineLimit(2)
        }
        .padding(12)
        .background(Instrument.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Instrument.line, lineWidth: 1)
        )
    }

    private func setTitle(
        for set: MFXTrainingSet?,
        isActive: Bool,
        isAutomatic: Bool
    ) -> String {
        guard let set else {
            return isAutomatic ? "自动识别动作 · 等待首次动作" : "尚未开始组"
        }
        if isActive { return "第 \(set.setIndex) 组 · 进行中" }
        return set.isEnded ? "第 \(set.setIndex) 组 · 已结束" : "第 \(set.setIndex) 组"
    }

    /// Per-set exercise type + recognition state. Automatic results are
    /// provisional until confirmed or changed in the history detail.
    private func exerciseLine(for set: MFXTrainingSet, exercise: String) -> some View {
        let label = SessionExercisePresentation.label(for: exercise) ?? exercise
        let recognition = set.exerciseRecognition
        let isLabeled = set.isExerciseLabeled
        let stateText: String
        if isLabeled {
            stateText = "已标注"
        } else if let recognition {
            stateText = "待标注 · " + confidenceText(recognition.confidence)
        } else {
            if session.automaticExerciseRecognitionEnabled {
                stateText = "待标注"
            } else {
                stateText = ""
            }
        }
        let prefix = set.exercise == nil ? "建议 " : "动作 "
        let combined: String
        if stateText.isEmpty {
            combined = prefix + label
        } else {
            combined = prefix + label + " · " + stateText
        }
        return Text(combined)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Instrument.ink)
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

    private func targetText(for set: MFXTrainingSet?, isAutomatic: Bool) -> String {
        guard let set, let target = set.targetReps else {
            if set == nil, isAutomatic, let target = session.metadata.repsTarget {
                return "目标 \(target) 次 · 等待首次动作"
            }
            return set == nil ? "目标次数未设" : "本组未设目标次数"
        }
        if set.targetReached {
            return "目标 \(target) 次 · \(set.completedReps)/\(target) 已达成"
        }
        return "目标 \(target) 次 · \(set.completedReps)/\(target)"
    }

    private func thresholdText(for set: MFXTrainingSet?) -> String {
        let value = set?.policy.thresholdPercent
            ?? MFXVLPolicy(thresholdPercent: vlThresholdPercent).thresholdPercent
        return percentText(value)
    }

    private func percentText(_ value: Double) -> String {
        value.rounded() == value
            ? String(format: "%.0f%%", value)
            : String(format: "%.1f%%", value)
    }

    private func vlText(for set: MFXTrainingSet?) -> String {
        guard let set, let rep = set.reps.last else { return "VL —" }
        guard let loss = rep.velocityLossPercent else { return "VL —" }
        if loss < 0 {
            return "较此前最好 +\(percentText(abs(loss)))"
        }
        let measured = "VL \(percentText(loss))"
        return rep.voiceEligible ? measured : "\(measured) · 仅显示"
    }

    private func vlColor(for set: MFXTrainingSet?) -> Color {
        guard let rep = set?.reps.last, rep.voiceEligible else { return Instrument.dim2 }
        return Instrument.ink
    }

    private func qualitySummary(
        for set: MFXTrainingSet?,
        isActive: Bool,
        isAutomatic: Bool
    ) -> (text: String, color: Color) {
        guard let set else {
            return (
                isAutomatic
                    ? "自动记录 · 20 秒无动作收组，15 分钟无动作结束训练"
                    : "质量门：等待开始本组",
                Instrument.dim2
            )
        }
        var reasons = set.reps.last?.qualityReasons ?? []
        if reasons.contains(.setAdviceSuspended) {
            for reason in set.gateReasons where !reasons.contains(reason) {
                reasons.append(reason)
            }
        } else if set.reps.last == nil {
            reasons = set.gateReasons
        }
        if !reasons.isEmpty {
            let details = reasons.map(\.explanation).joined(separator: "；")
            return ("VL 不播报：\(details)", .orange)
        }
        if set.reps.last != nil {
            if MFXVLVoiceRelease.isVLAdviceVoiceEnabled {
                return ("质量门通过", Instrument.dim)
            }
            return ("质量门通过 · VL 语音待薄验证后开放", Instrument.dim)
        }
        return (
            isActive ? "质量门通过，等待首次完成" : "质量门：等待开始本组",
            Instrument.dim
        )
    }

    // MARK: - Live readout

    private var liveReadout: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("实时 · 瞬时速度")
                    .font(Typeface.instrumentMono(11, weight: .medium))
                    .tracking(2)
                    .foregroundStyle(Instrument.dim2)
                Spacer(minLength: 6)
                Text("非最终 rep 成绩")
                    .font(.system(size: 10))
                    .foregroundStyle(Instrument.dim2)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.2f", abs(session.liveVelocity)))
                    .font(Typeface.instrumentNumber(100))
                    .monospacedDigit()
                    .foregroundStyle(liveVelocityColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                Text("m/s")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Instrument.dim)
                    .padding(.bottom, 4)
            }
            .padding(.top, 2)

            Text("实时积分值 · 精度未验证")
                .font(.system(size: 10))
                .foregroundStyle(Instrument.dim2)
                .padding(.top, 4)

            latestRepLine
                .padding(.top, 8)

            HStack(alignment: .firstTextBaseline) {
                Text("速度刻度 · 绝对值")
                    .font(.system(size: 10))
                    .foregroundStyle(Instrument.dim2)
                Spacer(minLength: 6)
                Text("不按力量/速度分区")
                    .font(.system(size: 9))
                    .foregroundStyle(Instrument.dim2)
            }
            .padding(.top, 12)

            LiveVelocityScale(velocity: session.liveVelocity)
                .padding(.top, 4)

            statStrip
                .padding(.top, 16)

            displacementCard
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Glanceable values for the most recently completed rep: the recorded
    /// mean (MCV / net-travel mean in horizontal) and peak, to two decimals.
    /// The live number above remains clearly labelled as an instantaneous
    /// integration value and is not presented as a result.
    private var latestRepLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("最近完成")
                .font(.system(size: 10))
                .tracking(0.8)
                .foregroundStyle(Instrument.dim2)
            Spacer(minLength: 4)
            if let rep = lastCompletedRep {
                Text(String(format: "%02d", rep.index))
                    .font(Typeface.instrumentMono(11))
                    .foregroundStyle(Instrument.accent)
                Text("均 \(String(format: "%.2f", displayedSpeed(rep.meanVelocity))) · 峰 \(String(format: "%.2f", displayedSpeed(rep.peakVelocity))) m/s")
                    .font(Typeface.instrumentMono(12, weight: .medium))
                    .foregroundStyle(Instrument.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if rep.concentricFirst {
                    ConcentricFirstTag(style: .instrument)
                }
            } else {
                Text("尚无完成次")
                    .font(.system(size: 11))
                    .foregroundStyle(Instrument.dim2)
            }
        }
    }

    /// Vertical keeps the quiet steel tone for the eccentric phase; horizontal
    /// has no such phase, so the number is direction-neutral.
    private var liveVelocityColor: Color {
        guard !isHorizontal else { return Instrument.accent }
        return session.liveVelocity < -0.02 ? Instrument.ecc : Instrument.accent
    }

    /// Same rule for the trace: horizontal flips neither "positive = lift" nor
    /// "negative = lower", it only shows speed.
    private var sparklineStyle: VelocitySparkline.Style {
        guard isHorizontal else { return .instrument }
        return VelocitySparkline.Style(
            positive: Instrument.accent,
            negative: Instrument.dim2,
            rest: Color.white.opacity(0.12)
        )
    }

    private var statStrip: some View {
        HStack(spacing: 0) {
            statCell("最高峰值", String(format: "%.2f", displayedPeak), unit: "m/s")
            Rectangle().fill(Instrument.line).frame(width: 1, height: 34)
            statCell("已完成均速", String(format: "%.2f", displayedMean), unit: "m/s")
            Rectangle().fill(Instrument.line).frame(width: 1, height: 34)
            statCell("已完成次", String(format: "%02d", session.reps.count), unit: "")
        }
        .padding(.vertical, 12)
        .background(Instrument.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Instrument.line, lineWidth: 1)
        )
    }

    private func statCell(_ label: String, _ value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .regular))
                .tracking(0.8)
                .foregroundStyle(Instrument.dim2)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(Typeface.instrumentMono(19))
                    .foregroundStyle(Instrument.ink)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 10))
                        .foregroundStyle(Instrument.dim)
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displacementCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text("位移 · 本次动作")
                    .font(.system(size: 10))
                    .tracking(0.8)
                    .foregroundStyle(Instrument.dim2)
                Spacer()
                Text(String(format: "%.3f", abs(session.liveDisplacement)))
                    .font(Typeface.instrumentMono(16))
                    .foregroundStyle(Instrument.ink)
                Text("m")
                    .font(.system(size: 10))
                    .foregroundStyle(Instrument.dim)
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Instrument.surface2)
                    Capsule()
                        .fill(Instrument.accent)
                        .frame(
                            width: geometry.size.width
                                * min(abs(session.liveDisplacement) / displacementFullScale, 1.0)
                        )
                    HStack(spacing: 0) {
                        ForEach(0..<4, id: \.self) { _ in
                            Rectangle()
                                .fill(Instrument.lineStrong)
                                .frame(width: 1, height: 6)
                            Spacer()
                        }
                        Rectangle()
                            .fill(Instrument.lineStrong)
                            .frame(width: 1, height: 6)
                    }
                }
            }
            .frame(height: 6)
        }
        .padding(12)
        .background(Instrument.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Instrument.line, lineWidth: 1)
        )
    }

    // MARK: - Simulation

    private var simulationRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 12))
                .foregroundStyle(Instrument.accent)
            Text("模拟数据")
                .font(.system(size: 12))
                .foregroundStyle(Instrument.dim)
            Spacer()
            Text(isHorizontal
                 ? "合成流只有竖直深蹲，水平请用真机"
                 : "无硬件时用合成深蹲流驱动界面")
                .font(.system(size: 10))
                .foregroundStyle(Instrument.dim2)
            Toggle("", isOn: Binding(
                get: { session.isSimulating },
                set: { $0 ? session.startSimulation() : session.stopSimulation() }
            ))
            .labelsHidden()
            .tint(Instrument.accent)
            // The demo stream is a synthetic squat: it cannot stand in for a
            // horizontal push. Still allow switching it OFF if it is running.
            .disabled(bleClient.state.isLive || (isHorizontal && !session.isSimulating))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Instrument.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Instrument.line, lineWidth: 1)
        )
    }

    // MARK: - Recent reps

    private var recentReps: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近动作")
                    .font(.system(size: 10))
                    .tracking(1)
                    .foregroundStyle(Instrument.dim2)
                Spacer()
                Text("本次训练 · 共 \(session.reps.count) 次")
                    .font(.system(size: 10))
                    .foregroundStyle(Instrument.dim2)
            }
            .padding(.bottom, 7)

            if session.reps.isEmpty {
                Text(emptyHint)
                    .font(.system(size: 11))
                    .foregroundStyle(Instrument.dim2)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(session.reps.suffix(3).reversed())) { rep in
                    repRow(rep)
                }
            }

            Text("本场数据为加速度积分实时值，精度未验证；当前 L1 基线为开发集（参考等级 C），不能用于验收。详见 docs/L1-BASELINE.md。")
                .font(.system(size: 9))
                .lineSpacing(2)
                .foregroundStyle(Instrument.dim2)
                .padding(.top, 7)
        }
    }

    private var emptyHint: String {
        if session.isSimulating {
            if let discard = session.lastDiscardMessage { return "上一段动作被丢弃：\(discard)" }
            return "正在采集，第一次完成后会显示在这里…"
        }
        if bleClient.state.isLive, !bleClient.dataStreamIsLive {
            return "已连上传感器，但 9949EA03 还没推帧——点开 GATT 诊断里的「重新激活数据流」，或断开重连。"
        }
        if bleClient.state.isLive, session.frameCount > 0, session.reps.isEmpty {
            return isHorizontal
                ? "收到数据流。触发一次动作需要先静置 0.6 秒，再开始推。"
                : "收到数据流。触发一次动作需要先静置 0.6 秒，再开始下蹲。"
        }
        return "等待第一次动作数据…"
    }

    private func repRow(_ rep: RepSummary) -> some View {
        let peak = isHorizontal ? abs(rep.peakVelocity) : rep.peakVelocity
        let mean = isHorizontal ? abs(rep.meanVelocity) : rep.meanVelocity
        return HStack(spacing: 10) {
            Text(String(format: "%02d", rep.index))
                .font(Typeface.instrumentMono(11))
                .foregroundStyle(Instrument.accent)
                .frame(width: 24, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(String(format: "峰 %.2f · 均 %.2f m/s", peak, mean))
                        .font(Typeface.instrumentMono(13, weight: .medium))
                        .foregroundStyle(Instrument.ink)
                    if rep.concentricFirst {
                        ConcentricFirstTag(style: .instrument)
                    }
                }
                Text(String(format: "幅度 %.3f m · %.2f s", rep.distance, rep.duration))
                    .font(Typeface.instrumentMono(10, weight: .regular))
                    .foregroundStyle(Instrument.dim2)
            }

            Spacer()

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Instrument.surface2)
                    Capsule()
                        .fill(Instrument.accent)
                        .frame(width: geometry.size.width * min(peak / 1.3, 1.0))
                }
            }
            .frame(width: 68, height: 4)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(Instrument.line).frame(height: 1)
        }
    }

    // MARK: - Motion direction plumbing

    /// Deadlift-style lifts start with an ascent (no prior descent) and
    /// touch-and-go sets have no 1.2 s quiet gap between reps. The engine
    /// needs both `concentricFirstAllowed` and `continuousRepsEnabled`; the
    /// exercise picker in「本场信息」is the single place that turns them on.
    /// Adopt the persisted direction without starting a new session: the view
    /// can reappear after a tab switch while packets keep flowing, and a view
    /// appearance must never wipe the in-progress capture.
    private func syncMotionMode() {
        guard !session.automaticExerciseRecognitionEnabled else { return }
        guard !isRecording, session.activeTrainingSet == nil else { return }
        pendingMotionMode = nil
        session.engine.motionMode = motionMode
    }

    private func applyRequestedMode(_ mode: MFXMotionMode) {
        guard !session.automaticExerciseRecognitionEnabled else { return }
        guard mode != session.engine.motionMode else {
            pendingMotionMode = nil
            return
        }
        guard !isRecording, session.activeTrainingSet == nil else {
            pendingMotionMode = mode
            return
        }
        activate(mode)
    }

    /// A direction change starts a new session: the old reps are flushed to
    /// their own archive (with the old `motionMode`) and the engine relearns
    /// gravity / the horizontal axis. Carrying reps across a switch would put
    /// two measurement axes under one top-level `motionMode` in the schema-2
    /// sidecar, which is exactly what offline analysis cannot untangle.
    private func activate(_ mode: MFXMotionMode) {
        guard !isRecording else {
            pendingMotionMode = mode
            return
        }
        pendingMotionMode = nil
        session.reset()
        session.engine.motionMode = mode
    }
}

/// Product gate for the two VL-dependent voice cues. The earlier agreed
/// sequence opens VL voice only after the thin validation passes; the
/// launch argument lets an operator exercise the path during validation.
/// Rep-count and set-end announcements are not gated by this flag.
enum MFXVLVoiceRelease {
    static var isVLAdviceVoiceEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-mfx-enable-vl-voice")
    }
}

/// Count-up rest timer between sets. It starts when a set is explicitly ended
/// and stops when the next set is explicitly started; it never auto-starts a
/// set or changes the training state.
private struct RestTimerText: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
            Text(String(format: "休息 %02d:%02d", elapsed / 60, elapsed % 60))
                .font(Typeface.instrumentMono(10, weight: .regular))
                .foregroundStyle(Instrument.dim)
                .monospacedDigit()
        }
    }
}

// MARK: - Session context form

/// The sheet behind「本场信息」: optional training context that gives the raw
/// numbers a meaning (exercise, load, set, target reps, athlete, notes).
///
/// It only edits `session.metadata` through the recorder. The recorder owns
/// reset/switch lifecycle, so this view never clears or copies context on its
/// own. Choosing 硬拉 mirrors the exercise's engine opt-ins onto the engine.
struct SessionInfoSheet: View {
    @EnvironmentObject private var session: MFXSessionRecorder
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mfx.vlThresholdPercent") private var vlThresholdPercent = 20.0
    @AppStorage("mfx.manualSetBoundaries") private var manualSetBoundaries = false

    @State private var exerciseOverrideKey = ""
    @State private var athlete = ""
    @State private var loadText = ""
    @State private var repsTargetText = ""
    @State private var vlThresholdText = ""
    @State private var manualBoundarySelection = false
    @State private var notes = ""
    @State private var validationMessage: String?
    @State private var loaded = false

    private var exerciseChoices: [(key: String, label: String)] {
        var choices: [(key: String, label: String)] = [("", "自动建议（默认）")]
        choices.append(contentsOf: SessionExercisePresentation.options)
        if !exerciseOverrideKey.isEmpty,
           !choices.contains(where: { $0.key == exerciseOverrideKey }) {
            choices.append((
                exerciseOverrideKey,
                "其他（\(SessionExercisePresentation.label(for: exerciseOverrideKey) ?? exerciseOverrideKey)）"
            ))
        }
        return choices
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("训练上下文") {
                    TextField("运动员（可选）", text: $athlete)
                    TextField("负荷 kg（可选）", text: $loadText)
                        .keyboardType(.decimalPad)
                    TextField("目标次数（可选）", text: $repsTargetText)
                        .keyboardType(.numberPad)
                }

                Section {
                    TextField("VL 阈值 %（默认 20）", text: $vlThresholdText)
                        .keyboardType(.decimalPad)
                } header: {
                    Text("VL 提示")
                } footer: {
                    Text("阈值只影响之后新开的组；进行中的组沿用开始时的阈值。VL 语音的正式开放仍以薄验证通过为准。")
                }

                Section {
                    Toggle("手动组边界（默认关）", isOn: $manualBoundarySelection)
                    Picker("预填建议（高级）", selection: $exerciseOverrideKey) {
                        ForEach(exerciseChoices, id: \.key) { choice in
                            Text(choice.label).tag(choice.key)
                        }
                    }
                    if SessionExercisePresentation.isDeadlift(exerciseOverrideKey) {
                        Text("按手动指定的硬拉配置：向心优先 + 连续组（试验），尚未做真机精度验证。")
                            .font(.caption)
                            .foregroundStyle(Instrument.dim)
                    }
                    if SessionExercisePresentation.isSledPush(exerciseOverrideKey) {
                        Text("按手动指定的水平配置：只支持单向推，尚未 validation，不承诺精度。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let hint = SessionExercisePresentation.roadmapHint(for: exerciseOverrideKey) {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("高级（默认不显示）")
                } footer: {
                    Text("默认：打开即记，首个 rep 的自动识别只作为建议预填，不最终定动作；20 秒无新动作自动关组，15 分钟无动作自动结束训练。训练结束后/下次打开会弹待标注卡片，也可在记录页随时按组标注；选定具体动作只作为之后新开组的预填建议并关闭自动识别，改回「自动建议」恢复。手动组边界只影响之后新开的训练。")
                }

                Section("备注") {
                    TextField("备注（可选）", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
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
            .background(Instrument.bg.ignoresSafeArea())
            .tint(Instrument.accent)
            .navigationTitle("本场信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(Instrument.dim)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear(perform: loadFromSession)
    }

    private func loadFromSession() {
        guard !loaded else { return }
        let metadata = session.metadata
        exerciseOverrideKey = session.manualExerciseOverride ?? ""
        athlete = metadata.athlete ?? ""
        loadText = metadata.loadKg.map(SessionExercisePresentation.weightText) ?? ""
        repsTargetText = metadata.repsTarget.map(String.init) ?? ""
        vlThresholdText = vlThresholdPercent.rounded() == vlThresholdPercent
            ? String(format: "%.0f", vlThresholdPercent)
            : String(format: "%.1f", vlThresholdPercent)
        manualBoundarySelection = manualSetBoundaries
        notes = metadata.notes ?? ""
        loaded = true
    }

    private func save() {
        let trimmedExercise = exerciseOverrideKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAthlete = athlete.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        let normalizedLoad = loadText
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let loadKg: Double?
        if normalizedLoad.isEmpty {
            loadKg = nil
        } else if let value = Double(normalizedLoad), value.isFinite, value >= 0 {
            loadKg = value
        } else {
            validationMessage = "负荷需为数字（kg），例如 100 或 102.5。"
            return
        }

        let trimmedTarget = repsTargetText.trimmingCharacters(in: .whitespacesAndNewlines)
        let repsTarget: Int?
        if trimmedTarget.isEmpty {
            repsTarget = nil
        } else if let value = Int(trimmedTarget), value > 0 {
            repsTarget = value
        } else {
            validationMessage = "目标次数需为正整数。"
            return
        }

        let normalizedVL = vlThresholdText
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let threshold = Double(normalizedVL),
              threshold.isFinite,
              threshold >= 1,
              threshold <= 100 else {
            validationMessage = "VL 阈值需为 1–100 之间的数字，例如 20。"
            return
        }

        validationMessage = nil
        vlThresholdPercent = threshold
        session.setVLThresholdPercent(threshold)
        manualSetBoundaries = manualBoundarySelection
        session.setManualSetBoundariesEnabled(manualBoundarySelection)
        session.setManualExerciseOverride(trimmedExercise.isEmpty ? nil : trimmedExercise)
        let metadata = MFXSessionMetadata(
            athlete: trimmedAthlete.isEmpty ? nil : trimmedAthlete,
            exercise: session.metadata.exercise,
            exerciseRecognition: session.metadata.exerciseRecognition,
            loadKg: loadKg,
            // Kept for old records that used the flat field; set identity
            // lives in training.sets[].
            setIndex: session.metadata.setIndex,
            repsTarget: repsTarget,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes
        )
        session.setMetadata(metadata)
        dismiss()
    }
}

/// Exercise keys stored in `MFXSessionMetadata.exercise` and the small
/// summaries shared by the training header, record header and sheet.
enum SessionExercisePresentation {
    static let options: [(key: String, label: String)] = [
        ("squat", "深蹲"),
        ("deadlift", "硬拉"),
        ("bench", "卧推"),
        ("press", "实力举"),
        ("barbellRow", "杠铃划船"),
        ("highPull", "高拉"),
        ("highClean", "高翻"),
        ("highSnatch", "高抓"),
        ("cmj", "CMJ"),
        ("mj", "MJ 纵跳摸高"),
        ("pullUp", "引体向上"),
        ("sledPush", "阻力撬·直推"),
        ("sledPushShuttle", "阻力撬·折返"),
        ("shuttle6m", "6 m 折返"),
        ("other", "其他")
    ]

    /// One-line honest capability note for the selected exercise. Everything
    /// not implemented yet must say so here instead of letting the picker
    /// imply that the current engine measures it. See docs/MASTER-PLAN.md.
    static func roadmapHint(for key: String?) -> String? {
        guard let key, !key.isEmpty else { return nil }
        switch key {
        case "squat", "bench", "deadlift", "press", "sledPush":
            return nil
        case "barbellRow", "highPull", "highClean", "highSnatch":
            return "路线图 P3：此动作需要新算法（3D 行程轴 / 陀螺姿态 / 接杠分割），当前不会产出可靠的 rep；本场只保存原始包。"
        case "cmj":
            return "路线图 P4：CMJ 需要新的跳跃模块与人身安装，当前不会产出可用的跳跃指标；本场只保存原始包。"
        case "mj":
            return "路线图 P4：MJ（纵跳摸高）按跳跃族处理，需跳跃模块 + 人身安装；当前不会产出可用的跳跃指标；本场只保存原始包。"
        case "pullUp":
            return "路线图 P4：引体向上需把传感器绑在人身（不是杠上）；当前竖直引擎可试，未验证。"
        case "sledPushShuttle":
            return "路线图 P5：折返切分尚未实现；当前只保存原始包。"
        case "shuttle6m":
            return "路线图 P5：6 m 折返需要折返切分 + 航向跟踪，尚未实现；当前只保存原始包。"
        default:
            return nil
        }
    }

    static func label(for key: String?) -> String? {
        guard let key, !key.isEmpty else { return nil }
        if key == "硬拉" { return "硬拉" }
        if key == "雪橇推" { return "雪橇推" }
        return options.first(where: { $0.key == key })?.label ?? key
    }

    static func isDeadlift(_ key: String?) -> Bool {
        key == "deadlift" || key == "硬拉"
    }

    static func isSledPush(_ key: String?) -> Bool {
        key == "sledPush" || key == "雪橇推"
    }

    static func weightText(_ kg: Double) -> String {
        guard kg.isFinite else { return "" }
        if kg.rounded() == kg { return String(format: "%.0f", kg) }
        return String(format: "%.1f", kg)
    }

    /// Compact context line, e.g. `深蹲 · 100 kg · 第 2 组 · 目标 5 次 · 运动员 张三`.
    static func summary(_ metadata: MFXSessionMetadata, includeNotes: Bool = false) -> String? {
        var parts: [String] = []
        if let key = metadata.exercise, !key.isEmpty {
            let name = label(for: key) ?? key
            parts.append(isDeadlift(key) ? "\(name)（向心优先 + 连续组·试验）" : name)
        }
        if let load = metadata.loadKg {
            let text = weightText(load)
            if !text.isEmpty { parts.append("\(text) kg") }
        }
        if let set = metadata.setIndex { parts.append("第 \(set) 组") }
        if let target = metadata.repsTarget { parts.append("目标 \(target) 次") }
        if let athlete = metadata.athlete?.trimmingCharacters(in: .whitespacesAndNewlines),
           !athlete.isEmpty {
            parts.append("运动员 \(athlete)")
        }
        if includeNotes,
           let notes = metadata.notes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !notes.isEmpty {
            parts.append("备注：\(notes)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct TrainingView_Previews: PreviewProvider {
    static var previews: some View {
        let client = MFXBLEClient()
        let recorder = MFXSessionRecorder(bleClient: client)
        return TrainingView()
            .environmentObject(client)
            .environmentObject(recorder)
            .preferredColorScheme(.dark)
    }
}
