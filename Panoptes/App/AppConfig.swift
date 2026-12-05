import Foundation

/// Static configuration. Fill in `clientID` and `apiBaseURL` once Aegis and the server are set up.
nonisolated enum AppConfig {
    // MARK: Aegis (OpenID Connect)

    static let issuer = URL(string: "https://auth.kyro.dog")!
    /// Public (no secret) client registered in Aegis. Empty until registered.
    static let clientID = ""
    static let callbackScheme = "dog.kyro.panoptes"
    static let redirectURI = "dog.kyro.panoptes://oauth/callback"
    /// `profile:write` lets the app edit the user's name, username, bio and photo in Aegis.
    static let scopes = ["openid", "profile", "email", "offline_access", "profile:write"]
    /// Resource indicators (RFC 8707). Each access token is minted for exactly one audience:
    /// the Panoptes API, or Aegis's own account API for profile edits.
    static let panoptesResource = "https://panoptes.kyro.dog"
    static let accountResource = "https://auth.kyro.dog"

    // MARK: Panoptes server

    /// REST base. The WebSocket lives at `<apiBaseURL>/realtime` (wss).
    static let apiBaseURL = URL(string: "https://panoptes.kyro.dog/v1")!

    // MARK: iCloud

    static let cloudKitContainer = "iCloud.dog.kyro.panoptes"

    // MARK: Derived

    static var isAuthConfigured: Bool { !clientID.isEmpty }

    /// Always `wss`: the app never opens an unencrypted socket.
    static var realtimeURL: URL {
        var components = URLComponents(url: apiBaseURL.appending(path: "realtime"), resolvingAgainstBaseURL: false)!
        components.scheme = "wss"
        return components.url!
    }
}
