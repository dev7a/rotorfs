import SwiftUI

/// The Trust sheet for a Mac found on the cable: both Macs, the cable
/// between them, and the six-character code both of them show. Discovery
/// is symmetric, so the code is on both cards before anyone presses Trust;
/// this sheet verifies the pair, it does not approve anything. There is
/// nothing to type.
struct RotorFSPairingSheet: View {
    static let width: CGFloat = 560
    /// The least the sheet is: what the code, its instruction and the
    /// buttons take, so the sheet is the size of what it says. It was 70 pt
    /// taller, which was blank between the last line and the buttons.
    static let height: CGFloat = 360
    /// The sheet never grows past this, so a window at its 600 pt minimum
    /// still draws the whole of it. Expanding the fingerprints is the one
    /// thing that adds height, and they are laid side by side to stay
    /// under it rather than pushing the title and the buttons off both
    /// ends of the window. Where content does want more than the cap — a
    /// long Agent failure under the expanded fingerprints — the well
    /// scrolls, so the title and the buttons keep their pixels.
    static let maximumHeight: CGFloat = 560

    /// The state the sheet was presented on. The store's current state
    /// draws while it has one; this value carries the sheet through its
    /// dismissal once the store has cleared it.
    let state: RotorFSPairingSheetState
    @Bindable var store: RotorFSUIStore
    @State private var showsFingerprints: Bool

    /// `showsFingerprints` opens the sheet expanded, which is how the
    /// render tests reach that state; the sheet itself always opens with
    /// the fingerprints closed.
    init(
        state: RotorFSPairingSheetState, store: RotorFSUIStore,
        showsFingerprints: Bool = false
    ) {
        self.state = state
        _store = Bindable(wrappedValue: store)
        _showsFingerprints = State(initialValue: showsFingerprints)
    }

    var body: some View {
        let state = store.pairing ?? state
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(state.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(state.message(
                    localDisplayName: store.snapshot.localDisplayName))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 22, leading: 24, bottom: 0, trailing: 24))

            // The well scrolls, so content the cap cannot fit — a long
            // Agent failure under the expanded fingerprints — takes the
            // height from the well rather than from the title and the
            // buttons, which the cap would otherwise cut off both ends.
            ScrollView {
                VStack(spacing: 14) {
                    RotorFSMapPairGlyphs(
                        localModelCode: store.snapshot.identity?.hardwareModel,
                        peerModelCode: state.peer.hardwareModel)
                    RotorFSMapPairingCodeText(code: state.code)
                    linkLine(state)
                    phaseLine(state)
                    // What the trust lets both Macs do, withheld while the
                    // line above it is a failure: the failure and its
                    // recovery are the message then, and this sentence
                    // under them reads as part of it rather than as the
                    // standing explanation it is.
                    if state.showsConsequence {
                        Text(RotorFSPairingSheetState.consequence)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    fingerprints(state)
                }
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(
                    top: 20, leading: 24, bottom: 20, trailing: 24))
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: .infinity, alignment: .top)

            footer(state)
                .padding(EdgeInsets(top: 0, leading: 20, bottom: 18, trailing: 20))
        }
        .frame(width: Self.width)
        .frame(minHeight: Self.height, maxHeight: Self.maximumHeight)
        .accessibilityIdentifier("pairing-sheet")
    }

    /// Which cable this pairing runs over, said only where there is more
    /// than one of them and only while the pairing is still live: with a
    /// Mac on both of this Mac's Thunderbolt ports the sheet is one port's,
    /// and the line names it. A sheet whose Mac has gone, or whose trust
    /// failed, has its own message to give instead.
    @ViewBuilder
    private func linkLine(_ state: RotorFSPairingSheetState) -> some View {
        switch state.phase {
        case .ready, .trusting, .waitingForPeer:
            if let line = state.linkLine {
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pairing-link-line")
            }
        case .peerDisappeared, .failed:
            EmptyView()
        }
    }

    /// The sentence under the code: how to check it, or what has happened
    /// to the Mac or to the request.
    @ViewBuilder
    private func phaseLine(_ state: RotorFSPairingSheetState) -> some View {
        switch state.phase {
        case .ready:
            // With a code, how to check it; without one, why there is none
            // yet and where to look, so the sheet never asks the user to
            // compare a code that is not there.
            if let instruction = state.codeInstruction {
                Text(instruction)
                    .font(.body)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let notice = state.codeUnavailableNotice {
                RotorFSReportText(sentence: notice, mac: state.peer.displayName, route: .thunderbolt)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pairing-code-notice")
            }
        case .trusting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text("Pairing…")
                    .font(.body)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("pairing-progress")
        case .waitingForPeer:
            // The wait is a person's, not a machine's, so the line keeps
            // the comparison in front of both of them: the same code is on
            // the other Mac's sheet until it is answered.
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(state.waitingNotice)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("pairing-waiting")
        case .peerDisappeared:
            Label {
                RotorFSReportText(sentence: state.disappearedNotice, mac: state.peer.displayName)
                    .font(.body)
            } icon: {
                Image(systemName: "cable.connector.slash")
                    .foregroundStyle(.orange)
            }
            .accessibilityIdentifier("pairing-peer-disappeared")
        case .failed(let error):
            RotorFSActionErrorView(error: error, mac: state.peer.displayName, route: .thunderbolt)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("pairing-error")
        }
    }

    /// The two fingerprints, one click away. A plain VStack behind a
    /// button, not a DisclosureGroup: macOS 27 accessibility recursively
    /// resolves a DisclosureGroup nested in a grouped Form.
    @ViewBuilder
    private func fingerprints(_ state: RotorFSPairingSheetState) -> some View {
        Button {
            showsFingerprints.toggle()
        } label: {
            Label("Fingerprints", systemImage: showsFingerprints
                ? "chevron.down" : "chevron.right")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityValue(showsFingerprints ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("pairing-fingerprints-toggle")
        if showsFingerprints {
            // Side by side, not stacked: two four-line grids one above the
            // other grew the sheet past the window, which clipped its
            // title and its buttons. Each column takes half the well, and
            // a 4×4 hex line is 19 monospaced characters, which fits.
            HStack(alignment: .top, spacing: 16) {
                RotorFSFingerprintRow(
                    state.peer.fingerprint,
                    // Side by side, "Fingerprint" beside "This Mac" does
                    // not say whose the other one is; the Mac's own name
                    // does, which is what the row's title is for.
                    title: state.peer.displayName,
                    accessibilityLabel:
                        "\(state.peer.displayName) identity fingerprint \(state.peer.fingerprint)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let local = state.localFingerprint {
                    RotorFSFingerprintRow(
                        local, title: "This Mac",
                        accessibilityLabel:
                            "This Mac's identity fingerprint \(local)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                .quaternary,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityIdentifier("pairing-fingerprints")
        }
    }

    /// Cancel and Trust; a Mac that left the cable leaves only Close,
    /// since there is nothing left to cancel; a failure offers Try Again. Cancel stays live while trusting and while
    /// the other Mac's person decides: the store cancels the Agent call,
    /// which stops at its next checkpoint, drops this Mac's half of the
    /// transaction, and stops asking after the request — which is what
    /// retires it over there, since the other Mac withdraws a request
    /// nobody has polled for fifteen seconds rather than leaving its
    /// sheet up for the whole lifetime. Trust stays on the sheet through
    /// both, disabled — `canTrust` is true in the ready phase alone.
    private func footer(_ state: RotorFSPairingSheetState) -> some View {
        HStack(spacing: 10) {
            Spacer()
            Button(state.phase == .peerDisappeared ? "Close" : "Cancel") {
                store.cancelPairing()
            }
            .keyboardShortcut(.cancelAction)
            switch state.phase {
            case .ready, .trusting, .waitingForPeer:
                Button("Pair") { store.trust() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canTrust)
                    .accessibilityIdentifier("pairing-trust")
            case .peerDisappeared:
                EmptyView()
            case .failed:
                Button("Try Again") { store.retryPairing() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("pairing-retry")
            }
        }
    }
}

/// The decision sheet, on the Mac the other one is asking to trust: the same
/// two Macs, the same cable, the same code as the Trust sheet, and the same
/// question. Nothing is active while it is up — the other Mac's Trust sheet
/// is open on the same code, and neither epoch commits until this one is
/// answered — so Trust here is the press that completes the pair and Don't
/// Trust aborts it on both Macs.
struct RotorFSTrustRequestSheet: View {
    /// The Trust sheet's own size: the same drawing, so a sheet that
    /// followed the other Mac's would not change shape on screen.
    static let width: CGFloat = RotorFSPairingSheet.width
    static let height: CGFloat = RotorFSPairingSheet.height
    static let maximumHeight: CGFloat = RotorFSPairingSheet.maximumHeight

    let request: RotorFSTrustRequestState
    @Bindable var store: RotorFSUIStore
    @State private var showsFingerprints: Bool

    /// `showsFingerprints` opens the sheet expanded, which is how the
    /// render tests reach that state; the sheet itself always opens with
    /// the fingerprints closed.
    init(
        request: RotorFSTrustRequestState, store: RotorFSUIStore,
        showsFingerprints: Bool = false
    ) {
        self.request = request
        _store = Bindable(wrappedValue: store)
        _showsFingerprints = State(initialValue: showsFingerprints)
    }

    var body: some View {
        // Status is what knows whether the volume the refusal names is
        // still on disk, so the sheet draws the request status carries
        // now and falls back to the one it was raised on, which is what
        // carries it through its own dismissal.
        let request = store.pendingTrustRequests.first {
            $0.trustID == request.trustID
        } ?? request
        return VStack(spacing: 0) {
            // The title asks the question and needs no second line under
            // it: the sentence that would sit there is the one about the
            // code, which belongs under the code itself.
            Text(request.title)
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(
                    top: 22, leading: 24, bottom: 0, trailing: 24))

            // The well scrolls for the same reason the Trust sheet's does:
            // the expanded fingerprints take their height from it rather
            // than from the title and the buttons.
            ScrollView {
                VStack(spacing: 14) {
                    RotorFSMapPairGlyphs(
                        localModelCode: store.snapshot.identity?.hardwareModel,
                        peerModelCode: request.hardwareModel)
                    RotorFSMapPairingCodeText(code: request.code)
                    Text(request.message)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("trust-request-message")
                    // What trusting lets both Macs do: the Trust sheet's
                    // own sentence, since it is one trust and there is one
                    // description of it.
                    Text(RotorFSPairingSheetState.consequence)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    // The one thing in the way of the press, under the
                    // consequence and above the fingerprints, where the
                    // reader meets it before the disclosure rather than
                    // below two columns of hexadecimal: what this Mac
                    // still holds from the previous trust, and the eject
                    // that gives Trust back.
                    if let refusal = request.refusal {
                        RotorFSActionErrorView(error: refusal, mac: request.displayName, route: .thunderbolt)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("trust-request-refusal")
                    }
                    fingerprints
                }
                .frame(maxWidth: .infinity)
                .padding(EdgeInsets(
                    top: 20, leading: 24, bottom: 20, trailing: 24))
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: .infinity, alignment: .top)

            footer(request)
                .padding(EdgeInsets(
                    top: 0, leading: 20, bottom: 18, trailing: 20))
        }
        .frame(width: Self.width)
        .frame(minHeight: Self.height, maxHeight: Self.maximumHeight)
        .accessibilityIdentifier("trust-request-sheet")
    }

    /// The two fingerprints, one click away, laid out as the Trust sheet
    /// lays them: a plain VStack behind a button, and two columns rather
    /// than two stacked grids.
    @ViewBuilder
    private var fingerprints: some View {
        Button {
            showsFingerprints.toggle()
        } label: {
            Label("Fingerprints", systemImage: showsFingerprints
                ? "chevron.down" : "chevron.right")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityValue(showsFingerprints ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("trust-request-fingerprints-toggle")
        if showsFingerprints {
            HStack(alignment: .top, spacing: 16) {
                RotorFSFingerprintRow(
                    request.peerFingerprint,
                    title: request.displayName,
                    accessibilityLabel:
                        "\(request.displayName) identity fingerprint \(request.peerFingerprint)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                RotorFSFingerprintRow(
                    request.localFingerprint, title: "This Mac",
                    accessibilityLabel:
                        "This Mac's identity fingerprint \(request.localFingerprint)")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                .quaternary,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityIdentifier("trust-request-fingerprints")
        }
    }

    /// Decline, Later and Pair. Nothing is the default: this sheet
    /// can come up while the reader is typing in another app, and a
    /// Return meant for that app must not pair with a Mac whose code nobody
    /// has read. Pair is a click, after the comparison. Later is the
    /// sheet's cancel — Escape as well — and answers nothing: the request
    /// stays pending on the badge, the card and the menu bar, and this
    /// window does not raise it again on its own. Neither answer asks
    /// anything further — the sheet showed the code and said what a
    /// mismatch means, which is the confirmation an alert would repeat.
    ///
    /// Decline sits at the leading edge, away from Pair, and says so
    /// in red. `ButtonRole.destructive` colours a menu
    /// item and an alert's button and nothing else on macOS, and this is
    /// the app's one destructive verb that runs on the first click, ten
    /// points from the default one, so the label is tinted outright rather
    /// than left to the role.
    ///
    /// `Pair` is withheld while a volume from this Mac's previous trust
    /// with the same Mac is still mounted here: the Agent refuses that
    /// answer, and the sheet says so above rather than offering a press
    /// that cannot succeed. `Decline` is never withheld — refusing
    /// asks nothing of the mount table.
    private func footer(
        _ request: RotorFSTrustRequestState
    ) -> some View {
        HStack(spacing: 10) {
            Button("Decline", role: .destructive) {
                Task { await store.declineTrustRequest(request) }
            }
            .foregroundStyle(.red)
            .accessibilityIdentifier("trust-request-decline")
            Spacer()
            Button("Later") { store.postponeTrustRequest(request) }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("trust-request-not-now")
            Button("Pair") { Task { await store.approveTrustRequest(request) } }
                .disabled(!request.canApprove)
                .rotorFSHelp(request.refusal?.message)
                .accessibilityIdentifier("trust-request-approve")
        }
    }
}

/// The two Macs joined by the cable: their 64 pt pictures either side of
/// a line in the link's cable colours, cyan to violet, with the bolt in
/// the middle.
struct RotorFSMapPairGlyphs: View {
    let localModelCode: String?
    let peerModelCode: String?
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        HStack(spacing: 0) {
            RotorFSMacPicture(modelCode: localModelCode, size: 64)
            ZStack {
                Capsule()
                    .fill(LinearGradient(
                        colors: colors.cable,
                        startPoint: .leading, endPoint: .trailing))
                    .frame(height: 4)
                RotorFSPairingLinkNode()
            }
            .frame(width: 96)
            RotorFSMacPicture(modelCode: peerModelCode, size: 64)
        }
        .padding(.top, 6)
        .accessibilityHidden(true)
    }
}

extension RotorFSPairingCode {
    /// A canonical code ("7K2F9Q") as VoiceOver says it: character by
    /// character, group by group, rather than its display form, whose
    /// separator VoiceOver would read too. The code is compared aloud, and
    /// "7K2" would otherwise be read as a number. Every view that shows a
    /// code labels it with this.
    static func spoken(_ code: String) -> Text {
        let first = String(code.prefix(3)), second = String(code.dropFirst(3))
        return Text("\(Text(first).speechSpellsOutCharacters()), \(Text(second).speechSpellsOutCharacters())")
    }
}

/// "7K2 · F9Q" in 34 pt rounded semibold, the separator dimmed so the two
/// triplets read as two groups; a dash while this Mac has no identity to
/// derive the code from. `code` is canonical ("7K2F9Q").
struct RotorFSMapPairingCodeText: View {
    let code: String?

    var body: some View {
        text
            .font(.system(size: 34, weight: .semibold, design: .rounded)
                .monospacedDigit())
            .tracking(2)
            .accessibilityLabel(code.map {
                Text("Pairing code \(RotorFSPairingCode.spoken($0))")
            } ?? Text("Pairing code unavailable"))
            .accessibilityIdentifier("pairing-code")
    }

    private var text: Text {
        guard let code else {
            return Text("—").foregroundStyle(.secondary)
        }
        let display = RotorFSPairingCode.display(code)
        let groups = display.split(separator: " \u{00B7} ", maxSplits: 1)
        guard groups.count == 2 else { return Text(display) }
        let separator = Text(" \u{00B7} ").foregroundStyle(.tertiary)
        return Text("\(Text(String(groups[0])))\(separator)\(Text(String(groups[1])))")
    }
}

/// The node in the middle of the sheet's cable: a disc in the cable's
/// colours wearing the bolt, in a soft ring.
private struct RotorFSPairingLinkNode: View {
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        ZStack {
            Circle()
                .fill(colors.cableMiddle)
                .opacity(0.18)
                .frame(width: 48, height: 48)
            Circle()
                .fill(LinearGradient(
                    colors: colors.cable,
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 36, height: 36)
            Image(systemName: "bolt.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(colors.nodeGlyph)
        }
        .frame(width: 48, height: 48)
    }
}
