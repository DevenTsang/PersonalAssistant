import Foundation
import Speech
import AVFoundation

final class SpeechProbe {
    private let log: ProbeLog
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var running = false

    init(log: ProbeLog) {
        self.log = log
    }

    private func fmt(_ v: Double) -> String {
        String(format: "%.2f", v)
    }

    func check() async {
        log.log("ASR: SpeechTranscriber.isAvailable=\(SpeechTranscriber.isAvailable)")
        let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN"))
        log.log("ASR: supportedLocale(zh-CN)=\(supported?.identifier ?? "nil")")
        let installed = await SpeechTranscriber.installedLocales
        log.log("ASR: installedLocales=\(installed.map { $0.identifier }.joined(separator: ","))")

        guard let locale = supported else { return }
        let t = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        if let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) {
            log.log("ASR: bestAvailableAudioFormat=\(format.sampleRate)Hz ch=\(format.channelCount) \(format.commonFormat.rawValue)")
        } else {
            log.log("ASR: bestAvailableAudioFormat=nil")
        }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
                log.log("ASR: asset install start...")
                try await request.downloadAndInstall()
                log.log("ASR: asset install done")
            } else {
                log.log("ASR: asset already installed")
            }
        } catch {
            log.log("ASR: asset error \(error.localizedDescription)")
        }
    }

    func start() async {
        guard !running else {
            log.log("ASR: already running")
            return
        }
        guard SpeechTranscriber.isAvailable else {
            log.log("ASR: not available on this device")
            return
        }
        let micGranted = await requestMicPermission()
        guard micGranted else {
            log.log("ASR: microphone permission denied")
            return
        }
        await requestSpeechPermission()
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) else {
            log.log("ASR: zh-CN unsupported")
            return
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                log.log("ASR: installing asset...")
                try await request.downloadAndInstall()
                log.log("ASR: asset installed")
            }
        } catch {
            log.log("ASR: asset error \(error.localizedDescription)")
            return
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            log.log("ASR: no compatible audio format")
            return
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        } catch {
            log.log("ASR: AVAudioSession error \(error.localizedDescription)")
            return
        }

        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: micFormat, to: target) else {
            log.log("ASR: converter nil, mic=\(micFormat) target=\(target)")
            return
        }
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.converter = converter
        self.targetFormat = target

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.inputContinuation = continuation
        let t0 = Date()
        self.resultsTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await result in transcriber.results {
                    let piece = String(result.text.characters)
                    let elapsed = self.fmt(Date().timeIntervalSince(t0))
                    if result.isFinal {
                        self.log.log("ASR: FINAL(\(elapsed)s) \(piece)")
                    } else {
                        self.log.log("ASR: volatile(\(elapsed)s) \(piece)")
                    }
                }
            } catch {
                self.log.log("ASR: results error \(error.localizedDescription)")
            }
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter, let target = self.targetFormat else { return }
            if let converted = self.convert(buffer, using: converter, to: target) {
                self.inputContinuation?.yield(AnalyzerInput(buffer: converted))
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            log.log("ASR: engine start error \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            return
        }
        do {
            try await analyzer.start(inputSequence: stream)
            running = true
            log.log("ASR: started mic=\(micFormat.sampleRate)Hz ch=\(micFormat.channelCount) target=\(target.sampleRate)Hz ch=\(target.channelCount)")
        } catch {
            log.log("ASR: analyzer start error \(error.localizedDescription)")
            engine.stop()
            input.removeTap(onBus: 0)
        }
    }

    func stop() async {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        inputContinuation?.finish()
        inputContinuation = nil
        if let analyzer {
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                log.log("ASR: finalize error \(error.localizedDescription)")
            }
        }
        resultsTask?.cancel()
        resultsTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("ASR: stopped")
    }

    private func convert(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        var supplied = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        converter.convert(to: out, error: &error, withInputFrom: inputBlock)
        if let error {
            log.log("ASR: convert error \(error.localizedDescription)")
            return nil
        }
        return out
    }

    private func requestMicPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func requestSpeechPermission() async {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { _ in
                continuation.resume()
            }
        }
    }
}
