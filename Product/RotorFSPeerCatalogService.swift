import Foundation

/// The peer discovery, catalog, and browse operations behind the App's
/// Thunderbolt connect flow, which the Agent runs for the App's XPC verbs.
/// Every operation is read-only on the network side; `browse` records the
/// authenticated route hint, the described hardware model, and the served
/// catalog under the configuration lock, in two exclusive mutations, after
/// the network work.
struct RotorFSPeerCatalogService {
    let store: TLProductStore
    /// Polled between network attempts; a host that gave up on the
    /// operation stops it walking further routes.
    let stopRequested: @Sendable () -> Bool

    init(
        store: TLProductStore,
        stopRequested: @escaping @Sendable () -> Bool = { false }
    ) {
        self.store = store
        self.stopRequested = stopRequested
    }

    /// A cancelled operation starts no new scan or route attempt.
    private func checkStop() throws {
        if stopRequested() {
            throw TLProductError.system(
                "The peer operation was cancelled before it started new work.")
        }
    }

    /// The command error the App shows for a peer operation failure: the
    /// discovery, control, and contract errors first, then the shared
    /// product table.
    static func commandError(
        _ error: Error, step: String
    ) -> RotorFSCommandError {
        if let discovery = error as? RotorFSPeerDiscoveryError {
            // Each of these is a fault on this Mac, not on the other one:
            // its Thunderbolt link, its own browse, or its own network
            // state, so the recovery names what this Mac can do.
            let code: String
            let recovery: String
            switch discovery {
            case .bridgeUnavailable:
                code = "thunderbolt_bridge_unavailable"
                recovery = Self.thunderboltLinkRecovery
            case .browseFailed:
                code = "peer_discovery_failed"
                recovery = Self.proofNeverRanRecovery
            case .commandFailed:
                code = "peer_mapping_failed"
                recovery = Self.proofNeverRanRecovery
            case .localNetworkDenied:
                let scan = step == "peer_discovery"
                return .init(
                    code: "local_network_access_denied", step: step,
                    message: scan
                        ? RotorFSLocalNetworkPermission.pendingDiagnosis
                        : RotorFSLocalNetworkPermission.diagnosis,
                    recovery: scan
                        ? RotorFSLocalNetworkPermission.pendingAction
                        : RotorFSLocalNetworkPermission.action)
            }
            return .init(
                code: code, step: step, message: error.localizedDescription,
                recovery: recovery)
        }
        if let control = error as? RotorFSPeerControlClientError {
            // The two disabled peers the reader chose: the Trust sheet
            // said which link the pairing runs over — by naming it, or by
            // having one to name and saying nothing — and the trust was to
            // be proved over that link, so each refusal is said in the
            // sheet's terms rather than through the diagnostic sentence the
            // other mapping failures carry, and each recovery says what
            // Retry does: re-read the card and show the link the next
            // attempt runs over.
            if control == Self.requestedPortGone {
                return .init(
                    code: "peer_mapping_disabled", step: step,
                    message: Self.requestedPortGoneMessage,
                    recovery: Self.requestedPortGoneRecovery)
            }
            if control == Self.secondLinkAppeared {
                return .init(
                    code: "peer_mapping_disabled", step: step,
                    message: Self.secondLinkAppearedMessage,
                    recovery: Self.secondLinkAppearedRecovery)
            }
            // A disabled peer is this Mac's link or route failing, apart
            // from another version on the other Mac; a refusal is the
            // other Mac's answer; the rest are a connection that broke.
            let code: String
            var recovery = Self.peerUnavailableRecovery
            switch control {
            case .disabledPeer:
                code = "peer_mapping_disabled"
                recovery = control == .otherVersion
                    ? Self.otherVersionRecovery
                    : Self.thunderboltLinkRecovery
            case .remote:
                // The other Mac answered and refused: its trust or the
                // transaction no longer matches this Mac's.
                code = "peer_request_rejected"
                recovery = Self.peerRefusedRecovery
            case .unexpectedEnd: code = "peer_control_ended"
            case .unexpectedResponse: code = "peer_control_invalid_response"
            }
            return .init(
                code: code, step: step, message: error.localizedDescription,
                recovery: recovery)
        }
        if let unreachable = error as? RotorFSPeerUnreachable {
            return .init(
                code: "peer_unreachable", step: step,
                message: unreachable.message,
                recovery: unreachable.recovery)
        }
        if let mounted = error as? RotorFSPeerTrustPreviousVolumeMounted {
            return .init(
                code: "peer_trust_volume_mounted", step: step,
                message: mounted.message, recovery: mounted.recovery)
        }
        // The two answers to a trust request that are not failures of
        // this Mac: each carries its own sentence and the same next step.
        if let declined = error as? RotorFSPeerTrustDeclined {
            return .init(
                code: "peer_trust_declined", step: step,
                message: declined.message, recovery: declined.recovery)
        }
        if let timedOut = error as? RotorFSPeerTrustApprovalTimedOut {
            return .init(
                code: "peer_trust_approval_timeout", step: step,
                message: timedOut.message, recovery: timedOut.recovery)
        }
        if let proof = error as? RotorFSPeerPhysicalProofError {
            // The code and the recovery are chosen together: a check that
            // never ran on this Mac is not fixed by the cable, so it asks
            // for a later attempt or a fresh start of the service. A check that ran and failed
            // carries its own sentence as the message, so its recovery
            // points at the cable between the two Macs.
            let code: String
            let recovery: String
            switch proof {
            case .providerUnavailable:
                code = "physical_proof_provider_unavailable"
                recovery = Self.proofNeverRanRecovery
            case .helperUnavailable:
                code = "physical_proof_helper_unavailable"
                recovery = Self.proofNeverRanRecovery
            case .invalidReceipt:
                code = "physical_proof_invalid"
                recovery = Self.proofRetryRecovery
            case .helperFailure:
                code = "physical_proof_helper_failed"
                recovery = Self.proofRetryRecovery
            case .coordinatorUnavailable:
                code = "physical_proof_coordinator_unavailable"
                recovery = Self.proofRetryRecovery
            }
            return .init(
                code: code, step: step, message: error.localizedDescription,
                recovery: recovery)
        }
        if error is RotorFSPeerControlServerError {
            return .init(
                code: "peer_control_listener_unavailable", step: step,
                message: error.localizedDescription,
                recovery: Self.proofNeverRanRecovery)
        }
        if error is RotorFSPeerControlContractError {
            return .init(
                code: "peer_control_invalid_frame", step: step,
                message: error.localizedDescription,
                recovery: "Update RotorFS on both computers and retry.")
        }
        return RotorFSCommandErrorMapping.commandError(error, step: step)
    }

    /// The Thunderbolt check never ran: RotorFS could not start or
    /// validate it on this Mac, which a cable does not fix and a later
    /// attempt, or a fresh start of the background service that runs it,
    /// can. The service restarts from Login Items, as RFS-366 says.
    private static let proofNeverRanRecovery =
        "Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions."
    /// This Mac's Thunderbolt link is not there to discover over: the
    /// Thunderbolt check's own recovery, since the cable is what a person
    /// can check.
    private static let thunderboltLinkRecovery =
        "Try again. If it keeps failing, check the Thunderbolt cable between the two computers."
    /// The other Mac answered and refused the request.
    private static let peerRefusedRecovery =
        "Open the details for that Mac from its card to review the pairing before reconnecting."
    /// The other Mac answers another version of RotorFS.
    private static let otherVersionRecovery =
        "Update RotorFS on both computers and retry."
    /// A peer-control exchange with the other Mac failed: the same next
    /// step the authenticated connection's failures name, since the
    /// person can only check the other Mac and try again.
    private static let peerUnavailableRecovery =
        "Check that the other Mac is awake and connected, then try again."
    /// The check ran and said why it failed, and its own sentence is the
    /// message; the recovery says only what the user can do about it.
    private static let proofRetryRecovery =
        "Try again. If it keeps failing, check the Thunderbolt cable between the two computers."

    /// A trust request names the port its sheet showed, and the trust is
    /// proved over that port or not at all. The refusal is raised where the
    /// scan behind the request no longer puts the Mac's card there, and it
    /// is this exact value so the mapping above can say it in the sheet's
    /// own words.
    static let requestedPortGone = RotorFSPeerControlClientError.disabledPeer(
        "the port the trust request named is no longer one of this Mac's links to it")
    static let requestedPortGoneMessage =
        "The link this sheet named is no longer one this Mac can pair over."
    static let requestedPortGoneRecovery =
        "Try again. The next attempt pairs over the link this Mac has to that Mac now."

    /// A sheet that named no link had one to name: the pairing runs over
    /// the link there is, and the person is shown nothing because there is
    /// nothing to choose. The refusal is raised where the scan behind the
    /// request folds a second one into the same card, so the sheet at the
    /// press named neither of the two the proof could take.
    static let secondLinkAppeared = RotorFSPeerControlClientError.disabledPeer(
        "the trust request expected one link to this Mac and the scan found more than one")
    static let secondLinkAppearedMessage =
        "A second link to this Mac appeared while the sheet was open."
    static let secondLinkAppearedRecovery =
        "Try again. The sheet then says which link the pairing runs over."

    /// The `discoverPhysicalPeers` verb. Discovery is read-only and does
    /// not grant authority. The Agent excludes its own advertisement by
    /// identity. If identity access is unavailable, catalog and trust
    /// operations still fail closed when they require their single strict
    /// identity snapshot.
    func discover() throws -> RotorFSPeerDiscoveryResult {
        try checkStop()
        let localFingerprint = TLIdentityStore().readiness()
            .fingerprint?.rawValue
        return try RotorFSPeerDiscovery().scan(
            excludingFingerprint: localFingerprint)
    }

    /// The `peerCatalog` verb: the shares an untrusted physical peer offers.
    func catalog(discoveryID: UUID) throws -> [RotorFSRemoteShare] {
        try checkStop()
        let identity = try TLIdentityStore().loadIdentity()
        let peer = try physicalPeer(
            discoveryID: discoveryID,
            excludingFingerprint:
                identity.peerIdentity.fingerprint.rawValue)
        let client = try RotorFSPeerControlClient(
            peer: peer, identity: identity.secIdentity,
            stopRequested: stopRequested)
        defer { client.cancel() }
        try verifyDescription(try client.describe(), physicalPeer: peer)
        return try client.catalog().shares
    }

    /// The `browsePeer` verb: the shares a trusted peer offers.
    func browse(trustID: UUID) throws -> [RotorFSRemoteShare] {
        try checkStop()
        return try resolveTrustedCatalog(trustID: trustID).1.shares
    }

    /// A working Ethernet catalog route does not rule out a newly connected
    /// Thunderbolt port. A connection therefore discovers these candidates
    /// independently of catalog fallback. Advertisements grant no authority:
    /// the selector must authenticate the saved peer and prove its RDMA route
    /// before the store admits a new hint or the broker can hand it to FSKit.
    /// `standaloneInterfaces` is the ports this Mac holds right now, read
    /// once by the caller: the browse below and the rule that admits a
    /// saved route answer for the same reading rather than for two taken
    /// milliseconds apart.
    func directConnectionCandidates(
        peerTrust: TLPeerTrust,
        standaloneInterfaces: [RotorFSThunderboltInterfaceEvidence],
        diagnostic: @Sendable (RotorFSPeerDiscoveryFailure) -> Void
    ) throws -> [TLConnectionTransportSelection] {
        try checkStop()
        guard peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "direct route discovery requires active peer trust")
        }
        // Discovery reports ordinary failures per port and keeps candidates
        // from the other ports. Cancellation and a Local Network denial end
        // the operation instead of becoming an unexplained empty result.
        let candidates = try RotorFSPeerDiscovery()
            .independentThunderboltCandidates(
                fingerprint: peerTrust.fingerprint.rawValue,
                standaloneInterfaces: standaloneInterfaces,
                stopRequested: stopRequested,
                diagnostic: diagnostic)
        try checkStop()
        let observedAt = Date()
        return candidates.map { endpoint, device in
            TLConnectionTransportSelection(
                kind: .rdma, host: endpoint.address, rdmaDevice: device,
                authenticatedAt: observedAt, linkClass: .thunderbolt)
        }
    }

    /// `port` is a local interface the request already named to the person,
    /// and the scan folds the Mac's contacts onto it while it is one of
    /// them; the caller decides what a Mac that has left that port means to
    /// it. Without one the card is the lowest-numbered port's, as every
    /// other scan presents it.
    func physicalPeer(
        discoveryID: UUID, excludingFingerprint: String,
        port: String? = nil
    ) throws -> RotorFSPhysicalPeer {
        try checkStop()
        let result = try RotorFSPeerDiscovery().scan(
            excludingFingerprint: excludingFingerprint, preferredPort: port)
        guard result.status == .available else {
            throw RotorFSPeerDiscoveryError.bridgeUnavailable
        }
        let peers = result.peers.filter { $0.discoveryID == discoveryID }
        guard let peer = peers.first, peers.count == 1 else {
            throw TLProductError.notFound(
                "No single current DNS-SD peer matches discovery ID " +
                    "\(discoveryID.uuidString.lowercased()).")
        }
        guard peer.isEnabled else {
            throw RotorFSPeerControlClientError.disabledPeer(
                peer.disabledReason ?? "the direct-link mapping is unavailable")
        }
        return peer
    }


    func verifyDescription(
        _ description: RotorFSPeerControlDescription,
        physicalPeer peer: RotorFSPhysicalPeer
    ) throws {
        guard description.discoveryID == peer.discoveryID,
              description.identityFingerprint == peer.identityFingerprint,
              description.controlPort == peer.controlPort,
              description.protocolVersion == peer.protocolVersion else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the authenticated description does not match discovery")
        }
    }


    func verifyDescription(
        _ description: RotorFSPeerControlDescription,
        trustedPeer peer: RotorFSTrustedPeer
    ) throws {
        guard description.identityFingerprint == peer.fingerprint,
              description.controlPort == RotorFSPeerControlConstants.controlPort,
              description.protocolVersion == RotorFSPeerControlConstants.version else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the authenticated description does not match peer trust")
        }
    }


    func resolveTrustedCatalog(
        trustID: UUID
    ) throws -> (TLPeerTrust, RotorFSPeerControlCatalog) {
        var peerTrust = try store.activePeerTrust(id: trustID)
        let wirePeer = RotorFSTrustedPeer(peerTrust)
        let identity = try TLIdentityStore().loadIdentity().secIdentity
        do {
            let client = try RotorFSPeerControlClient(
                trustedPeer: wirePeer, identity: identity,
                stopRequested: stopRequested)
            defer { client.cancel() }
            let description = try client.describe()
            try verifyDescription(description, trustedPeer: wirePeer)
            let catalog = try client.catalog(trustID: trustID)
            RotorFSPeerPortLayouts.shared.record(
                fingerprint: peerTrust.fingerprint.rawValue, catalog: catalog)
            let catalogObservedAt = Date()
            guard let connectedRoute = client.connectedTrustedRoute else {
                throw TLProductError.invalidConfiguration(
                    "the authenticated control route is unavailable")
            }
            let route = authenticatedRouteHint(
                connectedRoute, peerTrust: peerTrust, at: Date())
            peerTrust = try store.recordAuthenticatedPeerContact(
                id: trustID, displayName: description.displayName,
                routeHint: route, hardwareModel: description.hardwareModel)
            peerTrust = try store.recordPeerCatalog(
                id: trustID, catalog: catalog.shares.map(TLPeerCatalogShare.init),
                at: catalogObservedAt)
            return (peerTrust, catalog)
        } catch {
            // A cancelled request does not start the fallback scan.
            try checkStop()
            // A Mac that answered and then refused is not a Mac that could
            // not be reached, and telling the person to check whether it is
            // awake would send them looking for the wrong thing. The first
            // refusal any route produced is kept, and it wins over the
            // unreachable sentence at the end.
            var refusal: Error? = Self.refusal(in: error)
            let candidates = try RotorFSPeerDiscovery().trustedCandidates(
                fingerprint: peerTrust.fingerprint.rawValue)
            for endpoint in candidates {
                if stopRequested() { break }
                do {
                    let client = try RotorFSPeerControlClient(
                        endpoint: endpoint,
                        expectedFingerprint: peerTrust.fingerprint.rawValue,
                        identity: identity, stopRequested: stopRequested)
                    defer { client.cancel() }
                    let description = try client.describe()
                    try verifyDescription(
                        description, trustedPeer: wirePeer)
                    let catalog = try client.catalog(trustID: trustID)
                    RotorFSPeerPortLayouts.shared.record(
                        fingerprint: peerTrust.fingerprint.rawValue,
                        catalog: catalog)
                    let catalogObservedAt = Date()
                    peerTrust = try store.recordAuthenticatedPeerContact(
                        id: trustID, displayName: description.displayName,
                        routeHint: TLPeerRouteHint(
                            host: endpoint.address,
                            controlPort: endpoint.port,
                            directAddress: nil, rdmaDevice: nil,
                            authenticatedAt: Date(),
                            linkClass: endpoint.linkClass),
                        hardwareModel: description.hardwareModel)
                    peerTrust = try store.recordPeerCatalog(
                        id: trustID,
                        catalog: catalog.shares.map(TLPeerCatalogShare.init),
                        at: catalogObservedAt)
                    return (peerTrust, catalog)
                } catch {
                    if refusal == nil { refusal = Self.refusal(in: error) }
                    continue
                }
            }
            // Every route RotorFS knows has been tried: the cable, the
            // stored network hints, and Bonjour on any interface. What a
            // failed connect said diagnoses one route, not the Mac, and
            // quoting it would tell the person about a socket instead of
            // about their other Mac. The unreachable case gets the fact and the
            // two things that change it; a refusal keeps its own words.
            if let refusal { throw refusal }
            throw RotorFSPeerUnreachable(peerName: peerTrust.displayName)
        }
    }

    /// The error, when it is one a Mac that answered produced: a request
    /// the peer rejected, or a response that did not hold up — which is
    /// what a description failing its trust check throws. Everything else
    /// is a route that did not carry, and says nothing about the Mac.
    private static func refusal(in error: Error) -> Error? {
        guard let control = error as? RotorFSPeerControlClientError else {
            return nil
        }
        switch control {
        case .remote, .unexpectedResponse: return control
        case .disabledPeer, .unexpectedEnd: return nil
        }
    }


    func authenticatedRouteHint(
        _ candidate: RotorFSPeerControlTrustedRouteCandidate,
        peerTrust: TLPeerTrust, at date: Date
    ) -> TLPeerRouteHint {
        if let rdmaDevice = candidate.rdmaDevice,
           let direct = peerTrust.routeHints.first(where: {
               $0.controlPort == candidate.port &&
                   $0.directAddress == candidate.host &&
                   $0.rdmaDevice == rdmaDevice
           }) {
            // TLS over a bridge does not prove which physical cable carried
            // it. Only RDMA proof may refresh a direct route's ordering.
            return direct
        }
        if var stored = peerTrust.routeHints.first(where: {
            $0.controlPort == candidate.port && $0.host == candidate.host
        }) {
            // The same rule governs the class: only the network route this
            // contact actually ran over may be renamed by it, and a class
            // must not smuggle a recency refresh past a direct route.
            if stored.rdmaDevice == nil {
                stored.authenticatedAt = date
                stored.linkClass = candidate.linkClass
            }
            return stored
        }
        return TLPeerRouteHint(
            host: candidate.host, controlPort: candidate.port,
            directAddress: nil, rdmaDevice: nil,
            authenticatedAt: date, linkClass: candidate.linkClass)
    }
}

/// No route RotorFS knows reached the trusted Mac: not the cable, not a
/// stored network hint, not Bonjour on any interface. A Mac asleep, off
/// this network, or with RotorFS not running all land here, and none of
/// them is something the person fixes by retrying faster.
struct RotorFSPeerUnreachable: LocalizedError, Equatable {
    let peerName: String

    var message: String {
        "\(peerName) isn't reachable on the cable or the network."
    }

    var recovery: String {
        "Check that \(peerName) is awake and on this network, or plug the two computers together, then connect again."
    }

    var errorDescription: String? { message }
    var recoverySuggestion: String? { recovery }
}
