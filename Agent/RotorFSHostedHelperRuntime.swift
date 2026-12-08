import Darwin
import Foundation
import Synchronization

/// The RDMA helper's bounded modes, the authenticated route probe and the
/// physical peer proof client and server, hosted on Agent threads through
/// the Swift helper host (`RotorFSHelperHost`). Each run owns one socket
/// pair: the host writes its JSON records to one end, the Agent reads the
/// other until the run closes its end.
enum RotorFSHostedHelper {
    /// The largest record stream a hosted mode may write.
    static let maximumOutputBytes = 16_384

    struct Outcome {
        /// 0 when the mode completed, 1 when it failed.
        let status: Int32
        let output: Data
        /// Why the mode failed, as `RotorFSHelperFailure` describes it;
        /// empty when it completed.
        let failure: String
        /// The errno the mode failed with; 0 when it completed.
        let failureCode: Int32
        let stopped: Bool
        let timedOut: Bool
    }

    /// Runs one mode to completion on a thread of its own, reading its
    /// records on the calling thread. A stop request or the deadline asks
    /// the mode to stop and waits for it to return; the output is what it
    /// had written by then. The wait is bounded by the mode's own
    /// timeouts: every blocking step polls the stop flag or has a deadline
    /// of at most `TLControlPhaseTimeoutSeconds` (10 s), so a stop lands
    /// within that window.
    static func run(
        _ command: RotorFSHelperCommand, timeout: TimeInterval,
        stopRequested: () -> Bool
    ) throws -> Outcome {
        let runner = try RotorFSHostedHelperRunner(command: command)
        let exit = RotorFSHostedHelperExit()
        try runner.start { status, failure in
            exit.report(status: status, failure: failure)
        }
        let descriptor = runner.output.fileDescriptor
        let deadline = DispatchTime.now() + timeout
        var output = Data()
        var stopped = false
        var timedOut = false
        var ended = false
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while !ended {
            if !stopped && !timedOut {
                if stopRequested() {
                    stopped = true
                    runner.cancel()
                } else if DispatchTime.now() >= deadline {
                    timedOut = true
                    runner.cancel()
                }
            }
            var poll = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&poll, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                runner.cancel()
                break
            }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count > 0 {
                output.append(contentsOf: buffer[0..<count])
                if output.count > maximumOutputBytes {
                    runner.cancel()
                    break
                }
            } else if count == 0 || errno != EINTR {
                ended = true
            }
        }
        // A run that stopped reading closes its end first, so a mode that
        // still writes gets EPIPE instead of blocking on a full socket.
        if !ended { try? runner.output.close() }
        let (status, failure) = exit.wait()
        return Outcome(
            status: status, output: output, failure: failure,
            failureCode: runner.failureCode,
            stopped: stopped, timedOut: timedOut)
    }
}

/// Collects the one exit report of a hosted helper for a synchronous caller.
private final class RotorFSHostedHelperExit: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: (Int32, String)?

    func report(status: Int32, failure: String) {
        condition.lock()
        result = (status, failure)
        condition.broadcast()
        condition.unlock()
    }

    func wait() -> (Int32, String) {
        condition.lock()
        defer { condition.unlock() }
        while result == nil { condition.wait() }
        return result!
    }
}

/// One hosted helper mode: its records arrive on `output`, its exit is
/// reported once, and cancellation is the host's stop request.
final class RotorFSHostedHelperRunner: @unchecked Sendable {
    let output: FileHandle
    private let host: RotorFSHelperHost
    private let events: RotorFSHostedHelperEvents
    private let lock = NSLock()
    private var started = false
    private let exitCode = RotorFSHostedHelperExitCode()

    /// The errno the mode failed with, once its exit was reported: 0 for a
    /// mode that completed, and until then.
    var failureCode: Int32 {
        exitCode.value.load(ordering: .sequentiallyConsistent)
    }

    /// A runner for a command the helper can run; an invalid one is refused
    /// before any descriptor or thread exists.
    init(command: RotorFSHelperCommand) throws {
        do {
            host = try RotorFSHelperHost(command: command)
        } catch {
            throw RotorFSHostedRuntimeError.invalidArguments(
                component: "helper", detail: "\(error)")
        }
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw RotorFSHostedRuntimeError.system("socketpair", errno)
        }
        for descriptor in pair {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        var noSignal: Int32 = 1
        _ = setsockopt(
            pair[1], SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
            socklen_t(MemoryLayout<Int32>.size))
        events = RotorFSHostedHelperEvents(pair[1])
        output = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
    }

    func start(
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws {
        lock.lock()
        guard !started else {
            lock.unlock()
            throw RotorFSHostedRuntimeError.invalidArguments(
                component: "helper", detail: "it was started twice")
        }
        started = true
        lock.unlock()
        // The thread keeps the host and its writing end alive until the
        // mode returns, however early every other owner lets the runner go.
        let context = Unmanaged.passRetained(
            RotorFSHostedHelperThreadContext(
                host: host, events: events, exitCode: exitCode,
                onExit: onExit)
        ).toOpaque()
        var thread: pthread_t?
        let created = pthread_create(&thread, nil, { context in
            let thread = Unmanaged<RotorFSHostedHelperThreadContext>
                .fromOpaque(context).takeRetainedValue()
            pthread_setname_np("RotorFS hosted helper")
            let failure = thread.events.withDescriptor {
                thread.host.run(events: $0)
            }
            // The reader sees end of stream once the writing end closes.
            thread.events.close()
            // Before the exit is reported: whoever hears of the exit may
            // read the code at once.
            thread.exitCode.value.store(
                failure.map { $0.code == 0 ? EIO : $0.code } ?? 0,
                ordering: .sequentiallyConsistent)
            thread.onExit(failure == nil ? 0 : 1, failure?.description ?? "")
            return nil
        }, context)
        guard created == 0 else {
            Unmanaged<RotorFSHostedHelperThreadContext>
                .fromOpaque(context).release()
            lock.lock()
            started = false
            lock.unlock()
            throw RotorFSHostedRuntimeError.system("pthread_create", created)
        }
        pthread_detach(thread!)
    }

    func cancel() {
        host.requestStop()
    }
}

/// The writing end of one run's record stream: the run closes it when the
/// mode returns, and its last owner closes it if the mode never ran.
private final class RotorFSHostedHelperEvents: Sendable {
    private let descriptor: Mutex<Int32>

    init(_ descriptor: Int32) {
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        close()
    }

    /// Runs `body` on the open writing end. Only the run's thread closes
    /// it before its last owner, after `body` returns.
    func withDescriptor<Result>(_ body: (Int32) -> Result) -> Result {
        body(descriptor.withLock { $0 })
    }

    func close() {
        descriptor.withLock { descriptor in
            if descriptor >= 0 {
                Darwin.close(descriptor)
                descriptor = -1
            }
        }
    }
}

/// The errno a hosted mode failed with, which its thread writes and its
/// runner reads.
private final class RotorFSHostedHelperExitCode: Sendable {
    let value = Atomic<Int32>(0)
}

private final class RotorFSHostedHelperThreadContext: @unchecked Sendable {
    let host: RotorFSHelperHost
    let events: RotorFSHostedHelperEvents
    let exitCode: RotorFSHostedHelperExitCode
    let onExit: @Sendable (Int32, String) -> Void

    init(
        host: RotorFSHelperHost, events: RotorFSHostedHelperEvents,
        exitCode: RotorFSHostedHelperExitCode,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) {
        self.host = host
        self.events = events
        self.exitCode = exitCode
        self.onExit = onExit
    }
}

extension TLShareRouteProbeRunner {
    /// The authenticated RDMA route probe on an Agent thread.
    static func hosted(
        stopRequested: @escaping @Sendable () -> Bool
    ) -> TLShareRouteProbeRunner {
        TLShareRouteProbeRunner { command, shouldStop in
            let outcome: RotorFSHostedHelper.Outcome
            do {
                outcome = try RotorFSHostedHelper.run(
                    .routeProbe(command),
                    timeout: TLShareRouteProbeRunner.timeoutSeconds,
                    stopRequested: { shouldStop() || stopRequested() })
            } catch {
                throw TLProductError.system(
                    "The authenticated RDMA route probe could not start: " +
                        error.localizedDescription)
            }
            // The probe's own queue pair is the first this session asks
            // the port for. A port that refuses it has given its queue
            // pairs to other apps, and librdma says so with ENOMEM.
            if outcome.failureCode == ENOMEM, !outcome.stopped,
               !outcome.timedOut {
                throw RotorFSQueuePairsUnavailable(step: .probe)
            }
            guard outcome.status == 0, !outcome.stopped, !outcome.timedOut
            else {
                throw TLProductError.system(
                    outcome.failure.isEmpty
                        ? "The authenticated RDMA route probe failed or timed out."
                        : "The authenticated RDMA route probe failed: " +
                            outcome.failure)
            }
            return outcome.output
        }
    }
}
