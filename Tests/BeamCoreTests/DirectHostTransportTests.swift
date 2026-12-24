import Foundation
import Network
import XCTest
@testable import BeamCore
@testable import BeamHostKit

/// The Mac's real sockets, reached from the same computer. Everything else is tested on a simulated network.
final class DirectHostTransportTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.ipad")
    private let port = UInt16.random(in: 49_152...65_000)
    private let transport = DirectHostTransport()

    override func tearDown() {
        transport.stop()
        super.tearDown()
    }

    func testPacketsGoBothWaysOverTCPAndUDP() async throws {
        transport.onControlPacket = { [weak transport] packet, _, _, id in transport?.sendControl(packet, to: id) }
        transport.onUDPDatagram = { [weak transport] packet, _, id in transport?.sendUDP(packet, to: id) }
        try transport.start(port: port, bindAddresses: [("127.0.0.1", .homeWiFi)])
        let packet = OuterPacket(type: .clientHello, payload: Data("안녕".utf8))

        let tcp = try await connect(using: .tcp)
        let tcpAnswer = await answer(to: packet.encodeTCPFramed(), over: tcp)
        XCTAssertEqual(tcpAnswer, packet.encodeTCPFramed())

        let udp = try await connect(using: .udp)
        let udpAnswer = await answer(to: packet.encode(), over: udp)
        XCTAssertEqual(udpAnswer, packet.encode())
    }

    /// The Mac app runs for weeks and may only have a few hundred sockets open.
    func testNothingStaysOpenAfterTheIPadLeft() async throws {
        let left = Counter()
        transport.onControlDisconnected = { _, _ in left.increment() }
        try transport.start(port: port, bindAddresses: [("127.0.0.1", .homeWiFi)])

        try await connect(using: .tcp).cancel()
        await wait { left.count == 1 }
        let before = openSockets
        for _ in 0..<5 { try await connect(using: .tcp).cancel() }
        await wait { left.count == 6 && self.openSockets <= before }

        XCTAssertEqual(left.count, 6)
        XCTAssertLessThanOrEqual(openSockets, before, "iPad가 끊은 연결의 소켓을 맥도 닫아야 합니다.")
    }

    // MARK: - An iPad

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    private struct NoAnswer: Error {}

    /// The Mac may need a moment until it listens.
    private func connect(using parameters: NWParameters) async throws -> NWConnection {
        for _ in 0..<40 {
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: port), using: parameters)
            let isReady = await withCheckedContinuation { continuation in
                let answer = OnceContinuation<Bool>(continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: answer.resume(returning: true)
                    case .waiting, .failed, .cancelled: answer.resume(returning: false)
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
            if isReady { return connection }
            connection.cancel()
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NoAnswer()
    }

    private func answer(to data: Data, over connection: NWConnection) async -> Data? {
        defer { connection.cancel() }
        return await withCheckedContinuation { continuation in
            let answer = OnceContinuation<Data?>(continuation)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in answer.resume(returning: data) }
            connection.send(content: data, completion: .idempotent)
            queue.asyncAfter(deadline: .now() + 3) { answer.resume(returning: nil) }
        }
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<60 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private var openSockets: Int {
        (Int32(0)..<1_024).filter { descriptor in
            var status = stat()
            return fstat(descriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK
        }.count
    }
}
