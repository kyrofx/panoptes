import CryptoKit
import Foundation

/// A contact's device keys changed: a new phone, a reinstall, or (the case this exists for)
/// a server adding a key it controls. Shown in the contact's security code screen.
nonisolated struct KeyChange: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(userId)-\(at)" }
    let userId: String
    let at: Int64
    let added: Int
    let removed: Int
    /// The user had been verified by comparing security codes; that verification is now void.
    let wasVerified: Bool
}

/// Verified public keys of the people this device talks to, with trust-on-first-use pinning.
/// Bundles are only accepted if their self-signature and derived key ID check out and they
/// belong to the user they were requested for.
final class KeyDirectory {
    private struct UserEntry: Codable {
        var bundles: [DeviceKeyBundle]
        var fetchedAt: Int64
        /// Key IDs the user had when first seen or when last accepted. Additions are reported.
        var pinned: [Data]
        var verified: Bool
    }

    private var users: [String: UserEntry] = [:]
    private(set) var changes: [KeyChange] = []
    private let persist: Bool
    private static let keychainKey = "e2ee.directory"
    private static let changesKey = "e2ee.keychanges"
    /// How long a fetched key list is trusted before asking the server again.
    static let maxAge: TimeInterval = 60 * 60

    init(persist: Bool) {
        self.persist = persist
        if persist {
            users = Keychain.load([String: UserEntry].self, for: Self.keychainKey) ?? [:]
            changes = Keychain.load([KeyChange].self, for: Self.changesKey) ?? []
        }
    }

    // MARK: Lookup

    func bundles(for userId: String) -> [DeviceKeyBundle] {
        users[userId]?.bundles ?? []
    }

    func bundle(keyId: Data) -> DeviceKeyBundle? {
        for entry in users.values {
            if let bundle = entry.bundles.first(where: { $0.keyId == keyId }) { return bundle }
        }
        return nil
    }

    func needsFetch(_ userId: String, now: Date = .now) -> Bool {
        guard let entry = users[userId] else { return true }
        return Double(now.millisecondsSince1970 - entry.fetchedAt) / 1000 > Self.maxAge
    }

    func invalidate(_ userId: String) {
        users[userId]?.fetchedAt = 0
    }

    func isVerified(_ userId: String) -> Bool { users[userId]?.verified ?? false }

    // MARK: Updates

    /// Accepts a server answer for `userIds`. Invalid bundles, and bundles for users that weren't
    /// asked for, are dropped. Returns the key changes it recorded.
    @discardableResult
    func accept(_ fetched: [DeviceKeyBundle], for userIds: Set<String>, now: Date = .now) -> [KeyChange] {
        var recorded: [KeyChange] = []
        let valid = fetched.filter { userIds.contains($0.userId) && DeviceIdentity.isValid($0) }
        for userId in userIds {
            var seen = Set<Data>()
            let bundles = valid.filter { $0.userId == userId && seen.insert($0.keyId).inserted }
            let ids = Set(bundles.map(\.keyId))
            let ms = now.millisecondsSince1970
            if var entry = users[userId] {
                let pinned = Set(entry.pinned)
                let added = ids.subtracting(pinned).count
                let removed = pinned.subtracting(ids).count
                if added > 0 {
                    let change = KeyChange(userId: userId, at: ms, added: added, removed: removed, wasVerified: entry.verified)
                    recorded.append(change)
                    entry.verified = false
                }
                entry.bundles = bundles
                entry.pinned = Array(ids)
                entry.fetchedAt = ms
                users[userId] = entry
            } else {
                users[userId] = UserEntry(bundles: bundles, fetchedAt: ms, pinned: Array(ids), verified: false)
            }
        }
        if !recorded.isEmpty {
            changes = Array((recorded + changes).prefix(50))
        }
        save()
        return recorded
    }

    func setVerified(_ userId: String, _ verified: Bool) {
        guard users[userId] != nil else { return }
        users[userId]?.verified = verified
        if verified { changes.removeAll { $0.userId == userId } }
        save()
    }

    func reset() {
        users = [:]
        changes = []
        if persist {
            Keychain.delete(Self.keychainKey)
            Keychain.delete(Self.changesKey)
        }
    }

    private func save() {
        guard persist else { return }
        try? Keychain.save(users, for: Self.keychainKey)
        try? Keychain.save(changes, for: Self.changesKey)
    }

    // MARK: Security codes

    /// A 60-digit code two people compare in person. It covers every device key of both users,
    /// so it changes when either adds or replaces a device.
    static func safetyNumber(_ a: (userId: String, keys: [DeviceKeyBundle]),
                             _ b: (userId: String, keys: [DeviceKeyBundle])) -> String {
        func half(_ party: (userId: String, keys: [DeviceKeyBundle])) -> String {
            var transcript = Transcript(CryptoLabel.safetyNumber)
            transcript.append(party.userId)
            transcript.append(party.keys.map(\.keyId).sorted { $0.lexicographicallyPrecedes($1) })
            var digest = Data(SHA512.hash(data: transcript.bytes))
            // Iterate the hash to make finding a colliding key set expensive.
            for _ in 0..<1024 { digest = Data(SHA512.hash(data: digest + transcript.bytes)) }
            return stride(from: 0, to: 30, by: 5).map { offset -> String in
                let chunk = digest[digest.startIndex + offset ..< digest.startIndex + offset + 5]
                let value = chunk.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 100_000
                return String(format: "%05llu", value)
            }.joined()
        }
        let parts = [a, b].sorted { $0.userId < $1.userId }.map(half)
        return parts.joined()
    }
}
