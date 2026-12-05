import SwiftUI
import MFXCore

/// Session history: rep table + CSV export.
struct SessionView: View {
    @ObservedObject private var session: MFXSessionRecorder
    @ObservedObject private var bleClient: MFXBLEClient

    @State private var exportMessage: String?
    @State private var exportedURL: URL?

    init(session: MFXSessionRecorder, bleClient: MFXBLEClient) {
        self.session = session
        self.bleClient = bleClient
    }

    var body: some View {
        NavigationStack {
            Group {
                if session.reps.isEmpty {
                    emptyState
                } else {
                    repTable
                }
            }
            .navigationTitle("记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: export) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(session.reps.isEmpty)
                }
            }
            .overlay(alignment: .bottom) {
                if let message = exportMessage {
                    Text(message)
                        .font(.footnote)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "list.clipboard")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text("还没有训练记录")
                .font(.headline)
            Text("连接设备开始训练，完成的动作会出现在这里。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 400)
        .padding()
    }

    private var repTable: some View {
        List {
            Section {
                repRow(1, summary: session.reps[0], sessionCount: session.reps.count)
            } header: {
                HStack {
                    Text("本次训练")
                        .font(.headline)
                    Spacer()
                    Text("\(session.reps.count) 组")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                if let url = exportedURL {
                    Text("已导出：\(url.lastPathComponent)")
                        .font(.footnote)
                }
            }

            ForEach(Array(session.reps.dropFirst().enumerated())) { offset, rep in
                repRow(offset + 2, summary: rep, sessionCount: session.reps.count)
            }
        }
        .listStyle(.plain)
    }

    private func repRow(_ index: Int, summary: RepSummary, sessionCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("#\(index)")
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundStyle(Color.accent)
                Text(timeago(summary.endTime))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(String(format: "%.2f m", summary.distance))
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            HStack(spacing: 12) {
                stat("峰值", String(format: "%.2f m/s", summary.peakVelocity))
                stat("均值", String(format: "%.2f m/s", summary.meanVelocity))
                stat("时长", String(format: "%.1f s", summary.duration))
            }
        }
        .padding(.vertical, 4)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .frame(minWidth: 64, alignment: .leading)
    }

    private func timeago(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        return "\(Int(seconds / 3600)) 小时前"
    }

    private func export() {
        do {
            let url = try session.exportCSV(to: FileManager.default.temporaryDirectory)
            exportedURL = url
            exportMessage = "已导出 \(session.reps.count) 组数据"
        } catch {
            exportMessage = "导出失败：\(error.localizedDescription)"
        }
    }
}
