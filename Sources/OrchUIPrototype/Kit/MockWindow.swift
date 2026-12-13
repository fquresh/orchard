// The proposed fleet window: toolbar, sidebar, count strip, sections and inspector.
// An off-screen picture draws no window chrome, so the toolbar and the sidebar glass are drawn here as flat stand-ins.
import OrchCore
import OrchUI
import SwiftUI

/// What one mockup of the window shows.
public struct MockWindowConfig {
    public var width: CGFloat
    public var height: CGFloat
    public var showsSidebar = true
    public var inspector: MockAgent?
    public var attention: [MockAgent] = MockFleet.attention
    public var active: [MockAgent] = MockFleet.active
    public var multiDevice = true
    public var selected: String?
    public var hovered: String?
    public var banner: String?
}

/// The column rule of adaptive columns of 300 to 420 pt, at most 6.
public enum GridRule {
    public static let gap: CGFloat = 12
    public static let maxColumns = 6

    /// The count of columns for a content width (the margins already removed).
    public static func columns(width: CGFloat) -> Int {
        max(1, min(maxColumns, Int((width + gap) / (ProtoTokens.cardMin + gap))))
    }
}

public struct MockWindow: View {
    let config: MockWindowConfig

    public init(config: MockWindowConfig) {
        self.config = config
    }

    static let sidebarWidth: CGFloat = 220
    static let inspectorWidth: CGFloat = 380
    static let toolbarHeight: CGFloat = 52

    public var body: some View {
        VStack(spacing: 0) {
            MockToolbar(config: config)
            Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(height: 1)
            HStack(spacing: 0) {
                if config.showsSidebar {
                    MockSidebar(multiDevice: config.multiDevice)
                        .frame(width: MockWindow.sidebarWidth)
                    Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(width: 1)
                }
                MockContent(config: config)
                if let agent = config.inspector {
                    Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(width: 1)
                    MockInspector(agent: agent).frame(width: MockWindow.inspectorWidth)
                }
            }
        }
        .frame(width: config.width, height: config.height)
        .background(Tokens.Palette.bgWindow.color)
    }
}

struct MockToolbar: View {
    let config: MockWindowConfig

    var body: some View {
        HStack(spacing: Tokens.Space.s4) {
            HStack(spacing: 8) {
                ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { hex in
                    Circle().fill(ColorToken("light", dark: UInt32(hex), light: UInt32(hex)).color).frame(width: 12, height: 12)
                }
            }
            .padding(.trailing, Tokens.Space.s3)
            if config.showsSidebar {
                Spacer().frame(width: MockWindow.sidebarWidth - 120)
            }
            ToolbarIcon(symbol: "sidebar.leading")
            VStack(alignment: .leading, spacing: 0) {
                Text("All Agents").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Tokens.Palette.textPrimary.color)
                Text("23 agents on 3 devices").font(.system(size: 11)).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            Spacer(minLength: Tokens.Space.s3)
            HStack(spacing: 0) {
                ToolbarIcon(symbol: "square.grid.2x2", isOn: true)
                ToolbarIcon(symbol: "list.bullet")
            }
            .background(Tokens.Palette.bgHover.color, in: Capsule())
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12))
                Text("Filter").font(.system(size: 13))
                Spacer(minLength: 0)
                Text("⌘K").font(.system(size: 11, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Tokens.Palette.bgWindow.color, in: RoundedRectangle(cornerRadius: 4))
            }
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .padding(.horizontal, 10)
            .frame(width: config.width < 1_000 ? 150 : 220, height: 30)
            .background(Tokens.Palette.bgHover.color, in: Capsule())
            ToolbarIcon(symbol: "sidebar.trailing", isOn: config.inspector != nil)
        }
        .padding(.horizontal, Tokens.Space.s5)
        .frame(height: MockWindow.toolbarHeight)
        .background(ProtoTokens.toolbar.color)
    }
}

struct ToolbarIcon: View {
    let symbol: String
    var isOn = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(isOn ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color)
            .frame(width: 32, height: 30)
            .background(isOn ? Tokens.Palette.borderStrong.color.opacity(0.6) : .clear, in: Capsule())
    }
}

struct MockSidebar: View {
    let multiDevice: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarItem(symbol: "tray.full", title: "Needs Attention", count: "4", glyph: .needsInput, isEmphasized: true)
            SidebarItem(symbol: "square.stack", title: "All Agents", count: "23", isSelected: true)
            SidebarHeader(title: "Repos")
            SidebarItem(symbol: "chevron.down", title: "shop-api", count: "9", glyph: .needsInput, isDisclosure: true)
            SidebarItem(symbol: "arrow.triangle.branch", title: "lane/auth-fixes", count: "1", glyph: .needsInput, indent: 1)
            SidebarItem(symbol: "arrow.triangle.branch", title: "lane/rate-limits", count: "1", indent: 1)
            SidebarItem(symbol: "arrow.triangle.branch", title: "lane/search-index", count: "1", glyph: .suspect, indent: 1)
            SidebarItem(symbol: "ellipsis", title: "4 more branches", count: "", indent: 1, isMuted: true)
            SidebarItem(symbol: "chevron.right", title: "web-app", count: "6", glyph: .failed, isDisclosure: true)
            SidebarItem(symbol: "chevron.right", title: "data-pipe", count: "2", isDisclosure: true)
            SidebarItem(symbol: "chevron.right", title: "infra-tools", count: "2", isDisclosure: true)
            SidebarItem(symbol: "chevron.right", title: "docs-site", count: "1", isDisclosure: true)
            SidebarItem(symbol: "folder", title: "No Repo", count: "3", isMuted: true)
            SidebarHeader(title: "Harnesses")
            SidebarItem(symbol: "chip", title: "Claude Code", count: "9", chip: .claudeCode)
            SidebarItem(symbol: "chip", title: "Codex", count: "5", chip: .codex)
            SidebarItem(symbol: "chip", title: "Hermes", count: "3", chip: .hermes)
            SidebarItem(symbol: "chip", title: "4 more", count: "6", chip: nil, isMuted: true)
            if multiDevice {
                SidebarHeader(title: "Devices")
                SidebarItem(symbol: "laptopcomputer", title: "laptop", count: "14")
                SidebarItem(symbol: "desktopcomputer", title: "worker", count: "7", glyph: .suspect)
                SidebarItem(symbol: "server.rack", title: "vps", count: "2")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, Tokens.Space.s3)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(ProtoTokens.sidebar.color)
    }
}

struct SidebarHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .padding(.leading, 8)
            .padding(.top, 12)
            .padding(.bottom, 2)
    }
}

struct SidebarItem: View {
    let symbol: String
    let title: String
    let count: String
    var glyph: AgentState?
    var isSelected = false
    var isEmphasized = false
    var isDisclosure = false
    var indent = 0
    var chip: HarnessSketch?
    var isMuted = false

    var body: some View {
        HStack(spacing: 7) {
            Group {
                if let chip {
                    HarnessChip(harness: chip).scaleEffect(0.9)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: isDisclosure ? 9 : 12, weight: isDisclosure ? .bold : .regular))
                }
            }
            .foregroundStyle(Tokens.Palette.textSecondary.color)
            .frame(width: chip == nil ? 16 : 30)
            Text(title)
                .font(.system(size: 13, weight: isEmphasized ? .semibold : .regular))
                .foregroundStyle(isMuted ? Tokens.Palette.textSecondary.color : Tokens.Palette.textPrimary.color)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if let glyph { Glyph(state: glyph, size: 13) }
            Text(count)
                .font(.system(size: 11, weight: isEmphasized ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(isEmphasized ? Tokens.Palette.textPrimary.color : Tokens.Palette.textSecondary.color)
        }
        .padding(.leading, 8 + CGFloat(indent) * 18)
        .padding(.trailing, 8)
        .frame(height: 26)
        .background(isSelected ? Tokens.Palette.borderStrong.color.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// The count strip: 5 counters in fixed places. "All clear" replaces an empty attention section.
struct MockCountStrip: View {
    let attention: [MockAgent]
    let compact: Bool

    var body: some View {
        let needs = attention.filter { $0.state == .needsInput }.count
        let failed = attention.filter { $0.state == .failed }.count
        let suspect = attention.filter { $0.state == .suspect }.count
        HStack(spacing: compact ? 2 : Tokens.Space.s2) {
            Counter(state: .needsInput, count: needs, title: "Need you", compact: compact)
            Counter(state: .failed, count: failed, title: "Failed", compact: compact)
            Counter(state: .suspect, count: suspect, title: "Suspect", compact: compact)
            Counter(state: .working, count: 7, title: "Working", compact: compact)
            Counter(state: .ready, count: 3, title: "Ready", compact: compact)
            Spacer(minLength: Tokens.Space.s3)
            if needs + failed + suspect == 0 {
                Label("All clear", systemImage: "checkmark.circle")
                    .font(Typeface.sub)
                    .foregroundStyle(Tokens.Palette.textSecondary.color)
            }
            HStack(spacing: 4) {
                Image(systemName: "wifi.slash").font(.system(size: 10, weight: .semibold))
                Text(compact ? "2 of 3" : "2 of 3 devices").font(Typeface.subDigits)
            }
            .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .padding(.horizontal, Tokens.Space.s5 - 6)
        .frame(height: 40)
    }
}

struct Counter: View {
    let state: AgentState
    let count: Int
    let title: String
    let compact: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: StateStyle(state).symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(count > 0 ? StateStyle(state).color.color : Tokens.Palette.textTertiary.color)
            Text("\(count)")
                .font(Typeface.counter)
                .foregroundStyle(count > 0 ? Tokens.Palette.textPrimary.color : Tokens.Palette.textTertiary.color)
            if !compact {
                Text(title).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
    }
}

struct MockContent: View {
    let config: MockWindowConfig

    var body: some View {
        GeometryReader { geometry in
            let inner = geometry.size.width - 2 * Tokens.Space.s5
            let columns = GridRule.columns(width: inner)
            let cardWidth = min(ProtoTokens.cardMax, (inner - CGFloat(columns - 1) * GridRule.gap) / CGFloat(columns))
            VStack(alignment: .leading, spacing: 0) {
                MockCountStrip(attention: config.attention, compact: geometry.size.width < 620)
                Rectangle().fill(Tokens.Palette.borderSubtle.color).frame(height: 1)
                if let banner = config.banner { MockBanner(text: banner) }
                VStack(alignment: .leading, spacing: 0) {
                    if !config.attention.isEmpty {
                        MockSectionHeader(title: "Needs Attention", count: config.attention.count, trailing: "oldest 21m")
                        grid(config.attention, columns: columns, width: cardWidth)
                    }
                    MockSectionHeader(title: "Active", count: config.active.count, trailing: nil)
                    grid(config.active, columns: columns, width: cardWidth)
                    MockSectionHeader(title: "Idle Today", count: 3, trailing: nil)
                    MockSummaryRow(symbol: "circle", text: "Log parser 2h   ·   Flaky test hunt 5h   ·   Onboarding copy 9h")
                    MockSectionHeader(title: "Dormant", count: 27, trailing: nil)
                    MockSummaryRow(symbol: "stop.circle", text: "27 agents, idle up to 52 days. 19 processes still run.", action: "Review")
                }
                .padding(.horizontal, Tokens.Space.s5)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Tokens.Palette.bgWindow.color)
        .clipped()
    }

    private func grid(_ agents: [MockAgent], columns: Int, width: CGFloat) -> some View {
        let rows = stride(from: 0, to: agents.count, by: columns).map { Array(agents[$0..<min(agents.count, $0 + columns)]) }
        return VStack(alignment: .leading, spacing: GridRule.gap) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: GridRule.gap) {
                    ForEach(rows[index]) { agent in
                        MockCard(
                            agent: agent, isSelected: agent.title == config.selected, isHovered: agent.title == config.hovered,
                            showsDevice: config.multiDevice
                        )
                        .frame(width: width)
                    }
                }
            }
        }
    }
}

struct MockSectionHeader: View {
    let title: String
    let count: Int
    let trailing: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Tokens.Palette.textPrimary.color)
            Text("\(count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(Tokens.Palette.textSecondary.color)
            Spacer()
            if let trailing { Text(trailing).font(Typeface.sub).foregroundStyle(Tokens.Palette.textSecondary.color) }
        }
        .frame(height: 28)
        .padding(.top, 10)
    }
}

struct MockSummaryRow: View {
    let symbol: String
    let text: String
    var action: String?

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Tokens.Palette.statusIdle.color)
            Text(text).font(Typeface.callout).foregroundStyle(Tokens.Palette.textSecondary.color).lineLimit(1)
            Spacer(minLength: 0)
            if let action { MockButton(title: action) }
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Tokens.Palette.textSecondary.color)
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: 36)
        .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay { RoundedRectangle(cornerRadius: Tokens.Radius.card).strokeBorder(Tokens.Palette.borderSubtle.color) }
    }
}

struct MockBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: Tokens.Space.s3) {
            Image(systemName: "wifi.slash").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Tokens.Palette.textPrimary.color)
            Text(text).font(Typeface.callout).foregroundStyle(Tokens.Palette.textPrimary.color).lineLimit(1)
            Spacer(minLength: 0)
            MockButton(title: "Retry Now")
        }
        .padding(.horizontal, Tokens.Space.s4)
        .frame(height: 40)
        .background(Tokens.Palette.bgRaised.color, in: RoundedRectangle(cornerRadius: Tokens.Radius.input))
        .overlay { RoundedRectangle(cornerRadius: Tokens.Radius.input).strokeBorder(Tokens.Palette.borderStrong.color) }
        .padding(.horizontal, Tokens.Space.s5)
        .padding(.top, Tokens.Space.s3)
    }
}
