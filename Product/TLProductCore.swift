import RotorFSCore
import Darwin
import Foundation
import IOKit
import Security
import SystemConfiguration

enum TLShareDesiredState: String, Codable, Hashable, Sendable {
    case running
    case stopped
}

struct TLShareDefinition: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var path: String
    var port: UInt16
    var readOnly: Bool
    var desiredState: TLShareDesiredState
    /// The Agent's own app-scoped bookmark for the folder, present for a
    /// share the App created through its folder grant; nil for a share
    /// recorded by path alone. It never leaves the configuration.
    var agentBookmark: Data?

    init(
        id: UUID = UUID(), name: String, path: String,
        port: UInt16, readOnly: Bool = false,
        desiredState: TLShareDesiredState = .running,
        agentBookmark: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.port = port
        self.readOnly = readOnly
        self.desiredState = desiredState
        self.agentBookmark = agentBookmark
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, path, port, readOnly, desiredState, agentBookmark
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        path = try values.decode(String.self, forKey: .path)
        port = try values.decode(UInt16.self, forKey: .port)
        readOnly = try values.decode(Bool.self, forKey: .readOnly)
        desiredState = try values.decode(
            TLShareDesiredState.self, forKey: .desiredState)
        agentBookmark = try values.decodeIfPresent(
            Data.self, forKey: .agentBookmark)
    }
}

enum TLShareAccess: String, Codable, Hashable, Sendable {
    case readOnly = "read_only"
    case readWrite = "read_write"
}

enum TLPeerTrustState: String, Codable, Hashable, Sendable {
    case prepared
    case activePendingConfirmation
    case active
    case revoking
    case revoked
}

/// The unanswered half of a trust confirmation, carried by the prepared
/// epoch itself. The responder's epoch is marked `awaitingLocalApproval`
/// the moment its Mac is asked, and the requester's own epoch is marked
/// `awaitingRemoteApproval` while it waits for the answer; both marks are
/// cleared by the approval, and both die with the epoch when the ordinary
/// five-minute expiry sweeps an unanswered request.
enum TLPeerTrustApproval: String, Codable, Hashable, Sendable {
    case awaitingLocalApproval = "awaiting_local_approval"
    case awaitingRemoteApproval = "awaiting_remote_approval"
}

/// A commit refused because the person at this Mac has not answered the
/// request yet. Nothing durable is written, so the epoch stays free of an
/// activation commitment and the expiry can still sweep it; the requester
/// retries after the answer.
struct TLPeerTrustAwaitingApproval: LocalizedError, Equatable {
    let trustID: UUID

    var errorDescription: String? {
        "The trust request has not been answered on this Mac yet."
    }
}

struct TLPeerRouteHint: Codable, Equatable, Hashable, Sendable {
    var host: String
    var controlPort: UInt16
    var directAddress: String?
    var rdmaDevice: String?
    var authenticatedAt: Date
    /// The local link this route authenticated over. `.unknown` where the
    /// contact that recorded it could not name one. It is a property of
    /// the route, not part of its identity: a route that changes link
    /// updates in place rather than becoming a second hint.
    var linkClass: RotorFSLinkClass = .unknown

    /// What makes a saved route the route it is: the host, the control
    /// port, the direct address and the RDMA device. Two hints with one
    /// binding are one route, whenever and over whatever link each last
    /// authenticated.
    struct Binding: Hashable, Sendable {
        let host: String
        let controlPort: UInt16
        let directAddress: String?
        let rdmaDevice: String?
    }

    var binding: Binding {
        Binding(
            host: host, controlPort: controlPort,
            directAddress: directAddress, rdmaDevice: rdmaDevice)
    }
}

// Runtime-only proof of the exact ports selected before mount starts. These
// endpoint identifiers are not trust identities and are never persisted.
struct TLProbedRDMARoute: Equatable, Sendable {
    let clientGID: Data
    let serverGID: Data

    var isValid: Bool {
        clientGID.count == 16 && serverGID.count == 16 &&
            clientGID.contains(where: { $0 != 0 }) &&
            serverGID.contains(where: { $0 != 0 }) && clientGID != serverGID
    }
}

struct TLConnectionTransportProbeResult: Equatable, Sendable {
    let access: TLShareAccess
    var rdmaRoute: TLProbedRDMARoute? = nil
    /// The link the probe's own connection ran over, where it could name
    /// one. It replaces the expectation the candidate carried.
    var provedLinkClass: RotorFSLinkClass? = nil
}

struct TLConnectionTransportSelection: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case rdma
        case authenticatedTCP = "authenticated_tcp"
    }

    let kind: Kind
    let host: String
    let rdmaDevice: String?
    let authenticatedAt: Date
    /// The link this candidate is expected to run over, from its hint;
    /// replaced by the link the probe actually proved once one wins.
    var linkClass: RotorFSLinkClass = .unknown
    var rdmaRoute: TLProbedRDMARoute? = nil

    var runtimeTransport: String {
        kind.rawValue
    }

    /// The link the winning route runs over, for the App to name. nil
    /// where nothing proved one, which the App reads as the network with
    /// no name.
    var routeClass: String? {
        linkClass == .unknown ? nil : linkClass.rawValue
    }

    var endpointKey: String {
        [kind.rawValue, host, rdmaDevice ?? ""].joined(separator: "|")
    }
}

/// The bounds one route probe runs under, and the rhythm the routes of
/// one Connect are tried in.
enum TLRouteProbePolicy {
    /// A route that cannot complete a TLS handshake in this long is not
    /// the route this Connect will use; the race has others.
    static let connectTimeoutSeconds = 2
    /// The peer answers a 204-byte access response at once. This bounds a
    /// peer that accepted the connection and then went quiet, whether it
    /// stopped reading the query or answering it.
    static let accessQueryTimeoutSeconds = 5
    /// How long a candidate runs alone before the next one starts.
    static let staggerSeconds: TimeInterval = 0.3
    /// How long a proved route waits for a better-ordered one still in
    /// flight before it is taken.
    static let tieWindowSeconds: TimeInterval = 0.3
    /// How often the race looks again at the session's stop, which is a
    /// polled flag and not an event. It is the granularity the pinned TLS
    /// handshake wait already answers a stop at.
    static let stopPollSeconds: TimeInterval = 0.1
    /// What the credential relay's own dial to the chosen route is
    /// bounded by. It is not the race's bound: the relay dials the one
    /// route already chosen, once for every credential the module asks
    /// for and again after a resume rearms it, with no other route to
    /// take instead, so it waits as long as a network peer may take.
    static let relayConnectTimeoutSeconds = 10
}

/// One candidate's own end. The race raises it on the losers; the
/// session's stop raises it on every one, and the session's stop always
/// wins. A racer hands over its live connection as soon as it has one, so
/// a cancel reaches a blocked read and not only a handshake poll.
final class TLTransportProbeCancellation: @unchecked Sendable {
    private let sessionStopRequested: @Sendable () -> Bool
    private let lock = NSLock()
    private var cancelled = false
    private var connection: (any TLCancellableRouteConnection)?

    init(sessionStopRequested: @escaping @Sendable () -> Bool) {
        self.sessionStopRequested = sessionStopRequested
    }

    var isCancelled: Bool {
        lock.lock()
        let raised = cancelled
        lock.unlock()
        return raised || sessionStopRequested()
    }

    /// Hands over this candidate's live connection. Until there is one a
    /// cancel can only be seen by the handshake's own poll; from here on
    /// it completes a blocked read at once, which is what keeps the
    /// race's join bounded.
    func adopt(_ connection: any TLCancellableRouteConnection) {
        lock.lock()
        let alreadyCancelled = cancelled
        if !alreadyCancelled { self.connection = connection }
        lock.unlock()
        // A cancel raised while the handshake was still running had no
        // connection to reach. It reaches this one here, outside the
        // lock, so the racer does not read on past its own end.
        if alreadyCancelled { connection.cancel() }
    }

    /// Hands the connection back when the probe that adopted it has
    /// ended it. Nothing this candidate holds outlives its own probe,
    /// which matters while the losers of one race wait to be joined.
    func relinquish() {
        lock.lock()
        connection = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let alreadyCancelled = cancelled
        cancelled = true
        let live = connection
        connection = nil
        lock.unlock()
        // Cancelling reaches Network framework and completes a receive
        // blocked on another thread, so it runs under neither this lock
        // nor the race's own.
        guard !alreadyCancelled else { return }
        live?.cancel()
    }
}

/// One Keychain identity for every racer of one route walk. A SecIdentity
/// is an immutable Core Foundation object that each racer only retains
/// into its own TLS options, so one load on the session thread serves them
/// all, and the Keychain — a read nothing can cancel — is never touched on
/// a thread the race has to join before it returns.
final class TLSharedRouteIdentity: @unchecked Sendable {
    let secIdentity: SecIdentity

    init(_ secIdentity: SecIdentity) {
        self.secIdentity = secIdentity
    }
}

/// How the authenticated TCP routes are raced: how long one candidate runs
/// alone before the next starts, and how long a route that proved itself
/// waits for a better-ordered one still in flight.
struct TLConnectionTransportRacePolicy: Equatable, Sendable {
    let staggerSeconds: TimeInterval
    let tieWindowSeconds: TimeInterval

    static let standard = Self(
        staggerSeconds: TLRouteProbePolicy.staggerSeconds,
        tieWindowSeconds: TLRouteProbePolicy.tieWindowSeconds)
}

/// What the raced candidates have answered so far, whatever a won route
/// is. Each racer settles its own position; the coordinator reads the
/// whole board under the same condition and sleeps on it between
/// decisions. The generation makes a settle that lands between a read and
/// the sleep impossible to miss. Two races share it: the one that chooses
/// the route a session runs over, and the one a trusted peer-control walk
/// runs over its own candidates.
final class TLRouteRaceBoard<Winner>: @unchecked Sendable {
    enum Outcome {
        case pending
        case succeeded(Winner)
        case failed(Error)

        var isPending: Bool {
            if case .pending = self { return true }
            return false
        }
    }

    private let condition = NSCondition()
    private var outcomes: [Outcome]
    private var generation: UInt64 = 0

    init(count: Int = 0) {
        outcomes = Array(repeating: .pending, count: count)
    }

    /// Opens a position for a candidate about to start. A race whose
    /// candidates are discovered as it walks cannot say how many there
    /// are before it begins.
    func open() -> Int {
        condition.lock()
        defer { condition.unlock() }
        outcomes.append(.pending)
        return outcomes.count - 1
    }

    func settle(_ position: Int, _ outcome: Outcome) {
        condition.lock()
        outcomes[position] = outcome
        generation &+= 1
        condition.broadcast()
        condition.unlock()
    }

    func observe() -> (outcomes: [Outcome], generation: UInt64) {
        condition.lock()
        defer { condition.unlock() }
        return (outcomes, generation)
    }

    func waitForSettle(after generation: UInt64, forSeconds seconds: TimeInterval) {
        condition.lock()
        if self.generation == generation, seconds > 0 {
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        condition.unlock()
    }
}

/// One raced candidate's thread. It is started and joined by the single
/// thread that runs the race, which is why nothing guards its handle.
final class TLRouteRacer: @unchecked Sendable {
    private let body: @Sendable () -> Void
    private var thread: pthread_t?

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }

    /// Starts the candidate on a thread of its own. False means the
    /// thread was not created and nothing was started.
    func start() -> Bool {
        let context = Unmanaged.passRetained(self).toOpaque()
        var created: pthread_t?
        guard pthread_create(&created, nil, { context in
            let racer = Unmanaged<TLRouteRacer>.fromOpaque(context)
                .takeRetainedValue()
            pthread_setname_np("RotorFS route probe")
            racer.body()
            return nil
        }, context) == 0 else {
            Unmanaged<TLRouteRacer>.fromOpaque(context).release()
            return false
        }
        thread = created
        return true
    }

    func join() {
        guard let thread else { return }
        self.thread = nil
        pthread_join(thread, nil)
    }
}

enum TLConnectionTransportSelector {
    /// Discovery cannot expand the serial RDMA walk beyond the saved-route
    /// budget. Alternate addresses still get a turn after other local ports.
    static let maximumDirectCandidates = TLProductStore.maximumRouteHintsPerPeer
    /// A route that proved itself, with the access the peer granted over
    /// it. It is what one raced candidate settles on the board and what
    /// the selection answers with.
    private typealias RacedRoute = (
        selection: TLConnectionTransportSelection, access: TLShareAccess
    )

    static func orderedCandidates(
        peerTrust: TLPeerTrust, activeRDMADevices: Set<String>,
        livePorts: Set<String>?
    ) -> [TLConnectionTransportSelection] {
        let direct = peerTrust.routeHints.compactMap {
            route -> TLConnectionTransportSelection? in
            guard let host = route.directAddress,
                  let device = route.rdmaDevice,
                  activeRDMADevices.contains(device),
                  isOnLivePort(host, rdmaDevice: device, livePorts: livePorts)
            else { return nil }
            // A route with an RDMA device is the cable by construction,
            // whatever link the control contact that recorded the hint
            // reached the Mac over.
            return TLConnectionTransportSelection(
                kind: .rdma, host: host, rdmaDevice: device,
                authenticatedAt: route.authenticatedAt,
                linkClass: .thunderbolt)
        }
        var tcpByHost: [String: TLConnectionTransportSelection] = [:]
        for route in peerTrust.routeHints where !route.host.isEmpty &&
            !route.host.contains("%") {
            // Scoped contacts serve discovery and the control catalog. An
            // RDMA proof for that literal does not create a bulk TCP route.
            // A hint that recorded an RDMA device measured the link to
            // its direct address, not the one its host name resolves
            // over: that name is reached by whichever link this Mac has
            // when it is looked up, so this candidate claims none.
            let candidate = TLConnectionTransportSelection(
                kind: .authenticatedTCP, host: route.host,
                rdmaDevice: nil, authenticatedAt: route.authenticatedAt,
                linkClass: route.rdmaDevice == nil
                    ? route.linkClass : .unknown)
            if let current = tcpByHost[route.host],
               !isOrderedBefore(candidate, current) {
                continue
            }
            tcpByHost[route.host] = candidate
        }
        return direct.sorted(by: isOrderedBefore) +
            tcpByHost.values.sorted(by: isOrderedBefore)
    }

    /// Chooses the route one session runs over. The direct routes are
    /// probed strictly one at a time and first, because the route probe
    /// opens the local RDMA device and only one run may hold it, and
    /// because a helper bounded at twenty seconds must never be left
    /// running beside a TCP winner. The authenticated TCP routes are then
    /// raced: one starts about every stagger while the one before it is
    /// still connecting, and the order above, not the footrace, decides
    /// between two routes that answer inside one stagger.
    static func select(
        peerTrust: TLPeerTrust, activeRDMADevices: Set<String>,
        livePorts: Set<String>?,
        policy: TLConnectionTransportRacePolicy = .standard,
        additionalDirectCandidates: [TLConnectionTransportSelection] = [],
        cablePortsProvedForOtherMacs: [String: Date] = [:],
        alreadyFailed: [ReadLanes.FailedRoute] = [],
        sessionStopRequested: @escaping @Sendable () -> Bool = { false },
        probe: @escaping @Sendable (
            TLConnectionTransportSelection, TLTransportProbeCancellation
        ) throws -> TLConnectionTransportProbeResult
    ) throws -> (
        selection: TLConnectionTransportSelection, access: TLShareAccess
    ) {
        guard peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "the saved connection does not have an active peer trust")
        }
        let candidates = candidatesForProbing(
            peerTrust: peerTrust, activeRDMADevices: activeRDMADevices,
            livePorts: livePorts,
            additionalDirectCandidates: additionalDirectCandidates,
            cablePortsProvedForOtherMacs: cablePortsProvedForOtherMacs)
        guard !candidates.isEmpty else {
            throw TLProductError.invalidConfiguration(
                "the saved connection has no authenticated route")
        }
        // Every candidate that failed, by its place in the order, so the
        // walk can report the route it would have preferred rather than
        // whichever one happened to answer last.
        var failures: [Int: Error] = [:]
        // One direct probe at a time, and none beside a raced one: the
        // race below does not start until this walk has ended, so a
        // helper bounded at twenty seconds cannot outlive the selection.
        for index in candidates.indices where candidates[index].kind == .rdma {
            guard !sessionStopRequested() else { throw stoppedError }
            let candidate = candidates[index]
            // A route the multi-link walk just probed keeps that failure
            // rather than spending another probe, up to twenty seconds, on
            // the same answer; the report still names the preferred route.
            if let earlier = alreadyFailed.first(where: {
                directEndpointKey($0.route) == directEndpointKey(candidate)
            }) {
                failures[index] = earlier.error
                continue
            }
            let cancellation = TLTransportProbeCancellation(
                sessionStopRequested: sessionStopRequested)
            do {
                let result = try probe(candidate, cancellation)
                return (
                    try accepted(candidate: candidate, result: result),
                    result.access)
            } catch {
                // Every candidate is a local-network destination, so
                // walking the rest only delays the report.
                if TLPinnedTLSError.isLocalNetworkDenial(error) { throw error }
                failures[index] = error
            }
        }
        let raced = candidates.indices.filter {
            candidates[$0].kind != .rdma
        }
        if !raced.isEmpty, let winner = try race(
            candidateIndices: raced, candidates: candidates, policy: policy,
            sessionStopRequested: sessionStopRequested, probe: probe,
            failures: &failures
        ) {
            return winner
        }
        // A walk of direct routes alone ends here, and a stop raised
        // while the last of them was probing is the session's answer
        // rather than that probe's own failure.
        guard !sessionStopRequested() else { throw stoppedError }
        throw failures.min(by: { $0.key < $1.key })?.value ??
            TLProductError.system(
                "No authenticated RotorFS route is available.")
    }

    private static func candidatesForProbing(
        peerTrust: TLPeerTrust, activeRDMADevices: Set<String>,
        livePorts: Set<String>?,
        additionalDirectCandidates: [TLConnectionTransportSelection],
        cablePortsProvedForOtherMacs: [String: Date]
    ) -> [TLConnectionTransportSelection] {
        let saved = orderedCandidates(
            peerTrust: peerTrust, activeRDMADevices: activeRDMADevices,
            livePorts: livePorts)
        let rediscovered = Set(additionalDirectCandidates.map(directEndpointKey))
        var directByEndpoint = [String: TLConnectionTransportSelection]()
        var savedEndpoints = Set<String>()
        for candidate in saved.filter({ $0.kind == .rdma }) +
            additionalDirectCandidates.sorted(by: isOrderedBefore) {
            guard candidate.kind == .rdma, let device = candidate.rdmaDevice,
                  activeRDMADevices.contains(device),
                  (try? TLProductStore.validatedRDMADevice(device)) != nil,
                  (try? TLProductStore.validatedAddress(candidate.host)) != nil,
                  !candidate.host.contains("%") ||
                    candidate.host.split(separator: "%").last.map({
                        device == "rdma_" + $0
                    }) == true,
                  isOnLivePort(
                    candidate.host, rdmaDevice: device, livePorts: livePorts)
            else { continue }
            // A saved route keeps its authentication timestamp when rediscovered:
            // the proof commit finds the saved route it proved by that timestamp.
            let key = directEndpointKey(candidate)
            if directByEndpoint[key] != nil { continue }
            // A port holds one cable, to one Mac. A saved cable route is
            // older than a route the same port has since proved to another
            // Mac only if the cable was moved in between, and the Mac it
            // names is no longer behind that port: trying it spends a
            // connect timeout while a mounted volume waits. The browse
            // overrules the rule: a route it found again just now is tried.
            if saved.contains(candidate), !rediscovered.contains(key),
               isCableRoute(candidate.host, rdmaDevice: device),
               let provedForAnother = cablePortsProvedForOtherMacs[device],
               provedForAnother > candidate.authenticatedAt { continue }
            var unproved = candidate
            unproved.rdmaRoute = nil
            unproved.linkClass = .thunderbolt
            directByEndpoint[key] = unproved
            if saved.contains(candidate) { savedEndpoints.insert(key) }
        }
        let preferred = directByEndpoint.values.sorted {
            let lhsSaved = savedEndpoints.contains(directEndpointKey($0))
            let rhsSaved = savedEndpoints.contains(directEndpointKey($1))
            if lhsSaved != rhsSaved { return lhsSaved }
            return isOrderedBefore($0, $1)
        }
        var bounded: [TLConnectionTransportSelection] = []
        var remaining = preferred
        while !remaining.isEmpty && bounded.count < maximumDirectCandidates {
            var devices = Set<String>()
            remaining.removeAll { candidate in
                guard bounded.count < maximumDirectCandidates,
                      devices.insert(candidate.rdmaDevice!).inserted else { return false }
                bounded.append(candidate)
                return true
            }
        }
        return bounded.sorted(by: isOrderedBefore) +
            saved.filter { $0.kind == .authenticatedTCP }
    }

    /// Whether a candidate's host is one this Mac can reach now. A
    /// scoped link-local address names one local port, and after a cable
    /// moves the saved route on the port it left cannot answer: trying it
    /// spends a connect timeout before the port the cable is now in is
    /// reached. A scope is therefore admitted only while it names a live
    /// port.
    ///
    /// The rule reaches exactly the scopes this Mac has evidence about.
    /// A candidate whose own RDMA device names the port its address is
    /// scoped to is a cable route, and `livePorts` says whether that
    /// cable is in. A scope that route's device does not name — a bridge
    /// address, a Wi-Fi link-local — is no cable's, and the Thunderbolt
    /// reading is no evidence about it; an unscoped host names no port at
    /// all. Both keep the rules they already had, and so does every
    /// candidate when `livePorts` is nil, which is a reading that did not
    /// happen rather than a Mac holding no cable.
    ///
    /// The live port set is the whole of that evidence. A network path
    /// reports `supportsIPv6` false on scoped IPv6 paths that carry
    /// working RotorFS traffic, so no candidate may be rejected on it.
    private static func isOnLivePort(
        _ host: String, rdmaDevice: String?, livePorts: Set<String>?
    ) -> Bool {
        guard let livePorts, let port = cablePort(host, rdmaDevice: rdmaDevice)
        else { return true }
        return livePorts.contains(port)
    }

    /// The local port a cable route names: the scope of its address, when
    /// its own RDMA device is that port's.
    private static func cablePort(_ host: String, rdmaDevice: String?) -> String? {
        guard let separator = host.lastIndex(of: "%") else { return nil }
        let scope = String(host[host.index(after: separator)...])
        return rdmaDevice == "rdma_" + scope ? scope : nil
    }

    private static func isCableRoute(_ host: String, rdmaDevice: String?) -> Bool {
        cablePort(host, rdmaDevice: rdmaDevice) != nil
    }

    /// When each Thunderbolt port last proved a cable route to a trusted
    /// Mac other than `peer`, by the port's RDMA device. The times are the
    /// saved routes' own, which a proof stamps and nothing else moves.
    /// Only the ports in `browsed` are answered for: the ports the browse
    /// for `peer` has just looked at without failing. The browse is what
    /// overrules a later proof for another Mac, so on a port it did not
    /// look at, because the ports could not be read, the port is barred
    /// from discovery or its browse failed, the proof says nothing and
    /// every saved route is tried.
    static func cablePortsProvedForOtherMacs(
        than peer: TLPeerTrust, among trusts: [TLPeerTrust],
        browsed: Set<String>
    ) -> [String: Date] {
        var proved = [String: Date]()
        for trust in trusts where trust.state == .active && trust.id != peer.id {
            for route in trust.routeHints {
                guard let device = route.rdmaDevice, browsed.contains(device),
                      let address = route.directAddress,
                      isCableRoute(address, rdmaDevice: device) else { continue }
                proved[device] = max(
                    proved[device] ?? route.authenticatedAt, route.authenticatedAt)
            }
        }
        return proved
    }

    private static func directEndpointKey(
        _ candidate: TLConnectionTransportSelection
    ) -> String {
        guard let scope = candidate.host.firstIndex(of: "%") else {
            return candidate.endpointKey
        }
        var address = in6_addr()
        _ = String(candidate.host[..<scope]).withCString {
            inet_pton(AF_INET6, $0, &address)
        }
        let bytes = withUnsafeBytes(of: address) { Data($0).base64EncodedString() }
        return bytes + "|" + (candidate.rdmaDevice ?? "")
    }

    /// Runs the authenticated TCP candidates against each other and
    /// answers with the best-ordered route that proved access, or nil
    /// when every one of them failed, in which case their errors are
    /// recorded by candidate. The race throws only what outranks a
    /// verdict: the session's stop, and a local-network denial.
    private static func race(
        candidateIndices: [Int],
        candidates: [TLConnectionTransportSelection],
        policy: TLConnectionTransportRacePolicy,
        sessionStopRequested: @escaping @Sendable () -> Bool,
        probe: @escaping @Sendable (
            TLConnectionTransportSelection, TLTransportProbeCancellation
        ) throws -> TLConnectionTransportProbeResult,
        failures: inout [Int: Error]
    ) throws -> (
        selection: TLConnectionTransportSelection, access: TLShareAccess
    )? {
        let board = TLRouteRaceBoard<RacedRoute>(
            count: candidateIndices.count)
        let cancellations = candidateIndices.map { _ in
            TLTransportProbeCancellation(
                sessionStopRequested: sessionStopRequested)
        }
        var racers: [TLRouteRacer] = []
        defer {
            // Nothing this selection started outlives it, however it
            // leaves: every racer is ended and every thread it created is
            // joined before it returns, so the leases the session is
            // about to take, and the later proof that a session is gone,
            // mean what they say. The join is bounded because a cancel
            // fails a handshake wait within its poll and completes a
            // pending read at once. A racer ended this way may already
            // have completed its access query on the peer; that query is
            // read-only, it grants nothing, and only the winner's
            // selection is checked against the saved route hints when the
            // credential is served.
            for cancellation in cancellations { cancellation.cancel() }
            for racer in racers { racer.join() }
        }
        var startedCount = 0
        var nextStartAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        var firstSuccessAtNanoseconds: UInt64?
        while true {
            // The session's stop wins over anything the race decided.
            guard !sessionStopRequested() else { throw stoppedError }
            let (outcomes, generation) = board.observe()
            let now = DispatchTime.now().uptimeNanoseconds
            var best: Int?
            var failedCount = 0
            var denial: Error?
            var anySucceeded = false
            for (position, outcome) in outcomes.enumerated() {
                switch outcome {
                case .pending:
                    continue
                case .succeeded:
                    anySucceeded = true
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
            if let denial, best == nil { throw denial }
            // A proved route is taken the moment every better-ordered one
            // has settled: none of them can win any more.
            if let best, case .succeeded(let winner) = outcomes[best],
               !outcomes[0..<best].contains(where: \.isPending) {
                return winner
            }
            if anySucceeded, firstSuccessAtNanoseconds == nil {
                firstSuccessAtNanoseconds = now
            }
            // A better-ordered route was still in flight when this one
            // proved itself. The order decides, but only for as long as
            // the tie window.
            if let best, let succeededAt = firstSuccessAtNanoseconds,
               TLMonotonicTimePolicy.hasElapsed(
                policy.tieWindowSeconds, since: succeededAt, at: now),
               case .succeeded(let winner) = outcomes[best] {
                return winner
            }
            if failedCount == outcomes.count {
                for (position, outcome) in outcomes.enumerated() {
                    if case .failed(let error) = outcome {
                        failures[candidateIndices[position]] = error
                    }
                }
                return nil
            }
            // Candidates start in order, so nothing started from here
            // could outrank a route that has already proved itself: once
            // one has, the race waits out the better-ordered routes still
            // in flight rather than opening more connections to the peer.
            if best == nil, startedCount < candidateIndices.count {
                // The next candidate starts when the stagger has passed,
                // and at once when nothing is running: a stagger exists
                // to overlap a route that is still connecting, and there
                // is nothing to overlap.
                let nothingRunning =
                    !outcomes[0..<startedCount].contains(where: \.isPending)
                if nothingRunning || now >= nextStartAtNanoseconds {
                    let position = startedCount
                    let candidate = candidates[candidateIndices[position]]
                    let cancellation = cancellations[position]
                    let racer = TLRouteRacer {
                        let outcome: TLRouteRaceBoard<RacedRoute>.Outcome
                        do {
                            let result = try probe(candidate, cancellation)
                            outcome = .succeeded((
                                try accepted(
                                    candidate: candidate, result: result),
                                result.access))
                        } catch {
                            outcome = .failed(error)
                        }
                        board.settle(position, outcome)
                    }
                    startedCount += 1
                    if racer.start() {
                        racers.append(racer)
                    } else {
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
            if best == nil, startedCount < candidateIndices.count {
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
            board.waitForSettle(
                after: generation, forSeconds: waitSeconds)
        }
    }

    /// The candidate as the probe proved it: the direct route it proved,
    /// and the link it actually ran over in place of the one its hint
    /// expected.
    private static func accepted(
        candidate: TLConnectionTransportSelection,
        result: TLConnectionTransportProbeResult
    ) throws -> TLConnectionTransportSelection {
        var selected = candidate
        selected.rdmaRoute = result.rdmaRoute
        // What the probe measured replaces what the hint expected, and a
        // network route the probe could not name keeps no expectation at
        // all. The session takes its keepalive from this and the App
        // names the route from it, and neither may rest on a hint: an
        // address reached over Ethernet once is not on Ethernet now, and
        // a session nothing proved wired would be ended by the wired
        // bound five seconds into a wireless hesitation. A direct route
        // is the cable by construction rather than by a hint, so it keeps
        // the link it was chosen for.
        if let proved = result.provedLinkClass {
            selected.linkClass = proved
        } else if candidate.kind != .rdma {
            selected.linkClass = .unknown
        }
        guard candidate.kind == .authenticatedTCP
            ? result.rdmaRoute == nil
            : result.rdmaRoute?.isValid == true else {
            throw TLProductError.invalidConfiguration(
                "the transport probe did not prove the selected RDMA route")
        }
        return selected
    }

    private static var stoppedError: Error {
        TLProductError.system(
            "The connection was stopped while choosing its route.")
    }

    /// What the multi-link walk found: the lanes that proved, up to four,
    /// with the access they agree on, and the routes whose probe failed.
    /// No lane leaves the connection to `select`, which takes those
    /// failures as already known.
    struct ReadLanes {
        struct FailedRoute {
            let route: TLConnectionTransportSelection
            let error: Error
        }
        var selections: [TLConnectionTransportSelection] = []
        var access: TLShareAccess?
        var failedRoutes: [FailedRoute] = []
    }

    /// The read lanes a multi-link connection can use now: every distinct
    /// scoped Thunderbolt route that proves, up to four. One is enough —
    /// the setting allows reading across links, it does not require more
    /// than one — and none leaves the connection to the ordinary route
    /// walk. Routes that prove but disagree still refuse, since two lanes
    /// onto one peer port or with two accesses are a topology or grant
    /// fault.
    static func selectReadLanes(
        peerTrust: TLPeerTrust, activeRDMADevices: Set<String>,
        livePorts: Set<String>?,
        additionalDirectCandidates: [TLConnectionTransportSelection] = [],
        cablePortsProvedForOtherMacs: [String: Date] = [:],
        sessionStopRequested: @escaping @Sendable () -> Bool = { false },
        probe: @escaping @Sendable (
            TLConnectionTransportSelection, TLTransportProbeCancellation
        ) throws -> TLConnectionTransportProbeResult
    ) throws -> ReadLanes {
        guard peerTrust.state == .active else {
            throw RotorFSMultiLinkConnectionFailure.trustRequired
        }
        var failed: [ReadLanes.FailedRoute] = []
        var selected: [TLConnectionTransportSelection] = []
        var access: TLShareAccess?
        var devices = Set<String>(), clientGIDs = Set<Data>(), serverGIDs = Set<Data>()
        for var candidate in candidatesForProbing(
            peerTrust: peerTrust, activeRDMADevices: activeRDMADevices,
            livePorts: livePorts,
            additionalDirectCandidates: additionalDirectCandidates,
            cablePortsProvedForOtherMacs: cablePortsProvedForOtherMacs
        ) {
            guard !sessionStopRequested() else { throw stoppedError }
            guard candidate.kind == .rdma, candidate.host.contains("%"),
                  let device = candidate.rdmaDevice, !devices.contains(device) else { continue }
            let cancellation = TLTransportProbeCancellation(
                sessionStopRequested: sessionStopRequested)
            let result: TLConnectionTransportProbeResult
            do {
                result = try probe(candidate, cancellation)
            } catch {
                // A failed route is skipped, first or extra, and never
                // discards proved lanes; a session stop or a system-wide
                // permission denial ends the walk.
                if sessionStopRequested() || TLPinnedTLSError.isLocalNetworkDenial(error) {
                    throw error
                }
                failed.append(.init(route: candidate, error: error))
                continue
            }
            guard !sessionStopRequested() else { throw stoppedError }
            guard let route = result.rdmaRoute, route.isValid,
                  !clientGIDs.contains(route.clientGID), !serverGIDs.contains(route.serverGID),
                  access == nil || access == result.access else {
                throw RotorFSMultiLinkConnectionFailure.inconsistentLinks
            }
            candidate.rdmaRoute = route
            selected.append(candidate)
            devices.insert(device); clientGIDs.insert(route.clientGID); serverGIDs.insert(route.serverGID)
            access = result.access
            if selected.count == 4 { break }
        }
        guard !sessionStopRequested() else { throw stoppedError }
        return ReadLanes(selections: selected, access: access, failedRoutes: failed)
    }

    private static func isOrderedBefore(
        _ lhs: TLConnectionTransportSelection,
        _ rhs: TLConnectionTransportSelection
    ) -> Bool {
        // RDMA over the cable stays first, whatever a network route's
        // authentication says.
        if lhs.kind != rhs.kind { return lhs.kind == .rdma }
        // Then the link: the cable, wired Ethernet, Wi-Fi, and a route
        // whose link nothing named last.
        if lhs.linkClass.rank != rhs.linkClass.rank {
            return lhs.linkClass.rank < rhs.linkClass.rank
        }
        if lhs.authenticatedAt != rhs.authenticatedAt {
            return lhs.authenticatedAt > rhs.authenticatedAt
        }
        return lhs.endpointKey < rhs.endpointKey
    }
}

/// One share of a trusted Mac's last authenticated catalog, the same
/// secret-free fields the wire catalog carries.
struct TLPeerCatalogShare: Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var port: UInt16
    var access: RotorFSWireAccess
    var desiredState: RotorFSShareDesiredState
    var available: Bool
    var unavailableReason: String?
}

/// The folder list a trusted Mac last served, kept so the cards can show it
/// while that Mac is away. Written on every authenticated catalog fetch of
/// an active trust; cleared when the epoch starts revoking.
struct TLPeerCatalogSnapshot: Codable, Equatable, Hashable, Sendable {
    var observedAt: Date
    var shares: [TLPeerCatalogShare]
}

struct TLPeerTrust: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID
    var fingerprint: TLSPKIFingerprint
    var displayName: String
    var state: TLPeerTrustState
    var createdAt: Date
    var activatedAt: Date?
    var revokedAt: Date?
    var remoteRevocationAcknowledgedAt: Date?
    var routeHints: [TLPeerRouteHint]
    /// The peer's advertised model code ("Mac15,14"), refreshed on
    /// authenticated contact; nil until the peer describes one. A record
    /// that holds a model name instead of a code shows in the App as a
    /// Mac of no known model until the next contact.
    var hardwareModel: String?
    var lastCatalog: TLPeerCatalogSnapshot?
    /// The unanswered half of the confirmation while this epoch is
    /// prepared; nil on an epoch nobody is waiting on, and on every
    /// settled epoch.
    var approval: TLPeerTrustApproval?

    init(
        id: UUID = UUID(), fingerprint: TLSPKIFingerprint,
        displayName: String, state: TLPeerTrustState,
        createdAt: Date = Date(), activatedAt: Date? = nil,
        revokedAt: Date? = nil,
        remoteRevocationAcknowledgedAt: Date? = nil,
        routeHints: [TLPeerRouteHint] = [],
        hardwareModel: String? = nil,
        lastCatalog: TLPeerCatalogSnapshot? = nil,
        approval: TLPeerTrustApproval? = nil
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.displayName = displayName
        self.state = state
        self.createdAt = createdAt
        self.activatedAt = activatedAt
        self.revokedAt = revokedAt
        self.remoteRevocationAcknowledgedAt = remoteRevocationAcknowledgedAt
        self.routeHints = routeHints
        self.hardwareModel = hardwareModel
        self.lastCatalog = lastCatalog
        self.approval = approval
    }
}

struct TLPeerTrustTransaction: Codable, Identifiable, Equatable, Hashable, Sendable {
    var transactionID: UUID
    var trustID: UUID
    var localFingerprint: TLSPKIFingerprint
    var localName: String
    var peerFingerprint: TLSPKIFingerprint
    var peerName: String
    var physicalAddress: String
    var peerLinkLayerAddress: String
    var bridgeMember: String
    var rdmaDevice: String
    var peerRDMACertificateFingerprint: TLSPKIFingerprint
    var physicalProofChallenge: String
    var localPreparationReceipt: UUID?
    var remotePreparationReceipt: UUID?
    var localActivationCommitment: UUID?
    var remoteActivationCommitment: UUID?
    var createdAt: Date
    var expiresAt: Date

    var id: UUID { transactionID }

    var hasCompleteActivationTranscript: Bool {
        localPreparationReceipt != nil &&
            remotePreparationReceipt != nil &&
            localActivationCommitment != nil &&
            remoteActivationCommitment != nil
    }

    var hasActivationCommitment: Bool {
        localActivationCommitment != nil ||
            remoteActivationCommitment != nil
    }
}

extension TLPeerTrustTransaction {
    private enum StoredCodingKeys: String, CodingKey {
        case transactionID, trustID, localFingerprint, localName
        case peerFingerprint, peerName, physicalAddress
        case peerLinkLayerAddress, bridgeMember, rdmaDevice
        case peerRDMACertificateFingerprint, physicalProofChallenge
        case localPreparationReceipt, remotePreparationReceipt
        case localActivationCommitment, remoteActivationCommitment
        case createdAt, expiresAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StoredCodingKeys.self)
        transactionID = try container.decode(UUID.self, forKey: .transactionID)
        trustID = try container.decode(UUID.self, forKey: .trustID)
        localFingerprint = try container.decode(
            TLSPKIFingerprint.self, forKey: .localFingerprint)
        localName = try container.decode(String.self, forKey: .localName)
        peerFingerprint = try container.decode(
            TLSPKIFingerprint.self, forKey: .peerFingerprint)
        peerName = try container.decode(String.self, forKey: .peerName)
        physicalAddress = try container.decode(
            String.self, forKey: .physicalAddress)
        peerLinkLayerAddress = try container.decode(
            String.self, forKey: .peerLinkLayerAddress)
        bridgeMember = try container.decode(String.self, forKey: .bridgeMember)
        rdmaDevice = try container.decode(String.self, forKey: .rdmaDevice)
        peerRDMACertificateFingerprint = try container.decode(
            TLSPKIFingerprint.self, forKey: .peerRDMACertificateFingerprint)
        physicalProofChallenge = try container.decode(
            String.self, forKey: .physicalProofChallenge)
        localPreparationReceipt = try container.decodeIfPresent(
            UUID.self, forKey: .localPreparationReceipt)
        remotePreparationReceipt = try container.decodeIfPresent(
            UUID.self, forKey: .remotePreparationReceipt)
        localActivationCommitment = try container.decodeIfPresent(
            UUID.self, forKey: .localActivationCommitment)
        remoteActivationCommitment = try container.decodeIfPresent(
            UUID.self, forKey: .remoteActivationCommitment)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
    }
}

struct TLPeerTrustPreparationResult: Equatable, Sendable {
    var transaction: TLPeerTrustTransaction
    var peer: TLPeerTrust
    var supersededTransaction: TLPeerTrustTransaction?
}

struct TLServerPeerTrust: Equatable, Sendable {
    var trustID: UUID
    var fingerprint: TLSPKIFingerprint
    var rdmaDevice: String?
}

// The mount location is not part of the saved definition: the system mounts
// every connection under /Volumes and reports the path at mount time; the
// decoder ignores any mountPath key.
struct TLRemoteMountDefinition: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var peerTrustID: UUID
    var remoteShareID: UUID
    var cachedPeerName: String
    var cachedShareName: String
    var cachedPort: UInt16
    var cachedAccess: TLShareAccess
    var catalogObservedAt: Date

    init(
        id: UUID = UUID(), peerTrustID: UUID, remoteShareID: UUID,
        cachedPeerName: String,
        cachedShareName: String, cachedPort: UInt16,
        cachedAccess: TLShareAccess, catalogObservedAt: Date
    ) {
        self.id = id
        self.peerTrustID = peerTrustID
        self.remoteShareID = remoteShareID
        self.cachedPeerName = cachedPeerName
        self.cachedShareName = cachedShareName
        self.cachedPort = cachedPort
        self.cachedAccess = cachedAccess
        self.catalogObservedAt = catalogObservedAt
    }

    /// The extension's resource: the connection, the broker socket it
    /// connects to, and the broker's process ID, which the extension
    /// checks against the socket's peer.
    func resourceURL(
        brokerSocketPath: String, brokerPID: pid_t = getpid()
    ) -> URL? {
        let endpoint = sockaddr_un()
        guard brokerSocketPath.hasPrefix("/"), brokerPID > 0,
              brokerSocketPath.utf8.count <
                MemoryLayout.size(ofValue: endpoint.sun_path) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "rotorfs"
        components.host = "connection"
        components.path = "/\(id.uuidString.lowercased())"
        components.queryItems = [
            URLQueryItem(name: "brokerSocket", value: brokerSocketPath),
            URLQueryItem(name: "brokerPID", value: String(brokerPID)),
        ]
        return components.url
    }
}

enum TLAuthenticatedShareGrantProbe {
    static let helloMagic = UInt32(TLShareHelloMagic)
    static let configMagic = UInt32(TLShareConfigMagic)
    static let protocolVersion = UInt32(TLShareProtocolVersion)
    static let accessQueryFlag = UInt32(TLShareFlagAccessQuery)
    static let requireRDMAFlag = UInt32(TLShareFlagRequireRDMA)
    static let bulkTCPFlag = UInt32(TLShareFlagBulkTCP)
    static let helloBytes = MemoryLayout<TLShareHelloWire>.size
    static let configBytes = MemoryLayout<TLShareConfigWire>.size

    static func request(
        shareID: UUID, trustID: UUID,
        selectedTransport: TLConnectionTransportSelection.Kind? = nil
    ) -> Data {
        var data = Data(repeating: 0, count: helloBytes)
        write(helloMagic, to: &data, at: 0)
        write(protocolVersion, to: &data, at: 4)
        let transportFlag: UInt32
        switch selectedTransport {
        case .rdma:
            transportFlag = requireRDMAFlag
        case .authenticatedTCP: transportFlag = bulkTCPFlag
        case nil: transportFlag = 0
        }
        write(accessQueryFlag | transportFlag, to: &data, at: 8)
        var identifier = shareID.uuid
        let identifierData = Swift.withUnsafeBytes(of: &identifier) { Data($0) }
        data.replaceSubrange(16..<32, with: identifierData)
        var trustIdentifier = trustID.uuid
        let trustData = Swift.withUnsafeBytes(of: &trustIdentifier) { Data($0) }
        data.replaceSubrange(32..<48, with: trustData)
        return data
    }

    static func access(
        from response: Data, expectedShareID: UUID, expectedTrustID: UUID
    ) throws -> TLShareAccess {
        guard response.count == configBytes,
              read(response, at: 0) == configMagic,
              read(response, at: 4) == protocolVersion else {
            throw TLProductError.invalidConfiguration(
                "the server returned an invalid access response")
        }
        let status = read(response, at: 8)
        guard status == 0 else {
            throw TLProductError.system(
                "The authenticated server rejected the share access query (status \(status)).")
        }
        let grantedFlags = read(response, at: 12)
        guard grantedFlags & ~UInt32(1) == 0,
              read(response, at: 116) == 0,
              (1...64).contains(Int(read(response, at: 32))),
              response[36..<52].allSatisfy({ $0 == 0 }),
              response[156..<204].allSatisfy({ $0 == 0 }) else {
            throw TLProductError.invalidConfiguration(
                "the server returned an unsafe access response")
        }
        var identifier = expectedShareID.uuid
        let expected = Swift.withUnsafeBytes(of: &identifier) { Data($0) }
        guard Data(response[124..<140]) == expected else {
            throw TLProductError.invalidConfiguration(
                "the server returned a different stable share identity")
        }
        var trustIdentifier = expectedTrustID.uuid
        let expectedTrust = Swift.withUnsafeBytes(of: &trustIdentifier) {
            Data($0)
        }
        guard Data(response[140..<156]) == expectedTrust else {
            throw TLProductError.invalidConfiguration(
                "the server returned a different trust epoch")
        }
        return grantedFlags & 1 == 0 ? .readOnly : .readWrite
    }

    /// The route of the Agent's link to the peer whose certificate has
    /// `peerFingerprint`, when one is up on this Mac's RDMA device `device`
    /// (`RotorFSLinkProved`): the link's two GIDs, which its own hello
    /// proved when the link was made. Nil when no link is up there. The
    /// link may retire at any moment afterwards.
    static func provedLinkRoute(
        peerFingerprint: String, device: String
    ) -> TLProbedRDMARoute? {
        var local = [UInt8](repeating: 0, count: 16)
        var remote = [UInt8](repeating: 0, count: 16)
        guard RotorFSLinkProved(peerFingerprint, device, &local, &remote)
        else { return nil }
        let route = TLProbedRDMARoute(
            clientGID: Data(local), serverGID: Data(remote))
        return route.isValid ? route : nil
    }

    static func probe(
        for connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust,
        identity: SecIdentity,
        selection: TLConnectionTransportSelection,
        routeProbe: TLShareRouteProbeRunner,
        provedLinkRoute: (_ peerFingerprint: String, _ device: String)
            -> TLProbedRDMARoute? = TLAuthenticatedShareGrantProbe
            .provedLinkRoute(peerFingerprint:device:),
        cancellation: TLTransportProbeCancellation
    ) throws -> TLConnectionTransportProbeResult {
        guard peerTrust.id == connection.peerTrustID,
              peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "the saved connection does not have an active peer trust")
        }
        if selection.kind == .rdma {
            // A link the Agent has up to this peer from this device proved
            // the route when it was made, and a proof of the probe's own
            // would cost the port another queue pair. The probe then keeps
            // only its access query, which this Mac's certificate and the
            // peer's pinned one still authenticate over TLS, and names the
            // link's GIDs where the proof would have named its own. A link
            // that retires before the lane attaches is made again by the
            // attach.
            if let device = selection.rdmaDevice,
               let route = provedLinkRoute(
                peerTrust.fingerprint.rawValue, device) {
                let probed = try access(
                    host: selection.host, connection: connection,
                    fingerprint: peerTrust.fingerprint, identity: identity,
                    connectTimeoutSeconds:
                        TLRouteProbePolicy.connectTimeoutSeconds,
                    queryTimeoutSeconds:
                        TLRouteProbePolicy.connectTimeoutSeconds,
                    overCable: true, cancellation: cancellation)
                return TLConnectionTransportProbeResult(
                    access: probed.access, rdmaRoute: route)
            }
            let command = try TLShareRouteProbeProcess.command(
                connection: connection, peerTrust: peerTrust,
                selection: selection)
            let output = try routeProbe.run(
                command, { cancellation.isCancelled })
            // The receipt names no link, and none is wanted: a route with
            // an RDMA device is the cable by construction.
            return try TLShareRouteProbeProcess.result(
                from: output, connection: connection,
                peerTrust: peerTrust, selection: selection)
        }
        let probed = try access(
            host: selection.host, connection: connection,
            fingerprint: peerTrust.fingerprint, identity: identity,
            connectTimeoutSeconds: TLRouteProbePolicy.connectTimeoutSeconds,
            queryTimeoutSeconds: selection.kind == .rdma
                ? TLRouteProbePolicy.connectTimeoutSeconds
                : TLRouteProbePolicy.accessQueryTimeoutSeconds,
            selectedTransport: selection.kind,
            linkClass: selection.linkClass,
            cancellation: cancellation)
        return TLConnectionTransportProbeResult(
            access: probed.access, provedLinkClass: probed.provedLinkClass)
    }

    private static func access(
        host: String, connection: TLRemoteMountDefinition,
        fingerprint: TLSPKIFingerprint, identity: SecIdentity,
        connectTimeoutSeconds: Int, queryTimeoutSeconds: Int,
        selectedTransport: TLConnectionTransportSelection.Kind? = nil,
        linkClass: RotorFSLinkClass = .unknown,
        overCable: Bool = false,
        cancellation: TLTransportProbeCancellation
    ) throws -> (access: TLShareAccess, provedLinkClass: RotorFSLinkClass?) {
        // The query runs under the bound the candidate's own link
        // expects; what this connection proves about the link replaces
        // that expectation for the session, not for the query.
        let remote = try TLPinnedTLSConnection(
            host: host, port: connection.cachedPort, identity: identity,
            expectedPeer: fingerprint,
            timeoutSeconds: connectTimeoutSeconds,
            keepalive: selectedTransport == .rdma || overCable
                ? .cable : .authenticatedTCP(over: linkClass),
            stopRequested: { cancellation.isCancelled })
        defer {
            remote.cancel()
            cancellation.relinquish()
        }
        cancellation.adopt(remote)
        // Read while the connection is certainly ready: an end raised on
        // this candidate later takes the path with it. A link this
        // connection cannot name is reported as none: the expectation the
        // query ran under is the hint's, and the session that follows is
        // not run on an expectation.
        let provedLinkClass = remote.linkClass
        try remote.write(
            request(
                shareID: connection.remoteShareID,
                trustID: connection.peerTrustID,
                selectedTransport: selectedTransport),
            timeoutSeconds: queryTimeoutSeconds)
        var response = Data()
        while response.count < configBytes {
            guard !cancellation.isCancelled,
                  let part = try remote.read(
                    maximumLength: configBytes - response.count,
                    timeoutSeconds: queryTimeoutSeconds) else {
                throw TLProductError.system(
                    "The authenticated server ended the access query early.")
            }
            response.append(part)
        }
        return (
            try access(
                from: response, expectedShareID: connection.remoteShareID,
                expectedTrustID: connection.peerTrustID),
            provedLinkClass == .unknown ? nil : provedLinkClass)
    }

    private static func read(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reduce(UInt32(0)) {
            ($0 << 8) | UInt32($1)
        }
    }

    private static func write(_ value: UInt32, to data: inout Data, at offset: Int) {
        let bytes: [UInt8] = [
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value),
        ]
        data.replaceSubrange(offset..<(offset + 4), with: bytes)
    }
}

/// Runs the authenticated RDMA route probe for its command and returns the
/// route receipt it wrote: the Swift helper host on an Agent thread.
/// `stopRequested` ends a running probe early.
struct TLShareRouteProbeRunner: Sendable {
    /// The probe's own bound, after which a run is failed.
    static let timeoutSeconds: TimeInterval = 20

    let run: @Sendable (
        _ command: TLShareRouteProbeCommand,
        _ stopRequested: @Sendable () -> Bool
    ) throws -> Data

    init(
        _ run: @escaping @Sendable (
            _ command: TLShareRouteProbeCommand,
            _ stopRequested: @Sendable () -> Bool
        ) throws -> Data
    ) {
        self.run = run
    }
}

enum TLShareRouteProbeProcess {
    /// The probe of `connection`'s share over the RDMA route `selection`
    /// names, pinned to the active trust's fingerprint.
    static func command(
        connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust,
        selection: TLConnectionTransportSelection
    ) throws -> TLShareRouteProbeCommand {
        guard selection.kind == .rdma, let device = selection.rdmaDevice,
              peerTrust.state == .active,
              peerTrust.id == connection.peerTrustID else {
            throw TLProductError.invalidConfiguration(
                "the RDMA probe requires an active exact peer trust")
        }
        return TLShareRouteProbeCommand(
            address: try TLProductStore.validatedAddress(selection.host),
            port: connection.cachedPort,
            rdmaDevice: try TLProductStore.validatedRDMADevice(device),
            peerFingerprint: peerTrust.fingerprint.rawValue,
            trustID: peerTrust.id, shareID: connection.remoteShareID)
    }

    static func result(
        from data: Data, connection: TLRemoteMountDefinition,
        peerTrust: TLPeerTrust, selection: TLConnectionTransportSelection
    ) throws -> TLConnectionTransportProbeResult {
        guard data.count <= 4_096,
              let fields = try JSONSerialization.jsonObject(with: data)
                as? [String: String],
              Set(fields.keys) == Set([
                "access", "clientGID", "serverGID", "device",
                "peerFingerprint", "trustID", "shareID",
              ]),
              selection.kind == .rdma,
              fields["device"] == selection.rdmaDevice,
              fields["peerFingerprint"] == peerTrust.fingerprint.rawValue,
              fields["trustID"] == connection.peerTrustID.uuidString.lowercased(),
              fields["shareID"] == connection.remoteShareID.uuidString.lowercased(),
              let access = fields["access"].flatMap(TLShareAccess.init(rawValue:)),
              let clientGID = fields["clientGID"].flatMap(decodeGID),
              let serverGID = fields["serverGID"].flatMap(decodeGID) else {
            throw TLProductError.invalidConfiguration(
                "the RDMA probe returned an invalid route receipt")
        }
        let route = TLProbedRDMARoute(clientGID: clientGID, serverGID: serverGID)
        guard route.isValid else {
            throw TLProductError.invalidConfiguration(
                "the RDMA probe returned invalid endpoint identities")
        }
        return TLConnectionTransportProbeResult(access: access, rdmaRoute: route)
    }

    private static func decodeGID(_ text: String) -> Data? {
        let characters = Array(text.utf8)
        guard characters.count == 32,
              characters.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        var bytes = Data()
        for index in stride(from: 0, to: characters.count, by: 2) {
            let value = String(decoding: characters[index..<(index + 2)], as: UTF8.self)
            guard let byte = UInt8(value, radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }
}

enum TLDirectRDMADeviceProbeResult: Equatable, Sendable {
    case available(Set<String>)
    case unavailable

    var devicesForInitialSelection: Set<String> {
        guard case .available(let devices) = self else { return [] }
        return devices
    }

    func provesSelectedDeviceAbsent(_ selectedDevice: String) -> Bool {
        guard case .available(let devices) = self else { return false }
        return !devices.contains(selectedDevice)
    }
}

/// The RDMA devices this process can enumerate. The Agent installs an
/// in-process librdma enumeration at startup, since a child it spawned
/// would hold no RDMA entitlement once the Agent is sandboxed; a process
/// that installs none enumerates none.
/// One enumeration: the thread's result and when the enumeration began,
/// so a caller that joined one already in flight judges its freshness by
/// the enumeration's own start rather than its own.
private final class RotorFSEnumerationOutcome: @unchecked Sendable {
    let identifier = UUID()
    let startedAtNanoseconds: UInt64
    private let diagnostic: TLRDMADeviceEnumeration.DiagnosticHandler?
    private let lock = NSLock()
    private var devices: [String]??
    // When the thread began to run and when it stored its result, and
    // whether a caller has already found the enumeration stale or timed
    // out: the timeline that tells a stalled host from a wedged device.
    private var workerStartedAtNanoseconds: UInt64?
    private var workerCompletedAtNanoseconds: UInt64?
    private var callerGaveUp = false

    init(startedAtNanoseconds: UInt64,
         diagnostic: TLRDMADeviceEnumeration.DiagnosticHandler?) {
        self.startedAtNanoseconds = startedAtNanoseconds
        self.diagnostic = diagnostic
    }

    func record(_ event: TLRDMADeviceEnumeration.Diagnostic.Kind,
                requestedAtNanoseconds: UInt64? = nil, deviceCount: Int? = nil,
                hostGapNanoseconds: UInt64? = nil) {
        let observedAt = DispatchTime.now().uptimeNanoseconds
        let (workerStarted, workerCompleted, gaveUp) = lock.withLock {
            () -> (UInt64?, UInt64?, Bool) in
            switch event {
            case .workerStarted: workerStartedAtNanoseconds = observedAt
            case .stale, .timeout: callerGaveUp = true
            default: break
            }
            return (workerStartedAtNanoseconds, workerCompletedAtNanoseconds,
                    callerGaveUp)
        }
        diagnostic?(.init(
            kind: event, enumerationID: identifier,
            requestedAtNanoseconds: requestedAtNanoseconds,
            queuedAtNanoseconds: startedAtNanoseconds,
            observedAtNanoseconds: observedAt,
            deviceCount: deviceCount,
            workerStartedAtNanoseconds: workerStarted,
            workerCompletedAtNanoseconds: workerCompleted,
            hostGapNanoseconds: hostGapNanoseconds,
            callerGaveUp: gaveUp))
    }

    func store(_ value: [String]?) {
        let completedAt = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            devices = value
            workerCompletedAtNanoseconds = completedAt
        }
    }

    /// When the enumeration's thread began to run, nil until it has.
    var workerStarted: UInt64? {
        lock.withLock { workerStartedAtNanoseconds }
    }

    /// The result once the enumeration finished, or nil while it runs.
    func take() -> [String]?? {
        lock.withLock { devices }
    }
}

/// The local link an interface runs over, read from the system's own
/// interface types. It orders routes and names them; it authorizes
/// nothing.
enum RotorFSLocalLinkClassifier {
    /// The Thunderbolt bridge. SystemConfiguration does not type a bridge
    /// as Ethernet or IEEE 802.11 — the listener's own interface selection
    /// already special-cases it by name — so it is recognised by name
    /// here too. This mirrors RotorFSPeerControlConstants.bridgeInterface,
    /// which is outside this file's narrowest compile list; script/test.sh
    /// keeps the two spellings equal.
    static let bridgeInterface = "bridge0"

    /// How long one reading of the interface types stands. A Connect that
    /// classifies every route it holds reads the system once; a cable
    /// plugged in between two Connects is seen by the next.
    private static let freshnessSeconds: TimeInterval = 2

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: [String: RotorFSLinkClass]?
    nonisolated(unsafe) private static var cachedAtNanoseconds: UInt64 = 0

    /// The link the interface at this index runs over, or `.unknown` where
    /// the index is zero or names no interface this Mac still has.
    static func classify(interfaceIndex: UInt32) -> RotorFSLinkClass {
        guard interfaceIndex != 0 else { return .unknown }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(interfaceIndex, &name) != nil else {
            return .unknown
        }
        return classify(interfaceName: String(cString: name))
    }

    /// The name of the local interface that holds `address` — four bytes
    /// of IPv4 or sixteen of IPv6, in network order — or nil where no
    /// interface of this Mac does. A connected socket's local address
    /// names the one interface it is bound to, which is how a live
    /// connection is classified: a path can list every interface it
    /// could have used, and none of those is proof of the one it took.
    static func interfaceName(holdingAddress address: [UInt8]) -> String? {
        guard address.count == 4 || address.count == 16 else { return nil }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let socketAddress = entry.pointee.ifa_addr else { continue }
            let family = Int32(socketAddress.pointee.sa_family)
            let held: [UInt8]
            if family == AF_INET, address.count == 4 {
                held = socketAddress.withMemoryRebound(
                    to: sockaddr_in.self, capacity: 1
                ) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            } else if family == AF_INET6, address.count == 16 {
                held = socketAddress.withMemoryRebound(
                    to: sockaddr_in6.self, capacity: 1
                ) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
            } else {
                continue
            }
            if held == address { return String(cString: entry.pointee.ifa_name) }
        }
        return nil
    }

    /// The link this BSD interface name runs over. An interface the system
    /// types as neither Ethernet nor IEEE 802.11, and is not the bridge,
    /// has no name here: unknown is an answer, and it ranks last.
    static func classify(interfaceName: String) -> RotorFSLinkClass {
        classify(interfaceName: interfaceName,
                 activeRDMADevices: TLRDMADeviceEnumeration.identifiedThunderboltDevices(),
                 interfaceTypes: interfaceTypes())
    }

    static func classify(
        interfaceName: String, activeRDMADevices: Set<String>,
        interfaceTypes: [String: RotorFSLinkClass]
    ) -> RotorFSLinkClass {
        guard !interfaceName.isEmpty else { return .unknown }
        if interfaceName == bridgeInterface ||
            activeRDMADevices.contains("rdma_" + interfaceName) {
            return .thunderbolt
        }
        return interfaceTypes[interfaceName] ?? .unknown
    }

    /// The system's interface types, no older than the freshness bound.
    /// SystemConfiguration and registry metadata do not open RDMA devices,
    /// so the reading is taken under the lock: the racers of one Connect
    /// classify their routes at once, and only one asks the system.
    private static func interfaceTypes() -> [String: RotorFSLinkClass] {
        let bound = UInt64(freshnessSeconds * 1_000_000_000)
        return lock.withLock { () -> [String: RotorFSLinkClass] in
            let now = DispatchTime.now().uptimeNanoseconds
            if let cached, now &- cachedAtNanoseconds <= bound {
                return cached
            }
            let read = systemInterfaceTypes()
            cached = read
            cachedAtNanoseconds = now
            return read
        }
    }

    private static func systemInterfaceTypes() -> [String: RotorFSLinkClass] {
        let interfaces = SCNetworkInterfaceCopyAll()
        var result = [String: RotorFSLinkClass]()
        for index in 0..<CFArrayGetCount(interfaces) {
            let interface = unsafeBitCast(
                CFArrayGetValueAtIndex(interfaces, index),
                to: SCNetworkInterface.self)
            guard let name = SCNetworkInterfaceGetBSDName(interface),
                  let type = SCNetworkInterfaceGetInterfaceType(interface)
            else { continue }
            if CFEqual(type, kSCNetworkInterfaceTypeIEEE80211) {
                result[name as String] = .wifi
            } else if CFEqual(type, kSCNetworkInterfaceTypeEthernet) {
                result[name as String] = .ethernet
            }
        }
        // A registered Thunderbolt RDMA interface identifies the hardware
        // even before the first active-port probe. Read registry metadata;
        // classification must never open a device or wait on libibverbs.
        for name in registeredThunderboltInterfaces() {
            result[name] = .thunderbolt
        }
        return result
    }

    static func registeredThunderboltInterfaces() -> Set<String> {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("AppleThunderboltRDMAInterface"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var result = Set<String>()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var name = [CChar](repeating: 0, count: 128)
            guard IORegistryEntryGetName(service, &name) == KERN_SUCCESS else { continue }
            let device = String(cString: name)
            guard device.hasPrefix("rdma_en") else { continue }
            let interface = String(device.dropFirst(5))
            guard interface.count > 2,
                  interface.dropFirst(2).allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  if_nametoindex(interface) != 0 else { continue }
            result.insert(interface)
        }
        return result
    }
}

enum TLRDMADeviceEnumeration {
    /// The names of the Thunderbolt RDMA devices whose port is active, or
    /// nil when they cannot be enumerated.
    typealias Enumerator = @Sendable () -> [String]?
    typealias DiagnosticHandler = @Sendable (Diagnostic) -> Void

    struct Diagnostic: Sendable {
        enum Kind: String, Sendable {
            case requested, workerStarted = "worker_started", workerCompleted = "worker_completed"
            case available, unavailable, stale, cancelled, timeout
        }
        let kind: Kind
        let enumerationID: UUID
        let requestedAtNanoseconds: UInt64?
        let queuedAtNanoseconds: UInt64
        let observedAtNanoseconds: UInt64
        let deviceCount: Int?
        /// When the enumeration's thread began to run and when it returned,
        /// each nil until it has.
        let workerStartedAtNanoseconds: UInt64?
        let workerCompletedAtNanoseconds: UInt64?
        /// On a caller's outcome, the longest the host held that caller's
        /// wait (see `longestHostGapNanoseconds`).
        let hostGapNanoseconds: UInt64?
        /// Whether a caller had already found this enumeration stale or
        /// timed out when the event was recorded.
        let callerGaveUp: Bool
    }

    /// One completed enumeration and when it began.
    struct Result: Sendable {
        let devices: [String]
        let startedAtNanoseconds: UInt64
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: Enumerator?
    nonisolated(unsafe) private static var diagnosticHandler: DiagnosticHandler?
    nonisolated(unsafe) private static var identifiedInterfaces: [String: UInt32] = [:]

    /// An active RDMA port positively identifies its physical interface.
    /// Retain that identity while its BSD name/index still exists, including
    /// when the cable is unplugged. Classification never waits on libibverbs.
    static func identifiedThunderboltDevices() -> Set<String> {
        lock.withLock {
            Set(identifiedInterfaces.compactMap { name, index in
                name.withCString({ if_nametoindex($0) }) == index
                    ? "rdma_" + name : nil
            })
        }
    }
    /// The enumeration currently running, if any. librdma cannot be
    /// cancelled, so a wedged one is joined by later callers rather than
    /// joined by another thread beside it: a probe every few seconds
    /// would otherwise pile up stuck threads for as long as the device
    /// stays wedged.
    nonisolated(unsafe) private static var inFlight: RotorFSEnumerationOutcome?

    static func install(_ enumerator: Enumerator?) {
        lock.withLock {
            installed = enumerator
            identifiedInterfaces = [:]
        }
    }

    static func installDiagnosticHandler(_ handler: DiagnosticHandler?) {
        lock.withLock { diagnosticHandler = handler }
    }

    /// The active Thunderbolt devices under the probe budget. Every
    /// caller is bounded: libibverbs cannot be cancelled, so a wedged
    /// device would otherwise hold the Agent's discovery and proof work
    /// forever.
    static func activeThunderboltDevices() -> [String]? {
        boundedActiveThunderboltDevices(shouldStop: { false })?.devices
    }

    /// The enumeration, waited on for no longer than the probe budget and
    /// abandoned when a stop is requested or the budget passes. An
    /// abandoned enumeration keeps running, and the next caller waits on
    /// that one instead of starting another. However the wait ends,
    /// `measuredHostGap` is told the longest the host held it. `now` is the
    /// clock the budget and the result's age are read on; a test passes
    /// one that stands still.
    static func boundedActiveThunderboltDevices(
        shouldStop: () -> Bool,
        deadlineSeconds: TimeInterval = TLConnectionRelayInterruptionPolicy
            .maximumSynchronousRDMAProbeSeconds,
        measuredHostGap: (UInt64) -> Void = { _ in },
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) -> Result? {
        let requestedAt = now()
        let outcome = enumerationInFlight(now: now)
        outcome.record(.requested, requestedAtNanoseconds: requestedAt)
        let budgetNanoseconds = UInt64(deadlineSeconds * 1_000_000_000)
        let deadline = TLMonotonicTimePolicy.addingSaturated(
            budgetNanoseconds, to: now())
        var lastPolledAt = requestedAt
        var longestPollGap: UInt64 = 0
        func hostGap() -> UInt64 {
            longestHostGapNanoseconds(
                requestedAtNanoseconds: requestedAt,
                queuedAtNanoseconds: outcome.startedAtNanoseconds,
                workerStartedAtNanoseconds: outcome.workerStarted,
                longestPollGapNanoseconds: longestPollGap,
                observedAtNanoseconds: lastPolledAt)
        }
        defer { measuredHostGap(hostGap()) }
        while true {
            let polledAt = now()
            longestPollGap = max(
                longestPollGap,
                polledAt > lastPolledAt ? polledAt - lastPolledAt : 0)
            lastPolledAt = polledAt
            if let devices = outcome.take() {
                // A caller that joined an enumeration already running
                // waits only for the rest of it, so the result may be
                // older than this caller's budget.
                let takenAt = now()
                let age = takenAt > outcome.startedAtNanoseconds
                    ? takenAt - outcome.startedAtNanoseconds : 0
                guard age <= budgetNanoseconds else {
                    outcome.record(.stale, requestedAtNanoseconds: requestedAt,
                                   hostGapNanoseconds: hostGap())
                    return nil
                }
                outcome.record(devices == nil ? .unavailable : .available,
                               requestedAtNanoseconds: requestedAt,
                               deviceCount: devices?.count)
                return devices.map {
                    Result(
                        devices: $0,
                        startedAtNanoseconds: outcome.startedAtNanoseconds)
                }
            }
            if shouldStop() {
                outcome.record(.cancelled, requestedAtNanoseconds: requestedAt)
                return nil
            }
            if now() >= deadline {
                outcome.record(.timeout, requestedAtNanoseconds: requestedAt,
                               hostGapNanoseconds: hostGap())
                return nil
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// The longest the host held one caller's wait on an enumeration: the
    /// longest gap between two of the wait's polls, which run 10 ms apart,
    /// or how long the enumeration's thread was kept from running while
    /// this caller waited on it, whichever is longer. A wedged device shows
    /// in neither: it holds a thread that started on time, while the wait
    /// keeps polling.
    static func longestHostGapNanoseconds(
        requestedAtNanoseconds: UInt64, queuedAtNanoseconds: UInt64,
        workerStartedAtNanoseconds: UInt64?,
        longestPollGapNanoseconds: UInt64, observedAtNanoseconds: UInt64
    ) -> UInt64 {
        let waitingSince = max(requestedAtNanoseconds, queuedAtNanoseconds)
        let ranAt = workerStartedAtNanoseconds ?? observedAtNanoseconds
        return max(
            longestPollGapNanoseconds,
            ranAt > waitingSince ? ranAt - waitingSince : 0)
    }

    /// The running enumeration, or a new one on a thread of its own,
    /// begun at `now`.
    private static func enumerationInFlight(
        now: () -> UInt64
    ) -> RotorFSEnumerationOutcome {
        let (outcome, enumerator) = lock.withLock {
            () -> (RotorFSEnumerationOutcome, Enumerator?) in
            if let inFlight { return (inFlight, nil) }
            let started = RotorFSEnumerationOutcome(
                startedAtNanoseconds: now(),
                diagnostic: diagnosticHandler)
            inFlight = started
            return (started, installed ?? { nil })
        }
        guard let enumerator else { return outcome }
        let thread = Thread {
            outcome.record(.workerStarted)
            // The result is published before the slot is released, so a
            // caller that finds no enumeration in flight never starts a
            // second one beside a first that is still finishing.
            let devices = enumerator()
            lock.withLock {
                identifiedInterfaces = identifiedInterfaces.filter { name, index in
                    name.withCString({ if_nametoindex($0) }) == index
                }
                for device in devices ?? [] where device.hasPrefix("rdma_") {
                    let name = String(device.dropFirst("rdma_".count))
                    let index = name.withCString { if_nametoindex($0) }
                    if index != 0 { identifiedInterfaces[name] = index }
                }
            }
            outcome.store(devices)
            lock.withLock { if inFlight === outcome { inFlight = nil } }
            outcome.record(.workerCompleted, deviceCount: devices?.count)
        }
        thread.name = "RotorFS RDMA devices"
        thread.qualityOfService = .userInitiated
        thread.start()
        return outcome
    }
}

struct TLDirectConnectionProfile: Equatable, Sendable {
    private static let commandTimeoutSeconds =
        TLConnectionRelayInterruptionPolicy
            .maximumSuccessfulRDMAProbeSeconds
    private static let commandTerminationGraceSeconds =
        TLConnectionRelayInterruptionPolicy
            .maximumSynchronousRDMAProbeSeconds - commandTimeoutSeconds
    private static let maximumCommandOutputBytes = 1024 * 1024

    private enum CommandChildWait {
        case exited(Int32, observedAtNanoseconds: UInt64)
        case running
        case noLongerOwned
        case waitFailedWhileOwned
    }

    struct CommandOutputSample {
        let output: String
        let startedAtNanoseconds: UInt64
    }

    var address: String?
    var rdmaDevice: String?

    var isReady: Bool { address != nil && rdmaDevice != nil }

    static func detect() -> TLDirectConnectionProfile {
        let address = commandOutput("/usr/sbin/ipconfig", ["getifaddr", "bridge0"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TLDirectConnectionProfile(
            address: address.flatMap { try? TLProductStore.validatedAddress($0) },
            rdmaDevice: soleActiveRDMADevice(
                TLRDMADeviceEnumeration.activeThunderboltDevices() ?? []))
    }

    /// The one active device, or nil when there is none or more than one.
    static func soleActiveRDMADevice(_ devices: [String]) -> String? {
        devices.count == 1 ? devices[0] : nil
    }

    static func activeRDMADevices(in output: String) -> [String] {
        var currentDevice: String?
        var currentTransportIsThunderbolt = false
        var devices: [String] = []
        for line in output.split(whereSeparator: { $0.isNewline }) {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("hca_id:") {
                currentDevice = value.dropFirst("hca_id:".count)
                    .trimmingCharacters(in: .whitespaces)
                currentTransportIsThunderbolt = false
            } else if value.hasPrefix("transport:") {
                currentTransportIsThunderbolt = value.contains("Thunderbolt")
            } else if value.hasPrefix("state:") && value.contains("PORT_ACTIVE"),
                      currentTransportIsThunderbolt,
                      let currentDevice, !devices.contains(currentDevice) {
                devices.append(currentDevice)
            }
        }
        return devices
    }

    /// The active devices, read under the probe budget. A health monitor
    /// passes `measuredHostGap` to learn how long the host held the read.
    /// `now` is the clock the budget and the freshness are read on.
    static func detectActiveRDMADevices(
        shouldStop: () -> Bool = { false },
        measuredHostGap: (UInt64) -> Void = { _ in },
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) ->
        TLDirectRDMADeviceProbeResult {
        guard !shouldStop() else { return .unavailable }
        guard let enumeration = TLRDMADeviceEnumeration
                .boundedActiveThunderboltDevices(
                    shouldStop: shouldStop, measuredHostGap: measuredHostGap,
                    now: now)
        else { return .unavailable }
        return timedRDMADeviceProbeResult(
            devices: enumeration.devices,
            startedAtNanoseconds: enumeration.startedAtNanoseconds,
            observedAtNanoseconds: now)
    }

    /// An enumeration that took too long is no fresher than a stalled
    /// probe and is reported unavailable.
    static func timedRDMADeviceProbeResult(
        devices: [String], startedAtNanoseconds: UInt64,
        observedAtNanoseconds: () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) -> TLDirectRDMADeviceProbeResult {
        let devices = Set(devices)
        guard TLConnectionRelayInterruptionPolicy
                .successfulRDMAProbeIsFresh(
                    startedAtNanoseconds: startedAtNanoseconds,
                    observedAtNanoseconds: observedAtNanoseconds()) else {
            return .unavailable
        }
        return .available(devices)
    }

    static func commandOutput(
        _ executable: String, _ arguments: [String]
    ) -> String? {
        commandOutputSample(executable, arguments)?.output
    }

    static func commandOutputSample(
        _ executable: String, _ arguments: [String],
        shouldStop: () -> Bool = { false },
        timeoutSeconds: TimeInterval = commandTimeoutSeconds,
        requiresFreshDeviceSample: Bool = true
    ) -> CommandOutputSample? {
        guard !shouldStop(),
              FileManager.default.isExecutableFile(atPath: executable) else {
            return nil
        }
        var outputTemplate = Array(
            (NSTemporaryDirectory() + "rotorfs-command-output.XXXXXX").utf8CString)
        let outputDescriptor = mkstemp(&outputTemplate)
        guard outputDescriptor >= 0 else { return nil }
        let outputPath = String(cString: outputTemplate)
        guard unlink(outputPath) == 0 else {
            close(outputDescriptor)
            return nil
        }
        let outputHandle = FileHandle(
            fileDescriptor: outputDescriptor, closeOnDealloc: true)
        defer { try? outputHandle.close() }

        let startedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        let commandDeadlineNanoseconds =
            TLMonotonicTimePolicy.addingSaturated(
                TLMonotonicTimePolicy.nanoseconds(
                    for: timeoutSeconds),
                to: startedAtNanoseconds)
        guard let processIdentifier = spawnCommand(
            executable, arguments, outputDescriptor: outputDescriptor)
        else { return nil }

        let status: Int32
        switch waitForCommandChild(
            processIdentifier, until: commandDeadlineNanoseconds,
            shouldStop: shouldStop) {
        case .exited(
                let childStatus,
                observedAtNanoseconds: let observedAtNanoseconds):
            guard !shouldStop(), observedAtNanoseconds <= commandDeadlineNanoseconds,
                  !requiresFreshDeviceSample || TLConnectionRelayInterruptionPolicy
                    .successfulRDMAProbeIsFresh(
                        startedAtNanoseconds: startedAtNanoseconds,
                        observedAtNanoseconds: observedAtNanoseconds) else {
                return nil
            }
            status = childStatus
        case .noLongerOwned:
            return nil
        case .waitFailedWhileOwned:
            _ = Darwin.kill(processIdentifier, SIGKILL)
            reapCommandChildInBackground(processIdentifier)
            return nil
        case .running:
            // waitpid still owns the unreaped child here. Its PID cannot be
            // reused while this process sends TERM or KILL.
            _ = Darwin.kill(processIdentifier, SIGTERM)
            let terminationDeadlineNanoseconds =
                TLMonotonicTimePolicy.addingSaturated(
                    TLMonotonicTimePolicy.nanoseconds(
                        for: commandTerminationGraceSeconds),
                    to: DispatchTime.now().uptimeNanoseconds)
            switch waitForCommandChild(
                processIdentifier, until: terminationDeadlineNanoseconds) {
            case .exited, .noLongerOwned:
                return nil
            case .waitFailedWhileOwned:
                _ = Darwin.kill(processIdentifier, SIGKILL)
                reapCommandChildInBackground(processIdentifier)
                return nil
            case .running:
                _ = Darwin.kill(processIdentifier, SIGKILL)
                reapCommandChildInBackground(processIdentifier)
                return nil
            }
        }
        guard status & 0x7f == 0,
              (status >> 8) & 0xff == 0 else { return nil }
        var outputStatus = stat()
        guard fstat(outputDescriptor, &outputStatus) == 0,
              outputStatus.st_size <= maximumCommandOutputBytes else { return nil }
        do {
            try outputHandle.seek(toOffset: 0)
        } catch { return nil }
        guard let data = try? outputHandle.read(
            upToCount: maximumCommandOutputBytes) else { return nil }
        return CommandOutputSample(
            output: String(decoding: data, as: UTF8.self),
            startedAtNanoseconds: startedAtNanoseconds)
    }

    private static func spawnCommand(
        _ executable: String, _ arguments: [String],
        outputDescriptor: Int32
    ) -> pid_t? {
        guard Darwin.fcntl(
                outputDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            return nil
        }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard "/dev/null".withCString({
                posix_spawn_file_actions_addopen(
                    &actions, STDIN_FILENO, $0, O_RDONLY, 0)
            }) == 0,
            posix_spawn_file_actions_adddup2(
                &actions, outputDescriptor, STDOUT_FILENO) == 0,
            "/dev/null".withCString({
                posix_spawn_file_actions_addopen(
                    &actions, STDERR_FILENO, $0, O_WRONLY, 0)
            }) == 0 else {
            return nil
        }

        let values = [executable] + arguments
        let pointers: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) }
        guard pointers.allSatisfy({ $0 != nil }) else {
            pointers.forEach { free($0) }
            return nil
        }
        defer { pointers.forEach { free($0) } }
        var argv = pointers + [nil]
        let environmentValues = ProcessInfo.processInfo.environment.map {
            $0.key + "=" + $0.value
        }
        let environmentPointers: [UnsafeMutablePointer<CChar>?] =
            environmentValues.map { strdup($0) }
        guard environmentPointers.allSatisfy({ $0 != nil }) else {
            environmentPointers.forEach { free($0) }
            return nil
        }
        defer { environmentPointers.forEach { free($0) } }
        var environment = environmentPointers + [nil]
        var processIdentifier: pid_t = 0
        let code = executable.withCString { executablePath in
            argv.withUnsafeMutableBufferPointer { argumentBuffer in
                environment.withUnsafeMutableBufferPointer {
                        environmentBuffer in
                    posix_spawn(
                        &processIdentifier, executablePath, &actions, nil,
                        argumentBuffer.baseAddress!,
                        environmentBuffer.baseAddress!)
                }
            }
        }
        return code == 0 ? processIdentifier : nil
    }

    private static func waitForCommandChild(
        _ processIdentifier: pid_t, until deadlineNanoseconds: UInt64,
        shouldStop: () -> Bool = { false }
    ) -> CommandChildWait {
        while true {
            var status: Int32 = 0
            let result = Darwin.waitpid(processIdentifier, &status, WNOHANG)
            if result == processIdentifier {
                return .exited(
                    status,
                    observedAtNanoseconds:
                        DispatchTime.now().uptimeNanoseconds)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return errno == ECHILD
                    ? .noLongerOwned : .waitFailedWhileOwned
            }
            let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
            if shouldStop() || nowNanoseconds >= deadlineNanoseconds {
                return .running
            }
            let remainingMilliseconds = max(
                1,
                min(
                    5,
                    Int32((deadlineNanoseconds - nowNanoseconds) / 1_000_000)))
            _ = Darwin.poll(nil, 0, remainingMilliseconds)
        }
    }

    private static func reapCommandChildInBackground(
        _ processIdentifier: pid_t
    ) {
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while Darwin.waitpid(processIdentifier, &status, 0) < 0,
                  errno == EINTR { }
        }
    }
}

struct TLMountRecord: Equatable, Sendable {
    var source: String
    var fileSystemType: String
    var mountPoint: String
    var readOnly: Bool = false

    var isRotorFS: Bool {
        source.lowercased().hasPrefix("rotorfs://") ||
            fileSystemType.lowercased() == "rotorfs"
    }

    var connectionID: UUID? {
        let expectedScheme = "rotorfs"
        guard isRotorFS, let url = URL(string: source),
              url.scheme?.lowercased() == expectedScheme,
              url.host?.lowercased() == "connection" else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 1 else { return nil }
        return UUID(uuidString: components[0])
    }

    /// The credential broker session directory this volume was mounted
    /// with, read back out of the socket path its own mount URL carries.
    /// A mounted volume is the only thing that can still reach a kept
    /// directory — its module resolves that exact path on every poll — so
    /// this is what tells a directory a volume still stands on from one
    /// that outlived everything.
    var brokerSessionDirectoryName: String? {
        guard let socket = brokerSocketPath else { return nil }
        let name = ((socket as NSString).deletingLastPathComponent
            as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// The credential broker socket this volume's mount URL names, an
    /// absolute path, or nil when the URL names none.
    var brokerSocketPath: String? {
        guard isRotorFS, let url = URL(string: source),
              let query = URLComponents(
                url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let socket = query.first(
                where: { $0.name == "brokerSocket" })?.value,
              socket.hasPrefix("/") else { return nil }
        return socket
    }
}

enum TLMountInspection: Equatable, Sendable {
    case present(TLMountRecord)
    case absent
    case unavailable(String)
}

/// Decides whether a connected or resumed session should ask the Agent's
/// primary RDMA attachment to start its optional kernel read-ahead worker,
/// or returns the fixed diagnostic reason why it skipped.
enum RotorFSReadAheadStartGate {
    enum Decision: Equatable, Sendable {
        case start(TLMountRecord)
        case skip(reason: String)
    }

    static func decision(
        standingMount: TLMountInspection,
        transport: TLConnectionTransportSelection.Kind,
        preferenceEnabled: Bool
    ) -> Decision {
        guard case .present(let record) = standingMount else {
            return .skip(reason: "no_standing_mount")
        }
        guard transport == .rdma else {
            return .skip(reason: "not_rdma")
        }
        guard preferenceEnabled else {
            return .skip(reason: "disabled_in_settings")
        }
        return .start(record)
    }
}

enum TLConnectionMountMonitoringDecision: Equatable, Sendable {
    case exactMountPresent
    case mountDisappeared
    case inspectionUnavailable(String)
}

enum TLConnectionMountMonitoringPolicy {
    static func decide(
        inspection: TLMountInspection, connectionID: UUID
    ) -> TLConnectionMountMonitoringDecision {
        switch inspection {
        case .present(let mount)
            where mount.isRotorFS && mount.connectionID == connectionID:
            return .exactMountPresent
        case .present, .absent:
            return .mountDisappeared
        case .unavailable(let detail):
            return .inspectionUnavailable(detail)
        }
    }
}

enum TLConnectionFinalMountOutcomePolicy {
    static func outcome(
        inspection: TLMountInspection, connectionID: UUID
    ) -> RotorFSConnectionInterruptionMountOutcome {
        switch inspection {
        case .absent:
            return .exactAbsent
        case .present(let mount)
            where mount.isRotorFS && mount.connectionID == connectionID:
            return .exactPresent
        case .present, .unavailable:
            return .unproved
        }
    }
}

/// Whether a session still keeps the broker session directory it claimed.
///
/// The socket path inside that directory is the one the standing volume
/// was mounted with and no other, so a directory taken out from under a
/// volume that is still there strands it: nothing can hand its module a
/// credential again, and only an eject frees it. The claim is therefore
/// made where the volume becomes this session's to strand — the mount for
/// a connect, the adoption for a resume — before anything that can fail
/// has run, and a read of the mount table can only take it back, by
/// proving the volume gone: absent from the table, or replaced by a mount
/// that is not this connection's. A table RotorFS could not read proves
/// neither, so it keeps the directory, the same fail-closed rule the
/// monitoring policy follows.
enum TLSessionDirectoryClaimPolicy {
    /// Read against every mount this connection owns, wherever it stands.
    /// No exact mount at all is the proof; an unreadable table is not one.
    static func retainsClaimedDirectory(exactMounts: TLMountTable) -> Bool {
        switch exactMounts {
        case .unavailable:
            return true
        case .records(let records):
            return !records.isEmpty
        }
    }

    /// Read against the mount standing where the exact mount was found.
    /// Nothing mounted there, or another volume in its place, is the
    /// proof.
    static func retainsClaimedDirectory(
        inspection: TLMountInspection, connectionID: UUID
    ) -> Bool {
        switch TLConnectionMountMonitoringPolicy.decide(
            inspection: inspection, connectionID: connectionID
        ) {
        case .exactMountPresent, .inspectionUnavailable:
            return true
        case .mountDisappeared:
            return false
        }
    }
}

enum TLMountTable: Equatable, Sendable {
    case records([TLMountRecord])
    case unavailable(String)
}

enum TLMountSafety {
    static func mountTable() -> TLMountTable {
        // `getmntinfo` keeps ownership of one shared buffer and is not
        // thread-safe: another thread's call can free or overwrite it
        // while this one is still reading. RotorFS reads the mount table
        // from the supervisor queue and from every connection session, so
        // it takes the reentrant variant and frees its own buffer.
        var fileSystems: UnsafeMutablePointer<statfs>?
        errno = 0
        let count = getmntinfo_r_np(&fileSystems, MNT_NOWAIT)
        defer { if let fileSystems { free(fileSystems) } }
        guard count > 0, let fileSystems else {
            let reason = errno == 0
                ? "the mount table returned no records"
                : String(cString: strerror(errno))
            return .unavailable(
                "Could not inspect mounted folders: \(reason)")
        }
        var records: [TLMountRecord] = []
        records.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let information = fileSystems[index]
            var source = information.f_mntfromname
            var type = information.f_fstypename
            var point = information.f_mntonname
            records.append(TLMountRecord(
                source: string(from: &source),
                fileSystemType: string(from: &type),
                mountPoint: string(from: &point),
                readOnly: information.f_flags & UInt32(MNT_RDONLY) != 0))
        }
        return .records(records)
    }

    static func inspect(at path: String) -> TLMountInspection {
        switch mountTable() {
        case .unavailable(let detail):
            return .unavailable(detail)
        case .records(let records):
            return inspect(at: path, records: records)
        }
    }

    // Every mount record that carries this exact connection UUID, wherever
    // the system placed it. The saved configuration does not record mount
    // locations, so every read of where a connection's volume stands starts
    // here.
    static func findExactMounts(
        connectionID: UUID
    ) -> TLMountTable {
        switch mountTable() {
        case .unavailable(let detail):
            return .unavailable(detail)
        case .records(let records):
            return .records(records.filter {
                $0.isRotorFS && $0.connectionID == connectionID
            })
        }
    }

    static func inspect(
        at path: String, records: [TLMountRecord]?
    ) -> TLMountInspection {
        guard let records else {
            return .unavailable("Could not inspect mounted folders.")
        }
        let requested = comparisonPath(path)
        if let record = records.first(where: {
            requested == comparisonPath($0.mountPoint)
        }) {
            return .present(record)
        }
        return .absent
    }

    /// The spelling two names of one mount point share. It asks the file
    /// system about the parent only, never about the mount point: a volume
    /// answers an `lstat` of the place it is mounted at, and a RotorFS
    /// volume that is being handed over answers nothing until the session
    /// that makes this comparison has resumed. Told nothing,
    /// `URL(fileURLWithPath:)` makes that `lstat` to learn whether the path
    /// is a directory, and the resume then waits out the volume's hold.
    static func comparisonPath(_ path: String) -> String {
        let requested = URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
        let parent = requested.deletingLastPathComponent()
            .resolvingSymlinksInPath()
        return parent.appendingPathComponent(
            requested.lastPathComponent, isDirectory: true)
            .standardizedFileURL.path
    }

    /// The exact-mount proof, made from a table read the caller already
    /// holds. The read is passed in rather than taken here because what a
    /// resumed session does with the directory it adopted is decided from
    /// the same read: two reads could disagree, and the one that decided
    /// the directory's fate must be the one that proved the volume.
    static func requireRotorFSMount(
        inspection: TLMountInspection, connectionID: UUID
    ) throws -> TLMountRecord {
        guard case .present(let record) = inspection else {
            if case .unavailable(let detail) = inspection {
                throw TLProductError.system(detail)
            }
            throw TLProductError.invalidConfiguration(
                "the exact RotorFS connection is not mounted at this location")
        }
        guard record.isRotorFS, record.connectionID == connectionID else {
            throw TLProductError.invalidConfiguration(
                "the exact RotorFS connection is not mounted at this location")
        }
        return record
    }

    private static func string<T>(from value: inout T) -> String {
        withUnsafePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
                String(cString: $0)
            }
        }
    }
}

/// The volume fence both halves of a trust stand behind. It is one
/// question about the durable configuration and the live mount table, so
/// it sits beside the mount readers rather than inside either half's
/// workflow: the Mac that presses Trust asks it before it opens the
/// control client, and the Mac that answers a request asks it before it
/// clears the mark.
enum TLPeerTrustVolumeFence {
    /// Refuses a new trust epoch to a Mac whose previous, revoked epoch
    /// still holds a saved connection with a mounted volume. `mounts`
    /// answers for one connection at a time, and is asked only once a
    /// revoked or revoking epoch of this peer still owns connections, so
    /// the ordinary trust reads no mount table at all. An unreadable table
    /// fails the verb the way every other RotorFS mount question does,
    /// rather than reading silence as an ejected volume.
    ///
    /// The refusal exists because the leftover volume makes the RDMA peer
    /// proof fail, so it belongs to the epoch that runs one. A Mac this Mac
    /// already trusts runs none: the trust head reuses that active epoch
    /// and goes straight to the contact record, so trusting again there —
    /// the Trust the sheet offers after a `Retry`, or a resume — must keep
    /// working however many revoked epochs still hold mounted volumes. The
    /// reuse is recognized exactly as the head recognizes it: one
    /// non-revoked epoch for this Mac, and it is active. Anything else is
    /// an epoch about to be prepared and proved, and the refusal applies.
    /// The active epoch's own connections were never in scope either: an
    /// active epoch whose volume is mounted is the ordinary resume. A
    /// request waiting for an answer here is such an epoch too — it is
    /// `prepared`, so it is counted as non-revoked and the single-active
    /// reuse never covers it — which is what makes the responder's
    /// approval refuse on the same terms as the requester's press.
    static func requirePreviousVolumeEjected(
        in configuration: TLProductConfiguration,
        peerFingerprint: TLSPKIFingerprint,
        mounts: (UUID) -> TLMountTable
    ) throws {
        let currentTrusts = configuration.peerTrusts.filter {
            $0.fingerprint == peerFingerprint && $0.state != .revoked
        }
        if currentTrusts.count == 1, currentTrusts[0].state == .active {
            return
        }
        let previousTrustIDs = Set(
            configuration.peerTrusts.filter {
                $0.fingerprint == peerFingerprint &&
                    ($0.state == .revoked || $0.state == .revoking)
            }.map(\.id))
        guard !previousTrustIDs.isEmpty else { return }
        for connection in configuration.connections
        where previousTrustIDs.contains(connection.peerTrustID) {
            switch mounts(connection.id) {
            case .records(let records) where !records.isEmpty:
                // One volume per sentence, the first in the store's own
                // order, so the refusal is the same on every attempt;
                // ejecting them one at a time converges.
                throw RotorFSPeerTrustPreviousVolumeMounted(
                    volumeName: connection.cachedShareName)
            case .records:
                continue
            case .unavailable(let detail):
                throw TLProductError.system(detail)
            }
        }
    }
}

/// Serves the mount's credential requests until fskitd answers it. The
/// session gives up waiting at `totalTimeoutSeconds`: once its broker
/// stops answering, the extension's own socket timeout ends the request,
/// so the caller's wait for fskitd's answer is bounded as well. `now` is
/// the clock both budgets are read on; only tests pass one.
func TLServeMountCredentialRequests(
    mountIsRunning: () -> Bool,
    stopRequested: () -> Bool,
    initialTimeoutSeconds: TimeInterval = 15,
    totalTimeoutSeconds: TimeInterval,
    now: () -> Date = Date.init,
    servePending: (_ deadline: Date) throws -> Bool
) throws {
    let started = now()
    let initialDeadline = started.addingTimeInterval(initialTimeoutSeconds)
    let totalDeadline = started.addingTimeInterval(totalTimeoutSeconds)
    var servedInitialRequest = false
    while mountIsRunning() && !stopRequested() {
        if !servedInitialRequest && now() >= initialDeadline {
            throw TLProductError.system(
                "The filesystem extension did not request credentials.")
        }
        if now() >= totalDeadline {
            throw TLProductError.system(
                "The volume did not finish mounting in time.")
        }
        do {
            servedInitialRequest = try servePending(totalDeadline) ||
                servedInitialRequest
        } catch {
            // A pass the deadline cut short answers with the deadline,
            // not with whatever it was in the middle of.
            if !stopRequested() && now() >= totalDeadline {
                throw TLProductError.system(
                    "The volume did not finish mounting in time.")
            }
            throw error
        }
    }
    if stopRequested() {
        throw TLProductError.system("The connection was stopped while mounting.")
    }
    if !servedInitialRequest {
        throw TLProductError.system(
            "The filesystem extension did not request credentials.")
    }
}

func TLWaitForConnectionTelemetryAcquisition(
    from descriptor: Int32,
    timeoutNanoseconds: UInt64,
    stopRequested: () -> Bool
) throws -> UInt8 {
    let pollIntervalNanoseconds: UInt64 = 50_000_000

    func monotonicNanoseconds() throws -> UInt64 {
        var time = timespec()
        guard clock_gettime(CLOCK_MONOTONIC, &time) == 0 else {
            throw TLProductError.system(
                "Could not read the connection telemetry acquisition deadline: " +
                    String(cString: strerror(errno)))
        }
        return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
    }

    let started = try monotonicNanoseconds()
    let (candidateDeadline, overflow) = started.addingReportingOverflow(
        timeoutNanoseconds)
    let deadline = overflow ? UInt64.max : candidateDeadline
    while true {
        if stopRequested() {
            throw TLProductError.system(
                "The connection was stopped before the RotorFS Agent acknowledged telemetry acquisition.")
        }
        let now = try monotonicNanoseconds()
        guard now < deadline else {
            throw TLProductError.system(
                "The RotorFS Agent did not acknowledge connection telemetry acquisition before the deadline.")
        }
        let remaining = deadline - now
        let interval = min(remaining, pollIntervalNanoseconds)
        let pollMilliseconds = Int32(max(
            1, (interval + 999_999) / 1_000_000))
        var readiness = pollfd(
            fd: descriptor, events: Int16(POLLIN), revents: 0)
        let pollResult = Darwin.poll(&readiness, 1, pollMilliseconds)
        if pollResult < 0 {
            if errno == EINTR {
                if stopRequested() {
                    throw TLProductError.system(
                        "The connection was stopped before the RotorFS Agent acknowledged telemetry acquisition.")
                }
                continue
            }
            throw TLProductError.system(
                "Connection telemetry acquisition polling failed: " +
                    String(cString: strerror(errno)))
        }
        if stopRequested() {
            throw TLProductError.system(
                "The connection was stopped before the RotorFS Agent acknowledged telemetry acquisition.")
        }
        if pollResult == 0 { continue }
        guard readiness.revents & Int16(POLLIN) != 0 else {
            throw TLProductError.system(
                "The RotorFS Agent closed the connection telemetry acquisition channel.")
        }

        var response: UInt8 = 0
        while true {
            let readResult = withUnsafeMutableBytes(of: &response) { buffer in
                Darwin.read(descriptor, buffer.baseAddress, 1)
            }
            if readResult < 0, errno == EINTR {
                if stopRequested() {
                    throw TLProductError.system(
                        "The connection was stopped before the RotorFS Agent acknowledged telemetry acquisition.")
                }
                continue
            }
            guard readResult == 1 else {
                let detail = readResult == 0
                    ? "The RotorFS Agent closed the connection telemetry acquisition channel."
                    : "Could not read the connection telemetry acquisition acknowledgement: \(String(cString: strerror(errno)))"
                throw TLProductError.system(detail)
            }
            return response
        }
    }
}

/// What the mounted folder's module made of the one credential a resume
/// handed it, as it reports it on the broker socket. Its raw values are
/// literals, as raw values must be; TLProductCoreTests holds each to its
/// `TLConnectionBrokerResumeOutcome` constant in
/// Core/RotorFSCore.h.
///
/// The handoff proves only that the credential reached the module and the
/// relay is up. The rebind that follows is a pinned handshake against the
/// peer, and it can be refused — a share renamed or moved to another
/// identity, a write grant withdrawn, a route that will not come up —
/// leaving the module failed, answering `EIO`, and still polling. A resume
/// that announced ready on the handoff alone would have told the person
/// the folder was back at the moment it was not, so the ready waits for
/// this.
enum TLCredentialBrokerResumeOutcome: UInt32, Sendable {
    case resumed = 0
    case identityMismatch = 1
    case readOnlyDowngrade = 2
    case transportFailure = 3

    /// The sentence a refused resume carries into the row, or nil for the
    /// one outcome that is not a refusal.
    var refusalDetail: String? {
        switch self {
        case .resumed:
            return nil
        case .identityMismatch:
            return "The mounted folder refused the reconnect: the peer no longer serves it under the same identity. Eject it in Finder, then connect again."
        case .readOnlyDowngrade:
            return "The mounted folder refused the reconnect: the peer no longer grants write access to it. Eject it in Finder, then connect again."
        case .transportFailure:
            return "The mounted folder could not re-establish its session with the peer."
        }
    }

    /// Whether the refusal holds for every later resume of this volume:
    /// the module checked the peer's answer against what the volume was
    /// mounted with, and only an eject and a new Connect can change that.
    /// A transport failure is not one: the route may come back.
    var refusesEveryResume: Bool {
        self == .identityMismatch || self == .readOnlyDowngrade
    }
}

/// Outer software allowances for the two resume waits. The report follows
/// the entire serial lane family, not just the primary credential handoff.
/// These do not interrupt a blocked local RDMA driver call or turn socket
/// timeouts on partial I/O into a strict bound on driver/peer completion.
struct TLConnectionResumeTimingPolicy: Sendable {
    static let credentialRequestWaitSeconds: TimeInterval = 10
    let reportWaitSeconds: TimeInterval

    init(laneCount: Int, metadataControl: Bool = false, writeLaneCount: Int = 0) {
        let lanes = min(4, max(1, laneCount))
        let writers = min(4, max(0, writeLaneCount))
        // Each lane permits a 10 s hello write, a 10 s config read and
        // the shared 10 s peer/GID/challenge phase. Each auxiliary also
        // requests a credential over a fresh local socket (10 s write +
        // 10 s read); its pinned TLS handshake is inside that read wait.
        // Keep five seconds for delivering the final module report.
        // A metadata sibling has a credential exchange and hello/config, but
        // no RDMA peer/challenge phase and no data-lane slot.
        // A write lane has what an auxiliary read lane has: a credential
        // exchange, then its hello, its config and the attach's wait.
        reportWaitSeconds = 5 + TimeInterval(30 * lanes + 20 * (lanes - 1)
            + 50 * writers
            + (metadataControl ? 40 : 0))
    }

    static func credentialRequestDeadline(startingAt now: UInt64) -> UInt64 {
        TLMonotonicTimePolicy.addingSaturated(
            TLMonotonicTimePolicy.nanoseconds(
                for: credentialRequestWaitSeconds), to: now)
    }

    func reportDeadline(startingAt now: UInt64) -> UInt64 {
        TLMonotonicTimePolicy.addingSaturated(
            TLMonotonicTimePolicy.nanoseconds(for: reportWaitSeconds), to: now)
    }
}

struct TLCredentialBrokerRequestLifecycle: Sendable {
    enum Request: Equatable, Sendable {
        case credential
        case mountedCredential(TLShareAccess)
        case terminal
        case resumeReport(TLCredentialBrokerResumeOutcome)
        /// The mounted volume's standing request to hear of a handover.
        case handoverNotice
    }

    enum Decision: Equatable, Sendable {
        case acquireCredential
        case rejectCredential
        case acceptTerminal
        case acceptResumeReport
        case rejectResumeReport
        case acceptHandoverNotice
    }

    private enum State: Equatable, Sendable {
        /// A broker that no session has armed: the connection kept it
        /// across an interruption so the socket path in the module's mount
        /// URL stays valid, and the module may poll it as often as it
        /// likes. Every credential request is refused from here, which is
        /// what makes "no reconnect without a press" true of the
        /// mechanism rather than of the timing.
        case unarmed
        case awaitingCredential
        case credentialInFlight
        /// A resume's credential is relayed and the module is rebinding on
        /// it. This is the one state that owes the resuming session an
        /// answer, and the only one a resume report is taken in.
        case awaitingResumeReport
        /// The module has answered for the resume's credential, either
        /// way. Nothing more is served: the session that armed this broker
        /// goes ready on that answer or fails on it, and both let the
        /// broker go.
        case resumeReported
        case active
        case terminal
    }

    private var state: State
    /// Set by `rearmForResume()`: the one credential this lifecycle serves
    /// is a resume's, so the module owes a report on what it made of it. A
    /// module that has never had a session fail sends none, which is why a
    /// report outside a resume handoff is refused rather than believed.
    private var servesResume = false

    init(armed: Bool = true) {
        state = armed ? .awaitingCredential : .unarmed
    }

    var isArmed: Bool { state == .awaitingCredential }

    /// True once a resume's credential has been handed over, whether or
    /// not the module has answered for it yet.
    var servedResumeCredential: Bool {
        state == .awaitingResumeReport || state == .resumeReported
    }

    mutating func begin(_ request: Request) -> Decision {
        switch request {
        case .handoverNotice:
            // A request to be told something later, which changes nothing
            // of what this broker serves now.
            return .acceptHandoverNotice
        case .terminal:
            state = .terminal
            return .acceptTerminal
        case .resumeReport:
            guard state == .awaitingResumeReport else {
                return .rejectResumeReport
            }
            state = .resumeReported
            return .acceptResumeReport
        case .credential, .mountedCredential:
            guard state == .awaitingCredential else {
                return .rejectCredential
            }
            state = .credentialInFlight
            return .acquireCredential
        }
    }

    mutating func finishCredentialHandoff(succeeded: Bool) {
        guard state == .credentialInFlight else { return }
        guard succeeded else {
            state = .awaitingCredential
            return
        }
        state = servesResume ? .awaitingResumeReport : .active
    }

    /// Arms the lifecycle for the one credential a resuming session hands
    /// over, and only out of `unarmed` — the state a broker that adopted a
    /// kept directory is born in.
    ///
    /// One-shot in the type rather than in the call site: a lifecycle that
    /// is serving a credential, or has already served one, refuses to be
    /// armed again, so "one credential per press" does not rest on there
    /// being exactly one caller. A later press does not re-arm the broker
    /// that served the last resume; it adopts the connection's kept
    /// directory into a fresh broker of its own, which starts unarmed and
    /// takes its arm here.
    @discardableResult
    mutating func rearmForResume() -> Bool {
        guard state == .unarmed else { return false }
        state = .awaitingCredential
        servesResume = true
        return true
    }
}

struct TLCredentialBrokerDrainResult: Sendable {
    let state: TLCredentialBrokerDrainState
    let failureDetail: String?
}

/// What the mounted volume answered when its session asked it to hand over.
enum TLCredentialBrokerHandoverAnswer: Equatable, Sendable {
    /// Every operation admitted before the notice ran and every buffered
    /// write went out on this session, which the volume has let go of: the
    /// session may end, and the volume holds what comes next until a resume
    /// takes it over.
    case drained
    /// The volume could not hand over, and keeps this session: one that
    /// was stopping, or whose session had already failed.
    case refused
    /// No answer: no volume asked to hear of a handover, the request ended,
    /// or its answer did not come in time. Nothing was handed over that
    /// this session knows of.
    case unavailable
}

private enum TLCredentialBrokerClientRequestError: LocalizedError {
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let detail): return detail
        }
    }
}

/// A client that is gone before there is anything to answer it with. It is
/// not a request and not a rejection: the startup sweep tests whether a
/// session directory's socket still has a listener by connecting to it and
/// closing without a byte, and a module whose wait for a credential ran out
/// closes with its request still buffered behind it. A broker that is
/// serving a live connection answers either one by forgetting it rather
/// than by failing the session it is in the middle of.
struct TLCredentialBrokerDepartedClient: Error {}

/// The RotorFS App Group container: the one location the App, the
/// sandboxed Agent, and the FSKit extension all reach, so it holds
/// everything more than one process reads (the configuration, its locks
/// and the credential broker roots).
enum RotorFSGroupContainer {
    static let infoKey = "RotorFSIPCApplicationGroup"

    /// The container, `ROTORFS_GROUP_CONTAINER` when set, or nil for a
    /// process without the App Group (an unsigned tool).
    static func url(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> URL? {
        if let override = environment["ROTORFS_GROUP_CONTAINER"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        guard let identifier = bundle.object(
            forInfoDictionaryKey: infoKey) as? String,
              !identifier.isEmpty else { return nil }
        return fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: identifier)
    }
}

/// The names of the regions of shared memory the Agent creates for RDMA
/// data lanes and each lane's extension maps.
///
/// A sandboxed process may only create or open a shared memory object named
/// one of its App Groups, a slash and the object's own name, so a build
/// whose bundle names the shared-memory group (`RotorFSSharedMemoryGroup`)
/// names a region `<group>/<random>`. A build that names none is unsigned
/// and not sandboxed, and names a region `/rotorfs-<random>`. Either way the
/// random part fills the name to the most a name may hold, from an alphabet
/// of lower-case letters and digits: 12 characters after the group with its
/// 10-character team prefix, 22 after `/rotorfs-`.
enum TLLinkRegionName {
    /// The most bytes a region's name holds before its terminator.
    static let maximumBytes = Int(TLRegionNameBytes)
    /// What a name begins with in a build that names no group.
    static let unsandboxedPrefix = "/rotorfs-"
    /// The fewest random characters a name ends with: a group that leaves
    /// room for fewer names no region.
    static let minimumRandomCharacters = 8
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8)

    /// What every region name of a build with `group` begins with.
    static func prefix(group: String?) -> String {
        group.map { $0 + "/" } ?? unsandboxedPrefix
    }

    /// A fresh name for a build with `group`, or nil when the group leaves
    /// no room for the random part.
    static func make(
        group: String? = RotorFSSharedMemoryGroup.identifier()
    ) -> String? {
        let prefix = prefix(group: group)
        let room = maximumBytes - prefix.utf8.count
        guard room >= minimumRandomCharacters, !prefix.utf8.contains(0) else {
            return nil
        }
        var generator = SystemRandomNumberGenerator()
        let random = (0..<room).map { _ in
            alphabet[Int(generator.next(upperBound: UInt(alphabet.count)))]
        }
        return prefix + String(decoding: random, as: UTF8.self)
    }

    /// Whether `name` is one `make` could have returned for `group`.
    static func isName(_ name: String, group: String?) -> Bool {
        let prefix = prefix(group: group)
        guard name.utf8.count == maximumBytes, name.hasPrefix(prefix) else {
            return false
        }
        let random = name.utf8.dropFirst(prefix.utf8.count)
        return random.count >= minimumRandomCharacters &&
            random.allSatisfy(alphabet.contains)
    }
}

/// The record of the region names a broker's session directory answers for:
/// the file `r` in it, one name a line.
///
/// Rust unlinks a region's name once the lane's extension has attached, or
/// when the lane's attachment is let go. An Agent that ends between creating
/// a region and that moment leaves the name behind, and nothing can list the
/// names of shared memory objects. So a name is recorded here before its
/// region is created and taken off the record once its lane's relay has
/// ended, and whoever removes or sweeps the directory unlinks the names it
/// still records (`TLCredentialBroker.sweepOrphanedSessionDirectories`).
enum TLLinkRegionRecord {
    static let fileName = "r"
    /// The file a record is written to before it takes the record's name
    /// (`write`). An Agent that ends between the two leaves it behind. It
    /// is never read: the record beside it is still whole.
    static let temporaryFileName = fileName + ".new"
    /// The record is small: a broker holds one region, and two for the
    /// moment a resume's lane replaces the lane before it.
    private static let maximumBytes = 4_096
    private static let lock = NSLock()

    static func path(inDirectory directory: String) -> String {
        directory + "/" + fileName
    }

    /// The names the directory's record holds, as this build with `group`
    /// could have written them; anything else in the file is ignored.
    static func names(
        inDirectory directory: String,
        group: String? = RotorFSSharedMemoryGroup.identifier()
    ) -> [String] {
        lock.withLock { read(directory) }.filter {
            TLLinkRegionName.isName($0, group: group)
        }
    }

    /// Adds `name` to the directory's record.
    static func add(_ name: String, inDirectory directory: String) throws {
        try lock.withLock {
            var names = read(directory)
            if !names.contains(name) { names.append(name) }
            try write(names, directory)
        }
    }

    /// Takes `name` off the directory's record, and the file with its last
    /// name. A directory that is gone has no record to change.
    static func remove(_ name: String, inDirectory directory: String) {
        lock.withLock {
            let names = read(directory)
            guard names.contains(name) else { return }
            try? write(names.filter { $0 != name }, directory)
        }
    }

    /// Unlinks every region name the directory's record holds, then the
    /// record, and answers the names it held. A name whose region is already
    /// unlinked is no failure: Rust unlinks it first whenever it can.
    @discardableResult
    static func unlinkRecordedNames(
        inDirectory directory: String,
        group: String? = RotorFSSharedMemoryGroup.identifier()
    ) -> [String] {
        let recorded = names(inDirectory: directory, group: group)
        for name in recorded { _ = name.withCString { shm_unlink($0) } }
        lock.withLock { _ = Darwin.unlink(path(inDirectory: directory)) }
        return recorded
    }

    private static func read(_ directory: String) -> [String] {
        let path = path(inDirectory: directory)
        var status = stat()
        // The record is this user's own regular file, and nothing else is
        // read as one.
        guard Darwin.lstat(path, &status) == 0,
              status.st_uid == geteuid(),
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size <= off_t(maximumBytes),
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    private static func write(_ names: [String], _ directory: String) throws {
        let path = path(inDirectory: directory)
        guard !names.isEmpty else {
            _ = Darwin.unlink(path)
            return
        }
        let text = names.joined(separator: "\n") + "\n"
        // Written whole to a file beside it and renamed, so a record is
        // never read half written.
        let temporary = directory + "/" + temporaryFileName
        let descriptor = Darwin.open(
            temporary, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
            0o600)
        guard descriptor >= 0 else {
            throw TLProductError.system(
                "Could not record a shared region's name: \(String(cString: strerror(errno)))")
        }
        let bytes = Array(text.utf8)
        let written = bytes.withUnsafeBytes {
            Darwin.write(descriptor, $0.baseAddress, $0.count)
        }
        let saved = errno
        Darwin.close(descriptor)
        guard written == bytes.count, Darwin.rename(temporary, path) == 0 else {
            let failure = written == bytes.count ? errno : saved
            _ = Darwin.unlink(temporary)
            throw TLProductError.system(
                "Could not record a shared region's name: \(String(cString: strerror(failure)))")
        }
    }
}

/// A Rust engine's stop flag, which the engine polls for as long as this
/// object lives. Only `request` writes it once it is initialized, and
/// atomically.
final class TLEngineStopFlag: @unchecked Sendable {
    private let flag: UnsafeMutablePointer<Int32>

    init() {
        flag = .allocate(capacity: 1)
        flag.initialize(to: 0)
    }

    deinit {
        flag.deinitialize(count: 1)
        flag.deallocate()
    }

    /// The flag as a Rust configuration names it.
    var pointer: OpaquePointer { OpaquePointer(flag) }

    /// Sets the flag. Safe from any thread, and idempotent.
    func request() { RotorFSHelperRequestStop(pointer) }
}

/// How long a broker may take over one credential request, from the moment
/// it accepts the module's connection.
///
/// The module asks for a credential once and waits 10 s for the answer
/// (`CoreRust/src/control.rs`, `SOCKET_TIMEOUT_SECONDS`). An answer that
/// comes later finds nobody: the mount or the resume that asked has failed.
/// What FSKit itself allows a mount is not known, so the module's wait is
/// not made longer, and the broker's work is bounded instead. A lane's own
/// connect takes 2 s at most (`TLRouteProbePolicy.connectTimeoutSeconds`),
/// and its attach to the Agent's link ends by the request's deadline
/// (`RotorFSLinkConfig.deadline`), whatever it waits for: a link hello's
/// connect and proof, another folder's attach that makes the same link, or
/// the link a peer brings when both Macs asked at once. An attach that
/// reaches the deadline fails with `ETIMEDOUT`, as a lane's connection
/// fails, and the session resumes it.
enum TLCredentialAnswerPolicy {
    /// What a broker's work on one request may take, in seconds: under the
    /// module's 10 s, with room for the answer to be written and read.
    static let budgetSeconds: Double = 8

    /// The raw monotonic clock, in seconds: the clock the core's deadlines
    /// are times of.
    static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    /// The time of that clock by which a request accepted at `accepted` is
    /// answered.
    static func deadline(acceptedAt accepted: Double) -> Double {
        accepted + budgetSeconds
    }
}

/// One RDMA data lane's attachment to the Agent's link, as a broker asks
/// for it (`RotorFSLinkConfig`): the peer and the route, the share whose
/// port the link hello goes to, the identity the hello's TLS channel
/// presents, the name of the lane's region, and the time of the raw
/// monotonic clock, in seconds, by which the attach's waits end.
struct TLLinkAttachRequest {
    let address: String
    let port: UInt16
    let device: String
    /// The fingerprint the session pins: 64 hexadecimal digits.
    let peerFingerprint: String
    let localGID: Data
    let remoteGID: Data
    let trustID: UUID
    let shareID: UUID
    let regionName: String
    let identity: SecIdentity
    let deadline: Double
    /// The attachment is a write lane's (`RotorFSLinkAttachWriter`): its
    /// channel opens writes only, on the link its folder's read lane on
    /// the same route is on.
    let writes: Bool
}

/// How a session's brokers reach the Agent's links: `attach` is
/// `RotorFSLinkAttach`, or for a write lane `RotorFSLinkAttachWriter`, over
/// the Agent's authenticated channels and its
/// session's stop flag, and answers 0 with the attachment or an errno with
/// none. It runs on the calling thread and blocks until the request's
/// deadline at the longest: `ETIMEDOUT` is an attach that reached it.
struct TLAgentLinks: Sendable {
    let attach: @Sendable (TLLinkAttachRequest) -> (
        code: Int32, attachment: RotorFSLinkAttachment
    )

    /// What a refused attach fails its lane's request with. ENOMEM is the
    /// port's refusal of the link's queue pair, and nothing else
    /// (`RotorFSLinkAttach`): other apps hold the queue pairs the port
    /// gives, and the session answers by connecting the folder over a
    /// slower route. Any other errno fails as the lane's own connection
    /// does.
    static func failure(code: Int32) -> Error {
        if code == ENOMEM {
            return RotorFSQueuePairsUnavailable(step: .attach)
        }
        return TLPinnedTLSError.connection(
            "the RDMA link could not be made: " +
                String(cString: strerror(code == 0 ? EIO : code)))
    }

    init(
        _ attach: @escaping @Sendable (TLLinkAttachRequest) -> (
            code: Int32, attachment: RotorFSLinkAttachment
        )
    ) {
        self.attach = attach
    }
}

/// One RDMA data lane's place on the Agent's link: the attachment
/// `RotorFSLinkAttach` handed out, and what the lane's credential says of
/// it. `detach` gives the attachment back exactly once, whoever calls it
/// first, and takes the region's name off its broker's record; the last
/// owner's release detaches one nobody did.
final class TLBrokerLinkFolder: @unchecked Sendable {
    let regionName: String
    let regionBytes: UInt64
    let linkID: [UInt8]
    private let recordDirectory: String
    private let lock = NSLock()
    private var folder: OpaquePointer?

    init(
        attachment: RotorFSLinkAttachment, regionName: String,
        recordDirectory: String
    ) {
        folder = attachment.folder
        self.regionName = regionName
        regionBytes = attachment.regionBytes
        linkID = withUnsafeBytes(of: attachment.linkID) { Array($0) }
        self.recordDirectory = recordDirectory
    }

    /// The attachment, for the relay that takes a reference of its own, or
    /// nil once it was detached. The caller keeps this object through its
    /// use of the pointer.
    func withAttachment<Result>(_ body: (OpaquePointer?) -> Result) -> Result {
        lock.withLock { body(folder) }
    }

    func detach() {
        let taken = lock.withLock { () -> OpaquePointer? in
            defer { folder = nil }
            return folder
        }
        guard let taken else { return }
        // Waits for the link's thread, and unlinks the region's name if it
        // still was linked: the record can let it go.
        RotorFSLinkDetach(taken)
        TLLinkRegionRecord.remove(regionName, inDirectory: recordDirectory)
    }

    deinit { detach() }
}

/// The App Group whose suite holds the user's read-ahead setting, read once
/// from the hosting bundle's Info.plist so the detached kernel read-ahead
/// worker can poll `RotorFSReadAheadPreference` without capturing any
/// per-session pointer whose lifetime could end before the worker exits.
private let rotorFSReadAheadApplicationGroup: String? = Bundle.main.object(
    forInfoDictionaryKey: RotorFSNotificationPreference.applicationGroupInfoDictionaryKey
) as? String

/// Contextless C callback for `RotorFSLinkStartAdvice`: reads the user's
/// "Read ahead in large files" switch from the App Group suite via
/// `CFPreferencesAppSynchronize` so turning it off pauses hints on running
/// workers within a second and turning it back on resumes them.
private func rotorFSReadAheadSettingEnabled() -> Bool {
    RotorFSReadAheadPreference.isEnabled(
        inApplicationGroup: rotorFSReadAheadApplicationGroup)
}

/// Whether read-ahead's first open of the connection's volume has not returned
/// yet (`RotorFSAdviceIsOpening`). macOS holds that open while it asks whether
/// RotorFS may access files on a network volume.
func rotorFSReadAheadIsOpeningVolume(of connectionID: UUID) -> Bool {
    RotorFSAdviceIsOpening(connectionID.uuidString)
}

// Both Dispatch pump closures retain this handle until their Rust calls return.
final class TLBrokerRelayJob: @unchecked Sendable {
    let core: OpaquePointer
    /// The lane's place on the Agent's link, for an RDMA data lane's relay,
    /// which binds it as the server's config passes.
    private let folder: TLBrokerLinkFolder?
    init(_ core: OpaquePointer, folder: TLBrokerLinkFolder? = nil) {
        self.core = core
        self.folder = folder
    }
    static func taking(client: Int32, remote: TLPinnedTLSConnection) -> TLBrokerRelayJob {
        var io = Self.io
        return TLBrokerRelayJob(RotorFSRelayCreate(client,
            Unmanaged.passRetained(remote).toOpaque(), &io)!)
    }
    /// The relay of an RDMA data lane, bound to `folder`
    /// (`RotorFSRelayCreateBound`), or nil when it cannot be created, which
    /// consumes neither the client nor the remote. The job owns the folder
    /// from here: it detaches it when the relay ends.
    static func taking(
        client: Int32, remote: TLPinnedTLSConnection, folder: TLBrokerLinkFolder
    ) -> TLBrokerRelayJob? {
        var io = Self.io
        let retained = Unmanaged.passRetained(remote)
        guard let core = folder.withAttachment({ attachment in
            RotorFSRelayCreateBound(client, retained.toOpaque(), &io, attachment)
        }) else {
            retained.release()
            return nil
        }
        return TLBrokerRelayJob(core, folder: folder)
    }
    func cancel() { RotorFSRelayCancel(core) }
    func pump(upload: Bool) { RotorFSRelayPump(core, upload) }
    @discardableResult
    func startKernelAdvice(on mount: TLMountRecord) -> Bool {
        mount.mountPoint.withCString { path in
            mount.source.withCString { source in
                folder?.withAttachment { attachment in
                    guard let attachment else { return false }
                    return RotorFSLinkStartAdvice(
                        attachment, path, source,
                        rotorFSReadAheadSettingEnabled)
                } ?? false
            }
        }
    }
    /// Lets the lane's place on the link go once a pump has returned: the
    /// relay has ended. Idempotent, and nothing for a relay bound to none.
    func detachLink() { folder?.detach() }
    deinit {
        RotorFSRelayDestroy(core)
        folder?.detach()
    }

    /// The TLS side of the relay. Rust moves the local socket's bytes
    /// itself, waiting for them in poll(2) rather than read(2).
    static var io: RotorFSRelayIO {
        RotorFSRelayIO(
            writeRemote: { context, bytes, length in
                let remote = Unmanaged<TLPinnedTLSConnection>.fromOpaque(context!).takeUnretainedValue()
                do { try remote.write(Data(bytes: bytes!, count: length)); return true }
                catch { return false }
            },
            readRemote: { context, destination, consume in
                let remote = Unmanaged<TLPinnedTLSConnection>.fromOpaque(context!).takeUnretainedValue()
                do {
                    guard let data = try remote.read() else { return 0 }
                    return data.withUnsafeBytes { consume!(destination, $0.baseAddress, $0.count) } ? 1 : -1
                } catch { return -1 }
            },
            cancelRemote: { Unmanaged<TLPinnedTLSConnection>.fromOpaque($0!).takeUnretainedValue().cancel() },
            releaseRemote: { Unmanaged<TLPinnedTLSConnection>.fromOpaque($0!).release() })
    }
}

/// The region an RDMA data lane's credential names: the name of its shared
/// memory object, its length in bytes and the ID of the Agent's link.
struct TLBrokerCredentialRegion: Equatable, Sendable {
    let name: String
    let bytes: UInt64
    let linkID: [UInt8]
}

// Access is serialized by the broker lock. Removing a relay transfers the
// strong reference to the caller so cancellation never runs under that lock.
struct TLBrokerRelayState {
    private(set) var current: TLBrokerRelayJob?
    private(set) var lossObservedAtNanoseconds: UInt64?
    /// A relay was installed at least once: the module asked this broker
    /// for its lane.
    private(set) var asked = false

    mutating func install(_ relay: TLBrokerRelayJob) {
        precondition(current == nil)
        current = relay
        lossObservedAtNanoseconds = nil
        asked = true
    }
    mutating func stop() -> TLBrokerRelayJob? {
        let previous = current
        current = nil
        lossObservedAtNanoseconds = nil
        return previous
    }
    mutating func completed(_ relay: TLBrokerRelayJob, at nanoseconds: UInt64) {
        guard current === relay else { return }
        current = nil
        lossObservedAtNanoseconds = nanoseconds
    }
}

final class TLCredentialBroker: @unchecked Sendable {
    static let readOnlyIntentMagic = UInt32(TLConnectionBrokerReadOnlyIntentMagic)
    static let readWriteIntentMagic = UInt32(TLConnectionBrokerReadWriteIntentMagic)
    static let requestMagic = UInt32(TLConnectionBrokerRequestMagic)
    static let terminalMagic = UInt32(TLConnectionBrokerTerminalMagic)
    static let resumeReportMagic = UInt32(TLConnectionBrokerResumeReportMagic)
    static let handoverNoticeMagic = UInt32(TLConnectionBrokerHandoverNoticeMagic)
    static let responseMagic = UInt32(TLConnectionBrokerResponseMagic)
    static let protocolVersion = UInt32(TLConnectionBrokerProtocolVersion)
    static let requestBytes = MemoryLayout<TLConnectionBrokerRequestWire>.size
    static let resumeReportBytes = MemoryLayout<TLConnectionBrokerResumeReportWire>.size
    static let responseBytes = MemoryLayout<TLConnectionBrokerResponseWire>.size

    let socketPath: String
    let telemetryPath: String
    let selection: TLConnectionTransportSelection
    /// Set while the connection keeps this broker's session directory
    /// past the session that owned it. The socket path is baked into the
    /// module's mount URL, so a broker that goes away while its
    /// connection stands must leave every path where the module expects
    /// to find it; it also keeps a broker that is deallocated late from
    /// deleting the socket a resumed broker has already bound in its
    /// place.
    ///
    /// It is set the moment the volume becomes this session's to strand:
    /// a connect claims it when its mount completes, a resume when it
    /// adopts the directory, both before the first mount table is read.
    /// Every way a session can fail from there — a table it could not
    /// read, a re-arm lost, a stop, a module that never asked, a peer
    /// that dropped mid-handoff — unwinds through `deinit`, which would
    /// otherwise take the directory with it and leave a mounted volume no
    /// press could ever reach again. Only a proof that the volume is gone
    /// takes the claim back, and every clean end leaves it false, so
    /// `deinit` removes the directory: a proved eject, an administrative
    /// stop, an interruption whose volume is gone. Nothing can be resumed
    /// through a directory no standing volume names, and a session that
    /// kept one anyway would leave the socket and its telemetry page
    /// under the broker root for as long as the Agent lives — one more of
    /// them for every reconnect the user makes.
    var retainsSessionDirectory = false
    private let readLaneBrokers: [TLCredentialBroker]
    /// The write lanes' brokers: one for each read lane of an RDMA primary,
    /// itself among them, in the read lanes' order, each on its read lane's
    /// route. A credential lists them only when it grants writing, and the
    /// module then asks each of them.
    private let writeLaneBrokers: [TLCredentialBroker]
    /// This broker's lane is a write lane: its place on the link is one
    /// that opens writes only.
    private let writesOnly: Bool
    private let metadataBroker: TLCredentialBroker?
    var hasMetadataControl: Bool { metadataBroker != nil }
    /// How many write lanes the module connects when it may write: one for
    /// each read lane, or none.
    var writeLaneCount: Int { writeLaneBrokers.count }
    private var siblingBrokers: [TLCredentialBroker] {
        readLaneBrokers + writeLaneBrokers + (metadataBroker.map { [$0] } ?? [])
    }
    /// The actual selected family, including its primary channel. Resume
    /// waits must use this count rather than the preference or a saved count.
    var readLaneCount: Int { 1 + readLaneBrokers.count }
    /// The RDMA devices the family's lanes run over, the primary's first.
    var readLaneDevices: [String] {
        ([selection] + readLaneBrokers.map(\.selection)).compactMap(\.rdmaDevice)
    }
    private let identity: SecIdentity
    /// How this broker reaches the Agent's links, and whether its lane has
    /// a place on one: an RDMA data lane's does, the primary's and each
    /// extra read lane's. The metadata sibling's does not, and neither does
    /// a TCP lane's.
    private let links: TLAgentLinks
    private let attachesLink: Bool
    private let socketDirectory: String
    private var listener: Int32
    private var relayState = TLBrokerRelayState()
    private var currentRuntimeTransport: String?
    private var terminalRequested = false
    private var resumeReportOutcome: TLCredentialBrokerResumeOutcome?
    /// The mounted volume's handover request, kept open until this broker
    /// answers it or goes: the newest one, since a volume asks again after
    /// every resume.
    private var handoverNoticeClient: Int32?
    private var requestLifecycle: TLCredentialBrokerRequestLifecycle
    private let relayStateLock = NSLock()
    private let relayUploadQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.control-relay.upload", qos: .userInitiated)
    private let relayDownloadQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.control-relay.download", qos: .userInitiated)

    var relayIsActive: Bool {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        // A write lane is part of the path once the module asked for it:
        // a module that mounted read-only connects none, whatever the
        // credential listed.
        let members = readLaneBrokers
            + writeLaneBrokers.filter(\.relayWasAsked)
            + (metadataBroker.map { [$0] } ?? [])
        return relayState.current != nil &&
            members.allSatisfy { $0.relayIsActive }
    }

    /// Whether the module ever asked this broker for its lane.
    private var relayWasAsked: Bool {
        relayStateLock.withLock { relayState.asked }
    }

    // Only the primary relay can receive a scan hint for this volume.
    @discardableResult
    func startKernelAdvice(on mount: TLMountRecord) -> Bool {
        let primary = relayStateLock.withLock { relayState.current }
        return primary?.startKernelAdvice(on: mount) ?? false
    }

    private var currentRuntimeAccess: TLShareAccess?
    var runtimeAccess: TLShareAccess? {
        relayStateLock.withLock { currentRuntimeAccess }
    }

    var runtimeTransport: String? {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return currentRuntimeTransport
    }

    var terminalDisconnectRequested: Bool {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return terminalRequested || siblingBrokers.contains { $0.terminalDisconnectRequested }
    }

    /// True once this broker has handed a resume's credential over. From
    /// here the module owes it a report, and the resuming session stops
    /// waiting for a request and starts waiting for that answer.
    var servedResumeCredential: Bool {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return requestLifecycle.servedResumeCredential
    }

    /// What the module made of the resume's credential, once it has said
    /// so. Nil until then, and nil for good on a broker that never served
    /// a resume: only a handoff in flight can produce one.
    var resumeReport: TLCredentialBrokerResumeOutcome? {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return resumeReportOutcome
    }

    var relayLossObservationNanoseconds: UInt64? {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return ([relayState.lossObservedAtNanoseconds] +
            siblingBrokers.map { $0.relayLossObservationNanoseconds })
            .compactMap { $0 }.min()
    }

    /// A broker for a fresh connection, or — with
    /// `resumingSessionDirectory` — for a session resuming an interrupted
    /// one on the directory that connection kept. A resuming broker starts
    /// unarmed: it answers every credential request with a rejection until
    /// `rearmForResume()`, which is the press.
    convenience init(
        selection: TLConnectionTransportSelection,
        resumingSessionDirectory sessionDirectory: String? = nil,
        additionalReadLanes: [TLConnectionTransportSelection] = [],
        links: TLAgentLinks
    ) throws {
        try self.init(
            selection: selection, resumingSessionDirectory: sessionDirectory,
            additionalReadLanes: additionalReadLanes, links: links,
            member: .primary)
    }

    /// A broker's place in its family: the primary, an extra read lane's
    /// sibling, a write lane's sibling, or the metadata sibling.
    private enum Member {
        case primary, readLane, writeLane, metadata
    }

    private init(
        selection: TLConnectionTransportSelection,
        resumingSessionDirectory sessionDirectory: String?,
        additionalReadLanes: [TLConnectionTransportSelection],
        links: TLAgentLinks, member: Member
    ) throws {
        guard additionalReadLanes.count < 4 else {
            throw TLProductError.invalidConfiguration("Too many read lanes")
        }
        self.selection = selection
        self.links = links
        readLaneBrokers = try additionalReadLanes.map {
            try TLCredentialBroker(
                selection: $0, resumingSessionDirectory: nil,
                additionalReadLanes: [], links: links, member: .readLane)
        }
        writesOnly = member == .writeLane
        // One write lane for each read lane, the primary among them, on
        // that lane's route. Each has a relay slot and a place on the link
        // of its own, as each read lane has.
        writeLaneBrokers = member == .primary && selection.kind == .rdma
            ? try ([selection] + additionalReadLanes).map {
                try TLCredentialBroker(
                    selection: $0, resumingSessionDirectory: nil,
                    additionalReadLanes: [], links: links, member: .writeLane)
            }
            : []
        // Its own relay slot is essential: another handoff on the primary
        // broker would cancel the live primary control stream in stopRelay().
        metadataBroker = member == .primary && selection.kind == .rdma
            ? try TLCredentialBroker(
                selection: selection, resumingSessionDirectory: nil,
                additionalReadLanes: [], links: links, member: .metadata)
            : nil
        attachesLink = member != .metadata && selection.kind == .rdma
        identity = try TLIdentityStore().loadIdentity().secIdentity
        let local = try Self.makeLocalListener(
            resumingSessionDirectory: sessionDirectory)
        socketDirectory = local.directory
        socketPath = local.path
        telemetryPath = local.directory + "/t"
        listener = local.descriptor
        requestLifecycle = TLCredentialBrokerRequestLifecycle(
            armed: sessionDirectory == nil)
    }

    /// The name of this broker's session directory, which a connection
    /// carries across an interruption so the session that resumes it binds
    /// the very socket path the module was mounted with.
    var sessionDirectoryName: String {
        (socketDirectory as NSString).lastPathComponent
    }

    /// Arms this broker for exactly one credential, for the session
    /// resuming an interrupted connection; false for any broker that is
    /// not still the unarmed one it was adopted as — already armed, a
    /// handoff in flight, a credential already served, or a terminal
    /// report already taken. The caller holds the connection runtime
    /// lease, so one press arms one session's broker once.
    ///
    /// Nothing of an earlier session is cleared here, because nothing of
    /// one can be present: the lifecycle arms only out of `unarmed`, so
    /// the only broker that can be armed is one that adopted a kept
    /// directory and has served nothing, whose terminal flag and
    /// relay-loss observation are still the values it was born with.
    @discardableResult
    func rearmForResume() -> Bool {
        relayStateLock.lock()
        defer { relayStateLock.unlock() }
        return requestLifecycle.rearmForResume()
    }

    private static func makeLocalListener(
        resumingSessionDirectory sessionDirectory: String?
    ) throws -> (
        descriptor: Int32, directory: String, path: String
    ) {
        guard let container = RotorFSGroupContainer.url() else {
            throw TLProductError.system(
                "The RotorFS IPC App Group container is unavailable to this process.")
        }
        let root = container.appendingPathComponent("b", isDirectory: true).path
        if Darwin.mkdir(root, 0o700) != 0, errno != EEXIST {
            throw TLProductError.system(
                "Could not create the credential broker root: \(String(cString: strerror(errno)))")
        }
        var rootStatus = stat()
        guard Darwin.lstat(root, &rootStatus) == 0,
              rootStatus.st_uid == geteuid(),
              (rootStatus.st_mode & S_IFMT) == S_IFDIR,
              (rootStatus.st_mode & 0o077) == 0 else {
            throw TLProductError.system(
                "The credential broker root is not a protected local directory.")
        }
        let directory: String
        if let sessionDirectory {
            directory = try adoptedSessionDirectory(
                named: sessionDirectory, inRoot: root)
        } else {
            // One session directory per broker, directly in the container:
            // the socket path must fit sun_path, and a sandboxed process
            // can create nothing outside the container to shorten it.
            var template = Array((root + "/XXXXXX").utf8CString)
            guard template.withUnsafeMutableBufferPointer({ buffer in
                mkdtemp(buffer.baseAddress)
            }) != nil else {
                throw TLProductError.system(
                    "Could not create the credential broker directory: \(String(cString: strerror(errno)))")
            }
            directory = String(cString: template)
            guard chmod(directory, 0o700) == 0 else {
                let saved = errno
                Darwin.rmdir(directory)
                throw TLProductError.system(
                    "Could not protect the credential broker directory: \(String(cString: strerror(saved)))")
            }
        }
        // A directory this connection kept still holds the socket the
        // interrupted session bound, and `bind` refuses a path that
        // exists. The stale one goes first: nothing is listening on it,
        // and the module resolves the path afresh on every request.
        let retained = sessionDirectory != nil
        let path = directory + "/s"
        if retained { Darwin.unlink(path) }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            let saved = errno
            removeLocalListenerPaths(
                path: nil, directory: retained ? nil : directory)
            throw TLProductError.system(
                "Could not create the credential broker: \(String(cString: strerror(saved)))")
        }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let saved = errno
            Darwin.close(descriptor)
            removeLocalListenerPaths(
                path: nil, directory: retained ? nil : directory)
            throw TLProductError.system(
                "Could not protect the credential broker: \(String(cString: strerror(saved)))")
        }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(descriptor)
            removeLocalListenerPaths(
                path: nil, directory: retained ? nil : directory)
            throw TLProductError.system(
                "The credential broker socket path is too long for a Unix socket: the home folder path leaves no room for it.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, chmod(path, 0o600) == 0,
              Darwin.listen(descriptor, 4) == 0 else {
            let saved = errno
            Darwin.close(descriptor)
            removeLocalListenerPaths(
                path: path, directory: retained ? nil : directory)
            throw TLProductError.system(
                "Could not start the credential broker: \(String(cString: strerror(saved)))")
        }
        return (descriptor, directory, path)
    }

    /// Removes a session directory a connection kept, for the moment the
    /// connection stops for good — a proved eject, Forget, a revoked trust,
    /// the Agent shutting down — with no broker object left to take it away.
    /// It is proved to be a broker's own directory of this user before
    /// anything in it is unlinked, exactly as adopting one is.
    static func removeRetainedSessionDirectory(named name: String) {
        guard let container = RotorFSGroupContainer.url() else { return }
        let root = container.appendingPathComponent("b", isDirectory: true).path
        guard let directory = try? adoptedSessionDirectory(
            named: name, inRoot: root) else { return }
        removeLocalListenerPaths(path: directory + "/s", directory: directory)
    }

    /// Sweeps the broker root of the session directories an Agent that did
    /// not shut down left behind, and answers the names it removed.
    ///
    /// Every ordinary way a connection stops for good releases its kept
    /// directory, but a crash, a kill or a machine that lost power runs
    /// none of them, and nothing else ever would: the name lives on a
    /// managed item the dead process took with it, so a directory the next
    /// Agent inherits is a directory no code path can name again. The
    /// sweep names it by looking instead at what is mounted, which is the
    /// only thing that survives an Agent: a volume's mount URL carries the
    /// socket path its module still polls, so a directory no mounted
    /// RotorFS volume names is one nothing can reach, and it goes. The
    /// ones a volume still names stay while it stands: the Agent that
    /// adopts that volume holds the name, and the eject that ends it
    /// takes the directory.
    ///
    /// It runs at Agent start, before the supervisor activates, so no
    /// session of this Agent can be part-way through a mount whose volume
    /// has not reached the mount table yet. A session in another process
    /// answers to no such ordering, so a directory the table does not name
    /// is proved dead at its own socket before it is taken.
    ///
    /// `resetConfiguration(requiringUnreadable:)` is the other caller, and
    /// it runs at a moment of its own rather than at a start. Its argument
    /// is its own: it holds the configuration lock exclusively and refuses while
    /// any share or connection runtime lease is held, so no session of
    /// this user is running to be swept out from under, and the sweep
    /// below still proves every directory it takes at the mount table and
    /// at the socket.
    @discardableResult
    static func sweepOrphanedSessionDirectories() -> [String] {
        guard let container = RotorFSGroupContainer.url() else { return [] }
        let root = container.appendingPathComponent("b", isDirectory: true).path
        // A mount table RotorFS could not read proves nothing about which
        // volumes still stand, and a directory taken out from under a live
        // one leaves a mounted volume no press could ever resume. Nothing
        // is swept until the next start reads the table.
        guard case .records(let records) = TLMountSafety.mountTable() else {
            return []
        }
        let standing = Set(records.compactMap { $0.brokerSessionDirectoryName })
        return sweepOrphanedSessionDirectories(inRoot: root) {
            standing.contains($0)
        }
    }

    /// The sweep itself, over one root and one answer to "does a mounted
    /// volume still stand on this directory". A directory a broker of
    /// this build could have created is taken on the adoption
    /// re-verification; one no broker of this build could have created
    /// is taken on the stranded proof, which is stricter about what may
    /// be inside it. Everything else is left exactly where it is: the
    /// sweep only ever takes away a directory it can prove a broker of
    /// this user left behind. A directory the answer does not keep is
    /// kept anyway while a live listener is on its socket, so a broker
    /// that has bound but not mounted yet keeps the path its module was
    /// given.
    ///
    /// The sweep also unlinks the shared region names a directory records
    /// (`TLLinkRegionRecord`), in every directory with no live listener,
    /// one a volume still stands on included. A record is taken down when
    /// its lane's relay ends, so a name still on one with no broker
    /// listening was left by an Agent that ended first: its region can
    /// attach nothing, and a mounted volume's extension keeps the region it
    /// already mapped, whose name Rust unlinked when it attached.
    @discardableResult
    static func sweepOrphanedSessionDirectories(
        inRoot root: String, volumeStands: (String) -> Bool
    ) -> [String] {
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: root) else { return [] }
        var removed: [String] = []
        for name in names.sorted() {
            guard let directory = (try? adoptedSessionDirectory(
                named: name, inRoot: root)) ??
                strandedSessionDirectory(named: name, inRoot: root)
            else { continue }
            // The mount table is the answer for a volume that stands; it
            // is not the answer for a connection that has not mounted yet.
            guard !sessionSocketHasListener(atPath: directory + "/s") else {
                continue
            }
            guard !volumeStands(name) else {
                TLLinkRegionRecord.unlinkRecordedNames(inDirectory: directory)
                continue
            }
            // Reported only once the directory is gone: the name goes
            // into the Agent's notice and into what a reset says it
            // cleared, and a directory that refused the `rmdir` —
            // something inside it these unlinks do not name — was not
            // cleared at all.
            guard removeLocalListenerPaths(
                path: directory + "/s", directory: directory) else {
                continue
            }
            removed.append(name)
        }
        return removed
    }

    /// The path of a directory under the broker root that no broker of
    /// this build could have created, and that nothing will ever name
    /// again: a name outside the alphabet every session directory is made
    /// with. Nil for every other name, and for anything the proof below
    /// refuses.
    ///
    /// Such a directory would otherwise stay under the broker root for as
    /// long as the container does. The names the sweep takes are the ones
    /// a resume could adopt, and no resume, no press and no command can
    /// produce this one, so nothing will ever come back for it. It is
    /// taken only on what can be proved of it here: this user owns it, it
    /// is a directory rather than a link to one, it carries the 0700 mode
    /// every broker directory is created with, and it holds nothing but
    /// the socket, the telemetry page, the record of region names a broker
    /// leaves and the file a write of that record was cut short in — or
    /// nothing at all. Anything else inside it was put there by something
    /// that is not a broker, and nothing here can say what, so it stays. The
    /// caller proves the rest, exactly as it does for a directory of this
    /// build: no mounted volume names it, and the socket in it is dead.
    static func strandedSessionDirectory(
        named name: String, inRoot root: String
    ) -> String? {
        guard !isSessionDirectoryName(name), !name.isEmpty,
              name != ".", name != "..", !name.contains("/") else {
            return nil
        }
        let directory = root + "/" + name
        var status = stat()
        guard Darwin.lstat(directory, &status) == 0,
              status.st_uid == geteuid(),
              (status.st_mode & S_IFMT) == S_IFDIR,
              (status.st_mode & 0o777) == 0o700,
              let contents = try? FileManager.default
                .contentsOfDirectory(atPath: directory),
              contents.allSatisfy({
                  $0 == "s" || $0 == "t" ||
                      $0 == TLLinkRegionRecord.fileName ||
                      $0 == TLLinkRegionRecord.temporaryFileName
              })
        else { return nil }
        return directory
    }

    /// Answers whether something is listening on `path` at this moment.
    ///
    /// The mount table alone is not enough to call a session directory
    /// orphaned. The sweep runs in the Agent, and a session in another
    /// process is not ordered against it: one can be between binding its
    /// broker and publishing its mount at the moment the sweep reads the
    /// table, and the directory that connection is standing on then
    /// looks like a directory nothing names. Unlinking the socket under it
    /// takes away the one path the module was mounted with, and the
    /// credential exchange in flight fails with nothing left to retry. So
    /// a directory the table does not name is asked of the socket itself:
    /// a `connect` that succeeds proves a listener, and the probe closes
    /// at once, which the broker's accept loop answers by forgetting the
    /// connection. `ECONNREFUSED` is a socket path nobody listens on,
    /// `ENOENT` is no socket at all, and `ENOTSOCK` is something at that
    /// path that could never have been one — those three are the orphan,
    /// and they are the only three. Anything else proves nothing, and a
    /// directory nothing proves dead is left where it is for the next
    /// start.
    static func sessionSocketHasListener(atPath path: String) -> Bool {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        // A path no Unix socket could carry is a path nothing ever bound,
        // so nothing can be listening on it.
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path)
        else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            pathBytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true }
        defer { Darwin.close(descriptor) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(
                    descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 { return true }
        let refusal = errno
        return !(refusal == ECONNREFUSED || refusal == ENOENT ||
                 refusal == ENOTSOCK)
    }

    /// Re-verifies the session directory an interrupted connection kept and
    /// answers its path, before anything inside it is unlinked, bound or
    /// removed. Everything the first bind got from `mkdtemp` — the name's
    /// shape, this user's ownership, the 0700 mode the module insists on,
    /// a real directory rather than a link to one — is proved again, so
    /// carrying a name across an interruption cannot become a way to reach
    /// a path a broker never created.
    static func adoptedSessionDirectory(
        named name: String, inRoot root: String
    ) throws -> String {
        guard isSessionDirectoryName(name) else {
            throw TLProductError.system(
                "The credential broker session directory is not one a broker created.")
        }
        let directory = root + "/" + name
        var status = stat()
        guard Darwin.lstat(directory, &status) == 0,
              status.st_uid == geteuid(),
              (status.st_mode & S_IFMT) == S_IFDIR,
              (status.st_mode & 0o777) == 0o700 else {
            throw TLProductError.system(
                "The credential broker directory this connection kept is not a protected local directory.")
        }
        return directory
    }

    /// The shape `mkdtemp` gives every session directory a broker
    /// creates: six characters of ASCII letters and digits. A name of any
    /// other shape is one this build never produced.
    static func isSessionDirectoryName(_ name: String) -> Bool {
        name.count == 6 && name.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber)
        }
    }

    /// Takes away the socket, the telemetry page, the record of region
    /// names and the directory that held them, and answers whether the
    /// directory itself is gone. A region name the record still holds is
    /// unlinked with it: the lane it was made for has no broker any more.
    /// So is the file an Agent that ended in the middle of writing the
    /// record left beside it, which would otherwise keep the directory for
    /// as long as its container.
    /// The unlinks are not asked about — a page a broker never wrote is
    /// nothing to report — but the `rmdir` is the whole of what a sweep
    /// can claim afterwards, and a directory holding something these
    /// unlinks did not name refuses it.
    @discardableResult
    private static func removeLocalListenerPaths(
        path: String?, directory: String?
    ) -> Bool {
        if let path { Darwin.unlink(path) }
        guard let directory else { return false }
        Darwin.unlink(directory + "/t")
        TLLinkRegionRecord.unlinkRecordedNames(inDirectory: directory)
        Darwin.unlink(directory + "/" + TLLinkRegionRecord.temporaryFileName)
        return Darwin.rmdir(directory) == 0
    }

    /// Severs the data path this broker relays, without waiting for
    /// deallocation.
    ///
    /// `deinit` cannot be relied on here: both relay pumps capture the
    /// broker strongly and sit blocked in a read, so the last reference is
    /// held by threads that only wake when the relay itself is torn down.
    /// An unmount would end the relay — the extension would invalidate its
    /// control channel and the upload pump would read end-of-file — but a
    /// sandboxed RotorFS cannot unmount, so a session that ends without
    /// doing this leaves a working path to a peer it has just told the user
    /// was disconnected.
    func severDataPath() {
        for sibling in siblingBrokers { sibling.severDataPath() }
        // Idempotent: `stopRelay` clears the client and remote under the
        // lock before closing them, so a later call finds nothing to do.
        stopRelay()
        closeHandoverNotice()
    }

    /// Asks the mounted volume to hand this session over, and waits until
    /// `deadline` for its answer, or until `stopRequested`. The volume
    /// answers once the operations it admitted before the notice have run on
    /// this session and its buffered writes have gone out, so the wait is as
    /// long as those take. Giving up closes the notice connection, which the
    /// volume reads as the end of the request: it keeps its session.
    func requestHandover(
        deadline: Date, stopRequested: () -> Bool = { false }
    ) -> TLCredentialBrokerHandoverAnswer {
        guard let client = relayStateLock.withLock({ () -> Int32? in
            defer { handoverNoticeClient = nil }
            return handoverNoticeClient
        }) else { return .unavailable }
        defer { Darwin.close(client) }
        var notice = UInt32(TLConnectionBrokerHandoverNotice).bigEndian
        let deadlineNanoseconds = TLMonotonicTimePolicy.addingSaturated(
            TLMonotonicTimePolicy.nanoseconds(
                for: max(0, deadline.timeIntervalSinceNow)),
            to: DispatchTime.now().uptimeNanoseconds)
        guard (try? Self.writeExactly(
                Data(bytes: &notice, count: MemoryLayout<UInt32>.size),
                to: client)) != nil else { return .unavailable }
        // A stop is looked for between short waits, so a session asked to
        // stop is never held behind a slow drain.
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard !stopRequested(), now < deadlineNanoseconds else {
                return .unavailable
            }
            var readiness = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            let slice = Int32(min(250, (deadlineNanoseconds - now) / 1_000_000 + 1))
            let result = Darwin.poll(&readiness, 1, slice)
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { return .unavailable }
            if result > 0 { break }
        }
        guard let answer = try? Self.readExactly(
                MemoryLayout<UInt32>.size, from: client,
                deadlineNanoseconds: deadlineNanoseconds)
        else { return .unavailable }
        return Self.uint32(answer, at: 0) ==
            UInt32(TLConnectionBrokerHandoverDrained) ? .drained : .refused
    }

    private func closeHandoverNotice() {
        let client = relayStateLock.withLock { () -> Int32? in
            defer { handoverNoticeClient = nil }
            return handoverNoticeClient
        }
        if let client { Darwin.close(client) }
    }

    deinit {
        if listener >= 0 { Darwin.close(listener) }
        stopRelay()
        closeHandoverNotice()
        guard !retainsSessionDirectory else { return }
        Self.removeLocalListenerPaths(
            path: socketPath, directory: socketDirectory)
    }

    func serveOnce(connection: TLRemoteMountDefinition, timeoutSeconds: Int32 = 15) throws {
        guard try servePending(connection: connection, timeoutSeconds: timeoutSeconds) else {
            throw TLProductError.system("The filesystem extension did not request credentials.")
        }
    }

    @discardableResult
    /// One pass over the credential socket. With a `deadline`, the pass
    /// ends by it: its waits are clamped to the time left, and every wait
    /// that already answers a stop answers the deadline the same way.
    func servePending(
        connection: TLRemoteMountDefinition, timeoutSeconds: Int32 = 1,
        deadline: Date? = nil,
        stopRequested: () -> Bool = { false }
    ) throws -> Bool {
        var pollTimeoutMilliseconds = Self.milliseconds(
            forSeconds: timeoutSeconds)
        var clientExchangeTimeoutMilliseconds: Int32 = 10_000
        if let deadline {
            let remaining = Int32(clamping: Int64(
                max(0, deadline.timeIntervalSinceNow) * 1000))
            pollTimeoutMilliseconds = min(pollTimeoutMilliseconds, remaining)
            clientExchangeTimeoutMilliseconds = max(
                1, min(clientExchangeTimeoutMilliseconds, remaining))
        }
        return try servePending(
            connection: connection,
            pollTimeoutMilliseconds: pollTimeoutMilliseconds,
            clientExchangeTimeoutMilliseconds: clientExchangeTimeoutMilliseconds,
            stopRequested: {
                stopRequested() || deadline.map { Date() >= $0 } == true
            },
            peerTrust: nil)
    }

    @discardableResult
    func servePending(
        connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust,
        timeoutSeconds: Int32 = 1,
        stopRequested: () -> Bool = { false }
    ) throws -> Bool {
        guard peerTrust.id == connection.peerTrustID,
              peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "the saved connection has no active peer trust route")
        }
        return try servePending(
            connection: connection,
            pollTimeoutMilliseconds: Self.milliseconds(
                forSeconds: timeoutSeconds),
            clientExchangeTimeoutMilliseconds: 10_000,
            stopRequested: stopRequested,
            peerTrust: peerTrust)
    }

    func drainPending(
        connection: TLRemoteMountDefinition,
        initialWaitMilliseconds: Int32 =
            TLCredentialBrokerDrainLimits.initialWaitMilliseconds,
        maximumRequests: Int =
            TLCredentialBrokerDrainLimits.maximumImmediateRequests,
        clientExchangeTimeoutMilliseconds: Int32 =
            TLCredentialBrokerDrainLimits.clientExchangeTimeoutMilliseconds,
        stopRequested: () -> Bool = { false }
    ) -> TLCredentialBrokerDrainResult {
        var state = TLCredentialBrokerDrainState(
            maximumRequestCount: maximumRequests)
        var failureDetail: String?
        while state.mayAttemptRequest {
            let waitMilliseconds = state.attemptedRequestCount == 0
                ? max(0, initialWaitMilliseconds) : 0
            do {
                let handled = try servePending(
                    connection: connection,
                    pollTimeoutMilliseconds: waitMilliseconds,
                    clientExchangeTimeoutMilliseconds:
                        max(1, clientExchangeTimeoutMilliseconds),
                    stopRequested: stopRequested,
                    peerTrust: nil)
                state.record(handled ? .handledRequest : .idle)
            } catch is TLCredentialBrokerClientRequestError {
                state.record(.rejectedRequest)
            } catch {
                failureDetail = error.localizedDescription
                state.record(.infrastructureFailure)
            }
            if terminalDisconnectRequested { break }
        }
        return TLCredentialBrokerDrainResult(
            state: state, failureDetail: failureDetail)
    }

    private func servePending(
        connection: TLRemoteMountDefinition,
        pollTimeoutMilliseconds: Int32,
        clientExchangeTimeoutMilliseconds: Int32,
        stopRequested: () -> Bool,
        peerTrust fixedPeerTrust: TLPeerTrust?
    ) throws -> Bool {
        for sibling in siblingBrokers {
            if try sibling.servePending(
                connection: connection, pollTimeoutMilliseconds: 0,
                clientExchangeTimeoutMilliseconds: clientExchangeTimeoutMilliseconds,
                stopRequested: stopRequested, peerTrust: fixedPeerTrust) {
                return true
            }
        }
        let pollTimeoutMilliseconds = siblingBrokers.isEmpty
            ? pollTimeoutMilliseconds : min(pollTimeoutMilliseconds, 100)
        let timeoutNanoseconds = UInt64(
            max(0, pollTimeoutMilliseconds)) * 1_000_000
        let deadlineNanoseconds =
            TLMonotonicTimePolicy.addingSaturated(
                timeoutNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds)
        var firstPoll = true
        while true {
            let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
            guard firstPoll || nowNanoseconds < deadlineNanoseconds else {
                return false
            }
            let remainingNanoseconds = deadlineNanoseconds > nowNanoseconds
                ? deadlineNanoseconds - nowNanoseconds : 0
            let roundedMilliseconds = remainingNanoseconds / 1_000_000 +
                (remainingNanoseconds % 1_000_000 == 0 ? 0 : 1)
            let remaining = Int32(min(
                UInt64(Int32.max), max(1, roundedMilliseconds)))
            var readiness = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let pollResult = Darwin.poll(&readiness, 1, remaining)
            firstPoll = false
            if pollResult < 0 && errno == EINTR { continue }
            if pollResult == 0 { return false }
            guard pollResult > 0 else {
                throw TLProductError.system(
                    "Credential broker poll failed: \(String(cString: strerror(errno)))")
            }
            let client = Darwin.accept(listener, nil, nil)
            if client < 0 && errno == EINTR { continue }
            guard client >= 0 else {
                throw TLProductError.system(
                    "Credential broker accept failed: \(String(cString: strerror(errno)))")
            }
            // The module waits for this request's answer from about here,
            // and not for long (`TLCredentialAnswerPolicy`).
            let answerDeadline = TLCredentialAnswerPolicy.deadline(
                acceptedAt: TLCredentialAnswerPolicy.now())
            var clientOwned = true
            defer { if clientOwned { Darwin.close(client) } }
            let requestKind: TLCredentialBrokerRequestLifecycle.Request
            do {
                requestKind = try Self.validatedRequest(
                    from: client, connectionID: connection.id,
                    exchangeTimeoutMilliseconds:
                        clientExchangeTimeoutMilliseconds)
            } catch is TLCredentialBrokerDepartedClient {
                // Somebody asked whether this socket still has a listener
                // and closed without sending anything — the startup sweep
                // asks exactly that before it removes a session directory —
                // or a module gave up waiting for its credential before
                // this loop reached it. Neither leaves a request to answer,
                // so the connection is dropped here and the deadline this
                // call is polling to decides what comes next — rather than
                // a session in the middle of its credential exchange
                // failing on a stranger's connect or on a client that left.
                continue
            }
            relayStateLock.lock()
            let decision = requestLifecycle.begin(requestKind)
            if decision == .acceptTerminal { terminalRequested = true }
            if case .resumeReport(let outcome) = requestKind,
               decision == .acceptResumeReport {
                resumeReportOutcome = outcome
            }
            relayStateLock.unlock()
            switch decision {
            case .acceptTerminal:
                stopRelay()
                return true
            case .rejectCredential, .acceptResumeReport, .rejectResumeReport:
                // Answered by taking the request and closing: the module
                // reads nothing back from any of these, and a rejection
                // is the same silence as a report already taken.
                return true
            case .acceptHandoverNotice:
                // Kept: it is answered only by a handover.
                clientOwned = false
                let previous = relayStateLock.withLock { () -> Int32? in
                    defer { handoverNoticeClient = client }
                    return handoverNoticeClient
                }
                if let previous { Darwin.close(previous) }
                return true
            case .acquireCredential:
                break
            }
            var handoffCompleted = false
            defer {
                if !handoffCompleted {
                    relayStateLock.lock()
                    requestLifecycle.finishCredentialHandoff(succeeded: false)
                    relayStateLock.unlock()
                }
            }
            // The revalidation waits on the configuration lock, which a
            // process paused in the middle of a mutation can hold
            // indefinitely. It stops waiting when the pass ends, or once the
            // module has given up on the request and closed its end, and a
            // request that ended while its trust was looked up is not
            // answered either: the relay it would connect can take its whole
            // connect timeout for nobody. Such a request is taken and closed
            // unanswered, as a rejection is, and the caller's own checks say
            // why: its stop, its deadline, or the mount the module failed
            // when its answer never came.
            func requestOutlived() -> Bool {
                stopRequested() || Self.clientHasLeft(client)
            }
            let peerTrust: TLPeerTrust
            if let fixedPeerTrust {
                peerTrust = fixedPeerTrust
            } else {
                do {
                    peerTrust = try withoutActuallyEscaping(
                        requestOutlived
                    ) { giveUp in
                        try TLProductStore().activePeerTrust(
                            id: connection.peerTrustID, givingUpWhen: giveUp)
                    }
                } catch where requestOutlived() {
                    return true
                }
            }
            if requestOutlived() { return true }
            guard peerTrust.id == connection.peerTrustID,
                  peerTrust.state == .active else {
                throw TLProductError.invalidConfiguration(
                    "the saved connection has no active peer trust route")
            }
            stopRelay()
            let remote = try Self.connectRemote(
                host: selection.host, port: connection.cachedPort,
                identity: identity, expectedPeer: peerTrust.fingerprint,
                timeoutSeconds: selection.kind == .rdma
                    ? TLRouteProbePolicy.connectTimeoutSeconds
                    : TLRouteProbePolicy.relayConnectTimeoutSeconds,
                keepalive: selection.kind == .rdma
                    ? .cable
                    : .authenticatedTCP(over: selection.linkClass),
                stopRequested: stopRequested)
            var remoteTransferred = false
            defer { if !remoteTransferred { remote.cancel() } }
            guard !stopRequested() else {
                throw TLPinnedTLSError.connection("connection attempt cancelled")
            }
            // An RDMA data lane runs through the Agent's link to the peer
            // over the lane's route: the lane gets its place on it, and its
            // region, before its credential is written. The attach follows
            // the lane's own connect, so a link it has to make is bound
            // soon after it is made. It blocks this thread, the session's,
            // which is where the session's connects already block, and no
            // longer than the module waits for the credential.
            let folder = try attachLink(
                connection: connection, peerTrust: peerTrust,
                deadline: answerDeadline)
            // Whatever ends this request before a relay owns the place gives
            // it back: a stop, a credential that cannot be built or written,
            // a relay that cannot be created.
            var folderTransferred = false
            defer { if !folderTransferred { folder?.detach() } }
            guard !stopRequested() else {
                throw TLPinnedTLSError.connection("connection attempt cancelled")
            }
            var credentialConnection = connection
            credentialConnection.cachedAccess = Self.credentialAccess(
                for: requestKind, catalogAccess: connection.cachedAccess)
            // A credential that grants writing lists the write lanes, and
            // no other does: a module that may not write connects none.
            let listsWriteLanes = credentialConnection.cachedAccess == .readWrite
                && !writeLaneBrokers.isEmpty
            let response = try Self.response(
                for: credentialConnection, peerTrust: peerTrust,
                selection: selection,
                readLaneSockets: readLaneBrokers.map(\.socketPath),
                writeLaneSockets: listsWriteLanes
                    ? writeLaneBrokers.map(\.socketPath) : [],
                metadataSocket: metadataBroker?.socketPath,
                region: folder.map {
                    TLBrokerCredentialRegion(
                        name: $0.regionName, bytes: $0.regionBytes,
                        linkID: $0.linkID)
                })
            do {
                try Self.writeExactly(response, to: client)
                try Self.clearAcceptedSocketTimeouts(client)
            } catch is TLCredentialBrokerDepartedClient {
                // The module's own wait for this answer ran out while the
                // peer was being reached, and it closed. Nothing was handed
                // over: the handoff is finished as failed on the way out,
                // the path to the peer goes, and the next poll is served.
                continue
            }
            relayStateLock.lock()
            guard relayState.current == nil else {
                relayStateLock.unlock()
                throw TLProductError.system("The authenticated control relay is already active.")
            }
            let job: TLBrokerRelayJob
            if let folder {
                guard let bound = TLBrokerRelayJob.taking(
                    client: client, remote: remote, folder: folder) else {
                    relayStateLock.unlock()
                    throw TLProductError.system(
                        "The authenticated control relay could not be created.")
                }
                job = bound
                folderTransferred = true
            } else {
                job = TLBrokerRelayJob.taking(client: client, remote: remote)
            }
            relayState.install(job)
            remoteTransferred = true
            currentRuntimeAccess = credentialConnection.cachedAccess
            currentRuntimeTransport = selection.runtimeTransport
            requestLifecycle.finishCredentialHandoff(succeeded: true)
            relayStateLock.unlock()
            handoffCompleted = true
            clientOwned = false
            startRelay(job: job)
            return true
        }
    }

    /// Starts the relay's two pumps. A pump that returns has ended the
    /// relay, by its own direction's end or by a cancel: it stops the other
    /// one, and an RDMA data lane's place on the Agent's link is given back
    /// then, by whichever pump returns first, unless `stopRelay` already
    /// gave it back.
    private func startRelay(job: TLBrokerRelayJob) {
        relayUploadQueue.async { [weak self, job] in
            job.pump(upload: true)
            self?.relayFinished(job)
            job.cancel()
            job.detachLink()
        }
        relayDownloadQueue.async { [weak self, job] in
            job.pump(upload: false)
            self?.relayFinished(job)
            job.cancel()
            job.detachLink()
        }
    }

    /// The place of this broker's lane on the Agent's link to the peer over
    /// the lane's route, with the lane's region (`RotorFSLinkAttach`); nil
    /// for a lane that has none: a TCP lane and the metadata sibling. The
    /// region's name is recorded in the session directory before the region
    /// exists. A link that cannot be made, or a region that cannot be
    /// created, fails as the lane's own connection does, except a link the
    /// port has no queue pair for (`TLAgentLinks.failure`). So does an
    /// attach that is not done by `deadline`, a time of the raw monotonic
    /// clock.
    private func attachLink(
        connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust,
        deadline: Double
    ) throws -> TLBrokerLinkFolder? {
        guard attachesLink else { return nil }
        guard let device = selection.rdmaDevice,
              let route = selection.rdmaRoute, route.isValid else {
            throw TLProductError.invalidConfiguration(
                "broker credentials require the exact proved RDMA endpoints")
        }
        guard let name = TLLinkRegionName.make() else {
            throw TLProductError.system(
                "The shared-memory App Group leaves no room for a region's name.")
        }
        let request = TLLinkAttachRequest(
            address: try TLProductStore.validatedAddress(selection.host),
            port: connection.cachedPort,
            device: try TLProductStore.validatedRDMADevice(device),
            peerFingerprint: peerTrust.fingerprint.rawValue,
            localGID: route.clientGID, remoteGID: route.serverGID,
            trustID: connection.peerTrustID, shareID: connection.remoteShareID,
            regionName: name, identity: identity, deadline: deadline,
            writes: writesOnly)
        try TLLinkRegionRecord.add(name, inDirectory: socketDirectory)
        let attached = links.attach(request)
        guard attached.code == 0, attached.attachment.folder != nil else {
            TLLinkRegionRecord.remove(name, inDirectory: socketDirectory)
            throw TLAgentLinks.failure(code: attached.code)
        }
        return TLBrokerLinkFolder(
            attachment: attached.attachment, regionName: name,
            recordDirectory: socketDirectory)
    }

    /// Stops the relay this broker holds up, if any. An RDMA data lane's
    /// place on the Agent's link is given back here, before this returns,
    /// rather than when the stopped relay's pumps return: the lane that
    /// replaces it attaches next, and it must not be handed a link that
    /// the stopped lane, its last channel, is about to retire.
    private func stopRelay() {
        let previous = relayStateLock.withLock { relayState.stop() }
        previous?.cancel()
        previous?.detachLink()
    }

    private func relayFinished(_ completed: TLBrokerRelayJob) {
        relayStateLock.withLock {
            relayState.completed(completed, at: DispatchTime.now().uptimeNanoseconds)
        }
        completed.cancel()
    }

    private static func connectRemote(
        host: String, port: UInt16, identity: SecIdentity,
        expectedPeer: TLSPKIFingerprint, timeoutSeconds: Int,
        keepalive: TLPinnedTLSKeepalivePolicy,
        stopRequested: () -> Bool
    ) throws -> TLPinnedTLSConnection {
        try TLPinnedTLSConnection(
            host: host, port: port, identity: identity,
            expectedPeer: expectedPeer, timeoutSeconds: timeoutSeconds,
            keepalive: keepalive, stopRequested: stopRequested)
    }

    static func response(
        for connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust,
        selection: TLConnectionTransportSelection,
        readLaneSockets: [String] = [],
        writeLaneSockets: [String] = [],
        metadataSocket: String? = nil,
        region: TLBrokerCredentialRegion? = nil
    ) throws -> Data {
        guard peerTrust.id == connection.peerTrustID,
              peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "the saved connection has no active peer trust route")
        }
        // The trust is read again for every credential. A later
        // authentication of the same route, such as another session's
        // proof of it, re-stamps the saved route with a later time and
        // changes nothing else, so that route is still this selection's.
        // A route that left the trust, or whose address or device changed,
        // matches nothing.
        let routeMatches = peerTrust.routeHints.contains { route in
            route.authenticatedAt >= selection.authenticatedAt &&
                (selection.kind == .rdma
                    ? route.directAddress == selection.host &&
                        route.rdmaDevice == selection.rdmaDevice
                    : route.host == selection.host)
        }
        guard routeMatches,
              selection.kind != .authenticatedTCP || !selection.host.contains("%") else {
            throw TLProductError.invalidConfiguration(
                "the selected transport is not an authenticated route")
        }
        let directAddress = selection.kind == .rdma
            ? try TLProductStore.validatedAddress(selection.host) : nil
        let fallback = selection.kind == .authenticatedTCP
            ? try TLProductStore.validatedHost(selection.host) : nil
        let device = try selection.rdmaDevice.map {
            try TLProductStore.validatedRDMADevice($0)
        }
        let initialTCP = selection.kind == .authenticatedTCP
        guard initialTCP ? selection.rdmaRoute == nil
            : selection.rdmaRoute?.isValid == true else {
            throw TLProductError.invalidConfiguration(
                "broker credentials require the exact proved RDMA endpoints")
        }
        guard
              (directAddress == nil) == (device == nil),
              (initialTCP && fallback != nil && directAddress == nil) ||
                (!initialTCP && fallback == nil && directAddress != nil)
        else {
            throw TLProductError.invalidConfiguration(
                "unsafe broker transport credentials")
        }
        let address = Array((directAddress ?? "").utf8)
        let fallbackHost = Array((fallback ?? "").utf8)
        let rdmaDevice = Array((device ?? "").utf8)
        let shareName = Array(connection.cachedShareName.utf8)
        guard address.count < 64,
              readLaneSockets.count < 4,
              Set(readLaneSockets).count == readLaneSockets.count,
              readLaneSockets.isEmpty || !initialTCP,
              metadataSocket.map({ !initialTCP && !readLaneSockets.contains($0) }) ?? true,
              // The write lanes: none, or one for each read lane of a
              // session that writes over RDMA, at paths no other member has.
              writeLaneSockets.isEmpty
                || (writeLaneSockets.count == readLaneSockets.count + 1
                    && !initialTCP && connection.cachedAccess == .readWrite),
              Set(writeLaneSockets).count == writeLaneSockets.count,
              writeLaneSockets.allSatisfy({
                  !readLaneSockets.contains($0) && $0 != metadataSocket
              }),
              fallbackHost.count < 256,
              rdmaDevice.count < 64,
              !shareName.isEmpty, shareName.count <= 64 else {
            throw TLProductError.invalidConfiguration("unsafe broker credential dimensions")
        }
        // The record ends with the region an RDMA data lane shares with the
        // Agent and the ID of the Agent's link (regionName, regionBytes,
        // linkID). They stay zero in a credential that names no region: a
        // TCP lane's and the metadata sibling's.
        let regionName = Array((region?.name ?? "").utf8)
        if let region {
            guard !initialTCP,
                  !regionName.isEmpty,
                  regionName.count <= TLLinkRegionName.maximumBytes,
                  !regionName.contains(0), region.bytes != 0,
                  region.linkID.count == 16,
                  region.linkID.contains(where: { $0 != 0 }) else {
                throw TLProductError.invalidConfiguration(
                    "unsafe broker credential region")
            }
        }
        var bytes = [UInt8](repeating: 0, count: responseBytes)
        store(responseMagic, in: &bytes, at: 0)
        store(protocolVersion, in: &bytes, at: 4)
        store(UInt32(0), in: &bytes, at: 8)
        let flags: UInt32 = (connection.cachedAccess == .readOnly ? 0 : 1) |
            (initialTCP ? 2 : 0)
        store(flags, in: &bytes, at: 12)
        store(connection.cachedPort, in: &bytes, at: 16)
        store(UInt16(address.count), in: &bytes, at: 18)
        store(UInt16(fallbackHost.count), in: &bytes, at: 20)
        store(UInt16(rdmaDevice.count), in: &bytes, at: 22)
        store(UInt32(shareName.count), in: &bytes, at: 24)
        store(UInt32(0), in: &bytes, at: 28)
        bytes.replaceSubrange(32..<(32 + address.count), with: address)
        bytes.replaceSubrange(96..<(96 + fallbackHost.count), with: fallbackHost)
        bytes.replaceSubrange(352..<(352 + shareName.count), with: shareName)
        var trustID = connection.peerTrustID.uuid
        withUnsafeBytes(of: &trustID) { source in
            bytes.replaceSubrange(416..<432, with: source)
        }
        var shareID = connection.remoteShareID.uuid
        withUnsafeBytes(of: &shareID) { source in
            bytes.replaceSubrange(432..<448, with: source)
        }
        bytes.replaceSubrange(448..<(448 + rdmaDevice.count), with: rdmaDevice)
        if !initialTCP, let route = selection.rdmaRoute {
            bytes.replaceSubrange(512..<528, with: route.clientGID)
            bytes.replaceSubrange(528..<544, with: route.serverGID)
        }
        store(UInt32(readLaneSockets.count + 1), in: &bytes, at: 544)
        for (index, path) in readLaneSockets.enumerated() {
            let encoded = Array(path.utf8)
            guard !encoded.isEmpty, encoded.count < 104,
                  !encoded.contains(0), path.hasPrefix("/") else {
                throw TLProductError.invalidConfiguration("invalid read-lane broker path")
            }
            let offset = 548 + index * 104
            bytes.replaceSubrange(offset..<(offset + encoded.count), with: encoded)
        }
        if let path = metadataSocket {
            let encoded = Array(path.utf8)
            guard !encoded.isEmpty, encoded.count < 104,
                  !encoded.contains(0), path.hasPrefix("/") else {
                throw TLProductError.invalidConfiguration("invalid metadata broker path")
            }
            bytes.replaceSubrange(860..<(860 + encoded.count), with: encoded)
        }
        if let region {
            bytes.replaceSubrange(
                964..<(964 + regionName.count), with: regionName)
            store(region.bytes, in: &bytes, at: 996)
            bytes.replaceSubrange(1004..<1020, with: region.linkID)
        }
        // The count of the write lanes, then their socket paths.
        store(UInt32(writeLaneSockets.count), in: &bytes, at: 1020)
        for (index, path) in writeLaneSockets.enumerated() {
            let encoded = Array(path.utf8)
            guard !encoded.isEmpty, encoded.count < 104,
                  !encoded.contains(0), path.hasPrefix("/") else {
                throw TLProductError.invalidConfiguration("invalid write-lane broker path")
            }
            let offset = 1024 + index * 104
            bytes.replaceSubrange(offset..<(offset + encoded.count), with: encoded)
        }
        return Data(bytes)
    }

    /// `endOfFileIsProbe` says this read is the first of a message, where
    /// a peer that closed without sending anything is the sweep's liveness
    /// probe — a client that departed — rather than a truncated request.
    private static func readExactly(
        _ count: Int, from descriptor: Int32,
        deadlineNanoseconds: UInt64,
        endOfFileIsProbe: Bool = false
    ) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var completed = 0
        while completed < count {
            let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
            guard nowNanoseconds < deadlineNanoseconds else {
                throw TLProductError.system(
                    "Credential request exceeded its exchange deadline.")
            }
            let remainingNanoseconds = deadlineNanoseconds - nowNanoseconds
            let roundedMilliseconds = remainingNanoseconds / 1_000_000 +
                (remainingNanoseconds % 1_000_000 == 0 ? 0 : 1)
            var readiness = pollfd(
                fd: descriptor, events: Int16(POLLIN), revents: 0)
            let pollResult = Darwin.poll(
                &readiness, 1,
                Int32(min(UInt64(Int32.max), max(1, roundedMilliseconds))))
            if pollResult < 0 && errno == EINTR { continue }
            guard pollResult > 0 else {
                throw TLProductError.system(
                    "Credential request exceeded its exchange deadline.")
            }
            let received = bytes.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress!.advanced(by: completed), count - completed)
            }
            if received < 0 && errno == EINTR { continue }
            if received == 0 && completed == 0 && endOfFileIsProbe {
                throw TLCredentialBrokerDepartedClient()
            }
            guard received > 0 else {
                throw TLProductError.system("Credential request ended unexpectedly.")
            }
            completed += received
        }
        return bytes
    }

    private static func milliseconds(forSeconds seconds: Int32) -> Int32 {
        guard seconds > 0 else { return 0 }
        guard seconds <= Int32.max / 1_000 else { return Int32.max }
        return seconds * 1_000
    }

    /// Whether the module that sent a request has closed its end since. It
    /// sends nothing after its request, so any readiness on the socket is
    /// end-of-file, a reset or a hang-up.
    static func clientHasLeft(_ descriptor: Int32) -> Bool {
        var readiness = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return Darwin.poll(&readiness, 1, 0) > 0
    }

    /// The request a connected client sent, read and checked — this user's
    /// process, the broker's protocol, this connection — and what it was;
    /// or `TLCredentialBrokerDepartedClient` for a client that is gone with
    /// nothing left to answer.
    ///
    /// The socket is read before it is protected for a write, and only a
    /// credential request is protected at all, because only a credential
    /// request is answered on the socket it arrived on. The module's two
    /// reports are written and closed at once, and so is the sweep's probe;
    /// a client that has closed leaves its socket readable — whatever it
    /// sent is buffered, then end of file — but shut down in both
    /// directions, and the kernel refuses every option on such a socket
    /// with `EINVAL`. Protecting first turned every report the module sends
    /// the ordinary way into a rejected request, and a resume that had
    /// handed its credential over failed on the module's word that it took.
    static func validatedRequest(
        from descriptor: Int32, connectionID: UUID,
        exchangeTimeoutMilliseconds: Int32
    ) throws -> TLCredentialBrokerRequestLifecycle.Request {
        do {
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw TLProductError.system(
                    "Could not protect the credential exchange: \(String(cString: strerror(errno)))")
            }
            let exchangeDeadlineNanoseconds =
                TLMonotonicTimePolicy.addingSaturated(
                    UInt64(max(1, exchangeTimeoutMilliseconds)) * 1_000_000,
                    to: DispatchTime.now().uptimeNanoseconds)
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            guard getpeereid(descriptor, &peerUID, &peerGID) == 0,
                  peerUID == geteuid() else {
                throw TLCredentialBrokerClientRequestError.rejected(
                    "The credential request was rejected.")
            }
            let request = try readExactly(
                requestBytes, from: descriptor,
                deadlineNanoseconds: exchangeDeadlineNanoseconds,
                endOfFileIsProbe: true)
            let requestMagic = uint32(request, at: 0)
            guard (requestMagic == self.requestMagic ||
                   requestMagic == readOnlyIntentMagic ||
                   requestMagic == readWriteIntentMagic ||
                   requestMagic == terminalMagic ||
                   requestMagic == resumeReportMagic ||
                   requestMagic == handoverNoticeMagic),
                  uint32(request, at: 4) == protocolVersion else {
                throw TLCredentialBrokerClientRequestError.rejected(
                    "The credential request was rejected.")
            }
            var uuid = connectionID.uuid
            let expectedID = withUnsafeBytes(of: &uuid) { Array($0) }
            guard Array(request[8..<24]) == expectedID else {
                throw TLCredentialBrokerClientRequestError.rejected(
                    "The credential request was rejected.")
            }
            if requestMagic == terminalMagic { return .terminal }
            if requestMagic == handoverNoticeMagic {
                // Kept open and written to later: the write must not raise
                // SIGPIPE at a volume that went away, and is bounded.
                let refusal = protectAcceptedSocket(
                    descriptor,
                    timeoutMilliseconds: max(1, exchangeTimeoutMilliseconds))
                guard refusal == 0 else {
                    throw TLProductError.system(
                        "Could not protect the handover notice: \(String(cString: strerror(refusal)))")
                }
                return .handoverNotice
            }
            if requestMagic == resumeReportMagic {
                // The report carries its outcome past the request every
                // message shares, so the extra word is read only once the
                // magic says one was sent.
                let reported = try readExactly(
                    resumeReportBytes - requestBytes, from: descriptor,
                    deadlineNanoseconds: exchangeDeadlineNanoseconds)
                guard let outcome = TLCredentialBrokerResumeOutcome(
                    rawValue: uint32(reported, at: 0)) else {
                    throw TLCredentialBrokerClientRequestError.rejected(
                        "The credential request was rejected.")
                }
                return .resumeReport(outcome)
            }
            // A credential request is answered on this socket, so the
            // answer's write is bounded and cannot raise SIGPIPE. A module
            // that closed between its request and this point is one whose
            // own wait ran out, and its request is not one to answer.
            let refusal = protectAcceptedSocket(
                descriptor,
                timeoutMilliseconds: max(1, exchangeTimeoutMilliseconds))
            guard refusal == 0 else {
                if refusal == EINVAL, peerHasClosed(descriptor) {
                    throw TLCredentialBrokerDepartedClient()
                }
                throw TLProductError.system(
                    "Could not protect the credential exchange: \(String(cString: strerror(refusal)))")
            }
            if requestMagic == readOnlyIntentMagic { return .mountedCredential(.readOnly) }
            if requestMagic == readWriteIntentMagic { return .mountedCredential(.readWrite) }
            return .credential
        } catch let departed as TLCredentialBrokerDepartedClient {
            throw departed
        } catch let rejection as TLCredentialBrokerClientRequestError {
            throw rejection
        } catch {
            throw TLCredentialBrokerClientRequestError.rejected(
                "The credential request was rejected: " +
                    error.localizedDescription)
        }
    }

    /// A standing volume owns its intent. A new mount asks for the share's
    /// catalog grant, while the authenticated server still decides whether
    /// to grant the requested access during every primary and auxiliary
    /// handshake.
    static func credentialAccess(
        for request: TLCredentialBrokerRequestLifecycle.Request,
        catalogAccess: TLShareAccess
    ) -> TLShareAccess {
        if case .mountedCredential(let access) = request { return access }
        return catalogAccess
    }

    /// Sets what an answer written to an accepted socket needs — no
    /// `SIGPIPE`, and both directions bounded by the exchange timeout — and
    /// answers the errno of the first option the kernel refused, or 0.
    private static func protectAcceptedSocket(
        _ descriptor: Int32, timeoutMilliseconds: Int32
    ) -> Int32 {
        var enabled: Int32 = 1
        let boundedTimeout = max(1, timeoutMilliseconds)
        var timeout = timeval(
            tv_sec: Int(boundedTimeout / 1_000),
            tv_usec: Int32((boundedTimeout % 1_000) * 1_000))
        let noSignal: Int32 = withUnsafePointer(to: &enabled) {
            setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, $0,
                socklen_t(MemoryLayout<Int32>.size)) == 0 ? 0 : errno
        }
        if noSignal != 0 { return noSignal }
        let receiveTimeout: Int32 = withUnsafePointer(to: &timeout) {
            setsockopt(
                descriptor, SOL_SOCKET, SO_RCVTIMEO, $0,
                socklen_t(MemoryLayout<timeval>.size)) == 0 ? 0 : errno
        }
        if receiveTimeout != 0 { return receiveTimeout }
        let sendTimeout: Int32 = withUnsafePointer(to: &timeout) {
            setsockopt(
                descriptor, SOL_SOCKET, SO_SNDTIMEO, $0,
                socklen_t(MemoryLayout<timeval>.size)) == 0 ? 0 : errno
        }
        return sendTimeout
    }

    /// Whether the client on an accepted socket has closed its end with
    /// nothing more to read: a nonblocking peek that finds end of file.
    private static func peerHasClosed(_ descriptor: Int32) -> Bool {
        var byte: UInt8 = 0
        return Darwin.recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
    }

    /// Lifts the exchange timeouts off a socket that becomes the relay, or
    /// throws `TLCredentialBrokerDepartedClient` for a module that closed
    /// after taking its answer.
    private static func clearAcceptedSocketTimeouts(_ descriptor: Int32) throws {
        var timeout = timeval()
        let receive: Int32 = withUnsafePointer(to: &timeout) {
            setsockopt(
                descriptor, SOL_SOCKET, SO_RCVTIMEO, $0,
                socklen_t(MemoryLayout<timeval>.size)) == 0 ? 0 : errno
        }
        let send: Int32 = receive != 0 ? 0 : withUnsafePointer(to: &timeout) {
            setsockopt(
                descriptor, SOL_SOCKET, SO_SNDTIMEO, $0,
                socklen_t(MemoryLayout<timeval>.size)) == 0 ? 0 : errno
        }
        let refusal = receive != 0 ? receive : send
        guard refusal == 0 else {
            if refusal == EINVAL, peerHasClosed(descriptor) {
                throw TLCredentialBrokerDepartedClient()
            }
            throw TLProductError.system(
                "Could not configure the authenticated relay: \(String(cString: strerror(refusal)))")
        }
    }

    /// Writes all of `data`, or throws `TLCredentialBrokerDepartedClient`
    /// for a peer that closed — the socket carries `SO_NOSIGPIPE`, so a
    /// closed peer is `EPIPE` and not a signal.
    private static func writeExactly(_ data: Data, to descriptor: Int32) throws {
        var completed = 0
        while completed < data.count {
            let sent = data.withUnsafeBytes { raw in
                Darwin.write(descriptor, raw.baseAddress!.advanced(by: completed),
                             data.count - completed)
            }
            if sent < 0 {
                let failure = errno
                if failure == EINTR { continue }
                if failure == EPIPE { throw TLCredentialBrokerDepartedClient() }
            }
            guard sent > 0 else {
                throw TLProductError.system("Credential response could not be delivered.")
            }
            completed += sent
        }
    }

    private static func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        withUnsafeMutableBytes(of: &value) { target in
            target.copyBytes(from: bytes[offset..<(offset + 4)])
        }
        return UInt32(bigEndian: value)
    }

    private static func store<T: FixedWidthInteger>(
        _ value: T, in bytes: inout [UInt8], at offset: Int
    ) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { source in
            bytes.replaceSubrange(offset..<(offset + source.count), with: source)
        }
    }
}

struct TLProductConfiguration: Codable, Equatable, Sendable {
    var version = 7
    var shares: [TLShareDefinition] = []
    var connections: [TLRemoteMountDefinition] = []
    var peerTrusts: [TLPeerTrust] = []
    var peerTrustTransactions: [TLPeerTrustTransaction] = []
}

final class TLRuntimeLease {
    /// How long a held lock is asked again before the answer stands.
    static let busyRecheckNanoseconds: UInt64 = 100_000_000

    private var descriptor: Int32

    /// `now` is the clock the recheck bound is read on, and `recheckPause`
    /// runs between two asks of a held lock. Only tests pass either.
    init(
        lockURL: URL, unavailableMessage: String, inheritedByExec: Bool,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        recheckPause: () -> Void = { usleep(1_000) }
    ) throws {
        let openedDescriptor = open(
            lockURL.path,
            O_CREAT | O_RDWR | O_NOFOLLOW | (inheritedByExec ? 0 : O_CLOEXEC),
            mode_t(0o600))
        guard openedDescriptor >= 0 else {
            throw TLProductError.system(
                "Could not open the runtime lock: \(String(cString: strerror(errno)))")
        }
        let leaseDescriptor: Int32
        if openedDescriptor <= STDERR_FILENO {
            // The copy is made close-on-exec at once unless the lease is
            // meant for a child: a child spawned before the flags below
            // are set would otherwise carry the lock for its whole life.
            leaseDescriptor = fcntl(
                openedDescriptor,
                inheritedByExec ? F_DUPFD : F_DUPFD_CLOEXEC,
                STDERR_FILENO + 1)
            let savedError = errno
            close(openedDescriptor)
            guard leaseDescriptor >= 0 else {
                throw TLProductError.system(
                    "Could not reserve the runtime lock: \(String(cString: strerror(savedError)))")
            }
        } else {
            leaseDescriptor = openedDescriptor
        }
        guard fchmod(leaseDescriptor, 0o600) == 0 else {
            let savedError = errno
            close(leaseDescriptor)
            throw TLProductError.system(
                "Could not configure the runtime lock: \(String(cString: strerror(savedError)))")
        }
        do {
            try Self.lockExclusively(
                leaseDescriptor, unavailableMessage: unavailableMessage,
                now: now, recheckPause: recheckPause)
        } catch {
            close(leaseDescriptor)
            throw error
        }
        let descriptorFlags = inheritedByExec ? 0 : FD_CLOEXEC
        if fcntl(leaseDescriptor, F_SETFD, descriptorFlags) != 0 {
            let savedError = errno
            close(leaseDescriptor)
            throw TLProductError.system(
                "Could not configure the runtime lock: \(String(cString: strerror(savedError)))")
        }
        descriptor = leaseDescriptor
    }

    /// Takes the lock without waiting for a holder to let go. A lease
    /// released a moment ago can still read as held: a child its process
    /// is spawning carries the parent's descriptors until it execs,
    /// close-on-exec ones included, and the lock lives as long as any copy
    /// does. The Agent releases and retakes a connection's lease in one
    /// process — a session ends, and the next Connect or Reconnect starts
    /// one — while its other threads spawn system tools. That window is one
    /// exec long, so a held answer is asked again for a short bound before
    /// it is believed. A lock still held then is `busy`, kept apart from a
    /// lock that could not be taken at all: a connect session refused its
    /// connection's lease has taken nothing and mounted nothing, and says
    /// so with its exit status.
    private static func lockExclusively(
        _ descriptor: Int32, unavailableMessage: String,
        now: () -> UInt64, recheckPause: () -> Void
    ) throws {
        let deadline = TLMonotonicTimePolicy.addingSaturated(
            busyRecheckNanoseconds, to: now())
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let refusal = errno
            guard refusal == EWOULDBLOCK else {
                throw TLProductError.system(
                    "Could not take the runtime lock: \(String(cString: strerror(refusal)))")
            }
            guard now() < deadline else {
                throw TLProductError.busy(unavailableMessage)
            }
            recheckPause()
        }
    }

    func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

final class TLRemoteMountPreflight {
    let peerTrustID: UUID
    let remoteShareID: UUID
    fileprivate let existingConnectionID: UUID?
    fileprivate let runtimeLease: TLRuntimeLease?

    fileprivate init(
        peerTrustID: UUID, remoteShareID: UUID,
        existingConnectionID: UUID?,
        runtimeLease: TLRuntimeLease?
    ) {
        self.peerTrustID = peerTrustID
        self.remoteShareID = remoteShareID
        self.existingConnectionID = existingConnectionID
        self.runtimeLease = runtimeLease
    }
}

enum TLProductError: LocalizedError {
    case invalidName(String)
    case invalidPath(String)
    case invalidAddress(String)
    case duplicateName(String)
    case duplicatePort(UInt16)
    case notFound(String)
    case invalidConfiguration(String)
    case staleState(String)
    /// The same request, identified by the ID the caller proposed, was
    /// already committed with different terms; a replay may not quietly
    /// become a second, different record.
    case conflictingRequest(String)
    /// A runtime lease another holder has: what it guards is already
    /// running or changing. That is an answer to wait on, not a fault.
    case busy(String)
    case system(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let name):
            return "Invalid name '\(name)'. Use 1–64 letters A–Z, numbers, spaces, dots, dashes, or underscores, starting with a letter or number."
        case .invalidPath(let path): return "Invalid directory path: \(path)"
        case .invalidAddress(let address): return "Invalid IPv4 or scoped link-local IPv6 address: \(address)"
        case .duplicateName(let name): return "A definition named '\(name)' already exists."
        case .duplicatePort(let port): return "Port \(port) is already assigned to another share."
        case .notFound(let name): return "No definition named '\(name)' exists."
        case .invalidConfiguration(let detail):
            return "Invalid RotorFS configuration: \(detail)"
        case .staleState(let detail): return detail
        case .conflictingRequest(let detail): return detail
        case .busy(let detail): return detail
        case .system(let detail): return detail
        }
    }
}

/// Reset RotorFS… erased nothing. `configurationReadable`: it found a
/// configuration it can read — the App offered it for one that has since
/// become readable, or that a repair of its mode made readable.
/// `volumesMounted`: a RotorFS volume is still mounted, and the saved
/// connection it was mounted from is what the reset would take away.
enum TLConfigurationResetRefusal: LocalizedError, Equatable {
    case configurationReadable
    case volumesMounted

    var errorDescription: String? {
        switch self {
        case .configurationReadable:
            return "The RotorFS configuration can be read, so it was not reset."
        case .volumesMounted:
            return "A RotorFS volume is still mounted, so the configuration was not reset."
        }
    }
}

enum TLConfigurationSaveStage: String, CaseIterable, Sendable {
    case temporaryCreate
    case temporaryWrite
    case temporaryPermissions
    case temporaryFileSync
    case rename
    case directoryOpen
    case directorySync
}

enum TLConfigurationAmbiguousObservation: String, Equatable, Sendable {
    case missing
    case unreadable
    case invalid
    case thirdConfiguration
    case unsynchronizedDirectory
}

enum TLConfigurationCommitError: LocalizedError, Equatable, Sendable {
    case uncommitted(stage: TLConfigurationSaveStage, detail: String)
    case ambiguous(
        stage: TLConfigurationSaveStage,
        observation: TLConfigurationAmbiguousObservation,
        detail: String)

    var errorDescription: String? {
        switch self {
        case .uncommitted(let stage, let detail):
            return "The RotorFS configuration change was not committed at " +
                "\(stage.rawValue): \(detail)"
        case .ambiguous(let stage, let observation, let detail):
            return "The RotorFS configuration commit is ambiguous after " +
                "\(stage.rawValue) (\(observation.rawValue)): \(detail)"
        }
    }
}

final class TLProductStore {
    static let currentVersion = 7
    /// The Agent's app-scoped bookmark for a share is a few KiB.
    static let maximumShareBookmarkBytes = 64 * 1024
    static let maximumShares = 128
    /// A persisted peer catalog is bounded like the wire catalog it copies;
    /// the three byte bounds mirror `RotorFSPeerControlConstants`, which is
    /// outside this file's narrowest compile list.
    static let maximumCatalogShares = maximumShares
    static let maximumCatalogShareNameBytes = 255
    static let maximumCatalogUnavailableReasonBytes = 512
    static let maximumHardwareModelBytes = 64
    /// The whole configuration file, read and written, sized from the
    /// capacities above so a valid configuration never reaches it and only
    /// a corrupt or foreign file does: 128 shares whose 64 KiB bookmarks
    /// encode to about 11 MiB of base64, 64 active trusts whose 128-row
    /// catalogs with 255-byte names and 512-byte reasons take about 8 MiB,
    /// and route hints, tombstones and transactions well under 1 MiB more,
    /// all pretty-printed. 32 MiB leaves that worst case a wide margin.
    static let maximumConfigurationBytes = 32 * 1024 * 1024
    static let maximumPeerTrusts = 128
    static let maximumActivePeerTrusts = 64
    static let maximumRouteHintsPerPeer = 8
    static let maximumPeerTrustTransactions = maximumPeerTrusts
    static let maximumPeerTrustTransactionLifetime: TimeInterval = 5 * 60
    static let maximumOrphanConfigurationTempsPerPass = 16
    static let maximumConfigurationDirectoryEntriesPerCleanup = 1024
    private static let shareRuntimeUnavailable =
        "This share is already running or changing."
    private static let shareLifecycleUnavailable =
        "This share has a foreground start or access change in progress."
    private static let connectionRuntimeUnavailable =
        "This connection is already active or changing."
    private static let remoteMountMutationUnavailable =
        "Another remote mount change is already in progress."
    let configurationURL: URL
    private let saveFault: ((TLConfigurationSaveStage) -> Int32?)?
    /// Told when a blocking caller finds the configuration lock held
    /// elsewhere, just before it waits for it. Only tests pass one.
    private let lockContended: (() -> Void)?

    init(
        configurationURL: URL? = nil,
        saveFault: ((TLConfigurationSaveStage) -> Int32?)? = nil,
        lockContended: (() -> Void)? = nil
    ) {
        self.configurationURL =
            configurationURL ?? Self.defaultConfigurationURL()
        self.saveFault = saveFault
        self.lockContended = lockContended
    }

    static func defaultConfigurationURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["ROTORFS_CONFIG_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("config.json", isDirectory: false)
        }
        guard let container = RotorFSGroupContainer.url(
            environment: environment) else {
            // No App Group container means a broken installation rather
            // than a supported layout; this keeps the store addressable
            // so the failure is reported instead of crashing.
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return support
                .appendingPathComponent("RotorFS", isDirectory: true)
                .appendingPathComponent("config.json", isDirectory: false)
        }
        return container
            .appendingPathComponent("Configuration", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    /// With `giveUp`, the load waits on a configuration lock held
    /// elsewhere only until it answers true, and then throws.
    func load(
        givingUpWhen giveUp: (() -> Bool)? = nil
    ) throws -> TLProductConfiguration {
        return try withConfigurationLock(givingUpWhen: giveUp) {
            try loadCurrentConfigurationUnderLock()
        }
    }


    private func readConfigurationData() throws -> Data? {
        let directory = configurationURL.deletingLastPathComponent()
        var directoryMetadata = stat()
        if lstat(directory.path, &directoryMetadata) != 0 {
            guard errno == ENOENT else {
                throw TLProductError.system(
                    "Could not inspect the configuration directory: \(String(cString: strerror(errno)))")
            }
            return nil
        }
        guard (directoryMetadata.st_mode & S_IFMT) == S_IFDIR,
              (directoryMetadata.st_mode & 0o777) == 0o700 else {
            throw TLProductError.invalidConfiguration(
                "the configuration directory must be a private mode-0700 real directory")
        }
        let descriptor = open(configurationURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP {
                throw TLProductError.invalidConfiguration(
                    "the configuration file must not be a symbolic link")
            }
            throw TLProductError.system(
                "Could not open the configuration: \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw TLProductError.system(
                "Could not inspect the configuration: \(String(cString: strerror(errno)))")
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              (metadata.st_mode & 0o777) == 0o600 else {
            throw TLProductError.invalidConfiguration(
                "the configuration file must be a private mode-0600 regular file")
        }
        let maximumBytes = Self.maximumConfigurationBytes
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else {
                throw TLProductError.system(
                    "Could not read the configuration: \(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            guard data.count <= maximumBytes - Int(count) else {
                throw TLProductError.invalidConfiguration(
                    "the configuration file exceeds 32 MiB")
            }
            data.append(contentsOf: buffer.prefix(Int(count)))
        }
        return data
    }

    private func storedVersion(in data: Data) throws -> Int {
        struct VersionProbe: Decodable { var version: Int }
        do {
            return try JSONDecoder().decode(
                VersionProbe.self, from: data).version
        } catch {
            throw TLProductError.invalidConfiguration(
                "the stored schema version is missing or malformed")
        }
    }

    private func decodeCurrentConfiguration(
        _ data: Data
    ) throws -> TLProductConfiguration {
        let storedVersion = try storedVersion(in: data)
        guard storedVersion == Self.currentVersion else {
            throw TLProductError.invalidConfiguration(
                "configuration schema \(storedVersion) is not supported by this version of RotorFS")
        }
        var configuration: TLProductConfiguration
        do {
            configuration = try JSONDecoder().decode(
                TLProductConfiguration.self, from: data)
        } catch {
            throw TLProductError.invalidConfiguration(
                "the stored configuration could not be decoded (\(error))")
        }
        try validate(configuration)
        configuration.connections.sort(by: Self.remoteMountIsOrderedBefore)
        return configuration
    }

    private func loadCurrentConfigurationUnderLock() throws
        -> TLProductConfiguration
    {
        guard let data = try readConfigurationData() else {
            return TLProductConfiguration()
        }
        return try decodeCurrentConfiguration(data)
    }

    /// Saves a share under the ID the caller proposes. An explicit `name`
    /// is refused when a share already bears it; no name means the share is
    /// named after its folder by `uniqueShareName(preferred:existing:)`,
    /// chosen under the same exclusive mutation that saves it, so two
    /// folders of one name become "Projects" and "Projects 2" whichever
    /// order they arrive in.
    ///
    /// The ID makes the request replayable. A caller whose reply was lost
    /// cannot tell a commit from a failure, and retrying with a fresh ID
    /// would export one folder twice under two names and two ports. So a
    /// share already saved under `id` is the answer to the same request:
    /// asked for again with the same folder and the same access it is
    /// returned unchanged, and asked for with a different folder or a
    /// different access it is a conflicting request, not a second share.
    /// The access is not reconciled here: changing a live share's access
    /// has to pause the share and end the sessions it is serving, which is
    /// `RotorFSShareAccessChange`'s work and not a side effect of a create.
    func addShare(
        id: UUID = UUID(), name: String?, path: String, port: UInt16? = nil,
        readOnly: Bool = false, agentBookmark: Data? = nil
    ) throws -> TLShareDefinition {
        let explicitName = try name.map(Self.validatedName)
        let cleanPath = try Self.validatedSharePath(path)
        guard readOnly || FileManager.default.isWritableFile(atPath: cleanPath) else {
            throw TLProductError.invalidPath(
                "\(path) is not writable; choose Read only or a writable folder")
        }
        return try withExclusiveMutation { configuration in
            if let existing = configuration.shares.first(where: {
                $0.id == id
            }) {
                guard existing.path == cleanPath else {
                    throw TLProductError.conflictingRequest(
                        "This request already created the shared folder '\(existing.name)' for \(existing.path).")
                }
                guard existing.readOnly == readOnly else {
                    throw TLProductError.conflictingRequest(
                        "This request already created the shared folder '\(existing.name)' with \(existing.readOnly ? "Read only" : "Read & write") access.")
                }
                return existing
            }
            guard configuration.shares.count < Self.maximumShares else {
                throw TLProductError.invalidConfiguration(
                    "at most \(Self.maximumShares) shares are supported")
            }
            let cleanName: String
            if let explicitName {
                guard !configuration.shares.contains(where: {
                    $0.name.caseInsensitiveCompare(explicitName) == .orderedSame
                }) else { throw TLProductError.duplicateName(explicitName) }
                cleanName = explicitName
            } else {
                cleanName = try Self.validatedName(Self.uniqueShareName(
                    preferred: URL(fileURLWithPath: cleanPath).lastPathComponent,
                    existing: configuration.shares.map(\.name)))
            }
            let selectedPort = port ?? Self.firstAvailablePort(in: configuration)
            guard selectedPort > 0 else {
                throw TLProductError.invalidConfiguration("port zero is not allowed")
            }
            guard !configuration.shares.contains(where: { $0.port == selectedPort }) else {
                throw TLProductError.duplicatePort(selectedPort)
            }
            let share = TLShareDefinition(
                id: id, name: cleanName, path: cleanPath, port: selectedPort,
                readOnly: readOnly, agentBookmark: agentBookmark)
            configuration.shares.append(share)
            configuration.shares.sort {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            return share
        }
    }

    func removeShare(named name: String) throws {
        guard let share = try load().shares.first(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }) else { throw TLProductError.notFound(name) }
        try removeShare(id: share.id)
    }

    func removeShare(id: UUID) throws {
        let lease = try acquireShareRuntimeLease(id: id, inheritedByExec: false)
        try withExtendedLifetime(lease) {
            try withExclusiveMutation { configuration in
                guard let index = configuration.shares.firstIndex(where: { $0.id == id }) else {
                    throw TLProductError.notFound(id.uuidString)
                }
                configuration.shares.remove(at: index)
            }
        }
    }

    func setShareDesiredState(
        id: UUID, desiredState: TLShareDesiredState
    ) throws -> TLShareDefinition {
        return try withExclusiveMutation { configuration in
            guard let index = configuration.shares.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            configuration.shares[index].desiredState = desiredState
            return configuration.shares[index]
        }
    }

    func acquireShareRuntimeLease(
        id: UUID, inheritedByExec: Bool = false
    ) throws -> TLRuntimeLease {
        try prepareConfigurationDirectory()
        let lockURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(".share-\(id.uuidString.lowercased()).lock")
        let lease = try TLRuntimeLease(
            lockURL: lockURL,
            unavailableMessage: Self.shareRuntimeUnavailable,
            inheritedByExec: inheritedByExec)
        guard try load().shares.contains(where: { $0.id == id }) else {
            throw TLProductError.notFound(id.uuidString)
        }
        return lease
    }

    func acquireShareLifecycleFence(
        id: UUID, inheritedByExec: Bool = false
    ) throws -> TLRuntimeLease {
        try prepareConfigurationDirectory()
        let lockURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(
                ".share-\(id.uuidString.lowercased()).lifecycle.lock")
        let lease = try TLRuntimeLease(
            lockURL: lockURL,
            unavailableMessage: Self.shareLifecycleUnavailable,
            inheritedByExec: inheritedByExec)
        return lease
    }

    func prepareRemoteMount(
        peerTrustID: UUID, remoteShareID: UUID,
        cachedPeerName: String, cachedShareName: String
    ) throws -> TLRemoteMountPreflight {
        guard remoteShareID != Self.zeroUUID else {
            throw TLProductError.invalidConfiguration(
                "the remote share ID cannot be zero")
        }
        _ = Self.validatedPeerName(cachedPeerName)
        _ = try Self.validatedRemoteDisplayName(
            cachedShareName, fallback: "Remote Share")
        let configuration = try load()
        guard configuration.peerTrusts.contains(where: {
            $0.id == peerTrustID && $0.state == .active
        }) else {
            throw TLProductError.invalidConfiguration(
                "the remote mount requires an active peer trust epoch")
        }
        let existing = configuration.connections.first(where: {
            $0.peerTrustID == peerTrustID &&
                $0.remoteShareID == remoteShareID
        })
        let runtimeLease = try existing.map {
            try acquireConnectionRuntimeLease(id: $0.id)
        }
        return TLRemoteMountPreflight(
            peerTrustID: peerTrustID, remoteShareID: remoteShareID,
            existingConnectionID: existing?.id,
            runtimeLease: runtimeLease)
    }

    func saveRemoteMount(
        _ preflight: TLRemoteMountPreflight, cachedPeerName: String,
        cachedShareName: String, cachedPort: UInt16,
        cachedAccess: TLShareAccess, catalogObservedAt: Date,
        beforeCommit: () throws -> Void
    ) throws -> TLRemoteMountDefinition {
        let cleanPeerName = Self.validatedPeerName(cachedPeerName)
        let cleanShareName = try Self.validatedRemoteDisplayName(
            cachedShareName, fallback: "Remote Share")
        guard cachedPort > 0 else {
            throw TLProductError.invalidConfiguration(
                "the remote share catalog entry is incomplete")
        }
        return try withExtendedLifetime(preflight.runtimeLease) {
            try withExclusiveMutation(beforeCommit: beforeCommit) { configuration in
                let existingIndex = preflight.existingConnectionID.flatMap { id in
                    configuration.connections.firstIndex(where: { $0.id == id })
                }
                if let existingID = preflight.existingConnectionID,
                   existingIndex == nil {
                    throw TLProductError.notFound(existingID.uuidString)
                }
                guard configuration.peerTrusts.contains(where: {
                    $0.id == preflight.peerTrustID && $0.state == .active
                }) else {
                    throw TLProductError.invalidConfiguration(
                        "the remote mount requires an active peer trust epoch")
                }
                let connection = TLRemoteMountDefinition(
                    id: preflight.existingConnectionID ?? UUID(),
                    peerTrustID: preflight.peerTrustID,
                    remoteShareID: preflight.remoteShareID,
                    cachedPeerName: cleanPeerName,
                    cachedShareName: cleanShareName,
                    cachedPort: cachedPort,
                    cachedAccess: cachedAccess,
                    catalogObservedAt: catalogObservedAt)
                if let existingIndex {
                    configuration.connections[existingIndex] = connection
                } else {
                    configuration.connections.append(connection)
                }
                configuration.connections.sort(by: Self.remoteMountIsOrderedBefore)
                return connection
            }
        }
    }

    func removeConnection(id: UUID) throws {
        let lease = try acquireConnectionRuntimeLease(id: id)
        try withExtendedLifetime(lease) {
            try withExclusiveMutation { configuration in
                guard let index = configuration.connections.firstIndex(where: { $0.id == id }) else {
                    throw TLProductError.notFound(id.uuidString)
                }
                let connection = configuration.connections[index]
                guard case .records([]) = TLMountSafety.findExactMounts(
                    connectionID: connection.id) else {
                    throw TLProductError.system(
                        "RotorFS could not prove that '\(connection.cachedShareName)' is unmounted. Eject it in Finder, then remove it.")
                }
                configuration.connections.remove(at: index)
            }
        }
    }

    @discardableResult
    func updateRemoteMountCatalog(
        id: UUID, cachedPeerName: String, cachedShareName: String,
        cachedPort: UInt16, cachedAccess: TLShareAccess,
        catalogObservedAt: Date
    ) throws -> TLRemoteMountDefinition {
        let cleanPeerName = Self.validatedPeerName(cachedPeerName)
        let cleanShareName = try Self.validatedRemoteDisplayName(
            cachedShareName, fallback: "Remote Share")
        guard cachedPort > 0 else {
            throw TLProductError.invalidConfiguration(
                "the remote share catalog entry is incomplete")
        }
        return try withExclusiveMutation { configuration in
            guard let index = configuration.connections.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString) }
            guard configuration.peerTrusts.contains(where: {
                $0.id == configuration.connections[index].peerTrustID &&
                    $0.state == .active
            }) else {
                throw TLProductError.invalidConfiguration(
                    "the remote catalog requires active peer trust")
            }
            configuration.connections[index].cachedPeerName = cleanPeerName
            configuration.connections[index].cachedShareName = cleanShareName
            configuration.connections[index].cachedPort = cachedPort
            configuration.connections[index].cachedAccess = cachedAccess
            configuration.connections[index].catalogObservedAt = catalogObservedAt
            configuration.connections.sort(by: Self.remoteMountIsOrderedBefore)
            return configuration.connections.first(where: { $0.id == id })!
        }
    }

    func acquireConnectionRuntimeLease(id: UUID) throws -> TLRuntimeLease {
        try prepareConfigurationDirectory()
        let lockURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(".connection-\(id.uuidString.lowercased()).lock")
        let lease = try TLRuntimeLease(
            lockURL: lockURL,
            unavailableMessage: Self.connectionRuntimeUnavailable,
            inheritedByExec: false)
        guard try load().connections.contains(where: { $0.id == id }) else {
            throw TLProductError.notFound(id.uuidString)
        }
        return lease
    }

    func acquireRemoteMountMutationLease() throws -> TLRuntimeLease {
        try prepareConfigurationDirectory()
        let lockURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(".remote-mount-mutation.lock")
        return try TLRuntimeLease(
            lockURL: lockURL,
            unavailableMessage: Self.remoteMountMutationUnavailable,
            inheritedByExec: false)
    }

    func acquireIdentityRenewalLeases() throws -> [TLRuntimeLease] {
        // The fence must cover the moved inventory and its leases.
        try prepareConfigurationDirectory()
        let configurationLease = try TLRuntimeLease(
            lockURL: configurationURL.deletingLastPathComponent()
                .appendingPathComponent(".config.lock", isDirectory: false),
            unavailableMessage:
                "The RotorFS configuration is changing. Try identity renewal again.",
            inheritedByExec: false)
        try cleanupOrphanConfigurationTempsUnderLock()
        let configuration = try loadCurrentConfigurationUnderLock()
        var leases = [configurationLease]
        for share in configuration.shares.sorted(by: {
            Self.canonicalUUID($0.id) < Self.canonicalUUID($1.id)
        }) {
            do {
                leases.append(try TLRuntimeLease(
                    lockURL: configurationURL.deletingLastPathComponent()
                        .appendingPathComponent(
                            ".share-\(share.id.uuidString.lowercased()).lock"),
                    unavailableMessage: Self.shareRuntimeUnavailable,
                    inheritedByExec: false))
            } catch {
                throw TLProductError.system(
                    "Stop foreground share '\(share.name)' before renewing the RotorFS identity. " +
                    error.localizedDescription)
            }
        }
        for connection in configuration.connections.sorted(by: {
            Self.canonicalUUID($0.id) < Self.canonicalUUID($1.id)
        }) {
            do {
                let lease = try TLRuntimeLease(
                    lockURL: configurationURL.deletingLastPathComponent()
                        .appendingPathComponent(
                            ".connection-\(connection.id.uuidString.lowercased()).lock"),
                    unavailableMessage: Self.connectionRuntimeUnavailable,
                    inheritedByExec: false)
                guard case .records([]) = TLMountSafety.findExactMounts(
                    connectionID: connection.id) else {
                    throw TLProductError.system(
                        "RotorFS could not prove that connection '\(connection.cachedShareName)' is unmounted.")
                }
                leases.append(lease)
            } catch {
                throw TLProductError.system(
                    "Eject '\(connection.cachedShareName)' in Finder before renewing " +
                    "the RotorFS identity. \(error.localizedDescription)")
            }
        }
        return leases
    }

    func peerTrust(
        id: UUID, givingUpWhen giveUp: (() -> Bool)? = nil
    ) throws -> TLPeerTrust {
        guard let trust = try load(givingUpWhen: giveUp).peerTrusts.first(
            where: { $0.id == id }) else {
            throw TLProductError.notFound(id.uuidString.lowercased())
        }
        return trust
    }

    func connection(id: UUID) throws -> TLRemoteMountDefinition {
        guard let connection = try load().connections.first(where: {
            $0.id == id
        }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
        return connection
    }

    func activePeerTrust(
        id: UUID, givingUpWhen giveUp: (() -> Bool)? = nil
    ) throws -> TLPeerTrust {
        let trust = try peerTrust(id: id, givingUpWhen: giveUp)
        guard trust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "peer trust \(id.uuidString.lowercased()) is not active")
        }
        return trust
    }

    func activePeerTrusts() throws -> [TLPeerTrust] {
        try load().peerTrusts.filter { $0.state == .active }.sorted {
            if $0.displayName.localizedCaseInsensitiveCompare($1.displayName) !=
                .orderedSame {
                return $0.displayName.localizedCaseInsensitiveCompare(
                    $1.displayName) == .orderedAscending
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// A described hardware model refreshes the stored one; a peer that
    /// describes none keeps the last one it gave.
    @discardableResult
    func recordAuthenticatedPeerContact(
        id: UUID, displayName: String, routeHint: TLPeerRouteHint,
        hardwareModel: String? = nil
    ) throws -> TLPeerTrust {
        let cleanName = Self.validatedPeerName(displayName)
        let cleanModel = hardwareModel.flatMap(Self.validatedHardwareModel)
        return try withExclusiveMutation { configuration in
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            guard configuration.peerTrusts[index].state == .active else {
                throw TLProductError.invalidConfiguration(
                    "only active peer trust can record authenticated contact")
            }
            configuration.peerTrusts[index].displayName = cleanName
            if let cleanModel {
                configuration.peerTrusts[index].hardwareModel = cleanModel
            }
            // A contact does not re-time or rewrite physical proof. A direct
            // route it carries is that route as the caller's reading of the
            // trust held it before the contact's round trip, and another
            // session's proof of the route may have landed since; a route the
            // trust still holds stays as that proof left it.
            if routeHint.rdmaDevice == nil ||
                !configuration.peerTrusts[index].routeHints.contains(where: {
                    $0.binding == routeHint.binding
                }) {
                Self.merge(routeHint, into: &configuration.peerTrusts[index])
            }
            return configuration.peerTrusts[index]
        }
    }

    /// The catalog an active trusted peer served, observed at `date`: the
    /// moment its response arrived, which callers capture before they wait
    /// for this mutation. Two fetches of one trust can run at once (a browse
    /// on the peer-verb queue beside a connect on the trust-verb queue), so
    /// the snapshot replaces the stored one whole only when it is at least
    /// as recent; an older response that lost the race leaves the newer
    /// catalog in place and returns the trust as it stands. Only an active
    /// epoch keeps a catalog.
    @discardableResult
    func recordPeerCatalog(
        id: UUID, catalog: [TLPeerCatalogShare], at date: Date = Date()
    ) throws -> TLPeerTrust {
        let snapshot = try Self.validatedCatalogSnapshot(
            TLPeerCatalogSnapshot(observedAt: date, shares: catalog))
        return try withExclusiveMutation { configuration in
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            guard configuration.peerTrusts[index].state == .active else {
                throw TLProductError.invalidConfiguration(
                    "only active peer trust can record a peer catalog")
            }
            if let stored = configuration.peerTrusts[index].lastCatalog,
               stored.observedAt > snapshot.observedAt {
                return configuration.peerTrusts[index]
            }
            configuration.peerTrusts[index].lastCatalog = snapshot
            return configuration.peerTrusts[index]
        }
    }

    func recordProbedDirectRoute(
        peerTrust: TLPeerTrust, selection: TLConnectionTransportSelection,
        at date: Date = Date()
    ) throws -> TLConnectionTransportSelection {
        try recordProbedDirectRoutes(
            peerTrust: peerTrust, selections: [selection], at: date)[0]
    }

    /// Validate the entire proof set before changing its bounded route cache.
    /// Inserting a new lane must not evict another selected lane before that
    /// lane's original binding has been checked.
    ///
    /// Each route is checked against the trust as it stands now, which can
    /// differ from the snapshot the selection came from. Another session's
    /// commit of the same route in between re-stamps its authentication
    /// time and changes nothing else. So a saved route whose binding is
    /// unchanged and whose time is no earlier than the snapshot's is still
    /// the route this proof is about, and the catalog contacts beside it
    /// are compared by binding alone. A route that left the trust, a
    /// binding that changed, a contact that appeared or went, and a trust
    /// that was revoked or replaced refuse the whole set. A route the
    /// snapshot did not hold must still be absent.
    func recordProbedDirectRoutes(
        peerTrust: TLPeerTrust, selections: [TLConnectionTransportSelection],
        at date: Date = Date()
    ) throws -> [TLConnectionTransportSelection] {
        guard peerTrust.state == .active, !selections.isEmpty,
              selections.count <= 4,
              Set(selections.map(\.endpointKey)).count == selections.count else {
            throw TLProductError.invalidConfiguration("the direct routes have not been proved")
        }
        let originals: [TLPeerRouteHint?] = try selections.map { selection in
            guard selection.kind == .rdma, selection.rdmaRoute?.isValid == true,
                  let device = selection.rdmaDevice,
                  (try? Self.validatedRDMADevice(device)) != nil,
                  (try? Self.validatedAddress(selection.host)) != nil,
                  !selection.host.contains("%") ||
                    selection.host.split(separator: "%").last.map({
                        device == "rdma_" + $0
                    }) == true else {
                throw TLProductError.invalidConfiguration("the direct route has not been proved")
            }
            let matches = peerTrust.routeHints.filter {
                $0.directAddress == selection.host && $0.rdmaDevice == device
            }
            let original = matches.first {
                $0.authenticatedAt == selection.authenticatedAt
            }
            guard original != nil ||
                    (matches.isEmpty && selection.host.contains("%")) else {
                throw TLProductError.invalidConfiguration(
                    "the trusted direct route changed during its proof")
            }
            return original
        }
        let contactSnapshots = try zip(selections, originals).map { selection, original in
            let host = try Self.validatedHost(selection.host)
            let port = original?.controlPort ?? 19_819
            let bindings = Set(peerTrust.routeHints.filter {
                host.contains("%") && $0.host == host && $0.controlPort == port
            }.map(\.binding))
            return (host: host, port: port, bindings: bindings)
        }
        return try withExclusiveMutation { configuration in
            guard let peerIndex = configuration.peerTrusts.firstIndex(where: {
                $0.id == peerTrust.id && $0.fingerprint == peerTrust.fingerprint &&
                    $0.state == .active
            }) else {
                throw TLProductError.invalidConfiguration(
                    "the trusted direct route changed during its proof")
            }
            // Validate every direct binding and coalesced catalog contact
            // before any lane can change or trim the shared route cache.
            let currents = try zip(selections, originals).enumerated().map {
                index, pair -> TLPeerRouteHint? in
                let (selection, original) = pair
                let contact = contactSnapshots[index]
                let current = configuration.peerTrusts[peerIndex].routeHints.first {
                    if let original { return $0.binding == original.binding }
                    return $0.directAddress == selection.host &&
                        $0.rdmaDevice == selection.rdmaDevice
                }
                let currentContacts = Set(configuration.peerTrusts[peerIndex].routeHints.filter {
                    contact.host.contains("%") && $0.host == contact.host &&
                        $0.controlPort == contact.port
                }.map(\.binding))
                let unchanged = switch (original, current) {
                case (nil, nil): true
                case let (original?, current?):
                    current.authenticatedAt >= original.authenticatedAt
                default: false
                }
                guard unchanged, currentContacts == contact.bindings else {
                    throw TLProductError.invalidConfiguration(
                        "the trusted direct route changed during its proof")
                }
                return current
            }
            let refreshed = try zip(selections, zip(originals, currents)).map {
                selection, saved in
                let (original, current) = saved
                // A route's time never moves back: a session that commits
                // after another one proved the same route keeps that later
                // time, which the other session's credential broker accepts.
                let authenticatedAt = max(
                    date, selection.authenticatedAt,
                    current?.authenticatedAt ?? date)
                var hint = original ?? TLPeerRouteHint(
                    host: selection.host, controlPort: 19_819,
                    directAddress: selection.host, rdmaDevice: selection.rdmaDevice,
                    authenticatedAt: authenticatedAt)
                hint.host = try Self.validatedHost(hint.host)
                hint.authenticatedAt = authenticatedAt
                hint.linkClass = .thunderbolt
                Self.merge(hint, into: &configuration.peerTrusts[peerIndex])
                return TLConnectionTransportSelection(
                    kind: selection.kind, host: selection.host,
                    rdmaDevice: selection.rdmaDevice, authenticatedAt: authenticatedAt,
                    linkClass: selection.linkClass, rdmaRoute: selection.rdmaRoute)
            }
            guard refreshed.allSatisfy({ selection in
                configuration.peerTrusts[peerIndex].routeHints.contains {
                    $0.directAddress == selection.host &&
                        $0.rdmaDevice == selection.rdmaDevice &&
                        $0.authenticatedAt == selection.authenticatedAt
                }
            }) else {
                throw TLProductError.invalidConfiguration(
                    "the proved route set could not fit the current route cache")
            }
            return refreshed
        }
    }

    @discardableResult
    func preparePeerTrust(
        id: UUID, fingerprint: TLSPKIFingerprint, displayName: String,
        routeHint: TLPeerRouteHint, at date: Date = Date(),
        beforeCommit: () throws -> Void
    ) throws -> TLPeerTrust {
        guard id != Self.zeroUUID else {
            throw TLProductError.invalidConfiguration(
                "a peer trust epoch cannot use the zero UUID")
        }
        let cleanName = Self.validatedPeerName(displayName)
        var requiresCancellationCheck = false
        return try withExclusiveMutation(beforeCommit: {
            if requiresCancellationCheck { try beforeCommit() }
        }) { configuration in
            Self.expirePeerTrustTransactions(
                in: &configuration, at: date)
            requiresCancellationCheck = configuration.peerTrustTransactions
                .first(where: { $0.trustID == id })?
                .hasActivationCommitment != true
            return try Self.preparePeerTrust(
                id: id, fingerprint: fingerprint, cleanName: cleanName,
                routeHint: routeHint, at: date,
                allowCommittedState: false, in: &configuration)
        }
    }

    /// Prepares one side of a trust transaction. `approval` is the mark a
    /// newly created epoch carries: the responder asks for
    /// `awaitingLocalApproval`, the requester for none. An epoch that
    /// already exists keeps the mark it has, so a prepare retry never
    /// asks the person here a second question, and the mark of an epoch
    /// that survives simultaneous prepares survives with it.
    @discardableResult
    func preparePeerTrustTransaction(
        _ transaction: TLPeerTrustTransaction,
        routeHint: TLPeerRouteHint, at date: Date = Date(),
        approval: TLPeerTrustApproval? = nil,
        beforeCommit: () throws -> Void
    ) throws -> TLPeerTrustPreparationResult {
        guard transaction.expiresAt > date else {
            throw TLProductError.invalidConfiguration(
                "the peer trust transaction has expired")
        }
        let cleanName = Self.validatedPeerName(transaction.peerName)
        var requiresCancellationCheck = false
        return try withExclusiveMutation(beforeCommit: {
            if requiresCancellationCheck { try beforeCommit() }
        }) { configuration in
            Self.expirePeerTrustTransactions(
                in: &configuration, at: date)
            if let existingIndex = configuration.peerTrustTransactions
                .firstIndex(where: {
                    $0.transactionID == transaction.transactionID
                }) {
                requiresCancellationCheck = !configuration
                    .peerTrustTransactions[existingIndex]
                    .hasActivationCommitment
                let savedTransaction = try Self.upsertPeerTrustTransaction(
                    transaction, in: &configuration)
                let peer = try Self.preparePeerTrust(
                    id: transaction.trustID,
                    fingerprint: transaction.peerFingerprint,
                    cleanName: cleanName, routeHint: routeHint, at: date,
                    allowCommittedState: true, approval: approval,
                    in: &configuration)
                return TLPeerTrustPreparationResult(
                    transaction: savedTransaction, peer: peer,
                    supersededTransaction: nil)
            }

            var supersededTransaction: TLPeerTrustTransaction?
            if let peerIndex = configuration.peerTrusts.firstIndex(where: {
                $0.id != transaction.trustID &&
                    $0.fingerprint == transaction.peerFingerprint &&
                    $0.state != .revoked
            }) {
                let existingPeer = configuration.peerTrusts[peerIndex]
                guard let existingTransactionIndex = configuration
                    .peerTrustTransactions.firstIndex(where: {
                        $0.trustID == existingPeer.id
                    }) else {
                    throw TLProductError.invalidConfiguration(
                        "the unfinished peer trust has no transaction")
                }
                let existingTransaction = configuration
                    .peerTrustTransactions[existingTransactionIndex]
                guard Self.sameArbitrationBinding(
                    existingTransaction, transaction) else {
                    throw TLProductError.invalidConfiguration(
                        "simultaneous peer trust transactions have different bindings")
                }
                guard !existingTransaction.hasActivationCommitment,
                      !transaction.hasActivationCommitment,
                      existingPeer.state == .prepared else {
                    throw TLProductError.staleState(
                        "An activation commitment already selected another peer trust transaction.")
                }
                requiresCancellationCheck = true
                if Self.canonicalUUID(existingTransaction.transactionID) <
                    Self.canonicalUUID(transaction.transactionID) {
                    return TLPeerTrustPreparationResult(
                        transaction: existingTransaction,
                        peer: existingPeer,
                        supersededTransaction: nil)
                }
                supersededTransaction = existingTransaction
                configuration.peerTrustTransactions.remove(
                    at: existingTransactionIndex)
                configuration.peerTrusts.remove(at: peerIndex)
            } else {
                requiresCancellationCheck = true
            }
            let savedTransaction = try Self.upsertPeerTrustTransaction(
                transaction, in: &configuration)
            let peer = try Self.preparePeerTrust(
                id: transaction.trustID,
                fingerprint: transaction.peerFingerprint,
                cleanName: cleanName, routeHint: routeHint, at: date,
                allowCommittedState: true, approval: approval,
                in: &configuration)
            return TLPeerTrustPreparationResult(
                transaction: savedTransaction, peer: peer,
                supersededTransaction: supersededTransaction)
        }
    }

    @discardableResult
    func commitPeerTrustActivation(
        _ transaction: TLPeerTrustTransaction, at date: Date = Date(),
        beforeCommit: () throws -> Void
    ) throws -> (transaction: TLPeerTrustTransaction, peer: TLPeerTrust) {
        guard transaction.expiresAt > date else {
            throw TLProductError.invalidConfiguration(
                "the peer trust transaction has expired")
        }
        guard transaction.hasCompleteActivationTranscript else {
            throw TLProductError.invalidConfiguration(
                "the peer trust activation transcript is incomplete")
        }
        var requiresCancellationCheck = false
        return try withExclusiveMutation(beforeCommit: {
            if requiresCancellationCheck { try beforeCommit() }
        }) { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
            // The confirmation gate, under the same lock as the write it
            // refuses: while the person here has not answered, the
            // commitment is not written, so neither record holds one and
            // the ordinary expiry still sweeps the unanswered request.
            guard configuration.peerTrusts.first(where: {
                $0.id == transaction.trustID
            })?.approval != .awaitingLocalApproval else {
                throw TLPeerTrustAwaitingApproval(trustID: transaction.trustID)
            }
            requiresCancellationCheck = configuration.peerTrustTransactions
                .first(where: {
                    $0.transactionID == transaction.transactionID
                })?.hasActivationCommitment != true
            let savedTransaction = try Self.upsertPeerTrustTransaction(
                transaction, in: &configuration)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == savedTransaction.trustID
            }) else {
                throw TLProductError.notFound(
                    savedTransaction.trustID.uuidString.lowercased())
            }
            guard Self.activationTransaction(
                savedTransaction,
                matches: configuration.peerTrusts[index]) else {
                throw TLProductError.invalidConfiguration(
                    "the peer trust transaction does not match its trust epoch")
            }
            switch configuration.peerTrusts[index].state {
            case .prepared:
                configuration.peerTrusts[index].state =
                    .activePendingConfirmation
                // The mark lives exactly as long as the prepared epoch:
                // an epoch holding an activation commitment was answered.
                configuration.peerTrusts[index].approval = nil
            case .activePendingConfirmation, .active:
                break
            case .revoking, .revoked:
                throw TLProductError.invalidConfiguration(
                    "the peer trust cannot accept an activation commitment")
            }
            return (savedTransaction, configuration.peerTrusts[index])
        }
    }

    @discardableResult
    func recoverPeerTrustActivation(
        _ transaction: TLPeerTrustTransaction, at date: Date = Date(),
        beforeCommit: () throws -> Void
    ) throws -> (transaction: TLPeerTrustTransaction, peer: TLPeerTrust) {
        guard transaction.hasCompleteActivationTranscript else {
            throw TLProductError.invalidConfiguration(
                "the recovered peer trust activation transcript is incomplete")
        }
        guard transaction.createdAt <= date else {
            throw TLProductError.invalidConfiguration(
                "the recovered peer trust activation transcript is not yet valid")
        }
        var requiresCancellationCheck = false
        return try withExclusiveMutation(beforeCommit: {
            if requiresCancellationCheck { try beforeCommit() }
        }) { configuration in
            guard let existing = configuration.peerTrustTransactions.first(
                where: { $0.transactionID == transaction.transactionID }
            ) else {
                throw TLProductError.notFound(
                    transaction.transactionID.uuidString.lowercased())
            }
            guard existing.trustID == transaction.trustID else {
                throw TLProductError.invalidConfiguration(
                    "the recovered peer trust transaction epoch does not match")
            }
            requiresCancellationCheck = !existing.hasActivationCommitment
            let savedTransaction = try Self.upsertPeerTrustTransaction(
                transaction, in: &configuration)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == savedTransaction.trustID
            }) else {
                throw TLProductError.notFound(
                    savedTransaction.trustID.uuidString.lowercased())
            }
            guard Self.activationTransaction(
                savedTransaction,
                matches: configuration.peerTrusts[index]) else {
                throw TLProductError.invalidConfiguration(
                    "the recovered peer trust transaction does not match its trust epoch")
            }
            switch configuration.peerTrusts[index].state {
            case .prepared:
                configuration.peerTrusts[index].state =
                    .activePendingConfirmation
                configuration.peerTrusts[index].approval = nil
            case .activePendingConfirmation, .active:
                break
            case .revoking, .revoked:
                throw TLProductError.invalidConfiguration(
                    "the peer trust cannot accept a recovered activation commitment")
            }
            return (savedTransaction, configuration.peerTrusts[index])
        }
    }

    @discardableResult
    func resolvePeerTrustActivation(
        transactionID: UUID, trustID: UUID, at date: Date = Date()
    ) throws -> (
        transaction: TLPeerTrustTransaction, peer: TLPeerTrust,
        didBecomeActive: Bool
    ) {
        try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
            guard let transaction = configuration.peerTrustTransactions.first(
                where: {
                    $0.transactionID == transactionID &&
                        $0.trustID == trustID
                }
            ) else {
                throw TLProductError.notFound(
                    transactionID.uuidString.lowercased())
            }
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == trustID
            }) else {
                throw TLProductError.notFound(trustID.uuidString.lowercased())
            }
            guard transaction.hasCompleteActivationTranscript,
                  Self.activationTransaction(
                    transaction,
                    matches: configuration.peerTrusts[index]) else {
                throw TLProductError.invalidConfiguration(
                    "the peer trust activation transcript does not match its trust epoch")
            }
            switch configuration.peerTrusts[index].state {
            case .activePendingConfirmation:
                configuration.peerTrusts[index].state = .active
                configuration.peerTrusts[index].activatedAt = date
                return (transaction, configuration.peerTrusts[index], true)
            case .active:
                return (transaction, configuration.peerTrusts[index], false)
            case .prepared, .revoking, .revoked:
                throw TLProductError.invalidConfiguration(
                    "the trust epoch is not ready for activation resolution")
            }
        }
    }

    @discardableResult
    func transitionPeerTrust(
        id: UUID, from expectedState: TLPeerTrustState,
        to newState: TLPeerTrustState, at date: Date = Date()
    ) throws -> TLPeerTrust {
        let legalTransition =
            (expectedState == .prepared &&
                newState == .activePendingConfirmation) ||
            (expectedState == .activePendingConfirmation &&
                newState == .active) ||
            (expectedState == .active && newState == .revoking) ||
            (expectedState == .revoking && newState == .revoked)
        guard legalTransition else {
            throw TLProductError.invalidConfiguration(
                "illegal peer trust state transition")
        }
        return try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(
                in: &configuration, at: date)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            if configuration.peerTrusts[index].state == newState {
                return configuration.peerTrusts[index]
            }
            guard configuration.peerTrusts[index].state == expectedState else {
                throw TLProductError.staleState(
                    "The peer trust state changed. Refresh and retry.")
            }
            if newState == .activePendingConfirmation || newState == .active {
                // A complete transcript is not expired by its retry
                // deadline.
                guard let transaction = configuration.peerTrustTransactions.first(
                    where: { $0.trustID == id }
                ), transaction.hasCompleteActivationTranscript else {
                    throw TLProductError.invalidConfiguration(
                        "the peer trust activation transcript is incomplete")
                }
            }
            configuration.peerTrusts[index].state = newState
            configuration.peerTrusts[index].approval = nil
            if newState == .active {
                configuration.peerTrusts[index].activatedAt = date
            } else if newState == .revoking {
                configuration.peerTrustTransactions.removeAll {
                    $0.trustID == id
                }
                // The cards stop showing a revoked Mac's folders.
                configuration.peerTrusts[index].lastCatalog = nil
            } else if newState == .revoked {
                configuration.peerTrusts[index].revokedAt = date
                configuration.peerTrusts[index].lastCatalog = nil
            }
            return configuration.peerTrusts[index]
        }
    }

    @discardableResult
    func acknowledgePeerRevocation(
        id: UUID, at date: Date = Date()
    ) throws -> TLPeerTrust {
        try withExclusiveMutation { configuration in
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            guard configuration.peerTrusts[index].state == .revoked,
                  let revokedAt = configuration.peerTrusts[index].revokedAt,
                  date >= revokedAt else {
                throw TLProductError.invalidConfiguration(
                    "only a revoked peer trust can acknowledge remote revocation")
            }
            if configuration.peerTrusts[index]
                .remoteRevocationAcknowledgedAt == nil {
                configuration.peerTrusts[index]
                    .remoteRevocationAcknowledgedAt = date
            }
            return configuration.peerTrusts[index]
        }
    }

    @discardableResult
    func upsertPeerTrustTransaction(
        _ transaction: TLPeerTrustTransaction, at date: Date = Date(),
        beforeCommit: () throws -> Void
    ) throws -> TLPeerTrustTransaction {
        guard transaction.expiresAt > date else {
            throw TLProductError.invalidConfiguration(
                "the peer trust transaction has expired")
        }
        var requiresCancellationCheck = false
        return try withExclusiveMutation(beforeCommit: {
            if requiresCancellationCheck { try beforeCommit() }
        }) { configuration in
            Self.expirePeerTrustTransactions(
                in: &configuration, at: date)
            requiresCancellationCheck = configuration.peerTrustTransactions
                .first(where: {
                    $0.transactionID == transaction.transactionID
                })?.hasActivationCommitment != true
            return try Self.upsertPeerTrustTransaction(
                transaction, in: &configuration)
        }
    }

    @discardableResult
    func expirePeerTrustTransactions(
        at date: Date = Date()
    ) throws -> [UUID] {
        try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
        }
    }

    @discardableResult
    func expirePeerTrustTransaction(
        transactionID: UUID, trustID: UUID, at date: Date = Date()
    ) throws -> TLPeerTrustTransaction? {
        try withExclusiveMutation { configuration in
            guard let transactionIndex = configuration
                .peerTrustTransactions.firstIndex(where: {
                    $0.transactionID == transactionID &&
                        $0.trustID == trustID
                }) else {
                if !configuration.peerTrustTransactions.contains(where: {
                    $0.transactionID == transactionID
                }) && !configuration.peerTrusts.contains(where: {
                    $0.id == trustID
                }) {
                    return nil
                }
                throw TLProductError.notFound(
                    transactionID.uuidString.lowercased())
            }
            let transaction =
                configuration.peerTrustTransactions[transactionIndex]
            guard transaction.expiresAt <= date,
                  !transaction.hasActivationCommitment else {
                throw TLProductError.invalidConfiguration(
                    "only an expired peer trust transaction without an activation commitment can be removed")
            }
            guard let peerIndex = configuration.peerTrusts.firstIndex(where: {
                $0.id == trustID
            }),
                  configuration.peerTrusts[peerIndex].state == .prepared,
                  Self.activationTransaction(
                    transaction,
                    matches: configuration.peerTrusts[peerIndex]) else {
                throw TLProductError.invalidConfiguration(
                    "the expired peer trust transaction does not match its prepared epoch")
            }
            configuration.peerTrustTransactions.remove(at: transactionIndex)
            configuration.peerTrusts.remove(at: peerIndex)
            return transaction
        }
    }

    /// The answer to a trust request: the epoch stops waiting and the
    /// requester's next commit goes through. Idempotent, because the
    /// question can be answered twice — from the sheet and from the menu
    /// bar — and because an epoch that is already active was answered
    /// long ago.
    ///
    /// It answers one question only, the one this Mac is being asked: a
    /// `prepared` epoch marked `awaitingLocalApproval`. The mark this
    /// Mac's own request carries while the other Mac decides,
    /// `awaitingRemoteApproval`, is not this Mac's to clear — clearing it
    /// would report an answer nobody gave, and leave the requester's own
    /// wait believing the other Mac had trusted it — so an epoch carrying
    /// it is refused rather than answered, and the wait that owns that
    /// mark ends it through `clearPeerTrustAwaitingRemoteApproval`. The
    /// mark is read inside the same mutation that clears it, so a request
    /// answered or swept a moment earlier cannot be answered again here.
    /// An epoch with no mark at all — answered already, committed, or
    /// active — is the idempotent no-op it has always been: nothing is
    /// left to approve, and saying so is not a failure.
    @discardableResult
    func approvePeerTrust(id: UUID, at date: Date = Date()) throws
        -> TLPeerTrust
    {
        try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            guard configuration.peerTrusts[index].approval !=
                    .awaitingRemoteApproval else {
                throw TLProductError.staleState(
                    "This Mac started that trust request, so the other Mac is the one that answers it.")
            }
            if configuration.peerTrusts[index].state == .prepared,
               configuration.peerTrusts[index].approval ==
                .awaitingLocalApproval {
                configuration.peerTrusts[index].approval = nil
            }
            return configuration.peerTrusts[index]
        }
    }

    /// The requester's own half of the wait: its prepared epoch says the
    /// other Mac is deciding, so its card and its sheet can say so. Only
    /// a prepared epoch waits, and the mark is idempotent for the retry
    /// that resumes one.
    @discardableResult
    func markPeerTrustAwaitingRemoteApproval(
        id: UUID, at date: Date = Date()
    ) throws -> TLPeerTrust {
        try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            guard configuration.peerTrusts[index].state == .prepared,
                  configuration.peerTrusts[index].approval !=
                    .awaitingLocalApproval else {
                throw TLProductError.invalidConfiguration(
                    "only a prepared peer trust epoch this Mac started can await the peer")
            }
            configuration.peerTrusts[index].approval = .awaitingRemoteApproval
            return configuration.peerTrusts[index]
        }
    }

    /// The end of that wait, however it ends: the answer the other Mac
    /// gave, a Cancel, or a poll that failed. This Mac stops waiting, and
    /// the prepared transaction it is waiting on stays. Only the
    /// requester's own mark goes, so the epoch reads as what it now is —
    /// an unfinished transaction nobody is waiting on, the durable first
    /// step a retry resumes — and the transaction, which carries no
    /// activation commitment, is still swept by the ordinary five-minute
    /// expiry. `awaitingLocalApproval` is untouched: that mark is the
    /// commit gate on the Mac being asked and is never the requester's to
    /// clear, just as this mark is never the answer's. Idempotent, because
    /// a wait that has already ended clears nothing.
    @discardableResult
    func clearPeerTrustAwaitingRemoteApproval(
        id: UUID, at date: Date = Date()
    ) throws -> TLPeerTrust {
        try withExclusiveMutation { configuration in
            Self.expirePeerTrustTransactions(in: &configuration, at: date)
            guard let index = configuration.peerTrusts.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            if configuration.peerTrusts[index].approval ==
                .awaitingRemoteApproval {
                configuration.peerTrusts[index].approval = nil
            }
            return configuration.peerTrusts[index]
        }
    }

    /// Removes a pending trust epoch and its exact transaction. A
    /// prepared or pending epoch is not authorization, so removal is
    /// fail-closed. Callers need authenticated proof that the pinned
    /// peer no longer holds the transaction, or an explicit user
    /// instruction.
    @discardableResult
    func abortPendingPeerTrustActivation(
        transactionID: UUID, trustID: UUID
    ) throws -> TLPeerTrustTransaction {
        try withExclusiveMutation { configuration in
            guard let transactionIndex = configuration
                .peerTrustTransactions.firstIndex(where: {
                    $0.transactionID == transactionID &&
                        $0.trustID == trustID
                }) else {
                throw TLProductError.notFound(
                    transactionID.uuidString.lowercased())
            }
            guard let peerIndex = configuration.peerTrusts.firstIndex(
                where: { $0.id == trustID }) else {
                throw TLProductError.notFound(
                    trustID.uuidString.lowercased())
            }
            let state = configuration.peerTrusts[peerIndex].state
            guard state == .prepared ||
                    state == .activePendingConfirmation else {
                throw TLProductError.invalidConfiguration(
                    "only a pending peer trust activation can be aborted")
            }
            let transaction =
                configuration.peerTrustTransactions[transactionIndex]
            configuration.peerTrustTransactions.remove(
                at: transactionIndex)
            configuration.peerTrusts.remove(at: peerIndex)
            return transaction
        }
    }

    /// Don't Trust, decided and carried out in one mutation. A refusal
    /// answers the question only while it is still being asked — a
    /// `prepared` epoch still marked `awaitingLocalApproval` — because
    /// Trust pressed a moment earlier elsewhere may already have let the
    /// other Mac commit, and aborting that epoch would leave the two Macs
    /// disagreeing about it. Reading the mark in one store operation and
    /// removing the rows in another leaves room between them for exactly
    /// that: an approval and the requester's commit both land, and the
    /// abort then deletes an `activePendingConfirmation` epoch the other
    /// Mac holds. So the predicate is evaluated inside the same
    /// `.config.lock` mutation that removes the rows, and an epoch that
    /// has stopped waiting is left alone. Returns the removed transaction,
    /// which is the request that was declined, and nil when nothing was:
    /// the caller reports a request that is gone, and the responder also
    /// has the exact reference whose proof helper it cancels.
    @discardableResult
    func declineAwaitingPeerTrust(
        trustID: UUID
    ) throws -> TLPeerTrustTransaction? {
        try withExclusiveMutation { configuration in
            guard let peerIndex = configuration.peerTrusts.firstIndex(
                where: { $0.id == trustID }),
                  configuration.peerTrusts[peerIndex].state == .prepared,
                  configuration.peerTrusts[peerIndex].approval ==
                    .awaitingLocalApproval,
                  let transactionIndex = configuration
                    .peerTrustTransactions.firstIndex(where: {
                        $0.trustID == trustID
                    }) else { return nil }
            let transaction =
                configuration.peerTrustTransactions[transactionIndex]
            configuration.peerTrustTransactions.remove(at: transactionIndex)
            configuration.peerTrusts.remove(at: peerIndex)
            return transaction
        }
    }

    /// A prepare whose proof helper never started takes its own rows
    /// back, decided and carried out in one mutation. The decision is
    /// about the rows as they stand now, not as the failed prepare last
    /// saw them: a requester whose prepare response was lost retries the
    /// same reference, and that retry re-enters the responder's prepare,
    /// keeps the epoch it finds there, and can carry the request as far
    /// as a durable proof receipt while the first invocation is still
    /// waiting for a helper it will never get. Reading that state in one
    /// store operation and removing the rows in another leaves room for
    /// exactly that: the failure takes back the request the retry is now
    /// asking on the other Mac's behalf, and the person here is never
    /// asked at all. So the epoch must still be prepared and still carry
    /// the mark this prepare gave it, the transaction under it must still
    /// be this invocation's own, and it must still carry no durable
    /// preparation receipt and no activation commitment — every one of
    /// them read inside the same `.config.lock` mutation that removes the
    /// rows. Returns the removed transaction, so the caller cancels the
    /// proof helper of the request it actually took back, and nil when
    /// the rows are no longer this prepare's to remove.
    @discardableResult
    func retireUnprovedPeerTrustPreparation(
        transactionID: UUID, trustID: UUID,
        approval: TLPeerTrustApproval?
    ) throws -> TLPeerTrustTransaction? {
        try withExclusiveMutation { configuration in
            guard let peerIndex = configuration.peerTrusts.firstIndex(
                where: { $0.id == trustID }),
                  configuration.peerTrusts[peerIndex].state == .prepared,
                  configuration.peerTrusts[peerIndex].approval == approval,
                  let transactionIndex = configuration
                    .peerTrustTransactions.firstIndex(where: {
                        $0.trustID == trustID
                    }) else { return nil }
            let transaction =
                configuration.peerTrustTransactions[transactionIndex]
            guard transaction.transactionID == transactionID,
                  transaction.localPreparationReceipt == nil,
                  !transaction.hasActivationCommitment else { return nil }
            configuration.peerTrustTransactions.remove(at: transactionIndex)
            configuration.peerTrusts.remove(at: peerIndex)
            return transaction
        }
    }

    /// Replaces the Agent's bookmark for a share, as a launch that found
    /// its bookmark stale saves the refreshed one.
    @discardableResult
    /// Saves the agent's bookmark for a share and, when the folder it
    /// resolves to has moved, the folder's current path with it.
    func setShareAgentBookmark(
        id: UUID, bookmark: Data?, path: String? = nil
    ) throws -> TLShareDefinition {
        let cleanPath = try path.map(Self.validatedSharePath)
        return try withExclusiveMutation { configuration in
            guard let index = configuration.shares.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            configuration.shares[index].agentBookmark = bookmark
            if let cleanPath {
                configuration.shares[index].path = cleanPath
            }
            return configuration.shares[index]
        }
    }

    @discardableResult
    /// Persists a share's access mode. `currentPath` is the folder the
    /// share's bookmark resolves to now, when the caller holds one: it is
    /// saved with the change and the writability check runs there, not at
    /// a saved path the folder may have left.
    func setShareAccess(
        id: UUID, access: TLShareAccess, currentPath: String? = nil
    ) throws -> TLShareDefinition {
        let cleanPath = try currentPath.map(Self.validatedSharePath)
        return try withExclusiveMutation { configuration in
            guard let index = configuration.shares.firstIndex(where: {
                $0.id == id
            }) else { throw TLProductError.notFound(id.uuidString.lowercased()) }
            if let cleanPath {
                configuration.shares[index].path = cleanPath
            }
            guard access != .readWrite ||
                    FileManager.default.isWritableFile(
                        atPath: configuration.shares[index].path) else {
                throw TLProductError.invalidPath(
                    "\(configuration.shares[index].path) is not writable")
            }
            configuration.shares[index].readOnly = access == .readOnly
            return configuration.shares[index]
        }
    }

    private static func preparePeerTrust(
        id: UUID, fingerprint: TLSPKIFingerprint, cleanName: String,
        routeHint: TLPeerRouteHint, at date: Date,
        allowCommittedState: Bool,
        approval: TLPeerTrustApproval? = nil,
        in configuration: inout TLProductConfiguration
    ) throws -> TLPeerTrust {
        if let transaction = configuration.peerTrustTransactions.first(
            where: { $0.trustID == id }
        ) {
            guard transaction.peerFingerprint == fingerprint,
                  transaction.peerName == cleanName,
                  transaction.physicalAddress == routeHint.directAddress,
                  transaction.rdmaDevice == routeHint.rdmaDevice else {
                throw TLProductError.invalidConfiguration(
                    "the peer trust transaction binding does not match")
            }
        }
        guard !configuration.peerTrusts.contains(where: {
            $0.id != id && $0.fingerprint == fingerprint &&
                $0.state != .revoked
        }) else {
            throw TLProductError.invalidConfiguration(
                "the peer fingerprint already has an unfinished trust epoch")
        }
        if let index = configuration.peerTrusts.firstIndex(where: {
            $0.id == id
        }) {
            let state = configuration.peerTrusts[index].state
            guard configuration.peerTrusts[index].fingerprint == fingerprint,
                  configuration.peerTrusts[index].displayName == cleanName,
                  (state == .prepared ||
                    (allowCommittedState &&
                        (state == .activePendingConfirmation ||
                         state == .active))),
                  configuration.peerTrusts[index].routeHints.contains(where: {
                      $0.binding == routeHint.binding
                  }) else {
                throw TLProductError.invalidConfiguration(
                    "the peer trust epoch collides with existing trust")
            }
            Self.merge(routeHint, into: &configuration.peerTrusts[index])
            return configuration.peerTrusts[index]
        }
        var trust = TLPeerTrust(
            id: id, fingerprint: fingerprint, displayName: cleanName,
            state: .prepared, createdAt: date, routeHints: [],
            approval: approval)
        Self.merge(routeHint, into: &trust)
        configuration.peerTrusts.append(trust)
        return trust
    }

    private static func upsertPeerTrustTransaction(
        _ transaction: TLPeerTrustTransaction,
        in configuration: inout TLProductConfiguration
    ) throws -> TLPeerTrustTransaction {
        if let index = configuration.peerTrustTransactions.firstIndex(
            where: { $0.transactionID == transaction.transactionID }
        ) {
            var existing = configuration.peerTrustTransactions[index]
            guard existing.trustID == transaction.trustID,
                  existing.localFingerprint == transaction.localFingerprint,
                  existing.localName == transaction.localName,
                  existing.peerFingerprint == transaction.peerFingerprint,
                  existing.peerName == transaction.peerName,
                  existing.physicalAddress == transaction.physicalAddress,
                  existing.peerLinkLayerAddress ==
                    transaction.peerLinkLayerAddress,
                  existing.bridgeMember == transaction.bridgeMember,
                  existing.rdmaDevice == transaction.rdmaDevice,
                  existing.peerRDMACertificateFingerprint ==
                    transaction.peerRDMACertificateFingerprint,
                  existing.physicalProofChallenge ==
                    transaction.physicalProofChallenge,
                  existing.createdAt == transaction.createdAt,
                  existing.expiresAt == transaction.expiresAt else {
                throw TLProductError.invalidConfiguration(
                    "the peer trust transaction ID was reused with different binding")
            }
            existing.localPreparationReceipt = try Self.mergedProof(
                existing.localPreparationReceipt,
                transaction.localPreparationReceipt)
            existing.remotePreparationReceipt = try Self.mergedProof(
                existing.remotePreparationReceipt,
                transaction.remotePreparationReceipt)
            existing.localActivationCommitment = try Self.mergedProof(
                existing.localActivationCommitment,
                transaction.localActivationCommitment)
            existing.remoteActivationCommitment = try Self.mergedProof(
                existing.remoteActivationCommitment,
                transaction.remoteActivationCommitment)
            configuration.peerTrustTransactions[index] = existing
            return existing
        }
        guard !configuration.peerTrustTransactions.contains(where: {
            $0.trustID == transaction.trustID
        }) else {
            throw TLProductError.invalidConfiguration(
                "the trust epoch already has another transaction")
        }
        configuration.peerTrustTransactions.append(transaction)
        return transaction
    }

    private static func merge(
        _ routeHint: TLPeerRouteHint, into trust: inout TLPeerTrust
    ) {
        var routeHint = routeHint
        if routeHint.host.contains("%"), routeHint.rdmaDevice == nil,
           let direct = trust.routeHints.first(where: {
               $0.host == routeHint.host && $0.controlPort == routeHint.controlPort &&
                   $0.directAddress == routeHint.host && $0.rdmaDevice != nil
           }) {
            // Catalog contact cannot replace or re-timestamp physical proof.
            routeHint = direct
        }
        if let later = trust.routeHints.first(where: {
            $0.binding == routeHint.binding &&
                $0.authenticatedAt > routeHint.authenticatedAt
        }) {
            // An older observation of a route never replaces a later one:
            // a writer that read the trust before another one re-stamped
            // the same route leaves the later time, so a route's time never
            // moves back.
            routeHint = later
        }
        trust.routeHints.removeAll(where: {
            $0.host == routeHint.host &&
                $0.controlPort == routeHint.controlPort &&
                (($0.directAddress == routeHint.directAddress &&
                  $0.rdmaDevice == routeHint.rdmaDevice) ||
                 (routeHint.host.contains("%") && $0.rdmaDevice == nil))
        })
        trust.routeHints.append(routeHint)
        let ordered: (TLPeerRouteHint, TLPeerRouteHint) -> Bool = {
            if $0.authenticatedAt != $1.authenticatedAt {
                return $0.authenticatedAt > $1.authenticatedAt
            }
            if $0.host != $1.host { return $0.host < $1.host }
            return $0.controlPort < $1.controlPort
        }
        trust.routeHints.sort(by: ordered)
        // New scoped contacts must not evict the last recorded network
        // fallback merely because their discovery/proof happened later.
        let fallback = trust.routeHints.filter {
            !$0.host.contains("%") && $0.rdmaDevice == nil &&
                ($0.linkClass == .ethernet || $0.linkClass == .wifi)
        }.min {
            if $0.linkClass.rank != $1.linkClass.rank {
                return $0.linkClass.rank < $1.linkClass.rank
            }
            return ordered($0, $1)
        }
        var retained = Array(trust.routeHints.prefix(Self.maximumRouteHintsPerPeer))
        if let fallback, !retained.contains(fallback) {
            retained.removeLast()
            retained.append(fallback)
            retained.sort(by: ordered)
        }
        trust.routeHints = retained
    }

    private static func sameArbitrationBinding(
        _ lhs: TLPeerTrustTransaction, _ rhs: TLPeerTrustTransaction
    ) -> Bool {
        lhs.localFingerprint == rhs.localFingerprint &&
            lhs.localName == rhs.localName &&
            lhs.peerFingerprint == rhs.peerFingerprint &&
            lhs.peerName == rhs.peerName &&
            lhs.physicalAddress == rhs.physicalAddress &&
            lhs.peerLinkLayerAddress == rhs.peerLinkLayerAddress &&
            lhs.bridgeMember == rhs.bridgeMember &&
            lhs.rdmaDevice == rhs.rdmaDevice &&
            lhs.peerRDMACertificateFingerprint ==
                rhs.peerRDMACertificateFingerprint
    }

    private static func canonicalUUID(_ value: UUID) -> String {
        value.uuidString.lowercased()
    }

    private static func mergedProof(
        _ existing: UUID?, _ proposed: UUID?
    ) throws -> UUID? {
        guard let existing else { return proposed }
        guard proposed == nil || proposed == existing else {
            throw TLProductError.invalidConfiguration(
                "the peer trust transaction proof does not match")
        }
        return existing
    }

    private static func activationTransaction(
        _ transaction: TLPeerTrustTransaction, matches trust: TLPeerTrust
    ) -> Bool {
        guard trust.id == transaction.trustID,
              trust.fingerprint == transaction.peerFingerprint else {
            return false
        }
        return trust.state == .active || trust.displayName == transaction.peerName
    }

    @discardableResult
    private static func expirePeerTrustTransactions(
        in configuration: inout TLProductConfiguration, at date: Date
    ) -> [UUID] {
        let trustStates = Dictionary(uniqueKeysWithValues:
            configuration.peerTrusts.map { ($0.id, $0.state) })
        var removedTransactionIDs: [UUID] = []
        var expiredPreparedTrustIDs = Set<UUID>()
        configuration.peerTrustTransactions.removeAll {
            guard $0.expiresAt <= date else { return false }
            // A durable activation commitment is a point of no return:
            // the transaction stays recoverable and never expires. Only
            // an explicit authenticated abort can remove it.
            if $0.hasActivationCommitment { return false }
            let trustState = trustStates[$0.trustID]
            removedTransactionIDs.append($0.transactionID)
            if trustState == .prepared {
                expiredPreparedTrustIDs.insert($0.trustID)
            }
            return true
        }
        configuration.peerTrusts.removeAll {
            expiredPreparedTrustIDs.contains($0.id) && $0.state == .prepared
        }
        return removedTransactionIDs
    }

    func authorizedPeers(for shareID: UUID) throws -> [TLServerPeerTrust] {
        let configuration = try load()
        guard configuration.shares.contains(where: { $0.id == shareID }) else {
            throw TLProductError.notFound(shareID.uuidString)
        }
        return configuration.peerTrusts.compactMap { trust in
            guard trust.state == .active else { return nil }
            let directDevice = trust.routeHints.filter {
                $0.directAddress != nil && $0.rdmaDevice != nil
            }.sorted {
                if $0.authenticatedAt != $1.authenticatedAt {
                    return $0.authenticatedAt > $1.authenticatedAt
                }
                if $0.host != $1.host { return $0.host < $1.host }
                if $0.controlPort != $1.controlPort {
                    return $0.controlPort < $1.controlPort
                }
                if $0.directAddress != $1.directAddress {
                    return ($0.directAddress ?? "") < ($1.directAddress ?? "")
                }
                return ($0.rdmaDevice ?? "") < ($1.rdmaDevice ?? "")
            }.first?.rdmaDevice
            return TLServerPeerTrust(
                trustID: trust.id, fingerprint: trust.fingerprint,
                rdmaDevice: directDevice)
        }.sorted {
            if $0.fingerprint != $1.fingerprint {
                return $0.fingerprint.rawValue < $1.fingerprint.rawValue
            }
            return $0.trustID.uuidString < $1.trustID.uuidString
        }
    }

    /// Nonblocking probe of one runtime-lease file. Returns true when
    /// the lease is currently held by a live owner.
    private static func runtimeLeaseFileIsHeld(_ url: URL) -> Bool {
        let descriptor = open(
            url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            return true
        }
        flock(descriptor, LOCK_UN)
        return false
    }

    /// Whether the configuration is one this RotorFS cannot read at all,
    /// rather than one it could not read just now: `.newerVersion` for a
    /// schema a later RotorFS wrote, `.unreadable` for anything else in
    /// the file or its directory that `load()` refuses, and nil for a
    /// configuration that loads, or none at all. A failure to look — the
    /// lock, a read the system refused — is thrown rather than answered:
    /// it may pass, so it is never a reason to offer a reset. Nothing is
    /// written; the file stays as it was found.
    func configurationProblem() throws -> RotorFSConfigurationProblem? {
        do {
            return try withConfigurationLock {
                try configurationProblemUnderLock()
            }
        } catch TLProductError.invalidConfiguration {
            // Refused before the file was read: a directory that is not
            // private or not a directory, or a leftover beside the file
            // that is not one of the store's own temporary files. Each is
            // something `resetConfiguration(requiringUnreadable:)`
            // repairs or clears.
            return .unreadable
        }
    }

    private func configurationProblemUnderLock() throws
        -> RotorFSConfigurationProblem?
    {
        let data: Data
        do {
            guard let read = try readConfigurationData() else { return nil }
            data = read
        } catch TLProductError.invalidConfiguration {
            return .unreadable
        }
        if let version = try? storedVersion(in: data),
           version > Self.currentVersion {
            return .newerVersion
        }
        do {
            _ = try decodeCurrentConfiguration(data)
            return nil
        } catch {
            // Past the read, every refusal is about the bytes: a schema
            // this RotorFS does not know, JSON it cannot decode, or a
            // record validation refuses. None of them passes by itself.
            return .unreadable
        }
    }

    /// Erases the configuration — every share with its folder grant, every
    /// saved connection, every trust epoch and what hangs off them — and
    /// answers the credential broker session directories the wipe left
    /// with nothing to name them, and that the sweep then took away. The
    /// shared folders and their files, this Mac's Keychain identity and the
    /// App Group preferences are not touched.
    ///
    /// `requiringUnreadable` is the App's Reset RotorFS…: it erases only a
    /// configuration `configurationProblem()` finds a problem with, asked
    /// again under the lock, and throws
    /// `TLConfigurationResetRefusal.configurationReadable` for one it can
    /// read. It refuses with `.volumesMounted` while `mountTable` names a
    /// RotorFS volume, before it changes anything and again just before
    /// the erase: the saved connection that volume was mounted from is
    /// what fences its eject, and the reset would take it away. It then
    /// repairs what can be repaired and keeps what that makes readable: a
    /// configuration directory or file of this user's whose mode is all
    /// that is wrong goes back to 0700 or 0600. Contents nobody can vouch
    /// for are not kept: a directory anyone else could write to is made
    /// private and its configuration reset, and a file anyone else could
    /// write to is replaced. It clears what
    /// stands where the store's own entries belong and that no other
    /// write would touch: a link or a file in place of the directory, an
    /// entry under a leftover temporary file's name that is not a regular
    /// file of this user's, and a link, a directory or anything else in
    /// place of the file — a link itself, never what it points at. Without
    /// it, the reset erases whatever is there and refuses a link, as every
    /// other write does.
    @discardableResult
    func resetConfiguration(
        requiringUnreadable: Bool,
        mountTable: () -> TLMountTable = TLMountSafety.mountTable
    ) throws -> [String] {
        var distrustsContents = false
        if requiringUnreadable {
            // Read before anything is repaired, so a refusal leaves the
            // directory and the file as they were.
            try Self.refuseWhileThisUsersVolumeIsMounted(mountTable)
            distrustsContents = try restorePrivateConfigurationDirectory()
        }
        try prepareConfigurationDirectory()
        let lockURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(".config.lock", isDirectory: false)
        let descriptor = open(
            lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0, fchmod(descriptor, 0o600) == 0,
              flock(descriptor, LOCK_EX) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            throw TLProductError.system("Could not lock the configuration for reset.")
        }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        if requiringUnreadable { try removeStrayConfigurationTempsUnderLock() }
        try cleanupOrphanConfigurationTempsUnderLock()
        if requiringUnreadable {
            try restorePrivateConfigurationFile()
            // A link or a file where the directory belonged took whatever
            // configuration RotorFS had with it, so an empty directory is
            // the reset itself, not a configuration that became readable;
            // and a directory others could write to holds a configuration
            // nobody can vouch for, however well it reads. That is decided
            // first, since a file someone else left there may not even be
            // readable.
            guard try distrustsContents ||
                    configurationProblemUnderLock() != nil else {
                throw TLConfigurationResetRefusal.configurationReadable
            }
        } else {
            try rejectSymbolicLink(at: configurationURL)
        }
        // Containment: the reset removes shares, connections, and trust
        // epochs, so no runtime owner may remain. The lease FILES are
        // enumerated from the directory - never from the configuration,
        // which may be exactly the undecodable state this reset
        // recovers from - and probed nonblockingly while the
        // configuration lock is already held, so no owner can appear
        // between the probe and the wipe (the same probe-only exception
        // the identity renewal uses).
        let directoryURL = configurationURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            atPath: directoryURL.path)) ?? []
        guard entries.count <= 4_096 else {
            throw TLProductError.system(
                "The configuration directory has too many entries for a reset.")
        }
        for name in entries.sorted() {
            let isRuntimeLease =
                (name.hasPrefix(".share-") || name.hasPrefix(".connection-")) &&
                name.hasSuffix(".lock")
            guard isRuntimeLease else { continue }
            if Self.runtimeLeaseFileIsHeld(
                directoryURL.appendingPathComponent(name)) {
                throw TLProductError.staleState(
                    "Stop every RotorFS share and connection before a reset; '\(name)' is still owned by a live runtime.")
            }
        }
        let oldData: Data?
        if requiringUnreadable {
            // No session runs past the probe above, so no RotorFS volume
            // can be mounted from here on, and the table read now is the
            // one the erase acts on. A table that cannot be read proves
            // nothing, so it refuses too.
            try Self.refuseWhileThisUsersVolumeIsMounted(mountTable)
            // What made the file unreadable may be the file itself — its
            // size, its contents, something not a file in its place — so
            // its bytes are what can be read, and nothing; the rename
            // replaces a file either way.
            try removeEntryInPlaceOfConfiguration()
            oldData = try? readConfigurationData()
        } else {
            oldData = try readConfigurationData()
        }
        try installConfiguration(
            TLProductConfiguration(), replacing: nil, oldData: oldData)
        // The broker root is state the wiped configuration no longer
        // accounts for. The name of a kept session directory lives on a
        // connection this reset has just erased, so every directory a
        // reset leaves behind is one nothing can name again, and a reset
        // is how this Mac starts clean. They go under the sweep's own
        // proof, not a weaker one: a directory a mounted volume still
        // names stays, whatever the configuration now says, so a volume
        // someone has yet to eject keeps the socket path its module was
        // mounted with.
        return TLCredentialBroker.sweepOrphanedSessionDirectories()
    }

    /// Refuses while `mountTable` names a RotorFS volume of this user's,
    /// or cannot be read.
    private static func refuseWhileThisUsersVolumeIsMounted(
        _ mountTable: () -> TLMountTable
    ) throws {
        switch mountTable() {
        case .unavailable(let detail):
            throw TLProductError.system(detail)
        case .records(let records):
            guard !records.contains(where: isThisUsersVolume) else {
                throw TLConfigurationResetRefusal.volumesMounted
            }
        }
    }

    /// Whether `record` is a RotorFS volume this user's saved connections
    /// could have mounted: its broker socket lies under this user's broker
    /// root. Another user's RotorFS volume on the same Mac is none of this
    /// reset's business, nor of a replaced Agent waiting to retire; one
    /// whose URL names no socket, or a root that cannot be found, counts,
    /// since nothing proves it is not this user's.
    static func isThisUsersVolume(_ record: TLMountRecord) -> Bool {
        guard record.isRotorFS else { return false }
        guard let socket = record.brokerSocketPath,
              let container = RotorFSGroupContainer.url() else { return true }
        // Built as the broker builds the paths it hands out.
        let root = container.appendingPathComponent("b", isDirectory: true)
            .path + "/"
        return socket.hasPrefix(root)
    }

    /// The configuration directory as the store can use it, where what is
    /// wrong with it is something the reset may put right: a directory of
    /// this user's goes back to 0700, and a link or a file standing in its
    /// place is removed — a link itself, never what it points at — for
    /// `prepareConfigurationDirectory()` to make the directory again.
    /// Answers whether what the directory holds can no longer be vouched
    /// for: something was removed, or anyone else could write into the
    /// directory before its mode was put back. A directory of another
    /// user's is left alone for `prepareConfigurationDirectory()` to
    /// refuse.
    private func restorePrivateConfigurationDirectory() throws -> Bool {
        let directory = configurationURL.deletingLastPathComponent()
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0 else { return false }
        guard (metadata.st_mode & S_IFMT) == S_IFDIR else {
            guard unlink(directory.path) == 0 || errno == ENOENT else {
                throw TLProductError.system(
                    "Could not remove what stands in place of the configuration directory: \(String(cString: strerror(errno)))")
            }
            return true
        }
        guard metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o777) != 0o700 else { return false }
        guard chmod(directory.path, 0o700) == 0 else {
            throw TLProductError.system(
                "Could not protect the configuration directory: \(String(cString: strerror(errno)))")
        }
        return (metadata.st_mode & 0o022) != 0
    }

    /// The configuration file back to 0600 when it is a regular file of
    /// this user's whose mode is all that is wrong with it, and nobody
    /// else could have written to it: group or other write access leaves
    /// contents nobody can vouch for, and those are reset rather than
    /// trusted. The file is opened without following a link, and without
    /// waiting on something that is not a file.
    private func restorePrivateConfigurationFile() throws {
        let descriptor = open(
            configurationURL.path,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o777) != 0o600,
              (metadata.st_mode & 0o022) == 0 else { return }
        guard fchmod(descriptor, 0o600) == 0 else {
            throw TLProductError.system(
                "Could not protect the configuration: \(String(cString: strerror(errno)))")
        }
    }

    /// Clears an entry under a name only the store's own temporary files
    /// take that `cleanupOrphanConfigurationTempsUnderLock()` refuses to
    /// remove — anything but a regular file of this user's — so the sweep
    /// after it finds only files it removes itself.
    private func removeStrayConfigurationTempsUnderLock() throws {
        let directory = configurationURL.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: directory.path)) ?? []
        guard names.count <= 4_096 else {
            throw TLProductError.system(
                "The configuration directory has too many entries for a reset.")
        }
        for name in names.sorted()
        where Self.isOrphanConfigurationTempName(name) {
            let url = directory.appendingPathComponent(name)
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0 else { continue }
            if (metadata.st_mode & S_IFMT) == S_IFREG,
               metadata.st_uid == geteuid() { continue }
            try Self.removeConfigurationEntry(at: url, metadata: metadata)
        }
    }

    /// Clears whatever stands where the configuration file belongs and is
    /// not a regular file, so the empty configuration can be renamed into
    /// place; a regular file is left for the rename to replace.
    private func removeEntryInPlaceOfConfiguration() throws {
        var metadata = stat()
        guard lstat(configurationURL.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) != S_IFREG else { return }
        try Self.removeConfigurationEntry(
            at: configurationURL, metadata: metadata)
    }

    /// Removes one entry of the configuration directory: a directory with
    /// everything in it, which FileManager removes without following a
    /// link inside it, and anything else with unlink(2), which removes a
    /// link itself and never what it points at.
    private static func removeConfigurationEntry(
        at url: URL, metadata: stat
    ) throws {
        if (metadata.st_mode & S_IFMT) == S_IFDIR {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                throw TLProductError.system(
                    "Could not remove a directory in the configuration directory: \(error.localizedDescription)")
            }
            return
        }
        guard unlink(url.path) == 0 || errno == ENOENT else {
            throw TLProductError.system(
                "Could not remove an entry in the configuration directory: \(String(cString: strerror(errno)))")
        }
    }

    /// The bound `validatedName` enforces, in bytes; a name is ASCII, so
    /// it is the character count too.
    static let maximumShareNameBytes = 64
    /// The name a folder gets when nothing of its own name survives
    /// `validatedName`'s alphabet.
    static let fallbackShareName = "Shared Folder"

    static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maximumShareNameBytes,
              trimmed.range(
                of: #"^[A-Za-z0-9][A-Za-z0-9 ._-]*$"#,
                options: .regularExpression) != nil
        else { throw TLProductError.invalidName(name) }
        return trimmed
    }

    /// The name a share takes when the App names none: `preferred` (the
    /// folder's name) reduced to `validatedName`'s alphabet, then "Name 2",
    /// "Name 3", … past every name already taken, compared
    /// case-insensitively as `addShare` compares an explicit name. Every
    /// result is a valid name within the 64-byte bound, the base giving
    /// way to the suffix, and the search ends within `existing.count + 2`
    /// candidates, so `maximumShares` bounds it.
    static func uniqueShareName(
        preferred: String, existing: [String]
    ) -> String {
        let base = shareNameBase(preferred)
        func isTaken(_ candidate: String) -> Bool {
            existing.contains {
                $0.caseInsensitiveCompare(candidate) == .orderedSame
            }
        }
        guard isTaken(base) else { return base }
        for ordinal in 2...(existing.count + 2) {
            let suffix = " \(ordinal)"
            let room = maximumShareNameBytes - suffix.utf8.count
            let stem = String(base.prefix(room))
                .trimmingCharacters(in: .whitespaces)
            let candidate = stem + suffix
            if !isTaken(candidate) { return candidate }
        }
        // Unreachable: the base and `existing.count + 1` pairwise distinct
        // suffixed candidates were tried against `existing.count` names.
        return fallbackShareName
    }

    /// `preferred` in `validatedName`'s alphabet: accents fold away
    /// ("Café" is "Cafe"), letters and digits still beyond ASCII are
    /// dropped, any other character becomes a space, spaces collapse,
    /// leading punctuation and spaces go, and the result is cut to the
    /// 64-byte bound. An empty result is `fallbackShareName`.
    private static func shareNameBase(_ preferred: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        let folded = preferred.folding(
            options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        for scalar in folded.unicodeScalars {
            let isAllowed = scalar.isASCII && (
                scalar.properties.isAlphabetic ||
                    ("0"..."9").contains(scalar) ||
                    scalar == "." || scalar == "_" || scalar == "-")
            if isAllowed {
                if pendingSpace, !scalars.isEmpty { scalars.append(" ") }
                pendingSpace = false
                scalars.append(scalar)
            } else if scalar.properties.isAlphabetic ||
                scalar.properties.numericType != nil {
                // A letter or digit outside ASCII leaves no trace.
                continue
            } else {
                pendingSpace = true
            }
        }
        // A name starts with a letter or digit: leading punctuation and
        // the spaces among it go together, whatever their order.
        var base = String(scalars)
        while let first = base.unicodeScalars.first,
              first == "." || first == "_" || first == "-" || first == " " {
            base.removeFirst()
        }
        base = String(base.prefix(maximumShareNameBytes))
            .trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? fallbackShareName : base
    }

    static func validatedRemoteDisplayName(
        _ name: String, fallback: String
    ) throws -> String {
        let oneLine = name.components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
            .precomposedStringWithCanonicalMapping
        guard !oneLine.isEmpty, !oneLine.contains("\0") else {
            throw TLProductError.invalidName(name)
        }
        let bounded = String(oneLine.prefix(128))
        return bounded.isEmpty ? fallback : bounded
    }

    private static func remoteMountIsOrderedBefore(
        _ lhs: TLRemoteMountDefinition, _ rhs: TLRemoteMountDefinition
    ) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .literal]
        let locale = Locale(identifier: "en_US_POSIX")
        let peerOrder = lhs.cachedPeerName.compare(
            rhs.cachedPeerName, options: options, locale: locale)
        if peerOrder != .orderedSame { return peerOrder == .orderedAscending }
        let shareOrder = lhs.cachedShareName.compare(
            rhs.cachedShareName, options: options, locale: locale)
        if shareOrder != .orderedSame { return shareOrder == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    static let zeroUUID = UUID(
        uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    static func validatedPeerName(_ name: String) -> String {
        let oneLine = name.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return oneLine.isEmpty ? "Another Mac" : String(oneLine.prefix(128))
    }

    /// The name this Mac gives its peers.
    static func localPeerName() -> String {
        validatedPeerName(
            Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
    }

    static func validatedAddress(_ address: String) throws -> String {
        guard !address.isEmpty, address.utf8.count < 64,
              !address.utf8.contains(0) else {
            throw TLProductError.invalidAddress(address)
        }
        var parsed = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &parsed) }) == 1 {
            return address
        }
        let parts = address.split(separator: "%", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].utf8.count < Int(IFNAMSIZ),
              parts[1].range(of: #"^[a-z][a-z0-9_]*\z"#,
                             options: .regularExpression) != nil else {
            throw TLProductError.invalidAddress(address)
        }
        var v6 = in6_addr()
        guard String(parts[0]).withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1,
              withUnsafeBytes(of: v6, { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 })
        else { throw TLProductError.invalidAddress(address) }
        return address
    }

    static func validatedLinkLayerAddress(_ address: String) throws -> String {
        let components = address.split(
            separator: ":", omittingEmptySubsequences: false)
        guard components.count == 6,
              components.allSatisfy({
                  $0.count == 2 && UInt8($0, radix: 16) != nil
              }),
              address == address.lowercased(),
              let first = UInt8(components[0], radix: 16), first & 1 == 0,
              address != "00:00:00:00:00:00",
              address != "02:00:00:00:00:00" else {
            throw TLProductError.invalidConfiguration(
                "invalid peer link-layer address")
        }
        return address
    }

    /// One trimmed line of at most 64 UTF-8 bytes, else nil. The same rule
    /// as `RotorFSPeerControlCodec.isBoundedHardwareModel`, repeated here
    /// because the contracts file is outside this file's compile list.
    static func validatedHardwareModel(_ model: String) -> String? {
        let clean = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              clean.rangeOfCharacter(from: .newlines) == nil,
              clean.utf8.count <= Self.maximumHardwareModelBytes else {
            return nil
        }
        return clean
    }

    /// Bounded like the wire catalog, rule for rule: at most 128 shares
    /// with distinct nonzero IDs, names one trimmed non-empty line, no
    /// share that is stopped yet available. The codec refuses the same
    /// rows first, so a fetched catalog never fails here.
    static func validatedCatalogSnapshot(
        _ snapshot: TLPeerCatalogSnapshot
    ) throws -> TLPeerCatalogSnapshot {
        guard snapshot.shares.count <= Self.maximumCatalogShares else {
            throw TLProductError.invalidConfiguration(
                "at most \(Self.maximumCatalogShares) peer catalog shares are supported")
        }
        var shareIDs = Set<UUID>()
        for share in snapshot.shares {
            guard share.id != Self.zeroUUID,
                  shareIDs.insert(share.id).inserted,
                  share.port > 0,
                  !share.name.isEmpty,
                  share.name == share.name.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                  share.name.utf8.count <= Self.maximumCatalogShareNameBytes,
                  share.unavailableReason.map({
                      $0.utf8.count <= Self.maximumCatalogUnavailableReasonBytes
                  }) ?? true,
                  !(share.available && share.desiredState == .stopped),
                  !(share.available && share.unavailableReason != nil) else {
                throw TLProductError.invalidConfiguration(
                    "invalid peer catalog share")
            }
        }
        return snapshot
    }

    static func validatedHost(_ host: String) throws -> String {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if value.contains("%") { return try validatedAddress(value) }
        guard !value.isEmpty, value.utf8.count <= 253,
              value.range(
                of: #"^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$"#,
                options: .regularExpression) != nil,
              !value.contains("..")
        else {
            throw TLProductError.invalidConfiguration("invalid fallback host")
        }
        return value
    }

    static func validatedRDMADevice(_ device: String) throws -> String {
        guard !device.isEmpty, device.utf8.count < 64,
              device.range(
                of: #"^[A-Za-z0-9_]+$"#,
                options: .regularExpression) != nil else {
            throw TLProductError.invalidConfiguration("invalid RDMA device name")
        }
        return device
    }

    static func validatedSharePath(_ path: String) throws -> String {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            .resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: url.path)
        else { throw TLProductError.invalidPath(path) }
        return url.path
    }

    static func firstAvailablePort(in configuration: TLProductConfiguration) -> UInt16 {
        let used = Set(configuration.shares.map(\.port))
        for value in UInt16(TLShareDefaultPort)...UInt16(19_999) where !used.contains(value) {
            return value
        }
        return 0
    }

    private struct ConfigurationSaveFailure: Error {
        var stage: TLConfigurationSaveStage
        var errorNumber: Int32
        var renamed: Bool

        var detail: String {
            String(cString: strerror(errorNumber == 0 ? EIO : errorNumber))
        }
    }

    /// Durably synchronizes a descriptor. On Darwin, plain fsync(2)
    /// flushes only to the drive, not through its write cache; Apple
    /// requires F_FULLFSYNC for power-loss durability. Filesystems that
    /// do not support F_FULLFSYNC fall back to fsync.
    private static func fullySynchronize(_ descriptor: Int32) -> Int32? {
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return nil }
        let fullSyncError = errno
        guard fullSyncError == ENOTSUP || fullSyncError == ENOTTY ||
                fullSyncError == EINVAL else { return fullSyncError }
        return fsync(descriptor) == 0 ? nil : errno
    }

    private func save(_ configuration: TLProductConfiguration) throws {
        try validate(configuration)
        try prepareConfigurationDirectory()
        try rejectSymbolicLink(at: configurationURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(configuration)
        // The read bound, enforced before the write so a mutation fails
        // closed instead of leaving a file the next load refuses.
        guard data.count <= Self.maximumConfigurationBytes else {
            throw TLProductError.invalidConfiguration(
                "the configuration would exceed 32 MiB")
        }
        let temporaryURL = configurationURL.deletingLastPathComponent()
            .appendingPathComponent(
                ".config-\(UUID().uuidString.lowercased()).tmp",
                isDirectory: false)
        if let errorNumber = saveFault?(.temporaryCreate) {
            throw ConfigurationSaveFailure(
                stage: .temporaryCreate, errorNumber: errorNumber,
                renamed: false)
        }
        let descriptor = open(
            temporaryURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        guard descriptor >= 0 else {
            throw ConfigurationSaveFailure(
                stage: .temporaryCreate, errorNumber: errno,
                renamed: false)
        }
        var renamed = false
        defer {
            close(descriptor)
            if !renamed { unlink(temporaryURL.path) }
        }
        if let errorNumber = saveFault?(.temporaryWrite) {
            throw ConfigurationSaveFailure(
                stage: .temporaryWrite, errorNumber: errorNumber,
                renamed: false)
        }
        var writeFailure: Int32?
        data.withUnsafeBytes { raw in
            var completed = 0
            while completed < raw.count {
                let count = write(
                    descriptor, raw.baseAddress!.advanced(by: completed),
                    raw.count - completed)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 {
                    writeFailure = errno == 0 ? EIO : errno
                    break
                }
                completed += count
            }
        }
        if let writeFailure {
            throw ConfigurationSaveFailure(
                stage: .temporaryWrite, errorNumber: writeFailure,
                renamed: false)
        }
        if let errorNumber = saveFault?(.temporaryPermissions) {
            throw ConfigurationSaveFailure(
                stage: .temporaryPermissions, errorNumber: errorNumber,
                renamed: false)
        }
        guard fchmod(descriptor, 0o600) == 0 else {
            throw ConfigurationSaveFailure(
                stage: .temporaryPermissions, errorNumber: errno,
                renamed: false)
        }
        if let errorNumber = saveFault?(.temporaryFileSync) {
            throw ConfigurationSaveFailure(
                stage: .temporaryFileSync, errorNumber: errorNumber,
                renamed: false)
        }
        if let errorNumber = Self.fullySynchronize(descriptor) {
            throw ConfigurationSaveFailure(
                stage: .temporaryFileSync, errorNumber: errorNumber,
                renamed: false)
        }
        if let errorNumber = saveFault?(.rename) {
            // A real rename error has unknown commit state (the rename
            // may have landed); the injected fault models the same
            // semantics so tests exercise the re-read classification.
            throw ConfigurationSaveFailure(
                stage: .rename, errorNumber: errorNumber,
                renamed: true)
        }
        guard Darwin.rename(temporaryURL.path, configurationURL.path) == 0 else {
            // A rename error is not proof the rename did not land
            // (network filesystems can apply a retransmitted rename
            // while returning an error), so classification re-reads the
            // visible configuration instead of trusting errno.
            throw ConfigurationSaveFailure(
                stage: .rename, errorNumber: errno, renamed: true)
        }
        renamed = true
        if let errorNumber = saveFault?(.directoryOpen) {
            throw ConfigurationSaveFailure(
                stage: .directoryOpen, errorNumber: errorNumber,
                renamed: true)
        }
        let directoryDescriptor = open(
            configurationURL.deletingLastPathComponent().path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryDescriptor >= 0 else {
            throw ConfigurationSaveFailure(
                stage: .directoryOpen, errorNumber: errno, renamed: true)
        }
        defer { close(directoryDescriptor) }
        if let errorNumber = saveFault?(.directorySync) {
            throw ConfigurationSaveFailure(
                stage: .directorySync, errorNumber: errorNumber,
                renamed: true)
        }
        if let errorNumber = Self.fullySynchronize(directoryDescriptor) {
            throw ConfigurationSaveFailure(
                stage: .directorySync, errorNumber: errorNumber,
                renamed: true)
        }
    }

    private func installConfiguration(
        _ intended: TLProductConfiguration,
        replacing old: TLProductConfiguration?, oldData: Data? = nil
    ) throws {
        do {
            try save(intended)
        } catch let failure as ConfigurationSaveFailure {
            guard failure.renamed else {
                throw TLConfigurationCommitError.uncommitted(
                    stage: failure.stage, detail: failure.detail)
            }
            let observedData: Data
            do {
                guard let data = try readConfigurationData() else {
                    throw TLConfigurationCommitError.ambiguous(
                        stage: failure.stage, observation: .missing,
                        detail: failure.detail)
                }
                observedData = data
            } catch let commitError as TLConfigurationCommitError {
                throw commitError
            } catch {
                throw TLConfigurationCommitError.ambiguous(
                    stage: failure.stage, observation: .unreadable,
                    detail: "\(failure.detail); \(error.localizedDescription)")
            }

            if old == nil, observedData == oldData {
                throw TLConfigurationCommitError.uncommitted(
                    stage: failure.stage, detail: failure.detail)
            }

            do {
                let observed = try decodeCurrentConfiguration(observedData)
                if observed == intended {
                    // Content-committed, but success must not be
                    // published until the directory entry is durably
                    // synchronized; a swallowed failure here could
                    // report a revocation or access change as durable
                    // and lose it to power loss.
                    try confirmDirectoryDurability(
                        stage: failure.stage, detail: failure.detail)
                    return
                }
                if let old, observed == old {
                    throw TLConfigurationCommitError.uncommitted(
                        stage: failure.stage, detail: failure.detail)
                }
                throw TLConfigurationCommitError.ambiguous(
                    stage: failure.stage,
                    observation: .thirdConfiguration,
                    detail: failure.detail)
            } catch let commitError as TLConfigurationCommitError {
                throw commitError
            } catch {
                throw TLConfigurationCommitError.ambiguous(
                    stage: failure.stage, observation: .invalid,
                    detail: "\(failure.detail); \(error.localizedDescription)")
            }
        }
    }

    private func confirmDirectoryDurability(
        stage: TLConfigurationSaveStage, detail: String
    ) throws {
        if let errorNumber = saveFault?(.directorySync) {
            throw TLConfigurationCommitError.ambiguous(
                stage: stage, observation: .unsynchronizedDirectory,
                detail: "\(detail); the directory retry failed: \(String(cString: strerror(errorNumber)))")
        }
        let directoryDescriptor = open(
            configurationURL.deletingLastPathComponent().path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryDescriptor >= 0 else {
            throw TLConfigurationCommitError.ambiguous(
                stage: stage, observation: .unsynchronizedDirectory,
                detail: "\(detail); the configuration directory could not be reopened: \(String(cString: strerror(errno)))")
        }
        defer { close(directoryDescriptor) }
        if let errorNumber = Self.fullySynchronize(directoryDescriptor) {
            throw TLConfigurationCommitError.ambiguous(
                stage: stage, observation: .unsynchronizedDirectory,
                detail: "\(detail); the configuration directory could not be synchronized: \(String(cString: strerror(errorNumber)))")
        }
    }

    private func validate(_ configuration: TLProductConfiguration) throws {
        guard configuration.version == Self.currentVersion else {
            throw TLProductError.invalidConfiguration(
                "version \(configuration.version) is not supported by this build")
        }
        guard configuration.shares.count <= Self.maximumShares else {
            throw TLProductError.invalidConfiguration(
                "at most \(Self.maximumShares) shares are supported")
        }
        var names = Set<String>()
        var ports = Set<UInt16>()
        var shareIDs = Set<UUID>()
        for share in configuration.shares {
            let name = try Self.validatedName(share.name).lowercased()
            guard names.insert("share:\(name)").inserted else {
                throw TLProductError.duplicateName(share.name)
            }
            guard share.id != Self.zeroUUID,
                  shareIDs.insert(share.id).inserted,
                  ports.insert(share.port).inserted, share.port > 0 else {
                throw TLProductError.duplicatePort(share.port)
            }
            guard share.path.hasPrefix("/"),
                  (share.agentBookmark?.count ?? 0) <= Self.maximumShareBookmarkBytes
            else {
                throw TLProductError.invalidConfiguration("invalid saved share")
            }
        }
        guard configuration.peerTrusts.count <= Self.maximumPeerTrusts else {
            throw TLProductError.invalidConfiguration(
                "at most \(Self.maximumPeerTrusts) peer trust records are supported")
        }
        var peerTrustIDs = Set<UUID>()
        var unfinishedFingerprints = Set<TLSPKIFingerprint>()
        var activePeerTrustIDs = Set<UUID>()
        var peerTrustsByID = [UUID: TLPeerTrust]()
        for trust in configuration.peerTrusts {
            guard trust.id != Self.zeroUUID,
                  peerTrustIDs.insert(trust.id).inserted,
                  trust.displayName == Self.validatedPeerName(trust.displayName),
                  trust.routeHints.count <= Self.maximumRouteHintsPerPeer,
                  trust.hardwareModel.map({
                      Self.validatedHardwareModel($0) == $0
                  }) ?? true else {
                throw TLProductError.invalidConfiguration("invalid saved peer trust")
            }
            if let catalog = trust.lastCatalog {
                guard trust.state == .active else {
                    throw TLProductError.invalidConfiguration(
                        "invalid saved peer catalog")
                }
                _ = try Self.validatedCatalogSnapshot(catalog)
            }
            if trust.state != .revoked,
               !unfinishedFingerprints.insert(trust.fingerprint).inserted {
                throw TLProductError.invalidConfiguration(
                    "a peer fingerprint has multiple unfinished trust epochs")
            }
            peerTrustsByID[trust.id] = trust
            guard trust.approval == nil || trust.state == .prepared else {
                throw TLProductError.invalidConfiguration(
                    "only a prepared peer trust epoch can await a confirmation")
            }
            switch trust.state {
            case .prepared:
                guard trust.activatedAt == nil, trust.revokedAt == nil,
                      trust.remoteRevocationAcknowledgedAt == nil else {
                    throw TLProductError.invalidConfiguration(
                        "prepared peer trust has invalid lifecycle dates")
                }
            case .activePendingConfirmation:
                guard trust.activatedAt == nil, trust.revokedAt == nil,
                      trust.remoteRevocationAcknowledgedAt == nil else {
                    throw TLProductError.invalidConfiguration(
                        "pending peer trust has invalid lifecycle dates")
                }
            case .active, .revoking:
                guard let activatedAt = trust.activatedAt,
                      activatedAt >= trust.createdAt,
                      trust.revokedAt == nil,
                      trust.remoteRevocationAcknowledgedAt == nil else {
                    throw TLProductError.invalidConfiguration(
                        "unfinished peer trust has invalid lifecycle dates")
                }
                if trust.state == .active {
                    activePeerTrustIDs.insert(trust.id)
                }
            case .revoked:
                guard let activatedAt = trust.activatedAt,
                      let revokedAt = trust.revokedAt,
                      activatedAt >= trust.createdAt,
                      revokedAt >= activatedAt,
                      trust.remoteRevocationAcknowledgedAt.map({
                          $0 >= revokedAt
                      }) ?? true else {
                    throw TLProductError.invalidConfiguration(
                        "revoked peer trust has invalid lifecycle dates")
                }
            }
            var routeKeys = Set<String>()
            for route in trust.routeHints {
                let host = try Self.validatedHost(route.host)
                let directAddress = try route.directAddress.map {
                    try Self.validatedAddress($0)
                }
                let rdmaDevice = try route.rdmaDevice.map {
                    try Self.validatedRDMADevice($0)
                }
                guard host == route.host, route.controlPort > 0,
                      directAddress == route.directAddress,
                      rdmaDevice == route.rdmaDevice else {
                    throw TLProductError.invalidConfiguration(
                        "invalid saved peer route hint")
                }
                let key = [
                    host, String(route.controlPort), directAddress ?? "",
                    rdmaDevice ?? "",
                ].joined(separator: "\u{0}")
                guard routeKeys.insert(key).inserted else {
                    throw TLProductError.invalidConfiguration(
                        "duplicate saved peer route hint")
                }
            }
        }
        guard activePeerTrustIDs.count <= Self.maximumActivePeerTrusts else {
            throw TLProductError.invalidConfiguration(
                "at most \(Self.maximumActivePeerTrusts) active peers are supported")
        }

        guard configuration.peerTrustTransactions.count <=
                Self.maximumPeerTrustTransactions else {
            throw TLProductError.invalidConfiguration(
                "at most \(Self.maximumPeerTrustTransactions) peer trust transactions are supported")
        }
        var transactionIDs = Set<UUID>()
        var transactionTrustIDs = Set<UUID>()
        var transactionProofIDs = Set<UUID>()
        var transactionsByTrustID = [UUID: TLPeerTrustTransaction]()
        for transaction in configuration.peerTrustTransactions {
            let localName = Self.validatedPeerName(transaction.localName)
            let peerName = Self.validatedPeerName(transaction.peerName)
            let address = try Self.validatedAddress(
                transaction.physicalAddress)
            let peerLinkLayerAddress = try Self.validatedLinkLayerAddress(
                transaction.peerLinkLayerAddress)
            let bridgeMember = try Self.validatedRDMADevice(
                transaction.bridgeMember)
            let rdmaDevice = try Self.validatedRDMADevice(
                transaction.rdmaDevice)
            let physicalProofChallenge = transaction.physicalProofChallenge
            let lifetime = transaction.expiresAt.timeIntervalSince(
                transaction.createdAt)
            guard transaction.transactionID != Self.zeroUUID,
                  transaction.trustID != Self.zeroUUID,
                  transaction.transactionID != transaction.trustID,
                  transactionIDs.insert(transaction.transactionID).inserted,
                  transactionTrustIDs.insert(transaction.trustID).inserted,
                  localName == transaction.localName,
                  peerName == transaction.peerName,
                  address == transaction.physicalAddress,
                  peerLinkLayerAddress == transaction.peerLinkLayerAddress,
                  bridgeMember == transaction.bridgeMember,
                  rdmaDevice == transaction.rdmaDevice,
                  transaction.peerRDMACertificateFingerprint ==
                    transaction.peerFingerprint,
                  physicalProofChallenge.utf8.count == 64,
                  physicalProofChallenge ==
                    physicalProofChallenge.lowercased(),
                  physicalProofChallenge.allSatisfy({ $0.isHexDigit }),
                  lifetime.isFinite, lifetime > 0,
                  lifetime <= Self.maximumPeerTrustTransactionLifetime else {
                throw TLProductError.invalidConfiguration(
                    "invalid saved peer trust transaction")
            }
            guard let trust = peerTrustsByID[transaction.trustID] else {
                throw TLProductError.invalidConfiguration(
                    "peer trust transaction has no trust epoch")
            }
            let hasExactPreparedRoute = trust.routeHints.contains {
                $0.directAddress == transaction.physicalAddress &&
                    $0.rdmaDevice == transaction.rdmaDevice
            }
            guard trust.fingerprint == transaction.peerFingerprint,
                  (trust.state == .active ||
                    (trust.displayName == transaction.peerName &&
                     hasExactPreparedRoute)),
                  trust.state != .revoking, trust.state != .revoked else {
                throw TLProductError.invalidConfiguration(
                    "peer trust transaction does not match its trust epoch")
            }
            guard transaction.remotePreparationReceipt == nil ||
                    transaction.localPreparationReceipt != nil,
                  transaction.localActivationCommitment == nil ||
                    (transaction.localPreparationReceipt != nil &&
                     transaction.remotePreparationReceipt != nil),
                  transaction.remoteActivationCommitment == nil ||
                    transaction.localActivationCommitment != nil else {
                throw TLProductError.invalidConfiguration(
                    "peer trust transaction proofs are out of order")
            }
            for proofID in [
                transaction.localPreparationReceipt,
                transaction.remotePreparationReceipt,
                transaction.localActivationCommitment,
                transaction.remoteActivationCommitment,
            ].compactMap({ $0 }) {
                guard proofID != Self.zeroUUID,
                      transactionProofIDs.insert(proofID).inserted else {
                    throw TLProductError.invalidConfiguration(
                        "peer trust transaction proof was replayed")
                }
            }
            transactionsByTrustID[transaction.trustID] = transaction
        }
        for trust in configuration.peerTrusts {
            let transaction = transactionsByTrustID[trust.id]
            switch trust.state {
            case .prepared:
                guard let transaction,
                      !transaction.hasCompleteActivationTranscript,
                      trust.routeHints.contains(where: {
                          $0.directAddress == transaction.physicalAddress &&
                              $0.rdmaDevice == transaction.rdmaDevice
                      }) else {
                    throw TLProductError.invalidConfiguration(
                        "prepared peer trust has no exact incomplete transaction")
                }
            case .activePendingConfirmation, .active:
                guard transaction?.hasCompleteActivationTranscript == true else {
                    throw TLProductError.invalidConfiguration(
                        "active peer trust has no complete activation transaction")
                }
            case .revoking, .revoked:
                guard transaction == nil else {
                    throw TLProductError.invalidConfiguration(
                        "revoked peer trust retained an activation transaction")
                }
            }
        }

        var connectionIDs = Set<UUID>()
        var remoteShares = Set<String>()
        for connection in configuration.connections {
            let cleanShareName = try Self.validatedRemoteDisplayName(
                connection.cachedShareName, fallback: "Remote Share")
            let remoteShareKey = connection.peerTrustID.uuidString + ":" +
                connection.remoteShareID.uuidString
            let connectionTrustState = peerTrustsByID[
                connection.peerTrustID]?.state
            guard connection.id != Self.zeroUUID,
                  connection.peerTrustID != Self.zeroUUID,
                  connection.remoteShareID != Self.zeroUUID,
                  connection.cachedPeerName == Self.validatedPeerName(
                    connection.cachedPeerName),
                  cleanShareName == connection.cachedShareName,
                  connectionTrustState == .active ||
                    connectionTrustState == .revoking ||
                    connectionTrustState == .revoked,
                  connectionIDs.insert(connection.id).inserted,
                  remoteShares.insert(remoteShareKey).inserted,
                  connection.cachedPort > 0 else {
                throw TLProductError.invalidConfiguration("invalid saved connection")
            }
        }
    }

    func prepareConfigurationDirectory() throws {
        let directory = configurationURL.deletingLastPathComponent()
        var metadata = stat()
        if lstat(directory.path, &metadata) == 0 {
            guard (metadata.st_mode & S_IFMT) == S_IFDIR,
                  (metadata.st_mode & 0o777) == 0o700 else {
                throw TLProductError.invalidConfiguration(
                    "the configuration directory must be a private mode-0700 real directory")
            }
        } else {
            guard errno == ENOENT else {
                throw TLProductError.system(
                    "Could not inspect \(directory.path): \(String(cString: strerror(errno)))")
            }
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard chmod(directory.path, 0o700) == 0 else {
                throw TLProductError.system(
                    "Could not protect \(directory.path): \(String(cString: strerror(errno)))")
            }
        }
    }

    private static func isOrphanConfigurationTempName(_ name: String) -> Bool {
        let prefix = ".config-"
        let suffix = ".tmp"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else {
            return false
        }
        let start = name.index(name.startIndex, offsetBy: prefix.count)
        let end = name.index(name.endIndex, offsetBy: -suffix.count)
        let identifier = String(name[start..<end])
        guard let value = UUID(uuidString: identifier) else { return false }
        return identifier == value.uuidString.lowercased()
    }

    private func cleanupOrphanConfigurationTempsUnderLock() throws {
        let directory = configurationURL.deletingLastPathComponent()
        let descriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw TLProductError.system(
                "Could not open the configuration directory for recovery: " +
                    String(cString: strerror(errno)))
        }
        guard let stream = fdopendir(descriptor) else {
            let savedError = errno
            close(descriptor)
            throw TLProductError.system(
                "Could not enumerate configuration recovery files: " +
                    String(cString: strerror(savedError)))
        }
        defer { closedir(stream) }

        var scanned = 0
        var removed = 0
        while scanned < Self.maximumConfigurationDirectoryEntriesPerCleanup,
              removed < Self.maximumOrphanConfigurationTempsPerPass,
              let entry = readdir(stream) {
            scanned += 1
            var entryName = entry.pointee.d_name
            let entryNameCapacity = MemoryLayout.size(ofValue: entryName)
            let name = withUnsafePointer(to: &entryName) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: entryNameCapacity
                ) { String(cString: $0) }
            }
            guard Self.isOrphanConfigurationTempName(name) else { continue }
            var metadata = stat()
            let inspected = name.withCString {
                fstatat(descriptor, $0, &metadata, AT_SYMLINK_NOFOLLOW)
            }
            if inspected != 0 && errno == ENOENT { continue }
            guard inspected == 0 else {
                throw TLProductError.system(
                    "Could not inspect an orphan configuration file: " +
                        String(cString: strerror(errno)))
            }
            guard (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_uid == geteuid() else {
                throw TLProductError.invalidConfiguration(
                    "an orphan configuration path is not an owned regular file")
            }
            let unlinked = name.withCString {
                unlinkat(descriptor, $0, 0)
            }
            if unlinked != 0 && errno == ENOENT { continue }
            guard unlinked == 0 else {
                throw TLProductError.system(
                    "Could not remove an orphan configuration file: " +
                        String(cString: strerror(errno)))
            }
            removed += 1
        }
        if removed > 0, fsync(descriptor) != 0 {
            throw TLProductError.system(
                "Could not synchronize configuration recovery: " +
                    String(cString: strerror(errno)))
        }
    }

    private func rejectSymbolicLink(at url: URL) throws {
        var metadata = stat()
        if lstat(url.path, &metadata) == 0 {
            guard (metadata.st_mode & S_IFMT) != S_IFLNK else {
                throw TLProductError.invalidConfiguration(
                    "refusing symbolic link at \(url.path)")
            }
            return
        }
        guard errno == ENOENT else {
            throw TLProductError.system(
                "Could not inspect \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    private func withExclusiveMutation<Result>(
        beforeCommit: () throws -> Void = { },
        _ mutation: (inout TLProductConfiguration) throws -> Result
    ) throws -> Result {
        return try withConfigurationLock {
            let old = try loadCurrentConfigurationUnderLock()
            var configuration = old
            let result = try mutation(&configuration)
            try beforeCommit()
            if configuration != old {
                try installConfiguration(configuration, replacing: old)
            }
            return result
        }
    }

    private func withConfigurationLock<Result>(
        givingUpWhen giveUp: (() -> Bool)? = nil,
        _ operation: () throws -> Result
    ) throws -> Result {
        try prepareConfigurationDirectory()
        return try Self.withDirectoryLock(
            configurationURL.deletingLastPathComponent(),
            givingUpWhen: giveUp, contended: lockContended
        ) {
            try cleanupOrphanConfigurationTempsUnderLock()
            return try operation()
        }
    }

    /// Holds a directory's `.config.lock` around `operation`. A caller with
    /// something else to answer — a credential pass revalidating its trust
    /// — passes `giveUp`, and the lock is polled for it, so it can give up
    /// on a holder that never lets go, such as a process stopped in a
    /// debugger in the middle of a mutation; `giveUp` is asked only while
    /// the lock is held elsewhere. Every other caller blocks, so a waiter
    /// takes the lock as soon as it is released rather than losing it,
    /// between polls, to a caller that came later. A blocking caller with
    /// `contended` first tries the lock without waiting, and tells it when
    /// the lock is held elsewhere.
    private static func withDirectoryLock<Result>(
        _ directory: URL, givingUpWhen giveUp: (() -> Bool)?,
        contended: (() -> Void)?,
        _ operation: () throws -> Result
    ) throws -> Result {
        let lockURL = directory
            .appendingPathComponent(".config.lock", isDirectory: false)
        let descriptor = open(
            lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            throw TLProductError.system(
                "Could not open the configuration lock: \(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o600) == 0 else {
            throw TLProductError.system(
                "Could not lock the configuration: \(String(cString: strerror(errno)))")
        }
        if let giveUp {
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else {
                    throw TLProductError.system(
                        "Could not lock the configuration: \(String(cString: strerror(errno)))")
                }
                guard !giveUp() else {
                    throw TLProductError.system(
                        "The RotorFS configuration stayed locked.")
                }
                usleep(1_000)
            }
        } else {
            var locked = false
            if let contended {
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                } else if errno == EWOULDBLOCK {
                    contended()
                } else {
                    throw TLProductError.system(
                        "Could not lock the configuration: \(String(cString: strerror(errno)))")
                }
            }
            if !locked, flock(descriptor, LOCK_EX) != 0 {
                throw TLProductError.system(
                    "Could not lock the configuration: \(String(cString: strerror(errno)))")
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }
}

enum TLProductCommands {
    /// The share server for `share`, listening on `bindAddress`: the Agent
    /// serves it in-process.
    static func serverConfiguration(
        for share: TLShareDefinition,
        trustedPeers: [TLServerPeerTrust],
        bindAddress: String = "0.0.0.0",
        telemetryPath: String? = nil
    ) throws -> RotorFSShareServerConfiguration {
        RotorFSShareServerConfiguration(
            bindAddress: bindAddress, port: share.port, root: share.path,
            shareID: share.id, name: share.name, readOnly: share.readOnly,
            telemetryPath: telemetryPath,
            peers: try trustedPeers.map { peer in
                RotorFSShareServerConfiguration.Peer(
                    trustID: peer.trustID, fingerprint: peer.fingerprint.rawValue,
                    rdmaDevice: try peer.rdmaDevice.map {
                        try TLProductStore.validatedRDMADevice($0)
                    } ?? "")
            })
    }
}
