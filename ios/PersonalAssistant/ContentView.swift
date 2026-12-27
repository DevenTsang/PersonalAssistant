import SwiftUI

@MainActor
final class ProbeModel: ObservableObject {
    let log = ProbeLog()
    private lazy var sse = SSEProbe(log: log)
    private lazy var speech = SpeechProbe(log: log)
    private lazy var tts = TTSProbe(log: log)
    private lazy var audio = AudioProbe(log: log)

    @Published var sseBusy = false
    @Published var asrRunning = false
    @Published var aecRunning = false
    @Published var sessionId = ""

    func runSSE(baseURL: String, username: String, password: String, message: String) async {
        sseBusy = true
        let sid = await sse.run(baseURL: baseURL, username: username, password: password, message: message, sessionId: sessionId)
        if let sid { sessionId = sid }
        sseBusy = false
    }

    func speechCheck() async {
        await speech.check()
    }

    func speechStart() async {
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
        audio.start()
        aecRunning = true
    }

    func aecTone() { audio.playTone() }

    func aecStop() {
        audio.stop()
        aecRunning = false
    }
}

struct ContentView: View {
    @StateObject private var model = ProbeModel()
    @State private var baseURL = "https://deventsang.dynv6.net:7902"
    @State private var username = "deven"
    @State private var password = ""
    @State private var message = "你好，请用三句话介绍你自己。"
    @State private var ttsText = "你好，我是你的个人语音助手。"

    var body: some View {
        NavigationStack {
            Form {
                Section("平台 /run_sse") {
                    TextField("Base URL", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Basic 用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Basic 密码", text: $password)
                    TextField("消息", text: $message, axis: .vertical)
                    HStack {
                        Button(model.sseBusy ? "请求中..." : "SSE 测试") {
                            Task {
                                await model.runSSE(baseURL: baseURL, username: username, password: password, message: message)
                            }
                        }
                        .disabled(model.sseBusy || password.isEmpty)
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
                    HStack {
                        if model.aecRunning {
                            Button("停止 AEC", role: .destructive) { model.aecStop() }
                        } else {
                            Button("启动 VPIO") { model.aecStart() }
                        }
                        Spacer()
                        Button("播放 440Hz 测试音") { model.aecTone() }
                            .disabled(!model.aecRunning)
                    }
                }

                Section("声纹 CAM++ (M0.2)") {
                    Text("CAM++ / KWS 探针在 M0.2 接入 sherpa-onnx 后提供")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("日志") {
                    LogView(log: model.log)
                }
            }
            .navigationTitle("PA 探针 M0.1")
        }
    }
}
