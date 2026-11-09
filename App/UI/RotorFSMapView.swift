import SwiftUI

/// The Map: this Mac on the left, each other Mac on the right, the
/// Thunderbolt link between them carrying the live rate. A Mac's folders
/// are the connections; there is no separate connections page. Its one
/// toolbar item is Share Folder…, which every page carries; the link's
/// activity is the Monitoring page, not a button here.
///
/// It is one of the three views `RotorFSWindowView` selects between, and
/// the one a first launch opens on. The window's sheets and alerts, and the
/// performance observation, belong to that shell: they are the window's
/// and would otherwise exist only while the Map was the page in front.
///
/// Nothing here draws a notice: the This Mac card carries what the service
/// says of itself, in the checklist and its banner. A second notice row
/// over the columns would say it twice.
///
/// Both columns scroll their own cards, so however many folders either Mac
/// shares the footer stays at the bottom of the window and every row stays
/// reachable at the 600 pt minimum height. The footer is a bar over the
/// columns' bottom edge, so a card cut by it fades under the sentence. Once
/// more than one Mac is on the cable the link joins the right column's
/// scroller, since each of its segments is aligned to the card it belongs
/// to.
struct RotorFSMapView: View {
    /// The window's footer on first run, while the Mac column is still its
    /// placeholder: what the window is for, since nothing else on screen
    /// says it.
    static let firstRunFooter =
        "RotorFS runs in the menu bar. Close this window and it keeps working."
    /// The footer once a Mac has a card: the hint the populated Map ends
    /// with, where the placeholder no longer carries it.
    static let footer = "Plug a Mac in with Thunderbolt and it appears here."

    @Bindable var store: RotorFSUIStore
    /// The app-lifetime performance model; the window is one of its
    /// observers, so the poller runs at one second only while it is open.
    let performance: RotorFSPerformanceModel

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: 0)
            RotorFSThisMacColumn(store: store)
            // One Mac — or none — is the single link beside its own
            // column. More than one is a segment per card, which has to
            // share the cards' scroller to stay aligned to them.
            if store.macCards.count > 1 {
                RotorFSMapLinkColumn(store: store, performance: performance)
            } else {
                RotorFSLinkView(
                    link: linkState, performance: performance,
                    route: store.macCards.first?.route,
                    thunderboltLinks: store.macCards.first?.thunderboltLinks ?? 1)
                RotorFSMacColumn(store: store)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 26)
        .padding(.horizontal, 40)
        .frame(maxHeight: .infinity, alignment: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .safeAreaBar(edge: .bottom) { footer }
        .background(.background)
        .toolbar { RotorFSShareFolderToolbarItem(store: store) }
        .accessibilityIdentifier("map-window")
    }

    /// The window's one sentence, in a bar the columns scroll under.
    private var footer: some View {
        HStack(spacing: 8) {
            Text(store.macCards.isEmpty ? Self.firstRunFooter : Self.footer)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if store.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Refreshing")
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 18)
    }

    private var linkState: RotorFSMapLinkState {
        RotorFSMapLinkState.current(
            cards: store.macCards,
            hasLiveConnection: store.snapshot.hasLiveConnection,
            hasTrustRecord: store.snapshot.hasEverTrustedAMac)
    }
}
