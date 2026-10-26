import Darwin
import Dispatch
import Foundation
import Network
import RotorFSCore
import Security

/// A TLS failure: the errno a caller acts on, and the layer's own text when
/// it has one. The text never names the peer's address.
struct RotorFSTLSError: Error, Equatable, CustomStringConvertible {
    let code: Int32
    let message: String

    init(_ code: Int32, _ message: String = "") {
        self.code = code
        self.message = message
    }

    var description: String {
        message.isEmpty ? String(cString: strerror(code)) : message
    }
}

/// The authenticated transport's policy, shared by the listener
/// (`RotorFSTLSListener`), its relay (`RotorFSTLSRelay`) and the channels
/// (`RotorFSTLSChannel`): TLS 1.3 only, mutual authentication with the local
/// identity, the peer's self-signed P-256 leaf validated as its own anchor,
/// and the SPKI pin where one is expected.
enum RotorFSTLS {
    /// One physical accept's whole admission, from accept to a ready,
    /// verified channel.
    static let handshakeTimeoutMilliseconds = 3000
    /// Physical accepts still being admitted or waiting to be taken.
    static let maximumPendingAdmissions = 8
    /// How long accepting pauses after descriptor or buffer pressure.
    static let acceptBackoffMilliseconds = 100
    /// Accepts taken per readable event before the queue serves others.
    static let acceptBatch = 64
    /// The largest peer leaf this layer accepts: a peer proof frame's
    /// certificate capacity, so a frame can carry any leaf a channel reports.
    static let maximumCertificateBytes = Int(TLPeerProofCertificateBytes)
    /// One receive's most bytes.
    static let receiveMaximumBytes = 64 * 1024
    /// The server keeps the network bound of TLPinnedTLSKeepalivePolicy: it
    /// does not know which link a client arrives over, a client that answers
    /// a couple of seconds late over Wi-Fi is not gone, and one that was
    /// unplugged is gone from this side within eleven seconds. A client's
    /// own channel keeps the same bound.
    static let keepalive = TLPinnedTLSKeepalivePolicy.network

    /// A serial queue at the class of the threads that wait on its work. A
    /// queue without a class runs that work at whatever QoS it arrives with.
    static func userInitiatedQueue(_ label: String) -> DispatchQueue {
        DispatchQueue(label: label, qos: .userInitiated)
    }

    /// The parameters of one listener or one connect: TLS 1.3 only, the
    /// local identity presented, a peer certificate required, and the peer's
    /// leaf validated as its own anchor. With `expectedPeer` the leaf's SPKI
    /// fingerprint must equal it; without, any valid leaf is admitted and its
    /// fingerprint is the caller's to authorize.
    static func parameters(
        identity: SecIdentity, expectedPeer: TLSPKIFingerprint?
    ) throws(RotorFSTLSError) -> NWParameters {
        guard let protocolIdentity = sec_identity_create(identity) else {
            throw RotorFSTLSError(EIO, "could not configure TLS 1.3 parameters")
        }
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(
            security,
            { _, trust, complete in
                let reference = sec_trust_copy_ref(trust).takeRetainedValue()
                if let expectedPeer {
                    complete(TLPinnedTrust.evaluate(reference, expected: expectedPeer))
                } else {
                    complete(RotorFSPeerControlTLSLeafTrust.evaluate(reference) != nil)
                }
            },
            userInitiatedQueue("com.dev7a.RotorFS.tls.verify"))
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepalive.idleSeconds
        tcp.keepaliveInterval = keepalive.intervalSeconds
        tcp.keepaliveCount = keepalive.probeCount
        return NWParameters(tls: tls, tcp: tcp)
    }

    /// The errno of a receive or send failure: the POSIX code itself, EPROTO
    /// for a TLS record failure, EIO for anything else.
    static func code(of error: NWError) -> Int32 {
        switch error {
        case .posix(let code): return code.rawValue == 0 ? EIO : code.rawValue
        case .tls: return EPROTO
        default: return EIO
        }
    }

    /// The errno of a handshake that failed: the POSIX code itself, EACCES
    /// for a TLS failure, which is how a refused certificate or pin ends one.
    static func handshakeCode(of error: NWError) -> Int32 {
        if case .tls = error { return EACCES }
        return code(of: error)
    }

    /// What the accept loop does after accept(2) failed.
    enum AcceptFailure: Equatable {
        /// A signal or an aborted pending connection: accept again now.
        case retry
        /// Descriptor or buffer pressure: stop accepting for the backoff,
        /// then accept again. The listener stays.
        case backOff
        /// Nothing is pending.
        case drained
        /// The listening socket is broken: retire the listener.
        case retire
    }

    static func acceptFailure(_ code: Int32) -> AcceptFailure {
        switch code {
        case EINTR, ECONNABORTED: return .retry
        case EMFILE, ENFILE, ENOBUFS, ENOMEM: return .backOff
        case EAGAIN, EWOULDBLOCK: return .drained
        default: return .retire
        }
    }

    /// One socket option a relay socket is given.
    struct SocketOption: Equatable {
        let level: Int32
        let name: Int32
        let value: Int32
    }

    /// The options of a relay's sockets. Both carry no SIGPIPE and no Nagle
    /// delay. The physical socket keeps the kernel's own buffer sizing,
    /// retransmission and persist deadlines (a user-sized buffer turns
    /// Darwin's autotuning off), and the keepalive bound; the private
    /// loopback socket gets 1 MiB buffers each way.
    static func relaySocketOptions(physical: Bool) -> [SocketOption] {
        var options = [
            SocketOption(level: SOL_SOCKET, name: SO_NOSIGPIPE, value: 1),
            SocketOption(level: IPPROTO_TCP, name: TCP_NODELAY, value: 1),
        ]
        if physical {
            options += [
                SocketOption(level: SOL_SOCKET, name: SO_KEEPALIVE, value: 1),
                SocketOption(
                    level: IPPROTO_TCP, name: TCP_KEEPALIVE,
                    value: Int32(keepalive.idleSeconds)),
                SocketOption(
                    level: IPPROTO_TCP, name: TCP_KEEPINTVL,
                    value: Int32(keepalive.intervalSeconds)),
                SocketOption(
                    level: IPPROTO_TCP, name: TCP_KEEPCNT,
                    value: Int32(keepalive.probeCount)),
            ]
        } else {
            options += [
                SocketOption(level: SOL_SOCKET, name: SO_SNDBUF, value: 1024 * 1024),
                SocketOption(level: SOL_SOCKET, name: SO_RCVBUF, value: 1024 * 1024),
            ]
        }
        return options
    }

    /// Makes `descriptor` a nonblocking, close-on-exec relay socket with its
    /// options: 0 or the errno of the step that failed.
    static func configureRelaySocket(_ descriptor: Int32, physical: Bool) -> Int32 {
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { return errno }
        for option in relaySocketOptions(physical: physical) {
            var value = option.value
            guard setsockopt(
                descriptor, option.level, option.name, &value,
                socklen_t(MemoryLayout<Int32>.size)) == 0 else { return errno }
        }
        return 0
    }

    /// The listening socket: nonblocking, close-on-exec, reusable, bound to
    /// `address` and `port` (0 for any) with the kernel's largest backlog.
    /// The IPv4 wildcard listens dual-stack on the IPv6 wildcard; any other
    /// IPv6 address listens on IPv6 alone. Returns the descriptor and the
    /// bound port.
    static func listeningSocket(
        address: String, port: UInt16
    ) throws(RotorFSTLSError) -> (descriptor: Int32, port: UInt16) {
        let wildcard = address == "0.0.0.0"
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_PASSIVE
        hints.ai_family = wildcard ? AF_INET6 : AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(wildcard ? "::" : address, String(port), &hints, &result) == 0,
              let entry = result else {
            throw bindFailure(EADDRNOTAVAIL)
        }
        defer { freeaddrinfo(result) }
        let family = entry.pointee.ai_family
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw bindFailure(errno) }
        var one: Int32 = 1
        var v6Only: Int32 = wildcard ? 0 : 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &one, size) == 0,
              family != AF_INET6 ||
                setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, size) == 0,
              bind(descriptor, entry.pointee.ai_addr, entry.pointee.ai_addrlen) == 0,
              listen(descriptor, SOMAXCONN) == 0 else {
            let code = errno
            close(descriptor)
            throw bindFailure(code)
        }
        guard let local = localAddress(of: descriptor) else {
            let code = errno
            close(descriptor)
            throw bindFailure(code)
        }
        return (descriptor, Self.port(of: local))
    }

    private static func bindFailure(_ code: Int32) -> RotorFSTLSError {
        RotorFSTLSError(code, "could not bind TLS listener: \(String(cString: strerror(code)))")
    }

    /// The socket's own local address, or nil with errno set.
    static func localAddress(of descriptor: Int32) -> sockaddr_storage? {
        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        return named == 0 ? local : nil
    }

    /// The port of an IPv4 or IPv6 socket address, in host order.
    static func port(of address: sockaddr_storage) -> UInt16 {
        var copy = address
        return withUnsafePointer(to: &copy) { pointer in
            if Int32(address.ss_family) == AF_INET {
                return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            }
            return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                UInt16(bigEndian: $0.pointee.sin6_port)
            }
        }
    }

    /// An accepted socket's local address as the link it names: an IPv4
    /// address the dual-stack wildcard reports as IPv4-mapped IPv6 becomes
    /// the IPv4 address it maps.
    static func normalizedAddress(_ address: sockaddr_storage) -> sockaddr_storage {
        guard Int32(address.ss_family) == AF_INET6 else { return address }
        var copy = address
        let v6 = withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        }
        let bytes = withUnsafeBytes(of: v6.sin6_addr) { Array($0) }
        guard bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff
        else { return address }
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = v6.sin6_port
        withUnsafeMutableBytes(of: &v4.sin_addr) { $0.copyBytes(from: bytes[12..<16]) }
        var result = sockaddr_storage()
        withUnsafeMutableBytes(of: &result) { storage in
            withUnsafeBytes(of: v4) { storage.copyMemory(from: $0) }
        }
        return result
    }

    /// The local interface an accepted connection arrived over, from its
    /// socket's own local address: a scoped IPv6 address names its scope's
    /// interface, and any other address the interface that holds it. Nil
    /// where no interface does.
    static func interfaceName(ofLocalAddress address: sockaddr_storage) -> String? {
        var copy = address
        switch Int32(address.ss_family) {
        case AF_INET:
            let bytes = withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
                }
            }
            return RotorFSLocalLinkClassifier.interfaceName(holdingAddress: bytes)
        case AF_INET6:
            let (scope, bytes) = withUnsafePointer(to: &copy) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    ($0.pointee.sin6_scope_id,
                     withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) })
                }
            }
            guard scope != 0 else {
                return RotorFSLocalLinkClassifier.interfaceName(holdingAddress: bytes)
            }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            guard if_indextoname(scope, &name) != nil else { return nil }
            return String(cString: name)
        default:
            return nil
        }
    }

    /// The peer's verified leaf as the connection's TLS metadata holds it:
    /// its SPKI fingerprint and its DER, or nil when there is none, it is not
    /// a P-256 leaf, or its DER is empty or larger than this layer accepts.
    static func peerIdentity(
        of connection: NWConnection
    ) -> (fingerprint: TLSPKIFingerprint, certificate: Data)? {
        guard let metadata = connection.metadata(
            definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var leaf: SecCertificate?
        let accessed = sec_protocol_metadata_access_peer_certificate_chain(
            metadata.securityProtocolMetadata
        ) { certificate in
            if leaf == nil { leaf = sec_certificate_copy_ref(certificate).takeRetainedValue() }
        }
        guard accessed, let leaf,
              let fingerprint = try? TLSPKIFingerprint.certificateFingerprint(leaf) else {
            return nil
        }
        let certificate = SecCertificateCopyData(leaf) as Data
        guard !certificate.isEmpty, certificate.count <= maximumCertificateBytes else {
            return nil
        }
        return (fingerprint, certificate)
    }
}
