import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Colour

/// The colours the Map draws with, in one place.
///
/// A card has to read lighter than the ground it sits on, and macOS gives
/// no one pair of colours that does it in both appearances: in dark the
/// window is `.background` and the level above it is `.background`'s
/// secondary, while in aqua every background the system offers a window or
/// a page is white or nine steps from it. So each appearance names its own
/// two surfaces, and dark keeps the system pair.
enum RotorFSPalette {
    /// Tiles, cable and node. The accent is the user's theme colour and
    /// nothing else: RotorFS declares no accent of its own (no
    /// `NSAccentColorName`, no AccentColor asset), so under Multicolor this
    /// is the system blue Finder's folders wear and under Graphite the same
    /// grey, the way Finder's folders follow Theme › Color. A `Color`
    /// rather than `.tint`, since the tile's gradient and the cable's fade
    /// both need one.
    static let accent = Color.accentColor

    /// Appearance › Folder color, the global preference Finder's folders
    /// wear (`AppleIconAppearanceTintColor`; absent while it is Automatic).
    /// A sandboxed app reads the global domain, so a folder tile can wear
    /// exactly what Finder's folders do; a name this build does not know,
    /// and Automatic, fall back to the accent, which is what Automatic
    /// means. The drive tiles, the cable and the node stay on the accent:
    /// Finder colours folders, not volumes.
    static let folderColorKey = "AppleIconAppearanceTintColor"

    static func currentFolderColorName() -> String? {
        UserDefaults.standard.string(forKey: folderColorKey)
    }

    static func folderColor(named name: String?) -> Color {
        switch name {
        case "Blue": return .blue
        case "Purple": return .purple
        case "Pink": return .pink
        case "Red": return .red
        case "Orange": return .orange
        case "Yellow": return .yellow
        case "Green": return .green
        case "Graphite": return .gray
        default: return accent
        }
    }

    /// What the Map's columns sit on: the window's own background in dark;
    /// in light a grey named outright, since macOS has none to borrow.
    /// `windowBackgroundColor` and `controlBackgroundColor` are both
    /// #FFFFFF in aqua, and `underPageBackgroundColor` is #F6F6F6 — two
    /// steps from the #F4F4F4 a card's hairline lands on, so ground,
    /// hairline and card all read as one white surface. #EFEFEF tells the
    /// three apart, and stands the white card off its ground the way the
    /// dark card stands off the dark window.
    static func ground(_ scheme: ColorScheme) -> AnyShapeStyle {
        scheme == .dark
            ? AnyShapeStyle(.background)
            : AnyShapeStyle(Color(white: 0.937))
    }

    /// A card's fill, the lighter of the two surfaces either way: the
    /// secondary background level in dark, the control background — white
    /// — in light. The secondary level in aqua is #F9F9F9 whatever the
    /// Map paints under it, a shade off the white a list or a grouped row
    /// takes there, so the light fill names the control background
    /// outright rather than taking a level.
    static func card(_ scheme: ColorScheme) -> AnyShapeStyle {
        scheme == .dark
            ? AnyShapeStyle(.background.secondary)
            : AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
    }
}

/// Where a shared row draws: inside a 300 pt card on the Map, or in the
/// menu bar extra, which is denser. Both draw their buttons at .small;
/// only the padding differs.
enum RotorFSRowStyle: Equatable, Sendable {
    case card
    case menu

    var verticalPadding: CGFloat { self == .card ? 9 : 6 }
}

// MARK: - Card chrome

/// The Map's card: 300 pt wide, 14 pt corners, 18 pt sides. Faded for a
/// Mac that is pending or offline; dashed for one that is not trusted yet.
struct RotorFSCardChrome: ViewModifier {
    var isFaded = false
    var isDashed = false
    /// How wide the card draws: the Map's 300 pt column, or nil for a
    /// page's card, which is as wide as the page it sits on. The fill,
    /// the corners and the padding are the same either way, so a card is
    /// one drawing wherever RotorFS puts one.
    var width: CGFloat? = 300
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        // Increase Contrast keeps a faded card's text at full strength:
        // secondary text at 70 per cent falls under the contrast minimum.
        // The fade is on the content alone. The fill and the border are
        // what make a card a card, and a border faded with everything else
        // all but disappears in light, which reads as a disabled card
        // rather than a Mac that is away.
        content
            .opacity(isFaded && contrast != .increased ? 0.7 : 1)
            .padding(EdgeInsets(top: 18, leading: 18, bottom: 16, trailing: 18))
            .frame(
                minWidth: width, maxWidth: width ?? .infinity,
                alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(RotorFSPalette.card(colorScheme)))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        .separator.opacity(isDashed ? 0.9 : 0.45),
                        style: StrokeStyle(
                            lineWidth: 1, dash: isDashed ? [4, 4] : [])))
    }
}

extension View {
    func rotorFSCard(
        isFaded: Bool = false, isDashed: Bool = false, width: CGFloat? = 300
    ) -> some View {
        modifier(RotorFSCardChrome(
            isFaded: isFaded, isDashed: isDashed, width: width))
    }

    /// One column of the Map: the card, or the stack of them, in a 300 pt
    /// scroller. The columns are what scrolls, so a card taller than the
    /// window scrolls inside its column instead of spilling over the
    /// footer at the window's 600 pt minimum height.
    func rotorFSMapColumn() -> some View {
        ScrollView(.vertical) {
            padding(.bottom, 16)
        }
        .scrollIndicators(.automatic)
        // A card the column cuts fades at the edge instead of ending in
        // a hard line through its text.
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .frame(width: 300)
    }

    /// A tooltip only when there is something to say.
    @ViewBuilder
    func rotorFSHelp(_ text: String?) -> some View {
        if let text {
            help(RotorFSReportCode.display(text))
        } else {
            self
        }
    }
}

/// The small-caps caption above a card's list: SETUP, SHARING, FOLDERS
/// FROM THIS MAC.
struct RotorFSCardCaption: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    /// Written in title case and drawn in capitals, so VoiceOver reads the
    /// words rather than spelling them.
    var body: some View {
        Text(text)
            .textCase(.uppercase)
            .font(.subheadline.weight(.semibold))
            .tracking(0.5)
            .foregroundStyle(.secondary)
            .padding(.top, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Dates

/// How RotorFS names a day. Three surfaces write these two sentences now
/// — a Mac card, a Network row and the Mac details popover — so the forms
/// live here with the rest of the shared chrome rather than on any one of
/// them, and a reader who has met one meets the same words in the others.
enum RotorFSDateText {
    /// "Mar 14", the way a card names the day trust began.
    static func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "9:14 AM" today — the time alone already says today, and a header
    /// has little room for a word that adds nothing — "yesterday at
    /// 9:14 AM", then the full date.
    static func lastSeenText(
        _ date: Date, calendar: Calendar = .current
    ) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return time }
        if calendar.isDateInYesterday(date) { return "yesterday at \(time)" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// "Mar 14, 2026", the day with its year, which the Mac details
    /// popover has the width for.
    static func longDate(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.abbreviated).day())
    }
}

// MARK: - Row pieces

/// The 22 pt tile at the head of a row: a white symbol on a tinted
/// gradient, in the accent for a folder on either Mac, grey for one that
/// is only last known. The glyph already tells a share from a connection,
/// so the colour is free to follow the user's theme.
struct RotorFSCardRowIcon: View {
    let systemImage: String
    let tint: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(
                tint.gradient,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A row's words: the title, one status line, and, when they apply, the
/// location on this Mac and the attention sentences, each behind an orange
/// warning glyph in primary text — the glyph says it needs attention, the
/// text keeps its contrast. Each is its own `Text`, so two rows that
/// differ in one of them draw differently.
struct RotorFSCardRowLabel: View {
    let title: String
    let status: String
    var location: String?
    /// A quiet statement about the row that asks nothing of the reader,
    /// under the location and above the attention line: it is not orange,
    /// because nothing is wrong.
    var note: String?
    var attention: String?
    /// A second attention sentence under the first: what an interrupted
    /// read & write session may have lost.
    var warning: String?
    var isFaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.body)
                .foregroundStyle(isFaded ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            // A state word, never with a report code: codes belong to the
            // sentences that report a problem, where Copy Report is.
            Text(status)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            RotorFSCardRowDetails(
                location: location, note: note, attention: attention,
                warning: warning)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A row's longer lines, under its title and status: the location on this
/// Mac, a quiet note, and the attention sentences. The label draws them in
/// its own column; a folder row draws them under its controls instead,
/// where they have the card's width. Its lines join the stack it is
/// placed in, so both keep one spacing.
struct RotorFSCardRowDetails: View {
    var location: String?
    var note: String?
    var attention: String?
    var warning: String?

    var body: some View {
        if let location {
            Text(location)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityHidden(true)
        }
        if let note {
            Text(RotorFSReportCode.display(note))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach([attention, warning].compactMap { $0 }, id: \.self) {
            RotorFSAttentionLine(sentence: $0)
        }
    }
}

/// A Mac as Finder pictures its model, `size` points square: the picture
/// of the model its code names, else macOS's picture of a Mac of no
/// particular model. It stands in the window's content, where nothing
/// tints it; the menu bar extra's rows keep the family's symbol, as the
/// system's own menus draw devices. 44 pt on a card, 64 on a sheet, 32 in
/// a row. macOS draws these icons ahead at 32 pt and 128 pt, among others,
/// so a 32 pt row and a 64 pt sheet take a drawing pixel for pixel on a
/// Retina screen; a size a little over, such as 34 pt, takes the 128 pt
/// one at about half size, which is softer. Where the view fades a Mac
/// that is away, `isDimmed` draws the picture in grey under that fade, so
/// a full-color model never reads as a Mac on the link.
struct RotorFSMacPicture: View {
    let modelCode: String?
    var size: CGFloat = 44
    var isDimmed = false

    var body: some View {
        Group {
            if let picture = Self.picture(modelCode, side: size) {
                Image(nsImage: picture)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .saturation(isDimmed ? 0 : 1)
            } else {
                RotorFSDeviceGlyphView(
                    symbolName: RotorFSMacFamily(modelCode: modelCode)
                        .symbolName,
                    size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @MainActor private static var pictures: [String: NSImage] = [:]

    /// The model's icon sized to where it is drawn, so the best of its
    /// representations is used; nil only on a macOS that declares no Mac.
    /// Each is kept once made: NSWorkspace returns a new image each time.
    @MainActor
    static func picture(_ modelCode: String?, side: CGFloat) -> NSImage? {
        guard let type = RotorFSMacFamily.modelType(modelCode)
                ?? RotorFSMacFamily.macType else { return nil }
        let key = "\(type.identifier) \(side)"
        if let picture = pictures[key] { return picture }
        let picture = NSWorkspace.shared.icon(for: type)
        picture.size = NSSize(width: side, height: side)
        pictures[key] = picture
        return picture
    }
}

/// A Mac's family symbol on a rounded tile, where a picture does not fit:
/// 32 pt in the menu bar extra's rows, the size the window's rows draw a
/// Mac's picture at.
struct RotorFSDeviceGlyphView: View {
    let symbolName: String
    var size: CGFloat = 44

    var body: some View {
        Image(systemName: symbolName)
            .font(.system(size: size * 0.55, weight: .light))
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background(
                .quaternary,
                in: RoundedRectangle(
                    cornerRadius: size * 0.23, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The 7 pt state dot beside a card's headline.
struct RotorFSCardStatusDot: View {
    let tint: Color

    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

// MARK: - Destructive confirmations

/// The alert behind Forget Connection… and Remove Share…, over
/// `RotorFSDestructiveConfirmation`, so a mounted connection is refused
/// with OK rather than offered a Forget that fails.
///
/// The shell applies it once, and the state is the store's: this is an alert
/// of the window's, like Remove Trust and Change Access, so it belongs to
/// the one predicate that keeps the window to a single flow. Held on the
/// row it was invisible there, and the menu bar — which stays clickable
/// while the window is modal — could raise a sheet over it.
struct RotorFSCardConfirmationAlert: ViewModifier {
    @Bindable var store: RotorFSUIStore

    func body(content: Content) -> some View {
        content.alert(
            store.destructiveConfirmation?.title ?? "",
            isPresented: Binding(
                get: { store.destructiveConfirmation != nil },
                set: { if !$0 { store.cancelDestructiveConfirmation() } }),
            presenting: store.destructiveConfirmation
        ) { confirmation in
            // With nothing destructive to offer, the alert is a statement
            // and its one button dismisses it, on Return. With something
            // to remove there is no default button: Return must not
            // remove anything, and Cancel is Escape through its role.
            if confirmation.destructiveIsAvailable {
                Button("Cancel", role: .cancel) {
                    store.cancelDestructiveConfirmation()
                }
            } else {
                Button("OK", role: .cancel) {
                    store.cancelDestructiveConfirmation()
                }
                .keyboardShortcut(.defaultAction)
            }

            let reportContext = confirmation.reportContext(
                localMac: store.snapshot.localDisplayName ?? "This Mac")
            RotorFSReportCopyButton(sentence: confirmation.message,
                mac: reportContext.mac, route: reportContext.route)
            if confirmation.destructiveIsAvailable {
                Button(confirmation.destructiveTitle, role: .destructive) {
                    Task { await store.performDestructiveAction(confirmation) }
                }
            }
        } message: { confirmation in
            Text(RotorFSReportCode.display(confirmation.message))
        }
    }
}

// MARK: - A folder from another Mac

/// One folder on a Mac's card or in the menu. There is no switch and no
/// Stop: a connection that is off offers Connect, one whose session ended
/// under a volume that is still mounted offers Reconnect, one with a
/// volume in Finder and neither verb to offer shows Show in Finder, and
/// ejecting the volume in Finder is how it disconnects. `connect` and
/// `reconnect` are the card's `store.connect(row, of: mac)` and
/// `store.reconnect(row, of: mac)`, the two actions that need the card;
/// the rest go through the store.
/// Forget Connection… asks in an alert only the window hosts, so from the
/// menu it needs `openWindow`, as Change Access… does on the share row.
struct RotorFSFolderRowView: View {
    let row: RotorFSMacFolderRow
    let style: RotorFSRowStyle
    @Bindable var store: RotorFSUIStore
    let connect: () -> Void
    let reconnect: () -> Void
    /// Use Faster Link, which upgrades the running folder's connection to
    /// the faster link its note names without an eject.
    var upgrade: () -> Void = {}
    /// The menu's `openRotorFS()`, for the one verb whose alert the window
    /// hosts; nil on the card, which is already inside that window.
    var openWindow: (() -> Void)?
    /// The pointer is over the row, which is when its `…` shows.
    @State private var isHovering = false
    /// Full Keyboard Access reaches the row's menu without a pointer,
    /// so focus shows it the way hover does.
    @FocusState private var menuIsFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 10) {
                    RotorFSCardRowIcon(
                        systemImage: "externaldrive.fill",
                        tint: row.isFaded ? .gray : RotorFSPalette.accent)
                    RotorFSCardRowLabel(
                        title: row.name, status: row.statusLine,
                        isFaded: row.isFaded)
                    menuButton
                    trailing
                }
                // The row's longer lines — where the volume is, a quiet
                // note, what needs attention — run under the words and the
                // controls, not beside them. Beside them a 300 pt card left
                // about 120 pt once the icon, the … and the row's own
                // control had theirs: a path broke mid-name, an offer took
                // four lines, and the control sat halfway down the row.
                // They start under the words, as the remedy below does.
                RotorFSCardRowDetails(
                    location: locationLine,
                    note: row.recoveryLine ?? row.availabilityNote ??
                        row.fasterLinkLine ?? row.moreLinksLine,
                    attention: row.attentionLine,
                    warning: row.unsavedChangesWarning)
                    .padding(.leading, 32)
            }
            // A refusal whose recovery is one press carries that press
            // under the words it answers, as the setup checklist's item
            // does, rather than at the trailing edge, where the row's …
            // and its own control already are and where a second button
            // would read as another row verb. It takes a line of its own
            // rather than a place in the words column, which a 300 pt card
            // leaves about 120 pt of once the icon, the … and Connect have
            // had theirs — not enough to say "Open System Settings…"
            // without an ellipsis of its own. The 32 pt inset is the icon
            // and its spacing, so the button starts under the words.
            //
            // From the menu the window opens first, as Forget Connection…
            // does: the File System Extensions remedy can only reach Login
            // Items on this macOS, and it says the rest on This Mac's
            // checklist item, which the menu does not draw.
            if let remedy = row.attentionRemedy {
                RotorFSSetupRemedyButton(
                    remedy: remedy, store: store, openWindow: openWindow)
                    .padding(.leading, 32)
                    .accessibilityIdentifier(
                        "folder-row-remedy-\(row.trustID.uuidString.lowercased())-\(row.shareID.uuidString.lowercased())")
            }
        }
        .padding(.vertical, style.verticalPadding)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .rotorFSHelp(row.interruptionWarning ?? row.mount?.ejectInstruction)
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.accessibilitySummary)
        .accessibilityIdentifier(
            "folder-row-\(row.trustID.uuidString.lowercased())-\(row.shareID.uuidString.lowercased())")
    }

    /// Where the volume is on this Mac, while it is mounted or may still be.
    private var locationLine: String? {
        guard let mount = row.mount,
              mount.isMounted || mount.mayNeedEjectToReconnect,
              let path = row.mountPath else { return nil }
        return RotorFSUISnapshot.abbreviatedPath(path)
    }

    /// Show in Finder is shown, if disabled, whenever the connection holds
    /// a session or a volume; nothing else sits where a switch would.
    private var showsReveal: Bool {
        row.occupiesSessionOrVolume || row.canReveal
    }

    /// The row's menu as a visible control. The context menu stays, but a
    /// hidden menu is the only route to Copy Path, Forget Connection… and
    /// the dismissals, and the guidelines ask for the same commands in the
    /// main interface. `ellipsis.circle` is the system's "more actions"
    /// glyph, borderless, one step smaller than the card's details button.
    /// It shows while the pointer is over the row, or while keyboard focus
    /// is on it, the way a dense system list reveals its row controls, in
    /// a slot the row always reserves so nothing shifts as it comes and
    /// goes; the control stays in the accessibility tree at every opacity.
    private var menuButton: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 18)
        .focused($menuIsFocused)
        .opacity(isHovering || menuIsFocused ? 1 : 0)
        .help("More actions")
        .accessibilityLabel("Actions for \(row.name)")
        .accessibilityIdentifier(
            "folder-row-menu-\(row.trustID.uuidString.lowercased())-\(row.shareID.uuidString.lowercased())")
    }

    @ViewBuilder
    private var trailing: some View {
        // A resume runs under a volume that is still mounted, so the
        // pending spinner's own rule — nothing on disk yet — cannot draw
        // it, and without this the Reconnect button would stay live under
        // the press the user just made.
        if row.isUpgrading {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Upgrading the connection to \(row.name)")
        } else if row.isReconnecting {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Reconnecting \(row.name)")
        } else if row.isPending, !row.occupiesSessionOrVolume {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Connecting \(row.name)")
        } else if row.offersReconnect {
            // Show in Finder gives up the trailing slot here: the volume
            // it points at is the one this button resumes, and the row's
            // menu is where the design puts everything the trailing edge
            // cannot hold.
            Button("Reconnect", action: reconnect)
                .controlSize(.small)
                .disabled(connectDisabledReason != nil)
                .rotorFSHelp(connectDisabledReason)
                .accessibilityLabel("Reconnect \(row.name)")
                .accessibilityHint("Opens the folder in Finder again.")
        } else if row.offersUpgrade {
            // The folder is in Finder and working; the note beside it names
            // the faster link, and Show in Finder stays in the row's menu.
            Button("Use Faster Link", action: upgrade)
                .controlSize(.small)
                .disabled(connectDisabledReason != nil)
                .rotorFSHelp(connectDisabledReason)
                .accessibilityLabel("Use a faster link for \(row.name)")
                .accessibilityHint(
                    "Upgrades the connection to the faster link without ejecting the folder.")
        } else if row.offersConnect {
            Button("Connect", action: connect)
                .controlSize(.small)
                .disabled(connectDisabledReason != nil)
                .rotorFSHelp(connectDisabledReason)
                .accessibilityLabel("Connect \(row.name)")
                .accessibilityHint("Opens the folder in Finder.")
        } else if row.connectionState.isTransitioning {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel(row.connectionTitle)
        } else if let mount = row.mount,
                  row.presence == .dropped || mount.trustWasRemoved,
                  !row.occupiesSessionOrVolume, !row.canReveal {
            // A folder its Mac no longer shares, or one reached through a
            // trust that has been removed, has no Connect and nothing
            // Finder can be pointed at, so the one thing left to do with
            // the row is the one the trailing edge offers. A dropped row
            // Finder can still be pointed at keeps Show in Finder below —
            // a volume RotorFS could not prove absent counts, since that
            // is exactly the row that has to go and look — and Forget is
            // refused until the volume is ejected, which the menu's own
            // Forget Connection… states in its alert.
            Button("Forget Connection…") {
                openWindow?()
                store.beginForgetConnection(mount)
            }
            .controlSize(.small)
            .disabled(!row.canForget || actionsDisabled ||
                row.connectionState.isTransitioning)
            .accessibilityLabel("Forget the connection to \(row.name)")
        } else if showsReveal {
            Button("Show in Finder") { store.showInFinder(row) }
                .controlSize(.small)
                .disabled(!row.canReveal)
                .accessibilityLabel("Show \(row.name) in Finder")
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        // A statement of fact about the volume where a Stop would sit.
        if let caption = row.ejectCaption {
            Text(caption)
        } else if row.mayNeedEjectToReconnect {
            Text("If the volume is still in Finder, eject it")
        }
        Button("Show in Finder") { store.showInFinder(row) }
            .disabled(!row.canReveal)
        // The row reads as reconnecting while RotorFS's own attempts are
        // still coming, so the press is here: it tries now rather than at
        // the next attempt.
        if row.reconnectsOnItsOwn, row.offersReconnect {
            Button("Reconnect Now", action: reconnect)
                .disabled(connectDisabledReason != nil)
        }
        if row.canDismissInterruption {
            Button("Dismiss Interruption Warning") {
                Task { await store.dismissInterruption(row) }
            }
            .disabled(actionsDisabled)
        }
        if row.canClearFailure {
            Button("Dismiss Failure Warning") {
                Task { await store.clearFailure(row) }
            }
            .disabled(actionsDisabled)
        }
        if row.offersDismissError {
            Button("Dismiss Error") { store.dismissFolderError(row) }
        }
        Divider()
        Button("Copy Path") {
            RotorFSPasteboard.copy(row.mountPath ?? "")
        }
        .disabled(row.mountPath == nil)
        if let mount = row.mount {
            Button("Copy Connection ID") {
                RotorFSPasteboard.copy(mount.id.uuidString.lowercased())
            }
        }
        Button("Copy Trust ID") {
            RotorFSPasteboard.copy(row.trustID.uuidString.lowercased())
        }
        // A report is for a sentence that reports a problem: the status
        // word and the offers of a faster link carry no code.
        RotorFSReportCopyButton(sentence: row.attentionLine,
            mac: row.macDisplayName, route: reportRoute, recovery: row.activeError?.recovery,
            namesCode: true)
        if let mount = row.mount, row.canForget {
            Divider()
            // The window before the verb: the confirming alert and its
            // failure are the window's, so from the menu this would otherwise
            // ask nothing. It waits on that window for the same reason
            // Change Access… does; a context menu shows no tooltip, so the
            // disabled item is the whole of the refusal.
            Button("Forget Connection…", role: .destructive) {
                openWindow?()
                store.beginForgetConnection(mount)
            }
            .disabled(actionsDisabled || row.connectionState.isTransitioning)
        }
    }

    private var reportRoute: RotorFSReportCode.Route {
        guard let mount = row.mount else {
            return .init(store.macCards.first { $0.id == row.macID }?.route?.title)
        }
        return .init(transport: mount.transport?.rawValue ?? mount.interruption?.previousTransport,
                     routeClass: mount.routeClass?.rawValue)
    }

    /// No row verb acts while the RotorFS window is asking something. The
    /// menu bar stays clickable behind the window's sheets and alerts, and
    /// each of these verbs either asks in one of that window's alerts or
    /// takes the one service-action lock those alerts' verbs need — a lock
    /// they cannot report having missed, since their alert is gone by the
    /// time they run.
    private var actionsDisabled: Bool {
        store.isPerformingServiceAction || !store.snapshot.serviceAvailable ||
            !store.snapshot.mountInventoryState.hasCurrentTruth ||
            store.windowModalActionReason != nil
    }

    /// Why Connect is refused right now. Only the window's own asking:
    /// Connect takes no service-action lock, and `offersConnect` has
    /// already withdrawn the button when the service is away or an
    /// inventory has no current truth, so the wider gate above would
    /// newly kill it during an unrelated change.
    private var connectDisabledReason: String? { store.windowModalActionReason }
}

// MARK: - A folder this Mac shares

/// One folder this Mac shares, on the This Mac card or in the menu: a
/// switch to share or stop sharing it, and a menu for the rest. A verb the
/// Agent refused is the row's attention line, from `store.shareErrors`,
/// until dismissed. Change Access… and Remove Share… are both asked in
/// alerts only the window hosts, so from the menu both need `openWindow`.
struct RotorFSShareRowView: View {
    let share: RotorFSSharePresentation
    let style: RotorFSRowStyle
    @Bindable var store: RotorFSUIStore
    /// The menu's `openRotorFS()`, for the verbs whose alerts the window
    /// hosts; nil on the card, which is already inside that window.
    var openWindow: (() -> Void)?
    @State private var pendingSwitch = RotorFSPendingSwitchState()
    /// The pointer is over the row, which is when its `…` shows.
    @State private var isHovering = false
    /// Full Keyboard Access reaches the row's menu without a pointer,
    /// so focus shows it the way hover does.
    @FocusState private var menuIsFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            RotorFSCardRowIcon(
                systemImage: "folder.fill",
                tint: RotorFSPalette.folderColor(named: store.folderColorName))
            RotorFSCardRowLabel(
                title: share.name, status: statusLine,
                attention: error?.message ?? share.failureDetail)
            menuButton
            Toggle("Share \(share.name)", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(
                    actionsDisabled || share.state.isTransitioning ||
                        pendingSwitch.isPending)
                .accessibilityLabel("Share \(share.name)")
                // The menu's copy of this switch is reachable while the
                // window is asking something, so a switch held for that
                // reason says so rather than greying out in silence, and
                // so does one held while the service is away.
                .rotorFSHelp(store.windowModalActionReason ??
                    (!store.snapshot.serviceAvailable
                        ? "Sharing is unavailable until RotorFS\u{2019}s background service is ready."
                        : share.switchIsOn
                            ? "Stop sharing \(share.name)"
                            : "Share \(share.name)"))
        }
        .padding(.vertical, style.verticalPadding)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityIdentifier("share-row-\(share.id.uuidString.lowercased())")
    }

    private var statusLine: String {
        share.state.isTransitioning
            ? "\(share.state.title)…" : share.access.title
    }

    /// The store's own error for this share, such as a refused Remove
    /// Share…; it outranks the share's failure detail on the row.
    private var error: RotorFSActionErrorPresentation? {
        store.shareErrors[share.id]
    }

    private var accessibilitySummary: String {
        guard let error else { return share.accessibilitySummary }
        return "\(share.accessibilitySummary), \(error.message)"
    }

    /// The row's menu as a visible control, beside the switch. The context
    /// menu stays, but Change Access…, Remove Share… and the copies have
    /// no other route on the card, and a hidden menu is not one the
    /// guidelines count. Shown while the pointer is over the row or focus
    /// is on it, in a slot the row always reserves, as the folder row's is.
    private var menuButton: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 18)
        .focused($menuIsFocused)
        .opacity(isHovering || menuIsFocused ? 1 : 0)
        .help("More actions")
        .accessibilityLabel("Actions for \(share.name)")
        .accessibilityIdentifier(
            "share-row-menu-\(share.id.uuidString.lowercased())")
    }

    @ViewBuilder
    private var menuItems: some View {
        Button("Show in Finder") { store.reveal(share) }
            .disabled(!share.canOpenInFinder)
        // The window before the verb: the confirming alert and its failure
        // alert are the window's, so from the menu this would otherwise ask
        // nothing and do nothing. For the same reason it is disabled while
        // that window is already presenting; a context menu shows no
        // tooltip, so the disabled item is the whole of the refusal.
        Button("Change Access…") {
            openWindow?()
            store.beginAccessChange(share)
        }
        .disabled(actionsDisabled || share.state.isTransitioning)
        if error != nil {
            Button("Dismiss Error") { store.dismissShareError(share) }
        }
        Divider()
        Button("Copy Path") { RotorFSPasteboard.copy(share.path) }
        Button("Copy Share ID") {
            RotorFSPasteboard.copy(share.id.uuidString.lowercased())
        }
        if let sentence = error?.message ?? share.failureDetail,
           let entry = RotorFSReportCode.matching(sentence) {
            Button("Copy Report") { RotorFSPasteboard.copy(entry.report(
                build: RotorFSServiceBuildIdentity.current(),
                mac: store.snapshot.localDisplayName ?? "This Mac", route: .notConnected, recovery: error?.recovery)) }
        }
        Divider()
        // The switch stops sharing; this removes the saved share, and the
        // alert it opens says so. That alert is the window's, so this opens
        // the window first and waits on it exactly as Change Access… does.
        Button("Remove Share…", role: .destructive) {
            openWindow?()
            store.beginRemoveShare(share)
        }
        .disabled(actionsDisabled || share.state.isTransitioning)
    }

    private var isOn: Binding<Bool> {
        Binding(
            get: {
                pendingSwitch.displayedValue(fallback: share.switchIsOn)
            },
            set: { value in
                guard pendingSwitch.begin(value) else { return }
                Task {
                    if value {
                        await store.startShare(share)
                    } else {
                        await store.stopShare(share)
                    }
                    pendingSwitch.complete()
                }
            })
    }

    /// As on the folder row: nothing here acts while the window is asking,
    /// the switch included. The switch takes the same lock Change Access
    /// and Remove Trust need, and those two can only report a lock they
    /// missed after their alert has already closed.
    private var actionsDisabled: Bool {
        store.isPerformingServiceAction || !store.snapshot.serviceAvailable ||
            !store.snapshot.shareInventoryState.hasCurrentTruth ||
            store.windowModalActionReason != nil
    }
}
