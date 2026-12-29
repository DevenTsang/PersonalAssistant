import SwiftUI

struct OnboardingView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var consent = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(.systemBackground),
                    Color(red: 0.08, green: 0.28, blue: 0.35).opacity(0.10),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 18) {
                    header

                    OnboardingCard(step: "01", title: "麦克风权限", icon: "mic.fill") {
                        HStack(spacing: 10) {
                            Image(systemName: app.micGranted ? "checkmark.circle.fill" : "waveform.badge.mic")
                                .foregroundStyle(app.micGranted ? .green : MateTheme.accentDeep)
                            Text(app.micGranted ? "已授权麦克风" : "需要麦克风权限才能进行语音对话与声纹注册")
                                .font(.callout)
                            Spacer()
                        }
                        if !app.micGranted {
                            Button("授权麦克风") {
                                Task { await app.requestMicPermission() }
                            }
                            .buttonStyle(.glassProminent)
                            .tint(MateTheme.accentDeep)
                        }
                    }

                    OnboardingCard(step: "02", title: "登录", icon: "person.crop.circle.badge.checkmark") {
                        Text(app.isLoggedIn ? "当前账号：\(AppCoordinator.userId)" : "未登录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if app.isLoggedIn {
                            Label("已登录", systemImage: "checkmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.green)
                        } else {
                            Button("登录") {
                                app.showLogin = true
                            }
                            .buttonStyle(.glassProminent)
                            .tint(MateTheme.accentDeep)
                        }
                    }

                    OnboardingCard(step: "03", title: "机主声纹注册", icon: "lock.shield.fill") {
                        Text("按下面这段话朗读一次即可注册。声纹仅保存在本机、不上传服务器、不保存音频；仅机主声音通过门控后才会上送语音识别文本。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(AppCoordinator.enrollmentPassage)
                            .font(.body)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                        Toggle("我同意采集并仅在本机保存声纹", isOn: $consent)
                            .tint(MateTheme.accentDeep)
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
                        .disabled(!consent || !app.isLoggedIn || app.isEnrolling)
                        .buttonStyle(.glassProminent)
                        .tint(MateTheme.accentDeep)
                        if app.hasVoiceprint {
                            Label("声纹已注册", systemImage: "checkmark.seal.fill")
                                .font(.callout)
                                .foregroundStyle(.green)
                        }
                    }

                    if !app.notice.isEmpty {
                        Text(app.notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.primary.opacity(0.05))
                            )
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            MateMark(size: 64)
            Text("Mate")
                .font(.system(size: 36, weight: .bold, design: .rounded))
            Text("你的端侧私人助理")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("前台免唤醒，只认机主声音；后台通过系统 Vocal Shortcuts 唤醒。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

private struct OnboardingCard<Content: View>: View {
    let step: String
    let title: String
    let icon: String
    let content: Content

    init(step: String, title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.step = step
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(step)
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundStyle(MateTheme.accentDeep)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(MateTheme.accentDeep.opacity(0.12)))
                Label(title, systemImage: icon)
                    .font(.headline)
                Spacer()
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}
