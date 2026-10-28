import Darwin
import Foundation
import OSLog

/// What the Agent asks a hosted share launcher to start.
struct RotorFSHostedShareRequest: Sendable {
    let shareID: UUID
    let launchGeneration: Int
    let telemetryPath: String
}

/// One share server running inside the Agent. The Agent reads JSON event
/// lines from `eventHandle` and writes 188-byte control requests to
/// `controlHandle`. A hosted server cannot be killed: a stop is proved only
/// by observing its exit, so `waitForExit` is bounded and `finish` releases
/// the server only after it exited.
protocol RotorFSHostedShareHandle: AnyObject, Sendable {
    var eventHandle: FileHandle { get }
    var controlHandle: FileHandle { get }
    var hasExited: Bool { get }
    func requestStop()
    func waitForExit(until deadline: DispatchTime) -> Bool
    /// Joins the exited server and releases its runtime lease, channels,
    /// and host. Returns false, releasing nothing, while it still runs.
    func finish() -> Bool
}

typealias RotorFSHostedShareExitHandler =
    @Sendable (RotorFSHostedShareHandle, Int32) -> Void

protocol RotorFSHostedShareLaunching: Sendable {
    /// Starts one share server. `onExit` runs on the server's own thread
    /// as soon as it exits, whether or not a stop was requested.
    func launch(
        _ request: RotorFSHostedShareRequest,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) throws -> RotorFSHostedShareHandle
}

enum RotorFSHostedRuntimeError: LocalizedError {
    case system(String, Int32)
    /// The hosted share server or helper, named by `component`, refused
    /// what it was given.
    case invalidArguments(component: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .system(let operation, let code):
            return "\(operation) failed: \(String(cString: strerror(code)))"
        case .invalidArguments(let component, let detail):
            return "The hosted \(component) rejected its arguments: \(detail)"
        }
    }
}

/// The private directory that holds one hosted share's telemetry page.
final class RotorFSHostedSharePrivateDirectory {
    let path: String

    var telemetryPath: String { path + "/telemetry" }

    init() throws {
        var template = Array(
            (NSTemporaryDirectory() + "rfs-share.XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else {
            throw RotorFSHostedRuntimeError.system("mkdtemp", errno)
        }
        path = String(cString: template)
        guard chmod(path, 0o700) == 0 else {
            let code = errno
            rmdir(path)
            throw RotorFSHostedRuntimeError.system("chmod", code)
        }
    }

    func remove() {
        unlink(telemetryPath)
        rmdir(path)
    }
}

/// Runs the share from the durable configuration, under its runtime lease
/// and for its authorized peers, and serves it on an Agent-owned thread.
struct RotorFSLiveHostedShareLauncher: RotorFSHostedShareLaunching {
    func launch(
        _ request: RotorFSHostedShareRequest,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) throws -> RotorFSHostedShareHandle {
        let store = TLProductStore()
        let lease = try store.acquireShareRuntimeLease(id: request.shareID)
        guard let share = try store.load().shares.first(where: {
            $0.id == request.shareID
        }) else {
            throw TLProductError.notFound(
                request.shareID.uuidString.lowercased())
        }
        _ = try TLIdentityStore().loadIdentity()
        // A share the App created carries the Agent's own bookmark: access
        // to the folder starts here and is held until the server exits.
        // A share created by path serves its path as is.
        var served = share
        var access: RotorFSShareFolderGrant.Access?
        if let bookmark = share.agentBookmark {
            let grant = try RotorFSShareFolderGrant.beginAccess(bookmark)
            access = grant.access
            served.path = grant.access.url.path
            // A stale bookmark, or a folder that moved, is saved back
            // best-effort so readiness and listings follow the folder.
            if grant.refreshed != nil || served.path != share.path {
                _ = try? store.setShareAgentBookmark(
                    id: share.id, bookmark: grant.refreshed ?? bookmark,
                    path: served.path != share.path ? served.path : nil)
            }
        }
        do {
            let trustedPeers = try store.authorizedPeers(for: share.id)
            let configuration = try TLProductCommands.serverConfiguration(
                for: served, trustedPeers: trustedPeers,
                telemetryPath: request.telemetryPath)
            return try RotorFSHostedShareRuntime.launch(
                configuration: configuration, lease: lease,
                access: access, onExit: onExit)
        } catch {
            access?.end()
            throw error
        }
    }
}

/// The share server host (RotorFSShareServerHost) on one pthread. The thread
/// retains the runtime until the server returns, so the object outlives
/// every caller that drops it while the server still runs.
final class RotorFSHostedShareRuntime: RotorFSHostedShareHandle,
    @unchecked Sendable
{
    let eventHandle: FileHandle
    let controlHandle: FileHandle
    private let host: RotorFSShareServerHost
    /// The server's ends of the control and event channels, which the
    /// runtime holds open until `finish`.
    let serverControl: Int32
    let serverEvents: Int32
    private let lease: TLRuntimeLease
    /// The Agent's security-scoped access to the folder, ended with the
    /// lease after the server exited.
    private let access: RotorFSShareFolderGrant.Access?
    // Consumed by the one exit report so the runtime does not keep the
    // supervisor's owner object alive after it stopped.
    private var onExit: RotorFSHostedShareExitHandler?
    private let condition = NSCondition()
    private var thread: pthread_t?
    private var exited = false
    private var exitStatus: Int32 = 0
    private var finished = false

    private init(
        eventHandle: FileHandle, controlHandle: FileHandle,
        host: RotorFSShareServerHost, serverControl: Int32,
        serverEvents: Int32, lease: TLRuntimeLease,
        access: RotorFSShareFolderGrant.Access?,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) {
        self.eventHandle = eventHandle
        self.controlHandle = controlHandle
        self.host = host
        self.serverControl = serverControl
        self.serverEvents = serverEvents
        self.lease = lease
        self.access = access
        self.onExit = onExit
    }

    static func launch(
        configuration: RotorFSShareServerConfiguration, lease: TLRuntimeLease,
        access: RotorFSShareFolderGrant.Access? = nil,
        onExit: @escaping RotorFSHostedShareExitHandler
    ) throws -> RotorFSHostedShareRuntime {
        let host: RotorFSShareServerHost
        do {
            host = try RotorFSShareServerHost(configuration: configuration)
        } catch {
            throw RotorFSHostedRuntimeError.invalidArguments(
                component: "share server", detail: String(describing: error))
        }
        var control = [Int32](repeating: -1, count: 2)
        var events = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &control) == 0 else {
            throw RotorFSHostedRuntimeError.system("socketpair", errno)
        }
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &events) == 0 else {
            let code = errno
            control.forEach { close($0) }
            throw RotorFSHostedRuntimeError.system("socketpair", code)
        }
        // No end raises SIGPIPE: the server writes its event lines on its
        // end of the event pair and the Agent its control records on its
        // end of the control pair, and a write whose reader has gone fails
        // with EPIPE instead of ending the Agent.
        var noSignal: Int32 = 1
        for descriptor in control + events {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                socklen_t(MemoryLayout<Int32>.size))
        }
        let runtime = RotorFSHostedShareRuntime(
            eventHandle: FileHandle(
                fileDescriptor: events[0], closeOnDealloc: false),
            controlHandle: FileHandle(
                fileDescriptor: control[0], closeOnDealloc: false),
            host: host, serverControl: control[1], serverEvents: events[1],
            lease: lease, access: access, onExit: onExit)
        let context = Unmanaged.passRetained(runtime).toOpaque()
        var thread: pthread_t?
        let created = pthread_create(&thread, nil, { context in
            let runtime = Unmanaged<RotorFSHostedShareRuntime>
                .fromOpaque(context).takeRetainedValue()
            runtime.serve()
            return nil
        }, context)
        guard created == 0 else {
            Unmanaged<RotorFSHostedShareRuntime>.fromOpaque(context).release()
            runtime.releaseUnstarted()
            throw RotorFSHostedRuntimeError.system("pthread_create", created)
        }
        return runtime
    }

    private func serve() {
        condition.lock()
        thread = pthread_self()
        condition.unlock()
        pthread_setname_np("RotorFS hosted share")
        let status: Int32
        do {
            try host.run(control: serverControl, events: serverEvents)
            status = 0
        } catch {
            RotorFSLog.share.error(
                "A hosted share server stopped: \(String(describing: error), privacy: .private)")
            status = 1
        }
        condition.lock()
        exited = true
        exitStatus = status
        let exitHandler = onExit
        onExit = nil
        condition.broadcast()
        condition.unlock()
        exitHandler?(self, status)
    }

    private func releaseUnstarted() {
        close(serverControl)
        close(serverEvents)
        try? eventHandle.close()
        try? controlHandle.close()
        lease.release()
        access?.end()
    }

    var hasExited: Bool {
        condition.lock()
        defer { condition.unlock() }
        return exited
    }

    func requestStop() {
        host.requestStop()
    }

    func waitForExit(until deadline: DispatchTime) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while !exited {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { break }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        return exited
    }

    func finish() -> Bool {
        condition.lock()
        guard exited else {
            condition.unlock()
            return false
        }
        guard !finished else {
            condition.unlock()
            return true
        }
        finished = true
        let thread = thread
        condition.unlock()
        if let thread {
            pthread_join(thread, nil)
        }
        close(serverControl)
        close(serverEvents)
        try? eventHandle.close()
        try? controlHandle.close()
        lease.release()
        access?.end()
        return true
    }
}
