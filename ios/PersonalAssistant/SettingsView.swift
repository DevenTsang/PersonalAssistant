import SwiftUI

private struct WakeWordItem: Identifiable {
    var id: String { phrase }
    let phrase: String
    let action: String
    let note: String
}

struct SettingsView: View {
    @EnvironmentObject var app: AppCoordinator

    private let wakeWords: [WakeWordItem] = [
        WakeWordItem(phrase: "你好", action: "语音唤醒·你好", note: "常用问候语，注意可能更易被日常对话误触发"),
        WakeWordItem(phrase: "小May", action: "语音唤醒·小May", note: "读作“小梅”"),
        WakeWordItem(phrase: "小May小May", action: "语音唤醒·小May小May", note: "重复短语，识别更稳"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(wakeWords) { word in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(word.phrase)
                                .font(.headline)
                                .textSelection(.enabled)
                            Text("对应动作：\(word.action)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(word.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                    Text("配置步骤：\n1. 打开 iPhone 设置 → 辅助功能 → Vocal Shortcuts\n2. 点「添加动作」，分别选择「语音唤醒·你好」「语音唤醒·小May」「语音唤醒·小May小May」\n3. 为每条录入对应唤醒词，按提示朗读 3 次\n4. 锁屏或任意界面说出唤醒词，即可打开 Mate 并自动聆听\n「小May」读作“小梅”。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("后台唤醒（Vocal Shortcuts）")
                } footer: {
                    Text("Vocal Shortcuts 由系统设置管理，App 内不能自动开启或修改短语。")
                }

                Section("机主声纹") {
                    Text(app.hasVoiceprint ? "已保存到本机 Keychain（不随备份迁移，不上传服务器）" : "未注册")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(app.isEnrolling ? "注册中…" : "重新注册机主（3 段 × 3 秒）") {
                        Task { await app.enrollOwner() }
                    }
                    .disabled(app.isEnrolling)
                    if app.isEnrolling || !app.enrollMessage.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: Double(app.enrollProgress), total: 3)
                            Text("进度 \(app.enrollProgress)/3：\(app.enrollMessage)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("清除机主声纹", role: .destructive) {
                        Task { await app.clearVoiceprint() }
                    }
                    .disabled(!app.hasVoiceprint || app.isEnrolling)
                }

                Section("会话与登录") {
                    Button("重置会话") { app.resetSession() }
                    Button("清除登录", role: .destructive) {
                        Task { await app.logout() }
                    }
                    Text(app.auth.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("日志") {
                    Toggle("局域网日志下载", isOn: Binding(
                        get: { app.logServerRunning },
                        set: { app.setLogServer($0) }
                    ))
                    if app.logServerRunning {
                        Text(app.logServerURL)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Text("电脑与 iPhone 连同一 Wi-Fi，浏览器打开 \(app.logServerURL)latest 即可下载最新日志；Files App：我的 iPhone → Mate → Logs。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ShareLink("分享最新日志", item: app.log.latestLogURL)
                    NavigationLink("查看最近日志") {
                        LogDetailView(log: app.log)
                    }
                }

                if !app.notice.isEmpty {
                    Section {
                        Text(app.notice).font(.caption)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { app.showSettings = false }
                }
            }
        }
    }
}

struct LogDetailView: View {
    @ObservedObject var log: AppLog

    var body: some View {
        LogView(log: log)
            .padding()
            .navigationTitle("日志")
            .navigationBarTitleDisplayMode(.inline)
    }
}
