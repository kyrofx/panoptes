import CryptoKit
import Foundation
import Observation

/// What the engine needs from the server. LiveBackend implements it over HTTPS;
/// DemoBackend implements it in memory with simulated peers.
protocol KeyTransport: AnyObject {
    func publish(bundle: DeviceKeyBundle) async throws
    func fetchBundles(userIds: [String]) async throws -> [DeviceKeyBundle]
    func publish(grants: GrantSet) async throws
    func pendingGrants() async throws -> [GrantSet]
    func requestGrant(fromKeyId: Data, epochId: Data) async throws
}

/// Result of sealing: the ciphertext, which users it was actually encrypted for, and which
/// recipients have no keys yet. Callers that carry safety information must show `missing`.
nonisolated struct SealedMessage: Sendable {
    let sealed: Sealed
    let audience: [String]
    let missing: Set<String>
}

/// `fresh`: first time seen. `duplicate`: seen before (fine for state such as a last known
/// location, never act on it as a new event). `old`: too far behind to tell; treat as a duplicate.
nonisolated enum MessageFreshness: Sendable { case fresh, duplicate, old }

nonisolated struct Opened<T: Sendable>: Sendable {
    let value: T
    let fromUserId: String
    let sentAt: Date
    let freshness: MessageFreshness

    var isFresh: Bool { freshness == .fresh }
}

/// End-to-end encryption for everything Panoptes sends through its server.
///
/// - Each device encrypts to an audience (all devices of the recipients plus the sender's own
///   other devices) with an epoch key, rotated on any audience change, after 7 days, or after
///   100,000 messages.
/// - Epoch keys reach each device sealed with HPKE X-Wing (ML-KEM-768 + X25519) in a grant set
///   signed with Ed25519 and ML-DSA-65.
/// - Messages are AES-256-GCM under a per-kind key derived from the epoch key, with the header
///   as associated data, and signed by the sender device with Ed25519.
/// - Replays are rejected with a 64-message sliding window per sender epoch.
///
/// Design and threat model: docs/SECURITY.md.
@Observable
final class E2EE {
    private(set) var identity: DeviceIdentity?
    /// Recipients the last safety-relevant send couldn't reach, with when.
    private(set) var undeliverable: [String: Date] = [:]
    private(set) var keyChanges: [KeyChange] = []

    @ObservationIgnored weak var transport: KeyTransport?
    @ObservationIgnored private let directory: KeyDirectory
    @ObservationIgnored private let persist: Bool
    @ObservationIgnored private var outgoing: [String: OutgoingEpoch] = [:]
    @ObservationIgnored private var incoming: [String: IncomingEpoch] = [:]
    @ObservationIgnored private var replay: [String: ReplayWindow] = [:]
    @ObservationIgnored private var lastGrantSync: Date = .distantPast
    @ObservationIgnored private var lastGrantRequest: [String: Date] = [:]
    @ObservationIgnored private var missingSince: [String: Date] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var publishedBundle: Data?

    static let maxEpochAge: TimeInterval = 7 * 24 * 3600
    static let maxEpochMessages: UInt64 = 100_000
    static let incomingRetention: TimeInterval = 30 * 24 * 3600
    /// Skipped after a restart so a crash between sending and saving never reuses a sequence number.
    static let seqSkipOnLoad: UInt64 = 1_000

    private enum Key {
        static let outgoing = "e2ee.outgoing"
        static let incoming = "e2ee.incoming"
        static let replay = "e2ee.replay"
    }

    /// `persist: false` keeps everything in memory (demo peers, tests).
    init(persist: Bool = true) {
        self.persist = persist
        directory = KeyDirectory(persist: persist)
        keyChanges = directory.changes
    }

    var isActive: Bool { identity != nil }

    // MARK: Lifecycle

    /// Loads or creates this device's keys for `userId` and restores saved epochs.
    func activate(userId: String) throws {
        if identity?.userId == userId { return }
        let identity = persist ? try DeviceIdentity.loadOrCreate(userId: userId)
                               : try DeviceIdentity.ephemeral(userId: userId)
        activate(identity)
    }

    /// Uses a given identity (demo peers and tests).
    func activate(_ identity: DeviceIdentity) {
        self.identity = identity
        guard persist else { return }
        outgoing = Keychain.load([String: OutgoingEpoch].self, for: Key.outgoing) ?? [:]
        incoming = Keychain.load([String: IncomingEpoch].self, for: Key.incoming) ?? [:]
        replay = Keychain.load([String: ReplayWindow].self, for: Key.replay) ?? [:]
        // Drop state from another account and skip ahead past any unsaved sequence numbers.
        outgoing = outgoing.filter { $0.value.fromUserId == identity.userId }.mapValues {
            var epoch = $0
            epoch.seq += Self.seqSkipOnLoad
            return epoch
        }
        pruneIncoming()
        scheduleSave()
    }

    /// Publishes this device's public keys if the server doesn't have this version yet.
    func publishIdentityIfNeeded() async throws {
        guard let identity, let transport else { throw E2EEError.notActivated }
        guard publishedBundle != identity.keyId else { return }
        try await transport.publish(bundle: identity.bundle)
        publishedBundle = identity.keyId
    }

    /// Deletes every stored key and epoch without an engine instance (sign-out path).
    static func wipeStoredKeys() {
        DeviceIdentity.delete()
        for key in [Key.outgoing, Key.incoming, Key.replay, "e2ee.directory", "e2ee.keychanges", "e2ee.links"] {
            Keychain.delete(key)
        }
    }

    /// Signs out: destroys keys and every epoch. Nothing sent to this device can be read after.
    func reset() {
        saveTask?.cancel()
        identity = nil
        outgoing = [:]
        incoming = [:]
        replay = [:]
        missingSince = [:]
        lastGrantRequest = [:]
        undeliverable = [:]
        publishedBundle = nil
        directory.reset()
        keyChanges = []
        guard persist else { return }
        DeviceIdentity.delete()
        Keychain.delete(Key.outgoing)
        Keychain.delete(Key.incoming)
        Keychain.delete(Key.replay)
    }

    // MARK: Sealing

    /// Encrypts `payload` for every device of `userIds` and this user's other devices.
    /// Throws `noRecipients` if none of `userIds` has published keys.
    func seal<T: Encodable>(_ payload: T, kind: SealedKind, to userIds: Set<String>) async throws -> SealedMessage {
        guard let identity else { throw E2EEError.notActivated }
        let recipients = userIds.subtracting([identity.userId])
        try await refreshDirectory(for: recipients.union([identity.userId]))

        var devices: [DeviceKeyBundle] = directory.bundles(for: identity.userId).filter { $0.keyId != identity.keyId }
        var missing = Set<String>()
        for userId in recipients {
            let bundles = directory.bundles(for: userId)
            if bundles.isEmpty { missing.insert(userId) } else { devices += bundles }
        }
        if !recipients.isEmpty && missing == recipients { throw E2EEError.noRecipients }
        guard !devices.isEmpty else { throw E2EEError.noRecipients }

        var epoch = try await outgoingEpoch(for: devices, identity: identity)
        epoch.seq += 1
        outgoing[epoch.audienceHash.hexString] = epoch
        scheduleSave()

        let sentAt = Date.now.millisecondsSince1970
        let nonce = Data.random(count: 12)
        let header = Self.headerTranscript(kind: kind, fromUserId: identity.userId, fromKeyId: identity.keyId,
                                           epochId: epoch.id, seq: epoch.seq, sentAt: sentAt)
        let plaintext = try JSON.encoder.encode(payload)
        let box = try AES.GCM.seal(plaintext, using: Self.messageKey(epoch.key, epochId: epoch.id, kind: kind),
                                   nonce: AES.GCM.Nonce(data: nonce), authenticating: header.bytes)
        let ciphertext = box.ciphertext + box.tag
        var signed = header
        signed.append(nonce)
        signed.append(ciphertext)
        let sealed = Sealed(kind: kind, fromUserId: identity.userId, fromKeyId: identity.keyId, epochId: epoch.id,
                            seq: epoch.seq, sentAt: sentAt, nonce: nonce, ciphertext: ciphertext,
                            signature: try identity.signMessage(signed))
        let audience = recipients.subtracting(missing).union([identity.userId]).sorted()
        return SealedMessage(sealed: sealed, audience: audience, missing: missing)
    }

    /// Records recipients a safety message couldn't reach so the UI can name them.
    func noteUndeliverable(_ userIds: Set<String>) {
        let now = Date.now
        for userId in userIds { undeliverable[userId] = now }
    }

    func clearUndeliverable() { undeliverable = [:] }

    // MARK: Opening

    func open<T: Decodable & Sendable>(_ sealed: Sealed, as type: T.Type, kind: SealedKind) async throws -> Opened<T> {
        guard let identity else { throw E2EEError.notActivated }
        guard sealed.v == 1 else { throw E2EEError.malformed("version") }
        guard sealed.kind == kind else { throw E2EEError.wrongKind }
        guard sealed.nonce.count == 12, sealed.signature.count == 64, sealed.ciphertext.count >= 16,
              sealed.fromKeyId.count == 16, sealed.epochId.count == 16
        else { throw E2EEError.malformed("sizes") }

        let sender = try await senderBundle(keyId: sealed.fromKeyId, userId: sealed.fromUserId, identity: identity)
        let header = Self.headerTranscript(kind: sealed.kind, fromUserId: sealed.fromUserId, fromKeyId: sealed.fromKeyId,
                                           epochId: sealed.epochId, seq: sealed.seq, sentAt: sealed.sentAt)
        var signed = header
        signed.append(sealed.nonce)
        signed.append(sealed.ciphertext)
        guard HybridVerifier.verifyMessage(sealed.signature, over: signed, signer: sender) else {
            throw E2EEError.badSignature
        }

        let epochKey = try await epochKey(fromKeyId: sealed.fromKeyId, epochId: sealed.epochId, identity: identity)
        let tagStart = sealed.ciphertext.endIndex - 16
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: sealed.nonce),
                                        ciphertext: sealed.ciphertext[sealed.ciphertext.startIndex..<tagStart],
                                        tag: sealed.ciphertext[tagStart...])
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: Self.messageKey(epochKey, epochId: sealed.epochId, kind: kind),
                                         authenticating: header.bytes)
        } catch {
            throw E2EEError.badSignature
        }
        let value = try JSON.decoder.decode(T.self, from: plaintext)

        // Only authenticated messages move the replay window.
        let windowKey = (sealed.fromKeyId + sealed.epochId).hexString
        var window = replay[windowKey] ?? ReplayWindow()
        let freshness = window.record(sealed.seq)
        replay[windowKey] = window
        scheduleSave()

        return Opened(value: value, fromUserId: sealed.fromUserId,
                      sentAt: Date(millisecondsSince1970: sealed.sentAt), freshness: freshness)
    }

    // MARK: Grants

    /// Verifies a grant set and stores this device's epoch key from it.
    func receive(_ set: GrantSet) async throws {
        guard let identity else { throw E2EEError.notActivated }
        guard set.v == 1, set.epochId.count == 16, set.fromKeyId.count == 16 else { throw E2EEError.malformed("grant") }
        let sortedAudience = set.audience.sorted { $0.lexicographicallyPrecedes($1) }
        guard set.audience == sortedAudience, Set(set.audience).count == set.audience.count,
              Set(set.grants.map(\.to)) == Set(set.audience), set.grants.count == set.audience.count
        else { throw E2EEError.malformed("audience") }
        guard set.audience.contains(identity.keyId), let mine = set.grants.first(where: { $0.to == identity.keyId })
        else { throw E2EEError.notInAudience }

        let sender = try await senderBundle(keyId: set.fromKeyId, userId: set.fromUserId, identity: identity)
        guard HybridVerifier.verify(set.signature, over: Self.grantSetTranscript(set), signer: sender) else {
            throw E2EEError.badSignature
        }

        let audienceHash = Self.audienceHash(set.audience)
        var recipient = try HPKE.Recipient(
            privateKey: identity.kem, ciphersuite: Self.ciphersuite, info: Data(CryptoLabel.grant.utf8),
            encapsulatedKey: mine.enc
        )
        let key = try recipient.open(mine.ciphertext, authenticating: Self.grantAAD(
            epochId: set.epochId, fromUserId: set.fromUserId, fromKeyId: set.fromKeyId, to: identity.keyId,
            createdAt: set.createdAt, audienceHash: audienceHash
        ).bytes)
        guard key.count == 32 else { throw E2EEError.malformed("epoch key") }

        let storeKey = (set.fromKeyId + set.epochId).hexString
        // The first verified grant for an epoch wins; a later one can't swap its key.
        guard incoming[storeKey] == nil else { return }
        incoming[storeKey] = IncomingEpoch(fromUserId: set.fromUserId, fromKeyId: set.fromKeyId, id: set.epochId,
                                           key: key, createdAt: set.createdAt, receivedAt: Date.now.millisecondsSince1970)
        scheduleSave()
    }

    /// Fetches and processes grant sets waiting on the server. Throttled to once per 10 s.
    func syncGrants(force: Bool = false) async {
        guard let transport, force || Date.now.timeIntervalSince(lastGrantSync) > 10 else { return }
        lastGrantSync = .now
        guard let sets = try? await transport.pendingGrants() else { return }
        for set in sets { try? await receive(set) }
    }

    /// Another device asked for an epoch key it's missing. Re-sends the grant set if that device
    /// was in the audience; otherwise retires the epoch so the next message starts a new one that
    /// includes the requester's current devices (if they're still a recipient).
    /// Returns true if the caller should re-send its latest state.
    @discardableResult
    func handleKeyRequest(requesterUserId: String, requesterKeyId: Data, epochId: Data) async -> Bool {
        guard let (hash, epoch) = outgoing.first(where: { $0.value.id == epochId }) else { return false }
        if epoch.grantSet.audience.contains(requesterKeyId) {
            try? await transport?.publish(grants: epoch.grantSet)
            return false
        }
        directory.invalidate(requesterUserId)
        outgoing[hash] = nil
        scheduleSave()
        return true
    }

    /// A contact published new keys. The next message to them rotates the epoch.
    func keysChanged(for userId: String) {
        directory.invalidate(userId)
    }

    // MARK: Security codes

    func safetyNumber(with userId: String) async -> String? {
        guard let identity else { return nil }
        try? await refreshDirectory(for: [userId, identity.userId])
        let theirs = directory.bundles(for: userId)
        guard !theirs.isEmpty else { return nil }
        var mine = directory.bundles(for: identity.userId)
        if !mine.contains(where: { $0.keyId == identity.keyId }) { mine.append(identity.bundle) }
        return KeyDirectory.safetyNumber((identity.userId, mine), (userId, theirs))
    }

    func isVerified(_ userId: String) -> Bool { directory.isVerified(userId) }

    func setVerified(_ userId: String, _ verified: Bool) {
        directory.setVerified(userId, verified)
        keyChanges = directory.changes
    }

    func deviceCount(for userId: String) -> Int { directory.bundles(for: userId).count }

    // MARK: Internals

    private func refreshDirectory(for userIds: Set<String>) async throws {
        let stale = userIds.filter { directory.needsFetch($0) }
        guard !stale.isEmpty, let transport else { return }
        do {
            let bundles = try await transport.fetchBundles(userIds: stale.sorted())
            if !directory.accept(bundles, for: stale).isEmpty { keyChanges = directory.changes }
        } catch {
            // Keep using cached keys when the server can't be reached; fail only if we have none.
            if stale.allSatisfy({ directory.bundles(for: $0).isEmpty }) { throw error }
        }
    }

    private func senderBundle(keyId: Data, userId: String, identity: DeviceIdentity) async throws -> DeviceKeyBundle {
        if keyId == identity.keyId {
            guard userId == identity.userId else { throw E2EEError.senderMismatch }
            return identity.bundle
        }
        if let known = directory.bundle(keyId: keyId) {
            guard known.userId == userId else { throw E2EEError.senderMismatch }
            return known
        }
        directory.invalidate(userId)
        try await refreshDirectory(for: [userId])
        guard let fetched = directory.bundle(keyId: keyId) else { throw E2EEError.unknownSender }
        guard fetched.userId == userId else { throw E2EEError.senderMismatch }
        return fetched
    }

    private func epochKey(fromKeyId: Data, epochId: Data, identity: DeviceIdentity) async throws -> Data {
        if fromKeyId == identity.keyId {
            guard let own = outgoing.values.first(where: { $0.id == epochId }) else { throw E2EEError.missingEpochKey }
            return own.key
        }
        let storeKey = (fromKeyId + epochId).hexString
        if let epoch = incoming[storeKey] { return epoch.key }
        // The first miss for an epoch always checks the server's mailbox; repeats are throttled.
        if missingSince[storeKey] == nil {
            missingSince[storeKey] = .now
            await syncGrants(force: true)
        } else {
            await syncGrants()
        }
        if let epoch = incoming[storeKey] {
            missingSince[storeKey] = nil
            return epoch.key
        }
        if Date.now.timeIntervalSince(lastGrantRequest[storeKey] ?? .distantPast) > 60 {
            lastGrantRequest[storeKey] = .now
            try? await transport?.requestGrant(fromKeyId: fromKeyId, epochId: epochId)
        }
        throw E2EEError.missingEpochKey
    }

    private func outgoingEpoch(for devices: [DeviceKeyBundle], identity: DeviceIdentity) async throws -> OutgoingEpoch {
        let audience = devices.map(\.keyId).sorted { $0.lexicographicallyPrecedes($1) }
        let hash = Self.audienceHash(audience)
        if let epoch = outgoing[hash.hexString],
           Date.now.timeIntervalSince(Date(millisecondsSince1970: epoch.createdAt)) < Self.maxEpochAge,
           epoch.seq < Self.maxEpochMessages {
            return epoch
        }

        let epochId = Data.random(count: 16)
        let key = Data.random(count: 32)
        let createdAt = Date.now.millisecondsSince1970
        let byId = Dictionary(devices.map { ($0.keyId, $0) }, uniquingKeysWith: { first, _ in first })
        var grants: [KeyGrant] = []
        for keyId in audience {
            guard let device = byId[keyId] else { continue }
            let publicKey = try XWingMLKEM768X25519.PublicKey(rawRepresentation: device.kem)
            var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: Self.ciphersuite,
                                         info: Data(CryptoLabel.grant.utf8))
            let ciphertext = try sender.seal(key, authenticating: Self.grantAAD(
                epochId: epochId, fromUserId: identity.userId, fromKeyId: identity.keyId, to: keyId,
                createdAt: createdAt, audienceHash: hash
            ).bytes)
            grants.append(KeyGrant(to: keyId, enc: sender.encapsulatedKey, ciphertext: ciphertext))
        }
        var set = GrantSet(epochId: epochId, fromUserId: identity.userId, fromKeyId: identity.keyId,
                           createdAt: createdAt, audience: audience, grants: grants,
                           signature: HybridSignature(ed25519: Data(), mldsa65: Data()))
        set.signature = try identity.sign(Self.grantSetTranscript(set))

        // The grant must reach the server before any message that depends on it.
        guard let transport else { throw E2EEError.notActivated }
        try await transport.publish(grants: set)

        let epoch = OutgoingEpoch(fromUserId: identity.userId, id: epochId, key: key, audienceHash: hash,
                                  createdAt: createdAt, seq: 0, grantSet: set)
        // Keep old epochs for a while so this device can still open its own earlier messages.
        outgoing = outgoing.filter {
            Date.now.timeIntervalSince(Date(millisecondsSince1970: $0.value.createdAt)) < Self.incomingRetention
        }
        outgoing[hash.hexString] = epoch
        scheduleSave()
        return epoch
    }

    private func pruneIncoming() {
        let cutoff = Date.now.addingTimeInterval(-Self.incomingRetention).millisecondsSince1970
        incoming = incoming.filter { $0.value.receivedAt >= cutoff }
        let live = Set(incoming.keys).union(outgoing.values.map { (identity?.keyId ?? Data()) + $0.id }.map(\.hexString))
        replay = replay.filter { live.contains($0.key) }
    }

    private func scheduleSave() {
        guard persist else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            try? Keychain.save(self.outgoing, for: Key.outgoing)
            try? Keychain.save(self.incoming, for: Key.incoming)
            try? Keychain.save(self.replay, for: Key.replay)
        }
    }

    // MARK: Wire constructions (static so tests can check them)

    static let ciphersuite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256

    static func headerTranscript(kind: SealedKind, fromUserId: String, fromKeyId: Data, epochId: Data,
                                 seq: UInt64, sentAt: Int64) -> Transcript {
        var transcript = Transcript(CryptoLabel.envelope)
        transcript.append(UInt64(1))
        transcript.append(kind.rawValue)
        transcript.append(fromUserId)
        transcript.append(fromKeyId)
        transcript.append(epochId)
        transcript.append(seq)
        transcript.append(sentAt)
        return transcript
    }

    static func messageKey(_ epochKey: Data, epochId: Data, kind: SealedKind) -> SymmetricKey {
        var info = Transcript(CryptoLabel.messageKey)
        info.append(kind.rawValue)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: epochKey), salt: epochId,
                                      info: info.bytes, outputByteCount: 32)
    }

    static func audienceHash(_ sortedKeyIds: [Data]) -> Data {
        var transcript = Transcript(CryptoLabel.audience)
        transcript.append(sortedKeyIds)
        return Data(SHA256.hash(data: transcript.bytes))
    }

    static func grantAAD(epochId: Data, fromUserId: String, fromKeyId: Data, to: Data,
                         createdAt: Int64, audienceHash: Data) -> Transcript {
        var transcript = Transcript(CryptoLabel.grant)
        transcript.append(epochId)
        transcript.append(fromUserId)
        transcript.append(fromKeyId)
        transcript.append(to)
        transcript.append(createdAt)
        transcript.append(audienceHash)
        return transcript
    }

    static func grantSetTranscript(_ set: GrantSet) -> Transcript {
        var transcript = Transcript(CryptoLabel.grantSet)
        transcript.append(UInt64(set.v))
        transcript.append(set.epochId)
        transcript.append(set.fromUserId)
        transcript.append(set.fromKeyId)
        transcript.append(set.createdAt)
        transcript.append(set.audience)
        transcript.append(UInt64(set.grants.count))
        for grant in set.grants {
            transcript.append(grant.to)
            transcript.append(grant.enc)
            transcript.append(grant.ciphertext)
        }
        return transcript
    }
}

private nonisolated struct OutgoingEpoch: Codable {
    var fromUserId: String
    var id: Data
    var key: Data
    var audienceHash: Data
    var createdAt: Int64
    var seq: UInt64
    var grantSet: GrantSet
}

private nonisolated struct IncomingEpoch: Codable {
    var fromUserId: String
    var fromKeyId: Data
    var id: Data
    var key: Data
    var createdAt: Int64
    var receivedAt: Int64
}

/// 64-message sliding window (as in IPsec/DTLS): accepts out-of-order delivery, rejects repeats.
nonisolated struct ReplayWindow: Codable, Sendable {
    var highest: UInt64 = 0
    var bitmap: UInt64 = 0

    mutating func record(_ seq: UInt64) -> MessageFreshness {
        if seq > highest {
            let shift = seq - highest
            bitmap = shift >= 64 ? 0 : bitmap << shift
            bitmap |= 1
            highest = seq
            return .fresh
        }
        let offset = highest - seq
        if offset >= 64 { return .old }
        let mask: UInt64 = 1 << offset
        if bitmap & mask != 0 { return .duplicate }
        bitmap |= mask
        return .fresh
    }
}
