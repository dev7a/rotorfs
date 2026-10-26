import Foundation

/// The App's peer verbs over the peer catalog service.
struct RotorFSLivePeerCatalogProvider: RotorFSAgentPeerCatalogProviding {
    /// Failures are presented as the operation's command error, discovery
    /// and control errors included.
    private func presenting<Value>(
        step: String, stopRequested: @escaping @Sendable () -> Bool,
        _ body: (RotorFSPeerCatalogService) throws -> Value
    ) throws -> Value {
        do {
            return try body(RotorFSPeerCatalogService(
                store: TLProductStore(), stopRequested: stopRequested))
        } catch {
            throw RotorFSPeerCatalogService.commandError(error, step: step)
        }
    }

    func discover(
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerDiscoveryResult {
        try presenting(step: "peer_discovery", stopRequested: stopRequested) {
            try $0.discover()
        }
    }

    func catalog(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        try presenting(step: "peer_catalog", stopRequested: stopRequested) {
            try $0.catalog(discoveryID: discoveryID)
        }
    }

    func browse(
        trustID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        try presenting(step: "peer_catalog", stopRequested: stopRequested) {
            try $0.browse(trustID: trustID)
        }
    }
}

/// The App's trust verbs over the peer trust service, with the proof
/// client hosted on an Agent thread.
struct RotorFSLivePeerTrustProvider: RotorFSAgentPeerTrustProviding {
    private func service(
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) -> RotorFSPeerTrustService {
        RotorFSPeerTrustService(
            store: TLProductStore(), control: control, lifecycle: lifecycle,
            proofProvider: {
                RotorFSPeerPhysicalProofProcessProvider(
                    system: RotorFSPeerProofHostedSystem.live(
                        stopRequested: stopRequested))
            },
            localName: { TLProductStore.localPeerName() },
            stopRequested: stopRequested)
    }

    private func presenting<Value>(
        step: String, _ body: () throws -> Value
    ) throws -> Value {
        do { return try body() } catch {
            throw RotorFSPeerCatalogService.commandError(error, step: step)
        }
    }

    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustResult {
        try presenting(step: "peer_trust") {
            try service(
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested
            ).trustPeer(discoveryID: discoveryID, expectation: expectation)
        }
    }

    func trustAndConnect(
        discoveryID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        try presenting(step: "peer_trust_connect") {
            try service(
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested
            ).trustAndConnect(discoveryID: discoveryID, shareID: shareID)
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        try presenting(step: "peer_connect_share") {
            try service(
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested
            ).connectShare(trustID: trustID, shareID: shareID)
        }
    }

    func revokePeer(
        trustID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerRevocationResult {
        try presenting(step: "command") {
            try service(
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested
            ).revokePeer(trustID: trustID)
        }
    }
}

/// The Agent's own configuration and identity reads, over `TLProductStore`
/// and `TLIdentityStore`, answered as wire DTOs. The configuration lock is
/// taken per operation, so concurrent operations serialize on it.
struct RotorFSLiveInventoryProvider: RotorFSAgentInventoryProviding {
    func listShares() throws -> [RotorFSShareRecord] {
        let store = TLProductStore()
        let shares = try store.load().shares
        // A sandboxed Agent reaches a folder outside its container only
        // through the security-scoped bookmark the share was created
        // with. A record without one — a share created by path — names a
        // folder this Agent cannot open, so it could only ever fail at
        // start. Retire it rather than carry it; sharing the folder again
        // re-creates the record through the folder dialog, which is what
        // supplies the grant.
        let ungranted = shares.filter { $0.agentBookmark == nil }
        guard !ungranted.isEmpty else {
            return shares.map(RotorFSShareRecord.init)
        }
        // Only a record that really left the configuration may leave the
        // inventory. A retirement that fails — a held runtime lease, a
        // commit that could not be written — leaves the share persisted,
        // and hiding it here would let it reappear unexplained on a later
        // reload. It stays visible, and readiness reports it unreadable.
        var retired: Set<UUID> = []
        for share in ungranted where (try? store.removeShare(id: share.id))
            != nil {
            retired.insert(share.id)
        }
        return shares
            .filter { !retired.contains($0.id) }
            .map(RotorFSShareRecord.init)
    }

    func listConnections() throws -> [RotorFSConnectionRecord] {
        let configuration = try TLProductStore().load()
        let peerTrusts = Dictionary(
            uniqueKeysWithValues: configuration.peerTrusts.map { ($0.id, $0) })
        return try configuration.connections.map {
            try RotorFSConnectionRecord(
                $0, peerTrust: peerTrusts[$0.peerTrustID])
        }
    }

    /// The rows the App polls, and the rows the trust banner is validated
    /// against. One load, because a row's unanswered request is a question
    /// about its transaction: the App is asked only once the epoch's own
    /// proof receipt is durable beside it.
    func listTrustedPeers() throws -> [RotorFSTrustedPeer] {
        let configuration = try TLProductStore().load()
        return configuration.peerTrusts.sorted {
            let order = $0.displayName.localizedCaseInsensitiveCompare(
                $1.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return $0.id.uuidString < $1.id.uuidString
        }.map {
            RotorFSTrustedPeer(
                $0, transactions: configuration.peerTrustTransactions)
        }
    }

    func identityStatus() throws -> RotorFSIdentityStatus {
        RotorFSIdentityStatus(
            TLIdentityStore().readiness(),
            hardwareModel: RotorFSHardwareModel.current())
    }

    func readiness() throws -> RotorFSReadiness {
        let configuration = try TLProductStore().load()
        let profile = TLDirectConnectionProfile.detect()
        let bridgeAddress = profile.address
        let rdmaDevice = profile.rdmaDevice
        let identity = TLIdentityStore().readiness()
        var issues: [String] = []
        if identity.status != .configured {
            issues.append(
                identity.detail ?? "RotorFS identity is not configured")
        }
        for share in configuration.shares {
            // A share the App created is checked where its bookmark now
            // resolves, which is where the hosted launch serves it, and
            // the checks run inside the folder's security scope: a
            // sandboxed Agent cannot even read the attributes of a folder
            // outside its container without holding it.
            struct FolderProbe {
                let readable: Bool
                let writable: Bool
            }
            func probe(_ path: String) -> FolderProbe {
                FolderProbe(
                    readable: FileManager.default.isReadableFile(
                        atPath: path),
                    writable: FileManager.default.isWritableFile(
                        atPath: path))
            }
            let result: FolderProbe
            if let bookmark = share.agentBookmark {
                guard let scoped = RotorFSShareFolderGrant
                    .withResolvedFolder(bookmark, { probe($0.path) }) else {
                    issues.append(
                        "'\(share.name)' is no longer accessible; remove the share and add the folder again")
                    continue
                }
                result = scoped
            } else {
                result = probe(share.path)
            }
            if !result.readable {
                issues.append("'\(share.name)' is not readable")
            }
            if !share.readOnly && !result.writable {
                issues.append("'\(share.name)' is not writable")
            }
        }
        let discoveryAvailable = identity.status == .configured &&
            profile.isReady
        return RotorFSReadiness(
            result: issues.isEmpty ? "pass" : "needs_attention",
            bridgeAddress: bridgeAddress,
            rdmaDevice: rdmaDevice,
            identityStatus: identity.status.rawValue,
            discoveryAvailable: discoveryAvailable,
            issues: issues)
    }

    func setShareDesiredState(
        id: UUID, desiredState: RotorFSShareDesiredState
    ) throws -> RotorFSShareRecord {
        RotorFSShareRecord(try TLProductStore().setShareDesiredState(
            id: id,
            desiredState: desiredState == .running ? .running : .stopped))
    }

    func probeShareStopped(id: UUID) throws {
        let lease = try TLProductStore().acquireShareRuntimeLease(id: id)
        lease.release()
    }

    func createIdentity() throws -> RotorFSIdentityStatus {
        for variable in ["ROTORFS_CONFIG_HOME", "ROTORFS_GROUP_CONTAINER"] {
            if let override = ProcessInfo.processInfo.environment[variable],
               !override.isEmpty {
                throw TLProductError.invalidConfiguration(
                    "\(variable) cannot be used with identity create; " +
                    "the per-user Keychain identity is fenced by the production RotorFS store.")
            }
        }
        let identityStore = TLIdentityStore()
        _ = try identityStore.create()
        return RotorFSIdentityStatus(
            identityStore.readiness(),
            hardwareModel: RotorFSHardwareModel.current())
    }

    func addShare(
        name: String, path: String, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        RotorFSShareRecord(try TLProductStore().addShare(
            name: name, path: path, readOnly: readOnly))
    }

    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        // The store validates the path it is given, so the grant is held
        // across the commit: under the sandbox that validation can only
        // see a folder outside the container while the scope is open. A
        // nil name is resolved by the store under its exclusive mutation,
        // from the folder the grant resolves to, and the proposed ID makes
        // the whole commit replayable there.
        try RotorFSShareFolderGrant.withAdoptedGrant(bookmark) {
            path, refreshed in
            RotorFSShareRecord(try TLProductStore().addShare(
                id: id, name: name, path: path, readOnly: readOnly,
                agentBookmark: refreshed))
        }
    }

    func removeShare(id: UUID) throws {
        try TLProductStore().removeShare(id: id)
    }

    func removeConnection(id: UUID) throws {
        try TLProductStore().removeConnection(id: id)
    }

    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding {
        try TLProductStore().acquireShareLifecycleFence(id: id)
    }

    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding {
        try TLProductStore().acquireShareRuntimeLease(id: id)
    }

    /// A bookmarked share's folder may have moved since its saved path was
    /// written; the change is validated and saved where the bookmark
    /// resolves now.
    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        let store = TLProductStore()
        let mode: TLShareAccess =
            access == .readOnly ? .readOnly : .readWrite
        // The store validates the path it is given, and for read-write it
        // tests writability, so the mutation runs INSIDE the folder's
        // scope. Lifting the path out of the closure and committing after
        // it closes is the same bug as probing without the scope at all.
        func commit(_ currentPath: String?) throws -> RotorFSShareRecord {
            RotorFSShareRecord(try store.setShareAccess(
                id: id, access: mode, currentPath: currentPath))
        }
        guard let bookmark = try store.load().shares.first(where: {
            $0.id == id
        })?.agentBookmark else {
            return try commit(nil)
        }
        guard let updated = try RotorFSShareFolderGrant.withResolvedFolder(
            bookmark, { try commit($0.path) }) else {
            throw TLProductError.invalidPath(
                "The shared folder is no longer accessible. Remove the share and add the folder again.")
        }
        return updated
    }

    func configurationProblem() -> RotorFSConfigurationProblem? {
        try? TLProductStore().configurationProblem()
    }

    func resetUnreadableConfiguration() throws -> [String] {
        try TLProductStore().resetConfiguration(requiringUnreadable: true)
    }
}
