import Foundation
import OrchCore

/// The address of one herdr pane: the herdr session and the pane ID.
public struct PaneAddress: Sendable, Equatable {
    /// The longest pane or session name in bytes. Reason: a herdr ID such as `w1:p1` has under 16 bytes.
    static let maxNameBytes = 64

    /// The herdr session name, or `nil` for the default session.
    public var session: String?
    /// The pane ID, for example `w1:p1`.
    public var pane: String

    /// Creates the address when both names are safe as program arguments: letters, digits and `: . _ -`.
    /// The pane comes from herdr output that the daemon read, so it is untrusted. A name that starts with `-` is refused.
    public init?(session: String?, pane: String?) {
        guard let pane, Self.isSafe(pane) else { return nil }
        if let session, !session.isEmpty {
            guard Self.isSafe(session) else { return nil }
            self.session = session
        }
        self.pane = pane
    }

    private static func isSafe(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxNameBytes, name.utf8.first != 0x2D else { return false }
        return name.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x3A
                || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }
}

/// The result of one herdr call.
public enum HerdrResult: Sendable, Equatable {
    /// herdr accepted the call.
    case done
    /// The call failed. The text says why and holds no pane text.
    case failed(String)
}

/// The calls of the fallback path for an agent in a herdr pane.
///
/// The daemon talks to herdr only through this protocol, so a test replaces it with a fake and never calls a real herdr.
public protocol HerdrControl: Sendable {
    /// Sends key presses to the pane. Names follow herdr: `enter`, `esc`, `down`.
    func sendKeys(_ keys: [String], to pane: PaneAddress) async -> HerdrResult
    /// Types a line and presses Enter in the pane: `herdr pane run`.
    func run(line: String, in pane: PaneAddress) async -> HerdrResult
    /// Submits a prompt to the agent in the pane: `herdr agent prompt`.
    func prompt(_ text: String, to pane: PaneAddress) async -> HerdrResult
}

/// Runs the `herdr` command line program.
///
/// Version note: the syntax is that of herdr 0.9.3 (`herdr pane send-keys`, `herdr pane run`, `herdr agent prompt`).
/// The `--session` flag in front of a subcommand is not verified by hand.
/// Each argument goes to the program as one argument with no shell, so a prompt cannot add a flag or a command.
public struct HerdrCLI: HerdrControl {
    /// The longest run of one herdr call, in milliseconds. Reason: a prompt call with `--wait` ends within 5 s.
    public static let timeoutMs: Int64 = 8_000
    /// The largest output that the daemon reads from herdr. Reason: the answers are short; the bound stops a runaway.
    public static let maxOutputBytes = 65_536
    /// The longest prompt in bytes. Reason: a prompt of a person; 16 KiB is about 4,000 words.
    public static let maxPromptBytes = 16_384

    private let executable: String
    private let runner: any ProcessRunner
    private let environment: [String: String]

    /// Creates the client.
    /// - Parameters:
    ///   - executable: the absolute path of `herdr`.
    ///   - environment: the whole environment of the child.
    public init(executable: String, runner: any ProcessRunner, environment: [String: String]) {
        self.executable = executable
        self.runner = runner
        self.environment = environment
    }

    /// The places where `herdr` can be, in order: the `PATH` of the environment, then the fixed folders of Homebrew.
    public static func locate(environment: [String: String]) -> String? {
        var folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders += ["/opt/homebrew/bin", "/usr/local/bin"]
        if let home = environment["HOME"] { folders.append(home + "/.local/bin") }
        for folder in folders where folder.hasPrefix("/") {
            let path = folder + "/herdr"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    /// The arguments of one call. It is a pure function, so a test checks each one.
    static func arguments(for pane: PaneAddress, subcommand: [String], trailing: [String]) -> [String] {
        var arguments: [String] = []
        if let session = pane.session { arguments += ["--session", session] }
        arguments += subcommand
        arguments.append(pane.pane)
        arguments += trailing
        return arguments
    }

    public func sendKeys(_ keys: [String], to pane: PaneAddress) async -> HerdrResult {
        guard !keys.isEmpty, keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 32 && $0.first != "-" }) else {
            return .failed("bad key names")
        }
        return await call(Self.arguments(for: pane, subcommand: ["pane", "send-keys"], trailing: keys))
    }

    public func run(line: String, in pane: PaneAddress) async -> HerdrResult {
        guard !line.isEmpty, line.utf8.count <= Self.maxPromptBytes else { return .failed("bad line") }
        return await call(Self.arguments(for: pane, subcommand: ["pane", "run"], trailing: ["--", line]))
    }

    public func prompt(_ text: String, to pane: PaneAddress) async -> HerdrResult {
        guard !text.isEmpty, text.utf8.count <= Self.maxPromptBytes else { return .failed("bad prompt") }
        // The `--wait` form checks that the agent starts to work. A blocked agent refuses the prompt before any key is sent.
        let trailing = ["--wait", "--until", "working", "--timeout", "5000", "--", text]
        return await call(Self.arguments(for: pane, subcommand: ["agent", "prompt"], trailing: trailing))
    }

    private func call(_ arguments: [String]) async -> HerdrResult {
        let request = ProcessRequest(
            executable: executable, arguments: arguments, environment: environment, timeoutMs: Self.timeoutMs,
            maxOutputBytes: Self.maxOutputBytes)
        let result = await BlockingWork.run { runner.run(request) }
        switch result {
        case .exited(0, _, _): return .done
        case .exited(let code, _, _): return .failed("herdr exited with code \(code)")
        case .signaled(let signal): return .failed("herdr ended with signal \(signal)")
        case .timedOut: return .failed("herdr did not answer in time")
        case .outputTooLarge: return .failed("herdr wrote too much output")
        case .failedToStart(let text): return .failed("herdr did not start: \(TextRules.singleLine(text, maxLength: 80))")
        case .unknownExit: return .failed("the end of herdr is not known")
        }
    }
}

/// Runs blocking work on a dispatch queue, so it never blocks the cooperative thread pool.
enum BlockingWork {
    static func run<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
