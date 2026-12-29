import SwiftUI

enum MateTheme {
    static let accent = Color(red: 0.36, green: 0.78, blue: 1.0)
    static let accentDeep = Color(red: 0.16, green: 0.42, blue: 0.95)
    static let mint = Color(red: 0.42, green: 0.94, blue: 0.82)
    static let tealDeep = Color(red: 0.05, green: 0.45, blue: 0.42)

    static let textBody = Color(red: 0.867, green: 0.898, blue: 0.941)
    static let textHeading = Color(red: 0.949, green: 0.969, blue: 1.0)
    static let textEmphasis = Color(red: 1.0, green: 0.820, blue: 0.400)
    static let linkText = Color(red: 0.486, green: 0.784, blue: 1.0)
    static let inlineCodeText = Color(red: 0.490, green: 0.886, blue: 0.765)
    static let inlineCodeBackground = Color(red: 0.071, green: 0.188, blue: 0.184)
    static let textSecondary = Color(red: 0.667, green: 0.714, blue: 0.784)
    static let textList = Color(red: 0.835, green: 0.871, blue: 0.918)
    static let tableHeaderFill = Color(red: 0.078, green: 0.149, blue: 0.231)
    static let tableBorder = Color.white.opacity(0.12)
    static let ruleColor = Color.white.opacity(0.12)

    static let listeningGreen = Color(red: 0.059, green: 0.639, blue: 0.420)
    static let listeningGreenDeep = Color(red: 0.043, green: 0.498, blue: 0.357)
    static let listeningGreenLight = Color(red: 0.431, green: 0.906, blue: 0.718)
    static let listeningGlow = Color(red: 0.204, green: 0.827, blue: 0.600)

    static let background = LinearGradient(
        colors: [
            Color(red: 0.03, green: 0.05, blue: 0.10),
            Color(red: 0.04, green: 0.09, blue: 0.16),
            Color(red: 0.02, green: 0.06, blue: 0.08),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let cardFill = Color.white.opacity(0.06)
    static let cardStroke = Color.white.opacity(0.12)

    static func statusColor(for state: String) -> Color {
        switch state {
        case "listening": return listeningGlow
        case "finalizing", "thinking": return accent
        case "speaking": return Color(red: 0.62, green: 0.54, blue: 1.0)
        case "enrolling": return Color(red: 1.0, green: 0.64, blue: 0.38)
        case "suspended": return Color(red: 1.0, green: 0.78, blue: 0.30)
        case "idle": return Color.white.opacity(0.55)
        default: return Color.white.opacity(0.35)
        }
    }

    static func statusTitle(for state: String) -> String {
        switch state {
        case "listening": return "正在聆听"
        case "finalizing": return "正在识别"
        case "thinking": return "正在思考"
        case "speaking": return "正在播报"
        case "enrolling": return "声纹注册中"
        case "suspended": return "已暂停"
        case "idle": return "待机中"
        case "stopped": return "未运行"
        default: return "已停止"
        }
    }

    static func statusHint(for state: String) -> String {
        switch state {
        case "listening": return "直接说话，无需唤醒词"
        case "finalizing": return "正在整理你的话…"
        case "thinking": return "正在获取回答…"
        case "speaking": return "直接开口即可打断"
        case "enrolling": return "请朗读屏幕上的段落"
        case "suspended": return "等待音频恢复"
        case "idle": return "马上继续聆听…"
        case "stopped": return "轻点按钮开始对话"
        default: return "轻点按钮开始对话"
        }
    }
}

struct MateMark: View {
    var size: CGFloat = 36

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [MateTheme.accentDeep, MateTheme.tealDeep],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: "waveform")
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
