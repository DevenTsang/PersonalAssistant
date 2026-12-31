import SwiftUI

struct RootView: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if app.isLoggedIn && (app.hasVoiceprint || !app.voiceprintEnabled) {
                MainVoiceView()
            } else {
                OnboardingView()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            app.handleScenePhase(phase)
        }
        .task {
            app.bootstrap()
        }
        .sheet(isPresented: $app.showLogin) {
            LoginSheet().environmentObject(app)
        }
    }
}

struct LoginSheet: View {
    @EnvironmentObject var app: AppCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WebLoginView(url: URL(string: AppCoordinator.baseURL + "/login")!) {
                Task {
                    await app.auth.captureCookies()
                    app.refreshAuthState()
                    dismiss()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("登录 Mate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            await app.auth.captureCookies()
                            app.refreshAuthState()
                            dismiss()
                        }
                    }
                }
            }
        }
        .onDisappear {
            app.handleLoginSheetDismissed()
        }
    }
}
