import SwiftUI

struct RootView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if !app.isLoggedIn {
                LoginGateView()
            } else if app.hasVoiceprint || !app.voiceprintEnabled {
                MainVoiceView()
            } else {
                VoiceprintEnrollmentView()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            app.handleScenePhase(phase)
        }
        .task {
            app.bootstrap()
        }
    }
}

// M1.7.13: logged-out first screen is the Keycloak login flow itself (no welcome page, no sheet).
struct LoginGateView: View {
    @EnvironmentObject var app: AppCoordinator

    var body: some View {
        NavigationStack {
            WebLoginView(url: URL(string: AppCoordinator.baseURL + "/auth/login/keycloak")!) {
                Task {
                    await app.auth.captureCookies()
                    app.refreshAuthState()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("登录 Mate")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
