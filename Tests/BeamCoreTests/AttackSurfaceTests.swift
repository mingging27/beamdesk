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

    func testOnlyAKnownRouterMakesAWiFiTheHomeOne() {
        // Countless routers call themselves 192.168.0.1, so without the router's own address nobody knows whose Wi-Fi it is.
        let home = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "aa:bb:cc:11:22:33")
        let unknown = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1")
        let cafe = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "ff:ee:dd:44:55:66")

        var atHome = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: home)
        XCTAssertTrue(atHome.acceptsLAN(in: home))
        XCTAssertFalse(atHome.evaluateNetworkChange(currentWiFi: unknown), "공유기를 아직 모를 뿐이므로 설정을 끄지는 않습니다.")
        XCTAssertFalse(atHome.acceptsLAN(in: unknown), "어느 Wi-Fi인지 알 때까지는 접속을 받지 않습니다.")
        XCTAssertTrue(atHome.evaluateNetworkChange(currentWiFi: cafe))
        XCTAssertFalse(atHome.acceptsLAN(in: cafe))

        // The first Wi-Fi becomes the home one, but only once its router is known.
        var new = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: nil)
        XCTAssertFalse(new.evaluateNetworkChange(currentWiFi: unknown))
        XCTAssertNil(new.homeSignature)
        XCTAssertFalse(new.evaluateNetworkChange(currentWiFi: home))
        XCTAssertEqual(new.homeSignature, home)
        XCTAssertTrue(new.evaluateNetworkChange(currentWiFi: cafe))

        // What an older version stored without a router would have matched every such Wi-Fi.
        var old = HomeWiFiGuard(allowHomeWiFi: true, homeSignature: unknown)
        XCTAssertFalse(old.evaluateNetworkChange(currentWiFi: home))
        XCTAssertEqual(old.homeSignature, home)
        XCTAssertTrue(old.evaluateNetworkChange(currentWiFi: cafe))

        // Behind a VPN the reader finds no Wi-Fi at all. That changes nothing.
        XCTAssertTrue(HomeWiFiGuard(allowHomeWiFi: true, homeSignature: home).acceptsLAN(in: nil))
        XCTAssertFalse(HomeWiFiGuard(allowHomeWiFi: false, homeSignature: home).acceptsLAN(in: home))
    }

    func testAllowingAWiFiWhoseRouterIsUnknownWaitsForTheRouter() {
        let home = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1", gatewayMAC: "aa:bb:cc:11:22:33")
        let unknown = WiFiNetworkSignature(interfaceName: "en0", gatewayIP: "192.168.0.1")
        var state = HomeWiFiGuard(allowHomeWiFi: false, homeSignature: nil)
        state.setAllowHomeWiFi(true, currentWiFi: unknown)
        XCTAssertNil(state.homeSignature)
        XCTAssertFalse(state.acceptsLAN(in: unknown))
        XCTAssertFalse(state.evaluateNetworkChange(currentWiFi: home))
        XCTAssertTrue(state.acceptsLAN(in: home))
    }
}
