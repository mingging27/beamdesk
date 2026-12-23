#if canImport(XCTest)
import XCTest
import CryptoKit
@testable import BeamCore

final class BeamCoreTests: XCTestCase {
    func testE2EEAndXORFECRoundtrip() throws {
        let cPriv = Curve25519.KeyAgreement.PrivateKey()
        let sPriv = Curve25519.KeyAgreement.PrivateKey()
        let cShared = try cPriv.sharedSecretFromKeyAgreement(with: sPriv.publicKey)
        let sShared = try sPriv.sharedSecretFromKeyAgreement(with: cPriv.publicKey)
        let transcript = E2EESession.buildTranscript(
            clientPubKey: cPriv.publicKey.rawRepresentation,
            serverPubKey: sPriv.publicKey.rawRepresentation,
            clientNonce: E2EESession.randomBytes(16),
            serverNonce: E2EESession.randomBytes(16),
            clientDeviceID: "ipad",
            hostID: "mac"
        )
        let host = E2EESession(role: .host, sharedSecret: sShared, transcriptSalt: transcript)
        let client = E2EESession(role: .client, sharedSecret: cShared, transcriptSalt: transcript)
        let plain = Data("BeamDesk XCTest".utf8)
        let cipher = try host.encryptControl(plain)
        XCTAssertEqual(try client.decryptControl(cipher), plain)
    }
}
#endif
