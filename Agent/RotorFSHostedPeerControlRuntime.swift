import Darwin
import Foundation
import OSLog

/// Runs the peer-control server on an Agent-owned thread.
struct RotorFSLiveHostedPeerControlLauncher: RotorFSHostedPeerControlLaunching {
    func launch(
        _ context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) throws -> RotorFSHostedPeerControlHandle {
        try RotorFSHostedPeerControlRuntime.launch(context, onExit: onExit)
    }
}

/// The peer-control server hosted on one pthread. The thread retains the
/// runtime until the server returns, so the object outlives every caller
/// that drops it while the server still runs.
final class RotorFSHostedPeerControlRuntime: RotorFSHostedPeerControlHandle,
    @unchecked Sendable
{
    private let context: RotorFSHostedPeerControlContext
    // Consumed by the one exit report so the runtime does not keep the
    // supervisor alive after it stopped.
    private var onExit: RotorFSHostedPeerControlExitHandler?
    private let condition = NSCondition()
    private var thread: pthread_t?
    private var stopRequested = false
    private var exited = false
    private var finished = false

    private init(
        context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) {
        self.context = context
        self.onExit = onExit
    }

    static func launch(
        _ context: RotorFSHostedPeerControlContext,
        onExit: @escaping RotorFSHostedPeerControlExitHandler
    ) throws -> RotorFSHostedPeerControlRuntime {
        let runtime = RotorFSHostedPeerControlRuntime(
            context: context, onExit: onExit)
        let opaque = Unmanaged.passRetained(runtime).toOpaque()
        var thread: pthread_t?
        let created = pthread_create(&thread, nil, { opaque in
            let runtime = Unmanaged<RotorFSHostedPeerControlRuntime>
                .fromOpaque(opaque).takeRetainedValue()
            runtime.serve()
            return nil
        }, opaque)
        guard created == 0 else {
            Unmanaged<RotorFSHostedPeerControlRuntime>.fromOpaque(opaque)
                .release()
            throw RotorFSHostedRuntimeError.system("pthread_create", created)
        }
        return runtime
    }

    private func serve() {
        condition.lock()
        thread = pthread_self()
        condition.unlock()
        pthread_setname_np("RotorFS hosted peer-control")
        var detail: String?
        _ = Self.localNetworkAccessAsked
        do {
            let identity = try TLIdentityStore().loadIdentity()
            let sink = RotorFSPeerControlServerSink(
                // The server's diagnostics embed trust identifiers.
                diagnostic: { message in
                    RotorFSLog.peerControl.error(
                        "peer control: \(message, privacy: .private)")
                },
                localNetworkPermissionRequired:
                    context.localNetworkPermissionRequired,
                localNetworkPermissionRestored:
                    context.localNetworkPermissionRestored)
            try RotorFSPeerControlServerEntry.serve(
                store: TLProductStore(), identity: identity.secIdentity,
                peerIdentity: identity.peerIdentity,
                localName: TLProductStore.localPeerName(),
                shareAvailability: context.shareAvailability,
                runtimeLifecycle: context.runtimeLifecycle,
                stopRequested: { self.isStopRequested },
                sink: sink,
                proofSystem: RotorFSPeerProofHostedSystem.live(
                    stopRequested: { self.isStopRequested }),
                serviceReady: context.trustRequestAnswersChanged)
        } catch {
            detail = error.localizedDescription
        }
        report(detail: detail)
    }

    /// The browse that has macOS ask for Local Network access during setup,
    /// once for the Agent's life rather than on every start of the server,
    /// and off its thread so the server never waits for it.
    private static let localNetworkAccessAsked: Void =
        DispatchQueue.global(qos: .utility).async {
            RotorFSPeerDNSServiceBrowser.askForLocalNetworkAccess()
        }

    private func report(detail: String?) {
        condition.lock()
        exited = true
        let exitHandler = onExit
        onExit = nil
        condition.broadcast()
        condition.unlock()
        exitHandler?(self, RotorFSHostedPeerControlExit(detail: detail))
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
            if pthread_equal(thread, pthread_self()) == 0 {
                pthread_join(thread, nil)
            } else {
                pthread_detach(thread)
            }
        }
        return true
    }
}
