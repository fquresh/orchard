// The state of the popover: the sorted rows, the selection, the keys, and the commands in flight.
import Foundation
import Observation

/// A key of the popover, after the event is mapped. The mapping lives in `PopoverKey.init(keyCode:characters:)`.
public nonisolated enum PopoverKey: Sendable, Equatable {
    case up, down
    /// Return or Enter: open the selected agent.
    case open
    /// Escape: close the popover.
    case close
    /// `A`: approve the selected request.
    case approve
    /// `D`: deny the selected request.
    case deny

    /// The key for a key code and the characters of the event, or `nil` for a key that the popover ignores.
    /// The key codes are the hardware codes of macOS (HIToolbox `kVK_*`).
    public init?(keyCode: UInt16, characters: String?) {
        switch keyCode {
        case 126: self = .up
        case 125: self = .down
        case 36, 76: self = .open
        case 53: self = .close
        default:
            switch characters?.lowercased() {
            case "a": self = .approve
            case "d": self = .deny
            default: return nil
            }
        }
    }
}

/// The model of the popover. It reads an `AttentionSource` and nothing else.
@MainActor
@Observable
public final class AttentionQueueModel {
    /// The rows in queue order.
    public private(set) var rows: [AttentionEntry] = []
    /// The counts of the source.
    public private(set) var tally = AttentionTally()
    /// The `id` of the selected row, or `nil` when no row exists.
    public private(set) var selectedID: String?
    /// The `id`s of the items with a command in flight. Their buttons are off.
    public private(set) var busy: Set<String> = []
    /// The last failure text of an item. The row shows it until the next command or until the item is gone.
    public private(set) var failures: [String: String] = [:]

    @ObservationIgnored private let source: any AttentionSource
    /// Runs after the key Escape and after a successful Open. The controller of the popover sets it.
    @ObservationIgnored public var closePopover: @MainActor () -> Void
    @ObservationIgnored private var loop: ObservationLoop<(items: [AttentionEntry], tally: AttentionTally)>?

    /// Creates a model. `closePopover` runs after the key Escape and after a successful Open.
    public init(source: any AttentionSource, closePopover: @escaping @MainActor () -> Void = {}) {
        self.source = source
        self.closePopover = closePopover
    }

    /// Starts to read the source. The rows follow each change of the source.
    public func start() {
        guard loop == nil else { return }
        let source = self.source
        loop = ObservationLoop(
            read: { (items: source.items, tally: source.tally) },
            apply: { [weak self] value in self?.refresh(items: value.items, tally: value.tally) })
    }

    /// Stops to read the source.
    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Applies one read of the source. The selection stays on its item. When the item is gone, the selection moves
    /// to the row at the same place, or to the last row.
    func refresh(items: [AttentionEntry], tally counts: AttentionTally) {
        let previous = rows
        let sorted = items.sorted(by: AttentionEntry.queueOrder)
        if sorted != rows { rows = sorted }
        if counts != tally { tally = counts }
        let ids = Set(sorted.map(\.id))
        if !busy.isSubset(of: ids) { busy.formIntersection(ids) }
        if !failures.keys.allSatisfy(ids.contains) { failures = failures.filter { ids.contains($0.key) } }
        guard !sorted.isEmpty else {
            selectedID = nil
            return
        }
        if let selectedID, ids.contains(selectedID) { return }
        let oldIndex = selectedID.flatMap { id in previous.firstIndex { $0.id == id } } ?? 0
        selectedID = sorted[min(oldIndex, sorted.count - 1)].id
    }

    /// The selected row.
    public var selected: AttentionEntry? {
        rows.first { $0.id == selectedID }
    }

    /// Selects a row by its `id`. An `id` that is not in the list changes nothing.
    public func select(_ id: String) {
        if rows.contains(where: { $0.id == id }) { selectedID = id }
    }

    /// Moves the selection by `delta` rows. It stops at the first and at the last row.
    public func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : rows.count)
        selectedID = rows[min(max(current + delta, 0), rows.count - 1)].id
    }

    /// Handles one key. It returns `true` when the popover used the key.
    @discardableResult
    public func handle(_ key: PopoverKey) -> Bool {
        switch key {
        case .up:
            moveSelection(by: -1)
        case .down:
            moveSelection(by: 1)
        case .close:
            closePopover()
        case .open:
            guard let selected else { return false }
            run(.open, on: selected)
        case .approve:
            guard let selected, selected.canDecide else { return false }
            run(.approve, on: selected)
        case .deny:
            guard let selected, selected.canDecide else { return false }
            run(.deny, on: selected)
        }
        return true
    }

    /// Runs a command on an item, for example from a button.
    public func run(_ command: AttentionCommand, on entry: AttentionEntry) {
        guard !busy.contains(entry.id) else { return }
        if command != .open, !entry.canDecide { return }
        busy.insert(entry.id)
        failures[entry.id] = nil
        let id = entry.id
        let source = self.source
        Task { [weak self] in
            let outcome = await source.perform(command, on: id)
            self?.finish(command, id: id, outcome: outcome)
        }
    }

    private func finish(_ command: AttentionCommand, id: String, outcome: AttentionOutcome) {
        busy.remove(id)
        switch outcome {
        case .done:
            if command == .open { closePopover() }
        case .failed(let reason):
            let text = Format.display(reason, limit: 120)
            failures[id] = text.isEmpty ? "The command failed." : text
        }
    }
}
