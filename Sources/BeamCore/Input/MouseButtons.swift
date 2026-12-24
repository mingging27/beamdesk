/// Which buttons of a mouse or trackpad are down.
///
/// With it the Mac hears of a press the moment it happens. A tap gesture would only tell when the button is up again,
/// and every click would come about 0.1 s later than on the Mac itself.
public struct MouseButtons {
    public struct Change: Equatable {
        public var pressed: [UInt8] = []
        public var released: [UInt8] = []
    }

    private var held: Set<UInt8> = []

    public init() {}

    /// - Parameter mask: one bit for each button that is down. The Mac only gets the left, right and middle one.
    public mutating func update(mask: Int) -> Change {
        let down = Set((0..<3 as Range<UInt8>).filter { mask & 1 << $0 != 0 })
        defer { held = down }
        return Change(pressed: down.subtracting(held).sorted(), released: held.subtracting(down).sorted())
    }
}
