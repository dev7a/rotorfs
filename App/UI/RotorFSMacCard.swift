import SwiftUI

/// One Mac in the Map's right column: a trusted Mac with the folders it
/// serves, a trust in progress, or a Mac found on the cable that this Mac
/// does not trust yet.
struct RotorFSMacCard: View {
    private static let foldersCaption = "Shared folders"
    private static let pairingCodeCaption = "Pairing code"

    let card: RotorFSMacCardPresentation
    @Bindable var store: RotorFSUIStore
    /// The Mac details popover, anchored to the card's info button.
    @State private var showsDetails = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            switch card.kind {
            case .trusted:
                RotorFSCardCaption(Self.foldersCaption)
                folderList
                if let footer = card.folderFooter {
                    Text(footer)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                pairingCodeLine
            case .pending:
                if !card.folders.isEmpty {
                    RotorFSCardCaption(Self.foldersCaption)
                    folderList
                }
                // A prepared epoch is the one pending state the user can
                // act on, and the code is what the action is taken
                // against: Trust… answers the other Mac's request,
                // Connect… resumes a transaction this Mac started and
                // nobody is waiting on, and a Mac waiting for the other
                // person's answer has no verb of its own — the code stands
                // on its own there, since the other Mac shows the same one.
                if card.trustState == .prepared {
                    HStack(alignment: .center) {
                        pairingCodeLine
                        Spacer(minLength: 8)
                        if card.offersTrustRequest {
                            trustRequestButton
                        } else if card.offersTrustResume {
                            connectButton
                        }
                    }
                }
            case .discovered:
                // One sentence, and the sheet says the rest: what the trust
                // then lets the two Macs do is the Trust sheet's own
                // consequence, one click away, and the card is where the
                // code has to fit.
                Text("Connecting sets up trust with \(card.displayName).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // A trust that was revoked while its connections stayed
                // saved leaves its rows on the card that names the same
                // Mac — this one, once that Mac is back on the cable and
                // untrusted. The card is the one place they can be
                // forgotten, so it draws them.
                if !card.folders.isEmpty {
                    RotorFSCardCaption(Self.foldersCaption)
                    folderList
                }
                pairingCodePlate
                // Under the code rather than beside it: the two people
                // compare before either presses, and a button on the same
                // line as the code reads as its caption.
                HStack {
                    Spacer(minLength: 0)
                    connectButton
                    Spacer(minLength: 0)
                }
            }
        }
        .rotorFSCard(isDashed: card.kind == .discovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.spokenSummary)
        .accessibilityIdentifier("mac-card-\(card.id)")
    }

    // MARK: Header

    /// The glyph, then a text column whose first line carries the name with
    /// the card's trailing controls at its edge, and whose second line is
    /// the subtitle across the whole column.
    ///
    /// A subtitle sharing its row with the shield and the "…" would have
    /// about 130 pt of the card's 264 pt of content — and
    /// `Not connected · Last seen 8:29 PM` measures 185, so the line a
    /// reader sees most would wrap and take the header past the glyph's
    /// own height. The name is one line at any width, so it is the line
    /// that can afford to share the row; under it the subtitle has the
    /// column's whole 208 pt (the content less the glyph and the gap after
    /// it). It stays allowed two lines: `yesterday at 8:29 PM` and a full
    /// date are past 208 whatever the header does, and they must wrap
    /// rather than lose the date to a truncation.
    private var header: some View {
        HStack(spacing: 12) {
            // A Mac that is away fades its picture, never its words, as
            // its Network row does.
            RotorFSMacPicture(
                modelCode: card.hardwareModel, isDimmed: card.isFaded)
                .opacity(card.isFaded && contrast != .increased ? 0.7 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 12) {
                    Text(card.displayName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(card.isFaded ? .secondary : .primary)
                        .accessibilityAddTraits(.isHeader)
                        // Two lines rather than a truncation: a Mac's
                        // default name ends in its model, which is what
                        // tells two of one person's Macs apart.
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    trailing
                }
                RotorFSReportText(sentence: Self.subtitle(for: card), mac: card.displayName,
                    route: .init(card.route?.title))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The line under the name: the model's state line, with when the Mac
    /// was last seen appended for a trusted Mac off the cable; for an
    /// online trusted Mac, whose state line is nil, the day the trust
    /// began. The route that reaches the Mac is the link's to name, and
    /// the details popover spells it out; the card keeps to the day.
    ///
    /// Static so the suite can measure the string the header will draw,
    /// against the width the header gives it, rather than a literal that
    /// another locale's time format would make false.
    static func subtitle(for card: RotorFSMacCardPresentation) -> String {
        if let line = card.stateLine {
            guard card.kind == .trusted, let lastSeen = card.lastSeen else {
                return line
            }
            return "\(line) · Last seen \(RotorFSDateText.lastSeenText(lastSeen))"
        }
        return card.trustedSince.map {
            "Trusted since \(RotorFSDateText.shortDate($0))"
        } ?? "Trusted"
    }

    @ViewBuilder
    private var trailing: some View {
        switch card.kind {
        case .trusted:
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 15))
                .foregroundStyle(card.isOnline ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            Button {
                showsDetails.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 15))
                    // A 28 pt target around the 15 pt glyph: the glyph
                    // alone is under the 20 pt minimum a click needs.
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
        case .pending:
            Image(systemName: (card.trustState ?? .unavailable).systemImage)
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        case .discovered:
            // Connect… sits on the card's last line so the state line
            // keeps the header's width.
            EmptyView()
        }
    }

    /// Trust… on the card of a Mac asking to trust this one: the decision
    /// sheet, which is the window's, over the request the card names. The
    /// sheet covers the card while it is up, so the only reason this can
    /// be refused is a window busy with something else.
    private var trustRequestButton: some View {
        Button("Trust…") {
            guard let request = store.pendingTrustRequests.first(where: {
                $0.trustID == card.trustID
            }) else { return }
            store.showTrustRequest(request)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(store.windowModalActionReason != nil)
        .rotorFSHelp(store.windowModalActionReason)
        .accessibilityLabel("Trust \(card.displayName)")
        .accessibilityHint("Shows the pairing code and the decision.")
        .accessibilityIdentifier("trust-request-mac-\(card.id)")
    }

    /// Connect… on a discovered card, and on a pending card whose prepared
    /// trust can be resumed: the Trust sheet, with the code both Macs show.
    /// Disabled while the Mac cannot be trusted from here or the window
    /// already presents a sheet or an alert; the store's one reason says
    /// which, and the card writes it under the button as well as into the
    /// tooltip — a dimmed button with its explanation a hover away leaves
    /// a reader with nothing to read.
    private var connectButton: some View {
        VStack(spacing: 4) {
            Button("Connect…") {
                if let peer = store.snapshot.physicalPeers.first(where: {
                    $0.id == card.discoveryID
                }) {
                    store.beginPairing(with: peer)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.connectDisabledReason(for: card) != nil)
            .rotorFSHelp(store.connectDisabledReason(for: card))
            .accessibilityLabel("Connect \(card.displayName)")
            .accessibilityHint("Shows the pairing code to compare before you trust \(card.displayName).")
            .accessibilityIdentifier("connect-mac-\(card.id)")
            if let reason = store.connectDisabledReason(for: card) {
                RotorFSReportText(sentence: reason, mac: card.displayName,
                    route: .init(card.route?.title))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(
                        "connect-disabled-reason-\(card.id)")
            }
        }
    }

    // MARK: Body

    @ViewBuilder
    private var folderList: some View {
        if !card.folders.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(card.folders) { row in
                    RotorFSFolderRowView(
                        row: row, style: .card, store: store,
                        connect: { store.connect(row, of: card) },
                        reconnect: { store.reconnect(row, of: card) },
                        upgrade: { store.upgrade(row, of: card) })
                    if row.id != card.folders.last?.id {
                        Divider()
                    }
                }
            }
        }
    }

    /// The code, drawn the size the Trust sheet draws it, on the card of
    /// a Mac this one has not trusted yet. Both Macs derive it from the
    /// two fingerprints alone, so it is on both cards the moment the cable
    /// is in — before either person opens a sheet, and whichever of them
    /// opens one. It is the loudest thing on the card for that reason: it
    /// is what the two people read to each other.
    ///
    /// The sheet's own 34 pt fits here. The widest code the alphabet can
    /// spell, `WWW · WWW`, measures 239 pt of the card's 264 pt of
    /// content, so the card takes the view unscaled and the code keeps one
    /// size across the two surfaces.
    @ViewBuilder
    private var pairingCodePlate: some View {
        if let code = card.pairingCode {
            VStack(spacing: 2) {
                // The code carries "Pairing code" in its own label, so the
                // caption above it is for the eye alone.
                RotorFSCardCaption(Self.pairingCodeCaption)
                    .accessibilityHidden(true)
                RotorFSMapPairingCodeText(code: code)
                    // The sheet is one per window and identifies its code
                    // by name; a column holds a card per Mac, so the
                    // card's code is identified by that Mac.
                    .accessibilityIdentifier("pairing-code-\(card.id)")
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// The same code, small, where the card is not about to be trusted: a
    /// trusted Mac, and a pending trust the Agent is still working on. The
    /// other Mac can check it against this line at any time.
    @ViewBuilder
    private var pairingCodeLine: some View {
        if let code = card.pairingCode {
            Text("Pairing code \(RotorFSPairingCode.display(code))")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("Pairing code \(RotorFSPairingCode.spoken(code))"))
                .accessibilityIdentifier("pairing-code-\(card.id)")
        }
    }

}

// MARK: - The column

/// The Map's right column: every Mac card, scrolling once they outgrow the
/// window, or the waiting card while none has appeared.
struct RotorFSMacColumn: View {
    @Bindable var store: RotorFSUIStore

    var body: some View {
        VStack(spacing: 16) {
            let cards = store.macCards
            if cards.isEmpty {
                RotorFSMacColumnPlaceholder(
                    outage: store.snapshot.macsOutage,
                    isLooking: store.snapshot.serviceAvailable &&
                        store.snapshot.physicalPeerScanFailure == nil,
                    scanFailure: store.snapshot.physicalPeerScanFailure)
            }
            ForEach(cards) { card in
                RotorFSMacCard(card: card, store: store)
            }
        }
        .rotorFSMapColumn()
        .accessibilityIdentifier("mac-column")
    }
}

/// The dashed card that holds the column's place until a Mac appears.
struct RotorFSMacColumnPlaceholder: View {
    /// What the list of trusted Macs — where the cards come from — says of
    /// itself when the Agent could not describe it, from the same model
    /// rule the menu's placeholder row reads. With it nil the card is the
    /// first-run invitation; with it set the
    /// column has no ground to say no other Mac is known, so the outage
    /// takes the invitation's place rather than the two surfaces
    /// contradicting each other on one snapshot.
    var outage: String?
    let isLooking: Bool
    /// Why the last Thunderbolt scan could not report, when it could not.
    /// Without it a failed scan left the card claiming RotorFS was still
    /// looking, forever and with no reason anywhere.
    var scanFailure: String?

    /// The list is trustworthy, so the card may invite and may say it is
    /// still looking.
    private var isKnownEmpty: Bool { outage == nil }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "cable.connector")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(
                    .quaternary,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityHidden(true)
            RotorFSReportText(sentence: outage ?? "Connect another Mac")
                .font(.title3.weight(.semibold))
            Text(isKnownEmpty
                ? "Join two Macs with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own."
                : "Any Mac you trust is still trusted. This list returns when RotorFS can read it again.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let scanFailure {
                // Primary text behind the warning glyph, as a row's
                // attention line is: orange text alone is too faint on a
                // light card.
                Label {
                    RotorFSReportText(sentence: scanFailure)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .accessibilityIdentifier("mac-column-scan-failure")
            }
            if isLooking, isKnownEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Looking on Thunderbolt…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 6, bottom: 10, trailing: 6))
        .frame(maxWidth: .infinity)
        // A slot with no Mac in it: dashed, and with no picture, which is
        // what makes it recede. Its words are what a first run reads, so
        // they keep their contrast rather than fade.
        .rotorFSCard(isDashed: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mac-column-placeholder")
    }
}

extension RotorFSMacCardPresentation {
    /// `accessibilitySummary` as VoiceOver reads a card or a menu row,
    /// ending in the pairing code, spelled out, where the Mac has one.
    var spokenSummary: Text {
        guard let pairingCode else { return Text(accessibilitySummary) }
        return Text("\(Text(accessibilitySummary)), pairing code \(RotorFSPairingCode.spoken(pairingCode))")
    }
}
