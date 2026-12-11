import Darwin
import Foundation
import Network
import os
import Security

/// TCP keepalive on a pinned TLS connection: how long an idle connection
/// goes unanswered before it is dead. While nothing is being sent this
/// bound is the whole of an interruption's detection, so it follows the
/// link the connection runs over.
struct TLPinnedTLSKeepalivePolicy: Equatable, Sendable {
    let idleSeconds: Int
    let intervalSeconds: Int
    let probeCount: Int

    var failureDetectionBoundSeconds: Int {
        idleSeconds + intervalSeconds * probeCount
    }

    /// The cable's own IP link, and every exchange with a Mac on the cable:
    /// one probe after one idle second, unanswered for one more. A
    /// Thunderbolt link does not answer late; what does not answer in two
    /// seconds is unplugged.
    static let cable = Self(idleSeconds: 1, intervalSeconds: 1, probeCount: 1)

    /// A network route. Wi-Fi answers a second or two late as a matter of
    /// course — a scan, a roam, a radio asleep, a Thunderbolt Bridge coming
    /// up beside it — and a session that died on the first late answer
    /// would be interrupted by its own link. Eleven seconds of silence is
    /// the loss.
    static let network = Self(idleSeconds: 5, intervalSeconds: 2, probeCount: 3)

    /// A network route the connection runs over wired Ethernet: two idle
    /// seconds, then three probes a second apart. Wired Ethernet has none
    /// of what makes Wi-Fi answer late — no scan, no roam, no radio
    /// asleep — so it does not need the eleven seconds that keep a
    /// wireless session alive through its own link. It is still a network
    /// of switches and not one cable between two Macs, so it is not held
    /// to the cable's two: five seconds of silence is the loss, and a
    /// pulled Ethernet cable costs that much before the row says so.
    static let wired = Self(idleSeconds: 2, intervalSeconds: 1, probeCount: 3)

    /// The bound an authenticated TCP route runs under, by the link that
    /// route runs over: the link the connection itself proved, wherever a
    /// connection has proved one, and the link the candidate's hint
    /// expects only while a probe is still trying that route. Only wired
    /// Ethernet is named: Wi-Fi and a link nothing could name both take
    /// the tolerant bound, because a route whose link is unknown may well
    /// be wireless, and a route a hint merely expects on the cable keeps
    /// it too — the cable's own bound belongs to a route the walk knows
    /// is direct, not to a TCP dial at an address that was once reached
    /// that way. The share server keeps the network bound for every
    /// client whatever a client chooses here, because it cannot tell
    /// which link a client arrived over.
    static func authenticatedTCP(over linkClass: RotorFSLinkClass) -> Self {
        linkClass == .ethernet ? .wired : .network
    }
}
import dnssd

extension RotorFSLocalNetworkPermission {
    static func denies(_ path: NWPath?) -> Bool {
        guard let path, path.status == .unsatisfied else { return false }
        return path.unsatisfiedReason == .localNetworkDenied
    }

    static func denies(_ error: NWError?) -> Bool {
        guard case .dns(let code)? = error else { return false }
        return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
    }
}

enum TLPinnedTLSError: LocalizedError {
    case configuration(String)
    case connection(String)
    case transport(String)
    case localNetworkDenied

    var errorDescription: String? {
        switch self {
        case .configuration(let detail): return "Pinned TLS configuration failed: \(detail)"
        case .connection(let detail): return "Pinned TLS connection failed: \(detail)"
        case .transport(let detail): return "Pinned TLS transport failed: \(detail)"
        case .localNetworkDenied: return RotorFSLocalNetworkPermission.guidance
        }
    }
}

extension TLPinnedTLSError {
    /// The configuration detail of a scoped link-local host whose interface
    /// this Mac does not have, as against one that is malformed.
    static let scopedInterfaceUnavailable = "the scoped IPv6 interface is unavailable"

    /// Whether a failure is the system-wide local-network denial. Every
    /// candidate of a route walk is a local-network destination, so one
    /// candidate meeting it answers for all of them, and it names what
    /// the person has to change.
    static func isLocalNetworkDenial(_ error: Error) -> Bool {
        guard let denial = error as? TLPinnedTLSError,
              case .localNetworkDenied = denial else { return false }
        return true
    }
}

/// The one thing a raced route's cancellation needs of the connection it
/// holds: the end that completes a read blocked on another thread. The
/// pinned TLS connection a route probe opens answers it, and so does the
/// transport a trusted peer-control route walk opens.
protocol TLCancellableRouteConnection: AnyObject {
    func cancel()
}

extension TLPinnedTLSConnection: TLCancellableRouteConnection {}

enum TLPinnedTLSWaitResult: Equatable {
    case ready
    case cancelled
    case timedOut
}

func TLWaitForPinnedTLSReady(
    _ ready: DispatchSemaphore, timeoutSeconds: Int,
    stopRequested: () -> Bool
) -> TLPinnedTLSWaitResult {
    let timeoutNanoseconds = UInt64(max(0, timeoutSeconds)) * NSEC_PER_SEC
    let started = DispatchTime.now().uptimeNanoseconds
    let deadline = started.addingReportingOverflow(timeoutNanoseconds)
    let deadlineNanoseconds = deadline.overflow ? UInt64.max : deadline.partialValue
    while true {
        if stopRequested() { return .cancelled }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadlineNanoseconds else { return .timedOut }
        let remaining = deadlineNanoseconds - now
        let pollNanoseconds = min(remaining, 100 * NSEC_PER_MSEC)
        if ready.wait(timeout: .now() + .nanoseconds(Int(pollNanoseconds))) == .success {
            return .ready
        }
    }
}

private final class TLLockedResult<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Result<Value, Error>?

    func setIfEmpty(_ value: Result<Value, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard storage == nil else { return false }
        storage = value
        return true
    }

    func set(_ value: Result<Value, Error>) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> Result<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

enum TLPinnedTrust {
    static func evaluate(_ trust: SecTrust, expected: TLSPKIFingerprint) -> Bool {
        guard let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = certificates.first else { return false }
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error),
              let actual = try? TLSPKIFingerprint.certificateFingerprint(leaf) else {
            return false
        }
        return actual == expected
    }
}

/// The peer leaf a TLS handshake presents when no pin is expected: valid as
/// its own self-signed anchor, and named by its SPKI fingerprint for the
/// caller to authorize.
enum RotorFSPeerControlTLSLeafTrust {
    static func evaluate(_ trust: SecTrust) -> TLSPKIFingerprint? {
        guard let certificates = SecTrustCopyCertificateChain(trust)
                as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else { return nil }
        return try? TLSPKIFingerprint.certificateFingerprint(leaf)
    }
}

/// What a connection does about a path that stops carrying it.
///
/// Silence is only one shape an interruption takes. Network framework
/// does not fail a connection whose path became unviable — a pulled
/// cable takes the local interface down, and the connection is held
/// waiting for a viable path to come back, buffering what is sent — so
/// there is nothing for a TCP keepalive to time out and a read blocked
/// on the connection never returns. A path still unviable for as long
/// as the keepalive would have spent calling a quiet link dead is that
/// same loss, and the connection is ended there. A path back inside the
/// bound is a link that flickered, and the session goes on over it.
struct TLPinnedTLSViabilityWatch {
    /// How long an unviable path is waited out: the keepalive policy's
    /// own bound, so a link that went down is called lost no later than
    /// one that went quiet.
    private let boundSeconds: Int
    private var waitsStarted = 0
    private var outstandingWait: Int?

    init(keepalive: TLPinnedTLSKeepalivePolicy) {
        boundSeconds = keepalive.failureDetectionBoundSeconds
    }

    /// What the connection is to do about the report just seen.
    enum Decision: Equatable {
        /// Nothing: the path carries the connection, or the wait that
        /// ended is not the one the connection is waiting on.
        case nothing
        /// Wait this many seconds for the path to come back, and report
        /// the end of that wait under this number.
        case waitForPath(seconds: Int, wait: Int)
        /// The path did not come back inside the bound. Ending the
        /// connection fails the read blocked on it the way a keepalive
        /// timeout does.
        case lost
    }

    /// A viability report from the connection. The first unviable one
    /// starts the wait and a repeat of it does not restart the bound,
    /// which runs from the moment the path went; a viable one drops
    /// whatever wait is outstanding.
    mutating func pathBecame(viable: Bool) -> Decision {
        guard !viable else {
            outstandingWait = nil
            return .nothing
        }
        guard outstandingWait == nil else { return .nothing }
        waitsStarted += 1
        outstandingWait = waitsStarted
        return .waitForPath(seconds: boundSeconds, wait: waitsStarted)
    }

    /// The end of a wait started for an unviable path. Only the wait
    /// still outstanding decides anything: one dropped by a path that
    /// came back, and one a later loss replaced, are both over.
    mutating func waitEnded(_ wait: Int) -> Decision {
        guard outstandingWait == wait else { return .nothing }
        outstandingWait = nil
        return .lost
    }
}

final class TLPinnedTLSConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(
        label: "com.dev7a.RotorFS.pinned-tls",
        qos: .userInitiated)
    private let stateLock = NSLock()
    private var stopped = false
    /// The error the connection failed with, once it has. The state
    /// handler records it before it cancels the failed connection (see
    /// `init`), and every send and receive that ends after it reports it
    /// (see `reported`).
    private let failure = OSAllocatedUnfairLock<NWError?>(initialState: nil)
    /// The viability watch and its arming are touched only on `queue`:
    /// every viability report, and every wait a report starts, runs
    /// there, so that queue alone serializes them and no lock is held
    /// across the cancel they can end in.
    private var viabilityWatch: TLPinnedTLSViabilityWatch
    private var viabilityWatchIsArmed = false

    /// The interface a scoped link-local host names, and nothing for a
    /// host that names none.
    ///
    /// A scoped link-local address is only meaningful on one link, and
    /// its scope is the half of it that says which. A connection that is
    /// not required to use that interface is routed by whatever the
    /// stack holds for the address, which after a cable moves from one
    /// port to another can be state the earlier port left behind: every
    /// attempt on the new port then fails with no route, and only
    /// restarting the Agent clears it. Requiring the interface is what
    /// makes a cable moved within one Agent lifetime connect on the port
    /// it moved to. It grants no physical-port authority — it decides
    /// which link carries the attempt, and the pinned certificate is
    /// still the whole of what authorizes the peer that answers.
    ///
    /// Every other class of host is left as it is: IPv4, a DNS name, a
    /// global IPv6 address, and a non-link-local IPv6 that carries a
    /// scope anyway. The scope is the name of the local outbound
    /// interface, the one form a stored address carries, and a
    /// link-local host whose scope is malformed, names no live
    /// interface, or disagrees with the parsed endpoint is a
    /// configuration failure rather than an attempt over whichever link
    /// the stack would have chosen.
    static func requiredInterface(
        host: String, parsedHost: NWEndpoint.Host
    ) throws -> NWInterface? {
        guard host.contains("%") else { return nil }
        let pieces = host.split(separator: "%", omittingEmptySubsequences: false)
        guard pieces.count == 2,
              let address = IPv6Address(String(pieces[0])) else {
            throw TLPinnedTLSError.configuration("invalid scoped IPv6 literal")
        }
        guard address.isLinkLocal else { return nil }
        let scope = String(pieces[1])
        guard let leading = scope.utf8.first, (97...122).contains(leading),
              scope.utf8.count < Int(IFNAMSIZ),
              scope.utf8.allSatisfy({
                  (48...57).contains($0) || (97...122).contains($0) || $0 == 95
              }) else {
            throw TLPinnedTLSError.configuration("invalid link-local IPv6 scope")
        }
        let index = if_nametoindex(scope)
        var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
        guard index != 0, if_indextoname(index, &name) != nil else {
            throw TLPinnedTLSError.configuration(
                TLPinnedTLSError.scopedInterfaceUnavailable)
        }
        let liveName = String(cString: name)
        guard case .ipv6(let parsedAddress) = parsedHost,
              parsedAddress.rawValue == address.rawValue,
              let interface = parsedHost.interface,
              interface.index == Int(index), interface.name == liveName else {
            throw TLPinnedTLSError.configuration(
                "the parsed IPv6 scope does not match its live interface")
        }
        // An interface that went away while it was checked is unavailable,
        // as one that was never there is.
        guard if_nametoindex(liveName) == index else {
            throw TLPinnedTLSError.configuration(
                TLPinnedTLSError.scopedInterfaceUnavailable)
        }
        return interface
    }

    /// What the connection's path was when the wait ran out, for the
    /// failure's own sentence. A dial that never left the Mac and one
    /// the peer never answered both end here, and a Release build logs
    /// nothing, so this text is the only place the difference can be
    /// read. It names the path's status, the reason behind an
    /// unsatisfied one, and the interface the local end resolved to —
    /// no address.
    private static func pathSummary(_ path: NWPath?) -> String {
        guard let path else { return "path unavailable" }
        let reason = path.status == .unsatisfied
            ? String(describing: path.unsatisfiedReason) : "none"
        let localInterface: String
        if case .hostPort(let localHost, _)? = path.localEndpoint {
            localInterface = localHost.interface?.name ?? "unresolved"
        } else {
            localInterface = "unresolved"
        }
        return "path \(path.status)/\(reason), local interface \(localInterface)"
    }

    /// The live interface `name` that a connection to the numeric `host`
    /// is required to leave by, whatever the routing table holds for the
    /// address. It holds a dial to one link where the address alone does
    /// not name one, as an IPv4 address never does. A host name, a scope
    /// that names another interface and an interface this Mac does not
    /// have are refused, so the attempt never leaves by another link.
    static func requiredInterface(
        host: String, named name: String
    ) throws -> NWInterface {
        let pieces = host.split(
            separator: "%", omittingEmptySubsequences: false)
        guard pieces.count <= 2,
              pieces.count == 1 || pieces[1] == Substring(name) else {
            throw TLPinnedTLSError.configuration(
                "the address is scoped to another interface")
        }
        let address = String(pieces[0])
        guard IPv4Address(address) != nil || IPv6Address(address) != nil else {
            throw TLPinnedTLSError.configuration(
                "only a numeric address can be held to one interface")
        }
        let interface: NWInterface?
        switch NWEndpoint.Host(address + "%" + name) {
        case .ipv4(let parsed): interface = parsed.interface
        case .ipv6(let parsed): interface = parsed.interface
        default: interface = nil
        }
        let index = if_nametoindex(name)
        guard index != 0, let interface, interface.name == name,
              interface.index == Int(index) else {
            throw TLPinnedTLSError.configuration(
                TLPinnedTLSError.scopedInterfaceUnavailable)
        }
        return interface
    }

    /// `requiredInterfaceName`, when given, is the interface the
    /// connection must leave by (`requiredInterface(host:named:)`);
    /// otherwise a scoped link-local host binds its own scope.
    init(
        host: String, port: UInt16, identity: SecIdentity,
        expectedPeer: TLSPKIFingerprint, timeoutSeconds: Int,
        keepalive: TLPinnedTLSKeepalivePolicy,
        requiredInterfaceName: String? = nil,
        stopRequested: () -> Bool = { false }
    ) throws {
        viabilityWatch = TLPinnedTLSViabilityWatch(keepalive: keepalive)
        let tls = NWProtocolTLS.Options()
        guard let protocolIdentity = sec_identity_create(identity) else {
            throw TLPinnedTLSError.configuration("the Keychain identity is unusable")
        }
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(
            security,
            { _, trust, complete in
                let trustReference = sec_trust_copy_ref(trust).takeRetainedValue()
                complete(TLPinnedTrust.evaluate(trustReference, expected: expectedPeer))
            },
            queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepalive.idleSeconds
        tcp.keepaliveInterval = keepalive.intervalSeconds
        tcp.keepaliveCount = keepalive.probeCount
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = false
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw TLPinnedTLSError.configuration("invalid TCP port")
        }
        let endpointHost = NWEndpoint.Host(host)
        if let requiredInterfaceName {
            parameters.requiredInterface = try Self.requiredInterface(
                host: host, named: requiredInterfaceName)
        } else if let scopedInterface = try Self.requiredInterface(
            host: host, parsedHost: endpointHost) {
            parameters.requiredInterface = scopedInterface
        }
        connection = NWConnection(
            host: endpointHost, port: endpointPort, using: parameters)

        let ready = DispatchSemaphore(value: 0)
        let result = TLLockedResult<Void>()
        let pending = connection
        // The viability watch is installed with this connection's other
        // handlers, before it starts, and armed in the ready state it
        // belongs to: a path is lost only under a connection that had
        // one, and a handshake that never completes is bounded by the
        // wait below instead.
        connection.viabilityUpdateHandler = { [weak self] viable in
            self?.pathBecame(viable: viable)
        }
        // The state handler stays for the connection's life. Network
        // framework can leave a send in flight on a failed connection
        // until the connection is cancelled, so a failure after the
        // handshake, such as a peer that resets, cancels the connection
        // here: without it, a write could wait out its bound, or for ever
        // without one. The handshake's result is set once,
        // so a later state signals nothing.
        let failure = self.failure
        connection.stateUpdateHandler = { [weak self, weak pending] state in
            switch state {
            case .ready:
                // This handler runs on the connection's queue, which is
                // where the watch it arms runs too.
                self?.viabilityWatchIsArmed = true
                if result.setIfEmpty(.success(())) { ready.signal() }
            case .waiting:
                // A macOS local-network privacy denial parks the
                // connection in .waiting forever; only the current
                // path names the reason.
                if RotorFSLocalNetworkPermission.denies(pending?.currentPath),
                   result.setIfEmpty(.failure(
                    TLPinnedTLSError.localNetworkDenied)) {
                    ready.signal()
                }
            case .failed(let error):
                // Recorded before the cancel that ends the calls in flight.
                failure.withLock { $0 = error }
                self?.cancel()
                if result.setIfEmpty(.failure(error)) { ready.signal() }
            case .cancelled:
                if result.setIfEmpty(.failure(
                    TLPinnedTLSError.connection("cancelled"))) { ready.signal() }
            default:
                break
            }
        }
        connection.start(queue: queue)
        switch TLWaitForPinnedTLSReady(
            ready, timeoutSeconds: timeoutSeconds,
            stopRequested: stopRequested
        ) {
        case .ready:
            break
        case .cancelled:
            connection.cancel()
            throw TLPinnedTLSError.connection("\(host):\(port) cancelled")
        case .timedOut:
            let summary = Self.pathSummary(connection.currentPath)
            connection.cancel()
            throw TLPinnedTLSError.connection(
                "\(host):\(port) timed out (\(summary))")
        }
        let finalResult = result.get()
        guard case .success? = finalResult else {
            connection.cancel()
            if case .failure(let error)? = finalResult {
                if let denial = error as? TLPinnedTLSError,
                   case .localNetworkDenied = denial {
                    throw denial
                }
                throw TLPinnedTLSError.connection(
                    "\(host):\(port): \(error.localizedDescription)")
            }
            throw TLPinnedTLSError.connection("\(host):\(port) did not become ready")
        }
    }

    func read(
        maximumLength: Int = 64 * 1024,
        timeoutSeconds: Int? = nil
    ) throws -> Data? {
        let complete = DispatchSemaphore(value: 0)
        let result = TLLockedResult<Data?>()
        let failure = self.failure
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: maximumLength
        ) { data, _, isComplete, error in
            if let error {
                result.set(.failure(Self.reported(error, failure: failure)))
            } else if let data, !data.isEmpty {
                result.set(.success(data))
            } else if isComplete {
                // A failed connection's cancel ends a pending receive as
                // if the peer had closed: it reports the failure.
                let failed = failure.withLock { $0 }
                result.set(failed.map { .failure($0) } ?? .success(nil))
            } else {
                result.set(.failure(TLPinnedTLSError.transport("empty TLS receive")))
            }
            complete.signal()
        }
        if let timeoutSeconds,
           complete.wait(timeout: .now() + .seconds(timeoutSeconds)) != .success {
            cancel()
            throw TLPinnedTLSError.transport("receive timed out")
        }
        if timeoutSeconds == nil { complete.wait() }
        let finalResult = result.get()
        switch finalResult {
        case .success(let data): return data
        case .failure(let error):
            throw TLPinnedTLSError.transport(error.localizedDescription)
        case nil:
            throw TLPinnedTLSError.transport("receive completed without a result")
        }
    }

    /// Sends `data` and waits until the connection has processed it. A
    /// bound of `timeoutSeconds` ends the wait and cancels the connection,
    /// as a timed-out read does; nil waits as the broker relay's pumps do,
    /// until the connection itself ends. A connection that fails, such as
    /// when the peer resets, ends the wait at once with its failure.
    func write(_ data: Data, timeoutSeconds: Int? = nil) throws {
        guard !data.isEmpty else { return }
        let complete = DispatchSemaphore(value: 0)
        let result = TLLockedResult<Void>()
        let failure = self.failure
        connection.send(content: data, completion: .contentProcessed { error in
            result.set(error.map {
                .failure(Self.reported($0, failure: failure))
            } ?? .success(()))
            complete.signal()
        })
        if let timeoutSeconds,
           complete.wait(timeout: .now() + .seconds(timeoutSeconds)) != .success {
            cancel()
            throw TLPinnedTLSError.transport("send timed out")
        }
        if timeoutSeconds == nil { complete.wait() }
        let finalResult = result.get()
        if case .failure(let error)? = finalResult {
            throw TLPinnedTLSError.transport(error.localizedDescription)
        }
        guard case .success? = finalResult else {
            throw TLPinnedTLSError.transport("send completed without a result")
        }
    }

    /// What a send or receive that ended with `error` reports: the
    /// connection's failure, once it failed. The cancel a failure leads to
    /// ends the calls still in flight with codes of its own, ECANCELED or
    /// ENOTCONN, which would hide the failure behind them. A connection this
    /// side cancelled has no failure recorded, and its calls report what
    /// the cancel ended them with.
    private static func reported(
        _ error: NWError, failure: OSAllocatedUnfairLock<NWError?>
    ) -> NWError {
        failure.withLock { $0 } ?? error
    }

    /// A viability report from Network framework, delivered on the
    /// connection's queue. A report about a connection that has already
    /// been cancelled decides nothing — the loss it would wait out has
    /// happened — so it starts no wait and leaves no timer behind it.
    private func pathBecame(viable: Bool) {
        guard viabilityWatchIsArmed, !isStopped else { return }
        act(on: viabilityWatch.pathBecame(viable: viable))
    }

    /// The watch's decision, carried out on the connection's queue,
    /// where the decision was made.
    private func act(on decision: TLPinnedTLSViabilityWatch.Decision) {
        switch decision {
        case .nothing:
            break
        case .waitForPath(let seconds, let wait):
            queue.asyncAfter(deadline: .now() + .seconds(seconds)) {
                [weak self] in
                guard let self else { return }
                self.act(on: self.viabilityWatch.waitEnded(wait))
            }
        case .lost:
            // Ending the connection fails the read blocked on it the
            // way a keepalive timeout does, and `cancel` holds no lock
            // across the call it makes into Network framework.
            cancel()
        }
    }

    /// Whether this connection has been cancelled, read under the lock
    /// that owns the flag.
    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    func cancel() {
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        stopped = true
        stateLock.unlock()
        connection.cancel()
    }

    deinit { cancel() }
}

extension TLPinnedTLSConnection {
    /// The local link this ready connection runs over, named by the same
    /// rule the route hints are classified by. The interface is the one
    /// holding the connection's own local address: a connected socket is
    /// bound to exactly one, whereas the path's list of available
    /// interfaces is every interface it could have used, and on a Mac
    /// with both Ethernet and Wi-Fi up the first of those is not the one
    /// it took. The connection is retained, and is cancelled only once it
    /// fails or is ended, so a ready connection's path is there to read.
    var linkClass: RotorFSLinkClass {
        guard let path = connection.currentPath else { return .unknown }
        if let name = Self.boundInterfaceName(of: path) {
            let byName = RotorFSLocalLinkClassifier.classify(
                interfaceName: name)
            if byName != .unknown { return byName }
        }
        // With no address to go by, the path's interface types answer
        // only when they name exactly one of the two links; a path that
        // uses both says nothing about which carried this connection.
        let wired = path.usesInterfaceType(.wiredEthernet)
        let wireless = path.usesInterfaceType(.wifi)
        guard wired != wireless else { return .unknown }
        return wired ? .ethernet : .wifi
    }

    /// The interface the connection's local address belongs to: the one
    /// a scoped address names, else the one this Mac holds the address
    /// on.
    private static func boundInterfaceName(of path: NWPath) -> String? {
        guard case .hostPort(let host, _)? = path.localEndpoint else {
            return nil
        }
        switch host {
        case .ipv4(let address):
            return address.interface?.name ??
                RotorFSLocalLinkClassifier.interfaceName(
                    holdingAddress: Array(address.rawValue))
        case .ipv6(let address):
            return address.interface?.name ??
                RotorFSLocalLinkClassifier.interfaceName(
                    holdingAddress: Array(address.rawValue))
        case .name(_, let interface):
            return interface?.name
        @unknown default:
            return nil
        }
    }
}
