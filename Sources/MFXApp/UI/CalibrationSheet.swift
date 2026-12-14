import SwiftUI
import MFXCore

/// Tape-measure calibration of the travel scale.
///
/// The engine estimates the accelerometer's effective scale from gravity; the
/// residual few percent is what dominates the ROM error. Measuring one known
/// travel with a tape measure and entering it here stores a per-unit factor
/// that is applied to velocity and displacement from then on.
struct CalibrationSheet: View {
    @ObservedObject var session: MFXSessionRecorder
    @Environment(\.dismiss) private var dismiss

    @State private var trueText = "0.500"
    @State private var applied: MFXCalibration?

    private var trueDistance: Double? {
        Double(trueText.replacingOccurrences(of: ",", with: "."))
    }

    private var measured: Double? { session.medianDistance }

    private var resultingScale: Double? {
        guard let trueDistance, let measured, measured > 0.001, trueDistance > 0 else { return nil }
        return trueDistance / measured
    }

    private var current: MFXCalibration { applied ?? session.calibration }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header
                    numbers
                    input
                    action
                    history
                    footnote
                }
                .padding(.bottom, 28)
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("行程标定")
                .font(Typeface.paperChinese(22, weight: .bold))
                .tracking(2)
                .foregroundStyle(Paper.ink)
            Text("用卷尺量一次真实行程，把比例误差消掉。系数按设备保存，速度与幅度同时生效。")
                .font(Typeface.paperChinese(11))
                .lineSpacing(4)
                .foregroundStyle(Paper.dim)
            Rectangle()
                .fill(Paper.rule)
                .frame(height: 2)
                .padding(.top, 6)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    private var numbers: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                cell(String(format: "%.3f", measured ?? 0), "本场中位幅度 m")
                verticalRule
                cell(String(format: "%.4f", current.scale), "当前系数")
            }
            HStack(spacing: 0) {
                cell(String(format: "%.3f", trueDistance ?? 0), "输入真值 m")
                verticalRule
                cell(String(format: "%.4f", resultingScale ?? current.scale), "将应用系数")
            }
        }
        .padding(.top, 4)
    }

    private func cell(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(Typeface.paperNumber(24))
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

    private var input: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("卷尺实测行程（米）")
                .font(Typeface.paperChinese(10, weight: .bold))
                .foregroundStyle(Paper.ink2)
            TextField("0.500", text: $trueText)
                .keyboardType(.decimalPad)
                .font(Typeface.paperNumber(20))
                .foregroundStyle(Paper.ink)
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
                .overlay(Rectangle().stroke(Paper.rule, lineWidth: 1))
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    private var action: some View {
        VStack(spacing: 10) {
            Button {
                guard let trueDistance else { return }
                applied = session.calibrate(trueDistance: trueDistance)
            } label: {
                Text("应用标定")
                    .font(Typeface.paperChinese(12, weight: .bold))
                    .tracking(3)
                    .foregroundStyle(Paper.bg)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Paper.ink)
            }
            .buttonStyle(.plain)
            .disabled(trueDistance == nil || measured == nil || session.reps.isEmpty)
            .opacity(trueDistance == nil || measured == nil || session.reps.isEmpty ? 0.4 : 1)

            Button {
                session.resetCalibration()
                applied = MFXCalibration()
            } label: {
                Text("重置为 1.000")
                    .font(Typeface.paperChinese(11))
                    .foregroundStyle(Paper.red)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .overlay(Rectangle().stroke(Paper.red.opacity(0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(!current.isCalibrated)
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let trueDistance = current.trueDistance,
               let measuredDistance = current.measuredDistance {
                Text(String(format: "上次标定：真值 %.3f m，实测 %.3f m（%d 组）",
                            trueDistance, measuredDistance, current.sampleCount ?? 0))
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.ink2)
                if let residual = current.residualError {
                    Text(String(format: "标定后残差 %+.1f mm", residual * 1000))
                        .font(Typeface.paperChinese(10))
                        .foregroundStyle(abs(residual) < 0.005 ? Paper.dim : Paper.red)
                }
            } else {
                Text("还没有标定过，当前按传感器自身标度输出。")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
    }

    private var footnote: some View {
        Text("做法：用卷尺量出杠铃（或手柄）从起始位到最低点的真实行程，做 3 次同样幅度的动作，把真值填进来。系数同时修正速度与位移；标定后同一动作的均速与幅度应分别落在 ±0.02 m/s、±3 mm 量级（传感器噪声与采样率是剩下的下限）。")
            .font(Typeface.paperChinese(9))
            .lineSpacing(4)
            .foregroundStyle(Paper.dim2)
            .padding(.horizontal, 24)
            .padding(.top, 14)
    }
}