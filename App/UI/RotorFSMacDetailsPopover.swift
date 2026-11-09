import SwiftUI

/// What a trusted Mac's card does not have room for, behind its "…"
/// button: when the trust began and over what, the pairing code, how many
/// of its folders are open, both fingerprints, and Remove Trust…. The
/// popover never disconnects anything; ejecting a folder in Finder does.
struct RotorFSMacDetailsPopover: View {
    static let width: CGFloat = 360

    let card: RotorFSMacCardPresentation
    @Bindable var store: RotorFSUIStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            VStack(alignment: .leading, spacing: 0) {
                if let code = card.pairingCode,
                   let display = card.pairingCodeDisplay {
                    detailRow("Pairing code") {
                        RotorFSCopyableValue(
                            display, canonical: code,
                            copy: "Copy Pairing Code",
                            spoken: RotorFSPairingCode.spoken(code))
                    }
                    Divider()
                }
                detailRow("Folders open") {
                    // What a live route is carrying, not every volume of
                    // this Mac still in Finder: the route above says the
                    // same thing, so the two cannot disagree.
                    Text("\(card.route?.openFolders ?? 0) of \(card.folders.count)")
                        .font(.callout.monospacedDigit())
                        .accessibilityIdentifier("mac-details-folders-open")
                }
                if let fingerprint = card.fingerprint {
                    Divider()
                    RotorFSFingerprintRow(
                        fingerprint,
                        accessibilityLabel:
                            "\(card.displayName) identity fingerprint \(fingerprint)")
                        .padding(.vertical, 8)
                }
                if let local = store.snapshot.identity?.fingerprint {
                    Divider()
                    RotorFSFingerprintRow(
                        local, title: "This Mac",
                        accessibilityLabel:
                            "This Mac's identity fingerprint \(local)")
                        .padding(.vertical, 8)
                }
            }
            footer
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 12, trailing: 16))
        .frame(width: Self.width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Details for \(card.displayName)")
        .accessibilityIdentifier("mac-details-popover")
    }

    private var header: some View {
        HStack(spacing: 12) {
            RotorFSMacPicture(modelCode: card.hardwareModel)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let fasterLink = card.fasterLinkLine {
                    // The route above is what the folders travel, and
                    // this is what is there beside it: the rows' offer,
                    // said of the Mac, naming the folder that "it" would
                    // leave unnamed under a route. A quiet line with no
                    // code, as on the rows.
                    Text(fasterLink)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let moreLinks = card.moreLinksLine {
                    // The same kind of line, for the extra cables a folder
                    // is not using yet: said the same quiet way.
                    Text(moreLinks)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 17))
                .foregroundStyle(card.isOnline
                    ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        }
    }

    /// "Trusted since Mar 14, 2026 · Thunderbolt": the day with its year,
    /// then the route that reaches the Mac now; for a Mac that is away,
    /// when it was last seen, as its card and its Network row say, or
    /// that it is not connected.
    private var subtitle: String {
        let since = card.trustedSince.map {
            "Trusted since \(RotorFSDateText.longDate($0))"
        } ?? "Trusted"
        let lastSeen = card.isOnline ? nil : card.lastSeen.map {
            "Last seen \(RotorFSDateText.lastSeenText($0))"
        }
        let route = card.route?.title ?? lastSeen
            ?? RotorFSMacCardPresentation.notConnectedLine
        return "\(since) · \(route)"
    }

    /// Why Remove Trust… is greyed out for a moment, where it is: a
    /// disabled button with no reason reads as broken.
    private var removeTrustWaitReason: String? {
        if !store.snapshot.trustInventoryState.hasCurrentTruth {
            return "Available once RotorFS has read this Mac\u{2019}s trusted Macs."
        }
        if store.isPerformingServiceAction {
            return "Available once RotorFS finishes the change in progress."
        }
        return nil
    }

    private var trustedMac: RotorFSTrustedMacPresentation? {
        store.snapshot.trustedMacs.first { $0.id == card.trustID }
    }

    private func detailRow<Content: View>(
        _ label: String, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            content()
        }
        .padding(.vertical, 8)
    }

    /// Copy Trust ID and Remove Trust…. Removing trust asks first, in an
    /// alert on the window, so the popover closes as it asks.
    private var footer: some View {
        HStack(spacing: 8) {
            if let trustID = card.trustID {
                Button("Copy Trust ID") {
                    RotorFSPasteboard.copy(trustID.uuidString.lowercased())
                }
                .controlSize(.small)
            }
            Spacer()
            Button("Remove Trust…", role: .destructive) {
                guard let mac = trustedMac else { return }
                dismiss()
                store.beginTrustRevocation(mac)
            }
            .controlSize(.small)
            .tint(.red)
            .disabled(
                trustedMac?.canRemoveTrust != true ||
                    store.isPerformingServiceAction ||
                    !store.snapshot.trustInventoryState.hasCurrentTruth ||
                    store.windowModalActionReason != nil)
            .rotorFSHelp(store.windowModalActionReason ?? removeTrustWaitReason)
            .accessibilityIdentifier("mac-details-remove-trust")
        }
        .padding(.top, 2)
    }
}
