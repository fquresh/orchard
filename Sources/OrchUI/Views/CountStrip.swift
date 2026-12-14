// The count strip: the 5 counters that answer "does an agent need me?" in one look.
// It stays at the top of the fleet content and does not scroll.
import OrchCore
import SwiftUI

/// The count strip of the fleet. A click on a counter filters the fleet to its state. A second click clears the filter.
struct CountStrip: View {
    let store: FleetStore

    /// The counters, in rank order: need me, failed, look wrong, work, wait for review.
    static let counters: [(state: AgentState, title: String)] = [
        (.needsInput, "Need you"), (.failed, "Failed"), (.suspect, "Suspect"), (.working, "Working"), (.ready, "Ready"),
    ]

    /// Rule L1: below this content width the counters drop their labels.
    nonisolated static let labelWidth: CGFloat = 620

    @State private var showsLabels = true

    var body: some View {
        let _ = FleetTrace.body("CountStrip")
        @Bindable var store = store
        let counts = store.counts
        let devices = store.fleetDevices
        HStack(spacing: Tokens.Space.s3) {
            ForEach(CountStrip.counters, id: \.title) { counter in
                CountButton(
                    state: counter.state, title: counter.title, count: counts.count(of: counter.state),
                    isOn: store.stateFilter == counter.state, showsLabel: showsLabels,
                    note: counter.state == .working ? CountStrip.staleNote(counts) : nil
                ) {
                    store.toggleStateFilter(counter.state)
                }
            }
            Spacer(minLength: Tokens.Space.s4)
            if store.isNarrowed {
                // The count gives way first in a narrow column: it truncates, and the button stays whole.
                Text("\(store.visibleCount) of \(counts.total) agents")
                    .font(Typeface.subDigits)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .lineLimit(1)
                    .layoutPriority(-1)
                Button("Clear Filter") { store.clearNarrowing() }
                    .buttonStyle(.link)
                    .font(Typeface.sub)
            }
            if counts.unknown > 0 || store.stateFilter == .unknown {
                CountButton(
                    state: .unknown, title: "Unknown", count: counts.unknown,
                    isOn: store.stateFilter == .unknown, showsLabel: showsLabels && !store.isNarrowed,
                    note: "No reliable state reported. Includes unfamiliar provider states."
                ) {
                    store.toggleStateFilter(.unknown)
                }
            } else if counts.attention == 0, counts.total > 0, counts.stale == 0,
                      devices.allSatisfy({ $0.link.isLive }) {
                Label("No alerts", systemImage: "checkmark.circle")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
                    .labelStyle(showsLabels ? AnyLabelStyle(.titleAndIcon) : AnyLabelStyle(.iconOnly))
                    .help("No current alerts from connected devices")
                    .lineLimit(1)
                    .fixedSize()
            }
            Button { store.isMachinesPresented.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "desktopcomputer")
                    if store.hasUnreadBriefing {
                        Circle().fill(Tokens.Palette.accentSelection.color)
                            .frame(width: Tokens.Space.row, height: Tokens.Space.row)
                    }
                    if showsLabels && !store.isNarrowed { DevicesOnline(store: store) }
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Machines and catch-up")
            .accessibilityValue(store.hasUnreadBriefing ? "Unread briefing" : "")
            .help("Machines & Catch-Up (⇧⌘M)")
            .popover(isPresented: $store.isMachinesPresented, arrowEdge: .bottom) { MachinesView(store: store) }
        }
        .padding(.horizontal, Tokens.Space.s5)
        // The frame takes the width of the column, not the width of the counters. Reason: with labels the counters
        // need 637 pt; a strip that measured itself never saw a narrower column, so the labels never dropped.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Tokens.Size.countStripHeight,
               maxHeight: Tokens.Size.countStripHeight, alignment: .leading)
        .background(Tokens.Palette.bgWindow.color)
        .onGeometryChange(for: Bool.self) { $0.size.width >= CountStrip.labelWidth } action: { showsLabels = $0 }
    }
}

extension CountStrip {
    /// The note of the Working counter when a device is not live: its working agents are not in the count.
    static func staleNote(_ counts: FleetCounts) -> String? {
        guard counts.staleWorking > 0 else { return nil }
        let agents = counts.staleWorking == 1 ? "1 agent" : "\(counts.staleWorking) agents"
        return "Not counted: \(agents) of a device whose link is not live. The app cannot know if they still work."
    }
}

/// One counter of the count strip.
struct CountButton: View {
    let state: AgentState
    let title: String
    let count: Int
    let isOn: Bool
    /// Rule L1: `false` in a narrow window. The glyph and the number stay.
    var showsLabel = true
    /// A note on what the count leaves out, for the help text and VoiceOver.
    var note: String?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The time of the last change of the count, on the uptime clock.
    @State private var lastChange: TimeInterval = -.infinity
    /// The count of the last update. The body compares it with `count` to see a change.
    @State private var shownCount: Int?
    /// `true` while a count animation runs.
    @State private var isAnimating = false

    /// The shortest time between 2 count animations. Reason: under a burst the counts change many times
    /// each second, and each animation draws the window at 120 Hz. A burst then changes the count at once.
    static let animationGap: TimeInterval = 1
    /// The time that the transition stays on after a change. Reason: the animation of `Motion.count`, and
    /// 2 frames at 60 Hz so that its last frame draws.
    static let transitionHold: TimeInterval = Motion.count + 2.0 / 60.0

    /// `true` while a change of the count animates: no Reduce Motion, and no change in the last second.
    ///
    /// The transition and the animation are on only near a change, so a calm count is plain text.
    /// The body reads it with the new count, before `onChange` notes this change.
    private var animates: Bool {
        guard !reduceMotion else { return false }
        if isAnimating { return true }
        guard let shownCount, shownCount != count else { return false }
        return ProcessInfo.processInfo.systemUptime - lastChange >= CountButton.animationGap
    }

    /// The number. On a change the new number rolls in: from below on an increase, from above on a decrease.
    ///
    /// on the CPU: about 70 ms of CPU and 35 MB of footprint for each change.
    /// A push of the whole number gives the same roll with offset and opacity only, which the GPU draws.
    private var number: some View {
        let rises = (shownCount ?? count) <= count
        return ZStack {
            Text("\(count)")
                .font(Typeface.counter)
                .foregroundStyle(count > 0 ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color)
                .id(count)
                .transition(animates ? .push(from: rises ? .bottom : .top) : .identity)
        }
        .clipped()
        .animation(animates ? .easeOut(duration: Motion.count) : nil, value: count)
    }

    var body: some View {
        let _ = FleetTrace.body("CountButton")
        Button(action: action) {
            HStack(spacing: Tokens.Space.s2) {
                Image(systemName: StateStyle(state).symbol)
                    .font(.system(size: Tokens.TypeSize.sub, weight: .semibold))
                    // A counter at zero is calm: its glyph has no status color.
                    .foregroundStyle(count > 0 ? StateStyle(state).color.color : Tokens.Palette.textTertiary.color)
                    .frame(width: Tokens.Size.glyphRow, height: Tokens.Size.glyphRow)
                number
                if showsLabel {
                    Text(title)
                        .font(Typeface.sub)
                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                }
            }
            .lineLimit(1)
            .fixedSize()
            // Without labels the counters sit closer, so 5 of them fit the narrowest content column.
            .padding(.horizontal, showsLabel ? Tokens.Space.s3 : Tokens.Space.s2)
            .frame(height: Tokens.Size.clickTarget)
            .background(isOn ? Tokens.Palette.bgHover.color : Color.clear, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip))
            .overlay {
                if isOn {
                    RoundedRectangle(cornerRadius: Tokens.Radius.chip)
                        .strokeBorder(Tokens.Palette.borderStrong.color, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(count) \(count == 1 ? "agent" : "agents")\(note.map { ". \($0)" } ?? "")")
        .accessibilityValue(isOn ? "filter on" : "filter off")
        .accessibilityHint(isOn ? "Shows each state again" : "Shows only the agents in this state")
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .help((isOn ? "Show each state again" : "Show only: \(title)") + (note.map { "\n\($0)" } ?? ""))
        .onAppear { shownCount = count }
        .onChange(of: count) { _, new in
            let now = ProcessInfo.processInfo.systemUptime
            let animated = !reduceMotion && now - lastChange >= CountButton.animationGap
            lastChange = now
            shownCount = new
            guard animated else { return }
            isAnimating = true
            DispatchQueue.main.asyncAfter(deadline: .now() + CountButton.transitionHold) { isAnimating = false }
        }
    }
}

/// A label style that is one of 2 styles, chosen at run time.
struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView

    init<Style: LabelStyle>(_ style: Style) {
        make = { AnyView(Label($0).labelStyle(style)) }
    }

    func makeBody(configuration: Configuration) -> some View {
        make(configuration)
    }
}

/// "2 of 2 devices online" at the trailing edge of the count strip.
struct DevicesOnline: View {
    let store: FleetStore

    var body: some View {
        let _ = FleetTrace.body("DevicesOnline")
        let devices = store.fleetDevices
        let total = devices.count
        let live = devices.filter(\.link.isLive).count
        HStack(spacing: Tokens.Space.s2) {
            if live < total {
                Image(systemName: "wifi.slash")
                    .font(.system(size: Tokens.TypeSize.micro, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(DevicesOnline.text(live: live, total: total))
                .font(Typeface.subDigits)
                .lineLimit(1)
        }
        .foregroundStyle(live < total ? Tokens.Palette.statusNeeds.color : Tokens.Palette.textSecondary.color)
        // It truncates in a narrow column instead of pushing the strip past the column edge.
        .layoutPriority(-1)
        .help(DevicesOnline.text(live: live, total: total))
    }

    /// "1 of 2 devices online", "1 device online", "No device".
    static func text(live: Int, total: Int) -> String {
        guard total > 0 else { return "No device" }
        if total == 1 { return live == 1 ? "1 device online" : "0 of 1 device online" }
        return "\(live) of \(total) devices online"
    }
}
