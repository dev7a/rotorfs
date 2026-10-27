import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization

// The share a volume under test reaches: the production reader
// (RotorFSShareReader) talks over a socket pair to a fault proxy (`peerServe`),
// which serves it as a share server would and takes each operation to the
// production Rust share server over the fixture's own session
// (ShareConnection) on a second socket pair, against a disposable
// directory. The proxy alone shapes wire faults and counts what the reader
// asks for; every filesystem effect is the Rust server's. A session fails as
// a cable pull fails it, when the proxy's end goes, and resumes through the
// in-process broker (RotorFSVolumeBroker.swift) and the volume's own resume.
// The file system suite mounts the same share through the broker, and an
// RDMA mount's metadata sibling reaches it through `peerServeRequests`.

/// The share behind a LocalReader or a mount: a disposable directory that
/// the production Rust share server serves, and what the proxy in front of
/// it injects and counts.
final class LocalPeer: @unchecked Sendable {
    let directory: String
    let rootFD: Int32
    private let backendLock = NSLock()
    private var server: ShareServer?
    private var connection: ShareConnection?

    /// Runs on the proxy's thread once it has read its reader's hello,
    /// before it answers it.
    @Guarded var helloObserver: (@Sendable () -> Void)? = nil
    /// The flags the latest hello asked for. The proxy grants the write
    /// access a hello asks for, and no more unless `grantsWrite`.
    @Guarded var requestedFlags: UInt32 = 0
    @Guarded var grantsWrite = false
    /// The status the configuration answers each hello with; nonzero
    /// refuses the session, which the proxy then ends.
    @Guarded var helloStatus: Int32 = 0
    /// The lookups of the share's root (the empty path), and what they meet:
    /// a refusal with this errno, or the root answered as a file.
    @Guarded var rootLookups = 0
    @Guarded var rootError: Int32 = 0
    @Guarded var rootIsFile = false
    /// The case format StatFS reports in place of the backing volume's.
    @Guarded var reportedCaseFormat: UInt32? = nil
    /// The next request closes the connection unanswered, as a cable pull would.
    @Guarded var dropNextRequest = false
    /// The free bytes StatFS reports.
    @Guarded var freeBytes: UInt64 = 1 << 30
    /// The allocation unit StatFS reports, 4096 when nil.
    @Guarded var blockBytes: UInt64? = nil
    /// Each refuses its operation with this errno; a write commits
    /// `partialBytes` of its bytes first, and a close refuses after closing.
    @Guarded var writeError: Int32 = 0
    @Guarded var partialBytes = 0
    @Guarded var openError: Int32 = 0
    @Guarded var syncError: Int32 = 0
    @Guarded var closeError: Int32 = 0
    /// A write's reply claims this many bytes in place of what it committed.
    @Guarded var reportedWriteBytes: UInt64? = nil
    /// A write's reply carries no attributes, or another item's.
    @Guarded var omitWriteAttributes = false
    @Guarded var staleWriteAttributes = false
    /// A write commits its last byte alone and loses its reply.
    @Guarded var uncertain = false
    /// A read is refused with EIO, unread.
    @Guarded var silentReadFailure = false
    /// A read signals the first and waits for the second before it reads.
    @Guarded var readEntered: DispatchSemaphore? = nil
    @Guarded var readRelease: DispatchSemaphore? = nil
    /// Creations and rename targets reach the server decomposed, as a
    /// backend that stores decomposed names would store them.
    @Guarded var normalizesNames = false
    /// A listing repeats its last entry (1), names it "../invalid" (2) or
    /// gives it another parent (3).
    @Guarded var listFault = 0
    /// A successful lookup of a nonempty path answers this spelling.
    @Guarded var canonicalOverride: String? = nil
    /// When nonzero, the handle the reader sees for every file it opens or
    /// creates; the proxy maps it to the server's handle of the latest open
    /// or file creation.
    @Guarded var fixedWireHandle: UInt64 = 0
    /// The Opens the reader asked for, refused ones included.
    @Guarded var opens = 0
    @Guarded var closes = 0
    @Guarded var handleSyncs = 0
    @Guarded var handleStats = 0
    @Guarded var writes = 0
    @Guarded var lists = 0
    @Guarded var readRequests: UInt64 = 0
    @Guarded var readBytes: UInt64 = 0
    @Guarded var writeLengths: [Int] = []
    /// The Changes polls the server answered, and a signal once each is
    /// answered, before the reader gets the answer.
    @Guarded var changesPolls = 0
    let changesPolled = DispatchSemaphore(value: 0)

    init() {
        directory = makeTemporaryDirectory("rotorfs-native-volume")
        rootFD = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        check(rootFD >= 0, "open root")
        resetBackend()
    }

    deinit {
        backendLock.withLock {
            connection = nil
            server?.destroy()
            server = nil
        }
        _ = Darwin.close(rootFD)
        removeTemporaryPath(directory)
    }

    /// Restarts the share server, as a server whose host restarted.
    func resetBackend() {
        backendLock.withLock {
            connection = nil
            server?.destroy()
            let fresh = ShareServer(root: rootFD)
            server = fresh
            connection = fresh.connect()
        }
    }

    var backend: ShareConnection { backendLock.withLock { connection! } }

    /// Tells the server's change journal that a stream started watching the
    /// folder, with no events, or hands it one batch of events at paths in
    /// the folder, as the stream spells them.
    func noteChanges(_ events: [(path: String, flags: UInt32)] = []) {
        backendLock.withLock {
            server!.noteChanges(events.map { ("\(directory)/\($0.path)", $0.flags) })
        }
    }

    /// Tells the server's change journal that its stream failed to start.
    func noteStreamFailed() {
        backendLock.withLock { server!.noteStreamFailed() }
    }

    func takeDropNextRequest() -> Bool { _dropNextRequest.exchange(false) }

    /// The backing volume's case behavior, as StatFS reports it.
    var caseFormat: UInt32 {
        UInt32(
            fpathconf(rootFD, _PC_CASE_SENSITIVE) != 0
                ? TLShareCaseSensitive : TLShareCaseInsensitivePreserving)
    }

    func hostFile(_ name: String, _ bytes: Data = Data()) {
        let descriptor = openat(rootFD, name, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        check(descriptor >= 0, "host create \(name)")
        let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        check(written == bytes.count, "host write \(name)")
        _ = Darwin.close(descriptor)
    }

    /// The item at `path` and the spelling the server stores it under, asked
    /// of the server directly.
    func storedItem(_ path: String) -> (facts: RotorFSFileFacts, name: String)? {
        let reply = backend.request(TLShareOperationLookup, path: Array(path.utf8))
        guard reply.status == 0 else { return nil }
        return (facts(reply.response), String(decoding: reply.payload, as: UTF8.self))
    }

    /// What a write the reader sent commits on the server, with the faults
    /// above: the bytes the reply claims, the attributes it carries and its
    /// status. Nil when the reply is lost.
    fileprivate func commitWrite(handle: UInt64, offset: UInt64, data: [UInt8])
        -> (written: UInt64, attributes: TLShareResponseWire?, status: Int32)?
    {
        writes += 1
        writeLengths.append(data.count)
        let backend = backend
        if uncertain {
            let reply = backend.write(
                handle: handle, offset: offset + UInt64(data.count) - 1, bytes: [data.last!])
            check(reply.status == 0 && reply.transferred == 1, "disjoint committed range")
            return nil
        }
        let error = writeError
        let amount = error != 0 ? min(partialBytes, data.count) : data.count
        var after: TLShareResponseWire
        if amount > 0 {
            let reply = backend.write(handle: handle, offset: offset, bytes: Array(data.prefix(amount)))
            check(
                reply.status == 0 && reply.transferred == UInt64(amount), "production backing write")
            after = reply.response
        } else {
            let reply = backend.request(TLShareOperationStat, handle: handle)
            check(reply.status == 0, "commit metadata")
            after = reply.response
        }
        if staleWriteAttributes { after.itemID ^= UInt64.max }
        return (
            reportedWriteBytes ?? UInt64(amount), omitWriteAttributes ? nil : after, error
        )
    }
}

/// Repeats, renames or reparents the last entry of a listing's payload.
private func faultListing(_ payload: [UInt8], _ fault: Int) -> [UInt8] {
    let entryBytes = MemoryLayout<TLShareDirectoryEntryWire>.size
    var starts: [Int] = []
    var offset = 0
    while offset + entryBytes <= payload.count {
        starts.append(offset)
        let entry = payload.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: offset, as: TLShareDirectoryEntryWire.self)
        }
        offset += entryBytes + Int(host32(entry.nameLength))
    }
    guard let last = starts.last else { return payload }
    var entry = payload.withUnsafeBytes {
        $0.loadUnaligned(fromByteOffset: last, as: TLShareDirectoryEntryWire.self)
    }
    let name = Array(payload[(last + entryBytes)...])
    switch fault {
    case 1:
        return payload + payload[last...]
    case 2:
        let invalid = Array("../invalid".utf8)
        entry.nameLength = wire32(invalid.count)
        return Array(payload[..<last]) + bytes(of: entry) + invalid
    case 3:
        entry.parentID ^= UInt64.max
        return Array(payload[..<last]) + bytes(of: entry) + name
    default:
        return payload
    }
}

/// Serves the production reader at the other end of `descriptor` as a share
/// server would, taking each operation to the Rust share server with
/// `peer`'s faults, until either end goes.
func peerServe(_ descriptor: Int32, _ peer: LocalPeer) {
    var hello = TLShareHelloWire()
    guard receiveRecord(descriptor, &hello) else { return }
    check(
        host32(hello.magic) == UInt32(TLShareHelloMagic)
            && host32(hello.version) == UInt32(TLShareProtocolVersion),
        "real reader hello")
    check(host32(hello.requestedFlags) & UInt32(TLShareFlagBulkTCP) != 0, "fixture uses TCP")
    peer.requestedFlags = host32(hello.requestedFlags)
    let status = peer.helloStatus
    var config = TLShareConfigWire()
    config.magic = wire32(TLShareConfigMagic)
    config.version = wire32(TLShareProtocolVersion)
    config.status = wire32(status)
    config.grantedFlags = wire32(
        peer.grantsWrite ? UInt32(TLShareFlagReadWrite)
            : host32(hello.requestedFlags) & UInt32(TLShareFlagReadWrite))
    config.slotBytes = wire32(TLShareSlotBytes)
    config.depth = wire32(TLShareDepth)
    config.maximumRetries = wire32(TLShareMaximumRetries)
    config.ackEveryBatches = wire32(TLShareAckEveryBatches)
    config.nameLength = wire32(4)
    fill(&config.shareName, with: Array("Test".utf8))
    config.selectedTransport = TLShareTransportTCP.rawValue.bigEndian
    config.trustID = hello.trustID
    config.shareID = hello.shareID
    fill(&config.sessionID, with: [UInt8](repeating: 0x41, count: 16))
    fill(&config.sessionSecret, with: [UInt8](repeating: 0x42, count: 32))
    peer.helloObserver?()
    guard sendRecord(descriptor, config), status == 0 else { return }
    peerServeRequests(descriptor, peer)
}

/// Serves the requests of the production reader at the other end of
/// `descriptor`, whose handshake is done, as `peerServe` does, until either
/// end goes.
func peerServeRequests(_ descriptor: Int32, _ peer: LocalPeer) {
    // The server's handle of the latest open or file creation, which the
    // reader sees as fixedWireHandle when that is set.
    var fixedBackingHandle: UInt64 = 0
    while autoreleasepool(invoking: {
        serveRequest(descriptor, peer, &fixedBackingHandle)
    }) {}
}

/// One request: false once the connection ends.
private func serveRequest(
    _ descriptor: Int32, _ peer: LocalPeer, _ fixedBackingHandle: inout UInt64
) -> Bool {
    var request = TLShareRequestWire()
    guard receiveRecord(descriptor, &request) else { return false }
    check(
        host32(request.magic) == UInt32(TLShareRequestMagic)
            && host32(request.version) == UInt32(TLShareProtocolVersion),
        "real reader request framing")
    let operation = TLShareOperation(rawValue: host32(request.operation))
    let flags = host32(request.flags)
    let pathLength = Int(host32(request.pathLength))
    let secondLength = Int(host32(request.secondPathLength))
    check(
        pathLength <= TLShareMaximumPathBytes && secondLength <= TLShareMaximumPathBytes,
        "bounded fixture paths")
    guard let path = receiveBytes(descriptor, pathLength),
        let second = receiveBytes(descriptor, secondLength)
    else { return false }
    if peer.takeDropNextRequest() { return false }
    var handle = host64(request.handle)
    let offset = host64(request.offset)
    let length = host64(request.length)
    let fixed = peer.fixedWireHandle
    if fixed != 0 && handle == fixed { handle = fixedBackingHandle }
    let backend = peer.backend
    var response = TLShareResponseWire()
    var payload: [UInt8] = []
    /// Answers with the server's reply to the reader's request.
    func adopt(_ reply: ShareConnection.Reply) {
        response = reply.response
        payload = reply.payload
    }
    /// Answers `error` without asking the server.
    func refuse(_ error: Int32) {
        response.status = wire32(error)
        response.generation = backend.generation.bigEndian
    }
    func normalized(_ bytes: [UInt8]) -> [UInt8] {
        guard peer.normalizesNames else { return bytes }
        return Array(String(decoding: bytes, as: UTF8.self).decomposedStringWithCanonicalMapping.utf8)
    }
    /// Answers the handle the server opened a file with: its own, or
    /// fixedWireHandle, which then maps to it.
    func opened() {
        if response.status == 0 && fixed != 0 {
            fixedBackingHandle = host64(response.handle)
            handle = fixed
        } else {
            handle = host64(response.handle)
        }
    }
    switch operation {
    case TLShareOperationLookup:
        let error = path.isEmpty ? peer.rootError : 0
        if path.isEmpty { peer.rootLookups += 1 }
        if error != 0 {
            refuse(error)
            break
        }
        adopt(backend.request(operation, path: path))
        if response.status == 0, path.isEmpty, peer.rootIsFile {
            response.itemType = wire32(TLShareItemTypeFile)
        }
        if response.status == 0, !path.isEmpty, let spelling = peer.canonicalOverride {
            payload = Array(spelling.utf8)
        }
    case TLShareOperationStat:
        peer.handleStats += 1
        adopt(backend.request(operation, handle: handle, path: path))
    case TLShareOperationOpen:
        peer.opens += 1
        let error = peer.openError
        if error != 0 {
            refuse(error)
            break
        }
        adopt(backend.request(operation, flags: flags, path: path))
        opened()
    case TLShareOperationClose:
        peer.closes += 1
        adopt(backend.request(operation, handle: handle))
        let error = peer.closeError
        if response.status == 0 && error != 0 { response.status = wire32(error) }
    case TLShareOperationSynchronize:
        if handle != 0 { peer.handleSyncs += 1 }
        let error = peer.syncError
        if error != 0 {
            refuse(error)
            break
        }
        adopt(backend.request(operation, handle: handle, path: path))
    case TLShareOperationTruncate:
        adopt(backend.request(operation, handle: handle, length: length, path: path))
    case TLShareOperationCreateFile:
        adopt(backend.request(operation, mode: host32(request.mode), path: normalized(path)))
        opened()
    case TLShareOperationCreateDirectory:
        adopt(backend.request(operation, mode: host32(request.mode), path: normalized(path)))
    case TLShareOperationRemove:
        adopt(backend.request(operation, flags: flags, path: path))
    case TLShareOperationRename:
        adopt(backend.request(operation, flags: flags, path: path, second: normalized(second)))
    case TLShareOperationCreateSymlink:
        adopt(backend.request(operation, path: normalized(path), second: second))
    case TLShareOperationReadSymlink:
        adopt(backend.request(operation, path: path))
    case TLShareOperationList:
        peer.lists += 1
        adopt(backend.request(operation, generation: host64(request.generation), path: path))
        let fault = peer.listFault
        if response.status == 0 && fault != 0 { payload = faultListing(payload, fault) }
    case TLShareOperationChanges:
        adopt(backend.request(operation, handle: handle, generation: host64(request.generation)))
        peer.changesPolls += 1
        peer.changesPolled.signal()
    case TLShareOperationStatFS:
        response.totalBytes = wire64(2 << 30)
        response.freeBytes = peer.freeBytes.bigEndian
        response.allocatedSize = (peer.blockBytes ?? 4096).bigEndian
        response.mode = (peer.reportedCaseFormat ?? peer.caseFormat).bigEndian
        response.generation = backend.generation.bigEndian
    case TLShareOperationRead:
        return serveRead(descriptor, peer, request, handle: handle, offset: offset, length: length)
    case TLShareOperationWrite:
        return serveWrite(descriptor, peer, request, handle: handle, offset: offset, length: length)
    default:
        fail("unexpected reader operation \(operation.rawValue)")
    }
    response.magic = wire32(TLShareResponseMagic)
    response.version = wire32(TLShareProtocolVersion)
    response.requestID = request.requestID
    // An Open's or a file creation's reply carries the handle it opened, a
    // Changes reply's the server's journal.
    if operation == TLShareOperationOpen || operation == TLShareOperationCreateFile {
        response.handle = handle.bigEndian
    } else if operation != TLShareOperationChanges {
        response.handle = request.handle
    }
    if response.status != 0 { payload = [] }
    response.payloadLength = wire32(payload.count)
    return sendRecord(descriptor, response) && sendBytes(descriptor, payload)
}

private func serveRead(
    _ descriptor: Int32, _ peer: LocalPeer, _ request: TLShareRequestWire,
    handle: UInt64, offset: UInt64, length: UInt64
) -> Bool {
    check(length <= UInt64(TLShareMaximumReadBytes), "bounded read")
    peer.readRequests += 1
    var response = TLShareResponseWire()
    var data: [UInt8] = []
    if peer.silentReadFailure {
        response.status = wire32(EIO)
        response.bytesTransferred = length.bigEndian
        response.generation = peer.backend.generation.bigEndian
    } else {
        if let entered = peer.readEntered {
            entered.signal()
            if let release = peer.readRelease { awaitSignal(release, "the read gate opens") }
            peer.readEntered = nil
            peer.readRelease = nil
        }
        let (reply, bytes) = peer.backend.read(handle: handle, offset: offset, length: length)
        response = reply.response
        data = bytes
        if reply.status == 0 { peer.readBytes += length }
    }
    response.magic = wire32(TLShareResponseMagic)
    response.version = wire32(TLShareProtocolVersion)
    response.requestID = request.requestID
    response.handle = request.handle
    response.payloadLength = 0
    guard sendRecord(descriptor, response) else { return false }
    var done = 0
    var sequence: UInt64 = 0
    while done < data.count {
        let count = min(data.count - done, Int(TLSharePayloadBytes))
        let sent = data.withUnsafeBytes { buffer in
            let payload = UnsafeRawBufferPointer(rebasing: buffer[done..<done + count])
            var frame = TLShareDataHeader()
            frame.magic = wire32(TLShareDataMagic)
            frame.version = wire32(TLShareProtocolVersion)
            frame.requestID = request.requestID
            frame.sequence = sequence.bigEndian
            frame.logicalOffset = (offset + UInt64(done)).bigEndian
            frame.payloadBytes = wire32(count)
            frame.checksum = checksum(payload).bigEndian
            return sendRecord(descriptor, frame) && sendAll(descriptor, payload.baseAddress, count)
        }
        guard sent else { return false }
        done += count
        sequence += 1
    }
    return true
}

private func serveWrite(
    _ descriptor: Int32, _ peer: LocalPeer, _ request: TLShareRequestWire,
    handle: UInt64, offset: UInt64, length: UInt64
) -> Bool {
    check(length <= UInt64(TLShareMaximumWriteBytes), "bounded write")
    var response = TLShareResponseWire()
    response.magic = wire32(TLShareResponseMagic)
    response.version = wire32(TLShareProtocolVersion)
    response.requestID = request.requestID
    response.handle = request.handle
    response.bytesTransferred = length.bigEndian
    response.generation = peer.backend.generation.bigEndian
    guard sendRecord(descriptor, response) else { return false }
    var data = [UInt8](repeating: 0, count: Int(length))
    var done = 0
    var sequence: UInt64 = 0
    while done < data.count {
        var frame = TLShareDataHeader()
        guard receiveRecord(descriptor, &frame) else { return false }
        let count = min(data.count - done, Int(TLSharePayloadBytes))
        check(
            host32(frame.magic) == UInt32(TLShareDataMagic)
                && host32(frame.version) == UInt32(TLShareProtocolVersion)
                && frame.requestID == request.requestID && host64(frame.sequence) == sequence
                && host64(frame.logicalOffset) == offset + UInt64(done)
                && Int(host32(frame.payloadBytes)) == count,
            "real writer frame ordering")
        let intact = data.withUnsafeMutableBytes { buffer -> Bool? in
            let payload = UnsafeMutableRawBufferPointer(rebasing: buffer[done..<done + count])
            guard receiveAll(descriptor, payload.baseAddress, count) else { return nil }
            return checksum(UnsafeRawBufferPointer(payload)) == host32(frame.checksum)
        }
        guard let intact else { return false }
        check(intact, "real writer segment checksum")
        done += count
        sequence += 1
    }
    // A lost final reply after a real disjoint write: never replayed.
    guard let outcome = peer.commitWrite(handle: handle, offset: offset, data: data) else {
        return false
    }
    if let attributes = outcome.attributes { copyAttributes(from: attributes, to: &response) }
    response.bytesTransferred = outcome.written.bigEndian
    response.status = wire32(outcome.status)
    response.generation = peer.backend.generation.bigEndian
    return sendRecord(descriptor, response)
}

/// The share server's end of a reader's channel. The proxy's thread closes
/// it when it ends, and until then a test may shut it down.
final class PeerChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    /// Signalled once the proxy has ended and closed its end.
    let stopped = DispatchSemaphore(value: 0)

    init(descriptor: Int32) { self.descriptor = descriptor }

    func shutDown() {
        lock.withLock {
            if descriptor >= 0 { _ = shutdown(descriptor, SHUT_RDWR) }
        }
    }

    func finish() {
        lock.withLock {
            _ = shutdown(descriptor, SHUT_RDWR)
            _ = Darwin.close(descriptor)
            descriptor = -1
        }
        stopped.signal()
    }
}

/// Starts a proxy for `peer` on a new socket pair: the reader's end, and the
/// proxy's channel.
func startProxy(_ peer: LocalPeer) -> (Int32, PeerChannel) {
    let (readerEnd, proxyEnd) = socketPair()
    let channel = PeerChannel(descriptor: proxyEnd)
    DispatchQueue.global(qos: .userInitiated).async {
        peerServe(proxyEnd, peer)
        channel.finish()
    }
    return (readerEnd, channel)
}

/// A credential a broker responder hands out once.
private final class PendingCredential: @unchecked Sendable {
    private let lock = NSLock()
    private var credential: BrokerCredential?

    init(_ credential: BrokerCredential) { self.credential = credential }

    func take() -> BrokerCredential? {
        lock.withLock {
            defer { credential = nil }
            return credential
        }
    }
}

/// The key under which a volume keeps its LocalReader.
nonisolated(unsafe) private var localReaderKey: UInt8 = 0

/// The reader a volume under test is given. Its production client
/// (RotorFSShareReader) runs the session over the proxy, and the volume runs
/// over the client's Rust reader, keeping this object as long as it lives; a
/// test reaches the peer's faults and counts through it as well.
@dynamicMemberLookup
final class LocalReader: NSObject, ReaderOwner, @unchecked Sendable {
    let peer = LocalPeer()
    private(set) var client: RotorFSShareReader!
    private let trust = UUID()
    private let share = UUID()
    private let connection = UUID()
    private let channelLock = NSLock()
    private var channel: PeerChannel?

    /// A reader whose production client counts on a performance page at
    /// `telemetryPath`, or on none.
    init(telemetryPath: String = "") {
        super.init()
        let setup = RotorFSShareReader.Setup(
            trust: trust, share: share, connection: connection, brokerSocket: brokerSocketPath(),
            brokerPID: getpid(), brokerRoot: brokerRoot(), telemetryPath: telemetryPath,
            device: nil, clientGID: nil, serverGID: nil, write: true, tcp: true, lanes: 1)
        do throws(RotorFSReaderError) {
            client = try RotorFSShareReader.connect(setup, control: startPeer())
        } catch {
            fail("production reader initialization: \(error.error)")
        }
    }

    deinit {
        client?.invalidate()
        if let channel = channelLock.withLock({ channel }) {
            awaitSignal(channel.stopped, "the reader's proxy ends with it")
        }
    }

    func rustOwner() -> OpaquePointer { client.core }

    subscript<Value>(dynamicMember keyPath: KeyPath<LocalPeer, Value>) -> Value {
        peer[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: ReferenceWritableKeyPath<LocalPeer, Value>) -> Value {
        get { peer[keyPath: keyPath] }
        set { peer[keyPath: keyPath] = newValue }
    }

    /// The volume the extension mounts over this reader, over the root it
    /// reads first, whose admission waits up to `admission` for room. The
    /// volume keeps this object, and with it the proxy, until it goes.
    func volume(
        name: String = "test", readOnly: Bool = false,
        admission: Duration = .seconds(RotorFSVolumeAdmissionSeconds)
    ) -> FSVolume {
        let root: RotorFSFileFacts
        do { root = try rootFacts() } catch { fail("the reader stats its root: \(error)") }
        let volume = makeVolume(
            self, root: root, name: name, readOnly: readOnly, admission: admission)
        objc_setAssociatedObject(volume, &localReaderKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return volume
    }

    func hostFile(_ name: String, _ bytes: Data = Data()) { peer.hostFile(name, bytes) }
    func hostFile(_ name: String, _ text: String) { peer.hostFile(name, Data(text.utf8)) }

    /// Starts a proxy on a new socket pair and returns the reader's end.
    private func startPeer() -> Int32 {
        let (readerEnd, channel) = startProxy(peer)
        channelLock.withLock { self.channel = channel }
        return readerEnd
    }

    /// A credential for a fresh proxy of this reader's share, once the last
    /// proxy has stopped.
    private func freshCredential() -> BrokerCredential {
        if let previous = channelLock.withLock({ channel }) {
            awaitSignal(previous.stopped, "the last proxy stops")
        }
        let credential = BrokerCredential()
        credential.shareName = "Test"
        credential.trustID = trust
        credential.shareID = share
        credential.readWrite = true
        credential.initialTCP = true
        credential.readLaneSockets = []
        credential.setControlDescriptor(startPeer())
        return credential
    }

    /// Whether the client's session has failed: its reader answers the
    /// root's attributes only on a live session, and on a failed one it
    /// refuses them without sending anything. Setting it fails the session
    /// as a cable pull fails it: the share server's end goes, and the
    /// client's control watch finds the end on an idle session, fails the
    /// session and starts its resume poll. Clearing it is the resume the poll
    /// and the volume run.
    var sessionFailed: Bool {
        get { (try? rootFacts()) == nil }
        set {
            if newValue { failSession() } else { resumeThroughBroker() }
        }
    }

    private func failSession() {
        let channel = channelLock.withLock { channel }
        check(
            failsSession { channel?.shutDown() }, "the server's end failed the client's session")
    }

    /// Runs `action` and returns whether the client's session failed within
    /// five seconds of it. A failed session's first resume poll asks the
    /// broker for a credential under this reader's connection, so the
    /// broker's request shows the failure and the test sends nothing to the
    /// session to find out; a request to a live session's dead channel would
    /// fail the session itself. The broker refuses that request, and the
    /// session goes on polling.
    func failsSession(_ action: () -> Void) -> Bool {
        let polled = DispatchSemaphore(value: 0)
        let connection = self.connection
        let outer = swapBrokerSpy(
            BrokerSpy { _, _, requested, _ in
                if requested == connection { polled.signal() }
                return nil
            })
        defer { swapBrokerSpy(outer) }
        action()
        return polled.wait(timeout: .now() + 5) == .success
    }

    /// Hands the failed client's next resume poll a credential for a fresh
    /// proxy, and returns once the resume the volume runs for it has taken.
    func resumeThroughBroker() {
        check(sessionFailed, "a resume needs a failed session")
        let pending = PendingCredential(freshCredential())
        installBrokerSpy(BrokerSpy(connection: connection) { _, _, _, _ in pending.take() })
        let resumed = Int(TLConnectionBrokerResumeOutcomeResumed)
        for _ in 0..<500 where resumeReports(resumed) == 0 { usleep(10_000) }
        check(
            resumeReports(resumed) == 1 && !sessionFailed,
            "the volume's resume took the granted credential")
        installBrokerSpy(nil)
    }

    /// Hands the failed client's next resume poll a credential for a fresh
    /// proxy, and returns once the poll that took it has finished, which
    /// queued the attempt on the volume. The broker refuses every later
    /// request, and its resume reports count until a test installs another
    /// spy.
    func grantResume() {
        check(sessionFailed, "a resume needs a failed session")
        let pending = PendingCredential(freshCredential())
        let granted = DispatchSemaphore(value: 0)
        installBrokerSpy(
            BrokerSpy(connection: connection) { _, _, _, _ in
                let credential = pending.take()
                if credential != nil { granted.signal() }
                return credential
            })
        awaitSignal(granted, "the poll takes the credential")
        // The poll that took the credential had started; once every poll that
        // had started has finished, it has too. Only this reader's session is
        // failed, and a poll that is granted schedules no other.
        let started = resumePollsStarted.load(ordering: .sequentiallyConsistent)
        for _ in 0..<500
        where resumePollsFinished.load(ordering: .sequentiallyConsistent) < started {
            usleep(1000)
        }
        check(
            resumePollsFinished.load(ordering: .sequentiallyConsistent) >= started,
            "the granted poll finished")
    }

    /// Whether the current proxy ends within `seconds`, as it does once the
    /// reader closes its end.
    func peerStops(within seconds: Double) -> Bool {
        guard let channel = channelLock.withLock({ channel }) else { return true }
        guard channel.stopped.wait(timeout: .now() + seconds) == .success else { return false }
        channel.stopped.signal()
        return true
    }
}
