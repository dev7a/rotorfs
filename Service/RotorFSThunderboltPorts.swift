//
//  RotorFSThunderboltPorts.swift
//
//  Which Thunderbolt ports this Mac has, where each one is on the chassis,
//  and which of them the user lets RotorFS carry folders on.
//
//  A port is known by its receptacle number, which the hardware fixes. The
//  rest of RotorFS keys on the BSD name, `enN`, which macOS hands out and may
//  hand out differently after a restart, so a switch is stored against the
//  receptacle and turned into a BSD name each time it is used.
//
//  The registry reading, the positions and the model table are RDMALink's
//  (MIT, the same author), copied and trimmed.
//

import Foundation
import IOKit

// MARK: - The user's choice

/// "Use for RotorFS", one switch per Thunderbolt port, on unless the user
/// turned it off. The App writes it and the Agent reads it, through the App
/// Group suite, as `RotorFSMultiLinkPreference` is.
///
/// A port that is off carries no folder. Discovery and pairing still use it.
enum RotorFSPortPreference {
    static let key = "thunderboltPortsOff"

    /// The receptacles the user turned off.
    static func receptaclesOff(
        in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()
    ) -> Set<Int> {
        Set(defaults?.array(forKey: key)?.compactMap { $0 as? Int } ?? [])
    }

    static func isAllowed(
        receptacle: Int,
        in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()
    ) -> Bool {
        !receptaclesOff(in: defaults).contains(receptacle)
    }

    static func setAllowed(
        _ allowed: Bool, receptacle: Int,
        in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()
    ) {
        var off = receptaclesOff(in: defaults)
        if allowed { off.remove(receptacle) } else { off.insert(receptacle) }
        // Absent means every port is on, as it is before the first change.
        if off.isEmpty {
            defaults?.removeObject(forKey: key)
        } else {
            defaults?.set(off.sorted(), forKey: key)
        }
    }

    /// The interfaces, `enN`, of the ports that are off, as this Mac names
    /// them now. A receptacle that is off and that this reading does not
    /// show names no interface: there is nothing on it to refuse.
    static func interfacesOff(
        ports: [RotorFSThunderboltPort],
        in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()
    ) -> Set<String> {
        let off = receptaclesOff(in: defaults)
        guard !off.isEmpty else { return [] }
        return Set(ports.filter { off.contains($0.receptacle) }.map(\.interfaceName))
    }
}

/// The ports that are off for folders, as the interfaces this Mac names
/// them by now: what the Agent's route choices read, and what it hands the
/// core. The Agent reads again when it starts, each time the App polls it,
/// and when the interfaces change. A poll reads the preference alone, and
/// the registry only once the preference has changed, so a Mac with every
/// port on never reads the registry for this.
final class RotorFSFolderPorts: @unchecked Sendable {
    static let shared = RotorFSFolderPorts()

    /// Guards what is read below, and is held for nothing slow.
    private let lock = NSLock()
    /// Held for a whole reading, so the core is told of one at a time and
    /// in order. A route choice, which reads `interfacesOff`, never waits
    /// for it.
    private let turn = NSLock()
    private var receptacles: Set<Int>?
    private var off: Set<String> = []
    private let ports: @Sendable () -> [RotorFSThunderboltPort]?
    private let defaults: @Sendable () -> UserDefaults?
    /// Hands the core the RDMA devices that carry no folder. The Agent
    /// installs it when it starts; the App, which links no core, has none.
    private var core: (@Sendable ([String]) -> Void)?
    /// Has the core retire the links that are up on those devices.
    private var retire: (@Sendable () -> Void)?
    /// Asks the core how many links are up on those devices.
    private var up: (@Sendable () -> Int)?

    init(
        ports: @escaping @Sendable () -> [RotorFSThunderboltPort]? = {
            // The Agent needs each port's interface, and not where it is.
            RotorFSThunderboltPorts.read(positions: false)
        },
        defaults: @escaping @Sendable () -> UserDefaults? = {
            RotorFSNotificationPreference.sharedDefaults()
        }
    ) {
        self.ports = ports
        self.defaults = defaults
    }

    /// The interfaces, `enN`, of the ports that carry no folder.
    var interfacesOff: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return off
    }

    /// Their RDMA devices, `rdma_enN`.
    var devicesOff: Set<String> {
        Set(interfacesOff.map { "rdma_" + $0 })
    }

    /// Installs what hands the core the devices and what has it retire
    /// their links, hands it those that are off now, and retires their
    /// links: the Agent is starting, and has no folder to hand over.
    func install(
        core: @escaping @Sendable ([String]) -> Void,
        retire: @escaping @Sendable () -> Void,
        linksUp: @escaping @Sendable () -> Int
    ) {
        lock.lock()
        self.core = core
        self.retire = retire
        self.up = linksUp
        lock.unlock()
        refresh(interfacesChanged: true, always: true)
        retireLinks()
    }

    /// How many links are up on a port that is off: those whose folders
    /// have not left them yet. None once `retireLinks` has run.
    func linksUp() -> Int {
        lock.lock()
        let up = self.up
        lock.unlock()
        return up?() ?? 0
    }

    /// Has the core retire every link that is up on a port that is off.
    /// A port that goes off keeps its links until this, so the Agent can
    /// first hand each folder on them over to its other links.
    func retireLinks() {
        turn.lock()
        defer { turn.unlock() }
        lock.lock()
        let retire = self.retire
        lock.unlock()
        retire?()
    }

    /// Reads the preference again, and the ports when it changed or when
    /// `interfacesChanged` says macOS may have named them again.
    ///
    /// A registry that cannot be read says nothing about any port: the
    /// ports that were off stay off, and the next call reads again.
    ///
    /// - Returns: whether the ports that are off changed. The core has them
    ///   by the time this returns, and makes no new use of them; their
    ///   links are up until `retireLinks`.
    @discardableResult
    func refresh(interfacesChanged: Bool, always: Bool = false) -> Bool {
        turn.lock()
        defer { turn.unlock() }
        let wanted = RotorFSPortPreference.receptaclesOff(in: defaults())
        lock.lock()
        let known = receptacles
        let before = off
        let core = self.core
        lock.unlock()
        guard always || interfacesChanged || wanted != known else { return false }
        let now: Set<String>
        if wanted.isEmpty {
            now = []
        } else if let read = ports() {
            // A receptacle that is off and that this Mac does not have
            // names no interface: there is nothing on it to refuse.
            now = Set(read.filter { wanted.contains($0.receptacle) }.map(\.interfaceName))
        } else {
            RotorFSLog.rdmaMonitor.error(
                "folder_ports event=registry_unreadable kept=\(before.count)")
            if always { core?(before.map { "rdma_" + $0 }.sorted()) }
            return false
        }
        lock.lock()
        receptacles = wanted
        off = now
        lock.unlock()
        let changed = now != before
        if changed || always {
            core?(now.map { "rdma_" + $0 }.sorted())
        }
        return changed
    }
}

// MARK: - This Mac's ports

/// One Thunderbolt port of this Mac.
struct RotorFSThunderboltPort: Sendable, Equatable, Identifiable {
    /// The receptacle number the hardware gives the port: what a switch is
    /// stored against.
    var receptacle: Int
    /// The port's network interface, such as `en5`, as macOS names it now.
    var interfaceName: String
    /// Whether a cable to another Mac is up on it.
    var isLinked: Bool
    /// Where the port is on the chassis, when the Mac says.
    var position: PortPosition?

    var id: Int { receptacle }
    /// The port's RDMA device, `rdma_enN`.
    var rdmaDevice: String { "rdma_" + interfaceName }
}

enum RotorFSThunderboltPorts {
    private static let portClass = "AppleThunderboltIPPort"
    private static let receptacleKey = "IOLocation"
    private static let linkStatusKey = "IOLinkStatus"
    private static let ethernetInterfaceClass = "IOEthernetInterface"
    private static let bsdNameKey = "BSD Name"
    private static let linkActive = 3

    /// Every Thunderbolt port of this Mac, in receptacle order, or nil when
    /// the registry could not be read. `positions` is whether to read where
    /// each port is on the chassis as well, which a list a person reads
    /// needs and a route choice does not.
    static func read(positions wanted: Bool = true) -> [RotorFSThunderboltPort]? {
        let positions = wanted ? ChassisProbe.read().byReceptacle : [:]
        var ports: [RotorFSThunderboltPort] = []
        do {
            try read(into: &ports, positions: positions)
        } catch {
            return nil
        }
        return ports.sorted { $0.receptacle < $1.receptacle }
    }

    private static func read(
        into ports: inout [RotorFSThunderboltPort],
        positions: [Int: ReceptacleEnrichment]
    ) throws {
        try IORegistry.forEachService(matchingClass: portClass) { entry in
            guard let receptacle = IORegistry.integer(entry, receptacleKey) else { return }
            let name = IORegistry.firstDescendant(of: entry, plane: kIOServicePlane) { child in
                IOObjectConformsTo(child, ethernetInterfaceClass) != 0
                    ? IORegistry.string(child, bsdNameKey)
                    : nil
            }
            guard let name else { return }
            let status = IORegistry.integer(entry, linkStatusKey) ?? 0
            ports.append(RotorFSThunderboltPort(
                receptacle: receptacle, interfaceName: name,
                isLinked: status & linkActive == linkActive,
                position: positions[receptacle]?.position))
        }
    }

    /// What a person calls the port: where it is, such as "Back, far left",
    /// on a Mac whose chassis is known, and "Port 3" on any other.
    static func name(
        of port: RotorFSThunderboltPort,
        modelCode: String? = MacModelCatalogue.localModelCode()
    ) -> String {
        if let archetype = modelCode.flatMap({ MacModelCatalogue.archetypes[$0] }),
           let name = port.position?.name(archetype: archetype) {
            return name
        }
        return "Port \(port.receptacle)"
    }
}

// MARK: - Chassis

/// The side of a chassis a receptacle is on.
enum PortFace: String, Sendable, CaseIterable {
    case back, front, left, right

    /// The order faces are listed in: back, front, left, right.
    var physicalRank: Int {
        switch self {
        case .back: 0
        case .front: 1
        case .left: 2
        case .right: 3
        }
    }
}

/// A chassis the catalogue can draw.
enum Archetype: String, Sendable, CaseIterable {
    case studioFour
    case studioSix
    case mini
    case notebook
    case unknown
}

enum MacModelCatalogue {
    /// The chassis family for a model code such as "Mac15,14". Transcribed
    /// from RDMALink's `HardwareModel.catalog`.
    static let archetypes: [String: Archetype] = [
        "Mac15,14": .studioSix, "Mac16,9": .studioFour,
        "Mac17,14": .studioFour, "Mac17,15": .studioSix,
        "Mac16,10": .mini, "Mac16,11": .mini, "Mac17,16": .mini, "Mac18,5": .mini,
        "Mac16,1": .notebook, "Mac16,6": .notebook, "Mac16,8": .notebook,
        "Mac16,5": .notebook, "Mac16,7": .notebook, "Mac17,2": .notebook,
        "Mac17,7": .notebook, "Mac17,9": .notebook, "Mac17,6": .notebook,
        "Mac17,8": .notebook,
    ]

    /// This Mac's model code, `hw.model`.
    static func localModelCode() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

// MARK: - Positions

enum PortSlot: String, Sendable, Hashable {
    case left, leftMiddle = "leftmiddle", middle, rightMiddle = "rightmiddle", right
    /// Notebook side faces, where the qualifier is fore-and-aft.
    case rear, front
    /// A face with only one receptacle, which needs no qualifier.
    case unspecified
}

/// Where a receptacle sits on the chassis, as far as this Mac will say.
struct PortPosition: Sendable, Hashable {
    var face: PortFace
    var slot: PortSlot

    /// Parses a `port-location` value such as `back-left-middle`.
    ///
    /// Verified on Mac15,14, which publishes `back-left`, `back-left-middle`,
    /// `back-right-middle`, `back-right`, `front-left` and `front-right`, and
    /// on Mac17,7 (MacBook Pro 14" M5 Max), which publishes `left-back`,
    /// `left-front` and `right` — the side qualifier is `back`, not `rear`.
    /// Other spellings are accepted where they are unambiguous; everything else
    /// is nil.
    static func parse(_ location: String) -> PortPosition? {
        let tokens = location.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
            .map(String.init)
        guard let head = tokens.first, let face = face(head) else { return nil }
        guard let slot = slot(Array(tokens.dropFirst())) else { return nil }
        return PortPosition(face: face, slot: slot)
    }

    private static func face(_ token: String) -> PortFace? {
        switch token {
        case "back", "rear": .back
        case "front": .front
        case "left": .left
        case "right": .right
        default: nil
        }
    }

    private static func slot(_ tokens: [String]) -> PortSlot? {
        switch tokens {
        case []: .unspecified
        case ["left"]: .left
        case ["right"]: .right
        case ["middle"], ["center"], ["centre"]: .middle
        case ["left", "middle"], ["middle", "left"]: .leftMiddle
        case ["right", "middle"], ["middle", "right"]: .rightMiddle
        case ["rear"], ["back"]: .rear
        case ["front"]: .front
        default: nil
        }
    }
}

extension PortPosition {
    /// The name from the §4.7 table of RDMALink's UX specification, or nil
    /// when this archetype has no name for this position.
    ///
    /// An unrecognized Mac never gets a physical name: the spec numbers its
    /// ports and promotes Identify instead, which is honest, and a wrong
    /// "Back, far left" would send someone to the wrong cable.
    func name(archetype: Archetype) -> String? {
        switch (archetype, face, slot) {
        case (.studioFour, .back, .left), (.studioSix, .back, .left):
            "Back, far left"
        case (.studioFour, .back, .leftMiddle), (.studioSix, .back, .leftMiddle):
            "Back, middle left"
        case (.studioFour, .back, .rightMiddle), (.studioSix, .back, .rightMiddle):
            "Back, middle right"
        case (.studioFour, .back, .right), (.studioSix, .back, .right):
            "Back, far right"
        case (.studioFour, .front, .left), (.studioSix, .front, .left), (.mini, .front, .left):
            "Front, left"
        case (.studioFour, .front, .right), (.studioSix, .front, .right), (.mini, .front, .right):
            "Front, right"
        case (.mini, .back, .left):
            "Back, left"
        case (.mini, .back, .middle):
            "Back, middle"
        case (.mini, .back, .right):
            "Back, right"
        case (.notebook, .left, .rear):
            "Left side, rear"
        case (.notebook, .left, .front):
            "Left side, front"
        case (.notebook, .right, _):
            "Right side"
        default:
            nil
        }
    }
}

// MARK: - Reading the chassis

struct ReceptacleEnrichment: Sendable, Equatable {
    /// Where the receptacle is on the chassis.
    var position: PortPosition?
    /// Whether anything at all is plugged in — the one signal that separates a
    /// dock from an empty receptacle, both of which read `IOLinkStatus` 1.
    var deviceAttached: Bool?
}

/// Everything one pass over the device tree can say about this chassis.
struct ChassisEnrichment: Sendable, Equatable {
    /// The Thunderbolt receptacles, keyed by receptacle index.
    var byReceptacle: [Int: ReceptacleEnrichment] = [:]
    /// The positions with no `AppleThunderboltIPPort` behind them — the
    /// USB-only receptacles — and whether something is plugged into each.
    ///
    /// These have no receptacle index to join on, so nothing else in the read
    /// can reach them; the chassis catalogue owns their rows, and this is the
    /// only signal anywhere that says a cable is in one. RDMALink's UX
    /// specification (§4.5 and §S1) needs exactly that and nothing more.
    var cabledPositions: Set<PortPosition> = []
}

/// Reads physical position and plug presence out of the device tree.
///
/// This is best-effort enrichment behind the public-key read: the whole
/// probe is allowed to return nothing, and on a Mac that publishes none of
/// these keys it does.
///
/// The shape on Mac15,14:
///
/// - `hpm0…hpm5` (`AppleARMSPMIDevice`) each carry `port-location`
///   (`back-left`, `front-right`, …) and `acio-parent`, a four-byte phandle.
/// - `acio0…acio5` (`AppleARMIODevice`) carry the matching `AAPL,phandle`.
/// - The `AppleThunderboltIPPort` in an `acio` node's IOService subtree gives
///   the receptacle index, which is the key everything else joins on.
/// - The `AppleHPMInterfaceType10` node under an `hpm` node carries
///   `ConnectionActive`.
enum ChassisProbe {
    /// The `AppleARMSPMIDevice` nodes carrying a `port-location`.
    private static let positionNodeClass = "AppleARMSPMIDevice"
    /// The `AppleARMIODevice` nodes named `acioN`.
    private static let acioNodeClass = "AppleARMIODevice"
    private static let portLocationKey = "port-location"
    private static let acioParentKey = "acio-parent"
    private static let phandleKey = "AAPL,phandle"
    private static let connectionActiveKey = "ConnectionActive"
    private static let thunderboltPortClass = "AppleThunderboltIPPort"
    private static let receptacleKey = "IOLocation"

    /// Facts about one receptacle, before the phandle has been resolved.
    private struct Unresolved {
        var position: PortPosition?
        var deviceAttached: Bool?
    }

    /// Reads the enrichment. Returns an empty value rather than throwing: a
    /// Mac with none of these keys is a supported Mac.
    static func read() -> ChassisEnrichment {
        let byPhandle = positionNodes()
        guard !byPhandle.isEmpty else { return ChassisEnrichment() }
        let receptacles = receptacles(forAcioPhandles: Set(byPhandle.keys))
        var result = ChassisEnrichment()
        for (phandleValue, facts) in byPhandle {
            // A position node with no Thunderbolt port behind it is a USB-only
            // receptacle. It has no receptacle index to be joined on, so its
            // position is all there is — and its `ConnectionActive` is the one
            // thing that can say a cable is in one.
            guard let receptacle = receptacles[phandleValue] else {
                if let position = facts.position, facts.deviceAttached == true {
                    result.cabledPositions.insert(position)
                }
                continue
            }
            result.byReceptacle[receptacle] = ReceptacleEnrichment(
                position: facts.position,
                deviceAttached: facts.deviceAttached
            )
        }
        return result
    }

    /// Every `port-location` node, keyed by the phandle of its `acio` parent.
    private static func positionNodes() -> [UInt32: Unresolved] {
        var result: [UInt32: Unresolved] = [:]
        try? IORegistry.forEachService(matchingClass: positionNodeClass) { entry in
            guard let location = IORegistry.string(entry, portLocationKey),
                  let parent = IORegistry.data(entry, acioParentKey),
                  let parentPhandle = DeviceTree.phandle(parent)
            else { return }
            // Two nodes claiming one acio parent would make the join ambiguous.
            // Drop both rather than pick one.
            if result[parentPhandle] != nil {
                result[parentPhandle] = Unresolved(position: nil, deviceAttached: nil)
                return
            }
            result[parentPhandle] = Unresolved(
                position: PortPosition.parse(location),
                deviceAttached: IORegistry.firstDescendant(of: entry, plane: kIOServicePlane) {
                    IORegistry.boolean($0, connectionActiveKey)
                }
            )
        }
        return result
    }

    /// Receptacle index for each `acioN` node whose phandle is wanted.
    private static func receptacles(forAcioPhandles wanted: Set<UInt32>) -> [UInt32: Int] {
        var result: [UInt32: Int] = [:]
        try? IORegistry.forEachService(matchingClass: acioNodeClass) { entry in
            guard let name = IORegistry.name(entry, plane: kIODeviceTreePlane),
                  isAcioNodeName(name),
                  let phandleData = IORegistry.data(entry, phandleKey),
                  let value = DeviceTree.phandle(phandleData),
                  wanted.contains(value)
            else { return }
            let receptacle = IORegistry.firstDescendant(of: entry, plane: kIOServicePlane) { child in
                IOObjectConformsTo(child, thunderboltPortClass) != 0
                    ? IORegistry.integer(child, receptacleKey)
                    : nil
            }
            if let receptacle { result[value] = receptacle }
        }
        return result
    }

    /// `acio0` yes, `acio-cpu0` and `acio-phy-cpu3` no.
    static func isAcioNodeName(_ name: String) -> Bool {
        guard name.hasPrefix("acio") else { return false }
        let suffix = name.dropFirst("acio".count)
        return !suffix.isEmpty && suffix.allSatisfy(\.isASCII) && suffix.allSatisfy(\.isNumber)
    }
}

// MARK: - The registry

struct InventoryError: Error, Sendable, Equatable, CustomStringConvertible {
    /// What was being attempted, in technical words.
    var step: String
    /// The `kern_return_t` the call returned.
    var code: Int32

    init(step: String, code: Int32) {
        self.step = step
        self.code = code
    }

    var description: String {
        "Could not \(step) (IOKit error 0x\(String(UInt32(bitPattern: code), radix: 16)))"
    }
}

enum IORegistry {
    /// Visits every registered service whose class is `className` or a subclass.
    ///
    /// An unknown class name is not an error: the iterator is simply empty,
    /// which is how the undocumented enrichment degrades on hardware that does
    /// not publish it.
    static func forEachService(
        matchingClass className: String,
        _ body: (io_registry_entry_t) throws -> Void
    ) throws {
        guard let matching = IOServiceMatching(className) else {
            throw InventoryError(step: "build a match for \(className)", code: KERN_FAILURE)
        }
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else {
            throw InventoryError(step: "look up \(className)", code: status)
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            try body(entry)
        }
    }

    /// The first non-nil value `transform` produces anywhere in `entry`'s
    /// subtree, walking `plane` depth-first. `entry` itself is not visited.
    static func firstDescendant<Value>(
        of entry: io_registry_entry_t,
        plane: String,
        _ transform: (io_registry_entry_t) -> Value?
    ) -> Value? {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            entry, plane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            if let value = transform(child) { return value }
        }
        return nil
    }

    /// Every non-nil value `transform` produces anywhere in `entry`'s subtree,
    /// walking `plane` depth-first. `entry` itself is not visited.
    ///
    /// The collecting twin of ``firstDescendant(of:plane:_:)``: a controller
    /// with a dock on it can hold more than one `IOThunderboltXDomainLink`,
    /// and taking the first would hide the second cable.
    static func descendants<Value>(
        of entry: io_registry_entry_t,
        plane: String,
        _ transform: (io_registry_entry_t) -> Value?
    ) -> [Value] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(
            entry, plane, IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var values: [Value] = []
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            if let value = transform(child) { values.append(value) }
        }
        return values
    }

    /// `entry`'s parent in `plane`, handed to `body` and released afterwards.
    /// `nil` when there is no parent, or when `body` says nil.
    static func withParent<Value>(
        of entry: io_registry_entry_t,
        plane: String,
        _ body: (io_registry_entry_t) -> Value?
    ) -> Value? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, plane, &parent) == KERN_SUCCESS,
              parent != 0 else { return nil }
        defer { IOObjectRelease(parent) }
        return body(parent)
    }

    /// The first non-nil value `transform` produces among `entry`'s direct
    /// children in `plane`.
    static func firstChild<Value>(
        of entry: io_registry_entry_t,
        plane: String,
        _ transform: (io_registry_entry_t) -> Value?
    ) -> Value? {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, plane, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            if let value = transform(child) { return value }
        }
        return nil
    }

    /// The registry entry at `path`, for example `IODeviceTree:/product`,
    /// handed to `body` and released afterwards. `nil` when there is no such
    /// entry, or when `body` says nil.
    static func withEntry<Value>(
        atPath path: String,
        _ body: (io_registry_entry_t) -> Value?
    ) -> Value? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return body(entry)
    }

    /// This entry's name in `plane`, for example `acio0`.
    static func name(_ entry: io_registry_entry_t, plane: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        let status = buffer.withUnsafeMutableBufferPointer { pointer in
            IORegistryEntryGetNameInPlane(entry, plane, pointer.baseAddress)
        }
        guard status == KERN_SUCCESS else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> AnyObject? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }

    /// An integer property. Accepts a number *or* a decimal string, because
    /// `IOLocation` is published as a string.
    static func integer(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        switch property(entry, key) {
        case let number as NSNumber: number.intValue
        case let text as NSString: Int(text as String)
        default: nil
        }
    }

    /// A boolean property.
    static func boolean(_ entry: io_registry_entry_t, _ key: String) -> Bool? {
        (property(entry, key) as? NSNumber)?.boolValue
    }

    /// A string property. Accepts a `CFString` or the NUL-terminated `CFData`
    /// that device-tree properties such as `port-location` are published as.
    static func string(_ entry: io_registry_entry_t, _ key: String) -> String? {
        switch property(entry, key) {
        case let text as NSString: text as String
        case let data as NSData: DeviceTree.string(Data(referencing: data))
        default: nil
        }
    }

    /// Raw bytes of a property, for example the `acio-parent` phandle.
    static func data(_ entry: io_registry_entry_t, _ key: String) -> Data? {
        (property(entry, key) as? NSData).map { Data(referencing: $0) }
    }
}

/// Decodes the raw byte properties an `IODeviceTree` node carries.
enum DeviceTree {
    /// A string property: UTF-8 bytes, usually NUL-terminated.
    static func string(_ data: Data) -> String? {
        let bytes = data.prefix { $0 != 0 }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    /// A phandle: exactly four little-endian bytes.
    ///
    /// A wrong length is nil rather than a guess — a mis-decoded phandle would
    /// attach a position name to the wrong receptacle.
    static func phandle(_ data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        return data.reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}
