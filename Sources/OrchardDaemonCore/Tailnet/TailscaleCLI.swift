import Dispatch
import OrchCore

#if canImport(Darwin)
import Darwin
#endif

/// Why a call of the Tailscale CLI gave no usable answer. Each case means "fail closed" for the caller.
public enum TailscaleError: Error, Sendable, Equatable, CustomStringConvertible {
    /// No Tailscale CLI exists at any known path.
    case notFound
    /// The CLI did not end in time.
    case timedOut
    /// The CLI ended with an error. The text is the first line of its output, cut to a short length.
    case failed(String)
    /// The output is not the JSON that the parser expects. The text names the field.
    case badOutput(String)
    /// The status names no node, or several nodes, for a name. The text says which.
    case lookup(String)

    public var description: String {
        switch self {
        case .notFound: return "no Tailscale CLI found"
        case .timedOut: return "the Tailscale CLI did not answer in time"
        case .failed(let text): return "the Tailscale CLI failed: \(text)"
        case .badOutput(let text): return "the Tailscale CLI gave bad output: \(text)"
        case .lookup(let text): return text
        }
    }
}

/// One Tailscale CLI binary and the way to run it. The CLI is the contract on each macOS variant.
///
/// Guarantees:
/// - Each call ends after `callTimeoutMs` at most, and keeps `maxOutputBytes` at most.
/// - Each call sets `TAILSCALE_BE_CLI=1`, so the GUI binary of the App Store and standalone variants acts as a CLI.
/// - Each call is read only: `status`, `whois` and `version`. This type has no call that changes the Tailscale config.
public struct TailscaleCLI: Sendable {
    /// The longest run of one call. The slowest measured call took 449 ms.
    public static let callTimeoutMs: Int64 = 5_000
    /// The largest output of one call. Reason: `status --json` with peers is about 2 KiB for each peer,
    /// so 4 MiB holds about 2,000 peers. A larger output is a fault.
    public static let maxOutputBytes = 4 * 1_048_576
    /// The fixed paths after `PATH`, in the order: Intel Homebrew, Apple Silicon Homebrew, the app.
    public static let fixedPaths = [
        "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
    ]

    /// The absolute path of the binary.
    public let path: String
    private let runner: any ProcessRunner
    private let environment: [String: String]

    /// Creates the value for a known binary. `environment` is the base environment: the call adds `TAILSCALE_BE_CLI=1`.
    public init(path: String, runner: any ProcessRunner, environment: [String: String]) {
        self.path = path
        self.runner = runner
        self.environment = ProcessEnvironment.child(base: environment, extra: ["TAILSCALE_BE_CLI": "1"])
    }

    /// The paths to try, in order: `tailscale` in each absolute folder of `PATH`, then `fixedPaths`. No path repeats.
    public static func candidates(environment: [String: String]) -> [String] {
        var result: [String] = []
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for path in folders.map({ $0 + "/tailscale" }) + fixedPaths where !result.contains(path) {
            result.append(path)
        }
        return result
    }

    /// The first candidate that is an executable file, or `nil`. `isExecutable` lets a test replace the file check.
    public static func locate(
        environment: [String: String], runner: any ProcessRunner, isExecutable: (String) -> Bool = Self.isExecutableFile
    ) -> TailscaleCLI? {
        candidates(environment: environment).first(where: isExecutable).map {
            TailscaleCLI(path: $0, runner: runner, environment: environment)
        }
    }

    /// `true` when the path names a regular file (after links) that this user can run.
    public static func isExecutableFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    /// Runs the CLI with the arguments and returns stdout of a run with exit code 0. The call blocks its thread.
    public func run(_ arguments: [String]) -> Result<[UInt8], TailscaleError> {
        let result = runner.run(
            ProcessRequest(
                executable: path, arguments: arguments, environment: environment, timeoutMs: Self.callTimeoutMs,
                maxOutputBytes: Self.maxOutputBytes))
        switch result {
        case .exited(0, let stdout, _):
            return .success(stdout)
        case .exited(let code, let stdout, let stderr):
            let text = Self.firstLine(stderr.isEmpty ? stdout : stderr)
            return .failure(.failed(text.isEmpty ? "exit code \(code)" : text))
        case .timedOut:
            return .failure(.timedOut)
        case .outputTooLarge:
            return .failure(.badOutput("the output is larger than \(Self.maxOutputBytes) bytes"))
        case .signaled(let signal):
            return .failure(.failed("signal \(signal)"))
        case .failedToStart(let text), .unknownExit(let text):
            return .failure(.failed(text))
        }
    }

    /// The own node: `tailscale status --json --peers=false`.
    public func selfStatus() -> Result<TailscaleStatus, TailscaleError> {
        run(["status", "--json", "--peers=false"]).flatMap(TailscaleParse.status)
    }

    /// The own node and its peers: `tailscale status --json`.
    public func status() -> Result<TailscaleStatus, TailscaleError> {
        run(["status", "--json"]).flatMap(TailscaleParse.status)
    }

    /// The node and the user behind a tailnet address: `tailscale whois --json <ip>:<port>`.
    public func whois(address: String, port: Int) -> Result<WhoisIdentity, TailscaleError> {
        run(["whois", "--json", "\(address):\(port)"]).flatMap(TailscaleParse.whois)
    }

    private static func firstLine(_ bytes: [UInt8]) -> String {
        let text = String(decoding: bytes.prefix(512), as: UTF8.self)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return TextRules.singleLine(line, maxLength: 120)
    }
}

/// Runs a blocking call on a global queue, so a slow child process never holds a thread of the cooperative pool.
func offloaded<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(returning: body()) }
    }
}
