import SwiftUI

/// What the Connections view's panel holds for another Mac, under the Mac's
/// name and state line, which the panel draws: a trusted Mac with the
/// folders it serves, a trust in progress, or a Mac found on the cable
/// that this Mac does not trust yet.
struct RotorFSMacCard: View {
    /// What the plate under a new Mac's name asks of the two people.
    static let pairingCodeCaption = "Check that both computers show this code."

    /// The caption over the folders this card's Mac shares.
    private var foldersCaption: String { "Folders on \(card.displayName)" }

    let card: RotorFSMacCardPresentation
    @Bindable var store: RotorFSUIStore
    /// The Mac details popover, anchored to Details.
    @State private var showsDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch card.kind {
            case .trusted:
                foldersHeader
                folderList
                if let footer = card.folderFooter {
                    Text(footer)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // No pairing code here: the Macs are paired, and the code
                // was for the moment they were not. It is in the details,
                // behind the ⓘ, for whoever wants to check it again.
            case .pending:
                if !card.folders.isEmpty {
                    RotorFSCardCaption(foldersCaption)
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
                            pairButton(fillsCard: false)
                        }
                    }
                }
            case .discovered:
                // One sentence, and the sheet says the rest: the pairing
                // sheet is one click away, and the card is where the code
                // has to fit.
                Text("Pair once, and either Mac can open the folders the other shares.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // A trust that was revoked while its connections stayed
                // saved leaves its rows on the card that names the same
                // Mac — this one, once that Mac is back on the cable and
                // untrusted. The card is the one place they can be
                // forgotten, so it draws them.
                if !card.folders.isEmpty {
                    RotorFSCardCaption(foldersCaption)
                    folderList
                }
                pairingCodePlate
                // Under the code rather than beside it: the two people
                // compare before either presses, and a button on the same
                // line as the code reads as its caption. It is the one
                // thing to do on this card, so it is the card's width and
                // the prominent button.
                pairButton(fillsCard: true)
            }
            if card.kind == .trusted { detailsButton }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.spokenSummary)
        .accessibilityIdentifier("mac-card-\(card.id)")
    }

    /// Details at the foot of the panel: when the Macs were paired, the
    /// pairing code, the fingerprints and Unpair….
    private var detailsButton: some View {
        Button("Details\u{2026}") { showsDetails.toggle() }
            .controlSize(.small)
            .help("Show the pairing code, fingerprints and Unpair")
            .accessibilityLabel("Details for \(card.displayName)")
            .accessibilityIdentifier("mac-details-button-\(card.id)")
            .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
                RotorFSMacDetailsPopover(card: card, store: store)
            }
    }

    /// Pair… on the card of a Mac asking to pair with this one: the decision
    /// sheet, which is the window's, over the request the card names. The
    /// sheet covers the card while it is up, so the only reason this can
    /// be refused is a window busy with something else.
    private var trustRequestButton: some View {
        Button("Pair…") {
            guard let request = store.pendingTrustRequests.first(where: {
                $0.trustID == card.trustID
            }) else { return }
            store.showTrustRequest(request)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(store.windowModalActionReason != nil)
        .rotorFSHelp(store.windowModalActionReason)
        .accessibilityLabel("Pair with \(card.displayName)")
        .accessibilityHint("Shows the pairing code and the decision.")
        .accessibilityIdentifier("trust-request-mac-\(card.id)")
    }

    /// Pair… on a discovered card, and on a pending card whose prepared
    /// trust can be resumed: the pairing sheet, with the code both Macs show.
    /// Disabled while the Mac cannot be paired from here or the window
    /// already presents a sheet or an alert; the store's one reason says
    /// which, and the card writes it under the button as well as into the
    /// tooltip — a dimmed button with its explanation a hover away leaves
    /// a reader with nothing to read.
    ///
    /// On a Mac just found it fills the card and is drawn large: it is the
    /// one thing that card is for. Beside a pending card's code it is the
    /// small button a row's verbs are.
    private func pairButton(fillsCard: Bool) -> some View {
        VStack(spacing: 4) {
            Button {
                if let peer = store.snapshot.physicalPeers.first(where: {
                    $0.id == card.discoveryID
                }) {
                    store.beginPairing(with: peer)
                }
            } label: {
                Text("Pair…")
                    .frame(maxWidth: fillsCard ? .infinity : nil)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(fillsCard ? .large : .small)
            .disabled(store.connectDisabledReason(for: card) != nil)
            .rotorFSHelp(store.connectDisabledReason(for: card))
            .accessibilityLabel("Pair with \(card.displayName)")
            .accessibilityHint("Shows the pairing code to compare before you pair with \(card.displayName).")
            .accessibilityIdentifier("connect-mac-\(card.id)")
            if let reason = store.connectDisabledReason(for: card) {
                RotorFSReportText(sentence: reason, mac: card.displayName,
                    route: .init(card.route?.title), showsCode: false)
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

    /// The header over a paired Mac's folders, and Connect All beside it
    /// while two or more of them could be opened and none is: the first
    /// thing to do with a Mac just paired, without a press per folder.
    private var foldersHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            RotorFSCardCaption(foldersCaption)
            Spacer(minLength: 0)
            if offersConnectAll {
                Button("Connect All") {
                    for row in card.folders where row.offersConnect {
                        store.connect(row, of: card)
                    }
                }
                .controlSize(.small)
                // The reason a row's Connect gives, as the tooltip and,
                // for VoiceOver, in place of what the press would do.
                .disabled(store.folderConnectDisabledReason != nil)
                .rotorFSHelp(store.folderConnectDisabledReason)
                .accessibilityLabel(
                    "Connect all folders on \(card.displayName)")
                .accessibilityHint(
                    store.folderConnectDisabledReason
                        .map(RotorFSReportCode.display)
                        ?? "Opens each folder in Finder.")
                .accessibilityIdentifier("connect-all-\(card.id)")
            }
        }
    }

    /// Whether Connect All has something to say that a row's Connect does
    /// not: at least two folders to open, and none open or on its way.
    private var offersConnectAll: Bool {
        Self.offersConnectAll(card)
    }

    static func offersConnectAll(_ card: RotorFSMacCardPresentation) -> Bool {
        card.kind == .trusted &&
            card.folders.filter(\.offersConnect).count >= 2 &&
            !card.folders.contains {
                $0.occupiesSessionOrVolume || $0.isPending
            }
    }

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
                        .transition(.rotorFSArrival(reduceMotion))
                    if row.id != card.folders.last?.id {
                        Divider()
                    }
                }
            }
            // A folder the other Mac starts or stops sharing is seen to
            // arrive and to go, rather than the list jumping a row.
            .animation(
                reduceMotion ? nil : .smooth(duration: 0.3),
                value: card.folders.map(\.id))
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
    /// spell, `WWW · WWW`, measures 239 pt of the 244 pt of content the
    /// narrower panel leaves, so the card takes the view unscaled and the
    /// code keeps one size across the two surfaces.
    @ViewBuilder
    private var pairingCodePlate: some View {
        if let code = card.pairingCode {
            VStack(spacing: 4) {
                // What to do with the code, said where the code is. The
                // code's own label says "Pairing code".
                Text(Self.pairingCodeCaption)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                RotorFSMapPairingCodeText(code: code)
                    // The sheet is one per window and identifies its code
                    // by name; the window has a panel per Mac, so the
                    // card's code is identified by that Mac.
                    .accessibilityIdentifier("pairing-code-\(card.id)")
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            // A plate under the code and its instruction, the width of
            // the card's content: the widest code is measured against
            // that width, so the plate takes none of it.
            .background(
                .quaternary.opacity(0.6),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

// MARK: - No other Mac

/// The dashed card under the sidebar's Other Macs while none has appeared.
struct RotorFSOtherMacsPlaceholder: View {
    /// What the list of trusted Macs — where the cards come from — says of
    /// itself when the Agent could not describe it, from the same model
    /// rule the menu's placeholder row reads. With it nil the card is the
    /// first-run invitation; with it set the list has no ground to say no
    /// other Mac is known, so the outage takes the invitation's place
    /// rather than the two surfaces contradicting each other on one
    /// snapshot.
    var outage: String?
    let isLooking: Bool
    /// Why the last Thunderbolt scan could not report, when it could not.
    /// Without it a failed scan would leave the card claiming RotorFS is
    /// still looking, forever and with no reason anywhere.
    var scanFailure: String?
    /// macOS has not been told to allow background sharing. Nothing was
    /// read and nothing failed, so the card neither invites a pairing nor
    /// reports an outage: a Mac paired for months whose switch was turned
    /// off lands here too, and This Mac's checklist asks for the step.
    var awaitsSetup = false
    /// Set while setup waits on Local Network permission: the scan's
    /// warning line then gets the checklist item's own button under it,
    /// since this is the card the person looks at when pairing.
    var localNetworkStore: RotorFSUIStore?

    /// The list is trustworthy, so the card may invite and may say it is
    /// still looking.
    private var isKnownEmpty: Bool { outage == nil && !awaitsSetup }

    var body: some View {
        VStack(spacing: 12) {
            words
            // Outside the combined element, so VoiceOver reaches it as a
            // button of its own.
            if scanFailure != nil, let localNetworkStore {
                RotorFSSetupRemedyButton(
                    remedy: .openLocalNetworkSettings,
                    store: localNetworkStore)
                    .accessibilityIdentifier("mac-column-scan-remedy")
            }
        }
        .padding(EdgeInsets(top: 18, leading: 6, bottom: 10, trailing: 6))
        .frame(maxWidth: .infinity)
        // A slot with no Mac in it: dashed, and with no picture, which is
        // what makes it recede. Its words are what a first run reads, so
        // they keep their contrast rather than fade. As wide as the
        // sidebar.
        .rotorFSCard(isDashed: true)
    }

    private var words: some View {
        VStack(spacing: 12) {
            Image(systemName: "cable.connector")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(
                    .quaternary,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityHidden(true)
            Group {
                if awaitsSetup {
                    Text("Other computers")
                } else {
                    RotorFSReportText(sentence: outage ?? "Pair another Mac")
                }
            }
                .font(.title3.weight(.semibold))
            Text(awaitsSetup
                ? RotorFSUISnapshot.macsAwaitingSetupLine
                : isKnownEmpty
                ? "Join two Mac computers with a Thunderbolt cable and run RotorFS on both. The other Mac appears here on its own."
                : "Paired computers stay paired. This list returns when RotorFS can read it again.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let scanFailure, !awaitsSetup {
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
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mac-column-placeholder")
    }
}

extension RotorFSMacCardPresentation {
    /// `accessibilitySummary` as VoiceOver reads a card or a menu row,
    /// ending in the pairing code, spelled out, where the card draws one:
    /// a Mac not paired yet, or a pairing still under way.
    var spokenSummary: Text {
        // A paired Mac's card draws no code, so it speaks none: the code
        // is read where it is drawn, in the Mac's details.
        guard kind != .trusted, let pairingCode else {
            return Text(accessibilitySummary)
        }
        return Text("\(Text(accessibilitySummary)), pairing code \(RotorFSPairingCode.spoken(pairingCode))")
    }
}
