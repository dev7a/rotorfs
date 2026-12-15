//
//  PortsStageView.swift
//
//  The stage under the window's sidebar: the RealityKit surface, the
//  pointer and keyboard on it, and what SwiftUI draws over it — each Mac's
//  name, which is a button that opens it, the panel docked at the
//  top-leading corner for the Mac or port that is open, the legend, Stack
//  and Fit.
//
//  The sidebar over it, the panel and the Other Macs list do everything
//  this view does, so nothing here is the only way to do anything.
//

import AppKit
import RealityKit
import SwiftUI

struct PortsStageView<MacPanel: View>: View {
    let model: PortsStageModel
    /// The Connections view's colours for the two directions.
    let readColor: Color
    let writeColor: Color
    /// Turns a port of this Mac on or off for folders.
    let setAllowed: (PortsStagePort.ID, Bool) -> Void
    /// Keyboard activation of This Mac takes focus to its work in the sidebar.
    let focusSidebar: () -> Void
    /// What the open Mac's panel holds under its name: its folders and what
    /// can be done with them, which the window knows and the stage does not.
    @ViewBuilder let macPanel: (PortsStageMac) -> MacPanel
    /// How much of the stage's trailing edge the sidebar floating over it
    /// covers, with its margins.
    var trailingReserve: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var scene = PortsStageScene()
    @State private var lastTranslation: CGSize?
    @State private var eventMonitor: Any?
    /// Where a secondary-button drag that moves the stage last was, in the
    /// window.
    @State private var panPoint: NSPoint?
    @State private var isPointerInside = false
    @FocusState private var isFocused: Bool
    /// The Mac the arrow keys are on while the stage has keyboard focus.
    @State private var keyedMacID: PortsStageMac.ID?
    /// Where the docked panel is drawn, which no name shows from under.
    @State private var panelFrame: CGRect?
    /// Desktop Macs drawn on top of each other, as they are often kept.
    @AppStorage(PortsStageMetrics.stacksDesktopsKey) private var stacksDesktops = false

    private var appearance: StageAppearance {
        StageAppearance(
            colorScheme: colorScheme, reduceMotion: reduceMotion,
            increaseContrast: contrast == .increased,
            reduceTransparency: reduceTransparency)
    }

    private var buildKey: [String] {
        shape + ["\(colorScheme)", "\(contrast)"]
    }

    /// What the scene's geometry follows: the topology, and how it is laid
    /// out.
    private var shape: [String] {
        model.topology.shape + [stacksDesktops ? "stacked" : "apart"]
    }

    /// A rack needs two desktop Macs.
    private var canStack: Bool { model.topology.canStackDesktops }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                PortsStageSurface(
                    scene: scene, model: model, appearance: appearance,
                    buildKey: buildKey, install: install)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(drag)
                    .simultaneousGesture(tap)
                    .onContinuousHover(coordinateSpace: .local, perform: hover)
                    .accessibilityHidden(true)
                names(stage: proxy.frame(in: .global))
                panel(in: proxy.size)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.focus)
            .onAppear {
                scene.viewport = proxy.size
                scene.trailingReserve = trailingReserve
                scene.panelReserve = PortsStageMetrics.panelReserve(
                    stageWidth: proxy.size.width - trailingReserve)
            }
            .onChange(of: proxy.size) { old, new in
                scene.viewport = new
                scene.panelReserve = PortsStageMetrics.panelReserve(
                    stageWidth: new.width - trailingReserve)
                scene.reframe(previousViewport: old, model: model)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .overlay(alignment: .bottomLeading) { legend }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 8) {
                if canStack { stackToggle }
                fitButton
            }
            // Beside the sidebar, which floats over the stage's trailing edge.
            .padding(.trailing, 14 + max(trailingReserve - PortsStageMetrics.panelInset, 0))
            .padding(.bottom, 10)
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            let step = press.key == .leftArrow ? -1 : 1
            // ⌥ turns the stage; the arrows alone go from Mac to Mac.
            if press.modifiers.contains(.option) {
                scene.turn(by: Double(step) * .pi / 8)
            } else {
                moveKeyed(by: step)
            }
            return .handled
        }
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard let id = keyedMacID else { return .ignored }
            open(id, movesFocusToSidebar: true)
            return .handled
        }
        .onKeyPress(.escape) {
            guard let focus = model.focus else { return .ignored }
            close(returningTo: focus)
            return .handled
        }
        .onChange(of: model.topology.macs.map(\.id)) { _, ids in
            if let keyed = keyedMacID, !ids.contains(keyed) { keyedMacID = nil }
        }
        .onAppear(perform: startEventMonitor)
        .onDisappear(perform: stopEventMonitor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mac computers, in three dimensions")
        .accessibilityHint("Left and Right Arrow move between computers. Return opens one.")
        .accessibilityIdentifier("ports-stage")
    }

    private func install(into renderer: RealityRenderer) {
        let palette = StagePalette(appearance: appearance)
        if let environment = try? StageMesh.environment(
            background: palette.background.cgColor, lift: palette.backgroundLift.cgColor
        ) {
            renderer.lighting.resource = environment
        }
        renderer.cameraSettings.colorBackground = .color(palette.background.cgColor)
        scene.appearance = appearance
        let shape = shape
        let layout = model.topology.layoutShape + [stacksDesktops ? "stacked" : "apart"]
        scene.install(
            topology: model.topology, palette: palette, into: renderer,
            keepingPose: scene.installedLayout == layout, stacked: stacksDesktops)
        scene.installedShape = shape
        scene.installedLayout = layout
    }

    // MARK: - Opening and closing

    /// Opens a Mac: the camera glides to it and its panel docks. Keyboard
    /// activation of This Mac takes focus to its sidebar controls.
    private func open(_ id: PortsStageMac.ID, movesFocusToSidebar: Bool = false) {
        keyedMacID = id
        model.open(mac: id)
        if movesFocusToSidebar && model.topology.thisMac?.id == id {
            focusSidebar()
        } else {
            // The stage takes the keys: Esc closes, the arrows go on.
            isFocused = true
        }
    }

    /// Closes the open panel, puts the camera back and leaves the arrow
    /// keys on the Mac it was for.
    private func close(returningTo focus: PortsStageFocus) {
        switch focus {
        case .mac(let id): keyedMacID = id
        case .port(let id): keyedMacID = model.topology.mac(of: id)?.id
        }
        model.close()
        isFocused = true
    }

    /// The arrow keys go from Mac to Mac in the sidebar's order — this Mac,
    /// then Other Macs — which stays put while the camera turns. With a Mac
    /// open, the next one opens in its place.
    private func moveKeyed(by step: Int) {
        let order = model.topology.macs.map(\.id)
        guard !order.isEmpty else { return }
        let next: Int
        if let keyed = keyedMacID, let index = order.firstIndex(of: keyed) {
            next = (index + step + order.count) % order.count
        } else {
            next = step > 0 ? 0 : order.count - 1
        }
        keyedMacID = order[next]
        if case .mac = model.focus, model.hasPanel, order[next] != model.topology.thisMac?.id {
            model.open(mac: order[next])
        }
    }

    // MARK: - Input

    /// A drag turns the stage; with Shift held, it moves the stage across
    /// the view, as a secondary-button drag does. Shift can be pressed or
    /// let go along the way.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                let last = lastTranslation ?? .zero
                let deltaX = value.translation.width - last.width
                let deltaY = value.translation.height - last.height
                if NSEvent.modifierFlags.contains(.shift) {
                    scene.pan(deltaX: deltaX, deltaY: deltaY)
                } else {
                    scene.orbit(deltaX: deltaX, deltaY: deltaY)
                }
                lastTranslation = value.translation
            }
            .onEnded { _ in lastTranslation = nil }
    }

    /// A click on a receptacle opens its panel, where the switch is; on a
    /// Mac, opens that Mac; on the empty floor, closes whichever is open and
    /// puts the camera back. It never turns a port on or off by itself: a
    /// stray click while turning the stage must not downgrade an open
    /// folder.
    private var tap: some Gesture {
        SpatialTapGesture(coordinateSpace: .local).onEnded { value in
            if let port = scene.portID(at: value.location) {
                isFocused = true
                keyedMacID = model.topology.mac(of: port)?.id
                model.open(port: port)
            } else if let mac = scene.macID(at: value.location) {
                open(mac)
            } else {
                isFocused = true
                model.close()
            }
        }
    }

    private func hover(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            isPointerInside = true
            let id = scene.portID(at: point)
            if model.hoveredPortID != id { model.hoveredPortID = id }
        case .ended:
            isPointerInside = false
            if model.hoveredPortID != nil { model.hoveredPortID = nil }
        }
    }

    /// While the pointer is over the stage, the wheel zooms it and a drag
    /// with the secondary button — two fingers pressed on a trackpad —
    /// moves it. Elsewhere they go to whatever is under the pointer.
    private func startEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .rightMouseDown, .rightMouseDragged, .rightMouseUp]
        ) { event in
            // Only a wheel turned or a button pressed over this stage in its
            // own window: one meant for the sidebar or the panel, or for
            // another window, goes on.
            let isOverStage = isPointerInside && event.window != nil
                && event.window === scene.surface?.window
            switch event.type {
            case .rightMouseDown:
                panPoint = isOverStage ? event.locationInWindow : nil
                return panPoint == nil ? event : nil
            case .rightMouseDragged:
                guard let last = panPoint else { return event }
                let point = event.locationInWindow
                // The window counts up; the stage counts down.
                scene.pan(deltaX: point.x - last.x, deltaY: last.y - point.y)
                panPoint = point
                return nil
            case .rightMouseUp:
                guard panPoint != nil else { return event }
                panPoint = nil
                return nil
            default:
                guard isOverStage else { return event }
                // Fingers pressed to move the stage don't also zoom it.
                if panPoint == nil { scene.dolly(by: -Double(event.scrollingDeltaY)) }
                return nil
            }
        }
    }

    private func stopEventMonitor() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        panPoint = nil
    }

    // MARK: - Names

    /// The names are a view of their own: they follow the projection,
    /// which changes on every frame the camera moves, and nothing else in
    /// the stage needs drawing again then.
    private func names(stage: CGRect) -> some View {
        // No name shows from under the sidebar either.
        let sidebar = CGRect(
            x: stage.maxX - trailingReserve, y: stage.minY,
            width: trailingReserve, height: stage.height)
        return PortsStageNames(
            projection: scene.projection, macs: model.topology.macs, rates: model.rates,
            readColor: readColor, writeColor: writeColor,
            openMacID: openMacID,
            ringedMacID: isFocused ? keyedMacID : nil,
            obstacles: (model.hasPanel ? [panelFrame].compactMap { $0 } : [])
                + (trailingReserve > 0 ? [sidebar] : []),
            open: { open($0) })
    }

    /// The Mac that is open, or whose port is.
    private var openMacID: PortsStageMac.ID? {
        switch model.focus {
        case .mac(let id): id
        case .port(let id): model.topology.mac(of: id)?.id
        case nil: nil
        }
    }

    // MARK: - Panel

    /// The open Mac's or port's panel, docked at the stage's top-leading
    /// corner, so every panel opens in one place and the stage's other side
    /// stays clear.
    @ViewBuilder
    private func panel(in size: CGSize) -> some View {
        if let focus = model.focus, model.hasPanel {
            Group {
                switch focus {
                case .mac(let id):
                    if let mac = model.topology.macs.first(where: { $0.id == id }) {
                        PortsPanel(
                            title: mac.name, subtitle: mac.status,
                            rate: model.rates[mac.id], readColor: readColor,
                            writeColor: writeColor, close: { close(returningTo: focus) }
                        ) {
                            macPanel(mac)
                        }
                        // Another Mac's panel is a panel of its own: no
                        // popover or scroll position carries over.
                        .id(mac.id)
                        .accessibilityIdentifier("ports-mac-panel")
                    }
                case .port(let id):
                    if let port = model.topology.port(id), let mac = model.topology.mac(of: id) {
                        PortsPanel(
                            title: port.name, subtitle: mac.isThisMac ? "This Mac" : mac.name,
                            close: { close(returningTo: focus) }
                        ) {
                            PortsPortPanel(
                                port: port, mac: mac, topology: model.topology,
                                rates: model.rates, readColor: readColor,
                                writeColor: writeColor,
                                setAllowed: { setAllowed(id, $0) },
                                show: { open($0) })
                        }
                        .id(id)
                        .accessibilityIdentifier("ports-port-panel")
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                panelFrame = $0
            }
            .frame(width: PortsStageMetrics.panelWidth(stageWidth: size.width - trailingReserve))
            // Clear of the legend and the stage's buttons along the bottom.
            .frame(maxHeight: max(size.height - PortsStageMetrics.panelInset - 44, 120), alignment: .top)
            .padding(PortsStageMetrics.panelInset)
            .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
        }
    }

    // MARK: - Legend and buttons

    /// The line styles drawn now, and only those.
    private var legend: some View {
        let styles = Set(model.topology.cables.map(\.style))
        return HStack(spacing: 16) {
            if styles.contains(.carrying) {
                legendItem("Carrying folders") {
                    Capsule().fill(Color(nsColor: PortsStageScene.cableColor))
                        .frame(width: 18, height: 4)
                }
            }
            if styles.contains(.off) {
                legendItem("Off for RotorFS") {
                    Capsule().fill(.quaternary).frame(width: 18, height: 4)
                }
            }
            if styles.contains(.notPaired) {
                legendItem("Not paired") {
                    PortsDashes(color: Color(nsColor: PortsStageScene.notPairedColor))
                }
            }
            if styles.contains(.reconnecting) {
                legendItem("Reconnecting") {
                    PortsDashes(color: Color(nsColor: PortsStageScene.reconnectingColor))
                }
            }
            if !model.topology.networkMacs.isEmpty {
                legendItem("Network") {
                    PortsDashes(
                        color: Color(nsColor: PortsStageScene.networkColor), dash: 2, gap: 3)
                }
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.leading, 18)
        .padding(.bottom, 14)
        .accessibilityHidden(true)
    }

    private func legendItem(_ title: String, @ViewBuilder swatch: () -> some View) -> some View {
        HStack(spacing: 6) {
            swatch()
            Text(title)
        }
    }

    private var fitButton: some View {
        Button {
            model.fit()
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .help(model.focus == nil ? "Fit all computers" : "Fit the open Mac")
        .accessibilityLabel(model.focus == nil ? "Fit All Computers" : "Fit the Open Mac")
    }

    private var stackToggle: some View {
        Toggle(isOn: $stacksDesktops) {
            Image(systemName: "square.stack.3d.up")
        }
        .toggleStyle(.button)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .help("Stack desktop computers")
        .accessibilityLabel("Stack Desktop Computers")
    }
}

/// The stage's measures and words that do not depend on what its panel
/// holds.
@MainActor
enum PortsStageMetrics {
    /// The sidebar's width.
    static let sidebarWidth: CGFloat = 280
    /// The space the sidebar and its margins take from the stage's
    /// trailing edge.
    static var sidebarReserve: CGFloat { sidebarWidth + panelInset * 2 }
    /// Where Stack Desktop Computers is kept, for the stage and the View menu.
    static let stacksDesktopsKey = "RotorFSPortsStacksDesktops"

    /// What VoiceOver reads for a Mac's name: its name, the line under it
    /// and its rate, in words.
    static func spokenLabel(for mac: PortsStageMac, rate: PortsRateText?) -> String {
        var parts = [mac.name]
        if mac.isThisMac { parts.append("this Mac") }
        if let status = mac.status {
            parts += status.components(separatedBy: " \u{00B7} ")
        }
        if let rate {
            parts.append("reading \(rate.read)")
            parts.append("writing \(rate.write)")
        }
        return parts.joined(separator: ", ")
    }

    /// The symbol the Connections view draws the same link with.
    static func symbolName(for network: PortsNetwork) -> String {
        switch network {
        case .ethernet: ethernetSymbolName
        case .wifi: "wifi"
        case .other: "network"
        }
    }

    /// The Ethernet symbol this system holds: the name the cable connector
    /// goes by has changed between symbol sets, and one that resolves to
    /// nothing draws a blank. Asked once.
    static let ethernetSymbolName: String = {
        for name in ["cable.connector.horizontal", "cable.connector"]
            where NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil {
            return name
        }
        return "network"
    }()

    static let nameHeight: CGFloat = 60
    static let nameWidth: CGFloat = 220

    /// A docked panel's width: narrower in the stage the least window
    /// leaves, so the Mac it opens still has room beside it.
    static func panelWidth(stageWidth: CGFloat) -> CGFloat {
        stageWidth < 720 ? 272 : 320
    }

    /// The space round a docked panel.
    static let panelInset: CGFloat = 12

    /// The space a docked panel and its margins take from the stage's
    /// leading edge.
    static func panelReserve(stageWidth: CGFloat) -> Double {
        Double(panelWidth(stageWidth: stageWidth) + panelInset * 2)
    }
}

/// Each Mac's name over it, and under the name the line the Connections view
/// would say of it — how it is reached and what of it is open, or why
/// nothing is — and under that its read and write rate. Each is a
/// button that opens its Mac, and the one the arrow keys are on wears a
/// focus ring.
///
/// Seen from some angles two names fall in one place. One is drawn there:
/// the open Mac's, then the one the arrow keys are on, then the nearer
/// Mac's. The other fades out until the camera moves them apart; its Mac
/// is still in Other Macs and on the arrow keys. A name the docked panel
/// would cover fades out the same way, so none shows from under it.
struct PortsStageNames: View {
    let projection: PortsStageProjection
    let macs: [PortsStageMac]
    let rates: [PortsStageMac.ID: PortsRateText]
    let readColor: Color
    let writeColor: Color
    /// The Mac that is open, or whose port is.
    let openMacID: PortsStageMac.ID?
    /// The Mac the arrow keys are on, while the stage has keyboard focus.
    let ringedMacID: PortsStageMac.ID?
    /// What is drawn over the names, in global coordinates: the docked
    /// panel.
    var obstacles: [CGRect] = []
    let open: (PortsStageMac.ID) -> Void

    /// Where each name is drawn, as laid out.
    @State private var frames: [PortsStageMac.ID: CGRect] = [:]

    /// The names drawn, first to last: the first keeps its place.
    private var order: [PortsStageMac.ID] {
        func rank(_ id: PortsStageMac.ID) -> Int {
            id == openMacID ? 0 : id == ringedMacID ? 1 : 2
        }
        return macs.compactMap { mac in projection.macs[mac.id].map { (mac.id, $0.distance) } }
            .sorted { rank($0.0) != rank($1.0) ? rank($0.0) < rank($1.0) : $0.1 < $1.1 }
            .map(\.0)
    }

    /// The names that one of `obstacles`, or another name earlier in
    /// `order`, would be drawn over.
    static func covered(
        frames: [PortsStageMac.ID: CGRect], order: [PortsStageMac.ID],
        obstacles: [CGRect] = []
    ) -> Set<PortsStageMac.ID> {
        var drawn = obstacles
        var covered: Set<PortsStageMac.ID> = []
        for id in order {
            guard let frame = frames[id] else { continue }
            if drawn.contains(where: { $0.insetBy(dx: -2, dy: -2).intersects(frame) }) {
                covered.insert(id)
            } else {
                drawn.append(frame)
            }
        }
        return covered
    }

    var body: some View {
        let covered = Self.covered(frames: frames, order: order, obstacles: obstacles)
        ForEach(macs) { mac in
            if let anchor = projection.macs[mac.id] {
                let isCovered = covered.contains(mac.id)
                Button { open(mac.id) } label: {
                    label(for: mac, isBeside: anchor.isBeside)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            if ringedMacID == mac.id {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                            }
                        }
                }
                .buttonStyle(.plain)
                // The stage takes the keys and moves between Macs itself.
                .focusable(false)
                .help(mac.isThisMac ? "Show the ports on this Mac" : "Open \(mac.name)")
                .accessibilityLabel(PortsStageMetrics.spokenLabel(for: mac, rate: rates[mac.id]))
                .accessibilityHint(mac.isThisMac
                    ? "Turns the stage to the ports on this Mac."
                    : "Opens its folders.")
                .accessibilityIdentifier("ports-mac-\(mac.id)")
                .fixedSize()
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    frames[mac.id] = $0
                }
                // Only the fade is animated: the name follows the camera
                // frame by frame.
                .animation(.easeOut(duration: 0.15)) { $0.opacity(isCovered ? 0 : 1) }
                .allowsHitTesting(!isCovered)
                .accessibilityHidden(isCovered)
                // Above the Mac the label stands on its top, however many
                // lines it has; beside it, it ends at the Mac's left edge.
                .frame(
                    width: anchor.isBeside ? PortsStageMetrics.nameWidth : nil,
                    height: PortsStageMetrics.nameHeight,
                    alignment: anchor.isBeside ? .trailing : .bottom)
                .position(
                    x: anchor.isBeside
                        ? anchor.point.x - PortsStageMetrics.nameWidth / 2 - 4 : anchor.point.x,
                    y: anchor.isBeside
                        ? anchor.point.y : anchor.point.y - PortsStageMetrics.nameHeight / 2 - 2)
            }
        }
    }

    private func label(for mac: PortsStageMac, isBeside: Bool) -> some View {
        VStack(alignment: isBeside ? .trailing : .center, spacing: 2) {
            HStack(spacing: 4) {
                Text(mac.name).font(.caption.weight(.semibold))
                    .foregroundStyle(mac.isAway ? .secondary : .primary)
                if mac.isThisMac {
                    Text("This Mac").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let status = mac.status {
                HStack(spacing: 4) {
                    if let network = mac.network {
                        // A Mac with no cable that carries is on the stage
                        // because the network reaches it: the line starts
                        // with how, and the symbol says it at a glance.
                        Image(systemName: PortsStageMetrics.symbolName(for: network))
                    }
                    Text(status)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if let rate = rates[mac.id] {
                PortsRateLine(rate: rate, readColor: readColor, writeColor: writeColor)
                    .font(.caption2.weight(.medium))
            }
        }
    }
}

/// A short dashed line for the legend.
private struct PortsDashes: View {
    let color: Color
    var dash: CGFloat = 4
    var gap: CGFloat = 2

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 2))
            path.addLine(to: CGPoint(x: 18, y: 2))
        }
        .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .butt, dash: [dash, gap]))
        .frame(width: 18, height: 4)
    }
}

/// One Mac's rates, already written out.
struct PortsRateText: Equatable, Sendable {
    var read: String
    var write: String
}

/// A Mac's read and write rate, in the Connections view's two colours.
struct PortsRateLine: View {
    let rate: PortsRateText
    let readColor: Color
    let writeColor: Color

    var body: some View {
        HStack(spacing: 6) {
            Label(rate.read, systemImage: "arrow.down")
                .foregroundStyle(readColor)
            Label(rate.write, systemImage: "arrow.up")
                .foregroundStyle(writeColor)
        }
        .labelStyle(.titleAndIcon)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading \(rate.read), writing \(rate.write)")
    }
}

/// The glass a docked panel is drawn on, with its title, the line under
/// it and the × that closes it. Its contents scroll once they are taller
/// than the stage leaves.
struct PortsPanel<Content: View>: View {
    let title: String
    var subtitle: String?
    var rate: PortsRateText?
    var readColor: Color = .accentColor
    var writeColor: Color = .accentColor
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let rate {
                        PortsRateLine(rate: rate, readColor: readColor, writeColor: writeColor)
                            .font(.subheadline.weight(.medium))
                    }
                }
                Spacer(minLength: 0)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .help("Close")
                .accessibilityLabel("Close")
            }
            // As tall as what it holds while that fits the stage, and
            // scrolling once it does not.
            ViewThatFits(in: .vertical) {
                body(content)
                ScrollView(.vertical) { body(content) }
            }
        }
        .padding(14)
        // Glass draws its own edge and depth.
        .portsGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func body(_ content: () -> Content) -> some View {
        content().frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What an open port is and does: its state in a sentence, the rate of
/// the Mac at its other end, on this Mac its switch, and the other end.
struct PortsPortPanel: View {
    let port: PortsStagePort
    let mac: PortsStageMac
    let topology: PortsStageTopology
    let rates: [PortsStageMac.ID: PortsRateText]
    let readColor: Color
    let writeColor: Color
    let setAllowed: (Bool) -> Void
    /// Opens a Mac.
    let show: (PortsStageMac.ID) -> Void

    /// The receptacle at the cable's other end, and its Mac.
    private var farEnd: (port: PortsStagePort, mac: PortsStageMac)? {
        guard let cable = topology.cables.first(where: { $0.near == port.id || $0.far == port.id })
        else { return nil }
        let other = cable.near == port.id ? cable.far : cable.near
        guard let farPort = topology.port(other), let farMac = topology.mac(of: other)
        else { return nil }
        return (farPort, farMac)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(PortsCopy.detail(port: port, mac: mac))
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            if let far = farEnd, port.state == .carrying,
               let rate = rates[mac.isThisMac ? far.mac.id : mac.id] {
                HStack(spacing: 6) {
                    Text("With \(mac.isThisMac ? far.mac.name : mac.name):")
                        .foregroundStyle(.secondary)
                    PortsRateLine(rate: rate, readColor: readColor, writeColor: writeColor)
                }
                .font(.subheadline)
            }
            if mac.isThisMac, port.receptacle != nil {
                Toggle("Use for RotorFS", isOn: Binding(
                    get: { port.isAllowed }, set: { setAllowed($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            if let far = farEnd {
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    Text("Other end").font(.caption).foregroundStyle(.secondary)
                    Text("\(far.mac.isThisMac ? "This Mac" : far.mac.name) \u{00B7} \(far.port.name)")
                        .font(.subheadline)
                    Text(PortsCopy.status(port: far.port, mac: far.mac))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Button(far.mac.isThisMac ? "Show This Mac" : "Show \(far.mac.name)") {
                    show(far.mac.id)
                }
                .controlSize(.small)
            }
        }
        .accessibilityIdentifier("ports-callout")
    }
}

/// The page's sentences, in one place so the stage and the list agree.
enum PortsCopy {
    /// One line under a port's name in the list.
    static func status(port: PortsStagePort, mac: PortsStageMac) -> String {
        guard port.isThunderbolt else { return "USB only" }
        switch port.state {
        case .noCable:
            return port.isAllowed || !mac.isThisMac ? "No cable" : "No cable · off for RotorFS"
        case .carrying:
            return port.peerName.map { "To \($0) · carrying folders" } ?? "Carrying folders"
        case .notPaired:
            return port.peerName.map { "To \($0) · not paired" } ?? "Not paired"
        case .off:
            guard mac.isThisMac else {
                return port.isAllowed ? "Off at the other end" : "Off for RotorFS"
            }
            // This Mac's own switch is named first: it is the one this
            // page can change.
            let why = !port.isAllowed || !port.isOffAtFarEnd
                ? "off for RotorFS" : "off at the other end"
            return port.peerName.map { "To \($0) · \(why)" } ?? why.capitalizedSentence
        }
    }

    /// The callout's sentence.
    static func detail(port: PortsStagePort, mac: PortsStageMac) -> String {
        guard port.isThunderbolt else { return "This port carries USB only." }
        switch port.state {
        case .noCable:
            return port.isAllowed || !mac.isThisMac
                ? "No cable to another Mac."
                : "Off for RotorFS. No cable to another Mac."
        case .carrying:
            return port.peerName.map { "Carrying folders to and from \($0)." }
                ?? "Carrying folders."
        case .notPaired:
            guard mac.isThisMac else { return "\(mac.name) is not paired with this Mac." }
            return port.peerName.map { "A cable to \($0), which is not paired with this Mac." }
                ?? "A cable to a Mac that is not paired with this one."
        case .off:
            if mac.isThisMac {
                // This Mac's own switch comes first: it is the one the
                // callout offers.
                if !port.isAllowed || !port.isOffAtFarEnd {
                    return "Off for RotorFS. Other apps can use this cable."
                }
                return port.peerName.map {
                    "\($0) has this cable\u{2019}s port off for RotorFS."
                } ?? "The other Mac has this cable\u{2019}s port off for RotorFS."
            }
            return port.isAllowed
                ? "This cable\u{2019}s port is off for RotorFS on this Mac."
                : "Off for RotorFS on \(mac.name)."
        }
    }
}

private extension String {
    /// The string with its first letter a capital, for a clause that stands
    /// as a sentence of its own.
    var capitalizedSentence: String {
        prefix(1).uppercased() + dropFirst()
    }
}

/// The glass the panels and the sidebar float on over the stage: clear, so
/// the Macs behind them show through. Under Reduce Transparency or Increase
/// Contrast, clear glass turns a mid grey in the light appearance, where
/// dark text cannot be read; regular glass turns opaque in the appearance's
/// own colour. Glass draws its own edge and depth.
private struct PortsGlass<GlassShape: Shape>: ViewModifier {
    let shape: GlassShape

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.glassEffect(
            reduceTransparency || contrast == .increased ? .regular : .clear, in: shape)
    }
}

extension View {
    /// Floats the view over the stage on the Connections view's glass.
    func portsGlass(in shape: some Shape) -> some View {
        modifier(PortsGlass(shape: shape))
    }
}
