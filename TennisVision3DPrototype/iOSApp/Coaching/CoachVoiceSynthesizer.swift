import Foundation
import AVFoundation
import AudioToolbox

/// 播报反馈模式
enum CoachAudioMode: String, CaseIterable, Identifiable {
    case voiceAndTone = "VOICE_TONE"
    case toneOnly = "TONE_ONLY"
    case muted = "MUTED"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voiceAndTone: return "语音+提示音"
        case .toneOnly: return "仅提示音"
        case .muted: return "静音(仅回放)"
        }
    }
}

/// 可选中文音色信息（按 高质量 > 增强版 > 标准 自动排序）
struct VoiceOption: Identifiable, Hashable {
    let id: String
    let name: String
    let language: String
    let qualityLabel: String
    let qualityRank: Int

    var isHighQuality: Bool { qualityRank >= 2 }
}

/// 练习模式语音与提示音播报器（v2.7 试点前审计版）：
/// - 默认静音（仅记录与练后回放），需手动开启提示音或语音，避免试点阶段误报干扰
/// - 实现 AVSpeechSynthesizerDelegate.didStart 记录真实起播时间戳，支持耳机起播延迟实测
final class CoachVoiceSynthesizer: NSObject, AVSpeechSynthesizerDelegate {

    private let synthesizer = AVSpeechSynthesizer()
    private var audioSessionConfigured = false
    private var pendingStartCallback: ((Double) -> Void)?

    var audioMode: CoachAudioMode = .muted
    var preferredVoiceIdentifier: String? = nil

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    static func availableChineseVoices() -> [VoiceOption] {
        let all = AVSpeechSynthesisVoice.speechVoices().filter {
            let lang = $0.language.lowercased()
            return lang.hasPrefix("zh-cn") || lang.hasPrefix("zh-hans") || lang.hasPrefix("zh-tw") || lang.hasPrefix("zh-hk")
        }

        let preferredNames = ["siri", "yushu", "limu", "yu-shu", "li-mu", "tingting", "sinji"]

        let ranked = all.sorted { a, b in
            let aMain = a.language.lowercased().hasPrefix("zh-cn") || a.language.lowercased().hasPrefix("zh-hans") ? 1 : 0
            let bMain = b.language.lowercased().hasPrefix("zh-cn") || b.language.lowercased().hasPrefix("zh-hans") ? 1 : 0
            if aMain != bMain { return aMain > bMain }
            if a.quality.rawValue != b.quality.rawValue { return a.quality.rawValue > b.quality.rawValue }
            let aPref = preferredNames.contains { a.name.lowercased().contains($0) || a.identifier.lowercased().contains($0) } ? 1 : 0
            let bPref = preferredNames.contains { b.name.lowercased().contains($0) || b.identifier.lowercased().contains($0) } ? 1 : 0
            if aPref != bPref { return aPref > bPref }
            return a.name < b.name
        }

        return ranked.map { v in
            let (label, rank): (String, Int) = {
                switch v.quality {
                case .premium: return ("高质量", 3)
                case .enhanced: return ("增强版", 2)
                default: return ("标准", 1)
                }
            }()
            return VoiceOption(
                id: v.identifier,
                name: v.name,
                language: v.language,
                qualityLabel: label,
                qualityRank: rank
            )
        }
    }

    func activeVoice() -> AVSpeechSynthesisVoice? {
        if let id = preferredVoiceIdentifier, !id.isEmpty,
           let picked = AVSpeechSynthesisVoice(identifier: id) {
            return picked
        }
        if let best = Self.availableChineseVoices().first,
           let v = AVSpeechSynthesisVoice(identifier: best.id) {
            return v
        }
        return AVSpeechSynthesisVoice(language: "zh-CN")
    }

    func activeVoiceSummary() -> (name: String, isHighQuality: Bool) {
        if let v = activeVoice() {
            let isHQ = (v.quality == .enhanced || v.quality == .premium)
            return (v.name, isHQ)
        }
        return ("默认中文", false)
    }

    private func ensureAudioSession() {
        guard !audioSessionConfigured else { return }
        try? AVAudioSession.sharedInstance().setCategory(
            .playback,
            mode: .spokenAudio,
            options: [.mixWithOthers, .duckOthers]
        )
        try? AVAudioSession.sharedInstance().setActive(true, options: [])
        audioSessionConfigured = true
    }

    @discardableResult
    func speak(
        _ text: String,
        interrupt: Bool = true,
        forceVoice: Bool = false,
        onDidStart: ((Double) -> Void)? = nil
    ) -> Bool {
        guard forceVoice || audioMode == .voiceAndTone else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        ensureAudioSession()
        if interrupt && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        pendingStartCallback = onDidStart
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = activeVoice()
        utterance.rate = 0.47
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.04
        utterance.postUtteranceDelay = 0.05
        utterance.volume = 1.0
        synthesizer.speak(utterance)
        return true
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let now = CFAbsoluteTimeGetCurrent()
        let cb = pendingStartCallback
        pendingStartCallback = nil
        if let cb {
            DispatchQueue.main.async { cb(now) }
        }
    }

    /// 真机延迟测试音（用于 3 人试点实测触球/触发到蓝牙耳机起播耗时）
    func playLatencyTestBeep() -> Double {
        ensureAudioSession()
        let ts = CFAbsoluteTimeGetCurrent()
        AudioServicesPlaySystemSound(1057)
        return ts
    }

    func playGoodTone() {
        guard audioMode != .muted else { return }
        ensureAudioSession()
        AudioServicesPlaySystemSound(1057)
    }

    func playFixTone() {
        guard audioMode != .muted else { return }
        ensureAudioSession()
        AudioServicesPlaySystemSound(1053)
    }

    func playCountdownTick() {
        guard audioMode != .muted else { return }
        ensureAudioSession()
        AudioServicesPlaySystemSound(1104)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
