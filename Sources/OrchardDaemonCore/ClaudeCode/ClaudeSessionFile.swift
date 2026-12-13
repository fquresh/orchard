import OrchCore

// VERSION NOTE - internal surface of Claude Code.
// The session file `~/.claude/sessions/<pid>.json` is not a documented interface.
// Seen on Claude Code 2.1.341 and 2.1.345 (macOS, 2026-12-10): one JSON object with 16 keys at process start
// and 19 keys after the first status change. Claude Code rewrites the file in place, so a reader can see
// an empty or a partial file. The file goes away at a clean exit. A crash leaves it.
// `claude agents --json` is the documented reader of the same data (Claude Code 2.1.145 or later;
// `waitingFor` since 2.1.162). Both parsers accept unknown keys and absent keys.
// The daemon never reads `<pid>.<hash>.key`, and it never opens `messagingSocketPath`.

/// The facts of one session file. Each field except `pid` can be absent.
public struct ClaudeSessionFile: Sendable, Equatable {
    /// The process ID. It is also the file name.
    public var pid: Int32
    /// The session ID. It is the transcript file name. It holds only letters, digits and `-`.
    public var sessionID: String?
    /// The working directory.
    public var cwd: String?
    /// The session name.
    public var name: String?
    /// `interactive` or `background`.
    public var kind: String?
    /// How the process was started: `cli`, `claude-desktop`, or another value.
    public var entrypoint: String?
    /// The Claude Code version.
    public var version: String?
    /// `busy`, `waiting`, `idle`, `shell`, or another value.
    public var status: String?
    /// Why the session waits. It exists only while `status` is `waiting`.
    public var waitingFor: String?
    /// The time of the last status change.
    public var statusUpdatedAtMs: Int64?
    /// The time of the last rewrite of the file.
    public var updatedAtMs: Int64?
    /// The start time of the session.
    public var startedAtMs: Int64?
    /// The start time of the process as text in UTC, for example `Fri Dec 11 00:43:08 2026`.
    public var procStart: String?
    /// The name space of `pid`, for example `darwin`.
    public var pidDomain: String?

    /// Creates the value.
    public init(
        pid: Int32, sessionID: String? = nil, cwd: String? = nil, name: String? = nil, kind: String? = nil,
        entrypoint: String? = nil, version: String? = nil, status: String? = nil, waitingFor: String? = nil,
        statusUpdatedAtMs: Int64? = nil, updatedAtMs: Int64? = nil, startedAtMs: Int64? = nil, procStart: String? = nil,
        pidDomain: String? = nil
    ) {
        self.pid = pid
        self.sessionID = sessionID
        self.cwd = cwd
        self.name = name
        self.kind = kind
        self.entrypoint = entrypoint
        self.version = version
        self.status = status
        self.waitingFor = waitingFor
        self.statusUpdatedAtMs = statusUpdatedAtMs
        self.updatedAtMs = updatedAtMs
        self.startedAtMs = startedAtMs
        self.procStart = procStart
        self.pidDomain = pidDomain
    }
}

/// Why a file or an output of Claude Code did not parse. The text holds no content of the input.
public enum ClaudeParseFailure: Error, Sendable, Equatable {
    /// The input is empty. Claude Code rewrites a session file in place, so this state is normal for a moment.
    case empty
    /// The input is larger than the limit.
    case tooLarge
    /// The input is not one JSON value.
    case notJSON
    /// The JSON value has the wrong shape. The text names the field.
    case wrongShape(String)
}

/// The one parser of a Claude Code session file.
public enum ClaudeSessionFileParser {
    /// The largest session file that the daemon reads. A real file has about 700 bytes.
    public static let maxBytes = 65_536
    /// The longest session name that the daemon keeps.
    public static let maxNameLength = 200

    /// The process ID in a session file name such as `4242.json`, or `nil` for each other name.
    /// A key file such as `4242.ab12.key` gives `nil`, so the daemon never opens it.
    public static func pid(fromFileName name: String) -> Int32? {
        guard name.hasSuffix(".json") else { return nil }
        let digits = name.dropLast(5)
        guard !digits.isEmpty, digits.count <= 10, digits.first != "0", digits.allSatisfy({ $0.isASCII && $0.isNumber }),
            let pid = Int32(digits), pid > 0
        else { return nil }
        return pid
    }

    /// Parses the bytes of a session file. `filePid` is the process ID of the file name, and the content must agree.
    public static func parse(_ bytes: [UInt8], filePid: Int32) -> Result<ClaudeSessionFile, ClaudeParseFailure> {
        guard !bytes.isEmpty else { return .failure(.empty) }
        guard bytes.count <= maxBytes else { return .failure(.tooLarge) }
        guard let value = try? JSONValue.parse(bytes, maxDepth: 16) else { return .failure(.notJSON) }
        guard let object = UntrustedObject(value) else { return .failure(.wrongShape("the top level is not an object")) }
        guard let pid = object.integer("pid", in: 1...Int64(Int32.max)) else { return .failure(.wrongShape("pid")) }
        guard pid == Int64(filePid) else { return .failure(.wrongShape("pid differs from the file name")) }
        return .success(
            ClaudeSessionFile(
                pid: filePid, sessionID: ClaudeNames.sessionID(object.text("sessionId", maxLength: 80)), cwd: object.path("cwd"),
                name: object.text("name", maxLength: maxNameLength), kind: object.text("kind", maxLength: 40),
                entrypoint: object.text("entrypoint", maxLength: 40), version: object.text("version", maxLength: 40),
                status: object.text("status", maxLength: 40), waitingFor: object.text("waitingFor", maxLength: 80),
                statusUpdatedAtMs: object.timeMs("statusUpdatedAt"), updatedAtMs: object.timeMs("updatedAt"),
                startedAtMs: object.timeMs("startedAt"), procStart: object.text("procStart", maxLength: 40),
                pidDomain: object.text("pidDomain", maxLength: 40)))
    }
}

/// One entry of `claude agents --json`.
public struct ClaudeAgentEntry: Sendable, Equatable {
    /// The process ID. It exists while the process lives.
    public var pid: Int32?
    /// The session ID.
    public var sessionID: String?
    /// The `id` of a background session.
    public var backgroundID: String?
    /// The working directory.
    public var cwd: String?
    /// The session name.
    public var name: String?
    /// `interactive` or `background`.
    public var kind: String?
    /// `busy`, `waiting`, `idle`, or another value. It exists while the process lives.
    public var status: String?
    /// Why the session waits.
    public var waitingFor: String?
    /// The state of a background session: `working`, `blocked`, `done`, `failed` or `stopped`.
    public var state: String?
    /// The start time of the session.
    public var startedAtMs: Int64?

    /// Creates the value.
    public init(
        pid: Int32? = nil, sessionID: String? = nil, backgroundID: String? = nil, cwd: String? = nil, name: String? = nil,
        kind: String? = nil, status: String? = nil, waitingFor: String? = nil, state: String? = nil, startedAtMs: Int64? = nil
    ) {
        self.pid = pid
        self.sessionID = sessionID
        self.backgroundID = backgroundID
        self.cwd = cwd
        self.name = name
        self.kind = kind
        self.status = status
        self.waitingFor = waitingFor
        self.state = state
        self.startedAtMs = startedAtMs
    }
}

/// The parsed output of `claude agents --json`.
public struct ClaudeAgentsList: Sendable, Equatable {
    /// The entries that have a usable shape.
    public var entries: [ClaudeAgentEntry]
    /// The count of array elements that the parser skipped.
    public var skipped: Int
}

/// The one parser of the output of `claude agents --json`.
public enum ClaudeAgentsParser {
    /// The largest output that the daemon accepts. 500 sessions need about 150 KiB.
    public static let maxBytes = 1_048_576
    /// The largest count of entries that the daemon keeps.
    public static let maxEntries = 512

    /// Parses the output. The top level is a JSON array of objects.
    public static func parse(_ bytes: [UInt8]) -> Result<ClaudeAgentsList, ClaudeParseFailure> {
        guard !bytes.isEmpty else { return .failure(.empty) }
        guard bytes.count <= maxBytes else { return .failure(.tooLarge) }
        guard let value = try? JSONValue.parse(bytes, maxDepth: 16) else { return .failure(.notJSON) }
        guard let array = value.arrayValue else { return .failure(.wrongShape("the top level is not an array")) }
        var list = ClaudeAgentsList(entries: [], skipped: 0)
        for element in array {
            guard list.entries.count < maxEntries, let object = UntrustedObject(element) else {
                list.skipped += 1
                continue
            }
            let entry = ClaudeAgentEntry(
                pid: object.integer("pid", in: 1...Int64(Int32.max)).map(Int32.init),
                sessionID: ClaudeNames.sessionID(object.text("sessionId", maxLength: 80)),
                backgroundID: ClaudeNames.sessionID(object.text("id", maxLength: 80)), cwd: object.path("cwd"),
                name: object.text("name", maxLength: ClaudeSessionFileParser.maxNameLength), kind: object.text("kind", maxLength: 40),
                status: object.text("status", maxLength: 40), waitingFor: object.text("waitingFor", maxLength: 80),
                state: object.text("state", maxLength: 40), startedAtMs: object.timeMs("startedAt"))
            // An entry with no key at all cannot name an agent.
            if entry.pid == nil && entry.sessionID == nil && entry.backgroundID == nil {
                list.skipped += 1
            } else {
                list.entries.append(entry)
            }
        }
        return .success(list)
    }
}

/// Names that Claude Code derives, and that the daemon uses in paths.
public enum ClaudeNames {
    /// Returns the session ID when it is safe as a file name: 1 to 64 letters, digits, `-` or `_`.
    /// Reason: the ID comes from a file of another program, and the daemon puts it into a path.
    public static func sessionID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 64 else { return nil }
        for byte in raw.utf8 {
            let ok = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x5F
            if !ok { return nil }
        }
        return raw
    }

    /// The folder name below `~/.claude/projects/` for a working directory: each character that is not
    /// an ASCII letter or digit becomes `-`. Seen on Claude Code 2.1.345: the rule matched 7 of 7 sessions.
    public static func projectSlug(cwd: String) -> String {
        var out = [UInt8]()
        out.reserveCapacity(cwd.utf8.count)
        for scalar in cwd.unicodeScalars {
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9": out.append(UInt8(scalar.value))
            default: out.append(0x2D)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Parses `procStart`, the output format of `ps -o lstart` in the C locale and UTC,
    /// for example `Fri Dec 11 00:43:08 2026` or `Tue Dec  1 09:05:00 2026`.
    /// Returns seconds since the Unix epoch.
    public static func parseProcStart(_ text: String) -> Int64? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 5 else { return nil }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard let monthIndex = months.firstIndex(of: String(parts[1])), let day = Int64(parts[2]), let year = Int64(parts[4]) else {
            return nil
        }
        let clock = parts[3].split(separator: ":", omittingEmptySubsequences: false)
        guard clock.count == 3, clock.allSatisfy({ $0.count == 2 }), let hour = Int64(clock[0]), let minute = Int64(clock[1]),
            let second = Int64(clock[2])
        else { return nil }
        return CivilTime.epochSeconds(year: year, month: Int64(monthIndex + 1), day: day, hour: hour, minute: minute, second: second)
    }
}

/// Whether the process of a session file still runs.
public enum ClaudeLiveness: Sendable, Equatable {
    /// The process runs, and its start time matches the session file.
    case alive
    /// A process with the pid runs, but the file gives no start time to compare.
    case aliveUnverified
    /// No process has the pid.
    case dead
    /// Another process has the pid now: the start times differ. The session is dead.
    case pidReused

    /// Whether the session process is gone.
    public var isDead: Bool { self == .dead || self == .pidReused }

    /// The largest difference between `procStart` and the kernel start time of the same process.
    /// Reason: `procStart` has a resolution of 1 s, and both values come from the same kernel field.
    public static let procStartToleranceMs: Int64 = 2_000

    /// How long before `startedAt` the process can start at the latest, when `procStart` is absent.
    /// Reason: Claude Code writes `startedAt` after the process start. A process that started later is another process.
    public static let startedAtToleranceMs: Int64 = 5_000

    /// Compares a session file with the process table entry of its pid.
    public static func check(file: ClaudeSessionFile, entry: ProcessEntry?) -> ClaudeLiveness {
        guard let entry else { return .dead }
        if let text = file.procStart, let seconds = ClaudeNames.parseProcStart(text) {
            // The kernel value has microseconds. `procStart` has whole seconds.
            let difference = entry.startMs - seconds * 1_000
            return difference > -procStartToleranceMs && difference < procStartToleranceMs + 1_000 ? .alive : .pidReused
        }
        if let startedAt = file.startedAtMs {
            return entry.startMs <= startedAt + startedAtToleranceMs ? .aliveUnverified : .pidReused
        }
        return .aliveUnverified
    }
}
