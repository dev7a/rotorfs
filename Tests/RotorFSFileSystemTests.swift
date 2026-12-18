import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The FSKit entry point (Extension/RotorFSUnaryFileSystem.swift) as FSKit
// drives it, through Objective-C dispatch: the resource Foundation hands
// Rust's decoder and the broker socket check, the probe and its container,
// a mount's read-only intent, each setup failure and the error its reply
// carries, the lifecycle's reservation (EBUSY, -f, one deactivation per
// unload, replies after the reservation is released, the entry point and
// its volume held through a pending deactivation, reentry during setup),
// and the synthetic mount. Every mount is real: the credential broker runs
// in this process (RotorFSVolumeBroker.swift); a TCP share's credential
// carries a channel to a fault proxy in front of the production Rust share
// server (RotorFSVolumePeer.swift); an RDMA share's primary and read lane
// attach to the Agent's links, which the broker makes over made-up verbs
// (RotorFSVolumeVerbs.swift), and its metadata sibling reaches the same
// proxy. The volumes are the extension's Swift
// ones. Naming cases on the command line runs those alone.
//
// This compile makes every Swift function dynamically replaceable, and three
// are replaced: the App Group container lookup answers the broker's
// container, since this executable belongs to no App Group; the broker
// socket check runs a case's spy when one is installed; and the reader's
// invalidation is counted before it runs.

extension RotorFSBrokerClient {
    @_dynamicReplacement(for: container())
    static func brokerTestContainer() -> URL? { brokerContainer() }
}

/// Every broker socket check a resource met, and the spy that answers them
/// in place of the real check while a case installs one.
private let socketChecks = Mutex<[String]>([])
private let socketSpy = Mutex<(@Sendable (String) -> Bool)?>(nil)

extension RotorFSResourceDescription {
    @_dynamicReplacement(for: brokerSocketIsValid(_:))
    static func spiedBrokerSocketIsValid(_ socket: String) -> Bool {
        socketChecks.withLock { $0.append(socket) }
        guard let spy = socketSpy.withLock({ $0 }) else { return brokerSocketIsValid(socket) }
        return spy(socket)
    }
}

/// The socket checks made since the last call, which forgets them.
private func takeSocketChecks() -> [String] {
    socketChecks.withLock { checks in
        defer { checks.removeAll() }
        return checks
    }
}

/// The readers invalidated, one entry per call, in order.
private let invalidations = Mutex<[ObjectIdentifier]>([])

extension RotorFSShareReader {
    @_dynamicReplacement(for: invalidate())
    func countedInvalidate() {
        invalidations.withLock { $0.append(ObjectIdentifier(self)) }
        invalidate()
    }
}

/// The invalidations made since the last call, which forgets them.
private func takeInvalidations() -> [ObjectIdentifier] {
    invalidations.withLock { invalidated in
        defer { invalidated.removeAll() }
        return invalidated
    }
}

/// Whether two texts hold the same scalars, as Rust's bytes compare.
private func sameScalars(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

// MARK: - FSKit's side of the entry point

/// FSKit's task options for a load or an unload: the arguments mount(8)
/// passes, which the file system reads as -taskOptions.
private final class TaskOptions: NSObject {
    @objc let taskOptions: [String]
    init(_ taskOptions: [String]) { self.taskOptions = taskOptions }
}

private func taskOptions(_ arguments: [String]) -> FSTaskOptions {
    unsafeBitCast(TaskOptions(arguments), to: FSTaskOptions.self)
}

private func resource(_ text: String) -> FSResource {
    guard let url = NSURL(string: text) else { fail("\(text) is a URL") }
    return FSGenericURLResource(url: url as URL)
}

/// The file system as FSKit holds it: its calls go through Objective-C
/// dispatch. Each call runs in an autorelease pool of its own, as FSKit
/// drains one per request, so an object a call autoreleases is gone when
/// the call returns and a lifetime check sees only the file system's and
/// the volume's own references.
private func operations(_ fs: RotorFSUnaryFileSystem) -> any FSUnaryFileSystemOperations { fs }

private func probe(_ fs: RotorFSUnaryFileSystem, _ text: String) -> FSProbeResult {
    let replied = DispatchSemaphore(value: 0)
    let result = Box<FSProbeResult?>(nil)
    autoreleasepool {
        operations(fs).probeResource(resource: resource(text)) { probed, error in
            check(error == nil && result.value == nil, "a probe replies once, with no error")
            result.value = probed
            replied.signal()
        }
    }
    awaitSignal(replied, "the probe replies")
    guard let probed = result.value else { fail("the probe has a result") }
    return probed
}

/// A reply FSKit received: the volume, or the error, and how many times
/// the reply ran.
private final class Reply<Value>: @unchecked Sendable {
    let replied = DispatchSemaphore(value: 0)
    let count = Counter()
    @Guarded var value: Value? = nil
    @Guarded var error: NSError? = nil

    /// Waits for the reply.
    func wait(file: StaticString = #fileID, line: UInt = #line) {
        awaitSignal(replied, "the reply runs", file: file, line: line)
    }

    /// Whether the reply has run, without waiting for it.
    var hasRun: Bool {
        guard signalled(replied, within: 0) else { return false }
        replied.signal()
        return true
    }
}

/// Starts a load of `text`; `inReply` runs inside the reply, before it
/// returns to the file system.
private func startLoad(
    _ fs: RotorFSUnaryFileSystem, _ text: String, _ arguments: [String] = [],
    inReply: (@Sendable (FSVolume?, NSError?) -> Void)? = nil
) -> Reply<FSVolume> {
    let reply = Reply<FSVolume>()
    autoreleasepool {
        operations(fs).loadResource(resource: resource(text), options: taskOptions(arguments)) {
            volume, error in
            check(reply.count.add() == 0, "a load replies once")
            check((volume == nil) != (error == nil), "a load replies with a volume or an error")
            reply.value = volume
            reply.error = error as NSError?
            inReply?(volume, error as NSError?)
            reply.replied.signal()
        }
    }
    return reply
}

/// Loads `text` and returns the reply.
private func load(
    _ fs: RotorFSUnaryFileSystem, _ text: String, _ arguments: [String] = [],
    file: StaticString = #fileID, line: UInt = #line,
    inReply: (@Sendable (FSVolume?, NSError?) -> Void)? = nil
) -> (volume: FSVolume?, error: NSError?) {
    let reply = startLoad(fs, text, arguments, inReply: inReply)
    reply.wait(file: file, line: line)
    return (reply.value, reply.error)
}

/// Starts an unload; `inReply` runs inside the reply.
private func startUnload(
    _ fs: RotorFSUnaryFileSystem, _ text: String = "rotorfs://synthetic",
    inReply: (@Sendable (NSError?) -> Void)? = nil
) -> Reply<Void> {
    let reply = Reply<Void>()
    autoreleasepool {
        operations(fs).unloadResource(resource: resource(text), options: taskOptions([])) {
            error in
            reply.count.add()
            reply.error = error as NSError?
            inReply?(error as NSError?)
            reply.replied.signal()
        }
    }
    return reply
}

/// Unloads and returns the reply's error.
private func unload(
    _ fs: RotorFSUnaryFileSystem, file: StaticString = #fileID, line: UInt = #line,
    inReply: (@Sendable (NSError?) -> Void)? = nil
) -> NSError? {
    let reply = startUnload(fs, inReply: inReply)
    reply.wait(file: file, line: line)
    return reply.error
}

/// Whether `error` is the file system's own POSIX `code`, with no text.
private func isPOSIX(_ error: NSError?, _ code: Int32) -> Bool {
    error?.domain == NSPOSIXErrorDomain && error?.code == Int(code)
        && error?.userInfo.isEmpty == true
}

/// Whether `error` is a setup step's POSIX `code`, with the step's own text.
private func isReported(_ error: NSError?, _ code: Int32) -> Bool {
    error?.domain == NSPOSIXErrorDomain && error?.code == Int(code)
        && error?.userInfo.keys.map({ $0 }) == [NSLocalizedDescriptionKey]
        && !(error?.localizedDescription.isEmpty ?? true)
}

private func isUnrecognized(_ error: NSError?) -> Bool {
    error?.domain == FSKitErrorDomain
        && error?.code == FSError.Code.resourceUnrecognized.rawValue
        && error?.userInfo.isEmpty == true
}

/// What the volume asks FSKit to mount it with.
private func mountOptions(_ volume: FSVolume) -> FSVolume.MountOptions? {
    handler(volume).requestedMountOptions
}

private let syntheticContainer = "9B660790-62B5-4F47-82E3-57FE027C7707"

// MARK: - A share the broker grants

/// A TCP share the broker grants mounts of, under one connection. Each
/// grant's control channel runs to a new proxy for `peer`, in front of the
/// production Rust share server. The share's configuration names it "Test".
private final class Share: @unchecked Sendable {
    let peer = LocalPeer()
    let connection = UUID()
    let trust = UUID()
    let share = UUID()
    /// What the broker answers each request with: a credential naming
    /// `grantedName`, write access when `readWrite`, or a refusal for no
    /// name.
    @Guarded var grantedName: String? = "Test"
    @Guarded var readWrite = true
    /// Runs on the broker's thread while it handles a request, before it
    /// answers.
    @Guarded var duringRequest: (@Sendable () -> Void)? = nil
    /// The intents the broker was asked for, in order, and the channels of
    /// the proxies its grants started.
    @Guarded var intents: [BrokerIntent] = []
    @Guarded var channels: [PeerChannel] = []

    var url: String {
        "rotorfs://connection/\(connection.uuidString)?brokerPID=\(getpid())"
            + "&brokerSocket=\(brokerSocketPath())"
    }

    /// Answers the broker's requests for this share's connection.
    func serve() {
        installBrokerSpy(
            BrokerSpy(connection: connection) { [self] socket, intent, _, _ in
                check(socket == brokerSocketPath(), "a mount asks the broker its resource names")
                intents += [intent]
                duringRequest?()
                guard let name = grantedName else { return nil }
                let credential = BrokerCredential()
                credential.shareName = name
                credential.trustID = trust
                credential.shareID = share
                credential.readWrite = readWrite
                credential.initialTCP = true
                let (readerEnd, channel) = startProxy(peer)
                channels += [channel]
                credential.setControlDescriptor(readerEnd)
                return credential
            })
    }

    /// Waits for the proxy of grant `index` to end, as it does once its
    /// reader's session ends.
    func awaitSessionEnd(
        _ index: Int, file: StaticString = #fileID, line: UInt = #line
    ) {
        let channels = self.channels
        check(index < channels.count, "grant \(index) started a proxy", file: file, line: line)
        awaitSignal(channels[index].stopped, "the session ends", file: file, line: line)
    }
}

/// The error the broker's refusal of a request for `connection` gives the
/// broker client, outside any mount: its errno and text. The installed
/// responder must refuse it.
private func brokerRefusal(_ connection: UUID) -> RotorFSBrokerFailure {
    do throws(RotorFSBrokerFailure) {
        _ = try RotorFSBrokerClient.credential(
            connection: connection, socket: brokerSocketPath(), pid: getpid(),
            root: brokerRoot())
    } catch {
        check(error.code != 0 && !error.message.isEmpty, "a refusal has an errno and a text")
        return error
    }
    fail("the broker refuses")
}

/// The broker's refusal of a request for `share`.
private func brokerRefusal(_ share: Share) -> RotorFSBrokerFailure {
    let name = share.grantedName
    share.grantedName = nil
    defer {
        share.grantedName = name
        share.intents = []
    }
    return brokerRefusal(share.connection)
}

/// Whether `error` is the broker's refusal `refusal`, in the broker's
/// domain with Rust's text.
private func isRefusal(_ error: NSError?, _ refusal: RotorFSBrokerFailure) -> Bool {
    error?.domain == "com.dev7a.RotorFS.broker" && error?.code == Int(refusal.code)
        && error?.userInfo.keys.map({ $0 }) == [NSLocalizedDescriptionKey]
        && error?.localizedDescription == refusal.message
}

// MARK: - The resource boundary

/// The input Foundation builds from each URL and the broker socket check
/// Rust's decoder consults; CoreRust/src/mount_tests.rs holds the
/// decoder's grammar. A spy stands in for the check.
private func resourceBoundaryTests() {
    let allowed = Atomic<Bool>(true)
    socketSpy.withLock { $0 = { _ in allowed.load(ordering: .sequentiallyConsistent) } }
    defer { socketSpy.withLock { $0 = nil } }
    _ = takeSocketChecks()
    let base = "rotorfs://connection/50000000-0000-4000-8000-000000000001"
    let connection = UUID(uuidString: "50000000-0000-4000-8000-000000000001")
    let socket = "/tmp/mount-resource-test/b/ABC123/s"
    let valid = base + "?brokerPID=42&brokerSocket=" + socket
    guard let description = RotorFSResourceDescription(resource(valid)) else {
        fail("a well-formed resource decodes")
    }
    check(
        description.connection == connection
            && description.route == .broker(socket: socket, pid: 42),
        "the resource names its connection, broker and socket")
    check(takeSocketChecks() == [socket], "the socket is checked once")
    allowed.store(false, ordering: .sequentiallyConsistent)
    check(
        RotorFSResourceDescription(resource(valid)) == nil, "a refused socket refuses the resource")
    check(takeSocketChecks() == [socket], "the refusal is the socket check's")
    allowed.store(true, ordering: .sequentiallyConsistent)
    for suffix in [
        "?brokerPID=0&brokerSocket=/tmp/s", "?brokerPID=01&brokerSocket=/tmp/s",
        "?brokerPID=+2&brokerSocket=/tmp/s", "?brokerPID=2147483648&brokerSocket=/tmp/s",
        "?brokerPID=-1&brokerSocket=/tmp/s", "?brokerPID=2x&brokerSocket=/tmp/s",
        "?brokerPID=2&brokerSocket=", "?brokerPID=2&brokerSocket=/tmp/s%00suffix",
        "?brokerPID=2&brokerPID=3", "?brokerSocket=/tmp/s&brokerSocket=/tmp/s",
        "?brokerPID=2&other=x", "?brokerPID=2&brokerSocket=/tmp/s&extra=x",
        "?brokerPID=2", "?brokerPID=2&brokerSocket=/tmp/s#",
    ] {
        check(RotorFSResourceDescription(resource(base + suffix)) == nil, "\(suffix) is refused")
    }
    // Neither do another scheme, a user, a password, a port, another host
    // or a fragment.
    let query = String(valid.dropFirst(base.count))
    for authority in [
        "https://connection/", "rotorfs://user@connection/", "rotorfs://user:secret@connection/",
        "rotorfs://connection:42/", "rotorfs://other/",
    ] {
        let text = authority + "50000000-0000-4000-8000-000000000001" + query
        check(RotorFSResourceDescription(resource(text)) == nil, "\(authority) is refused")
    }
    check(RotorFSResourceDescription(resource(valid + "#fragment")) == nil, "a fragment is refused")
    check(takeSocketChecks().isEmpty, "a malformed resource never reaches the socket check")
    // The scheme and the host match whatever their case.
    let upper = "ROTORFS://CONNECTION" + valid.dropFirst("rotorfs://connection".count)
    guard let folded = RotorFSResourceDescription(resource(upper)) else {
        fail("an upper-case scheme and host decode")
    }
    check(folded.connection == connection, "the folded resource names its connection")
    check(takeSocketChecks() == [socket], "the folded resource's socket is checked")
    // The synthetic host ignores the path and the query and never consults
    // the socket check.
    guard let synthetic = RotorFSResourceDescription(
        resource("ROTORFS://SYNTHETIC/ignored?ignored=yes"))
    else { fail("the synthetic host decodes") }
    check(
        synthetic.route == .synthetic && synthetic.connection.uuidString == syntheticContainer,
        "the synthetic resource has its fixed container")
    check(takeSocketChecks().isEmpty, "the synthetic host needs no broker")
    // Byte-order marks in front of the socket path stay part of the path,
    // one or more of them, and the socket check is given them to refuse.
    // One in front of a query name or the PID leaves the query malformed.
    for count in 1...2 {
        let marked = String(repeating: "\u{feff}", count: count) + socket
        let encoded = String(repeating: "%EF%BB%BF", count: count)
        let text = base + "?brokerPID=42&brokerSocket=" + encoded + socket
        guard let description = RotorFSResourceDescription(resource(text)),
            case .broker(let decoded, 42) = description.route
        else { fail("a marked socket path decodes") }
        check(sameScalars(decoded, marked), "\(count) marks stay part of the socket path")
        let checks = takeSocketChecks()
        check(
            checks.count == 1 && sameScalars(checks[0], marked),
            "the socket check is given the marks")
    }
    for suffix in [
        "?%EF%BB%BFbrokerPID=42&brokerSocket=" + socket,
        "?brokerPID=42&%EF%BB%BFbrokerSocket=" + socket,
        "?brokerPID=%EF%BB%BF42&brokerSocket=" + socket,
    ] {
        check(RotorFSResourceDescription(resource(base + suffix)) == nil, "\(suffix) is refused")
    }
    check(takeSocketChecks().isEmpty, "a marked query name or PID never reaches the socket check")
}

/// The real socket check, through the broker client, over this process's
/// broker: a resource names a socket the broker bound in its container, or
/// it is not recognized.
private func brokerSocketCheckTests() {
    let fs = RotorFSUnaryFileSystem()
    let connection = UUID()
    let root = brokerContainer().path
    let good = "rotorfs://connection/\(connection.uuidString)?brokerPID=\(getpid())"
    let probed = probe(fs, good + "&brokerSocket=\(brokerSocketPath())")
    check(
        probed.result == .usable && probed.name == "RotorFS Remote"
            && probed.containerID?.uuid == connection,
        "a broker's own socket is recognized, under its connection's container")
    let elsewhere = makeTemporaryDirectory("rotorfs-not-broker")
    for socket in ["\(root)/b/NOSOCK/s", "\(root)/b/BROKER", "\(elsewhere)/s", "/tmp/s"] {
        check(
            probe(fs, good + "&brokerSocket=\(socket)").result == .notRecognized,
            "\(socket) is no broker's socket")
    }
    _ = takeSocketChecks()
}

/// A resource that does not decode is unrecognized by both entry points,
/// before any socket check or broker request.
private func unrecognizedResourceTests() {
    installBrokerSpy(BrokerSpy { _, _, _, _ in fail("an unrecognized resource asks no broker") })
    defer { installBrokerSpy(nil) }
    _ = takeSocketChecks()
    let fs = RotorFSUnaryFileSystem()
    for text in [
        "https://connection", "rotorfs://user@connection", "rotorfs://connection:42",
        "rotorfs://connection#fragment", "https://synthetic", "rotorfs://user@synthetic",
        "rotorfs://synthetic:42", "rotorfs://synthetic#fragment",
        "rotorfs://connection/not-a-uuid",
        "rotorfs://connection/50000000-0000-4000-8000-000000000001"
            + "?brokerPID=01&brokerSocket=/tmp/s",
        "rotorfs://connection/50000000-0000-4000-8000-000000000001?brokerPID=2&brokerPID=3",
        "rotorfs-other://synthetic",
    ] {
        let probed = probe(fs, text)
        check(
            probed.result == .notRecognized && probed.containerID == nil,
            "\(text) is not recognized")
        let (volume, error) = load(fs, text)
        check(volume == nil && isUnrecognized(error), "\(text) does not load")
    }
    check(takeSocketChecks().isEmpty, "no socket was checked")
    check(fs.containerStatus.state != .ready, "a refused load leaves the container as it was")
    check(unload(fs) == nil, "nothing was mounted")
}

/// Formatting is refused before the resource is decoded.
private func formatTests() {
    let share = Share()
    share.serve()
    defer { installBrokerSpy(nil) }
    _ = takeSocketChecks()
    let fs = RotorFSUnaryFileSystem()
    for (text, arguments) in [
        (share.url, ["-f"]), (share.url, ["--rdonly", "-f"]), ("https://connection", ["-f"]),
        ("rotorfs://synthetic", ["-f"]),
    ] {
        let (volume, error) = load(fs, text, arguments)
        check(volume == nil && isPOSIX(error, ENOTSUP), "\(arguments) is not supported")
    }
    check(takeSocketChecks().isEmpty && share.intents.isEmpty, "a format decodes nothing")
    check(unload(fs) == nil, "nothing was mounted")
}

// MARK: - Mounts

/// A credential's access and a read-only mount reach the reader, as the
/// write access its hello asks for, and the volume, as the mount option it
/// requests. A read-only mount stays read-only on a server that grants
/// write access anyway.
private func readOnlyIntentTests() {
    let share = Share()
    share.serve()
    defer { installBrokerSpy(nil) }
    var grant = 0
    for writable in [true, false] {
        for arguments in [[], ["--rdonly"]] {
            share.readWrite = writable
            let fs = RotorFSUnaryFileSystem()
            let (volume, error) = load(fs, share.url, arguments)
            guard let volume, error == nil else {
                fail("the share mounts: \(String(describing: error))")
            }
            let write = writable && arguments.isEmpty
            check(
                (share.peer.requestedFlags & UInt32(TLShareFlagReadWrite) != 0) == write,
                "the session asks for write access only for a writable credential's writable mount")
            check(
                mountOptions(volume) == (write ? [] : .readOnly),
                "the volume is read-only unless the session may write")
            check(share.intents.last == .newMount, "a mount asks for a new mount's credential")
            check(unload(fs) == nil, "the share unloads")
            share.awaitSessionEnd(grant)
            grant += 1
        }
    }
    share.readWrite = true
    share.peer.grantsWrite = true
    let fs = RotorFSUnaryFileSystem()
    let (volume, error) = load(fs, share.url, ["--rdonly"])
    guard let volume, error == nil else { fail("the share mounts read-only") }
    check(
        share.peer.requestedFlags & UInt32(TLShareFlagReadWrite) == 0
            && mountOptions(volume) == .readOnly,
        "a read-only mount stays read-only when the server grants write access")
    check(unload(fs) == nil, "the share unloads")
    share.awaitSessionEnd(grant)
    check(share.intents.count == 5, "each mount asked the broker once")
}

/// A mounted share: the probe's container is the volume's, the container
/// is ready, the volume serves the share, a second load and a format are
/// refused while it is mounted, an unload deactivates it once, and neither
/// invalidates the reader itself.
private func mountLifecycleTests() {
    let share = Share()
    share.peer.hostFile("a", Data("remote".utf8))
    share.serve()
    defer { installBrokerSpy(nil) }
    _ = takeInvalidations()
    let fs = RotorFSUnaryFileSystem()
    let retired = DispatchSemaphore(value: 0)
    watchLifetime(fs, retired)
    let probed = probe(fs, share.url)
    check(
        probed.result == .usable && probed.name == "RotorFS Remote"
            && probed.containerID?.uuid == share.connection,
        "the share is usable under its connection's container")
    check(fs.containerStatus.state != .ready, "the container is not ready before a load")
    let volumeRetired = DispatchSemaphore(value: 0)
    let unloaded: Reply<Void>
    do {
        let (mounted, error) = load(fs, share.url)
        guard let volume = mounted, error == nil else {
            fail("the share mounts: \(String(describing: error))")
        }
        watchLifetime(volume, volumeRetired)
        check(
            volume.volumeID.isEqual(probed.containerID?.volumeIdentifier),
            "the volume's identifier is the probed container's")
        check(volume.name.string == "Test", "the volume is named for its share")
        check(fs.containerStatus.state == .ready, "the container is ready once the share mounts")
        let file = lookup(volume, root(volume), "a")!
        check(open(volume, file) == nil, "the mounted share opens its file")
        let buffer = readBuffer(6)
        read(volume, file, 0, 6, into: buffer, reporting: 6) { result, error in
            check(result != nil && error == nil, "the mounted share reads")
        }
        check(contents(buffer) == Array("remote".utf8), "the volume reads the share's bytes")
        close(volume, file)
        let again = load(fs, share.url)
        check(again.volume == nil && isPOSIX(again.error, EBUSY), "a mounted file system is busy")
        let formatted = load(fs, share.url, ["-f"])
        check(formatted.volume == nil && isPOSIX(formatted.error, ENOTSUP), "a format is refused")
        check(share.intents == [.newMount], "a refused load asks no broker")
        unloaded = startUnload(fs)
        unloaded.wait()
        check(unloaded.error == nil, "the share unloads")
    }
    share.awaitSessionEnd(0)
    awaitSignal(volumeRetired, "the unloaded volume goes")
    // The volume's queue held it through every job it ran, a second
    // deactivation's among them.
    check(unloaded.count.count == 1, "an unload deactivates once and replies once")
    check(takeInvalidations().isEmpty, "a mount and its unload invalidate no reader")
    check(unload(fs) == nil, "an unload with nothing mounted succeeds")
    let (remounted, error) = load(fs, share.url)
    check(remounted != nil && error == nil, "the share mounts again")
    check(unload(fs) == nil, "the share unloads again")
    share.awaitSessionEnd(1)
    check(share.intents == [.newMount, .newMount], "each mount asked the broker once")
    _ = consume fs
    awaitSignal(retired, "the file system goes with its last owner")
}

/// Each setup step's failure and the error the load replies with: the
/// broker's refusal in its domain with Rust's text, the reader's and the
/// root's errors as they reported them, and the file system's own EPROTO,
/// ENOTDIR and EIO. A session that connected ends, nothing after the
/// failed step runs, a reader that connected is invalidated once before
/// the reply, and the reply runs after the reservation is released: a load
/// in it reaches the broker.
private func setupFailureTests() {
    enum Fault: CaseIterable { case broker, session, name, rootRefused, rootFile, volume }
    for fault in Fault.allCases {
        let share = Share()
        share.serve()
        let refusal = brokerRefusal(share)
        switch fault {
        case .broker: share.grantedName = nil
        case .session: share.peer.helloStatus = EACCES
        case .name: share.grantedName = "Other"
        case .rootRefused: share.peer.rootError = EACCES
        case .rootFile: share.peer.rootIsFile = true
        case .volume: share.peer.reportedCaseFormat = 0
        }
        _ = takeInvalidations()
        let fs = RotorFSUnaryFileSystem()
        let retried = Box<Reply<FSVolume>?>(nil)
        let invalidated = Box<[ObjectIdentifier]?>(nil)
        let (volume, error) = load(fs, share.url) { _, _ in
            invalidated.value = takeInvalidations()
            share.grantedName = nil
            retried.value = startLoad(fs, share.url)
        }
        check(volume == nil, "\(fault) fails the mount")
        let connected = fault != .broker && fault != .session
        check(
            invalidated.value?.count == (connected ? 1 : 0),
            "\(fault): a reader that connected is invalidated once before the reply, "
                + "and one that did not connect is not")
        switch fault {
        case .broker: check(isRefusal(error, refusal), "a refusal is the broker's error")
        case .session:
            check(isReported(error, EACCES), "a refused session is the reader's error")
            check(
                error?.localizedDescription == "share authentication failed",
                "the reader's own text")
        case .name: check(isPOSIX(error, EPROTO), "another share's name is EPROTO")
        case .rootRefused: check(isReported(error, EACCES), "a refused root is the reader's error")
        case .rootFile: check(isPOSIX(error, ENOTDIR), "a root that is no directory is ENOTDIR")
        case .volume: check(isPOSIX(error, EIO), "a volume that does not start is EIO")
        }
        let rootAsked = fault == .rootRefused || fault == .rootFile || fault == .volume
        check(
            share.peer.rootLookups == (rootAsked ? 1 : 0),
            "the root is asked for only after the share's name matched")
        if fault != .broker { share.awaitSessionEnd(0) }
        check(share.channels.count == (fault == .broker ? 0 : 1), "only a granted mount connects")
        guard let retry = retried.value else { fail("the retry ran in the reply") }
        retry.wait()
        check(
            retry.value == nil && isRefusal(retry.error, refusal),
            "a load in the reply reaches the broker, which refuses it")
        check(share.intents == [.newMount, .newMount], "the mount and its retry each asked once")
        check(takeInvalidations().isEmpty, "the refused retry invalidates nothing")
        check(fs.containerStatus.state != .ready, "a failed load leaves the container not ready")
        check(unload(fs) == nil, "nothing was mounted")
        installBrokerSpy(nil)
    }
}

/// An unload whose deactivation is pending holds the reservation: a load
/// and an unload are refused until the volume replies. The reply runs after
/// the mount and the reservation are released, whatever the deactivation
/// reported, and the deactivation's error is the reply's.
private func deferredUnloadTests() {
    let share = Share()
    share.peer.hostFile("a")
    share.serve()
    defer { installBrokerSpy(nil) }
    let fs = RotorFSUnaryFileSystem()
    let (mounted, error) = load(fs, share.url)
    guard let volume = mounted, error == nil else { fail("the share mounts") }
    let held = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    volume.submit(
        {
            held.signal()
            awaitSignal(release, "the test releases the volume's queue")
            return {}
        }, items: [], global: false, rejected: { _ in fail("the holding operation is admitted") })
    awaitSignal(held, "the volume's queue is held")
    let remount = Box<Reply<FSVolume>?>(nil)
    let unloading = startUnload(fs) { error in
        check(error == nil, "the deactivation succeeds")
        remount.value = startLoad(fs, share.url)
    }
    check(!unloading.hasRun, "the deactivation waits for the held operation")
    let busy = load(fs, share.url)
    check(busy.volume == nil && isPOSIX(busy.error, EBUSY), "a load is refused while unloading")
    check(isPOSIX(unload(fs), EBUSY), "an unload is refused while unloading")
    check(share.intents == [.newMount], "a refused load asks no broker")
    release.signal()
    unloading.wait()
    guard let reload = remount.value else { fail("the reply loaded again") }
    reload.wait()
    check(reload.value != nil && reload.error == nil, "a load in the unload's reply mounts")
    share.awaitSessionEnd(0)
    // A deactivation that fails still releases the mount and the
    // reservation, and its error is the unload's.
    guard let current = reload.value else { fail("the share is mounted again") }
    let file = lookup(current, root(current), "a")!
    share.peer.writeError = ENOSPC
    check(write(current, file, 0, "x") == nil, "the volume buffers the write")
    let failed = startUnload(fs) { error in
        check(error?.code == Int(ENOSPC), "the deactivation's error is the unload's")
        share.peer.writeError = 0
        remount.value = startLoad(fs, share.url)
    }
    failed.wait()
    check(
        failed.error?.domain == NSPOSIXErrorDomain
            && failed.error?.localizedDescription.isEmpty == false,
        "the deactivation's error is the reply's, as the volume reported it")
    guard let after = remount.value else { fail("the failed unload's reply loaded again") }
    after.wait()
    check(after.value != nil && after.error == nil, "a failed deactivation released the mount")
    share.awaitSessionEnd(1)
    check(unload(fs) == nil, "the last mount unloads")
    share.awaitSessionEnd(2)
}

/// The entry point and its volume live through a pending deactivation
/// after FSKit drops them, and go once it replies; a load's reply can drop
/// the caller's last owner.
private func lifetimeTests() {
    let share = Share()
    share.serve()
    defer { installBrokerSpy(nil) }
    let fsRetired = DispatchSemaphore(value: 0)
    let volumeRetired = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let unloading: Reply<Void>
    do {
        let fs = RotorFSUnaryFileSystem()
        let (mounted, _) = load(fs, share.url)
        guard let volume = mounted else { fail("the share mounts") }
        watchLifetime(fs, fsRetired)
        watchLifetime(volume, volumeRetired)
        let held = DispatchSemaphore(value: 0)
        volume.submit(
            {
                held.signal()
                awaitSignal(release, "the test releases the volume's queue")
                return {}
            }, items: [], global: false,
            rejected: { _ in fail("the holding operation is admitted") })
        awaitSignal(held, "the volume's queue is held")
        unloading = startUnload(fs)
    }
    check(
        !signalled(fsRetired, within: 0) && !signalled(volumeRetired, within: 0),
        "a pending deactivation holds the file system and its volume")
    release.signal()
    unloading.wait()
    check(unloading.error == nil, "the deactivation completes")
    awaitSignal(fsRetired, "the file system goes once its unload replied")
    awaitSignal(volumeRetired, "the volume goes once its deactivation returned")
    check(unloading.count.count == 1, "the unload replied once")
    share.awaitSessionEnd(0)

    // FSKit's call holds no reference of its own: the reply drops the
    // caller's last one.
    typealias Load = @convention(c) (
        UnsafeRawPointer, Selector, FSResource, FSTaskOptions,
        @convention(block) (FSVolume?, NSError?) -> Void
    ) -> Void
    let selector = NSSelectorFromString("loadResource:options:replyHandler:")
    guard let implementation = class_getMethodImplementation(RotorFSUnaryFileSystem.self, selector)
    else { fail("the file system answers -loadResource:options:replyHandler:") }
    let call = unsafeBitCast(implementation, to: Load.self)
    share.grantedName = nil
    let lastRetired = DispatchSemaphore(value: 0)
    let owner = Unmanaged<AnyObject>.passRetained(RotorFSUnaryFileSystem())
    watchLifetime(owner.takeUnretainedValue(), lastRetired)
    let replied = DispatchSemaphore(value: 0)
    autoreleasepool {
        call(owner.toOpaque(), selector, resource(share.url), taskOptions([])) { volume, error in
            check(volume == nil && error != nil, "the refused load replies")
            owner.release()
            replied.signal()
        }
    }
    awaitSignal(replied, "the load replies")
    awaitSignal(lastRetired, "the file system goes after its reply dropped the last owner")
}

/// Calls reenter the file system from another thread while a load is set
/// up: they are refused at once, so no lock is held over the broker's
/// request. The completions of a mount and of its unload observe a released
/// reservation.
private func reentryTests() {
    let share = Share()
    share.serve()
    defer { installBrokerSpy(nil) }
    let fs = RotorFSUnaryFileSystem()
    let container = probe(fs, share.url).containerID
    let reentered = Counter()
    share.duringRequest = {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .default).async {
            let busy = load(fs, share.url)
            check(busy.volume == nil && isPOSIX(busy.error, EBUSY), "a load during setup is busy")
            check(isPOSIX(unload(fs), EBUSY), "an unload during setup is busy")
            reentered.add()
            done.signal()
        }
        awaitSignal(done, "the reentrant calls return while setup is reserved")
        share.duringRequest = nil
    }
    let unloaded = Box<Reply<Void>?>(nil)
    let reloaded = Box<Reply<FSVolume>?>(nil)
    let (volume, error) = load(fs, share.url) { volume, _ in
        unloaded.value = startUnload(fs) { error in
            check(error == nil, "the mount unloads in its own reply")
            reloaded.value = startLoad(fs, share.url)
        }
    }
    check(reentered.count == 1, "the setup ran the reentrant calls")
    check(
        volume != nil && error == nil
            && volume?.volumeID.isEqual(container?.volumeIdentifier) == true,
        "the mount completes with the probed container's volume")
    guard let unloading = unloaded.value else { fail("the reply unloaded") }
    unloading.wait()
    guard let reload = reloaded.value else { fail("the unload's reply loaded again") }
    reload.wait()
    check(
        reload.value != nil && reload.error == nil,
        "the completion observes a released reservation")
    check(unload(fs) == nil, "the last mount unloads")
    share.awaitSessionEnd(0)
    share.awaitSessionEnd(1)
}

/// The synthetic volume mounts with no broker: one read-only 32 GiB
/// pattern file.
private func syntheticMountTests() {
    installBrokerSpy(BrokerSpy { _, _, _, _ in fail("the synthetic volume asks no broker") })
    defer { installBrokerSpy(nil) }
    _ = takeSocketChecks()
    let fs = RotorFSUnaryFileSystem()
    let probed = probe(fs, "rotorfs://synthetic")
    check(
        probed.result == .usable && probed.name == "RotorFS Synthetic"
            && probed.containerID?.uuid.uuidString == syntheticContainer,
        "the synthetic resource is usable under its fixed container")
    let (mounted, error) = load(fs, "rotorfs://synthetic", ["--rdonly"])
    guard let volume = mounted, error == nil else { fail("the synthetic volume mounts") }
    check(
        volume.volumeID.isEqual(probed.containerID?.volumeIdentifier)
            && volume.name.string == "RotorFS Synthetic",
        "the synthetic volume has the probed container's identifier and its name")
    check(
        (volume.value(forKey: "maximumFileSize") as? NSNumber)?.uint64Value == 32 << 30,
        "the synthetic file is 32 GiB")
    check(fs.containerStatus.state == .ready, "the container is ready")
    let again = load(fs, "rotorfs://synthetic")
    check(again.volume == nil && isPOSIX(again.error, EBUSY), "a mounted file system is busy")
    check(unload(fs) == nil, "the synthetic volume unloads")
    check(takeSocketChecks().isEmpty, "no socket was checked")
}

// MARK: - RDMA mounts

/// An RDMA share the broker grants mounts of, with one read lane and a
/// metadata sibling, each at a broker socket of its own. The primary and
/// the lane attach to the Agent's links to the share's Mac, each made on the
/// made-up device of its own route. The primary's
/// control channel and the sibling reach a proxy for `peer`; the mount's
/// own metadata, the root and the volume's statistics, goes over the
/// primary's. The credential and the lanes' configurations name the share
/// `name`, the lanes in its UTF-8.
private final class RDMAShare: @unchecked Sendable {
    let peer = LocalPeer()
    let connection = UUID()
    let trust = UUID()
    let share = UUID()
    let name: String
    let laneSocket = brokerSocket(named: "LANE01")
    let metadataSocket = brokerSocket(named: "METADA")
    let laneClient = gid(0x31)
    let laneServer = gid(0x41)
    /// The Mac that shares it, which the Agent's links go to.
    let agentPeer = AgentPeer()
    let devices = [
        EndpointOwner.offered("rdma_test", gid: clientGID, server: serverGID),
        EndpointOwner.offered("rdma_lane1", gid: gid(0x31), server: gid(0x41)),
    ]
    /// The sockets whose requests the broker refuses.
    @Guarded var refused: Set<String> = []
    /// The sockets the broker was asked at and the intents, in order.
    @Guarded var requests: [String] = []
    @Guarded var intents: [BrokerIntent] = []
    /// Each channel's server's end and the signal it gives once the
    /// reader ended the channel.
    @Guarded var servers: [(Int32, DispatchSemaphore)] = []

    init(name: String = "Test") { self.name = name }

    var url: String {
        "rotorfs://connection/\(connection.uuidString)?brokerPID=\(getpid())"
            + "&brokerSocket=\(brokerSocketPath())"
    }

    /// A credential for this share over `device` between `client` and
    /// `server`, whose control channel's other end is returned.
    private func credential(device: String, client: Data, server: Data)
        -> (BrokerCredential, Int32)
    {
        let (readerEnd, peerEnd) = socketPair()
        let credential = makeCredential(
            trust: trust, share: share, name: name, descriptor: readerEnd, initialTCP: false)
        credential.peer = agentPeer
        credential.rdmaDevice = device
        credential.clientGID = client
        credential.serverGID = server
        return (credential, peerEnd)
    }

    /// Answers the broker's requests: the mount's credential, then the
    /// lane's and the metadata sibling's, each served on its channel.
    func serve() {
        offerDevices(devices)
        installBrokerSpy(
            BrokerSpy(connection: connection) { [self] socket, intent, _, _ in
                requests += [socket]
                intents += [intent]
                if refused.contains(socket) { return nil }
                let served: DispatchSemaphore
                let credential: BrokerCredential
                let peerEnd: Int32
                switch socket {
                case brokerSocketPath():
                    (credential, peerEnd) = self.credential(
                        device: "rdma_test", client: clientGID, server: serverGID)
                    credential.readLaneSockets = [laneSocket]
                    credential.metadataSocket = metadataSocket
                    // The primary's control channel carries the mount's own
                    // metadata: the root and the volume's statistics.
                    let peer = peer
                    served = serveRDMALane(
                        peerEnd, trust: trust, share: share, name: Data(name.utf8), count: 2,
                        index: 0,
                        client: clientGID, server: serverGID, readWrite: true
                    ) { peerServeRequests($0, peer) }
                case laneSocket:
                    (credential, peerEnd) = self.credential(
                        device: "rdma_lane1", client: laneClient, server: laneServer)
                    served = serveRDMALane(
                        peerEnd, trust: trust, share: share, name: Data(name.utf8), count: 2,
                        index: 1, client: laneClient, server: laneServer, readWrite: true)
                case metadataSocket:
                    (credential, peerEnd) = self.credential(
                        device: "rdma_test", client: clientGID, server: serverGID)
                    // A sibling carries no cells: its credential names no
                    // region.
                    credential.dataLane = false
                    served = DispatchSemaphore(value: 0)
                    let (trust, share, peer, name) = (trust, share, peer, Data(name.utf8))
                    DispatchQueue.global(qos: .userInitiated).async {
                        serveMetadataHandshake(
                            peerEnd, trust: trust, share: share,
                            parentID: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)),
                            parentSecret: [UInt8](
                                repeating: 0x42, count: Int(TLShareSessionSecretBytes)),
                            writable: true, fault: 0, reached: nil, release: nil, name: name)
                        peerServeRequests(peerEnd, peer)
                        served.signal()
                    }
                default:
                    fail("a request at an unknown socket")
                }
                servers += [(peerEnd, served)]
                return credential
            })
    }

    /// Waits for every channel's server to see its channel end.
    func awaitSessionEnd(file: StaticString = #fileID, line: UInt = #line) {
        for (peerEnd, served) in servers {
            awaitSignal(served, "the reader ends the channel", file: file, line: line)
            _ = Darwin.close(peerEnd)
        }
        servers = []
    }

    func finish() {
        installBrokerSpy(nil)
        offerDevices([])
    }
}

/// An RDMA mount connects its primary with the credential's lane count and
/// route, admits the lane at its socket, attaches the metadata sibling at
/// its own, and stats the root; the volume's identifier is the probe's.
/// The share's name the reader decodes from its server's UTF-8 must equal
/// the credential's scalar for scalar, so each name here mounts only if
/// every byte-order mark it holds, leading, alone or inside, stays part of
/// the reader's name.
private func rdmaMountTests() {
    for name in ["Test", "\u{FEFF}\u{FEFF}Hi", "\u{FEFF}", "H\u{FEFF}i"] {
        let scalars = name.unicodeScalars.map { String($0.value, radix: 16) }
        let share = RDMAShare(name: name)
        share.serve()
        defer { share.finish() }
        let fs = RotorFSUnaryFileSystem()
        let probed = probe(fs, share.url)
        let (volume, error) = load(fs, share.url)
        check(
            volume != nil && error == nil,
            "the RDMA share named \(scalars) mounts: \(String(describing: error))")
        check(volume?.name.data == Data(name.utf8), "the volume is named \(scalars)")
        check(
            volume?.volumeID.isEqual(probed.containerID?.volumeIdentifier) == true,
            "the volume's identifier is the probed container's")
        check(
            share.requests == [brokerSocketPath(), share.laneSocket, share.metadataSocket]
                && share.intents == [.newMount, .readWrite, .readWrite],
            "the mount asks for its credential, then its lane's and its sibling's")
        for device in share.devices {
            check(
                device.selections.load(ordering: .sequentiallyConsistent) == 1
                    && device.proved.load(ordering: .sequentiallyConsistent),
                "each route's link is made on its device, selected and proved once")
        }
        check(share.peer.rootLookups == 1, "the mount stats the root once")
        check(unload(fs) == nil, "the RDMA share unloads")
        share.awaitSessionEnd()
    }
}

/// A lane or a metadata sibling the broker refuses ends the session with
/// the reader's error, which carries the broker's errno and text, before
/// anything after it runs; the connected primary is invalidated once, before
/// the reply.
private func rdmaSetupFailureTests() {
    for metadata in [false, true] {
        let share = RDMAShare()
        share.serve()
        defer { share.finish() }
        share.refused = [brokerSocketPath()]
        let refusal = brokerRefusal(share.connection)
        share.requests = []
        let refused = metadata ? share.metadataSocket : share.laneSocket
        share.refused = [refused]
        _ = takeInvalidations()
        let fs = RotorFSUnaryFileSystem()
        let invalidated = Box<[ObjectIdentifier]?>(nil)
        let (volume, error) = load(fs, share.url) { _, _ in
            invalidated.value = takeInvalidations()
        }
        check(volume == nil, "a refused \(metadata ? "sibling" : "lane") fails the mount")
        check(
            invalidated.value?.count == 1,
            "the primary is invalidated once before the reply")
        check(
            error?.domain == NSPOSIXErrorDomain && error?.code == Int(refusal.code)
                && error?.userInfo.keys.map({ $0 }) == [NSLocalizedDescriptionKey]
                && error?.localizedDescription == refusal.message,
            "the mount replies with the reader's error: \(String(describing: error))")
        check(
            share.requests.last == refused
                && share.requests.count == (metadata ? 3 : 2),
            "nothing after the refused step asks the broker")
        check(share.peer.rootLookups == 0, "the root is never asked for")
        share.awaitSessionEnd()
        share.refused = [brokerSocketPath()]
        let retry = load(fs, share.url)
        check(retry.volume == nil && isRefusal(retry.error, refusal), "a retry reaches the broker")
        check(unload(fs) == nil, "nothing was mounted")
        check(takeInvalidations().isEmpty, "the refused retry invalidates nothing")
    }
}

@main
private enum RotorFSFileSystemTests {
    static func main() {
        checkReplyGetters()
        keepReadWarmthOff()
        startBroker()
        installAgentLinks()
        let cases: [(String, () -> Void)] = [
            ("resourceBoundaryTests", resourceBoundaryTests),
            ("brokerSocketCheckTests", brokerSocketCheckTests),
            ("unrecognizedResourceTests", unrecognizedResourceTests),
            ("formatTests", formatTests),
            ("readOnlyIntentTests", readOnlyIntentTests),
            ("mountLifecycleTests", mountLifecycleTests),
            ("setupFailureTests", setupFailureTests),
            ("deferredUnloadTests", deferredUnloadTests),
            ("lifetimeTests", lifetimeTests),
            ("reentryTests", reentryTests),
            ("syntheticMountTests", syntheticMountTests),
            ("rdmaMountTests", rdmaMountTests),
            ("rdmaSetupFailureTests", rdmaSetupFailureTests),
        ]
        let selected = Set(CommandLine.arguments.dropFirst())
        let unknown = selected.subtracting(cases.map(\.0))
        check(unknown.isEmpty, "no case is named \(unknown.sorted())")
        for (name, run) in cases where selected.isEmpty || selected.contains(name) {
            autoreleasepool { run() }
        }
        checkReadWarmthStayedOff()
        removeTemporaryPaths()
        if selected.isEmpty {
            print(
                "RotorFSFileSystemTests passed: resources, probes, read-only intent, setup "
                    + "failures, the lifecycle's reservation and lifetimes, reentry, synthetic "
                    + "and RDMA mounts")
        } else {
            print("RotorFSFileSystemTests passed: \(selected.sorted().joined(separator: ", "))")
        }
    }
}
