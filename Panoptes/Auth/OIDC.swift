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

/// Persisted session. Stored in the Keychain (AfterFirstUnlockThisDeviceOnly).
nonisolated struct AuthTokens: Codable, Sendable {
    /// Audience: the Panoptes API.
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expiresAt: Date
    /// Audience: Aegis's account API (profile edits, userinfo). Minted on demand by refresh.
    var accountAccessToken: String?
    var accountExpiresAt: Date?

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
        Data.random(count: 32).base64URLEncoded()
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
    let aud: Audience
    let azp: String?
    let exp: TimeInterval
    let iat: TimeInterval?
    let nonce: String?
    let name: String?
    let preferredUsername: String?
    let email: String?
    let picture: URL?

    enum CodingKeys: String, CodingKey {
        case iss, sub, aud, azp, exp, iat, nonce, name, email, picture
        case preferredUsername = "preferred_username"
    }

    /// `aud` is a string or an array of strings.
    nonisolated struct Audience: Decodable, Sendable {
        let values: [String]
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let single = try? container.decode(String.self) { values = [single] } else { values = try container.decode([String].self) }
        }
    }

    /// OIDC Core 3.1.3.7 checks for an ID token received directly from the token endpoint.
    func isValid(issuer: String, clientID: String, nonce expectedNonce: String, now: Date = .now) -> Bool {
        let clock = now.timeIntervalSince1970
        guard iss == issuer, !sub.isEmpty, aud.values.contains(clientID), nonce == expectedNonce,
            exp > clock - 60
        else { return false }
        if aud.values.count > 1, azp != clientID { return false }
        if let iat, iat > clock + 300 { return false }
        return true
    }
}

/// The account API's view of the signed-in user (GET/PATCH /api/account/profile on Aegis).
nonisolated struct AegisProfile: Codable, Sendable, Equatable {
    let id: String
    var email: String?
    var emailVerified: Bool?
    var username: String?
    var displayName: String?
    var firstName: String?
    var lastName: String?
    var bio: String?
    var avatarUrl: URL?

    var fullName: String? {
        let parts = [firstName, lastName].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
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
        var base64 =
            string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        self.init(base64Encoded: base64)
    }
}
