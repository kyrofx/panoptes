import AuthenticationServices
import Foundation
import Observation

/// Aegis (auth.kyro.dog) sign-in using OpenID Connect authorization code + PKCE.
/// No client secret; tokens live in the Keychain.
@Observable
final class AuthService {
    private(set) var user: AegisUser?
    private(set) var isDemo = false
    private(set) var isWorking = false

    var isSignedIn: Bool { user != nil }

    private var tokens: AuthTokens?
    private var discovery: OIDCDiscovery?
    private var refreshTask: Task<AuthTokens, Error>?

    private enum Key {
        static let tokens = "aegis.tokens"
        static let user = "aegis.user"
        static let demo = "panoptes.demo"
    }

    init() {
        tokens = Keychain.load(AuthTokens.self, for: Key.tokens)
        user = Keychain.load(AegisUser.self, for: Key.user)
        #if DEBUG
        if UserDefaults.standard.bool(forKey: Key.demo) {
            isDemo = true
            user = .demo
        }
        #endif
        if tokens == nil && !isDemo { user = nil }
    }

    // MARK: Sign in

    /// Runs the full sign-in. `present` shows the Aegis page and returns the callback URL;
    /// views pass SwiftUI's `webAuthenticationSession.authenticate`.
    func signIn(present: (URL) async throws -> URL) async throws {
        guard AppConfig.isAuthConfigured else { throw AuthError.notConfigured }
        isWorking = true
        defer { isWorking = false }

        let discovery = try await loadDiscovery()
        let verifier = PKCE.verifier()
        let state = PKCE.randomState()
        let nonce = PKCE.randomState()

        var components = URLComponents(url: discovery.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: AppConfig.clientID),
            .init(name: "redirect_uri", value: AppConfig.redirectURI),
            .init(name: "scope", value: AppConfig.scopes.joined(separator: " ")),
            .init(name: "state", value: state),
            .init(name: "nonce", value: nonce),
            .init(name: "code_challenge", value: PKCE.challenge(for: verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            // Aegis only issues refresh tokens for offline_access when consent is prompted.
            .init(name: "prompt", value: "consent"),
        ]

        let callback: URL
        do {
            callback = try await present(components.url!)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw AuthError.cancelled
        }

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") {
            throw AuthError.server(value("error_description") ?? error)
        }
        guard value("state") == state else { throw AuthError.stateMismatch }
        if let iss = value("iss"), iss != discovery.issuer { throw AuthError.issuerMismatch }
        guard let code = value("code") else { throw AuthError.missingCode }

        let response = try await tokenRequest(discovery.tokenEndpoint, form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": AppConfig.redirectURI,
            "client_id": AppConfig.clientID,
            "code_verifier": verifier,
        ])

        guard let idToken = response.idToken,
              let claims = JWT.payload(idToken, as: IDTokenClaims.self),
              claims.iss == discovery.issuer,
              claims.nonce == nonce
        else { throw AuthError.invalidIDToken }

        let newTokens = AuthTokens(
            accessToken: response.accessToken,
            refreshToken: response.refreshToken,
            idToken: idToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 3600))
        )
        var newUser = AegisUser(
            sub: claims.sub, name: claims.name, preferredUsername: claims.preferredUsername,
            email: claims.email, picture: claims.picture
        )
        if let info = try? await fetchUserInfo(accessToken: newTokens.accessToken, discovery: discovery),
           info.sub == claims.sub {
            newUser = info
        }

        try store(tokens: newTokens)
        try Keychain.save(newUser, for: Key.user)
        user = newUser
    }

    #if DEBUG
    /// Local-only mode with a simulated backend, for the simulator before Aegis/server exist.
    func startDemo() {
        UserDefaults.standard.set(true, forKey: Key.demo)
        isDemo = true
        user = .demo
    }
    #endif

    // MARK: Tokens

    /// A non-expired access token, refreshing if needed. Concurrent callers share one refresh.
    func validAccessToken() async throws -> String {
        if isDemo { return "demo" }
        guard let tokens else { throw AuthError.signedOut }
        if !tokens.isExpiringSoon { return tokens.accessToken }
        return try await refresh().accessToken
    }

    @discardableResult
    func refresh() async throws -> AuthTokens {
        if let refreshTask { return try await refreshTask.value }
        guard let refreshToken = tokens?.refreshToken else {
            await signOut()
            throw AuthError.signedOut
        }
        let task = Task { () throws -> AuthTokens in
            let discovery = try await loadDiscovery()
            let response = try await tokenRequest(discovery.tokenEndpoint, form: [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": AppConfig.clientID,
            ])
            let updated = AuthTokens(
                accessToken: response.accessToken,
                refreshToken: response.refreshToken ?? refreshToken,
                idToken: response.idToken ?? tokens?.idToken,
                expiresAt: Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 3600))
            )
            try store(tokens: updated)
            return updated
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value
        } catch AuthError.invalidGrant {
            // Refresh token rejected (revoked or expired): the session is over.
            await signOut()
            throw AuthError.signedOut
        }
    }

    // MARK: Sign out

    func signOut() async {
        if let refreshToken = tokens?.refreshToken,
           let endpoint = try? await loadDiscovery().revocationEndpoint {
            _ = try? await tokenRequest(endpoint, form: [
                "token": refreshToken,
                "token_type_hint": "refresh_token",
                "client_id": AppConfig.clientID,
            ], expectsBody: false)
        }
        Keychain.delete(Key.tokens)
        Keychain.delete(Key.user)
        // Device keys are per account: a new sign-in gets new keys and contacts see a key change.
        E2EE.wipeStoredKeys()
        UserDefaults.standard.removeObject(forKey: Key.demo)
        tokens = nil
        user = nil
        isDemo = false
    }

    // MARK: Networking

    private func store(tokens: AuthTokens) throws {
        try Keychain.save(tokens, for: Key.tokens)
        self.tokens = tokens
    }

    private func loadDiscovery() async throws -> OIDCDiscovery {
        if let discovery { return discovery }
        let url = AppConfig.issuer.appending(path: ".well-known/openid-configuration")
        let (data, _) = try await URLSession.shared.data(from: url)
        let loaded = try JSONDecoder().decode(OIDCDiscovery.self, from: data)
        discovery = loaded
        return loaded
    }

    private func fetchUserInfo(accessToken: String, discovery: OIDCDiscovery) async throws -> AegisUser? {
        guard let endpoint = discovery.userinfoEndpoint else { return nil }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(AegisUser.self, from: data)
    }

    private struct Empty: Decodable {}

    @discardableResult
    private func tokenRequest(_ url: URL, form: [String: String], expectsBody: Bool = true) async throws -> TokenResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
            .map { "\($0.key)=\($0.value.formEncoded)" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data)
            if oauthError?.error == "invalid_grant" { throw AuthError.invalidGrant }
            throw AuthError.server(oauthError.map { $0.errorDescription ?? $0.error } ?? "HTTP \(status)")
        }
        if !expectsBody { return TokenResponse(accessToken: "", tokenType: "", expiresIn: nil, refreshToken: nil, idToken: nil) }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }
}

nonisolated enum AuthError: LocalizedError {
    case notConfigured, cancelled, stateMismatch, issuerMismatch, missingCode, invalidIDToken, invalidGrant, signedOut
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: "Aegis isn't set up for this build yet. Add a client ID in AppConfig."
        case .cancelled: "Sign-in was cancelled."
        case .stateMismatch, .issuerMismatch: "The sign-in response didn't match this request. Try again."
        case .missingCode: "Aegis didn't return an authorization code."
        case .invalidIDToken: "Aegis returned an identity token that couldn't be verified."
        case .signedOut, .invalidGrant: "You've been signed out."
        case .server(let message): message
        }
    }
}

nonisolated extension AegisUser {
    static let demo = AegisUser(sub: "demo-me", name: "Kyro", preferredUsername: "kyro", email: nil, picture: nil)
}

nonisolated private extension String {
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}
