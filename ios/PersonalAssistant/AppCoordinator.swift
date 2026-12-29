import Foundation
import SwiftUI
import Combine

struct ChatTurn: Identifiable, Equatable {
    enum Role {
        case user
        case assistant
    }

    let id: UUID
    let role: Role
    var text: String

    init(role: Role, text: String) {
        self.id = UUID()
        self.role = role
        self.text = text
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    static let shared = AppCoordinator()
    static let baseURL = "https://deventsang.dynv6.net:7902"
    static let userId = "user@mate.local"

    let log: AppLog
    let auth: SessionAuth
    let engine: VoiceEngine
    let logServer: LogHTTPServer

    @Published var isLoggedIn = false
    @Published var hasVoiceprint = false
    @Published var micGranted = false
    @Published var micDenied = false
    @Published var isRestoringHistory = false
    @Published var voiceRunning = false
    @Published var voiceState = "stopped"
    @Published var voiceLevel: Float = 0
    @Published var liveTranscript = ""
    @Published var turns: [ChatTurn] = []
    @Published var enrollProgress = 0
    @Published var enrollMessage = ""
    @Published var isEnrolling = false
    @Published var showLogin = false
    @Published var showSettings = false
    @Published var logServerRunning = false
    @Published var logServerURL = ""
    @Published var notice = ""

    private var assistantTurnID: UUID?
    private var pendingAssistantText: String?
    private var assistantFlushTask: Task<Void, Never>?
    private var didBootstrap = false
    private var didRestoreHistory = false
    private var startTask: Task<Bool, Never>?
    private var startRetryCount = 0
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let log = AppLog()
        self.log = log
        self.auth = SessionAuth()
        self.engine = VoiceEngine(log: log)
        self.logServer = LogHTTPServer(log: log)
        self.isLoggedIn = !auth.cookieHeader.isEmpty
        self.hasVoiceprint = VoiceprintStore.load() != nil
        self.micGranted = AudioUtil.isMicGranted
        self.micDenied = AudioUtil.isMicDenied
        setupEngineCallbacks()
        auth.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.refreshAuthState() }
        }.store(in: &cancellables)
        log.log("APP: coordinator init loggedIn=\(isLoggedIn) hasVoiceprint=\(hasVoiceprint)")
    }

    private func setupEngineCallbacks() {
        engine.onState = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.voiceState = state
                if state != "listening" { self.liveTranscript = "" }
                if state == "listening" { self.liveTranscript = "" }
                if state == "stopped" {
                    self.voiceRunning = false
                    self.voiceLevel = 0
                }
            }
        }
        engine.onUserText = { [weak self] text in
            Task { @MainActor in
                self?.liveTranscript = ""
                self?.addUserTurn(text)
            }
        }
        engine.onPartial = { [weak self] text in
            Task { @MainActor in self?.liveTranscript = text }
        }
        engine.onLevel = { [weak self] level in
            Task { @MainActor in self?.voiceLevel = level }
        }
        engine.onText = { [weak self] text in
            Task { @MainActor in self?.updateAssistantTurn(text) }
        }
        engine.onSessionId = { [weak self] sid in
            Task { @MainActor in
                UserDefaults.standard.set(sid, forKey: "pa.session_id")
                self?.log.log("APP: sessionId saved \(sid.prefix(8))…")
            }
        }
    }

    private func addUserTurn(_ text: String) {
        assistantFlushTask?.cancel()
        assistantFlushTask = nil
        pendingAssistantText = nil
        assistantTurnID = nil
        turns.append(ChatTurn(role: .user, text: text))
    }

    private func updateAssistantTurn(_ text: String) {
        if text.isEmpty {
            assistantFlushTask?.cancel()
            assistantFlushTask = nil
            pendingAssistantText = nil
            assistantTurnID = nil
            return
        }
        pendingAssistantText = text
        guard assistantFlushTask == nil else { return }
        assistantFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, !Task.isCancelled else { return }
            self.assistantFlushTask = nil
            guard let pending = self.pendingAssistantText else { return }
            self.pendingAssistantText = nil
            self.applyAssistantTurn(pending)
        }
    }

    private func applyAssistantTurn(_ text: String) {
        if let id = assistantTurnID, let idx = turns.firstIndex(where: { $0.id == id }) {
            turns[idx].text = text
        } else {
            let turn = ChatTurn(role: .assistant, text: text)
            assistantTurnID = turn.id
            turns.append(turn)
        }
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        refreshAuthState()
        refreshMicState()
        log.log("APP: bootstrap loggedIn=\(isLoggedIn) hasVoiceprint=\(hasVoiceprint) micGranted=\(micGranted) micDenied=\(micDenied)")
        Task { await startVoiceIfReady() }
        Task { await restoreHistoryIfNeeded() }
    }

    private func refreshMicState() {
        micGranted = AudioUtil.isMicGranted
        micDenied = AudioUtil.isMicDenied
    }

    func restoreHistoryIfNeeded() async {
        guard !didRestoreHistory else { return }
        guard !auth.cookieHeader.isEmpty, VoiceprintStore.load() != nil else { return }
        didRestoreHistory = true
        let snapshot = turns
        let currentSid = UserDefaults.standard.string(forKey: "pa.session_id") ?? ""
        isRestoringHistory = true
        defer { isRestoringHistory = false }
        log.log("HISTORY: restore requested sessionId=\(currentSid.prefix(8))…")
        guard let result = await ChatHistoryStore.fetch(baseURL: Self.baseURL, cookie: auth.cookieHeader, userId: Self.userId, sessionId: currentSid, log: log) else {
            log.log("HISTORY: restore failed")
            return
        }
        if currentSid.isEmpty, !result.sessionId.isEmpty {
            UserDefaults.standard.set(result.sessionId, forKey: "pa.session_id")
            engine.adoptSessionId(result.sessionId)
            log.log("HISTORY: adopted sessionId \(result.sessionId.prefix(8))…")
        }
        guard !result.turns.isEmpty else { return }
        guard assistantTurnID == nil, turns == snapshot else {
            log.log("HISTORY: skip replace (live turns changed)")
            return
        }
        turns = result.turns
        log.log("HISTORY: restored \(result.turns.count) turns")
    }

    func refreshAuthState() {
        let logged = !auth.cookieHeader.isEmpty
        if logged != isLoggedIn {
            isLoggedIn = logged
            log.log("APP: auth state changed loggedIn=\(logged)")
        }
        let has = VoiceprintStore.load() != nil
        if has != hasVoiceprint {
            hasVoiceprint = has
            log.log("APP: voiceprint state changed hasVoiceprint=\(has)")
        }
    }

    func requestMicPermission() async {
        let granted = await AudioUtil.requestMicPermission()
        micGranted = granted
        micDenied = AudioUtil.isMicDenied
        log.log("APP: microphone permission=\(granted) denied=\(micDenied)")
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            log.log("APP: scene active")
            refreshMicState()
            startRetryCount = 0
            Task { await startVoiceIfReady() }
        case .background:
            log.log("APP: scene background")
            Task { await stopVoice(reason: "background") }
        default:
            break
        }
    }

    func startVoiceIfReady() async {
        if voiceRunning || isEnrolling { return }
        guard !auth.cookieHeader.isEmpty else { return }
        guard let emb = VoiceprintStore.load() else { return }
        refreshMicState()
        if micDenied {
            notice = "语音引擎启动失败：麦克风权限未授权"
            log.log("APP: voice start blocked: mic denied")
            return
        }
        if let task = startTask {
            _ = await task.value
            return
        }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            let sid = UserDefaults.standard.string(forKey: "pa.session_id") ?? ""
            let ok = await self.engine.start(baseURL: Self.baseURL, cookie: self.auth.cookieHeader, userId: Self.userId, sessionId: sid, ownerEmbedding: emb)
            self.voiceRunning = ok
            self.refreshMicState()
            self.startTask = nil
            if ok {
                self.startRetryCount = 0
                self.notice = ""
                self.log.log("APP: voice engine started")
            } else {
                let reason = self.engine.lastStartError ?? "未知错误"
                self.notice = "语音引擎启动失败：\(reason)"
                self.log.log("APP: voice engine start failed: \(reason)")
                if self.shouldRetryStart(reason: reason) {
                    self.scheduleStartRetry()
                }
            }
            return ok
        }
        startTask = task
        _ = await task.value
    }

    private func shouldRetryStart(reason: String) -> Bool {
        guard startRetryCount < 1, !AudioUtil.isMicDenied else { return false }
        return reason.contains("音频会话") || reason.contains("音频引擎") || reason.contains("语音识别启动") || reason == "未知错误"
    }

    private func scheduleStartRetry() {
        startRetryCount += 1
        log.log("APP: schedule voice engine start retry #\(startRetryCount)")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, !self.voiceRunning else { return }
            self.log.log("APP: retry voice engine start")
            await self.startVoiceIfReady()
        }
    }

    func stopVoice(reason: String) async {
        guard voiceRunning || voiceState != "stopped" else { return }
        await engine.stop()
        voiceRunning = false
        voiceState = "stopped"
        voiceLevel = 0
        liveTranscript = ""
        log.log("APP: voice stopped (\(reason))")
    }

    func requestStartFromVocalShortcut() {
        log.log("APP: vocal shortcut triggered")
        notice = "已通过语音快捷指令启动"
        Task { await startVoiceIfReady() }
    }

    func enrollOwner() async {
        guard !isEnrolling else { return }
        isEnrolling = true
        enrollProgress = 0
        enrollMessage = "准备录音…"
        defer { isEnrolling = false }
        if !voiceRunning {
            let sid = UserDefaults.standard.string(forKey: "pa.session_id") ?? ""
            let ok = await engine.start(baseURL: Self.baseURL, cookie: auth.cookieHeader, userId: Self.userId, sessionId: sid, ownerEmbedding: nil)
            voiceRunning = ok
            guard ok else {
                enrollMessage = "语音引擎启动失败"
                return
            }
        }
        var embeddings: [[Float]] = []
        for i in 1...3 {
            enrollProgress = i - 1
            enrollMessage = "第 \(i)/3 段：请连续说话 3 秒…"
            guard let emb = await engine.recordEnrollmentSample(duration: 3.0), emb.count == VoiceprintStore.dimension else {
                enrollMessage = "第 \(i) 段录音失败，请重试"
                enrollProgress = 0
                await stopVoice(reason: "enroll failed")
                return
            }
            embeddings.append(emb)
            enrollProgress = i
        }
        enrollMessage = "保存声纹…"
        guard let average = averageEmbeddings(embeddings), VoiceprintStore.save(average) else {
            enrollMessage = "声纹保存失败"
            await stopVoice(reason: "enroll save failed")
            return
        }
        hasVoiceprint = true
        engine.updateOwnerEmbedding(average)
        enrollMessage = "声纹已保存到本机 Keychain"
        notice = "机主声纹注册完成"
        log.log("APP: owner voiceprint saved (3 segments averaged, dim=\(average.count))")
    }

    private func averageEmbeddings(_ embeddings: [[Float]]) -> [Float]? {
        guard embeddings.count == 3, let first = embeddings.first, first.count == VoiceprintStore.dimension else { return nil }
        var sum = [Float](repeating: 0, count: VoiceprintStore.dimension)
        for emb in embeddings where emb.count == VoiceprintStore.dimension {
            for i in 0..<VoiceprintStore.dimension {
                sum[i] += emb[i]
            }
        }
        let n = Float(embeddings.count)
        return sum.map { $0 / n }
    }

    func clearVoiceprint() async {
        await stopVoice(reason: "clear voiceprint")
        VoiceprintStore.delete()
        hasVoiceprint = false
        engine.updateOwnerEmbedding(nil)
        log.log("APP: owner voiceprint deleted")
    }

    func logout() async {
        await stopVoice(reason: "logout")
        auth.clear()
        isLoggedIn = false
        UserDefaults.standard.removeObject(forKey: "pa.session_id")
        log.log("APP: logged out")
    }

    func resetSession() {
        UserDefaults.standard.removeObject(forKey: "pa.session_id")
        log.log("APP: session reset")
        notice = "会话已重置，下一轮将新建会话"
    }

    func setLogServer(_ enabled: Bool) {
        if enabled {
            do {
                try logServer.start()
                logServerRunning = true
                let ip = LogHTTPServer.localIPAddress() ?? "127.0.0.1"
                logServerURL = "http://\(ip):8787/"
                log.log("APP: log server started \(logServerURL)")
            } catch {
                logServerRunning = false
                logServerURL = ""
                notice = "日志服务启动失败：\(error.localizedDescription)"
                log.log("APP: log server start error \(error.localizedDescription)")
            }
        } else {
            logServer.stop()
            logServerRunning = false
            logServerURL = ""
            log.log("APP: log server stopped")
        }
    }
}
