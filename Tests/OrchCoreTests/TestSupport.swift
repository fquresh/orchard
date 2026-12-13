import Foundation
import OrchCore
import Testing

/// Hex text for a byte array, lower case, no separator.
func hex(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count * 2)
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

/// Bytes for a hex text. White space is legal. Returns `nil` for a bad digit or an odd count.
func bytes(hex text: String) -> [UInt8]? {
    var out: [UInt8] = []
    var high: UInt8?
    for scalar in text.unicodeScalars {
        if scalar == " " || scalar == "\n" { continue }
        guard let digit = UInt8(String(scalar), radix: 16) else { return nil }
        if let h = high {
            out.append(h << 4 | digit)
            high = nil
        } else {
            high = digit
        }
    }
    return high == nil ? out : nil
}

/// Splits `bytes` into pieces with seeded random sizes from 1 to `maxPiece`.
func randomPieces(_ bytes: [UInt8], maxPiece: Int, random: inout SeededRandom) -> [[UInt8]] {
    var pieces: [[UInt8]] = []
    var index = 0
    while index < bytes.count {
        let size = min(bytes.count - index, random.next(in: 1...max(1, maxPiece)))
        pieces.append(Array(bytes[index..<(index + size)]))
        index += size
    }
    return pieces
}

/// The root folder of the package, found from the path of this source file.
let packageRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// A sample `welcome` with invented values.
func sampleWelcome(epoch: String = "epoch-1", features: [String] = OrchProtocol.Feature.all) -> Welcome {
    Welcome(
        proto: 1, features: features,
        daemon: DaemonInfo(
            version: "0.1.0", machineID: "machine-1", node: "", epoch: epoch, os: "macOS", startedMs: 1_765_400_000_000),
        peer: .unix, limits: WelcomeLimits(limits: .standard, timing: .standard))
}

/// The environment variable that sets the seed count of each property test, for a soak run: `ORCH_SEEDS=5000`.
let seedCountVariable = "ORCH_SEEDS"

/// The seeds of one property test: `0..<ORCH_SEEDS` when the variable is set, else `0..<fallback`.
/// A value that is not a positive whole number stops the run, so a soak run never runs the defaults by mistake.
func propertySeeds(_ fallback: Int, environment: [String: String] = ProcessInfo.processInfo.environment) -> Range<Int> {
    guard let text = environment[seedCountVariable], !text.isEmpty else { return 0..<fallback }
    guard let count = Int(text), count > 0 else {
        preconditionFailure("\(seedCountVariable) must be a positive whole number, not '\(text)'")
    }
    return 0..<count
}

/// The most seeds of the property tests of this module that run at one time, over all tests together.
/// Reason: a seed is synchronous CPU work. As parameterized test cases, the seeds of the property tests held each thread
/// of the cooperative pool for 25 to 80 s in the parallel pass of test.sh, and each async suite then waited for a thread
/// (6 tests of "Terminal stream provider" failed their 20 s waits). With 4, the rest of the pool stays free.
let maxParallelSeeds = 4

/// A counting gate that all property tests of this module share, so their seeds together hold at most
/// `maxParallelSeeds` threads. A seed that waits for the gate holds no thread.
actor SeedGate {
    /// The gate of this module.
    static let shared = SeedGate(permits: maxParallelSeeds)

    private var free: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(permits: Int) {
        precondition(permits > 0, "a gate needs at least one permit")
        free = permits
    }

    /// Waits for a permit.
    func acquire() async {
        if free > 0 {
            free -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Gives a permit back, to the oldest waiter first.
    func release() {
        if waiters.isEmpty {
            free += 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// Runs `body` once for each seed. Each seed holds a permit of `SeedGate.shared` while it runs.
/// An `#expect` in `body` records its issue in the calling test: the child tasks inherit the test context.
/// An error that `body` throws is recorded as an issue that names the seed.
func forEachSeed(_ seeds: Range<Int>, _ body: @escaping @Sendable (Int) throws -> Void) async {
    // A window of child tasks, so a test of 1,000 seeds does not make 1,000 tasks at once.
    let window = maxParallelSeeds
    await withTaskGroup(of: Void.self) { group in
        var next = seeds.lowerBound
        while next < seeds.upperBound {
            if next - seeds.lowerBound >= window { await group.next() }
            let seed = next
            group.addTask {
                await SeedGate.shared.acquire()
                do {
                    try body(seed)
                } catch {
                    Issue.record(error, "seed \(seed)")
                }
                await SeedGate.shared.release()
            }
            next += 1
        }
    }
}
