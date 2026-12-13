// The first frame of the card mode at launch: plain card shapes, and the real cards one run loop turn later.
import SwiftUI

/// The card mode with a launch skeleton.
///
/// Until the launch gate opens, it shows `FleetCardsSkeleton`: the section headers and one plain shape for each card
/// of the first screen. The gate opens after the first fleet frame, and the real cards replace the shapes.
/// Reason: the first build of about 20 cards costs about 180 ms of the launch budget B1.
/// The shapes have the size, the place and the color of the cards, so the swap moves nothing on screen.
struct FleetLaunchCards: View {
    let store: FleetStore
    @State private var showsCards: Bool

    /// Makes the view. A window that opens after the launch shows the cards at once.
    init(store: FleetStore) {
        self.store = store
        _showsCards = State(initialValue: store.launch.isOpen)
    }

    var body: some View {
        let _ = FleetTrace.body("FleetLaunchCards")
        if showsCards {
            FleetCardsView(store: store)
        } else {
            FleetCardsSkeleton(layout: store.layout)
                .onAppear {
                    let store = store
                    store.launch.afterFirstFleetFrame {
                        showsCards = true
                        // The turn after the swap commits the first frame with the real cards.
                        DispatchQueue.main.async { FleetTrace.mark("launch.cardsShown") }
                    }
                }
        }
    }
}

/// The section headers and plain card shapes of the first screen of the card mode.
struct FleetCardsSkeleton: View {
    let layout: FleetLayout

    /// The most shapes in one section. Reason: 4 rows of the widest grid fill a tall screen; more are off screen.
    static let maxShapes = 4 * Tokens.Size.maxColumns

    var body: some View {
        let _ = FleetTrace.body("FleetCardsSkeleton")
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if !layout.needsAttention.isEmpty {
                    SectionHeader(title: FleetSection.needsAttention.title, count: layout.needsAttention.count)
                    shapes(layout.needsAttention.count)
                }
                if !layout.active.isEmpty {
                    SectionHeader(title: FleetSection.active.title, count: layout.active.count)
                        .padding(.top, layout.needsAttention.isEmpty ? 0 : Tokens.Space.s4)
                    shapes(min(layout.active.count, FleetCardsView.activeLimit))
                }
            }
            .padding(.horizontal, Tokens.Space.s5)
            .padding(.bottom, Tokens.Space.s5)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .background(Tokens.Palette.bgWindow.color)
        .accessibilityLabel("Loading the fleet")
    }

    private func shapes(_ count: Int) -> some View {
        LazyVGrid(columns: FleetCardsView.skeletonColumns, alignment: .leading, spacing: Tokens.Space.s4) {
            ForEach(0..<min(count, FleetCardsSkeleton.maxShapes), id: \.self) { _ in
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .fill(Tokens.Palette.bgRaised.color)
                    .strokeBorder(Tokens.Palette.borderSubtle.color, lineWidth: 1)
                    .frame(height: Tokens.Size.card.height)
            }
        }
    }
}
