import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Colour

/// The colours the Connections view draws with, in one place.
///
/// The surfaces are not here: a page is the window's own `.background`
/// and a card the level above it, `.background.secondary`, in both
/// appearances — the pair a grouped `Form` draws its sections on, so a
/// card and a Settings section are one surface.
enum RotorFSPalette {
    /// Tiles, and whatever else follows the system. The accent is the
    /// user's theme colour and nothing else: RotorFS declares no accent of
    /// its own (no `NSAccentColorName`, no AccentColor asset), so under
    /// Multicolor this is the system blue Finder's folders wear and under
    /// Graphite the same grey, the way Finder's folders follow
    /// Theme › Color. A `Color` rather than `.tint`, since the tile's
    /// gradient needs one.
    static let accent = Color.accentColor

    /// Appearance › Folder color, the global preference Finder's folders
    /// wear (`AppleIconAppearanceTintColor`; absent while it is Automatic).
    /// A sandboxed app reads the global domain, so a folder tile can wear
    /// exactly what Finder's folders do; a name this build does not know,
    /// and Automatic, fall back to the accent, which is what Automatic
    /// means. The drive tiles, the cable and the node stay on the accent:
    /// Finder colours folders, not volumes.
    static let folderColorKey = "AppleIconAppearanceTintColor"

    static func currentFolderColorName(
        in defaults: UserDefaults = .standard
    ) -> String? {
        defaults.string(forKey: folderColorKey)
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
}

/// Where a shared row draws: on a card in the Connections view — This Mac's in
/// the sidebar or another Mac's in its panel, 244 to 292 pt across — or
/// in the menu bar extra, which is denser. Both draw their buttons at
/// .small; only the padding differs.
enum RotorFSRowStyle: Equatable, Sendable {
    case card
    case menu

    var verticalPadding: CGFloat { self == .card ? 9 : 6 }
}

// MARK: - Card chrome

/// RotorFS's card: as wide as what it sits on, with 20 pt corners and
/// 18 pt sides, and dashed for the slot under Other Macs while no other
/// Mac is listed. A card never fades its words: secondary text at 70 per
/// cent falls under the contrast minimum.
///
/// A card is told from the page by its fill, as a grouped form's section
/// is, and by a hairline round it: the fill alone is a step of a few per
/// cent, which a dim screen or a bright room takes away. The dashed card
/// draws its dash in the hairline's place, since the dash is what says
/// the slot is empty. The card is also the container shape of what it
/// holds, so a surface inside it can draw its corners concentric with
/// the card's.
struct RotorFSCardChrome: ViewModifier {
    static let cornerRadius: CGFloat = 20

    var isDashed = false
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: Self.cornerRadius, style: .continuous)
        content
            .padding(EdgeInsets(top: 18, leading: 18, bottom: 16, trailing: 18))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: shape)
            .overlay {
                if isDashed {
                    shape.strokeBorder(
                        .separator.opacity(0.9),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                } else {
                    // Half a point is one pixel on every screen a Mac
                    // ships with; Increase Contrast gets the whole point.
                    shape.strokeBorder(
                        .separator,
                        lineWidth: contrast == .increased ? 1 : 0.5)
                }
            }
            .containerShape(shape)
    }
}

/// An AppKit tooltip over a control. It takes no clicks: the control
/// under it stays the target.
struct RotorFSToolTip: NSViewRepresentable {
    let text: String

    final class TipView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> TipView {
        let view = TipView()
        view.toolTip = text
        return view
    }

    func updateNSView(_ view: TipView, context: Context) {
        // Setting it again registers the tooltip again, which would
        // drop one the pointer is already waiting for.
        if view.toolTip != text {
            view.toolTip = text
        }
    }
}

extension View {
    func rotorFSCard(isDashed: Bool = false) -> some View {
        modifier(RotorFSCardChrome(isDashed: isDashed))
    }

    /// A row the Folder menu acts on: any click in it selects it, a
    /// button's included, so the menu follows what was last touched, and
    /// the selection is drawn as a list draws one. The caller adds
    /// `rotorFSSelectionTraits` after it has made the row one
    /// accessibility element, so the trait and the action land on the
    /// row and not on the controls inside it.
    func rotorFSSelectable(
        _ isSelected: Bool, select: @escaping () -> Void
    ) -> some View {
        background {
            if isSelected { RotorFSSelectionGround() }
        }
        .simultaneousGesture(TapGesture().onEnded(select))
    }

    /// What VoiceOver and the keyboard get of a selectable row: that it
    /// is selected, and a Select action, since a click is not something
    /// either of them makes.
    func rotorFSSelectionTraits(
        _ isSelected: Bool, select: @escaping () -> Void
    ) -> some View {
        accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Select", select)
    }

    /// A tooltip only when there is something to say.
    ///
    /// For a control, not a container: macOS shows no SwiftUI tooltip
    /// over a disabled control, which is when a reason matters most, so
    /// an AppKit tooltip lies over the control as well. That view takes
    /// no clicks, but it would hide the tooltips of controls under it,
    /// so a row uses `help` directly.
    @ViewBuilder
    func rotorFSHelp(_ text: String?) -> some View {
        if let text {
            help(RotorFSReportCode.display(text))
                .overlay(
                    RotorFSToolTip(text: RotorFSReportCode.display(text))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true))
        } else {
            self
        }
    }

    /// The tooltip of a row or another container, whose controls keep
    /// their own tooltips.
    @ViewBuilder
    func rotorFSContainerHelp(_ text: String?) -> some View {
        if let text {
            help(RotorFSReportCode.display(text))
        } else {
            self
        }
    }
}

/// The ground behind a selected row: the accent, lightly, a little wider
/// than the row's words. In a window that is not the active one it is
/// grey, as a list's selection is, and under Increase Contrast it has an
/// edge, since a light tint alone is a difference of a few per cent.
struct RotorFSSelectionGround: View {
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let isActive = activeState != .inactive
        shape
            .fill(isActive
                ? AnyShapeStyle(Color.accentColor.opacity(0.2))
                : AnyShapeStyle(.quaternary))
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(
                        isActive ? Color.accentColor : Color.secondary,
                        lineWidth: 1)
                }
            }
            .padding(.horizontal, -8)
            .accessibilityHidden(true)
    }
}

/// The header above a card's list: a few words in the weight of a
/// section header, as a grouped form writes one. Not capitals: a row of
/// them over every list would be the loudest type on the card.
struct RotorFSCardCaption: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

extension AnyTransition {
    /// How a card or a row arrives in the Connections view and leaves it: it fades,
    /// from very slightly small. A user who has asked for less motion
    /// gets it in place.
    static func rotorFSArrival(_ reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .identity : .opacity.combined(with: .scale(scale: 0.97))
    }
}

// MARK: - Dates

/// How RotorFS names a day. Two surfaces write these two sentences — a
/// Mac card and the Mac details popover — so the forms
/// live here with the rest of the shared chrome rather than on any one of
/// them, and a reader who has met one meets the same words in the others.
enum RotorFSDateText {
    /// "Mar 14", the way a card names the day trust began.
    static func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "9:14 AM" today — the time alone already says today, and a header
    /// has little room for a word that adds nothing — "yesterday at
    /// 9:14 AM", then the full date. Today is the day of `now`.
    static func lastSeenText(
        _ date: Date, calendar: Calendar = .current, now: Date = Date()
    ) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(time)"
        }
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
            .contentTransition(.symbolEffect(.replace))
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
/// one at about half size, which is softer. For a Mac that is away,
/// `isDimmed` draws the picture in grey, so a full-color model never reads
/// as a Mac on the link.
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

/// The alert behind Forget Connection…, Remove Share… and a share's
/// switch turned off while a Mac has the folder open, over
/// `RotorFSDestructiveConfirmation`, so a mounted connection is refused
/// with OK rather than offered a Forget that fails.
///
/// The shell applies it once, and the state is the store's: this is an alert
/// of the window's, like Remove Trust and Change Access, so it belongs to
/// the one predicate that keeps the window to a single flow. Held on the
/// row it would be invisible there, and the menu bar — which stays
/// clickable while the window is modal — could raise a sheet over it.
struct RotorFSCardConfirmationAlert: ViewModifier {
    @Bindable var store: RotorFSUIStore

    func body(content: Content) -> some View {
        content.alert(
            store.destructiveConfirmation?.title ?? "",
            item: $store.presentedDestructiveConfirmation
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

extension RotorFSUIStore {
    /// The confirmation's presentation: a dismissal asks the store to close
    /// it rather than writing nil past it, as the window's alerts do.
    fileprivate var presentedDestructiveConfirmation: RotorFSDestructiveConfirmation? {
        get { destructiveConfirmation }
        set { if newValue == nil { cancelDestructiveConfirmation() } }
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
    /// True for a moment after the folder opens in Finder: the tile wears
    /// a checkmark, so a Connect is seen to have worked. Nothing waits on
    /// it — Show in Finder is already at the row's edge.
    @State private var hasJustConnected = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How long the checkmark stays.
    static let connectedSeconds = 1.6

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 10) {
                    RotorFSCardRowIcon(
                        systemImage: hasJustConnected
                            ? "checkmark" : "externaldrive.fill",
                        tint: hasJustConnected
                            ? .green
                            : row.isFaded ? .gray : RotorFSPalette.accent)
                        .animation(
                            reduceMotion ? nil : .snappy(duration: 0.3),
                            value: hasJustConnected)
                    RotorFSCardRowLabel(
                        title: row.name, status: row.statusLine,
                        isFaded: row.isFaded)
                    menuButton
                    trailing
                }
                // The row's longer lines — where the volume is, a quiet
                // note, what needs attention — run under the words and the
                // controls, not beside them. Beside them, in a Mac's panel,
                // whose rows are 244 to 292 pt across, they would have
                // about 100 to 150 pt once the icon, the … and the row's
                // own control had theirs: a path would break mid-name, an
                // offer would take four lines, and the control would sit
                // halfway down the row. They start under the words, as the
                // remedy below does.
                // Where the volume is on this Mac is not one of them:
                // Show in Finder takes a reader there, Copy Path hands it
                // over, and the row's tooltip says it with the way to
                // disconnect. A path under every open folder would be a
                // line of type nobody asked for.
                RotorFSCardRowDetails(
                    location: nil,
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
            // rather than a place in the words column, which a Mac's panel
            // leaves about 100 to 150 pt of once the icon, the … and
            // Connect have had theirs — in the narrower panel, not enough
            // to say "Open System Settings…" without an ellipsis of its
            // own. The 32 pt inset is the icon and its spacing, so the
            // button starts under the words.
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
            // Forget Connection… takes the same line for the same reason:
            // at the row's trailing edge its title would be cut to
            // "Forget Connec…" inside its own button. Under the sentence
            // that says the folder is gone it has the card's width, and it
            // reads as the answer to that sentence.
            if let mount = forgettableMount {
                Button("Forget Connection…") {
                    openWindow?()
                    store.beginForgetConnection(mount)
                }
                .controlSize(.small)
                .disabled(!row.canForget || actionsDisabled)
                .accessibilityLabel("Forget the connection to \(row.name)")
                .padding(.leading, 32)
                .accessibilityIdentifier(
                    "folder-row-forget-\(row.trustID.uuidString.lowercased())-\(row.shareID.uuidString.lowercased())")
            }
        }
        .padding(.vertical, style.verticalPadding)
        .contentShape(Rectangle())
        .rotorFSContainerHelp(row.interruptionWarning ?? locationHelp)
        .rotorFSSelectable(
            style == .card && store.selection ==
                .folder(trustID: row.trustID, shareID: row.shareID)
        ) {
            // The window's rows take the selection its menus act on; the
            // menu bar extra has no menu bar of its own to act from.
            guard style == .card else { return }
            store.selection = .folder(
                trustID: row.trustID, shareID: row.shareID)
        }
        .contextMenu { menuItems }
        .onChange(of: row.mount?.isMounted ?? false) { wasOpen, isOpen in
            guard isOpen, !wasOpen else { return }
            hasJustConnected = true
        }
        .task(id: hasJustConnected) {
            guard hasJustConnected else { return }
            try? await Task.sleep(for: .seconds(Self.connectedSeconds))
            hasJustConnected = false
        }
        .accessibilityElement(children: .contain)
        .rotorFSSelectionTraits(
            style == .card && store.selection ==
                .folder(trustID: row.trustID, shareID: row.shareID)
        ) {
            guard style == .card else { return }
            store.selection = .folder(
                trustID: row.trustID, shareID: row.shareID)
        }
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

    /// The row's tooltip while nothing is wrong: where the volume is on
    /// this Mac, then how it is disconnected. The path is not one of the
    /// row's lines, so this is where a reader who wants it finds it
    /// without a menu.
    private var locationHelp: String? {
        let lines = [
            locationLine.map { "In Finder at \($0)." },
            row.mount?.ejectInstruction,
        ].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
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
    /// It is always drawn: shown only under the pointer, it would leave
    /// the row with no sign that it has commands at all.
    private var menuButton: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .frame(width: 18)
        .help("More actions")
        .accessibilityLabel("Actions for \(row.name)")
        .accessibilityIdentifier(
            "folder-row-menu-\(row.trustID.uuidString.lowercased())-\(row.shareID.uuidString.lowercased())")
    }

    /// The mount of a row with one thing left to do with it: a folder its
    /// Mac no longer shares, or one reached through a trust that has been
    /// removed, with no Connect and nothing Finder can be pointed at. A
    /// dropped row Finder can still be pointed at keeps Show in Finder at
    /// its trailing edge — a volume RotorFS could not prove absent counts,
    /// since that is exactly the row that has to go and look — and Forget
    /// is refused until the volume is ejected, which the menu's own Forget
    /// Connection… states in its alert. Nil while the trailing edge holds a
    /// verb or a spinner of its own.
    private var forgettableMount: RotorFSMountPresentation? {
        guard !row.isUpgrading, !row.isReconnecting,
              !(row.isPending && !row.occupiesSessionOrVolume),
              !row.offersReconnect, !row.offersUpgrade, !row.offersConnect,
              !row.connectionState.isTransitioning,
              let mount = row.mount,
              row.presence == .dropped || mount.trustWasRemoved,
              !row.occupiesSessionOrVolume, !row.canReveal else { return nil }
        return mount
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
                .accessibilityHint(connectHint(
                    "Opens the folder in Finder again."))
        } else if row.offersUpgrade {
            // The folder is in Finder and working; the note beside it names
            // the faster link, and Show in Finder stays in the row's menu.
            Button("Use Faster Link", action: upgrade)
                .controlSize(.small)
                .disabled(store.windowModalActionReason != nil)
                .rotorFSHelp(store.windowModalActionReason)
                .accessibilityLabel("Use a faster link for \(row.name)")
                .accessibilityHint(
                    "Upgrades the connection to the faster link without ejecting the folder.")
        } else if row.offersConnect {
            Button("Connect", action: connect)
                .controlSize(.small)
                .disabled(connectDisabledReason != nil)
                .rotorFSHelp(connectDisabledReason)
                .accessibilityLabel("Connect \(row.name)")
                .accessibilityHint(connectHint("Opens the folder in Finder."))
        } else if row.connectionState.isTransitioning {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel(row.connectionTitle)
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
                .rotorFSHelp(connectDisabledReason)
                .accessibilityHint(connectHint(
                    "Opens the folder in Finder again."))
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
        Button("Copy Pairing ID") {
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

    /// Why Connect, Reconnect and Reconnect Now are refused right now: the
    /// window's own asking, or Finder integration that is not on. Not the
    /// wider gate above: Connect takes no service-action lock, and
    /// `offersConnect` has already withdrawn the button when the service
    /// is away or an inventory has no current truth, so that gate would
    /// newly kill it during an unrelated change. Use Faster Link reads
    /// the window's asking alone: its folder is already in Finder.
    private var connectDisabledReason: String? {
        store.folderConnectDisabledReason
    }

    /// What VoiceOver says after the button's name: the reason it is
    /// unavailable while there is one, since a tooltip is not read to
    /// someone who cannot hover, and what the press does otherwise.
    private func connectHint(_ enabledHint: String) -> String {
        connectDisabledReason.map(RotorFSReportCode.display) ?? enabledHint
    }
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

    var body: some View {
        HStack(spacing: 10) {
            RotorFSCardRowIcon(
                systemImage: "folder.fill",
                tint: RotorFSPalette.folderColor(named: store.folderColorName))
            RotorFSCardRowLabel(
                title: share.name, status: statusLine,
                note: usersNote,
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
        .rotorFSSelectable(
            style == .card && store.selection == .share(share.id)
        ) {
            guard style == .card else { return }
            store.selection = .share(share.id)
        }
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .rotorFSSelectionTraits(
            style == .card && store.selection == .share(share.id)
        ) {
            guard style == .card else { return }
            store.selection = .share(share.id)
        }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityIdentifier("share-row-\(share.id.uuidString.lowercased())")
    }

    private var statusLine: String {
        share.state.isTransitioning
            ? "\(share.state.title)…" : share.access.title
    }

    /// Who the switch beside this row would cut off right now.
    private var use: RotorFSShareUse { store.snapshot.use(of: share) }

    /// "MacBook is using it.", under the access: a quiet line, since
    /// nothing is wrong, and the only sign on this card that turning the
    /// switch off interrupts someone.
    private var usersNote: String? { use.note }

    /// The store's own error for this share, such as a refused Remove
    /// Share…; it outranks the share's failure detail on the row.
    private var error: RotorFSActionErrorPresentation? {
        store.shareErrors[share.id]
    }

    private var accessibilitySummary: String {
        let summary = [share.accessibilitySummary, usersNote]
            .compactMap { $0 }.joined(separator: ", ")
        guard let error else { return summary }
        return "\(summary), \(error.message)"
    }

    /// The row's menu as a visible control, beside the switch. The context
    /// menu stays, but Change Access…, Remove Share… and the copies have
    /// no other route on the card, and a hidden menu is not one the
    /// guidelines count. Always drawn, as the folder row's is.
    private var menuButton: some View {
        Menu {
            menuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .frame(width: 18)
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
                // Turning off a folder another Mac has open, or may
                // have, ends that Mac's session, so the window asks first.
                // The switch stays on until the answer: nothing has been
                // stopped, and the binding still reads the share's own
                // state.
                if !value, use != .none {
                    openWindow?()
                    store.beginStopShare(share)
                    return
                }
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
