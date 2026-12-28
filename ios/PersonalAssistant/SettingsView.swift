import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var app: AppCoordinator

    var body: some View {
        NavigationStack {
            Form {
                Section("后台唤醒（Vocal Shortcuts）") {
                    Text("系统级本地唤醒，不需要 App 后台常驻监听。")
                        .font(.callout)
                    Text("配置步骤：\n1. 打开 iPhone 设置 → 辅助功能 → Vocal Shortcuts\n2. 添加动作 → 选择「启动语音助手」\n3. 录入触发短语（如「你好小助手」），按提示朗读 3 次\n4. 锁屏或任意界面说出短语，即可打开 App 并自动开始聆听")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Vocal Shortcuts 由系统设置管理，App 内不能自动开启或修改短语。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("机主声纹") {
                    Text(app.hasVoiceprint ? "已保存到本机 Keychain（不随备份迁移，不上传服务器）" : "未注册")
                        .font(.caption)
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
                        Text("电脑与 iPhone 连同一 Wi-Fi，浏览器打开 \(app.logServerURL)latest 即可下载最新日志；Files App：我的 iPhone → PersonalAssistant → Logs。")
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
