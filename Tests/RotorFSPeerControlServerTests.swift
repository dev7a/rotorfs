import Darwin
import Foundation
import Network
import Security

private struct RotorFSPeerControlServerTestFailure: Error,
    CustomStringConvertible
{
    let description: String
}

private final class RotorFSPeerControlServerTestBox<Value>:
    @unchecked Sendable
{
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

/// A getifaddrs list built by hand, for what a live Mac cannot be made to
/// show: a scope in the kernel's embedded form, names no interface has,
/// and a list that contradicts itself. It owns every node, name and
/// address it hands out.
private final class RotorFSInterfaceListFixture {
    private var nodes = [UnsafeMutablePointer<ifaddrs>]()
    private var names = [UnsafeMutablePointer<CChar>]()
    private var addresses = [UnsafeMutableRawPointer]()

    var first: UnsafeMutablePointer<ifaddrs>? { nodes.first }

    deinit {
        nodes.forEach { $0.deallocate() }
        names.forEach { free($0) }
        addresses.forEach { $0.deallocate() }
    }

    /// A link-layer entry. The name and the address follow each other in
    /// `sdl_data`, and the entry grows past the struct where they do not
    /// fit in it, as the kernel's does.
    func link(_ name: String, index: UInt32, address: [UInt8]?, flags: Int32) {
        let data = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)!
        let payload = Array(name.utf8) + (address ?? [])
        let length = max(MemoryLayout<sockaddr_dl>.size, data + payload.count)
        var link = sockaddr_dl()
        link.sdl_len = UInt8(length)
        link.sdl_family = UInt8(AF_LINK)
        link.sdl_index = UInt16(index)
        link.sdl_nlen = UInt8(name.utf8.count)
        link.sdl_alen = UInt8(address?.count ?? 0)
        let storage = allocate(length)
        storage.storeBytes(of: link, as: sockaddr_dl.self)
        payload.withUnsafeBytes {
            storage.advanced(by: data).copyMemory(
                from: $0.baseAddress!, byteCount: $0.count)
        }
        append(name, flags: flags, address: storage)
    }

    /// An IPv6 entry, its scope given as `sin6_scope_id`, or embedded in
    /// the second 16-bit word of the address the way the kernel keeps it.
    func inet6(
        _ name: String, _ text: String, scope: UInt32 = 0,
        embeddedScope: UInt16 = 0, flags: Int32
    ) {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_scope_id = scope
        _ = inet_pton(AF_INET6, text, &address.sin6_addr)
        if embeddedScope != 0 {
            withUnsafeMutableBytes(of: &address.sin6_addr) {
                $0[2] = UInt8(embeddedScope >> 8)
                $0[3] = UInt8(embeddedScope & 0xff)
            }
        }
        let storage = allocate(MemoryLayout<sockaddr_in6>.size)
        storage.storeBytes(of: address, as: sockaddr_in6.self)
        append(name, flags: flags, address: storage)
    }

    func inet(_ name: String, _ text: String, flags: Int32) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        _ = inet_pton(AF_INET, text, &address.sin_addr)
        let storage = allocate(MemoryLayout<sockaddr_in>.size)
        storage.storeBytes(of: address, as: sockaddr_in.self)
        append(name, flags: flags, address: storage)
    }

    private func allocate(_ length: Int) -> UnsafeMutableRawPointer {
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: length, alignment: 8)
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: length)
        addresses.append(storage)
        return storage
    }

    private func append(
        _ name: String, flags: Int32, address: UnsafeMutableRawPointer
    ) {
        let copied = strdup(name)!
        names.append(copied)
        let node = UnsafeMutablePointer<ifaddrs>.allocate(capacity: 1)
        node.initialize(to: ifaddrs(
            ifa_next: nil, ifa_name: copied, ifa_flags: UInt32(flags),
            ifa_addr: address.bindMemory(to: sockaddr.self, capacity: 1),
            ifa_netmask: nil, ifa_dstaddr: nil, ifa_data: nil))
        nodes.last?.pointee.ifa_next = node
        nodes.append(node)
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}

private func rotorFSTestUUID(_ value: UInt64) -> UUID {
    UUID(uuidString: String(
        format: "00000000-0000-0000-0000-%012llx", value))!
}

private func writeRotorFSTestConfiguration(
    _ configuration: TLProductConfiguration, to url: URL
) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: directory.path)
    try JSONEncoder().encode(configuration).write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
}

private final class RotorFSPeerControlServerFixtureChannel:
    RotorFSPeerAuthenticatedControlChannel, @unchecked Sendable
{
    let authenticatedContext: RotorFSPeerAuthenticatedContext
    private let reads: RotorFSPeerControlServerTestBox<[Data?]>
    private let cancellation = RotorFSPeerControlServerTestBox(false)
    private(set) var writes = [Data]()

    init(
        context: RotorFSPeerAuthenticatedContext,
        reads: [Data?]
    ) {
        self.authenticatedContext = context
        self.reads = RotorFSPeerControlServerTestBox(reads)
    }

    func read(maximumLength: Int, timeoutSeconds: Int?) throws -> Data? {
        _ = maximumLength
        _ = timeoutSeconds
        return reads.withLock { values in
            values.isEmpty ? nil : values.removeFirst()
        }
    }

    func write(_ data: Data) throws { writes.append(data) }
    func cancel() { cancellation.withLock { $0 = true } }
    func requestCancellationCheck() -> @Sendable () throws -> Void {
        { [cancellation] in
            guard !cancellation.get() else {
                throw RotorFSPeerControlServerError.transport(
                    "the fixture request was cancelled")
            }
        }
    }
    var cancelled: Bool { cancellation.get() }
}

private final class RotorFSPeerControlServerFixtureListener:
    RotorFSPeerControlServerListening, @unchecked Sendable
{
    private let failure: @Sendable (String) -> Void
    private let failWhenStarted: Bool
    private let onStart: @Sendable () -> Void
    private let state = RotorFSPeerControlServerTestBox(
        (started: false, cancelled: false))
    private let announced: RotorFSPeerControlServerTestBox<
        RotorFSPeerControlListenerAnnouncement>

    init(
        failure: @escaping @Sendable (String) -> Void,
        failWhenStarted: Bool = false,
        announcement: RotorFSPeerControlListenerAnnouncement = .announced,
        onStart: @escaping @Sendable () -> Void = {}
    ) {
        self.failure = failure
        self.failWhenStarted = failWhenStarted
        self.onStart = onStart
        announced = RotorFSPeerControlServerTestBox(announcement)
    }

    var announcement: RotorFSPeerControlListenerAnnouncement {
        announced.get()
    }
    func set(_ value: RotorFSPeerControlListenerAnnouncement) {
        announced.withLock { $0 = value }
    }

    func start() {
        state.withLock { $0.started = true }
        onStart()
        if failWhenStarted { failure("fixture listener failed") }
    }
    func cancel() { state.withLock { $0.cancelled = true } }
    func fail() { failure("fixture listener failed") }
    var started: Bool { state.get().started }
    var cancelled: Bool { state.get().cancelled }
}

private final class RotorFSPeerControlServerListenerRecorder:
    @unchecked Sendable
{
    private let values = RotorFSPeerControlServerTestBox(
        (configurations: [RotorFSPeerControlListenerConfiguration](),
         listeners: [RotorFSPeerControlServerFixtureListener]()))

    func make(
        _ configuration: RotorFSPeerControlListenerConfiguration,
        failure: @escaping @Sendable (String) -> Void,
        failWhenStarted: Bool = false,
        announcement: RotorFSPeerControlListenerAnnouncement = .announced,
        onStart: @escaping @Sendable () -> Void = {}
    ) -> RotorFSPeerControlServerFixtureListener {
        let listener = RotorFSPeerControlServerFixtureListener(
            failure: failure, failWhenStarted: failWhenStarted,
            announcement: announcement, onStart: onStart)
        values.withLock {
            $0.configurations.append(configuration)
            $0.listeners.append(listener)
        }
        return listener
    }

    var configurations: [RotorFSPeerControlListenerConfiguration] {
        values.get().configurations
    }

    var listeners: [RotorFSPeerControlServerFixtureListener] {
        values.get().listeners
    }
}

private final class RotorFSPeerProofFixtureSession:
    RotorFSPeerProofHelperServerSession, @unchecked Sendable
{
    let ready: RotorFSPeerProofHelperReady
    let receipt: Result<RotorFSPeerProofHelperReceipt, RotorFSPeerPhysicalProofError>
    private let beforeReady: @Sendable () -> Void
    private let afterReceipt: @Sendable () -> Void
    private let receiptGate: DispatchSemaphore?
    private let values = RotorFSPeerControlServerTestBox(
        (readyWaits: 0, receiptWaits: 0, cancelled: false))

    init(
        ready: RotorFSPeerProofHelperReady,
        receipt: Result<
            RotorFSPeerProofHelperReceipt, RotorFSPeerPhysicalProofError>,
        waitsForRelease: Bool = false,
        beforeReady: @escaping @Sendable () -> Void = {},
        afterReceipt: @escaping @Sendable () -> Void = {}
    ) {
        self.ready = ready
        self.receipt = receipt
        self.beforeReady = beforeReady
        self.afterReceipt = afterReceipt
        receiptGate = waitsForRelease ? DispatchSemaphore(value: 0) : nil
    }

    func waitUntilReady(deadline: Date) throws -> RotorFSPeerProofHelperReady {
        _ = deadline
        beforeReady()
        values.withLock { $0.readyWaits += 1 }
        return ready
    }

    func waitForReceipt(deadline: Date) throws -> RotorFSPeerProofHelperReceipt {
        _ = deadline
        values.withLock { $0.receiptWaits += 1 }
        if let receiptGate,
           receiptGate.wait(timeout: .now() + max(
                0, deadline.timeIntervalSinceNow)) != .success {
            throw RotorFSPeerPhysicalProofError.helperFailure(
                "fixture receipt timed out")
        }
        let value = try receipt.get()
        afterReceipt()
        return value
    }

    func cancel() { values.withLock { $0.cancelled = true } }

    var readyWaits: Int { values.get().readyWaits }
    var receiptWaits: Int { values.get().receiptWaits }
    var cancelled: Bool { values.get().cancelled }
    func releaseReceipt() { receiptGate?.signal() }
}

private final class RotorFSPeerProofFixtureSystem: @unchecked Sendable {
    private let values = RotorFSPeerControlServerTestBox(
        (commands: [RotorFSPeerProofHelperCommand](),
         sessions: [RotorFSPeerProofFixtureSession]()))

    init(sessions: [RotorFSPeerProofFixtureSession]) {
        values.withLock { $0.sessions = sessions }
    }

    var system: RotorFSPeerProofHelperSystem {
        RotorFSPeerProofHelperSystem(
            runClient: { _ in
                throw RotorFSPeerPhysicalProofError.providerUnavailable
            },
            startServer: { [values] command in
                let session = values.withLock { state ->
                    RotorFSPeerProofFixtureSession? in
                    state.commands.append(command)
                    return state.sessions.isEmpty
                        ? nil : state.sessions.removeFirst()
                }
                guard let session else {
                    throw RotorFSPeerPhysicalProofError.helperFailure(
                        "no fixture session")
                }
                return session
            })
    }

    var commands: [RotorFSPeerProofHelperCommand] { values.get().commands }
}

struct RotorFSPeerControlServerTests {
    /// How long a test waits for an event that is sure to come before it
    /// fails: the product core tests' hang guard, never a budget the code
    /// under test is held to.
    private static let hangGuard = DispatchTimeInterval.seconds(
        TLSLoopbackPair.boundSeconds)
    private static let fingerprint = String(repeating: "a", count: 64)
    private static let trustID = UUID(
        uuidString: "22222222-2222-4222-8222-222222222222")!
    private static let shareID = UUID(
        uuidString: "33333333-3333-4333-8333-333333333333")!
    private static let requestID = UUID(
        uuidString: "44444444-4444-4444-8444-444444444444")!
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let peerFingerprint = String(repeating: "b", count: 64)
    private static let contact = RotorFSPeerContactTag(
        nonce: String(repeating: "0", count: 32),
        tag: String(repeating: "1", count: 32))!
    private static let challenge = String(repeating: "c", count: 64)
    private static let responderReceipt = UUID(
        uuidString: "55555555-5555-4555-8555-555555555555")!
    private static let requesterReceipt = UUID(
        uuidString: "66666666-6666-4666-8666-666666666666")!
    private static let requesterCommitment = UUID(
        uuidString: "77777777-7777-4777-8777-777777777777")!
    private static let responderCommitment = UUID(
        uuidString: "88888888-8888-4888-8888-888888888888")!

    static func main() throws {
        if try runHelperIfRequested() { return }
        try testMetadataAndListenerPolicy()
        try testScopedLinkLocalInterfaceRequirement()
        try testNamedInterfaceRequirement()
        try testStandaloneThunderboltEvidenceAndDiscovery()
        try testInterfaceSnapshotReadsOneList()
        try testInterfaceAddressFlagsRequest()
        try testInterfaceAddressFlagsAgreeWithIfconfig()
        try testBridgeMembershipIsReadOncePerReading()
        try testListenerRefreshSchedule()
        try testIndependentThunderboltDiscoveryUsesEachPort()
        try testAddressInventorySelection()
        try testBridgeLinkLayerAddressAndPhysicalPeerSelection()
        try testLeafFingerprintExtraction()
        try testAcceptedChannelWriteEnds()
        try testMalformedAndUntrustedPreflight()
        try testAuthenticatedIngressSuppliesExactContext()
        try testAuthenticatedIngressCancellationFencesDurableCommit()
        try testCurrentDurableAuthorizationIsPerRequest()
        try testInjectedInterfaceListeners()
        try testListenersFollowTrust()
        try testUnreadableThunderboltKeepsStandaloneListeners()
        try testRunLoopBoundsListenerFailureRetries()
        try testUnannouncedListenersStartAgainWithLocalNetwork()
        try testRunLoopAnnouncesOnceLocalNetworkIsAllowed()
        try testProofProviderUsesExactHelperBinding()
        try testDurableMutualTrustTransaction()
        try testActivationRecoveryAfterLostReplyAndRuntimeFailure()
        try testRevocationMaintenanceRotatesPendingPeers()
        try testRevocationMaintenanceLeavesAMacTrustedAgain()
        try testRevocationNoticeKeepsToTheCableAfterADay()
        try testSimultaneousRevocationMaintenanceIsSingleFlight()
        try testSimultaneousRevocationIsIdempotent()
        try testResolveAndRevokeShareOneEpochOperation()
        try testCompletedActivationRecoveryIgnoresRouteChange()
        try testExpiredIncompleteStatusRequiresExactBinding()
        try testTrustRequestIsDeclinedWithdrawnAndSerialized()
        try testAnnouncedTrustRequestReportsItsEnding()
        try testProofFailureReplayExpiryAndRestart()
        try testProofReceiptCancellationWhileConfigurationLocked()
        try testProofReceiptStoreFailureRetainsExactReceipt()
        try testProofCoordinatorReleasesMapLockBeforeHelperStart()
        try testPendingEpochAbortsAfterAuthenticatedNotFound()
        try testStartupReconcilesRevokingTrusts()
        try testRevocationForgetsSavedConnections()
        try testApprovalRefusesAMountedPreviousVolume()
        print("RotorFSPeerControlServerTests passed")
    }

    /// The one trust transaction these tests run, this Mac's ("Studio")
    /// with its peer ("MacBook") over en7, carried as far as the receipts
    /// and commitments given and open for the longest lifetime a
    /// transaction has.
    private static func trustTransaction(
        createdAt: Date,
        localReceipt: UUID? = nil, remoteReceipt: UUID? = nil,
        localCommitment: UUID? = nil, remoteCommitment: UUID? = nil
    ) throws -> TLPeerTrustTransaction {
        TLPeerTrustTransaction(
            transactionID: requestID, trustID: trustID,
            localFingerprint: try TLSPKIFingerprint(fingerprint),
            localName: "Studio",
            peerFingerprint: try TLSPKIFingerprint(peerFingerprint),
            peerName: "MacBook", physicalAddress: "10.0.20.2",
            peerLinkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: "en7", rdmaDevice: "rdma_en7",
            peerRDMACertificateFingerprint:
                try TLSPKIFingerprint(peerFingerprint),
            physicalProofChallenge: challenge,
            localPreparationReceipt: localReceipt,
            remotePreparationReceipt: remoteReceipt,
            localActivationCommitment: localCommitment,
            remoteActivationCommitment: remoteCommitment,
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(
                RotorFSPeerControlConstants.maximumTransactionLifetime))
    }

    private static func makeCommittedPendingStore(
        root: URL
    ) throws -> (TLProductStore, TLPeerTrustTransaction) {
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let createdAt = Date()
        let transaction = try trustTransaction(
            createdAt: createdAt,
            localReceipt: requesterReceipt, remoteReceipt: responderReceipt,
            localCommitment: requesterCommitment,
            remoteCommitment: responderCommitment)
        var prepared = transaction
        prepared.remoteActivationCommitment = nil
        let route = TLPeerRouteHint(
            host: "10.0.20.2",
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
            authenticatedAt: createdAt)
        _ = try store.preparePeerTrustTransaction(
            prepared, routeHint: route, at: createdAt, beforeCommit: {})
        _ = try store.commitPeerTrustActivation(
            transaction, at: createdAt, beforeCommit: {})
        return (store, transaction)
    }

    // An exact, non-retryable not-found answer over the pinned route
    // proves the peer lost the transaction; the activation recovery
    // maintainer aborts the unconvergeable pending epoch instead of
    // retrying forever.
    private static func testPendingEpochAbortsAfterAuthenticatedNotFound()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-pending-abort-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let resolveCalls = RotorFSPeerControlServerTestBox(0)
        func notFoundRemote(retryable: Bool)
            -> RotorFSPeerActivationRecoveryRemote
        {
            RotorFSPeerActivationRecoveryRemote(
                status: { _, _ in
                    throw RotorFSPeerControlClientError.remote(
                        RotorFSPeerControlFailure(
                            code: "transaction_not_found",
                            message: "the exact peer trust transaction was not found",
                            retryable: retryable))
                },
                resolve: { _, _ in
                    resolveCalls.withLock { $0 += 1 }
                    throw RotorFSPeerControlServerTestFailure(
                        description: "resolve reached a lost transaction")
                })
        }
        let runtime = RotorFSPeerControlRuntimeLifecycle(
            activate: { _ in }, revoke: { _ in },
            trustDidBecomeActive: { _ in })

        let (retryableStore, _) = try makeCommittedPendingStore(
            root: root.appendingPathComponent("retryable"))
        let retryableMaintainer = RotorFSPeerActivationRecoveryMaintainer(
            store: retryableStore, runtimeLifecycle: runtime,
            remote: notFoundRemote(retryable: true))
        try expectFailure("a retryable not-found reply succeeded") {
            _ = try retryableMaintainer.attempt(reference)
        }
        try check(
            try retryableStore.peerTrust(id: trustID).state ==
                .activePendingConfirmation,
            "a retryable not-found reply aborted the pending epoch")

        let (store, _) = try makeCommittedPendingStore(
            root: root.appendingPathComponent("exact"))
        let maintainer = RotorFSPeerActivationRecoveryMaintainer(
            store: store, runtimeLifecycle: runtime,
            remote: notFoundRemote(retryable: false))
        try expectFailure("an authenticated not-found reply succeeded") {
            _ = try maintainer.attempt(reference)
        }
        do {
            _ = try store.peerTrust(id: trustID)
            throw RotorFSPeerControlServerTestFailure(
                description: "an unconvergeable pending epoch survived authenticated not-found")
        } catch TLProductError.notFound { }
        try check(
            try store.load().peerTrustTransactions.isEmpty &&
                resolveCalls.get() == 0,
            "abort left the transaction behind or replayed resolve")
    }

    // A durably revoking epoch completes its local runtime removal at
    // peer-control startup, before serving, without waiting for the
    // remote acknowledgment.
    private static func testStartupReconcilesRevokingTrusts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-revoking-startup-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func makeRevokingStore(_ name: String) throws -> TLProductStore {
            let (store, _) = try makeCommittedPendingStore(
                root: root.appendingPathComponent(name))
            _ = try store.resolvePeerTrustActivation(
                transactionID: requestID, trustID: trustID)
            _ = try store.transitionPeerTrust(
                id: trustID, from: .active, to: .revoking)
            return store
        }
        let revokedRuntimes = RotorFSPeerControlServerTestBox([UUID]())
        let remoteAttempts = RotorFSPeerControlServerTestBox(0)
        let store = try makeRevokingStore("clean")
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: store,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { id in
                    revokedRuntimes.withLock { $0.append(id) }
                },
                trustDidBecomeActive: { _ in }),
            remoteRevoke: { _, _, _ in
                remoteAttempts.withLock { $0 += 1 }
                throw RotorFSPeerControlServerTestFailure(
                    description: "startup reconciliation contacted the remote peer")
            })
        let failures = try maintainer.reconcileRevokingTrustsAfterRestart()
        try check(
            failures.isEmpty &&
                revokedRuntimes.get() == [trustID] &&
                remoteAttempts.get() == 0 &&
                (try store.peerTrust(id: trustID).state) == .revoked,
            "startup did not complete local revoking removal before serving")

        let failingStore = try makeRevokingStore("failing")
        let failingMaintainer = RotorFSPeerRevocationMaintainer(
            store: failingStore,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in
                    throw RotorFSPeerControlServerTestFailure(
                        description: "fixture runtime removal failed")
                },
                trustDidBecomeActive: { _ in }),
            remoteRevoke: { _, _, _ in
                throw RotorFSPeerControlServerTestFailure(
                    description: "startup reconciliation contacted the remote peer")
            })
        let failing = try failingMaintainer
            .reconcileRevokingTrustsAfterRestart()
        try check(
            failing.count == 1 && failing[0].trustID == trustID &&
                (try failingStore.peerTrust(id: trustID).state) ==
                    .revoking,
            "a failed runtime removal did not stay revoking for retry")
    }

    // A Mac trusted again under a newer epoch took part in preparing it,
    // which it refuses while it still holds an unfinished epoch for this
    // Mac, so the old epoch's acknowledgement is no longer asked for. A
    // Mac reset since — which no longer knows the old epoch at all — would
    // otherwise be dialed for it every pass, forever. A revoked epoch of a
    // Mac that is not trusted again is still asked about.
    private static func testRevocationMaintenanceLeavesAMacTrustedAgain()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-revocation-trusted-again-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let againFingerprint = try TLSPKIFingerprint(
            String(repeating: "a", count: 64))
        let goneFingerprint = try TLSPKIFingerprint(
            String(repeating: "b", count: 64))
        let oldTrustID = rotorFSTestUUID(9_601)
        let newTrustID = rotorFSTestUUID(9_602)
        let goneTrustID = rotorFSTestUUID(9_603)
        func revoked(
            _ id: UUID, _ fingerprint: TLSPKIFingerprint, _ name: String
        ) -> TLPeerTrust {
            TLPeerTrust(
                id: id, fingerprint: fingerprint, displayName: name,
                state: .revoked, createdAt: createdAt,
                activatedAt: createdAt.addingTimeInterval(1),
                revokedAt: createdAt.addingTimeInterval(2))
        }
        let newActivation = createdAt.addingTimeInterval(11)
        let url = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(
                version: 7,
                peerTrusts: [
                    revoked(oldTrustID, againFingerprint, "MacBook"),
                    TLPeerTrust(
                        id: newTrustID, fingerprint: againFingerprint,
                        displayName: "MacBook", state: .active,
                        createdAt: createdAt.addingTimeInterval(10),
                        activatedAt: newActivation,
                        routeHints: [TLPeerRouteHint(
                            host: "10.0.20.2",
                            controlPort: RotorFSPeerControlConstants.controlPort,
                            directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                            authenticatedAt: newActivation)]),
                    revoked(goneTrustID, goneFingerprint, "Mini"),
                ],
                peerTrustTransactions: [
                    TLPeerTrustTransaction(
                        transactionID: rotorFSTestUUID(9_610),
                        trustID: newTrustID,
                        localFingerprint: try TLSPKIFingerprint(
                            String(repeating: "f", count: 64)),
                        localName: "Studio",
                        peerFingerprint: againFingerprint,
                        peerName: "MacBook", physicalAddress: "10.0.20.2",
                        peerLinkLayerAddress: "36:a0:02:0c:0d:40",
                        bridgeMember: "en7", rdmaDevice: "rdma_en7",
                        peerRDMACertificateFingerprint: againFingerprint,
                        physicalProofChallenge:
                            String(repeating: "c", count: 64),
                        localPreparationReceipt: rotorFSTestUUID(9_611),
                        remotePreparationReceipt: rotorFSTestUUID(9_612),
                        localActivationCommitment: rotorFSTestUUID(9_613),
                        remoteActivationCommitment: rotorFSTestUUID(9_614),
                        createdAt: createdAt.addingTimeInterval(10),
                        expiresAt: createdAt.addingTimeInterval(310)),
                ]),
            to: url)
        let store = TLProductStore(configurationURL: url)
        _ = try store.load()
        let asked = RotorFSPeerControlServerTestBox([UUID]())
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: store,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
            remoteRevoke: { peer, _, _ in
                asked.withLock { $0.append(peer.id) }
                throw RotorFSPeerControlServerTestFailure(
                    description: "fixture peer does not know the epoch")
            },
            rotationSlot: { 0 })
        maintainer.runPending()
        maintainer.runPending()
        try check(
            asked.get() == [goneTrustID, goneTrustID] &&
                (try store.peerTrust(id: oldTrustID).state) == .revoked &&
                (try store.peerTrust(id: newTrustID).state) == .active,
            "maintenance asked a Mac trusted again about its old epoch, or stopped asking about a Mac that is not")
    }

    // The notice of a removal goes out on every link for the day this
    // Mac's Ethernet and Wi-Fi listeners stay open for it, and on the
    // cable alone after that. A Mac that never answers, because it was
    // erased or RotorFS was removed from it, is then not browsed for and
    // dialled on every network every thirty seconds, while the pass still
    // asks for it on the cable, where the two Macs meet again.
    private static func testRevocationNoticeKeepsToTheCableAfterADay()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-revocation-cable-after-a-day-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let window =
            RotorFSPeerControlStoreService.unacknowledgedRemovalWindow
        let recentID = rotorFSTestUUID(9_701)
        let oldID = rotorFSTestUUID(9_702)
        func revoked(
            _ id: UUID = UUID(), _ character: Character = "a",
            ago: TimeInterval?
        ) throws -> TLPeerTrust {
            let revokedAt = now.addingTimeInterval(-(ago ?? 0))
            return TLPeerTrust(
                id: id,
                fingerprint: try TLSPKIFingerprint(
                    String(repeating: character, count: 64)),
                displayName: "Mac", state: .revoked,
                createdAt: revokedAt.addingTimeInterval(-2),
                activatedAt: revokedAt.addingTimeInterval(-1),
                revokedAt: ago == nil ? nil : revokedAt)
        }
        let url = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(version: 7, peerTrusts: [
                try revoked(recentID, "a", ago: 60),
                try revoked(oldID, "b", ago: window + 60),
            ]),
            to: url)
        let store = TLProductStore(configurationURL: url)
        _ = try store.load()
        let asked = RotorFSPeerControlServerTestBox(
            [UUID: RotorFSPeerControlRouteReach]())
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: store,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
            remoteRevoke: { peer, _, reach in
                asked.withLock { $0[peer.id] = reach }
                throw RotorFSPeerControlServerTestFailure(
                    description: "fixture peer stays offline")
            },
            rotationSlot: { 0 })
        maintainer.runPending()
        try check(
            asked.get() == [recentID: .anyLink, oldID: .cable],
            "a removal under a day old was held to the cable, or one past it still went out on every network")
        try check(
            RotorFSPeerRevocationMaintainer.noticeCrossesNetworks(
                try revoked(ago: window - 1), at: now) &&
                !RotorFSPeerRevocationMaintainer.noticeCrossesNetworks(
                    try revoked(ago: window), at: now) &&
                !RotorFSPeerRevocationMaintainer.noticeCrossesNetworks(
                    try revoked(ago: nil), at: now),
            "the notice's day on Ethernet and Wi-Fi is not the listeners' day")
    }

    // Revocation forgets that epoch's saved connections, so a Mac
    // trusted again shows one row per shared folder instead of a live row
    // beside a dead one from the revoked epoch. A connection something
    // still fences is kept, and the maintenance pass forgets it once the
    // fence clears. The fence here is the connection runtime lease a live
    // session holds; a mounted volume is the same refusal from
    // `removeConnection`, which no unit test can mount.
    //
    // The fixture holds a second trusted Mac with a saved connection of
    // its own, because forgetting is scoped by `peerTrustID` alone and a
    // revocation any authenticated peer can start must never reach
    // another Mac's records. The fenced connection is also named so that
    // it sorts first — connections are ordered by peer then share name —
    // so a forget that stopped at the first refusal would be seen.
    private static func testRevocationForgetsSavedConnections() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-revocation-forget-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let activatedAt = createdAt.addingTimeInterval(1)
        let fencedConnectionID = rotorFSTestUUID(9_001)
        let freeConnectionID = rotorFSTestUUID(9_002)
        let otherTrustID = rotorFSTestUUID(9_500)
        let otherConnectionID = rotorFSTestUUID(9_003)
        let otherFingerprint = String(repeating: "d", count: 64)

        func makeStore(_ name: String) throws -> TLProductStore {
            func peerTrust(
                _ id: UUID, _ fingerprintText: String, _ displayName: String,
                _ address: String, _ device: String
            ) throws -> TLPeerTrust {
                TLPeerTrust(
                    id: id,
                    fingerprint: try TLSPKIFingerprint(fingerprintText),
                    displayName: displayName, state: .active,
                    createdAt: createdAt, activatedAt: activatedAt,
                    routeHints: [TLPeerRouteHint(
                        host: address,
                        controlPort: RotorFSPeerControlConstants.controlPort,
                        directAddress: address, rdmaDevice: device,
                        authenticatedAt: createdAt)])
            }
            // An active trust without a complete activation transaction
            // does not load, so the second Mac brings its own.
            func transaction(
                _ id: UUID, _ trust: UUID, _ fingerprintText: String,
                _ peerName: String, _ address: String,
                _ linkLayerAddress: String, _ device: String,
                _ proofChallenge: String, _ receipts: (UUID, UUID),
                _ commitments: (UUID, UUID)
            ) throws -> TLPeerTrustTransaction {
                TLPeerTrustTransaction(
                    transactionID: id, trustID: trust,
                    localFingerprint: try TLSPKIFingerprint(fingerprint),
                    localName: "Studio",
                    peerFingerprint: try TLSPKIFingerprint(fingerprintText),
                    peerName: peerName, physicalAddress: address,
                    peerLinkLayerAddress: linkLayerAddress,
                    bridgeMember: "en7", rdmaDevice: device,
                    peerRDMACertificateFingerprint:
                        try TLSPKIFingerprint(fingerprintText),
                    physicalProofChallenge: proofChallenge,
                    localPreparationReceipt: receipts.0,
                    remotePreparationReceipt: receipts.1,
                    localActivationCommitment: commitments.0,
                    remoteActivationCommitment: commitments.1,
                    createdAt: createdAt,
                    expiresAt: createdAt.addingTimeInterval(300))
            }
            func connection(
                _ id: UUID, _ trust: UUID, _ peerName: String,
                _ shareName: String, _ share: UInt64
            ) -> TLRemoteMountDefinition {
                TLRemoteMountDefinition(
                    id: id, peerTrustID: trust,
                    remoteShareID: rotorFSTestUUID(share),
                    cachedPeerName: peerName, cachedShareName: shareName,
                    cachedPort: 7443, cachedAccess: .readWrite,
                    catalogObservedAt: activatedAt)
            }
            let url = root.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("config.json")
            try writeRotorFSTestConfiguration(
                TLProductConfiguration(
                    version: 7,
                    connections: [
                        connection(
                            fencedConnectionID, trustID, "MacBook",
                            "media", 9_101),
                        connection(
                            freeConnectionID, trustID, "MacBook",
                            "renders", 9_102),
                        connection(
                            otherConnectionID, otherTrustID, "Mini",
                            "archive", 9_103),
                    ],
                    peerTrusts: [
                        try peerTrust(
                            trustID, peerFingerprint, "MacBook",
                            "10.0.20.2", "rdma_en7"),
                        try peerTrust(
                            otherTrustID, otherFingerprint, "Mini",
                            "10.0.20.3", "rdma_en8"),
                    ],
                    peerTrustTransactions: [
                        try transaction(
                            requestID, trustID, peerFingerprint, "MacBook",
                            "10.0.20.2", "36:a0:02:0c:0d:40", "rdma_en7",
                            challenge,
                            (requesterReceipt, responderReceipt),
                            (requesterCommitment, responderCommitment)),
                        try transaction(
                            rotorFSTestUUID(9_510), otherTrustID,
                            otherFingerprint, "Mini",
                            "10.0.20.3", "36:a0:02:0c:0d:41", "rdma_en8",
                            String(repeating: "e", count: 64),
                            (rotorFSTestUUID(9_511),
                                rotorFSTestUUID(9_512)),
                            (rotorFSTestUUID(9_513),
                                rotorFSTestUUID(9_514))),
                    ]),
                to: url)
            let store = TLProductStore(configurationURL: url)
            _ = try store.load()
            return store
        }

        // The local Remove Trust: the App's trust verb ends in this
        // attempt.
        let localStore = try makeStore("local")
        let fence = try localStore
            .acquireConnectionRuntimeLease(id: fencedConnectionID)
        let runtimeRevocations = RotorFSPeerControlServerTestBox(0)
        _ = try localStore.transitionPeerTrust(
            id: trustID, from: .active, to: .revoking)
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: localStore,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in },
                revoke: { _ in runtimeRevocations.withLock { $0 += 1 } }),
            remoteRevoke: { _, _, _ in Date() },
            rotationSlot: { 0 })
        _ = try maintainer.attempt(trustID: trustID)
        try check(
            (try localStore.peerTrust(id: trustID).state) == .revoked &&
                (try localStore.peerTrust(id: trustID)
                    .remoteRevocationAcknowledgedAt) != nil &&
                Set(try localStore.load().connections.map(\.id)) ==
                    [fencedConnectionID, otherConnectionID],
            "Unpair kept an unfenced saved connection, forgot the fenced one, or reached another Mac's records")

        // The fence clears the way an eject clears it. Nothing else
        // revisits a fully acknowledged epoch, so the maintenance pass is
        // what forgets the record the user kept.
        fence.release()
        maintainer.runPending()
        try check(
            Set(try localStore.load().connections.map(\.id)) ==
                [otherConnectionID] &&
                runtimeRevocations.get() == 1,
            "the acknowledged epoch was not revisited once its fence cleared, or it repeated runtime removal")

        // The revocation the peer sends: the Mac that did not press
        // Remove Trust must not keep the rows the other one just lost.
        let remoteStore = try makeStore("remote")
        let service = try proofService(
            store: remoteStore,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: remoteStore,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let response = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeRequest(
                RotorFSPeerControlRevokeRequest(
                    transactionID: RotorFSPeerRevocationTransactionID
                        .make(for: trustID),
                    trustID: trustID, peerFingerprint: peerFingerprint))),
            context: proofContext())
        let revoked: Bool
        if case .revokeResponse(let value) = response.message {
            revoked = value.phase == .revoked
        } else {
            revoked = false
        }
        try check(
            revoked &&
                (try remoteStore.peerTrust(id: trustID).state) == .revoked &&
                Set(try remoteStore.load().connections.map(\.id)) ==
                    [otherConnectionID],
            "a revocation from the peer left this Mac's saved connections behind, or took another Mac's with them")
    }

    static func runHelperIfRequested() throws -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.count > 1,
              arguments[1] == "--hold-peer-control-config-lock" else {
            return false
        }
        guard arguments.count == 3 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper arguments are invalid")
        }
        let descriptor = open(
            arguments[2], O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        guard descriptor >= 0, fchmod(descriptor, 0o600) == 0,
              flock(descriptor, LOCK_EX) == 0 else {
            if descriptor >= 0 { close(descriptor) }
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper could not hold the lock")
        }
        defer {
            _ = flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        var ready: UInt8 = 0x4c
        guard Darwin.write(STDOUT_FILENO, &ready, 1) == 1 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper could not signal readiness")
        }
        var release: UInt8 = 0
        guard Darwin.read(STDIN_FILENO, &release, 1) == 1,
              release == 0x52 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper received no release")
        }
        return true
    }

    private static func testIndependentThunderboltDiscoveryUsesEachPort() throws {
        let interfaces = [UInt32(7), 8].map { index in
            RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en\(index)", interfaceIndex: index,
                address: "fe80::1%en\(index)",
                linkLayerAddress: "36:00:00:00:00:0\(index)")
        }
        let id = UUID(uuidString: "12345678-1234-4234-8234-123456789abc")!
        func endpoint(
            _ index: UInt32, address: String? = nil,
            identity: String? = nil, version: UInt16? = nil,
            port: UInt16? = nil, suffix: String = "en6"
        ) -> RotorFSPeerServiceEndpoint {
            RotorFSPeerServiceEndpoint(
                discoveryID: id, displayName: "Peer",
                serviceName: "rfs-\(id.uuidString.lowercased())-\(suffix)",
                hostName: "peer.local", address: address ?? "fe80::2%en\(index)",
                identityFingerprint: identity ?? peerFingerprint,
                port: port ?? RotorFSPeerControlConstants.controlPort,
                protocolVersion: version ?? RotorFSPeerControlConstants.version,
                interfaceIndex: index,
                linkLayerAddresses: ["36:00:00:00:00:06"])
        }
        let first = endpoint(7)
        let second = endpoint(8)
        let records: [UInt32: [RotorFSPeerServiceEndpoint]] = [
            7: [first, endpoint(7, suffix: "en1"),
                endpoint(7, address: "fe80:0:0:0:0:0:0:2%en7"),
                endpoint(7, address: "fe80::3%en8"),
                endpoint(7, address: "2001:db8::1%en7"),
                endpoint(7, identity: fingerprint),
                endpoint(7, version: RotorFSPeerControlConstants.version + 1),
                endpoint(7, port: RotorFSPeerControlConstants.controlPort + 1),
                second],
            8: [second, endpoint(8, suffix: "en1"), first]
        ]
        let browsed = RotorFSPeerControlServerTestBox([UInt32]())
        let diagnostics = RotorFSPeerControlServerTestBox([RotorFSPeerDiscoveryFailure]())
        let system = RotorFSPeerDiscoverySystem(
            interfaceIndex: { _ in 0 },
            browse: { index, _, _, timeout, _ in
                browsed.withLock { $0.append(index) }
                try check(timeout == 1.5, "a physical port lost its bounded browse budget")
                return records[index] ?? []
            },
            commandOutput: { _, _ in nil }, activeRDMADevices: { nil },
            linkClass: { _ in .unknown }, standaloneInterfaces: { interfaces })
        let candidates = try RotorFSPeerDiscovery(system: system)
            .independentThunderboltCandidates(
                fingerprint: peerFingerprint,
                diagnostic: { failure in diagnostics.withLock { $0.append(failure) } })
        try check(browsed.get() == [7, 8] && candidates.count == 2 &&
                  Set(candidates.map { "\($0.1)|\($0.0.address)" }) ==
                    ["rdma_en7|fe80::2%en7", "rdma_en8|fe80::2%en8"] &&
                  candidates.allSatisfy { $0.0.linkClass == .thunderbolt } &&
                  diagnostics.get().isEmpty,
                  "per-port discovery collapsed one peer's independent paths or admitted invalid advertisements")

        // Failure on either port must preserve the other port, including
        // when the failure occurs before any useful result has arrived.
        for failedIndex: UInt32 in [7, 8] {
            browsed.withLock { $0 = [] }
            diagnostics.withLock { $0 = [] }
            let partial = RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
                interfaceIndex: system.interfaceIndex,
                browse: { index, _, _, _, _ in
                    browsed.withLock { $0.append(index) }
                    if index == failedIndex {
                        throw RotorFSPeerDiscoveryError.browseFailed(-65537)
                    }
                    return records[index] ?? []
                }, commandOutput: system.commandOutput,
                activeRDMADevices: system.activeRDMADevices,
                linkClass: system.linkClass, standaloneInterfaces: system.standaloneInterfaces))
            let surviving = try partial.independentThunderboltCandidates(
                fingerprint: peerFingerprint,
                diagnostic: { failure in diagnostics.withLock { $0.append(failure) } })
            let successfulIndex: UInt32 = failedIndex == 7 ? 8 : 7
            let failure = diagnostics.get().only
            try check(browsed.get() == [7, 8] && surviving.count == 1 &&
                      surviving[0].1 == "rdma_en\(successfulIndex)" &&
                      surviving[0].0.address == "fe80::2%en\(successfulIndex)" &&
                      failure?.interfaceName == "en\(failedIndex)" &&
                      failure?.errorCode == -65537 &&
                      failure?.detail == RotorFSPeerDiscoveryError.browseFailed(-65537).localizedDescription,
                      "a failed physical browse discarded another port or hid its failure")
        }

        for cancelled in [false, true] {
            let stopped = RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
                interfaceIndex: system.interfaceIndex,
                browse: { index, _, _, _, _ in
                    if index == 8 {
                        if cancelled { throw CancellationError() }
                        throw RotorFSPeerDiscoveryError.localNetworkDenied
                    }
                    return records[index] ?? []
                }, commandOutput: system.commandOutput,
                activeRDMADevices: system.activeRDMADevices,
                linkClass: system.linkClass, standaloneInterfaces: system.standaloneInterfaces))
            do {
                _ = try stopped.independentThunderboltCandidates(fingerprint: peerFingerprint)
                throw RotorFSPeerControlServerTestFailure(
                    description: "permission denial or cancellation returned partial direct routes")
            } catch is CancellationError {
                try check(cancelled, "Local Network denial became cancellation")
            } catch RotorFSPeerDiscoveryError.localNetworkDenied {
                try check(!cancelled, "cancellation became Local Network denial")
            }
        }
        let stopRequested = RotorFSPeerControlServerTestBox(false)
        browsed.withLock { $0 = [] }
        let cancelledBetweenPorts = RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
            interfaceIndex: system.interfaceIndex,
            browse: { index, _, _, _, _ in
                browsed.withLock { $0.append(index) }
                stopRequested.withLock { $0 = true }
                return records[index] ?? []
            }, commandOutput: system.commandOutput,
            activeRDMADevices: system.activeRDMADevices,
            linkClass: system.linkClass, standaloneInterfaces: system.standaloneInterfaces))
        do {
            _ = try cancelledBetweenPorts.independentThunderboltCandidates(
                fingerprint: peerFingerprint, stopRequested: { stopRequested.get() })
            throw RotorFSPeerControlServerTestFailure(
                description: "an Agent stop returned partial direct routes")
        } catch is CancellationError {
            try check(browsed.get() == [7],
                      "discovery queried another physical port after the Agent stopped")
        }
    }

    private static func testStandaloneThunderboltEvidenceAndDiscovery() throws {
        typealias Interface = RotorFSInterfaceSnapshot.Interface
        typealias IPv6Address = RotorFSInterfaceSnapshot.IPv6Address
        let secured = UInt32(IN6_IFF_SECURED)
        let en7 = Interface(
            index: 7, isUp: true, isRunning: true,
            linkLayerAddress: "36:00:00:00:00:07",
            ipv6Addresses: [IPv6Address(address: "fe80::1%en7", flags: secured)])
        let reading = RotorFSInterfaceSnapshot(interfaces: [
            "bridge0": Interface(index: 27, isUp: true, isRunning: true),
            "bridge1": Interface(index: 28),
            "en0": Interface(
                index: 5, isUp: true, isRunning: true,
                linkLayerAddress: "36:00:00:00:00:10"),
            "en7": en7,
        ])
        let members: [String: Set<String>] = ["bridge0": ["en0"], "bridge1": []]
        func changing(
            _ change: (inout Interface) -> Void
        ) -> RotorFSInterfaceSnapshot {
            var interfaces = reading.interfaces
            change(&interfaces["en7", default: Interface()])
            return RotorFSInterfaceSnapshot(interfaces: interfaces)
        }
        func evidence(_ interfaces: RotorFSInterfaceSnapshot = reading,
                      devices: Set<String> = ["rdma_en7"],
                      members: [String: Set<String>]? = members)
            -> [RotorFSThunderboltInterfaceEvidence] {
            RotorFSThunderboltInterfaces.inventory(
                activeRDMADevices: devices, interfaces: interfaces,
                bridgeMembers: members)?.evidence ?? []
        }
        // Route liveness is a weaker reading than discovery eligibility:
        // is the cable in? A port that is up and running with its active
        // RDMA device holds the cable a saved route authenticated over,
        // whatever its metadata says about standing as evidence.
        func ports(_ interfaces: RotorFSInterfaceSnapshot = reading,
                   devices: Set<String> = ["rdma_en7"]) -> Set<String> {
            RotorFSThunderboltInterfaces.livePorts(
                activeRDMADevices: devices, interfaces: interfaces)
        }
        // A reading whose bridges could not be read answers nil, and a
        // complete one in which no port qualified answers an empty list.
        // A caller that acts on the ports has to tell them apart: a
        // reading that did not happen is no evidence that a cable moved.
        try check(RotorFSThunderboltInterfaces.inventory(
                      activeRDMADevices: ["rdma_en7"], interfaces: reading,
                      bridgeMembers: nil) == nil,
                  "a reading whose bridges could not be read was reported as a Mac holding no cable")
        try check(RotorFSThunderboltInterfaces.inventory(
                      activeRDMADevices: [], interfaces: reading,
                      bridgeMembers: members) ==
                    RotorFSThunderboltInventory(evidence: [], livePorts: []),
                  "a complete reading with no active device was reported as unreadable")
        try check(ports(devices: []).isEmpty,
                  "a complete reading with no active device held a live port")
        do {
            // No active device is a reading of its own: the interfaces are
            // not read at all, and the answer is an empty inventory rather
            // than none. The devices are the test's own, so no enumeration
            // thread runs against the probe budget.
            let interfaceReads = RotorFSPeerControlServerTestBox(0)
            try check(RotorFSThunderboltInterfaces.liveInventory(
                          activeRDMADevices: { [] },
                          interfaces: {
                              interfaceReads.withLock { $0 += 1 }
                              return nil
                          }) == RotorFSThunderboltInventory(evidence: [], livePorts: []) &&
                      interfaceReads.get() == 0,
                      "a Mac with no active device read its interfaces, or was reported as unreadable")
        }
        let verified = evidence()
        try check(verified.count == 1 && verified[0].rdmaDevice == "rdma_en7" &&
                  verified[0].interfaceIndex == 7 &&
                  verified[0].address == "fe80::1%en7" &&
                  verified[0].linkLayerAddress == "36:00:00:00:00:07",
                  "complete standalone evidence did not select the scoped physical port")
        let port = verified[0]
        for flag in [IN6_IFF_TENTATIVE, IN6_IFF_DUPLICATED, IN6_IFF_DETACHED] {
            try check(evidence(changing {
                $0.ipv6Addresses = [IPv6Address(
                    address: "fe80::1%en7", flags: secured | UInt32(flag))]
            }).isEmpty,
                "an IPv6 address flagged \(flag) authorized pairing before it was usable")
        }
        try check(evidence(changing {
            $0.ipv6Addresses = [IPv6Address(address: "fe80::1%en7", flags: nil)]
        }).isEmpty,
            "an IPv6 address whose flags could not be read authorized pairing")
        try check(evidence(changing {
            $0.ipv6Addresses.append(IPv6Address(
                address: "fe80::2%en7", flags: UInt32(IN6_IFF_TENTATIVE)))
        }) == verified,
            "a tentative second address took standing from the usable one")
        var withoutPort = reading.interfaces
        withoutPort["en7"] = nil
        try check(evidence(RotorFSInterfaceSnapshot(interfaces: withoutPort)).isEmpty &&
                  ports(RotorFSInterfaceSnapshot(interfaces: withoutPort)).isEmpty,
                  "a vanished RDMA interface retained physical authority")
        try check(evidence(changing { $0.index = 0 }).isEmpty,
                  "a port the reading gave no index was accepted")
        try check(evidence(members: ["bridge0": ["en0", "en7"], "bridge1": []]).isEmpty,
                  "a bridge member was admitted as standalone")
        try check(evidence(members: ["bridge0": ["en0"], "bridge1": ["en7"]]).isEmpty,
                  "a member of a different, down bridge was admitted as standalone")
        let redacted = changing { $0.linkLayerAddress = "02:00:00:00:00:00" }
        try check(evidence(redacted).isEmpty &&
            evidence(changing { $0.linkLayerAddress = nil }).isEmpty &&
            evidence(devices: []).isEmpty &&
            evidence(changing {
                $0.ipv6Addresses = [IPv6Address(address: "fe80::1%en8", flags: secured)]
            }).isEmpty &&
            evidence(changing {
                $0.ipv6Addresses = [IPv6Address(address: "2001:db8::1", flags: secured)]
            }).isEmpty,
            "missing physical MAC, RDMA evidence, or local link scope was accepted")
        try check(evidence(redacted).isEmpty && ports(redacted) == ["en7"],
                  "a redacted hardware address made the port the cable is in read as dead")
        // A development build's getifaddrs redacts every port; the
        // reading takes SystemConfiguration's address for it, and the
        // port stands as evidence again.
        let running = IFF_UP | IFF_RUNNING
        let list = RotorFSInterfaceListFixture()
        list.link("en0", index: 5, address: [0x02, 0, 0, 0, 0, 0], flags: running)
        list.link("en7", index: 7, address: [0x02, 0, 0, 0, 0, 0], flags: running)
        list.inet6("en7", "fe80::1", scope: 7, flags: running)
        func listed(_ hardwareAddresses: [String: String]) -> RotorFSInterfaceSnapshot? {
            RotorFSInterfaceSnapshot(
                entries: list.first, hardwareAddresses: { hardwareAddresses },
                addressFlags: { _, _ in secured })
        }
        guard let joined = listed([
                  "en0": "36:00:00:00:00:10", "en7": "36:00:00:00:00:07",
              ]),
              let unjoined = listed([:]) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a consistent interface list was read as no reading")
        }
        try check(evidence(joined) == verified && ports(joined) == ["en7"],
                  "SystemConfiguration's hardware address did not make a redacted port evidence")
        try check(evidence(unjoined).isEmpty && ports(unjoined) == ["en7"],
                  "a redacted port with no SystemConfiguration address stood as evidence")
        let secondAddress = changing {
            $0.ipv6Addresses.append(IPv6Address(address: "fe80::2%en7", flags: secured))
        }
        try check(evidence(secondAddress).isEmpty && ports(secondAddress) == ["en7"],
                  "a second link-local address made the port the cable is in read as dead")
        let stopped = changing { $0.isRunning = false }
        try check(evidence(stopped).isEmpty && ports(stopped).isEmpty,
                  "a port that is not running was read as holding a cable")
        try check(ports(changing { $0.isUp = false }).isEmpty &&
                  ports(devices: ["rdma_en7", "rdma_en0", "rdma_bridge0", "rdma_enX"]) ==
                    ["en7", "en0"],
                  "a port that is down, or a device that names no port, was read as holding a cable")
        // How a connection on en7 describes its endpoints. Built through
        // NWEndpoint, the fixture would depend on the Mac running it:
        // Network.framework drops a scope naming an interface the Mac doesn't
        // have, and "fe80::1%en7" then reads as an unscoped "fe80::1".
        let context = RotorFSPeerAuthenticatedContext(
            fingerprint: peerFingerprint, interfaceName: "en7",
            localEndpoint: "fe80::1%en7.19819",
            remoteEndpoint: "fe80::2%en7.45000")
        try check(RotorFSThunderboltInterfaces.matching(
            context: context, interfaces: verified) == port,
            "the bound scoped TLS endpoints did not match local physical evidence")
        do {
            let deviceReads = RotorFSPeerControlServerTestBox(0)
            TLRDMADeviceEnumeration.install {
                deviceReads.withLock { $0 += 1 }
                return []
            }
            defer { TLRDMADeviceEnumeration.install(nil) }
            for address in ["192.0.2.1:19819", "[2001:db8::1%en7]:19819"] {
                let ordinary = RotorFSPeerAuthenticatedContext(
                    fingerprint: peerFingerprint, interfaceName: "en7",
                    localEndpoint: address, remoteEndpoint: context.remoteEndpoint)
                try check(RotorFSThunderboltInterfaces.matching(context: ordinary) == nil,
                          "an ordinary network endpoint acquired standalone physical authority")
            }
            try check(deviceReads.get() == 0,
                      "an ordinary network request performed live RDMA inventory")
        }
        for remote in ["[fe80::2%en8]:45000", "[2001:db8::2%en7]:45000", "192.0.2.1:45000"] {
            let wrong = RotorFSPeerAuthenticatedContext(
                fingerprint: peerFingerprint, interfaceName: "en7",
                localEndpoint: context.localEndpoint, remoteEndpoint: remote)
            try check(RotorFSThunderboltInterfaces.matching(
                context: wrong, interfaces: verified) == nil,
                "a remote endpoint outside the observed physical scope was accepted")
        }
        try check(RotorFSThunderboltInterfaces.sameHost("fe80::2%en7", "fe80::2%en8") &&
                  !RotorFSThunderboltInterfaces.sameHost("fe80::2%en7", "fe80::3%en8"),
                  "cross-Mac scope translation changed the authenticated host address")
        let id = UUID(uuidString: "12345678-1234-4234-8234-123456789abc")!
        let endpoint = RotorFSPeerServiceEndpoint(
            discoveryID: id, displayName: "Peer", serviceName: "rfs-\(id.uuidString.lowercased())-en6",
            hostName: "peer.local", address: "fe80::2%en7", identityFingerprint: peerFingerprint,
            port: RotorFSPeerControlConstants.controlPort,
            protocolVersion: RotorFSPeerControlConstants.version, interfaceIndex: 7,
            linkLayerAddresses: ["36:00:00:00:00:06"])
        let peers = RotorFSPeerDiscovery.mapStandalone(endpoints: [endpoint], interface: port)
        try check(peers.count == 1 && peers[0].isEnabled && peers[0].bridgeMember == "en7" &&
                  peers[0].rdmaDevice == "rdma_en7",
                  "standalone Bonjour did not retain the observed local port")
        func advertised(_ id: UUID, address: String, fingerprint: String) -> RotorFSPeerServiceEndpoint {
            RotorFSPeerServiceEndpoint(
                discoveryID: id, displayName: "Peer", serviceName: "rfs-\(id.uuidString.lowercased())-en6",
                hostName: "peer.local", address: address, identityFingerprint: fingerprint,
                port: RotorFSPeerControlConstants.controlPort,
                protocolVersion: RotorFSPeerControlConstants.version, interfaceIndex: 7,
                linkLayerAddresses: ["36:00:00:00:00:06"])
        }
        let aliases = RotorFSPeerDiscovery.mapStandalone(endpoints: [endpoint,
            advertised(id, address: "fe80::3%en7", fingerprint: peerFingerprint)], interface: port)
        try check(aliases.count == 1 && aliases[0].isEnabled,
                  "address aliases of one identity were treated as multiple physical peers")
        let collision = RotorFSPeerDiscovery.mapStandalone(endpoints: [endpoint,
            advertised(UUID(), address: "fe80::3%en7", fingerprint: fingerprint)], interface: port)
        try check(collision.count == 2 && collision.allSatisfy {
            $0.mappingState == .ambiguous && !$0.isEnabled && $0.rdmaDevice == nil
        }, "two different peer identities claimed one standalone RDMA port")
        let otherPort = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en8", interfaceIndex: 8, address: "fe80::1%en8",
            linkLayerAddress: "36:00:00:00:00:08")
        try check(RotorFSPeerDiscovery.mapStandalone(
            endpoints: [endpoint], interface: otherPort).isEmpty,
            "a Bonjour observation on a different interface authorized a physical route")
        let discovery = RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
            interfaceIndex: { _ in 0 }, browse: { _, _, _, _, _ in [endpoint] },
            commandOutput: { _, _ in nil }, activeRDMADevices: { ["rdma_en7"] },
            linkClass: { _ in .unknown }, standaloneInterfaces: { verified },
            portLabel: { $0 == "en7" ? "Thunderbolt 4" : nil }))
        let discovered = try discovery.scan()
        let direct = try discovery.independentThunderboltCandidates(fingerprint: peerFingerprint)
        try check(discovered.peers.count == 1 && direct.count == 1 && direct[0].1 == "rdma_en7",
                  "standalone discovery still depended on bridge0 or lost a trusted IPv6 candidate")
        try check(discovered.peers.only?.linkCount == 1 &&
                  discovered.peers.only?.portLabel == "Thunderbolt 4",
                  "one cable to one Mac was counted as more than one link, or lost the port it arrived on")

        // Cables from the same Mac into three of this Mac's ports, one of
        // which answers twice with two hardware addresses for that Mac and
        // so carries nothing anything can run over. That is one Mac, so it
        // is one card: the lowest-numbered usable port's, carrying the count
        // of the links a pairing could take and the name of the port it
        // presents, and the RDMA device of that port and no other.
        //
        // The port numbers and the addresses disagree on purpose. en7's
        // contact carries the higher address, and `en10` precedes `en7` in
        // plain string order, so the card can land on en7 only by comparing
        // the two ports as numbers.
        let secondPort = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en10", interfaceIndex: 10, address: "fe80::1%en10",
            linkLayerAddress: "36:00:00:00:00:0a")
        let unusablePort = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en9", interfaceIndex: 9, address: "fe80::1%en9",
            linkLayerAddress: "36:00:00:00:00:09")
        @Sendable func perPort(
            _ interfaceIndex: UInt32, address: String,
            linkLayerAddress: String, identity: String
        ) -> RotorFSPeerServiceEndpoint {
            RotorFSPeerServiceEndpoint(
                discoveryID: id, displayName: "Peer",
                serviceName: "rfs-\(id.uuidString.lowercased())-en6",
                hostName: "peer.local", address: address,
                identityFingerprint: identity,
                port: RotorFSPeerControlConstants.controlPort,
                protocolVersion: RotorFSPeerControlConstants.version,
                interfaceIndex: interfaceIndex,
                linkLayerAddresses: [linkLayerAddress])
        }
        func portedDiscovery(
            portsOff: Set<String> = [],
            peerPorts: [RotorFSPeerPort]? = nil,
            identity: @escaping @Sendable (UInt32) -> String
        ) -> RotorFSPeerDiscovery {
            RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
                interfaceIndex: { _ in 0 },
                browse: { index, _, _, _, _ in
                    switch index {
                    case 7:
                        return [perPort(7, address: "fe80::3%en7",
                                        linkLayerAddress: "36:00:00:00:00:07",
                                        identity: identity(7))]
                    case 10:
                        return [perPort(10, address: "fe80::2%en10",
                                        linkLayerAddress: "36:00:00:00:00:0a",
                                        identity: identity(10))]
                    default:
                        return [
                            perPort(9, address: "fe80::4%en9",
                                    linkLayerAddress: "36:00:00:00:00:09",
                                    identity: identity(9)),
                            perPort(9, address: "fe80::5%en9",
                                    linkLayerAddress: "36:00:00:00:00:19",
                                    identity: identity(9)),
                        ]
                    }
                },
                commandOutput: { _, _ in nil },
                activeRDMADevices: {
                    ["rdma_en7", "rdma_en9", "rdma_en10"]
                },
                linkClass: { _ in .unknown },
                standaloneInterfaces: { [port, secondPort, unusablePort] },
                portLabel: { $0 == "en7" ? "Thunderbolt 4" : "Thunderbolt 3" },
                folderPortsOff: { portsOff },
                peerPorts: { $0 == peerFingerprint ? peerPorts : nil }))
        }
        let folded = try portedDiscovery(identity: { _ in peerFingerprint })
            .scan().peers.only
        try check(folded?.mappingState == .ready && folded?.isEnabled == true &&
                  folded?.bridgeMember == "en7" && folded?.rdmaDevice == "rdma_en7" &&
                  folded?.linkCount == 2 && folded?.standaloneLinkCount == 2 &&
                  folded?.portLabel == "Thunderbolt 4",
                  "cables to one Mac did not fold into one card on the lowest-numbered usable port")
        try check(folded?.folderLinkCount == 2,
                  "with every port on, every link may carry folders")
        // A port the user turned off for RotorFS is still a link: the Mac
        // is found and paired on it, and the card is unchanged. It is no
        // lane and no folder route, so the two counts a folder's route is
        // chosen by leave it out.
        let oneOff = try portedDiscovery(
            portsOff: ["en10"], identity: { _ in peerFingerprint }).scan().peers.only
        try check(oneOff?.isEnabled == true && oneOff?.bridgeMember == "en7" &&
                  oneOff?.linkCount == 2 && oneOff?.standaloneLinkCount == 1 &&
                  oneOff?.folderLinkCount == 1,
                  "a port that is off for folders was counted as a lane")
        let allOff = try portedDiscovery(
            portsOff: ["en7", "en10", "en3"], identity: { _ in peerFingerprint })
            .scan().peers.only
        try check(allOff?.isEnabled == true && allOff?.mappingState == .ready &&
                  allOff?.linkCount == 2 && allOff?.standaloneLinkCount == 0 &&
                  allOff?.folderLinkCount == 0 && allOff?.portLabel == "Thunderbolt 4",
                  "a Mac whose every port is off for folders must still be found for pairing, with no folder link")
        // Each link's two ends. This Mac's end is the port the contact was
        // found on. The other end is known once that Mac, paired with this
        // one, has listed its ports: the contact's hardware address is the
        // far port's own. A Mac that has listed nothing has every port on.
        try check(folded?.links == [
            RotorFSPeerLink(localPort: "en7", remotePort: nil, isOffHere: false),
            RotorFSPeerLink(localPort: "en10", remotePort: nil, isOffHere: false),
        ],
                  "a Mac that listed no port had a link's far end named: \(String(describing: folded?.links))")
        try check(oneOff?.links?.map(\.isOffHere) == [false, true] &&
                  oneOff?.links?.map(\.carriesFolders) == [true, false],
                  "a link on a port that is off here must say so")
        let farLeft = RotorFSPeerPort(
            receptacle: 1, face: "back", slot: "left",
            linkLayerAddress: "36:00:00:00:00:07", isOff: false)
        let farRight = RotorFSPeerPort(
            receptacle: 4, face: "back", slot: "right",
            linkLayerAddress: "36:00:00:00:00:0a", isOff: true)
        let unplugged = RotorFSPeerPort(
            receptacle: 2, face: "back", slot: "leftmiddle",
            linkLayerAddress: "36:00:00:00:00:99", isOff: true)
        let farOff = try portedDiscovery(
            peerPorts: [farLeft, unplugged, farRight],
            identity: { _ in peerFingerprint }).scan().peers.only
        try check(farOff?.isEnabled == true && farOff?.linkCount == 2 &&
                  farOff?.standaloneLinkCount == 1 &&
                  farOff?.folderLinkCount == 1 &&
                  farOff?.links == [
                      RotorFSPeerLink(
                          localPort: "en7", remotePort: farLeft, isOffHere: false),
                      RotorFSPeerLink(
                          localPort: "en10", remotePort: farRight, isOffHere: false),
                  ],
                  "a cable whose far port the other Mac turned off was counted as a lane: \(String(describing: farOff?.links))")
        // Every far port off: the Mac is still there to pair with, and no
        // link to it carries a folder.
        let allFarOff = try portedDiscovery(
            peerPorts: [
                RotorFSPeerPort(
                    receptacle: 1, face: nil, slot: nil,
                    linkLayerAddress: "36:00:00:00:00:07", isOff: true),
                farRight,
            ],
            identity: { _ in peerFingerprint }).scan().peers.only
        try check(allFarOff?.isEnabled == true && allFarOff?.linkCount == 2 &&
                  allFarOff?.folderLinkCount == 0 &&
                  allFarOff?.links?.allSatisfy { !$0.isOffHere } == true,
                  "a Mac that turned every port off must still be found, with no folder link")
        // What a paired Mac is told of this Mac's own ports: each
        // receptacle, where it is, its hardware address and whether it is
        // off. An address macOS shows in place of a real one is no address.
        let described = RotorFSLocalPortLayout.ports(
            [
                RotorFSThunderboltPort(
                    receptacle: 1, interfaceName: "en5", isLinked: true,
                    position: PortPosition(face: .back, slot: .leftMiddle)),
                RotorFSThunderboltPort(
                    receptacle: 2, interfaceName: "en6", isLinked: false),
                RotorFSThunderboltPort(
                    receptacle: 3, interfaceName: "en7", isLinked: false),
            ],
            addresses: [
                "en5": "36:A0:02:0C:0D:40", "en6": "02:00:00:00:00:00",
            ],
            off: [2])
        try check(described == [
            RotorFSPeerPort(
                receptacle: 1, face: "back", slot: "leftmiddle",
                linkLayerAddress: "36:a0:02:0c:0d:40", isOff: false),
            RotorFSPeerPort(
                receptacle: 2, face: nil, slot: nil,
                linkLayerAddress: nil, isOff: true),
            RotorFSPeerPort(
                receptacle: 3, face: nil, slot: nil,
                linkLayerAddress: nil, isOff: false),
        ], "this Mac's ports as a paired Mac is told them: \(described)")
        try RotorFSPeerControlCodec.validatePorts(described)
        // What each paired Mac last listed, as the Agent keeps it: the list
        // of its newest catalog, under its fingerprint in either case; none
        // once a catalog has none, or one out of its bounds; and nothing of
        // a Mac that is no longer paired. A list that differs from the last
        // is told, and one that does not is not.
        let layouts = RotorFSPeerPortLayouts()
        let changes = RotorFSPeerControlServerTestBox(0)
        let wentOff = RotorFSPeerControlServerTestBox(0)
        layouts.install(changed: { _, off in
            changes.withLock { $0 += 1 }
            if off { wentOff.withLock { $0 += 1 } }
        })
        func served(_ ports: [RotorFSPeerPort]?) -> RotorFSPeerControlCatalog {
            RotorFSPeerControlCatalog(
                revision: 1, observedAt: Date(timeIntervalSince1970: 1),
                shares: [], ports: ports)
        }
        layouts.record(fingerprint: peerFingerprint.uppercased(), catalog: served([farLeft]))
        try check(layouts.ports(fingerprint: peerFingerprint) == [farLeft] &&
                  changes.get() == 1,
                  "a paired Mac's port list must be kept under its fingerprint")
        layouts.record(fingerprint: peerFingerprint, catalog: served([farLeft]))
        try check(changes.get() == 1, "the same list again is no change")
        layouts.record(fingerprint: peerFingerprint, catalog: served([farLeft, farRight]))
        try check(layouts.ports(fingerprint: peerFingerprint) == [farLeft, farRight] &&
                  changes.get() == 2,
                  "a port the other Mac turned off or on must be told")
        layouts.record(fingerprint: peerFingerprint, catalog: served([farLeft, farLeft]))
        try check(layouts.ports(fingerprint: peerFingerprint) == nil &&
                  changes.get() == 3,
                  "a list out of its bounds must read as nothing known")
        layouts.record(fingerprint: peerFingerprint, catalog: served([farLeft]))
        layouts.record(fingerprint: "ab", catalog: served([farRight]))
        layouts.keep(fingerprints: ["AB"])
        try check(layouts.ports(fingerprint: peerFingerprint) == nil &&
                  layouts.ports(fingerprint: "ab") == [farRight],
                  "a Mac that is no longer paired must be forgotten")
        layouts.record(fingerprint: "ab", catalog: served(nil))
        try check(layouts.ports(fingerprint: "ab") == nil,
                  "a catalog with no list forgets the last one")
        // A port that went off in a Mac's list is told as that, whether the
        // list came with its catalog or with a request of its own; one
        // that came on, or was off already, is not.
        func listedPort(_ receptacle: Int, off: Bool) -> RotorFSPeerPort {
            RotorFSPeerPort(
                receptacle: receptacle, face: nil, slot: nil,
                linkLayerAddress: nil, isOff: off)
        }
        let offBefore = wentOff.get()
        layouts.record(fingerprint: "cd", ports: [listedPort(1, off: false), listedPort(2, off: true)])
        try check(wentOff.get() == offBefore,
                  "a first list says what is off, and not that a port went off")
        layouts.record(fingerprint: "cd", ports: [listedPort(1, off: true), listedPort(2, off: true)])
        try check(wentOff.get() == offBefore + 1, "a port that went off must be told")
        layouts.record(fingerprint: "cd", ports: [listedPort(1, off: false), listedPort(2, off: true)])
        layouts.record(fingerprint: "cd", ports: nil)
        layouts.record(fingerprint: "cd", ports: [listedPort(1, off: true), listedPort(2, off: true)])
        try check(wentOff.get() == offBefore + 1,
                  "a port that came on, a list withdrawn and the first list after it are no port that went off")
        // This Mac's own list, for the catalog requests it sends: none
        // until the Agent installs what reads it, and none out of bounds.
        try check(layouts.localPorts() == nil, "no list is sent before one can be read")
        let ownPort = listedPort(1, off: true)
        let twice = [ownPort, listedPort(1, off: false)]
        layouts.install(local: { [ownPort] })
        try check(layouts.localPorts() == [ownPort], "this Mac's list is sent")
        layouts.install(local: { twice })
        try check(layouts.localPorts() == nil, "a list out of its bounds is not sent")
        // A trust request names the port its sheet showed, and the scan
        // behind it presents that port's contact instead of the lowest:
        // the card is en10's, with the same count of links and en10's own
        // name and device. A named port the Mac is not on — and no name at
        // all — leaves the lowest-numbered port presenting the card, so a
        // request whose link has gone is refused rather than quietly
        // proved over another cable.
        let preferred = try portedDiscovery(identity: { _ in peerFingerprint })
            .scan(preferredPort: "en10").peers.only
        try check(preferred?.isEnabled == true &&
                  preferred?.bridgeMember == "en10" &&
                  preferred?.rdmaDevice == "rdma_en10" &&
                  preferred?.linkCount == 2 &&
                  preferred?.portLabel == "Thunderbolt 3",
                  "a scan for a named port did not present that port's card")
        let absentPort = try portedDiscovery(identity: { _ in peerFingerprint })
            .scan(preferredPort: "en8").peers.only
        try check(absentPort?.bridgeMember == "en7" &&
                  absentPort?.rdmaDevice == "rdma_en7" &&
                  absentPort?.linkCount == 2 &&
                  absentPort?.portLabel == "Thunderbolt 4",
                  "a scan for a port the Mac is not on did not fall back to the lowest-numbered one")
        let contested = try portedDiscovery(
            identity: { $0 == 7 ? peerFingerprint : fingerprint })
            .scan().peers.only
        try check(contested?.mappingState == .ambiguous &&
                  contested?.isEnabled == false && contested?.rdmaDevice == nil &&
                  contested?.disabledReason ==
                    "Conflicting identities use one discovery ID." &&
                  contested?.linkCount == 1 && contested?.portLabel == nil,
                  "two identities on one discovery ID produced a card a person could press")

        // The bridge and a standalone port are two links to one Mac as much
        // as two standalone ports are. The bridge member is the lower port
        // here, so it presents the card, and a bridge member is not a port
        // System Settings names: the count is two and there is no port name
        // for the sheet to say.
        let mixedBridge = """
            bridge0: flags=8863<UP,RUNNING>
            member: en5 flags=3<LEARNING,DISCOVER>
            Address cache:
                36:0:0:0:0:5 Vlan1 en5 100 flags=0<>
            nd6 options=201<PERFORMNUD,DAD>
            status: active
            """
        let mixed = try RotorFSPeerDiscovery(system: RotorFSPeerDiscoverySystem(
            interfaceIndex: { $0 == "bridge0" ? 27 : 0 },
            browse: { index, _, _, _, _ in
                index == 27 ? [RotorFSPeerServiceEndpoint(
                    discoveryID: id, displayName: "Peer",
                    serviceName: RotorFSPeerControlConstants
                        .physicalServiceName(discoveryID: id),
                    hostName: "peer.local", address: "10.0.20.5",
                    identityFingerprint: peerFingerprint,
                    port: RotorFSPeerControlConstants.controlPort,
                    protocolVersion: RotorFSPeerControlConstants.version,
                    interfaceIndex: 27,
                    linkLayerAddresses: ["36:00:00:00:00:05"])] :
                    [perPort(7, address: "fe80::2%en7",
                             linkLayerAddress: "36:00:00:00:00:07",
                             identity: peerFingerprint)]
            },
            commandOutput: { _, _ in mixedBridge },
            activeRDMADevices: { ["rdma_en5", "rdma_en7"] },
            linkClass: { _ in .unknown },
            standaloneInterfaces: { [port] },
            portLabel: { $0 == "en5" ? "Thunderbolt 4" : "Thunderbolt 3" }))
            .scan().peers.only
        try check(mixed?.mappingState == .ready && mixed?.isEnabled == true &&
                  mixed?.bridgeMember == "en5" && mixed?.rdmaDevice == "rdma_en5" &&
                  mixed?.linkCount == 2 && mixed?.standaloneLinkCount == 1 &&
                  mixed?.portLabel == nil,
                  "a Mac on the bridge and on a standalone port was not one card of two links, one of them a lane")
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local", identityFingerprint: fingerprint,
            hardwareModel: "Mac15,14")
        let configuration = RotorFSPeerControlListenerConfiguration(
            interface: RotorFSPeerControlInterfaceBinding(
                interfaceName: port.interfaceName, localAddress: port.address,
                linkLayerAddresses: [port.linkLayerAddress], standaloneInterface: port),
            metadata: metadata, contact: contact)
        try check(configuration.txtRecord["ll"] == port.linkLayerAddress &&
                  configuration.txtRecord["model"] == "Mac15,14" &&
                  configuration.requiredLocalEndpoint != nil &&
                  configuration.serviceName.hasSuffix("-en7"),
                  "standalone advertisement did not carry its own physical hints and IPv6 endpoint")
        let ordinary = RotorFSPeerControlServerAccessPolicy(peerTrust: { _, _ in nil })
        try check(!ordinary.permitsTLS(fingerprint: peerFingerprint, interfaceName: "en7"),
                  "an arbitrary en interface admitted a previously untrusted peer")
        let physicalReads = RotorFSPeerControlServerTestBox(0)
        let liveInterfaces = RotorFSPeerControlServerTestBox(verified)
        let physical = RotorFSPeerControlServerAccessPolicy(
            peerTrust: { _, _ in nil },
            standalonePairingAllowed: {
                physicalReads.withLock { $0 += 1 }
                return RotorFSThunderboltInterfaces.matching(
                    context: $0, interfaces: liveInterfaces.get()) != nil
            })
        try check(physical.permitsTLS(fingerprint: peerFingerprint, interfaceName: "en7",
                    standaloneListener: configuration.standaloneInterface != nil),
                  "verified standalone evidence did not permit the pairing TLS handshake")
        try check(!physical.permitsTLS(fingerprint: peerFingerprint, interfaceName: "en0") &&
                  physicalReads.get() == 0,
                  "TLS admission performed live topology inventory")

        let request = try RotorFSPeerControlCodec.encode(RotorFSPeerControlEnvelope(
            requestID: requestID, message: .describeRequest))
        let channel = RotorFSPeerControlServerFixtureChannel(
            context: context, reads: [request + request, request])
        let redundantReads = RotorFSPeerControlServerTestBox(0)
        var requestHandlers = handler().handlers
        requestHandlers.standalonePairingAllowed = { _ in
            redundantReads.withLock { $0 += 1 }
            return true
        }
        let session = RotorFSPeerControlIngressSession(channel: channel,
            handler: RotorFSPeerControlServiceHandler(handlers: requestHandlers),
            accessPolicy: physical)
        try check(try session.serveNext() && channel.writes.count == 2 &&
                  physicalReads.get() == 2 && redundantReads.get() == 0,
                  "physical inventory was duplicated or reused across requests in one TLS frame")
        var decoder = RotorFSPeerControlFrameDecoder()
        for data in channel.writes {
            guard let response = try decoder.append(data).only,
                  case .describeResponse = response.message else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "fresh physical admission did not reach the describe handler")
            }
        }
        liveInterfaces.withLock { $0 = [] }
        try expectFailure("a later request retained stale standalone pairing authority") {
            _ = try session.serveNext()
        }
        try check(physicalReads.get() == 3 && channel.writes.count == 2,
                  "an established TLS connection bypassed fresh physical admission")
    }

    /// The reading of a getifaddrs list: indices from the link-layer
    /// entries, scopes named through those indices, the kernel's embedded
    /// scope moved out of the address, and a list that contradicts itself
    /// read as no reading. The fixture's names are ones this Mac does not
    /// have, so an index or a scope that came from asking the system
    /// rather than from the list would come back empty.
    private static func testInterfaceSnapshotReadsOneList() throws {
        typealias Interface = RotorFSInterfaceSnapshot.Interface
        typealias IPv6Address = RotorFSInterfaceSnapshot.IPv6Address
        try check(if_nametoindex("rotorfsabsent7") == 0,
                  "the absent-interface name is unexpectedly live")
        let running = IFF_UP | IFF_RUNNING
        let list = RotorFSInterfaceListFixture()
        // An address may come before its interface's link entry.
        list.inet6("rotorfsabsent7", "fe80::1", embeddedScope: 70, flags: running)
        list.link("rotorfsabsent7", index: 70,
                  address: [0x36, 0, 0, 0, 0, 7], flags: running)
        list.inet6("rotorfsabsent7", "fe80::2", scope: 71, flags: running)
        list.inet6("rotorfsabsent7", "fe80::3", scope: 99, flags: running)
        list.inet6("rotorfsabsent7", "2001:db8::7", flags: running)
        list.inet("rotorfsabsent7", "192.0.2.7", flags: running)
        // A name long enough that the address runs past the struct.
        list.link("rotorfsabsentbridge71", index: 71,
                  address: [0x36, 0, 0, 0, 0, 0x71], flags: IFF_UP)
        list.link("rotorfsabsent72", index: 72, address: nil,
                  flags: running | IFF_LOOPBACK)
        list.inet6("rotorfsabsent72", "fe80::4", flags: running | IFF_LOOPBACK)
        list.inet6("rotorfsabsent73", "fe80::5", flags: running)
        // getifaddrs gives some processes the redacted address for every
        // port. SystemConfiguration's address stands in for a redacted
        // one, and for nothing else: not for a real address, and not
        // where the list gives none.
        list.link("rotorfsabsent74", index: 74,
                  address: [0x02, 0, 0, 0, 0, 0], flags: running)
        list.link("rotorfsabsent75", index: 75,
                  address: [0x02, 0, 0, 0, 0, 0], flags: running)
        let asked = RotorFSPeerControlServerTestBox([String]())
        let embedded = RotorFSPeerControlServerTestBox<[UInt8]?>(nil)
        let walks = RotorFSPeerControlServerTestBox(0)
        guard let reading = RotorFSInterfaceSnapshot(
            entries: list.first,
            hardwareAddresses: {
                walks.withLock { $0 += 1 }
                return [
                    "rotorfsabsent7": "36:00:00:00:00:99",
                    "rotorfsabsent72": "36:00:00:00:00:72",
                    "rotorfsabsent74": "36:00:00:00:00:74",
                ]
            },
            addressFlags: { name, address in
                var host = address.pointee.sin6_addr
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                _ = inet_ntop(AF_INET6, &host, &text, socklen_t(text.count))
                let value = String(cString: text)
                asked.withLock { $0.append(value + " " + name) }
                if value.hasPrefix("fe80:46::") {
                    embedded.withLock {
                        $0 = withUnsafeBytes(of: host) { Array($0[2...3]) }
                    }
                }
                return value == "fe80::2" ? UInt32(IN6_IFF_TENTATIVE) : 0
            }) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a consistent interface list was read as no reading")
        }
        try check(
            reading.interfaces["rotorfsabsent7"] == Interface(
                index: 70, isUp: true, isRunning: true,
                flags: UInt32(running),
                linkLayerAddress: "36:00:00:00:00:07",
                ipv4Addresses: ["192.0.2.7"],
                ipv6Addresses: [
                    IPv6Address(address: "fe80::1%rotorfsabsent7", flags: 0),
                    IPv6Address(
                        address: "fe80::2%rotorfsabsentbridge71",
                        flags: UInt32(IN6_IFF_TENTATIVE)),
                    IPv6Address(address: "2001:db8::7", flags: 0),
                ]),
            "an index, a scope, or an address did not come from the list itself")
        try check(
            reading.interfaces["rotorfsabsentbridge71"] == Interface(
                index: 71, isUp: true, isRunning: false,
                flags: UInt32(IFF_UP),
                linkLayerAddress: "36:00:00:00:00:71") &&
                reading.interfaces["rotorfsabsent72"] == Interface(
                    index: 72, isUp: true, isRunning: true, isLoopback: true,
                    flags: UInt32(running | IFF_LOOPBACK),
                    ipv6Addresses: [IPv6Address(
                        address: "fe80::4%rotorfsabsent72", flags: 0)]),
            "a long link entry, or an unscoped link-local address, was misread")
        // An interface with no link entry has no index, so its unscoped
        // link-local address takes no scope, as getnameinfo printed it.
        try check(
            reading.interfaces["rotorfsabsent73"] == Interface(
                isUp: true, isRunning: true, flags: UInt32(running),
                ipv6Addresses: [IPv6Address(address: "fe80::5", flags: 0)]),
            "an interface with no link entry acquired an index or a scope")
        try check(
            reading.interfaces["rotorfsabsent74"] == Interface(
                index: 74, isUp: true, isRunning: true, flags: UInt32(running),
                linkLayerAddress: "36:00:00:00:00:74") &&
                reading.interfaces["rotorfsabsent75"] == Interface(
                    index: 75, isUp: true, isRunning: true, flags: UInt32(running),
                    linkLayerAddress: "02:00:00:00:00:00") &&
                walks.get() == 1,
            "a redacted hardware address did not take SystemConfiguration's, took one it does not have, or asked for the walk more than once")
        // A list with no redacted address takes no walk at all.
        let real = RotorFSInterfaceListFixture()
        real.link("rotorfsabsent7", index: 70,
                  address: [0x36, 0, 0, 0, 0, 7], flags: running)
        real.link("rotorfsabsent72", index: 72, address: nil, flags: running)
        let realWalks = RotorFSPeerControlServerTestBox(0)
        let realReading = RotorFSInterfaceSnapshot(
            entries: real.first,
            hardwareAddresses: {
                realWalks.withLock { $0 += 1 }
                return [:]
            },
            addressFlags: { _, _ in 0 })
        try check(
            realReading?.interfaces["rotorfsabsent7"]?.linkLayerAddress ==
                "36:00:00:00:00:07" && realWalks.get() == 0,
            "a list with no redacted hardware address asked for a SystemConfiguration walk")
        try check(
            asked.get() == [
                "fe80:46::1 rotorfsabsent7", "fe80::2 rotorfsabsent7",
                "2001:db8::7 rotorfsabsent7", "fe80::4 rotorfsabsent72",
                "fe80::5 rotorfsabsent73",
            ] && embedded.get() == [0x00, 0x46],
            "the address flags were not read once per kept address, in the kernel's own form")
        try check(
            reading.interfaces["rotorfsabsent7"]?.ipv6Addresses.map(\.isUsable) ==
                [true, false, true] &&
                !IPv6Address(address: "fe80::1%en7", flags: nil).isUsable &&
                !IPv6Address(
                    address: "fe80::1%en7",
                    flags: UInt32(IN6_IFF_DUPLICATED)).isUsable &&
                !IPv6Address(
                    address: "fe80::1%en7",
                    flags: UInt32(IN6_IFF_DETACHED)).isUsable &&
                IPv6Address(
                    address: "fe80::1%en7",
                    flags: UInt32(IN6_IFF_SECURED | IN6_IFF_OPTIMISTIC)).isUsable,
            "an address was usable before duplicate address detection finished, or unusable after")

        let named = RotorFSInterfaceListFixture()
        named.link("rotorfsabsent7", index: 70, address: nil, flags: running)
        named.link("rotorfsabsent7", index: 70, address: nil, flags: running)
        let indexed = RotorFSInterfaceListFixture()
        indexed.link("rotorfsabsent7", index: 70, address: nil, flags: running)
        indexed.link("rotorfsabsent8", index: 70, address: nil, flags: running)
        try check(
            RotorFSInterfaceSnapshot(
                entries: named.first, hardwareAddresses: { [:] },
                addressFlags: { _, _ in 0 }) == nil &&
                RotorFSInterfaceSnapshot(
                    entries: indexed.first, hardwareAddresses: { [:] },
                    addressFlags: { _, _ in 0 }) == nil,
            "a list that named an interface twice, or gave two interfaces one index, was read as an answer")

        // A list of a thousand interfaces, each scoping one address to
        // itself and one to its neighbour, is read through the list's own
        // indices and asks for each address's flags exactly once.
        let wide = RotorFSInterfaceListFixture()
        let count = 1_000
        for number in 0..<count {
            let index = UInt16(1_000 + number)
            wide.link("rotorfsfixture\(number)", index: UInt32(index),
                      address: nil, flags: running)
            wide.inet6("rotorfsfixture\(number)", "fe80::1",
                       scope: UInt32(index), flags: running)
            wide.inet6("rotorfsfixture\(number)", "fe80::2",
                       scope: UInt32(1_000 + (number + 1) % count),
                       flags: running)
        }
        let flagReads = RotorFSPeerControlServerTestBox(0)
        let wideReading = RotorFSInterfaceSnapshot(
            entries: wide.first, hardwareAddresses: { [:] },
            addressFlags: { _, _ in
                flagReads.withLock { $0 += 1 }
                return 0
            })
        try check(
            wideReading?.interfaces.count == count && flagReads.get() == 2 * count &&
                (0..<count).allSatisfy { number in
                    wideReading?.interfaces["rotorfsfixture\(number)"] == Interface(
                        index: UInt32(1_000 + number), isUp: true, isRunning: true,
                        flags: UInt32(running),
                        ipv6Addresses: [
                            IPv6Address(
                                address: "fe80::1%rotorfsfixture\(number)", flags: 0),
                            IPv6Address(
                                address: "fe80::2%rotorfsfixture\((number + 1) % count)",
                                flags: 0),
                        ])
                },
            "a wide interface list was not read through its own indices, once per address")

        // The live reading agrees with the system about lo0, the one
        // interface every Mac holds and nothing changes underneath: its
        // index is the one its name resolves to, it reads as loopback, and
        // every address it holds — IPv4, IPv6, and scoped link-local —
        // prints as getnameinfo printed it. The fixtures above cover every
        // other shape a list can take.
        guard let live = RotorFSInterfaceSnapshot.read(),
              let loopback = live.interfaces["lo0"] else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the live interface list could not be read, or held no lo0")
        }
        let printed = liveNumericAddresses()["lo0"]
        try check(
            loopback.index != 0 && loopback.index == if_nametoindex("lo0") &&
                loopback.isUp && loopback.isRunning && loopback.isLoopback &&
                loopback.ipv4Addresses.contains("127.0.0.1") &&
                loopback.ipv6Addresses.contains(
                    IPv6Address(address: "::1", flags: 0)) &&
                loopback.ipv6Addresses.contains {
                    $0.address == "fe80::1%lo0" && $0.isUsable
                },
            "the live reading disagrees with the system about lo0's index or loopback")
        try check(
            Set(printed?.ipv4 ?? []) == Set(loopback.ipv4Addresses) &&
                Set(printed?.ipv6 ?? []) ==
                    Set(loopback.ipv6Addresses.map(\.address)),
            "the live reading printed an address of lo0 differently from getnameinfo")

        // This binary is one getifaddrs redacts on macOS 27.2, so the live
        // reading must hold every real address SystemConfiguration names:
        // the list's own where it gave a real one, SystemConfiguration's
        // where it gave the redacted one. The readings compared are taken
        // from one getifaddrs list and one SystemConfiguration walk, as
        // `read()` takes them, so an interface that comes, goes or changes
        // while the test runs cannot set one against the other. Only the
        // names are reported.
        var liveList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&liveList) == 0 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the live interface list could not be read")
        }
        defer { freeifaddrs(liveList) }
        let flagSocket = socket(AF_INET6, SOCK_DGRAM, 0)
        try check(flagSocket >= 0, "an IPv6 datagram socket did not open")
        defer { close(flagSocket) }
        let system = RotorFSInterfaceSnapshot.systemInterfaces().hardwareAddresses
        func liveReading(
            hardwareAddresses: [String: String]
        ) -> RotorFSInterfaceSnapshot? {
            RotorFSInterfaceSnapshot(
                entries: liveList, hardwareAddresses: { hardwareAddresses }
            ) { name, address in
                RotorFSInterfaceSnapshot.addressFlags(
                    descriptor: flagSocket, interfaceName: name,
                    address: address)
            }
        }
        guard let listed = liveReading(hardwareAddresses: [:]),
              let joined = liveReading(hardwareAddresses: system) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the live interface list could not be read")
        }
        let disagreeing = system.keys.sorted().filter { name in
            guard let own = listed.interfaces[name]?.linkLayerAddress else {
                return false
            }
            return joined.interfaces[name]?.linkLayerAddress !=
                (RotorFSPeerLinkLayerAddress.canonical(own) ?? system[name])
        }
        try check(
            !system.isEmpty && disagreeing.isEmpty,
            "SystemConfiguration named no hardware address, or the live reading " +
                "did not hold its address for \(disagreeing)")

        // `read()` makes that join with a walk of its own. The walks taken
        // before and after it name the interfaces SystemConfiguration held
        // throughout, and every one of those that `read()` lists with a
        // hardware address holds a real one, never the redacted one.
        guard let readJoined = RotorFSInterfaceSnapshot.read() else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the live interface list could not be read")
        }
        let walkedAfter = RotorFSInterfaceSnapshot.systemInterfaces().hardwareAddresses
        let held = system.keys.filter { walkedAfter[$0] != nil }.sorted()
            .compactMap { name in
                readJoined.interfaces[name]?.linkLayerAddress.map { (name, $0) }
            }
        let redacted = held.filter {
            RotorFSPeerLinkLayerAddress.canonical($0.1) == nil
        }.map(\.0)
        try check(
            !held.isEmpty && redacted.isEmpty,
            "the live reading held no hardware address SystemConfiguration names, " +
                "or held a redacted one for \(redacted)")
    }

    /// Every address of this Mac as getnameinfo prints it, by interface:
    /// the reading the listener used before it printed addresses itself.
    private static func liveNumericAddresses() -> [String: (ipv4: [String], ipv6: [String])] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [:] }
        defer { freeifaddrs(first) }
        var result = [String: (ipv4: [String], ipv6: [String])]()
        var cursor = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len), &host,
                socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if family == AF_INET {
                result[name, default: ([], [])].ipv4.append(String(cString: host))
            } else {
                result[name, default: ([], [])].ipv6.append(String(cString: host))
            }
        }
        return result
    }

    /// The IPv6 address flags are read with SIOCGIFAFLAG_IN6, which the
    /// snapshot builds the way the SDK's `_IOWR` does: the number is the
    /// one the C macro gives, and the kernel answers it on lo0 for ::1 and
    /// refuses an address lo0 does not hold and an interface that does not
    /// exist. The kernel gives ::1 no flags, so this shows only that the
    /// request succeeds; the flags it gives other addresses are checked
    /// against ifconfig.
    private static func testInterfaceAddressFlagsRequest() throws {
        try check(
            RotorFSInterfaceSnapshot.addressFlagsRequest == 0xc120_6949,
            "SIOCGIFAFLAG_IN6 is not the number the SDK's _IOWR gives")
        let descriptor = socket(AF_INET6, SOCK_DGRAM, 0)
        try check(descriptor >= 0, "an IPv6 datagram socket did not open")
        defer { close(descriptor) }
        var loopback = sockaddr_in6()
        loopback.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        loopback.sin6_family = sa_family_t(AF_INET6)
        loopback.sin6_addr = in6addr_loopback
        let flags = RotorFSInterfaceSnapshot.addressFlags(
            descriptor: descriptor, interfaceName: "lo0", address: &loopback)
        try check(
            flags.map {
                RotorFSInterfaceSnapshot.IPv6Address(
                    address: "::1", flags: $0).isUsable
            } == true,
            "the kernel gave no flags for ::1 on lo0, or flags that are not usable")
        var absent = loopback
        absent.sin6_addr.__u6_addr.__u6_addr8.15 = 9
        try check(
            RotorFSInterfaceSnapshot.addressFlags(
                descriptor: descriptor, interfaceName: "lo0",
                address: &absent) == nil &&
                RotorFSInterfaceSnapshot.addressFlags(
                    descriptor: descriptor, interfaceName: "rotorfsabsent7",
                    address: &loopback) == nil,
            "flags were read for an address or an interface the kernel does not have")

        // The kernel reads a name to its first NUL, so lo0 padded with NULs
        // is still lo0 to it. Padded to 15 bytes the name fits the request
        // and is answered; padded to the request's full 16 it leaves no
        // room for a terminator and is refused before it is sent.
        let padded = { (length: Int) in
            "lo0" + String(repeating: "\0", count: length - 3)
        }
        try check(
            RotorFSInterfaceSnapshot.addressFlags(
                descriptor: descriptor, interfaceName: padded(15),
                address: &loopback) == 0 &&
                RotorFSInterfaceSnapshot.addressFlags(
                    descriptor: descriptor, interfaceName: padded(16),
                    address: &loopback) == nil,
            "a name with no room for its terminator was sent, or one that fits was refused")
    }

    /// The flags the kernel gives an address reach the snapshot as the
    /// kernel gave them. ifconfig prints them as words, and two of those
    /// words, secured and autoconf, last as long as the address does, so a
    /// reading of each taken a moment apart agrees on them. For every
    /// address that both the live snapshot and ifconfig hold, the snapshot
    /// carries those two bits exactly where ifconfig prints their words.
    /// lo0's two addresses carry neither word and must be among those
    /// compared, which shows the two readings were matched up at all. A
    /// Mac with no secured or autoconfigured address compares only flags
    /// of zero, and passes.
    private static func testInterfaceAddressFlagsAgreeWithIfconfig() throws {
        let words = [
            "secured": UInt32(IN6_IFF_SECURED),
            "autoconf": UInt32(IN6_IFF_AUTOCONF),
        ]
        let compared = words.values.reduce(0, |)
        // ifconfig runs under the hang guard rather than the product's
        // two seconds: a loaded host may be slow to start it.
        guard let live = RotorFSInterfaceSnapshot.read(),
              let printed = RotorFSPeerReadOnlyCommand.output(
                "/sbin/ifconfig", ["-a"], timeout: hangGuard) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the live interface list or ifconfig could not be read")
        }
        var printedFlags = [String: UInt32]()
        var interfaceName = ""
        for line in printed.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if line.first?.isWhitespace == false {
                interfaceName = String(line.prefix { $0 != ":" })
            } else if fields.count >= 2, fields[0] == "inet6" {
                printedFlags[interfaceName + " " + fields[1]] =
                    fields.dropFirst(2).reduce(0) { $0 | (words[String($1)] ?? 0) }
            }
        }
        var matched = Set<String>()
        for (name, interface) in live.interfaces {
            for address in interface.ipv6Addresses {
                let key = name + " " + address.address
                guard let expected = printedFlags[key] else { continue }
                try check(
                    address.flags.map { $0 & compared } == expected,
                    "the snapshot read \(key) with flags \(String(describing: address.flags)), " +
                        "where ifconfig printed secured or autoconf differently")
                matched.insert(key)
            }
        }
        try check(
            matched.isSuperset(of: ["lo0 ::1", "lo0 fe80::1%lo0"]),
            "the snapshot and ifconfig did not both hold lo0's two IPv6 addresses")
    }

    /// Bridge membership is read from `ifconfig bridgeN` for each bridge in
    /// a reading, and kept for that reading for at most thirty seconds: an
    /// unchanged reading spawns nothing, a changed one or an old answer
    /// reads the bridges again, and a bridge that cannot be read is no
    /// answer and is not kept.
    private static func testBridgeMembershipIsReadOncePerReading() throws {
        typealias Interface = RotorFSInterfaceSnapshot.Interface
        let configured = """
            bridge0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
            \toptions=63<RXCSUM,TXCSUM,TSO4,TSO6>
            \tether 36:a0:01:0a:0b:00
            \tConfiguration:
            \t\tid 0:0:0:0:0:0 priority 0 hellotime 0 fwddelay 0
            \t\tmaxage 0 holdcnt 0 proto stp maxaddr 256 timeout 1200
            \t\troot id 0:0:0:0:0:0 priority 0 ifcost 0 port 0
            \t\tipfilter disabled flags 0x0
            \tmember: en2 flags=3<LEARNING,DISCOVER>
            \t        ifmaxaddr 0 port 16 priority 0 path cost 0
            \tAddress cache:
            \t\t36:a0:01:0a:0b:04 Vlan1 en2 100 flags=0<>
            \tnd6 options=201<PERFORMNUD,DAD>
            \tmedia: <unknown type>
            \tstatus: active
            """
        let idle = """
            bridge1: flags=8802<BROADCAST,SIMPLEX,MULTICAST> mtu 1500
            \tConfiguration:
            \t\tid 0:0:0:0:0:0 priority 0 hellotime 0 fwddelay 0
            \tstatus: inactive
            """
        let names: Set<String> = ["bridge0", "bridge1", "en2", "en7"]
        let members = RotorFSBridgeMembership.members(
            of:in:interfaceNames:)
        try check(
            members("bridge0", configured, names) == ["en2"] &&
                members("bridge1", idle, names) == [],
            "a complete bridge reading did not name its members")
        try check(
            members("bridge0", configured.replacingOccurrences(
                of: "\tConfiguration:\n", with: ""), names) == nil,
            "a bridge whose configuration could not be read was read as an answer")
        try check(
            members("bridge0", configured, ["bridge0", "en7"]) == nil,
            "a member the reading does not hold was accepted from a bridge read after it")
        try check(
            members("bridge0", configured.replacingOccurrences(
                of: "member: en2 flags=3<LEARNING,DISCOVER>",
                with: "member: en2"), names) == nil &&
                members("bridge0", configured + "\nbridge0: flags=0<> mtu 1500",
                        names) == nil &&
                members("bridge1", configured, names) == nil &&
                members("bridge0", "\tmember: en2 flags=3<LEARNING,DISCOVER>",
                        names) == nil &&
                members("bridge0", "", names) == nil,
            "a bridge reading with a malformed member, a second header, another bridge's header, or no header was accepted")

        let second: UInt64 = 1_000_000_000
        let clock = RotorFSPeerControlServerTestBox<UInt64>(1_000 * second)
        let outputs = RotorFSPeerControlServerTestBox<[String: String]>(
            ["bridge0": configured, "bridge1": idle])
        let spawned = RotorFSPeerControlServerTestBox([String]())
        let membership = RotorFSBridgeMembership(
            commandOutput: { executable, arguments in
                spawned.withLock {
                    $0.append(([executable] + arguments).joined(separator: " "))
                }
                return outputs.get()[arguments.first ?? ""]
            },
            now: { clock.get() })
        let running = Interface(index: 7, isUp: true, isRunning: true)
        let reading = RotorFSInterfaceSnapshot(interfaces: [
            "bridge0": Interface(index: 27, isUp: true, isRunning: true),
            "bridge1": Interface(index: 28),
            "en2": Interface(index: 2, isUp: true, isRunning: true),
            "en7": running,
        ])
        let expected: [String: Set<String>] = ["bridge0": ["en2"], "bridge1": []]
        try check(
            membership.allMembers(of: reading) == expected &&
                spawned.get() == ["/sbin/ifconfig bridge0", "/sbin/ifconfig bridge1"],
            "each bridge of the reading was not read once")
        clock.withLock { $0 += 29 * second }
        try check(
            membership.allMembers(of: reading) == expected && spawned.get().count == 2,
            "an unchanged reading spawned ifconfig again within thirty seconds")
        // A port that joins a bridge turns promiscuous, and changes no
        // address: the raw flags still make it a different reading.
        var promiscuous = reading.interfaces
        promiscuous["en7"]?.flags = UInt32(IFF_PROMISC)
        try check(
            membership.allMembers(of: RotorFSInterfaceSnapshot(interfaces: promiscuous)) ==
                expected && spawned.get().count == 4,
            "a reading whose flags changed took the membership of the earlier one")
        var changedInterfaces = reading.interfaces
        changedInterfaces["en7"]?.ipv6Addresses = [
            RotorFSInterfaceSnapshot.IPv6Address(address: "fe80::1%en7", flags: 0),
        ]
        let changed = RotorFSInterfaceSnapshot(interfaces: changedInterfaces)
        try check(
            membership.allMembers(of: changed) == expected && spawned.get().count == 6,
            "a reading whose addresses changed took the membership of the earlier one")
        clock.withLock { $0 += 30 * second + 1 }
        try check(
            membership.allMembers(of: changed) == expected && spawned.get().count == 8,
            "a membership older than thirty seconds was taken back")
        var unbridged = reading.interfaces
        unbridged["bridge0"] = nil
        unbridged["bridge1"] = nil
        try check(
            membership.members(of: RotorFSInterfaceSnapshot(interfaces: unbridged)).isEmpty &&
                spawned.get().count == 8,
            "a reading with no bridge spawned ifconfig")
        // One bridge that cannot be read takes no other bridge's reading
        // with it, and is no answer for a caller that needs every bridge.
        // It is kept for a moment, so one pass reads the bridges once, and
        // read again after.
        outputs.withLock { $0["bridge1"] = nil }
        let failed = membership.members(of: reading)
        try check(
            failed.keys.sorted() == ["bridge0", "bridge1"] &&
                failed["bridge0"]! == ["en2"] && failed["bridge1"]! == nil &&
                membership.allMembers(of: reading) == nil &&
                spawned.get().count == 10,
            "a bridge that could not be read took another with it, or was read twice in one pass")
        clock.withLock { $0 += RotorFSBridgeMembership.failedAgeNanoseconds + 1 }
        try check(
            membership.allMembers(of: reading) == nil && spawned.get().count == 12,
            "a bridge that could not be read was not read again")
        outputs.withLock { $0["bridge1"] = idle }
        clock.withLock { $0 += RotorFSBridgeMembership.failedAgeNanoseconds + 1 }
        try check(
            membership.allMembers(of: reading) == expected && spawned.get().count == 14,
            "a bridge that could be read again was not read")

        // The live bridges read as complete answers on this Mac, whatever
        // bridges it has. A bridge that moved between the reading and the
        // command leaves the next reading different from it, so the
        // bridges are read again for as long as each reading differs from
        // the one before, up to the hang guard: a failure the interfaces
        // did not change for is not one a move explains. Each command runs
        // under the guard too, rather than the product's two seconds.
        var liveMembers: [String: Set<String>]?
        var liveReading: RotorFSInterfaceSnapshot?
        var triedReading: RotorFSInterfaceSnapshot?
        let liveDeadline = DispatchTime.now() + hangGuard
        repeat {
            triedReading = liveReading
            liveReading = RotorFSInterfaceSnapshot.read()
            liveMembers = liveReading.flatMap {
                RotorFSBridgeMembership(
                    commandOutput: {
                        RotorFSPeerReadOnlyCommand.output(
                            $0, $1, timeout: hangGuard)
                    },
                    now: { DispatchTime.now().uptimeNanoseconds }).allMembers(of: $0)
            }
        } while liveMembers == nil && liveReading != nil &&
            liveReading != triedReading && DispatchTime.now() < liveDeadline
        let liveNames = Set(liveReading?.interfaces.keys.map { $0 } ?? [])
        try check(
            liveMembers.map { members in
                Set(members.keys) == liveNames.filter { $0.hasPrefix("bridge") } &&
                    members.values.allSatisfy { $0.isSubset(of: liveNames) }
            } == true,
            "this Mac's bridges could not be read as complete answers")
    }

    /// A reported change is read at once and again two and six seconds
    /// later, as a start is; a pass that failed is read again a second
    /// later; with none of these, the interfaces are read every ten
    /// seconds, or every five where changes cannot be reported.
    private static func testListenerRefreshSchedule() throws {
        typealias Schedule = RotorFSPeerControlListenerRefreshSchedule
        let second: UInt64 = 1_000_000_000
        let start = 1_000 * second
        var schedule = Schedule(interval: Schedule.observedInterval, now: start)
        try check(
            schedule.nextRefresh == start + 10 * second &&
                !schedule.isDue(at: start + 9 * second) &&
                schedule.isDue(at: start + 10 * second),
            "an idle server did not read its interfaces every ten seconds")
        schedule.refreshed(at: start + 10 * second)
        try check(
            schedule.nextRefresh == start + 20 * second,
            "the idle fallback did not restart from the refresh")

        let event = start + 14 * second
        schedule.interfacesChanged(at: event)
        try check(
            schedule.isDue(at: event) && schedule.nextRefresh == event,
            "a reported change was not read at once")
        schedule.refreshed(at: event)
        try check(
            schedule.nextRefresh == event + 2 * second &&
                !schedule.isDue(at: event + 2 * second - 1),
            "a reported change was not read again two seconds later")
        schedule.refreshed(at: event + 2 * second)
        try check(
            schedule.nextRefresh == event + 6 * second,
            "a reported change was not read again six seconds later")
        schedule.refreshed(at: event + 6 * second)
        try check(
            schedule.nextRefresh == event + 16 * second && schedule.followUps.isEmpty,
            "the follow-ups did not give way to the idle fallback")

        // A refresh that ran late covers every follow-up it passed, and a
        // later change starts its own follow-ups in place of the first's.
        let late = event + 100 * second
        schedule.interfacesChanged(at: late)
        schedule.refreshed(at: late + 7 * second)
        try check(
            schedule.nextRefresh == late + 17 * second,
            "a late refresh left the follow-ups it covered pending")
        let repeated = late + 100 * second
        schedule.interfacesChanged(at: repeated)
        schedule.refreshed(at: repeated)
        schedule.interfacesChanged(at: repeated + second)
        try check(
            schedule.nextRefresh == repeated + second &&
                schedule.followUps == [
                    repeated + second, repeated + 3 * second, repeated + 7 * second,
                ],
            "a second change did not restart the follow-ups")

        var started = Schedule(interval: Schedule.observedInterval, now: start)
        started.started(at: start)
        try check(
            started.followUps == [start + 2 * second, start + 6 * second] &&
                started.nextRefresh == start + 2 * second,
            "a server that started did not read its interfaces again two and six seconds later")
        started.refreshFailed(at: start + 2 * second)
        try check(
            started.followUps == [start + 3 * second, start + 6 * second] &&
                started.nextRefresh == start + 3 * second,
            "a pass that failed was not read again a second later")
        started.refreshFailed(at: start + 5 * second + second / 2)
        try check(
            started.followUps == [start + 6 * second + second / 2],
            "a retry did not take the place of the follow-up it passed")

        var polled = Schedule(interval: Schedule.polledInterval, now: start)
        try check(polled.nextRefresh == start + 5 * second,
                  "a server without change reports did not poll every five seconds")
        polled.refreshed(at: start + 5 * second)
        try check(polled.nextRefresh == start + 10 * second,
                  "the poll did not restart from the refresh")

        // Outside a sandbox the store can be created and watched.
        let changes = RotorFSPeerControlInterfaceChanges { _ in }
        try check(changes != nil,
                  "SystemConfiguration refused the interface change notifications")
        changes?.cancel()
        // A report names the interfaces whose entities changed; the
        // interface list itself names none.
        try check(
            RotorFSPeerControlInterfaceChanges.interfaceNames(in: [
                "State:/Network/Interface/en0/Link",
                "State:/Network/Interface/en0/IPv4",
                "State:/Network/Interface/bridge0/IPv6",
                "State:/Network/Interface",
                "Setup:/Network/Interface/en1/Link",
            ]) == ["en0", "bridge0"],
            "the changed interfaces were not read from the reported keys")
        // SystemConfiguration anchors the entity pattern; the names it
        // watches are the ports RotorFS can listen on, not AWDL's.
        let watched = try NSRegularExpression(
            pattern: "^" + RotorFSPeerControlInterfaceChanges.watchedInterfaceRegex + "$")
        let matches = { (name: String) in
            watched.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        try check(
            ["en0", "en12", "bridge0"].allSatisfy(matches) &&
                !["awdl0", "llw0", "utun3", "lo0", "anpi0"].contains(where: matches),
            "the interface change notifications watch the wrong interfaces")
    }

    private static func testMetadataAndListenerPolicy() throws {
        try check(
            TLProductStore.maximumShares ==
                RotorFSPeerControlConstants.maximumCatalogShares,
            "the persisted share bound and catalog bound differ")
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let repeated = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        // The fingerprint's first 16 bytes in order, shaped as a version 5
        // UUID; a fingerprint of distinct bytes shows the order and which
        // bytes are read.
        try check(
            metadata.discoveryID == repeated.discoveryID &&
                RotorFSPeerControlConstants.discoveryID(
                    fingerprint: (0..<32).map {
                        String(format: "%02x", $0)
                    }.joined()) == UUID(
                        uuidString: "00010203-0405-5607-8809-0a0b0c0d0e0f") &&
                RotorFSPeerControlConstants.discoveryID(
                    fingerprint: fingerprint.uppercased()) == nil,
            "the identity-derived discovery ID is not stable, or reads the wrong bytes")
        try check(
            metadata.hardwareModel == nil &&
                metadata.description.hardwareModel == nil,
            "a Mac without a readable model code described one")
        let modeled = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint,
            hardwareModel: " Mac15,14\n")
        try check(
            modeled.discoveryID == metadata.discoveryID &&
                modeled.hardwareModel == "Mac15,14" &&
                modeled.description.hardwareModel == "Mac15,14" &&
                modeled.description.discoveryID == metadata.discoveryID,
            "the model code did not reach the describe response")

        // What each listener announces. A pairing listener — the bridge or
        // a verified standalone port — carries the identity a Mac reads
        // before it pairs, and the contact tag. Ethernet and Wi-Fi carry
        // the version and the tag, and nothing that says which Mac it is.
        let bridgeLinks = ["36:a0:01:0a:0b:00", "36:a0:01:0a:0b:04"]
        let bridge = RotorFSPeerControlInterfaceBinding(
            interfaceName: "bridge0", localAddress: "10.0.20.2",
            linkLayerAddresses: bridgeLinks)
        let portEvidence = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "en7", interfaceIndex: 7,
            address: "fe80::1%en7", linkLayerAddress: "36:a0:01:0a:0b:07")
        let port = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: portEvidence.address,
            linkLayerAddresses: [portEvidence.linkLayerAddress],
            standaloneInterface: portEvidence)
        let ethernet = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.23")
        // An unverified Thunderbolt port, or any other interface that
        // somehow holds a hardware address, is still Ethernet to peer
        // control.
        let wifi = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en1", localAddress: "192.168.1.22",
            linkLayerAddresses: ["22:a0:03:0e:0f:d1"])
        let tag = [
            "v": "\(RotorFSPeerControlConstants.version)",
            "n": contact.nonce, "t": contact.tag,
        ]
        let identity = tag.merging([
            "id": metadata.discoveryID.uuidString.lowercased(),
            "name": "Studio", "fp": fingerprint,
        ]) { $1 }
        func record(
            _ binding: RotorFSPeerControlInterfaceBinding,
            _ metadata: RotorFSPeerControlServerMetadata
        ) -> RotorFSPeerControlListenerConfiguration {
            RotorFSPeerControlListenerConfiguration(
                interface: binding, metadata: metadata, contact: contact)
        }
        try check(
            record(bridge, metadata).txtRecord == identity.merging([
                "ll": bridgeLinks.joined(separator: ","),
            ]) { $1 } &&
                record(port, metadata).txtRecord == identity.merging([
                    "ll": portEvidence.linkLayerAddress,
                ]) { $1 } &&
                record(bridge, modeled).txtRecord == identity.merging([
                    "ll": bridgeLinks.joined(separator: ","),
                    "model": "Mac15,14",
                ]) { $1 } &&
                record(port, modeled).txtRecord["model"] ==
                    "Mac15,14",
            "a Thunderbolt record does not carry exactly the identity, its hints and the tag")
        try check(
            [ethernet, wifi].allSatisfy { binding in
                [metadata, modeled].allSatisfy {
                    record(binding, $0).txtRecord == tag &&
                        record(binding, $0).serviceName ==
                            "rfs-\(contact.nonce)"
                }
            },
            "an Ethernet or Wi-Fi record carries more than the version and the tag, or a name that says which Mac it is")
        try check(
            record(bridge, metadata).serviceName ==
                RotorFSPeerControlConstants.physicalServiceName(
                    discoveryID: metadata.discoveryID) &&
                record(port, metadata).serviceName ==
                    "rfs-\(metadata.discoveryID.uuidString.lowercased())-en7",
            "a Thunderbolt record is not under the name the pairing scan looks for")
        for unbounded in [
            String(repeating: "M", count: 65),
            "Mac\nStudio", "   ", "",
        ] {
            let dropped = try RotorFSPeerControlServerMetadata(
                displayName: "Studio", hostName: "peer-a.local",
                identityFingerprint: fingerprint, hardwareModel: unbounded)
            try check(
                dropped.hardwareModel == nil &&
                    record(bridge, dropped).txtRecord["model"] == nil,
                "an unbounded hardware model was advertised")
        }
        try check(
            RotorFSHardwareModel.bounded(
                String(repeating: "界", count: 21)) == String(
                    repeating: "界", count: 21) &&
                RotorFSHardwareModel.bounded(
                    String(repeating: "界", count: 22)) == nil,
            "the hardware model bound is not 64 UTF-8 bytes")
        // This Mac advertises its model code, such as "Mac15,14" or a
        // virtual Mac's "VirtualMac2,1", never the marketing name.
        try check(
            RotorFSHardwareModel.current().map {
                $0.range(of: #"^[A-Za-z]+[0-9]+,[0-9]+$"#,
                         options: .regularExpression) != nil
            } == true,
            "this Mac does not advertise its hw.model code")
        let listener = record(bridge, metadata)
        try check(
            listener.localAddress == "10.0.20.2",
            "the listener does not bind the address of its interface")
        // The real listener refuses any other policy in its initializer, and
        // no suite opens one, so the configuration is checked against it here.
        try check(
            listener.port == RotorFSPeerControlConstants.controlPort &&
                listener.minimumTLSVersion == "1.3" &&
                listener.maximumTLSVersion == "1.3" &&
                listener.requiresPeerCertificate &&
                listener.allowLocalEndpointReuse &&
                listener.serviceType == RotorFSPeerControlConstants.serviceType &&
                listener.serviceDomain == RotorFSPeerControlConstants.serviceDomain,
            "the listener configuration does not carry the fixed policy its listener requires, or advertises another service than the browse finds")
        let unicode = record(
            RotorFSPeerControlInterfaceBinding(
                interfaceName: String(repeating: "界", count: 20),
                localAddress: "fe80::1%en9",
                standaloneInterface: RotorFSThunderboltInterfaceEvidence(
                    interfaceName: String(repeating: "界", count: 20),
                    interfaceIndex: 9, address: "fe80::1%en9",
                    linkLayerAddress: "36:a0:01:0a:0b:09")),
            metadata)
        try check(
            listener.serviceName.utf8.count <= 63 &&
                unicode.serviceName.utf8.count <= 63 &&
                record(wifi, metadata).serviceName.utf8.count <= 63 &&
                String(data: Data(unicode.serviceName.utf8),
                       encoding: .utf8) == unicode.serviceName,
            "per-interface DNS-SD names are not bounded or UTF-8 safe")
        let namedAddress = record(
            RotorFSPeerControlInterfaceBinding(
                interfaceName: "en2", localAddress: "peer-a.local"),
            metadata)
        try check(
            namedAddress.requiredLocalEndpoint == nil,
            "a non-numeric local listener address was accepted")
        guard let requiredEndpoint = listener.requiredLocalEndpoint,
              case .hostPort(let requiredHost, let requiredPort) =
                requiredEndpoint else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the listener has no required local endpoint")
        }
        try check(
            requiredHost == NWEndpoint.Host("10.0.20.2") &&
                requiredPort.rawValue == 19_819,
            "the listener endpoint is not bound to its numeric address")
        try check(
            RotorFSPeerControlListenerBindingPolicy.permits(
                localEndpoint: requiredEndpoint,
                interfaceNames: ["bridge0"], configuration: listener),
            "the exact bridge listener binding was rejected")
        let wrongAddress = NWEndpoint.hostPort(
            host: NWEndpoint.Host("10.0.20.3"), port: requiredPort)
        try check(
            !RotorFSPeerControlListenerBindingPolicy.permits(
                localEndpoint: wrongAddress,
                interfaceNames: ["bridge0"], configuration: listener) &&
                !RotorFSPeerControlListenerBindingPolicy.permits(
                    localEndpoint: requiredEndpoint,
                    interfaceNames: ["en1"], configuration: listener),
            "a mismatched ready-time listener binding was accepted")

        // Every announcement belongs on the interface whose address its
        // listener binds, and nowhere else. lo0 stands in for each kind of
        // interface: it is a real one, so its scope resolves to a real
        // interface, which is what the announcement is then confined to.
        // An IPv4 address takes its interface's scope, and a scoped IPv6
        // address keeps the zone it names.
        let loopbackPort = RotorFSThunderboltInterfaceEvidence(
            interfaceName: "lo0", interfaceIndex: 1,
            address: "fe80::1%lo0",
            linkLayerAddress: "36:a0:01:0a:0b:07")
        let scoped = [
            RotorFSPeerControlInterfaceBinding(
                interfaceName: loopbackPort.interfaceName,
                localAddress: loopbackPort.address,
                linkLayerAddresses: [loopbackPort.linkLayerAddress],
                standaloneInterface: loopbackPort),
            RotorFSPeerControlInterfaceBinding(
                interfaceName: "lo0", localAddress: "127.0.0.1"),
            RotorFSPeerControlInterfaceBinding(
                interfaceName: "lo0", localAddress: "::1"),
        ].map { record($0, metadata) }
        try check(
            scoped.allSatisfy {
                $0.requiredInterface?.name == "lo0" &&
                    $0.requiredInterface?.index != 0
            } && namedAddress.requiredInterface == nil,
            "an announcement was not confined to the interface its listener binds")
        // The scope of an interface that has gone resolves to nothing,
        // which is how its listener reaches the refusal rather than
        // binding an announcement it cannot confine: an address the kernel
        // cannot place is still a numeric address, not a name.
        let departed = [
            RotorFSPeerControlInterfaceBinding(
                interfaceName: "rfsgone9", localAddress: "fe80::1%rfsgone9",
                linkLayerAddresses: [loopbackPort.linkLayerAddress],
                standaloneInterface: RotorFSThunderboltInterfaceEvidence(
                    interfaceName: "rfsgone9", interfaceIndex: 99,
                    address: "fe80::1%rfsgone9",
                    linkLayerAddress: loopbackPort.linkLayerAddress)),
            RotorFSPeerControlInterfaceBinding(
                interfaceName: "rfsgone9", localAddress: "192.168.9.9"),
        ].map { record($0, metadata) }
        try check(
            departed.allSatisfy {
                $0.requiredInterface == nil && $0.requiredLocalEndpoint != nil
            },
            "an interface with no scope was announced anyway")
        // No test process opens a real listener, so the one place that
        // applies the scope, and refuses an interface without one, is read
        // from the source. What the server does with that refusal is
        // testInjectedInterfaceListeners'.
        let server = try compactSource("Product/RotorFSPeerControlServer.swift")
        try check(
            server.contains("parameters.requiredInterface=requiredInterface") &&
                server.contains(
                    "throwRotorFSPeerControlServerError.interfaceScope("),
            "the listener binds its address without scoping its announcement to that interface")

        let policy = accessPolicy(peer: activePeer())
        try check(
            policy.permitsTLS(
                fingerprint: String(repeating: "b", count: 64),
                interfaceName: "bridge0"),
            "bridge0 did not accept an authenticated discovery certificate")
        try check(
            !policy.permitsTLS(
                fingerprint: String(repeating: "b", count: 64),
                interfaceName: "en0"),
            "an unknown Wi-Fi certificate passed the TLS gate")
        try check(
            policy.permitsTLS(
                fingerprint: fingerprint, interfaceName: "en0"),
            "an active pinned Wi-Fi certificate failed the TLS gate")
    }

    /// A Product source with its whitespace removed, so a wiring check
    /// reads the code and not its layout.
    private static func compactSource(_ relativePath: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        ).filter { !$0.isWhitespace }
    }

    // A dial held to one named interface, as a walk held to the cable
    // holds each of its candidates, binds an IPv4 address and an IPv6
    // address alike to that interface. A host name, an address scoped to
    // another interface and an interface this Mac does not have are
    // refused, never dialled over another link. lo0 stands in for a
    // Thunderbolt interface; nothing here opens a connection.
    private static func testNamedInterfaceRequirement() throws {
        let index = if_nametoindex("lo0")
        try check(index != 0, "the loopback interface is unavailable")
        for host in ["192.0.2.1", "2001:db8::1", "fe80::1%lo0"] {
            let interface = try TLPinnedTLSConnection.requiredInterface(
                host: host, named: "lo0")
            try check(
                interface.name == "lo0" && interface.index == Int(index),
                "an address was not held to the interface it was named with")
        }
        try check(
            if_nametoindex("rotorfsabsent0") == 0,
            "the absent-interface name is unexpectedly live")
        for (host, name) in [
            ("peer.local", "lo0"), ("192.0.2.1", "rotorfsabsent0"),
            ("fe80::1%lo0", "rotorfsabsent0"), ("fe80::1%en0", "lo0"),
            ("192.0.2.1%lo0%lo0", "lo0"),
        ] {
            do {
                _ = try TLPinnedTLSConnection.requiredInterface(
                    host: host, named: name)
                throw RotorFSPeerControlServerTestFailure(
                    description: "\(host) was held to \(name) anyway")
            } catch TLPinnedTLSError.configuration(_) {}
        }
    }

    // The other half of a standalone port's scope: the client requires
    // the interface of the scoped link-local address it dials, so a
    // cable moved between ports is reached on the port it moved to.
    // lo0 stands in for a Thunderbolt port — it is a real interface, so
    // a scoped address over it resolves the way a cable's does — and
    // nothing here opens a connection, because reading a scope dials
    // nothing.
    private static func testScopedLinkLocalInterfaceRequirement() throws {
        let index = if_nametoindex("lo0")
        try check(index != 0, "the loopback interface is unavailable")
        let scoped = "fe80::1%lo0"
        let resolved = try TLPinnedTLSConnection.requiredInterface(
            host: scoped, parsedHost: NWEndpoint.Host(scoped))
        try check(
            resolved?.name == "lo0" && resolved?.index == Int(index),
            "a scope did not resolve to the live port it names")
        for host in ["peer.local", "192.0.2.1", "2001:db8::1",
                     "2001:db8::1%lo0", "::1%lo0", "fe80::1"] {
            try check(
                try TLPinnedTLSConnection.requiredInterface(
                    host: host, parsedHost: NWEndpoint.Host(host)) == nil,
                "a host that names no link was confined to one anyway")
        }
        try check(
            if_nametoindex("rotorfsabsent0") == 0,
            "the absent-interface name is unexpectedly live")
        // The scope is an interface name, the only form a stored address
        // carries, so an index is refused here the way the catalog
        // refuses it.
        for host in ["fe80::1%", "fe80::1%0", "fe80::1%4294967296",
                     "fe80::1%4294967295", "fe80::1%\(index)",
                     "fe80::1%rotorfsabsent0", "fe80::1%lo0%lo0",
                     "fe80::1%lo0/", "invalid%lo0"] {
            try expectScopeRefusal(host, parsedHost: NWEndpoint.Host(host))
        }
        // A parse that disagrees with the text is not the link the text
        // named, whether it resolved another address, no link at all, or
        // another live link than the one the text spells.
        try expectScopeRefusal(
            "fe80::1%lo0", parsedHost: NWEndpoint.Host("fe80::2%lo0"))
        try expectScopeRefusal(
            "fe80::1%lo0", parsedHost: .name("peer.local", nil))
        try expectScopeRefusal(
            "fe80::1%lo0", parsedHost: NWEndpoint.Host("fe80::1"))
        var otherLink: NWEndpoint.Host?
        if let names = if_nameindex() {
            var cursor = names
            while cursor.pointee.if_index != 0 {
                let name = String(cString: cursor.pointee.if_name)
                let candidate = NWEndpoint.Host("fe80::1%\(name)")
                if cursor.pointee.if_index != index,
                   candidate.interface?.name == name {
                    otherLink = candidate
                    break
                }
                cursor = cursor.advanced(by: 1)
            }
            if_freenameindex(names)
        }
        try check(otherLink != nil, "the Mac names no second live link")
        if let otherLink {
            try expectScopeRefusal("fe80::1%lo0", parsedHost: otherLink)
        }
        // The connection that applies the scope needs a peer to dial, so
        // its use of the answer above is read from the source.
        let client = try compactSource("Product/TLPinnedTLS.swift")
        try check(
            client.contains(
                "ifletscopedInterface=trySelf.requiredInterface(") &&
                client.contains("parameters.requiredInterface=scopedInterface") &&
                client.contains(
                    "host:endpointHost,port:endpointPort,using:parameters"),
            "the pinned client dials a scoped address without requiring its link")
    }

    private static func expectScopeRefusal(
        _ host: String, parsedHost: NWEndpoint.Host
    ) throws {
        do {
            _ = try TLPinnedTLSConnection.requiredInterface(
                host: host, parsedHost: parsedHost)
        } catch TLPinnedTLSError.configuration {
            return
        }
        throw RotorFSPeerControlServerTestFailure(
            description: "an unusable IPv6 scope was accepted: \(host)")
    }

    private static func testAddressInventorySelection() throws {
        let candidates = [
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "bridge0",
                localAddress: "fe80::1%bridge0", family: .ipv6,
                isUp: true, isRunning: true, isLoopback: false),
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "bridge0", localAddress: "10.0.20.2",
                family: .ipv4, isUp: true, isRunning: true,
                isLoopback: false),
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "en1", localAddress: "192.168.1.22",
                family: .ipv4, isUp: true, isRunning: true,
                isLoopback: false),
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "en0", localAddress: "192.168.5.20",
                family: .ipv4, isUp: true, isRunning: false,
                isLoopback: false),
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "awdl0", localAddress: "fe80::2%awdl0",
                family: .ipv6, isUp: true, isRunning: true,
                isLoopback: false),
            RotorFSPeerControlNetworkAddressCandidate(
                interfaceName: "lo0", localAddress: "127.0.0.1",
                family: .ipv4, isUp: true, isRunning: true,
                isLoopback: true),
        ]
        let defaultPathInterfaceNames = Set(["en1", "en0"])
        let selected = RotorFSPeerControlNetworkInventory.selectedInterfaces(
            from: candidates,
            classifiedInterfaceNames: defaultPathInterfaceNames,
            bridgeLinkLayerAddresses: ["36:a0:01:0a:0b:04"])
        try check(
            selected == [
                RotorFSPeerControlInterfaceBinding(
                    interfaceName: "bridge0", localAddress: "10.0.20.2",
                    linkLayerAddresses: ["36:a0:01:0a:0b:04"]),
                RotorFSPeerControlInterfaceBinding(
                    interfaceName: "en1", localAddress: "192.168.1.22"),
            ],
            "active bridge0 was lost when absent from the supplied path set")
    }

    private static func testBridgeLinkLayerAddressAndPhysicalPeerSelection()
        throws
    {
        let bridge = """
            bridge0: flags=8863<UP,RUNNING>
            \tether 02:00:00:00:00:00
            \tmember: en3 flags=3<LEARNING,DISCOVER>
            \tmember: en2 flags=3<LEARNING,DISCOVER>
            \tAddress cache:
            \t\t36:a0:01:0a:0b:00 Vlan1 en2 100 flags=0<>
            \t\t36:a0:01:0a:0b:04 Vlan1 en3 100 flags=0<>
            \tnd6 options=201<PERFORMNUD,DAD>
            \tstatus: active
            """
        try check(
            RotorFSPeerControlNetworkInventory.bridgeMemberLinkLayerAddresses(
                members: ["en3", "en2"],
                hardwareAddresses: [
                    "en2": "36:a0:01:0a:0b:00",
                    "en3": "36:a0:01:0a:0b:04",
                ]) == ["36:a0:01:0a:0b:00", "36:a0:01:0a:0b:04"],
            "the bridge member hardware addresses were not retained")
        try check(
            RotorFSPeerControlNetworkInventory.bridgeMemberLinkLayerAddresses(
                members: ["en3", "en2"],
                hardwareAddresses: ["en2": "36:a0:01:0a:0b:00"]) == nil,
            "an incomplete bridge member address set was advertised")
        try check(
            RotorFSPeerControlNetworkInventory.bridgeMemberLinkLayerAddresses(
                members: ["en", "enX", "vmenet0", "en2"],
                hardwareAddresses: [
                    "en2": "36:a0:01:0a:0b:00",
                    "vmenet0": "36:a0:01:0a:0b:09",
                ]) == ["36:a0:01:0a:0b:00"] &&
                RotorFSPeerControlNetworkInventory.bridgeMemberLinkLayerAddresses(
                    members: ["vmenet0"],
                    hardwareAddresses: ["vmenet0": "36:a0:01:0a:0b:09"]) == nil,
            "a bridge member that is not an en port was advertised")
        try check(
            RotorFSPeerControlNetworkInventory.bridgeMemberLinkLayerAddresses(
                members: ["en3", "en2"],
                hardwareAddresses: [
                    "en2": "36:a0:01:0a:0b:00",
                    "en3": "36:a0:01:0a:0b:00",
                ]) == nil,
            "duplicate bridge member addresses were advertised as unambiguous")
        // The listener's addresses and flags come from the same reading
        // as everything else a pass reads, with each address's own family.
        let reading = RotorFSInterfaceSnapshot(interfaces: [
            "bridge0": RotorFSInterfaceSnapshot.Interface(
                index: 27, isUp: true, isRunning: true,
                ipv4Addresses: ["10.0.20.2"],
                ipv6Addresses: [RotorFSInterfaceSnapshot.IPv6Address(
                    address: "fe80::1%bridge0", flags: 0)]),
            "lo0": RotorFSInterfaceSnapshot.Interface(
                index: 1, isUp: true, isRunning: true, isLoopback: true,
                ipv4Addresses: ["127.0.0.1"]),
        ])
        try check(
            RotorFSPeerControlNetworkInventory.addressCandidates(in: reading) == [
                RotorFSPeerControlNetworkAddressCandidate(
                    interfaceName: "bridge0", localAddress: "10.0.20.2",
                    family: .ipv4, isUp: true, isRunning: true,
                    isLoopback: false),
                RotorFSPeerControlNetworkAddressCandidate(
                    interfaceName: "bridge0", localAddress: "fe80::1%bridge0",
                    family: .ipv6, isUp: true, isRunning: true,
                    isLoopback: false),
                RotorFSPeerControlNetworkAddressCandidate(
                    interfaceName: "lo0", localAddress: "127.0.0.1",
                    family: .ipv4, isUp: true, isRunning: true,
                    isLoopback: true),
            ],
            "the listener candidates did not carry the reading's addresses and flags")

        let rdma = """
            hca_id: rdma_en2
                transport: Thunderbolt (100)
                state: PORT_ACTIVE (4)
            hca_id: rdma_en3
                transport: Thunderbolt (100)
                state: PORT_ACTIVE (4)
            """
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: [
                    "36:a0:01:0a:0b:08", "36:a0:01:0a:0b:00",
                ],
                bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma))) ==
                RotorFSPeerPhysicalRouteBinding(
                    peerLinkLayerAddress: "36:a0:01:0a:0b:00",
                    bridgeMember: "en2", rdmaDevice: "rdma_en2"),
            "the authenticated peer member address did not select one RDMA route")
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: [
                    "36:a0:01:0a:0b:00", "36:a0:01:0a:0b:04",
                ], bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma))) == nil,
            "an ambiguous authenticated peer address set selected an RDMA route")
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: ["36:a0:01:0a:0b:08"],
                bridgeOutput: bridge, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma))) == nil,
            "an absent authenticated peer address selected an RDMA route")
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: ["36:a0:01:0a:0b:00"],
                bridgeOutput: bridge, activeRDMADevices: []) == nil,
            "a peer route without an active exact RDMA device was selected")
        let ambiguousCache = """
            Address cache:
                36:a0:01:0a:0b:00 Vlan1 en2 100 flags=0<>
                36:a0:01:0a:0b:00 Vlan1 en3 100 flags=0<>
            nd6 options=201<PERFORMNUD,DAD>
            """
        try check(
            RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: ["36:a0:01:0a:0b:00"],
                bridgeOutput: ambiguousCache, activeRDMADevices: Set(TLDirectConnectionProfile.activeRDMADevices(in: rdma))) == nil,
            "one peer address mapped to two bridge members")
    }

    private static func testLeafFingerprintExtraction() throws {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var keyError: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(
            attributes as CFDictionary, &keyError) else {
            throw RotorFSPeerControlServerTestFailure(
                description: keyError?.takeRetainedValue()
                    .localizedDescription ?? "could not create a test key")
        }
        let certificateData = try TLX509Certificate.makeSelfSigned(
            privateKey: key, now: now)
        guard let certificate = SecCertificateCreateWithData(
            kCFAllocatorDefault, certificateData as CFData) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "could not create a test certificate")
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(
            certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else {
            throw RotorFSPeerControlServerTestFailure(
                description: "could not create test certificate trust")
        }
        let expected = try TLSPKIFingerprint.certificateFingerprint(
            certificate)
        try check(
            RotorFSPeerControlTLSLeafTrust.evaluate(trust) == expected,
            "the TLS gate did not extract the exact peer leaf SPKI fingerprint")
    }

    /// An accepted channel's reply ends when its connection does. A client
    /// that resets while the reply is in flight fails the write at once
    /// with the reset, long before its 30-second timeout. Network framework
    /// can leave that send in flight until the failed connection is
    /// cancelled, but on a fast Mac it usually ends the send by itself
    /// first, with EPIPE or ECONNRESET, so that case catches a hang only on
    /// a slow runner.
    /// The reset fences the request's durable commit, and a write after it
    /// reports the connection's failure rather than the code the cancel
    /// ends it with, which shows on any Mac that the failure was recorded.
    /// A cancel by this side still reports the cancel.
    private static func testAcceptedChannelWriteEnds() throws {
        // More than the loopback TCP buffers of both ends hold, so the
        // reply cannot complete while the client reads no more of it.
        let reply = Data(count: 32 << 20)
        // What the client reads before it acts: more than the handshake
        // could have left behind, so the reply is under way.
        let sentBytes = 64 << 10
        func transportDetail(_ outcome: TLSLoopbackCall.Outcome) -> String? {
            guard case .threw(let error) = outcome,
                  case .transport(let detail)? =
                    error as? RotorFSPeerControlServerError else { return nil }
            return detail
        }

        let resetPair = try TLSLoopbackPair.open()
        defer { resetPair.close() }
        let resetChannel = RotorFSPeerControlNWTLSChannel(
            connection: resetPair.server,
            authenticatedContext: context(interfaceName: "lo0"))
        let resetWrite = TLSLoopbackCall { try resetChannel.write(reply) }
        try resetPair.read(from: resetPair.serverPeer, count: sentBytes)
        try check(resetWrite.isRunning, "the reply is in flight")
        resetPair.reset(resetPair.serverPeer)
        let reset = resetWrite.outcome(within: TLSLoopbackPair.boundSeconds)
        try check(
            namesPeerReset(transportDetail(reset)),
            "a client that resets fails the reply in flight at once with the reset, not at its timeout: \(reset)")
        // The write can end before the connection's failure reaches its
        // state handler, which records it and only then closes the fence,
        // so wait for the fence to close.
        try check(
            TLSLoopbackPair.waitUntil {
                (try? resetChannel.requestCancellationCheck()()) == nil
            },
            "a reset connection still let a request commit")
        let late = TLSLoopbackCall { try resetChannel.write(Data(count: 1)) }
            .outcome(within: TLSLoopbackPair.boundSeconds)
        try check(
            namesPeerReset(transportDetail(late)),
            "a write after the client reset reports the connection's failure, not the cancel's code: \(late)")

        let cancelPair = try TLSLoopbackPair.open()
        defer { cancelPair.close() }
        let cancelChannel = RotorFSPeerControlNWTLSChannel(
            connection: cancelPair.server,
            authenticatedContext: context(interfaceName: "lo0"))
        let cancelledWrite = TLSLoopbackCall { try cancelChannel.write(reply) }
        try cancelPair.read(from: cancelPair.serverPeer, count: sentBytes)
        try check(cancelledWrite.isRunning, "the reply is in flight")
        cancelChannel.cancel()
        let cancelled = cancelledWrite.outcome(within: TLSLoopbackPair.boundSeconds)
        try check(
            namesCancel(transportDetail(cancelled)),
            "a cancel by this side still ends the reply in flight with the cancel: \(cancelled)")
    }

    private static func testMalformedAndUntrustedPreflight() throws {
        let decodeCount = RotorFSPeerControlServerTestBox(0)
        let malformed = framed(Data("{".utf8))
        let malformedChannel = RotorFSPeerControlServerFixtureChannel(
            context: context(interfaceName: "bridge0"), reads: [malformed])
        let malformedSession = RotorFSPeerControlIngressSession(
            channel: malformedChannel, handler: handler(),
            accessPolicy: accessPolicy(peer: nil), decode: { payload in
                decodeCount.withLock { $0 += 1 }
                return try RotorFSPeerControlCodec.decodePayload(payload)
            })
        try expectFailure("malformed JSON reached the Codable decoder") {
            _ = try malformedSession.serveNext()
        }
        try check(
            decodeCount.get() == 0,
            "malformed JSON reached the full payload decoder")

        let oversized = Data([0x00, 0x01, 0x00, 0x01])
        let oversizedChannel = RotorFSPeerControlServerFixtureChannel(
            context: context(interfaceName: "bridge0"), reads: [oversized])
        let oversizedSession = RotorFSPeerControlIngressSession(
            channel: oversizedChannel, handler: handler(),
            accessPolicy: accessPolicy(peer: nil), decode: { payload in
                decodeCount.withLock { $0 += 1 }
                return try RotorFSPeerControlCodec.decodePayload(payload)
            })
        try expectFailure("an oversized frame reached the payload decoder") {
            _ = try oversizedSession.serveNext()
        }
        try check(
            decodeCount.get() == 0,
            "an oversized frame reached the full payload decoder")

        let catalog = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(
                requestID: requestID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))))
        let wifiChannel = RotorFSPeerControlServerFixtureChannel(
            context: context(interfaceName: "en0"), reads: [catalog])
        let wifiSession = RotorFSPeerControlIngressSession(
            channel: wifiChannel, handler: handler(),
            accessPolicy: accessPolicy(peer: nil), decode: { payload in
                decodeCount.withLock { $0 += 1 }
                return try RotorFSPeerControlCodec.decodePayload(payload)
            })
        try expectFailure("an unknown Wi-Fi epoch reached payload decoding") {
            _ = try wifiSession.serveNext()
        }
        try check(
            decodeCount.get() == 0 && wifiChannel.writes.isEmpty,
            "an unknown Wi-Fi request was decoded or answered")

        let bareCatalog = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(
                requestID: requestID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: nil))))
        let bareChannel = RotorFSPeerControlServerFixtureChannel(
            context: context(interfaceName: "en0"), reads: [bareCatalog])
        let bareSession = RotorFSPeerControlIngressSession(
            channel: bareChannel, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()), decode: { payload in
                decodeCount.withLock { $0 += 1 }
                return try RotorFSPeerControlCodec.decodePayload(payload)
            })
        try expectFailure("a bare Wi-Fi catalog reached payload decoding") {
            _ = try bareSession.serveNext()
        }
        try check(
            decodeCount.get() == 0,
            "a bare Wi-Fi catalog reached the full payload decoder")
    }

    private static func testAuthenticatedIngressSuppliesExactContext() throws {
        let observed = RotorFSPeerControlServerTestBox<
            RotorFSPeerAuthenticatedContext?>(nil)
        let request = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(
                requestID: requestID,
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))))
        let expectedContext = context(interfaceName: "en0")
        let channel = RotorFSPeerControlServerFixtureChannel(
            context: expectedContext, reads: [request])
        let service = handler(peer: activePeer(), catalog: { context in
            observed.withLock { $0 = context }
            return catalog()
        })
        let session = RotorFSPeerControlIngressSession(
            channel: channel, handler: service,
            accessPolicy: accessPolicy(peer: activePeer()))
        try check(
            try session.serveNext(),
            "the exact active Wi-Fi trust epoch did not serve")
        try check(
            observed.get() == expectedContext,
            "the accepted session did not supply its exact interface context")
        try check(
            channel.writes.count == 1,
            "the accepted session did not return one bounded response")
        var decoder = RotorFSPeerControlFrameDecoder()
        let responses = try decoder.append(channel.writes[0])
        guard responses.count == 1,
              case .catalogResponse = responses[0].message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the accepted session returned the wrong response")
        }
    }

    private static func testAuthenticatedIngressCancellationFencesDurableCommit()
        throws
    {
        let durableWrites = RotorFSPeerControlServerTestBox(0)
        let preparedPeer = RotorFSTrustedPeer(
            id: trustID, displayName: "MacBook",
            fingerprint: peerFingerprint, state: .prepared,
            createdAt: now, activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, routeHints: [])
        let service = RotorFSPeerControlServiceHandler(handlers:
            RotorFSPeerControlServiceHandlers(
                peerTrust: { id, candidateFingerprint in
                    guard id == trustID,
                          candidateFingerprint == peerFingerprint else {
                        return nil
                    }
                    return preparedPeer
                },
                describe: { _ in description() },
                catalog: { _ in catalog() },
                prepare: { _, _, beforeCommit in
                    try beforeCommit()
                    durableWrites.withLock { $0 += 1 }
                    return RotorFSPeerControlPrepareResult(
                        transaction: transaction(phase: .prepared),
                        peer: preparedPeer,
                        physicalProof: RotorFSPeerPhysicalProofDescriptor(
                            transactionID: requestID, port: 43_210,
                            challenge: challenge))
                },
                commit: { _, _, beforeCommit in
                    try beforeCommit()
                    durableWrites.withLock { $0 += 1 }
                    return transaction(phase: .committed)
                },
                status: { _, _ in transaction() },
                resolve: { _, _ in RotorFSPeerControlResolution(
                    transaction: transaction(), peer: activePeer()) },
                revoke: { _, _ in transaction(phase: .revoked) },
                revokeAck: { _, _ in transaction(phase: .revoked) }))

        let createdAt = Date()
        let prepare = prepareRequest(
            createdAt: createdAt,
            expiresAt: createdAt.addingTimeInterval(60))
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let commit = RotorFSPeerControlCommitRequest(
            reference: reference,
            physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                transactionID: requestID, trustID: trustID,
                peerCertificateFingerprint: fingerprint,
                receiptID: requesterReceipt),
            requesterActivationCommitment: requesterCommitment)
        let requests: [RotorFSPeerControlMessage] = [
            .prepareRequest(prepare), .commitRequest(commit),
        ]
        for request in requests {
            let channel = RotorFSPeerControlServerFixtureChannel(
                context: proofContext(),
                reads: [try RotorFSPeerControlCodec.encode(
                    RotorFSPeerControlEnvelope(message: request))])
            channel.cancel()
            let session = RotorFSPeerControlIngressSession(
                channel: channel, handler: service,
                accessPolicy: accessPolicy(peer: nil))
            try check(
                try session.serveNext(),
                "a cancelled authenticated request did not return a bounded failure")
            var decoder = RotorFSPeerControlFrameDecoder()
            let responses = try decoder.append(channel.writes.only ?? Data())
            guard responses.count == 1,
                  case .failure(let operation, _) = responses[0].message,
                  operation == request.operation else {
                throw RotorFSPeerControlServerTestFailure(
                    description:
                        "a cancelled authenticated request did not fail its exact operation")
            }
        }
        try check(
            durableWrites.get() == 0,
            "a cancelled authenticated request crossed its durable commit fence")
    }

    private static func testCurrentDurableAuthorizationIsPerRequest() throws {
        let state = RotorFSPeerControlServerTestBox(
            RotorFSTrustedPeerState.active)
        let catalogCalls = RotorFSPeerControlServerTestBox(0)
        let decodeCount = RotorFSPeerControlServerTestBox(0)
        let request = try RotorFSPeerControlCodec.encode(
            RotorFSPeerControlEnvelope(
                message: .catalogRequest(
                    RotorFSPeerControlCatalogRequest(trustID: trustID))))
        let channel = RotorFSPeerControlServerFixtureChannel(
            context: context(interfaceName: "en0"), reads: [request, request])
        let policy = RotorFSPeerControlServerAccessPolicy(peerTrust: {
            id, candidateFingerprint in
            guard id == trustID, candidateFingerprint == fingerprint else {
                return nil
            }
            let active = activePeer()
            return RotorFSTrustedPeer(
                id: active.id, displayName: active.displayName,
                fingerprint: active.fingerprint, state: state.get(),
                createdAt: active.createdAt,
                activatedAt: active.activatedAt,
                revokedAt: state.get() == .revoked ? now : nil,
                remoteRevocationAcknowledgedAt: nil,
                routeHints: active.routeHints)
        })
        let service = handler(peer: activePeer(), catalog: { _ in
            catalogCalls.withLock { $0 += 1 }
            state.withLock { $0 = .revoked }
            return catalog()
        })
        let session = RotorFSPeerControlIngressSession(
            channel: channel, handler: service, accessPolicy: policy,
            decode: { payload in
                decodeCount.withLock { $0 += 1 }
                return try RotorFSPeerControlCodec.decodePayload(payload)
            })
        try check(
            try session.serveNext(),
            "the first currently active request did not complete")
        try expectFailure("a later request reused cached session authority") {
            _ = try session.serveNext()
        }
        try check(
            catalogCalls.get() == 1 && decodeCount.get() == 1 &&
                channel.writes.count == 1,
            "revocation did not stop the next request before payload decoding")
    }

    /// A pass that cannot read the Thunderbolt ports keeps the standalone
    /// listeners it has and refreshes every other interface, then says it
    /// failed, so the server reads again shortly; a start that cannot read
    /// them still listens on everything else.
    private static func testUnreadableThunderboltKeepsStandaloneListeners() throws {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let en0 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.22")
        let movedEN0 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.23")
        let port = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: "fe80::1%en7",
            linkLayerAddresses: ["36:00:00:00:00:07"],
            standaloneInterface: RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en7", interfaceIndex: 7,
                address: "fe80::1%en7", linkLayerAddress: "36:00:00:00:00:07"))
        // What an unreadable board leaves: the port as an ordinary interface.
        let portAsOrdinary = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: "fe80::1%en7")
        let readable = RotorFSPeerControlServerTestBox(true)
        let ordinary = RotorFSPeerControlServerTestBox([en0, portAsOrdinary])
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: {
                    guard readable.get() else {
                        throw RotorFSPeerControlThunderboltUnreadable(
                            interfaces: ordinary.get())
                    }
                    return [en0, port]
                },
                makeListener: { configuration, _, failure in
                    recorder.make(configuration, failure: failure)
                }))
        try server.start()
        let standalone = recorder.listeners[1]
        try check(
            recorder.configurations.map(\.interfaceName) == ["en0", "en7"] &&
                recorder.configurations[1].standaloneInterface != nil,
            "the readable start did not listen on the port as a standalone one")

        readable.withLock { $0 = false }
        ordinary.withLock { $0 = [movedEN0, portAsOrdinary] }
        var failed = false
        do { try server.refreshListeners() } catch { failed = true }
        try check(
            failed && !standalone.cancelled &&
                recorder.configurations.filter { $0.interfaceName == "en7" }.count == 1 &&
                recorder.configurations.last?.localAddress == "192.168.1.23",
            "an unreadable board dropped the standalone port, left the other interfaces stale, or passed as a reading")

        // A start whose board cannot be read still listens on the rest.
        let coldRecorder = RotorFSPeerControlServerListenerRecorder()
        let coldServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: {
                    throw RotorFSPeerControlThunderboltUnreadable(interfaces: [en0])
                },
                makeListener: { configuration, _, failure in
                    coldRecorder.make(configuration, failure: failure)
                }))
        try coldServer.start()
        try check(
            coldRecorder.configurations.map(\.interfaceName) == ["en0"],
            "a start that could not read the board listened on nothing")
        server.cancel()
        coldServer.cancel()
    }

    private static func testInjectedInterfaceListeners() throws {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let en0 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.22")
        let movedEN0 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.23")
        let bridge = RotorFSPeerControlInterfaceBinding(
            interfaceName: "bridge0", localAddress: "10.0.20.2",
            linkLayerAddresses: ["36:a0:01:0a:0b:04"])
        let transientBridge = RotorFSPeerControlInterfaceBinding(
            interfaceName: "bridge0", localAddress: "10.0.20.2")
        let inventory = RotorFSPeerControlServerTestBox(
            [RotorFSPeerControlInterfaceBinding]())
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let system = RotorFSPeerControlServerSystem(
            interfaces: { inventory.get() },
            makeListener: { configuration, _, failure in
                recorder.make(configuration, failure: failure)
            })
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()), system: system)
        try server.start()
        try check(
            recorder.configurations.isEmpty,
            "an empty initial inventory did not keep the server running")

        inventory.withLock { $0 = [en0, en0] }
        try server.refreshListeners()
        try check(
            recorder.configurations.map {
                RotorFSPeerControlInterfaceBinding(
                    interfaceName: $0.interfaceName,
                    localAddress: $0.localAddress)
            } == [en0],
            "the running server did not add and deduplicate its first interface")
        try check(
            recorder.listeners.allSatisfy(\.started),
            "the injected listeners did not start")

        let originalEN0 = recorder.listeners[0]
        inventory.withLock { $0 = [en0, bridge, en0] }
        try server.refreshListeners()
        try check(
            recorder.configurations.map(\.interfaceName) == ["en0", "bridge0"] &&
                recorder.configurations[1].localAddress == "10.0.20.2",
            "the server did not add bridge0 from the refreshed inventory")
        let originalBridge = recorder.listeners[1]
        try check(
            originalBridge.started && !originalEN0.cancelled &&
                recorder.configurations[1].txtRecord["ll"] ==
                    "36:a0:01:0a:0b:04",
            "adding bridge0 disturbed the existing interface listener")

        inventory.withLock { $0 = [en0, transientBridge] }
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 2 && !originalBridge.cancelled,
            "a transient bridge member lookup replaced a healthy listener")

        inventory.withLock { $0 = [movedEN0, bridge] }
        try server.refreshListeners()
        try check(
            originalEN0.cancelled && recorder.listeners.count == 3 &&
                recorder.configurations[2].interfaceName == "en0" &&
                recorder.configurations[2].localAddress == "192.168.1.23" &&
                recorder.listeners[2].started && !originalBridge.cancelled,
            "an interface address change did not replace only its listener")
        let movedEN0Listener = recorder.listeners[2]

        try server.refreshListeners()
        try check(
            recorder.listeners.count == 3,
            "an unchanged address inventory recreated an active listener")

        inventory.withLock { $0 = [movedEN0] }
        try server.refreshListeners()
        try check(
            originalBridge.cancelled && !movedEN0Listener.cancelled,
            "removing bridge0 did not cancel only its listener")

        inventory.withLock { $0 = [bridge, movedEN0] }
        try server.refreshListeners()
        try check(
            recorder.configurations.last?.interfaceName == "bridge0" &&
                recorder.configurations.last?.localAddress == "10.0.20.2" &&
                recorder.listeners.last?.started == true,
            "re-adding bridge0 did not create and start a new listener")
        let replacementBridge = recorder.listeners.last!

        inventory.withLock { $0 = [] }
        try server.refreshListeners()
        try check(
            movedEN0Listener.cancelled && replacementBridge.cancelled,
            "an empty refreshed inventory did not remove all listeners")

        inventory.withLock { $0 = [bridge] }
        try server.refreshListeners()
        try check(
            recorder.configurations.map(\.interfaceName).last == "bridge0" &&
                recorder.listeners.last?.started == true,
            "the running server did not recover after all interfaces returned")
        let failedBridge = recorder.listeners.last!
        failedBridge.fail()
        try server.refreshListeners()
        let recoveredBridge = recorder.listeners.last!
        try check(
            failedBridge.cancelled && recoveredBridge !== failedBridge &&
                recoveredBridge.started,
            "a failed listener did not recover without a process restart")
        let recoveredCount = recorder.listeners.count
        failedBridge.fail()
        try server.refreshListeners()
        try check(
            recorder.listeners.count == recoveredCount &&
                !recoveredBridge.cancelled,
            "a stale failure cancelled the replacement listener")
        // The bridge keeps the one name the pairing scan looks for; each
        // Ethernet listener announces under a name of its own nonce, so a
        // new listener is a new name.
        let serviceNamesByInterface = Dictionary(grouping:
            recorder.configurations, by: \.interfaceName).mapValues {
                $0.map(\.serviceName)
            }
        let bridgeNames = Set(serviceNamesByInterface["bridge0"] ?? [])
        let ethernetNames = serviceNamesByInterface["en0"] ?? []
        try check(
            bridgeNames.count == 1 && ethernetNames.count == 2 &&
                Set(ethernetNames).count == ethernetNames.count &&
                bridgeNames.isDisjoint(with: ethernetNames),
            "per-interface DNS-SD names changed, repeated or collided during refresh")
        server.cancel()
        try check(
            recorder.listeners.allSatisfy(\.cancelled),
            "the active refreshed listeners did not cancel with the server")

        let recoveringRecorder = RotorFSPeerControlServerListenerRecorder()
        let inventoryAttempts = RotorFSPeerControlServerTestBox(0)
        let recoveringServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: {
                    let attempt = inventoryAttempts.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    guard attempt > 1 else {
                        throw RotorFSPeerControlServerError.listener(
                            "fixture inventory unavailable")
                    }
                    return [bridge]
                },
                makeListener: { configuration, _, failure in
                    recoveringRecorder.make(
                        configuration, failure: failure)
                }))
        try recoveringServer.start()
        try recoveringServer.refreshListeners()
        try check(
            recoveringRecorder.configurations.map(\.interfaceName) ==
                ["bridge0"],
            "the server did not recover from initial inventory unavailability")
        recoveringServer.cancel()

        let failingServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge] },
                makeListener: { _, _, _ in
                    throw RotorFSPeerControlServerError.listener(
                        "fixture construction failed")
                }))
        try expectFailure(
            "an initial listener construction failure was ignored"
        ) {
            try failingServer.start()
        }

        // A Thunderbolt port whose cable was pulled between the inventory
        // and the bind cannot be bound, and that is the port's failure and
        // not the set's: the bridge still listens, the reason is said once,
        // and the port comes back on a later refresh when it is there again.
        let pulledPort = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: "fe80::1%en7",
            linkLayerAddresses: ["36:00:00:00:00:07"],
            standaloneInterface: RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en7", interfaceIndex: 7,
                address: "fe80::1%en7",
                linkLayerAddress: "36:00:00:00:00:07"))
        let survivingRecorder = RotorFSPeerControlServerListenerRecorder()
        let bindablePort = RotorFSPeerControlServerTestBox(false)
        let diagnostics = RotorFSPeerControlServerTestBox([String]())
        let survivingServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge, pulledPort] },
                makeListener: { configuration, _, failure in
                    guard configuration.standaloneInterface == nil ||
                            bindablePort.get() else {
                        throw RotorFSPeerControlServerError.interfaceScope(
                            configuration.interfaceName)
                    }
                    return survivingRecorder.make(
                        configuration, failure: failure)
                }),
            diagnostic: { message in
                diagnostics.withLock { $0.append(message) }
            })
        try survivingServer.start()
        try check(
            survivingRecorder.configurations.map(\.interfaceName) ==
                ["bridge0"] &&
                survivingRecorder.listeners.allSatisfy(\.started),
            "one unbindable Thunderbolt port stopped the whole listener set")
        try check(
            diagnostics.get() == [
                "peer-control listener skipped on en7: " +
                "Peer-control server configuration failed: " +
                "the interface en7 has no scope to announce on",
            ],
            "the skipped Thunderbolt port was not reported once by name")
        bindablePort.withLock { $0 = true }
        try survivingServer.refreshListeners()
        try check(
            survivingRecorder.configurations.map(\.interfaceName) ==
                ["bridge0", "en7"] && diagnostics.get().count == 1,
            "the port did not take its listener back once its scope returned")
        survivingServer.cancel()

        // Only a scope that has gone is the port's own failure. A standalone
        // port whose listener fails for any other reason — an identity the
        // Keychain refuses, a listener that will not start — fails the set
        // like every other interface, on start and on refresh alike: a
        // server running with no listener would look healthy while
        // accepting nothing.
        let portScopeGone = RotorFSPeerControlServerTestBox(true)
        let strictRecorder = RotorFSPeerControlServerListenerRecorder()
        let strictDiagnostics = RotorFSPeerControlServerTestBox([String]())
        let strictServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge, pulledPort] },
                makeListener: { configuration, _, failure in
                    guard configuration.standaloneInterface != nil else {
                        return strictRecorder.make(
                            configuration, failure: failure)
                    }
                    if portScopeGone.get() {
                        throw RotorFSPeerControlServerError.interfaceScope(
                            configuration.interfaceName)
                    }
                    throw RotorFSPeerControlServerError.listener(
                        "en7: fixture construction failed")
                }),
            diagnostic: { message in
                strictDiagnostics.withLock { $0.append(message) }
            })
        try strictServer.start()
        portScopeGone.withLock { $0 = false }
        try expectFailure(
            "a standalone port's listener failure other than a vanished scope was kept from the set on refresh"
        ) {
            try strictServer.refreshListeners()
        }
        try check(
            strictRecorder.configurations.map(\.interfaceName) == ["bridge0"] &&
                strictDiagnostics.get().count == 1,
            "a listener failure that is not a vanished scope was reported as a skipped port")
        strictServer.cancel()
        let brokenPortServer = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge, pulledPort] },
                makeListener: { configuration, _, failure in
                    guard configuration.standaloneInterface != nil else {
                        return strictRecorder.make(
                            configuration, failure: failure)
                    }
                    throw RotorFSPeerControlServerError.listener(
                        "en7: fixture construction failed")
                }))
        try expectFailure(
            "a standalone port's listener failure other than a vanished scope was kept from the set on start"
        ) {
            try brokenPortServer.start()
        }
    }

    /// Which interfaces announce, and what, in each state. The bridge and
    /// a verified standalone port always listen, since pairing needs them,
    /// and announce the identity a Mac reads before it pairs. Ethernet and
    /// Wi-Fi listen only while a trust may still need peer control off the
    /// cable, and announce the version and a contact tag of their own.
    private static func testListenersFollowTrust() throws {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint, hardwareModel: "Mac15,14")
        let bridge = RotorFSPeerControlInterfaceBinding(
            interfaceName: "bridge0", localAddress: "10.0.20.2",
            linkLayerAddresses: ["36:a0:01:0a:0b:04"])
        let port = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: "fe80::1%en7",
            linkLayerAddresses: ["36:00:00:00:00:07"],
            standaloneInterface: RotorFSThunderboltInterfaceEvidence(
                interfaceName: "en7", interfaceIndex: 7,
                address: "fe80::1%en7", linkLayerAddress: "36:00:00:00:00:07"))
        let ethernet = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en0", localAddress: "192.168.1.22")
        let wifi = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en1", localAddress: "192.168.1.40")
        let trusted = RotorFSPeerControlServerTestBox(false)
        let trustReads = RotorFSPeerControlServerTestBox(0)
        let inventory = RotorFSPeerControlServerTestBox(
            [bridge, port, ethernet, wifi])
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: RotorFSPeerControlServerAccessPolicy(
                peerTrust: { _, _ in nil },
                admitsPeersOffCable: {
                    trustReads.withLock { $0 += 1 }
                    return trusted.get()
                }),
            system: RotorFSPeerControlServerSystem(
                interfaces: { inventory.get() },
                makeListener: { configuration, _, failure in
                    recorder.make(configuration, failure: failure)
                }))
        let live = {
            zip(recorder.configurations, recorder.listeners)
                .filter { !$0.1.cancelled }.map(\.0)
        }
        let pairingKeys: Set<String> = [
            "v", "n", "t", "id", "name", "fp", "ll", "model",
        ]
        let networkKeys: Set<String> = ["v", "n", "t"]
        func tagged(_ configuration: RotorFSPeerControlListenerConfiguration)
            -> Bool
        {
            guard let nonce = configuration.txtRecord["n"],
                  let tag = configuration.txtRecord["t"] else { return false }
            return RotorFSPeerContactTag(nonce: nonce, tag: tag)?
                .identifies(fingerprint: fingerprint) == true
        }

        // No trust: the cable listens, Ethernet and Wi-Fi do not.
        try server.start()
        try check(
            live().map(\.interfaceName) == ["bridge0", "en7"] &&
                live().allSatisfy {
                    Set($0.txtRecord.keys) == pairingKeys &&
                        $0.txtRecord["fp"] == fingerprint &&
                        $0.txtRecord["name"] == "Studio" && tagged($0)
                },
            "without a trust, Ethernet or Wi-Fi listened, or a Thunderbolt record lost its identity")

        // A trust opens Ethernet and Wi-Fi on the next pass, each with a
        // record that carries no identity and a tag of its own.
        trusted.withLock { $0 = true }
        try server.refreshListeners()
        let open = live()
        let network = open.filter { !["bridge0", "en7"].contains($0.interfaceName) }
        try check(
            open.map(\.interfaceName) == ["bridge0", "en7", "en0", "en1"] &&
                network.allSatisfy {
                    Set($0.txtRecord.keys) == networkKeys &&
                        $0.txtRecord["v"] ==
                            "\(RotorFSPeerControlConstants.version)" &&
                        $0.serviceName == "rfs-\($0.txtRecord["n"] ?? "")" &&
                        tagged($0)
                } &&
                Set(open.compactMap { $0.txtRecord["n"] }).count == 4 &&
                recorder.listeners.prefix(2).allSatisfy { !$0.cancelled },
            "a trust did not open Ethernet and Wi-Fi with identity-free records and tags of their own")

        // macOS reporting a change to an interface starts its Ethernet or
        // Wi-Fi listener again under a fresh tag even though its address
        // reads the same, as on another network that handed out the same
        // one; a report about a Thunderbolt interface changes nothing.
        let beforeRotation = recorder.listeners.count
        try server.refreshListeners(rotating: ["en1", "en7", "bridge0"])
        let rotated = live()
        let rotatedWiFi = rotated.first { $0.interfaceName == "en1" }
        try check(
            recorder.listeners.count == beforeRotation + 1 &&
                rotated.map(\.interfaceName).sorted() ==
                    ["bridge0", "en0", "en1", "en7"] &&
                rotatedWiFi?.localAddress == wifi.localAddress &&
                !open.compactMap({ $0.txtRecord["n"] }).contains(
                    rotatedWiFi?.txtRecord["n"] ?? "") &&
                recorder.listeners.prefix(3).allSatisfy { !$0.cancelled },
            "a reported change did not start the Wi-Fi listener again under a fresh tag alone")
        try server.refreshListeners()
        try check(
            recorder.listeners.count == beforeRotation + 1,
            "a pass with no reported change started a listener again")

        // Losing the last trust closes them and leaves the cable alone; a
        // later trust opens them again under fresh tags.
        trusted.withLock { $0 = false }
        try server.refreshListeners()
        try check(
            live().map(\.interfaceName) == ["bridge0", "en7"] &&
                recorder.listeners.prefix(2).allSatisfy { !$0.cancelled },
            "the last trust's removal did not close Ethernet and Wi-Fi alone")
        trusted.withLock { $0 = true }
        try server.refreshListeners()
        let reopened = live().filter {
            ["en0", "en1"].contains($0.interfaceName)
        }
        try check(
            reopened.count == 2 &&
                Set(reopened.compactMap { $0.txtRecord["n"] }).isDisjoint(
                    with: network.compactMap { $0.txtRecord["n"] }),
            "reopened Ethernet and Wi-Fi listeners reused an earlier tag")

        // A pass with only the cable to listen on never reads the trusts.
        inventory.withLock { $0 = [bridge, port] }
        let readsBefore = trustReads.get()
        try server.refreshListeners()
        try check(
            trustReads.get() == readsBefore &&
                live().map(\.interfaceName) == ["bridge0", "en7"],
            "a pass with no Ethernet or Wi-Fi interface read the trusts")
        server.cancel()

        // An Ethernet or Wi-Fi interface whose scope has gone is skipped
        // like a pulled port, and the rest of the set still listens.
        let diagnostics = RotorFSPeerControlServerTestBox([String]())
        let skipRecorder = RotorFSPeerControlServerListenerRecorder()
        let skipping = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge, wifi] },
                makeListener: { configuration, _, failure in
                    guard configuration.interfaceName != "en1" else {
                        throw RotorFSPeerControlServerError.interfaceScope(
                            configuration.interfaceName)
                    }
                    return skipRecorder.make(configuration, failure: failure)
                }),
            diagnostic: { message in
                diagnostics.withLock { $0.append(message) }
            })
        try skipping.start()
        try check(
            skipRecorder.configurations.map(\.interfaceName) == ["bridge0"] &&
                diagnostics.get() == [
                    "peer-control listener skipped on en1: " +
                    "Peer-control server configuration failed: " +
                    "the interface en1 has no scope to announce on",
                ],
            "a Wi-Fi interface that left stopped the set, or went unreported")
        skipping.cancel()

        // The trusts that keep Ethernet and Wi-Fi open: any that peer
        // control may still have to reach there, including a removal the
        // other Mac acknowledged so recently that its reply may still be
        // lost and retried, and one it has not acknowledged for up to a
        // day after the revocation. A Mac that was reset never
        // acknowledges, and its removal must not keep them open for good.
        let grace = RotorFSPeerControlStoreService.acknowledgedRemovalGrace
        let window =
            RotorFSPeerControlStoreService.unacknowledgedRemovalWindow
        func trust(
            _ state: TLPeerTrustState, revokedAgo: TimeInterval = 0,
            acknowledgedAgo: TimeInterval? = nil,
            fingerprint: String = peerFingerprint
        ) throws -> TLPeerTrust {
            TLPeerTrust(
                fingerprint: try TLSPKIFingerprint(fingerprint),
                displayName: "MacBook", state: state,
                createdAt: now.addingTimeInterval(-revokedAgo),
                activatedAt: state == .prepared
                    ? nil : now.addingTimeInterval(-revokedAgo),
                revokedAt: state == .revoked || state == .revoking
                    ? now.addingTimeInterval(-revokedAgo) : nil,
                remoteRevocationAcknowledgedAt: acknowledgedAgo.map {
                    now.addingTimeInterval(-$0)
                })
        }
        let opening: [TLPeerTrust] = [
            try trust(.activePendingConfirmation), try trust(.active),
            try trust(.revoking), try trust(.revoked),
            try trust(.revoked, revokedAgo: window - 1),
            try trust(.revoked, acknowledgedAgo: grace - 1),
            try trust(
                .revoked, revokedAgo: window + 1, acknowledgedAgo: grace - 1),
        ]
        let closed: [TLPeerTrust] = [
            try trust(.prepared),
            try trust(.revoked, acknowledgedAgo: grace),
            try trust(.revoked, revokedAgo: window),
        ]
        func admits(_ trusts: [TLPeerTrust]) -> Bool {
            RotorFSPeerControlStoreService.admitsPeersOffCable(
                trusts, at: now)
        }
        try check(
            grace == 300 && window == 86_400 &&
                opening.allSatisfy { admits([$0]) } &&
                !admits(closed) && !admits([]) &&
                admits(closed + [opening[1]]),
            "the trusts that open Ethernet and Wi-Fi are not the ones peer control may still need there")

        // A removal of a Mac this one trusts again is no removal the
        // maintenance pass asks about, and the listeners read the same
        // rule: the new epoch is what keeps them open, and once it is
        // pending a new pairing, so not active, the old one counts again.
        let oldEpoch = try trust(.revoked)
        let trustedAgain = RotorFSPeerRevocationMaintainer.trustedAgain(
            [oldEpoch, try trust(.active)])
        let pairingAgain = RotorFSPeerRevocationMaintainer.trustedAgain(
            [oldEpoch, try trust(.prepared)])
        let otherMac = RotorFSPeerRevocationMaintainer.trustedAgain(
            [oldEpoch, try trust(.active, fingerprint: fingerprint)])
        try check(
            !RotorFSPeerRevocationMaintainer.awaitsAcknowledgment(
                oldEpoch, trustedAgain: trustedAgain) &&
                RotorFSPeerRevocationMaintainer.awaitsAcknowledgment(
                    oldEpoch, trustedAgain: pairingAgain) &&
                RotorFSPeerRevocationMaintainer.awaitsAcknowledgment(
                    oldEpoch, trustedAgain: otherMac) &&
                !RotorFSPeerRevocationMaintainer.awaitsAcknowledgment(
                    try trust(.revoked, acknowledgedAgo: 0),
                    trustedAgain: []) &&
                admits([oldEpoch, try trust(.prepared)]),
            "the listeners and the maintenance pass disagree on which removals still await the other Mac")

        // The store service reads that from its configuration, and keeps
        // its last answer through a read that fails rather than closing
        // and reopening every Ethernet and Wi-Fi listener.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-off-cable-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(version: 7), to: url)
        let store = TLProductStore(configurationURL: url)
        func service() throws -> RotorFSPeerControlStoreService {
            try proofService(
                store: store,
                coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                    store: store,
                    system: RotorFSPeerProofFixtureSystem(sessions: []).system),
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in }, revoke: { _ in }))
        }
        // The policy holds its service weakly, as the server's does, so
        // the service is kept for as long as the policy is asked.
        let storeService = try service()
        let stored = storeService.accessPolicy
        try check(
            !stored.admitsPeersOffCable(),
            "a Mac with no trust opened Ethernet and Wi-Fi")
        // The service reads the trusts against the clock, so the removal
        // is dated from it.
        func writeRemoval(revokedAgo: TimeInterval) throws {
            try writeRotorFSTestConfiguration(
                TLProductConfiguration(
                    version: 7,
                    peerTrusts: [TLPeerTrust(
                        id: trustID, fingerprint: try TLSPKIFingerprint(
                            peerFingerprint),
                        displayName: "MacBook", state: .revoked,
                        createdAt: now, activatedAt: now,
                        revokedAt: Date().addingTimeInterval(-revokedAgo))]),
                to: url)
        }
        try writeRemoval(revokedAgo: window + 60)
        try check(
            !stored.admitsPeersOffCable(),
            "a removal the other Mac never acknowledged kept Ethernet and Wi-Fi open past its window")
        try writeRemoval(revokedAgo: 0)
        try check(
            stored.admitsPeersOffCable(),
            "an unacknowledged removal did not open Ethernet and Wi-Fi")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: url.path)
        let unread = try service()
        try check(
            (try? store.load()) == nil && stored.admitsPeersOffCable() &&
                !unread.accessPolicy.admitsPeersOffCable(),
            "a failed read changed the last answer, or a service that never read the trusts opened Ethernet and Wi-Fi")
        withExtendedLifetime(storeService) {}
    }

    /// On macOS 27.2 a listener started while Local Network is off is
    /// ready and listening, announces nothing, and is not announced when
    /// the permission is turned on. The server finds the missing record,
    /// reports the refusal, and starts the listener again once macOS allows
    /// the network.
    private static func testUnannouncedListenersStartAgainWithLocalNetwork()
        throws
    {
        typealias Check = RotorFSPeerControlAnnouncementCheck
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let en6 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en6", localAddress: "fe80::1%en6")
        let en7 = RotorFSPeerControlInterfaceBinding(
            interfaceName: "en7", localAddress: "fe80::2%en7")
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let interfaces = RotorFSPeerControlServerTestBox([en6, en7])
        let denied = RotorFSPeerControlServerTestBox(true)
        let unanswered = RotorFSPeerControlServerTestBox(Set<String>())
        let made = RotorFSPeerControlServerTestBox(
            RotorFSPeerControlListenerAnnouncement.pending)
        let probes = RotorFSPeerControlServerTestBox([String]())
        let reports = RotorFSPeerControlServerTestBox(
            (required: [UUID](), restored: [UUID](), names: [String](),
             order: [String]()))
        let diagnostics = RotorFSPeerControlServerTestBox([String]())
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { interfaces.get() },
                makeListener: { configuration, _, failure in
                    recorder.make(
                        configuration, failure: failure,
                        announcement: made.get())
                },
                localNetworkDenied: { name in
                    probes.withLock { $0.append(name) }
                    return unanswered.get().contains(name)
                        ? nil : denied.get()
                },
                localNetworkPermissionRequired: { name, listener in
                    reports.withLock {
                        $0.required.append(listener)
                        $0.names.append(name)
                        $0.order.append("required")
                    }
                },
                localNetworkPermissionRestored: { _, listener in
                    reports.withLock {
                        $0.restored.append(listener)
                        $0.order.append("restored")
                    }
                }),
            diagnostic: { message in
                diagnostics.withLock { $0.append(message) }
            })
        try server.start()
        let second: UInt64 = 1_000_000_000
        var now = 100 * second

        // A registration still has its time: nothing is asked.
        server.checkAnnouncements(at: now)
        try check(
            probes.get().isEmpty && reports.get().required.isEmpty,
            "a listener whose registration is pending was asked about")

        // Both records are missing and macOS refuses: one question, and
        // each listener reports the refusal once.
        recorder.listeners.forEach { $0.set(.missing) }
        server.checkAnnouncements(at: now)
        try check(
            probes.get() == ["en6"] &&
                reports.get().names == ["en6", "en7"] &&
                Set(reports.get().required).count == 2 &&
                reports.get().restored.isEmpty,
            "missing records under a refusal did not report it once each")
        server.checkAnnouncements(
            at: now + Check.waitingIntervalNanoseconds - 1)
        try check(
            probes.get().count == 1,
            "the permission was asked about before the interval passed")
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            probes.get().count == 2 && reports.get().required.count == 2 &&
                recorder.listeners.count == 2 &&
                recorder.listeners.allSatisfy { !$0.cancelled },
            "a standing refusal reported again or disturbed the listeners")

        // An interface that gives no answer, as one whose cable was just
        // pulled, is not taken for the permission: the next one is
        // asked, and where none answers nothing changes.
        unanswered.withLock { $0 = ["en6"] }
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            probes.get().suffix(2) == ["en6", "en7"] &&
                recorder.listeners.count == 2 &&
                reports.get().restored.isEmpty,
            "an interface with no answer was not passed over for the next")
        unanswered.withLock { $0 = ["en6", "en7"] }
        denied.withLock { $0 = false }
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            probes.get().count == 6 && recorder.listeners.count == 2 &&
                reports.get().required.count == 2 &&
                reports.get().restored.isEmpty,
            "no answer about Local Network was taken for the permission")
        unanswered.withLock { $0 = [] }

        // The person turns the permission on. Nothing reports it; the
        // next question finds it, and the refresh every failed listener
        // gets replaces both, taking their reports back.
        denied.withLock { $0 = false }
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 4 &&
                recorder.listeners[0].cancelled &&
                recorder.listeners[1].cancelled &&
                recorder.listeners[2].started &&
                recorder.listeners[3].started &&
                recorder.configurations.suffix(2).map(\.interfaceName)
                    == ["en6", "en7"] &&
                Set(reports.get().restored) == Set(reports.get().required),
            "listeners that waited for Local Network were not started again when macOS allowed it")
        let askedBeforeAnnounced = probes.get().count
        recorder.listeners.suffix(2).forEach { $0.set(.announced) }
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            probes.get().count == askedBeforeAnnounced &&
                recorder.listeners.count == 4 &&
                reports.get().required.count == 2,
            "announced listeners were asked about or started again")

        // A record that goes missing later under a refusal reports it,
        // and takes it back when the record is out again by itself.
        denied.withLock { $0 = true }
        recorder.listeners[2].set(.missing)
        server.checkAnnouncements(at: now)
        try check(
            reports.get().required.count == 3 &&
                reports.get().names.last == "en6",
            "a record lost to a later refusal was not reported")
        recorder.listeners[2].set(.announced)
        server.checkAnnouncements(at: now)
        try check(
            reports.get().restored.count == 3 &&
                reports.get().restored.last == reports.get().required.last &&
                recorder.listeners.count == 4,
            "a record that came back did not take its report back")

        // A record missing while macOS allows the network — the person
        // allowed it between the registration and the question — gets
        // a new listener at once, and the next one only a minute later
        // if that does not help.
        denied.withLock { $0 = false }
        made.withLock { $0 = .missing }
        recorder.listeners[3].set(.missing)
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 5 && recorder.listeners[3].cancelled &&
                recorder.configurations[4].interfaceName == "en7" &&
                reports.get().required.count == 3,
            "an unexplained missing record did not get one new listener")
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 5 &&
                diagnostics.get().filter { $0.contains("en7") }.count == 1,
            "an unexplained missing record kept replacing its listener")
        let askedWhenLeft = probes.get().count
        now += Check.unexplainedIntervalNanoseconds - 1
        server.checkAnnouncements(at: now)
        try check(
            probes.get().count == askedWhenLeft,
            "a record left unannounced was asked about within the minute")
        // A refusal that came and went between two questions was seen by
        // none, so the record that is still missing a minute later gets
        // a new listener again, and so every minute, with one diagnostic.
        now += 1
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 6 && recorder.listeners[4].cancelled &&
                recorder.configurations[5].interfaceName == "en7" &&
                reports.get().required.count == 3,
            "a record still missing a minute later did not get a new listener")
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        now += Check.unexplainedIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 7 && recorder.listeners[5].cancelled &&
                diagnostics.get().filter { $0.contains("en7") }.count == 1,
            "a record that stays missing was not given a listener a minute, or was diagnosed again")
        // A refusal found by a later question is waited out like any.
        denied.withLock { $0 = true }
        server.checkAnnouncements(at: now)
        denied.withLock { $0 = false }
        made.withLock { $0 = .announced }
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 8 && recorder.listeners[6].cancelled &&
                reports.get().required.count == 4 &&
                reports.get().restored.count == 4,
            "a refusal found later was not waited out and recovered")

        // A listener that waits and is replaced on its interface, as when
        // its address changes, hands the wait on: the new listener
        // reports before the old report is taken back.
        denied.withLock { $0 = true }
        made.withLock { $0 = .missing }
        recorder.listeners[7].set(.missing)
        now += Check.waitingIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try check(
            reports.get().required.count == 5 &&
                reports.get().restored.count == 4,
            "the last refusal was not reported")
        interfaces.withLock {
            $0 = [en6, RotorFSPeerControlInterfaceBinding(
                interfaceName: "en7", localAddress: "fe80::3%en7")]
        }
        try server.refreshListeners()
        try check(
            recorder.listeners.count == 9 && recorder.listeners[7].cancelled &&
                recorder.listeners[8].started &&
                reports.get().required.count == 6 &&
                reports.get().restored.count == 5 &&
                reports.get().names.last == "en7" &&
                reports.get().order.suffix(2) == ["required", "restored"],
            "a waiting listener replaced on its interface dropped the wait")

        // A refusal that stands is asked about every few seconds for a
        // minute, and less often after it.
        let askedBeforeStanding = probes.get().count
        server.checkAnnouncements(at: now)
        now += Check.standingRefusalAfterNanoseconds
        server.checkAnnouncements(at: now)
        server.checkAnnouncements(
            at: now + Check.waitingIntervalNanoseconds)
        try check(
            probes.get().count == askedBeforeStanding + 2,
            "a refusal that stood for a minute was still asked about every few seconds")
        now += Check.standingRefusalIntervalNanoseconds
        server.checkAnnouncements(at: now)
        try check(
            probes.get().count == askedBeforeStanding + 3 &&
                reports.get().required.count == 6 &&
                reports.get().restored.count == 5,
            "a standing refusal was not asked about at its slower interval")
        server.cancel()
        try check(
            reports.get().restored == reports.get().required,
            "a stopped server left a listener waiting for Local Network")
    }

    /// The same recovery through the run loop, with no interface change
    /// and no restart: the loop asks while the record is missing and
    /// replaces the listener once macOS allows the network. The run loop
    /// watches this Mac's own interfaces, so the fixture's interface has a
    /// name no Ethernet port or bridge can have: a real port that changes
    /// while the test runs cannot replace its listener.
    private static func testRunLoopAnnouncesOnceLocalNetworkIsAllowed()
        throws
    {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let fixtureName = "rotorfsfixture6"
        try check(
            fixtureName.range(
                of: RotorFSPeerControlInterfaceChanges.watchedInterfaceRegex,
                options: .regularExpression) == nil,
            "the fixture interface has a name the run loop watches")
        let fixture = RotorFSPeerControlInterfaceBinding(
            interfaceName: fixtureName, localAddress: "fe80::1%\(fixtureName)")
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let made = RotorFSPeerControlServerTestBox(
            RotorFSPeerControlListenerAnnouncement.missing)
        let required = DispatchSemaphore(value: 0)
        let restored = DispatchSemaphore(value: 0)
        let starts = RotorFSPeerControlCounter()
        let stopRequested = RotorFSPeerControlServerTestBox(false)
        let stopAsks = RotorFSPeerControlCounter()
        let runFinished = DispatchSemaphore(value: 0)
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [fixture] },
                makeListener: { configuration, _, failure in
                    recorder.make(
                        configuration, failure: failure,
                        announcement: made.get(),
                        onStart: { starts.increment() })
                },
                localNetworkDenied: { _ in
                    // The first answer refuses; the permission is on by
                    // the second.
                    let denied = made.get() == .missing
                    made.withLock { $0 = .announced }
                    return denied
                },
                localNetworkPermissionRequired: { _, _ in required.signal() },
                localNetworkPermissionRestored: { _, _ in restored.signal() }),
            waitAfterListenerFailure: {})
        DispatchQueue(
            label: "RotorFSPeerControlServerTests.announce-loop"
        ).async {
            defer { runFinished.signal() }
            try? server.run(stopRequested: {
                stopAsks.increment()
                return stopRequested.get()
            })
        }
        defer { stopRequested.withLock { $0 = true } }
        guard required.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the run loop did not report a listener whose record Local Network keeps back")
        }
        guard restored.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the run loop did not start the listener again when Local Network was allowed")
        }
        // The replacement is made in the pass that retired the old one,
        // and that pass starts it.
        guard starts.wait(untilAtLeast: 2) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the run loop did not start a listener in place of the unannounced one")
        }
        // The loop asks whether to stop two or three times in each pass,
        // so four more asks reach the end of the pass after the
        // replacement: a loop that replaced the new listener too would
        // have made a third listener by then.
        guard stopAsks.wait(untilAtLeast: stopAsks.value + 4) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the run loop took no further pass after it replaced the listener")
        }
        try check(
            recorder.listeners.count == 2 && recorder.listeners[0].cancelled &&
                recorder.listeners[1].started &&
                !recorder.listeners[1].cancelled,
            "the run loop did not replace the unannounced listener exactly once")
        stopRequested.withLock { $0 = true }
        guard runFinished.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the announcing run loop did not exit")
        }
    }

    private static func testRunLoopBoundsListenerFailureRetries() throws {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        let bridge = RotorFSPeerControlInterfaceBinding(
            interfaceName: "bridge0", localAddress: "10.0.20.2")
        let recorder = RotorFSPeerControlServerListenerRecorder()
        let retryWaitEntered = DispatchSemaphore(value: 0)
        let retryWaitRelease = DispatchSemaphore(value: 0)
        let stopRequested = RotorFSPeerControlServerTestBox(false)
        let runError = RotorFSPeerControlServerTestBox<String?>(nil)
        let runFinished = DispatchSemaphore(value: 0)
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: handler(peer: activePeer()),
            accessPolicy: accessPolicy(peer: activePeer()),
            system: RotorFSPeerControlServerSystem(
                interfaces: { [bridge] },
                makeListener: { configuration, _, failure in
                    recorder.make(
                        configuration, failure: failure,
                        failWhenStarted: true)
                }),
            waitAfterListenerFailure: {
                // The delay ends only when the test releases it; every way
                // out of the test releases it.
                retryWaitEntered.signal()
                retryWaitRelease.wait()
            })
        DispatchQueue(label: "RotorFSPeerControlServerTests.run-loop").async {
            defer { runFinished.signal() }
            do {
                try server.run(stopRequested: { stopRequested.get() })
            } catch {
                runError.withLock { $0 = String(describing: error) }
            }
        }
        defer {
            stopRequested.withLock { $0 = true }
            retryWaitRelease.signal()
        }

        guard retryWaitEntered.wait(
            timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the failed listener did not enter its retry delay")
        }
        try check(
            recorder.listeners.count == 1,
            "the server retried while its failure delay was blocked")

        retryWaitRelease.signal()
        guard retryWaitEntered.wait(
            timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the server did not perform one released retry")
        }
        try check(
            recorder.listeners.count == 2,
            "the released failure delay did not permit exactly one retry")

        stopRequested.withLock { $0 = true }
        retryWaitRelease.signal()
        guard runFinished.wait(
            timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the stopped run loop did not exit")
        }
        try check(
            runError.get() == nil && recorder.listeners.count == 2 &&
                recorder.listeners.allSatisfy(\.cancelled),
            "stop retried again or did not cancel the active listener")
    }

    private static func testProofProviderUsesExactHelperBinding() throws {
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let observed = RotorFSPeerControlServerTestBox<
            RotorFSPeerProofHelperCommand?>(nil)
        let provider = RotorFSPeerPhysicalProofProcessProvider(system:
            RotorFSPeerProofHelperSystem(
                runClient: { command in
                    observed.withLock { $0 = command }
                    return RotorFSPeerProofHelperReceipt(
                        peerFingerprint: fingerprint,
                        reference: reference, challenge: challenge,
                        receiptID: requesterReceipt)
                },
                startServer: { _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                }))
        let descriptor = RotorFSPeerPhysicalProofDescriptor(
            transactionID: requestID, port: 43_210,
            challenge: challenge)
        let receipt = try provider.prove(
            descriptor, reference: reference,
            address: "10.0.20.1", rdmaDevice: "rdma_en2",
            expectedPeerFingerprint: fingerprint)
        try check(
            receipt.receiptID == requesterReceipt &&
                observed.get() == RotorFSPeerProofHelperCommand(
                    mode: .client, address: "10.0.20.1",
                    rdmaDevice: "rdma_en2", port: 43_210,
                    transactionID: reference.transactionID,
                    trustID: reference.trustID, challenge: challenge),
            "the client provider changed a descriptor helper argument")

        let mismatched = RotorFSPeerPhysicalProofProcessProvider(system:
            RotorFSPeerProofHelperSystem(
                runClient: { _ in RotorFSPeerProofHelperReceipt(
                    peerFingerprint: String(repeating: "d", count: 64),
                    reference: reference, challenge: challenge,
                    receiptID: requesterReceipt) },
                startServer: { _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                }))
        try expectFailure("a mismatched helper fingerprint was accepted") {
            _ = try mismatched.prove(
                descriptor, reference: reference,
                address: "10.0.20.1", rdmaDevice: "rdma_en2",
                expectedPeerFingerprint: fingerprint)
        }
        let extraField = Data((
            "{\"challenge\":\"\(challenge)\",\"extra\":true," +
            "\"peerFingerprint\":\"\(fingerprint)\"," +
            "\"receiptID\":\"\(requesterReceipt.uuidString.lowercased())\"," +
            "\"transactionID\":\"\(requestID.uuidString.lowercased())\"," +
            "\"trustID\":\"\(trustID.uuidString.lowercased())\"}").utf8)
        try expectFailure("a helper receipt with unknown JSON fields was accepted") {
            _ = try RotorFSPeerProofHelperJSON.receipt(from: extraField)
        }
    }

    private static func testDurableMutualTrustTransaction() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-proof-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let createdAt = Date()
        let expiresAt = createdAt.addingTimeInterval(300)
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let session = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_210, reference: reference, challenge: challenge),
            receipt: .success(RotorFSPeerProofHelperReceipt(
                peerFingerprint: peerFingerprint, reference: reference,
                challenge: challenge, receiptID: responderReceipt)),
            waitsForRelease: true)
        let helper = RotorFSPeerProofFixtureSystem(sessions: [session])
        let coordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: helper.system)
        let lifecycle = RotorFSPeerControlServerTestBox([String]())
        let failNextActivation = RotorFSPeerControlServerTestBox(false)
        let lifecycleStore = RotorFSPeerControlServerTestBox(store)
        let service = try proofService(
            store: store, coordinator: coordinator,
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { id in
                    lifecycle.withLock {
                        $0.append("activate:\(id.uuidString.lowercased())")
                    }
                    let shouldFail = failNextActivation.withLock { value in
                        defer { value = false }
                        return value
                    }
                    if shouldFail {
                        throw RotorFSPeerControlServerTestFailure(
                            description: "fixture runtime activation failed")
                    }
                },
                revoke: { id in
                    let state = try lifecycleStore.get()
                        .peerTrust(id: id).state.rawValue
                    lifecycle.withLock {
                        $0.append(
                            "revoke:\(state):\(id.uuidString.lowercased())")
                    }
                },
                trustAwaitsApproval: { id in
                    lifecycle.withLock {
                        $0.append(
                            "trust-request:\(id.uuidString.lowercased())")
                    }
                },
                trustDidBecomeActive: { id in
                    lifecycle.withLock {
                        $0.append(
                            "trust-active:\(id.uuidString.lowercased())")
                    }
                }))
        let request = prepareRequest(
            createdAt: createdAt, expiresAt: expiresAt)
        let preparedEnvelope = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: requestID, message: .prepareRequest(request)),
            context: proofContext())
        guard case .prepareResponse(let prepared) = preparedEnvelope.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the responder did not prepare mutual trust")
        }
        let durablePreparedTransaction = try store.load()
            .peerTrustTransactions.only
        try check(
            prepared.physicalProof.port == 43_210 &&
                prepared.physicalProof.challenge == challenge &&
                prepared.peer.state == .prepared && session.readyWaits >= 1 &&
                durablePreparedTransaction?.peerLinkLayerAddress ==
                    "36:a0:02:0c:0d:40",
            "prepare returned before exact helper readiness")
        try check(
            prepared.peer.hardwareModel == nil && prepared.peer.catalog == nil,
            "the prepared peer row carried a status-only field")
        // The store marks the epoch inside the prepare, because the commit
        // gate reads the mark there, but there is nothing to ask a person
        // yet: the requester is proving the link. The status row the App
        // polls says so, and reports the request only from this Mac's own
        // durable receipt on.
        try check(
            try store.peerTrust(id: trustID).approval ==
                .awaitingLocalApproval &&
                RotorFSTrustedPeer(
                    try store.peerTrust(id: trustID),
                    transactions: try store.load().peerTrustTransactions)
                    .pendingApproval == nil,
            "the status row asked about a request whose proof had not landed")
        _ = try RotorFSPeerControlCodec.encode(preparedEnvelope)
        try check(
            helper.commands.only == RotorFSPeerProofHelperCommand(
                mode: .server, address: "10.0.20.1",
                rdmaDevice: "rdma_en7", port: 0,
                transactionID: reference.transactionID,
                trustID: reference.trustID, challenge: challenge),
            "the responder helper did not use port zero and reversed binding")
        let prepareRetry = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                requestID: UUID(), message: .prepareRequest(request)),
            context: proofContext())
        guard case .prepareResponse(let retriedPreparation) =
                prepareRetry.message,
              retriedPreparation.physicalProof == prepared.physicalProof,
              helper.commands.count == 1 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an exact prepare retry launched a second helper")
        }
        session.releaseReceipt()
        try coordinator.synchronize(
            reference, expiresAt: expiresAt, now: Date())

        let statusEnvelope = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let proofState) = statusEnvelope.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "status exposed no durable proof receipt")
        }
        try check(
            proofState.responderPreparationReceipt == responderReceipt &&
                session.receiptWaits == 1 && proofState.awaitingApproval,
            "status did not expose the durable responder receipt, or answered the request itself")
        // The proved request is the question, and the person is asked it
        // once: the poll that finds the receipt durable announces it, and
        // the polls of the wait that follow do not ask again.
        let secondStatus = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse = secondStatus.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the request could not be polled twice")
        }
        try check(
            lifecycle.get() == [
                "trust-request:\(trustID.uuidString.lowercased())",
            ],
            "the proved request was announced other than exactly once")

        let commit = RotorFSPeerControlCommitRequest(
            reference: reference,
            physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                transactionID: requestID, trustID: trustID,
                peerCertificateFingerprint: fingerprint,
                receiptID: requesterReceipt),
            requesterActivationCommitment: requesterCommitment)
        // Trust is a confirmation: the proved transcript commits nothing
        // until the person here answers, and the refusal is the one
        // retryable one on this wire.
        let unanswered = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .commitRequest(commit)),
            context: proofContext())
        guard case .failure(.commit, let pending) = unanswered.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an unanswered trust request committed")
        }
        try check(
            pending.code ==
                RotorFSPeerControlFailureCode.responderApprovalPending &&
                pending.retryable &&
                store.load().peerTrustTransactions
                    .only?.hasActivationCommitment == false &&
                (try store.peerTrust(id: trustID)).state == .prepared,
            "the refused commit was not retryable, or wrote a commitment")
        try check(
            RotorFSTrustedPeer(
                try store.peerTrust(id: trustID),
                transactions: try store.load().peerTrustTransactions)
                .pendingApproval == .awaitingLocalApproval &&
                RotorFSTrustedPeer.remoteRow(
                    try store.peerTrust(id: trustID)).pendingApproval == nil,
            "status did not carry the question, or the peer row leaked it")

        guard let approved = try service.approvePendingTrust(trustID: trustID),
              let approvedAgain =
                try service.approvePendingTrust(trustID: trustID) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the request this Mac holds was answered as gone")
        }
        try check(
            approved.pendingApproval == nil &&
                approved.state == .prepared &&
                approvedAgain.pendingApproval == nil,
            "the answer did not clear the question, or was not idempotent")

        let firstCommit = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .commitRequest(commit)),
            context: proofContext())
        guard case .commitResponse(let committed) = firstCommit.message,
              let responderCommitment =
                committed.responderActivationCommitment else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the exact proof transcript did not commit")
        }
        let retryCommit = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .commitRequest(commit)),
            context: proofContext())
        guard case .commitResponse(let retried) = retryCommit.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a lost commit acknowledgement was not retryable")
        }
        try check(
            committed == retried &&
                retried.requesterPreparationReceipt == requesterReceipt &&
                retried.responderPreparationReceipt == responderReceipt &&
                retried.requesterActivationCommitment == requesterCommitment &&
                retried.responderActivationCommitment == responderCommitment,
            "the same transaction retry changed its durable transcript")

        let replay = RotorFSPeerControlCommitRequest(
            reference: reference,
            physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                transactionID: requestID, trustID: trustID,
                peerCertificateFingerprint: fingerprint,
                receiptID: UUID()),
            requesterActivationCommitment: requesterCommitment)
        let replayed = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .commitRequest(replay)),
            context: proofContext())
        guard case .failure(.commit, _) = replayed.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a changed proof receipt replay was accepted")
        }

        failNextActivation.withLock { $0 = true }
        let failedResolution = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .resolveRequest(reference)),
            context: proofContext())
        guard case .failure(.resolve, _) = failedResolution.message,
              try store.peerTrust(id: trustID).state == .active else {
            throw RotorFSPeerControlServerTestFailure(
                description: "runtime failure did not preserve durable active state")
        }
        try check(
            lifecycle.get() == [
                "trust-request:\(trustID.uuidString.lowercased())",
                "trust-active:\(trustID.uuidString.lowercased())",
                "activate:\(trustID.uuidString.lowercased())",
            ],
            "the durable transition callback or failed runtime attempt was skipped")

        // The responder has browsed the requester since: its stored row
        // now carries a model and a catalog that must stay off the wire.
        _ = try store.recordAuthenticatedPeerContact(
            id: trustID, displayName: "MacBook",
            routeHint: TLPeerRouteHint(
                host: "macbook.local", controlPort: 19_819,
                directAddress: nil, rdmaDevice: nil,
                authenticatedAt: createdAt),
            hardwareModel: "Mac17,2")
        _ = try store.recordPeerCatalog(
            id: trustID,
            catalog: (0..<TLProductStore.maximumCatalogShares).map { index in
                TLPeerCatalogShare(
                    id: UUID(), name: String(repeating: "n", count: 255),
                    port: 19_820, access: .readOnly, desiredState: .stopped,
                    available: false,
                    unavailableReason: String(repeating: "r", count: 512))
            },
            at: createdAt)
        let resolvedRetryEnvelope = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .resolveRequest(reference)),
            context: proofContext())
        guard case .resolveResponse(let retriedResolution) =
                resolvedRetryEnvelope.message,
              retriedResolution.transaction.phase == .resolved,
              retriedResolution.peer?.state == .active else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an exact active resolution did not recover runtime")
        }
        try check(
            retriedResolution.peer?.hardwareModel == nil &&
                retriedResolution.peer?.catalog == nil &&
                (try store.peerTrust(id: trustID).lastCatalog?.shares.count) ==
                    TLProductStore.maximumCatalogShares,
            "the resolved peer row carried a status-only field")
        try check(
            (try RotorFSPeerControlCodec.encode(resolvedRetryEnvelope)).count <
                RotorFSPeerControlConstants.maximumFrameBytes / 8,
            "a stored catalog grew the resolve frame")
        try check(
            lifecycle.get() == [
                "trust-request:\(trustID.uuidString.lowercased())",
                "trust-active:\(trustID.uuidString.lowercased())",
                "activate:\(trustID.uuidString.lowercased())",
                "activate:\(trustID.uuidString.lowercased())",
            ],
            "an active retry did not reconcile idempotently or repeated the transition callback")

        let restarted = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let restartedStatus = restarted.handler.response(
            to: RotorFSPeerControlEnvelope(message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let state) = restartedStatus.message,
              state.responderPreparationReceipt == responderReceipt else {
            throw RotorFSPeerControlServerTestFailure(
                description: "restart lost the durable responder receipt")
        }

        let failingRevocationService = try proofService(
            store: store, coordinator: coordinator,
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in },
                revoke: { _ in
                    throw RotorFSPeerPhysicalProofError.helperFailure(
                        "fixture runtime removal failed")
                }))
        let revokeID = RotorFSPeerRevocationTransactionID.make(for: trustID)
        let revoke = RotorFSPeerControlRevokeRequest(
            transactionID: revokeID, trustID: trustID,
            peerFingerprint: peerFingerprint)
        let failedRevocation = failingRevocationService.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeRequest(revoke)),
            context: proofContext())
        guard case .failure(.revoke, _) = failedRevocation.message,
              try store.peerTrust(id: trustID).state == .revoking else {
            throw RotorFSPeerControlServerTestFailure(
                description: "runtime revocation failure did not stay blocked")
        }
        let completedRevocation = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeRequest(revoke)),
            context: proofContext())
        guard case .revokeResponse(let revoked) = completedRevocation.message,
              revoked.phase == .revoked,
              try store.peerTrust(id: trustID).state == .revoked else {
            throw RotorFSPeerControlServerTestFailure(
                description: "revocation did not retry runtime removal before tombstone")
        }
        try check(
            lifecycle.get().last ==
                "revoke:revoking:\(trustID.uuidString.lowercased())",
            "revocation did not block configuration before runtime removal")
        let changedRevocation = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeRequest(
                RotorFSPeerControlRevokeRequest(
                    transactionID: UUID(), trustID: trustID,
                    peerFingerprint: peerFingerprint))),
            context: proofContext())
        guard case .failure(.revoke, _) = changedRevocation.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a changed revocation transaction was accepted")
        }
        let changedRevocationFingerprint = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeRequest(
                RotorFSPeerControlRevokeRequest(
                    transactionID: revokeID, trustID: trustID,
                    peerFingerprint: String(repeating: "e", count: 64)))),
            context: proofContext())
        guard case .failure(.revoke, _) =
                changedRevocationFingerprint.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a changed revocation fingerprint was accepted")
        }
        let forgedAcknowledgement = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .revokeAckRequest(
                RotorFSPeerControlRevokeAcknowledgement(
                    transactionID: revokeID, trustID: trustID,
                    revokedAt: Date()))),
            context: RotorFSPeerAuthenticatedContext(
                fingerprint: String(repeating: "e", count: 64),
                interfaceName: "bridge0",
                localEndpoint: "10.0.20.1:19819",
                remoteEndpoint: "10.0.20.3:50000"))
        guard case .failure(.revokeAck, _) =
                forgedAcknowledgement.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an unrelated bridge peer acknowledged revocation")
        }

        let maintenanceTransactions =
            RotorFSPeerControlServerTestBox([UUID]())
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: store,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in },
                revoke: { _ in
                    throw RotorFSPeerControlServerTestFailure(
                        description: "maintenance repeated completed runtime removal")
                }),
            remoteRevoke: { _, transactionID, _ in
                let attempt = maintenanceTransactions.withLock { values -> Int in
                    values.append(transactionID)
                    return values.count
                }
                if attempt == 1 {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "fixture peer is offline")
                }
                return Date()
            })
        let offlineAttempt = try maintainer.attempt(trustID: trustID)
        try check(
            offlineAttempt.peer.state == .revoked &&
                offlineAttempt.peer.remoteRevocationAcknowledgedAt == nil &&
                offlineAttempt.remoteFailure != nil,
            "offline revocation did not preserve the local tombstone")
        let retriedAttempt = try maintainer.attempt(trustID: trustID)
        let transactionIDs = maintenanceTransactions.get()
        try check(
            retriedAttempt.peer.state == .revoked &&
                retriedAttempt.peer.remoteRevocationAcknowledgedAt != nil &&
                retriedAttempt.remoteFailure == nil &&
                transactionIDs.count == 2 &&
                Set(transactionIDs).count == 1 &&
                transactionIDs[0] ==
                    RotorFSPeerRevocationTransactionID.make(for: trustID) &&
                transactionIDs[0] != trustID,
            "offline revocation retry did not reuse one stable transaction ID")
        maintainer.runPending()
        try check(
            maintenanceTransactions.get().count == 2,
            "acknowledged revocation was retried")
    }

    private static func testActivationRecoveryAfterLostReplyAndRuntimeFailure()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-activation-recovery-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, transaction) = try makeCommittedPendingStore(root: root)
        let createdAt = transaction.createdAt

        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let wifiContext = RotorFSPeerAuthenticatedContext(
            fingerprint: peerFingerprint, interfaceName: "en0",
            localEndpoint: "192.168.1.10:19819",
            remoteEndpoint: "192.168.1.11:50000")
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        try check(
            service.accessPolicy.permitsTLS(
                fingerprint: peerFingerprint, interfaceName: "en0"),
            "a complete pending epoch could not establish pinned recovery TLS")
        try service.accessPolicy.authorize(
            RotorFSPeerControlIngressRoute(
                operation: .status, trustID: trustID),
            context: wifiContext)
        try service.accessPolicy.authorize(
            RotorFSPeerControlIngressRoute(
                operation: .resolve, trustID: trustID),
            context: wifiContext)
        try expectFailure("a complete pending epoch received Wi-Fi catalog authority") {
            try service.accessPolicy.authorize(
                RotorFSPeerControlIngressRoute(
                    operation: .catalog, trustID: trustID),
                context: wifiContext)
        }
        let pinnedStatus = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .statusRequest(reference)),
            context: wifiContext)
        guard case .statusResponse(let pendingState) = pinnedStatus.message,
              pendingState.phase == .committed else {
            throw RotorFSPeerControlServerTestFailure(
                description: "pinned Wi-Fi status could not read the complete pending transcript")
        }
        let deniedCatalog = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .catalogRequest(
                RotorFSPeerControlCatalogRequest(trustID: trustID))),
            context: wifiContext)
        guard case .failure(.catalog, _) = deniedCatalog.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "pinned pending recovery exposed the catalog")
        }

        let remoteState = RotorFSPeerControlTransactionState(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID, phase: .resolved,
            requesterPreparationReceipt:
                transaction.localPreparationReceipt,
            responderPreparationReceipt:
                transaction.remotePreparationReceipt,
            requesterActivationCommitment:
                transaction.localActivationCommitment,
            responderActivationCommitment:
                transaction.remoteActivationCommitment,
            updatedAt: createdAt, expiresAt: transaction.expiresAt,
            detail: nil)
        let changedExpiryState = RotorFSPeerControlTransactionState(
            transactionID: remoteState.transactionID,
            trustID: remoteState.trustID, phase: remoteState.phase,
            requesterPreparationReceipt:
                remoteState.requesterPreparationReceipt,
            responderPreparationReceipt:
                remoteState.responderPreparationReceipt,
            requesterActivationCommitment:
                remoteState.requesterActivationCommitment,
            responderActivationCommitment:
                remoteState.responderActivationCommitment,
            updatedAt: remoteState.updatedAt,
            expiresAt: transaction.expiresAt.addingTimeInterval(1),
            detail: nil)
        let remotePeer = RotorFSTrustedPeer(
            id: trustID, displayName: "Studio", fingerprint: fingerprint,
            state: .active, createdAt: createdAt, activatedAt: createdAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [])
        let remoteOperations = RotorFSPeerControlServerTestBox([String]())
        let remoteReferences = RotorFSPeerControlServerTestBox(
            [RotorFSPeerControlTransactionReference]())
        let statusCalls = RotorFSPeerControlServerTestBox(0)
        let resolveCalls = RotorFSPeerControlServerTestBox(0)
        let remote = RotorFSPeerActivationRecoveryRemote(
            status: { _, value in
                remoteOperations.withLock { $0.append("status") }
                remoteReferences.withLock { $0.append(value) }
                let call = statusCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                return call == 1 ? changedExpiryState : remoteState
            },
            resolve: { _, value in
                remoteOperations.withLock { $0.append("resolve") }
                remoteReferences.withLock { $0.append(value) }
                let call = resolveCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    return RotorFSPeerControlResolution(
                        transaction: changedExpiryState, peer: remotePeer)
                }
                if call == 2 {
                    throw RotorFSPeerControlClientError.unexpectedEnd
                }
                return RotorFSPeerControlResolution(
                    transaction: remoteState, peer: remotePeer)
            })
        let activationAttempts = RotorFSPeerControlServerTestBox(0)
        let activationNotifications = RotorFSPeerControlServerTestBox(0)
        let runtime = RotorFSPeerControlRuntimeLifecycle(
            activate: { _ in
                let attempt = activationAttempts.withLock { value -> Int in
                    value += 1
                    return value
                }
                if attempt == 1 {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "fixture activation failed")
                }
            },
            revoke: { _ in },
            trustDidBecomeActive: { _ in
                activationNotifications.withLock { $0 += 1 }
            })
        let maintainer = RotorFSPeerActivationRecoveryMaintainer(
            store: store, runtimeLifecycle: runtime, remote: remote)
        try expectFailure("a changed status expiry was accepted") {
            _ = try maintainer.attempt(reference)
        }
        try expectFailure("a changed resolve expiry was accepted") {
            _ = try maintainer.attempt(reference)
        }
        try expectFailure("a lost resolve reply was treated as no mutation") {
            _ = try maintainer.attempt(reference)
        }
        try check(
            try store.peerTrust(id: trustID).state ==
                .activePendingConfirmation,
            "a lost remote resolve reply changed local durable state")
        try expectFailure("a local runtime failure returned recovery success") {
            _ = try maintainer.attempt(reference)
        }
        try check(
            try store.peerTrust(id: trustID).state == .active &&
                activationNotifications.get() == 1,
            "runtime failure rolled back trust or repeated its transition callback")
        maintainer.runPending()
        let restarted = RotorFSPeerActivationRecoveryMaintainer(
            store: store, runtimeLifecycle: runtime, remote: remote)
        let restartedFailures = try restarted
            .reconcileActiveTrustsAfterRestart()
        try check(
            restartedFailures.isEmpty &&
                activationAttempts.get() == 3,
            "live or restart recovery did not retry active runtime reconciliation")
        try check(
            remoteOperations.get() == [
                "status", "status", "resolve", "status", "resolve",
                "status", "resolve",
            ] && remoteReferences.get().allSatisfy { $0 == reference },
            "resolved-status recovery skipped resolve or created a new transaction ID")
    }

    private static func testRevocationMaintenanceRotatesPendingPeers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-revocation-rotation-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let activatedAt = createdAt.addingTimeInterval(1)
        let revokedAt = activatedAt.addingTimeInterval(1)
        let pendingPeers = try (0..<40).map { index in
            TLPeerTrust(
                id: rotorFSTestUUID(UInt64(3_000 + index)),
                fingerprint: try TLSPKIFingerprint(peerFingerprint),
                displayName: String(format: "Revoked Peer %02d", index),
                state: .revoked, createdAt: createdAt,
                activatedAt: activatedAt, revokedAt: revokedAt)
        }
        let configurationURL = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(version: 7, peerTrusts: pendingPeers),
            to: configurationURL)
        let attempts = RotorFSPeerControlServerTestBox([UUID]())
        let runtime = RotorFSPeerControlRuntimeLifecycle(
            activate: { _ in },
            revoke: { _ in
                throw RotorFSPeerControlServerTestFailure(
                    description: "a revoked peer repeated runtime removal")
            })
        let remote: RotorFSPeerRevocationMaintainer.RemoteRevoke = {
            peer, _, _ in
            attempts.withLock { $0.append(peer.id) }
            throw RotorFSPeerControlServerTestFailure(
                description: "fixture peer stays offline")
        }
        let firstProcess = RotorFSPeerRevocationMaintainer(
            store: TLProductStore(configurationURL: configurationURL),
            runtimeLifecycle: runtime, remoteRevoke: remote,
            rotationSlot: { 0 })
        firstProcess.runPending()
        let restartedProcess = RotorFSPeerRevocationMaintainer(
            store: TLProductStore(configurationURL: configurationURL),
            runtimeLifecycle: runtime, remoteRevoke: remote,
            rotationSlot: { 1 })
        restartedProcess.runPending()
        let attemptedIDs = attempts.get()
        let orderedIDs = pendingPeers.map(\.id).sorted {
            $0.uuidString < $1.uuidString
        }
        let expectedSecondPass = Array(orderedIDs.dropFirst(32)) +
            Array(orderedIDs.prefix(24))
        try check(
            attemptedIDs.count == 64 &&
                Array(attemptedIDs.prefix(32)) ==
                    Array(orderedIDs.prefix(32)) &&
                Array(attemptedIDs.dropFirst(32)) == expectedSecondPass &&
                Set(attemptedIDs) == Set(orderedIDs),
            "maintainer restart did not rotate the bounded 32-peer revocation batch")
    }

    private static func testSimultaneousRevocationMaintenanceIsSingleFlight()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-revocation-single-flight-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let revokedAt = createdAt.addingTimeInterval(2)
        let peer = TLPeerTrust(
            id: trustID, fingerprint: try TLSPKIFingerprint(peerFingerprint),
            displayName: "MacBook", state: .revoked,
            createdAt: createdAt,
            activatedAt: createdAt.addingTimeInterval(1),
            revokedAt: revokedAt)
        let configurationURL = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(version: 7, peerTrusts: [peer]),
            to: configurationURL)
        let store = TLProductStore(configurationURL: configurationURL)
        _ = try store.load()

        let remoteEntered = DispatchSemaphore(value: 0)
        let remoteRelease = DispatchSemaphore(value: 0)
        let remoteCalls = RotorFSPeerControlServerTestBox(0)
        let transactionIDs = RotorFSPeerControlServerTestBox([UUID]())
        let waits = RotorFSPeerControlCounter()
        let maintainer = RotorFSPeerRevocationMaintainer(
            store: store,
            runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in },
                revoke: { _ in
                    throw RotorFSPeerControlServerTestFailure(
                        description: "a revoked epoch repeated runtime removal")
                }),
            remoteRevoke: { _, transactionID, _ in
                let call = remoteCalls.withLock { value -> Int in
                    value += 1
                    return value
                }
                transactionIDs.withLock { $0.append(transactionID) }
                guard call == 1 else {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "a simultaneous retry made a second remote call")
                }
                remoteEntered.signal()
                remoteRelease.wait()
                return revokedAt.addingTimeInterval(1)
            },
            operationCoordinator: RotorFSPeerTrustOperationCoordinator(
                onWait: { waits.increment() }))
        // The first remote call returns only when the test releases it;
        // every way out of the test releases it.
        defer { remoteRelease.signal() }
        let outcomes = RotorFSPeerControlServerTestBox([Bool]())
        let firstDone = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let succeeded: Bool
            do {
                let result = try maintainer.attempt(trustID: trustID)
                succeeded = result.remoteFailure == nil &&
                    result.peer.remoteRevocationAcknowledgedAt != nil
            } catch {
                succeeded = false
            }
            outcomes.withLock { $0.append(succeeded) }
            firstDone.signal()
        }
        guard remoteEntered.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the first remote revocation did not start")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let succeeded: Bool
            do {
                let result = try maintainer.attempt(trustID: trustID)
                succeeded = result.remoteFailure == nil &&
                    result.peer.remoteRevocationAcknowledgedAt != nil
            } catch {
                succeeded = false
            }
            outcomes.withLock { $0.append(succeeded) }
            secondDone.signal()
        }
        // The retry is released only once it waits behind the first
        // call's remote operation, so the two overlap however the threads
        // are scheduled.
        guard waits.wait(untilAtLeast: 1) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the simultaneous maintenance retry did not wait for the first")
        }
        remoteRelease.signal()
        guard firstDone.wait(timeout: .now() + hangGuard) == .success,
              secondDone.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "simultaneous revocation maintenance did not finish")
        }
        try check(
            remoteCalls.get() == 1 && outcomes.get() == [true, true] &&
                transactionIDs.get() == [
                    RotorFSPeerRevocationTransactionID.make(for: trustID),
                ] &&
                (try store.peerTrust(id: trustID)
                    .remoteRevocationAcknowledgedAt) != nil,
            "simultaneous maintenance duplicated remote revocation or returned stale state")
    }

    private static func testSimultaneousRevocationIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-simultaneous-revocation-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let activatedAt = createdAt.addingTimeInterval(1)
        let peer = TLPeerTrust(
            id: trustID, fingerprint: try TLSPKIFingerprint(peerFingerprint),
            displayName: "MacBook", state: .active,
            createdAt: createdAt, activatedAt: activatedAt,
            routeHints: [TLPeerRouteHint(
                host: "10.0.20.2",
                controlPort: RotorFSPeerControlConstants.controlPort,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                authenticatedAt: createdAt)])
        let transaction = try trustTransaction(
            createdAt: createdAt,
            localReceipt: requesterReceipt, remoteReceipt: responderReceipt,
            localCommitment: requesterCommitment,
            remoteCommitment: responderCommitment)
        let configurationURL = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(
                version: 7, peerTrusts: [peer],
                peerTrustTransactions: [transaction]),
            to: configurationURL)
        let store = TLProductStore(configurationURL: configurationURL)
        _ = try store.load()

        let runtimeEntered = DispatchSemaphore(value: 0)
        let runtimeRelease = DispatchSemaphore(value: 0)
        let runtimeCalls = RotorFSPeerControlServerTestBox(0)
        let waits = RotorFSPeerControlCounter()
        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in },
                revoke: { _ in
                    let call = runtimeCalls.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if call == 1 {
                        runtimeEntered.signal()
                        runtimeRelease.wait()
                    }
                }),
            operationCoordinator: RotorFSPeerTrustOperationCoordinator(
                onWait: { waits.increment() }))
        // The first runtime removal returns only when the test releases
        // it; every way out of the test releases it.
        defer { runtimeRelease.signal() }
        let revokeID = RotorFSPeerRevocationTransactionID.make(for: trustID)
        let request = RotorFSPeerControlEnvelope(message: .revokeRequest(
            RotorFSPeerControlRevokeRequest(
                transactionID: revokeID, trustID: trustID,
                peerFingerprint: peerFingerprint)))
        let responses = RotorFSPeerControlServerTestBox(
            [RotorFSPeerControlEnvelope]())
        let firstDone = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let response = service.handler.response(
                to: request, context: proofContext())
            responses.withLock { $0.append(response) }
            firstDone.signal()
        }
        guard runtimeEntered.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the first revocation did not reach runtime removal")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let response = service.handler.response(
                to: request, context: proofContext())
            responses.withLock { $0.append(response) }
            secondDone.signal()
        }
        // The duplicate is released only once it waits behind the first
        // revocation's epoch operation.
        guard waits.wait(untilAtLeast: 1) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the duplicate revocation did not wait for the first")
        }
        runtimeRelease.signal()
        guard firstDone.wait(timeout: .now() + hangGuard) == .success,
              secondDone.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "simultaneous revocation did not finish")
        }
        try check(
            responses.get().count == 2 && responses.get().allSatisfy {
                if case .revokeResponse(let value) = $0.message {
                    return value.phase == .revoked
                }
                return false
            } && runtimeCalls.get() == 1 &&
                (try store.peerTrust(id: trustID).state) == .revoked &&
                (try store.load().peerTrustTransactions.isEmpty),
            "simultaneous revocation repeated runtime removal or lost its tombstone")
    }

    private static func testResolveAndRevokeShareOneEpochOperation() throws {
        func run(resolveFirst: Bool) throws {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "rotorfs-resolve-revoke-\(resolveFirst)-\(UUID().uuidString)",
                    isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            let peer = TLPeerTrust(
                id: trustID,
                fingerprint: try TLSPKIFingerprint(peerFingerprint),
                displayName: "MacBook", state: .active,
                createdAt: createdAt,
                activatedAt: createdAt.addingTimeInterval(1))
            let transaction = try trustTransaction(
                createdAt: createdAt,
                localReceipt: requesterReceipt,
                remoteReceipt: responderReceipt,
                localCommitment: requesterCommitment,
                remoteCommitment: rotorFSTestUUID(8_888))
            let configurationURL = root.appendingPathComponent("config.json")
            try writeRotorFSTestConfiguration(
                TLProductConfiguration(
                    version: 7, peerTrusts: [peer],
                    peerTrustTransactions: [transaction]),
                to: configurationURL)
            let store = TLProductStore(configurationURL: configurationURL)
            _ = try store.load()

            let firstEntered = DispatchSemaphore(value: 0)
            let firstRelease = DispatchSemaphore(value: 0)
            let events = RotorFSPeerControlServerTestBox([String]())
            // Counts each time a caller finds the epoch's operation taken
            // and waits for it, and the resolve's answer where the resolve
            // comes second.
            let reached = RotorFSPeerControlCounter()
            let service = try proofService(
                store: store,
                coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                    store: store,
                    system: RotorFSPeerProofFixtureSystem(sessions: []).system),
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in
                        events.withLock { $0.append("activate") }
                        if resolveFirst {
                            firstEntered.signal()
                            firstRelease.wait()
                        }
                    },
                    revoke: { _ in
                        events.withLock { $0.append("revoke") }
                        if !resolveFirst {
                            firstEntered.signal()
                            firstRelease.wait()
                        }
                    }),
                operationCoordinator: RotorFSPeerTrustOperationCoordinator(
                    onWait: { reached.increment() }))
            // The first operation returns only when the test releases it;
            // every way out of the test releases it.
            defer { firstRelease.signal() }
            let reference = RotorFSPeerControlTransactionReference(
                transactionID: requestID, trustID: trustID)
            let revokeID = RotorFSPeerRevocationTransactionID.make(for: trustID)
            let resolveResponse = RotorFSPeerControlServerTestBox<
                RotorFSPeerControlEnvelope?>(nil)
            let revokeResponse = RotorFSPeerControlServerTestBox<
                RotorFSPeerControlEnvelope?>(nil)
            let firstDone = DispatchSemaphore(value: 0)
            let secondDone = DispatchSemaphore(value: 0)
            if resolveFirst {
                DispatchQueue.global(qos: .userInitiated).async {
                    let value = service.handler.response(
                        to: RotorFSPeerControlEnvelope(
                            message: .resolveRequest(reference)),
                        context: proofContext())
                    resolveResponse.withLock { $0 = value }
                    firstDone.signal()
                }
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    let value = service.handler.response(
                        to: RotorFSPeerControlEnvelope(message: .revokeRequest(
                            RotorFSPeerControlRevokeRequest(
                                transactionID: revokeID, trustID: trustID,
                                peerFingerprint: peerFingerprint))),
                        context: proofContext())
                    revokeResponse.withLock { $0 = value }
                    firstDone.signal()
                }
            }
            guard firstEntered.wait(timeout: .now() + hangGuard) == .success else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "the first epoch operation did not start")
            }
            if resolveFirst {
                DispatchQueue.global(qos: .userInitiated).async {
                    let value = service.handler.response(
                        to: RotorFSPeerControlEnvelope(message: .revokeRequest(
                            RotorFSPeerControlRevokeRequest(
                                transactionID: revokeID, trustID: trustID,
                                peerFingerprint: peerFingerprint))),
                        context: proofContext())
                    revokeResponse.withLock { $0 = value }
                    secondDone.signal()
                }
            } else {
                DispatchQueue.global(qos: .userInitiated).async {
                    let value = service.handler.response(
                        to: RotorFSPeerControlEnvelope(
                            message: .resolveRequest(reference)),
                        context: proofContext())
                    resolveResponse.withLock { $0 = value }
                    reached.increment()
                    secondDone.signal()
                }
            }
            // The first operation is released only once the second has
            // reached the epoch. A revoke that arrives during a resolve
            // waits behind the resolve's epoch operation. A resolve that
            // arrives during a revoke either waits behind it too, or is
            // refused at once, since the revoke marks the epoch revoking
            // before its runtime removal; either keeps the two apart.
            guard reached.wait(untilAtLeast: 1) else {
                throw RotorFSPeerControlServerTestFailure(
                    description: resolveFirst
                        ? "the revoke did not wait for the resolve's epoch operation"
                        : "the resolve neither waited for the revoke's epoch operation nor answered")
            }
            firstRelease.signal()
            guard firstDone.wait(timeout: .now() + hangGuard) == .success,
                  secondDone.wait(timeout: .now() + hangGuard) == .success else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "resolve and revoke did not finish")
            }
            if resolveFirst {
                guard case .resolveResponse = resolveResponse.get()?.message,
                      case .revokeResponse = revokeResponse.get()?.message,
                      events.get() == ["activate", "revoke"] else {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "resolve-first serialization did not converge")
                }
            } else {
                guard case .failure(.resolve, _) =
                        resolveResponse.get()?.message,
                      case .revokeResponse = revokeResponse.get()?.message,
                      events.get() == ["revoke"] else {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "revoke-first serialization did not converge")
                }
            }
            try check(
                (try store.peerTrust(id: trustID).state) == .revoked &&
                    (try store.load().peerTrustTransactions.isEmpty),
                "resolve/revoke serialization did not preserve one tombstone")
        }

        try run(resolveFirst: true)
        try run(resolveFirst: false)
    }

    private static func testCompletedActivationRecoveryIgnoresRouteChange()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-expired-resolution-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let createdAt = Date().addingTimeInterval(-601)
        let transaction = try trustTransaction(
            createdAt: createdAt,
            localReceipt: responderReceipt, remoteReceipt: requesterReceipt,
            localCommitment: responderCommitment,
            remoteCommitment: requesterCommitment)
        let route = TLPeerRouteHint(
            host: "10.0.20.2",
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
            authenticatedAt: createdAt)
        var preparedTransaction = transaction
        preparedTransaction.remoteActivationCommitment = nil
        _ = try store.preparePeerTrustTransaction(
            preparedTransaction, routeHint: route, at: createdAt,
            beforeCommit: {})
        let committed = try store.commitPeerTrustActivation(
            transaction, at: createdAt.addingTimeInterval(1),
            beforeCommit: {})
        try check(
            committed.peer.state == .activePendingConfirmation &&
                transaction.expiresAt < Date(),
            "the expired recovery fixture is not a durable committed trust")

        let lifecycle = RotorFSPeerControlServerTestBox([String]())
        let runtimeLifecycle = RotorFSPeerControlRuntimeLifecycle(
            activate: { id in lifecycle.withLock {
                $0.append("activate:\(id.uuidString.lowercased())")
            } },
            revoke: { _ in },
            trustDidBecomeActive: { id in lifecycle.withLock {
                $0.append("trust-active:\(id.uuidString.lowercased())")
            } })
        let exact = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: runtimeLifecycle)
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let status = exact.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let statusTransaction) = status.message,
              statusTransaction.phase == .committed else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an expired complete transaction could not resume")
        }

        let routeResolutionAttempts = RotorFSPeerControlServerTestBox(0)
        let changedBinding = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: runtimeLifecycle,
            transactionBinding: { _, _ in
                routeResolutionAttempts.withLock { $0 += 1 }
                return RotorFSPeerProofResponderBinding(
                    localAddress: "10.0.20.1",
                    peerAddress: "10.0.20.2",
                    peerLinkLayerAddress: "36:a0:02:0c:0d:41",
                    bridgeMember: "en8", rdmaDevice: "rdma_en8")
            })
        let changedStatus = changedBinding.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let changedStatusTransaction) =
                changedStatus.message,
              changedStatusTransaction == statusTransaction else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a route change hid the durable completed transcript")
        }
        let changedResponse = changedBinding.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .resolveRequest(reference)),
            context: proofContext())
        guard case .resolveResponse(let changedResolution) =
                changedResponse.message,
              changedResolution.peer?.state == .active,
              routeResolutionAttempts.get() == 0 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "completed recovery treated a current route hint as authority")
        }
        let changedIdentity = RotorFSPeerAuthenticatedContext(
            fingerprint: String(repeating: "e", count: 64),
            interfaceName: "bridge0",
            localEndpoint: "10.0.20.1:19819",
            remoteEndpoint: "10.0.20.2:50000")
        let forgedResponse = exact.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .resolveRequest(reference)),
            context: changedIdentity)
        guard case .failure(.resolve, _) = forgedResponse.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "changed identity activated an expired trust")
        }

        let resolved = exact.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .resolveRequest(reference)),
            context: proofContext())
        guard case .resolveResponse(let resolution) = resolved.message,
              resolution == changedResolution else {
            throw RotorFSPeerControlServerTestFailure(
                description: "lost completed resolution was not retryable")
        }
        try check(
            lifecycle.get() == [
                "trust-active:\(trustID.uuidString.lowercased())",
                "activate:\(trustID.uuidString.lowercased())",
                "activate:\(trustID.uuidString.lowercased())",
            ],
            "expired exact retry repeated activation transition or skipped runtime reconciliation")
    }

    /// The other end of the announcement. A request this server announced
    /// stops awaiting the answer here four ways — Trust, Don't Trust, the
    /// withdrawal of a request nobody is asking after, and the pass that
    /// finds an epoch which has stopped waiting without either verb, the
    /// expiry and an answer made through the store among them — and each
    /// reports the ending exactly once, so whatever posted the banner
    /// takes it back and no path takes it back twice. A request nothing
    /// announced reports nothing: there is no banner to take back.
    private static func testAnnouncedTrustRequestReportsItsEnding() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-trust-ending-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let announcements = RotorFSPeerControlServerTestBox<[String]>([])
        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in },
                trustAwaitsApproval: { id in
                    announcements.withLock {
                        $0.append("asks:\(id.uuidString.lowercased())")
                    }
                },
                trustRequestEnded: { id in
                    announcements.withLock {
                        $0.append("ends:\(id.uuidString.lowercased())")
                    }
                }))
        func ask(at createdAt: Date = Date()) throws {
            _ = try store.preparePeerTrustTransaction(
                try trustTransaction(
                    createdAt: createdAt, localReceipt: responderReceipt),
                routeHint: TLPeerRouteHint(
                    host: "10.0.20.2",
                    controlPort: RotorFSPeerControlConstants.controlPort,
                    directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                    authenticatedAt: createdAt),
                at: createdAt, approval: .awaitingLocalApproval,
                beforeCommit: {})
        }
        // The poll that finds the durable proof receipt is what asks the
        // person, and every poll after it asks nobody again.
        func announce() throws {
            guard case .statusResponse(let polled) = service.handler.response(
                to: RotorFSPeerControlEnvelope(
                    message: .statusRequest(reference)),
                context: proofContext()).message,
                polled.awaitingApproval else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "the requester could not ask after its request")
            }
        }
        func forget() throws {
            _ = try? store.abortPendingPeerTrustActivation(
                transactionID: requestID, trustID: trustID)
            announcements.withLock { $0.removeAll() }
        }
        let asks = "asks:\(trustID.uuidString.lowercased())"
        let ends = "ends:\(trustID.uuidString.lowercased())"

        // Trust. The question was asked once for two polls, and the answer
        // itself is what ends it — not the pass that comes along later,
        // which by then has nothing left to say.
        try ask()
        try announce()
        try announce()
        _ = try service.approvePendingTrust(trustID: trustID)
        _ = try service.approvePendingTrust(trustID: trustID)
        try check(
            announcements.get() == [asks, ends],
            "Pair did not end the announcement once")
        service.withdrawUnpolledTrustRequests(at: Date())
        try check(
            announcements.get() == [asks, ends],
            "the pass reported the ending Trust had already reported")

        // Don't Trust, which takes the epoch with it.
        try forget()
        try ask()
        try announce()
        try check(
            try service.declinePendingTrust(trustID: trustID) &&
                !service.declinePendingTrust(trustID: trustID),
            "Decline did not remove the request it was given")
        try check(
            announcements.get() == [asks, ends],
            "Decline did not end the announcement once")

        // The withdrawal of a request nobody is asking after any more: the
        // refusal the person would have made, made for them, so it ends
        // the announcement exactly as their refusal does.
        try forget()
        try ask()
        try announce()
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        try check(
            try store.load().peerTrusts.isEmpty &&
                announcements.get() == [asks, ends],
            "the withdrawal did not end the announcement once")

        // And the ending no verb of this server's runs: an approval
        // answers the same request through the store itself, and the
        // expiry sweeps an unanswered one the same way.
        // The epoch has stopped waiting, so the maintenance pass is what
        // notices, and it notices once however often it runs.
        try forget()
        try ask()
        try announce()
        _ = try store.approvePeerTrust(id: trustID)
        service.withdrawUnpolledTrustRequests(at: Date())
        service.withdrawUnpolledTrustRequests(at: Date())
        try check(
            announcements.get() == [asks, ends],
            "the pass did not end the announcement of an epoch that stopped waiting, or ended it twice")

        // A request nothing announced ends nothing: an announcement that
        // was never made is not one a banner is standing on.
        try forget()
        try ask()
        _ = try service.approvePendingTrust(trustID: trustID)
        service.withdrawUnpolledTrustRequests(at: Date())
        try check(
            announcements.get().isEmpty,
            "a request nobody was asked about reported an ending")
    }

    /// Don't Trust and the withdrawal of a request nobody is asking for
    /// any more: both remove the epoch and its transaction together, both
    /// are no-ops once it is gone, and both wait for whatever else this
    /// epoch is doing. A request answered by the person is never
    /// withdrawn behind their back.
    private static func testTrustRequestIsDeclinedWithdrawnAndSerialized()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-trust-request-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        func request(
            at createdAt: Date, proved: Bool = true
        ) throws -> TLPeerTrustTransaction {
            try trustTransaction(
                createdAt: createdAt,
                localReceipt: proved ? responderReceipt : nil)
        }
        func ask(at createdAt: Date, proved: Bool = true) throws {
            _ = try store.preparePeerTrustTransaction(
                try request(at: createdAt, proved: proved),
                routeHint: TLPeerRouteHint(
                    host: "10.0.20.2",
                    controlPort: RotorFSPeerControlConstants.controlPort,
                    directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                    authenticatedAt: createdAt),
                at: createdAt, approval: .awaitingLocalApproval,
                beforeCommit: {})
        }
        func isAsking() throws -> Bool {
            try store.load().peerTrusts.contains {
                $0.id == trustID && $0.approval == .awaitingLocalApproval
            }
        }
        // Counts each time an answer finds this epoch's operation taken
        // and waits for it.
        let operationWaits = RotorFSPeerControlCounter()
        let operations = RotorFSPeerTrustOperationCoordinator(
            onWait: { operationWaits.increment() })
        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
            operationCoordinator: operations)

        try ask(at: Date())
        try check(
            try service.declinePendingTrust(trustID: trustID) &&
                store.load().peerTrusts.isEmpty &&
                store.load().peerTrustTransactions.isEmpty,
            "Decline did not remove the request and its epoch")
        try check(
            try !service.declinePendingTrust(trustID: trustID),
            "declining a request that is already gone was not a no-op")
        // Trust is as forgiving. A request that expired or was withdrawn
        // under the sheet is a question nobody is asking any more, which
        // is not a failure of the press that answered it.
        try check(
            try service.approvePendingTrust(trustID: trustID) == nil,
            "approving a request that is already gone was not a no-op")

        // The withdrawal clock starts when the pass first sees a request,
        // and every status poll restarts it. Only a request nobody has
        // asked after for the interval is withdrawn.
        let firstSeen = Date().addingTimeInterval(-100)
        try ask(at: Date())
        service.withdrawUnpolledTrustRequests(at: firstSeen)
        try check(try isAsking(), "the pass withdrew a request it had just seen")
        service.withdrawUnpolledTrustRequests(
            at: firstSeen.addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval - 1))
        try check(
            try isAsking(),
            "the pass withdrew a request inside the withdrawal interval")
        guard case .statusResponse(let polled) = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext()).message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the requester could not ask after its request")
        }
        try check(
            polled.awaitingApproval && polled.phase == .prepared,
            "status did not report the unanswered request")
        service.withdrawUnpolledTrustRequests(
            at: firstSeen.addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        try check(
            try isAsking(),
            "a poll did not restart the withdrawal clock")
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        try check(
            try store.load().peerTrusts.isEmpty &&
                store.load().peerTrustTransactions.isEmpty,
            "a request nobody asks after was not withdrawn")

        // A request whose proof has not landed yet has no clock at all.
        // Between the prepare and this responder's own receipt the
        // requester is running the RDMA proof and sends no control
        // request, however long the link takes, so silence there is not
        // an abandoned request; the transaction's five-minute expiry is
        // what covers a requester that never comes back.
        let provingAt = Date()
        try ask(at: provingAt, proved: false)
        service.withdrawUnpolledTrustRequests(at: Date())
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(3_600))
        try check(
            try isAsking(),
            "a request still being proved was withdrawn under the proof")
        // The receipt is what starts the clock, and the same request is
        // then withdrawn on the ordinary interval.
        _ = try store.upsertPeerTrustTransaction(
            try request(at: provingAt), beforeCommit: {})
        service.withdrawUnpolledTrustRequests(at: Date())
        try check(
            try isAsking(),
            "the pass withdrew a request whose receipt it had just seen")
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(
                RotorFSPeerControlStoreService
                    .unpolledRequestWithdrawalInterval + 1))
        try check(
            try store.load().peerTrusts.isEmpty &&
                store.load().peerTrustTransactions.isEmpty,
            "a proved request nobody asks after was not withdrawn")

        // An answered request is nobody's to withdraw: the epoch waits
        // for its requester to commit, however long that takes.
        let answeredAt = Date()
        try ask(at: answeredAt)
        _ = try service.approvePendingTrust(trustID: trustID)
        service.withdrawUnpolledTrustRequests(at: Date())
        service.withdrawUnpolledTrustRequests(
            at: Date().addingTimeInterval(3_600))
        try check(
            try store.peerTrust(id: trustID).state == .prepared,
            "the pass withdrew a request the person had answered")
        // Nor is it Don't Trust's. The refusal is one store mutation that
        // reads the mark and removes the rows, and TLProductCoreTests'
        // checkPeerTrustDeclineIsOneMutation covers what it leaves of an
        // answered or committed epoch.

        // A prepare whose proof helper never starts takes its own rows
        // back. The store write that precedes it creates the epoch
        // already marked, because the commit gate reads the mark there,
        // but the requester is answered with the failure rather than a
        // transaction: no proof runs, no receipt can land, and a request
        // whose receipt never lands is exactly the one the withdrawal
        // timer does not count. So neither responder leaves one for the
        // five minutes — the one that holds epochs for a person makes the
        // refusal that person would have made, and the one that does not
        // takes the same rows through the abort.
        for policy in [
            RotorFSPeerTrustApprovalPolicy.interactive, .autoApprove,
        ] {
            let unprovedRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "rotorfs-proof-start-\(policy.rawValue)-\(UUID().uuidString)",
                    isDirectory: true)
            defer { try? FileManager.default.removeItem(at: unprovedRoot) }
            let unprovedStore = TLProductStore(
                configurationURL: unprovedRoot.appendingPathComponent(
                    "config.json"))
            let unprovedService = try proofService(
                store: unprovedStore,
                coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                    store: unprovedStore,
                    system: RotorFSPeerProofFixtureSystem(
                        sessions: []).system),
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in }, revoke: { _ in }),
                approvalPolicy: policy)
            let unprovedAt = Date()
            guard case .failure(.prepare, _) =
                    unprovedService.handler.response(
                        to: RotorFSPeerControlEnvelope(
                            requestID: requestID,
                            message: .prepareRequest(prepareRequest(
                                createdAt: unprovedAt,
                                expiresAt: unprovedAt.addingTimeInterval(
                                    300)))),
                        context: proofContext()).message else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "a prepare whose proof could not start answered with a transaction")
            }
            try check(
                try unprovedStore.load().peerTrusts.isEmpty &&
                    unprovedStore.load().peerTrustTransactions.isEmpty,
                "a prepare whose proof could not start left a \(policy.rawValue) request behind")
        }

        // A prepare that fails after a retry has taken the same request
        // over takes nothing back. A requester whose prepare response was
        // lost asks again with the reference it kept: the retry re-enters
        // the prepare, keeps the epoch it finds there, and starts its own
        // proof helper — or carries the request as far as a durable
        // receipt — while the first invocation is still waiting for a
        // helper it will never get. The rows the failure then finds are
        // the retry's request and the proof entry under them is the
        // retry's helper, so the rows stay and the helper is left alone;
        // taken back, the request the person here is about to be asked
        // would vanish under a retry still answering its requester.
        for retryProves in [true, false] {
            let retriedRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "rotorfs-proof-retry-\(retryProves)-\(UUID().uuidString)",
                    isDirectory: true)
            defer { try? FileManager.default.removeItem(at: retriedRoot) }
            let retriedURL = retriedRoot.appendingPathComponent(
                "config.json")
            let retriedStore = TLProductStore(configurationURL: retriedURL)
            let coordinatorBox = RotorFSPeerControlServerTestBox<
                RotorFSPeerPhysicalProofServerCoordinator?>(nil)
            // The retry's helper: ready, and waiting for a receipt that
            // does not come while the failed invocation cleans up.
            let retrySession = RotorFSPeerProofFixtureSession(
                ready: RotorFSPeerProofHelperReady(
                    port: 43_260, reference: reference, challenge: challenge),
                receipt: .failure(.helperFailure("fixture helper exit")),
                waitsForRelease: true)
            // The lost invocation's helper never reports a usable port,
            // and the retry lands while this one is waiting for it.
            let lostSession = RotorFSPeerProofFixtureSession(
                ready: RotorFSPeerProofHelperReady(
                    port: 0, reference: reference, challenge: challenge),
                receipt: .failure(.helperFailure("fixture helper exit")),
                beforeReady: {
                    // The retry's own view of the same durable rows.
                    let retryStore = TLProductStore(
                        configurationURL: retriedURL)
                    guard let asked = try? retryStore.load()
                        .peerTrustTransactions.first else { return }
                    if retryProves {
                        var proved = asked
                        proved.localPreparationReceipt = responderReceipt
                        _ = try? retryStore.upsertPeerTrustTransaction(
                            proved, beforeCommit: {})
                    } else {
                        _ = try? coordinatorBox.get()?.prepare(
                            transaction: asked, bindAddress: "10.0.20.1")
                    }
                })
            let retriedCoordinator =
                RotorFSPeerPhysicalProofServerCoordinator(
                    store: retriedStore,
                    system: RotorFSPeerProofFixtureSystem(
                        sessions: [lostSession, retrySession]).system)
            coordinatorBox.withLock { $0 = retriedCoordinator }
            let retriedService = try proofService(
                store: retriedStore, coordinator: retriedCoordinator,
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in }, revoke: { _ in }))
            let retriedAt = Date()
            guard case .failure(.prepare, _) =
                    retriedService.handler.response(
                        to: RotorFSPeerControlEnvelope(
                            requestID: requestID,
                            message: .prepareRequest(prepareRequest(
                                createdAt: retriedAt,
                                expiresAt: retriedAt.addingTimeInterval(
                                    300)))),
                        context: proofContext()).message else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "the lost prepare answered with a transaction after its own proof failed")
            }
            let kept = try retriedStore.load()
            try check(
                kept.peerTrusts.only?.id == trustID &&
                    kept.peerTrusts.only?.approval ==
                        .awaitingLocalApproval &&
                    kept.peerTrustTransactions.only?.transactionID ==
                        requestID &&
                    kept.peerTrustTransactions.only?
                        .localPreparationReceipt ==
                        (retryProves ? responderReceipt : nil) &&
                    !retrySession.cancelled &&
                    retriedCoordinator.holdsProof(
                        transactionID: requestID) == !retryProves,
                "the lost prepare took back the retry's request or cancelled its helper")
            retriedCoordinator.cancel(reference)
            retrySession.releaseReceipt()
        }

        // A responder with no person to ask answers by its policy: an
        // auto-approving responder never holds the epoch, and an
        // auto-declining one answers the requester's first poll.
        for policy in [
            RotorFSPeerTrustApprovalPolicy.autoApprove, .autoDecline,
        ] {
            let policyRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "rotorfs-approval-policy-\(policy.rawValue)-\(UUID().uuidString)",
                    isDirectory: true)
            defer { try? FileManager.default.removeItem(at: policyRoot) }
            let policyStore = TLProductStore(
                configurationURL: policyRoot.appendingPathComponent(
                    "config.json"))
            let policySession = RotorFSPeerProofFixtureSession(
                ready: RotorFSPeerProofHelperReady(
                    port: 43_240, reference: reference, challenge: challenge),
                receipt: .success(RotorFSPeerProofHelperReceipt(
                    peerFingerprint: peerFingerprint, reference: reference,
                    challenge: challenge, receiptID: responderReceipt)))
            let policyHelper = RotorFSPeerProofFixtureSystem(
                sessions: [policySession])
            let policyCoordinator = RotorFSPeerPhysicalProofServerCoordinator(
                store: policyStore, system: policyHelper.system)
            let policyService = try proofService(
                store: policyStore,
                coordinator: policyCoordinator,
                lifecycle: RotorFSPeerControlRuntimeLifecycle(
                    activate: { _ in }, revoke: { _ in }),
                approvalPolicy: policy)
            let createdAt = Date()
            let expiresAt = createdAt.addingTimeInterval(300)
            guard case .prepareResponse = policyService.handler.response(
                to: RotorFSPeerControlEnvelope(
                    requestID: requestID,
                    message: .prepareRequest(prepareRequest(
                        createdAt: createdAt, expiresAt: expiresAt))),
                context: proofContext()).message else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "the \(policy.rawValue) responder did not prepare")
            }
            let held = try policyStore.peerTrust(id: trustID).approval
            // The proof worker saves the receipt on its own queue. The
            // requester polls once its proof has landed, and a save after
            // the loop removes this root would make the root again.
            try policyCoordinator.synchronize(reference, expiresAt: expiresAt)
            let polled = policyService.handler.response(
                to: RotorFSPeerControlEnvelope(
                    message: .statusRequest(reference)),
                context: proofContext())
            switch policy {
            case .autoApprove:
                guard case .statusResponse(let open) = polled.message else {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "an auto-approving responder lost its transaction")
                }
                try check(
                    held == nil && !open.awaitingApproval,
                    "an auto-approving responder held its epoch")
            default:
                guard case .failure(.status, let gone) = polled.message else {
                    throw RotorFSPeerControlServerTestFailure(
                        description: "an auto-declining responder kept its transaction")
                }
                try check(
                    held == .awaitingLocalApproval &&
                        gone.code ==
                            RotorFSPeerControlFailureCode.transactionNotFound &&
                        policyStore.load().peerTrusts.isEmpty,
                    "an auto-declining responder did not answer the first poll")
            }
        }

        // Both answers wait for whatever else this epoch is doing, the
        // way resolve does: each one is seen waiting on the epoch's
        // operation before that operation ends, and answers only after.
        for answer in ["approve", "decline"] {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let held = DispatchSemaphore(value: 0)
            // The held operation ends only when the test releases it;
            // every way out of this pass releases it.
            defer { release.signal() }
            DispatchQueue.global(qos: .userInitiated).async {
                operations.withOperation(trustID: trustID) {
                    entered.signal()
                    release.wait()
                }
                held.signal()
            }
            guard entered.wait(timeout: .now() + hangGuard) == .success else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "the epoch operation did not start")
            }
            let waitsBefore = operationWaits.value
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                if answer == "approve" {
                    _ = try? service.approvePendingTrust(trustID: trustID)
                } else {
                    _ = try? service.declinePendingTrust(trustID: trustID)
                }
                answered.signal()
            }
            guard operationWaits.wait(untilAtLeast: waitsBefore + 1) else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "\(answer) did not wait for the epoch's other operation")
            }
            try check(
                answered.wait(timeout: .now()) == .timedOut,
                "\(answer) answered while the epoch's other operation held it")
            release.signal()
            try check(
                answered.wait(timeout: .now() + hangGuard) == .success &&
                    held.wait(timeout: .now() + hangGuard) == .success,
                "\(answer) did not run once the epoch was free")
        }
    }

    private static func testExpiredIncompleteStatusRequiresExactBinding()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-expired-status-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let createdAt = Date().addingTimeInterval(-601)
        let transaction = try trustTransaction(
            createdAt: createdAt, localReceipt: responderReceipt)
        let route = TLPeerRouteHint(
            host: "10.0.20.2",
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
            authenticatedAt: createdAt)
        _ = try store.preparePeerTrustTransaction(
            transaction, routeHint: route, at: createdAt,
            beforeCommit: {})
        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let status = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let expired) = status.message,
              expired.transactionID == requestID,
              expired.trustID == trustID,
              expired.phase == .expired,
              expired.responderPreparationReceipt == responderReceipt,
              expired.requesterPreparationReceipt == nil,
              expired.requesterActivationCommitment == nil,
              expired.responderActivationCommitment == nil else {
            throw RotorFSPeerControlServerTestFailure(
                description: "expired status lost the exact incomplete transcript")
        }

        let absentReference = RotorFSPeerControlTransactionReference(
            transactionID: rotorFSTestUUID(4_001),
            trustID: rotorFSTestUUID(4_002))
        let absent = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(absentReference)),
            context: proofContext())
        guard case .failure(.status, let absentFailure) = absent.message,
              absentFailure.code == "transaction_not_found" else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an absent exact status lacked its machine-readable code")
        }
        let wrongTransaction = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(
                    RotorFSPeerControlTransactionReference(
                        transactionID: rotorFSTestUUID(4_003),
                        trustID: trustID))),
            context: proofContext())
        let wrongEpoch = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(
                    RotorFSPeerControlTransactionReference(
                        transactionID: requestID,
                        trustID: rotorFSTestUUID(4_004)))),
            context: proofContext())
        let wrongIdentity = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: RotorFSPeerAuthenticatedContext(
                fingerprint: String(repeating: "e", count: 64),
                interfaceName: "bridge0",
                localEndpoint: "10.0.20.1:19819",
                remoteEndpoint: "10.0.20.2:50000"))
        for response in [wrongTransaction, wrongEpoch, wrongIdentity] {
            guard case .failure(.status, let failure) = response.message,
                  failure.code == "request_rejected" else {
                throw RotorFSPeerControlServerTestFailure(
                    description: "wrong identity or epoch looked like an absent transaction")
            }
        }

        let routeResolutionAttempts = RotorFSPeerControlServerTestBox(0)
        let changedRoute = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
            transactionBinding: { _, _ in
                routeResolutionAttempts.withLock { $0 += 1 }
                return RotorFSPeerProofResponderBinding(
                    localAddress: "10.0.20.1",
                    peerAddress: "10.0.20.2",
                    peerLinkLayerAddress: "36:a0:02:0c:0d:41",
                    bridgeMember: "en8", rdmaDevice: "rdma_en8")
            })
        let changedStatus = changedRoute.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .statusRequest(reference)),
            context: proofContext())
        guard case .failure(.status, _) = changedStatus.message,
              routeResolutionAttempts.get() == 1 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an incomplete transcript ignored the changed live route")
        }
        let commit = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .commitRequest(
                RotorFSPeerControlCommitRequest(
                    reference: reference,
                    physicalProofReceipt: RotorFSPeerPhysicalProofReceipt(
                        transactionID: requestID, trustID: trustID,
                        peerCertificateFingerprint: fingerprint,
                        receiptID: requesterReceipt),
                    requesterActivationCommitment: requesterCommitment))),
            context: proofContext())
        let resolve = service.handler.response(
            to: RotorFSPeerControlEnvelope(
                message: .resolveRequest(reference)),
            context: proofContext())
        guard case .failure(.commit, _) = commit.message,
              case .failure(.resolve, _) = resolve.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "expired incomplete status could commit or resolve")
        }
    }

    private static func testProofFailureReplayExpiryAndRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-proof-failure-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let createdAt = Date()
        let expiresAt = createdAt.addingTimeInterval(300)
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let mismatchSession = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_211, reference: reference, challenge: challenge),
            receipt: .success(RotorFSPeerProofHelperReceipt(
                peerFingerprint: String(repeating: "d", count: 64),
                reference: reference, challenge: challenge,
                receiptID: responderReceipt)))
        let helper = RotorFSPeerProofFixtureSystem(
            sessions: [mismatchSession])
        let mismatchCoordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: helper.system)
        let service = try proofService(
            store: store,
            coordinator: mismatchCoordinator,
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let request = prepareRequest(
            createdAt: createdAt, expiresAt: expiresAt)
        let prepared = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .prepareRequest(request)),
            context: proofContext())
        guard case .prepareResponse = prepared.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the mismatch fixture did not reach proof readiness")
        }
        // The proof worker rejects the receipt on its own queue, and a
        // status poll does not wait for it. Synchronizing waits for the
        // rejection, or finds the proof already gone, and throws either way.
        try expectFailure("the mismatched responder receipt was accepted") {
            try mismatchCoordinator.synchronize(reference, expiresAt: expiresAt)
        }
        let failedStatus = service.handler.response(
            to: RotorFSPeerControlEnvelope(message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let failedProofState) = failedStatus.message,
              failedProofState.phase == .prepared,
              failedProofState.responderPreparationReceipt == nil,
              try store.load().peerTrustTransactions.only?
                .localPreparationReceipt == nil else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a failed responder proof did not remain exactly prepared")
        }

        let durableTransaction = try store.load().peerTrustTransactions.only!
        let exitSession = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_212, reference: reference, challenge: challenge),
            receipt: .failure(.helperFailure("fixture exit status 1")))
        let exitCoordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store,
            system: RotorFSPeerProofFixtureSystem(
                sessions: [exitSession]).system)
        _ = try exitCoordinator.prepare(
            transaction: durableTransaction,
            bindAddress: "10.0.20.1")
        try expectFailure("a failed one-shot server helper was accepted") {
            try exitCoordinator.synchronize(
                reference, expiresAt: durableTransaction.expiresAt)
        }

        let restarted = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }))
        let uncertain = restarted.handler.response(
            to: RotorFSPeerControlEnvelope(message: .statusRequest(reference)),
            context: proofContext())
        guard case .statusResponse(let restartedState) = uncertain.message,
              restartedState.phase == .prepared,
              restartedState.responderPreparationReceipt == nil else {
            throw RotorFSPeerControlServerTestFailure(
                description: "restart recovery did not expose the exact prepared transcript")
        }

        let changed = RotorFSPeerControlPrepareRequest(
            transactionID: request.transactionID,
            proposedTrustID: request.proposedTrustID,
            requesterName: request.requesterName,
            requesterFingerprint: request.requesterFingerprint,
            responderName: request.responderName,
            responderFingerprint: request.responderFingerprint,
            requesterBridgeMemberLinkLayerAddresses: [
                "36:a0:02:0c:0d:41",
            ],
            physicalAddress: request.physicalAddress,
            physicalProofChallenge: request.physicalProofChallenge,
            createdAt: request.createdAt, expiresAt: request.expiresAt)
        let changedResponse = restarted.handler.response(
            to: RotorFSPeerControlEnvelope(message: .prepareRequest(changed)),
            context: proofContext())
        guard case .failure(.prepare, _) = changedResponse.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a changed physical retry was accepted")
        }

        let expired = prepareRequest(
            transactionID: UUID(), trustID: UUID(),
            createdAt: Date().addingTimeInterval(-301),
            expiresAt: Date().addingTimeInterval(-1))
        let expiredResponse = restarted.handler.response(
            to: RotorFSPeerControlEnvelope(message: .prepareRequest(expired)),
            context: proofContext())
        guard case .failure(.prepare, _) = expiredResponse.message else {
            throw RotorFSPeerControlServerTestFailure(
                description: "an expired trust epoch started a proof helper")
        }
        let futureCreatedAt = Date().addingTimeInterval(3_600)
        let future = prepareRequest(
            transactionID: UUID(), trustID: UUID(),
            createdAt: futureCreatedAt,
            expiresAt: futureCreatedAt.addingTimeInterval(
                RotorFSPeerControlConstants.maximumTransactionLifetime))
        let futureResponse = restarted.handler.response(
            to: RotorFSPeerControlEnvelope(message: .prepareRequest(future)),
            context: proofContext())
        guard case .failure(.prepare, _) = futureResponse.message,
              try store.load().peerTrustTransactions.count == 1 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "a far-future trust deadline entered durable state")
        }
    }

    private static func testProofReceiptCancellationWhileConfigurationLocked()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-proof-cancelled-save-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configurationURL = root.appendingPathComponent("config.json")
        // Told when a save finds the configuration lock held by the
        // helper process and waits for it. Only the proof worker saves
        // while the helper holds the lock.
        let saveWaits = DispatchSemaphore(value: 0)
        let store = TLProductStore(
            configurationURL: configurationURL,
            lockContended: { saveWaits.signal() })
        let createdAt = Date()
        let transaction = try trustTransaction(createdAt: createdAt)
        let expiresAt = transaction.expiresAt
        _ = try store.preparePeerTrustTransaction(
            transaction,
            routeHint: TLPeerRouteHint(
                host: "10.0.20.2",
                controlPort: RotorFSPeerControlConstants.controlPort,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                authenticatedAt: createdAt),
            at: createdAt, beforeCommit: {})
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let receiptReturned = DispatchSemaphore(value: 0)
        let session = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_215, reference: reference, challenge: challenge),
            receipt: .success(RotorFSPeerProofHelperReceipt(
                peerFingerprint: peerFingerprint, reference: reference,
                challenge: challenge, receiptID: responderReceipt)),
            waitsForRelease: true,
            afterReceipt: { receiptReturned.signal() })
        let helper = RotorFSPeerProofFixtureSystem(sessions: [session])
        let coordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: helper.system)
        _ = try coordinator.prepare(
            transaction: transaction, bindAddress: "10.0.20.1")

        let lockURL = root.appendingPathComponent(".config.lock")
        let lockInput = Pipe()
        let lockOutput = Pipe()
        let lockProcess = Process()
        lockProcess.executableURL = URL(
            fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        lockProcess.arguments = [
            "--hold-peer-control-config-lock", lockURL.path,
        ]
        lockProcess.standardInput = lockInput
        lockProcess.standardOutput = lockOutput
        let lockExited = DispatchSemaphore(value: 0)
        lockProcess.terminationHandler = { _ in lockExited.signal() }
        try lockProcess.run()
        defer {
            if lockProcess.isRunning { lockProcess.terminate() }
        }
        let lockReady = RotorFSPeerControlServerTestBox(Data())
        let lockReadyDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let value = lockOutput.fileHandleForReading.readData(ofLength: 1)
            lockReady.withLock { $0 = value }
            lockReadyDone.signal()
        }
        guard lockReadyDone.wait(timeout: .now() + hangGuard) == .success,
              lockReady.get() == Data([0x4c]) else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper did not become ready")
        }
        session.releaseReceipt()
        guard receiptReturned.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the proof helper did not return its receipt")
        }
        // The cancel lands while the worker's save waits on the locked
        // configuration, which is the case this test is for.
        guard saveWaits.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the proof receipt's save did not wait on the locked configuration")
        }
        coordinator.cancel(reference)
        lockInput.fileHandleForWriting.write(Data([0x52]))
        try lockInput.fileHandleForWriting.close()
        guard lockExited.wait(timeout: .now() + hangGuard) == .success,
              lockProcess.terminationStatus == 0 else {
            throw RotorFSPeerControlServerTestFailure(
                description: "the config-lock helper did not exit cleanly")
        }

        try expectFailure("a cancelled proof receipt remained synchronizable") {
            try coordinator.synchronize(
                reference, expiresAt: expiresAt, now: createdAt)
        }
        try check(
            (try store.load().peerTrustTransactions.only?
                .localPreparationReceipt) == nil &&
                session.cancelled && helper.commands.count == 1,
            "cancellation while config was locked persisted proof evidence")
    }

    private static func testProofReceiptStoreFailureRetainsExactReceipt()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-proof-store-failure-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let failReceiptSave = RotorFSPeerControlServerTestBox(false)
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"),
            saveFault: { stage in
                failReceiptSave.get() && stage == .temporaryFileSync
                    ? EIO : nil
            })
        let createdAt = Date()
        let transaction = try trustTransaction(createdAt: createdAt)
        let expiresAt = transaction.expiresAt
        _ = try store.preparePeerTrustTransaction(
            transaction,
            routeHint: TLPeerRouteHint(
                host: "10.0.20.2",
                controlPort: RotorFSPeerControlConstants.controlPort,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                authenticatedAt: createdAt),
            at: createdAt, beforeCommit: {})
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let session = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_213, reference: reference, challenge: challenge),
            receipt: .success(RotorFSPeerProofHelperReceipt(
                peerFingerprint: peerFingerprint, reference: reference,
                challenge: challenge, receiptID: responderReceipt)),
            waitsForRelease: true)
        let helper = RotorFSPeerProofFixtureSystem(sessions: [session])
        let coordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: helper.system)
        _ = try coordinator.prepare(
            transaction: transaction, bindAddress: "10.0.20.1")
        failReceiptSave.withLock { $0 = true }
        session.releaseReceipt()
        try expectFailure("a failed receipt save reported durable success") {
            try coordinator.synchronize(
                reference, expiresAt: expiresAt, now: createdAt)
        }
        try check(
            try store.load().peerTrustTransactions.only?
                .localPreparationReceipt == nil,
            "a failed receipt save changed the prepared transaction")
        failReceiptSave.withLock { $0 = false }
        try coordinator.synchronize(
            reference, expiresAt: expiresAt, now: createdAt)
        try check(
            try store.load().peerTrustTransactions.only?
                .localPreparationReceipt == responderReceipt &&
                helper.commands.count == 1 && session.receiptWaits == 1,
            "receipt retry launched a helper or persisted a different receipt")
    }

    private static func testProofCoordinatorReleasesMapLockBeforeHelperStart()
        throws
    {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rotorfs-proof-lock-order-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TLProductStore(
            configurationURL: root.appendingPathComponent("config.json"))
        let transaction = try trustTransaction(createdAt: Date())
        let reference = RotorFSPeerControlTransactionReference(
            transactionID: requestID, trustID: trustID)
        let unrelated = RotorFSPeerControlTransactionReference(
            transactionID: rotorFSTestUUID(9_001),
            trustID: rotorFSTestUUID(9_002))
        let coordinatorBox = RotorFSPeerControlServerTestBox<
            RotorFSPeerPhysicalProofServerCoordinator?>(nil)
        let session = RotorFSPeerProofFixtureSession(
            ready: RotorFSPeerProofHelperReady(
                port: 43_214, reference: reference, challenge: challenge),
            receipt: .failure(.helperFailure("fixture helper exit")),
            beforeReady: {
                coordinatorBox.get()?.cancel(unrelated)
            })
        let system = RotorFSPeerProofHelperSystem(
            runClient: { _ in
                throw RotorFSPeerPhysicalProofError.providerUnavailable
            },
            startServer: { _ in
                coordinatorBox.get()?.cancel(unrelated)
                return session
            })
        let coordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: system)
        coordinatorBox.withLock { $0 = coordinator }
        let outcome = RotorFSPeerControlServerTestBox<String?>(nil)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try coordinator.prepare(
                    transaction: transaction, bindAddress: "10.0.20.1")
                outcome.withLock { $0 = "success" }
            } catch {
                outcome.withLock { $0 = error.localizedDescription }
            }
            finished.signal()
        }
        // A launch or ready callback that held the map lock would
        // deadlock against its own cancel, so the prepare never finishes;
        // the hang guard is how long the test waits to call that a
        // deadlock.
        guard finished.wait(timeout: .now() + hangGuard) == .success else {
            throw RotorFSPeerControlServerTestFailure(
                description: "proof helper launch or ready callback held the coordinator map lock")
        }
        coordinatorBox.withLock { $0 = nil }
        try check(
            outcome.get() == "success",
            "proof helper lock-order fixture failed before readiness")
    }

    /// The responder's half of the volume fence. Remove Trust
    /// keeps a revoked epoch's connection while its volume is still
    /// mounted, and that leftover endpoint is what makes the new epoch's
    /// RDMA proof fail inside the helper. The Mac that presses
    /// Trust refuses it up front; the answer given here refuses it on the
    /// same terms, leaves the request waiting so the answer after the
    /// eject still settles it, and stays the no-op it was for an epoch
    /// that has already stopped waiting.
    private static func testApprovalRefusesAMountedPreviousVolume() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "rotorfs-approval-fence-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let revokedTrustID = rotorFSTestUUID(9_001)
        let connectionID = rotorFSTestUUID(9_002)
        // The request is live, not historical: its own five-minute expiry
        // is what sweeps an unanswered one, and this test answers it.
        let askedAt = Date()
        let createdAt = askedAt.addingTimeInterval(-600)
        let configurationURL = root.appendingPathComponent("config.json")
        try writeRotorFSTestConfiguration(
            TLProductConfiguration(
                connections: [TLRemoteMountDefinition(
                    id: connectionID, peerTrustID: revokedTrustID,
                    remoteShareID: rotorFSTestUUID(9_003),
                    cachedPeerName: "MacBook", cachedShareName: "media",
                    cachedPort: 19_820, cachedAccess: .readWrite,
                    catalogObservedAt: createdAt)],
                peerTrusts: [TLPeerTrust(
                    id: revokedTrustID,
                    fingerprint: try TLSPKIFingerprint(peerFingerprint),
                    displayName: "MacBook", state: .revoked,
                    createdAt: createdAt, activatedAt: createdAt,
                    revokedAt: createdAt.addingTimeInterval(60))]),
            to: configurationURL)
        let store = TLProductStore(configurationURL: configurationURL)
        // The question itself: the epoch the other Mac prepared here,
        // waiting for the answer this test gives.
        _ = try store.preparePeerTrustTransaction(
            try trustTransaction(
                createdAt: askedAt, localReceipt: responderReceipt),
            routeHint: TLPeerRouteHint(
                host: "10.0.20.2",
                controlPort: RotorFSPeerControlConstants.controlPort,
                directAddress: "10.0.20.2", rdmaDevice: "rdma_en7",
                authenticatedAt: askedAt),
            at: askedAt, approval: .awaitingLocalApproval,
            beforeCommit: {})
        let table = RotorFSPeerControlServerTestBox(
            TLMountTable.records([TLMountRecord(
                source: "rotorfs://connection/\(connectionID.uuidString.lowercased())",
                fileSystemType: "rotorfs", mountPoint: "/Volumes/media")]))
        let service = try proofService(
            store: store,
            coordinator: RotorFSPeerPhysicalProofServerCoordinator(
                store: store,
                system: RotorFSPeerProofFixtureSystem(sessions: []).system),
            lifecycle: RotorFSPeerControlRuntimeLifecycle(
                activate: { _ in }, revoke: { _ in }),
            mounts: { [table] id in
                id == connectionID ? table.get() : .records([])
            })
        func approval() throws -> TLPeerTrustApproval? {
            try store.peerTrust(id: trustID).approval
        }
        var refusal: Error?
        do {
            _ = try service.approvePendingTrust(trustID: trustID)
        } catch {
            refusal = error
        }
        try check(
            (refusal as? RotorFSPeerTrustPreviousVolumeMounted)?
                .volumeName == "media" &&
                refusal?.localizedDescription ==
                "\u{201C}media\u{201D} is still mounted from the previous pairing." &&
                approval() == .awaitingLocalApproval,
            "the answer was given over a mounted previous volume, or the refusal took the question with it")
        // A table RotorFS could not read is never an absence here either:
        // it fails the answer and leaves the request standing.
        table.withLock {
            $0 = .unavailable("Could not inspect mounted folders: fixture")
        }
        var unreadable: Error?
        do {
            _ = try service.approvePendingTrust(trustID: trustID)
        } catch {
            unreadable = error
        }
        try check(
            (unreadable as? TLProductError)?.localizedDescription
                .contains("fixture") == true &&
                approval() == .awaitingLocalApproval,
            "an unreadable mount table let the answer through, or took the question with it")
        // The eject is what settles it, and the answer that follows is the
        // ordinary one.
        table.withLock { $0 = .records([]) }
        try check(
            try service.approvePendingTrust(trustID: trustID)?.id ==
                trustID && approval() == nil,
            "the eject did not give the answer back")
        // The epoch has stopped waiting, so the idempotent second answer
        // is not fenced by a volume that came back meanwhile: nothing here
        // is about to prepare and prove a new epoch.
        table.withLock {
            $0 = .records([TLMountRecord(
                source: "rotorfs://connection/\(connectionID.uuidString.lowercased())",
                fileSystemType: "rotorfs", mountPoint: "/Volumes/media")])
        }
        try check(
            try service.approvePendingTrust(trustID: trustID)?.id == trustID,
            "the answer to a question that had already been answered was refused")
    }

    private static func proofService(
        store: TLProductStore,
        coordinator: RotorFSPeerPhysicalProofServerCoordinator,
        lifecycle: RotorFSPeerControlRuntimeLifecycle,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator(),
        approvalPolicy: RotorFSPeerTrustApprovalPolicy = .interactive,
        mounts: @escaping @Sendable (UUID) -> TLMountTable = { _ in
            .records([])
        },
        transactionBinding: @escaping @Sendable (
            RotorFSPeerAuthenticatedContext, TLPeerTrustTransaction
        ) throws -> RotorFSPeerProofResponderBinding = { context, transaction in
            try check(
                context.interfaceName == "bridge0" &&
                    context.localEndpoint == "10.0.20.1:19819" &&
                    context.remoteEndpoint == "10.0.20.2:50000" &&
                    transaction.physicalAddress == "10.0.20.2" &&
                    transaction.peerLinkLayerAddress ==
                        "36:a0:02:0c:0d:40",
                "transaction recovery did not retain the exact TLS binding")
            return RotorFSPeerProofResponderBinding(
                localAddress: "10.0.20.1",
                peerAddress: "10.0.20.2",
                peerLinkLayerAddress: "36:a0:02:0c:0d:40",
                bridgeMember: "en7", rdmaDevice: "rdma_en7")
        }
    ) throws -> RotorFSPeerControlStoreService {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: "Studio", hostName: "peer-a.local",
            identityFingerprint: fingerprint)
        return RotorFSPeerControlStoreService(
            store: store, metadata: metadata,
            shareAvailability: { [:] },
            proofCoordinator: coordinator,
            bindingResolver: RotorFSPeerProofResponderBindingResolver(
                resolve: { context, request in
                    try check(
                        context.interfaceName == "bridge0" &&
                            context.localEndpoint == "10.0.20.1:19819" &&
                            context.remoteEndpoint == "10.0.20.2:50000" &&
                            request.physicalAddress == "10.0.20.1",
                        "the binding resolver did not receive exact TLS endpoints")
                    let changed =
                        request.requesterBridgeMemberLinkLayerAddresses !=
                        ["36:a0:02:0c:0d:40"]
                    return RotorFSPeerProofResponderBinding(
                        localAddress: "10.0.20.1",
                        peerAddress: "10.0.20.2",
                        peerLinkLayerAddress: changed
                            ? "36:a0:02:0c:0d:41"
                            : "36:a0:02:0c:0d:40",
                        bridgeMember: changed ? "en8" : "en7",
                        rdmaDevice: changed ? "rdma_en8" : "rdma_en7")
                },
                resolveTransaction: transactionBinding),
            runtimeLifecycle: lifecycle,
            operationCoordinator: operationCoordinator,
            approvalPolicy: approvalPolicy,
            mounts: mounts)
    }

    private static func prepareRequest(
        transactionID: UUID = requestID, trustID: UUID = trustID,
        createdAt: Date, expiresAt: Date
    ) -> RotorFSPeerControlPrepareRequest {
        RotorFSPeerControlPrepareRequest(
            transactionID: transactionID, proposedTrustID: trustID,
            requesterName: "MacBook",
            requesterFingerprint: peerFingerprint,
            responderName: "Studio", responderFingerprint: fingerprint,
            requesterBridgeMemberLinkLayerAddresses: [
                "36:a0:02:0c:0d:40",
            ],
            physicalAddress: "10.0.20.1",
            physicalProofChallenge: challenge,
            createdAt: createdAt, expiresAt: expiresAt)
    }

    private static func proofContext() -> RotorFSPeerAuthenticatedContext {
        RotorFSPeerAuthenticatedContext(
            fingerprint: peerFingerprint, interfaceName: "bridge0",
            localEndpoint: "10.0.20.1:19819",
            remoteEndpoint: "10.0.20.2:50000")
    }

    private static func handler(
        peer: RotorFSTrustedPeer? = nil,
        catalog catalogHandler: @escaping @Sendable (
            RotorFSPeerAuthenticatedContext
        ) throws -> RotorFSPeerControlCatalog = { _ in catalog() }
    ) -> RotorFSPeerControlServiceHandler {
        RotorFSPeerControlServiceHandler(handlers:
            RotorFSPeerControlServiceHandlers(
                peerTrust: { id, candidateFingerprint in
                    guard let peer,
                          peer.fingerprint == candidateFingerprint,
                          id == nil || id == peer.id else { return nil }
                    return peer
                },
                describe: { _ in description() },
                catalog: catalogHandler,
                prepare: { _, _, _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                },
                commit: { _, _, _ in
                    throw RotorFSPeerPhysicalProofError.providerUnavailable
                },
                status: { _, _ in transaction() },
                resolve: { _, _ in RotorFSPeerControlResolution(
                    transaction: transaction(), peer: peer) },
                revoke: { _, _ in transaction(phase: .revoked) },
                revokeAck: { _, _ in transaction(phase: .revoked) }))
    }

    private static func accessPolicy(
        peer: RotorFSTrustedPeer?
    ) -> RotorFSPeerControlServerAccessPolicy {
        RotorFSPeerControlServerAccessPolicy(peerTrust: {
            id, candidateFingerprint in
            guard let peer, peer.fingerprint == candidateFingerprint,
                  id == nil || id == peer.id else { return nil }
            return peer
        }, admitsPeersOffCable: { peer != nil })
    }

    private static func activePeer() -> RotorFSTrustedPeer {
        RotorFSTrustedPeer(
            id: trustID, displayName: "MacBook", fingerprint: fingerprint,
            state: .active, createdAt: now, activatedAt: now,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: [])
    }

    private static func description() -> RotorFSPeerControlDescription {
        RotorFSPeerControlDescription(
            discoveryID: requestID, displayName: "Studio",
            hostName: "peer-a.local", identityFingerprint: fingerprint,
            controlPort: 19_819,
            protocolVersion: RotorFSPeerControlConstants.version)
    }

    private static func catalog() -> RotorFSPeerControlCatalog {
        RotorFSPeerControlCatalog(
            revision: 1, observedAt: now,
            shares: [RotorFSRemoteShare(
                id: shareID, name: "Files", port: 19_820,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil)])
    }

    private static func transaction(
        phase: RotorFSPeerControlTransactionPhase = .resolved
    ) -> RotorFSPeerControlTransactionState {
        RotorFSPeerControlTransactionState(
            transactionID: requestID, trustID: trustID, phase: phase,
            requesterPreparationReceipt: nil,
            responderPreparationReceipt: nil,
            requesterActivationCommitment: nil,
            responderActivationCommitment: nil,
            updatedAt: now, expiresAt: nil, detail: nil)
    }

    private static func context(
        interfaceName: String
    ) -> RotorFSPeerAuthenticatedContext {
        RotorFSPeerAuthenticatedContext(
            fingerprint: fingerprint, interfaceName: interfaceName,
            localEndpoint: "10.0.20.1:19819",
            remoteEndpoint: "10.0.20.2:50000")
    }

    private static func framed(_ payload: Data) -> Data {
        let length = UInt32(payload.count)
        var result = Data([
            UInt8(truncatingIfNeeded: length >> 24),
            UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8),
            UInt8(truncatingIfNeeded: length),
        ])
        result.append(payload)
        return result
    }

    private static func expectFailure(
        _ description: String, _ operation: () throws -> Void
    ) throws {
        do {
            try operation()
        } catch {
            return
        }
        throw RotorFSPeerControlServerTestFailure(
            description: description)
    }

    private static func check(
        _ condition: @autoclosure () throws -> Bool,
        _ description: String
    ) throws {
        guard try condition() else {
            throw RotorFSPeerControlServerTestFailure(
                description: description)
        }
    }
}
