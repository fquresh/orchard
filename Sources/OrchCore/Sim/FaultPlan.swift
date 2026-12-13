/// The faults of one direction of a simulated byte link. A seed makes each run the same.
///
/// The plan is data only. `SimWire` applies it with a time value that the test gives, and `SimLink` applies it with a clock.
public struct FaultPlan: Sendable, Equatable {
    /// A reader that takes a bounded count of bytes in each time step.
    public struct SlowReader: Sendable, Equatable {
        /// The largest byte count of one read.
        public var bytes: Int
        /// The time between two reads, in ms.
        public var everyMs: Int64

        /// Creates the value.
        public init(bytes: Int, everyMs: Int64) {
            self.bytes = bytes
            self.everyMs = everyMs
        }
    }

    /// The seed of the random choices of this plan.
    public var seed: UInt64
    /// Split: each write arrives in pieces of 1 to `maxPiece` bytes. `nil` keeps each write whole.
    public var maxPiece: Int?
    /// Delay: each piece arrives after a random time from this range, in ms. The order of the bytes stays.
    public var delayMs: ClosedRange<Int64>
    /// Stall: after this count of bytes, later bytes never arrive and no close arrives. This is a half-open link.
    public var stallAfterBytes: Int?
    /// Close: the reader gets exactly this count of bytes, then the end of the link.
    public var closeAfterBytes: Int?
    /// Slow reader: the reader takes a bounded count of bytes in each time step.
    public var slowReader: SlowReader?

    /// Creates a plan. The default has no fault.
    public init(
        seed: UInt64 = 0, maxPiece: Int? = nil, delayMs: ClosedRange<Int64> = 0...0, stallAfterBytes: Int? = nil,
        closeAfterBytes: Int? = nil, slowReader: SlowReader? = nil
    ) {
        self.seed = seed
        self.maxPiece = maxPiece
        self.delayMs = delayMs
        self.stallAfterBytes = stallAfterBytes
        self.closeAfterBytes = closeAfterBytes
        self.slowReader = slowReader
    }

    /// A plan with no fault.
    public static let none = FaultPlan()

    /// `true` when the plan ends or stalls the link at a byte position.
    public var breaksLink: Bool { stallAfterBytes != nil || closeAfterBytes != nil }

    /// Makes a random plan from a seed: a mix of split, delay, stall, close and slow reader.
    /// - Parameter maxOffset: the largest byte position of a stall or a close.
    public static func random(seed: UInt64, maxOffset: Int = 20_000) -> FaultPlan {
        var random = SeededRandom(seed: seed)
        var plan = FaultPlan(seed: random.next())
        if random.chance(1, in: 2) { plan.maxPiece = random.next(in: 1...64) }
        if random.chance(1, in: 2) { plan.delayMs = 0...Int64(random.next(in: 1...200)) }
        switch random.next(in: 0...9) {
        case 0: plan.stallAfterBytes = random.next(in: 0...maxOffset)
        case 1, 2, 3: plan.closeAfterBytes = random.next(in: 0...maxOffset)
        default: break
        }
        if random.chance(1, in: 10) {
            plan.slowReader = SlowReader(bytes: random.next(in: 16...2_048), everyMs: Int64(random.next(in: 1...50)))
        }
        return plan
    }
}
