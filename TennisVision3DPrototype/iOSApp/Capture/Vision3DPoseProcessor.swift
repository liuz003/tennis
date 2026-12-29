import Foundation
import Vision
import CoreVideo
import ImageIO
import simd

/// 封装 Apple Vision 3D 人体骨架提取 (iOS 17+, 17 点, 米制, root 原点)
/// 并内置基于 root 2D 投影与身高连续性的简易多人防跳变检查 (§3 / §7)。
final class Vision3DPoseProcessor {

    private let request = VNDetectHumanBodyPose3DRequest()
    /// 2D 兜底姿态请求：Vision 3D 不提供逐点 confidence，按 PRD v1.2 §7 须以 2D 置信度门控 (<0.4 / 连续丢帧 >3) 兜底
    private let request2D = VNDetectHumanBodyPoseRequest()

    // 人物锁定状态（防止球场双打/背景路人导致 Vision 3D 切人）
    private var lastRoot2D: SIMD2<Float>?
    private var lastBodyHeight: Float?
    private var consecutiveDropCount: Int = 0
    private let maxRootJumpNormalized: Float = 0.22
    private let maxHeightJumpMeters: Float = 0.35
    private let min2DConfidenceThreshold: Float = 0.4
    private let maxConsecutiveDropFrames: Int = 3

    private static let core2DJoints: [VNHumanBodyPoseObservation.JointName] = [
        .leftShoulder, .rightShoulder, .leftElbow, .rightElbow,
        .leftWrist, .rightWrist, .leftHip, .rightHip, .leftKnee, .rightKnee
    ]

    private static let jointMapping: [(VisionJointKey, VNHumanBodyPose3DObservation.JointName)] = [
        (.root, .root),
        (.spine, .spine),
        (.centerShoulder, .centerShoulder),
        (.centerHead, .centerHead),
        (.topHead, .topHead),
        (.leftShoulder, .leftShoulder),
        (.leftElbow, .leftElbow),
        (.leftWrist, .leftWrist),
        (.rightShoulder, .rightShoulder),
        (.rightElbow, .rightElbow),
        (.rightWrist, .rightWrist),
        (.leftHip, .leftHip),
        (.leftKnee, .leftKnee),
        (.leftAnkle, .leftAnkle),
        (.rightHip, .rightHip),
        (.rightKnee, .rightKnee),
        (.rightAnkle, .rightAnkle)
    ]

    func resetTrackingLock() {
        lastRoot2D = nil
        lastBodyHeight = nil
        consecutiveDropCount = 0
    }

    /// 对单帧 CVPixelBuffer 执行 Vision 3D 推理（含 2D 置信度兜底与有限值检查）并返回结构化骨架记录
    func process(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up,
        frameIndex: Int,
        ptsSec: Double,
        relativeTimeSec: Double
    ) -> FramePoseRecord {
        let startTime = CFAbsoluteTimeGetCurrent()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])

        do {
            try handler.perform([request, request2D])
        } catch {
            consecutiveDropCount += 1
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            return FramePoseRecord(
                frameIndex: frameIndex,
                ptsSec: ptsSec,
                relativeTimeSec: relativeTimeSec,
                poseDetected: false,
                inferenceMs: elapsedMs,
                personSwitchSuspected: false,
                bodyHeightMeters: nil,
                heightEstimation: nil,
                joints3D: nil,
                joints2D: nil,
                min2DConfidence: nil,
                consecutiveDropCount: consecutiveDropCount,
                poseConfidenceOk: false
            )
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

        guard let observation = request.results?.first else {
            consecutiveDropCount += 1
            return FramePoseRecord(
                frameIndex: frameIndex,
                ptsSec: ptsSec,
                relativeTimeSec: relativeTimeSec,
                poseDetected: false,
                inferenceMs: elapsedMs,
                personSwitchSuspected: false,
                bodyHeightMeters: nil,
                heightEstimation: nil,
                joints3D: nil,
                joints2D: nil,
                min2DConfidence: nil,
                consecutiveDropCount: consecutiveDropCount,
                poseConfidenceOk: false
            )
        }

        var joints3D: [String: Vec3] = [:]
        var joints2D: [String: Point2D] = [:]
        joints3D.reserveCapacity(17)
        joints2D.reserveCapacity(17)

        for (key, vnJoint) in Self.jointMapping {
            if let pt3D = try? observation.recognizedPoint(vnJoint) {
                let col3 = pt3D.position.columns.3
                // PRD v1.2 §7：入口拦截 NaN/Inf，避免污染后续滤波与规则计算
                if col3.x.isFinite && col3.y.isFinite && col3.z.isFinite {
                    joints3D[key.rawValue] = Vec3(SIMD3<Float>(col3.x, col3.y, col3.z))
                }
            }
            if let pt2D = try? observation.pointInImage(vnJoint) {
                let px = Float(pt2D.x)
                let py = Float(pt2D.y)
                if px.isFinite && py.isFinite {
                    joints2D[key.rawValue] = Point2D(x: px, y: py)
                }
            }
        }

        // 2D 兜底置信度门控（v2.3：多人时按 root 2D 距离匹配对应人员，并改用中位数防止单一被遮挡远端关节点误杀整帧）
        var min2DConf: Float? = nil
        if let obs2DResults = request2D.results, !obs2DResults.isEmpty {
            let matchedObs2D: VNHumanBodyPoseObservation? = {
                if obs2DResults.count == 1 || joints2D[VisionJointKey.root.rawValue] == nil {
                    return obs2DResults.first
                }
                guard let root3D = joints2D[VisionJointKey.root.rawValue] else {
                    return obs2DResults.first
                }
                let targetRoot = SIMD2<Float>(root3D.x, root3D.y)
                return obs2DResults.min(by: { a, b in
                    func hipCenter(_ obs: VNHumanBodyPoseObservation) -> SIMD2<Float>? {
                        guard let pts = try? obs.recognizedPoints(.all) else { return nil }
                        if let root = pts[.root], root.confidence > 0.1 {
                            return SIMD2<Float>(Float(root.location.x), Float(root.location.y))
                        }
                        if let lh = pts[.leftHip], let rh = pts[.rightHip], lh.confidence > 0.1, rh.confidence > 0.1 {
                            return SIMD2<Float>(Float(0.5 * (lh.location.x + rh.location.x)),
                                                Float(0.5 * (lh.location.y + rh.location.y)))
                        }
                        return nil
                    }
                    let da = hipCenter(a).map { simd_distance($0, targetRoot) } ?? Float.greatestFiniteMagnitude
                    let db = hipCenter(b).map { simd_distance($0, targetRoot) } ?? Float.greatestFiniteMagnitude
                    return da < db
                })
            }()
            if let obs2D = matchedObs2D,
               let pts2D = try? obs2D.recognizedPoints(.all) {
                let confs = Self.core2DJoints.compactMap { jName -> Float? in
                    guard let c = pts2D[jName]?.confidence, c.isFinite else { return nil }
                    return c
                }.sorted()
                if confs.count >= 4 {
                    let mid = confs.count / 2
                    min2DConf = (confs.count % 2 == 1) ? confs[mid] : 0.5 * (confs[mid - 1] + confs[mid])
                } else if !confs.isEmpty {
                    min2DConf = confs.min()
                }
            }
        }

        let poseDetected = !joints3D.isEmpty
        let confGatePass = poseDetected && (min2DConf.map { $0 >= min2DConfidenceThreshold } ?? true)
        if confGatePass {
            consecutiveDropCount = 0
        } else {
            consecutiveDropCount += 1
        }
        let poseConfidenceOk = confGatePass && (consecutiveDropCount <= maxConsecutiveDropFrames)

        let height = observation.bodyHeight
        let heightMode: String = (observation.heightEstimation == .measured) ? "measured" : "reference"

        // 人物锁定连续性检查
        var personSwitch = false
        if let root2D = joints2D[VisionJointKey.root.rawValue] {
            let currentRoot = SIMD2<Float>(root2D.x, root2D.y)
            if let prevRoot = lastRoot2D {
                let jump = simd_distance(currentRoot, prevRoot)
                if jump > maxRootJumpNormalized {
                    personSwitch = true
                }
            }
            if let prevH = lastBodyHeight, heightMode == "measured" {
                if abs(height - prevH) > maxHeightJumpMeters {
                    personSwitch = true
                }
            }
            lastRoot2D = currentRoot
            lastBodyHeight = height
        }

        return FramePoseRecord(
            frameIndex: frameIndex,
            ptsSec: ptsSec,
            relativeTimeSec: relativeTimeSec,
            poseDetected: poseDetected,
            inferenceMs: elapsedMs,
            personSwitchSuspected: personSwitch,
            bodyHeightMeters: height.isFinite ? height : nil,
            heightEstimation: heightMode,
            joints3D: joints3D,
            joints2D: joints2D,
            min2DConfidence: min2DConf,
            consecutiveDropCount: consecutiveDropCount,
            poseConfidenceOk: poseConfidenceOk
        )
    }
}
