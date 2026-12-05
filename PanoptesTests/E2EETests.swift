import CryptoKit
import Foundation
import Testing

@testable import Panoptes

/// In-memory stand-in for the server's key directory and grant mailbox.
final class FakeKeyServer {
    var bundles: [String: [DeviceKeyBundle]] = [:]
    var grants: [GrantSet] = []
    var requests: [(from: Data, epoch: Data)] = []
    /// Lets a test play a malicious server.
    var tamperBundles: (([DeviceKeyBundle]) -> [DeviceKeyBundle])?
}

final class FakeTransport: KeyTransport {
    let server: FakeKeyServer
    var keyId = Data()
    init(_ server: FakeKeyServer) { self.server = server }

    func publish(bundle: DeviceKeyBundle) async throws {
        server.bundles[bundle.userId, default: []].removeAll { $0.keyId == bundle.keyId }
        server.bundles[bundle.userId, default: []].append(bundle)
    }
    func fetchBundles(userIds: [String]) async throws -> [DeviceKeyBundle] {
        let result = userIds.flatMap { server.bundles[$0] ?? [] }
        return server.tamperBundles?(result) ?? result
    }
    func publish(grants: GrantSet) async throws { server.grants.append(grants) }
    func pendingGrants() async throws -> [GrantSet] { server.grants.filter { $0.audience.contains(keyId) } }
    func requestGrant(fromKeyId: Data, epochId: Data) async throws { server.requests.append((fromKeyId, epochId)) }
}

struct Device {
    let engine: E2EE
    let transport: FakeTransport
    var userId: String { engine.identity!.userId }
    var keyId: Data { engine.identity!.keyId }
}

@MainActor
func makeDevice(_ userId: String, on server: FakeKeyServer) async throws -> Device {
    let engine = E2EE(persist: false)
    let transport = FakeTransport(server)
    engine.transport = transport
    try engine.activate(userId: userId)
    transport.keyId = engine.identity!.keyId
    try await engine.publishIdentityIfNeeded()
    return Device(engine: engine, transport: transport)
}

nonisolated struct Payload: Codable, Equatable, Sendable { var text: String }

@MainActor
struct E2EETests {
    @Test func keySizesMatchTheWireContract() throws {
        let identity = try DeviceIdentity.ephemeral(userId: "a")
        #expect(identity.bundle.kem.count == 1216)
        #expect(identity.bundle.mldsa65.count == 1952)
        #expect(identity.bundle.ed25519.count == 32)
        #expect(identity.bundle.keyId.count == 16)
        #expect(DeviceIdentity.isValid(identity.bundle))
    }

    @Test func roundTripBetweenUsers() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)

        let message = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"])
        #expect(message.missing.isEmpty)
        #expect(message.audience == ["alice", "bob"])
        let opened = try await bob.engine.open(message.sealed, as: Payload.self, kind: .ping)
        #expect(opened.value.text == "hi")
        #expect(opened.fromUserId == "alice")
        #expect(opened.isFresh)
    }

    @Test func senderCanOpenItsOwnMessages() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        let message = try await alice.engine.seal(Payload(text: "trip"), kind: .trip, to: ["bob"])
        #expect(try await alice.engine.open(message.sealed, as: Payload.self, kind: .trip).value.text == "trip")
    }

    @Test func ownOtherDevicesAreInTheAudience() async throws {
        let server = FakeKeyServer()
        let phone = try await makeDevice("alice", on: server)
        let ipad = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        let message = try await phone.engine.seal(Payload(text: "loc"), kind: .location, to: ["bob"])
        #expect(try await ipad.engine.open(message.sealed, as: Payload.self, kind: .location).value.text == "loc")
    }

    @Test func tamperedCiphertextIsRejected() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        var sealed = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"]).sealed
        sealed.ciphertext[sealed.ciphertext.startIndex] ^= 0x01
        await #expect(throws: E2EEError.badSignature) { try await bob.engine.open(sealed, as: Payload.self, kind: .ping) }
    }

    @Test func tamperedHeaderIsRejected() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        var sealed = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"]).sealed
        sealed.seq += 1
        await #expect(throws: E2EEError.badSignature) { try await bob.engine.open(sealed, as: Payload.self, kind: .ping) }
        sealed.seq -= 1
        sealed.sentAt += 1
        await #expect(throws: E2EEError.badSignature) { try await bob.engine.open(sealed, as: Payload.self, kind: .ping) }
    }

    @Test func kindConfusionIsRejected() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        var sealed = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"]).sealed
        await #expect(throws: E2EEError.wrongKind) { try await bob.engine.open(sealed, as: Payload.self, kind: .sos) }
        // Relabelling the kind breaks the signature and the per-kind key.
        sealed.kind = .sos
        await #expect(throws: E2EEError.badSignature) { try await bob.engine.open(sealed, as: Payload.self, kind: .sos) }
    }

    @Test func impersonatingAnotherUserIsRejected() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        _ = try await makeDevice("carol", on: server)
        let genuine = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob", "carol"]).sealed
        var forged = genuine
        forged.fromUserId = "carol"
        // Before Bob knows Alice's key, the key ID simply isn't Carol's.
        await #expect(throws: E2EEError.unknownSender) { try await bob.engine.open(forged, as: Payload.self, kind: .ping) }
        _ = try await bob.engine.open(genuine, as: Payload.self, kind: .ping)
        // Once he does, the claimed user doesn't match the key's owner.
        await #expect(throws: E2EEError.senderMismatch) { try await bob.engine.open(forged, as: Payload.self, kind: .ping) }
    }

    @Test func outsidersCannotOpen() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        let eve = try await makeDevice("eve", on: server)
        let sealed = try await alice.engine.seal(Payload(text: "secret"), kind: .ping, to: ["bob"]).sealed
        await #expect(throws: E2EEError.missingEpochKey) { try await eve.engine.open(sealed, as: Payload.self, kind: .ping) }
        #expect(server.requests.count == 1)
        // Eve can't use Bob's grant either.
        await #expect(throws: E2EEError.notInAudience) { try await eve.engine.receive(server.grants[0]) }
    }

    @Test func replaysAreFlagged() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        let sealed = try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"]).sealed
        #expect(try await bob.engine.open(sealed, as: Payload.self, kind: .ping).freshness == .fresh)
        #expect(try await bob.engine.open(sealed, as: Payload.self, kind: .ping).freshness == .duplicate)
    }

    @Test func removingARecipientRotatesTheEpoch() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        let carol = try await makeDevice("carol", on: server)
        let first = try await alice.engine.seal(Payload(text: "1"), kind: .location, to: ["bob", "carol"]).sealed
        #expect(try await carol.engine.open(first, as: Payload.self, kind: .location).value.text == "1")
        let second = try await alice.engine.seal(Payload(text: "2"), kind: .location, to: ["bob"]).sealed
        #expect(second.epochId != first.epochId)
        #expect(try await bob.engine.open(second, as: Payload.self, kind: .location).value.text == "2")
        await #expect(throws: E2EEError.missingEpochKey) { try await carol.engine.open(second, as: Payload.self, kind: .location) }
    }

    @Test func sameAudienceReusesTheEpoch() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        let first = try await alice.engine.seal(Payload(text: "1"), kind: .location, to: ["bob"]).sealed
        let second = try await alice.engine.seal(Payload(text: "2"), kind: .location, to: ["bob"]).sealed
        #expect(first.epochId == second.epochId)
        #expect(second.seq == first.seq + 1)
        #expect(server.grants.count == 1)
    }

    @Test func forgedGrantSetIsRejected() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        _ = try await alice.engine.seal(Payload(text: "1"), kind: .ping, to: ["bob"])
        var set = server.grants[0]
        set.createdAt += 1
        await #expect(throws: E2EEError.badSignature) { try await bob.engine.receive(set) }
    }

    @Test func invalidBundlesFromTheServerAreIgnored() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        // The server swaps Bob's encryption key for one it controls, keeping his key ID.
        let attacker = try DeviceIdentity.ephemeral(userId: "bob")
        server.tamperBundles = { bundles in
            bundles.map { bundle in
                guard bundle.keyId == bob.keyId else { return bundle }
                var forged = bundle
                forged.kem = attacker.bundle.kem
                return forged
            }
        }
        await #expect(throws: E2EEError.noRecipients) {
            try await alice.engine.seal(Payload(text: "hi"), kind: .ping, to: ["bob"])
        }
    }

    @Test func newDeviceIsReportedAndVoidsVerification() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        _ = try await alice.engine.seal(Payload(text: "1"), kind: .ping, to: ["bob"])
        alice.engine.setVerified("bob", true)
        #expect(alice.engine.isVerified("bob"))

        _ = try await makeDevice("bob", on: server)
        alice.engine.keysChanged(for: "bob")
        _ = try await alice.engine.seal(Payload(text: "2"), kind: .ping, to: ["bob"])
        #expect(!alice.engine.isVerified("bob"))
        #expect(alice.engine.keyChanges.first?.userId == "bob")
        #expect(alice.engine.keyChanges.first?.wasVerified == true)
    }

    @Test func safetyNumbersMatchOnBothSides() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        let fromAlice = await alice.engine.safetyNumber(with: "bob")
        let fromBob = await bob.engine.safetyNumber(with: "alice")
        #expect(fromAlice != nil)
        #expect(fromAlice == fromBob)
        #expect(fromAlice?.count == 60)
    }

    @Test func recipientsWithoutKeysAreReported() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        _ = try await makeDevice("bob", on: server)
        let message = try await alice.engine.seal(Payload(text: "sos"), kind: .sos, to: ["bob", "dan"])
        #expect(message.missing == ["dan"])
        #expect(!message.audience.contains("dan"))
    }

    @Test func keyRequestFromAudienceDeviceResendsGrants() async throws {
        let server = FakeKeyServer()
        let alice = try await makeDevice("alice", on: server)
        let bob = try await makeDevice("bob", on: server)
        let sealed = try await alice.engine.seal(Payload(text: "1"), kind: .ping, to: ["bob"]).sealed
        server.grants.removeAll()
        let resend = await alice.engine.handleKeyRequest(requesterUserId: "bob", requesterKeyId: bob.keyId, epochId: sealed.epochId)
        #expect(!resend)
        #expect(server.grants.count == 1)
    }

    @Test func linkCipherRoundTripAndFragment() throws {
        let key = LinkCipher.newKey()
        let url = LinkCipher.url(URL(string: "https://panoptes.kyro.dog/s/AB12CD")!, key: key)
        #expect(url.absoluteString.hasPrefix("https://panoptes.kyro.dog/s/AB12CD#k="))
        #expect(LinkCipher.key(from: url) == key)
        let box = try LinkCipher.seal(Data("loc".utf8), key: key, linkCode: "AB12CD")
        #expect(try LinkCipher.open(box, key: key, linkCode: "AB12CD") == Data("loc".utf8))
        #expect(throws: (any Error).self) { try LinkCipher.open(box, key: key, linkCode: "ZZ99ZZ") }
    }

    @Test func talkFramesAreBoundToSessionAndOrder() throws {
        let key = FrameCipher.newSessionKey()
        let box = try FrameCipher.seal(Data([1, 2, 3]), key: key, sessionId: "t1", seq: 4)
        #expect(try FrameCipher.open(box, key: key, sessionId: "t1", seq: 4) == Data([1, 2, 3]))
        #expect(throws: (any Error).self) { try FrameCipher.open(box, key: key, sessionId: "t1", seq: 5) }
        #expect(throws: (any Error).self) { try FrameCipher.open(box, key: key, sessionId: "t2", seq: 4) }
    }

    @Test func replayWindowHandlesReordering() {
        var window = ReplayWindow()
        #expect(window.record(5) == .fresh)
        #expect(window.record(3) == .fresh)
        #expect(window.record(3) == .duplicate)
        #expect(window.record(5) == .duplicate)
        #expect(window.record(200) == .fresh)
        #expect(window.record(100) == .old)
        #expect(window.record(199) == .fresh)
    }

    @Test func transcriptFieldsCannotBeShifted() {
        var a = Transcript("x")
        a.append("ab")
        a.append("c")
        var b = Transcript("x")
        b.append("a")
        b.append("bc")
        #expect(a.bytes != b.bytes)
    }
}
