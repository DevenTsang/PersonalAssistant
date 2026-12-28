import Foundation
import AVFoundation
import SherpaOnnx

final class KWSProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private var spotter: SherpaOnnxKeywordSpotterWrapper?
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var running = false
    private var restarting = false
    private var restartAttempts = 0
    private var configObserver: NSObjectProtocol?
    private var tapCount = 0
    private var fedSamples = 0
    private var detections = 0

    init(log: ProbeLog) {
        self.log = log
    }

    private func modelPath(_ name: String) -> String? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models/kws") else { return nil }
        let path = base.appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    func start() async -> Bool {
        guard !running else { return true }
        guard let encoder = modelPath("encoder.int8.onnx"),
              let decoder = modelPath("decoder.onnx"),
              let joiner = modelPath("joiner.int8.onnx"),
              let tokens = modelPath("tokens.txt"),
              let keywords = modelPath("keywords.txt") else {
            log.log("KWS: model files missing in bundle Models/kws")
            return false
        }
        let granted = await AudioUtil.requestMicPermission()
        guard granted else {
            log.log("KWS: microphone permission denied")
            return false
        }
        let transducer = sherpaOnnxOnlineTransducerModelConfig(encoder: encoder, decoder: decoder, joiner: joiner)
        let modelConfig = sherpaOnnxOnlineModelConfig(tokens: tokens, transducer: transducer, numThreads: 1)
        let featConfig = sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80)
        var config = sherpaOnnxKeywordSpotterConfig(
            featConfig: featConfig,
            modelConfig: modelConfig,
            keywordsFile: keywords,
            maxActivePaths: 4,
            numTrailingBlanks: 1,
            keywordsScore: 1.0,
            keywordsThreshold: 0.25
        )
        spotter = SherpaOnnxKeywordSpotterWrapper(config: &config)

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            log.log("KWS: session error \(error.localizedDescription)")
            return false
        }
        let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.log("KWS: route outputs=\(outputs)")

        if let old = configObserver {
            NotificationCenter.default.removeObserver(old)
        }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.log.log("KWS: configuration change (running=\(self.running), engine.isRunning=\(self.engine.isRunning))")
            self.handleConfigurationChange()
        }

        restartAttempts = 0
        restarting = false
        fedSamples = 0
        detections = 0
        running = true
        guard configureTapAndStart(prefix: "started") else {
            running = false
            removeObserver()
            return false
        }
        return true
    }

    private func configureTapAndStart(prefix: String) -> Bool {
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: micFormat, to: targetFormat) else {
            log.log("KWS: converter nil (mic=\(micFormat.sampleRate)Hz/\(micFormat.channelCount)ch)")
            return false
        }
        self.converter = converter
        tapCount = 0
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1600, format: micFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter else { return }
            if self.tapCount == 0 {
                self.log.log("KWS: tap first buffer frames=\(buffer.frameLength) fmt=\(buffer.format.sampleRate)Hz/\(buffer.format.channelCount)ch")
            }
            self.tapCount += 1
            if let out = AudioUtil.convert(buffer, using: converter, to: self.targetFormat) {
                self.feed(out)
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            log.log("KWS: engine start error \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            return false
        }
        log.log("KWS: \(prefix) mic=\(micFormat.sampleRate)Hz/\(micFormat.channelCount)ch -> 16000Hz/1ch, keyword=你好小助手")
        return true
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
            log.log("KWS: too many configuration changes (\(restartAttempts)), giving up")
            return
        }
        if engine.isRunning {
            engine.stop()
        }
        if configureTapAndStart(prefix: "restart#\(restartAttempts)") {
            log.log("KWS: engine restarted, engine.isRunning=\(engine.isRunning)")
        }
    }

    private func feed(_ buffer: AVAudioPCMBuffer) {
        guard let spotter, let data = buffer.floatChannelData?[0] else { return }
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        fedSamples += samples.count
        spotter.acceptWaveform(samples: samples)
        while spotter.isReady() {
            spotter.decode()
            let keyword = spotter.getResult().keyword
            if !keyword.isEmpty {
                detections += 1
                let seconds = Double(fedSamples) / 16000.0
                log.log("KWS: DETECTED \"\(keyword)\" at \(String(format: "%.1f", seconds))s (count=\(detections))")
                spotter.reset()
            }
        }
    }

    private func removeObserver() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
    }

    func stop() {
        guard running else { return }
        running = false
        let wasRunning = engine.isRunning
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        removeObserver()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("KWS: stopped (fed=\(String(format: "%.1f", Double(fedSamples) / 16000.0))s, detections=\(detections), taps=\(tapCount), engineWasRunning=\(wasRunning))")
    }
}
