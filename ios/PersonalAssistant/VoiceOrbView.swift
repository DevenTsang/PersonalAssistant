import SwiftUI

struct VoiceOrbView: View {
    let state: String
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var active: Bool {
        switch state {
        case "listening", "speaking", "thinking", "finalizing", "enrolling":
            return true
        default:
            return false
        }
    }

    private var accent: Color {
        MateTheme.statusColor(for: state)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let amp = active ? max(0.05, CGFloat(level)) : 0.02
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accent.opacity(0.28 + 0.18 * amp), accent.opacity(0.0)],
                            center: .center,
                            startRadius: 10,
                            endRadius: 170
                        )
                    )
                    .frame(width: 300 + 40 * amp, height: 300 + 40 * amp)
                    .blur(radius: 18)

                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
                    .frame(width: 264, height: 264)

                Circle()
                    .trim(from: 0.02, to: 0.72)
                    .stroke(
                        AngularGradient(
                            colors: [accent.opacity(0.0), accent.opacity(0.95), MateTheme.mint, accent.opacity(0.0)],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 3 + 2 * amp, lineCap: .round)
                    )
                    .frame(width: 264, height: 264)
                    .rotationEffect(.degrees(reduceMotion ? 0 : t * 28))

                Circle()
                    .trim(from: 0.05, to: 0.55)
                    .stroke(Color.white.opacity(0.32), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 232, height: 232)
                    .rotationEffect(.degrees(reduceMotion ? 0 : -t * 18))

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accent.opacity(0.24 + 0.16 * amp), Color.white.opacity(0.04)],
                            center: .center,
                            startRadius: 4,
                            endRadius: 90
                        )
                    )
                    .overlay(Circle().stroke(accent.opacity(0.45), lineWidth: 1))
                    .frame(width: 176, height: 176)
            }
            .frame(width: 310, height: 310)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("语音状态：\(MateTheme.statusTitle(for: state))")
    }
}
