import Foundation

/// The configuration and identity reads, and the two share desired-state
/// operations, the supervisor performs. The Agent performs them in-process,
/// and one method stands for each verb so a test can observe, hold, or
/// fail each one on its own. Every method runs off the supervisor queue
/// under the supervisor's inventory deadline.
protocol RotorFSAgentInventoryProviding: Sendable {
    /// `share list`.
    func listShares() throws -> [RotorFSShareRecord]
    /// `connection list`, with each connection's exact mount looked up.
    func listConnections() throws -> [RotorFSConnectionRecord]
    /// `peer list`, sorted by display name then UUID.
    func listTrustedPeers() throws -> [RotorFSTrustedPeer]
    /// `identity status`.
    func identityStatus() throws -> RotorFSIdentityStatus
    /// `check`; a needs-attention result is a value, not an error.
    func readiness() throws -> RotorFSReadiness
    /// `share set-desired`: persists the durable intent and returns the
    /// saved share.
    func setShareDesiredState(
        id: UUID, desiredState: RotorFSShareDesiredState
    ) throws -> RotorFSShareRecord
    /// `share probe-stopped`: returns when no runtime owner holds the
    /// share's lease, and throws while one does.
    func probeShareStopped(id: UUID) throws
    /// `identity create`.
    func createIdentity() throws -> RotorFSIdentityStatus
    /// `share add` by path, with no folder grant.
    func addShare(
        name: String, path: String, readOnly: Bool
    ) throws -> RotorFSShareRecord
    /// `share add` from the grant the Agent minted in its own open panel
    /// and the App handed back; the Agent resolves it again and keeps it.
    /// A nil `name` names the share after the resolved folder, with a
    /// numeral suffix when that name is taken. `id` is the share the App
    /// asked for: the same ID with the same folder and access returns the
    /// share already saved under it, and with a different folder or access
    /// is refused.
    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) throws -> RotorFSShareRecord
    /// `share remove`: takes the share's runtime lease, so a share the
    /// Agent still hosts is refused.
    func removeShare(id: UUID) throws
    /// `connection remove`: takes the connection's runtime lease and
    /// proves the exact mount absent first.
    func removeConnection(id: UUID) throws
    /// The share access change's durable side (`RotorFSShareAccessStoring`).
    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding
    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding
    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord
    /// Whether the configuration is damaged or from a newer RotorFS, read
    /// from the file itself; nil when it loads, and when the question
    /// could not be answered, which is never a reason to offer a reset.
    func configurationProblem() -> RotorFSConfigurationProblem?
    /// Reset RotorFS…: erases a configuration `configurationProblem()`
    /// finds a problem with, asked again under the configuration lock, and
    /// refuses one that can be read. Answers the broker session
    /// directories the reset swept.
    func resetUnreadableConfiguration() throws -> [String]
}

/// The App's peer discovery, catalog, and browse verbs: the network work
/// the Agent does for the App. Every method runs off the supervisor
/// queue on the Agent's peer-verb queue under its deadline.
protocol RotorFSAgentPeerCatalogProviding: Sendable {
    /// `peer discover`.
    func discover(
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerDiscoveryResult
    /// `peer catalog`: the shares an untrusted physical peer offers.
    func catalog(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare]
    /// `peer browse`: the shares a trusted peer offers; records the
    /// authenticated route hint under the configuration lock afterwards.
    /// `stopRequested` is polled between route attempts.
    func browse(
        trustID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare]
}

#if ROTORFS_SERVICE_TESTING
struct RotorFSUnavailablePeerCatalogProvider: RotorFSAgentPeerCatalogProviding {
    private func unavailable() -> Error {
        RotorFSServiceSupervisorError.unavailable(
            "No peer catalog provider is configured for this test.")
    }

    func discover(
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerDiscoveryResult {
        throw unavailable()
    }
    func catalog(
        discoveryID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        throw unavailable()
    }
    func browse(
        trustID: UUID, stopRequested: @escaping @Sendable () -> Bool
    ) throws -> [RotorFSRemoteShare] {
        throw unavailable()
    }
}
#endif

/// The App's trust transaction, share connection, and trust revocation
/// verbs: the network, durable, and runtime work the Agent does for the
/// App. Each runs off the supervisor queue on the trust-verb queue
/// under its deadline; the runtime side it needs is the supervisor itself.
protocol RotorFSAgentPeerTrustProviding: Sendable {
    /// `peer trust`: mutual trust to `.active` with the peer's catalog
    /// persisted, and no saved connection. `expectation` is what the Trust
    /// sheet showed the person, and the trust is proved over the link the
    /// sheet named — or over the one link the sheet found nothing to
    /// choose between — or refused.
    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustResult
    func trustAndConnect(
        discoveryID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult
    func connectShare(
        trustID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult
    func revokePeer(
        trustID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerRevocationResult
}

#if ROTORFS_SERVICE_TESTING
struct RotorFSUnavailablePeerTrustProvider: RotorFSAgentPeerTrustProviding {
    private func unavailable() -> Error {
        RotorFSServiceSupervisorError.unavailable(
            "No peer trust provider is configured for this test.")
    }

    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustResult {
        throw unavailable()
    }
    func trustAndConnect(
        discoveryID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        throw unavailable()
    }
    func connectShare(
        trustID: UUID, shareID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSTrustAndConnectResult {
        throw unavailable()
    }
    func revokePeer(
        trustID: UUID,
        control: any RotorFSPeerTrustControlling,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool
    ) throws -> RotorFSPeerRevocationResult {
        throw unavailable()
    }
}
#endif

/// The inventory provider as the share access change's durable side.
struct RotorFSProviderShareAccessStore: RotorFSShareAccessStoring {
    let provider: any RotorFSAgentInventoryProviding

    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding {
        try provider.holdShareLifecycleFence(id: id)
    }

    func savedShare(id: UUID) throws -> RotorFSShareRecord? {
        try provider.listShares().first(where: { $0.id == id })
    }

    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding {
        try provider.holdShareRuntimeLease(id: id)
    }

    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        try provider.setShareAccess(id: id, access: access)
    }
}

#if ROTORFS_SERVICE_TESTING
/// Tests inject the provider they exercise; the live provider reads the
/// user's real configuration and Keychain.
struct RotorFSUnavailableInventoryProvider: RotorFSAgentInventoryProviding {
    private func unavailable() -> Error {
        RotorFSServiceSupervisorError.unavailable(
            "No inventory provider is configured for this test.")
    }

    func listShares() throws -> [RotorFSShareRecord] { throw unavailable() }
    func listConnections() throws -> [RotorFSConnectionRecord] {
        throw unavailable()
    }
    func listTrustedPeers() throws -> [RotorFSTrustedPeer] {
        throw unavailable()
    }
    func identityStatus() throws -> RotorFSIdentityStatus { throw unavailable() }
    func readiness() throws -> RotorFSReadiness { throw unavailable() }
    func setShareDesiredState(
        id: UUID, desiredState: RotorFSShareDesiredState
    ) throws -> RotorFSShareRecord {
        throw unavailable()
    }
    func probeShareStopped(id: UUID) throws { throw unavailable() }
    func createIdentity() throws -> RotorFSIdentityStatus { throw unavailable() }
    func addShare(
        name: String, path: String, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        throw unavailable()
    }
    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        throw unavailable()
    }
    func removeShare(id: UUID) throws { throw unavailable() }
    func removeConnection(id: UUID) throws { throw unavailable() }
    func holdShareLifecycleFence(id: UUID) throws -> RotorFSShareLeaseHolding {
        throw unavailable()
    }
    func holdShareRuntimeLease(id: UUID) throws -> RotorFSShareLeaseHolding {
        throw unavailable()
    }
    func setShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        throw unavailable()
    }
    func configurationProblem() -> RotorFSConfigurationProblem? { nil }
    func resetUnreadableConfiguration() throws -> [String] {
        throw unavailable()
    }
}
#endif
