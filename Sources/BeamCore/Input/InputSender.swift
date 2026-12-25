import Foundation

/// Sends every input the way that suits it.
///
/// Movements and scrolling are only worth something while they are new, so each goes over UDP once. Clicks and keys must
/// all arrive, in order and without delay. TCP alone is not enough for that: after a lost packet it holds back
/// everything that follows, for 0.3 s and more on a phone hotspot. So they go over TCP, which makes sure that they
/// arrive, and over UDP, where every packet also repeats the ones before.
///
/// While packets wait in line on the way to the Mac (`UplinkBacklog`), every packet makes the ones after it wait longer.
/// Then movements become fewer, and several clicks and keys share one UDP packet. When every click of a fast series was
/// sent over UDP as well, the last ones waited for seconds.
@MainActor
final class InputSender {
    private struct Sent {
        let input: TrackedInputPacket
        let at: TimeInterval
    }

    /// Without the overhead of the packet itself.
    private static let mostBytesInOnePacket = 1_000
    private static let mostRepeated = 8
    private static let repeatFor: TimeInterval = 0.3
    /// Nothing that comes later reveals the loss of the last one, so it is sent again on its own.
    private static let repeatLastFor: TimeInterval = 0.1

    private let session: ClientSecureSessionController
    private let routes = InputRoutePolicy()
    private var nextNumber: UInt32 = 1
    /// The inputs with the numbers just before `nextNumber`, oldest first.
    private var recent: [Sent] = []
    private var recentSentAt: TimeInterval = -.infinity
    private var isNextOnlyOverTCP = false
    private var heldMovement = HeldMovement()

    init(session: ClientSecureSessionController) {
        self.session = session
    }

    /// Call before every login.
    func reset() {
        nextNumber = 1
        recent.removeAll()
        isNextOnlyOverTCP = false
        heldMovement = HeldMovement()
        routes.reset()
    }

    /// The Mac has let go of all buttons.
    func buttonsWereReleased() {
        routes.reset()
    }

    /// Something that went over TCP must arrive before the next input, like the text that ⌘V will paste.
    func holdBehindTCP() {
        isNextOnlyOverTCP = true
    }

    /// - Parameter pause: what `UplinkBacklog` asks for.
    func send(_ input: TrackedInputPacket, at now: TimeInterval, pause: TimeInterval) {
        guard input.event.isMovement else {
            // A click must not overtake the movement to where it happens.
            sendHeldMovement(at: now, pause: pause, evenIfEarly: true)
            sendNow(input, at: now, pause: pause)
            return
        }
        if let earlier = heldMovement.hold(input.event) { sendNow(TrackedInputPacket(event: earlier), at: now, pause: pause) }
        sendHeldMovement(at: now, pause: pause)
    }

    /// Call every few hundredths of a second.
    func tick(at now: TimeInterval, pause: TimeInterval) {
        sendHeldMovement(at: now, pause: pause)
        if pause == 0, let last = recent.last, now - last.at < Self.repeatLastFor { sendRecent(at: now) }
    }

    private func sendHeldMovement(at now: TimeInterval, pause: TimeInterval, evenIfEarly: Bool = false) {
        guard let movement = heldMovement.take(at: now, pause: evenIfEarly ? 0 : pause) else { return }
        sendNow(TrackedInputPacket(event: movement), at: now, pause: pause)
    }

    private func sendNow(_ input: TrackedInputPacket, at now: TimeInterval, pause: TimeInterval) {
        guard routes.route(for: input.event) == .numbered else {
            session.sendDatagram(input.encodeInner())
            return
        }
        let numbered = NumberedInputs(first: nextNumber, inputs: [input]).encodeInner()
        guard session.sendControl(numbered) else { return }
        nextNumber &+= 1
        if isNextOnlyOverTCP || numbered.count > Self.mostBytesInOnePacket / Self.mostRepeated {
            // The Mac holds back later ones until this one arrives.
            isNextOnlyOverTCP = false
            recent.removeAll()
        } else {
            recent.append(Sent(input: input, at: now))
            // It takes up to twice the room of a ping.
            if now - recentSentAt >= 2 * pause { sendRecent(at: now) }
        }
    }

    private func sendRecent(at now: TimeInterval) {
        recent.removeAll { now - $0.at > Self.repeatFor }
        recent = recent.suffix(Self.mostRepeated)
        guard !recent.isEmpty else { return }
        recentSentAt = now
        let numbered = NumberedInputs(first: nextNumber &- UInt32(recent.count), inputs: recent.map(\.input))
        session.sendDatagram(numbered.encodeInner())
    }
}

/// Decides which inputs are numbered. While a button is down, the movements between press and release are too:
/// otherwise a selection would start or end in the wrong place.
public final class InputRoutePolicy: @unchecked Sendable {
    public enum Route: Equatable, Sendable {
        case numbered
        case newestOnly
    }

    private let lock = NSLock()
    private var pressedButtons: Set<UInt8> = []

    public init() {}

    public func reset() {
        lock.withLock {
            pressedButtons.removeAll()
        }
    }

    func route(for event: InputEvent) -> Route {
        lock.withLock {
            switch event {
            case let .mouseDown(button, _, _, _):
                pressedButtons.insert(button)
                return .numbered
            case let .mouseUp(button, _, _):
                pressedButtons.remove(button)
                return .numbered
            case .mouseMove, .mouseMoveDelta:
                return pressedButtons.isEmpty ? .newestOnly : .numbered
            case .scroll:
                return .newestOnly
            case let .scrollEnd(vx, vy):
                // A lost flick only ends early, but a lost stop would leave the page running.
                return vx == 0 && vy == 0 ? .numbered : .newestOnly
            case .keyDown, .keyUp, .keyHoldKeepAlive, .unicodeText, .systemShortcut:
                return .numbered
            }
        }
    }
}
