import Foundation

/// Whether the session that mounted a volume reads and writes across the
/// Thunderbolt links that prove — "Use multiple Thunderbolt links" as it was
/// when the volume mounted. A reconnect may choose new routes, but keeps this
/// policy until that volume is ejected. The Agent retains it beside the
/// broker directory, not on disk.
enum RotorFSConnectionShardingPolicy: String, Codable, Equatable, Sendable {
    case singleLink = "single_link"
    case multiLink = "multi_link"
}

/// Why this Mac's configuration cannot be loaded, when the reason is the
/// file itself rather than a moment it could not be read: it is damaged,
/// or a newer RotorFS wrote it. Either way nothing RotorFS does next can
/// read it, so the App offers Reset RotorFS… for it; a failure that
/// might pass on its own is not one of these and keeps Try Again.
enum RotorFSConfigurationProblem: String, Codable, Equatable, Sendable {
    case unreadable
    case newerVersion = "newer_version"
}

/// The local link a route runs over, by the interface this Mac reaches it
/// on. It orders routes and names them. It is never authorization: the
/// exact pair (trust epoch ID, SPKI fingerprint) is, as it was.
enum RotorFSLinkClass: String, Codable, Equatable, Hashable, Sendable,
    CaseIterable
{
    case thunderbolt
    case ethernet
    case wifi
    case unknown

    /// Wired before wireless, the cable before both, an unknown link last.
    var rank: Int {
        switch self {
        case .thunderbolt: return 0
        case .ethernet: return 1
        case .wifi: return 2
        case .unknown: return 3
        }
    }
}

// The worker owns its operation and publishes one immutable result. The
// connection session remains the only owner of connection state.
// All cross-thread access to completion and cancellation uses this lock.
final class TLConnectionPendingOperation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: Value?
    private var cancelled = false

    init(_ operation: @escaping @Sendable (@Sendable () -> Bool) -> Value) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let value = operation { self.isCancelled }
            lock.lock()
            completion = value
            lock.unlock()
        }
    }

    var result: Value? {
        lock.lock()
        defer { lock.unlock() }
        return completion
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

enum RotorFSConnectionTelemetryAcquisitionWire {
    static let acknowledged: UInt8 = 0x41
    static let rejected: UInt8 = 0x52
}

/// The status a connection session the Agent hosts ends with when it
/// fails, as the Agent reads it from the session's result.
enum RotorFSSessionExitStatus {
    static let failed: Int32 = 2
    /// A runtime lease another holder has: what the session asked for is
    /// already running or changing, and the answer is to wait and try
    /// again (EX_TEMPFAIL). The lease is the first thing a connect session
    /// takes, so a session that ends this way has mounted nothing.
    static let busy: Int32 = EX_TEMPFAIL
    /// A resume the mounted folder's module refused for a reason no later
    /// attempt changes (EX_NOPERM): the peer serves the share under
    /// another identity, or has withdrawn the write access the volume
    /// was mounted with. The answer is the eject and a new Connect.
    static let resumeRefused: Int32 = EX_NOPERM
}

enum RotorFSConnectionStopReason: String, Codable, Equatable, Sendable {
    case requested
    case administrative
    case interrupted
    // Retained for existing event consumers. Mount-table absence alone
    // does not establish an eject; it can also follow extension termination.
    case ejected
    case mountDisappeared = "mount_disappeared"
}

enum RotorFSConnectionInterruptionCause:
    String, Codable, Equatable, Sendable
{
    case transportLost = "transport_lost"
    case transportHealthUnproved = "transport_health_unproved"
    case serverEnded = "server_ended"
    case mountDisappeared = "mount_disappeared"
    case supervisingProcessEnded = "supervising_process_ended"
    /// A replacement Agent found the volume still mounted from the Agent
    /// before it: a crash or a restart, which nothing can tell apart.
    case agentRestarted = "agent_restarted"
    /// The session handed its volume over so that a resume can upgrade the
    /// connection to a faster route: nothing failed, and the resume follows
    /// at once.
    case handover
    /// One of the session's Thunderbolt links went down while another stayed
    /// up: the volume holds what apps ask of it, and a resume downgrades the
    /// connection to the links still up at once.
    case laneLost = "lane_lost"
}

enum TLCredentialBrokerDrainLimits {
    static let maximumImmediateRequests = 8
    static let initialWaitMilliseconds: Int32 = 100
    static let clientExchangeTimeoutMilliseconds: Int32 = 50

    static var maximumPassSeconds: TimeInterval {
        TimeInterval(initialWaitMilliseconds) / 1_000 +
            TimeInterval(
                maximumImmediateRequests *
                    Int(clientExchangeTimeoutMilliseconds)) / 1_000
    }
}

enum TLMonotonicTimePolicy {
    static let nanosecondsPerSecond: UInt64 = 1_000_000_000

    static func nanoseconds(for seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = seconds * TimeInterval(nanosecondsPerSecond)
        return scaled >= TimeInterval(UInt64.max)
            ? UInt64.max : UInt64(scaled.rounded(.up))
    }

    static func addingSaturated(
        _ intervalNanoseconds: UInt64, to uptimeNanoseconds: UInt64
    ) -> UInt64 {
        let (sum, overflow) = uptimeNanoseconds.addingReportingOverflow(
            intervalNanoseconds)
        return overflow ? UInt64.max : sum
    }

    static func hasElapsed(
        _ seconds: TimeInterval, since startedAtNanoseconds: UInt64,
        at sampledAtNanoseconds: UInt64
    ) -> Bool {
        guard sampledAtNanoseconds >= startedAtNanoseconds else {
            return false
        }
        return sampledAtNanoseconds - startedAtNanoseconds >=
            nanoseconds(for: seconds)
    }

    /// How long is left until a deadline, which is nothing once it has
    /// passed. A wait computed from it never runs past the moment the
    /// waiter has to decide something.
    static func seconds(
        until deadlineNanoseconds: UInt64, from nowNanoseconds: UInt64
    ) -> TimeInterval {
        guard deadlineNanoseconds > nowNanoseconds else { return 0 }
        return TimeInterval(deadlineNanoseconds - nowNanoseconds) /
            TimeInterval(nanosecondsPerSecond)
    }
}

/// A connection's nested deadlines: a session's wait for a healthy mount,
/// the Agent's wait for a stopped session to end, and the service's
/// deadline for its Stop reply. Each outlasts the one before it.
enum TLConnectionTimingPolicy {
    // The longest a session waits on fskitd's answer to a mount request.
    static let mountRequestTotalSeconds: TimeInterval = 30
    static let agentControlTimeoutSeconds: TimeInterval = 35
    static let serviceReplyTimeoutSeconds: TimeInterval = 40

    static var agentTimeoutsAreSafe: Bool {
        agentControlTimeoutSeconds > mountRequestTotalSeconds &&
            serviceReplyTimeoutSeconds > agentControlTimeoutSeconds
    }
}

enum TLCredentialBrokerDrainObservation: Equatable, Sendable {
    case handledRequest
    case rejectedRequest
    case idle
    case infrastructureFailure
}

struct TLCredentialBrokerDrainState: Equatable, Sendable {
    let maximumRequestCount: Int
    private(set) var attemptedRequestCount = 0
    private(set) var rejectedRequestCount = 0
    private(set) var reachedIdle = false
    private(set) var infrastructureFailed = false

    init(
        maximumRequestCount: Int =
            TLCredentialBrokerDrainLimits.maximumImmediateRequests
    ) {
        self.maximumRequestCount = max(1, maximumRequestCount)
    }

    var mayAttemptRequest: Bool {
        !reachedIdle && !infrastructureFailed &&
            attemptedRequestCount < maximumRequestCount
    }

    var completedBoundedPass: Bool {
        reachedIdle || infrastructureFailed ||
            attemptedRequestCount >= maximumRequestCount
    }

    mutating func record(_ observation: TLCredentialBrokerDrainObservation) {
        guard mayAttemptRequest else { return }
        switch observation {
        case .handledRequest:
            attemptedRequestCount += 1
        case .rejectedRequest:
            attemptedRequestCount += 1
            rejectedRequestCount += 1
        case .idle:
            reachedIdle = true
        case .infrastructureFailure:
            infrastructureFailed = true
        }
    }
}

enum TLConnectionRelayInterruptionPolicy {
    static let relayLossGraceSeconds: TimeInterval = 0.5
    // The bound on noticing a lost cable: the cable keepalive of the pinned
    // TLS relay plus one classification. A session over the network has no
    // cable to lose and waits out its own link's keepalive first — five
    // seconds over wired Ethernet, eleven over Wi-Fi and over a link
    // nothing named — and then takes the same classification.
    static let maximumLossDetectionSeconds: TimeInterval = 5
    static let rdmaProbeCadenceSeconds: TimeInterval = 1
    // A successful direct-device sample must finish inside this strict
    // deadline. The remaining half second belongs to control reads, mount
    // inspection, and scheduler delay in the five-second cable-loss bound.
    static let maximumSuccessfulRDMAProbeSeconds: TimeInterval = 1.5
    static let maximumSynchronousRDMAProbeSeconds: TimeInterval = 2
    // Stop trusting direct-device monitoring when it cannot produce an
    // authoritative sample inside this window. A final bounded broker drain
    // still fits inside the five-second cable-loss requirement.
    static let maximumDirectDeviceMonitoringSilenceSeconds: TimeInterval = 4
    // A gap this long in work that runs every few milliseconds means the
    // host stopped running RotorFS, not that the device is slow: a probe's
    // wait polls every 10 ms, an enumeration thread runs as soon as it is
    // started, and the monitor checks its deadline after every broker pass,
    // which takes half a second at most when it serves no credential
    // request. Twice that pass, so a full pass and a mount-table read never
    // count. A pass that serves one can wait on the configuration lock and
    // on a connect, so the gap after it is RotorFS's own work and the
    // monitor does not count it (see `TLDirectDeviceMonitor`).
    static let hostStallThresholdSeconds: TimeInterval = 1
    // Time the monitor could not look is not the device's silence, so a
    // measured stall extends the monitoring window once, by the stall, up
    // to this much. A longer stall, or another one in the same window, still
    // ends the session at the extended deadline.
    static let maximumHostStallExtensionSeconds: TimeInterval = 5

    static func transportIsDead(
        relayIsActiveAfterProbe: Bool, directTransportIsDead: Bool
    ) -> Bool {
        !relayIsActiveAfterProbe || directTransportIsDead
    }

    static func shouldProbeRDMA(
        transportIsDead: Bool,
        lastStartedAtNanoseconds: UInt64?,
        sampledAtNanoseconds: UInt64
    ) -> Bool {
        guard !transportIsDead else { return false }
        guard let lastStartedAtNanoseconds else { return true }
        return TLMonotonicTimePolicy.hasElapsed(
            rdmaProbeCadenceSeconds,
            since: lastStartedAtNanoseconds,
            at: sampledAtNanoseconds)
    }

    static func successfulRDMAProbeIsFresh(
        startedAtNanoseconds: UInt64,
        observedAtNanoseconds: UInt64
    ) -> Bool {
        guard observedAtNanoseconds >= startedAtNanoseconds else {
            return false
        }
        return observedAtNanoseconds - startedAtNanoseconds <=
            TLMonotonicTimePolicy.nanoseconds(
                for: maximumSuccessfulRDMAProbeSeconds)
    }

    /// The extension the monitoring window holds once a gap was measured
    /// in it. A gap that reaches the stall threshold extends a window not
    /// yet extended, by the gap and at most by the cap; a shorter gap, a
    /// second stall, or a window not yet open changes nothing.
    static func monitoringWindowExtension(
        monitoringWindowStartedAtNanoseconds: UInt64?,
        currentExtensionNanoseconds: UInt64?,
        measuredGapNanoseconds: UInt64
    ) -> UInt64? {
        guard monitoringWindowStartedAtNanoseconds != nil,
              currentExtensionNanoseconds == nil,
              measuredGapNanoseconds >= TLMonotonicTimePolicy.nanoseconds(
                  for: hostStallThresholdSeconds) else {
            return currentExtensionNanoseconds
        }
        return min(
            measuredGapNanoseconds,
            TLMonotonicTimePolicy.nanoseconds(
                for: maximumHostStallExtensionSeconds))
    }

    /// Whether the window ran out with no fresh sample. Probes may start at
    /// any moment of the window, and nothing here waits on one: a probe
    /// still running at the deadline does not hold the decision back.
    static func directDeviceMonitoringSilenceExpired(
        monitoringWindowStartedAtNanoseconds: UInt64?,
        hostStallExtensionNanoseconds: UInt64?,
        sampledAtNanoseconds: UInt64
    ) -> Bool {
        guard let monitoringWindowStartedAtNanoseconds,
              sampledAtNanoseconds >= monitoringWindowStartedAtNanoseconds
        else { return false }
        return sampledAtNanoseconds - monitoringWindowStartedAtNanoseconds >=
            TLMonotonicTimePolicy.addingSaturated(
                hostStallExtensionNanoseconds ?? 0,
                to: TLMonotonicTimePolicy.nanoseconds(
                    for: maximumDirectDeviceMonitoringSilenceSeconds))
    }

    static func brokerInfrastructureFailureCause(
        transportIsDead: Bool,
        brokerDrainState: TLCredentialBrokerDrainState
    ) -> RotorFSConnectionInterruptionCause? {
        guard !transportIsDead,
              brokerDrainState.infrastructureFailed else { return nil }
        return .transportHealthUnproved
    }

    static func relayLossGraceExpired(
        observedAtNanoseconds: UInt64?,
        sampledAtNanoseconds: UInt64
    ) -> Bool {
        guard let observedAtNanoseconds else { return false }
        return TLMonotonicTimePolicy.hasElapsed(
            relayLossGraceSeconds, since: observedAtNanoseconds,
            at: sampledAtNanoseconds)
    }

    static func brokerDrainCompletedAfterLoss(
        observedAtNanoseconds: UInt64?,
        completedAtNanoseconds: UInt64
    ) -> Bool {
        guard let observedAtNanoseconds else { return false }
        return completedAtNanoseconds >= observedAtNanoseconds
    }

    static var worstCaseRelayClassificationAfterSignalSeconds: TimeInterval {
        // A relay can fail at probe start. The grace runs during that probe;
        // one bounded post-loss drain then preserves terminal priority.
        maximumSynchronousRDMAProbeSeconds +
            max(
                relayLossGraceSeconds,
                TLCredentialBrokerDrainLimits.maximumPassSeconds)
    }

    static var worstCaseDirectDeviceLossDetectionSeconds: TimeInterval {
        // An authoritative absence sample uses the loss grace and a bounded
        // post-loss broker drain. Repeated unavailable samples instead end at
        // the monitoring-silence deadline, followed by one bounded drain.
        // A measured host stall moves that deadline by the time the host
        // stood still, which this bound does not count.
        maximumDirectDeviceMonitoringSilenceSeconds +
            TLCredentialBrokerDrainLimits.maximumPassSeconds
    }

    /// Whether `lost` of a session's `links` Thunderbolt links going down is
    /// a lost lane: at least one went and at least one did not.
    static func laneLost(links: Int, lost: Int) -> Bool {
        links > 1 && lost > 0 && lost < links
    }

    static func cause(
        terminalReportReceived: Bool, transportIsDead: Bool,
        brokerDrainState: TLCredentialBrokerDrainState,
        relayLossGraceExpired: Bool,
        brokerDrainCompletedAfterLoss: Bool
    ) -> RotorFSConnectionInterruptionCause? {
        if terminalReportReceived { return .serverEnded }
        guard transportIsDead, brokerDrainState.completedBoundedPass,
              relayLossGraceExpired,
              brokerDrainCompletedAfterLoss else { return nil }
        return .transportLost
    }
}

/// One completed direct-device sample, as the connection loop read it.
struct TLDirectDeviceSample: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// The inventory answered and lists the selected device.
        case present
        /// The inventory answered without the selected device.
        case selectedDeviceAbsent
        /// The inventory gave no answer: unavailable, stale or timed out.
        case unanswered
    }

    let outcome: Outcome
    let requestedAtNanoseconds: UInt64
    let completedAtNanoseconds: UInt64
    /// The longest the host held this sample: its worker's late start, or
    /// the enumeration wait's own longest gap.
    let hostGapNanoseconds: UInt64

    /// A sample that lists the device and finished inside the strict
    /// probe deadline, which is what keeps monitoring trusted.
    var isFresh: Bool {
        outcome == .present &&
            TLConnectionRelayInterruptionPolicy.successfulRDMAProbeIsFresh(
                startedAtNanoseconds: requestedAtNanoseconds,
                observedAtNanoseconds: completedAtNanoseconds)
    }
}

/// The direct-device monitoring of one RDMA connection, advanced once per
/// check of the connection loop. The loop keeps the I/O (the probe
/// thread, the broker pass, the logs) and hands this the time of the
/// check and what its probe did, so every decision about the window can be
/// fed synthetic times.
///
/// The window opens at the start of the last fresh sample and closes four
/// seconds later. Probes keep starting until it closes, and a probe still
/// running then does not hold the decision back: a fresh sample that
/// completes after the window closed opens no new one. Time the host
/// measurably stood still extends the window once, by at most the cap.
///
/// The first check that finds the window closed records the failure, and
/// the loop acts on it once a broker pass has completed after it, so a
/// failure seen at a check's own time waits for one more check. Evidence
/// read by then can still move the deadline, in three ways:
///
/// - A stall the recording check could not count, because it followed a
///   broker pass that served a credential request, measured by a probe
///   still running when that check looked.
/// - A stall a later check measures itself, after an idle broker pass.
/// - A fresh sample that completed before the deadline and was published
///   after the recording check.
///
/// A stall moves the deadline only while the window has no extension. A
/// failure the moved deadline no longer reaches is withdrawn, and probes
/// start again. A stall a later check measured itself came after the
/// recording check, so it puts the deadline no later than that later
/// check: with nothing fresh, the window is seen closed again there. A
/// fresh sample that completed inside the window that stall extends opens
/// a new window instead, as it would have had the loop not looked at the
/// deadline. Nothing else moves the deadline, so otherwise the earliest
/// sighting stands. A probe that publishes only after the loop acted comes
/// too late: a failure recorded after a served broker pass, with the
/// next pass served and short too, can end the session before the probe
/// the host held reports the stall.
struct TLDirectDeviceMonitor: Equatable, Sendable {
    enum Probe: Equatable, Sendable {
        case idle
        case running
        case completed(TLDirectDeviceSample)
    }

    struct Step: Equatable, Sendable {
        /// The gap since the previous check, zero when it does not count.
        var checkGapNanoseconds: UInt64 = 0
        /// When the sample read in this check proved the device absent.
        /// That is transport loss, which takes the fast loss path.
        var selectedDeviceAbsentAtNanoseconds: UInt64?
        /// The measured gap that extended the window in this check. A
        /// window that a fresh sample replaced in the same check is not
        /// reported: its extension only decided that sample.
        var extendedForGapNanoseconds: UInt64?
        /// Whether the loop starts a probe now.
        var startProbe = false
    }

    private(set) var windowStartedAtNanoseconds: UInt64?
    private(set) var hostStallExtensionNanoseconds: UInt64?
    /// The earliest time the window was seen closed. Nil while it is open,
    /// and again once evidence read later moved its deadline past that
    /// time.
    private(set) var failureObservedAtNanoseconds: UInt64?
    private var lastCheckAtNanoseconds: UInt64?
    private var lastProbeStartedAtNanoseconds: UInt64?
    /// The longest check gap counted since the last probe started. Each
    /// one comes after that probe's request, so it lies inside the window
    /// the probe's fresh sample would open.
    private var longestCheckGapSinceProbeStartedNanoseconds: UInt64 = 0

    /// One check, made after a broker pass. The gap since the previous
    /// check counts as a host stall only after an idle pass: a pass that
    /// took up a credential request can wait on the configuration lock and
    /// on a connect, which is RotorFS's own work, not the host standing
    /// still. A failure an earlier check recorded is weighed again against
    /// the window this check leaves, before this check looks for one.
    mutating func check(
        atNanoseconds now: UInt64,
        brokerPassWasIdle: Bool,
        transportIsDead: Bool,
        probe: Probe
    ) -> Step {
        typealias Policy = TLConnectionRelayInterruptionPolicy
        var step = Step()
        if brokerPassWasIdle, let last = lastCheckAtNanoseconds, now > last {
            step.checkGapNanoseconds = now - last
        }
        lastCheckAtNanoseconds = now
        longestCheckGapSinceProbeStartedNanoseconds = max(
            longestCheckGapSinceProbeStartedNanoseconds,
            step.checkGapNanoseconds)
        // The order keeps the decision from depending on when the loop
        // looks. The stall measured since a sample was requested (its own
        // host gap, or the gap of any check made while it ran, this one
        // included) is time the host could not look. It lies inside the
        // window the sample was requested in, and inside the one the
        // sample would open at its request. So it extends the old window
        // first, once per window as always, and the sample is judged
        // against that window. A fresh sample that completed before the
        // window closed opens a new one at its request, however late it is
        // read, and the new window takes the same stall, whichever check
        // measured it. A sample that completed when the window had already
        // closed came too late: like an unanswered sample, it is a
        // sighting of the closed window at its completion.
        var measuredGap = step.checkGapNanoseconds
        var completedWithoutWindowAt: UInt64?
        if case .completed(let sample) = probe {
            if sample.outcome == .selectedDeviceAbsent {
                step.selectedDeviceAbsentAtNanoseconds =
                    sample.completedAtNanoseconds
            } else {
                measuredGap = max(
                    longestCheckGapSinceProbeStartedNanoseconds,
                    sample.hostGapNanoseconds)
                extendWindow(forGap: measuredGap, step: &step)
                if sample.isFresh,
                   !Policy.directDeviceMonitoringSilenceExpired(
                       monitoringWindowStartedAtNanoseconds:
                           windowStartedAtNanoseconds,
                       hostStallExtensionNanoseconds:
                           hostStallExtensionNanoseconds,
                       sampledAtNanoseconds: sample.completedAtNanoseconds) {
                    windowStartedAtNanoseconds = sample.requestedAtNanoseconds
                    hostStallExtensionNanoseconds = nil
                    step.extendedForGapNanoseconds = nil
                } else {
                    completedWithoutWindowAt = sample.completedAtNanoseconds
                }
            }
        }
        extendWindow(forGap: measuredGap, step: &step)
        // A failure an earlier check recorded stands only if the window,
        // as this check leaves it, had closed by then. Two things move the
        // deadline. A measured stall extends a window not yet extended.
        // The stall may be one the recording check could not count: it
        // followed a broker pass that served a credential request, which
        // counts no gap, while the probe the host held was still running.
        // Or a fresh sample that completed before the deadline, and was
        // published after that check, opens a new window. Either way the
        // failure was premature and is withdrawn. The stall may also be
        // one this check measured itself. It came after the recording
        // check, so it puts the deadline no later than this check: with
        // nothing fresh, the window is seen closed again here. A fresh
        // sample that completed inside the window that stall extends
        // opens a new window, as it would have had the loop not looked at
        // the deadline. The window takes one extension, and a sample that
        // completed after the deadline opens none, so with no such
        // evidence the deadline stays and the failure stands.
        if let failedAt = failureObservedAtNanoseconds,
           !Policy.directDeviceMonitoringSilenceExpired(
               monitoringWindowStartedAtNanoseconds: windowStartedAtNanoseconds,
               hostStallExtensionNanoseconds: hostStallExtensionNanoseconds,
               sampledAtNanoseconds: failedAt) {
            failureObservedAtNanoseconds = nil
        }
        // The earliest moment the window is seen closed is kept, so a
        // sample read later never moves the decision back.
        for sampledAt in [completedWithoutWindowAt, now].compactMap({ $0 })
        where failureObservedAtNanoseconds == nil &&
            Policy.directDeviceMonitoringSilenceExpired(
                monitoringWindowStartedAtNanoseconds: windowStartedAtNanoseconds,
                hostStallExtensionNanoseconds: hostStallExtensionNanoseconds,
                sampledAtNanoseconds: sampledAt) {
            failureObservedAtNanoseconds = sampledAt
        }
        // One probe runs at a time, and none starts while a failure stands
        // or once the transport is lost.
        if probe != .running, failureObservedAtNanoseconds == nil,
           Policy.shouldProbeRDMA(
               transportIsDead: transportIsDead ||
                   step.selectedDeviceAbsentAtNanoseconds != nil,
               lastStartedAtNanoseconds: lastProbeStartedAtNanoseconds,
               sampledAtNanoseconds: now) {
            windowStartedAtNanoseconds = windowStartedAtNanoseconds ?? now
            lastProbeStartedAtNanoseconds = now
            longestCheckGapSinceProbeStartedNanoseconds = 0
            step.startProbe = true
        }
        return step
    }

    /// Extends the current window by a measured gap when the gap is a
    /// host stall and the window has no extension yet.
    private mutating func extendWindow(forGap gap: UInt64, step: inout Step) {
        guard hostStallExtensionNanoseconds == nil,
              let extended = TLConnectionRelayInterruptionPolicy
                  .monitoringWindowExtension(
                      monitoringWindowStartedAtNanoseconds:
                          windowStartedAtNanoseconds,
                      currentExtensionNanoseconds: nil,
                      measuredGapNanoseconds: gap) else { return }
        hostStallExtensionNanoseconds = extended
        step.extendedForGapNanoseconds = gap
    }
}

enum RotorFSConnectionInterruptionMountOutcome:
    String, Codable, Equatable, Sendable
{
    case exactPresent = "exact_present"
    case exactAbsent = "exact_absent"
    case unproved
}

/// The observation that selected an interruption, independent of its user-facing
/// cause. These fixed values are safe to expose in diagnostic logs.
enum RotorFSConnectionInterruptionDiagnosticReason: String, Codable, CaseIterable, Sendable {
    case mountDisappeared = "mount_disappeared"
    case telemetryAcquisitionFailed = "telemetry_acquisition_failed"
    case extensionTerminalReport = "extension_terminal_report"
    case relayEnded = "relay_ended"
    case rdmaDeviceAbsent = "rdma_device_absent"
    case brokerDrainFailed = "broker_drain_failed"
    case rdmaMonitoringDeadline = "rdma_monitoring_deadline"
    case agentControlChannelEnded = "agent_control_channel_ended"
    case sessionEndedWithoutReport = "session_ended_without_report"
    case mountAdoptedAtAgentStart = "mount_adopted_at_agent_start"
    case handover
}

struct RotorFSConnectionInterruption: Codable, Equatable, Sendable {
    let eventID: UUID
    let connectionID: UUID
    let occurredAt: Date
    let previousTransport: String?
    let cause: RotorFSConnectionInterruptionCause
    let mountOutcome: RotorFSConnectionInterruptionMountOutcome
    let detail: String
    /// Whether a Reconnect could start on this interruption right now.
    ///
    /// It is not a property of the event, and nothing that mints one can
    /// answer it: what makes a resume possible is the credential broker
    /// session directory the Agent kept, the interrupted session having
    /// finished unwinding, and an active trust epoch, and all three move
    /// after the event was recorded — the directory dies with the Agent
    /// that owned the mount, so a volume adopted by a replacement Agent
    /// is exact and present and still not resumable. So a session
    /// emitting its own interruption records `false` here, and the
    /// supervisor stamps the live answer onto every status it publishes,
    /// from the one predicate its Reconnect verb enforces. A notification
    /// cannot wait for a status, so the one it is published with carries
    /// the durable half of that answer alone. Nowhere else is this worth
    /// reading.
    let resumable: Bool
    /// Effective access of the ended session, independent of live mount state
    /// and later catalog grants. Nil when no session access was observed.
    var sessionAccess: RotorFSWireAccess? = nil
    /// Every runtime event identifies the observation that selected it.
    let diagnosticReason: RotorFSConnectionInterruptionDiagnosticReason
    /// Whether the Agent is trying to resume this interruption on its own
    /// right now: **Reconnect folders automatically** is on, and the
    /// interruption's attempts are still running within their window. Like
    /// `resumable`, it is the Agent's answer, stamped on every status and
    /// on the banner, and never true where `resumable` is false.
    var reconnectsAutomatically = false

    /// The same event carrying the Agent's answers as of this status.
    func withResumable(
        _ resumable: Bool, reconnectsAutomatically: Bool = false
    ) -> Self {
        Self(
            eventID: eventID, connectionID: connectionID,
            occurredAt: occurredAt, previousTransport: previousTransport,
            cause: cause, mountOutcome: mountOutcome, detail: detail,
            resumable: resumable, sessionAccess: sessionAccess,
            diagnosticReason: diagnosticReason,
            reconnectsAutomatically: resumable && reconnectsAutomatically)
    }
}

/// The Agent's end of a connection session's control channel.
///
/// Nothing is framed on it: the Agent has no control command for a
/// connection session, and a session ends by signal or by the channel
/// closing. The bound keeps a session from reading without limit from a
/// channel the Agent still owns.
enum RotorFSConnectionControlWire {
    static let maximumDocumentBytes = 4_096
}

enum RotorFSWireAccess: String, Codable, Equatable, Hashable, Sendable {
    case readOnly = "read_only"
    case readWrite = "read_write"
}

struct RotorFSIdentityStatus: Codable, Equatable, Sendable {
    let status: String
    let fingerprint: String?
    let detail: String?
    /// This Mac's model code ("Mac15,14"); nil when it could not be read.
    let hardwareModel: String?

    init(
        status: String, fingerprint: String?, detail: String?,
        hardwareModel: String? = nil
    ) {
        self.status = status
        self.fingerprint = fingerprint
        self.detail = detail
        self.hardwareModel = hardwareModel
    }

    private enum CodingKeys: String, CodingKey {
        case status, fingerprint, detail, hardwareModel
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(status, forKey: .status)
        try values.encodeNullable(fingerprint, forKey: .fingerprint)
        try values.encodeNullable(detail, forKey: .detail)
        try values.encodeNullable(hardwareModel, forKey: .hardwareModel)
    }
}

struct RotorFSReadiness: Codable, Equatable, Sendable {
    let result: String
    let bridgeAddress: String?
    let rdmaDevice: String?
    let identityStatus: String
    let discoveryAvailable: Bool
    let issues: [String]

    private enum CodingKeys: String, CodingKey {
        case result, bridgeAddress, rdmaDevice, identityStatus
        case discoveryAvailable, issues
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(result, forKey: .result)
        try values.encodeNullable(bridgeAddress, forKey: .bridgeAddress)
        try values.encodeNullable(rdmaDevice, forKey: .rdmaDevice)
        try values.encode(identityStatus, forKey: .identityStatus)
        try values.encode(discoveryAvailable, forKey: .discoveryAvailable)
        try values.encode(issues, forKey: .issues)
    }
}

enum RotorFSShareDesiredState: String, Codable, Equatable, Sendable {
    case running
    case stopped
}

struct RotorFSShareRecord: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let path: String
    let port: UInt16
    let access: RotorFSWireAccess
    let desiredState: RotorFSShareDesiredState

    init(
        id: UUID, name: String, path: String, port: UInt16,
        access: RotorFSWireAccess,
        desiredState: RotorFSShareDesiredState = .running
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.port = port
        self.access = access
        self.desiredState = desiredState
    }
}

struct RotorFSConnectionRecord: Codable, Equatable, Sendable {
    let id: UUID
    let peerTrustID: UUID
    let remoteShareID: UUID
    let cachedPeerName: String
    let cachedShareName: String
    let cachedPort: UInt16
    let mountPath: String
    let mounted: Bool
    let cachedAccess: RotorFSWireAccess
    let catalogObservedAt: Date
    let trustState: String
    let runtimeTransport: String?
    /// The local link the running route travels over, beside the protocol
    /// it speaks. The transport is the protocol and is the same on both
    /// Macs; the link is this Mac's own, and nil wherever nothing named
    /// one, which the App reads as the network with no name.
    let routeClass: String?
    var runtimeAccess: RotorFSWireAccess? = nil
    /// How many RDMA lanes the running session reads over, 1 to 4, as its
    /// last ready event reported; nil while it runs over TCP or is not
    /// mounted.
    var readLanes: Int? = nil
    /// Whether the mounted volume reads across more than one Thunderbolt
    /// link — "Use multiple Thunderbolt links" as it was when the volume
    /// mounted, which every resume of it keeps — so whether upgrading its
    /// connection to a faster link can add links; nil while nothing is
    /// mounted.
    var multiLink: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case id, peerTrustID, remoteShareID
        case cachedPeerName, cachedShareName, cachedPort, cachedAccess
        case catalogObservedAt, mountPath, mounted, trustState, runtimeTransport, runtimeAccess
        case routeClass, readLanes, multiLink
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(peerTrustID, forKey: .peerTrustID)
        try values.encode(remoteShareID, forKey: .remoteShareID)
        try values.encode(cachedPeerName, forKey: .cachedPeerName)
        try values.encode(cachedShareName, forKey: .cachedShareName)
        try values.encode(cachedPort, forKey: .cachedPort)
        try values.encode(mountPath, forKey: .mountPath)
        try values.encode(mounted, forKey: .mounted)
        try values.encode(cachedAccess, forKey: .cachedAccess)
        try values.encode(catalogObservedAt, forKey: .catalogObservedAt)
        try values.encode(trustState, forKey: .trustState)
        try values.encodeNullable(runtimeTransport, forKey: .runtimeTransport)
        try values.encodeNullable(routeClass, forKey: .routeClass)
        try values.encodeNullable(runtimeAccess, forKey: .runtimeAccess)
        try values.encodeNullable(readLanes, forKey: .readLanes)
        try values.encodeNullable(multiLink, forKey: .multiLink)
    }
}

struct RotorFSCommandError: LocalizedError, Codable, Equatable, Sendable {
    let code: String
    let step: String
    let message: String
    let recovery: String

    var errorDescription: String? { message }
    var recoverySuggestion: String? { recovery }
}

/// Shared wording also identifies the asynchronous failure carried in a mount's
/// detail, so the folder row and the immediate command offer the same recovery.
enum RotorFSMultiLinkConnectionFailure: String, Error, LocalizedError, CaseIterable, Sendable {
    case trustRequired
    case inconsistentLinks

    var message: String {
        switch self {
        case .trustRequired: return RotorFSReportCode.rfs139.message
        case .inconsistentLinks: return RotorFSReportCode.rfs215.message
        }
    }

    var recovery: String {
        switch self {
        case .trustRequired:
            return "Review the pairing on the card for that Mac, then connect again."
        case .inconsistentLinks:
            return "Check the Thunderbolt links, or turn off “Use multiple Thunderbolt links” in Settings → Connections, then connect again."
        }
    }

    var reconnectRecovery: String {
        if self == .trustRequired { return recovery }
        return "Check the Thunderbolt links. To change the multi-link setting, eject the folder in Finder, change “Use multiple Thunderbolt links” in Settings → Connections, then connect again."
    }

    var errorDescription: String? { message }

    static func matching(_ detail: String?) -> Self? {
        allCases.first { $0.message == detail }
    }

    func commandError(step: String) -> RotorFSCommandError {
        .init(code: "multi_link_unavailable", step: step, message: message,
              recovery: step == "connection_reconnect" ? reconnectRecovery : recovery)
    }
}

/// A Thunderbolt port gives all the processes of a Mac a few RDMA queue
/// pairs between them. While other apps hold them all, RotorFS cannot make
/// its link over that port, and a folder runs over a slower connection where
/// one answers. The sentence is the report catalog's, so the failure a
/// connection ends on, where no other route answers, and the note a running
/// folder carries are one sentence under one code.
struct RotorFSQueuePairsUnavailable: Error, LocalizedError, Equatable, Sendable {
    /// Where the port refused a queue pair: the route probe's own, before a
    /// route was chosen, or the link's, when a lane attached to it.
    enum Step: Sendable { case probe, attach }

    let step: Step

    static let message = RotorFSReportCode.rfs434.message
    /// What a running folder is told: its row offers Use Faster Link.
    static let recovery = RotorFSReportCode.rfs434.recovery
    /// What a folder that could not connect at all is told.
    static let connectRecovery =
        "Quit the app that uses RDMA on this port, then connect again."

    var errorDescription: String? { Self.message }
    var recoverySuggestion: String? { Self.connectRecovery }

    /// Whether `detail` is this sentence, as a connection's status carries
    /// it.
    static func matches(_ detail: String?) -> Bool {
        detail?.trimmingCharacters(in: .whitespacesAndNewlines) == message
    }

    var commandError: RotorFSCommandError {
        .init(
            code: "rdma_queue_pairs_unavailable", step: "connection",
            message: Self.message, recovery: Self.connectRecovery)
    }
}

struct RotorFSCommandErrorEnvelope: Codable, Equatable, Sendable {
    let error: RotorFSCommandError
}

private extension KeyedEncodingContainer {
    mutating func encodeNullable<Value: Encodable>(
        _ value: Value?, forKey key: Key
    ) throws {
        if let value {
            try encode(value, forKey: key)
        } else {
            try encodeNil(forKey: key)
        }
    }
}

/// A saved connection of a revoked epoch whose volume the user has not
/// ejected. Its RDMA endpoint is still the previous trust's, so a new trust
/// to the same Mac fails inside the proof helper, in the helper's own
/// words, which name no volume. Refusing before the proof says the one
/// thing that resolves it.
///
/// Both halves of a trust refuse on it — the Mac that presses Trust before
/// it opens the control client, and the Mac that answers the request before
/// it clears the mark — and the decision sheet states it before either
/// press, so the sentence is written once and read the same everywhere.
struct RotorFSPeerTrustPreviousVolumeMounted: LocalizedError, Equatable,
    Sendable
{
    let volumeName: String

    /// The sheet draws the failure as a message with its recovery under
    /// it, so the refusal is written as that pair: what is in the way,
    /// then what to do about it.
    var message: String {
        "\u{201C}\(volumeName)\u{201D} is still mounted from the previous pairing."
    }

    var recovery: String { "Eject it in Finder, then pair again." }

    var errorDescription: String? { message }
    var recoverySuggestion: String? { recovery }
}

enum RotorFSLocalNetworkPermission {
    /// The name the permission's list in System Settings has for RotorFS,
    /// as seen on macOS 27.2: the background service holds the
    /// permission, and the list shows that bundle's name and not the
    /// display name the bundle declares.
    static let listedName = "RotorFSAgent"
    static let diagnosis =
        "macOS is blocking RotorFS from the local network."
    static let action =
        "Turn \(listedName) on in System Settings > Privacy & Security "
        + "> Local Network, then retry."
    static let guidance = "\(diagnosis) \(action)"

    /// What the pairing scan says of the same refusal. DNS-SD refuses a
    /// browse alike while macOS is still asking the person and after they
    /// declined, and the scan is what meets the refusal first, often with
    /// the prompt still on screen, so its words hold either way.
    static let pendingDiagnosis =
        "RotorFS is waiting for Local Network permission."
    static let pendingAction =
        "Click Allow when macOS asks, or turn \(listedName) on in System "
        + "Settings > Privacy & Security > Local Network."
    /// The setup step's sentence for either refusal, a listener's or the
    /// scan's. It holds while the prompt is up and after a refusal, and
    /// asks for no retry: RotorFS notices the permission by itself.
    static let setupDetail = "\(pendingDiagnosis) \(pendingAction)"
}
