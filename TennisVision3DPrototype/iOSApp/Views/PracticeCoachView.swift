import SwiftUI
import AVFoundation

/// v2.4 动作练习教练 Tab：
/// 支持在家空挥或球场实战，自动识拍 + 绿框站位引导 + 实时中文语音纠错 + 每组统计总结。
struct PracticeCoachView: View {
    @EnvironmentObject private var camera: CameraSessionManager
    @StateObject private var coach = PracticeCoachEngine()

    @State private var showHistorySheet = false

    var body: some View {
        ZStack {
            CameraPreviewView(session: camera.captureSession)
                .ignoresSafeArea()

            SkeletonOverlayView(
                joints2D: camera.telemetry.liveJoints2D,
                handedness: coach.handedness,
                personSwitchWarning: camera.telemetry.personSwitchWarning,
                framingStatus: camera.telemetry.framingStatus,
                mirrorHorizontal: camera.cameraPosition == .front
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topHUD
                Spacer()
                if let fb = coach.lastFeedback {
                    feedbackBanner(fb)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                controlDock
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .animation(.easeOut(duration: 0.2), value: coach.lastFeedback?.id)
        }
        .onAppear {
            camera.handedness = coach.handedness
            camera.currentStroke = coach.stroke
            camera.onLivePoseFrame = { rec in
                Task { @MainActor in
                    coach.ingestLiveFrame(rec)
                }
            }
        }
        .onDisappear {
            camera.onLivePoseFrame = nil
            coach.pausePractice()
        }
        .onChange(of: coach.handedness) { _, newValue in
            camera.handedness = newValue
        }
        .onChange(of: coach.stroke) { _, newValue in
            camera.currentStroke = newValue
        }
        .sheet(isPresented: $showHistorySheet) {
            historySheet
        }
        .sheet(isPresented: $coach.showSetCompleteSheet) {
            setCompleteSheet
        }
    }

    // MARK: - 顶部 HUD（站位引导 + 计数 + 速度条）

    private var topHUD: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                // 站位提示胶囊
                HStack(spacing: 5) {
                    Image(systemName: framingIcon)
                        .foregroundStyle(framingColor)
                    Text(framingBadgeText)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(framingColor.opacity(0.22), in: Capsule())

                Spacer()

                // 前后置切换
                Button {
                    camera.switchCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .disabled(camera.isRecording)

                // 语音开关
                Button {
                    coach.voiceEnabled.toggle()
                } label: {
                    Image(systemName: coach.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(coach.voiceEnabled ? .green : .gray)
                        .padding(8)
                        .background(.white.opacity(0.16), in: Circle())
                }

                // 历史列表
                Button {
                    showHistorySheet = true
                } label: {
                    Image(systemName: "list.bullet.clipboard")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(8)
                        .background(.white.opacity(0.16), in: Circle())
                }
            }

            HStack(spacing: 14) {
                hudStat(
                    title: "进度",
                    value: coach.targetReps > 0 ? "\(coach.validRepCount)/\(coach.targetReps)" : "\(coach.validRepCount) 拍"
                )
                hudStat(title: "达标率", value: "\(coach.passRatePercent)%")
                hudStat(title: "连胜", value: "🔥 \(coach.streak)")
                Spacer()
                Text(coach.stateLabel)
                    .font(.caption2.bold())
                    .foregroundStyle(coach.isActive ? .green : .white.opacity(0.75))
            }

            // 实时主腕 3D 速度条（含触发门槛竖线）
            GeometryReader { geo in
                let maxScale = 8.0
                let frac = min(1.0, max(0.0, coach.liveWristSpeedMps / maxScale))
                let thFrac = min(1.0, max(0.0, coach.sensitivity.speedThresholdMps / maxScale))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.16))
                    Capsule()
                        .fill(coach.liveWristSpeedMps >= coach.sensitivity.speedThresholdMps ? Color.yellow : Color.cyan)
                        .frame(width: geo.size.width * frac)
                    Rectangle()
                        .fill(.white.opacity(0.9))
                        .frame(width: 2, height: 10)
                        .offset(x: max(0, geo.size.width * thFrac - 1))
                }
            }
            .frame(height: 6)
            .overlay(alignment: .trailing) {
                Text(String(format: "%.1f m/s", coach.liveWristSpeedMps))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .offset(y: -11)
            }
        }
        .padding(10)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
    }

    private var framingIcon: String {
        switch camera.telemetry.framingStatus {
        case .optimal: return "checkmark.circle.fill"
        case .tooFar, .tooClose: return "exclamationmark.triangle.fill"
        case .noPerson: return "person.crop.rectangle"
        }
    }

    private var framingColor: Color {
        switch camera.telemetry.framingStatus {
        case .optimal: return .green
        case .tooFar, .tooClose: return .yellow
        case .noPerson: return .gray
        }
    }

    private var framingBadgeText: String {
        let base = camera.telemetry.framingStatus.shortHint
        if let pct = camera.telemetry.liveBodyHeightFraction {
            return String(format: "%@ · %d%%", base, Int(round(pct * 100)))
        }
        return base
    }

    private func hudStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(.gray)
            Text(value).font(.subheadline.bold().monospacedDigit()).foregroundStyle(.white)
        }
    }

    // MARK: - 挥拍反馈浮条

    private func feedbackBanner(_ fb: PracticeRepRecord) -> some View {
        let accent: Color = {
            switch fb.verdict {
            case .good: return .green
            case .needsFix: return .orange
            case .uncertain: return .gray
            }
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("#\(fb.repIndex) \(fb.headline)")
                    .font(.headline.bold())
                    .foregroundStyle(accent)
                Spacer()
                Text(String(format: "峰值 %.1f m/s", fb.peakWristSpeedMps))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            }

            if !fb.coachingCue.isEmpty {
                Text(fb.coachingCue)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
            }

            HStack(spacing: 14) {
                miniMetric(title: "屈膝", value: fb.kneeFlexDepthDeg.map { String(format: "%.0f°", $0) } ?? "--")
                miniMetric(title: "肘角", value: fb.elbowAtContactDeg.map { String(format: "%.0f°", $0) } ?? "--")
                miniMetric(title: "随挥高", value: fb.r2WristHeight.map { String(format: "%.2f", $0) } ?? "--")
                miniMetric(title: "收拍距", value: fb.r2FinishDist.map { String(format: "%.2f", $0) } ?? "--")
            }
        }
        .padding(12)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(accent.opacity(0.75), lineWidth: 1.5)
        )
    }

    private func miniMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 10)).foregroundStyle(.gray)
            Text(value).font(.caption.bold().monospacedDigit()).foregroundStyle(.white)
        }
    }

    // MARK: - 底部控制栏

    private var controlDock: some View {
        VStack(spacing: 10) {
            // 4 个训练专项快捷切换
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PracticeDrillMode.allCases) { mode in
                        Button {
                            coach.drillMode = mode
                        } label: {
                            Text(mode.title)
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(coach.drillMode == mode ? Color.green : Color.white.opacity(0.14), in: Capsule())
                                .foregroundStyle(coach.drillMode == mode ? .black : .white)
                        }
                    }
                }
            }

            // 参数菜单行
            HStack(spacing: 10) {
                Picker("拍型", selection: $coach.stroke) {
                    ForEach(StrokeType.allCases) { s in
                        Text(s.displayName).tag(s)
                    }
                }
                .pickerStyle(.menu)
                .tint(.yellow)

                Picker("主手", selection: $coach.handedness) {
                    ForEach(Handedness.allCases) { h in
                        Text(h.displayName).tag(h)
                    }
                }
                .pickerStyle(.menu)
                .tint(.cyan)

                Picker("灵敏度", selection: $coach.sensitivity) {
                    ForEach(SwingSensitivity.allCases) { sv in
                        Text(sv.title).tag(sv)
                    }
                }
                .pickerStyle(.menu)
                .tint(.white)

                Picker("每组", selection: $coach.targetReps) {
                    Text("10拍").tag(10)
                    Text("20拍").tag(20)
                    Text("自由").tag(0)
                }
                .pickerStyle(.menu)
                .tint(.mint)
            }
            .font(.caption)

            // 主按钮行
            HStack(spacing: 12) {
                Button {
                    if coach.isActive {
                        coach.pausePractice()
                    } else {
                        coach.startPractice()
                    }
                } label: {
                    HStack {
                        Image(systemName: coach.isActive ? "pause.fill" : "play.fill")
                        Text(coach.isActive ? "暂停练习" : "开始练习")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(coach.isActive ? Color.orange : Color.green, in: Capsule())
                    .foregroundStyle(.black)
                }

                Button {
                    coach.resetSet()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.headline.bold())
                        .padding(12)
                        .background(.white.opacity(0.18), in: Circle())
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(12)
        .background(.black.opacity(0.70), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 历史记录 Sheet

    private var historySheet: some View {
        NavigationStack {
            List {
                if coach.reps.isEmpty {
                    Text("本组还没有识别到挥拍，站进绿框挥拍即可自动记录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coach.reps.reversed()) { rep in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("#\(rep.repIndex) \(rep.headline)")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(rep.verdict == .good ? .green : (rep.verdict == .needsFix ? .orange : .gray))
                                Spacer()
                                Text(rep.verdict.rawValue)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(.secondary.opacity(0.2), in: Capsule())
                            }
                            if !rep.coachingCue.isEmpty {
                                Text(rep.coachingCue)
                                    .font(.caption)
                            }
                            let kn = rep.kneeFlexDepthDeg.map { String(format: "%.0f°", $0) } ?? "--"
                            let el = rep.elbowAtContactDeg.map { String(format: "%.0f°", $0) } ?? "--"
                            let wh = rep.r2WristHeight.map { String(format: "%.2f", $0) } ?? "--"
                            Text(String(format: "屈膝 %@ · 肘角 %@ · 随挥高 %@ · 峰速 %.1f m/s", kn, el, wh, rep.peakWristSpeedMps))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("本组挥拍记录 (\(coach.reps.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { showHistorySheet = false }
                }
            }
        }
    }

    // MARK: - 完成一组总结 Sheet

    private var setCompleteSheet: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "trophy.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.yellow)

                Text("本组练习完成！")
                    .font(.title2.bold())

                Text("达标率 \(coach.passRatePercent)%（\(coach.goodCount)/\(coach.validRepCount)）")
                    .font(.headline)
                    .foregroundStyle(.green)

                HStack(spacing: 20) {
                    summaryCard(title: "最高连胜", value: "\(coach.bestStreak)")
                    summaryCard(title: "平均屈膝", value: coach.averageKneeFlexDeg.map { String(format: "%.1f°", $0) } ?? "--")
                    summaryCard(title: "平均肘角", value: coach.averageElbowDeg.map { String(format: "%.1f°", $0) } ?? "--")
                }

                Spacer()

                Button {
                    coach.resetSet()
                    coach.startPractice()
                } label: {
                    Text("再来一组")
                        .font(.headline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(.green, in: Capsule())
                        .foregroundStyle(.black)
                }
            }
            .padding(24)
            .navigationTitle("训练小结")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { coach.showSetCompleteSheet = false }
                }
            }
        }
    }

    private func summaryCard(title: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.bold().monospacedDigit())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
    }
}
