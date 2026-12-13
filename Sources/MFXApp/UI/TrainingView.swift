import SwiftUI
import MFXCore

/// Main training screen: link status, the live velocity readout, and the most
/// recent reps. Also hosts the demo playback switch so the app is usable on a
/// simulator without the sensor.
struct TrainingView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var showDevicePicker = false
    @State private var showGATTInspector = false

    /// Short phase label derived from the current velocity and displacement.
    private var phase: (label: String, symbol: String, color: Color) {
        if session.liveVelocity > 0.03 {
            return ("向心 · 上升", "arrow.up.right", Theme.accent)
        }
        if session.liveVelocity < -0.03 {
            return ("离心 · 下放", "arrow.down.right", Theme.eccentric)
        }
        return ("静止", "pause.fill", .secondary)
    }

    var body: some View {
        GeometryReader { _ in
            content
        }
        .background(Theme.floor.ignoresSafeArea())
        .onAppear {
            // Screenshot / demo hook: open the device list straight away.
            if ProcessInfo.processInfo.arguments.contains("-mfx-show-picker") {
                showDevicePicker = true
            }
        }
        .sheet(isPresented: $showDevicePicker) {
            DevicePickerSheet(client: bleClient)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showGATTInspector) {
            GATTInspectorSheet(
                services: bleClient.gattServices,
                deviceName: bleClient.lastConnectedDeviceName,
                frameCount: bleClient.frameCount
            )
            .preferredColorScheme(.dark)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 8)

            connectionBar
                .padding(.top, 14)
                .padding(.horizontal, 20)

            if !bleClient.gattServices.isEmpty || bleClient.state.isLive {
                diagnosticsRow
                    .padding(.top, 8)
                    .padding(.horizontal, 20)
            }

            Spacer(minLength: 12)

            liveReadout
                .padding(.horizontal, 20)

            Sparkline(samples: session.recentVelocities)
                .frame(height: 28)
                .padding(.horizontal, 24)
                .padding(.top, 4)

            Spacer(minLength: 6)

            demoBar
                .padding(.horizontal, 20)

            repFeed
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 84) // clears the floating tab bar
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg")
                .foregroundStyle(Theme.accent)
            Text("MFX 速度训练")
                .font(.headline.weight(.semibold))
            Spacer()
            Button {
                session.reset()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 38, height: 38)
                    .background(Theme.surface, in: Circle())
            }
            .disabled(session.reps.isEmpty && session.frameCount == 0)
            .opacity(session.reps.isEmpty && session.frameCount == 0 ? 0.4 : 1)
            .accessibilityLabel("清空本次训练")
        }
    }

    // MARK: - Connection bar

    private var connectionBar: some View {
        HStack(spacing: 10) {
            statusChip
            Spacer()
            if session.isSimulating {
                Text("\(session.frameCount) 帧")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            } else {
                connectButton
            }
        }
    }

    private var statusChip: some View {
        let display = statusDisplay
        return HStack(spacing: 7) {
            Circle()
                .fill(display.color)
                .frame(width: 7, height: 7)
            Text(display.text)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.surface, in: Capsule())
    }

    /// Compact GATT summary; tap for the full service/characteristic dump.
    private var diagnosticsRow: some View {
        let notifyCount = bleClient.gattServices.reduce(0) { $0 + $1.notifiableCount }
        let vendorCount = bleClient.gattServices.filter { !$0.isStandardAppleService }.count
        return Button {
            showGATTInspector = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 10, weight: .semibold))
                Text("GATT \(bleClient.gattServices.count) 服务 · \(notifyCount) 可订阅 · \(vendorCount) 厂商服务")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.surface, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var connectButton: some View {
        let busy = bleClient.state.isBusy
        Button {
            if bleClient.state.isLive {
                bleClient.disconnect()
            } else {
                showDevicePicker = true
            }
        } label: {
            HStack(spacing: 6) {
                if busy {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Theme.accent)
                }
                Text(bleClient.state.isLive ? "断开" : "连接设备")
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Theme.accent.opacity(bleClient.state.isLive ? 0.10 : 0.16), in: Capsule())
            .foregroundStyle(Theme.accent)
        }
        .disabled(busy)
    }

    private var statusDisplay: (text: String, color: Color) {
        if session.isSimulating {
            return ("模拟中", Theme.accent)
        }
        switch bleClient.state {
        case .idle:
            return ("未连接", .gray)
        case .scanning:
            return (bleClient.devices.isEmpty ? "扫描中…" : "发现 \(bleClient.devices.count) 台设备", .yellow)
        case .connecting(let name):
            return ("连接 \(name)…", .yellow)
        case .discoveringServices:
            return ("握手…", .yellow)
        case .subscribing:
            return ("订阅数据流…", .yellow)
        case .ready:
            return ("已连接", Theme.accent)
        case .disconnected:
            return ("已断开", .gray)
        case .failed(let message):
            return (message, .red)
        }
    }

    // MARK: - Live readout

    private var liveReadout: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: phase.symbol)
                    .font(.caption.weight(.bold))
                Text(phase.label)
                    .font(.caption.weight(.semibold))
                    .tracking(0.6)
            }
            .foregroundStyle(phase.color)

            Text(String(format: "%.2f", abs(session.liveVelocity)))
                .font(.system(size: 88, weight: .black, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(phase.color)

            Text("m/s")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)

            displacementCard
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background {
            RadialGradient(
                colors: [Theme.accent.opacity(0.13), .clear],
                center: .center,
                startRadius: 30,
                endRadius: 240
            )
            .allowsHitTesting(false)
        }
    }

    private var displacementCard: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("位移")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.2f", abs(session.liveDisplacement)))
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text("m")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            // Range-of-motion progress: 70 cm is a typical deep-squat travel.
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.hairline)
                    Capsule()
                        .fill(Theme.accent.opacity(0.85))
                        .frame(
                            width: geometry.size.width
                                * min(abs(session.liveDisplacement) / 0.70, 1.0)
                        )
                }
            }
            .frame(height: 6)

            HStack {
                metric("峰值速度", String(format: "%.2f m/s", session.peakVelocity))
                Spacer()
                metric("完成组数", "\(session.reps.count)")
                Spacer()
                metric("帧数", "\(session.frameCount)")
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Demo playback

    private var demoBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.badge.plus")
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("模拟数据")
                    .font(.subheadline.weight(.semibold))
                Text("无硬件时用合成深蹲流驱动界面与动作检测")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { session.isSimulating },
                set: { $0 ? session.startSimulation() : session.stopSimulation() }
            ))
            .labelsHidden()
            .tint(Theme.accent)
            .disabled(bleClient.state.isLive)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
    }

    // MARK: - Recent reps

    private var repFeed: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近动作")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !session.reps.isEmpty {
                    Text("共 \(session.reps.count) 组")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if session.reps.isEmpty {
                Text(emptyFeedHint)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(session.reps.suffix(2).reversed())) { rep in
                    repRow(rep)
                }
            }
        }
    }

    private var emptyFeedHint: String {
        if session.isSimulating {
            return "正在采集，第一组完成后会显示在这里…"
        }
        if bleClient.state.isLive, bleClient.frameCount == 0 {
            return "已订阅数据特征，但还没收到帧——请在传感器上开始一次测量后重试。"
        }
        return "等待第一组动作数据…"
    }

    private func repRow(_ rep: RepSummary) -> some View {
        HStack(spacing: 12) {
            Text("#\(rep.index)")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.accent)
                .frame(width: 34, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "峰值 %.2f · 均值 %.2f m/s", rep.peakVelocity, rep.meanVelocity))
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                Text(String(format: "幅度 %.2f m · %.2f s", rep.distance, rep.duration))
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.quaternary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Sparkline

/// 40-bar sparkline of recent velocity samples.
private struct Sparkline: View {
    let samples: [Double]

    var body: some View {
        GeometryReader { geometry in
            let window = Array(samples.suffix(40))
            let scale = max(0.5, window.map { abs($0) }.max() ?? 0.5)
            let barWidth = max(
                1,
                (geometry.size.width - CGFloat(max(window.count - 1, 0)) * 2) / CGFloat(max(window.count, 1))
            )
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(window.enumerated()), id: \.offset) { _, sample in
                    let ratio = min(abs(sample) / scale, 1.0)
                    let tint: Color = sample > 0.02
                        ? Theme.accent.opacity(0.85)
                        : sample < -0.02 ? Theme.eccentric.opacity(0.85) : Color.white.opacity(0.10)
                    Capsule()
                        .fill(tint)
                        .frame(
                            width: barWidth,
                            height: max(2, geometry.size.height * ratio)
                        )
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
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
