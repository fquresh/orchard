import SwiftUI

struct BriefingView: View {
    let store: FleetStore
    @State private var window = BriefingWindow.sinceAway
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let briefing = CatchUpBriefing.build(store: store, window: window)
        VStack(alignment: .leading, spacing: Tokens.Space.s4) {
            Picker("Time range", selection: $window) {
                ForEach(BriefingWindow.allCases, id: \.self) { range in
                    Text(range.rawValue).tag(range)
                }
            }.labelsHidden().pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: Tokens.Space.s1) {
                Text("\(briefing.liveSessionCount) sessions · \(briefing.liveDeviceCount) machines · \(briefing.projectCount) projects")
                    .font(Typeface.counter)
                if let since = briefing.sinceMs {
                    let date = Date(timeIntervalSince1970: Double(since) / 1_000)
                    Text("Since \(date, style: .time)")
                        .font(Typeface.subDigits).foregroundStyle(Tokens.Palette.textSecondary.color)
                }
            }
            if briefing.recentEvents.isEmpty {
                Text("No changes in this time range")
                    .font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color)
            } else if briefing.finished.isEmpty && briefing.needsYou.isEmpty
                        && briefing.stillWorking.isEmpty && briefing.watch.isEmpty {
                Text("See Changes for past activity.").font(Typeface.callout)
            }
            section("Needs you", briefing.needsYou)
            section("Finished", briefing.finished)
            section("Still working", briefing.stillWorking)
            section("Watch", briefing.watch)
            if !briefing.offlineDevices.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: Tokens.Space.row) {
                    Text("Offline machines").font(Typeface.headline)
                    ForEach(briefing.offlineDevices, id: \.id) { device in
                        HStack(spacing: Tokens.Space.s3) {
                            Text(device.name).lineLimit(1)
                            Spacer()
                            if let age = Format.age(sinceMs: device.dataAsOfMs, nowMs: store.clock.nowMs) {
                                Text("Last update \(age) ago")
                            } else {
                                Text("No updates yet")
                            }
                        }.font(Typeface.calloutDigits)
                    }
                }.foregroundStyle(Tokens.Palette.textSecondary.color)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { store.dismissBriefingBadge() }
    }

    @ViewBuilder private func section(_ title: String, _ items: [BriefingItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Space.row) {
                Text(title).font(Typeface.headline)
                ForEach(items) { item in
                    Button {
                        guard let key = item.agentKey, let agent = store.agent(key), agent.daemon.link.isLive else { return }
                        store.showMachine(agent.daemon.id)
                        store.isDormantExpanded = true
                        store.isIdleExpanded = true
                        store.selection = key
                        store.openInspector()
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: Tokens.Space.s1) {
                            HStack(spacing: Tokens.Space.s3) {
                                Text(item.title).font(Typeface.headline).lineLimit(1)
                                Spacer()
                                if let age = item.ageMs {
                                    Text(Format.age(milliseconds: age)).font(Typeface.subDigits)
                                        .foregroundStyle(Tokens.Palette.textSecondary.color)
                                }
                            }
                            Text(item.detail).font(Typeface.callout).lineLimit(2)
                                .foregroundStyle(ColorToken.status(item.badgeTone).color)
                            Text("\(item.deviceName) · \(item.provider)").font(Typeface.sub).lineLimit(1)
                                .foregroundStyle(Tokens.Palette.textSecondary.color)
                        }
                        .padding(Tokens.Space.s3)
                        .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.input))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}
