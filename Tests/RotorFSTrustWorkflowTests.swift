import Foundation
import Darwin
import RotorFSCore

private struct RotorFSTrustWorkflowTestFailure: Error {
    let description: String
}

private final class RotorFSTrustWorkflowBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    func get() -> Value { withLock { $0 } }
}

private final class RotorFSLostPrepareProofSession:
    RotorFSPeerProofHelperServerSession, @unchecked Sendable
{
    private let ready: RotorFSPeerProofHelperReady
    private let condition = NSCondition()
    private var cancelled = false
    private var receipt: RotorFSPeerProofHelperReceipt?

    init(ready: RotorFSPeerProofHelperReady) { self.ready = ready }

    func waitUntilReady(deadline: Date) throws
        -> RotorFSPeerProofHelperReady
    {
        guard Date() < deadline else {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "the fixture proof readiness expired")
        }
        return ready
    }

    func waitForReceipt(deadline: Date) throws
        -> RotorFSPeerProofHelperReceipt
    {
        condition.lock()
        while receipt == nil && !cancelled {
            guard condition.wait(until: deadline) else { break }
        }
        let completedReceipt = receipt
        condition.unlock()
        if let completedReceipt { return completedReceipt }
        throw RotorFSPeerPhysicalProofError.helperFailure(
            "the fixture proof remains pending")
    }

    func complete(with receipt: RotorFSPeerProofHelperReceipt) {
        condition.lock()
        self.receipt = receipt
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class RotorFSLostPrepareTransport:
    RotorFSPeerControlTransport, @unchecked Sendable
{
    private let handler: RotorFSPeerControlServiceHandler
    private let context: RotorFSPeerAuthenticatedContext
    private let dropPrepareResponse: Bool
    private var didDropPrepareResponse = false
    private var reads = [Data]()
    private(set) var operations = [RotorFSPeerControlOperation]()

    init(
        handler: RotorFSPeerControlServiceHandler,
        context: RotorFSPeerAuthenticatedContext,
        dropPrepareResponse: Bool
    ) {
        self.handler = handler
        self.context = context
        self.dropPrepareResponse = dropPrepareResponse
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return reads.isEmpty ? nil : reads.removeFirst()
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        _ = timeoutSeconds
        var decoder = RotorFSPeerControlFrameDecoder()
        guard let request = try decoder.append(data).first else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the loopback client wrote no request")
        }
        operations.append(request.message.operation)
        let response = handler.response(to: request, context: context)
        if dropPrepareResponse,
           request.message.operation == .prepare,
           !didDropPrepareResponse {
            didDropPrepareResponse = true
            return
        }
        reads = [try RotorFSPeerControlCodec.encode(response)]
    }

    func cancel() { }
}

/// The responder's side of one accepted connection, as the ingress session
/// reads and writes it: a request in, a served response out.
private final class RotorFSIngressLoopbackChannel:
    RotorFSPeerAuthenticatedControlChannel, @unchecked Sendable
{
    let authenticatedContext: RotorFSPeerAuthenticatedContext
    private var request: Data?
    private var responses = [Data]()

    init(context: RotorFSPeerAuthenticatedContext) {
        authenticatedContext = context
    }

    func deliver(_ value: Data) { request = value }

    func takeResponses() -> [Data] {
        defer { responses.removeAll() }
        return responses
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        defer { request = nil }
        return request
    }

    func write(_ data: Data) throws { responses.append(data) }
    func cancel() { }
}

/// One control connection served by a real
/// `RotorFSPeerControlIngressSession`, so a client speaking over it meets
/// the responder's own per-connection request limit. A session that has
/// spent its budget ends without answering, and every later read is
/// end-of-file, which is what a client sees when the responder closes an
/// exhausted TLS session under it.
private final class RotorFSIngressLoopbackTransport:
    RotorFSPeerControlTransport, @unchecked Sendable
{
    private let channel: RotorFSIngressLoopbackChannel
    private let session: RotorFSPeerControlIngressSession
    private var pending = [Data]()
    private var ended = false

    init(
        handler: RotorFSPeerControlServiceHandler,
        context: RotorFSPeerAuthenticatedContext
    ) {
        channel = RotorFSIngressLoopbackChannel(context: context)
        session = RotorFSPeerControlIngressSession(
            channel: channel, handler: handler,
            accessPolicy: RotorFSPeerControlServerAccessPolicy(
                peerTrust: { _, _ in nil }))
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        _ = timeoutSeconds
        guard !ended else { return }
        channel.deliver(data)
        do {
            _ = try session.serveNext()
        } catch {
            ended = true
            return
        }
        pending.append(contentsOf: channel.takeResponses())
    }

    func cancel() { ended = true }
}

/// A poll that is never answered: the connection the transaction holds
/// ended, and the replacement dialled for the repeat is no better. This
/// is the shape a status call takes while the other Mac is briefly
/// unreachable — an error out of the wait, rather than a state to read.
private final class RotorFSUnansweredPollTransport:
    RotorFSPeerControlTransport, @unchecked Sendable
{
    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return nil
    }

    func write(_ data: Data, timeoutSeconds: Int?) throws {
        _ = data
        _ = timeoutSeconds
    }

    func cancel() { }
}

/// The runtime a failing wait never reaches: no connection is reloaded or
/// started on a trust that was never granted.
private struct RotorFSUnreachedTrustControl: RotorFSPeerTrustControlling {
    func reconcilePeerTrust(trustID: UUID) throws -> RotorFSServiceReply {
        throw RotorFSTrustWorkflowTestFailure(
            description: "a wait that failed reconciled a trust")
    }

    func reloadConnection(id: UUID) throws -> RotorFSServiceReply {
        throw RotorFSTrustWorkflowTestFailure(
            description: "a wait that failed reloaded a connection")
    }

    func startConnection(id: UUID) throws -> RotorFSServiceReply {
        throw RotorFSTrustWorkflowTestFailure(
            description: "a wait that failed started a connection")
    }
}

@main
enum RotorFSTrustWorkflowTests {
    private static let transactionID = UUID(
        uuidString: "11111111-1111-4111-8111-111111111111")!
    private static let trustID = UUID(
        uuidString: "22222222-2222-4222-8222-222222222222")!
    private static let localReceipt = UUID(
        uuidString: "33333333-3333-4333-8333-333333333333")!
    private static let remoteReceipt = UUID(
        uuidString: "44444444-4444-4444-8444-444444444444")!
    private static let localCommitment = UUID(
        uuidString: "55555555-5555-4555-8555-555555555555")!
    private static let remoteCommitment = UUID(
        uuidString: "66666666-6666-4666-8666-666666666666")!
    private static let createdAt = Date(timeIntervalSince1970: 1_000)
    private static let expiresAt = Date(timeIntervalSince1970: 1_300)
    private static let shareID = UUID(
        uuidString: "88888888-8888-4888-8888-888888888888")!

    static func main() throws {
        try testLostPrepareReplyRetriesAfterStatus()
        try testOnlyExactNotFoundAllowsPrepareProbe()
        try testRemoteCannotSupplyRequesterOwnedEvidence()
        try testLostCommitReplyRecoversWithoutReplay()
        try testLostResolveReplyRequiresResolveReplay()
        try testExpiredIncompleteTransactionExpiresAfterStatus()
        try testExpiredCommittedTransactionStillRecovers()
        try testPhysicalRouteChangeRequiresCompleteTranscript()
        try testCancellationCheckpoints()
        try testCommittedAbortPreconditions()
        try testPreparationResponsePerspective()
        try testInProcessMountOwnershipOutlivesBoundedWaits()
        try testAbandonedMountNamesALateVolume()
        try testHeldConnectionLeaseEndsTheSessionBusy()
        try testCatalogPersistsOnEveryAuthenticatedFetch()
        try testTrustOnlyConvergesWithoutConnection()
        try testTrustOnlyConvergesWithoutConnection(standalone: true)
        try testTrustLinkExpectation()
        try testTrustHeadOrder()
        try testStandaloneRequesterPortIdentity()
        try testTrustRequestWaitsForTheOtherMac()
        try testCancelledWaitKeepsItsTransactionForTheRetry()
        try testCancelDuringAFailingPollEndsTheWait()
        try testTrustWaitOutlivesOneControlSession()
        try testRetrustRefusedWhileRevokedVolumeMounted()
        try testProofRecoveryRestartsTheServiceOnlyWhenTheCheckNeverRan()
        print("RotorFSTrustWorkflowTests passed")
    }

    /// Every path that fetches a trusted catalog (browse and connect-share
    /// through `resolveTrustedCatalog`, the direct route and the fallback
    /// scan alike, and trust-and-connect) stores the served shares and the
    /// described hardware model on the trust row, so the cards keep a
    /// trusted Mac's folders while it is away. The live paths need a TLS
    /// peer and a Keychain identity, so the persisted row shape is checked
    /// against the served catalog here and the call sites are pinned.
    private static func testCatalogPersistsOnEveryAuthenticatedFetch() throws {
        let served = [
            RotorFSRemoteShare(
                id: shareID, name: "Files", port: 19_820,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil),
            RotorFSRemoteShare(
                id: UUID(uuidString: "77777777-7777-4777-8777-777777777777")!,
                name: "Archive", port: 19_821,
                access: .readWrite, desiredState: .stopped,
                available: false, unavailableReason: "The share is stopped."),
        ]
        let persisted = served.map(TLPeerCatalogShare.init)
        try check(
            persisted == [
                TLPeerCatalogShare(
                    id: shareID, name: "Files", port: 19_820,
                    access: .readOnly, desiredState: .running,
                    available: true, unavailableReason: nil),
                TLPeerCatalogShare(
                    id: served[1].id, name: "Archive", port: 19_821,
                    access: .readWrite, desiredState: .stopped,
                    available: false,
                    unavailableReason: "The share is stopped."),
            ],
            "the persisted catalog row does not copy every wire catalog field")
        _ = try TLProductStore.validatedCatalogSnapshot(
            TLPeerCatalogSnapshot(observedAt: createdAt, shares: persisted))

        let catalogService = try source("Product/RotorFSPeerCatalogService.swift")
        let resolve = slice(
            catalogService, from: "func resolveTrustedCatalog(",
            through: "func authenticatedRouteHint(")
        try check(
            resolve.components(separatedBy: "store.recordPeerCatalog(")
                .count == 3 &&
                resolve.components(separatedBy:
                    "hardwareModel: description.hardwareModel").count == 3 &&
                resolve.components(separatedBy:
                    "catalog.shares.map(TLPeerCatalogShare.init)").count == 3,
            "the direct route or the fallback scan does not persist the catalog and model")
        let browse = slice(
            catalogService, from: "func browse(trustID: UUID)",
            through: "func physicalPeer(")
        try check(
            browse.contains("resolveTrustedCatalog(trustID: trustID)"),
            "browse does not fetch through the persisting resolver")
        // A trust request names the port its sheet showed, so the scan
        // behind it is asked for that port: without it the card is the
        // lowest-numbered port's, and every trust over another one would
        // be refused for a link the request did name.
        let physical = slice(
            catalogService, from: "func physicalPeer(",
            through: "func verifyDescription(")
        try check(
            physical.contains(
                "excludingFingerprint: excludingFingerprint, preferredPort: port)"),
            "the scan behind a trust request is not asked for the port the request named")

        let trustService = try source("Product/RotorFSPeerTrustService.swift")
        let trustConnect = slice(
            trustService, from: "func trustAndConnect(",
            through: "func connectShare(")
        try check(
            missingInOrder(trustConnect, [
                "try establishTrust( discoveryID: discoveryID, expectation: .any)",
                "let catalog = try client.catalog(trustID: peerTrust.id)",
                "store.recordPeerCatalog(",
                "catalog.shares.first(where: { $0.id == shareID })",
            ]) == nil,
            "trust-and-connect does not persist the served catalog before it selects the share")
        let connectShare = slice(
            trustService, from: "func connectShare(",
            through: "func trustPeer(")
        try check(
            connectShare.contains("resolveTrustedCatalog(trustID: trustID)"),
            "connect-share does not fetch through the persisting resolver")
    }

    private static func testStandaloneRequesterPortIdentity() throws {
        let local = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en7", interfaceIndex: 27, address: "fe80::2%en7",
            linkLayerAddress: "36:a0:02:0c:0d:40")
        let other = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en8", interfaceIndex: 28, address: "fe80::3%en8",
            linkLayerAddress: "36:a0:02:0c:0d:42")
        func peer(address: String, device: String = "rdma_en7") -> RotorFSPhysicalPeer {
            RotorFSPhysicalPeer(
                discoveryID: UUID(), displayName: "Studio", hostName: "peer-a.local",
                address: address, identityFingerprint: fingerprint("b").rawValue,
                controlPort: RotorFSPeerControlConstants.controlPort,
                protocolVersion: RotorFSPeerControlConstants.version,
                linkLayerAddress: "36:a0:02:0c:0d:41",
                bridgeMember: "en7", rdmaDevice: device,
                mappingState: .ready, disabledReason: nil)
        }
        let selected = try RotorFSPeerTrustWorkflowPolicy.requesterLinkLayerAddresses(
            for: peer(address: "fe80::1%en7"),
            bridgeLinkLayerAddresses: [other.linkLayerAddress],
            standaloneInterfaces: [other, local])
        try check(selected == [local.linkLayerAddress],
                  "standalone preparation did not send only its actual local port MAC")
        let rejected: [(RotorFSPhysicalPeer, [RotorFSThunderboltInterfaceEvidence])] = [
            (peer(address: "fe80::1%en7"), []),
            (peer(address: "fe80::1%en7"), [other]),
            (peer(address: "fe80::1%en8"), [local]),
            (peer(address: "fe80::1%en7", device: "rdma_en8"), [local]),
            (peer(address: "fe80::1"), [local]),
            (peer(address: "2001:db8::1%en7"), [local]),
        ]
        for (candidate, evidence) in rejected {
            do {
                _ = try RotorFSPeerTrustWorkflowPolicy.requesterLinkLayerAddresses(
                    for: candidate, bridgeLinkLayerAddresses: [local.linkLayerAddress],
                    standaloneInterfaces: evidence)
                throw RotorFSTrustWorkflowTestFailure(
                    description: "standalone preparation accepted absent or mismatched port evidence")
            } catch let error as RotorFSPeerControlClientError {
                guard case .disabledPeer = error else { throw error }
            }
        }
        let bridgeAddresses = [local.linkLayerAddress, other.linkLayerAddress]
        try check(try RotorFSPeerTrustWorkflowPolicy.requesterLinkLayerAddresses(
            for: peer(address: "10.0.20.1"),
            bridgeLinkLayerAddresses: bridgeAddresses,
            standaloneInterfaces: []) == bridgeAddresses,
                  "a bridge peer's requester addresses changed when no standalone interface is present")
    }

    /// The trust-only verb: the two-phase transaction trust-and-connect
    /// runs, with no mount tail. Both stores converge to `.active`, the
    /// requester keeps the served catalog and no saved connection, the
    /// workflow stops before its first durable write when cancelled, and a
    /// later connect-share reuses the epoch. The verb itself needs a
    /// Keychain identity and a DNS-SD peer, so its store and wire steps
    /// run here against the real responder over a loopback transport; the
    /// order of the verb's own steps is pinned by `testTrustHeadOrder`.
    private static func testTrustOnlyConvergesWithoutConnection(
        standalone: Bool = false
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-trust-only-\(UUID().uuidString)", isDirectory: true)
        // The store wants a private configuration directory; the served
        // folder lives beside its file.
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let sharedFolder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sharedFolder, withIntermediateDirectories: false)
        let responderStore = TLProductStore(
            configurationURL: root.appendingPathComponent("responder.json"))
        let servedShare = try responderStore.addShare(
            name: "Files", path: sharedFolder.path, readOnly: true)
        let transaction = loopbackTransaction(
            standalone: standalone, lifetime: 60)
        let createdAt = transaction.createdAt
        let reference = transactionReference(transaction)
        let context = loopbackContext(standalone: standalone)
        let activations = RotorFSTrustWorkflowBox([UUID]())
        let becameActive = RotorFSTrustWorkflowBox([UUID]())
        let starts = RotorFSTrustWorkflowBox(0)
        let session = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_220, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let coordinator = proofCoordinator(
            store: responderStore, session: session, starts: starts,
            expectedBindAddress: standalone ? "fe80::1%en8" : "10.0.20.1")
        defer { coordinator.cancel(reference) }
        let responder = try lostPrepareService(
            store: responderStore, coordinator: coordinator,
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { id in activations.withLock { $0.append(id) } },
                revoke: { _ in },
                trustDidBecomeActive: { id in
                    becameActive.withLock { $0.append(id) }
                }), standalone: standalone)
        let physicalPathAvailable = RotorFSTrustWorkflowBox(true)
        var serviceHandlers = responder.handler.handlers
        if standalone {
            // The server's topology reader supplies this authority in the
            // live path. This fixture fixes the observed local endpoints.
            serviceHandlers.standalonePairingAllowed = {
                $0 == context && physicalPathAvailable.get()
            }
        }
        let transport = RotorFSLostPrepareTransport(
            handler: RotorFSPeerControlServiceHandler(handlers: serviceHandlers),
            context: context,
            dropPrepareResponse: false)
        let client = RotorFSPeerControlClient(transport: transport)

        let requesterStore = TLProductStore(
            configurationURL: root.appendingPathComponent("requester.json"))
        let route = loopbackRoute(transaction)

        // Cancelled before its first durable write, the verb leaves no
        // trust row and no transaction behind.
        do {
            _ = try requesterStore.preparePeerTrustTransaction(
                transaction, routeHint: route, at: createdAt,
                beforeCommit: {
                    try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                        at: .beforeDurableCommit, stopRequested: { true })
                })
            throw RotorFSTrustWorkflowTestFailure(
                description: "a cancelled trust did not stop before its durable commit")
        } catch let failure as RotorFSTrustWorkflowTestFailure {
            throw failure
        } catch {
            try check(
                error.localizedDescription.contains("cancelled"),
                "the pre-commit cancellation returned the wrong error")
        }
        let cancelledRequester = try requesterStore.load()
        try check(
            cancelledRequester.peerTrusts.isEmpty &&
                cancelledRequester.peerTrustTransactions.isEmpty,
            "a cancelled trust wrote a durable row")

        var pending = try requesterStore.preparePeerTrustTransaction(
            transaction, routeHint: route, at: createdAt,
            beforeCommit: {}).transaction
        let preparation = try resumeLostPrepare(
            client: client, transaction: pending)
        try check(
            preparation.action == .prepareOrResume &&
                preparation.prepared?.physicalProof.port == 43_220 &&
                starts.get() == 1,
            "the responder did not prepare the trust-only transaction")
        pending = preparation.transaction
        let receipt = try RotorFSPeerTrustWorkflowPolicy
            .requesterPreparationReceipt(
                for: pending, prepared: preparation.prepared,
                beforeProof: {},
                prove: { _ in
                    session.complete(with: RotorFSPeerProofHelperReceipt(
                        peerFingerprint: transaction.localFingerprint.rawValue,
                        reference: reference,
                        challenge: transaction.physicalProofChallenge,
                        receiptID: remoteReceipt))
                    return RotorFSPeerPhysicalProofReceipt(
                        transactionID: transactionID, trustID: trustID,
                        peerCertificateFingerprint:
                            transaction.peerFingerprint.rawValue,
                        receiptID: localReceipt)
                })
        pending.localPreparationReceipt = receipt.receiptID
        pending = try requesterStore.upsertPeerTrustTransaction(
            pending, beforeCommit: {})
        // Completing the fixture wakes the proof worker, which saves the
        // receipt on its own queue; a status poll does not wait for it.
        try coordinator.synchronize(reference, expiresAt: transaction.expiresAt)
        let prepared = try client.status(reference)
        try check(
            prepared.responderPreparationReceipt == remoteReceipt &&
                prepared.awaitingApproval,
            "the responder did not persist its proof receipt, or answered its own request")
        pending = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            pending, with: prepared)

        // The proved transcript commits nothing until the person at the
        // responder answers. The requester waits on the wire answer
        // rather than on the refusal, which is the fail-closed backstop.
        try check(
            RotorFSPeerTrustWorkflowPolicy.approvalWait(
                prepared, expiresAt: pending.expiresAt,
                at: Date()) == .keepWaiting,
            "the requester did not wait for the responder's answer")
        do {
            _ = try client.commit(RotorFSPeerControlCommitRequest(
                reference: reference, physicalProofReceipt: receipt,
                requesterActivationCommitment: localCommitment))
            throw RotorFSTrustWorkflowTestFailure(
                description: "an unanswered trust request committed")
        } catch let error as RotorFSPeerControlClientError {
            guard case .remote(let failure) = error else { throw error }
            try check(
                failure.code ==
                    RotorFSPeerControlFailureCode.responderApprovalPending &&
                    failure.retryable &&
                    !RotorFSPeerTrustWorkflowPolicy
                        .isExactTransactionNotFound(error),
                "the refused commit was not the retryable refusal")
        }
        try check(
            try responderStore.load().peerTrustTransactions.first?
                .hasActivationCommitment == false,
            "the refused commit wrote an activation commitment")

        guard let answered =
            try responder.approvePendingTrust(trustID: trustID) else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the request the responder holds answered as gone")
        }
        let approvedStatus = try client.status(reference)
        try check(
            answered.pendingApproval == nil &&
                !approvedStatus.awaitingApproval &&
                RotorFSPeerTrustWorkflowPolicy.approvalWait(
                    approvedStatus, expiresAt: pending.expiresAt,
                    at: Date()) == .approved(approvedStatus),
            "the answer did not end the requester's wait")

        if standalone {
            physicalPathAvailable.withLock { $0 = false }
            do {
                _ = try client.commit(RotorFSPeerControlCommitRequest(
                    reference: reference, physicalProofReceipt: receipt,
                    requesterActivationCommitment: localCommitment))
                throw RotorFSTrustWorkflowTestFailure(
                    description: "commit accepted a standalone path whose evidence disappeared")
            } catch let error as RotorFSPeerControlClientError {
                guard case .remote = error else { throw error }
            }
            try check(try responderStore.load().peerTrustTransactions.first?
                .hasActivationCommitment == false,
                      "lost physical evidence wrote a responder activation commitment")
            physicalPathAvailable.withLock { $0 = true }
        }
        pending.localActivationCommitment = localCommitment
        pending = try requesterStore.upsertPeerTrustTransaction(
            pending, beforeCommit: {})
        let committed = try client.commit(RotorFSPeerControlCommitRequest(
            reference: reference, physicalProofReceipt: receipt,
            requesterActivationCommitment: localCommitment))
        try check(
            committed.phase == .committed,
            "the responder did not commit the trust-only transaction")
        pending = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            pending, with: committed)
        pending = try requesterStore.recoverPeerTrustActivation(
            pending, at: Date(), beforeCommit: {}).transaction
        let resolved = try client.resolve(reference)
        try check(
            resolved.transaction.phase == .resolved &&
                resolved.peer?.id == trustID &&
                resolved.peer?.state == .active,
            "the responder did not resolve the trust-only transaction")
        _ = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            pending, with: resolved.transaction)
        var peerTrust = try requesterStore.resolvePeerTrustActivation(
            transactionID: transactionID, trustID: trustID, at: Date()).peer
        try check(
            peerTrust.state == .active &&
                (try responderStore.peerTrust(id: trustID)).state == .active &&
                activations.get() == [trustID] &&
                becameActive.get() == [trustID],
            "both Macs did not converge to an active trust")

        // The verb's tail: the authenticated contact, the served catalog
        // on the trust row, and the status-shaped result; no connection.
        peerTrust = try requesterStore.recordAuthenticatedPeerContact(
            id: trustID, displayName: "Studio", routeHint: route,
            hardwareModel: "Mac15,14")
        let catalog = try client.catalog(trustID: trustID)
        peerTrust = try requesterStore.recordPeerCatalog(
            id: trustID, catalog: catalog.shares.map(TLPeerCatalogShare.init),
            at: Date())
        guard let lastCatalog = peerTrust.lastCatalog else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the active trust did not keep the served catalog")
        }
        let result = RotorFSTrustResult(
            peer: RotorFSTrustedPeer(peerTrust),
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: catalog.observedAt, shares: catalog.shares),
            transaction: nil)
        let trusted = try requesterStore.load()
        try check(
            result.peer.state == .active &&
                result.peer.hardwareModel == "Mac15,14" &&
                catalog.shares.map(\.id) == [servedShare.id] &&
                result.catalog.observedAt == catalog.observedAt &&
                result.peer.catalog == RotorFSPeerCatalogSnapshot(lastCatalog) &&
                result.peer.catalog?.shares == result.catalog.shares &&
                trusted.connections.isEmpty &&
                trusted.peerTrusts.count == 1 &&
                transport.operations.last == .catalog,
            "trust-only did not persist the served catalog without a saved connection")

        // A later connect-share saves its connection against the same
        // epoch instead of opening a second transaction.
        let preflight = try requesterStore.prepareRemoteMount(
            peerTrustID: trustID, remoteShareID: servedShare.id,
            cachedPeerName: "Studio", cachedShareName: "Files")
        let connection = try requesterStore.saveRemoteMount(
            preflight, cachedPeerName: "Studio", cachedShareName: "Files",
            cachedPort: servedShare.port, cachedAccess: .readOnly,
            catalogObservedAt: catalog.observedAt, beforeCommit: {})
        let connected = try requesterStore.load()
        try check(
            connection.peerTrustID == trustID &&
                connection.remoteShareID == servedShare.id &&
                connected.connections.count == 1 &&
                connected.peerTrusts.count == 1 &&
                connected.peerTrusts[0].state == .active &&
                connected.peerTrusts[0].lastCatalog == lastCatalog,
            "a later connect-share did not reuse the trust-only epoch")

        if standalone {
            // Revocation remains available under the exact active identity
            // even after the link stops qualifying for new pairing.
            physicalPathAvailable.withLock { $0 = false }
            let revocationID = RotorFSPeerRevocationTransactionID.make(for: trustID)
            let revoked = try client.revoke(RotorFSPeerControlRevokeRequest(
                transactionID: revocationID, trustID: trustID,
                peerFingerprint: context.fingerprint))
            let revokedPeer = try responderStore.peerTrust(id: trustID)
            try check(revoked.phase == .revoked && revokedPeer.state == .revoked,
                      "the paired IPv6 peer could not revoke after losing physical evidence")
            let acknowledged = try client.revokeAck(RotorFSPeerControlRevokeAcknowledgement(
                transactionID: revocationID, trustID: trustID,
                revokedAt: revokedPeer.revokedAt!))
            try check(acknowledged.phase == .revoked,
                      "the IPv6 revocation acknowledgement did not converge")
        }
    }

    /// Trust is a confirmation, and the requester waits for it. The
    /// responder's status says the question stands; a Don't Trust and a
    /// withdrawn request both take the transaction away before its
    /// deadline, which is the answer No; the deadline itself is the end
    /// of the question. Every outcome leaves both halves free of an
    /// activation commitment, so the ordinary expiry finishes the
    /// cleanup, and the requester's verb ends in the sentence the sheet
    /// shows.
    private static func testTrustRequestWaitsForTheOtherMac() throws {
        func state(
            phase: RotorFSPeerControlTransactionPhase,
            awaitingApproval: Bool
        ) -> RotorFSPeerControlTransactionState {
            RotorFSPeerControlTransactionState(
                transactionID: transactionID, trustID: trustID,
                phase: phase, awaitingApproval: awaitingApproval,
                requesterPreparationReceipt: localReceipt,
                responderPreparationReceipt: remoteReceipt,
                requesterActivationCommitment: nil,
                responderActivationCommitment: nil,
                updatedAt: createdAt, expiresAt: expiresAt, detail: nil)
        }
        let asking = state(phase: .prepared, awaitingApproval: true)
        let answered = state(phase: .prepared, awaitingApproval: false)
        let expired = state(phase: .expired, awaitingApproval: true)
        let waiting = Date(timeIntervalSince1970: 1_200)
        func decision(
            _ remote: RotorFSPeerControlTransactionState?, at date: Date
        ) -> RotorFSPeerTrustApprovalWait {
            RotorFSPeerTrustWorkflowPolicy.approvalWait(
                remote, expiresAt: expiresAt, at: date)
        }
        try check(
            decision(asking, at: waiting) == .keepWaiting &&
                decision(answered, at: waiting) == .approved(answered) &&
                decision(nil, at: waiting) == .declined &&
                decision(nil, at: expiresAt) == .timedOut &&
                decision(asking, at: expiresAt) == .timedOut &&
                decision(expired, at: waiting) == .timedOut,
            "the requester read the wrong answer out of a status poll")

        // The wire behind those answers, against the real responder: the
        // question stands until it is answered, and both ways of taking
        // it away leave the requester's next poll with nothing to find.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-trust-request-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let responderStore = TLProductStore(
            configurationURL: root.appendingPathComponent("responder.json"))
        let requesterStore = TLProductStore(
            configurationURL: root.appendingPathComponent("requester.json"))
        let transaction = loopbackTransaction()
        let now = transaction.createdAt
        let reference = transactionReference(transaction)
        let context = loopbackContext()
        let route = loopbackRoute(transaction)
        let starts = RotorFSTrustWorkflowBox(0)
        let session = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_230, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let coordinator = proofCoordinator(
            store: responderStore, session: session, starts: starts)
        defer { coordinator.cancel(reference) }
        let responder = try lostPrepareService(
            store: responderStore, coordinator: coordinator)
        let transport = RotorFSLostPrepareTransport(
            handler: responder.handler, context: context,
            dropPrepareResponse: false)
        let client = RotorFSPeerControlClient(transport: transport)

        func ask() throws {
            _ = try requesterStore.preparePeerTrustTransaction(
                transaction, routeHint: route, at: now, beforeCommit: {})
            _ = try resumeLostPrepare(client: client, transaction: transaction)
            session.complete(with: RotorFSPeerProofHelperReceipt(
                peerFingerprint: transaction.localFingerprint.rawValue,
                reference: reference,
                challenge: transaction.physicalProofChallenge,
                receiptID: remoteReceipt))
        }
        func waited() throws -> RotorFSPeerTrustApprovalWait {
            let observed: RotorFSPeerControlTransactionState?
            do {
                observed = try client.status(reference)
            } catch {
                guard RotorFSPeerTrustWorkflowPolicy
                        .isExactTransactionNotFound(error) else { throw error }
                observed = nil
            }
            return RotorFSPeerTrustWorkflowPolicy.approvalWait(
                observed, expiresAt: transaction.expiresAt, at: Date())
        }
        func forget() throws {
            guard let saved = try requesterStore.load()
                .peerTrustTransactions.first else { return }
            _ = try requesterStore.abortPendingPeerTrustActivation(
                transactionID: saved.transactionID, trustID: saved.trustID)
        }

        try ask()
        try check(
            try waited() == .keepWaiting &&
                (try responderStore.peerTrust(id: trustID)).approval ==
                    .awaitingLocalApproval,
            "the responder did not hold the request for its own Mac")

        // Don't Trust.
        try check(
            try responder.declinePendingTrust(trustID: trustID) &&
                (try waited()) == .declined &&
                responderStore.load().peerTrusts.isEmpty,
            "Decline did not reach the requester as the answer No")
        try forget()

        // The requester stopped asking: the responder withdraws.
        try ask()
        // Completing the fixture wakes the proof worker; the withdrawal pass
        // counts only a request whose own receipt is durable. Require it first.
        try coordinator.synchronize(reference, expiresAt: transaction.expiresAt)
        responder.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(-100))
        responder.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        let kept = try responderStore.load().peerTrustTransactions.first
        let withdrawn = try waited()
        try check(
            withdrawn == .declined &&
                responderStore.load().peerTrustTransactions.isEmpty &&
                requesterStore.load().peerTrusts.first?.state == .prepared &&
                requesterStore.load().peerTrustTransactions.first?
                    .hasActivationCommitment == false,
            "a withdrawn request left a commitment or stayed on the wire" +
                " (the requester read \(withdrawn); the responder's receipt " +
                (kept == nil ? "went with its request)"
                    : kept?.localPreparationReceipt == nil ? "was unsaved)"
                    : "was saved)"))
        try forget()

        // The sentences the sheet shows, and the codes it keys on.
        let declined = RotorFSPeerTrustDeclined(peerName: "Studio")
        let timedOut = RotorFSPeerTrustApprovalTimedOut(peerName: "Studio")
        let declinedError = RotorFSPeerCatalogService.commandError(
            declined, step: "peer_trust")
        let timedOutError = RotorFSPeerCatalogService.commandError(
            timedOut, step: "peer_trust")
        try check(
            declined.message == "Studio did not pair with this Mac." &&
                timedOut.message == "Studio did not confirm in time." &&
                declined.recovery ==
                    "Ask the person at Studio and try again." &&
                timedOut.recovery == declined.recovery &&
                declinedError.code == "peer_trust_declined" &&
                timedOutError.code == "peer_trust_approval_timeout" &&
                declinedError.step == "peer_trust" &&
                declinedError.message == declined.message &&
                timedOutError.message == timedOut.message,
            "the two answers do not reach the sheet in their own words")

        // A discovery failure is a fault on this Mac, so its recovery
        // names what this Mac can do, never the other Mac.
        let loginItemsRecovery =
            "Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions."
        for (failure, code, recovery) in [
            (RotorFSPeerDiscoveryError.bridgeUnavailable,
             "thunderbolt_bridge_unavailable",
             "Try again. If it keeps failing, check the Thunderbolt cable between the two computers."),
            (.browseFailed(-65537), "peer_discovery_failed", loginItemsRecovery),
            (.commandFailed("/sbin/ifconfig"), "peer_mapping_failed",
             loginItemsRecovery),
        ] {
            let mapped = RotorFSPeerCatalogService.commandError(
                failure, step: "peer_browse")
            try check(
                mapped.code == code && mapped.recovery == recovery &&
                    !mapped.recovery.contains("other Mac"),
                "\(code) does not offer a recovery on this Mac")
        }
        // A Local Network refusal reads the same to DNS-SD while macOS is
        // still asking as after a refusal, and the pairing scan meets it
        // first, with the prompt often still up, so the scan says RotorFS
        // is waiting rather than blocked. Later steps keep the block.
        let scanDenied = RotorFSPeerCatalogService.commandError(
            RotorFSPeerDiscoveryError.localNetworkDenied,
            step: "peer_discovery")
        let catalogDenied = RotorFSPeerCatalogService.commandError(
            RotorFSPeerDiscoveryError.localNetworkDenied,
            step: "peer_catalog")
        try check(
            scanDenied.code == "local_network_access_denied" &&
                scanDenied.message ==
                    "RotorFS is waiting for Local Network permission." &&
                scanDenied.recovery.hasPrefix("Click Allow when macOS asks") &&
                scanDenied.recovery.contains(
                    "Privacy & Security > Local Network") &&
                catalogDenied.code == scanDenied.code &&
                catalogDenied.message ==
                    RotorFSLocalNetworkPermission.diagnosis &&
                catalogDenied.recovery ==
                    RotorFSLocalNetworkPermission.action,
            "the pairing scan calls a pending Local Network prompt a block, or a later step stopped calling a refusal one")
        // A disabled peer is this Mac's link or route, except another
        // version on the other Mac; the other Mac's own answers still ask
        // to check it.
        for (failure, recovery) in [
            (RotorFSPeerControlClientError.disabledPeer(
                "this Mac has no unambiguous Thunderbolt bridge-member identity"),
             "Try again. If it keeps failing, check the Thunderbolt cable between the two computers."),
            (.otherVersion, "Update RotorFS on both computers and retry."),
            (.unexpectedEnd,
             "Check that the other Mac is awake and connected, then try again."),
            (.remote(RotorFSPeerControlFailure(
                code: "request_rejected", message: "refused",
                retryable: false)),
             "Open the details for that Mac from its card to review the pairing before reconnecting."),
        ] {
            let mapped = RotorFSPeerCatalogService.commandError(
                failure, step: "peer_trust")
            try check(
                mapped.recovery == recovery,
                "\(failure) does not offer the recovery for where it failed")
        }

        // The wait reads the answer with the transaction's own deadline,
        // paced for a person, and Cancel and the cleanup run inside it.
        // What the answer ends here is this Mac's own wait: the question
        // was asked at the other Mac, and this Mac approving it would be
        // an answer nobody gave, which its store refuses.
        let loop = slice(
            try source("Product/RotorFSPeerTrustService.swift"),
            from: "func awaitPeerTrustApproval(",
            through: "private func statusIfPresent(")
        try check(
            loop.contains("expiresAt: transaction.expiresAt") &&
                loop.contains(
                    "Thread.sleep(forTimeInterval: Self.approvalPollInterval)") &&
                loop.contains("at: .beforeDurableCommit") &&
                loop.contains("store.abortPendingPeerTrustActivation(") &&
                loop.contains("store.clearPeerTrustAwaitingRemoteApproval("),
            "the wait lost its deadline, its pace, its Cancel, or its cleanup")
        // And the wait a failing poll ends drops the same mark on the way
        // out, rather than leaving the row waiting for the expiry, and
        // still reports the failure.
        let failurePath = loop.range(of: "} catch {")
            .map { String(loop[$0.lowerBound...]) } ?? ""
        try check(
            missingInOrder(failurePath, [
                "} catch {",
                "store.clearPeerTrustAwaitingRemoteApproval(",
                "throw error",
            ]) == nil,
            "the wait a failing poll ends keeps its mark, or swallows the failure")
    }

    /// Cancel during that wait, and the retry that follows it. Cancel is
    /// this Mac's own answer to its own question, not an answer to the
    /// transaction: the responder holds its copy for the withdrawal
    /// interval after the receipt, so a retry inside that window that
    /// minted fresh IDs would arbitrate against the request still
    /// standing there, and a prepare answered with the older transaction
    /// fails the response check for a reason nobody can see. So Cancel
    /// keeps the prepared transaction and drops only this Mac's own mark,
    /// and the retry resumes the same reference: both proof receipts are
    /// already durable there, so no proof runs again and the trust
    /// completes on the answer. Once the responder has withdrawn the
    /// request nobody was polling, the same retry finds the transaction
    /// gone and prepares the same reference afresh, proof and all.
    private static func testCancelledWaitKeepsItsTransactionForTheRetry()
        throws
    {
        let withdrawnResponderReceipt = UUID(
            uuidString: "99999999-9999-4999-8999-999999999999")!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-trust-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let responderStore = TLProductStore(
            configurationURL: root.appendingPathComponent("responder.json"))
        let requesterStore = TLProductStore(
            configurationURL: root.appendingPathComponent("requester.json"))
        let transaction = loopbackTransaction()
        let now = transaction.createdAt
        let reference = transactionReference(transaction)
        let context = loopbackContext()
        let route = loopbackRoute(transaction)
        let firstSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_250, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let secondSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_251, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let sessions = RotorFSTrustWorkflowBox(
            [firstSession, secondSession])
        let starts = RotorFSTrustWorkflowBox(0)
        let proofs = RotorFSTrustWorkflowBox(0)
        let coordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: responderStore,
            system: RotorFSPeerProofHelperSystem(
                runClient: { _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                },
                startServer: { _ in
                    starts.withLock { $0 += 1 }
                    guard let next = sessions.withLock({ value in
                        value.isEmpty ? nil : value.removeFirst()
                    }) else {
                        throw RotorFSPeerPhysicalProofError.helperFailure(
                            "the fixture has no further proof session")
                    }
                    return next
                }))
        defer { coordinator.cancel(reference) }
        let responder = try lostPrepareService(
            store: responderStore, coordinator: coordinator)
        let transport = RotorFSLostPrepareTransport(
            handler: responder.handler, context: context,
            dropPrepareResponse: false)
        let client = RotorFSPeerControlClient(transport: transport)

        var pending = try requesterStore.preparePeerTrustTransaction(
            transaction, routeHint: route, at: now,
            beforeCommit: {}).transaction
        let preparation = try resumeLostPrepare(
            client: client, transaction: pending)
        pending = preparation.transaction
        let receipt = try RotorFSPeerTrustWorkflowPolicy
            .requesterPreparationReceipt(
                for: pending, prepared: preparation.prepared,
                beforeProof: { proofs.withLock { $0 += 1 } },
                prove: { _ in
                    firstSession.complete(with: RotorFSPeerProofHelperReceipt(
                        peerFingerprint: transaction.localFingerprint.rawValue,
                        reference: reference,
                        challenge: transaction.physicalProofChallenge,
                        receiptID: remoteReceipt))
                    return RotorFSPeerPhysicalProofReceipt(
                        transactionID: transactionID, trustID: trustID,
                        peerCertificateFingerprint:
                            transaction.peerFingerprint.rawValue,
                        receiptID: localReceipt)
                })
        pending.localPreparationReceipt = receipt.receiptID
        pending = try requesterStore.upsertPeerTrustTransaction(
            pending, beforeCommit: {})
        // Completing the fixture wakes the proof worker; status polls do
        // not wait for it. Require durable publication before inspecting it.
        try coordinator.synchronize(reference, expiresAt: transaction.expiresAt)
        let asked = try client.status(reference)
        _ = try requesterStore.markPeerTrustAwaitingRemoteApproval(id: trustID)
        try check(
            asked.awaitingApproval &&
                asked.responderPreparationReceipt == remoteReceipt &&
                proofs.get() == 1 && starts.get() == 1,
            "the responder did not hold a proved request for its own Mac")

        // Cancel. Nothing durable is written but this Mac's own mark,
        // which goes: the epoch reads as the unfinished transaction
        // nobody is waiting on, which is the one the card offers again.
        _ = try requesterStore.clearPeerTrustAwaitingRemoteApproval(
            id: trustID)
        let cancelled = try requesterStore.load()
        guard let keptTransaction = cancelled.peerTrustTransactions.first,
              let keptPeer = cancelled.peerTrusts.first else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "Cancel threw away the transaction the responder still holds")
        }
        try check(
            cancelled.peerTrustTransactions.count == 1 &&
                keptTransaction.transactionID == transactionID &&
                keptTransaction.localPreparationReceipt == localReceipt &&
                !keptTransaction.hasActivationCommitment &&
                keptPeer.state == .prepared &&
                RotorFSTrustedPeer(
                    keptPeer, transactions: cancelled.peerTrustTransactions)
                    .pendingApproval == nil,
            "Cancel did not leave a resumable epoch nobody is waiting on")

        // The retry inside the responder's withdrawal window resumes that
        // transaction. Both receipts are durable there, so the prepare is
        // not sent again and no second proof runs.
        let resumed = try resumeLostPrepare(
            client: client, transaction: keptTransaction)
        let resumedReceipt = try RotorFSPeerTrustWorkflowPolicy
            .requesterPreparationReceipt(
                for: resumed.transaction, prepared: resumed.prepared,
                beforeProof: { proofs.withLock { $0 += 1 } },
                prove: { _ in
                    throw RotorFSTrustWorkflowTestFailure(
                        description: "the resumed transaction proved the link a second time")
                })
        try check(
            resumed.action == .prepareOrResume && resumed.prepared == nil &&
                resumed.transaction.transactionID == transactionID &&
                resumed.transaction.remotePreparationReceipt ==
                    remoteReceipt &&
                resumedReceipt.receiptID == localReceipt &&
                proofs.get() == 1 && starts.get() == 1 &&
                resumed.remoteState?.awaitingApproval == true,
            "the retry did not resume the same request the responder is still asking about")

        // Cancelled again, and this time nobody polls: the responder
        // withdraws the request, which is the answer the next retry
        // reads.
        _ = try requesterStore.clearPeerTrustAwaitingRemoteApproval(
            id: trustID)
        responder.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(-100))
        responder.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        try check(
            try responderStore.load().peerTrusts.isEmpty &&
                responderStore.load().peerTrustTransactions.isEmpty,
            "the responder kept a request nobody was asking after")

        let afterWithdrawal = try resumeLostPrepare(
            client: client, transaction: keptTransaction)
        let rebuiltReceipt = try RotorFSPeerTrustWorkflowPolicy
            .requesterPreparationReceipt(
                for: afterWithdrawal.transaction,
                prepared: afterWithdrawal.prepared,
                beforeProof: { proofs.withLock { $0 += 1 } },
                prove: { descriptor in
                    secondSession.complete(with: RotorFSPeerProofHelperReceipt(
                        peerFingerprint: transaction.localFingerprint.rawValue,
                        reference: reference,
                        challenge: transaction.physicalProofChallenge,
                        receiptID: withdrawnResponderReceipt))
                    try check(
                        descriptor.port == 43_251,
                        "the fresh attempt proved against the withdrawn request's helper")
                    return RotorFSPeerPhysicalProofReceipt(
                        transactionID: transactionID, trustID: trustID,
                        peerCertificateFingerprint:
                            transaction.peerFingerprint.rawValue,
                        receiptID: localReceipt)
                })
        // The replacement helper publishes on the same asynchronous path.
        try coordinator.synchronize(reference, expiresAt: transaction.expiresAt)
        let reasked = try client.status(reference)
        var committing = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            afterWithdrawal.transaction, with: reasked)
        try check(
            afterWithdrawal.prepared?.physicalProof.port == 43_251 &&
                starts.get() == 2 && proofs.get() == 2 &&
                rebuiltReceipt.receiptID == localReceipt &&
                reasked.awaitingApproval &&
                committing.remotePreparationReceipt ==
                    withdrawnResponderReceipt,
            "the retry after a withdrawal did not prepare and prove the request again")

        // And the answer completes it, on the transaction this Mac has
        // held since the first attempt.
        _ = try requesterStore.markPeerTrustAwaitingRemoteApproval(id: trustID)
        _ = try responder.approvePendingTrust(trustID: trustID)
        committing.localActivationCommitment = localCommitment
        committing = try requesterStore.upsertPeerTrustTransaction(
            committing, beforeCommit: {})
        let committed = try client.commit(RotorFSPeerControlCommitRequest(
            reference: reference, physicalProofReceipt: rebuiltReceipt,
            requesterActivationCommitment: localCommitment))
        try check(
            try responderStore.peerTrust(id: trustID).approval == nil &&
                committed.phase == .committed &&
                committed.transactionID == transactionID &&
                committed.requesterPreparationReceipt == localReceipt &&
                requesterStore.load().peerTrustTransactions.count == 1,
            "the cancelled and retried attempt did not complete on one transaction")
    }

    /// Cancel does not always land between two polls. A Cancel pressed
    /// while a status poll is failing — the connection the transaction
    /// holds ended and its replacement answers no better, or the other
    /// Mac is briefly unreachable — leaves the wait through the error
    /// rather than through the branch that reads the Cancel, and the
    /// mark that says this Mac is waiting would stay on the epoch: the
    /// card would read Waiting for that Mac, with Retry disabled, for the
    /// transaction's full five minutes, over a wait nobody is keeping.
    /// So a wait that ends in an error ends the mark with it, and the row
    /// reads Trust incomplete with Connect… again, exactly as a Cancel
    /// between two polls leaves it. Everything else stays: the prepared
    /// transaction carries no activation commitment, so a retry resumes
    /// it and the ordinary expiry sweeps it if nobody does. The mark of
    /// the Mac being asked is another matter — it is the commit gate
    /// there, and never this wait's to clear.
    private static func testCancelDuringAFailingPollEndsTheWait() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-trust-failing-poll-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        var transaction = loopbackTransaction(
            localPreparationReceipt: localReceipt,
            remotePreparationReceipt: remoteReceipt)
        let now = transaction.createdAt
        let reference = transactionReference(transaction)
        let route = loopbackRoute(transaction)
        /// The epoch as one of the two Macs holds it while the question
        /// stands: this Mac waiting for the other, or the other Mac's own
        /// gate on the answer it still owes.
        func waiting(
            _ name: String, askedHere: Bool = false
        ) throws -> TLProductStore {
            let store = TLProductStore(
                configurationURL: root.appendingPathComponent(
                    "\(name).json"))
            _ = try store.preparePeerTrustTransaction(
                transaction, routeHint: route, at: now,
                approval: askedHere ? .awaitingLocalApproval : nil,
                beforeCommit: {})
            if !askedHere {
                _ = try store.markPeerTrustAwaitingRemoteApproval(
                    id: trustID, at: now)
            }
            return store
        }
        func failingWait(on store: TLProductStore) throws {
            let service = RotorFSPeerTrustService(
                store: store, control: RotorFSUnreachedTrustControl(),
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in }, revoke: { _ in }),
                proofProvider: {
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                },
                localName: { "MacBook" }, stopRequested: { true })
            let client = try RotorFSPeerTrustTransactionClient(connect: {
                RotorFSPeerControlClient(
                    transport: RotorFSUnansweredPollTransport())
            })
            defer { client.cancel() }
            do {
                _ = try service.awaitPeerTrustApproval(
                    client: client, reference: reference,
                    transaction: transaction)
            } catch is RotorFSTrustWorkflowTestFailure {
                throw RotorFSTrustWorkflowTestFailure(
                    description: "the failing wait reached the runtime")
            } catch {
                return
            }
            throw RotorFSTrustWorkflowTestFailure(
                description: "a wait whose every poll failed returned an answer")
        }

        // Cancel while the poll itself is failing: the mark goes, and
        // everything a retry resumes stays.
        let cancelled = try waiting("cancelled")
        try failingWait(on: cancelled)
        let kept = try cancelled.load()
        try check(
            kept.peerTrusts.first?.approval == nil &&
                kept.peerTrusts.first?.state == .prepared &&
                kept.peerTrustTransactions.first?.transactionID ==
                    transactionID &&
                kept.peerTrustTransactions.first?
                    .localPreparationReceipt == localReceipt &&
                kept.peerTrustTransactions.first?
                    .hasActivationCommitment == false &&
                RotorFSTrustedPeer(
                    kept.peerTrusts[0],
                    transactions: kept.peerTrustTransactions)
                    .pendingApproval == nil,
            "a Cancel that landed on a failing poll left the row waiting")

        // The mark of the Mac being asked is the commit gate there, and
        // is never cleared from here.
        let asked = try waiting("asked", askedHere: true)
        try failingWait(on: asked)
        try check(
            try asked.peerTrust(id: trustID).approval ==
                .awaitingLocalApproval &&
                asked.load().peerTrustTransactions.count == 1,
            "the failing wait cleared the answer this Mac still owes")

        // An epoch that became active while the poll was failing is
        // left exactly as the commit left it.
        let committing = try waiting("committing")
        transaction.localActivationCommitment = localCommitment
        transaction.remoteActivationCommitment = remoteCommitment
        _ = try committing.commitPeerTrustActivation(
            transaction, at: now.addingTimeInterval(1), beforeCommit: {})
        _ = try committing.resolvePeerTrustActivation(
            transactionID: transactionID, trustID: trustID,
            at: now.addingTimeInterval(2))
        try failingWait(on: committing)
        try check(
            try committing.peerTrust(id: trustID).state == .active &&
                committing.peerTrust(id: trustID).approval == nil &&
                committing.load().peerTrustTransactions.count == 1,
            "the failing wait disturbed an epoch that had become active")
    }

    /// The wait for a person's answer outlives one control session. A
    /// responder serves a bounded number of requests on an accepted
    /// connection and then ends it, and a wait paced for a person spends
    /// that budget in under a minute: a transaction holding one connection
    /// would be answering polls with a dead transport by the time the
    /// person presses Trust, and would write its commit into a session
    /// that no longer exists — an uncertain mutation whose recovery reads
    /// a remote transaction still prepared and refuses the trust just
    /// granted. So the transaction's client renews its connection under
    /// the wait, and the commit that follows the answer lands.
    private static func testTrustWaitOutlivesOneControlSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-trust-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("responder.json"))
        let transaction = loopbackTransaction()
        let reference = transactionReference(transaction)
        let context = loopbackContext()
        let starts = RotorFSTrustWorkflowBox(0)
        let proofSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_231, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let coordinator = proofCoordinator(
            store: store, session: proofSession, starts: starts)
        defer { coordinator.cancel(reference) }
        let responder = try lostPrepareService(
            store: store, coordinator: coordinator)
        let prepareRequest = RotorFSPeerControlPrepareRequest(
            transactionID: transaction.transactionID,
            proposedTrustID: transaction.trustID,
            requesterName: transaction.localName,
            requesterFingerprint: transaction.localFingerprint.rawValue,
            responderName: transaction.peerName,
            responderFingerprint: transaction.peerFingerprint.rawValue,
            requesterBridgeMemberLinkLayerAddresses: ["36:a0:02:0c:0d:40"],
            physicalAddress: transaction.physicalAddress,
            physicalProofChallenge: transaction.physicalProofChallenge,
            createdAt: transaction.createdAt,
            expiresAt: transaction.expiresAt)
        func connection() -> RotorFSIngressLoopbackTransport {
            RotorFSIngressLoopbackTransport(
                handler: responder.handler, context: context)
        }

        // The limit the wait runs into is the responder's own: one
        // session answers what it answers, and then there is nothing on
        // the other end of the connection.
        let oneSession = RotorFSPeerControlClient(transport: connection())
        _ = try oneSession.prepare(prepareRequest)
        proofSession.complete(with: RotorFSPeerProofHelperReceipt(
            peerFingerprint: transaction.localFingerprint.rawValue,
            reference: reference,
            challenge: transaction.physicalProofChallenge,
            receiptID: remoteReceipt))
        // The proof worker saves the receipt on its own queue; the polls
        // below read it, and none of them waits for it.
        try coordinator.synchronize(reference, expiresAt: transaction.expiresAt)
        var served = 1
        do {
            for _ in 0..<(RotorFSPeerControlConstants
                .maximumRequestsPerSession + 8) {
                _ = try oneSession.status(reference)
                served += 1
            }
            throw RotorFSTrustWorkflowTestFailure(
                description: "one control session served an unbounded wait")
        } catch let error as RotorFSPeerControlClientError {
            try check(
                error == .unexpectedEnd &&
                    served == RotorFSPeerControlConstants
                        .maximumRequestsPerSession,
                "the responder did not end the session on its request limit")
        }
        oneSession.cancel()

        // The same wait over the transaction's own client, which renews
        // the connection under it. The request is still being asked all
        // the way through, and the answer, when it comes, is committed.
        let connections = RotorFSTrustWorkflowBox(0)
        let client = try RotorFSPeerTrustTransactionClient {
            connections.withLock { $0 += 1 }
            return RotorFSPeerControlClient(transport: connection())
        }
        defer { client.cancel() }
        var polled = try client.status(reference)
        for _ in 0..<(RotorFSPeerControlConstants
            .maximumRequestsPerSession + 8) {
            polled = try client.status(reference)
        }
        try check(
            polled.awaitingApproval && polled.phase == .prepared &&
                polled.responderPreparationReceipt == remoteReceipt &&
                client.connections >= 2 &&
                client.connections == connections.get(),
            "the wait either lost the request or never renewed its connection")

        // Trust, on the far Mac.
        _ = try responder.approvePendingTrust(trustID: trustID)
        let answered = try client.status(reference)
        let committed = try client.commit(RotorFSPeerControlCommitRequest(
            reference: reference,
            physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                transactionID: transaction.transactionID,
                trustID: transaction.trustID,
                peerCertificateFingerprint:
                    transaction.peerFingerprint.rawValue,
                receiptID: localReceipt),
            requesterActivationCommitment: localCommitment))
        try check(
            !answered.awaitingApproval &&
                committed.phase == .committed &&
                committed.requesterActivationCommitment == localCommitment &&
                (try store.peerTrust(id: trustID)).state ==
                    .activePendingConfirmation,
            "the commit after the answer did not reach a live connection")

        // The head runs the transaction over that client, with a budget
        // under the responder's own.
        try check(
            RotorFSPeerTrustTransactionClient.requestsPerConnection <
                RotorFSPeerControlConstants.maximumRequestsPerSession,
            "the renewing connection's budget is not under the responder's own")
    }

    /// Remove Trust keeps a revoked epoch's connection while its volume is
    /// still mounted, and that leftover endpoint is what makes a new trust
    /// to the same Mac fail inside the RDMA proof helper. The trust
    /// head refuses it first, and names the volume; an active epoch's
    /// mounted volume is the ordinary resume and must stay allowed.
    private static func testRetrustRefusedWhileRevokedVolumeMounted() throws {
        let revokedTrustID = UUID(
            uuidString: "aaaaaaa1-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let activeTrustID = UUID(
            uuidString: "aaaaaaa2-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let revokedConnectionID = UUID(
            uuidString: "bbbbbbb1-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let activeConnectionID = UUID(
            uuidString: "bbbbbbb2-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        func connection(
            _ id: UUID, trustID: UUID, name: String
        ) -> TLRemoteMountDefinition {
            TLRemoteMountDefinition(
                id: id, peerTrustID: trustID, remoteShareID: shareID,
                cachedPeerName: "Mac Studio", cachedShareName: name,
                cachedPort: 19_820, cachedAccess: .readWrite,
                catalogObservedAt: createdAt)
        }
        func configuration(
            revokedState: TLPeerTrustState
        ) -> TLProductConfiguration {
            TLProductConfiguration(
                connections: [
                    connection(
                        revokedConnectionID, trustID: revokedTrustID,
                        name: "media"),
                    connection(
                        activeConnectionID, trustID: activeTrustID,
                        name: "Projects"),
                ],
                peerTrusts: [
                    TLPeerTrust(
                        id: revokedTrustID, fingerprint: fingerprint("b"),
                        displayName: "Mac Studio", state: revokedState,
                        createdAt: createdAt),
                    TLPeerTrust(
                        id: activeTrustID, fingerprint: fingerprint("c"),
                        displayName: "MacBook Pro", state: .active,
                        createdAt: createdAt),
                ])
        }
        func mounts(_ mounted: Set<UUID>) -> (UUID) -> TLMountTable {
            { id in
                guard mounted.contains(id) else { return .records([]) }
                return .records([
                    TLMountRecord(
                        source: "rotorfs://connection/\(id.uuidString.lowercased())",
                        fileSystemType: "rotorfs",
                        mountPoint: "/Volumes/media"),
                ])
            }
        }
        func refusal(
            _ configuration: TLProductConfiguration,
            _ peerFingerprint: TLSPKIFingerprint,
            _ mounted: Set<UUID>
        ) -> Error? {
            do {
                try TLPeerTrustVolumeFence.requirePreviousVolumeEjected(
                    in: configuration, peerFingerprint: peerFingerprint,
                    mounts: mounts(mounted))
                return nil
            } catch {
                return error
            }
        }
        let mountedRefusal = refusal(
            configuration(revokedState: .revoked), fingerprint("b"),
            [revokedConnectionID]) as? RotorFSPeerTrustPreviousVolumeMounted
        try check(
            mountedRefusal?.volumeName == "media" &&
                mountedRefusal?.localizedDescription ==
                "\u{201C}media\u{201D} is still mounted from the previous pairing.",
            "a re-trust was allowed while the revoked epoch's volume was still mounted")
        try check(
            mountedRefusal?.recoverySuggestion ==
                "Eject it in Finder, then pair again.",
            "the refusal did not tell the user to eject")
        try check(
            refusal(
                configuration(revokedState: .revoked), fingerprint("b"),
                []) == nil,
            "an ejected previous volume still blocked the re-trust")
        try check(
            refusal(
                configuration(revokedState: .revoked), fingerprint("c"),
                [activeConnectionID]) == nil,
            "an active epoch's mounted volume blocked its own resume")
        try check(
            refusal(
                configuration(revokedState: .revoked), fingerprint("b"),
                [activeConnectionID]) == nil,
            "another Mac's mounted volume blocked this trust")
        try check(
            refusal(
                configuration(revokedState: .revoking), fingerprint("b"),
                [revokedConnectionID])
                as? RotorFSPeerTrustPreviousVolumeMounted != nil,
            "a revoking epoch's mounted volume did not block the re-trust")
        // Two Macs, each with a revoked epoch still holding a mounted
        // volume. The refusal names the volume of the Mac being trusted,
        // whichever connection the store holds first, and the other Mac's
        // leftover volume is not this trust's to wait on.
        let otherRevokedTrustID = UUID(
            uuidString: "aaaaaaa4-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let otherRevokedConnectionID = UUID(
            uuidString: "bbbbbbb3-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let bothRevoked = TLProductConfiguration(
            connections: [
                connection(
                    otherRevokedConnectionID, trustID: otherRevokedTrustID,
                    name: "Archive"),
                connection(
                    revokedConnectionID, trustID: revokedTrustID,
                    name: "media"),
            ],
            peerTrusts: [
                TLPeerTrust(
                    id: otherRevokedTrustID, fingerprint: fingerprint("d"),
                    displayName: "iMac", state: .revoked,
                    createdAt: createdAt),
                TLPeerTrust(
                    id: revokedTrustID, fingerprint: fingerprint("b"),
                    displayName: "Mac Studio", state: .revoked,
                    createdAt: createdAt),
            ])
        try check(
            (refusal(
                bothRevoked, fingerprint("b"),
                [revokedConnectionID, otherRevokedConnectionID])
                as? RotorFSPeerTrustPreviousVolumeMounted)?.volumeName ==
                "media" &&
                refusal(
                    bothRevoked, fingerprint("b"),
                    [otherRevokedConnectionID]) == nil,
            "the refusal named another Mac's revoked volume, or waited on one this trust does not own")
        // A Mac this Mac already trusts, whose older revoked epoch still
        // holds a mounted volume. The head reuses the active epoch and
        // runs no proof there, so the refusal the proof needs must let
        // that Trust — a retry, or a resume — through; with the active
        // epoch gone the same fixture is a new epoch again, and refused.
        let resumedTrustID = UUID(
            uuidString: "aaaaaaa3-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        func sameMac(
            _ epochs: [(id: UUID, state: TLPeerTrustState)]
        ) -> TLProductConfiguration {
            TLProductConfiguration(
                connections: [
                    connection(
                        revokedConnectionID, trustID: revokedTrustID,
                        name: "media"),
                ],
                peerTrusts: epochs.map {
                    TLPeerTrust(
                        id: $0.id, fingerprint: fingerprint("b"),
                        displayName: "Mac Studio", state: $0.state,
                        createdAt: createdAt)
                })
        }
        try check(
            refusal(
                sameMac([
                    (revokedTrustID, .revoked), (resumedTrustID, .active),
                ]),
                fingerprint("b"), [revokedConnectionID]) == nil,
            "a Mac this Mac already trusts could not be trusted again while an older revoked epoch's volume was mounted")
        try check(
            refusal(
                sameMac([(revokedTrustID, .revoked)]),
                fingerprint("b"), [revokedConnectionID])
                as? RotorFSPeerTrustPreviousVolumeMounted != nil,
            "a new epoch to the same Mac was allowed while the revoked epoch's volume was still mounted")
        // A table RotorFS could not read is never an absence, so it fails
        // the verb instead of letting the trust reach the proof.
        var unreadableError: Error?
        do {
            try TLPeerTrustVolumeFence.requirePreviousVolumeEjected(
                in: configuration(revokedState: .revoked),
                peerFingerprint: fingerprint("b"),
                mounts: { _ in
                    .unavailable("Could not inspect mounted folders: fixture")
                })
        } catch {
            unreadableError = error
        }
        try check(
            unreadableError as? RotorFSPeerTrustPreviousVolumeMounted == nil &&
                (unreadableError as? TLProductError)?.localizedDescription
                    .contains("fixture") == true,
            "an unreadable mount table let the trust reach the proof")
    }

    /// A Thunderbolt check this Mac could not start or validate is the
    /// only proof failure answered with a fresh start of the background
    /// service: the cable has nothing to do with it. A check that ran and
    /// reported why it failed keeps its own sentence and points at the
    /// cable. Neither names a build, a helper or a restart of the Mac.
    private static func testProofRecoveryRestartsTheServiceOnlyWhenTheCheckNeverRan() throws {
        let restart =
            "Try again in a few minutes. If it still fails, turn RotorFS off and on in System Settings → General → Login Items & Extensions."
        let retry =
            "Try again. If it keeps failing, check the Thunderbolt cable between the two computers."
        func mapped(_ error: Error) -> RotorFSCommandError {
            RotorFSPeerCatalogService.commandError(error, step: "peer_trust")
        }
        let providerMissing = mapped(
            RotorFSPeerPhysicalProofError.providerUnavailable)
        try check(
            providerMissing.code == "physical_proof_provider_unavailable" &&
                providerMissing.recovery == restart,
            "a check that never ran stopped asking for a fresh start of the service")
        let helperMissing = mapped(
            RotorFSPeerPhysicalProofError.helperUnavailable(
                "fixture"))
        try check(
            helperMissing.code == "physical_proof_helper_unavailable" &&
                helperMissing.recovery == restart,
            "a check that could not start stopped asking for a fresh start of the service")
        let helperRan = mapped(
            RotorFSPeerPhysicalProofError.helperFailure(
                RotorFSPeerProofProcessSystem.diagnostic(
                    status: 1, detail: "the peer endpoint exchange failed")))
        try check(
            helperRan.code == "physical_proof_helper_failed" &&
                helperRan.message.hasPrefix(
                    "The Thunderbolt check with the other Mac failed: ") &&
                helperRan.message ==
                    "The Thunderbolt check with the other Mac failed: it stopped with error 1: the peer endpoint exchange failed" &&
                helperRan.recovery == retry,
            "a check that ran and failed was not pointed at the cable")
        let others = [
            RotorFSPeerPhysicalProofError.providerUnavailable,
            .helperUnavailable("fixture"), .invalidReceipt("fixture"),
            .helperFailure("fixture"), .coordinatorUnavailable("fixture"),
        ].map(mapped)
        try check(
            mapped(RotorFSPeerPhysicalProofError.invalidReceipt("fixture"))
                .recovery == retry &&
                mapped(
                    RotorFSPeerPhysicalProofError.coordinatorUnavailable(
                        "fixture")).recovery == retry &&
                others.allSatisfy {
                    !$0.recovery.contains("build") &&
                        !$0.recovery.contains("restart this Mac") &&
                        !$0.message.contains("build") &&
                        !$0.message.contains("RDMA")
                },
            "a Thunderbolt check failure names a build or the RDMA proof")
        let refused = mapped(
            RotorFSPeerTrustPreviousVolumeMounted(volumeName: "media"))
        try check(
            refused.code == "peer_trust_volume_mounted" &&
                refused.step == "peer_trust" &&
                refused.message ==
                "\u{201C}media\u{201D} is still mounted from the previous pairing." &&
                refused.recovery == "Eject it in Finder, then pair again.",
            "the mounted-volume refusal lost its own code or copy")
        // Every helper that never ran is tagged as one in the hosted proof
        // system: the first proof error after the place a helper is started
        // is the one for a check that could not start.
        let hostedChunks = try source("Agent/RotorFSHostedProofSystem.swift")
            .components(
                separatedBy: "private static func presentingHostFailures")
        try check(
            hostedChunks.count == 2 &&
                hostedChunks.dropFirst().allSatisfy { chunk in
                    guard let tag = chunk.range(
                        of: "RotorFSPeerPhysicalProofError.") else {
                        return false
                    }
                    return chunk[tag.upperBound...]
                        .hasPrefix("helperUnavailable(")
                },
            "a proof helper that could not start is still reported as a helper that ran")
    }

    /// A trust request pairs over the link its sheet showed: the port the
    /// sheet named, the one link a sheet showed by naming none, or, for a
    /// request no sheet made, the card the scan presents. Each answers for
    /// its own request, so the three cannot trade places, and both
    /// refusals reach the sheet in its own words.
    private static func testTrustLinkExpectation() throws {
        func card(on port: String?, links: Int) -> RotorFSPhysicalPeer {
            RotorFSPhysicalPeer(
                discoveryID: UUID(), displayName: "Studio",
                hostName: "peer-a.local", address: "10.0.20.1",
                identityFingerprint: fingerprint("b").rawValue,
                controlPort: RotorFSPeerControlConstants.controlPort,
                protocolVersion: RotorFSPeerControlConstants.version,
                bridgeMember: port, rdmaDevice: "rdma_en7",
                mappingState: .ready, disabledReason: nil,
                linkCount: links)
        }
        func refusal(
            _ expectation: RotorFSTrustLinkExpectation,
            _ card: RotorFSPhysicalPeer
        ) throws -> RotorFSPeerControlClientError? {
            do {
                try RotorFSPeerTrustWorkflowPolicy.requireExpectedLink(
                    expectation, on: card)
                return nil
            } catch let error as RotorFSPeerControlClientError {
                return error
            }
        }
        let portGone = RotorFSPeerCatalogService.requestedPortGone
        let secondLink = RotorFSPeerCatalogService.secondLinkAppeared
        try check(
            RotorFSPeerTrustWorkflowPolicy.preferredPort(
                for: .named("en7")) == "en7" &&
                RotorFSPeerTrustWorkflowPolicy.preferredPort(
                    for: .single) == nil &&
                RotorFSPeerTrustWorkflowPolicy.preferredPort(
                    for: .any) == nil,
            "the scan is asked for a port the request did not name")
        try check(
            try refusal(.named("en7"), card(on: "en7", links: 2)) == nil &&
                (try refusal(.named("en7"), card(on: "en8", links: 1))) ==
                    portGone &&
                (try refusal(.named("en7"), card(on: nil, links: 1))) ==
                    portGone,
            "a named port is refused for a card that left it, and only for that")
        try check(
            try refusal(.single, card(on: "en8", links: 1)) == nil &&
                (try refusal(.single, card(on: "en7", links: 2))) ==
                    secondLink,
            "a sheet that showed one link is refused for a second one, and only for that")
        try check(
            try refusal(.any, card(on: "en8", links: 2)) == nil &&
                (try refusal(.any, card(on: nil, links: 1))) == nil,
            "a request no sheet made refused the card the scan presents")
        // Both refusals are the reader's, so each is said in the sheet's
        // words and each recovery says what Retry does.
        let portGoneError = RotorFSPeerCatalogService.commandError(
            portGone, step: "peer_trust")
        let secondLinkError = RotorFSPeerCatalogService.commandError(
            secondLink, step: "peer_trust")
        try check(
            portGoneError.code == "peer_mapping_disabled" &&
                portGoneError.step == "peer_trust" &&
                portGoneError.message ==
                    "The link this sheet named is no longer one this Mac can pair over." &&
                portGoneError.recovery ==
                    "Try again. The next attempt pairs over the link this Mac has to that Mac now.",
            "the refused link does not reach the sheet in its own words")
        try check(
            secondLinkError.code == "peer_mapping_disabled" &&
                secondLinkError.step == "peer_trust" &&
                secondLinkError.message ==
                    "A second link to this Mac appeared while the sheet was open." &&
                secondLinkError.recovery ==
                    "Try again. The sheet then says which link the pairing runs over.",
            "the second link that appeared under the sheet does not reach it in its own words")
    }

    /// The trust verbs need a Keychain identity, a DNS-SD peer and a live
    /// TLS session, so the order of their steps is pinned by text. The
    /// head every trust verb shares asks the scan for the link its request
    /// expected and refuses a card that is not that link, refuses a
    /// mounted previous volume, and only then opens its control client.
    /// It is cancellable before its first durable write and guards that
    /// write itself, waits for the other Mac's answer before it mints its
    /// activation commitment, and records the authenticated contact, with
    /// the described hardware model, before it reconciles the runtime.
    /// It fetches no catalog: the trust-only verb does that after a
    /// cancellation checkpoint, and stops at the catalog it persists.
    private static func testTrustHeadOrder() throws {
        let trustService = try source("Product/RotorFSPeerTrustService.swift")
        let trustHead = slice(
            trustService, from: "func establishTrust(",
            through: "func resolvedTransactionState(")
        let headStep = missingInOrder(trustHead, [
            "port: RotorFSPeerTrustWorkflowPolicy.preferredPort( for: expectation))",
            "try RotorFSPeerTrustWorkflowPolicy.requireExpectedLink( expectation, on: physicalPeer)",
            "requirePreviousVolumeEjected(",
            "TLMountSafety.findExactMounts(connectionID:",
            "try RotorFSPeerTrustTransactionClient {",
            "RotorFSPeerControlClient(",
            "at: .beforeDurableCommit",
            "store.preparePeerTrustTransaction(",
            "beforeCommit: { try RotorFSPeerTrustWorkflowPolicy.checkCancellation( at: .beforeDurableCommit",
            "transaction = prepared.transaction",
            ".markPeerTrustAwaitingRemoteApproval(",
            "try awaitPeerTrustApproval(",
            ".clearPeerTrustAwaitingRemoteApproval(",
            "pendingTransaction.localActivationCommitment = UUID()",
            "client.commit(",
            "store.recordAuthenticatedPeerContact(",
            "hardwareModel: description.hardwareModel",
            "control.reconcilePeerTrust(",
        ])
        try check(
            headStep == nil && !trustHead.contains("client.catalog("),
            "the shared trust head lost a step, took one out of order, or fetches the catalog itself: \(headStep ?? "client.catalog(")")
        let trustOnly = slice(
            trustService, from: "func trustPeer(",
            through: "private struct EstablishedTrust")
        try check(
            missingInOrder(trustOnly, [
                "try establishTrust( discoveryID: discoveryID, expectation: expectation)",
                "at: .beforeCatalogRecord",
                "client.catalog(",
                "store.recordPeerCatalog(",
            ]) == nil &&
                !trustOnly.contains("prepareRemoteMount(") &&
                !trustOnly.contains("saveRemoteMount(") &&
                !trustOnly.contains("startConnection("),
            "the trust-only verb does not stop at the persisted catalog, or fetches it past a stop")
    }

    /// A repository source with every run of whitespace folded to one
    /// space, so a pin on its text survives a reindent.
    private static func source(_ relativePath: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        ).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The first of `landmarks` that `text` lacks, or whose first
    /// occurrence does not come after the landmark before it; nil when
    /// they all appear in that order. Each is read at its first
    /// occurrence, so an earlier copy of a step is that step taken early.
    private static func missingInOrder(
        _ text: String, _ landmarks: [String]
    ) -> String? {
        var previousEnd = text.startIndex
        for landmark in landmarks {
            guard let found = text.range(of: landmark),
                  found.lowerBound >= previousEnd else { return landmark }
            previousEnd = found.upperBound
        }
        return nil
    }

    private static func slice(
        _ value: String, from start: String, through end: String
    ) -> String {
        guard let startRange = value.range(of: start),
              let endRange = value.range(
                of: end, range: startRange.upperBound..<value.endIndex)
        else { return "" }
        return String(value[startRange.lowerBound..<endRange.lowerBound])
    }

    /// A connect session's FSClient request is owned to its terminal
    /// outcome: the session's wait for a healthy mount is bounded, but
    /// abandoning the request waits past every bounded budget, so a mount
    /// that completes late is still seen by the session that made it and
    /// never by nobody — abandoning returns it.
    private static func testInProcessMountOwnershipOutlivesBoundedWaits()
        throws
    {
        let outcome = DispatchSemaphore(value: 0)
        let mount = RotorFSConnectionInProcessMount {
            outcome.wait()
            return .success("/Volumes/Late")
        }
        guard mount.isRunning else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the late mount request is not running before its outcome")
        }
        let boundedWait = mount.waitForCompletion(timeoutSeconds: 0.05)
        guard !boundedWait.completed, !boundedWait.succeeded,
              mount.isRunning else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "a bounded wait claimed an outcome the mount has not reported")
        }
        let waiting = DispatchSemaphore(value: 0)
        mount.unboundedWaitTestObserver = { waiting.signal() }
        let abandoned = DispatchSemaphore(value: 0)
        let abandonedOutcome =
            RotorFSTrustWorkflowBox<Result<String, Error>?>(nil)
        DispatchQueue.global().async {
            let late = mount.abandon()
            abandonedOutcome.withLock { $0 = late }
            abandoned.signal()
        }
        // An abandon that starts a wait with no deadline returns only with
        // the outcome, which the test still holds; the timeout only guards
        // a hang.
        guard waiting.wait(timeout: .now() + .seconds(60)) == .success else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "abandoning did not start waiting for the mount's outcome within 60 seconds")
        }
        guard abandoned.wait(timeout: .now()) == .timedOut,
              mount.isRunning else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "abandoning released the mount request before its outcome")
        }
        outcome.signal()
        // Abandoning returns once the mount reports the outcome just
        // released; the timeout only guards a hang.
        guard abandoned.wait(timeout: .now() + .seconds(60)) == .success else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "abandoning did not return within 60 seconds of the late outcome")
        }
        guard case .success("/Volumes/Late")? = abandonedOutcome.get() else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "abandoning discarded the late volume instead of returning it")
        }
        let completed = mount.waitForCompletion(timeoutSeconds: 60)
        guard completed.completed, completed.succeeded, !mount.isRunning else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the late outcome is not visible to the session that owns the request")
        }
    }

    /// A session that gave up on its mount ends on the reason it gave up,
    /// unless fskitd's late answer is a volume after all: then it ends
    /// naming that volume, which nothing will serve, and the eject that
    /// removes it, where saying only that it stopped would leave the volume
    /// unexplained in Finder.
    private static func testAbandonedMountNamesALateVolume() throws {
        let stopped = TLProductError.system(
            "The connection was stopped while mounting.")
        let sentence = "\u{201C}Engineering\u{201D} finished mounting after the connection stopped waiting for it. Eject it in Finder, then connect again."
        let late = RotorFSConnectionInProcessMount {
            .success("/Volumes/Engineering")
        }
        let lateEnd = late.abandon(after: stopped, shareName: "Engineering")
        guard lateEnd.localizedDescription == sentence,
              RotorFSReportCode.matching(sentence)?.code == "RFS-426" else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "a late volume is not reported with its eject: \(lateEnd.localizedDescription)")
        }
        let failed = RotorFSConnectionInProcessMount {
            .failure(TLProductError.system("mount failed: the test mount failed"))
        }
        let failedEnd = failed.abandon(after: stopped, shareName: "Engineering")
        guard failedEnd.localizedDescription == stopped.localizedDescription
        else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "a mount that failed late replaced the reason the session gave up: \(failedEnd.localizedDescription)")
        }
    }

    /// A connection another session holds is the one failure a connect
    /// session reports with a status of its own, so the Agent can answer
    /// it with a wait rather than a read of the mount table. The session
    /// the Agent hosts ends that way having written nothing to its
    /// channel, because the lease is the first thing it takes.
    private static func testHeldConnectionLeaseEndsTheSessionBusy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-held-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        // The trust is revoked because a saved connection may name a
        // revoked epoch, and no activation transcript is needed for one:
        // the session is refused the lease before it reads the trust.
        let configurationURL = root.appendingPathComponent("config.json")
        let connectionID = UUID(
            uuidString: "ccccccc1-cccc-4ccc-8ccc-cccccccccccc")!
        try JSONEncoder().encode(TLProductConfiguration(
            connections: [
                TLRemoteMountDefinition(
                    id: connectionID, peerTrustID: trustID,
                    remoteShareID: shareID, cachedPeerName: "Mac Studio",
                    cachedShareName: "Projects", cachedPort: 19_820,
                    cachedAccess: .readWrite, catalogObservedAt: createdAt),
            ],
            peerTrusts: [
                TLPeerTrust(
                    id: trustID, fingerprint: fingerprint("c"),
                    displayName: "Mac Studio", state: .revoked,
                    createdAt: createdAt, activatedAt: createdAt,
                    revokedAt: createdAt),
            ])).write(to: configurationURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: configurationURL.path)
        // The session opens the default store, which `ROTORFS_CONFIG_HOME`
        // points here.
        let savedHome = ProcessInfo.processInfo
            .environment["ROTORFS_CONFIG_HOME"]
        setenv("ROTORFS_CONFIG_HOME", root.path, 1)
        defer {
            if let savedHome {
                setenv("ROTORFS_CONFIG_HOME", savedHome, 1)
            } else {
                unsetenv("ROTORFS_CONFIG_HOME")
            }
        }
        let holder = try TLProductStore(configurationURL: configurationURL)
            .acquireConnectionRuntimeLease(id: connectionID)
        defer { holder.release() }
        var channel = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &channel) == 0 else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "the test could not create the session's channel")
        }
        defer { Darwin.close(channel[0]) }
        let sentence = "This connection is already active or changing."
        let result = RotorFSConnectionSession.runHosted(
            connectionID: connectionID, resumingSessionDirectory: nil,
            resumingShardingPolicy: nil, channelDescriptor: channel[1],
            stopRequested: { false },
            routeProbe: TLShareRouteProbeRunner { _, _ in
                throw TLProductError.system(
                    "This test probes no route.")
            },
            links: TLAgentLinks { _ in (ENOTSUP, RotorFSLinkAttachment()) },
            diagnostic: { _ in }, discoveryDiagnostic: { _ in })
        // The session's end closes with the session, as the Agent's runtime
        // closes it, so a read that finds nothing finds the channel's end.
        Darwin.close(channel[1])
        var byte: UInt8 = 0
        let written = Darwin.read(channel[0], &byte, 1)
        guard result.status == RotorFSSessionExitStatus.busy,
              result.detail == sentence, written == 0,
              RotorFSConnectionSession.exitStatus(
                for: TLProductError.system(sentence)) ==
                RotorFSSessionExitStatus.failed else {
            throw RotorFSTrustWorkflowTestFailure(
                description: "a hosted session refused the lease did not end busy having written nothing, or another failure ends busy: status \(result.status), \(result.detail ?? "no detail"), \(written) bytes")
        }
    }

    private static func testLostPrepareReplyRetriesAfterStatus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-lost-prepare-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let transaction = loopbackTransaction(lifetime: 60)
        let createdAt = transaction.createdAt
        let reference = transactionReference(transaction)
        let context = loopbackContext()

        let liveStarts = RotorFSTrustWorkflowBox(0)
        let liveSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_210, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let liveCoordinator = proofCoordinator(
            store: store, session: liveSession, starts: liveStarts)
        let liveService = try lostPrepareService(
            store: store, coordinator: liveCoordinator)
        let droppedTransport = RotorFSLostPrepareTransport(
            handler: liveService.handler, context: context,
            dropPrepareResponse: true)
        do {
            _ = try resumeLostPrepare(
                client: RotorFSPeerControlClient(
                    transport: droppedTransport),
                transaction: transaction)
            throw RotorFSTrustWorkflowTestFailure(
                description: "the prepare response was not lost")
        } catch let error as RotorFSPeerControlClientError {
            try check(
                error == .unexpectedEnd,
                "the lost prepare response returned the wrong client error")
        }
        try check(
            droppedTransport.operations == [.status, .prepare] &&
                liveStarts.get() == 1 &&
                store.load().peerTrustTransactions.count == 1,
            "the first status-before-prepare attempt did not become durable")

        let liveRetryTransport = RotorFSLostPrepareTransport(
            handler: liveService.handler, context: context,
            dropPrepareResponse: false)
        let liveRetry = try resumeLostPrepare(
            client: RotorFSPeerControlClient(
                transport: liveRetryTransport),
            transaction: transaction)
        try check(
            liveRetry.action == .prepareOrResume &&
                liveRetry.prepared?.physicalProof.port == 43_210 &&
                liveRetryTransport.operations == [.status, .prepare] &&
                liveStarts.get() == 1,
            "a live lost prepare reply did not retry after nonblocking status")
        liveCoordinator.cancel(reference)

        let restartedStarts = RotorFSTrustWorkflowBox(0)
        let restartedSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_211, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let restartedCoordinator = proofCoordinator(
            store: store, session: restartedSession,
            starts: restartedStarts)
        let restartedService = try lostPrepareService(
            store: store, coordinator: restartedCoordinator)
        let restartedTransport = RotorFSLostPrepareTransport(
            handler: restartedService.handler, context: context,
            dropPrepareResponse: false)
        let restartedRetry = try resumeLostPrepare(
            client: RotorFSPeerControlClient(
                transport: restartedTransport),
            transaction: transaction)
        try check(
            restartedRetry.prepared?.physicalProof.port == 43_211 &&
                restartedTransport.operations == [.status, .prepare] &&
                restartedStarts.get() == 1,
            "a restarted responder did not rebuild the exact proof helper")
        restartedCoordinator.cancel(reference)

        let requesterStore = TLProductStore(
            configurationURL: root.appendingPathComponent("requester.json"))
        let requesterRoute = loopbackRoute(transaction)
        var durableRequester = try requesterStore.preparePeerTrustTransaction(
            transaction, routeHint: requesterRoute, at: createdAt,
            beforeCommit: {}).transaction
        durableRequester.localPreparationReceipt = localReceipt
        durableRequester = try requesterStore.upsertPeerTrustTransaction(
            durableRequester, beforeCommit: {})

        let halfPreparedStarts = RotorFSTrustWorkflowBox(0)
        let halfPreparedSession = RotorFSLostPrepareProofSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_212, reference: reference,
                challenge: transaction.physicalProofChallenge))
        let halfPreparedCoordinator = proofCoordinator(
            store: store, session: halfPreparedSession,
            starts: halfPreparedStarts)
        let halfPreparedService = try lostPrepareService(
            store: store, coordinator: halfPreparedCoordinator)
        let halfPreparedTransport = RotorFSLostPrepareTransport(
            handler: halfPreparedService.handler, context: context,
            dropPrepareResponse: false)
        let halfPreparedClient = RotorFSPeerControlClient(
            transport: halfPreparedTransport)
        let halfPreparedRetry = try resumeLostPrepare(
            client: halfPreparedClient,
            transaction: durableRequester)
        var cancelledProofRuns = 0
        do {
            _ = try RotorFSPeerTrustWorkflowPolicy
                .requesterPreparationReceipt(
                    for: halfPreparedRetry.transaction,
                    prepared: halfPreparedRetry.prepared,
                    beforeProof: {
                        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                            at: .beforeDurableCommit,
                            stopRequested: { true })
                    },
                    prove: { _ in
                        cancelledProofRuns += 1
                        throw RotorFSPeerPhysicalProofError.providerUnavailable
                    })
            throw RotorFSTrustWorkflowTestFailure(
                description: "cancellation after remote prepare did not stop")
        } catch is RotorFSTrustWorkflowTestFailure {
            throw RotorFSTrustWorkflowTestFailure(
                description: "cancellation after remote prepare did not stop")
        } catch {
            try check(
                cancelledProofRuns == 0 &&
                    error.localizedDescription.contains("cancelled"),
                "cancellation after remote prepare started physical proof")
        }
        let regeneratedRequesterReceipt = UUID(
            uuidString: "77777777-7777-4777-8777-777777777777")!
        var proofRuns = 0
        let retainedRequesterReceipt = try RotorFSPeerTrustWorkflowPolicy
            .requesterPreparationReceipt(
                for: halfPreparedRetry.transaction,
                prepared: halfPreparedRetry.prepared,
                beforeProof: { proofRuns += 1 },
                prove: { descriptor in
                    try check(
                        descriptor.port == 43_212 &&
                            descriptor.transactionID == transactionID &&
                            descriptor.challenge ==
                                transaction.physicalProofChallenge,
                        "the half-prepared retry changed the proof descriptor")
                    halfPreparedSession.complete(with:
                        RotorFSPeerProofHelperReceipt(
                            peerFingerprint:
                                transaction.localFingerprint.rawValue,
                            reference: reference,
                            challenge: transaction.physicalProofChallenge,
                            receiptID: remoteReceipt))
                    return RotorFSPeerPhysicalProofReceipt(
                        transactionID: transactionID, trustID: trustID,
                        peerCertificateFingerprint:
                            transaction.peerFingerprint.rawValue,
                        receiptID: regeneratedRequesterReceipt)
                })
        try halfPreparedCoordinator.synchronize(
            reference, expiresAt: transaction.expiresAt)
        let completedStatus = try halfPreparedClient.status(reference)
        // The responder's person answers before its Mac commits; this
        // test is about the retained proof receipt, not the question.
        _ = try halfPreparedService.approvePendingTrust(trustID: trustID)
        let committed = try halfPreparedClient.commit(
            RotorFSPeerControlCommitRequest(
                reference: reference,
                physicalProofReceipt: retainedRequesterReceipt,
                requesterActivationCommitment: localCommitment))
        let savedRequesterTransactions = try requesterStore.load()
            .peerTrustTransactions
        try check(
            halfPreparedRetry.prepared?.physicalProof.port == 43_212 &&
                halfPreparedStarts.get() == 1 &&
                cancelledProofRuns == 0 && proofRuns == 1 &&
                retainedRequesterReceipt.receiptID == localReceipt &&
                retainedRequesterReceipt.receiptID !=
                    regeneratedRequesterReceipt &&
                completedStatus.responderPreparationReceipt == remoteReceipt &&
                committed.requesterPreparationReceipt == localReceipt &&
                committed.responderPreparationReceipt == remoteReceipt &&
                halfPreparedTransport.operations == [
                    .status, .prepare, .status, .commit,
                ] &&
                savedRequesterTransactions.count == 1 &&
                savedRequesterTransactions.first?.localPreparationReceipt ==
                    localReceipt,
            "half-prepared restart did not rebuild proof and retain the durable requester receipt")
    }

    /// The requester's transaction with the responder `lostPrepareService`
    /// builds, over the bridge or a standalone port, created now and
    /// expiring after `lifetime`.
    private static func loopbackTransaction(
        standalone: Bool = false, lifetime: TimeInterval = 300,
        localPreparationReceipt: UUID? = nil,
        remotePreparationReceipt: UUID? = nil
    ) -> TLPeerTrustTransaction {
        let createdAt = RotorFSPeerTrustWorkflowPolicy.wireDate(Date())
        return TLPeerTrustTransaction(
            transactionID: transactionID, trustID: trustID,
            localFingerprint: fingerprint("a"), localName: "MacBook",
            peerFingerprint: fingerprint("b"), peerName: "Studio",
            physicalAddress: standalone ? "fe80::1%en7" : "10.0.20.1",
            peerLinkLayerAddress: "36:a0:02:0c:0d:41",
            bridgeMember: "en7", rdmaDevice: "rdma_en7",
            peerRDMACertificateFingerprint: fingerprint("b"),
            physicalProofChallenge: String(repeating: "c", count: 64),
            localPreparationReceipt: localPreparationReceipt,
            remotePreparationReceipt: remotePreparationReceipt,
            localActivationCommitment: nil,
            remoteActivationCommitment: nil,
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(lifetime))
    }

    /// How that responder sees the requester's control connection.
    private static func loopbackContext(
        standalone: Bool = false
    ) -> RotorFSPeerAuthenticatedContext {
        RotorFSPeerAuthenticatedContext(
            fingerprint: fingerprint("a").rawValue,
            interfaceName: standalone
                ? "en8" : RotorFSPeerControlConstants.bridgeInterface,
            localEndpoint: standalone
                ? "[fe80::1%en8]:19819" : "10.0.20.1:19819",
            remoteEndpoint: standalone
                ? "[fe80::2%en8]:50000" : "10.0.20.2:50000")
    }

    /// The route the requester saves with the transaction.
    private static func loopbackRoute(
        _ transaction: TLPeerTrustTransaction
    ) -> TLPeerRouteHint {
        TLPeerRouteHint(
            host: transaction.physicalAddress,
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: transaction.physicalAddress,
            rdmaDevice: transaction.rdmaDevice,
            authenticatedAt: transaction.createdAt)
    }

    private static func transactionReference(
        _ transaction: TLPeerTrustTransaction
    ) -> RotorFSPeerControlTransactionReference {
        RotorFSPeerControlTransactionReference(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID)
    }

    private static func proofCoordinator(
        store: TLProductStore,
        session: RotorFSLostPrepareProofSession,
        starts: RotorFSTrustWorkflowBox<Int>,
        expectedBindAddress: String? = nil
    ) -> RotorFSPeerPhysicalProofServerCoordinator {
        RotorFSPeerPhysicalProofServerCoordinator(
            store: store,
            system: RotorFSPeerProofHelperSystem(
                runClient: { _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                },
                startServer: { command in
                    if let expectedBindAddress {
                        try check(command.address == expectedBindAddress,
                                  "the proof helper did not bind its own local interface scope")
                    }
                    starts.withLock { $0 += 1 }
                    return session
                }))
    }

    private static func lostPrepareService(
        store: TLProductStore,
        coordinator: RotorFSPeerPhysicalProofServerCoordinator,
        lifecycle: RotorFSPeerControlRuntimeLifecycle =
            RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
        standalone: Bool = false
    ) throws -> RotorFSPeerControlStoreService {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint("b").rawValue)
        let binding = RotorFSPeerProofResponderBinding(
            localAddress: standalone ? "fe80::1%en8" : "10.0.20.1",
            peerAddress: standalone ? "fe80::2%en8" : "10.0.20.2",
            peerLinkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: "en8", rdmaDevice: "rdma_en8")
        return RotorFSPeerControlStoreService(
            store: store, metadata: metadata,
            shareAvailability: { [:] },
            proofCoordinator: coordinator,
            bindingResolver: RotorFSPeerProofResponderBindingResolver(
                resolve: { context, request in
                    guard context.interfaceName ==
                            (standalone ? "en8" : RotorFSPeerControlConstants.bridgeInterface),
                          context.localEndpoint == (standalone
                            ? "[fe80::1%en8]:19819" : "10.0.20.1:19819"),
                          context.remoteEndpoint == (standalone
                            ? "[fe80::2%en8]:50000" : "10.0.20.2:50000"),
                          request.requesterBridgeMemberLinkLayerAddresses == [
                            "36:a0:02:0c:0d:40",
                          ],
                          request.physicalAddress == (standalone
                            ? "fe80::1%en7" : binding.localAddress) else {
                        throw RotorFSTrustWorkflowTestFailure(
                            description: "the prepare retry changed its physical binding")
                    }
                    return binding
                },
                resolveTransaction: { context, saved in
                    guard context.fingerprint ==
                            saved.peerFingerprint.rawValue,
                          saved.physicalAddress == binding.peerAddress,
                          saved.peerLinkLayerAddress ==
                            binding.peerLinkLayerAddress,
                          saved.bridgeMember == binding.bridgeMember,
                          saved.rdmaDevice == binding.rdmaDevice else {
                        throw RotorFSTrustWorkflowTestFailure(
                            description: "status accepted a changed durable binding")
                    }
                    return binding
                }),
            runtimeLifecycle: lifecycle)
    }

    private static func resumeLostPrepare(
        client: RotorFSPeerControlClient,
        transaction: TLPeerTrustTransaction
    ) throws -> RotorFSPeerTrustPreparationWorkflowResult {
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID)
        return try RotorFSPeerTrustWorkflowPolicy.statusBeforePrepare(
            transaction, at: Date(),
            status: {
                do {
                    return try client.status(reference)
                } catch {
                    guard RotorFSPeerTrustWorkflowPolicy
                            .isExactTransactionNotFound(error) else {
                        throw error
                    }
                    return nil
                }
            },
            beforePrepare: { },
            prepare: { candidate in
                try client.prepare(RotorFSPeerControlPrepareRequest(
                    transactionID: candidate.transactionID,
                    proposedTrustID: candidate.trustID,
                    requesterName: candidate.localName,
                    requesterFingerprint:
                        candidate.localFingerprint.rawValue,
                    responderName: candidate.peerName,
                    responderFingerprint:
                        candidate.peerFingerprint.rawValue,
                    requesterBridgeMemberLinkLayerAddresses: [
                        "36:a0:02:0c:0d:40",
                    ],
                    physicalAddress: candidate.physicalAddress,
                    physicalProofChallenge:
                        candidate.physicalProofChallenge,
                    createdAt: candidate.createdAt,
                    expiresAt: candidate.expiresAt))
            })
    }

    private static func testOnlyExactNotFoundAllowsPrepareProbe() throws {
        let notFound = RotorFSPeerControlClientError.remote(
            RotorFSPeerControlFailure(
                code: "transaction_not_found",
                message: "No exact transaction exists.", retryable: false))
        try check(
            RotorFSPeerTrustWorkflowPolicy
                .isExactTransactionNotFound(notFound),
            "the exact non-retryable transaction-not-found response was rejected")

        for error in [
            RotorFSPeerControlClientError.remote(
                RotorFSPeerControlFailure(
                    code: "request_rejected", message: "Rejected.",
                    retryable: false)),
            RotorFSPeerControlClientError.remote(
                RotorFSPeerControlFailure(
                    code: "transaction_not_found", message: "Retry.",
                    retryable: true)),
            RotorFSPeerControlClientError.unexpectedEnd,
            RotorFSPeerControlClientError.unexpectedResponse("malformed"),
        ] {
            try check(
                !RotorFSPeerTrustWorkflowPolicy
                    .isExactTransactionNotFound(error),
                "a transport, malformed, or non-exact status error allowed prepare")
        }
    }

    private static func testLostCommitReplyRecoversWithoutReplay() throws {
        let local = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)
        let remote = state(phase: .committed)
        let reconciled = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            local, with: remote)
        try check(
            reconciled.hasCompleteActivationTranscript &&
                reconciled.localPreparationReceipt == localReceipt &&
                reconciled.localActivationCommitment == localCommitment &&
                reconciled.remotePreparationReceipt == remoteReceipt &&
                reconciled.remoteActivationCommitment == remoteCommitment,
            "lost commit reply did not recover the exact remote transcript")
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: reconciled, remote: remote,
                at: expiresAt.addingTimeInterval(10)) == .recoverCommitted,
            "lost commit reply scheduled prepare, proof, or commit replay")
    }

    private static func testRemoteCannotSupplyRequesterOwnedEvidence() throws {
        let mismatchedReceipt = UUID(
            uuidString: "88888888-8888-4888-8888-888888888888")!
        let mismatchedCommitment = UUID(
            uuidString: "99999999-9999-4999-8999-999999999999")!
        let unprovenLocals = [
            transaction(),
            transaction(localPreparationReceipt: localReceipt),
            transaction(
                localPreparationReceipt: mismatchedReceipt,
                localActivationCommitment: localCommitment),
            transaction(
                localPreparationReceipt: localReceipt,
                localActivationCommitment: mismatchedCommitment),
        ]
        for phase in [
            RotorFSPeerControlTransactionPhase.committed,
            .resolved,
        ] {
            let claimed = state(phase: phase)
            for local in unprovenLocals {
                do {
                    _ = try RotorFSPeerTrustWorkflowPolicy.reconciled(
                        local, with: claimed)
                } catch {
                    continue
                }
                throw RotorFSTrustWorkflowTestFailure(
                    description:
                        "remote \(phase.rawValue) status supplied requester-owned evidence")
            }
        }
        let safePrepared = RotorFSPeerControlTransactionState(
            transactionID: transactionID, trustID: trustID,
            phase: .prepared,
            requesterPreparationReceipt: nil,
            responderPreparationReceipt: remoteReceipt,
            requesterActivationCommitment: nil,
            responderActivationCommitment: nil,
            updatedAt: createdAt, expiresAt: expiresAt, detail: nil)
        let safelyReconciled = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            transaction(), with: safePrepared)
        try check(
            safelyReconciled.localPreparationReceipt == nil &&
                safelyReconciled.localActivationCommitment == nil &&
                safelyReconciled.remotePreparationReceipt == remoteReceipt,
            "prepared status synthesized requester-owned evidence")
        let maliciousPrepared = RotorFSPeerControlTransactionState(
            transactionID: transactionID, trustID: trustID,
            phase: .prepared,
            requesterPreparationReceipt: localReceipt,
            responderPreparationReceipt: remoteReceipt,
            requesterActivationCommitment: nil,
            responderActivationCommitment: nil,
            updatedAt: createdAt, expiresAt: expiresAt, detail: nil)
        do {
            _ = try RotorFSPeerTrustWorkflowPolicy.reconciled(
                transaction(), with: maliciousPrepared)
        } catch {
            return
        }
        throw RotorFSTrustWorkflowTestFailure(
            description: "prepared status supplied a requester proof receipt")
    }

    private static func testLostResolveReplyRequiresResolveReplay() throws {
        let local = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)
        let remote = state(phase: .resolved)
        let reconciled = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            local, with: remote)
        let action = try RotorFSPeerTrustWorkflowPolicy.action(
            for: reconciled, remote: remote,
            at: expiresAt.addingTimeInterval(10))
        try check(
            reconciled.localPreparationReceipt == localReceipt &&
                reconciled.localActivationCommitment == localCommitment &&
                reconciled.remotePreparationReceipt == remoteReceipt &&
                reconciled.remoteActivationCommitment == remoteCommitment &&
                action == .recoverResolved,
            "lost resolve reply did not require an idempotent resolve replay")
    }

    private static func testExpiredIncompleteTransactionExpiresAfterStatus()
        throws
    {
        let local = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: local, remote: nil,
                at: expiresAt) == .expire,
            "an exact absent expired transaction did not fail closed")
        let remoteExpired = state(
            phase: .expired, responderPreparationReceipt: nil,
            responderActivationCommitment: nil)
        let reconciled = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            local, with: remoteExpired)
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: reconciled, remote: remoteExpired,
                at: expiresAt) == .expire,
            "an exact remote expired transaction did not expire locally")
    }

    private static func testExpiredCommittedTransactionStillRecovers() throws {
        let local = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)
        let remote = state(phase: .committed)
        let reconciled = try RotorFSPeerTrustWorkflowPolicy.reconciled(
            local, with: remote)
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: reconciled, remote: remote,
                at: expiresAt.addingTimeInterval(60)) == .recoverCommitted,
            "the original deadline blocked exact durable commit recovery")
    }

    private static func testPhysicalRouteChangeRequiresCompleteTranscript()
        throws
    {
        let incomplete = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)
        try check(
            !RotorFSPeerTrustWorkflowPolicy.canResume(
                incomplete, localFingerprint: fingerprint("a"),
                localName: "MacBook", peerFingerprint: fingerprint("b"),
                peerName: "Studio", physicalAddress: "10.0.20.9",
                peerLinkLayerAddress: "36:a0:02:0c:0d:49",
                bridgeMember: "en9", rdmaDevice: "rdma_en9"),
            "an incomplete transaction accepted a changed physical route")

        let complete = transaction(
            localPreparationReceipt: localReceipt,
            remotePreparationReceipt: remoteReceipt,
            localActivationCommitment: localCommitment,
            remoteActivationCommitment: remoteCommitment)
        try check(
            RotorFSPeerTrustWorkflowPolicy.canResume(
                complete, localFingerprint: fingerprint("a"),
                localName: "Renamed MacBook",
                peerFingerprint: fingerprint("b"),
                peerName: "Renamed Studio",
                physicalAddress: "10.0.20.9",
                peerLinkLayerAddress: "36:a0:02:0c:0d:49",
                bridgeMember: "en9", rdmaDevice: "rdma_en9"),
            "a complete transaction rejected exact-SPKI name and route recovery")
        try check(
            !RotorFSPeerTrustWorkflowPolicy.canResume(
                complete, localFingerprint: fingerprint("a"),
                localName: "Renamed MacBook",
                peerFingerprint: fingerprint("d"),
                peerName: "Renamed Studio",
                physicalAddress: "10.0.20.9",
                peerLinkLayerAddress: "36:a0:02:0c:0d:49",
                bridgeMember: "en9", rdmaDevice: "rdma_en9"),
            "a complete transaction accepted a changed peer fingerprint")
        try check(
            !RotorFSPeerTrustWorkflowPolicy.canResume(
                incomplete, localFingerprint: fingerprint("a"),
                localName: "MacBook", peerFingerprint: fingerprint("b"),
                peerName: "Renamed Studio",
                physicalAddress: "10.0.20.2",
                peerLinkLayerAddress: "36:a0:02:0c:0d:40",
                bridgeMember: "en5", rdmaDevice: "rdma_en5"),
            "an incomplete transaction accepted a changed saved peer name")
    }

    private static func testCancellationCheckpoints() throws {
        try expectCancellation(.beforeDurableCommit)
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .reconcilingRemoteCommit, stopRequested: { true })
        try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
            at: .reconcilingRemoteResolution, stopRequested: { true })
        try expectCancellation(.beforeMountSave)
        try expectCancellation(.beforeCatalogRecord)
    }

    private static func expectCancellation(
        _ stage: RotorFSPeerTrustWorkflowCancellationStage
    ) throws {
        do {
            try RotorFSPeerTrustWorkflowPolicy.checkCancellation(
                at: stage, stopRequested: { true })
            throw RotorFSTrustWorkflowTestFailure(
                description: "a cancellation checkpoint did not stop")
        } catch is RotorFSTrustWorkflowTestFailure {
            throw RotorFSTrustWorkflowTestFailure(
                description: "a cancellation checkpoint did not stop")
        } catch {
            try check(
                error.localizedDescription.contains("cancelled"),
                "a cancellation checkpoint returned the wrong error")
        }
    }

    // The two headline abort branches: a committed record is
    // aborted only on authenticated proof the peer holds no live
    // transaction, and is never aborted while the peer still holds it.
    private static func testCommittedAbortPreconditions() throws {
        let committed = transaction(
            localPreparationReceipt: localReceipt,
            localActivationCommitment: localCommitment)

        // No remote (authenticated not-found): a committed record that
        // has passed local expiry aborts immediately.
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: committed, remote: nil, at: expiresAt) == .expire,
            "an authenticated not-found did not abort a committed record")

        // Remote still .prepared past local expiry: the peer holds the
        // live transaction, so the committed record is never aborted.
        let held = state(
            phase: .prepared, responderPreparationReceipt: nil,
            responderActivationCommitment: nil)
        var stillHeld = false
        do {
            _ = try RotorFSPeerTrustWorkflowPolicy.action(
                for: committed, remote: held,
                at: expiresAt.addingTimeInterval(60))
            fatalError("a committed record was aborted while the peer held the live transaction")
        } catch let error as RotorFSPeerControlClientError {
            if case .unexpectedResponse(let detail) = error {
                stillHeld = detail.contains("still holds the live")
            }
        }
        try check(
            stillHeld,
            "an abort while the peer held the live transaction was not refused")

        // Remote .expired (uncommitted) past local expiry: the peer
        // provably holds no commitment, so the committed record aborts.
        let peerExpired = state(
            phase: .expired, responderPreparationReceipt: nil,
            responderActivationCommitment: nil)
        try check(
            try RotorFSPeerTrustWorkflowPolicy.action(
                for: committed, remote: peerExpired,
                at: expiresAt.addingTimeInterval(60)) == .expire,
            "an authenticated expired-uncommitted status did not abort a committed record")
    }

    // A real responder answers prepare with its durable peer record,
    // which describes the REQUESTER; a guard comparing it against the
    // responder's identity rejects every genuine pairing (found by the
    // first physical two-machine validation).
    private static func testPreparationResponsePerspective() throws {
        let candidate = transaction()
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: candidate.transactionID,
            trustID: candidate.trustID)
        // The wire-convention response: peer record echoes the
        // requester's own identity as the responder stored it.
        let requesterView = RotorFSTrustedPeer(
            id: candidate.trustID,
            displayName: candidate.localName,
            fingerprint: candidate.localFingerprint.rawValue,
            state: .prepared, createdAt: candidate.createdAt,
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, routeHints: [])
        try check(
            RotorFSPeerTrustWorkflowPolicy.preparationResponseMatches(
                candidate: candidate, reference: reference,
                proofTransactionID: candidate.transactionID,
                proofChallenge: candidate.physicalProofChallenge,
                peer: requesterView),
            "a genuine responder preparation was rejected")
        // A response shaped like the responder's identity is the wrong
        // perspective and must be rejected.
        let responderView = RotorFSTrustedPeer(
            id: candidate.trustID,
            displayName: candidate.peerName,
            fingerprint: candidate.peerFingerprint.rawValue,
            state: .prepared, createdAt: candidate.createdAt,
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, routeHints: [])
        try check(
            !RotorFSPeerTrustWorkflowPolicy.preparationResponseMatches(
                candidate: candidate, reference: reference,
                proofTransactionID: candidate.transactionID,
                proofChallenge: candidate.physicalProofChallenge,
                peer: responderView),
            "a responder-identity response passed the requester guard")
        // A changed challenge or epoch is rejected.
        try check(
            !RotorFSPeerTrustWorkflowPolicy.preparationResponseMatches(
                candidate: candidate, reference: reference,
                proofTransactionID: candidate.transactionID,
                proofChallenge: String(repeating: "d", count: 64),
                peer: requesterView),
            "a changed proof challenge passed the requester guard")
    }

    private static func transaction(
        localPreparationReceipt: UUID? = nil,
        remotePreparationReceipt: UUID? = nil,
        localActivationCommitment: UUID? = nil,
        remoteActivationCommitment: UUID? = nil
    ) -> TLPeerTrustTransaction {
        TLPeerTrustTransaction(
            transactionID: transactionID, trustID: trustID,
            localFingerprint: fingerprint("a"), localName: "MacBook",
            peerFingerprint: fingerprint("b"), peerName: "Studio",
            physicalAddress: "10.0.20.2",
            peerLinkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: "en5", rdmaDevice: "rdma_en5",
            peerRDMACertificateFingerprint: fingerprint("b"),
            physicalProofChallenge: String(repeating: "c", count: 64),
            localPreparationReceipt: localPreparationReceipt,
            remotePreparationReceipt: remotePreparationReceipt,
            localActivationCommitment: localActivationCommitment,
            remoteActivationCommitment: remoteActivationCommitment,
            createdAt: createdAt, expiresAt: expiresAt)
    }

    private static func state(
        phase: RotorFSPeerControlTransactionPhase,
        responderPreparationReceipt: UUID? = remoteReceipt,
        responderActivationCommitment: UUID? = remoteCommitment
    ) -> RotorFSPeerControlTransactionState {
        RotorFSPeerControlTransactionState(
            transactionID: transactionID, trustID: trustID, phase: phase,
            requesterPreparationReceipt: localReceipt,
            responderPreparationReceipt: responderPreparationReceipt,
            requesterActivationCommitment:
                phase == .committed || phase == .resolved
                    ? localCommitment : nil,
            responderActivationCommitment:
                phase == .committed || phase == .resolved
                    ? responderActivationCommitment : nil,
            updatedAt: createdAt, expiresAt: expiresAt, detail: nil)
    }

    private static func fingerprint(_ character: Character)
        -> TLSPKIFingerprint
    {
        try! TLSPKIFingerprint(String(repeating: character, count: 64))
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool, _ description: String
    ) throws {
        guard try condition() else {
            throw RotorFSTrustWorkflowTestFailure(description: description)
        }
    }
}
