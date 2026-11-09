import AppKit
import SwiftUI

/// One of the three views the window's sidebar selects. The raw value is
/// the identifier's own suffix, so a row cannot be given a name in one
/// place and an identifier in another.
enum RotorFSWindowPage: String, CaseIterable, Identifiable, Sendable {
    case map
    case network
    case monitoring

    var id: Self { self }

    /// The row's label, and — since the selected row names the window —
    /// the window's title while it is selected.
    var title: String {
        switch self {
        case .map: return "Map"
        case .network: return "Network"
        case .monitoring: return "Monitoring"
        }
    }

    /// The SF Symbol each page shows in the sidebar.
    var systemImage: String {
        switch self {
        case .map: return "point.3.connected.trianglepath.dotted"
        case .network: return "network"
        case .monitoring: return "chart.xyaxis.line"
        }
    }

    var identifier: String { "sidebar-\(rawValue)" }

    /// The page's View menu shortcut: ⌘1, ⌘2 and ⌘3 in the sidebar's
    /// order, as Finder numbers its views.
    var shortcut: KeyEquivalent {
        switch self {
        case .map: return "1"
        case .network: return "2"
        case .monitoring: return "3"
        }
    }
}

extension FocusedValues {
    /// The page the key RotorFS window shows, for the View menu to read
    /// and set. Nil while no RotorFS window is key.
    @Entry var windowPage: Binding<RotorFSWindowPage>?
}

/// The View menu's pages: one item each, checked for the page in front,
/// with the page's shortcut. The sidebar selects the same state, so the
/// menu and the list can never disagree about which page is showing, and
/// with the sidebar hidden the menu still reaches every page.
struct RotorFSPageCommands: View {
    @FocusedBinding(\.windowPage) private var page

    var body: some View {
        ForEach(RotorFSWindowPage.allCases) { item in
            Toggle(item.title, isOn: Binding(
                get: { page == item },
                set: { if $0 { page = item } }))
                .keyboardShortcut(item.shortcut, modifiers: .command)
                .disabled(page == nil)
        }
        Divider()
    }
}

/// The RotorFS window: a 200 pt source list and, beside it, the view that
/// list selects. The Map is one of the three and still the one every
/// launch opens on.
///
/// Every sheet and alert the app raises is presented here rather than on
/// the Map. They are the window's — one window, one flow — and on the Map
/// they would exist only while the Map was the page in front: a trust
/// request arriving while the reader sat on Network would be raised into
/// a sheet that is not in the hierarchy, and Remove Trust… from a Network
/// row's details popover would have nowhere to appear.
///
/// The performance model is observed for the window's life for the same
/// reason. As one page of three the Map would idle the one-second poller
/// exactly while Network shows live rates, and the minute Monitoring draws
/// would split wherever the reader changed view.
struct RotorFSWindowView: View {
    @Bindable var store: RotorFSUIStore
    /// The app-lifetime performance model; the window is one of its
    /// observers, so the poller runs at one second only while it is open.
    let performance: RotorFSPerformanceModel
    /// Which of the three is in front. The window reopens on the page it
    /// was left on, as Settings reopens on its pane; a first launch opens
    /// on the Map.
    @State private var page: RotorFSWindowPage
    static let pageKey = "RotorFSWindowPage"

    /// The sidebar's width and the page's least width. The window holds
    /// the two side by side, and narrower than both together it hides the
    /// sidebar, so a page is never drawn narrower than its 920 pt.
    static let sidebarWidth: CGFloat = 200
    static let pageWidth: CGFloat = 920
    private static var widthWithSidebar: CGFloat { sidebarWidth + pageWidth }

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// Whether the window's width hid the sidebar, so that widening the
    /// window shows it again. A sidebar the reader hid stays hidden.
    @State private var sidebarHiddenByWidth = false
    @State private var width: CGFloat = 0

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
            .flatMap(RotorFSWindowPage.init(rawValue:)) ?? .map)
    }

    /// Hides the sidebar while the window is too narrow for it beside the
    /// page, and shows it again once the window is wide enough, unless the
    /// reader hid it.
    private func fitSidebar() {
        if width < Self.widthWithSidebar {
            guard columnVisibility != .detailOnly else { return }
            sidebarHiddenByWidth = true
            columnVisibility = .detailOnly
        } else if sidebarHiddenByWidth {
            sidebarHiddenByWidth = false
            columnVisibility = .all
        }
    }

    /// The reader showed the sidebar in a window too narrow for it: the
    /// window grows by the sidebar's width toward its leading edge, so the
    /// page keeps its width and stays where it was. Where the screen has
    /// no room for that, the sidebar hides again.
    private func growForSidebar() {
        guard let window = NSApp.windows.first(where: {
                  $0.isVisible && RotorFSAppWindows.kind(of: $0) == .management }),
              let screen = window.screen?.visibleFrame else {
            fitSidebar()
            return
        }
        var frame = window.frame
        frame.size.width += Self.sidebarWidth
        frame.origin.x = min(max(frame.origin.x - Self.sidebarWidth, screen.minX),
                             screen.maxX - frame.width)
        if frame.width <= screen.width { window.setFrame(frame, display: true) }
        if window.frame.width < Self.widthWithSidebar {
            sidebarHiddenByWidth = true
            columnVisibility = .detailOnly
        }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(RotorFSWindowPage.allCases, selection: selection) { item in
                Label(item.title, systemImage: item.systemImage)
                    .accessibilityIdentifier(item.identifier)
            }
            .listStyle(.sidebar)
            // One value and not a min/ideal/max triple: 200 pt beside the
            // page's 920 is the window's 1120, and a width the reader could
            // drag would move a number the Map's layout rests on.
            .navigationSplitViewColumnWidth(Self.sidebarWidth)
            .accessibilityIdentifier("sidebar")
        } detail: {
            Group {
                switch page {
                case .map:
                    RotorFSMapView(store: store, performance: performance)
                case .network:
                    RotorFSNetworkView(store: store, performance: performance)
                case .monitoring:
                    RotorFSMonitoringView(
                        model: performance, store: store,
                        title: RotorFSActivityTitle.of(cards: store.macCards))
                }
            }
            // No least width of its own, so the sidebar does not add to the
            // window's: below 1120 pt the sidebar hides and the page has
            // the whole window.
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        // The window's floor: the page's 920 pt with the sidebar hidden,
        // and 600 pt of page under the toolbar. The height is set here and
        // not on the pages, because a split view adds the toolbar to a
        // detail's own minimum height twice, which would make the floor
        // 652 pt of page.
        .frame(minWidth: Self.pageWidth, minHeight: 600)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            self.width = width
            fitSidebar()
        }
        .onChange(of: columnVisibility) { _, visibility in
            if visibility == .detailOnly {
                // Hidden in a window wide enough for it: the reader's.
                if width >= Self.widthWithSidebar { sidebarHiddenByWidth = false }
            } else {
                sidebarHiddenByWidth = false
                if width < Self.widthWithSidebar { growForSidebar() }
            }
        }
        .navigationTitle(page.title)
        .focusedSceneValue(\.windowPage, $page)
        .onChange(of: page) { _, page in
            UserDefaults.standard.set(page.rawValue, forKey: Self.pageKey)
        }
        .onAppear { performance.beginObserving() }
        .onDisappear { performance.endObserving() }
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
        // Trust, Don't Trust and Not Now (Escape) are the ways out.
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
            Button("Remove Trust", role: .destructive) {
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
        // The title says what went wrong in the sentence alone; the report
        // code goes with the recovery in the message, where a title's
        // reader does not have to read past it.
        .alert(
            store.sheetActionError?.message ?? "",
            item: $store.presentedSheetActionError
        ) { error in
            Button("OK", role: .cancel) { store.dismissSheetActionError() }
                .keyboardShortcut(.defaultAction)
            if let report = error.publicReport(build: RotorFSServiceBuildIdentity.current(), localMac: store.snapshot.localDisplayName ?? "This Mac") {
                Button("Copy Report") { RotorFSPasteboard.copy(report.line) }
            }
        } message: { error in
            Text(RotorFSReportCode.matching(error.message).map {
                "\(error.recovery) \($0.code)"
            } ?? error.recovery)
        }
        // Remove Share… and Forget Connection… ask here too, wherever the
        // row that started them was drawn: one window, one alert.
        .modifier(RotorFSCardConfirmationAlert(store: store))
    }

    /// A source list can be deselected, and the window cannot be on no
    /// page: a deselection keeps the page that was showing.
    private var selection: Binding<RotorFSWindowPage?> {
        Binding(get: { page }, set: { page = $0 ?? page })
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
            if let window { RotorFSAppWindows.tag(window, as: kind) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
