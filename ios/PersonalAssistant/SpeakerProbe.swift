import Foundation
import AVFoundation
import SherpaOnnx

final class SpeakerProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private var extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var recording = false
    private var collected: [Float] = []
    private var ownerEmbedding: [Float]?

    init(log: ProbeLog) {
        self.log = log
    }

    private func loadExtractor() -> Bool {
        if extractor != nil { return true }
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Resources/models/campplus") else {
            log.log("SPK: bundle Resources/models/campplus missing")
            return false
        }
        let modelPath = base.appendingPathComponent("campplus_zh_en_advanced.onnx").path
        guard FileManager.default.fileExists(atPath: modelPath) else {
            log.log("SPK: model missing at \(modelPath)")
            return false
        }
        var config = sherpaOnnxSpeakerEmbeddingExtractorConfig(model: modelPath, numThreads: 1)
        extractor = SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: &config)
        log.log("SPK: extractor loaded, dim=\(extractor?.dim ?? 0)")
        return true
    }

    func enroll() async {
        await record(seconds: 3.0, label: "enroll")
    }

    func verify() async {
        await record(seconds: 3.0, label: "verify")
    }

    private func record(seconds: Double, label: String) async {
        guard !recording else { return }
        guard loadExtractor() else { return }
        let granted = await AudioUtil.requestMicPermission()
        guard granted else {
            log.log("SPK: microphone permission denied")
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            log.log("SPK: session error \(error.localizedDescription)")
            return
        }
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: micFormat, to: targetFormat) else {
            log.log("SPK: converter nil")
            return
        }
        self.converter = converter
        collected = []
        recording = true
        let t0 = Date()
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1600, format: micFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter, self.recording else { return }
            if let out = AudioUtil.convert(buffer, using: converter, to: self.targetFormat),
               let data = out.floatChannelData?[0] {
                self.collected.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            recording = false
            log.log("SPK: engine start error \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            return
        }
        log.log("SPK: \(label) recording \(seconds)s ...")
        try? await Task.sleep(for: .seconds(seconds))
        recording = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let samples = collected
        let capturedAt = Date()
        log.log(String(format: "SPK: captured %.2fs in %.2fs, computing embedding...", Double(samples.count) / 16000.0, capturedAt.timeIntervalSince(t0)))
        let embedding = computeEmbedding(samples: samples)
        let elapsedMs = Date().timeIntervalSince(capturedAt) * 1000
        guard !embedding.isEmpty else {
            log.log("SPK: embedding empty")
            return
        }
        let norm = sqrt(embedding.reduce(0) { $0 + $1 * $1 })
        log.log(String(format: "SPK: embedding dim=%d compute=%.1fms norm=%.3f", embedding.count, elapsedMs, norm))
        if label == "enroll" {
            ownerEmbedding = embedding
            log.log("SPK: owner enrolled (embedding kept in memory only)")
        } else if let owner = ownerEmbedding {
            let score = AudioUtil.cosineSimilarity(owner, embedding)
            log.log(String(format: "SPK: similarity vs owner = %.3f", score))
        } else {
            log.log("SPK: no owner enrolled yet, enroll first")
        }
    }

    private func computeEmbedding(samples: [Float]) -> [Float] {
        guard let extractor else { return [] }
        let stream = extractor.createStream()
        stream.acceptWaveform(samples: samples, sampleRate: 16000)
        stream.inputFinished()
        return extractor.compute(stream: stream)
    }
}
