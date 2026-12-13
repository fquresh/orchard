// The words and the symbols of the attention surfaces. Each function is pure, so a test reads each result.
import Foundation

/// The text rules of the popover and of the notifications.
public nonisolated enum AttentionText {
    /// The largest count of characters of a request line. Reason: the popover row shows one line and a tooltip
    /// holds the rest; a notification body shows about 4 lines of 60 characters.
    public static let detailLimit = 200

    /// The short word of a reason, as the state card says it: "permission", "question", "plan".
    public static func reasonWord(_ reason: AttentionEntry.Reason) -> String {
        switch reason {
        case .permission: return "Permission"
        case .question: return "Question"
        case .plan: return "Plan approval"
        case .password: return "Password prompt"
        case .stdin: return "Input prompt"
        case .failure: return "Failed"
        case .suspect: return "Suspect"
        }
    }

    /// The title of a notification: the agent name, so the lock screen says who asks.
    public static func notificationTitle(_ entry: AttentionEntry) -> String {
        Format.display(entry.agentName, limit: 80)
    }

    /// The subtitle of a notification: what the agent needs, with the harness when it is known.
    public static func notificationSubtitle(_ entry: AttentionEntry) -> String {
        let word: String
        switch entry.reason {
        case .permission: word = "Needs your permission"
        case .question: word = "Asks a question"
        case .plan: word = "Needs a plan approval"
        case .password, .stdin: word = "Waits for input"
        case .failure: word = "Failed"
        case .suspect: word = "Looks wrong"
        }
        let harness = Format.display(entry.harness, limit: 40)
        return harness.isEmpty ? word : "\(word) - \(harness)"
    }

    /// The request in one plain line.
    public static func detailLine(_ entry: AttentionEntry) -> String {
        Format.activity(entry.detail, limit: detailLimit)
    }

    /// The age of an item at `now`, for example `4m`.
    public static func age(_ entry: AttentionEntry, now: Date) -> String {
        Format.age(milliseconds: milliseconds(from: entry.since, to: now))
    }

    /// The age of an item as words for VoiceOver, for example "4 minutes".
    public static func spokenAge(_ entry: AttentionEntry, now: Date) -> String {
        Format.spokenAge(milliseconds: milliseconds(from: entry.since, to: now))
    }

    private static func milliseconds(from start: Date, to end: Date) -> Int64 {
        Int64((max(0, end.timeIntervalSince(start)) * 1_000).rounded(.down))
    }

    /// The VoiceOver text of one row, for example "build-api, Claude Code, Permission, Bash: swift test, 4 minutes".
    public static func spokenRow(_ entry: AttentionEntry, now: Date) -> String {
        var parts = [Format.display(entry.agentName, limit: 80)]
        let harness = Format.display(entry.harness, limit: 40)
        if !harness.isEmpty { parts.append(harness) }
        parts.append(reasonWord(entry.reason))
        let detail = detailLine(entry)
        if !detail.isEmpty { parts.append(detail) }
        parts.append(spokenAge(entry, now: now))
        return parts.joined(separator: ", ")
    }

    /// A name that the table does not know, or an empty name, gives `nil`: the chip then shows the `terminal` symbol.
    public static func harnessChip(_ harness: String) -> String? {
        let key = harness.lowercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case "claudecode", "claude", "cc": return "CC"
        case "codex", "cdx": return "CDX"
        case "geminicli", "gemini", "gem": return "GEM"
        case "grok", "grk": return "GRK"
        case "hermes", "her": return "HER"
        case "omp": return "OMP"
        case "pi": return "PI"
        case "agy": return "AGY"
        default: return nil
        }
    }

    /// The symbol of a reason. It is the shape of the state: "Needs you", "Failed" or "Suspect".
    public static func symbol(_ reason: AttentionEntry.Reason) -> String {
        switch reason {
        case .failure: return "xmark.octagon.fill"
        case .suspect: return "questionmark.diamond.fill"
        default: return "hand.raised.fill"
        }
    }
}
