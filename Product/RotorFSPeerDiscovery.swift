import Darwin
import Foundation
import SystemConfiguration
import dnssd

/// A current local port, not a remote Bonjour claim. A standalone port must
/// be absent from every bridge, have an active matching RDMA device, and own
/// this scoped address and a non-redacted hardware address.
struct RotorFSThunderboltInterfaceEvidence: Equatable, Hashable, Sendable {
    let interfaceName: String
    let interfaceIndex: UInt32
    let address: String
    let linkLayerAddress: String
    var rdmaDevice: String { "rdma_" + interfaceName }
}

/// One reading of this Mac's Thunderbolt board, holding the answer to
/// each of the two questions it is asked. `evidence` is the ports that
/// may stand as standalone discovery ports; `livePorts` is the ports that
/// hold a cable, which is the weaker reading and never the smaller set.
struct RotorFSThunderboltInventory: Equatable, Sendable {
    let evidence: [RotorFSThunderboltInterfaceEvidence]
    let livePorts: Set<String>
}

/// One getifaddrs reading of this Mac's interfaces: each interface's
/// index, its UP, RUNNING and LOOPBACK flags, its link-layer address, and
/// its IPv4 and IPv6 addresses. Everything but a hardware address comes
/// from the one list the kernel returned, so no part of it answers for a
/// different moment than another, and an IPv6 scope names its interface
/// through the index that same list gave it rather than by asking the
/// system again for each address.
///
/// Where the list redacts a hardware address, a SystemConfiguration walk
/// gives it instead, because getifaddrs does not give every process the
/// real ones: on macOS 27.2 it answers `02:00:00:00:00:00` for every port
/// to a process signed for Apple Development, or to one whose signing
/// identifier has no dot. SystemConfiguration reads a Thunderbolt port's
/// real address whatever the signing. Without it, a development build
/// would have no standalone Thunderbolt port and could not be found over
/// the cable. A port's hardware address belongs to its hardware, so the
/// walk does not need to be of the same moment as the list. A process
/// getifaddrs answers with real addresses takes no walk.
struct RotorFSInterfaceSnapshot: Equatable, Sendable {
    struct IPv6Address: Equatable, Sendable {
        /// The numeric address, with a `%name` scope where it has one.
        let address: String
        /// The kernel's `IN6_IFF_*` flags for the address, or nil where
        /// they could not be read.
        let flags: UInt32?

        /// An address that finished duplicate address detection and is
        /// still attached: neither tentative, duplicated nor detached. An
        /// address whose flags could not be read is not usable, since
        /// nothing says it finished.
        var isUsable: Bool {
            guard let flags else { return false }
            return flags & UInt32(
                IN6_IFF_TENTATIVE | IN6_IFF_DUPLICATED | IN6_IFF_DETACHED) == 0
        }
    }

    struct Interface: Equatable, Sendable {
        /// The index the interface's link-layer entry carries, or zero
        /// where the list held no such entry for it.
        var index: UInt32 = 0
        var isUp = false
        var isRunning = false
        var isLoopback = false
        /// Every `ifa_flags` bit, so a change the three above do not name —
        /// a port that joins a bridge turns promiscuous — still makes a
        /// different reading, and the bridges are read again.
        var flags: UInt32 = 0
        /// The six-byte link-layer address as `xx:xx:xx:xx:xx:xx`, or nil
        /// where the interface has none of that length. Where the list's
        /// is not a real one, SystemConfiguration's for the interface
        /// stands in when it has one.
        var linkLayerAddress: String?
        var ipv4Addresses: [String] = []
        var ipv6Addresses: [IPv6Address] = []
    }

    let interfaces: [String: Interface]

    /// This Mac's interfaces now, taking a SystemConfiguration walk of its
    /// own only where the list redacts a hardware address.
    static func read() -> RotorFSInterfaceSnapshot? {
        read(hardwareAddresses: { systemInterfaces().hardwareAddresses })
    }

    /// This Mac's interfaces now, or nil where the list could not be read
    /// or contradicts itself. `hardwareAddresses` gives a
    /// SystemConfiguration walk's addresses, and is asked only where the
    /// list redacts one. The IPv6 flags are read on one datagram socket
    /// for the whole list; a socket that cannot be opened is no reading at
    /// all, rather than a reading in which no address is usable, which
    /// would say no port qualifies.
    static func read(
        hardwareAddresses: () -> [String: String]
    ) -> RotorFSInterfaceSnapshot? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        let descriptor = socket(AF_INET6, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return RotorFSInterfaceSnapshot(
            entries: first, hardwareAddresses: hardwareAddresses
        ) { name, address in
            addressFlags(
                descriptor: descriptor, interfaceName: name, address: address)
        }
    }

    /// One SystemConfiguration walk, answering both questions a listener
    /// pass asks of it: each interface's hardware address, canonical and
    /// never the redacted one, by BSD name, and which interfaces are
    /// Ethernet or Wi-Fi. A walk reads the I/O Registry, so a pass takes
    /// one, and its addresses stand in for any `read(hardwareAddresses:)`
    /// finds redacted.
    static func systemInterfaces() -> (
        hardwareAddresses: [String: String], classifiedNames: Set<String>
    ) {
        let interfaces = SCNetworkInterfaceCopyAll()
        var hardwareAddresses = [String: String]()
        var classifiedNames = Set<String>()
        for index in 0..<CFArrayGetCount(interfaces) {
            let interface = unsafeBitCast(
                CFArrayGetValueAtIndex(interfaces, index),
                to: SCNetworkInterface.self)
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?
            else { continue }
            if let value = SCNetworkInterfaceGetHardwareAddressString(interface),
               let canonical = RotorFSPeerLinkLayerAddress.canonical(
                value as String),
               canonical != "02:00:00:00:00:00" {
                hardwareAddresses[name] = canonical
            }
            if let type = SCNetworkInterfaceGetInterfaceType(interface),
               CFEqual(type, kSCNetworkInterfaceTypeEthernet) ||
                CFEqual(type, kSCNetworkInterfaceTypeIEEE80211) {
                classifiedNames.insert(name)
            }
        }
        return (hardwareAddresses, classifiedNames)
    }

    /// SIOCGIFAFLAG_IN6, the request that reads one IPv6 address's flags.
    /// The SDK spells it with `_IOWR`, which Swift cannot import, so it is
    /// built here the way `_IOWR('i', 73, struct in6_ifreq)` builds it.
    static let addressFlagsRequest: UInt = {
        let length = UInt32(MemoryLayout<in6_ifreq>.size) & UInt32(IOCPARM_MASK)
        let group = UInt32(UInt8(ascii: "i"))
        return UInt(IOC_INOUT | length << 16 | group << 8 | 73)
    }()

    /// The kernel's `IN6_IFF_*` flags for one IPv6 address of one
    /// interface: the reading ifconfig prints as tentative, duplicated or
    /// detached. It asks with SIOCGIFAFLAG_IN6 on `descriptor`, an AF_INET6
    /// datagram socket. `address` is the sockaddr_in6 getifaddrs returned
    /// for that interface, scope included, since the kernel matches the
    /// address as given. Nil where the name does not fit the request or
    /// the kernel refused it.
    static func addressFlags(
        descriptor: Int32, interfaceName: String,
        address: UnsafePointer<sockaddr_in6>
    ) -> UInt32? {
        var request = in6_ifreq()
        let name = Array(interfaceName.utf8)
        guard name.count < MemoryLayout.size(ofValue: request.ifr_name) else {
            return nil
        }
        withUnsafeMutableBytes(of: &request.ifr_name) { $0.copyBytes(from: name) }
        request.ifr_ifru.ifru_addr = address.pointee
        guard ioctl(descriptor, addressFlagsRequest, &request) == 0 else {
            return nil
        }
        return UInt32(bitPattern: request.ifr_ifru.ifru_flags6)
    }

    init(interfaces: [String: Interface]) {
        self.interfaces = interfaces
    }

    /// The reading of one getifaddrs list, walked twice: once for the
    /// link-layer entries, which give every interface its index, and once
    /// for the addresses, whose scopes name interfaces through those
    /// indices. A link-layer entry's six-byte address stands where it is a
    /// real one. Where it is not, the address `hardwareAddresses` gives
    /// for that interface's name stands in, and the entry's own stays
    /// where it gives none. `hardwareAddresses` is asked at most once, and
    /// only for a list that holds such an entry. `addressFlags` reads one
    /// IPv6 address's flags and is asked once for each. A list that names
    /// one interface in two link-layer entries, or gives two interfaces
    /// one index, contradicts itself and is no reading at all.
    init?(
        entries first: UnsafeMutablePointer<ifaddrs>?,
        hardwareAddresses: () -> [String: String],
        addressFlags: (String, UnsafePointer<sockaddr_in6>) -> UInt32?
    ) {
        var interfaces = [String: Interface]()
        var names = [UInt32: String]()
        var systemAddresses: [String: String]?
        var cursor = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_LINK else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard interfaces[name] == nil else { return nil }
            let link = Self.link(address)
            if link.index != 0 {
                guard names.updateValue(name, forKey: link.index) == nil else {
                    return nil
                }
            }
            var linkLayerAddress = link.address
            if let listed = link.address,
               RotorFSPeerLinkLayerAddress.canonical(listed) == nil {
                let system = systemAddresses ?? hardwareAddresses()
                systemAddresses = system
                linkLayerAddress = system[name].flatMap(
                    RotorFSPeerLinkLayerAddress.canonical) ?? listed
            }
            interfaces[name] = Interface(
                index: link.index, linkLayerAddress: linkLayerAddress)
        }
        cursor = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            let name = String(cString: entry.pointee.ifa_name)
            var interface = interfaces[name] ?? Interface()
            let flags = entry.pointee.ifa_flags
            interface.flags = flags
            interface.isUp = flags & UInt32(IFF_UP) != 0
            interface.isRunning = flags & UInt32(IFF_RUNNING) != 0
            interface.isLoopback = flags & UInt32(IFF_LOOPBACK) != 0
            if let address = entry.pointee.ifa_addr {
                switch Int32(address.pointee.sa_family) {
                case AF_INET:
                    if let value = Self.ipv4(address) {
                        interface.ipv4Addresses.append(value)
                    }
                case AF_INET6:
                    guard Int(address.pointee.sa_len) >=
                            MemoryLayout<sockaddr_in6>.size else { break }
                    address.withMemoryRebound(
                        to: sockaddr_in6.self, capacity: 1
                    ) { socketAddress in
                        guard let value = Self.ipv6(
                            socketAddress.pointee, ownIndex: interface.index,
                            names: names) else { return }
                        interface.ipv6Addresses.append(IPv6Address(
                            address: value,
                            flags: addressFlags(name, socketAddress)))
                    }
                default:
                    break
                }
            }
            interfaces[name] = interface
        }
        self.interfaces = interfaces
    }

    /// The index and six-byte address a link-layer entry carries. The
    /// address follows the name in `sdl_data`, and the kernel lengthens
    /// the entry past the struct where the two do not fit in it, so both
    /// are read against the entry's own length.
    private static func link(
        _ address: UnsafePointer<sockaddr>
    ) -> (index: UInt32, address: String?) {
        let length = Int(address.pointee.sa_len)
        guard let data = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data),
              length >= data else { return (0, nil) }
        let (index, nameLength, addressLength) = address.withMemoryRebound(
            to: sockaddr_dl.self, capacity: 1
        ) { ($0.pointee.sdl_index, $0.pointee.sdl_nlen, $0.pointee.sdl_alen) }
        let start = data + Int(nameLength)
        guard addressLength == 6, start + 6 <= length else {
            return (UInt32(index), nil)
        }
        let bytes = UnsafeRawBufferPointer(
            start: UnsafeRawPointer(address) + start, count: 6)
        return (UInt32(index),
                bytes.map { String(format: "%02x", $0) }.joined(separator: ":"))
    }

    private static func ipv4(_ address: UnsafePointer<sockaddr>) -> String? {
        guard Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size
        else { return nil }
        var host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            $0.pointee.sin_addr
        }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &host, &text, socklen_t(text.count)) != nil
        else { return nil }
        return String(cString: text)
    }

    /// The numeric address, scoped with the name the list gives its scope
    /// index. A link-local address can carry its scope in the kernel's own
    /// form, in the second 16-bit word of the address, which is moved to
    /// the scope before the address is printed; one that carries none
    /// takes the index of the interface it was listed under. A scope no
    /// interface of the list holds names nothing, and the address is left
    /// out.
    private static func ipv6(
        _ socketAddress: sockaddr_in6, ownIndex: UInt32, names: [UInt32: String]
    ) -> String? {
        var host = socketAddress.sin6_addr
        var scope = socketAddress.sin6_scope_id
        withUnsafeMutableBytes(of: &host) { bytes in
            guard bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 else { return }
            let embedded = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
            if embedded != 0 {
                bytes[2] = 0
                bytes[3] = 0
                if scope == 0 { scope = embedded }
            }
            if scope == 0 { scope = ownIndex }
        }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &host, &text, socklen_t(text.count)) != nil
        else { return nil }
        let value = String(cString: text)
        guard scope != 0 else { return value }
        guard let name = names[scope] else { return nil }
        return value + "%" + name
    }
}

/// The members of this Mac's bridges, the one part of an interface reading
/// no public interface answers: SystemConfiguration's bridge calls are
/// private and `if_bridgevar.h` is not in the SDK, so each bridge in the
/// reading is read with `ifconfig bridgeN`. The answer is kept for the
/// reading it was taken against, for at most `maximumAgeNanoseconds`: a
/// later reading with the same interfaces, flags, indices and addresses
/// takes it back and spawns nothing, and a change to any of them reads
/// the bridges again. A member can join or leave a bridge without changing
/// anything the reading holds, which is what the age bounds.
final class RotorFSBridgeMembership: @unchecked Sendable {
    static let maximumAgeNanoseconds: UInt64 = 30_000_000_000
    /// How long a reading in which a bridge could not be read is kept: long
    /// enough that one pass does not read the bridges twice, short enough
    /// that the next pass tries again.
    static let failedAgeNanoseconds: UInt64 = 2_000_000_000

    static let live = RotorFSBridgeMembership(
        commandOutput: { RotorFSPeerReadOnlyCommand.output($0, $1) },
        now: { DispatchTime.now().uptimeNanoseconds })

    private let commandOutput: @Sendable (String, [String]) -> String?
    private let now: @Sendable () -> UInt64
    private let lock = NSLock()
    private var cached: (
        interfaces: RotorFSInterfaceSnapshot, members: [String: Set<String>?],
        readAtNanoseconds: UInt64)?

    init(
        commandOutput: @escaping @Sendable (String, [String]) -> String?,
        now: @escaping @Sendable () -> UInt64
    ) {
        self.commandOutput = commandOutput
        self.now = now
    }

    /// Each bridge's members in this reading, keyed by the bridge, with
    /// nil for a bridge that could not be read, which is no evidence about
    /// its ports rather than a bridge with no members. One bridge that
    /// cannot be read — a VM's, being set up — says nothing about another,
    /// so each caller decides by the bridges it needs. A reading with no
    /// bridge has no members and spawns nothing. The bridges are read
    /// under the lock, so callers that arrive together spawn one set of
    /// commands between them; a reading with a bridge that failed is kept
    /// only briefly, so the next pass reads it again.
    func members(
        of interfaces: RotorFSInterfaceSnapshot
    ) -> [String: Set<String>?] {
        lock.withLock { () -> [String: Set<String>?] in
            let readAt = self.now()
            if let cached, cached.interfaces == interfaces {
                let failed = cached.members.values.contains { $0 == nil }
                let age = failed
                    ? Self.failedAgeNanoseconds : Self.maximumAgeNanoseconds
                if readAt &- cached.readAtNanoseconds <= age {
                    return cached.members
                }
            }
            let names = Set(interfaces.interfaces.keys)
            var result = [String: Set<String>?]()
            for bridge in names.sorted() where bridge.hasPrefix("bridge") {
                result[bridge] = commandOutput("/sbin/ifconfig", [bridge])
                    .flatMap {
                        Self.members(of: bridge, in: $0, interfaceNames: names)
                    }
            }
            cached = (interfaces, result, readAt)
            return result
        }
    }

    /// Every bridge's members, or nil where any bridge could not be read:
    /// the reading a caller needs that must know no port belongs to any
    /// bridge.
    func allMembers(
        of interfaces: RotorFSInterfaceSnapshot
    ) -> [String: Set<String>]? {
        let members = members(of: interfaces)
        guard !members.values.contains(where: { $0 == nil }) else { return nil }
        return members.compactMapValues { $0 }
    }

    /// The members `ifconfig <bridge>` names, or nil where its output is
    /// not that bridge's complete reading. The one header must name the
    /// bridge, and its `Configuration:` block must be there, since
    /// ifconfig prints that block only where it read the bridge's
    /// parameters. Every member line must carry its flags and name an
    /// interface of the reading the bridge was read for: a member the
    /// reading does not hold means the interfaces moved between the two.
    static func members(
        of bridge: String, in output: String, interfaceNames: Set<String>
    ) -> Set<String>? {
        var header = false
        var configuration = false
        var members = Set<String>()
        for raw in output.split(whereSeparator: \.isNewline) {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if let first = raw.first, !first.isWhitespace {
                guard !header, text.hasPrefix(bridge + ": flags=") else {
                    return nil
                }
                header = true
                continue
            }
            guard header else { return nil }
            let words = text.split(whereSeparator: \.isWhitespace)
            if words.first == "member:" {
                guard words.count >= 3, words[2].hasPrefix("flags="),
                      interfaceNames.contains(String(words[1])) else {
                    return nil
                }
                members.insert(String(words[1]))
            }
            if text == "Configuration:" { configuration = true }
        }
        guard header, configuration else { return nil }
        return members
    }
}

enum RotorFSThunderboltInterfaces {
    /// One reading of the board, answering both of the questions asked of
    /// it, or nil where this Mac could not be read at all. The two are
    /// not the same answer: the RDMA enumeration can time out, the
    /// interface list can fail to read, and a bridge whose members cannot
    /// be read leaves no port known to stand outside it. A reading that
    /// did not happen is no evidence about any port, so a caller that acts
    /// on the ports must not act on nil.
    ///
    /// Both fields come from that one reading, and they are read from it
    /// by different rules: `evidence` is the stricter question of which
    /// ports may serve as standalone discovery ports, `livePorts` the
    /// weaker one of which ports hold a cable. `interfaces` is asked only
    /// once an active device makes the interfaces matter; a caller that
    /// already holds a reading passes it. `activeRDMADevices` reads the
    /// active devices; a test passes its own.
    static func liveInventory(
        activeRDMADevices: () -> [String]? =
            TLRDMADeviceEnumeration.activeThunderboltDevices,
        interfaces: () -> RotorFSInterfaceSnapshot? = RotorFSInterfaceSnapshot.read
    ) -> RotorFSThunderboltInventory? {
        guard let devices = activeRDMADevices() else { return nil }
        // No active Thunderbolt device is a reading, not a failure: this
        // Mac holds no cable, and the rest of the inventory cannot change
        // that.
        guard !devices.isEmpty else {
            return RotorFSThunderboltInventory(evidence: [], livePorts: [])
        }
        guard let interfaces = interfaces() else { return nil }
        return inventory(
            activeRDMADevices: Set(devices), interfaces: interfaces,
            bridgeMembers: RotorFSBridgeMembership.live.allMembers(of: interfaces))
    }

    /// The inventory of one reading, or nil where its bridges could not
    /// be read.
    static func inventory(
        activeRDMADevices: Set<String>, interfaces: RotorFSInterfaceSnapshot,
        bridgeMembers: [String: Set<String>]?
    ) -> RotorFSThunderboltInventory? {
        guard let bridgeMembers else { return nil }
        return RotorFSThunderboltInventory(
            evidence: evidence(
                activeRDMADevices: activeRDMADevices, interfaces: interfaces,
                bridgeMembers: bridgeMembers.values.reduce(into: Set<String>()) {
                    $0.formUnion($1)
                }),
            livePorts: livePorts(
                activeRDMADevices: activeRDMADevices, interfaces: interfaces))
    }

    /// The standalone discovery ports of that reading, or nil where this
    /// Mac could not be read at all.
    static func liveEvidence() -> [RotorFSThunderboltInterfaceEvidence]? {
        liveInventory()?.evidence
    }

    /// The ports for callers that treat an unreadable Mac and a Mac with
    /// no cable alike.
    static func live() -> [RotorFSThunderboltInterfaceEvidence] {
        liveEvidence() ?? []
    }

    /// The names of the ports that hold a cable right now, or nil where
    /// the board could not be read.
    static func livePortNames() -> Set<String>? {
        liveInventory()?.livePorts
    }

    /// macOS's name for a local port's network interface — `Thunderbolt 4`,
    /// as the Thunderbolt Bridge member list shows it, not the name of a
    /// network service set up on the port — for the one place a person is
    /// shown which cable a pairing runs over. Every other part of RotorFS
    /// keys on the BSD name, so this is the only translation of it into a
    /// word, and a port macOS names nothing keeps the BSD name instead of
    /// gaining an invented one.
    static func portLabel(for interfaceName: String) -> String? {
        let interfaces = SCNetworkInterfaceCopyAll()
        for index in 0..<CFArrayGetCount(interfaces) {
            let interface = unsafeBitCast(
                CFArrayGetValueAtIndex(interfaces, index),
                to: SCNetworkInterface.self)
            guard let name = SCNetworkInterfaceGetBSDName(interface),
                  name as String == interfaceName,
                  let label = SCNetworkInterfaceGetLocalizedDisplayName(
                    interface) else { continue }
            return label as String
        }
        return nil
    }

    /// The ports that hold a cable right now: the `enN` names whose RDMA
    /// device is active and whose interface is UP and RUNNING in this
    /// same reading. Route liveness asks a weaker question than
    /// discovery eligibility does — is the cable in? — so a hardware
    /// address, how many link-local addresses a port owns and which
    /// bridge it belongs to decide nothing here: a port that answers
    /// none of those still holds the cable a saved route authenticated
    /// over.
    static func livePorts(
        activeRDMADevices: Set<String>, interfaces: RotorFSInterfaceSnapshot
    ) -> Set<String> {
        Set(activeRDMADevices.compactMap { device -> String? in
            guard let name = portName(rdmaDevice: device),
                  let interface = interfaces.interfaces[name],
                  interface.isUp, interface.isRunning else { return nil }
            return name
        })
    }

    /// The ports that may stand as standalone discovery ports, which is
    /// the stricter of the two questions the board is read for: a port
    /// with an active RDMA device, UP and RUNNING, in no bridge, with an
    /// index, exactly one hardware address that is not the redacted one,
    /// and exactly one usable link-local address scoped to itself.
    static func evidence(
        activeRDMADevices: Set<String>, interfaces: RotorFSInterfaceSnapshot,
        bridgeMembers: Set<String>
    ) -> [RotorFSThunderboltInterfaceEvidence] {
        activeRDMADevices.sorted().compactMap { device in
            guard let name = portName(rdmaDevice: device),
                  let interface = interfaces.interfaces[name],
                  interface.isUp, interface.isRunning,
                  !bridgeMembers.contains(name), interface.index != 0,
                  let mac = interface.linkLayerAddress.flatMap(
                    RotorFSPeerLinkLayerAddress.canonical),
                  mac != "02:00:00:00:00:00" else { return nil }
            let local = Set(interface.ipv6Addresses.filter(\.isUsable)
                .compactMap { scopedLinkLocalAddress($0.address, interfaceName: name) })
            guard local.count == 1, let address = local.first else { return nil }
            return RotorFSThunderboltInterfaceEvidence(
                interfaceName: name, interfaceIndex: interface.index,
                address: address, linkLayerAddress: mac)
        }
    }

    /// The `enN` interface an `rdma_enN` device names, or nil for any
    /// other device.
    private static func portName(rdmaDevice device: String) -> String? {
        guard device.hasPrefix("rdma_en") else { return nil }
        let name = String(device.dropFirst(5))
        guard name.count > 2, name.dropFirst(2).allSatisfy(\.isNumber) else {
            return nil
        }
        return name
    }

    static func scopedLinkLocalAddress(
        _ value: String, interfaceName: String
    ) -> String? {
        let pieces = value.split(separator: "%", omittingEmptySubsequences: false)
        guard pieces.count == 2, pieces[1] == Substring(interfaceName) else {
            return nil
        }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(pieces[0]), &address) == 1 else { return nil }
        let isLinkLocal = withUnsafeBytes(of: address) {
            $0[0] == 0xfe && ($0[1] & 0xc0) == 0x80
        }
        guard isLinkLocal else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &text, socklen_t(text.count)) != nil
        else { return nil }
        return String(cString: text) + "%" + interfaceName
    }

    static func endpointAddress(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            candidate = String(text[text.index(after: text.startIndex)..<end])
        } else if text.contains(":"), let dot = text.lastIndex(of: "."),
                  UInt16(text[text.index(after: dot)...]) != nil {
            // Network.framework describes a numeric IPv6 host/port as
            // fe80::1%en7.19819, rather than the bracketed URI spelling.
            candidate = String(text[..<dot])
        } else if let colon = text.lastIndex(of: ":"),
                  UInt16(text[text.index(after: colon)...]) != nil {
            candidate = String(text[..<colon])
        } else {
            candidate = text
        }
        return try? TLProductStore.validatedAddress(candidate)
    }

    /// Scope identifiers name interfaces on the receiving Mac. Only compare
    /// host bytes across Macs; authorization separately verifies the observed
    /// local scope and port using matching(context:).
    static func sameHost(_ left: String, _ right: String) -> Bool {
        if left == right { return true }
        var lhs = in6_addr()
        var rhs = in6_addr()
        guard let leftHost = left.split(separator: "%").first,
              let rightHost = right.split(separator: "%").first,
              inet_pton(AF_INET6, String(leftHost), &lhs) == 1,
              inet_pton(AF_INET6, String(rightHost), &rhs) == 1 else { return false }
        return withUnsafeBytes(of: lhs) { leftBytes in
            withUnsafeBytes(of: rhs) { leftBytes.elementsEqual($0) }
        }
    }

    static func matching(
        context: RotorFSPeerAuthenticatedContext
    ) -> RotorFSThunderboltInterfaceEvidence? {
        guard let local = endpointAddress(context.localEndpoint),
              scopedLinkLocalAddress(local, interfaceName: context.interfaceName) != nil,
              let remote = endpointAddress(context.remoteEndpoint),
              scopedLinkLocalAddress(remote, interfaceName: context.interfaceName) != nil
        else { return nil }
        return matching(context: context, interfaces: live())
    }

    static func matching(
        context: RotorFSPeerAuthenticatedContext,
        interfaces: [RotorFSThunderboltInterfaceEvidence]
    ) -> RotorFSThunderboltInterfaceEvidence? {
        guard let local = endpointAddress(context.localEndpoint),
              let remote = endpointAddress(context.remoteEndpoint),
              let localAddress = scopedLinkLocalAddress(
                local, interfaceName: context.interfaceName),
              scopedLinkLocalAddress(remote, interfaceName: context.interfaceName) != nil
        else { return nil }
        let matches = interfaces.filter {
            $0.interfaceName == context.interfaceName && $0.address == localAddress
        }
        return matches.count == 1 ? matches.first : nil
    }
}

struct RotorFSPeerServiceEndpoint: Equatable, Sendable {
    let discoveryID: UUID
    let displayName: String
    let serviceName: String
    let hostName: String
    let address: String
    let identityFingerprint: String
    let port: UInt16
    let protocolVersion: UInt16
    let interfaceIndex: UInt32
    let linkLayerAddresses: [String]
    let hardwareModel: String?
    /// The local link this endpoint was answered on. Stamped once the
    /// interface it arrived on has been classified; `.unknown` until then
    /// and wherever the interface has no name of its own.
    var linkClass: RotorFSLinkClass
    /// The interface a connection to this endpoint must leave by, set by
    /// a browse of the cable alone (`cableTrustedCandidates`): the one it
    /// was found on. Nil wherever the kernel may route it.
    var requiredInterface: String?

    init(
        discoveryID: UUID, displayName: String, serviceName: String,
        hostName: String, address: String, identityFingerprint: String,
        port: UInt16, protocolVersion: UInt16, interfaceIndex: UInt32,
        linkLayerAddresses: [String] = [], hardwareModel: String? = nil,
        linkClass: RotorFSLinkClass = .unknown
    ) {
        self.discoveryID = discoveryID
        self.displayName = displayName
        self.serviceName = serviceName
        self.hostName = hostName
        self.address = address
        self.identityFingerprint = identityFingerprint
        self.port = port
        self.protocolVersion = protocolVersion
        self.interfaceIndex = interfaceIndex
        self.linkLayerAddresses = Array(Set(linkLayerAddresses.compactMap(
            RotorFSPeerLinkLayerAddress.canonical))).sorted()
        self.hardwareModel = hardwareModel
        self.linkClass = linkClass
        requiredInterface = nil
    }
}

struct RotorFSPeerPhysicalRouteBinding: Equatable, Sendable {
    let peerLinkLayerAddress: String
    let bridgeMember: String
    let rdmaDevice: String
}

enum RotorFSPeerDiscoveryError: LocalizedError, Equatable {
    case bridgeUnavailable
    case browseFailed(Int32)
    case commandFailed(String)
    case localNetworkDenied

    var errorDescription: String? {
        switch self {
        case .bridgeUnavailable:
            return "The Thunderbolt bridge interface bridge0 is unavailable."
        case .browseFailed(let code):
            return "Native RotorFS DNS-SD discovery failed with code \(code)."
        case .commandFailed(let path):
            return "RotorFS could not read required network state with \(path)."
        case .localNetworkDenied:
            return RotorFSLocalNetworkPermission.guidance
        }
    }

    static func browseFailure(_ code: Int32) -> RotorFSPeerDiscoveryError {
        code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
            ? .localNetworkDenied
            : .browseFailed(code)
    }
}

struct RotorFSPeerDiscoveryFailure: Sendable {
    let interfaceName: String
    let errorCode: Int32?
    let detail: String
}

/// Whose records a browse returns, and how it tells whose a record is.
enum RotorFSPeerBrowseIdentity: Equatable, Sendable {
    /// The records a Mac announces for pairing, each by the identity it
    /// names: the Thunderbolt ones. A record that names none is not one.
    case pairing
    /// The records whose contact tag the Mac with this fingerprint made,
    /// on any link: how a trusted Mac is found.
    case trusted(fingerprint: String)
}

struct RotorFSPeerDiscoverySystem: Sendable {
    let interfaceIndex: @Sendable (String) -> UInt32
    let browse: @Sendable (
        UInt32, String, String, TimeInterval, RotorFSPeerBrowseIdentity
    ) throws -> [RotorFSPeerServiceEndpoint]
    let commandOutput: @Sendable (String, [String]) -> String?
    /// The active Thunderbolt RDMA devices, or nil when unknown.
    let activeRDMADevices: @Sendable () -> [String]?
    /// The local link an interface index names, or `.unknown`.
    let linkClass: @Sendable (UInt32) -> RotorFSLinkClass
    var standaloneInterfaces: @Sendable () -> [RotorFSThunderboltInterfaceEvidence] = { [] }
    /// What System Settings calls a local port, or nil when macOS names it
    /// nothing.
    var portLabel: @Sendable (String) -> String? = {
        RotorFSThunderboltInterfaces.portLabel(for: $0)
    }
    /// The interfaces of the ports the user turned off for folders.
    var folderPortsOff: @Sendable () -> Set<String> = {
        RotorFSFolderPorts.shared.interfacesOff
    }
    /// The Thunderbolt ports the paired Mac with this fingerprint last said
    /// it has, or nil when it has said nothing.
    var peerPorts: @Sendable (String) -> [RotorFSPeerPort]? = {
        RotorFSPeerPortLayouts.shared.ports(fingerprint: $0)
    }

    static let live = RotorFSPeerDiscoverySystem(
        interfaceIndex: { if_nametoindex($0) },
        browse: { interfaceIndex, type, domain, timeout, identity in
            try RotorFSPeerDNSServiceBrowser.browse(
                interfaceIndex: interfaceIndex, serviceType: type,
                domain: domain, timeoutSeconds: timeout,
                identity: identity)
        },
        commandOutput: { executable, arguments in
            RotorFSPeerReadOnlyCommand.output(executable, arguments)
        },
        activeRDMADevices: { TLRDMADeviceEnumeration.activeThunderboltDevices() },
        linkClass: { RotorFSLocalLinkClassifier.classify(interfaceIndex: $0) },
        standaloneInterfaces: { RotorFSThunderboltInterfaces.live() })
}

struct RotorFSPeerDiscovery: Sendable {
    private let system: RotorFSPeerDiscoverySystem

    init(system: RotorFSPeerDiscoverySystem = .live) {
        self.system = system
    }

    static func resolvedInterfaceIndex(
        requested: UInt32, observed: UInt32
    ) -> UInt32? {
        guard observed != 0,
              requested == 0 || requested == observed else { return nil }
        return observed
    }

    func discover(
        timeoutSeconds: TimeInterval = 1.5,
        excludingFingerprint: String? = nil
    ) throws
        -> [RotorFSPhysicalPeer]
    {
        try scan(
            timeoutSeconds: timeoutSeconds,
            excludingFingerprint: excludingFingerprint).peers
    }

    /// `preferredPort` is a local interface the caller has already named to
    /// the person — the port the Trust sheet's line shows — and the fold
    /// below presents that port's contact while the Mac is still on it.
    func scan(
        timeoutSeconds: TimeInterval = 1.5,
        excludingFingerprint: String? = nil,
        preferredPort: String? = nil
    ) throws -> RotorFSPeerDiscoveryResult {
        let standalone = system.standaloneInterfaces()
        let bridgeIndex = system.interfaceIndex(
            RotorFSPeerControlConstants.bridgeInterface)
        guard bridgeIndex != 0 || !standalone.isEmpty else {
            return RotorFSPeerDiscoveryResult(
                status: .bridgeUnavailable, peers: [],
                detail: "The Thunderbolt bridge interface bridge0 is unavailable.")
        }
        let bridge = bridgeIndex == 0 ? "" :
            try requiredOutput("/sbin/ifconfig", ["bridge0"])
        let bridgeActive = Self.bridgeIsActive(bridge)
        guard bridgeActive || !standalone.isEmpty else {
            return RotorFSPeerDiscoveryResult(
                status: .noLink, peers: [],
                detail: "The Thunderbolt bridge has no active direct link.")
        }
        let endpoints = bridgeActive ? try system.browse(
            bridgeIndex, RotorFSPeerControlConstants.serviceType,
            RotorFSPeerControlConstants.serviceDomain,
            min(max(timeoutSeconds, 0.1), 5.0), .pairing)
            .filter { $0.identityFingerprint != excludingFingerprint } : []
        let physicalEndpoints = endpoints.filter {
            $0.serviceName ==
                RotorFSPeerControlConstants.physicalServiceName(
                    discoveryID: $0.discoveryID)
        }

        // DNS-SD supplies the candidate set and the remote bridge-member
        // addresses. The local bridge cache must corroborate exactly one of
        // those routing hints. Missing data leaves the peer visible but
        // disabled; ARP/NDP never acts as a peer discovery source or fallback.
        var peers = Self.map(
            endpoints: physicalEndpoints, bridgeIndex: bridgeIndex,
            bridgeOutput: bridge,
            activeRDMADevices: Set(system.activeRDMADevices() ?? []))
        var standalonePeers = [RotorFSPhysicalPeer]()
        for interface in standalone {
            let found = try system.browse(
                interface.interfaceIndex, RotorFSPeerControlConstants.serviceType,
                RotorFSPeerControlConstants.serviceDomain,
                min(max(timeoutSeconds, 0.1), 5.0), .pairing)
                .filter { $0.identityFingerprint != excludingFingerprint }
            standalonePeers += Self.mapStandalone(
                endpoints: found, interface: interface)
        }
        peers += standalonePeers
        // One card per peer even when the same peer has a bridge and a
        // standalone contact, or a cable into each of two ports: two cables
        // to one Mac are one Mac. The card is that Mac's usable contact on
        // the port the caller asked for, and on this Mac's first port by
        // BSD name where it asked for none or the Mac has since left the one it
        // named, and it carries how many usable contacts folded into it and
        // what that port is called, so the Trust sheet can say which link
        // the pairing runs over. A named port is honored here and nowhere
        // else: a trust request carries the port its sheet showed, and this
        // one fold is what makes the scan behind the request agree with it.
        // Conflicting identities never become selectable.
        let portLabel = system.portLabel
        // A port that is off for folders is still a link: the Mac is found
        // and paired on it. It is no lane and no folder route, so the two
        // counts a folder's route is chosen by leave it out.
        let portsOff = system.folderPortsOff()
        // A cable carries folders only if both Macs have its port on. The
        // other Mac's end is known once that Mac, paired with this one, has
        // listed its ports: a standalone contact's hardware address is the
        // far port's own, and the list says which port that is and whether
        // it is off. A Mac that has listed nothing is taken to have every
        // port on, as every Mac on an earlier version is. So is the far
        // end of a link through the bridge, whose address the bridge may
        // have made its own: a guess there could turn off a link that
        // works.
        let peerPorts = system.peerPorts
        let link: (RotorFSPhysicalPeer) -> RotorFSPeerLink? = { peer in
            guard peer.isEnabled, let local = peer.bridgeMember else { return nil }
            let far = !standalonePeers.contains(peer) ? nil
                : peer.linkLayerAddress.flatMap { address in
                    peerPorts(peer.identityFingerprint)?.first {
                        $0.linkLayerAddress == address
                    }
                }
            return RotorFSPeerLink(
                localPort: local, remotePort: far,
                isOffHere: portsOff.contains(local))
        }
        let carriesFolders: (RotorFSPhysicalPeer) -> Bool = { peer in
            // A usable contact that names no port of this Mac is no port
            // the user turned off.
            peer.isEnabled && link(peer)?.carriesFolders != false
        }
        peers = Dictionary(grouping: peers, by: \.discoveryID).values.map { values in
            let selected = values.sorted {
                if $0.isEnabled != $1.isEnabled { return $0.isEnabled }
                if let preferredPort {
                    let preferred = $0.bridgeMember == preferredPort
                    if preferred != ($1.bridgeMember == preferredPort) {
                        return preferred
                    }
                }
                let ports = Self.portOrder($0.bridgeMember, $1.bridgeMember)
                if ports != .orderedSame { return ports == .orderedAscending }
                return $0.address < $1.address
            }[0]
            guard Set(values.map(\.identityFingerprint)).count == 1 else {
                return RotorFSPhysicalPeer(
                    discoveryID: selected.discoveryID, displayName: selected.displayName,
                    hostName: selected.hostName, address: selected.address,
                    identityFingerprint: selected.identityFingerprint,
                    controlPort: selected.controlPort, protocolVersion: selected.protocolVersion,
                    linkLayerAddress: nil, bridgeMember: nil, rdmaDevice: nil,
                    mappingState: .ambiguous, disabledReason: "Conflicting identities use one discovery ID.",
                    hardwareModel: selected.hardwareModel)
            }
            let links = values.compactMap(link).sorted {
                Self.portOrder($0.localPort, $1.localPort) == .orderedAscending
            }
            return Self.folded(
                selected, links: links,
                linkCount: values.filter(\.isEnabled).count,
                standaloneLinkCount: values.filter {
                    carriesFolders($0) && standalonePeers.contains($0)
                }.count,
                folderLinkCount: values.filter(carriesFolders).count,
                portLabel: selected.isEnabled &&
                    standalonePeers.contains(selected)
                    ? selected.bridgeMember.flatMap(portLabel) : nil)
        }.sorted { $0.discoveryID.uuidString < $1.discoveryID.uuidString }
        return RotorFSPeerDiscoveryResult(
            status: .available, peers: peers, detail: nil)
    }

    /// The records of the trusted Mac with this fingerprint, found by the
    /// contact tag every record carries: on the cable, Ethernet and Wi-Fi
    /// alike. An Ethernet or Wi-Fi record names no identity at all.
    func trustedCandidates(
        fingerprint: String, interfaceIndex: UInt32 = 0,
        timeoutSeconds: TimeInterval = 1.5
    ) throws -> [RotorFSPeerServiceEndpoint] {
        let endpoints = try system.browse(
            interfaceIndex, RotorFSPeerControlConstants.serviceType,
            RotorFSPeerControlConstants.serviceDomain,
            min(max(timeoutSeconds, 0.1), 5.0),
            .trusted(fingerprint: fingerprint))
        var seen = Set<String>()
        return endpoints.filter {
            $0.interfaceIndex != 0 &&
                (interfaceIndex == 0 || $0.interfaceIndex == interfaceIndex) &&
                $0.port == RotorFSPeerControlConstants.controlPort &&
                $0.protocolVersion == RotorFSPeerControlConstants.version &&
                $0.identityFingerprint == fingerprint &&
                Self.validAdvertisement($0) &&
                seen.insert("\($0.interfaceIndex)|\($0.address)").inserted
        }.map { endpoint -> RotorFSPeerServiceEndpoint in
            var classified = endpoint
            classified.linkClass = system.linkClass(endpoint.interfaceIndex)
            return classified
        }.sorted {
            // The link decides first: the cable, then wired Ethernet, then
            // Wi-Fi, and an interface with no name of its own last. An
            // interface index is arbitrary and does not survive a reboot,
            // so it does not decide the order.
            if $0.linkClass.rank != $1.linkClass.rank {
                return $0.linkClass.rank < $1.linkClass.rank
            }
            return Self.endpointOrder($0, $1)
        }
    }

    /// The records of the trusted Mac with this fingerprint on the cable
    /// alone: browsed on the Thunderbolt Bridge and on each verified
    /// standalone Thunderbolt port, the links this Mac announces itself on
    /// whatever it trusts, and on no Ethernet or Wi-Fi interface. Each
    /// record it keeps names the interface it was found on as the one a
    /// connection to it must leave by, so an IPv4 address on the bridge is
    /// dialled over the bridge however the routing table would send it. A
    /// record scoped to another interface is dropped. A browse on one
    /// interface that fails leaves the others to answer, except a refusal
    /// of Local Network access, which refuses them all.
    func cableTrustedCandidates(
        fingerprint: String
    ) throws -> [RotorFSPeerServiceEndpoint] {
        let bridge = system.interfaceIndex(
            RotorFSPeerControlConstants.bridgeInterface)
        var interfaces = [(index: UInt32, name: String)]()
        if bridge != 0 {
            interfaces.append(
                (index: bridge, name: RotorFSPeerControlConstants.bridgeInterface))
        }
        for interface in system.standaloneInterfaces()
            where interface.interfaceIndex != 0 &&
                !interfaces.contains(where: {
                    $0.index == interface.interfaceIndex
                }) {
            interfaces.append(
                (index: interface.interfaceIndex, name: interface.interfaceName))
        }
        var found = [RotorFSPeerServiceEndpoint]()
        for interface in interfaces {
            do {
                found += try trustedCandidates(
                    fingerprint: fingerprint, interfaceIndex: interface.index
                ).compactMap {
                    if let separator = $0.address.lastIndex(of: "%"),
                       $0.address[$0.address.index(after: separator)...] !=
                        Substring(interface.name) {
                        return nil
                    }
                    var bound = $0
                    bound.requiredInterface = interface.name
                    return bound
                }
            } catch RotorFSPeerDiscoveryError.localNetworkDenied {
                throw RotorFSPeerDiscoveryError.localNetworkDenied
            } catch {
                continue
            }
        }
        return found.map {
            var cable = $0
            cable.linkClass = .thunderbolt
            return cable
        }
    }

    /// Fresh candidates only: callers still authenticate the pinned identity
    /// and prove RDMA before recording or using the route.
    /// `standaloneInterfaces` is the reading of this Mac's ports the
    /// caller already took, so one connection reads the board once and
    /// both the browse and the candidate rule answer for that reading.
    /// Without one the board is read here.
    func independentThunderboltCandidates(
        fingerprint: String,
        standaloneInterfaces: [RotorFSThunderboltInterfaceEvidence]? = nil,
        stopRequested: @Sendable () -> Bool = { false },
        diagnostic: @Sendable (RotorFSPeerDiscoveryFailure) -> Void = { _ in }
    ) throws -> [(RotorFSPeerServiceEndpoint, String)] {
        try Task.checkCancellation()
        if stopRequested() { throw CancellationError() }
        let interfaces = standaloneInterfaces ?? system.standaloneInterfaces()
        guard !interfaces.isEmpty else { return [] }
        var candidates = [(RotorFSPeerServiceEndpoint, String)]()
        var seen = Set<String>()
        // A global browse shares its record and resolution budgets with every
        // network. Give each verified physical port its own bounded browse so
        // Ethernet advertisements cannot crowd out a second Thunderbolt path.
        for interface in interfaces {
            try Task.checkCancellation()
            if stopRequested() { throw CancellationError() }
            let endpoints: [RotorFSPeerServiceEndpoint]
            do {
                endpoints = try trustedCandidates(
                    fingerprint: fingerprint,
                    interfaceIndex: interface.interfaceIndex)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if stopRequested() { throw CancellationError() }
                let code: Int32?
                switch error {
                case RotorFSPeerDiscoveryError.browseFailed(let value): code = value
                case RotorFSPeerDiscoveryError.localNetworkDenied:
                    code = Int32(kDNSServiceErr_PolicyDenied)
                default: code = nil
                }
                diagnostic(RotorFSPeerDiscoveryFailure(
                    interfaceName: interface.interfaceName, errorCode: code,
                    detail: error.localizedDescription))
                if case RotorFSPeerDiscoveryError.localNetworkDenied = error {
                    throw error
                }
                continue
            }
            try Task.checkCancellation()
            if stopRequested() { throw CancellationError() }
            for endpoint in endpoints {
                let matches = interfaces.filter {
                    $0.interfaceIndex == endpoint.interfaceIndex &&
                        RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                            endpoint.address, interfaceName: $0.interfaceName) != nil
                }
                guard matches.count == 1, matches.first == interface,
                      let address = RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                        endpoint.address, interfaceName: interface.interfaceName),
                      seen.insert("\(interface.rdmaDevice)|\(address)").inserted
                else { continue }
                var direct = endpoint
                direct.linkClass = .thunderbolt
                candidates.append((direct, interface.rdmaDevice))
            }
        }
        return candidates
    }

    static func mapStandalone(
        endpoints: [RotorFSPeerServiceEndpoint],
        interface: RotorFSThunderboltInterfaceEvidence
    ) -> [RotorFSPhysicalPeer] {
        let eligible = endpoints.filter { endpoint in
            let prefix = "rfs-\(endpoint.discoveryID.uuidString.lowercased())-en"
            let suffix = endpoint.serviceName.dropFirst(prefix.count)
            return endpoint.interfaceIndex == interface.interfaceIndex &&
                endpoint.port == RotorFSPeerControlConstants.controlPort &&
                endpoint.serviceName.hasPrefix(prefix) && !suffix.isEmpty &&
                suffix.allSatisfy(\.isNumber) && validAdvertisement(endpoint) &&
                RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                    endpoint.address, interfaceName: interface.interfaceName) != nil &&
                endpoint.linkLayerAddresses.count == 1
        }
        let conflictingPeers = Set(eligible.map(\.identityFingerprint)).count > 1
        return Dictionary(grouping: eligible, by: \.discoveryID).values.map { values in
            let first = values.sorted(by: endpointOrder)[0]
            let consistent = !conflictingPeers && Set(values.map(\.identityFingerprint)).count == 1 &&
                Set(values.map(\.displayName)).count == 1 &&
                Set(values.flatMap(\.linkLayerAddresses)).count == 1
            let compatible = first.protocolVersion == RotorFSPeerControlConstants.version
            return physicalPeer(
                endpoint: first,
                member: consistent && compatible ? interface.interfaceName : nil,
                rdmaDevice: consistent && compatible ? interface.rdmaDevice : nil,
                state: !consistent ? .ambiguous : compatible ? .ready : .incompatibleVersion,
                reason: conflictingPeers ? "More than one Mac was found on this Thunderbolt port." :
                    !consistent ? "The connection information for this Mac is inconsistent." :
                    compatible ? nil : "This Mac needs a compatible version of RotorFS.",
                linkLayerAddress: consistent && compatible ? first.linkLayerAddresses.first : nil)
        }
    }

    private func requiredOutput(
        _ executable: String, _ arguments: [String]
    ) throws -> String {
        guard let output = system.commandOutput(executable, arguments) else {
            throw RotorFSPeerDiscoveryError.commandFailed(executable)
        }
        return output
    }

    private static func bridgeIsActive(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces) == "status: active"
        }
    }

    static func map(
        endpoints: [RotorFSPeerServiceEndpoint], bridgeIndex: UInt32,
        bridgeOutput: String, activeRDMADevices: Set<String>
    ) -> [RotorFSPhysicalPeer] {
        let bridgeMembers = addressCacheMembers(in: bridgeOutput)
        let activeRDMA = activeRDMADevices
        let eligible = endpoints.filter {
            $0.interfaceIndex == bridgeIndex &&
                $0.port == RotorFSPeerControlConstants.controlPort &&
                $0.serviceName ==
                    RotorFSPeerControlConstants.physicalServiceName(
                        discoveryID: $0.discoveryID) &&
                validAdvertisement($0)
        }
        let grouped = Dictionary(grouping: eligible, by: \.discoveryID)
        let mapped = grouped.values.compactMap { values in
            mappedPeer(
                endpoints: values,
                bridgeMembers: bridgeMembers, activeRDMA: activeRDMA)
        }
        let readyRoutes = Dictionary(grouping: mapped.filter {
            $0.mappingState == .ready
        }) {
            "\($0.linkLayerAddress ?? "")|\($0.bridgeMember ?? "")|\($0.rdmaDevice ?? "")"
        }
        let conflictingRoutes = Set(readyRoutes.compactMap { key, values in
            Set(values.map(\.discoveryID)).count > 1 ? key : nil
        })
        let readyAddresses = Dictionary(grouping: mapped.filter {
            $0.mappingState == .ready
        }, by: \.address)
        let conflictingAddresses = Set(
            readyAddresses.compactMap { address, values in
                Set(values.map(\.discoveryID)).count > 1 ? address : nil
            })
        return mapped.map { peer in
            let key = "\(peer.linkLayerAddress ?? "")|\(peer.bridgeMember ?? "")|\(peer.rdmaDevice ?? "")"
            guard peer.mappingState == .ready,
                  conflictingRoutes.contains(key) ||
                    conflictingAddresses.contains(peer.address) else {
                return peer
            }
            return RotorFSPhysicalPeer(
                discoveryID: peer.discoveryID,
                displayName: peer.displayName, hostName: peer.hostName,
                address: peer.address,
                identityFingerprint: peer.identityFingerprint,
                controlPort: peer.controlPort,
                protocolVersion: peer.protocolVersion,
                linkLayerAddress: nil,
                bridgeMember: nil, rdmaDevice: nil,
                mappingState: .ambiguous,
                disabledReason:
                    "More than one discovered peer claims the same physical route.",
                hardwareModel: peer.hardwareModel)
        }.sorted {
            let nameOrder = $0.displayName.localizedStandardCompare($1.displayName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return $0.discoveryID.uuidString < $1.discoveryID.uuidString
        }
    }

    private struct EndpointMapping {
        let endpoint: RotorFSPeerServiceEndpoint
        let peerLinkLayerAddress: String?
        let member: String?
        let rdmaDevice: String?
        let state: RotorFSPeerMappingState
        let reason: String?
    }

    private static func mappedPeer(
        endpoints: [RotorFSPeerServiceEndpoint],
        bridgeMembers: [String: Set<String>], activeRDMA: Set<String>
    ) -> RotorFSPhysicalPeer? {
        guard let first = endpoints.sorted(by: endpointOrder).first else { return nil }
        let identities = Set(endpoints.map(\.identityFingerprint))
        let names = Set(endpoints.map(\.displayName))
        let serviceNames = Set(endpoints.map(\.serviceName))
        let versions = Set(endpoints.map(\.protocolVersion))
        if identities.count != 1 || names.count != 1 || serviceNames.count != 1 ||
            versions.count != 1 {
            return physicalPeer(
                endpoint: first, member: nil, rdmaDevice: nil,
                state: .ambiguous,
                reason: "Conflicting DNS-SD records use the same discovery ID.")
        }
        if first.protocolVersion != RotorFSPeerControlConstants.version {
            return physicalPeer(
                endpoint: first, member: nil, rdmaDevice: nil,
                state: .incompatibleVersion,
                reason: "This peer uses control protocol version " +
                    "\(first.protocolVersion); this build requires version " +
                    "\(RotorFSPeerControlConstants.version).")
        }

        let mappings = endpoints.map {
            mapEndpoint(
                $0, bridgeMembers: bridgeMembers, activeRDMA: activeRDMA)
        }
        let ready = mappings.filter { $0.state == .ready }
        let readyLinks = Set(ready.compactMap { mapping -> String? in
            guard let peerLinkLayerAddress = mapping.peerLinkLayerAddress,
                  let member = mapping.member,
                  let device = mapping.rdmaDevice else { return nil }
            return "\(peerLinkLayerAddress)|\(member)|\(device)"
        })
        if readyLinks.count > 1 {
            return physicalPeer(
                endpoint: first, member: nil, rdmaDevice: nil,
                state: .ambiguous,
                reason: "The DNS-SD service maps to more than one direct link.")
        }
        if let selected = ready.sorted(by: { endpointOrder($0.endpoint, $1.endpoint) }).first {
            return physicalPeer(
                endpoint: selected.endpoint, member: selected.member,
                rdmaDevice: selected.rdmaDevice, state: .ready, reason: nil,
                linkLayerAddress: selected.peerLinkLayerAddress)
        }
        let selected = mappings.sorted {
            if stateRank($0.state) != stateRank($1.state) {
                return stateRank($0.state) < stateRank($1.state)
            }
            return endpointOrder($0.endpoint, $1.endpoint)
        }.first!
        return physicalPeer(
            endpoint: selected.endpoint, member: selected.member,
            rdmaDevice: selected.rdmaDevice,
            state: selected.state, reason: selected.reason,
            linkLayerAddress: selected.peerLinkLayerAddress)
    }

    private static func mapEndpoint(
        _ endpoint: RotorFSPeerServiceEndpoint,
        bridgeMembers: [String: Set<String>], activeRDMA: Set<String>
    ) -> EndpointMapping {
        let address = canonicalAddress(endpoint.address)
        // Bridge enrollment retains its IPv4/FDB path. Scoped IPv6
        // enrollment is admitted only through standalone port evidence.
        guard !address.contains(":") else {
            return EndpointMapping(
                endpoint: endpoint, peerLinkLayerAddress: nil,
                member: nil, rdmaDevice: nil,
                state: .rdmaUnavailable,
                reason: "This Thunderbolt connection is not ready for pairing.")
        }
        guard !endpoint.linkLayerAddresses.isEmpty else {
            return EndpointMapping(
                endpoint: endpoint, peerLinkLayerAddress: nil,
                member: nil, rdmaDevice: nil,
                state: .neighborUnavailable,
                reason: "The physical Bonjour record has no bridge-member routing hints.")
        }
        let matchingMACs = endpoint.linkLayerAddresses.filter {
            bridgeMembers[$0] != nil
        }
        guard matchingMACs.count == 1, let mac = matchingMACs.first else {
            return EndpointMapping(
                endpoint: endpoint, peerLinkLayerAddress: nil,
                member: nil, rdmaDevice: nil,
                state: matchingMACs.isEmpty
                    ? .bridgeMemberUnavailable : .ambiguous,
                reason: matchingMACs.isEmpty
                    ? "None of the endpoint routing hints is present in the bridge0 address cache."
                    : "The endpoint routing hints map to more than one bridge0 member.")
        }
        let members = bridgeMembers[mac]
        guard let members, members.count == 1,
              let member = members.first else {
            return EndpointMapping(
                endpoint: endpoint, peerLinkLayerAddress: nil,
                member: nil, rdmaDevice: nil,
                state: members == nil ? .bridgeMemberUnavailable : .ambiguous,
                reason: members == nil
                    ? "The endpoint MAC is not present in the bridge0 address cache."
                    : "The endpoint MAC maps to more than one bridge0 member.")
        }
        let rdmaDevice = "rdma_\(member)"
        guard activeRDMA.contains(rdmaDevice) else {
            return EndpointMapping(
                endpoint: endpoint, peerLinkLayerAddress: mac,
                member: member, rdmaDevice: nil,
                state: .rdmaUnavailable,
                reason: "The mapped bridge member has no active matching RDMA device.")
        }
        return EndpointMapping(
            endpoint: endpoint, peerLinkLayerAddress: mac,
            member: member, rdmaDevice: rdmaDevice,
            state: .ready, reason: nil)
    }

    static func physicalRoute(
        linkLayerAddresses: [String], bridgeOutput: String,
        activeRDMADevices: Set<String>
    ) -> RotorFSPeerPhysicalRouteBinding? {
        let canonical = linkLayerAddresses.compactMap(
            RotorFSPeerLinkLayerAddress.canonical)
        guard !canonical.isEmpty,
              canonical.count == linkLayerAddresses.count,
              canonical.count <=
                RotorFSPeerControlConstants.maximumAdvertisedLinkLayerAddresses,
              Set(canonical).count == canonical.count else { return nil }
        let bridgeMembers = addressCacheMembers(in: bridgeOutput)
        let matching = canonical.filter { bridgeMembers[$0] != nil }
        guard matching.count == 1, let peerAddress = matching.first,
              let members = bridgeMembers[peerAddress], members.count == 1,
              let member = members.first else { return nil }
        let rdmaDevice = "rdma_\(member)"
        guard activeRDMADevices.contains(rdmaDevice) else { return nil }
        return RotorFSPeerPhysicalRouteBinding(
            peerLinkLayerAddress: peerAddress,
            bridgeMember: member, rdmaDevice: rdmaDevice)
    }

    /// This Mac's ports in the order a person reads them — en5 before en7
    /// before en10 — with a contact that names no port last.
    private static func portOrder(
        _ left: String?, _ right: String?
    ) -> ComparisonResult {
        switch (left, right) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (let left?, let right?):
            return left.localizedStandardCompare(right)
        }
    }

    /// The selected contact as the card it becomes: the same Mac, told how
    /// many links it was found on and what the port it presents is called.
    private static func folded(
        _ peer: RotorFSPhysicalPeer, links: [RotorFSPeerLink], linkCount: Int,
        standaloneLinkCount: Int, folderLinkCount: Int, portLabel: String?
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: peer.discoveryID, displayName: peer.displayName,
            hostName: peer.hostName, address: peer.address,
            identityFingerprint: peer.identityFingerprint,
            controlPort: peer.controlPort,
            protocolVersion: peer.protocolVersion,
            linkLayerAddress: peer.linkLayerAddress,
            bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
            mappingState: peer.mappingState,
            disabledReason: peer.disabledReason,
            hardwareModel: peer.hardwareModel,
            linkCount: linkCount, standaloneLinkCount: standaloneLinkCount,
            portLabel: portLabel, folderLinkCount: folderLinkCount,
            links: links)
    }

    private static func physicalPeer(
        endpoint: RotorFSPeerServiceEndpoint, member: String?,
        rdmaDevice: String?, state: RotorFSPeerMappingState, reason: String?,
        linkLayerAddress: String? = nil
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: endpoint.discoveryID,
            displayName: endpoint.displayName,
            hostName: endpoint.hostName,
            address: endpoint.address,
            identityFingerprint: endpoint.identityFingerprint,
            controlPort: endpoint.port,
            protocolVersion: endpoint.protocolVersion,
            linkLayerAddress: linkLayerAddress,
            bridgeMember: member,
            rdmaDevice: rdmaDevice,
            mappingState: state,
            disabledReason: reason,
            hardwareModel: endpoint.hardwareModel)
    }

    private static func endpointOrder(
        _ left: RotorFSPeerServiceEndpoint,
        _ right: RotorFSPeerServiceEndpoint
    ) -> Bool {
        let leftIPv6 = left.address.contains(":")
        let rightIPv6 = right.address.contains(":")
        if leftIPv6 != rightIPv6 { return !leftIPv6 }
        if left.address != right.address {
            return left.address.localizedStandardCompare(right.address) ==
                .orderedAscending
        }
        // One address answered on two interfaces survives the dedup, and
        // an order that called those two equal would not be an order at
        // all: the index decides nothing but that, and it decides it the
        // same way every run.
        return left.interfaceIndex < right.interfaceIndex
    }

    private static func stateRank(_ state: RotorFSPeerMappingState) -> Int {
        switch state {
        case .ambiguous: return 0
        case .incompatibleVersion: return 1
        case .neighborUnavailable: return 2
        case .bridgeMemberUnavailable: return 3
        case .rdmaUnavailable: return 4
        case .ready: return 5
        }
    }

    private static func validAdvertisement(
        _ endpoint: RotorFSPeerServiceEndpoint
    ) -> Bool {
        let fingerprint = endpoint.identityFingerprint
        return endpoint.protocolVersion != 0 &&
            !endpoint.displayName.isEmpty &&
            endpoint.displayName.utf8.count <=
                RotorFSPeerControlConstants.maximumNameBytes &&
            !endpoint.hostName.isEmpty &&
            endpoint.hostName.utf8.count <=
                RotorFSPeerControlConstants.maximumHostBytes &&
            fingerprint.utf8.count == 64 &&
            fingerprint == fingerprint.lowercased() &&
            fingerprint.allSatisfy(\.isHexDigit) &&
            endpoint.linkLayerAddresses.count <=
                RotorFSPeerControlConstants.maximumAdvertisedLinkLayerAddresses &&
            endpoint.linkLayerAddresses.allSatisfy {
                RotorFSPeerLinkLayerAddress.canonical($0) == $0
            } &&
            numericAddress(endpoint.address)
    }

    private static func numericAddress(_ value: String) -> Bool {
        let address = canonicalAddress(value)
        var ipv4 = in_addr()
        if inet_pton(AF_INET, address, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, address, &ipv6) == 1
    }

    private static func canonicalAddress(_ value: String) -> String {
        String(value.split(separator: "%", maxSplits: 1).first ?? "")
            .lowercased()
    }

    private static func addressCacheMembers(
        in output: String
    ) -> [String: Set<String>] {
        let currentMembers = currentBridgeMembers(in: output)
        var result: [String: Set<String>] = [:]
        var inAddressCache = false
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "Address cache:" {
                inAddressCache = true
                continue
            }
            guard inAddressCache else { continue }
            let fields = text.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3,
                  let mac = canonicalMAC(String(fields[0])),
                  let member = fields.first(where: { validBridgeMember(String($0)) })
            else {
                if !text.hasPrefix("Address cache:") { inAddressCache = false }
                continue
            }
            let memberName = String(member)
            guard currentMembers.contains(memberName) else { continue }
            result[mac, default: []].insert(memberName)
        }
        return result
    }

    private static func currentBridgeMembers(in output: String) -> Set<String> {
        Set(output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.trimmingCharacters(in: .whitespaces)
                .split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0] == "member:" else { return nil }
            let member = String(fields[1])
            return validBridgeMember(member) ? member : nil
        })
    }

    private static func canonicalMAC(_ value: String) -> String? {
        RotorFSPeerLinkLayerAddress.canonical(value)
    }

    private static func validBridgeMember(_ value: String) -> Bool {
        guard value.hasPrefix("en"), value.count > 2 else { return false }
        return value.dropFirst(2).allSatisfy(\.isNumber)
    }

    private static func validRDMADevice(_ value: String) -> Bool {
        guard value.hasPrefix("rdma_en"), value.count > 7 else { return false }
        return value.dropFirst(7).allSatisfy(\.isNumber)
    }
}

enum RotorFSPeerReadOnlyCommand {
    private static let terminationGrace: DispatchTimeInterval = .milliseconds(250)
    private static let maximumOutputBytes = 1024 * 1024

    /// The command's output, or nil where it could not run, failed, or
    /// did not exit within `timeout`. Only tests pass a longer one.
    static func output(
        _ executable: String, _ arguments: [String],
        timeout: DispatchTimeInterval = .seconds(2)
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return nil
        }
        var outputTemplate = Array(
            (NSTemporaryDirectory() + "rotorfs-peer-state.XXXXXX").utf8CString)
        let descriptor = mkstemp(&outputTemplate)
        guard descriptor >= 0 else { return nil }
        let path = String(cString: outputTemplate)
        guard unlink(path) == 0 else {
            close(descriptor)
            return nil
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        let timedOut = exited.wait(timeout: .now() + timeout) != .success
        if timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + terminationGrace) != .success,
               process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        guard !timedOut, process.terminationReason == .exit,
              process.terminationStatus == 0 else { return nil }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_size <= maximumOutputBytes else { return nil }
        do { try output.seek(toOffset: 0) } catch { return nil }
        guard status.st_size > 0 else { return "" }
        let data: Data
        do {
            guard let value = try output.read(upToCount: maximumOutputBytes)
            else { return nil }
            data = value
        } catch {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}

struct RotorFSPeerDNSServiceRecord: Hashable, Sendable {
    let name: String
    let type: String
    let domain: String
    let interfaceIndex: UInt32
}

private final class RotorFSPeerBrowseContext: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Set<RotorFSPeerDNSServiceRecord>()
    private var errorStorage: Int32?

    func update(
        flags: UInt32, interfaceIndex: UInt32, error: Int32,
        name: String, type: String, domain: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard error == kDNSServiceErr_NoError else {
            errorStorage = error
            return
        }
        let record = RotorFSPeerDNSServiceRecord(
            name: name, type: type, domain: domain,
            interfaceIndex: interfaceIndex)
        if flags & UInt32(kDNSServiceFlagsAdd) != 0 {
            if storage.count < 32 { storage.insert(record) }
        } else {
            storage.remove(record)
        }
    }

    func snapshot() -> (records: [RotorFSPeerDNSServiceRecord], error: Int32?) {
        lock.lock()
        defer { lock.unlock() }
        return (Array(storage), errorStorage)
    }
}

struct RotorFSPeerResolvedService: Sendable {
    let hostName: String
    let port: UInt16
    let txt: Data
    let interfaceIndex: UInt32
}

private final class RotorFSPeerResolveContext: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: RotorFSPeerResolvedService?
    private var errorStorage: Int32?

    func set(_ result: RotorFSPeerResolvedService?, error: Int32?) {
        lock.lock()
        storage = result
        errorStorage = error
        lock.unlock()
    }

    func snapshot() -> (result: RotorFSPeerResolvedService?, error: Int32?) {
        lock.lock()
        defer { lock.unlock() }
        return (storage, errorStorage)
    }
}

final class RotorFSPeerAddressContext: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Set<String>()
    private var errorStorage: Int32?
    /// The latest answer said another follows it at once.
    private var moreComing = false

    func update(address: String?, flags: UInt32, error: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard errorStorage == nil else { return }
        guard error == kDNSServiceErr_NoError else {
            errorStorage = error
            return
        }
        moreComing = flags & UInt32(kDNSServiceFlagsMoreComing) != 0
        guard let address else { return }
        if flags & UInt32(kDNSServiceFlagsAdd) != 0 {
            if storage.contains(address) || storage.count < 8 {
                storage.insert(address)
            }
        } else {
            storage.remove(address)
        }
    }

    func snapshot() -> (addresses: [String], error: Int32?) {
        lock.lock()
        defer { lock.unlock() }
        return (storage.sorted(), errorStorage)
    }

    /// Whether the lookup holds the address a cable route is made of, a
    /// link-local IPv6 address with its interface, and the answers that
    /// came with it have all arrived.
    var holdsCableAddress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !moreComing && storage.contains {
            let address = $0.lowercased()
            return address.contains("%") && ["fe8", "fe9", "fea", "feb"].contains {
                address.hasPrefix($0)
            }
        }
    }
}

private func rotorFSPeerBrowseCallback(
    _ service: DNSServiceRef?, _ flags: UInt32, _ interfaceIndex: UInt32,
    _ error: Int32, _ name: UnsafePointer<CChar>?,
    _ type: UnsafePointer<CChar>?, _ domain: UnsafePointer<CChar>?,
    _ context: UnsafeMutableRawPointer?
) {
    _ = service
    guard let context, let name, let type, let domain else { return }
    Unmanaged<RotorFSPeerBrowseContext>.fromOpaque(context).takeUnretainedValue()
        .update(
            flags: flags, interfaceIndex: interfaceIndex, error: error,
            name: String(cString: name), type: String(cString: type),
            domain: String(cString: domain))
}

private func rotorFSPeerResolveCallback(
    _ service: DNSServiceRef?, _ flags: UInt32, _ interfaceIndex: UInt32,
    _ error: Int32, _ fullName: UnsafePointer<CChar>?,
    _ host: UnsafePointer<CChar>?, _ port: UInt16, _ txtLength: UInt16,
    _ txt: UnsafePointer<UInt8>?, _ context: UnsafeMutableRawPointer?
) {
    _ = service
    _ = flags
    _ = fullName
    guard let context else { return }
    let target = Unmanaged<RotorFSPeerResolveContext>
        .fromOpaque(context).takeUnretainedValue()
    guard error == kDNSServiceErr_NoError, let host else {
        target.set(nil, error: error)
        return
    }
    let txtData = txt.map { Data(bytes: $0, count: Int(txtLength)) } ?? Data()
    target.set(
        RotorFSPeerResolvedService(
            hostName: String(cString: host), port: UInt16(bigEndian: port),
            txt: txtData, interfaceIndex: interfaceIndex),
        error: nil)
}

private func rotorFSPeerAddressCallback(
    _ service: DNSServiceRef?, _ flags: UInt32, _ interfaceIndex: UInt32,
    _ error: Int32, _ host: UnsafePointer<CChar>?,
    _ address: UnsafePointer<sockaddr>?, _ ttl: UInt32,
    _ context: UnsafeMutableRawPointer?
) {
    _ = service
    _ = host
    _ = ttl
    guard let context else { return }
    let value = address.flatMap {
        RotorFSPeerDNSServiceBrowser.numericAddress(
            $0, interfaceIndex: interfaceIndex)
    }
    Unmanaged<RotorFSPeerAddressContext>.fromOpaque(context).takeUnretainedValue()
        .update(address: value, flags: flags, error: error)
}

enum RotorFSPeerDNSServiceBrowser {
    /// A browse that keeps nothing it finds, for macOS to ask for Local
    /// Network access while the person sets RotorFS up. Before a trust no
    /// listener runs on Ethernet or Wi-Fi, and before a cable goes in
    /// nothing touches Thunderbolt, so without it the first use of the
    /// local network, and the prompt, would come with the first cable, in
    /// the middle of pairing. It sends DNS-SD queries for `_rotorfs._tcp`
    /// on every interface and announces nothing. What it finds and how it
    /// fails, a denial included, are dropped: the pairing scan and the
    /// listeners report their own.
    static func askForLocalNetworkAccess(seconds: TimeInterval = 2) {
        let context = RotorFSPeerBrowseContext()
        var reference: DNSServiceRef?
        guard DNSServiceBrowse(
                &reference, 0, 0, RotorFSPeerControlConstants.serviceType,
                RotorFSPeerControlConstants.serviceDomain,
                rotorFSPeerBrowseCallback,
                Unmanaged.passUnretained(context).toOpaque()) ==
                    kDNSServiceErr_NoError,
              let reference else { return }
        defer { DNSServiceRefDeallocate(reference) }
        try? process(
            reference, deadline: Date().addingTimeInterval(seconds),
            complete: { context.snapshot().error != nil })
    }

    /// Whether macOS refuses this process the local network right now:
    /// a browse for `_rotorfs._tcp` on one interface that keeps nothing
    /// it finds. DNS-SD answers a refused browse at once, so a refusal
    /// costs one exchange with mDNSResponder; a browse that is allowed
    /// runs for `seconds`, the window in which the pairing scan's browse
    /// learns of a refusal too. There is no answer, nil, for an interface
    /// that has gone, which has index 0, and for a browse that fails any
    /// other way: neither says what macOS allows.
    static func localNetworkDenied(
        interfaceIndex: UInt32, seconds: TimeInterval = 0.5
    ) -> Bool? {
        guard interfaceIndex != 0 else { return nil }
        let denied = DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
        let context = RotorFSPeerBrowseContext()
        var reference: DNSServiceRef?
        let status = DNSServiceBrowse(
            &reference, 0, interfaceIndex,
            RotorFSPeerControlConstants.serviceType,
            RotorFSPeerControlConstants.serviceDomain,
            rotorFSPeerBrowseCallback,
            Unmanaged.passUnretained(context).toOpaque())
        guard status == kDNSServiceErr_NoError, let reference else {
            return status == denied ? true : nil
        }
        defer { DNSServiceRefDeallocate(reference) }
        do {
            try process(
                reference, deadline: Date().addingTimeInterval(seconds),
                complete: { context.snapshot().error != nil })
        } catch RotorFSPeerDiscoveryError.localNetworkDenied {
            return true
        } catch {
            return nil
        }
        guard let error = context.snapshot().error else { return false }
        return error == denied ? true : nil
    }

    static func browse(
        interfaceIndex: UInt32, serviceType: String,
        domain: String, timeoutSeconds: TimeInterval,
        identity: RotorFSPeerBrowseIdentity
    ) throws -> [RotorFSPeerServiceEndpoint] {
        let browseContext = RotorFSPeerBrowseContext()
        var browseReference: DNSServiceRef?
        let browseStatus = DNSServiceBrowse(
            &browseReference, 0, interfaceIndex, serviceType, domain,
            rotorFSPeerBrowseCallback,
            Unmanaged.passUnretained(browseContext).toOpaque())
        guard browseStatus == kDNSServiceErr_NoError,
              let browseReference else {
            throw RotorFSPeerDiscoveryError.browseFailure(browseStatus)
        }
        defer { DNSServiceRefDeallocate(browseReference) }

        let totalDeadline = Date().addingTimeInterval(timeoutSeconds)
        let browseWindow = min(0.5, max(0.1, timeoutSeconds * 0.4))
        let browseDeadline = min(totalDeadline, Date().addingTimeInterval(browseWindow))
        try process(
            browseReference, deadline: browseDeadline,
            complete: {
                let snapshot = browseContext.snapshot()
                return snapshot.error != nil
            })
        let browseSnapshot = browseContext.snapshot()
        if let error = browseSnapshot.error {
            throw RotorFSPeerDiscoveryError.browseFailure(error)
        }
        // A trusted Mac looked for on one port is looked for by its
        // address on that port's cable, and the lookup ends when it has
        // that. A lookup over every interface, or for pairing, waits its
        // whole share for the addresses other links may still add.
        var cableAddressSuffices = false
        if interfaceIndex != 0, case .trusted = identity {
            cableAddressSuffices = true
        }
        return try resolveRecords(
            browseSnapshot.records, requestedInterfaceIndex: interfaceIndex,
            identity: identity, totalDeadline: totalDeadline, now: Date.init,
            resolve: Self.resolve,
            lookupAddresses: { host, index, deadline in
                try addresses(
                    host: host, interfaceIndex: index, deadline: deadline,
                    cableAddressSuffices: cableAddressSuffices)
            })
    }

    static func resolveRecords(
        _ records: [RotorFSPeerDNSServiceRecord],
        requestedInterfaceIndex: UInt32,
        identity: RotorFSPeerBrowseIdentity, totalDeadline: Date,
        now: () -> Date,
        resolve: (RotorFSPeerDNSServiceRecord, Date) throws
            -> RotorFSPeerResolvedService?,
        lookupAddresses: (String, UInt32, Date) throws -> [String]
    ) throws -> [RotorFSPeerServiceEndpoint] {
        let records = records.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.interfaceIndex < $1.interfaceIndex
        }
        var endpoints = [RotorFSPeerServiceEndpoint]()
        for (offset, record) in records.enumerated() {
            let startedAt = now()
            guard startedAt < totalDeadline else { break }
            let remainingRecords = records.count - offset
            let fairInterval = totalDeadline.timeIntervalSince(startedAt) /
                Double(remainingRecords)
            let recordDeadline = min(
                totalDeadline,
                startedAt.addingTimeInterval(fairInterval))
            let resolveDeadline = min(
                recordDeadline,
                startedAt.addingTimeInterval(fairInterval / 2))
            let resolved: RotorFSPeerResolvedService
            do {
                guard let value = try resolve(record, resolveDeadline) else {
                    continue
                }
                resolved = value
            } catch RotorFSPeerDiscoveryError.localNetworkDenied {
                throw RotorFSPeerDiscoveryError.localNetworkDenied
            } catch {
                continue
            }
            guard let resolvedInterfaceIndex =
                    RotorFSPeerDiscovery.resolvedInterfaceIndex(
                        requested: requestedInterfaceIndex,
                        observed: resolved.interfaceIndex),
                  resolved.port == RotorFSPeerControlConstants.controlPort,
                  let advertisement = advertisement(
                    from: resolved.txt, fallbackName: record.name,
                    identity: identity),
                  now() < recordDeadline else { continue }
            let addresses: [String]
            do {
                addresses = try lookupAddresses(
                    resolved.hostName, resolvedInterfaceIndex, recordDeadline)
            } catch RotorFSPeerDiscoveryError.localNetworkDenied {
                throw RotorFSPeerDiscoveryError.localNetworkDenied
            } catch {
                continue
            }
            for address in addresses where endpoints.count < 64 {
                endpoints.append(RotorFSPeerServiceEndpoint(
                    discoveryID: advertisement.discoveryID,
                    displayName: advertisement.displayName,
                    serviceName: record.name,
                    hostName: resolved.hostName,
                    address: address,
                    identityFingerprint: advertisement.fingerprint,
                    port: resolved.port,
                    protocolVersion: advertisement.version,
                    interfaceIndex: resolvedInterfaceIndex,
                    linkLayerAddresses: advertisement.linkLayerAddresses,
                    hardwareModel: advertisement.hardwareModel))
            }
        }
        return endpoints
    }

    private static func resolve(
        _ record: RotorFSPeerDNSServiceRecord, deadline: Date
    ) throws -> RotorFSPeerResolvedService? {
        let context = RotorFSPeerResolveContext()
        var reference: DNSServiceRef?
        let status = DNSServiceResolve(
            &reference, 0, record.interfaceIndex,
            record.name, record.type, record.domain,
            rotorFSPeerResolveCallback,
            Unmanaged.passUnretained(context).toOpaque())
        guard status == kDNSServiceErr_NoError, let reference else {
            try throwOnPolicyDenial(status)
            return nil
        }
        defer { DNSServiceRefDeallocate(reference) }
        try process(reference, deadline: deadline) {
            let snapshot = context.snapshot()
            return snapshot.result != nil || snapshot.error != nil
        }
        let snapshot = context.snapshot()
        if let error = snapshot.error, error != kDNSServiceErr_NoError {
            try throwOnPolicyDenial(error)
            return nil
        }
        return snapshot.result
    }

    private static func throwOnPolicyDenial(
        _ code: DNSServiceErrorType
    ) throws {
        if code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            throw RotorFSPeerDiscoveryError.localNetworkDenied
        }
    }

    private static func addresses(
        host: String, interfaceIndex: UInt32, deadline: Date,
        cableAddressSuffices: Bool
    ) throws -> [String] {
        let context = RotorFSPeerAddressContext()
        var reference: DNSServiceRef?
        let protocols = UInt32(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6)
        let status = DNSServiceGetAddrInfo(
            &reference, 0, interfaceIndex, protocols, host,
            rotorFSPeerAddressCallback,
            Unmanaged.passUnretained(context).toOpaque())
        guard status == kDNSServiceErr_NoError, let reference else {
            try throwOnPolicyDenial(status)
            return []
        }
        defer { DNSServiceRefDeallocate(reference) }
        try process(reference, deadline: deadline) {
            context.snapshot().error != nil ||
                (cableAddressSuffices && context.holdsCableAddress)
        }
        let snapshot = context.snapshot()
        if let error = snapshot.error {
            try throwOnPolicyDenial(error)
            return []
        }
        return snapshot.addresses
    }

    private static func process(
        _ reference: DNSServiceRef, deadline: Date,
        complete: () -> Bool
    ) throws {
        let socket = DNSServiceRefSockFD(reference)
        guard socket >= 0 else {
            throw RotorFSPeerDiscoveryError.browseFailed(
                Int32(kDNSServiceErr_BadReference))
        }
        while !complete() {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(remaining * 1_000, 100))
            let pollResult = Darwin.poll(&descriptor, 1, max(milliseconds, 1))
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw RotorFSPeerDiscoveryError.browseFailed(
                    Int32(kDNSServiceErr_Unknown))
            }
            guard pollResult > 0 else { continue }
            let status = DNSServiceProcessResult(reference)
            guard status == kDNSServiceErr_NoError else {
                throw RotorFSPeerDiscoveryError.browseFailure(status)
            }
        }
    }

    private struct Advertisement {
        let version: UInt16
        let discoveryID: UUID
        let displayName: String
        let fingerprint: String
        let linkLayerAddresses: [String]
        let hardwareModel: String?
    }

    /// A record as the browse's identity reads it. A pairing browse takes
    /// the identity a Thunderbolt record names in `id` and `fp`. A trusted
    /// browse takes only a record whose contact tag that fingerprint made,
    /// and gives it that fingerprint and the discovery ID it derives; a
    /// record that also names a different fingerprint is no record of that
    /// Mac. Either way a malformed key refuses the whole record.
    private static func advertisement(
        from data: Data, fallbackName: String,
        identity: RotorFSPeerBrowseIdentity
    ) -> Advertisement? {
        var fields: [String: String] = [:]
        var offset = 0
        while offset < data.count, fields.count < 16 {
            let length = Int(data[offset])
            offset += 1
            guard length > 0, offset + length <= data.count else { return nil }
            let entry = data[offset..<(offset + length)]
            offset += length
            guard let text = String(data: entry, encoding: .utf8),
                  let separator = text.firstIndex(of: "=") else { return nil }
            let key = String(text[..<separator]).lowercased()
            let value = String(text[text.index(after: separator)...])
            guard !key.isEmpty, fields.updateValue(value, forKey: key) == nil else {
                return nil
            }
        }
        guard offset == data.count, fields.count <= 16,
              let version = fields["v"].flatMap(UInt16.init), version != 0
        else { return nil }
        let namedID = fields["id"]
        let namedFingerprint = fields["fp"]
        let contact = RotorFSPeerContactTag(
            nonce: fields["n"] ?? "", tag: fields["t"] ?? "")
        guard namedID.map({ UUID(uuidString: $0) != nil }) ?? true,
              namedFingerprint.map(
                RotorFSPeerControlCodec.isCanonicalFingerprint) ?? true,
              contact != nil || (fields["n"] == nil && fields["t"] == nil)
        else { return nil }
        let id: UUID
        let fingerprint: String
        switch identity {
        case .pairing:
            guard let namedID = namedID.flatMap(UUID.init(uuidString:)),
                  let namedFingerprint else { return nil }
            id = namedID
            fingerprint = namedFingerprint
        case .trusted(let trusted):
            guard let contact, contact.identifies(fingerprint: trusted),
                  namedFingerprint.map({ $0 == trusted }) ?? true,
                  let derived = RotorFSPeerControlConstants.discoveryID(
                    fingerprint: trusted) else { return nil }
            id = derived
            fingerprint = trusted
        }
        let name = fields["name"] ?? fallbackName
        let linkLayerAddresses = fields["ll"].map { value in
            value.split(separator: ",", omittingEmptySubsequences: false)
                .map(String.init)
        } ?? []
        let canonicalLinkLayerAddresses = linkLayerAddresses.compactMap(
            RotorFSPeerLinkLayerAddress.canonical)
        let hardwareModel = fields["model"]
        guard name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty,
              name.utf8.count <= RotorFSPeerControlConstants.maximumNameBytes,
              hardwareModel.map(
                RotorFSPeerControlCodec.isBoundedHardwareModel) ?? true,
              linkLayerAddresses.count <=
                RotorFSPeerControlConstants.maximumAdvertisedLinkLayerAddresses,
              canonicalLinkLayerAddresses.count == linkLayerAddresses.count,
              Set(canonicalLinkLayerAddresses).count ==
                canonicalLinkLayerAddresses.count else {
            return nil
        }
        return Advertisement(
            version: version, discoveryID: id,
            displayName: name, fingerprint: fingerprint,
            linkLayerAddresses: canonicalLinkLayerAddresses.sorted(),
            hardwareModel: hardwareModel)
    }

    static func numericAddress(
        _ address: UnsafePointer<sockaddr>, interfaceIndex: UInt32
    ) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length: socklen_t
        switch Int32(address.pointee.sa_family) {
        case AF_INET: length = socklen_t(MemoryLayout<sockaddr_in>.size)
        case AF_INET6: length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        default: return nil
        }
        guard getnameinfo(
            address, length, &host, socklen_t(host.count),
            nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        var result = String(cString: host)
        if address.pointee.sa_family == UInt8(AF_INET6),
           !result.contains("%"),
           let interfaceName = interfaceName(interfaceIndex) {
            let raw = result.lowercased()
            if raw.hasPrefix("fe8") || raw.hasPrefix("fe9") ||
               raw.hasPrefix("fea") || raw.hasPrefix("feb") {
                result += "%\(interfaceName)"
            }
        }
        return result
    }

    private static func interfaceName(_ index: UInt32) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &name) != nil else { return nil }
        return String(cString: name)
    }
}
