import SwiftUI

/// The Connections view: this Mac and every Mac it knows, in three dimensions,
/// the cables between their real receptacles, and two places for the two
/// things RotorFS does. The sidebar holds this Mac's work — its setup, the
/// folders it shares and its ports' switches — and a short list of the
/// other Macs. Another Mac's folders are opened by pointing at it: the
/// camera glides to it and its panel docks at the stage's top-leading
/// corner, with the Mac's card.
///
/// The switches are the ones Settings has (`RotorFSPortPreference`), which
/// the Agent reads at its next poll. Each cable's two ends are the scan's
/// (`RotorFSPeerLink`), and `PortsTopology` makes of them what is drawn.
struct RotorFSPortsView: View {
    @Bindable var store: RotorFSUIStore
    let performance: RotorFSPerformanceModel

    @State private var model = PortsStageModel()
    @State private var localPorts: [RotorFSThunderboltPort] = []
    @State private var receptaclesOff = RotorFSPortPreference.receptaclesOff()
    @FocusState private var sidebarFocus: RotorFSPortsSidebar.Focus?
    @Environment(\.rotorFSLinkColors) private var linkColors
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        page
            .overlay(alignment: .topTrailing) { status }
            .focusedSceneValue(\.portsStage, model)
            .toolbar { RotorFSShareFolderToolbarItem(store: store) }
            .onAppear(perform: read)
            .onChange(of: peers) { old, new in
                // A Mac or a cable came or went, so a port's link may have:
                // the ports are read again. A Mac's state alone changes
                // only what is drawn.
                if old.map(\.id) != new.map(\.id) || old.map(\.links) != new.map(\.links) {
                    read()
                } else {
                    rebuild()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Settings has the same switches, and may have changed one.
                if phase == .active { read() }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UserDefaults.didChangeNotification)
            ) { _ in
                // Settings, in its own window, changed a switch.
                let off = RotorFSPortPreference.receptaclesOff()
                guard off != receptaclesOff else { return }
                receptaclesOff = off
                rebuild()
            }
            // The rates change once a second while the window is open.
            // They are read here, apart from the body, and handed to the
            // model only when they differ, so an idle stage draws nothing.
            .task {
                for await (rates, traffic) in Observations({ (rates, traffic) }) {
                    if model.rates != rates { model.rates = rates }
                    if model.traffic != traffic { model.traffic = traffic }
                }
            }
            .onChange(of: isSettingUp) { _, _ in rebuild() }
            .onChange(of: model.openCount) { _, _ in select(openMac: model.openMacID) }
            .accessibilityIdentifier("connections-window")
    }

    private var page: some View {
        PortsPageView(
            model: model, readColor: linkColors.read,
            writeColor: linkColors.write, setAllowed: setAllowed,
            isDimmed: isServiceDown, focusSidebar: focusSidebar,
            sidebar: { sidebar }, macPanel: macPanel)
    }

    private var sidebar: RotorFSPortsSidebar {
        RotorFSPortsSidebar(
            store: store, model: model,
            readColor: linkColors.read, writeColor: linkColors.write,
            setAllowed: setAllowed, focus: $sidebarFocus)
    }

    /// The open Mac's panel: the card the Connections view draws for it.
    @ViewBuilder
    private func macPanel(_ mac: PortsStageMac) -> some View {
        if let card = store.macCards.first(where: { $0.id == mac.id }) {
            RotorFSMacCard(card: card, store: store)
        }
    }

    /// This Mac was opened from the keyboard on the stage: keyboard focus
    /// goes to its first port in the sidebar, where its work is.
    private func focusSidebar() {
        sidebarFocus = model.topology.thisMac?.ports.first(where: \.isThunderbolt)
            .map { .port($0.id) }
    }

    /// The Mac menu acts on the Mac whose panel is open, and the Folder
    /// menu on a folder clicked in it. Closing the panel clears both: the
    /// menus never act on a row nobody can see. A share selected in the
    /// sidebar stays selected.
    private func select(openMac id: PortsStageMac.ID?) {
        if let id, store.macCards.contains(where: { $0.id == id }) {
            store.selection = .mac(id)
            return
        }
        switch store.selection {
        case .mac, .folder: store.selection = nil
        case .share, nil: break
        }
    }

    /// The line under this Mac's name while its setup is unfinished.
    static let settingUpLine = "Setting up"

    private var isSettingUp: Bool { store.setupChecklist.mode == .checklist }

    /// The service cannot say what is true: the stage keeps the last
    /// layout, dimmed, and the sidebar's checklist says why.
    private var isServiceDown: Bool {
        if case .unavailable = store.snapshot.serviceHealth { return true }
        return false
    }

    /// What is true of the window for a moment and of no Mac, such as a
    /// refresh the user asked for. In the stage's top-trailing corner,
    /// beside the sidebar; the panel owns the top-leading one.
    private var status: some View {
        HStack(spacing: 8) {
            if store.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Refreshing")
            }
        }
        .padding(.top, 12)
        .padding(.trailing, PortsStageMetrics.sidebarReserve - PortsStageMetrics.panelInset + 14)
    }

    /// Every Mac the Connections view lists, with the cables to each as the scan
    /// has them and what the view says of it.
    private var peers: [PortsPeer] {
        let scanned = store.snapshot.physicalPeers.filter(\.isPresent)
        return store.macCards.map { card in
            // A paired Mac's scan entry names its trust; one on the cable
            // that is not paired yet is known by its discovery alone.
            let found = scanned.first {
                card.trustID != nil && $0.trustedPeerID == card.trustID
            } ?? scanned.first { $0.id == card.discoveryID }
            let state = PortsMacState.of(card: card)
            return PortsPeer(
                id: card.id, name: card.displayName,
                modelCode: card.hardwareModel ?? found?.hardwareModel,
                links: found?.links ?? [],
                network: state.isPaired && card.isOnline
                    ? PortsNetwork.reaching(
                        route: card.route?.link,
                        lastAuthenticated: store.snapshot.trustedMacs.first {
                            $0.id == card.trustID
                        }?.lastAuthenticatedLinkClass)
                    : nil,
                isOnline: card.isOnline, state: state)
        }
    }

    private func read() {
        localPorts = RotorFSThunderboltPorts.read() ?? []
        receptaclesOff = RotorFSPortPreference.receptaclesOff()
        rebuild()
    }

    private func rebuild() {
        model.topology = PortsTopology.build(
            localName: store.snapshot.localDisplayName ?? "This Mac",
            localModelCode: MacModelCatalogue.localModelCode(),
            localPorts: localPorts, receptaclesOff: receptaclesOff, peers: peers)
        // While setup is unfinished this Mac stands dimmed, and says why;
        // the sidebar's checklist says what is left.
        if isSettingUp, let index = model.topology.macs.firstIndex(where: \.isThisMac) {
            model.topology.macs[index].status = Self.settingUpLine
            model.topology.macs[index].isAway = true
        }
        // A port or a Mac that is open and has gone closes, and the camera
        // goes back.
        if let selected = model.selectedPortID, model.topology.port(selected) == nil {
            model.close()
        }
        if let open = model.openMacID, !model.topology.macs.contains(where: { $0.id == open }) {
            model.close()
        }
    }

    /// The switch of one of this Mac's ports, which is the one Settings has
    /// for it. The Agent reads it at its next poll.
    private func setAllowed(_ id: PortsStagePort.ID, _ allowed: Bool) {
        guard let receptacle = model.topology.port(id)?.receptacle else { return }
        RotorFSPortPreference.setAllowed(allowed, receptacle: receptacle)
        receptaclesOff = RotorFSPortPreference.receptaclesOff()
        rebuild()
    }

    private func rate(for card: RotorFSMacCardPresentation) -> RotorFSPerformanceRate {
        card.trustID.flatMap { performance.ratesByTrust[$0] } ?? .zero
    }

    /// Each Mac's rates as the Connections view writes them, for the Macs that
    /// are moving bytes.
    private var rates: [PortsStageMac.ID: PortsRateText] {
        var texts: [PortsStageMac.ID: PortsRateText] = [:]
        for card in store.macCards {
            let rate = rate(for: card)
            guard rate.readBytesPerSecond > 0 || rate.writeBytesPerSecond > 0 else { continue }
            texts[card.id] = PortsRateText(
                read: RotorFSPerformanceUnits.rate(rate.readBytesPerSecond),
                write: RotorFSPerformanceUnits.rate(rate.writeBytesPerSecond))
        }
        return texts
    }

    /// How bright each Mac's cables are drawn for its traffic. The rates
    /// are read once a second, so a cable steps no faster than that; in Low
    /// Power Mode it does not step at all, and the rates stay as text.
    private var traffic: [PortsStageMac.ID: Int] {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return [:] }
        var steps: [PortsStageMac.ID: Int] = [:]
        for card in store.macCards {
            let rate = rate(for: card)
            let step = PortsStageModel.trafficStep(
                bytesPerSecond: max(rate.readBytesPerSecond, rate.writeBytesPerSecond))
            if step > 0 { steps[card.id] = step }
        }
        return steps
    }
}

extension FocusedValues {
    /// The key window's stage, for the View menu's Fit All Computers.
    @Entry var portsStage: PortsStageModel?
}

/// The sidebar: this Mac's work, and the other Macs as a list.
///
/// This Mac's card comes first, without its chrome: the welcome and the
/// setup checklist while setup is unfinished, the folders this Mac shares
/// with their switches and menus once it is done, and the offer to turn
/// notifications on. Under it are this Mac's ports, each with its switch,
/// and the other Macs, each a row that opens its panel on the stage. The
/// list is the way to every Mac by keyboard and VoiceOver that never needs
/// the stage: Up and Down Arrow move along it and Return opens a Mac.
struct RotorFSPortsSidebar: View {
    /// What in the sidebar has keyboard focus.
    enum Focus: Hashable {
        case port(PortsStagePort.ID)
        case mac(PortsStageMac.ID)
    }

    @Bindable var store: RotorFSUIStore
    let model: PortsStageModel
    let readColor: Color
    let writeColor: Color
    let setAllowed: (PortsStagePort.ID, Bool) -> Void
    var focus: FocusState<Focus?>.Binding

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                RotorFSThisMacCard(store: store)
                if let mac = model.topology.thisMac, !mac.ports.isEmpty {
                    ports(of: mac)
                }
                otherMacs
            }
            .padding(EdgeInsets(top: 16, leading: 16, bottom: 20, trailing: 16))
        }
        .scrollIndicators(.automatic)
        // Esc closes the panel a row opened, as it does on the stage.
        .onKeyPress(.escape) {
            guard model.focus != nil else { return .ignored }
            model.close()
            return .handled
        }
        .accessibilityIdentifier("ports-sidebar")
    }

    // MARK: Ports

    private func ports(of mac: PortsStageMac) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RotorFSCardCaption("Ports")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(mac.ports.filter(\.isThunderbolt)) { port in
                    PortsListRow(
                        port: port, mac: mac, setAllowed: { setAllowed(port.id, $0) },
                        open: { model.open(port: port.id) })
                        .background {
                            if model.selectedPortID == port.id { RotorFSSelectionGround() }
                        }
                        .focusable()
                        .focused(focus, equals: .port(port.id))
                        .onKeyPress(keys: [.return], phases: .down) { _ in
                            model.open(port: port.id)
                            return .handled
                        }
                        .accessibilityIdentifier("ports-row-\(port.id)")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ports-list")
    }

    // MARK: Other Macs

    private var others: [PortsStageMac] { model.topology.otherMacs }

    @ViewBuilder
    private var otherMacs: some View {
        VStack(alignment: .leading, spacing: 4) {
            RotorFSCardCaption("Other computers")
            if others.isEmpty {
                placeholder
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(others) { mac in
                        PortsOtherMacRow(
                            mac: mac, rate: model.rates[mac.id],
                            readColor: readColor, writeColor: writeColor)
                            .background {
                                if model.openMacID == mac.id { RotorFSSelectionGround() }
                            }
                            .onTapGesture { model.open(mac: mac.id) }
                            .focusable()
                            .focused(focus, equals: .mac(mac.id))
                            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                                model.open(mac: mac.id)
                                return .handled
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                PortsStageMetrics.spokenLabel(for: mac, rate: model.rates[mac.id]))
                            .accessibilityAddTraits(
                                model.openMacID == mac.id ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { model.open(mac: mac.id) }
                            .accessibilityIdentifier("other-mac-row-\(mac.id)")
                    }
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    move(by: press.key == .upArrow ? -1 : 1)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("other-macs")
    }

    /// Up and Down Arrow go along the list, and stop at its ends.
    private func move(by step: Int) -> KeyPress.Result {
        guard case .mac(let id) = focus.wrappedValue,
              let index = others.firstIndex(where: { $0.id == id })
        else { return .ignored }
        let next = index + step
        guard others.indices.contains(next) else { return .handled }
        focus.wrappedValue = .mac(others[next].id)
        return .handled
    }

    /// No other Mac yet, or the list cannot be read: the Connections view's own
    /// words for both, and Looking on Thunderbolt… while it looks. The
    /// stage shows this Mac alone from its port side.
    @ViewBuilder
    private var placeholder: some View {
        if store.snapshot.serviceHealth != .checking {
            RotorFSOtherMacsPlaceholder(
                outage: store.snapshot.macsOutage,
                isLooking: store.snapshot.serviceAvailable &&
                    store.snapshot.physicalPeerScanFailure == nil,
                scanFailure: store.snapshot.physicalPeerScanFailure,
                awaitsSetup: store.snapshot.registrationNeedsApproval,
                localNetworkStore:
                    store.snapshot.awaitsLocalNetworkPermission ? store : nil)
        }
    }
}
