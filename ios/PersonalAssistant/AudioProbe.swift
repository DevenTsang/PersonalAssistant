import Foundation
import AVFoundation

final class AudioProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var running = false
    private var tapCount = 0
    private var lastLevelLog = Date.distantPast
    private let toneFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    init(log: ProbeLog) {
        self.log = log
    }

    func start() -> Bool {
        guard !running else {
            log.log("AEC: already running")
            return true
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            log.log("AEC: session error \(error.localizedDescription)")
            return false
        }
        let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.log("AEC: route outputs=\(outputs)")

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
        tapCount = 0
        lastLevelLog = Date.distantPast
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            if self.tapCount == 0 {
                self.log.log("AEC: tap first buffer frames=\(buffer.frameLength) fmt=\(buffer.format.sampleRate)Hz ch=\(buffer.format.channelCount)")
            }
            self.tapCount += 1
            let now = Date()
            guard now.timeIntervalSince(self.lastLevelLog) >= 0.25 else { return }
            self.lastLevelLog = now
            let db = self.rmsDb(buffer)
            self.log.log(String(format: "AEC: in=%.1f dB playing=%@ taps=%d", db, self.player.isPlaying ? "Y" : "N", self.tapCount))
        }

        engine.prepare()
        do {
            try engine.start()
            running = true
            log.log("AEC: engine started (VPIO running, auto tone in 1.5s)")
            return true
        } catch {
            log.log("AEC: engine start error \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            return false
        }
    }

    func playTone(seconds: Double = 3.0) {
        log.log("AEC: tone requested (running=\(running))")
        guard running else {
            log.log("AEC: not running, start VPIO first")
            return
        }
        let sampleRate = toneFormat.sampleRate
        let frames = AVAudioFrameCount(sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: toneFormat, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frames) {
                channel[i] = 0.3 * sin(2.0 * .pi * 440.0 * Float(i) / Float(sampleRate))
            }
        }
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: { [weak self] in
            self?.log.log("AEC: tone finished")
        })
        player.play()
        log.log("AEC: playing 440Hz tone \(seconds)s, player.isPlaying=\(player.isPlaying)")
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
