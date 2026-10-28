import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The fixtures the volume concurrency cases share: readers whose sessions
// this executable serves on socket pairs and whose RDMA transports run over
// made-up verbs (RotorFSVolumeVerbs.swift), the servers of RDMA lanes and
// metadata siblings, which the file system suite's RDMA mounts meet too, the
// gate that holds each lane's DMA, the volume's own state lock replaced by
// one that reports its waits, the file oracle and the caller's buffers, and
// the two-lane volume most cases run over.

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

/// An RDMA lane rings before an uplink step after an idle pause: a bare
/// request with a fresh ID, no body and no reply. A share peer consumes it;
/// cases treat it as noise between the requests they check.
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
/// arrive here while the teardown still runs. A peer that never closes still
/// fails, two seconds later, and anything but an empty channel (or
/// doorbells) fails at once.
func checkPeerClosed(_ descriptor: Int32, file: StaticString = #fileID, line: UInt = #line) {
    for _ in 0..<100 {
        consumeDoorbells(descriptor)
        var byte: UInt8 = 0
        errno = 0
        let peeked = recv(descriptor, &byte, 1, MSG_DONTWAIT)
        if peeked == 0 { return }
        check(
            peeked == -1 && (errno == EAGAIN || errno == EWOULDBLOCK),
            "the channel holds nothing before its end", file: file, line: line)
        usleep(20_000)
    }
    fail("the peer end of the share control channel never closed", file: file, line: line)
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
/// `name`'s UTF-8.
func shareConfig(
    trust: UUID, share: UUID, status: Int32 = 0, transport: TLShareTransport = TLShareTransportTCP,
    readWrite: Bool = true, name: Data = Data("Test".utf8)
) -> TLShareConfigWire {
    var config = TLShareConfigWire()
    config.magic = wire32(TLShareConfigMagic)
    config.version = wire32(TLShareProtocolVersion)
    config.status = wire32(status)
    config.grantedFlags = wire32(status == 0 && readWrite ? TLShareFlagReadWrite : 0)
    config.slotBytes = wire32(TLShareSlotBytes)
    config.depth = wire32(TLShareDepth)
    config.maximumRetries = wire32(TLShareMaximumRetries)
    config.ackEveryBatches = wire32(TLShareAckEveryBatches)
    config.nameLength = wire32(name.count)
    config.selectedTransport = transport.rawValue.bigEndian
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

/// A share server's side of an RDMA read lane's handshake: the hello of lane
/// `index` of `count`, whose route's GIDs are `client` and `server` and which
/// a lane past the primary sends with its primary's session, asking for
/// write access when `readWrite`; the share's configuration, named `name`,
/// granting the access asked for; the queue pairs' peer records; and the
/// route proof. Then `serving` serves the channel's requests until the
/// reader ends the channel, or with none, nothing but doorbells may come
/// before that end.
func serveRDMALane(
    _ descriptor: Int32, trust: UUID, share: UUID, name: Data, count: UInt32, index: UInt32,
    client: Data, server: Data, readWrite: Bool = false,
    serving: (@Sendable (Int32) -> Void)? = nil
) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        var hello = TLShareHelloWire()
        check(receiveRecord(descriptor, &hello), "the lane's hello")
        var expected = TLShareHelloWire()
        expected.magic = wire32(TLShareHelloMagic)
        expected.version = wire32(TLShareProtocolVersion)
        expected.requestedFlags = wire32(
            (readWrite ? UInt32(TLShareFlagReadWrite) : 0) | UInt32(TLShareFlagStripedRead))
        expected.reserved = (count << 16 | index).bigEndian
        fill(&expected.trustID, with: bytes(of: trust))
        fill(&expected.shareID, with: bytes(of: share))
        if index != 0 {
            fill(
                &expected.sessionID,
                with: [UInt8](repeating: 0x41, count: Int(TLShareSessionIDBytes)))
            fill(
                &expected.sessionSecret,
                with: [UInt8](repeating: 0x42, count: Int(TLShareSessionSecretBytes)))
        }
        fill(&expected.clientGID, with: client)
        fill(&expected.serverGID, with: server)
        // The whole record: the lane's place, its primary's session and its
        // route's GIDs.
        check(bytes(of: hello) == bytes(of: expected), "lane \(index)'s hello record")
        let config = shareConfig(
            trust: trust, share: share, transport: TLShareTransportRDMA, readWrite: readWrite,
            name: name)
        check(sendRecord(descriptor, config), "the lane's configuration")
        var peer = TLSharePeerWire()
        check(receiveRecord(descriptor, &peer), "the lane's peer record")
        check(
            host32(peer.magic) == UInt32(TLSharePeerMagic)
                && host32(peer.version) == UInt32(TLShareProtocolVersion)
                && bytes(of: peer.gid) == Array(client), "the lane's peer record names its route")
        fill(&peer.gid, with: server)
        check(sendRecord(descriptor, peer), "the server's peer record")
        serveRouteProof(descriptor, client: client, server: server)
        if let serving {
            serving(descriptor)
        } else {
            check(nextRequest(descriptor) == nil, "the lane's channel carries no request")
        }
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

/// The record a credential is in Rust's hands, for a direct rebind.
func brokerValue(_ credential: BrokerCredential) -> RotorFSBrokerCredential {
    let wire = brokerResponse(credential)
    var value = RotorFSBrokerCredential()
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
    /// any volume, as the reader would on a granted resume.
    func rebind(_ credential: BrokerCredential) -> RotorFSReaderFailure? {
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

/// A reader whose transport is a fixture's (installTransport): its
/// receives fill from a file oracle striped over `stripeCount` lanes, this
/// lane being `stripeIndex`. The production assembly reads lane-local
/// ranges; this stand-in replaces only the receive data, while admission,
/// RDMA frame validation and lifecycle stay the production code's. It is
/// not evidence of hardware throughput. It is its Rust reader's native
/// owner, as the extension's RotorFSShareReader is, and keeps what the core
/// hands an owner the same way (RotorFSReaderNativeIO); its route, lane
/// construction and transport retirement pass through methods a case can
/// watch. The queues its core creates are captured at its creation.
class StripeReader: NSObject, ReaderOwner, QueueCapturing, @unchecked Sendable {
    /// The Rust reader, which this owner destroys when it goes.
    private(set) var core: OpaquePointer!
    // Guarded by the reader's monitor, as the extension's owner keeps them.
    private var route = RotorFSReaderRoute()
    private var device: UnsafeMutablePointer<CChar>?
    private var rdma: OpaquePointer?
    private var view: UnsafeMutablePointer<UnsafePointer<RotorFSRDMAResources>?>!
    private let queueLock = NSLock()
    private var queues: [DispatchQueue?] = [nil, nil, nil, nil]
    /// Its trust, share and connection, as its creation named them.
    private(set) var identity: [UUID] = []
    var endpoint: EndpointOwner?
    var verbs: ReadVerbs?
    var source: Source?
    var stripeCount = 0
    var stripeIndex = 0
    private var arrivalOffset: UInt64 = 0
    private var arrivalLength: UInt64 = 0
    private var arrivalRequest: UInt64 = 0
    private var arrivalSequence: UInt64 = 0
    private var arrivalCount: UInt32 = 0
    private var arrivalBank: UInt32 = 0
    private var arrivalPosted = false
    /// The lanes a lane admission connects in place of new readers.
    @Guarded var prebuiltLanes: [StripeReader]? = nil
    /// Whether the reader may open an RDMA endpoint now.
    @Guarded var forbidEndpoint = false

    /// The reader's own initializer, which every kind of fixture reader
    /// connects through: a primary of one lane, with the share and broker
    /// `setup` names, over the control channel `shareControlDescriptor`,
    /// which the call consumes.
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
            view = RotorFSReaderBorrowStorage(core).transport
            return RotorFSReaderConnect(core, shareControlDescriptor, &failure)
        }
        if !connected {
            RotorFSReaderCleanup(core)
            throw RotorFSReaderError(failure, operation: "connection").error
        }
    }

    deinit {
        RotorFSReaderDestroyCore(core)
        device?.deallocate()
    }

    func rustOwner() -> OpaquePointer { core }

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

    /// The route a resumed credential selects, and the device name it
    /// lends.
    private func select(_ route: RotorFSReaderRoute) {
        self.route = route
        device?.deallocate()
        device = nil
        let length = min(route.device.length, 64)
        if length != 0 {
            let text = UnsafeMutablePointer<CChar>.allocate(capacity: length + 1)
            text.initialize(repeating: 0, count: length + 1)
            withUnsafeBytes(of: route.device.bytes) {
                UnsafeMutableRawPointer(text).copyMemory(from: $0.baseAddress!, byteCount: length)
            }
            device = text
        }
    }

    /// Gives the idle reader the route a full RDMA handshake records: the
    /// device asked for and the GIDs selected.
    func selectRoute(device: String, client: Data, server: Data) {
        var route = RotorFSReaderRoute()
        let name = Array(device.utf8)
        withUnsafeMutableBytes(of: &route.device.bytes) { $0.copyBytes(from: name) }
        route.device.length = name.count
        for (field, gid) in [(\RotorFSReaderRoute.client, client), (\.server, server)] {
            route[keyPath: field].present = true
            route[keyPath: field].length = gid.count
            withUnsafeMutableBytes(of: &route[keyPath: field].bytes) { $0.copyBytes(from: gid) }
        }
        select(route)
    }

    /// The device the reader's endpoint opens.
    private func endpointDeviceName() -> UnsafePointer<CChar>? {
        check(!forbidEndpoint, "metadata attachment must not allocate an RDMA endpoint")
        return UnsafePointer(device)
    }

    /// Takes the owner a handshake's endpoint created and publishes its
    /// view in the core's slot.
    func publish(_ setup: UnsafePointer<RotorFSEndpointSetup>) {
        rdma = setup.pointee.created.owner
        view.pointee = RotorFSRDMAOwnerView(rdma)
    }

    /// Hands the transport back, as the reader's cleanup takes it.
    private func takeTransport() -> OpaquePointer? {
        willRetireTransport()
        return takeOwnTransport()
    }

    /// Before the reader's cleanup takes its transport back.
    func willRetireTransport() {}

    /// The transport, taken back as cleanup takes it, with no case watching.
    func takeOwnTransport() -> OpaquePointer? {
        defer { rdma = nil }
        view?.pointee = nil
        return rdma
    }

    /// The lane reader an admission connects: one of `prebuiltLanes`.
    private func lane(_ configuration: RotorFSReaderConfig, descriptor: Int32) -> RotorFSReaderChild {
        guard let lanes = prebuiltLanes else { fail("a fixture's lanes are prebuilt") }
        _ = Darwin.close(descriptor)
        let lane = lanes[Int(configuration.laneIndex) - 1]
        return RotorFSReaderChild(native: Unmanaged.passRetained(lane).toOpaque(), core: lane.core)
    }

    private static let io = RotorFSReaderNativeIO(
        release: { owner in Unmanaged<AnyObject>.fromOpaque(owner!).release() },
        route: { owner in borrow(owner) { $0.route } },
        select: { owner, route in borrow(owner) { $0.select(route!.pointee) } },
        device: { owner in borrow(owner) { $0.endpointDeviceName() } },
        publish: { owner, setup in borrow(owner) { $0.publish(setup!) } },
        take: { owner in borrow(owner) { $0.takeTransport() } },
        child: { owner, configuration, _, descriptor, _ in
            borrow(owner) { $0.lane(configuration!.pointee, descriptor: descriptor) }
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

    // The server's side of the reader's transfers (RotorFSVolumeVerbs.swift).

    func willPostRead() -> Bool { true }

    func postReceives(
        count: UInt32, requestID: UInt64, firstSequence: UInt64, bank: UInt32,
        request: TLShareRequestWire
    ) -> Bool {
        check(!arrivalPosted && host64(request.requestID) == requestID, "one group in flight")
        arrivalOffset = host64(request.offset)
        arrivalLength = host64(request.length)
        arrivalRequest = requestID
        arrivalSequence = firstSequence
        arrivalCount = count
        arrivalBank = bank
        arrivalPosted = true
        return true
    }

    func pollReceives(_ count: UInt32) -> Bool {
        check(arrivalPosted && count == arrivalCount, "the posted group completes")
        guard let slab = transportView(self)?.pointee.slab else {
            fail("the reader holds its slab")
        }
        for slot in 0..<Int(count) {
            let sequence = arrivalSequence + UInt64(slot)
            let logical = Int(arrivalOffset) + Int(sequence) * payloadBytes
            let length = Int(
                min(arrivalLength - sequence * UInt64(payloadBytes), UInt64(payloadBytes)))
            let frame = slab + (Int(arrivalBank) * rangeDepth + slot) * slotBytes
            let payload = frame + dataHeaderBytes
            if let source {
                var filled = 0
                while filled < length {
                    let at = logical + filled
                    let position =
                        (at / stripeBytes * stripeCount + stripeIndex) * stripeBytes + at
                        % stripeBytes
                    let chunk = min(length - filled, stripeBytes - at % stripeBytes)
                    check(position + chunk <= source.count, "the oracle covers the stripe")
                    (payload + filled).copyMemory(from: source.base + position, byteCount: chunk)
                    filled += chunk
                }
            } else {
                payload.initializeMemory(as: UInt8.self, repeating: 0, count: length)
            }
            frame.storeBytes(
                of: dataHeader(
                    request: arrivalRequest, sequence: sequence, offset: UInt64(logical),
                    payload: UnsafeRawBufferPointer(start: payload, count: length)),
                as: TLShareDataHeader.self)
        }
        arrivalPosted = false
        return true
    }

    func sendReadAcknowledgement(_ ack: TLShareUplinkWire) -> Bool {
        check(ack.ackStatus == 0, "a read ACK succeeds")
        return true
    }

    func completeReadBatch(_ verbs: ReadVerbs) -> Bool {
        fail("only a concurrent reader serves a batch")
    }

    func observeReadRequest(_ record: ReadRecord) {}
}

/// What each lane's DMA meets: a gate that holds it until a case releases
/// the lane or permits its next arrival, and what the lanes' servers saw.
final class Gate: @unchecked Sendable {
    let condition = NSCondition()
    // Guarded by `condition`.
    var arrivals = [0, 0]
    var active = [0, 0]
    var maximumActive = 0
    var released = [false, false]
    var permits = [0, 0]
    var readRequests: [[ReadRecord]] = [[], []]
    var handles = Set<UInt64>()
    let reads = [Counter(), Counter()]
    let metadata = Counter()
    let closes = Counter()
    let resourceRetirements = Counter()
    let controlRetirements = Counter()
    let batches = [Counter(), Counter()]
    let batchEntries = [Counter(), Counter()]
    let batchAcks = [Counter(), Counter()]
    let retryAcks = Counter()
    let successorAcks = Counter()

    func locked<Result>(_ body: () -> Result) -> Result {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    /// Waits for the lane's `count`th arrival, and for its first read.
    func waitForArrivals(_ count: Int, lane: Int, file: StaticString = #fileID, line: UInt = #line)
    {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: 5)
        while arrivals[lane] < count || reads[lane].count == 0 {
            check(
                condition.wait(until: deadline), "lane \(lane) arrival \(count)", file: file,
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
}

/// The lanes of the two-lane volume most cases run over: each lane's DMA
/// meets the gate, its receives fill from its file's oracle, and its server
/// checks each READ, BATCH and ACK.
final class ConcurrentReader: StripeReader, @unchecked Sendable {
    var gate: Gate?
    var firstSource: Source?
    var secondSource: Source?
    @Guarded var failCompletion = false
    @Guarded var failBatchCompletion = false
    @Guarded var corruptBatchSequence: UInt64 = 0
    @Guarded var corruptBatchRemaining = 0
    /// Signalled after a watch event that finds the session failed.
    @Guarded var failedWatch: DispatchSemaphore? = nil
    @Guarded var metadataFailedWatch: DispatchSemaphore? = nil
    @Guarded var beforeReadPost: (@Sendable () -> Bool)? = nil
    @Guarded var beforeOrdinaryAck: (@Sendable (TLShareUplinkWire) -> Void)? = nil
    @Guarded var beforeBatchAck: (@Sendable (TLShareUplinkWire) -> Void)? = nil

    override func willPostRead() -> Bool {
        (beforeReadPost?() ?? true) && super.willPostRead()
    }

    override func watchEventDelivered(metadata: Bool) {
        let observed = metadata ? metadataFailedWatch : failedWatch
        if let observed, sessionFailed { observed.signal() }
    }

    override func postReceives(
        count: UInt32, requestID: UInt64, firstSequence: UInt64, bank: UInt32,
        request: TLShareRequestWire
    ) -> Bool {
        let handle = host64(request.handle)
        check(
            handle == 123 || (handle == 124 && secondSource != nil), "a read names a fixture file")
        source = handle == 123 ? firstSource : secondSource
        return super.postReceives(
            count: count, requestID: requestID, firstSequence: firstSequence, bank: bank,
            request: request)
    }

    override func willRetireTransport() {
        guard let gate else { return }
        gate.locked {
            check(gate.active == [0, 0], "no DMA is in flight when a transport retires")
            gate.resourceRetirements.add()
        }
    }

    /// One registered receive owner per lane: the DMA arrives at the gate,
    /// waits for its lane's release or permit, then completes.
    private func completeDMA(_ complete: () -> Bool) -> Bool {
        guard let gate else { fail("the lane has its gate") }
        let lane = stripeIndex
        gate.condition.lock()
        gate.active[lane] += 1
        check(gate.active[lane] == 1, "one registered receive owner per lane")
        gate.arrivals[lane] += 1
        gate.maximumActive = max(gate.maximumActive, gate.active[0] + gate.active[1])
        gate.condition.broadcast()
        let deadline = Date(timeIntervalSinceNow: 5)
        while !gate.released[lane] && gate.arrivals[lane] > gate.permits[lane] {
            check(gate.condition.wait(until: deadline), "the case releases lane \(lane)")
        }
        gate.condition.unlock()
        let result = !failCompletion && complete()
        gate.locked {
            gate.active[lane] -= 1
            gate.condition.broadcast()
        }
        return result
    }

    override func pollReceives(_ count: UInt32) -> Bool {
        completeDMA { super.pollReceives(count) }
    }

    override func completeReadBatch(_ verbs: ReadVerbs) -> Bool {
        completeDMA {
            if failBatchCompletion { return false }
            for index in 0..<Int(verbs.posted) {
                let sequence = verbs.sequence + UInt64(index)
                let entry = verbs.record.entries[Int(sequence)]
                let handle = host64(entry.handle)
                let logical = Int(host64(entry.offset))
                let length = Int(host32(entry.length))
                check(
                    handle == 123 || (handle == 124 && secondSource != nil),
                    "a batch names a fixture file")
                guard let source = handle == 123 ? firstSource : secondSource,
                    let frame = verbs.receiveSlots[index]
                else { fail("a batch entry's oracle and receive") }
                let payload = frame + dataHeaderBytes
                var copied = 0
                while copied < length {
                    let at = logical + copied
                    let physical =
                        (at / stripeBytes * stripeCount + stripeIndex) * stripeBytes + at
                        % stripeBytes
                    let count = min(length - copied, stripeBytes - at % stripeBytes)
                    check(
                        physical <= source.count && count <= source.count - physical,
                        "the oracle covers the entry")
                    (payload + copied).copyMemory(from: source.base + physical, byteCount: count)
                    copied += count
                }
                frame.storeBytes(
                    of: dataHeader(
                        request: verbs.requestID, sequence: sequence, offset: UInt64(logical),
                        payload: UnsafeRawBufferPointer(start: payload, count: length)),
                    as: TLShareDataHeader.self)
                if corruptBatchRemaining > 0 && sequence == corruptBatchSequence {
                    payload.storeBytes(
                        of: payload.load(fromByteOffset: length / 2, as: UInt8.self) ^ 1,
                        toByteOffset: length / 2, as: UInt8.self)
                    corruptBatchRemaining -= 1
                }
            }
            return true
        }
    }

    override func sendReadAcknowledgement(_ ack: TLShareUplinkWire) -> Bool {
        guard let verbs, let gate else { fail("the lane has its transfers and gate") }
        if verbs.ackEntryCount == 0 {
            beforeOrdinaryAck?(ack)
            return super.sendReadAcknowledgement(ack)
        }
        check(
            verbs.awaitingAck && host64(ack.ackRequestID) == verbs.ackRequestID,
            "a batch ACK names its transaction")
        beforeBatchAck?(ack)
        let next = host64(ack.ackNext)
        if host32(ack.ackStatus) == UInt32(EBADMSG) {
            // A successor's first group, if one went, was absorbed: no
            // successor receive sits ahead of the retried suffix.
            check(verbs.requestID == verbs.ackRequestID, "a retry ACK's receives are its own")
            check(next < UInt64(verbs.ackEntryCount), "a retry resumes inside its batch")
            gate.retryAcks.add()
        } else {
            check(
                ack.ackStatus == 0 && next == UInt64(verbs.ackEntryCount), "a batch's success ACK")
            // A successor sent behind this transaction has its first group
            // posted behind this ACK.
            if verbs.following {
                check(verbs.requestID != verbs.ackRequestID, "the successor's group is posted")
                gate.successorAcks.add()
            } else {
                check(
                    verbs.requestID == verbs.ackRequestID, "the ACK's own group was the last posted"
                )
            }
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
        let request = record.request
        func named(_ handle: UInt64) -> Bool {
            (handle == 123 || (second && handle == 124))
                && gate.locked { gate.handles.contains(handle) }
        }
        if record.operation == TLShareOperationReadBatch.rawValue {
            let count = Int(record.count)
            check(count > 0 && count <= batchMaximum && request.requestID != 0, "a batch's count")
            check(
                request.handle == 0 && request.generation == 0 && request.offset == 0
                    && request.flags == 0
                    && request.mode == 0 && request.pathLength == 0 && request.secondPathLength == 0
                    && request.reserved == 0, "a batch request carries only its count")
            check(record.entries.count == count, "a batch carries its entries")
            for entry in record.entries {
                let offset = Int(host64(entry.offset))
                let length = Int(host32(entry.length))
                check(
                    named(host64(entry.handle)) && entry.reserved == 0,
                    "a batch entry names an open fixture file")
                check(length > 0 && length <= payloadBytes, "a batch entry's length")
                check(
                    offset <= source.count / 2 && length <= source.count / 2 - offset,
                    "a batch entry within its lane")
            }
            gate.batches[lane].add()
            gate.batchEntries[lane].add(count)
        } else {
            check(
                record.operation == TLShareOperationRead.rawValue && record.entries.isEmpty,
                "a lane reads with READ or BATCH")
            check(named(host64(request.handle)), "a read names an open fixture file")
        }
        gate.reads[lane].add()
        gate.locked {
            gate.readRequests[lane].append(record)
            gate.condition.broadcast()
        }
    }
}

// MARK: - Sessions

/// A reader of `type` on a live TCP session, with the peer's end of its
/// control channel.
func tcpSession<Reader: StripeReader>(
    _ type: Reader.Type, trust: UUID = UUID(), share: UUID = UUID(), connection: UUID = UUID(),
    telemetryPath: String = "/dev/null"
) -> (reader: Reader, peer: Int32) {
    let (readerEnd, peer) = socketPair()
    let served = serveConfig(
        peer, expectedFlags: UInt32(TLShareFlagReadWrite | TLShareFlagBulkTCP), trust: trust,
        share: share, config: shareConfig(trust: trust, share: share))
    let reader: Reader
    do {
        reader = try type.init(
            shareControlDescriptor: readerEnd,
            setup: tcpSetup(
                trust: trust, share: share, connection: connection, telemetryPath: telemetryPath))
    } catch {
        fail("the reader connects its TCP session: \(error)")
    }
    check(reader.deviceName == "authenticated_tcp", "a TCP session's transport")
    awaitSignal(served, "the server answers the hello")
    return (reader, peer)
}

/// What a fixture's TCP primary is made with: the share's identity, the
/// connection's broker in this process, and its performance page.
func tcpSetup(trust: UUID, share: UUID, connection: UUID, telemetryPath: String)
    -> RotorFSShareReader.Setup
{
    RotorFSShareReader.Setup(
        trust: trust, share: share, connection: connection, brokerSocket: brokerSocketPath(),
        brokerPID: getpid(), brokerRoot: brokerRoot(), telemetryPath: telemetryPath, device: nil,
        clientGID: nil, serverGID: nil, write: true, tcp: true, lanes: 1)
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

/// Gives the reader a cache's worth of RDMA banks and an RDMA session.
func cacheTransport(_ reader: StripeReader) {
    installTransport(reader, dataBytes: cacheBytes)
    reader.metadataState.pointee.tcp = false
}

/// Establishes read-ahead on handle 123 through 64 distinct forward 1 MiB
/// reads, then fills the first 1 MiB speculative range. Start consumes
/// that retained range, admitting normal asynchronous prefetch after
/// releasing the foreground monitor. The made-up server answers only these
/// priming transactions on the uplink; each case controls the resulting
/// background transfer itself.
func primeReadAhead(_ reader: StripeReader) {
    if let view = transportView(reader), Int(view.pointee.dataBytes) < cacheBytes {
        installTransport(reader, dataBytes: cacheBytes)
    }
    installReadVerbs(reader)
    guard let verbs = reader.verbs else { fail("the reader has its transfers") }
    verbs.prime = true
    let frames = verbs.uplinkFrames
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
    // Sixty-five READs, each with its one window ACK: no response or Ready.
    check(
        verbs.uplinkFrames - frames == 2 * 65 && !verbs.awaitingAck,
        "priming's uplink frames: \(verbs.uplinkFrames - frames)")
    verbs.prime = false
}

/// Admits `children` as `primary`'s read lanes through the production
/// admission: each child answers through the broker as a lane credential
/// naming its primary's share with a route of its own, and the primary's
/// lane construction hands back the child in place of a new reader.
func installLanes(_ primary: StripeReader, _ children: [StripeReader]) {
    let identity = primary.identity
    var sockets: [String] = []
    var credentials: [String: BrokerCredential] = [:]
    for lane in 1...children.count {
        let socket = brokerSocket(named: String(format: "LANE%02d", lane))
        let credential = makeCredential(
            trust: identity[0], share: identity[1], name: primary.shareName ?? "", descriptor: -1,
            initialTCP: false)
        credential.readWrite = primary.shareWritable
        credential.rdmaDevice = "rdma_lane\(lane)"
        credential.clientGID = gid(UInt8(0x60 + lane))
        credential.serverGID = gid(UInt8(0x70 + lane))
        credentials[socket] = credential
        sockets.append(socket)
    }
    let table = credentials
    let outer = swapBrokerSpy(BrokerSpy { socket, _, _, _ in table[socket] })
    primary.prebuiltLanes = children
    do { try primary.connectReadLaneSockets(sockets) } catch {
        fail("the lanes are admitted: \(error)")
    }
    primary.prebuiltLanes = nil
    swapBrokerSpy(outer)
}

// MARK: - The two-lane volume

/// Marks lane zero's stream executor in the dense runs.
let streamKey = DispatchSpecificKey<Bool>()


/// A share volume over two TCP-authenticated lanes whose RDMA transports
/// are fixtures: lane zero's control carries the metadata of one or two
/// fixture files, 123 ("fixture") and 124 ("second"), each 48 MiB unless a
/// run grows it, and each lane's DMA meets the gate. The volume's condition
/// is watched (RotorFSVolumeStateHooks.swift), and its executor is marked.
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
    var expectedControlRetirements = 2
    /// The primary lane's performance page.
    let telemetryPath = "/private/tmp/rotorfs-concurrent-page-\(UUID().uuidString)"
    private var peers: [Int32] = []
    private var peerDone: [DispatchSemaphore] = []

    init(secondFile second: Bool = false, source: Source = oracleSource()) {
        self.source = source
        secondSource = second ? oracleSource(second: true) : nil
        removeAtExit(telemetryPath)
        let gate = self.gate
        controlRetirement.install { _ in
            gate.locked {
                check(gate.active == [0, 0], "no DMA is in flight when a control retires")
                gate.controlRetirements.add()
            }
        }
        let connection = UUID()
        var lanes: [ConcurrentReader] = []
        for lane in 0..<2 {
            let (readerEnd, peer) = socketPair()
            let configured = serveConfig(
                peer, expectedFlags: UInt32(TLShareFlagBulkTCP | TLShareFlagReadWrite),
                trust: trust,
                share: share, config: shareConfig(trust: trust, share: share))
            let reader: ConcurrentReader
            do {
                reader = try ConcurrentReader(
                    shareControlDescriptor: readerEnd,
                    setup: tcpSetup(
                        trust: trust, share: share, connection: connection,
                        telemetryPath: lane == 0 ? telemetryPath : "/dev/null"))
            } catch {
                fail("lane \(lane) connects: \(error)")
            }
            awaitSignal(configured, "lane \(lane)'s server answers its hello")
            reader.metadataState.pointee.laneCount = 2
            reader.metadataState.pointee.laneIndex = UInt32(lane)
            cacheTransport(reader)
            reader.firstSource = source
            reader.secondSource = secondSource
            reader.stripeCount = 2
            reader.stripeIndex = lane
            reader.gate = gate
            borrowedControls[lane].arm(readerEnd)
            lanes.append(reader)
            peers.append(peer)
            let done = DispatchSemaphore(value: 0)
            peerDone.append(done)
            DispatchQueue.global(qos: .userInitiated).async {
                serveLaneControl(peer, lane: lane, gate: gate, source: source, done: done)
            }
        }
        self.lanes = lanes
        installLanes(lanes[0], [lanes[1]])
        volume = makeVolume(lanes[0], root: directoryFacts(), name: "concurrent-test")
        file = openNamed("fixture")
        if second { secondFile = openNamed("second") }
        volumeCondition = VolumeCondition.of(volume)
        volumeCondition.watch()
        executor(volume).setSpecific(key: executorKey, value: true)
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

    func retire() {
        gate.releaseLane(0)
        gate.releaseLane(1)
        if let volume { stop(volume) }
        lanes[0].invalidate()
        for lane in 0..<2 {
            awaitSignal(peerDone[lane], "lane \(lane)'s server ends")
            _ = Darwin.close(peers[lane])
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

    func disconnectLane(_ lane: Int) {
        check(shutdown(peers[lane], SHUT_RDWR) == 0, "lane \(lane)'s server ends its channel")
    }

    /// Sets a file's observation time to zero, as a stale observation is.
    func expire(_ item: RotorFSFileItem) {
        volumeCondition.withLock { item.file.observedAt = 0 }
    }

    /// Every stream a read or its retirement admitted, including one
    /// chained range.
    func settle() {
        for lane in lanes {
            for _ in 0..<3 { lane.streamQueue.sync {} }
        }
    }
}

/// Lane zero's control: the metadata of the fixture's files. Reads leave on
/// the lanes' uplinks, so lane one's control carries nothing but doorbells.
private func serveLaneControl(
    _ peer: Int32, lane: Int, gate: Gate, source: Source, done: DispatchSemaphore
) {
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
            discardBytes(peer, Int(host32(request.secondPathLength)))
            let other = host64(request.handle) == 124 || path.hasSuffix("second")
            let operation = host32(request.operation)
            var answer = response(for: request)
            answer.itemType = wire32(TLShareItemTypeFile)
            answer.itemID = wire64(other ? 3 : 2)
            answer.parentID = wire64(1)
            answer.size = wire64(source.count)
            answer.allocatedSize = wire64(source.count)
            answer.mode = wire32(0o600)
            answer.linkCount = wire32(1)
            check(lane == 0, "only lane zero's control carries metadata")
            // A reply samples the share's space once the last sample is a
            // second old, so a StatFS may come at any time; only file
            // metadata counts.
            if operation != TLShareOperationStatFS.rawValue { gate.metadata.add() }
            switch operation {
            case TLShareOperationStatFS.rawValue:
                answer.mode = wire32(TLShareCaseSensitive)
                answer.allocatedSize = wire64(4096)
                answer.totalBytes = wire64(UInt64(1) << 40)
                answer.freeBytes = wire64(UInt64(1) << 39)
            case TLShareOperationLookup.rawValue:
                answer.payloadLength = wire32(other ? 6 : 7)
            case TLShareOperationOpen.rawValue:
                answer.handle = wire64(other ? 124 : 123)
                gate.locked { _ = gate.handles.insert(other ? 124 : 123) }
            case TLShareOperationStat.rawValue, TLShareOperationSynchronize.rawValue:
                break
            case TLShareOperationTruncate.rawValue:
                answer.size = request.length
            case TLShareOperationClose.rawValue:
                gate.locked { _ = gate.handles.remove(host64(request.handle)) }
                gate.closes.add()
            default:
                fail("unexpected fixture metadata operation \(operation)")
            }
            if !sendRecord(peer, answer) { break }
            if operation == TLShareOperationLookup.rawValue
                && !sendBytes(peer, Array((other ? "second" : "fixture").utf8))
            {
                break
            }
        }
        done.signal()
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

/// Returns once every lane holding a read of `item` ended, whenever its
/// callbacks replied: an empty operation waits behind the file's read
/// barrier, with no server round trip.
func awaitLanes(_ volume: FSVolume, _ item: FSItem) {
    let ended = DispatchSemaphore(value: 0)
    volume.submit(
        { { ended.signal() } }, items: [item], global: false,
        readBarrier: UInt32(RotorFSVolumeReadBarrierFiles),
        rejected: { _ in fail("barrier rejected") })
    awaitSignal(ended, "the file's lanes end")
}

/// The file offset of a fixture lane's lane-local byte.
func laneOffset(_ lane: Int, _ logical: Int) -> Int {
    (logical / stripeBytes * 2 + lane) * stripeBytes + logical % stripeBytes
}

/// Whether `signal` has arrived, without waiting.
func arrived(_ signal: DispatchSemaphore) -> Bool { signal.wait(timeout: .now()) == .success }
