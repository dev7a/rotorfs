import Darwin
import Dispatch
import Foundation
import RotorFSCore
import Synchronization

// The extension's broker client (Extension/RotorFSBrokerClient.swift) over
// real containers and a broker listening in this process.
// CoreRust/src/broker_tests.rs and CoreRust/tests/broker_faults.rs hold the
// socket-path check, the peer checks, the exchange and the response decoder;
// these cases check what Swift adds: the socket path's file-system
// representation and the container's broker root it spells for Rust, the
// credential and control descriptor a granted exchange becomes, and the
// NSError a refusal becomes.

/// The suite's mkdtemp directory, which a failed check removes before it
/// stops the suite.
private let suiteDirectory = Mutex<String?>(nil)

private func fail(_ message: String, line: UInt = #line) -> Never {
    fputs("FAIL: \(message) (RotorFSBrokerClientTests.swift:\(line))\n", stderr)
    // The removal and the abort run under the lock, so a failure on the
    // broker's thread waits for them instead of ending the process first.
    suiteDirectory.withLock { directory -> Never in
        if let directory { try? FileManager.default.removeItem(atPath: directory) }
        abort()
    }
}

private func check(_ value: Bool, _ message: @autoclosure () -> String, line: UInt = #line) {
    if !value { fail(message(), line: line) }
}

private func valid(_ socket: String, _ container: URL?) -> Bool {
    RotorFSBrokerClient.socketIsValid(socket, root: RotorFSBrokerClient.root(of: container))
}

private func directoryURL(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

/// `<root>/<name>/b/ABCDEF/s`, every directory 0700 and the socket 0600,
/// with a listener on the socket. Each name is stored as spelled.
private func makeContainer(_ root: String, _ name: String) -> (socket: String, listener: Int32) {
    let container = "\(root)/\(name)"
    for directory in [container, "\(container)/b", "\(container)/b/ABCDEF"] {
        check(mkdir(directory, 0o700) == 0 && chmod(directory, 0o700) == 0, "mkdir \(directory)")
    }
    let socket = "\(container)/b/ABCDEF/s"
    let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    check(listener >= 0, "a listener")
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socket.utf8)
    check(path.count < MemoryLayout.size(ofValue: address.sun_path), "the socket path fits")
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    check(bound == 0 && chmod(socket, 0o600) == 0 && listen(listener, 4) == 0, "listen")
    return (socket, listener)
}

private func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { fail("realpath \(path)") }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A resolved path as Foundation standardizes it: without a leading /private
/// where the shorter path exists.
private func standardized(_ real: String) -> String {
    if real.hasPrefix("/private/"), access(String(real.dropFirst(8)), F_OK) == 0 {
        return String(real.dropFirst(8))
    }
    return real
}

/// The broker root the container's spellings give, and the socket paths
/// they accept and refuse: the container through a link, in realpath's
/// spelling with and without /private, and as a file URL from a string; a
/// container that is not a file URL has no root. A socket path holding
/// U+0000, before other characters or at the end where the file-system
/// representation would drop it, names no socket, and neither does one a
/// byte-order mark leads. (A Swift string holds no lone surrogate, so the
/// representation Foundation cannot form for one is not reached.)
private func pathTests(_ root: String, _ socket: String, _ containerPath: String) {
    let container = directoryURL(containerPath)
    let real = realPath(containerPath)
    let expected = standardized(real) + "/b"
    check(
        real.hasPrefix("/private/") && !expected.hasPrefix("/private/"),
        "the temporary directory resolves under /private, which the root drops")
    check(
        RotorFSBrokerClient.root(of: container) == Data(expected.utf8),
        "the broker root is the container's b, resolved and standardized")
    check(valid(socket, container), "the container's socket")

    let alias = "\(root)/alias"
    check(symlink(containerPath, alias) == 0, "an alias of the container")
    check(
        RotorFSBrokerClient.root(of: directoryURL(alias)) == Data(expected.utf8),
        "the root resolves the container's link")
    check(valid(socket, directoryURL(alias)), "the socket under the linked container")
    check(valid("\(alias)/b/ABCDEF/s", container), "the socket spelled through the link")
    check(unlink(alias) == 0, "unlink the alias")

    let other = real.hasPrefix("/private/") ? String(real.dropFirst(8)) : "/private" + real
    for spelling in [real, other] where access(spelling, F_OK) == 0 {
        check(valid(socket, directoryURL(spelling)), "the container spelled \(spelling)")
    }
    guard let web = URL(string: "https://example.com" + containerPath),
        let file = URL(string: "file://" + containerPath)
    else { fail("the container's URLs") }
    check(RotorFSBrokerClient.root(of: web) == nil, "a web URL has no broker root")
    check(!valid(socket, web), "a web URL names no container")
    check(RotorFSBrokerClient.root(of: nil) == nil && !valid(socket, nil), "no container")
    check(valid(socket, file), "the container as a file URL from a string")

    let refused = [
        socket + "\u{0}junk", socket + "\u{0}", socket + "\u{0}\u{0}", socket + "/\u{0}",
        "\u{FEFF}" + socket, "", "/",
    ]
    for path in refused {
        check(!valid(path, container), "the socket path \(path.debugDescription) is refused")
    }
}

/// A file URL decomposes a container's name, so a container whose name is
/// stored precomposed names no socket, while one stored decomposed takes its
/// socket path in either form.
private func compositionTests(_ root: String) {
    let precomposed = "Caf\u{E9}"
    let decomposed = "Cafe\u{301}"
    check(mkdir("\(root)/n1", 0o700) == 0 && mkdir("\(root)/n2", 0o700) == 0, "mkdir n1 n2")
    let first = makeContainer(root, "n1/\(precomposed)")
    let second = makeContainer(root, "n2/\(decomposed)")
    for form in [precomposed, decomposed] {
        for given in [precomposed, decomposed] {
            check(
                !valid("\(root)/n1/\(given)/b/ABCDEF/s", directoryURL("\(root)/n1/\(form)")),
                "a precomposed container refuses its socket")
            check(
                valid("\(root)/n2/\(given)/b/ABCDEF/s", directoryURL("\(root)/n2/\(form)")),
                "a decomposed container takes its socket in either form")
        }
    }
    _ = close(first.listener)
    _ = close(second.listener)
}

/// Whether the peer of `descriptor` has closed its end; it reads nothing,
/// and a descriptor whose peer is open answers at once.
private func peerClosed(_ descriptor: Int32) -> Bool {
    var byte: UInt8 = 0
    return recv(descriptor, &byte, 1, MSG_DONTWAIT) == 0
}

private func socketPair() -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "socketpair")
    return (pair[0], pair[1])
}

/// The control descriptor closes when it is dropped, and taking it hands it
/// over open.
private func controlTests() {
    let (dropped, droppedPeer) = socketPair()
    do { _ = RotorFSBrokerControl(dropped) }
    check(peerClosed(droppedPeer), "a dropped control descriptor closes")
    let (taken, takenPeer) = socketPair()
    check(RotorFSBrokerControl(taken).take() == taken, "the control hands its descriptor over")
    check(!peerClosed(takenPeer), "a taken control descriptor stays open")
    for descriptor in [droppedPeer, taken, takenPeer] { _ = close(descriptor) }
}

private func setField<Field>(_ field: inout Field, _ bytes: [UInt8]) {
    withUnsafeMutableBytes(of: &field) { field in
        field.initializeMemory(as: UInt8.self, repeating: 0)
        field.copyBytes(from: bytes)
    }
}

private func uuidBytes(_ uuid: UUID) -> [UInt8] { withUnsafeBytes(of: uuid.uuid) { Array($0) } }

/// A valid response: RDMA with an address, a device and both GIDs, or with
/// the TCP flag a fallback host and no GIDs.
private func response(trust: UUID, share: UUID, flags: Int) -> TLConnectionBrokerResponseWire {
    var wire = TLConnectionBrokerResponseWire()
    wire.magic = UInt32(TLConnectionBrokerResponseMagic).bigEndian
    wire.version = UInt32(TLConnectionBrokerProtocolVersion).bigEndian
    wire.readLaneCount = UInt32(1).bigEndian
    wire.flags = UInt32(flags).bigEndian
    wire.port = UInt16(19820).bigEndian
    wire.shareNameLength = UInt32(4).bigEndian
    setField(&wire.shareName, Array("Test".utf8))
    setField(&wire.trustID, uuidBytes(trust))
    setField(&wire.shareID, uuidBytes(share))
    if flags & Int(TLConnectionBrokerFlagInitialTCP) != 0 {
        wire.fallbackHostLength = UInt16(12).bigEndian
        setField(&wire.fallbackHost, Array("peer-a.local".utf8))
    } else {
        wire.addressLength = UInt16(9).bigEndian
        setField(&wire.address, Array("127.0.0.1".utf8))
        wire.deviceNameLength = UInt16(8).bigEndian
        setField(&wire.deviceName, Array("rdma_en3".utf8))
        setField(&wire.clientGID, [UInt8](repeating: 0x11, count: 16))
        setField(&wire.serverGID, [UInt8](repeating: 0x22, count: 16))
    }
    return wire
}

/// A region a credential names: its name's 32 bytes, its length and the
/// link's ID.
private func regionFields(_ region: RotorFSReaderRegion) -> (name: [UInt8], bytes: UInt64, link: [UInt8]) {
    (
        withUnsafeBytes(of: region.name) { Array($0) }, region.bytes,
        withUnsafeBytes(of: region.link) { Array($0) }
    )
}

/// Whether a credential names no region: its name, length and link all zero.
private func namesNoRegion(_ region: RotorFSReaderRegion) -> Bool {
    let fields = regionFields(region)
    return fields.name.allSatisfy { $0 == 0 } && fields.bytes == 0
        && fields.link.allSatisfy { $0 == 0 }
}

private func transfer(_ descriptor: Int32, _ bytes: UnsafeMutableRawBufferPointer, write: Bool)
    -> Bool
{
    var done = 0
    while done < bytes.count {
        let count =
            write
            ? Darwin.write(descriptor, bytes.baseAddress! + done, bytes.count - done)
            : Darwin.read(descriptor, bytes.baseAddress! + done, bytes.count - done)
        if count < 0 && errno == EINTR { continue }
        if count <= 0 { return false }
        done += count
    }
    return true
}

/// Serves the next connection on `listener` with `serve` on another thread,
/// and closes it after; the semaphore says the connection was served.
private func serveNext(
    _ listener: Int32, _ serve: @escaping @Sendable (Int32) -> Void
) -> DispatchSemaphore {
    let served = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let client = accept(listener, nil, nil)
        check(client >= 0, "the broker accepts")
        serve(client)
        _ = close(client)
        served.signal()
    }
    return served
}

/// A broker that reads a request with `magic` for `connection` and answers
/// it with `response`. With `more` it then sends one byte more on the same
/// connection, which only a case that keeps the connection open reads; a
/// client that closes once it has the response gets the response alone.
private func answer(
    _ magic: Int, _ connection: UUID, _ response: TLConnectionBrokerResponseWire,
    more: Bool = false
) -> @Sendable (Int32) -> Void {
    { client in
        var request = TLConnectionBrokerRequestWire()
        check(
            withUnsafeMutableBytes(of: &request) { transfer(client, $0, write: false) },
            "the broker reads the request")
        check(UInt32(bigEndian: request.magic) == UInt32(magic), "the request's magic")
        check(
            UInt32(bigEndian: request.version) == UInt32(TLConnectionBrokerProtocolVersion),
            "the request's version")
        check(
            withUnsafeBytes(of: request.connectionID) { Array($0) } == uuidBytes(connection),
            "the request names the connection")
        var reply = response
        check(
            withUnsafeMutableBytes(of: &reply) { transfer(client, $0, write: true) },
            "the broker answers")
        guard more else { return }
        var byte: UInt8 = 0x21
        check(write(client, &byte, 1) == 1, "the broker sends a byte more")
    }
}

private func awaitServed(_ served: DispatchSemaphore) {
    check(served.wait(timeout: .now() + 5) == .success, "the broker served the connection")
}

/// Expects the exchange to fail with `code` and `message`, as an NSError in
/// the broker domain that carries the text alone.
private func refused(
    _ exchange: () throws(RotorFSBrokerFailure) -> RotorFSBrokerGrant, code: Int32,
    _ message: String, line: UInt = #line
) {
    do {
        _ = try exchange()
        fail("the exchange is refused with \(message)", line: line)
    } catch {
        let reported = error.error
        check(
            error.code == code && error.message == message && reported.code == Int(code)
                && reported.domain == "com.dev7a.RotorFS.broker"
                && reported.localizedDescription == message && reported.userInfo.count == 1,
            "refused with \(code) \(message), got \(reported)", line: line)
    }
}

/// Full exchanges with a broker of this process: an RDMA credential with two
/// sibling lanes, a metadata sibling and a share name a byte-order mark
/// leads, which arrives with the exchange's connection; a TCP credential
/// with none of those; and the refusals, each the NSError Rust's errno and
/// text make.
private func exchangeTests(_ socket: String, _ listener: Int32, _ container: URL) {
    let root = RotorFSBrokerClient.root(of: container)
    let connection = UUID()
    let trust = UUID()
    let share = UUID()
    let pid = getpid()
    let exchange: (String, pid_t, Data?) throws(RotorFSBrokerFailure) -> RotorFSBrokerGrant = {
        try RotorFSBrokerClient.credential(connection: connection, socket: $0, pid: $1, root: $2)
    }

    var direct = response(trust: trust, share: share, flags: Int(TLConnectionBrokerFlagReadWrite))
    let lanes = ["/private/tmp/rotorfs-lane-1/s", "/private/tmp/rotorfs-lane-2/s"]
    direct.readLaneCount = UInt32(3).bigEndian
    withUnsafeMutableBytes(of: &direct.readLaneSockets) { field in
        let stride = Int(TLConnectionBrokerSocketPathBytes)
        for (index, lane) in lanes.enumerated() {
            UnsafeMutableRawBufferPointer(rebasing: field[index * stride..<(index + 1) * stride])
                .copyBytes(from: Array(lane.utf8))
        }
    }
    setField(&direct.metadataSocket, Array("/private/tmp/rotorfs-metadata/s".utf8))
    // A write lane for each of the three read lanes.
    let writers = (0..<3).map { "/private/tmp/rotorfs-writer-\($0)/s" }
    direct.writeLaneCount = UInt32(writers.count).bigEndian
    withUnsafeMutableBytes(of: &direct.writeLaneSockets) { field in
        let stride = Int(TLConnectionBrokerSocketPathBytes)
        for (index, writer) in writers.enumerated() {
            UnsafeMutableRawBufferPointer(rebasing: field[index * stride..<(index + 1) * stride])
                .copyBytes(from: Array(writer.utf8))
        }
    }
    let marked: [UInt8] = [0xef, 0xbb, 0xbf, 0x48, 0x69]
    setField(&direct.shareName, marked)
    direct.shareNameLength = UInt32(marked.count).bigEndian
    var served = serveNext(
        listener, answer(Int(TLConnectionBrokerRequestMagic), connection, direct, more: true))
    do throws(RotorFSBrokerFailure) {
        let grant = try exchange(socket, pid, root)
        awaitServed(served)
        let credential = grant.credential
        check(
            credential.rdmaDevice == "rdma_en3" && credential.readWrite
                && !credential.initialTCP && credential.trustID == trust
                && credential.shareID == share,
            "an RDMA credential's device, access and identifiers")
        check(
            credential.clientGID == Data(repeating: 0x11, count: 16)
                && credential.serverGID == Data(repeating: 0x22, count: 16),
            "an RDMA credential's GIDs")
        check(namesNoRegion(credential.region), "an RDMA credential with no region names one")
        check(
            credential.readLaneSockets == lanes
                && credential.metadataSocket == "/private/tmp/rotorfs-metadata/s",
            "the sibling lanes and the metadata sibling")
        check(credential.writeLaneSockets == writers, "the write lanes, in the read lanes' order")
        check(
            Array(credential.shareName.utf16) == [0xfeff, 0x48, 0x69],
            "the share's name keeps its byte-order mark")
        let descriptor = grant.control.take()
        check(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0, "the connection is close-on-exec")
        check(fcntl(descriptor, F_GETFL) & O_NONBLOCK != 0, "the connection is non-blocking")
        // The broker sent its byte more before it said it served the
        // connection, so a recv that does not wait finds it.
        var more: UInt8 = 0
        check(
            recv(descriptor, &more, 1, 0) == 1 && more == 0x21,
            "the control descriptor is the exchange's connection")
        _ = close(descriptor)
    } catch {
        fail("an RDMA credential: \(error.error)")
    }

    served = serveNext(
        listener,
        answer(
            Int(TLConnectionBrokerRequestMagic), connection,
            response(trust: trust, share: share, flags: Int(TLConnectionBrokerFlagInitialTCP))))
    do throws(RotorFSBrokerFailure) {
        let credential = try exchange(socket, pid, root).credential
        awaitServed(served)
        check(
            credential.initialTCP && !credential.readWrite && credential.shareName == "Test"
                && credential.rdmaDevice == nil && credential.clientGID == nil
                && credential.serverGID == nil && credential.readLaneSockets.isEmpty
                && credential.metadataSocket == nil && credential.writeLaneSockets.isEmpty,
            "a TCP credential has no device, GIDs or siblings")
        check(namesNoRegion(credential.region), "a TCP credential names a region")
    } catch {
        fail("a TCP credential: \(error.error)")
    }

    // An RDMA lane's credential names the region it shares with the Agent:
    // the name, terminated and zero padded, its length and the link's ID.
    var regioned = response(trust: trust, share: share, flags: 0)
    let regionName = Array("/rfs.test".utf8)
    let link = [UInt8](repeating: 0x4c, count: 16)
    setField(&regioned.regionName, regionName)
    regioned.regionBytes = UInt64(0x0000_000A_4000_4000).bigEndian
    setField(&regioned.linkID, link)
    served = serveNext(
        listener, answer(Int(TLConnectionBrokerRequestMagic), connection, regioned))
    do throws(RotorFSBrokerFailure) {
        let credential = try exchange(socket, pid, root).credential
        awaitServed(served)
        let fields = regionFields(credential.region)
        check(
            fields.name == regionName + [UInt8](repeating: 0, count: 32 - regionName.count)
                && fields.bytes == 0x0000_000A_4000_4000 && fields.link == link,
            "an RDMA credential's region, got \(fields)")
    } catch {
        fail("an RDMA credential with a region: \(error.error)")
    }

    // A region on a TCP credential, a name with no terminator, a region with
    // no link, and a name and link with no length are each refused.
    var regionOverTCP = response(
        trust: trust, share: share, flags: Int(TLConnectionBrokerFlagInitialTCP))
    setField(&regionOverTCP.regionName, regionName)
    regionOverTCP.regionBytes = regioned.regionBytes
    setField(&regionOverTCP.linkID, link)
    var unterminated = regioned
    setField(&unterminated.regionName, [UInt8](repeating: 0x61, count: 32))
    var unlinked = regioned
    setField(&unlinked.linkID, [UInt8](repeating: 0, count: 16))
    var unsized = regioned
    unsized.regionBytes = 0
    for invalid in [regionOverTCP, unterminated, unlinked, unsized] {
        served = serveNext(
            listener, answer(Int(TLConnectionBrokerRequestMagic), connection, invalid))
        refused(
            { () throws(RotorFSBrokerFailure) in try exchange(socket, pid, root) },
            code: EPROTO, "invalid shared region")
        awaitServed(served)
    }

    refused(
        { () throws(RotorFSBrokerFailure) in try exchange("/invalid", pid, root) },
        code: EINVAL, "invalid broker resource")
    refused(
        { () throws(RotorFSBrokerFailure) in try exchange(socket, pid, nil) },
        code: EINVAL, "invalid broker resource")
    // U+0000 at the end of the socket path refuses the request before it
    // connects: nothing waits on the listener.
    refused(
        { () throws(RotorFSBrokerFailure) in try exchange(socket + "\u{0}", pid, root) },
        code: EINVAL, "invalid broker resource")
    let flags = fcntl(listener, F_GETFL)
    check(fcntl(listener, F_SETFL, flags | O_NONBLOCK) == 0, "a nonblocking listener")
    check(accept(listener, nil, nil) < 0 && errno == EWOULDBLOCK, "no connection was made")
    check(fcntl(listener, F_SETFL, flags) == 0, "a blocking listener")

    var wrong = direct
    wrong.magic = 0
    served = serveNext(listener, answer(Int(TLConnectionBrokerRequestMagic), connection, wrong))
    refused(
        { () throws(RotorFSBrokerFailure) in try exchange(socket, pid, root) },
        code: EPROTO, "invalid credential response")
    awaitServed(served)
    var rejected = direct
    rejected.status = UInt32(EACCES).bigEndian
    served = serveNext(
        listener, answer(Int(TLConnectionBrokerRequestMagic), connection, rejected))
    refused(
        { () throws(RotorFSBrokerFailure) in try exchange(socket, pid, root) },
        code: EACCES, "credential request was rejected")
    awaitServed(served)
    // A broker that is another process is refused before any request.
    served = serveNext(listener) { _ in }
    refused(
        { () throws(RotorFSBrokerFailure) in try exchange(socket, pid + 1, root) },
        code: EPERM, "foreground credential broker identity mismatch")
    awaitServed(served)
}

@main
private enum RotorFSBrokerClientTests {
    static func main() {
        controlTests()
        var template = Array("\(NSTemporaryDirectory())rotorfs-group.XXXXXX".utf8CString)
        guard
            let root = template.withUnsafeMutableBufferPointer({
                mkdtemp($0.baseAddress!).map { String(cString: $0) }
            })
        else { fail("mkdtemp: errno \(errno)") }
        suiteDirectory.withLock { $0 = root }
        let (socket, listener) = makeContainer(root, "container")
        let container = "\(root)/container"
        pathTests(root, socket, container)
        compositionTests(root)
        exchangeTests(socket, listener, directoryURL(container))
        _ = close(listener)
        let removed = suiteDirectory.withLock { directory in
            defer { directory = nil }
            return Result { try FileManager.default.removeItem(atPath: root) }
        }
        if case .failure(let error) = removed { fail("remove \(root): \(error)") }
        print(
            "RotorFSBrokerClientTests passed: socket paths, broker roots, credentials and refusals")
    }
}
