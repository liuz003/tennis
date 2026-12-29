import Foundation
import WatchConnectivity
import Combine

/// iPhone 端 WatchConnectivity 时钟同步与冲击事件接收器（可选模块，单机验证时可不连表）
final class PhoneWatchSyncManager: NSObject, ObservableObject, WCSessionDelegate {
    @Published var isWatchReachable = false
    @Published var clockOffsetSec: Double? = nil
    @Published var lastClockSyncRttSec: Double? = nil
    @Published var lastImpactTimestamp: Double? = nil

    var onWatchImpactReceived: ((Double, Double) -> Void)?

    override init() {
        super.init()
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }
    }

    /// Ping-Pong 测算 iPhone 与 Watch 时钟偏移（target: 时间对齐误差 <= 300ms）
    func syncClockWithWatch() {
        guard WCSession.default.isReachable else { return }
        let t0 = Date().timeIntervalSince1970
        WCSession.default.sendMessage(["type": "clock_ping", "t0": t0], replyHandler: { [weak self] reply in
            let t3 = Date().timeIntervalSince1970
            guard let tWatch = reply["t_watch"] as? Double else { return }
            let rtt = t3 - t0
            let estimatedOffset = (t0 + rtt * 0.5) - tWatch
            DispatchQueue.main.async {
                self?.lastClockSyncRttSec = rtt
                self?.clockOffsetSec = estimatedOffset
            }
        }, errorHandler: nil)
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        DispatchQueue.main.async {
            self.isWatchReachable = session.isReachable
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            self.isWatchReachable = session.isReachable
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let type = message["type"] as? String, type == "impact_event",
              let watchEpoch = message["watch_epoch_s"] as? Double else { return }
        let peakG = (message["peak_g"] as? Double) ?? 0.0
        DispatchQueue.main.async {
            self.lastImpactTimestamp = watchEpoch
            self.onWatchImpactReceived?(watchEpoch, peakG)
        }
    }
}
