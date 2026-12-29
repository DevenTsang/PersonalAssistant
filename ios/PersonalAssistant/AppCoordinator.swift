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
    private var starting = false
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let log = AppLog()
        self.log = log
        self.auth = SessionAuth()
        self.engine = VoiceEngine(log: log)
        self.logServer = LogHTTPServer(log: log)
        self.isLoggedIn = !auth.cookieHeader.isEmpty
        self.hasVoiceprint = VoiceprintStore.load() != nil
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
        log.log("APP: bootstrap loggedIn=\(isLoggedIn) hasVoiceprint=\(hasVoiceprint)")
        Task { await startVoiceIfReady() }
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
        log.log("APP: microphone permission=\(granted)")
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            log.log("APP: scene active")
            Task { await startVoiceIfReady() }
        case .background:
            log.log("APP: scene background")
            Task { await stopVoice(reason: "background") }
        default:
            break
        }
    }

    func startVoiceIfReady() async {
        guard !voiceRunning, !starting, !isEnrolling else { return }
        guard !auth.cookieHeader.isEmpty else { return }
        guard let emb = VoiceprintStore.load() else { return }
        starting = true
        defer { starting = false }
        let sid = UserDefaults.standard.string(forKey: "pa.session_id") ?? ""
        let ok = await engine.start(baseURL: Self.baseURL, cookie: auth.cookieHeader, userId: Self.userId, sessionId: sid, ownerEmbedding: emb)
        voiceRunning = ok
        if ok {
            log.log("APP: voice engine started")
        } else {
            notice = "语音引擎启动失败，请检查麦克风权限与登录状态"
            log.log("APP: voice engine start failed")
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
