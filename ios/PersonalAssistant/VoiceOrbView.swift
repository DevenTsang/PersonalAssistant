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
            let amp = active ? max(0.08, CGFloat(level)) : 0.05
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [accent.opacity(0.38), accent.opacity(0.0)],
                            center: .center,
                            startRadius: 10,
                            endRadius: 170
                        )
                    )
                    .frame(width: 320, height: 320)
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
                        style: StrokeStyle(lineWidth: 4, lineCap: .round)
                    )
                    .frame(width: 264, height: 264)
                    .rotationEffect(.degrees(reduceMotion ? 0 : t * 28))

                Circle()
                    .trim(from: 0.05, to: 0.55)
                    .stroke(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 232, height: 232)
                    .rotationEffect(.degrees(reduceMotion ? 0 : -t * 18))

                Circle()
                    .fill(Color.white.opacity(0.06))
                    .overlay(Circle().stroke(accent.opacity(0.45), lineWidth: 1))
                    .frame(width: 176, height: 176)

                HStack(alignment: .center, spacing: 6) {
                    ForEach(0..<5, id: \.self) { index in
                        let weights: [CGFloat] = [0.45, 0.75, 1.0, 0.72, 0.5]
                        let wave = reduceMotion ? 1.0 : (0.72 + 0.28 * sin(t * 3.2 + Double(index) * 0.9))
                        let height = 10 + amp * 58 * weights[index] * CGFloat(wave)
                        Capsule()
                            .fill(accent)
                            .frame(width: 7, height: height)
                            .opacity(active ? 1 : 0.45)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: level)
            }
            .frame(width: 300, height: 300)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("语音状态：\(MateTheme.statusTitle(for: state))")
    }
}
