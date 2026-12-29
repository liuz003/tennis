import Foundation
import CoreMotion
import WatchConnectivity

/// 可选 watchOS 10+ 伴侣模块：
/// 使用 CoreMotion deviceMotion (100Hz) 检测击球瞬间的加速度峰值，并通过 WatchConnectivity 回传时间戳。
/// 注意：半天 20 拍最小验证可直接仅用 iPhone 端完成；接入 Watch 后可同步验证 §5.3 的触球帧对齐误差 (<= 1 帧 @60fps)。
final class WatchImpactDetector: NSObject, ObservableObject, WCSessionDelegate {
    @Published var isMonitoring = false
    @Published var impactCount = 0

    private let motionManager = CMMotionManager()
    private let motionQueue = OperationQueue()
    private var lastTriggerTime: TimeInterval = 0

    /// 击球冲击阈值（单位 G，初版经验值，球场实测时可按球员力量微调）
    var impactThresholdG: Double = 6.5
    /// 冷却时间（秒），防止同一拍余震重复触发
    var cooldownSec: TimeInterval = 0.85

    override init() {
        super.init()
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
    }

    func startMonitoring() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 100.0
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] data, _ in
            guard let self, let data else { return }
            let acc = data.userAcceleration
            let magG = sqrt(acc.x * acc.x + acc.y * acc.y + acc.z * acc.z)
            let now = Date().timeIntervalSince1970
            if magG >= self.impactThresholdG && (now - self.lastTriggerTime) >= self.cooldownSec {
                self.lastTriggerTime = now
                self.sendImpact(epochSec: now, peakG: magG)
            }
        }
        DispatchQueue.main.async { self.isMonitoring = true }
    }

    func stopMonitoring() {
        motionManager.stopDeviceMotionUpdates()
        DispatchQueue.main.async { self.isMonitoring = false }
    }

    private func sendImpact(epochSec: Double, peakG: Double) {
        DispatchQueue.main.async { self.impactCount += 1 }
        guard WCSession.default.isReachable else { return }
        WCSession.default.sendMessage([
            "type": "impact_event",
            "watch_epoch_s": epochSec,
            "peak_g": peakG
        ], replyHandler: nil, errorHandler: nil)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        if let type = message["type"] as? String, type == "clock_ping" {
            replyHandler(["t_watch": Date().timeIntervalSince1970])
        } else {
            replyHandler([:])
        }
    }
}
