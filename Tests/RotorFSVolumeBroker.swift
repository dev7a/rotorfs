import Darwin
import Dispatch
import Foundation
import RotorFSCore
import Synchronization

// A credential broker in this process for the readers under test, which ask
// it themselves (CoreRust/src/broker.rs): a container in a mkdtemp directory
// with the broker's layout, <container>/b/<six letters or digits>/s per
// socket, whose broker root the readers are given as the extension's broker
// client spells it (`brokerRoot()`) and which the file system suite's App
// Group container lookup answers (`brokerContainer()`), and a thread
// accepting on each socket.
// This file defines connect and send, so the static linker binds this
// executable's calls to them, the reader's included: an exchange with one of
// these sockets runs alone, and the reader's request send returns only once
// the broker has handled it, so a report is counted before the reader goes
// on, as a broker's own answer would be. The executable's close calls
// `brokerClosed`, which releases an exchange the reader abandoned before its
// request. A credential request asks the installed responder: a credential is
// sent back and its control descriptor relayed to the reader's end of the
// exchange, as the broker relays a share; none is a refusal, which closes the
// exchange unanswered as the Agent's refusal does. An RDMA data lane's
// credential is the Agent's too: the broker attaches the lane to the Agent's
// link, hosted in this process (The Agent's links, below), names the lane's
// region and the link's ID in the response, and relays the lane's control
// channel through a relay bound to that attachment. The container goes when
// the suite ends.

/// The access a credential request asks for: a new mount's, or a standing
/// volume's read-only or read-write access.
enum BrokerIntent {
    case newMount, readOnly, readWrite
}

/// A credential a responder hands out: what the broker's response says, and
/// the control channel the broker relays to the reader's end of the
/// exchange, which this object owns until it is taken.
final class BrokerCredential: @unchecked Sendable {
    var shareName = ""
    var trustID = UUID()
    var shareID = UUID()
    var readWrite = false
    var initialTCP = false
    var rdmaDevice: String?
    var clientGID: Data?
    var serverGID: Data?
    var readLaneSockets: [String] = []
    var metadataSocket: String?
    /// The peer an RDMA lane's link goes to.
    var peer = AgentPeer()
    /// Whether an RDMA credential is a data lane's, which the broker
    /// attaches to the Agent's link. The metadata sibling's is not: it
    /// carries no cells and names no region.
    var dataLane = true
    /// The credential is a write lane's: the broker attaches it to its read
    /// lane's link as a writer, with no extent.
    var writeLane = false
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var attached: AgentFolder?

    /// The route of an RDMA data lane's credential, which the broker
    /// attaches; nil for any other.
    var attachedRoute: AgentRoute? {
        guard !initialTCP, dataLane, let rdmaDevice, let clientGID, let serverGID else {
            return nil
        }
        return AgentRoute(device: rdmaDevice, client: clientGID, server: serverGID)
    }

    /// The lane's place on the Agent's link, once the broker attached it.
    var folder: AgentFolder? {
        get { lock.withLock { attached } }
        set { lock.withLock { attached = newValue } }
    }

    /// Owns `descriptor` (-1 for none), closing the one held.
    func setControlDescriptor(_ descriptor: Int32) {
        let previous = lock.withLock {
            defer { self.descriptor = descriptor }
            return self.descriptor
        }
        if previous >= 0 { _ = Darwin.close(previous) }
    }

    /// Hands the descriptor over once; -1 after that.
    func takeControlDescriptor() -> Int32 {
        lock.withLock {
            defer { descriptor = -1 }
            return descriptor
        }
    }

    deinit {
        if descriptor >= 0 { _ = Darwin.close(descriptor) }
    }
}

/// What a credential request asks for, as the broker's responder sees it.
typealias BrokerResponder = @Sendable (
    _ socket: String, _ intent: BrokerIntent, _ connection: UUID, _ readerDescriptor: Int32
) -> BrokerCredential?

/// What the broker observes and answers, installed by a test and cleared
/// when it is done.
final class BrokerSpy: Sendable {
    /// Asserted against every request's connection when set.
    let connection: UUID?
    let responder: BrokerResponder?

    init(connection: UUID? = nil, responder: BrokerResponder? = nil) {
        self.connection = connection
        self.responder = responder
    }
}

/// Every resume report the readers made, by outcome. Installing a spy
/// clears them, so a test that expects none can say so as plainly as one
/// that expects exactly one. `resumeReported` signals as each report is
/// counted.
let resumeReports = Mutex<[Int]>([0, 0, 0, 0])
let resumeReported = DispatchSemaphore(value: 0)

func totalResumeReports() -> Int {
    resumeReports.withLock { $0.reduce(0, +) }
}

func resumeReports(_ outcome: Int) -> Int {
    resumeReports.withLock { $0[outcome] }
}

private let currentSpy = Mutex<BrokerSpy?>(nil)
/// The handover requests the volumes made, by broker socket: the newest one
/// each, kept open as the Agent's broker keeps it, for a test to answer, and
/// a signal as each one is kept.
private let handoverNotices = Mutex<[String: Int32]>([:])
private let handoverNoticed = DispatchSemaphore(value: 0)
/// The folder of the RDMA data lane each broker socket last attached.
private let socketFolders = Mutex<[String: AgentFolder]>([:])
private let container = Mutex<String?>(nil)
private let brokerSockets = Mutex<[String: String]>([:])

func installBrokerSpy(_ spy: BrokerSpy?) {
    resumeReports.withLock { $0 = [0, 0, 0, 0] }
    currentSpy.withLock { $0 = spy }
}

/// Installs `spy` for a step of a test that has its own, and returns that
/// one; the resume reports keep counting.
@discardableResult
func swapBrokerSpy(_ spy: BrokerSpy?) -> BrokerSpy? {
    currentSpy.withLock { current in
        defer { current = spy }
        return current
    }
}

// One exchange at a time: connect takes this, and the request's send, or a
// close before it, gives it back.
private let brokerExchange = DispatchSemaphore(value: 1)
private let brokerClient = Atomic<Int32>(-1)
private let brokerHandled = DispatchSemaphore(value: 0)

private func isBrokerAddress(_ address: UnsafePointer<sockaddr>?, _ length: socklen_t) -> Bool {
    guard let address, length >= socklen_t(MemoryLayout<sa_family_t>.size * 2),
        address.pointee.sa_family == sa_family_t(AF_UNIX),
        let root = container.withLock({ $0 })
    else { return false }
    let prefix = Array(root.utf8)
    return address.withMemoryRebound(to: sockaddr_un.self, capacity: 1) { unix in
        withUnsafeBytes(of: unix.pointee.sun_path) { path in
            path.count >= prefix.count && path.prefix(prefix.count).elementsEqual(prefix)
        }
    }
}

private typealias ConnectFunction = @convention(c) (
    Int32, UnsafePointer<sockaddr>?, socklen_t
) -> Int32
private let systemConnect = systemFunction("connect", as: ConnectFunction.self)

@_cdecl("connect")
func rotorFSVolumeTestConnect(
    _ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t
) -> Int32 {
    let broker = isBrokerAddress(address, length)
    if broker {
        brokerExchange.wait()
        brokerClient.store(descriptor, ordering: .sequentiallyConsistent)
    }
    let result = systemConnect(descriptor, address, length)
    if broker && result != 0 {
        let saved = errno
        brokerClient.store(-1, ordering: .sequentiallyConsistent)
        brokerExchange.signal()
        errno = saved
    }
    return result
}

private typealias SendFunction = @convention(c) (Int32, UnsafeRawPointer?, Int, Int32) -> Int
private let systemSend = systemFunction("send", as: SendFunction.self)

@_cdecl("send")
func rotorFSVolumeTestSend(
    _ descriptor: Int32, _ bytes: UnsafeRawPointer?, _ length: Int, _ flags: Int32
) -> Int {
    let result = systemSend(descriptor, bytes, length, flags)
    if descriptor >= 0 && result == length
        && brokerClient.load(ordering: .sequentiallyConsistent) == descriptor
    {
        let saved = errno
        if brokerHandled.wait(timeout: .now() + .seconds(hangGuardSeconds)) != .success {
            fail("the broker handles a request (no answer in \(hangGuardSeconds) seconds)")
        }
        brokerClient.store(-1, ordering: .sequentiallyConsistent)
        brokerExchange.signal()
        errno = saved
    }
    return result
}

/// An exchange the reader abandoned before its request, which the
/// executable's close reports.
func brokerClosed(_ descriptor: Int32) {
    guard descriptor >= 0 else { return }
    if brokerClient.compareExchange(
        expected: descriptor, desired: -1, ordering: .sequentiallyConsistent
    ).exchanged {
        brokerExchange.signal()
    }
}

/// The port every credential names, which no reader connects to, and every
/// link hello's channel.
let brokerPort: UInt16 = 7001

/// The response a credential is on the wire: an RDMA credential names the
/// peer's address, a TCP one its host, as the broker's do, and an RDMA data
/// lane's names `region`, the lane's region and the ID of the Agent's link.
func brokerResponse(_ credential: BrokerCredential, region: RotorFSReaderRegion? = nil)
    -> TLConnectionBrokerResponseWire
{
    var wire = TLConnectionBrokerResponseWire()
    if let region {
        fill(&wire.regionName, with: bytes(of: region.name))
        wire.regionBytes = region.bytes.bigEndian
        wire.linkID = region.link
    }
    wire.magic = wire32(TLConnectionBrokerResponseMagic)
    wire.version = wire32(TLConnectionBrokerProtocolVersion)
    wire.flags = wire32(
        (credential.readWrite ? TLConnectionBrokerFlagReadWrite : 0)
            | (credential.initialTCP ? TLConnectionBrokerFlagInitialTCP : 0))
    wire.port = brokerPort.bigEndian
    wire.readLaneCount = wire32(credential.readLaneSockets.count + 1)
    func text<Field>(_ field: inout Field, _ value: String?) -> Int {
        let bytes = Array((value ?? "").utf8.prefix(MemoryLayout<Field>.size))
        fill(&field, with: bytes)
        return bytes.count
    }
    wire.addressLength = UInt16(text(&wire.address, credential.initialTCP ? nil : "127.0.0.1"))
        .bigEndian
    wire.fallbackHostLength = UInt16(
        text(&wire.fallbackHost, credential.initialTCP ? "peer.local" : nil)
    ).bigEndian
    wire.deviceNameLength = UInt16(text(&wire.deviceName, credential.rdmaDevice)).bigEndian
    wire.shareNameLength = wire32(text(&wire.shareName, credential.shareName))
    fill(&wire.trustID, with: bytes(of: credential.trustID))
    fill(&wire.shareID, with: bytes(of: credential.shareID))
    if let gid = credential.clientGID { fill(&wire.clientGID, with: gid.prefix(16)) }
    if let gid = credential.serverGID { fill(&wire.serverGID, with: gid.prefix(16)) }
    let socketBytes = Int(TLConnectionBrokerSocketPathBytes)
    withUnsafeMutableBytes(of: &wire.readLaneSockets) { lanes in
        for (lane, socket) in credential.readLaneSockets.prefix(
            Int(TLConnectionBrokerMaximumReadLanes) - 1
        ).enumerated() {
            let path = Array(socket.utf8.prefix(socketBytes - 1))
            lanes.baseAddress!.advanced(by: lane * socketBytes).copyMemory(
                from: path, byteCount: path.count)
        }
    }
    if let socket = credential.metadataSocket {
        fill(&wire.metadataSocket, with: Array(socket.utf8.prefix(socketBytes - 1)))
    }
    return wire
}

/// Copies each way between the reader's end of an exchange and a
/// credential's channel until both ways end; an end shuts the other side's
/// sending down.
private func relay(_ reader: Int32, _ channel: Int32) {
    var yes: Int32 = 1
    for descriptor in [reader, channel] {
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
    Thread.detachNewThread {
        var ends = [
            pollfd(fd: reader, events: Int16(POLLIN), revents: 0),
            pollfd(fd: channel, events: Int16(POLLIN), revents: 0),
        ]
        let peers = [channel, reader]
        var buffer = [UInt8](repeating: 0, count: 65536)
        while ends[0].fd >= 0 || ends[1].fd >= 0 {
            if Darwin.poll(&ends, 2, -1) < 0 {
                if errno == EINTR { continue }
                break
            }
            for side in 0..<2 where ends[side].fd >= 0 && ends[side].revents != 0 {
                let count = buffer.withUnsafeMutableBytes {
                    recv(ends[side].fd, $0.baseAddress, $0.count, 0)
                }
                if count < 0 && errno == EINTR { continue }
                if count <= 0 || !buffer.withUnsafeBytes({ sendAll(peers[side], $0.baseAddress, count) }) {
                    _ = shutdown(peers[side], SHUT_WR)
                    ends[side].fd = -1
                }
            }
        }
        _ = Darwin.close(reader)
        _ = Darwin.close(channel)
    }
}

private func handle(_ client: Int32, socket: String) {
    var request = TLConnectionBrokerResumeReportWire()
    let requestBytes = MemoryLayout<TLConnectionBrokerRequestWire>.size
    // A reader's request send returns only once it was handled, so a
    // connection that ends before its request is one the reader abandoned:
    // no send waits on it.
    let received = withUnsafeMutableBytes(of: &request) {
        receiveAll(client, $0.baseAddress, requestBytes)
    }
    guard received else {
        _ = Darwin.close(client)
        return
    }
    let magic = host32(request.magic)
    check(host32(request.version) == UInt32(TLConnectionBrokerProtocolVersion), "broker request version")
    let connection = withUnsafeBytes(of: request.connectionID) { UUID(uuid: $0.load(as: uuid_t.self)) }
    let spy = currentSpy.withLock { $0 }
    if let expected = spy?.connection {
        check(connection == expected, "the broker request names the reader's connection")
    }
    if magic == UInt32(TLConnectionBrokerHandoverNoticeMagic) {
        // Kept, as the Agent's broker keeps it, and answered only by a
        // test's handover.
        let previous = handoverNotices.withLock { notices in
            defer { notices[socket] = client }
            return notices[socket]
        }
        if let previous { _ = Darwin.close(previous) }
        handoverNoticed.signal()
        brokerHandled.signal()
        return
    }
    if magic == UInt32(TLConnectionBrokerResumeReportMagic) {
        let outcomeReceived = withUnsafeMutableBytes(of: &request) {
            receiveAll(client, $0.baseAddress! + requestBytes, MemoryLayout<UInt32>.size)
        }
        check(outcomeReceived, "the resume report's outcome")
        let outcome = Int(host32(request.outcome))
        check(outcome < 4, "a known resume outcome")
        resumeReports.withLock { $0[outcome] += 1 }
        resumeReported.signal()
    } else if magic != UInt32(TLConnectionBrokerTerminalMagic) {
        let intent: BrokerIntent =
            magic == UInt32(TLConnectionBrokerReadWriteIntentMagic) ? .readWrite
            : magic == UInt32(TLConnectionBrokerReadOnlyIntentMagic) ? .readOnly : .newMount
        guard
            let credential = spy?.responder?(
                socket, intent, connection, brokerClient.load(ordering: .sequentiallyConsistent))
        else {
            // A refusal takes the request and closes, as the Agent's does:
            // the reader reads no response.
            brokerHandled.signal()
            _ = Darwin.close(client)
            return
        }
        // An RDMA data lane gets its place on the Agent's link, and its
        // region, before its credential is written. An attach that is
        // refused fails the lane's connection, as the Agent's does: the
        // exchange closes unanswered.
        var folder: AgentFolder?
        if let route = credential.attachedRoute {
            // The lane this one replaces at its socket leaves the link
            // first, as the Agent's broker stops a relay before it attaches
            // again: the new lane is not handed a link its last channel is
            // about to retire.
            socketFolders.withLock { $0.removeValue(forKey: socket) }?.detach()
            switch AgentFolder.attach(
                peer: credential.peer, route: route, trust: credential.trustID,
                share: credential.shareID, writes: credential.writeLane)
            {
            case .success(let attached):
                folder = attached
                credential.folder = attached
                socketFolders.withLock { $0[socket] = attached }
            case .failure:
                brokerHandled.signal()
                _ = Darwin.close(client)
                return
            }
        }
        let sent = sendRecord(client, brokerResponse(credential, region: folder?.region))
        brokerHandled.signal()
        let channel = credential.takeControlDescriptor()
        if sent && channel >= 0 {
            if let folder {
                folder.relay(local: client, remote: channel)
            } else {
                relay(client, channel)
            }
            return
        }
        if channel >= 0 { _ = Darwin.close(channel) }
        // A lane whose credential went nowhere, or has no channel, binds
        // nothing: its place on the link goes when its exchange does.
        defer { folder?.detach() }
        // A channelless credential holds its exchange until the reader lets
        // it go.
        var byte: UInt8 = 0
        while recv(client, &byte, 1, 0) > 0 {}
        _ = Darwin.close(client)
        return
    }
    _ = Darwin.close(client)
    brokerHandled.signal()
}

/// Waits for a volume's handover request on `socket`, and takes it: nil
/// once the hang guard runs out.
func takeHandoverNotice(socket: String = brokerSocketPath()) -> Int32? {
    let deadline = DispatchTime.now() + .seconds(hangGuardSeconds)
    while true {
        if let notice = handoverNotices.withLock({ $0.removeValue(forKey: socket) }) {
            return notice
        }
        if handoverNoticed.wait(timeout: deadline) == .timedOut { return nil }
    }
}

/// Sends the handover notice on the request `notice`, which this takes, and
/// returns the volume's answer, or nil when the volume ends the request
/// unanswered. The volume answers once its drain ends or gives up, so a
/// receive the hang guard ends fails the case.
func handOver(_ notice: Int32, file: StaticString = #fileID, line: UInt = #line) -> UInt32? {
    defer { _ = Darwin.close(notice) }
    var timeout = timeval(tv_sec: hangGuardSeconds, tv_usec: 0)
    _ = setsockopt(
        notice, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var word = wire32(TLConnectionBrokerHandoverNotice)
    guard sendAll(notice, &word, MemoryLayout<UInt32>.size) else { return nil }
    var answer: UInt32 = 0
    var done = 0
    while done < MemoryLayout<UInt32>.size {
        let received = withUnsafeMutableBytes(of: &answer) {
            recv(notice, $0.baseAddress! + done, $0.count - done, 0)
        }
        if received < 0 && errno == EINTR { continue }
        check(
            !(received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)),
            "the volume answers the handover notice (no answer in \(hangGuardSeconds) seconds)",
            file: file, line: line)
        if received <= 0 { return nil }
        done += received
    }
    return host32(answer)
}

/// The broker socket named `name`, six letters or digits, bound and served
/// on first use.
func brokerSocket(named name: String) -> String {
    check(name.utf8.count == 6, "a broker socket name is six letters or digits")
    return brokerSockets.withLock { sockets in
        if let existing = sockets[name] { return existing }
        guard let root = container.withLock({ $0 }) else { fail("the broker is started") }
        let directory = "\(root)/b/\(name)"
        check(mkdir(directory, 0o700) == 0, "broker socket directory")
        let path = "\(directory)/s"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        check(listener >= 0, "broker listener")
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        check(pathBytes.count < MemoryLayout.size(ofValue: address.sun_path), "broker socket path fits")
        fill(&address.sun_path, with: pathBytes)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        check(bound == 0, "broker socket binds")
        check(chmod(path, 0o600) == 0 && listen(listener, 16) == 0, "broker socket listens")
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                autoreleasepool { handle(client, socket: path) }
            }
        }
        sockets[name] = path
        return path
    }
}

/// The readers' own broker socket.
func brokerSocketPath() -> String { brokerSocket(named: "BROKER") }

/// Creates the container.
func startBroker() {
    let root = makeTemporaryDirectory("rotorfs-broker")
    check(mkdir("\(root)/b", 0o700) == 0, "broker root")
    container.withLock { $0 = root }
}

/// The container, as the App Group's container is found.
func brokerContainer() -> URL {
    guard let root = container.withLock({ $0 }) else { fail("the broker is started") }
    return URL(fileURLWithPath: root, isDirectory: true)
}

/// The container's broker root, as the mount hands it to its reader.
func brokerRoot() -> Data? {
    RotorFSBrokerClient.root(of: brokerContainer())
}

// MARK: - The Agent's links

// The Agent's part of an RDMA data lane, hosted in this process through the
// core's C interface as the Agent's Swift hosts it
// (Product/TLProductCore.swift, TLCredentialBroker): `AgentFolder.attach` is
// the Agent's attach of one lane (RotorFSLinkAttach), which ensures the link
// to the lane's peer over its route and makes the lane's region, and
// `AgentFolder.relay` is the Agent's relay of the lane's control channel
// (RotorFSRelayCreateBound), which binds the folder as the server's config
// passes and detaches it when the relay ends (RotorFSLinkDetach). When a link
// has to be made the core calls back for a channel to the peer's share
// server: the suites whose transports run over made-up verbs install what
// opens it (`installLinkDial`), and a suite that installs nothing makes no
// link.

/// A peer Mac as the Agent's links know one: the fingerprint of the
/// certificate its TLS sessions present. A case's lanes go to a peer of
/// their own unless it names one, so one case's links are no other case's.
struct AgentPeer: Sendable, Equatable {
    let fingerprint: String

    private static let next = Atomic<UInt32>(1)

    init() {
        let number = Self.next.add(1, ordering: .sequentiallyConsistent).oldValue
        fingerprint = String(repeating: "0", count: 56) + String(format: "%08x", number)
    }
}

/// The route of an RDMA lane and of the link it attaches to: this Mac's RDMA
/// device and the two GIDs.
struct AgentRoute: Sendable, Equatable {
    var device: String
    var client: Data
    var server: Data
}

/// What a link hello's channel is opened for: the link's peer and route and
/// the share whose port the hello goes to.
struct AgentLinkCall: Sendable {
    let peer: AgentPeer
    let route: AgentRoute
    let trust: UUID
    let share: UUID
}

/// Opens a link hello's channel: the Agent's end of a socket whose other end
/// a share server answers, plainly, as past TLS, or nil with an errno. The
/// core calls it only when a link has to be made, on the thread that then
/// creates the link's queue pair.
typealias AgentLinkDial = @Sendable (AgentLinkCall) -> Int32?

private let linkDial = Mutex<AgentLinkDial?>(nil)

/// Installs what opens a link hello's channel.
func installLinkDial(_ dial: AgentLinkDial?) {
    linkDial.withLock { $0 = dial }
}

/// A link hello's channel as the host retains it for the core: one end of a
/// socket pair, and the fingerprint its TLS peer would present.
private final class LinkChannel: @unchecked Sendable {
    let descriptor: Int32
    let fingerprint: [UInt8]

    init(_ descriptor: Int32, fingerprint: String) {
        self.descriptor = descriptor
        self.fingerprint = Array(fingerprint.utf8)
    }

    deinit { _ = Darwin.close(descriptor) }

    static func borrow<Result>(
        _ channel: UnsafeMutableRawPointer?, _ body: (LinkChannel) -> Result
    ) -> Result {
        Unmanaged<LinkChannel>.fromOpaque(channel!)._withUnsafeGuaranteedRef(body)
    }

    /// 1 when bytes or the end can be read within `timeout` milliseconds, 0
    /// when not, or a negated errno.
    func readable(_ timeout: Int32) -> Int32 {
        var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let ready = Darwin.poll(&pending, 1, timeout)
            if ready < 0 && errno == EINTR { continue }
            return ready < 0 ? -errno : (ready > 0 ? 1 : 0)
        }
    }
}

/// The channel table over `LinkChannel` (RotorFSChannelIO).
private let linkChannelIO = RotorFSChannelIO(
    read: { channel, bytes, length, timeout in
        LinkChannel.borrow(channel) { channel in
            let ready = channel.readable(timeout)
            if ready <= 0 { return Int(ready) }
            let count = recv(channel.descriptor, bytes, length, 0)
            // The end of the channel is no timeout.
            return count > 0 ? count : -Int(count == 0 ? ECONNRESET : errno)
        }
    },
    write: { channel, bytes, length, _ in
        LinkChannel.borrow(channel) { sendAll($0.descriptor, bytes, length) ? 0 : EPIPE }
    },
    finish: { _, _ in 0 },
    waitReadable: { channel, timeout in LinkChannel.borrow(channel) { $0.readable(timeout) } },
    peerClosed: { _ in 0 },
    cancel: { channel in
        LinkChannel.borrow(channel) { _ = shutdown($0.descriptor, SHUT_RDWR) }
    },
    retain: { channel in
        guard let channel else { return nil }
        _ = Unmanaged<LinkChannel>.fromOpaque(channel).retain()
        return channel
    },
    release: { channel in
        guard let channel else { return }
        Unmanaged<LinkChannel>.fromOpaque(channel).release()
    },
    linkClass: { _ in
        let name: StaticString = "thunderbolt"
        return UnsafeRawPointer(name.utf8Start).assumingMemoryBound(to: CChar.self)
    },
    peerFingerprint: { channel, text in
        LinkChannel.borrow(channel) { channel in
            channel.fingerprint.withUnsafeBufferPointer {
                _ = memcpy(text, $0.baseAddress, $0.count)
            }
            text![channel.fingerprint.count] = 0
            return 0
        }
    },
    peerCertificate: { _, _, _ in ENOTSUP },
    arrivalInterface: { _, _ in ENOTSUP })

/// One attach, for its connect: what its link hello's channel is opened
/// for, and whether the core asked for the channel.
private struct Attach {
    let call: AgentLinkCall
    var dialed = false
}

/// The connect of an attach's configuration: `context` is the attach.
private func linkConnect(
    _ context: UnsafeMutableRawPointer?, _ address: UnsafePointer<CChar>?, _ port: UInt16,
    _ fingerprint: UnsafePointer<CChar>?, _ timeout: Int32, _ error: UnsafeMutablePointer<Int32>?
) -> UnsafeMutableRawPointer? {
    let attach = context!.assumingMemoryBound(to: Attach.self)
    let call = attach.pointee.call
    check(!attach.pointee.dialed, "an attach opens at most one channel")
    attach.pointee.dialed = true
    check(
        String(cString: fingerprint!) == call.peer.fingerprint && port == brokerPort,
        "a link hello's channel is pinned to the link's peer, at the share's port")
    guard let dial = linkDial.withLock({ $0 }), let descriptor = dial(call) else {
        error?.pointee = ECONNREFUSED
        return nil
    }
    error?.pointee = 0
    return Unmanaged.passRetained(
        LinkChannel(descriptor, fingerprint: call.peer.fingerprint)
    ).toOpaque()
}

/// The remote of a folder's relay as the host retains it: the Agent's end of
/// the channel to the share server.
private final class RelayRemote: @unchecked Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { _ = Darwin.close(descriptor) }

    static func borrow<Result>(
        _ remote: UnsafeMutableRawPointer?, _ body: (RelayRemote) -> Result
    ) -> Result {
        Unmanaged<RelayRemote>.fromOpaque(remote!)._withUnsafeGuaranteedRef(body)
    }
}

private let relayRemoteIO = RotorFSRelayIO(
    writeRemote: { remote, bytes, length in
        RelayRemote.borrow(remote) { sendAll($0.descriptor, bytes, length) }
    },
    readRemote: { remote, relay, consume in
        RelayRemote.borrow(remote) { remote in
            var buffer = [UInt8](repeating: 0, count: 16384)
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    recv(remote.descriptor, $0.baseAddress, $0.count, 0)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return 0 }
                return buffer.withUnsafeBytes { consume!(relay, $0.baseAddress, count) } ? 1 : -1
            }
        }
    },
    cancelRemote: { remote in
        RelayRemote.borrow(remote) { _ = shutdown($0.descriptor, SHUT_RDWR) }
    },
    releaseRemote: { remote in Unmanaged<RelayRemote>.fromOpaque(remote!).release() })

/// One folder's lane as the Agent holds it: its attachment to a link, with
/// its region. The last reference lets the folder go, if nothing did before.
final class AgentFolder: @unchecked Sendable {
    /// The folder's region and its link's ID, as its credential names them.
    let region: RotorFSReaderRegion
    /// Whether this folder's attach opened a link hello's channel: it made
    /// its link.
    let madeLink: Bool
    private let name: String
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private let ended = DispatchSemaphore(value: 0)

    private static let nextName = Atomic<UInt32>(1)

    private init(_ attachment: RotorFSLinkAttachment, name: String, madeLink: Bool) {
        var region = RotorFSReaderRegion()
        fill(&region.name, with: name.utf8)
        region.bytes = attachment.regionBytes
        region.link = attachment.linkID
        self.region = region
        self.name = name
        self.madeLink = madeLink
        handle = attachment.folder
    }

    deinit { detach() }

    /// Attaches a folder of `share` under `trust` to the link to `peer` over
    /// `route`, as the Agent does for a lane's credential: the folder, or
    /// the errno of a refused attach. With `writes` the folder is a write
    /// lane's, on the link its read lane made (RotorFSLinkAttachWriter).
    static func attach(
        peer: AgentPeer, route: AgentRoute, trust: UUID, share: UUID, writes: Bool = false
    ) -> Result<AgentFolder, POSIXError> {
        check(
            route.client.count == 16 && route.server.count == 16, "a lane's route has its GIDs")
        let number = nextName.add(1, ordering: .sequentiallyConsistent).oldValue
        let name = "/rfs.t\(getpid()).\(number)"
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before the attach makes the region.
        _ = name.withCString { shm_unlink($0) }
        var attach = Attach(
            call: AgentLinkCall(peer: peer, route: route, trust: trust, share: share))
        var attachment = RotorFSLinkAttachment()
        var stop: Int32 = 0
        let code = withUnsafeMutablePointer(to: &attach) { call in
            withUnsafeMutablePointer(to: &stop) { stop in
                withUnsafePointer(to: linkChannelIO) { io in
                    route.device.withCString { device in
                        peer.fingerprint.withCString { fingerprint in
                            name.withCString { regionName in
                                "127.0.0.1".withCString { address in
                                    var config = RotorFSLinkConfig()
                                    config.address = address
                                    config.port = brokerPort
                                    config.device = device
                                    config.peerFingerprint = fingerprint
                                    fill(&config.localGID, with: route.client)
                                    fill(&config.remoteGID, with: route.server)
                                    fill(&config.trust, with: bytes(of: trust))
                                    fill(&config.share, with: bytes(of: share))
                                    config.regionName = regionName
                                    config.channelIO = io
                                    config.context = UnsafeMutableRawPointer(call)
                                    config.connect = linkConnect
                                    config.stop = OpaquePointer(stop)
                                    return writes
                                        ? RotorFSLinkAttachWriter(&config, &attachment)
                                        : RotorFSLinkAttach(&config, &attachment)
                                }
                            }
                        }
                    }
                }
            }
        }
        guard code == 0 else {
            check(
                attachment.folder == nil && attachment.regionBytes == 0,
                "a refused attach hands out nothing")
            return .failure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
        }
        check(attachment.folder != nil && attachment.regionBytes != 0, "an attach's folder")
        return .success(AgentFolder(attachment, name: name, madeLink: attach.dialed))
    }

    /// Whether the region's name names no shared memory object, asked of a
    /// folder that was let go: unlinking a name that is gone fails with
    /// ENOENT.
    var nameIsGone: Bool {
        name.withCString { shm_unlink($0) } != 0 && errno == ENOENT
    }

    /// Lets the folder go, as the Agent does when its relay ends, unless it
    /// already went: whether this call did.
    @discardableResult
    func detach() -> Bool {
        let taken = lock.withLock { () -> OpaquePointer? in
            defer { handle = nil }
            return handle
        }
        if let taken { RotorFSLinkDetach(taken) }
        return taken != nil
    }

    /// The Agent's relay of the lane's control channel, bound to the folder:
    /// `local` is the Agent's end of the socket the reader holds and
    /// `remote` its end of the channel to the share server, and the relay
    /// takes both. It runs until either side ends; the folder is then
    /// detached.
    func relay(local: Int32, remote: Int32) {
        var io = relayRemoteIO
        let retained = Unmanaged.passRetained(RelayRemote(remote))
        let relay = lock.withLock {
            RotorFSRelayCreateBound(local, retained.toOpaque(), &io, handle)
        }
        guard let relay else { fail("the folder's relay is created") }
        let core = UncheckedPointer(relay)
        Thread.detachNewThread { [self] in
            let pumps = DispatchGroup()
            for upload in [true, false] {
                pumps.enter()
                Thread.detachNewThread {
                    // A pump that ends stops the other.
                    RotorFSRelayPump(core.pointer, upload)
                    RotorFSRelayCancel(core.pointer)
                    pumps.leave()
                }
            }
            pumps.wait()
            // The relay closes the local socket, which it took.
            RotorFSRelayDestroy(core.pointer)
            detach()
            ended.signal()
        }
    }

    /// Waits for the folder's relay to end and the folder to be detached.
    func awaitReleased(file: StaticString = #fileID, line: UInt = #line) {
        awaitSignal(
            ended, "the folder's relay ended and the folder was detached", file: file, line: line)
        // It stays ended for the next that asks.
        ended.signal()
        check(lock.withLock { handle == nil }, "a released folder is detached", file: file, line: line)
    }
}

/// A pointer a thread hands another.
struct UncheckedPointer: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
}
