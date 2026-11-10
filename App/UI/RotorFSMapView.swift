import SwiftUI

/// The Map: this Mac on the left, each other Mac on the right, and the
/// link between them in the middle carrying the live rate. A Mac's folders
/// are the connections; there is no separate connections page. Its one
/// toolbar item is Share Folder…, which every page carries; the link's
/// history is the Monitoring page, not a button here.
///
/// It is one of the two views `RotorFSWindowView` switches between, and
/// the one a first launch opens on. The window's sheets and alerts, and the
/// performance observation, belong to that shell: they are the window's
/// and would otherwise exist only while the Map was the page in front.
///
/// Nothing here draws a notice: the This Mac card carries what the service
/// says of itself, in the checklist and its banner. A second notice row
/// over the columns would say it twice.
///
/// The cards and the link are one drawing, and it sits in the middle of
/// the window while the window has room for it. Once it does not — a Mac
/// sharing many folders, or more Macs than fit — the page anchors to the
/// top and scrolls as one, under the toolbar, so a segment stays level
/// with its card and every row stays reachable at the window's least
/// height. Nothing stands in a bar at the bottom of the window: what a
/// first run needs to be told, This Mac's card says over its checklist.
struct RotorFSMapView: View {
    /// The space the drawing keeps from the window's edges. With the
    /// columns' 840 pt it is the window's least width.
    static let margin: CGFloat = 40

    @Bindable var store: RotorFSUIStore
    /// The app-lifetime performance model; the window is one of its
    /// observers, so the poller runs at one second only while it is open.
    let performance: RotorFSPerformanceModel

    var body: some View {
        ScrollView(.vertical) {
            columns
            // A click on the page, beside the cards, selects nothing.
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .padding(-Self.margin)
                    .onTapGesture { store.selection = nil }
            }
            .padding(.horizontal, Self.margin)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        // In the middle while the drawing is shorter than the window, and
        // from the top once it is taller, which is where a reader starts.
        .defaultScrollAnchor(.center, for: .alignment)
        .defaultScrollAnchor(.top, for: .initialOffset)
        .scrollIndicators(.automatic)
        .background(.background)
        .overlay(alignment: .bottom) { status }
        .toolbar { RotorFSShareFolderToolbarItem(store: store) }
        .accessibilityIdentifier("map-window")
    }

    private var columns: some View {
        HStack(alignment: .top, spacing: 0) {
            RotorFSThisMacColumn(store: store)
            // One Mac — or none — is the single link beside its own
            // column. More than one is a segment per card, laid out in a
            // row with the card it belongs to.
            if store.macCards.count > 1 {
                RotorFSMapLinkColumn(store: store, performance: performance)
            } else {
                RotorFSLinkView(
                    link: linkState, performance: performance,
                    route: store.macCards.first?.route,
                    thunderboltLinks: store.macCards.first?.thunderboltLinks ?? 1,
                    flowBasis: RotorFSLinkFlow.basis(
                        for: store.macCards.first,
                        shares: store.snapshot.shares))
                RotorFSMacColumn(store: store)
            }
        }
    }

    /// Two things that are true of the window for a moment and of no
    /// card: a refresh the user asked for, and, in a development build,
    /// that the cable is a stand-in. Neither is a footer; with neither
    /// there is nothing here at all.
    @ViewBuilder
    private var status: some View {
        HStack(spacing: 8) {
            if store.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Refreshing")
            }
        }
        .padding(.bottom, 10)
    }

    private var linkState: RotorFSMapLinkState {
        RotorFSMapLinkState.current(
            cards: store.macCards,
            hasLiveConnection: store.snapshot.hasLiveConnection,
            hasTrustRecord: store.snapshot.hasEverTrustedAMac)
    }
}
