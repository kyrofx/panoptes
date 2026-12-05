import CryptoKit
import Foundation

/// AES-256-GCM for temporary links. The key travels only in the link's URL fragment, which
/// browsers never send to the server; the web viewer decrypts with WebCrypto.
nonisolated enum LinkCipher {
    static func newKey() -> Data { Data.random(count: 32) }

    /// `https://…/s/CODE#k=<base64url key>`
    static func url(_ base: URL, key: Data) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.fragment = "k=\(key.base64URLEncoded())"
        return components?.url ?? base
    }

    static func key(from url: URL) -> Data? {
        guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment,
              fragment.hasPrefix("k="), let key = Data(base64URLEncoded: String(fragment.dropFirst(2))),
              key.count == 32 else { return nil }
        return key
    }

    /// `linkCode` is the link's last path segment, the only identifier the web viewer knows.
    static func seal(_ plaintext: Data, key: Data, linkCode: String) throws -> SymmetricBox {
        let nonce = Data.random(count: 12)
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce),
                                   authenticating: aad(linkCode))
        return SymmetricBox(nonce: nonce, ciphertext: box.ciphertext + box.tag)
    }

    static func open(_ box: SymmetricBox, key: Data, linkCode: String) throws -> Data {
        try FrameCipher.openRaw(box, key: SymmetricKey(data: key), aad: aad(linkCode))
    }

    /// The same bytes the web viewer builds: UTF-8 label followed by the UTF-8 link code.
    static func aad(_ linkCode: String) -> Data {
        Data(CryptoLabel.share.utf8) + Data(linkCode.utf8)
    }
}

/// AES-256-GCM for Push to Talk audio frames, under a per-session key that travels sealed in
/// `talk_start`. The session ID and frame number are authenticated, so frames can't be moved
/// between sessions or reordered without detection.
nonisolated enum FrameCipher {
    static func newSessionKey() -> Data { Data.random(count: 32) }

    static func seal(_ frame: Data, key: Data, sessionId: String, seq: Int) throws -> SymmetricBox {
        let nonce = Data.random(count: 12)
        let box = try AES.GCM.seal(frame, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce),
                                   authenticating: aad(sessionId: sessionId, seq: seq))
        return SymmetricBox(nonce: nonce, ciphertext: box.ciphertext + box.tag)
    }

    static func open(_ box: SymmetricBox, key: Data, sessionId: String, seq: Int) throws -> Data {
        try openRaw(box, key: SymmetricKey(data: key), aad: aad(sessionId: sessionId, seq: seq))
    }

    static func aad(sessionId: String, seq: Int) -> Data {
        var transcript = Transcript(CryptoLabel.talk)
        transcript.append(sessionId)
        transcript.append(UInt64(max(0, seq)))
        return transcript.bytes
    }

    static func openRaw(_ box: SymmetricBox, key: SymmetricKey, aad: Data) throws -> Data {
        guard box.nonce.count == 12, box.ciphertext.count >= 16 else { throw E2EEError.malformed("box") }
        let tagStart = box.ciphertext.endIndex - 16
        let sealed = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: box.nonce),
                                           ciphertext: box.ciphertext[box.ciphertext.startIndex..<tagStart],
                                           tag: box.ciphertext[tagStart...])
        return try AES.GCM.open(sealed, using: key, authenticating: aad)
    }
}

/// URLSession settings for every connection the app makes to KyroNET servers.
nonisolated enum SecureTransport {
    /// TLS 1.3 only (iOS 26 negotiates the hybrid post-quantum X25519MLKEM768 key exchange on
    /// TLS 1.3), no cookies, no credential or response caching on disk.
    static func configuration(timeout: TimeInterval = 20) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = timeout
        return configuration
    }

    static let shared = URLSession(configuration: configuration())
}
