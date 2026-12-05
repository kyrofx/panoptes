import Foundation

// Wire types for end-to-end encryption. See docs/API.md ("End-to-end encryption") and
// docs/SECURITY.md. Binary fields encode as standard base64 in JSON; times are Int64 ms.

/// Ed25519 and ML-DSA-65 signatures over the same transcript. Both must verify.
nonisolated struct HybridSignature: Codable, Hashable, Sendable {
    var ed25519: Data
    var mldsa65: Data
}

/// A device's public keys, self-signed. `keyId` is derived from the keys, so a server can't
/// swap keys under an existing ID without the ID changing.
nonisolated struct DeviceKeyBundle: Codable, Hashable, Sendable {
    var v = 1
    var userId: String
    var keyId: Data
    var kem: Data
    var mldsa65: Data
    var ed25519: Data
    var createdAt: Int64
    var signature: HybridSignature
}

/// One recipient device's copy of an epoch key, sealed with HPKE X-Wing.
nonisolated struct KeyGrant: Codable, Hashable, Sendable {
    var to: Data
    var enc: Data
    var ciphertext: Data
}

/// Hands one epoch key to every device in an audience. Signed once with both algorithms.
nonisolated struct GrantSet: Codable, Hashable, Sendable {
    var v = 1
    var epochId: Data
    var fromUserId: String
    var fromKeyId: Data
    var createdAt: Int64
    var audience: [Data]
    var grants: [KeyGrant]
    var signature: HybridSignature
}

/// An encrypted payload. Header fields are authenticated by AES-GCM and the Ed25519 signature.
nonisolated struct Sealed: Codable, Hashable, Sendable {
    var v = 1
    var kind: SealedKind
    var fromUserId: String
    var fromKeyId: Data
    var epochId: Data
    var seq: UInt64
    var sentAt: Int64
    var nonce: Data
    var ciphertext: Data
    var signature: Data
}

nonisolated enum SealedKind: String, Codable, Sendable, CaseIterable {
    case location
    case placeEvent = "place_event"
    case ping
    case eta
    case sos
    case trip
    case tripEvent = "trip_event"
    case alert
    case nearbyToken = "nearby_token"
    case talkStart = "talk_start"
}

/// Symmetric ciphertext with no sender identity: temporary links and talk audio frames.
nonisolated struct SymmetricBox: Codable, Hashable, Sendable {
    var nonce: Data
    var ciphertext: Data
}

nonisolated enum E2EEError: LocalizedError, Equatable {
    case notActivated
    case malformed(String)
    case unknownSender
    case senderMismatch
    case badSignature
    case missingEpochKey
    case notInAudience
    case wrongKind
    case noRecipients
    case stale

    var errorDescription: String? {
        switch self {
        case .notActivated: "Encryption isn't set up on this iPhone yet."
        case .malformed(let what): "Received damaged encrypted data (\(what))."
        case .unknownSender: "Received a message from a device Panoptes doesn't know yet."
        case .senderMismatch: "A message claimed to come from someone else."
        case .badSignature: "A message failed its signature check and was discarded."
        case .missingEpochKey: "Waiting for the sender's key."
        case .notInAudience: "This message wasn't encrypted for this iPhone."
        case .wrongKind: "A message arrived in the wrong place and was discarded."
        case .noRecipients: "None of the recipients can receive encrypted messages yet."
        case .stale: "An old message was discarded."
        }
    }
}
