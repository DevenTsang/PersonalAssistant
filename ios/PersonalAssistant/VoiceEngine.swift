import Foundation
import AVFoundation
import CoreMedia
import Speech
import SherpaOnnx

/// Formal foreground voice engine on one VPIO-enabled AVAudioEngine:
/// VAD endpoint -> SpeechAnalyzer final -> CAM++ owner gate -> /run_sse -> TTS on same engine -> barge-in.
final class VoiceEngine {
    enum LoopState: String {
        case stopped, idle, listening, finalizing, thinking, speaking, enrolling, suspended
    }

    private struct Config {
        var baseURL = ""
        var cookie = ""
        var userId = ""
    }

    private let log: AppLog
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackEngine = AVAudioEngine()
    private let playbackPlayer = AVAudioPlayerNode()
    private let synth = AVSpeechSynthesizer()
    private let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    // 22050 mono float32: mixer handles 22050->hardware(48k) continuously; per-buffer resampling caused clicks/noise.
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!
    private let audioQueue = DispatchQueue(label: "pa.voice.audioQueue")
    private let ttsQueue = DispatchQueue(label: "pa.voice.ttsQueue")
    private let bargeQueue = DispatchQueue(label: "pa.voice.bargeQueue")
    private let lock = NSLock()
    private let asrLock = NSLock()
    private let spkLock = NSLock()

    // guarded by lock
    private var state: LoopState = .stopped
    private var config = Config()
    private var sessionId = ""
    private var running = false
    private var chatTask: Task<Void, Never>?
    private var chatInFlight = false
    private var backgroundContinuation = false
    private var backgroundTurnCompleted = false
    private var ownerTemplates: [[Float]]?
    private var voiceprintDisabled = false
    private var sessionEnsured = false
    private var activeTTSGen = 0
    private var ttsGenCounter = 0
    private var audioSuspended = false
    private var playbackOnly = false
    private var lastTapAt = Date()
    private var zeroAudioSeconds: Double = 0
    private var preferBuiltInMic = false
    private var btInputActive = false

    // UI callbacks (invoked on main)
    var onState: ((String) -> Void)?
    var onText: ((String) -> Void)?
    var onUserText: ((String) -> Void)?
    var onSessionId: ((String) -> Void)?
    var onPartial: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onTurnFinished: (() -> Void)?

    // main-thread engine lifecycle
    private var configObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var playerAttached = false
    private var playbackPlayerAttached = false
    private var tapInstalled = false
    private var restarting = false
    private var restartAttempts = 0
    private var ttsWarmed = false
    private var watchdogTimer: Timer?
    private var startError: String?
    private var interruptionRecoveryWork: DispatchWorkItem?
    private let interruptionRecoveryDelays: [TimeInterval] = [1.0, 2.0, 4.0, 8.0]

    var lastStartError: String? {
        lock.lock(); defer { lock.unlock() }
        return startError
    }

    private func setStartError(_ message: String?) {
        lock.lock(); startError = message; lock.unlock()
    }

    // audioQueue-confined
    private var converter: AVAudioConverter?
    private var converterSrcRate: Double = 0
    private var agcGain: Float = 1.0
    private var lastAgcLogAt = Date.distantPast
    private var vad: SherpaOnnxVoiceActivityDetectorWrapper?
    private var sampleClock = 0
    private var turnStartSample = 0
    private var lastVadDetected = false
    private var speakingStart = Date.distantPast
    private var lastBargeLog = Date.distantPast
    private var lastLevelAt = Date.distantPast
    private var bargeSpeechMs = 0
    private var speakingNoiseFloorDb: Double?
    private var speakingRing: [Float] = []
    private var bargeConfirming = false
    private var bargeAwaitingResult = false
    private var bargeCandidate: [Float] = []
    private var bargeVerifySamples: [Float] = []
    private var bargeExtendUsed = false
    private var bargeTriggerAt = Date.distantPast
    private var bargeConfirmSilenceMs = 0
    private var bargeCooldownUntil = Date.distantPast
    private var bargeToken = 0
    private var pendingBargeSamples: [Float] = []
    private var enrollBuffer: [Float] = []
    private var enrollSpeechSeen = false
    private var enrollLastSpeechAt = Date.distantPast
    private var enrollSilenceDone = false
    private var asrFedChunks = 0
    private let bargeInStartGate: TimeInterval = 0.4
    private let bargeInSustainedMs = 300
    private let bargeEnergyMarginDb: Double = 12.0
    private let bargeRingSeconds: Double = 0.4
    // M1.7.11: verify on post-trigger audio only (1.0s, gray-zone extend to 1.8s); prefill stays for ASR refeed only.
    private let bargeVerifyTargetSamples = 16000
    private let bargeVerifyExtendSamples = 28800
    private let bargeConfirmMinVerifySamples = 6400
    private let bargeConfirmMaxWait: TimeInterval = 1.6
    private let bargeVerifyExtendMaxWait: TimeInterval = 3.0
    private let bargeSilenceAbortMs = 400
    private let bargeRejectCooldown: TimeInterval = 1.5
    private let bargeOwnerThreshold: Float = 0.55
    private let bargeGrayZoneLow: Float = 0.42
    private let spkThreshold: Float = 0.55
    private let spkAdaptThreshold: Float = 0.60
    private let spkWindowSamples = 22400
    private let spkWindowHop = 6400
    private let spkMaxWindows = 5

    // ASR (asrLock guarded arrays; analyzer objects main/start-stop)
    private var analyzer: SpeechAnalyzer?
    private var asrFormat: AVAudioFormat?
    private var asrConverter: AVAudioConverter?
    private var asrContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var asrTask: Task<Void, Never>?
    private var asrFinalParts: [String] = []
    private var asrVolatile = ""
    private var turnFinalBaseline = 0

    // CAM++
    private var extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?

    // ttsQueue-confined
    private var ttsChunks: [String] = []
    private var ttsIndex = 0
    private var ttsOutstanding = 0
    private var ttsSynthDoneAll = true
    private var ttsStreamEnded = true
    private var ttsBufferSerial = 0
    private var ttsPaused = false
    private var ttsPauseToken = 0
    private var lastLoggedVoiceID: String?
    private var sysDiagLogged = false
    private let ttsRate: Float = 0.48
    private let ttsPitch: Float = 0.96

    init(log: AppLog) {
        self.log = log
        TTSPronunciation.shared.log = log
    }

    // MARK: - guarded helpers

    private func getState() -> LoopState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func setRunning(_ value: Bool) {
        lock.lock(); running = value; lock.unlock()
    }

    private func getConfig() -> Config {
        lock.lock(); defer { lock.unlock() }
        return config
    }

    private func getSessionId() -> String {
        lock.lock(); defer { lock.unlock() }
        return sessionId
    }

    private func setSessionId(_ sid: String) {
        lock.lock(); sessionId = sid; lock.unlock()
    }

    private func isSessionEnsured() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionEnsured
    }

    private func setSessionEnsured(_ value: Bool) {
        lock.lock(); sessionEnsured = value; lock.unlock()
    }

    private func getOwnerTemplates() -> [[Float]]? {
        lock.lock(); defer { lock.unlock() }
        return ownerTemplates
    }

    private func isVoiceprintDisabled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return voiceprintDisabled
    }

    func setVoiceprintEnabled(_ enabled: Bool) {
        let disabled = !enabled
        lock.lock()
        let changed = voiceprintDisabled != disabled
        voiceprintDisabled = disabled
        lock.unlock()
        guard changed else { return }
        log.log("LOOP: voiceprint recognition -> \(enabled ? "enabled" : "disabled")")
        guard isRunning(), !isAudioSuspended() else { return }
        let st = getState()
        if st == .idle || st == .listening {
            resumeListeningOrStandby(reason: "voiceprint enabled=\(enabled)")
        }
    }

    private func getActiveTTSGen() -> Int {
        lock.lock(); defer { lock.unlock() }
        return activeTTSGen
    }

    private func setActiveTTSGen(_ value: Int) {
        lock.lock(); activeTTSGen = value; lock.unlock()
    }

    private func nextTTSGen() -> Int {
        lock.lock(); defer { lock.unlock() }
        ttsGenCounter += 1
        activeTTSGen = ttsGenCounter
        return ttsGenCounter
    }

    private func setChatTask(_ task: Task<Void, Never>?) {
        lock.lock(); chatTask = task; lock.unlock()
    }

    private func isAudioSuspended() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return audioSuspended
    }

    private func setAudioSuspended(_ value: Bool) {
        lock.lock(); audioSuspended = value; lock.unlock()
    }

    private func isPlaybackOnly() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return playbackOnly
    }

    private func setPlaybackOnly(_ value: Bool) {
        lock.lock(); playbackOnly = value; lock.unlock()
    }

    private func isBTInputActive() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return btInputActive
    }

    private func setBTInputActive(_ value: Bool) {
        lock.lock(); btInputActive = value; lock.unlock()
    }

    private func isPreferBuiltInMic() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return preferBuiltInMic
    }

    func setPreferBuiltInMic(_ enabled: Bool) {
        lock.lock()
        let changed = preferBuiltInMic != enabled
        preferBuiltInMic = enabled
        lock.unlock()
        guard changed else { return }
        log.log("LOOP: prefer phone mic -> \(enabled)")
        guard isRunning(), !isAudioSuspended() else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning(), !self.isAudioSuspended() else { return }
            let session = AVAudioSession.sharedInstance()
            do {
                try self.configureSessionCategory(session)
            } catch {
                self.log.log("LOOP: prefer phone mic session error \(error.localizedDescription)")
                return
            }
            self.applyPreferredInput()
            self.refreshBTInputActive()
            self.scheduleEngineRestart(reason: "prefer phone mic \(enabled)")
        }
    }

    func hasInFlightTurn() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return chatInFlight
    }

    func isSuspended() -> Bool {
        getState() == .suspended
    }

    private func isBackgroundContinuation() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return backgroundContinuation
    }

    func consumeBackgroundTurnCompleted() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let done = backgroundTurnCompleted
        backgroundTurnCompleted = false
        return done
    }

    private func cancelChat() {
        lock.lock()
        let task = chatTask
        chatTask = nil
        chatInFlight = false
        backgroundContinuation = false
        backgroundTurnCompleted = false
        lock.unlock()
        task?.cancel()
    }

    private func finishChatTurn() {
        lock.lock()
        chatInFlight = false
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onTurnFinished?() }
    }

    private func transition(to new: LoopState, reason: String) {
        lock.lock()
        let old = state
        if old == new { lock.unlock(); return }
        state = new
        lock.unlock()
        log.log("LOOP: \(old.rawValue) -> \(new.rawValue) (\(reason))")
        DispatchQueue.main.async { [weak self] in self?.onState?(new.rawValue) }
        audioQueue.async { [weak self] in self?.onStateChangedOnAudioQueue(new: new) }
    }

    private func onStateChangedOnAudioQueue(new: LoopState) {
        switch new {
        case .listening:
            let pending = pendingBargeSamples
            clearBargeState()
            resetVAD()
            turnStartSample = sampleClock - pending.count
            asrFedChunks = 0
            asrLock.lock()
            asrVolatile = ""
            turnFinalBaseline = asrFinalParts.count
            let baseline = turnFinalBaseline
            asrLock.unlock()
            log.log("LOOP: listening turnStartSample=\(turnStartSample) asrBaseline=\(baseline)")
            if !pending.isEmpty {
                log.log(String(format: "BARGE: refeed %.2fs candidate into ASR/VAD", Double(pending.count) / 16000.0))
                feedASR(pending, startIndex: turnStartSample)
                feedVADListening(pending)
            }
        case .idle:
            clearBargeState()
            resetVAD()
        case .speaking:
            clearBargeState()
            resetVAD()
            speakingStart = Date()
            lastBargeLog = Date.distantPast
            speakingNoiseFloorDb = nil
            speakingRing = []
        case .stopped, .enrolling, .finalizing, .thinking, .suspended:
            clearBargeState()
            resetVAD()
        }
    }

    private func clearBargeState() {
        bargeConfirming = false
        bargeAwaitingResult = false
        bargeExtendUsed = false
        bargeCandidate = []
        bargeVerifySamples = []
        bargeConfirmSilenceMs = 0
        bargeSpeechMs = 0
        speakingRing = []
        pendingBargeSamples = []
        bargeToken += 1
    }

    private func resetVAD() {
        vad?.reset()
        lastVadDetected = false
    }

    // MARK: - audio lifecycle / owner embedding

    private func stopEngineForSuspension() {
        removeTapIfInstalled()
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        engine.stop()
    }

    func updateOwnerTemplates(_ templates: [[Float]]?) {
        lock.lock(); ownerTemplates = templates; lock.unlock()
        if isRunning() && !isAudioSuspended() {
            resumeListeningOrStandby(reason: templates == nil ? "owner cleared" : "owner updated")
        }
    }

    @discardableResult
    func replaySpeech(from markdown: String) -> Bool {
        let running = isRunning()
        let st = getState()
        if running {
            guard !isAudioSuspended() else {
                log.log("REPLAY: engine suspended")
                return false
            }
            guard st == .listening || st == .idle || st == .thinking || st == .speaking else {
                log.log("REPLAY: blocked state=\(st.rawValue)")
                return false
            }
        } else {
            guard st == .stopped else {
                log.log("REPLAY: blocked stopped-state=\(st.rawValue)")
                return false
            }
        }
        var router = SpeechChannelRouter()
        let chunks = router.feed(markdown) + router.finish()
        guard !chunks.isEmpty else {
            log.log("REPLAY: no speakable text")
            return false
        }
        if !running {
            guard startPlaybackOnlySession() else {
                log.log("REPLAY: playback-only start failed")
                return false
            }
        }
        if running {
            cancelChat()
        }
        stopSpeech()
        if !running {
            setPlaybackOnly(true)
        }
        let gen = beginStreamingSpeech(first: chunks[0])
        for chunk in chunks.dropFirst() {
            appendSpeechChunk(chunk, gen: gen)
        }
        endSpeechStream(gen: gen)
        log.log("REPLAY: start chunks=\(chunks.count) playbackOnly=\(!running)")
        return true
    }

    private func startPlaybackOnlySession() -> Bool {
        if isPlaybackOnly(), playbackEngine.isRunning {
            return true
        }
        let session = AVAudioSession.sharedInstance()
        do {
            // Same session/VPIO policy as listening so replay loudness/timbre matches live playback.
            try configureSessionCategory(session)
        } catch {
            log.log("REPLAY: playback session error \(error.localizedDescription)")
            return false
        }
        let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.log("REPLAY: playback session route=\(outputs)")
        if !playbackPlayerAttached {
            playbackEngine.attach(playbackPlayer)
            playbackEngine.connect(playbackPlayer, to: playbackEngine.mainMixerNode, format: playbackFormat)
            playbackPlayerAttached = true
        }
        configureVoiceProcessing(playbackEngine.inputNode, enabled: shouldUseVPIO(session.currentRoute), label: "REPLAY: ")
        playbackEngine.prepare()
        do {
            try playbackEngine.start()
        } catch {
            log.log("REPLAY: playback engine start error \(error.localizedDescription)")
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        setAudioSuspended(false)
        log.log("REPLAY: playback-only engine started running=\(playbackEngine.isRunning)")
        return true
    }

    private func stopPlaybackOnlySession() {
        if playbackEngine.isRunning {
            playbackEngine.stop()
        }
        if playbackPlayerAttached {
            playbackPlayer.stop()
        }
        setPlaybackOnly(false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("REPLAY: playback-only session stopped")
    }

    // 方案 B: release audio (tap/VPIO/engine/session) on background but keep the in-flight /run_sse task alive;
    // ASR analyzer and chatTask are intentionally left intact so resumeAudio can reuse them.
    func suspendForBackgroundKeepingTurn() async {
        guard isRunning(), hasInFlightTurn() else { return }
        lock.lock()
        backgroundContinuation = true
        backgroundTurnCompleted = false
        lock.unlock()
        log.log("SSE: background continuation begin state=\(getState().rawValue)")
        stopSpeech()
        removeEngineObservers()
        stopEngineForSuspension()
        setAudioSuspended(true)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("SSE: background continuation audio released, turn kept")
    }

    func abortBackgroundContinuation() {
        let st = getState()
        log.log("SSE: abort background continuation state=\(st.rawValue)")
        cancelChat()
        if st == .thinking || st == .speaking {
            transition(to: .suspended, reason: "background turn aborted")
        }
    }

    private func resumeAudio(reason: String) {
        guard isRunning() else { return }
        log.log("LOOP: resume/reinit audio (\(reason)) state=\(getState().rawValue)")
        restartAttempts = 0
        restarting = false
        if engine.isRunning {
            stopEngineForSuspension()
        } else {
            removeTapIfInstalled()
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        if setupSessionAndEngine(prefix: "resumed") {
            setStartError(nil)
            cancelInterruptionRecovery()
            log.log("LOOP: audio resumed")
            resumeListeningOrStandby(reason: "resume audio: \(reason)")
        } else {
            setAudioSuspended(true)
            transition(to: .suspended, reason: "resume audio failed")
        }
    }

    // Called on main. Bounded retry while app stays in foreground (e.g. Vocal Shortcuts holds the mic for ~1–2 s after triggering and may never send .ended).
    private func scheduleInterruptionRecovery(reason: String, attempt: Int = 0) {
        interruptionRecoveryWork?.cancel()
        guard attempt < interruptionRecoveryDelays.count else {
            log.log("LOOP: interruption recovery exhausted (\(reason))")
            return
        }
        let delay = interruptionRecoveryDelays[attempt]
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isRunning(), self.getState() == .suspended, !self.restarting else { return }
            self.log.log(String(format: "LOOP: interruption recovery #%d after %.1fs (%@)", attempt + 1, delay, reason))
            self.resumeAudio(reason: "interruption recovery #\(attempt + 1)")
            if self.isRunning(), self.getState() == .suspended {
                self.scheduleInterruptionRecovery(reason: reason, attempt: attempt + 1)
            }
        }
        interruptionRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelInterruptionRecovery() {
        interruptionRecoveryWork?.cancel()
        interruptionRecoveryWork = nil
    }

    func resumeIfSuspended(reason: String) {
        guard isRunning(), getState() == .suspended else { return }
        log.log("LOOP: resume requested while suspended (\(reason))")
        cancelInterruptionRecovery()
        resumeAudio(reason: reason)
        if isRunning(), getState() == .suspended {
            scheduleInterruptionRecovery(reason: reason)
        }
    }

    private func resumeListeningOrStandby(reason: String) {
        guard isRunning() else { return }
        if isAudioSuspended() {
            if getState() != .suspended {
                transition(to: .suspended, reason: "\(reason): audio suspended")
            }
            return
        }
        guard getOwnerTemplates() != nil || isVoiceprintDisabled() else {
            if getState() != .idle {
                transition(to: .idle, reason: "\(reason): owner not enrolled")
                log.log("LOOP: owner not enrolled, waiting for enrollment")
            }
            return
        }
        if getState() != .listening {
            transition(to: .listening, reason: reason)
        }
    }

    // MARK: - models / paths

    private func modelPath(_ sub: String, _ name: String) -> String? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models/\(sub)") else { return nil }
        let path = base.appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private func loadVAD() -> Bool {
        guard let model = modelPath("vad", "silero_vad.onnx") else {
            log.log("VAD: model missing in bundle Models/vad/silero_vad.onnx")
            return false
        }
        let silero = sherpaOnnxSileroVadModelConfig(
            model: model, threshold: 0.5, minSilenceDuration: 0.8,
            minSpeechDuration: 0.25, windowSize: 512, maxSpeechDuration: 30.0)
        let vadConfig = sherpaOnnxVadModelConfig(
            sileroVad: silero, sampleRate: 16000, numThreads: 1, provider: "cpu", debug: 0)
        var cfg = vadConfig
        vad = SherpaOnnxVoiceActivityDetectorWrapper(config: &cfg, buffer_size_in_seconds: 60)
        log.log("VAD: loaded silero model (threshold=0.5 silence=0.8s minSpeech=0.25s)")
        return true
    }

    private func loadCAMPP() -> Bool {
        guard let model = modelPath("campplus", "campplus_zh_en_advanced.onnx") else {
            log.log("SPK: model missing in bundle Models/campplus")
            return false
        }
        var cfg = sherpaOnnxSpeakerEmbeddingExtractorConfig(model: model, numThreads: 1)
        extractor = SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: &cfg)
        log.log("SPK: extractor loaded, dim=\(extractor?.dim ?? 0)")
        return true
    }

    private func computeEmbedding(_ samples: [Float]) -> [Float] {
        guard let extractor else { return [] }
        spkLock.lock(); defer { spkLock.unlock() }
        let stream = extractor.createStream()
        stream.acceptWaveform(samples: samples, sampleRate: 16000)
        stream.inputFinished()
        return extractor.compute(stream: stream)
    }

    // M1.7.11: max cosine over all owner templates and full + sliding-window embeddings of speech-only audio.
    private func matchOwner(templates: [[Float]], speech: [Float], allowWindows: Bool) -> (score: Float, templateIndex: Int, embedding: [Float], windows: Int) {
        guard speech.count >= 4000 else { return (0, 0, [], 0) }
        var segments: [[Float]] = [speech]
        if allowWindows && speech.count >= spkWindowSamples + spkWindowHop {
            var start = 0
            var count = 0
            while start + spkWindowSamples <= speech.count && count < spkMaxWindows {
                segments.append(Array(speech[start..<(start + spkWindowSamples)]))
                start += spkWindowHop
                count += 1
            }
        }
        var best: Float = -1
        var bestTemplate = 0
        var bestEmb: [Float] = []
        for seg in segments {
            let emb = computeEmbedding(seg)
            guard !emb.isEmpty else { continue }
            for (ti, t) in templates.enumerated() {
                let s = AudioUtil.cosineSimilarity(t, emb)
                if s > best {
                    best = s
                    bestTemplate = ti
                    bestEmb = emb
                }
            }
        }
        return (best < -0.99 ? 0 : best, bestTemplate, bestEmb, segments.count)
    }

    private func adaptOwnerTemplate(templates: [[Float]], templateIndex: Int, embedding: [Float]) {
        guard templateIndex >= 0, templateIndex < templates.count,
              embedding.count == VoiceprintStore.dimension else { return }
        let oldN = VoiceprintStore.normalized(templates[templateIndex])
        let embN = VoiceprintStore.normalized(embedding)
        let sim = AudioUtil.cosineSimilarity(oldN, embN)
        var updated = templates
        if templates.count < VoiceprintStore.maxTemplates && sim < 0.90,
           let merged = VoiceprintStore.addTemplate(embN, isHeadsetInput: isBTInputActive()) {
            // New acoustic condition: keep the old template and add this one to the matching route's slot (phone ≤2, headset 1).
            lock.lock(); ownerTemplates = merged; lock.unlock()
            log.log(String(format: "SPK: template added idx=%d n=%d sim=%.3f mic=%@", merged.count - 1, merged.count, sim, isBTInputActive() ? "HFP" : "builtin"))
            return
        }
        var blended = [Float](repeating: 0, count: oldN.count)
        for i in oldN.indices { blended[i] = oldN[i] * 0.85 + embN[i] * 0.15 }
        let blendedN = VoiceprintStore.normalized(blended)
        guard VoiceprintStore.updateTemplate(at: templateIndex, embedding: blendedN) else {
            log.log("SPK: template adapt save failed")
            return
        }
        updated[templateIndex] = blendedN
        lock.lock(); ownerTemplates = updated; lock.unlock()
        log.log(String(format: "SPK: template adapted idx=%d n=%d sim=%.3f", templateIndex, updated.count, sim))
    }

    // M1.7.23: identity may resolve after the engine started (legacy upgrade); refresh config/session without restarting audio.
    func updateIdentity(userId: String, cookie: String, sessionId: String) {
        lock.lock()
        let changed = config.userId != userId || self.sessionId != sessionId || config.cookie != cookie
        if changed {
            config.userId = userId
            config.cookie = cookie
            self.sessionId = sessionId
            sessionEnsured = false
        }
        lock.unlock()
        if changed { log.log("SSE: identity updated user=\(userId) sessionId=\(sessionId.prefix(12))…") }
    }

    // MARK: - start / stop

    func start(baseURL: String, cookie: String, userId: String, sessionId: String, ownerTemplates: [[Float]]?) async -> Bool {
        guard !isRunning() else { return true }
        if isPlaybackOnly() {
            stopSpeech()
            stopPlaybackOnlySession()
        }
        setStartError(nil)
        lock.lock()
        config = Config(baseURL: baseURL, cookie: cookie, userId: userId)
        self.sessionId = sessionId
        self.sessionEnsured = false
        self.ownerTemplates = ownerTemplates
        lock.unlock()

        let granted = await AudioUtil.requestMicPermission()
        guard granted else {
            setStartError("麦克风权限未授权")
            log.log("LOOP: microphone permission denied")
            return false
        }
        guard loadVAD(), loadCAMPP() else {
            setStartError("语音模型缺失")
            return false
        }

        guard SpeechTranscriber.isAvailable else {
            setStartError("端侧语音识别不可用")
            log.log("LOOP: SpeechTranscriber unavailable")
            return false
        }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) else {
            setStartError("zh-CN 语言不支持")
            log.log("LOOP: zh-CN unsupported")
            return false
        }
        let tr = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                   reportingOptions: [.volatileResults, .fastResults],
                                   attributeOptions: [.audioTimeRange])
        do {
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [tr]) {
                log.log("LOOP: installing ASR asset...")
                try await req.downloadAndInstall()
                log.log("LOOP: ASR asset installed")
            }
        } catch {
            setStartError("语音识别资产安装失败：\(error.localizedDescription)")
            log.log("LOOP: ASR asset error \(error.localizedDescription)")
            return false
        }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [tr]) else {
            setStartError("无可用语音识别格式")
            log.log("LOOP: no compatible ASR audio format")
            return false
        }
        guard fmt.sampleRate == 16000, fmt.channelCount == 1,
              (fmt.commonFormat == .pcmFormatFloat32 || fmt.commonFormat == .pcmFormatInt16) else {
            setStartError("语音识别音频格式不支持")
            log.log("LOOP: unsupported ASR format \(fmt.sampleRate)Hz/\(fmt.channelCount)ch fmt=\(fmt.commonFormat.rawValue) interleaved=\(fmt.isInterleaved)")
            return false
        }
        let fmtName: String
        switch fmt.commonFormat {
        case .pcmFormatFloat32: fmtName = "Float32"
        case .pcmFormatInt16: fmtName = "Int16"
        default: fmtName = "other"
        }
        log.log("LOOP: ASR format \(fmt.sampleRate)Hz/\(fmt.channelCount)ch fmt=\(fmt.commonFormat.rawValue)(\(fmtName)) interleaved=\(fmt.isInterleaved)")
        asrFormat = fmt
        asrConverter = AVAudioConverter(from: targetFormat, to: fmt)
        if asrConverter == nil {
            setStartError("音频格式转换器创建失败")
            log.log("LOOP: failed to create ASR format converter")
            return false
        }
        let an = SpeechAnalyzer(modules: [tr])
        analyzer = an
        asrLock.lock()
        asrFinalParts = []
        asrVolatile = ""
        turnFinalBaseline = 0
        asrLock.unlock()
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        asrContinuation = cont
        asrTask = Task { [weak self, tr] in
            do {
                for try await result in tr.results {
                    let piece = String(result.text.characters)
                    let isFinal = result.isFinal
                    self?.applyASRResult(piece: piece, isFinal: isFinal)
                }
            } catch {
                if error is CancellationError { return }
                self?.log.log("ASR: results error \(error.localizedDescription)")
            }
        }

        restartAttempts = 0
        restarting = false
        setRunning(true)
        guard setupSessionAndEngine() else {
            if lastStartError == nil { setStartError("音频会话或引擎启动失败") }
            setRunning(false)
            removeEngineObservers()
            stopWatchdog()
            removeTapIfInstalled()
            setAudioSuspended(false)
            asrContinuation?.finish()
            asrTask?.cancel()
            return false
        }
        do {
            try await an.start(inputSequence: stream)
        } catch {
            setStartError("语音识别启动失败：\(error.localizedDescription)")
            log.log("LOOP: analyzer start error \(error.localizedDescription)")
            setRunning(false)
            removeEngineObservers()
            stopWatchdog()
            removeTapIfInstalled()
            engine.stop()
            setAudioSuspended(false)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            asrContinuation?.finish()
            asrTask?.cancel()
            return false
        }
        startWatchdog()
        if getOwnerTemplates() == nil && !isVoiceprintDisabled() {
            transition(to: .idle, reason: "started: owner not enrolled")
            log.log("LOOP: started; owner not enrolled -> idle")
        } else {
            resumeListeningOrStandby(reason: "started")
            log.log("LOOP: started (foreground wake-free listening; say a command directly)")
        }
        if !ttsWarmed {
            ttsWarmed = true
            ttsQueue.async { [weak self] in
                guard let self else { return }
                TTSPronunciation.shared.preload()
                self.synth.write(self.makeUtterance("你好")) { _ in }
            }
            log.log("TTS: prewarm started")
        }
        return true
    }

    private func applyASRResult(piece: String, isFinal: Bool) {
        asrLock.lock()
        if isFinal {
            if !piece.isEmpty { asrFinalParts.append(piece) }
            asrVolatile = ""
        } else {
            asrVolatile = piece
        }
        asrLock.unlock()
        let partial = isFinal ? "" : piece
        DispatchQueue.main.async { [weak self] in self?.onPartial?(partial) }
        if isFinal {
            log.log("ASR: FINAL len=\(piece.count) \(piece.prefix(60))")
        }
    }

    private func refreshBTInputActive() {
        let active = AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.portType == .bluetoothHFP }
        setBTInputActive(active)
    }

    private func isHFPRoute(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.inputs.contains { $0.portType == .bluetoothHFP } || route.outputs.contains { $0.portType == .bluetoothHFP }
    }

    // VPIO only works on the built-in mic/speaker path: on HFP it renegotiates the link (silent playback on non-AirPods headsets),
    // and with A2DP output the system drops the route back to the built-in speaker (observed with FreeBuds 5i).
    private func shouldUseVPIO(_ route: AVAudioSessionRouteDescription) -> Bool {
        if isHFPRoute(route) { return false }
        if route.outputs.contains(where: { $0.portType == .bluetoothA2DP }) { return false }
        if isPreferBuiltInMic() && hasBluetoothHeadset(AVAudioSession.sharedInstance()) { return false }
        return route.inputs.contains { $0.portType == .builtInMic }
    }

    private func hasBluetoothHeadset(_ session: AVAudioSession) -> Bool {
        let route = session.currentRoute
        if route.outputs.contains(where: { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }) { return true }
        if route.inputs.contains(where: { $0.portType == .bluetoothHFP }) { return true }
        return session.availableInputs?.contains { $0.portType == .bluetoothHFP } ?? false
    }

    // Phone mic + Bluetooth headset output: A2DP output needs mode .default without the HFP option;
    // playAndRecord + .voiceChat + .allowBluetoothHFP forces output back to the built-in speaker once input is built-in.
    private func configureSessionCategory(_ session: AVAudioSession) throws {
        let phoneMicWithBT = isPreferBuiltInMic() && hasBluetoothHeadset(session)
        if !phoneMicWithBT && session.preferredInput?.portType == .builtInMic {
            // Clear a stale built-in preference before re-selecting the category, otherwise the session stays on built-in mic + speaker.
            try? session.setPreferredInput(nil)
            log.log("LOOP: prefer phone mic cleared before category change")
        }
        if phoneMicWithBT {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        }
        try session.setActive(true)
        log.log("LOOP: session category mode=\(phoneMicWithBT ? "default+a2dp" : "voiceChat+hfp") preferPhoneMic=\(isPreferBuiltInMic())")
    }

    // VPIO must be toggled with the engine stopped. On HFP routes it makes iOS renegotiate the HFP link,
    // silencing playback and degrading mic audio on non-AirPods headsets (HUAWEI FreeBuds 5i observed); the headset does its own AEC.
    private func configureVoiceProcessing(_ input: AVAudioInputNode, enabled: Bool, label: String = "LOOP: ") {
        if input.isVoiceProcessingEnabled != enabled {
            do {
                try input.setVoiceProcessingEnabled(enabled)
            } catch {
                log.log("\(label)setVoiceProcessingEnabled(\(enabled)) error \(error.localizedDescription)")
            }
        }
        if enabled {
            input.isVoiceProcessingAGCEnabled = true
            input.isVoiceProcessingBypassed = false
        }
        log.log("\(label)voice processing enabled=\(input.isVoiceProcessingEnabled) agc=\(input.isVoiceProcessingAGCEnabled) bypassed=\(input.isVoiceProcessingBypassed) vpioDesired=\(enabled)")
    }

    private func applyPreferredInput() {
        let session = AVAudioSession.sharedInstance()
        let prefer = isPreferBuiltInMic()
        if prefer && hasBluetoothHeadset(session) {
            guard let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
            if session.preferredInput?.uid == builtIn.uid { return }
            do {
                try session.setPreferredInput(builtIn)
                log.log("LOOP: prefer phone mic applied -> \(builtIn.portType.rawValue):\(builtIn.portName)")
            } catch {
                log.log("LOOP: prefer phone mic set error \(error.localizedDescription)")
            }
        } else if session.preferredInput?.portType == .builtInMic {
            try? session.setPreferredInput(nil)
            log.log("LOOP: prefer phone mic cleared -> system default")
        }
    }

    private func setupSessionAndEngine(prefix: String = "started") -> Bool {
        removeEngineObservers()
        let session = AVAudioSession.sharedInstance()
        do {
            try configureSessionCategory(session)
        } catch {
            setStartError("音频会话启动失败：\(error.localizedDescription)")
            log.log("LOOP: session error \(error.localizedDescription)")
            setAudioSuspended(true)
            return false
        }
        setAudioSuspended(false)
        applyPreferredInput()
        let inputs = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.log("LOOP: route inputs=\(inputs) outputs=\(outputs) inputGain=\(String(format: "%.2f", session.inputGain)) gainSettable=\(session.isInputGainSettable)")
        refreshBTInputActive()
        if session.isInputGainSettable {
            do {
                try session.setInputGain(1.0)
                log.log("LOOP: inputGain set 1.0 now=\(String(format: "%.2f", session.inputGain))")
            } catch {
                log.log("LOOP: inputGain set error \(error.localizedDescription)")
            }
        }
        audioQueue.async { [weak self] in self?.agcGain = 1.0 }

        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.log.log("LOOP: configuration change (running=\(self.isRunning()), engine.isRunning=\(self.engine.isRunning))")
            self.handleConfigurationChange()
        }
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        }
        routeChangeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            self?.handleRouteChange(note)
        }
        mediaResetObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            self?.handleMediaServicesReset()
        }

        if !playerAttached {
            engine.attach(player)
            playerAttached = true
        }
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        configureVoiceProcessing(engine.inputNode, enabled: shouldUseVPIO(session.currentRoute))
        return configureTapAndStart(prefix: prefix)
    }

    private func removeEngineObservers() {
        let observers: [NSObjectProtocol?] = [configObserver, interruptionObserver, routeChangeObserver, mediaResetObserver]
        for obj in observers {
            if let obj { NotificationCenter.default.removeObserver(obj) }
        }
        configObserver = nil
        interruptionObserver = nil
        routeChangeObserver = nil
        mediaResetObserver = nil
    }

    private func removeTapIfInstalled() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func configureTapAndStart(prefix: String) -> Bool {
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        log.log("LOOP: \(prefix) mic=\(micFormat.sampleRate)Hz/\(micFormat.channelCount)ch -> 16000Hz/1ch")
        removeTapIfInstalled()
        input.installTap(onBus: 0, bufferSize: 4800, format: micFormat) { [weak self] buffer, _ in
            guard let self, let data = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            guard count > 0 else { return }
            let copy = Array(UnsafeBufferPointer(start: data, count: count))
            let fmt = buffer.format
            self.audioQueue.async { self.processRaw(copy, format: fmt) }
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            setStartError("音频引擎启动失败：\(error.localizedDescription)")
            log.log("LOOP: engine start error \(error.localizedDescription)")
            removeTapIfInstalled()
            return false
        }
        lock.lock()
        lastTapAt = Date()
        zeroAudioSeconds = 0
        lock.unlock()
        log.log("LOOP: engine.start ok isRunning=\(engine.isRunning)")
        return true
    }

    private func handleConfigurationChange() {
        scheduleEngineRestart(reason: "configuration change")
    }

    private func scheduleEngineRestart(reason: String) {
        guard isRunning(), !isAudioSuspended(), !restarting else { return }
        restarting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.restartEngine(reason: reason)
        }
    }

    private func restartEngine(reason: String) {
        defer { restarting = false }
        guard isRunning(), !isAudioSuspended() else { return }
        restartAttempts += 1
        if restartAttempts > 5 {
            log.log("LOOP: too many engine restarts (\(restartAttempts), reason=\(reason)), giving up until foreground")
            transition(to: .suspended, reason: "engine restart failed")
            return
        }
        log.log("LOOP: engine restart#\(restartAttempts) reason=\(reason)")
        if engine.isRunning { engine.stop() }
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        audioQueue.async { [weak self] in
            self?.converter = nil
            self?.converterSrcRate = 0
            self?.agcGain = 1.0
        }
        configureVoiceProcessing(engine.inputNode, enabled: shouldUseVPIO(AVAudioSession.sharedInstance().currentRoute))
        if configureTapAndStart(prefix: "restart#\(restartAttempts)") {
            log.log("LOOP: engine restarted, engine.isRunning=\(engine.isRunning)")
        }
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            log.log("LOOP: interruption began")
            cancelChat()
            stopSpeech()
            setAudioSuspended(true)
            stopEngineForSuspension()
            transition(to: .suspended, reason: "interruption began")
            scheduleInterruptionRecovery(reason: "interruption began")
        case .ended:
            let rawOpt = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: rawOpt)
            let wasSuspended = info[AVAudioSessionInterruptionWasSuspendedKey] as? Bool ?? false
            log.log("LOOP: interruption ended shouldResume=\(opts.contains(.shouldResume)) wasSuspended=\(wasSuspended)")
            guard isRunning() else { return }
            cancelInterruptionRecovery()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning() else { return }
                self.resumeAudio(reason: "interruption ended")
                if self.isRunning(), self.getState() == .suspended {
                    self.scheduleInterruptionRecovery(reason: "interruption ended resume failed")
                }
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        let session = AVAudioSession.sharedInstance()
        let inputs = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        log.log("LOOP: route change reason=\(reason.rawValue) inputs=\(inputs) outputs=\(outputs)")
        refreshBTInputActive()
        applyPreferredInput()
        guard isRunning(), !isAudioSuspended(), getState() != .suspended else { return }
        let vpioMismatch = engine.inputNode.isVoiceProcessingEnabled != shouldUseVPIO(session.currentRoute)
        if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .routeConfigurationChange || vpioMismatch {
            scheduleEngineRestart(reason: vpioMismatch ? "route change \(reason.rawValue) vpio" : "route change \(reason.rawValue)")
        }
    }

    private func handleMediaServicesReset() {
        log.log("LOOP: media services reset")
        guard isRunning() else { return }
        cancelChat()
        stopSpeech()
        setAudioSuspended(true)
        stopEngineForSuspension()
        transition(to: .suspended, reason: "media services reset")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.isRunning() else { return }
            self.resumeAudio(reason: "media services reset")
        }
    }

    private func startWatchdog() {
        stopWatchdog()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.watchdogTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func watchdogTick() {
        guard isRunning(), !isAudioSuspended(), getState() != .suspended else { return }
        guard engine.isRunning else {
            log.log("WATCHDOG: engine.isRunning=false, restarting engine")
            scheduleEngineRestart(reason: "watchdog-stopped")
            return
        }
        lock.lock()
        let since = Date().timeIntervalSince(lastTapAt)
        let zero = zeroAudioSeconds
        lock.unlock()
        if since < 2.0 {
            restartAttempts = 0
            if zero >= 5.0 {
                log.log(String(format: "WATCHDOG: all-zero audio for %.1fs, restarting engine", zero))
                lock.lock(); zeroAudioSeconds = 0; lock.unlock()
                scheduleEngineRestart(reason: "watchdog-zero")
            }
            return
        }
        log.log(String(format: "WATCHDOG: no audio buffer for %.1fs (engine.isRunning=true), restarting engine", since))
        scheduleEngineRestart(reason: "watchdog-no-audio")
    }

    func stop() async {
        lock.lock(); backgroundContinuation = false; backgroundTurnCompleted = false; lock.unlock()
        cancelInterruptionRecovery()
        if isPlaybackOnly() && !isRunning() {
            stopSpeech()
            stopPlaybackOnlySession()
            log.log("LOOP: stopped playback-only")
            return
        }
        guard isRunning() else { return }
        setRunning(false)
        transition(to: .stopped, reason: "stop")
        cancelChat()
        stopSpeech()
        stopWatchdog()
        removeEngineObservers()
        restarting = false
        removeTapIfInstalled()
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        engine.stop()
        setAudioSuspended(false)
        asrContinuation?.finish()
        asrContinuation = nil
        if let analyzer {
            await analyzer.cancelAndFinishNow()
        }
        asrTask?.cancel()
        asrTask = nil
        DispatchQueue.main.async { [weak self] in self?.onText?("") }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log.log("LOOP: stopped")
    }

    // MARK: - enrollment (owner voiceprint sample)

    enum EnrollmentMic {
        case phone, headset
    }

    func recordEnrollmentSample(mic: EnrollmentMic = .phone, maxDuration: TimeInterval = 20.0) async -> [[Float]]? {
        let st = getState()
        guard isRunning(), st == .idle || st == .listening else {
            log.log("LOOP: enroll requires running and idle/listening state (state=\(st.rawValue))")
            return nil
        }
        let route = AVAudioSession.sharedInstance().currentRoute
        let hfp = route.inputs.contains { $0.portType == .bluetoothHFP }
        let builtIn = route.inputs.contains { $0.portType == .builtInMic }
        switch mic {
        case .phone:
            guard builtIn, !hfp else {
                log.log("SPK: enroll(phone) rejected, current input is not the built-in mic (hfp=\(hfp))")
                return nil
            }
        case .headset:
            guard hfp else {
                log.log("SPK: enroll(headset) rejected, current input is not BluetoothHFP (builtIn=\(builtIn))")
                return nil
            }
        }
        let micTag = mic == .headset ? "headset" : "phone"
        transition(to: .enrolling, reason: "enroll owner passage")
        audioQueue.sync {
            self.enrollBuffer = []
            self.enrollSpeechSeen = false
            self.enrollLastSpeechAt = Date.distantPast
            self.enrollSilenceDone = false
        }
        log.log(String(format: "SPK: enroll(%@) recording passage max %.1fs ...", micTag, maxDuration))
        let t0 = Date()
        while Date().timeIntervalSince(t0) < maxDuration {
            try? await Task.sleep(for: .milliseconds(100))
            let done = audioQueue.sync { self.enrollSilenceDone }
            if done { break }
            if !isRunning() || getState() != .enrolling { break }
        }
        let captured: (samples: [Float], speechSeen: Bool) = audioQueue.sync {
            let s = self.enrollBuffer
            self.enrollBuffer = []
            self.enrollSilenceDone = false
            return (s, self.enrollSpeechSeen)
        }
        guard isRunning(), getState() == .enrolling else { return nil }
        let dur = Double(captured.samples.count) / 16000.0
        log.log(String(format: "SPK: captured %.2fs in %.2fs speechSeen=%@, computing embedding...", dur, Date().timeIntervalSince(t0), captured.speechSeen ? "Y" : "N"))
        transition(to: .idle, reason: "enroll passage done")
        guard captured.speechSeen, dur >= 3.0 else {
            log.log(String(format: "SPK: enrollment speech too short (dur=%.2fs)", dur))
            return nil
        }
        let trimmed: [Float]
        if let r = trimSpeechBounds(captured.samples) {
            trimmed = Array(captured.samples[r])
        } else {
            trimmed = captured.samples
        }
        let trimmedDur = Double(trimmed.count) / 16000.0
        // One recording = one template (phone slots are capped at 2, slot 3 is reserved for the headset mic).
        let emb = computeEmbedding(trimmed)
        guard !emb.isEmpty else {
            log.log("SPK: embedding empty")
            return nil
        }
        let norm = sqrt(emb.reduce(0) { $0 + $1 * $1 })
        log.log(String(format: "SPK: enrollment mic=%@ templates=1 trimmed=%.2fs total=%.2fs dim=%d norm=%.2f", micTag, trimmedDur, dur, emb.count, norm))
        return [emb]
    }

    // Silero VAD segments start ~314 ms before speech; estimate the noise floor from that padding and trim
    // leading/trailing non-speech so CAM++ sees speech-only audio (critical outdoors).
    private func trimVADSegment(_ samples: [Float], blockSize: Int = 320) -> [Float] {
        guard samples.count > 6400 else { return samples }
        let noiseBlocks = min(12, samples.count / blockSize)
        guard noiseBlocks >= 4 else { return samples }
        var noiseSum = 0.0
        for i in 0..<noiseBlocks {
            noiseSum += rmsDb(samples, start: i * blockSize, end: (i + 1) * blockSize)
        }
        let noiseDb = noiseSum / Double(noiseBlocks)
        var blocks: [Double] = []
        blocks.reserveCapacity(samples.count / blockSize + 1)
        var peak = -120.0
        var i = 0
        while i < samples.count {
            let end = min(i + blockSize, samples.count)
            let db = rmsDb(samples, start: i, end: end)
            blocks.append(db)
            if db > peak { peak = db }
            i = end
        }
        let thr = max(noiseDb + 6.0, peak - 35.0)
        guard let first = blocks.firstIndex(where: { $0 >= thr }),
              let last = blocks.lastIndex(where: { $0 >= thr }) else { return samples }
        let start = max(0, first - 2) * blockSize
        let end = min(samples.count, min(blocks.count, last + 3) * blockSize)
        guard end > start else { return samples }
        return Array(samples[start..<end])
    }

    // 20 ms energy trim: drop leading/trailing non-speech (used for enrollment capture).
    private func trimSpeechBounds(_ samples: [Float], blockSize: Int = 320) -> Range<Int>? {
        guard !samples.isEmpty else { return nil }
        var blocks: [Double] = []
        blocks.reserveCapacity(samples.count / blockSize + 1)
        var peak = -120.0
        var i = 0
        while i < samples.count {
            let end = min(i + blockSize, samples.count)
            let db = rmsDb(samples, start: i, end: end)
            blocks.append(db)
            if db > peak { peak = db }
            i = end
        }
        let thr = max(-50.0, peak - 30.0)
        guard let first = blocks.firstIndex(where: { $0 >= thr }),
              let last = blocks.lastIndex(where: { $0 >= thr }) else { return nil }
        let start = first * blockSize
        let end = min(samples.count, (last + 1) * blockSize)
        return start < end ? start..<end : nil
    }

    private func rmsDb(_ samples: [Float], start: Int, end: Int) -> Double {
        var sum: Float = 0
        for i in start..<end {
            let v = samples[i]
            sum += v * v
        }
        let rms = sqrt(sum / Float(max(end - start, 1)))
        return 20.0 * log10(Double(max(rms, 1e-6)))
    }

    // MARK: - audioQueue data plane

    private func processRaw(_ raw: [Float], format: AVAudioFormat) {
        if converter == nil || converterSrcRate != format.sampleRate {
            converter = AVAudioConverter(from: format, to: targetFormat)
            converterSrcRate = format.sampleRate
        }
        guard let conv = converter,
              let inBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(raw.count)),
              let dst = inBuf.floatChannelData?[0] else { return }
        inBuf.frameLength = AVAudioFrameCount(raw.count)
        raw.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { dst.update(from: base, count: raw.count) }
        }
        guard let out = AudioUtil.convert(inBuf, using: conv, to: targetFormat),
              let src = out.floatChannelData?[0] else { return }
        var samples = Array(UnsafeBufferPointer(start: src, count: Int(out.frameLength)))
        if isBTInputActive() {
            applyBTInputAGC(&samples)
        }
        var maxAbs: Float = 0
        var sumSq: Float = 0
        for v in samples {
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Float(max(samples.count, 1)))
        let db = 20 * log10(max(rms, 1e-6))
        let level = max(0, min(1, (db + 55) / 45))
        let now = Date()
        if now.timeIntervalSince(lastLevelAt) >= 0.08 {
            lastLevelAt = now
            DispatchQueue.main.async { [weak self] in self?.onLevel?(level) }
        }
        lock.lock()
        lastTapAt = now
        if maxAbs < 1e-6 {
            zeroAudioSeconds += Double(samples.count) / 16000.0
        } else {
            zeroAudioSeconds = 0
        }
        lock.unlock()
        handle16k(samples)
    }

    private func handle16k(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let st = getState()
        let start = sampleClock
        sampleClock += samples.count
        switch st {
        case .enrolling:
            enrollBuffer.append(contentsOf: samples)
            let db = rmsDb(samples)
            let now = Date()
            if db >= -42.0 {
                enrollSpeechSeen = true
                enrollLastSpeechAt = now
            } else if enrollSpeechSeen && !enrollSilenceDone && now.timeIntervalSince(enrollLastSpeechAt) >= 2.0 {
                enrollSilenceDone = true
            }
        case .idle:
            break
        case .listening:
            feedASR(samples, startIndex: start)
            feedVADListening(samples)
        case .speaking:
            feedVADSpeaking(samples)
        case .stopped, .finalizing, .thinking, .suspended:
            break
        }
    }

    private func feedASR(_ samples: [Float], startIndex: Int) {
        _ = startIndex
        guard let cont = asrContinuation, let fmt = asrFormat,
              let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { dst.update(from: base, count: samples.count) }
        }
        guard let conv = asrConverter, let out = AudioUtil.convert(buf, using: conv, to: fmt) else { return }
        if asrFedChunks == 0 {
            log.log("ASR: feed first chunk in=\(samples.count) out=\(out.frameLength) fmt=\(fmt.sampleRate)Hz/\(fmt.channelCount)ch")
        }
        asrFedChunks += 1
        cont.yield(AnalyzerInput(buffer: out))
    }

    private func feedVADListening(_ samples: [Float]) {
        guard let vad else { return }
        vad.acceptWaveform(samples: samples)
        let detected = vad.isSpeechDetected()
        if detected != lastVadDetected {
            lastVadDetected = detected
            log.log("VAD: speechDetected=\(detected)")
        }
        while !vad.isEmpty() {
            let seg = vad.front()
            vad.pop()
            let segSamples = seg.samples
            let absEnd = turnStartSample + seg.start + seg.n
            if getState() == .listening {
                log.log(String(format: "VAD: ENDPOINT start=%d n=%d dur=%.2fs", turnStartSample + seg.start, seg.n, Double(seg.n) / 16000.0))
                transition(to: .finalizing, reason: "VAD endpoint")
                Task { [weak self] in await self?.finishTurn(segment: segSamples, endSampleIndex: absEnd) }
            }
        }
    }

    private func feedVADSpeaking(_ samples: [Float]) {
        let db = rmsDb(samples)
        guard let vad else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(speakingStart)

        speakingRing.append(contentsOf: samples)
        let ringCap = Int(bargeRingSeconds * 16000)
        if speakingRing.count > ringCap {
            speakingRing.removeFirst(speakingRing.count - ringCap)
        }

        var anySpeech = false
        var activeSpeech = false
        var speechWindows: [Float] = []
        let speechGateDb = (speakingNoiseFloorDb ?? -45.0) + 6.0
        var idx = 0
        while idx < samples.count {
            let end = min(idx + 512, samples.count)
            let window = Array(samples[idx..<end])
            vad.acceptWaveform(samples: window)
            if vad.isSpeechDetected() {
                bargeSpeechMs += 32
                anySpeech = true
                // IsSpeechDetected stays true through the 0.8s silence hangover; keep only energetic speech windows for CAM++.
                if rmsDb(window) >= speechGateDb {
                    speechWindows.append(contentsOf: window)
                    activeSpeech = true
                }
            } else {
                bargeSpeechMs = 0
            }
            while !vad.isEmpty() {
                vad.pop()
            }
            idx = end
        }

        if !bargeConfirming && !anySpeech {
            let clamped = min(-28.0, max(-45.0, db))
            if let floor = speakingNoiseFloorDb {
                speakingNoiseFloorDb = floor + (clamped - floor) * (clamped < floor ? 0.15 : 0.04)
            } else {
                speakingNoiseFloorDb = clamped
            }
        }
        let floorDb = speakingNoiseFloorDb ?? -45.0
        let thresholdDb = floorDb + bargeEnergyMarginDb

        if now.timeIntervalSince(lastBargeLog) >= 0.5 {
            lastBargeLog = now
            log.log(String(format: "BARGE: playing in=%.1f dB floor=%.1f thr=%.1f vadMs=%d elapsed=%.2fs", db, floorDb, thresholdDb, bargeSpeechMs, elapsed))
        }

        if bargeConfirming {
            bargeCandidate.append(contentsOf: samples)
            bargeVerifySamples.append(contentsOf: speechWindows)
            if activeSpeech {
                bargeConfirmSilenceMs = 0
            } else {
                bargeConfirmSilenceMs += Int(Double(samples.count) / 16000.0 * 1000)
            }
            let verifyCount = bargeVerifySamples.count
            let waited = now.timeIntervalSince(bargeTriggerAt)
            let target = bargeExtendUsed ? bargeVerifyExtendSamples : bargeVerifyTargetSamples
            let maxWait = bargeExtendUsed ? bargeVerifyExtendMaxWait : bargeConfirmMaxWait
            let silentAbort = bargeConfirmSilenceMs >= bargeSilenceAbortMs
            if !bargeAwaitingResult, (verifyCount >= target || waited >= maxWait || silentAbort) {
                bargeAwaitingResult = true
                let cand = bargeCandidate
                let useVerify = verifyCount >= bargeConfirmMinVerifySamples ? bargeVerifySamples : bargeCandidate
                finishBargeConfirm(token: bargeToken, verify: useVerify, candidate: cand, window: silentAbort ? "silence" : "window")
            }
            return
        }

        guard elapsed >= bargeInStartGate,
              bargeSpeechMs >= bargeInSustainedMs,
              db >= thresholdDb,
              now >= bargeCooldownUntil else { return }
        bargeConfirming = true
        bargeAwaitingResult = false
        bargeExtendUsed = false
        bargeToken += 1
        bargeTriggerAt = now
        bargeConfirmSilenceMs = 0
        bargeCandidate = speakingRing
        bargeVerifySamples = []
        let prefillDur = Double(speakingRing.count) / 16000.0
        log.log(String(format: "BARGE_CAND: in=%.1f dB floor=%.1f thr=%.1f vadMs=%d elapsed=%.2fs prefill=%.2fs", db, floorDb, thresholdDb, bargeSpeechMs, elapsed, prefillDur))
        if isVoiceprintDisabled() {
            bargeConfirming = false
            bargeAwaitingResult = false
            let cand = bargeCandidate
            bargeCandidate = []
            bargeVerifySamples = []
            cancelChat()
            stopSpeech()
            pendingBargeSamples = cand
            log.log("BARGE_IN: confirmed (voiceprint disabled) dur=\(String(format: "%.2f", Double(cand.count) / 16000.0))s")
            transition(to: .listening, reason: "barge-in confirmed")
            return
        }
        pauseTTSForBargeConfirm(token: bargeToken)
    }

    // audioQueue -> bargeQueue: CAM++ owner verification on post-trigger audio only (prefill is kept for ASR refeed).
    private func finishBargeConfirm(token: Int, verify: [Float], candidate: [Float], window: String) {
        let verifySamples = verify
        let cand = candidate
        bargeQueue.async { [weak self] in
            guard let self else { return }
            let dur = Double(verifySamples.count) / 16000.0
            if self.isVoiceprintDisabled() {
                self.log.log(String(format: "BARGE_CONFIRM: dur=%.2fs window=%@ skipped (voiceprint disabled) -> PASS", dur, window))
                self.handleBargeVerifyResult(token: token, score: 1.0, candidate: cand, disabled: true)
                return
            }
            guard let templates = self.getOwnerTemplates(), !templates.isEmpty else {
                self.log.log(String(format: "BARGE_CONFIRM: dur=%.2fs window=%@ -> REJECT reason=no owner", dur, window))
                self.rejectBargeConfirm(token: token)
                return
            }
            let res = self.matchOwner(templates: templates, speech: verifySamples, allowWindows: true)
            guard !res.embedding.isEmpty else {
                self.log.log(String(format: "BARGE_CONFIRM: dur=%.2fs window=%@ -> REJECT reason=empty embedding", dur, window))
                self.rejectBargeConfirm(token: token)
                return
            }
            let pass = res.score >= self.bargeOwnerThreshold
            let label = pass ? "PASS" : (res.score >= self.bargeGrayZoneLow ? "GRAY" : "REJECT")
            self.log.log(String(format: "BARGE_CONFIRM: dur=%.2fs window=%@ score=%.3f tpl=%d thr=%.2f -> %@", dur, window, res.score, res.templateIndex, self.bargeOwnerThreshold, label))
            self.handleBargeVerifyResult(token: token, score: res.score, candidate: cand, disabled: false)
        }
    }

    private func handleBargeVerifyResult(token: Int, score: Float, candidate: [Float], disabled: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            guard self.bargeConfirming, self.bargeToken == token, self.getState() == .speaking else {
                self.log.log("BARGE: confirm result discarded state=\(self.getState().rawValue)")
                return
            }
            if disabled || score >= self.bargeOwnerThreshold {
                self.bargeConfirming = false
                self.bargeAwaitingResult = false
                self.bargeExtendUsed = false
                self.cancelChat()
                self.stopSpeech()
                self.pendingBargeSamples = candidate
                let reason = disabled ? "voiceprint disabled" : String(format: "owner PASS score=%.3f", score)
                self.log.log("BARGE_IN: confirmed (\(reason)) dur=\(String(format: "%.2f", Double(candidate.count) / 16000.0))s")
                self.transition(to: .listening, reason: "barge-in confirmed")
                return
            }
            if score >= self.bargeGrayZoneLow, !self.bargeExtendUsed, self.bargeConfirmSilenceMs < self.bargeSilenceAbortMs {
                self.bargeExtendUsed = true
                self.bargeAwaitingResult = false
                self.bargeConfirmSilenceMs = 0
                self.log.log(String(format: "BARGE_CONFIRM: gray-zone score=%.3f -> extend verify to 1.8s", score))
                return
            }
            self.bargeConfirming = false
            self.bargeAwaitingResult = false
            self.bargeExtendUsed = false
            self.bargeCandidate = []
            self.bargeVerifySamples = []
            self.bargeConfirmSilenceMs = 0
            self.bargeSpeechMs = 0
            self.bargeCooldownUntil = Date().addingTimeInterval(self.bargeRejectCooldown)
            self.resumeTTSAfterBargeReject(token: token)
        }
    }

    private func rejectBargeConfirm(token: Int) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            guard self.bargeConfirming, self.bargeToken == token else { return }
            self.bargeConfirming = false
            self.bargeAwaitingResult = false
            self.bargeExtendUsed = false
            self.bargeCandidate = []
            self.bargeVerifySamples = []
            self.bargeConfirmSilenceMs = 0
            self.bargeSpeechMs = 0
            self.bargeCooldownUntil = Date().addingTimeInterval(self.bargeRejectCooldown)
        }
        resumeTTSAfterBargeReject(token: token)
    }

    // ttsQueue: pause without dropping scheduled buffers or cancelling SSE.
    private func pauseTTSForBargeConfirm(token: Int) {
        ttsQueue.async { [weak self] in
            guard let self else { return }
            let gen = self.getActiveTTSGen()
            guard gen != 0, !self.isPlaybackOnly(), !self.ttsPaused else { return }
            self.ttsPaused = true
            self.ttsPauseToken = token
            if self.engine.isRunning {
                self.player.pause()
            }
            self.log.log("TTS: paused for barge-in confirm gen=\(gen) token=\(token)")
        }
    }

    private func resumeTTSAfterBargeReject(token: Int) {
        ttsQueue.async { [weak self] in
            guard let self else { return }
            guard self.ttsPaused, self.ttsPauseToken == token else { return }
            self.ttsPaused = false
            self.ttsPauseToken = 0
            let gen = self.getActiveTTSGen()
            guard gen != 0 else { return }
            if self.engine.isRunning {
                self.player.play()
            }
            self.log.log("BARGE_RESUME: TTS resumed gen=\(gen) state=\(self.getState().rawValue)")
            self.checkPlaybackFinished(gen: gen)
        }
    }

    private func rmsDb(_ samples: [Float]) -> Double {
        var sum: Float = 0
        for v in samples { sum += v * v }
        let rms = sqrt(sum / Float(max(samples.count, 1)))
        return 20.0 * log10(Double(max(rms, 1e-6)))
    }

    // audioQueue-confined adaptive pre-gain for quiet Bluetooth HFP mic input (~100 ms blocks).
    private func applyBTInputAGC(_ samples: inout [Float]) {
        guard !samples.isEmpty else { return }
        let rawDb = rmsDb(samples)
        let maxGain: Float = 3.0
        let targetDb: Double = -26.0
        if rawDb > -55.0 {
            let desired = Float(min(Double(maxGain), max(1.0, pow(10, (targetDb - rawDb) / 20.0))))
            let alpha: Float = desired > agcGain ? 0.35 : 0.06
            agcGain += (desired - agcGain) * alpha
        } else {
            agcGain += (1.0 - agcGain) * 0.02
        }
        let gain = agcGain
        if gain != 1.0 {
            for i in samples.indices {
                samples[i] = max(-1.0, min(1.0, samples[i] * gain))
            }
        }
        let now = Date()
        if now.timeIntervalSince(lastAgcLogAt) >= 2.0 {
            lastAgcLogAt = now
            let outDb = rawDb + 20.0 * log10(Double(gain))
            log.log(String(format: "AGC: btHFP raw=%.1f dB out=%.1f dB gain=%.2f", rawDb, outDb, gain))
        }
    }

    // MARK: - turn: ASR final -> CAM++ gate -> SSE

    private func finishTurn(segment: [Float], endSampleIndex: Int) async {
        guard isRunning() else { return }
        asrLock.lock()
        let baseline = turnFinalBaseline
        asrLock.unlock()

        _ = endSampleIndex
        if let analyzer {
            do {
                try await analyzer.finalize(through: nil)
            } catch {
                log.log("LOOP: finalize error \(error.localizedDescription)")
            }
        }
        var finalParts: [String] = []
        var latestVolatile = ""
        for _ in 0..<30 {
            asrLock.lock()
            finalParts = Array(asrFinalParts.dropFirst(baseline))
            latestVolatile = asrVolatile
            asrLock.unlock()
            if !finalParts.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        var finalText = finalParts.joined()
        if finalText.isEmpty { finalText = latestVolatile }
        finalText = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning(), getState() == .finalizing else { return }
        log.log("LOOP: ASR final line = \"\(finalText)\"")

        let dur = Double(segment.count) / 16000.0
        let speech = trimVADSegment(segment)
        if isVoiceprintDisabled() {
            log.log(String(format: "SPK: gate skipped (voiceprint disabled) dur=%.2fs speech=%.2fs", dur, Double(speech.count) / 16000.0))
        } else {
            guard let templates = getOwnerTemplates(), !templates.isEmpty else {
                log.log(String(format: "SPK: gate REJECT (no owner enrolled) dur=%.2fs", dur))
                resumeListeningOrStandby(reason: "speaker rejected (no owner)")
                return
            }
            guard dur >= 0.8 else {
                log.log(String(format: "SPK: gate REJECT speech too short dur=%.2fs", dur))
                resumeListeningOrStandby(reason: "speaker rejected (short)")
                return
            }
            let res = matchOwner(templates: templates, speech: speech.count >= bargeConfirmMinVerifySamples ? speech : segment, allowWindows: true)
            guard !res.embedding.isEmpty else {
                log.log("SPK: embedding empty -> REJECT")
                resumeListeningOrStandby(reason: "speaker rejected (empty embedding)")
                return
            }
            let speechDur = Double(speech.count) / 16000.0
            log.log(String(format: "SPK: gate dur=%.2fs speech=%.2fs win=%d dim=%d score=%.3f tpl=%d threshold=%.2f mic=%@ n=%d -> %@", dur, speechDur, res.windows, res.embedding.count, res.score, res.templateIndex, spkThreshold, isBTInputActive() ? "HFP" : "builtin", templates.count, res.score >= spkThreshold ? "PASS" : "REJECT"))
            guard res.score >= spkThreshold else {
                log.log("LOOP: speaker rejected, resume")
                resumeListeningOrStandby(reason: "speaker rejected")
                return
            }
            if res.score >= spkAdaptThreshold, speechDur >= 1.5 {
                adaptOwnerTemplate(templates: templates, templateIndex: res.templateIndex, embedding: res.embedding)
            }
        }

        guard !finalText.isEmpty else {
            log.log("LOOP: empty ASR text, resume")
            resumeListeningOrStandby(reason: "empty ASR")
            return
        }
        DispatchQueue.main.async { [weak self] in self?.onUserText?(finalText) }
        transition(to: .thinking, reason: "send /run_sse")
        lock.lock(); chatInFlight = true; lock.unlock()
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer { self.finishChatTurn() }
            await self.runChat(text: finalText)
        }
        setChatTask(task)
    }

    // MARK: - /run_sse

    private func publishText(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onText?(text) }
    }

    // M1.7.12: create the account-derived fixed session on the server (409 already exists == ready).
    private func ensureSession(cfg: Config, sessionId: String) async -> Bool {
        guard !sessionId.isEmpty else {
            log.log("SSE: empty fixed sessionId")
            return false
        }
        let base = cfg.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encoded = cfg.userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cfg.userId
        guard let url = URL(string: base + "/apps/Personal_Assistant/users/\(encoded)/sessions") else {
            log.log("SSE: invalid URL for create session")
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(cfg.cookie, forHTTPHeaderField: "Cookie")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["sessionId": sessionId])
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            if status == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let id = obj["id"] as? String, id == sessionId {
                log.log("SSE: created sessionId=\(id)")
                return true
            }
            if status == 409 || (status == 400 && String(data: data, encoding: .utf8)?.contains("already exists") == true) {
                log.log("SSE: session already exists sessionId=\(sessionId)")
                return true
            }
            let body = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
            log.log("SSE: create session HTTP \(status) user=\(cfg.userId) sessionId=\(sessionId.prefix(12))… body=\(body)")
            if status == 401 { log.log("SSE: 401 未登录或 cookie 过期，请重新 Keycloak 登录") }
            return false
        } catch {
            let ns = error as NSError
            log.log("SSE: create session error \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            return false
        }
    }

    private func fmt(_ v: TimeInterval) -> String { String(format: "%.2f", v) }

    private func runChat(text: String) async {
        guard isRunning(), getState() == .thinking else { return }
        let cfg = getConfig()
        guard !cfg.cookie.isEmpty else {
            log.log("SSE: no cookie, login with Keycloak first")
            resumeListeningOrStandby(reason: "no cookie")
            return
        }
        let sid = getSessionId()
        guard !sid.isEmpty else {
            log.log("SSE: no sessionId configured")
            resumeListeningOrStandby(reason: "no sessionId")
            return
        }
        if !isSessionEnsured() {
            guard await ensureSession(cfg: cfg, sessionId: sid) else {
                resumeListeningOrStandby(reason: "ensure session failed")
                return
            }
            setSessionEnsured(true)
            DispatchQueue.main.async { [weak self] in self?.onSessionId?(sid) }
        }
        let base = cfg.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/run_sse") else {
            log.log("SSE: invalid base URL")
            resumeListeningOrStandby(reason: "bad url")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(cfg.cookie, forHTTPHeaderField: "Cookie")
        let body: [String: Any] = [
            "app_name": "Personal_Assistant",
            "user_id": cfg.userId,
            "sessionId": sid,
            "new_message": ["role": "user", "parts": [["text": text]]],
            "streaming": true,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let t0 = Date()
        var revealed = ""
        var finalText = ""
        var inPartial = false
        var partialCount = 0
        var finalCount = 0
        var loggedCalls = Set<String>()
        var router = SpeechChannelRouter()
        var streamedRaw = ""
        var speechGen: Int?

        func emitSpeech(_ chunks: [String]) {
            guard !self.isBackgroundContinuation() else { return }
            for chunk in chunks {
                if let gen = speechGen {
                    self.appendSpeechChunk(chunk, gen: gen)
                } else {
                    speechGen = self.beginStreamingSpeech(first: chunk)
                }
            }
        }
        log.log("SSE: POST /run_sse sessionId=\(sid.prefix(8))… text=\(text.prefix(30))")
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            log.log("SSE: HTTP \(status)")
            guard status == 200 else {
                if status == 401 { log.log("SSE: 401 未登录或 cookie 过期，请重新 Keycloak 登录") }
                resumeListeningOrStandby(reason: "SSE HTTP \(status)")
                return
            }
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty || payload == "[DONE]" { continue }
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let author = obj["author"] as? String ?? ""
                if author == "user" { continue }
                let partial = obj["partial"] as? Bool ?? false
                var stepText = ""
                if let content = obj["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]] {
                    for part in parts {
                        if part["thought"] as? Bool == true { continue }
                        if let fc = part["functionCall"] as? [String: Any], let name = fc["name"] as? String {
                            if loggedCalls.insert("call:\(name)").inserted { log.log("SSE: functionCall \(name)") }
                            continue
                        }
                        if let fr = part["functionResponse"] as? [String: Any], let name = fr["name"] as? String {
                            if loggedCalls.insert("resp:\(name)").inserted { log.log("SSE: functionResponse \(name)") }
                            continue
                        }
                        if let t = part["text"] as? String { stepText += t }
                    }
                }
                if stepText.isEmpty { continue }
                if partial {
                    partialCount += 1
                    if !inPartial {
                        revealed = ""
                        inPartial = true
                        streamedRaw = ""
                    }
                    revealed += stepText
                    publishText(revealed)
                    streamedRaw += stepText
                    emitSpeech(router.feed(stepText))
                } else {
                    finalCount += 1
                    finalText = stepText
                    revealed = stepText
                    inPartial = false
                    log.log("SSE: FINAL[\(finalCount)] at \(fmt(Date().timeIntervalSince(t0)))s len=\(stepText.count)")
                    publishText(revealed)
                    var finalDelta = ""
                    if streamedRaw.isEmpty {
                        finalDelta = stepText
                    } else if stepText.hasPrefix(streamedRaw) {
                        finalDelta = String(stepText.dropFirst(streamedRaw.count))
                    } else if speechGen == nil {
                        finalDelta = stepText
                        streamedRaw = ""
                    }
                    if !finalDelta.isEmpty {
                        streamedRaw += finalDelta
                        emitSpeech(router.feed(finalDelta))
                    }
                    emitSpeech(router.finish())
                    streamedRaw = ""
                }
            }
            log.log("SSE: done partial=\(partialCount) final=\(finalCount) total=\(fmt(Date().timeIntervalSince(t0)))s")
        } catch is CancellationError {
            log.log("SSE: cancelled")
            return
        } catch {
            if Task.isCancelled {
                log.log("SSE: cancelled")
                return
            }
            let ns = error as NSError
            log.log("SSE: error \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        }
        if Task.isCancelled { return }
        guard isRunning() else { return }
        if isBackgroundContinuation() {
            lock.lock()
            backgroundContinuation = false
            backgroundTurnCompleted = true
            lock.unlock()
            log.log("SSE: background continuation done, skip TTS")
            transition(to: .suspended, reason: "background turn complete")
            return
        }
        let endState = getState()
        guard endState == .thinking || endState == .speaking else { return }
        let answer = (finalText.isEmpty ? revealed : finalText).trimmingCharacters(in: .whitespacesAndNewlines)
        if let gen = speechGen {
            emitSpeech(router.finish())
            endSpeechStream(gen: gen)
            log.log("LOOP: streaming TTS complete feed len=\(answer.count)")
            return
        }
        guard !answer.isEmpty else {
            log.log("LOOP: empty reply, resume")
            resumeListeningOrStandby(reason: "empty reply")
            return
        }
        var fallbackRouter = SpeechChannelRouter()
        let chunks = fallbackRouter.feed(answer) + fallbackRouter.finish()
        guard !chunks.isEmpty else {
            log.log("TTS: no speakable text after sanitize")
            resumeListeningOrStandby(reason: "empty TTS")
            return
        }
        log.log("LOOP: reply ready len=\(answer.count), streaming TTS")
        let gen = beginStreamingSpeech(first: chunks[0])
        for chunk in chunks.dropFirst() {
            appendSpeechChunk(chunk, gen: gen)
        }
        endSpeechStream(gen: gen)
    }

    // MARK: - TTS on same engine

    private func fallbackZhVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        return voices.first(where: { ($0.language == "zh-CN" || $0.language == "cmn-CN") && $0.quality == .premium })
            ?? voices.first(where: { ($0.language == "zh-CN" || $0.language == "cmn-CN") && $0.quality == .enhanced })
            ?? voices.first(where: { $0.language == "zh-CN" || $0.language == "cmn-CN" })
            ?? voices.first(where: { Self.isChineseLanguage($0.language) })
    }

    private static let spokenVoicePrefKey = "SpokenContentDefaultVoiceSelectionsByLanguage"
    private static let accessibilityPrefDomain = "com.apple.Accessibility"

    private static func isChineseLanguage(_ code: String) -> Bool {
        let l = code.lowercased()
        return l.hasPrefix("zh") || l.hasPrefix("cmn") || l.hasPrefix("yue")
    }

    private static func isChineseVoiceID(_ id: String) -> Bool {
        let l = id.lowercased()
        return l.contains(".zh-") || l.contains(".zh_") || l.contains("cmn-") || l.contains("yue-")
    }

    // Best effort: the user's Read & Speak voice selection lives in com.apple.Accessibility prefs.
    private func readSystemVoiceSelections() -> (value: Any?, source: String) {
        if let ud = UserDefaults(suiteName: Self.accessibilityPrefDomain),
           let v = ud.object(forKey: Self.spokenVoicePrefKey) {
            return (v, "suite")
        }
        if let v = UserDefaults.standard.persistentDomain(forName: Self.accessibilityPrefDomain)?[Self.spokenVoicePrefKey] {
            return (v, "persistent")
        }
        if let v = CFPreferencesCopyAppValue(Self.spokenVoicePrefKey as CFString, Self.accessibilityPrefDomain as CFString) {
            return (v, "cfprefs")
        }
        return (nil, "none")
    }

    private static func extractVoiceSelections(_ value: Any) -> [(lang: String, voiceId: String)] {
        var out: [(String, String)] = []
        func visit(_ node: Any, langHint: String?) {
            if let dict = node as? [String: Any] {
                let lang = (dict["boundLanguage"] as? String) ?? (dict["language"] as? String) ?? langHint ?? ""
                if let vid = dict["voiceId"] as? String {
                    out.append((lang, vid))
                }
                for (k, v) in dict where v is [Any] || v is [String: Any] {
                    let hint = Self.isChineseLanguage(k) ? k : langHint
                    visit(v, langHint: hint)
                }
            } else if let arr = node as? [Any] {
                var pendingLang: String?
                for item in arr {
                    if let s = item as? String {
                        pendingLang = s
                    } else if let d = item as? [String: Any] {
                        let lang = (d["boundLanguage"] as? String) ?? (d["language"] as? String) ?? pendingLang ?? langHint ?? ""
                        if let vid = d["voiceId"] as? String {
                            out.append((lang, vid))
                        } else {
                            visit(d, langHint: pendingLang ?? langHint)
                        }
                        pendingLang = nil
                    }
                }
            }
        }
        visit(value, langHint: nil)
        return out
    }

    // ttsQueue-only: resolves the Chinese voice from the system preference, then the language API, then the installed ranking.
    private func resolveSystemVoice() -> (voice: AVSpeechSynthesisVoice?, source: String, requested: String, diag: String) {
        let sysLang = AVSpeechSynthesisVoice.currentLanguageCode()
        let requested = Self.isChineseLanguage(sysLang) ? sysLang : "zh-CN"
        var candidates: [String] = [requested]
        let lower = sysLang.lowercased()
        if lower.hasPrefix("cmn-") {
            let alias = "zh-" + String(sysLang.dropFirst(4))
            if !candidates.contains(alias) { candidates.append(alias) }
        }
        if requested != "zh-CN" { candidates.append("zh-CN") }

        let (raw, prefSource) = readSystemVoiceSelections()
        var prefIds: [String] = []
        if let raw {
            let entries = Self.extractVoiceSelections(raw)
            let zhEntries = entries.filter { Self.isChineseLanguage($0.lang) || Self.isChineseVoiceID($0.voiceId) }
            prefIds = zhEntries.map { "\($0.lang)->\($0.voiceId)" }
            let sysLower = sysLang.lowercased()
            func rank(_ lang: String, _ id: String) -> Int {
                let l = lang.lowercased()
                if l == sysLower { return 3 }
                if l.hasPrefix("zh-cn") || l.hasPrefix("zh-hans") || l.hasPrefix("cmn-cn") { return 2 }
                return Self.isChineseLanguage(l) || Self.isChineseVoiceID(id) ? 1 : 0
            }
            let ordered = zhEntries.sorted { rank($0.lang, $0.voiceId) > rank($1.lang, $1.voiceId) }
            for entry in ordered where rank(entry.lang, entry.voiceId) > 0 {
                if let v = AVSpeechSynthesisVoice(identifier: entry.voiceId), Self.isChineseLanguage(v.language) {
                    let diag = Self.diagString(sysLang: sysLang, requested: requested, prefSource: prefSource, prefIds: prefIds, candidates: candidates, chosen: v, source: "prefs")
                    return (v, "prefs", requested, diag)
                }
            }
        }

        for lang in candidates {
            if let v = AVSpeechSynthesisVoice(language: lang), Self.isChineseLanguage(v.language) {
                let diag = Self.diagString(sysLang: sysLang, requested: requested, prefSource: prefSource, prefIds: prefIds, candidates: candidates, chosen: v, source: "lang")
                return (v, "lang", requested, diag)
            }
        }

        let fb = fallbackZhVoice()
        let diag = Self.diagString(sysLang: sysLang, requested: requested, prefSource: prefSource, prefIds: prefIds, candidates: candidates, chosen: fb, source: "fallback")
        return (fb, "fallback", requested, diag)
    }

    private static func diagString(sysLang: String, requested: String, prefSource: String, prefIds: [String], candidates: [String], chosen: AVSpeechSynthesisVoice?, source: String) -> String {
        let langVoices = candidates.compactMap { lang -> String? in
            guard let v = AVSpeechSynthesisVoice(language: lang) else { return nil }
            return "\(lang)=\(v.identifier)|\(v.language)|q\(v.quality.rawValue)"
        }.joined(separator: ",")
        let prefDesc = prefIds.isEmpty ? "none" : prefIds.joined(separator: ",")
        return "sysLang=\(sysLang) req=\(requested) prefSrc=\(prefSource) prefIds=[\(prefDesc)] langVoices=[\(langVoices)] chosen=\(chosen?.identifier ?? "nil") src=\(source)"
    }

    // ttsQueue-only: builds a configured utterance (system voice, tuned prosody, no boundary delays).
    // Polyphone characters are normalized to homophone characters (TTSPronunciation) in the spoken text only;
    // anything not normalized is spoken unchanged.
    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        var spoken = text
        if let norm = TTSPronunciation.shared.normalized(text) {
            spoken = norm.text
            log.log("TTS: g2p marks=\(norm.marks) src=\(norm.src) len=\(text.count) in=\(text.prefix(24)) out=\(spoken.prefix(24))")
        }
        let u = AVSpeechUtterance(string: spoken)
        let resolved = resolveSystemVoice()
        let voice = resolved.voice
        if let voice {
            if !sysDiagLogged {
                sysDiagLogged = true
                log.log("TTS: diag \(resolved.diag)")
            }
            if lastLoggedVoiceID != voice.identifier {
                lastLoggedVoiceID = voice.identifier
                log.log("TTS: voice=\(voice.identifier) quality=\(voice.quality.rawValue) lang=\(voice.language) req=\(resolved.requested) src=\(resolved.source) rate=\(ttsRate) pitch=\(ttsPitch)")
            }
            u.voice = voice
        } else if lastLoggedVoiceID != "<none>" {
            lastLoggedVoiceID = "<none>"
            log.log("TTS: no zh voice available (\(resolved.diag))")
        }
        u.rate = ttsRate
        u.pitchMultiplier = ttsPitch
        u.volume = 1.0
        u.preUtteranceDelay = 0
        u.postUtteranceDelay = 0
        return u
    }

    private func beginStreamingSpeech(first: String) -> Int {
        let gen = nextTTSGen()
        log.log("TTS: streaming start first=\(first.prefix(24))")
        if !isPlaybackOnly() {
            transition(to: .speaking, reason: "TTS streaming start")
        }
        ttsQueue.async { [weak self] in
            guard let self, self.getActiveTTSGen() == gen else { return }
            self.ttsChunks = [first]
            self.ttsIndex = 0
            self.ttsOutstanding = 0
            self.ttsSynthDoneAll = false
            self.ttsStreamEnded = false
            self.ttsPaused = false
            self.ttsPauseToken = 0
            self.ttsBufferSerial += 1
            self.startNextChunk(gen: gen)
        }
        return gen
    }

    private func appendSpeechChunk(_ chunk: String, gen: Int) {
        ttsQueue.async { [weak self] in
            guard let self, self.getActiveTTSGen() == gen else { return }
            self.ttsChunks.append(chunk)
            if self.ttsSynthDoneAll {
                self.ttsSynthDoneAll = false
                self.startNextChunk(gen: gen)
            }
        }
    }

    private func endSpeechStream(gen: Int) {
        ttsQueue.async { [weak self] in
            guard let self, self.getActiveTTSGen() == gen else { return }
            self.ttsStreamEnded = true
            if self.ttsSynthDoneAll {
                self.checkPlaybackFinished(gen: gen)
            }
        }
    }

    private func startNextChunk(gen: Int) {
        guard getActiveTTSGen() == gen else { return }
        if ttsIndex >= ttsChunks.count {
            ttsSynthDoneAll = true
            checkPlaybackFinished(gen: gen)
            return
        }
        let pending = Array(ttsChunks[ttsIndex...])
        ttsIndex = ttsChunks.count
        let chunk = Self.joinSpeechChunks(pending)
        ttsBufferSerial += 1
        log.log("TTS: utterance len=\(chunk.count) n=\(pending.count) prefix=\(chunk.prefix(32))")
        let u = makeUtterance(chunk)
        synth.write(u) { [weak self] buffer in
            guard let self, let pcm = buffer as? AVAudioPCMBuffer else { return }
            self.ttsQueue.async { self.onTTSBuffer(pcm, gen: gen) }
        }
    }

    private static let speechTerminalChars: Set<Character> = ["。", "！", "？", "!", "?", ".", "…", "”", "’", "」", "』", "）", ")", "】", "》", "〉", "\"", "'"]

    // Merge all complete sentences that have arrived into one utterance so the synthesizer
    // renders natural inter-sentence prosody instead of an utterance boundary gap.
    private static func joinSpeechChunks(_ chunks: [String]) -> String {
        guard let first = chunks.first else { return "" }
        var result = first
        for next in chunks.dropFirst() {
            if let last = result.last, speechTerminalChars.contains(last) {
                result += next
            } else {
                result += "\n" + next
            }
        }
        return result
    }

    private func convertTTSBuffer(_ pcm: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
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

    private func onTTSBuffer(_ pcm: AVAudioPCMBuffer, gen: Int) {
        guard getActiveTTSGen() == gen else { return }
        ttsBufferSerial += 1
        if pcm.frameLength == 0 {
            // 长文本 write 在内部 chunk 边界也可能给空 buffer：静默 60 ms 无后续非空 buffer 才视为本次合成结束。
            let serial = ttsBufferSerial
            ttsQueue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
                guard let self, self.getActiveTTSGen() == gen, self.ttsBufferSerial == serial else { return }
                self.startNextChunk(gen: gen)
            }
            return
        }
        guard let out = convertTTSBuffer(pcm) else {
            log.log("TTS: convert failed fmt=\(pcm.format.sampleRate)Hz fmt=\(pcm.format.commonFormat.rawValue) interleaved=\(pcm.format.isInterleaved)")
            return
        }
        let playbackOnly = isPlaybackOnly()
        let node = playbackOnly ? playbackPlayer : player
        let isEngineRunning = playbackOnly ? playbackEngine.isRunning : engine.isRunning
        if isEngineRunning && !ttsPaused {
            node.play()
        }
        ttsOutstanding += 1
        node.scheduleBuffer(out, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.ttsQueue.async { self.onBufferPlayed(gen: gen) }
        }
    }

    private func onBufferPlayed(gen: Int) {
        guard getActiveTTSGen() == gen else { return }
        ttsOutstanding = max(0, ttsOutstanding - 1)
        checkPlaybackFinished(gen: gen)
    }

    private func checkPlaybackFinished(gen: Int) {
        guard getActiveTTSGen() == gen else { return }
        guard !ttsPaused else { return }
        guard ttsStreamEnded, ttsSynthDoneAll, ttsOutstanding == 0 else { return }
        log.log("TTS: playback finished")
        let wasPlaybackOnly = isPlaybackOnly()
        setActiveTTSGen(0)
        if wasPlaybackOnly {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.getActiveTTSGen() == 0, self.isPlaybackOnly() else { return }
                self.stopPlaybackOnlySession()
            }
            return
        }
        if getState() == .speaking {
            resumeListeningOrStandby(reason: "TTS finished")
        }
    }

    private func stopSpeech() {
        let active = getActiveTTSGen() != 0
        setActiveTTSGen(0)
        ttsQueue.async { [weak self] in
            guard let self else { return }
            self.ttsChunks = []
            self.ttsIndex = 0
            self.ttsOutstanding = 0
            self.ttsSynthDoneAll = true
            self.ttsStreamEnded = true
            self.ttsPaused = false
            self.ttsPauseToken = 0
            self.ttsBufferSerial += 1
            if active {
                _ = self.synth.stopSpeaking(at: .immediate)
                self.player.stop()
                if self.playbackPlayerAttached {
                    self.playbackPlayer.stop()
                }
            }
        }
    }
}

private struct StreamingSpeechSegmenter {
    private enum LineMode: Equatable { case unknown, normal }
    private let fencesEnabled: Bool
    private var inFence = false
    private var lineRaw = ""
    private var lineMode: LineMode = .unknown
    private var dropLine = false
    private var sentence = ""
    private var pendingEnd = false
    private var pendingDot = false

    init(fencesEnabled: Bool = true) {
        self.fencesEnabled = fencesEnabled
    }

    // 只有句末点号（GB/T 15834-2011：。？！）与段落换行切分 utterance；句内点号（，、；：——……）由合成器在同一 utterance 内停顿，不切分、无任何长度限制。
    private static let sentenceEnd: Set<Character> = ["。", "！", "？", "!", "?"]
    // 紧随句末标点的叠用标点、右引号/右括号，归入本句。
    private static let sentenceTail: Set<Character> = ["。", "！", "？", "!", "?", ".", "…", "”", "’", "」", "』", "）", ")", "】", "》", "〉", "\"", "'"]

    mutating func feed(_ delta: String) -> [String] {
        var out: [String] = []
        for ch in delta {
            if pendingEnd {
                if Self.sentenceTail.contains(ch) {
                    sentence.append(ch)
                    continue
                }
                out.append(contentsOf: flush())
            }
            if pendingDot {
                pendingDot = false
                let prevIsNumber = sentence.last?.isNumber ?? false
                sentence.append(".")
                if !prevIsNumber, !ch.isNumber {
                    pendingEnd = true
                    if Self.sentenceTail.contains(ch) {
                        sentence.append(ch)
                        continue
                    }
                    out.append(contentsOf: flush())
                }
            }
            if ch == "\n" {
                finishLine(&out)
                continue
            }
            lineRaw.append(ch)
            classifyLineIfNeeded()
            guard !inFence, !dropLine, lineMode == .normal else { continue }
            if ch == "." {
                pendingDot = true
            } else if Self.sentenceEnd.contains(ch) {
                sentence.append(ch)
                pendingEnd = true
            } else {
                sentence.append(ch)
            }
        }
        return out
    }

    mutating func finish() -> [String] {
        var out: [String] = []
        finishLine(&out)
        out.append(contentsOf: flush())
        return out
    }

    private mutating func classifyLineIfNeeded() {
        guard lineMode == .unknown else { return }
        if !fencesEnabled {
            lineMode = .normal
            return
        }
        let trimmed = lineRaw.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first else { return }
        if first == "`" || first == "~" {
            if trimmed.count < 3 {
                if !"```".hasPrefix(String(trimmed)) { lineMode = .normal }
                return
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                dropLine = true
            }
            lineMode = .normal
            return
        }
        if first == "|" || first == "$" || first == "\\" {
            dropLine = true
        }
        lineMode = .normal
    }

    private mutating func finishLine(_ out: inout [String]) {
        let trimmed = lineRaw.trimmingCharacters(in: .whitespaces)
        let isFence = fencesEnabled && (trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"))
        if isFence {
            inFence.toggle()
            sentence = ""
            pendingEnd = false
            pendingDot = false
        } else if !inFence && !dropLine {
            out.append(contentsOf: flush())
        } else if dropLine && !inFence {
            sentence = ""
            pendingEnd = false
            pendingDot = false
        }
        lineRaw = ""
        lineMode = .unknown
        dropLine = false
    }

    private mutating func flush() -> [String] {
        if pendingDot {
            pendingDot = false
            sentence.append(".")
            if sentence.dropLast().last?.isNumber != true { pendingEnd = true }
        }
        let raw = sentence
        sentence = ""
        pendingEnd = false
        return emit(raw)
    }

    private mutating func emit(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cleaned = Self.clean(trimmed)
        guard !cleaned.isEmpty, cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        return [cleaned]
    }

    private static func clean(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "$", with: "")
        if let rx = try? NSRegularExpression(pattern: "!?\\[([^\\]]*)\\]\\([^)]*\\)") {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        var l = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while l.hasPrefix("#") { l.removeFirst() }
        if l.hasPrefix("- ") || l.hasPrefix("* ") { l.removeFirst(2) }
        return l.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct SpeechChannelRouter {
    private enum Mode { case detecting, fallback, voice, display }
    private var mode: Mode = .detecting
    private var pendingPrefix = ""
    private var displaySeg = StreamingSpeechSegmenter(fencesEnabled: true)
    private var voiceSeg = StreamingSpeechSegmenter(fencesEnabled: false)
    private var voiceAtLineStart = true
    private var voiceFenceCandidate = ""

    mutating func feed(_ delta: String) -> [String] {
        switch mode {
        case .display:
            return []
        case .fallback:
            return displaySeg.feed(delta)
        case .voice:
            var out: [String] = []
            feedVoice(delta, into: &out)
            return out
        case .detecting:
            pendingPrefix += delta
            return resolveDetecting()
        }
    }

    mutating func finish() -> [String] {
        switch mode {
        case .display:
            return []
        case .fallback:
            return displaySeg.finish()
        case .voice:
            var out: [String] = []
            if !voiceFenceCandidate.isEmpty {
                if !isClosingFence(voiceFenceCandidate) {
                    out.append(contentsOf: voiceSeg.feed(voiceFenceCandidate))
                }
                voiceFenceCandidate = ""
            }
            out.append(contentsOf: voiceSeg.finish())
            return out
        case .detecting:
            let first = switchToFallback()
            let second = displaySeg.finish()
            return first + second
        }
    }

    private mutating func switchToFallback() -> [String] {
        let raw = pendingPrefix
        pendingPrefix = ""
        mode = .fallback
        return displaySeg.feed(raw)
    }

    private mutating func resolveDetecting() -> [String] {
        let leading = pendingPrefix.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
        guard let first = leading.first else { return [] }
        if first != "`" {
            return switchToFallback()
        }
        if leading.count < 3 {
            if leading.allSatisfy({ $0 == "`" }) { return [] }
            return switchToFallback()
        }
        let prefix3 = String(leading.prefix(3))
        if prefix3 != "```" {
            return switchToFallback()
        }
        let rest = leading.dropFirst(3)
        if let nl = rest.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let lineRest = rest[..<nl].trimmingCharacters(in: .whitespaces)
            let afterNl = rest[rest.index(after: nl)...].drop(while: { $0 == "\n" || $0 == "\r" })
            if lineRest.lowercased() == "voice" {
                mode = .voice
                pendingPrefix = ""
                voiceAtLineStart = true
                voiceFenceCandidate = ""
                var out: [String] = []
                let remainder = String(afterNl)
                if !remainder.isEmpty {
                    feedVoice(remainder, into: &out)
                }
                return out
            }
            return switchToFallback()
        }
        let candidate = rest.trimmingCharacters(in: .whitespaces)
        if candidate.isEmpty {
            return []
        }
        let lower = candidate.lowercased()
        if "voice".hasPrefix(lower) || lower == "voice" {
            return []
        }
        return switchToFallback()
    }

    private mutating func feedVoice(_ text: String, into out: inout [String]) {
        for ch in text {
            if mode == .display { return }
            if voiceAtLineStart {
                if ch == " " || ch == "\t" || ch == "\r" || ch == "`" {
                    voiceFenceCandidate.append(ch)
                    continue
                }
                if ch == "\n" {
                    if isClosingFence(voiceFenceCandidate) {
                        mode = .display
                        voiceFenceCandidate = ""
                        return
                    }
                    let buffered = voiceFenceCandidate + "\n"
                    voiceFenceCandidate = ""
                    out.append(contentsOf: voiceSeg.feed(buffered))
                    continue
                }
                let buffered = voiceFenceCandidate + String(ch)
                voiceFenceCandidate = ""
                voiceAtLineStart = false
                out.append(contentsOf: voiceSeg.feed(buffered))
            } else if ch == "\n" {
                voiceAtLineStart = true
                out.append(contentsOf: voiceSeg.feed("\n"))
            } else {
                out.append(contentsOf: voiceSeg.feed(String(ch)))
            }
        }
    }

    private func isClosingFence(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("```")
    }
}
