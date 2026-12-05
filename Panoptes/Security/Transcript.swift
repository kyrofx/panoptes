import Foundation

/// Unambiguous byte encoding for everything Panoptes signs, hashes or authenticates.
/// Each field is a 4-byte big-endian length followed by its bytes, and every transcript starts
/// with a domain-separation label, so two different messages can never encode to the same bytes.
nonisolated struct Transcript: Sendable {
    private(set) var bytes = Data()

    init(_ label: String) {
        append(label)
    }

    mutating func append(_ data: Data) {
        var length = UInt32(data.count).bigEndian
        bytes.append(Data(bytes: &length, count: 4))
        bytes.append(data)
    }

    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }

    mutating func append(_ value: UInt64) {
        var big = value.bigEndian
        append(Data(bytes: &big, count: 8))
    }

    mutating func append(_ value: Int64) {
        append(UInt64(bitPattern: value))
    }

    mutating func append(_ list: [Data]) {
        append(UInt64(list.count))
        for item in list { append(item) }
    }
}

/// Domain-separation labels. Changing one is a wire-format break.
nonisolated enum CryptoLabel {
    static let keyID = "panoptes.v1.keyid"
    static let bundle = "panoptes.v1.bundle"
    static let grantSet = "panoptes.v1.grantset"
    static let grant = "panoptes.v1.grant"
    static let audience = "panoptes.v1.audience"
    static let envelope = "panoptes.v1.envelope"
    static let messageKey = "panoptes.v1.msgkey"
    static let share = "panoptes.v1.share"
    static let talk = "panoptes.v1.talk"
    static let safetyNumber = "panoptes.v1.safety"
}

nonisolated extension Date {
    /// Milliseconds since 1970, the only time format used inside the crypto layer.
    var millisecondsSince1970: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.down)) }

    init(millisecondsSince1970 ms: Int64) {
        self.init(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }
}

nonisolated extension Data {
    /// Cryptographically secure random bytes. Traps if the system generator fails,
    /// because continuing with predictable bytes would be worse than crashing.
    static func random(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
