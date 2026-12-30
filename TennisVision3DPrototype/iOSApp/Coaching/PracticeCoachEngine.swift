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
    let r1State: String
    let r2State: String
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
    @Published var audioMode: CoachAudioMode = .voiceAndTone {
        didSet { voice.audioMode = audioMode }
    }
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
        reps.filter { $0.verdict != .uncertain }.count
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
                        case .backhand1H, .slice: return 1.15
                        case .volley: return 0.70
                        default: return 0.90
                        }
                    }()
                    waitUntilTime = peakTime + postWait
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
            r2PostWindowMaxSec: nil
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
        var r1Eval = "silent_missing"
        var r2Eval = "silent_missing"

        switch technique {
        case .forehand, .backhand2H, .backhand1H:
            let r1Protected = (technique == .backhand1H)
            let r1Threshold = (technique == .forehand) ? 100.3 : 97.1
            if !r1Protected, let el = robustElbow {
                r1Eval = (el < r1Threshold) ? "trigger" : "no_trigger"
            }

            if useVisionCalibratedR2 && technique == .forehand {
                if summary.r2K2ProvisionalState == "silent_missing" {
                    r2Eval = "silent_missing"
                } else {
                    var trig = 0
                    var miss = 0
                    if let hv = h { if hv < -0.26 { trig += 1 } } else { miss += 1 }
                    if let cv = c { if cv < -0.20 { trig += 1 } } else { miss += 1 }
                    if let dv = d { if dv > 0.98 { trig += 1 } } else { miss += 1 }
                    r2Eval = (trig >= 2) ? "trigger" : ((trig + miss >= 2) ? "silent_missing" : "no_trigger")
                }
            } else {
                r2Eval = summary.r2K2ProvisionalState
            }

            let kneeOk = knee.map { $0 >= 38.0 }
            let elbowOk: Bool? = r1Protected ? nil : (r1Eval == "silent_missing" ? nil : (r1Eval == "no_trigger"))
            let r2Ok: Bool? = (r2Eval == "silent_missing") ? nil : (r2Eval == "no_trigger")

            tags = [
                MetricCheckTag(label: "屈膝", value: knee.map { String(format: "%.0f°", $0) } ?? "--", passed: kneeOk),
                MetricCheckTag(label: "肘角", value: robustElbow.map { String(format: "%.0f°", $0) } ?? "--", passed: elbowOk),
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
                    verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点，蓄好力"
                }
            case .elbowSpace:
                guard let ok = elbowOk else {
                    verdict = .uncertain
                    headline = r1Protected ? "单反保护态（不评肘角）" : "姿态遮挡，未计分"
                    cue = ""
                    break
                }
                if ok {
                    verdict = .good; headline = "手臂空间充足"
                } else {
                    verdict = .needsFix; headline = "注意夹肘"; cue = "击球别夹肘，向外打开一点"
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
                }
            case .allAround:
                let hasAny = (kneeOk != nil || elbowOk != nil || r2Ok != nil)
                if !hasAny {
                    verdict = .uncertain; headline = "姿态遮挡，未计分"; cue = ""
                } else if elbowOk == false {
                    verdict = .needsFix; headline = "注意夹肘"; cue = "击球别夹肘，向外打开一点"
                } else if r2Ok == false {
                    verdict = .needsFix; headline = "随挥不完整"
                    cue = ((h ?? 0) < -0.26) ? "随挥再拉高过肩" : "收拍跨过对侧肩"
                } else if kneeOk == false {
                    verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点，蓄好力"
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
                verdict = .needsFix; headline = "击球点偏低"; cue = "击球点再往上够高一点"
            } else if extOk == false {
                verdict = .needsFix; headline = "手臂未伸直"; cue = "最高点手臂再伸直一点"
            } else if kneeOk == false {
                verdict = .needsFix; headline = "蓄力屈膝偏浅"; cue = "发球前膝盖再蓄点力"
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
                verdict = .needsFix; headline = "重心偏高"; cue = "网前重心再压低一点"
            } else if elOk == false {
                verdict = .needsFix; headline = "肘部偏收"; cue = "肘部稳住，身前迎球"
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
                verdict = .needsFix; headline = "下切轨迹不足"; cue = "由高往低，再往前送一点"
            } else if kneeOk == false {
                verdict = .needsFix; headline = "屈膝偏浅"; cue = "膝盖再沉一点"
            } else {
                verdict = .good; headline = "切削流畅"; cue = "切削轨迹很流畅！"
            }
        }

        if verdict == .good {
            positiveCueCursor += 1
            goodCount += 1
            streak += 1
            if streak > bestStreak { bestStreak = streak }
            voice.playGoodTone()
        } else if verdict == .needsFix {
            streak = 0
            voice.playFixTone()
        }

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
            r1State: r1Eval,
            r2State: r2Eval
        )
        reps.append(record)
        lastFeedback = record

        let validNow = validRepCount
        if targetReps > 0 && validNow >= targetReps {
            isActive = false
            phase = .idle
            stateLabel = "本组已完成"
            showSetCompleteSheet = true
            voice.speak("本组\(targetReps)拍完成，达标率百分之\(passRatePercent)")
        } else if verdict != .uncertain && !cue.isEmpty {
            voice.speak(cue)
        }
    }
}
