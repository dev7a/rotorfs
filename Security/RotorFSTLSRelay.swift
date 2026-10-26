import Darwin
import Dispatch
import Foundation
import Network

/// One accepted physical connection's relay. The physical transport stays a
/// kernel BSD socket; Network framework owns TLS 1.3 and peer verification
/// over a private loopback connection bound to this relay's own source tuple.
/// One pump thread moves the opaque bytes between the two sockets; no TLS
/// byte is decoded or changed here.
///
/// Ownership: the relay owns both descriptors. Before its pump starts, `join`
/// closes them; once it starts, the pump is their only closer, and `cancel`
/// only shuts down the same live descriptors under the state lock, never a
/// number already closed and reused. The pump retains the relay while it
/// runs.
final class RotorFSTLSRelay: @unchecked Sendable {
    /// Each direction's buffer.
    static let bufferBytes = 256 * 1024
    /// The pump thread's name, as a sampled stack or a debugger shows it.
    static let pumpThreadName = "com.dev7a.RotorFS.tls.relay"

    private struct Flow {
        var start = 0
        var end = 0
        var endOfInput = false
        var closed = false
    }

    /// The accepted socket's local address, IPv4-mapped addresses as IPv4,
    /// or nil when it could not be read.
    let physicalLocalAddress: sockaddr_storage?
    /// The private listener's queue, which nothing that waits on it may run
    /// on.
    let listenerQueue = RotorFSTLS.userInitiatedQueue(
        "com.dev7a.RotorFS.tls.private-listener")

    private let state = NSCondition()
    private var physicalDescriptor: Int32
    private var localDescriptor: Int32 = -1
    private var cancelled = false
    private var started = false
    private var joining = false
    private var joined = false
    private var outputFinished = false
    private var connectionStarted = false
    private var discardsInput = false
    private var pumpError: Int32 = 0
    private var startupError: Int32 = 0
    private var worker: pthread_t?
    private var privateListener: NWListener?
    private var connection: NWConnection?
    private var listenerIsReady = false
    /// The private connection's source port and the private listener's port,
    /// in host order.
    private var innerSourcePort: UInt16 = 0
    private var innerPort: UInt16 = 0
    private let listenerReady = DispatchSemaphore(value: 0)
    private let accepted = DispatchSemaphore(value: 0)
    private let listenerStopped = DispatchSemaphore(value: 0)
    private let outputSignal = DispatchSemaphore(value: 0)

    /// A relay over `descriptor`, an accepted physical socket it now owns.
    /// A socket that cannot be read or configured fails `prepare`.
    init(socket descriptor: Int32) {
        physicalDescriptor = descriptor
        let local = RotorFSTLS.localAddress(of: descriptor)
        if local == nil {
            startupError = errno
        } else {
            startupError = RotorFSTLS.configureRelaySocket(descriptor, physical: true)
        }
        physicalLocalAddress = startupError == 0 ? local.map(RotorFSTLS.normalizedAddress) : nil
    }

    deinit {
        // Only a relay whose pump never started still holds descriptors; a
        // started pump retains the relay until it closed both.
        if physicalDescriptor >= 0 { close(physicalDescriptor) }
        if localDescriptor >= 0 { close(localDescriptor) }
        if started, !joined, let worker { pthread_detach(worker) }
    }

    /// The private connection the TLS handshake runs over: listens on
    /// 127.0.0.1, connects this relay's own loopback socket to it, admits
    /// only the connection from that socket's tuple, starts the pump, and
    /// stops the private listener. The connection is not started. Must not
    /// run on the private listener's queue.
    func prepare(
        parameters: NWParameters, deadline: DispatchTime
    ) throws(RotorFSTLSError) -> NWConnection {
        let listener = try listenPrivately(parameters: parameters, deadline: deadline)
        return try connectPrivately(through: listener, deadline: deadline)
    }

    /// The first half of `prepare`: this relay's loopback socket, bound, and
    /// a ready private listener on 127.0.0.1 that admits only that socket's
    /// tuple.
    func listenPrivately(
        parameters: NWParameters, deadline: DispatchTime
    ) throws(RotorFSTLSError) -> NWListener {
        dispatchPrecondition(condition: .notOnQueue(listenerQueue))
        state.lock()
        var code = cancelled ? ECANCELED : startupError
        if code == 0 { code = openLocalSocket() }
        state.unlock()
        guard code == 0 else { throw RotorFSTLSError(code) }

        let privateParameters = parameters.copy()
        privateParameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: privateParameters)
        } catch {
            throw RotorFSTLSError(EIO)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] status in
            self?.privateListenerChanged(status, port: listener?.port?.rawValue ?? 0)
        }
        listener.newConnectionHandler = { [weak self] candidate in
            guard let self, self.admits(candidate) else {
                candidate.cancel()
                return
            }
            self.accepted.signal()
        }
        state.lock()
        privateListener = listener
        // The handlers are installed before start or cancel, so a cancel that
        // won the race is seen.
        listener.start(queue: listenerQueue)
        if cancelled { listener.cancel() }
        state.unlock()

        if listenerReady.wait(timeout: deadline) == .timedOut { code = ETIMEDOUT }
        state.lock()
        if cancelled {
            code = ECANCELED
        } else if startupError != 0 {
            code = startupError
        } else if !listenerIsReady && code == 0 {
            code = EIO
        }
        state.unlock()
        guard code == 0 else {
            stop(listener)
            throw RotorFSTLSError(code)
        }
        return listener
    }

    /// The second half of `prepare`: connects this relay's loopback socket to
    /// `listener`, waits for the one connection from its tuple, starts the
    /// pump, and stops the listener.
    func connectPrivately(
        through listener: NWListener, deadline: DispatchTime
    ) throws(RotorFSTLSError) -> NWConnection {
        state.lock()
        var code: Int32 = cancelled ? ECANCELED : 0
        if code == 0 {
            var destination = Self.loopback(port: innerPort)
            let connected = withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(localDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if connected != 0 && errno != EINPROGRESS { code = errno }
        }
        state.unlock()
        if code == 0 && accepted.wait(timeout: deadline) == .timedOut { code = ETIMEDOUT }
        state.lock()
        if cancelled { code = ECANCELED }
        let chosen = code == 0 ? connection : nil
        if chosen == nil && code == 0 { code = EIO }
        if code == 0 { code = startPump() }
        state.unlock()
        stop(listener)
        guard code == 0, let chosen else { throw RotorFSTLSError(code) }
        return chosen
    }

    /// Whether `endpoint`, a ready private connection's local endpoint, is
    /// this relay's private listener on 127.0.0.1.
    func matchesLocalEndpoint(_ endpoint: NWEndpoint?) -> Bool {
        guard case .hostPort(.ipv4(let address), let port)? = endpoint else { return false }
        state.lock()
        let expected = innerPort
        state.unlock()
        return address.rawValue == IPv4Address.loopback.rawValue &&
            expected != 0 && port.rawValue == expected
    }

    /// Starts the private connection `prepare` returned on `queue`. Its
    /// handlers are installed already; a cancel that won before this start
    /// is applied now, so its event is not lost.
    func startConnection(queue: DispatchQueue) {
        state.lock()
        defer { state.unlock() }
        guard let connection else { return }
        connectionStarted = true
        connection.start(queue: queue)
        if cancelled { connection.cancel() }
    }

    /// Stops forwarding the peer's input: what the pump holds or reads from
    /// here on is dropped, and the peer's end no longer ends the private
    /// connection's input. Finish calls it before it ends the private
    /// connection; the pump holds the same lock across each forward, so none
    /// crosses this handoff.
    func discardInput() {
        state.lock()
        discardsInput = true
        state.unlock()
    }

    /// Whether every input byte forwarded before `discardInput` has reached
    /// the private connection's socket: the loopback socket has none left to
    /// send. Once input is discarded nothing is added to it.
    func inputDelivered() -> Bool {
        state.lock()
        defer { state.unlock() }
        guard localDescriptor >= 0 else { return true }
        var unsent: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(localDescriptor, SOL_SOCKET, SO_NWRITE, &unsent, &length) == 0 else {
            return true
        }
        return unsent == 0
    }

    /// Aborts the relay from any thread: shuts both sockets down, stops the
    /// private listener and connection, and wakes every wait.
    func cancel() {
        state.lock()
        cancelled = true
        if physicalDescriptor >= 0 { shutdown(physicalDescriptor, SHUT_RDWR) }
        if localDescriptor >= 0 { shutdown(localDescriptor, SHUT_RDWR) }
        let listener = privateListener
        let started = connectionStarted ? connection : nil
        state.broadcast()
        state.unlock()
        listener?.cancel()
        started?.cancel()
        listenerReady.signal()
        accepted.signal()
        outputSignal.signal()
    }

    /// Waits for the pump to end; a relay whose pump never started closes
    /// its descriptors here. Safe from several threads; each returns once
    /// the relay is joined.
    func join() {
        state.lock()
        while joining { state.wait() }
        if joined {
            state.unlock()
            return
        }
        joining = true
        let started = self.started
        let worker = self.worker
        let unstarted = connectionStarted ? nil : connection
        state.unlock()
        unstarted?.cancel()
        if started, let worker {
            let code = pthread_join(worker, nil)
            if code != 0 {
                // Reporting the relay joined while its pump may still run
                // would let callers act as if both descriptors were closed:
                // an ownership invariant failure, never cleanup.
                RotorFSLog.tls.fault("TLS bridge join failed: \(code, privacy: .public)")
                abort()
            }
        }
        state.lock()
        if !started {
            if physicalDescriptor >= 0 { close(physicalDescriptor) }
            if localDescriptor >= 0 { close(localDescriptor) }
            physicalDescriptor = -1
            localDescriptor = -1
        }
        joining = false
        joined = true
        state.broadcast()
        state.unlock()
    }

    /// Waits until the private connection's output has reached the physical
    /// socket in order and the physical write side is shut down: 0, or
    /// ETIMEDOUT at `deadline`, ECANCELED, or the pump's error.
    func waitForOutput(until deadline: DispatchTime) -> Int32 {
        while true {
            state.lock()
            let finished = outputFinished && !cancelled
            let code = cancelled ? ECANCELED : pumpError
            state.unlock()
            if finished { return 0 }
            if code != 0 { return code }
            if outputSignal.wait(timeout: deadline) == .timedOut { return ETIMEDOUT }
        }
    }

    // MARK: - Private listener

    /// Opens and binds the loopback socket under the state lock: 0 or errno.
    private func openLocalSocket() -> Int32 {
        localDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard localDescriptor >= 0 else { return errno }
        let configured = RotorFSTLS.configureRelaySocket(localDescriptor, physical: false)
        guard configured == 0 else { return configured }
        var source = Self.loopback(port: 0)
        let bound = withUnsafePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(localDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, let local = RotorFSTLS.localAddress(of: localDescriptor) else {
            return errno
        }
        innerSourcePort = RotorFSTLS.port(of: local)
        return 0
    }

    private func privateListenerChanged(_ status: NWListener.State, port: UInt16) {
        state.lock()
        switch status {
        case .ready:
            innerPort = port
            listenerIsReady = innerPort != 0
            if !listenerIsReady { startupError = EADDRNOTAVAIL }
        case .failed(let error):
            startupError = RotorFSTLS.code(of: error)
        default:
            break
        }
        state.unlock()
        switch status {
        case .ready, .failed:
            listenerReady.signal()
        case .cancelled:
            listenerReady.signal()
            listenerStopped.signal()
        default:
            break
        }
    }

    /// Whether `candidate` is the one connection from this relay's loopback
    /// socket, which it then holds: nothing else on the host can stand in
    /// for the physical peer.
    private func admits(_ candidate: NWConnection) -> Bool {
        guard case .hostPort(.ipv4(let address), let port) = candidate.endpoint,
              address.rawValue == IPv4Address.loopback.rawValue else { return false }
        state.lock()
        defer { state.unlock() }
        guard !cancelled, connection == nil, innerSourcePort != 0,
              port.rawValue == innerSourcePort else { return false }
        connection = candidate
        return true
    }

    /// Cancels `listener` and waits for it to report cancellation, which
    /// proves no further admission callback can choose or replace the
    /// connection. A diagnostic timeout never allows the relay to go on
    /// before that.
    private func stop(_ listener: NWListener) {
        listener.cancel()
        let observation = DispatchTime.now() +
            .milliseconds(RotorFSTLS.handshakeTimeoutMilliseconds)
        if listenerStopped.wait(timeout: observation) == .timedOut {
            RotorFSLog.tls.fault("TLS private listener cancellation observation timed out")
            listenerStopped.wait()
        }
        state.lock()
        privateListener = nil
        state.unlock()
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        address.sin_port = port.bigEndian
        return address
    }

    // MARK: - Pump

    /// Starts the pump thread under the state lock: 0 or errno.
    private func startPump() -> Int32 {
        var attributes = pthread_attr_t()
        pthread_attr_init(&attributes)
        defer { pthread_attr_destroy(&attributes) }
        pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INITIATED, 0)
        let context = Unmanaged.passRetained(self).toOpaque()
        var thread: pthread_t?
        let code = pthread_create(&thread, &attributes, { context in
            let relay = Unmanaged<RotorFSTLSRelay>.fromOpaque(context).takeRetainedValue()
            pthread_setname_np(RotorFSTLSRelay.pumpThreadName)
            relay.pump()
            return nil
        }, context)
        guard code == 0, let thread else {
            Unmanaged<RotorFSTLSRelay>.fromOpaque(context).release()
            return code == 0 ? EAGAIN : code
        }
        worker = thread
        started = true
        return 0
    }

    /// Moves bytes both ways until both directions ended in order, an error,
    /// or a cancel; then shuts down and closes both sockets, resetting the
    /// private one after an error. Direction 0 is the peer's input to the
    /// private connection, 1 the private connection's output to the peer.
    private func pump() {
        let buffers = UnsafeMutableRawPointer.allocate(
            byteCount: 2 * Self.bufferBytes, alignment: 16)
        defer { buffers.deallocate() }
        state.lock()
        let descriptors = [physicalDescriptor, localDescriptor]
        state.unlock()
        var flows = [Flow(), Flow()]
        var polled = [pollfd(), pollfd()]
        var code: Int32 = 0
        while code == 0 && !(flows[0].closed && flows[1].closed) {
            state.lock()
            let stopped = cancelled
            let discarding = discardsInput
            state.unlock()
            if stopped { break }
            if discarding { flows[0].start = 0; flows[0].end = 0 }
            for side in 0..<2 {
                polled[side] = pollfd(fd: descriptors[side], events: 0, revents: 0)
            }
            for side in 0..<2 {
                if !flows[side].endOfInput && flows[side].start == flows[side].end {
                    polled[side].events |= Int16(POLLIN)
                }
                if flows[side].start != flows[side].end {
                    polled[1 - side].events |= Int16(POLLOUT)
                }
            }
            // poll reports a hang-up even without requested events. A side
            // with no work is ignored until the other direction needs it.
            for side in 0..<2 where polled[side].events == 0 { polled[side].fd = -1 }
            if poll(&polled, 2, -1) < 0 {
                if errno == EINTR { continue }
                code = errno
                break
            }
            var side = 0
            while side < 2 && code == 0 {
                let destination = 1 - side
                let buffer = buffers + side * Self.bufferBytes
                if polled[side].revents & Int16(POLLERR | POLLNVAL) != 0 {
                    var value: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(descriptors[side], SOL_SOCKET, SO_ERROR, &value, &length) != 0 {
                        value = errno
                    }
                    code = value == 0 ? EIO : value
                    break
                }
                if flows[side].start != flows[side].end &&
                    polled[destination].revents & Int16(POLLOUT | POLLHUP) != 0 {
                    if side == 0 { state.lock() }
                    if side == 0 && discardsInput {
                        flows[side].start = 0
                        flows[side].end = 0
                    } else {
                        let count = send(
                            descriptors[destination], buffer + flows[side].start,
                            flows[side].end - flows[side].start, 0)
                        if count > 0 {
                            flows[side].start += count
                        } else if count == 0 {
                            code = EPIPE
                        } else if !Self.transient(errno) {
                            code = errno
                        }
                    }
                    if side == 0 { state.unlock() }
                }
                if flows[side].start == flows[side].end {
                    flows[side].start = 0
                    flows[side].end = 0
                    if !flows[side].endOfInput &&
                        polled[side].revents & Int16(POLLIN | POLLHUP) != 0 {
                        let count = recv(descriptors[side], buffer, Self.bufferBytes, 0)
                        if count > 0 {
                            flows[side].end = count
                        } else if count == 0 {
                            flows[side].endOfInput = true
                        } else if !Self.transient(errno) {
                            code = errno
                        }
                    }
                }
                if flows[side].endOfInput && flows[side].start == flows[side].end &&
                    !flows[side].closed {
                    if side == 0 { state.lock() }
                    if !(side == 0 && discardsInput) &&
                        shutdown(descriptors[destination], SHUT_WR) != 0 && errno != ENOTCONN {
                        code = errno
                    }
                    if side == 0 { state.unlock() }
                    flows[side].closed = true
                    if side == 1 && code == 0 {
                        state.lock()
                        outputFinished = true
                        state.broadcast()
                        state.unlock()
                        outputSignal.signal()
                    }
                }
                side += 1
            }
        }
        state.lock()
        if code != 0 && !cancelled { pumpError = code }
        shutdown(physicalDescriptor, SHUT_RDWR)
        if code != 0 {
            // A failed pump resets the private connection rather than ending
            // it in order, so the channel's calls fail now and not at TCP's
            // next retransmission into the closed socket.
            var abort = linger(l_onoff: 1, l_linger: 0)
            setsockopt(
                localDescriptor, SOL_SOCKET, SO_LINGER, &abort,
                socklen_t(MemoryLayout<linger>.size))
        } else {
            shutdown(localDescriptor, SHUT_RDWR)
        }
        close(physicalDescriptor)
        close(localDescriptor)
        physicalDescriptor = -1
        localDescriptor = -1
        state.broadcast()
        state.unlock()
        outputSignal.signal()
    }

    private static func transient(_ code: Int32) -> Bool {
        code == EINTR || code == EAGAIN || code == EWOULDBLOCK
    }
}
