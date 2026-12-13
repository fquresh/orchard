import OrchCore
import OrchardDaemonCore
import Testing

// Synthetic fixtures. Each name, path and ID is invented.
// The key sets follow Claude Code 2.1.341 and 2.1.345 (see the version note in ClaudeSessionFile.swift).

/// A session file right after the process start: 16 keys, no `status`.
let sessionFileAtStart = """
    {"pid":4242,"sessionId":"0a1b2c3d-1111-4222-8333-444455556666","cwd":"/home/dev/api-tests","startedAt":1796900000000,
    "procStart":"Thu Dec 10 10:53:20 2026","pidDomain":"darwin","version":"2.1.341","kind":"interactive","entrypoint":"cli",
    "messagingSocketPath":"/tmp/invented.sock","name":"api-tests","nameSince":1796900000000,"nameSource":"cwd",
    "peerProtocol":1,"peerFeatures":[],"asksForConvertedSkills":false,"updatedAt":1796900000500}
    """

/// A session file after the first status change: 19 keys.
let sessionFileAfterStatus = """
    {"pid":4242,"sessionId":"0a1b2c3d-1111-4222-8333-444455556666","cwd":"/home/dev/api-tests","startedAt":1796900000000,
    "procStart":"Thu Dec 10 10:53:20 2026","pidDomain":"darwin","version":"2.1.345","kind":"interactive","entrypoint":"cli",
    "messagingSocketPath":"/tmp/invented.sock","name":"auth-fixes","nameSince":1796900000000,"nameSource":"user",
    "peerProtocol":1,"peerFeatures":["x"],"asksForConvertedSkills":false,"updatedAt":1796900060000,
    "status":"waiting","waitingFor":"permission prompt","statusUpdatedAt":1796900059000}
    """

@Suite("Claude Code parsers")
struct ClaudeParserTests {
    // MARK: - The session file

    @Test("the session file name gives the pid, and each other name gives nil")
    func fileNames() {
        #expect(ClaudeSessionFileParser.pid(fromFileName: "4242.json") == 4242)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "4242.ab12cd.key") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "4242.json.tmp") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "0042.json") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: ".json") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "-1.json") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "99999999999.json") == nil)
        #expect(ClaudeSessionFileParser.pid(fromFileName: "12a.json") == nil)
    }

    @Test("a session file at the process start parses with no status")
    func sessionFileAtStartParses() throws {
        let file = try ClaudeSessionFileParser.parse(Array(sessionFileAtStart.utf8), filePid: 4242).get()
        #expect(file.pid == 4242)
        #expect(file.sessionID == "0a1b2c3d-1111-4222-8333-444455556666")
        #expect(file.cwd == "/home/dev/api-tests")
        #expect(file.name == "api-tests")
        #expect(file.kind == "interactive")
        #expect(file.entrypoint == "cli")
        #expect(file.version == "2.1.341")
        #expect(file.status == nil)
        #expect(file.waitingFor == nil)
        #expect(file.statusUpdatedAtMs == nil)
        #expect(file.startedAtMs == 1_796_900_000_000)
        #expect(file.updatedAtMs == 1_796_900_000_500)
        #expect(file.procStart == "Thu Dec 10 10:53:20 2026")
        #expect(file.pidDomain == "darwin")
    }

    @Test("a session file after a status change parses with status and waitingFor")
    func sessionFileAfterStatusParses() throws {
        let file = try ClaudeSessionFileParser.parse(Array(sessionFileAfterStatus.utf8), filePid: 4242).get()
        #expect(file.status == "waiting")
        #expect(file.waitingFor == "permission prompt")
        #expect(file.statusUpdatedAtMs == 1_796_900_059_000)
        #expect(file.name == "auth-fixes")
        #expect(file.version == "2.1.345")
    }

    @Test("a damaged session file gives a failure and never a crash")
    func damagedSessionFiles() {
        func failure(_ text: String, pid: Int32 = 4242) -> ClaudeParseFailure? {
            if case .failure(let failure) = ClaudeSessionFileParser.parse(Array(text.utf8), filePid: pid) { return failure }
            return nil
        }
        #expect(failure("") == .empty)
        #expect(failure("{\"pid\":4242,\"status\":\"bu") == .notJSON)
        #expect(failure("[4242]") == .wrongShape("the top level is not an object"))
        #expect(failure("{\"sessionId\":\"abc\"}") == .wrongShape("pid"))
        #expect(failure("{\"pid\":\"4242\"}") == .wrongShape("pid"))
        #expect(failure("{\"pid\":-3}") == .wrongShape("pid"))
        #expect(failure("{\"pid\":4243}") == .wrongShape("pid differs from the file name"))
        let large = "{\"pid\":4242,\"x\":\"" + String(repeating: "a", count: ClaudeSessionFileParser.maxBytes) + "\"}"
        #expect(failure(large) == .tooLarge)
        let deep = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        #expect(failure(deep) == .notJSON)
    }

    @Test("unknown keys, wrong types and unsafe values become absent fields")
    func unsafeFields() throws {
        let text = """
            {"pid":4242,"futureKey":{"a":[1,2,3]},"sessionId":"../../etc/passwd","cwd":"/home/dev/a\\u0000b",
            "status":12,"name":"line one\\nline two\\t end","startedAt":1796900000,"updatedAt":"soon","statusUpdatedAt":1.5e12}
            """
        let file = try ClaudeSessionFileParser.parse(Array(text.utf8), filePid: 4242).get()
        // A session ID goes into a path, so `/` and `.` make it absent.
        #expect(file.sessionID == nil)
        #expect(file.cwd == nil)
        #expect(file.status == nil)
        #expect(file.name == "line one line two end")
        // Seconds in place of milliseconds are a unit fault.
        #expect(file.startedAtMs == nil)
        #expect(file.updatedAtMs == nil)
        #expect(file.statusUpdatedAtMs == 1_500_000_000_000)
    }

    @Test("a long session name is cut")
    func longName() throws {
        let text = "{\"pid\":7,\"name\":\"" + String(repeating: "n", count: 5_000) + "\"}"
        let file = try ClaudeSessionFileParser.parse(Array(text.utf8), filePid: 7).get()
        #expect(file.name?.count == ClaudeSessionFileParser.maxNameLength)
    }

    // MARK: - claude agents --json

    @Test("the output of claude agents parses each kind of entry")
    func agentsList() throws {
        let text = """
            [{"pid":4242,"cwd":"/home/dev/api-tests","kind":"interactive","startedAt":1796900000000,
              "sessionId":"0a1b2c3d-1111-4222-8333-444455556666","name":"auth-fixes","status":"waiting","waitingFor":"input needed"},
             {"id":"bg-77aa","kind":"background","state":"working","cwd":"/home/dev/worker","name":"nightly","newKey":true},
             {"pid":5151,"sessionId":"ffff0000-1111-4222-8333-444455556666","status":"busy"}]
            """
        let list = try ClaudeAgentsParser.parse(Array(text.utf8)).get()
        #expect(list.skipped == 0)
        #expect(list.entries.count == 3)
        #expect(list.entries[0].pid == 4242)
        #expect(list.entries[0].status == "waiting")
        #expect(list.entries[0].waitingFor == "input needed")
        #expect(list.entries[0].startedAtMs == 1_796_900_000_000)
        #expect(list.entries[1].pid == nil)
        #expect(list.entries[1].backgroundID == "bg-77aa")
        #expect(list.entries[1].state == "working")
        #expect(list.entries[1].kind == "background")
        #expect(list.entries[2].sessionID == "ffff0000-1111-4222-8333-444455556666")
    }

    @Test("a damaged output of claude agents gives a failure, and bad entries are skipped")
    func agentsListDamaged() throws {
        #expect(ClaudeAgentsParser.parse([]) == .failure(.empty))
        #expect(ClaudeAgentsParser.parse(Array("Error: unknown command".utf8)) == .failure(.notJSON))
        #expect(ClaudeAgentsParser.parse(Array("{\"agents\":[]}".utf8)) == .failure(.wrongShape("the top level is not an array")))
        let list = try ClaudeAgentsParser.parse(Array("[1,\"x\",{},{\"name\":\"no key\"},{\"pid\":9}]".utf8)).get()
        #expect(list.entries.count == 1)
        #expect(list.skipped == 4)
        #expect(try ClaudeAgentsParser.parse(Array("[]".utf8)).get().entries.isEmpty)
    }

    // MARK: - Names and times

    @Test("the project slug replaces each character that is not a letter or a digit")
    func projectSlug() {
        #expect(ClaudeNames.projectSlug(cwd: "/home/dev/api-tests") == "-home-dev-api-tests")
        #expect(ClaudeNames.projectSlug(cwd: "/home/dev/my_app.v2") == "-home-dev-my-app-v2")
        #expect(ClaudeNames.projectSlug(cwd: "/home/dev/caf\u{E9}") == "-home-dev-caf-")
    }

    @Test("a session ID is safe for a path or absent")
    func sessionIDs() {
        #expect(ClaudeNames.sessionID("0a1b2c3d-1111-4222-8333-444455556666") == "0a1b2c3d-1111-4222-8333-444455556666")
        #expect(ClaudeNames.sessionID("") == nil)
        #expect(ClaudeNames.sessionID("a/b") == nil)
        #expect(ClaudeNames.sessionID("..") == nil)
        #expect(ClaudeNames.sessionID(String(repeating: "a", count: 65)) == nil)
    }

    @Test("procStart parses the lstart format of ps in UTC")
    func procStart() {
        // 2026-12-10 10:53:20 UTC.
        #expect(ClaudeNames.parseProcStart("Thu Dec 10 10:53:20 2026") == 1_796_900_000)
        // `ps` pads a day below 10 with a space.
        #expect(ClaudeNames.parseProcStart("Tue Dec  1 09:05:00 2026") == 1_796_115_900)
        #expect(ClaudeNames.parseProcStart("Thu Dez 10 10:53:20 2026") == nil)
        #expect(ClaudeNames.parseProcStart("Thu Dec 10 10:53 2026") == nil)
        #expect(ClaudeNames.parseProcStart("Thu Dec 40 10:53:20 2026") == nil)
        #expect(ClaudeNames.parseProcStart("") == nil)
    }

    // MARK: - The pid reuse guard

    @Test("the pid reuse guard compares the kernel start time with procStart")
    func pidReuse() {
        let file = ClaudeSessionFile(pid: 4242, startedAtMs: 1_796_900_000_400, procStart: "Thu Dec 10 10:53:20 2026")
        func entry(_ startMs: Int64) -> ProcessEntry { ProcessEntry(pid: 4242, parent: 1, startMs: startMs, name: "claude") }
        #expect(ClaudeLiveness.check(file: file, entry: nil) == .dead)
        // The kernel value has microseconds, so it is up to 1 s later than `procStart`.
        #expect(ClaudeLiveness.check(file: file, entry: entry(1_796_900_000_000)) == .alive)
        #expect(ClaudeLiveness.check(file: file, entry: entry(1_796_900_000_999)) == .alive)
        // Another process got the pid later.
        #expect(ClaudeLiveness.check(file: file, entry: entry(1_796_903_600_000)) == .pidReused)
        #expect(ClaudeLiveness.check(file: file, entry: entry(1_796_890_000_000)) == .pidReused)
        #expect(ClaudeLiveness.pidReused.isDead)
        #expect(ClaudeLiveness.dead.isDead)
        #expect(!ClaudeLiveness.aliveUnverified.isDead)
    }

    @Test("with no procStart the guard uses startedAt, and with neither it cannot verify")
    func pidReuseFallback() {
        func entry(_ startMs: Int64) -> ProcessEntry { ProcessEntry(pid: 7, parent: 1, startMs: startMs, name: "claude") }
        let withStart = ClaudeSessionFile(pid: 7, startedAtMs: 1_796_900_000_000)
        #expect(ClaudeLiveness.check(file: withStart, entry: entry(1_796_899_999_000)) == .aliveUnverified)
        #expect(ClaudeLiveness.check(file: withStart, entry: entry(1_796_900_060_000)) == .pidReused)
        let bare = ClaudeSessionFile(pid: 7)
        #expect(ClaudeLiveness.check(file: bare, entry: entry(1)) == .aliveUnverified)
        let badText = ClaudeSessionFile(pid: 7, startedAtMs: 1_796_900_000_000, procStart: "garbage")
        #expect(ClaudeLiveness.check(file: badText, entry: entry(1_796_900_060_000)) == .pidReused)
    }
}
