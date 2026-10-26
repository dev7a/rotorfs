import Foundation

/// What the Agent gives a hosted peer-control launcher: the callbacks the
/// peer-control server makes into the Agent, and where it reports the
/// one condition that never ends the server on its own.
struct RotorFSHostedPeerControlContext: Sendable {
    /// Trust activation and revocation reach the supervisor directly; a
    /// process would have reached it over XPC.
    let runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle
    /// The shares a peer may attach to, from the supervisor's inventory.
    let shareAvailability: @Sendable () throws -> [
        UUID: RotorFSPeerControlShareAvailability
    ]
    /// A denied Local Network permission parks the Bonjour registration
    /// without ever failing the listener; the interface name is reported
    /// so the Agent can show the guidance while the server keeps running.
    let localNetworkPermissionRequired: @Sendable (String) -> Void
    /// The running server's answers to trust requests, and nil once it
    /// ends. The Agent's Trust and Don't Trust verbs run through these,
    /// so a person's answer takes the same per-trust operation the
    /// epoch's commit and resolve take.
    let trustRequestAnswersChanged: @Sendable (
        RotorFSPeerTrustRequestAnswers?
    ) -> Void
}

/// How a hosted peer-control server ended: nil detail for a requested
/// stop, the error text otherwise.
struct RotorFSHostedPeerControlExit: Sendable {
    let detail: String?
}

/// The peer-control server running inside the Agent. It cannot be
/// killed: a stop is proved only by observing its exit, so `waitForExit`
/// is bounded and `finish` releases the thread only after it exited.
protocol RotorFSHostedPeerControlHandle: AnyObject, Sendable {
    var hasExited: Bool { get }
    /// Asks the server to stop: it cancels its listeners and sessions and
    /// returns.
    func requestStop()
    func waitForExit(until deadline: DispatchTime) -> Bool
    /// Joins the ended server. Returns false, releasing nothing, while it
    /// still runs.
    func finish() -> Bool
}

typealias RotorFSHostedPeerControlExitHandler =
    @Sendable (RotorFSHostedPeerControlHandle, RotorFSHostedPeerControlExit)
        -> Void

protocol RotorFSHostedPeerControlLaunching: Sendable {
    /// Starts the peer-control server. `onExit` runs on the server's own
    /// thread as soon as it ends, whether or not a stop was requested.
    func launch(
        _ context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) throws -> RotorFSHostedPeerControlHandle
}
