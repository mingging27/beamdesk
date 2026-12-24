import XCTest
@testable import BeamCore

final class ConnectRoutePlannerTests: XCTestCase {

    private let home = NetworkSnapshot(localAddresses: ["192.168.35.40"], hasTailscaleAddress: true)
    private let hotspot = NetworkSnapshot(isMetered: true, localAddresses: ["172.20.10.3"], hasTailscaleAddress: true)

    private func kinds(_ mode: ConnectionMode = .auto, direct: String = "192.168.35.27", tailscale: String = "100.90.1.2", on network: NetworkSnapshot) -> [TransportPathKind] {
        let target = ConnectTarget(directHost: direct, tailscaleHost: tailscale, port: 47920, mode: mode)
        return ConnectRoutePlanner.routes(to: target, from: network).map(\.pathKind)
    }

    func testAtHomeTheDirectAddressComesFirstAndTailscaleIsTheFallback() {
        XCTAssertEqual(kinds(on: home), [.homeWiFi, .tailscale])
    }

    func testOnAMeteredHotspotTailscaleComesFirst() {
        XCTAssertEqual(kinds(on: hotspot), [.tailscale, .homeWiFi])
        // Even when the hotspot happens to use the same address range as home.
        let sameRange = NetworkSnapshot(isMetered: true, localAddresses: ["192.168.35.9"], hasTailscaleAddress: true)
        XCTAssertEqual(kinds(on: sameRange), [.tailscale, .homeWiFi])
    }

    func testAnUnmeteredNetworkWithAnotherAddressRangeIsNotHome() {
        // An Android hotspot or a cafe is not always reported as metered; its address range still gives it away.
        let android = NetworkSnapshot(localAddresses: ["192.168.43.17"], hasTailscaleAddress: true)
        XCTAssertEqual(kinds(on: android), [.tailscale, .homeWiFi])
    }

    func testUnknownAddressesFallBackToTryingDirectFirst() {
        XCTAssertEqual(kinds(on: NetworkSnapshot(localAddresses: [], hasTailscaleAddress: true)), [.homeWiFi, .tailscale])
        // A host name cannot be compared with an address range.
        XCTAssertEqual(kinds(direct: "macbook.local", on: home), [.homeWiFi, .tailscale])
    }

    func testFixedModesUseOnlyTheirOwnAddress() {
        XCTAssertEqual(kinds(.homeWiFi, on: hotspot), [.homeWiFi])
        XCTAssertEqual(kinds(.tailscale, on: home), [.tailscale])
    }

    func testMissingAddressesAreSkipped() {
        XCTAssertEqual(kinds(direct: "", on: home), [.tailscale])
        XCTAssertEqual(kinds(tailscale: "", on: hotspot), [.homeWiFi])
        XCTAssertEqual(kinds(direct: "", tailscale: "", on: home), [])
        XCTAssertEqual(kinds(.tailscale, tailscale: "", on: home), [])
    }

    func testATailscaleAddressTypedIntoTheDirectFieldIsTreatedAsTailscale() {
        XCTAssertEqual(kinds(direct: "100.90.1.2", on: home), [.tailscale], "같은 주소를 두 번 시도하면 안 됩니다.")
    }
}
