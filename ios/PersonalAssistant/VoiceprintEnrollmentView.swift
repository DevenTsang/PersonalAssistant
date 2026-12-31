import SwiftUI

struct VoiceprintEnrollmentView: View {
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
                VStack(alignment: .leading, spacing: 14) {
                    Text("机主声纹注册")
                        .font(.title2.weight(.bold))

                    Text("按下面这段话朗读一次即可注册。声纹仅保存在本机、不上传服务器、不保存音频；仅机主声音通过门控后才会上送语音识别文本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(AppCoordinator.enrollmentPassage)
                        .font(.body)
                        .lineSpacing(4)
                        .textSelection(.enabled)

                    Toggle("我同意采集并仅在本机保存声纹", isOn: $consent)
                        .tint(MateTheme.accentDeep)

                    if app.micDenied && !app.micGranted {
                        Text("麦克风未授权：请到 设置 → Mate → 麦克风 开启")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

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

                    if !app.notice.isEmpty {
                        Text(app.notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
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
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
        }
    }
}
