// Each text format of the app in one place: ages, token counts, the cut of the activity line, clock times.
// Each function is pure. The same input gives the same text on each machine.
import Foundation

/// The text formats of the app.
public nonisolated enum Format {
    /// The age of a state in one short unit: `45s`, `12m`, `5h`, `52d`.
    /// A negative age gives `0s`, because the clock of a daemon can be ahead of the clock of the app.
    public static func age(milliseconds: Int64) -> String {
        let seconds = max(0, milliseconds) / 1_000
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3_600)h" }
        return "\(seconds / 86_400)d"
    }

    /// The age between a start time and now, both in ms since the Unix epoch. `nil` when the start is not known.
    public static func age(sinceMs: Int64?, nowMs: Int64) -> String? {
        guard let sinceMs else { return nil }
        return age(milliseconds: nowMs - sinceMs)
    }

    /// The age as words for VoiceOver: "45 seconds", "1 minute", "5 hours", "52 days".
    public static func spokenAge(milliseconds: Int64) -> String {
        let seconds = max(0, milliseconds) / 1_000
        func unit(_ value: Int64, _ name: String) -> String { value == 1 ? "1 \(name)" : "\(value) \(name)s" }
        if seconds < 60 { return unit(seconds, "second") }
        if seconds < 3_600 { return unit(seconds / 60, "minute") }
        if seconds < 86_400 { return unit(seconds / 3_600, "hour") }
        return unit(seconds / 86_400, "day")
    }

    /// A token count with at most 3 digits and a unit: `0`, `999`, `1.2k`, `214k`, `9.4M`, `12M`, `1.5B`.
    /// The value is cut, not rounded up, so the text never shows more tokens than the agent used.
    public static func tokens(_ count: Int64) -> String {
        let value = max(0, count)
        if value < 1_000 { return "\(value)" }
        for (limit, unit) in [(Int64(1_000_000), "k"), (1_000_000_000, "M"), (1_000_000_000_000, "B")] {
            if value < limit {
                let base = limit / 1_000
                let whole = value / base
                if whole < 10 {
                    let tenth = (value % base) * 10 / base
                    return tenth == 0 ? "\(whole)\(unit)" : "\(whole).\(tenth)\(unit)"
                }
                return "\(whole)\(unit)"
            }
        }
        return "\(value / 1_000_000_000_000)T"
    }

    /// The largest count of characters of an activity line on a card or in a row.
    /// Reason: about 3 times the widest card line, so a long command still gives a useful tooltip.
    public static let activityLimit = 160

    /// One line of activity text: the first line of the input, with each run of white space as one space,
    /// no control character, and at most `limit` characters. A cut line ends with "...".
    public static func activity(_ text: String, limit: Int = activityLimit) -> String {
        clean(text, limit: limit, firstLineOnly: true)
    }

    /// The largest count of characters of a name from a daemon: a title, a branch, a host, a model, a path.
    /// Reason: above a real branch name, host name or path below the home folder. The view cuts it more by width.
    public static let displayLimit = 256

    /// A string from a daemon, safe to show.
    ///
    /// The text becomes one line: each run of white space, line ends, control characters and format characters
    /// is one space, and the text has no space at its start or end. The format characters include the bidi overrides
    /// (U+202A to U+202E, U+2066 to U+2069) and the zero width characters (U+200B to U+200F, U+FEFF).
    /// The result has at most `limit` characters; a cut text ends with "...".
    /// Each view that shows a daemon string reads it through this function or through `activity`.
    public static func display(_ text: String, limit: Int = displayLimit) -> String {
        clean(text, limit: limit, firstLineOnly: false)
    }

    /// `display`, with `nil` for an absent string and for a string that is empty after the cleaning.
    public static func displayIfAny(_ text: String?, limit: Int = displayLimit) -> String? {
        guard let text else { return nil }
        let result = display(text, limit: limit)
        return result.isEmpty ? nil : result
    }

    private static func clean(_ text: String, limit: Int, firstLineOnly: Bool) -> String {
        var result = ""
        var count = 0
        var pendingSpace = false
        let cap = max(1, limit)
        for scalar in text.unicodeScalars {
            if firstLineOnly, scalar == "\n" || scalar == "\r" {
                // The first line that has content is the activity line.
                if count > 0 { break }
                continue
            }
            // A format character becomes a space, so a hidden character leaves a visible mark.
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .format
            {
                pendingSpace = count > 0
                continue
            }
            if pendingSpace {
                if count + 1 >= cap { return result + "..." }
                result.unicodeScalars.append(" ")
                count += 1
                pendingSpace = false
            }
            if count >= cap { return result + "..." }
            result.unicodeScalars.append(scalar)
            count += 1
        }
        return result
    }

    /// The count of changed files as text: "0 files", "1 file", "12 files".
    public static func files(_ count: Int64) -> String {
        count == 1 ? "1 file" : "\(max(0, count)) files"
    }

    /// A cost estimate in US dollars: "$0.04", "$3.10", "$128". The UI adds the word "est." beside it.
    public static func cost(_ dollars: Double) -> String {
        guard dollars.isFinite, dollars >= 0 else { return "$0.00" }
        if dollars >= 100 { return "$\(Int64(dollars.rounded()))" }
        let cents = Int64((dollars * 100).rounded())
        let fraction = cents % 100
        return "$\(cents / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }

    /// A wall clock time as `HH:MM` in 24-hour form.
    public static func clock(ms: Int64, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: Double(ms) / 1_000))
        let hour = parts.hour ?? 0, minute = parts.minute ?? 0
        return "\(hour < 10 ? "0" : "")\(hour):\(minute < 10 ? "0" : "")\(minute)"
    }

    /// A wall clock time as `HH:MM:SS` in 24-hour form, for the time column of the timeline.
    public static func clockSeconds(ms: Int64, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.second], from: Date(timeIntervalSince1970: Double(ms) / 1_000))
        let second = parts.second ?? 0
        return "\(clock(ms: ms, timeZone: timeZone)):\(second < 10 ? "0" : "")\(second)"
    }

    /// The name of a repo from the path of its root: the last path part. An empty path gives "(no repo)".
    public static func repoName(root: String?) -> String {
        guard let root else { return noRepo }
        let parts = root.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = parts.last else { return noRepo }
        return String(last)
    }

    /// The last folder of a path, or `nil` for an absent path, the root, or an empty path.
    public static func lastFolder(_ path: String?) -> String? {
        guard let path else { return nil }
        guard let last = path.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
        return String(last)
    }

    /// The text for an agent with no worktree.
    public static let noRepo = "(no repo)"

    /// The text for a worktree with a detached head.
    public static let detached = "(detached)"

    /// The home folder as `~` at the start of a path, so a path line stays short.
    public static func tildePath(_ path: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// A short host name: the part before the first dot. "worker.example.net" gives "worker".
    public static func shortHost(_ host: String) -> String {
        guard let dot = host.firstIndex(of: "."), dot != host.startIndex else { return host }
        return String(host[..<dot])
    }
}
