import OrchCore

/// Builds the answer of a `PermissionRequest` hook.
///
/// Version note: the shape follows the hook docs of Claude Code 2.1.x. The `allow` shape is verified (probe P9).
/// The `deny` shape with its `message` is verified with Claude Code 2.1.346: the model got the exact message.
/// `updatedInput` for a question is documented, and not verified: `claude -p` 2.1.346 offers no `AskUserQuestion` tool.
public enum HookReply {
    /// The longest `message` of a deny, in bytes. Reason: the model reads it; a long text wastes its context.
    public static let maxMessageBytes = 1_024

    /// The JSON bytes that `orch-hook` prints for a decision.
    public static func bytes(for decision: PermissionDecision) -> [UInt8] {
        var inner: [String: JSONValue]
        switch decision {
        case .allow(let updatedInput):
            inner = ["behavior": .string("allow")]
            if let updatedInput { inner["updatedInput"] = updatedInput }
        case .deny(let message, let interrupt):
            inner = ["behavior": .string("deny"), "message": .string(clip(message))]
            if interrupt { inner["interrupt"] = .bool(true) }
        }
        let value: JSONValue = [
            "hookSpecificOutput": [
                "hookEventName": .string(HookEvent.Name.permissionRequest),
                "decision": .object(inner),
            ]
        ]
        return value.encoded()
    }

    /// The `updatedInput` that answers a question: the tool input with an `answers` object.
    /// `answers` maps the text of each question to the label of the chosen option.
    public static func answerInput(toolInput: JSONValue, answers: [String: String]) -> JSONValue {
        var members = toolInput.objectValue ?? [:]
        members["answers"] = .object(answers.mapValues { JSONValue.string($0) })
        return .object(members)
    }

    private static func clip(_ text: String) -> String {
        guard text.utf8.count > maxMessageBytes else { return text }
        var out = ""
        for character in text {
            if out.utf8.count + character.utf8.count > maxMessageBytes { break }
            out.append(character)
        }
        return out
    }
}
