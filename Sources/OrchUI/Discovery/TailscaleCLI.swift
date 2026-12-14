// Runs `tailscale status --json` with a timeout and an output limit.
// Read-only: the app runs no other Tailscale command.
import Foundation
import Synchronization

/// The Tailscale CLI of this Mac.
///
/// Guarantees:
/// - It runs only `tailscale status --json`. It never changes the Tailscale config.
/// - Each run ends in `timeout`. A process that does not end gets SIGTERM, then SIGKILL.
/// - It reads at most `TailscaleStatusParser.maxBytes` bytes of output. Each failure gives `TailnetScan.unavailable`.
/// - Nothing runs on the main actor.
public nonisolated enum TailscaleCLI {
    /// The binary of the standalone and the App Store app. It acts as the CLI with `TAILSCALE_BE_CLI=1`.
    public static let appBinary = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    /// The fixed places after the directories of `PATH`, in the order of the brief.
    public static let fixedPaths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", appBinary]
    /// The variable that makes the app binary act as the CLI with no terminal.
    public static let cliModeVariable = "TAILSCALE_BE_CLI"
    /// The arguments of the one command that the app runs.
    public static let statusArguments = ["status", "--json"]
    /// The longest run of one call.
    public static let timeout: Duration = .seconds(5)
    /// The wait between SIGTERM and SIGKILL. Reason: the CLI ends at once on SIGTERM; 1 s is a wide margin.
    static let killGrace: Duration = .seconds(1)

    /// The paths to try, in order: `tailscale` in each absolute directory of `PATH`, then `fixedPaths`. No path twice.
    /// A relative entry of `PATH` is skipped: it depends on the working directory of the app.
    public static func candidates(path: String?) -> [String] {
        var result: [String] = []
        for directory in (path ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let base = directory.hasSuffix("/") ? String(directory.dropLast()) : String(directory)
            result.append(base + "/tailscale")
        }
        for fixed in fixedPaths { result.append(fixed) }
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    /// The first candidate that is an executable file, or `nil`.
    public static func locate(path: String?, isExecutable: (String) -> Bool) -> String? {
        candidates(path: path).first(where: isExecutable)
    }

    /// The environment of the CLI: the environment of the app, plus `TAILSCALE_BE_CLI=1`.
    public static func environment(from base: [String: String]) -> [String: String] {
        var environment = base
        environment[cliModeVariable] = "1"
        return environment
    }

    /// Runs `tailscale status --json` and applies the peer rule.
    public static func readState(environment: [String: String] = ProcessInfo.processInfo.environment) async -> TailnetScan {
        await readSelfInfo(environment: environment).scan
    }

    /// A single shell argument, never an option or a shell expression.
    public static func safeHostToken(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if host.last == "." { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 63, !host.hasPrefix("-") else { return nil }
        for byte in host.utf8 {
            switch byte {
            case 65...90, 97...122, 48...57, 46, 95, 45: continue
            default: return nil
            }
        }
        return host
    }

    public static func readSelfInfo(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> (scan: TailnetScan, selfName: String?) {
        let manager = FileManager.default
        guard
            let binary = locate(
                path: environment["PATH"],
                isExecutable: { path in
                    var isDirectory: ObjCBool = false
                    return manager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
                        && manager.isExecutableFile(atPath: path)
                })
        else { return (.unavailable("no Tailscale CLI"), nil) }
        let outcome = await ProcessCapture.run(
            binary, arguments: statusArguments, environment: self.environment(from: environment), timeout: timeout,
            killGrace: killGrace, maxBytes: TailscaleStatusParser.maxBytes)
        return selfInfo(from: outcome)
    }

    /// The tailnet state from the outcome of one run.
    public static func state(from outcome: ProcessCapture.Outcome) -> TailnetScan {
        selfInfo(from: outcome).scan
    }

    private static func selfInfo(from outcome: ProcessCapture.Outcome) -> (scan: TailnetScan, selfName: String?) {
        switch outcome {
        case .failedToStart(let reason):
            return (.unavailable("the CLI did not start: \(reason)"), nil)
        case .timedOut:
            return (.unavailable("the CLI did not answer in \(timeout)"), nil)
        case .tooLarge:
            return (.unavailable("the output of the CLI is too large"), nil)
        case .exited(let code, let output):
            guard code == 0 else { return (.unavailable("the CLI ended with exit code \(code)"), nil) }
            do {
                let status = try TailscaleStatusParser.parse(output)
                let selfHost = safeHostToken(status.selfNode?.hostName) ?? safeHostToken(status.selfNode?.displayName)
                return (TailnetPeerRule.state(of: status), selfHost)
            } catch {
                return (.unavailable(error.description), nil)
            }
        }
    }
}

/// Runs one process and captures its standard output, with a timeout and a byte limit.
public nonisolated enum ProcessCapture {
    /// How one run ended.
    public enum Outcome: Sendable, Equatable {
        /// The process ended by itself. `output` holds each byte of its standard output.
        case exited(code: Int32, output: [UInt8])
        /// The process ran longer than the timeout and was stopped.
        case timedOut
        /// The output passed the byte limit, and the process was stopped.
        case tooLarge
        /// The process did not start.
        case failedToStart(String)
    }

    /// Runs `executable` with `arguments`. Standard input and standard error are `/dev/null`.
    ///
    /// The blocking reads run on a thread of the global queue, never on the main actor and never in the task pool.
    public static func run(
        _ executable: String, arguments: [String], environment: [String: String], timeout: Duration, killGrace: Duration,
        maxBytes: Int
    ) async -> Outcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(
                    returning: runBlocking(
                        executable, arguments: arguments, environment: environment, timeout: timeout, killGrace: killGrace,
                        maxBytes: maxBytes))
            }
        }
    }

    /// The size of one read. Reason: one page of a pipe.
    static let readChunk = 65_536

    private static func runBlocking(
        _ executable: String, arguments: [String], environment: [String: String], timeout: Duration, killGrace: Duration,
        maxBytes: Int
    ) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return .failedToStart(error.localizedDescription)
        }
        let pid = process.processIdentifier
        // `stopped` says why the app stopped the process: nil, "timeout" or "size".
        let stopped = Mutex<String?>(nil)
        let stop: @Sendable (String) -> Void = { reason in
            let first = stopped.withLock { current -> Bool in
                guard current == nil else { return false }
                current = reason
                return true
            }
            guard first else { return }
            kill(pid, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds(killGrace)) { kill(pid, SIGKILL) }
        }
        let timer = DispatchWorkItem { stop("timeout") }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds(timeout), execute: timer)

        var output: [UInt8] = []
        let reader = pipe.fileHandleForReading
        while true {
            let chunk: Data?
            do {
                chunk = try reader.read(upToCount: readChunk)
            } catch {
                break
            }
            guard let chunk, !chunk.isEmpty else { break }
            if output.count + chunk.count > maxBytes {
                stop("size")
                break
            }
            output.append(contentsOf: chunk)
        }
        try? reader.close()
        process.waitUntilExit()
        timer.cancel()
        switch stopped.withLock({ $0 }) {
        case "timeout": return .timedOut
        case "size": return .tooLarge
        default: return .exited(code: process.terminationStatus, output: output)
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
