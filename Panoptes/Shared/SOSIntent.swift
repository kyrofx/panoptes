import AppIntents
import Observation

/// Opens Panoptes on the Emergency SOS screen. Used by the Control Center / Lock Screen
/// control, the Action button and Shortcuts. Compiled into the app and the widget extension.
struct OpenSOSIntent: AppIntent {
    static let title: LocalizedStringResource = "Emergency SOS"
    static let description = IntentDescription("Opens Panoptes on the Emergency SOS screen.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SOSLauncher.shared.isRequested = true
        return .result()
    }
}

/// Set by OpenSOSIntent in the app process; HomeView presents the SOS screen.
@Observable
final class SOSLauncher {
    static let shared = SOSLauncher()
    var isRequested = false
}

struct PanoptesShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenSOSIntent(), phrases: ["\(.applicationName) SOS", "Emergency \(.applicationName)"],
            shortTitle: "Emergency SOS", systemImageName: "sos")
    }
}
