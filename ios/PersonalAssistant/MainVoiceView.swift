import SwiftUI
import UIKit

struct MainVoiceView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            MateTheme.background.ignoresSafeArea()
            Circle()
                .fill(MateTheme.accent.opacity(0.16))
                .frame(width: 360, height: 360)
                .blur(radius: 80)
                .offset(x: -120, y: -260)
                .allowsHitTesting(false)
            Circle()
                .fill(MateTheme.mint.opacity(0.10))
                .frame(width: 320, height: 320)
                .blur(radius: 90)
                .offset(x: 140, y: 280)
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Group {
                    if app.turns.isEmpty {
                        emptyState
                    } else {
                        conversation
                    }
                }
                VoiceDock()
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $app.showSettings) {
            SettingsView().environmentObject(app)
        }
        .onAppear {
            Task { await app.startVoiceIfReady() }
        }
        .onChange(of: app.voiceState) { _, newState in
            triggerHaptic(for: newState)
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            MateMark(size: 34)
            Text("Mate")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Spacer()
            statusPill
            Button {
                app.showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(MateTheme.statusColor(for: app.voiceState))
                .frame(width: 7, height: 7)
            Text(MateTheme.statusTitle(for: app.voiceState))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.86))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 8)
            VoiceOrbView(state: app.voiceState, level: app.voiceLevel)
            Text(MateTheme.statusTitle(for: app.voiceState))
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
            Text(app.liveTranscript.isEmpty ? MateTheme.statusHint(for: app.voiceState) : app.liveTranscript)
                .font(app.liveTranscript.isEmpty ? .callout : .title3.weight(.medium))
                .foregroundStyle(app.liveTranscript.isEmpty ? Color.white.opacity(0.58) : Color.white.opacity(0.94))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(maxWidth: 320, minHeight: 44, alignment: .top)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: app.liveTranscript)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(app.turns) { turn in
                        TurnRow(turn: turn)
                    }
                    if !app.liveTranscript.isEmpty {
                        HStack {
                            Text(app.liveTranscript)
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.62))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Capsule().fill(Color.white.opacity(0.06)))
                            Spacer(minLength: 40)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .onChange(of: app.turns.count) { _, _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: app.turns.last?.text) { _, _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    private func triggerHaptic(for state: String) {
        switch state {
        case "listening":
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.6)
        case "speaking":
            UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.8)
        case "thinking", "finalizing":
            UISelectionFeedbackGenerator().selectionChanged()
        case "stopped":
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        default:
            break
        }
    }
}

private struct TurnRow: View {
    let turn: ChatTurn

    var body: some View {
        if turn.role == .user {
            HStack {
                Spacer(minLength: 48)
                Text(turn.text)
                    .font(.body)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(
                        LinearGradient(
                            colors: [MateTheme.accentDeep, MateTheme.tealDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack(alignment: .top, spacing: 10) {
                MateMark(size: 28)
                RichMessageView(text: turn.text)
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(MateTheme.cardFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(MateTheme.cardStroke, lineWidth: 0.5)
                    )
                    .textSelection(.enabled)
                Spacer(minLength: 16)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct VoiceDock: View {
    @EnvironmentObject var app: AppCoordinator

    private var buttonIcon: String {
        app.voiceRunning ? "stop.fill" : "mic.fill"
    }

    private var buttonTint: Color {
        app.voiceState == "speaking" ? Color.orange : MateTheme.accentDeep
    }

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                LevelBars(
                    level: app.voiceLevel,
                    active: app.voiceState == "listening" || app.voiceState == "speaking"
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(MateTheme.statusTitle(for: app.voiceState))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(MateTheme.statusHint(for: app.voiceState))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    toggle()
                } label: {
                    Image(systemName: buttonIcon)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.glassProminent)
                .tint(buttonTint)
                .buttonBorderShape(.circle)
                .accessibilityLabel(app.voiceRunning ? "停止语音" : "开始对话")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func toggle() {
        if app.voiceRunning {
            Task { await app.stopVoice(reason: "user") }
        } else {
            Task { await app.startVoiceIfReady() }
        }
    }
}

private struct LevelBars: View {
    let level: Float
    let active: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(0..<5, id: \.self) { index in
                let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.72, 0.5]
                let height = 6 + CGFloat(level) * 22 * weights[index]
                Capsule()
                    .fill(active ? MateTheme.mint : Color.white.opacity(0.35))
                    .frame(width: 3.5, height: max(4, height))
            }
        }
        .frame(width: 32, height: 30)
        .animation(.easeOut(duration: 0.12), value: level)
        .accessibilityHidden(true)
    }
}
