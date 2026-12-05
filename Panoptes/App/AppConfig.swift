import Foundation

/// Static configuration. Fill in `clientID` and `apiBaseURL` once Aegis and the server are set up.
nonisolated enum AppConfig {
    // MARK: Aegis (OpenID Connect)

    static let issuer = URL(string: "https://auth.kyro.dog")!
    /// Public (no secret) client registered in Aegis. Empty until registered.
    static let clientID = ""
    static let callbackScheme = "dog.kyro.panoptes"
    static let redirectURI = "dog.kyro.panoptes://oauth/callback"
    static let scopes = ["openid", "profile", "email", "offline_access"]

    // MARK: Panoptes server

    /// REST base. The WebSocket lives at `<apiBaseURL>/realtime` (wss).
    static let apiBaseURL = URL(string: "https://panoptes.kyro.dog/v1")!

    // MARK: iCloud

    static let cloudKitContainer = "iCloud.dog.kyro.panoptes"

    // MARK: Derived

    static var isAuthConfigured: Bool { !clientID.isEmpty }

    static var realtimeURL: URL {
        var components = URLComponents(url: apiBaseURL.appending(path: "realtime"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        return components.url!
    }
}
