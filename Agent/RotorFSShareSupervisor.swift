import Darwin
import Foundation
import OSLog
import RotorFSCore

private func rotorFSRuntimeTransportIsValid(_ value: String) -> Bool {
    if value == "rdma" || value == "authenticated_tcp" { return true }
    return false
}

enum RotorFSServiceSupervisorError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail): return detail
        }
    }
}

typealias RotorFSConnectionStopCompletion =
    @Sendable (RotorFSServiceReply) -> Void
typealias RotorFSConnectionInterruptionPublisher = @Sendable (
    RotorFSConnectionInterruption, RotorFSWireAccess,
    RotorFSConnectionInterruptionTrust, RotorFSConnectionInterruptionSubject
) -> Void

/// Every volume one restart found, published together.
typealias RotorFSConnectionRestartPublisher =
    @Sendable ([RotorFSConnectionRestartAdoption]) -> Void

/// Something that reports a change to this Mac's network interfaces until
/// it is cancelled: a link coming up, an address arriving.
protocol RotorFSInterfaceChangeWatching: AnyObject {
    func cancel()
}

/// Starts a watcher that calls its argument on every change, or returns
/// nil where none can be started.
typealias RotorFSInterfaceChangeWatcherFactory =
    @Sendable (@escaping @Sendable () -> Void)
        -> (any RotorFSInterfaceChangeWatching)?

#if !ROTORFS_SERVICE_TESTING
extension RotorFSPeerControlInterfaceChanges: RotorFSInterfaceChangeWatching {}
#endif

/// When the Agent starts the attempts of one interruption's automatic
/// reconnect. Each wait runs from the end of the session before it: the
/// interrupted session for the first, the failed attempt for the rest.
/// The last wait repeats until `windowSeconds` after the ladder began;
/// past that only an interface change starts an attempt, and it starts
/// the ladder again.
struct RotorFSAutomaticReconnectSchedule: Sendable {
    let delays: [TimeInterval]
    let windowSeconds: TimeInterval
    /// The wait after an interface change, for the link to settle.
    let settleSeconds: TimeInterval
    /// The longest an interruption's banner waits for the first attempt.
    let notificationHoldSeconds: TimeInterval
    /// An interruption this soon after an automatic reconnect brought the
    /// same volume back is a link that keeps dropping: its banner is not
    /// held. Its attempts come as any ladder's do.
    let flapWindowSeconds: TimeInterval

    static let standard = Self(
        delays: [2, 10, 30, 60, 120, 300], windowSeconds: 3_600,
        settleSeconds: 1, notificationHoldSeconds: 60,
        flapWindowSeconds: 600)

    /// The wait before attempt `attempt`, counted from zero, on a ladder
    /// that began `elapsedNanoseconds` ago; nil once the window has
    /// closed.
    func delay(
        beforeAttempt attempt: Int, elapsedNanoseconds: UInt64
    ) -> TimeInterval? {
        guard let last = delays.last,
              Double(elapsedNanoseconds) / 1e9 < windowSeconds
        else { return nil }
        return attempt < delays.count ? delays[attempt] : last
    }
}

/// When the Agent looks for a faster route to the folders it runs, each
/// delay counted from the last interface change: a change before a look
/// comes due starts the count again, so a link that keeps flapping is
/// never looked at mid-flap. The later looks are for a link that came up
/// before its Mac could be found over it: a cable's peer appears in the
/// scan a few seconds after the link itself does.
struct RotorFSAutomaticFasterLinkSchedule: Sendable {
    let lookDelays: [TimeInterval]

    static let standard = Self(lookDelays: [5, 15, 45])
}

private final class RotorFSLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? {
        lock.withLock { stored }
    }

    func set(_ value: Value) {
        lock.withLock { stored = value }
    }
}

private struct RotorFSConnectionRuntimeEvent: Decodable {
    let event: String
    let connectionID: UUID
    let peerTrustID: UUID
    let remoteShareID: UUID
    let cachedPeerName: String
    let cachedShareName: String
    let mountPath: String
    let cachedAccess: RotorFSWireAccess
    let runtimeAccess: RotorFSWireAccess?
    let mounted: Bool
    let trustState: String
    let runtimeTransport: String?
    let routeClass: String?
    let telemetryPath: String?
    let sessionDirectory: String?
    let shardingPolicy: RotorFSConnectionShardingPolicy?
    let readLanes: Int?
    let queuePairsUnavailable: Bool?
    let stopReason: RotorFSConnectionStopReason?
    let interruption: RotorFSConnectionInterruption?
}

/// One exact mount-table reading, three answers. `unavailable` is an
/// inspection RotorFS could not perform; it is never an absence, and the
/// difference is load-bearing because absence alone clears a fence.
enum RotorFSExactMountInspection: Equatable, Sendable {
    /// The first mount point, and the broker session directory every
    /// exact mount's URL names, which an Agent that adopts the volume has
    /// to clean up after.
    case present(String, brokerDirectories: [String] = [])
    case absent
    case unavailable(String)
}

/// The supervisor's mount-table reads go through the product's one reader.
/// RotorFS never unmounts: the sandbox refuses every mechanism, and a volume
/// left mounted waits for the user's eject in Finder.
private enum RotorFSExactMountTable {
    static func inspect(connectionID: UUID) -> RotorFSExactMountInspection {
        switch TLMountSafety.findExactMounts(connectionID: connectionID) {
        case .unavailable(let detail):
            return .unavailable(detail)
        case .records(let records):
            guard let first = records.first else { return .absent }
            return .present(
                first.mountPoint,
                brokerDirectories: records.compactMap(\.brokerSessionDirectoryName))
        }
    }
}

struct RotorFSShareRuntimeEvent: Decodable {
    let event: String
    let shareID: UUID?
    let trustID: UUID?
    let clientFingerprint: String?
    let access: RotorFSWireAccess?
    let runtimeTransport: String?
    var linkClass: RotorFSLinkClass? = nil
    let telemetryObservedAtNanoseconds: UInt64?
    let telemetrySessionID: UUID?
    let telemetryReadBytes: UInt64?
    let telemetryWrittenBytes: UInt64?
    let requestID: UUID?
    let command: UInt32?
    let success: Bool?
    let code: String?
    let message: String?
}

struct RotorFSObservedDocument: Equatable {
    let data: Data
    let observedAtNanoseconds: UInt64
    let performanceCounter: RotorFSPerformanceCounterReader.Counter?

    init(
        data: Data, observedAtNanoseconds: UInt64,
        performanceCounter: RotorFSPerformanceCounterReader.Counter? = nil
    ) {
        self.data = data
        self.observedAtNanoseconds = observedAtNanoseconds
        self.performanceCounter = performanceCounter
    }
}

/// The bounded writes the supervisor queue may issue on a runtime channel.
private enum RotorFSNonblockingChannelWrite {
    /// Ensures a descriptor is nonblocking. The flag is only ever set,
    /// never restored, so concurrent callers on the same descriptor
    /// cannot race a restore and strand it in blocking mode.
    @discardableResult
    static func ensureNonblocking(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0 else { return false }
        if flags & O_NONBLOCK != 0 { return true }
        return fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0
    }

    /// One nonblocking write of a small record. EAGAIN, a partial
    /// write, or any error is a failure; the caller fails closed.
    static func writeSingleNonblocking(
        _ data: Data, to descriptor: Int32, failure: String
    ) throws {
        guard Self.ensureNonblocking(descriptor) else {
            throw RotorFSServiceSupervisorError.unavailable(failure)
        }
        let written = data.withUnsafeBytes { bytes -> Int in
            while true {
                let count = Darwin.write(
                    descriptor, bytes.baseAddress!, bytes.count)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        guard written == data.count else {
            throw RotorFSServiceSupervisorError.unavailable(failure)
        }
    }
}

/// The supervisor as the trust workflow's runtime side. The workflow runs
/// on the trust-verb queue and each call here takes the supervisor queue
/// itself.
struct RotorFSSupervisorPeerTrustControl: RotorFSPeerTrustControlling,
    @unchecked Sendable
{
    let supervisor: RotorFSShareSupervisor

    func reconcilePeerTrust(trustID: UUID) throws -> RotorFSServiceReply {
        supervisor.reconcilePeerTrust(trustID: trustID)
    }

    func reloadConnection(id: UUID) throws -> RotorFSServiceReply {
        supervisor.reloadConnection(id: id, pauseToken: nil)
    }

    func startConnection(id: UUID) throws -> RotorFSServiceReply {
        supervisor.startConnection(id: id)
    }
}

/// The supervisor as the share access change's runtime side. The change
/// runs on the control-verb queue and each call here takes the supervisor
/// queue itself.
struct RotorFSSupervisorShareAccessControl: RotorFSShareAccessControlling,
    @unchecked Sendable
{
    let supervisor: RotorFSShareSupervisor

    func pauseShare(id: UUID) throws -> RotorFSServiceReply {
        supervisor.pauseShare(id: id)
    }

    func resumeShare(id: UUID, pauseToken: String) throws -> RotorFSServiceReply {
        supervisor.resumeShare(id: id, pauseToken: pauseToken)
    }

    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String
    ) throws -> RotorFSServiceReply {
        supervisor.markShareConfigurationAmbiguous(
            id: id, pauseToken: pauseToken, detail: detail)
    }

    func reloadShare(id: UUID, pauseToken: String?) throws -> RotorFSServiceReply {
        supervisor.reloadShare(id: id, pauseToken: pauseToken)
    }
}

/// Set once the caller gave up on an operation; the operation polls it.
final class RotorFSAbandonedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// One inventory operation's result, handed from its thread to the
/// waiting caller.
final class RotorFSInventoryOutcome<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?

    func set(_ value: Result<Value, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func take() -> Result<Value, Error> {
        lock.lock()
        defer { lock.unlock() }
        guard let result else {
            return .failure(RotorFSServiceSupervisorError.unavailable(
                "The inventory operation produced no result."))
        }
        return result
    }
}

#if ROTORFS_SERVICE_TESTING
/// Tests inject the hosted share launcher they exercise; the live launcher
/// reads the user's real configuration and Keychain.
struct RotorFSUnavailableHostedShareLauncher: RotorFSHostedShareLaunching {
    func launch(
        _ request: RotorFSHostedShareRequest,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) throws -> RotorFSHostedShareHandle {
        throw RotorFSServiceSupervisorError.unavailable(
            "No hosted share launcher is configured for this test.")
    }
}

struct RotorFSUnavailableHostedPeerControlLauncher:
    RotorFSHostedPeerControlLaunching
{
    func launch(
        _ context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) throws -> RotorFSHostedPeerControlHandle {
        throw RotorFSServiceSupervisorError.unavailable(
            "No hosted peer-control launcher is configured for this test.")
    }
}

struct RotorFSUnavailableHostedConnectionLauncher:
    RotorFSHostedConnectionLaunching
{
    func launch(
        _ request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) throws -> RotorFSHostedConnectionHandle {
        throw RotorFSServiceSupervisorError.unavailable(
            "No hosted connection launcher is configured for this test.")
    }
}
#endif

final class RotorFSShareSupervisor: @unchecked Sendable {
    struct PendingPerformanceCounters {
        enum Loss: Equatable {
            case invalidTimestamp
            case captureFailed
            case overflowed
        }

        private struct SourceKey: Hashable {
            let kind: RotorFSServicePerformanceSourceKind
            let sourceID: UUID
        }

        private struct SessionKey: Hashable {
            let kind: RotorFSServicePerformanceSourceKind
            let sourceID: UUID
            let sessionID: UUID
        }

        private static let capacity = 256
        private var values: [RotorFSServicePerformanceCounter] = []
        private var captureFailureAtNanoseconds: UInt64?
        private var overflowAtNanoseconds: UInt64?

        var count: Int { values.count }
        var counters: [RotorFSServicePerformanceCounter] { values }

        mutating func record(_ counter: RotorFSServicePerformanceCounter) {
            guard let completedAt = counter.completedAtNanoseconds else {
                markCaptureFailure(at: counter.completedAtNanoseconds ?? 0)
                return
            }

            prune(at: completedAt)
            if counter.isFinal,
               let previous = values.last(where: {
                $0.kind == counter.kind &&
                    $0.sourceID == counter.sourceID &&
                    $0.sessionID == counter.sessionID
            }), previous.isFinal,
               previous.readBytes == counter.readBytes,
               previous.writtenBytes == counter.writtenBytes {
                return
            }

            if values.count < Self.capacity {
                values.append(counter)
            } else {
                overflowAtNanoseconds = Self.refreshed(
                    overflowAtNanoseconds, at: completedAt)
            }
        }

        mutating func markCaptureFailure(at nanoseconds: UInt64) {
            prune(at: nanoseconds)
            captureFailureAtNanoseconds = Self.refreshed(
                captureFailureAtNanoseconds, at: nanoseconds)
        }

        mutating func prepareForSnapshot(at sampledAt: UInt64) -> Loss? {
            prune(at: sampledAt)
            let timestampsAreValid = sampledAt > 0 &&
                values.allSatisfy({ counter in
                    guard let completedAt = counter.completedAtNanoseconds else {
                        return false
                    }
                    return completedAt > 0 && completedAt <= sampledAt
                }) &&
                Self.isValid(captureFailureAtNanoseconds, at: sampledAt) &&
                Self.isValid(overflowAtNanoseconds, at: sampledAt)
            guard timestampsAreValid else {
                values.removeAll(keepingCapacity: true)
                captureFailureAtNanoseconds = nil
                overflowAtNanoseconds = nil
                return .invalidTimestamp
            }
            if captureFailureAtNanoseconds != nil {
                values.removeAll(keepingCapacity: true)
                captureFailureAtNanoseconds = nil
                overflowAtNanoseconds = nil
                return .captureFailed
            }
            if overflowAtNanoseconds != nil {
                values.removeAll(keepingCapacity: true)
                captureFailureAtNanoseconds = nil
                overflowAtNanoseconds = nil
                return .overflowed
            }
            return nil
        }

        mutating func removeAllCounters() {
            values.removeAll(keepingCapacity: true)
        }

        private mutating func prune(at sampledAt: UInt64) {
            guard sampledAt > 0 else { return }
            let horizon =
                rotorFSPerformanceHistorySeconds * 1_000_000_000
            var firstRecentCheckpoint: [SessionKey: Int] = [:]
            for (index, counter) in values.enumerated() {
                guard let completedAt = counter.completedAtNanoseconds,
                      completedAt > 0, completedAt <= sampledAt,
                      sampledAt - completedAt <= horizon else { continue }
                let session = SessionKey(
                    kind: counter.kind, sourceID: counter.sourceID,
                    sessionID: counter.sessionID)
                if firstRecentCheckpoint[session] == nil {
                    firstRecentCheckpoint[session] = index
                }
            }
            var latestStaleBaseline: [SourceKey: Int] = [:]
            for (index, counter) in values.enumerated() {
                guard let completedAt = counter.completedAtNanoseconds,
                      completedAt > 0, completedAt <= sampledAt else {
                    continue
                }
                let session = SessionKey(
                    kind: counter.kind, sourceID: counter.sourceID,
                    sessionID: counter.sessionID)
                let recentNeedsStaleBaseline =
                    firstRecentCheckpoint[session].map {
                        index < $0 && values[$0].isFinal
                    } ?? false
                if sampledAt - completedAt > horizon,
                   (counter.kind == .share || recentNeedsStaleBaseline) {
                    latestStaleBaseline[SourceKey(
                        kind: counter.kind,
                        sourceID: counter.sourceID)] = index
                }
            }
            values = values.enumerated().compactMap { index, counter in
                guard let completedAt = counter.completedAtNanoseconds,
                      completedAt > 0, completedAt <= sampledAt else {
                    return counter
                }
                guard sampledAt - completedAt > horizon else {
                    return counter
                }
                let key = SourceKey(
                    kind: counter.kind, sourceID: counter.sourceID)
                return latestStaleBaseline[key] == index ? counter : nil
            }
            if let captureFailureAtNanoseconds,
               captureFailureAtNanoseconds > 0,
               captureFailureAtNanoseconds <= sampledAt,
               sampledAt - captureFailureAtNanoseconds > horizon {
                self.captureFailureAtNanoseconds = nil
            }
            if let overflowAtNanoseconds,
               overflowAtNanoseconds > 0,
               overflowAtNanoseconds <= sampledAt,
               sampledAt - overflowAtNanoseconds > horizon {
                self.overflowAtNanoseconds = nil
            }
        }

        private static func refreshed(
            _ current: UInt64?, at nanoseconds: UInt64
        ) -> UInt64 {
            max(current ?? nanoseconds, nanoseconds)
        }

        private static func isValid(
            _ timestamp: UInt64?, at sampledAt: UInt64
        ) -> Bool {
            guard let timestamp else { return true }
            return timestamp > 0 && timestamp <= sampledAt
        }
    }

    /// The previous mount is still in the mount table, and RotorFS never
    /// connects the same share twice. Ejecting it is the user's action, so
    /// the message names the volume and says what to do with it.
    static func ejectFirstMessage(name: String) -> String {
        "The previous \u{201C}\(name)\u{201D} volume is still mounted. Eject it in Finder, then connect again."
    }

    /// The volume is still there but this connection cannot be resumed on
    /// it: the mount is not proved ours, the Agent that owned it is gone,
    /// or the session ended with no interruption to resume. Reconnect has
    /// nothing to offer, so the message says the one thing that does.
    static func reconnectNeedsEjectMessage(name: String) -> String {
        "RotorFS cannot resume \u{201C}\(name)\u{201D} on the volume it left mounted. Eject it in Finder, then connect again."
    }

    /// A sandboxed RotorFS cannot unmount the volume it mounted: every
    /// route is closed to it, and no public FSKit call replaces them. A
    /// mounted volume is therefore the user's to eject, the same as any
    /// external disk, so Stop says that instead of failing at it.
    static func ejectToDisconnectMessage(name: String) -> String {
        "\u{201C}\(name)\u{201D} is mounted. Eject it in Finder to disconnect."
    }

    /// A session told to stop cannot take its volume with it. Saying so is
    /// the honest end state, and it names the one thing left to do.
    static func volumeLeftMountedMessage(name: String) -> String {
        "RotorFS disconnected \u{201C}\(name)\u{201D}. The volume is still mounted and is now unreachable \u{2014} eject it in Finder."
    }

    /// Another session still holds the connection's runtime lease — the
    /// one unwinding, or one started outside the Agent — so a Connect or a
    /// Reconnect cannot take it yet. The way past it is a moment's wait and
    /// the next press.
    static func previousSessionStillEndingMessage(name: String) -> String {
        "The previous session for \u{201C}\(name)\u{201D} is still ending. Wait a moment, then reconnect."
    }

    /// A maintenance operation needs the connection off, and only an eject
    /// can take it off.
    static func ejectBeforeMaintenanceMessage(name: String) -> String {
        "\u{201C}\(name)\u{201D} is mounted. Eject it in Finder before this maintenance operation."
    }

    /// Reports proved absence without attributing its cause, keeping the
    /// same interruption event so a pending Dismiss still matches.
    static let mountAbsenceResolvedInterruptionDetail =
        "The connection ended. The volume is no longer mounted, so RotorFS can connect again."

    private static let inventoryTimeout: DispatchTimeInterval = .seconds(5)
    /// A control verb pauses a share (up to the 8 s transition timeout),
    /// commits, and reloads it; it must answer inside the client's 40 s.
    private static let controlVerbTimeout: DispatchTimeInterval = .seconds(35)
    /// Discovery browses for 1.5 s and a catalog is one pinned TLS exchange
    /// per candidate route; the verb must answer inside the client's 40 s.
    private static let peerVerbTimeout: DispatchTimeInterval = .seconds(35)
    /// A trust transaction discovers, proves over the proof helper (30 s
    /// at most), waits for the person at the other Mac to answer the
    /// request, commits, resolves, reconciles the runtime, and starts the
    /// connection. The answer is a person's, so the deadline is the
    /// prepared transaction's own five-minute expiry plus the work either
    /// side of it, and it must stay inside the client's 360 s.
    private static let trustVerbTimeout: DispatchTimeInterval = .seconds(330)
    private static let shareHealthyInterval: DispatchTimeInterval = .seconds(5)
    private static let peerControlTimeout: TimeInterval = 2
    private static let peerConnectionStopTimeout: TimeInterval = 8
    // A hosted connection session stops by ending its data path and
    // reading the mount table once; only a session that outlives the
    // Agent's control timeout is unconfirmed.
    private static let hostedConnectionStopTimeout: TimeInterval =
        TLConnectionTimingPolicy.agentControlTimeoutSeconds
    static let hostedConnectionShutdownBudget: DispatchTimeInterval =
        .seconds(8)
    private static let shareTransitionTimeout: TimeInterval = 8

    private enum Item: Equatable {
        case share(RotorFSShareRecord)
        case connection(RotorFSConnectionRecord)

        var id: UUID {
            switch self {
            case .share(let share): return share.id
            case .connection(let connection): return connection.id
            }
        }

        var key: ItemKey { ItemKey(id: id, isShare: isShare) }

        var displayName: String {
            switch self {
            case .share(let share): return share.name
            case .connection(let connection): return connection.cachedShareName
            }
        }

        var isShare: Bool {
            if case .share = self { return true }
            return false
        }

        var initialDesired: Bool {
            guard case .share(let share) = self else { return false }
            return share.desiredState == .running
        }

        func hasSameRuntimeConfiguration(as other: Item) -> Bool {
            switch (self, other) {
            case (.share(let lhs), .share(let rhs)):
                return lhs.id == rhs.id && lhs.name == rhs.name &&
                    lhs.path == rhs.path && lhs.port == rhs.port &&
                    lhs.access == rhs.access
            case (.connection(let lhs), .connection(let rhs)):
                return lhs.hasSameConfiguration(as: rhs)
            default:
                return false
            }
        }

        func mergingRuntime(from current: Item) -> Item {
            guard case .connection(let next) = self,
                  case .connection(let active) = current else { return self }
            var merged = next.withLiveState(
                mounted: active.mounted,
                trustState: active.trustState,
                runtimeTransport: active.runtimeTransport,
                routeClass: active.routeClass,
                runtimeAccess: active.runtimeAccess)
            merged.readLanes = active.mounted ? active.readLanes : nil
            return .connection(merged)
        }
    }

    private struct ItemKey: Hashable {
        let id: UUID
        let isShare: Bool
    }

    /// Reload admission transitions reported to `reloadPassTestObserver`.
    enum ReloadPassTestEvent {
        /// An overlapping caller captured the in-flight pass and is about
        /// to wait for it. Its result is already bound to that pass.
        case overlappedPassCaptured
        /// An admitted pass recorded its reply and has not cleared
        /// admission yet: a caller that asks now still captures it.
        case admittedPassReturned
        /// An admitted pass recorded its reply and cleared admission, and
        /// has not yet released its waiters.
        case admittedPassCleared
    }

    /// The timers of one item that `scheduleLocked` sets, which a service
    /// test can take and fire itself.
    enum TimerKind: Sendable {
        /// A failed share's next start.
        case shareRetry
        /// The next rung of an automatic reconnect's ladder, or the
        /// settle wait after an interface change.
        case reconnectRung
        /// The longest an interruption's held banner waits.
        case heldBanner
    }

    /// One admitted activation or inventory pass. `reply` is confined to
    /// the supervisor queue: the admitted pass records it there before it
    /// leaves the group, and every waiter reads it there after the group
    /// wait returns. Binding the reply to its own pass keeps a later pass
    /// from replacing a result its waiters have not read yet.
    private final class ReloadPass: @unchecked Sendable {
        let group = DispatchGroup()
        var reply: RotorFSServiceReply?
    }

    private enum PeerRuntimeAction {
        case disconnect
        case add
        case remove

        var command: UInt32 {
            switch self {
            case .disconnect: return RotorFSShareControlWire.disconnectCommand
            case .add: return RotorFSShareControlWire.addTrustedPeerCommand
            case .remove: return RotorFSShareControlWire.removeTrustedPeerCommand
            }
        }

        var verb: String {
            switch self {
            case .disconnect: return "disconnect"
            case .add: return "activate"
            case .remove: return "revoke"
            }
        }

        func confirmsDesiredAbsence(code: String?) -> Bool {
            switch self {
            case .disconnect: return code == "not_connected"
            case .remove: return code == "not_authorized"
            case .add: return false
            }
        }
    }

    private struct PeerOperationPlan {
        let peer: RotorFSTrustedPeer
        let action: PeerRuntimeAction
        let rdmaDevice: String?
        let connectionIDs: Set<UUID>
        let removalGeneration: Int
    }

    private struct PeerRuntimeActionResult {
        var failures: [String] = []
        var sharesRequiringStopProof: Set<UUID> = []
        var unmanagedRuntimeUncertain: Set<UUID> = []
    }

    private enum PeerOperationMode {
        case disconnect
        case reconcile
        case revoke
    }

    /// One hosted share generation, owned from launch until terminal stop
    /// proof. Its object identity is the fence every hosted callback
    /// carries; `handle` arrives when the launch completes off-queue. All
    /// fields are read and written on the supervisor queue.
    /// Publishes a hosted launch's runtime to shutdown as soon as the
    /// launcher returns it, before the supervisor queue admits the launch
    /// and records the handle on the owner object. The queue's handle stays
    /// the fence; the gate only lets shutdown stop and wait for a session
    /// the queue has not seen yet.
    private final class HostedLaunchGate<Handle>: @unchecked Sendable {
        private let condition = NSCondition()
        private var handle: Handle?
        private var settled = false

        func complete(_ handle: Handle) {
            condition.lock()
            self.handle = handle
            settled = true
            condition.broadcast()
            condition.unlock()
        }

        func fail() {
            condition.lock()
            settled = true
            condition.broadcast()
            condition.unlock()
        }

        func waitForHandle(until deadline: DispatchTime) -> Handle? {
            condition.lock()
            defer { condition.unlock() }
            while !settled {
                let now = DispatchTime.now().uptimeNanoseconds
                guard deadline.uptimeNanoseconds > now else { break }
                let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
                _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
            }
            return handle
        }
    }

    private final class HostedShare: @unchecked Sendable {
        let generation: Int
        let directory: RotorFSHostedSharePrivateDirectory
        let launch = HostedLaunchGate<RotorFSHostedShareHandle>()
        var handle: RotorFSHostedShareHandle?
        var pendingExit: (status: Int32, observedAtNanoseconds: UInt64)?
        var exitHandled = false

        init(generation: Int, directory: RotorFSHostedSharePrivateDirectory) {
            self.generation = generation
            self.directory = directory
        }
    }

    private final class HostedConnection: @unchecked Sendable {
        let generation: Int
        let launch = HostedLaunchGate<RotorFSHostedConnectionHandle>()
        var handle: RotorFSHostedConnectionHandle?
        var pendingExit: (
            exit: RotorFSHostedConnectionExit, observedAtNanoseconds: UInt64)?
        var exitHandled = false
        /// Set by the first document the session wrote, whatever it said,
        /// valid or not: a session that wrote anything has taken the
        /// connection's runtime lease, so it can no longer end `busy`.
        var reportedEvent = false

        init(generation: Int) {
            self.generation = generation
        }
    }

    /// One interruption's automatic reconnect: how far its attempts have
    /// gone, the one timer that may start the next, and the banner it is
    /// holding back.
    private struct AutomaticReconnect {
        /// The interruption the attempts resume. A newer one starts over.
        let eventID: UUID
        /// Set when an automatic reconnect brought this volume back only for
        /// it to drop again within the flap window: a link that keeps
        /// dropping is news, so the banner is not held.
        let flapping: Bool
        /// Attempts started, counted as rungs from the bottom.
        var attempts = 0
        /// When the ladder began or last restarted, on the monotonic clock.
        var startedAtNanoseconds: UInt64
        /// The timer that may start the next attempt. Scheduling again
        /// replaces it, so an older timer finds a different number and
        /// does nothing.
        var timer = 0
        /// Set while the interruption's banner waits for the first attempt:
        /// a link that is back in seconds needs no banner.
        var notificationHeld = false
        /// Set once the ladder's timers have stopped for the window, so the
        /// wait for an interface change is logged once.
        var windowClosed = false
        /// Set on the ladder of a handover: nothing failed, so its banner
        /// is held whatever the switch says, its first attempt starts the
        /// moment the handed-over session has ended, and a resume it brings
        /// back makes no later interruption a flapping one.
        var upgrade = false
        /// The session generation of a handover's first resume, once it
        /// has started: while that session runs, RotorFS is still upgrading
        /// the folder's connection. A later attempt is a session of another
        /// generation.
        var upgradeResumeGeneration: Int?
        /// Set on the ladder of a lost link's interruption: one of the
        /// session's Thunderbolt links went down while another stayed up,
        /// and the volume holds what apps ask of it. As for a handover, its
        /// banner is held whatever the switch says, its first attempt starts
        /// the moment the session has ended, and a resume it brings back
        /// makes no later interruption a flapping one; the folder is
        /// reconnecting: RotorFS is downgrading its connection, not
        /// upgrading it.
        var laneLost = false

        init(
            eventID: UUID, startedAtNanoseconds: UInt64, flapping: Bool = false
        ) {
            self.eventID = eventID
            self.flapping = flapping
            self.startedAtNanoseconds = startedAtNanoseconds
        }
    }

    /// What scheduled an automatic attempt, as its log line names it: the
    /// interrupted session ending, a failed attempt before it, or an
    /// interface change.
    private enum AutomaticReconnectTrigger: String {
        case interruption
        case retry
        case interfaceChanged = "interface_changed"
        case upgrade
        case laneLost = "lane_lost"
    }

    private final class ManagedItem {
        var item: Item
        var hostedShare: HostedShare?
        var hostedConnection: HostedConnection?
        var runtimeGeneration: Int?
        var runtimeAdmitted = false
        var runtimeExitObservedAtNanoseconds: UInt64?
        var eventCoordinator: RotorFSConnectionEventCoordinator?
        var eventHandle: FileHandle?
        var controlWriter: FileHandle?
        var controlCoordinator: RotorFSShareControlCoordinator?
        var interruption: RotorFSConnectionInterruption?
        var runtimeSessions: [RotorFSServiceRuntimeSession]?
        var runtimeSessionError: String?
        var performanceSource: RotorFSPerformanceCounterReader.Source?
        var connectionTelemetryPath: String?
        /// Why the session that runs now is on a slower route than its
        /// cable: the sentence its ready event earned, until the next ready
        /// event. It is the status's detail only while the connection runs
        /// with no detail of its own, so it never stands in for why a
        /// session ended.
        var connectionRouteNote: String?
        var state: RotorFSServiceRuntimeState
        var detail: String?
        var desired: Bool
        var restartPending = false
        var retryPending = false
        var retryAttempt = 0
        var generation = 0
        var connectionStopConfirmed = false
        // Set whenever a session may have left a volume behind and nothing
        // has proved it gone yet; only the user's eject, read back from the
        // mount table, clears it.
        // This is independent of presentation `mounted`: unknown inspection,
        // a conflicting mount, or an unconfirmed hosted session must keep
        // Connect fenced until an exact-absence proof arrives.
        var connectionExactAbsenceRequired = false
        var connectionFailureAwaitsExplicitRetry = false
        /// The credential broker session directory this connection kept
        /// when its session was interrupted with the volume still
        /// mounted. The broker's socket path inside it is the one baked
        /// into the module's mount URL, so only a session that binds this
        /// directory again can hand that volume a credential. It is the
        /// whole of what makes a connection resumable, and it dies with
        /// the Agent that owned the mount: a restarted Agent has no such
        /// name, and the module's peer-PID check would refuse it anyway.
        var connectionSessionDirectory: String?
        /// The broker session directories the Agent before this one left
        /// for the volumes this Agent adopted, one per exact mount. Nothing
        /// can resume through them, so they never stand in for
        /// `connectionSessionDirectory`; they are only removed, wherever
        /// that one is released, so the eject that ends the volume takes
        /// them rather than the next Agent start.
        var connectionAdoptedSessionDirectories: [String] = []
        /// Both advanced switches as captured by the session that mounted it.
        var connectionShardingPolicy: RotorFSConnectionShardingPolicy?
        /// Set while the session being launched is a resume rather than a
        /// connect. It is what lets a ready event change the transport
        /// under a mounted volume — the one press that is allowed to.
        var connectionResumeInFlight = false
        /// The interruption whose resume the mounted folder's module
        /// refused for good. Nothing resumes it after that, a press
        /// included: the answer is the eject and a new Connect.
        var connectionResumeRefusedEventID: UUID?
        /// The automatic reconnect of the current interruption, from the
        /// moment it is recorded until a resume takes or the interruption
        /// is replaced.
        var automaticReconnect: AutomaticReconnect?
        /// When a resume last brought this volume back while a ladder ran:
        /// an interruption within the flap window after it is a flapping
        /// one. A Connect, which opens a new volume, clears it.
        var automaticReconnectTook: UInt64?
        /// Set when the person disconnected this connection's Mac: nothing
        /// reconnects it on its own until a press or a Connect. It is not
        /// keyed to an interruption, because the session the disconnect
        /// stops may still be reporting one: a session that saw its
        /// transport go just before the stop reports the interruption
        /// after the disconnect has run.
        var automaticReconnectWithdrawn = false
        /// The upgrade press waiting for the running session's answer to
        /// its handover: set from the request until the session hands the
        /// volume over, refuses, or ends. A session claims a handover only
        /// while one is asked for.
        var connectionHandoverCompletion: (@Sendable (RotorFSServiceReply) -> Void)?
        var connectionHandoverRequested = false
        /// The interface-change count at which an upgrade of this folder's
        /// connection last started, by a press or on its own: the Agent
        /// does not upgrade it again on its own until another change,
        /// whether that upgrade landed on a faster route, the same one, or
        /// was refused.
        var fasterLinkMovedGeneration: Int?
        /// The last upgrade the Agent started on its own and the volume
        /// took, as the look saw it. A look that would start the same
        /// upgrade from the same route on the same evidence starts nothing:
        /// the last one landed where it began. A Connect, which opens a new
        /// volume, clears it, and so does a route that goes away by
        /// anything but a handover, or an interface change while an upgrade
        /// is on its way: the connection lands where whatever works then
        /// takes it, and the same upgrade from there is a new one.
        var fasterLinkLastMove: FasterLinkMove?
        var pauseToken: String?
        var restartFailureStops = false
        var removedFromInventory = false
        var ownershipRetryAttempt = 0

        init(item: Item, desired: Bool) {
            self.item = item
            self.desired = desired
            state = desired ? .starting : .stopped
        }

        var hasProcess: Bool {
            hostedShare != nil || hostedConnection != nil
        }

        /// A hosted runtime runs inside the Agent, so the Agent is its
        /// process while the runtime exists.
        var activeProcessIdentifier: pid_t? {
            hasProcess ? getpid() : nil
        }

        var processIsRunning: Bool {
            if let hostedShare {
                return hostedShare.handle?.hasExited == false
            }
            if let hostedConnection {
                return hostedConnection.handle?.hasExited == false
            }
            return false
        }
    }

    private let queue = DispatchQueue(label: "com.dev7a.RotorFS.agent.supervisor")
    private let startupQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.data-plane-startup",
        qos: .userInitiated, attributes: .concurrent)
    private let hostedShareLauncher: RotorFSHostedShareLaunching
    private let inventoryProvider: any RotorFSAgentInventoryProviding
    private let peerCatalogProvider: any RotorFSAgentPeerCatalogProviding
    private let peerTrustProvider: any RotorFSAgentPeerTrustProviding
    /// The App's trust transaction, share connection, and revocation run
    /// here, serially, off every other queue: each calls back into the
    /// supervisor for reconciliation and connection starts.
    private let trustVerbQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.trust-verbs", qos: .userInitiated)
    /// Trust verbs queued or running; shutdown asks them to stop and
    /// drains them so the process never exits inside a remote
    /// reconciliation.
    private let trustVerbsInFlight = DispatchGroup()
    /// Set when the Agent closes, for retirement or at its orderly stop: a
    /// trust verb reads it as a stop, and no App verb is admitted after it.
    private let verbsStop = RotorFSAbandonedFlag()
    /// Admission and the stop are one step under this lock, so a verb
    /// admitted before the stop is in the group shutdown drains and in
    /// the count a retirement census reads.
    private let verbsAdmission = NSLock()
    /// Trust verbs, share access changes and inventory operations
    /// admitted and not yet finished, under `verbsAdmission`: a replaced
    /// Agent waits for them to end.
    private var verbsActive = 0
    /// Those, and resets, whose caller still waits for them, under
    /// `verbsAdmission`: until the operation answers or its deadline
    /// passes. A retirement past its grace period still waits for these,
    /// so it ends only an operation that outlived its deadline.
    private var verbsAwaited = 0
    /// The App's catalog and browse verbs run here, serially, off every
    /// other queue; discovery has its own queue so the App's periodic scan
    /// never waits behind a catalog walking its routes.
    private let peerVerbQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.peer-verbs", qos: .userInitiated)
    private let discoveryQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.discovery", qos: .userInitiated)
    /// The Agent's own looks for a faster route, one at a time: each scans
    /// and browses through the App's verbs, which wait on their own queues
    /// under their own deadlines, so the supervisor queue never waits.
    private let fasterLinkQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.faster-link", qos: .utility)
    private let inventoryQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.inventory", qos: .userInitiated)
    /// App verbs that call back into the supervisor (pause, reload) run
    /// here, never on the inventory queue: the supervisor queue waits on
    /// the inventory queue during a reload, so a verb there that then
    /// waited on the supervisor queue would deadlock.
    private let controlVerbQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.control-verbs", qos: .userInitiated)
    private let hostedPeerControlLauncher: RotorFSHostedPeerControlLaunching
    /// Set by the Agent's XPC layer: announces a trust request the hosted
    /// peer-control server has just proved and is holding for the person
    /// here.
    var trustRequestNotificationHandler: (@Sendable (UUID) -> Void)?
    /// Set beside it: the same request once it has stopped waiting for an
    /// answer, so what announced it takes the announcement back.
    var trustRequestEndedHandler: (@Sendable (UUID) -> Void)?
    /// Set by the Agent's retirement monitor before activation: told that
    /// something a replaced Agent waits for may have ended — a session
    /// from another Mac, a runtime's launch or stop, a trust verb, an
    /// inventory operation, a reset. It may be called on the supervisor
    /// queue, so it must only hand the news on; the monitor counts again
    /// on its own queue.
    var retirementInputsChanged: (@Sendable () -> Void)?
    private let hostedConnectionLauncher: RotorFSHostedConnectionLaunching
    private let monotonicClock: () -> UInt64
    private let connectionInterruptionPublisher:
        RotorFSConnectionInterruptionPublisher
    private let connectionRestartPublisher: RotorFSConnectionRestartPublisher
    /// Reads the exact mount table for one connection.
    private let connectionExactMountInspector:
        @Sendable (UUID) -> RotorFSExactMountInspection
    /// Whether read-ahead's first open of one connection's volume is still in
    /// progress.
    private let readAheadIsOpeningVolume: @Sendable (UUID) -> Bool
    /// "Reconnect folders automatically", read each time an attempt
    /// would start.
    private let automaticReconnectEnabled: @Sendable () -> Bool
    private let automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule
    private let interfaceChangeWatcherFactory:
        RotorFSInterfaceChangeWatcherFactory
    /// Started with the first automatic reconnect or the first folder
    /// that runs, and kept until shutdown: a link coming back is the moment
    /// an attempt is most likely to take, and a link coming up is the
    /// moment a faster route may have appeared.
    private var interfaceChangeWatcher: (any RotorFSInterfaceChangeWatching)?
    /// "Upgrade connections automatically", read before each look and
    /// again before each upgrade.
    private let automaticFasterLinkEnabled: @Sendable () -> Bool
    private let automaticFasterLinkSchedule:
        RotorFSAutomaticFasterLinkSchedule
    /// The Thunderbolt ports the user turned off for folders.
    private let folderPorts: RotorFSFolderPorts
    /// How long the links of a port that went off wait for the folders on
    /// them, this Mac's and the other Mac's, to be handed over to their
    /// other links: longer than a session waits for its volume's answer
    /// (RotorFSConnectionSession.handoverAnswerSeconds).
    private let folderPortHandoverSeconds: TimeInterval
    /// Where the Macs this one is paired with are told its ports changed.
    private let portNoticeQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.port-notice", attributes: .concurrent)
    /// Set when the supervisor shuts down: a notice not yet sent is not.
    private let portNoticeStop = RotorFSAbandonedFlag()
    /// The paired Macs a notice is on its way to, by their trust, and
    /// those owed one more after it.
    private var portNoticesInFlight = Set<UUID>()
    private var portNoticesOwed = Set<UUID>()
    /// The folders asked to hand over for the newest change of the ports.
    private var folderPortFoldersAsked = Set<ItemKey>()
    /// Counts the times the ports that are off changed, so the wait of an
    /// older change retires nothing.
    private var folderPortGeneration: UInt64 = 0
    /// Counts interface changes. A look that comes due after a newer change
    /// does nothing, and a connection the Agent upgraded on its own is not
    /// upgraded again until the count has moved on.
    private var fasterLinkGeneration = 0
    /// The looks the newest change scheduled that have not finished, and
    /// the switch as the change or a look last read it. While looks are
    /// still to come with the switch on, a folder whose connection could
    /// be upgraded says so on the status, and the App says RotorFS is
    /// upgrading the connection rather than offering the press the Agent
    /// is about to make.
    private var fasterLinkLooksOutstanding = 0
    private var fasterLinkSwitchOn = false
    private var items: [ItemKey: ManagedItem] = [:]
    /// Set once the first inventory has been reconciled: volumes found
    /// mounted after that are not a restart.
    private var hasReconciledInventory = false
    private var peerRuntimeRemovalGenerations: [UUID: Int] = [:]
    /// Guards the test seams below: a test sets them on its own thread
    /// while the supervisor's queues read them.
    private let testSeamLock = NSLock()
    /// Test seam: runs off-queue between a peer operation's prepare and
    /// apply phases so removal/add interleavings can be exercised
    /// deterministically. Never set in production.
    var peerOperationTestInterleave: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { peerOperationTestInterleaveValue } }
        set { testSeamLock.withLock { peerOperationTestInterleaveValue = newValue } }
    }
    private var peerOperationTestInterleaveValue: (@Sendable () -> Void)?
    /// Test seam: reports reload admission transitions off-queue so pass
    /// and waiter interleavings can be exercised deterministically. Never
    /// set in production.
    var reloadPassTestObserver: (@Sendable (ReloadPassTestEvent) -> Void)? {
        get { testSeamLock.withLock { reloadPassTestObserverValue } }
        set { testSeamLock.withLock { reloadPassTestObserverValue = newValue } }
    }
    private var reloadPassTestObserverValue:
        (@Sendable (ReloadPassTestEvent) -> Void)?
    /// Test seams: hold the document notification before its supervisor-
    /// queue handoff and report when process termination has been enqueued.
    /// They make final-event/exit ordering deterministic without changing
    /// production scheduling.
    var connectionDocumentRouteTestInterleave: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { connectionDocumentRouteTestInterleaveValue } }
        set { testSeamLock.withLock { connectionDocumentRouteTestInterleaveValue = newValue } }
    }
    private var connectionDocumentRouteTestInterleaveValue:
        (@Sendable () -> Void)?
    var runtimeExitEnqueueTestObserver: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { runtimeExitEnqueueTestObserverValue } }
        set { testSeamLock.withLock { runtimeExitEnqueueTestObserverValue = newValue } }
    }
    private var runtimeExitEnqueueTestObserverValue: (@Sendable () -> Void)?
#if ROTORFS_SERVICE_TESTING
    /// Test seam: reports when a hosted share's exit has been enqueued on
    /// the supervisor queue, as `runtimeExitEnqueueTestObserver` does for a
    /// connection's.
    var shareExitEnqueueTestObserver: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { shareExitEnqueueTestObserverValue } }
        set { testSeamLock.withLock { shareExitEnqueueTestObserverValue = newValue } }
    }
    private var shareExitEnqueueTestObserverValue: (@Sendable () -> Void)?
    /// Test seam: sees each timer `scheduleLocked` sets, with its item and
    /// delay. It returns true to take the timer, and then calls `fire`
    /// when the timer is to come due; false leaves the timer to the
    /// queue's clock.
    var timerTestScheduler: (@Sendable (
        _ kind: TimerKind, _ itemID: UUID, _ delay: TimeInterval,
        _ fire: @escaping @Sendable () -> Void
    ) -> Bool)? {
        get { testSeamLock.withLock { timerTestSchedulerValue } }
        set { testSeamLock.withLock { timerTestSchedulerValue = newValue } }
    }
    private var timerTestSchedulerValue: (@Sendable (
        TimerKind, UUID, TimeInterval, @escaping @Sendable () -> Void
    ) -> Bool)?
    /// Test seam: an inventory call that starts while this is set times
    /// out once the test sets the flag, as well as at its deadline.
    var inventoryExpiryTestTrigger: RotorFSAbandonedFlag? {
        get { testSeamLock.withLock { inventoryExpiryTestTriggerValue } }
        set { testSeamLock.withLock { inventoryExpiryTestTriggerValue = newValue } }
    }
    private var inventoryExpiryTestTriggerValue: RotorFSAbandonedFlag?
    /// Test seam: while this is set, the wait of a port that went off for
    /// its folders is over once the test sets the flag, and not at
    /// `folderPortHandoverSeconds`.
    var folderPortHandoverTestExpiry: RotorFSAbandonedFlag? {
        get { testSeamLock.withLock { folderPortHandoverTestExpiryValue } }
        set { testSeamLock.withLock { folderPortHandoverTestExpiryValue = newValue } }
    }
    private var folderPortHandoverTestExpiryValue: RotorFSAbandonedFlag?
    /// Test seam: runs on the supervisor queue once a connection's session
    /// refused a handover and the refusal was applied.
    var connectionHandoverRefusedTestObserver: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { connectionHandoverRefusedTestObserverValue } }
        set { testSeamLock.withLock { connectionHandoverRefusedTestObserverValue = newValue } }
    }
    private var connectionHandoverRefusedTestObserverValue:
        (@Sendable () -> Void)?
    /// Test seams: replace how long a share's control request waits for
    /// its answer, how long a share's start or stop and a connection's
    /// pause are waited for, how long a peer operation waits for that
    /// peer's connection sessions to end, and the budget shutdown gives the
    /// connection sessions. A test whose answer, exit or launch is sure to
    /// come lengthens them, so a slow host cannot reach them.
    var peerControlTimeoutOverride: TimeInterval? {
        get { testSeamLock.withLock { peerControlTimeoutValue } }
        set { testSeamLock.withLock { peerControlTimeoutValue = newValue } }
    }
    private var peerControlTimeoutValue: TimeInterval?
    var shareTransitionTimeoutOverride: TimeInterval? {
        get { testSeamLock.withLock { shareTransitionTimeoutValue } }
        set { testSeamLock.withLock { shareTransitionTimeoutValue = newValue } }
    }
    private var shareTransitionTimeoutValue: TimeInterval?
    var peerConnectionStopTimeoutOverride: TimeInterval? {
        get { testSeamLock.withLock { peerConnectionStopTimeoutValue } }
        set { testSeamLock.withLock { peerConnectionStopTimeoutValue = newValue } }
    }
    private var peerConnectionStopTimeoutValue: TimeInterval?
    var hostedConnectionShutdownBudgetOverride: DispatchTimeInterval? {
        get { testSeamLock.withLock { hostedConnectionShutdownBudgetValue } }
        set { testSeamLock.withLock { hostedConnectionShutdownBudgetValue = newValue } }
    }
    private var hostedConnectionShutdownBudgetValue: DispatchTimeInterval?
    /// Test seam: a control request to this share waits with a deadline
    /// that has already passed. A test whose share keeps its answer back
    /// names it, so that wait ends at once and every other share's wait
    /// keeps its deadline.
    var peerControlExpiredShareTestID: UUID? {
        get { testSeamLock.withLock { peerControlExpiredShareValue } }
        set { testSeamLock.withLock { peerControlExpiredShareValue = newValue } }
    }
    private var peerControlExpiredShareValue: UUID?
    /// Test seam: replaces the inventory deadline. A test that holds an
    /// inventory call open on purpose lengthens it, so a slow host cannot
    /// time the held call out, and one that proves the timeout shortens
    /// it rather than wait out the real one. A call reads it as it starts.
    var inventoryTimeoutOverride: DispatchTimeInterval? {
        get { inventoryTimeoutLock.withLock { inventoryTimeoutValue } }
        set { inventoryTimeoutLock.withLock { inventoryTimeoutValue = newValue } }
    }
    private let inventoryTimeoutLock = NSLock()
    private var inventoryTimeoutValue: DispatchTimeInterval?
    /// Shorten the stop deadline in ownership-retry tests while keeping
    /// the production retry ladder and the real dispatch timers.
    var hostedConnectionStopTimeoutOverride: TimeInterval? {
        get { hostedStopTimeoutLock.withLock { hostedStopTimeoutValue } }
        set { hostedStopTimeoutLock.withLock { hostedStopTimeoutValue = newValue } }
    }
    private let hostedStopTimeoutLock = NSLock()
    private var hostedStopTimeoutValue: TimeInterval?
#endif
    private var inventoryError: String? =
        "RotorFS service activation has not completed."
    /// Set while the inventory failed because the configuration itself is
    /// damaged or from a newer RotorFS, which no retry reads: what the App
    /// offers Reset RotorFS… for, and the one state the reset verb acts
    /// in. `inventoryError` carries other failures too — activation not
    /// yet complete, an ambiguous commit — so it cannot be the signal.
    private var configurationProblem: RotorFSConfigurationProblem?
    private var presentationError: String?
    private var identity: RotorFSIdentityStatus?
    private var discoveryAvailable: Bool?
    private var trustedPeers: [RotorFSTrustedPeer]? {
        didSet {
            // What a Mac said of its Thunderbolt ports is kept while it is
            // paired with this one, and no longer.
            guard let trustedPeers else { return }
            RotorFSPeerPortLayouts.shared.keep(fingerprints: Set(
                trustedPeers.filter { $0.state == .active }.map(\.fingerprint)))
        }
    }
    private var peerControlHandle: RotorFSHostedPeerControlHandle?
    private var peerControlState: RotorFSServiceRuntimeState = .stopped
    private var peerControlDetail: String?
    /// The listeners that wait for Local Network permission in the
    /// running server, each by the identifier its reports carry: an
    /// interface's name would let a cancelled listener's last report
    /// take back the denial of the one that replaced it. The guidance
    /// stays in the detail while any is left.
    private var peerControlListenersAwaitingLocalNetwork = Set<UUID>()
    private var peerControlRetryPending = false
    private var peerControlRetryAttempt = 0
    private var peerControlGeneration = 0
    /// The running peer-control server's answers to trust requests. Nil
    /// while no server runs: Trust and Don't Trust are answers inside the
    /// server that holds the epoch, and a server that has ended holds
    /// none.
    private var peerTrustRequestAnswers: RotorFSPeerTrustRequestAnswers?
    private var activeReloadPass: ReloadPass?
    private var pendingPerformance = PendingPerformanceCounters()
    private var shuttingDown = false
    /// Set on the queue while Reset RotorFS… runs, which retirement waits
    /// for and which an Agent closed for retirement refuses.
    private var configurationResetInFlight = false

    init(
        hostedShareLauncher: RotorFSHostedShareLaunching =
            RotorFSShareSupervisor.defaultHostedShareLauncher(),
        hostedConnectionLauncher: RotorFSHostedConnectionLaunching? = nil,
        hostedPeerControlLauncher: RotorFSHostedPeerControlLaunching =
            RotorFSShareSupervisor.defaultHostedPeerControlLauncher(),
        inventoryProvider: (any RotorFSAgentInventoryProviding)? = nil,
        peerCatalogProvider: (any RotorFSAgentPeerCatalogProviding)? = nil,
        peerTrustProvider: (any RotorFSAgentPeerTrustProviding)? = nil,
        connectionInterruptionPublisher:
            @escaping RotorFSConnectionInterruptionPublisher =
                { _, _, _, _ in },
        connectionRestartPublisher:
            @escaping RotorFSConnectionRestartPublisher = { _ in },
        connectionExactMountInspector:
            @escaping @Sendable (UUID) -> RotorFSExactMountInspection =
                { RotorFSExactMountTable.inspect(connectionID: $0) },
        readAheadIsOpeningVolume: @escaping @Sendable (UUID) -> Bool =
            { rotorFSReadAheadIsOpeningVolume(of: $0) },
        monotonicClock: @escaping () -> UInt64 =
            RotorFSShareSupervisor.monotonicNanoseconds,
        automaticReconnectEnabled: @escaping @Sendable () -> Bool =
            RotorFSShareSupervisor.defaultAutomaticReconnectEnabled(),
        automaticReconnectSchedule: RotorFSAutomaticReconnectSchedule =
            .standard,
        interfaceChangeWatcherFactory:
            @escaping RotorFSInterfaceChangeWatcherFactory =
                RotorFSShareSupervisor.defaultInterfaceChangeWatcherFactory(),
        automaticFasterLinkEnabled: @escaping @Sendable () -> Bool =
            RotorFSShareSupervisor.defaultAutomaticFasterLinkEnabled(),
        automaticFasterLinkSchedule: RotorFSAutomaticFasterLinkSchedule =
            .standard,
        folderPorts: RotorFSFolderPorts = .shared,
        folderPortHandoverSeconds: TimeInterval = 20
    ) {
        self.hostedShareLauncher = hostedShareLauncher
        self.hostedPeerControlLauncher = hostedPeerControlLauncher
        self.connectionInterruptionPublisher =
            connectionInterruptionPublisher
        self.connectionRestartPublisher = connectionRestartPublisher
        self.connectionExactMountInspector =
            connectionExactMountInspector
        self.readAheadIsOpeningVolume = readAheadIsOpeningVolume
        self.monotonicClock = monotonicClock
        self.automaticReconnectEnabled = automaticReconnectEnabled
        self.automaticReconnectSchedule = automaticReconnectSchedule
        self.interfaceChangeWatcherFactory = interfaceChangeWatcherFactory
        self.automaticFasterLinkEnabled = automaticFasterLinkEnabled
        self.automaticFasterLinkSchedule = automaticFasterLinkSchedule
        self.folderPorts = folderPorts
        self.folderPortHandoverSeconds = folderPortHandoverSeconds
        self.hostedConnectionLauncher = hostedConnectionLauncher ??
            Self.defaultHostedConnectionLauncher()
        self.inventoryProvider = inventoryProvider ??
            Self.defaultInventoryProvider()
        self.peerCatalogProvider = peerCatalogProvider ??
            Self.defaultPeerCatalogProvider()
        self.peerTrustProvider = peerTrustProvider ??
            Self.defaultPeerTrustProvider()
        // A paired Mac that turns a Thunderbolt port on or off says so in
        // its next catalog. A port that came on there is a link that came
        // up: the folders that run are looked at for a faster route, as
        // after an interface change here.
        // A port that went off there is a link about to be retired: this
        // Mac's folders from that Mac are handed over first, and their
        // resume finds no route named on that port.
        RotorFSPeerPortLayouts.shared.install { [weak self] fingerprint, wentOff in
            self?.queue.async { [weak self] in
                guard let self, !self.shuttingDown else { return }
                RotorFSLog.connection.notice(
                    "peer_ports event=changed went_off=\(wentOff)")
                self.scheduleFasterLinkLooksLocked()
                guard let peer = self.trustedPeers?.first(where: {
                    $0.state == .active &&
                        $0.fingerprint.lowercased() == fingerprint
                }) else { return }
                // A port that comes on there is used again, whatever a
                // look upgraded these folders to before.
                for managed in self.items.values {
                    guard case .connection(let connection) = managed.item,
                          connection.peerTrustID == peer.id else { continue }
                    managed.fasterLinkLastMove = nil
                }
                guard wentOff else { return }
                self.handOverFoldersLocked { _, connection, devices in
                    connection.peerTrustID == peer.id && !devices.isEmpty
                }
            }
        }
    }

    static func defaultHostedShareLauncher() -> RotorFSHostedShareLaunching {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailableHostedShareLauncher()
#else
        return RotorFSLiveHostedShareLauncher()
#endif
    }

    static func defaultInventoryProvider()
        -> any RotorFSAgentInventoryProviding
    {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailableInventoryProvider()
#else
        return RotorFSLiveInventoryProvider()
#endif
    }

    static func defaultPeerTrustProvider()
        -> any RotorFSAgentPeerTrustProviding
    {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailablePeerTrustProvider()
#else
        return RotorFSLivePeerTrustProvider()
#endif
    }

    static func defaultPeerCatalogProvider()
        -> any RotorFSAgentPeerCatalogProviding
    {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailablePeerCatalogProvider()
#else
        return RotorFSLivePeerCatalogProvider()
#endif
    }

    static func defaultHostedPeerControlLauncher()
        -> RotorFSHostedPeerControlLaunching
    {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailableHostedPeerControlLauncher()
#else
        return RotorFSLiveHostedPeerControlLauncher()
#endif
    }

    static func defaultHostedConnectionLauncher()
        -> RotorFSHostedConnectionLaunching
    {
#if ROTORFS_SERVICE_TESTING
        return RotorFSUnavailableHostedConnectionLauncher()
#else
        return RotorFSLiveHostedConnectionLauncher()
#endif
    }

    /// Off in the service tests unless a test turns it on, so a test
    /// that interrupts a connection sees only the presses it makes.
    static func defaultAutomaticReconnectEnabled() -> @Sendable () -> Bool {
#if ROTORFS_SERVICE_TESTING
        return { false }
#else
        return { RotorFSAutoReconnectPreference.isEnabled() }
#endif
    }

    /// Off in the service tests unless a test turns it on, so a test that
    /// changes an interface sees only the upgrades it asks for.
    static func defaultAutomaticFasterLinkEnabled() -> @Sendable () -> Bool {
#if ROTORFS_SERVICE_TESTING
        return { false }
#else
        return { RotorFSAutoFasterLinkPreference.isEnabled() }
#endif
    }

    static func defaultInterfaceChangeWatcherFactory()
        -> RotorFSInterfaceChangeWatcherFactory
    {
#if ROTORFS_SERVICE_TESTING
        return { _ in nil }
#else
        return { changed in
            RotorFSPeerControlInterfaceChanges { _ in changed() }
        }
#endif
    }

    func activate() -> RotorFSServiceReply {
        performAdmittedReload(
            overlapFallback:
                "An overlapping RotorFS activation did not complete.")
    }

    func reload() -> RotorFSServiceReply {
        performAdmittedReload(
            overlapFallback:
                "An overlapping RotorFS inventory reload did not complete.")
    }

    /// Admits at most one full activation or inventory pass. The pass is
    /// registered on the supervisor queue before any of its work runs, so
    /// an overlapping caller always observes it, waits for it, and reuses
    /// the reply of that exact pass; no caller can return a reply from a
    /// pass it did not overlap.
    private func performAdmittedReload(
        overlapFallback: String
    ) -> RotorFSServiceReply {
        enum Admission {
            case admitted(ReloadPass)
            case overlapped(ReloadPass)
        }
        let admission: Admission = queue.sync {
            if let inFlight = activeReloadPass {
                return .overlapped(inFlight)
            }
            let pass = ReloadPass()
            pass.group.enter()
            activeReloadPass = pass
            return .admitted(pass)
        }
        switch admission {
        case .overlapped(let inFlight):
            // Reported after the waiter captures the pass, so the reply it
            // reads is already determined even if it is descheduled here.
            reloadPassTestObserver?(.overlappedPassCaptured)
            inFlight.group.wait()
            return queue.sync {
                inFlight.reply ?? RotorFSServiceReply(
                    success: false, message: overlapFallback,
                    status: statusLocked())
            }
        case .admitted(let pass):
            defer {
                reloadPassTestObserver?(.admittedPassReturned)
                queue.sync { activeReloadPass = nil }
                reloadPassTestObserver?(.admittedPassCleared)
                pass.group.leave()
            }
            return performReloadPass()
        }
    }

    private func performReloadPass() -> RotorFSServiceReply {
        queue.sync {
            folderPortsMayHaveChangedLocked()
            startPeerControlLocked()
            return reloadLocked()
        }
    }

    func status() -> RotorFSServiceReply {
        queue.sync {
            // A volume can leave the mount table with no session alive to
            // report it, so the fenced connections are re-read here. This
            // is what makes mount loss visible to the app without a reload
            // and without a timer; `statusLocked()` itself stays a pure
            // projection, since every reply builder calls it.
            // Snapshot first: resolving can retire an item removed from
            // inventory, and that mutates `items` under the iteration.
            for managed in Array(items.values) where !managed.item.isShare {
                resolveConnectionMountAbsenceLocked(managed)
            }
            return RotorFSServiceReply(
                success: inventoryError == nil, message: inventoryError,
                status: statusLocked())
        }
    }

    func performance() -> RotorFSServicePerformanceSnapshot {
        queue.sync { performanceLocked() }
    }

    func reloadShare(
        id: UUID, pauseToken: String? = nil
    ) -> RotorFSServiceReply {
        performShareReload(id: id, pauseToken: pauseToken)
    }

    private func performShareReload(
        id: UUID, pauseToken: String?
    ) -> RotorFSServiceReply {
        var mutated = false
        let initialReply = queue.sync {
            reloadShareLocked(
                id: id, pauseToken: pauseToken, mutated: &mutated)
        }
        guard initialReply.success else {
            guard mutated, pauseToken != nil,
                  queue.sync(execute: {
                      items[ItemKey(id: id, isShare: true)] != nil
                  }) else { return initialReply }
            queue.sync { stopShareFailClosedLocked(id: id) }
            let stopConfirmed = waitForShareToStop(id: id)
            return queue.sync {
                RotorFSServiceReply(
                    success: false,
                    message: stopConfirmed
                        ? initialReply.message
                        : (initialReply.message ??
                            "The maintenance reload failed.") +
                            " RotorFS could not confirm the affected share fully stopped; its runtime remains disabled.",
                    status: statusLocked())
            }
        }

        let deadline = DispatchTime.now() + transitionTimeout
        while DispatchTime.now() < deadline {
            if let reply = queue.sync(execute: {
                completedShareReloadReplyLocked(
                    id: id, pauseToken: pauseToken)
            }) {
                return reply
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if let reply = queue.sync(execute: {
            completedShareReloadReplyLocked(
                id: id, pauseToken: pauseToken)
        }) {
            return reply
        }

        queue.sync { stopShareFailClosedLocked(id: id) }
        let stopConfirmed = waitForShareToStop(id: id)
        return queue.sync {
            RotorFSServiceReply(
                success: false,
                message: stopConfirmed
                    ? "RotorFS could not confirm the replacement share was ready; the affected share remains stopped."
                    : "RotorFS could not confirm the replacement share was ready or fully stopped; its runtime remains disabled.",
                status: statusLocked())
        }
    }

    func reloadConnection(
        id: UUID, pauseToken: String? = nil
    ) -> RotorFSServiceReply {
        queue.sync { reloadConnectionLocked(id: id, pauseToken: pauseToken) }
    }

    func startShare(id: UUID) -> RotorFSServiceReply {
        queue.sync { setShareDesiredStateLocked(id: id, desired: true) }
    }

    func stopShare(id: UUID) -> RotorFSServiceReply {
        queue.sync { setShareDesiredStateLocked(id: id, desired: false) }
    }

    func pauseShare(id: UUID) -> RotorFSServiceReply {
        let initialReply = queue.sync { pauseLocked(id: id, share: true) }
        guard initialReply.success else { return initialReply }
        guard waitForShareToStop(id: id) else {
            queue.sync { stopShareFailClosedLocked(id: id) }
            let stopConfirmed = waitForShareToStop(id: id)
            return queue.sync {
                RotorFSServiceReply(
                    success: false,
                    message: stopConfirmed
                        ? "RotorFS stopped the affected share after its first confirmation timed out. Configuration was not changed."
                        : "RotorFS could not confirm the affected share fully stopped. Its runtime remains disabled and configuration was not changed.",
                    status: statusLocked())
            }
        }
        return queue.sync {
            RotorFSServiceReply(
                success: true, message: initialReply.message,
                status: statusLocked(), pauseToken: initialReply.pauseToken)
        }
    }

    func resumeShare(
        id: UUID, pauseToken: String
    ) -> RotorFSServiceReply {
        queue.sync {
            resumeLocked(id: id, share: true, pauseToken: pauseToken)
        }
    }

    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String
    ) -> RotorFSServiceReply {
        let initial = queue.sync {
            markShareConfigurationAmbiguousLocked(
                id: id, pauseToken: pauseToken, detail: detail)
        }
        guard initial.success else { return initial }
        let stopped = waitForShareToStop(id: id)
        return queue.sync {
            RotorFSServiceReply(
                success: stopped,
                message: stopped
                    ? detail
                    : detail + " RotorFS could not prove the affected share fully stopped.",
                status: statusLocked(), pauseToken: pauseToken)
        }
    }

    func startConnection(id: UUID) -> RotorFSServiceReply {
        queue.sync {
            if let managed = items[ItemKey(id: id, isShare: false)] {
                // The volume may already be gone; look before refusing.
                resolveConnectionMountAbsenceLocked(managed)
                if managed.connectionExactAbsenceRequired {
                    return RotorFSServiceReply(
                        success: false,
                        message: Self.reconnectFenceMessageLocked(managed),
                        status: statusLocked())
                }
                if case .connection(let connection) = managed.item,
                   connection.mounted, !managed.hasProcess {
                    return RotorFSServiceReply(
                        success: false,
                        message: Self.ejectFirstMessage(
                            name: managed.item.displayName),
                        status: statusLocked())
                }
                managed.interruption = nil
            }
            return setDesiredLocked(id: id, share: false, desired: true)
        }
    }

    /// Whether a Reconnect could start on a connection now, or the
    /// sentence saying why not.
    ///
    /// This is the one answer, and both the press and the row read it:
    /// `reconnectConnection` acts on it, and `statusLocked` stamps it
    /// onto every interruption it publishes, so a row can never offer a
    /// press this would refuse. A volume adopted by a replacement Agent
    /// is exactly that case — the restart adoption publishes it as present
    /// and mounted, and there is no session directory behind it, so the
    /// verb was always going to say eject.
    ///
    /// Two of the verb's checks are deliberately not here: the mount
    /// table, which no status may pay a syscall for on every poll, and
    /// the event id the press quotes, which is the press's own. Both are
    /// looked at inside the verb, after this.
    private enum ConnectionResumeReadiness {
        case ready(
            connection: RotorFSConnectionRecord,
            interruption: RotorFSConnectionInterruption,
            sessionDirectory: String)
        case refused(String)
    }

    private func connectionResumeReadinessLocked(
        _ managed: ManagedItem
    ) -> ConnectionResumeReadiness {
        let name = managed.item.displayName
        if managed.pauseToken != nil {
            return .refused(
                "\u{201C}\(name)\u{201D} is paused. Resume it before reconnecting.")
        }
        // A resume takes the connection runtime lease the interrupted
        // session still holds while it unwinds. Waiting a moment is the
        // answer, not a failure state.
        if managed.hasProcess {
            return .refused(Self.previousSessionStillEndingMessage(name: name))
        }
        guard case .connection(let connection) = managed.item else {
            return .refused("The saved item is not a connection.")
        }
        // With no volume there is nothing to resume; the folder opens the
        // way it opened the first time.
        guard connection.mounted else {
            return .refused(
                "\u{201C}\(name)\u{201D} is not connected, so there is nothing to reconnect. Click Connect to open it.")
        }
        // What a resume needs of the volume: an interruption that left the
        // exact mount standing, and the broker directory this Agent kept
        // for it. An `unproved` outcome, a mount left by an Agent that has
        // since restarted, and a session that stopped leaving the volume
        // behind all land here, and all end in the eject.
        guard let interruption = managed.interruption,
              interruption.mountOutcome == .exactPresent,
              let sessionDirectory = managed.connectionSessionDirectory,
              managed.connectionShardingPolicy != nil,
              managed.connectionResumeRefusedEventID != interruption.eventID
        else {
            return .refused(Self.reconnectNeedsEjectMessage(name: name))
        }
        guard let peer = trustedPeers?.first(where: {
            $0.id == connection.peerTrustID
        }) else {
            return .refused(
                "RotorFS could not read the pairing for \u{201C}\(name)\u{201D}. Reload RotorFS, then reconnect.")
        }
        // A press that races the revocation is answered by naming the way
        // back rather than the eject alone: with the epoch gone there is
        // no Connect either, and pairing with the Mac again is what has to
        // come first. The row says the same of itself.
        guard peer.state == .active else {
            let peerName = connection.cachedPeerName
            return .refused(peer.state == .revoking || peer.state == .revoked
                ? "\(peerName) is no longer paired with this Mac, so RotorFS cannot reconnect \u{201C}\(name)\u{201D}. Eject it in Finder; pairing with \(peerName) again makes its folders available."
                : "\(peerName) is not paired with this Mac right now, so RotorFS cannot reconnect \u{201C}\(name)\u{201D}.")
        }
        return .ready(
            connection: connection, interruption: interruption,
            sessionDirectory: sessionDirectory)
    }

    /// The same answer as a fact for the row to read.
    private func connectionIsResumableLocked(_ managed: ManagedItem) -> Bool {
        if case .ready = connectionResumeReadinessLocked(managed) {
            return true
        }
        return false
    }

    /// Why a dismiss must be refused, or nil when the warning is a
    /// warning and nothing else.
    ///
    /// An interruption is two things at once: the notice the row shows,
    /// and the record `reconnectConnection` acts on. A dismiss may take
    /// the first away and must never take the second, because a
    /// connection whose volume is still mounted has no other verb — no
    /// Reconnect, since the record the press quotes would be gone, and no
    /// Connect, since the volume is there — and the eject would become
    /// the only way back from a warning the person meant only to tidy
    /// away.
    ///
    /// So the notice stays for exactly as long as a press can still act
    /// on it: while a resume is ready, while one is already running, and
    /// while the only thing between the two is the interrupted session
    /// finishing its unwind, which is a moment's wait rather than an
    /// answer — the same moment `connectionResumeReadinessLocked` asks
    /// the user to wait through. Every other interruption dismisses: a
    /// volume that is gone, one RotorFS could not prove,
    /// one this Agent adopted with no broker directory behind it, one
    /// whose trust was revoked.
    ///
    /// The App withholds Dismiss from these same rows, so this is not the
    /// only guard. It is the one that holds for a client the App does not
    /// write — an older build, another caller of the service — which
    /// could otherwise strand a mounted volume with no verb at all.
    private func connectionInterruptionDismissalRefusalLocked(
        _ managed: ManagedItem
    ) -> String? {
        let name = managed.item.displayName
        if managed.connectionResumeInFlight {
            return "RotorFS is reconnecting \u{201C}\(name)\u{201D}. Wait for that to finish, then dismiss the warning if it is still there."
        }
        guard case .connection(let connection) = managed.item,
              connection.mounted,
              managed.interruption?.mountOutcome == .exactPresent,
              managed.connectionSessionDirectory != nil,
              connectionIsResumableLocked(managed) || managed.hasProcess
        else { return nil }
        return "\u{201C}\(name)\u{201D} can still be reconnected, so RotorFS keeps its interruption. Reconnect it, or eject it in Finder."
    }

    /// What a banner may honestly say about resuming, decided the instant
    /// the event lands rather than re-derived on every status the way the
    /// row's answer is.
    ///
    /// It is deliberately the durable half of the readiness answer alone:
    /// whether a broker session directory was kept to resume through. At
    /// this moment the interrupted session is usually still unwinding,
    /// which the full predicate reads as "wait a moment" and the reader
    /// would never see — a notification that told them to eject over that
    /// transient would be wrong by the time it was read. What is not
    /// transient is that nothing was kept for a volume this Agent adopted
    /// rather than mounted, and that volume is exactly the one a banner
    /// must not offer a press for.
    ///
    /// Whether RotorFS is trying again on its own is not transient in that
    /// way, so a banner a ladder held carries the live answer: it is what
    /// lets the banner say the attempts go on instead of sending the reader
    /// to press for them. A volume the Agent finds on a reload or a restart
    /// has no ladder, so its banner names the press.
    private static func interruptionForNotification(
        _ interruption: RotorFSConnectionInterruption,
        _ managed: ManagedItem, reconnectsAutomatically: Bool = false
    ) -> RotorFSConnectionInterruption {
        interruption.withResumable(
            interruption.mountOutcome == .exactPresent &&
                managed.connectionSessionDirectory != nil &&
                managed.connectionResumeRefusedEventID !=
                    interruption.eventID,
            reconnectsAutomatically: reconnectsAutomatically)
    }

    /// Posts the banner for `managed`'s interruption as it stands now.
    private func publishConnectionInterruptionLocked(
        _ managed: ManagedItem,
        interruption: RotorFSConnectionInterruption,
        connection: RotorFSConnectionRecord
    ) {
        connectionInterruptionPublisher(
            Self.interruptionForNotification(
                interruption, managed,
                reconnectsAutomatically:
                    connectionReconnectsAutomaticallyLocked(managed)),
            interruption.sessionAccess ?? connection.cachedAccess,
            interruptionTrustLocked(connection),
            Self.interruptionSubject(connection))
    }

    /// What a banner may honestly say about the way back to the folder,
    /// which is the trust when the epoch is gone: every verb the row
    /// could offer needs an active one, and the resume readiness a banner
    /// carries is the durable half alone, which cannot see a revocation.
    ///
    /// It is the same lookup the Reconnect refusal makes, against the
    /// same inventory, so the banner and the press cannot disagree about
    /// whether the trust is there. An inventory the Agent could not
    /// present leaves every connection reading as a trust that stands,
    /// because a trust RotorFS could not read is not one that was
    /// removed.
    private func interruptionTrustLocked(
        _ connection: RotorFSConnectionRecord
    ) -> RotorFSConnectionInterruptionTrust {
        guard let peer = trustedPeers?.first(where: {
            $0.id == connection.peerTrustID
        }), peer.state == .revoking || peer.state == .revoked else {
            return .standing
        }
        return .removed(peerName: connection.cachedPeerName)
    }

    /// What a banner names: the folder and the Mac as the saved
    /// connection has them where the event lands, and the trust that
    /// groups every banner from that Mac. It is read from the same
    /// connection the trust is read from, so the subtitle and the way back
    /// name one Mac.
    private static func interruptionSubject(
        _ connection: RotorFSConnectionRecord
    ) -> RotorFSConnectionInterruptionSubject {
        RotorFSConnectionInterruptionSubject(
            folderName: connection.cachedShareName,
            macName: connection.cachedPeerName,
            macTrustID: connection.peerTrustID)
    }

    /// Reconnect: the press that resumes an interrupted connection on the
    /// volume it left mounted, over whatever route is available now. The
    /// Agent's own automatic attempts start the same resume through
    /// `startResumeLocked`, so a press and an attempt are refused alike.
    ///
    /// Every precondition is checked here, on the supervisor queue, and
    /// answered with a sentence rather than left to fail inside a session
    /// the user would then have to read an error out of. The module
    /// enforces the same refusals a second time — the broker's peer-PID
    /// check, the trust epoch on `servePending`, the share name and write
    /// grant on the handshake — so this is the first line, not the only
    /// one.
    ///
    /// The preconditions a row could have known about in advance come
    /// from `connectionResumeReadinessLocked`, which is also what every
    /// published status carries, so the button and the refusal cannot
    /// drift apart.
    ///
    /// `eventID` is the interruption the row showed when the person
    /// pressed. A press that predates a newer interruption, or an eject,
    /// therefore acts on nothing.
    func reconnectConnection(id: UUID, eventID: UUID) -> RotorFSServiceReply {
        queue.sync {
            guard let managed = items[ItemKey(id: id, isShare: false)],
                  case .connection = managed.item else {
                return RotorFSServiceReply(
                    success: false,
                    message: "No saved connection with ID '\(id.uuidString.lowercased())' is configured.",
                    status: statusLocked())
            }
            if let refusal = startResumeLocked(managed, eventID: eventID) {
                return RotorFSServiceReply(
                    success: false, message: refusal,
                    status: statusLocked())
            }
            // A press is the person asking for the folder now: an
            // automatic reconnect waiting on its ladder starts over once
            // this attempt ends, and one the person withdrew by
            // disconnecting the Mac is theirs again.
            managed.automaticReconnectWithdrawn = false
            restartAutomaticReconnectLadderLocked(managed)
            return RotorFSServiceReply(
                success: true, message: nil, status: statusLocked())
        }
    }

    /// Upgrades a running connection to the fastest route its Mac has now:
    /// more Thunderbolt links, the cable instead of a network, Ethernet
    /// instead of Wi-Fi. The session hands its mounted volume over — what
    /// it admitted runs, its buffered writes go out, and what comes next
    /// waits — and a resume takes it over at once, choosing its route as
    /// any resume does, so an app sees a pause rather than an error. The
    /// reply comes once the volume has answered: refused, the connection
    /// stays on its route; handed over, the resume is on its way, and the
    /// connection's ready event says where it landed.
    func upgradeConnection(id: UUID) -> RotorFSServiceReply {
        let semaphore = DispatchSemaphore(value: 0)
        let result = RotorFSLockedBox<RotorFSServiceReply>()
        upgradeConnection(id: id) { reply in
            result.set(reply)
            semaphore.signal()
        }
        guard semaphore.wait(
            timeout: .now() +
                TLConnectionTimingPolicy.serviceReplyTimeoutSeconds
        ) == .success,
              let reply = result.value else {
            let snapshot = status()
            return RotorFSServiceReply(
                success: false,
                message: "RotorFS did not finish upgrading the folder's connection before the service deadline.",
                status: snapshot.status)
        }
        return reply
    }

    func upgradeConnection(
        id: UUID, completion: @escaping @Sendable (RotorFSServiceReply) -> Void
    ) {
        queue.async { [weak self] in
            self?.beginConnectionUpgradeLocked(id: id, completion: completion)
        }
    }

    private func beginConnectionUpgradeLocked(
        id: UUID, completion: @escaping @Sendable (RotorFSServiceReply) -> Void
    ) {
        guard let managed = items[ItemKey(id: id, isShare: false)],
              case .connection(let connection) = managed.item else {
            completion(RotorFSServiceReply(
                success: false,
                message: "No saved connection with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked()))
            return
        }
        if let refusal = connectionUpgradeRefusalLocked(
            managed, connection: connection) {
            completion(RotorFSServiceReply(
                success: false, message: refusal, status: statusLocked()))
            return
        }
        managed.connectionHandoverRequested = true
        managed.connectionHandoverCompletion = completion
        // A press counts as this change's upgrade, so a look that comes
        // due after it does not upgrade the connection a second time.
        managed.fasterLinkMovedGeneration = fasterLinkGeneration
        managed.hostedConnection?.handle?.requestHandover()
        RotorFSLog.connection.notice(
            "connection \(id.uuidString.lowercased(), privacy: .public) event=upgrade_requested")
    }

    /// Why a connection cannot be upgraded now, or nil. Only a running
    /// session over a mounted volume can hand it over, and only one the
    /// Agent could resume: the directory its mount names is known, the
    /// trust is active, and nothing else is upgrading or pausing it.
    private func connectionUpgradeRefusalLocked(
        _ managed: ManagedItem, connection: RotorFSConnectionRecord
    ) -> String? {
        let name = managed.item.displayName
        if managed.pauseToken != nil {
            return "\u{201C}\(name)\u{201D} is paused. Resume it before upgrading its connection."
        }
        if managed.connectionHandoverRequested {
            return "RotorFS is already upgrading the connection to \u{201C}\(name)\u{201D}."
        }
        guard connection.mounted, managed.state == .running,
              managed.interruption == nil,
              !managed.connectionResumeInFlight,
              managed.hostedConnection?.handle != nil else {
            return "\u{201C}\(name)\u{201D} is not connected right now, so there is no connection to upgrade."
        }
        guard managed.connectionSessionDirectory != nil,
              managed.connectionShardingPolicy != nil else {
            return "RotorFS cannot upgrade the connection to \u{201C}\(name)\u{201D} while the folder stays connected. Eject it in Finder, then connect again."
        }
        guard let peer = trustedPeers?.first(where: {
            $0.id == connection.peerTrustID
        }), peer.state == .active else {
            return "\(connection.cachedPeerName) is no longer paired with this Mac, so RotorFS cannot upgrade the connection to \u{201C}\(name)\u{201D}."
        }
        return nil
    }

    /// Answers the upgrade press still waiting on `managed`'s session, once.
    private func finishConnectionUpgradeLocked(
        _ managed: ManagedItem, refusal: String?
    ) {
        managed.connectionHandoverRequested = false
        guard let completion = managed.connectionHandoverCompletion else {
            return
        }
        managed.connectionHandoverCompletion = nil
        completion(RotorFSServiceReply(
            success: refusal == nil, message: refusal,
            status: statusLocked()))
    }

    /// Starts a resume of `managed` on the interruption `eventID` names,
    /// or returns the sentence that says why it cannot start. A press
    /// passes the interruption the row showed; an automatic attempt
    /// passes the one its ladder answers, so neither acts on a newer
    /// interruption than the one it was started for.
    private func startResumeLocked(
        _ managed: ManagedItem, eventID: UUID
    ) -> String? {
        let name = managed.item.displayName
        // The user may have ejected while the row still offered
        // Reconnect. Look before refusing, so the answer names what
        // is true now. It runs before the readiness answer because
        // that answer reads the presentation this settles, and it
        // costs a mount-table read only where something is fenced.
        if resolveConnectionMountAbsenceLocked(managed) {
            return "\u{201C}\(name)\u{201D} is not mounted, so there is nothing to reconnect. Click Connect to open it again."
        }
        let connection: RotorFSConnectionRecord
        let interruption: RotorFSConnectionInterruption
        let sessionDirectory: String
        switch connectionResumeReadinessLocked(managed) {
        case .refused(let message):
            return message
        case .ready(let readyConnection, let readyInterruption,
                    let readySessionDirectory):
            connection = readyConnection
            interruption = readyInterruption
            sessionDirectory = readySessionDirectory
        }
        // The volume itself, which the readiness answer deliberately
        // leaves out: a mount-table read on every status would cost a
        // syscall per poll, and the row's copy of it would be stale
        // by the time anyone pressed. The press looks for itself.
        guard case .present =
                connectionExactMountInspector(connection.id) else {
            return Self.reconnectNeedsEjectMessage(name: name)
        }
        guard interruption.eventID == eventID else {
            return "The interruption changed before Reconnect could start. Look at the folder again, then reconnect."
        }
        // The interruption stays visible for the whole attempt: a
        // resume that fails leaves the row exactly as the person
        // found it, and a Dismiss already on screen still matches.
        // Only the ready event takes it away.
        managed.desired = true
        managed.connectionFailureAwaitsExplicitRetry = false
        startHostedConnectionLocked(
            managed, resumingSessionDirectory: sessionDirectory)
        return nil
    }

    func stopConnection(id: UUID) -> RotorFSServiceReply {
        let semaphore = DispatchSemaphore(value: 0)
        let result = RotorFSLockedBox<RotorFSServiceReply>()
        stopConnection(id: id) { reply in
            result.set(reply)
            semaphore.signal()
        }
        guard semaphore.wait(
            timeout: .now() +
                TLConnectionTimingPolicy.serviceReplyTimeoutSeconds
        ) == .success,
              let reply = result.value else {
            let snapshot = status()
            return RotorFSServiceReply(
                success: false,
                message: "RotorFS did not complete the Stop request before the service deadline.",
                status: snapshot.status)
        }
        return reply
    }

    func stopConnection(
        id: UUID, completion: @escaping RotorFSConnectionStopCompletion
    ) {
        queue.async { [weak self] in
            self?.beginRequestedConnectionStopLocked(
                id: id, completion: completion)
        }
    }

    func dismissConnectionInterruption(
        connectionID: UUID, eventID: UUID
    ) -> RotorFSServiceReply {
        queue.sync {
            guard let managed = items[
                ItemKey(id: connectionID, isShare: false)
            ] else {
                return RotorFSServiceReply(
                    success: false,
                    message: "No saved connection with ID '\(connectionID.uuidString.lowercased())' is configured.",
                    status: statusLocked())
            }
            guard let interruption = managed.interruption else {
                return RotorFSServiceReply(
                    success: true, message: nil, status: statusLocked())
            }
            guard interruption.eventID == eventID else {
                return RotorFSServiceReply(
                    success: false,
                    message: "The interruption warning changed before it could be dismissed.",
                    status: statusLocked())
            }
            if let refusal =
                connectionInterruptionDismissalRefusalLocked(managed) {
                return RotorFSServiceReply(
                    success: false, message: refusal,
                    status: statusLocked())
            }
            managed.interruption = nil
            return RotorFSServiceReply(
                success: true, message: nil, status: statusLocked())
        }
    }

    func pauseConnection(id: UUID) -> RotorFSServiceReply {
        let initialReply = queue.sync { pauseLocked(id: id, share: false) }
        guard initialReply.success else { return initialReply }
        let deadline = DispatchTime.now() + transitionTimeout
        while DispatchTime.now() < deadline {
            if queue.sync(execute: { connectionIsStoppedLocked(id: id) }) {
                return initialReply
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return queue.sync {
            guard connectionIsStoppedLocked(id: id) else {
                if let managed = items[ItemKey(id: id, isShare: false)],
                   managed.pauseToken == initialReply.pauseToken {
                    // Release only the exact token this call issued; a
                    // newer owner's pause must never be destroyed by a
                    // stale timeout.
                    managed.pauseToken = nil
                }
                return RotorFSServiceReply(
                    success: false,
                    message: "RotorFS could not confirm the paused connection fully stopped; the pause was released.",
                    status: statusLocked())
            }
            return initialReply
        }
    }

    func resumeConnection(
        id: UUID, pauseToken: String
    ) -> RotorFSServiceReply {
        queue.sync {
            resumeLocked(id: id, share: false, pauseToken: pauseToken)
        }
    }

    func disconnectPeer(trustID: UUID) -> RotorFSServiceReply {
        performPeerOperation(trustID: trustID, mode: .disconnect)
    }

    func reconcilePeerTrust(trustID: UUID) -> RotorFSServiceReply {
        performPeerOperation(trustID: trustID, mode: .reconcile)
    }

    func revokePeerRuntime(trustID: UUID) -> RotorFSServiceReply {
        performPeerOperation(trustID: trustID, mode: .revoke)
    }

    /// The exact unanswered trust request for a notification, with this
    /// Mac's canonical fingerprint so the banner can carry the pairing
    /// code the two people compare. The fingerprint comes from the cached
    /// identity when the presentation reload has one, else from one
    /// bounded inventory call under the queue. It is `nil`, not an error,
    /// when neither yields one: the request is worth announcing without
    /// the code, since the App shows it beside the decision anyway.
    ///
    /// Every publication asks again, and only a request still waiting on
    /// this Mac passes: a request answered, withdrawn, or expired between
    /// the arrival and a deferred banner's look posts nothing.
    func validatedPendingTrustRequestForNotification(
        trustID: UUID
    ) throws -> (peer: RotorFSTrustedPeer, localFingerprint: String?) {
        try queue.sync {
            guard inventoryError == nil else {
                throw RotorFSServiceSupervisorError.unavailable(
                    inventoryUnavailableSentenceLocked())
            }
            let peers = try inventory("peer list") {
                try $0.listTrustedPeers()
            }
            trustedPeers = peers
            let matches = peers.filter { $0.id == trustID }
            guard matches.count == 1, let peer = matches.first,
                  peer.state == .prepared,
                  peer.pendingApproval == .awaitingLocalApproval,
                  peer.activatedAt == nil, peer.revokedAt == nil,
                  let normalized = Self.normalizedFingerprint(
                    peer.fingerprint),
                  normalized == peer.fingerprint else {
                throw RotorFSServiceSupervisorError.unavailable(
                    "The RotorFS inventory did not return one exact unanswered trust request for \(trustID.uuidString.lowercased()).")
            }
            let displayName = peer.displayName.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard displayName == peer.displayName, !displayName.isEmpty,
                  displayName.utf8.count <=
                    RotorFSPeerControlConstants.maximumNameBytes,
                  displayName.unicodeScalars.allSatisfy({
                    !CharacterSet.controlCharacters.contains($0)
                  }) else {
                throw RotorFSServiceSupervisorError.unavailable(
                    "The RotorFS inventory returned an invalid display name for peer \(trustID.uuidString.lowercased()).")
            }
            // The presentation reload already caches this Mac's identity;
            // reading it again would hold the queue for a second inventory
            // timeout. One live read only when the cache is empty.
            var localFingerprint = identity?.fingerprint.flatMap(
                Self.normalizedFingerprint)
            if localFingerprint == nil {
                do {
                    localFingerprint = try inventory("identity") {
                        try $0.identityStatus()
                    }.fingerprint.flatMap(Self.normalizedFingerprint)
                } catch {
                    RotorFSLog.agent.notice(
                        "The trust notification carries no pairing code: \(error.localizedDescription, privacy: .private)")
                }
            }
            return (peer: peer, localFingerprint: localFingerprint)
        }
    }

    private func performPeerOperation(
        trustID: UUID, mode: PeerOperationMode
    ) -> RotorFSServiceReply {
        let plan: PeerOperationPlan
        do {
            plan = try queue.sync {
                try preparePeerOperationLocked(
                    trustID: trustID, mode: mode)
            }
        } catch {
            return queue.sync {
                RotorFSServiceReply(
                    success: false, message: error.localizedDescription,
                    status: statusLocked())
            }
        }

        peerOperationTestInterleave?()
        let outboundStopped = plan.connectionIDs.isEmpty ||
            waitForPeerConnectionsToStop(plan.connectionIDs)
        let actionResult = queue.sync {
            applyPeerRuntimeActionLocked(
                plan.action, peer: plan.peer,
                rdmaDevice: plan.rdmaDevice,
                removalGeneration: plan.removalGeneration)
        }
        let stoppedShares = actionResult.sharesRequiringStopProof.filter {
            waitForShareToStop(id: $0)
        }
        return queue.sync {
            let failedConnections = plan.connectionIDs.filter {
                !connectionDataPathIsStoppedLocked(id: $0)
            }
            let unprovedShares =
                actionResult.sharesRequiringStopProof.subtracting(stoppedShares)
            let containmentComplete = outboundStopped &&
                failedConnections.isEmpty &&
                unprovedShares.isEmpty &&
                actionResult.unmanagedRuntimeUncertain.isEmpty
            // A stopped share proves removal/disconnect containment, but it
            // does not prove that an active trust was added to that runtime.
            // Activation reconciliation must report incomplete so its durable
            // owner retries the exact epoch.
            let success = containmentComplete &&
                (mode != .reconcile || actionResult.failures.isEmpty)
            var failures: [String] = []
            if !failedConnections.isEmpty {
                failures.append(
                    "could not confirm \(failedConnections.count) outbound connection session(s) ended")
            }
            // Containment is the session's death, but the volume it
            // mounted outlives it, and only the user can take that out of
            // Finder. Say so rather than leaving the reply bare, because
            // the volume is now unreachable.
            let mountedAfterStop = plan.connectionIDs.filter { id in
                guard let managed = items[ItemKey(id: id, isShare: false)],
                      case .connection(let connection) = managed.item
                else { return false }
                return connection.mounted
            }
            failures.append(contentsOf: actionResult.failures)
            if !unprovedShares.isEmpty {
                failures.append(
                    "could not prove \(unprovedShares.count) affected share(s) stopped")
            }
            if !actionResult.unmanagedRuntimeUncertain.isEmpty {
                failures.append(
                    "could not prove \(actionResult.unmanagedRuntimeUncertain.count) unmanaged share runtime(s) absent")
            }
            let operation: String
            switch mode {
            case .disconnect:
                operation = "Disconnected peer trust \(trustID.uuidString.lowercased()) without changing saved trust"
            case .reconcile:
                operation = "Reconciled peer trust \(trustID.uuidString.lowercased())"
            case .revoke:
                operation = "Removed peer trust \(trustID.uuidString.lowercased()) from every local runtime"
            }
            let strandedVolumes: String
            switch mountedAfterStop.count {
            case 0: strandedVolumes = ""
            case 1:
                strandedVolumes =
                    " 1 volume is still mounted and now unreachable; eject it in Finder."
            default:
                strandedVolumes =
                    " \(mountedAfterStop.count) volumes are still mounted and now unreachable; eject them in Finder."
            }
            // The stranded volumes matter most when something else also
            // went wrong, so the instruction rides every branch.
            let message: String
            if failures.isEmpty {
                message = operation + "." + strandedVolumes
            } else if success {
                message = operation + " fail closed: " +
                    failures.joined(separator: "; ") + "." + strandedVolumes
            } else {
                message = operation + " is incomplete: " +
                    failures.joined(separator: "; ") + "." + strandedVolumes
            }
            return RotorFSServiceReply(
                success: success, message: message,
                status: statusLocked())
        }
    }

    private func preparePeerOperationLocked(
        trustID: UUID, mode: PeerOperationMode
    ) throws -> PeerOperationPlan {
        guard inventoryError == nil else {
            throw RotorFSServiceSupervisorError.unavailable(
                inventoryUnavailableSentenceLocked())
        }
        let peers = try inventory("peer list") { try $0.listTrustedPeers() }
        trustedPeers = peers
        let matches = peers.filter { $0.id == trustID }
        guard matches.count == 1, let peer = matches.first,
              let normalized = Self.normalizedFingerprint(peer.fingerprint),
              normalized == peer.fingerprint else {
            throw RotorFSServiceSupervisorError.unavailable(
                "The RotorFS inventory did not return one exact trusted peer for \(trustID.uuidString.lowercased()).")
        }

        let action: PeerRuntimeAction
        if mode == .disconnect {
            action = .disconnect
        } else if mode == .revoke {
            guard peer.state == .revoking || peer.state == .revoked else {
                throw RotorFSServiceSupervisorError.unavailable(
                    "Peer trust \(trustID.uuidString.lowercased()) is not revoking.")
            }
            action = .remove
        } else {
            switch peer.state {
            case .active:
                action = .add
            case .revoking, .revoked:
                action = .remove
            case .prepared, .activePendingConfirmation:
                throw RotorFSServiceSupervisorError.unavailable(
                    "Peer trust \(trustID.uuidString.lowercased()) is not in an active or revoking state that can be reconciled.")
            }
        }

        let rdmaDevice = try Self.currentRDMADevice(for: peer)
        // A runtime removal permanently invalidates every earlier add
        // plan for the same trust; a stale add can never re-authorize a
        // peer that a removal already took out of the runtime.
        if action == .remove {
            peerRuntimeRemovalGenerations[trustID, default: 0] += 1
        }
        var connectionIDs: Set<UUID> = []
        if action != .add {
            for managed in items.values {
                guard case .connection(let connection) = managed.item,
                      connection.peerTrustID == trustID else { continue }
                connectionIDs.insert(connection.id)
                if action == .remove, !managed.hasProcess {
                    // The epoch that authenticated this connection is
                    // gone, so nothing may resume it: let its broker
                    // directory go with the trust. A session that is
                    // still running owns the directory it mounted
                    // through — the volume is being served through the
                    // socket inside it — so the name is left to the stop
                    // below, which ends that session and reports where
                    // its volume stands; the release then happens where
                    // that report is handled.
                    Self.releaseRetainedSessionDirectoryLocked(managed)
                }
                // The person disconnected this Mac, or its trust is going:
                // nothing reconnects these folders on its own, including
                // from an interruption the stopping session has yet to
                // report. A banner a ladder held is not news after a
                // disconnect the person asked for, but a trust going away
                // is, and the banner is what says the folder is now theirs
                // to eject.
                managed.automaticReconnectWithdrawn = true
                if action == .remove {
                    publishHeldInterruptionLocked(managed)
                }
                managed.automaticReconnect = nil
                managed.desired = false
                managed.pauseToken = nil
                managed.restartPending = false
                managed.retryPending = false
                managed.retryAttempt = 0
                managed.restartFailureStops = false
                stopLocked(managed)
            }
        }
        return PeerOperationPlan(
            peer: peer, action: action, rdmaDevice: rdmaDevice,
            connectionIDs: connectionIDs,
            removalGeneration:
                peerRuntimeRemovalGenerations[trustID, default: 0])
    }

    private static func currentRDMADevice(
        for peer: RotorFSTrustedPeer
    ) throws -> String? {
        let route = peer.routeHints.filter {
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
        }.first
        guard let device = route?.rdmaDevice else { return nil }
        guard device.utf8.count < 64,
              device.range(
                of: #"^[A-Za-z0-9_]+$"#,
                options: .regularExpression) != nil else {
            throw RotorFSServiceSupervisorError.unavailable(
                "The RotorFS inventory returned an invalid RDMA device for peer \(peer.id.uuidString.lowercased()).")
        }
        return device
    }

    private func waitForPeerConnectionsToStop(_ ids: Set<UUID>) -> Bool {
#if ROTORFS_SERVICE_TESTING
        let timeout = peerConnectionStopTimeoutOverride ??
            Self.peerConnectionStopTimeout
#else
        let timeout = Self.peerConnectionStopTimeout
#endif
        let deadline = DispatchTime.now() + timeout
        while DispatchTime.now() < deadline {
            if queue.sync(execute: {
                ids.allSatisfy { connectionDataPathIsStoppedLocked(id: $0) }
            }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return queue.sync {
            ids.allSatisfy { connectionDataPathIsStoppedLocked(id: $0) }
        }
    }

    /// Containment for an outbound connection is the death of its session:
    /// the relay lives in that process, so its exit severs the data path.
    /// A surviving volume is a reconnect fence, not an uncontained peer —
    /// a sandboxed RotorFS cannot take it out of the mount table, and the
    /// user's eject is what does. Holding a revoke open until the volume
    /// goes away would leave the trust epoch un-revoked and the remote
    /// peer un-notified for as long as the user leaves Finder alone.
    private func connectionDataPathIsStoppedLocked(id: UUID) -> Bool {
        guard let managed = items[ItemKey(id: id, isShare: false)] else {
            return true
        }
        return !managed.hasProcess
    }

    private func connectionIsStoppedLocked(id: UUID) -> Bool {
        guard let managed = items[ItemKey(id: id, isShare: false)],
              case .connection(let connection) = managed.item else {
            return true
        }
        return !managed.connectionExactAbsenceRequired &&
            !managed.hasProcess && !connection.mounted &&
            managed.state == .stopped
    }

    private func applyPeerRuntimeActionLocked(
        _ action: PeerRuntimeAction, peer: RotorFSTrustedPeer,
        rdmaDevice: String?, removalGeneration: Int
    ) -> PeerRuntimeActionResult {
        var actionResult = PeerRuntimeActionResult()
        if action == .add,
           peerRuntimeRemovalGenerations[peer.id, default: 0] !=
               removalGeneration {
            actionResult.failures.append(
                "skipped adding peer \(peer.id.uuidString.lowercased()) because a runtime removal intervened")
            return actionResult
        }
        let shares = items.values.filter { $0.item.isShare }.sorted {
            $0.item.id.uuidString < $1.item.id.uuidString
        }
        for managed in shares {
            guard managed.hasProcess else {
                guard action == .remove else { continue }
                do {
                    let shareID = managed.item.id
                    try inventory("share probe-stopped") {
                        try $0.probeShareStopped(id: shareID)
                    }
                } catch {
                    actionResult.unmanagedRuntimeUncertain.insert(
                        managed.item.id)
                    actionResult.failures.append(
                        "share \(managed.item.id.uuidString.lowercased()) might have an unmanaged runtime owner")
                }
                continue
            }
            guard managed.state == .running, managed.processIsRunning,
                  let input = managed.controlWriter,
                  let coordinator = managed.controlCoordinator else {
                if action == .add {
                    // Not adding is already fail-closed: the peer stays
                    // denied and the activation owner retries. A share
                    // that is still starting reads its allowlist from
                    // durable state at launch, so it must not be stopped.
                    actionResult.failures.append(
                        "share \(managed.item.id.uuidString.lowercased()) is not ready for the peer add; reconciliation will retry")
                    continue
                }
                failClosedStopShareLocked(
                    managed,
                    detail: "The peer \(action.verb) operation could not use the live share control channel.")
                actionResult.failures.append(
                    "stopped share \(managed.item.id.uuidString.lowercased()) because its control channel was unavailable")
                actionResult.sharesRequiringStopProof.insert(managed.item.id)
                continue
            }

            let requestID = UUID()
            let request = RotorFSShareControlWire.request(
                requestID: requestID, shareID: managed.item.id,
                trustID: peer.id, fingerprint: peer.fingerprint,
                rdmaDevice: rdmaDevice, command: action.command)
            guard let request,
                  coordinator.begin(
                    requestID: requestID, shareID: managed.item.id,
                    trustID: peer.id, fingerprint: peer.fingerprint,
                    expectedCommand: action.command) else {
                if action == .add {
                    actionResult.failures.append(
                        "share \(managed.item.id.uuidString.lowercased()) did not admit the peer add request; reconciliation will retry")
                    continue
                }
                failClosedStopShareLocked(
                    managed,
                    detail: "The peer \(action.verb) request could not be encoded or admitted.")
                actionResult.failures.append(
                    "stopped share \(managed.item.id.uuidString.lowercased()) because its control request was not admitted")
                actionResult.sharesRequiringStopProof.insert(managed.item.id)
                continue
            }
            do {
                // The supervisor queue owns this send; a wedged share
                // process that stops reading must produce a bounded
                // control failure, never a blocked queue.
                try RotorFSNonblockingChannelWrite.writeSingleNonblocking(
                    request, to: input.fileDescriptor,
                    failure: "The share process is not reading its control channel.")
            } catch {
                coordinator.cancel(
                    message: "The peer control request could not be written: \(error.localizedDescription)")
            }

#if ROTORFS_SERVICE_TESTING
            let controlTimeout =
                peerControlExpiredShareTestID == managed.item.id ? 0 :
                    peerControlTimeoutOverride ?? Self.peerControlTimeout
#else
            let controlTimeout = Self.peerControlTimeout
#endif
            let deadline = Date(timeIntervalSinceNow: controlTimeout)
            let remaining = max(0, deadline.timeIntervalSinceNow)
            guard let controlResult = coordinator.wait(timeout: remaining) else {
                if action == .add {
                    actionResult.failures.append(
                        "share \(managed.item.id.uuidString.lowercased()) timed out confirming the peer add; reconciliation will retry")
                    continue
                }
                failClosedStopShareLocked(
                    managed,
                    detail: "The peer \(action.verb) confirmation timed out.")
                actionResult.failures.append(
                    "stopped share \(managed.item.id.uuidString.lowercased()) after a control timeout")
                actionResult.sharesRequiringStopProof.insert(managed.item.id)
                continue
            }
            guard controlResult.success || action.confirmsDesiredAbsence(
                code: controlResult.code) else {
                if action == .add {
                    actionResult.failures.append(
                        "share \(managed.item.id.uuidString.lowercased()) rejected the peer add (\(controlResult.code ?? "unknown")); reconciliation will retry")
                    continue
                }
                failClosedStopShareLocked(
                    managed,
                    detail: controlResult.message ??
                        "The share server rejected the peer \(action.verb) request.")
                actionResult.failures.append(
                    "stopped share \(managed.item.id.uuidString.lowercased()) after control failure \(controlResult.code ?? "unknown")")
                actionResult.sharesRequiringStopProof.insert(managed.item.id)
                continue
            }
            if action != .add {
                managed.runtimeSessions?.removeAll { $0.trustID == peer.id }
            }
            managed.runtimeSessionError = nil
        }
        return actionResult
    }

    private func failClosedStopShareLocked(
        _ managed: ManagedItem, detail: String
    ) {
        managed.desired = false
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.runtimeSessionError = detail
        stopLocked(managed)
    }

    private func recordReloadReplyLocked(
        _ reply: RotorFSServiceReply
    ) -> RotorFSServiceReply {
        activeReloadPass?.reply = reply
        return reply
    }

    /// A replaced Agent's one question, asked and acted on in one step on
    /// the supervisor queue: is anything in use? Nothing is when no local
    /// connection is mounted, fenced, starting, running or stopping; this
    /// user's mount table, which must be readable, holds no RotorFS volume;
    /// no other Mac holds a session on a shared folder; and no runtime
    /// launch or stop, share access change, reload, reset, trust verb or
    /// inventory operation is in flight. An inventory operation is one of
    /// the App's configuration verbs, or a read or write of the Agent's own
    /// that outlived the deadline its caller waited for; either may be
    /// writing the configuration, and the orderly stop does not wait for
    /// the inventory queue. A share that is only listening is not in use:
    /// the relaunched Agent starts every share the configuration says is
    /// on. Neither is a trust request waiting for the person here, which
    /// lives in the configuration and is answered through the relaunched
    /// Agent; an exchange on peer control is drained by the orderly stop,
    /// and its durable transaction finishes at the next start.
    ///
    /// With `ignoringOther`, which the monitor asks for once nothing but
    /// what the census counts as other has held the Agent for its grace
    /// period, only local volumes, sessions from other Macs, and
    /// operations whose caller still waits for them keep it. The rest is
    /// what a client verb or a share restart would have cleared, or an
    /// operation that outlived the deadline its caller waited for, and the
    /// orderly stop ends it as at logout. An operation admitted just
    /// before the grace ran out is still waited for, until it answers or
    /// its own deadline passes, so the exit cannot cut it short.
    ///
    /// When nothing is in use, the same step closes the Agent: every
    /// runtime start checks `shuttingDown` on this queue, so none can begin
    /// after the proof, and new trust verbs, configuration verbs and resets
    /// are refused. The share servers are asked to stop here too, rather
    /// than at the orderly stop that follows, which keeps the one window
    /// this cannot close as short as it can be. The census sees a client
    /// from another Mac only once its share server reports
    /// `session_connected`, which comes after the TLS handshake, the hello,
    /// the session's setup and the RDMA route exchange and proof: normally
    /// milliseconds, bounded only by those steps' 10 s control-phase
    /// deadlines. A client part-way through connecting when the census
    /// runs, and one that arrives in the up to 250 ms before the server's
    /// accept loop sees the stop, is ended by the stop, as at logout or any
    /// launchd stop, and that Mac connects again to the relaunched Agent.
    /// Counting clients admitted but not yet reported would take new
    /// reports from both the TLS listener and the share server and would
    /// still leave the accept poll open, so the window is bounded, not
    /// closed.
    func closeForRetirementIfIdle(
        ignoringOther: Bool = false,
        mountTable: () -> TLMountTable = TLMountSafety.mountTable,
        isThisUsersVolume: (TLMountRecord) -> Bool =
            TLProductStore.isThisUsersVolume
    ) -> RotorFSAgentRetirementAdmission {
        queue.sync {
            guard !shuttingDown else { return .stopping }
            // A volume can leave the mount table with no session alive to
            // report it, as `status()` knows: a fenced connection whose
            // volume is gone stops counting here.
            for managed in Array(items.values) where !managed.item.isShare {
                resolveConnectionMountAbsenceLocked(managed)
            }
            var census = RotorFSAgentRetirementCensus()
            var localConnections = Set<UUID>()
            for managed in items.values {
                // A pause is a share access change part-way through.
                if managed.pauseToken != nil { census.other += 1 }
                switch managed.item {
                case .share:
                    guard managed.hasProcess else { continue }
                    census.inboundSessions += managed.runtimeSessions?.count ?? 0
                    // A launch or stop in flight, or sessions this Agent
                    // cannot vouch for, are not a share that only listens.
                    if managed.state != .running ||
                        managed.runtimeSessions == nil ||
                        managed.runtimeSessionError != nil {
                        census.other += 1
                    }
                case .connection(let connection):
                    if managed.hasProcess || managed.state == .starting ||
                        managed.state == .running ||
                        managed.state == .stopping || connection.mounted ||
                        managed.connectionExactAbsenceRequired ||
                        managed.connectionSessionDirectory != nil ||
                        managed.connectionResumeInFlight {
                        localConnections.insert(connection.id)
                    }
                }
            }
            switch mountTable() {
            case .unavailable:
                census.other += 1
            case .records(let records):
                for record in records where isThisUsersVolume(record) {
                    if let connectionID = record.connectionID {
                        localConnections.insert(connectionID)
                    } else {
                        census.localVolumes += 1
                    }
                }
            }
            census.localVolumes += localConnections.count
            if activeReloadPass != nil { census.other += 1 }
            if configurationResetInFlight { census.other += 1 }
            verbsAdmission.lock()
            census.other += verbsActive
            let idle = ignoringOther
                ? census.localVolumes == 0 && census.inboundSessions == 0 &&
                    verbsAwaited == 0
                : census.isIdle
            guard idle else {
                verbsAdmission.unlock()
                return .busy(census)
            }
            verbsStop.set()
            verbsAdmission.unlock()
            shuttingDown = true
            portNoticeStop.set()
            for managed in items.values {
                managed.hostedShare?.handle?.requestStop()
            }
            return .closed
        }
    }

    func shutdown() {
        RotorFSLog.agent.notice(
            "RotorFS per-user service agent is shutting down; stopping the hosted runtimes")
        let (peerHandle, shareLaunches, connectionLaunches):
            (RotorFSHostedPeerControlHandle?,
             [HostedLaunchGate<RotorFSHostedShareHandle>],
             [HostedLaunchGate<RotorFSHostedConnectionHandle>]) = queue.sync {
            shuttingDown = true
            portNoticeStop.set()
            interfaceChangeWatcher?.cancel()
            interfaceChangeWatcher = nil
            let peerHandle = peerControlHandle
            stopPeerControlLocked()
            for managed in items.values {
                // The mount URL names this Agent's pid, so no later Agent
                // can resume what this one leaves mounted; the module's
                // peer-PID check would refuse it. A directory this Agent
                // is holding for a session that has already ended goes
                // with the process that owned it, and the volume is the
                // user's to eject. One a running session is still serving
                // through is that session's to remove as it ends, which
                // the stop below asks it to do: taking the socket path
                // out from under a volume that is still mounted is not
                // this Agent's to do while its session lives.
                if !managed.hasProcess {
                    Self.releaseRetainedSessionDirectoryLocked(managed)
                }
                managed.desired = false
                managed.pauseToken = nil
                stopLocked(managed)
            }
            return (
                peerHandle,
                items.values.compactMap { $0.hostedShare?.launch },
                items.values.compactMap { $0.hostedConnection?.launch })
        }
        // A launch still in flight has no handle on its item yet, so the
        // stop above could not reach it; its gate reports the runtime as
        // soon as the launcher returns, and the stop request is repeated
        // here for every runtime before its exit is awaited.
        for launch in shareLaunches {
            guard let handle = launch.waitForHandle(
                until: .now() + .seconds(1)) else { continue }
            handle.requestStop()
            _ = handle.waitForExit(until: .now() + .seconds(1))
        }
        // The sessions share one budget so a stuck one cannot hold the
        // Agent past launchd's exit timeout. None of them unmounts: a
        // volume left mounted waits for its eject in Finder.
#if ROTORFS_SERVICE_TESTING
        let connectionBudget = hostedConnectionShutdownBudgetOverride ??
            Self.hostedConnectionShutdownBudget
#else
        let connectionBudget = Self.hostedConnectionShutdownBudget
#endif
        let connectionDeadline = DispatchTime.now() + connectionBudget
        for launch in connectionLaunches {
            guard let handle = launch.waitForHandle(
                until: connectionDeadline) else { continue }
            handle.requestStop()
            _ = handle.waitForExit(until: connectionDeadline)
        }
        // The hosted peer-control server polls its stop flag once a
        // second and reports its exit only after its sessions and
        // maintenance pass returned; its stop was requested with the
        // connections', so the same deadline covers it, and a server
        // still draining past it stays owned, its exit reported to the
        // queue when it ends. An exit seen here is joined here too, so
        // the thread is owned even if the queue never drains.
        if let peerHandle,
           peerHandle.waitForExit(until: connectionDeadline) {
            _ = peerHandle.finish()
        }
        // A trust verb still running stops at its next checkpoint, but
        // the checkpoints that reconcile a remote commit or resolution do
        // not throw, and a recovery may walk every stored route; the
        // process joins them, so no peer is left committed against local
        // state that has not caught up. launchd's exit timeout is the
        // outer bound, and a reconciliation it interrupts is completed by
        // activation recovery at the next start. The App's configuration
        // verbs are refused from here on too; one already running is not
        // waited for, as no inventory operation is, but a retirement
        // closes the Agent only once none is left, or, past its grace,
        // once none has a caller still waiting for it.
        verbsAdmission.lock()
        verbsStop.set()
        verbsAdmission.unlock()
        trustVerbsInFlight.wait()
    }

    private func reloadLocked() -> RotorFSServiceReply {
        let reply: RotorFSServiceReply
        do {
            let shares = try inventory("share list") { try $0.listShares() }
            let connections = try inventory("connection list") {
                try $0.listConnections()
            }
            inventoryError = nil
            configurationProblem = nil
            let restartAdoptions = reconcileLocked(
                Array(shares.map(Item.share)) +
                    Array(connections.map(Item.connection)))
            let recoveringShareCount = restartStaleSharesLocked()
            reloadPresentationLocked()
            // The restart notice names the trust each volume was mounted
            // under, and the first pass has no peer list until the
            // presentation pass above loads it: a revoked Mac's notice
            // must not tell the reader to connect again.
            publishRestartAdoptionsLocked(restartAdoptions)
            let recoveryDetail = recoveringShareCount == 0
                ? ""
                : " Restarting \(recoveringShareCount) share(s) to rebuild authenticated session state."
            reply = RotorFSServiceReply(
                success: true,
                message: "Reloaded \(shares.count) share(s) and \(connections.count) saved connection(s)." +
                    recoveryDetail,
                status: statusLocked())
        } catch {
            RotorFSLog.agent.error(
                "Configuration inventory failed: \(error.localizedDescription, privacy: .private)")
            // The configuration is asked about directly when the store
            // refused what it read: a damaged file is a damaged file
            // however that refusal named it, and a failure the file does
            // not explain answers nil and keeps its own text. A timeout, a
            // lock or a read the system refused is not the file's, and
            // asking again would only queue behind it on the inventory
            // queue and hold this reload for a second deadline.
            let problem = Self.mayBeConfigurationProblem(error)
                ? try? inventory("configuration check") {
                    $0.configurationProblem()
                }
                : nil
            configurationProblem = problem
            let sentence = problem.map(Self.configurationProblemSentence)
                ?? error.localizedDescription
            inventoryError = sentence
            reply = RotorFSServiceReply(
                success: false, message: sentence, status: statusLocked())
        }
        return recordReloadReplyLocked(reply)
    }

    /// Whether `error` is the store's refusal of what it read, which only
    /// the file can explain; anything else is never a reason to reset.
    private static func mayBeConfigurationProblem(_ error: Error) -> Bool {
        guard let refusal = error as? TLProductError else { return false }
        switch refusal {
        case .system, .busy: return false
        default: return true
        }
    }

    /// What the App shows for a configuration nothing can read: the
    /// catalog's sentence and its recovery, which names Reset RotorFS….
    /// The store's own detail stays in the log above.
    private static func configurationProblemSentence(
        _ problem: RotorFSConfigurationProblem
    ) -> String {
        let entry = configurationProblemEntry(problem)
        return "\(entry.message) \(entry.recovery)"
    }

    private static func configurationProblemEntry(
        _ problem: RotorFSConfigurationProblem
    ) -> RotorFSReportCode {
        switch problem {
        case .unreadable: return .rfs367
        case .newerVersion: return .rfs368
        }
    }

    /// Every verb that reads or writes the configuration waits for an
    /// inventory the last reload read. Until then it is refused in the
    /// App's words: a configuration nothing can read says so, with the
    /// reset as its remedy, and any other failure asks for the moment the
    /// App's own polling takes to read the Agent again — the App has no
    /// Refresh.
    private func inventoryGateRefusal(step: String) -> RotorFSCommandError? {
        queue.sync {
            guard inventoryError != nil else { return nil }
            let entry = inventoryUnavailableEntryLocked()
            return RotorFSCommandError(
                code: "inventory_unavailable", step: step,
                message: entry.message, recovery: entry.recovery)
        }
    }

    private func inventoryUnavailableEntryLocked() -> RotorFSReportCode {
        configurationProblem.map(Self.configurationProblemEntry) ?? .rfs374
    }

    /// The same refusal as one line, for the lifecycle verbs, whose reply
    /// carries a message and no recovery of its own.
    private func inventoryUnavailableSentenceLocked() -> String {
        let entry = inventoryUnavailableEntryLocked()
        return "\(entry.message) \(entry.recovery)"
    }

    private func restartStaleSharesLocked() -> Int {
        let staleShares = items.values.filter { managed in
            managed.item.isShare && managed.desired &&
                managed.pauseToken == nil &&
                managed.runtimeSessionError != nil &&
                managed.processIsRunning &&
                !managed.restartPending
        }
        for managed in staleShares {
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.restartPending = true
            stopLocked(managed)
        }
        return staleShares.count
    }

    private func reloadPresentationLocked() {
        var errors: [String] = []
        do {
            identity = try inventory("identity status") {
                try $0.identityStatus()
            }
        } catch {
            identity = nil
            errors.append("identity status: \(error.localizedDescription)")
        }
        do {
            let check = try inventory("check") { try $0.readiness() }
            discoveryAvailable = check.discoveryAvailable
        } catch {
            discoveryAvailable = nil
            errors.append("discovery availability: \(error.localizedDescription)")
        }
        do {
            trustedPeers = try inventory("peer list") {
                try $0.listTrustedPeers()
            }
        } catch {
            trustedPeers = nil
            errors.append("trusted peers: \(error.localizedDescription)")
        }
        presentationError = errors.isEmpty
            ? nil
            : errors.joined(separator: "; ")
    }

    /// A volume the first inventory found still mounted from the Agent
    /// before this one, recorded and waiting for its notice.
    private struct PendingRestartAdoption {
        let interruption: RotorFSConnectionInterruption
        let access: RotorFSWireAccess
        let connection: RotorFSConnectionRecord
    }

    private func publishRestartAdoptionsLocked(
        _ pending: [PendingRestartAdoption]
    ) {
        guard !pending.isEmpty else { return }
        connectionRestartPublisher(pending.map {
            RotorFSConnectionRestartAdoption(
                interruption: $0.interruption, access: $0.access,
                trust: interruptionTrustLocked($0.connection),
                subject: Self.interruptionSubject($0.connection))
        })
    }

    private func reconcileLocked(
        _ inventoryItems: [Item]
    ) -> [PendingRestartAdoption] {
        // The first inventory this Agent reads is the one that can find
        // volumes the Agent before it left mounted: a restart or a crash,
        // which nothing can tell apart. They are one event, said once.
        let adoptingRestart = !hasReconciledInventory
        var restartAdoptions: [PendingRestartAdoption] = []
        let currentKeys = Set(inventoryItems.map(\.key))
        let removedKeys = items.keys.filter { !currentKeys.contains($0) }
        for key in removedKeys {
            guard let managed = items[key] else { continue }
            guard !managed.removedFromInventory else { continue }
            managed.removedFromInventory = true
            managed.desired = false
            managed.restartPending = false
            managed.retryPending = false
            // A saved record can vanish with nothing watching: revoking a
            // trust forgets its connections, and the revocation
            // maintenance pass does it unattended, so the eject that
            // cleared the fence may never have been swept. Ask the mount
            // table here as `status()` does, or a reload alone would
            // strand a fenced connection as a failed row for a record
            // that no longer exists — the orphan row the forget removes.
            // A resolved connection is retired by the same call, so
            // nothing is left for the stop below.
            if resolveConnectionMountAbsenceLocked(managed) { continue }
            if managed.item.isShare ||
                    !managed.connectionExactAbsenceRequired ||
                    managed.detail?.isEmpty != false {
                managed.detail =
                    "The saved item was removed. RotorFS is proving its exact runtime owner stopped."
            }
            stopLocked(managed)
            removeRetiredItemIfTerminalLocked(managed)
        }

        for item in inventoryItems {
            if let managed = items[item.key] {
                let wasRemovedFromInventory = managed.removedFromInventory
                managed.removedFromInventory = false
                let runtimeConfigurationChanged =
                    !managed.item.hasSameRuntimeConfiguration(as: item)
                var desiredChanged = false
                if item.isShare, managed.pauseToken == nil,
                   managed.desired != item.initialDesired {
                    managed.desired = item.initialDesired
                    desiredChanged = true
                }
                if runtimeConfigurationChanged || desiredChanged {
                    managed.retryAttempt = 0
                    managed.retryPending = false
                    managed.generation += 1
                }
                // An in-memory interruption is the Agent's last exact
                // runtime observation. Keep that live state across an
                // inventory refresh; the saved `mounted` bit cannot turn
                // an unavailable or conflicting inspection into proof that
                // the exact RotorFS mount is present.
                // With no session process, a returned inventory item is a
                // fresh exact mount-table read: `RotorFSConnectionRecord`
                // derives `mounted` from `findExactMounts` and throws when
                // the inspection is unavailable, so `mounted == false`
                // here is proved absence — and the user's eject is the
                // only thing that can produce it.
                managed.item = !managed.hasProcess &&
                        managed.interruption == nil
                    ? item
                    : item.mergingRuntime(from: managed.item)
                // A reload is also a chance to notice that the user has
                // ejected. Ask the mount table rather than trusting the
                // inventory's own `mounted` bit, so absence has exactly
                // one definition everywhere it clears a fence.
                resolveConnectionMountAbsenceLocked(managed)
                if wasRemovedFromInventory, managed.desired,
                   managed.hasProcess {
                    managed.restartPending = true
                }
                if !managed.desired {
                    managed.restartPending = false
                    if managed.hasProcess && !wasRemovedFromInventory {
                        stopLocked(managed)
                    } else if managed.item.isShare {
                        managed.state = .stopped
                        managed.detail = nil
                        managed.runtimeSessions = []
                        managed.runtimeSessionError = nil
                    } else if managed.state == .failed,
                              managed.interruption == nil,
                              !managed.connectionExactAbsenceRequired,
                              !managed.connectionFailureAwaitsExplicitRetry,
                              case .connection(let connection) = managed.item,
                              !connection.mounted {
                        managed.state = .stopped
                        managed.detail = nil
                        managed.connectionStopConfirmed = true
                    }
                } else if runtimeConfigurationChanged, managed.hasProcess {
                    managed.restartPending = true
                    stopLocked(managed)
                } else if !managed.hasProcess, !managed.retryPending {
                    startLocked(managed)
                }
                // A volume whose outcome is already recorded holds the
                // fence, and a Dismiss takes only the warning: recording
                // it again would publish a second notice for one event.
                if !managed.hasProcess,
                   !managed.connectionExactAbsenceRequired,
                   case .connection(let connection) = managed.item,
                   connection.mounted {
                    recordConnectionMountOutcomeLocked(
                        managed, connection: connection,
                        cause: .supervisingProcessEnded,
                        reason: .sessionEndedWithoutReport)
                }
            } else {
                let managed = ManagedItem(
                    item: item, desired: item.initialDesired)
                items[item.key] = managed
                if managed.desired {
                    startLocked(managed)
                } else if case .connection(let connection) = managed.item,
                          connection.mounted {
                    if adoptingRestart,
                       let interruption = recordConnectionMountOutcomeLocked(
                           managed, connection: connection,
                           cause: .agentRestarted,
                           reason: .mountAdoptedAtAgentStart,
                           publish: false) {
                        restartAdoptions.append(PendingRestartAdoption(
                            interruption: Self.interruptionForNotification(
                                interruption, managed),
                            access: interruption.sessionAccess ??
                                connection.cachedAccess,
                            connection: connection))
                    } else if !adoptingRestart {
                        recordConnectionMountOutcomeLocked(
                            managed, connection: connection,
                            cause: .supervisingProcessEnded,
                            reason: .sessionEndedWithoutReport)
                    }
                }
            }
        }
        hasReconciledInventory = true
        return restartAdoptions
    }

    private func setShareDesiredStateLocked(
        id: UUID, desired: Bool
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        guard let managed = items[ItemKey(id: id, isShare: true)],
              case .share(let currentShare) = managed.item else {
            return RotorFSServiceReply(
                success: false,
                message: "No share with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        if managed.pauseToken != nil {
            return RotorFSServiceReply(
                success: false,
                message: "'\(managed.item.displayName)' is temporarily paused for a maintenance operation.",
                status: statusLocked())
        }

        let durableState: RotorFSShareDesiredState = desired
            ? .running : .stopped
        var persistedShare: RotorFSShareRecord?
        var recoveredMutationFailure = false
        do {
            let shareID = currentShare.id
            let updatedShare = try inventory("share set-desired") {
                try $0.setShareDesiredState(
                    id: shareID, desiredState: durableState)
            }
            guard updatedShare.id == currentShare.id,
                  updatedShare.desiredState == durableState else {
                throw RotorFSServiceSupervisorError.unavailable(
                    "The RotorFS inventory returned stale share state after saving the request.")
            }
            persistedShare = updatedShare
        } catch {
            let failure = error.localizedDescription
            let exactSavedShare: RotorFSShareRecord?
            var inventoryConfirmed = false
            do {
                let shares = try inventory("share list") {
                    try $0.listShares()
                }
                inventoryConfirmed = true
                exactSavedShare = shares.first {
                    $0.id == currentShare.id
                }
            } catch {
                exactSavedShare = nil
            }
            if let exactSavedShare,
               exactSavedShare.desiredState == durableState {
                persistedShare = exactSavedShare
                recoveredMutationFailure = true
            } else if inventoryConfirmed, exactSavedShare != nil {
                return RotorFSServiceReply(
                    success: false,
                    message: failure +
                        " The runtime was left unchanged because the durable intent was not saved.",
                    status: statusLocked())
            } else {
                inventoryError =
                    "RotorFS could not confirm the exact saved share after a failed desired-state mutation. Reload RotorFS inventory before making another lifecycle change."
                managed.desired = false
                managed.pauseToken = nil
                managed.restartPending = false
                managed.retryPending = false
                managed.retryAttempt = 0
                managed.generation += 1
                stopLocked(managed)
                return RotorFSServiceReply(
                    success: false,
                    message: failure +
                        " RotorFS could not confirm the exact saved share and stopped the last-known runtime fail closed.",
                    status: statusLocked())
            }
        }
        guard let updatedShare = persistedShare else {
            return RotorFSServiceReply(
                success: false,
                message: "RotorFS could not confirm the saved share intent.",
                status: statusLocked())
        }

        let runtimeConfigurationChanged = !managed.item
            .hasSameRuntimeConfiguration(as: .share(updatedShare))
        managed.item = .share(updatedShare)
        managed.desired = desired
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.generation += 1
        if desired {
            if runtimeConfigurationChanged, managed.hasProcess {
                managed.restartPending = true
                stopLocked(managed)
            } else if !managed.hasProcess {
                startLocked(managed)
            } else if managed.state == .stopping {
                managed.restartPending = true
            }
        } else {
            stopLocked(managed)
        }

        let transitionFailed = desired && managed.state == .failed
        return RotorFSServiceReply(
            success: !transitionFailed,
            message: "Saved '\(managed.item.displayName)' as \(durableState.rawValue); " +
                "runtime is \(managed.state.rawValue)." +
                (recoveredMutationFailure
                    ? " The RotorFS inventory confirmed the saved intent after the mutation reply failed."
                    : "") +
                (transitionFailed ? " The service will retry without weakening the saved intent." : ""),
            status: statusLocked())
    }

    private func setDesiredLocked(
        id: UUID, share: Bool, desired: Bool
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        guard let managed = items[ItemKey(id: id, isShare: share)] else {
            let kind = share ? "share" : "saved connection"
            return RotorFSServiceReply(
                success: false,
                message: "No \(kind) with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        if managed.pauseToken != nil {
            return RotorFSServiceReply(
                success: false,
                message: "'\(managed.item.displayName)' is temporarily paused for a maintenance operation.",
                status: statusLocked())
        }
        managed.desired = desired
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.generation += 1
        if desired {
            if !managed.hasProcess {
                startLocked(managed)
            } else if managed.state == .stopping {
                managed.restartPending = true
            }
        } else {
            stopLocked(managed)
            if !managed.hasProcess,
               case .connection(let connection) = managed.item,
               connection.mounted {
                return RotorFSServiceReply(
                    success: false,
                    message: managed.detail ??
                        "The connection remains mounted and could not be marked stopped.",
                    status: statusLocked())
            }
        }
        let verb = desired ? "Started" : "Stopped"
        return RotorFSServiceReply(
            success: true, message: "\(verb) '\(managed.item.displayName)'.",
            status: statusLocked())
    }

    private func beginRequestedConnectionStopLocked(
        id: UUID, completion: @escaping RotorFSConnectionStopCompletion
    ) {
        guard inventoryError == nil else {
            completion(RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked()))
            return
        }
        guard let managed = items[ItemKey(id: id, isShare: false)] else {
            completion(RotorFSServiceReply(
                success: false,
                message: "No saved connection with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked()))
            return
        }
        guard managed.pauseToken == nil else {
            completion(RotorFSServiceReply(
                success: false,
                message: "'\(managed.item.displayName)' is temporarily paused for a maintenance operation.",
                status: statusLocked()))
            return
        }

        guard case .connection = managed.item else {
            completion(RotorFSServiceReply(
                success: false, message: "The saved item is not a connection.",
                status: statusLocked()))
            return
        }
        // The user may already have ejected. Observing that here is what
        // lets Forget through, instead of telling the user to do the thing
        // they just did.
        resolveConnectionMountAbsenceLocked(managed)
        guard case .connection(let connection) = managed.item else {
            completion(RotorFSServiceReply(
                success: false,
                message: "The saved item is not a connection.",
                status: statusLocked()))
            return
        }

        // RotorFS mounts a volume but never unmounts one, so Stop cannot
        // reach a mounted connection. Say so before any of the machinery
        // below runs: an attempt that cannot succeed would burn the Stop
        // budget and then fence Connect behind an absence it never proved.
        // Ejecting in Finder both unmounts the volume and stops the
        // connection, which the session reports as an external eject.
        // The refusal is the reply alone: it changes nothing about the
        // connection, so it must not overwrite a detail that describes
        // what the connection is actually doing.
        if connection.mounted {
            completion(RotorFSServiceReply(
                success: false,
                message: Self.ejectToDisconnectMessage(
                    name: managed.item.displayName),
                status: statusLocked()))
            return
        }

        // With no session, RotorFS has no channel that could prove the
        // exact mount absent. Keep the reconnect fence and its visible
        // diagnostic until an eject supplies that proof.
        if managed.connectionExactAbsenceRequired && !managed.hasProcess {
            managed.desired = false
            managed.restartPending = false
            managed.retryPending = false
            managed.state = .failed
            if managed.detail?.isEmpty != false {
                managed.detail =
                    "RotorFS Connection Needs Attention. " +
                    Self.reconnectFenceMessageLocked(managed)
            }
            completion(RotorFSServiceReply(
                success: false, message: managed.detail,
                status: statusLocked()))
            return
        }

        // Before ready, mounted=false is not exact-absence proof: the
        // session may already be mounting, and its telemetry
        // acknowledgement has not arrived. Leave startup owned and ask the
        // caller to wait rather than recording a stop the mount outlives.
        if managed.hasProcess,
           !managed.connectionStopConfirmed ||
                managed.connectionExactAbsenceRequired {
            if managed.state == .starting {
                managed.detail =
                    "RotorFS cannot confirm Stop while this connection is still starting. Wait for it to become ready, then retry Stop."
            } else if managed.detail?.isEmpty != false {
                managed.detail = managed.interruption.map {
                    "RotorFS Connection Needs Attention. " + $0.detail
                } ?? "RotorFS cannot confirm Stop while the exact connection session is still active and its mount state is unproved."
            }
            completion(RotorFSServiceReply(
                success: false, message: managed.detail,
                status: statusLocked()))
            return
        }

        // No volume is mounted, so the stop is the record of intent
        // alone: a session that still owns the connection is asked to end
        // through the administrative flag it polls. A mounted connection
        // was refused above, and RotorFS has no channel that could ask a
        // session to give up a volume it cannot unmount.
        completion(setDesiredLocked(id: id, share: false, desired: false))
    }

    private func pauseLocked(
        id: UUID, share: Bool
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        guard let managed = items[ItemKey(id: id, isShare: share)] else {
            let kind = share ? "share" : "saved connection"
            return RotorFSServiceReply(
                success: false,
                message: "No \(kind) with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        guard managed.pauseToken == nil else {
            return RotorFSServiceReply(
                success: false,
                message: "'\(managed.item.displayName)' already has an active maintenance owner.",
                status: statusLocked())
        }
        if !share {
            // The volume may already be gone; look before refusing.
            resolveConnectionMountAbsenceLocked(managed)
            if case .connection(let connection) = managed.item,
               connection.mounted {
                // Maintenance needs the connection off, and only an eject
                // can take it off. Refuse before stopLocked tears the
                // session down and strands the volume for nothing.
                return RotorFSServiceReply(
                    success: false,
                    message: Self.ejectBeforeMaintenanceMessage(
                        name: managed.item.displayName),
                    status: statusLocked())
            }
        }
        guard managed.desired else {
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.restartFailureStops = false
            if managed.hasProcess || managed.state != .stopped {
                stopLocked(managed)
            }
            let pauseToken = UUID().uuidString
            managed.pauseToken = pauseToken
            managed.generation += 1
            return RotorFSServiceReply(
                success: true,
                message: "Paused '\(managed.item.displayName)'; it was already stopped.",
                status: statusLocked(), pauseToken: pauseToken)
        }

        let pauseToken = UUID().uuidString
        managed.pauseToken = pauseToken
        managed.desired = false
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.generation += 1
        stopLocked(managed)
        if !managed.hasProcess,
           case .connection(let connection) = managed.item,
           connection.mounted {
            managed.pauseToken = nil
            return RotorFSServiceReply(
                success: false,
                message: managed.detail ??
                    "The connection remains mounted and could not be paused.",
                status: statusLocked())
        }
        return RotorFSServiceReply(
            success: true, message: "Paused '\(managed.item.displayName)'.",
            status: statusLocked(), pauseToken: pauseToken)
    }

    private func resumeLocked(
        id: UUID, share: Bool, pauseToken: String
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        guard let managed = items[ItemKey(id: id, isShare: share)] else {
            let kind = share ? "share" : "saved connection"
            return RotorFSServiceReply(
                success: false,
                message: "No \(kind) with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        guard managed.pauseToken == pauseToken else {
            return RotorFSServiceReply(
                success: false,
                message: "'\(managed.item.displayName)' does not accept this pause token; the maintenance ownership was lost.",
                status: statusLocked())
        }

        if share, case .share(let savedShare) = managed.item,
           savedShare.desiredState == .stopped {
            managed.pauseToken = nil
            managed.desired = false
            return RotorFSServiceReply(
                success: true,
                message: "Did not resume '\(managed.item.displayName)' because its durable desired state is stopped.",
                status: statusLocked(), pauseToken: pauseToken)
        }

        managed.pauseToken = nil
        managed.desired = true
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.generation += 1
        if !managed.hasProcess {
            startLocked(managed)
        } else if managed.state == .stopping {
            managed.restartPending = true
        }
        return RotorFSServiceReply(
            success: true, message: "Resumed '\(managed.item.displayName)'.",
            status: statusLocked(), pauseToken: pauseToken)
    }

    private func markShareConfigurationAmbiguousLocked(
        id: UUID, pauseToken: String, detail: String
    ) -> RotorFSServiceReply {
        guard let managed = items[ItemKey(id: id, isShare: true)] else {
            return RotorFSServiceReply(
                success: false,
                message: "No share with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        guard managed.pauseToken == pauseToken else {
            return RotorFSServiceReply(
                success: false,
                message: "The share maintenance pause no longer has exact ownership; RotorFS did not classify the ambiguous configuration.",
                status: statusLocked())
        }

        let boundedDetail = String(detail.prefix(4_096))
        inventoryError = boundedDetail.isEmpty
            ? "RotorFS cannot determine whether the share configuration change committed."
            : boundedDetail
        managed.desired = false
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = true
        if managed.hasProcess || managed.state != .stopped {
            stopLocked(managed)
        }
        return RotorFSServiceReply(
            success: true, message: inventoryError,
            status: statusLocked(), pauseToken: pauseToken)
    }

    private func reloadShareLocked(
        id: UUID, pauseToken: String?, mutated: inout Bool
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        guard let managed = items[ItemKey(id: id, isShare: true)] else {
            return RotorFSServiceReply(
                success: false,
                message: "No share with ID '\(id.uuidString.lowercased())' is configured.",
                status: statusLocked())
        }
        if let pauseToken {
            guard managed.pauseToken == pauseToken && !managed.desired else {
                // A stale or wrong token is a failure reply that
                // changes nothing: it must not destroy a newer owner's
                // pause or stop a running share.
                return RotorFSServiceReply(
                    success: false,
                    message: "The share does not accept this pause token; the maintenance ownership was lost and nothing was changed.",
                    status: statusLocked())
            }
        } else {
            guard managed.pauseToken == nil else {
                return RotorFSServiceReply(
                    success: false,
                    message: "The share is held by a maintenance pause. Complete or cancel that operation before reloading it.",
                    status: statusLocked())
            }
        }
        mutated = true
        let savedShares: [RotorFSShareRecord]
        do {
            savedShares = try inventory("share list") { try $0.listShares() }
        } catch {
            managed.desired = false
            managed.pauseToken = nil
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.restartFailureStops = false
            stopLocked(managed)
            return RotorFSServiceReply(
                success: false,
                message: "The RotorFS inventory could not reload the exact share; its runtime remains stopped: \(error.localizedDescription)",
                status: statusLocked())
        }
        let matchingShares = savedShares.filter { $0.id == id }
        guard matchingShares.count == 1,
              let savedShare = matchingShares.first else {
            managed.desired = false
            managed.pauseToken = nil
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.restartFailureStops = false
            stopLocked(managed)
            return RotorFSServiceReply(
                success: false,
                message: "The RotorFS inventory did not return one exact saved share; its last-known runtime remains stopped.",
                status: statusLocked())
        }
        managed.item = .share(savedShare)
        guard savedShare.desiredState == .running else {
            managed.pauseToken = nil
            managed.desired = false
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.restartFailureStops = false
            stopLocked(managed)
            return RotorFSServiceReply(
                success: true,
                message: "Reloading the stopped share '\(managed.item.displayName)'.",
                status: statusLocked())
        }
        managed.desired = true
        managed.pauseToken = nil
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = true
        managed.generation += 1
        if !managed.hasProcess {
            startLocked(managed)
        } else {
            managed.restartPending = true
            stopLocked(managed)
        }
        let reloadStarted = managed.desired
        return RotorFSServiceReply(
            success: reloadStarted,
            message: reloadStarted
                ? "Reloading '\(managed.item.displayName)'."
                : "Reload failed; '\(managed.item.displayName)' remains stopped.",
            status: statusLocked())
    }

    private func completedShareReloadReplyLocked(
        id: UUID, pauseToken: String?
    ) -> RotorFSServiceReply? {
        guard let managed = items[ItemKey(id: id, isShare: true)],
              case .share(let share) = managed.item else {
            return RotorFSServiceReply(
                success: false,
                message: "The exact saved share disappeared while RotorFS was reloading it.",
                status: statusLocked())
        }

        if share.desiredState == .stopped {
            guard shareIsStoppedLocked(id: id) else { return nil }
            return RotorFSServiceReply(
                success: true,
                message: "Reloaded '\(share.name)'; it remains durably stopped.",
                status: statusLocked(), pauseToken: pauseToken)
        }

        if managed.desired, managed.state == .running,
           managed.processIsRunning, !managed.restartFailureStops {
            return RotorFSServiceReply(
                success: true,
                message: "Reloaded '\(share.name)' and confirmed its replacement process is ready.",
                status: statusLocked(), pauseToken: pauseToken)
        }
        if !managed.desired, !managed.hasProcess {
            return RotorFSServiceReply(
                success: false,
                message: managed.detail ??
                    "Reload failed; '\(share.name)' remains stopped.",
                status: statusLocked())
        }
        return nil
    }

    private func stopShareFailClosedLocked(id: UUID) {
        guard let managed = items[ItemKey(id: id, isShare: true)] else {
            return
        }
        managed.desired = false
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        stopLocked(managed)
    }

    /// How long a share's start or stop, or a connection's pause, is
    /// waited for.
    private var transitionTimeout: TimeInterval {
#if ROTORFS_SERVICE_TESTING
        shareTransitionTimeoutOverride ?? Self.shareTransitionTimeout
#else
        Self.shareTransitionTimeout
#endif
    }

    private func waitForShareToStop(id: UUID) -> Bool {
        let deadline = DispatchTime.now() + transitionTimeout
        while DispatchTime.now() < deadline {
            if queue.sync(execute: { shareIsStoppedLocked(id: id) }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return queue.sync { shareIsStoppedLocked(id: id) }
    }

    private func shareIsStoppedLocked(id: UUID) -> Bool {
        guard let managed = items[ItemKey(id: id, isShare: true)] else {
            return false
        }
        return !managed.hasProcess && managed.state == .stopped
    }

    private func reloadConnectionLocked(
        id: UUID, pauseToken: String?
    ) -> RotorFSServiceReply {
        guard inventoryError == nil else {
            return RotorFSServiceReply(
                success: false,
                message: inventoryUnavailableSentenceLocked(),
                status: statusLocked())
        }
        let key = ItemKey(id: id, isShare: false)
        let existing = items[key]
        if let existing {
            guard case .connection(let currentConnection) = existing.item,
                  !existing.hasProcess, !currentConnection.mounted else {
                return RotorFSServiceReply(
                    success: false,
                    message: "Pause the saved connection and wait for its mount to stop before reloading it.",
                    status: statusLocked())
            }
            if let pauseToken {
                guard existing.pauseToken == pauseToken else {
                    return RotorFSServiceReply(
                        success: false,
                        message: "'\(existing.item.displayName)' does not accept this pause token; the maintenance ownership was lost.",
                        status: statusLocked())
                }
            } else if existing.pauseToken != nil {
                return RotorFSServiceReply(
                    success: false,
                    message: "'\(existing.item.displayName)' is temporarily paused for a maintenance operation.",
                    status: statusLocked())
            }
        } else if pauseToken != nil {
            return RotorFSServiceReply(
                success: false,
                message: "No saved connection with ID '\(id.uuidString.lowercased())' holds this pause token.",
                status: statusLocked())
        }

        let savedConnections: [RotorFSConnectionRecord]
        do {
            savedConnections = try inventory("connection list") {
                try $0.listConnections()
            }
        } catch {
            if let existing {
                stopReloadingConnectionLocked(existing)
            }
            return RotorFSServiceReply(
                success: false,
                message: "The RotorFS inventory could not reload the exact saved connection; its runtime remains stopped: \(error.localizedDescription)",
                status: statusLocked())
        }
        let matches = savedConnections.filter { $0.id == id }
        guard matches.count == 1, let savedConnection = matches.first else {
            if let existing {
                stopReloadingConnectionLocked(existing)
            }
            return RotorFSServiceReply(
                success: false,
                message: "The RotorFS inventory did not return one exact saved connection; its runtime remains stopped.",
                status: statusLocked())
        }
        guard !savedConnection.mounted else {
            let managed = existing ?? ManagedItem(
                item: .connection(savedConnection), desired: false)
            managed.item = .connection(savedConnection)
            managed.desired = false
            managed.pauseToken = nil
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.connectionStopConfirmed = false
            managed.state = .failed
            managed.detail =
                "The RotorFS inventory reports this connection as already mounted without a managed service process. Eject it in Finder before reloading."
            items[key] = managed
            return RotorFSServiceReply(
                success: false, message: managed.detail,
                status: statusLocked())
        }

        guard let managed = existing else {
            let managed = ManagedItem(
                item: .connection(savedConnection), desired: false)
            managed.connectionStopConfirmed = true
            items[key] = managed
            return RotorFSServiceReply(
                success: true,
                message: "Loaded '\(managed.item.displayName)' by its exact saved connection ID; it remains stopped.",
                status: statusLocked())
        }

        let shouldRestart = pauseToken != nil &&
            managed.pauseToken == pauseToken
        managed.item = .connection(savedConnection)
        managed.desired = shouldRestart
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.generation += 1
        if shouldRestart { startLocked(managed) }
        let transitionFailed = shouldRestart && managed.state == .failed
        return RotorFSServiceReply(
            success: !transitionFailed,
            message: shouldRestart
                ? (transitionFailed
                    ? "Reload failed; '\(managed.item.displayName)' remains stopped."
                    : "Reloading '\(managed.item.displayName)'.")
                : "Reloaded '\(managed.item.displayName)'; its saved connection remains stopped.",
            status: statusLocked(),
            pauseToken: transitionFailed ? nil : pauseToken)
    }

    private func stopReloadingConnectionLocked(_ managed: ManagedItem) {
        managed.desired = false
        managed.pauseToken = nil
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.restartFailureStops = false
        managed.state = .stopped
        managed.detail = nil
        managed.connectionStopConfirmed = true
    }

    private func startPeerControlLocked() {
        guard !shuttingDown, peerControlHandle == nil,
              !peerControlRetryPending else {
            return
        }
        peerControlGeneration += 1
        let generation = peerControlGeneration
        peerControlState = .starting
        peerControlDetail = nil
        peerControlListenersAwaitingLocalNetwork = []
        let lifecycle = directRuntimeLifecycle()
        let context = RotorFSHostedPeerControlContext(
            runtimeLifecycle: lifecycle,
            shareAvailability: { [weak self] in
                guard let self else {
                    throw RotorFSServiceSupervisorError.unavailable(
                        "The RotorFS service is shutting down.")
                }
                return try RotorFSPeerControlShareAvailability
                    .fromServiceStatus(self.status())
            },
            localNetworkPermissionRequired: { [weak self] _, listener in
                // A denied Local Network permission keeps a listener's
                // record back without ending the server, so the guidance
                // is shown while a listener waits for the permission.
                self?.queue.async { [weak self] in
                    guard let self, self.peerControlGeneration == generation
                    else { return }
                    self.peerControlListenersAwaitingLocalNetwork
                        .insert(listener)
                    guard self.peerControlDetail == nil else { return }
                    RotorFSLog.peerControl.notice(
                        "peer-control listener is waiting for Local Network permission")
                    self.peerControlDetail =
                        RotorFSLocalNetworkPermission.guidance
                }
            },
            localNetworkPermissionRestored: { [weak self] _, listener in
                // The guidance goes once the last waiting listener has
                // its permission or is gone. Any other detail is left
                // alone.
                self?.queue.async { [weak self] in
                    guard let self, self.peerControlGeneration == generation
                    else { return }
                    self.peerControlListenersAwaitingLocalNetwork
                        .remove(listener)
                    guard self.peerControlListenersAwaitingLocalNetwork
                            .isEmpty,
                          self.peerControlDetail ==
                            RotorFSLocalNetworkPermission.guidance
                    else { return }
                    RotorFSLog.peerControl.notice(
                        "peer-control listener has Local Network permission")
                    self.peerControlDetail = nil
                }
            },
            trustRequestAnswersChanged: { [weak self] answers in
                // The server hands these out on its own thread as it
                // starts and takes them back as it ends; the generation
                // is what keeps a server that ended late from replacing
                // the answers of the one that replaced it.
                self?.queue.async { [weak self] in
                    guard let self,
                          self.peerControlGeneration == generation else {
                        return
                    }
                    self.peerTrustRequestAnswers = answers
                }
            })
        do {
            let handle = try hostedPeerControlLauncher.launch(
                context,
                onExit: { [weak self] handle, exit in
                    guard let self else {
                        _ = handle.finish()
                        return
                    }
                    self.queue.async { [weak self] in
                        guard let self else {
                            _ = handle.finish()
                            return
                        }
                        self.hostedPeerControlExitedLocked(handle, exit)
                    }
                })
            peerControlHandle = handle
            peerControlState = .running
            queue.asyncAfter(
                deadline: .now() + Self.shareHealthyInterval
            ) { [weak self, weak handle] in
                guard let self, let handle,
                      self.peerControlGeneration == generation,
                      self.peerControlHandle === handle,
                      !handle.hasExited else { return }
                self.peerControlRetryAttempt = 0
            }
            RotorFSLog.peerControl.notice(
                "peer-control server started (generation \(generation, privacy: .public))")
        } catch {
            RotorFSLog.peerControl.error(
                "peer-control server could not start: \(error.localizedDescription, privacy: .private)")
            peerControlState = .failed
            peerControlDetail =
                "Could not start the hosted peer-control service: \(error.localizedDescription)"
            schedulePeerControlRetryLocked()
        }
    }

    private func stopPeerControlLocked() {
        peerControlGeneration += 1
        peerControlRetryPending = false
        // The generation the answers belong to is gone, so nothing can
        // answer a request until the next server hands its own out.
        peerTrustRequestAnswers = nil
        guard let handle = peerControlHandle else {
            peerControlState = .stopped
            return
        }
        // A hosted server cannot be killed; the stop is proved when its
        // exit is reported.
        peerControlState = .stopping
        handle.requestStop()
    }

    private func hostedPeerControlExitedLocked(
        _ handle: RotorFSHostedPeerControlHandle,
        _ exit: RotorFSHostedPeerControlExit
    ) {
        _ = handle.finish()
        guard peerControlHandle === handle else { return }
        peerControlHandle = nil
        if shuttingDown {
            RotorFSLog.peerControl.notice("peer-control server stopped")
            peerControlState = .stopped
            peerControlDetail = nil
            return
        }
        RotorFSLog.peerControl.error(
            "peer-control server exited: \(exit.detail ?? "no detail", privacy: .private)")
        peerControlState = .failed
        peerControlDetail = exit.detail?.isEmpty == false
            ? exit.detail
            : "The hosted peer-control service ended."
        schedulePeerControlRetryLocked()
    }

    private func schedulePeerControlRetryLocked() {
        guard !shuttingDown, peerControlHandle == nil,
              !peerControlRetryPending else {
            return
        }
        let delays: [Double] = [1, 2, 5, 10, 30]
        let delay = delays[min(
            peerControlRetryAttempt, delays.count - 1)]
        peerControlRetryAttempt += 1
        peerControlRetryPending = true
        peerControlGeneration += 1
        let generation = peerControlGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.peerControlGeneration == generation,
                  !self.shuttingDown, self.peerControlHandle == nil else {
                return
            }
            self.peerControlRetryPending = false
            self.startPeerControlLocked()
        }
    }

    private func startLocked(_ managed: ManagedItem) {
        guard !shuttingDown, managed.desired,
              !managed.removedFromInventory,
              !managed.hasProcess else { return }
        if !managed.item.isShare,
           managed.connectionExactAbsenceRequired {
            managed.desired = false
            managed.restartPending = false
            managed.retryPending = false
            managed.state = .failed
            if managed.detail?.isEmpty != false {
                managed.detail = Self.reconnectFenceMessageLocked(managed)
            }
            return
        }
        if !managed.item.isShare {
            managed.connectionFailureAwaitsExplicitRetry = false
        }
        managed.retryPending = false
        managed.performanceSource = nil
        managed.connectionTelemetryPath = nil
        if managed.item.isShare {
            startHostedShareLocked(managed)
        } else {
            // A hosted connection session is the only connection launch
            // path; its RDMA route probe runs on an Agent thread.
            startHostedConnectionLocked(managed)
        }
    }

    // MARK: - Hosted shares

    private func startHostedShareLocked(_ managed: ManagedItem) {
        guard case .share(let share) = managed.item else { return }
        let directory: RotorFSHostedSharePrivateDirectory
        do {
            directory = try RotorFSHostedSharePrivateDirectory()
        } catch {
            managed.state = .failed
            managed.detail =
                "Could not prepare the hosted share runtime: \(error.localizedDescription)"
            managed.runtimeSessionError = managed.detail
            if !stopAfterReloadFailureLocked(managed) {
                scheduleRetryLocked(managed)
            }
            return
        }
        let eventCoordinator = RotorFSConnectionEventCoordinator(limit: 65_536)
        let controlCoordinator = RotorFSShareControlCoordinator()
        eventCoordinator.configureShareTelemetry(
            for: share.id, path: directory.telemetryPath)
        let itemKey = managed.item.key
        managed.state = .starting
        managed.restartPending = false
        managed.detail = nil
        managed.runtimeAdmitted = false
        managed.ownershipRetryAttempt = 0
        managed.generation += 1
        let generation = managed.generation
        if managed.runtimeSessions != nil {
            managed.runtimeSessionError =
                "The share server is restarting. Last-confirmed sessions may be stale."
        }
        let hosted = HostedShare(generation: generation, directory: directory)
        managed.hostedShare = hosted
        managed.runtimeGeneration = generation
        let request = RotorFSHostedShareRequest(
            shareID: share.id, launchGeneration: generation,
            telemetryPath: directory.telemetryPath)
        let launcher = hostedShareLauncher
        // The launch reads the configuration and takes the runtime lease,
        // so it runs off the supervisor queue.
        startupQueue.async { [weak self] in
            let handle: RotorFSHostedShareHandle
            do {
                handle = try launcher.launch(request) {
                    [weak self] handle, status in
                    guard let self else {
                        _ = handle.finish()
                        return
                    }
                    // The exit time is observed here, before the queue hop,
                    // so a busy supervisor cannot backdate it.
                    let observedAtNanoseconds = self.monotonicClock()
                    self.queue.async { [weak self] in
                        self?.hostedShareExitedLocked(
                            handle, itemKey: itemKey, hosted: hosted,
                            generation: generation, status: status,
                            observedAtNanoseconds: observedAtNanoseconds)
                    }
#if ROTORFS_SERVICE_TESTING
                    self.shareExitEnqueueTestObserver?()
#endif
                }
            } catch {
                hosted.launch.fail()
                let detail = error.localizedDescription
                self?.queue.async { [weak self] in
                    self?.failHostedShareStartLocked(
                        itemKey: itemKey, hosted: hosted,
                        generation: generation, detail: detail)
                }
                return
            }
            hosted.launch.complete(handle)
            guard let self else {
                handle.requestStop()
                _ = handle.waitForExit(
                    until: .now() + Self.shareTransitionTimeout)
                _ = handle.finish()
                return
            }
            handle.eventHandle.readabilityHandler = { [weak self] fileHandle in
                guard let self else {
                    fileHandle.readabilityHandler = nil
                    return
                }
                guard eventCoordinator.consumeAvailableData(
                    from: fileHandle,
                    observationClock: self.monotonicClock) else {
                    fileHandle.readabilityHandler = nil
                    controlCoordinator.cancel(
                        message: "The share runtime event stream closed before confirming the request.")
                    return
                }
            }
            self.queue.async { [weak self] in
                self?.finishHostedShareStartLocked(
                    itemKey: itemKey, hosted: hosted,
                    generation: generation, handle: handle,
                    eventCoordinator: eventCoordinator,
                    controlCoordinator: controlCoordinator)
            }
        }
    }

    private func finishHostedShareStartLocked(
        itemKey: ItemKey, hosted: HostedShare, generation: Int,
        handle: RotorFSHostedShareHandle,
        eventCoordinator: RotorFSConnectionEventCoordinator,
        controlCoordinator: RotorFSShareControlCoordinator
    ) {
        hosted.handle = handle
        guard let managed = items[itemKey],
              managed.hostedShare === hosted,
              managed.runtimeGeneration == generation,
              managed.generation == generation,
              managed.state == .starting,
              !managed.removedFromInventory,
              managed.desired, !shuttingDown else {
            handle.eventHandle.readabilityHandler = nil
            finishCancelledHostedShareStartLocked(
                itemKey: itemKey, hosted: hosted, handle: handle)
            return
        }
        managed.eventHandle = handle.eventHandle
        managed.controlWriter = handle.controlHandle
        managed.eventCoordinator = eventCoordinator
        managed.controlCoordinator = controlCoordinator
        if let pendingExit = hosted.pendingExit {
            // The server exited before its start was admitted; the exit
            // owns the removal and no ready event can follow.
            hostedShareExitedLocked(
                handle, itemKey: itemKey, hosted: hosted,
                generation: generation, status: pendingExit.status,
                observedAtNanoseconds: pendingExit.observedAtNanoseconds)
            return
        }
        eventCoordinator.setDocumentNotificationHandler {
            [weak self] eventCoordinator in
            guard let self else { return }
            let documents = eventCoordinator.takeDocuments()
            guard !documents.isEmpty else { return }
            self.routeHostedShareDocuments(
                documents, itemKey: itemKey, hosted: hosted,
                generation: generation,
                controlCoordinator: controlCoordinator)
        }
        managed.runtimeAdmitted = true
        RotorFSLog.share.notice(
            "share \(managed.item.id.uuidString.lowercased(), privacy: .public) (\(managed.item.displayName, privacy: .private)) server hosted in the Agent (generation \(generation, privacy: .public)); waiting for ready")
    }

    private func finishCancelledHostedShareStartLocked(
        itemKey: ItemKey, hosted: HostedShare,
        handle: RotorFSHostedShareHandle
    ) {
        // The exit callback releases the runtime whether or not an item
        // still owns this launch; only the stop request must not wait.
        handle.requestStop()
        guard let managed = items[itemKey],
              managed.hostedShare === hosted else { return }
        if let pendingExit = hosted.pendingExit {
            // The server already ended and reported its only exit before
            // this stale admission; complete it now, or the owner would
            // keep the share's process forever.
            hostedShareExitedLocked(
                handle, itemKey: itemKey, hosted: hosted,
                generation: hosted.generation, status: pendingExit.status,
                observedAtNanoseconds: pendingExit.observedAtNanoseconds)
            return
        }
        if managed.state == .starting {
            managed.state = .stopping
        }
    }

    private func failHostedShareStartLocked(
        itemKey: ItemKey, hosted: HostedShare, generation: Int,
        detail: String
    ) {
        guard let managed = items[itemKey],
              managed.hostedShare === hosted else { return }
        hosted.exitHandled = true
        if managed.runtimeGeneration == generation,
           managed.state == .starting, managed.desired, !shuttingDown {
            managed.detail =
                "Could not start the hosted share server: \(detail)"
            managed.runtimeSessionError = managed.detail
        }
        completeHostedShareRemovalLocked(managed, hosted: hosted)
    }

    private func beginHostedShareStopLocked(
        _ managed: ManagedItem, hosted: HostedShare
    ) {
        managed.state = .stopping
        hosted.handle?.requestStop()
        let itemKey = managed.item.key
        let generation = managed.runtimeGeneration
        let timeout = transitionTimeout
        queue.asyncAfter(deadline: .now() + timeout) {
            [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.hostedShare === hosted,
                  current.runtimeGeneration == generation else { return }
            self.markHostedShareOwnershipUnconfirmedLocked(
                current, hosted: hosted,
                detail: "RotorFS did not observe the hosted share server stop within \(Int(timeout)) seconds.")
        }
    }

    /// A hosted server cannot be killed. While it has not exited, the share
    /// stays owned and unconfirmed, no replacement can start, and the stop
    /// request is repeated on the ownership backoff ladder. The exit
    /// callback completes the removal whenever it arrives.
    private func markHostedShareOwnershipUnconfirmedLocked(
        _ managed: ManagedItem, hosted: HostedShare, detail: String
    ) {
        guard managed.hostedShare === hosted else { return }
        managed.state = .failed
        managed.detail = detail
        managed.runtimeSessionError = detail
        let itemKey = managed.item.key
        let generation = managed.runtimeGeneration
        let attempt = managed.ownershipRetryAttempt
        managed.ownershipRetryAttempt += 1
        let delay = attempt < Self.ownershipRetryDelays.count
            ? Self.ownershipRetryDelays[attempt]
            : Self.ownershipRetryCeiling
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.hostedShare === hosted,
                  current.runtimeGeneration == generation else { return }
            hosted.handle?.requestStop()
            self.markHostedShareOwnershipUnconfirmedLocked(
                current, hosted: hosted, detail: detail)
        }
    }

    private func hostedShareExitedLocked(
        _ handle: RotorFSHostedShareHandle, itemKey: ItemKey,
        hosted: HostedShare, generation: Int, status: Int32,
        observedAtNanoseconds: UInt64
    ) {
        guard let managed = items[itemKey],
              managed.hostedShare === hosted,
              managed.runtimeGeneration == generation else {
            _ = handle.finish()
            return
        }
        guard hosted.handle === handle else {
            hosted.pendingExit = (status, observedAtNanoseconds)
            return
        }
        guard !hosted.exitHandled else { return }
        hosted.exitHandled = true
        if let fileHandle = managed.eventHandle,
           let eventCoordinator = managed.eventCoordinator {
            fileHandle.readabilityHandler = nil
            eventCoordinator.finish(
                from: fileHandle,
                observedAtNanoseconds: observedAtNanoseconds)
            for document in eventCoordinator.takeDocuments() {
                if let event = try? JSONDecoder().decode(
                    RotorFSShareRuntimeEvent.self, from: document.data),
                   event.event == "control_result",
                   managed.controlCoordinator?.resolve(event) == true {
                    continue
                }
                if case .share(let share) = managed.item,
                   managed.runtimeAdmitted {
                    applyShareEventLocked(
                        document, managed: managed, share: share)
                }
            }
        }
        managed.controlCoordinator?.cancel(
            message: "The hosted share server exited before confirming the control request.")
        captureTerminatingPerformanceLocked(
            managed, observedAtNanoseconds: observedAtNanoseconds)
        managed.eventHandle = nil
        managed.controlWriter = nil
        managed.controlCoordinator = nil
        managed.eventCoordinator = nil
        if managed.desired, !managed.restartPending {
            managed.detail =
                "The hosted share server exited unexpectedly with status \(status)."
            markRuntimeSessionsStaleLocked(
                managed,
                "The share server exited unexpectedly with status \(status). Last-confirmed sessions may be stale.")
        } else {
            RotorFSLog.share.notice(
                "share \(managed.item.id.uuidString.lowercased(), privacy: .public) server exited status=\(status, privacy: .public)")
        }
        guard handle.finish() else {
            markHostedShareOwnershipUnconfirmedLocked(
                managed, hosted: hosted,
                detail: "RotorFS could not release the exited hosted share server.")
            return
        }
        completeHostedShareRemovalLocked(managed, hosted: hosted)
    }

    private func completeHostedShareRemovalLocked(
        _ managed: ManagedItem, hosted: HostedShare
    ) {
        guard managed.hostedShare === hosted else { return }
        retirementInputsChanged?()
        hosted.directory.remove()
        // The runtime and the owner object reference each other through the
        // exit callback; release the runtime here so a stopped generation
        // does not outlive its removal.
        hosted.handle = nil
        managed.hostedShare = nil
        managed.ownershipRetryAttempt = 0
        managed.runtimeGeneration = nil
        managed.runtimeAdmitted = false
        managed.eventHandle?.readabilityHandler = nil
        managed.eventHandle = nil
        managed.controlWriter = nil
        managed.controlCoordinator?.cancel(
            message: "The hosted share server stopped.")
        managed.controlCoordinator = nil
        managed.eventCoordinator = nil

        if !managed.desired || shuttingDown {
            managed.restartPending = false
            managed.state = .stopped
            managed.detail = nil
            managed.runtimeSessions = []
            managed.runtimeSessionError = nil
            removeRetiredItemIfTerminalLocked(managed)
            return
        }
        if managed.restartPending {
            managed.restartPending = false
            startLocked(managed)
            return
        }
        managed.state = .failed
        if managed.detail?.isEmpty != false {
            managed.detail =
                "The hosted share server stopped before becoming ready."
        }
        if !stopAfterReloadFailureLocked(managed) {
            scheduleRetryLocked(managed)
        }
    }

    private func routeHostedShareDocuments(
        _ documents: [RotorFSObservedDocument], itemKey: ItemKey,
        hosted: HostedShare, generation: Int,
        controlCoordinator: RotorFSShareControlCoordinator
    ) {
        var stateDocuments: [RotorFSObservedDocument] = []
        for document in documents {
            guard let event = try? JSONDecoder().decode(
                RotorFSShareRuntimeEvent.self, from: document.data),
                  event.event == "control_result" else {
                stateDocuments.append(document)
                continue
            }
            if !controlCoordinator.resolve(event) {
                stateDocuments.append(document)
            }
        }
        guard !stateDocuments.isEmpty else { return }
        let documentsToApply = stateDocuments
        queue.async { [weak self] in
            guard let self, let managed = self.items[itemKey],
                  managed.hostedShare === hosted,
                  managed.runtimeGeneration == generation,
                  managed.runtimeAdmitted,
                  case .share(let share) = managed.item else { return }
            for document in documentsToApply {
                self.applyShareEventLocked(
                    document, managed: managed, share: share)
            }
        }
    }

    private func scheduleHealthyRetryResetLocked(
        _ managed: ManagedItem, hosted: HostedShare
    ) {
        let generation = managed.generation
        let itemKey = managed.item.key
        queue.asyncAfter(deadline: .now() + Self.shareHealthyInterval) {
            [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.hostedShare === hosted,
                  current.generation == generation,
                  current.state == .running else { return }
            current.retryAttempt = 0
        }
    }

    // MARK: - Hosted connections

    /// Starts one connection's hosted session. With
    /// `resumingSessionDirectory` the session is a resume: it mounts
    /// nothing, binds the broker directory this connection kept, and hands
    /// the standing volume's module a credential for the route it selects
    /// now.
    private func startHostedConnectionLocked(
        _ managed: ManagedItem, resumingSessionDirectory: String? = nil
    ) {
        guard case .connection(let connection) = managed.item else { return }
        let mode: RotorFSHostedConnectionRequest.Mode
        if let directory = resumingSessionDirectory {
            guard let policy = managed.connectionShardingPolicy else {
                managed.desired = false
                managed.state = .failed
                managed.detail = Self.reconnectNeedsEjectMessage(name: managed.item.displayName)
                return
            }
            mode = .resume(sessionDirectory: directory, shardingPolicy: policy)
        } else {
            mode = .connect
            // A Connect opens a new volume, which owes nothing to how
            // often the last one dropped, and is the person asking for the
            // folder after any disconnect.
            managed.automaticReconnectTook = nil
            managed.automaticReconnectWithdrawn = false
            managed.fasterLinkLastMove = nil
        }
        let eventCoordinator = RotorFSConnectionEventCoordinator(limit: 65_536)
        let itemKey = managed.item.key
        managed.state = .starting
        managed.restartPending = false
        managed.connectionStopConfirmed = false
        managed.detail = nil
        managed.runtimeAdmitted = false
        managed.runtimeExitObservedAtNanoseconds = nil
        managed.ownershipRetryAttempt = 0
        managed.connectionResumeInFlight = resumingSessionDirectory != nil
        managed.generation += 1
        let generation = managed.generation
        let hosted = HostedConnection(generation: generation)
        managed.hostedConnection = hosted
        managed.runtimeGeneration = generation
        let request = RotorFSHostedConnectionRequest(
            connectionID: connection.id, mode: mode)
        let launcher = hostedConnectionLauncher
        startupQueue.async { [weak self] in
            let handle: RotorFSHostedConnectionHandle
            do {
                handle = try launcher.launch(request) {
                    [weak self] handle, exit in
                    guard let self else {
                        _ = handle.finish()
                        return
                    }
                    // The exit time is observed here, before the queue hop,
                    // so a busy supervisor cannot backdate it.
                    let observedAtNanoseconds = self.monotonicClock()
                    self.queue.async { [weak self] in
                        self?.hostedConnectionExitedLocked(
                            handle, itemKey: itemKey, hosted: hosted,
                            generation: generation, exit: exit,
                            observedAtNanoseconds: observedAtNanoseconds)
                    }
                    self.runtimeExitEnqueueTestObserver?()
                }
            } catch {
                hosted.launch.fail()
                let detail = error.localizedDescription
                self?.queue.async { [weak self] in
                    self?.failHostedConnectionStartLocked(
                        itemKey: itemKey, hosted: hosted,
                        generation: generation, detail: detail)
                }
                return
            }
            hosted.launch.complete(handle)
            guard let self else {
                handle.requestStop()
                _ = handle.waitForExit(
                    until: .now() + Self.hostedConnectionShutdownBudget)
                _ = handle.finish()
                return
            }
            // The session acknowledges telemetry acquisition on its own
            // channel; wire the acknowledgement before it can emit ready.
            eventCoordinator.configureTelemetryAcquisition(
                for: connection.id,
                acknowledgementHandle: handle.channelHandle)
            handle.channelHandle.readabilityHandler = { [weak self] fileHandle in
                guard let self else {
                    fileHandle.readabilityHandler = nil
                    return
                }
                guard eventCoordinator.consumeAvailableData(
                    from: fileHandle,
                    observationClock: self.monotonicClock) else {
                    // The session closed its end. Its exit report drains
                    // the final documents.
                    fileHandle.readabilityHandler = nil
                    return
                }
            }
            self.queue.async { [weak self] in
                self?.finishHostedConnectionStartLocked(
                    itemKey: itemKey, hosted: hosted,
                    generation: generation, handle: handle,
                    eventCoordinator: eventCoordinator)
            }
        }
    }

    private func finishHostedConnectionStartLocked(
        itemKey: ItemKey, hosted: HostedConnection, generation: Int,
        handle: RotorFSHostedConnectionHandle,
        eventCoordinator: RotorFSConnectionEventCoordinator
    ) {
        hosted.handle = handle
        guard let managed = items[itemKey],
              managed.hostedConnection === hosted,
              managed.runtimeGeneration == generation,
              managed.generation == generation,
              managed.state == .starting,
              !managed.removedFromInventory,
              managed.desired, !shuttingDown else {
            handle.channelHandle.readabilityHandler = nil
            finishCancelledHostedConnectionStartLocked(
                itemKey: itemKey, hosted: hosted, handle: handle)
            return
        }
        managed.eventHandle = handle.channelHandle
        managed.controlWriter = handle.channelHandle
        managed.eventCoordinator = eventCoordinator
        // The session runs from its launch, so it can reach ready, or end,
        // before this admission; the wired coordinators accept that
        // history now that the exact runtime owns the channel.
        managed.runtimeAdmitted = true
        if let pendingExit = hosted.pendingExit {
            hostedConnectionExitedLocked(
                handle, itemKey: itemKey, hosted: hosted,
                generation: generation, exit: pendingExit.exit,
                observedAtNanoseconds: pendingExit.observedAtNanoseconds)
            return
        }
        eventCoordinator.setDocumentNotificationHandler {
            [weak self] eventCoordinator in
            guard let self else { return }
            self.routeHostedConnectionDocuments(
                from: eventCoordinator, itemKey: itemKey, hosted: hosted,
                generation: generation)
        }
        RotorFSLog.connection.notice(
            "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) (\(managed.item.displayName, privacy: .private)) session hosted in the Agent (generation \(generation, privacy: .public)); waiting for ready")
    }

    private func finishCancelledHostedConnectionStartLocked(
        itemKey: ItemKey, hosted: HostedConnection,
        handle: RotorFSHostedConnectionHandle
    ) {
        // The exit callback releases the runtime whether or not an item
        // still owns this launch; only the stop request must not wait.
        handle.requestStop()
        guard let managed = items[itemKey],
              managed.hostedConnection === hosted else { return }
        if let pendingExit = hosted.pendingExit {
            // The session already ended and reported its only exit before
            // this stale admission; complete it now, or the owner would
            // keep the connection's process forever.
            hostedConnectionExitedLocked(
                handle, itemKey: itemKey, hosted: hosted,
                generation: hosted.generation, exit: pendingExit.exit,
                observedAtNanoseconds: pendingExit.observedAtNanoseconds)
            return
        }
        if managed.state == .starting {
            managed.state = .stopping
        }
    }

    private func failHostedConnectionStartLocked(
        itemKey: ItemKey, hosted: HostedConnection, generation: Int,
        detail: String
    ) {
        guard let managed = items[itemKey],
              managed.hostedConnection === hosted else { return }
        hosted.exitHandled = true
        if managed.runtimeGeneration == generation,
           managed.state == .starting, managed.desired, !shuttingDown {
            managed.detail =
                "Could not start the hosted connection session: \(detail)"
        }
        completeHostedConnectionRemovalLocked(managed, hosted: hosted)
    }

    private func beginHostedConnectionStopLocked(
        _ managed: ManagedItem, hosted: HostedConnection
    ) {
        managed.state = .stopping
        hosted.handle?.requestStop()
        let itemKey = managed.item.key
        let generation = managed.runtimeGeneration
#if ROTORFS_SERVICE_TESTING
        let timeout = hostedConnectionStopTimeoutOverride ?? Self.hostedConnectionStopTimeout
#else
        let timeout = Self.hostedConnectionStopTimeout
#endif
        queue.asyncAfter(
            deadline: .now() + timeout) {
            [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.hostedConnection === hosted,
                  current.runtimeGeneration == generation else { return }
            self.markHostedConnectionOwnershipUnconfirmedLocked(
                current, hosted: hosted,
                detail: "RotorFS did not observe the hosted connection session stop within \(Int(timeout)) seconds.")
        }
    }

    /// A hosted session cannot be killed. While it has not ended, the
    /// connection stays owned and unconfirmed, the reconnect fence holds,
    /// no replacement can start, and the stop request is repeated on the
    /// ownership backoff ladder. The exit callback completes the removal
    /// whenever it arrives.
    private func markHostedConnectionOwnershipUnconfirmedLocked(
        _ managed: ManagedItem, hosted: HostedConnection, detail: String
    ) {
        guard managed.hostedConnection === hosted else { return }
        managed.connectionExactAbsenceRequired = true
        managed.state = .failed
        managed.detail = detail
        let itemKey = managed.item.key
        let generation = managed.runtimeGeneration
        let attempt = managed.ownershipRetryAttempt
        managed.ownershipRetryAttempt += 1
        let delay = attempt < Self.ownershipRetryDelays.count
            ? Self.ownershipRetryDelays[attempt]
            : Self.ownershipRetryCeiling
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.hostedConnection === hosted,
                  current.runtimeGeneration == generation else { return }
            hosted.handle?.requestStop()
            self.markHostedConnectionOwnershipUnconfirmedLocked(
                current, hosted: hosted, detail: detail)
        }
    }

    private func hostedConnectionExitedLocked(
        _ handle: RotorFSHostedConnectionHandle, itemKey: ItemKey,
        hosted: HostedConnection, generation: Int,
        exit: RotorFSHostedConnectionExit, observedAtNanoseconds: UInt64
    ) {
        guard let managed = items[itemKey],
              managed.hostedConnection === hosted,
              managed.runtimeGeneration == generation else {
            _ = handle.finish()
            return
        }
        guard hosted.handle === handle else {
            hosted.pendingExit = (exit, observedAtNanoseconds)
            return
        }
        guard !hosted.exitHandled else { return }
        hosted.exitHandled = true
        managed.runtimeExitObservedAtNanoseconds = min(
            managed.runtimeExitObservedAtNanoseconds ??
                observedAtNanoseconds,
            observedAtNanoseconds)
        if let fileHandle = managed.eventHandle,
           let eventCoordinator = managed.eventCoordinator {
            fileHandle.readabilityHandler = nil
            eventCoordinator.finish(
                from: fileHandle,
                observedAtNanoseconds: observedAtNanoseconds)
            if let source = eventCoordinator.takePerformanceSource() {
                managed.performanceSource = source
            }
            for document in eventCoordinator.takeDocuments() {
                guard managed.runtimeAdmitted,
                      case .connection(let connection) = managed.item
                else { continue }
                applyConnectionEventLocked(
                    document, managed: managed, connection: connection)
            }
        }
        captureTerminatingPerformanceLocked(
            managed, observedAtNanoseconds: observedAtNanoseconds)
        managed.eventHandle = nil
        managed.controlWriter = nil
        managed.eventCoordinator = nil
        // The runtime lease is the first thing a session takes, so one that
        // found it held — by a session still letting go of it, or by any
        // other holder — ends having written nothing and mounted nothing.
        // The Agent takes that status only from a session it admitted,
        // whose channel it has just read to the end and found empty:
        // anything written there means the lease was taken, and a session
        // that mounted a volume must never be able to skip the read that
        // finds it.
        let endedBusy = exit.status == RotorFSSessionExitStatus.busy &&
            managed.runtimeAdmitted && !hosted.reportedEvent
        // The module refused this resume for good: nothing resumes the
        // interruption after it, a press or an automatic attempt.
        if managed.connectionResumeInFlight,
           exit.status == RotorFSSessionExitStatus.resumeRefused,
           let interruption = managed.interruption {
            managed.connectionResumeRefusedEventID = interruption.eventID
            RotorFSLog.connection.notice(
                "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) event=resume_refused_for_good")
        }
        if managed.connectionStopConfirmed {
            RotorFSLog.connection.notice(
                "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) session exited status=\(exit.status, privacy: .public)")
        } else {
            // The session's detail can name its mount point.
            RotorFSLog.connection.error(
                "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) session exited without a confirmed stop status=\(exit.status, privacy: .public) detail=\(exit.detail ?? "none", privacy: .private)")
        }
        if managed.connectionStopConfirmed,
           managed.desired, !managed.restartPending {
            managed.desired = false
            // A stop the session confirmed while the connection was still
            // wanted is an administrative one whose volume is already
            // gone. Which side asked for it is not in the event, so the
            // row says only that the connection ended, and the press that
            // opens the folder again.
            managed.detail =
                "The connection ended. Click Connect to open the folder again."
        } else if managed.desired && !managed.restartPending {
            // A busy end is answered as a Reconnect pressed during an
            // unwind is: with a wait, and the next press.
            managed.detail = endedBusy
                ? Self.previousSessionStillEndingMessage(
                    name: managed.item.displayName)
                : exit.detail ??
                    "The hosted connection session exited unexpectedly with status \(exit.status)."
        } else if case .connection(let connection) = managed.item,
                  connection.mounted, !managed.connectionStopConfirmed,
                  let detail = exit.detail {
            // A stop that ended with the volume still mounted keeps the
            // session's own sentence.
            managed.detail = detail
        }
        guard handle.finish() else {
            markHostedConnectionOwnershipUnconfirmedLocked(
                managed, hosted: hosted,
                detail: "RotorFS could not release the ended hosted connection session.")
            return
        }
        completeHostedConnectionRemovalLocked(
            managed, hosted: hosted, endedBusy: endedBusy)
    }

    private func completeHostedConnectionRemovalLocked(
        _ managed: ManagedItem, hosted: HostedConnection,
        endedBusy: Bool = false
    ) {
        guard managed.hostedConnection === hosted else { return }
        retirementInputsChanged?()
        // Whatever this session's end settles below, an interruption it
        // leaves resumable is the automatic reconnect's to act on next.
        let resumeEnded = managed.connectionResumeInFlight
        defer {
            automaticReconnectAfterSessionLocked(
                managed, resumeEnded: resumeEnded)
            // A handover's press is answered by the resume that takes the
            // volume over, which starts just above. One still waiting here
            // asked a session that ended without handing anything over, or
            // whose resume could not start.
            finishConnectionUpgradeLocked(
                managed,
                refusal: "The connection to \u{201C}\(managed.item.displayName)\u{201D} ended before RotorFS could upgrade it.")
        }
        var unreportedEnd: RotorFSConnectionRecord?
        // A session that ended busy mounted nothing, so it leaves the fence
        // and the mount table as the press found them: a volume standing
        // under this connection's UUID is the lease holder's, and reading
        // it as one this session left behind would fence a healthy
        // connection and announce an interruption that never happened.
        // A connect that ended busy still counts as a stop its session
        // confirmed: the inventory reload the App runs every few seconds
        // records a mounted volume no session owns
        // unless the connection's last session accounted for itself, and
        // this one did — it took nothing. A resume leaves the interruption
        // it was pressed on exactly as it was.
        if endedBusy {
            if managed.interruption == nil {
                managed.connectionStopConfirmed = true
            }
        } else if case .connection(let connection) = managed.item {
            if !managed.connectionStopConfirmed {
                managed.connectionExactAbsenceRequired = true
            }
            if managed.connectionStopConfirmed &&
                    managed.connectionExactAbsenceRequired &&
                    connection.mounted {
                // The session ended on request and reported the volume
                // still mounted. That is the designed sandbox end state,
                // not an interruption: the data path is down and the fence
                // holds until the user's eject proves the volume absent.
            } else if managed.connectionStopConfirmed &&
                    !managed.connectionExactAbsenceRequired {
                // The session proved exact absence itself.
            } else if managed.interruption == nil {
                // A session that mounted a volume and ended before it
                // could say where it stands leaves the saved record
                // reading unmounted, and the mount table this Agent reads
                // for itself can be as unreadable as the one that session
                // gave up on. The Agent's own reading settles both, once
                // the session's handles are released below. A table that
                // proves the volume gone needs nothing: the connection
                // stops there, and the name of a directory nothing can be
                // mounted through goes with it.
                if connection.mounted ||
                        connectionNeedsMountOutcomeLocked(
                            managed, connectionID: connection.id) {
                    unreportedEnd = connection
                } else {
                    Self.releaseRetainedSessionDirectoryLocked(managed)
                    managed.connectionStopConfirmed = true
                    managed.connectionExactAbsenceRequired = false
                }
            } else {
                // A reported interruption can truthfully leave the exact
                // mount present. Only an absent-mount proof can clear
                // reconnect safety.
                managed.connectionExactAbsenceRequired = true
            }
        }
        // The runtime and the owner object reference each other through the
        // exit callback; release the runtime here so a stopped generation
        // does not outlive its removal.
        hosted.handle = nil
        managed.hostedConnection = nil
        managed.connectionResumeInFlight = false
        managed.ownershipRetryAttempt = 0
        managed.runtimeGeneration = nil
        managed.runtimeAdmitted = false
        let exitObservedAtNanoseconds = managed.runtimeExitObservedAtNanoseconds
        managed.runtimeExitObservedAtNanoseconds = nil
        managed.eventHandle?.readabilityHandler = nil
        managed.eventHandle = nil
        managed.controlWriter = nil
        managed.eventCoordinator = nil

        // The session has ended and released its handles: what the mount
        // table says now is the whole answer.
        if let connection = unreportedEnd {
            guard let interruption = recordConnectionMountOutcomeLocked(
                managed, connection: connection,
                cause: .supervisingProcessEnded,
                reason: .sessionEndedWithoutReport,
                exitObservedAtNanoseconds: exitObservedAtNanoseconds,
                publish: false) else { return }
            // As for an interruption the session reported: a volume a
            // resume can still reach holds its banner for the ladder the
            // deferred call above begins.
            let held = interruption.mountOutcome == .exactPresent &&
                managed.connectionSessionDirectory != nil &&
                beginAutomaticReconnectLocked(
                    managed, eventID: interruption.eventID)
            if !held {
                publishConnectionInterruptionLocked(
                    managed, interruption: interruption,
                    connection: connection)
            }
            return
        }
        if !managed.desired || shuttingDown {
            if managed.connectionExactAbsenceRequired {
                managed.restartPending = false
                // A stop the session reported cleanly, with the volume
                // left behind, is stopped. Only an unproved end is Needs
                // Attention.
                let volumeLeftMounted: Bool
                if case .connection(let connection) = managed.item {
                    volumeLeftMounted =
                        managed.connectionStopConfirmed && connection.mounted
                } else {
                    volumeLeftMounted = false
                }
                managed.state = volumeLeftMounted ? .stopped : .failed
                if managed.detail?.isEmpty != false {
                    managed.detail =
                        "RotorFS Connection Needs Attention. RotorFS has not proved the previous exact mount absent."
                }
                return
            }
            if case .connection(let connection) = managed.item,
               connection.mounted, !managed.connectionStopConfirmed {
                managed.state = .failed
                if managed.detail?.isEmpty != false {
                    managed.detail =
                        "The connection session ended without confirming that the mount was removed."
                }
                return
            }
            managed.restartPending = false
            managed.state = .stopped
            if !(managed.connectionStopConfirmed &&
                    managed.detail?.isEmpty == false) {
                managed.detail = nil
            }
            removeRetiredItemIfTerminalLocked(managed)
            return
        }
        if managed.restartPending {
            if case .connection(let connection) = managed.item,
               connection.mounted, !managed.connectionStopConfirmed {
                managed.restartPending = false
                managed.desired = false
                managed.state = .failed
                if managed.detail?.isEmpty != false {
                    managed.detail =
                        "The connection session ended without confirming that the mount was removed."
                }
                return
            }
            managed.restartPending = false
            startLocked(managed)
            return
        }
        managed.state = .failed
        if managed.detail?.isEmpty != false {
            managed.detail =
                "The hosted connection session stopped before becoming ready."
        }
        scheduleRetryLocked(managed)
    }

    private func routeHostedConnectionDocuments(
        from eventCoordinator: RotorFSConnectionEventCoordinator,
        itemKey: ItemKey, hosted: HostedConnection, generation: Int
    ) {
        connectionDocumentRouteTestInterleave?()
        // The documents are taken on the supervisor queue so the exit
        // report, which drains the same coordinator, cannot lose a final
        // event to a route that had already taken it.
        queue.async { [weak self] in
            let documents = eventCoordinator.takeDocuments()
            guard let self, !documents.isEmpty,
                  let managed = self.items[itemKey],
                  managed.hostedConnection === hosted,
                  managed.runtimeGeneration == generation else { return }
            for document in documents {
                guard managed.runtimeAdmitted,
                      case .connection(let connection) = managed.item
                else { continue }
                self.applyConnectionEventLocked(
                    document, managed: managed, connection: connection)
            }
        }
    }

    private func stopLocked(_ managed: ManagedItem) {
        managed.generation += 1
        if let hostedShare = managed.hostedShare {
            beginHostedShareStopLocked(managed, hosted: hostedShare)
            return
        }
        if let hostedConnection = managed.hostedConnection {
            beginHostedConnectionStopLocked(
                managed, hosted: hostedConnection)
            return
        }
        if case .connection = managed.item,
           managed.connectionExactAbsenceRequired {
            managed.state = .failed
            if managed.detail?.isEmpty != false {
                managed.detail =
                    "RotorFS Connection Needs Attention. RotorFS has not proved the previous exact mount absent."
            }
            return
        }
        if case .connection(let connection) = managed.item,
           connection.mounted {
            managed.state = .failed
            if managed.detail?.isEmpty != false {
                managed.detail =
                    "The connection remains mounted without a supervising process."
            }
            return
        }
        managed.state = .stopped
        managed.detail = nil
        removeRetiredItemIfTerminalLocked(managed)
    }

    private static let ownershipRetryDelays: [Double] = [1, 2, 5, 10, 30]
    private static let ownershipRetryCeiling: Double = 60

    private func applyShareEventLocked(
        _ document: RotorFSObservedDocument,
        managed: ManagedItem, share: RotorFSShareRecord
    ) {
        let event: RotorFSShareRuntimeEvent
        do {
            event = try JSONDecoder().decode(
                RotorFSShareRuntimeEvent.self, from: document.data)
        } catch {
            markRuntimeSessionsStaleLocked(
                managed,
                "The RotorFS inventory emitted invalid share runtime JSON.",
                error: error)
            return
        }
        guard event.shareID == share.id else {
            markRuntimeSessionsStaleLocked(
                managed,
                "The RotorFS inventory emitted a share runtime event for an unexpected share ID.")
            return
        }

        switch event.event {
        case "session_connected", "session_disconnected":
            RotorFSLog.share.notice(
                "share \(share.id.uuidString.lowercased(), privacy: .public) event=\(event.event, privacy: .public) trust=\(event.trustID?.uuidString.lowercased() ?? "none", privacy: .private) fingerprint=\(event.clientFingerprint ?? "none", privacy: .private) access=\(event.access?.rawValue ?? "none", privacy: .public) transport=\(event.runtimeTransport ?? "none", privacy: .public)")
        default:
            RotorFSLog.share.notice(
                "share \(share.id.uuidString.lowercased(), privacy: .public) event=\(event.event, privacy: .public)")
        }
        // A share that became ready or lost a session may be what a
        // replaced Agent was waiting for.
        defer { retirementInputsChanged?() }
        switch event.event {
        case "share_ready":
            guard managed.hostedShare != nil,
                  managed.runtimeAdmitted,
                  managed.state == .starting ||
                    managed.state == .running else {
                markRuntimeSessionsStaleLocked(
                    managed,
                    "The RotorFS inventory emitted ready outside its admitted generation.")
                return
            }
            managed.state = .running
            managed.restartFailureStops = false
            managed.runtimeSessions = []
            managed.runtimeSessionError = nil
            if let source = managed.eventCoordinator?
                .performanceSourceReference() {
                managed.performanceSource = source
            } else if let telemetryPath = managed.hostedShare?.directory
                .telemetryPath {
                managed.performanceSource = try?
                    RotorFSPerformanceCounterReader.Source(path: telemetryPath)
            }
            if let hostedShare = managed.hostedShare {
                scheduleHealthyRetryResetLocked(managed, hosted: hostedShare)
            }
        case "session_connected", "session_disconnected":
            guard let trustID = event.trustID,
                  trustID != UUID(uuidString:
                    "00000000-0000-0000-0000-000000000000")!,
                  let fingerprint = event.clientFingerprint.flatMap(
                Self.normalizedFingerprint),
                  let access = event.access,
                  let transport = event.runtimeTransport,
                  rotorFSRuntimeTransportIsValid(transport) else {
                markRuntimeSessionsStaleLocked(
                    managed,
                    "The RotorFS inventory emitted an invalid authenticated session event.")
                return
            }
            let session = RotorFSServiceRuntimeSession(
                shareID: share.id, trustID: trustID,
                clientFingerprint: fingerprint,
                access: access, runtimeTransport: transport,
                linkClass: event.linkClass)
            var sessions = managed.runtimeSessions ?? []
            sessions.removeAll {
                $0.shareID == share.id &&
                    $0.trustID == trustID
            }
            if event.event == "session_connected" {
                if managed.performanceSource == nil {
                    if let source = managed.eventCoordinator?
                        .performanceSourceReference() {
                        managed.performanceSource = source
                    } else if let telemetryPath = managed.hostedShare?
                        .directory.telemetryPath {
                        managed.performanceSource = try?
                            RotorFSPerformanceCounterReader.Source(
                                path: telemetryPath)
                    }
                }
                // Every change of the session set is a checkpoint: the
                // counter values at the instant the share's owner set
                // changed, so the App charges the Mac its live counter
                // names only for the bytes after it and keeps the bytes
                // before it with the link. A checkpoint names no Mac.
                recordObservedPerformanceCheckpointLocked(
                    document, managed: managed, kind: .share,
                    isFinal: false)
                sessions.append(session)
                sessions.sort {
                    if $0.trustID != $1.trustID {
                        return $0.trustID.uuidString < $1.trustID.uuidString
                    }
                    return $0.clientFingerprint < $1.clientFingerprint
                }
            } else if sessions.isEmpty {
                recordObservedPerformanceCheckpointLocked(
                    document, managed: managed, kind: .share,
                    isFinal: true)
                managed.performanceSource = nil
            } else {
                recordObservedPerformanceCheckpointLocked(
                    document, managed: managed, kind: .share,
                    isFinal: false)
            }
            managed.runtimeSessions = sessions
        case "control_result":
            markRuntimeSessionsStaleLocked(
                managed,
                "The RotorFS inventory emitted an unexpected or mismatched control result.")
        default:
            markRuntimeSessionsStaleLocked(
                managed,
                "The RotorFS inventory emitted an unknown share runtime event '\(event.event)'.")
        }
    }

    private func markRuntimeSessionsStaleLocked(
        _ managed: ManagedItem, _ detail: String, error: Error? = nil
    ) {
        RotorFSLog.share.error(
            "share \(managed.item.id.uuidString.lowercased(), privacy: .public) sessions are stale: \(detail, privacy: .public) \(error?.localizedDescription ?? "", privacy: .private)")
        managed.runtimeSessionError =
            error.map { "\(detail) \($0.localizedDescription)" } ?? detail
    }

    private func applyConnectionEventLocked(
        _ document: RotorFSObservedDocument, managed: ManagedItem,
        connection: RotorFSConnectionRecord
    ) {
        managed.hostedConnection?.reportedEvent = true
        let event: RotorFSConnectionRuntimeEvent
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            event = try decoder.decode(
                RotorFSConnectionRuntimeEvent.self, from: document.data)
        } catch {
            rejectConnectionEventLocked(
                managed, "The RotorFS inventory emitted an invalid connection event.",
                error: error)
            return
        }
        guard event.connectionID == connection.id,
              event.peerTrustID == connection.peerTrustID,
              event.remoteShareID == connection.remoteShareID else {
            rejectConnectionEventLocked(
                managed, "The RotorFS inventory emitted a connection event for an unexpected saved connection.")
            return
        }

        // Connect refreshes these cached presentation fields from the
        // authenticated peer catalog before it emits its first runtime event.
        // The Agent can still hold the launch snapshot at that point. The
        // admitted session is authoritative for the refreshed cache and
        // for the system-chosen mount location, while the UUID triple above
        // remains the exact saved-connection fence.
        let eventConnection = RotorFSConnectionRecord(
            id: connection.id, peerTrustID: connection.peerTrustID,
            remoteShareID: connection.remoteShareID,
            cachedPeerName: event.cachedPeerName,
            cachedShareName: event.cachedShareName,
            cachedPort: connection.cachedPort,
            mountPath: event.mountPath, mounted: connection.mounted,
            cachedAccess: event.cachedAccess,
            catalogObservedAt: connection.catalogObservedAt,
            trustState: connection.trustState,
            runtimeTransport: connection.runtimeTransport,
            routeClass: connection.routeClass,
            runtimeAccess: event.mounted ? (event.runtimeAccess ?? connection.runtimeAccess) : nil)

        if let interruption = event.interruption,
           interruption.connectionID != connection.id {
            rejectConnectionEventLocked(
                managed, "The RotorFS inventory emitted an interruption for another connection.")
            return
        }

        func recordFinalPerformance() {
            if document.performanceCounter != nil {
                recordObservedPerformanceCheckpointLocked(
                    document, managed: managed, kind: .connection,
                    isFinal: true)
            } else {
                capturePerformanceCheckpointLocked(
                    managed, kind: .connection,
                    observedAtNanoseconds:
                        document.observedAtNanoseconds,
                    isFinal: true)
            }
            managed.performanceSource = nil
            managed.connectionTelemetryPath = nil
        }

        switch event.event {
        case "connection_mounted":
            // The volume is on the machine, mounted through the socket
            // path inside the session directory this event names, and
            // nothing is ready yet: the session has still to prove where
            // the volume stands, which is the read that can fail. So this
            // records the name and the credential's effective access —
            // the mount outcome, location and transport are for events that
            // can honestly report them — and the name is what lets a
            // volume that mounted under a table its session could not
            // read be resumed instead of ejected. A resume emits none:
            // its directory is the one the Agent handed it.
            guard event.mounted, event.mountPath.isEmpty,
                  event.stopReason == nil, event.interruption == nil,
                  event.runtimeTransport == nil, event.routeClass == nil,
                  let sessionDirectory = event.sessionDirectory,
                  !sessionDirectory.isEmpty,
                  let shardingPolicy = event.shardingPolicy,
                  !managed.connectionResumeInFlight,
                  managed.hasProcess,
                  managed.runtimeAdmitted,
                  managed.state == .starting || managed.state == .running
            else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an invalid mounted event.")
                return
            }
            managed.connectionSessionDirectory = sessionDirectory
            managed.connectionShardingPolicy = shardingPolicy
            // If inspection fails before ready, the Agent's own record must
            // describe the access this volume actually received, not its
            // catalog grant.
            if let access = event.runtimeAccess {
                var mountedConnection = connection
                mountedConnection.runtimeAccess = access
                managed.item = .connection(mountedConnection)
            }

        case "connection_ready":
            guard event.mounted,
                  event.stopReason == nil, event.interruption == nil,
                  event.runtimeTransport.map(
                    rotorFSRuntimeTransportIsValid) == true,
                  event.mountPath.hasPrefix("/"),
                  event.mountPath != "/",
                  managed.hasProcess,
                  managed.runtimeAdmitted,
                  managed.state == .starting || managed.state == .running
            else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an invalid ready event.")
                return
            }
            // A mount never changes transport or link under itself —
            // except across the one press that resumes it. A resume
            // selects its route from the network as it is now, so the
            // cable-pull case arrives here as RDMA giving way to TCP on
            // the same volume, and a route that moved from the office
            // Ethernet to Wi-Fi arrives as the same transport over a
            // different link.
            if connection.mounted, !managed.connectionResumeInFlight,
               connection.runtimeTransport != event.runtimeTransport ||
                connection.routeClass != event.routeClass {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory tried to change transport or link while the mount was active.")
                return
            }
            if managed.connectionResumeInFlight {
                // The resume proved the volume present and the module
                // took its credential. The interruption is over, and with
                // it the fence that was waiting for the eject.
                managed.connectionResumeInFlight = false
                managed.interruption = nil
                managed.connectionExactAbsenceRequired = false
                // The folder is back, so the banner a ladder was holding
                // for it is never posted. If the volume drops again soon,
                // its next banner is not held.
                if let ladder = managed.automaticReconnect,
                   !ladder.upgrade, !ladder.laneLost {
                    managed.automaticReconnectTook = monotonicClock()
                }
                managed.automaticReconnect = nil
            }
            // The lane count is the session's own, set on every ready
            // including a resume's, which can come back over fewer lanes
            // or none: it is never carried over from the session before.
            var readyConnection = eventConnection.withLiveState(
                mounted: true, trustState: event.trustState,
                runtimeTransport: event.runtimeTransport,
                routeClass: event.routeClass)
            readyConnection.readLanes = event.runtimeTransport == "rdma"
                ? event.readLanes.flatMap { (1...4).contains($0) ? $0 : nil }
                : nil
            managed.item = .connection(readyConnection)
            managed.state = .running
            // A running folder is what a faster link would be found for.
            startInterfaceChangeWatcherLocked()
            if let telemetryPath = event.telemetryPath {
                managed.connectionTelemetryPath = telemetryPath
            }
            // The coordinator mapped the page as this event entered its
            // private stream and acknowledged the acquisition there, so
            // by the time the event reaches this queue the session's
            // broker may already have unlinked the pathname: the open map
            // is what the connection is metered by, and the item takes a
            // reference to it rather than a second map of its own, so the
            // coordinator keeps the one it reads the final counters from.
            // The acquisition is one-shot and can lose the race with the
            // extension creating the page; the retained path is what
            // heals that, here and at every later sample, instead of
            // leaving the session unmetered for its whole life.
            if managed.performanceSource == nil {
                if let source = managed.eventCoordinator?
                    .performanceSourceReference() {
                    managed.performanceSource = source
                } else if let telemetryPath = managed.connectionTelemetryPath {
                    managed.performanceSource = try?
                        RotorFSPerformanceCounterReader.Source(
                            path: telemetryPath)
                }
            }
            recordObservedPerformanceCheckpointLocked(
                document, managed: managed, kind: .connection,
                isFinal: false)
            // A folder that runs over the network because its Thunderbolt
            // port had no RDMA queue pair to give says so while it runs:
            // nothing failed, and the person can free the port. The next
            // ready event, a resume's, says where that session landed.
            managed.detail = nil
            if event.queuePairsUnavailable == true,
               event.runtimeTransport != "rdma" {
                managed.connectionRouteNote =
                    RotorFSQueuePairsUnavailable.message
                RotorFSLog.connection.notice(
                    "connection \(eventConnection.id.uuidString.lowercased(), privacy: .public) event=rdma_queue_pairs_unavailable")
            } else {
                managed.connectionRouteNote = nil
            }

        case "connection_stopped":
            // A stop that leaves the volume mounted is the sandbox's
            // designed end state, not an interruption: the session tears
            // the data path down and says the volume is still there. Only
            // an administrative stop may report it — a requested Stop
            // never reaches a mounted connection, and an eject is by
            // definition the volume going away.
            guard event.runtimeTransport == nil, event.routeClass == nil,
                  event.interruption == nil,
                  event.stopReason == .administrative ||
                    (!event.mounted &&
                        (event.stopReason == .ejected ||
                         event.stopReason == .mountDisappeared)) else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an invalid stopped event.")
                return
            }
            recordFinalPerformance()
            let volumeLeftMounted = event.mounted
            managed.item = .connection(eventConnection.withLiveState(
                mounted: volumeLeftMounted, trustState: event.trustState,
                runtimeTransport: nil, routeClass: nil))
            if event.stopReason == .ejected ||
                event.stopReason == .mountDisappeared || volumeLeftMounted {
                // An absent volume may have been ejected by the user or
                // removed after an extension failure. Neither absence nor
                // a volume that outlived its session authorizes a remount.
                managed.desired = false
                managed.restartPending = false
                managed.retryPending = false
                managed.retryAttempt = 0
            }
            managed.connectionStopConfirmed = true
            managed.connectionExactAbsenceRequired = volumeLeftMounted
            // A stop is the end of this connection's session, not an
            // interruption: nothing is left for a press to resume, so the
            // broker directory a previous interruption had this
            // connection keep names nothing any more. The ended session's
            // broker lets it go with itself; this lets go of the name the
            // Agent was holding for it, so a directory is not left under
            // the broker root for every reconnect the user made, and no
            // later readiness answer names a path that is gone.
            Self.releaseRetainedSessionDirectoryLocked(managed)
            if volumeLeftMounted {
                managed.state = .stopped
                managed.detail = Self.volumeLeftMountedMessage(
                    name: eventConnection.cachedShareName)
            } else {
                // A volume gone from the mount table is, almost always,
                // one the user ejected in Finder, which is how a folder is
                // disconnected. Its absence alone cannot say more, so the
                // connection ends quietly: the row goes back to Connect
                // with no sentence that would read as something wrong.
                managed.detail = nil
            }

        case "connection_handover_refused":
            // The volume kept its session: one that was stopping, whose
            // session had already failed, or that did not answer in time.
            // The connection runs on as it was.
            guard managed.connectionHandoverRequested,
                  event.mounted, event.stopReason == nil,
                  event.interruption == nil, managed.hasProcess
            else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an invalid handover refusal.")
                return
            }
            finishConnectionUpgradeLocked(
                managed,
                refusal: "RotorFS could not upgrade the connection to \u{201C}\(eventConnection.cachedShareName)\u{201D} right now. The folder stays connected as it was.")
#if ROTORFS_SERVICE_TESTING
            connectionHandoverRefusedTestObserver?()
#endif

        case "connection_interrupted":
            let expectedPreviousTransport = connection.runtimeTransport
            // A session never decides whether its own interruption can
            // be resumed — the kept directory, the trust epoch and this
            // session's own exit are all the Agent's to read — and it
            // cannot know that the Agent restarted or that it ended
            // without a report, so an event that claims any of these is
            // one RotorFS did not emit.
            guard event.stopReason == .interrupted,
                  var interruption = event.interruption,
                  !interruption.resumable,
                  interruption.cause != .agentRestarted,
                  interruption.cause != .handover ||
                    managed.connectionHandoverRequested,
                  interruption.diagnosticReason != .mountAdoptedAtAgentStart,
                  interruption.diagnosticReason != .sessionEndedWithoutReport,
                  interruption.previousTransport ==
                    expectedPreviousTransport else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an invalid interruption event.")
                return
            }
            let exactMountAbsent =
                interruption.mountOutcome == .exactAbsent
            let exactMountPresent =
                interruption.mountOutcome == .exactPresent
            guard event.mounted == exactMountPresent,
                  exactMountPresent
                    ? event.runtimeTransport == interruption.previousTransport
                    : event.runtimeTransport == nil else {
                rejectConnectionEventLocked(
                    managed, "The RotorFS inventory emitted an interruption event with inconsistent mount state.")
                return
            }
            interruption.sessionAccess = interruption.sessionAccess ??
                event.runtimeAccess ?? connection.runtimeAccess ?? eventConnection.cachedAccess
            recordFinalPerformance()
            managed.item = .connection(eventConnection.withLiveState(
                mounted: exactMountPresent,
                trustState: event.trustState,
                runtimeTransport: event.runtimeTransport,
                routeClass: event.routeClass))
            managed.desired = false
            managed.restartPending = false
            managed.retryPending = false
            managed.retryAttempt = 0
            managed.connectionStopConfirmed = exactMountAbsent
            // Install the reconnect fence while the exact session is
            // still in teardown. Session removal must not be the first fence.
            managed.connectionExactAbsenceRequired = !exactMountAbsent
            // The volume outlived its session, so the broker directory it
            // was mounted through outlived the broker: the session says
            // which one, and holding the name here is the whole of what
            // makes this connection resumable. Any other outcome left
            // nothing behind, and the name the mount announced goes with
            // it — the session's own broker has already removed the
            // directory, and letting go of a name that outlived it is
            // what keeps a later readiness answer from pointing at a path
            // that is gone.
            if exactMountPresent,
               let sessionDirectory = event.sessionDirectory {
                managed.connectionSessionDirectory = sessionDirectory
            } else {
                Self.releaseRetainedSessionDirectoryLocked(managed)
            }
            let shouldPublish = managed.interruption?.eventID !=
                interruption.eventID
            managed.interruption = interruption
            if interruption.cause != .handover {
                managed.fasterLinkLastMove = nil
            }
            managed.state = exactMountAbsent
                ? (managed.hasProcess ? .stopping : .stopped) : .failed
            managed.detail = !exactMountAbsent
                ? "RotorFS Connection Needs Attention. " +
                    interruption.detail
                : nil
            // A press that asked for a handover hears of it once the resume
            // that takes the volume over has started, when this session has
            // ended; one whose session was lost first hears that now.
            let handedOver = interruption.cause == .handover &&
                exactMountPresent &&
                managed.connectionSessionDirectory != nil
            // A lost link's volume is holding what apps ask of it for the
            // resume that downgrades its connection to the links still up.
            let laneLost = interruption.cause == .laneLost &&
                exactMountPresent &&
                managed.connectionSessionDirectory != nil
            if !handedOver, managed.connectionHandoverRequested {
                finishConnectionUpgradeLocked(
                    managed,
                    refusal: "The connection to \u{201C}\(eventConnection.cachedShareName)\u{201D} ended before RotorFS could upgrade it.")
            }
            if shouldPublish {
                // A volume that stayed mounted gets a ladder. A link that
                // returns in seconds needs no banner, so with the switch
                // on the banner waits for the first attempt, or for the
                // moment none can run. A handover's ladder and a lost
                // link's hold it whatever the switch says: nothing failed,
                // or a link is still up to carry the folder.
                let held = exactMountPresent &&
                    managed.connectionSessionDirectory != nil &&
                    (handedOver || laneLost
                        ? beginUpgradeResumeLocked(
                            managed, eventID: interruption.eventID,
                            laneLost: laneLost)
                        : beginAutomaticReconnectLocked(
                            managed, eventID: interruption.eventID))
                if !held {
                    publishConnectionInterruptionLocked(
                        managed, interruption: interruption,
                        connection: eventConnection)
                }
            }

        default:
            rejectConnectionEventLocked(
                managed, "The RotorFS inventory emitted an unknown connection runtime event '\(event.event)'.")
            return
        }
        // One line per accepted event; a rejected one is logged by the
        // rejection alone.
        RotorFSLog.connection.notice(
            "connection \(connection.id.uuidString.lowercased(), privacy: .public) event=\(event.event, privacy: .public) mounted=\(event.mounted, privacy: .public) transport=\(event.runtimeTransport ?? "none", privacy: .public) stopReason=\(event.stopReason?.rawValue ?? "none", privacy: .public)")
    }

    /// An event the inventory must not have emitted: the detail says so,
    /// and the log keeps the reason once a later event overwrites it.
    private func rejectConnectionEventLocked(
        _ managed: ManagedItem, _ reason: String, error: Error? = nil
    ) {
        managed.detail = error.map { "\(reason) \($0.localizedDescription)" } ?? reason
        RotorFSLog.connection.error(
            "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) event rejected: \(reason, privacy: .public) \(error?.localizedDescription ?? "", privacy: .private)")
    }

    /// Records where a connection's volume stands when RotorFS learns it
    /// from the mount table rather than from the session: a session that
    /// ended without saying, or a volume a replacement Agent found still
    /// mounted. RotorFS never unmounts it; a volume still standing waits
    /// for the user's eject in Finder, which `settleAbsentConnectionMountLocked`
    /// resolves under the same event. Publishes the notice unless the
    /// caller gathers it, and returns what it recorded.
    @discardableResult
    private func recordConnectionMountOutcomeLocked(
        _ managed: ManagedItem, connection: RotorFSConnectionRecord,
        cause: RotorFSConnectionInterruptionCause,
        reason: RotorFSConnectionInterruptionDiagnosticReason,
        exitObservedAtNanoseconds: UInt64? = nil,
        publish: Bool = true
    ) -> RotorFSConnectionInterruption? {
        guard !managed.connectionStopConfirmed, managed.interruption == nil
        else { return nil }
        let observedAtNanoseconds =
            exitObservedAtNanoseconds ?? monotonicClock()
        let sampledAtNanoseconds = monotonicClock()
        let elapsedNanoseconds =
            sampledAtNanoseconds >= observedAtNanoseconds
                ? sampledAtNanoseconds - observedAtNanoseconds : 0
        let occurredAt = Date().addingTimeInterval(
            -TimeInterval(elapsedNanoseconds) /
                TimeInterval(TLMonotonicTimePolicy.nanosecondsPerSecond))
        let mountOutcome: RotorFSConnectionInterruptionMountOutcome
        let detail: String
        let restarted = cause == .agentRestarted
        switch connectionExactMountInspector(connection.id) {
        case .present(_, let brokerDirectories):
            mountOutcome = .exactPresent
            if restarted {
                managed.connectionAdoptedSessionDirectories = brokerDirectories
            }
            detail = restarted
                ? "RotorFS restarted and the volume is still mounted."
                : "The connection process ended and the volume is still mounted."
        case .absent:
            mountOutcome = .exactAbsent
            detail = restarted
                ? "RotorFS restarted after the volume was already gone."
                : "The connection process ended after the volume was already gone."
        case .unavailable(let why):
            mountOutcome = .unproved
            detail = (restarted
                ? "RotorFS restarted"
                : "The connection process ended") +
                ", and RotorFS could not read the mount table: \(why)"
        }
        let interruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: connection.id,
            occurredAt: occurredAt,
            previousTransport: connection.runtimeTransport,
            cause: cause, mountOutcome: mountOutcome, detail: detail,
            resumable: false,
            sessionAccess: connection.runtimeAccess ?? connection.cachedAccess,
            diagnosticReason: reason)
        let exactMountAbsent = mountOutcome == .exactAbsent
        let exactMountPresent = mountOutcome == .exactPresent
        managed.desired = false
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.connectionStopConfirmed = exactMountAbsent
        managed.connectionExactAbsenceRequired = !exactMountAbsent
        managed.item = .connection(connection.withLiveState(
            mounted: exactMountPresent,
            trustState: "pinned_unverified",
            runtimeTransport: exactMountPresent ? connection.runtimeTransport : nil,
            routeClass: exactMountPresent ? connection.routeClass : nil))
        // The session ended without reporting anything, so this reading
        // decides the directory that session claimed at its mount. An
        // exact volume still standing is the one thing a press can resume,
        // through the socket path inside that directory, so the name is
        // kept. Every other outcome lets it go: the resume verb refuses an
        // unproved volume, so a directory kept on one could never be named
        // again.
        if !exactMountPresent {
            Self.releaseRetainedSessionDirectoryLocked(managed)
        }
        managed.interruption = interruption
        // No handover ends this way.
        managed.fasterLinkLastMove = nil
        managed.state = exactMountAbsent
            ? (managed.hasProcess ? .stopping : .stopped) : .failed
        managed.detail = exactMountAbsent
            ? nil : "RotorFS Connection Needs Attention. " + detail
        if publish {
            connectionInterruptionPublisher(
                Self.interruptionForNotification(interruption, managed),
                interruption.sessionAccess ?? connection.cachedAccess,
                interruptionTrustLocked(connection),
                Self.interruptionSubject(connection))
        }
        if exactMountAbsent, !managed.hasProcess {
            removeRetiredItemIfTerminalLocked(managed)
        }
        return interruption
    }

    /// Exact absence after a session ends settles the mount fence, but
    /// cannot distinguish a Finder eject from extension termination or
    /// another OS-driven removal. Resolve it without assigning a cause.
    ///
    /// It keeps the interruption it finds: a new event id would invalidate
    /// any Dismiss the user has on screen, and a second notification would
    /// say nothing the first did not.
    ///
    /// Absence here means `findExactMounts` found no record whose source
    /// parses as this connection's UUID, and only a proved `.absent` may
    /// reach here.
    @discardableResult
    private func settleAbsentConnectionMountLocked(_ managed: ManagedItem) -> Bool {
        guard case .connection(let connection) = managed.item else {
            return false
        }
        // Status polls resolve again after the volume is gone; only the
        // resolution that actually settles something is news.
        let settlesSomething = connection.mounted ||
            managed.connectionExactAbsenceRequired ||
            managed.interruption.map { $0.mountOutcome != .exactAbsent }
                ?? false
        managed.item = .connection(connection.withLiveState(
            mounted: false, trustState: connection.trustState,
            runtimeTransport: nil, routeClass: nil))
        managed.connectionExactAbsenceRequired = false
        managed.connectionStopConfirmed = true
        managed.connectionFailureAwaitsExplicitRetry = false
        Self.releaseRetainedSessionDirectoryLocked(managed)
        managed.desired = false
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        // The connection really was interrupted, and the volume really is
        // gone now. Keep the same event so a Dismiss already on screen
        // still matches, and let the outcome carry the news; republishing
        // would notify the user twice about one event.
        // Only an interruption that was actually waiting on the volume has
        // news to carry. One that already proved absence never left a
        // volume behind, and rewriting it would discard its original
        // explanation without a new mount outcome to report.
        if let prior = managed.interruption,
           prior.mountOutcome != .exactAbsent {
            managed.interruption = RotorFSConnectionInterruption(
                eventID: prior.eventID, connectionID: prior.connectionID,
                occurredAt: prior.occurredAt,
                previousTransport: prior.previousTransport,
                cause: prior.cause, mountOutcome: .exactAbsent,
                detail: Self.mountAbsenceResolvedInterruptionDetail,
                resumable: false,
                sessionAccess: prior.sessionAccess,
                diagnosticReason: prior.diagnosticReason)
        }
        if settlesSomething {
            RotorFSLog.interruption.notice(
                "connection \(connection.id.uuidString.lowercased(), privacy: .public) mount absent; interruption \(managed.interruption?.eventID.uuidString.lowercased() ?? "none", privacy: .public) resolved")
        }
        managed.state = .stopped
        managed.detail = nil
        removeRetiredItemIfTerminalLocked(managed)
        return true
    }

    /// Lets go of the broker session directory a connection kept, for the
    /// moment the connection stops for good: a session that reported its
    /// own stop, a proved mount absence, a forgotten record, a revoked trust, the
    /// Agent shutting down. Nothing is listening on the socket inside it,
    /// and the volume it belonged to is either gone or no longer
    /// RotorFS's to resume.
    private static func releaseRetainedSessionDirectoryLocked(
        _ managed: ManagedItem
    ) {
        managed.connectionShardingPolicy = nil
        let adopted = managed.connectionAdoptedSessionDirectories
        managed.connectionAdoptedSessionDirectories = []
        for name in adopted {
            TLCredentialBroker.removeRetainedSessionDirectory(named: name)
        }
        guard let name = managed.connectionSessionDirectory else { return }
        managed.connectionSessionDirectory = nil
        TLCredentialBroker.removeRetainedSessionDirectory(named: name)
    }

    /// The reconnect fence is held both by a volume RotorFS can see and by
    /// states where it simply could not prove anything — an unreadable
    /// mount table, someone else's mount on the path. Only the first is
    /// the user's to eject, so only the first says so.
    private static func reconnectFenceMessageLocked(
        _ managed: ManagedItem
    ) -> String {
        if case .connection(let connection) = managed.item,
           connection.mounted {
            return ejectFirstMessage(name: managed.item.displayName)
        }
        return "RotorFS could not confirm that the previous \u{201C}\(managed.item.displayName)\u{201D} volume is gone. If it is still in Finder, eject it, then connect again."
    }

    /// Whether a session that ended without saying where its volume stands
    /// needs its outcome recorded: a table that still holds the exact
    /// mount does, and so does one this Agent could not read, because
    /// neither has proved the volume gone. A proved absence needs nothing.
    private func connectionNeedsMountOutcomeLocked(
        _ managed: ManagedItem, connectionID: UUID
    ) -> Bool {
        switch connectionExactMountInspector(connectionID) {
        case .present, .unavailable: return true
        case .absent: return false
        }
    }

    /// Reads the mount table only when something is actually fenced, so
    /// the common path costs nothing.
    @discardableResult
    private func resolveConnectionMountAbsenceLocked(
        _ managed: ManagedItem
    ) -> Bool {
        guard !managed.hasProcess,
              case .connection(let connection) = managed.item,
              managed.connectionExactAbsenceRequired ||
                managed.interruption != nil || connection.mounted
        else { return false }
        // Only proved absence clears the fence. An inspection RotorFS
        // could not perform is not an absence.
        guard case .absent =
                connectionExactMountInspector(connection.id) else {
            return false
        }
        return settleAbsentConnectionMountLocked(managed)
    }

    @discardableResult
    private func stopAfterReloadFailureLocked(
        _ managed: ManagedItem
    ) -> Bool {
        guard managed.item.isShare, managed.restartFailureStops else {
            return false
        }
        managed.restartFailureStops = false
        managed.desired = false
        managed.restartPending = false
        managed.retryPending = false
        managed.retryAttempt = 0
        managed.state = .stopped
        managed.runtimeSessions = []
        return true
    }

    private func scheduleRetryLocked(_ managed: ManagedItem) {
        guard managed.desired else { return }
        guard managed.item.isShare else {
            managed.desired = false
            managed.connectionFailureAwaitsExplicitRetry = true
            managed.retryPending = false
            managed.retryAttempt = 0
            return
        }
        guard !shuttingDown,
              !managed.removedFromInventory,
              !managed.retryPending else { return }
        let delays: [Double] = [1, 2, 5, 10, 30]
        let delay = delays[min(managed.retryAttempt, delays.count - 1)]
        managed.retryAttempt += 1
        managed.retryPending = true
        managed.generation += 1
        let generation = managed.generation
        let itemKey = managed.item.key
        scheduleLocked(.shareRetry, itemID: itemKey.id, after: delay) {
            [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.generation == generation,
                  current.desired, !current.hasProcess else { return }
            current.retryPending = false
            self.startLocked(current)
        }
    }

    /// Runs `body` on the supervisor queue `delay` seconds from now. A
    /// service test can take the timer and fire it itself
    /// (`timerTestScheduler`).
    private func scheduleLocked(
        _ kind: TimerKind, itemID: UUID, after delay: TimeInterval,
        _ body: @escaping @Sendable () -> Void
    ) {
#if ROTORFS_SERVICE_TESTING
        let queue = self.queue
        if let scheduler = timerTestScheduler,
           scheduler(kind, itemID, delay, { queue.async(execute: body) }) {
            return
        }
#endif
        queue.asyncAfter(deadline: .now() + delay, execute: body)
    }

    // MARK: - Automatic reconnect

    /// Whether `managed` still has the interruption `eventID` names and a
    /// volume a resume could ever bring back. It leaves out what can change
    /// on its own — the switch, a trust RotorFS could not read this moment,
    /// a pause, a mount table it could not read — so a ladder outlives
    /// those and its next rung looks again. What it checks ends the ladder:
    /// an eject, Forget, a removed trust, a resume the module refused for
    /// good, a person who disconnected the Mac, the Agent shutting down.
    private func automaticReconnectMayContinueLocked(
        _ managed: ManagedItem, eventID: UUID
    ) -> Bool {
        guard !shuttingDown, !managed.removedFromInventory,
              case .connection(let connection) = managed.item,
              connection.mounted,
              let interruption = managed.interruption,
              interruption.eventID == eventID,
              interruption.mountOutcome == .exactPresent,
              managed.connectionSessionDirectory != nil,
              managed.connectionResumeRefusedEventID != eventID,
              !managed.automaticReconnectWithdrawn
        else { return false }
        // A trust RotorFS could not read is not one that was removed.
        guard let trustedPeers else { return true }
        guard let peer = trustedPeers.first(where: {
            $0.id == connection.peerTrustID
        }) else { return false }
        return peer.state != .revoking && peer.state != .revoked
    }

    /// Whether `managed`'s interruption has attempts still coming on their
    /// own: the switch is on, its ladder runs, and the ladder's window is
    /// open. Past the window only an interface change starts an attempt,
    /// which RotorFS cannot promise, so the row and the banner then name
    /// the press instead.
    private func connectionReconnectsAutomaticallyLocked(
        _ managed: ManagedItem
    ) -> Bool {
        guard let interruption = managed.interruption,
              let ladder = managed.automaticReconnect,
              ladder.eventID == interruption.eventID, !ladder.windowClosed,
              automaticReconnectEnabled()
        else { return false }
        return automaticReconnectMayContinueLocked(
            managed, eventID: interruption.eventID)
    }

    /// Begins the ladder of an interruption that left its volume mounted,
    /// and says whether it holds the interruption's banner. It holds it
    /// with the switch on, unless the person disconnected the Mac, so that
    /// nothing will try, or the volume is dropping again within the flap
    /// window of an automatic reconnect that brought it back: a link that
    /// keeps dropping is news. A deadline posts a held banner regardless,
    /// so a session that is slow to end cannot keep it back.
    private func beginAutomaticReconnectLocked(
        _ managed: ManagedItem, eventID: UUID
    ) -> Bool {
        var ladder = newAutomaticReconnectLocked(managed, eventID: eventID)
        let hold = !ladder.flapping && automaticReconnectEnabled() &&
            !managed.automaticReconnectWithdrawn
        ladder.notificationHeld = hold
        managed.automaticReconnect = ladder
        guard hold else { return false }
        scheduleHeldInterruptionDeadlineLocked(managed, eventID: eventID)
        return true
    }

    /// Begins the ladder of a handover's interruption, or with `laneLost`
    /// a lost link's, holding its banner: its first attempt starts as soon
    /// as the session has ended (`automaticReconnectAfterSessionLocked`),
    /// and only if that attempt does not bring the volume back does the
    /// banner go out.
    private func beginUpgradeResumeLocked(
        _ managed: ManagedItem, eventID: UUID, laneLost: Bool = false
    ) -> Bool {
        var ladder = AutomaticReconnect(
            eventID: eventID, startedAtNanoseconds: monotonicClock())
        ladder.upgrade = !laneLost
        ladder.laneLost = laneLost
        ladder.notificationHeld = true
        managed.automaticReconnect = ladder
        scheduleHeldInterruptionDeadlineLocked(managed, eventID: eventID)
        return true
    }

    /// Posts the banner a ladder holds once the hold has lasted its
    /// longest, if nothing posted it or took it away first.
    private func scheduleHeldInterruptionDeadlineLocked(
        _ managed: ManagedItem, eventID: UUID
    ) {
        let itemKey = managed.item.key
        scheduleLocked(
            .heldBanner, itemID: itemKey.id,
            after: automaticReconnectSchedule.notificationHoldSeconds
        ) { [weak self] in
            guard let self, let current = self.items[itemKey],
                  current.automaticReconnect?.eventID == eventID
            else { return }
            self.publishHeldInterruptionLocked(current)
        }
    }

    /// A new ladder for the interruption `eventID` names, flapping when an
    /// automatic reconnect brought this volume back within the flap window.
    private func newAutomaticReconnectLocked(
        _ managed: ManagedItem, eventID: UUID
    ) -> AutomaticReconnect {
        let now = monotonicClock()
        let flapping = managed.automaticReconnectTook.map {
            Double(now >= $0 ? now - $0 : 0) / 1e9 <
                automaticReconnectSchedule.flapWindowSeconds
        } ?? false
        return AutomaticReconnect(
            eventID: eventID, startedAtNanoseconds: now, flapping: flapping)
    }

    /// Posts the banner a ladder held back, once, while its interruption
    /// is still the connection's.
    private func publishHeldInterruptionLocked(_ managed: ManagedItem) {
        guard var ladder = managed.automaticReconnect,
              ladder.notificationHeld else { return }
        ladder.notificationHeld = false
        managed.automaticReconnect = ladder
        guard !managed.removedFromInventory,
              let interruption = managed.interruption,
              interruption.eventID == ladder.eventID,
              case .connection(let connection) = managed.item
        else { return }
        publishConnectionInterruptionLocked(
            managed, interruption: interruption, connection: connection)
    }

    /// Runs once a connection's session has ended and released its
    /// handles. An interruption that can still be resumed gets its next
    /// rung scheduled; one nothing will resume gets the banner its ladder
    /// held. `resumeEnded` says the session was a resume, so it ended
    /// without the folder coming back: a failed attempt, which posts a
    /// held banner too.
    private func automaticReconnectAfterSessionLocked(
        _ managed: ManagedItem, resumeEnded: Bool
    ) {
        guard case .connection = managed.item, !managed.hasProcess else {
            return
        }
        guard let interruption = managed.interruption,
              automaticReconnectMayContinueLocked(
                managed, eventID: interruption.eventID) else {
            publishHeldInterruptionLocked(managed)
            return
        }
        // A handover's resume, and a lost link's, starts the moment the
        // session has ended: the volume is holding what apps ask of it
        // until this resume takes it over.
        if !resumeEnded, var ladder = managed.automaticReconnect,
           ladder.upgrade || ladder.laneLost, ladder.attempts == 0,
           ladder.eventID == interruption.eventID {
            ladder.attempts = 1
            managed.automaticReconnect = ladder
            let connectionID = managed.item.id.uuidString.lowercased()
            let trigger: AutomaticReconnectTrigger =
                ladder.upgrade ? .upgrade : .laneLost
            let refusal = startResumeLocked(
                managed, eventID: interruption.eventID)
            if ladder.upgrade {
                if refusal == nil {
                    managed.automaticReconnect?.upgradeResumeGeneration =
                        managed.runtimeGeneration
                }
                finishConnectionUpgradeLocked(managed, refusal: refusal)
            }
            if refusal == nil {
                RotorFSLog.connection.notice(
                    "connection \(connectionID, privacy: .public) event=auto_reconnect_attempt trigger=\(trigger.rawValue, privacy: .public) attempt=1")
                return
            }
            RotorFSLog.connection.notice(
                "connection \(connectionID, privacy: .public) event=auto_reconnect_refused trigger=\(trigger.rawValue, privacy: .public) attempt=1")
            publishHeldInterruptionLocked(managed)
        }
        if resumeEnded {
            publishHeldInterruptionLocked(managed)
        }
        scheduleAutomaticReconnectLocked(
            managed, interruption: interruption,
            trigger: resumeEnded ? .retry : .interruption, restart: false)
    }

    /// Schedules the next rung on `managed`'s ladder for `interruption`,
    /// replacing any timer it had. `restart` starts the ladder again from
    /// the bottom, after the settle wait: a link just came up. Every change
    /// replaces the timer, so a link that keeps changing gets its attempt
    /// once it has been quiet for the settle wait.
    private func scheduleAutomaticReconnectLocked(
        _ managed: ManagedItem,
        interruption: RotorFSConnectionInterruption,
        trigger: AutomaticReconnectTrigger, restart: Bool
    ) {
        let now = monotonicClock()
        var ladder = managed.automaticReconnect.flatMap {
            $0.eventID == interruption.eventID ? $0 : nil
        } ?? newAutomaticReconnectLocked(
            managed, eventID: interruption.eventID)
        if restart {
            ladder.attempts = 0
            ladder.startedAtNanoseconds = now
            ladder.windowClosed = false
        }
        ladder.timer += 1
        let delay = restart
            ? automaticReconnectSchedule.settleSeconds
            : automaticReconnectSchedule.delay(
                beforeAttempt: ladder.attempts,
                elapsedNanoseconds: now >= ladder.startedAtNanoseconds
                    ? now - ladder.startedAtNanoseconds : 0)
        startInterfaceChangeWatcherLocked()
        guard let delay else {
            // The window is over. The next attempt waits for a link to
            // come up, which starts the ladder again.
            if !ladder.windowClosed {
                ladder.windowClosed = true
                RotorFSLog.connection.notice(
                    "connection \(managed.item.id.uuidString.lowercased(), privacy: .public) event=auto_reconnect_waiting reason=window_closed attempts=\(ladder.attempts, privacy: .public)")
            }
            managed.automaticReconnect = ladder
            return
        }
        managed.automaticReconnect = ladder
        let timer = ladder.timer
        let eventID = ladder.eventID
        let itemKey = managed.item.key
        scheduleLocked(.reconnectRung, itemID: itemKey.id, after: delay) {
            [weak self] in
            guard let self, let current = self.items[itemKey],
                  let ladder = current.automaticReconnect,
                  ladder.eventID == eventID, ladder.timer == timer
            else { return }
            self.startAutomaticReconnectLocked(current, trigger: trigger)
        }
    }

    /// Starts the attempt a ladder's timer came due for. An attempt that
    /// cannot start now — the switch off, a trust that could not be read,
    /// a pause — moves the ladder on rather than ending it; a connection
    /// that can never be resumed again ends it. Either way the banner the
    /// ladder held goes out, since nothing brought the folder back.
    private func startAutomaticReconnectLocked(
        _ managed: ManagedItem, trigger: AutomaticReconnectTrigger
    ) {
        // A press is running: its end schedules the next rung.
        guard !managed.hasProcess,
              var ladder = managed.automaticReconnect else { return }
        guard automaticReconnectMayContinueLocked(
                managed, eventID: ladder.eventID),
              let interruption = managed.interruption else {
            publishHeldInterruptionLocked(managed)
            return
        }
        ladder.attempts += 1
        managed.automaticReconnect = ladder
        let connectionID = managed.item.id.uuidString.lowercased()
        if automaticReconnectEnabled() {
            if startResumeLocked(managed, eventID: ladder.eventID) == nil {
                RotorFSLog.connection.notice(
                    "connection \(connectionID, privacy: .public) event=auto_reconnect_attempt trigger=\(trigger.rawValue, privacy: .public) attempt=\(ladder.attempts, privacy: .public)")
                return
            }
            RotorFSLog.connection.notice(
                "connection \(connectionID, privacy: .public) event=auto_reconnect_refused trigger=\(trigger.rawValue, privacy: .public) attempt=\(ladder.attempts, privacy: .public)")
        }
        // The switch is off, or the look before the resume refused it.
        // With the switch off the ladder keeps its timers, so turning it
        // back on takes effect at the next rung.
        publishHeldInterruptionLocked(managed)
        guard automaticReconnectMayContinueLocked(
                managed, eventID: interruption.eventID) else { return }
        scheduleAutomaticReconnectLocked(
            managed, interruption: interruption, trigger: .retry,
            restart: false)
    }

    /// A press, or a link that came up during an attempt, starts the
    /// ladder over: once the running attempt ends, the next one waits the
    /// bottom rung rather than the rung it had reached, and a timer it had
    /// pending does nothing.
    private func restartAutomaticReconnectLadderLocked(
        _ managed: ManagedItem
    ) {
        guard var ladder = managed.automaticReconnect else { return }
        ladder.attempts = 0
        ladder.startedAtNanoseconds = monotonicClock()
        ladder.windowClosed = false
        ladder.timer += 1
        managed.automaticReconnect = ladder
    }

    /// Starts the interface watcher the first time a ladder or a running
    /// folder needs it. It stays until shutdown: it costs nothing while no
    /// change comes.
    private func startInterfaceChangeWatcherLocked() {
        guard interfaceChangeWatcher == nil, !shuttingDown else { return }
        interfaceChangeWatcher = interfaceChangeWatcherFactory {
            [weak self] in
            self?.queue.async { [weak self] in
                self?.networkInterfacesChangedLocked()
            }
        }
    }

    /// A network interface changed: a link came up, an address arrived.
    /// Every interruption that can still be resumed starts its ladder
    /// again, and one whose attempt is running starts again once that
    /// attempt ends. The folders that run are looked at for a faster route
    /// once the interfaces have been quiet. An upgrade still on its way
    /// lands where this change leaves it, so where it lands says nothing
    /// about the evidence it began on.
    private func networkInterfacesChangedLocked() {
        // macOS may have named the ports again: the ports that are off for
        // folders are read against the new names before anything is looked
        // for on them.
        if folderPorts.refresh(interfacesChanged: true) {
            leaveFolderPortsThatAreOffLocked()
        }
        scheduleFasterLinkLooksLocked()
        for managed in items.values {
            guard case .connection = managed.item else { continue }
            if managed.connectionHandoverRequested ||
                (managed.automaticReconnect?.upgrade == true &&
                 managed.automaticReconnect?.eventID ==
                    managed.interruption?.eventID) {
                managed.fasterLinkLastMove = nil
            }
            if managed.hasProcess {
                if managed.connectionResumeInFlight {
                    restartAutomaticReconnectLadderLocked(managed)
                }
                continue
            }
            guard let interruption = managed.interruption,
                  automaticReconnectMayContinueLocked(
                    managed, eventID: interruption.eventID)
            else { continue }
            scheduleAutomaticReconnectLocked(
                managed, interruption: interruption,
                trigger: .interfaceChanged, restart: true)
        }
    }

    /// The App polled: the user may have turned a Thunderbolt port on or
    /// off for RotorFS since the last poll. The core makes no new use of a
    /// port that went off from the moment it is told, and the folders that
    /// run over it are handed over to their other links before its links
    /// are retired (`leaveFolderPortsThatAreOffLocked`); the Macs this one
    /// is paired with are told, and do the same. A port that came
    /// on is a link that came up: the folders that run are looked at for a
    /// faster route, as after an interface change, whatever a look moved
    /// them to before.
    private func folderPortsMayHaveChangedLocked() {
        guard folderPorts.refresh(interfacesChanged: false) else { return }
        RotorFSLog.connection.notice("folder_ports event=changed")
        for managed in items.values {
            guard case .connection = managed.item else { continue }
            managed.fasterLinkLastMove = nil
        }
        scheduleFasterLinkLooksLocked()
        leaveFolderPortsThatAreOffLocked()
    }

    /// Hands each running folder `chosen` picks over, as a press of Use
    /// Faster Link does: its volume holds what apps ask of it, and the
    /// resume chooses its lanes again, over what may carry a folder now.
    /// `chosen` reads the item's key, the connection and the RDMA devices
    /// its lanes run over. One that cannot be handed over now is left as
    /// it is. Returns the folders asked.
    @discardableResult
    private func handOverFoldersLocked(
        _ chosen: (ItemKey, RotorFSConnectionRecord, [String]) -> Bool
    ) -> Set<ItemKey> {
        var asked = Set<ItemKey>()
        for (key, managed) in items {
            guard case .connection(let connection) = managed.item,
                  let handle = managed.hostedConnection?.handle,
                  chosen(key, connection, handle.linkDevices),
                  connectionUpgradeRefusalLocked(
                    managed, connection: connection) == nil
            else { continue }
            asked.insert(key)
            beginConnectionUpgradeLocked(id: connection.id) { _ in }
        }
        return asked
    }

    /// Asks each Mac this one is paired with for its catalog, off the
    /// supervisor's queue. The request says this Mac's ports
    /// (RotorFSPeerControlCatalogRequest), so the other Mac hears of a
    /// port that went off, and hands its folders over, before the port's
    /// links are retired, and of one that came on at once. One request is
    /// on its way to a Mac at a time: a change that comes meanwhile is
    /// told by one more request after it, which reads the ports then. A
    /// Mac that cannot be reached, or is on an earlier version, hears
    /// nothing.
    private func tellPairedMacsOfPortsLocked() {
        for peer in trustedPeers ?? [] where peer.state == .active {
            tellPairedMacOfPortsLocked(trustID: peer.id)
        }
    }

    private func tellPairedMacOfPortsLocked(trustID: UUID) {
        guard !shuttingDown else { return }
        guard portNoticesInFlight.insert(trustID).inserted else {
            portNoticesOwed.insert(trustID)
            return
        }
        let provider = peerCatalogProvider
        let stop = portNoticeStop
        let deadline = DispatchTime.now() + Self.peerVerbTimeout
        portNoticeQueue.async { [weak self] in
            _ = try? provider.browse(trustID: trustID, stopRequested: {
                stop.isSet || DispatchTime.now() >= deadline
            })
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.portNoticesInFlight.remove(trustID)
                guard self.portNoticesOwed.remove(trustID) != nil,
                      self.trustedPeers?.contains(where: {
                          $0.id == trustID && $0.state == .active
                      }) == true else { return }
                self.tellPairedMacOfPortsLocked(trustID: trustID)
            }
        }
    }

    /// The ports that are off changed. The folders of this Mac that run
    /// over a port that is off are handed over to their other links, and
    /// the links that are up on such a port are retired once none is up
    /// any more, or `folderPortHandoverSeconds` after this change. A
    /// folder still on one then, which could not be handed over or belongs
    /// to a Mac that did not hand it over, is interrupted as it is when
    /// its cable goes, which its own session reports.
    private func leaveFolderPortsThatAreOffLocked() {
        folderPortGeneration += 1
        folderPortFoldersAsked.removeAll()
        tellPairedMacsOfPortsLocked()
        retireFolderPortsWhenLeftLocked(
            generation: folderPortGeneration,
            deadline: .now() + folderPortHandoverSeconds)
    }

    /// How often the links of a port that went off are looked at while
    /// folders leave them.
    private static let folderPortLookSeconds: TimeInterval = 0.5

    /// One look of a change's wait. A folder that could not be asked at
    /// an earlier look, because it was resuming or had not chosen its
    /// lanes, is asked at this one; none is asked twice for one change.
    private func retireFolderPortsWhenLeftLocked(
        generation: UInt64, deadline: DispatchTime
    ) {
        guard generation == folderPortGeneration, !shuttingDown else {
            return
        }
        let devices = folderPorts.devicesOff
        if !devices.isEmpty {
            folderPortFoldersAsked.formUnion(
                handOverFoldersLocked { key, _, used in
                    !self.folderPortFoldersAsked.contains(key) &&
                        !devices.isDisjoint(with: used)
                })
        }
        let up = folderPorts.linksUp()
#if ROTORFS_SERVICE_TESTING
        let waitOver = folderPortHandoverTestExpiry.map(\.isSet) ??
            (DispatchTime.now() >= deadline)
#else
        let waitOver = DispatchTime.now() >= deadline
#endif
        guard up != 0, !waitOver else {
            if up != 0 {
                RotorFSLog.connection.notice(
                    "folder_ports event=handover_timed_out links=\(up)")
            }
            folderPorts.retireLinks()
            return
        }
        queue.asyncAfter(
            deadline: .now() + Self.folderPortLookSeconds
        ) { [weak self] in
            self?.retireFolderPortsWhenLeftLocked(
                generation: generation, deadline: deadline)
        }
    }

    // MARK: - Faster links

    /// What a look found faster than a folder's route, as its log line
    /// names it.
    private enum FasterLinkReason: String {
        case cable
        case moreLinks = "more_links"
        case ethernet
    }

    /// One automatic upgrade of a folder's connection as the look that
    /// started it saw it: what it found faster, the standalone links the
    /// scan counted to the Mac, and the route the connection was on.
    private struct FasterLinkMove: Equatable {
        let reason: FasterLinkReason
        let links: Int
        let transport: String?
        let routeClass: String?
        let lanes: Int?
    }

    /// A folder whose connection a look could upgrade: the connection runs
    /// over a route something faster could replace, could be upgraded now,
    /// and has not been upgraded on its own since the last interface
    /// change. `fingerprint` is its Mac's, which the scan names that Mac
    /// by.
    private struct FasterLinkCandidate {
        let managed: ManagedItem
        let connection: RotorFSConnectionRecord
        let fingerprint: String
    }

    /// Starts the count of looks again from now: each comes due a delay of
    /// the schedule after this change, and does nothing once a newer
    /// change has come.
    private func scheduleFasterLinkLooksLocked() {
        fasterLinkGeneration += 1
        fasterLinkLooksOutstanding =
            automaticFasterLinkSchedule.lookDelays.count
        fasterLinkSwitchOn = automaticFasterLinkEnabled()
        let generation = fasterLinkGeneration
        for delay in automaticFasterLinkSchedule.lookDelays {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.fasterLinkGeneration == generation
                else { return }
                self.lookForFasterLinksLocked(generation: generation)
            }
        }
    }

    /// The running folders a faster route could replace now: one over the
    /// network, which the cable or Ethernet could carry instead, and one
    /// that reads across fewer Thunderbolt links than a multi-link session
    /// could use. Whether its connection can be upgraded is the press's own
    /// answer.
    private func fasterLinkCandidatesLocked(
        generation: Int
    ) -> [FasterLinkCandidate] {
        items.values.compactMap {
            fasterLinkCandidateLocked($0, generation: generation)
        }
    }

    private func fasterLinkCandidateLocked(
        _ managed: ManagedItem, generation: Int
    ) -> FasterLinkCandidate? {
        guard case .connection(let connection) = managed.item,
              !managed.removedFromInventory,
              managed.fasterLinkMovedGeneration != generation,
              connectionUpgradeRefusalLocked(
                managed, connection: connection) == nil,
              let peer = trustedPeers?.first(where: {
                  $0.id == connection.peerTrustID
              })
        else { return nil }
        switch connection.runtimeTransport {
        case "authenticated_tcp":
            break
        case "rdma":
            // "Use multiple Thunderbolt links" turned off since the
            // folder opened withdraws the offer, as it does the row's.
            guard managed.connectionShardingPolicy == .multiLink,
                  RotorFSMultiLinkPreference.isEnabled(),
                  let lanes = connection.readLanes,
                  lanes < Self.maximumReadLanes else { return nil }
        default:
            return nil
        }
        return FasterLinkCandidate(
            managed: managed, connection: connection,
            fingerprint: peer.fingerprint)
    }

    /// The Agent is about to look for a faster route for `managed`: the
    /// newest change's looks are still to come, the switch is on, and the
    /// folder's connection could be upgraded and has not been this change.
    /// Read from the values the looks keep, so a status reads no
    /// preference.
    private func connectionAwaitsFasterLinkLookLocked(
        _ managed: ManagedItem
    ) -> Bool {
        fasterLinkSwitchOn && fasterLinkLooksOutstanding > 0 &&
            fasterLinkCandidateLocked(
                managed, generation: fasterLinkGeneration) != nil
    }

    /// One of the newest change's looks has finished.
    private func finishFasterLinkLookLocked(generation: Int) {
        guard generation == fasterLinkGeneration,
              fasterLinkLooksOutstanding > 0 else { return }
        fasterLinkLooksOutstanding -= 1
    }

    /// A multi-link session reads across at most this many links.
    private static let maximumReadLanes = 4

    /// Looks for a faster route for the connections that could be
    /// upgraded, off the supervisor queue: one Thunderbolt scan, which
    /// finds the cable and its links, and a browse of each Mac a folder
    /// reaches over Wi-Fi that the scan has not found on the cable, since a
    /// browse walks the wired routes before the wireless ones and records
    /// the one that answered. Nothing runs while no connection could be
    /// upgraded.
    private func lookForFasterLinksLocked(generation: Int) {
        fasterLinkSwitchOn = automaticFasterLinkEnabled()
        let candidates = !shuttingDown && fasterLinkSwitchOn
            ? fasterLinkCandidatesLocked(generation: generation) : []
        guard !candidates.isEmpty else {
            finishFasterLinkLookLocked(generation: generation)
            return
        }
        var wifi: [UUID: String] = [:]
        for candidate in candidates
        where candidate.connection.runtimeTransport == "authenticated_tcp" &&
            candidate.connection.routeClass ==
                RotorFSLinkClass.wifi.rawValue {
            wifi[candidate.connection.peerTrustID] = candidate.fingerprint
        }
        let wifiPeers = wifi
        fasterLinkQueue.async { [weak self] in
            // A look a newer change overtook while it waited here scans
            // and browses nothing: the browses share their queue with the
            // App's.
            guard let self,
                  self.fasterLinkLookIsCurrent(generation: generation)
            else { return }
            let scan = self.discoverPhysicalPeers().value
            var browsed: [UUID: Date] = [:]
            for (trustID, fingerprint) in wifiPeers
            where Self.cablePeer(fingerprint, in: scan) == nil {
                guard self.fasterLinkLookIsCurrent(generation: generation)
                else { return }
                let startedAt = Date()
                if self.browsePeer(trustID: trustID).error == nil {
                    browsed[trustID] = startedAt
                }
            }
            let browsedAt = browsed
            self.queue.async { [weak self] in
                self?.moveToFasterLinksLocked(
                    generation: generation, scan: scan,
                    browsedAt: browsedAt)
            }
        }
    }

    /// Whether the look `generation` names is still the newest, asked from
    /// the faster-link queue.
    private func fasterLinkLookIsCurrent(generation: Int) -> Bool {
        queue.sync { !shuttingDown && fasterLinkGeneration == generation }
    }

    /// Starts the upgrade of each connection the look found a faster route
    /// for, asked again of the folder as it is now: the same handover a
    /// Use Faster Link press starts, with nothing to answer but the log. A
    /// look a newer interface change overtook upgrades nothing; that
    /// change's own looks will.
    private func moveToFasterLinksLocked(
        generation: Int, scan: RotorFSPeerDiscoveryResult?,
        browsedAt: [UUID: Date]
    ) {
        guard fasterLinkGeneration == generation else { return }
        defer { finishFasterLinkLookLocked(generation: generation) }
        fasterLinkSwitchOn = automaticFasterLinkEnabled()
        guard !shuttingDown, fasterLinkSwitchOn else { return }
        for candidate in fasterLinkCandidatesLocked(generation: generation) {
            let connection = candidate.connection
            guard let reason = fasterLinkReasonLocked(
                connection, fingerprint: candidate.fingerprint, scan: scan,
                browsedAt: browsedAt[connection.peerTrustID])
            else { continue }
            let move = FasterLinkMove(
                reason: reason,
                links: Self.cablePeer(candidate.fingerprint, in: scan)?
                    .standaloneLinkCount ?? 0,
                transport: connection.runtimeTransport,
                routeClass: connection.routeClass,
                lanes: connection.readLanes)
            let managed = candidate.managed
            guard managed.fasterLinkLastMove != move else { continue }
            managed.fasterLinkLastMove = move
            let connectionID = connection.id.uuidString.lowercased()
            let itemKey = managed.item.key
            RotorFSLog.connection.notice(
                "connection \(connectionID, privacy: .public) event=auto_upgrade reason=\(reason.rawValue, privacy: .public)")
            // The completion runs on this queue. An upgrade the volume
            // refused did not land anywhere, so the next change may try it
            // again.
            beginConnectionUpgradeLocked(id: connection.id) {
                [weak self] reply in
                guard !reply.success else { return }
                if let current = self?.items[itemKey],
                   current.fasterLinkLastMove == move {
                    current.fasterLinkLastMove = nil
                }
                RotorFSLog.connection.notice(
                    "connection \(connectionID, privacy: .public) event=auto_upgrade_refused")
            }
        }
    }

    /// What is faster than `connection`'s route now, by the rules Use
    /// Faster Link is offered by: the cable, which a ready scan entry for
    /// its Mac proves, for a folder over the network; more standalone
    /// links to that Mac than a multi-link folder reads across; or, for a
    /// folder over Wi-Fi, Ethernet, which the browse proves when the route
    /// it just authenticated is the Mac's newest route hint and is wired.
    private func fasterLinkReasonLocked(
        _ connection: RotorFSConnectionRecord, fingerprint: String,
        scan: RotorFSPeerDiscoveryResult?, browsedAt: Date?
    ) -> FasterLinkReason? {
        let cable = Self.cablePeer(fingerprint, in: scan)
        switch connection.runtimeTransport {
        case "rdma":
            guard let lanes = connection.readLanes, let cable,
                  min(cable.standaloneLinkCount, Self.maximumReadLanes) >
                    lanes else { return nil }
            return .moreLinks
        case "authenticated_tcp":
            if cable != nil { return .cable }
            // A hint's moment is stored to the second, so one recorded by
            // this browse can read as up to a second before it started.
            guard connection.routeClass == RotorFSLinkClass.wifi.rawValue,
                  let browsedAt,
                  let newest = trustedPeers?.first(where: {
                      $0.id == connection.peerTrustID
                  })?.routeHints.min(by: {
                      if $0.authenticatedAt != $1.authenticatedAt {
                          return $0.authenticatedAt > $1.authenticatedAt
                      }
                      return $0.linkClass.rank < $1.linkClass.rank
                  }),
                  newest.linkClass == .ethernet,
                  newest.authenticatedAt >= browsedAt.addingTimeInterval(-1)
            else { return nil }
            return .ethernet
        default:
            return nil
        }
    }

    /// The scan's entry for the Mac `fingerprint` names, where RDMA can
    /// reach it over the cable now, on a port that is on for folders.
    private static func cablePeer(
        _ fingerprint: String, in scan: RotorFSPeerDiscoveryResult?
    ) -> RotorFSPhysicalPeer? {
        scan?.peers.first {
            $0.isEnabled && $0.folderLinkCount > 0 &&
                $0.identityFingerprint == fingerprint
        }
    }

    /// An upgrade of `managed`'s connection is running: its volume has been
    /// asked to hand over, or the session running now is the resume that
    /// took the handed-over volume and it has not ended.
    private func connectionMovingToFasterLinkLocked(
        _ managed: ManagedItem
    ) -> Bool {
        if managed.connectionHandoverRequested { return true }
        guard let ladder = managed.automaticReconnect, ladder.upgrade,
              ladder.eventID == managed.interruption?.eventID,
              let generation = ladder.upgradeResumeGeneration
        else { return false }
        return managed.connectionResumeInFlight &&
            managed.runtimeGeneration == generation
    }

    @discardableResult
    private func removeRetiredItemIfTerminalLocked(
        _ managed: ManagedItem
    ) -> Bool {
        guard managed.removedFromInventory,
              !managed.hasProcess,
              managed.item.isShare ||
                !managed.connectionExactAbsenceRequired,
              managed.state == .stopped else { return false }
        Self.releaseRetainedSessionDirectoryLocked(managed)
        items.removeValue(forKey: managed.item.key)
        return true
    }

    // MARK: - App verbs

    /// The App's verbs, performed here over the inventory provider. Each
    /// waits for a completed activation and a readable inventory, runs under
    /// the inventory deadline, and presents its failure as the command error
    /// for its step. None is admitted once the Agent has closed.
    private func appVerb<Value>(
        _ command: String, step: String,
        _ operation: @escaping @Sendable (
            any RotorFSAgentInventoryProviding
        ) throws -> Value
    ) -> RotorFSServiceValueReply<Value> {
        if let refusal = inventoryGateRefusal(step: step) {
            return RotorFSServiceValueReply(error: refusal)
        }
        do {
            return RotorFSServiceValueReply(
                value: try inventory(command, appStep: step, operation))
        } catch {
            return RotorFSServiceValueReply(
                error: RotorFSCommandErrorMapping.commandError(
                    error, step: step))
        }
    }

    func readiness() -> RotorFSServiceValueReply<RotorFSServiceReadiness> {
        appVerb("check", step: "readiness") { provider in
            RotorFSServiceReadiness(
                readiness: try provider.readiness(),
                identity: try provider.identityStatus())
        }
    }

    func createIdentity() -> RotorFSServiceValueReply<RotorFSIdentityStatus> {
        appVerb("identity create", step: "identity_creation") {
            try $0.createIdentity()
        }
    }

    func addShare(
        name: String, path: String, readOnly: Bool
    ) -> RotorFSServiceValueReply<RotorFSShareRecord> {
        appVerb("share add", step: "share_creation") {
            try $0.addShare(name: name, path: path, readOnly: readOnly)
        }
    }

    /// `share add` from the App's folder grant; a nil name is the Agent's
    /// to choose after the folder, and `id` is the share the App is asking
    /// for, so a retry after a lost reply is the same request again.
    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) -> RotorFSServiceValueReply<RotorFSShareRecord> {
        appVerb("share add", step: "share_creation") {
            try $0.addShare(
                id: id, name: name, bookmark: bookmark, readOnly: readOnly)
        }
    }

    func removeShare(id: UUID) -> RotorFSServiceValueReply<RotorFSServiceMessage> {
        appVerb("share remove", step: "share_removal") {
            try $0.removeShare(id: id)
            return RotorFSServiceMessage(
                message: "Removed share \(id.uuidString.lowercased()). The original files were not deleted.")
        }
    }

    func removeConnection(
        id: UUID
    ) -> RotorFSServiceValueReply<RotorFSServiceMessage> {
        appVerb("connection remove", step: "connection_removal") {
            try $0.removeConnection(id: id)
            return RotorFSServiceMessage(
                message: "Removed connection \(id.uuidString.lowercased()). No files were deleted.")
        }
    }

    /// Reset RotorFS…, the App's way out of a configuration this Mac
    /// cannot read. It acts only in that state, which the last reload
    /// found, and only while nothing of this Agent's runs: an Agent that
    /// started over an unreadable file runs nothing, and one whose file
    /// went bad under live sessions is restarted rather than reset under
    /// them. The store asks the file again under its lock and probes every
    /// runtime lease, so a file that became readable, or a session this
    /// check did not see, refuses there instead. A reset that erased the
    /// configuration answers with the reload after it, which is what
    /// takes the App back to an empty Mac; a reload that then fails says
    /// so in its status, and the reset still happened.
    func resetUnreadableConfiguration() -> RotorFSServiceReply {
        let refusal: RotorFSReportCode? = queue.sync {
            if configurationProblem == nil { return .rfs370 }
            if items.values.contains(where: \.hasProcess) { return .rfs369 }
            // An Agent closed for retirement stops next, which would cut
            // the reset short; the relaunched Agent offers it again.
            if shuttingDown { return .rfs373 }
            configurationResetInFlight = true
            verbsAdmission.withLock { verbsAwaited += 1 }
            return nil
        }
        if let refusal {
            return refusedReset(refusal)
        }
        defer { verbAwaitEnded() }
        let provider = inventoryProvider
        do {
            let swept = try perform(
                on: inventoryQueue, timeout: Self.configurationResetTimeout,
                timedOut: Self.configurationResetTimedOut
            ) { [weak self] _ in
                // Cleared by the reset itself, which runs on past a
                // deadline its caller gave up on; asynchronously, since
                // the supervisor queue waits on this one during a reload.
                defer {
                    if let self {
                        self.queue.async {
                            self.configurationResetInFlight = false
                        }
                        self.retirementInputsChanged?()
                    }
                }
                return try provider.resetUnreadableConfiguration()
            }
            RotorFSLog.agent.notice(
                "Reset an unreadable configuration and swept \(swept.count, privacy: .public) broker session directories")
        } catch TLConfigurationResetRefusal.configurationReadable {
            return refusedReset(.rfs370)
        } catch TLConfigurationResetRefusal.volumesMounted {
            return refusedReset(.rfs371)
        } catch TLProductError.staleState {
            return refusedReset(.rfs369)
        } catch RotorFSServiceSupervisorError.unavailable(let detail)
            where detail == Self.configurationResetTimedOut {
            // The reset may still finish behind the deadline, so the
            // sentence says to look before trying again.
            return refusedReset(.rfs372)
        } catch {
            // The store's own sentence names its files and system calls,
            // which nobody reading the App can act on: it goes to the log,
            // and the App gets the catalog's.
            RotorFSLog.agent.error(
                "Configuration reset failed: \(error.localizedDescription, privacy: .private)")
            return refusedReset(.rfs373)
        }
        let reloaded = reload()
        return RotorFSServiceReply(
            success: true, message: Self.configurationResetMessage,
            status: reloaded.status)
    }

    private func refusedReset(
        _ entry: RotorFSReportCode
    ) -> RotorFSServiceReply {
        queue.sync {
            RotorFSServiceReply(
                success: false, message: entry.message,
                status: statusLocked(),
                recovery: entry.recovery.isEmpty ? nil : entry.recovery)
        }
    }

    static let configurationResetMessage = "RotorFS was reset on this Mac."
    /// The reset takes the configuration lock, writes, and sweeps the
    /// broker root, so it is given longer than a read.
    private static let configurationResetTimeout: DispatchTimeInterval =
        .seconds(30)
    private static let configurationResetTimedOut =
        RotorFSReportCode.rfs372.message

    /// Trust activation and revocation as the supervisor performs them,
    /// for the hosted peer-control server and the App's trust verbs alike;
    /// every call takes the supervisor queue itself, so none may run on it.
    func directRuntimeLifecycle() -> RotorFSPeerControlRuntimeLifecycle {
        RotorFSPeerControlRuntimeLifecycle(
            activate: { [weak self] trustID in
                guard let self else {
                    throw RotorFSServiceSupervisorError.unavailable(
                        "The RotorFS service is shutting down.")
                }
                let reply = self.reconcilePeerTrust(trustID: trustID)
                guard reply.success else {
                    throw TLProductError.system(
                        reply.message ??
                            "Peer trust runtime activation failed.")
                }
            },
            revoke: { [weak self] trustID in
                guard let self else {
                    throw RotorFSServiceSupervisorError.unavailable(
                        "The RotorFS service is shutting down.")
                }
                let reply = self.revokePeerRuntime(trustID: trustID)
                guard reply.success else {
                    throw TLProductError.system(
                        reply.message ??
                            "Peer revocation runtime removal failed.")
                }
            },
            trustAwaitsApproval: { [weak self] trustID in
                self?.trustRequestNotificationHandler?(trustID)
            },
            trustRequestEnded: { [weak self] trustID in
                self?.trustRequestEndedHandler?(trustID)
            })
    }

    /// Trust, as the person here presses it. The answer runs inside the
    /// peer-control server that holds the epoch, so it takes that epoch's
    /// operation and cannot land beside its commit; a server that is not
    /// running has no epoch to answer for. A request that expired or was
    /// withdrawn under the sheet is not a failure to trust: it reports
    /// that nothing remains to answer, as Don't Trust does.
    func approvePendingTrust(trustID: UUID) -> RotorFSServiceReply {
        answerTrustRequest(
            "trust approve", trustID: trustID
        ) { answers in
            try answers.approve(trustID) != nil
                ? "Approved the pending peer trust request \(trustID.uuidString.lowercased())."
                : "No pending peer trust request \(trustID.uuidString.lowercased()) remains."
        }
    }

    /// Don't Trust. The request and its epoch go together, so nothing of
    /// the refused Mac stays behind; a request that has already expired,
    /// been withdrawn, or been answered with Trust from somewhere else is
    /// not a failure to refuse — it reports that nothing remains to
    /// answer, and the epoch Trust started is left where it is.
    func declinePendingTrust(trustID: UUID) -> RotorFSServiceReply {
        answerTrustRequest(
            "trust decline", trustID: trustID
        ) { answers in
            try answers.decline(trustID)
                ? "Declined the pending peer trust request \(trustID.uuidString.lowercased())."
                : "No pending peer trust request \(trustID.uuidString.lowercased()) remains."
        }
    }

    private func answerTrustRequest(
        _ command: String, trustID: UUID,
        _ answer: @escaping @Sendable (
            RotorFSPeerTrustRequestAnswers
        ) throws -> String
    ) -> RotorFSServiceReply {
        let answers: RotorFSPeerTrustRequestAnswers? = queue.sync {
            peerTrustRequestAnswers
        }
        guard let answers else {
            return queue.sync {
                RotorFSServiceReply(
                    success: false,
                    message: "RotorFS’s background service isn’t listening for other computers, so the pairing request can’t be answered here.",
                    status: statusLocked())
            }
        }
        do {
            let message = try perform(
                on: controlVerbQueue, timeout: Self.controlVerbTimeout,
                timedOut: "The RotorFS \(command) did not finish in time; the request stays unanswered and the next refresh shows it."
            ) { _ in
                try answer(answers)
            }
            // The answer changed the epoch, so the reply carries the peer
            // list read after it: the App's sheet retires on this status
            // rather than on the poll behind it.
            return queue.sync {
                if let peers = try? inventory("peer list", {
                    try $0.listTrustedPeers()
                }) {
                    trustedPeers = peers
                }
                return RotorFSServiceReply(
                    success: true, message: message, status: statusLocked())
            }
        } catch {
            // The refusal's own recovery travels with its sentence: the
            // volume fence asks for an eject, and an answer that showed
            // that sentence under a recovery about the service would send
            // the reader looking for the wrong thing.
            return queue.sync {
                RotorFSServiceReply(
                    success: false, message: error.localizedDescription,
                    status: statusLocked(),
                    recovery: (error as? LocalizedError)?.recoverySuggestion)
            }
        }
    }

    /// The App's trust verbs, on the trust-verb queue under its deadline.
    private func trustVerb<Value>(
        _ command: String, step: String,
        cancellation: RotorFSAbandonedFlag?,
        _ operation: @escaping @Sendable (
            any RotorFSAgentPeerTrustProviding,
            any RotorFSPeerTrustControlling,
            RotorFSPeerControlRuntimeLifecycle,
            _ stopRequested: @escaping @Sendable () -> Bool
        ) throws -> Value
    ) -> RotorFSServiceValueReply<Value> {
        if let refusal = inventoryGateRefusal(step: step) {
            return RotorFSServiceValueReply(error: refusal)
        }
        let provider = peerTrustProvider
        let control = RotorFSSupervisorPeerTrustControl(supervisor: self)
        let lifecycle = directRuntimeLifecycle()
        let inFlight = trustVerbsInFlight
        let shutdownStop = verbsStop
        verbsAdmission.lock()
        guard !shutdownStop.isSet else {
            verbsAdmission.unlock()
            return RotorFSServiceValueReply(
                error: Self.shuttingDownRefusal(step: step))
        }
        inFlight.enter()
        verbsActive += 1
        verbsAwaited += 1
        verbsAdmission.unlock()
        defer { verbAwaitEnded() }
        do {
            return RotorFSServiceValueReply(value: try perform(
                on: trustVerbQueue, timeout: Self.trustVerbTimeout,
                timedOut: "The RotorFS \(command) did not finish in time; it finishes on its own and the next refresh shows its outcome.",
                cancellation: cancellation
            ) { [weak self] stopRequested in
                defer {
                    self?.verbEnded()
                    inFlight.leave()
                }
                return try operation(provider, control, lifecycle) {
                    stopRequested() || shutdownStop.isSet
                }
            })
        } catch {
            return RotorFSServiceValueReply(
                error: RotorFSCommandErrorMapping.commandError(
                    error, step: step))
        }
    }

    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation,
        cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<RotorFSTrustResult> {
        trustVerb(
            "trust transaction", step: "peer_trust",
            cancellation: cancellation
        ) { provider, control, lifecycle, stopRequested in
            try provider.trustPeer(
                discoveryID: discoveryID, expectation: expectation,
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested)
        }
    }

    func trustAndConnect(
        discoveryID: UUID, shareID: UUID,
        cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<RotorFSTrustAndConnectResult> {
        trustVerb(
            "trust transaction", step: "peer_trust_connect",
            cancellation: cancellation
        ) { provider, control, lifecycle, stopRequested in
            try provider.trustAndConnect(
                discoveryID: discoveryID, shareID: shareID,
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested)
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID,
        cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<RotorFSTrustAndConnectResult> {
        trustVerb(
            "share connection", step: "peer_connect_share",
            cancellation: cancellation
        ) { provider, control, lifecycle, stopRequested in
            try provider.connectShare(
                trustID: trustID, shareID: shareID,
                control: control, lifecycle: lifecycle,
                stopRequested: stopRequested)
        }
    }

    func revokePeerTrust(
        trustID: UUID, cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<RotorFSPeerRevocationResult> {
        trustVerb(
            "trust revocation", step: "command", cancellation: cancellation
        ) { provider, control, lifecycle, stopRequested in
            try provider.revokePeer(
                trustID: trustID, control: control, lifecycle: lifecycle,
                stopRequested: stopRequested)
        }
    }

    /// The App's network verbs, on the peer-verb queue under its deadline.
    private func peerVerb<Value>(
        _ command: String, step: String, on verbQueue: DispatchQueue,
        cancellation: RotorFSAbandonedFlag?,
        _ operation: @escaping @Sendable (
            any RotorFSAgentPeerCatalogProviding,
            _ stopRequested: @escaping @Sendable () -> Bool
        ) throws -> Value
    ) -> RotorFSServiceValueReply<Value> {
        if let refusal = inventoryGateRefusal(step: step) {
            return RotorFSServiceValueReply(error: refusal)
        }
        let provider = peerCatalogProvider
        do {
            return RotorFSServiceValueReply(value: try perform(
                on: verbQueue, timeout: Self.peerVerbTimeout,
                timedOut: "The RotorFS \(command) did not finish in time; it stops on its own.",
                cancellation: cancellation
            ) { stopRequested in
                try operation(provider, stopRequested)
            })
        } catch {
            return RotorFSServiceValueReply(
                error: RotorFSCommandErrorMapping.commandError(
                    error, step: step))
        }
    }

    /// `cancellation`, when set, ends the wait at once and stops the verb.
    func discoverPhysicalPeers(
        cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<RotorFSPeerDiscoveryResult> {
        peerVerb(
            "peer discovery", step: "peer_discovery", on: discoveryQueue,
            cancellation: cancellation
        ) {
            try $0.discover(stopRequested: $1)
        }
    }

    func peerCatalog(
        discoveryID: UUID, cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<[RotorFSRemoteShare]> {
        peerVerb(
            "peer catalog", step: "peer_catalog", on: peerVerbQueue,
            cancellation: cancellation
        ) {
            try $0.catalog(discoveryID: discoveryID, stopRequested: $1)
        }
    }

    func browsePeer(
        trustID: UUID, cancellation: RotorFSAbandonedFlag? = nil
    ) -> RotorFSServiceValueReply<[RotorFSRemoteShare]> {
        let reply = peerVerb(
            "peer browse", step: "peer_catalog", on: peerVerbQueue,
            cancellation: cancellation
        ) {
            try $0.browse(trustID: trustID, stopRequested: $1)
        }
        // A browse that answered authenticated a route and recorded its
        // hint, and the App reads that hint from the status behind the
        // browse: whether a wired route is still there is a question of
        // when one last answered. The peer list is read again here so the
        // next status carries the hint the browse just refreshed, rather
        // than the one the last inventory reload happened to see.
        if reply.error == nil {
            queue.sync {
                if let peers = try? inventory("peer list", {
                    try $0.listTrustedPeers()
                }) {
                    trustedPeers = peers
                }
            }
        }
        return reply
    }

    /// `share access`: the fence, pause, lease, commit, reload protocol,
    /// run here on the control-verb queue with the supervisor reached
    /// directly.
    ///
    /// The change reads and writes the configuration through the provider
    /// directly, not through `inventory`, so it is admitted and counted
    /// here as a whole, as a trust verb is: a replaced Agent waits for it
    /// to end, and one that has closed refuses it.
    func changeShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) -> RotorFSServiceValueReply<RotorFSShareRecord> {
        if let refusal = inventoryGateRefusal(step: "share_access") {
            return RotorFSServiceValueReply(error: refusal)
        }
        let store = RotorFSProviderShareAccessStore(provider: inventoryProvider)
        let control = RotorFSSupervisorShareAccessControl(supervisor: self)
        verbsAdmission.lock()
        guard !verbsStop.isSet else {
            verbsAdmission.unlock()
            return RotorFSServiceValueReply(
                error: Self.shuttingDownRefusal(step: "share_access"))
        }
        verbsActive += 1
        verbsAwaited += 1
        verbsAdmission.unlock()
        defer { verbAwaitEnded() }
        do {
            return RotorFSServiceValueReply(value: try perform(
                on: controlVerbQueue, timeout: Self.controlVerbTimeout,
                timedOut: "The RotorFS share access change timed out; it finishes on its own and the share state is reported by the next refresh."
            ) { [weak self] _ in
                defer { self?.verbEnded() }
                return try RotorFSShareAccessChange.perform(
                    id: id, access: access, store: store, control: control)
            })
        } catch {
            return RotorFSServiceValueReply(
                error: RotorFSCommandErrorMapping.commandError(
                    error, step: "share_access"))
        }
    }

    /// Runs one inventory operation off the queue under the inventory
    /// deadline. The operation cannot be cancelled; one that overruns is
    /// abandoned on the inventory queue and reported as timed out, and the
    /// queue budget stays the deadline. The inventory queue is serial, so
    /// a later operation always runs after an abandoned one: a write the
    /// supervisor gave up on cannot land after a read it acted on.
    ///
    /// Every operation counts in `verbsActive` until it really ends, an
    /// abandoned one included, so a replaced Agent waits for it, and in
    /// `verbsAwaited` until its caller stops waiting. One the App asked
    /// for names its `appStep` and is refused once the Agent has closed.
    /// The Agent's own are not: a trust verb the orderly stop drains
    /// reconciles through them, reading peers and reloading connections.
    private func inventory<T>(
        _ command: String, appStep: String? = nil,
        _ operation: @escaping @Sendable (
            any RotorFSAgentInventoryProviding
        ) throws -> T
    ) throws -> T {
        let provider = inventoryProvider
#if ROTORFS_SERVICE_TESTING
        let timeout = inventoryTimeoutOverride ?? Self.inventoryTimeout
        let expired = inventoryExpiryTestTrigger
#else
        let timeout = Self.inventoryTimeout
        let expired: RotorFSAbandonedFlag? = nil
#endif
        verbsAdmission.lock()
        if let appStep, verbsStop.isSet {
            verbsAdmission.unlock()
            throw Self.shuttingDownRefusal(step: appStep)
        }
        verbsActive += 1
        verbsAwaited += 1
        verbsAdmission.unlock()
        defer { verbAwaitEnded() }
        return try perform(
            on: inventoryQueue, timeout: timeout,
            timedOut: "The RotorFS inventory command timed out: \(command)",
            expired: expired
        ) { [weak self] _ in
            defer { self?.verbEnded() }
            return try operation(provider)
        }
    }

    /// A trust verb, a share access change or an inventory operation has
    /// really ended, on its own queue, whether or not its caller still
    /// waited for it.
    private func verbEnded() {
        verbsAdmission.withLock { verbsActive -= 1 }
        retirementInputsChanged?()
    }

    /// The caller of a trust verb, a share access change, an inventory
    /// operation or a reset has stopped waiting for it: it answered, or
    /// its deadline passed and it runs on.
    private func verbAwaitEnded() {
        verbsAdmission.withLock { verbsAwaited -= 1 }
        retirementInputsChanged?()
    }

    /// What the App's verbs answer once the Agent has closed, for
    /// retirement or at its orderly stop.
    private static func shuttingDownRefusal(
        step: String
    ) -> RotorFSCommandError {
        RotorFSCommandError(
            code: "service_shutting_down", step: step,
            message: "The RotorFS service is shutting down.",
            recovery: "Retry once RotorFS is running again.")
    }

    /// Runs `operation` on a serial verb queue and waits for it up to
    /// `timeout`. One that overruns is abandoned on its queue and reported
    /// as timed out; the operation sees that through `stopRequested`, and
    /// every later operation on that queue runs after it. The operation's
    /// error is rethrown as is: a caller that presents it reads its
    /// description, and the App verbs map its type to a command error.
    /// `expired`, set, ends the wait as the deadline does.
    private func perform<T>(
        on verbQueue: DispatchQueue, timeout: DispatchTimeInterval,
        timedOut: String, cancellation: RotorFSAbandonedFlag? = nil,
        expired: RotorFSAbandonedFlag? = nil,
        _ operation: @escaping @Sendable (
            _ stopRequested: @escaping @Sendable () -> Bool
        ) throws -> T
    ) throws -> T {
        let outcome = RotorFSInventoryOutcome<T>()
        let abandoned = RotorFSAbandonedFlag()
        let finished = DispatchSemaphore(value: 0)
        verbQueue.async {
            outcome.set(Result {
                try operation { abandoned.isSet || cancellation?.isSet == true }
            })
            finished.signal()
        }
        let deadline = DispatchTime.now() + timeout
        let cancelled = RotorFSServiceSupervisorError.unavailable(
            "The RotorFS operation was cancelled.")
        while true {
            let slice: DispatchTime = cancellation == nil && expired == nil
                ? deadline : min(deadline, .now() + .milliseconds(100))
            if finished.wait(timeout: slice) == .success { break }
            if let cancellation, cancellation.isSet {
                abandoned.set()
                throw cancelled
            }
            guard DispatchTime.now() < deadline, expired?.isSet != true else {
                abandoned.set()
                throw RotorFSServiceSupervisorError.unavailable(timedOut)
            }
        }
        // A client that cancelled is not listening; its verb's own stop
        // error is reported as the cancellation it is.
        if let cancellation, cancellation.isSet { throw cancelled }
        return try outcome.take().get()
    }

    private static func normalizedFingerprint(_ value: String) -> String? {
        let normalized = value.lowercased()
        guard normalized.utf8.count == 64,
              normalized.unicodeScalars.allSatisfy({ scalar in
                (scalar.value >= 48 && scalar.value <= 57) ||
                    (scalar.value >= 97 && scalar.value <= 102)
              }) else { return nil }
        return normalized
    }

    private func statusLocked() -> RotorFSServiceStatus {
        let shareStatuses = items.values.compactMap { managed -> RotorFSServiceShareStatus? in
            guard case .share(let share) = managed.item else { return nil }
            return RotorFSServiceShareStatus(
                share: share, state: managed.state,
                processIdentifier: managed.activeProcessIdentifier,
                detail: managed.detail,
                runtimeSessions: managed.runtimeSessions,
                runtimeSessionError: managed.runtimeSessionError)
        }.sorted { $0.share.name.localizedCaseInsensitiveCompare($1.share.name) == .orderedAscending }
        let connectionStatuses = items.values.compactMap {
            managed -> RotorFSServiceConnectionStatus? in
            guard case .connection(var connection) = managed.item else { return nil }
            connection.multiLink = connection.mounted
                ? managed.connectionShardingPolicy.map { $0 == .multiLink }
                : nil
            return RotorFSServiceConnectionStatus(
                connection: connection, state: managed.state,
                processIdentifier: managed.activeProcessIdentifier,
                detail: managed.detail ??
                    (managed.state == .running
                        ? managed.connectionRouteNote : nil),
                // Whether the interruption can still be resumed is
                // decided here, against the live item, every time a
                // status is built: the kept broker directory, the
                // session's exit and the trust epoch all move after the
                // event was recorded, and the row must not offer a press
                // the verb is bound to refuse.
                interruption: managed.interruption.map {
                    $0.withResumable(
                        connectionIsResumableLocked(managed),
                        reconnectsAutomatically:
                            connectionReconnectsAutomaticallyLocked(managed))
                },
                movingToFasterLink:
                    connectionMovingToFasterLinkLocked(managed),
                awaitsFasterLinkLook:
                    connectionAwaitsFasterLinkLookLocked(managed),
                readAheadIsOpeningVolume:
                    readAheadIsOpeningVolume(connection.id))
        }.sorted {
            let lhs = $0.connection
            let rhs = $1.connection
            let options: String.CompareOptions = [.caseInsensitive, .literal]
            let locale = Locale(identifier: "en_US_POSIX")
            let peerOrder = lhs.cachedPeerName.compare(
                rhs.cachedPeerName, options: options, locale: locale)
            if peerOrder != .orderedSame {
                return peerOrder == .orderedAscending
            }
            let shareOrder = lhs.cachedShareName.compare(
                rhs.cachedShareName, options: options, locale: locale)
            if shareOrder != .orderedSame {
                return shareOrder == .orderedAscending
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var status = RotorFSServiceStatus(
            agentProcessIdentifier: getpid(),
            inventoryError: inventoryError,
            presentationError: presentationError,
            identity: identity,
            discoveryAvailable: discoveryAvailable,
            trustedPeers: trustedPeers,
            peerControl: RotorFSServicePeerControlStatus(
                state: peerControlState,
                processIdentifier: peerControlHandle != nil ? getpid() : nil,
                detail: peerControlDetail),
            shares: shareStatuses,
            connections: connectionStatuses)
        status.configurationProblem = configurationProblem
        return status
    }

    private func captureTerminatingPerformanceLocked(
        _ managed: ManagedItem, observedAtNanoseconds: UInt64
    ) {
        switch managed.item {
        case .connection(let connection):
            if connection.mounted {
                capturePerformanceCheckpointLocked(
                    managed, kind: .connection,
                    observedAtNanoseconds: observedAtNanoseconds,
                    isFinal: true)
            }
        case .share:
            if let sessions = managed.runtimeSessions, !sessions.isEmpty {
                capturePerformanceCheckpointLocked(
                    managed, kind: .share,
                    observedAtNanoseconds: observedAtNanoseconds,
                    isFinal: true)
            }
        }
        managed.performanceSource = nil
    }

    private func capturePerformanceCheckpointLocked(
        _ managed: ManagedItem,
        kind: RotorFSServicePerformanceSourceKind,
        observedAtNanoseconds: UInt64,
        isFinal: Bool
    ) {
        guard let source = managed.performanceSource else {
            pendingPerformance.markCaptureFailure(
                at: observedAtNanoseconds)
            return
        }
        let sample: RotorFSPerformanceCounterReader.Counter
        do {
            sample = try source.read()
        } catch {
            pendingPerformance.markCaptureFailure(
                at: observedAtNanoseconds)
            return
        }

        recordPerformanceCheckpointLocked(
            sample, managed: managed, kind: kind,
            observedAtNanoseconds: observedAtNanoseconds,
            isFinal: isFinal)
    }

    private func recordObservedPerformanceCheckpointLocked(
        _ document: RotorFSObservedDocument,
        managed: ManagedItem,
        kind: RotorFSServicePerformanceSourceKind,
        isFinal: Bool
    ) {
        guard let sample = document.performanceCounter else {
            pendingPerformance.markCaptureFailure(
                at: document.observedAtNanoseconds)
            return
        }
        recordPerformanceCheckpointLocked(
            sample, managed: managed, kind: kind,
            observedAtNanoseconds: document.observedAtNanoseconds,
            isFinal: isFinal)
    }

    private func recordPerformanceCheckpointLocked(
        _ sample: RotorFSPerformanceCounterReader.Counter,
        managed: ManagedItem,
        kind: RotorFSServicePerformanceSourceKind,
        observedAtNanoseconds: UInt64,
        isFinal: Bool
    ) {
        pendingPerformance.record(RotorFSServicePerformanceCounter(
            sourceID: managed.item.id, sessionID: sample.sessionID,
            kind: kind, readBytes: sample.readBytes,
            writtenBytes: sample.writtenBytes,
            completedAtNanoseconds: observedAtNanoseconds,
            isFinal: isFinal))
    }

    private func performanceLocked() -> RotorFSServicePerformanceSnapshot {
        let sampledAt = monotonicClock()
        let pendingLoss = pendingPerformance.prepareForSnapshot(at: sampledAt)
        // Each live source with the trusted Mac its bytes belong to: a
        // connection's peer, or a share's single session's peer.
        var active: [(
            managed: ManagedItem, kind: RotorFSServicePerformanceSourceKind,
            trustID: UUID?
        )] = []
        var unavailableNames: [String] = []
        var transports: Set<String> = []

        for managed in items.values {
            switch managed.item {
            case .connection(let connection):
                guard managed.state == .running, connection.mounted else { continue }
                guard let transport = connection.runtimeTransport,
                      rotorFSRuntimeTransportIsValid(transport) else {
                    unavailableNames.append(connection.cachedShareName)
                    continue
                }
                transports.insert(transport)
                active.append((managed, .connection, connection.peerTrustID))
            case .share(let share):
                guard managed.state == .running else { continue }
                guard let sessions = managed.runtimeSessions else {
                    if managed.runtimeSessionError != nil {
                        unavailableNames.append(share.name)
                    }
                    continue
                }
                guard !sessions.isEmpty else {
                    if managed.runtimeSessionError != nil {
                        unavailableNames.append(share.name)
                    }
                    continue
                }
                let sessionTransports = Set(sessions.map(\.runtimeTransport))
                guard sessionTransports.allSatisfy(
                    rotorFSRuntimeTransportIsValid) else {
                    unavailableNames.append(share.name)
                    continue
                }
                transports.insert(sessionTransports.count == 1
                    ? sessionTransports.first! : "mixed")
                guard managed.runtimeSessionError == nil else {
                    unavailableNames.append(share.name)
                    continue
                }
                active.append((
                    managed, .share,
                    sessions.count == 1 ? sessions[0].trustID : nil))
            }
        }

        let transportValues = transports.sorted()

        // Every loss that discards the checkpoints this sample was
        // holding says so: the changes of owner they recorded are gone,
        // and nothing may be measured across this sample. An unavailable
        // snapshot that kept its checkpoints delivers them in a later
        // sample and says nothing of the kind.
        if pendingLoss == .invalidTimestamp {
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .unavailable,
                counters: [], transports: transportValues,
                detail: "RotorFS performance telemetry observed an invalid monotonic timestamp.",
                discardedCheckpoints: true)
        }

        if pendingLoss == .captureFailed {
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .unavailable,
                counters: [], transports: transportValues,
                detail: "A RotorFS data plane did not provide its performance counters at a session change.",
                discardedCheckpoints: true)
        }

        if pendingLoss == .overflowed {
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .unavailable,
                counters: [], transports: transportValues,
                detail: "Too many completed telemetry sessions accumulated between samples.",
                discardedCheckpoints: true)
        }

        guard unavailableNames.isEmpty else {
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .unavailable,
                counters: [], transports: transportValues,
                detail: "Performance telemetry is unavailable for " +
                    unavailableNames.sorted().joined(separator: ", ") + ".")
        }
        if active.count + pendingPerformance.count > 256 {
            pendingPerformance.removeAllCounters()
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .unavailable,
                counters: [], transports: transportValues,
                detail: "Too many active or completed telemetry sources.",
                discardedCheckpoints: true)
        }
        guard !active.isEmpty || pendingPerformance.count > 0 else {
            return RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: sampledAt, state: .disconnected,
                counters: [], transports: [], detail: nil)
        }

        active.sort {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.managed.item.id.uuidString < $1.managed.item.id.uuidString
        }
        var counters = pendingPerformance.counters
        counters.reserveCapacity(counters.count + active.count)
        for (managed, kind, trustID) in active {
            if managed.performanceSource == nil, kind == .connection,
               let telemetryPath = managed.connectionTelemetryPath {
                managed.performanceSource = try?
                    RotorFSPerformanceCounterReader.Source(
                        path: telemetryPath)
            }
            guard let source = managed.performanceSource,
                  let counter = try? source.read() else {
                return RotorFSServicePerformanceSnapshot(
                    sampledAtNanoseconds: sampledAt, state: .unavailable,
                    counters: [], transports: transportValues,
                    detail: "An active RotorFS data plane did not provide valid performance counters.")
            }
            counters.append(RotorFSServicePerformanceCounter(
                sourceID: managed.item.id, sessionID: counter.sessionID,
                kind: kind, readBytes: counter.readBytes,
                writtenBytes: counter.writtenBytes,
                completedAtNanoseconds: nil, isFinal: false,
                trustID: trustID))
        }
        pendingPerformance.removeAllCounters()
        return RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: sampledAt,
            state: active.isEmpty ? .disconnected : .available,
            counters: counters, transports: transportValues, detail: nil)
    }

    static func monotonicNanoseconds() -> UInt64 {
        var value = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &value) == 0 else { return 0 }
        return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }
}

/// The share server's local control request, `TLShareServerControlRequestWire`
/// in Core/RotorFSCore.h: integers in network byte order, then the
/// identifiers, the fingerprint and the zero-padded RDMA device name.
enum RotorFSShareControlWire {
    private static let magic = UInt32(TLShareServerControlMagic)
    private static let version = UInt32(TLShareServerControlVersion)
    static let disconnectCommand = UInt32(TLShareServerControlDisconnectPeer)
    static let addTrustedPeerCommand = UInt32(TLShareServerControlAddTrustedPeer)
    static let removeTrustedPeerCommand = UInt32(TLShareServerControlRemoveTrustedPeer)
    private static let requestBytes =
        MemoryLayout<TLShareServerControlRequestWire>.size
    private static let fingerprintBytes = MemoryLayout.size(
        ofValue: TLShareServerControlRequestWire().fingerprint)
    private static let deviceBytes = Int(TLShareRDMADeviceBytes)

    static func request(
        requestID: UUID, shareID: UUID, trustID: UUID,
        fingerprint: String, rdmaDevice: String?, command: UInt32
    ) -> Data? {
        let device = rdmaDevice ?? ""
        guard let fingerprintData = fingerprint.data(using: .ascii),
              let deviceData = device.data(using: .ascii),
              fingerprintData.count == fingerprintBytes,
              deviceData.count < deviceBytes,
              device.isEmpty || device.range(
                of: #"^[A-Za-z0-9_]+$"#,
                options: .regularExpression) != nil,
              command == disconnectCommand || command == addTrustedPeerCommand ||
                command == removeTrustedPeerCommand,
              trustID != UUID(uuidString:
                "00000000-0000-0000-0000-000000000000")! else { return nil }
        var data = Data(capacity: requestBytes)
        append(magic, to: &data)
        append(version, to: &data)
        append(command, to: &data)
        append(requestID, to: &data)
        append(shareID, to: &data)
        append(trustID, to: &data)
        data.append(fingerprintData)
        data.append(deviceData)
        data.append(Data(repeating: 0, count: deviceBytes - deviceData.count))
        return data.count == requestBytes ? data : nil
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var networkValue = value.bigEndian
        withUnsafeBytes(of: &networkValue) {
            data.append(contentsOf: $0)
        }
    }

    private static func append(_ value: UUID, to data: inout Data) {
        var bytes = value.uuid
        withUnsafeBytes(of: &bytes) {
            data.append(contentsOf: $0)
        }
    }
}

final class RotorFSShareControlCoordinator: @unchecked Sendable {
    struct Response {
        let success: Bool
        let code: String?
        let message: String?
    }

    private struct Pending {
        let requestID: UUID
        let shareID: UUID
        let trustID: UUID
        let fingerprint: String
        let expectedCommand: UInt32
        var response: Response?
    }

    private let condition = NSCondition()
    private var pending: Pending?

    func begin(
        requestID: UUID, shareID: UUID, trustID: UUID,
        fingerprint: String, expectedCommand: UInt32
    ) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard pending == nil else { return false }
        pending = Pending(
            requestID: requestID, shareID: shareID,
            trustID: trustID,
            fingerprint: fingerprint, expectedCommand: expectedCommand,
            response: nil)
        return true
    }

    func resolve(_ event: RotorFSShareRuntimeEvent) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard var current = pending,
              event.requestID == current.requestID else { return false }
        guard event.shareID == current.shareID,
              event.trustID == current.trustID,
              event.clientFingerprint?.lowercased() == current.fingerprint,
              event.command == current.expectedCommand else {
            guard current.response == nil else { return false }
            current.response = Response(
                success: false, code: "mismatched_control_result",
                message: "The share server confirmed a different authenticated client or share.")
            pending = current
            condition.broadcast()
            return true
        }
        guard let success = event.success,
              event.access != nil,
              event.runtimeTransport == nil ||
                rotorFSRuntimeTransportIsValid(event.runtimeTransport!) else {
            guard current.response == nil else { return false }
            current.response = Response(
                success: false, code: "invalid_control_result",
                message: "The share server returned an incomplete runtime control confirmation.")
            pending = current
            condition.broadcast()
            return true
        }
        guard current.response == nil else { return true }
        current.response = Response(
            success: success, code: event.code, message: event.message)
        pending = current
        condition.broadcast()
        return true
    }

    func cancel(message: String) {
        condition.lock()
        defer { condition.unlock() }
        guard var current = pending, current.response == nil else { return }
        current.response = Response(
            success: false, code: "control_channel_closed", message: message)
        pending = current
        condition.broadcast()
    }

    func wait(timeout: TimeInterval) -> Response? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while pending?.response == nil {
            if !condition.wait(until: deadline) {
                pending = nil
                return nil
            }
        }
        let response = pending?.response
        pending = nil
        return response
    }
}

private final class RotorFSJSONDocumentStream: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var buffer = Data()

    init(limit: Int) { self.limit = limit }

    func append(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        if buffer.count > limit {
            buffer.removeFirst(buffer.count - limit)
        }

        var documents: [Data] = []
        var start: Data.Index?
        var depth = 0
        var inString = false
        var escaped = false
        var consumed = 0
        for index in buffer.indices {
            let byte = buffer[index]
            if start == nil {
                guard byte == 0x7b else { continue }
                start = index
                depth = 1
                continue
            }
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5c {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                continue
            }
            if byte == 0x22 {
                inString = true
            } else if byte == 0x7b {
                depth += 1
            } else if byte == 0x7d {
                depth -= 1
                if depth == 0, let documentStart = start {
                    let documentEnd = buffer.index(after: index)
                    documents.append(buffer.subdata(
                        in: documentStart..<documentEnd))
                    consumed = buffer.distance(
                        from: buffer.startIndex, to: documentEnd)
                    start = nil
                    depth = 0
                    inString = false
                    escaped = false
                }
            }
        }
        if consumed > 0 { buffer.removeFirst(consumed) }
        return documents
    }
}

final class RotorFSConnectionEventCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let stream: RotorFSJSONDocumentStream
    private var documents: [RotorFSObservedDocument] = []
    private var telemetryConnectionID: UUID?
    private var telemetryShareID: UUID?
    private var shareTelemetryPath: String?
    private var telemetryAcknowledgementHandle: FileHandle?
    private var performanceSource: RotorFSPerformanceCounterReader.Source?
    private var telemetryAcquisitionAnswered = false
    private var telemetryAcknowledgementError: String?
    private var documentNotificationHandler:
        (@Sendable (RotorFSConnectionEventCoordinator) -> Void)?

    init(limit: Int) {
        stream = RotorFSJSONDocumentStream(limit: limit)
    }

    func configureTelemetryAcquisition(
        for connectionID: UUID, acknowledgementHandle: FileHandle? = nil
    ) {
        lock.lock()
        telemetryConnectionID = connectionID
        telemetryAcknowledgementHandle = acknowledgementHandle
        lock.unlock()
    }

    func configureShareTelemetry(
        for shareID: UUID, path: String? = nil
    ) {
        lock.lock()
        telemetryShareID = shareID
        shareTelemetryPath = path
        lock.unlock()
    }

    func consumeAvailableData(
        from handle: FileHandle, observationClock: () -> UInt64
    ) -> Bool {
        lock.lock()
        // The read must never block while the coordinator lock is held:
        // a leaked write-side descriptor in a data plane's child could
        // otherwise wedge every consumer of this lock. EAGAIN means the
        // stream is alive with nothing to consume; zero bytes is EOF.
        let descriptor = handle.fileDescriptor
        var data = Data()
        var endOfFile = false
        if RotorFSNonblockingChannelWrite.ensureNonblocking(descriptor) {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while data.count < 1_048_576 {
                let count = buffer.withUnsafeMutableBytes { raw in
                    Darwin.read(descriptor, raw.baseAddress, raw.count)
                }
                if count < 0 && errno == EINTR { continue }
                if count < 0 { break }
                if count == 0 {
                    endOfFile = data.isEmpty
                    break
                }
                data.append(contentsOf: buffer.prefix(count))
            }
        } else {
            endOfFile = true
        }
        guard !endOfFile else {
            lock.unlock()
            return false
        }
        guard !data.isEmpty else {
            let succeeded = telemetryAcknowledgementError == nil
            lock.unlock()
            return succeeded
        }
        let observedAtNanoseconds = observationClock()
        let appendedDocument = appendLocked(
            data, observedAtNanoseconds: observedAtNanoseconds)
        let succeeded = telemetryAcknowledgementError == nil
        let notification = appendedDocument
            ? documentNotificationHandler : nil
        lock.unlock()
        notification?(self)
        return succeeded
    }

    func finish(
        from handle: FileHandle, observedAtNanoseconds: UInt64
    ) {
        lock.lock()
        defer { lock.unlock() }
        // The final drain runs on the supervisor queue. The process
        // exited on this path, so buffered data is finite; a bounded
        // nonblocking loop drains it without ever blocking the queue
        // against a still-open descriptor.
        let descriptor = handle.fileDescriptor
        guard RotorFSNonblockingChannelWrite.ensureNonblocking(descriptor)
        else { return }
        var drained = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while drained.count < 1_048_576 {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            drained.append(contentsOf: buffer.prefix(count))
        }
        guard !drained.isEmpty else { return }
        _ = appendLocked(
            drained, observedAtNanoseconds: observedAtNanoseconds)
    }

    func takeDocuments() -> [RotorFSObservedDocument] {
        lock.lock()
        defer { lock.unlock() }
        let result = documents
        documents.removeAll(keepingCapacity: true)
        return result
    }

    func takePerformanceSource() -> RotorFSPerformanceCounterReader.Source? {
        lock.lock()
        defer { lock.unlock() }
        let result = performanceSource
        performanceSource = nil
        return result
    }

    func performanceSourceReference()
        -> RotorFSPerformanceCounterReader.Source?
    {
        lock.lock()
        defer { lock.unlock() }
        return performanceSource
    }

    func setDocumentNotificationHandler(
        _ handler: @escaping @Sendable (
            RotorFSConnectionEventCoordinator) -> Void
    ) {
        lock.lock()
        documentNotificationHandler = handler
        let shouldNotify = !documents.isEmpty
        lock.unlock()
        if shouldNotify { handler(self) }
    }

    @discardableResult
    private func appendLocked(
        _ data: Data, observedAtNanoseconds: UInt64
    ) -> Bool {
        let appended = stream.append(data)
        documents.append(contentsOf: appended.map { document in
            let performance = observePerformanceLocked(
                from: document,
                receivedAtNanoseconds: observedAtNanoseconds)
            return RotorFSObservedDocument(
                data: document,
                observedAtNanoseconds:
                    performance?.observedAtNanoseconds ??
                        observedAtNanoseconds,
                performanceCounter: performance?.counter)
        })
        return !appended.isEmpty
    }

    private func observePerformanceLocked(
        from document: Data, receivedAtNanoseconds: UInt64
    ) -> (
        counter: RotorFSPerformanceCounterReader.Counter,
        observedAtNanoseconds: UInt64
    )? {
        if telemetryConnectionID != nil {
            guard let counter = observeConnectionPerformanceLocked(
                from: document) else { return nil }
            return (counter, receivedAtNanoseconds)
        }
        guard let shareID = telemetryShareID,
              let event = try? JSONDecoder().decode(
                RotorFSShareRuntimeEvent.self, from: document),
              event.shareID == shareID else { return nil }
        if performanceSource == nil,
           let shareTelemetryPath,
           (event.event == "share_ready" ||
                event.event == "session_connected" ||
                event.event == "session_disconnected") {
            performanceSource = try? RotorFSPerformanceCounterReader.Source(
                path: shareTelemetryPath)
        }
        guard event.event == "session_connected" ||
                event.event == "session_disconnected" else { return nil }
        guard let observedAtNanoseconds =
                event.telemetryObservedAtNanoseconds,
              observedAtNanoseconds > 0,
              observedAtNanoseconds <= receivedAtNanoseconds,
              let sessionID = event.telemetrySessionID,
              let readBytes = event.telemetryReadBytes,
              let writtenBytes = event.telemetryWrittenBytes else { return nil }
        return (
            RotorFSPerformanceCounterReader.Counter(
                sessionID: sessionID, readBytes: readBytes,
                writtenBytes: writtenBytes),
            observedAtNanoseconds)
    }

    private func observeConnectionPerformanceLocked(
        from document: Data
    ) -> RotorFSPerformanceCounterReader.Counter? {
        if telemetryAcquisitionAnswered {
            guard let connectionID = telemetryConnectionID,
                  let event = try? JSONDecoder().decode(
                    RotorFSConnectionRuntimeEvent.self, from: document),
                  event.connectionID == connectionID,
                  event.event == "connection_stopped", !event.mounted else {
                return nil
            }
            return try? performanceSource?.read()
        }
        guard !telemetryAcquisitionAnswered,
              let connectionID = telemetryConnectionID,
              let event = try? JSONDecoder().decode(
                RotorFSConnectionRuntimeEvent.self, from: document),
              event.event == "connection_ready", event.mounted,
              event.connectionID == connectionID else { return nil }

        let response: UInt8
        let baseline: RotorFSPerformanceCounterReader.Counter?
        if let telemetryPath = event.telemetryPath,
           telemetryPath.hasPrefix("/"), !telemetryPath.contains("\0"),
           let source = try? RotorFSPerformanceCounterReader.Source(
            path: telemetryPath),
           let counter = try? source.read() {
            performanceSource = source
            baseline = counter
            response = RotorFSConnectionTelemetryAcquisitionWire.acknowledged
        } else {
            baseline = nil
            response = RotorFSConnectionTelemetryAcquisitionWire.rejected
        }
        telemetryAcquisitionAnswered = true
        guard let acknowledgementHandle = telemetryAcknowledgementHandle else {
            return baseline
        }
        do {
            try acknowledgementHandle.write(contentsOf: Data([response]))
        } catch {
            let writeDetail = error.localizedDescription
            if Darwin.shutdown(
                acknowledgementHandle.fileDescriptor, SHUT_RDWR) == 0 ||
                    errno == ENOTCONN {
                telemetryAcknowledgementError =
                    "Could not acknowledge connection telemetry acquisition: \(writeDetail)"
            } else {
                telemetryAcknowledgementError =
                    "Could not acknowledge connection telemetry acquisition: \(writeDetail); could not shut down the failed channel: \(String(cString: strerror(errno)))"
            }
            telemetryAcknowledgementHandle = nil
        }
        return baseline
    }
}
