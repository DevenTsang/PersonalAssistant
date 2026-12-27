import Foundation
import AVFoundation

final class AudioProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var running = false
    private var tapCount = 0
    private var lastLevelLog = Date.distantPast
    private var configObserver: NSObjectProtocol?
    private var restarting = false
    private var restartAttempts = 0
    private var playerAttached = false
    private var toneActive = false
    private let toneFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!

    init(log: ProbeLog) {
        self.log = log
    }

    func start() -> Bool {
        guard !running else {
            log.log("AEC: already running")
            return true
        }
        restartAttempts = 0
        restarting = false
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

        if let old = configObserver {
            NotificationCenter.default.removeObserver(old)
        }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.log.log("AEC: configuration change #\(self.restartAttempts + 1) (running=\(self.running), engine.isRunning=\(self.engine.isRunning))")
            self.handleConfigurationChange()
        }

        let input = engine.inputNode
        do {
            try input.setVoiceProcessingEnabled(true)
            log.log("AEC: setVoiceProcessingEnabled ok, isVoiceProcessingEnabled=\(input.isVoiceProcessingEnabled)")
        } catch {
            log.log("AEC: setVoiceProcessingEnabled error \(error.localizedDescription)")
        }
        if !playerAttached {
            engine.attach(player)
            playerAttached = true
        }
        configureGraph(logPrefix: "initial")
        running = true
        do {
            try engine.start()
            log.log("AEC: engine started (VPIO running, auto tone in 1.5s), engine.isRunning=\(engine.isRunning)")
            return true
        } catch {
            running = false
            log.log("AEC: engine start error \(error.localizedDescription)")
            return false
        }
    }

    private func configureGraph(logPrefix: String) {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: toneFormat)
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
            self.log.log(String(format: "AEC: in=%.1f dB playing=%@ taps=%d", db, self.toneActive ? "Y" : "N", self.tapCount))
        }
        log.log("AEC: \(logPrefix) graph input=\(inputFormat.sampleRate)Hz/\(inputFormat.channelCount)ch tone=\(toneFormat.sampleRate)Hz/\(toneFormat.channelCount)ch")
    }

    private func handleConfigurationChange() {
        guard running, !restarting else { return }
        restarting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.restartAfterConfigurationChange()
        }
    }

    private func restartAfterConfigurationChange() {
        defer { restarting = false }
        guard running else { return }
        restartAttempts += 1
        if restartAttempts > 5 {
            log.log("AEC: too many configuration changes (\(restartAttempts)), giving up")
            return
        }
        if engine.isRunning {
            engine.stop()
        }
        configureGraph(logPrefix: "restart#\(restartAttempts)")
        engine.prepare()
        do {
            try engine.start()
            log.log("AEC: engine restarted after config change, engine.isRunning=\(engine.isRunning)")
        } catch {
            log.log("AEC: engine restart error \(error.localizedDescription)")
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
        let playerOut = player.outputFormat(forBus: 0)
        let mixerOut = engine.mainMixerNode.outputFormat(forBus: 0)
        log.log("AEC: pre-play engine.isRunning=\(engine.isRunning) playerOut=\(playerOut.sampleRate)Hz/\(playerOut.channelCount)ch mixerOut=\(mixerOut.sampleRate)Hz/\(mixerOut.channelCount)ch")
        if !engine.isRunning {
            log.log("AEC: engine not running at play time, restarting before play")
            restartAfterConfigurationChange()
        }
        player.volume = 1.0
        engine.mainMixerNode.outputVolume = 1.0
        player.stop()
        toneActive = true
        let t0 = Date()
        var loggedFinish = false
        let finish: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                guard let self, !loggedFinish else { return }
                loggedFinish = true
                self.toneActive = false
                self.player.stop()
                self.log.log(String(format: "AEC: tone finished after %.2fs", Date().timeIntervalSince(t0)))
            }
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: finish)
        player.play()
        log.log("AEC: playing 440Hz tone \(seconds)s, player.isPlaying=\(player.isPlaying)")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.3) { [weak self] in
            guard let self else { return }
            if self.toneActive {
                self.log.log("AEC: auto-stopping tone (timeout)")
                finish()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.log.log("AEC: +0.5s toneActive=\(self.toneActive) engine.isRunning=\(self.engine.isRunning)")
        }
    }

    func stop() {
        guard running else { return }
        running = false
        toneActive = false
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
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
