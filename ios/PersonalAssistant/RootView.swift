import SwiftUI

struct RootView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if !app.isLoggedIn {
                if app.freshInstallResetDone {
                    LoginGateView()
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task { await app.performFreshInstallResetIfNeeded() }
                }
            } else if app.showHeadsetEnrollment && app.hasVoiceprint {
                VoiceprintEnrollmentView(headsetMode: true)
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
    @StateObject private var model = WebLoginModel()

    var body: some View {
        NavigationStack {
            ZStack {
                WebLoginView(url: URL(string: AppCoordinator.baseURL + "/auth/login/keycloak")!, model: model, log: app.log) { uid in
                    Task {
                        await app.auth.captureCookies(resolvedUserId: uid)
                        app.refreshAuthState()
                    }
                }
                .ignoresSafeArea(edges: .bottom)
                if let message = model.errorMessage {
                    VStack(spacing: 16) {
                        Text("登录页加载失败")
                            .font(.headline)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { model.retry() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
                }
            }
            .navigationTitle("登录 Mate")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
