import OrchCore

/// How one tool call changes a plan.
public enum PlanChange: Sendable, Equatable {
    /// The call gives the whole list. `merge` is `true` when items with an `id` update the old list
    /// and the rest stays (Hermes `todo_list` with `merge: true`).
    case replace([PlanRules.Item], merge: Bool)
    /// The call adds one task. Its `id` comes with the result (Claude Code `TaskCreate`).
    case create(text: String)
    /// The call changes one task by its `id`. A `nil` status keeps the status, and `remove` drops the task.
    case update(id: String, text: String?, status: PlanItemStatus?, remove: Bool)
}

/// The plan rules of each harness: which tool call carries a todo list, and how its items map.
///
/// Guarantees: pure and total. An input of an unknown shape gives `nil`, never a wrong plan.
public enum PlanRules {
    /// One item of a plan, with the `id` of the source when it has one.
    public struct Item: Sendable, Equatable {
        /// The `id` of the source.
        public var id: String?
        /// The text, as one line.
        public var text: String
        /// The status.
        public var status: PlanItemStatus

        /// Creates the value.
        public init(id: String? = nil, text: String, status: PlanItemStatus) {
            self.id = id
            self.text = text
            self.status = status
        }
    }

    /// The keys of a tool input that can hold the list.
    static let listKeys = ["todos", "plan", "steps", "items", "tasks", "entries"]
    /// The keys of an item that can hold its text, in order.
    static let textKeys = ["content", "description", "step", "title", "text", "task", "subject", "name"]

    /// The change of a plan tool call, or `nil` when the call does not change the plan.
    public static func change(tool: String, input: JSONValue?) -> PlanChange? {
        guard ProgressText.family(ofTool: tool) == .plan, let object = input?.objectValue else { return nil }
        switch tool {
        case "TaskCreate":
            guard let subject = text(object["subject"]) ?? text(object["description"]) else { return nil }
            return .create(text: subject)
        case "TaskUpdate":
            guard let id = identifier(object["taskId"]) ?? identifier(object["task_id"]) ?? identifier(object["id"]) else { return nil }
            let raw = object["status"]?.stringValue
            return .update(
                id: id, text: text(object["subject"]), status: raw.flatMap(status), remove: raw.map(isRemoved) ?? false)
        default:
            for key in listKeys {
                guard let list = object[key]?.arrayValue else { continue }
                var items: [Item] = []
                for element in list {
                    guard let entry = element.objectValue else { continue }
                    guard let line = textKeys.lazy.compactMap({ text(entry[$0]) }).first else { continue }
                    let raw = entry["status"]?.stringValue ?? entry["state"]?.stringValue
                    if let raw, isRemoved(raw) { continue }
                    var mapped = raw.flatMap(status) ?? .pending
                    if raw == nil, entry["done"]?.boolValue == true { mapped = .done }
                    items.append(Item(id: identifier(entry["id"]), text: line, status: mapped))
                }
                if items.isEmpty && !list.isEmpty { return nil }
                return .replace(items, merge: object["merge"]?.boolValue ?? false)
            }
            return nil
        }
    }

    /// The `id` of a task that `TaskCreate` made, from its result: `Task #3 created successfully: ...`.
    public static func createdTaskID(fromResult text: String) -> String? {
        guard let range = text.firstRange(of: "#") else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        return digits.isEmpty || digits.count > 9 ? nil : String(digits)
    }

    /// The status for a status word of any harness. A word that means "dropped" gives `nil`; see `isRemoved`.
    public static func status(_ raw: String) -> PlanItemStatus? {
        switch raw.lowercased().filter({ $0.isLetter }) {
        case "pending", "todo", "notstarted", "open", "blocked", "queued", "ready", "triage", "scheduled", "review":
            return .pending
        case "inprogress", "active", "running", "doing", "started", "current":
            return .active
        case "completed", "complete", "done", "finished", "success", "succeeded":
            return .done
        default:
            return isRemoved(raw) ? nil : .pending
        }
    }

    /// `true` for a status word that drops the item from the plan: cancelled, deleted, abandoned, archived.
    public static func isRemoved(_ raw: String) -> Bool {
        ["cancelled", "canceled", "deleted", "abandoned", "archived", "dropped", "removed"]
            .contains(raw.lowercased().filter { $0.isLetter })
    }

    private static func text(_ value: JSONValue?) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let line = ProgressText.cut(ProgressText.oneLine(ProgressText.plainText(raw)), maxCharacters: AgentProgress.Limits.lineCharacters)
        return line.isEmpty ? nil : line
    }

    private static func identifier(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue, !text.isEmpty, text.count <= 64 { return text }
        if let number = value?.intValue { return String(number) }
        return nil
    }
}

/// The context window of a model, when the daemon knows it from a stable public source.
public enum ContextLimits {
    /// The standard context window of Claude models. Source: Anthropic model documentation (200K tokens).
    public static let claudeStandard: Int64 = 200_000
    /// The long context window of Claude models with the 1M option. Source: Anthropic model documentation.
    public static let claudeLong: Int64 = 1_000_000
    /// The context window of Gemini models in Gemini CLI. Source: `packages/core/src/core/tokenLimits.ts`, v0.73.0.
    public static let gemini: Int64 = 1_048_576

    /// The window for a model name and the tokens in use now, or `nil` when the daemon does not know the model.
    /// A Claude context above the standard window proves the long window.
    public static func limit(model: String?, tokens: Int64) -> Int64? {
        guard let model = model?.lowercased(), !model.isEmpty else { return nil }
        if model.contains("claude") || model.hasPrefix("opus") || model.hasPrefix("sonnet") || model.hasPrefix("haiku")
            || model.hasPrefix("fable")
        {
            return model.contains("[1m]") || model.hasSuffix("-1m") || tokens > claudeStandard ? claudeLong : claudeStandard
        }
        if model.contains("gemini") { return gemini }
        let name = model.split(separator: "/").last ?? ""
        func family(_ prefix: String) -> Bool {
            name == prefix || name.hasPrefix(prefix + "-") || name.hasPrefix(prefix + ".") || name.hasPrefix(prefix + ":")
        }
        if family("gpt-4.1") { return 1_047_576 }
        if family("gpt-4o") { return 128_000 }
        if family("o3") || family("o4-mini") || family("o1") { return 200_000 }
        if family("gpt-5") || family("codex") { return 400_000 }
        if family("grok-4") { return 256_000 }
        if family("grok") || name.hasPrefix("qwen") { return 131_072 }
        if family("deepseek") { return 128_000 }
        return nil
    }
}
