import SwiftUI
import MFXCore

#if canImport(UIKit)
import UIKit
#endif

/// Session history: one card per rep plus CSV export / share.
struct SessionView: View {
    @EnvironmentObject private var session: MFXSessionRecorder

    @State private var exportedURL: URL?
    @State private var isSharing = false
    @State private var errorMessage: String?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.floor.ignoresSafeArea()

                if session.reps.isEmpty {
                    emptyState
                } else {
                    repList
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("训练记录")
                        .font(.headline.weight(.semibold))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: export) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(Theme.accent)
                    }
                    .disabled(session.reps.isEmpty)
                    .accessibilityLabel("导出 CSV")
                }
            }
            .sheet(isPresented: $isSharing) {
                if let url = exportedURL {
                    ShareSheet(items: [url])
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
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "list.clipboard")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(Theme.accent.opacity(0.55))
            Text("还没有训练记录")
                .font(.headline)
            Text("在「训练」页连接设备或打开模拟数据，\n完成的每一组动作都会记录在这里。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
        }
        .padding(32)
    }

    // MARK: - Rep list

    private var repList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                summaryHeader

                ForEach(session.reps) { rep in
                    repCard(rep)
                }

                if let url = exportedURL {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text")
                        Text("已导出 \(url.lastPathComponent)")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 6)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .padding(.bottom, 96) // clears the floating tab bar
        }
        .scrollIndicators(.hidden)
    }

    private var summaryHeader: some View {
        HStack(spacing: 0) {
            stat("组数", "\(session.reps.count)", accent: true)
            divider
            stat("最高峰值", String(format: "%.2f m/s", session.peakVelocity))
            divider
            stat("总幅度", String(format: "%.2f m", session.reps.map(\.distance).reduce(0, +)))
        }
        .padding(.vertical, 14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
        .padding(.bottom, 4)
    }

    private var divider: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: 1, height: 28)
    }

    private func stat(_ label: String, _ value: String, accent: Bool = false) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(accent ? Theme.accent : .primary)
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    private func repCard(_ rep: RepSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("#\(rep.index)")
                    .font(.system(size: 15, weight: .heavy, design: .monospaced))
                    .foregroundStyle(Theme.accent)
                Text(Self.timeFormatter.string(from: rep.startTime))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(String(format: "%.2f m", rep.distance))
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
            }

            HStack(spacing: 0) {
                statCell("峰值速度", String(format: "%.2f", rep.peakVelocity), unit: "m/s", accent: true)
                statCell("均值速度", String(format: "%.2f", rep.meanVelocity), unit: "m/s")
                statCell("时长", String(format: "%.2f", rep.duration), unit: "s")
            }

            // Peak-velocity bar: quick visual comparison between reps.
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.hairline)
                    Capsule()
                        .fill(Theme.accent.opacity(0.75))
                        .frame(width: geometry.size.width * min(rep.peakVelocity / 1.5, 1.0))
                }
            }
            .frame(height: 4)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Theme.hairline, lineWidth: 1)
        )
    }

    private func statCell(_ label: String, _ value: String, unit: String, accent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(accent ? Theme.accent : .primary)
                Text(unit)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            .preferredColorScheme(.dark)
    }
}
