import Darwin
import Dispatch
import FSKit
import Foundation
import ObjectiveC
import RotorFSCore
import Synchronization
import zlib

// The FSKit volume suites' harness: failure and cleanup, the production Rust
// share server over a socket pair with a session of the fixture's own, the
// FSKit objects a suite hands the volume (names, contexts, real read buffers
// and a packer), and the calls that drive a volume through FSKit's handlers.
// The volume is the extension's (RotorFSRemoteVolume in
// Extension/RotorFSRemoteVolume.swift), compiled with the suite; its core,
// root and admission are reached under "The volume's own state" below, and
// its condition and executor through this executable's hooks
// (RotorFSVolumeStateHooks.swift). The cases depend on the volume's file
// objects too: `lookup` hands back its RotorFSFileItem, whose file's Rust
// record they read, and some cases call its Rust core's exports directly.
// Each volume runs over a Rust reader whose native owner a suite holds:
// the extension's own
// (RotorFSShareReader) or a fixture's.

// Every object below crosses threads the way FSKit's callbacks and the
// volume's executor make it cross them.
extension FSVolume: @retroactive @unchecked Sendable {}
extension FSItem: @retroactive @unchecked Sendable {}
extension FSFileName: @retroactive @unchecked Sendable {}
extension FSMutableFileDataBuffer: @retroactive @unchecked Sendable {}

// MARK: - Failure, waiting and temporary paths

/// Paths a suite created under /private/tmp, which it removes when it ends
/// and before a failed check stops it.
private let temporaryPaths = Mutex<[String]>([])

/// Registers `path` for removal when the suite ends.
func removeAtExit(_ path: String) {
    temporaryPaths.withLock { $0.append(path) }
}

/// A new directory /private/tmp/<prefix>.XXXXXX, removed when the suite ends.
func makeTemporaryDirectory(_ prefix: String) -> String {
    var template = Array("/private/tmp/\(prefix).XXXXXX".utf8CString)
    let path: String? = template.withUnsafeMutableBufferPointer { buffer in
        mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
    }
    guard let path else { fail("mkdtemp \(prefix): errno \(errno)") }
    removeAtExit(path)
    return path
}

/// Removes `path` now and forgets it.
func removeTemporaryPath(_ path: String) {
    temporaryPaths.withLock { $0.removeAll { $0 == path } }
    try? FileManager.default.removeItem(atPath: path)
}

/// Removes every path the suite registered.
func removeTemporaryPaths() {
    let paths = temporaryPaths.withLock { paths in
        defer { paths.removeAll() }
        return paths
    }
    for path in paths { try? FileManager.default.removeItem(atPath: path) }
}

func fail(_ message: String, file: StaticString = #fileID, line: UInt = #line) -> Never {
    fputs("FAIL: \(message) (\(file):\(line))\n", stderr)
    // The first failure removes the paths and aborts with the list's lock
    // held, so a failure on another thread waits for the abort instead of
    // ending the process while the removal runs.
    temporaryPaths.withLock { paths -> Never in
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
        abort()
    }
}

func check(
    _ value: Bool, _ message: @autoclosure () -> String,
    file: StaticString = #fileID, line: UInt = #line
) {
    if !value { fail(message(), file: file, line: line) }
}

/// Waits up to five seconds for `signal`.
func awaitSignal(
    _ signal: DispatchSemaphore, _ what: String = "callback completes",
    file: StaticString = #fileID, line: UInt = #line
) {
    check(signal.wait(timeout: .now() + 5) == .success, what, file: file, line: line)
}

/// Whether `signal` arrives within `milliseconds`.
func signalled(_ signal: DispatchSemaphore, within milliseconds: Int) -> Bool {
    signal.wait(timeout: .now() + .milliseconds(milliseconds)) == .success
}

/// A value a reply handler hands back to the thread that waits for it.
final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// A property its owner's threads read and write under a lock of its own.
@propertyWrapper
final class Guarded<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }

    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    /// Sets `replacement` and returns the value it replaced.
    func exchange(_ replacement: Value) -> Value {
        lock.withLock {
            defer { value = replacement }
            return value
        }
    }
}

/// An error's code, 0 for none, as FSKit's callers read it.
func code(_ error: (any Error)?) -> Int {
    (error as NSError?)?.code ?? 0
}

/// The next image's `name`: the system's, for a function this executable
/// defines too. Every other image's calls reach the system's directly.
func systemFunction<Function>(_ name: String, as type: Function.Type) -> Function {
    // RTLD_NEXT: the next image after this executable, the system library.
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -1), name) else {
        fatalError("the system \(name) is missing")
    }
    return unsafeBitCast(symbol, to: type)
}

/// The failed sessions' resume polls that have started and finished, which
/// an executable that replaces dispatch_after_f counts
/// (RotorFSVolumeHooks.swift).
let resumePollsStarted = Atomic<Int>(0)
let resumePollsFinished = Atomic<Int>(0)

// MARK: - Wire records and socket transfers

/// Copies `bytes` into the start of a fixed-size C array field.
func fill<Field>(_ field: inout Field, with bytes: some Collection<UInt8>) {
    withUnsafeMutableBytes(of: &field) { raw in
        precondition(bytes.count <= raw.count, "field holds \(raw.count) bytes")
        raw.copyBytes(from: bytes)
    }
}

/// The bytes of a fixed-size C array field.
func bytes<Field>(of field: Field) -> [UInt8] {
    withUnsafeBytes(of: field) { Array($0) }
}

/// A UUID's sixteen bytes.
func bytes(of identifier: UUID) -> [UInt8] {
    withUnsafeBytes(of: identifier.uuid) { Array($0) }
}

func wire32(_ value: some BinaryInteger) -> UInt32 { UInt32(value).bigEndian }
func wire64(_ value: some BinaryInteger) -> UInt64 { UInt64(value).bigEndian }
func host32(_ value: UInt32) -> UInt32 { UInt32(bigEndian: value) }
func host64(_ value: UInt64) -> UInt64 { UInt64(bigEndian: value) }

/// Sends all `count` bytes: false once the peer's end or an error stops it.
func sendAll(_ descriptor: Int32, _ bytes: UnsafeRawPointer?, _ count: Int) -> Bool {
    var done = 0
    while done < count {
        let sent = send(descriptor, bytes! + done, count - done, 0)
        if sent < 0 && errno == EINTR { continue }
        if sent <= 0 { return false }
        done += sent
    }
    return true
}

/// Receives exactly `count` bytes: false at the peer's end or on an error.
func receiveAll(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer?, _ count: Int) -> Bool {
    var done = 0
    while done < count {
        let received = recv(descriptor, bytes! + done, count - done, 0)
        if received < 0 && errno == EINTR { continue }
        if received <= 0 { return false }
        done += received
    }
    return true
}

func sendRecord<Record>(_ descriptor: Int32, _ record: Record) -> Bool {
    withUnsafeBytes(of: record) { sendAll(descriptor, $0.baseAddress, $0.count) }
}

func receiveRecord<Record>(_ descriptor: Int32, _ record: inout Record) -> Bool {
    withUnsafeMutableBytes(of: &record) { receiveAll(descriptor, $0.baseAddress, $0.count) }
}

func sendBytes(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    bytes.withUnsafeBytes { sendAll(descriptor, $0.baseAddress, $0.count) }
}

func receiveBytes(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: count)
    let received = bytes.withUnsafeMutableBytes { receiveAll(descriptor, $0.baseAddress, $0.count) }
    return received ? bytes : nil
}

/// zlib's CRC-32 of `bytes`, the data frames' checksum.
func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
    guard let base = bytes.baseAddress else { return UInt32(crc32(0, nil, 0)) }
    return UInt32(crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(bytes.count)))
}

/// A data frame's checksum: the CRC-32 of its header's other fields,
/// continued over its payload when the header flags it.
func dataChecksum(_ header: TLShareDataHeader, _ payload: UnsafeRawBufferPointer) -> UInt32 {
    withUnsafeBytes(of: header) { raw in
        let bytes = Array(raw)
        var sum = crc32(0, bytes, 36)
        sum = crc32(sum, Array(bytes[40...]), uInt(bytes.count - 40))
        if host32(header.flags) & UInt32(TLShareDataPayloadChecked) != 0, let base = payload.baseAddress {
            sum = crc32(sum, base.assumingMemoryBound(to: Bytef.self), uInt(payload.count))
        }
        return UInt32(sum)
    }
}

/// Flags `header` to check `payload` and seals its checksum.
func sealData(_ header: inout TLShareDataHeader, _ payload: UnsafeRawBufferPointer) {
    header.flags = wire32(TLShareDataPayloadChecked)
    header.checksum = dataChecksum(header, payload).bigEndian
}

/// Whether a data frame's checksum holds for `payload`.
func dataIntact(_ header: TLShareDataHeader, _ payload: UnsafeRawBufferPointer) -> Bool {
    dataChecksum(header, payload) == host32(header.checksum)
}

/// A connected AF_UNIX stream pair whose ends never raise SIGPIPE.
func socketPair() -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "socketpair")
    var yes: Int32 = 1
    for descriptor in pair {
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }
    return (pair[0], pair[1])
}

// MARK: - The Rust share server over a socket pair

/// The fingerprint every channel of a fixture's server presents.
let shareServerFingerprint = String(repeating: "0123456789abcdef", count: 4)

/// One end of a socket pair as the share server's channel (RotorFSChannelIO):
/// the table reaches it through its unmanaged pointer, a retain is a retain
/// of this object, and the descriptor closes with the last one. Its write
/// refuses an empty range, as the TLS channel does, so a zero-byte write
/// cannot hide a closed session.
private final class ShareServerChannel {
    let descriptor: Int32
    let fingerprint = Array(shareServerFingerprint.utf8CString)

    init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { _ = Darwin.close(descriptor) }

    static func from(_ channel: UnsafeMutableRawPointer?) -> ShareServerChannel {
        Unmanaged<ShareServerChannel>.fromOpaque(channel!).takeUnretainedValue()
    }

    static func poll(_ channel: UnsafeMutableRawPointer?, _ timeout: Int32) -> (Int32, Int16) {
        var ready = pollfd(fd: from(channel).descriptor, events: Int16(POLLIN), revents: 0)
        return (Darwin.poll(&ready, 1, timeout), ready.revents)
    }

    static let table = RotorFSChannelIO(
        read: { channel, bytes, length, timeout in
            let (ready, _) = ShareServerChannel.poll(channel, timeout)
            if ready == 0 || (ready < 0 && errno == EINTR) { return 0 }
            if ready < 0 { return -Int(errno) }
            let count = recv(ShareServerChannel.from(channel).descriptor, bytes, length, MSG_DONTWAIT)
            if count > 0 { return count }
            if count == 0 { return -Int(ECONNRESET) }
            return errno == EAGAIN || errno == EINTR ? 0 : -Int(errno)
        },
        write: { channel, bytes, length, _ in
            guard let bytes, length > 0 else { return EINVAL }
            return sendAll(ShareServerChannel.from(channel).descriptor, bytes, length)
                ? 0 : (errno == 0 ? EIO : errno)
        },
        finish: { channel, _ in
            shutdown(ShareServerChannel.from(channel).descriptor, SHUT_WR) == 0 ? 0 : errno
        },
        waitReadable: { channel, timeout in
            let (ready, events) = ShareServerChannel.poll(channel, timeout)
            if ready == 0 || (ready < 0 && errno == EINTR) { return 0 }
            if ready < 0 { return -errno }
            return events & Int16(POLLIN) != 0 ? 1 : -ECONNRESET
        },
        peerClosed: { channel in
            let (ready, events) = ShareServerChannel.poll(channel, 0)
            if ready < 0 { return errno == EINTR ? 0 : errno }
            return ready > 0 && events & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 ? ECONNRESET : 0
        },
        cancel: { channel in
            _ = shutdown(ShareServerChannel.from(channel).descriptor, SHUT_RDWR)
        },
        retain: { channel in
            Unmanaged<ShareServerChannel>.fromOpaque(channel!).retain().toOpaque()
        },
        release: { channel in
            Unmanaged<ShareServerChannel>.fromOpaque(channel!).release()
        },
        linkClass: { _ in nil },
        peerFingerprint: { channel, fingerprint in
            ShareServerChannel.from(channel).fingerprint.withUnsafeBufferPointer {
                fingerprint!.update(from: $0.baseAddress!, count: $0.count)
            }
            return 0
        },
        peerCertificate: { _, _, _ in ENOTSUP },
        arrivalInterface: { _, _ in ENOENT })
}

/// The production Rust share server over `root`, trusting one peer. Its
/// events go nowhere and its control descriptor ends at once. No FSEvents
/// stream watches its folder, so its change journal answers every poll with
/// Reset, as a share does before its stream starts: a case tells the journal
/// what a stream would (`noteChanges`), or that one failed to start
/// (`noteStreamFailed`).
final class ShareServer: @unchecked Sendable {
    let trust = UUID()
    let share = UUID()
    private var server: OpaquePointer?

    init(root: Int32) {
        let events = open("/dev/null", O_WRONLY | O_CLOEXEC)
        let control = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer {
            _ = Darwin.close(events)
            _ = Darwin.close(control)
        }
        var peer = RotorFSServerPeer()
        fill(&peer.trust, with: bytes(of: trust))
        fill(&peer.fingerprint, with: Array(shareServerFingerprint.utf8))
        var error: Int32 = 0
        server = withUnsafePointer(to: ShareServerChannel.table) { table in
            withUnsafePointer(to: peer) { peers in
                "Volume Fixture".withCString { name in
                    "127.0.0.1".withCString { address in
                        var config = RotorFSServerHostConfig()
                        config.root = root
                        fill(&config.share, with: bytes(of: share))
                        config.name = name
                        config.address = address
                        config.port = 1
                        config.peers = peers
                        config.peerCount = 1
                        config.events = events
                        config.control = control
                        config.channel = table
                        return RotorFSServerCreate(&config, &error)
                    }
                }
            }
        }
        check(server != nil, "production server: errno \(error)")
    }

    /// The client's end of a socket pair whose other end the server accepted
    /// as an authenticated channel.
    func acceptChannel() -> Int32 {
        let (serverEnd, clientEnd) = socketPair()
        let channel = Unmanaged.passRetained(ShareServerChannel(descriptor: serverEnd))
        let error = RotorFSServerAccept(server, channel.toOpaque())
        if error != 0 {
            channel.release()
            fail("the share server accepts a channel: errno \(error)")
        }
        return clientEnd
    }

    /// A new bulk-TCP session of the fixture's own.
    func connect() -> ShareConnection {
        ShareConnection(descriptor: acceptChannel(), trust: trust, share: share)
    }

    /// Tells the server's change journal what the share host's FSEvents
    /// stream would (RotorFSServerNoteChanges): with no events, that a stream
    /// started; otherwise one batch, each event an absolute path and its
    /// FSEvents flags.
    func noteChanges(_ events: [(path: String, flags: UInt32)]) {
        guard let server else { fail("the share server is running") }
        let paths = events.map { strdup($0.path) }
        defer { paths.forEach { free($0) } }
        let changes = zip(paths, events).map { RotorFSServerChange(path: $0, flags: $1.flags) }
        RotorFSServerNoteChanges(server, changes, changes.count, true)
    }

    /// Tells the server's change journal that the stream a poll wanted
    /// failed to start, as the share host does: polls answer ENOTSUP until a
    /// stream starts.
    func noteStreamFailed() {
        guard let server else { fail("the share server is running") }
        RotorFSServerNoteChanges(server, nil, 0, false)
    }

    /// Stops every session and joins the server's threads.
    func destroy() {
        guard let server else { return }
        check(RotorFSServerDestroy(server) == 0, "server joins before fixture teardown")
        self.server = nil
    }
}

/// A fixture's own session with the share server: a bulk-TCP primary that
/// speaks the share protocol as the extension's reader does, one exchange at
/// a time. A request the server's end stops answering fails the suite.
final class ShareConnection: @unchecked Sendable {
    struct Reply {
        var response: TLShareResponseWire
        var payload: [UInt8]
        var status: Int32 { Int32(bitPattern: host32(response.status)) }
        var transferred: UInt64 { host64(response.bytesTransferred) }
    }

    private let descriptor: Int32
    private let lock = NSLock()
    private var nextRequest: UInt64 = 1
    private var latestGeneration: UInt64 = 0

    fileprivate init(descriptor: Int32, trust: UUID, share: UUID) {
        self.descriptor = descriptor
        var hello = TLShareHelloWire()
        hello.magic = wire32(TLShareHelloMagic)
        hello.version = wire32(TLShareProtocolVersion)
        hello.requestedFlags = wire32(TLShareFlagReadWrite | TLShareFlagBulkTCP)
        fill(&hello.shareID, with: bytes(of: share))
        fill(&hello.trustID, with: bytes(of: trust))
        var config = TLShareConfigWire()
        check(
            sendRecord(descriptor, hello) && receiveRecord(descriptor, &config),
            "the fixture's own session hello")
        check(
            host32(config.magic) == UInt32(TLShareConfigMagic) && host32(config.status) == 0
                && host32(config.selectedTransport) == TLShareTransportTCP.rawValue,
            "the server grants the fixture a TCP session")
    }

    deinit { _ = Darwin.close(descriptor) }

    /// The generation of the server's latest response.
    var generation: UInt64 { lock.withLock { latestGeneration } }

    private func header(
        _ operation: TLShareOperation, flags: UInt32, handle: UInt64, generation: UInt64,
        offset: UInt64, length: UInt64, mode: UInt32, path: Int, second: Int
    ) -> TLShareRequestWire {
        var request = TLShareRequestWire()
        request.magic = wire32(TLShareRequestMagic)
        request.version = wire32(TLShareProtocolVersion)
        request.operation = operation.rawValue.bigEndian
        request.flags = flags.bigEndian
        request.requestID = nextRequest.bigEndian
        nextRequest += 1
        request.handle = handle.bigEndian
        request.generation = generation.bigEndian
        request.offset = offset.bigEndian
        request.length = length.bigEndian
        request.mode = mode.bigEndian
        request.pathLength = wire32(path)
        request.secondPathLength = wire32(second)
        return request
    }

    private func receiveReply(withPayload: Bool) -> Reply {
        var response = TLShareResponseWire()
        check(receiveRecord(descriptor, &response), "the share server answers the fixture")
        check(
            host32(response.magic) == UInt32(TLShareResponseMagic),
            "the share server's response framing")
        latestGeneration = host64(response.generation)
        var reply = Reply(response: response, payload: [])
        let length = Int(host32(response.payloadLength))
        if withPayload && reply.status == 0 && length > 0 {
            guard let payload = receiveBytes(descriptor, length) else {
                fail("the share server's response payload")
            }
            reply.payload = payload
        }
        return reply
    }

    /// One metadata exchange.
    func request(
        _ operation: TLShareOperation, flags: UInt32 = 0, handle: UInt64 = 0,
        generation: UInt64 = 0, length: UInt64 = 0, mode: UInt32 = 0,
        path: [UInt8] = [], second: [UInt8] = []
    ) -> Reply {
        lock.withLock {
            let request = header(
                operation, flags: flags, handle: handle, generation: generation, offset: 0,
                length: length, mode: mode, path: path.count, second: second.count)
            check(
                sendRecord(descriptor, request) && sendBytes(descriptor, path)
                    && sendBytes(descriptor, second),
                "the fixture's request reaches the share server")
            return receiveReply(withPayload: true)
        }
    }

    /// A read of `length` bytes at `offset`: the response, and the bytes its
    /// data frames carried.
    func read(handle: UInt64, offset: UInt64, length: UInt64) -> (Reply, [UInt8]) {
        lock.withLock {
            let request = header(
                TLShareOperationRead, flags: 0, handle: handle, generation: 0, offset: offset,
                length: length, mode: 0, path: 0, second: 0)
            let identifier = request.requestID
            check(sendRecord(descriptor, request), "the fixture's read reaches the share server")
            let reply = receiveReply(withPayload: false)
            guard reply.status == 0 else { return (reply, []) }
            var data = [UInt8](repeating: 0, count: Int(reply.transferred))
            var done = 0
            var sequence: UInt64 = 0
            while done < data.count {
                var frame = TLShareDataHeader()
                check(receiveRecord(descriptor, &frame), "the server's read data frame")
                let count = Int(host32(frame.payloadBytes))
                check(
                    host32(frame.magic) == UInt32(TLShareDataMagic)
                        && frame.requestID == identifier && host64(frame.sequence) == sequence
                        && host64(frame.logicalOffset) == offset + UInt64(done)
                        && count > 0 && count <= data.count - done,
                    "the server's read frames arrive in order")
                let intact = data.withUnsafeMutableBytes { buffer in
                    let payload = UnsafeMutableRawBufferPointer(rebasing: buffer[done..<done + count])
                    return receiveAll(descriptor, payload.baseAddress, count)
                        && dataIntact(frame, UnsafeRawBufferPointer(payload))
                }
                check(intact, "the server's read frame is intact")
                done += count
                sequence += 1
            }
            return (reply, data)
        }
    }

    /// A write of `bytes` at `offset`: the server's final response, or its
    /// refusal of the request.
    func write(handle: UInt64, offset: UInt64, bytes: [UInt8]) -> Reply {
        lock.withLock {
            let request = header(
                TLShareOperationWrite, flags: 0, handle: handle, generation: 0, offset: offset,
                length: UInt64(bytes.count), mode: 0, path: 0, second: 0)
            check(sendRecord(descriptor, request), "the fixture's write reaches the share server")
            let admitted = receiveReply(withPayload: false)
            guard admitted.status == 0 else { return admitted }
            var done = 0
            var sequence: UInt64 = 0
            while done < bytes.count {
                let count = min(bytes.count - done, Int(TLSharePayloadBytes))
                let sent = bytes.withUnsafeBytes { buffer in
                    let payload = UnsafeRawBufferPointer(rebasing: buffer[done..<done + count])
                    var frame = TLShareDataHeader()
                    frame.magic = wire32(TLShareDataMagic)
                    frame.version = wire32(TLShareProtocolVersion)
                    frame.requestID = request.requestID
                    frame.sequence = sequence.bigEndian
                    frame.logicalOffset = (offset + UInt64(done)).bigEndian
                    frame.payloadBytes = wire32(count)
                    sealData(&frame, payload)
                    return sendRecord(descriptor, frame)
                        && sendAll(descriptor, payload.baseAddress, count)
                }
                check(sent, "the fixture's write data reaches the share server")
                done += count
                sequence += 1
            }
            return receiveReply(withPayload: false)
        }
    }
}

/// The facts a response record carries, as the extension reads its root's.
func facts(_ response: TLShareResponseWire) -> RotorFSFileFacts {
    RotorFSFileFacts(
        identity: host64(response.itemID), parentIdentity: host64(response.parentID),
        size: host64(response.size), allocated: host64(response.allocatedSize),
        type: host32(response.itemType), mode: host32(response.mode), uid: host32(response.uid),
        gid: host32(response.gid), links: host32(response.linkCount),
        modifiedSeconds: Int64(bitPattern: host64(UInt64(bitPattern: response.modifySeconds))),
        modifiedNanoseconds: Int32(
            bitPattern: host32(UInt32(bitPattern: response.modifyNanoseconds))))
}

/// The facts of a directory the volume suites make up for a root.
func directoryFacts() -> RotorFSFileFacts {
    var root = RotorFSFileFacts()
    root.type = UInt32(TLShareItemTypeDirectory)
    root.identity = 1
    root.parentIdentity = 1
    root.mode = 0o755
    root.links = 1
    return root
}

/// Copies an item's attributes from one response record into another.
func copyAttributes(from source: TLShareResponseWire, to target: inout TLShareResponseWire) {
    target.itemType = source.itemType
    target.mode = source.mode
    target.uid = source.uid
    target.gid = source.gid
    target.linkCount = source.linkCount
    target.size = source.size
    target.allocatedSize = source.allocatedSize
    target.itemID = source.itemID
    target.parentID = source.parentID
    target.modifySeconds = source.modifySeconds
    target.modifyNanoseconds = source.modifyNanoseconds
}

// MARK: - FSKit objects a suite hands the volume

func fileName(_ name: String) -> FSFileName { FSFileName(string: name) }

/// An object standing in for an FSKit argument the volume never reads.
private final class Unread: NSObject {}

/// The caller's context: the volume never reads it, so any object stands in.
func testContext() -> FSContext { unsafeBitCast(Unread(), to: FSContext.self) }

/// A mount's options, which the volume never reads either.
func testTaskOptions() -> FSTaskOptions { unsafeBitCast(Unread(), to: FSTaskOptions.self) }

/// A real read buffer of `length` bytes, each set to `fill`.
func readBuffer(_ length: Int, fill: UInt8 = 0) -> FSMutableFileDataBuffer {
    guard let buffer = FSMutableFileDataBuffer.testBuffer(length: UInt(length)) else {
        fail("FSMutableFileDataBuffer builds a \(length)-byte buffer")
    }
    check(buffer.length == length, "the buffer has the length it was made with")
    buffer.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: fill) }
    return buffer
}

/// A buffer's bytes.
func contents(_ buffer: FSMutableFileDataBuffer) -> [UInt8] {
    buffer.withUnsafeMutableBytes { Array($0) }
}

/// The entries a listing packs, standing in for FSKit's packer: the volume
/// calls -packEntryWithName:… on it as it would on FSKit's. FSKit's packer
/// for a listing that asked for attributes accepts an entry without them
/// and packs nothing, and so does this one.
final class Packer: NSObject, @unchecked Sendable {
    var names: [String] = []
    var verifier: UInt64 = 0
    var nextCookie: UInt64 = 0
    /// How many entries it accepts; 0 for any number.
    var limit = 0
    var onPack: (() -> Void)?
    /// Whether the listing asked for attributes, which `list` sets.
    var attributesRequested = false

    @objc(packEntryWithName:itemType:itemID:nextCookie:attributes:)
    func packEntry(
        name: FSFileName, itemType: Int, itemID: UInt64, nextCookie cookie: UInt64,
        attributes: FSItem.Attributes?
    ) -> Bool {
        onPack?()
        if attributesRequested && attributes == nil { return true }
        if limit != 0 && names.count >= limit { return false }
        nextCookie = cookie
        names.append(name.string ?? "")
        return true
    }

    var packer: FSDirectoryEntryPacker { unsafeBitCast(self, to: FSDirectoryEntryPacker.self) }
}

/// Fails the suite unless every FSKit reply getter, and the read buffer
/// factory, that Tests/RotorFSFSKitReplies.swift reaches is on this macOS's
/// classes.
func checkReplyGetters() {
    let missing = missingFSKitReplyGetters()
    check(missing.isEmpty, "FSKit still answers \(missing.joined(separator: ", "))")
}

// MARK: - The volume's own state

extension FSVolume {
    /// The extension's share volume this is.
    var remote: RotorFSRemoteVolume {
        guard let volume = self as? RotorFSRemoteVolume else { fail("a share volume") }
        return volume
    }

    /// Admits `operation` as the volume admits its own, refused with an error
    /// in the POSIX domain.
    func submit(
        _ operation: @escaping () -> (() -> Void)?, items: [FSItem], global: Bool,
        readBarrier: UInt32 = UInt32(RotorFSVolumeReadBarrierAll),
        rejected: @escaping (NSError) -> Void
    ) {
        remote.submit(
            items: items, global: global, readBarrier: readBarrier,
            rejected: { failure in
                guard let error = failure.error else { fail("a refusal carries an errno") }
                rejected(error)
            }, operation)
    }

    /// The attributes FSKit would be handed for `file` under `parent`, or
    /// under its namespace parent for nil.
    func attributes(forFile file: RotorFSFile, parent: RotorFSFile?) -> FSItem.Attributes {
        RotorFSRemoteVolume.attributes(
            RotorFSVolumeAttributesForFile(
                volumeCore(self), Unmanaged.passUnretained(file).toOpaque(),
                parent.map { Unmanaged.passUnretained($0).toOpaque() }))
    }
}

/// The volume's Rust core.
func volumeCore(_ volume: FSVolume) -> OpaquePointer {
    guard let core = volume.remote.core else { fail("the volume holds its Rust core") }
    return core
}

/// The volume's root item.
func root(_ volume: FSVolume) -> RotorFSFileItem {
    guard let item = RotorFSVolumeRoot(volumeCore(volume)) else { fail("the volume has a root") }
    return Unmanaged<RotorFSFileItem>.fromOpaque(item).takeUnretainedValue()
}

/// The volume's space as FSKit reads it.
func statistics(_ volume: FSVolume) -> FSStatFSResult { volume.remote.volumeStatistics }

/// Sets each file's observation time to zero, as a stale observation is,
/// under the volume's condition.
func expireObservations(_ volume: FSVolume, _ items: RotorFSFileItem...) {
    VolumeCondition.of(volume).withLock {
        for item in items { item.file.observedAt = 0 }
    }
}

/// Lends `bytes` to the core as a name's text; nil lends a name with no text.
func withName<Result>(_ bytes: [UInt8]?, _ body: (RotorFSVolumeText) -> Result) -> Result {
    guard let bytes else { return body(RotorFSVolumeText()) }
    return bytes.withUnsafeBufferPointer { buffer in
        withUnsafePointer(to: 0 as UInt8) { empty in
            body(RotorFSVolumeText(bytes: buffer.baseAddress ?? empty, length: buffer.count))
        }
    }
}

/// The volume over `reader` the extension mounts, whose admission waits up
/// to `admission` for room. The volume's core holds the reader's owner from
/// then on.
func makeVolume(
    _ reader: some ReaderOwner, root: RotorFSFileFacts, name: String = "test",
    readOnly: Bool = false, admission: Duration = .seconds(RotorFSVolumeAdmissionSeconds)
) -> FSVolume {
    let made = withExtendedLifetime(reader) {
        recordingExecutor {
            RotorFSRemoteVolume(
                identifier: FSVolume.Identifier(uuid: UUID()), name: fileName(name),
                reader: reader.rustOwner(), root: root, readOnly: readOnly, admission: admission)
        }
    }
    guard let volume = made else { fail("the volume initializes") }
    return volume
}

// MARK: - Readers and files

/// A Rust reader's native owner, as a suite holds one: the extension's
/// (RotorFSShareReader) or a fixture's. Each call below enters the reader's
/// monitor with its owner held, as the extension's own calls do.
protocol ReaderOwner: AnyObject {
    /// The Rust reader, which lives as long as its owner.
    func rustOwner() -> OpaquePointer
}

extension RotorFSShareReader: ReaderOwner {
    func rustOwner() -> OpaquePointer { core }
}

extension ReaderOwner {
    /// The share's name as its server spelled it, every character kept.
    var shareName: String? {
        let name = RotorFSReaderShareName(rustOwner())
        guard name.length != 0 else { return nil }
        return withUnsafeBytes(of: name.bytes) {
            String(validating: $0.prefix(name.length), as: UTF8.self)
        }
    }

    var shareWritable: Bool { RotorFSReaderWritable(rustOwner()) }
    var fileSystemCaseFormat: UInt32 { RotorFSReaderCaseFormat(rustOwner()) }

    /// Admits the read lanes at the broker sockets `sockets`.
    func connectReadLaneSockets(_ sockets: [String]) throws {
        let paths = sockets.map { Array($0.utf8) }
        var failure = RotorFSReaderFailure()
        let admitted = withExtendedLifetime(self) {
            lendTexts(paths) { RotorFSReaderAdmitLanes(rustOwner(), $0.baseAddress, $0.count, &failure) }
        }
        if !admitted { throw RotorFSReaderError(failure, operation: "lane admission").error }
    }

    /// Admits the write lanes at the broker sockets `sockets`, one for each
    /// read lane, in the read lanes' order.
    func connectWriteLaneSockets(_ sockets: [String]) throws {
        let paths = sockets.map { Array($0.utf8) }
        var failure = RotorFSReaderFailure()
        let admitted = withExtendedLifetime(self) {
            lendTexts(paths) {
                RotorFSReaderAdmitWriteLanes(rustOwner(), $0.baseAddress, $0.count, &failure)
            }
        }
        if !admitted { throw RotorFSReaderError(failure, operation: "write lane admission").error }
    }

    /// Attaches the metadata sibling at the broker socket `socket`; none
    /// for nil or empty.
    func connectMetadataSocket(_ socket: String?) throws {
        let paths = (socket ?? "").isEmpty ? [] : [Array(socket!.utf8)]
        var failure = RotorFSReaderFailure()
        let attached = withExtendedLifetime(self) {
            lendTexts(paths) {
                RotorFSReaderAttachMetadata(rustOwner(), $0.first ?? RotorFSReaderText(), &failure)
            }
        }
        if !attached { throw RotorFSReaderError(failure, operation: "metadata attachment").error }
    }

    /// The facts of the share's root, as the extension looks it up.
    func rootFacts() throws -> RotorFSFileFacts {
        var input = RotorFSMetadataInput()
        input.request.operation = TLShareOperationLookup.rawValue
        input.validPaths = true
        let result = withExtendedLifetime(self) { RotorFSReaderMetadata(rustOwner(), &input) }
        defer { RotorFSMetadataProjectionRelease(result.value) }
        if !result.success { throw RotorFSReaderError(result.failure, operation: "operation").error }
        guard RotorFSMetadataProjectionKind(result.value) == 1,
            let wire = RotorFSMetadataProjectionItem(result.value, 0).wire
        else { fail("the root's lookup carries its attributes") }
        return facts(UnsafeRawPointer(wire).loadUnaligned(as: TLShareResponseWire.self))
    }

    /// Stops the reader for good, as an unmounted share's is.
    func invalidate() {
        withExtendedLifetime(self) { RotorFSReaderInvalidate(rustOwner()) }
    }
}

/// Lends `body` each path's bytes as the reader's texts.
private func lendTexts<Value>(
    _ paths: [[UInt8]], _ body: (UnsafeBufferPointer<RotorFSReaderText>) -> Value
) -> Value {
    let bytes = paths.flatMap { $0 }
    return bytes.withUnsafeBufferPointer { buffer in
        var start = 0
        let texts = paths.map { path in
            defer { start += path.count }
            return RotorFSReaderText(bytes: buffer.baseAddress.map { $0 + start }, length: path.count)
        }
        return texts.withUnsafeBufferPointer(body)
    }
}

/// How far a file's revocation from the kernel's cache has come.
enum FileRevocation: UInt64 {
    case none, pending, complete
}

/// A file's Rust record, as the volume suites read it: under the volume's
/// condition, or while the volume is idle.
extension RotorFSFile {
    var facts: RotorFSFileFacts { RotorFSFileRecordRead(record).facts }
    var handle: UInt64 { RotorFSFileRecordRead(record).handle }
    var writableHandle: Bool { RotorFSFileRecordRead(record).writable }
    var revocation: FileRevocation {
        guard let revocation = FileRevocation(rawValue: RotorFSFileRecordRead(record).revocation)
        else { fail("a revocation the record knows") }
        return revocation
    }
    /// The errno of the failure the record holds, 0 for none.
    var failureCode: Int { Int(RotorFSFileRecordFailure(record)) }
    /// When the file's facts were last observed; zero makes them stale.
    var observedAt: UInt64 {
        get { RotorFSFileRecordRead(record).observed }
        set { RotorFSFileRecordSetObserved(record, newValue) }
    }
}

// MARK: - Driving a volume through FSKit's handlers

typealias VolumeHandler = FSVolume.Handler & FSVolume.ReadWriteHandler & FSVolume.DataCacheHandler

func handler(_ volume: FSVolume) -> any VolumeHandler {
    guard let handler = volume as? any VolumeHandler else {
        fail("the volume answers FSKit's handlers")
    }
    return handler
}

/// Runs `action` as an operation the volume admitted, on its executor, and
/// waits for its completion.
func execute(_ volume: FSVolume, _ action: @escaping () -> Void) {
    let done = DispatchSemaphore(value: 0)
    volume.submit(
        {
            action()
            return { done.signal() }
        }, items: [], global: false,
        rejected: { _ in fail("test operation accepted") })
    awaitSignal(done)
}

/// The item `name` names in `parent` when `expected` is 0, after checking
/// the lookup's status.
@discardableResult
func lookup(
    _ volume: FSVolume, _ parent: FSItem, _ name: String, _ expected: Int32 = 0,
    file: StaticString = #fileID, line: UInt = #line
) -> RotorFSFileItem! {
    let done = DispatchSemaphore(value: 0)
    let found = Box<RotorFSFileItem?>(nil)
    handler(volume).lookupItem(named: fileName(name), in: parent, context: testContext()) {
        result, error in
        check(code(error) == Int(expected), "lookup status \(code(error))", file: file, line: line)
        if expected == 0 {
            found.value = result?.foundItem as? RotorFSFileItem
            check(found.value != nil, "looked up item", file: file, line: line)
        }
        done.signal()
    }
    awaitSignal(done, file: file, line: line)
    return found.value
}

/// Opens `item` without caching: nil, or the error.
func open(_ volume: FSVolume, _ item: FSItem, write: Bool = false) -> NSError? {
    let done = DispatchSemaphore(value: 0)
    let failure = Box<NSError?>(nil)
    handler(volume).open(
        item, modes: write ? .write : .read, cacheMode: .none, context: testContext()
    ) { result, error in
        failure.value = error as NSError?
        check(result != nil || error != nil, "open result")
        done.signal()
    }
    awaitSignal(done)
    return failure.value
}

/// Writes `data` at `offset`, which the volume admits before it returns and
/// answers once a worker copied it. An admitted write reports all of its
/// bytes.
func write(_ volume: FSVolume, _ item: FSItem, _ offset: Int64, _ data: Data) -> NSError? {
    let failure = Box<NSError?>(nil)
    let done = DispatchSemaphore(value: 0)
    handler(volume).write(contents: data, to: item, at: offset) { result, error in
        failure.value = error as NSError?
        check(result != nil || error != nil, "write result")
        check(
            error != nil || result?.actuallyWritten == data.count,
            "an admitted write reports its \(data.count) bytes")
        done.signal()
    }
    awaitSignal(done, "local write admission completes")
    return failure.value
}

func write(_ volume: FSVolume, _ item: FSItem, _ offset: Int64, _ text: String) -> NSError? {
    write(volume, item, offset, Data(text.utf8))
}

func synchronize(_ volume: FSVolume) -> NSError? {
    let done = DispatchSemaphore(value: 0)
    let failure = Box<NSError?>(nil)
    handler(volume).synchronize(flags: .wait) { error in
        failure.value = error as NSError?
        done.signal()
    }
    awaitSignal(done)
    return failure.value
}

func close(_ volume: FSVolume, _ item: FSItem) {
    let done = DispatchSemaphore(value: 0)
    handler(volume).close(item, context: testContext()) { done.signal() }
    awaitSignal(done)
}

func stop(_ volume: FSVolume) {
    let done = DispatchSemaphore(value: 0)
    handler(volume).deactivateVolume(options: []) { _ in done.signal() }
    awaitSignal(done)
}

/// Lists `directory` into `packer` from `cookie` under `verifier`, keeping
/// the verifier the reply carries.
func list(
    _ volume: FSVolume, _ directory: FSItem, verifier: UInt64 = 0, cookie: UInt64 = 0,
    into packer: Packer = Packer(), attributes: FSItem.GetAttributesRequest? = FSItem
        .GetAttributesRequest()
) -> NSError? {
    let done = DispatchSemaphore(value: 0)
    let failure = Box<NSError?>(nil)
    packer.attributesRequested = attributes != nil
    handler(volume).enumerateDirectory(
        directory, startingAt: FSDirectoryCookie(rawValue: cookie), verifier: FSDirectoryVerifier(rawValue: verifier),
        attributes: attributes, packer: packer.packer, context: testContext()
    ) { result, error in
        failure.value = error as NSError?
        check(result != nil || error != nil, "enumeration result")
        packer.verifier = result?.currentVerifier.rawValue ?? 0
        done.signal()
    }
    awaitSignal(done)
    return failure.value
}

/// The item's attributes through FSKit: nil, or the error.
func attributes(_ volume: FSVolume, _ item: FSItem) -> NSError? {
    let done = DispatchSemaphore(value: 0)
    let failure = Box<NSError?>(nil)
    handler(volume).getAttributes(FSItem.GetAttributesRequest(), of: item, context: testContext()) {
        result, error in
        check(result != nil || error != nil, "attributes result")
        failure.value = error as NSError?
        done.signal()
    }
    awaitSignal(done)
    return failure.value
}

/// Reads `length` bytes at `offset` into `buffer`, checks that a reply
/// without an error reports `expected` bytes read, and checks the reply
/// with `verify`, which runs in the reply handler.
func read(
    _ volume: FSVolume, _ item: FSItem, _ offset: Int64, _ length: Int,
    into buffer: FSMutableFileDataBuffer, reporting expected: Int,
    file: StaticString = #fileID, line: UInt = #line,
    _ verify: @escaping @Sendable (FSReadFileResult?, NSError?) -> Void
) {
    let done = DispatchSemaphore(value: 0)
    handler(volume).read(from: item, at: offset, length: length, into: buffer) { result, error in
        if error == nil {
            check(
                result?.actuallyRead == expected, "the read reports \(expected) bytes read",
                file: file, line: line)
        }
        verify(result, error as NSError?)
        done.signal()
    }
    awaitSignal(done)
}
