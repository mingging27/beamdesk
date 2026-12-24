import CryptoKit
import Darwin
import Foundation
import BeamCore

/// A UDP socket on `127.0.0.1` that never waits.
final class LocalUDPSocket: @unchecked Sendable {
    let fd: Int32
    let port: UInt16

    private init(fd: Int32, port: UInt16) {
        self.fd = fd
        self.port = port
    }

    static func createBoundLoopback() -> LocalUDPSocket? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var flags = fcntl(fd, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(fd, F_SETFL, flags)

        var bufSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            return nil
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &addrLen)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            return nil
        }
        return LocalUDPSocket(fd: fd, port: UInt16(bigEndian: boundAddr.sin_port))
    }

    func send(_ data: Data, toPort port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = sendto(fd, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func receiveOne() -> Data? {
        var buf = [UInt8](repeating: 0, count: 65_536)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0 else { return nil }
        return Data(buf[0..<n])
    }

    func close() {
        Darwin.close(fd)
    }
}

/// A Mac and an iPad that are logged in to each other, both on this computer.
struct LoopbackPair {
    let hostE2EE: E2EESession
    let clientE2EE: E2EESession
    let hostSock: LocalUDPSocket
    let clientSock: LocalUDPSocket

    static func make() -> LoopbackPair? {
        let host = Curve25519.KeyAgreement.PrivateKey(), client = Curve25519.KeyAgreement.PrivateKey()
        guard let hostSecret = try? host.sharedSecretFromKeyAgreement(with: client.publicKey),
              let clientSecret = try? client.sharedSecretFromKeyAgreement(with: host.publicKey),
              let hostSock = LocalUDPSocket.createBoundLoopback(),
              let clientSock = LocalUDPSocket.createBoundLoopback() else {
            return nil
        }
        let salt = Data("beamdesk-local-selfcheck".utf8)
        return LoopbackPair(
            hostE2EE: E2EESession(role: .host, sharedSecret: hostSecret, transcriptSalt: salt),
            clientE2EE: E2EESession(role: .client, sharedSecret: clientSecret, transcriptSalt: salt),
            hostSock: hostSock,
            clientSock: clientSock
        )
    }
}
