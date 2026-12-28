import AppIntents

private enum VocalShortcutLaunch {
    @MainActor
    static func trigger() {
        AppCoordinator.shared.requestStartFromVocalShortcut()
    }
}

struct StartVoiceAssistantIntent: AppIntent {
    static var title: LocalizedStringResource = "启动 Mate"
    static var description = IntentDescription("打开 Mate 并立即开始语音对话")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VocalShortcutLaunch.trigger()
        return .result()
    }
}

struct StartVoiceHelloIntent: AppIntent {
    static var title: LocalizedStringResource = "语音唤醒·你好"
    static var description = IntentDescription("通过 Vocal Shortcuts 用「你好」唤醒 Mate")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VocalShortcutLaunch.trigger()
        return .result()
    }
}

struct StartVoiceMayIntent: AppIntent {
    static var title: LocalizedStringResource = "语音唤醒·小May"
    static var description = IntentDescription("通过 Vocal Shortcuts 用「小May」唤醒 Mate")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VocalShortcutLaunch.trigger()
        return .result()
    }
}

struct StartVoiceMayMayIntent: AppIntent {
    static var title: LocalizedStringResource = "语音唤醒·小May小May"
    static var description = IntentDescription("通过 Vocal Shortcuts 用「小May小May」唤醒 Mate")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VocalShortcutLaunch.trigger()
        return .result()
    }
}

struct PersonalAssistantShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartVoiceAssistantIntent(),
            phrases: [
                "启动 \(.applicationName)",
                "打开 \(.applicationName) 语音助手",
            ],
            shortTitle: "启动 Mate",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StartVoiceHelloIntent(),
            phrases: ["你好 \(.applicationName)"],
            shortTitle: "语音唤醒·你好",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: StartVoiceMayIntent(),
            phrases: ["小May \(.applicationName)"],
            shortTitle: "语音唤醒·小May",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: StartVoiceMayMayIntent(),
            phrases: ["小May小May \(.applicationName)"],
            shortTitle: "语音唤醒·小May小May",
            systemImageName: "waveform"
        )
    }
}
