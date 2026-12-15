import SwiftUI

/// The top of the Connections view's sidebar: this Mac, its setup, and the
/// folders it shares. The body is the checklist until every setup item is
/// done, and the list of shared folders from then on. Folders already
/// shared keep sharing while the checklist is up; their rows wait for
/// setup to finish. Until the service has answered for the first time the
/// card is its header alone, reading Checking…. The sidebar scrolls once
/// it is taller than the window.
/// Share Folder… is not on the card: it is the window's toolbar item, on
/// every page, as ⌘N is.
///
/// It is also where the window says the service is in trouble. The
/// Connections view has no notice of its own — service trouble belongs in the
/// checklist — so a service that answers and then reports an inventory it
/// could not read leaves the Background sharing item unfinished with that
/// text as its detail and a Try Again under it.
struct RotorFSThisMacCard: View {
    /// What the "Shared from this Mac" list says when the inventory is
    /// current and empty; the same words reach the accessibility summary.
    static let emptySharingLine = "Folders you share appear here."
    /// The offer to turn notifications on, in the card that says it. The
    /// App asks macOS for nothing at launch, so this row and the Settings
    /// switch are where the request starts; the ellipsis is the promise
    /// that a system alert follows the press.
    static let notificationsOfferTitle = "Turn on notifications"
    static let notificationsOfferDetail =
        "RotorFS notifies you when another Mac asks to pair with this one or a connection is interrupted."
    static let notificationsOfferButton = "Turn On…"
    /// The first thing a first run reads, over the checklist: what to do,
    /// and the one thing about RotorFS a window cannot show — that closing
    /// it stops nothing.
    static let welcomeTitle = "Welcome to RotorFS"
    static let welcomeDetail =
        "Set up this Mac, then join another with a Thunderbolt cable. RotorFS stays in the menu bar and keeps sharing after you close this window."
    /// Under the checklist on a Mac that shares folders: the list is not
    /// drawn during setup, and this says the folders are still served.
    static let sharingContinuesLine =
        "Your folders stay shared during setup."
    @Bindable var store: RotorFSUIStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let checklist = store.setupChecklist
        VStack(alignment: .leading, spacing: 14) {
            header(checklist)
            switch checklist.mode {
            case .checking:
                // The header's Checking… is the whole of it: nothing is
                // known yet, so nothing else is drawn.
                EmptyView()
            case .checklist:
                if showsWelcome(checklist) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Self.welcomeTitle)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text(Self.welcomeDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("this-mac-welcome")
                }
                RotorFSCardCaption(checklist.caption)
                RotorFSSetupChecklistView(checklist: checklist, store: store)
                if !store.snapshot.shares.isEmpty {
                    Text(Self.sharingContinuesLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("this-mac-sharing-continues")
                }
            case .ready:
                RotorFSCardCaption(checklist.caption)
                sharing
            }
            // Under the checklist and under the shared folders alike: a
            // Mac already sharing folders and connecting to others is
            // exactly the one an interruption notification is for. It is
            // not a setup item for the same reason — see
            // `offersNotificationAuthorization`. Not while the card is
            // still checking, which draws its header and nothing else.
            if checklist.mode != .checking,
               store.snapshot.offersNotificationAuthorization {
                Divider()
                RotorFSNotificationsOfferRow(store: store)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary(checklist))
        .accessibilityIdentifier("this-mac-card")
    }

    /// A Mac being set up for the first time: the checklist is the card,
    /// no Mac has ever been paired, no folder is shared, and RotorFS is
    /// not merely finishing an update, after which the card shows the
    /// checklist on a Mac that has been in use for months. The checklist
    /// is not the card until the service has answered once, so a launch
    /// never opens on the welcome before the pairings have been read. A
    /// Mac found on the cable and not paired yet changes nothing: the
    /// second Mac of a pair is set up with the first already plugged in.
    private func showsWelcome(_ checklist: RotorFSSetupChecklist) -> Bool {
        Self.showsWelcome(
            checklist, isInUse: store.snapshot.hasEverTrustedAMac ||
                !store.snapshot.shares.isEmpty ||
                store.macCards.contains { $0.kind != .discovered })
    }

    /// `isInUse`: this Mac has paired with another or shares a folder.
    static func showsWelcome(
        _ checklist: RotorFSSetupChecklist, isInUse: Bool
    ) -> Bool {
        checklist.mode == .checklist && !checklist.headlineIsUpdating &&
            !isInUse
    }

    /// The sidebar's header: the glyph, then a text column whose first line
    /// carries the name with the setup headline at its edge, and whose
    /// second line is the words "This Mac".
    private func header(_ checklist: RotorFSSetupChecklist) -> some View {
        HStack(spacing: 12) {
            RotorFSMacPicture(
                modelCode: store.snapshot.identity?.hardwareModel)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 12) {
                    Text(store.snapshot.localDisplayName ?? "This Mac")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        // Two lines rather than a truncation, as on a
                        // Mac's card: the default name ends in the model.
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    RotorFSSetupHeadlineView(checklist: checklist)
                        .accessibilityIdentifier("this-mac-headline")
                }
                Text("This Mac")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The "Shared from this Mac" list, or the one line that stands in for
    /// it. An inventory still loading, or one the Agent could not read, is
    /// not an empty one — the card and the menu decide that by the same
    /// rule, so neither can call an outage "no folders".
    @ViewBuilder
    private var sharing: some View {
        if let placeholder = store.snapshot.sharesPlaceholder(
            empty: Self.emptySharingLine) {
            RotorFSReportText(sentence: placeholder)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(store.snapshot.shares) { share in
                    RotorFSShareRowView(
                        share: share, style: .card, store: store)
                        .transition(.rotorFSArrival(reduceMotion))
                    if share.id != store.snapshot.shares.last?.id {
                        Divider()
                    }
                }
            }
            // A folder just shared is seen to arrive, and one removed to
            // go, rather than the list jumping a row.
            .animation(
                reduceMotion ? nil : .smooth(duration: 0.3),
                value: store.snapshot.shares.map(\.id))
        }
    }

    private func accessibilitySummary(
        _ checklist: RotorFSSetupChecklist
    ) -> String {
        var parts = [store.snapshot.localDisplayName ?? "This Mac",
                     "this Mac", checklist.headline]
        if checklist.mode == .ready {
            // The same rule as the visible list: an inventory still loading
            // or unavailable is not "0 folders shared".
            if let placeholder = store.snapshot.sharesPlaceholder(
                empty: Self.emptySharingLine) {
                parts.append(placeholder)
            } else {
                let count = store.snapshot.shares.count
                parts.append(count == 1 ? "1 folder shared" : "\(count) folders shared")
            }
        } else if checklist.mode == .checklist,
                  !store.snapshot.shares.isEmpty {
            parts.append(Self.sharingContinuesLine)
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Setup

/// What the checklist amounts to, in a dot and a word: orange while the
/// card body is the checklist itself, green once every item is done, and
/// gray while RotorFS is checking or finishing an update. The card's
/// header wears it, and so does Settings'
/// Status pane, from the one model, so no two surfaces can name the same
/// setup differently.
struct RotorFSSetupHeadlineView: View {
    let checklist: RotorFSSetupChecklist

    var body: some View {
        HStack(spacing: 6) {
            RotorFSCardStatusDot(tint: tint)
            Text(checklist.headline)
                .font(.subheadline)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// Orange while something waits on the user, green once every item is
    /// done, and gray otherwise: RotorFS is checking or finishing an
    /// update, neither ready nor in trouble.
    private var tint: Color {
        if checklist.headlineNeedsUser { return .orange }
        return checklist.allDone ? .green : .gray
    }
}

/// The three setup items: a green check, a grey clock, or an orange
/// warning triangle, the item's words, and its remedy inline.
struct RotorFSSetupChecklistView: View {
    let checklist: RotorFSSetupChecklist
    @Bindable var store: RotorFSUIStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(checklist.items) { item in
                RotorFSSetupItemRow(item: item, store: store)
                if item.id != checklist.items.last?.id {
                    Divider()
                }
            }
        }
        .accessibilityIdentifier("setup-checklist")
    }
}

private struct RotorFSSetupItemRow: View {
    let item: RotorFSSetupChecklistItem
    @Bindable var store: RotorFSUIStore

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint)
                    .frame(width: 22, height: 22)
                Image(systemName: item.systemImage)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.body)
                if !item.isDone {
                    Text(item.kind.purpose)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // A code beside a step that has failed, and not beside
                // one that is merely not done yet.
                RotorFSReportText(
                    sentence: item.detail, showsCode: item.state == .failed)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let remedy = item.remedy {
                    RotorFSSetupRemedyButton(remedy: remedy, store: store)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.isDone
            ? "\(item.title), \(item.detail)"
            : "\(item.title), \(item.kind.purpose) \(item.detail)")
        .accessibilityIdentifier("setup-item-\(item.kind.rawValue)")
    }

    private var tint: Color {
        switch item.state {
        case .done: return .green
        case .pending, .updating: return .gray
        case .needsApproval, .failed: return .orange
        }
    }
}

/// The offer to turn notifications on, drawn from the setup row's parts
/// without being one of its items. Its mark is neither green, grey nor
/// orange: those three mean done, in progress and needs attention, and an
/// offer is none of them — a warning triangle here would nag about
/// something optional, and a clock would say RotorFS was busy with it. An
/// accent circle with a bell says what it is instead.
private struct RotorFSNotificationsOfferRow: View {
    @Bindable var store: RotorFSUIStore

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(.tint)
                    .frame(width: 22, height: 22)
                Image(systemName: "bell.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(RotorFSThisMacCard.notificationsOfferTitle)
                    .font(.body)
                Text(RotorFSThisMacCard.notificationsOfferDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(RotorFSThisMacCard.notificationsOfferButton) {
                    store.requestNotificationAuthorization()
                }
                .controlSize(.small)
                .disabled(store.isRequestingNotificationAuthorization)
                .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "\(RotorFSThisMacCard.notificationsOfferTitle), \(RotorFSThisMacCard.notificationsOfferDetail)")
        .accessibilityIdentifier("notifications-offer")
    }
}

/// Open System Settings…, Try Again or Reset RotorFS…, as the item's remedy
/// says; the model chose the remedy, the button only dispatches it.
///
/// The checklist item is not the only place a remedy is offered: a folder
/// row whose Connect was refused for a setup reason draws this same button
/// under its attention line, and the menu bar's notice draws it while
/// Finder integration is off, so each opens the same pane through the same
/// call rather than describing it in one place and pressing it in another.
struct RotorFSSetupRemedyButton: View {
    let remedy: RotorFSSetupRemedy
    @Bindable var store: RotorFSUIStore
    /// The menu's `openRotorFS()`, where this button is drawn on a menu
    /// row or in its notice; nil on the card, which is already inside that
    /// window, and nil again in Settings' Status pane, which is not — it
    /// draws the checklist items itself.
    ///
    /// That distinction is the whole of the rule. On the macOS that cannot
    /// open the File System Extensions pane directly, the remedy opens
    /// Login Items instead and writes the rest of the instruction onto
    /// This Mac's checklist item, so the press finishes wherever those
    /// items are drawn — the card or the Status pane. The menu draws
    /// neither, which is why the window comes
    /// first there, for the reason Forget Connection… opens it: the
    /// sentence would otherwise land where nobody is looking.
    var openWindow: (() -> Void)?
    /// Reset RotorFS… asks in the RotorFS window's alert, so a press from
    /// Settings' Status pane, which is not that window, brings it up first.
    @Environment(\.openWindow) private var openSceneWindow

    var body: some View {
        Button(remedy.title) { perform() }
            .controlSize(.small)
            .disabled(isDisabled)
    }

    private var isDisabled: Bool {
        switch remedy {
        case .refresh: return store.isRefreshing
        case .resetConfiguration:
            return store.windowModalActionReason != nil
        default: return false
        }
    }

    private func perform() {
        if remedy == .resetConfiguration, openWindow == nil {
            openSceneWindow(id: RotorFSSceneID.management)
        }
        openWindow?()
        switch remedy {
        case .openLoginItemsSettings:
            store.openLoginItemsSettings()
        case .openFileSystemExtensionsSettings:
            store.openFileSystemExtensionsSettings()
        case .openLocalNetworkSettings:
            store.openLocalNetworkSettings()
        case .refresh:
            Task { await store.refresh() }
        case .retryIdentity:
            store.retryIdentity()
        case .resetConfiguration:
            store.beginConfigurationReset()
        }
    }
}
