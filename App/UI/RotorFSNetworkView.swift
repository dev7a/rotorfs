import SwiftUI

/// The trusted Macs as a list, grouped by the link their open folders are
/// running over: the cable first, then Ethernet, then Wi-Fi, then a link
/// nothing named, and the Macs nothing reaches last. One card of groups on
/// the Map's own margins, and the page scrolls once the groups outgrow the
/// window.
///
/// Nothing here connects or disconnects anything. The only press that
/// changes a thing is inside the details popover the info button opens,
/// and the footer says where a connection is ended.
struct RotorFSNetworkView: View {
    @Bindable var store: RotorFSUIStore
    let performance: RotorFSPerformanceModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                card
                    .padding(.top, 26)
                    .padding(.horizontal, 40)
                    .padding(.bottom, 16)
            }
            .scrollIndicators(.automatic)
            .frame(maxHeight: .infinity, alignment: .top)
            // Where a connection is ended, since this view ends none.
            // The Mac card's folder list closes with the same sentence,
            // said of that Mac's folders rather than of the page — and
            // only over a list of Macs, not under the line that says there
            // is none.
            if !store.networkGroups.isEmpty {
                Text(RotorFSMacCardPresentation.ejectToDisconnectLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 18)
            }
        }
        .frame(minWidth: 920, minHeight: 600)
        // The page paints the same ground the Map does, so a card reads
        // lighter than the pane it sits on in both appearances.
        .background(RotorFSPalette.ground(colorScheme))
        .accessibilityIdentifier("network-page")
    }

    /// One card, a group per link. A group is its own 6 pt column inside
    /// the card's 14 pt stack, so a caption sits closer to the rows it
    /// names than to the group above it.
    @ViewBuilder
    private var card: some View {
        let groups = store.networkGroups
        VStack(alignment: .leading, spacing: 14) {
            if groups.isEmpty {
                emptyLine
            }
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    RotorFSCardCaption(group.title)
                    VStack(spacing: 0) {
                        ForEach(Array(group.macs.enumerated()), id: \.element.id) {
                            index, card in
                            if index > 0 { Divider() }
                            RotorFSNetworkRow(card: card, store: store,
                                              performance: performance)
                        }
                    }
                }
            }
        }
        .rotorFSCard(width: nil)
    }

    /// With no Mac to list the card holds one line rather than the Map's
    /// dashed invitation: a list lists, it does not invite. A trust
    /// inventory still loading or unreadable has no ground to say no Mac
    /// is known, which is the rule the Map's placeholder reads too. A Mac
    /// on the cable that is not trusted yet is on the Map and in the menu,
    /// so the line says why it is not here rather than that there is none.
    private var emptyLine: some View {
        RotorFSReportText(sentence: store.snapshot.macsPlaceholder(
            empty: store.macCards.isEmpty
                ? RotorFSUISnapshot.noOtherMacLine
                : RotorFSUISnapshot.untrustedMacsLine))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("network-empty")
    }
}

/// One Mac on the Network list: its glyph, its name, one status line, the
/// quiet offer where a faster link or more links reach it, its two live
/// rates and the info button that opens the Mac details popover.
///
/// Its sentence is a static, as the Mac card's is, so the suite can read
/// the string the row will draw rather than a literal another locale's
/// date format would make false.
struct RotorFSNetworkRow: View {
    /// Each direction in a box of its own width, so the arrows share a
    /// column down the list. The Map draws one pair at a time under a
    /// cable and needs no column, which is why `RotorFSRatePair` does not
    /// carry the width itself.
    static let rateColumn: CGFloat = 104

    let card: RotorFSMacCardPresentation
    @Bindable var store: RotorFSUIStore
    let performance: RotorFSPerformanceModel
    @Environment(\.colorSchemeContrast) private var contrast
    /// The Mac details popover, anchored to the row's info button.
    @State private var showsDetails = false

    // The words and the rates are one element that reads as a sentence;
    // the info button stays an element of its own beside them, named
    // `Details for <Mac>`, as the card's info button does — a control folded into
    // the row's sentence would be neither findable nor named.
    var body: some View {
        HStack(spacing: 16) {
            HStack(spacing: 12) {
                RotorFSMacPicture(
                    modelCode: card.hardwareModel, size: 32,
                    isDimmed: !card.isOnline)
                    // The fade a Mac that is away wears on its card, on
                    // the one part of the row that is not already words.
                    .opacity(card.isOnline || contrast == .increased ? 1 : 0.7)
                RotorFSCardRowLabel(
                    title: card.displayName, status: Self.subtitle(for: card),
                    note: card.fasterLinkLine ?? card.moreLinksLine,
                    isFaded: !card.isOnline)
                rates
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilitySummary)
            infoButton
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            "network-row-\(card.trustID?.uuidString.lowercased() ?? card.id)")
    }

    /// The line under the name. Online it is what the route carries and
    /// the day trust began; off the cable, when the Mac was last seen and
    /// the day trust began. It does not lead with `Not connected` the way
    /// the Mac's card does: the caption above the row has said that, and
    /// saying it twice under `NOT CONNECTED` reads as two facts.
    static func subtitle(for card: RotorFSMacCardPresentation) -> String {
        parts(for: card).joined(separator: " · ")
    }

    /// The line's facts, in order, so the row and the sentence VoiceOver
    /// reads are the same facts with their own separators.
    static func parts(for card: RotorFSMacCardPresentation) -> [String] {
        var parts: [String] = []
        if let route = card.route {
            parts.append(RotorFSMacRoute.openFoldersLine(
                route.openFolders, toEject: card.foldersToEject))
            if let lesser = route.lesserLinkLine { parts.append(lesser) }
        } else if let lastSeen = card.lastSeen {
            parts.append("Last seen \(RotorFSDateText.lastSeenText(lastSeen))")
        }
        if let since = card.trustedSince {
            parts.append("Trusted since \(RotorFSDateText.shortDate(since))")
        }
        return parts
    }

    /// The Mac's own rate, the whole of what `ratesByTrust` attributes to
    /// it and not split by link, since the model counts a Mac and not a
    /// route. Drawn only while a folder of this Mac's is open on either
    /// side, so an idle Mac beside a busy one shows nothing rather than
    /// two zeros.
    @ViewBuilder
    private var rates: some View {
        if let trustID = card.trustID,
           store.snapshot.hasLiveConnection(with: trustID) {
            let rate = performance.ratesByTrust[trustID] ?? .zero
            HStack(spacing: 0) {
                RotorFSRatePair(
                    systemImage: "arrow.down", tint: .blue,
                    rate: rate.readBytesPerSecond,
                    accessibilityPrefix: "Reading")
                    .frame(width: Self.rateColumn, alignment: .leading)
                RotorFSRatePair(
                    systemImage: "arrow.up", tint: .purple,
                    rate: rate.writeBytesPerSecond,
                    accessibilityPrefix: "Writing")
                    .frame(width: Self.rateColumn, alignment: .leading)
            }
        } else {
            Color.clear
                .frame(width: 2 * Self.rateColumn, height: 0)
                .accessibilityHidden(true)
        }
    }

    /// The card's own label and identifier, reused verbatim: this is the
    /// same popover a card's details button opens, with the same glyph,
    /// and only one view is on screen at a time.
    private var infoButton: some View {
        Button {
            showsDetails.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 15))
                // A 28 pt target around the 15 pt glyph, as the card's.
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help("Show details")
        .accessibilityLabel("Details for \(card.displayName)")
        .accessibilityIdentifier("mac-details-button-\(card.id)")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            RotorFSMacDetailsPopover(card: card, store: store)
        }
    }

    /// Everything the row draws, as one sentence: the status line's parts,
    /// then the rates while they are drawn, then the faster-link line, so
    /// VoiceOver hears the instruction the eye reads in orange.
    private var accessibilitySummary: String {
        let link = card.route?.title
            ?? RotorFSMacCardPresentation.notConnectedLine
        var parts = [card.displayName, link] + Self.parts(for: card)
        if let trustID = card.trustID,
           store.snapshot.hasLiveConnection(with: trustID) {
            let rate = performance.ratesByTrust[trustID] ?? .zero
            parts.append("reading \(RotorFSPerformanceUnits.compactRate(rate.readBytesPerSecond))")
            parts.append("writing \(RotorFSPerformanceUnits.compactRate(rate.writeBytesPerSecond))")
        }
        if let line = card.fasterLinkLine { parts.append(line) }
        if let line = card.moreLinksLine { parts.append(line) }
        return parts.joined(separator: ", ")
    }
}
