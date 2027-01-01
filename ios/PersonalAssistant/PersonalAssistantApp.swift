import AppIntents
import SwiftUI

@main
@MainActor
struct PersonalAssistantApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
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
