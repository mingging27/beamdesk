import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// What somebody without the key can reach, and what the Mac does with it.
final class AttackSurfaceTests: XCTestCase {

    // MARK: - Where the Mac listens

    func testAWiFiCannotPassForTailscaleByHandingOutItsAddresses() {
        // Any router can give the Mac an address from 100.64.0.0/10. Only Tailscale's own tunnel is Tailscale.
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.64.3.4", on: "en0"), .lan)
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.64.3.4", on: "bridge100"), .usb)
        XCTAssertEqual(NetworkDiscovery.kind(of: "100.88.12.34", on: "utun4"), .tailscale)
        XCTAssertEqual(NetworkDiscovery.kind(of: "10.8.0.2", on: "utun5"), .vpn)
        XCTAssertEqual(NetworkDiscovery.kind(of: "192.168.35.27", on: "en0"), .lan)
    }
}
