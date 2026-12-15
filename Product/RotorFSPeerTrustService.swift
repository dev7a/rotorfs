import Foundation

enum RotorFSPeerTrustWorkflowAction: Equatable {
    case expire
    case prepareOrResume
    case recoverCommitted
    case recoverResolved
}

/// What one poll of a trust request says about the answer. The responder
/// holds the prepared transaction while its Mac is asked, so a status
/// that still says so is the wait; a status that has stopped saying so is
/// the Trust; a transaction the pinned responder no longer holds before
/// its deadline is the Don't Trust; and its deadline is the end of the
/// question either way.
enum RotorFSPeerTrustApprovalWait: Equatable {
    case approved(RotorFSPeerControlTransactionState)
    case keepWaiting
    case declined
    case timedOut
}

enum RotorFSPeerTrustWorkflowCancellationStage {
    case beforeDurableCommit
    case reconcilingRemoteCommit
    case reconcilingRemoteResolution
    case beforeMountSave
    case beforeCatalogRecord
}

struct RotorFSPeerTrustPreparationWorkflowResult {
    let transaction: TLPeerTrustTransaction
    let remoteState: RotorFSPeerControlTransactionState?
    let action: RotorFSPeerTrustWorkflowAction
    let prepared: RotorFSPeerControlPrepareResult?
}

enum RotorFSPeerTrustWorkflowPolicy {
    /// The local MAC hints sent during preparation describe only the port
    /// this request selected. The peer's advertised MAC remains a routing
    /// hint; the pinned RDMA challenge establishes its physical identity.
    static func requesterLinkLayerAddresses(
        for peer: RotorFSPhysicalPeer,
        bridgeLinkLayerAddresses: [String],
        standaloneInterfaces: [RotorFSThunderboltInterfaceEvidence]
    ) throws -> [String] {
        if peer.address.contains(":") {
            guard let name = peer.bridgeMember,
                  RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                    peer.address, interfaceName: name) != nil,
                  let local = standaloneInterfaces.first(where: {
                      $0.interfaceName == name &&
                          $0.interfaceIndex != 0 &&
                          $0.rdmaDevice == peer.rdmaDevice
                  }),
                  let mac = RotorFSPeerLinkLayerAddress.canonical(
                    local.linkLayerAddress) else {
                throw RotorFSPeerControlClientError.disabledPeer(
                    "the selected standalone Thunderbolt port is no longer available")
            }
            return [mac]
        }
        guard !bridgeLinkLayerAddresses.isEmpty else {
            throw RotorFSPeerControlClientError.disabledPeer(
                "this Mac has no unambiguous Thunderbolt bridge-member identity")
        }
        return bridgeLinkLayerAddresses
    }

    /// The port a trust request asks the scan for. Only a request that
    /// named a port asks for one; the other two take the card the scan
    /// presents of its own accord.
    static func preferredPort(
        for expectation: RotorFSTrustLinkExpectation
    ) -> String? {
        guard case .named(let port) = expectation else { return nil }
        return port
    }

    /// The request expects the link its sheet showed, and the card the
    /// scan presents has to still be that link.
    static func requireExpectedLink(
        _ expectation: RotorFSTrustLinkExpectation,
        on physicalPeer: RotorFSPhysicalPeer
    ) throws {
        switch expectation {
        case .named(let port):
            // The scan prefers the named port, so a card that is not on it
            // is a Mac that has left it: the proof would run over a cable
            // the person was never shown, and the two of them are reading
            // a sheet that says otherwise.
            guard physicalPeer.bridgeMember == port else {
                throw RotorFSPeerCatalogService.requestedPortGone
            }
        case .single:
            // The sheet named no link because there was one, and said so
            // by saying nothing. A second cable since folds into the same
            // card, and pairing over the lower of the two would prove a
            // link neither person has read anything about.
            guard physicalPeer.linkCount == 1 else {
                throw RotorFSPeerCatalogService.secondLinkAppeared
            }
        case .any:
            // No sheet, so no line a proof could contradict: the card the
            // scan presents is the link to pair over.
            break
        }
    }

    static func wireDate(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    static func checkCancellation(
        at stage: RotorFSPeerTrustWorkflowCancellationStage,
        stopRequested: () -> Bool
    ) throws {
        guard stopRequested() else { return }
        switch stage {
        case .reconcilingRemoteCommit, .reconcilingRemoteResolution:
            return
        case .beforeDurableCommit, .beforeMountSave:
            throw TLProductError.system(
                "The trust and connection operation was cancelled.")
        case .beforeCatalogRecord:
            throw TLProductError.system("The trust operation was cancelled.")
        }
    }

    static func isExactTransactionNotFound(_ error: Error) -> Bool {
        guard case .remote(let failure) =
                error as? RotorFSPeerControlClientError else { return false }
        return failure.code ==
            RotorFSPeerControlFailureCode.transactionNotFound &&
            !failure.retryable
    }

    static func reconciled(
        _ local: TLPeerTrustTransaction,
        with remote: RotorFSPeerControlTransactionState
    ) throws -> TLPeerTrustTransaction {
        guard remote.transactionID == local.transactionID,
              remote.trustID == local.trustID,
              remote.expiresAt == local.expiresAt,
              confirmsLocalEvidence(
                local.localPreparationReceipt,
                remote.requesterPreparationReceipt),
              compatible(local.remotePreparationReceipt,
                         remote.responderPreparationReceipt),
              confirmsLocalEvidence(
                local.localActivationCommitment,
                remote.requesterActivationCommitment),
              compatible(local.remoteActivationCommitment,
                         remote.responderActivationCommitment) else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the remote trust status does not match the durable local transaction")
        }
        switch remote.phase {
        case .prepared, .expired:
            guard remote.requesterActivationCommitment == nil,
                  remote.responderActivationCommitment == nil else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "an uncommitted remote trust status contains activation commitments")
            }
        case .committed, .resolved:
            guard let localPreparationReceipt =
                    local.localPreparationReceipt,
                  let localActivationCommitment =
                    local.localActivationCommitment,
                  remote.requesterPreparationReceipt ==
                    localPreparationReceipt,
                  remote.responderPreparationReceipt != nil,
                  remote.requesterActivationCommitment ==
                    localActivationCommitment,
                  remote.responderActivationCommitment != nil else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the committed remote trust status lacks exact local evidence")
            }
        case .revoking, .revoked, .rejected:
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the remote trust status is not an activation transaction")
        }
        var result = local
        result.remotePreparationReceipt =
            result.remotePreparationReceipt ??
                remote.responderPreparationReceipt
        result.remoteActivationCommitment =
            result.remoteActivationCommitment ??
                remote.responderActivationCommitment
        return result
    }

    static func approvalWait(
        _ remote: RotorFSPeerControlTransactionState?,
        expiresAt: Date, at date: Date
    ) -> RotorFSPeerTrustApprovalWait {
        guard let remote else {
            // The pinned responder authenticated and does not hold the
            // transaction: its person answered Don't Trust, or its
            // request was withdrawn. Past the deadline the same silence
            // is the ordinary expiry, which is not an answer.
            return date < expiresAt ? .declined : .timedOut
        }
        guard remote.phase != .expired else { return .timedOut }
        guard remote.phase == .prepared, remote.awaitingApproval else {
            return .approved(remote)
        }
        return date < expiresAt ? .keepWaiting : .timedOut
    }

    static func action(
        for local: TLPeerTrustTransaction,
        remote: RotorFSPeerControlTransactionState?, at date: Date
    ) throws -> RotorFSPeerTrustWorkflowAction {
        guard let remote else {
            guard !local.hasCompleteActivationTranscript else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the remote peer lost a locally committed trust transaction")
            }
            if local.hasActivationCommitment {
                // The pinned peer authenticated and holds no
                // transaction: the committed local record can never
                // converge and is aborted.
                return .expire
            }
            return local.expiresAt <= date ? .expire : .prepareOrResume
        }
        switch remote.phase {
        case .prepared:
            guard !local.hasCompleteActivationTranscript else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the remote peer lost a locally committed trust transaction")
            }
            if local.expiresAt <= date, local.hasActivationCommitment {
                // The peer still holds the live transaction (its clock
                // has not reached expiry); a committed local record is
                // never aborted while the peer can still converge it.
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the peer still holds the live trust transaction; retry after it expires on the peer")
            }
            return local.expiresAt <= date ? .expire : .prepareOrResume
        case .expired:
            guard !local.hasCompleteActivationTranscript else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the remote peer expired a locally committed trust transaction")
            }
            return .expire
        case .committed:
            return .recoverCommitted
        case .resolved:
            return .recoverResolved
        case .revoking, .revoked, .rejected:
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the remote trust status cannot resume activation")
        }
    }

    /// Validates a prepare response. The responder answers with its
    /// durable peer record, which by the wire convention describes the
    /// REQUESTER as the responder stored it; a response that does not
    /// echo the exact local identity, epoch, and challenge is rejected.
    static func preparationResponseMatches(
        candidate: TLPeerTrustTransaction,
        reference: RotorFSPeerControlTransactionReference,
        proofTransactionID: UUID,
        proofChallenge: String,
        peer: RotorFSTrustedPeer
    ) -> Bool {
        proofTransactionID == reference.transactionID &&
            proofChallenge == candidate.physicalProofChallenge &&
            peer.id == reference.trustID &&
            peer.fingerprint == candidate.localFingerprint.rawValue &&
            peer.displayName == candidate.localName
    }

    static func statusBeforePrepare(
        _ local: TLPeerTrustTransaction, at date: Date,
        status: () throws -> RotorFSPeerControlTransactionState?,
        beforePrepare: () throws -> Void,
        prepare: (TLPeerTrustTransaction) throws
            -> RotorFSPeerControlPrepareResult
    ) throws -> RotorFSPeerTrustPreparationWorkflowResult {
        var transaction = local
        var remoteState = try status()
        if let remoteState {
            transaction = try reconciled(transaction, with: remoteState)
        }
        let action = try action(
            for: transaction, remote: remoteState, at: date)
        var prepared: RotorFSPeerControlPrepareResult?
        if action == .prepareOrResume {
            try beforePrepare()
            if transaction.localPreparationReceipt == nil ||
                    remoteState?.responderPreparationReceipt == nil {
                let response = try prepare(transaction)
                transaction = try reconciled(
                    transaction, with: response.transaction)
                remoteState = response.transaction
                prepared = response
            }
        }
        return RotorFSPeerTrustPreparationWorkflowResult(
            transaction: transaction, remoteState: remoteState,
            action: action, prepared: prepared)
    }

    static func requesterPreparationReceipt(
        for transaction: TLPeerTrustTransaction,
        prepared: RotorFSPeerControlPrepareResult?,
        beforeProof: () throws -> Void,
        prove: (RotorFSPeerPhysicalProofDescriptor) throws
            -> RotorFSPeerPhysicalProofReceipt
    ) throws -> RotorFSPeerPhysicalProofReceipt {
        var observed: RotorFSPeerPhysicalProofReceipt?
        if let prepared {
            guard prepared.physicalProof.transactionID ==
                    transaction.transactionID,
                  prepared.physicalProof.challenge ==
                    transaction.physicalProofChallenge else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the proof descriptor does not match the durable transaction")
            }
            try beforeProof()
            let receipt = try prove(prepared.physicalProof)
            guard receipt.transactionID == transaction.transactionID,
                  receipt.trustID == transaction.trustID,
                  receipt.peerCertificateFingerprint ==
                    transaction.peerFingerprint.rawValue else {
                throw RotorFSPeerPhysicalProofError.invalidReceipt(
                    "the result from this Mac didn’t match this pairing")
            }
            observed = receipt
        }
        if let receiptID = transaction.localPreparationReceipt {
            return RotorFSPeerPhysicalProofReceipt(
                transactionID: transaction.transactionID,
                trustID: transaction.trustID,
                peerCertificateFingerprint:
                    transaction.peerFingerprint.rawValue,
                receiptID: receiptID)
        }
        guard let observed else {
            throw RotorFSPeerPhysicalProofError.providerUnavailable
        }
        return observed
    }

    static func canResume(
        _ saved: TLPeerTrustTransaction,
        localFingerprint: TLSPKIFingerprint, localName: String,
        peerFingerprint: TLSPKIFingerprint, peerName: String,
        physicalAddress: String, peerLinkLayerAddress: String,
        bridgeMember: String, rdmaDevice: String
    ) -> Bool {
        guard saved.localFingerprint == localFingerprint,
              saved.peerFingerprint == peerFingerprint,
              saved.peerRDMACertificateFingerprint == peerFingerprint else {
            return false
        }
        return saved.hasCompleteActivationTranscript ||
            (saved.localName == localName &&
             saved.peerName == peerName &&
             saved.physicalAddress == physicalAddress &&
             saved.peerLinkLayerAddress == peerLinkLayerAddress &&
             saved.bridgeMember == bridgeMember &&
             saved.rdmaDevice == rdmaDevice)
    }

    private static func compatible(_ local: UUID?, _ remote: UUID?) -> Bool {
        local == nil || remote == nil || local == remote
    }

    private static func confirmsLocalEvidence(
        _ local: UUID?, _ remote: UUID?
    ) -> Bool {
        remote == nil || local == remote
    }
}

/// The trust transaction, the share connection, and the trust revocation
/// behind the App's Thunderbolt connect and Remove Trust flows, which the
/// Agent runs for the App's XPC verbs. The runtime side (`control`,
/// `lifecycle`) is the Agent's supervisor itself.
/// The share connection was cancelled between its save and its start; it
/// stays saved and unstarted, and this is never presented as a mount
/// failure.
struct RotorFSPeerTrustConnectionCancelled: LocalizedError {
    var errorDescription: String? {
        "The saved connection was not started because the request was cancelled."
    }
}

/// The other Mac answered the request with Don't Trust. It removed its
/// half of the transaction, so the wait ends the moment the requester's
/// next poll finds it gone.
struct RotorFSPeerTrustDeclined: LocalizedError, Equatable {
    let peerName: String

    var message: String { "\(peerName) did not pair with this Mac." }
    var recovery: String {
        "Ask the person at \(peerName) and try again."
    }

    var errorDescription: String? { message }
    var recoverySuggestion: String? { recovery }
}

/// Nobody answered the request before the transaction's own five-minute
/// lifetime ran out. Both halves expire by themselves; the trust is
/// simply not established.
struct RotorFSPeerTrustApprovalTimedOut: LocalizedError, Equatable {
    let peerName: String

    var message: String { "\(peerName) did not confirm in time." }
    var recovery: String {
        "Ask the person at \(peerName) and try again."
    }

    var errorDescription: String? { message }
    var recoverySuggestion: String? { recovery }
}

/// The control connection a trust transaction speaks over, renewed before
/// it runs out.
///
/// A responder serves at most
/// `RotorFSPeerControlConstants.maximumRequestsPerSession` requests on one
/// accepted TLS session and then ends it, and this transaction is mostly
/// polling: the wait for the person at the other Mac is a poll a second
/// for as long as five minutes, and the wait for the responder's proof
/// receipt is a poll every fifty milliseconds. A transaction that held one
/// connection would spend its whole budget waiting and then write the
/// commit that follows the answer into a session the responder has already
/// closed — an uncertain mutation whose recovery reads a remote
/// transaction still prepared and gives up on a trust the person just
/// granted.
///
/// So the requests are counted, and a fresh connection is opened before
/// the budget runs out, and again whenever the transport reports the
/// connection gone. Every connection is pinned exactly as the first was —
/// the same peer certificate over the same physical route — so a rotation
/// changes nothing about who is being spoken to. A read is repeated on the
/// fresh connection, because asking a second time costs nothing; a
/// mutation is never replayed here, because only its caller knows what a
/// half-sent commit means, and that caller's own reconciliation then runs
/// on a live connection.
///
/// A transaction is one workflow on one thread — the verb's — so the
/// counting needs no lock of its own, and only one connection of this
/// transaction is ever open, apart from the moment a replacement is dialled
/// before the connection it replaces is cancelled.
final class RotorFSPeerTrustTransactionClient {
    /// The requests one connection carries before it is renewed. Under the
    /// responder's per-session limit by enough that the renewal is never a
    /// race against it: the workflow keeps polling while the replacement
    /// is dialled, and a read repeated across a rotation spends its frame
    /// on the new connection.
    static let requestsPerConnection =
        RotorFSPeerControlConstants.maximumRequestsPerSession - 16

    private let connect: () throws -> RotorFSPeerControlClient
    private var current: RotorFSPeerControlClient
    private var spent = 0
    private var connectionGone = false
    /// How many connections this transaction has opened, the first
    /// included. Runtime only, and read by the tests that prove a wait
    /// longer than one session renews the connection under it.
    private(set) var connections = 1

    init(connect: @escaping () throws -> RotorFSPeerControlClient) throws {
        self.connect = connect
        current = try connect()
    }

    deinit { current.cancel() }

    func cancel() { current.cancel() }

    func describe() throws -> RotorFSPeerControlDescription {
        try repeatable { try $0.describe() }
    }

    func catalog(trustID: UUID? = nil) throws -> RotorFSPeerControlCatalog {
        try repeatable { try $0.catalog(trustID: trustID) }
    }

    func status(
        _ value: RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlTransactionState {
        try repeatable { try $0.status(value) }
    }

    func prepare(
        _ value: RotorFSPeerControlPrepareRequest
    ) throws -> RotorFSPeerControlPrepareResult {
        try send { try $0.prepare(value) }
    }

    func commit(
        _ value: RotorFSPeerControlCommitRequest
    ) throws -> RotorFSPeerControlTransactionState {
        try send { try $0.commit(value) }
    }

    func resolve(
        _ value: RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlResolution {
        try send { try $0.resolve(value) }
    }

    /// Whether a fresh connection is the only thing that answers this
    /// failure. A transport that ended, in either of the two shapes the
    /// pinned TLS client reports it, says nothing about what the responder
    /// durably did with the request, so a mutation that saw it is
    /// uncertain and a read that saw it is simply unanswered.
    static func isConnectionGone(_ error: Error) -> Bool {
        if let tls = error as? TLPinnedTLSError {
            switch tls {
            case .connection, .transport: return true
            case .configuration, .localNetworkDenied: return false
            }
        }
        guard let control = error as? RotorFSPeerControlClientError else {
            return false
        }
        return control == .unexpectedEnd
    }

    /// A read: repeated once on a fresh connection when the one it was
    /// asked over turned out to be gone.
    private func repeatable<Value>(
        _ request: (RotorFSPeerControlClient) throws -> Value
    ) throws -> Value {
        do { return try send(request) } catch {
            guard connectionGone else { throw error }
            return try send(request)
        }
    }

    private func send<Value>(
        _ request: (RotorFSPeerControlClient) throws -> Value
    ) throws -> Value {
        if connectionGone || spent >= Self.requestsPerConnection {
            let replacement = try connect()
            current.cancel()
            current = replacement
            spent = 0
            connectionGone = false
            connections += 1
        }
        spent += 1
        do { return try request(current) } catch {
            if Self.isConnectionGone(error) { connectionGone = true }
            throw error
        }
    }
}

struct RotorFSPeerTrustService {
    /// How often the requester asks whether the other Mac has answered.
    /// A person is answering a sheet, so the wait is paced for a person,
    /// who takes seconds rather than tenths of one: often enough for the
    /// sheets on both Macs to close together and for the responder's
    /// withdrawal clock to keep being restarted, rare enough that a
    /// five-minute wait is a few hundred small requests.
    static let approvalPollInterval: TimeInterval = 1

    let store: TLProductStore
    let control: any RotorFSPeerTrustControlling
    let lifecycle: RotorFSPeerControlRuntimeLifecycle
    /// Built only when a trust transaction reaches its physical proof, so a
    /// share connection or a revocation never needs the proof helper.
    let proofProvider: @Sendable () throws -> any RotorFSPeerPhysicalProofProviding
    let localName: @Sendable () -> String
    /// Polled at every workflow checkpoint; the cancellation stages that
    /// must reconcile a remote commit before stopping stay non-throwing.
    let stopRequested: @Sendable () -> Bool

    private var catalog: RotorFSPeerCatalogService {
        RotorFSPeerCatalogService(store: store, stopRequested: stopRequested)
    }

    /// The `trustAndConnect` verb: the physical mutual-trust transaction,
    /// then the saved connection and its start.
    func trustAndConnect(
        discoveryID: UUID, shareID: UUID
    ) throws -> RotorFSTrustAndConnectResult {
        let established = try establishTrust(
            discoveryID: discoveryID, expectation: .any)
        defer { established.client.cancel() }
        let client = established.client
        let description = established.description
        var peerTrust = established.peerTrust
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeMountSave,
            stopRequested: stopRequested)
        let catalog = try client.catalog(trustID: peerTrust.id)
        let catalogObservedAt = Date()
        peerTrust = try store.recordPeerCatalog(
            id: peerTrust.id,
            catalog: catalog.shares.map(TLPeerCatalogShare.init),
            at: catalogObservedAt)
        guard let remoteShare = catalog.shares.first(where: { $0.id == shareID })
        else { throw TLProductError.notFound(shareID.uuidString.lowercased()) }
        guard remoteShare.available else {
            throw TLProductError.invalidConfiguration(
                remoteShare.unavailableReason ??
                    "the selected remote share is unavailable")
        }
        let access: TLShareAccess = remoteShare.access == .readOnly
            ? .readOnly : .readWrite
        // The preflight holds an existing connection's runtime lease until
        // the record is saved, and no longer: the session the start below
        // launches takes that same lease, and finding it held ends that
        // session busy.
        let connection = try {
            let preflight = try store.prepareRemoteMount(
                peerTrustID: peerTrust.id, remoteShareID: remoteShare.id,
                cachedPeerName: description.displayName,
                cachedShareName: remoteShare.name)
            return try store.saveRemoteMount(
                preflight, cachedPeerName: description.displayName,
                cachedShareName: remoteShare.name,
                cachedPort: remoteShare.port, cachedAccess: access,
                catalogObservedAt: catalog.observedAt,
                beforeCommit: {
                    try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                        at: .beforeMountSave,
                        stopRequested: stopRequested)
                })
        }()
        let service = control
        let outcome: RotorFSTrustAndConnectOutcome
        let mountError: RotorFSCommandError?
        do {
            let reloaded = try service.reloadConnection(id: connection.id)
            guard reloaded.success else {
                throw TLProductError.system(
                    reloaded.message ??
                        "The saved connection did not reload into the service.")
            }
            // The reload took the supervisor queue; a cancellation that
            // arrived meanwhile leaves the saved connection unstarted.
            if stopRequested() { throw RotorFSPeerTrustConnectionCancelled() }
            let started = try service.startConnection(id: connection.id)
            guard started.success else {
                throw TLProductError.system(
                    started.message ?? "The saved connection did not start.")
            }
            outcome = .trustActiveMountStarted
            mountError = nil
        } catch let cancelled as RotorFSPeerTrustConnectionCancelled {
            throw cancelled
        } catch {
            outcome = .trustActiveMountFailed
            mountError = RotorFSCommandError(
                code: "trust_active_mount_failed", step: "peer_trust_connect",
                message: error.localizedDescription,
                recovery: "Keep the saved trust and retry this connection from RotorFS.")
        }
        let result = RotorFSTrustAndConnectResult(
            peer: RotorFSTrustedPeer(peerTrust), share: remoteShare,
            connection: try RotorFSConnectionRecord(
                connection, peerTrust: peerTrust),
            transaction: established.transaction.map {
                Self.resolvedTransactionState($0, trustID: peerTrust.id)
            },
            outcome: outcome, mountError: mountError)
        return result
    }


    /// One poll of the transaction, over the connection the transaction
    /// holds. A connection spent or gone is the client's own business: it
    /// renews it and asks again, so a poll never answers with the state of
    /// a transport.
    private func peerTrustStatus(
        client: RotorFSPeerTrustTransactionClient,
        reference: RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlTransactionState? {
        try statusIfPresent { try client.status(reference) }
    }


    private func awaitPeerTrustPreparationStatus(
        client: RotorFSPeerTrustTransactionClient,
        reference: RotorFSPeerControlTransactionReference,
        transaction: TLPeerTrustTransaction
    ) throws -> RotorFSPeerControlTransactionState {
        let deadline = min(
            transaction.expiresAt, Date().addingTimeInterval(5))
        while true {
            guard let status = try peerTrustStatus(
                client: client, reference: reference) else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the prepared trust transaction disappeared")
            }
            if status.phase != .prepared ||
                status.responderPreparationReceipt != nil {
                return status
            }
            try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                at: .beforeDurableCommit,
                stopRequested: stopRequested)
            guard Date() < deadline else {
                throw RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                    "the other Mac didn’t save its result in time")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }


    /// The wait for the other Mac's answer. The responder holds the
    /// prepared transaction until the person there presses Trust, so this
    /// polls its status until it stops saying so, until the answer is No
    /// — the transaction is gone before its deadline — or until the
    /// transaction's own five-minute lifetime ends the question. Nothing
    /// durable is written here: a Cancel, a decline, and a timeout all
    /// leave a prepared epoch with no activation commitment.
    func awaitPeerTrustApproval(
        client: RotorFSPeerTrustTransactionClient,
        reference: RotorFSPeerControlTransactionReference,
        transaction: TLPeerTrustTransaction
    ) throws -> RotorFSPeerControlTransactionState {
        do {
            while true {
                let observed = try peerTrustStatus(
                    client: client, reference: reference)
                switch RotorFSPeerTrustWorkflowPolicy.approvalWait(
                    observed, expiresAt: transaction.expiresAt, at: Date()) {
                case .approved(let status):
                    return status
                case .declined:
                    // The local half goes with the answer; left behind by a
                    // failed removal it carries no activation commitment and
                    // the ordinary expiry sweeps it.
                    _ = try? store.abortPendingPeerTrustActivation(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID)
                    throw RotorFSPeerTrustDeclined(
                        peerName: transaction.peerName)
                case .timedOut:
                    // The lifetime the prepare agreed on ran out with the
                    // question unanswered. Both halves expire on their own
                    // deadline; this one goes now so a Retry starts clean.
                    _ = try? store.expirePeerTrustTransaction(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID,
                        at: max(Date(), transaction.expiresAt))
                    throw RotorFSPeerTrustApprovalTimedOut(
                        peerName: transaction.peerName)
                case .keepWaiting:
                    if stopRequested() {
                        // Cancel stops this Mac waiting; it does not throw the
                        // transaction away. The responder holds its copy for
                        // the withdrawal interval after the receipt, and a
                        // retry inside that window would mint fresh IDs while
                        // the old ones still stood: the two prepares arbitrate
                        // by transaction ID, so an older ID that wins is
                        // answered with the responder's own transaction, the
                        // response no longer matches the request, and the
                        // retry fails for a reason nobody can see. So the
                        // prepared transaction stays — it carries no
                        // activation commitment, so the ordinary five-minute
                        // expiry still sweeps it — and only this Mac's own
                        // "waiting for them" mark goes, which is what makes
                        // the card read Trust incomplete with Connect… again.
                        // A retry then resumes this same transaction, proof
                        // receipts and all, through the resume path. The
                        // responder meanwhile withdraws the request nobody is
                        // polling, and a retry after that finds the
                        // transaction gone and starts the attempt afresh.
                        _ = try? store.clearPeerTrustAwaitingRemoteApproval(
                            id: reference.trustID)
                        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                            at: .beforeDurableCommit, stopRequested: { true })
                    }
                    Thread.sleep(forTimeInterval: Self.approvalPollInterval)
                }
            }
        } catch {
            // A Cancel does not always land between two polls. The poll
            // itself can be the thing that fails — the connection the
            // transaction holds ended and its replacement has not been
            // dialled, or the other Mac is briefly unreachable — and the
            // error leaves this wait without ever reaching the branch
            // above, with this Mac's "waiting for them" mark still on the
            // epoch. The card would then read Waiting for that Mac, with
            // Retry disabled, until the transaction's five-minute expiry
            // swept it, for a wait nobody is keeping any more. So a wait
            // that ends in an error ends the mark with it: on the Cancel
            // that asked for it, and on any other error, since a wait
            // that threw is not a wait, and the trust it was waiting for
            // is not active. The epoch and its transaction stay — they
            // carry no activation commitment, so the ordinary expiry
            // sweeps them, and a retry resumes the same reference — and
            // only this Mac's own mark goes: `awaitingLocalApproval` is
            // the commit gate on the Mac being asked and is never this
            // one's to clear, which the store mutation itself enforces.
            if stopRequested() ||
                (try? store.peerTrust(id: reference.trustID))?.state !=
                    .active {
                _ = try? store.clearPeerTrustAwaitingRemoteApproval(
                    id: reference.trustID)
            }
            throw error
        }
    }


    /// A status of a transaction the pinned responder no longer holds is
    /// an answer — the request is gone — rather than a failure. Every
    /// other error belongs to the caller.
    private func statusIfPresent(
        _ status: () throws -> RotorFSPeerControlTransactionState
    ) throws -> RotorFSPeerControlTransactionState? {
        do {
            return try status()
        } catch {
            guard RotorFSPeerTrustWorkflowPolicy
                    .isExactTransactionNotFound(error) else { throw error }
            return nil
        }
    }


    private func withExactPeerControlClient<Value>(
        peerTrust: TLPeerTrust, identity: SecIdentity,
        _ operation: (RotorFSPeerControlClient) throws -> Value
    ) throws -> Value {
        // Recovery after an uncertain mutation reconciles the remote
        // durable outcome whatever the caller wants now, like the
        // reconciling checkpoints, so this client never stops early. It is
        // its own connection rather than the transaction's for that
        // reason: the transaction's renews itself under the workflow's
        // stop request, and a Cancel pressed while the commit's outcome is
        // unknown must not be what decides it.
        let recoveryClient = try RotorFSPeerControlClient(
            trustedPeer: RotorFSTrustedPeer(peerTrust),
            identity: identity, requireActive: false)
        defer { recoveryClient.cancel() }
        return try operation(recoveryClient)
    }


    /// A mutation whose connection ended before its answer arrived: the
    /// responder may or may not have written it, so the caller reconciles
    /// what is durable there rather than replaying it.
    private func isUncertainPeerControlMutation(_ error: Error) -> Bool {
        RotorFSPeerTrustTransactionClient.isConnectionGone(error)
    }


    /// The `connectShare` verb: a share of an already trusted peer.
    func connectShare(
        trustID: UUID, shareID: UUID
    ) throws -> RotorFSTrustAndConnectResult {
        // A cancelled request does no durable or runtime work; the same
        // checkpoints the trust transaction uses guard the mount save and
        // the connection start below.
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeDurableCommit, stopRequested: stopRequested)
        let (peerTrust, catalog) = try catalog.resolveTrustedCatalog(trustID: trustID)
        guard peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "Only an active peer trust can create a saved connection.")
        }
        let service = control
        let reconciled = try service.reconcilePeerTrust(
            trustID: peerTrust.id)
        guard reconciled.success else {
            throw TLProductError.system(
                reconciled.message ??
                    "Peer trust runtime reconciliation failed.")
        }
        guard let remoteShare = catalog.shares.first(where: {
            $0.id == shareID
        }) else {
            throw TLProductError.notFound(shareID.uuidString.lowercased())
        }
        guard remoteShare.available else {
            throw TLProductError.invalidConfiguration(
                remoteShare.unavailableReason ??
                    "the selected remote share is unavailable")
        }

        let access: TLShareAccess = remoteShare.access == .readOnly
            ? .readOnly : .readWrite
        // The preflight holds the connection's runtime lease until the
        // record is saved, and no longer: the session the start below
        // launches takes that same lease.
        let connection = try {
            let preflight = try store.prepareRemoteMount(
                peerTrustID: peerTrust.id, remoteShareID: remoteShare.id,
                cachedPeerName: peerTrust.displayName,
                cachedShareName: remoteShare.name)
            return try store.saveRemoteMount(
                preflight, cachedPeerName: peerTrust.displayName,
                cachedShareName: remoteShare.name,
                cachedPort: remoteShare.port, cachedAccess: access,
                catalogObservedAt: catalog.observedAt, beforeCommit: {
                    try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                        at: .beforeMountSave, stopRequested: stopRequested)
                })
        }()

        let outcome: RotorFSTrustAndConnectOutcome
        let mountError: RotorFSCommandError?
        // A cancellation here leaves the saved connection unstarted; it is
        // not a mount failure.
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeMountSave, stopRequested: stopRequested)
        do {
            let reloaded = try service.reloadConnection(id: connection.id)
            guard reloaded.success else {
                throw TLProductError.system(
                    reloaded.message ??
                        "The saved connection did not reload into the service.")
            }
            // The reload took the supervisor queue; a cancellation that
            // arrived meanwhile leaves the saved connection unstarted.
            if stopRequested() { throw RotorFSPeerTrustConnectionCancelled() }
            let started = try service.startConnection(id: connection.id)
            guard started.success else {
                throw TLProductError.system(
                    started.message ?? "The saved connection did not start.")
            }
            outcome = .trustActiveMountStarted
            mountError = nil
        } catch let cancelled as RotorFSPeerTrustConnectionCancelled {
            throw cancelled
        } catch {
            outcome = .trustActiveMountFailed
            mountError = RotorFSCommandError(
                code: "trust_active_mount_failed", step: "peer_connect_share",
                message: error.localizedDescription,
                recovery:
                    "Keep the peer trust and saved connection, then retry from RotorFS.")
        }

        let configuration = try store.load()
        let transaction = configuration.peerTrustTransactions.first {
            $0.trustID == peerTrust.id && $0.expiresAt > Date()
        }
        let result = RotorFSTrustAndConnectResult(
            peer: RotorFSTrustedPeer(peerTrust), share: remoteShare,
            connection: try RotorFSConnectionRecord(
                connection, peerTrust: peerTrust),
            transaction: transaction.map {
                RotorFSPeerControlTransactionState(
                    transactionID: $0.transactionID,
                    trustID: peerTrust.id, phase: .resolved,
                    requesterPreparationReceipt: $0.localPreparationReceipt,
                    responderPreparationReceipt: $0.remotePreparationReceipt,
                    requesterActivationCommitment: $0.localActivationCommitment,
                    responderActivationCommitment: $0.remoteActivationCommitment,
                    updatedAt: peerTrust.activatedAt ?? catalog.observedAt,
                    expiresAt: $0.expiresAt, detail: nil)
            },
            outcome: outcome, mountError: mountError)
        return result
    }


    /// The `trustPeer` verb: the physical mutual-trust transaction and the
    /// peer's catalog, persisted on the trust row; no saved connection. The
    /// pairing sheet's Trust button. A stop that lands once the epoch is
    /// active ends the verb here, before the catalog round trip and its
    /// durable record; the trust stays active on both Macs.
    ///
    /// `expectation` is what the sheet showed the person, and the trust
    /// runs over the link that sheet named — or over the one link it found
    /// nothing to choose between — or not at all. A caller with no sheet
    /// expects nothing and takes the lowest port, with no line to keep
    /// honest.
    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation
    ) throws -> RotorFSTrustResult {
        let established = try establishTrust(
            discoveryID: discoveryID, expectation: expectation)
        defer { established.client.cancel() }
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeCatalogRecord,
            stopRequested: stopRequested)
        let catalog = try established.client.catalog(
            trustID: established.peerTrust.id)
        let catalogObservedAt = Date()
        let peerTrust = try store.recordPeerCatalog(
            id: established.peerTrust.id,
            catalog: catalog.shares.map(TLPeerCatalogShare.init),
            at: catalogObservedAt)
        return RotorFSTrustResult(
            peer: RotorFSTrustedPeer(peerTrust),
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: catalog.observedAt, shares: catalog.shares),
            transaction: established.transaction.map {
                Self.resolvedTransactionState($0, trustID: peerTrust.id)
            })
    }


    /// The head every trust verb shares: an active mutual trust epoch with
    /// the authenticated control client still open to the peer.
    private struct EstablishedTrust {
        let peerTrust: TLPeerTrust
        let description: RotorFSPeerControlDescription
        let client: RotorFSPeerTrustTransactionClient
        /// The transaction a verb result reports; nil once an already
        /// active epoch's transcript has expired.
        let transaction: TLPeerTrustTransaction?
    }


    /// The physical mutual-trust transaction: discovery lookup, prepare,
    /// RDMA proof, commit, resolve, then the authenticated contact record
    /// and the runtime reconciliation. Returns with the trust `.active` on
    /// both Macs and the control client handed to the caller, who cancels
    /// it; a thrown error cancels it here.
    private func establishTrust(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation
    ) throws -> EstablishedTrust {
        let identity = try TLIdentityStore().loadIdentity()
        let physicalPeer = try catalog.physicalPeer(
            discoveryID: discoveryID,
            excludingFingerprint: identity.peerIdentity.fingerprint.rawValue,
            port: RotorFSPeerTrustWorkflowPolicy.preferredPort(
                for: expectation))
        // Refusing here — before the control client, the proof, and the
        // first durable write — leaves the next sheet to name the link the
        // pairing would take.
        try RotorFSPeerTrustWorkflowPolicy.requireExpectedLink(
            expectation, on: physicalPeer)
        guard let bridgeMember = physicalPeer.bridgeMember,
              let rdmaDevice = physicalPeer.rdmaDevice,
              let peerLinkLayerAddress = physicalPeer.linkLayerAddress else {
            throw RotorFSPeerControlClientError.disabledPeer(
                "the physical Thunderbolt port, peer route, or RDMA device is unavailable")
        }
        let standalone = physicalPeer.address.contains(":")
        let bridgeAddresses = standalone ? [] : try
            RotorFSPeerControlNetworkInventory.eligibleInterfaces().first {
                $0.interfaceName == RotorFSPeerControlConstants.bridgeInterface
            }?.linkLayerAddresses ?? []
        let requesterBridgeMemberLinkLayerAddresses = try
            RotorFSPeerTrustWorkflowPolicy.requesterLinkLayerAddresses(
                for: physicalPeer, bridgeLinkLayerAddresses: bridgeAddresses,
                standaloneInterfaces: standalone
                    ? RotorFSThunderboltInterfaces.live() : [])
        func revalidateStandalonePort() throws {
            guard standalone else { return }
            let current = try RotorFSPeerTrustWorkflowPolicy
                .requesterLinkLayerAddresses(
                    for: physicalPeer, bridgeLinkLayerAddresses: [],
                    standaloneInterfaces: RotorFSThunderboltInterfaces.live())
            guard current == requesterBridgeMemberLinkLayerAddresses else {
                throw RotorFSPeerControlClientError.disabledPeer(
                    "the local Thunderbolt port changed during the trust request")
            }
        }
        // A volume left over from the revoked epoch makes the RDMA peer
        // proof fail inside the helper, whose own words name no volume.
        // Refuse here — before the control client, before the
        // proof, and before the first durable write, so the attempt also
        // leaves no prepared epoch behind. The refusal is the proof's, so
        // it applies only where a new epoch is about to be prepared and
        // proved: the head below reuses an active epoch for this Mac
        // without running one, and that Trust is allowed through even
        // while an older revoked epoch's volume is still mounted. The
        // question is put to the live mount table rather than to the saved
        // record, so the trust succeeds the moment the user ejects,
        // without waiting for the revocation maintenance pass that forgets
        // the row.
        let peerFingerprint = try TLSPKIFingerprint(
            physicalPeer.identityFingerprint)
        try TLPeerTrustVolumeFence.requirePreviousVolumeEjected(
            in: store.load(), peerFingerprint: peerFingerprint,
            mounts: { TLMountSafety.findExactMounts(connectionID: $0) })
        // Every connection this transaction opens is this one: the same
        // physical peer, pinned to the same certificate, stopping on the
        // same request. The transaction outlives any one of them.
        let secIdentity = identity.secIdentity
        let stop = stopRequested
        let client = try RotorFSPeerTrustTransactionClient {
            try RotorFSPeerControlClient(
                peer: physicalPeer, identity: secIdentity,
                stopRequested: stop)
        }
        var clientHandedOff = false
        defer { if !clientHandedOff { client.cancel() } }
        let description = try client.describe()
        try catalog.verifyDescription(description, physicalPeer: physicalPeer)

        let now = RotorFSPeerTrustWorkflowPolicy.wireDate(Date())
        let expiresAt = now.addingTimeInterval(
            RotorFSPeerControlConstants.maximumTransactionLifetime)
        // The durable store lowercases hosts, and configuration
        // validation requires the stored value to already match; a
        // case-preserving mDNS target must normalize before saving.
        let storedHost = (physicalPeer.hostName.hasSuffix(".")
            ? String(physicalPeer.hostName.dropLast())
            : physicalPeer.hostName).lowercased()
        let route = TLPeerRouteHint(
            host: storedHost,
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: physicalPeer.address,
            rdmaDevice: rdmaDevice,
            authenticatedAt: now,
            // The workflow records the bridge host beside the physical
            // peer's address and its RDMA device: this route is the cable.
            linkClass: .thunderbolt)
        let localFingerprint = identity.peerIdentity.fingerprint
        let localName = localName()
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeDurableCommit,
            stopRequested: stopRequested)
        let configuration = try store.load()
        let matchingTrusts = configuration.peerTrusts.filter {
            $0.fingerprint == peerFingerprint && $0.state != .revoked
        }
        guard matchingTrusts.count <= 1 else {
            throw TLProductError.invalidConfiguration(
                "more than one non-revoked trust epoch uses the peer identity")
        }
        var peerTrust: TLPeerTrust
        var transaction: TLPeerTrustTransaction?
        if let existing = matchingTrusts.first, existing.state == .active {
            peerTrust = existing
            transaction = configuration.peerTrustTransactions.first {
                $0.trustID == existing.id
            }
        } else {
            let matchingTrustID = matchingTrusts.first?.id
            let pending = configuration.peerTrustTransactions.filter {
                guard $0.peerFingerprint == peerFingerprint else {
                    return false
                }
                return matchingTrustID == nil ||
                    $0.trustID == matchingTrustID
            }
            guard pending.count <= 1 else {
                throw TLProductError.invalidConfiguration(
                    "more than one trust transaction uses the peer identity")
            }
            if let saved = pending.first {
                guard RotorFSPeerTrustWorkflowPolicy.canResume(
                    saved, localFingerprint: localFingerprint,
                    localName: localName,
                    peerFingerprint: peerFingerprint,
                    peerName: description.displayName,
                    physicalAddress: physicalPeer.address,
                    peerLinkLayerAddress: peerLinkLayerAddress,
                    bridgeMember: bridgeMember, rdmaDevice: rdmaDevice) else {
                    throw TLProductError.invalidConfiguration(
                        "the pending trust transaction has a different identity or physical transcript")
                }
                transaction = saved
                peerTrust = try store.peerTrust(id: saved.trustID)
            } else {
                var transactionID = UUID()
                var trustID = UUID()
                while transactionID == trustID {
                    transactionID = UUID()
                    trustID = UUID()
                }
                let created = TLPeerTrustTransaction(
                    transactionID: transactionID, trustID: trustID,
                    localFingerprint: localFingerprint, localName: localName,
                    peerFingerprint: peerFingerprint,
                    peerName: description.displayName,
                    physicalAddress: physicalPeer.address,
                    peerLinkLayerAddress: peerLinkLayerAddress,
                    bridgeMember: bridgeMember, rdmaDevice: rdmaDevice,
                    peerRDMACertificateFingerprint: peerFingerprint,
                    physicalProofChallenge:
                        try RotorFSPeerProofChallenge.random(),
                    localPreparationReceipt: nil,
                    remotePreparationReceipt: nil,
                    localActivationCommitment: nil,
                    remoteActivationCommitment: nil,
                    createdAt: now, expiresAt: expiresAt)
                let prepared = try store.preparePeerTrustTransaction(
                    created, routeHint: route, at: now,
                    beforeCommit: {
                        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                            at: .beforeDurableCommit,
                            stopRequested: stopRequested)
                    })
                transaction = prepared.transaction
                peerTrust = prepared.peer
            }

            guard var pendingTransaction = transaction,
                  pendingTransaction.transactionID != pendingTransaction.trustID else {
                throw TLProductError.invalidConfiguration(
                    "the trust transaction and trust epoch IDs must be distinct")
            }
            let reference = RotorFSPeerControlTransactionReference(
                transactionID: pendingTransaction.transactionID,
                trustID: pendingTransaction.trustID)
            let preparation = try RotorFSPeerTrustWorkflowPolicy
                .statusBeforePrepare(
                    pendingTransaction, at: now,
                    status: {
                        try peerTrustStatus(
                            client: client, reference: reference)
                    },
                    beforePrepare: {
                        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                            at: .beforeDurableCommit,
                            stopRequested: stopRequested)
                    },
                    prepare: { candidate in
                        try revalidateStandalonePort()
                        let response = try client.prepare(
                            RotorFSPeerControlPrepareRequest(
                                transactionID: candidate.transactionID,
                                proposedTrustID: candidate.trustID,
                                requesterName: candidate.localName,
                                requesterFingerprint:
                                    candidate.localFingerprint.rawValue,
                                responderName: candidate.peerName,
                                responderFingerprint:
                                    candidate.peerFingerprint.rawValue,
                                requesterBridgeMemberLinkLayerAddresses:
                                    requesterBridgeMemberLinkLayerAddresses,
                                physicalAddress: candidate.physicalAddress,
                                physicalProofChallenge:
                                    candidate.physicalProofChallenge,
                                createdAt: candidate.createdAt,
                                expiresAt: candidate.expiresAt))
                        guard RotorFSPeerTrustWorkflowPolicy
                            .preparationResponseMatches(
                                candidate: candidate,
                                reference: reference,
                                proofTransactionID:
                                    response.physicalProof.transactionID,
                                proofChallenge:
                                    response.physicalProof.challenge,
                                peer: response.peer) else {
                            throw RotorFSPeerControlClientError
                                .unexpectedResponse(
                                    "the prepared trust transaction does not match the request")
                        }
                        return response
                    })
            pendingTransaction = preparation.transaction
            var remoteState = preparation.remoteState
            switch preparation.action {
            case .expire:
                if pendingTransaction.hasActivationCommitment {
                    // The pinned peer authenticated and reported the
                    // transaction unknown or expired uncommitted, so
                    // the committed local record can never converge.
                    // A pending epoch is not authorization; abort it.
                    _ = try store.abortPendingPeerTrustActivation(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID)
                } else {
                    _ = try store.expirePeerTrustTransaction(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID,
                        at: max(now, pendingTransaction.expiresAt))
                }
                throw TLProductError.invalidConfiguration(
                    "an incomplete trust transaction has expired")
            case .prepareOrResume:
                let receipt = try RotorFSPeerTrustWorkflowPolicy
                    .requesterPreparationReceipt(
                        for: pendingTransaction,
                        prepared: preparation.prepared,
                        beforeProof: {
                            try revalidateStandalonePort()
                            try RotorFSPeerTrustWorkflowPolicy
                                .checkCancellation(
                                    at: .beforeDurableCommit,
                                    stopRequested: {
                                        stopRequested()
                                    })
                        },
                        prove: { descriptor in
                            try proofProvider().prove(
                                descriptor, reference: reference,
                                address: pendingTransaction.physicalAddress,
                                rdmaDevice: pendingTransaction.rdmaDevice,
                                expectedPeerFingerprint:
                                    pendingTransaction.peerFingerprint.rawValue)
                        })
                pendingTransaction.localPreparationReceipt = receipt.receiptID
                pendingTransaction = try store.upsertPeerTrustTransaction(
                    pendingTransaction, beforeCommit: {
                        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                            at: .beforeDurableCommit,
                            stopRequested: stopRequested)
                    })
                if remoteState?.responderPreparationReceipt == nil {
                    let status = try awaitPeerTrustPreparationStatus(
                        client: client, reference: reference,
                        transaction: pendingTransaction)
                    pendingTransaction = try RotorFSPeerTrustWorkflowPolicy
                        .reconciled(pendingTransaction, with: status)
                    remoteState = status
                }
                if try RotorFSPeerTrustWorkflowPolicy.action(
                    for: pendingTransaction, remote: remoteState,
                    at: Date()) == .expire {
                    _ = try store.expirePeerTrustTransaction(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID,
                        at: max(Date(), pendingTransaction.expiresAt))
                    throw TLProductError.invalidConfiguration(
                        "an incomplete trust transaction has expired")
                }
                guard pendingTransaction.localPreparationReceipt != nil,
                      pendingTransaction.remotePreparationReceipt != nil else {
                    throw RotorFSPeerPhysicalProofError.invalidReceipt(
                        "the other Mac didn’t save both results")
                }
                if remoteState?.phase != .committed &&
                    remoteState?.phase != .resolved {
                    // Trust is a confirmation: the responder holds the
                    // proved transaction until the person there answers,
                    // and this Mac waits with an epoch that says so.
                    // Nothing is committed before the answer, so a
                    // decline or a timeout leaves both halves free of an
                    // activation commitment for the ordinary expiry.
                    if remoteState?.awaitingApproval == true {
                        peerTrust = try store
                            .markPeerTrustAwaitingRemoteApproval(
                                id: reference.trustID)
                        let approved = try awaitPeerTrustApproval(
                            client: client, reference: reference,
                            transaction: pendingTransaction)
                        pendingTransaction = try RotorFSPeerTrustWorkflowPolicy
                            .reconciled(pendingTransaction, with: approved)
                        remoteState = approved
                        // The wait is over, so this Mac's own mark goes.
                        // The answer was given on the other Mac and is
                        // carried by the commit that follows; approving
                        // here would be this Mac answering its own
                        // request, which its store refuses.
                        peerTrust = try store
                            .clearPeerTrustAwaitingRemoteApproval(
                                id: reference.trustID)
                    }
                    if pendingTransaction.localActivationCommitment == nil {
                        pendingTransaction.localActivationCommitment = UUID()
                    }
                    pendingTransaction = try store.upsertPeerTrustTransaction(
                        pendingTransaction, beforeCommit: {
                            try revalidateStandalonePort()
                            try RotorFSPeerTrustWorkflowPolicy
                                .checkCancellation(
                                    at: .beforeDurableCommit,
                                    stopRequested: {
                                        stopRequested()
                                    })
                        })
                    try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                        at: .beforeDurableCommit,
                        stopRequested: stopRequested)
                    do {
                        remoteState = try client.commit(
                            RotorFSPeerControlCommitRequest(
                                reference: reference,
                                physicalProofReceipt: receipt,
                                requesterActivationCommitment:
                                    pendingTransaction
                                        .localActivationCommitment!))
                    } catch {
                        let commitError = error
                        guard isUncertainPeerControlMutation(commitError) else {
                            throw commitError
                        }
                        let observed = try withExactPeerControlClient(
                            peerTrust: peerTrust,
                            identity: identity.secIdentity
                        ) { recoveryClient in
                            try statusIfPresent {
                                try recoveryClient.status(reference)
                            }
                        }
                        guard let observed,
                              observed.phase == .committed ||
                                observed.phase == .resolved else {
                            throw commitError
                        }
                        remoteState = observed
                    }
                }
            case .recoverCommitted, .recoverResolved:
                break
            }
            guard let committedState = remoteState,
                  committedState.phase == .committed ||
                    committedState.phase == .resolved else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the peer did not commit the mutual trust transcript")
            }
            pendingTransaction = try RotorFSPeerTrustWorkflowPolicy.reconciled(
                pendingTransaction, with: committedState)
            let committedLocal = try store.recoverPeerTrustActivation(
                pendingTransaction, at: Date(), beforeCommit: {
                    try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                        at: .reconcilingRemoteCommit,
                        stopRequested: stopRequested)
                })
            pendingTransaction = committedLocal.transaction
            transaction = committedLocal.transaction
            peerTrust = committedLocal.peer

            let resolved: RotorFSPeerControlResolution
            do {
                resolved = try client.resolve(reference)
            } catch {
                let resolveError = error
                guard isUncertainPeerControlMutation(resolveError) else {
                    throw resolveError
                }
                resolved = try withExactPeerControlClient(
                    peerTrust: peerTrust,
                    identity: identity.secIdentity
                ) { recoveryClient in
                    guard let observed = try statusIfPresent({
                        try recoveryClient.status(reference)
                    }) else {
                        throw resolveError
                    }
                    _ = try RotorFSPeerTrustWorkflowPolicy.reconciled(
                        pendingTransaction, with: observed)
                    guard observed.phase == .committed ||
                            observed.phase == .resolved else {
                        throw resolveError
                    }
                    // A resolved status proves durable state only. Replaying
                    // resolve also repeats the responder's runtime convergence.
                    return try recoveryClient.resolve(reference)
                }
            }
            let resolvedState = resolved.transaction
            guard let resolvedPeer = resolved.peer else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the resolved response omitted the active peer trust")
            }
            pendingTransaction = try RotorFSPeerTrustWorkflowPolicy.reconciled(
                pendingTransaction, with: resolvedState)
            guard resolvedState.phase == .resolved else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the peer did not resolve the mutual trust transaction")
            }
            guard resolvedPeer.id == reference.trustID,
                  resolvedPeer.state == .active else {
                throw RotorFSPeerControlClientError.unexpectedResponse(
                    "the resolved peer does not match the exact trust epoch")
            }
            try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                at: .reconcilingRemoteResolution,
                stopRequested: stopRequested)
            let localResolution = try store.resolvePeerTrustActivation(
                transactionID: reference.transactionID,
                trustID: reference.trustID, at: Date())
            transaction = localResolution.transaction
            peerTrust = localResolution.peer
        }

        guard peerTrust.state == .active else {
            throw TLProductError.invalidConfiguration(
                "the peer trust transaction is not active")
        }
        peerTrust = try store.recordAuthenticatedPeerContact(
            id: peerTrust.id, displayName: description.displayName,
            routeHint: route, hardwareModel: description.hardwareModel)
        let reconciled = try control.reconcilePeerTrust(
            trustID: peerTrust.id)
        guard reconciled.success else {
            throw TLProductError.system(
                reconciled.message ??
                    "Peer trust runtime reconciliation failed.")
        }
        let reportedTransaction = transaction.flatMap {
            matchingTrusts.first?.state == .active && $0.expiresAt <= Date()
                ? nil : $0
        }
        clientHandedOff = true
        return EstablishedTrust(
            peerTrust: peerTrust, description: description, client: client,
            transaction: reportedTransaction)
    }


    /// The resolved transaction as a trust verb result reports it.
    private static func resolvedTransactionState(
        _ transaction: TLPeerTrustTransaction, trustID: UUID
    ) -> RotorFSPeerControlTransactionState {
        RotorFSPeerControlTransactionState(
            transactionID: transaction.transactionID, trustID: trustID,
            phase: .resolved,
            requesterPreparationReceipt: transaction.localPreparationReceipt,
            responderPreparationReceipt: transaction.remotePreparationReceipt,
            requesterActivationCommitment:
                transaction.localActivationCommitment,
            responderActivationCommitment:
                transaction.remoteActivationCommitment,
            updatedAt: Date(), expiresAt: transaction.expiresAt, detail: nil)
    }


    /// The `revokePeerTrust` verb.
    func revokePeer(
        trustID: UUID
    ) throws -> RotorFSPeerRevocationResult {
        // A request whose client is gone must not begin the irreversible
        // transition to revoking.
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .beforeDurableCommit, stopRequested: stopRequested)
        var peerTrust = try store.peerTrust(id: trustID)
        guard peerTrust.state == .active || peerTrust.state == .revoking ||
                peerTrust.state == .revoked else {
            throw TLProductError.invalidConfiguration(
                "Only active, revoking, or revoked peer trust can be revoked.")
        }
        if peerTrust.state == .active {
            peerTrust = try store.transitionPeerTrust(
                id: trustID, from: .active, to: .revoking, at: Date())
        }
        let identity = try TLIdentityStore().loadIdentity()
        let maintainer = RotorFSPeerRevocationMaintainer.live(
            store: store, identity: identity.secIdentity,
            localFingerprint: identity.peerIdentity.fingerprint,
            runtimeLifecycle: lifecycle)
        let attempt = try maintainer.attempt(trustID: trustID)
        let detail = attempt.remoteFailure.map {
            "Local trust is revoked. Remote confirmation is pending: " +
                String($0.prefix(
                    RotorFSPeerControlConstants.maximumDetailBytes - 57))
        }
        return peerRevocationResult(
            attempt.peer,
            transactionID: RotorFSPeerRevocationTransactionID.make(
                for: trustID),
            detail: detail)
    }


    private func peerRevocationResult(
        _ peer: TLPeerTrust, transactionID: UUID, detail: String?
    ) -> RotorFSPeerRevocationResult {
        let phase: RotorFSPeerControlTransactionPhase =
            peer.state == .revoked ? .revoked : .revoking
        return RotorFSPeerRevocationResult(
            peer: RotorFSTrustedPeer(peer),
            transaction: RotorFSPeerControlTransactionState(
                transactionID: transactionID, trustID: peer.id,
                phase: phase,
                requesterPreparationReceipt: nil,
                responderPreparationReceipt: nil,
                requesterActivationCommitment: nil,
                responderActivationCommitment: nil,
                updatedAt: Date(),
                expiresAt: nil, detail: detail))
    }
}
