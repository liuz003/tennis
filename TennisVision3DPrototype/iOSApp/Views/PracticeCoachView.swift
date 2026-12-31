import SwiftUI
import AVFoundation
import UIKit

/// v2.5 动作练习教练 Tab：
/// - 单预览层独占 + 8-bit SDR 格式，修复黑屏
/// - 7 大网球技术分类（正手/双反/单反/发球/截击/切削/高压）
/// - 3 秒准备倒计时 + 站位绿框 + 触球窗 80 分位肘角 + 抗走动误触
/// - 神经语音优选 + 提示音 + 声音设置弹窗（试听/选音色/仅提示音）
struct PracticeCoachView: View {
    @EnvironmentObject private var camera: CameraSessionManager
    @StateObject private var coach = PracticeCoachEngine()
    let isActiveTab: Bool

    @State private var showHistorySheet = false
    @State private var showVoiceSheet = false

    var body: some View {
        ZStack {
            SkeletonOverlayView(
                joints2D: camera.telemetry.liveJoints2D,
                handedness: coach.handedness,
                personSwitchWarning: camera.telemetry.personSwitchWarning,
                framingStatus: camera.telemetry.framingStatus,
                mirrorHorizontal: camera.cameraPosition == .front
            )
            .ignoresSafeArea()

            if camera.cameraAuthDenied {
                permissionDeniedCard
            }

            if coach.countdownRemaining > 0 {
                Text("\(coach.countdownRemaining)")
                    .font(.system(size: 112, weight: .black, design: .rounded))
                    .foregroundStyle(.yellow)
                    .shadow(color: .black.opacity(0.75), radius: 14)
                    .padding(32)
                    .background(.black.opacity(0.35), in: Circle())
                    .allowsHitTesting(false)
            }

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
            if isActiveTab {
                activateCoachBridge()
            }
        }
        .onChange(of: isActiveTab) { _, active in
            if active {
                activateCoachBridge()
            } else {
                camera.onLivePoseFrame = nil
                coach.pausePractice()
            }
        }
        .onChange(of: coach.handedness) { _, newValue in
            camera.handedness = newValue
        }
        .onChange(of: coach.technique) { _, newValue in
            camera.currentStroke = newValue.strokeType
        }
        .sheet(isPresented: $showHistorySheet) {
            historySheet
        }
        .sheet(isPresented: $showVoiceSheet) {
            voiceSettingsSheet
        }
        .sheet(isPresented: $coach.showSetCompleteSheet) {
            setCompleteSheet
        }
    }

    private func activateCoachBridge() {
        camera.handedness = coach.handedness
        camera.currentStroke = coach.technique.strokeType
        camera.onLivePoseFrame = { rec in
            Task { @MainActor in
                coach.ingestLiveFrame(rec)
            }
        }
    }

    // MARK: - 相机权限引导卡片

    private var permissionDeniedCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.slash.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text("未获得相机权限")
                .font(.headline.bold())
            Text("请在系统设置中允许访问相机，以便显示实时画面并识别挥拍动作。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("去系统设置开启相机") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .font(.subheadline.bold())
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.green, in: Capsule())
            .foregroundStyle(.black)
        }
        .padding(24)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 18))
        .padding(24)
    }

    // MARK: - 顶部 HUD

    private var topHUD: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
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

                Button {
                    showVoiceSheet = true
                } label: {
                    Image(systemName: audioModeIcon)
                        .font(.subheadline.bold())
                        .foregroundStyle(audioModeColor)
                        .padding(8)
                        .background(.white.opacity(0.16), in: Circle())
                }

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
                    .lineLimit(1)
            }

            GeometryReader { geo in
                let maxScale = 8.0
                let th = coach.effectiveSpeedThreshold
                let frac = min(1.0, max(0.0, coach.liveWristSpeedMps / maxScale))
                let thFrac = min(1.0, max(0.0, th / maxScale))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.16))
                    Capsule()
                        .fill(coach.liveWristSpeedMps >= th ? Color.yellow : Color.cyan)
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

    private var audioModeIcon: String {
        switch coach.audioMode {
        case .voiceAndTone: return "speaker.wave.2.fill"
        case .toneOnly: return "bell.fill"
        case .muted: return "speaker.slash.fill"
        }
    }

    private var audioModeColor: Color {
        switch coach.audioMode {
        case .voiceAndTone: return .green
        case .toneOnly: return .yellow
        case .muted: return .gray
        }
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

    // MARK: - 挥拍反馈浮条（含逐项 ✓/✗ 标签）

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
                Text("#\(fb.repIndex) [\(fb.technique.title)] \(fb.headline)")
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

            HStack(spacing: 8) {
                ForEach(fb.metricTags) { tag in
                    let tagColor: Color = {
                        guard let passed = tag.passed else { return .gray }
                        return passed ? .green : .orange
                    }()
                    let icon = tag.passed == true ? "✓" : (tag.passed == false ? "✗" : "·")
                    Text("\(tag.label) \(tag.value) \(icon)")
                        .font(.caption2.bold().monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(tagColor.opacity(0.22), in: Capsule())
                        .foregroundStyle(tagColor)
                }
            }
        }
        .padding(12)
        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(accent.opacity(0.75), lineWidth: 1.5)
        )
    }

    // MARK: - 底部控制栏（7 大技术分类）

    private var controlDock: some View {
        VStack(spacing: 8) {
            // 第一行：7 大网球技术
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(PracticeTechnique.allCases) { tech in
                        Button {
                            coach.technique = tech
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tech.icon)
                                    .font(.caption2)
                                Text(tech.title)
                                    .font(.caption.bold())
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                coach.technique == tech
                                    ? Color(red: 0.78, green: 0.96, blue: 0.22)
                                    : Color.white.opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(coach.technique == tech ? .black : .white)
                        }
                    }
                }
            }

            // 第二行：正反手子专项 OR 当前技术要点清单
            if coach.technique.supportsSubDrills {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(PracticeDrillMode.allCases) { mode in
                            Button {
                                coach.drillMode = mode
                            } label: {
                                Text(mode.title)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(coach.drillMode == mode ? Color.green : Color.white.opacity(0.10), in: Capsule())
                                    .foregroundStyle(coach.drillMode == mode ? .black : .white.opacity(0.9))
                            }
                        }
                    }
                }
            } else {
                Text("评估要点：\(coach.technique.checklistHint)")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
            }

            // 第三行：精简参数
            HStack(spacing: 12) {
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

            // 第四行：主按钮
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
                        Text(coach.isActive ? "暂停练习" : "开始\(coach.technique.title)练习")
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
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 声音与音色设置 Sheet

    private var voiceSettingsSheet: some View {
        NavigationStack {
            Form {
                Section("反馈模式") {
                    Picker("模式", selection: $coach.audioMode) {
                        ForEach(CoachAudioMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("中文语音音色（已自动按质量排序）") {
                    if coach.availableVoices.isEmpty {
                        Text("未检测到额外中文音色，将使用系统默认中文。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(coach.availableVoices) { v in
                            Button {
                                coach.selectedVoiceId = v.id
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(v.name)
                                            .foregroundStyle(.primary)
                                        Text("\(v.language) · \(v.qualityLabel)")
                                            .font(.caption2)
                                            .foregroundStyle(v.isHighQuality ? .green : .secondary)
                                    }
                                    Spacer()
                                    if coach.selectedVoiceId == v.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                            }
                        }
                    }

                    Button {
                        coach.auditionCurrentVoice()
                    } label: {
                        Label("试听当前音色", systemImage: "play.circle.fill")
                            .fontWeight(.semibold)
                    }
                }

                if !coach.isUsingHighQualityVoice {
                    Section("让声音更自然（免费）") {
                        Text("当前系统仅安装了标准离线音色。在 iPhone「设置 → 辅助功能 → 朗读内容 → 声音 → 中文」下载免费的「增强版 / 高质量」语音后，播报会更接近真人；也可以切到「仅提示音」模式。")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                }
            }
            .navigationTitle("声音与教练音色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showVoiceSheet = false }
                }
            }
        }
    }

    // MARK: - 历史记录 Sheet

    private var historySheet: some View {
        NavigationStack {
            List {
                if coach.reps.isEmpty {
                    Text("本组还没有识别到挥拍，站进绿框点击开始即可。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coach.reps.reversed()) { rep in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("#\(rep.repIndex) [\(rep.technique.title)] \(rep.headline)")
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
                            Text(rep.metricTags.map { "\($0.label) \($0.value)" }.joined(separator: " · ") + String(format: " · 峰速 %.1f m/s", rep.peakWristSpeedMps))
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

                Text("本组\(coach.technique.title)练习完成！")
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
