// The history of the prompts that the user sent, with the up and down keys.

/// The sent prompts of one agent, and the position of the user in them.
///
/// Guarantees:
/// - It keeps at most `capacity` entries. The oldest entry goes first.
/// - It keeps no empty entry and no entry that equals the one before it.
/// - Going down past the newest entry gives back the draft that the user had before the first `older`.
public nonisolated struct PromptHistory: Sendable, Equatable {
    /// The most entries. Reason: a long session sends a few hundred prompts; 100 cover the recent ones.
    public static let capacity = 100

    /// The sent prompts, oldest first.
    public private(set) var entries: [String] = []
    /// The index of the entry that the user shows, or `nil` when the user shows the draft.
    public private(set) var position: Int?
    private var draft = ""

    /// Creates a history. The entries are oldest first.
    public init(entries: [String] = []) {
        for entry in entries { record(entry) }
    }

    /// Adds a sent prompt and moves the position to the draft.
    public mutating func record(_ prompt: String) {
        position = nil
        draft = ""
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, entries.last != prompt else { return }
        entries.append(prompt)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    /// The next older entry, or `nil` when there is none. `current` is the text now. It becomes the draft at the first step.
    public mutating func older(current: String) -> String? {
        guard !entries.isEmpty else { return nil }
        if let position {
            guard position > 0 else { return nil }
            self.position = position - 1
        } else {
            draft = current
            position = entries.count - 1
        }
        return position.map { entries[$0] }
    }

    /// The next newer entry, or the draft after the newest entry, or `nil` when the user shows the draft.
    public mutating func newer() -> String? {
        guard let position else { return nil }
        if position + 1 < entries.count {
            self.position = position + 1
            return entries[position + 1]
        }
        self.position = nil
        let text = draft
        draft = ""
        return text
    }

    /// Forgets the position. Use it when the user edits a recalled entry.
    public mutating func detach() {
        position = nil
        draft = ""
    }
}
