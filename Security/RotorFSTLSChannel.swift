import Darwin
import Dispatch
import Foundation
import Network
import os
import Security
import Synchronization

/// One authenticated TLS 1.3 channel: a listener's accepted channel over its
/// relay (`RotorFSTLSRelay`), or a client's own connection. Its calls are the
/// channel table's (`RotorFSChannelIO`, Core/RotorFSCore.h): any
/// may run on any thread, and `cancel` from any thread interrupts every other
/// call. The liveness checks, `waitReadable(0)` and `peerClosed`, take the
/// state lock once or twice, allocate nothing and never block while a
/// receive is outstanding.
final class RotorFSTLSChannel: Sendable {
    /// The peer's SPKI fingerprint, from the leaf the handshake verified.
    let peerFingerprint: TLSPKIFingerprint
    /// The peer's leaf certificate, DER, at most
    /// `RotorFSTLS.maximumCertificateBytes`.
    let peerCertificate: Data
    /// The local interface an accepted channel arrived over, named once
    /// after the handshake from its physical socket's local address; nil for
    /// a client's channel and where no interface holds that address. The
    /// share server answers a route-list query with the RDMA port this
    /// interface names (RotorFSCopyRDMARouteList, CoreRust/src/inventory.rs).
    let arrivalInterface: String?
    /// The local link an accepted channel arrived over, classified from
    /// `arrivalInterface`; unknown for a client's channel and without
    /// evidence.
    let linkClass: RotorFSLinkClass
    /// The queue the connection delivers every completion on.
    let queue: DispatchQueue
    let connection: NWConnection
    let relay: RotorFSTLSRelay?

    private struct State {
        /// Received bytes not yet read, in order.
        var received = DispatchData.empty
        var receivedBytes = 0
        var receivePending = false
        var receiveComplete = false
        var receiveError: Int32 = 0
        var cancelled = false
        var finishing = false
        var finished = false
        var finishError: Int32 = 0
    }

    private let state = Mutex(State())
    /// The errno the connection failed with, or 0; set before the failed
    /// connection is cancelled (see `start`).
    private let failure: OSAllocatedUnfairLock<Int32>
    /// Signalled once per receive completion.
    private let receiveSignal = DispatchSemaphore(value: 0)
    /// Signalled once per receive completion while finishing.
    private let drainSignal = DispatchSemaphore(value: 0)

    private init(
        connection: NWConnection, relay: RotorFSTLSRelay?, queue: DispatchQueue,
        failure: OSAllocatedUnfairLock<Int32>,
        peer: (fingerprint: TLSPKIFingerprint, certificate: Data),
        arrivalInterface: String?
    ) {
        self.connection = connection
        self.relay = relay
        self.queue = queue
        self.failure = failure
        self.peerFingerprint = peer.fingerprint
        self.peerCertificate = peer.certificate
        self.arrivalInterface = arrivalInterface
        linkClass = arrivalInterface.map(RotorFSLocalLinkClassifier.classify(interfaceName:))
            ?? .unknown
    }

    deinit {
        relay?.cancel()
        connection.cancel()
        relay?.join()
    }

    // MARK: - Opening

    /// A client channel to `host` and `port` presenting `identity`. With
    /// `expectedPeer` the server's leaf must carry that SPKI fingerprint;
    /// without, any valid leaf is admitted and the caller authorizes its
    /// fingerprint. A scoped link-local host is required to use the
    /// interface its scope names. Everything, the handshake included, ends
    /// within `timeoutMilliseconds`.
    static func connect(
        host: String, port: UInt16, identity: SecIdentity,
        expectedPeer: TLSPKIFingerprint?, timeoutMilliseconds: Int32
    ) throws(RotorFSTLSError) -> RotorFSTLSChannel {
        guard port != 0, timeoutMilliseconds > 0,
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw RotorFSTLSError(EINVAL)
        }
        let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMilliseconds))
        // The host and its scope are checked before any TLS work starts.
        let endpointHost = NWEndpoint.Host(host)
        let scopedInterface: NWInterface?
        do {
            scopedInterface = try TLPinnedTLSConnection.requiredInterface(
                host: host, parsedHost: endpointHost)
        } catch {
            let failure = scopeFailure(error)
            RotorFSLog.tls.error(
                "RotorFS native TLS scope binding failed: errno=\(failure.code, privacy: .public)")
            throw failure
        }
        let parameters = try RotorFSTLS.parameters(identity: identity, expectedPeer: expectedPeer)
        if let scopedInterface { parameters.requiredInterface = scopedInterface }
        guard DispatchTime.now() < deadline else {
            throw RotorFSTLSError(ETIMEDOUT, "TLS connection setup timed out")
        }
        let connection = NWConnection(host: endpointHost, port: endpointPort, using: parameters)
        do {
            return try start(connection: connection, relay: nil, deadline: deadline)
        } catch {
            RotorFSLog.tls.error("""
                RotorFS native TLS connect failed: errno=\(error.code, privacy: .public) \
                required_interface=\(scopedInterface?.index ?? 0, privacy: .public)
                """)
            throw error
        }
    }

    /// The configuration failure of a host's scope: ENXIO for a scope whose
    /// interface this Mac does not have, EINVAL for a malformed one.
    private static func scopeFailure(_ error: Error) -> RotorFSTLSError {
        guard case TLPinnedTLSError.configuration(let detail) = error else {
            return RotorFSTLSError(EINVAL, "invalid scoped IPv6 host")
        }
        return RotorFSTLSError(
            detail == TLPinnedTLSError.scopedInterfaceUnavailable ? ENXIO : EINVAL, detail)
    }

    /// Starts `connection`, through `relay` for an accepted one, and waits
    /// until `deadline` for its handshake. A ready connection must carry a
    /// verified P-256 peer leaf, and an accepted one must be the relay's own
    /// private connection; any other outcome cancels it. The relay, if any,
    /// stays the caller's to cancel and join on failure. A connection that
    /// fails later, such as when the peer resets, is cancelled at once.
    static func start(
        connection: NWConnection, relay: RotorFSTLSRelay?, deadline: DispatchTime
    ) throws(RotorFSTLSError) -> RotorFSTLSChannel {
        let queue = RotorFSTLS.userInitiatedQueue("com.dev7a.RotorFS.tls.connection")
        let ready = DispatchSemaphore(value: 0)
        let outcome = OSAllocatedUnfairLock<RotorFSTLSError?>(initialState: nil)
        let failure = OSAllocatedUnfairLock<Int32>(initialState: 0)
        // The handler stays for the connection's life. Network framework
        // completes a send still in flight on a failed connection only once
        // the connection is cancelled: without the cancel, a write or Finish
        // behind that send would wait out its timeout after the peer reset.
        connection.stateUpdateHandler = { [weak connection] state in
            if case .failed(let error) = state {
                failure.withLock { $0 = RotorFSTLS.code(of: error) }
                connection?.cancel()
            }
            let result: RotorFSTLSError
            switch state {
            case .ready:
                result = RotorFSTLSError(0)
            case .failed(let error):
                result = RotorFSTLSError(
                    RotorFSTLS.handshakeCode(of: error), "TLS handshake failed: \(error)")
            case .waiting(.tls(let status)):
                // A refused certificate or pin parks a client in waiting;
                // trying the same peer again cannot change the answer.
                result = RotorFSTLSError(
                    EACCES, "TLS handshake failed: \(NWError.tls(status))")
            case .cancelled:
                result = RotorFSTLSError(
                    ECONNABORTED,
                    "TLS handshake failed: \(String(cString: strerror(ECONNABORTED)))")
            default:
                return
            }
            let delivered = outcome.withLock { current in
                guard current == nil else { return false }
                current = result
                return true
            }
            if delivered { ready.signal() }
        }
        if let relay {
            relay.startConnection(queue: queue)
        } else {
            connection.start(queue: queue)
        }
        guard ready.wait(timeout: deadline) == .success else {
            connection.cancel()
            throw RotorFSTLSError(ETIMEDOUT, "TLS handshake timed out")
        }
        if let handshake = outcome.withLock({ $0 }), handshake.code != 0 {
            connection.cancel()
            throw handshake
        }
        if let relay, !relay.matchesLocalEndpoint(connection.currentPath?.localEndpoint) {
            connection.cancel()
            throw RotorFSTLSError(EACCES, "invalid private TLS endpoint")
        }
        guard let peer = RotorFSTLS.peerIdentity(of: connection) else {
            connection.cancel()
            throw RotorFSTLSError(EACCES, "TLS peer identity was not verified")
        }
        // Naming and classifying the interface may enumerate the system's
        // interfaces, so both run here, after readiness and outside the
        // listener's queue and lock.
        let arrivalInterface = relay?.physicalLocalAddress
            .flatMap(RotorFSTLS.interfaceName(ofLocalAddress:))
        return RotorFSTLSChannel(
            connection: connection, relay: relay, queue: queue, failure: failure, peer: peer,
            arrivalInterface: arrivalInterface)
    }

    /// The errno of a send or receive that failed. A failed connection's
    /// cancel completes its calls with ECANCELED; they report the failure.
    /// Callers name the class: `Self` would load the dynamic type on entry
    /// to the liveness checks, into which the receive is inlined.
    private static func code(
        of error: NWError, failure: OSAllocatedUnfairLock<Int32>
    ) -> Int32 {
        let code = RotorFSTLS.code(of: error)
        guard code == ECANCELED else { return code }
        let failed = failure.withLock { $0 }
        return failed != 0 ? failed : code
    }

    // MARK: - Channel calls

    /// 1 when bytes can be read (buffered bytes count, even after the peer's
    /// end), 0 after `timeoutMilliseconds`, or a negated errno: the receive's
    /// error, or ECONNRESET after the peer's end. Bytes received before an
    /// error or the end are read first.
    func waitReadable(timeoutMilliseconds: Int32) -> Int32 {
        guard timeoutMilliseconds >= 0 else { return -EINVAL }
        var deadline: DispatchTime?
        while true {
            let ready: Int32? = state.withLock { state in
                if state.receivedBytes > 0 { return 1 }
                if state.receiveError != 0 { return -state.receiveError }
                if state.receiveComplete { return -ECONNRESET }
                return nil
            }
            if let ready { return ready }
            ensureReceive()
            // DispatchTime(uptimeNanoseconds: 0) is DISPATCH_TIME_NOW, which a
            // semaphore answers without entering the kernel.
            let until = deadline ?? (timeoutMilliseconds == 0
                ? DispatchTime(uptimeNanoseconds: 0)
                : .now() + .milliseconds(Int(timeoutMilliseconds)))
            deadline = until
            if receiveSignal.wait(timeout: until) == .timedOut { return 0 }
        }
    }

    /// 0 while the peer has not closed and no receive failed; otherwise the
    /// receive's error, or ECONNRESET after the peer's end. Unlike
    /// `waitReadable` it sees a closure behind buffered bytes: it keeps one
    /// receive outstanding while bytes wait to be read. It never blocks and
    /// never consumes bytes.
    func peerClosed() -> Int32 {
        let (closed, receive) = state.withLock { state -> (Int32, Bool) in
            if state.receiveError != 0 { return (state.receiveError, false) }
            if state.receiveComplete { return (ECONNRESET, false) }
            if state.receivePending { return (0, false) }
            state.receivePending = true
            return (0, true)
        }
        if receive { issueReceive() }
        return closed
    }

    /// Fills up to `length` bytes: the count, 0 when none arrived within
    /// `timeoutMilliseconds`, or a negated errno as `waitReadable` reports.
    func read(
        into bytes: UnsafeMutableRawPointer, count length: Int, timeoutMilliseconds: Int32
    ) -> Int {
        guard length > 0, timeoutMilliseconds >= 0 else { return -Int(EINVAL) }
        let ready = waitReadable(timeoutMilliseconds: timeoutMilliseconds)
        guard ready > 0 else { return Int(ready) }
        // The head is taken under the lock and copied outside it, so a
        // liveness check never waits on a large copy.
        let (head, count) = state.withLock { state -> (DispatchData, Int) in
            let head = state.received
            let count = min(length, state.receivedBytes)
            state.received = count == state.receivedBytes
                ? .empty : head.subdata(in: count..<state.receivedBytes)
            state.receivedBytes -= count
            return (head, count)
        }
        head.copyBytes(
            to: UnsafeMutableRawBufferPointer(start: bytes, count: count), from: 0..<count)
        return count
    }

    /// Writes the whole range within `timeoutMilliseconds`: 0 or errno. The
    /// bytes are copied before this returns and the copy is kept until the
    /// connection has processed it, after a timeout too. A finishing channel
    /// refuses with EPIPE, a cancelled one with ECANCELED; a connection that
    /// fails ends the write with its failure.
    func write(
        _ bytes: UnsafeRawPointer, count length: Int, timeoutMilliseconds: Int32
    ) -> Int32 {
        guard length > 0, timeoutMilliseconds > 0 else { return EINVAL }
        let content = DispatchData(bytes: UnsafeRawBufferPointer(start: bytes, count: length))
        let sent = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Int32>(initialState: 0)
        let failure = self.failure
        let refused = state.withLock { state -> Int32 in
            if state.cancelled { return ECANCELED }
            if state.finishing { return EPIPE }
            // Sent under the lock, so no write follows the final message.
            connection.send(
                content: content, contentContext: .defaultMessage, isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        let code = RotorFSTLSChannel.code(of: error, failure: failure)
                        result.withLock { $0 = code }
                    }
                    sent.signal()
                })
            return 0
        }
        guard refused == 0 else { return refused }
        guard sent.wait(timeout: .now() + .milliseconds(Int(timeoutMilliseconds))) == .success
        else { return ETIMEDOUT }
        return result.withLock { $0 }
    }

    /// Ends successful output within one timeout: 0 or errno. Forwarding of
    /// the peer's input stops and later input is discarded; the TLS final
    /// message (close_notify) is sent; an accepted channel then waits until
    /// the input forwarded before Finish has been read off its private
    /// connection, ends that connection, and waits for its ordered end and
    /// the drain of every ciphertext byte before the physical write side is
    /// shut down.
    /// New writes are refused. A second call returns the first's result, or
    /// EALREADY while it runs; a concurrent `cancel` wins with ECANCELED.
    /// Failure still requires `cancel`.
    func finish(timeoutMilliseconds: Int32) -> Int32 {
        guard timeoutMilliseconds > 0 else { return EINVAL }
        let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMilliseconds))
        let sent = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<Int32>(initialState: 0)
        let failure = self.failure
        let early = state.withLock { state -> Int32? in
            if state.cancelled { return ECANCELED }
            if state.finished { return state.finishError }
            if state.finishing { return EALREADY }
            state.finishing = true
            // Input stops at the relay before the private connection ends:
            // late input must not reset that socket while the reply drains.
            relay?.discardInput()
            connection.send(
                content: nil as Data?, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        let code = RotorFSTLSChannel.code(of: error, failure: failure)
                        result.withLock { $0 = code }
                    }
                    sent.signal()
                })
            return nil
        }
        if let early { return early }
        ensureReceive()
        var code = sent.wait(timeout: deadline) == .success ? result.withLock { $0 } : ETIMEDOUT
        // The final message completes close_notify without closing TCP.
        // Cancelling the private connection, once every send completed and
        // its socket holds no unread input, closes it in order; the relay's
        // ordered inner end then proves every ciphertext byte reached the
        // physical socket.
        if code == 0, let relay {
            code = drainForwardedInput(through: relay, until: deadline)
        }
        if code == 0, let relay {
            connection.cancel()
            code = relay.waitForOutput(until: deadline)
        }
        return state.withLock { state in
            if state.cancelled { code = ECANCELED }
            state.finishError = code
            state.finished = true
            return code
        }
    }

    /// Waits until the peer's input the relay forwarded before Finish has
    /// all been read off the private connection's socket, where Finish's
    /// receives drop it: 0, or ETIMEDOUT at `deadline`. A socket closed with
    /// input still unread is reset rather than ended in order, and the reset
    /// can cut the reply short and fail Finish. A receive side that already
    /// ended reads no more, so the wait ends with it.
    private func drainForwardedInput(
        through relay: RotorFSTLSRelay, until deadline: DispatchTime
    ) -> Int32 {
        while true {
            if relay.inputDelivered() && unreadPrivateBytes() == 0 { return 0 }
            if state.withLock({ $0.receiveComplete || $0.receiveError != 0 }) { return 0 }
            let now = DispatchTime.now()
            guard now < deadline else { return ETIMEDOUT }
            // A receive completion usually ends the wait; bytes the TLS layer
            // takes without completing a receive are seen within 1 ms.
            _ = drainSignal.wait(timeout: min(deadline, now + .milliseconds(1)))
        }
    }

    /// The bytes waiting in the private connection's socket receive buffer,
    /// read on the connection's queue.
    private func unreadPrivateBytes() -> UInt32 {
        queue.sync {
            (connection.metadata(definition: NWProtocolTCP.definition)
                as? NWProtocolTCP.Metadata)?.availableReceiveBuffer ?? 0
        }
    }

    /// Aborts the channel from any thread, interrupting every other call.
    func cancel() {
        state.withLock { $0.cancelled = true }
        relay?.cancel()
        connection.cancel()
        relay?.join()
    }

    // MARK: - Receiving

    /// Issues a receive unless one is outstanding or the receive side ended.
    private func ensureReceive() {
        let receive = state.withLock { state -> Bool in
            guard !state.receivePending, !state.receiveComplete,
                  state.receiveError == 0 else { return false }
            state.receivePending = true
            return true
        }
        if receive { issueReceive() }
    }

    /// One receive, appended in order. While finishing, received bytes are
    /// dropped and receives continue until the peer's end or an error.
    private func issueReceive() {
        connection.receiveDiscontiguous(
            minimumIncompleteLength: 1, maximumLength: RotorFSTLS.receiveMaximumBytes
        ) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            let code = error.map { RotorFSTLSChannel.code(of: $0, failure: self.failure) }
            let (finishing, continueFinishing) = self.state.withLock {
                state -> (Bool, Bool) in
                state.receivePending = false
                if let content, !content.isEmpty, !state.finishing {
                    state.received.append(content)
                    state.receivedBytes += content.count
                }
                if let code { state.receiveError = code }
                if isComplete { state.receiveComplete = true }
                return (state.finishing, state.finishing && !state.cancelled &&
                    !state.receiveComplete && state.receiveError == 0)
            }
            self.receiveSignal.signal()
            if finishing { self.drainSignal.signal() }
            if continueFinishing { self.ensureReceive() }
        }
    }
}
