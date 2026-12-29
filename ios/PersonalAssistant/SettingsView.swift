import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var showLoginSheet = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("你好小May")
                            .font(.headline)
                            .textSelection(.enabled)
                        Text("对应动作：你好小May")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("读作“你好小梅”。原“你好”“小May”已合并为这一个短语。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("小May小May")
                            .font(.headline)
                            .textSelection(.enabled)
                        Text("对应动作：小May小May")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("读作“小梅小梅”。重复短语识别更稳。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                    Text("配置步骤（路径 A：App 动作）：\n1. iPhone 设置 → 辅助功能 → 往下滑到“语音”分组 → 人声快捷指令\n2. 首次点“设置”→继续；已配置过点“添加操作”→继续\n3. 在“选取操作”页进入「App/应用」（或搜索 Mate）→ 选择 Mate\n4. 分别选择「你好小May」「小May小May」（添加两次），输入对应短语并按提示各朗读 3 次\n5. 锁屏或任意界面说“你好小May”或“小May小May”，即可打开 Mate 并自动聆听\n若在“选取操作”里看不到 Mate：先打开一次「快捷指令」App 搜索 Mate 确认动作已被系统索引，仍看不到请用路径 B。\n\n配置步骤（路径 B：系统「打开 App」兜底，不依赖 App Intents 索引）：\n人声快捷指令 → 添加操作 → 继续 → 选择系统「打开 App（打开应用）」→ 选择 Mate → 短语输入「你好小May」并朗读 3 次；再次添加同样选择 Mate，短语输入「小May小May」。Mate 打开后会自动进入聆听，唤醒效果等价。\n\n开启后状态栏会显示麦克风使用图标。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("后台唤醒（人声快捷指令）")
                } footer: {
                    Text("人声快捷指令由系统设置管理，App 内不能自动开启或修改短语。")
                }

                Section("机主声纹") {
                    Text(app.hasVoiceprint ? "已注册" : "未注册")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("请朗读下面这段话：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(AppCoordinator.enrollmentPassage)
                            .font(.body)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                    if app.isEnrolling {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在录音，请朗读上面这段话（读完停顿会自动结束）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if !app.enrollMessage.isEmpty {
                        Text(app.enrollMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button(app.isEnrolling ? "注册中…" : (app.hasVoiceprint ? "重新注册" : "注册声纹")) {
                        Task { await app.enrollOwner() }
                    }
                    .disabled(app.isEnrolling)
                }

                Section("账号") {
                    if app.isLoggedIn {
                        Text(AppCoordinator.userId)
                            .font(.body)
                            .textSelection(.enabled)
                        Button("退出登录", role: .destructive) {
                            Task { await app.logout() }
                        }
                    } else {
                        Button("登录") {
                            showLoginSheet = true
                        }
                    }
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
            .sheet(isPresented: $showLoginSheet) {
                LoginSheet().environmentObject(app)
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
