import Foundation
import AVFoundation

/// 练习模式专用中文语音教练播报器（基于端上 AVSpeechSynthesizer，完全离线）。
final class CoachVoiceSynthesizer: NSObject {

    private let synthesizer = AVSpeechSynthesizer()
    private var audioSessionConfigured = false

    var isMuted: Bool = false

    func speak(_ text: String, interrupt: Bool = true) {
        guard !isMuted, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        if !audioSessionConfigured {
            try? AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .spokenAudio,
                options: [.mixWithOthers, .duckOthers]
            )
            try? AVAudioSession.sharedInstance().setActive(true, options: [])
            audioSessionConfigured = true
        }

        if interrupt && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.52
        utterance.pitchMultiplier = 1.02
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
