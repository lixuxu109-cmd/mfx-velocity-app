import SwiftUI
import MFXCore

/// Direction A · 仪器盘 — the live training screen.
///
/// A single giant bar-speed reading with a velocity-zone strip, the current
/// displacement, a short trace, and the last reps. Built for glancing at the
/// phone between reps: one accent colour, tabular digits, no decoration.
struct TrainingView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var showDevicePicker = false
    @State private var showGATTInspector = false

    /// Action direction, persisted as "vertical" / "horizontal". Defaults to
    /// vertical (squat / press), the only direction the first engine shipped.
    @AppStorage(MFXMotionModePreference.key)
    private var storedMotionMode = MFXMotionMode.vertical.rawValue

    /// Direction picked while a rep was being captured. The engine keeps the
    /// basis it started with, so the change lands when that rep closes.
    @State private var pendingMotionMode: MFXMotionMode?

    /// Zones describe how fast the bar is moving, regardless of direction, so
    /// an eccentric 0.75 m/s reads 力量速度 instead of falling back to 力量.
    private var zone: VelocityZone { VelocityZone.zone(for: abs(session.liveVelocity)) }

    private var motionMode: MFXMotionMode {
        MFXMotionMode(rawValue: storedMotionMode) ?? .vertical
    }

    private var isHorizontal: Bool { motionMode == .horizontal }

    /// The engine must not change its measurement axis mid-rep. Read the
    /// engine's own flag (updated synchronously per frame) rather than the
    /// recorder's published copy, which trails by one frame.
    private var isRecording: Bool { session.engine.isCapturingRep }

    private var sessionMeanVelocity: Double {
        guard !session.reps.isEmpty else { return 0 }
        let total = session.reps.reduce(0) { $0 + $1.meanVelocity }
        return total / Double(session.reps.count)
    }

    /// Horizontal pushes are signed by the net travel; the live screen only
    /// reports magnitude and leaves the sign out of the readout.
    private var displayedPeak: Double {
        isHorizontal ? abs(session.peakVelocity) : session.peakVelocity
    }

    private var displayedMean: Double {
        isHorizontal ? abs(sessionMeanVelocity) : sessionMeanVelocity
    }

    /// Full scale of the displacement bar: a sled push is 1–2 m, a squat 0.7 m.
    private var displacementFullScale: Double { isHorizontal ? 2.0 : 0.70 }

    private var hasGATTData: Bool {
        !bleClient.gattServices.isEmpty || bleClient.state.isLive
    }

    var body: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                header
                    .padding(.horizontal, 22)
                    .padding(.top, 8)

                connectionRow
                    .padding(.horizontal, 22)
                    .padding(.top, 14)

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
        .background(Instrument.bg.ignoresSafeArea())
        .sheet(isPresented: $showDevicePicker) {
            DevicePickerSheet(client: bleClient)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showGATTInspector) {
            GATTInspectorSheet(client: bleClient)
            .preferredColorScheme(.dark)
        }
        .onAppear {
            // Screenshot / demo hook: open the device list straight away.
            if ProcessInfo.processInfo.arguments.contains("-mfx-show-picker") {
                showDevicePicker = true
            }
            syncMotionMode()
        }
        .onChange(of: storedMotionMode) { _, newValue in
            applyRequestedMode(MFXMotionMode(rawValue: newValue) ?? .vertical)
        }
        .onChange(of: session.isCapturingRep) { _, capturing in
            guard !capturing, let pending = pendingMotionMode else { return }
            activate(pending)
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

                Text("速度训练 · \(title(for: motionMode))")
                    .font(.system(size: 11))
                    .foregroundStyle(Instrument.dim2)

                Spacer()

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
                .accessibilityLabel("清空本次训练")
            }

            motionModeBar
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
                    Text("\(title(for: pending)) · 下组生效")
                } else if isRecording {
                    Text("录制中 · 下组生效")
                } else if isHorizontal {
                    Text("单向推 · 不支持往返/滚杆")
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
            Text(title(for: mode))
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
        .accessibilityLabel("\(title(for: mode))动作方向")
        .accessibilityHint(isRecording ? "录制中，切换将在下一组生效" : "切换动作方向")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func title(for mode: MFXMotionMode) -> String {
        mode == .horizontal ? "水平" : "竖直"
    }

    // MARK: - Connection row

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

    // MARK: - Live readout

    private var liveReadout: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("瞬时速度")
                .font(Typeface.instrumentMono(11, weight: .medium))
                .tracking(2)
                .foregroundStyle(Instrument.dim2)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.3f", abs(session.liveVelocity)))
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

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(zone.zoneLabel)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Instrument.ink)
                Text(zone.rangeText)
                    .font(Typeface.instrumentMono(11, weight: .regular))
                    .foregroundStyle(Instrument.dim2)
            }
            .padding(.top, 8)

            ZoneScale(velocity: abs(session.liveVelocity), style: .instrument)
                .padding(.top, 12)

            statStrip
                .padding(.top, 16)

            displacementCard
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            statCell("峰值", String(format: "%.3f", displayedPeak), unit: "m/s")
            Rectangle().fill(Instrument.line).frame(width: 1, height: 34)
            statCell("均值", String(format: "%.2f", displayedMean), unit: "m/s")
            Rectangle().fill(Instrument.line).frame(width: 1, height: 34)
            statCell("组数", String(format: "%02d", session.reps.count), unit: "")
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
                Text("共 \(session.reps.count) 组")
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
        }
    }

    private var emptyHint: String {
        if session.isSimulating {
            if let discard = session.lastDiscardMessage { return "上一段动作被丢弃：\(discard)" }
            return "正在采集，第一组完成后会显示在这里…"
        }
        if bleClient.state.isLive, !bleClient.dataStreamIsLive {
            return "已连上传感器，但 9949EA03 还没推帧——点开 GATT 诊断里的「重新激活数据流」，或断开重连。"
        }
        if bleClient.state.isLive, session.frameCount > 0, session.reps.isEmpty {
            return isHorizontal
                ? "收到数据流。触发一次动作需要先静置 0.6 秒，再开始推。"
                : "收到数据流。触发一次动作需要先静置 0.6 秒，再开始下蹲。"
        }
        return "等待第一组动作数据…"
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
                Text(String(format: "%.3f · %.3f m/s", peak, mean))
                    .font(Typeface.instrumentMono(13, weight: .medium))
                    .foregroundStyle(Instrument.ink)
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

    /// Adopt the persisted direction without starting a new session: the view
    /// can reappear after a tab switch while packets keep flowing, and a view
    /// appearance must never wipe the in-progress capture.
    private func syncMotionMode() {
        guard !isRecording else { return }
        pendingMotionMode = nil
        session.engine.motionMode = motionMode
    }

    private func applyRequestedMode(_ mode: MFXMotionMode) {
        guard mode != session.engine.motionMode else {
            pendingMotionMode = nil
            return
        }
        guard !isRecording else {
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
