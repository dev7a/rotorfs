import Foundation
import Security

/// A trusted route's transport. It is cancellable as every raced route is:
/// a walk that raced several of them ends the losers through the same
/// cancellation a session's route probes carry.
protocol RotorFSPeerControlTransport: TLCancellableRouteConnection {
    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data?
    func write(_ data: Data, timeoutSeconds: Int?) throws
    /// The local link this transport was measured to run over, or
    /// `.unknown` for one that cannot say.
    var linkClass: RotorFSLinkClass { get }
}

extension RotorFSPeerControlTransport {
    var linkClass: RotorFSLinkClass { .unknown }
}

extension TLPinnedTLSConnection: RotorFSPeerControlTransport {}

enum RotorFSPeerControlTrustedRouteSource: Equatable, Sendable {
    case directRDMA
    case bonjour
    case storedHint
}

struct RotorFSPeerControlTrustedRouteCandidate: Equatable, Sendable {
    let host: String
    let port: UInt16
    let source: RotorFSPeerControlTrustedRouteSource
    let rdmaDevice: String?
    let trustID: UUID
    let expectedFingerprint: String
    /// The local link this candidate is expected to run over: the cable
    /// wherever an RDMA device names it, otherwise what discovery or the
    /// stored hint knows.
    let linkClass: RotorFSLinkClass
    /// The interface the connection must leave by, which a walk held to
    /// the cable names for every candidate it dials. Nil where the host
    /// alone decides: a scoped link-local address binds its own scope.
    var requiredInterface: String? = nil

    /// This candidate as the connection to it proved it: the link the
    /// transport was measured to run over replaces the one the hint
    /// expected, since a stored host name is reached by whichever link
    /// this Mac has when it is looked up, and a hint that kept naming
    /// Ethernet for a route that had moved to Wi-Fi would go on being
    /// recorded as Ethernet by every contact over it. A direct route keeps
    /// the cable, which its RDMA device names by construction, and a
    /// measurement that named nothing changes nothing.
    func proved(over measured: RotorFSLinkClass) -> Self {
        guard source != .directRDMA, measured != .unknown else { return self }
        return Self(
            host: host, port: port, source: source, rdmaDevice: rdmaDevice,
            trustID: trustID, expectedFingerprint: expectedFingerprint,
            linkClass: measured, requiredInterface: requiredInterface)
    }
}

typealias RotorFSPeerControlTrustedCandidateDiscovery =
    () throws -> [RotorFSPeerServiceEndpoint]

/// The links a walk to a trusted Mac may take. `cable` keeps it to the
/// Thunderbolt links: every candidate it dials names the Thunderbolt
/// Bridge or a Thunderbolt port as the interface its connection must leave
/// by, so no attempt goes out over Ethernet or Wi-Fi however the routing
/// table would send its address. It dials no host name. Its discovery
/// browses the cable alone, so the walk sends nothing on those networks.
enum RotorFSPeerControlRouteReach: Equatable, Sendable {
    case anyLink
    case cable
}

private struct RotorFSPeerControlTrustedRouteState {
    private let trustID: UUID
    private let expectedFingerprint: String
    private let reach: RotorFSPeerControlRouteReach
    private let discovery: RotorFSPeerControlTrustedCandidateDiscovery
    private let stored: [RotorFSPeerControlTrustedRouteCandidate]
    private var direct: [RotorFSPeerControlTrustedRouteCandidate]
    private var bonjour = [RotorFSPeerControlTrustedRouteCandidate]()
    private var stage = 0
    private var directIndex = 0
    private var bonjourIndex = 0
    private var storedIndex = 0
    private var didDiscover = false
    private var seen = Set<String>()
    private var seenHostPorts = Set<String>()
    /// Candidates a race started and then ended without proving them.
    /// They are handed back in their own order and come out again before
    /// the walk goes on, so racing inside one request costs a later one
    /// nothing.
    private var unproved = [RotorFSPeerControlTrustedRouteCandidate]()
    private(set) var discoveryDenied = false

    init(
        trustedPeer: RotorFSTrustedPeer,
        livePorts: Set<String>?,
        reach: RotorFSPeerControlRouteReach,
        discovery: @escaping RotorFSPeerControlTrustedCandidateDiscovery
    ) {
        trustID = trustedPeer.id
        expectedFingerprint = trustedPeer.fingerprint
        self.reach = reach
        self.discovery = discovery
        let hints = Self.ordered(trustedPeer.routeHints)
        direct = hints.compactMap { hint in
            guard hint.controlPort == RotorFSPeerControlConstants.controlPort,
                  hint.rdmaDevice != nil,
                  let address = hint.directAddress,
                  Self.isOnLivePort(
                    address, rdmaDevice: hint.rdmaDevice, livePorts: livePorts)
            else { return nil }
            let cable = Self.cableInterface(
                address, rdmaDevice: hint.rdmaDevice)
            guard reach == .anyLink || cable != nil else { return nil }
            return Self.candidate(
                host: address, source: .directRDMA,
                rdmaDevice: hint.rdmaDevice,
                trustID: trustedPeer.id,
                fingerprint: trustedPeer.fingerprint,
                linkClass: .thunderbolt,
                requiredInterface: reach == .cable ? cable : nil)
        }
        stored = hints.flatMap { hint -> [
            RotorFSPeerControlTrustedRouteCandidate
        ] in
            guard hint.controlPort == RotorFSPeerControlConstants.controlPort else {
                return []
            }
            var hosts = [String]()
            if let address = hint.directAddress { hosts.append(address) }
            hosts.append(hint.host)
            return hosts.filter {
                Self.isOnLivePort(
                    $0, rdmaDevice: hint.rdmaDevice, livePorts: livePorts)
            }.compactMap { host in
                let device = host == hint.directAddress
                    ? hint.rdmaDevice : nil
                let cable = device == nil ? nil :
                    Self.cableInterface(host, rdmaDevice: device)
                guard reach == .anyLink || cable != nil else { return nil }
                // A stored route reached over its RDMA device is the cable
                // by construction. The link a hint recorded is the link to
                // the address it authenticated over, so a hint that holds
                // a cable says nothing about the link its host name
                // resolves over: that row claims none.
                let link: RotorFSLinkClass
                if device != nil {
                    link = .thunderbolt
                } else if hint.rdmaDevice == nil {
                    link = hint.linkClass
                } else {
                    link = .unknown
                }
                return Self.candidate(
                    host: host, source: .storedHint,
                    rdmaDevice: device,
                    trustID: trustedPeer.id,
                    fingerprint: trustedPeer.fingerprint,
                    linkClass: link,
                    requiredInterface: reach == .cable ? cable : nil)
            }
        }
    }

    /// Whether the next candidate would have to be discovered first: the
    /// saved direct routes are spent, nothing has been handed back, and
    /// the browse has not run. Discovery is synchronous and takes
    /// seconds, so a race asks this before it walks on — a browse cannot
    /// be interrupted by a route answering, and the walk would be blind
    /// to the board for the whole of it.
    var nextNeedsDiscovery: Bool {
        guard unproved.isEmpty, !didDiscover else { return false }
        switch stage {
        case 0: return directIndex >= direct.count
        case 1: return true
        default: return false
        }
    }

    mutating func next() -> RotorFSPeerControlTrustedRouteCandidate? {
        if !unproved.isEmpty { return unproved.removeFirst() }
        while true {
            let candidate: RotorFSPeerControlTrustedRouteCandidate?
            switch stage {
            case 0:
                if directIndex < direct.count {
                    candidate = direct[directIndex]
                    directIndex += 1
                } else {
                    stage = 1
                    continue
                }
            case 1:
                if !didDiscover {
                    didDiscover = true
                    let discovered: [RotorFSPeerServiceEndpoint]
                    do {
                        discovered = try discovery()
                    } catch RotorFSPeerDiscoveryError.localNetworkDenied {
                        discoveryDenied = true
                        discovered = []
                    } catch {
                        discovered = []
                    }
                    bonjour = Self.bonjourCandidates(
                        discovered, trustID: trustID,
                        expectedFingerprint: expectedFingerprint
                    ).filter {
                        // Cable discovery names the interface each record
                        // was found on.
                        reach == .anyLink ||
                            ($0.linkClass == .thunderbolt &&
                                $0.requiredInterface != nil)
                    }
                }
                if bonjourIndex < bonjour.count {
                    candidate = bonjour[bonjourIndex]
                    bonjourIndex += 1
                } else {
                    stage = 2
                    continue
                }
            case 2:
                if storedIndex < stored.count {
                    candidate = stored[storedIndex]
                    storedIndex += 1
                } else {
                    stage = 3
                    continue
                }
            default:
                return nil
            }
            guard let candidate else { continue }
            let hostPort = Self.hostPortKey(candidate)
            if candidate.rdmaDevice == nil,
               seenHostPorts.contains(hostPort) {
                continue
            }
            guard seen.insert(Self.endpointKey(candidate)).inserted else {
                continue
            }
            seenHostPorts.insert(hostPort)
            return candidate
        }
    }

    /// Takes back the candidates a race started but nothing proved: the
    /// losers it cancelled, and anything still in flight when the winner
    /// was taken. A candidate that answered with its own failure is
    /// proved and never comes back, exactly as a serial walk left it
    /// behind.
    mutating func giveBack(
        _ candidates: [RotorFSPeerControlTrustedRouteCandidate]
    ) {
        guard !candidates.isEmpty else { return }
        unproved.insert(contentsOf: candidates, at: 0)
    }

    private static func ordered(
        _ hints: [RotorFSPeerRouteHint]
    ) -> [RotorFSPeerRouteHint] {
        hints.sorted {
            // The link comes before recency: a newer Wi-Fi hint does not
            // move ahead of a wired one.
            if $0.linkClass.rank != $1.linkClass.rank {
                return $0.linkClass.rank < $1.linkClass.rank
            }
            if $0.authenticatedAt != $1.authenticatedAt {
                return $0.authenticatedAt > $1.authenticatedAt
            }
            if $0.host != $1.host { return $0.host < $1.host }
            if $0.directAddress != $1.directAddress {
                return ($0.directAddress ?? "") < ($1.directAddress ?? "")
            }
            if $0.controlPort != $1.controlPort {
                return $0.controlPort < $1.controlPort
            }
            return ($0.rdmaDevice ?? "") < ($1.rdmaDevice ?? "")
        }
    }

    /// Whether this Mac may dial that host at all. A scoped link-local
    /// address names one local port, and a saved route on a port whose
    /// cable has moved cannot answer: trying it spends a connect timeout
    /// before the port the cable is now in is reached. A scope is
    /// therefore admitted only while it names a live port.
    ///
    /// The rule reaches exactly the scopes this Mac has evidence about.
    /// The hint's own RDMA device names the port its direct address is
    /// scoped to, which is how a scope is known to be a cable's at all,
    /// and `livePorts` says whether that cable is in. A scope the hint's
    /// device does not name — a bridge address, a Wi-Fi link-local — is
    /// no cable's, and the Thunderbolt reading is no evidence about it;
    /// an unscoped host names no port at all. Both keep the rules they
    /// already had, and so does every host when `livePorts` is nil, which
    /// is a reading that did not happen rather than a Mac holding no
    /// cable.
    private static func isOnLivePort(
        _ host: String, rdmaDevice: String?, livePorts: Set<String>?
    ) -> Bool {
        guard let livePorts,
              let separator = host.lastIndex(of: "%") else { return true }
        let scope = String(host[host.index(after: separator)...])
        guard rdmaDevice == "rdma_" + scope else { return true }
        return livePorts.contains(scope)
    }

    /// The interface a walk held to the cable requires a saved route's
    /// connection to leave by: the scope of a link-local address on the
    /// Thunderbolt Bridge or on the port its RDMA device names, and the
    /// Thunderbolt Bridge for an IPv4 or unscoped IPv6 address, where a
    /// route with an RDMA device and such an address was paired, since a
    /// standalone port's address is link-local. A route on the bridge
    /// whose address the bridge doesn't hold then fails there rather
    /// than leaving over Ethernet or Wi-Fi. Nil for a host name or another
    /// scope, which that walk does not dial.
    private static func cableInterface(
        _ host: String, rdmaDevice: String?
    ) -> String? {
        let bridge = RotorFSPeerControlConstants.bridgeInterface
        guard let separator = host.lastIndex(of: "%") else {
            var ipv4 = in_addr()
            var ipv6 = in6_addr()
            return inet_pton(AF_INET, host, &ipv4) == 1 ||
                inet_pton(AF_INET6, host, &ipv6) == 1 ? bridge : nil
        }
        let scope = String(host[host.index(after: separator)...])
        guard RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                host, interfaceName: scope) != nil,
              scope == bridge || rdmaDevice == "rdma_" + scope else {
            return nil
        }
        return scope
    }

    private static func bonjourCandidates(
        _ endpoints: [RotorFSPeerServiceEndpoint], trustID: UUID,
        expectedFingerprint: String
    ) -> [RotorFSPeerControlTrustedRouteCandidate] {
        endpoints.filter {
            $0.interfaceIndex != 0 &&
                $0.port == RotorFSPeerControlConstants.controlPort &&
                $0.protocolVersion == RotorFSPeerControlConstants.version &&
                $0.identityFingerprint == expectedFingerprint
        }.sorted {
            // The link decides first; an interface index is arbitrary and
            // does not survive a reboot, so it decides nothing here.
            if $0.linkClass.rank != $1.linkClass.rank {
                return $0.linkClass.rank < $1.linkClass.rank
            }
            let leftAddress = $0.address.lowercased()
            let rightAddress = $1.address.lowercased()
            if leftAddress != rightAddress { return leftAddress < rightAddress }
            let leftHost = $0.hostName.lowercased()
            let rightHost = $1.hostName.lowercased()
            if leftHost != rightHost { return leftHost < rightHost }
            return $0.discoveryID.uuidString < $1.discoveryID.uuidString
        }.map {
            candidate(
                host: $0.address, source: .bonjour, trustID: trustID,
                fingerprint: expectedFingerprint, linkClass: $0.linkClass,
                requiredInterface: $0.requiredInterface)
        }
    }

    private static func candidate(
        host: String, source: RotorFSPeerControlTrustedRouteSource,
        rdmaDevice: String? = nil,
        trustID: UUID, fingerprint: String,
        linkClass: RotorFSLinkClass, requiredInterface: String? = nil
    ) -> RotorFSPeerControlTrustedRouteCandidate {
        RotorFSPeerControlTrustedRouteCandidate(
            host: host, port: RotorFSPeerControlConstants.controlPort,
            source: source, rdmaDevice: rdmaDevice, trustID: trustID,
            expectedFingerprint: fingerprint, linkClass: linkClass,
            requiredInterface: requiredInterface)
    }

    private static func endpointKey(
        _ candidate: RotorFSPeerControlTrustedRouteCandidate
    ) -> String {
        var host = candidate.host.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        return "\(host)|\(candidate.port)|\(candidate.rdmaDevice ?? "")"
    }

    private static func hostPortKey(
        _ candidate: RotorFSPeerControlTrustedRouteCandidate
    ) -> String {
        var host = candidate.host.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        return "\(host)|\(candidate.port)"
    }
}

protocol RotorFSPeerPhysicalProofProviding: Sendable {
    func prove(
        _ descriptor: RotorFSPeerPhysicalProofDescriptor,
        reference: RotorFSPeerControlTransactionReference,
        address: String, rdmaDevice: String,
        expectedPeerFingerprint: String
    ) throws -> RotorFSPeerPhysicalProofReceipt
}

struct RotorFSPeerPhysicalProofUnavailableProvider:
    RotorFSPeerPhysicalProofProviding
{
    func prove(
        _ descriptor: RotorFSPeerPhysicalProofDescriptor,
        reference: RotorFSPeerControlTransactionReference,
        address: String, rdmaDevice: String,
        expectedPeerFingerprint: String
    ) throws -> RotorFSPeerPhysicalProofReceipt {
        _ = descriptor
        _ = reference
        _ = address
        _ = rdmaDevice
        _ = expectedPeerFingerprint
        throw RotorFSPeerPhysicalProofError.providerUnavailable
    }
}

enum RotorFSPeerPhysicalProofError: LocalizedError, Equatable {
    case providerUnavailable
    case invalidReceipt(String)
    /// The helper never ran: this Mac could not start or validate it.
    /// Separate from `helperFailure`, which is a helper that ran and
    /// reported why it failed, because the cable between the Macs has
    /// nothing to do with this one. Keeping them apart stops a helper that
    /// never ran from being answered with the sentence about the cable,
    /// and one that ran from being answered with a restart.
    case helperUnavailable(String)
    case helperFailure(String)
    case coordinatorUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .providerUnavailable:
            return "RotorFS couldn’t finish the Thunderbolt check with the other Mac."
        case .invalidReceipt(let detail):
            return "The Thunderbolt check with the other Mac returned an unexpected result: \(detail)"
        case .helperUnavailable(let detail):
            return "RotorFS couldn’t start the Thunderbolt check: \(detail)"
        case .helperFailure(let detail):
            return "The Thunderbolt check with the other Mac failed: \(detail)"
        case .coordinatorUnavailable(let detail):
            return "The Thunderbolt check with the other Mac didn’t finish: \(detail)"
        }
    }
}

enum RotorFSPeerControlClientError: LocalizedError, Equatable {
    case disabledPeer(String)
    case remote(RotorFSPeerControlFailure)
    case unexpectedEnd
    case unexpectedResponse(String)

    /// The one disabled peer that is about the other Mac rather than this
    /// Mac's link: it answers another peer-control version.
    static let otherVersion = Self.disabledPeer(
        "the other Mac runs a different version of RotorFS")

    var errorDescription: String? {
        switch self {
        case .disabledPeer(let reason):
            return "The discovered peer is disabled: \(reason)"
        case .remote(let failure):
            return "The remote peer rejected the request: \(failure.message)"
        case .unexpectedEnd:
            return "The authenticated peer ended the control connection early."
        case .unexpectedResponse(let detail):
            return "The authenticated peer returned an invalid response: \(detail)"
        }
    }
}

final class RotorFSPeerControlClient {
    /// Opens one trusted route. The candidates of one walk are raced, so
    /// this runs on a thread of its own for each of them, and the stop it
    /// is handed is that candidate's own end rather than the session's.
    typealias TrustedTransportFactory = @Sendable (
        RotorFSPeerControlTrustedRouteCandidate, Int, @Sendable () -> Bool
    ) throws -> RotorFSPeerControlTransport

    /// A trusted route that answered, with the transport it answered
    /// over. One raced candidate settles this, and the walk adopts the
    /// winner's.
    private typealias Connected = (
        transport: RotorFSPeerControlTransport,
        candidate: RotorFSPeerControlTrustedRouteCandidate
    )

    private var transport: RotorFSPeerControlTransport
    private let timeoutSeconds: Int
    private let requestLock = NSLock()
    private let expectedTrustID: UUID?
    private var trustedRoutes: RotorFSPeerControlTrustedRouteState?
    private let trustedTransportFactory: TrustedTransportFactory?
    private let racePolicy: TLConnectionTransportRacePolicy
    private let stopRequested: @Sendable () -> Bool
    private(set) var connectedTrustedRoute:
        RotorFSPeerControlTrustedRouteCandidate?

    init(
        peer: RotorFSPhysicalPeer, identity: SecIdentity,
        timeoutSeconds: Int = 5,
        stopRequested: @escaping @Sendable () -> Bool = { false }
    ) throws {
        guard peer.isEnabled else {
            throw RotorFSPeerControlClientError.disabledPeer(
                peer.disabledReason ?? "the direct-link mapping is unavailable")
        }
        guard peer.controlPort == RotorFSPeerControlConstants.controlPort else {
            throw RotorFSPeerControlClientError.disabledPeer(
                "the service is not on port 19819")
        }
        let fingerprint = try TLSPKIFingerprint(peer.identityFingerprint)
        transport = try TLPinnedTLSConnection(
            host: peer.address, port: peer.controlPort, identity: identity,
            expectedPeer: fingerprint, timeoutSeconds: timeoutSeconds,
            keepalive: .cable, stopRequested: stopRequested)
        self.timeoutSeconds = max(1, min(timeoutSeconds, 30))
        expectedTrustID = nil
        trustedRoutes = nil
        trustedTransportFactory = nil
        racePolicy = .standard
        self.stopRequested = stopRequested
        connectedTrustedRoute = nil
    }

    convenience init(
        trustedPeer: RotorFSTrustedPeer, identity: SecIdentity,
        requireActive: Bool = true,
        reach: RotorFSPeerControlRouteReach = .anyLink,
        timeoutSeconds: Int = 5,
        stopRequested: @escaping @Sendable () -> Bool = { false },
        livePorts: @escaping @Sendable () -> Set<String>? = {
            RotorFSThunderboltInterfaces.livePortNames()
        }
    ) throws {
        let fingerprint = try TLSPKIFingerprint(trustedPeer.fingerprint)
        // One Keychain identity for every racer of one walk: it is an
        // immutable Core Foundation object each of them only retains into
        // its own TLS options.
        let identity = TLSharedRouteIdentity(identity)
        let trustID = trustedPeer.id
        try self.init(
            trustedPeer: trustedPeer, requireActive: requireActive,
            reach: reach,
            timeoutSeconds: timeoutSeconds, stopRequested: stopRequested,
            livePorts: livePorts,
            candidateDiscovery: {
                switch reach {
                case .anyLink:
                    return try RotorFSPeerDiscovery().trustedCandidates(
                        fingerprint: fingerprint.rawValue)
                case .cable:
                    return try RotorFSPeerDiscovery().cableTrustedCandidates(
                        fingerprint: fingerprint.rawValue)
                }
            },
            transportFactory: { candidate, boundedTimeout, stopped in
                guard candidate.trustID == trustID,
                      candidate.expectedFingerprint == fingerprint.rawValue else {
                    throw RotorFSPeerControlClientError.unexpectedResponse(
                        "the trusted route authority changed")
                }
                // The cable's own bound for a direct route; every other
                // route takes the bound of the link it is expected to run
                // over, so a pulled Ethernet cable is noticed in five
                // seconds where Wi-Fi is given eleven.
                return try TLPinnedTLSConnection(
                    host: candidate.host, port: candidate.port,
                    identity: identity.secIdentity, expectedPeer: fingerprint,
                    timeoutSeconds: boundedTimeout,
                    keepalive: candidate.source == .directRDMA
                        ? .cable
                        : .authenticatedTCP(over: candidate.linkClass),
                    requiredInterfaceName: candidate.requiredInterface,
                    stopRequested: stopped)
            })
    }

    init(
        trustedPeer: RotorFSTrustedPeer, requireActive: Bool = true,
        reach: RotorFSPeerControlRouteReach = .anyLink,
        timeoutSeconds: Int = 5,
        racePolicy: TLConnectionTransportRacePolicy = .standard,
        stopRequested: @escaping @Sendable () -> Bool = { false },
        livePorts: @escaping @Sendable () -> Set<String>? = {
            RotorFSThunderboltInterfaces.livePortNames()
        },
        candidateDiscovery: @escaping
            RotorFSPeerControlTrustedCandidateDiscovery,
        transportFactory: @escaping TrustedTransportFactory
    ) throws {
        if requireActive, trustedPeer.state != .active {
            throw RotorFSPeerControlClientError.disabledPeer(
                "peer trust is not active")
        }
        _ = try TLSPKIFingerprint(trustedPeer.fingerprint)
        let boundedTimeout = max(1, min(timeoutSeconds, 30))
        // The ports are read once for the whole walk. A walk that read
        // them again between candidates would answer for one route on a
        // board it no longer holds for the next.
        var routes = RotorFSPeerControlTrustedRouteState(
            trustedPeer: trustedPeer, livePorts: livePorts(), reach: reach,
            discovery: candidateDiscovery)
        let connected = try Self.connectNext(
            routes: &routes, factory: transportFactory,
            timeoutSeconds: boundedTimeout, policy: racePolicy,
            stopRequested: stopRequested)
        transport = connected.transport
        self.timeoutSeconds = boundedTimeout
        expectedTrustID = trustedPeer.id
        trustedRoutes = routes
        trustedTransportFactory = transportFactory
        self.racePolicy = racePolicy
        self.stopRequested = stopRequested
        connectedTrustedRoute = connected.candidate.proved(
            over: connected.transport.linkClass)
    }

    init(
        endpoint: RotorFSPeerServiceEndpoint,
        expectedFingerprint: String, identity: SecIdentity,
        timeoutSeconds: Int = 5,
        stopRequested: @escaping @Sendable () -> Bool = { false }
    ) throws {
        guard endpoint.port == RotorFSPeerControlConstants.controlPort,
              endpoint.protocolVersion == RotorFSPeerControlConstants.version else {
            throw RotorFSPeerControlClientError.otherVersion
        }
        let fingerprint = try TLSPKIFingerprint(expectedFingerprint)
        let boundedTimeout = max(1, min(timeoutSeconds, 30))
        // A discovered endpoint carries the link its record arrived over,
        // classified by the same rule a route hint is, so this dial takes
        // the bound of that link like every other: wired Ethernet is held
        // to five seconds, and a network the browse could not name keeps
        // the eleven a wireless one needs.
        transport = try TLPinnedTLSConnection(
            host: endpoint.address, port: endpoint.port, identity: identity,
            expectedPeer: fingerprint, timeoutSeconds: boundedTimeout,
            keepalive: .authenticatedTCP(over: endpoint.linkClass),
            stopRequested: stopRequested)
        self.timeoutSeconds = boundedTimeout
        expectedTrustID = nil
        trustedRoutes = nil
        trustedTransportFactory = nil
        racePolicy = .standard
        self.stopRequested = stopRequested
        connectedTrustedRoute = nil
    }

    init(
        transport: RotorFSPeerControlTransport,
        timeoutSeconds: Int = 5
    ) {
        self.transport = transport
        self.timeoutSeconds = max(1, min(timeoutSeconds, 30))
        expectedTrustID = nil
        trustedRoutes = nil
        trustedTransportFactory = nil
        racePolicy = .standard
        stopRequested = { false }
        connectedTrustedRoute = nil
    }

    deinit { transport.cancel() }

    func cancel() { transport.cancel() }

    func describe() throws -> RotorFSPeerControlDescription {
        let response = try request(.describeRequest)
        guard case .describeResponse(let description) = response else {
            throw unexpected(response, expected: "describe response")
        }
        return description
    }

    func catalog(trustID: UUID? = nil) throws -> RotorFSPeerControlCatalog {
        // A request that names its pairing says this Mac's own ports.
        let response = try request(.catalogRequest(
            RotorFSPeerControlCatalogRequest(
                trustID: trustID,
                ports: trustID == nil
                    ? nil : RotorFSPeerPortLayouts.shared.localPorts())))
        guard case .catalogResponse(let catalog) = response else {
            throw unexpected(response, expected: "catalog response")
        }
        return catalog
    }

    func prepare(
        _ value: RotorFSPeerControlPrepareRequest
    ) throws -> RotorFSPeerControlPrepareResult {
        let response = try request(.prepareRequest(value))
        guard case .prepareResponse(let result) = response else {
            throw unexpected(response, expected: "prepare response")
        }
        return result
    }

    func commit(
        _ value: RotorFSPeerControlCommitRequest
    ) throws -> RotorFSPeerControlTransactionState {
        let response = try request(.commitRequest(value))
        guard case .commitResponse(let state) = response else {
            throw unexpected(response, expected: "commit response")
        }
        return state
    }

    func status(
        _ value: RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlTransactionState {
        let response = try request(.statusRequest(value))
        guard case .statusResponse(let state) = response else {
            throw unexpected(response, expected: "status response")
        }
        return state
    }

    func resolve(
        _ value: RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlResolution {
        let response = try request(.resolveRequest(value))
        guard case .resolveResponse(let result) = response else {
            throw unexpected(response, expected: "resolve response")
        }
        return result
    }

    func revoke(
        _ value: RotorFSPeerControlRevokeRequest
    ) throws -> RotorFSPeerControlTransactionState {
        let response = try request(.revokeRequest(value))
        guard case .revokeResponse(let state) = response else {
            throw unexpected(response, expected: "revoke response")
        }
        return state
    }

    func revokeAck(
        _ value: RotorFSPeerControlRevokeAcknowledgement
    ) throws -> RotorFSPeerControlTransactionState {
        let response = try request(.revokeAckRequest(value))
        guard case .revokeAckResponse(let state) = response else {
            throw unexpected(response, expected: "revoke acknowledgement response")
        }
        return state
    }

    private func request(
        _ message: RotorFSPeerControlMessage
    ) throws -> RotorFSPeerControlMessage {
        guard message.direction == .request else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the local message is not a request")
        }
        try validateTrustedEpoch(message)
        requestLock.lock()
        defer { requestLock.unlock() }
        while true {
            do {
                return try requestOnce(message)
            } catch {
                guard Self.isRetryableRouteFailure(error), !stopRequested(),
                      var routes = trustedRoutes,
                      let factory = trustedTransportFactory else { throw error }
                transport.cancel()
                do {
                    let connected = try Self.connectNext(
                        routes: &routes, factory: factory,
                        timeoutSeconds: timeoutSeconds, policy: racePolicy,
                        stopRequested: stopRequested)
                    transport = connected.transport
                    connectedTrustedRoute = connected.candidate.proved(
                        over: connected.transport.linkClass)
                    trustedRoutes = routes
                } catch {
                    trustedRoutes = routes
                    throw error
                }
            }
        }
    }

    private func requestOnce(
        _ message: RotorFSPeerControlMessage
    ) throws -> RotorFSPeerControlMessage {
        let requestID = UUID()
        // The request is bounded as its reply is: a peer that stops
        // reading fails the write as one that stops answering fails the
        // read.
        try transport.write(
            try RotorFSPeerControlCodec.encode(
                RotorFSPeerControlEnvelope(requestID: requestID, message: message)),
            timeoutSeconds: timeoutSeconds)
        var decoder = RotorFSPeerControlFrameDecoder()
        while true {
            guard let data = try transport.read(
                maximumLength: RotorFSPeerControlConstants.maximumFrameBytes + 4,
                timeoutSeconds: timeoutSeconds) else {
                throw RotorFSPeerControlClientError.unexpectedEnd
            }
            let frames = try decoder.append(data)
            guard let response = frames.first else { continue }
            guard frames.count == 1, response.requestID == requestID,
                  response.message.operation == message.operation else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the request ID or operation does not match")
            }
            if case .failure(_, let failure) = response.message {
                throw RotorFSPeerControlClientError.remote(failure)
            }
            guard response.message.direction == .response else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the remote message is not a response")
            }
            try validateTrustedEpoch(response.message)
            return response.message
        }
    }

    private func validateTrustedEpoch(
        _ message: RotorFSPeerControlMessage
    ) throws {
        guard let expectedTrustID else { return }
        let actualTrustID: UUID?
        switch message {
        case .describeRequest, .describeResponse, .catalogResponse, .failure:
            return
        case .catalogRequest(let value):
            actualTrustID = value.trustID
        case .prepareRequest(let value):
            actualTrustID = value.proposedTrustID
        case .prepareResponse(let value):
            guard value.peer.id == value.transaction.trustID else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the trusted response changed the trust epoch")
            }
            actualTrustID = value.transaction.trustID
        case .commitRequest(let value):
            actualTrustID = value.reference.trustID
        case .commitResponse(let value), .statusResponse(let value),
             .revokeResponse(let value), .revokeAckResponse(let value):
            actualTrustID = value.trustID
        case .statusRequest(let value), .resolveRequest(let value):
            actualTrustID = value.trustID
        case .resolveResponse(let value):
            guard value.peer.map({ $0.id == value.transaction.trustID }) ?? true else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the trusted response changed the trust epoch")
            }
            actualTrustID = value.transaction.trustID
        case .revokeRequest(let value):
            actualTrustID = value.trustID
        case .revokeAckRequest(let value):
            actualTrustID = value.trustID
        }
        guard actualTrustID == expectedTrustID else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the trusted operation does not match the saved trust epoch")
        }
    }

    /// Connects over the best-ordered trusted route that answers. The
    /// candidates are raced against each other the way a session's route
    /// selection races its own: one starts about every stagger while the
    /// one before it is still connecting, and the walk's order — the
    /// direct routes, then the link, then recency — rather than the
    /// footrace decides between two that answer inside the tie window, so
    /// a Mac whose first-ordered address is stale does not cost this
    /// request the whole of that route's timeout.
    ///
    /// Only the candidates one call starts are raced, which is what keeps
    /// the walk resumable: the winner and every candidate that answered
    /// with its own failure are spent, and the losers this call cancelled
    /// are handed back in order, so a later request over the same client
    /// continues from the candidates nothing has proved. Nothing this
    /// call started outlives it — every loser is cancelled and every
    /// thread joined before it returns — so the transport it answers with
    /// is the only one left open.
    ///
    /// The discovery that fills the walk's middle stage runs on this
    /// thread, where it is bounded, and it is reached only once every
    /// saved direct route has had its turn — which means having been
    /// started rather than having failed. It is also the one
    /// step the stagger does not hurry: a browse takes seconds and cannot
    /// be interrupted by a route answering, so it is entered only once
    /// nothing this call started is still connecting. A saved route that
    /// answers while the stagger runs is therefore taken at once rather
    /// than behind a browse the walk turned out not to need.
    private static func connectNext(
        routes: inout RotorFSPeerControlTrustedRouteState,
        factory: @escaping TrustedTransportFactory, timeoutSeconds: Int,
        policy: TLConnectionTransportRacePolicy,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> Connected {
        let board = TLRouteRaceBoard<Connected>()
        var started = [RotorFSPeerControlTrustedRouteCandidate]()
        var cancellations = [TLTransportProbeCancellation]()
        var racers = [TLRouteRacer]()
        // The positions whose thread never ran. They settle as failures
        // so the walk can end, but nothing contacted the peer over them,
        // so they are not spent: a later request tries them again.
        var unstartedPositions = Set<Int>()
        var winner: Int?
        defer {
            // The winner's own end is the one thing this walk leaves
            // running. Every other candidate is ended and every thread it
            // created is joined before it returns, which is bounded
            // because a cancel fails a handshake wait within its poll and
            // completes a pending read at once. A cancelled racer may
            // already have completed its own handshake; that authenticates
            // nothing the peer acts on, and its transport is ended by the
            // cancellation that adopted it.
            for (position, cancellation) in cancellations.enumerated()
            where position != winner {
                cancellation.cancel()
            }
            for racer in racers { racer.join() }
        }
        var nextStartAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        var firstSuccessAtNanoseconds: UInt64?
        var exhausted = false
        while !stopRequested() {
            let (outcomes, generation) = board.observe()
            let now = DispatchTime.now().uptimeNanoseconds
            var best: Int?
            var failedCount = 0
            var denial: Error?
            for (position, outcome) in outcomes.enumerated() {
                switch outcome {
                case .pending:
                    continue
                case .succeeded:
                    if best == nil { best = position }
                case .failed(let error):
                    failedCount += 1
                    if denial == nil,
                       TLPinnedTLSError.isLocalNetworkDenial(error) {
                        denial = error
                    }
                }
            }
            // Every candidate is a local-network destination, so one
            // denial answers for all of them, and it is what the person
            // has to act on — unless another route has already proved
            // that this Mac may reach the local network after all, which
            // makes the denial one route's failure and not the verdict.
            if let denial, best == nil {
                routes.giveBack(Self.unproved(
                    started, outcomes: board.observe().outcomes, winner: nil,
                    unstarted: unstartedPositions))
                throw denial
            }
            // A route that answered is taken the moment every
            // better-ordered one has settled: none of them can win any
            // more. One still in flight holds it back, and the order
            // decides, but only for as long as the tie window.
            if let best, case .succeeded(let connected) = outcomes[best] {
                let noneBetterPending =
                    !outcomes[0..<best].contains(where: \.isPending)
                let tieWindowExpired = firstSuccessAtNanoseconds.map {
                    TLMonotonicTimePolicy.hasElapsed(
                        policy.tieWindowSeconds, since: $0, at: now)
                } ?? false
                if noneBetterPending || tieWindowExpired {
                    winner = best
                    // What the board says now rather than what it said at
                    // the top of this turn: a candidate that answered with
                    // its own failure in between is spent, and handing it
                    // back would have the next request dial a route that
                    // has already refused.
                    routes.giveBack(Self.unproved(
                        started, outcomes: board.observe().outcomes,
                        winner: best, unstarted: unstartedPositions))
                    return connected
                }
            }
            if best != nil, firstSuccessAtNanoseconds == nil {
                firstSuccessAtNanoseconds = now
            }
            if exhausted, failedCount == outcomes.count { break }
            let nothingRunning = !outcomes.contains(where: \.isPending)
            // The browse that fills the walk's middle stage runs on this
            // thread for seconds at a time, and the board cannot be read
            // while it does, so the walk waits for what it started to
            // settle before it asks for a candidate the browse would have
            // to find. Only the browse waits: a saved route starts on the
            // stagger.
            let discoveryWaits = !nothingRunning && routes.nextNeedsDiscovery
            // Candidates start in order, so nothing started from here
            // could outrank a route that has already answered: once one
            // has, the walk waits out the better-ordered routes still in
            // flight rather than opening more connections to the peer.
            if best == nil, !exhausted, !discoveryWaits {
                // The next candidate starts when the stagger has passed,
                // and at once when nothing is running: a stagger exists
                // to overlap a route that is still connecting, and there
                // is nothing to overlap.
                if nothingRunning || now >= nextStartAtNanoseconds {
                    guard let candidate = routes.next() else {
                        exhausted = true
                        continue
                    }
                    let position = board.open()
                    let cancellation = TLTransportProbeCancellation(
                        sessionStopRequested: stopRequested)
                    started.append(candidate)
                    cancellations.append(cancellation)
                    let racer = TLRouteRacer {
                        let outcome: TLRouteRaceBoard<Connected>.Outcome
                        do {
                            let transport = try factory(
                                candidate, timeoutSeconds,
                                { cancellation.isCancelled })
                            // The walk may have ended while this route
                            // was still connecting: the cancellation
                            // takes the transport as it arrives and ends
                            // it at once when it has.
                            cancellation.adopt(transport)
                            outcome = .succeeded((transport, candidate))
                        } catch {
                            outcome = .failed(error)
                        }
                        board.settle(position, outcome)
                    }
                    if racer.start() {
                        racers.append(racer)
                    } else {
                        // Nothing reached the peer over this route, so the
                        // failure it settles is this walk's report and not
                        // the candidate's answer: the position is
                        // remembered as unstarted and comes back.
                        unstartedPositions.insert(position)
                        board.settle(position, .failed(TLProductError.system(
                            "RotorFS could not start a route probe.")))
                    }
                    nextStartAtNanoseconds =
                        TLMonotonicTimePolicy.addingSaturated(
                            TLMonotonicTimePolicy.nanoseconds(
                                for: policy.staggerSeconds),
                            to: DispatchTime.now().uptimeNanoseconds)
                    continue
                }
            }
            var waitSeconds = TLRouteProbePolicy.stopPollSeconds
            if best == nil, !exhausted, !discoveryWaits {
                waitSeconds = min(waitSeconds, TLMonotonicTimePolicy.seconds(
                    until: nextStartAtNanoseconds, from: now))
            }
            if best != nil, let succeededAt = firstSuccessAtNanoseconds {
                waitSeconds = min(waitSeconds, TLMonotonicTimePolicy.seconds(
                    until: TLMonotonicTimePolicy.addingSaturated(
                        TLMonotonicTimePolicy.nanoseconds(
                            for: policy.tieWindowSeconds),
                        to: succeededAt),
                    from: now))
            }
            board.waitForSettle(after: generation, forSeconds: waitSeconds)
        }
        // What the walk knew before it ended the routes it started is
        // what decides the ones it spent: a candidate still in flight was
        // proved by nothing, and the failure it reports once this cancel
        // reaches it would not say so. The report itself waits for every
        // route to end, so a walk a stop cut short still names the
        // failure its own routes gave rather than an empty board.
        // Cancelling and joining here is what the exit does anyway, and
        // both are idempotent.
        let inFlight = board.observe().outcomes
        for cancellation in cancellations { cancellation.cancel() }
        for racer in racers { racer.join() }
        // The candidates this walk started and never proved come back for
        // a later request, in their own order.
        routes.giveBack(Self.unproved(
            started, outcomes: inFlight, winner: nil,
            unstarted: unstartedPositions))
        let settled = board.observe().outcomes
        if routes.discoveryDenied {
            // The system-wide denial explains every candidate failure
            // better than whichever candidate happened to fail last.
            throw TLPinnedTLSError.localNetworkDenied
        }
        // The last route the walk tried, which is the last in its order
        // and not whichever answered last.
        var lastFailure: Error?
        for outcome in settled {
            if case .failed(let error) = outcome { lastFailure = error }
        }
        if let lastFailure { throw lastFailure }
        throw RotorFSPeerControlClientError.disabledPeer(
            "peer trust has no reachable pinned control route on port 19819")
    }

    /// The candidates of one race that nothing proved: the walk took
    /// none of them, and none of them answered with a failure of its own.
    /// A position whose thread never started answered nothing, whatever
    /// the board holds for it, so it is unproved too.
    private static func unproved(
        _ started: [RotorFSPeerControlTrustedRouteCandidate],
        outcomes: [TLRouteRaceBoard<Connected>.Outcome], winner: Int?,
        unstarted: Set<Int>
    ) -> [RotorFSPeerControlTrustedRouteCandidate] {
        started.indices.filter { position in
            guard position != winner, position < outcomes.count else {
                return false
            }
            if unstarted.contains(position) { return true }
            if case .failed = outcomes[position] { return false }
            return true
        }.map { started[$0] }
    }

    private static func isRetryableRouteFailure(_ error: Error) -> Bool {
        if let tls = error as? TLPinnedTLSError {
            switch tls {
            case .connection, .transport: return true
            case .configuration, .localNetworkDenied: return false
            }
        }
        if let control = error as? RotorFSPeerControlClientError {
            return control == .unexpectedEnd
        }
        return false
    }

    private func unexpected(
        _ response: RotorFSPeerControlMessage, expected: String
    ) -> RotorFSPeerControlClientError {
        .unexpectedResponse(
            "expected \(expected), received \(response.operation.rawValue) " +
                "\(response.direction.rawValue)")
    }
}

struct RotorFSPeerControlServiceHandlers: Sendable {
    let peerTrust: @Sendable (
        UUID?, String
    ) throws -> RotorFSTrustedPeer?
    let describe: @Sendable (
        RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlDescription
    let catalog: @Sendable (
        RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlCatalog
    let prepare: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlPrepareRequest,
        @escaping @Sendable () throws -> Void
    ) throws -> RotorFSPeerControlPrepareResult
    let commit: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlCommitRequest,
        @escaping @Sendable () throws -> Void
    ) throws -> RotorFSPeerControlTransactionState
    let status: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlTransactionState
    let resolve: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlResolution
    let revoke: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlRevokeRequest
    ) throws -> RotorFSPeerControlTransactionState
    let revokeAck: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlRevokeAcknowledgement
    ) throws -> RotorFSPeerControlTransactionState
    /// Additional physical pairing authority supplied by the live server.
    /// A name such as en7 alone never establishes a Thunderbolt connection.
    var standalonePairingAllowed: @Sendable (
        RotorFSPeerAuthenticatedContext
    ) -> Bool = { _ in false }
    /// Takes the Thunderbolt ports a paired Mac said are its own, in a
    /// catalog request that named its pairing.
    var peerPorts: @Sendable (
        RotorFSPeerAuthenticatedContext, [RotorFSPeerPort]
    ) -> Void = { _, _ in }
}

enum RotorFSPeerControlServiceError: LocalizedError {
    case transactionNotFound

    var errorDescription: String? {
        switch self {
        case .transactionNotFound:
            return "The exact peer trust transaction was not found."
        }
    }
}

/// The two bounded answers a peer can act on: a transaction the pinned
/// responder does not hold, which never converges, and a commit the
/// person at the responder has not answered yet, which converges the
/// moment they do.
enum RotorFSPeerControlFailureCode {
    static let transactionNotFound = "transaction_not_found"
    static let responderApprovalPending = "responder_approval_pending"
}

struct RotorFSPeerControlServiceHandler: Sendable {
    let handlers: RotorFSPeerControlServiceHandlers

    func response(
        to request: RotorFSPeerControlEnvelope,
        context: RotorFSPeerAuthenticatedContext,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) -> RotorFSPeerControlEnvelope {
        let message: RotorFSPeerControlMessage
        do {
            try RotorFSPeerControlCodec.validate(request)
            guard request.message.direction == .request else {
                throw RotorFSPeerControlContractError.unexpectedMessage(
                    "the inbound message is not a request")
            }
            switch request.message {
            case .describeRequest:
                try authorize(.describe, trustID: nil, context: context)
                message = .describeResponse(try handlers.describe(context))
            case .catalogRequest(let value):
                try authorize(.catalog, trustID: value.trustID, context: context)
                var catalog = try handlers.catalog(context)
                // The ports are for a paired Mac. A catalog asked for with
                // no pairing named, which the cable allows before there is
                // one, carries no port list.
                if value.trustID == nil { catalog.ports = nil }
                // The asker's own ports, under the pairing it named and
                // the fingerprint TLS authenticated.
                if value.trustID != nil, let ports = value.validPorts {
                    handlers.peerPorts(context, ports)
                }
                message = .catalogResponse(catalog)
            case .prepareRequest(let value):
                try authorize(
                    .prepare, trustID: value.proposedTrustID, context: context)
                guard value.requesterFingerprint == context.fingerprint else {
                    throw RotorFSPeerControlContractError.invalidValue(
                        "the prepared fingerprint does not match authenticated TLS")
                }
                let local = try handlers.describe(context)
                guard value.responderName == local.displayName,
                      value.responderFingerprint == local.identityFingerprint else {
                    throw RotorFSPeerControlContractError.invalidValue(
                        "the prepared responder does not match this TLS endpoint")
                }
                message = .prepareResponse(try handlers.prepare(
                    context, value, beforeCommit))
            case .commitRequest(let value):
                try authorize(
                    .commit, trustID: value.reference.trustID,
                    context: context)
                let local = try handlers.describe(context)
                guard value.physicalProofReceipt.peerCertificateFingerprint ==
                        local.identityFingerprint else {
                    throw RotorFSPeerControlContractError.invalidValue(
                        "the verified RDMA certificate does not match this TLS endpoint")
                }
                message = .commitResponse(try handlers.commit(
                    context, value, beforeCommit))
            case .statusRequest(let value):
                try authorize(.status, trustID: value.trustID, context: context)
                message = .statusResponse(try handlers.status(context, value))
            case .resolveRequest(let value):
                try authorize(.resolve, trustID: value.trustID, context: context)
                message = .resolveResponse(try handlers.resolve(context, value))
            case .revokeRequest(let value):
                try authorize(.revoke, trustID: value.trustID, context: context)
                guard value.peerFingerprint == context.fingerprint else {
                    throw RotorFSPeerControlContractError.invalidValue(
                        "the revoked fingerprint does not match authenticated TLS")
                }
                message = .revokeResponse(try handlers.revoke(context, value))
            case .revokeAckRequest(let value):
                try authorize(.revokeAck, trustID: value.trustID, context: context)
                message = .revokeAckResponse(try handlers.revokeAck(context, value))
            default:
                throw RotorFSPeerControlContractError.unexpectedMessage(
                    "the inbound request operation is unsupported")
            }
        } catch {
            let code: String
            var retryable = false
            if request.message.operation == .status,
               let serviceError = error as? RotorFSPeerControlServiceError,
               case .transactionNotFound = serviceError {
                code = RotorFSPeerControlFailureCode.transactionNotFound
            } else if request.message.operation == .commit,
                      error is TLPeerTrustAwaitingApproval {
                // The one retryable refusal: nothing is wrong with the
                // request, the person at this Mac has not answered it
                // yet, and the same commit succeeds once they do.
                code = RotorFSPeerControlFailureCode.responderApprovalPending
                retryable = true
            } else {
                code = "request_rejected"
            }
            message = .failure(
                request.message.operation,
                RotorFSPeerControlFailure(
                    code: code,
                    message: String(error.localizedDescription.prefix(
                        RotorFSPeerControlConstants.maximumDetailBytes)),
                    retryable: retryable))
        }
        return RotorFSPeerControlEnvelope(
            requestID: request.requestID, message: message)
    }

    private func authorize(
        _ operation: RotorFSPeerControlOperation, trustID: UUID?,
        context: RotorFSPeerAuthenticatedContext
    ) throws {
        let trust = try handlers.peerTrust(trustID, context.fingerprint)
        let exactTrust = trust.flatMap { candidate -> RotorFSTrustedPeer? in
            guard candidate.fingerprint == context.fingerprint,
                  trustID == nil || candidate.id == trustID else { return nil }
            return candidate
        }
        let isPhysical = context.interfaceName ==
            RotorFSPeerControlConstants.bridgeInterface ||
            handlers.standalonePairingAllowed(context)
        let allowed: Bool
        switch operation {
        case .describe:
            allowed = isPhysical || exactTrust?.state == .active
        case .catalog:
            if trustID == nil {
                allowed = isPhysical
            } else {
                allowed = exactTrust?.state == .active
            }
        case .prepare:
            allowed = isPhysical
        case .status:
            allowed = isPhysical || exactTrust.map {
                $0.state == .activePendingConfirmation ||
                    $0.state == .active
            } ?? false
        case .commit:
            allowed = isPhysical && exactTrust.map {
                $0.state == .prepared ||
                    $0.state == .activePendingConfirmation ||
                    $0.state == .active
            } ?? false
        case .resolve:
            if isPhysical {
                allowed = exactTrust.map {
                    $0.state == .prepared ||
                        $0.state == .activePendingConfirmation ||
                        $0.state == .active
                } ?? false
            } else {
                allowed = exactTrust.map {
                    $0.state == .activePendingConfirmation ||
                        $0.state == .active
                } ?? false
            }
        case .revoke:
            allowed = exactTrust.map {
                $0.state == .active || $0.state == .revoking ||
                    $0.state == .revoked
            } ?? false
        case .revokeAck:
            allowed = exactTrust.map {
                $0.state == .revoking || $0.state == .revoked
            } ?? false
        }
        guard allowed else {
            throw RotorFSPeerControlContractError.unexpectedMessage(
                "untrusted peer-control traffic requires a verified physical Thunderbolt link")
        }
    }
}

protocol RotorFSPeerAuthenticatedControlChannel: AnyObject {
    var authenticatedContext: RotorFSPeerAuthenticatedContext { get }
    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data?
    func write(_ data: Data) throws
    func cancel()
    func requestCancellationCheck() -> @Sendable () throws -> Void
}

extension RotorFSPeerAuthenticatedControlChannel {
    func requestCancellationCheck() -> @Sendable () throws -> Void { {} }
}

final class RotorFSPeerControlAuthenticatedSession {
    private let channel: RotorFSPeerAuthenticatedControlChannel
    private let handler: RotorFSPeerControlServiceHandler
    private var decoder = RotorFSPeerControlFrameDecoder()

    init(
        channel: RotorFSPeerAuthenticatedControlChannel,
        handler: RotorFSPeerControlServiceHandler
    ) {
        self.channel = channel
        self.handler = handler
    }

    deinit { channel.cancel() }

    @discardableResult
    func serveNext(timeoutSeconds: Int = 30) throws -> Bool {
        guard let bytes = try channel.read(
            maximumLength: RotorFSPeerControlConstants.maximumFrameBytes + 4,
            timeoutSeconds: max(1, min(timeoutSeconds, 30))) else {
            return false
        }
        let requests = try decoder.append(bytes)
        for request in requests {
            let response = handler.response(
                to: request,
                context: channel.authenticatedContext,
                beforeCommit: channel.requestCancellationCheck())
            try channel.write(try RotorFSPeerControlCodec.encode(response))
        }
        return true
    }
}

