import SwiftUI

struct VoiceprintEnrollmentView: View {
    @EnvironmentObject var app: AppCoordinator
    @State private var consent = false
    @State private var selectedSlot: VoiceprintStore.Slot = .phone1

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
                    Text("声纹注册")
                        .font(.title2.weight(.bold))

                    Text("选择要注册的槽位，按下面这段话朗读一次；录制成功后才更新该槽位声纹，失败不影响已保存声纹。声纹仅保存在本机、不上传服务器、不保存音频。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    VStack(spacing: 8) {
                        ForEach(VoiceprintStore.Slot.allCases, id: \.self) { slot in
                            slotRow(slot)
                        }
                    }

                    Text(slotHint)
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

                    Button(app.isEnrolling ? "注册中…" : "录制并更新「\(selectedSlot.title)」") {
                        Task { await app.enrollSlot(selectedSlot) }
                    }
                    .disabled(!consent || !app.isLoggedIn || app.isEnrolling)
                    .buttonStyle(.glassProminent)
                    .tint(MateTheme.accentDeep)

                    if app.showEnrollment && app.hasVoiceprint {
                        Button("返回") {
                            app.notice = ""
                            app.showEnrollment = false
                        }
                            .buttonStyle(.bordered)
                            .disabled(app.isEnrolling)
                    }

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

    private var slotHint: String {
        selectedSlot == .headset
            ? "耳机麦：需连接蓝牙耳机并关闭「蓝牙耳机时使用手机麦克风」"
            : "手机麦：使用手机内置麦克风；连接蓝牙耳机时请打开「蓝牙耳机时使用手机麦克风」或断开耳机"
    }

    private func slotRow(_ slot: VoiceprintStore.Slot) -> some View {
        let selected = selectedSlot == slot
        let filled = app.filledSlots.contains(slot)
        return Button {
            selectedSlot = slot
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? MateTheme.accentDeep : Color.secondary)
                Text(slot.title)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Spacer()
                Text(filled ? "已录制" : "未录制")
                    .font(.caption)
                    .foregroundStyle(filled ? Color.green : Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? MateTheme.accentDeep.opacity(0.12) : Color(.tertiarySystemBackground))
            )
        }
        .buttonStyle(.plain)
        .disabled(app.isEnrolling)
    }
}
