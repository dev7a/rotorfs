//
//  PortsStageModel.swift
//
//  What the Ports page draws: this Mac, every Mac RotorFS knows, and the
//  cables between their receptacles. Plain values, with no RealityKit type,
//  so the port list and the stage read one description.
//

import Foundation
import Observation

/// One receptacle of one Mac.
struct PortsStagePort: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Nothing RotorFS can use is plugged in.
        case noCable
        /// A cable to another Mac, carrying folders.
        case carrying
        /// A cable to another Mac that one of the two Macs turned off.
        case off
        /// A cable to a Mac that is not paired with this one, so nothing
        /// crosses it until the two Macs pair.
        case notPaired
    }

    /// Unique on the stage: the Mac's id, a slash, the catalogue's hole id.
    let id: String
    /// The physical name, such as "Back, far left".
    var name: String
    var face: PortFace
    var isThunderbolt: Bool
    var state: State = .noCable
    /// Whether this Mac lets RotorFS carry folders on the port.
    var isAllowed = true
    /// The Mac at the other end of the cable, when there is one.
    var peerName: String?
    /// The number the hardware gives the receptacle, for a port of this Mac
    /// that the registry lists: what its switch is stored against. Nil for
    /// a port with no switch.
    var receptacle: Int?
    /// The cable's other end is in a port the other Mac's user turned off,
    /// which this Mac's switch cannot change.
    var isOffAtFarEnd = false
}

/// How this Mac reaches a Mac that no cable carries folders to.
enum PortsNetwork: Equatable, Sendable {
    case ethernet
    case wifi
    /// A network link nothing named.
    case other

    /// The name the Connections view prints the same link by.
    var title: String {
        switch self {
        case .ethernet: RotorFSLinkClass.ethernet.routeTitle
        case .wifi: RotorFSLinkClass.wifi.routeTitle
        case .other: RotorFSLinkClass.unknown.routeTitle
        }
    }

    /// The link a Mac that is online is reached over.
    ///
    /// - Parameters:
    ///   - route: the link the Connections view names the Mac under, which is the
    ///     link its open folders travel.
    ///   - lastAuthenticated: the link the newest route to it answered on,
    ///     which names the network for a Mac with no folder open.
    static func reaching(
        route: RotorFSLinkClass?, lastAuthenticated: RotorFSLinkClass?
    ) -> PortsNetwork? {
        switch route {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .thunderbolt, .unknown, nil: break
        }
        switch lastAuthenticated {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .thunderbolt, .unknown, nil: return route == nil ? nil : .other
        }
    }
}

/// One Mac on the stage.
struct PortsStageMac: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var isThisMac: Bool
    /// Nil for a Mac the catalogue cannot draw: it stands as a plain slab.
    var chassis: Chassis?
    /// Every receptacle, in the catalogue's physical order.
    var ports: [PortsStagePort]
    /// The network link this Mac reaches it over, for another Mac that no
    /// cable carries folders to. Nil for this Mac and for a Mac on a cable
    /// that carries.
    var network: PortsNetwork?
    /// Paired with this Mac. A Mac on the cable that is not, or whose
    /// pairing is still under way, has its cables drawn dashed.
    var isPaired = true
    /// Nothing reaches it and no cable goes to it — or, for this Mac, its
    /// setup is unfinished: it is drawn faint, where it would stand.
    var isAway = false
    /// The line under its name: how this Mac reaches it and what of it is
    /// open, or why nothing is. For this Mac, nil once it is set up.
    var status: String?

    /// A Mac with every receptacle its chassis has, none cabled.
    static func make(
        id: String, name: String, isThisMac: Bool, chassis: Chassis?
    ) -> PortsStageMac {
        let ports = (chassis?.receptacles ?? []).map { hole in
            PortsStagePort(
                id: "\(id)/\(hole.id)",
                name: hole.positionName ?? hole.id,
                face: hole.face,
                isThunderbolt: hole.kind == .thunderbolt)
        }
        return PortsStageMac(
            id: id, name: name, isThisMac: isThisMac, chassis: chassis, ports: ports)
    }
}

/// One cable between two receptacles. `near` is on this Mac.
struct PortsStageCable: Identifiable, Equatable, Sendable {
    /// How the cable is drawn.
    enum Style: Equatable, Sendable {
        /// It carries folders.
        case carrying
        /// One of the two Macs has its port off for RotorFS.
        case off
        /// The Mac at its far end is not paired with this one: dashed.
        case notPaired
        /// A folder of the far Mac's is reconnecting: dashed, in orange.
        case reconnecting
    }

    var near: PortsStagePort.ID
    var far: PortsStagePort.ID
    var style: Style

    var isCarrying: Bool { style == .carrying }
    var id: String { "\(near)>\(far)" }
}

struct PortsStageTopology: Equatable, Sendable {
    var macs: [PortsStageMac] = []
    var cables: [PortsStageCable] = []

    var thisMac: PortsStageMac? { macs.first(where: \.isThisMac) }
    var otherMacs: [PortsStageMac] { macs.filter { !$0.isThisMac } }

    func port(_ id: PortsStagePort.ID) -> PortsStagePort? {
        for mac in macs {
            if let port = mac.ports.first(where: { $0.id == id }) { return port }
        }
        return nil
    }

    func mac(of id: PortsStagePort.ID) -> PortsStageMac? {
        macs.first { $0.ports.contains { $0.id == id } }
    }

    /// The Macs this Mac reaches over its Ethernet port.
    var ethernetMacs: [PortsStageMac.ID] {
        otherMacs.filter { $0.network == .ethernet }.map(\.id)
    }

    /// The Macs this Mac reaches over a network and no cable, each joined
    /// to this Mac by a dotted line on the floor.
    var networkMacs: [PortsStageMac.ID] {
        otherMacs.filter { $0.network != nil }.map(\.id)
    }

    /// What decides where the Macs stand: which Macs, which chassis and
    /// which cables. A line on the floor coming or going rebuilds the scene
    /// but moves no Mac, so the camera stays where it is.
    var layoutShape: [String] {
        macs.map { "\($0.id)|\($0.chassis?.archetype.rawValue ?? "-")" } + cables.map(\.id)
    }

    /// A rack needs two desktop Macs.
    var canStackDesktops: Bool {
        macs.filter { $0.chassis.map { !$0.isNotebook } ?? false }.count > 1
    }

    /// What decides the scene's geometry: which Macs, which chassis, which
    /// cables, whether this Mac's Ethernet cable is drawn, and which Macs a
    /// line on the floor joins to it. A state change alone rebuilds
    /// nothing.
    var shape: [String] {
        macs.map { "\($0.id)|\($0.chassis?.archetype.rawValue ?? "-")" }
            + cables.map(\.id) + ethernetMacs.map { "ethernet|\($0)" }
            + networkMacs.map { "network|\($0)" }
    }
}

/// What the camera is turned to: a Mac, centred with its panel open, or a
/// port, with its Mac centred from the port's side and the port's panel
/// open. This Mac is centred with no panel: its work is the sidebar's.
enum PortsStageFocus: Equatable, Sendable {
    case mac(PortsStageMac.ID)
    case port(PortsStagePort.ID)
}

/// The page's state, shared by the stage, the sidebar and the panel.
@MainActor
@Observable
final class PortsStageModel {
    var topology = PortsStageTopology()
    /// The receptacle whose panel is open.
    private(set) var selectedPortID: PortsStagePort.ID?
    /// The Mac whose panel is open, or this Mac, centred with none.
    private(set) var openMacID: PortsStageMac.ID?
    /// The receptacle under the pointer.
    var hoveredPortID: PortsStagePort.ID?
    /// How bright each Mac's cables are drawn for its traffic, from 0 for
    /// none to `trafficSteps`, by the other Mac's id.
    var traffic: [PortsStageMac.ID: Int] = [:]
    /// Each other Mac's read and write rate, as the Connections view writes them,
    /// for the Macs that are moving bytes.
    var rates: [PortsStageMac.ID: PortsRateText] = [:]
    /// Counts opens and closes, so opening the Mac that is already open
    /// is a change too: the Mac menu follows it again.
    private(set) var openCount = 0
    /// Counts camera requests, so pressing Fit twice fits twice.
    private(set) var fitToken = 0

    /// How many steps of brightness a busy cable has.
    static let trafficSteps = 3

    var focus: PortsStageFocus? {
        if let selectedPortID { return .port(selectedPortID) }
        return openMacID.map(PortsStageFocus.mac)
    }

    /// Whether a panel is docked over the stage: one is for any focus but
    /// this Mac's.
    var hasPanel: Bool {
        switch focus {
        case .port: return true
        case .mac(let id): return topology.thisMac?.id != id
        case nil: return false
        }
    }

    func fit() { fitToken += 1 }

    /// Opens a Mac's panel, closing a port's.
    func open(mac id: PortsStageMac.ID) {
        selectedPortID = nil
        openMacID = id
        openCount += 1
    }

    /// Opens a port's panel, closing a Mac's.
    func open(port id: PortsStagePort.ID) {
        openMacID = nil
        selectedPortID = id
        openCount += 1
    }

    /// Closes whichever panel is open, and the camera goes back.
    func close() {
        selectedPortID = nil
        openMacID = nil
        openCount += 1
    }

    /// The step a Mac's cables are drawn at for the busier of its two
    /// directions. A trickle shows; the top step is a link near its best.
    static func trafficStep(bytesPerSecond: Double) -> Int {
        switch bytesPerSecond {
        case ..<1: 0
        case ..<500_000_000: 1
        case ..<4_000_000_000: 2
        default: trafficSteps
        }
    }
}
