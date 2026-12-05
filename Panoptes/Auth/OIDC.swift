import CryptoKit
import Foundation

nonisolated struct OIDCDiscovery: Codable, Sendable {
    let issuer: String
    let authorizationEndpoint: URL
    let tokenEndpoint: URL
    let userinfoEndpoint: URL?
    let revocationEndpoint: URL?
    let endSessionEndpoint: URL?

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case userinfoEndpoint = "userinfo_endpoint"
        case revocationEndpoint = "revocation_endpoint"
        case endSessionEndpoint = "end_session_endpoint"
    }
}

nonisolated struct TokenResponse: Decodable, Sendable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let refreshToken: String?
    let idToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
    }
}

nonisolated struct OAuthErrorResponse: Decodable, Sendable {
    let error: String
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

/// Persisted session. Stored in the Keychain.
nonisolated struct AuthTokens: Codable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expiresAt: Date

    var isExpiringSoon: Bool { expiresAt.timeIntervalSinceNow < 60 }
}

/// Signed-in user, from ID token claims and/or the userinfo endpoint.
nonisolated struct AegisUser: Codable, Sendable, Equatable {
    let sub: String
    var name: String?
    var preferredUsername: String?
    var email: String?
    var picture: URL?

    enum CodingKeys: String, CodingKey {
        case sub, name, email, picture
        case preferredUsername = "preferred_username"
    }

    var displayName: String { name ?? preferredUsername ?? email ?? "You" }
}

nonisolated enum PKCE {
    static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncoded()
    }

    static func challenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
    }

    static func randomState() -> String { verifier() }
}

nonisolated enum JWT {
    /// Decodes the payload without verifying the signature. Only used on ID tokens received
    /// directly from the token endpoint over TLS, for display and nonce checks.
    static func payload<T: Decodable>(_ token: String, as type: T.Type) -> T? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2, let data = Data(base64URLEncoded: String(parts[1])) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

nonisolated struct IDTokenClaims: Decodable, Sendable {
    let iss: String
    let sub: String
    let nonce: String?
    let name: String?
    let preferredUsername: String?
    let email: String?
    let picture: URL?

    enum CodingKeys: String, CodingKey {
        case iss, sub, nonce, name, email, picture
        case preferredUsername = "preferred_username"
    }
}

nonisolated extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}
