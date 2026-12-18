//
//  PortsTopology.swift
//
//  The Ports page's description of this Mac, the other Macs and the cables
//  between them, from what RotorFS knows: this Mac's Thunderbolt ports as
//  the registry lists them, the switches the user set, and each cable's
//  two ends as the scan and the other Mac's own port list give them.
//

import Foundation

/// One Mac the Connections view lists: paired or not, reachable or not.
struct PortsPeer: Equatable, Sendable {
    var id: String
    var name: String
    var modelCode: String?
    /// The cables between the two Macs, each with its two ends.
    var links: [RotorFSPeerLink]
    /// The network link this Mac reaches it over, where it is known. Nil
    /// for a Mac that is not paired or that nothing reaches.
    var network: PortsNetwork?
    /// Whether this Mac reaches it now.
    var isOnline = true
    /// What the Connections view says of it, which the line under its name says
    /// too.
    var state = PortsMacState.online(
        open: 0, of: 0, attention: 0, hasCatalog: false, route: nil)
}

/// What a Mac on the stage is to this Mac, as the Connections view has it: the
/// words under its name, and whether it is drawn paired.
enum PortsMacState: Equatable, Sendable {
    /// Paired and reached now: how many of its folders are open, of how
    /// many it shares, how many need attention, whether its folder list
    /// was ever read, the link its open folders travel, and how many of
    /// its volumes wait for an eject in Finder before they can connect.
    case online(
        open: Int, of: Int, attention: Int, hasCatalog: Bool, route: String?,
        toEject: Int = 0)
    /// Paired, with a folder on its way back: the folder row's own words.
    case resuming(String)
    /// Paired and reached by nothing.
    case away(lastSeen: Date?)
    /// On the cable, or lately on it, and not paired.
    case notPaired(onCable: Bool)
    /// A pairing under way, or a trust record that is not whole: the
    /// Connections view's words for it.
    case pairing(String)

    var isPaired: Bool {
        switch self {
        case .online, .resuming, .away: true
        case .notPaired, .pairing: false
        }
    }

    /// What the Connections view's card for `card` says of its Mac.
    static func of(card: RotorFSMacCardPresentation) -> PortsMacState {
        switch card.kind {
        case .discovered:
            return .notPaired(onCable: card.isOnline)
        case .pending:
            return .pairing(card.pendingStateLine)
        case .trusted:
            if let resume = card.resumeTitle { return .resuming(resume) }
            guard card.isOnline else { return .away(lastSeen: card.lastSeen) }
            return .online(
                open: card.route?.openFolders ?? 0, of: card.folders.count,
                attention: card.folders.filter(\.needsAttention).count,
                hasCatalog: card.hasCatalog,
                route: card.route.map {
                    routeTitle(transport: $0.title, thunderboltLinks: card.thunderboltLinks)
                },
                toEject: card.foldersToEject)
        }
    }

    /// A route as the Connections view names it: "Thunderbolt · 2 links" while
    /// more than one cable carries, and the link's own name otherwise.
    static func routeTitle(transport: String, thunderboltLinks: Int) -> String {
        guard transport == RotorFSLinkClass.thunderbolt.routeTitle, thunderboltLinks > 1 else {
            return transport
        }
        return "\(transport) \u{00B7} \(thunderboltLinks) links"
    }

    /// The line under the Mac's name.
    ///
    /// - Parameters:
    ///   - link: the link that reaches it when no open folder names one: a
    ///     cable that carries, or the network.
    ///   - now: the moment whose day a last-seen time is named against.
    func line(link: String?, now: Date = Date()) -> String {
        switch self {
        case let .online(open, total, attention, hasCatalog, route, toEject):
            var parts: [String] = []
            if let reached = route ?? link { parts.append(reached) }
            if attention > 0 {
                parts.append(attention == 1
                    ? "1 folder needs attention" : "\(attention) folders need attention")
            } else if open == 0, toEject > 0 {
                // The route's own sentence, from
                // `RotorFSMacRoute.openFoldersLine`.
                parts.append(RotorFSMacRoute.openFoldersLine(0, toEject: toEject))
            } else if total == 0 {
                if hasCatalog { parts.append("No folders shared") }
            } else if open == 0 {
                parts.append("No folders open")
            } else if open >= total {
                parts.append(open == 1 ? "1 folder open" : "\(open) folders open")
            } else {
                parts.append("\(open) of \(total) folders open")
            }
            return parts.isEmpty ? "Paired" : parts.joined(separator: " · ")
        case .resuming(let words):
            return words
        case .away(let lastSeen):
            let line = RotorFSMacCardPresentation.notConnectedLine
            guard let lastSeen else { return line }
            return "\(line) · Last seen \(RotorFSDateText.lastSeenText(lastSeen, now: now))"
        case .notPaired(let onCable):
            return onCable ? "On the cable, not paired" : "No longer on the cable"
        case .pairing(let words):
            return words
        }
    }
}

enum PortsTopology {
    static func build(
        localName: String, localModelCode: String?,
        localPorts: [RotorFSThunderboltPort], receptaclesOff: Set<Int>,
        peers: [PortsPeer]
    ) -> PortsStageTopology {
        var this = PortsStageMac.make(
            id: "this", name: localName, isThisMac: true,
            chassis: MacModelCatalogue.chassis(forModelCode: localModelCode))
        // Each port the registry lists is one the catalogue drew, found by
        // its place. On a Mac the catalogue cannot draw, or where a port
        // has no place, the port is listed all the same, so it has its
        // switch: the list is the page for it.
        var nearIndex: [String: Int] = [:]
        for port in localPorts {
            let name = RotorFSThunderboltPorts.name(of: port, modelCode: localModelCode)
            let index: Int
            if let drawn = this.ports.firstIndex(where: {
                $0.isThunderbolt && $0.name == name && $0.receptacle == nil
            }) {
                index = drawn
            } else {
                this.ports.append(PortsStagePort(
                    id: "this/receptacle-\(port.receptacle)", name: name,
                    face: port.position?.face ?? .back, isThunderbolt: true))
                index = this.ports.count - 1
            }
            this.ports[index].receptacle = port.receptacle
            this.ports[index].isAllowed = !receptaclesOff.contains(port.receptacle)
            nearIndex[port.interfaceName] = index
        }
        // A receptacle the catalogue drew that no listed port claimed is a
        // port that was listed above without its place: it is in the list
        // once, with its switch, and not a second time as a hole with none.
        if !localPorts.isEmpty {
            this.ports.removeAll { $0.isThunderbolt && $0.receptacle == nil }
            nearIndex = [:]
            for port in localPorts {
                nearIndex[port.interfaceName] = this.ports.firstIndex {
                    $0.receptacle == port.receptacle
                }
            }
        }

        var others: [PortsStageMac] = []
        var cables: [PortsStageCable] = []
        for peer in peers {
            var mac = PortsStageMac.make(
                id: peer.id, name: peer.name, isThisMac: false,
                chassis: MacModelCatalogue.chassis(forModelCode: peer.modelCode))
            mac.isPaired = peer.state.isPaired
            let archetype = peer.modelCode.flatMap { MacModelCatalogue.archetypes[$0] }
            var taken: Set<Int> = []
            // The ends the other Mac named first, so a cable whose far end
            // is only guessed never takes a port another cable is known to
            // be in. An end it named that its chassis has no port for is
            // guessed as well.
            // One cable a port: two contacts of one Mac on one port are one
            // cable.
            var seen: Set<String> = []
            let links = peer.links.filter { seen.insert($0.localPort).inserted }
            var hasCable = false
            func isNamed(_ link: RotorFSPeerLink) -> Bool {
                guard let name = farName(link, archetype: archetype) else { return false }
                return mac.ports.contains { $0.isThunderbolt && $0.name == name }
            }
            for link in links.filter(isNamed) + links.filter({ !isNamed($0) }) {
                guard let near = nearIndex[link.localPort] else { continue }
                // This Mac's end is read from its own switch, which the
                // page changes at once, and not from the scan, which the
                // Agent takes a poll to catch up on: a port's words must
                // not name the other Mac for a switch that is this Mac's.
                let farOff = link.remotePort?.isOff == true
                let carries = this.ports[near].isAllowed && !farOff
                // A cable to a Mac that is not paired carries nothing
                // whatever its switches say: it is the pairing that is
                // missing, and the ports say so.
                let state: PortsStagePort.State = !mac.isPaired
                    ? .notPaired : carries ? .carrying : .off
                this.ports[near].state = state
                this.ports[near].peerName = peer.name
                this.ports[near].isOffAtFarEnd = farOff
                // An end the other Mac did not name is guessed as the port
                // in the same place as this Mac's end, where it has one:
                // two Macs of one shape are most often cabled front to
                // front and back to back, and the guess keeps a cable on
                // the side of the other Mac it leaves this one from.
                let name = isNamed(link)
                    ? farName(link, archetype: archetype) : this.ports[near].name
                let far = mac.ports.indices.first {
                    mac.ports[$0].isThunderbolt && !taken.contains($0) &&
                        mac.ports[$0].name == name
                } ?? mac.ports.indices.first {
                    // The port it named is taken: the cable is still there.
                    mac.ports[$0].isThunderbolt && !taken.contains($0)
                }
                guard let far else { continue }
                taken.insert(far)
                mac.ports[far].state = state
                mac.ports[far].isAllowed = !farOff
                mac.ports[far].peerName = localName
                let style: PortsStageCable.Style
                switch state {
                case .notPaired: style = .notPaired
                case .carrying:
                    if case .resuming(let words) = peer.state,
                       words == RotorFSMacFolderRow.reconnectingTitle {
                        style = .reconnecting
                    } else {
                        style = .carrying
                    }
                case .off, .noCable: style = .off
                }
                cables.append(PortsStageCable(
                    near: this.ports[near].id, far: mac.ports[far].id, style: style))
                hasCable = true
            }
            let cabled = mac.ports.contains { $0.state == .carrying }
            // A Mac no cable carries folders to is reached over the network.
            if !cabled, peer.isOnline, mac.isPaired {
                mac.network = peer.network
            }
            // A Mac nothing reaches and no cable goes to stands faint.
            mac.isAway = !peer.isOnline && !hasCable
            mac.status = peer.state.line(
                link: cabled ? RotorFSLinkClass.thunderbolt.routeTitle : mac.network?.title)
            others.append(mac)
        }
        return PortsStageTopology(macs: [this] + others, cables: cables)
    }

    /// The name of the port the other Mac said the cable is in, where it
    /// said and its chassis is one the catalogue names ports on.
    private static func farName(_ link: RotorFSPeerLink, archetype: Archetype?) -> String? {
        guard let archetype, let port = link.remotePort,
              let face = port.face.flatMap(PortFace.init(rawValue:)),
              let slot = port.slot.flatMap(PortSlot.init(rawValue:))
        else { return nil }
        return PortPosition(face: face, slot: slot).name(archetype: archetype)
    }
}
