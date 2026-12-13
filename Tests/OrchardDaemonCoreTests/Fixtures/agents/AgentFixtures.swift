import Foundation
import OrchCore
import OrchardDaemonCore
import SQLite3

// Synthetic fixtures of the agent stores. Each name, path and text is invented:
// the project `demo-api` in `/Users/dev/src/demo-api`. No line comes from a real session.

/// The folder of the invented project.
let demoCwd = "/Users/dev/src/demo-api"

/// A clock at the real time, so the files that a test writes now are recent for the adapter.
func realTimeClock() -> FakeClock {
    FakeClock(wallMs: Int64(Date().timeIntervalSince1970 * 1_000))
}

/// The ISO 8601 text of a wall time.
func iso(_ ms: Int64) -> String { isoTime(ms) }

/// Sets the modification time of a file.
func setModified(_ path: String, ms: Int64) {
    var times = [
        timeval(tv_sec: Int(ms / 1_000), tv_usec: Int32(ms % 1_000) * 1_000),
        timeval(tv_sec: Int(ms / 1_000), tv_usec: Int32(ms % 1_000) * 1_000),
    ]
    _ = utimes(path, &times)
}

/// A process table that a test fills by hand, for the agent census.
final class FakeLister: ProcessLister, @unchecked Sendable {
    struct Process {
        var entry: ProcessEntry
        var arguments: [String]?
        var cwd: String?
        var cpuMs: Int64?
    }

    private let lock = NSLock()
    private var processes: [Int32: Process] = [:]
    private var readable = true
    private(set) var argumentReads = 0
    private(set) var cwdReads = 0

    func add(pid: Int32, parent: Int32 = 1, startMs: Int64, name: String, arguments: [String]?, cwd: String? = nil, cpuMs: Int64? = 0) {
        lock.withLock {
            processes[pid] = Process(
                entry: ProcessEntry(pid: pid, parent: parent, startMs: startMs, name: name), arguments: arguments, cwd: cwd, cpuMs: cpuMs)
        }
    }

    func remove(pid: Int32) {
        lock.withLock { processes[pid] = nil }
    }

    func setCPU(pid: Int32, ms: Int64) {
        lock.withLock { processes[pid]?.cpuMs = ms }
    }

    func setReadable(_ value: Bool) {
        lock.withLock { readable = value }
    }

    func allPids() -> [Int32]? {
        lock.withLock { readable ? processes.keys.sorted() : nil }
    }

    func entry(pid: Int32) -> ProcessEntry? {
        lock.withLock { processes[pid]?.entry }
    }

    func arguments(pid: Int32) -> [String]? {
        lock.withLock {
            argumentReads += 1
            return processes[pid]?.arguments
        }
    }

    func cwd(pid: Int32) -> String? {
        lock.withLock {
            cwdReads += 1
            return processes[pid]?.cwd
        }
    }

    func cpuMs(pid: Int32) -> Int64? {
        lock.withLock { processes[pid]?.cpuMs }
    }
}

/// A home folder with a census and a clock, for the agent adapter tests.
final class AgentHome: @unchecked Sendable {
    let dir = TempDir("agent-home")
    let clock = realTimeClock()
    let lister = FakeLister()
    lazy var census = AgentProcessCensus(lister: lister, clock: clock, minIntervalMs: 0)

    var home: String { dir.path }
    var now: Int64 { clock.wallMs() }

    /// Starts an agent process in the demo folder.
    func startAgent(_ name: String, pid: Int32, startMs: Int64? = nil, cwd: String = demoCwd, arguments: [String]? = nil) {
        lister.add(pid: pid, startMs: startMs ?? now - 600_000, name: name, arguments: arguments ?? ["/usr/local/bin/" + name], cwd: cwd)
    }

    /// Writes JSON lines to a file below the home folder.
    @discardableResult
    func lines(_ relative: String, _ lines: [String]) -> String {
        dir.write(relative, lines.map { $0 + "\n" }.joined())
    }
}

/// Builds JSON text from a value, so fixtures need no hand-written escapes.
func json(_ value: JSONValue) -> String {
    String(decoding: value.encoded(), as: UTF8.self)
}

/// A JSON object from pairs.
func obj(_ pairs: KeyValuePairs<String, JSONValue>) -> JSONValue {
    .object(Dictionary(pairs.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last }))
}

// MARK: - pi and omp

enum PiFixture {
    static func header(id: String, at ms: Int64, cwd: String = demoCwd) -> String {
        json(obj(["type": "session", "version": 3, "id": .string(id), "timestamp": .string(iso(ms)), "cwd": .string(cwd)]))
    }

    /// The title record of omp. The source writes it as a fixed slot of 256 bytes: the `pad` member fills the slot with spaces.
    static func title(_ text: String, at ms: Int64) -> String {
        let slot = 256
        let bare = json(obj(["type": "title", "v": 1, "title": .string(text), "source": "auto", "updatedAt": .string(iso(ms)), "pad": ""]))
        let pad = max(0, slot - bare.utf8.count)
        return json(obj(["type": "title", "v": 1, "title": .string(text), "source": "auto", "updatedAt": .string(iso(ms)), "pad": .string(String(repeating: " ", count: pad))]))
    }

    static func user(_ text: String, at ms: Int64) -> String {
        message(at: ms, obj(["role": "user", "content": .string(text), "timestamp": .int(ms)]))
    }

    static func assistant(
        _ blocks: [JSONValue], at ms: Int64, stop: String, model: String = "demo-model-1", tokens: Int64 = 12_000, error: String? = nil
    ) -> String {
        var members: [String: JSONValue] = [
            "role": "assistant", "content": .array(blocks), "provider": "demo", "model": .string(model), "stopReason": .string(stop),
            "usage": obj(["input": .int(tokens - 500), "output": 300, "cacheRead": 200, "cacheWrite": 0, "totalTokens": .int(tokens)]),
            "timestamp": .int(ms),
        ]
        if let error { members["errorMessage"] = .string(error) }
        return message(at: ms, .object(members))
    }

    static func text(_ text: String) -> JSONValue { obj(["type": "text", "text": .string(text)]) }

    static func call(_ id: String, _ name: String, _ arguments: JSONValue) -> JSONValue {
        obj(["type": "toolCall", "id": .string(id), "name": .string(name), "arguments": arguments])
    }

    static func result(_ id: String, _ tool: String, _ text: String, at ms: Int64, isError: Bool = false, details: JSONValue? = nil) -> String {
        var members: [String: JSONValue] = [
            "role": "toolResult", "toolCallId": .string(id), "toolName": .string(tool),
            "content": .array([obj(["type": "text", "text": .string(text)])]), "isError": .bool(isError), "timestamp": .int(ms),
        ]
        if let details { members["details"] = details }
        return message(at: ms, .object(members))
    }

    static func message(at ms: Int64, _ message: JSONValue) -> String {
        json(obj(["type": "message", "id": .string("e\(ms)"), "timestamp": .string(iso(ms)), "message": message]))
    }

    /// An omp turn: a todo list of 4 tasks (1 done), an edit, a commit and a test run that still runs.
    static func ompTurn(id: String, at t: Int64) -> [String] {
        let phases: JSONValue = .array([
            obj([
                "name": "Build",
                "tasks": .array([
                    obj(["content": "Read the router", "status": "completed"]), obj(["content": "Add the cache layer", "status": "in_progress"]),
                    obj(["content": "Drop the old cache", "status": "abandoned"]),
                ]),
            ]),
            obj(["name": "Check", "tasks": .array([obj(["content": "Run the tests", "status": "pending"]), obj(["content": "Commit", "status": "pending"])])]),
        ])
        return [
            title("Cache the demo-api router", at: t),
            header(id: id, at: t),
            user("Add a **cache** to the router of demo-api", at: t + 1_000),
            assistant([obj(["type": "thinking", "thinking": "x"]), call("t1", "todo", obj(["op": "replace"]))], at: t + 2_000, stop: "toolUse"),
            result("t1", "todo", "Updated the todo list", at: t + 2_500, details: obj(["phases": phases])),
            assistant([call("t2", "edit", obj(["path": .string(demoCwd + "/Sources/Router.swift"), "edits": .array([])]))], at: t + 3_000, stop: "toolUse"),
            result("t2", "edit", "Applied 1 edit", at: t + 3_500),
            assistant([call("t3", "bash", obj(["command": "git commit -am \"Cache the router\""]))], at: t + 4_000, stop: "toolUse"),
            result("t3", "bash", "[main 0badc0d] Cache the router\n 1 file changed", at: t + 4_500),
            assistant(
                [text("The cache is in. Next I run the tests."), call("t4", "bash", obj(["command": "swift test"]))], at: t + 5_000,
                stop: "toolUse", tokens: 48_000),
        ]
    }
}

// MARK: - Hermes

/// Writes a synthetic Hermes `state.db` with the sqlite3 C API, in a temp folder of the test.
enum HermesFixture {
    struct Session {
        var id: String
        var title: String
        var cwd = demoCwd
        var startedS: Double
        var endedS: Double?
        var activityS: Double
        var activity = ""
        var endReason: String?
    }

    struct Message {
        var session: String
        var role: String
        var content: String?
        var toolCallID: String?
        var toolCalls: String?
        var toolName: String?
        var atS: Double
    }

    static func create(_ path: String, sessions: [Session], messages: [Message], leases: [(String, String)] = []) {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { return }
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, source TEXT, title TEXT, display_name TEXT, cwd TEXT,
              model TEXT, input_tokens INTEGER, started_at REAL, ended_at REAL, last_activity_at REAL, last_activity_description TEXT,
              end_reason TEXT, archived INTEGER DEFAULT 0, hidden INTEGER DEFAULT 0);
            CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content TEXT, tool_call_id TEXT,
              tool_calls TEXT, tool_name TEXT, timestamp REAL, active INTEGER DEFAULT 1, compacted INTEGER DEFAULT 0);
            CREATE TABLE session_turn_leases (conversation_id TEXT, holder TEXT, acquired_at REAL, expires_at REAL);
            """
        sqlite3_exec(db, schema, nil, nil, nil)
        for s in sessions {
            run(
                db, "INSERT INTO sessions (id, title, cwd, model, input_tokens, started_at, ended_at, last_activity_at, last_activity_description, end_reason) VALUES (?,?,?,?,?,?,?,?,?,?)",
                [.text(s.id), .text(s.title), .text(s.cwd), .text("demo-model-2"), .integer(9_999_999), .real(s.startedS),
                 s.endedS.map { .real($0) } ?? .null, .real(s.activityS), .text(s.activity), s.endReason.map { .text($0) } ?? .null])
        }
        for m in messages {
            run(
                db, "INSERT INTO messages (session_id, role, content, tool_call_id, tool_calls, tool_name, timestamp) VALUES (?,?,?,?,?,?,?)",
                [.text(m.session), .text(m.role), m.content.map { .text($0) } ?? .null, m.toolCallID.map { .text($0) } ?? .null,
                 m.toolCalls.map { .text($0) } ?? .null, m.toolName.map { .text($0) } ?? .null, .real(m.atS)])
        }
        for (conversation, holder) in leases {
            run(db, "INSERT INTO session_turn_leases VALUES (?,?,0,0)", [.text(conversation), .text(holder)])
        }
    }

    private static func run(_ db: OpaquePointer, _ sql: String, _ values: [SQLiteValue]) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .integer(let n): sqlite3_bind_int64(statement, position, n)
            case .real(let n): sqlite3_bind_double(statement, position, n)
            case .text(let t): sqlite3_bind_text(statement, position, t, -1, transient)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        sqlite3_step(statement)
    }

    /// A tool call list in the OpenAI form that Hermes stores.
    static func toolCalls(_ calls: [(id: String, name: String, arguments: JSONValue)]) -> String {
        json(.array(calls.map { obj(["id": .string($0.id), "type": "function", "function": obj(["name": .string($0.name), "arguments": .string(json($0.arguments))])]) }))
    }
}

/// Runs SQL statements on a new SQLite file in a temp folder of a test.
func sqliteFixture(_ path: String, _ statements: [String]) {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { return }
    defer { sqlite3_close(db) }
    for statement in statements { sqlite3_exec(db, statement, nil, nil, nil) }
}

// MARK: - Codex, Gemini CLI, Grok, Antigravity

enum AntigravityFixture {
    /// A step of the transcript: `step_index`, `type`, `status` and `created_at`, with more members.
    /// The status is left out when `status` is `nil`, as a final model step can be.
    static func step(_ index: Int, _ type: String, at ms: Int64, status: String? = "DONE", _ extra: KeyValuePairs<String, JSONValue> = [:]) -> String {
        var members: [String: JSONValue] = ["step_index": .int(Int64(index)), "type": .string(type), "created_at": .string(iso(ms))]
        if let status { members["status"] = .string(status) }
        for (key, value) in extra { members[key] = value }
        return json(.object(members))
    }

    /// A tool call as the transcript writes it: `args` is an object whose string values are JSON string literals.
    /// The value `"\"/a/b\""` holds the text `/a/b`.
    static func call(_ name: String, _ args: KeyValuePairs<String, String>) -> JSONValue {
        obj(["name": .string(name), "args": .object(Dictionary(args.map { ($0.key, JSONValue.string(json(.string($0.value)))) }, uniquingKeysWith: { _, last in last }))])
    }
}

enum CodexFixture {
    static func line(_ type: String, at ms: Int64, _ payload: JSONValue) -> String {
        json(obj(["timestamp": .string(iso(ms)), "type": .string(type), "payload": payload]))
    }

    static func event(_ type: String, at ms: Int64, _ extra: [String: JSONValue] = [:]) -> String {
        var members = extra
        members["type"] = .string(type)
        return line("event_msg", at: ms, .object(members))
    }

    static func item(_ type: String, at ms: Int64, _ extra: [String: JSONValue]) -> String {
        var members = extra
        members["type"] = .string(type)
        return line("response_item", at: ms, .object(members))
    }
}
