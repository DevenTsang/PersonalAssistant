import SwiftUI

@MainActor
final class ProbeModel: ObservableObject {
    let log = ProbeLog()
    private lazy var sse = SSEProbe(log: log)
    private lazy var speech = SpeechProbe(log: log)
    private lazy var tts = TTSProbe(log: log)
    private lazy var audio = AudioProbe(log: log)
    private lazy var kws = KWSProbe(log: log)
    private lazy var speaker = SpeakerProbe(log: log)
    private lazy var voice = VoiceLoopProbe(log: log)

    @Published var sseBusy = false
    @Published var asrRunning = false
    @Published var aecRunning = false
    @Published var kwsRunning = false
    @Published var speakerBusy = false
    @Published var sessionId = ""
    @Published var voiceRunning = false
    @Published var voiceState = "stopped"
    @Published var voiceText = ""
    @Published var voiceBusy = false
    @Published var backgroundWake = false

    init() {
        backgroundWake = UserDefaults.standard.bool(forKey: "pa.background_wake_enabled")
    }

    func setBackgroundWake(_ enabled: Bool) {
        backgroundWake = enabled
        UserDefaults.standard.set(enabled, forKey: "pa.background_wake_enabled")
        voice.setBackgroundWakeEnabled(enabled)
    }

    func voiceSetAppActive(_ active: Bool) {
        voice.setAppActive(active)
    }

    func runSSE(baseURL: String, cookie: String, userId: String, message: String) async {
        sseBusy = true
        let sid = await sse.run(baseURL: baseURL, cookie: cookie, userId: userId, message: message, sessionId: sessionId)
        if let sid { sessionId = sid }
        sseBusy = false
    }

    func speechCheck() async {
        await speech.check()
    }

    func speechStart() async {
        if aecRunning { aecStop() }
        if kwsRunning { kws.stop(); kwsRunning = false }
        await speech.start()
        asrRunning = true
    }

    func speechStop() async {
        await speech.stop()
        asrRunning = false
    }

    func ttsList() { tts.listVoices() }
    func ttsSpeak(_ text: String) { tts.speakTest(text: text) }
    func ttsWrite(_ text: String) { tts.writeTest(text: text) }

    func aecStart() {
        Task {
            if asrRunning { await speechStop() }
            if kwsRunning { kws.stop(); kwsRunning = false }
            guard audio.start() else {
                aecRunning = false
                return
            }
            aecRunning = true
            try? await Task.sleep(for: .seconds(1.5))
            audio.playTone()
        }
    }

    func toggleKWS() async {
        if kwsRunning {
            kws.stop()
            kwsRunning = false
            return
        }
        if aecRunning { aecStop() }
        if asrRunning { await speechStop() }
        if await kws.start() {
            kwsRunning = true
        }
    }

    func enrollSpeaker() async {
        await prepareSpeaker()
        speakerBusy = true
        await speaker.enroll()
        speakerBusy = false
    }

    func verifySpeaker() async {
        await prepareSpeaker()
        speakerBusy = true
        await speaker.verify()
        speakerBusy = false
    }

    private func prepareSpeaker() async {
        if kwsRunning { kws.stop(); kwsRunning = false }
        if aecRunning { aecStop() }
        if asrRunning { await speechStop() }
    }

    func aecTone() { audio.playTone() }

    func aecStop() {
        audio.stop()
        aecRunning = false
    }

    func toggleVoice(baseURL: String, cookie: String, userId: String) async {
        if voiceRunning {
            voiceBusy = true
            await voice.stop()
            voiceRunning = false
            voiceState = "stopped"
            voiceBusy = false
            return
        }
        if aecRunning { aecStop() }
        if kwsRunning { kws.stop(); kwsRunning = false }
        if asrRunning { await speechStop() }
        voiceBusy = true
        voice.onState = { [weak self] s in
            Task { @MainActor in self?.voiceState = s }
        }
        voice.onText = { [weak self] t in
            Task { @MainActor in self?.voiceText = t }
        }
        voice.onSessionId = { [weak self] sid in
            Task { @MainActor in self?.sessionId = sid }
        }
        voiceText = ""
        voice.setBackgroundWakeEnabled(backgroundWake)
        let ok = await voice.start(baseURL: baseURL, cookie: cookie, userId: userId, sessionId: sessionId)
        voiceRunning = ok
        if !ok {
            voiceState = "stopped"
            voiceText = ""
        }
        voiceBusy = false
    }

    func voiceEnroll() async {
        voiceBusy = true
        _ = await voice.enrollOwner()
        voiceBusy = false
    }
}

struct ContentView: View {
    @StateObject private var model = ProbeModel()
    @StateObject private var auth = SessionAuth()
    @Environment(\.scenePhase) private var scenePhase
    @State private var loginURL = "https://deventsang.dynv6.net:7902/login"
    @State private var baseURL = "https://deventsang.dynv6.net:7902"
    @State private var userId = "user@mate.local"
    @State private var message = "你好，请用三句话介绍你自己。"
    @State private var ttsText = "你好，我是你的个人语音助手。"
    @State private var showLogin = false

    var body: some View {
        NavigationStack {
            Form {
                Section("登录（Keycloak SSO）") {
                    Text(auth.summary)
                        .font(.caption)
                        .foregroundStyle(auth.cookieHeader.isEmpty ? .secondary : .primary)
                    HStack {
                        Button("Keycloak 登录") { showLogin = true }
                        Spacer()
                        Button("清除 Cookie", role: .destructive) { auth.clear() }
                            .disabled(auth.cookieHeader.isEmpty)
                    }
                    TextField("登录页 URL", text: $loginURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption)
                }

                Section("平台 /run_sse") {
                    TextField("Base URL", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("user_id（Keycloak 用户邮箱）", text: $userId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("消息", text: $message, axis: .vertical)
                    HStack {
                        Button(model.sseBusy ? "请求中..." : "SSE 测试") {
                            Task {
                                await model.runSSE(baseURL: baseURL, cookie: auth.cookieHeader, userId: userId, message: message)
                            }
                        }
                        .disabled(model.sseBusy || auth.cookieHeader.isEmpty)
                        Spacer()
                        Text(model.sessionId.isEmpty ? "session: -" : "session: \(model.sessionId.prefix(8))…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("SpeechAnalyzer / SpeechTranscriber (zh-CN)") {
                    HStack {
                        Button("检查可用性/资产") {
                            Task { await model.speechCheck() }
                        }
                        Spacer()
                        if model.asrRunning {
                            Button("停止转写", role: .destructive) {
                                Task { await model.speechStop() }
                            }
                        } else {
                            Button("开始转写") {
                                Task { await model.speechStart() }
                            }
                        }
                    }
                }

                Section("TTS (AVSpeechSynthesizer)") {
                    TextField("TTS 文本", text: $ttsText, axis: .vertical)
                    HStack {
                        Button("枚举中文语音") { model.ttsList() }
                        Spacer()
                        Button("speak") { model.ttsSpeak(ttsText) }
                        Spacer()
                        Button("write 测首包") { model.ttsWrite(ttsText) }
                    }
                }

                Section("音频会话 / AEC (VPIO)") {
                    Text(model.aecRunning ? "状态：运行中（点启动后 1.5s 自动播放 3s 测试音）" : "状态：已停止")
                        .font(.caption)
                        .foregroundStyle(model.aecRunning ? .primary : .secondary)
                    Button("启动 VPIO 并播放测试音") { model.aecStart() }
                        .disabled(model.aecRunning)
                    Button("再播放一次 440Hz 测试音") { model.aecTone() }
                        .disabled(!model.aecRunning)
                    if model.aecRunning {
                        Button("停止 AEC", role: .destructive) { model.aecStop() }
                    }
                }

                Section("唤醒 KWS (sherpa-onnx · 你好小助手)") {
                    Text(model.kwsRunning ? "状态：监听中（说「你好小助手」）" : "状态：已停止")
                        .font(.caption)
                        .foregroundStyle(model.kwsRunning ? .primary : .secondary)
                    Button(model.kwsRunning ? "停止唤醒监听" : "启动唤醒监听") {
                        Task { await model.toggleKWS() }
                    }
                }

                Section("声纹 CAM++ (sherpa-onnx)") {
                    Button("注册机主（录 3s）") {
                        Task { await model.enrollSpeaker() }
                    }
                    .disabled(model.speakerBusy)
                    Button("比对机主（录 3s）") {
                        Task { await model.verifySpeaker() }
                    }
                    .disabled(model.speakerBusy)
                    Text("embedding 仅内存保存，不入库；先注册再比对")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("M0.4 语音闭环（前台免唤醒 · 机主门控 · 后台唤醒）") {
                    Text("状态：\(model.voiceState)")
                        .font(.caption)
                        .foregroundStyle(model.voiceRunning ? .primary : .secondary)
                    Toggle("后台唤醒（切后台/锁屏后监听「你好小助手」）", isOn: Binding(
                        get: { model.backgroundWake },
                        set: { model.setBackgroundWake($0) }
                    ))
                    Button(model.voiceRunning ? "停止语音闭环" : "启动语音闭环") {
                        Task {
                            await model.toggleVoice(baseURL: baseURL, cookie: auth.cookieHeader, userId: userId)
                        }
                    }
                    .disabled(model.voiceBusy)
                    Button("闭环内注册机主（3s）") {
                        Task { await model.voiceEnroll() }
                    }
                    .disabled(!model.voiceRunning || model.voiceBusy || !(model.voiceState == "idle" || model.voiceState == "listening"))
                    if !model.voiceText.isEmpty {
                        Text(model.voiceText)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    Text("启动后无需唤醒词：先注册机主（3s，仅内存），之后直接说指令；仅机主声纹通过才上送。开启“后台唤醒”后切后台/锁屏保留 KWS，命中「你好小助手」进入对话；关闭则切后台释放音频会话，回前台自动恢复。后台期间麦克风指示常亮、耗电增加。需先完成 Keycloak 登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("日志") {
                    LogView(log: model.log)
                }
            }
            .navigationTitle("PA 探针 M0.4")
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    model.voiceSetAppActive(false)
                } else if newPhase == .active {
                    model.voiceSetAppActive(true)
                }
            }
            .sheet(isPresented: $showLogin) {
                NavigationStack {
                    WebLoginView(url: URL(string: loginURL) ?? URL(string: "https://deventsang.dynv6.net:7902/login")!) {
                        Task { await auth.captureCookies() }
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("Keycloak 登录")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showLogin = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                Task {
                                    await auth.captureCookies()
                                    showLogin = false
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
