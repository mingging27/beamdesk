import Foundation

/// Names one connection attempt. Every event carries it, so a late event from a connection that was already
/// given up is never mistaken for one about the current connection.
public typealias ClientLinkID = UInt64

/// Decides when the iPad opens, gives up on, and reopens its connection to the Mac.
///
/// A pure value: events and the current time go in, actions come out. It owns no socket and no timer, so every
/// order of network changes, silences and late events can be tested without a network.
public struct ClientLinkMachine: Sendable {
    public enum Step: Equatable, Sendable {
        case reaching
        case authenticating
        /// Pairing only: the Mac shows its "allow this iPad" prompt.
        case waitingForApproval
        case checkingUDP
    }

    public enum Status: Equatable, Sendable {
        case idle
        case connecting(TransportPathKind, Step)
        case connected(TransportPathKind)
        /// The connection was lost and is being reopened, so the last picture is still worth showing.
        case reconnecting(TransportPathKind)
        case waitingForNetwork
        /// The app is in the background.
        case paused
        case failed(String)

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    public enum RouteFailure: Equatable, Sendable {
        case unreachable(String)
        /// Something answered but could not prove that it is the paired Mac.
        case notOurMac(String)
        case refused(String)
        case versionMismatch
    }

    public enum Event: Equatable, Sendable {
        case start(ConnectTarget, NetworkSnapshot)
        case stop
        /// The system cannot send anything to the Mac for now, but keeps trying.
        case waiting(ClientLinkID, reason: String)
        case tcpReady(ClientLinkID)
        case hostProved(ClientLinkID)
        case sessionAccepted(ClientLinkID)
        case udpAnswered(ClientLinkID)
        case routeFailed(ClientLinkID, RouteFailure)
        /// The Mac said over the encrypted channel that it is done. Nothing may reconnect after that.
        case hostEndedSession(ClientLinkID, reason: String)
        case networkChanged(NetworkSnapshot)
        case enteredBackground
        case returnedToForeground
        /// Expected every 0.1 s. `lastHeardAt` is when the last authentic packet from the Mac arrived.
        case tick(lastHeardAt: TimeInterval?)
    }

    /// `open` is never returned while another link is open; `close` always comes first.
    public enum Action: Equatable, Sendable {
        case open(ClientLinkID, ConnectRoute)
        case close
        case beginHandshake
        case startUDP(ConnectRoute)
        case sendUDPProbe
        case pauseStream
        case resumeStream
    }

    private enum Phase: Equatable, Sendable {
        case idle
        case connecting(Step, since: TimeInterval)
        case connected(since: TimeInterval)
        case betweenRounds(retryAt: TimeInterval)
        case waitingForNetwork
        /// In the background without a connection; coming back opens a new one.
        case suspended
        case failed(String)
    }

    private(set) var currentLink: ClientLinkID = 0

    private var phase: Phase = .idle
    private var target = ConnectTarget(directHost: "", tailscaleHost: "", port: 0)
    private var network = NetworkSnapshot(localAddresses: [], hasTailscaleAddress: false)

    /// The route of the current or last link, and the network it was opened on.
    private var route: ConnectRoute?
    private var linkNetwork = NetworkSnapshot(localAddresses: [], hasTailscaleAddress: false)

    private var usableRoutes: [ConnectRoute] = []
    private var untriedRoutes: [ConnectRoute] = []
    private var finishedRounds = 0
    private var tryingSince: TimeInterval = 0
    private var failures: [TransportPathKind: String] = [:]
    /// Why the current link could not send anything yet, when the system knows.
    private var obstacle: String?

    private var lastWorking: (network: NetworkSnapshot, kind: TransportPathKind)?
    private var isPaused = false
    private var lastProbeAt: TimeInterval = 0
    private var lastTickAt: TimeInterval = 0
    /// Silence before this moment does not count.
    private var listeningSince: TimeInterval = 0
    /// Set after coming back to the foreground until the Mac is heard again.
    private var resumedAt: TimeInterval?

    public init() {}

    public var status: Status {
        let kind = route?.pathKind ?? .homeWiFi
        switch phase {
        case .idle: return .idle
        case .connected: return isPaused ? .paused : .connected(kind)
        case .suspended: return .paused
        case .waitingForNetwork: return .waitingForNetwork
        case let .failed(reason): return .failed(reason)
        case let .connecting(step, _): return lastWorking == nil ? .connecting(kind, step) : .reconnecting(kind)
        case .betweenRounds: return lastWorking == nil ? .connecting(kind, .reaching) : .reconnecting(kind)
        }
    }

    mutating func handle(_ event: Event, at now: TimeInterval) -> [Action] {
        switch event {
        case let .start(target, network):
            let closing = closeLink()
            self.target = target
            self.network = network
            lastWorking = nil
            isPaused = false
            lastTickAt = now
            return closing + tryAllRoutes(at: now)

        case .stop:
            let closing = closeLink()
            phase = .idle
            return closing

        case let .waiting(link, reason):
            if link == currentLink { obstacle = reason }
            return []

        case let .tcpReady(link):
            guard case .connecting(.reaching, _) = phase, link == currentLink else { return [] }
            phase = .connecting(.authenticating, since: now)
            return [.beginHandshake]

        case let .hostProved(link):
            guard case .connecting(.authenticating, _) = phase, link == currentLink, target.isPairing else { return [] }
            phase = .connecting(.waitingForApproval, since: now)
            return []

        case let .sessionAccepted(link):
            guard case let .connecting(step, _) = phase, link == currentLink, let route,
                  step == .authenticating || step == .waitingForApproval else { return [] }
            target.isPairing = false
            phase = .connecting(.checkingUDP, since: now)
            lastProbeAt = now
            return [.startUDP(route), .sendUDPProbe]

        case let .udpAnswered(link):
            guard case .connecting(.checkingUDP, _) = phase, link == currentLink, let route else { return [] }
            phase = .connected(since: now)
            lastWorking = (linkNetwork, route.pathKind)
            listeningSince = now
            resumedAt = nil
            return []

        case let .routeFailed(link, failure):
            guard isLinkOpen, link == currentLink else { return [] }
            return leaveRoute(failure, at: now)

        case let .hostEndedSession(link, reason):
            guard isLinkOpen, link == currentLink else { return [] }
            let closing = closeLink()
            phase = .failed(reason)
            return closing

        case let .networkChanged(network):
            self.network = network
            return adaptToNetwork(at: now)

        case .enteredBackground:
            switch phase {
            case .connected:
                guard !isPaused else { return [] }
                isPaused = true
                return [.pauseStream]
            case .connecting, .betweenRounds, .waitingForNetwork:
                return suspend()
            case .idle, .suspended, .failed:
                return []
            }

        case .returnedToForeground:
            lastTickAt = now
            if case .suspended = phase { return tryAllRoutes(at: now) }
            guard case .connected = phase, isPaused else { return [] }
            isPaused = false
            guard !network.isReachable || network.isSameNetwork(as: linkNetwork) else {
                return closeLink() + tryAllRoutes(at: now)
            }
            resumedAt = now
            listeningSince = now
            return [.resumeStream]

        case let .tick(lastHeardAt):
            return tick(lastHeardAt: lastHeardAt, at: now)
        }
    }

    // MARK: - Links and routes

    private var isLinkOpen: Bool {
        switch phase {
        case .connecting, .connected: return true
        case .idle, .betweenRounds, .waitingForNetwork, .suspended, .failed: return false
        }
    }

    /// The caller sets the next phase.
    private mutating func closeLink() -> [Action] {
        isPaused = false
        return isLinkOpen ? [.close] : []
    }

    private mutating func suspend() -> [Action] {
        let closing = closeLink()
        phase = .suspended
        return closing
    }

    private mutating func tryAllRoutes(at now: TimeInterval) -> [Action] {
        guard network.isReachable else {
            phase = .waitingForNetwork
            return []
        }
        usableRoutes = ConnectRoutePlanner.routes(to: target, from: network)
        if let lastWorking, lastWorking.network.isSameNetwork(as: network),
           let index = usableRoutes.firstIndex(where: { $0.pathKind == lastWorking.kind }) {
            usableRoutes.insert(usableRoutes.remove(at: index), at: 0)
        }
        guard !usableRoutes.isEmpty else {
            phase = .failed("연결할 맥 주소가 없습니다. QR을 다시 스캔하거나 설정에서 주소를 확인해 주세요.")
            return []
        }
        failures = [:]
        finishedRounds = 0
        tryingSince = now
        untriedRoutes = usableRoutes
        return openNextRoute(at: now)
    }

    private mutating func openNextRoute(at now: TimeInterval) -> [Action] {
        guard !untriedRoutes.isEmpty else {
            finishRound(at: now)
            return []
        }
        let next = untriedRoutes.removeFirst()
        currentLink += 1
        route = next
        obstacle = nil
        linkNetwork = network
        phase = .connecting(.reaching, since: now)
        return [.open(currentLink, next)]
    }

    private mutating func leaveRoute(_ failure: RouteFailure, at now: TimeInterval) -> [Action] {
        if case .connected = phase {
            return isPaused ? suspend() : closeLink() + tryAllRoutes(at: now)
        }
        let closing = closeLink()
        if case .connecting(.waitingForApproval, _) = phase {
            // The Mac used up the one-time code when it asked for approval, so no other route can finish this pairing.
            phase = .failed(failure.isFinal ? failure.message : "\(failure.message)\n맥에서 QR을 새로 띄워 다시 스캔해 주세요.")
            return closing
        }
        guard let route else { return closing }
        failures[route.pathKind] = failure.message
        if failure.isFinal {
            // Asking the same machine again would give the same answer, and the Mac locks out repeated failures.
            usableRoutes.removeAll { $0 == route }
            if usableRoutes.isEmpty {
                phase = .failed(failure.message)
                return closing
            }
        }
        return closing + openNextRoute(at: now)
    }

    private mutating func finishRound(at now: TimeInterval) {
        finishedRounds += 1
        let isOver = lastWorking == nil
            ? finishedRounds >= Limits.firstConnectRounds
            : now - tryingSince >= Limits.reconnectWindow
        phase = isOver ? .failed(explanation) : .betweenRounds(retryAt: now + Limits.pause(afterRound: finishedRounds))
    }

    private mutating func adaptToNetwork(at now: TimeInterval) -> [Action] {
        let moved = !network.isSameNetwork(as: linkNetwork)
        switch phase {
        case .idle, .suspended, .failed:
            return []
        case .waitingForNetwork:
            return tryAllRoutes(at: now)
        case .connecting, .betweenRounds:
            return moved ? closeLink() + tryAllRoutes(at: now) : []
        case .connected:
            // A short drop may come back to the same network, so an unreachable one is left to the silence limit.
            return moved && network.isReachable && !isPaused ? closeLink() + tryAllRoutes(at: now) : []
        }
    }

    private mutating func tick(lastHeardAt: TimeInterval?, at now: TimeInterval) -> [Action] {
        // While the app was stuck or suspended nobody could have noticed an answer.
        let gap = now - lastTickAt
        let frozen = gap > Limits.longestNormalTickGap ? gap : 0
        lastTickAt = now

        switch phase {
        case let .connecting(step, since):
            let started = since + frozen
            phase = .connecting(step, since: started)
            let kind = route?.pathKind ?? .tailscale
            if now - started >= Limits.time(for: step, over: kind, isPairing: target.isPairing) {
                let known = step == .reaching ? obstacle : nil
                return leaveRoute(.unreachable(known ?? step.timeoutMessage), at: now)
            }
            if step == .checkingUDP, now - lastProbeAt >= Limits.probeInterval {
                lastProbeAt = now
                return [.sendUDPProbe]
            }
            return []

        case let .connected(since):
            guard !isPaused, let route else { return [] }
            if frozen > 0 { listeningSince = now }
            if let resumedAt, let lastHeardAt, lastHeardAt > resumedAt { self.resumedAt = nil }
            let silence = now - max(lastHeardAt ?? since, listeningSince)
            let isLost = resumedAt != nil
                ? silence >= Limits.silenceAfterResume(over: route.pathKind)
                : now - since >= Limits.settlingTime && silence >= Limits.silence(over: route.pathKind)
            guard isLost else { return [] }
            return closeLink() + tryAllRoutes(at: now)

        case let .betweenRounds(retryAt):
            guard now >= retryAt else { return [] }
            untriedRoutes = usableRoutes
            return openNextRoute(at: now)

        case .idle, .waitingForNetwork, .suspended, .failed:
            return []
        }
    }

    private var explanation: String {
        let isAway = ConnectRoutePlanner.isAway(network, from: target)
        var lines = ["맥에 연결하지 못했습니다."]
        if let reason = failures[.homeWiFi] {
            lines.append("• 집 Wi-Fi: \(isAway ? "iPad가 지금 다른 네트워크에 있습니다." : reason)")
        }
        if let reason = failures[.tailscale] { lines.append("• Tailscale: \(reason)") }
        lines.append(advice(isAway: isAway))
        return lines.joined(separator: "\n")
    }

    private func advice(isAway: Bool) -> String {
        if failures[.tailscale] != nil, !network.hasTailscaleAddress {
            return "iPad에서 Tailscale 앱을 켜고 다시 시도해 주세요."
        }
        if isAway, failures[.tailscale] == Step.reaching.timeoutMessage {
            // Seen after moving from Wi-Fi to a phone hotspot: Tailscale on the iPad said it was on, but answered nobody.
            return "iPad의 Tailscale 앱에서 스위치를 껐다가 켜고 다시 시도해 주세요. 그래도 안 되면 맥이 켜져 있는지 확인해 주세요."
        }
        return "맥의 BeamDesk 창에 [호스트 중지]가 보이는지 확인해 주세요. [호스트 시작]이 보이면 눌러 주세요."
    }
}

private extension ClientLinkMachine.RouteFailure {
    var message: String {
        switch self {
        case let .unreachable(text), let .notOurMac(text), let .refused(text): return text
        case .versionMismatch: return BeamWire.versionMismatchUserMessage
        }
    }

    /// Something answered, so trying again cannot help.
    var isFinal: Bool {
        if case .unreachable = self { return false }
        return true
    }
}

private extension ClientLinkMachine.Step {
    var timeoutMessage: String {
        switch self {
        case .reaching: return "응답이 없습니다."
        case .authenticating: return "연결은 됐지만 로그인에 답이 없습니다."
        case .waitingForApproval: return "맥에서 승인 버튼을 누르지 않았습니다."
        case .checkingUDP: return "영상을 보내는 UDP가 막혀 있습니다."
        }
    }
}

/// Tailscale limits allow for a relayed first answer (up to 1.7 s measured on a phone hotspot) and for the 0.3–1.4 s
/// stalls measured during the first seconds after it wakes up.
private enum Limits {
    static let firstConnectRounds = 2
    static let reconnectWindow: TimeInterval = 120
    static let probeInterval: TimeInterval = 0.25
    /// Silence is not judged while a new connection is still starting its stream.
    static let settlingTime: TimeInterval = 5
    static let longestNormalTickGap: TimeInterval = 1

    static func time(for step: ClientLinkMachine.Step, over kind: TransportPathKind, isPairing: Bool) -> TimeInterval {
        switch (step, kind) {
        // TCP repeats a lost first packet after one second. The first pairing also waits for iPadOS's local network prompt.
        case (.reaching, .homeWiFi): return isPairing ? 8 : 1.5
        case (.reaching, .tailscale): return 5
        case (.authenticating, .homeWiFi): return 3
        case (.checkingUDP, .homeWiFi): return 2
        case (.authenticating, .tailscale), (.checkingUDP, .tailscale): return 6
        case (.waitingForApproval, _): return 65 // the Mac's own prompt closes after 60 s
        }
    }

    static func silence(over kind: TransportPathKind) -> TimeInterval {
        kind == .homeWiFi ? 1.5 : 3
    }

    static func silenceAfterResume(over kind: TransportPathKind) -> TimeInterval {
        kind == .homeWiFi ? 0.6 : 1
    }

    static func pause(afterRound round: Int) -> TimeInterval {
        [0.5, 1, 2][safe: round - 1] ?? 3
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
