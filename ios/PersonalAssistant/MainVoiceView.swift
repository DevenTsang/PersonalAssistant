import SwiftUI

struct MainVoiceView: View {
    @EnvironmentObject var app: AppCoordinator

    private var statusText: String {
        switch app.voiceState {
        case "listening": return "正在聆听…可直接说话，无需唤醒词"
        case "finalizing": return "正在识别…"
        case "thinking": return "正在思考…"
        case "speaking": return "正在播报…开口可打断"
        case "enrolling": return "声纹注册中…"
        case "suspended": return "已暂停，等待恢复"
        case "idle": return "待机"
        default: return "已停止"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    Text(statusText)
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            if app.turns.isEmpty {
                                Text("请直接说话，例如「介绍一下深圳」或「今天天气怎么样」")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.top, 60)
                            }
                            ForEach(app.turns) { turn in
                                BubbleView(turn: turn)
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding()
                    }
                    .onChange(of: app.turns.count) { _, _ in
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                    .onChange(of: app.turns.last?.text) { _, _ in
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        if app.voiceRunning {
                            Task { await app.stopVoice(reason: "user") }
                        } else {
                            Task { await app.startVoiceIfReady() }
                        }
                    } label: {
                        Label(app.voiceRunning ? "停止语音" : "开始对话", systemImage: app.voiceRunning ? "stop.fill" : "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle("PersonalAssistant")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        app.showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("设置")
                }
            }
            .sheet(isPresented: $app.showSettings) {
                SettingsView().environmentObject(app)
            }
            .onAppear {
                Task { await app.startVoiceIfReady() }
            }
        }
    }

    private var statusColor: Color {
        switch app.voiceState {
        case "listening": return .green
        case "thinking", "finalizing": return .orange
        case "speaking": return .blue
        case "enrolling": return .purple
        case "suspended": return .yellow
        default: return .gray
        }
    }
}

struct BubbleView: View {
    let turn: ChatTurn

    var body: some View {
        HStack {
            if turn.role == .user { Spacer(minLength: 40) }
            Text(turn.text)
                .padding(10)
                .background(turn.role == .user ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .textSelection(.enabled)
            if turn.role == .assistant { Spacer(minLength: 40) }
        }
    }
}
