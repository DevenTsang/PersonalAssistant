import Foundation
import AVFoundation

// M1.7.3 diagnostic probe: does the on-device zh-CN voice honor SSML <phoneme> / IPA pronunciation?
// Runs on the production synthesis path (AVSpeechSynthesizer.write + 22050 Hz player), triggered once from Settings.
@MainActor
final class TTSProbe {
    private struct CaseSpec {
        enum Kind {
            case plain(String)
            case ssml(String)
            case attributed(String, String)
        }
        let index: Int
        let label: String
        let kind: Kind
    }

    private let log: AppLog
    private let voice: AVSpeechSynthesisVoice?
    private let rate: Float
    private let pitch: Float
    private let synth = AVSpeechSynthesizer()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!

    private var activeIndex = 0
    private var pendingCont: CheckedContinuation<Bool, Never>?
    private var synthComplete = false
    private var bufferSerial = 0
    private var outstanding = 0
    private var caseBuffers = 0
    private var caseScheduled = 0
    private var caseFrames = 0
    private var caseFirstMs: Double = -1
    private var caseStart = Date()

    init(log: AppLog, voice: AVSpeechSynthesisVoice?, rate: Float, pitch: Float) {
        self.log = log
        self.voice = voice
        self.rate = rate
        self.pitch = pitch
    }

    func run(source: String, requested: String, diag: String) async {
        let list = Self.cases()
        let voiceID = voice?.identifier ?? "nil"
        log.log("TTSPROBE: start voice=\(voiceID) lang=\(voice?.language ?? "-") quality=\(voice?.quality.rawValue ?? -1) src=\(source) req=\(requested) rate=\(rate) pitch=\(pitch) cases=\(list.count)")
        log.log("TTSPROBE: diag \(diag)")
        log.log("TTSPROBE: zhVoices=[\(Self.zhVoices())]")

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            log.log("TTSPROBE: session playback active")
        } catch {
            log.log("TTSPROBE: session error \(error.localizedDescription)")
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        engine.prepare()
        do {
            try engine.start()
            player.play()
            log.log("TTSPROBE: engine started running=\(engine.isRunning) out=\(playbackFormat.sampleRate)Hz/\(playbackFormat.channelCount)ch")
        } catch {
            log.log("TTSPROBE: engine start error \(error.localizedDescription)")
        }

        var ok = 0
        var fail = 0
        for c in list {
            let (u, input, parse) = makeUtterance(c)
            guard let u else {
                log.log("TTSPROBE: case=\(c.index) label=\(c.label) parse=FAILED voice=\(voiceID) input=\(input)")
                fail += 1
                continue
            }
            log.log("TTSPROBE: case=\(c.index) label=\(c.label) parse=\(parse) voice=\(voiceID) input=\(input)")
            let success = await renderAndPlay(u, index: c.index)
            if success { ok += 1 } else { fail += 1 }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }

        player.stop()
        engine.stop()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        log.log("TTSPROBE: finished ok=\(ok) fail=\(fail) session released")
    }

    private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            body()
        }
    }

    private static func cases() -> [CaseSpec] {
        let tail = "总说这个方案可以。"
        return [
            CaseSpec(index: 1, label: "plain", kind: .plain("第1条，曾" + tail)),
            CaseSpec(index: 2, label: "homophone", kind: .plain("第2条，增" + tail)),
            CaseSpec(index: 3, label: "ssml-pinyin", kind: .ssml("<speak>第3条，<phoneme alphabet=\"pinyin\" ph=\"zeng1\">曾</phoneme>" + tail + "</speak>")),
            CaseSpec(index: 4, label: "ssml-ipa-tone", kind: .ssml("<speak>第4条，<phoneme alphabet=\"ipa\" ph=\"t͡səŋ˥\">曾</phoneme>" + tail + "</speak>")),
            CaseSpec(index: 5, label: "ssml-ipa", kind: .ssml("<speak>第5条，<phoneme alphabet=\"ipa\" ph=\"tsəŋ\">曾</phoneme>" + tail + "</speak>")),
            CaseSpec(index: 6, label: "attr-ipa", kind: .attributed("第6条，曾" + tail, "tsəŋ")),
        ]
    }

    private func makeUtterance(_ c: CaseSpec) -> (AVSpeechUtterance?, String, String) {
        var u: AVSpeechUtterance?
        var input: String
        var parse = "n/a"
        switch c.kind {
        case .plain(let text):
            u = AVSpeechUtterance(string: text)
            input = text
        case .ssml(let ssml):
            u = AVSpeechUtterance(ssmlRepresentation: ssml)
            parse = u == nil ? "FAILED" : "ok"
            input = ssml
        case .attributed(let text, let ipa):
            let attr = NSMutableAttributedString(string: text)
            let r = (text as NSString).range(of: "曾")
            if r.location != NSNotFound {
                attr.addAttribute(NSAttributedString.Key(rawValue: AVSpeechSynthesisIPANotationAttribute), value: ipa, range: r)
            }
            u = AVSpeechUtterance(attributedString: attr)
            parse = "ok"
            input = text + " [attr 曾=" + ipa + "]"
        }
        if let u {
            if let voice { u.voice = voice }
            u.rate = rate
            u.pitchMultiplier = pitch
            u.volume = 1.0
            u.preUtteranceDelay = 0
            u.postUtteranceDelay = 0
        }
        return (u, input, parse)
    }

    private func renderAndPlay(_ u: AVSpeechUtterance, index: Int) async -> Bool {
        activeIndex = index
        synthComplete = false
        bufferSerial = 0
        outstanding = 0
        caseBuffers = 0
        caseScheduled = 0
        caseFrames = 0
        caseFirstMs = -1
        caseStart = Date()
        let ok: Bool = await withCheckedContinuation { cont in
            pendingCont = cont
            synth.write(u) { [weak self] buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                Task { @MainActor [weak self] in self?.onBuffer(pcm, index: index) }
            }
            after(15) { [weak self] in
                guard let self, self.activeIndex == index, self.pendingCont != nil, !self.synthComplete else { return }
                self.log.log("TTSPROBE: case=\(index) synthesis timeout")
                self.finishCase(index: index, success: false, reason: "synthesis timeout")
            }
        }
        let elapsed = Date().timeIntervalSince(caseStart)
        let dur = Double(caseFrames) / playbackFormat.sampleRate
        log.log("TTSPROBE: case=\(index) done buffers=\(caseBuffers) scheduled=\(caseScheduled) frames=\(caseFrames) dur=\(String(format: "%.2f", dur))s first=\(String(format: "%.0f", caseFirstMs))ms elapsed=\(String(format: "%.2f", elapsed))s ok=\(ok)")
        return ok
    }

    private func onBuffer(_ pcm: AVAudioPCMBuffer, index: Int) {
        guard activeIndex == index, pendingCont != nil else { return }
        bufferSerial += 1
        if pcm.frameLength == 0 {
            // Same end-of-synthesis rule as production: 60 ms quiet after an empty buffer.
            let serial = bufferSerial
            after(0.06) { [weak self] in
                guard let self, self.activeIndex == index, self.pendingCont != nil, !self.synthComplete, self.bufferSerial == serial else { return }
                self.synthComplete = true
                let wait = Double(self.caseFrames) / self.playbackFormat.sampleRate + 8
                self.after(wait) { [weak self] in
                    guard let self, self.activeIndex == index, self.pendingCont != nil else { return }
                    self.log.log("TTSPROBE: case=\(index) playback timeout")
                    self.finishCase(index: index, success: false, reason: "playback timeout")
                }
                self.maybeFinishCase(index: index)
            }
            return
        }
        if caseBuffers == 0 {
            caseFirstMs = Date().timeIntervalSince(caseStart) * 1000
        }
        caseBuffers += 1
        caseFrames += Int(pcm.frameLength)
        guard let out = convert(pcm) else {
            log.log("TTSPROBE: case=\(index) convert failed fmt=\(pcm.format.sampleRate)Hz fmt=\(pcm.format.commonFormat.rawValue) interleaved=\(pcm.format.isInterleaved)")
            return
        }
        if !player.isPlaying { player.play() }
        outstanding += 1
        caseScheduled += 1
        player.scheduleBuffer(out, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPlayed(index: index) }
        }
    }

    private func onPlayed(index: Int) {
        guard activeIndex == index, pendingCont != nil else { return }
        outstanding = max(0, outstanding - 1)
        maybeFinishCase(index: index)
    }

    private func maybeFinishCase(index: Int) {
        guard activeIndex == index, pendingCont != nil, synthComplete, outstanding == 0 else { return }
        let success = caseScheduled > 0 && caseScheduled == caseBuffers
        finishCase(index: index, success: success, reason: success ? "ok" : "no playable buffers")
    }

    private func finishCase(index: Int, success: Bool, reason: String) {
        guard activeIndex == index, let cont = pendingCont else { return }
        pendingCont = nil
        if reason != "ok" {
            log.log("TTSPROBE: case=\(index) finish reason=\(reason)")
        }
        cont.resume(returning: success)
    }

    private func convert(_ pcm: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let n = Int(pcm.frameLength)
        guard n > 0 else { return nil }
        let sameRate = abs(pcm.format.sampleRate - playbackFormat.sampleRate) < 0.5
        if sameRate, pcm.format.channelCount == 1 {
            if pcm.format.commonFormat == .pcmFormatInt16, let src = pcm.int16ChannelData?[0],
               let out = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(n)),
               let dst = out.floatChannelData?[0] {
                out.frameLength = AVAudioFrameCount(n)
                for i in 0..<n { dst[i] = Float(src[i]) / 32768.0 }
                return out
            }
            if pcm.format.commonFormat == .pcmFormatFloat32, let src = pcm.floatChannelData?[0],
               let out = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(n)),
               let dst = out.floatChannelData?[0] {
                out.frameLength = AVAudioFrameCount(n)
                for i in 0..<n { dst[i] = src[i] }
                return out
            }
        }
        guard let conv = AVAudioConverter(from: pcm.format, to: playbackFormat) else { return nil }
        return AudioUtil.convert(pcm, using: conv, to: playbackFormat)
    }

    private static func isChineseLanguage(_ code: String) -> Bool {
        let l = code.lowercased()
        return l.hasPrefix("zh") || l.hasPrefix("cmn") || l.hasPrefix("yue")
    }

    private static func zhVoices() -> String {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { isChineseLanguage($0.language) }
            .map { "\($0.identifier)|\($0.language)|q\($0.quality.rawValue)" }
            .joined(separator: ",")
    }
}
