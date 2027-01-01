import Foundation
import Combine
import simd

/// v2.5 七大网球技术分类（正手 / 双反 / 单反 / 发球 / 截击 / 切削 / 高压）
enum PracticeTechnique: String, CaseIterable, Identifiable {
    case forehand = "FH"
    case backhand2H = "BH_2H"
    case backhand1H = "BH_1H"
    case serve = "SERVE"
    case volley = "VOLLEY"
    case slice = "SLICE"
    case overhead = "OVERHEAD"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .forehand: return "正手"
        case .backhand2H: return "双反"
        case .backhand1H: return "单反"
        case .serve: return "发球"
        case .volley: return "截击"
        case .slice: return "切削"
        case .overhead: return "高压"
        }
    }

    var strokeType: StrokeType {
        switch self {
        case .forehand, .volley: return .forehand
        case .backhand2H: return .backhand2H
        case .backhand1H, .slice: return .backhand1H
        case .serve, .overhead: return .serve
        }
    }

    var icon: String {
        switch self {
        case .forehand, .backhand2H, .backhand1H: return "figure.tennis"
        case .serve: return "arrow.up.circle.fill"
        case .volley: return "bolt.shield.fill"
        case .slice: return "arrow.down.right.circle.fill"
        case .overhead: return "sun.max.fill"
        }
    }

    var checklistHint: String {
        switch self {
        case .forehand: return "屈膝 · 肘部空间 · 随挥过肩"
        case .backhand2H: return "屈膝 · 双手空间 · 随挥收拍"
        case .backhand1H: return "屈膝 · 完整展开随挥 (1.1s)"
        case .serve: return "奖杯屈膝 · 高点击球伸展 · 肘部伸直"
        case .volley: return "低重心屈膝 · 紧凑前挡不后拉"
        case .slice: return "低重心 · 由高到低完整切出"
        case .overhead: return "高点充分伸展 · 肘部打开向下扣"
        }
    }

    /// 仅底线正反手开放屈膝/不夹肘/随挥专项子模式
    var supportsSubDrills: Bool {
        switch self {
        case .forehand, .backhand2H, .backhand1H: return true
        case .serve, .volley, .slice, .overhead: return false
        }
    }
}

/// 动作练习专项子模式（正反手可用）
enum PracticeDrillMode: String, CaseIterable, Identifiable {
    case allAround = "ALL"
    case kneeBend = "KNEE"
    case elbowSpace = "R1"
    case followThrough = "R2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .allAround: return "全项教练"
        case .kneeBend: return "屈膝蓄力"
        case .elbowSpace: return "不夹肘"
        case .followThrough: return "随挥过肩"
        }
    }
}

/// 自动识拍灵敏度预设
enum SwingSensitivity: String, CaseIterable, Identifiable {
    case indoorLight = "LIGHT"
    case indoorNormal = "NORMAL"
    case onCourt = "COURT"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .indoorLight: return "室内轻挥"
        case .indoorNormal: return "标准空挥"
        case .onCourt: return "球场实战"
        }
    }

    var speedThresholdMps: Double {
        switch self {
        case .indoorLight: return 2.5
        case .indoorNormal: return 3.2
        case .onCourt: return 4.5
        }
    }

    var minDisplacementMeters: Double {
        switch self {
        case .indoorLight: return 0.28
        case .indoorNormal: return 0.35
        case .onCourt: return 0.45
        }
    }
}

enum SwingVerdict: String {
    case good = "达标"
    case needsFix = "需改进"
    case uncertain = "姿态遮挡"
}

/// 单项指标 ✓/✗ 直观标签
struct MetricCheckTag: Identifiable {
    let id = UUID()
    let label: String
    let value: String
    let passed: Bool?
}

enum CueDeliveryMode: String {
    case silentLogOnly = "仅记录回放"
    case spokenNow = "实时播报"
    case deferredPostRally = "转回合后复盘"
}

enum RepUserRating: String, Codable {
    case unrated = "unrated"
    case useful = "useful"
    case notUseful = "not_useful"

    var label: String {
        switch self {
        case .unrated: return "未评价"
        case .useful: return "有用"
        case .notUseful: return "无用"
        }
    }
}

/// 个人高质量动作参考基线（保留职业/全局阈值对照，按持拍手与拍型独立记录）
struct PersonalBaselineProfile: Codable, Equatable {
    let playerId: String
    let stroke: String
    let handedness: String
    let calibratedFromRepCount: Int
    let wristHeightMin: Double
    let crossMin: Double
    let finishDistMax: Double
    let kneeFlexMinDeg: Double
    let proReferenceNote: String
}

struct PracticeRepRecord: Identifiable {
    let id = UUID()
    let repIndex: Int
    let timestamp: Date
    let technique: PracticeTechnique
    let stroke: StrokeType
    let verdict: SwingVerdict
    let headline: String
    let coachingCue: String
    let metricTags: [MetricCheckTag]
    let kneeFlexDepthDeg: Double?
    let elbowAtContactDeg: Double?
    let r2WristHeight: Double?
    let r2Cross: Double?
    let r2FinishDist: Double?
    let peakWristSpeedMps: Double
    let r1RawState: String
    let r1State: String
    let r2RawState: String
    let r2State: String
    let deliveryMode: CueDeliveryMode
    let spokenRule: String
    let evalElapsedMs: Double
    var spokenDelayMs: Double?
    let thresholdSource: String
    let contactEvidenceURL: URL?
    let followThroughEvidenceURL: URL?
    var userRating: RepUserRating = .unrated
    var eventType: String = "hit"
}

/// v2.5 动作练习实时教练引擎：
/// - 3 秒准备倒计时 + 持续速度爆发 (>=3帧) + 站位稳定门控 + 位移门控，大幅降低走动/抖动误识别
/// - 触球窗 80 分位肘角抗 ±2 帧峰值偏移误判
/// - 支持 7 大网球技术独立规则与自然中文语音 + 清脆提示音
@MainActor
final class PracticeCoachEngine: ObservableObject {

    // MARK: - User Config
    @Published var technique: PracticeTechnique = .forehand
    @Published var drillMode: PracticeDrillMode = .allAround
    @Published var handedness: Handedness = .right
    @Published var sensitivity: SwingSensitivity = .indoorNormal
    /// 0 表示自由练习，不自动结束
    @Published var targetReps: Int = 10
    /// 2027-01-01 试点前审核建议：暂缓默认开启实时语音，默认静音（仅保留证据与练后回放），需手动开启
    @Published var audioMode: CoachAudioMode = .muted {
        didSet { voice.audioMode = audioMode }
    }
    /// 试点安全模式（默认开启）：正手/双反 R1 晚击先静默仅后台记录；超时或快节奏对攻转回合后复盘
    @Published var pilotSafeMode: Bool = true
    /// R4 提前抬头头部姿态研究独立授权开关（默认关闭，未在同意书勾选同意时绝不采集）
    @Published var r4StudyOptIn: Bool = false
    /// 个人参考范围基线（先确认本人高质量动作再建立，保留职业数据对照）
    @Published var personalBaseline: PersonalBaselineProfile? = nil
    @Published var usePersonalBaseline: Bool = false
    @Published var lastExportURLs: [URL] = []
    @Published var lastLatencyBeepNotice: String = ""
    /// 由 CameraSessionManager 注入，仅在触球锁定与随挥结束时各抓一帧证据图
    var evidenceFrameProvider: (() -> Data?)? = nil
    @Published var selectedVoiceId: String = "" {
        didSet {
            voice.preferredVoiceIdentifier = selectedVoiceId.isEmpty ? nil : selectedVoiceId
            isUsingHighQualityVoice = voice.activeVoiceSummary().isHighQuality
        }
    }
    @Published var availableVoices: [VoiceOption] = []
    @Published var isUsingHighQualityVoice: Bool = false
    /// 正手 R2 默认启用 v2.3 实测偏置平移阈值 (-0.26, -0.20, 0.98)
    @Published var useVisionCalibratedR2: Bool = true

    // MARK: - Live State
    @Published var isActive: Bool = false
    @Published var countdownRemaining: Int = 0
    @Published var liveWristSpeedMps: Double = 0.0
    @Published var stateLabel: String = "点击开始练习"
    @Published var reps: [PracticeRepRecord] = []
    @Published var goodCount: Int = 0
    @Published var streak: Int = 0
    @Published var bestStreak: Int = 0
    @Published var lastFeedback: PracticeRepRecord? = nil
    @Published var showSetCompleteSheet: Bool = false

    var effectiveSpeedThreshold: Double {
        if technique == .volley {
            return min(sensitivity.speedThresholdMps, 2.2)
        }
        return sensitivity.speedThresholdMps
    }

    private var effectiveMinDisplacement: Double {
        switch technique {
        case .volley: return 0.22
        case .serve, .overhead: return max(0.35, sensitivity.minDisplacementMeters)
        default: return sensitivity.minDisplacementMeters
        }
    }

    var validRepCount: Int {
        reps.filter { $0.eventType != "latency_test_beep" && $0.verdict != .uncertain }.count
    }

    var passRatePercent: Int {
        let valid = validRepCount
        guard valid > 0 else { return 0 }
        return Int(round(Double(goodCount) * 100.0 / Double(valid)))
    }

    var averageKneeFlexDeg: Double? {
        let vals = reps.compactMap { $0.kneeFlexDepthDeg }
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }

    var averageElbowDeg: Double? {
        let vals = reps.compactMap { $0.elbowAtContactDeg }
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }

    var userRatingStats: (rated: Int, useful: Int, unrated: Int) {
        let nonBeep = reps.filter { $0.eventType != "latency_test_beep" }
        let useful = nonBeep.filter { $0.userRating == .useful }.count
        let notUseful = nonBeep.filter { $0.userRating == .notUseful }.count
        let rated = useful + notUseful
        let unrated = nonBeep.count - rated
        return (rated, useful, unrated)
    }

    func setRating(for repId: UUID, rating: RepUserRating) {
        if let idx = reps.firstIndex(where: { $0.id == repId }) {
            reps[idx].userRating = (reps[idx].userRating == rating) ? .unrated : rating
            if lastFeedback?.id == repId {
                lastFeedback = reps[idx]
            }
        }
    }

    /// 用本组高质量达标正手拍建立个人参考基线（保留职业数据对照；至少 3 拍）
    @discardableResult
    func calibratePersonalBaselineFromGoodReps(playerId: String = "P01") -> Bool {
        let goodForehands = reps.filter {
            $0.technique == .forehand && ($0.verdict == .good || $0.userRating == .useful)
        }
        let hs = goodForehands.compactMap { $0.r2WristHeight }
        let cs = goodForehands.compactMap { $0.r2Cross }
        let ds = goodForehands.compactMap { $0.r2FinishDist }
        let ks = goodForehands.compactMap { $0.kneeFlexDepthDeg }
        guard hs.count >= 3, cs.count >= 3, ds.count >= 3 else { return false }

        let hMin = max(-0.45, (TennisBiomechanicsEngine.percentile(hs, p: 0.15) ?? -0.26) - 0.05)
        let cMin = max(-0.45, (TennisBiomechanicsEngine.percentile(cs, p: 0.15) ?? -0.20) - 0.05)
        let dMax = min(1.25, (TennisBiomechanicsEngine.percentile(ds, p: 0.85) ?? 0.98) + 0.06)
        let kMin = max(25.0, (TennisBiomechanicsEngine.percentile(ks, p: 0.15) ?? 38.0) - 4.0)

        personalBaseline = PersonalBaselineProfile(
            playerId: playerId,
            stroke: "FH",
            handedness: handedness.rawValue,
            calibratedFromRepCount: goodForehands.count,
            wristHeightMin: (hMin * 1000.0).rounded() / 1000.0,
            crossMin: (cMin * 1000.0).rounded() / 1000.0,
            finishDistMax: (dMax * 1000.0).rounded() / 1000.0,
            kneeFlexMinDeg: (kMin * 10.0).rounded() / 10.0,
            proReferenceNote: "Pro/Offline ref FH R2=(-0.19,-0.02,0.79); Vision cal=(-0.26,-0.20,0.98)"
        )
        usePersonalBaseline = true
        return true
    }

    func clearPersonalBaseline() {
        personalBaseline = nil
        usePersonalBaseline = false
    }

    /// R5 负荷速度观测（前 20 拍建基线，之后比较最近 10 拍相对基线变化；仅展示趋势，不误报疲劳语音）
    var speedLoadTrendText: String {
        let sameTechSpeeds = reps.filter { $0.technique == technique }.map { $0.peakWristSpeedMps }
        guard sameTechSpeeds.count >= 30 else {
            return "R5 速度基线积累中 (\(sameTechSpeeds.count)/30 拍)"
        }
        let baseline = sameTechSpeeds.prefix(20).reduce(0, +) / 20.0
        let recent = sameTechSpeeds.suffix(10).reduce(0, +) / 10.0
        guard baseline > 1e-3 else { return "R5 速度基线异常" }
        let deltaPct = (recent - baseline) / baseline * 100.0
        return String(format: "R5 挥速变化 %+.1f%% (近10拍 %.1f vs 基线 %.1f m/s)", deltaPct, recent, baseline)
    }

    // MARK: - Internals
    private enum DetectorPhase {
        case idle
        case trackingPeak
        case waitingFollowThrough
        case cooldown
    }

    private let voice = CoachVoiceSynthesizer()
    private var practiceStartTime: Double = CFAbsoluteTimeGetCurrent()
    private var localFrameIdx: Int = 0
    private var frameBuffer: [FramePoseRecord] = []
    private var phase: DetectorPhase = .idle

    private var stablePoseStreak: Int = 0
    private var aboveThresholdStreak: Int = 0
    private var countdownTask: Task<Void, Never>?

    private var peakSpeed: Double = 0.0
    private var peakFrameIdx: Int = 0
    private var peakTime: Double = 0.0
    private var peakStartTime: Double = 0.0
    private var waitUntilTime: Double = 0.0
    private var cooldownUntilTime: Double = 0.0
    private var lastContactRelativeTime: Double? = nil
    private var pendingContactEvidenceJPEG: Data? = nil
    private var practiceEvidenceSessionId: String = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "PracticeEvidence_\(f.string(from: Date()))"
    }()
    private var positiveCueCursor: Int = 0

    private let bufferWindowSec: Double = 4.0
    private let positiveCues = [
        "漂亮！动作很舒展",
        "不错，节奏很稳",
        "到位！继续保持这个感觉"
    ]

    init() {
        let voices = CoachVoiceSynthesizer.availableChineseVoices()
        availableVoices = voices
        if let first = voices.first {
            selectedVoiceId = first.id
            voice.preferredVoiceIdentifier = first.id
        }
        isUsingHighQualityVoice = voice.activeVoiceSummary().isHighQuality
    }

    func auditionCurrentVoice() {
        voice.preferredVoiceIdentifier = selectedVoiceId.isEmpty ? nil : selectedVoiceId
        voice.speak("你好，我是你的网球动作教练，站进绿框就开始吧！", interrupt: true, forceVoice: true)
    }

    func triggerLatencyTestBeep() {
        let ts = voice.playLatencyTestBeep()
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        lastLatencyBeepNotice = "已发测试音 @ \(formatter.string(from: Date())) (mono \(String(format: "%.3f", ts)))"
        // 单列记录受控测试音事件（自动排除在纠错次数与用户评价分母外）
        let beepRecord = PracticeRepRecord(
            repIndex: reps.count + 1,
            timestamp: Date(),
            technique: technique,
            stroke: technique.strokeType,
            verdict: .uncertain,
            headline: "受控延迟测试音",
            coachingCue: "",
            metricTags: [],
            kneeFlexDepthDeg: nil,
            elbowAtContactDeg: nil,
            r2WristHeight: nil,
            r2Cross: nil,
            r2FinishDist: nil,
            peakWristSpeedMps: 0.0,
            r1RawState: "silent_missing",
            r1State: "silent_missing",
            r2RawState: "silent_missing",
            r2State: "silent_missing",
            deliveryMode: .silentLogOnly,
            spokenRule: "TEST_BEEP",
            evalElapsedMs: 0.0,
            spokenDelayMs: 0.0,
            thresholdSource: "controlled_beep_test",
            contactEvidenceURL: nil,
            followThroughEvidenceURL: nil,
            userRating: .unrated,
            eventType: "latency_test_beep"
        )
        reps.append(beepRecord)
    }

    func exportPracticeSessionCSV() -> [URL] {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let sid = "PracticePilot_\(technique.rawValue)_\(formatter.string(from: Date()))"
        let dir = SessionExporter.makeSessionDirectory(sessionId: sid)
        let csvURL = dir.appendingPathComponent("\(sid)_summary.csv")
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.8"
        let buildNo = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "28"

        let header = [
            "shot_id", "shot_index", "app_version", "build_number", "rules_config_version",
            "audio_mode", "pilot_safe_mode", "r4_study_optin", "event_type",
            "stroke", "bh_type", "handedness",
            "knee_flex_depth_mean_deg", "elbow_at_contact_deg", "wrist_speed_peak_mps",
            "r2_wrist_height_max_torso", "r2_cross_max_torso", "r2_wrist_finish_shoulder_dist_min_torso",
            "r1_raw_state", "r1_provisional_state", "r2_raw_state", "r2_k2_provisional_state",
            "delivery_mode", "spoken_rule", "eval_elapsed_ms", "synth_did_start_ms", "spoken_delay_ms",
            "user_rating", "threshold_source", "contact_evidence_file", "follow_through_evidence_file",
            "verdict", "headline"
        ].joined(separator: ",")

        func fmt(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "" }
        let rows = reps.map { r in
            let delayText = r.spokenDelayMs.map { String(format: "%.1f", $0) } ?? ""
            return [
                String(format: "%@_S%02d", sid, r.repIndex),
                String(r.repIndex),
                appVer,
                buildNo,
                "1.3.0-pilot",
                audioMode.rawValue,
                pilotSafeMode ? "true" : "false",
                r4StudyOptIn ? "true" : "false",
                r.eventType,
                r.stroke.strokeCode,
                r.stroke.bhTypeCode,
                handedness.rawValue,
                fmt(r.kneeFlexDepthDeg),
                fmt(r.elbowAtContactDeg),
                String(format: "%.2f", r.peakWristSpeedMps),
                fmt(r.r2WristHeight),
                fmt(r.r2Cross),
                fmt(r.r2FinishDist),
                r.r1RawState,
                r.r1State,
                r.r2RawState,
                r.r2State,
                r.deliveryMode.rawValue,
                r.spokenRule,
                String(format: "%.1f", r.evalElapsedMs),
                delayText,
                delayText,
                r.userRating.rawValue,
                r.thresholdSource,
                r.contactEvidenceURL?.lastPathComponent ?? "",
                r.followThroughEvidenceURL?.lastPathComponent ?? "",
                r.verdict.rawValue,
                r.headline
            ].joined(separator: ",")
        }
        let body = ([header] + rows).joined(separator: "\n")
        if let data = body.data(using: .utf8) {
            try? data.write(to: csvURL, options: .atomic)
            lastExportURLs = [csvURL]
            return [csvURL]
        }
        return []
    }

    // MARK: - Lifecycle

    func startPractice() {
        voice.audioMode = audioMode
        if showSetCompleteSheet {
            resetSet()
        }
        countdownTask?.cancel()
        isActive = true
        phase = .idle
        stablePoseStreak = 0
        aboveThresholdStreak = 0
        countdownRemaining = 3
        stateLabel = "准备倒计时 3s，请站进绿框"

        countdownTask = Task { [weak self] in
            guard let self else { return }
            for n in [3, 2, 1] {
                if Task.isCancelled || !self.isActive { return }
                self.countdownRemaining = n
                self.stateLabel = "准备... \(n)"
                self.voice.playCountdownTick()
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            if Task.isCancelled || !self.isActive { return }
            self.countdownRemaining = 0
            self.stateLabel = "准备就绪，请挥\(self.technique.title)"
            self.voice.speak("开始，准备\(self.technique.title)")
        }
    }

    func pausePractice() {
        countdownTask?.cancel()
        countdownRemaining = 0
        isActive = false
        phase = .idle
        aboveThresholdStreak = 0
        liveWristSpeedMps = 0.0
        stateLabel = "已暂停"
    }

    func resetSet() {
        countdownTask?.cancel()
        countdownRemaining = 0
        voice.stop()
        reps.removeAll()
        goodCount = 0
        streak = 0
        bestStreak = 0
        lastFeedback = nil
        showSetCompleteSheet = false
        phase = .idle
        stablePoseStreak = 0
        aboveThresholdStreak = 0
        frameBuffer.removeAll(keepingCapacity: true)
        practiceStartTime = CFAbsoluteTimeGetCurrent()
        lastContactRelativeTime = nil
        pendingContactEvidenceJPEG = nil
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        practiceEvidenceSessionId = "PracticeEvidence_\(f.string(from: Date()))"
        lastExportURLs = []
        localFrameIdx = 0
        liveWristSpeedMps = 0.0
        stateLabel = isActive ? "准备就绪，请挥\(technique.title)" : "点击开始练习"
    }

    // MARK: - Live Frame Ingestion

    func ingestLiveFrame(_ raw: FramePoseRecord) {
        let nowRel = CFAbsoluteTimeGetCurrent() - practiceStartTime
        let stamped = FramePoseRecord(
            frameIndex: localFrameIdx,
            ptsSec: raw.ptsSec,
            relativeTimeSec: nowRel,
            poseDetected: raw.poseDetected,
            inferenceMs: raw.inferenceMs,
            personSwitchSuspected: raw.personSwitchSuspected,
            bodyHeightMeters: raw.bodyHeightMeters,
            heightEstimation: raw.heightEstimation,
            joints3D: raw.joints3D,
            joints2D: raw.joints2D,
            min2DConfidence: raw.min2DConfidence,
            consecutiveDropCount: raw.consecutiveDropCount,
            poseConfidenceOk: raw.poseConfidenceOk
        )
        localFrameIdx += 1
        frameBuffer.append(stamped)

        if stamped.poseDetected && stamped.poseConfidenceOk {
            stablePoseStreak += 1
        } else {
            stablePoseStreak = 0
        }

        // 保留最近 4.0 秒滚动窗口
        let cutoff = nowRel - bufferWindowSec
        if let firstKeep = frameBuffer.firstIndex(where: { $0.relativeTimeSec >= cutoff }), firstKeep > 0 {
            frameBuffer.removeFirst(firstKeep)
        }

        let speed = computeSmoothedWristSpeed()
        liveWristSpeedMps = speed

        guard isActive, countdownRemaining == 0 else { return }

        let th = effectiveSpeedThreshold
        let rootSpd = computeRootSpeed(windowSec: 0.25)

        switch phase {
        case .idle:
            if stamped.poseDetected && stamped.poseConfidenceOk && speed >= th && rootSpd <= 1.3 {
                aboveThresholdStreak += 1
            } else {
                aboveThresholdStreak = 0
            }

            if stablePoseStreak >= 8 && aboveThresholdStreak >= 3 {
                phase = .trackingPeak
                peakSpeed = speed
                peakFrameIdx = stamped.frameIndex
                peakTime = nowRel
                peakStartTime = nowRel
                aboveThresholdStreak = 0
                stateLabel = "检测到\(technique.title)..."
            } else if rootSpd > 1.3 {
                stateLabel = "正在移动，站稳后挥拍"
            } else if stablePoseStreak < 8 {
                stateLabel = "正在锁定全身骨架..."
            } else {
                stateLabel = "准备就绪，请挥\(technique.title)"
            }

        case .trackingPeak:
            if speed > peakSpeed {
                peakSpeed = speed
                peakFrameIdx = stamped.frameIndex
                peakTime = nowRel
            }
            if (nowRel - peakTime) >= 0.14 || (nowRel - peakStartTime) >= 0.38 {
                let disp = dominantWristDisplacement(from: peakTime - 0.25, to: peakTime + 0.12)
                if disp >= effectiveMinDisplacement {
                    let postWait: Double = {
                        switch technique {
                        case .backhand1H, .slice: return 1.10
                        case .volley: return 0.70
                        default: return 0.85
                        }
                    }()
                    waitUntilTime = peakTime + postWait
                    pendingContactEvidenceJPEG = evidenceFrameProvider?()
                    phase = .waitingFollowThrough
                    stateLabel = "分析随挥轨迹..."
                } else {
                    phase = .idle
                    stateLabel = "准备就绪，请挥\(technique.title)"
                }
            }

        case .waitingFollowThrough:
            if nowRel >= waitUntilTime {
                evaluateSwing(contactFrameIdx: peakFrameIdx, contactTime: peakTime, peakSpeed: peakSpeed)
                cooldownUntilTime = nowRel + 1.20
                phase = .cooldown
                stateLabel = "稍等..."
            }

        case .cooldown:
            if nowRel >= cooldownUntilTime {
                phase = .idle
                stateLabel = isActive ? "准备就绪，请挥\(technique.title)" : "本组完成"
            }
        }
    }

    // MARK: - Kinematic Helpers

    private var dominantWristKey: String {
        (handedness == .right) ? VisionJointKey.rightWrist.rawValue : VisionJointKey.leftWrist.rawValue
    }

    private func computeSmoothedWristSpeed() -> Double {
        let wristKey = dominantWristKey
        let recent = frameBuffer.suffix(6)
        var speeds: [Double] = []
        var prevPt: SIMD3<Float>?
        var prevT: Double?

        for fr in recent {
            guard fr.poseDetected, let pt = fr.joints3D?[wristKey]?.simd else { continue }
            if let p0 = prevPt, let t0 = prevT {
                let dt = fr.relativeTimeSec - t0
                if dt >= 0.005 && dt <= 0.25 {
                    let sp = Double(simd_distance(pt, p0)) / dt
                    if sp.isFinite && sp <= 28.0 { speeds.append(sp) }
                }
            }
            prevPt = pt
            prevT = fr.relativeTimeSec
        }
        guard !speeds.isEmpty else { return 0.0 }
        let tail = speeds.suffix(3)
        return tail.reduce(0, +) / Double(tail.count)
    }

    private func computeRootSpeed(windowSec: Double) -> Double {
        guard let latest = frameBuffer.last,
              let p1 = latest.joints2D?[VisionJointKey.root.rawValue] else { return 0.0 }
        let targetT = latest.relativeTimeSec - windowSec
        guard let prev = frameBuffer.last(where: { $0.relativeTimeSec <= targetT && $0.joints2D?[VisionJointKey.root.rawValue] != nil }),
              let p0 = prev.joints2D?[VisionJointKey.root.rawValue] else { return 0.0 }
        let dt = latest.relativeTimeSec - prev.relativeTimeSec
        guard dt >= 0.05 else { return 0.0 }
        // 归一化图像平面位移估算（乘以 2.6m 近似视场宽）
        let dNorm = Double(hypot(p1.x - p0.x, p1.y - p0.y))
        return (dNorm * 2.6) / dt
    }

    private func dominantWristDisplacement(from tStart: Double, to tEnd: Double) -> Double {
        let wristKey = dominantWristKey
        let pts: [SIMD3<Float>] = frameBuffer.compactMap { fr in
            guard fr.relativeTimeSec >= tStart && fr.relativeTimeSec <= tEnd,
                  fr.poseDetected,
                  let p = fr.joints3D?[wristKey]?.simd else { return nil }
            return p
        }
        guard pts.count >= 2 else { return 0.0 }
        var maxDist: Float = 0.0
        let first = pts[0]
        for p in pts {
            maxDist = max(maxDist, simd_distance(first, p))
        }
        return Double(maxDist)
    }

    /// 触球窗 80 分位主肘角（抗峰值帧 ±2 帧偏移导致的假夹肘误判）
    private func impactWindowElbowDeg(contactTime: Double) -> Double? {
        let shKey = (handedness == .right) ? VisionJointKey.rightShoulder.rawValue : VisionJointKey.leftShoulder.rawValue
        let elKey = (handedness == .right) ? VisionJointKey.rightElbow.rawValue : VisionJointKey.leftElbow.rawValue
        let wrKey = dominantWristKey
        let vals: [Double] = frameBuffer.compactMap { fr in
            guard fr.relativeTimeSec >= (contactTime - 0.12) && fr.relativeTimeSec <= (contactTime + 0.05),
                  fr.poseDetected,
                  let j = fr.joints3D,
                  let sh = j[shKey]?.simd,
                  let el = j[elKey]?.simd,
                  let wr = j[wrKey]?.simd else { return nil }
            return TennisBiomechanicsEngine.angleBetween(sh, el, wr)
        }
        return TennisBiomechanicsEngine.percentile(vals, p: 0.80)
    }

    /// 发球 / 高压：峰值腕高（相对肩中点，torso 单位）及最高点主肘伸展角
    private func overheadReachMetrics(peakTime: Double, torsoLen: Double?) -> (peakHeightTorso: Double?, elbowAtPeakDeg: Double?) {
        guard let tLen = torsoLen, tLen >= 0.25 && tLen <= 0.90 else { return (nil, nil) }
        let shKey = (handedness == .right) ? VisionJointKey.rightShoulder.rawValue : VisionJointKey.leftShoulder.rawValue
        let elKey = (handedness == .right) ? VisionJointKey.rightElbow.rawValue : VisionJointKey.leftElbow.rawValue
        let wrKey = dominantWristKey

        var bestH: Double? = nil
        var bestEl: Double? = nil
        for fr in frameBuffer {
            guard fr.relativeTimeSec >= (peakTime - 0.25) && fr.relativeTimeSec <= (peakTime + 0.25),
                  fr.poseDetected,
                  let j = fr.joints3D,
                  let ls = j[VisionJointKey.leftShoulder.rawValue]?.simd,
                  let rs = j[VisionJointKey.rightShoulder.rawValue]?.simd,
                  let wr = j[wrKey]?.simd else { continue }
            let mShY = 0.5 * (ls.y + rs.y)
            let h = Double(wr.y - mShY) / tLen
            guard h.isFinite else { continue }
            if bestH == nil || h > bestH! {
                bestH = h
                if let sh = j[shKey]?.simd, let el = j[elKey]?.simd {
                    bestEl = TennisBiomechanicsEngine.angleBetween(sh, el, wr)
                }
            }
        }
        return (bestH, bestEl)
    }

    /// 切削：击球前高点至击球后低点的垂直落差（torso 单位）
    private func sliceDropTorso(peakTime: Double, torsoLen: Double?) -> Double? {
        guard let tLen = torsoLen, tLen >= 0.25 && tLen <= 0.90 else { return nil }
        let wrKey = dominantWristKey

        func wristHeight(_ fr: FramePoseRecord) -> Double? {
            guard fr.poseDetected,
                  let j = fr.joints3D,
                  let ls = j[VisionJointKey.leftShoulder.rawValue]?.simd,
                  let rs = j[VisionJointKey.rightShoulder.rawValue]?.simd,
                  let wr = j[wrKey]?.simd else { return nil }
            let mShY = 0.5 * (ls.y + rs.y)
            let h = Double(wr.y - mShY) / tLen
            return h.isFinite ? h : nil
        }

        let preHeights = frameBuffer.compactMap { fr -> Double? in
            guard fr.relativeTimeSec >= (peakTime - 0.45) && fr.relativeTimeSec <= peakTime else { return nil }
            return wristHeight(fr)
        }
        let postHeights = frameBuffer.compactMap { fr -> Double? in
            guard fr.relativeTimeSec >= peakTime && fr.relativeTimeSec <= (peakTime + 0.55) else { return nil }
            return wristHeight(fr)
        }
        guard let preMax = preHeights.max(), let postMin = postHeights.min() else { return nil }
        return preMax - postMin
    }

    // MARK: - Technique Evaluation & Feedback

    private func evaluateSwing(contactFrameIdx: Int, contactTime: Double, peakSpeed: Double) {
        let nextRepNumber = reps.count + 1
        let stroke = technique.strokeType
        guard let summary = TennisBiomechanicsEngine.analyzeShot(
            shotId: String(format: "PR_%02d", nextRepNumber),
            shotIndex: nextRepNumber,
            frames: frameBuffer,
            contactFrameIndex: contactFrameIdx,
            contactSource: "auto_wrist_peak",
            stroke: stroke,
            handedness: handedness,
            halfWindowSec: 1.5,
            r2PostWindowMaxSec: nil,
            pilotSilentR1: pilotSafeMode
        ) else { return }

        let knee = summary.kneeFlexDepthMeanDeg
        let robustElbow = impactWindowElbowDeg(contactTime: contactTime) ?? summary.elbowAtContactDeg
        let h = summary.r2WristHeightMaxTorso
        let c = summary.r2CrossMaxTorso
        let d = summary.r2WristFinishShoulderDistMinTorso

        var verdict: SwingVerdict = .good
        var headline = "动作达标"
        var cue = positiveCues[positiveCueCursor % positiveCues.count]
        var tags: [MetricCheckTag] = []
        var r1RawEval = summary.r1RawState
        var r1Eval = "silent_missing"
        var r2RawEval = summary.r2RawState
        var r2Eval = "silent_missing"
        var candidateRule = "none"
        var thresholdSource = "provisional_pro_ref"

        switch technique {
        case .forehand, .backhand2H, .backhand1H:
            let r1Protected = (technique == .backhand1H) || pilotSafeMode
            let r1Threshold = (technique == .forehand) ? 100.3 : 97.1
            if let el = robustElbow {
                r1RawEval = (el < r1Threshold) ? "trigger" : "no_trigger"
                if !r1Protected {
                    r1Eval = r1RawEval
                }
            }

            if usePersonalBaseline, let pb = personalBaseline, technique == .forehand, pb.handedness == handedness.rawValue {
                thresholdSource = "personal_baseline_n\(pb.calibratedFromRepCount)"
                var trig = 0
                var miss = 0
                if let hv = h { if hv < pb.wristHeightMin { trig += 1 } } else { miss += 1 }
                if let cv = c { if cv < pb.crossMin { trig += 1 } } else { miss += 1 }
                if let dv = d { if dv > pb.finishDistMax { trig += 1 } } else { miss += 1 }
                r2RawEval = (trig >= 2) ? "trigger" : ((trig + miss >= 2) ? "silent_missing" : "no_trigger")
                r2Eval = (summary.r2K2ProvisionalState == "silent_missing") ? "silent_missing" : r2RawEval
            } else if useVisionCalibratedR2 && technique == .forehand {
                thresholdSource = "vision_calibrated_pro_ref"
                var trig = 0
                var miss = 0
                if let hv = h { if hv < -0.26 { trig += 1 } } else { miss += 1 }
                if let cv = c { if cv < -0.20 { trig += 1 } } else { miss += 1 }
                if let dv = d { if dv > 0.98 { trig += 1 } } else { miss += 1 }
                r2RawEval = (trig >= 2) ? "trigger" : ((trig + miss >= 2) ? "silent_missing" : "no_trigger")
                r2Eval = (summary.r2K2ProvisionalState == "silent_missing") ? "silent_missing" : r2RawEval
            } else {
                r2Eval = summary.r2K2ProvisionalState
            }

            let kneeTarget = (usePersonalBaseline && technique == .forehand) ? (personalBaseline?.kneeFlexMinDeg ?? 38.0) : 38.0
            let kneeOk = knee.map { $0 >= kneeTarget }
            let elbowOk: Bool? = r1Protected ? nil : (r1Eval == "silent_missing" ? nil : (r1Eval == "no_trigger"))
            let r2Ok: Bool? = (r2Eval == "silent_missing") ? nil : (r2Eval == "no_trigger")

            tags = [
                MetricCheckTag(label: "屈膝", value: knee.map { String(format: "%.0f°", $0) } ?? "--", passed: kneeOk),
                MetricCheckTag(label: r1Protected ? "肘角(静默)" : "肘角", value: robustElbow.map { String(format: "%.0f°", $0) } ?? "--", passed: elbowOk),
                MetricCheckTag(label: "随挥", value: h.map { String(format: "%.2f", $0) } ?? "--", passed: r2Ok)
            ]

            switch drillMode {
            case .kneeBend:
                guard let ok = kneeOk else {
                    verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""; break
                }
                if ok {
                    verdict = .good; headline = (knee ?? 0) >= 48 ? "屈膝很充分" : "屈膝达标"
                } else {
                    verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点，蓄好力"; candidateRule = "KNEE"
                }
            case .elbowSpace:
                guard let ok = elbowOk else {
                    verdict = .uncertain
                    headline = (technique == .backhand1H) ? "单反保护态（不评肘角）" : (pilotSafeMode ? "试点阶段 R1 静默记录" : "姿态遮挡，未计分")
                    cue = ""
                    break
                }
                if ok {
                    verdict = .good; headline = "手臂空间充足"
                } else {
                    verdict = .needsFix; headline = "注意夹肘"; cue = "击球别夹肘，向外打开一点"; candidateRule = "R1"
                }
            case .followThrough:
                guard let ok = r2Ok else {
                    verdict = .uncertain; headline = "随挥遮挡，未计分"; cue = ""; break
                }
                if ok {
                    verdict = .good; headline = "随挥到位"
                } else {
                    verdict = .needsFix; headline = "随挥不完整"
                    cue = ((h ?? 0) < -0.26) ? "随挥再拉高过肩" : "收拍跨过对侧肩"
                    candidateRule = "R2"
                }
            case .allAround:
                let hasAny = (kneeOk != nil || elbowOk != nil || r2Ok != nil)
                if !hasAny {
                    verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""
                } else if elbowOk == false {
                    verdict = .needsFix; headline = "注意夹肘"; cue = "击球别夹肘，向外打开一点"; candidateRule = "R1"
                } else if r2Ok == false {
                    verdict = .needsFix; headline = "随挥不完整"
                    cue = ((h ?? 0) < -0.26) ? "随挥再拉高过肩" : "收拍跨过对侧肩"
                    candidateRule = "R2"
                } else if kneeOk == false {
                    verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点，蓄好力"; candidateRule = "KNEE"
                } else {
                    verdict = .good; headline = "\(technique.title)好球"
                }
            }

        case .serve, .overhead:
            let reach = overheadReachMetrics(peakTime: contactTime, torsoLen: summary.torsoLengthMeters)
            let heightOk = reach.peakHeightTorso.map { $0 >= 0.80 }
            let extOk = reach.elbowAtPeakDeg.map { $0 >= 138.0 }
            let kneeOk: Bool? = (technique == .serve) ? knee.map { $0 >= 35.0 } : nil

            tags = [
                MetricCheckTag(label: "高点", value: reach.peakHeightTorso.map { String(format: "%.2f", $0) } ?? "--", passed: heightOk),
                MetricCheckTag(label: "伸展", value: reach.elbowAtPeakDeg.map { String(format: "%.0f°", $0) } ?? "--", passed: extOk)
            ]
            if technique == .serve {
                tags.insert(MetricCheckTag(label: "屈膝", value: knee.map { String(format: "%.0f°", $0) } ?? "--", passed: kneeOk), at: 0)
            }

            if heightOk == nil && extOk == nil {
                verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""
            } else if heightOk == false {
                verdict = .needsFix; headline = "击球点偏低"; cue = "击球点再往上够高一点"; candidateRule = "R3_HEIGHT"
            } else if extOk == false {
                verdict = .needsFix; headline = "手臂未伸直"; cue = "最高点手臂再伸直一点"; candidateRule = "R3_EXT"
            } else if kneeOk == false {
                verdict = .needsFix; headline = "蓄力屈膝偏浅"; cue = "发球前膝盖再蓄点力"; candidateRule = "R3_KNEE"
            } else {
                verdict = .good
                headline = (technique == .serve) ? "发球舒展" : "高压干脆"
                cue = (technique == .serve) ? "发球高点很棒！" : "高压击球点很漂亮！"
            }

        case .volley:
            let kneeOk = knee.map { $0 >= 34.0 }
            let elOk = robustElbow.map { $0 >= 95.0 }
            tags = [
                MetricCheckTag(label: "屈膝", value: knee.map { String(format: "%.0f°", $0) } ?? "--", passed: kneeOk),
                MetricCheckTag(label: "肘角", value: robustElbow.map { String(format: "%.0f°", $0) } ?? "--", passed: elOk)
            ]
            if kneeOk == nil && elOk == nil {
                verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""
            } else if kneeOk == false {
                verdict = .needsFix; headline = "重心偏高"; cue = "网前重心再压低一点"; candidateRule = "VOLLEY_KNEE"
            } else if elOk == false {
                verdict = .needsFix; headline = "肘部偏收"; cue = "肘部稳住，身前迎球"; candidateRule = "VOLLEY_ELBOW"
            } else {
                verdict = .good; headline = "截击干净"; cue = "截击很干脆！"
            }

        case .slice:
            let drop = sliceDropTorso(peakTime: contactTime, torsoLen: summary.torsoLengthMeters)
            let dropOk = drop.map { $0 >= 0.28 }
            let kneeOk = knee.map { $0 >= 34.0 }
            tags = [
                MetricCheckTag(label: "落差", value: drop.map { String(format: "%.2f", $0) } ?? "--", passed: dropOk),
                MetricCheckTag(label: "屈膝", value: knee.map { String(format: "%.0f°", $0) } ?? "--", passed: kneeOk)
            ]
            if dropOk == nil && kneeOk == nil {
                verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""
            } else if dropOk == false {
                verdict = .needsFix; headline = "下切轨迹不足"; cue = "由高往低，再往前送一点"; candidateRule = "SLICE_DROP"
            } else if kneeOk == false {
                verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点"; candidateRule = "SLICE_KNEE"
            } else {
                verdict = .good; headline = "切削流畅"; cue = "切削轨迹很流畅！"
            }
        }

        // 延迟预算与快节奏对攻门控（Audit §4：正手 0.85s 观察窗，超 1.0s 实时预算或快节奏对攻转回合后复盘）
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let evalElapsedSec = max(0.0, (nowAbs - practiceStartTime) - contactTime)
        let evalElapsedMs = (evalElapsedSec * 1000.0).rounded()
        let liveBudgetSec: Double = (technique == .backhand1H || technique == .slice) ? 1.25 : 1.00
        let interShotGap = lastContactRelativeTime.map { contactTime - $0 }
        lastContactRelativeTime = contactTime
        let isFastRally = (interShotGap != nil && interShotGap! < 1.80)
        let exceedsLiveBudget = pilotSafeMode && (evalElapsedSec > liveBudgetSec || isFastRally)

        var deliveryMode: CueDeliveryMode = .silentLogOnly
        var spokenRule = "none"

        if verdict == .good {
            positiveCueCursor += 1
            goodCount += 1
            streak += 1
            if streak > bestStreak { bestStreak = streak }
            if !exceedsLiveBudget {
                voice.playGoodTone()
            }
        } else if verdict == .needsFix {
            streak = 0
            if !exceedsLiveBudget {
                voice.playFixTone()
            }
        }

        let validNowPre = validRepCount + (verdict != .uncertain ? 1 : 0)
        let isSetDone = (targetReps > 0 && validNowPre >= targetReps)
        let shouldAttemptSpeak = !isSetDone && verdict != .uncertain && !cue.isEmpty && audioMode == .voiceAndTone

        if shouldAttemptSpeak {
            if exceedsLiveBudget {
                deliveryMode = .deferredPostRally
                spokenRule = "deferred_post_rally"
            } else {
                deliveryMode = .spokenNow
                spokenRule = (verdict == .needsFix) ? candidateRule : "POSITIVE"
            }
        }

        // 保存双证据帧（触球帧 + 随挥帧）到本地目录供练后复盘回看
        let followJPEG = evidenceFrameProvider?()
        let contactJPEG = pendingContactEvidenceJPEG
        pendingContactEvidenceJPEG = nil
        let (contactURL, followURL) = saveEvidenceFrames(repIndex: nextRepNumber, contactJPEG: contactJPEG, followJPEG: followJPEG)

        let record = PracticeRepRecord(
            repIndex: nextRepNumber,
            timestamp: Date(),
            technique: technique,
            stroke: stroke,
            verdict: verdict,
            headline: headline,
            coachingCue: cue,
            metricTags: tags,
            kneeFlexDepthDeg: knee,
            elbowAtContactDeg: robustElbow,
            r2WristHeight: h,
            r2Cross: c,
            r2FinishDist: d,
            peakWristSpeedMps: peakSpeed,
            r1RawState: r1RawEval,
            r1State: r1Eval,
            r2RawState: r2RawEval,
            r2State: r2Eval,
            deliveryMode: deliveryMode,
            spokenRule: spokenRule,
            evalElapsedMs: evalElapsedMs,
            spokenDelayMs: nil,
            thresholdSource: thresholdSource,
            contactEvidenceURL: contactURL,
            followThroughEvidenceURL: followURL,
            userRating: .unrated
        )
        let recordId = record.id
        reps.append(record)
        lastFeedback = record

        let contactAbsTime = practiceStartTime + contactTime
        if isSetDone {
            isActive = false
            phase = .idle
            stateLabel = "本组已完成"
            showSetCompleteSheet = true
            voice.speak("本组\(targetReps)拍完成，达标率百分之\(passRatePercent)")
        } else if deliveryMode == .spokenNow {
            voice.speak(cue) { [weak self] startedAbs in
                Task { @MainActor in
                    guard let self else { return }
                    let delayMs = max(0.0, (startedAbs - contactAbsTime) * 1000.0)
                    if let idx = self.reps.firstIndex(where: { $0.id == recordId }) {
                        self.reps[idx].spokenDelayMs = (delayMs * 10.0).rounded() / 10.0
                        if self.lastFeedback?.id == recordId {
                            self.lastFeedback = self.reps[idx]
                        }
                    }
                }
            }
        }
    }

    private func saveEvidenceFrames(repIndex: Int, contactJPEG: Data?, followJPEG: Data?) -> (URL?, URL?) {
        guard contactJPEG != nil || followJPEG != nil else { return (nil, nil) }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("PracticeEvidence", isDirectory: true)
            .appendingPathComponent(practiceEvidenceSessionId, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var cURL: URL? = nil
        var fURL: URL? = nil
        if let contactJPEG {
            let u = dir.appendingPathComponent(String(format: "rep_%03d_contact.jpg", repIndex))
            if (try? contactJPEG.write(to: u, options: .atomic)) != nil { cURL = u }
        }
        if let followJPEG {
            let u = dir.appendingPathComponent(String(format: "rep_%03d_follow.jpg", repIndex))
            if (try? followJPEG.write(to: u, options: .atomic)) != nil { fURL = u }
        }
        return (cURL, fURL)
    }
}
