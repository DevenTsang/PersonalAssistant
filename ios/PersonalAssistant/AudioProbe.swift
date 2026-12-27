import Foundation
import AVFoundation

final class AudioProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var running = false
    private var lastLevelLog = Date.distantPast
    private let toneFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    init(log: ProbeLog) {
        self.log = log
    }

    func start() {
        guard !running else {
            log.log("AEC: already running")
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            log.log("AEC: session error \(error.localizedDescription)")
            return
        }

        let input = engine.inputNode
        do {
            try input.setVoiceProcessingEnabled(true)
            log.log("AEC: setVoiceProcessingEnabled ok, isVoiceProcessingEnabled=\(input.isVoiceProcessingEnabled)")
        } catch {
            log.log("AEC: setVoiceProcessingEnabled error \(error.localizedDescription)")
        }
        let inputFormat = input.outputFormat(forBus: 0)
        log.log("AEC: input format=\(inputFormat.sampleRate)Hz ch=\(inputFormat.channelCount)")

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: toneFormat)

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastLevelLog) >= 0.25 else { return }
            self.lastLevelLog = now
            let db = self.rmsDb(buffer)
            self.log.log(String(format: "AEC: in=%.1f dB playing=%@", db, self.player.isPlaying ? "Y" : "N"))
        }

        engine.prepare()
        do {
            try engine.start()
            running = true
            log.log("AEC: engine started")
        } catch {
            log.log("AEC: engine start error \(error.localizedDescription)")
            input.removeTap(onBus: 0)
        }
    }

    func playTone(seconds: Double = 2.0) {
        guard running else {
            log.log("AEC: not running")
            return
        }
        let sampleRate = toneFormat.sampleRate
        let frames = AVAudioFrameCount(sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: toneFormat, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) {
                channel[i] = 0.2 * sin(2.0 * .pi * 440.0 * Float(i) / Float(sampleRate))
            }
        }
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        player.play()
        log.log("AEC: playing 440Hz tone \(seconds)s")
    }

    func stop() {
        guard running else { return }
        running = false
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("AEC: stopped")
    }

    private func rmsDb(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return -120 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n {
            let v = data[i]
            sum += v * v
        }
        let rms = sqrt(sum / Float(n))
        return 20.0 * log10(Double(max(rms, 1e-6)))
    }
}
