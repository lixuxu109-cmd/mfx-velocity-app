import SwiftUI
import MFXCore

/// Main training screen: connection controls + live velocity/distance readout.
struct TrainingView: View {
    @EnvironmentObject private var bleClient: MFXBLEClient
    @EnvironmentObject private var session: MFXSessionRecorder

    /// How often the live readout refreshes (throttle UI updates).
    @State private var latestVelocity: Double = 0
    @State private var latestDisplacement: Double = 0
    @State private var liveUpdateTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ZStack {
                // Deep charcoal floor with a subtle radial glow behind the readout.
                Color(red: 0.07, green: 0.08, blue: 0.09)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    connectionBar
                        .padding(.top, 8)

                    Spacer()

                    liveReadout

                    Spacer()

                    repFeed
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle("MFX")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("MFX")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                }
            }
            .onReceive(bleClient.$connectionState) { state in
                switch state {
                case .subscribed:
                    startLiveUpdates()
                default:
                    stopLiveUpdates()
                }
            }
        }
    }

    // MARK: - Connection bar

    private var connectionBar: some View {
        HStack {
            statusChip
            Spacer()
            Button(action: { bleClient.connectFirstDevice() }) {
                Text("连接设备")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.accent.opacity(0.15))
                    .foregroundStyle(Color.accent)
                    .clipShape(Capsule())
            }
            .disabled(bleClient.connectionState == .connecting ||
                      bleClient.connectionState == .scanning ||
                      bleClient.connectionState == .discoveringServices)
        }
        .padding(.top, 12)
    }

    private var statusChip: some View {
        let (text, color) = statusDisplay
        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06))
        .clipShape(Capsule())
    }

    private var statusDisplay: (String, Color) {
        switch bleClient.connectionState {
        case .idle: return ("未连接", .gray)
        case .scanning: return ("扫描中…", .yellow)
        case .connecting: return ("连接中…", .yellow)
        case .discoveringServices: return ("握手…", .yellow)
        case .subscribed: return ("已连接", Color.accent)
        case .disconnected: return ("已断开", .gray)
        case .error(let message): return ("错误: \(message)", .red)
        }
    }

    // MARK: - Live readout

    private var liveReadout: some View {
        VStack(spacing: 12) {
            Text("瞬时速度")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .tracking(0.4)

            Text(String(format: "%.2f", latestVelocity))
                .font(.system(size: 88, weight: .heavy, design: .monospaced))
                .foregroundStyle(Color.accent)
                .monospacedDigit()

            Text("m/s")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)

            Divider()
                .overlay(Color.white.opacity(0.12))
                .padding(.vertical, 10)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%.2f", latestDisplacement))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                Text("m")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("位移")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .overlay(
            // Glow halo behind the big number.
            GeometryReader { geo in
                RadialGradient(
                    colors: [Color.accent.opacity(0.14), .clear],
                    center: .center,
                    startRadius: 40,
                    endRadius: geo.size.width * 0.6
                )
                .ignoresSafeArea()
            }
        )
    }

    // MARK: - Recent reps feed

    private var repFeed: some View {
        VStack(alignment: .leading, spacing: 6) {
            if session.reps.isEmpty {
                Text("等待第一组动作数据…")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(Array(session.reps.suffix(5).reversed())) { rep in
                    HStack {
                        Text("#\(rep.index)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(Color.accent)
                        Text(String(format: "峰值 %.2f m/s · 均值 %.2f m/s", rep.peakVelocity, rep.meanVelocity))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.2f m", rep.distance))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Live updates

    private func startLiveUpdates() {
        liveUpdateTask?.cancel()
        liveUpdateTask = Task {
            for await _ in session.velocityStream {
                latestVelocity = session.liveVelocity.last?.velocity ?? 0
                latestDisplacement = session.liveDistance.last?.displacement ?? 0
            }
        }
    }

    private func stopLiveUpdates() {
        liveUpdateTask?.cancel()
        liveUpdateTask = nil
    }
}
