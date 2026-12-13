import Foundation
import OrchCore

/// The hook block that the owner merges into `~/.claude/settings.json`.
///
/// This code only builds text. `orchctl hooks print` writes the text to stdout. Nothing writes `settings.json`:
/// the owner reads the block and adds it.
enum HookBlock {
    /// The events that only report. They run with `async`, so a hook never delays Claude Code.
    ///
    /// `WorktreeCreate` and `WorktreeRemove` are not here, on purpose. A `WorktreeCreate` hook replaces the
    /// `git worktree` step of Claude Code and must print the new path; a hook that only reports makes
    /// `claude --worktree` and each subagent worktree fail. The daemon reads worktrees from git instead.
    static let telemetryEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied", "Notification",
        "SubagentStart", "SubagentStop", "Stop", "StopFailure", "Interrupt", "PreCompact", "PostCompact", "CwdChanged",
    ]

    /// The events that the block must never name. Reason: a hook on them changes what Claude Code does.
    static let forbiddenEvents = ["WorktreeCreate", "WorktreeRemove"]
    /// The timeout of a telemetry hook, in seconds. Reason: `orch-hook` waits at most 5 s for the reply of the daemon.
    static let telemetryTimeoutSeconds = 5
    /// The timeout of the `PermissionRequest` hook, in seconds. Reason: the daemon holds a request for 600 s and
    /// `orch-hook` waits 610 s, so the hook must live longer than both.
    static let permissionTimeoutSeconds = 630
    /// The timeout of the `SessionEnd` hook, in seconds. Reason: the process exits at the end, and all `SessionEnd` hooks share 1.5 s by default.
    static let sessionEndTimeoutSeconds = 2

    /// The text of the block as pretty JSON, with a final line feed.
    /// - Parameter orchHook: the path of the `orch-hook` program, or its bare name.
    static func render(orchHook: String) -> String {
        let plain = quoted(orchHook)
        func entry(_ event: String, command: String, timeout: Int, async: Bool) -> String {
            let asyncPart = async ? "\"async\": true, " : ""
            return """
                    \(string(event)): [
                      { "hooks": [ { "type": "command", \(asyncPart)"timeout": \(timeout), "command": \(string(command)) } ] }
                    ]
                """
        }
        var entries: [String] = []
        for event in telemetryEvents { entries.append(entry(event, command: plain, timeout: telemetryTimeoutSeconds, async: true)) }
        entries.append(entry("PermissionRequest", command: plain + " --hold", timeout: permissionTimeoutSeconds, async: false))
        entries.append(entry("SessionEnd", command: plain, timeout: sessionEndTimeoutSeconds, async: false))
        return "{\n  \"hooks\": {\n" + entries.joined(separator: ",\n") + "\n  }\n}\n"
    }

    /// A JSON string literal.
    private static func string(_ text: String) -> String {
        String(decoding: JSONValue.string(text).encoded(), as: UTF8.self)
    }

    /// The path as one shell word: in double quotes, with `"`, `\`, `$` and the back tick escaped.
    /// Claude Code runs a hook command through the shell, so a path with a space must be quoted.
    private static func quoted(_ path: String) -> String {
        var out = "\""
        for character in path {
            if "\"\\$`".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out + "\""
    }
}
