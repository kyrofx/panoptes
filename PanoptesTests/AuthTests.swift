import Foundation
import Testing

@testable import Panoptes

struct AuthTests {
    private func claims(_ json: String) throws -> IDTokenClaims {
        try JSONDecoder().decode(IDTokenClaims.self, from: Data(json.utf8))
    }

    private var future: Int { Int(Date.now.timeIntervalSince1970) + 600 }

    @Test func acceptsAMatchingIDToken() throws {
        let token = try claims(#"{"iss":"https://auth.kyro.dog","sub":"u1","aud":"panoptes","exp":\#(future),"nonce":"n"}"#)
        #expect(token.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
    }

    @Test func rejectsWrongAudienceIssuerNonceOrExpiry() throws {
        let wrongAud = try claims(#"{"iss":"https://auth.kyro.dog","sub":"u1","aud":"other","exp":\#(future),"nonce":"n"}"#)
        #expect(!wrongAud.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
        let wrongIss = try claims(#"{"iss":"https://evil.example","sub":"u1","aud":"panoptes","exp":\#(future),"nonce":"n"}"#)
        #expect(!wrongIss.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
        let wrongNonce = try claims(#"{"iss":"https://auth.kyro.dog","sub":"u1","aud":"panoptes","exp":\#(future),"nonce":"x"}"#)
        #expect(!wrongNonce.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
        let expired = try claims(#"{"iss":"https://auth.kyro.dog","sub":"u1","aud":"panoptes","exp":1000,"nonce":"n"}"#)
        #expect(!expired.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
    }

    @Test func multipleAudiencesRequireMatchingAzp() throws {
        let noAzp = try claims(#"{"iss":"https://auth.kyro.dog","sub":"u1","aud":["panoptes","x"],"exp":\#(future),"nonce":"n"}"#)
        #expect(!noAzp.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
        let azp = try claims(
            #"{"iss":"https://auth.kyro.dog","sub":"u1","aud":["panoptes","x"],"azp":"panoptes","exp":\#(future),"nonce":"n"}"#)
        #expect(azp.isValid(issuer: "https://auth.kyro.dog", clientID: "panoptes", nonce: "n"))
    }

    @Test func pkceVerifierIsLongAndRandom() {
        let a = PKCE.verifier()
        let b = PKCE.verifier()
        #expect(a.count >= 43)
        #expect(a != b)
    }

    @Test func realtimeURLIsAlwaysSecure() {
        #expect(AppConfig.realtimeURL.scheme == "wss")
    }
}
