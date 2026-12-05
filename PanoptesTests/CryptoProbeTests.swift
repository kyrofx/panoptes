import CryptoKit
import Foundation
import Testing

/// Confirms the post-quantum primitives Panoptes relies on exist and round-trip on this OS.
struct CryptoProbeTests {
    @Test func xwingHPKERoundTrip() throws {
        let suite = HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256
        let recipient = try XWingMLKEM768X25519.PrivateKey.generate()
        let info = Data("probe".utf8)
        var sender = try HPKE.Sender(recipientKey: recipient.publicKey, ciphersuite: suite, info: info)
        let sealed = try sender.seal(Data("hello".utf8), authenticating: Data("aad".utf8))
        var opener = try HPKE.Recipient(privateKey: recipient, ciphersuite: suite, info: info, encapsulatedKey: sender.encapsulatedKey)
        #expect(try opener.open(sealed, authenticating: Data("aad".utf8)) == Data("hello".utf8))
    }

    @Test func mldsaSignVerify() throws {
        let key = try MLDSA65.PrivateKey()
        let sig = try key.signature(for: Data("msg".utf8), context: Data("ctx".utf8))
        #expect(key.publicKey.isValidSignature(sig, for: Data("msg".utf8), context: Data("ctx".utf8)))
        #expect(!key.publicKey.isValidSignature(sig, for: Data("msg".utf8), context: Data("other".utf8)))
    }
}
