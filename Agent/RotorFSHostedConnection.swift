import Foundation

/// What the Agent asks a hosted connection launcher to start.
struct RotorFSHostedConnectionRequest: Sendable {
    /// How the session begins. A connect mounts the volume; a resume
    /// finds the volume the interrupted session left mounted, binds the
    /// credential broker's kept session directory again, and hands the
    /// module a credential for the route it selects now. A resume never
    /// mounts, so one press can never become a second volume.
    enum Mode: Equatable, Sendable {
        case connect
        /// The session directory the interrupted connection kept: the
        /// broker's socket path inside it is the one baked into the
        /// module's mount URL.
        case resume(sessionDirectory: String, shardingPolicy: RotorFSConnectionShardingPolicy)
    }

    let connectionID: UUID
    let mode: Mode

    init(connectionID: UUID, mode: Mode = .connect) {
        self.connectionID = connectionID
        self.mode = mode
    }

    var resumingShardingPolicy: RotorFSConnectionShardingPolicy? {
        guard case .resume(_, let policy) = mode else { return nil }
        return policy
    }

    /// The kept session directory a resume binds, or nil for a connect.
    var resumingSessionDirectory: String? {
        guard case .resume(let directory, _) = mode else { return nil }
        return directory
    }
}

/// How a hosted connection session ended: the status it ended with, and
/// its error text.
struct RotorFSHostedConnectionExit: Sendable {
    let status: Int32
    let detail: String?
}

/// One saved connection's session running inside the Agent. The Agent
/// reads connection events and Stop results from `channelHandle` and writes
/// Stop commands and the telemetry acknowledgement to it. A hosted
/// session cannot be killed: a stop is proved only by observing its exit,
/// so `waitForExit` is bounded and `finish` releases the session only after
/// it exited.
protocol RotorFSHostedConnectionHandle: AnyObject, Sendable {
    var channelHandle: FileHandle { get }
    var hasExited: Bool { get }
    /// Asks the session to stop: it ends its data path, reports the
    /// administrative stop and where its volume stands, and ends.
    func requestStop()
    /// Asks the running session to hand its volume over for a resume over
    /// a faster route: it reports an interruption whose cause is the
    /// handover once the volume drained, or `connection_handover_refused`
    /// and keeps running.
    func requestHandover()
    /// The RDMA devices the session's lanes run over, once it has chosen
    /// them; none before, and none for a session over the network.
    var linkDevices: [String] { get }
    func waitForExit(until deadline: DispatchTime) -> Bool
    /// Joins the ended session and releases its channel. Returns false,
    /// releasing nothing, while it still runs.
    func finish() -> Bool
}

typealias RotorFSHostedConnectionExitHandler =
    @Sendable (RotorFSHostedConnectionHandle, RotorFSHostedConnectionExit)
        -> Void

protocol RotorFSHostedConnectionLaunching: Sendable {
    /// Starts one connection session. `onExit` runs on the session's own
    /// thread as soon as it ends, whether or not a stop was requested.
    func launch(
        _ request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) throws -> RotorFSHostedConnectionHandle
}
