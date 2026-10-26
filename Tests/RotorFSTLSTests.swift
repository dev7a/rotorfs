import Darwin
import Dispatch
import Foundation
import Network
import os
import Security
import Synchronization

// The Swift TLS layer (Security/RotorFSTLS*.swift) over real mutual TLS on
// loopback, with identities built in memory: no Keychain item is read or
// written. This executable has its own accept(2), getifaddrs(3) and
// if_nametoindex(3) (below), through which a test injects accept failures,
// holds a link classification or makes an interface vanish; and a loopback
// forwarder (`Forwarder`) stands between a client and a listener where a
// test needs the client's TCP to half-close or to carry bytes no TLS peer
// sends. Some cases are left out on purpose:
// - A failing nw_connection_* or SecItemCopyMatching call is not reachable
//   from Swift without replacing the framework, and the identity is the
//   caller's parameter, so no Keychain lookup happens inside the layer. A
//   failed connection setup is still covered by the refused handshakes.
// - The write copy's release is dispatch's: a DispatchData that Network
//   framework releases once it processed the send. What the caller relies on,
//   that a timed-out write still sends the bytes it was given after the
//   caller overwrote and freed them, is checked end to end.
// - Interface classification belongs to RotorFSLocalLinkClassifier, whose
//   fixtures are in TLProductCoreTests; scope parsing belongs to
//   TLPinnedTLSConnection.requiredInterface, in RotorFSPeerControlServerTests.
//   Here the layer's own use of both is checked.
// - The listener has no fingerprint allow-list: every caller authorizes the
//   peer's fingerprint after the handshake.

// MARK: - Interposers

/// The next image's `name`: the system's, for a function this executable
/// defines too. Every other image's calls reach the system's directly.
private func systemFunction<Function>(_ name: String, as type: Function.Type) -> Function {
    // RTLD_NEXT: the next image after this executable, the system library.
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -1), name) else {
        fatalError("the system \(name) is missing")
    }
    return unsafeBitCast(symbol, to: type)
}

/// accept(2) for every caller in this executable, so a listening socket on
/// `injectedPort` can be given injected failures and its calls timed. Other
/// sockets reach the system's accept.
private let injectedPort = Atomic<UInt16>(0)
private let injectedError = Atomic<Int32>(0)
private let repeatInjectedError = Atomic<Bool>(false)
private let acceptCallTimes = Mutex<[UInt64]>([])
/// Each timed call's outcome: the errno it failed with, or 0 for a
/// descriptor. It is recorded once the call returns.
private let acceptCallErrors = Mutex<[Int32]>([])

private typealias AcceptFunction = @convention(c) (
    Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?
) -> Int32

private let systemAccept = systemFunction("accept", as: AcceptFunction.self)

@_cdecl("accept")
func rotorFSTLSTestAccept(
    _ socket: Int32, _ address: UnsafeMutablePointer<sockaddr>?,
    _ length: UnsafeMutablePointer<socklen_t>?
) -> Int32 {
    let port = injectedPort.load(ordering: .sequentiallyConsistent)
    if port != 0, let local = RotorFSTLS.localAddress(of: socket),
       RotorFSTLS.port(of: local) == port {
        acceptCallTimes.withLock { $0.append(DispatchTime.now().uptimeNanoseconds) }
        let error = repeatInjectedError.load(ordering: .sequentiallyConsistent)
            ? injectedError.load(ordering: .sequentiallyConsistent)
            : injectedError.exchange(0, ordering: .sequentiallyConsistent)
        if error != 0 {
            acceptCallErrors.withLock { $0.append(error) }
            errno = error
            return -1
        }
        let accepted = systemAccept(socket, address, length)
        let code = accepted < 0 ? errno : 0
        acceptCallErrors.withLock { $0.append(code) }
        if accepted < 0 { errno = code }
        return accepted
    }
    return systemAccept(socket, address, length)
}

private func injectAccept(port: UInt16, error: Int32, repeating: Bool = false) {
    acceptCallTimes.withLock { $0.removeAll() }
    acceptCallErrors.withLock { $0.removeAll() }
    repeatInjectedError.store(repeating, ordering: .sequentiallyConsistent)
    injectedError.store(error, ordering: .sequentiallyConsistent)
    injectedPort.store(port, ordering: .sequentiallyConsistent)
}

private func stopInjecting() {
    injectedPort.store(0, ordering: .sequentiallyConsistent)
    injectedError.store(0, ordering: .sequentiallyConsistent)
    repeatInjectedError.store(false, ordering: .sequentiallyConsistent)
}

/// getifaddrs(3) for every caller in this executable, the link classifier
/// among them. Once armed with a release, the next call signals
/// `interfaceListingHeld` and waits for that release before it lists.
private let interfaceListingRelease = Mutex<DispatchSemaphore?>(nil)
private let interfaceListingHeld = DispatchSemaphore(value: 0)

private typealias GetInterfaceAddressesFunction = @convention(c) (
    UnsafeMutablePointer<UnsafeMutablePointer<ifaddrs>?>?
) -> Int32

private let systemGetInterfaceAddresses = systemFunction(
    "getifaddrs", as: GetInterfaceAddressesFunction.self)

@_cdecl("getifaddrs")
func rotorFSTLSTestGetInterfaceAddresses(
    _ list: UnsafeMutablePointer<UnsafeMutablePointer<ifaddrs>?>?
) -> Int32 {
    let release = interfaceListingRelease.withLock { armed -> DispatchSemaphore? in
        defer { armed = nil }
        return armed
    }
    if let release {
        interfaceListingHeld.signal()
        release.wait()
    }
    return systemGetInterfaceAddresses(list)
}

/// if_nametoindex(3) for every caller in this executable, a scope's checks
/// among them. Once armed, the named interface answers that many more
/// lookups, then is gone.
private let vanishingInterface = Mutex<(name: String, lookups: Int)?>(nil)

private typealias NameToIndexFunction = @convention(c) (UnsafePointer<CChar>?) -> UInt32

private let systemNameToIndex = systemFunction("if_nametoindex", as: NameToIndexFunction.self)

@_cdecl("if_nametoindex")
func rotorFSTLSTestNameToIndex(_ name: UnsafePointer<CChar>?) -> UInt32 {
    if let name {
        let requested = String(cString: name)
        let gone = vanishingInterface.withLock { armed -> Bool in
            guard let current = armed, current.name == requested else { return false }
            if current.lookups == 0 { return true }
            armed = (current.name, current.lookups - 1)
            return false
        }
        if gone { return 0 }
    }
    return systemNameToIndex(name)
}

// MARK: - Fixtures

private func check(
    _ condition: @autoclosure () -> Bool, _ message: String,
    file: StaticString = #fileID, line: UInt = #line
) {
    if !condition() {
        FileHandle.standardError.write(Data("\(file):\(line): \(message)\n".utf8))
        exit(1)
    }
}

private func expectFailure<T>(
    _ code: Int32, _ message: String, file: StaticString = #fileID, line: UInt = #line,
    _ body: () throws -> T
) -> RotorFSTLSError {
    do {
        _ = try body()
    } catch {
        guard let error = error as? RotorFSTLSError else {
            check(false, "\(message): failed with \(error)", file: file, line: line)
            fatalError()
        }
        check(error.code == code,
              "\(message): failed with \(error.code) (\(error)), not \(code)",
              file: file, line: line)
        return error
    }
    check(false, "\(message): succeeded", file: file, line: line)
    fatalError()
}

/// A process-local identity: a P-256 key that is never stored, and a
/// self-signed certificate for it issued at `now`. Immutable once made.
private struct TestIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let fingerprint: TLSPKIFingerprint
    let certificate: Data

    init(now: Date = Date()) {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ] as CFDictionary, &error) else {
            fatalError("could not create a test key")
        }
        guard let der = try? TLX509Certificate.makeSelfSigned(privateKey: key, now: now),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key),
              let fingerprint = try? TLSPKIFingerprint.certificateFingerprint(certificate)
        else { fatalError("could not create a test identity") }
        self.identity = identity
        self.fingerprint = fingerprint
        self.certificate = der
    }
}

private func pattern(_ count: Int, seed: Int = 0) -> [UInt8] {
    // The bytes repeat every 149 × 256: one period is computed, then copied.
    let period = (0..<min(count, 149 * 256)).map {
        UInt8(truncatingIfNeeded: ($0 + seed) &* 13 &+ ($0 + seed) / 149)
    }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(count)
    while bytes.count < count { bytes += period.prefix(count - bytes.count) }
    return bytes
}

/// Whether two byte arrays are equal, compared as memory: a debug build's
/// element-wise == takes seconds for tens of MiB.
private func same(_ bytes: [UInt8], _ expected: [UInt8]) -> Bool {
    bytes.count == expected.count && bytes.withUnsafeBytes { left in
        expected.withUnsafeBytes { right in
            left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
        }
    }
}

private func write(_ channel: RotorFSTLSChannel, _ bytes: [UInt8], timeout: Int32 = 10_000) -> Int32 {
    bytes.withUnsafeBytes {
        channel.write($0.baseAddress!, count: $0.count, timeoutMilliseconds: timeout)
    }
}

/// Reads exactly `count` bytes, or fewer when the channel ends or fails.
private func read(_ channel: RotorFSTLSChannel, _ count: Int, timeout: Int32 = 10_000) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    var done = 0
    while done < count {
        let got = bytes.withUnsafeMutableBytes {
            channel.read(
                into: $0.baseAddress! + done, count: min(64 * 1024, count - done),
                timeoutMilliseconds: timeout)
        }
        if got <= 0 { break }
        done += got
    }
    return Array(bytes[0..<done])
}

private func background(_ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        body()
        done.signal()
    }
    return done
}

private func waitFor(_ signal: DispatchSemaphore, _ message: String, seconds: Int = 10) {
    check(signal.wait(timeout: .now() + .seconds(seconds)) == .success, message)
}

/// Waits until a Finish on `channel` began: only a running Finish refuses a
/// write with EPIPE. A write before it began queues one byte behind the
/// reply `channel` holds.
private func waitUntilFinishing(
    _ channel: RotorFSTLSChannel, file: StaticString = #fileID, line: UInt = #line
) {
    var byte: UInt8 = 0
    var refused: Int32 = 0
    for _ in 0..<5000 where refused != EPIPE {
        refused = channel.write(&byte, count: 1, timeoutMilliseconds: 1)
        if refused != EPIPE { usleep(1000) }
    }
    check(refused == EPIPE, "Finish began", file: file, line: line)
}

private func milliseconds(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}

/// A plain TCP connection to a local port, with a 5 s receive timeout.
private func tcpClient(port: UInt16, family: Int32 = AF_INET) -> Int32 {
    let descriptor = socket(family, SOCK_STREAM, 0)
    check(descriptor >= 0, "socket failed")
    var one: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
               socklen_t(MemoryLayout<timeval>.size))
    let connected = connectLoopback(descriptor, port: port, family: family)
    check(connected == 0, "loopback connect to \(port) failed: \(errno)")
    return descriptor
}

private func connectLoopback(_ descriptor: Int32, port: UInt16, family: Int32) -> Int32 {
    if family == AF_INET6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
}

/// A TCP port nothing listens on: the kernel picks it, and its socket is
/// closed before it is returned. A refusal test dials it, so a regressed
/// check reaches no service on this Mac.
private func unusedPort() -> UInt16 {
    let descriptor = socket(AF_INET6, SOCK_STREAM, 0)
    check(descriptor >= 0, "socket failed")
    defer { close(descriptor) }
    var address = sockaddr_in6()
    address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    address.sin6_family = sa_family_t(AF_INET6)
    address.sin6_port = 0
    address.sin6_addr = in6addr_any
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
    }
    check(bound == 0, "bind to [::]:0 failed: \(errno)")
    var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let named = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(descriptor, $0, &length)
        }
    }
    check(named == 0, "getsockname failed: \(errno)")
    return UInt16(bigEndian: address.sin6_port)
}

/// Whether the peer of `descriptor` closed or reset it within `seconds`.
private func closedByPeer(_ descriptor: Int32, seconds: Int32 = 5) -> Bool {
    var polled = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    guard poll(&polled, 1, seconds * 1000) == 1 else { return false }
    var byte: UInt8 = 0
    return recv(descriptor, &byte, 1, 0) <= 0
}

/// Whether `descriptor` is still open with nothing to read.
private func stillOpen(_ descriptor: Int32) -> Bool {
    var polled = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    return poll(&polled, 1, 0) == 0
}

private struct Pair {
    let client: RotorFSTLSChannel
    let server: RotorFSTLSChannel

    func cancel() {
        client.cancel()
        server.cancel()
    }
}

/// A client channel to `listener`, pinned to the server's fingerprint, and
/// the server channel the listener admitted for it.
private func connectPair(
    _ listener: RotorFSTLSListener, server: TestIdentity, client: TestIdentity
) -> Pair {
    let clientChannel: RotorFSTLSChannel
    do {
        clientChannel = try RotorFSTLSChannel.connect(
            host: "127.0.0.1", port: listener.port, identity: client.identity,
            expectedPeer: server.fingerprint, timeoutMilliseconds: 5000)
    } catch {
        check(false, "client connect failed: \(error)")
        fatalError()
    }
    do {
        return Pair(client: clientChannel, server: try listener.accept(timeoutMilliseconds: 5000))
    } catch {
        check(false, "accept failed: \(error)")
        fatalError()
    }
}

private func makeListener(_ server: TestIdentity, address: String = "127.0.0.1") -> RotorFSTLSListener {
    do {
        return try RotorFSTLSListener(address: address, port: 0, identity: server.identity)
    } catch {
        check(false, "listener failed: \(error)")
        fatalError()
    }
}

/// The descriptors this process has open. Descriptors are allocated lowest
/// first, so while fewer than 4096 are open the first 4096 numbers hold
/// them all.
private func openDescriptorCount() -> Int {
    (0..<min(getdtablesize(), 4096)).reduce(0) { $0 + (fcntl($1, F_GETFD) == -1 ? 0 : 1) }
}

/// The open descriptor count once it stopped changing and is at most
/// `bound`, or after 3 s: Network framework closes its own sockets on its
/// queues after a Cancel.
private func settledDescriptorCount(atMost bound: Int = .max) -> Int {
    var count = openDescriptorCount()
    let waited = DispatchTime.now()
    while milliseconds(since: waited) < 3000 {
        usleep(50_000)
        let next = openDescriptorCount()
        if next == count && count <= bound { break }
        count = next
    }
    return count
}

/// A loopback TCP forwarder between a client and a listener: `near` is the
/// client's connection to the forwarder, `far` the forwarder's own
/// connection to the listener. Nothing crosses until `start`; from then on
/// each direction is copied until its source ends, which half-closes its
/// destination. A test may also write to or shut down either socket itself,
/// as the client's own TCP would.
private final class Forwarder: Sendable {
    let near: Int32
    let far: Int32
    private let copies = Mutex<[DispatchSemaphore]>([])

    private init(near: Int32, far: Int32) {
        self.near = near
        self.far = far
    }

    /// A forwarder to the listener on `port`. `dial` connects a client to
    /// the forwarder's own port, which it is given, on a thread of its own,
    /// since a TLS connect waits for its handshake; the semaphore signals
    /// once it returned.
    static func open(
        to port: UInt16, dial: @escaping @Sendable (UInt16) -> Void
    ) -> (Forwarder, DispatchSemaphore) {
        let front: (descriptor: Int32, port: UInt16)
        do {
            front = try RotorFSTLS.listeningSocket(address: "127.0.0.1", port: 0)
        } catch {
            check(false, "the forwarder could not listen: \(error)")
            fatalError()
        }
        defer { Darwin.close(front.descriptor) }
        let dialed = background { dial(front.port) }
        var polled = pollfd(fd: front.descriptor, events: Int16(POLLIN), revents: 0)
        check(poll(&polled, 1, 5000) == 1, "the client reached the forwarder")
        let near = Darwin.accept(front.descriptor, nil, nil)
        let far = socket(AF_INET, SOCK_STREAM, 0)
        check(near >= 0 && far >= 0, "the forwarder's sockets")
        for descriptor in [near, far] {
            // Blocking copies; a gone peer fails a send instead of raising
            // SIGPIPE.
            check(fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) & ~O_NONBLOCK) == 0,
                  "the forwarder's sockets block")
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one,
                       socklen_t(MemoryLayout<Int32>.size))
        }
        check(connectLoopback(far, port: port, family: AF_INET) == 0,
              "the forwarder reached the listener")
        return (Forwarder(near: near, far: far), dialed)
    }

    func start() {
        let started = [(near, far), (far, near)].map { source, destination in
            background {
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                copying: while true {
                    let count = buffer.withUnsafeMutableBytes {
                        recv(source, $0.baseAddress!, $0.count, 0)
                    }
                    if count <= 0 { break }
                    var sent = 0
                    while sent < count {
                        let wrote = buffer.withUnsafeBytes {
                            send(destination, $0.baseAddress! + sent, count - sent, 0)
                        }
                        if wrote <= 0 { break copying }
                        sent += wrote
                    }
                }
                shutdown(destination, SHUT_WR)
            }
        }
        copies.withLock { $0 += started }
    }

    /// Ends both copies, then closes both sockets.
    func stop() {
        shutdown(near, SHUT_RDWR)
        shutdown(far, SHUT_RDWR)
        for copy in copies.withLock({ $0 }) { waitFor(copy, "a forwarder copy ended") }
        Darwin.close(near)
        Darwin.close(far)
    }
}

/// A client channel to the local `port`, pinned to `server`'s fingerprint,
/// or nil when it failed.
private func dialClient(
    port: UInt16, server: TestIdentity, client: TestIdentity
) -> RotorFSTLSChannel? {
    try? RotorFSTLSChannel.connect(
        host: "127.0.0.1", port: port, identity: client.identity,
        expectedPeer: server.fingerprint, timeoutMilliseconds: 5000)
}

/// A pair like `connectPair`'s, with a started forwarder between them.
private func forwardedPair(
    _ listener: RotorFSTLSListener, server: TestIdentity, client: TestIdentity
) -> (Pair, Forwarder) {
    let clientChannel = OSAllocatedUnfairLock<RotorFSTLSChannel?>(initialState: nil)
    let (forwarder, dialed) = Forwarder.open(to: listener.port) { port in
        let channel = dialClient(port: port, server: server, client: client)
        clientChannel.withLock { $0 = channel }
    }
    forwarder.start()
    let serverChannel: RotorFSTLSChannel
    do {
        serverChannel = try listener.accept(timeoutMilliseconds: 5000)
    } catch {
        check(false, "accept through the forwarder failed: \(error)")
        fatalError()
    }
    waitFor(dialed, "the client connected through the forwarder")
    guard let channel = clientChannel.withLock({ $0 }) else {
        check(false, "the client failed through the forwarder")
        fatalError()
    }
    return (Pair(client: channel, server: serverChannel), forwarder)
}

// MARK: - Tests

@main
private enum RotorFSTLSTests {
    static let server = TestIdentity()
    static let client = TestIdentity()

    static func main() {
        testAcceptFailurePolicy()
        testSocketOptionPolicy()
        testListenerAddressFamilies()
        testScopedHostRefusals()
        testScopedLinkLocalConnect()
        testLinkClassEvidence()
        testClassificationOutsideListener()
        testMutualAuthenticationAndPins()
        testChannelTable()
        testBulkPayloads()
        testReplyAfterPeerHalfClose()
        testPeerClosedBehindBufferedBytes()
        testReceiveFailureOutranksEnd()
        testWriteCopyLifetime()
        testCancelInterruptsBlockedCalls()
        testFinishUnderPressure()
        testFinishFailures()
        testLateInput(bufferedBeforeFinish: false)
        testLateInput(bufferedBeforeFinish: true)
        testRelayDescriptors()
        testTupleRace()
        testEndpointRecheck()
        testAdmissionLimit()
        testCancelWaitsForListener()
        testQualityOfService()
        testInjectedAcceptFailures()
        testCancelDuringBackoff()
        testDescriptorExhaustion()
        print("RotorFSTLSTests passed")
    }

    /// Which accept(2) failures retry, back off, drain or retire.
    static func testAcceptFailurePolicy() {
        for code in [EINTR, ECONNABORTED] {
            check(RotorFSTLS.acceptFailure(code) == .retry, "accept errno \(code) retries")
        }
        for code in [EMFILE, ENFILE, ENOBUFS, ENOMEM] {
            check(RotorFSTLS.acceptFailure(code) == .backOff, "accept errno \(code) backs off")
        }
        check(RotorFSTLS.acceptFailure(EAGAIN) == .drained, "EAGAIN drains")
        check(RotorFSTLS.acceptFailure(EWOULDBLOCK) == .drained, "EWOULDBLOCK drains")
        for code in [EACCES, EBADF, EINVAL, ENOTSOCK, EOPNOTSUPP, EIO] {
            check(RotorFSTLS.acceptFailure(code) == .retire, "accept errno \(code) retires")
        }
        check(RotorFSTLS.acceptBackoffMilliseconds == 100, "the accept backoff is 100 ms")
        check(RotorFSTLS.maximumPendingAdmissions == 8, "eight admissions are pending at most")
        check(RotorFSTLS.handshakeTimeoutMilliseconds == 3000, "an admission has 3 s")
        check(RotorFSTLS.maximumCertificateBytes == 2048, "a peer leaf is 2048 bytes at most")
    }

    /// The physical socket keeps the kernel's buffer autotuning and the
    /// network keepalive bound; the loopback socket gets 1 MiB buffers; and
    /// every Network framework connection, a client's own among them, runs
    /// TLS over TCP without Nagle delay and with the same keepalive bound.
    static func testSocketOptionPolicy() {
        for expectedPeer in [nil, server.fingerprint] {
            let parameters: NWParameters
            do {
                parameters = try RotorFSTLS.parameters(
                    identity: client.identity, expectedPeer: expectedPeer)
            } catch {
                check(false, "parameters failed: \(error)")
                return
            }
            let stack = parameters.defaultProtocolStack
            guard let tcp = stack.transportProtocol as? NWProtocolTCP.Options else {
                check(false, "the connection's transport is TCP")
                return
            }
            check(stack.applicationProtocols.count == 1 &&
                    stack.applicationProtocols.first is NWProtocolTLS.Options,
                  "the connection runs TLS")
            check(tcp.noDelay && tcp.enableKeepalive && tcp.keepaliveIdle == 5 &&
                    tcp.keepaliveInterval == 2 && tcp.keepaliveCount == 3,
                  "the connection's TCP sends at once with keepalive 5/2/3 " +
                    "(pinned: \(expectedPeer != nil))")
        }

        typealias Option = RotorFSTLS.SocketOption
        let physical = RotorFSTLS.relaySocketOptions(physical: true)
        let local = RotorFSTLS.relaySocketOptions(physical: false)
        check(physical == [
            Option(level: SOL_SOCKET, name: SO_NOSIGPIPE, value: 1),
            Option(level: IPPROTO_TCP, name: TCP_NODELAY, value: 1),
            Option(level: SOL_SOCKET, name: SO_KEEPALIVE, value: 1),
            Option(level: IPPROTO_TCP, name: TCP_KEEPALIVE, value: 5),
            Option(level: IPPROTO_TCP, name: TCP_KEEPINTVL, value: 2),
            Option(level: IPPROTO_TCP, name: TCP_KEEPCNT, value: 3),
        ], "physical relay socket options")
        check(local == [
            Option(level: SOL_SOCKET, name: SO_NOSIGPIPE, value: 1),
            Option(level: IPPROTO_TCP, name: TCP_NODELAY, value: 1),
            Option(level: SOL_SOCKET, name: SO_SNDBUF, value: 1024 * 1024),
            Option(level: SOL_SOCKET, name: SO_RCVBUF, value: 1024 * 1024),
        ], "loopback relay socket options")
        check(!physical.contains { [TCP_RXT_CONNDROPTIME, PERSIST_TIMEOUT].contains($0.name) &&
                                   $0.level == IPPROTO_TCP },
              "the physical socket keeps TCP's own deadlines")

        func option(_ descriptor: Int32, _ level: Int32, _ name: Int32) -> Int32 {
            var value: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            check(getsockopt(descriptor, level, name, &value, &length) == 0, "getsockopt \(name)")
            return value
        }
        let wire = socket(AF_INET, SOCK_STREAM, 0)
        let loop = socket(AF_INET, SOCK_STREAM, 0)
        let send = option(wire, SOL_SOCKET, SO_SNDBUF)
        let receive = option(wire, SOL_SOCKET, SO_RCVBUF)
        check(RotorFSTLS.configureRelaySocket(wire, physical: true) == 0, "physical configure")
        check(RotorFSTLS.configureRelaySocket(loop, physical: false) == 0, "loopback configure")
        check(option(wire, SOL_SOCKET, SO_SNDBUF) == send &&
              option(wire, SOL_SOCKET, SO_RCVBUF) == receive,
              "the physical socket's buffers stay the kernel's")
        check(option(wire, SOL_SOCKET, SO_KEEPALIVE) != 0 &&
              option(wire, IPPROTO_TCP, TCP_KEEPALIVE) == 5 &&
              option(wire, IPPROTO_TCP, TCP_KEEPINTVL) == 2 &&
              option(wire, IPPROTO_TCP, TCP_KEEPCNT) == 3,
              "the physical socket reads back keepalive 5/2/3")
        check(option(loop, SOL_SOCKET, SO_SNDBUF) >= 1024 * 1024 &&
              option(loop, SOL_SOCKET, SO_RCVBUF) >= 1024 * 1024,
              "the loopback socket has 1 MiB buffers")
        for descriptor in [wire, loop] {
            check(fcntl(descriptor, F_GETFL) & O_NONBLOCK != 0, "relay sockets are nonblocking")
            check(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0, "relay sockets close on exec")
            check(option(descriptor, SOL_SOCKET, SO_NOSIGPIPE) != 0, "relay sockets raise no SIGPIPE")
            check(option(descriptor, IPPROTO_TCP, TCP_NODELAY) != 0, "relay sockets send at once")
            close(descriptor)
        }
    }

    /// The IPv4 wildcard listens dual-stack; an IPv4 or IPv6 address listens
    /// on its own family; an accepted IPv4-mapped address names IPv4.
    static func testListenerAddressFamilies() {
        for (address, ipv4, ipv6) in [("0.0.0.0", true, true), ("127.0.0.1", true, false),
                                      ("::1", false, true)] {
            let listening: (descriptor: Int32, port: UInt16)
            do {
                listening = try RotorFSTLS.listeningSocket(address: address, port: 0)
            } catch {
                check(false, "listening on \(address) failed: \(error)")
                return
            }
            check(listening.port != 0, "\(address) bound a port")
            for (family, expected) in [(AF_INET, ipv4), (AF_INET6, ipv6)] {
                let descriptor = socket(family, SOCK_STREAM, 0)
                let connected = connectLoopback(descriptor, port: listening.port, family: family)
                check((connected == 0) == expected,
                      "\(address) accepts family \(family): \(expected)")
                if connected == 0 {
                    var polled = pollfd(fd: listening.descriptor, events: Int16(POLLIN), revents: 0)
                    check(poll(&polled, 1, 5000) == 1, "\(address) has a pending connection")
                    let accepted = Darwin.accept(listening.descriptor, nil, nil)
                    check(accepted >= 0, "\(address) accepted")
                    let local = RotorFSTLS.localAddress(of: accepted)!
                    if address == "0.0.0.0" && family == AF_INET {
                        check(Int32(local.ss_family) == AF_INET6,
                              "the dual-stack wildcard reports IPv4 as IPv4-mapped IPv6")
                    }
                    let normalized = RotorFSTLS.normalizedAddress(local)
                    check(Int32(normalized.ss_family) == family,
                          "the accepted local address names family \(family)")
                    check(RotorFSTLS.port(of: normalized) == listening.port,
                          "the normalized address keeps the port")
                    close(accepted)
                }
                close(descriptor)
            }
            close(listening.descriptor)
        }
        _ = expectFailure(EADDRNOTAVAIL, "a host name is not a listening address") {
            try RotorFSTLS.listeningSocket(address: "localhost", port: 0)
        }
        let occupied = expectFailure(EADDRINUSE, "a bound port is refused") { () throws in
            let first = try RotorFSTLS.listeningSocket(address: "127.0.0.1", port: 0)
            defer { close(first.descriptor) }
            let listener = try RotorFSTLSListener(
                address: "127.0.0.1", port: first.port, identity: server.identity)
            listener.cancel()
        }
        check(occupied.message.hasPrefix("could not bind TLS listener: "),
              "a bind failure names its step")
    }

    /// A scoped host is checked before any TLS work: a malformed one is
    /// EINVAL, one naming no interface ENXIO, one whose interface vanishes
    /// while it is checked ENXIO too, and no text names the host.
    static func testScopedHostRefusals() {
        let port = unusedPort()
        // lo0 answers the scope's first lookup, then is gone.
        vanishingInterface.withLock { $0 = ("lo0", 1) }
        _ = expectFailure(ENXIO, "a scope whose interface vanished while it was checked") {
            try RotorFSTLSChannel.connect(
                host: "fe80::1%lo0", port: port, identity: client.identity,
                expectedPeer: nil, timeoutMilliseconds: 1000)
        }
        vanishingInterface.withLock { $0 = nil }

        for host in ["fe80::1%", "fe80::1%1", "fe80::1%LO0", "fe80::1%lo-0",
                     "fe80::1%lo0%lo0", "fe80::1%abcdefghijklmnop", "bad%lo0",
                     "127.0.0.1%lo0", "fe80::1%lo0 ", "%lo0"] {
            let failure = expectFailure(EINVAL, "scoped host \(host)") {
                try RotorFSTLSChannel.connect(
                    host: host, port: port, identity: client.identity,
                    expectedPeer: nil, timeoutMilliseconds: 1000)
            }
            check(!failure.message.contains(host), "the scope failure does not name the host")
        }
        check(if_nametoindex("rotorfsmissing0") == 0, "the missing interface is missing")
        _ = expectFailure(ENXIO, "a scope naming no interface") {
            try RotorFSTLSChannel.connect(
                host: "fe80::1%rotorfsmissing0", port: port, identity: client.identity,
                expectedPeer: nil, timeoutMilliseconds: 1000)
        }
        _ = expectFailure(EINVAL, "port 0") {
            try RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: 0, identity: client.identity,
                expectedPeer: nil, timeoutMilliseconds: 1000)
        }
        _ = expectFailure(EINVAL, "no time") {
            try RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: 1, identity: client.identity,
                expectedPeer: nil, timeoutMilliseconds: 0)
        }
    }

    /// A scoped link-local host connects over the interface its scope names:
    /// lo0's own fe80::1 reaches the dual-stack listener from a local
    /// endpoint on lo0, with the pin and both leaves verified, and the
    /// accepted channel names no link for loopback.
    static func testScopedLinkLocalConnect() {
        let listener = makeListener(server, address: "0.0.0.0")
        defer { listener.cancel() }
        let channel: RotorFSTLSChannel
        let accepted: RotorFSTLSChannel
        do {
            channel = try RotorFSTLSChannel.connect(
                host: "fe80::1%lo0", port: listener.port, identity: client.identity,
                expectedPeer: server.fingerprint, timeoutMilliseconds: 5000)
            accepted = try listener.accept(timeoutMilliseconds: 5000)
        } catch {
            check(false, "a scoped link-local connect failed: \(error)")
            fatalError()
        }
        check(channel.peerFingerprint == server.fingerprint &&
                accepted.peerFingerprint == client.fingerprint,
              "both leaves are verified over the scoped link")
        guard case .hostPort(.ipv6(let local), _)? =
                channel.connection.currentPath?.localEndpoint else {
            check(false, "the scoped connection has an IPv6 local endpoint")
            fatalError()
        }
        check(local.isLinkLocal && local.interface?.name == "lo0",
              "the scoped connection's local end is link-local on lo0: \(local)")
        check(accepted.linkClass == .unknown, "loopback names no link")
        check(accepted.arrivalInterface == "lo0",
              "the accepted channel arrived over its scope's interface: " +
                "\(accepted.arrivalInterface ?? "none")")
        check(channel.arrivalInterface == nil, "a client's channel arrived over nothing")
        check(write(channel, [1, 2, 3]) == 0 && read(accepted, 3) == [1, 2, 3],
              "bytes cross the scoped connection")
        channel.cancel()
        accepted.cancel()
    }

    /// An accepted channel's interface comes from its socket's own local
    /// address, and its link from that interface through the Swift link
    /// classifier: loopback names no link, and an interface with an active
    /// RDMA port, which lo0 stands in for here, is Thunderbolt by that
    /// evidence alone, through the channel table too, which also names the
    /// interface.
    static func testLinkClassEvidence() {
        var loopback = sockaddr_in()
        loopback.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        loopback.sin_family = sa_family_t(AF_INET)
        loopback.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { target in
            withUnsafeBytes(of: loopback) { target.copyMemory(from: $0) }
        }

        check(RotorFSTLS.interfaceName(ofLocalAddress: storage) == "lo0",
              "127.0.0.1 is held by lo0")
        TLRDMADeviceEnumeration.install { ["rdma_lo0"] }
        check(TLRDMADeviceEnumeration.activeThunderboltDevices() == ["rdma_lo0"],
              "lo0 stands in for an active RDMA port")
        check(RotorFSLocalLinkClassifier.classify(interfaceName: "lo0") == .thunderbolt,
              "an RDMA port's interface names Thunderbolt")
        let listener = makeListener(server)
        let pair = connectPair(listener, server: server, client: client)
        listener.cancel()
        check(pair.server.linkClass == .thunderbolt,
              "an accepted channel over an RDMA port's interface names Thunderbolt: " +
                "\(pair.server.linkClass)")
        check(pair.server.arrivalInterface == "lo0",
              "an accepted channel names the interface it arrived over")
        check(pair.client.linkClass == .unknown, "a client's channel names no link")
        if let linkClass = RotorFSTLSChannels.io.linkClass,
           let arrivalInterface = RotorFSTLSChannels.io.arrivalInterface,
           let release = RotorFSTLSChannels.io.release {
            let handle = RotorFSTLSChannels.retainedHandle(pair.server)
            check(linkClass(handle).map { String(cString: $0) } == "thunderbolt",
                  "the channel table names it thunderbolt")
            var name = [CChar](repeating: 1, count: Int(IF_NAMESIZE))
            check(arrivalInterface(handle, &name) == 0 && String(cString: name) == "lo0" &&
                    name[3] == 0,
                  "the channel table names its interface, NUL-terminated")
            release(handle)
        } else {
            check(false, "the channel table names links and interfaces")
        }
        pair.cancel()
        TLRDMADeviceEnumeration.install(nil)

        check(RotorFSLocalLinkClassifier.classify(interfaceName: "lo0") == .unknown,
              "loopback names no link")
        var documentation = loopback
        documentation.sin_addr.s_addr = in_addr_t(0xC000_0201).bigEndian
        withUnsafeMutableBytes(of: &storage) { target in
            withUnsafeBytes(of: documentation) { target.copyMemory(from: $0) }
        }
        check(RotorFSTLS.interfaceName(ofLocalAddress: storage) == nil,
              "an address no interface holds names no interface")
        check(RotorFSTLS.interfaceName(ofLocalAddress: sockaddr_storage()) == nil,
              "no address names no interface")
        var scoped = sockaddr_in6()
        scoped.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        scoped.sin6_family = sa_family_t(AF_INET6)
        scoped.sin6_scope_id = if_nametoindex("lo0")
        withUnsafeMutableBytes(of: &storage) { target in
            withUnsafeBytes(of: scoped) { target.copyMemory(from: $0) }
        }
        check(RotorFSTLS.interfaceName(ofLocalAddress: storage) == "lo0",
              "a scoped address names its scope's interface")
        scoped.sin6_scope_id = UInt32.max
        withUnsafeMutableBytes(of: &storage) { target in
            withUnsafeBytes(of: scoped) { target.copyMemory(from: $0) }
        }
        check(RotorFSTLS.interfaceName(ofLocalAddress: storage) == nil,
              "a scope no interface has names no interface")
    }

    /// Link classification, which lists the system's interfaces, runs in
    /// its admission after the handshake, outside the listener's queue and
    /// lock: while one admission's listing is held, Accept answers at once
    /// and another connection is admitted and taken.
    static func testClassificationOutsideListener() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let release = DispatchSemaphore(value: 0)
        interfaceListingRelease.withLock { $0 = release }
        guard let first = dialClient(port: listener.port, server: server, client: client) else {
            check(false, "the first client failed")
            return
        }
        waitFor(interfaceListingHeld, "the first admission is classifying its link")
        let answered = background {
            _ = expectFailure(ETIMEDOUT, "nothing is ready while a classification is held") {
                try listener.accept(timeoutMilliseconds: 100)
            }
        }
        waitFor(answered, "Accept answered while a classification was held", seconds: 2)
        let second = connectPair(listener, server: server, client: client)
        check(second.server.peerFingerprint == client.fingerprint,
              "another connection was admitted while a classification was held")
        release.signal()
        let firstServer: RotorFSTLSChannel
        do {
            firstServer = try listener.accept(timeoutMilliseconds: 5000)
        } catch {
            check(false, "the held admission ended: \(error)")
            return
        }
        check(write(first, [8]) == 0 && read(firstServer, 1) == [8],
              "the held admission's channel works once its classification ends")
        second.cancel()
        first.cancel()
        firstServer.cancel()
    }

    /// Mutual TLS: each side presents and verifies; a wrong pin refuses the
    /// server and an invalid client leaf refuses the client, and the
    /// listener keeps serving after each refusal.
    static func testMutualAuthenticationAndPins() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let pair = connectPair(listener, server: server, client: client)
        check(pair.server.peerFingerprint == client.fingerprint, "the server sees the client's pin")
        check(pair.client.peerFingerprint == server.fingerprint, "the client sees the server's pin")
        check(pair.server.peerCertificate == client.certificate, "the server copies the client leaf")
        check(pair.client.peerCertificate == server.certificate, "the client copies the server leaf")
        check(pair.server.peerFingerprint.rawValue.utf8.count == 64, "a pin is 64 hex digits")
        check(pair.server.linkClass == .unknown && pair.client.linkClass == .unknown,
              "loopback channels name no link")
        check(write(pair.client, [1, 2, 3]) == 0 && read(pair.server, 3) == [1, 2, 3],
              "client to server")
        check(write(pair.server, [4, 5]) == 0 && read(pair.client, 2) == [4, 5],
              "server to client")
        pair.cancel()

        let wrong = TestIdentity()
        _ = expectFailure(EACCES, "a client pinned to another fingerprint") {
            try RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: listener.port, identity: client.identity,
                expectedPeer: wrong.fingerprint, timeoutMilliseconds: 5000)
        }
        let refusedServer = expectFailure(EACCES, "the server side of a refused pin") {
            try listener.accept(timeoutMilliseconds: 5000)
        }
        check(!refusedServer.message.isEmpty, "a refused admission keeps its text")

        let expired = TestIdentity(now: Date(timeIntervalSinceNow: -11 * 365 * 86_400))
        do {
            let refused = try RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: listener.port, identity: expired.identity,
                expectedPeer: server.fingerprint, timeoutMilliseconds: 5000)
            // TLS 1.3 completes the client's side before the server has
            // verified it; the server's refusal then ends the channel.
            check(refused.waitReadable(timeoutMilliseconds: 5000) < 0,
                  "the server ended a client it refused")
            refused.cancel()
        } catch {
            check(error.code != 0, "a refused client fails")
        }
        _ = expectFailure(EACCES, "the server refuses an expired client leaf") {
            try listener.accept(timeoutMilliseconds: 5000)
        }

        let deferred: RotorFSTLSChannel
        do {
            deferred = try RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: listener.port, identity: client.identity,
                expectedPeer: nil, timeoutMilliseconds: 5000)
        } catch {
            check(false, "a deferred client failed: \(error)")
            return
        }
        check(deferred.peerFingerprint == server.fingerprint,
              "a deferred client exposes the server's pin")
        let admitted = try? listener.accept(timeoutMilliseconds: 5000)
        check(admitted?.peerFingerprint == client.fingerprint,
              "the listener still serves after refusals")
        deferred.cancel()
        admitted?.cancel()
        _ = expectFailure(ETIMEDOUT, "nothing else is pending") {
            try listener.accept(timeoutMilliseconds: 50)
        }
    }

    /// The channel table the hosts hand Rust (`RotorFSTLSChannels.io`),
    /// called through its C function pointers on retained handles: each
    /// entry's result, its refusals, the copies' sizes, the link names, and
    /// the balance of retain and release.
    static func testChannelTable() {
        let io = RotorFSTLSChannels.io
        guard let read = io.read, let write = io.write, let finish = io.finish,
              let waitReadable = io.waitReadable, let peerClosed = io.peerClosed,
              let cancel = io.cancel, let retain = io.retain, let release = io.release,
              let linkClass = io.linkClass, let peerFingerprint = io.peerFingerprint,
              let peerCertificate = io.peerCertificate,
              let arrivalInterface = io.arrivalInterface else {
            check(false, "every table entry is set")
            return
        }
        for (linkClass, name) in [
            (RotorFSLinkClass.ethernet, "ethernet"), (.wifi, "wifi"),
            (.thunderbolt, "thunderbolt"),
        ] {
            check(RotorFSTLSChannels.linkClassName(linkClass).map { String(cString: $0) } == name,
                  "\(linkClass) crosses as \(name)")
        }
        check(RotorFSTLSChannels.linkClassName(.unknown) == nil, "an unknown link crosses as NULL")

        let listener = makeListener(server)
        defer { listener.cancel() }
        weak var serverChannel: RotorFSTLSChannel?
        do {
            let current = connectPair(listener, server: server, client: client)
            serverChannel = current.server
            let serverHandle = RotorFSTLSChannels.retainedHandle(current.server)
            let clientHandle = RotorFSTLSChannels.retainedHandle(current.client)
            check(retain(serverHandle) == serverHandle, "a retain is the same handle")
            release(serverHandle)
            check(retain(nil) == nil, "a NULL channel retains as NULL")
            release(nil)

            var byte: UInt8 = 0
            check(read(serverHandle, &byte, 1, 0) == 0, "an idle read times out with 0")
            check(waitReadable(serverHandle, 0) == 0 && peerClosed(serverHandle) == 0,
                  "an idle channel is open and has nothing to read")
            check(read(serverHandle, nil, 1, 0) == -Int(EINVAL) &&
                    read(nil, &byte, 1, 0) == -Int(EINVAL) &&
                    read(serverHandle, &byte, 0, 0) == -Int(EINVAL),
                  "a read without bytes, a channel or a length is invalid")
            check(write(clientHandle, nil, 1, 1000) == EINVAL &&
                    write(nil, &byte, 1, 1000) == EINVAL &&
                    write(clientHandle, &byte, 0, 1000) == EINVAL,
                  "a write without bytes, a channel or a length is invalid")
            check(waitReadable(nil, 0) == -EINVAL && peerClosed(nil) == EINVAL &&
                    finish(nil, 1000) == EINVAL && linkClass(nil) == nil,
                  "the other entries refuse a NULL channel")
            cancel(nil)

            let payload = pattern(100_000)
            let sent = payload.withUnsafeBytes {
                write(clientHandle, $0.baseAddress, $0.count, 5000)
            }
            check(sent == 0, "a write through the table")
            check(waitReadable(serverHandle, 3000) == 1, "the bytes arrived")
            var received = [UInt8](repeating: 0, count: payload.count)
            var done = 0
            while done < payload.count {
                let count = received.withUnsafeMutableBytes {
                    read(serverHandle, $0.baseAddress! + done, payload.count - done, 3000)
                }
                check(count > 0, "a read through the table: \(count)")
                done += count
            }
            check(received == payload, "the table reads what it wrote, in order")

            check(linkClass(clientHandle) == nil, "a client channel names no link")
            check(linkClass(serverHandle) ==
                    RotorFSTLSChannels.linkClassName(current.server.linkClass),
                  "an accepted channel names its own link")
            var interface = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            check(arrivalInterface(serverHandle, &interface) == 0 &&
                    String(cString: interface) == current.server.arrivalInterface,
                  "an accepted channel names the interface it arrived over")
            check(arrivalInterface(clientHandle, &interface) == ENOENT,
                  "a client channel names no interface")
            check(arrivalInterface(serverHandle, nil) == EINVAL &&
                    arrivalInterface(nil, &interface) == EINVAL,
                  "an interface copy needs a buffer and a channel")

            var fingerprint = [CChar](repeating: 1, count: 65)
            check(peerFingerprint(serverHandle, &fingerprint) == 0 &&
                    String(cString: fingerprint) == client.fingerprint.rawValue,
                  "the server's peer is the client's 64 digits, NUL-terminated")
            check(peerFingerprint(serverHandle, nil) == EINVAL &&
                    peerFingerprint(nil, &fingerprint) == EINVAL,
                  "a fingerprint copy needs a buffer and a channel")

            var size = 0
            check(peerCertificate(clientHandle, nil, &size) == EMSGSIZE &&
                    size == server.certificate.count,
                  "a certificate copy without room reports the certificate's size")
            var certificate = [UInt8](repeating: 0, count: size)
            var short = size - 1
            check(peerCertificate(clientHandle, &certificate, &short) == EMSGSIZE && short == size,
                  "a certificate copy one byte short reports the size")
            check(peerCertificate(clientHandle, &certificate, &size) == 0 &&
                    size == server.certificate.count && Data(certificate) == server.certificate,
                  "the client's peer certificate is the server's leaf")
            check(peerCertificate(clientHandle, &certificate, nil) == EINVAL &&
                    peerCertificate(nil, &certificate, &size) == EINVAL,
                  "a certificate copy needs its size and a channel")

            check(finish(serverHandle, 3000) == 0, "the server finishes through the table")
            check(write(serverHandle, &byte, 1, 1000) == EPIPE, "a finished channel refuses writes")
            var closed: Int32 = 0
            for _ in 0..<300 where closed == 0 {
                closed = peerClosed(clientHandle)
                if closed == 0 { usleep(10_000) }
            }
            check(closed == ECONNRESET, "the client sees the server's end: \(closed)")
            check(read(clientHandle, &byte, 1, 0) == -Int(ECONNRESET), "a read after the end fails")
            cancel(clientHandle)
            check(write(clientHandle, &byte, 1, 1000) == ECANCELED,
                  "a cancelled channel refuses writes")
            cancel(serverHandle)

            release(clientHandle)
            release(serverHandle)
        }
        check(serverChannel == nil, "the table's releases balance its retains")
    }

    /// 8 MiB each way through an accepted channel that outlives its
    /// listener, ended by Finish from either side.
    static func testBulkPayloads() {
        for clientFinishes in [false, true] {
            let listener = makeListener(server)
            let pair = connectPair(listener, server: server, client: client)
            listener.cancel()
            let length = 8 * 1024 * 1024 + 17
            let payload = pattern(length)
            let upload = pattern(length, seed: 7)
            let uploaded = background {
                check(write(pair.client, upload) == 0, "the client wrote 8 MiB")
            }
            check(same(read(pair.server, length), upload), "the server read 8 MiB intact")
            waitFor(uploaded, "the upload ended")
            let received = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
            let consumed = background {
                received.withLock { $0 = read(pair.client, length) }
                if clientFinishes {
                    check(pair.client.finish(timeoutMilliseconds: 3000) == 0,
                          "the client ended with close_notify")
                }
            }
            check(write(pair.server, payload) == 0, "the server wrote 8 MiB")
            check(pair.server.finish(timeoutMilliseconds: 10_000) == 0, "the server finished")
            pair.server.cancel()
            waitFor(consumed, "the client read the reply")
            check(same(received.withLock { $0 }, payload), "the client read 8 MiB intact")
            check(pair.client.waitReadable(timeoutMilliseconds: 3000) == -ECONNRESET,
                  "the client sees the server's end")
            pair.client.cancel()
        }
    }

    /// The peer's TCP half-close ends the accepted channel's input, not its
    /// output: after reading 2 MiB and the end, it still writes and
    /// finishes a reply the peer reads whole.
    static func testReplyAfterPeerHalfClose() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let (pair, forwarder) = forwardedPair(listener, server: server, client: client)
        let length = 2 * 1024 * 1024 + 31
        let input = pattern(length, seed: 17)
        let peer = pair.client
        let sent = background { check(write(peer, input) == 0, "the peer wrote 2 MiB") }
        check(same(read(pair.server, length), input), "the channel read the peer's 2 MiB")
        waitFor(sent, "the peer's write returned")
        // Every byte the peer sent has crossed: its TCP now half-closes,
        // with no TLS final message before it.
        check(shutdown(forwarder.far, SHUT_WR) == 0, "the peer's half-close")
        check(pair.server.waitReadable(timeoutMilliseconds: 3000) == -ECONNRESET,
              "the channel saw the peer's end")
        let reply = pattern(64 * 1024 + 3, seed: 19)
        check(write(pair.server, reply) == 0, "the channel writes after the peer's end")
        check(pair.server.finish(timeoutMilliseconds: 3000) == 0, "and finishes")
        check(same(read(pair.client, reply.count), reply), "the peer read the reply whole")
        check(pair.client.waitReadable(timeoutMilliseconds: 3000) == -ECONNRESET,
              "and then its end")
        pair.cancel()
        forwarder.stop()
    }

    /// PeerClosed sees the peer's end behind bytes still waiting to be read,
    /// and consumes none of them.
    static func testPeerClosedBehindBufferedBytes() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let pair = connectPair(listener, server: server, client: client)
        check(write(pair.server, [0x5a]) == 0, "one byte")
        check(pair.client.waitReadable(timeoutMilliseconds: 3000) == 1, "the byte arrived")
        check(pair.client.peerClosed() == 0, "the peer has not closed")
        check(pair.server.finish(timeoutMilliseconds: 3000) == 0, "the server finished")
        pair.server.cancel()
        var closed: Int32 = 0
        for _ in 0..<300 where closed == 0 {
            closed = pair.client.peerClosed()
            if closed == 0 { usleep(10_000) }
        }
        check(closed == ECONNRESET, "PeerClosed saw the end behind the byte: \(closed)")
        check(pair.client.waitReadable(timeoutMilliseconds: 0) == 1, "the byte is still there")
        check(read(pair.client, 1, timeout: 0) == [0x5a], "the byte reads first")
        check(pair.client.waitReadable(timeoutMilliseconds: 0) == -closed, "then the end")
        check(pair.client.peerClosed() == closed, "the end stays")
        var byte: UInt8 = 0
        check(pair.client.read(into: &byte, count: 1, timeoutMilliseconds: 0) == -Int(closed),
              "a read after the end fails with it")
        check(pair.client.read(into: &byte, count: 0, timeoutMilliseconds: 0) == -Int(EINVAL),
              "an empty read is invalid")
        check(pair.client.waitReadable(timeoutMilliseconds: -1) == -EINVAL,
              "a negative wait is invalid")
        pair.client.cancel()

        // An aborted peer: buffered bytes still read first, then the error.
        let aborted = connectPair(listener, server: server, client: client)
        check(write(aborted.server, [1, 2]) == 0, "two bytes")
        check(aborted.client.waitReadable(timeoutMilliseconds: 3000) == 1, "they arrived")
        aborted.server.cancel()
        var failed: Int32 = 0
        for _ in 0..<300 where failed == 0 {
            failed = aborted.client.peerClosed()
            if failed == 0 { usleep(10_000) }
        }
        check(failed != 0, "an aborted peer is seen behind its bytes")
        check(read(aborted.client, 2, timeout: 0) == [1, 2], "the bytes read first")
        check(aborted.client.waitReadable(timeoutMilliseconds: 0) == -failed, "then the failure")
        aborted.client.cancel()
    }

    /// A receive failure outranks the end it arrives with: a record no key
    /// opens, sent from the peer's side of either channel, fails that
    /// channel's input with EPROTO, not the end's ECONNRESET, and the bytes
    /// received before it still read first.
    static func testReceiveFailureOutranksEnd() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        for accepted in [true, false] {
            let (pair, forwarder) = forwardedPair(listener, server: server, client: client)
            let (sender, receiver) = accepted
                ? (pair.client, pair.server) : (pair.server, pair.client)
            check(write(sender, [1, 2]) == 0 &&
                    receiver.waitReadable(timeoutMilliseconds: 3000) == 1,
                  "two bytes arrived")
            // An application-data record that fails authentication: Network
            // framework reports the TLS failure and the input's end in one
            // receive.
            var record: [UInt8] = [0x17, 0x03, 0x03, 0x00, 0x20] +
                [UInt8](repeating: 0xab, count: 32)
            check(send(accepted ? forwarder.far : forwarder.near, &record, record.count, 0) ==
                    record.count,
                  "the forged record was sent")
            var failed: Int32 = 0
            for _ in 0..<300 where failed == 0 {
                failed = receiver.peerClosed()
                if failed == 0 { usleep(10_000) }
            }
            check(failed == EPROTO,
                  "the failure, not the end, closes the input (accepted: \(accepted)): \(failed)")
            check(read(receiver, 2, timeout: 0) == [1, 2], "the bytes before it read first")
            check(receiver.waitReadable(timeoutMilliseconds: 0) == -EPROTO, "then the failure")
            var byte: UInt8 = 0
            check(receiver.read(into: &byte, count: 1, timeoutMilliseconds: 0) == -Int(EPROTO),
                  "and a read reports it")
            pair.cancel()
            forwarder.stop()
        }
    }

    /// Write copies its bytes before it returns: a write that timed out
    /// still sends what the caller passed, after the caller overwrote and
    /// freed that memory.
    static func testWriteCopyLifetime() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let pair = connectPair(listener, server: server, client: client)
        let length = 32 * 1024 * 1024
        let expected = pattern(length, seed: 3)
        // Memory only this test owns, so the overwrite reaches the very bytes
        // the write was given.
        let caller = UnsafeMutableRawBufferPointer.allocate(byteCount: length, alignment: 1)
        caller.copyBytes(from: expected)
        let result = pair.server.write(caller.baseAddress!, count: length, timeoutMilliseconds: 1)
        check(result == ETIMEDOUT, "a write the peer does not drain times out: \(result)")
        memset(caller.baseAddress!, 0xee, length)
        caller.deallocate()
        let later = write(pair.server, [0x77], timeout: 1)
        check(later == 0 || later == ETIMEDOUT, "a later write queues behind it: \(later)")
        let received = read(pair.client, length + 1, timeout: 10_000)
        check(received.count == length + 1, "every byte arrived: \(received.count)")
        check(same(Array(received[0..<length]), expected), "the timed-out write sent its copy")
        check(received[length] == 0x77, "the later write followed it")
        var byte: UInt8 = 0
        check(pair.server.write(&byte, count: 0, timeoutMilliseconds: 1000) == EINVAL,
              "an empty write is invalid")
        check(pair.server.write(&byte, count: 1, timeoutMilliseconds: 0) == EINVAL,
              "a write without time is invalid")
        pair.cancel()
        check(pair.server.write(&byte, count: 1, timeoutMilliseconds: 1000) == ECANCELED,
              "a cancelled channel refuses writes")
    }

    /// Cancel from another thread interrupts a blocked read, waitReadable
    /// or write, on an accepted channel and on a client's, long before the
    /// call's own timeout: a read or wait fails, and a write the peer does
    /// not drain returns its failure.
    static func testCancelInterruptsBlockedCalls() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        // More than every buffer between two channels holds.
        let held = [UInt8](repeating: 0x5a, count: 64 * 1024 * 1024)
        let calls: [(name: String, call: @Sendable (RotorFSTLSChannel) -> Int)] = [
            ("read", { channel in
                var byte: UInt8 = 0
                return channel.read(into: &byte, count: 1, timeoutMilliseconds: 10_000)
            }),
            ("waitReadable", { Int($0.waitReadable(timeoutMilliseconds: 10_000)) }),
            ("write", { Int(write($0, held, timeout: 30_000)) }),
        ]
        for accepted in [true, false] {
            for (name, call) in calls {
                let pair = connectPair(listener, server: server, client: client)
                let channel = accepted ? pair.server : pair.client
                let side = accepted ? "an accepted" : "a client"
                let result = OSAllocatedUnfairLock<Int>(initialState: 0)
                let returned = background {
                    let code = call(channel)
                    result.withLock { $0 = code }
                }
                check(returned.wait(timeout: .now() + .milliseconds(300)) == .timedOut,
                      "\(side) channel's \(name) blocks")
                let cancelled = background { channel.cancel() }
                waitFor(returned, "Cancel interrupted \(side) channel's \(name)", seconds: 2)
                waitFor(cancelled, "Cancel returned", seconds: 2)
                let code = result.withLock { $0 }
                check(name == "write" ? code > 0 : code < 0,
                      "\(side) channel's interrupted \(name) failed: \(code)")
                pair.cancel()
            }
        }
    }

    /// Finish waits for every reply byte to leave, under back-pressure, and
    /// returns only once the peer has them all.
    static func testFinishUnderPressure() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let pair = connectPair(listener, server: server, client: client)
        // More than every buffer between the channels holds, so the reply
        // cannot leave while the peer reads nothing.
        let length = 32 * 1024 * 1024 + 17
        let payload = pattern(length, seed: 11)
        let finished = background {
            check(write(pair.server, payload, timeout: 30_000) == 0, "the reply was written")
            check(pair.server.finish(timeoutMilliseconds: 30_000) == 0, "Finish drained it")
            pair.server.cancel()
        }
        check(finished.wait(timeout: .now() + .milliseconds(500)) == .timedOut,
              "Finish waits while the peer reads nothing")
        check(same(read(pair.client, length, timeout: 10_000), payload),
              "the reply arrived whole")
        waitFor(finished, "Finish returned once the peer had every byte")
        check(pair.client.waitReadable(timeoutMilliseconds: 3000) == -ECONNRESET,
              "the reply ended in order")
        pair.client.cancel()
    }

    /// Finish's failures: its timeout, a second Finish, writes after it, a
    /// concurrent Cancel, and a peer that resets while the reply is in
    /// flight or while Finish drains it.
    static func testFinishFailures() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        // More than every buffer between the channels holds, so a reply the
        // peer does not read keeps Finish waiting.
        let length = 32 * 1024 * 1024
        let payload = pattern(length, seed: 5)
        var byte: UInt8 = 1

        // Its own timeout, kept by a second Finish; writes are refused.
        var pair = connectPair(listener, server: server, client: client)
        check(write(pair.server, payload, timeout: 1) == ETIMEDOUT, "the reply is held")
        check(pair.server.finish(timeoutMilliseconds: 100) == ETIMEDOUT, "Finish timed out")
        check(pair.server.finish(timeoutMilliseconds: 1000) == ETIMEDOUT, "and stays timed out")
        check(pair.server.write(&byte, count: 1, timeoutMilliseconds: 1000) == EPIPE,
              "a finishing channel refuses writes")
        pair.cancel()

        // A concurrent Finish and Cancel.
        pair = connectPair(listener, server: server, client: client)
        check(write(pair.server, payload, timeout: 1) == ETIMEDOUT, "the reply is held")
        let firstResult = OSAllocatedUnfairLock<Int32>(initialState: -1)
        let finishing = pair.server
        let first = background {
            let code = finishing.finish(timeoutMilliseconds: 30_000)
            firstResult.withLock { $0 = code }
        }
        waitUntilFinishing(finishing)
        check(finishing.finish(timeoutMilliseconds: 1000) == EALREADY,
              "a second Finish while one runs")
        let cancelled = background { finishing.cancel() }
        waitFor(cancelled, "Cancel interrupted Finish promptly", seconds: 5)
        waitFor(first, "Finish returned to Cancel", seconds: 5)
        check(firstResult.withLock { $0 } == ECANCELED, "a concurrent Cancel wins")
        check(finishing.finish(timeoutMilliseconds: 1000) == ECANCELED, "and stays cancelled")
        pair.client.cancel()

        // A peer that resets while the reply is in flight. Once the peer
        // has the reply's first byte the write was sent, and it cannot
        // complete while the peer reads no more. The write fails, and so
        // does the Finish after it, long before either's timeout.
        pair = connectPair(listener, server: server, client: client)
        let flightResults = OSAllocatedUnfairLock<(write: Int32, finish: Int32)>(
            initialState: (-1, -1))
        let flightServer = pair.server
        let flight = background {
            let written = write(flightServer, payload, timeout: 30_000)
            let finished = flightServer.finish(timeoutMilliseconds: 30_000)
            flightResults.withLock { $0 = (written, finished) }
        }
        check(read(pair.client, 1) == [payload[0]], "the reply is in flight")
        pair.client.cancel()
        waitFor(flight, "the write and Finish ended when the peer went", seconds: 20)
        let (written, finished) = flightResults.withLock { $0 }
        check(written != 0 && written != ETIMEDOUT,
              "a reset peer fails the write in flight at once: \(written)")
        check(finished != 0 && finished != ETIMEDOUT,
              "and the Finish after it: \(finished)")
        flightServer.cancel()

        // A peer that resets while Finish drains the held reply.
        pair = connectPair(listener, server: server, client: client)
        check(write(pair.server, payload, timeout: 1) == ETIMEDOUT, "the reply is held")
        let drainResult = OSAllocatedUnfairLock<Int32>(initialState: -1)
        let drainServer = pair.server
        let draining = background {
            let code = drainServer.finish(timeoutMilliseconds: 30_000)
            drainResult.withLock { $0 = code }
        }
        waitUntilFinishing(drainServer)
        pair.client.cancel()
        waitFor(draining, "Finish ended when the peer went", seconds: 20)
        let code = drainResult.withLock { $0 }
        check(code != 0 && code != ETIMEDOUT, "a reset peer fails Finish at once: \(code)")
        drainServer.cancel()

        // A finished channel answers again with its result.
        pair = connectPair(listener, server: server, client: client)
        check(write(pair.server, [9]) == 0, "one byte")
        check(pair.server.finish(timeoutMilliseconds: 3000) == 0, "Finish succeeded")
        check(pair.server.finish(timeoutMilliseconds: 3000) == 0, "and answers again")
        check(pair.server.write(&byte, count: 1, timeoutMilliseconds: 1000) == EPIPE,
              "a finished channel refuses writes")
        check(read(pair.client, 1) == [9], "the byte arrived")
        check(pair.server.finish(timeoutMilliseconds: 0) == EINVAL, "Finish without time")
        pair.cancel()
    }

    /// Input that arrives while Finish drains the reply, or was buffered
    /// before it, is dropped without disturbing the reply.
    static func testLateInput(bufferedBeforeFinish: Bool) {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let pair = connectPair(listener, server: server, client: client)
        // More than every buffer between the channels holds, kernel
        // autotuning and Network framework's own buffering included, so
        // Finish cannot end before the client reads.
        let length = 32 * 1024 * 1024 + 17
        let payload = pattern(length, seed: 13)
        let extra = [UInt8](repeating: 0x73, count: 32 * 1024)
        if bufferedBeforeFinish {
            check(write(pair.client, extra) == 0, "input buffered before Finish")
            usleep(100_000)
        }
        let result = OSAllocatedUnfairLock<Int32>(initialState: -1)
        let replying = pair.server
        let queued = DispatchSemaphore(value: 0)
        let finished = background {
            // The unread client holds the reply: the write times out with
            // its bytes queued, and Finish sends its final message behind
            // them.
            check(write(replying, payload, timeout: 1) == ETIMEDOUT, "the reply is held")
            queued.signal()
            let code = replying.finish(timeoutMilliseconds: 30_000)
            result.withLock { $0 = code }
            replying.cancel()
        }
        waitFor(queued, "the reply was queued")
        // A byte written before Finish began queues behind the reply, past
        // the bytes the client checks.
        waitUntilFinishing(replying)
        check(finished.wait(timeout: .now()) == .timedOut, "Finish still drains the reply")
        for _ in 0..<4 {
            check(write(pair.client, extra) == 0, "late input while Finish drains the reply")
        }
        check(same(read(pair.client, length, timeout: 10_000), payload),
              "the reply arrived whole after late input (buffered: \(bufferedBeforeFinish))")
        waitFor(finished, "Finish returned", seconds: 20)
        let code = result.withLock { $0 }
        check(code == 0, "Finish succeeded despite late input (buffered: \(bufferedBeforeFinish)): \(code)")
        pair.client.cancel()
    }

    /// Each accepted channel's relay closes both of its sockets: twenty
    /// channels, half of them finished, all cancelled, leave as many
    /// descriptors open as there were before them.
    static func testRelayDescriptors() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        // A first pair leaves open whatever the frameworks keep.
        connectPair(listener, server: server, client: client).cancel()
        let before = settledDescriptorCount()
        for index in 0..<20 {
            let pair = connectPair(listener, server: server, client: client)
            let byte = UInt8(index)
            check(write(pair.client, [byte]) == 0 && read(pair.server, 1) == [byte],
                  "channel \(index) carries a byte")
            if index.isMultiple(of: 2) {
                check(write(pair.server, [byte]) == 0 &&
                        pair.server.finish(timeoutMilliseconds: 3000) == 0 &&
                        read(pair.client, 1) == [byte],
                      "channel \(index) replies and finishes")
            }
            pair.cancel()
        }
        // A leak of the relay's two sockets would be 40 descriptors.
        let after = settledDescriptorCount(atMost: before + 4)
        check(after <= before + 4,
              "twenty accepted channels closed their descriptors: \(before) before, \(after) after")
    }

    /// The private listener admits only its relay's own loopback tuple: a
    /// racer that reaches it first is closed, and the relay's connection
    /// still carries the handshake.
    static func testTupleRace() {
        let listening: (descriptor: Int32, port: UInt16)
        do {
            listening = try RotorFSTLS.listeningSocket(address: "127.0.0.1", port: 0)
        } catch {
            check(false, "listening failed: \(error)")
            return
        }
        defer { close(listening.descriptor) }
        let clientChannel = OSAllocatedUnfairLock<RotorFSTLSChannel?>(initialState: nil)
        let connected = background {
            let channel = try? RotorFSTLSChannel.connect(
                host: "127.0.0.1", port: listening.port, identity: client.identity,
                expectedPeer: server.fingerprint, timeoutMilliseconds: 5000)
            clientChannel.withLock { $0 = channel }
        }
        var polled = pollfd(fd: listening.descriptor, events: Int16(POLLIN), revents: 0)
        check(poll(&polled, 1, 5000) == 1, "the client reached the physical listener")
        let physical = Darwin.accept(listening.descriptor, nil, nil)
        check(physical >= 0, "the physical accept")
        let relay = RotorFSTLSRelay(socket: physical)
        let deadline = DispatchTime.now() + .seconds(3)
        let channel: RotorFSTLSChannel
        do {
            let parameters = try RotorFSTLS.parameters(
                identity: server.identity, expectedPeer: nil)
            let privateListener = try relay.listenPrivately(
                parameters: parameters, deadline: deadline)
            guard let privatePort = privateListener.port?.rawValue else {
                check(false, "the private listener has no port")
                return
            }
            let racer = tcpClient(port: privatePort)
            check(closedByPeer(racer), "the racer from another tuple was closed")
            close(racer)
            let connection = try relay.connectPrivately(
                through: privateListener, deadline: deadline)
            check(!relay.matchesLocalEndpoint(.hostPort(host: "127.0.0.1", port: 1)),
                  "another port is not the private endpoint")
            check(!relay.matchesLocalEndpoint(.hostPort(
                host: "::1", port: NWEndpoint.Port(rawValue: privatePort)!)),
                  "another address is not the private endpoint")
            check(!relay.matchesLocalEndpoint(nil), "no endpoint is not the private endpoint")
            check(relay.matchesLocalEndpoint(.hostPort(
                host: "127.0.0.1", port: NWEndpoint.Port(rawValue: privatePort)!)),
                  "the private endpoint matches")
            channel = try RotorFSTLSChannel.start(
                connection: connection, relay: relay, deadline: deadline)
        } catch {
            check(false, "the relay's admission failed: \(error)")
            return
        }
        waitFor(connected, "the client connected")
        guard let peer = clientChannel.withLock({ $0 }) else {
            check(false, "the client failed")
            return
        }
        check(channel.peerFingerprint == client.fingerprint, "the relayed peer is the client")
        check(write(channel, [7]) == 0 && channel.finish(timeoutMilliseconds: 3000) == 0,
              "the relayed channel replies and finishes")
        channel.cancel()
        check(read(peer, 1) == [7], "the reply crossed the relay")
        check(peer.waitReadable(timeoutMilliseconds: 3000) == -ECONNRESET, "in order")
        peer.cancel()

        // The physical socket was closed when Cancel returned, and a later
        // Cancel leaves alone a socket that took its number.
        check(fcntl(physical, F_GETFD) == -1 && errno == EBADF,
              "the relay closed the physical socket")
        var replacement: [Int32] = [-1, -1]
        check(socketpair(AF_UNIX, SOCK_STREAM, 0, &replacement) == 0, "a replacement pair")
        for descriptor in replacement {
            var one: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one,
                       socklen_t(MemoryLayout<Int32>.size))
        }
        // The lowest free numbers are taken first, so either end may hold
        // the old number already.
        var partner = replacement[1]
        if replacement[1] == physical {
            partner = replacement[0]
        } else if replacement[0] != physical {
            check(dup2(replacement[0], physical) == physical,
                  "the replacement took the old number")
            close(replacement[0])
        }
        channel.cancel()
        relay.cancel()
        relay.join()
        var byte: UInt8 = 0x78
        check(send(physical, &byte, 1, 0) == 1 && recv(partner, &byte, 1, 0) == 1 &&
                byte == 0x78,
              "the replacement still sends after a later Cancel")
        byte = 0x79
        check(send(partner, &byte, 1, 0) == 1 && recv(physical, &byte, 1, 0) == 1 &&
                byte == 0x79,
              "and still receives")
        close(physical)
        close(partner)
    }

    /// An accepted channel must be its own relay's private connection: a
    /// connection that became ready on another relay's private listener is
    /// refused where the channel starts, with EACCES.
    static func testEndpointRecheck() {
        let listening: (descriptor: Int32, port: UInt16)
        let parameters: NWParameters
        do {
            listening = try RotorFSTLS.listeningSocket(address: "127.0.0.1", port: 0)
            parameters = try RotorFSTLS.parameters(identity: server.identity, expectedPeer: nil)
        } catch {
            check(false, "setup failed: \(error)")
            return
        }
        defer { close(listening.descriptor) }
        func acceptRelay() -> RotorFSTLSRelay {
            var polled = pollfd(fd: listening.descriptor, events: Int16(POLLIN), revents: 0)
            check(poll(&polled, 1, 5000) == 1, "a client reached the physical listener")
            let physical = Darwin.accept(listening.descriptor, nil, nil)
            check(physical >= 0, "the physical accept")
            return RotorFSTLSRelay(socket: physical)
        }
        // A's client dials the physical listener itself; B's waits behind a
        // forwarder that holds its handshake.
        let clientA = OSAllocatedUnfairLock<RotorFSTLSChannel?>(initialState: nil)
        let dialedA = background {
            let channel = dialClient(port: listening.port, server: server, client: client)
            clientA.withLock { $0 = channel }
        }
        let relayA = acceptRelay()
        let clientB = OSAllocatedUnfairLock<RotorFSTLSChannel?>(initialState: nil)
        let (forwarder, dialedB) = Forwarder.open(to: listening.port) { port in
            let channel = dialClient(port: port, server: server, client: client)
            clientB.withLock { $0 = channel }
        }
        let relayB = acceptRelay()
        let deadline = DispatchTime.now() + .seconds(10)
        let connectionB: NWConnection
        do {
            // Both private listeners are open at once, so their ports differ.
            let listenerA = try relayA.listenPrivately(parameters: parameters, deadline: deadline)
            let listenerB = try relayB.listenPrivately(parameters: parameters, deadline: deadline)
            _ = try relayA.connectPrivately(through: listenerA, deadline: deadline)
            connectionB = try relayB.connectPrivately(through: listenerB, deadline: deadline)
        } catch {
            check(false, "the relays' private connections failed: \(error)")
            return
        }
        relayB.startConnection(queue: RotorFSTLS.userInitiatedQueue("test.endpoint"))
        let refusal = OSAllocatedUnfairLock<RotorFSTLSError?>(initialState: nil)
        let started = background {
            do throws(RotorFSTLSError) {
                let channel = try RotorFSTLSChannel.start(
                    connection: connectionB, relay: relayA, deadline: deadline)
                channel.cancel()
            } catch {
                refusal.withLock { $0 = error }
            }
        }
        // Start installs its handler on B's connection before it starts A's,
        // so A's handshake ends only after it; B's then completes.
        waitFor(dialedA, "A's client returned once the start began")
        check(clientA.withLock { $0 } != nil, "A's client connected")
        forwarder.start()
        waitFor(started, "the start ended")
        let error = refusal.withLock { $0 }
        check(error == RotorFSTLSError(EACCES, "invalid private TLS endpoint"),
              "another relay's private connection was refused: \(String(describing: error))")
        waitFor(dialedB, "B's client returned")
        clientA.withLock { $0 }?.cancel()
        clientB.withLock { $0 }?.cancel()
        for relay in [relayA, relayB] {
            relay.cancel()
            relay.join()
        }
        forwarder.stop()
    }

    /// Eight stalled handshakes fill the admissions, the ninth physical
    /// connection is closed as it is accepted, and Cancel wakes all eight
    /// at once rather than waiting out their deadlines.
    static func testAdmissionLimit() {
        let listener = makeListener(server)
        var peers: [Int32] = []
        let started = DispatchTime.now()
        for _ in 0..<RotorFSTLS.maximumPendingAdmissions {
            peers.append(tcpClient(port: listener.port))
        }
        let ninth = tcpClient(port: listener.port)
        check(closedByPeer(ninth, seconds: 2), "the ninth connection was refused")
        for peer in peers { check(stillOpen(peer), "the eight stay admitted") }
        // Each admission's deadline is 3 s from its accept, after `started`:
        // a Cancel that returns sooner woke them.
        listener.cancel()
        check(milliseconds(since: started) < 2900,
              "Cancel woke the stalled admissions before their deadlines")
        for peer in peers {
            check(closedByPeer(peer, seconds: 1), "a cancelled admission closed its peer")
            close(peer)
        }
        close(ninth)
        _ = expectFailure(ECANCELED, "a cancelled listener accepts nothing") {
            try listener.accept(timeoutMilliseconds: 100)
        }

        // An admission that never sends a ClientHello ends at its deadline.
        let deadlined = makeListener(server)
        let stalled = tcpClient(port: deadlined.port)
        let waited = DispatchTime.now()
        let failure = expectFailure(ETIMEDOUT, "a stalled handshake") {
            try deadlined.accept(timeoutMilliseconds: 6000)
        }
        check(failure.message == "TLS handshake timed out", "the deadline names itself")
        check(milliseconds(since: waited) < 4500, "within the admission's 3 s")
        check(closedByPeer(stalled, seconds: 1), "and its peer is closed")
        close(stalled)
        deadlined.cancel()
    }

    /// Cancel returns only once the sources stopped, which closes the
    /// accept socket, and the admissions ended, even while the listener's
    /// queue is busy with other work.
    static func testCancelWaitsForListener() {
        let listener = makeListener(server)
        let port = listener.port
        // The stalled peer's accept runs through this executable's
        // accept(2), so Cancel meets its admission in progress.
        injectAccept(port: port, error: 0)
        let stalled = tcpClient(port: port)
        let waited = DispatchTime.now()
        while acceptCallTimes.withLock({ $0.isEmpty }) && milliseconds(since: waited) < 5000 {
            usleep(10_000)
        }
        stopInjecting()
        check(!acceptCallTimes.withLock { $0.isEmpty }, "the stalled peer was accepted")
        let busy = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        listener.queue.async {
            busy.signal()
            release.wait()
        }
        waitFor(busy, "the listener's queue is busy")
        let cancelled = background { listener.cancel() }
        check(cancelled.wait(timeout: .now() + .milliseconds(300)) == .timedOut,
              "Cancel waits for the listener's queue")
        release.signal()
        waitFor(cancelled, "Cancel returned once the queue was free")
        let late = socket(AF_INET, SOCK_STREAM, 0)
        let connected = connectLoopback(late, port: port, family: AF_INET)
        let refusal = errno
        check(connected == -1 && refusal == ECONNREFUSED,
              "the accept socket was closed when Cancel returned: \(connected) \(refusal)")
        close(late)
        check(closedByPeer(stalled, seconds: 1), "the stalled admission's peer was closed")
        close(stalled)
    }

    /// The accept, connection, verification and private listener queues and
    /// the relay's pump thread run at the class of the threads that wait on
    /// them.
    static func testQualityOfService() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        check(listener.queue.qos == .userInitiated, "the accept queue")
        let pair = connectPair(listener, server: server, client: client)
        check(pair.server.queue.qos == .userInitiated, "the accepted connection's queue")
        check(pair.client.queue.qos == .userInitiated, "the client connection's queue")
        check(pair.server.relay?.listenerQueue.qos == .userInitiated, "the private listener queue")
        let classes = pumpThreadClasses()
        check(!classes.isEmpty, "the relay's pump thread is named")
        check(classes.allSatisfy { $0 == QOS_CLASS_USER_INITIATED },
              "the pump runs user-initiated: \(classes.map(\.rawValue))")
        pair.cancel()
    }

    /// The QoS class of every running relay pump thread.
    private static func pumpThreadClasses() -> [qos_class_t] {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS,
              let threads else { return [] }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
            vm_deallocate(
                mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
                vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var classes: [qos_class_t] = []
        for index in 0..<Int(count) {
            guard let thread = pthread_from_mach_thread_np(threads[index]) else { continue }
            var name = [CChar](repeating: 0, count: 64)
            guard pthread_getname_np(thread, &name, name.count) == 0,
                  String(cString: name) == RotorFSTLSRelay.pumpThreadName else { continue }
            var qos = QOS_CLASS_UNSPECIFIED
            var priority: Int32 = 0
            if pthread_get_qos_class_np(thread, &qos, &priority) == 0 { classes.append(qos) }
        }
        return classes
    }

    /// Each transient accept failure leaves the listener serving, pressure
    /// failures after the backoff; any other failure retires it with EIO and
    /// its text, and channels it handed out go on.
    static func testInjectedAcceptFailures() {
        let listener = makeListener(server)
        var pairs: [Pair] = []
        for error in [0, EINTR, ECONNABORTED, EMFILE, ENFILE, ENOBUFS, ENOMEM] {
            injectAccept(port: listener.port, error: error)
            pairs.append(connectPair(listener, server: server, client: client))
            stopInjecting()
            let times = acceptCallTimes.withLock { $0 }
            if error != 0 {
                check(times.count >= 2, "accept ran again after errno \(error)")
            }
            if RotorFSTLS.acceptFailure(error) == .backOff {
                check(times[1] - times[0] >= 99 * NSEC_PER_MSEC,
                      "errno \(error) paused accepting: \((times[1] - times[0]) / NSEC_PER_MSEC) ms")
            } else if error != 0 {
                check(times[1] - times[0] < 90 * NSEC_PER_MSEC, "errno \(error) retried at once")
            }
            let sent = UInt8(pairs.count)
            check(write(pairs[0].server, [sent]) == 0 && read(pairs[0].client, 1) == [sent],
                  "the first channel stays usable")
            check(write(pairs.last!.client, [sent]) == 0 && read(pairs.last!.server, 1) == [sent],
                  "the new channel works")
        }

        injectAccept(port: listener.port, error: EACCES)
        let peer = tcpClient(port: listener.port)
        let retired = expectFailure(EIO, "a broken accept socket retires the listener") {
            try listener.accept(timeoutMilliseconds: 3000)
        }
        check(retired.message.contains(String(cString: strerror(EACCES))),
              "the retirement keeps the accept failure's text: \(retired.message)")
        _ = expectFailure(EIO, "a retired listener stays retired") {
            try listener.accept(timeoutMilliseconds: 10)
        }
        check(acceptCallTimes.withLock { $0.count } == 1, "a retired listener accepts no more")
        stopInjecting()
        close(peer)
        for (index, pair) in pairs.enumerated() {
            let sent = UInt8(index + 9)
            check(write(pair.server, [sent]) == 0 && read(pair.client, 1) == [sent],
                  "a handed-out channel outlives its listener's retirement")
            pair.cancel()
        }
        listener.cancel()
    }

    /// Cancel retires a listener whose accept source is suspended for a
    /// backoff, without help from the retry timer.
    static func testCancelDuringBackoff() {
        let listener = makeListener(server)
        injectAccept(port: listener.port, error: EMFILE, repeating: true)
        let peer = tcpClient(port: listener.port)
        let waited = DispatchTime.now()
        while acceptCallTimes.withLock({ $0.count }) < 3 && milliseconds(since: waited) < 5000 {
            usleep(10_000)
        }
        let times = acceptCallTimes.withLock { $0 }
        check(times.count >= 3, "accepting kept backing off")
        for index in 1..<times.count {
            check(times[index] - times[index - 1] >= 99 * NSEC_PER_MSEC,
                  "each retry waited for the backoff")
        }
        let cancelling = DispatchTime.now()
        let cancelled = background { listener.cancel() }
        waitFor(cancelled, "Cancel retired a backing-off listener", seconds: 5)
        check(milliseconds(since: cancelling) < 2000, "promptly")
        let calls = acceptCallTimes.withLock { $0.count }
        usleep(250_000)
        check(acceptCallTimes.withLock { $0.count } == calls, "no accept runs after Cancel")
        stopInjecting()
        close(peer)
    }

    /// Real descriptor exhaustion: accept fails with EMFILE, and the
    /// listener backs off between attempts rather than spinning or retiring,
    /// then serves again once descriptors are free. Darwin drops the pending
    /// connection an EMFILE accept could not take, so each of the three
    /// queued peers meets one attempt. Only the standard descriptors lie
    /// below the lowered limit, so no descriptor an earlier test's
    /// connection releases meanwhile can let an accept succeed and admit a
    /// peer, and every attempt's outcome is checked.
    static func testDescriptorExhaustion() {
        let listener = makeListener(server)
        defer { listener.cancel() }
        let peers = (0..<3).map { _ in socket(AF_INET, SOCK_STREAM, 0) }
        check(peers.allSatisfy { $0 >= 0 }, "the peers' sockets")
        var limits = rlimit()
        check(getrlimit(RLIMIT_NOFILE, &limits) == 0, "getrlimit")
        injectAccept(port: listener.port, error: 0)
        var exhausted = limits
        exhausted.rlim_cur = rlim_t(STDERR_FILENO + 1)
        check(setrlimit(RLIMIT_NOFILE, &exhausted) == 0, "setrlimit")
        let refused = dup(0)
        let refusal = errno
        var connected: [Int32] = []
        for peer in peers {
            connected.append(connectLoopback(peer, port: listener.port, family: AF_INET))
        }
        let waited = DispatchTime.now()
        while acceptCallErrors.withLock({ $0.count }) < peers.count &&
            milliseconds(since: waited) < 5000 {
            usleep(10_000)
        }
        let errors = acceptCallErrors.withLock { $0 }
        let times = acceptCallTimes.withLock { $0 }
        check(setrlimit(RLIMIT_NOFILE, &limits) == 0, "the limit is restored")
        stopInjecting()
        check(refused < 0 && refusal == EMFILE, "no descriptor was free")
        check(connected.allSatisfy { $0 == 0 }, "the peers connected")
        check(
            errors.count >= peers.count && errors.allSatisfy { $0 == EMFILE },
            "accept met EMFILE for each peer: \(errors)")
        for index in 1..<peers.count {
            check(times[index] - times[index - 1] >= 99 * NSEC_PER_MSEC,
                  "EMFILE paused accepting for the backoff")
        }
        // No attempt admitted a peer, whose handshake deadline would be the
        // only other thing to close it, so the wait is for loopback delivery.
        for peer in peers {
            check(closedByPeer(peer), "a peer EMFILE dropped is closed")
            close(peer)
        }
        _ = expectFailure(ETIMEDOUT, "no admission came of a dropped peer") {
            try listener.accept(timeoutMilliseconds: 100)
        }
        let pair = connectPair(listener, server: server, client: client)
        check(write(pair.client, [3]) == 0 && read(pair.server, 1) == [3],
              "the listener serves after EMFILE")
        pair.cancel()
    }
}
