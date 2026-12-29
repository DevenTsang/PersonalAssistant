import AppIntents
import SwiftUI

@main
@MainActor
struct PersonalAssistantApp: App {
    @StateObject private var app = AppCoordinator.shared

    init() {
        PersonalAssistantShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}
