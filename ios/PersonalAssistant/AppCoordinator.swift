import AppIntents
import CryptoKit
import Foundation
import SwiftUI
import UIKit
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
final class VoiceLiveModel: ObservableObject {
    @Published var level: Float = 0
    @Published var liveTranscript = ""
}

@MainActor
final class AppCoordinator: ObservableObject {
    static let shared = AppCoordinator()
    static let baseURL = "https://deventsang.dynv6.net:7902"
    static let quickActionEnrollVoiceprint = "com.deven.personalassistant.enrollVoiceprint"
    static let legacyUserId = "user@mate.local"
    static let enrollmentPassage = "今天天气不错，我准备去公园散步，看看绿树和花草，听听小鸟唱歌。走累了就在湖边坐一会儿，喝杯热茶，再慢慢走回家，整理今天的笔记。"
    // M1.7.12: account-derived fixed session id (never random, never stored, independent of login state).
    // M1.7.22: derived from the real signed-in Keycloak account; legacy user@mate.local keeps the old id.
    static func sessionId(for userId: String) -> String {
        let digest = SHA256.hash(data: Data("PersonalAssistant:session:\(userId)".utf8))
        return "pa-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    var currentUserId: String { auth.userId.isEmpty ? Self.legacyUserId : auth.userId }
    var currentSessionId: String { Self.sessionId(for: currentUserId) }

    enum SettingsKeys {
        static let openVoiceprintEnroll = "pa.settings.open_voiceprint_enroll"
        static let legacyResetVoiceprint = "pa.settings.reset_voiceprint"
        static let legacyEnrollHeadsetVoiceprint = "pa.settings.enroll_headset_voiceprint"
        static let voiceprintEnabled = "pa.settings.voiceprint_enabled"
        static let disableVoiceprintLegacy = "pa.settings.disable_voiceprint"
        static let legacyLoginState = "pa.settings.login_state"
        static let accountDisplay = "pa.account_display"
        static let actionLogout = "pa.settings.action_logout"
        static let voiceprintStatus = "pa.voiceprint_status"
        static let logServerEnabled = "pa.log_server_enabled"
        static let preferPhoneMic = "pa.prefer_phone_mic"
        static let installInitialized = "pa.install_initialized"
    }

    let log: AppLog
    let auth: SessionAuth
    let engine: VoiceEngine
    let logServer: LogHTTPServer
    let live = VoiceLiveModel()

    @Published var isLoggedIn = false
    @Published var freshInstallResetDone = true
    @Published var hasVoiceprint = false
    @Published var showEnrollment = false
    @Published var filledSlots: Set<VoiceprintStore.Slot> = []
    @Published var voiceprintEnabled = true
    @Published var micGranted = false
    @Published var micDenied = false
    @Published var isRestoringHistory = false
    @Published var voiceRunning = false
    @Published var voiceState = "stopped"
    @Published var turns: [ChatTurn] = []
    @Published var enrollMessage = ""
    @Published var isEnrolling = false
    @Published var notice = ""

    private var logServerRunning = false
    private var assistantTurnID: UUID?
    private var pendingAssistantText: String?
    private var assistantFlushTask: Task<Void, Never>?
    private var didBootstrap = false
    private var pendingWebCookieReset = false
    private var freshResetStarted = false
    private var didRestoreHistory = false
    private var startTask: Task<Bool, Never>?
    private var startRetryCount = 0
    private var appActive = true
    private var backgroundTurnActive = false
    private var backgroundTurnID: UIBackgroundTaskIdentifier = .invalid
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let defaults = UserDefaults.standard
        let log = AppLog()
        self.log = log
        self.auth = SessionAuth(log: log)
        self.engine = VoiceEngine(log: log)
        self.logServer = LogHTTPServer(log: log)
        logServer.turnsProvider = { [weak self] in
            DispatchQueue.main.sync {
                guard let self else { return [] }
                return MainActor.assumeIsolated {
                    self.turns.map { ["role": $0.role == .user ? "user" : "assistant", "text": $0.text] }
                }
            }
        }
        // Fresh install: clear any surviving Keychain/WKWebView session so the app starts at the Keycloak login gate.
        // Upgrades from earlier builds have other pa.* preferences, so never treat them as fresh installs.
        let hasExistingAppData = defaults.dictionaryRepresentation().keys.contains {
            $0.hasPrefix("pa.") && $0 != SettingsKeys.legacyLoginState && $0 != SettingsKeys.accountDisplay
        }
        if !defaults.bool(forKey: SettingsKeys.installInitialized) {
            defaults.set(true, forKey: SettingsKeys.installInitialized)
            if !hasExistingAppData {
                self.auth.clear()
                // M1.7.21: web cookie cleanup runs before LoginGateView mounts (clearing concurrently with the first WKWebView load blanks the page).
                pendingWebCookieReset = true
                freshInstallResetDone = false
                defaults.removeObject(forKey: SettingsKeys.accountDisplay)
                log.log("APP: fresh install -> session cleared, web cookie reset pending")
            } else {
                log.log("APP: upgrade -> keep session")
            }
        }
        // Migrate legacy "取消声纹识别" (disable flag) to "声纹识别" (enable flag).
        if defaults.object(forKey: SettingsKeys.voiceprintEnabled) == nil {
            let enabled = defaults.object(forKey: SettingsKeys.disableVoiceprintLegacy) == nil ? true : !defaults.bool(forKey: SettingsKeys.disableVoiceprintLegacy)
            defaults.set(enabled, forKey: SettingsKeys.voiceprintEnabled)
            defaults.removeObject(forKey: SettingsKeys.disableVoiceprintLegacy)
        }
        defaults.removeObject(forKey: "pa.session_id")
        defaults.removeObject(forKey: SettingsKeys.legacyLoginState)
        self.isLoggedIn = !auth.cookieHeader.isEmpty
        self.hasVoiceprint = VoiceprintStore.hasVoiceprint
        self.voiceprintEnabled = defaults.bool(forKey: SettingsKeys.voiceprintEnabled)
        self.micGranted = AudioUtil.isMicGranted
        self.micDenied = AudioUtil.isMicDenied
        setupEngineCallbacks()
        if isLoggedIn {
            syncAccountDisplay(loggedIn: true)
        } else {
            defaults.removeObject(forKey: SettingsKeys.accountDisplay)
        }
        syncVoiceprintStatus()
        auth.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.refreshAuthState() }
        }.store(in: &cancellables)
        log.log("APP: coordinator init loggedIn=\(isLoggedIn) user=\(currentUserId) hasVoiceprint=\(hasVoiceprint) voiceprintEnabled=\(voiceprintEnabled) sessionId=\(currentSessionId.prefix(12))…")
    }

    private func syncAccountDisplay(loggedIn: Bool) {
        let defaults = UserDefaults.standard
        if loggedIn {
            defaults.set(currentUserId, forKey: SettingsKeys.accountDisplay)
        } else {
            defaults.removeObject(forKey: SettingsKeys.accountDisplay)
        }
    }

    private func syncVoiceprintStatus() {
        let defaults = UserDefaults.standard
        let slots = VoiceprintStore.filledSlots()
        let slotSet = Set(slots)
        if filledSlots != slotSet { filledSlots = slotSet }
        let phone = slots.filter { $0 == .phone1 || $0 == .phone2 }.count
        let headset = slotSet.contains(.headset) ? 1 : 0
        let status: String
        if phone == 0 && headset == 0 {
            status = "未注册"
        } else if headset > 0 {
            status = "已注册（手机麦 \(phone)/2 · 耳机麦 1/1）"
        } else {
            status = "已注册（手机麦 \(phone)/2）"
        }
        if defaults.string(forKey: SettingsKeys.voiceprintStatus) != status {
            defaults.set(status, forKey: SettingsKeys.voiceprintStatus)
        }
    }

    private func setupEngineCallbacks() {
        engine.onState = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.voiceState = state
                if state != "listening" { self.live.liveTranscript = "" }
                if state == "listening" { self.live.liveTranscript = "" }
                if state == "stopped" {
                    self.voiceRunning = false
                    self.live.level = 0
                }
            }
        }
        engine.onUserText = { [weak self] text in
            Task { @MainActor in
                self?.live.liveTranscript = ""
                self?.addUserTurn(text)
            }
        }
        engine.onPartial = { [weak self] text in
            Task { @MainActor in self?.live.liveTranscript = text }
        }
        engine.onLevel = { [weak self] level in
            Task { @MainActor in self?.live.level = level }
        }
        engine.onText = { [weak self] text in
            Task { @MainActor in self?.updateAssistantTurn(text) }
        }
        engine.onSessionId = { [weak self] sid in
            Task { @MainActor in
                self?.log.log("APP: server session ready id=\(sid.prefix(12))…")
            }
        }
        engine.onTurnFinished = { [weak self] in
            Task { @MainActor in self?.handleTurnFinished() }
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

    func performFreshInstallResetIfNeeded() async {
        guard pendingWebCookieReset else {
            freshInstallResetDone = true
            return
        }
        guard !freshResetStarted else { return }
        freshResetStarted = true
        await SessionAuth.clearWebCookies()
        pendingWebCookieReset = false
        log.log("APP: fresh install -> web cookies cleared")
        refreshAuthState()
        freshInstallResetDone = true
    }

    // M1.7.23: identity must be resolved before any engine start / history call; the platform rejects (403 Not allowed) non-admin requests whose path user_id differs from the signed-in account.
    func ensureIdentityReady() async {
        if isLoggedIn && auth.userId.isEmpty {
            await auth.resolveUserIdIfNeeded()
            refreshAuthState()
        }
        if voiceRunning {
            engine.updateIdentity(userId: currentUserId, cookie: auth.cookieHeader, sessionId: currentSessionId)
        }
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        refreshAuthState()
        refreshMicState()
        log.log("APP: bootstrap loggedIn=\(isLoggedIn) hasVoiceprint=\(hasVoiceprint) voiceprintEnabled=\(voiceprintEnabled) micGranted=\(micGranted) micDenied=\(micDenied)")
        log.log("APP: locale preferred=\(Locale.preferredLanguages.joined(separator: ",")) bundleLoc=\(Bundle.main.preferredLocalizations.joined(separator: ","))")
        Task {
            await ensureIdentityReady()
            await applySystemSettings()
            await startVoiceIfReady()
            await restoreHistoryIfNeeded()
        }
    }

    func applySystemSettings() async {
        let defaults = UserDefaults.standard
        // Legacy destructive toggles removed from Settings.bundle; clear any stale true value.
        if defaults.bool(forKey: SettingsKeys.legacyResetVoiceprint) {
            defaults.set(false, forKey: SettingsKeys.legacyResetVoiceprint)
        }
        if defaults.bool(forKey: SettingsKeys.legacyEnrollHeadsetVoiceprint) {
            defaults.set(false, forKey: SettingsKeys.legacyEnrollHeadsetVoiceprint)
        }
        if defaults.bool(forKey: SettingsKeys.openVoiceprintEnroll) {
            defaults.set(false, forKey: SettingsKeys.openVoiceprintEnroll)
            log.log("SETTINGS: voiceprint enroll page requested from system Settings")
            if isLoggedIn {
                showEnrollment = true
            } else {
                log.log("SETTINGS: voiceprint enroll page skipped (not logged in)")
            }
        }
        if defaults.bool(forKey: SettingsKeys.actionLogout) {
            defaults.set(false, forKey: SettingsKeys.actionLogout)
            log.log("SETTINGS: logout requested from system Settings")
            await logout()
        }
        if isLoggedIn {
            if defaults.string(forKey: SettingsKeys.accountDisplay) != currentUserId {
                defaults.set(currentUserId, forKey: SettingsKeys.accountDisplay)
            }
        } else if defaults.object(forKey: SettingsKeys.accountDisplay) != nil {
            defaults.removeObject(forKey: SettingsKeys.accountDisplay)
        }
        log.log("SETTINGS: loggedIn=\(isLoggedIn)")
        let wantLogServer = defaults.bool(forKey: SettingsKeys.logServerEnabled)
        if wantLogServer != logServerRunning {
            log.log("SETTINGS: log server -> \(wantLogServer) (from system Settings)")
            setLogServer(wantLogServer)
        }
        engine.setPreferBuiltInMic(defaults.bool(forKey: SettingsKeys.preferPhoneMic))
        let vpEnabled = defaults.bool(forKey: SettingsKeys.voiceprintEnabled)
        if vpEnabled != voiceprintEnabled {
            voiceprintEnabled = vpEnabled
            log.log("SETTINGS: voiceprint recognition -> \(vpEnabled ? "on" : "off")")
        }
        engine.setVoiceprintEnabled(vpEnabled)
    }

    private func refreshMicState() {
        micGranted = AudioUtil.isMicGranted
        micDenied = AudioUtil.isMicDenied
    }

    func restoreHistoryIfNeeded() async {
        guard !didRestoreHistory else { return }
        await ensureIdentityReady()
        guard !auth.cookieHeader.isEmpty, VoiceprintStore.hasVoiceprint || !voiceprintEnabled else { return }
        didRestoreHistory = true
        let snapshot = turns
        let sid = currentSessionId
        isRestoringHistory = true
        defer { isRestoringHistory = false }
        log.log("HISTORY: restore requested sessionId=\(sid.prefix(12))…")
        guard let result = await ChatHistoryStore.fetch(baseURL: Self.baseURL, cookie: auth.cookieHeader, userId: currentUserId, sessionId: sid, log: log) else {
            log.log("HISTORY: restore failed or empty (will retry on next active)")
            didRestoreHistory = false
            return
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
            if logged && notice == "已退出登录，请重新登录" { notice = "" }
            log.log("APP: auth state changed loggedIn=\(logged) user=\(currentUserId)")
        }
        syncAccountDisplay(loggedIn: logged)
        let has = VoiceprintStore.hasVoiceprint
        if has != hasVoiceprint {
            hasVoiceprint = has
            log.log("APP: voiceprint state changed hasVoiceprint=\(has)")
        }
        syncVoiceprintStatus()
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
            appActive = true
            log.log("APP: scene active")
            PersonalAssistantShortcuts.updateAppShortcutParameters()
            refreshMicState()
            startRetryCount = 0
            Task {
                await ensureIdentityReady()
                await applySystemSettings()
                await startVoiceIfReady()
                await restoreHistoryIfNeeded()
            }
        case .background:
            appActive = false
            log.log("APP: scene background")
            if logServerRunning {
                log.log("APP: log server stopped on background")
                setLogServer(false)
            }
            if voiceRunning && engine.hasInFlightTurn() {
                backgroundTurnActive = true
                backgroundTurnID = UIApplication.shared.beginBackgroundTask(withName: "pa.turn.background") { [weak self] in
                    Task { @MainActor in
                        guard let self else { return }
                        self.log.log("APP: background turn expired")
                        self.engine.abortBackgroundContinuation()
                        self.endBackgroundTaskIfNeeded()
                    }
                }
                log.log("APP: background continuation requested bgTask=\(backgroundTurnID.rawValue)")
                Task { await engine.suspendForBackgroundKeepingTurn() }
            } else {
                backgroundTurnActive = false
                endBackgroundTaskIfNeeded()
                Task { await stopVoice(reason: "background") }
            }
        default:
            break
        }
    }

    private func handleTurnFinished() {
        endBackgroundTaskIfNeeded()
        let wasBackgroundTurn = backgroundTurnActive
        backgroundTurnActive = false
        let completedInBackground = engine.consumeBackgroundTurnCompleted()
        if (wasBackgroundTurn || completedInBackground), appActive, voiceRunning, engine.isSuspended() {
            engine.resumeIfSuspended(reason: "foreground: background turn done")
        } else if !completedInBackground, !appActive {
            Task { await stopVoice(reason: "background after turn") }
        }
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTurnID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTurnID)
        backgroundTurnID = .invalid
    }

    func startVoiceIfReady() async {
        await ensureIdentityReady()
        if voiceRunning {
            if voiceState == "suspended" {
                engine.resumeIfSuspended(reason: "foreground")
            }
            return
        }
        if isEnrolling { return }
        guard !auth.cookieHeader.isEmpty else { return }
        let templates = VoiceprintStore.loadTemplates()
        guard templates != nil || !voiceprintEnabled else { return }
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
            let sid = self.currentSessionId
            let ok = await self.engine.start(baseURL: Self.baseURL, cookie: self.auth.cookieHeader, userId: self.currentUserId, sessionId: sid, ownerTemplates: templates)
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
        guard voiceRunning || voiceState != "stopped" else {
            await engine.stop()
            return
        }
        await engine.stop()
        voiceRunning = false
        voiceState = "stopped"
        live.level = 0
        live.liveTranscript = ""
        log.log("APP: voice stopped (\(reason))")
    }

    func requestOpenVoiceprintEnrollment(source: String) {
        log.log("APP: quick action open voiceprint enrollment (\(source)) loggedIn=\(isLoggedIn) hasVoiceprint=\(hasVoiceprint)")
        showEnrollment = true
    }

    func requestStartFromVocalShortcut() {
        log.log("APP: vocal shortcut triggered")
        notice = "已通过语音快捷指令启动"
        Task { await startVoiceIfReady() }
    }

    func replaySpeech(for turn: ChatTurn) {
        guard turn.role == .assistant else { return }
        guard !isEnrolling else {
            notice = "正在注册声纹，请稍候"
            log.log("APP: replay skipped isEnrolling")
            return
        }
        if engine.replaySpeech(from: turn.text) {
            log.log("APP: replay started voiceRunning=\(voiceRunning) state=\(voiceState)")
        } else {
            log.log("APP: replay not started voiceRunning=\(voiceRunning) state=\(voiceState)")
        }
    }

    // Slot-based enrollment: the selected slot is overwritten only after a successful recording; failure keeps the old template.
    func enrollSlot(_ slot: VoiceprintStore.Slot) async {
        guard !isEnrolling else { return }
        isEnrolling = true
        enrollMessage = "准备录音…"
        notice = ""
        defer { isEnrolling = false }
        if !voiceRunning {
            let sid = currentSessionId
            let ok = await engine.start(baseURL: Self.baseURL, cookie: auth.cookieHeader, userId: currentUserId, sessionId: sid, ownerTemplates: nil)
            voiceRunning = ok
            guard ok else {
                enrollMessage = "语音引擎启动失败"
                return
            }
        }
        enrollMessage = "正在录音，请朗读上面这段话…"
        let mic: VoiceEngine.EnrollmentMic = slot == .headset ? .headset : .phone
        guard let templates = await engine.recordEnrollmentSample(mic: mic), let template = templates.first,
              template.count == VoiceprintStore.dimension else {
            enrollMessage = slot == .headset
                ? "录制失败：请连接蓝牙耳机并关闭「蓝牙耳机时使用手机麦克风」后重试（原声纹未变）"
                : "录制失败：需使用手机内置麦克风，连接蓝牙耳机时请打开「蓝牙耳机时使用手机麦克风」或断开耳机（原声纹未变）"
            log.log("APP: voiceprint slot failed slot=\(slot.rawValue) (kept existing)")
            return
        }
        guard VoiceprintStore.saveTemplate(template, slot: slot) else {
            enrollMessage = "声纹保存失败（原声纹未变）"
            log.log("APP: voiceprint slot save failed slot=\(slot.rawValue)")
            return
        }
        let merged = VoiceprintStore.loadTemplates() ?? [template]
        hasVoiceprint = true
        engine.updateOwnerTemplates(merged)
        syncVoiceprintStatus()
        enrollMessage = ""
        showEnrollment = false
        notice = "已保存到「\(slot.title)」"
        log.log("APP: voiceprint slot saved slot=\(slot.rawValue) filled=\(VoiceprintStore.filledSlots().map { $0.rawValue }.joined(separator: ",")) templates=\(merged.count) dim=\(VoiceprintStore.dimension)")
    }

    func clearVoiceprint() async {
        await stopVoice(reason: "clear voiceprint")
        VoiceprintStore.delete()
        hasVoiceprint = false
        showEnrollment = false
        engine.updateOwnerTemplates(nil)
        syncVoiceprintStatus()
        log.log("APP: owner voiceprint deleted")
    }

    func logout() async {
        // Clear WKWebView cookies before flipping isLoggedIn so the login gate loads a clean Keycloak flow.
        showEnrollment = false
        await SessionAuth.clearWebCookies()
        auth.clear()
        isLoggedIn = false
        syncAccountDisplay(loggedIn: false)
        notice = ""
        log.log("APP: logout: session and web cookies cleared")
        await stopVoice(reason: "logout")
        log.log("APP: logged out")
    }

    func setLogServer(_ enabled: Bool) {
        if enabled {
            do {
                try logServer.start()
                logServerRunning = true
                let ip = LogHTTPServer.localIPAddress() ?? "127.0.0.1"
                let ip6 = LogHTTPServer.localIPv6Address().map { "http://[\($0)]:8787/" } ?? "none"
                log.log("APP: log server started http://\(ip):8787/ ipv6=\(ip6)")
            } catch {
                logServerRunning = false
                notice = "日志服务启动失败：\(error.localizedDescription)"
                log.log("APP: log server start error \(error.localizedDescription)")
            }
        } else {
            logServer.stop()
            logServerRunning = false
            log.log("APP: log server stopped")
        }
    }
}
