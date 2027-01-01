import Foundation
import simd

/// 端上几何指标计算引擎（v2，2026-12-18 审计升级）：
/// - 严格对齐 metrics-pipeline/compute_metrics.py 与 iphone-vision-mapping-plan-v2-20261217.md
/// - 修复 v1 中 R2 腕高基准点（dSh -> mSh）与跨中线水平 X-Z 投影口径偏差
/// - 按实际帧率自适应中值滤波窗口（30fps -> 5 帧，60fps -> 9 帧）
/// - R2 触球后窗口上限 0.85s，有效帧 < 80% 或 torso_len < 0.15m 输出 silent_missing
/// - R1 单反禁用职业 Q1 P10 (148.42°)，暂用 201 拍业余 LOPO 占位阈值 123.3°
/// - R4 仅作静默探索记录，不触发任何规则提示
enum TennisBiomechanicsEngine {

    // MARK: - 离线暂行对照阈值（仅供双路对照日志，须经 §5 真机校准后冻结）

    private struct ProvisionalR2Thresholds {
        let wristHeightMin: Double   // trigger if <
        let crossMin: Double         // trigger if <
        let finishDistMax: Double    // trigger if >
    }

    /// PRD v1.2 §7：躯干长度合理性护栏（米），越界必须输出 silent_missing
    static let torsoLenMinMeters: Double = 0.25
    static let torsoLenMaxMeters: Double = 0.90

    /// 2027-01-01 试点前审核建议：第一轮 3 人正手试点期间，R1 正手/双反默认先静默，单反继续保护；
    /// 后台仍通过 `r1ShadowState` 与 `r1RawState` 记录对照，绝不对单反使用职业 148.42°。
    static func isR1VoiceEnabled(for stroke: StrokeType, pilotSilentR1: Bool = true) -> Bool {
        if pilotSilentR1 {
            return false
        }
        switch stroke {
        case .forehand, .backhand2H: return true
        case .backhand1H, .serve:    return false
        }
    }

    /// PRD v1.2 §5：R2 实时观察窗分轨（FH/BH.2H 用 0.85s，BH.1H 放宽至 1.1s）
    static func defaultR2PostWindowSec(for stroke: StrokeType) -> Double {
        return (stroke == .backhand1H) ? 1.1 : 0.85
    }

    private static func provisionalR1ElbowThreshold(for stroke: StrokeType) -> Double? {
        switch stroke {
        case .forehand:   return 100.26  // 职业 Q1 P10（201 拍验证 FP=0/38, TP=9/9）
        case .backhand2H: return 97.07   // 职业 Q1 P10（201 拍验证 FP=0/25, TP=3/3）
        case .backhand1H: return 123.3   // 禁用职业 P10 (148.42°, FP=89.3%)；改用业余 LOPO P10 占位（仅后台静默记录）
        case .serve:      return nil
        }
    }

    private static func provisionalR2Thresholds(for stroke: StrokeType) -> ProvisionalR2Thresholds? {
        switch stroke {
        case .forehand:
            return ProvisionalR2Thresholds(wristHeightMin: -0.19, crossMin: -0.02, finishDistMax: 0.79)
        case .backhand2H:
            return ProvisionalR2Thresholds(wristHeightMin: -0.34, crossMin: 0.35, finishDistMax: 0.69)
        case .backhand1H:
            return ProvisionalR2Thresholds(wristHeightMin: 0.291, crossMin: 1.022, finishDistMax: 0.767)
        case .serve:
            return nil
        }
    }

    // MARK: - 基础数学工具

    /// 3D 空间内角（顶点在 b，返回角度 0...180°），与 compute_metrics.py 的 angle_between 完全等价
    static func angleBetween(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Double? {
        guard a.x.isFinite, a.y.isFinite, a.z.isFinite,
              b.x.isFinite, b.y.isFinite, b.z.isFinite,
              c.x.isFinite, c.y.isFinite, c.z.isFinite else { return nil }
        let v1 = a - b
        let v2 = c - b
        let n1 = simd_length(v1)
        let n2 = simd_length(v2)
        guard n1 > 1e-6, n2 > 1e-6 else { return nil }
        let cosVal = max(-1.0, min(1.0, Double(simd_dot(v1, v2) / (n1 * n2))))
        let deg = acos(cosVal) * 180.0 / .pi
        return deg.isFinite ? deg : nil
    }

    /// 中值滤波（边沿填充），忽略 nil 值；30fps 用 k=5，60fps 用 k=9（保持 ~150-167ms 等效时间窗）
    static func medianFilter(_ values: [Double?], window k: Int = 5) -> [Double?] {
        let n = values.count
        guard n >= k, k >= 3 else { return values }
        let pad = k / 2
        var result = [Double?](repeating: nil, count: n)
        for i in 0..<n {
            var buf: [Double] = []
            buf.reserveCapacity(k)
            for j in (i - pad)...(i + pad) {
                let idx = max(0, min(n - 1, j))
                if let v = values[idx], v.isFinite {
                    buf.append(v)
                }
            }
            if !buf.isEmpty {
                buf.sort()
                let mid = buf.count / 2
                result[i] = (buf.count % 2 == 1) ? buf[mid] : 0.5 * (buf[mid - 1] + buf[mid])
            }
        }
        return result
    }

    /// 对 3D 关节点序列逐轴做中值滤波（严格对齐离线对世界坐标逐轴滤波的顺序）
    static func medianFilterVec3(_ points: [SIMD3<Float>?], window k: Int) -> [SIMD3<Float>?] {
        let xs = medianFilter(points.map { $0.map { Double($0.x) } }, window: k)
        let ys = medianFilter(points.map { $0.map { Double($0.y) } }, window: k)
        let zs = medianFilter(points.map { $0.map { Double($0.z) } }, window: k)
        return (0..<points.count).map { i in
            if let x = xs[i], let y = ys[i], let z = zs[i],
               x.isFinite, y.isFinite, z.isFinite {
                return SIMD3<Float>(Float(x), Float(y), Float(z))
            }
            return nil
        }
    }

    /// 分位数（线性插值，忽略非有限值），p ∈ [0, 1]；修复 CameraSessionManager.swift:304 调用缺失编译错误
    static func percentile(_ values: [Double], p: Double) -> Double? {
        let valid = values.filter { $0.isFinite }.sorted()
        guard !valid.isEmpty else { return nil }
        let clampedP = max(0.0, min(1.0, p))
        let pos = clampedP * Double(valid.count - 1)
        let lo = Int(floor(pos))
        let hi = Int(ceil(pos))
        if lo == hi { return valid[lo] }
        let weight = pos - Double(lo)
        return valid[lo] * (1.0 - weight) + valid[hi] * weight
    }

    static func median(_ values: [Double]) -> Double? {
        return percentile(values, p: 0.5)
    }

    static func round1(_ v: Double?) -> Double? {
        guard let v = v, v.isFinite else { return nil }
        return (v * 10.0).rounded() / 10.0
    }

    static func round3(_ v: Double?) -> Double? {
        guard let v = v, v.isFinite else { return nil }
        return (v * 1000.0).rounded() / 1000.0
    }

    // MARK: - 单帧实时指标（用于 HUD 观测）

    struct InstantFrameAngles {
        let kneeMeanDeg: Double?
        let kneeFlexDepthMeanDeg: Double?
        let domElbowDeg: Double?
        let sepDeg: Double?
    }

    static func computeInstantAngles(joints: [String: Vec3], handedness: Handedness) -> InstantFrameAngles {
        let lHip = joints[VisionJointKey.leftHip.rawValue]?.simd
        let rHip = joints[VisionJointKey.rightHip.rawValue]?.simd
        let lKnee = joints[VisionJointKey.leftKnee.rawValue]?.simd
        let rKnee = joints[VisionJointKey.rightKnee.rawValue]?.simd
        let lAnkle = joints[VisionJointKey.leftAnkle.rawValue]?.simd
        let rAnkle = joints[VisionJointKey.rightAnkle.rawValue]?.simd

        let lKneeAng = (lHip != nil && lKnee != nil && lAnkle != nil) ? angleBetween(lHip!, lKnee!, lAnkle!) : nil
        let rKneeAng = (rHip != nil && rKnee != nil && rAnkle != nil) ? angleBetween(rHip!, rKnee!, rAnkle!) : nil

        let kneeMean: Double? = {
            if let l = lKneeAng, let r = rKneeAng { return 0.5 * (l + r) }
            return lKneeAng ?? rKneeAng
        }()
        let kneeFlexDepth = kneeMean.map { 180.0 - $0 }

        let domSh = (handedness == .right ? joints[VisionJointKey.rightShoulder.rawValue] : joints[VisionJointKey.leftShoulder.rawValue])?.simd
        let domEl = (handedness == .right ? joints[VisionJointKey.rightElbow.rawValue] : joints[VisionJointKey.leftElbow.rawValue])?.simd
        let domWr = (handedness == .right ? joints[VisionJointKey.rightWrist.rawValue] : joints[VisionJointKey.leftWrist.rawValue])?.simd
        let domElbow = (domSh != nil && domEl != nil && domWr != nil) ? angleBetween(domSh!, domEl!, domWr!) : nil

        let lSh = joints[VisionJointKey.leftShoulder.rawValue]?.simd
        let rSh = joints[VisionJointKey.rightShoulder.rawValue]?.simd
        let sep: Double? = (lSh != nil && rSh != nil && lHip != nil && rHip != nil)
            ? separationXZ(leftShoulder: lSh!, rightShoulder: rSh!, leftHip: lHip!, rightHip: rHip!)
            : nil

        return InstantFrameAngles(
            kneeMeanDeg: round1(kneeMean),
            kneeFlexDepthMeanDeg: round1(kneeFlexDepth),
            domElbowDeg: round1(domElbow),
            sepDeg: round1(sep)
        )
    }

    /// 肩髋水平面分离度 sep（X-Z 平面投影夹角绝对值），任一投影线 < 0.12m 掩码返回 nil
    static func separationXZ(
        leftShoulder: SIMD3<Float>,
        rightShoulder: SIMD3<Float>,
        leftHip: SIMD3<Float>,
        rightHip: SIMD3<Float>,
        minProjectedLengthMeters: Float = 0.12
    ) -> Double? {
        let sh = rightShoulder - leftShoulder
        let hp = rightHip - leftHip
        let shXZ = SIMD2<Float>(sh.x, sh.z)
        let hpXZ = SIMD2<Float>(hp.x, hp.z)
        let n1 = simd_length(shXZ)
        let n2 = simd_length(hpXZ)
        guard n1 > minProjectedLengthMeters, n2 > minProjectedLengthMeters else { return nil }
        let cross = Double(shXZ.x * hpXZ.y - shXZ.y * hpXZ.x)
        let dot = Double(simd_dot(shXZ, hpXZ))
        return abs(atan2(cross, dot) * 180.0 / .pi)
    }

    // MARK: - 单拍窗口全指标汇总（触球帧前后窗口，默认 ±1.5s；R2 后窗上限 0.85s）

    static func analyzeShot(
        shotId: String,
        shotIndex: Int,
        frames: [FramePoseRecord],
        contactFrameIndex: Int,
        contactSource: String,
        stroke: StrokeType,
        handedness: Handedness,
        halfWindowSec: Double = 1.5,
        r2PostWindowMaxSec: Double? = nil,
        pilotSilentR1: Bool = true,
        contactVisible: Bool = true,
        eventType: String = "",
        spokenRule: String = "none",
        spokenDelayMs: Double? = nil,
        watchFrameDelta: Double? = nil
    ) -> ShotMetricsSummary? {
        guard !frames.isEmpty else { return nil }
        let effectiveR2WindowSec = r2PostWindowMaxSec ?? defaultR2PostWindowSec(for: stroke)
        guard let contactRecord = frames.min(by: { abs($0.frameIndex - contactFrameIndex) < abs($1.frameIndex - contactFrameIndex) }) else {
            return nil
        }

        let tContact = contactRecord.relativeTimeSec
        let windowFrames = frames.filter {
            $0.relativeTimeSec >= (tContact - halfWindowSec) &&
            $0.relativeTimeSec <= (tContact + halfWindowSec)
        }
        guard !windowFrames.isEmpty else { return nil }

        // 估算窗口内有效帧率，自适应选择 5 帧 (30fps) 或 9 帧 (60fps) 中值滤波
        let windowDuration = max(1e-3, (windowFrames.last!.relativeTimeSec - windowFrames.first!.relativeTimeSec))
        let effectiveFps = Double(max(1, windowFrames.count - 1)) / windowDuration
        let filterK = (effectiveFps >= 45.0) ? 9 : 5

        let detectedCount = windowFrames.filter { $0.poseDetected }.count
        let fracWithPose = Double(detectedCount) / Double(windowFrames.count)

        let contactLocalIdx = windowFrames.enumerated().min(by: {
            abs($0.element.frameIndex - contactFrameIndex) < abs($1.element.frameIndex - contactFrameIndex)
        })?.offset ?? (windowFrames.count / 2)

        // 逐帧序列提取
        var kneeMeanRaw: [Double?] = []
        var kneeMinSingleRaw: [Double?] = []
        var elbowDomRaw: [Double?] = []
        var hipDomRaw: [Double?] = []
        var shoulderThoraxRaw: [Double?] = []
        var shoulderSpineRaw: [Double?] = []
        var shoulderAltRaw: [Double?] = []
        var sepRaw: [Double?] = []
        var domWristsRaw: [SIMD3<Float>?] = []
        var domShouldersRaw: [SIMD3<Float>?] = []
        var contraShouldersRaw: [SIMD3<Float>?] = []
        var leftHipsRaw: [SIMD3<Float>?] = []
        var rightHipsRaw: [SIMD3<Float>?] = []
        var centerHeadsRaw: [SIMD3<Float>?] = []
        var timestamps: [Double] = []

        for rec in windowFrames {
            timestamps.append(rec.relativeTimeSec)
            guard let j = rec.joints3D else {
                kneeMeanRaw.append(nil)
                kneeMinSingleRaw.append(nil)
                elbowDomRaw.append(nil)
                hipDomRaw.append(nil)
                shoulderThoraxRaw.append(nil)
                shoulderSpineRaw.append(nil)
                shoulderAltRaw.append(nil)
                sepRaw.append(nil)
                domWristsRaw.append(nil)
                domShouldersRaw.append(nil)
                contraShouldersRaw.append(nil)
                leftHipsRaw.append(nil)
                rightHipsRaw.append(nil)
                centerHeadsRaw.append(nil)
                continue
            }

            let lSh = j[VisionJointKey.leftShoulder.rawValue]?.simd
            let rSh = j[VisionJointKey.rightShoulder.rawValue]?.simd
            let lEl = j[VisionJointKey.leftElbow.rawValue]?.simd
            let rEl = j[VisionJointKey.rightElbow.rawValue]?.simd
            let lWr = j[VisionJointKey.leftWrist.rawValue]?.simd
            let rWr = j[VisionJointKey.rightWrist.rawValue]?.simd
            let lHip = j[VisionJointKey.leftHip.rawValue]?.simd
            let rHip = j[VisionJointKey.rightHip.rawValue]?.simd
            let lKn = j[VisionJointKey.leftKnee.rawValue]?.simd
            let rKn = j[VisionJointKey.rightKnee.rawValue]?.simd
            let lAn = j[VisionJointKey.leftAnkle.rawValue]?.simd
            let rAn = j[VisionJointKey.rightAnkle.rawValue]?.simd
            let spine = j[VisionJointKey.spine.rawValue]?.simd
            let centerHead = j[VisionJointKey.centerHead.rawValue]?.simd

            let domSh = (handedness == .right) ? rSh : lSh
            let contraSh = (handedness == .right) ? lSh : rSh
            let domEl = (handedness == .right) ? rEl : lEl
            let domWr = (handedness == .right) ? rWr : lWr
            let domHip = (handedness == .right) ? rHip : lHip
            let domKn = (handedness == .right) ? rKn : lKn

            domWristsRaw.append(domWr)
            domShouldersRaw.append(domSh)
            contraShouldersRaw.append(contraSh)
            leftHipsRaw.append(lHip)
            rightHipsRaw.append(rHip)
            centerHeadsRaw.append(centerHead)

            // 膝角
            let lKneeAng = (lHip != nil && lKn != nil && lAn != nil) ? angleBetween(lHip!, lKn!, lAn!) : nil
            let rKneeAng = (rHip != nil && rKn != nil && rAn != nil) ? angleBetween(rHip!, rKn!, rAn!) : nil
            if let l = lKneeAng, let r = rKneeAng {
                kneeMeanRaw.append(0.5 * (l + r))
                kneeMinSingleRaw.append(min(l, r))
            } else {
                let single = lKneeAng ?? rKneeAng
                kneeMeanRaw.append(single)
                kneeMinSingleRaw.append(single)
            }

            // 肘角 & 髋角
            elbowDomRaw.append((domSh != nil && domEl != nil && domWr != nil) ? angleBetween(domSh!, domEl!, domWr!) : nil)
            hipDomRaw.append((domSh != nil && domHip != nil && domKn != nil) ? angleBetween(domSh!, domHip!, domKn!) : nil)

            // 躯干中心代理点 (MediaPipe 等价)
            if let ls = lSh, let rs = rSh, let lh = lHip, let rh = rHip {
                let midSh = 0.5 * (ls + rs)
                let midHip = 0.5 * (lh + rh)
                let thoraxProxy = 0.5 * (midSh + midHip)
                shoulderThoraxRaw.append((domSh != nil && domEl != nil) ? angleBetween(thoraxProxy, domSh!, domEl!) : nil)
                sepRaw.append(separationXZ(leftShoulder: ls, rightShoulder: rs, leftHip: lh, rightHip: rh))
            } else {
                shoulderThoraxRaw.append(nil)
                sepRaw.append(nil)
            }

            shoulderSpineRaw.append((spine != nil && domSh != nil && domEl != nil) ? angleBetween(spine!, domSh!, domEl!) : nil)
            shoulderAltRaw.append((contraSh != nil && domSh != nil && domEl != nil) ? angleBetween(contraSh!, domSh!, domEl!) : nil)
        }

        // 自适应中值滤波（30fps->5帧, 60fps->9帧）
        let kneeMeanFilt = medianFilter(kneeMeanRaw, window: filterK)
        let kneeSingleFilt = medianFilter(kneeMinSingleRaw, window: filterK)
        let elbowFilt = medianFilter(elbowDomRaw, window: filterK)
        let hipFilt = medianFilter(hipDomRaw, window: filterK)
        let shThoraxFilt = medianFilter(shoulderThoraxRaw, window: filterK)
        let shSpineFilt = medianFilter(shoulderSpineRaw, window: filterK)
        let shAltFilt = medianFilter(shoulderAltRaw, window: filterK)
        let sepFilt = medianFilter(sepRaw, window: filterK)

        let kneeMinMean = kneeMeanFilt.compactMap { $0 }.min()
        let kneeMinSingle = kneeSingleFilt.compactMap { $0 }.min()
        let elbowAtContact = elbowFilt[contactLocalIdx]
        let elbowMax = elbowFilt.compactMap { $0 }.max()

        let hipVals = hipFilt.compactMap { $0 }
        let hipRom: Double? = (hipVals.count >= 2) ? (hipVals.max()! - hipVals.min()!) : nil

        let shThoraxVals = shThoraxFilt.compactMap { $0 }
        let shThoraxMean = shThoraxVals.isEmpty ? nil : shThoraxVals.reduce(0, +) / Double(shThoraxVals.count)
        let shSpineVals = shSpineFilt.compactMap { $0 }
        let shSpineMean = shSpineVals.isEmpty ? nil : shSpineVals.reduce(0, +) / Double(shSpineVals.count)
        let shAltVals = shAltFilt.compactMap { $0 }
        let shAltMean = shAltVals.isEmpty ? nil : shAltVals.reduce(0, +) / Double(shAltVals.count)
        let shAtContact = shThoraxFilt[contactLocalIdx]
        let shAtEnd = shThoraxFilt.last ?? nil

        let sepValid = sepFilt.compactMap { $0 }
        let sepMax = sepValid.max()
        let sepAtContact = sepFilt[contactLocalIdx]
        let sepFracMasked = Double(sepRaw.filter { $0 == nil }.count) / Double(max(1, sepRaw.count))

        // 3D 腕速 (m/s)
        var wristSpeedRaw = [Double?](repeating: nil, count: windowFrames.count)
        for i in 1..<windowFrames.count {
            if let p0 = domWristsRaw[i - 1], let p1 = domWristsRaw[i] {
                let dt = timestamps[i] - timestamps[i - 1]
                if dt > 1e-4 {
                    wristSpeedRaw[i] = Double(simd_distance(p1, p0)) / dt
                }
            }
        }
        let wristSpeedFilt = medianFilter(wristSpeedRaw, window: filterK)
        var peakSpeed: Double? = nil
        var peakSpeedFrame: Int? = nil
        for (i, sp) in wristSpeedFilt.enumerated() {
            if let sp = sp, (peakSpeed == nil || sp > peakSpeed!) {
                peakSpeed = sp
                peakSpeedFrame = windowFrames[i].frameIndex
            }
        }

        // MARK: - 新 R2 三特征（逐轴中值滤波 -> 躯干长归一化 -> 触球后 [0, 0.85s] 窗口）
        let domWristsFilt = medianFilterVec3(domWristsRaw, window: filterK)
        let domShouldersFilt = medianFilterVec3(domShouldersRaw, window: filterK)
        let contraShouldersFilt = medianFilterVec3(contraShouldersRaw, window: filterK)
        let leftHipsFilt = medianFilterVec3(leftHipsRaw, window: filterK)
        let rightHipsFilt = medianFilterVec3(rightHipsRaw, window: filterK)

        var torsoLengths: [Double] = []
        var midShouldersFilt: [SIMD3<Float>?] = []
        for i in 0..<windowFrames.count {
            if let dSh = domShouldersFilt[i], let cSh = contraShouldersFilt[i] {
                let mSh = 0.5 * (dSh + cSh)
                midShouldersFilt.append(mSh)
                if let lh = leftHipsFilt[i], let rh = rightHipsFilt[i] {
                    let mHip = 0.5 * (lh + rh)
                    let tLen = Double(simd_distance(mSh, mHip))
                    if tLen.isFinite && tLen >= torsoLenMinMeters && tLen <= torsoLenMaxMeters {
                        torsoLengths.append(tLen)
                    }
                }
            } else {
                midShouldersFilt.append(nil)
            }
        }

        let torsoLen = median(torsoLengths)
        let torsoLenValid = torsoLen.map { $0.isFinite && $0 >= torsoLenMinMeters && $0 <= torsoLenMaxMeters } ?? false

        // 触球后 R2 窗口：FH/BH.2H 用 0.85s，BH.1H 放宽至 1.1s（可由调用方覆盖作 0.85s vs 1.1s A/B 对照）
        let postIndices = (contactLocalIdx..<windowFrames.count).filter {
            timestamps[$0] <= (tContact + effectiveR2WindowSec)
        }
        let postDetectedCount = postIndices.filter { windowFrames[$0].poseDetected && windowFrames[$0].poseConfidenceOk }.count
        let post3DCount = postIndices.filter { windowFrames[$0].poseDetected }.count
        let postContactPoseFrac = postIndices.isEmpty ? 0.0 : Double(postDetectedCount) / Double(postIndices.count)
        // v2.3：严格仅在触球后窗口内统计连续丢帧，防止触球前丢帧泄漏污染 R2 状态
        var postCurrDrop = 0
        var postMaxConsecutiveDrop = 0
        for idx in postIndices {
            if windowFrames[idx].poseDetected && windowFrames[idx].poseConfidenceOk {
                postCurrDrop = 0
            } else {
                postCurrDrop += 1
                if postCurrDrop > postMaxConsecutiveDrop {
                    postMaxConsecutiveDrop = postCurrDrop
                }
            }
        }
        let postHasConsecutiveDropViolation = postMaxConsecutiveDrop > 3

        var r2WristHeightMax: Double? = nil
        var r2CrossMax: Double? = nil
        var r2FinishDistMin: Double? = nil

        // v2.3：只要触球后有 >=5 帧 3D 检出即导出数值供校准诊断；产品级 r2State 仍严格受 80% 与连续丢帧<=3 门控保护
        if let tLen = torsoLen, torsoLenValid, post3DCount >= 5, !postIndices.isEmpty {
            var heightVals: [Double] = []
            var crossVals: [Double] = []
            var distVals: [Double] = []

            for i in postIndices {
                guard let wr = domWristsFilt[i],
                      let dSh = domShouldersFilt[i],
                      let cSh = contraShouldersFilt[i],
                      let mSh = midShouldersFilt[i],
                      wr.x.isFinite, wr.y.isFinite, wr.z.isFinite,
                      dSh.x.isFinite, dSh.y.isFinite, dSh.z.isFinite,
                      cSh.x.isFinite, cSh.y.isFinite, cSh.z.isFinite,
                      mSh.x.isFinite, mSh.y.isFinite, mSh.z.isFinite else {
                    continue
                }

                // 1) 腕高：严格对齐离线口径 (相对肩中点 mSh.y；Vision 3D +Y 向上，wr.y - mSh.y > 0 表示高于肩中点)
                let hVal = Double(wr.y - mSh.y) / tLen
                if hVal.isFinite { heightVals.append(hVal) }

                // 2) 跨中线：严格对齐离线口径（水平 X-Z 平面沿肩中点 -> 收拍肩轴投影）
                let finishSh = (stroke == .forehand) ? cSh : dSh
                let axisXZ = SIMD2<Float>(finishSh.x - mSh.x, finishSh.z - mSh.z)
                let axisLenXZ = simd_length(axisXZ)
                if axisLenXZ.isFinite && axisLenXZ > 0.05 {
                    let relWrXZ = SIMD2<Float>(wr.x - mSh.x, wr.z - mSh.z)
                    let proj = Double(simd_dot(relWrXZ, axisXZ / axisLenXZ)) / tLen
                    if proj.isFinite { crossVals.append(proj) }
                }

                // 3) 主腕到收拍肩的 3D 最小距离
                let dVal = Double(simd_distance(wr, finishSh)) / tLen
                if dVal.isFinite { distVals.append(dVal) }
            }

            r2WristHeightMax = heightVals.max()
            r2CrossMax = crossVals.max()
            r2FinishDistMin = distVals.min()
        }

        // MARK: - 三层口径规则评估（原始数值 / 最终状态含静默原因 / 实际播报）
        let r1VoiceEnabled = isR1VoiceEnabled(for: stroke, pilotSilentR1: pilotSilentR1)
        let contactConfidenceOk = windowFrames[contactLocalIdx].poseConfidenceOk && windowFrames[contactLocalIdx].consecutiveDropCount <= 3

        let r1RawState: RuleEvalState = {
            guard let th = provisionalR1ElbowThreshold(for: stroke),
                  let el = elbowAtContact, el.isFinite else {
                return .silentMissing
            }
            return (el < th) ? .trigger : .noTrigger
        }()

        let r1ShadowState: RuleEvalState = {
            guard contactVisible,
                  contactConfidenceOk,
                  torsoLenValid else {
                return .silentMissing
            }
            return r1RawState
        }()

        let r1State: RuleEvalState = (contactVisible && r1VoiceEnabled) ? r1ShadowState : .silentMissing
        let r1SilenceReason: String = {
            if r1State != .silentMissing { return "" }
            if !contactVisible { return "contact_not_visible" }
            if stroke == .backhand1H { return "bh1h_protected" }
            if stroke == .serve { return "stroke_unsupported" }
            if pilotSilentR1 { return "pilot_r1_silenced" }
            if !contactConfidenceOk { return "low_confidence" }
            if !torsoLenValid { return "torso_out_of_range" }
            return "missing_elbow"
        }()

        let r2RawState: RuleEvalState = {
            guard let th = provisionalR2Thresholds(for: stroke) else {
                return .silentMissing
            }
            var triggered = 0
            var missing = 0
            if let h = r2WristHeightMax, h.isFinite {
                if h < th.wristHeightMin { triggered += 1 }
            } else {
                missing += 1
            }
            if let c = r2CrossMax, c.isFinite {
                if c < th.crossMin { triggered += 1 }
            } else {
                missing += 1
            }
            if let d = r2FinishDistMin, d.isFinite {
                if d > th.finishDistMax { triggered += 1 }
            } else {
                missing += 1
            }
            if triggered >= 2 { return .trigger }
            if triggered + missing >= 2 { return .silentMissing }
            return .noTrigger
        }()

        let r2State: RuleEvalState = {
            guard contactVisible,
                  provisionalR2Thresholds(for: stroke) != nil,
                  torsoLenValid,
                  postContactPoseFrac >= 0.80,
                  !postHasConsecutiveDropViolation else {
                return .silentMissing
            }
            return r2RawState
        }()

        let r2SilenceReason: String = {
            if r2State != .silentMissing { return "" }
            if !contactVisible { return "contact_not_visible" }
            if provisionalR2Thresholds(for: stroke) == nil { return "stroke_unsupported" }
            if !torsoLenValid { return "torso_out_of_range" }
            if postContactPoseFrac < 0.80 { return "post_pose_frac_low" }
            if postHasConsecutiveDropViolation { return "consecutive_drop_gt_3" }
            return "missing_features"
        }()

        // R4 探索指标（centerHead 逐轴中值滤波后相对肩中点高度变化，静默记录）
        let centerHeadsFilt = medianFilterVec3(centerHeadsRaw, window: filterK)
        var r4HeadRise: Double? = nil
        if let tLen = torsoLen, torsoLenValid,
           let headAtC = centerHeadsFilt[contactLocalIdx],
           let mShAtC = midShouldersFilt[contactLocalIdx] {
            let hContact = Double(headAtC.y - mShAtC.y) / tLen
            let preHeights: [Double] = (0..<contactLocalIdx).compactMap { idx in
                guard timestamps[idx] >= (tContact - 0.5),
                      let h = centerHeadsFilt[idx],
                      let m = midShouldersFilt[idx] else { return nil }
                let val = Double(h.y - m.y) / tLen
                return val.isFinite ? val : nil
            }
            if hContact.isFinite && !preHeights.isEmpty {
                let preMean = preHeights.reduce(0, +) / Double(preHeights.count)
                let diff = hContact - preMean
                if diff.isFinite { r4HeadRise = diff }
            }
        }

        return ShotMetricsSummary(
            id: shotId,
            shotIndex: shotIndex,
            stroke: stroke.strokeCode,
            bhType: stroke.bhTypeCode,
            handedness: handedness.rawValue,
            contactFrame: contactRecord.frameIndex,
            windowStartFrame: windowFrames.first!.frameIndex,
            windowEndFrame: windowFrames.last!.frameIndex,
            contactSource: contactSource,
            fracFramesWithPose: round3(fracWithPose) ?? 0,
            filterWindowFrames: filterK,
            kneeMinMeanDeg: round1(kneeMinMean),
            kneeFlexDepthMeanDeg: round1(kneeMinMean.map { 180.0 - $0 }),
            kneeFlexDepthDeepDeg: round1(kneeMinSingle.map { 180.0 - $0 }),
            kneeMinSingleDeg: round1(kneeMinSingle),
            elbowAtContactDeg: round1(elbowAtContact),
            elbowMaxDomDeg: round1(elbowMax),
            hipRomDomDeg: round1(hipRom),
            shoulderMeanThoraxProxyDeg: round1(shThoraxMean),
            shoulderMeanSpineVisionDeg: round1(shSpineMean),
            shoulderMeanAltDomDeg: round1(shAltMean),
            shoulderAtContactDeg: round1(shAtContact),
            shoulderAtEndDeg: round1(shAtEnd),
            sepMaxDeg: round1(sepMax),
            sepAtContactDeg: round1(sepAtContact),
            sepFracMasked: round3(sepFracMasked) ?? 0,
            wristSpeedPeakMetersPerSec: round1(peakSpeed),
            wristSpeedPeakFrame: peakSpeedFrame,
            torsoLengthMeters: round3(torsoLen),
            postContactPoseFrac: round3(postContactPoseFrac) ?? 0,
            r2WristHeightMaxTorso: round3(r2WristHeightMax),
            r2CrossMaxTorso: round3(r2CrossMax),
            r2WristFinishShoulderDistMinTorso: round3(r2FinishDistMin),
            r1ProvisionalState: r1State.rawValue,
            r2K2ProvisionalState: r2State.rawValue,
            r4HeadRiseExploratoryTorso: round3(r4HeadRise),
            r1VoiceEnabled: r1VoiceEnabled,
            r1ShadowState: r1ShadowState.rawValue,
            r2PostWindowSec: effectiveR2WindowSec,
            r1RawState: r1RawState.rawValue,
            r2RawState: r2RawState.rawValue,
            r1SilenceReason: r1SilenceReason,
            r2SilenceReason: r2SilenceReason,
            spokenRule: spokenRule,
            spokenDelayMs: round1(spokenDelayMs),
            watchFrameDelta: round1(watchFrameDelta),
            eventType: eventType
        )
    }
}
