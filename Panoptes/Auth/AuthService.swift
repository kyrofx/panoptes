import AuthenticationServices
import Foundation
import Observation

/// Aegis (auth.kyro.dog) sign-in using OpenID Connect authorization code + PKCE.
/// No client secret; tokens live in the Keychain.
///
/// Access tokens are audience-restricted (RFC 8707 resource indicators): one for the Panoptes API,
/// one for Aegis's account API (profile edits). Both come from the same refresh token. Refreshes are
/// serialized, because Aegis rotates refresh tokens and two concurrent refreshes would trip its
/// reuse detection and end the session.
@Observable
final class AuthService {
    enum Resource: Sendable {
        case panoptes, account

        var indicator: String {
            switch self {
            case .panoptes: AppConfig.panoptesResource
            case .account: AppConfig.accountResource
            }
        }
    }

    private(set) var user: AegisUser?
    private(set) var isDemo = false
    private(set) var isWorking = false

    var isSignedIn: Bool { user != nil }

    private var tokens: AuthTokens?
    private var discovery: OIDCDiscovery?
    private var refreshQueue: Task<AuthTokens, Error>?
    private let session = SecureTransport.shared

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
            .init(name: "resource", value: AppConfig.panoptesResource),
            .init(name: "resource", value: AppConfig.accountResource),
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

        guard value("state") == state else { throw AuthError.stateMismatch }
        // RFC 9207: the issuer must be the one we started with (mix-up attack defence).
        if let iss = value("iss"), iss != discovery.issuer { throw AuthError.issuerMismatch }
        if let error = value("error") {
            throw AuthError.server(value("error_description") ?? error)
        }
        guard let code = value("code") else { throw AuthError.missingCode }

        let response = try await tokenRequest(discovery.tokenEndpoint, form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": AppConfig.redirectURI,
            "client_id": AppConfig.clientID,
            "code_verifier": verifier,
            "resource": AppConfig.panoptesResource,
        ])

        // The ID token came straight from the token endpoint over TLS 1.3 (OIDC Core 3.1.3.7),
        // so its claims are checked here rather than its signature.
        guard let idToken = response.idToken,
              let claims = JWT.payload(idToken, as: IDTokenClaims.self),
              claims.isValid(issuer: discovery.issuer, clientID: AppConfig.clientID, nonce: nonce)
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
        try store(tokens: newTokens)
        // userinfo accepts only tokens whose audience is Aegis itself.
        if let accountToken = try? await validAccessToken(for: .account),
           let info = try? await fetchUserInfo(accessToken: accountToken, discovery: discovery),
           info.sub == claims.sub {
            newUser = info
        }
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

    /// A non-expired access token for `resource`, refreshing if needed.
    func validAccessToken(for resource: Resource = .panoptes) async throws -> String {
        if isDemo { return "demo" }
        guard let tokens else { throw AuthError.signedOut }
        switch resource {
        case .panoptes:
            if !tokens.isExpiringSoon { return tokens.accessToken }
        case .account:
            if let token = tokens.accountAccessToken, let expiry = tokens.accountExpiresAt,
               expiry.timeIntervalSinceNow > 60 { return token }
        }
        return try await refresh(resource)
    }

    /// Refreshes the Panoptes token (LiveBackend calls this after a 401).
    @discardableResult
    func refresh() async throws -> AuthTokens {
        _ = try await refresh(.panoptes)
        guard let tokens else { throw AuthError.signedOut }
        return tokens
    }

    /// Runs one refresh grant at a time; each waits for the previous so it sees the rotated token.
    private func refresh(_ resource: Resource) async throws -> String {
        let previous = refreshQueue
        let task = Task { () throws -> AuthTokens in
            _ = try? await previous?.value
            guard let current = self.tokens, let refreshToken = current.refreshToken else {
                throw AuthError.signedOut
            }
            // A queued refresh may already have produced what this one needs.
            switch resource {
            case .panoptes where !current.isExpiringSoon:
                return current
            case .account where (current.accountExpiresAt?.timeIntervalSinceNow ?? 0) > 60:
                return current
            default:
                break
            }
            let discovery = try await self.loadDiscovery()
            let response = try await self.tokenRequest(discovery.tokenEndpoint, form: [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": AppConfig.clientID,
                "resource": resource.indicator,
            ])
            var updated = current
            updated.refreshToken = response.refreshToken ?? refreshToken
            updated.idToken = response.idToken ?? current.idToken
            let expiry = Date().addingTimeInterval(TimeInterval(response.expiresIn ?? 3600))
            switch resource {
            case .panoptes:
                updated.accessToken = response.accessToken
                updated.expiresAt = expiry
            case .account:
                updated.accountAccessToken = response.accessToken
                updated.accountExpiresAt = expiry
            }
            try self.store(tokens: updated)
            return updated
        }
        refreshQueue = task
        do {
            let tokens = try await task.value
            switch resource {
            case .panoptes: return tokens.accessToken
            case .account:
                guard let token = tokens.accountAccessToken else { throw AuthError.signedOut }
                return token
            }
        } catch AuthError.invalidGrant {
            // Refresh token rejected (revoked or expired): the session is over.
            await signOut()
            throw AuthError.signedOut
        } catch AuthError.signedOut {
            await signOut()
            throw AuthError.signedOut
        }
    }

    // MARK: Profile

    /// Re-reads the signed-in user from Aegis after a profile edit.
    func reloadUser() async {
        guard !isDemo, let discovery = try? await loadDiscovery(),
              let token = try? await validAccessToken(for: .account),
              let info = try? await fetchUserInfo(accessToken: token, discovery: discovery),
              info.sub == user?.sub else { return }
        try? Keychain.save(info, for: Key.user)
        user = info
    }

    /// Applies a profile Aegis just returned, so the UI updates before userinfo is re-read.
    func apply(_ profile: AegisProfile) {
        guard let current = user, current.sub == profile.id else { return }
        let updated = AegisUser(sub: current.sub, name: profile.displayName ?? profile.fullName ?? current.name,
                                preferredUsername: profile.username, email: profile.email ?? current.email,
                                picture: profile.avatarUrl)
        try? Keychain.save(updated, for: Key.user)
        user = updated
    }

    #if DEBUG
    /// Demo mode has no Aegis; edits stay on this device.
    func applyDemo(name: String?, username: String?) {
        guard isDemo, let current = user else { return }
        user = AegisUser(sub: current.sub, name: name, preferredUsername: username, email: nil, picture: current.picture)
    }
    #endif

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
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AuthError.server("Aegis is unavailable.") }
        let loaded = try JSONDecoder().decode(OIDCDiscovery.self, from: data)
        // The document must describe the issuer we asked, and every endpoint must be HTTPS on it.
        guard loaded.issuer == AppConfig.issuer.absoluteString || loaded.issuer + "/" == AppConfig.issuer.absoluteString,
              [loaded.authorizationEndpoint, loaded.tokenEndpoint].allSatisfy({ $0.scheme == "https" && $0.host() == AppConfig.issuer.host() })
        else { throw AuthError.issuerMismatch }
        discovery = loaded
        return loaded
    }

    private func fetchUserInfo(accessToken: String, discovery: OIDCDiscovery) async throws -> AegisUser? {
        guard let endpoint = discovery.userinfoEndpoint, endpoint.scheme == "https" else { return nil }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONDecoder().decode(AegisUser.self, from: data)
    }

    @discardableResult
    private func tokenRequest(_ url: URL, form: [String: String], expectsBody: Bool = true) async throws -> TokenResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.formEncoded)" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data)
            if oauthError?.error == "invalid_grant" { throw AuthError.invalidGrant }
            throw AuthError.server(oauthError.map { $0.errorDescription ?? $0.error } ?? "HTTP \(status)")
        }
        if !expectsBody { return TokenResponse(accessToken: "", tokenType: "", expiresIn: nil, refreshToken: nil, idToken: nil) }
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard decoded.tokenType.caseInsensitiveCompare("Bearer") == .orderedSame else {
            throw AuthError.server("Aegis returned an unexpected token type.")
        }
        return decoded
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
