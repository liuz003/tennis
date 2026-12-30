import Foundation
import Combine
import simd

/// 动作练习模式（室内空挥 / 球场实战均可）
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

    var subtitle: String {
        switch self {
        case .allAround: return "屈膝 + 肘角 + 随挥综合评分"
        case .kneeBend: return "目标屈膝深度 ≥ 38°"
        case .elbowSpace: return "触球瞬间主肘充分打开"
        case .followThrough: return "触球后完整收拍过肩"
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

struct PracticeRepRecord: Identifiable {
    let id = UUID()
    let repIndex: Int
    let timestamp: Date
    let stroke: StrokeType
    let verdict: SwingVerdict
    let headline: String
    let coachingCue: String
    let kneeFlexDepthDeg: Double?
    let elbowAtContactDeg: Double?
    let r2WristHeight: Double?
    let r2Cross: Double?
    let r2FinishDist: Double?
    let peakWristSpeedMps: Double
    let r1State: String
    let r2State: String
}

/// 动作练习实时教练引擎：
/// - 维护独立单调时间戳与 4s 滚动骨架缓冲区（非录制状态下也可准确分析）
/// - 基于主腕 3D 速度峰 + 位移门控的状态机自动识拍
/// - 复用 TennisBiomechanicsEngine 并严格遵守 PRD v1.2 §5/§7 静默保护（BH.1H R1 不播报批评，遮挡帧不扣分）
@MainActor
final class PracticeCoachEngine: ObservableObject {

    // MARK: - User Config
    @Published var drillMode: PracticeDrillMode = .allAround
    @Published var stroke: StrokeType = .forehand
    @Published var handedness: Handedness = .right
    @Published var sensitivity: SwingSensitivity = .indoorNormal
    /// 0 表示自由练习，不自动结束
    @Published var targetReps: Int = 10
    @Published var voiceEnabled: Bool = true {
        didSet { voice.isMuted = !voiceEnabled }
    }
    /// 正手 R2 默认启用 v2.3 实测偏置平移阈值 (-0.26, -0.20, 0.98)
    @Published var useVisionCalibratedR2: Bool = true

    // MARK: - Live State
    @Published var isActive: Bool = false
    @Published var liveWristSpeedMps: Double = 0.0
    @Published var stateLabel: String = "点击开始练习"
    @Published var reps: [PracticeRepRecord] = []
    @Published var goodCount: Int = 0
    @Published var streak: Int = 0
    @Published var bestStreak: Int = 0
    @Published var lastFeedback: PracticeRepRecord? = nil
    @Published var showSetCompleteSheet: Bool = false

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

    private var peakSpeed: Double = 0.0
    private var peakFrameIdx: Int = 0
    private var peakTime: Double = 0.0
    private var peakStartTime: Double = 0.0
    private var waitUntilTime: Double = 0.0
    private var cooldownUntilTime: Double = 0.0
    private var positiveCueCursor: Int = 0

    private let bufferWindowSec: Double = 4.0
    private let positiveCues = [
        "好球，动作很舒展",
        "收拍很到位",
        "节奏漂亮，继续保持"
    ]

    // MARK: - Lifecycle

    func startPractice() {
        voice.isMuted = !voiceEnabled
        if showSetCompleteSheet {
            resetSet()
        }
        isActive = true
        phase = .idle
        stateLabel = "准备就绪，请挥拍"
        if reps.isEmpty {
            voice.speak("开始练习，站进绿框后挥拍")
        }
    }

    func pausePractice() {
        isActive = false
        phase = .idle
        liveWristSpeedMps = 0.0
        stateLabel = "已暂停"
    }

    func resetSet() {
        voice.stop()
        reps.removeAll()
        goodCount = 0
        streak = 0
        bestStreak = 0
        lastFeedback = nil
        showSetCompleteSheet = false
        phase = .idle
        frameBuffer.removeAll(keepingCapacity: true)
        practiceStartTime = CFAbsoluteTimeGetCurrent()
        localFrameIdx = 0
        liveWristSpeedMps = 0.0
        stateLabel = isActive ? "准备就绪，请挥拍" : "点击开始练习"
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

        // 保留最近 4.0 秒滚动窗口
        let cutoff = nowRel - bufferWindowSec
        if let firstKeep = frameBuffer.firstIndex(where: { $0.relativeTimeSec >= cutoff }), firstKeep > 0 {
            frameBuffer.removeFirst(firstKeep)
        }

        // 计算最近 3 个有效帧的平滑主腕 3D 速度
        let speed = computeSmoothedWristSpeed()
        liveWristSpeedMps = speed

        guard isActive else { return }

        switch phase {
        case .idle:
            if stamped.poseDetected && stamped.poseConfidenceOk && speed >= sensitivity.speedThresholdMps {
                phase = .trackingPeak
                peakSpeed = speed
                peakFrameIdx = stamped.frameIndex
                peakTime = nowRel
                peakStartTime = nowRel
                stateLabel = "检测到挥拍..."
            } else {
                stateLabel = "准备就绪，请挥拍"
            }

        case .trackingPeak:
            if speed > peakSpeed {
                peakSpeed = speed
                peakFrameIdx = stamped.frameIndex
                peakTime = nowRel
            }
            if (nowRel - peakTime) >= 0.14 || (nowRel - peakStartTime) >= 0.35 {
                let disp = dominantWristDisplacement(from: peakTime - 0.25, to: peakTime + 0.10)
                if disp >= sensitivity.minDisplacementMeters {
                    let postWait = (stroke == .backhand1H) ? 1.15 : 0.92
                    waitUntilTime = peakTime + postWait
                    phase = .waitingFollowThrough
                    stateLabel = "正在追踪随挥..."
                } else {
                    phase = .idle
                    stateLabel = "准备就绪，请挥拍"
                }
            }

        case .waitingFollowThrough:
            if nowRel >= waitUntilTime {
                evaluateSwing(contactFrameIdx: peakFrameIdx, peakSpeed: peakSpeed)
                cooldownUntilTime = nowRel + 1.10
                phase = .cooldown
                stateLabel = "冷却中..."
            }

        case .cooldown:
            if nowRel >= cooldownUntilTime {
                phase = .idle
                stateLabel = isActive ? "准备就绪，请挥拍" : "本组完成"
            }
        }
    }

    // MARK: - Speed & Displacement Helpers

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
            guard fr.poseDetected, let pt = fr.joints3D?[wristKey]?.simd else {
                continue
            }
            if let p0 = prevPt, let t0 = prevT {
                let dt = fr.relativeTimeSec - t0
                if dt >= 0.005 && dt <= 0.25 {
                    let sp = Double(simd_distance(pt, p0)) / dt
                    if sp.isFinite && sp <= 28.0 {
                        speeds.append(sp)
                    }
                }
            }
            prevPt = pt
            prevT = fr.relativeTimeSec
        }
        guard !speeds.isEmpty else { return 0.0 }
        let tail = speeds.suffix(3)
        return tail.reduce(0, +) / Double(tail.count)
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

    // MARK: - Swing Evaluation & Voice Cue

    private func evaluateSwing(contactFrameIdx: Int, peakSpeed: Double) {
        let nextRepNumber = reps.count + 1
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
        let elbow = summary.elbowAtContactDeg
        let h = summary.r2WristHeightMaxTorso
        let c = summary.r2CrossMaxTorso
        let d = summary.r2WristFinishShoulderDistMinTorso

        // R1 评估（单反 BH.1H 严格遵循 PRD v1.2 §5 保护态，不播报批评）
        let r1Protected = !TennisBiomechanicsEngine.isR1VoiceEnabled(for: stroke)
        let r1Eval = r1Protected ? "silent_missing" : summary.r1ProvisionalState

        // R2 评估（FH 可切换 v2.3 实测偏置平移阈值）
        let r2Eval: String
        if useVisionCalibratedR2 && stroke == .forehand {
            if summary.r2K2ProvisionalState == "silent_missing" {
                r2Eval = "silent_missing"
            } else {
                var trig = 0
                var miss = 0
                if let hv = h { if hv < -0.26 { trig += 1 } } else { miss += 1 }
                if let cv = c { if cv < -0.20 { trig += 1 } } else { miss += 1 }
                if let dv = d { if dv > 0.98 { trig += 1 } } else { miss += 1 }
                if trig >= 2 {
                    r2Eval = "trigger"
                } else if trig + miss >= 2 {
                    r2Eval = "silent_missing"
                } else {
                    r2Eval = "no_trigger"
                }
            }
        } else {
            r2Eval = summary.r2K2ProvisionalState
        }

        let kneeOk = knee.map { $0 >= 38.0 }

        // 依据当前练习模式判定达标状态与唯一核心语音纠错
        var verdict: SwingVerdict = .good
        var headline = "动作达标"
        var cue = positiveCues[positiveCueCursor % positiveCues.count]

        switch drillMode {
        case .kneeBend:
            guard let ok = kneeOk else {
                verdict = .uncertain
                headline = "姿态遮挡，未计分"
                cue = ""
                break
            }
            if ok {
                verdict = .good
                headline = (knee ?? 0) >= 48.0 ? "屈膝很充分" : "屈膝达标"
            } else {
                verdict = .needsFix
                headline = "屈膝偏浅"
                cue = "膝盖再沉一点"
            }

        case .elbowSpace:
            if r1Protected || r1Eval == "silent_missing" {
                verdict = .uncertain
                headline = r1Protected ? "单反保护态（不评肘角）" : "姿态遮挡，未计分"
                cue = ""
            } else if r1Eval == "trigger" {
                verdict = .needsFix
                headline = "注意夹肘"
                cue = "击球别夹肘，向外打开"
            } else {
                verdict = .good
                headline = "手臂空间充足"
            }

        case .followThrough:
            if r2Eval == "silent_missing" {
                verdict = .uncertain
                headline = "随挥遮挡，未计分"
                cue = ""
            } else if r2Eval == "trigger" {
                verdict = .needsFix
                headline = "随挥不完整"
                if let hv = h, hv < -0.26 {
                    cue = "随挥再拉高过肩"
                } else {
                    cue = "收拍跨过对侧肩"
                }
            } else {
                verdict = .good
                headline = "随挥到位"
            }

        case .allAround:
            let hasAnySignal = (!r1Protected && r1Eval != "silent_missing") || (r2Eval != "silent_missing") || (kneeOk != nil)
            if !hasAnySignal {
                verdict = .uncertain
                headline = "姿态遮挡，未计分"
                cue = ""
            } else if !r1Protected && r1Eval == "trigger" {
                verdict = .needsFix
                headline = "注意夹肘"
                cue = "击球别夹肘，向外打开"
            } else if r2Eval == "trigger" {
                verdict = .needsFix
                headline = "随挥不完整"
                if let hv = h, hv < -0.26 {
                    cue = "随挥再拉高过肩"
                } else {
                    cue = "收拍跨过对侧肩"
                }
            } else if kneeOk == false {
                verdict = .needsFix
                headline = "屈膝偏浅"
                cue = "膝盖再沉一点"
            } else {
                verdict = .good
                headline = "好球"
            }
        }

        if verdict == .good {
            positiveCueCursor += 1
            goodCount += 1
            streak += 1
            if streak > bestStreak { bestStreak = streak }
        } else if verdict == .needsFix {
            streak = 0
        }

        let record = PracticeRepRecord(
            repIndex: nextRepNumber,
            timestamp: Date(),
            stroke: stroke,
            verdict: verdict,
            headline: headline,
            coachingCue: cue,
            kneeFlexDepthDeg: knee,
            elbowAtContactDeg: elbow,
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
