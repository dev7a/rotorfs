import Darwin
import Foundation
import OSLog

/// Runs one saved connection's connect session on an Agent-owned thread
/// over one socket pair.
struct RotorFSLiveHostedConnectionLauncher: RotorFSHostedConnectionLaunching {
    func launch(
        _ request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) throws -> RotorFSHostedConnectionHandle {
        try RotorFSHostedConnectionRuntime.launch(request, onExit: onExit)
    }
}

/// The connect session hosted on one pthread. The thread retains the
/// runtime until the session returns, so the object outlives every caller
/// that drops it while the session still runs.
final class RotorFSHostedConnectionRuntime: RotorFSHostedConnectionHandle,
    @unchecked Sendable
{
    let channelHandle: FileHandle
    private let sessionDescriptor: Int32
    private let request: RotorFSHostedConnectionRequest
    // Consumed by the one exit report so the runtime does not keep the
    // supervisor's owner object alive after it stopped.
    private var onExit: RotorFSHostedConnectionExitHandler?
    private let condition = NSCondition()
    private var thread: pthread_t?
    private var stopRequested = false
    /// The stop request as the Rust engine that makes a link polls it.
    private let linkStop = TLEngineStopFlag()
    private var handoverRequested = false
    private var devices: [String] = []
    private var exited = false
    private var finished = false

    private init(
        channelHandle: FileHandle, sessionDescriptor: Int32,
        request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) {
        self.channelHandle = channelHandle
        self.sessionDescriptor = sessionDescriptor
        self.request = request
        self.onExit = onExit
    }

    static func launch(
        _ request: RotorFSHostedConnectionRequest,
        onExit: @escaping RotorFSHostedConnectionExitHandler
    ) throws -> RotorFSHostedConnectionRuntime {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw RotorFSHostedRuntimeError.system("socketpair", errno)
        }
        var noSignal: Int32 = 1
        for descriptor in pair {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                socklen_t(MemoryLayout<Int32>.size))
        }
        let runtime = RotorFSHostedConnectionRuntime(
            channelHandle: FileHandle(
                fileDescriptor: pair[0], closeOnDealloc: false),
            sessionDescriptor: pair[1], request: request,
            onExit: onExit)
        let context = Unmanaged.passRetained(runtime).toOpaque()
        var thread: pthread_t?
        let created = pthread_create(&thread, nil, { context in
            let runtime = Unmanaged<RotorFSHostedConnectionRuntime>
                .fromOpaque(context).takeRetainedValue()
            runtime.serve()
            return nil
        }, context)
        guard created == 0 else {
            Unmanaged<RotorFSHostedConnectionRuntime>.fromOpaque(context)
                .release()
            close(pair[0])
            close(pair[1])
            throw RotorFSHostedRuntimeError.system("pthread_create", created)
        }
        return runtime
    }

    private func serve() {
        condition.lock()
        thread = pthread_self()
        condition.unlock()
        pthread_setname_np("RotorFS hosted connection")
        let connectionID = request.connectionID.uuidString.lowercased()
        let result = RotorFSConnectionSession.runHosted(
            connectionID: request.connectionID,
            resumingSessionDirectory: request.resumingSessionDirectory,
            resumingShardingPolicy: request.resumingShardingPolicy,
            channelDescriptor: sessionDescriptor,
            stopRequested: { self.isStopRequested },
            takeHandoverRequest: { self.takeHandoverRequest() },
            noteLinkDevices: { devices in
                self.condition.lock()
                self.devices = devices
                self.condition.unlock()
            },
            routeProbe: .hosted(stopRequested: { self.isStopRequested }),
            links: .hosted(stop: linkStop),
            // The session's diagnostics can name a mount point.
            diagnostic: { message in
                RotorFSLog.connection.notice(
                    "connection \(connectionID, privacy: .public): \(message, privacy: .private)")
            },
            discoveryDiagnostic: { failure in
                let code = failure.errorCode.map(String.init) ?? "unknown"
                // Local interface names and DNS-SD codes explain which
                // discovery failed without exposing peer names or paths.
                RotorFSLog.connection.error(
                    "connection \(connectionID, privacy: .public): direct_discovery_failed interface=\(failure.interfaceName, privacy: .public) code=\(code, privacy: .public) detail=\(failure.detail, privacy: .private)")
            })
        // The session's end of the channel closes with the session, as the
        // process's did when it exited.
        close(sessionDescriptor)
        condition.lock()
        exited = true
        let exitHandler = onExit
        onExit = nil
        condition.broadcast()
        condition.unlock()
        exitHandler?(
            self,
            RotorFSHostedConnectionExit(
                status: result.status, detail: result.detail))
    }

    private var isStopRequested: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopRequested
    }

    var hasExited: Bool {
        condition.lock()
        defer { condition.unlock() }
        return exited
    }

    func requestStop() {
        condition.lock()
        stopRequested = true
        condition.unlock()
        linkStop.request()
    }

    func requestHandover() {
        condition.lock()
        handoverRequested = true
        condition.unlock()
    }

    var linkDevices: [String] {
        condition.lock()
        defer { condition.unlock() }
        return devices
    }

    /// Whether a handover was asked for since the session last looked:
    /// each request is taken once.
    private func takeHandoverRequest() -> Bool {
        condition.lock()
        defer {
            handoverRequested = false
            condition.unlock()
        }
        return handoverRequested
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
        try? channelHandle.close()
        return true
    }
}
