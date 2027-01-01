import Foundation
import simd

/// 严格按项目 SOP 与 metrics_definition.md 口径：只允许 "L" / "R"，杜绝 "left" / "right" 静默算反主侧。
enum Handedness: String, Codable, CaseIterable, Identifiable {
    case right = "R"
    case left = "L"

    var id: String { rawValue }
    var displayName: String { self == .right ? "右手 (R)" : "左手 (L)" }
}

enum StrokeType: String, Codable, CaseIterable, Identifiable {
    case forehand = "FH"
    case backhand2H = "BH_2H"
    case backhand1H = "BH_1H"
    case serve = "SERVE"

    var id: String { rawValue }

    var strokeCode: String {
        switch self {
        case .forehand: return "FH"
        case .backhand2H, .backhand1H: return "BH"
        case .serve: return "SERVE"
        }
    }

    var bhTypeCode: String {
        switch self {
        case .backhand1H: return "1H"
        case .backhand2H: return "2H"
        default: return ""
        }
    }

    var displayName: String {
        switch self {
        case .forehand: return "正手 FH"
        case .backhand2H: return "双反 BH-2H"
        case .backhand1H: return "单反 BH-1H"
        case .serve: return "发球 SERVE"
        }
    }
}

/// 严格三态规则输出（对齐 201 拍离线评估与实测方案 v2）
enum RuleEvalState: String, Codable {
    case trigger = "trigger"
    case noTrigger = "no_trigger"
    case silentMissing = "silent_missing"
}

enum CameraAngleLabel: String, Codable, CaseIterable, Identifiable {
    case trueSide = "true side view"
    case lowNearSide = "low near-side"
    case backSide = "back-side view"
    case baselineRear = "baseline rear"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .trueSide: return "侧面高位 (Q1)"
        case .lowNearSide: return "侧面低位 (~0.8m)"
        case .backSide: return "背侧真侧面"
        case .baselineRear: return "底线正后方"
        }
    }
}

/// 对应 Apple Vision 3D 17 个标准关节点名
enum VisionJointKey: String, Codable, CaseIterable {
    case root
    case spine
    case centerShoulder
    case centerHead
    case topHead
    case leftShoulder
    case leftElbow
    case leftWrist
    case rightShoulder
    case rightElbow
    case rightWrist
    case leftHip
    case leftKnee
    case leftAnkle
    case rightHip
    case rightKnee
    case rightAnkle
}

struct Vec3: Codable, Equatable {
    let x: Float
    let y: Float
    let z: Float

    var simd: SIMD3<Float> { SIMD3<Float>(x, y, z) }

    init(_ v: SIMD3<Float>) {
        self.x = v.x
        self.y = v.y
        self.z = v.z
    }
}

struct Point2D: Codable, Equatable {
    /// Vision 归一化坐标 [0, 1]，左下原点（渲染到 SwiftUI 时翻转 y）
    let x: Float
    let y: Float
}

/// 单帧 Vision 3D 骨架记录，与同步录制的原视频按 frameIndex 与 relativeTimeSec 1-to-1 对齐
struct FramePoseRecord: Codable {
    let frameIndex: Int
    let ptsSec: Double
    let relativeTimeSec: Double
    let poseDetected: Bool
    let inferenceMs: Double
    let personSwitchSuspected: Bool
    let bodyHeightMeters: Float?
    /// "measured" (LiDAR) 或 "reference" (无深度，默认 1.8m)
    let heightEstimation: String?
    /// 17 点 3D 坐标（米，root 髋中心为原点，Y 轴向上）
    let joints3D: [String: Vec3]?
    /// 17 点 2D 投影（pointInImage，归一化 0-1，左下原点）
    let joints2D: [String: Point2D]?
    /// 2D 兜底姿态检测（VNDetectHumanBodyPoseRequest）核心关节点最低置信度（<0.4 触发 silent_missing）
    let min2DConfidence: Float?
    /// 连续丢失/低置信度帧数（>3 帧触发 silent_missing）
    let consecutiveDropCount: Int
    /// 2D 置信度与连续性门控是否通过
    let poseConfidenceOk: Bool
}

struct ImpactEvent: Codable, Identifiable {
    let id: UUID
    /// "manual_tap" | "watch_imu" | "wrist_speed_peak"
    let source: String
    /// 对应当前录制视频的相对时间（秒）
    let relativeTimeSec: Double
    let estimatedFrameIndex: Int
    let peakAccelerationG: Double?
    let stroke: StrokeType
}

/// 单拍几何指标快照（对齐 metrics_definition.md + iphone-vision-mapping-plan-v2-20261217.md + PRD v1.2）
struct ShotMetricsSummary: Codable, Identifiable {
    let id: String
    let shotIndex: Int
    let stroke: String
    let bhType: String
    let handedness: String
    let contactFrame: Int
    let windowStartFrame: Int
    let windowEndFrame: Int
    let contactSource: String
    let fracFramesWithPose: Double
    let filterWindowFrames: Int

    // A 级（3D 同定义，仍须双路校准后才能搬用阈值）
    let kneeMinMeanDeg: Double?
    let kneeFlexDepthMeanDeg: Double?
    let kneeFlexDepthDeepDeg: Double?
    let kneeMinSingleDeg: Double?
    let elbowAtContactDeg: Double?

    // B 级（口径变化或窗口/深度敏感，须真机重校准）
    let elbowMaxDomDeg: Double?
    let hipRomDomDeg: Double?
    let shoulderMeanThoraxProxyDeg: Double?
    let shoulderMeanSpineVisionDeg: Double?
    let shoulderMeanAltDomDeg: Double?
    let shoulderAtContactDeg: Double?
    let shoulderAtEndDeg: Double?
    let sepMaxDeg: Double?
    let sepAtContactDeg: Double?
    let sepFracMasked: Double
    let wristSpeedPeakMetersPerSec: Double?
    let wristSpeedPeakFrame: Int?

    // R2 新替代代理（三特征躯干归一化 + k>=2 三态输出，不采用已证伪的肩角判法）
    let torsoLengthMeters: Double?
    let postContactPoseFrac: Double
    let r2WristHeightMaxTorso: Double?
    let r2CrossMaxTorso: Double?
    let r2WristFinishShoulderDistMinTorso: Double?

    // 暂行三态规则状态（仅作实测对照日志，冻结前不作为正式产品阈值）
    let r1ProvisionalState: String
    let r2K2ProvisionalState: String

    // R4 仅作静默探索记录，首版绝不触发实时语音反馈
    let r4HeadRiseExploratoryTorso: Double?

    // PRD v1.2 新增：R1 单反保护态与 R2 观察窗分轨标记（追加在末尾保持向后兼容）
    let r1VoiceEnabled: Bool
    let r1ShadowState: String
    let r2PostWindowSec: Double

    // v2.7 试点前审计升级：三层口径分离（原始数值 / 最终状态含静默原因 / 实际播报）+ Watch 同步差 + 事件类型
    let r1RawState: String
    let r2RawState: String
    let r1SilenceReason: String
    let r2SilenceReason: String
    let spokenRule: String
    let spokenDelayMs: Double?
    let watchFrameDelta: Double?
    let eventType: String
}

struct SessionMetadata: Codable {
    let sessionId: String
    let createdAtISO8601: String
    let deviceModel: String
    let iosVersion: String
    let playerId: String
    let handedness: String
    let defaultStroke: String
    let cameraAngle: String
    let targetFps: Int
    let visionInferenceStride: Int
    let measuredVideoFps: Double
    let totalVideoFrames: Int
    let totalVisionFramesAttempted: Int
    let fracFramesWithPose: Double
    let meanInferenceMs: Double
    let p90InferenceMs: Double
    let videoFilename: String
    let watchClockOffsetSec: Double?
    /// v2.7：单列 Watch 同步缺失与高 RTT 丢弃计数，避免漏记失败
    let watchMissingCount: Int?
    let watchDroppedHighRttCount: Int?
    /// v2.8：显式记录 App 版本、构建号、实际规则配置版本、静音/试点开关与 R4 独立授权状态
    let appVersion: String?
    let buildNumber: String?
    let rulesConfigVersion: String?
    let audioModeAtExport: String?
    let pilotSafeModeEnabled: Bool?
    let r4StudyOptIn: Bool?
}

struct SessionExportPayload: Codable {
    let schemaVersion: String
    let metadata: SessionMetadata
    let impacts: [ImpactEvent]
    let shots: [ShotMetricsSummary]
    let frames: [FramePoseRecord]
}

/// v2.4 实时站位构图引导状态（基于 v2.3 实测 >=38% 检出断崖经验）
enum FramingStatus: String {
    case noPerson
    case tooFar
    case optimal
    case tooClose

    var shortHint: String {
        switch self {
        case .noPerson: return "未检出全身"
        case .tooFar: return "太远 (<38%)，请走近"
        case .optimal: return "站位完美"
        case .tooClose: return "太近 (>78%)，请后退"
        }
    }
}

/// 实时 HUD 显示的轻量快照
struct LiveTelemetrySnapshot {
    var cameraFps: Double = 0
    var visionFps: Double = 0
    var lastInferenceMs: Double = 0
    var poseDetected: Bool = false
    var detectionRate: Double = 0
    var heightEstimationLabel: String = "--"
    var bodyHeightMeters: Float? = nil
    var personSwitchWarning: Bool = false
    var liveBodyHeightFraction: Double? = nil
    var framingStatus: FramingStatus = .noPerson

    // 实时单帧角度（仅作调试观测）
    var liveKneeFlexDepthDeg: Double? = nil
    var liveDomElbowDeg: Double? = nil
    var liveSepDeg: Double? = nil
    var liveJoints2D: [String: Point2D] = [:]
}
