import OrchCore

/// Finds Hermes Agent sessions in `~/.hermes/state.db` and their task boards in `~/.hermes/kanban.db`.
///
/// Source: the Hermes Agent source installed on the build machine (schema version 31 live, 35 in the code).
/// - `sessions` gives the title, folder, model and times (REAL seconds). A non-empty `last_activity_description`
///   means that a turn runs. A row with `end_reason = 'compression'` continues in a child row; the adapter shows the child.
/// - `messages` gives the prompts, the answers, the tool calls (`tool_calls` JSON) and the results (`role = 'tool'`).
/// - `session_turn_leases` names the pid of a running turn: `holder = 'pid=<n>:...'`.
/// Only explicit context columns describe current usage. Lifetime totals are ignored.
///
/// Trust tier: `transcript`. The adapter opens each store read-only for one read and closes it.
public final class HermesAdapter: AgentAdapter {
    public let name = "hermes"
    public let capabilities = AdapterCapabilities(
        discover: .exact, status: .exact, blocked: .heuristic, toolCalls: .exact, tokens: .none, timeline: .none, locator: .none,
        stability: .internal)

    /// The prefix of the `id` of an `agent` entity of this adapter.
    public static let idPrefix = "hermes:"
    /// The most sessions that the adapter follows.
    public static let maxSessions = 128
    /// The most message rows that one refresh reads for one session. Reason: a long session catches up over
    /// several refreshes, so one tick stays short.
    public static let maxMessagesPerRead = 400
    /// The shortest time between two reads of an unchanged store. Reason: the state rules need a fresh time,
    /// not fresh rows; a changed store reads at once.
    public static let unchangedReadGapMs: Int64 = 15_000
    /// The most characters of a message that the adapter reads.
    public static let maxContentCharacters = 4_096

    private struct Tracked {
        var fold = SessionFold()
        var lastMessageID: Int64 = 0
        var row: SessionRow
        var caughtUp = false
    }

    struct SessionRow: Equatable {
        var id: String
        var title: String?
        var cwd: String?
        var model: String?
        var startedMs: Int64?
        var endedMs: Int64?
        var activityMs: Int64?
        var activity: String
        var pid: Int32?
        var contextTokens: Int64?
        var contextLimit: Int64?
    }

    private let home: String
    private let census: AgentProcessCensus?
    private let clock: any DaemonClock
    private var tracked: [String: Tracked] = [:]
    private var stamp: [FileStatus?] = []
    private var lastRead: Instant?
    private var failure: String?
    private var moreWork = false

    /// Creates the adapter for a home folder.
    public init(home: String, census: AgentProcessCensus?, clock: any DaemonClock) {
        self.home = home
        self.census = census
        self.clock = clock
    }

    private var root: String { home + "/.hermes" }
    private var stateDB: String { root + "/state.db" }
    private var kanbanDB: String { root + "/kanban.db" }

    public func refresh() -> AdapterReport {
        guard FileIO.status(root)?.kind == .directory else {
            tracked = [:]
            return AdapterReport(observations: [], health: AgentHealth.absent(name, "~/.hermes"))
        }
        guard FileIO.status(stateDB)?.kind == .file else {
            tracked = [:]
            return AdapterReport(observations: [], health: AdapterStatus(name: name, health: .ok, detail: "~/.hermes/state.db does not exist"))
        }
        let now = clock.now()
        let wall = clock.wallMs()
        let current = [stateDB, stateDB + "-wal", kanbanDB, kanbanDB + "-wal"].map { FileIO.status($0) }
        if current != stamp || moreWork || lastRead.map({ now - $0 >= Self.unchangedReadGapMs }) ?? true {
            stamp = current
            lastRead = now
            read(wallMs: wall)
        }

        let snapshot = census?.snapshot()
        let ids = tracked.keys.sorted()
        var byPid: [String: AgentProcess] = [:]
        var unpaired: [String] = []
        for id in ids {
            guard let entry = tracked[id] else { continue }
            if let pid = entry.row.pid, let process = snapshot?.process(pid: pid), process.agent == "hermes" {
                byPid[id] = process
            } else {
                unpaired.append(id)
            }
        }
        let unpairedIndex = Dictionary(uniqueKeysWithValues: zip(unpaired, unpaired.indices))
        let used = Set(byPid.values.map(\.pid))
        let pairs = SessionRules.pairByFolder(
            sessions: unpaired.map { (tracked[$0]?.row.cwd, tracked[$0]?.row.activityMs ?? 0) },
            processes: (snapshot?.processes(of: "hermes") ?? []).filter { !used.contains($0.pid) })
        var observations: [AgentObservation] = []
        for id in ids {
            guard let entry = tracked[id] else { continue }
            let process = byPid[id] ?? unpairedIndex[id].flatMap { pairs[$0] }
            let liveness: SessionRules.Liveness = process.map { .alive($0) } ?? (snapshot?.complete == true ? .noProcess : .unknown)
            var claim = SessionRules.claim(
                fold: entry.fold, updatedMs: entry.row.activityMs, liveness: liveness, turnEndKnown: true, tier: .transcript,
                source: "hermes state.db", wallMs: wall)
            if entry.row.endedMs != nil && process == nil {
                claim = StateClaim(
                    state: .ended, confidence: .high, evidence: "hermes state.db: session ended", tier: .transcript, sinceMs: entry.row.endedMs)
            }
            observations.append(
                SessionRules.observation(
                    adapter: name, idPrefix: Self.idPrefix, agent: "hermes", nativeID: id, fold: entry.fold, claim: claim, process: process,
                    processKnown: snapshot?.complete == true, wallMs: wall))
        }
        let health: AdapterStatus =
            failure.map { AdapterStatus(name: name, health: .degraded, detail: $0) } ?? AdapterStatus(name: name, health: .ok)
        return AdapterReport(observations: observations, health: health, watchPaths: [root, stateDB + "-wal"], moreWork: moreWork)
    }

    // MARK: - The read

    private func read(wallMs: Int64) {
        let since = Double(wallMs - SessionRules.listWindowMs) / 1_000
        let result = ReadOnlySQLite.read(stateDB) { (db) throws(ReadOnlySQLite.Failure) -> [SessionRow] in
            let rows = try Self.sessions(db, sinceSeconds: since)
            for row in rows {
                var entry = tracked[row.id] ?? Tracked(fold: SessionFold(cwd: row.cwd), row: row)
                entry.row = row
                let messages = try Self.messages(db, session: row.id, after: entry.lastMessageID)
                for message in messages {
                    entry.lastMessageID = max(entry.lastMessageID, message.id)
                    entry.fold.apply(message.line)
                }
                entry.caughtUp = messages.count < Self.maxMessagesPerRead
                entry.fold.apply(Self.sessionLine(row, phase: entry.fold.tracker.phase, caughtUp: entry.caughtUp))
                tracked[row.id] = entry
            }
            return rows
        }
        switch result {
        case .success(let rows):
            failure = nil
            let keep = Set(rows.map(\.id))
            tracked = tracked.filter { keep.contains($0.key) }
            moreWork = tracked.values.contains { !$0.caughtUp }
            readBoards()
        case .failure(let error):
            // The rows of the last good read stay. A busy writer is normal; the next read tries again.
            moreWork = false
            failure = error == .query(5) ? nil : "state.db: read failed (\(error))"
        }
    }

    private static let waitPhrases = [
        "waiting for user approval", "awaiting approval", "waiting for approval", "needs approval", "needs confirmation",
        "waiting for user input", "waiting for user", "ask_user",
    ]

    /// The facts of the session row: names, the turn state from `last_activity_description`, and an approval wait.
    static func sessionLine(_ row: SessionRow, phase: ProgressTracker.Phase, caughtUp: Bool) -> SessionLine {
        var facts: [SessionFact] = [.sessionID(row.id)]
        if let title = row.title { facts.append(.title(title)) }
        if let cwd = row.cwd { facts.append(.cwd(cwd)) }
        if let model = row.model { facts.append(.model(model)) }
        if let pid = row.pid { facts.append(.pid(pid)) }
        if let tokens = row.contextTokens, tokens > 0 {
            facts.append(.progress(.context(tokens: tokens, model: row.model)))
            if let limit = row.contextLimit, limit > 0 { facts.append(.progress(.contextLimit(limit))) }
        }
        guard caughtUp else { return SessionLine(atMs: nil, facts) }
        let activity = row.activity.lowercased()
        if activity.isEmpty {
            if phase == .open { facts.append(.progress(.turnEnded)) }
        } else if waitPhrases.contains(where: { activity.contains($0) }) {
            facts.append(.approval(tool: nil))
        } else if phase != .open {
            facts.append(.progress(.thinking))
        }
        return SessionLine(atMs: row.activityMs, facts)
    }

    static func sessions(_ db: ReadOnlySQLite.Connection, sinceSeconds: Double) throws(ReadOnlySQLite.Failure) -> [SessionRow] {
        let columns = try db.columns(of: "sessions")
        guard columns.contains("id") else { return [] }
        func column(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        let activity = columns.contains("last_activity_at") ? "last_activity_at" : "started_at"
        var filters = ["coalesce(\(activity), started_at, 0) >= ?"]
        if columns.contains("end_reason") { filters.append("coalesce(end_reason, '') != 'compression'") }
        if columns.contains("archived") { filters.append("coalesce(archived, 0) = 0") }
        if columns.contains("hidden") { filters.append("coalesce(hidden, 0) = 0") }
        let sql = """
            SELECT id, \(column("title")), \(column("display_name")), \(column("cwd")), \(column("model")), \(column("started_at")),
            \(column("ended_at")), \(column(activity)), substr(coalesce(\(column("last_activity_description")), ''), 1, 200),
            coalesce(nullif(\(column("last_context_tokens")), 0), nullif(\(column("context_tokens")), 0)),
            coalesce(nullif(\(column("context_window")), 0), nullif(\(column("context_limit")), 0))
            FROM sessions WHERE \(filters.joined(separator: " AND ")) ORDER BY coalesce(\(activity), started_at) DESC LIMIT \(maxSessions)
            """
        let rows = try db.query(sql, [.real(sinceSeconds)], maxRows: maxSessions)
        let leases = try Self.leases(db)
        return rows.compactMap { row in
            guard row.count == 11, let id = row[0].text.flatMap({ SessionFiles.line(.string($0), max: 128) }) else { return nil }
            func ms(_ value: SQLiteValue) -> Int64? {
                value.real.flatMap { $0 > 0 && $0 < 4_102_444_800 ? Int64($0 * 1_000) : nil }
            }
            return SessionRow(
                id: id, title: (row[2].text ?? row[1].text).flatMap { SessionFiles.line(.string($0)) },
                cwd: row[3].text.flatMap { SessionFiles.path(.string($0)) }, model: row[4].text.flatMap { SessionFiles.line(.string($0), max: 128) },
                startedMs: ms(row[5]), endedMs: ms(row[6]), activityMs: ms(row[7]), activity: row[8].text ?? "", pid: leases[id],
                contextTokens: row[9].integer, contextLimit: row[10].integer)
        }
    }

    /// The pid of each running turn, by conversation ID.
    static func leases(_ db: ReadOnlySQLite.Connection) throws(ReadOnlySQLite.Failure) -> [String: Int32] {
        let columns = try db.columns(of: "session_turn_leases")
        guard columns.contains("conversation_id"), columns.contains("holder") else { return [:] }
        let rows = try db.query("SELECT conversation_id, holder FROM session_turn_leases LIMIT 256", maxRows: 256)
        var result: [String: Int32] = [:]
        for row in rows where row.count == 2 {
            guard let id = row[0].text, let holder = row[1].text, holder.hasPrefix("pid=") else { continue }
            let digits = holder.dropFirst(4).prefix { $0.isASCII && $0.isNumber }
            if let pid = Int32(digits), pid > 0 { result[id] = pid }
        }
        return result
    }

    struct MessageRow {
        var id: Int64
        var line: SessionLine
    }

    static func messages(_ db: ReadOnlySQLite.Connection, session: String, after: Int64) throws(ReadOnlySQLite.Failure) -> [MessageRow] {
        let columns = try db.columns(of: "messages")
        guard columns.contains("id"), columns.contains("session_id"), columns.contains("role") else { return [] }
        func column(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        let active = columns.contains("active") ? " AND coalesce(active, 1) = 1" : ""
        let sql = """
            SELECT id, role, substr(\(column("content")), 1, \(maxContentCharacters)), \(column("tool_call_id")),
            substr(\(column("tool_calls")), 1, 16384), \(column("tool_name")), \(column("timestamp"))
            FROM messages WHERE session_id = ? AND id > ?\(active) ORDER BY id LIMIT \(maxMessagesPerRead)
            """
        let rows = try db.query(sql, [.text(session), .integer(after)], maxRows: maxMessagesPerRead)
        return rows.compactMap { row in
            guard row.count == 7, let id = row[0].integer else { return nil }
            let at = row[6].real.flatMap { $0 > 0 && $0 < 4_102_444_800 ? Int64($0 * 1_000) : nil }
            return MessageRow(
                id: id,
                line: SessionLine(
                    atMs: at,
                    messageFacts(role: row[1].text ?? "", content: row[2].text, toolCallID: row[3].text, toolCalls: row[4].text, toolName: row[5].text)))
        }
    }

    /// The facts of one message row.
    static func messageFacts(role: String, content raw: String?, toolCallID: String?, toolCalls: String?, toolName: String?) -> [SessionFact] {
        // Structured content starts with a NUL byte and `json:`.
        var content = raw
        var structured: JSONValue?
        if let text = raw, text.hasPrefix("\u{0}json:") {
            structured = try? JSONValue.parse(String(text.dropFirst(6)), maxDepth: 16)
            content = SessionText.content(structured?["content"] ?? structured)
        }
        var facts: [SessionFact] = []
        switch role {
        case "user":
            if let content, !content.isEmpty { facts.append(.progress(.prompt(content))) }
        case "assistant":
            if let content, !content.isEmpty { facts.append(.progress(.assistantText(content))) }
            let calls = toolCalls.flatMap { try? JSONValue.parse($0, maxDepth: 16) }?.arrayValue ?? []
            for call in calls {
                let function = call["function"]
                guard let name = SessionFiles.line(function?["name"] ?? call["name"], max: 128) else { continue }
                // An ID of the form `call_x|item_y` names the call by its first part.
                let fullID = SessionFiles.line(call["call_id"], max: 128) ?? SessionFiles.line(call["id"], max: 128) ?? name
                let id = String(fullID.split(separator: "|").first ?? Substring(fullID))
                facts.append(.progress(.toolCall(id: id, name: name, input: SessionText.embeddedJSON(function?["arguments"] ?? call["arguments"]))))
            }
        case "tool":
            guard let rawID = toolCallID else { break }
            let id = String(rawID.split(separator: "|").first ?? Substring(rawID))
            let json = structured ?? content.flatMap { try? JSONValue.parse($0, maxDepth: 16) }
            let exit = (json?["exit_code"] ?? json?["returncode"])?.intValue.map { Int(clamping: $0) }
            let isError = (json?["error"]?.stringValue?.isEmpty == false) || json?["success"]?.boolValue == false
            let text = json?["output"]?.stringValue ?? content
            facts.append(.progress(.toolResult(id: id, isError: isError, exitCode: exit ?? text.flatMap(SessionText.exitCode(in:)), text: text)))
            // The todo tool answers with the whole list.
            if let todos = json?["todos"]?.arrayValue, toolName == "todo_list" || toolName == "todo" {
                var items: [AgentProgress.PlanItem] = []
                for todo in todos {
                    guard let line = SessionFiles.line(todo["content"], max: AgentProgress.Limits.lineCharacters) else { continue }
                    let status = todo["status"]?.stringValue ?? "pending"
                    if PlanRules.isRemoved(status) { continue }
                    items.append(AgentProgress.PlanItem(text: line, status: PlanRules.status(status) ?? .pending))
                }
                facts.append(.progress(.planSnapshot(items: items, total: nil, source: "todo tool")))
            }
        default:
            break
        }
        return facts
    }

    // MARK: - The task board

    /// Reads the cards of each tracked session from `kanban.db`, when it exists. A card names its originating session.
    private func readBoards() {
        guard FileIO.status(kanbanDB)?.kind == .file, !tracked.isEmpty else { return }
        let ids = tracked.keys.sorted()
        let result = ReadOnlySQLite.read(kanbanDB) { (db) throws(ReadOnlySQLite.Failure) -> [String: [AgentProgress.PlanItem]] in
            let columns = try db.columns(of: "tasks")
            guard columns.contains("session_id"), columns.contains("title"), columns.contains("status") else { return [:] }
            var boards: [String: [AgentProgress.PlanItem]] = [:]
            for start in stride(from: 0, to: ids.count, by: 64) {
                let chunk = ids[start...].prefix(64)
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let sql = """
                    SELECT session_id, substr(title, 1, 400), status FROM tasks
                    WHERE session_id IN (\(placeholders)) ORDER BY rowid LIMIT 2000
                    """
                let rows = try db.query(sql, chunk.map(SQLiteValue.text), maxRows: 2_000)
                for row in rows {
                    guard row.count == 3, let id = row[0].text, (boards[id]?.count ?? 0) < 200,
                        let title = row[1].text.flatMap({ SessionFiles.line(.string($0), max: AgentProgress.Limits.lineCharacters) })
                    else { continue }
                    let status = row[2].text ?? "todo"
                    if PlanRules.isRemoved(status) { continue }
                    boards[id, default: []].append(.init(text: title, status: PlanRules.status(status) ?? .pending))
                }
            }
            return boards
        }
        guard case .success(let boards) = result else { return }
        for (id, items) in boards {
            tracked[id]?.fold.apply(SessionLine(atMs: nil, [.progress(.planSnapshot(items: items, total: nil, source: "kanban"))]))
        }
    }
}
