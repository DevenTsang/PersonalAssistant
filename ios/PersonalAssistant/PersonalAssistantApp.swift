import SwiftUI

@main
@MainActor
struct PersonalAssistantApp: App {
    @StateObject private var app = AppCoordinator.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}
