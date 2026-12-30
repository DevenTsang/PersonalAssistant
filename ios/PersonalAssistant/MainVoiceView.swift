import SwiftUI
import UIKit

struct MainVoiceView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var autoFollow = true
    @State private var isNearBottom = true
    @State private var followTask: Task<Void, Never>?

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

            Group {
                if app.turns.isEmpty {
                    emptyState
                } else {
                    conversation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .top) {
            statusPill
                .padding(.top, 8)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            FloatingVoiceButton(live: app.live)
                .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            Task { await app.restoreHistoryIfNeeded() }
            Task { await app.startVoiceIfReady() }
        }
        .onChange(of: app.voiceState) { _, newState in
            triggerHaptic(for: newState)
        }
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(MateTheme.statusColor(for: app.voiceState))
                .frame(width: 6, height: 6)
            Text(MateTheme.statusTitle(for: app.voiceState))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("语音状态：\(MateTheme.statusTitle(for: app.voiceState))")
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 8)
            MateMark(size: 64)
            Text("有什么可以帮你？")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.94))
            LiveTranscriptText(live: app.live, hint: MateTheme.statusHint(for: app.voiceState))
            if app.isRestoringHistory {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white.opacity(0.7))
                    Text("正在加载对话…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.top, 4)
            }
            if !app.micGranted {
                VStack(spacing: 8) {
                    Text(app.micDenied ? "麦克风权限已被拒绝，请在系统设置中开启" : "需要麦克风权限才能开始对话")
                        .font(.caption)
                        .foregroundStyle(.orange.opacity(0.95))
                        .multilineTextAlignment(.center)
                    Button(app.micDenied ? "去设置开启" : "授权麦克风") {
                        if app.micDenied {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } else {
                            Task {
                                await app.requestMicPermission()
                                await app.startVoiceIfReady()
                            }
                        }
                    }
                    .buttonStyle(.glassProminent)
                    .tint(MateTheme.accentDeep)
                }
                .padding(.top, 6)
            }
            if !app.notice.isEmpty {
                Text(app.notice)
                    .font(.caption)
                    .foregroundStyle(.orange.opacity(0.92))
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 56)
        .padding(.bottom, 116)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(app.turns) { turn in
                        TurnRow(turn: turn, onReplay: turn.role == .assistant ? { app.replaySpeech(for: turn) } : nil)
                    }
                    LiveTranscriptRow(live: app.live)
                    Color.clear.frame(height: 116).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.top, 56)
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                let visibleBottom = geometry.contentOffset.y + geometry.containerSize.height - geometry.contentInsets.bottom
                return geometry.contentSize.height - visibleBottom <= 160
            } action: { _, nearBottom in
                isNearBottom = nearBottom
                if nearBottom {
                    autoFollow = true
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { _ in
                        autoFollow = false
                    }
                    .onEnded { _ in
                        if isNearBottom {
                            autoFollow = true
                        }
                    }
            )
            .onChange(of: app.turns.count) { _, _ in
                autoFollow = true
                followTask?.cancel()
                DispatchQueue.main.async {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: app.turns.last?.text) { _, _ in
                scheduleFollow(proxy)
            }
        }
    }

    private func scheduleFollow(_ proxy: ScrollViewProxy) {
        guard autoFollow else { return }
        followTask?.cancel()
        followTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard !Task.isCancelled, autoFollow else { return }
            proxy.scrollTo("bottom", anchor: .bottom)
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

private struct LiveTranscriptText: View {
    @ObservedObject var live: VoiceLiveModel
    let hint: String

    var body: some View {
        if live.liveTranscript.isEmpty {
            Text(hint)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.58))
                .multilineTextAlignment(.center)
        } else {
            Text(live.liveTranscript)
                .font(.title3.weight(.medium))
                .foregroundStyle(.white.opacity(0.94))
                .multilineTextAlignment(.center)
                .lineLimit(3)
        }
    }
}

private struct LiveTranscriptRow: View {
    @ObservedObject var live: VoiceLiveModel

    var body: some View {
        if !live.liveTranscript.isEmpty {
            HStack {
                Text(live.liveTranscript)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.62))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
                Spacer(minLength: 40)
            }
        }
    }
}

private struct TurnRow: View {
    let turn: ChatTurn
    var onReplay: (() -> Void)? = nil

    var body: some View {
        if turn.role == .user {
            HStack {
                Spacer(minLength: 56)
                Text(turn.text)
                    .font(.body)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        LinearGradient(
                            colors: [MateTheme.accentDeep, MateTheme.tealDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            RichMessageView(text: turn.text, onReplay: onReplay)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct FloatingVoiceButton: View {
    @EnvironmentObject var app: AppCoordinator
    @ObservedObject var live: VoiceLiveModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var active: Bool {
        app.voiceState != "stopped"
    }

    private var buttonColors: [Color] {
        if active {
            return [MateTheme.listeningGreen.opacity(0.86), MateTheme.listeningGreenDeep.opacity(0.90)]
        }
        return [Color.white.opacity(0.12), Color.white.opacity(0.06)]
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(MateTheme.listeningGlow.opacity(active ? 0.32 : 0))
                .frame(width: 96, height: 96)
                .blur(radius: 18)
                .allowsHitTesting(false)

            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: buttonColors,
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                WaveformBars(live: live, state: app.voiceState, active: active, reduceMotion: reduceMotion)
            }
            .frame(width: 78, height: 78)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: Circle())
            .overlay(
                Circle()
                    .stroke(
                        active ? MateTheme.listeningGreenLight.opacity(0.90) : Color.white.opacity(0.16),
                        lineWidth: 1
                    )
            )
            .contentShape(Circle())
            .gesture(
                LongPressGesture(minimumDuration: 0.45, maximumDistance: 24)
                    .onEnded { _ in
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        openSystemSettings()
                    }
                    .exclusively(before: TapGesture().onEnded {
                        toggle()
                    })
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(active ? "语音运行中，轻点停止，长按打开系统设置" : "语音已停止，轻点开始，长按打开系统设置")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                toggle()
            }
            .accessibilityAction(named: Text("系统设置")) {
                openSystemSettings()
            }
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func toggle() {
        if active {
            Task { await app.stopVoice(reason: "user") }
        } else {
            Task { await app.startVoiceIfReady() }
        }
    }
}

private struct WaveformBars: View {
    @ObservedObject var live: VoiceLiveModel
    let state: String
    let active: Bool
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: reduceMotion || !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 5) {
                ForEach(0..<5, id: \.self) { index in
                    let weights: [CGFloat] = [0.42, 0.72, 1.0, 0.78, 0.48]
                    Capsule()
                        .fill(active ? Color.white.opacity(0.96) : Color.white.opacity(0.42))
                        .frame(width: 6, height: barHeight(index: index, time: t, weight: weights[index]))
                }
            }
            .animation(.easeOut(duration: 0.12), value: live.level)
        }
        .accessibilityHidden(true)
    }

    private func barHeight(index: Int, time: Double, weight: CGFloat) -> CGFloat {
        if !active {
            return 8 + 14 * weight
        }
        if state == "listening" {
            return 8 + CGFloat(live.level) * 28 * weight
        }
        let wave: Double
        if reduceMotion {
            wave = 0.6
        } else {
            wave = 0.55 + 0.45 * abs(sin(time * 3.2 + Double(index) * 0.8))
        }
        return 8 + 26 * weight * CGFloat(wave)
    }
}
