import AppKit
import SwiftUI

/// The height the menu's inventory sections need, measured where they are not
/// inside a scroll view.
private struct RotorFSInventoryHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The combined height of everything in the menu that does not scroll. A
/// notice adds to it when the service is not ready, so this cannot be
/// assumed.
private struct RotorFSMenuChromeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

private extension View {
    func measuringMenuChrome() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: RotorFSMenuChromeHeightKey.self, value: proxy.size.height)
            }
        }
    }
}

/// The menu bar item itself: the rotor ring and bolt as a template image,
/// so the menu bar tints it with everything else, badged for a state the
/// reader must act on. It is drawn beside the menu it opens, so one file
/// holds the whole of the menu bar's surface.
struct RotorFSMenuBarIcon: View {
    @Bindable var store: RotorFSUIStore

    var body: some View {
        Image("MenuBarIcon")
            // The menu bar renders the label into an image of exactly this
            // size, which is the canvas the badge is placed inside rather
            // than nudged past an edge that would cut it.
            .frame(width: 18, height: 18)
            .overlay(alignment: .bottomTrailing) {
                if let badge = store.menuBarBadgeSystemImage {
                    // The badge lands on the lower-right arc, and a
                    // template image tints badge and glyph the same colour,
                    // so the disc behind it erases what it covers and
                    // leaves a ring of bare canvas between the two.
                    Image(systemName: badge)
                        .font(.system(size: 7, weight: .bold))
                        .background {
                            Circle()
                                .fill(.black)
                                .padding(-1)
                                .blendMode(.destinationOut)
                        }
                }
            }
            .compositingGroup()
            .accessibilityLabel(store.menuBarAccessibilityLabel)
    }
}

/// The menu bar extra: every Mac the window lists, in a 340 pt column.
/// Each trusted Mac leads with its name and live rate, then the folders
/// it serves; a Mac found on the cable is one row with Connect…; this
/// Mac's shares follow; Share Folder… and Open RotorFS bring up the
/// window. Nothing here is capped or summarized — the column scrolls once
/// it outgrows the screen.
struct RotorFSMenuBarView: View {
    static let width: CGFloat = 340

    @Bindable var store: RotorFSUIStore
    /// The app-lifetime performance model, observed while the menu is open.
    let performance: RotorFSPerformanceModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorSchemeContrast) private var contrast
    /// A row that is away or pending fades its glyph alone, and not at all
    /// with Increase Contrast on. Its name goes secondary instead: words at
    /// 70 per cent fall under the contrast minimum, and a faded Connect…
    /// would read as disabled.
    private func fade(_ isFaded: Bool) -> Double {
        isFaded && contrast != .increased ? 0.7 : 1
    }
    @State private var inventoryContentHeight: CGFloat = 0
    @State private var chromeHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if store.snapshot.serviceHealth != .ready,
               let notice = store.snapshot.notice {
                // The notice's divider is measured with it, so the fixed
                // allowance below covers only the two that always draw.
                VStack(spacing: 0) {
                    NoticeView(
                        text: notice,
                        isProblem: store.snapshot.serviceHealth.isProblem,
                        remedy: store.snapshot.noticeRemedy,
                        store: store, openWindow: { openRotorFS() })
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    menuDivider
                }
                .measuringMenuChrome()
            } else if store.snapshot.serviceHealth != .checking,
                      let reason = store.finderIntegrationReason {
                // Connect, Reconnect and Reconnect Now are unavailable
                // while Finder integration is off, and Share Folder… with
                // them. Not before the service has answered: the window
                // holds its checklist back until then, and the menu says
                // nothing the window does not. The window says why on This Mac's checklist; the
                // menu draws no checklist, so the reason is said here
                // once, over the rows it dims, with the item's own
                // remedy.
                VStack(spacing: 0) {
                    NoticeView(
                        text: reason, isProblem: true,
                        remedy: store.setupChecklist.items.first {
                            $0.kind == .finderIntegration
                        }?.remedy,
                        store: store, openWindow: { openRotorFS() })
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .accessibilityIdentifier(
                            "menu-notice-finder-integration")
                    menuDivider
                }
                .measuringMenuChrome()
            }
            inventory
            menuDivider
            primaryActions.measuringMenuChrome()
            menuDivider
            footer.measuringMenuChrome()
        }
        .padding(8)
        .frame(width: Self.width)
        // The panel takes this view's ideal height, and keeps the last one
        // it was given: a flexible height let the content stretch into a
        // panel that had been taller — rows removed left a blank band above
        // the header. A fixed vertical size reports the content's own
        // height every time, and the scroll arm bounds the inventory. The
        // cap inside it is the last bound on the chrome the scroll arm
        // cannot shrink: a notice long enough to fill the screen by itself
        // still leaves the inventory its 96 pt, so the ideal height alone
        // could run the panel off the screen. Clamping the ideal, rather
        // than the proposal, keeps the panel from stretching to a stale
        // height while never letting it past the screen.
        .frame(maxHeight: menuMaximumHeight, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .onPreferenceChange(RotorFSMenuChromeHeightKey.self) { height in
            chromeHeight = height
        }
        .onAppear { performance.beginObserving() }
        .onDisappear { performance.endObserving() }
        .accessibilityIdentifier("menu-bar-extra")
    }

    private var menuDivider: some View {
        Divider().padding(.vertical, 3)
    }

    private var menuMaximumHeight: CGFloat {
        RotorFSMenuLayout.maximumHeight(
            visibleScreenHeight: NSScreen.main?.visibleFrame.height ?? 640)
    }

    /// What is left for the inventory once everything that cannot scroll has
    /// taken its space. A notice adds to the chrome and a longer locale to
    /// the footer, so a fixed allowance would let the inventory crowd the
    /// actions out of reach. 230 is only the starting estimate, used for the
    /// first layout pass before the chrome has reported itself.
    private var inventoryMaximumHeight: CGFloat {
        let measured = chromeHeight > 0 ? chromeHeight + dividerAllowance : 230
        return max(96, menuMaximumHeight - measured)
    }

    /// The two dividers that always draw — between the inventory and the
    /// actions, and above the footer — at 7 pt each with their padding,
    /// plus the menu's own 16 pt of vertical padding: 30 pt that never
    /// reports through the chrome measurement, and 7 pt of margin against
    /// a chrome height measured one layout pass behind. The notice's
    /// divider is measured with the notice.
    private var dividerAllowance: CGFloat { 37 }

    /// MenuBarExtra's window sizes itself from this content, and a scroll
    /// view has no height of its own to offer it, so wrapping the inventory in
    /// one unconditionally collapsed it to nothing. Measure the sections
    /// outside a scroll view, where they report their real height, and scroll
    /// only once they exceed what the menu can show — at that point the
    /// measurement is in hand, so the scroll view can be given a real height.
    ///
    /// Crossing that threshold re-creates the rows, since the two arms are
    /// different subtrees. The rows hold no confirmation of their own any
    /// more — Remove Share… and Forget Connection… ask in the store, whose
    /// alert the window owns — so what a re-creation costs is a switch mid
    /// flip showing its old position until the verb lands.
    @ViewBuilder
    private var inventory: some View {
        if inventoryContentHeight > inventoryMaximumHeight {
            ScrollView { inventorySections }
                .frame(height: inventoryMaximumHeight)
        } else {
            inventorySections
        }
    }

    private var inventorySections: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The one thing in this menu that asks something of the
            // reader leads the whole inventory. That row is the Mac's row
            // while the question stands: drawn again in its own block
            // below, the same Mac said the same sentence twice, one under
            // the other. A Mac that still carries folder rows keeps its
            // block, since those rows need a name over them.
            let requests = store.pendingTrustRequests
            ForEach(requests) { request in
                pendingTrustRequestRow(request)
            }
            let cards = store.macCards.filter { !$0.isStoodFor(by: requests) }
            ForEach(Array(cards.enumerated()), id: \.element.id) { index, card in
                macSection(card, isFirst: index == 0 && requests.isEmpty)
            }
            // With no Mac at all the menu would open on this Mac's shares
            // alone and say nothing about the other half of the Connections view,
            // which the window covers with its placeholder card.
            if store.macCards.isEmpty {
                // Trust records this Mac could not read are not trusts it
                // does not have, so the placeholder says which it is.
                MenuPlaceholder(store.snapshot.macsPlaceholder(
                    empty: RotorFSUISnapshot.noOtherMacLine))
            }
            sharingSection
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: RotorFSInventoryHeightKey.self, value: proxy.size.height)
            }
        }
        .onPreferenceChange(RotorFSInventoryHeightKey.self) { height in
            inventoryContentHeight = height
        }
    }

    // MARK: Trust requests

    /// A Mac asking to trust this one: what it wants, the code to compare
    /// it by, and Trust…, which opens the window onto the decision sheet. It
    /// carries the badge's own shield rather than the Mac's glyph, since
    /// this line is what the badge in the menu bar means, and it stands in
    /// for the Mac's own row while the question is open.
    private func pendingTrustRequestRow(
        _ request: RotorFSTrustRequestState
    ) -> some View {
        let identifier = request.trustID.uuidString.lowercased()
        let code = RotorFSPairingCode.display(request.code)
        let spokenCode = RotorFSPairingCode.spoken(request.code)
        // The sentence the two lines make between them, for a reader who
        // hears the row rather than seeing it: nothing truncates there.
        let title = "\(request.displayName) wants to pair with this Mac"
        let reason = store.trustRequestActionReason(for: request)
        return HStack(spacing: 10) {
            // A row's tile at the size the Macs wear, so the one row that
            // asks something is not the lightest mark in a column of
            // filled tiles, and its words start where every Mac's do.
            Image(systemName:
                    RotorFSUIStore.pendingTrustRequestBadgeSystemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    RotorFSPalette.accent.gradient,
                    in: RoundedRectangle(
                        cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                // The name keeps a line of its own, truncated in the
                // middle as every Mac's name in this menu is, and what is
                // being asked keeps a line of its own under it. Said as one
                // sentence they shared a line with the button, which left
                // too little width for both: the name held its ground and
                // the words that say what the row is for were the half
                // that was cut. The card for the same Mac carries this
                // phrase in the same place, so the two surfaces read
                // alike.
                Text(request.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(RotorFSTrustRequestState.stateLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("Pairing code \(code)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityLabel(Text("Pairing code \(spokenCode)"))
            }
            Spacer(minLength: 8)
            Button("Pair…") {
                // The window first: the decision sheet is the window's,
                // and a sheet already up wants only that window.
                openRotorFS()
                store.showTrustRequest(request)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            // The menu is reachable while the window is modal, so this
            // button carries the store's reason the way Connect… does —
            // except over its own sheet, where the press brings the window
            // forward onto the question it is already asking.
            .disabled(reason != nil)
            .rotorFSHelp(reason)
            .accessibilityLabel("Pair with \(request.displayName)")
            .accessibilityHint("Shows the pairing code and the decision.")
            .accessibilityIdentifier("menu-trust-request-\(identifier)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("\(title), pairing code \(spokenCode)"))
        .accessibilityIdentifier("menu-pending-trust-\(identifier)")
    }

    // MARK: Macs

    /// A Mac's block: its header, and the folders that hang off it. A
    /// trusted Mac's list is captioned and says so when it is empty; a Mac
    /// found on the cable and a trust in progress are one row each — but
    /// either can still carry folder rows, since a revoked trust's saved
    /// connections attach to the card that names the same Mac, and this
    /// menu caps and summarizes nothing the card in the Connections view shows.
    @ViewBuilder
    private func macSection(
        _ card: RotorFSMacCardPresentation, isFirst: Bool
    ) -> some View {
        // Each Mac's block is bounded above, so the next Mac's name cannot
        // read as one more row of this Mac's folder list.
        if !isFirst { menuDivider }
        switch card.kind {
        case .trusted:
            trustedMacHeader(card)
            menuDivider
            MenuCaption("Folders on \(card.displayName)")
            if card.folders.isEmpty {
                // Online is not the same as read: a Mac online only
                // because it is reading a folder here may never have been
                // browsed, and its folders are then unknown, not absent.
                MenuPlaceholder(
                    card.hasCatalog
                        ? "\(card.displayName) shares no folders yet."
                        : "No folders known yet.")
            }
        case .discovered:
            discoveredMacRow(card)
        case .pending:
            pendingMacRow(card)
        }
        folderRows(card)
    }

    @ViewBuilder
    private func folderRows(
        _ card: RotorFSMacCardPresentation
    ) -> some View {
        ForEach(card.folders) { row in
            // Forget Connection… is asked in the window's alert, so the row is
            // given the window the way Change Access… and Connect… open it.
            RotorFSFolderRowView(
                row: row, style: .menu, store: store,
                connect: { store.connect(row, of: card) },
                reconnect: { store.reconnect(row, of: card) },
                upgrade: { store.upgrade(row, of: card) },
                openWindow: { openRotorFS() })
                .padding(.horizontal, 8)
        }
    }

    /// The name and the live rate, with the trust shield: "Thunderbolt ·
    /// ↓ 5.63 GB/s · ↑ 118 MB/s" while the Mac is online and moving bytes.
    private func trustedMacHeader(
        _ card: RotorFSMacCardPresentation
    ) -> some View {
        HStack(spacing: 10) {
            RotorFSDeviceGlyphView(symbolName: card.glyph, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(card.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(trustedMacLine(card))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 15))
                .foregroundStyle(card.isOnline
                    ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(card.displayName), \(trustedMacLine(card, spoken: true))")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("menu-mac-\(card.id)")
    }

    /// The route and the rate while the Mac is online, the route alone
    /// while nothing is moving, else what the card says of an offline Mac.
    /// The rate is the link's compact form, so both directions fit one
    /// 11 pt line. A counter attributed to a Mac is seeded at zero before
    /// any delta is known, so a rate of nothing is no rate: the header of
    /// an idle mounted folder reads "Thunderbolt", not "Thunderbolt ·
    /// ↓ 0 B/s · ↑ 0 B/s". Spoken, the arrows and dots are words, as the
    /// Connections view says the rates.
    private func trustedMacLine(
        _ card: RotorFSMacCardPresentation, spoken: Bool = false
    ) -> String {
        guard card.isOnline else {
            return card.stateLine ?? RotorFSMacCardPresentation.notConnectedLine
        }
        let route = card.route?.title ?? "Connected"
        guard let trustID = card.trustID,
              let rate = performance.ratesByTrust[trustID],
              rate != .zero else { return route }
        let read = RotorFSPerformanceUnits.compactRate(rate.readBytesPerSecond)
        let written = RotorFSPerformanceUnits.compactRate(rate.writeBytesPerSecond)
        return spoken
            ? "\(route), reading \(read), writing \(written)"
            : "\(route) · ↓ \(read) · ↑ \(written)"
    }

    /// A Mac on the cable that this Mac does not trust yet: one row that
    /// names it and offers Connect….
    private func discoveredMacRow(
        _ card: RotorFSMacCardPresentation
    ) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                RotorFSDeviceGlyphView(symbolName: card.glyph, size: 32)
                    .opacity(fade(card.isFaded))
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(card.isFaded ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // The card's own words for a Mac on the cable, cut
                    // to the half the panel has room for; the button
                    // beside it says the Mac is not paired.
                    Text(card.isOnline
                        ? "On the cable"
                        : card.stateLine ?? "No longer on the cable")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            connectButton(for: card)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.spokenSummary)
        .accessibilityIdentifier("menu-mac-\(card.id)")
    }

    /// A trust being prepared, confirmed, or removed: faded, with its
    /// state line. Confirming and Removing are the Agent's own work and
    /// offer nothing, so those rows end in the shield; a request this Mac
    /// owes an answer to leads the menu on its own line, which stands in
    /// for this row unless it has folder rows to head, and then it ends in
    /// the shield too; and a transaction this Mac started and nobody is
    /// waiting on carries the same guarded Connect… the card does.
    private func pendingMacRow(
        _ card: RotorFSMacCardPresentation
    ) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                RotorFSDeviceGlyphView(symbolName: card.glyph, size: 32)
                    .opacity(fade(true))
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    RotorFSReportText(sentence: card.pendingStateLine, mac: card.displayName,
                        route: .init(card.route?.title), showsCode: false)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if card.offersTrustResume {
                connectButton(for: card)
            } else {
                Image(systemName: (card.trustState ?? .unavailable).systemImage)
                    .font(.system(size: 15))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.spokenSummary)
        .accessibilityIdentifier("menu-mac-\(card.id)")
    }

    /// Connect… as the discovered row and the prepared row both draw it:
    /// the Trust sheet is the window's, so the button opens the window
    /// before it begins pairing. The menu is reachable while the window is
    /// modal, so the button reads the store's reason for its disabled
    /// state, its tooltip, and the caption under it — the menu has no
    /// other place to explain a button that cannot be pressed. The caption
    /// is held to 150 pt, so a long reason wraps rather than running wide,
    /// and the name column gives up the width it takes: the open Trust
    /// sheet's reason wraps to two lines about 140 pt wide, and a name too
    /// long for what is left truncates in the middle.
    private func connectButton(
        for card: RotorFSMacCardPresentation
    ) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button("Pair…") {
                guard let peer = store.snapshot.physicalPeers.first(where: {
                    $0.id == card.discoveryID
                }) else { return }
                // The window first: the Trust sheet is the window's.
                openRotorFS()
                store.beginPairing(with: peer)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.connectDisabledReason(for: card) != nil)
            .rotorFSHelp(store.connectDisabledReason(for: card))
            .accessibilityLabel("Pair with \(card.displayName)")
            .accessibilityHint("Shows the pairing code to compare before you pair with \(card.displayName).")
            .accessibilityIdentifier("menu-connect-mac-\(card.id)")
            if let reason = store.connectDisabledReason(for: card) {
                RotorFSReportText(sentence: reason, mac: card.displayName,
                    route: .init(card.route?.title), showsCode: false)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 150, alignment: .trailing)
                    .accessibilityIdentifier(
                        "menu-connect-disabled-reason-\(card.id)")
            }
        }
    }

    // MARK: This Mac

    @ViewBuilder
    private var sharingSection: some View {
        MenuCaption("Shared from this Mac")
        // A share inventory still loading, or one the Agent could not
        // read, holds no rows either; saying no folder is shared there
        // contradicts the notice above and makes saved shares look gone.
        if let placeholder = store.snapshot.sharesPlaceholder(
            empty: "No folders shared yet.",
            awaitingSetup: RotorFSUISnapshot.sharesAwaitingSetupLine) {
            MenuPlaceholder(placeholder)
        }
        ForEach(store.snapshot.shares) { share in
            // Change Access… is asked in the window's alert, so the row is
            // given the window the way Share Folder… and Connect… open it.
            RotorFSShareRowView(
                share: share, style: .menu, store: store,
                openWindow: { openRotorFS() })
                .padding(.horizontal, 8)
        }
    }

    // MARK: Actions

    private var primaryActions: some View {
        VStack(spacing: 0) {
            // The menu is reachable while the window is modal, so this
            // button carries the store's reason the way Connect… does;
            // without it the item would grey out saying nothing.
            menuAction(
                "Share Folder…", systemImage: "plus",
                identifier: "menu-action-share-folder"
            ) {
                // The window first: the folder dialog yields activation
                // from the active app, and activating afterwards would
                // cancel that yield.
                openRotorFS()
                store.beginShareFolder()
            }
            .disabled(!store.canBeginShareFolder)
            .rotorFSHelp(store.shareFolderDisabledReason)

            // No ellipsis: the window opens and asks nothing more.
            menuAction(
                "Open RotorFS", systemImage: "macwindow",
                identifier: "menu-action-open-window"
            ) {
                openRotorFS()
            }
        }
    }

    /// Every interactive element in the window carries an identifier, and
    /// the menu's own verbs are no exception: without one the whole extra
    /// is addressable only by its root.
    private func menuAction(
        _ title: String, systemImage: String, identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        RotorFSMenuActionRow(
            title: title, systemImage: systemImage, action: action)
            .accessibilityIdentifier(identifier)
    }

    /// Settings… and Quit RotorFS, in full contrast like the actions.
    private var footer: some View {
        HStack {
            RotorFSSettingsEntryPoint()
                .buttonStyle(RotorFSMenuFooterButtonStyle())
                .accessibilityIdentifier("menu-settings")
            Spacer()
            Button("Quit RotorFS") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
            .buttonStyle(RotorFSMenuFooterButtonStyle())
            .help("Background sharing stays on")
            .accessibilityIdentifier("menu-quit")
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }

    private func openRotorFS() {
        openWindow(id: RotorFSSceneID.management)
        NSApp.activate()
    }
}

/// Settings… and Quit RotorFS at the foot of the panel: words, as they
/// were, on a ground that shows under the pointer and while pressed, so
/// every command in the panel answers the pointer.
private struct RotorFSMenuFooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration)
    }

    private struct Label: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(
                    configuration.isPressed
                        ? AnyShapeStyle(.tertiary)
                        : isHovered ? AnyShapeStyle(.quaternary)
                        : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}

/// One of the menu's own verbs, drawn as a menu draws an item: the row
/// under the pointer fills with the selection colour and its words turn
/// white, so the panel answers the pointer the way every menu beside it
/// in the menu bar does. A row that cannot act stays as it is.
private struct RotorFSMenuActionRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let isLit = isHovered && isEnabled
        Button(action: action) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .frame(width: 22)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 28)
            .padding(.horizontal, 4)
            .foregroundStyle(isLit ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(
                isLit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .onHover { isHovered = $0 }
    }
}

/// "Folders on mac-laptop", "Shared from this Mac", the cards' own
/// headers: 11 pt semibold, grey.
private struct MenuCaption: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 8, leading: 8, bottom: 4, trailing: 8))
            .accessibilityAddTraits(.isHeader)
    }
}

/// One quiet line where a list has nothing to show.
private struct MenuPlaceholder: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        RotorFSReportText(sentence: text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .accessibilityLabel(text)
    }
}

/// The service notice above the inventory while the service is not ready.
///
/// A configuration RotorFS cannot read is the one notice whose sentence
/// names a button — Reset RotorFS… — so that button sits under it, as it
/// does under This Mac's Background sharing item, and opens the window
/// first, where the reset asks. Every other notice is words alone.
private struct NoticeView: View {
    let text: String
    let isProblem: Bool
    /// The button under the sentence, pressed here the way a folder
    /// row's is, with the window opened first: Reset RotorFS… while the
    /// notice is the configuration-problem sentence and the reset is
    /// offered, or the remedy of the setup item whose sentence it says.
    var remedy: RotorFSSetupRemedy?
    let store: RotorFSUIStore
    var openWindow: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isProblem
                ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isProblem ? .orange : .blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                RotorFSReportText(sentence: text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let remedy {
                    RotorFSSetupRemedyButton(
                        remedy: remedy, store: store, openWindow: openWindow)
                        .accessibilityIdentifier(
                            remedy == .resetConfiguration
                                ? "menu-notice-reset"
                                : "menu-notice-setup-remedy")
                }
            }
        }
        .padding(9)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text)
    }
}
