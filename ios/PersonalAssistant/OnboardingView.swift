import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var consent = false

    var body: some View {
        NavigationStack {
            Form {
                Section("PersonalAssistant") {
                    Text("端侧语音助手：前台免唤醒，仅识别机主声音；后台唤醒通过系统 Vocal Shortcuts 配置。")
                        .font(.callout)
                }
                Section("1. 麦克风权限") {
                    Text(app.micGranted ? "已授权" : "需要麦克风权限才能进行语音对话与声纹注册")
                        .foregroundStyle(app.micGranted ? .primary : .secondary)
                    Button("授权麦克风") {
                        Task { await app.requestMicPermission() }
                    }
                }
                Section("2. Keycloak 登录") {
                    Text(app.auth.summary)
                        .font(.caption)
                        .foregroundStyle(app.isLoggedIn ? .primary : .secondary)
                    Button("Keycloak 登录") { app.showLogin = true }
                    if app.isLoggedIn {
                        Text("已登录")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                Section("3. 机主声纹注册") {
                    Text("声纹仅在注册时提取 192 维特征并加密保存到本机 Keychain，不上传服务器、不保存音频。仅机主声音通过门控后才会上送语音识别文本。")
                        .font(.caption)
                    Toggle("我同意采集并仅在本机保存声纹", isOn: $consent)
                    Button(app.isEnrolling ? "注册中…" : "开始注册（3 段 × 3 秒）") {
                        Task { await app.enrollOwner() }
                    }
                    .disabled(!consent || !app.isLoggedIn || app.isEnrolling)
                    if app.isEnrolling || !app.enrollMessage.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: Double(app.enrollProgress), total: 3)
                            Text("进度 \(app.enrollProgress)/3：\(app.enrollMessage)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !app.notice.isEmpty {
                    Section {
                        Text(app.notice).font(.caption)
                    }
                }
            }
            .navigationTitle("开始使用")
        }
    }
}
