import CryptoKit
import Foundation

/// This device's long-term keys. Generated on the device, stored in the Keychain with
/// `AfterFirstUnlockThisDeviceOnly` (never synced, never in backups), and never exported.
/// ML-DSA-65 lives in the Secure Enclave when the device has one; X-Wing and Ed25519 are
/// software keys because the Secure Enclave doesn't offer them.
final class DeviceIdentity {
    let userId: String
    let bundle: DeviceKeyBundle
    let kem: XWingMLKEM768X25519.PrivateKey
    private let ed25519: Curve25519.Signing.PrivateKey
    private let mldsa: PQSigningKey

    var keyId: Data { bundle.keyId }
    var usesSecureEnclave: Bool { if case .enclave = mldsa { true } else { false } }

    private static let keychainKey = "e2ee.identity"

    private init(userId: String, kem: XWingMLKEM768X25519.PrivateKey, ed25519: Curve25519.Signing.PrivateKey,
                 mldsa: PQSigningKey, createdAt: Int64) throws {
        self.userId = userId
        self.kem = kem
        self.ed25519 = ed25519
        self.mldsa = mldsa
        let kemPublic = kem.publicKey.rawRepresentation
        let mldsaPublic = mldsa.publicKey.rawRepresentation
        let edPublic = ed25519.publicKey.rawRepresentation
        let keyId = Self.keyID(kem: kemPublic, mldsa65: mldsaPublic, ed25519: edPublic)
        let transcript = Self.bundleTranscript(userId: userId, keyId: keyId, kem: kemPublic,
                                               mldsa65: mldsaPublic, ed25519: edPublic, createdAt: createdAt)
        let signature = try HybridSigner.sign(transcript, ed25519: ed25519, mldsa: mldsa)
        bundle = DeviceKeyBundle(userId: userId, keyId: keyId, kem: kemPublic, mldsa65: mldsaPublic,
                                 ed25519: edPublic, createdAt: createdAt, signature: signature)
    }

    // MARK: Lifecycle

    /// Loads this device's identity for `userId`, or creates one. An identity belonging to a
    /// different account is destroyed first: keys are per account as well as per device.
    static func loadOrCreate(userId: String, preferSecureEnclave: Bool = true) throws -> DeviceIdentity {
        if let stored = Keychain.load(StoredIdentity.self, for: keychainKey) {
            if stored.userId == userId, let identity = try? restore(stored) { return identity }
            delete()
        }
        let identity = try generate(userId: userId, preferSecureEnclave: preferSecureEnclave)
        try Keychain.save(identity.stored, for: keychainKey)
        return identity
    }

    /// In-memory identity that is never written to the Keychain (demo peers and tests).
    static func ephemeral(userId: String) throws -> DeviceIdentity {
        try generate(userId: userId, preferSecureEnclave: false)
    }

    static func delete() {
        Keychain.delete(keychainKey)
    }

    private static func generate(userId: String, preferSecureEnclave: Bool) throws -> DeviceIdentity {
        let mldsa: PQSigningKey
        if preferSecureEnclave, SecureEnclave.isAvailable,
           let enclaveKey = try? SecureEnclave.MLDSA65.PrivateKey() {
            mldsa = .enclave(enclaveKey)
        } else {
            mldsa = .software(try MLDSA65.PrivateKey())
        }
        return try DeviceIdentity(userId: userId, kem: try XWingMLKEM768X25519.PrivateKey.generate(),
                                  ed25519: Curve25519.Signing.PrivateKey(), mldsa: mldsa,
                                  createdAt: Date.now.millisecondsSince1970)
    }

    private static func restore(_ stored: StoredIdentity) throws -> DeviceIdentity {
        let mldsa: PQSigningKey
        if let blob = stored.mldsaEnclave {
            mldsa = .enclave(try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: blob))
        } else if let software = stored.mldsaSoftware {
            mldsa = .software(try MLDSA65.PrivateKey(integrityCheckedRepresentation: software))
        } else {
            throw E2EEError.malformed("identity")
        }
        return try DeviceIdentity(
            userId: stored.userId,
            kem: try XWingMLKEM768X25519.PrivateKey(integrityCheckedRepresentation: stored.kem),
            ed25519: try Curve25519.Signing.PrivateKey(rawRepresentation: stored.ed25519),
            mldsa: mldsa, createdAt: stored.createdAt
        )
    }

    private var stored: StoredIdentity {
        var stored = StoredIdentity(userId: userId, kem: kem.integrityCheckedRepresentation,
                                    ed25519: ed25519.rawRepresentation, createdAt: bundle.createdAt)
        switch mldsa {
        case .enclave(let key): stored.mldsaEnclave = key.dataRepresentation
        case .software(let key): stored.mldsaSoftware = key.integrityCheckedRepresentation
        }
        return stored
    }

    // MARK: Signing

    func sign(_ transcript: Transcript) throws -> HybridSignature {
        try HybridSigner.sign(transcript, ed25519: ed25519, mldsa: mldsa)
    }

    /// Per-message signature. Ed25519 only, to keep each location update small; see SECURITY.md.
    func signMessage(_ transcript: Transcript) throws -> Data {
        try ed25519.signature(for: transcript.bytes)
    }

    // MARK: Bundles

    static func keyID(kem: Data, mldsa65: Data, ed25519: Data) -> Data {
        var transcript = Transcript(CryptoLabel.keyID)
        transcript.append(kem)
        transcript.append(mldsa65)
        transcript.append(ed25519)
        return Data(SHA256.hash(data: transcript.bytes).prefix(16))
    }

    static func bundleTranscript(userId: String, keyId: Data, kem: Data, mldsa65: Data,
                                 ed25519: Data, createdAt: Int64) -> Transcript {
        var transcript = Transcript(CryptoLabel.bundle)
        transcript.append(UInt64(1))
        transcript.append(userId)
        transcript.append(keyId)
        transcript.append(kem)
        transcript.append(mldsa65)
        transcript.append(ed25519)
        transcript.append(createdAt)
        return transcript
    }

    /// Checks a bundle from the server: sizes, the derived key ID and both self-signatures.
    static func isValid(_ bundle: DeviceKeyBundle) -> Bool {
        guard bundle.v == 1, bundle.keyId.count == 16, bundle.kem.count == 1216,
              bundle.mldsa65.count == 1952, bundle.ed25519.count == 32, !bundle.userId.isEmpty,
              keyID(kem: bundle.kem, mldsa65: bundle.mldsa65, ed25519: bundle.ed25519) == bundle.keyId,
              (try? XWingMLKEM768X25519.PublicKey(rawRepresentation: bundle.kem)) != nil
        else { return false }
        let transcript = bundleTranscript(userId: bundle.userId, keyId: bundle.keyId, kem: bundle.kem,
                                          mldsa65: bundle.mldsa65, ed25519: bundle.ed25519, createdAt: bundle.createdAt)
        return HybridSigner.verify(bundle.signature, over: transcript, ed25519: bundle.ed25519, mldsa65: bundle.mldsa65)
    }
}

private nonisolated struct StoredIdentity: Codable {
    var userId: String
    var kem: Data
    var ed25519: Data
    var mldsaSoftware: Data?
    var mldsaEnclave: Data?
    var createdAt: Int64
}

private enum PQSigningKey {
    case enclave(SecureEnclave.MLDSA65.PrivateKey)
    case software(MLDSA65.PrivateKey)

    var publicKey: MLDSA65.PublicKey {
        switch self {
        case .enclave(let key): key.publicKey
        case .software(let key): key.publicKey
        }
    }

    func signature(for data: Data, context: Data) throws -> Data {
        switch self {
        case .enclave(let key): try key.signature(for: data, context: context)
        case .software(let key): try key.signature(for: data, context: context)
        }
    }
}

/// Ed25519 + ML-DSA-65 over the same bytes. Verification requires both.
private enum HybridSigner {
    /// ML-DSA context string (FIPS 204). The transcript label already separates message types.
    static let context = Data("panoptes.v1".utf8)

    static func sign(_ transcript: Transcript, ed25519: Curve25519.Signing.PrivateKey,
                     mldsa: PQSigningKey) throws -> HybridSignature {
        HybridSignature(ed25519: try ed25519.signature(for: transcript.bytes),
                        mldsa65: try mldsa.signature(for: transcript.bytes, context: context))
    }
}

extension HybridSigner {
    static func verify(_ signature: HybridSignature, over transcript: Transcript, ed25519: Data, mldsa65: Data) -> Bool {
        guard let edKey = try? Curve25519.Signing.PublicKey(rawRepresentation: ed25519),
              let pqKey = try? MLDSA65.PublicKey(rawRepresentation: mldsa65) else { return false }
        let edValid = edKey.isValidSignature(signature.ed25519, for: transcript.bytes)
        let pqValid = pqKey.isValidSignature(signature.mldsa65, for: transcript.bytes, context: context)
        return edValid && pqValid
    }
}

/// Verification entry point for other files (the signer type itself stays private).
enum HybridVerifier {
    static func verify(_ signature: HybridSignature, over transcript: Transcript, signer bundle: DeviceKeyBundle) -> Bool {
        HybridSigner.verify(signature, over: transcript, ed25519: bundle.ed25519, mldsa65: bundle.mldsa65)
    }

    static func verifyMessage(_ signature: Data, over transcript: Transcript, signer bundle: DeviceKeyBundle) -> Bool {
        guard signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bundle.ed25519) else { return false }
        return key.isValidSignature(signature, for: transcript.bytes)
    }
}
