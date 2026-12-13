import OrchCore

/// One hook event of Claude Code, as the daemon reads it from the payload on stdin.
///
/// The parser reads a payload from another program: each field has a limit, and a bad field is the same as an absent field.
/// Version note: the field names are those of Claude Code 2.1.341 to 2.1.345. A new field changes nothing.
public struct HookEvent: Sendable, Equatable {
    /// The names of the events that the daemon uses.
    public enum Name {
        /// The one event that the daemon holds open.
        public static let permissionRequest = "PermissionRequest"
        /// The event that ends a session.
        public static let sessionEnd = "SessionEnd"
    }

    /// The most bytes of a session ID. Reason: a UUID has 36 bytes.
    static let maxSessionIDBytes = 128
    /// The largest nesting of a hook payload. Reason: a tool input of a real tool has fewer than 10 levels.
    static let maxDepth = 32

    /// `hook_event_name`, for example `PermissionRequest`.
    public var name: String
    /// `session_id`.
    public var sessionID: String
    /// `tool_name`, for the tool events.
    public var toolName: String?
    /// `tool_input`, for the tool events. It is untrusted data: the daemon never runs it.
    public var toolInput: JSONValue?
    /// `cwd`.
    public var cwd: String?
    /// `permission_mode`.
    public var permissionMode: String?

    /// Creates an event.
    public init(
        name: String, sessionID: String, toolName: String? = nil, toolInput: JSONValue? = nil, cwd: String? = nil,
        permissionMode: String? = nil
    ) {
        self.name = name
        self.sessionID = sessionID
        self.toolName = toolName
        self.toolInput = toolInput
        self.cwd = cwd
        self.permissionMode = permissionMode
    }

    /// Why a payload is not a hook event.
    public enum ParseError: Error, Equatable, Sendable {
        /// The bytes are not one JSON object.
        case notJSON
        /// `hook_event_name` or `session_id` is absent or not usable.
        case missingField(String)
    }

    /// Parses a payload. Fails when the bytes are not JSON, or when the event name or the session ID is not usable.
    public static func parse(_ payload: [UInt8]) -> Result<HookEvent, ParseError> {
        guard let value = try? JSONValue.parse(payload, maxDepth: maxDepth), let object = UntrustedObject(value) else {
            return .failure(.notJSON)
        }
        guard let name = object.text("hook_event_name", maxLength: 64) else { return .failure(.missingField("hook_event_name")) }
        // A session ID is part of an entity `id`. A long or odd one is refused, not cut.
        guard case .string(let session)? = object.members["session_id"], session.utf8.count <= maxSessionIDBytes, isSafeID(session)
        else { return .failure(.missingField("session_id")) }
        var input: JSONValue?
        if let raw = object.members["tool_input"], case .object = raw { input = raw }
        return .success(
            HookEvent(
                name: name, sessionID: session, toolName: object.text("tool_name", maxLength: 128), toolInput: input,
                cwd: object.path("cwd"), permissionMode: object.text("permission_mode", maxLength: 32)))
    }

    /// `true` for a session ID that is safe as part of an entity `id`: letters, digits, `-` and `_`.
    static func isSafeID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D
                || byte == 0x5F
        }
    }

    /// The `id` of the `agent` entity of this session. It matches the `ClaudeCodeAdapter`.
    public var agentID: String { ClaudeCodeAdapter.idPrefix + sessionID }
}
