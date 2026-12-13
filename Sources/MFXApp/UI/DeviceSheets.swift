import SwiftUI
import MFXCore

/// Sheet shown when the user taps 连接设备: lists nearby peripherals and lets
/// them pick the right unit (or retry the last one without scanning).
struct DevicePickerSheet: View {
    @ObservedObject var client: MFXBLEClient
    @Environment(\.dismiss) private var dismiss

    @State private var reconnectFailed = false

    private var sortedDevices: [MFXDiscoveredDevice] {
        client.devices.sorted { lhs, rhs in
            let lhsScore = MFXBLEClient.looksLikeMFX(lhs.name) ? 0 : 1
            let rhsScore = MFXBLEClient.looksLikeMFX(rhs.name) ? 0 : 1
            if lhsScore != rhsScore { return lhsScore < rhsScore }
            return lhs.rssi > rhs.rssi
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if client.canReconnectLastDevice {
                    Section {
                        Button {
                            if client.reconnectLastDevice() {
                                dismiss()
                            } else {
                                reconnectFailed = true
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundStyle(Theme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("重连上次设备")
                                        .font(.subheadline.weight(.semibold))
                                    Text(client.lastConnectedDeviceName ?? "免扫描，直接尝试上一次连接")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    } footer: {
                        if reconnectFailed {
                            Text("上次的设备现在不在附近，或已关机——用下面的扫描列表重新找。")
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    if sortedDevices.isEmpty {
                        if case .failed(let message) = client.state {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(message)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                        } else {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在扫描附近的蓝牙设备…")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 6)
                        }
                    } else {
                        ForEach(sortedDevices) { device in
                            Button {
                                client.connect(device)
                                dismiss()
                            } label: {
                                deviceRow(device)
                            }
                        }
                    }
                } header: {
                    Text(sortedDevices.isEmpty ? "附近设备" : "附近设备 · \(sortedDevices.count)")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("MFX 传感器没有出现在列表里？先确认它已开机，并在设备上开始一次测量/记录，再重新扫描。")
                        if case .failed(let message) = client.state {
                            Text(message)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    Button {
                        reconnectFailed = false
                        client.startScan()
                    } label: {
                        Label("重新扫描", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(Theme.accent)
                    }
                    .disabled(client.state == .scanning)
                }
            }
            .navigationTitle("连接 MFX 设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if client.devices.isEmpty, !client.state.isLive, client.state != .scanning {
                client.startScan()
            }
        }
    }

    private func deviceRow(_ device: MFXDiscoveredDevice) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.subheadline.weight(.medium))
                    if MFXBLEClient.looksLikeMFX(device.name) {
                        Text("MFX")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.18), in: Capsule())
                            .foregroundStyle(Theme.accent)
                    }
                }
                Text(device.id.uuidString)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.quaternary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            signalBars(rssi: device.rssi)
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
    }

    /// Three-bar RSSI indicator (0 = far, 3 = next to the phone).
    private func signalBars(rssi: Int) -> some View {
        let level: Int = rssi > -60 ? 3 : (rssi > -80 ? 2 : 1)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                Capsule()
                    .fill(index < level ? Theme.accent : Color.white.opacity(0.15))
                    .frame(width: 3, height: CGFloat(4 + index * 4))
            }
        }
        .accessibilityLabel("信号 \(level)/3")
    }
}

/// Read-only dump of the connected device's GATT tree — the evidence needed to
/// know whether the sensor exposes a vendor data service at all.
struct GATTInspectorSheet: View {
    let services: [MFXGATTService]
    let deviceName: String?
    let frameCount: Int
    @Environment(\.dismiss) private var dismiss

    private var notifiableCount: Int {
        services.reduce(0) { $0 + $1.notifiableCount }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("设备", deviceName ?? "—")
                    row("服务", "\(services.count)")
                    row("可订阅特征", "\(notifiableCount)")
                    row("已收到帧", "\(frameCount)")
                } footer: {
                    if notifiableCount == 0 {
                        Text("没有找到可订阅特征：设备可能还没进入推流状态。请在传感器上开始一次测量后重连。")
                            .foregroundStyle(.orange)
                    }
                }

                ForEach(services) { service in
                    Section {
                        if service.characteristics.isEmpty {
                            Text("（无特征）")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(service.characteristics) { characteristic in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(shortUUID(characteristic.uuid))
                                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        if characteristic.isNotifiable {
                                            Text("可订阅")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Theme.accent.opacity(0.18), in: Capsule())
                                                .foregroundStyle(Theme.accent)
                                        }
                                    }
                                    Text(characteristic.summary)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text(shortUUID(service.uuid))
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                            Spacer()
                            if service.isStandardAppleService {
                                Text("标准服务")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            } else {
                                Text("厂商服务")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }
            .navigationTitle("GATT 诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.system(size: 13, weight: .medium, design: .monospaced))
        }
    }

    /// 128-bit Apple base UUIDs print as their 16-bit short form.
    private func shortUUID(_ uuid: String) -> String {
        let lower = uuid.lowercased()
        if lower.hasSuffix("-0000-1000-8000-00805f9b34fb"), lower.count == 36 {
            return "0x" + lower.prefix(4).uppercased()
        }
        return lower
    }
}
