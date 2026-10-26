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

    var body: some View {
        NavigationSplitView {
            List(RotorFSWindowPage.allCases, selection: selection) { item in
                Label(item.title, systemImage: item.systemImage)
                    .accessibilityIdentifier(item.identifier)
            }
            .listStyle(.sidebar)
            // One value and not a min/ideal/max triple: 200 pt beside the
            // Map's own 920 is the window's 1120, and a width the reader
            // could drag would move a number the Map's layout rests on.
            .navigationSplitViewColumnWidth(200)
            .accessibilityIdentifier("sidebar")
        } detail: {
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
        .sheet(item: Binding(
            get: { store.pairing },
            set: { if $0 == nil { store.cancelPairing() } }
        )) { state in
            RotorFSPairingSheet(state: state, store: store)
        }
        // The decision sheet, on the Mac the other one is asking to trust.
        // It is the store's own to raise — the host delegate tells the
        // store whether this window is on screen to raise it on — and
        // Trust, Don't Trust and Not Now (Escape) are the ways out.
        .sheet(item: Binding(
            get: { store.trustRequest },
            set: { if $0 == nil { store.dismissTrustRequest() } }
        )) { request in
            RotorFSTrustRequestSheet(request: request, store: store)
        }
        .sheet(item: Binding(
            get: { store.shareFolderSheet },
            set: { if $0 == nil { store.cancelShareFolder() } }
        )) { sheet in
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
            isPresented: Binding(
                get: { store.trustRevocation != nil },
                set: { if !$0 { store.cancelTrustRevocation() } }),
            presenting: store.trustRevocation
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
            isPresented: Binding(
                get: { store.configurationReset != nil },
                set: { if !$0 { store.cancelConfigurationReset() } }),
            presenting: store.configurationReset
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
            isPresented: Binding(
                get: { store.accessChange != nil },
                set: { if !$0 { store.cancelAccessChange() } }),
            presenting: store.accessChange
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
            isPresented: Binding(
                get: { store.sheetActionError != nil },
                set: { if !$0 { store.dismissSheetActionError() } }),
            presenting: store.sheetActionError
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
