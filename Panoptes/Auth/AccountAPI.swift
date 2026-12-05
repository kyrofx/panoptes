import Foundation
import UIKit

/// Aegis's account API: the signed-in user's name, username, bio and photo. Aegis is the source
/// of truth; the Panoptes server reads these from Aegis and never takes them from the app.
/// Uses an access token whose audience is Aegis itself, with the `profile:write` scope.
final class AccountAPI {
    private let auth: AuthService
    private let baseURL: URL
    private let session = SecureTransport.shared

    init(auth: AuthService, baseURL: URL = AppConfig.issuer.appending(path: "api/account")) {
        self.auth = auth
        self.baseURL = baseURL
    }

    func profile() async throws -> AegisProfile {
        try await perform("GET", "profile")
    }

    func update(_ patch: ProfilePatch) async throws -> AegisProfile {
        try await perform("PATCH", "profile", body: try JSONEncoder().encode(patch), contentType: "application/json")
    }

    /// Uploads `image` after re-encoding it, which drops EXIF and GPS metadata.
    func uploadAvatar(_ image: UIImage) async throws -> AegisProfile {
        guard let jpeg = Self.sanitizedJPEG(image) else { throw BackendError.http(status: 400, message: "That photo couldn't be used.") }
        let boundary = "panoptes-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"avatar.jpg\"\r\n".utf8))
        body.append(Data("Content-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return try await perform("POST", "avatar", body: body, contentType: "multipart/form-data; boundary=\(boundary)")
    }

    func removeAvatar() async throws -> AegisProfile {
        try await perform("DELETE", "avatar")
    }

    /// Square, at most 1024 px, redrawn into a new bitmap so no source metadata survives.
    static func sanitizedJPEG(_ image: UIImage, maxSide: CGFloat = 1024) -> Data? {
        let side = min(image.size.width, image.size.height)
        guard side > 0 else { return nil }
        let crop = CGRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side)
        let output = min(maxSide, side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: output, height: output), format: format).image { _ in
            let scale = output / side
            image.draw(
                in: CGRect(
                    x: -crop.minX * scale, y: -crop.minY * scale,
                    width: image.size.width * scale, height: image.size.height * scale))
        }
        return rendered.jpegData(compressionQuality: 0.85)
    }

    private func perform(
        _ method: String, _ path: String, body: Data? = nil, contentType: String? = nil,
        isRetry: Bool = false
    ) async throws -> AegisProfile {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await auth.validAccessToken(for: .account))", forHTTPHeaderField: "Authorization")
        if let body, let contentType {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401, !isRetry {
            _ = try await auth.validAccessToken(for: .account)
            return try await perform(method, path, body: body, contentType: contentType, isRetry: true)
        }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(AccountError.self, from: data))?.error
            throw BackendError.http(status: status, message: status == 409 ? "That username is taken." : message)
        }
        return try JSONDecoder().decode(AegisProfile.self, from: data)
    }

    private struct AccountError: Decodable { let error: String }
}

/// The editable fields. Text fields are always sent; an empty string clears one. `username`
/// is sent only when set, because Aegis requires 3 to 32 characters.
nonisolated struct ProfilePatch: Encodable, Sendable {
    var username: String?
    var displayName = ""
    var firstName = ""
    var lastName = ""
    var bio = ""

    enum CodingKeys: String, CodingKey { case username, displayName, firstName, lastName, bio }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(firstName, forKey: .firstName)
        try container.encode(lastName, forKey: .lastName)
        try container.encode(bio, forKey: .bio)
    }

    static func isValidUsername(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9_-]{3,32}$", options: .regularExpression) != nil
    }
}
