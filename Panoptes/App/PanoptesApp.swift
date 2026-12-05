import SwiftUI

@main
struct PanoptesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(model.auth)
                .environment(model.location)
                .environment(model.device)
                .environment(model.transit)
                .environment(model.map)
                .modelContainer(model.container)
        }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(phase)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(AuthService.self) private var auth
    @State private var pendingInviteCode: String?

    var body: some View {
        Group {
            if auth.isSignedIn && model.hasCompletedOnboarding {
                HomeView(pendingInviteCode: $pendingInviteCode)
                    .task { await model.startSession() }
            } else {
                OnboardingView(pendingInviteCode: $pendingInviteCode)
            }
        }
        .animation(.smooth, value: model.hasCompletedOnboarding)
        .onOpenURL { url in
            // dog.kyro.panoptes://join/ABC123
            if url.host() == "join", let code = url.pathComponents.dropFirst().first {
                pendingInviteCode = code.uppercased()
            }
        }
    }
}
