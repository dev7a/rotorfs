import Foundation

/// The wire documents built from product values. The Agent replies to the
/// App with them, so the mapping lives beside the product types.
extension RotorFSIdentityStatus {
    init(_ readiness: TLIdentityReadiness, hardwareModel: String? = nil) {
        self.init(
            status: readiness.status.rawValue,
            fingerprint: readiness.fingerprint?.rawValue,
            detail: readiness.detail,
            hardwareModel: hardwareModel)
    }
}

extension RotorFSShareRecord {
    init(_ share: TLShareDefinition) {
        self.init(
            id: share.id, name: share.name, path: share.path, port: share.port,
            access: share.readOnly ? .readOnly : .readWrite,
            desiredState: share.desiredState == .running
                ? .running : .stopped)
    }
}

extension RotorFSConnectionRecord {
    init(
        _ connection: TLRemoteMountDefinition, peerTrust: TLPeerTrust?
    ) throws {
        let mountedRecord: TLMountRecord?
        switch TLMountSafety.findExactMounts(connectionID: connection.id) {
        case .records(let records):
            mountedRecord = records.first
        case .unavailable(let detail):
            throw TLProductError.system(detail)
        }
        self.init(
            id: connection.id, peerTrustID: connection.peerTrustID,
            remoteShareID: connection.remoteShareID,
            cachedPeerName: connection.cachedPeerName,
            cachedShareName: connection.cachedShareName,
            cachedPort: connection.cachedPort,
            mountPath: mountedRecord?.mountPoint ?? "",
            mounted: mountedRecord != nil,
            cachedAccess: RotorFSWireAccess(connection.cachedAccess),
            catalogObservedAt: connection.catalogObservedAt,
            trustState: peerTrust?.state.rawValue ?? "unavailable",
            runtimeTransport: nil, routeClass: nil,
            runtimeAccess: mountedRecord.map { $0.readOnly ? .readOnly : .readWrite })
    }
}

extension RotorFSPeerRouteHint {
    init(_ route: TLPeerRouteHint) {
        self.init(
            host: route.host, controlPort: route.controlPort,
            directAddress: route.directAddress,
            rdmaDevice: route.rdmaDevice,
            authenticatedAt: route.authenticatedAt,
            linkClass: route.linkClass)
    }
}

extension TLPeerCatalogShare {
    /// The persisted copy of one wire catalog row.
    init(_ share: RotorFSRemoteShare) {
        self.init(
            id: share.id, name: share.name, port: share.port,
            access: share.access, desiredState: share.desiredState,
            available: share.available,
            unavailableReason: share.unavailableReason)
    }
}

extension RotorFSRemoteShare {
    /// One persisted catalog row back on the wire, the inverse of
    /// `TLPeerCatalogShare(_:)` above.
    init(_ share: TLPeerCatalogShare) {
        self.init(
            id: share.id, name: share.name, port: share.port,
            access: share.access, desiredState: share.desiredState,
            available: share.available,
            unavailableReason: share.unavailableReason)
    }
}

extension RotorFSPeerCatalogSnapshot {
    init(_ snapshot: TLPeerCatalogSnapshot) {
        self.init(
            observedAt: snapshot.observedAt,
            shares: snapshot.shares.map(RotorFSRemoteShare.init))
    }
}

extension RotorFSTrustedPeer {
    /// The `status` row: identity, state, route hints, the last described
    /// hardware model, the last served catalog, and the trust request the
    /// epoch is still waiting on. `transactions` are the saved
    /// transactions this epoch's own is looked up in, which is what
    /// decides whether the request is asked yet; a caller that has none
    /// to hand passes none, and the row then reports no request.
    init(
        _ peer: TLPeerTrust, transactions: [TLPeerTrustTransaction] = []
    ) {
        self.init(
            peer, hardwareModel: peer.hardwareModel,
            catalog: peer.lastCatalog.map(RotorFSPeerCatalogSnapshot.init),
            pendingApproval: Self.pendingApproval(
                for: peer, transactions: transactions))
    }

    /// The unanswered request as the App is told about it, which is
    /// deliberately not the mark the store keeps. The responder's epoch is
    /// marked `awaitingLocalApproval` inside the `prepare` write, before
    /// the RDMA proof runs, because the commit gate reads that mark: a
    /// commit that arrives without a single status poll must still be
    /// refused, so the mark cannot wait for anything. There is nothing to
    /// ask a person at that moment, though — until this Mac's own proof
    /// receipt is durable the requester is still proving the physical
    /// link, and a prepare whose proof never started leaves a marked epoch
    /// no requester will ever come back to. A sheet raised for it would
    /// ask about a request the other Mac never received, and answering it
    /// would leave a misleading row standing until the epoch expires. So
    /// the wire row carries the request only from the receipt on — the
    /// same moment the responder announces it and starts the withdrawal
    /// clock — while the store keeps the mark from the prepare. The two
    /// differ on purpose.
    ///
    /// The other half is unconditional: `awaitingRemoteApproval` is this
    /// Mac's own record that it is waiting for the other person, and no
    /// receipt of anyone else's decides whether it says so.
    private static func pendingApproval(
        for peer: TLPeerTrust, transactions: [TLPeerTrustTransaction]
    ) -> RotorFSTrustPendingApproval? {
        switch peer.approval {
        case .awaitingLocalApproval:
            return transactions.contains {
                $0.trustID == peer.id && $0.localPreparationReceipt != nil
            } ? .awaitingLocalApproval : nil
        case .awaitingRemoteApproval:
            return .awaitingRemoteApproval
        case nil:
            return nil
        }
    }

    /// The row a peer-control prepare or resolve response sends to the
    /// remote Mac, and the row the local client dials from: identity,
    /// state, and route hints only. The remote has no use for its own
    /// folder list or for this Mac's unanswered question, and the codec
    /// refuses both on this row.
    static func remoteRow(_ peer: TLPeerTrust) -> RotorFSTrustedPeer {
        RotorFSTrustedPeer(
            peer, hardwareModel: nil, catalog: nil, pendingApproval: nil)
    }

    private init(
        _ peer: TLPeerTrust, hardwareModel: String?,
        catalog: RotorFSPeerCatalogSnapshot?,
        pendingApproval: RotorFSTrustPendingApproval?
    ) {
        let state: RotorFSTrustedPeerState
        switch peer.state {
        case .prepared: state = .prepared
        case .activePendingConfirmation: state = .activePendingConfirmation
        case .active: state = .active
        case .revoking: state = .revoking
        case .revoked: state = .revoked
        }
        self.init(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint.rawValue, state: state,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: peer.revokedAt,
            remoteRevocationAcknowledgedAt:
                peer.remoteRevocationAcknowledgedAt,
            routeHints: peer.routeHints.map(RotorFSPeerRouteHint.init),
            hardwareModel: hardwareModel, catalog: catalog,
            pendingApproval: pendingApproval)
    }
}

extension RotorFSWireAccess {
    init(_ access: TLShareAccess) {
        self = access == .readOnly ? .readOnly : .readWrite
    }
}
