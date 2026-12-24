import CryptoKit
import XCTest
@testable import BeamCore

final class NoiseHandshakeTests: XCTestCase {
    /// The published vector for this pattern: github.com/haskell-cryptography/cacophony, vectors/cacophony.txt.
    func testItIsTheRealNoiseProtocol() throws {
        let key = hex("54686973206973206d7920417573747269616e20706572737065637469766521")
        func side(_ ephemeral: String) throws -> NoiseHandshake {
            NoiseHandshake(presharedKey: key, prologue: Data("John Galt".utf8), ephemeral: try .init(rawRepresentation: hex(ephemeral)))
        }
        var iPad = try side("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a")
        var mac = try side("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b")

        let hello = try iPad.hello(payload: Data("Ludwig von Mises".utf8))
        XCTAssertEqual(hello, hex("ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79447c37a89fc17813788d30df2d59501d6066f5f8aecc3406bbd9829f2d24a531b1"))
        let (answer, macSession, received) = try mac.answer(hello, payload: Data("Murray Rothbard".utf8))
        XCTAssertEqual(received, Data("Ludwig von Mises".utf8))
        XCTAssertEqual(answer, hex("95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f1448088432f29d79368ef9de4e1ae7a362fb05bf0ad668e026bf5714554497b3a720461"))
        let iPadSession = try iPad.finish(answer)
        XCTAssertEqual(iPad.hash, hex("9f3b1f9afd7767767b5b9d1069844a6154fdbdcc36dfb3e31c0fffc5c973d530"))
        XCTAssertEqual(mac.hash, iPad.hash)

        // The control channel goes on the way Noise does.
        for (sender, receiver, text, encrypted) in [
            (iPadSession, macSession, "F. A. Hayek", "7c01e898a6201f36aecee532e29cd0b7f8ffa29d3366ad0dce39a6"),
            (macSession, iPadSession, "Carl Menger", "a9ff535aace3db6a1da1a7fb00fe2de2622bb373abad9fb42c00e0"),
            (iPadSession, macSession, "Jean-Baptiste Say", "6cfc49a3e65472edc2d0152abe5ce950170a8a47c959f30bd48b5f0aacf29adbfd")
        ] {
            XCTAssertEqual(try sender.encryptControl(Data(text.utf8)), hex(encrypted))
            XCTAssertEqual(try receiver.decryptControl(hex(encrypted)), Data(text.utf8))
        }
    }

    private func hex(_ text: String) -> Data {
        var rest = Substring(text), out = Data()
        while !rest.isEmpty {
            out.append(UInt8(rest.prefix(2), radix: 16)!)
            rest = rest.dropFirst(2)
        }
        return out
    }
}
