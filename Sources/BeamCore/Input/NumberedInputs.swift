import Foundation

/// Clicks and keys on their way to the Mac. Every session numbers them from 1, without gaps.
///
/// Layout: `[number of the first:4]`, then `[length:2][TrackedInputPacket]` for each.
public struct NumberedInputs: Equatable, Sendable {
    public let first: UInt32
    public let inputs: [TrackedInputPacket]

    public init(first: UInt32, inputs: [TrackedInputPacket]) {
        self.first = first
        self.inputs = inputs
    }

    public init?(body: Data) {
        guard let first = body.readBigEndianUInt32(at: 0) else { return nil }
        var rest = body.dropFirst(4)
        var inputs: [TrackedInputPacket] = []
        while !rest.isEmpty {
            guard let length = rest.readBigEndianUInt16(at: 0).map(Int.init), rest.count >= 2 + length,
                  let input = TrackedInputPacket.decodeBody(Data(rest.dropFirst(2).prefix(length))) else { return nil }
            inputs.append(input)
            rest = rest.dropFirst(2 + length)
        }
        guard !inputs.isEmpty else { return nil }
        self.init(first: first, inputs: inputs)
    }

    public func encodeInner() -> Data {
        var out = Data([InnerPayloadType.numberedInputs.rawValue])
        out.appendBigEndian(first)
        for body in inputs.map({ $0.encodeBody() }) {
            out.appendBigEndian(UInt16(body.count))
            out.append(body)
        }
        return out
    }
}

/// Turns the copies of all inputs, which arrive over TCP and UDP, back into one sequence.
public struct InputOrder {
    private var next: UInt32 = 1
    /// Arrived before the one that comes first.
    private var early: [UInt32: TrackedInputPacket] = [:]

    public init() {}

    /// Returns what can be carried out now: every input once, and none before the ones that came before it.
    public mutating func received(_ numbered: NumberedInputs) -> [TrackedInputPacket] {
        for (offset, input) in numbered.inputs.enumerated() {
            let number = numbered.first &+ UInt32(offset)
            if number >= next { early[number] = input }
        }
        var due: [TrackedInputPacket] = []
        while let input = early.removeValue(forKey: next) {
            due.append(input)
            next &+= 1
        }
        return due
    }
}
