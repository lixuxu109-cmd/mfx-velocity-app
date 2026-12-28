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
    /// Horizontal mode measures the horizontal axis only; the gyroscope stays
    /// off and this calibration is only useful after switching back.
    var isHorizontal: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var trueText = "0.500"
    @State private var applied: MFXCalibration?
    @State private var gyroPhase: GyroPhase = .idle
    @State private var gyroResult: MFXGyroCalibrationResult?
    @State private var gyroError: String?
    @State private var gyroTask: Task<Void, Never>?

    private enum GyroPhase {
        case idle, level, tilt, computing, done, failed
    }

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
                    gyroSection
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
            .onDisappear {
                gyroTask?.cancel()
                gyroTask = nil
                session.cancelGyroscopeCalibration()
            }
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

    private var gyroSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(Paper.rule).frame(height: 1)
                .padding(.top, 18)
            Text("陀螺仪姿态标定")
                .font(Typeface.paperChinese(14, weight: .bold))
                .foregroundStyle(Paper.ink)
            Text(isHorizontal
                 ? "水平模式按水平面内的净位移积分，陀螺仪默认关闭、不参与；本节只影响之后切回竖直模式时的姿态参考。"
                 : "动作中杆会绕自身长轴滚动；当前引擎的陀螺仪融合默认关闭，避免未标定就改变读数。标定后会在本设备上启用 EA04 重力参考。")
                .font(Typeface.paperChinese(10))
                .lineSpacing(3)
                .foregroundStyle(Paper.dim)

            Text(gyroInstruction)
                .font(Typeface.paperChinese(11, weight: gyroPhase == .idle ? .regular : .bold))
                .foregroundStyle(gyroPhase == .failed ? Paper.red : Paper.ink)
                .padding(.top, 2)

            if gyroPhase == .idle || gyroPhase == .done || gyroPhase == .failed {
                Button {
                    startGyroCalibration()
                } label: {
                    Text(gyroPhase == .idle ? "开始 5 秒标定" : "重新标定")
                        .font(Typeface.paperChinese(11, weight: .bold))
                        .tracking(2)
                        .foregroundStyle(Paper.bg)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Paper.ink)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    gyroTask?.cancel()
                    gyroTask = nil
                    session.cancelGyroscopeCalibration()
                    gyroPhase = .idle
                } label: {
                    Text("取消")
                        .font(Typeface.paperChinese(11))
                        .foregroundStyle(Paper.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .overlay(Rectangle().stroke(Paper.red.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            if let current = gyroResult ?? session.gyroCalibration {
                Text(String(format: "当前：%.4f °/s/LSB，残差 %.2f°，倾角 %.1f°",
                            current.scale, current.residualDegrees, current.angleDegrees))
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.ink2)
            } else {
                Text("尚未标定：动作期陀螺仪不使用。")
                    .font(Typeface.paperChinese(10))
                    .foregroundStyle(Paper.dim)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 4)
    }

    private var gyroInstruction: String {
        switch gyroPhase {
        case .idle:
            return "点开始后：保持杠铃水平 2 秒 → 绕杆长轴缓慢滚到约 30° 并保持 → 自动计算。"
        case .level:
            return "第 1 步 · 保持杠铃水平（2 秒）…"
        case .tilt:
            return "第 2 步 · 慢慢滚到约 30°，保持住（3 秒）…"
        case .computing:
            return "正在计算陀螺仪标度…"
        case .done:
            return "完成，已应用到本设备。"
        case .failed:
            return "标定未通过：\(gyroError ?? "检查静止与倾角")"
        }
    }

    @MainActor
    private func startGyroCalibration() {
        gyroTask?.cancel()
        gyroResult = nil
        gyroError = nil
        gyroPhase = .level
        session.startGyroscopeCalibration()
        gyroTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            gyroPhase = .tilt
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            gyroPhase = .computing
            let result = session.finishGyroscopeCalibration()
            gyroResult = result
            if let result, result.isValid {
                gyroPhase = .done
            } else {
                gyroPhase = .failed
                gyroError = result == nil
                    ? "采样不足或转动角度不够"
                    : String(format: "残差 %.1f°（应 ≤ 2°），倾角 %.1f°", result!.residualDegrees, result!.angleDegrees)
            }
            gyroTask = nil
        }
    }

    private var footnote: some View {
        Text(isHorizontal
             ? "做法：用卷尺量出滑车从起点到终点的净行程（尺与滑车同一直线、同一平面），做 3 次同样行程的推进，把真值填进来。系数同时修正速度与位移；标定后同一推进的均速与幅度应分别落在 ±0.02 m/s、±3 mm 量级（传感器噪声与采样率是剩下的下限）。"
             : "做法：用卷尺量出杠铃（或手柄）从起始位到最低点的真实行程，做 3 次同样幅度的动作，把真值填进来。系数同时修正速度与位移；标定后同一动作的均速与幅度应分别落在 ±0.02 m/s、±3 mm 量级（传感器噪声与采样率是剩下的下限）。")
            .font(Typeface.paperChinese(9))
            .lineSpacing(4)
            .foregroundStyle(Paper.dim2)
            .padding(.horizontal, 24)
            .padding(.top, 14)
    }
}
