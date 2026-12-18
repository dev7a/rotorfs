import Darwin
import Dispatch
import Foundation
import Network
import Security

/// The authenticated TLS listener: one nonblocking BSD accept socket, and an
/// admission for each physical connection, which relays it through a private
/// loopback TLS connection (`RotorFSTLSRelay`) and hands out the verified
/// channel (`RotorFSTLSChannel`). Every admission presents `identity` and
/// requires a valid self-signed P-256 peer leaf; authorizing the peer's
/// fingerprint is the caller's (deferred peer authorization).
///
/// At most `RotorFSTLS.maximumPendingAdmissions` physical connections are
/// admitted or waiting to be taken at once; another is closed as it is
/// accepted. Each admission has one absolute deadline from its accept.
/// Accepting pauses for the backoff after descriptor or buffer pressure, and
/// any other accept failure retires the listener. A channel handed out lives
/// on its own after the listener is cancelled.
final class RotorFSTLSListener: @unchecked Sendable {
    /// The bound port, which a listener asked for port 0 chose.
    let port: UInt16
    /// The accept queue, which `cancel` must not run on.
    let queue = RotorFSTLS.userInitiatedQueue("com.dev7a.RotorFS.tls.listener")

    private struct Result {
        let channel: RotorFSTLSChannel?
        let error: RotorFSTLSError
    }

    private let parameters: NWParameters
    /// How long each admission has from its accept.
    private let admissionMilliseconds: Int
    private let acceptSource: DispatchSourceRead
    private let retrySource: DispatchSourceTimer
    /// The accept and retry sources until their cancellation handlers ran,
    /// and every admission until it published its result.
    private let admissions = DispatchGroup()
    private let condition = NSCondition()
    private var results: [Result] = []
    private var activeRelays: [ObjectIdentifier: RotorFSTLSRelay] = [:]
    private var listenerError: Int32 = 0
    private var cancelled = false
    private var acceptSuspended = false

    /// Listens on `address` and `port` (0 for any; "0.0.0.0" listens
    /// dual-stack) presenting `identity`. Each admission has
    /// `admissionMilliseconds` from its accept; only tests pass a value
    /// other than the handshake timeout.
    init(
        address: String, port: UInt16, identity: SecIdentity,
        admissionMilliseconds: Int = RotorFSTLS.handshakeTimeoutMilliseconds
    ) throws(RotorFSTLSError) {
        self.admissionMilliseconds = admissionMilliseconds
        parameters = try RotorFSTLS.parameters(identity: identity, expectedPeer: nil)
        let (descriptor, bound) = try RotorFSTLS.listeningSocket(address: address, port: port)
        self.port = bound
        acceptSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        retrySource = DispatchSource.makeTimerSource(queue: queue)
        let admissions = self.admissions
        admissions.enter()
        acceptSource.setCancelHandler {
            // No accept handler runs once this handler begins.
            close(descriptor)
            admissions.leave()
        }
        admissions.enter()
        retrySource.setCancelHandler { admissions.leave() }
        retrySource.schedule(deadline: .distantFuture, repeating: .never)
        retrySource.setEventHandler { [weak self] in self?.resumeAccepting() }
        acceptSource.setEventHandler { [weak self] in
            self?.acceptPending(on: descriptor)
        }
        retrySource.activate()
        acceptSource.activate()
    }

    deinit {
        // A listener that was never cancelled still owns its sources; their
        // cancellation handlers close the socket. Nothing waits here.
        condition.lock()
        let resume = !cancelled && acceptSuspended
        cancelled = true
        acceptSuspended = false
        condition.unlock()
        acceptSource.cancel()
        retrySource.cancel()
        if resume { acceptSource.resume() }
    }

    /// The next admission within `timeoutMilliseconds`: a verified channel,
    /// or an error. ETIMEDOUT: none was ready. EACCES or ETIMEDOUT with the
    /// admission's text: one peer's admission failed and the listener keeps
    /// serving. EIO, with the accept failure's text: the listener is retired.
    /// ECANCELED: the listener was cancelled.
    func accept(timeoutMilliseconds: Int32) throws(RotorFSTLSError) -> RotorFSTLSChannel {
        guard timeoutMilliseconds >= 0 else { throw RotorFSTLSError(EINVAL) }
        // The deadline is monotonic, and each wait takes the time left from
        // it, so a wall-clock step does not carry over from one wait to the
        // next. NSCondition only waits until a wall-clock Date, so a step
        // backward during a wait still stretches that one wait.
        let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMilliseconds))
        condition.lock()
        while results.isEmpty && listenerError == 0 && !cancelled {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { break }
            let seconds = Double(deadline.uptimeNanoseconds - now) / 1e9
            _ = condition.wait(until: Date(timeIntervalSinceNow: seconds))
        }
        let error = listenerError
        let stopped = cancelled
        let result = results.isEmpty ? nil : results.removeFirst()
        condition.unlock()
        if error != 0 {
            result?.channel?.cancel()
            // A retired listener must not look like one peer's rejection.
            throw RotorFSTLSError(
                EIO, "TLS listener failed: \(String(cString: strerror(error)))")
        }
        guard let result else {
            throw RotorFSTLSError(stopped ? ECANCELED : ETIMEDOUT)
        }
        guard let channel = result.channel else { throw result.error }
        return channel
    }

    /// Stops accepting, aborts every admission still in progress or waiting
    /// to be taken, and waits until the sources and admissions stopped.
    /// Must not run on the listener's queue.
    func cancel() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        condition.lock()
        cancelled = true
        let relays = Array(activeRelays.values)
        let pending = results
        results.removeAll()
        let resume = acceptSuspended
        acceptSuspended = false
        condition.broadcast()
        condition.unlock()
        acceptSource.cancel()
        retrySource.cancel()
        // A suspended source runs no cancellation handler. The suspension's
        // single resume moves from the retry timer to this caller.
        if resume { acceptSource.resume() }
        for relay in relays { relay.cancel() }
        for result in pending { result.channel?.cancel() }
        // Only admissions belong to the listener; channels already handed
        // out own their relays.
        admissions.wait()
    }

    // MARK: - Accepting

    private func resumeAccepting() {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled else { return }
        retrySource.schedule(deadline: .distantFuture, repeating: .never)
        if acceptSuspended {
            acceptSuspended = false
            acceptSource.resume()
        }
    }

    private func acceptPending(on descriptor: Int32) {
        for _ in 0..<RotorFSTLS.acceptBatch {
            condition.lock()
            let stopped = cancelled
            condition.unlock()
            if stopped { return }
            let accepted = Darwin.accept(descriptor, nil, nil)
            guard accepted >= 0 else {
                let code = errno
                switch RotorFSTLS.acceptFailure(code) {
                case .retry:
                    continue
                case .backOff:
                    backOff()
                case .drained:
                    break
                case .retire:
                    retire(code)
                }
                return
            }
            // One absolute deadline from this accept covers the whole
            // admission.
            let deadline = DispatchTime.now() + .milliseconds(admissionMilliseconds)
            condition.lock()
            let admitted = !cancelled &&
                activeRelays.count + results.count < RotorFSTLS.maximumPendingAdmissions
            // The reservation precedes the private listener, socket and pump.
            let relay = admitted ? RotorFSTLSRelay(socket: accepted) : nil
            if let relay { activeRelays[ObjectIdentifier(relay)] = relay }
            condition.unlock()
            guard let relay else {
                close(accepted)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async(group: admissions) {
                self.admit(relay, deadline: deadline)
            }
        }
    }

    /// Descriptor or buffer pressure: a readable source would retry at once,
    /// so it is suspended until the retry timer, armed here, fires.
    private func backOff() {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled, !acceptSuspended else { return }
        acceptSource.suspend()
        acceptSuspended = true
        retrySource.schedule(
            deadline: .now() + .milliseconds(RotorFSTLS.acceptBackoffMilliseconds),
            repeating: .never)
    }

    private func retire(_ code: Int32) {
        condition.lock()
        listenerError = code
        condition.broadcast()
        condition.unlock()
        acceptSource.cancel()
        retrySource.cancel()
    }

    /// One physical connection's admission, off the accept queue: the
    /// private TLS connection, the handshake and the peer's leaf, all within
    /// `deadline`. The result waits to be taken; a cancelled listener
    /// cancels it instead.
    private func admit(_ relay: RotorFSTLSRelay, deadline: DispatchTime) {
        let result: Result
        do throws(RotorFSTLSError) {
            let connection = try relay.prepare(parameters: parameters, deadline: deadline)
            let channel = try RotorFSTLSChannel.start(
                connection: connection, relay: relay, deadline: deadline)
            result = Result(channel: channel, error: RotorFSTLSError(0))
        } catch {
            relay.cancel()
            relay.join()
            result = Result(channel: nil, error: RotorFSTLSError(
                error.code == ETIMEDOUT ? ETIMEDOUT : EACCES,
                error.message.isEmpty ? "TLS handshake failed" : error.message))
        }
        condition.lock()
        activeRelays[ObjectIdentifier(relay)] = nil
        let queued = !cancelled
        if queued {
            results.append(result)
            condition.broadcast()
        }
        condition.unlock()
        if !queued { result.channel?.cancel() }
    }
}
