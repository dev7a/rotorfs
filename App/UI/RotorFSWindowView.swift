import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One of the two views the window's toolbar switches between. The raw
/// value is the identifier's own suffix, so a view cannot be given a name
/// in one place and an identifier in another.
enum RotorFSWindowPage: String, CaseIterable, Identifiable, Sendable {
    case connections
    case monitoring

    var id: Self { self }

    /// The segment's label, the View menu's item and, for VoiceOver and
    /// the Window menu, the window's own title while it is selected.
    var title: String {
        switch self {
        case .connections: return "Connections"
        case .monitoring: return "Monitoring"
        }
    }

    var identifier: String { "page-\(rawValue)" }

    /// The view's View menu shortcut: ⌘1 and ⌘2 in the switcher's order,
    /// as Finder numbers its views.
    var shortcut: KeyEquivalent {
        switch self {
        case .connections: return "1"
        case .monitoring: return "2"
        }
    }
}

extension FocusedValues {
    /// The page the key RotorFS window shows, for the View menu to read
    /// and set. Nil while no RotorFS window is key.
    @Entry var windowPage: Binding<RotorFSWindowPage>?
}

/// The View menu's pages: one item each, checked for the page in front,
/// with the page's shortcut. The toolbar's switcher sets the same state, so
/// the menu and the switcher can never disagree about which page is
/// showing, and a toolbar the reader has hidden still leaves every page one
/// shortcut away.
///
/// Monitoring's time range is here too, for the same reason: it is a
/// toolbar item, and every toolbar item is a menu command as well. It is
/// the one preference the toolbar's menu sets, read from the same place.
struct RotorFSPageCommands: View {
    @FocusedBinding(\.windowPage) private var page
    @FocusedValue(\.portsStage) private var stage
    @AppStorage(RotorFSMonitoringView.rangeKey) private var seconds = 60
    @AppStorage(PortsStageMetrics.stacksDesktopsKey) private var stacksDesktops = false

    var body: some View {
        ForEach(RotorFSWindowPage.allCases) { item in
            Toggle(item.title, isOn: Binding(
                get: { page == item },
                set: { if $0 { page = item } }))
                .keyboardShortcut(item.shortcut, modifiers: .command)
                .disabled(page == nil)
        }
        Divider()
        // The Connections view's two stage buttons, which every toolbar-like
        // control of the window is as a command too.
        Button(stage?.focus == nil ? "Fit All Computers" : "Fit the Open Mac") { stage?.fit() }
            .disabled(page != .connections || stage == nil)
        Toggle("Stack Desktop Computers", isOn: $stacksDesktops)
            .disabled(page != .connections || stage?.topology.canStackDesktops != true)
        Divider()
        Picker("Time Range", selection: $seconds) {
            ForEach(RotorFSMonitoringView.ranges, id: \.self) { range in
                Text(RotorFSMonitoringView.rangeTitle(range)).tag(range)
            }
        }
        // The range is Monitoring's: in the Connections view it would change
        // nothing a reader can see.
        .disabled(page != .monitoring)
        Divider()
    }
}

/// The RotorFS window: the Connections view, and Monitoring one click away in
/// the toolbar. The sidebar of the Connections view is this Mac's, not a source
/// list: two views do not need one. The Connections view is the one every first
/// launch opens on.
///
/// The window is not titled with the app's name, and the switcher already
/// says which view is in front, so the title area is empty. The window
/// still has a title, the selected view's, for VoiceOver and the Window
/// menu.
///
/// Every sheet and alert the app raises is presented here rather than in
/// the Connections view. They are the window's — one window, one flow — and in
/// the Connections view they would exist only while it was the page in front: a
/// trust request arriving while the reader sat on Monitoring would be
/// raised into a sheet that is not in the hierarchy.
///
/// The performance model is observed for the window's life for the same
/// reason. As one page of two the Connections view would stop the one-second
/// poller exactly while Monitoring draws its minute, and the minute would
/// split wherever the reader changed view.
struct RotorFSWindowView: View {
    @Bindable var store: RotorFSUIStore
    /// The app-lifetime performance model; the window is one of its
    /// observers, so the poller runs at one second only while it is open.
    let performance: RotorFSPerformanceModel
    /// Which of the two is in front. The window reopens on the page it was
    /// left on, as Settings reopens on its pane; a first launch opens on
    /// the Connections view.
    @State private var page: RotorFSWindowPage
    static let pageKey = "RotorFSWindowPage"
    /// A folder is being dragged over the window: the window draws a frame
    /// to say it will take it.
    @State private var isDropTargeted = false

    /// The least width a page is drawn at: the Connections view's 280 pt sidebar
    /// and a stage with room for a docked panel and the Mac it opens.
    static let pageWidth: CGFloat = 920
    /// The least height: 600 pt of page under the toolbar.
    static let pageHeight: CGFloat = 600
    /// One segment of the view switcher. Both are this wide, as the
    /// guidelines ask of a segmented control, so the longer word sets it.
    static let segmentWidth: CGFloat = 98

    /// `page` is the view the window opens on: the one it was left on
    /// unless a surface that draws the shell names the page it means.
    init(
        store: RotorFSUIStore, performance: RotorFSPerformanceModel,
        page: RotorFSWindowPage? = nil
    ) {
        self.store = store
        self.performance = performance
        _page = State(initialValue: page ?? UserDefaults.standard
            .string(forKey: Self.pageKey)
            .flatMap(RotorFSWindowPage.init(rawValue:)) ?? .connections)
    }

    var body: some View {
        Group {
            switch page {
            case .connections:
                RotorFSPortsView(store: store, performance: performance)
            case .monitoring:
                RotorFSMonitoringView(
                    model: performance, store: store,
                    title: RotorFSActivityTitle.of(cards: store.macCards))
            }
        }
        .frame(minWidth: Self.pageWidth, minHeight: Self.pageHeight)
        // A folder dragged from Finder onto the window starts Share a
        // Folder with that folder, as Share Folder… does with the one its
        // dialog chooses. One folder: several would be several sheets.
        .onDrop(
            of: [.fileURL],
            delegate: RotorFSFolderDropDelegate(
                store: store, isTargeted: $isDropTargeted))
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // The switcher is the shell's and sits in the middle of the bar;
        // each page declares its own trailing items after it.
        .toolbar {
            ToolbarItem(placement: .principal) { pageSwitcher }
        }
        .toolbar(removing: .title)
        .navigationTitle(page.title)
        .focusedSceneValue(\.windowPage, $page)
        .onChange(of: page) { _, page in
            UserDefaults.standard.set(page.rawValue, forKey: Self.pageKey)
            // The selection is the Connections view's. With Monitoring in front the
            // Folder and Mac menus would act on a row nobody can see.
            store.selection = nil
        }
        .onAppear { performance.beginObserving() }
        .onDisappear {
            performance.endObserving()
            // And a closed window shows no selection at all.
            store.selection = nil
        }
        // The store owns each sheet's state and clears it itself when the
        // Agent finishes, so the sheet is presented on the item: the view
        // keeps the last state through the dismissal. Closing the sheet
        // from its edge asks the store, which refuses while the Agent is
        // still working on it.
        .sheet(item: $store.presentedPairing) { state in
            RotorFSPairingSheet(state: state, store: store)
        }
        // The decision sheet, on the Mac the other one is asking to trust.
        // It is the store's own to raise — the host delegate tells the
        // store whether this window is on screen to raise it on — and
        // Pair, Decline and Later (Escape) are the ways out.
        .sheet(item: $store.presentedTrustRequest) { request in
            RotorFSTrustRequestSheet(request: request, store: store)
        }
        .sheet(item: $store.presentedShareFolderSheet) { sheet in
            RotorFSShareFolderSheet(sheet: sheet, store: store)
        }
        // Remove Trust… and Change Access ask in alerts on the window. An
        // alert's dismissal clears the store's state before the button's
        // task runs, so the verbs take the Mac and the share themselves.
        // Remove Trust has no default button: Return must not end every
        // session between two Macs, and Cancel is Escape through its role.
        // Change Access loses nothing and was chosen from a menu, so its
        // verb is the default.
        .alert(
            store.trustRevocation?.alertTitle ?? "",
            item: $store.presentedTrustRevocation
        ) { revocation in
            Button("Cancel", role: .cancel) { store.cancelTrustRevocation() }
            Button("Unpair", role: .destructive) {
                Task { await store.removeTrust(revocation.mac) }
            }
        } message: { revocation in
            Text(revocation.message)
        }
        // Reset RotorFS… erases this Mac's shares, saved connections and
        // trusts, so like Remove Trust it has no default button: Return
        // must not erase them, and Cancel is Escape through its role.
        .alert(
            RotorFSConfigurationResetState.alertTitle,
            item: $store.presentedConfigurationReset
        ) { _ in
            Button("Cancel", role: .cancel) { store.cancelConfigurationReset() }
            Button(RotorFSConfigurationResetState.actionTitle, role: .destructive) {
                Task { await store.resetConfiguration() }
            }
        } message: { reset in
            Text(reset.message)
        }
        .alert(
            store.accessChange?.alertTitle ?? "",
            item: $store.presentedAccessChange
        ) { change in
            Button("Cancel", role: .cancel) { store.cancelAccessChange() }
            Button(change.alertActionTitle) {
                Task {
                    await store.applyAccessChange(
                        change.share, to: change.otherAccess)
                }
            }
            .keyboardShortcut(.defaultAction)
        } message: { change in
            Text(change.warningMessage)
        }
        // Either verb's failure, since neither alert is still up to show it.
        // The title says what went wrong and the message what to do about
        // it; the report code is neither, and Copy Report carries it.
        .alert(
            RotorFSReportCode.display(store.sheetActionError?.message ?? ""),
            item: $store.presentedSheetActionError
        ) { error in
            Button("OK", role: .cancel) { store.dismissSheetActionError() }
                .keyboardShortcut(.defaultAction)
            if let report = error.publicReport(build: RotorFSServiceBuildIdentity.current(), localMac: store.snapshot.localDisplayName ?? "This Mac") {
                Button("Copy Report") { RotorFSPasteboard.copy(report.line) }
            }
        } message: { error in
            Text(error.recovery)
        }
        // Remove Share…, Forget Connection… and a share's switch turned
        // off while a Mac has the folder open ask here too, wherever the
        // row that started them was drawn: one window, one alert.
        .modifier(RotorFSCardConfirmationAlert(store: store))
    }

    /// The Connections view and Monitoring as a segmented control in the toolbar,
    /// where the guidelines allow one to switch views; in the window's body
    /// they ask for a tab view. Its width is two equal segments.
    private var pageSwitcher: some View {
        Picker("View", selection: $page) {
            ForEach(RotorFSWindowPage.allCases) { item in
                Text(item.title)
                    .tag(item)
                    .accessibilityIdentifier(item.identifier)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: CGFloat(RotorFSWindowPage.allCases.count) * Self.segmentWidth)
        .help("Switch between Connections and Monitoring")
        .accessibilityIdentifier("page-switcher")
    }
}

/// The Folder menu or the Mac menu: every command it has, always listed,
/// each enabled while the selection can take it. A menu that hid what it
/// could not do would teach nobody what RotorFS can do.
struct RotorFSMapCommands: View {
    @Bindable var store: RotorFSUIStore
    let groups: [[RotorFSMapCommand]]

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
            if index > 0 { Divider() }
            ForEach(group) { command in
                Button(store.title(of: command)) { store.perform(command) }
                    .disabled(!store.isEnabled(command))
            }
        }
    }
}

/// What a drop on the window or the Dock icon will take: one folder that
/// is a folder to a person too. An app or another package is a directory
/// on disk and a single thing in Finder, and is not shared as a folder.
enum RotorFSFolderDrop {
    static func isFolder(_ url: URL) -> Bool {
        guard url.isFileURL,
              let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
        return values.isDirectory == true && values.isPackage != true
    }
}

/// The window's drop: one item, while Share a Folder can begin. The frame
/// the window draws follows this, so it is never drawn for a drag the
/// window will refuse. Whether the one item is a folder is known only once
/// it is dropped and read, and one that is not is refused with the
/// system's beep rather than taken and ignored.
struct RotorFSFolderDropDelegate: DropDelegate {
    let store: RotorFSUIStore
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.itemProviders(for: [.fileURL]).count == 1 &&
            store.canBeginShareFolder
    }

    func dropEntered(info: DropInfo) { isTargeted = validateDrop(info: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: validateDrop(info: info) ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) { isTargeted = false }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: [.fileURL]).first
        else { return false }
        let store = store
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            Task { @MainActor in
                guard let url, RotorFSFolderDrop.isFolder(url) else {
                    NSSound.beep()
                    return
                }
                // The store ends the access it is handed, as it does for
                // a folder Finder's service sends; begin it here so the
                // two are a pair.
                _ = url.startAccessingSecurityScopedResource()
                if !store.beginShareFolder(from: url) {
                    url.stopAccessingSecurityScopedResource()
                    NSSound.beep()
                }
            }
        }
        return true
    }
}

/// Share Folder… in the window's toolbar: the command ⌘N runs, at the
/// trailing edge on every page. Each page declares it last in its own
/// toolbar, so a control that belongs to the page alone — Monitoring's time
/// range — sits before it; declared once on the shell it would come first.
struct RotorFSShareFolderToolbarItem: ToolbarContent {
    let store: RotorFSUIStore

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            RotorFSShareFolderToolbarButton(store: store)
        }
    }
}

/// The button itself, a view so it reads the store it disables on. Its
/// title shows beside the glyph: a plus alone says add, not what.
private struct RotorFSShareFolderToolbarButton: View {
    @Bindable var store: RotorFSUIStore

    var body: some View {
        Button {
            store.beginShareFolder()
        } label: {
            // The toolbar's glass fits the label closely; 4 pt a side
            // gives the plus and the title the inset Monitoring's range
            // menu has.
            Label("Share Folder…", systemImage: "plus")
                .padding(.horizontal, 4)
        }
        .labelStyle(.titleAndIcon)
        .disabled(!store.canBeginShareFolder)
        .rotorFSHelp(store.shareFolderDisabledReason)
        .accessibilityIdentifier("share-folder-button")
    }
}

/// The window's sheets and alerts, each presented on an optional the store
/// owns. A presentation the system takes down asks the store through these
/// to close it, so the store clears its own state — and refuses while the
/// Agent is still working on it — rather than having nil written past it.
extension RotorFSUIStore {
    fileprivate var presentedPairing: RotorFSPairingSheetState? {
        get { pairing }
        set { if newValue == nil { cancelPairing() } }
    }

    fileprivate var presentedTrustRequest: RotorFSTrustRequestState? {
        get { trustRequest }
        set { if newValue == nil { dismissTrustRequest() } }
    }

    fileprivate var presentedShareFolderSheet: RotorFSShareFolderSheetState? {
        get { shareFolderSheet }
        set { if newValue == nil { cancelShareFolder() } }
    }

    fileprivate var presentedTrustRevocation: RotorFSTrustRevocationState? {
        get { trustRevocation }
        set { if newValue == nil { cancelTrustRevocation() } }
    }

    fileprivate var presentedConfigurationReset: RotorFSConfigurationResetState? {
        get { configurationReset }
        set { if newValue == nil { cancelConfigurationReset() } }
    }

    fileprivate var presentedAccessChange: RotorFSAccessChangeState? {
        get { accessChange }
        set { if newValue == nil { cancelAccessChange() } }
    }

    fileprivate var presentedSheetActionError: RotorFSActionErrorPresentation? {
        get { sheetActionError }
        set { if newValue == nil { dismissSheetActionError() } }
    }
}

/// RotorFS's own windows: the RotorFS window and Settings, told apart from
/// the menu bar's panels and the status item. Each scene's root view
/// reports the window it is in (`RotorFSWindowTag`), so a window is known
/// by what it holds rather than by the identifier SwiftUI gives it: no API
/// documents those, and the Settings window's is a framework spelling that
/// a later macOS may change.
///
/// The table holds its windows weakly, so a freed window leaves it, and an
/// object later made at the same address is never taken for it.
@MainActor
enum RotorFSAppWindows {
    enum Kind: String {
        /// The RotorFS window, whichever of its pages is selected.
        case management
        case settings
    }

    /// Posted with the window as its object once a window is tagged, so
    /// the host recomputes the activation policy and the window's
    /// visibility then rather than at the window's next notification: a
    /// scene's root view can move into its window after the window is on
    /// screen.
    static let didTagWindow = Notification.Name("RotorFSAppWindowsDidTagWindow")

    private static let kinds = NSMapTable<NSWindow, NSString>.weakToStrongObjects()

    static func tag(_ window: NSWindow, as kind: Kind) {
        kinds.setObject(kind.rawValue as NSString, forKey: window)
        NotificationCenter.default.post(name: didTagWindow, object: window)
    }

    /// What `window` is to RotorFS; nil for a window no scene of its tagged.
    static func kind(of window: NSWindow) -> Kind? {
        kinds.object(forKey: window).flatMap { Kind(rawValue: $0 as String) }
    }

    /// The name the RotorFS window's frame is saved under.
    static let frameAutosaveName = "RotorFSWindow"

    /// Puts the RotorFS window back where it was left, at the size it was
    /// left, and keeps saving both. The scene restores nothing by itself,
    /// so an app that teaches people to close its window would reopen it
    /// at the default size and place every time.
    ///
    /// The saved frame is read at once and applied on the next turn of the
    /// main queue: SwiftUI gives a window its default size after the view
    /// moves into it, which undoes a frame restored any earlier and saves
    /// that default over the one being restored. Restored at once, the
    /// place comes back and the size does not.
    static func rememberFrame(of window: NSWindow) {
        guard window.frameAutosaveName != frameAutosaveName else { return }
        let restored = window.setFrameUsingName(frameAutosaveName)
            ? window.frame : nil
        DispatchQueue.main.async {
            if let restored { window.setFrame(restored, display: true) }
            window.setFrameAutosaveName(frameAutosaveName)
        }
    }

    /// Gives the RotorFS window full screen: the green button, Enter Full
    /// Screen and Full Screen Tile. The host calls it whenever RotorFS is a
    /// regular app. SwiftUI sets a window's full-screen behavior from the
    /// activation policy whenever it updates the window, and a window it
    /// opens or orders in while RotorFS lives in the menu bar alone gets
    /// none, which it keeps until SwiftUI's next update: a window opened
    /// from the menu bar, and one back from Hide or from the Dock. While
    /// RotorFS is regular, the scene's principal role makes SwiftUI's own
    /// answer this same one, so the two never disagree.
    static func allowFullScreen() {
        for window in NSApp.windows where kind(of: window) == .management &&
            !window.collectionBehavior.contains(.fullScreenPrimary) {
            window.collectionBehavior.remove([.fullScreenAuxiliary, .fullScreenNone])
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
    }
}

/// Behind a scene's root view, reports the window that view is in to
/// `RotorFSAppWindows`, as `kind`, whenever it moves into one. It draws
/// nothing and takes no clicks.
struct RotorFSWindowTag: NSViewRepresentable {
    let kind: RotorFSAppWindows.Kind

    func makeNSView(context: Context) -> TagView { TagView(kind: kind) }

    func updateNSView(_ view: TagView, context: Context) {}

    final class TagView: NSView {
        private let kind: RotorFSAppWindows.Kind

        init(kind: RotorFSAppWindows.Kind) {
            self.kind = kind
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            RotorFSAppWindows.tag(window, as: kind)
            if kind == .management { RotorFSAppWindows.rememberFrame(of: window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
