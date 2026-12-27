import Foundation
import AVFoundation

final class TTSProbe {
    private let log: ProbeLog
    private let speakSynth = AVSpeechSynthesizer()
    private let writeSynth = AVSpeechSynthesizer()

    init(log: ProbeLog) {
        self.log = log
    }

    private func qualityName(_ quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: return "premium"
        case .enhanced: return "enhanced"
        default: return "default"
        }
    }

    private func bestZhVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        return voices.first(where: { $0.language == "zh-CN" && $0.quality == .premium })
            ?? voices.first(where: { $0.language == "zh-CN" && $0.quality == .enhanced })
            ?? voices.first(where: { $0.language == "zh-CN" })
            ?? voices.first(where: { $0.language.hasPrefix("zh") })
    }

    func listVoices() {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("zh") }
            .sorted { ($0.language, $0.identifier) < ($1.language, $1.identifier) }
        log.log("TTS: zh voices=\(voices.count)")
        for voice in voices {
            log.log("TTS: \(voice.language) [\(qualityName(voice.quality))] \(voice.identifier) \(voice.name)")
        }
        if let best = bestZhVoice() {
            log.log("TTS: selected=\(best.identifier) [\(qualityName(best.quality))]")
        } else {
            log.log("TTS: no zh voice found")
        }
    }

    func speakTest(text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.language = "zh-CN"
        if let voice = bestZhVoice() {
            utterance.voice = voice
            log.log("TTS: speak with \(voice.identifier) [\(qualityName(voice.quality))]")
        } else {
            log.log("TTS: speak with language=zh-CN (no explicit voice)")
        }
        speakSynth.stopSpeaking(at: .immediate)
        speakSynth.speak(utterance)
    }

    func writeTest(text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.language = "zh-CN"
        if let voice = bestZhVoice() {
            utterance.voice = voice
        }
        let t0 = Date()
        var firstAt: Date?
        var bufferCount = 0
        var totalFrames: AVAudioFrameCount = 0
        var formatDesc = ""
        var finished = false
        log.log("TTS: write start, text=\(text.prefix(20))")
        writeSynth.write(utterance) { [weak self] buffer in
            guard let self, let pcm = buffer as? AVAudioPCMBuffer else { return }
            if firstAt == nil {
                firstAt = Date()
                formatDesc = "\(pcm.format.sampleRate)Hz ch=\(pcm.format.channelCount) fmt=\(pcm.format.commonFormat.rawValue) interleaved=\(pcm.format.isInterleaved)"
                self.log.log("TTS: write first buffer at \(String(format: "%.3f", Date().timeIntervalSince(t0)))s \(formatDesc)")
            }
            bufferCount += 1
            totalFrames += pcm.frameLength
            if pcm.frameLength == 0 && !finished {
                finished = true
                self.log.log("TTS: write done buffers=\(bufferCount) frames=\(totalFrames) total=\(String(format: "%.3f", Date().timeIntervalSince(t0)))s \(formatDesc)")
            }
        }
    }
}
