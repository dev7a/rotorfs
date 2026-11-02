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
// exchange unanswered as the Agent's refusal does. The container goes when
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
    private let lock = NSLock()
    private var descriptor: Int32 = -1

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
/// that expects exactly one.
let resumeReports = Mutex<[Int]>([0, 0, 0, 0])

func totalResumeReports() -> Int {
    resumeReports.withLock { $0.reduce(0, +) }
}

func resumeReports(_ outcome: Int) -> Int {
    resumeReports.withLock { $0[outcome] }
}

private let currentSpy = Mutex<BrokerSpy?>(nil)
/// The handover requests the volumes made, by broker socket: the newest one
/// each, kept open as the Agent's broker keeps it, for a test to answer.
private let handoverNotices = Mutex<[String: Int32]>([:])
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
        if brokerHandled.wait(timeout: .now() + 10) != .success {
            fail("the broker handles a request within ten seconds")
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

/// The port every credential names, which no reader connects to.
private let brokerPort: UInt16 = 7001

/// The response a credential is on the wire: an RDMA credential names the
/// peer's address, a TCP one its host, as the broker's do.
func brokerResponse(_ credential: BrokerCredential) -> TLConnectionBrokerResponseWire {
    var wire = TLConnectionBrokerResponseWire()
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
        let sent = sendRecord(client, brokerResponse(credential))
        brokerHandled.signal()
        let channel = credential.takeControlDescriptor()
        if sent && channel >= 0 {
            relay(client, channel)
            return
        }
        if channel >= 0 { _ = Darwin.close(channel) }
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

/// Waits up to five seconds for a volume's handover request on `socket`,
/// and takes it.
func takeHandoverNotice(socket: String = brokerSocketPath()) -> Int32? {
    for _ in 0..<500 {
        if let notice = handoverNotices.withLock({ $0.removeValue(forKey: socket) }) {
            return notice
        }
        usleep(10_000)
    }
    return nil
}

/// Sends the handover notice on the request `notice`, which this takes, and
/// returns the volume's answer, or nil for none within ten seconds.
func handOver(_ notice: Int32) -> UInt32? {
    defer { _ = Darwin.close(notice) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    _ = setsockopt(
        notice, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var word = wire32(TLConnectionBrokerHandoverNotice)
    guard sendAll(notice, &word, MemoryLayout<UInt32>.size) else { return nil }
    var answer: UInt32 = 0
    guard receiveAll(notice, &answer, MemoryLayout<UInt32>.size) else { return nil }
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
