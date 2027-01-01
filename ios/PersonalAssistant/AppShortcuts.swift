import UIKit

// M1.7.29: Home Screen quick action (long-press icon) -> scene delegate callbacks.
// SwiftUI owns the window; only the delegate class is provided (Apple UIApplicationDelegateAdaptor doc).
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = SceneDelegate.self
        }
        return configuration
    }
}

@MainActor
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    // Cold launch: the quick action arrives in connectionOptions.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem {
            handle(item, source: "cold launch")
        }
    }

    // Already running / resumed from background.
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(handle(shortcutItem, source: "foreground"))
    }

    private func handle(_ item: UIApplicationShortcutItem, source: String) -> Bool {
        guard item.type == AppCoordinator.quickActionEnrollVoiceprint else { return false }
        AppCoordinator.shared.requestOpenVoiceprintEnrollment(source: source)
        return true
    }
}
