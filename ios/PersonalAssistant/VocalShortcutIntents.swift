import AppIntents

struct StartVoiceAssistantIntent: AppIntent {
    static var title: LocalizedStringResource = "启动语音助手"
    static var description = IntentDescription("打开 PersonalAssistant 并立即开始语音对话")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppCoordinator.shared.requestStartFromVocalShortcut()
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
            shortTitle: "启动语音助手",
            systemImageName: "mic.fill"
        )
    }
}
