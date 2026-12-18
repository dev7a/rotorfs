import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The fixtures the volume concurrency cases share: readers whose sessions
// this executable serves on socket pairs and whose RDMA lanes, connected
// through the production handshake, attach to the Agent's link, which the
// Agent's part of this executable (RotorFSVolumeBroker.swift) makes over
// made-up verbs (RotorFSVolumeVerbs.swift), the servers of the Agent's link
// hellos, of RDMA lanes and of metadata siblings, which the file system
// suite's RDMA mounts meet too, the gate that
// holds each lane's DMA, the volume's own state lock replaced by one that
// reports its waits, the file oracle and the caller's buffers, and the
// two-lane volume most cases run over.

// MARK: - Counters and weak references

/// A count several threads add to.
final class Counter: Sendable {
    private let value = Atomic<Int>(0)

    @discardableResult
    func add(_ amount: Int = 1) -> Int {
        value.add(amount, ordering: .sequentiallyConsistent).oldValue
    }

    var count: Int { value.load(ordering: .sequentiallyConsistent) }
}

/// A weak reference several closures share.
final class Weak<Object: AnyObject>: @unchecked Sendable {
    weak var object: Object?
    init(_ object: Object?) { self.object = object }
}

nonisolated(unsafe) private var lifetimeKey: UInt8 = 0

/// Signals `retired` once its owner is gone.
private final class Lifetime: NSObject {
    let retired: DispatchSemaphore
    init(_ retired: DispatchSemaphore) { self.retired = retired }
    deinit { retired.signal() }
}

/// Signals `retired` once `object` is gone.
func watchLifetime(_ object: AnyObject, _ retired: DispatchSemaphore) {
    objc_setAssociatedObject(
        object, &lifetimeKey, Lifetime(retired), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
}

// MARK: - Wire records

func uuid(_ bytes: uuid_t) -> UUID { UUID(uuid: bytes) }

/// A response record that answers `request`.
func response(for request: TLShareRequestWire) -> TLShareResponseWire {
    var response = TLShareResponseWire()
    response.magic = wire32(TLShareResponseMagic)
    response.version = wire32(TLShareProtocolVersion)
    response.requestID = request.requestID
    response.generation = wire64(2)
    return response
}

/// An RDMA lane rings before a REQUEST it sends after an idle pause, with no
/// other request open: a bare request with a fresh ID, no body and no reply.
/// A share peer consumes it; cases treat it as noise between the requests
/// they check.
func checkDoorbell(_ request: TLShareRequestWire, file: StaticString = #fileID, line: UInt = #line)
{
    var bare = TLShareRequestWire()
    bare.magic = request.magic
    bare.version = request.version
    bare.operation = request.operation
    bare.requestID = request.requestID
    check(
        host32(request.magic) == UInt32(TLShareRequestMagic)
            && host32(request.version) == UInt32(TLShareProtocolVersion)
            && host32(request.operation) == TLShareOperationDoorbell.rawValue
            && request.requestID != 0 && bytes(of: request) == bytes(of: bare),
        "a doorbell is a bare request", file: file, line: line)
}

/// Consumes whole doorbells the client left unread on this peer.
func consumeDoorbells(_ descriptor: Int32) {
    while true {
        var request = TLShareRequestWire()
        let size = MemoryLayout<TLShareRequestWire>.size
        let peeked = withUnsafeMutableBytes(of: &request) {
            recv(descriptor, $0.baseAddress, size, MSG_PEEK | MSG_DONTWAIT)
        }
        if peeked < size || host32(request.operation) != TLShareOperationDoorbell.rawValue {
            return
        }
        let taken = withUnsafeMutableBytes(of: &request) {
            recv(descriptor, $0.baseAddress, size, MSG_DONTWAIT)
        }
        check(taken == size, "a whole doorbell")
        checkDoorbell(request)
    }
}

/// Waits for the peer's end of a channel, rather than demanding it on the
/// first look. The session marks itself failed and reports before its
/// cleanup closes the channel, so a case that watched either of those can
/// arrive here while the teardown still runs. The wait is poll(2)'s on the
/// descriptor, which its end or its next bytes wake. A peer that never
/// closes fails once the hang guard runs out, and anything but an empty
/// channel (or doorbells) fails at once.
func checkPeerClosed(_ descriptor: Int32, file: StaticString = #fileID, line: UInt = #line) {
    let deadline = DispatchTime.now() + .seconds(hangGuardSeconds)
    while true {
        consumeDoorbells(descriptor)
        var byte: UInt8 = 0
        errno = 0
        let peeked = recv(descriptor, &byte, 1, MSG_DONTWAIT)
        if peeked == 0 { return }
        check(
            peeked == -1 && (errno == EAGAIN || errno == EWOULDBLOCK),
            "the channel holds nothing before its end", file: file, line: line)
        let now = DispatchTime.now()
        check(
            now < deadline,
            "the peer end of the share control channel closes (not in \(hangGuardSeconds) seconds)",
            file: file, line: line)
        var watched = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
        let ready = poll(&watched, 1, Int32(remaining))
        check(ready >= 0 || errno == EINTR, "poll the channel: errno \(errno)", file: file, line: line)
    }
}

func discardBytes(_ descriptor: Int32, _ count: Int) {
    check(receiveBytes(descriptor, count) != nil, "the request's paths")
}

/// The next request that is not a doorbell; nil at the channel's end.
func nextRequest(_ descriptor: Int32) -> TLShareRequestWire? {
    while true {
        var request = TLShareRequestWire()
        guard receiveRecord(descriptor, &request) else { return nil }
        if host32(request.operation) != TLShareOperationDoorbell.rawValue { return request }
        checkDoorbell(request)
    }
}

/// The next request, which must be `operation`, with its paths read.
func readRequest(
    _ descriptor: Int32, _ operation: TLShareOperation, file: StaticString = #fileID,
    line: UInt = #line
) -> TLShareRequestWire {
    guard let request = nextRequest(descriptor) else {
        fail("the client sends its request", file: file, line: line)
    }
    let pathLength = Int(host32(request.pathLength))
    let secondLength = Int(host32(request.secondPathLength))
    check(
        host32(request.magic) == UInt32(TLShareRequestMagic)
            && host32(request.version) == UInt32(TLShareProtocolVersion)
            && host32(request.operation) == operation.rawValue
            && pathLength <= TLShareMaximumPathBytes && secondLength <= TLShareMaximumPathBytes,
        "the client's \(operation.rawValue) request", file: file, line: line)
    discardBytes(descriptor, pathLength)
    discardBytes(descriptor, secondLength)
    return request
}

/// A share's configuration as its server answers a hello, naming the share
/// `name`'s UTF-8. A granted RDMA lane's names its `channel` on the link
/// `link`, the cell's length and the receives each end keeps posted; any
/// other names the frames TCP carries, and no channel or link.
func shareConfig(
    trust: UUID, share: UUID, status: Int32 = 0, transport: TLShareTransport = TLShareTransportTCP,
    readWrite: Bool = true, name: Data = Data("Test".utf8), channel: UInt32 = 0,
    link: [UInt8] = []
) -> TLShareConfigWire {
    var config = TLShareConfigWire()
    config.magic = wire32(TLShareConfigMagic)
    config.version = wire32(TLShareProtocolVersion)
    config.status = wire32(status)
    config.grantedFlags = wire32(status == 0 && readWrite ? TLShareFlagReadWrite : 0)
    let lane = status == 0 && transport.rawValue == TLShareTransportRDMA.rawValue
    config.slotBytes = wire32(lane ? TLShareCellBytes : TLShareSlotBytes)
    config.depth = wire32(lane ? TLShareCellReceiveDepth : TLShareDepth)
    config.maximumRetries = wire32(TLShareMaximumRetries)
    config.ackEveryBatches = wire32(TLShareAckEveryBatches)
    config.nameLength = wire32(name.count)
    config.selectedTransport = transport.rawValue.bigEndian
    if lane {
        config.channel = wire32(channel)
        fill(&config.linkID, with: link)
    }
    fill(&config.shareName, with: name)
    fill(&config.trustID, with: bytes(of: trust))
    fill(&config.shareID, with: bytes(of: share))
    if status == 0 {
        fill(&config.sessionID, with: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)))
        fill(
            &config.sessionSecret,
            with: [UInt8](repeating: 0x42, count: Int(TLShareSessionSecretBytes)))
    }
    return config
}

/// Serves a reader's hello, which must ask for `expectedFlags`, with
/// `config`; the signal comes once the configuration went.
func serveConfig(
    _ descriptor: Int32, expectedFlags: UInt32, trust: UUID, share: UUID, config: TLShareConfigWire
) -> DispatchSemaphore {
    let served = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        var hello = TLShareHelloWire()
        check(receiveRecord(descriptor, &hello), "the reader's hello")
        check(
            host32(hello.magic) == UInt32(TLShareHelloMagic)
                && host32(hello.version) == UInt32(TLShareProtocolVersion)
                && host32(hello.requestedFlags) == expectedFlags,
            "the hello's flags")
        let tcp = expectedFlags & UInt32(TLShareFlagBulkTCP) != 0
        let zero = [UInt8](repeating: 0, count: Int(TLShareGIDBytes))
        check(
            bytes(of: hello.clientGID) == (tcp ? zero : Array(clientGID))
                && bytes(of: hello.serverGID) == (tcp ? zero : Array(serverGID)),
            "the hello's route")
        check(
            bytes(of: hello.trustID) == bytes(of: trust)
                && bytes(of: hello.shareID) == bytes(of: share),
            "the hello's share")
        // Only a lane that attaches names a link, and this serves none.
        check(bytes(of: hello.linkID).allSatisfy { $0 == 0 }, "the hello names no link")
        if expectedFlags & UInt32(TLShareFlagResume) != 0 {
            check(
                bytes(of: hello.sessionID) == bytes(of: config.sessionID)
                    && bytes(of: hello.sessionSecret) == bytes(of: config.sessionSecret),
                "a resume names its session")
        } else {
            check(
                bytes(of: hello.sessionID).allSatisfy { $0 == 0 }
                    && bytes(of: hello.sessionSecret).allSatisfy { $0 == 0 },
                "a new session names none")
        }
        check(sendRecord(descriptor, config), "the configuration reaches the reader")
        served.signal()
    }
    return served
}

/// A metadata sibling's server side of its handshake: the sibling's hello
/// with its primary's session, then its configuration naming the share
/// `name`, with `fault` 1 refusing it, 2 naming another session and 3
/// truncating it.
func serveMetadataHandshake(
    _ descriptor: Int32, trust: UUID, share: UUID, parentID: [UInt8], parentSecret: [UInt8],
    writable: Bool, fault: Int, reached: DispatchSemaphore?, release: DispatchSemaphore?,
    name: Data = Data("Test".utf8)
) {
    check(
        fault <= 3 && parentID.count == TLShareSessionIDBytes
            && parentSecret.count == TLShareSessionSecretBytes, "a sibling's handshake")
    var hello = TLShareHelloWire()
    check(receiveRecord(descriptor, &hello), "the sibling's hello")
    var expected = TLShareHelloWire()
    expected.magic = wire32(TLShareHelloMagic)
    expected.version = wire32(TLShareProtocolVersion)
    expected.requestedFlags = wire32(
        (1 << 7) | UInt32(TLShareFlagBulkTCP) | (writable ? UInt32(TLShareFlagReadWrite) : 0))
    fill(&expected.trustID, with: bytes(of: trust))
    fill(&expected.shareID, with: bytes(of: share))
    fill(&expected.sessionID, with: parentID)
    fill(&expected.sessionSecret, with: parentSecret)
    // The whole record: reserved fields and GIDs, the parent's tokens and
    // the role.
    check(bytes(of: hello) == bytes(of: expected), "the sibling's hello record")
    reached?.signal()
    if let release { awaitSignal(release, "the case lets the sibling's configuration go") }
    var config = shareConfig(
        trust: trust, share: share, status: fault == 1 ? EACCES : 0, readWrite: writable,
        name: name)
    config.grantedFlags = wire32((1 << 7) | (writable ? UInt32(TLShareFlagReadWrite) : 0))
    fill(&config.sessionID, with: parentID)
    fill(&config.sessionSecret, with: parentSecret)
    if fault == 2 {
        withUnsafeMutableBytes(of: &config.sessionID) { $0[0] ^= 1 }
    }
    if fault == 3 {
        let sent = withUnsafeBytes(of: config) {
            sendAll(descriptor, $0.baseAddress, $0.count - 1)
        }
        check(sent, "the truncated configuration")
        // End the stream with shutdown(2), whose end of file macOS can fail
        // to deliver to a reader asleep in read(2): the reader waits in
        // poll(2) (CoreRust/src/control.rs), so it sees the end. The caller
        // still reads until the reader closes its end, then closes this one.
        check(shutdown(descriptor, SHUT_WR) == 0, "end the stream")
    } else {
        check(sendRecord(descriptor, config), "the sibling's configuration")
    }
}

// MARK: - RDMA lanes' servers

/// The server's side of a route proof on a control channel: its challenge
/// between `client` and `server`, the client's confirmation, and acceptance.
func serveRouteProof(_ descriptor: Int32, client: Data, server: Data) {
    var challenge = TLShareRDMAProofWire()
    challenge.magic = wire32(TLShareRDMAProofMagic)
    challenge.version = wire32(TLShareRDMAProofVersion)
    challenge.role = wire32(TLShareRDMAProofChallenge)
    fill(&challenge.nonce, with: proofNonce)
    fill(&challenge.clientGID, with: client)
    fill(&challenge.serverGID, with: server)
    check(sendRecord(descriptor, challenge), "the route challenge")
    var confirmed = TLShareRDMAProofWire()
    check(receiveRecord(descriptor, &confirmed), "the client's confirmation")
    withUnsafeBytes(of: confirmed) {
        checkProof(
            $0.baseAddress!, role: Int(TLShareRDMAProofConfirm), nonce: proofNonce, client: client,
            server: server)
    }
    challenge.role = wire32(TLShareRDMAProofAccepted)
    check(sendRecord(descriptor, challenge), "the route's acceptance")
}

// MARK: - Links' servers

/// The links a share server of this executable has, by the ID each one's
/// config named: the server's end of the link's queue pair, and the device
/// the Agent's part made the queue pair on.
private let serverLinks = Mutex<[[UInt8]: EndpointOwner]>([:])

/// The lane each attaching hello opened, by the server's descriptor of the
/// lane's control channel, until the fixture that owns the lane takes it.
private let servedLanes = Mutex<[Int32: LaneVerbs]>([:])

/// The device of the link `id` names, as a share server's config named it.
func linkDevice(_ id: [UInt8]) -> EndpointOwner {
    guard let device = serverLinks.withLock({ $0[id] }) else {
        fail("a share server made the link")
    }
    return device
}

/// The lane the attaching hello on the server's descriptor `peer` opened.
/// The server opens it before it answers, so a lane whose reader connected
/// is here.
func takeServedLane(_ peer: Int32, file: StaticString = #fileID, line: UInt = #line) -> LaneVerbs {
    guard let lane = servedLanes.withLock({ $0.removeValue(forKey: peer) }) else {
        fail("the lane's server answered an attaching hello", file: file, line: line)
    }
    return lane
}

/// A share server's side of the Agent's link hello: the hello, a query that
/// requires RDMA with Link, which names the share and trust of the folder
/// the link is made for, the route's two GIDs, and no session and no link;
/// its answer, a config that names a link's cells, a link ID the server
/// draws and no channel; then the queue pairs' peer records and the route
/// proof. The link is the server's from its peer record on, before the
/// Agent's attach returns. The Agent closes the channel once it has the
/// acceptance.
func serveLinkHello(_ descriptor: Int32, call: AgentLinkCall, making: LinkMaking) {
    defer { _ = Darwin.close(descriptor) }
    var hello = TLShareHelloWire()
    check(receiveRecord(descriptor, &hello), "the link hello")
    var expected = TLShareHelloWire()
    expected.magic = wire32(TLShareHelloMagic)
    expected.version = wire32(TLShareProtocolVersion)
    expected.requestedFlags = wire32(
        UInt32(TLShareFlagAccessQuery) | UInt32(TLShareFlagRequireRDMA) | UInt32(TLShareFlagLink))
    fill(&expected.trustID, with: bytes(of: call.trust))
    fill(&expected.shareID, with: bytes(of: call.share))
    fill(&expected.clientGID, with: call.route.client)
    fill(&expected.serverGID, with: call.route.server)
    // The whole record: no session, no link, and the route's two GIDs.
    check(bytes(of: hello) == bytes(of: expected), "the link hello's record")
    let id = bytes(of: UUID())
    var config = shareConfig(
        trust: call.trust, share: call.share, transport: TLShareTransportRDMA, readWrite: false,
        link: id)
    // A link's hello opens no session.
    fill(&config.sessionID, with: [UInt8](repeating: 0, count: Int(TLShareSessionIDBytes)))
    fill(&config.sessionSecret, with: [UInt8](repeating: 0, count: Int(TLShareSessionSecretBytes)))
    check(sendRecord(descriptor, config), "the link's configuration")
    var peer = TLSharePeerWire()
    guard receiveRecord(descriptor, &peer) else {
        // The Agent's part let the channel go with no peer record: it could
        // not create the link's queue pair, and its attach says why.
        check(making.owner == nil, "a link hello that ends at its config made no queue pair")
        return
    }
    check(
        host32(peer.magic) == UInt32(TLSharePeerMagic)
            && host32(peer.version) == UInt32(TLShareProtocolVersion)
            && bytes(of: peer.gid) == Array(call.route.client),
        "the link's peer record names its route")
    // The Agent's part created the link's queue pair before it sent its
    // peer record.
    guard let device = making.owner else { fail("the link's queue pair is created") }
    check(
        device.gid == Array(call.route.client)
            && String(cString: device.name) == call.route.device,
        "the link's queue pair is on its route's device")
    serverLinks.withLock { $0[id] = device }
    fill(&peer.gid, with: call.route.server)
    check(sendRecord(descriptor, peer), "the server's peer record")
    serveRouteProof(descriptor, client: call.route.client, server: call.route.server)
    var byte: UInt8 = 0
    check(recv(descriptor, &byte, 1, 0) == 0, "the Agent sends nothing after the link's proof")
}

/// Installs what opens the Agent's link hellos in this executable: a socket
/// whose other end `serveLinkHello` answers on a thread of its own. The
/// thread that makes the link then creates its queue pair on a made-up
/// device of the route's name and GIDs, armed here, or on one of the devices
/// a case offers.
func installAgentLinks() {
    installLinkDial { call in
        let (agentEnd, serverEnd) = socketPair()
        let making = LinkMaking()
        if !devicesOffered {
            armEndpoint(
                EndpointOwner.link(
                    name: call.route.device, gid: call.route.client, server: call.route.server))
        }
        beginLink(making)
        Thread.detachNewThread { serveLinkHello(serverEnd, call: call, making: making) }
        return agentEnd
    }
}

/// Waits for `condition`, asking it every millisecond: false once the hang
/// guard runs out.
func eventually(_ condition: () -> Bool) -> Bool {
    let deadline = DispatchTime.now() + .seconds(hangGuardSeconds)
    while !condition() {
        if DispatchTime.now() >= deadline { return false }
        usleep(1000)
    }
    return true
}

/// A share server's side of the handshake of an RDMA read lane, which
/// attaches to the Agent's link: the hello of lane `index` of `count`, with
/// Attach and the ID of a link this server has on the lane's route, whose
/// GIDs are `client` and `server`, which a lane past the primary sends with
/// its primary's session, asking for write access when `readWrite`; the
/// share's configuration, named `name`, granting the access asked for, on
/// that link and a channel the server opens on it; and the proof's Accepted
/// with no nonce. There is no route exchange and no proof: the link was
/// proved when it was made. Returns the lane the server opened.
///
/// With `writeLane` the hello is a write lane's: the one beside read lane
/// `index` of `count`, on that lane's link, which names its place and its
/// session whatever the count, and the server opens a write lane's channel
/// for it.
@discardableResult
func serveRDMAHandshake(
    _ descriptor: Int32, trust: UUID, share: UUID, name: Data, count: UInt32, index: UInt32,
    client: Data, server: Data, readWrite: Bool, writeLane: Bool = false,
    afterHello: (@Sendable () -> Void)? = nil
) -> LaneVerbs {
    var hello = TLShareHelloWire()
    check(receiveRecord(descriptor, &hello), "the lane's hello")
    afterHello?()
    let link = bytes(of: hello.linkID)
    var expected = TLShareHelloWire()
    expected.magic = wire32(TLShareHelloMagic)
    expected.version = wire32(TLShareProtocolVersion)
    // A session of one lane names no lanes.
    expected.requestedFlags = wire32(
        UInt32(TLShareFlagAttach) | (readWrite ? UInt32(TLShareFlagReadWrite) : 0)
            | (writeLane
                ? UInt32(TLShareFlagWriteLane) : count > 1 ? UInt32(TLShareFlagStripedRead) : 0))
    expected.reserved = count > 1 || writeLane ? (count << 16 | index).bigEndian : 0
    fill(&expected.trustID, with: bytes(of: trust))
    fill(&expected.shareID, with: bytes(of: share))
    if index != 0 || writeLane {
        fill(
            &expected.sessionID,
            with: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)))
        fill(
            &expected.sessionSecret,
            with: [UInt8](repeating: 0x42, count: Int(TLShareSessionSecretBytes)))
    }
    fill(&expected.clientGID, with: client)
    fill(&expected.serverGID, with: server)
    fill(&expected.linkID, with: link)
    // The whole record: the lane's place, its primary's session, its
    // route's GIDs and its link.
    check(bytes(of: hello) == bytes(of: expected), "lane \(index)'s hello record")
    guard let device = serverLinks.withLock({ $0[link] }) else {
        fail("lane \(index)'s hello names a link the server has")
    }
    check(
        device.gid == Array(client) && device.routeServerGID == Array(server)
            && device.carriesQueuePair,
        "lane \(index)'s link is on its route")
    // The channel is open before the config that names it: the Agent binds
    // the lane as the config passes, and the lane's cells follow.
    let lane = device.transfers.open(writer: writeLane)
    servedLanes.withLock { $0[descriptor] = lane }
    let config = shareConfig(
        trust: trust, share: share, transport: TLShareTransportRDMA, readWrite: readWrite,
        name: name, channel: lane.channel, link: link)
    check(sendRecord(descriptor, config), "the lane's configuration")
    var accepted = TLShareRDMAProofWire()
    accepted.magic = wire32(TLShareRDMAProofMagic)
    accepted.version = wire32(TLShareRDMAProofVersion)
    accepted.role = wire32(TLShareRDMAProofAccepted)
    fill(&accepted.clientGID, with: client)
    fill(&accepted.serverGID, with: server)
    check(sendRecord(descriptor, accepted), "the lane's acceptance")
    return lane
}

/// Serves an RDMA read lane's handshake (serveRDMAHandshake) on a thread of
/// its own. Then `serving` serves the channel's requests until the reader
/// ends the channel, or with none, nothing but doorbells may come before
/// that end. The server then closes the lane's channel on its link, as a
/// share server does when a session's control ends. The signal comes once
/// the channel ended.
func serveRDMALane(
    _ descriptor: Int32, trust: UUID, share: UUID, name: Data, count: UInt32, index: UInt32,
    client: Data, server: Data, readWrite: Bool = false, writeLane: Bool = false,
    serving: (@Sendable (Int32) -> Void)? = nil
) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        let lane = serveRDMAHandshake(
            descriptor, trust: trust, share: share, name: name, count: count, index: index,
            client: client, server: server, readWrite: readWrite, writeLane: writeLane)
        if let serving {
            serving(descriptor)
        } else {
            check(nextRequest(descriptor) == nil, "the lane's channel carries no request")
        }
        lane.close()
        done.signal()
    }
    return done
}

// MARK: - Credentials

/// A credential naming `share` of `trust`, whose control descriptor is
/// `descriptor` (-1 for none).
func makeCredential(
    trust: UUID, share: UUID, name: String, descriptor: Int32, initialTCP: Bool
) -> BrokerCredential {
    let credential = BrokerCredential()
    credential.shareName = name
    credential.trustID = trust
    credential.shareID = share
    credential.readWrite = true
    credential.initialTCP = initialTCP
    credential.readLaneSockets = []
    if !initialTCP {
        credential.rdmaDevice = "rdma_test"
        credential.clientGID = clientGID
        credential.serverGID = serverGID
    }
    credential.setControlDescriptor(descriptor)
    return credential
}

/// An RDMA data lane a case connects itself, set up as the Agent sets one
/// up: the folder's attachment to the link to `peer` over `route`, and the
/// relay of the lane's control channel, bound to it. `readerEnd` is the
/// descriptor the reader connects over, and `peer` the share server's end.
struct AgentLane {
    let readerEnd: Int32
    let peer: Int32
    let folder: AgentFolder
}

/// The fixtures' route.
let fixtureRoute = AgentRoute(device: "rdma_test", client: clientGID, server: serverGID)

func agentLane(
    to peer: AgentPeer = AgentPeer(), route: AgentRoute = fixtureRoute, trust: UUID, share: UUID,
    file: StaticString = #fileID, line: UInt = #line
) -> AgentLane {
    guard
        case .success(let folder) = AgentFolder.attach(
            peer: peer, route: route, trust: trust, share: share)
    else { fail("the Agent attaches the lane to its link", file: file, line: line) }
    let (readerEnd, local) = socketPair()
    let (remote, serverEnd) = socketPair()
    folder.relay(local: local, remote: remote)
    return AgentLane(readerEnd: readerEnd, peer: serverEnd, folder: folder)
}

/// The record a credential is in Rust's hands, for a direct rebind. An RDMA
/// data lane's names the region of the folder the case attached for it.
func brokerValue(_ credential: BrokerCredential) -> RotorFSBrokerCredential {
    let wire = brokerResponse(credential, region: credential.folder?.region)
    var value = RotorFSBrokerCredential()
    value.regionName = unsafeBitCast(wire.regionName, to: type(of: value.regionName))
    value.regionBytes = UInt64(bigEndian: wire.regionBytes)
    value.link = wire.linkID
    value.nameLength = host32(wire.shareNameLength)
    value.laneCount = UInt32(credential.readLaneSockets.count)
    value.addressLength = UInt16(bigEndian: wire.addressLength)
    value.hostLength = UInt16(bigEndian: wire.fallbackHostLength)
    value.deviceLength = UInt16(bigEndian: wire.deviceNameLength)
    value.port = UInt16(bigEndian: wire.port)
    value.writable = credential.readWrite
    value.tcp = credential.initialTCP
    value.address = unsafeBitCast(wire.address, to: type(of: value.address))
    value.host = unsafeBitCast(wire.fallbackHost, to: type(of: value.host))
    value.device = unsafeBitCast(wire.deviceName, to: type(of: value.device))
    value.name = unsafeBitCast(wire.shareName, to: type(of: value.name))
    value.trust = wire.trustID
    value.share = wire.shareID
    value.client = wire.clientGID
    value.server = wire.serverGID
    check(value.laneCount == 0, "a direct rebind carries no lanes")
    value.metadataSocket = unsafeBitCast(wire.metadataSocket, to: type(of: value.metadataSocket))
    value.metadataSocketLength = UInt16(bytes(of: wire.metadataSocket).firstIndex(of: 0) ?? 0)
    return value
}

// MARK: - The reader's state

extension ReaderOwner {
    /// The session's state, read atomically.
    var sessionFailed: Bool {
        RotorFSSessionFailed(RotorFSReaderBorrowStorage(rustOwner()).session)
    }

    /// The RDMA device the session's endpoint opened, or authenticated_tcp.
    var deviceName: String? {
        var name = RotorFSReaderDeviceName(rustOwner())
        return withUnsafeBytes(of: &name.bytes) {
            String(decoding: $0.prefix(name.length), as: UTF8.self)
        }
    }

    /// The record of what the session negotiated, which this suite's
    /// fixtures write while the reader is idle.
    var metadataState: UnsafeMutablePointer<RotorFSMetadataState> {
        guard let state = RotorFSReaderBorrowStorage(rustOwner()).metadata else {
            fail("the reader holds its negotiated state")
        }
        return state
    }

    /// Rebinds this failed primary onto `credential`, outside its poll and
    /// any volume, as the reader would on a granted resume. An RDMA data
    /// lane's credential carries the reader's end of a lane the case set up
    /// (agentLane), and its folder.
    func rebind(_ credential: BrokerCredential) -> RotorFSReaderFailure? {
        check(
            credential.attachedRoute == nil || credential.folder != nil,
            "a rebound RDMA lane is attached to the Agent's link")
        var value = brokerValue(credential)
        var failure = RotorFSReaderFailure()
        let rebound = RotorFSSessionRebind(
            RotorFSReaderBorrowStorage(rustOwner()).session, &value,
            credential.takeControlDescriptor(),
            &failure)
        return rebound ? nil : failure
    }

    /// A read of `length` bytes at `offset` of `handle` into `buffer`
    /// through the reader core, outside any volume: nil, or the error.
    func read(handle: UInt64, offset: UInt64, length: Int, into buffer: UnsafeMutableRawPointer)
        -> NSError?
    {
        let result = withExtendedLifetime(self) {
            RotorFSReaderReadHandle(rustOwner(), handle, offset, buffer, length)
        }
        if result.success { return nil }
        return NSError(
            domain: NSPOSIXErrorDomain, code: Int(result.failure.code != 0 ? result.failure.code : EIO))
    }

    /// Opens `path` for reading through the reader core: its handle and
    /// attributes.
    func open(path: String) -> (handle: UInt64, attributes: TLShareResponseWire)? {
        let bytes = Array(path.utf8)
        return withExtendedLifetime(self) {
            bytes.withUnsafeBufferPointer { text in
                var input = RotorFSMetadataInput()
                input.request.operation = TLShareOperationOpen.rawValue
                input.request.flags = UInt32(TLShareRequestFlagOpenRead)
                input.path = RotorFSReaderText(bytes: text.baseAddress, length: text.count)
                input.second = RotorFSReaderText(bytes: nil, length: 0)
                input.validPaths = true
                input.pathNonempty = !path.isEmpty
                let result = RotorFSReaderMetadata(rustOwner(), &input)
                defer { RotorFSMetadataProjectionRelease(result.value) }
                guard result.success, RotorFSMetadataProjectionKind(result.value) == 1,
                    let wire = RotorFSMetadataProjectionItem(result.value, 0).wire
                else { return nil }
                return (
                    result.handle,
                    UnsafeRawPointer(wire).loadUnaligned(as: TLShareResponseWire.self)
                )
            }
        }
    }
}

/// The reader's counter page as the Agent reads it, at the path the reader
/// was given; nil when no valid page is there.
func readTelemetry(_ path: String) -> (session: [UInt8], read: UInt64, written: UInt64)? {
    var reader = RotorFSTelemetryReader()
    reader.descriptor = -1
    guard path.withCString({ RotorFSTelemetryReaderOpen($0, &reader) }) == 0 else { return nil }
    defer { RotorFSTelemetryReaderClose(&reader) }
    var session = [UInt8](repeating: 0, count: 16)
    var read: UInt64 = 0
    var written: UInt64 = 0
    guard RotorFSTelemetryReaderRead(&reader, &session, &read, &written) == 0 else { return nil }
    return (session, read, written)
}

// MARK: - The file oracle

/// A file's bytes, as the made-up server stripes them over the lanes. A run
/// grows its own copy while the lanes are idle; the lanes and the server
/// read it from their own threads.
final class Source: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: UnsafeMutablePointer<UInt8>
    private var length: Int

    init(count: Int) {
        storage = .allocate(capacity: count)
        length = count
    }

    deinit { storage.deallocate() }

    var base: UnsafeMutablePointer<UInt8> { lock.withLock { storage } }
    var count: Int { lock.withLock { length } }

    func copy() -> Source {
        let copy = Source(count: count)
        copy.base.update(from: base, count: count)
        return copy
    }

    /// Grows the file to `count` bytes of the oracle.
    func grow(to count: Int) {
        lock.withLock {
            let grown = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
            grown.update(from: storage, count: length)
            storage.deallocate()
            fillOracle(grown, from: length, to: count)
            storage = grown
            length = count
        }
    }
}

/// The oracle's byte at a file's physical offset `index`, masked with
/// `mask` for the second file.
func oracleByte(_ index: Int, mask: UInt8 = 0) -> UInt8 {
    UInt8(truncatingIfNeeded: index &* 31 &+ index / 257 &+ index / stripeBytes &* 71) ^ mask
}

/// Within one stripe s, the 257 bytes [257k, 257k + 257) are 31·j shifted by
/// a constant: 31·257 ≡ 31 (mod 256), so byte 257k + j is 31·j + 32k + 71s.
/// A fill copies each run from these 256 shifts, masked for each file.
private let oracleRuns: [[UInt8]] = [UInt8(0), 0x5a].map { mask in
    var runs = [UInt8](repeating: 0, count: 256 * 257)
    for shift in 0..<256 {
        for index in 0..<257 {
            runs[shift * 257 + index] = UInt8(truncatingIfNeeded: 31 * index + shift) ^ mask
        }
    }
    return runs
}

/// The oracle's bytes for [from, to) of a file's physical offsets.
func fillOracle(_ bytes: UnsafeMutablePointer<UInt8>, from: Int, to: Int, mask: UInt8 = 0) {
    oracleRuns[mask == 0 ? 0 : 1].withUnsafeBufferPointer { runs in
        var index = from
        while index < to {
            let run = index / 257
            let stripe = index / stripeBytes
            let end = min((run + 1) * 257, (stripe + 1) * stripeBytes, to)
            let shift = (32 &* run &+ 71 &* stripe) & 0xff
            (bytes + index).update(
                from: runs.baseAddress! + shift * 257 + index % 257, count: end - index)
            index = end
        }
    }
}

/// Fixtures share two 48 MiB sources, built once and read-only: the oracle
/// and, for the second file, its 0x5a mask. A run that grows its source
/// takes its own copy (denseRun).
private let sharedSources: [Source] = {
    let length = 48 * 1024 * 1024
    let sources = [Source(count: length), Source(count: length)]
    for (source, mask) in zip(sources, [UInt8(0), 0x5a]) {
        fillOracle(source.base, from: 0, to: length, mask: mask)
        // Every run's first and last bytes, and each stripe's edges.
        var checked =
            Array(stride(from: 0, to: length, by: 257))
            + Array(stride(from: 256, to: length, by: 257))
        for edge in stride(from: stripeBytes, to: length, by: stripeBytes) {
            checked += Array(edge - 600..<edge + 600)
        }
        for index in checked {
            check(source.base[index] == oracleByte(index, mask: mask), "the oracle's byte \(index)")
        }
    }
    return sources
}()

func oracleSource(second: Bool = false) -> Source { sharedSources[second ? 1 : 0] }

// MARK: - The caller's buffers

/// The bytes on each side of a read's buffer, which the read must leave
/// alone.
let guardBytes = 16

/// A read's buffer, standing in for FSKit's, which has no room for guards
/// of its own: `requested` bytes, every one 0xa5 until the read, with
/// `guardBytes` more of 0xa5 on each side, so a read that writes before its
/// start or past its length shows. It answers what a volume reads a buffer
/// through: -length and -mutableBytes from Objective-C, and -withMutableBytes:
/// and -mutableBytesForSwift behind Swift's withUnsafeMutableBytes and
/// createMutableRawSpan (checkGuardedBuffer checks both at launch). The
/// volume takes it through `buffer`.
final class GuardedBuffer: NSObject, @unchecked Sendable {
    /// The length the read asks for.
    let requested: Int
    private let storage: UnsafeMutableRawBufferPointer
    /// The byte count the read's reply reported, which startRead records
    /// before the reply runs; nil until a reply that carried a result.
    @Guarded var reported: Int? = nil

    init(_ length: Int) {
        requested = length
        storage = .allocate(byteCount: length + 2 * guardBytes, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0xa5)
    }

    deinit { storage.deallocate() }

    @objc var length: Int { requested }

    @objc func mutableBytes() -> UnsafeMutableRawPointer { storage.baseAddress! + guardBytes }

    @objc func mutableBytesForSwift() -> UnsafeMutableRawPointer { mutableBytes() }

    @objc(withMutableBytes:)
    func withMutableBytes(_ body: (UnsafeMutableRawPointer?) -> Void) { body(mutableBytes()) }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        fail("the guarded buffer answers -\(NSStringFromSelector(selector))")
    }

    /// This object, as the volume takes a read's buffer.
    var buffer: FSMutableFileDataBuffer { unsafeBitCast(self, to: FSMutableFileDataBuffer.self) }

    /// Checks the read filled exactly its length with `source`'s bytes at
    /// `offset` and left both guards alone, and, once it replied, that its
    /// reply reported that length.
    func verify(_ source: Source, offset: Int, file: StaticString = #fileID, line: UInt = #line) {
        let length = requested
        check(
            offset <= source.count && length <= source.count - offset, "the oracle covers the read",
            file: file, line: line)
        if let reported {
            check(
                reported == length, "the read reports \(length) bytes read", file: file, line: line)
        }
        let expected = UnsafeRawBufferPointer(start: source.base + offset, count: length)
        let read = UnsafeRawBufferPointer(rebasing: storage[guardBytes..<guardBytes + length])
        check(
            memcmp(read.baseAddress!, expected.baseAddress!, length) == 0
                && checksum(read) == checksum(expected), "the read's bytes", file: file,
            line: line)
        check(
            storage[..<guardBytes].allSatisfy { $0 == 0xa5 }, "the read stays after its start",
            file: file, line: line)
        check(
            storage[(guardBytes + length)...].allSatisfy { $0 == 0xa5 },
            "the read stays within its length", file: file, line: line)
    }

    /// Whether no byte was written, the guards' included.
    var untouched: Bool { storage.allSatisfy { $0 == 0xa5 } }
}

/// A read's buffer of `length` bytes; `retired` signals once it is gone.
func output(_ length: Int, retired: DispatchSemaphore? = nil) -> GuardedBuffer {
    let buffer = GuardedBuffer(length)
    if let retired { watchLifetime(buffer, retired) }
    return buffer
}

/// Fails the suite unless FSKit's buffer still answers what the guarded
/// buffer stands in for, and Swift's accessors reach a guarded buffer's
/// bytes between its guards.
func checkGuardedBuffer() {
    for selector in ["length", "mutableBytes", "withMutableBytes:", "mutableBytesForSwift"] {
        check(
            class_getInstanceMethod(FSMutableFileDataBuffer.self, NSSelectorFromString(selector))
                != nil, "FSMutableFileDataBuffer still answers -\(selector)")
    }
    let guarded = GuardedBuffer(64)
    let start = guarded.mutableBytes()
    let reached = guarded.buffer.withUnsafeMutableBytes { $0.baseAddress == start && $0.count == 64 }
    check(reached, "withUnsafeMutableBytes reaches a guarded buffer's bytes")
    do {
        var span = try guarded.buffer.createMutableRawSpan()
        let spanned = span.withUnsafeMutableBytes { $0.baseAddress == start && $0.count == 64 }
        check(spanned, "createMutableRawSpan reaches a guarded buffer's bytes")
    } catch {
        fail("createMutableRawSpan of a guarded buffer: \(error)")
    }
    check(guarded.untouched, "reaching a guarded buffer writes nothing")
}

// MARK: - The readers

/// A fixture's reader: the native owner of a Rust reader, as the extension's
/// RotorFSShareReader is, which keeps what the core hands an owner the same
/// way (RotorFSReaderNativeIO); its route, lane construction and cleanup
/// pass through methods a case can watch. An RDMA reader connects through
/// the production handshake of a lane that attaches to the Agent's link,
/// whose queue pair the Agent's part of this executable made on a made-up
/// device (EndpointOwner): the reader opens no device and holds no queue
/// pair. Once the fixture bound it to the lane its server opened (bindLane),
/// it is its lane's server too: the lane's transfers (LaneVerbs) ask it for
/// each cell's bytes, which it takes from a file oracle striped over
/// `stripeCount` lanes, this lane being `stripeIndex`, and tell it of each
/// REQUEST, group and ACK. The production assembly reads lane-local ranges; this stand-in
/// replaces only what the server sends, while admission, the cells' checks
/// and lifecycle stay the production code's. It is not evidence of hardware
/// throughput. The queues its core creates are captured at its creation.
class StripeReader: NSObject, ReaderOwner, QueueCapturing, @unchecked Sendable {
    /// The Rust reader, which this owner destroys when it goes.
    private(set) var core: OpaquePointer!
    // Guarded by the reader's monitor, as the extension's owner keeps them.
    private var route = RotorFSReaderRoute()
    private let queueLock = NSLock()
    private var queues: [DispatchQueue?] = [nil, nil, nil, nil]
    /// Its trust, share and connection, as its creation named them.
    private(set) var identity: [UUID] = []
    /// A lane reader's control channel, as its admission handed it over.
    private(set) var controlDescriptor: Int32 = -1
    /// The transfers of the lane the reader's latest handshake attached,
    /// once the fixture bound them (bindLane).
    private(set) var verbs: LaneVerbs?
    var source: Source?
    var stripeCount = 0
    var stripeIndex = 0
    /// The lane readers an admission connected, until a fixture takes them.
    @Guarded private var admittedLanes: [StripeReader] = []
    /// A primary reader, as every kind of fixture reader connects one: with
    /// the share, the broker, the route and the lanes `setup` names, over the
    /// control channel `shareControlDescriptor`, which the call consumes.
    required init(shareControlDescriptor: Int32, setup: RotorFSShareReader.Setup) throws {
        super.init()
        identity = [setup.trust, setup.share, setup.connection]
        select(setup.route)
        var failure = RotorFSReaderFailure()
        let connected = capturingQueues(of: self) { () -> Bool in
            core = setup.withConfiguration { configuration in
                withUnsafePointer(to: Self.io) { io in
                    RotorFSReaderCreate(
                        Unmanaged.passUnretained(self).toOpaque(), configuration, io)
                }
            }
            return RotorFSReaderConnect(core, shareControlDescriptor, &failure)
        }
        if !connected {
            RotorFSReaderCleanup(core)
            throw RotorFSReaderError(failure, operation: "connection").error
        }
    }

    /// A lane reader, as a primary's admission connects one: with the core's
    /// `configuration` for it, over its credential's `route` and the control
    /// channel `descriptor`, which the call consumes.
    required init(
        lane configuration: UnsafePointer<RotorFSReaderConfig>, route: RotorFSReaderRoute,
        descriptor: Int32
    ) throws {
        super.init()
        identity = [
            UUID(uuid: configuration.pointee.trust), UUID(uuid: configuration.pointee.share),
            UUID(uuid: configuration.pointee.connection),
        ]
        controlDescriptor = descriptor
        select(route)
        var failure = RotorFSReaderFailure()
        let connected = capturingQueues(of: self) { () -> Bool in
            core = withUnsafePointer(to: Self.io) { io in
                RotorFSReaderCreate(Unmanaged.passUnretained(self).toOpaque(), configuration, io)
            }
            return RotorFSReaderConnect(core, descriptor, &failure)
        }
        if !connected {
            RotorFSReaderCleanup(core)
            throw RotorFSReaderError(failure, operation: "connection")
        }
    }

    deinit {
        RotorFSReaderDestroyCore(core)
        // The lane's server serves a reader that is gone no more.
        verbs?.close()
    }

    func rustOwner() -> OpaquePointer { core }

    /// Makes this reader the reader of `lane`, which its server opened for
    /// the handshake that just attached it, before the reader's first
    /// request on it.
    func bindLane(_ lane: LaneVerbs) {
        lane.bind(self)
        verbs = lane
    }

    func capture(_ queue: DispatchQueue, as role: ReaderQueue) {
        queueLock.withLock {
            check(queues[role.rawValue] == nil, "a reader creates each queue once")
            queues[role.rawValue] = queue
        }
    }

    func queue(_ role: ReaderQueue) -> DispatchQueue {
        guard let queue = queueLock.withLock({ queues[role.rawValue] }) else {
            fail("the reader created its \(role) queue")
        }
        return queue
    }

    var streamQueue: DispatchQueue { queue(.stream) }

    func watchEventDelivered(metadata: Bool) {}

    // MARK: What the core asks of its owner

    /// The route a resumed credential selects, kept whole: its device and
    /// GIDs, and the region the core handed over with them.
    private func select(_ route: RotorFSReaderRoute) {
        self.route = route
    }

    /// The region of the route the reader holds: the one its latest
    /// credential named.
    var region: RotorFSReaderRegion { route.region }

    /// The lane reader an admission connects: one of this reader's own
    /// class, which the fixture that admitted it takes (takeAdmittedLanes).
    private func lane(
        _ configuration: UnsafePointer<RotorFSReaderConfig>, route: RotorFSReaderRoute,
        descriptor: Int32, failure: UnsafeMutablePointer<RotorFSReaderFailure>?
    ) -> RotorFSReaderChild {
        do {
            let lane = try type(of: self).init(
                lane: configuration, route: route, descriptor: descriptor)
            admittedLanes.append(lane)
            return RotorFSReaderChild(
                native: Unmanaged.passRetained(lane).toOpaque(), core: lane.core)
        } catch {
            guard let error = error as? RotorFSReaderError else {
                fail("a lane's connection fails with the reader's error")
            }
            failure?.pointee = error.failure
            return RotorFSReaderChild()
        }
    }

    /// The lane readers this reader's admissions connected since the last
    /// call, in the order of their lanes.
    func takeAdmittedLanes() -> [StripeReader] {
        defer { admittedLanes = [] }
        return admittedLanes
    }

    private static let io = RotorFSReaderNativeIO(
        release: { owner in Unmanaged<AnyObject>.fromOpaque(owner!).release() },
        route: { owner in borrow(owner) { $0.route } },
        select: { owner, route in borrow(owner) { $0.select(route!.pointee) } },
        child: { owner, configuration, route, descriptor, failure in
            borrow(owner) {
                $0.lane(
                    configuration!, route: route!.pointee, descriptor: descriptor, failure: failure)
            }
        },
        event: { event, detail, text in
            RotorFSTelemetry.shared.recordEvent(
                String(cString: event!), detail: String(cString: detail!),
                text: text.map { String(cString: $0) })
        })

    /// The reader the core names, borrowed for `body`: cleanup calls back
    /// from deinit.
    private static func borrow<Result>(
        _ owner: UnsafeMutableRawPointer?, _ body: (StripeReader) -> Result
    ) -> Result {
        Unmanaged<StripeReader>.fromOpaque(owner!)._withUnsafeGuaranteedRef(body)
    }

    // The server's side of the reader's lane (RotorFSVolumeVerbs.swift).

    /// Before the server takes a REQUEST the reader posted, on an idle lane
    /// or `behind` the batch in flight: false fails the post.
    func willSendRequest(behind: Bool) -> Bool { true }

    /// What the lane's server sees of each READ or BATCH it takes.
    func observeReadRequest(_ record: ReadRecord) {}

    /// Whether the next group of cells the server sends arrives at the
    /// reader's gate, asked at each poll that finds the group until it does.
    /// With `wait` the client polls having posted nothing since its last
    /// poll; without it, it may have a cell still to send, and only a group
    /// the gate would let land arrives.
    func groupArrives(wait: Bool) -> Bool { true }

    /// Whether the group at the gate may land, asked at each poll that
    /// finds it there until it may.
    func groupMayLand() -> Bool { true }

    /// What takes the group at the gate from it when it never lands: its
    /// request was given up, or its lane closed. It outlives the reader.
    func groupAbandonment() -> @Sendable () -> Void { {} }

    /// The DMA of the group the gate let through completes, a batch's or a
    /// READ's, before its cells land: false fails it, and with it the lane
    /// alone, as a fault of one channel does. The link and its other lanes
    /// go on, and no link is lost.
    func completeGroup(batch: Bool) -> Bool { true }

    /// The last cell of a pass of a read, a batch's or a READ's, landed, and
    /// the Agent's part took it: the reader can see its bytes, and the
    /// Agent's part has not answered the pass, so a read whose last pass it
    /// is has not ended. The link's thread is held for as long as this runs.
    func passLanded(batch: Bool) {}

    /// The file the lane's server reads `handle` from; none reads as zeros.
    func source(for handle: UInt64) -> Source? { source }

    /// Fills `payload`, a cell's, with the bytes at this lane's `offset` of
    /// `handle`: the oracle's at those offsets of the file's stripes.
    func fill(handle: UInt64, offset: UInt64, into payload: UnsafeMutableRawBufferPointer) {
        guard let source = source(for: handle), let start = payload.baseAddress else {
            payload.initializeMemory(as: UInt8.self, repeating: 0)
            return
        }
        var filled = 0
        while filled < payload.count {
            let at = Int(offset) + filled
            let position =
                (at / stripeBytes * stripeCount + stripeIndex) * stripeBytes + at % stripeBytes
            let chunk = min(payload.count - filled, stripeBytes - at % stripeBytes)
            check(
                position <= source.count && chunk <= source.count - position,
                "the oracle covers the stripe")
            (start + filled).copyMemory(from: source.base + position, byteCount: chunk)
            filled += chunk
        }
    }

    /// Whether the server damages the first cell of a batch's entry `entry`
    /// after sealing it.
    func spoilsEntry(_ entry: Int) -> Bool { false }

    /// The server takes an ACK of the read `record`, a batch's with its
    /// successor's REQUEST already taken when `following`: false fails the
    /// ACK's post.
    func sendReadAcknowledgement(
        _ ack: TLShareCellHeader, of record: ReadRecord, following: Bool
    ) -> Bool {
        check(ack.status == 0, "a read ACK succeeds")
        return true
    }
}

/// What each group of cells a lane's server sends meets: a gate that holds
/// its DMA until a case releases the lane or permits its next arrival, and
/// what the lanes' servers saw. A group is up to three megabytes of a READ or
/// three entries of a batch.
final class Gate: @unchecked Sendable {
    let condition = NSCondition()
    // Guarded by `condition`. A lane's arrivals count the groups that
    // arrived at the gate, and a group is active from its arrival until it
    // lands.
    var arrivals = [0, 0]
    var active = [0, 0]
    var maximumActive = 0
    var released = [false, false]
    var permits = [0, 0]
    var readRequests: [[ReadRecord]] = [[], []]
    var handles = Set<UInt64>()
    /// Maps every handle issued by `serveLaneControl` to its fixture item ID
    /// (2 = first file, 3 = second file, 5 = nested file under the subdirectory).
    var handleItems: [UInt64: UInt64] = [:]
    private var nextHandle: UInt64 = 125
    private var firstOpenedOnce = false
    private var secondOpenedOnce = false
    /// Namespace state shared across lane-zero control peers (including resumptions).
    var firstName = "fixture"
    var secondName: String? = "second"
    var subName = "sub"
    var firstSize: UInt64?
    /// Fails the next writable Open on lane zero's control with `EACCES`.
    let failNextWriteOpen = Atomic<Bool>(false)
    let reads = [Counter(), Counter()]
    let metadata = Counter()
    /// The StatFS requests the server took, on lane zero's control or on
    /// the metadata sibling's.
    let samples = Counter()
    let closes = Counter()
    let controlRetirements = Counter()
    let batches = [Counter(), Counter()]
    let batchEntries = [Counter(), Counter()]
    let batchAcks = [Counter(), Counter()]
    let retryAcks = Counter()
    let successorAcks = Counter()
    /// The answer to the next Lookup, on lane zero's control or on the
    /// metadata sibling's, is kept back: `lookupArrived` is signalled once
    /// the request is in, and its answer goes out after `lookupReleased` is.
    let holdLookup = Atomic<Bool>(false)
    let lookupArrived = DispatchSemaphore(value: 0)
    let lookupReleased = DispatchSemaphore(value: 0)

    func locked<Result>(_ body: () -> Result) -> Result {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    /// Waits for the lane's `count`th arrival, and for its first read.
    func waitForArrivals(_ count: Int, lane: Int, file: StaticString = #fileID, line: UInt = #line)
    {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: TimeInterval(hangGuardSeconds))
        while arrivals[lane] < count || reads[lane].count == 0 {
            check(
                condition.wait(until: deadline),
                "lane \(lane) arrival \(count) (not in \(hangGuardSeconds) seconds)", file: file,
                line: line)
        }
        condition.unlock()
    }

    func releaseLane(_ lane: Int) {
        locked {
            released[lane] = true
            condition.broadcast()
        }
    }

    func releaseNext(_ lane: Int) {
        locked {
            permits[lane] += 1
            condition.broadcast()
        }
    }

    /// Holds lane zero's next arrival and returns its arrivals so far.
    func holdLaneZero() -> Int {
        locked {
            check(active[0] == 0, "lane zero is idle")
            released[0] = false
            permits[0] = arrivals[0]
            return arrivals[0]
        }
    }

    func firstRecord(_ lane: Int) -> ReadRecord { locked { readRequests[lane].first! } }
    func lastRecord(_ lane: Int) -> ReadRecord { locked { readRequests[lane].last! } }

    /// Allocates a fresh handle for `itemID`, preserving `123`/`124` for the
    /// initial opens of the first and second fixture files while incrementing
    /// subsequent opens so `adopt` handle replacement is exercised.
    func allocateHandle(forItem itemID: UInt64) -> UInt64 {
        locked {
            let handle: UInt64
            if itemID == 2 && !firstOpenedOnce {
                firstOpenedOnce = true
                handle = 123
            } else if itemID == 3 && !secondOpenedOnce {
                secondOpenedOnce = true
                handle = 124
            } else {
                handle = nextHandle
                nextHandle += 1
            }
            handles.insert(handle)
            handleItems[handle] = itemID
            return handle
        }
    }

    func itemID(forHandle handle: UInt64) -> UInt64? {
        locked { handleItems[handle] }
    }
}

/// The lanes of the two-lane volume most cases run over: each group of
/// cells a lane's server sends meets the gate, its cells fill from its file's
/// oracle, and its server checks each READ, BATCH and ACK.
final class ConcurrentReader: StripeReader, @unchecked Sendable {
    var gate: Gate?
    var firstSource: Source?
    var secondSource: Source?
    @Guarded var failCompletion = false
    @Guarded var failBatchCompletion = false
    /// The server damages the first cell of this entry of a batch, this many
    /// times.
    @Guarded var corruptBatchEntry = 0
    @Guarded var corruptBatchRemaining = 0
    /// Signalled after a watch event that finds the session failed.
    @Guarded var failedWatch: DispatchSemaphore? = nil
    @Guarded var metadataFailedWatch: DispatchSemaphore? = nil
    /// Runs before the server takes a REQUEST, a batch's successor's when
    /// its argument says so: false fails the REQUEST's post.
    @Guarded var beforeRequest: (@Sendable (Bool) -> Bool)? = nil
    @Guarded var beforeOrdinaryAck: (@Sendable (TLShareCellHeader) -> Void)? = nil
    /// Runs once the last cell of a READ's pass, or of a batch's, landed,
    /// before the Agent's part answers it.
    @Guarded var afterOrdinaryPass: (@Sendable () -> Void)? = nil
    @Guarded var afterBatchPass: (@Sendable () -> Void)? = nil
    @Guarded var beforeBatchAck: (@Sendable (TLShareCellHeader) -> Void)? = nil
    override func willSendRequest(behind: Bool) -> Bool {
        (beforeRequest?(behind) ?? true) && super.willSendRequest(behind: behind)
    }

    override func passLanded(batch: Bool) {
        (batch ? afterBatchPass : afterOrdinaryPass)?()
    }

    override func watchEventDelivered(metadata: Bool) {
        let observed = metadata ? metadataFailedWatch : failedWatch
        if let observed, sessionFailed { observed.signal() }
    }

    override func source(for handle: UInt64) -> Source? {
        if let itemID = gate?.itemID(forHandle: handle) {
            check(
                itemID == 2 || itemID == 5 || (itemID == 3 && secondSource != nil),
                "a read names a fixture file")
            return itemID == 3 ? secondSource : firstSource
        }
        check(
            handle == 123 || (handle == 124 && secondSource != nil), "a read names a fixture file")
        return handle == 123 ? firstSource : secondSource
    }

    /// One group in flight per lane. A group arrives at the gate once its
    /// lane's release or permit lets it land or its client polls with
    /// nothing posted since its last poll, and its DMA stays in flight
    /// until it may land. A group that is held while its client may have a
    /// cell to send has not arrived.
    override func groupArrives(wait: Bool) -> Bool {
        guard let gate else { fail("the lane has its gate") }
        let lane = stripeIndex
        gate.condition.lock()
        defer { gate.condition.unlock() }
        if !wait && !gate.released[lane] && gate.arrivals[lane] >= gate.permits[lane] {
            return false
        }
        gate.active[lane] += 1
        check(gate.active[lane] == 1, "one group in flight per lane")
        gate.arrivals[lane] += 1
        gate.maximumActive = max(gate.maximumActive, gate.active[0] + gate.active[1])
        gate.condition.broadcast()
        return true
    }

    override func groupMayLand() -> Bool {
        guard let gate else { fail("the lane has its gate") }
        let lane = stripeIndex
        return gate.locked { gate.released[lane] || gate.arrivals[lane] <= gate.permits[lane] }
    }

    override func groupAbandonment() -> @Sendable () -> Void {
        guard let gate else { fail("the lane has its gate") }
        let lane = stripeIndex
        return {
            gate.locked {
                gate.active[lane] -= 1
                gate.condition.broadcast()
            }
        }
    }

    override func completeGroup(batch: Bool) -> Bool {
        guard let gate else { fail("the lane has its gate") }
        let completed = !failCompletion && !(batch && failBatchCompletion)
        gate.locked {
            gate.active[stripeIndex] -= 1
            gate.condition.broadcast()
        }
        return completed
    }

    override func spoilsEntry(_ entry: Int) -> Bool {
        guard corruptBatchRemaining > 0 && entry == corruptBatchEntry else { return false }
        corruptBatchRemaining -= 1
        return true
    }

    override func sendReadAcknowledgement(
        _ ack: TLShareCellHeader, of record: ReadRecord, following: Bool
    ) -> Bool {
        guard let gate else { fail("the lane has its gate") }
        if !record.batch {
            beforeOrdinaryAck?(ack)
            return super.sendReadAcknowledgement(ack, of: record, following: following)
        }
        beforeBatchAck?(ack)
        let next = host64(ack.sequence)
        if host32(ack.status) == UInt32(EBADMSG) {
            // The retry leaves a successor as it is: the server sends the
            // pass again behind the successor's cells.
            check(next < record.cells, "a retry resumes inside its batch")
            gate.retryAcks.add()
        } else {
            check(ack.status == 0 && next == record.cells, "a batch's closing ACK")
            // The REQUEST of a successor sent behind this batch came ahead
            // of this ACK.
            if following { gate.successorAcks.add() }
            gate.batchAcks[stripeIndex].add()
        }
        return true
    }

    /// What the lane's server sees of each READ or BATCH, a successor's
    /// included.
    override func observeReadRequest(_ record: ReadRecord) {
        guard let gate, let source = firstSource else { fail("the lane has its gate and oracle") }
        let lane = stripeIndex
        let second = secondSource != nil
        func named(_ handle: UInt64) -> Bool {
            gate.locked {
                guard gate.handles.contains(handle) else { return false }
                if let itemID = gate.handleItems[handle] {
                    return itemID == 2 || itemID == 5 || (second && itemID == 3)
                }
                return handle == 123 || (second && handle == 124)
            }
        }
        if record.batch {
            let laneLimit = source.count / max(stripeCount, 1)
            for entry in record.entries {
                let offset = Int(host64(entry.offset))
                let length = Int(host32(entry.length))
                check(named(host64(entry.handle)), "a batch entry names an open fixture file")
                check(
                    offset <= laneLimit && length <= laneLimit - offset,
                    "a batch entry within its lane")
            }
            gate.batches[lane].add()
            gate.batchEntries[lane].add(record.entries.count)
        } else {
            check(named(host64(record.request.handle)), "a read names an open fixture file")
        }
        gate.reads[lane].add()
        gate.locked {
            gate.readRequests[lane].append(record)
            gate.condition.broadcast()
        }
    }
}

// MARK: - Sessions

/// A reader of `type` on a live RDMA session of one lane, connected through
/// the production handshake of a lane that attaches to the Agent's link,
/// which the Agent's part of this executable makes to a peer of the
/// session's own, with the peer's end of its control channel, which carries
/// its metadata.
func rdmaSession<Reader: StripeReader>(
    _ type: Reader.Type, trust: UUID = UUID(), share: UUID = UUID(), connection: UUID = UUID()
) -> (reader: Reader, peer: Int32) {
    let session = linkSession(
        type, to: AgentPeer(), trust: trust, share: share, connection: connection)
    return (session.reader, session.peer)
}

/// A reader of `type` on a live RDMA session of one lane of the share
/// `share` under `trust`, attached to the Agent's link to `agentPeer` over
/// the fixtures' route: with the peer's end of its control channel, and its
/// folder as the Agent's part holds it. Sessions to one peer share that
/// peer's link.
func linkSession<Reader: StripeReader>(
    _ type: Reader.Type, to agentPeer: AgentPeer, trust: UUID = UUID(), share: UUID = UUID(),
    connection: UUID = UUID()
) -> (reader: Reader, peer: Int32, folder: AgentFolder) {
    let lane = agentLane(to: agentPeer, trust: trust, share: share)
    let peer = lane.peer
    let served = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        serveRDMAHandshake(
            peer, trust: trust, share: share, name: Data("Test".utf8), count: 1, index: 0,
            client: clientGID, server: serverGID, readWrite: true)
        served.signal()
    }
    let reader: Reader
    do {
        reader = try type.init(
            shareControlDescriptor: lane.readerEnd,
            setup: rdmaSetup(
                trust: trust, share: share, connection: connection, telemetryPath: "/dev/null",
                lanes: 1, region: lane.folder.region))
    } catch {
        fail("the reader connects its RDMA session: \(error)")
    }
    check(reader.deviceName == "rdma_test", "an RDMA session's device")
    awaitSignal(served, "the server answers the lane's attaching hello")
    reader.bindLane(takeServedLane(peer))
    return (reader, peer, lane.folder)
}

/// What a fixture's RDMA primary of `lanes` lanes is made with: the share's
/// identity, the connection's broker in this process, its performance page,
/// the fixtures' route and the region the Agent's part made for its lane.
func rdmaSetup(
    trust: UUID, share: UUID, connection: UUID, telemetryPath: String, lanes: UInt32,
    region: RotorFSReaderRegion
) -> RotorFSShareReader.Setup {
    RotorFSShareReader.Setup(
        trust: trust, share: share, connection: connection, brokerSocket: brokerSocketPath(),
        brokerPID: getpid(), brokerRoot: brokerRoot(), telemetryPath: telemetryPath,
        device: "rdma_test", clientGID: clientGID, serverGID: serverGID, write: true, tcp: false,
        lanes: lanes, region: region)
}

/// The peer end of a control channel a resume credential carries, with the
/// server already serving the handshake `expectedFlags` describes.
func credentialChannel(expectedFlags: UInt32, trust: UUID, share: UUID, config: TLShareConfigWire)
    -> (descriptor: Int32, peer: Int32, served: DispatchSemaphore)
{
    let (descriptor, peer) = socketPair()
    let served = serveConfig(
        peer, expectedFlags: expectedFlags, trust: trust, share: share, config: config)
    return (descriptor, peer, served)
}

/// Primes handle `handle` through the complete production metadata
/// operation; this fixture owns the peer until the response is joined,
/// before any stream starts. Returns the Open's request ID.
@discardableResult
func openHandle(
    _ reader: some ReaderOwner, _ peer: Int32, handle: UInt64, size: UInt64, allocated: UInt64
)
    -> UInt64
{
    let identifier = Box<UInt64>(0)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .default).async {
        let request = readRequest(peer, TLShareOperationOpen)
        identifier.value = host64(request.requestID)
        var answer = response(for: request)
        answer.handle = handle.bigEndian
        answer.itemType = wire32(TLShareItemTypeFile)
        answer.size = size.bigEndian
        answer.allocatedSize = allocated.bigEndian
        check(sendRecord(peer, answer), "the Open's response")
        done.signal()
    }
    guard let opened = reader.open(path: "fixture") else { fail("the fixture opens") }
    check(
        opened.handle == handle && host64(opened.attributes.size) == size
            && host64(opened.attributes.allocatedSize) == allocated,
        "the Open's handle and attributes")
    awaitSignal(done, "the server answers the Open")
    return identifier.value
}

/// Establishes read-ahead on handle 123 through 64 distinct forward 1 MiB
/// reads, then fills the first 1 MiB speculative range. Start consumes
/// that retained range, admitting normal asynchronous prefetch after
/// releasing the foreground monitor. The lane's server answers these priming
/// reads with zeros and none of its reader's checks; each case controls the
/// resulting background transfer itself.
func primeReadAhead(_ reader: StripeReader) {
    guard let verbs = reader.verbs else { fail("the reader has its lane") }
    verbs.prime = true
    let cells = verbs.controlCells
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: payloadBytes, alignment: 16)
    defer { buffer.deallocate() }
    for index in 0..<64 {
        let error = reader.read(
            handle: 123, offset: UInt64(index * payloadBytes), length: payloadBytes,
            into: buffer.baseAddress!)
        check(
            error == nil && buffer[0] == 0 && buffer[payloadBytes - 1] == 0, "priming read \(index)"
        )
    }
    // The last read's stream job submits the speculative range as it
    // completes, which can follow a single fence: each fence waits for the
    // jobs submitted before it, a chained range included.
    for _ in 0..<3 { reader.streamQueue.sync {} }
    // Sixty-five READs of one megabyte, each a REQUEST and the one ACK that
    // closes it. The Agent's part sends a READ's closing ACK as the read's
    // last cell lands, which the reader does not wait for.
    check(
        eventually { verbs.controlCells - cells == 2 * 65 && verbs.idle },
        "priming's REQUEST and ACK cells: \(verbs.controlCells - cells)")
    verbs.prime = false
}

/// Admits `count` read lanes to `primary` through the production admission:
/// the broker answers each lane's socket with a lane credential naming its
/// primary's share, with a route and a control channel of its own, attaches
/// the lane to the Agent's link to `peer` over that route and relays its
/// control channel, and the primary's lane construction connects a reader of
/// its own class over them. Each lane's server runs its handshake and then
/// expects nothing but doorbells. Returns the lane readers, each bound to
/// the lane its server opened, with the peer's end of each one's control
/// channel and the signal of its server's end.
func installLanes(_ primary: StripeReader, count: Int, peer agentPeer: AgentPeer = AgentPeer())
    -> (
    lanes: [StripeReader], peers: [Int32], served: [DispatchSemaphore]
) {
    let identity = primary.identity
    let name = primary.shareName ?? ""
    var sockets: [String] = []
    var credentials: [String: BrokerCredential] = [:]
    var peers: [Int32] = []
    var served: [DispatchSemaphore] = []
    for lane in 1...count {
        let socket = brokerSocket(named: String(format: "LANE%02d", lane))
        let (laneEnd, peer) = socketPair()
        let credential = makeCredential(
            trust: identity[0], share: identity[1], name: name, descriptor: laneEnd,
            initialTCP: false)
        credential.readWrite = primary.shareWritable
        credential.peer = agentPeer
        credential.rdmaDevice = "rdma_lane\(lane)"
        credential.clientGID = gid(UInt8(0x60 + lane))
        credential.serverGID = gid(UInt8(0x70 + lane))
        credentials[socket] = credential
        sockets.append(socket)
        peers.append(peer)
        served.append(
            serveRDMALane(
                peer, trust: identity[0], share: identity[1], name: Data(name.utf8),
                count: UInt32(count + 1), index: UInt32(lane), client: gid(UInt8(0x60 + lane)),
                server: gid(UInt8(0x70 + lane)), readWrite: primary.shareWritable))
    }
    let table = credentials
    let outer = swapBrokerSpy(BrokerSpy { socket, _, _, _ in table[socket] })
    do { try primary.connectReadLaneSockets(sockets) } catch {
        fail("the lanes are admitted: \(error)")
    }
    swapBrokerSpy(outer)
    let lanes = primary.takeAdmittedLanes()
    check(lanes.count == count, "the admission connects each lane")
    for (lane, peer) in zip(lanes, peers) { lane.bindLane(takeServedLane(peer)) }
    return (lanes, peers, served)
}

/// Admits a write lane beside each of `primary`'s read lanes through the
/// production admission: the broker answers each write lane's socket with a
/// credential on its read lane's route, one of `routes` in the read lanes'
/// order, attaches the lane to that route's link to `peer` as a writer and
/// relays its control channel. Each write lane's server runs its handshake,
/// opens a write lane's channel on the link and then expects nothing but
/// doorbells. Returns each write lane's transfers, with the peer's end of
/// its control channel and the signal of its server's end.
func installWriteLanes(_ primary: StripeReader, routes: [AgentRoute], peer agentPeer: AgentPeer)
    -> (lanes: [LaneVerbs], peers: [Int32], served: [DispatchSemaphore])
{
    let identity = primary.identity
    let name = primary.shareName ?? ""
    var sockets: [String] = []
    var credentials: [String: BrokerCredential] = [:]
    var peers: [Int32] = []
    var served: [DispatchSemaphore] = []
    for (lane, route) in routes.enumerated() {
        let socket = brokerSocket(named: "WRITE\(lane)")
        let (laneEnd, peer) = socketPair()
        let credential = makeCredential(
            trust: identity[0], share: identity[1], name: name, descriptor: laneEnd,
            initialTCP: false)
        credential.peer = agentPeer
        credential.rdmaDevice = route.device
        credential.clientGID = route.client
        credential.serverGID = route.server
        credential.writeLane = true
        credentials[socket] = credential
        sockets.append(socket)
        peers.append(peer)
        served.append(
            serveRDMALane(
                peer, trust: identity[0], share: identity[1], name: Data(name.utf8),
                count: UInt32(routes.count), index: UInt32(lane), client: route.client,
                server: route.server, readWrite: true, writeLane: true))
    }
    let table = credentials
    let outer = swapBrokerSpy(BrokerSpy { socket, _, _, _ in table[socket] })
    do { try primary.connectWriteLaneSockets(sockets) } catch {
        fail("the write lanes are admitted: \(error)")
    }
    swapBrokerSpy(outer)
    check(primary.takeAdmittedLanes().count == routes.count, "the admission connects each write lane")
    return (peers.map { takeServedLane($0) }, peers, served)
}

// MARK: - The two-lane volume


/// A share volume over an RDMA session of two lanes, a primary and the lane
/// its admission connects, each attached to the Agent's link over its own
/// route to the fixture's peer, a made-up device each: lane zero's control
/// carries the metadata of one or two fixture files, 123 ("fixture") and 124
/// ("second"), each 48 MiB unless a run grows it, and each lane's DMA meets
/// the gate. The volume's condition is watched
/// (RotorFSVolumeStateHooks.swift), and its executor is marked.
final class ConcurrentFixture: @unchecked Sendable {
    var volume: FSVolume!
    var file: RotorFSFileItem!
    var secondFile: RotorFSFileItem!
    var lanes: [ConcurrentReader] = []
    let source: Source
    let secondSource: Source?
    let gate = Gate()
    /// The volume's condition, whose waits and parked locks the cases see.
    private(set) var volumeCondition: VolumeCondition!
    let trust = UUID()
    let share = UUID()
    let connection = UUID()
    /// The peer the fixture's links go to, which is no other fixture's.
    let peer = AgentPeer()
    /// The folder of lane zero, as the Agent's part holds it.
    private(set) var folder: AgentFolder!
    var expectedControlRetirements = 2
    /// Each lane's control as the fixture connected it, lane zero's first.
    private(set) var connectedControls: [Int32] = []
    /// The primary lane's performance page.
    let telemetryPath = "/private/tmp/rotorfs-concurrent-page-\(UUID().uuidString)"
    private var peers: [Int32] = []
    private var peerDone: [DispatchSemaphore] = []
    private var currentPrimaryPeerIndex = 0
    /// The session's write lanes, lane zero's first, when the fixture has
    /// them: each one's transfers on its read lane's link.
    private(set) var writers: [LaneVerbs] = []

    init(
        secondFile second: Bool = false, source: Source = oracleSource(),
        secondSource explicitSecondSource: Source? = nil,
        writeLanes: Bool = false, readOnly: Bool = false,
        observePrimary: ((RotorFSReaderRegion) -> Void)? = nil
    ) {
        self.source = source
        secondSource = second ? (explicitSecondSource ?? oracleSource(second: true)) : nil
        removeAtExit(telemetryPath)
        let gate = self.gate
        // A lane's DMA is the link's: a control may retire while the link
        // still carries cells of its lane, which the link then drops.
        controlRetirement.install { _ in gate.controlRetirements.add() }
        let lane = agentLane(to: peer, trust: trust, share: share)
        folder = lane.folder
        observePrimary?(lane.folder.region)
        let readerEnd = lane.readerEnd
        let peer = lane.peer
        peers.append(peer)
        peerDone.append(
            serveRDMALane(
                peer, trust: trust, share: share, name: Data("Test".utf8), count: 2, index: 0,
                client: clientGID, server: serverGID, readWrite: true
            ) { peer in serveLaneControl(peer, gate: gate, source: source) })
        let primary: ConcurrentReader
        do {
            primary = try ConcurrentReader(
                shareControlDescriptor: readerEnd,
                setup: rdmaSetup(
                    trust: trust, share: share, connection: connection, telemetryPath: telemetryPath,
                    lanes: 2, region: lane.folder.region))
        } catch {
            fail("lane zero connects: \(error)")
        }
        primary.bindLane(takeServedLane(peer))
        borrowedControls[0].arm(readerEnd)
        let admitted = installLanes(primary, count: 1, peer: self.peer)
        guard let lane = admitted.lanes[0] as? ConcurrentReader else {
            fail("the admission connects a lane of the primary's class")
        }
        borrowedControls[1].arm(lane.controlDescriptor)
        connectedControls = [readerEnd, lane.controlDescriptor]
        peers += admitted.peers
        peerDone += admitted.served
        if writeLanes {
            let laneOne = AgentRoute(device: "rdma_lane1", client: gid(0x61), server: gid(0x71))
            let installed = installWriteLanes(
                primary, routes: [fixtureRoute, laneOne], peer: self.peer)
            writers = installed.lanes
            peers += installed.peers
            peerDone += installed.served
        }
        lanes = [primary, lane]
        for (index, reader) in lanes.enumerated() {
            reader.firstSource = source
            reader.secondSource = secondSource
            reader.stripeCount = 2
            reader.stripeIndex = index
            reader.gate = gate
        }
        volume = makeVolume(lanes[0], root: directoryFacts(), name: "concurrent-test", readOnly: readOnly)
        file = openNamed("fixture")
        if second { secondFile = openNamed("second") }
        volumeCondition = VolumeCondition.of(volume)
        volumeCondition.watch()
    }

    func openNamed(_ name: String) -> RotorFSFileItem {
        guard let item = lookup(volume, root(volume), name) else {
            fail("the fixture finds \(name)")
        }
        check(open(volume, item) == nil, "the fixture opens \(name)")
        return item
    }

    /// Returns once every prior in-bounds, pre-opened read has been
    /// admitted, including pending same-lane jobs that must cancel without
    /// touching the transport.
    func awaitPreparation() {
        let prepared = DispatchSemaphore(value: 0)
        executor(volume).async { prepared.signal() }
        awaitSignal(prepared, "the volume's executor drains")
    }

    /// Holds the serial volume executor so a whole burst is scheduled before
    /// its first job starts, as when one pread's 1 MiB callbacks arrive
    /// together; signal the result to let it go.
    func holdExecutor() -> DispatchSemaphore {
        let holding = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        executor(volume).async {
            holding.signal()
            awaitSignal(release, "the case releases the executor")
        }
        awaitSignal(holding, "the executor is held")
        return release
    }

    /// Waits for each lane's control the fixture connected to retire, by its
    /// lane and descriptor. A failed family's cleanup closes them on the
    /// thread that ends its session, which may still be closing them after
    /// the case saw the session fail and its reads reply. A case waits
    /// before it arms another control on a lane.
    func awaitConnectedControlsRetired(
        _ what: String, file: StaticString = #fileID, line: UInt = #line
    ) {
        for (lane, descriptor) in connectedControls.enumerated() {
            let slot = borrowedControls[lane]
            awaitSignals(
                slot.retired, until: { !slot.unretired.contains(descriptor) },
                "\(what): lane \(lane)'s control on descriptor \(descriptor) retires",
                file: file, line: line)
        }
    }

    func retire() {
        gate.releaseLane(0)
        gate.releaseLane(1)
        if let volume { stop(volume) }
        lanes[0].invalidate()
        for lane in peers.indices {
            awaitSignal(peerDone[lane], "lane \(lane)'s server ends")
            _ = Darwin.close(peers[lane])
        }
        // Each control the case armed closes on the thread that ends its
        // session, which may still run after the case's last step and after
        // the control's server ended. The fixture waits for each one's
        // retirement by its lane and descriptor, and reads the count once
        // every one has retired.
        for (lane, slot) in borrowedControls.enumerated() {
            awaitSignals(
                slot.retired, until: { slot.unretired.isEmpty },
                "lane \(lane)'s controls on descriptors \(slot.unretired) retire")
        }
        check(
            gate.controlRetirements.count == expectedControlRetirements,
            "\(expectedControlRetirements) controls retire, not \(gate.controlRetirements.count)")
        controlRetirement.install(nil)
        volumeCondition.unwatch()
        file = nil
        secondFile = nil
        volume = nil
        removeTemporaryPath(telemetryPath)
    }

    /// The Agent's part of a resume of lane zero: the lane the resume
    /// replaces leaves its link first, as the Agent's broker stops a relay
    /// before it attaches again, and the new lane attaches to the link to
    /// the fixture's peer, a new one when that was the link's last lane.
    func resumeLane() -> AgentLane {
        folder.detach()
        let lane = agentLane(to: peer, trust: trust, share: share)
        folder = lane.folder
        return lane
    }

    func disconnectLane(_ lane: Int) {
        check(shutdown(peers[lane], SHUT_RDWR) == 0, "lane \(lane)'s server ends its channel")
    }

    func disconnectCurrentPrimary() {
        disconnectLane(currentPrimaryPeerIndex)
    }

    /// Resumes the failed primary lane through the volume's broker poll (which
    /// runs `Kind::Resume(Some(grant))` on the serial executor) onto a fresh
    /// single-lane RDMA attachment (with its required metadata sibling) backed
    /// by `serveLaneControl`.
    func resumePrimaryThroughBroker(
        observe: (@Sendable (RotorFSReaderRegion) -> Void)? = nil
    ) {
        let primary = lanes[0]
        check(primary.sessionFailed, "a broker resume needs a failed primary session")
        folder.detach()
        let (laneEnd, resumedPeer) = socketPair()
        let (metaEnd, metaPeer) = socketPair()
        let metadataSocket = brokerSocket(named: "METRES")
        let credential = makeCredential(
            trust: trust, share: share, name: "Test", descriptor: laneEnd, initialTCP: false)
        credential.peer = peer
        credential.metadataSocket = metadataSocket
        let sibling = makeCredential(
            trust: trust, share: share, name: "Test", descriptor: metaEnd, initialTCP: false)
        sibling.dataLane = false
        let gate = self.gate
        let source = self.source
        let trust = self.trust
        let share = self.share
        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let lane = serveRDMAHandshake(
                resumedPeer, trust: trust, share: share, name: Data("Test".utf8), count: 1,
                index: 0, client: clientGID, server: serverGID, readWrite: true,
                afterHello: {
                    if let observe, let attached = credential.folder {
                        observe(attached.region)
                    }
                })
            serveLaneControl(resumedPeer, gate: gate, source: source)
            lane.close()
            served.signal()
        }
        let metaServed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            serveMetadataHandshake(
                metaPeer, trust: trust, share: share,
                parentID: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)),
                parentSecret: [UInt8](repeating: 0x42, count: Int(TLShareSessionSecretBytes)),
                writable: true, fault: 0, reached: nil, release: nil)
            serveLaneControl(metaPeer, gate: gate, source: source)
            metaServed.signal()
        }
        currentPrimaryPeerIndex = peers.count
        peers.append(resumedPeer)
        peerDone.append(served)
        peers.append(metaPeer)
        peerDone.append(metaServed)
        let pendingPrimary = Mutex<BrokerCredential?>(credential)
        let pendingSibling = Mutex<BrokerCredential?>(sibling)
        let connection = self.connection
        let outer = swapBrokerSpy(
            BrokerSpy { path, _, requested, readerDescriptor in
                guard requested == connection else { return nil }
                if path == brokerSocketPath() {
                    return pendingPrimary.withLock {
                        guard let next = $0 else { return nil }
                        $0 = nil
                        borrowedControls[0].arm(readerDescriptor)
                        return next
                    }
                }
                if path == metadataSocket {
                    return pendingSibling.withLock {
                        let next = $0
                        $0 = nil
                        return next
                    }
                }
                return nil
            })
        check(
            eventually { !primary.sessionFailed },
            "the volume's broker resume rebinds the primary session")
        swapBrokerSpy(outer)
        if let attached = credential.folder {
            folder = attached
        }
        primary.bindLane(takeServedLane(resumedPeer))
        expectedControlRetirements += 1
        primary.stripeCount = 1
        primary.stripeIndex = 0
        awaitPreparation()
    }

    /// Sets a file's observation time to zero, as a stale observation is.
    func expire(_ item: RotorFSFileItem) {
        volumeCondition.withLock { item.file.observedAt = 0 }
    }

    /// Every stream a read or its retirement admitted, including one
    /// chained range, and every read's closing ACK: the Agent's part sends
    /// it as the read's last cell lands, which the reader does not wait
    /// for.
    func settle() {
        for lane in lanes {
            for _ in 0..<3 { lane.streamQueue.sync {} }
        }
        check(
            eventually { lanes.allSatisfy { $0.verbs?.idle ?? true } },
            "each lane's server has every read's closing ACK")
    }
}

/// Lane zero's control: the metadata of the fixture's files. Reads leave on
/// the lanes' queue pairs, so lane one's control carries nothing but
/// doorbells.
private func serveLaneControl(_ peer: Int32, gate: Gate, source: Source) {
    autoreleasepool {
        while let request = nextRequest(peer) {
            check(
                host32(request.magic) == UInt32(TLShareRequestMagic)
                    && host32(request.version) == UInt32(TLShareProtocolVersion),
                "a lane control request's framing")
            guard let pathBytes = receiveBytes(peer, Int(host32(request.pathLength))) else {
                fail("the request's path")
            }
            let path = String(decoding: pathBytes, as: UTF8.self)
            guard let secondBytes = receiveBytes(peer, Int(host32(request.secondPathLength)))
            else {
                fail("the request's second path")
            }
            let secondPath = String(decoding: secondBytes, as: UTF8.self)
            let reqHandle = host64(request.handle)
            let operation = host32(request.operation)
            let (firstName, secondName, subName, currentFirstSize, handleItem) = gate.locked {
                (
                    gate.firstName, gate.secondName, gate.subName,
                    gate.firstSize ?? UInt64(source.count),
                    reqHandle != 0 ? gate.handleItems[reqHandle] : nil
                )
            }
            let nestedPath = "\(subName)/nested"
            let isRoot =
                (operation == TLShareOperationLookup.rawValue
                    || operation == TLShareOperationStat.rawValue)
                && reqHandle == 0 && path.isEmpty
            let itemID: UInt64
            if isRoot {
                itemID = 1
            } else if let handleItem {
                itemID = handleItem
            } else if path == subName {
                itemID = 4
            } else if path == nestedPath {
                itemID = 5
            } else if let secondName, path == secondName {
                itemID = 3
            } else if path == firstName {
                itemID = 2
            } else if reqHandle == 124 || path.hasSuffix("second") {
                itemID = 3
            } else {
                itemID = 2
            }
            var answer = response(for: request)
            if itemID == 1 || itemID == 4 {
                answer.itemType = wire32(TLShareItemTypeDirectory)
                answer.itemID = wire64(itemID)
                answer.parentID = wire64(1)
                answer.mode = wire32(0o755)
                answer.linkCount = wire32(itemID == 4 ? 2 : 1)
            } else {
                let fileSize = itemID == 2 ? currentFirstSize : UInt64(source.count)
                answer.itemType = wire32(TLShareItemTypeFile)
                answer.itemID = wire64(itemID)
                answer.parentID = wire64(itemID == 5 ? 4 : 1)
                answer.size = wire64(fileSize)
                answer.allocatedSize = wire64(fileSize)
                answer.mode = wire32(0o600)
                answer.linkCount = wire32(1)
            }
            // A reply samples the share's space once the last sample is a
            // second old, so a StatFS may come at any time. So may a poll of
            // the change journal: the removals switch, on for an executable
            // with no App Group, polls it from a second after the volume's
            // first operation. Only file metadata counts.
            if operation != TLShareOperationStatFS.rawValue
                && operation != TLShareOperationChanges.rawValue
            {
                gate.metadata.add()
            }
            var replyName: String?
            switch operation {
            case TLShareOperationChanges.rawValue:
                // This share keeps no journal.
                answer.status = wire32(ENOTSUP)
            case TLShareOperationStatFS.rawValue:
                gate.samples.add()
                answer.mode = wire32(TLShareCaseSensitive)
                answer.allocatedSize = wire64(4096)
                answer.totalBytes = wire64(UInt64(1) << 40)
                answer.freeBytes = wire64(UInt64(1) << 39)
            case TLShareOperationLookup.rawValue:
                if !isRoot {
                    let name: String =
                        switch itemID {
                        case 4: subName
                        case 5: "nested"
                        case 3: secondName ?? "second"
                        default: firstName
                        }
                    answer.payloadLength = wire32(name.utf8.count)
                    replyName = name
                }
                if gate.holdLookup.exchange(false, ordering: .sequentiallyConsistent) {
                    gate.lookupArrived.signal()
                    awaitSignal(gate.lookupReleased, "the case releases the lookup's answer")
                }
            case TLShareOperationOpen.rawValue:
                let wantsWrite =
                    (host32(request.flags) & UInt32(TLShareRequestFlagOpenWrite)) != 0
                if wantsWrite
                    && gate.failNextWriteOpen.exchange(false, ordering: .sequentiallyConsistent)
                {
                    answer.status = wire32(EACCES)
                } else {
                    let handle = gate.allocateHandle(forItem: itemID)
                    answer.handle = wire64(handle)
                }
            case TLShareOperationStat.rawValue, TLShareOperationSynchronize.rawValue,
                TLShareOperationRemove.rawValue:
                break
            case TLShareOperationRename.rawValue:
                if !secondPath.isEmpty {
                    gate.locked {
                        if itemID == 4 {
                            gate.subName = secondPath
                        } else if itemID == 2 {
                            if gate.secondName == secondPath { gate.secondName = nil }
                            gate.firstName = secondPath
                        } else if itemID == 3 {
                            gate.secondName = secondPath
                        }
                    }
                    let base = secondPath.split(separator: "/").last.map(String.init) ?? secondPath
                    answer.payloadLength = wire32(base.utf8.count)
                    replyName = base
                }
            case TLShareOperationTruncate.rawValue:
                let newSize = host64(request.length)
                if itemID == 2 {
                    gate.locked { gate.firstSize = newSize }
                }
                answer.size = request.length
                answer.allocatedSize = request.length
            case TLShareOperationClose.rawValue:
                gate.locked { _ = gate.handles.remove(reqHandle) }
                gate.closes.add()
            default:
                fail("unexpected fixture metadata operation \(operation)")
            }
            if !sendRecord(peer, answer) { break }
            if let replyName, !replyName.isEmpty, !sendBytes(peer, Array(replyName.utf8)) {
                break
            }
        }
    }
}

// MARK: - Driving the fixture

/// A read of the fixture's first file into `buffer`, whose length is the
/// read's.
func concurrentRead(
    _ f: ConcurrentFixture, _ offset: Int, _ buffer: GuardedBuffer,
    _ reply: @escaping @Sendable (FSReadFileResult?, NSError?) -> Void
) {
    startRead(f.volume, f.file, offset, buffer, reply)
}

/// Starts a read of `item` into `buffer`, whose length is the read's, and
/// returns at once. The buffer keeps the byte count the reply reports; the
/// reply holds it no longer than the volume does.
func startRead(
    _ volume: FSVolume, _ item: FSItem, _ offset: Int, _ buffer: GuardedBuffer,
    _ reply: @escaping @Sendable (FSReadFileResult?, NSError?) -> Void
) {
    handler(volume).read(
        from: item, at: off_t(offset), length: buffer.requested, into: buffer.buffer
    ) { [weak buffer] result, error in
        buffer?.reported = result?.actuallyRead
        reply(result, error as NSError?)
    }
}

/// Metadata on a file waits for every lane holding one of its reads: once
/// it replies, those lanes ended, whenever their callbacks replied.
func requestAttributes(
    _ volume: FSVolume, _ item: FSItem, expectFailure: Bool = false, _ done: DispatchSemaphore,
    file: StaticString = #fileID, line: UInt = #line
) {
    handler(volume).getAttributes(FSItem.GetAttributesRequest(), of: item, context: testContext()) {
        result, error in
        check(
            expectFailure ? (result == nil && error != nil) : (result != nil && error == nil),
            "attributes \(expectFailure ? "fail" : "succeed"): \(code(error))", file: file,
            line: line)
        done.signal()
    }
}

/// Signals `ended` once every lane holding a read of `item` ended,
/// whenever its callbacks replied: an empty operation waits behind the
/// file's read barrier, with no server round trip. It runs on the volume's
/// serial executor, behind the operations queued before it.
func signalLanesEnded(_ volume: FSVolume, _ item: FSItem, _ ended: DispatchSemaphore) {
    volume.submit(
        { { ended.signal() } }, items: [item], global: false,
        readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
        rejected: { _ in fail("barrier rejected") })
}

/// Returns once every lane holding a read of `item` ended (`signalLanesEnded`).
func awaitLanes(_ volume: FSVolume, _ item: FSItem) {
    let ended = DispatchSemaphore(value: 0)
    signalLanesEnded(volume, item, ended)
    awaitSignal(ended, "the file's lanes end")
}

/// The file offset of a fixture lane's lane-local byte.
func laneOffset(_ lane: Int, _ logical: Int) -> Int {
    (logical / stripeBytes * 2 + lane) * stripeBytes + logical % stripeBytes
}

/// Whether `signal` has arrived, without waiting.
func arrived(_ signal: DispatchSemaphore) -> Bool { signal.wait(timeout: .now()) == .success }

/// Ends the hold a failed family of two lanes put on the volume
/// (laneLossHold), whose settle the case keeps in `settle` and times on
/// `clock`, both taken before the failure: once the settle is scheduled,
/// the reply `held` that the hold keeps back has not arrived; the case then
/// moves the clock past the settle, queues its job and waits for the reply.
func endLaneLossHold(
    _ clock: RawClock, _ settle: HeldDelays, _ held: DispatchSemaphore, _ what: String,
    file: StaticString = #fileID, line: UInt = #line
) {
    awaitSignal(
        settle.kept, "the failure holds the volume and schedules its settle", file: file,
        line: line)
    check(!arrived(held), "\(what) waits out the hold", file: file, line: line)
    clock.advance(by: laneLossSettle)
    settle.end()
    awaitSignal(held, "the settle ends the hold for \(what)", file: file, line: line)
    clock.release()
}
