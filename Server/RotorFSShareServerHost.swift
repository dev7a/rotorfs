import CoreServices
import Darwin
import Foundation
import OSLog
import RotorFSCore
import Synchronization

/// Why a share server stopped serving: the step that failed and its errno,
/// with the TLS layer's own text when it gave one.
struct RotorFSShareServerError: Error, CustomStringConvertible {
    let step: String
    let code: Int32
    var detail = ""

    var description: String {
        detail.isEmpty ? "\(step): \(String(cString: strerror(code)))" : detail
    }
}

/// One share server: the authenticated TLS listener and its accept loop in
/// front of the Rust server owner (Core/RotorFSCore.h), which
/// serves everything an accepted channel carries, reads the 188-byte control
/// records on the control descriptor and writes the JSON event lines on the
/// event descriptor. The Agent runs one on a thread of its own for each
/// share it hosts.
final class RotorFSShareServerHost: Sendable {
    /// A stop request is seen within this long.
    private static let acceptPollMilliseconds: Int32 = 250

    let configuration: RotorFSShareServerConfiguration
    private let stopped = Atomic<Bool>(false)

    /// A host for a configuration the server can serve.
    init(configuration: RotorFSShareServerConfiguration) throws {
        try configuration.validate()
        guard configuration.peers.count <= Int(TLShareMaximumAuthorizedPeers) else {
            throw RotorFSShareServerConfiguration.Failure.invalid(
                "too many authorized peers")
        }
        self.configuration = configuration
    }

    /// Asks `run` to stop. Safe from any thread, and idempotent.
    func requestStop() {
        stopped.store(true, ordering: .sequentiallyConsistent)
    }

    var stopRequested: Bool {
        stopped.load(ordering: .sequentiallyConsistent)
    }

    /// Opens the share's folder, listens, and hands each authenticated
    /// channel to the Rust server until a stop request or a listener
    /// failure; then it stops every session and joins every server thread.
    /// The server duplicates `control` and `events`, so the caller keeps its
    /// own. The calling thread serves at the user-initiated class, the class
    /// every server thread starts with.
    func run(control: Int32, events: Int32) throws {
        let qos = pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
        guard qos == 0 else {
            throw RotorFSShareServerError(step: "pthread_set_qos_class_self_np", code: qos)
        }
        let (listener, server) = try start(control: control, events: events)
        var failure: RotorFSShareServerError?
        while !stopRequested {
            let maintained = server.maintain()
            guard maintained == 0 else {
                failure = RotorFSShareServerError(step: "RotorFSServerMaintain", code: maintained)
                break
            }
            let channel: RotorFSTLSChannel
            do throws(RotorFSTLSError) {
                channel = try listener.accept(timeoutMilliseconds: Self.acceptPollMilliseconds)
            } catch {
                let code = error.code
                if code == ETIMEDOUT || code == EINTR || code == EAGAIN { continue }
                if !error.message.isEmpty { fputs(error.message + "\n", stderr) }
                // A refused admission leaves the listener serving.
                if stopRequested || code == EACCES || code == EPROTO || code == ECONNRESET {
                    continue
                }
                failure = RotorFSShareServerError(
                    step: "the listener failed", code: code, detail: error.message)
                break
            }
            // The server takes this retain only when it accepts the channel.
            let handle = RotorFSTLSChannels.retainedHandle(channel)
            if server.accept(handle) != 0 {
                channel.cancel()
                Unmanaged<RotorFSTLSChannel>.fromOpaque(handle).release()
            }
        }
        requestStop()
        listener.cancel()
        let destroyed = server.destroy()
        guard destroyed == 0 else {
            throw RotorFSShareServerError(step: "RotorFSServerDestroy", code: destroyed)
        }
        if let failure { throw failure }
    }

    /// The listener, presenting this Mac's identity and bound before the
    /// server writes share_ready, and the server over the share's folder,
    /// which it holds open from here on.
    private func start(
        control: Int32, events: Int32
    ) throws -> (RotorFSTLSListener, RotorFSRustShareServer) {
        let root = open(
            configuration.root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else {
            throw RotorFSShareServerError(
                step: "the share's folder could not be opened", code: errno)
        }
        defer { close(root) }
        var space = statfs()
        guard fstatfs(root, &space) == 0 else {
            throw RotorFSShareServerError(
                step: "the share's folder could not be read", code: errno)
        }
        let listener: RotorFSTLSListener
        do throws(RotorFSTLSError) {
            listener = try RotorFSTLSListener(
                address: configuration.bindAddress, port: configuration.port,
                identity: RotorFSTLSChannels.localIdentity().identity)
        } catch {
            throw RotorFSShareServerError(
                step: "the listener could not start", code: error.code,
                detail: error.message)
        }
        do {
            return (listener, try RotorFSRustShareServer(
                configuration: configuration, root: root, control: control,
                events: events))
        } catch {
            listener.cancel()
            throw error
        }
    }
}

/// The Rust server one host runs, the context of the callbacks it makes
/// from its own threads until RotorFSServerDestroy succeeds, and the
/// folder's watch that feeds its change journal while clients poll it.
final class RotorFSRustShareServer {
    private let server: OpaquePointer
    private let context: Unmanaged<RotorFSShareServerCallbacks>
    private let watch: RotorFSShareWatch

    /// Starts the Rust server for `configuration` over `root`, the folder
    /// opened O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC: its control loop
    /// reads `control` and share_ready is on `events` when this returns; the
    /// folder's watch starts once a client polls. Rust duplicates all three
    /// descriptors, and the watch holds a duplicate of `root` of its own.
    init(
        configuration: RotorFSShareServerConfiguration, root: Int32,
        control: Int32, events: Int32
    ) throws {
        let watched = fcntl(root, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
        guard watched >= 0 else {
            throw RotorFSShareServerError(
                step: "the share's folder could not be watched", code: errno)
        }
        let context = Unmanaged.passRetained(RotorFSShareServerCallbacks())
        let peers = configuration.peers.map(Self.record)
        let channel = RotorFSTLSChannels.io
        var error: Int32 = 0
        let server = configuration.name.withCString { name in
            configuration.bindAddress.withCString { address in
                Self.withOptionalCString(configuration.telemetryPath) { telemetry in
                    peers.withUnsafeBufferPointer { peers in
                        withUnsafePointer(to: channel) { channel in
                            var config = RotorFSServerHostConfig()
                            config.root = root
                            withUnsafeBytes(of: configuration.shareID.uuid) { share in
                                withUnsafeMutableBytes(of: &config.share) {
                                    $0.copyMemory(from: share)
                                }
                            }
                            config.name = name
                            config.readOnly = configuration.readOnly
                            config.address = address
                            config.port = configuration.port
                            config.peers = peers.baseAddress
                            config.peerCount = peers.count
                            config.telemetry = telemetry
                            config.events = events
                            config.control = control
                            config.channel = channel
                            config.context = context.toOpaque()
                            config.log = rotorFSShareServerLog
                            config.fastReads = rotorFSShareServerFastReads
                            return RotorFSServerCreate(&config, &error)
                        }
                    }
                }
            }
        }
        guard let server else {
            close(watched)
            context.release()
            throw RotorFSShareServerError(step: "RotorFSServerCreate", code: error)
        }
        self.server = server
        self.context = context
        watch = RotorFSShareWatch(server: server, root: watched)
    }

    /// Hands one authenticated channel, the table's retained pointer
    /// (`RotorFSTLSChannels.retainedHandle`), to the server: 0 when the
    /// server took the caller's retain, otherwise an errno and the channel
    /// stays with the caller.
    func accept(_ channel: UnsafeMutableRawPointer) -> Int32 {
        RotorFSServerAccept(server, channel)
    }

    /// Starts, restarts or stops the folder's watch as the journal's polls
    /// want it, then joins finished workers and expires idle sessions: 0 or
    /// an errno.
    func maintain() -> Int32 {
        watch.maintain()
        return RotorFSServerMaintain(server)
    }

    /// Stops the folder's watch for good, so the journal refuses polls even
    /// if what follows fails, then the control loop and every session, and
    /// joins every server thread: 0, or the errno of a join that failed, in
    /// which case Rust keeps the server, and its threads keep the callbacks'
    /// context, for another try.
    func destroy() -> Int32 {
        watch.stop()
        let destroyed = RotorFSServerDestroy(server)
        if destroyed == 0 { context.release() }
        return destroyed
    }

#if ROTORFS_SERVICE_TESTING
    /// Test seams: the streams the folder's watch started, and whether the
    /// watch is due to start a new stream at its next maintain() pass
    /// because the folder moved, as its running stream reported or as its
    /// start found.
    var watchStreamsStarted: Int { watch.streamsStarted }
    var watchMoveReported: Bool { watch.moveReported }
#endif

    /// A server released without destroy() still stops its folder's
    /// watch, whose stream reaches the watch unretained; the Rust server
    /// and its threads keep running.
    deinit {
        watch.stop()
    }

    private static func record(
        _ peer: RotorFSShareServerConfiguration.Peer
    ) -> RotorFSServerPeer {
        var record = RotorFSServerPeer()
        withUnsafeBytes(of: peer.trustID.uuid) { trust in
            withUnsafeMutableBytes(of: &record.trust) { $0.copyMemory(from: trust) }
        }
        withUnsafeMutableBytes(of: &record.fingerprint) {
            $0.copyBytes(from: peer.fingerprint.utf8)
        }
        withUnsafeMutableBytes(of: &record.device) {
            $0.copyBytes(from: peer.rdmaDevice.utf8)
        }
        return record
    }

    private static func withOptionalCString<Result>(
        _ text: String?, _ body: (UnsafePointer<CChar>?) -> Result
    ) -> Result {
        guard let text else { return body(nil) }
        return text.withCString(body)
    }
}

/// The share folder's FSEvents stream, which tells the Rust server's change
/// journal where names appeared (RotorFSServerNoteChanges): file events
/// for the whole folder within 50 ms, this process's own writes included,
/// since they carry every client's changes. A stream runs only while the
/// journal wants one (RotorFSServerChangesWanted): the maintain pass after a
/// client's poll starts it, and the pass after 600 s without a poll stops
/// it, so a share no client polls costs no FSEvents. The folder itself is
/// watched too: when it moves or is replaced, the next maintain() pass
/// starts a new stream at its current path, and the start resets the
/// journal. Every RotorFSServerNoteChanges call is made on the stream's
/// serial queue, or by stop() once that queue is drained;
/// RotorFSServerChangesWanted, which may run beside them, is asked on the
/// accept loop's thread.
final class RotorFSShareWatch {
    private static let latency: CFTimeInterval = 0.05
    private static let flags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagWatchRoot)

    private let server: OpaquePointer
    /// The watch's own descriptor of the folder, whose F_GETPATH is the
    /// path a stream watches; -1 once stop() closed it.
    private var root: Int32
    private let queue = DispatchQueue(
        label: "com.dev7a.RotorFS.share-changes", qos: .utility)
    /// The running stream, read and written on `queue` only.
    private var current: FSEventStreamRef?
    /// Whether a stream runs, as the accept loop's thread sees it: a start
    /// sets it and halt() clears it.
    private var running = false
    /// Set when the running stream's folder moved; the next maintain() pass
    /// starts a new one.
    private let restart = Atomic<Bool>(false)
    /// Whether the last start failed, so that a failure logs once.
    private var failing = false
#if ROTORFS_SERVICE_TESTING
    /// Test seam: the streams this watch started, counted on the thread
    /// that calls maintain().
    private(set) var streamsStarted = 0
    /// Test seam: whether the next maintain() pass is due to start a new
    /// stream because the folder moved, as the running stream reported or
    /// as start() found.
    var moveReported: Bool { restart.load(ordering: .sequentiallyConsistent) }
#endif

    /// The watch of the folder `root` opens, a descriptor the watch takes
    /// and closes in stop(). No stream runs until the journal wants one.
    init(server: OpaquePointer, root: Int32) {
        self.server = server
        self.root = root
    }

    /// Starts a stream when the journal wants one and none runs, or a new
    /// one after the folder moved, and stops the stream once the journal
    /// wants none. The accept loop calls it on every pass, so a failed start
    /// is tried again at the next.
    func maintain() {
        // A journal that answers false has gone dormant: what the stream
        // still delivers is ignored, and its next poll wants a new one.
        guard RotorFSServerChangesWanted(server) else {
            if running {
                halt()
                RotorFSLog.nativeRDMA.info("changes watch stopped")
            }
            return
        }
        guard !running || restart.load(ordering: .sequentiallyConsistent) else { return }
        halt()
        // Cleared only once the stream stopped: a move it reported until
        // then is one the new stream starts after, not another restart.
        restart.store(false, ordering: .sequentiallyConsistent)
        start()
    }

    /// Stops the stream, drains its queue, refuses the journal's polls and
    /// closes the folder's descriptor. Calls after the first do nothing.
    func stop() {
        halt()
        guard root >= 0 else { return }
        RotorFSServerNoteChanges(server, nil, 0, false)
        close(root)
        root = -1
    }

    /// Starts a stream at the folder's current path; the journal resets as
    /// it starts. A folder that moved while the stream started leaves the
    /// next pass to start another. A failure refuses the journal's polls
    /// until a later pass starts one, or until 600 s pass without a poll and
    /// the journal goes dormant.
    private func start() {
        let failed = queue.sync { () -> String? in
            var folder = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(root, F_GETPATH, &folder) == 0 else {
                RotorFSServerNoteChanges(server, nil, 0, false)
                return "path"
            }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil)
            guard let stream = FSEventStreamCreate(
                kCFAllocatorDefault, rotorFSShareWatchEvents, &context,
                [CFStringCreateWithFileSystemRepresentation(
                    kCFAllocatorDefault, folder)] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                Self.latency, Self.flags)
            else {
                RotorFSServerNoteChanges(server, nil, 0, false)
                return "create"
            }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                RotorFSServerNoteChanges(server, nil, 0, false)
                return "start"
            }
            current = stream
            RotorFSServerNoteChanges(server, nil, 0, true)
            // A move after F_GETPATH and before the start reaches no
            // stream as RootChanged, so a path that changed since starts
            // another one.
            var started = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(root, F_GETPATH, &started) != 0 || strcmp(started, folder) != 0 {
                restart.store(true, ordering: .sequentiallyConsistent)
            }
            return nil
        }
        running = failed == nil
        if let failed {
            if !failing {
                RotorFSLog.nativeRDMA.error(
                    "changes watch failed step=\(failed, privacy: .public)")
            }
        } else {
            RotorFSLog.nativeRDMA.info("changes watch started")
#if ROTORFS_SERVICE_TESTING
            streamsStarted += 1
#endif
        }
        failing = failed != nil
    }

    /// Stops the running stream. Once it returns, no callback runs and none
    /// is queued.
    private func halt() {
        guard running else { return }
        running = false
        let stopped = queue.sync { () -> FSEventStreamRef? in
            guard let stream = current else { return nil }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            current = nil
            return stream
        }
        guard let stopped else { return }
        // A callback queued before the stream stopped finds no current
        // stream and returns.
        queue.sync {}
        FSEventStreamRelease(stopped)
    }

    /// One batch of `stream`'s events, on the queue: raw C paths and their
    /// flags, in delivery order. A batch from a stopped stream is dropped.
    fileprivate func deliver(
        _ stream: ConstFSEventStreamRef, _ count: Int,
        _ paths: UnsafePointer<UnsafePointer<CChar>>,
        _ flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
        guard stream == current else { return }
        let changes = (0..<count).map {
            RotorFSServerChange(path: paths[$0], flags: flags[$0])
        }
        let moved = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        if changes.contains(where: { $0.flags & moved != 0 }) {
            restart.store(true, ordering: .sequentiallyConsistent)
        }
        RotorFSServerNoteChanges(server, changes, changes.count, true)
    }
}

/// The share folder's stream callback: `info` is the unretained watch,
/// which stops the stream before it is released.
private func rotorFSShareWatchEvents(
    _ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?,
    _ count: Int, _ paths: UnsafeMutableRawPointer,
    _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ identifiers: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    Unmanaged<RotorFSShareWatch>.fromOpaque(info).takeUnretainedValue().deliver(
        stream, count,
        UnsafePointer(paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)),
        flags)
}

/// What the server's callbacks read: the App Group whose suite holds the
/// serving Mac's fastReads switch, as the hosting bundle's Info.plist names
/// it.
private final class RotorFSShareServerCallbacks: Sendable {
    let applicationGroup = Bundle.main.object(
        forInfoDictionaryKey: "RotorFSIPCApplicationGroup") as? String

    static func from(_ context: UnsafeMutableRawPointer) -> RotorFSShareServerCallbacks {
        Unmanaged<RotorFSShareServerCallbacks>.fromOpaque(context).takeUnretainedValue()
    }
}

/// The server's lines: fixed stages and numbers, never paths, GIDs,
/// fingerprints, credentials or payloads.
private func rotorFSShareServerLog(
    _ context: UnsafeMutableRawPointer?, _ level: Int32,
    _ message: UnsafePointer<CChar>?
) {
    guard let message else { return }
    let line = String(cString: message)
    if level == Int32(RotorFSServerLogError) {
        RotorFSLog.nativeRDMA.error("\(line, privacy: .public)")
    } else {
        RotorFSLog.nativeRDMA.info("\(line, privacy: .public)")
    }
}

/// The serving Mac's fastReads setting (RotorFSFastReadsPreference); on for
/// a bundle that names no App Group.
private func rotorFSShareServerFastReads(_ context: UnsafeMutableRawPointer?) -> Bool {
    guard let context else { return true }
    let group = RotorFSShareServerCallbacks.from(context).applicationGroup
    return RotorFSFastReadsPreference.isEnabled(inApplicationGroup: group)
}

