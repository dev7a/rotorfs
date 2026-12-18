import Darwin
import Foundation
import OSLog
import RotorFSCore

private let connectionHealthLog = RotorFSLog.connectionHealth

private struct JSONNullable<Value: Encodable>: Encodable {
    let value: Value?

    init(_ value: Value?) { self.value = value }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value { try container.encode(value) }
        else { try container.encodeNil() }
    }
}

/// One event of a connection session, as the hosted connection protocol
/// frames it: one JSON line each.
struct RotorFSConnectionSessionEvent: Encodable {
    let event: String
    let connectionID: UUID
    let peerTrustID: UUID
    let remoteShareID: UUID
    let cachedPeerName: String
    let cachedShareName: String
    let mountPath: String
    let cachedAccess: RotorFSWireAccess
    let mounted: Bool
    let trustState: String
    let runtimeAccess: RotorFSWireAccess?
    private let runtimeTransport: JSONNullable<String>
    /// The local link the selected route proved it runs over, where it
    /// proved one. It rides beside the transport and is absent on every
    /// event that reports no transport, because a route nothing travels
    /// has no link either.
    private let routeClass: JSONNullable<String>
    let telemetryPath: String
    /// The name of the credential broker's session directory, on the two
    /// events that name it: the mount a connect has just made, which
    /// claims the directory before it can say where the volume stands,
    /// and an interruption that leaves the exact volume mounted. The
    /// Agent holds the name on the connection so the session that resumes
    /// it binds the very socket path the module was mounted with; every
    /// other event omits it, because nothing is kept.
    let sessionDirectory: String?
    /// Captured only by connection_mounted, retained by the Agent until eject.
    let shardingPolicy: RotorFSConnectionShardingPolicy?
    /// How many RDMA lanes the session reads over, on connection_ready of
    /// an RDMA route; absent otherwise.
    let readLanes: Int?
    /// True on connection_ready of a route over the network that the
    /// session took because the Thunderbolt port had no RDMA queue pair to
    /// give it (`RotorFSQueuePairsUnavailable`); absent otherwise.
    let queuePairsUnavailable: Bool?
    let stopReason: RotorFSConnectionStopReason?
    let interruption: RotorFSConnectionInterruption?

    init(
        event: String, connection: TLRemoteMountDefinition, mounted: Bool,
        mountPath: String,
        trustState: String, runtimeTransport: String?,
        routeClass: String?, telemetryPath: String,
        sessionDirectory: String? = nil,
        shardingPolicy: RotorFSConnectionShardingPolicy? = nil,
        stopReason: RotorFSConnectionStopReason? = nil,
        interruption: RotorFSConnectionInterruption? = nil,
        runtimeAccess: TLShareAccess? = nil,
        readLanes: Int? = nil,
        queuePairsUnavailable: Bool = false
    ) {
        self.event = event
        connectionID = connection.id
        peerTrustID = connection.peerTrustID
        remoteShareID = connection.remoteShareID
        cachedPeerName = connection.cachedPeerName
        cachedShareName = connection.cachedShareName
        self.mountPath = mountPath
        cachedAccess = RotorFSWireAccess(connection.cachedAccess)
        self.mounted = mounted
        self.trustState = trustState
        self.runtimeAccess = runtimeAccess.map(RotorFSWireAccess.init)
        self.runtimeTransport = JSONNullable(runtimeTransport)
        self.routeClass = JSONNullable(routeClass)
        self.telemetryPath = telemetryPath
        self.sessionDirectory = sessionDirectory
        self.shardingPolicy = shardingPolicy
        self.readLanes = readLanes
        self.queuePairsUnavailable = queuePairsUnavailable ? true : nil
        self.stopReason = stopReason
        self.interruption = interruption
    }
}

/// Whether a Thunderbolt port refused a session an RDMA queue pair, noted
/// from the threads the route race runs on and read on the session's own.
private final class RotorFSQueuePairsRefusal: @unchecked Sendable {
    private let lock = NSLock()
    private var refused: Bool

    init(_ refused: Bool) { self.refused = refused }

    var noted: Bool { lock.withLock { refused } }

    func note() { lock.withLock { refused = true } }
}

/// The ports whose browse for the Mac failed, noted from the browse and
/// read on the session's own thread.
private final class RotorFSFailedPortBrowses: @unchecked Sendable {
    private let lock = NSLock()
    private var ports = Set<String>()

    var noted: Set<String> { lock.withLock { ports } }

    func note(_ port: String) { lock.withLock { _ = ports.insert(port) } }
}

/// Watches the Agent's end of the connection control channel.
///
/// The Agent has no control command for a connection session, so nothing
/// is ever framed out of this: the only thing left to learn is that the
/// Agent has gone, which is a supervising-process interruption. Bytes are
/// drained and discarded under a per-pass bound, so a channel the Agent
/// still owns cannot hold the session's loop indefinitely.
private final class ConnectionControlChannelWatcher {
    private let descriptor: Int32
    private var reachedEnd = false

    init(descriptor: Int32) throws {
        self.descriptor = descriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw TLProductError.system(
                "Could not configure the connection control channel: \(String(cString: strerror(errno)))")
        }
    }

    /// Returns true once the Agent has closed its end.
    func readAvailable() throws -> Bool {
        guard !reachedEnd else { return true }
        var bytes = [UInt8](repeating: 0, count: 4_096)
        // Bounded per pass, not over the session's life: a writer that
        // never stops must not hold this loop, but a session that runs
        // for days must not accumulate its way into a false failure.
        var discarded = 0
        while true {
            let count = bytes.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                break
            }
            guard count >= 0 else {
                throw TLProductError.system(
                    "Could not read the connection control channel: \(String(cString: strerror(errno)))")
            }
            if count == 0 {
                reachedEnd = true
                break
            }
            discarded += Int(count)
            guard discarded <=
                    RotorFSConnectionControlWire.maximumDocumentBytes * 4 else {
                throw TLProductError.system(
                    "The connection control channel exceeded its bounded input limit.")
            }
        }
        return reachedEnd
    }
}

private struct ConnectionRDMAProbe: Sendable {
    let result: TLDirectRDMADeviceProbeResult
    let startedAtNanoseconds: UInt64
    let executionStartedAtNanoseconds: UInt64
    let completedAtNanoseconds: UInt64
    /// The longest the host held this sample: its worker's late start, or
    /// the enumeration wait's own longest gap.
    let hostGapNanoseconds: UInt64
}

private struct ConnectionPendingInterruption {
    let transportIsDead: Bool
    let cause: RotorFSConnectionInterruptionCause
    let detail: String
    let observedAtNanoseconds: UInt64
    let diagnosticReason: RotorFSConnectionInterruptionDiagnosticReason
}

struct RotorFSConnectionMountCompletion {
    /// False while the request was still in flight at the deadline.
    let completed: Bool
    let succeeded: Bool
    let detail: String?
}

/// The mount request a connect session makes: the FSClient call runs on a
/// worker thread beside the session's broker loop. fskitd owns the request
/// once it is made and cannot be told to stop, so the session owns it to
/// its terminal outcome: abandoning waits for that outcome however long it
/// takes, which keeps the session's runtime lease, and the Agent's
/// replacement fence, in place until a late mount can be seen and
/// reported. Only the session's own wait for a healthy mount is bounded.
final class RotorFSConnectionInProcessMount: @unchecked Sendable {
    private let operation:
        TLConnectionPendingOperation<Result<String, Error>>
    /// Test seam: runs when a wait with no deadline begins, so a test can
    /// tell that abandoning waits for the outcome before it checks that
    /// the abandon has not returned. A test sets it before it abandons.
    /// Never set in production.
    var unboundedWaitTestObserver: (@Sendable () -> Void)?

    convenience init(resourceURL: URL) {
        self.init { TLFSKitMounter.mount(resourceURL: resourceURL) }
    }

    init(mount: @escaping @Sendable () -> Result<String, Error>) {
        operation = TLConnectionPendingOperation { _ in mount() }
    }

    var isRunning: Bool { operation.result == nil }

    func waitForCompletion(
        timeoutSeconds: TimeInterval
    ) -> RotorFSConnectionMountCompletion {
        guard let result = wait(timeoutSeconds: timeoutSeconds) else {
            return RotorFSConnectionMountCompletion(
                completed: false, succeeded: false,
                detail: "The system did not finish the mount before its deadline.")
        }
        switch result {
        case .success:
            return RotorFSConnectionMountCompletion(
                completed: true, succeeded: true, detail: nil)
        case .failure(let error):
            return RotorFSConnectionMountCompletion(
                completed: true, succeeded: false,
                detail: "The folder couldn’t be mounted: \(error.localizedDescription)")
        }
    }

    /// Gives up on the mount without letting go of the request: returns
    /// fskitd's outcome once it has reported one, so a volume published
    /// after the session stopped waiting is still the session's to report.
    func abandon() -> Result<String, Error> {
        // With no deadline, the wait returns only with the outcome.
        wait(timeoutSeconds: nil)!
    }

    /// Gives up on the mount as `abandon()` does, and answers with the
    /// error the session ends on: `reason`, unless fskitd's answer is a
    /// volume after all. That volume was mounted through the broker the
    /// ending session takes with it, so nothing can serve it, and an end
    /// that said only why the session gave up would leave it unexplained in
    /// Finder.
    func abandon(after reason: Error, shareName: String) -> Error {
        guard case .success = abandon() else { return reason }
        return TLProductError.system(
            "\u{201C}\(shareName)\u{201D} finished mounting after the connection stopped waiting for it. Eject it in Finder, then connect again.")
    }

    private func wait(timeoutSeconds: TimeInterval?) -> Result<String, Error>? {
        let deadline = timeoutSeconds.map {
            TLMonotonicTimePolicy.addingSaturated(
                TLMonotonicTimePolicy.nanoseconds(for: $0),
                to: DispatchTime.now().uptimeNanoseconds)
        }
        if deadline == nil { unboundedWaitTestObserver?() }
        while true {
            if let result = operation.result { return result }
            if let deadline,
               DispatchTime.now().uptimeNanoseconds >= deadline {
                return nil
            }
            _ = Darwin.poll(nil, 0, 10)
        }
    }
}

/// The facilities one connect session runs on. A session the Agent hosts
/// runs on an Agent thread over one socket, with the Agent's stop flag, log,
/// and share server; it mounts in-process.
struct RotorFSConnectionSessionHost {
    /// The session's end of its channel to the Agent that hosts it: the
    /// telemetry acknowledgement arrives on it, and its end says the Agent
    /// has gone. A session no Agent hosts has none, and waits for no
    /// acknowledgement.
    let agentChannel: Int32?
    let beginObservingStop: () -> Void
    /// Read from the threads the route race runs on as well as from the
    /// session's own, so it is answerable from any of them.
    let stopRequested: @Sendable () -> Bool
    /// Whether the session has been asked to hand its volume over since it
    /// last looked; a session that hosts no handover answers false.
    let takeHandoverRequest: @Sendable () -> Bool
    /// Told the RDMA devices the session's lanes run over once they are
    /// chosen, so the Agent knows which folders a port carries. A session
    /// over the network names none.
    var noteLinkDevices: @Sendable ([String]) -> Void = { _ in }
    let report: (RotorFSConnectionSessionEvent) throws -> Void
    let diagnostic: (String) -> Void
    let discoveryDiagnostic: @Sendable (RotorFSPeerDiscoveryFailure) -> Void
    let routeProbe: TLShareRouteProbeRunner
    /// How the session's brokers reach the Agent's links, which carry its
    /// RDMA data lanes.
    let links: TLAgentLinks

    static func hosted(
        channelDescriptor: Int32,
        stopRequested: @escaping @Sendable () -> Bool,
        takeHandoverRequest: @escaping @Sendable () -> Bool,
        noteLinkDevices: @escaping @Sendable ([String]) -> Void = { _ in },
        routeProbe: TLShareRouteProbeRunner,
        links: TLAgentLinks,
        diagnostic: @escaping (String) -> Void,
        discoveryDiagnostic: @escaping @Sendable (RotorFSPeerDiscoveryFailure) -> Void
    ) -> RotorFSConnectionSessionHost {
        RotorFSConnectionSessionHost(
            agentChannel: channelDescriptor,
            beginObservingStop: {},
            stopRequested: stopRequested,
            takeHandoverRequest: takeHandoverRequest,
            noteLinkDevices: noteLinkDevices,
            report: {
                try RotorFSConnectionSession.writeFully(
                    try RotorFSConnectionSession.encodedLine($0),
                    to: channelDescriptor)
            },
            diagnostic: diagnostic,
            discoveryDiagnostic: discoveryDiagnostic,
            routeProbe: routeProbe,
            links: links)
    }
}

/// How a hosted connection session ended: the status it ended with, and
/// its error text.
struct RotorFSHostedConnectionSessionResult: Sendable {
    let status: Int32
    let detail: String?
}

/// A resume the mounted folder's module refused for good, carrying the
/// module's sentence. The session ends with
/// `RotorFSSessionExitStatus.resumeRefused` on it, which is how the Agent
/// learns that no later resume of this volume can succeed.
struct RotorFSResumeRefused: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct RotorFSConnectionSession {
    let store: TLProductStore
    let sessionHost: RotorFSConnectionSessionHost

    /// How long a session waits for the mounted volume to answer a
    /// handover: the operations it admitted before the notice run first,
    /// and its buffered writes go out, which a slow peer can stretch.
    static let handoverAnswerSeconds: TimeInterval = 15

    /// The status a failed session ends with: a runtime lease another
    /// holder has is the one failure a caller answers by waiting.
    static func exitStatus(for error: Error) -> Int32 {
        if case .busy? = error as? TLProductError {
            return RotorFSSessionExitStatus.busy
        }
        if error is RotorFSResumeRefused {
            return RotorFSSessionExitStatus.resumeRefused
        }
        return RotorFSSessionExitStatus.failed
    }

    /// Runs one saved connection's session for the Agent that hosts it.
    /// The session speaks the hosted connection protocol over
    /// `channelDescriptor`: events out, the telemetry acknowledgement in.
    /// `stopRequested` says whether the session has been asked to stop, and
    /// `diagnostic` takes its diagnostic lines.
    /// Returns when the session ends, however it ends.
    static func runHosted(
        connectionID: UUID,
        resumingSessionDirectory: String?,
        resumingShardingPolicy: RotorFSConnectionShardingPolicy?,
        channelDescriptor: Int32,
        stopRequested: @escaping @Sendable () -> Bool,
        takeHandoverRequest: @escaping @Sendable () -> Bool = { false },
        noteLinkDevices: @escaping @Sendable ([String]) -> Void = { _ in },
        routeProbe: TLShareRouteProbeRunner,
        links: TLAgentLinks,
        diagnostic: @escaping (String) -> Void,
        discoveryDiagnostic: @escaping @Sendable (RotorFSPeerDiscoveryFailure) -> Void
    ) -> RotorFSHostedConnectionSessionResult {
        let session = RotorFSConnectionSession(
            store: TLProductStore(),
            sessionHost: .hosted(
                channelDescriptor: channelDescriptor,
                stopRequested: stopRequested,
                takeHandoverRequest: takeHandoverRequest,
                noteLinkDevices: noteLinkDevices,
                routeProbe: routeProbe,
                links: links,
                diagnostic: diagnostic,
                discoveryDiagnostic: discoveryDiagnostic))
        do {
            try session.connect(
                try session.store.connection(id: connectionID),
                resumingSessionDirectory: resumingSessionDirectory,
                resumingShardingPolicy: resumingShardingPolicy)
            return RotorFSHostedConnectionSessionResult(
                status: 0, detail: nil)
        } catch {
            return RotorFSHostedConnectionSessionResult(
                status: exitStatus(for: error),
                detail: RotorFSPeerCatalogService.commandError(
                    error, step: "connection").message)
        }
    }

    /// Writes one complete buffer to a socket created with SO_NOSIGPIPE.
    /// The connection control reader leaves the channel nonblocking, so a
    /// full send buffer waits for the reader instead of failing.
    static func writeFully(_ data: Data, to descriptor: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(
                    descriptor, buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset)
                if written >= 0 {
                    offset += written
                    continue
                }
                switch errno {
                case EINTR:
                    continue
                case EAGAIN, EWOULDBLOCK:
                    var descriptors = [pollfd(
                        fd: descriptor, events: Int16(POLLOUT), revents: 0)]
                    _ = Darwin.poll(&descriptors, 1, 100)
                default:
                    throw TLProductError.system(
                        "Could not write to the connection channel: " +
                            String(cString: strerror(errno)))
                }
            }
        }
    }

    private var peerCatalog: RotorFSPeerCatalogService {
        RotorFSPeerCatalogService(
            store: store, stopRequested: sessionHost.stopRequested)
    }

    /// One saved connection's session. `resumingSessionDirectory` names
    /// the credential broker directory the connection kept across an
    /// interruption: with it the session is a resume, which mounts
    /// nothing, binds that very socket path again and hands the already
    /// mounted volume's module a credential for the route it selects now.
    ///
    /// A Thunderbolt port that has no RDMA queue pair to give downgrades
    /// the connection instead of failing it. The route walk already takes
    /// the next route when the probe's own queue pair is refused. A port
    /// that gave the probe one and then refuses the link's, because
    /// another app took it in between, is found only when a lane attaches,
    /// after the route was chosen: the session then runs once more, over
    /// the routes that need no queue pair. Nothing is mounted at that
    /// point of a connect, and a resume's volume keeps waiting for its
    /// credential.
    func connect(
        _ savedConnection: TLRemoteMountDefinition,
        resumingSessionDirectory: String? = nil,
        resumingShardingPolicy: RotorFSConnectionShardingPolicy? = nil
    ) throws {
        do {
            try connect(
                savedConnection,
                resumingSessionDirectory: resumingSessionDirectory,
                resumingShardingPolicy: resumingShardingPolicy,
                overCable: true)
        } catch let refused as RotorFSQueuePairsUnavailable
            where refused.step == .attach && !sessionHost.stopRequested() {
            sessionHost.diagnostic(
                "The Thunderbolt port has no RDMA queue pair for this connection. Connecting over the network instead.")
            try connect(
                savedConnection,
                resumingSessionDirectory: resumingSessionDirectory,
                resumingShardingPolicy: resumingShardingPolicy,
                overCable: false)
        }
    }

    /// The session, over the routes `overCable` allows: every route, or,
    /// without it, only those that need no RDMA queue pair.
    private func connect(
        _ savedConnection: TLRemoteMountDefinition,
        resumingSessionDirectory: String?,
        resumingShardingPolicy: RotorFSConnectionShardingPolicy?,
        overCable: Bool
    ) throws {
        guard (resumingSessionDirectory != nil) == (resumingShardingPolicy != nil) else {
            throw TLProductError.invalidConfiguration(
                "The mounted folder's original multi-link settings are unavailable. Eject it in Finder, then Connect again.")
        }
        let shardingPolicy = resumingShardingPolicy ?? RotorFSMultiLinkPreference.sessionPolicy()
        // The lease is the first thing a session takes, and nothing is
        // written or mounted before it: a session refused it because
        // another one holds the connection ends `busy`, and the Agent
        // answers that with a wait rather than a read of the mount table.
        let lease = try store.acquireConnectionRuntimeLease(id: savedConnection.id)
        try withExtendedLifetime(lease) {
            var connection = savedConnection
            let (peerTrust, catalog) = try peerCatalog.resolveTrustedCatalog(
                trustID: connection.peerTrustID)
            guard let remoteShare = catalog.shares.first(where: {
                $0.id == connection.remoteShareID
            }) else {
                throw TLProductError.invalidConfiguration(
                    "the authenticated peer no longer publishes this share")
            }
            guard remoteShare.available,
                  remoteShare.desiredState == .running else {
                throw TLProductError.invalidConfiguration(
                    remoteShare.unavailableReason ??
                        "the authenticated remote share is stopped")
            }
            let catalogAccess: TLShareAccess = remoteShare.access == .readOnly
                ? .readOnly : .readWrite
            connection = try store.updateRemoteMountCatalog(
                id: connection.id, cachedPeerName: peerTrust.displayName,
                cachedShareName: remoteShare.name,
                cachedPort: remoteShare.port, cachedAccess: catalogAccess,
                catalogObservedAt: catalog.observedAt)
            // A connect starts from proved absence. A volume still in the
            // mount table under this connection's UUID is left from an
            // earlier session, and RotorFS never unmounts: it is the user's
            // to eject in Finder. A resume is the opposite: the volume still
            // standing IS the connection being resumed.
            if resumingSessionDirectory == nil {
                switch TLMountSafety.findExactMounts(
                    connectionID: connection.id
                ) {
                case .unavailable(let detail):
                    throw TLProductError.system(detail)
                case .records(let records):
                    guard records.isEmpty else {
                        throw TLProductError.staleState(
                            "\u{201C}\(connection.cachedShareName)\u{201D} is still mounted from an earlier session. Eject it in Finder, then connect again.")
                    }
                }
            }
            sessionHost.beginObservingStop()
            // Load one identity before probing; each cancellable attempt shares it.
            let identity = TLSharedRouteIdentity(
                try TLIdentityStore().loadIdentity().secIdentity)
            let probedConnection = connection
            let routeProbe = sessionHost.routeProbe
            let stopRequested = sessionHost.stopRequested
            // The board, read once for the whole connection: the browse
            // below and the rule that admits a saved route answer for
            // this one reading. The browse takes the standalone ports it
            // may look for the peer on; the rule takes the ports that
            // hold a cable, which is the weaker reading, so a port that is up
            // and running with its RDMA device keeps its saved route even
            // where its metadata bars it from discovery. A saved scoped
            // route on a port the cable has left is skipped rather than
            // paid for with a connect timeout. A board that could not be
            // read is nil and says nothing about any port, so the rule
            // stands down rather than dropping every cable route.
            let inventory = RotorFSThunderboltInterfaces.liveInventory()
            // A port the user turned off for RotorFS carries no folder: it
            // is no live port for a saved route, no port to look for the
            // Mac on, and its RDMA device does not count. Pairing reads the
            // inventory itself, and is not asked here.
            // A port the other Mac turned off is not left out here: that
            // Mac names no route on it and refuses one, and what this Mac
            // last heard of it may be older than the cable in the port.
            let portsOff = RotorFSFolderPorts.shared.interfacesOff
            let livePorts = inventory?.livePorts.subtracting(portsOff)
            // A session that runs without the cable walks no direct
            // route: none is looked for, and no RDMA device counts.
            let browsePorts = overCable
                ? (inventory?.evidence ?? []).filter {
                    !portsOff.contains($0.interfaceName)
                }
                : []
            let failedBrowses = RotorFSFailedPortBrowses()
            let discoveryDiagnostic = sessionHost.discoveryDiagnostic
            let directCandidates = overCable
                ? try peerCatalog.directConnectionCandidates(
                    peerTrust: peerTrust,
                    standaloneInterfaces: browsePorts,
                    diagnostic: { failure in
                        failedBrowses.note(failure.interfaceName)
                        discoveryDiagnostic(failure)
                    })
                : []
            let activeDevices = overCable
                ? TLDirectConnectionProfile.detectActiveRDMADevices()
                    .devicesForInitialSelection
                    .subtracting(portsOff.map { "rdma_" + $0 })
                : []
            // The ports that have since proved a cable route to another
            // Mac, so a saved route from before a cable was moved is not
            // tried on the port the cable left it for. Only a port the
            // browse above looked at counts, since a route the browse
            // found again is tried whatever was proved since. A
            // configuration that cannot be read says nothing, and every
            // route is tried.
            let failedPorts = failedBrowses.noted
            let otherMacsPorts = TLConnectionTransportSelector
                .cablePortsProvedForOtherMacs(
                    than: peerTrust,
                    among: (try? store.load().peerTrusts) ?? [],
                    browsed: Set(browsePorts.filter {
                        !failedPorts.contains($0.interfaceName)
                    }.map(\.rdmaDevice)))
            let multiLink = shardingPolicy == .multiLink
            // Whether the port refused this session a queue pair: its
            // probe's here, or its link's before this pass began.
            let queuePairsRefused = RotorFSQueuePairsRefusal(!overCable)
            let probe: @Sendable (
                TLConnectionTransportSelection, TLTransportProbeCancellation
            ) throws -> TLConnectionTransportProbeResult = { candidate, cancellation in
                do {
                    return try TLAuthenticatedShareGrantProbe.probe(
                        for: probedConnection, peerTrust: peerTrust,
                        identity: identity.secIdentity,
                        selection: candidate, routeProbe: routeProbe,
                        cancellation: cancellation)
                } catch let refused as RotorFSQueuePairsUnavailable {
                    queuePairsRefused.note()
                    throw refused
                }
            }
            var additionalReadLanes: [TLConnectionTransportSelection] = []
            var selected: (selection: TLConnectionTransportSelection, access: TLShareAccess)
            // The setting allows using links together: as many lanes as
            // prove, one included, and with none the ordinary route walk,
            // which also reaches an unscoped cable route and the network.
            // The volume takes the share's own grant either way.
            var readsOverLanes = false
            let lanes = multiLink
                ? try TLConnectionTransportSelector.selectReadLanes(
                    peerTrust: peerTrust, activeRDMADevices: activeDevices,
                    livePorts: livePorts,
                    additionalDirectCandidates: directCandidates,
                    cablePortsProvedForOtherMacs: otherMacsPorts,
                    sessionStopRequested: stopRequested, probe: probe)
                : nil
            if let lanes, let first = lanes.selections.first, let access = lanes.access {
                selected = (first, access)
                additionalReadLanes = Array(lanes.selections.dropFirst())
                readsOverLanes = true
            } else {
                selected = try TLConnectionTransportSelector.select(
                    peerTrust: peerTrust, activeRDMADevices: activeDevices,
                    livePorts: livePorts,
                    additionalDirectCandidates: directCandidates,
                    cablePortsProvedForOtherMacs: otherMacsPorts,
                    alreadyFailed: lanes?.failedRoutes ?? [],
                    sessionStopRequested: stopRequested, probe: probe)
            }
            guard !sessionHost.stopRequested() else {
                throw TLProductError.system(
                    "The connection was stopped while synchronizing access.")
            }
            guard selected.access == catalogAccess else {
                throw TLProductError.invalidConfiguration(
                    "the authenticated share access response does not match the fresh catalog")
            }
            // The one durable write the route walk makes, and it happens
            // here rather than inside it: the whole proved set is checked
            // against the saved hints and re-stamped in one mutation, once
            // the walk has chosen it. Another Connect to the same Mac may
            // have re-stamped the same hints since this one read the
            // trust; that changes no route and is accepted.
            if selected.selection.kind == .rdma {
                let routes = try store.recordProbedDirectRoutes(
                    peerTrust: peerTrust,
                    selections: [selected.selection] + additionalReadLanes)
                selected.selection = routes[0]
                additionalReadLanes = Array(routes.dropFirst())
            }
            if readsOverLanes {
                for (index, lane) in ([selected.selection] + additionalReadLanes).enumerated() {
                    let client = lane.rdmaRoute!.clientGID.map { String(format: "%02x", $0) }.joined()
                    let server = lane.rdmaRoute!.serverGID.map { String(format: "%02x", $0) }.joined()
                    sessionHost.diagnostic("multilink_route lane=\(index) device=\(lane.rdmaDevice!) address=\(lane.host) clientGID=\(client) serverGID=\(server) trust=\(peerTrust.id.uuidString) peerSPKI=\(peerTrust.fingerprint.rawValue) access=\(selected.access.rawValue)")
                }
            }
            let broker = try TLCredentialBroker(
                selection: selected.selection,
                resumingSessionDirectory: resumingSessionDirectory,
                additionalReadLanes: additionalReadLanes,
                links: sessionHost.links)
            // A link of a multi-link session that goes down from here on,
            // before the module admits its lanes and records their links,
            // is one this process's link watcher notes (oneLinkWentDown).
            let lanesUpAtNanoseconds = DispatchTime.now().uptimeNanoseconds
            sessionHost.noteLinkDevices(
                selected.selection.kind == .rdma ? broker.readLaneDevices : [])
            if selected.selection.kind == .rdma, broker.readLaneDevices.count > 1 {
                RotorFSLinkWatchStart()
            }
            if resumingSessionDirectory != nil {
                // The adoption is the claim, and it is made here because
                // everything after it can fail: a mount table that cannot
                // be read, a re-arm lost, a stop, a module that never
                // asks. Each of those unwinds through the broker's
                // `deinit`, and one that took the socket path with it
                // would leave a standing volume no later press could ever
                // reach — the module was mounted with that path and no
                // other. Only a read that proves the volume gone takes
                // the claim back, and the two reads below are the ones
                // that can.
                broker.retainsSessionDirectory = true
            }
            // Severing is guaranteed rather than remembered. The relay
            // does not end on its own — its pumps hold the broker alive
            // while blocked on reads — and a session can leave this scope
            // from a dozen places: a stop during the mount, a stop during
            // the telemetry acknowledgement, a throw out of credential
            // service, an interruption, a clean end. Every one of those
            // must leave the data path dead, so the exit itself carries
            // it. Paths that report containment sever explicitly first,
            // so the report follows the fact; this is idempotent.
            defer { broker.severDataPath() }
            /// Mounts the volume and waits for the mount request to
            /// finish. Only a connect runs this: a resume finds the
            /// volume already there.
            func mountTheVolume() throws {
                guard let mountResource = connection.resourceURL(
                    brokerSocketPath: broker.socketPath) else {
                    throw TLProductError.system(
                        "RotorFS couldn’t prepare the folder for Finder.")
                }
                guard !sessionHost.stopRequested() else {
                    throw TLProductError.system(
                        "The connection was stopped while mounting.")
                }
                // The broker keeps serving the extension while the mount
                // request runs.
                let mountRequest = RotorFSConnectionInProcessMount(
                    resourceURL: mountResource)
                func abandonMountAttempt(after reason: Error) -> Error {
                    // Giving up on the mount proves nothing about the
                    // volume: fskitd can publish it moments later, and
                    // RotorFS never removes it. So the session waits for
                    // the request's outcome before it lets go of its lease,
                    // and ends naming a volume that outcome reports, with
                    // the eject that removes it. In the Agent, the read
                    // when the session ends records that volume too.
                    if mountRequest.isRunning {
                        // The wait has no bound of its own, so it is said
                        // rather than left to look like a hang.
                        sessionHost.diagnostic(
                            "Waiting for the system to answer the mount request before the connection ends.")
                    }
                    return mountRequest.abandon(
                        after: reason, shareName: connection.cachedShareName)
                }
                do {
                    try TLServeMountCredentialRequests(
                        mountIsRunning: { mountRequest.isRunning },
                        stopRequested: sessionHost.stopRequested,
                        totalTimeoutSeconds:
                            TLConnectionTimingPolicy.mountRequestTotalSeconds,
                        servePending: { deadline in
                            try broker.servePending(
                                connection: connection, timeoutSeconds: 1,
                                deadline: deadline,
                                stopRequested: sessionHost.stopRequested)
                        })
                } catch {
                    throw abandonMountAttempt(after: error)
                }
                let mountResult = mountRequest.waitForCompletion(
                    timeoutSeconds:
                        TLConnectionTimingPolicy.mountRequestTotalSeconds)
                guard mountResult.completed, mountResult.succeeded else {
                    throw abandonMountAttempt(after: TLProductError.system(
                        mountResult.detail ?? "mount failed"))
                }
            }
            if resumingSessionDirectory == nil {
                try mountTheVolume()
                // The mount is the claim, for the same reason the
                // adoption above is one: the volume now standing was
                // mounted with this broker's socket path and no other, and
                // everything after this point can fail — the two reads
                // below, a stop, an event this session cannot write. Each
                // of those unwinds through `deinit`, which would otherwise
                // take the directory with it and leave a mounted volume no
                // press could ever reach. Only a read that proves the
                // volume gone takes the claim back.
                broker.retainsSessionDirectory = true
                // The Agent is told the name here rather than with the
                // ready event, because the failure this covers is the one
                // in between: a session that mounted its volume and then
                // could not read the mount table leaves through a throw,
                // and the Agent's own read that finds that volume needs the
                // directory's name to offer a Reconnect for it. The
                // volume's place is not known yet — the read that fails is
                // the read that learns it — so this event carries none.
                try sessionHost.report(RotorFSConnectionSessionEvent(
                    event: "connection_mounted", connection: connection,
                    mounted: true, mountPath: "",
                    trustState: "verified",
                    runtimeTransport: nil, routeClass: nil,
                    telemetryPath: broker.telemetryPath,
                    sessionDirectory: broker.sessionDirectoryName,
                    shardingPolicy: shardingPolicy,
                    runtimeAccess: broker.runtimeAccess))
            }
            let mountedPath: String
            // The first of the two reads that can take the claim back.
            // Fail closed: a table RotorFS could not read proves nothing
            // about the volume this session mounted or was asked to take
            // back, so the directory stays and its removal is left to
            // whoever can prove the volume gone.
            let exactMounts = TLMountSafety.findExactMounts(
                connectionID: connection.id)
            broker.retainsSessionDirectory =
                TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                    exactMounts: exactMounts)
            switch exactMounts {
            case .unavailable(let detail):
                throw TLProductError.system(detail)
            case .records(let records):
                guard let record = records.first else {
                    // A proved absence, and for a resume one of the two
                    // proofs that let the adopted directory go with this
                    // broker: no volume is left to hand a credential to.
                    throw TLProductError.system(
                        resumingSessionDirectory == nil
                            ? "The mount request finished, but the exact RotorFS mount is absent."
                            : "The exact RotorFS mount is gone, so there is nothing to reconnect. Connect opens the folder again.")
                }
                mountedPath = record.mountPoint
            }
            // The second read, and the other proof. It answers two
            // questions from the one table, which is why the read is taken
            // here and handed to both: whether the volume standing at that
            // place is this connection's, and what the session makes of
            // the directory it claimed. A volume ejected or replaced
            // between the two reads is proved gone here and takes the
            // claim with it; a table this read could not see keeps it.
            let standingMount = TLMountSafety.inspect(at: mountedPath)
            broker.retainsSessionDirectory =
                TLSessionDirectoryClaimPolicy.retainsClaimedDirectory(
                    inspection: standingMount,
                    connectionID: connection.id)
            _ = try TLMountSafety.requireRotorFSMount(
                inspection: standingMount, connectionID: connection.id)
            if resumingSessionDirectory != nil {
                // The arm is the press, and the one credential it serves
                // spends it. Nothing before this point could have handed
                // the module anything: while no session owned it, the
                // broker answered every poll with a rejection. The mount
                // is proved present first, so a volume ejected in the
                // meantime is refused a credential rather than handed one.
                // The arm is refused for anything but the untouched broker
                // this resume adopted, which the module can take out of
                // reach by reporting the ended session terminal on the
                // freshly bound socket first; the next press adopts the
                // directory into a broker of its own and finds a module
                // already polling.
                guard broker.rearmForResume() else {
                    throw TLProductError.system(
                        "RotorFS couldn’t resume this connection. Reconnect to try again.")
                }
                guard !sessionHost.stopRequested() else {
                    throw TLProductError.system(
                        "The connection was stopped while reconnecting.")
                }
                try serveResumedCredentialRequest(
                    connection: connection, broker: broker)
            }
            let isResume = resumingSessionDirectory != nil
            switch RotorFSReadAheadStartGate.decision(
                standingMount: standingMount,
                transport: selected.selection.kind,
                preferenceEnabled: RotorFSReadAheadPreference.isEnabled()) {
            case .start(let record):
                if broker.startKernelAdvice(on: record) {
                    let access = record.readOnly ? "ro" : "rw"
                    connectionHealthLog.info(
                        "kernel_advice_start connection=\(connection.id.uuidString, privacy: .public) lanes=\(broker.readLaneCount) access=\(access, privacy: .public) resumed=\(isResume)")
                } else {
                    connectionHealthLog.info(
                        "kernel_advice_skip connection=\(connection.id.uuidString, privacy: .public) reason=rejected resumed=\(isResume)")
                }
            case .skip(let reason):
                connectionHealthLog.info(
                    "kernel_advice_skip connection=\(connection.id.uuidString, privacy: .public) reason=\(reason, privacy: .public) resumed=\(isResume)")
            }

            /// Ends a session that was told to stop, wherever the stop is
            /// noticed.
            ///
            /// Severing comes first: the relay does not end on its own,
            /// because its pumps hold the broker alive while blocked on
            /// reads, and RotorFS never unmounts. Without this a peer
            /// disconnect or a trust revoke reports containment while the
            /// volume keeps reading and writing to the peer it just cut
            /// off.
            func reportAdministrativeStop() throws {
                broker.severDataPath()
                // A stop ends the connection's session rather than
                // interrupting it, and only an interruption is a thing a
                // Reconnect acts on: nothing will ever be handed a
                // credential through this broker's directory again, even
                // where the volume outlives the stop. So the directory
                // goes with the broker, which for a resumed session is
                // the directory it adopted.
                broker.retainsSessionDirectory = false
                let volumeLeftMounted: Bool
                switch TLConnectionMountMonitoringPolicy.decide(
                    inspection: TLMountSafety.inspect(at: mountedPath),
                    connectionID: connection.id
                ) {
                case .exactMountPresent, .inspectionUnavailable:
                    // Fail closed: an unreadable mount table keeps the
                    // reconnect fence, and the Agent clears it as soon as
                    // an inspection proves the volume absent.
                    volumeLeftMounted = true
                case .mountDisappeared:
                    volumeLeftMounted = false
                }
                try sessionHost.report(RotorFSConnectionSessionEvent(
                    event: "connection_stopped",
                    connection: connection,
                    mounted: volumeLeftMounted,
                    mountPath: mountedPath,
                    trustState: "pinned_unverified",
                    runtimeTransport: nil, routeClass: nil,
                    telemetryPath: broker.telemetryPath,
                    stopReason: .administrative))
            }

            try sessionHost.report(RotorFSConnectionSessionEvent(
                event: "connection_ready", connection: connection, mounted: true,
                mountPath: mountedPath,
                trustState: "verified",
                runtimeTransport: selected.selection.runtimeTransport,
                routeClass: selected.selection.routeClass,
                telemetryPath: broker.telemetryPath,
                runtimeAccess: broker.runtimeAccess,
                readLanes: selected.selection.kind == .rdma
                    ? broker.readLaneCount : nil,
                // The folder runs over the network though its cable is in:
                // the Agent says why on its status.
                queuePairsUnavailable: selected.selection.kind != .rdma &&
                    queuePairsRefused.noted))
            if let agentChannel = sessionHost.agentChannel {
                do {
                    try waitForTelemetryAcquisitionAcknowledgement(
                        from: agentChannel)
                } catch {
                    // The wait throws when the stop flag is raised, and
                    // a deliberate stop must not become an interruption.
                    if sessionHost.stopRequested() {
                        try reportAdministrativeStop()
                        return
                    }
                    let acquisitionError = error
                    try? interruptMountedConnection(
                        connection, selection: selected.selection,
                        broker: broker,
                        mountedPath: mountedPath,
                        transportIsDead: !broker.relayIsActive,
                        cause: .supervisingProcessEnded,
                        detail: acquisitionError.localizedDescription,
                        diagnosticReason: .telemetryAcquisitionFailed,
                        observedAtNanoseconds:
                            DispatchTime.now().uptimeNanoseconds)
                    throw acquisitionError
                }
            }

            let controlReader = try sessionHost.agentChannel.map {
                try ConnectionControlChannelWatcher(descriptor: $0)
            }
            var pendingProbe: TLConnectionPendingOperation<ConnectionRDMAProbe>?
            var pendingInterruption: ConnectionPendingInterruption?
            var controlReachedEnd = false
            defer {
                if let pendingProbe {
                    pendingProbe.cancel()
                    let probeExitDeadline = TLMonotonicTimePolicy.addingSaturated(
                        TLMonotonicTimePolicy.nanoseconds(
                            for: TLConnectionRelayInterruptionPolicy
                                .maximumSynchronousRDMAProbeSeconds),
                        to: DispatchTime.now().uptimeNanoseconds)
                    while pendingProbe.result == nil,
                          DispatchTime.now().uptimeNanoseconds < probeExitDeadline {
                        _ = Darwin.poll(nil, 0, 5)
                    }
                }
            }
            // Every decision about the direct-device window is made in
            // this value; the loop below only feeds it and acts on it.
            var directDeviceMonitor = TLDirectDeviceMonitor()
            var directTransportIsDead = false
            var brokerFailureLogged = false
            var transportLossDiagnosticReason: RotorFSConnectionInterruptionDiagnosticReason?
            var transportLossObservedAtNanoseconds: UInt64?
            var transportLossDetail =
                "The fixed authenticated transport ended."
            while true {
                if let interruption = pendingInterruption {
                    try interruptMountedConnection(
                        connection, selection: selected.selection,
                        broker: broker, mountedPath: mountedPath,
                        transportIsDead: interruption.transportIsDead,
                        cause: interruption.cause, detail: interruption.detail,
                        diagnosticReason: interruption.diagnosticReason,
                        observedAtNanoseconds: interruption.observedAtNanoseconds)
                    return
                }
                if let controlReader {
                    // The Agent sends nothing on this channel, so
                    // the only thing left to learn from it is that the
                    // Agent has gone. Its end is a supervising-process
                    // interruption.
                    controlReachedEnd =
                        try controlReachedEnd || controlReader.readAvailable()
                    if controlReachedEnd {
                        try interruptMountedConnection(
                            connection, selection: selected.selection,
                            broker: broker,
                            mountedPath: mountedPath,
                            transportIsDead: !broker.relayIsActive,
                            cause: .supervisingProcessEnded,
                            detail: "The RotorFS Agent control channel ended.",
                            diagnosticReason: .agentControlChannelEnded,
                            observedAtNanoseconds:
                                DispatchTime.now().uptimeNanoseconds)
                        return
                    }
                }

                if pendingInterruption != nil {
                    _ = Darwin.poll(nil, 0, 10)
                    continue
                }

                if sessionHost.stopRequested() {
                    // A sandboxed RotorFS holds no unmount authority, so an
                    // administrative Stop cannot end in an unmount. End the
                    // session — which severs the data path, because the
                    // relay lives in this process — and report whether the
                    // volume outlived it. An unmount attempt would fail in
                    // the sandbox and make every shutdown, pause and peer
                    // operation exit non-zero, which the Agent would read
                    // as a crash.
                    // Sever the path before reporting the stop. The relay
                    // does not end on its own: its pumps hold the broker
                    // alive while blocked on reads, and RotorFS never
                    // unmounts. Without this a peer
                    // disconnect or a trust revoke reports containment
                    // while the volume keeps reading and writing to the
                    // peer it just cut off.
                    try reportAdministrativeStop()
                    return
                }

                if sessionHost.takeHandoverRequest() {
                    // The volume answers once what it admitted before the
                    // notice has run here and its buffered writes went out,
                    // then holds what comes next for the resume that takes
                    // it over. That resume is the Agent's to start once
                    // this session has ended as any interrupted one does,
                    // keeping the directory the volume's mount names.
                    switch broker.requestHandover(
                        deadline: Date().addingTimeInterval(
                            Self.handoverAnswerSeconds),
                        stopRequested: sessionHost.stopRequested) {
                    case .drained:
                        pendingInterruption = ConnectionPendingInterruption(
                            transportIsDead: true,
                            cause: .handover,
                            detail: "RotorFS is upgrading the connection to a faster link.",
                            observedAtNanoseconds:
                                DispatchTime.now().uptimeNanoseconds,
                            diagnosticReason: .handover)
                        continue
                    case .refused, .unavailable:
                        try sessionHost.report(RotorFSConnectionSessionEvent(
                            event: "connection_handover_refused",
                            connection: connection, mounted: true,
                            mountPath: mountedPath,
                            trustState: "pinned_unverified",
                            runtimeTransport: selected.selection.runtimeTransport,
                            routeClass: selected.selection.routeClass,
                            telemetryPath: broker.telemetryPath))
                    }
                }

                let mountInspection = TLMountSafety.inspect(
                    at: mountedPath)
                switch TLConnectionMountMonitoringPolicy.decide(
                    inspection: mountInspection,
                    connectionID: connection.id
                ) {
                case .exactMountPresent, .inspectionUnavailable:
                    break
                case .mountDisappeared:
                    if !directTransportIsDead {
                        // Absence establishes that the volume is gone,
                        // not why. Finder eject and an OS-terminated
                        // filesystem extension can both reach this branch
                        // before a transport failure has been observed.
                        //
                        // The relay is deliberately not consulted here.
                        // Its client is the FSKit extension, which the
                        // unmount retires, so `stopRelay` always runs a
                        // moment before the vanished mount is observed.
                        // Reading that as transport loss would make every
                        // deliberate eject report an interruption that
                        // claims RotorFS unmounted the folder.
                        //
                        // The volume the socket path belonged to is
                        // gone, so a kept directory would name nothing.
                        // A resumed session's adopted directory ends here
                        // with the broker that bound it.
                        broker.retainsSessionDirectory = false
                        try sessionHost.report(RotorFSConnectionSessionEvent(
                            event: "connection_stopped",
                            connection: connection, mounted: false,
                            mountPath: mountedPath,
                            trustState: "pinned_unverified",
                            runtimeTransport: nil, routeClass: nil,
                            telemetryPath: broker.telemetryPath,
                            stopReason: .mountDisappeared))
                        return
                    }
                    pendingInterruption = ConnectionPendingInterruption(
                        transportIsDead: false,
                        cause: .mountDisappeared,
                        detail: "The exact RotorFS mount disappeared.",
                        observedAtNanoseconds:
                            DispatchTime.now().uptimeNanoseconds,
                        diagnosticReason: .mountDisappeared)
                    continue
                }

                let brokerDrain = broker.drainPending(
                    connection: connection,
                    stopRequested: sessionHost.stopRequested)
                let brokerDrainCompletedAtNanoseconds =
                    DispatchTime.now().uptimeNanoseconds
                if let failureDetail = brokerDrain.failureDetail {
                    transportLossDetail = failureDetail
                    if !brokerFailureLogged {
                        brokerFailureLogged = true
                        connectionHealthLog.error(
                            "broker_drain_failed connection=\(connection.id.uuidString, privacy: .public) observed_ns=\(brokerDrainCompletedAtNanoseconds) requests=\(brokerDrain.state.attemptedRequestCount) rejected=\(brokerDrain.state.rejectedRequestCount) infrastructure_failed=\(brokerDrain.state.infrastructureFailed) detail=\(failureDetail, privacy: .private)")
                    }
                }
                let beforeProbeNanoseconds =
                    DispatchTime.now().uptimeNanoseconds
                let relayIsActive = broker.relayIsActive
                if !relayIsActive && transportLossDiagnosticReason == nil {
                    transportLossDiagnosticReason = .relayEnded
                }
                var transportIsDead =
                    TLConnectionRelayInterruptionPolicy.transportIsDead(
                        relayIsActiveAfterProbe: relayIsActive,
                        directTransportIsDead: directTransportIsDead)
                if selected.selection.kind == .rdma {
                    let completedProbe = pendingProbe?.result
                    if completedProbe != nil { pendingProbe = nil }
                    let sample = completedProbe.map { probe -> TLDirectDeviceSample in
                        let outcome: TLDirectDeviceSample.Outcome
                        if let device = selected.selection.rdmaDevice,
                           probe.result.provesSelectedDeviceAbsent(device) {
                            outcome = .selectedDeviceAbsent
                        } else if case .available = probe.result {
                            outcome = .present
                        } else {
                            outcome = .unanswered
                        }
                        return TLDirectDeviceSample(
                            outcome: outcome,
                            requestedAtNanoseconds: probe.startedAtNanoseconds,
                            completedAtNanoseconds: probe.completedAtNanoseconds,
                            hostGapNanoseconds: probe.hostGapNanoseconds)
                    }
                    let step = directDeviceMonitor.check(
                        atNanoseconds: beforeProbeNanoseconds,
                        brokerPassWasIdle:
                            brokerDrain.state.attemptedRequestCount == 0 &&
                            !brokerDrain.state.infrastructureFailed,
                        transportIsDead: transportIsDead,
                        probe: sample.map { .completed($0) } ??
                            (pendingProbe == nil ? .idle : .running))
                    if let probe = completedProbe {
                        let selectedPresent = selected.selection.rdmaDevice.map {
                            !probe.result.provesSelectedDeviceAbsent($0)
                        } ?? false
                        let available: Bool
                        if case .available = probe.result { available = true } else { available = false }
                        let fresh = TLConnectionRelayInterruptionPolicy.successfulRDMAProbeIsFresh(
                            startedAtNanoseconds: probe.startedAtNanoseconds,
                            observedAtNanoseconds: probe.completedAtNanoseconds)
                        connectionHealthLog.log(level: available && selectedPresent && fresh ? .debug : .error,
                            "rdma_probe_observed connection=\(connection.id.uuidString, privacy: .public) requested_ns=\(probe.startedAtNanoseconds) worker_started_ns=\(probe.executionStartedAtNanoseconds) completed_ns=\(probe.completedAtNanoseconds) observed_ns=\(beforeProbeNanoseconds) host_gap_ns=\(probe.hostGapNanoseconds) check_gap_ns=\(step.checkGapNanoseconds) available=\(available) selected_present=\(available && selectedPresent) request_fresh=\(fresh)")
                    }
                    if let gap = step.extendedForGapNanoseconds {
                        connectionHealthLog.notice(
                            "rdma_monitoring_window_extended connection=\(connection.id.uuidString, privacy: .public) window_started_ns=\(directDeviceMonitor.windowStartedAtNanoseconds ?? 0) host_gap_ns=\(gap) extension_ns=\(directDeviceMonitor.hostStallExtensionNanoseconds ?? 0) observed_ns=\(beforeProbeNanoseconds)")
                    }
                    if let absentAt = step.selectedDeviceAbsentAtNanoseconds {
                        transportLossDiagnosticReason = transportLossDiagnosticReason ?? .rdmaDeviceAbsent
                        directTransportIsDead = true
                        transportIsDead = true
                        transportLossObservedAtNanoseconds =
                            transportLossObservedAtNanoseconds ?? absentAt
                        transportLossDetail =
                            "The selected Thunderbolt RDMA device is no longer active."
                    }
                    if step.startProbe {
                        // One bounded sample runs at a time. Neither worker
                        // owns lifecycle decisions.
                        let diagnosticConnectionID = connection.id.uuidString
                        connectionHealthLog.debug(
                            "rdma_probe_requested connection=\(diagnosticConnectionID, privacy: .public) requested_ns=\(beforeProbeNanoseconds)")
                        pendingProbe = TLConnectionPendingOperation { shouldStop in
                            let executionStarted = DispatchTime.now().uptimeNanoseconds
                            connectionHealthLog.debug(
                                "rdma_probe_started connection=\(diagnosticConnectionID, privacy: .public) requested_ns=\(beforeProbeNanoseconds) worker_started_ns=\(executionStarted)")
                            var enumerationHostGap: UInt64 = 0
                            let result = TLDirectConnectionProfile.detectActiveRDMADevices(
                                shouldStop: shouldStop,
                                measuredHostGap: { enumerationHostGap = $0 })
                            let probe = ConnectionRDMAProbe(
                                result: result,
                                startedAtNanoseconds: beforeProbeNanoseconds,
                                executionStartedAtNanoseconds: executionStarted,
                                completedAtNanoseconds:
                                    DispatchTime.now().uptimeNanoseconds,
                                hostGapNanoseconds: max(
                                    enumerationHostGap,
                                    executionStarted > beforeProbeNanoseconds
                                        ? executionStarted - beforeProbeNanoseconds
                                        : 0))
                            connectionHealthLog.debug(
                                "rdma_probe_completed connection=\(diagnosticConnectionID, privacy: .public) requested_ns=\(beforeProbeNanoseconds) completed_ns=\(probe.completedAtNanoseconds)")
                            return probe
                        }
                    }
                }

                let nowNanoseconds = DispatchTime.now().uptimeNanoseconds
                if transportIsDead {
                    if let relayLossObservedAtNanoseconds =
                            broker.relayLossObservationNanoseconds {
                        transportLossObservedAtNanoseconds = min(
                            transportLossObservedAtNanoseconds ??
                                relayLossObservedAtNanoseconds,
                            relayLossObservedAtNanoseconds)
                    } else if transportLossObservedAtNanoseconds == nil {
                        transportLossObservedAtNanoseconds = nowNanoseconds
                    }
                } else {
                    transportLossObservedAtNanoseconds = nil
                    transportLossDiagnosticReason = nil
                }
                let graceExpired =
                    TLConnectionRelayInterruptionPolicy
                        .relayLossGraceExpired(
                            observedAtNanoseconds:
                                transportLossObservedAtNanoseconds,
                            sampledAtNanoseconds: nowNanoseconds)
                let brokerDrainCompletedAfterLoss =
                    TLConnectionRelayInterruptionPolicy
                        .brokerDrainCompletedAfterLoss(
                            observedAtNanoseconds:
                                transportLossObservedAtNanoseconds,
                            completedAtNanoseconds:
                                brokerDrainCompletedAtNanoseconds)
                if let cause = TLConnectionRelayInterruptionPolicy.cause(
                    terminalReportReceived:
                        broker.terminalDisconnectRequested,
                    transportIsDead: transportIsDead,
                    brokerDrainState: brokerDrain.state,
                    relayLossGraceExpired: graceExpired,
                    brokerDrainCompletedAfterLoss:
                        brokerDrainCompletedAfterLoss
                ) {
                    let observedAtNanoseconds =
                        transportLossObservedAtNanoseconds ?? nowNanoseconds
                    // A terminal report can be a lane's own error that beat
                    // the link watcher's word that its cable went, so a lost
                    // link outranks it as it outranks a plain loss.
                    let laneLost = selected.selection.kind == .rdma &&
                        oneLinkWentDown(
                            devices: broker.readLaneDevices,
                            since: lanesUpAtNanoseconds,
                            observedAtNanoseconds: observedAtNanoseconds,
                            stopRequested: sessionHost.stopRequested)
                    pendingInterruption = ConnectionPendingInterruption(
                        transportIsDead: transportIsDead,
                        cause: laneLost ? .laneLost : cause,
                        detail: laneLost
                            ? "A Thunderbolt link went down. RotorFS is downgrading the connection to the links still up."
                            : cause == .serverEnded
                            ? "The authenticated server ended the share session."
                            : transportLossDetail,
                        observedAtNanoseconds: observedAtNanoseconds,
                        diagnosticReason: cause == .serverEnded
                            ? .extensionTerminalReport
                            : transportLossDiagnosticReason ?? .relayEnded)
                    continue
                }
                if brokerDrain.failureDetail != nil,
                   let cause = TLConnectionRelayInterruptionPolicy
                        .brokerInfrastructureFailureCause(
                            transportIsDead: transportIsDead,
                            brokerDrainState: brokerDrain.state) {
                    pendingInterruption = ConnectionPendingInterruption(
                        transportIsDead: false,
                        cause: cause,
                        detail: transportLossDetail,
                        observedAtNanoseconds:
                            brokerDrainCompletedAtNanoseconds,
                        diagnosticReason: .brokerDrainFailed)
                    continue
                }
                if let monitoringFailureObservedAt =
                        directDeviceMonitor.failureObservedAtNanoseconds,
                   !transportIsDead,
                   TLConnectionRelayInterruptionPolicy
                        .brokerDrainCompletedAfterLoss(
                            observedAtNanoseconds:
                                monitoringFailureObservedAt,
                            completedAtNanoseconds:
                                brokerDrainCompletedAtNanoseconds) {
                    pendingInterruption = ConnectionPendingInterruption(
                        transportIsDead: false,
                        cause: .transportHealthUnproved,
                        detail:
                            "RotorFS could not verify the selected Thunderbolt RDMA device within the required monitoring deadline.",
                        observedAtNanoseconds: monitoringFailureObservedAt,
                        diagnosticReason: .rdmaMonitoringDeadline)
                    continue
                }
                if !transportIsDead {
                    transportLossDetail =
                        "The fixed authenticated transport ended."
                }
            }
        }
    }

    /// Whether the transport this session lost went with one of the
    /// Thunderbolt links `devices` names while another stayed up, as this
    /// process's link watcher saw them since `since`, at the end of the
    /// settle the module's hold waits, from the moment the loss was
    /// observed: a lane's own error can end the session before IOKit tells
    /// the watcher that its cable went, and a Mac that sleeps ends its
    /// links one notification at a time. Every link gone before then ends
    /// the wait at once.
    private func oneLinkWentDown(
        devices: [String], since: UInt64, observedAtNanoseconds: UInt64,
        stopRequested: () -> Bool
    ) -> Bool {
        guard devices.count > 1 else { return false }
        let deadline = TLMonotonicTimePolicy.addingSaturated(
            UInt64(RotorFSLaneLossSettleMilliseconds) * 1_000_000,
            to: observedAtNanoseconds)
        while true {
            let lost = devices.filter { RotorFSLinkLostSince($0, since) }.count
            if lost == devices.count || stopRequested() {
                return false
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return TLConnectionRelayInterruptionPolicy.laneLost(
                    links: devices.count, lost: lost)
            }
            _ = Darwin.poll(nil, 0, 20)
        }
    }

    private func interruptMountedConnection(
        _ connection: TLRemoteMountDefinition,
        selection: TLConnectionTransportSelection,
        broker: TLCredentialBroker,
        mountedPath: String,
        transportIsDead: Bool,
        cause: RotorFSConnectionInterruptionCause,
        detail: String,
        diagnosticReason: RotorFSConnectionInterruptionDiagnosticReason,
        observedAtNanoseconds: UInt64
    ) throws {
        connectionHealthLog.error(
            "connection_interruption_selected connection=\(connection.id.uuidString, privacy: .public) cause=\(cause.rawValue, privacy: .public) reason=\(diagnosticReason.rawValue, privacy: .public) observed_ns=\(observedAtNanoseconds) selected_ns=\(DispatchTime.now().uptimeNanoseconds) transport_dead=\(transportIsDead) relay_active=\(broker.relayIsActive)")
        // RotorFS never unmounts: the sandbox refuses every mechanism. The
        // event says where the volume stands, and a volume still standing
        // waits for the user's eject in Finder.
        let mountOutcome: RotorFSConnectionInterruptionMountOutcome
        var resultDetail = detail
        switch TLMountSafety.inspect(at: mountedPath) {
        case .present(let current)
            where current.isRotorFS && current.connectionID == connection.id:
            mountOutcome = .exactPresent
            resultDetail += " The volume is still mounted."
        case .absent:
            mountOutcome = .exactAbsent
        case .present:
            mountOutcome = .unproved
            resultDetail +=
                " Something other than this connection is mounted at its mount point."
        case .unavailable(let inspectionDetail):
            mountOutcome = .unproved
            resultDetail +=
                " RotorFS could not read the mount table: \(inspectionDetail)"
        }
        // A volume that outlives its session is the one thing a Reconnect
        // can resume, and it resumes through this broker's socket path,
        // which is baked into its mount URL. So the directory outlives the
        // broker exactly when the volume outlives the session; every other
        // outcome lets it go with the object, including a resumed session
        // that started out keeping the directory it adopted and is ending
        // on a volume that is no longer there. An outcome that proved
        // nothing goes with them, which is the one place this path does
        // not fail closed and is the same rule read from the other end:
        // the Agent holds a kept directory's name only for an
        // exact-present interruption, so a directory kept on an unproved
        // outcome would be one no press could ever name again.
        broker.retainsSessionDirectory = mountOutcome == .exactPresent
        let emittedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        let elapsedNanoseconds = emittedAtNanoseconds >= observedAtNanoseconds
            ? emittedAtNanoseconds - observedAtNanoseconds : 0
        let occurredAt = Date().addingTimeInterval(
            -TimeInterval(elapsedNanoseconds) /
                TimeInterval(TLMonotonicTimePolicy.nanosecondsPerSecond))
        let interruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: connection.id,
            occurredAt: occurredAt,
            previousTransport: selection.runtimeTransport,
            cause: cause, mountOutcome: mountOutcome,
            detail: resultDetail,
            // Only the Agent can say whether this is resumable: it holds
            // the kept session directory, the trust epoch, and the answer
            // to whether this session has finished unwinding.
            resumable: false,
            sessionAccess: RotorFSWireAccess(
                broker.runtimeAccess ?? connection.cachedAccess),
            diagnosticReason: diagnosticReason)
        try sessionHost.report(RotorFSConnectionSessionEvent(
            event: "connection_interrupted", connection: connection,
            mounted: mountOutcome == .exactPresent,
            mountPath: mountedPath,
            trustState: "pinned_unverified",
            runtimeTransport: mountOutcome == .exactPresent
                ? selection.runtimeTransport : nil,
            routeClass: mountOutcome == .exactPresent
                ? selection.routeClass : nil,
            telemetryPath: broker.telemetryPath,
            sessionDirectory: broker.retainsSessionDirectory
                ? broker.sessionDirectoryName : nil,
            stopReason: .interrupted,
            interruption: interruption))
    }

    /// Hands the already mounted volume's module the one credential this
    /// press bought, and waits for the module's word that it took.
    ///
    /// Both waits are bounded and both failures are the resume's failure:
    /// the interruption, its event id and the volume are left exactly as
    /// they were. The second wait is the point. The handoff proves only
    /// that the credential reached the module and the relay is up; the
    /// rebind that follows can still be refused — a share renamed or moved
    /// to another identity, a write grant withdrawn, a route that will not
    /// come up — and the module stays failed, answering `EIO`, and keeps
    /// polling. Returning on the handoff alone would take the interruption
    /// away and show the person the folder as reconnected at the moment it
    /// was not.
    private func serveResumedCredentialRequest(
        connection: TLRemoteMountDefinition, broker: TLCredentialBroker
    ) throws {
        // The failed module polls every two seconds. Both deadlines use
        // uptime so a wall-clock correction cannot shorten or restart them.
        let requestDeadline = TLConnectionResumeTimingPolicy
            .credentialRequestDeadline(
                startingAt: DispatchTime.now().uptimeNanoseconds)
        while !broker.servedResumeCredential {
            try requireResumingModule(broker: broker)
            guard DispatchTime.now().uptimeNanoseconds < requestDeadline else {
                throw TLProductError.system(
                    "The mounted folder did not ask RotorFS to reconnect it.")
            }
            _ = try broker.servePending(
                connection: connection, timeoutSeconds: 1,
                stopRequested: sessionHost.stopRequested)
        }
        // Past the handoff the module may already be rebound on the relay
        // this broker holds up, and every way out but its word that the
        // rebind took ends with RotorFS saying the folder is not back. A
        // session that left a working path to the peer behind would make
        // that a lie — the same reason an administrative stop severs — so
        // the path goes first. The module then sees its channel close and
        // falls back to the failed session it was already in, which is the
        // state the next press expects to find.
        var moduleReportedResumed = false
        defer { if !moduleReportedResumed { broker.severDataPath() } }
        // The primary and auxiliaries handshake serially. Start one
        // family-sized allowance at the primary handoff; servicing an
        // auxiliary or receiving unrelated requests never renews it.
        let reportDeadline = TLConnectionResumeTimingPolicy(
            laneCount: broker.readLaneCount,
            metadataControl: broker.hasMetadataControl,
            writeLaneCount: broker.writeLaneCount).reportDeadline(
                startingAt: DispatchTime.now().uptimeNanoseconds)
        while true {
            if let report = broker.resumeReport {
                guard let refusal = report.refusalDetail else {
                    moduleReportedResumed = true
                    return
                }
                if report.refusesEveryResume {
                    throw RotorFSResumeRefused(message: refusal)
                }
                throw TLProductError.system(refusal)
            }
            try requireResumingModule(broker: broker)
            guard DispatchTime.now().uptimeNanoseconds < reportDeadline else {
                throw TLProductError.system(
                    "The mounted folder did not say whether it reconnected.")
            }
            _ = try broker.servePending(
                connection: connection, timeoutSeconds: 1,
                stopRequested: sessionHost.stopRequested)
        }
    }

    /// The two ways a resume ends before the module answers it: the person
    /// stopped the connection, and the module reported its session
    /// terminal instead. A terminal report during either wait is a
    /// failure like any other refusal — it is the module saying the
    /// session it was to resume is gone — and it has already taken the
    /// broker out of reach of an answer, so waiting for one would only
    /// spend the whole window.
    private func requireResumingModule(broker: TLCredentialBroker) throws {
        guard !sessionHost.stopRequested() else {
            throw TLProductError.system(
                "The connection was stopped while reconnecting.")
        }
        guard !broker.terminalDisconnectRequested else {
            throw TLProductError.system(
                "The mounted folder ended its session instead of reconnecting.")
        }
    }

    private func waitForTelemetryAcquisitionAcknowledgement(
        from agentChannel: Int32
    ) throws {
        let response = try TLWaitForConnectionTelemetryAcquisition(
            from: agentChannel,
            timeoutNanoseconds: 5_000_000_000,
            stopRequested: sessionHost.stopRequested)
        switch response {
        case RotorFSConnectionTelemetryAcquisitionWire.acknowledged:
            return
        case RotorFSConnectionTelemetryAcquisitionWire.rejected:
            return
        default:
            throw TLProductError.system(
                "RotorFS’s background service sent an unexpected reply about this connection.")
        }
    }

    /// One event as one line of the hosted connection protocol.
    static func encodedLine(_ event: RotorFSConnectionSessionEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(event)
        line.append(0x0a)
        return line
    }
}
