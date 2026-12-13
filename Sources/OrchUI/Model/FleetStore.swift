// FleetStore: the state of the whole fleet on the main actor.
// It holds one DaemonModel for each link and one AgentModel for each agent, and it keeps the derived layout.
// It needs OrchCore only. The link code lives in another file and calls `apply(_:from:)`.
import Foundation
import Observation
import OrchCore

/// The state of the fleet for the UI.
///
/// Guarantees:
/// - A batch of one daemon never changes an agent of another daemon.
/// - A change of one agent invalidates only the views that read this agent. `agents` and `layout` change only
///   when an agent appears, goes, or moves in the sort order.
/// - The data of a daemon stays when its link drops. `DaemonModel.link` then says that the data is old.
/// - Data of a daemon is untrusted. An entity that does not decode is not shown, and nothing traps.
@Observable
public final class FleetStore {
    var recentChanges: [RecentChange] = []
    /// Each daemon link, in the order in which the links were added.
    public private(set) var daemons: [DaemonModel] = []
    /// Each agent of the fleet, in the order of arrival. Use `layout` for the display order.
    public private(set) var agents: [AgentModel] = []
    /// The sections, the counts and the groups.
    /// A view of the window frame reads `counts`, `harnesses`, `firstKey` or `visibleCount` instead.
    /// Reason: `layout` changes with each move and each filter key. A root view that reads it lays out the whole
    /// window again each time: about 24 ms of each apply with 200 agents.
    public private(set) var layout = FleetLayout()
    /// The counts of `layout`. It changes only when a count changes.
    public private(set) var counts = FleetCounts()
    /// The harnesses of `layout`, for the harness filter. It changes only when the list changes.
    public private(set) var harnesses: [String] = []
    /// The first agent of the display order, or `nil`. It changes only when the first agent changes.
    public private(set) var firstKey: AgentKey?
    /// The count of agents that the filter shows. It changes only when the count changes.
    public private(set) var visibleCount = 0
    /// The count of device groups of `layout`. It changes only when the count changes.
    public private(set) var deviceGroupCount = 0
    /// What the user chose to see. Change it with `updateFilter`.
    /// A view reads one part (`scope`, `stateFilter`, `harnessFilter`, `filterText` or `isNarrowed`), not this value.
    /// Reason: each part is its own observed property, so a new filter text runs only the views that show the text.
    public var filter: FleetFilter {
        FleetFilter(scope: scopeValue, state: stateFilter, harness: harnessFilter, text: filterTextValue)
    }
    private var scopeValue = FleetFilter.Scope.all
    /// The state filter of the count strip, or `nil`.
    public private(set) var stateFilter: AgentState?
    /// The harness filter, or `nil`.
    public private(set) var harnessFilter: String?
    private var filterTextValue = ""
    /// `true` when a state, a harness or a text narrows the fleet. It changes only when the value changes.
    public private(set) var isNarrowed = false
    /// The key of the selected agent. A change sets `AgentModel.isSelected` on the old and the new agent.
    public var selection: AgentKey? {
        didSet {
            guard selection != oldValue else { return }
            if let oldValue { agentIndex[oldValue]?.isSelected = false }
            if let selection { agentIndex[selection]?.isSelected = true }
        }
    }
    /// Cards or table.
    public var viewMode: FleetViewMode = .cards
    /// `true` when the inspector shows.
    public var isInspectorPresented = false
    /// `true` when the user hid the sidebar. A narrow window also collapses it, with no change of this value.
    public var isSidebarHidden = false
    /// The tab of the inspector. The palette and the Progress tab change it.
    public var inspectorTab = InspectorTab.progress
    /// `true` while the command palette shows (`Cmd+K`).
    public var isPalettePresented = false
    /// `true` when the section "Idle Today" shows its rows.
    public var isIdleExpanded = false
    /// `true` when the section "Dormant" shows its rows.
    public var isDormantExpanded = false
    /// The count of requests to move the keyboard focus to the filter field. The window watches it.
    public private(set) var filterFocusRequests = 0
    /// The clock of each age text.
    public let clock: FleetClock
    /// The pacer of the link updates: one `applyFrame` for each display frame.
    @ObservationIgnored public let frames = FleetFrameDriver()
    /// The source of timeline streams. The link layer sets it. With no source, the timeline stays empty.
    @ObservationIgnored public var timelineSource: (any TimelineSource)?
    /// Asks each link to dial now. The link layer sets it.
    @ObservationIgnored public var retryHandler: (() -> Void)?
    /// The commands and the streams of the fleet. The session sets it. With `nil`, the inspector shows no terminal
    /// and no diff, and each action button stays off. Weak: the session owns the actions, and the actions read the store.
    @ObservationIgnored public weak var actions: FleetActions?
    /// The work that waits until the first fleet frame is on screen.
    @ObservationIgnored public let launch = FleetLaunchGate()

    /// The count of card columns that the card mode shows now. The view sets it. The arrow keys read it.
    @ObservationIgnored public var gridColumns = 1

    @ObservationIgnored private var daemonIndex: [DaemonID: DaemonModel] = [:]
    @ObservationIgnored private var agentIndex: [AgentKey: AgentModel] = [:]
    @ObservationIgnored private var entities: [DaemonID: LinkEntities] = [:]
    @ObservationIgnored private var layoutMinute: Int64
    /// The largest change of a summary since the last layout. `apply` and `applyFrame` reset it.
    @ObservationIgnored private var pendingLayout = SummaryChange.none
    /// `true` after the launch mark of the first agents.
    @ObservationIgnored private var hasMarkedFirstAgents = false
    /// The sum of the context tokens of "Dormant". The 1 s tick sets it, so a token change of one
    /// dormant agent never builds the layout again.
    public private(set) var dormantContextTokens: Int64 = 0

    /// The entities of one link, by their `id` in that daemon.
    private struct LinkEntities {
        var agents: [String: AgentModel] = [:]
        var worktrees: [String: (record: WorktreeRecord, digest: WorktreeDigest)] = [:]
        var attention: [String: AttentionRecord] = [:]
        /// The `id` of the `machine` entity that the link shows.
        var machineEntityID: String?
        /// The entities of a duplicate link, as it receives them. The store shows none of them.
        /// When the first link goes away, the duplicate becomes the primary link and shows them (review finding REL-04).
        var held: [EntityKey: PreparedEntity] = [:]
    }

    /// Creates an empty store.
    public init(clock: FleetClock) {
        self.clock = clock
        self.layoutMinute = clock.nowMs / 60_000
        frames.store = self
        launch.isSettled = { [weak self] in
            guard let self else { return true }
            // A live status can arrive before the replica (2 streams), so a live link counts once its machine record is here.
            return self.layout.counts.total > 0
                || self.daemons.contains { $0.link.isNoService || ($0.link.isLive && $0.machine != nil) }
        }
    }

    // MARK: - Links

    /// Adds a daemon link. A second call with the same `id` returns the model that exists.
    /// - Parameter port: the TCP port of a remote link, or `nil` for the unix socket of this Mac.
    @discardableResult
    public func addDaemon(id: DaemonID, endpoint: String, fallbackName: String, port: Int? = nil) -> DaemonModel {
        if let existing = daemonIndex[id] { return existing }
        let model = DaemonModel(id: id, endpoint: endpoint, fallbackName: fallbackName, port: port)
        daemonIndex[id] = model
        entities[id] = LinkEntities()
        daemons.append(model)
        return model
    }

    /// Removes a daemon link and each agent of it. A duplicate of the link becomes the primary link.
    public func removeDaemon(id: DaemonID) {
        guard daemonIndex.removeValue(forKey: id) != nil else { return }
        if case .device(id) = filter.scope { updateFilter { $0.scope = .all } }
        let gone = entities.removeValue(forKey: id)?.agents.values.map(\.key) ?? []
        daemons.removeAll { $0.id == id }
        removeAgents(Set(gone))
        promoteDuplicates(of: id)
        rebuildLayoutIfNeeded()
    }

    /// The model of a link, or `nil`.
    public func daemon(_ id: DaemonID) -> DaemonModel? {
        daemonIndex[id]
    }

    /// The agent with this key, or `nil`.
    public func agent(_ key: AgentKey) -> AgentModel? {
        agentIndex[key]
    }

    /// The selected agent, or `nil`.
    public var selectedAgent: AgentModel? {
        selection.flatMap { agentIndex[$0] }
    }

    /// The count of links in the state `live`.
    public var liveDaemonCount: Int {
        daemons.reduce(0) { $0 + ($1.link.isLive ? 1 : 0) }
    }

    /// The links that show a device: each link that is not a duplicate, in the order of the device list.
    /// This Mac comes first, then the other devices by name.
    public var devices: [DaemonModel] {
        daemons.filter { $0.duplicateOf == nil }.sorted { lhs, rhs in
            if lhs.isRemote != rhs.isRemote { return !lhs.isRemote }
            return (lhs.name, lhs.id.rawValue) < (rhs.name, rhs.id.rawValue)
        }
    }

    /// The devices that count as part of the fleet: this Mac, and each remote device that runs a daemon for this app
    /// or did so in this run. A peer with no daemon (a phone, say) is in `devices` but not here.
    public var fleetDevices: [DaemonModel] {
        devices.filter { !$0.isRemote || !$0.link.isNoService || $0.wasLive }
    }

    /// The hosts of the settings that get a link (`host:port`). Change them with `setManualHosts`.
    public internal(set) var manualHosts: [ManualHost] = []
    /// Saves the manual hosts and makes their links. The session sets it.
    @ObservationIgnored public var manualHostsHandler: (([ManualHost]) -> Void)?

    /// Sets the manual hosts. A host occurs one time at most. The list has `FleetPreferences.maxManualHosts` entries at most.
    public func setManualHosts(_ hosts: [ManualHost]) {
        var seen = Set<ManualHost>()
        let unique = Array(hosts.filter { seen.insert($0).inserted }.prefix(FleetPreferences.maxManualHosts))
        guard unique != manualHosts else { return }
        manualHosts = unique
        manualHostsHandler?(unique)
    }

    /// Notes of the discovery for the UI, for example "Tailscale does not run on this Mac". The session sets it.
    public var discoveryNote: String?

    // MARK: - Input of the links

    /// Applies one batch of one link. An unknown link `id` changes nothing.
    /// It decodes and cleans the batch on the main actor. The link path uses `applyFrame` with batches that
    /// the link task prepared, so this cost stays off the main actor there.
    public func apply(_ batch: DaemonBatch, from id: DaemonID) {
        applyFrame([(id, PreparedBatch(batch))])
    }

    /// Applies the prepared batches of one display frame, in order, then builds the layout at most one time.
    /// An unknown link `id` changes nothing.
    public func applyFrame(_ batches: [(id: DaemonID, batch: PreparedBatch)]) {
        let interval = FleetSignposts.signposter.beginInterval("store.apply")
        for (id, batch) in batches {
            guard let daemon = daemonIndex[id] else { continue }
            if let status = batch.status { apply(status, to: daemon) }
            if let content = batch.content { replace(with: content, on: daemon) }
            apply(batch.changes, to: daemon)
        }
        FleetSignposts.signposter.endInterval("store.apply", interval)
        rebuildLayoutIfNeeded()
        if !hasMarkedFirstAgents, !agents.isEmpty {
            hasMarkedFirstAgents = true
            FleetTrace.mark("store.firstAgents")
        }
    }

    private func apply(_ status: LinkStatus, to daemon: DaemonModel) {
        if let info = status.daemon {
            if info.machineID != daemon.machineID { adoptMachine(info.machineID, for: daemon) }
            if daemon.daemonVersion != info.version { daemon.daemonVersion = info.version }
        }
        if status.state == .live { daemon.wasLive = true }
        if daemon.lastEnd != status.lastEnd { daemon.lastEnd = status.lastEnd }
        let link = FleetLinkState(status: status, wasLive: daemon.wasLive)
        guard link != daemon.link else { return }
        defer { refreshAgents(of: daemon) }
        if link.isLive {
            daemon.dataAsOfMs = nil
        } else if daemon.link.isLive {
            // The data was current at the last frame. In `stale`, that frame is `staleAfter` before `since`.
            let silence = status.lastFrameAt.map { max(0, status.since - $0) } ?? 0
            daemon.dataAsOfMs = clock.nowMs - silence
        }
        daemon.link = link
    }

    /// The machine `id` of a link is known now, or it changed.
    private func adoptMachine(_ machineID: String, for daemon: DaemonModel) {
        let owner = daemons.first { $0 !== daemon && $0.duplicateOf == nil && $0.machineID == machineID }
        daemon.machineID = machineID
        daemon.duplicateOf = owner?.id
        entities[daemon.id]?.held = [:]
        // The links that were duplicates of this link reach another machine now.
        promoteDuplicates(of: daemon.id)
        // Each key of this link holds the old machine `id`. Build the models again with the new one.
        guard var link = entities[daemon.id], !link.agents.isEmpty else { return }
        let old = link.agents
        removeAgents(Set(old.values.map(\.key)))
        link.agents = [:]
        entities[daemon.id] = link
        guard owner == nil else { return }
        for (id, model) in old.sorted(by: { $0.key < $1.key }) {
            insertAgent(id: id, record: model.record, digest: model.digest, rev: model.rev, daemon: daemon)
        }
        assignAttention(daemon)
    }

    /// The first duplicate of the link `id` becomes the primary link and shows the entities that it holds.
    /// Each other duplicate becomes a duplicate of the new primary link.
    private func promoteDuplicates(of id: DaemonID) {
        let duplicates = daemons.filter { $0.duplicateOf == id }
        guard let primary = duplicates.first else { return }
        primary.duplicateOf = nil
        for other in duplicates.dropFirst() { other.duplicateOf = primary.id }
        let held = entities[primary.id]?.held ?? [:]
        entities[primary.id]?.held = [:]
        replace(with: held.values.sorted { ($0.key.kind, $0.key.id) < ($1.key.kind, $1.key.id) }, on: primary)
        rebuildLayoutIfNeeded()
    }

    /// Makes the entities of a link equal to `content`: each entity that it does not hold goes, each other one is put.
    private func replace(with content: [PreparedEntity], on daemon: DaemonModel) {
        guard let link = entities[daemon.id] else { return }
        if daemon.duplicateOf != nil {
            entities[daemon.id]?.held = Dictionary(content.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
            return
        }
        let present = Set(content.map(\.key))
        var gone: [EntityKey] = []
        gone += link.agents.keys.map { EntityKey(kind: EntityKind.agent, id: $0) }
        gone += link.worktrees.keys.map { EntityKey(kind: EntityKind.worktree, id: $0) }
        gone += link.attention.keys.map { EntityKey(kind: EntityKind.attention, id: $0) }
        if let machine = link.machineEntityID { gone.append(EntityKey(kind: EntityKind.machine, id: machine)) }
        let removals = gone.filter { !present.contains($0) }.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) }
        apply(removals.map(PreparedChange.removed) + content.map(PreparedChange.put), to: daemon)
    }

    private func apply(_ changes: [PreparedChange], to daemon: DaemonModel) {
        // A second link to the same machine shows nothing: the first link already shows each agent of it.
        // It holds the entities, so it can become the primary link.
        guard daemon.duplicateOf == nil else {
            for change in changes {
                switch change {
                case .put(let entity): entities[daemon.id]?.held[entity.key] = entity
                case .removed(let key): entities[daemon.id]?.held[key] = nil
                }
            }
            return
        }
        var touchedAttention = false
        for change in changes {
            switch change {
            case .put(let entity):
                put(entity, daemon: daemon, touchedAttention: &touchedAttention)
            case .removed(let key):
                remove(key, daemon: daemon, touchedAttention: &touchedAttention)
            }
        }
        if touchedAttention { assignAttention(daemon) }
    }

    private func put(_ entity: PreparedEntity, daemon: DaemonModel, touchedAttention: inout Bool) {
        switch entity {
        case .agent(let id, let rev, let record, let digest):
            if let model = entities[daemon.id]?.agents[id] {
                noteTransition(model, to: record.state)
                let worktreeChanged = model.record.worktree != record.worktree
                let changed = model.set(record: record, digest: digest)
                if model.rev != rev { model.rev = rev }
                if worktreeChanged { assignWorktree(model, daemon: daemon) }
                if changed || worktreeChanged { markRefresh(model) }
            } else {
                insertAgent(id: id, record: record, digest: digest, rev: rev, daemon: daemon)
                touchedAttention = true
            }
        case .worktree(let id, let record, let digest):
            entities[daemon.id]?.worktrees[id] = (record, digest)
            for model in agentModels(of: daemon) where model.record.worktree == id && model.worktree != record {
                model.set(worktree: record, place: digest)
                markRefresh(model)
            }
        case .machine(let id, let record):
            // A daemon publishes its own machine entity. The entity with the machine `id` of `welcome` wins.
            // With no such entity, the first machine entity names the device.
            let shown = entities[daemon.id]?.machineEntityID
            guard daemon.machineID == id || shown == nil || shown == id else { return }
            entities[daemon.id]?.machineEntityID = id
            if daemon.machine != record {
                daemon.set(machine: record)
                refreshAgents(of: daemon)
            }
        case .attention(let id, let record):
            entities[daemon.id]?.attention[id] = record
            touchedAttention = true
        case .undecodable(let key):
            // A field with a wrong type: the app cannot trust the rest. It does not show the entity.
            daemon.undecodableCount += 1
            if key.kind != EntityKind.machine { remove(key, daemon: daemon, touchedAttention: &touchedAttention) }
        case .other:
            // A later daemon can publish a new entity kind. This build does not show it.
            break
        }
    }

    private func remove(_ key: EntityKey, daemon: DaemonModel, touchedAttention: inout Bool) {
        switch key.kind {
        case EntityKind.agent:
            if let model = entities[daemon.id]?.agents.removeValue(forKey: key.id) {
                removeAgents([model.key])
            }
        case EntityKind.worktree:
            guard entities[daemon.id]?.worktrees.removeValue(forKey: key.id) != nil else { return }
            for model in agentModels(of: daemon) where model.record.worktree == key.id && model.worktree != nil {
                model.set(worktree: nil, place: nil)
                markRefresh(model)
            }
        case EntityKind.machine:
            guard entities[daemon.id]?.machineEntityID == key.id else { return }
            entities[daemon.id]?.machineEntityID = nil
            if daemon.machine != nil {
                daemon.set(machine: nil)
                refreshAgents(of: daemon)
            }
        case EntityKind.attention:
            if entities[daemon.id]?.attention.removeValue(forKey: key.id) != nil { touchedAttention = true }
        default:
            break
        }
    }

    private func agentModels(of daemon: DaemonModel) -> [AgentModel] {
        entities[daemon.id].map { Array($0.agents.values) } ?? []
    }

    private func insertAgent(id: String, record: AgentRecord, digest: AgentDigest, rev: UInt64, daemon: DaemonModel) {
        // Before the first `welcome` no entity can arrive. The fallback keeps the key unique in each case.
        let machine = daemon.machineID ?? "link:\(daemon.id.rawValue)"
        let key = AgentKey(machine: machine, id: id)
        guard agentIndex[key] == nil else { return }
        let model = AgentModel(key: key, daemon: daemon, record: record, digest: digest, rev: rev)
        model.isSelected = key == selection
        entities[daemon.id]?.agents[id] = model
        agentIndex[key] = model
        assignWorktree(model, daemon: daemon)
        model.refresh()
        agents.append(model)
        pendingLayout = .layout
    }

    private func removeAgents(_ keys: Set<AgentKey>) {
        guard !keys.isEmpty else { return }
        for key in keys { agentIndex.removeValue(forKey: key) }
        agents.removeAll { keys.contains($0.key) }
        pendingLayout = .layout
        if let selection, keys.contains(selection) { self.selection = nil }
    }

    private func assignWorktree(_ model: AgentModel, daemon: DaemonModel) {
        let entry = model.record.worktree.flatMap { entities[daemon.id]?.worktrees[$0] }
        model.set(worktree: entry?.record, place: entry?.digest)
    }

    /// Builds the card and the summary of an agent again, and notes how the layout changed.
    private func markRefresh(_ model: AgentModel) {
        pendingLayout = max(pendingLayout, model.refresh())
    }

    /// Builds the card and the summary of each agent of a device again: its name or its link state changed.
    private func refreshAgents(of daemon: DaemonModel) {
        for model in agentModels(of: daemon) { markRefresh(model) }
    }

    private func assignAttention(_ daemon: DaemonModel) {
        guard let link = entities[daemon.id] else { return }
        var byAgent: [String: [AttentionItem]] = [:]
        for (id, record) in link.attention {
            byAgent[record.agent, default: []].append(AttentionItem(id: id, record: record))
        }
        for (id, model) in link.agents {
            let items = (byAgent[id] ?? []).sorted { $0.id < $1.id }
            if model.attention != items {
                model.attention = items
                markRefresh(model)
            }
        }
    }

    // MARK: - Filter and layout

    /// Changes the filter and builds the layout again.
    public func updateFilter(_ change: (inout FleetFilter) -> Void) {
        let current = filter
        var next = current
        change(&next)
        guard next != current else { return }
        // Each part changes only when its value changes, so its readers run only then.
        if next.scope != current.scope { scopeValue = next.scope }
        if next.state != current.state { stateFilter = next.state }
        if next.harness != current.harness { harnessFilter = next.harness }
        if next.text != current.text { filterTextValue = next.text }
        if next.isNarrowed != isNarrowed { isNarrowed = next.isNarrowed }
        pendingLayout = .layout
        rebuildLayoutIfNeeded()
        // The user changed the filter, so an agent that the filter hides loses the selection.
        // A state change of the agent does not clear it, so the inspector stays open while the user reads.
        if let selection, !layout.ordered.contains(selection) { self.selection = nil }
    }

    /// The text of the filter field, as a property for a binding.
    public var filterText: String {
        get { filterTextValue }
        set { updateFilter { $0.text = newValue } }
    }

    /// The scope of the sidebar, as a property for a binding.
    public var scope: FleetFilter.Scope {
        get { scopeValue }
        set { updateFilter { $0.scope = newValue } }
    }

    /// Sets the state filter of the count strip. A second call with the same state clears it.
    public func toggleStateFilter(_ state: AgentState) {
        if state == .unknown, stateFilter != .unknown { isDormantExpanded = true }
        updateFilter { $0.state = $0.state == state ? nil : state }
    }

    /// Clears the state, the harness and the text of the filter. The scope stays.
    public func clearNarrowing() {
        updateFilter {
            $0.state = nil
            $0.harness = nil
            $0.text = ""
        }
    }

    /// Sets the clock. The layout is built again one time for each minute, because an idle agent
    /// with no substate moves to "Dormant" by its age.
    public func tick(nowMs: Int64) {
        clock.set(nowMs: nowMs)
        let minute = nowMs / 60_000
        if minute != layoutMinute {
            layoutMinute = minute
            pendingLayout = .layout
            rebuildLayoutIfNeeded()
        }
        updateDormantTokens()
    }

    /// Copies each part of `layout` that a window view reads. A part is set only when its value changes.
    private func updateLayoutParts() {
        if counts != layout.counts { counts = layout.counts }
        if harnesses != layout.harnesses { harnesses = layout.harnesses }
        let first = layout.ordered.first
        if firstKey != first { firstKey = first }
        if visibleCount != layout.visibleCount { visibleCount = layout.visibleCount }
        if deviceGroupCount != layout.devices.count { deviceGroupCount = layout.devices.count }
    }

    private func updateDormantTokens() {
        let sum = layout.dormant.reduce(Int64(0)) { $0 &+ max(0, agentIndex[$1]?.summary.contextTokens ?? 0) }
        if sum != dormantContextTokens { dormantContextTokens = sum }
    }

    /// Asks the window to move the keyboard focus to the filter field.
    public func focusFilter() {
        filterFocusRequests += 1
    }

    /// Asks each link to dial now. It does nothing when no link layer is connected.
    public func retryNow() {
        retryHandler?()
    }

    /// Builds the layout when an order field changed, or a text changed while a text filter is set.
    private func rebuildLayoutIfNeeded() {
        let change = pendingLayout
        pendingLayout = .none
        let textMatters = !filterTextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard change == .layout || (change == .text && textMatters) else { return }
        let interval = FleetSignposts.signposter.beginInterval("layout.rebuild")
        let next = FleetLayout.make(agents.map(\.summary), filter: filter, nowMs: clock.nowMs)
        FleetSignposts.signposter.endInterval("layout.rebuild", interval)
        // An equal layout is not assigned, so a view that reads the layout stays valid.
        if next != layout {
            layout = next
            updateLayoutParts()
            updateDormantTokens()
        }
    }

    // MARK: - Selection

    /// The agents that the content shows, in display order. A collapsed section gives no agent,
    /// so the selection never moves to a row that the user cannot see.
    public var navigableKeys: [AgentKey] {
        var keys = layout.needsAttention + layout.active
        if viewMode == .table || isIdleExpanded { keys += layout.idleToday }
        if viewMode == .table || isDormantExpanded { keys += layout.dormant }
        return keys
    }

    /// Moves the selection one step in a direction, as the arrow keys do. In the card mode, up and down move
    /// by one row of cards. With no selection, a move selects the first agent or the last one.
    public func move(_ direction: MoveDirection) {
        let cardColumns = viewMode == .cards ? max(1, gridColumns) : 1
        var blocks = [
            FleetNavigation.Block(keys: layout.needsAttention, columns: cardColumns),
            FleetNavigation.Block(keys: layout.active, columns: cardColumns),
        ]
        if viewMode == .table || isIdleExpanded { blocks.append(FleetNavigation.Block(keys: layout.idleToday, columns: 1)) }
        if viewMode == .table || isDormantExpanded { blocks.append(FleetNavigation.Block(keys: layout.dormant, columns: 1)) }
        let next = FleetNavigation.move(from: selection, direction, in: blocks)
        if next != selection { selection = next }
    }

    /// Selects the next agent of Needs Attention after the selection, and wraps to the first one.
    public func selectNextAttention() {
        let keys = layout.needsAttention
        guard !keys.isEmpty else { return }
        let next = selection.flatMap { keys.firstIndex(of: $0) }.map { keys[($0 + 1) % keys.count] } ?? keys[0]
        if next != selection { selection = next }
    }

    /// Opens the inspector for the selected agent. With no selection it selects the first agent.
    public func openInspector() {
        if selectedAgent == nil { selection = navigableKeys.first }
        if selection != nil, !isInspectorPresented { isInspectorPresented = true }
    }
}

/// A source of timeline streams. The link layer implements it. A fixture can implement it with fixed lines.
public protocol TimelineSource: AnyObject {
    /// Starts the timeline stream of one agent. The lines go into `feed`.
    /// - Returns: a token. The stream runs until `closeTimeline` gets the token.
    func openTimeline(for key: AgentKey, into feed: TimelineFeed) -> TimelineToken
    /// Stops a stream.
    func closeTimeline(_ token: TimelineToken)
}

/// The name of one open timeline stream.
public nonisolated struct TimelineToken: Hashable, Sendable {
    /// The number of the token. It is unique in one source.
    public let rawValue: UInt64

    /// Creates a token.
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}
