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
        case .muted: return "静音"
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

/// 练习模式语音与提示音播报器（v2.5）：
/// - 自动优先选择 iOS 已下载的 Premium / Enhanced 神经中文语音
/// - 优化语速与停顿，配合 AudioToolbox 清脆提示音降低机械感
/// - 支持「语音+提示音 / 仅提示音 / 静音」三档切换与音色试听
final class CoachVoiceSynthesizer: NSObject {

    private let synthesizer = AVSpeechSynthesizer()
    private var audioSessionConfigured = false

    var audioMode: CoachAudioMode = .voiceAndTone
    var preferredVoiceIdentifier: String? = nil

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

    func speak(_ text: String, interrupt: Bool = true, forceVoice: Bool = false) {
        guard forceVoice || audioMode == .voiceAndTone else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        ensureAudioSession()
        if interrupt && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = activeVoice()
        utterance.rate = 0.47
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = 0.04
        utterance.postUtteranceDelay = 0.05
        utterance.volume = 1.0
        synthesizer.speak(utterance)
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
