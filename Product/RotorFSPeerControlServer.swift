import Darwin
import Foundation
import Network
import Security
import Synchronization
import SystemConfiguration

enum RotorFSPeerControlServerError: LocalizedError {
    case configuration(String)
    case ingress(String)
    case listener(String)
    case transport(String)
    case unauthorized(String)
    /// An interface the inventory read that names no interface any more:
    /// the cable or the network left between the inventory and the bind.
    /// Its own case, because it is the one construction failure a listener
    /// is allowed to keep to itself; every other one is the set's.
    case interfaceScope(String)

    var errorDescription: String? {
        switch self {
        case .configuration(let detail):
            return "Peer-control server configuration failed: \(detail)"
        case .interfaceScope(let interfaceName):
            return "Peer-control server configuration failed: " +
                "the interface \(interfaceName) has no scope to announce on"
        case .ingress(let detail):
            return "Peer-control ingress was rejected: \(detail)"
        case .listener(let detail):
            return "Peer-control listener failed: \(detail)"
        case .transport(let detail):
            return "Peer-control transport failed: \(detail)"
        case .unauthorized(let detail):
            return "Peer-control authorization failed: \(detail)"
        }
    }
}

/// The local Mac's model code, `hw.model` ("Mac15,14"): the one pre-trust
/// disclosure the cards turn into the Mac's picture. A model code names
/// one model and its chip, which every Mac of that model shares; it is no
/// per-device identifier.
enum RotorFSHardwareModel {
    static func current() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0,
              size > 0, size <= 256 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        return bounded(String(cString: buffer))
    }

    /// The wire bound, one trimmed line of at most 64 UTF-8 bytes, else
    /// nil: the store's rule, which mirrors the codec's.
    static func bounded(_ value: String) -> String? {
        TLProductStore.validatedHardwareModel(value)
    }
}

struct RotorFSPeerControlServerMetadata: Equatable, Sendable {
    let discoveryID: UUID
    let displayName: String
    let hostName: String
    let identityFingerprint: String
    let hardwareModel: String?

    init(
        displayName: String, hostName: String,
        identityFingerprint: String, hardwareModel: String? = nil
    ) throws {
        let cleanName = Self.boundedUTF8(
            displayName.components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces),
            maximum: 200)
        let cleanHost = Self.boundedUTF8(
            hostName.trimmingCharacters(in: .whitespacesAndNewlines),
            maximum: RotorFSPeerControlConstants.maximumHostBytes)
        guard !cleanName.isEmpty, !cleanHost.isEmpty,
              let discoveryID = RotorFSPeerControlConstants.discoveryID(
                fingerprint: identityFingerprint) else {
            throw RotorFSPeerControlServerError.configuration(
                "the local name, host, or SPKI fingerprint is invalid")
        }
        self.discoveryID = discoveryID
        self.displayName = cleanName
        self.hostName = cleanHost
        self.identityFingerprint = identityFingerprint
        self.hardwareModel = hardwareModel.flatMap(
            RotorFSHardwareModel.bounded)
    }

    var description: RotorFSPeerControlDescription {
        RotorFSPeerControlDescription(
            discoveryID: discoveryID, displayName: displayName,
            hostName: hostName, identityFingerprint: identityFingerprint,
            controlPort: RotorFSPeerControlConstants.controlPort,
            protocolVersion: RotorFSPeerControlConstants.version,
            hardwareModel: hardwareModel)
    }

    /// The name a pairing listener announces under: the bridge's fixed
    /// one, or the discovery ID and the port's interface.
    func serviceName(interfaceName: String) -> String {
        if interfaceName == RotorFSPeerControlConstants.bridgeInterface {
            return RotorFSPeerControlConstants.physicalServiceName(
                discoveryID: discoveryID)
        }
        let prefix = "rfs-\(discoveryID.uuidString.lowercased())-"
        return prefix + Self.boundedUTF8(
            interfaceName, maximum: 63 - prefix.utf8.count)
    }

    private static func boundedUTF8(
        _ value: String, maximum: Int
    ) -> String {
        var result = ""
        for character in value {
            let candidate = result + String(character)
            if candidate.utf8.count > maximum { break }
            result = candidate
        }
        return result
    }
}

/// A reading in which the Thunderbolt ports could not be read, carrying
/// every other interface it did read. An unreadable board is no evidence
/// about any port, so the listener set keeps the standalone listeners it
/// has and refreshes the rest, rather than dropping the ports for a pass
/// or, while the board stays unreadable, never listening at all.
struct RotorFSPeerControlThunderboltUnreadable: Error {
    let interfaces: [RotorFSPeerControlInterfaceBinding]
}

struct RotorFSPeerControlInterfaceBinding: Equatable, Hashable, Sendable {
    let interfaceName: String
    let localAddress: String
    let linkLayerAddresses: [String]
    let standaloneInterface: RotorFSThunderboltInterfaceEvidence?

    init(
        interfaceName: String, localAddress: String,
        linkLayerAddresses: [String] = [],
        standaloneInterface: RotorFSThunderboltInterfaceEvidence? = nil
    ) {
        self.interfaceName = interfaceName
        self.localAddress = localAddress
        self.standaloneInterface = standaloneInterface
        self.linkLayerAddresses = Array(Set(linkLayerAddresses.compactMap(
            RotorFSPeerLinkLayerAddress.canonical))).sorted()
    }

    /// Whether a Mac that is not trusted yet may pair here: the Thunderbolt
    /// Bridge and a verified standalone Thunderbolt port, the interfaces
    /// the access policy admits an unpinned certificate on. Every other
    /// interface is Ethernet or Wi-Fi to peer control.
    var admitsPairing: Bool {
        interfaceName == RotorFSPeerControlConstants.bridgeInterface ||
            standaloneInterface != nil
    }
}

struct RotorFSPeerControlListenerConfiguration: Equatable, Sendable {
    let interfaceName: String
    let localAddress: String
    let port: UInt16
    let allowLocalEndpointReuse: Bool
    let minimumTLSVersion: String
    let maximumTLSVersion: String
    let requiresPeerCertificate: Bool
    let serviceType: String
    let serviceDomain: String
    let serviceName: String
    let txtRecord: [String: String]
    let standaloneInterface: RotorFSThunderboltInterfaceEvidence?

    /// Every record carries `v` and the contact tag, `n` and `t`, and that
    /// is all an Ethernet or Wi-Fi record carries, under a name made of
    /// the nonce: a trusted peer knows this Mac by the tag, and nothing
    /// else in the record says which Mac it is. A pairing listener adds
    /// what a Mac that is not trusted yet reads before it pairs, under the
    /// name the scan looks for: `id`, `name` and `fp`, `ll` when the Mac
    /// can read its link's hardware addresses, and `model` when it knows
    /// its model code. The parser accepts at most 16 keys.
    init(
        interface: RotorFSPeerControlInterfaceBinding,
        metadata: RotorFSPeerControlServerMetadata,
        contact: RotorFSPeerContactTag
    ) {
        self.interfaceName = interface.interfaceName
        self.localAddress = interface.localAddress
        self.standaloneInterface = interface.standaloneInterface
        self.port = RotorFSPeerControlConstants.controlPort
        self.allowLocalEndpointReuse = true
        self.minimumTLSVersion = "1.3"
        self.maximumTLSVersion = "1.3"
        self.requiresPeerCertificate = true
        self.serviceType = RotorFSPeerControlConstants.serviceType
        self.serviceDomain = RotorFSPeerControlConstants.serviceDomain
        var txtRecord = [
            "v": String(RotorFSPeerControlConstants.version),
            "n": contact.nonce,
            "t": contact.tag,
        ]
        guard interface.admitsPairing else {
            self.serviceName = "rfs-\(contact.nonce)"
            self.txtRecord = txtRecord
            return
        }
        self.serviceName = metadata.serviceName(
            interfaceName: interface.interfaceName)
        txtRecord["id"] = metadata.discoveryID.uuidString.lowercased()
        txtRecord["name"] = metadata.displayName
        txtRecord["fp"] = metadata.identityFingerprint
        if !interface.linkLayerAddresses.isEmpty {
            txtRecord["ll"] = interface.linkLayerAddresses
                .joined(separator: ",")
        }
        if let hardwareModel = metadata.hardwareModel {
            txtRecord["model"] = hardwareModel
        }
        self.txtRecord = txtRecord
    }

    var requiredLocalEndpoint: NWEndpoint? {
        guard let port = NWEndpoint.Port(rawValue: self.port) else { return nil }
        let host = NWEndpoint.Host(localAddress)
        switch host {
        case .ipv4, .ipv6:
            return .hostPort(host: host, port: port)
        case .name:
            return nil
        @unknown default:
            return nil
        }
    }

    /// The one interface this listener's announcement belongs on: the one
    /// whose address it binds. A listener bound to an address alone is
    /// still announced on every interface the Mac has, which would carry a
    /// Thunderbolt record and the identity it discloses before trust onto
    /// Ethernet and Wi-Fi, put both of a Mac's ports on each of its cables,
    /// and announce one network's record on every other network. A scoped
    /// address keeps the zone it names; any other address takes its own
    /// interface's. Nil where that interface has gone, or the address is
    /// not numeric.
    var requiredInterface: NWInterface? {
        let scoped = localAddress.contains("%")
            ? localAddress : "\(localAddress)%\(interfaceName)"
        switch NWEndpoint.Host(scoped) {
        case .ipv4(let address): return address.interface
        case .ipv6(let address): return address.interface
        default: return nil
        }
    }
}

struct RotorFSPeerControlIngressRoute: Equatable, Sendable {
    let operation: RotorFSPeerControlOperation
    let trustID: UUID?
}

enum RotorFSPeerControlIngressPreflight {
    static func route(from payload: Data) throws -> RotorFSPeerControlIngressRoute {
        guard !payload.isEmpty,
              payload.count <= RotorFSPeerControlConstants.maximumFrameBytes else {
            throw RotorFSPeerControlServerError.ingress(
                "the bounded frame payload is empty or too large")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(
                with: payload, options: [.fragmentsAllowed])
        } catch {
            throw RotorFSPeerControlServerError.ingress(
                "the routing envelope is malformed JSON")
        }
        guard let envelope = object as? [String: Any],
              let version = envelope["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == Double(version.intValue),
              version.intValue == Int(RotorFSPeerControlConstants.version),
              let requestID = envelope["requestID"] as? String,
              UUID(uuidString: requestID) != nil,
              let message = envelope["message"] as? [String: Any],
              message["direction"] as? String ==
                RotorFSPeerControlDirection.request.rawValue,
              let operationValue = message["operation"] as? String,
              let operation = RotorFSPeerControlOperation(
                rawValue: operationValue),
              let body = message["body"] as? [String: Any] else {
            throw RotorFSPeerControlServerError.ingress(
                "the routing envelope header is invalid")
        }
        let trustID: UUID?
        switch operation {
        case .describe:
            trustID = nil
        case .catalog:
            trustID = try optionalUUID(body["trustID"], label: "catalog trust ID")
        case .prepare:
            trustID = try requiredUUID(
                body["proposedTrustID"], label: "proposed trust ID")
        case .commit, .status, .resolve:
            guard let reference = body["reference"] as? [String: Any] else {
                if operation == .status || operation == .resolve {
                    trustID = try requiredUUID(
                        body["trustID"], label: "transaction trust ID")
                    break
                }
                throw RotorFSPeerControlServerError.ingress(
                    "the transaction reference is missing")
            }
            trustID = try requiredUUID(
                reference["trustID"], label: "transaction trust ID")
        case .revoke, .revokeAck:
            trustID = try requiredUUID(
                body["trustID"], label: "revocation trust ID")
        }
        return RotorFSPeerControlIngressRoute(
            operation: operation, trustID: trustID)
    }

    static func route(
        from message: RotorFSPeerControlMessage
    ) -> RotorFSPeerControlIngressRoute {
        let trustID: UUID?
        switch message {
        case .describeRequest:
            trustID = nil
        case .catalogRequest(let value):
            trustID = value.trustID
        case .prepareRequest(let value):
            trustID = value.proposedTrustID
        case .commitRequest(let value):
            trustID = value.reference.trustID
        case .statusRequest(let value), .resolveRequest(let value):
            trustID = value.trustID
        case .revokeRequest(let value):
            trustID = value.trustID
        case .revokeAckRequest(let value):
            trustID = value.trustID
        default:
            trustID = nil
        }
        return RotorFSPeerControlIngressRoute(
            operation: message.operation, trustID: trustID)
    }

    private static func optionalUUID(
        _ value: Any?, label: String
    ) throws -> UUID? {
        guard let value, !(value is NSNull) else { return nil }
        return try requiredUUID(value, label: label)
    }

    private static func requiredUUID(
        _ value: Any?, label: String
    ) throws -> UUID {
        guard let text = value as? String,
              let value = UUID(uuidString: text),
              value != zeroUUID else {
            throw RotorFSPeerControlServerError.ingress(
                "the \(label) is not a nonzero UUID")
        }
        return value
    }

    private static let zeroUUID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000000")!
}

struct RotorFSPeerControlServerAccessPolicy: Sendable {
    let peerTrust: @Sendable (
        UUID?, String
    ) throws -> RotorFSTrustedPeer?
    var standalonePairingAllowed: @Sendable (RotorFSPeerAuthenticatedContext) -> Bool = { _ in false }
    /// Whether any peer could be admitted off the cable: whether this Mac
    /// holds a trust peer control may still have to reach over Ethernet or
    /// Wi-Fi. Without one, no listener runs there, so nothing is announced
    /// and nothing answers.
    var admitsPeersOffCable: @Sendable () -> Bool = { false }

    func permitsTLS(
        fingerprint: String, interfaceName: String,
        standaloneListener: Bool = false
    ) -> Bool {
        if interfaceName == RotorFSPeerControlConstants.bridgeInterface ||
            standaloneListener {
            return true
        }
        guard let peer = try? peerTrust(nil, fingerprint) else { return false }
        return peer.state == .activePendingConfirmation ||
            peer.state == .active || peer.state == .revoking ||
            peer.state == .revoked
    }

    /// Throws on rejection; returns whether this request has physical pairing
    /// authority, rather than only the permission of its saved trust epoch.
    @discardableResult
    func authorize(
        _ route: RotorFSPeerControlIngressRoute,
        context: RotorFSPeerAuthenticatedContext
    ) throws -> Bool {
        if context.interfaceName ==
            RotorFSPeerControlConstants.bridgeInterface ||
            standalonePairingAllowed(context) {
            return true
        }
        if route.operation == .describe {
            guard let peer = try peerTrust(nil, context.fingerprint),
                  peer.fingerprint == context.fingerprint,
                  peer.state == .active else {
                throw RotorFSPeerControlServerError.unauthorized(
                    "describe is restricted to an active pinned peer off bridge0")
            }
            return false
        }
        guard let trustID = route.trustID,
              let peer = try peerTrust(trustID, context.fingerprint),
              peer.id == trustID,
              peer.fingerprint == context.fingerprint else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the request has no exact pinned trust epoch")
        }
        let allowed: Bool
        switch route.operation {
        case .describe:
            allowed = false
        case .catalog:
            allowed = peer.state == .active
        case .prepare, .commit:
            allowed = false
        case .status, .resolve:
            allowed = peer.state == .activePendingConfirmation ||
                peer.state == .active
        case .revoke:
            allowed = peer.state == .active || peer.state == .revoking ||
                peer.state == .revoked
        case .revokeAck:
            allowed = peer.state == .revoking || peer.state == .revoked
        }
        guard allowed else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the exact trust epoch state does not allow this operation")
        }
        return false
    }
}

private struct RotorFSPeerControlRawFrameDecoder: Sendable {
    private static let maximumBufferedBytes =
        RotorFSPeerControlConstants.maximumFrameBytes + 4 + 64 * 1024
    private var buffer = Data()

    mutating func append(_ bytes: Data) throws -> [Data] {
        guard bytes.count <= Self.maximumBufferedBytes else {
            throw RotorFSPeerControlContractError.frameTooLarge(bytes.count)
        }
        buffer.append(bytes)
        guard buffer.count <= Self.maximumBufferedBytes else {
            buffer.removeAll(keepingCapacity: false)
            throw RotorFSPeerControlContractError.frameTooLarge(
                Self.maximumBufferedBytes + 1)
        }
        var payloads = [Data]()
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(UInt32(0)) {
                ($0 << 8) | UInt32($1)
            }
            guard length != 0 else {
                buffer.removeAll(keepingCapacity: false)
                throw RotorFSPeerControlContractError.emptyFrame
            }
            guard length <= RotorFSPeerControlConstants.maximumFrameBytes else {
                buffer.removeAll(keepingCapacity: false)
                throw RotorFSPeerControlContractError.frameTooLarge(Int(length))
            }
            let count = Int(length) + 4
            guard buffer.count >= count else { break }
            let frameStart = buffer.startIndex
            let payloadStart = buffer.index(frameStart, offsetBy: 4)
            let frameEnd = buffer.index(frameStart, offsetBy: count)
            payloads.append(Data(buffer[payloadStart..<frameEnd]))
            buffer.removeSubrange(frameStart..<frameEnd)
        }
        return payloads
    }
}

final class RotorFSPeerControlIngressSession {
    typealias Decode = @Sendable (
        Data
    ) throws -> RotorFSPeerControlEnvelope

    private let channel: RotorFSPeerAuthenticatedControlChannel
    private let handler: RotorFSPeerControlServiceHandler
    private let accessPolicy: RotorFSPeerControlServerAccessPolicy
    private let decode: Decode
    private var decoder = RotorFSPeerControlRawFrameDecoder()
    private var servedFrames = 0

    init(
        channel: RotorFSPeerAuthenticatedControlChannel,
        handler: RotorFSPeerControlServiceHandler,
        accessPolicy: RotorFSPeerControlServerAccessPolicy,
        decode: @escaping Decode = {
            try RotorFSPeerControlCodec.decodePayload($0)
        }
    ) {
        self.channel = channel
        self.handler = handler
        self.accessPolicy = accessPolicy
        self.decode = decode
    }

    deinit { channel.cancel() }

    @discardableResult
    func serveNext(timeoutSeconds: Int = 30) throws -> Bool {
        guard let bytes = try channel.read(
            maximumLength: RotorFSPeerControlConstants.maximumFrameBytes + 4,
            timeoutSeconds: max(1, min(timeoutSeconds, 30))) else {
            return false
        }
        for payload in try decoder.append(bytes) {
            guard servedFrames <
                    RotorFSPeerControlConstants.maximumRequestsPerSession else {
                throw RotorFSPeerControlServerError.ingress(
                    "the TLS session exceeded \(RotorFSPeerControlConstants.maximumRequestsPerSession) requests")
            }
            servedFrames += 1
            let route = try RotorFSPeerControlIngressPreflight.route(
                from: payload)
            let context = channel.authenticatedContext
            let physicalPairingAllowed = try accessPolicy.authorize(
                route, context: context)
            let request = try decode(payload)
            guard request.message.direction == .request,
                  RotorFSPeerControlIngressPreflight.route(
                    from: request.message) == route else {
                throw RotorFSPeerControlServerError.ingress(
                    "the decoded request does not match its routing preflight")
            }
            // Share this request's fresh physical admission with the decoded
            // handler. The next frame rechecks topology, even on the same TLS
            // connection; responder proof binding also keeps its live check.
            var requestHandlers = handler.handlers
            requestHandlers.standalonePairingAllowed = {
                $0 == context && physicalPairingAllowed
            }
            let response = RotorFSPeerControlServiceHandler(
                handlers: requestHandlers).response(
                to: request, context: context,
                beforeCommit: channel.requestCancellationCheck())
            try channel.write(try RotorFSPeerControlCodec.encode(response))
        }
        return true
    }
}

/// Whether the DNS-SD record a listener announces is out. macOS reports
/// a listener ready as soon as its socket listens, and a registration
/// that Local Network privacy refused only in its own log: the listener
/// stays ready, announces nothing, and is not registered again when the
/// permission comes back. The record itself is the only evidence.
enum RotorFSPeerControlListenerAnnouncement: Equatable, Sendable {
    /// The listener is not ready yet, or its registration has not had
    /// `RotorFSPeerControlAnnouncementCheck.registrationGraceNanoseconds`.
    case pending
    /// The record is out, or the listener announces none.
    case announced
    /// The listener is ready and its record is not out.
    case missing
}

protocol RotorFSPeerControlServerListening: AnyObject {
    func start()
    func cancel()
    var announcement: RotorFSPeerControlListenerAnnouncement { get }
}

/// How the server looks after a listener whose record is not out. Times
/// are uptime nanoseconds.
enum RotorFSPeerControlAnnouncementCheck {
    /// How long a ready listener's registration is given before its
    /// record counts as missing.
    static let registrationGraceNanoseconds: UInt64 = 3_000_000_000
    /// How often the permission is asked about while a record is missing
    /// and a refusal explains it, or a listener was just started again.
    static let waitingIntervalNanoseconds: UInt64 = 3_000_000_000
    /// How long a refusal is asked about that often, and how often it is
    /// asked about after that: a person who is turning the permission on
    /// is answered in seconds, and a Mac left refusing is asked less.
    static let standingRefusalAfterNanoseconds: UInt64 = 60_000_000_000
    static let standingRefusalIntervalNanoseconds: UInt64 = 10_000_000_000
    /// How often a record that is missing while macOS allows the local
    /// network gets a new listener for its interface.
    static let unexplainedIntervalNanoseconds: UInt64 = 60_000_000_000
}

private struct RotorFSPeerControlServerListenerEntry {
    let binding: RotorFSPeerControlInterfaceBinding
    let generation: UUID
    let value: RotorFSPeerControlServerListening
    /// The Local Network refusal was reported for this listener and not
    /// yet taken back.
    var awaitsLocalNetwork = false
}

private struct RotorFSPeerControlServerListenerFailure: Sendable {
    let interfaceName: String
    let generation: UUID
}

struct RotorFSPeerControlAcceptedChannel: @unchecked Sendable {
    let value: RotorFSPeerAuthenticatedControlChannel
}

/// Where the peer-control server reports what it cannot return: its
/// diagnostics, and the one condition that never ends the server on its
/// own, a denied Local Network permission. A listener that reported the
/// denial reports once more when it stops waiting, because macOS allowed
/// RotorFS or because the listener was taken down. Both reports carry the
/// interface's name and an identifier of the one listener that waits: a
/// listener replaced on the same interface is another listener, so the
/// old one's last report cannot take back the new one's denial. The
/// server reports the same pair for a listener that is ready and whose
/// record the denial keeps back, under an identifier of its own.
struct RotorFSPeerControlServerSink: Sendable {
    let diagnostic: @Sendable (String) -> Void
    let localNetworkPermissionRequired: @Sendable (String, UUID) -> Void
    let localNetworkPermissionRestored: @Sendable (String, UUID) -> Void
}

struct RotorFSPeerControlServerSystem: @unchecked Sendable {
    let interfaces: @Sendable () throws -> [
        RotorFSPeerControlInterfaceBinding
    ]
    let makeListener: @Sendable (
        RotorFSPeerControlListenerConfiguration,
        @escaping @Sendable (RotorFSPeerControlAcceptedChannel) -> Void,
        @escaping @Sendable (String) -> Void
    ) throws -> RotorFSPeerControlServerListening
    /// Whether macOS refuses this process the local network right now,
    /// asked about the named interface, or nil where that interface gives
    /// no answer, as one that has gone. It is asked only while a
    /// listener's record is missing.
    var localNetworkDenied: @Sendable (String) -> Bool? = { _ in false }
    /// The two reports of `RotorFSPeerControlServerSink` for a listener
    /// whose record a denial keeps back.
    var localNetworkPermissionRequired: @Sendable (String, UUID) -> Void =
        { _, _ in }
    var localNetworkPermissionRestored: @Sendable (String, UUID) -> Void =
        { _, _ in }
}

private final class RotorFSPeerControlLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    func get() -> Value {
        withLock { $0 }
    }
}

private final class RotorFSPeerControlSessionLimiter: @unchecked Sendable {
    private let state = RotorFSPeerControlLockedValue(0)
    private let maximum: Int

    init(maximum: Int) { self.maximum = maximum }

    func acquire() -> Bool {
        state.withLock { count in
            guard count < maximum else { return false }
            count += 1
            return true
        }
    }

    func release() {
        state.withLock { count in count = max(0, count - 1) }
    }
}

/// When the peer-control server reads its interfaces again. A change
/// SystemConfiguration reports is read at once and again two and six
/// seconds later, because a Thunderbolt port's RDMA device can become
/// active after the link that carries it, and nothing reports that. With
/// no report, the interfaces are read every `interval` anyway, for a
/// change the system did not report. Times are uptime nanoseconds.
struct RotorFSPeerControlListenerRefreshSchedule: Sendable {
    /// How long after a reported change the interfaces are read again.
    static let followUpDelays: [UInt64] = [2_000_000_000, 6_000_000_000]
    /// The fallback where changes are reported. It also bounds how long
    /// a transient unreadable reading — an RDMA enumeration that timed
    /// out, a bridge that could not be read — keeps the standalone
    /// listeners down, since nothing reports its recovery; a pass without
    /// `ifconfig -a` is cheap enough to run this often.
    static let observedInterval: UInt64 = 10_000_000_000
    /// The only reading where they cannot be.
    static let polledInterval: UInt64 = 5_000_000_000

    let interval: UInt64
    /// The refreshes a reported change asked for that have not run yet.
    private(set) var followUps: [UInt64] = []
    private(set) var fallback: UInt64

    init(interval: UInt64, now: UInt64) {
        self.interval = interval
        fallback = now + interval
    }

    var nextRefresh: UInt64 { min(followUps.first ?? .max, fallback) }

    func isDue(at now: UInt64) -> Bool { nextRefresh <= now }

    /// A later change starts its own follow-ups in place of the earlier
    /// ones, which it would repeat.
    mutating func interfacesChanged(at now: UInt64) {
        followUps = [now] + Self.followUpDelays.map { now + $0 }
    }

    mutating func refreshed(at now: UInt64) {
        followUps.removeAll { $0 <= now }
        fallback = now + interval
    }

    /// How soon a pass that could not read the interfaces is tried again:
    /// nothing reports the recovery of a board that timed out or a bridge
    /// that could not be read.
    static let retryDelay: UInt64 = 1_000_000_000

    /// A server that has just started reads again two and six seconds
    /// later, as after a reported change: at login a Thunderbolt port's
    /// RDMA device often becomes active a few seconds after the Agent
    /// starts, and nothing reports it.
    mutating func started(at now: UInt64) {
        followUps = Self.followUpDelays.map { now + $0 }
    }

    /// A pass that failed is read again after `retryDelay`, ahead of any
    /// later follow-up it would otherwise wait for.
    mutating func refreshFailed(at now: UInt64) {
        let retry = now + Self.retryDelay
        followUps = ([retry] + followUps.filter { $0 > retry }).sorted()
    }
}

/// SystemConfiguration's report that an interface appeared or left, or
/// that one's link, IPv4 or IPv6 state changed, delivered on a queue of
/// its own. The store watches `State:/Network/Interface` and the `Link`,
/// `IPv6` and `IPv4` entities of every interface under it.
final class RotorFSPeerControlInterfaceChanges {
    /// The interface names whose Link, IPv4 and IPv6 state is watched.
    static let watchedInterfaceRegex = "(en|bridge)[0-9]+"

    private let store: SCDynamicStore
    private let queue = DispatchQueue(
        label: "com.dev7a.RotorFS.peer-control.interface-changes")

    /// Nil where the store cannot be created or watched, which a sandbox
    /// may refuse. `changed` receives the interfaces the report names; a
    /// report that only the interface list changed names none.
    init?(changed: @escaping @Sendable (Set<String>) -> Void) {
        let handler = RotorFSPeerControlInterfaceChangeHandler(changed)
        // The store retains the handler for as long as it lives, so a
        // report delivered while it is being torn down still has one.
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                UnsafeRawPointer(
                    Unmanaged<RotorFSPeerControlInterfaceChangeHandler>
                        .fromOpaque(info).retain().toOpaque())
            },
            release: { info in
                Unmanaged<RotorFSPeerControlInterfaceChangeHandler>
                    .fromOpaque(info).release()
            },
            copyDescription: nil)
        // The handler is passed unretained, so it is kept alive until the
        // store has taken its own reference through `retain`.
        guard let store = withExtendedLifetime(handler, {
            SCDynamicStoreCreate(
                nil, "com.dev7a.RotorFS.peer-control" as CFString,
                { _, keys, info in
                    guard let info else { return }
                    let names = RotorFSPeerControlInterfaceChanges
                        .interfaceNames(in: keys as NSArray as? [String] ?? [])
                    Unmanaged<RotorFSPeerControlInterfaceChangeHandler>
                        .fromOpaque(info).takeUnretainedValue().changed(names)
                }, &context)
        }) else { return nil }
        let keys = [SCDynamicStoreKeyCreateNetworkInterface(
            nil, kSCDynamicStoreDomainState)] as CFArray
        // Only the interfaces RotorFS can listen on: Ethernet-class ports,
        // Thunderbolt included, and bridges. AWDL and low-latency WLAN
        // (`awdl0`, `llw0`) change state constantly and carry no route.
        let patterns = [kSCEntNetLink, kSCEntNetIPv6, kSCEntNetIPv4].map {
            SCDynamicStoreKeyCreateNetworkInterfaceEntity(
                nil, kSCDynamicStoreDomainState,
                Self.watchedInterfaceRegex as CFString, $0)
        } as CFArray
        guard SCDynamicStoreSetNotificationKeys(store, keys, patterns),
              SCDynamicStoreSetDispatchQueue(store, queue) else { return nil }
        self.store = store
    }

    /// The interfaces changed keys name, such as `en0` in
    /// `State:/Network/Interface/en0/Link`.
    static func interfaceNames(in keys: [String]) -> Set<String> {
        Set(keys.compactMap { key in
            let parts = key.split(separator: "/")
            guard parts.count >= 5, parts[0] == "State:",
                  parts[1] == "Network", parts[2] == "Interface" else {
                return nil
            }
            return String(parts[3])
        })
    }

    /// Stops the reports; one already on the queue finishes first.
    func cancel() {
        SCDynamicStoreSetDispatchQueue(store, nil)
        queue.sync {}
    }
}

private final class RotorFSPeerControlInterfaceChangeHandler {
    let changed: @Sendable (Set<String>) -> Void
    init(_ changed: @escaping @Sendable (Set<String>) -> Void) {
        self.changed = changed
    }
}

final class RotorFSPeerControlServer: @unchecked Sendable {
    private let metadata: RotorFSPeerControlServerMetadata
    private let handler: RotorFSPeerControlServiceHandler
    private let accessPolicy: RotorFSPeerControlServerAccessPolicy
    private let system: RotorFSPeerControlServerSystem
    /// Where an ingress refusal is reported; it carries no peer data.
    private let diagnostic: @Sendable (String) -> Void
    private let waitAfterListenerFailure: @Sendable () -> Void
    private let sessionQueue = DispatchQueue(
        label: "com.dev7a.RotorFS.peer-control.sessions",
        qos: .userInitiated, attributes: .concurrent)
    private let limiter = RotorFSPeerControlSessionLimiter(maximum: 32)
    /// Sessions in flight. `run` returns only after every one of them
    /// has ended, so a hosted server that reported its exit is not still
    /// calling back into its host; a session's calls into the host are
    /// bounded by the host's own transition timeouts. Admission joins
    /// this group under the channel lock, the same lock `cancel` closes
    /// admission under, so no session is admitted after the drain began.
    private let sessions = DispatchGroup()
    private let running = RotorFSPeerControlLockedValue(false)
    private let listenerFailures = RotorFSPeerControlLockedValue(
        [RotorFSPeerControlServerListenerFailure]())
    private let activeChannels = RotorFSPeerControlLockedValue(
        [UUID: RotorFSPeerControlAcceptedChannel]())
    private let listenerRefreshSignal = DispatchSemaphore(value: 0)
    /// Set by a reported interface change, beside the signal that wakes
    /// the run loop, so the loop can tell a change from a failure, with
    /// the interfaces the reports named.
    private let interfaceChangeReported = RotorFSPeerControlLockedValue(
        (reported: false, interfaces: Set<String>()))
    /// How long the run loop waits at most before it asks whether to stop.
    private static let stopPollNanoseconds: UInt64 = 1_000_000_000
    private var listeners = [String: RotorFSPeerControlServerListenerEntry]()
    /// The interfaces reported changed that no pass has read yet, kept
    /// until a pass reads the interfaces and starts their Ethernet and
    /// Wi-Fi listeners again. Where the reports cannot be had, polling
    /// sees only bindings, so a network change that keeps its address
    /// keeps its tag until the listener starts again for another reason.
    /// Confined, as `listeners` is, to the thread that refreshes.
    private var pendingRotation = Set<String>()
    /// When the permission is next asked about for a missing record;
    /// since when every answer refused; when each interface's listener
    /// was last started again for a record that was missing while macOS
    /// allowed the local network; and the interfaces whose diagnostic
    /// for that was written. Confined, as `listeners` is, to the thread
    /// that refreshes.
    private var nextAnnouncementProbe: UInt64 = 0
    private var refusedSince: UInt64?
    private var unexplainedRestarts = [String: UInt64]()
    private var unannouncedReported = Set<String>()

    init(
        metadata: RotorFSPeerControlServerMetadata,
        handler: RotorFSPeerControlServiceHandler,
        accessPolicy: RotorFSPeerControlServerAccessPolicy,
        system: RotorFSPeerControlServerSystem,
        diagnostic: @escaping @Sendable (String) -> Void = { _ in },
        waitAfterListenerFailure: @escaping @Sendable () -> Void = {
            Thread.sleep(forTimeInterval: 1)
        }
    ) {
        self.metadata = metadata
        self.handler = handler
        self.accessPolicy = accessPolicy
        self.system = system
        self.diagnostic = diagnostic
        self.waitAfterListenerFailure = waitAfterListenerFailure
    }

    func start() throws {
        guard !running.get() else {
            throw RotorFSPeerControlServerError.configuration(
                "the listener set is already running")
        }
        let read: [RotorFSPeerControlInterfaceBinding]
        do {
            read = try system.interfaces()
        } catch let unreadable as RotorFSPeerControlThunderboltUnreadable {
            read = unreadable.interfaces
        } catch {
            read = []
        }
        let interfaces = listened(Self.orderedInterfaces(read))
        var pending = [String: RotorFSPeerControlServerListenerEntry]()
        do {
            for interface in interfaces {
                guard let listener = try makeListener(
                    interface: interface) else { continue }
                pending[interface.interfaceName] = listener
            }
            listeners = pending
            running.withLock { $0 = true }
            interfaces.forEach {
                listeners[$0.interfaceName]?.value.start()
            }
        } catch {
            pending.values.forEach { $0.value.cancel() }
            throw error
        }
    }

    /// `rotating` names interfaces whose link or addresses macOS reported
    /// changed. Their Ethernet and Wi-Fi listeners start again under a
    /// fresh contact tag even where the binding reads the same: a Mac that
    /// joins another network can be handed the same address there, and a
    /// record that kept its tag would follow it across.
    func refreshListeners(rotating: Set<String> = []) throws {
        guard running.get() else {
            throw RotorFSPeerControlServerError.configuration(
                "the listener set is not running")
        }
        removeFailedListeners()
        let read: [RotorFSPeerControlInterfaceBinding]
        var thunderboltUnreadable = false
        do {
            read = try system.interfaces()
        } catch let unreadable as RotorFSPeerControlThunderboltUnreadable {
            // The standalone ports keep the listeners they have; every
            // other interface is refreshed as usual.
            thunderboltUnreadable = true
            let kept = listeners.values.map(\.binding).filter {
                $0.standaloneInterface != nil
            }
            let keptNames = Set(kept.map(\.interfaceName))
            read = unreadable.interfaces.filter {
                !keptNames.contains($0.interfaceName)
            } + kept
        }
        var desiredInterfaces = listened(Self.orderedInterfaces(read))
        if let index = desiredInterfaces.firstIndex(where: {
                $0.interfaceName == RotorFSPeerControlConstants.bridgeInterface
            }), desiredInterfaces[index].linkLayerAddresses.isEmpty,
           let existing = listeners[
                RotorFSPeerControlConstants.bridgeInterface]?.binding,
           existing.localAddress == desiredInterfaces[index].localAddress,
           !existing.linkLayerAddresses.isEmpty {
            // A privacy-sensitive hardware-address lookup can fail
            // transiently. Preserve the last complete bridge advertisement
            // for the same local endpoint instead of tearing down a healthy
            // listener and publishing an unusable record.
            desiredInterfaces[index] = existing
        }
        let desired = Dictionary(uniqueKeysWithValues: desiredInterfaces.map {
            ($0.interfaceName, $0)
        })
        let rotating = pendingRotation.union(rotating)
        pendingRotation = []
        let removedNames = listeners.keys.filter {
            desired[$0] == nil || listeners[$0]?.binding != desired[$0] ||
                (rotating.contains($0) && desired[$0]?.admitsPairing == false)
        }.sorted()
        // A listener that waits for Local Network and is replaced on its
        // interface hands the wait to the new one, which reports before
        // the old one's report is taken back: the refusal still stands,
        // and the guidance must not drop out between the two.
        var carried = [String: RotorFSPeerControlServerListenerEntry]()
        defer { carried.values.forEach(takeBack) }
        for name in removedNames {
            guard let entry = listeners.removeValue(forKey: name) else {
                continue
            }
            if entry.awaitsLocalNetwork, desired[name] != nil {
                entry.value.cancel()
                carried[name] = entry
            } else {
                retire(entry)
            }
        }

        for interface in desiredInterfaces
            where listeners[interface.interfaceName] == nil {
            guard var listener = try makeListener(
                interface: interface) else { continue }
            if let waited = carried.removeValue(
                forKey: interface.interfaceName) {
                listener.awaitsLocalNetwork = true
                system.localNetworkPermissionRequired(
                    interface.interfaceName, listener.generation)
                takeBack(waited)
            }
            listeners[interface.interfaceName] = listener
            listener.value.start()
        }
        // The pass did what it could; the caller reads again shortly for
        // the ports it could not read.
        if thunderboltUnreadable {
            throw RotorFSPeerControlServerError.listener(
                "the Thunderbolt ports could not be read")
        }
    }

    /// Looks after the listeners whose record is not out. A Local Network
    /// refusal leaves a listener ready, with its socket listening, and
    /// unannounced, and macOS neither reports the refusal nor registers
    /// the record once the permission is there, so the other Mac never
    /// finds this one. While a record is missing the permission is asked
    /// about every `waitingIntervalNanoseconds`, and less often once a
    /// refusal has stood for a minute: a refusal is reported for the
    /// listener, and the first answer that allows the network fails the
    /// listener, which the next refresh replaces as it does any failed
    /// one, and the new listener registers its record. A record that is
    /// missing while the network is allowed, as when the person allowed
    /// it between the registration and the question or a refusal came
    /// and went between two questions, gets a new listener for its
    /// interface at once and then once a minute for as long as the
    /// record stays missing, so no missed refusal leaves it unannounced.
    /// One interface answers for all: the first, in name order, that
    /// gives an answer. Where none does, nothing changes.
    func checkAnnouncements(at now: UInt64) {
        guard running.get() else { return }
        unexplainedRestarts = unexplainedRestarts.filter {
            listeners[$0.key] != nil
        }
        unannouncedReported.formIntersection(listeners.keys)
        var missing = [String]()
        for name in listeners.keys.sorted() {
            guard let entry = listeners[name] else { continue }
            switch entry.value.announcement {
            case .pending:
                continue
            case .announced:
                unexplainedRestarts[name] = nil
                unannouncedReported.remove(name)
                if entry.awaitsLocalNetwork {
                    listeners[name]?.awaitsLocalNetwork = false
                    system.localNetworkPermissionRestored(
                        name, entry.generation)
                }
            case .missing:
                missing.append(name)
            }
        }
        guard !missing.isEmpty else {
            refusedSince = nil
            return
        }
        guard nextAnnouncementProbe <= now else { return }
        typealias Check = RotorFSPeerControlAnnouncementCheck
        var answer: Bool?
        for name in missing {
            answer = system.localNetworkDenied(name)
            if answer != nil { break }
        }
        guard let denied = answer else {
            nextAnnouncementProbe = now + Check.waitingIntervalNanoseconds
            return
        }
        if denied {
            for name in missing {
                guard let entry = listeners[name] else { continue }
                unannouncedReported.remove(name)
                guard !entry.awaitsLocalNetwork else { continue }
                listeners[name]?.awaitsLocalNetwork = true
                system.localNetworkPermissionRequired(name, entry.generation)
            }
            let since = refusedSince ?? now
            refusedSince = since
            nextAnnouncementProbe = now + (
                now - since < Check.standingRefusalAfterNanoseconds
                    ? Check.waitingIntervalNanoseconds
                    : Check.standingRefusalIntervalNanoseconds)
            return
        }
        refusedSince = nil
        var restarted = false
        var nextRestart = now + Check.unexplainedIntervalNanoseconds
        for name in missing {
            guard let entry = listeners[name] else { continue }
            if entry.awaitsLocalNetwork {
                recordFailure(
                    interfaceName: name, generation: entry.generation)
                restarted = true
                continue
            }
            if let last = unexplainedRestarts[name],
               now < last + Check.unexplainedIntervalNanoseconds {
                nextRestart = min(
                    nextRestart, last + Check.unexplainedIntervalNanoseconds)
                if unannouncedReported.insert(name).inserted {
                    diagnostic(
                        "peer-control listener on \(name) is not announced " +
                        "although the local network is allowed")
                }
                continue
            }
            unexplainedRestarts[name] = now
            recordFailure(interfaceName: name, generation: entry.generation)
            restarted = true
        }
        nextAnnouncementProbe = restarted
            ? now + Check.waitingIntervalNanoseconds : nextRestart
    }

    /// Serves until `stopRequested`, reading the interfaces again when
    /// SystemConfiguration reports a change, on the follow-ups
    /// `RotorFSPeerControlListenerRefreshSchedule` sets, and after a
    /// listener fails. A wake between them only asks whether to stop and
    /// whether a listener's record is missing, which is all the
    /// second-long wait bounds. Where the change reports cannot be had,
    /// the interfaces are polled instead.
    func run(stopRequested: @escaping @Sendable () -> Bool) throws {
        let changed = interfaceChangeReported
        let signal = listenerRefreshSignal
        let changes = RotorFSPeerControlInterfaceChanges { interfaces in
            changed.withLock {
                $0.reported = true
                $0.interfaces.formUnion(interfaces)
            }
            signal.signal()
        }
        defer { changes?.cancel() }
        let interval = changes == nil
            ? RotorFSPeerControlListenerRefreshSchedule.polledInterval
            : RotorFSPeerControlListenerRefreshSchedule.observedInterval
        if changes == nil {
            RotorFSLog.peerControl.error(
                "peer control: interface change notifications are unavailable; reading the interfaces every \(interval / 1_000_000_000, privacy: .public) seconds")
        }
        try start()
        defer {
            cancel()
            sessions.wait()
        }
        var schedule = RotorFSPeerControlListenerRefreshSchedule(
            interval: interval, now: DispatchTime.now().uptimeNanoseconds)
        schedule.started(at: DispatchTime.now().uptimeNanoseconds)
        while !stopRequested() {
            let wake = min(
                schedule.nextRefresh,
                DispatchTime.now().uptimeNanoseconds + Self.stopPollNanoseconds)
            _ = listenerRefreshSignal.wait(
                timeout: DispatchTime(uptimeNanoseconds: wake))
            guard !stopRequested() else { break }
            let report = changed.withLock { value in
                defer { value = (false, []) }
                return value
            }
            if report.reported {
                schedule.interfacesChanged(
                    at: DispatchTime.now().uptimeNanoseconds)
                pendingRotation.formUnion(report.interfaces)
            }
            checkAnnouncements(at: DispatchTime.now().uptimeNanoseconds)
            let listenerFailed = !listenerFailures.get().isEmpty
            if listenerFailed {
                waitAfterListenerFailure()
                guard !stopRequested() else { break }
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard listenerFailed || schedule.isDue(at: now) else { continue }
            schedule.refreshed(at: now)
            do {
                try refreshListeners()
            } catch {
                // A pass that could not read the interfaces changed no
                // listener; it is tried again shortly.
                schedule.refreshFailed(
                    at: DispatchTime.now().uptimeNanoseconds)
            }
        }
    }

    func cancel() {
        // Closing admission and taking the channel snapshot is one step
        // under the channel lock: a channel admitted before it is in the
        // snapshot and cancelled here, and none is admitted after it.
        let channels = activeChannels.withLock { values -> [
            RotorFSPeerControlAcceptedChannel
        ] in
            running.withLock { $0 = false }
            defer { values.removeAll() }
            return Array(values.values)
        }
        listeners.values.forEach(retire)
        listeners.removeAll()
        listenerFailures.withLock { $0.removeAll() }
        channels.forEach { $0.value.cancel() }
    }

    /// The interfaces a pass listens on: every one a Mac may pair on, and
    /// Ethernet and Wi-Fi only while a peer could be admitted there. The
    /// trust that opens them is read once a pass, so the first trust that
    /// needs them opens them, and the last one to settle closes them, on
    /// the next refresh.
    private func listened(
        _ interfaces: [RotorFSPeerControlInterfaceBinding]
    ) -> [RotorFSPeerControlInterfaceBinding] {
        guard !interfaces.allSatisfy(\.admitsPairing),
              !accessPolicy.admitsPeersOffCable() else { return interfaces }
        return interfaces.filter(\.admitsPairing)
    }

    /// A listener for one interface, or none where its interface scope
    /// has gone — the cable was pulled, or the network left, between the
    /// inventory and the bind. That is the interface's failure and not the
    /// set's: every other interface still listens, and the next refresh
    /// takes this one back as soon as it is there again. Every other
    /// construction failure still fails the set: an identity the Keychain
    /// refuses or a listener that will not start is not an interface that
    /// left, and a server that is running with no listener would look
    /// healthy while accepting nothing. Each listener announces a contact
    /// tag of its own, so a record names nothing another one shares.
    private func makeListener(
        interface: RotorFSPeerControlInterfaceBinding
    ) throws -> RotorFSPeerControlServerListenerEntry? {
        let generation = UUID()
        guard let contact = RotorFSPeerContactTag.fresh(
            fingerprint: metadata.identityFingerprint) else {
            throw RotorFSPeerControlServerError.configuration(
                "the local SPKI fingerprint cannot key a contact tag")
        }
        let configuration = RotorFSPeerControlListenerConfiguration(
            interface: interface, metadata: metadata, contact: contact)
        let listener: RotorFSPeerControlServerListening
        do {
            listener = try system.makeListener(
                configuration,
                { [weak self] accepted in self?.accept(accepted) },
                { [weak self] _ in
                    self?.recordFailure(
                        interfaceName: interface.interfaceName,
                        generation: generation)
                })
        } catch let error as RotorFSPeerControlServerError {
            guard case .interfaceScope = error else { throw error }
            diagnostic(
                "peer-control listener skipped on " +
                "\(interface.interfaceName): \(error.localizedDescription)")
            return nil
        }
        // A new listener's record is asked about as soon as it counts as
        // missing, whatever the last answer set, and a refusal is asked
        // about often again: an interface that changed may be the person
        // at work.
        nextAnnouncementProbe = 0
        refusedSince = nil
        return RotorFSPeerControlServerListenerEntry(
            binding: interface, generation: generation, value: listener)
    }

    private func removeFailedListeners() {
        let failures = listenerFailures.withLock { values in
            defer { values.removeAll() }
            return values
        }
        for failure in failures {
            guard listeners[failure.interfaceName]?.generation ==
                    failure.generation else { continue }
            if let entry = listeners.removeValue(
                forKey: failure.interfaceName) {
                retire(entry)
            }
        }
    }

    /// A listener that is gone no longer waits for the permission.
    private func retire(_ entry: RotorFSPeerControlServerListenerEntry) {
        entry.value.cancel()
        takeBack(entry)
    }

    private func takeBack(_ entry: RotorFSPeerControlServerListenerEntry) {
        guard entry.awaitsLocalNetwork else { return }
        system.localNetworkPermissionRestored(
            entry.binding.interfaceName, entry.generation)
    }

    private static func orderedInterfaces(
        _ interfaces: [RotorFSPeerControlInterfaceBinding]
    ) -> [RotorFSPeerControlInterfaceBinding] {
        var seen = Set<String>()
        return Array(Set(interfaces)).filter {
            !$0.interfaceName.isEmpty && !$0.localAddress.isEmpty
        }.sorted {
            if $0.interfaceName == RotorFSPeerControlConstants.bridgeInterface,
               $1.interfaceName != RotorFSPeerControlConstants.bridgeInterface {
                return true
            }
            if $1.interfaceName == RotorFSPeerControlConstants.bridgeInterface,
               $0.interfaceName != RotorFSPeerControlConstants.bridgeInterface {
                return false
            }
            if $0.interfaceName != $1.interfaceName {
                return $0.interfaceName < $1.interfaceName
            }
            return $0.localAddress < $1.localAddress
        }.filter {
            seen.insert($0.interfaceName).inserted
        }
    }

    private func accept(_ accepted: RotorFSPeerControlAcceptedChannel) {
        guard running.get() else {
            diagnostic("peer-control ingress refused: the server is not running")
            accepted.value.cancel()
            return
        }
        guard limiter.acquire() else {
            diagnostic("peer-control ingress refused: the session limit is reached")
            accepted.value.cancel()
            return
        }
        let channelID = UUID()
        let admitted = activeChannels.withLock { channels -> Bool in
            guard running.get() else { return false }
            channels[channelID] = accepted
            sessions.enter()
            return true
        }
        guard admitted else {
            diagnostic("peer-control ingress refused: the server is stopping")
            limiter.release()
            accepted.value.cancel()
            return
        }
        let handler = self.handler
        let accessPolicy = self.accessPolicy
        let limiter = self.limiter
        let activeChannels = self.activeChannels
        sessionQueue.async { [sessions] in
            let channel = accepted.value
            defer {
                sessions.leave()
                channel.cancel()
                _ = activeChannels.withLock {
                    $0.removeValue(forKey: channelID)
                }
                limiter.release()
            }
            let session = RotorFSPeerControlIngressSession(
                channel: channel, handler: handler,
                accessPolicy: accessPolicy)
            do {
                while try session.serveNext() {}
            } catch {
                channel.cancel()
            }
        }
    }

    private func recordFailure(interfaceName: String, generation: UUID) {
        guard running.get() else { return }
        let recorded = listenerFailures.withLock { values -> Bool in
            guard !values.contains(where: {
                $0.interfaceName == interfaceName &&
                    $0.generation == generation
            }) else { return false }
            values.append(RotorFSPeerControlServerListenerFailure(
                interfaceName: interfaceName, generation: generation))
            return true
        }
        if recorded { listenerRefreshSignal.signal() }
    }
}

extension RotorFSPeerControlTLSLeafTrust {
    static func fingerprint(
        from connection: NWConnection
    ) -> TLSPKIFingerprint? {
        guard let metadata = connection.metadata(
            definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let leaf = RotorFSPeerControlLockedValue<SecCertificate?>(nil)
        let accessed = sec_protocol_metadata_access_peer_certificate_chain(
            metadata.securityProtocolMetadata
        ) { certificate in
            leaf.withLock { value in
                guard value == nil else { return }
                value = sec_certificate_copy_ref(certificate).takeRetainedValue()
            }
        }
        guard accessed, let certificate = leaf.get() else { return nil }
        return try? TLSPKIFingerprint.certificateFingerprint(certificate)
    }
}

/// An accepted connection once its TLS is ready, as the session that
/// serves it reads and writes it.
final class RotorFSPeerControlNWTLSChannel:
    RotorFSPeerAuthenticatedControlChannel, @unchecked Sendable
{
    let authenticatedContext: RotorFSPeerAuthenticatedContext
    private let connection: NWConnection
    private let stopped = Atomic(false)
    /// The error the connection failed with, once it has: recorded before
    /// the failed connection is cancelled, and reported by every send and
    /// receive that ends after it (see `reported`).
    private let failure = RotorFSPeerControlLockedValue<NWError?>(nil)

    /// Takes over `connection`'s state handler, which stays for the
    /// connection's life. Network framework can leave a send in flight on
    /// a failed connection until the connection is cancelled, so a
    /// failure, such as a peer that resets, cancels the connection here:
    /// without it, a write could wait out its timeout.
    /// Either end marks the transport ended, which fences a request's
    /// durable commit.
    init(
        connection: NWConnection,
        authenticatedContext: RotorFSPeerAuthenticatedContext
    ) {
        self.connection = connection
        self.authenticatedContext = authenticatedContext
        connection.stateUpdateHandler = {
            [weak self, weak connection, failure] state in
            switch state {
            case .failed(let error):
                failure.withLock { $0 = error }
                self?.markTransportEnded()
                connection?.cancel()
            case .cancelled:
                self?.markTransportEnded()
            default:
                break
            }
        }
    }

    func read(
        maximumLength: Int, timeoutSeconds: Int?
    ) throws -> Data? {
        let complete = DispatchSemaphore(value: 0)
        let result = RotorFSPeerControlLockedValue<Result<Data?, Error>?>(nil)
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: max(1, min(
                maximumLength,
                RotorFSPeerControlConstants.maximumFrameBytes + 4))
        ) { [failure] data, _, isComplete, error in
            let value: Result<Data?, Error>
            if let error {
                value = .failure(Self.reported(error, failure: failure))
            } else if let data, !data.isEmpty {
                value = .success(data)
            } else if isComplete {
                // A failed connection's cancel ends a pending receive as
                // if the peer had closed: it reports the failure.
                value = failure.get().map { .failure($0) } ?? .success(nil)
            } else {
                value = .failure(RotorFSPeerControlServerError.transport(
                    "the TLS receive completed without data"))
            }
            result.withLock { $0 = value }
            complete.signal()
        }
        let timeout = max(1, min(timeoutSeconds ?? 30, 30))
        guard complete.wait(timeout: .now() + .seconds(timeout)) == .success else {
            cancel()
            throw RotorFSPeerControlServerError.transport(
                "the TLS receive timed out")
        }
        switch result.get() {
        case .success(let data): return data
        case .failure(let error):
            throw RotorFSPeerControlServerError.transport(
                error.localizedDescription)
        case nil:
            throw RotorFSPeerControlServerError.transport(
                "the TLS receive has no result")
        }
    }

    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let complete = DispatchSemaphore(value: 0)
        let result = RotorFSPeerControlLockedValue<Error?>(nil)
        connection.send(content: data, completion: .contentProcessed {
            [failure] error in
            result.withLock { $0 = error.map { Self.reported($0, failure: failure) } }
            complete.signal()
        })
        guard complete.wait(timeout: .now() + .seconds(30)) == .success else {
            cancel()
            throw RotorFSPeerControlServerError.transport(
                "the TLS send timed out")
        }
        if let error = result.get() {
            throw RotorFSPeerControlServerError.transport(
                error.localizedDescription)
        }
    }

    /// What a send or receive that ended with `error` reports: the
    /// connection's failure, once it failed. The cancel a failure leads to
    /// ends the calls still in flight with codes of its own, ECANCELED or
    /// ENOTCONN, which would hide the failure behind them. A connection this
    /// side cancelled has no failure recorded, and its calls report what
    /// the cancel ended them with.
    private static func reported(
        _ error: NWError, failure: RotorFSPeerControlLockedValue<NWError?>
    ) -> NWError {
        failure.get() ?? error
    }

    func cancel() {
        let shouldCancel = stopped.compareExchange(
            expected: false, desired: true,
            ordering: .acquiringAndReleasing).exchanged
        if shouldCancel { connection.cancel() }
    }

    func requestCancellationCheck() -> @Sendable () throws -> Void {
        { [weak self] in
            guard let self,
                  !self.stopped.load(ordering: .acquiring) else {
                throw RotorFSPeerControlServerError.transport(
                    "the authenticated request was cancelled before its durable commit")
            }
        }
    }

    func markTransportEnded() {
        stopped.store(true, ordering: .releasing)
    }

    deinit { cancel() }
}

enum RotorFSPeerControlListenerBindingPolicy {
    static func permits(
        localEndpoint: NWEndpoint?, interfaceNames: [String],
        configuration: RotorFSPeerControlListenerConfiguration
    ) -> Bool {
        guard interfaceNames.contains(configuration.interfaceName),
              let localEndpoint,
              case .hostPort(let host, let port) = localEndpoint,
              host == NWEndpoint.Host(configuration.localAddress),
              port.rawValue == configuration.port else { return false }
        return true
    }
}

private final class RotorFSPeerControlNWListener:
    RotorFSPeerControlServerListening, @unchecked Sendable
{
    private let interfaceName: String
    private let configuration: RotorFSPeerControlListenerConfiguration
    private let listener: NWListener
    private let queue: DispatchQueue
    private let accessPolicy: RotorFSPeerControlServerAccessPolicy
    private let accepted: @Sendable (RotorFSPeerControlAcceptedChannel) -> Void
    private let failed: @Sendable (String) -> Void
    private let permissionDenied: @Sendable (String, UUID) -> Void
    private let permissionRestored: @Sendable (String, UUID) -> Void
    // Names this listener, and no other on the same interface, in the
    // two permission reports.
    private let permissionWaitID = UUID()
    // Whether a denial was reported and not yet taken back. Confined
    // to `queue`.
    private var reportedLocalNetworkDenial = false
    // Set once cancel() has taken the denial back, so a state the
    // listener still delivers afterwards reports none that nothing
    // would take back. Confined to `queue`.
    private var stoppedReportingLocalNetwork = false
    // When the listener became ready, or last lost its only record, in
    // uptime nanoseconds, and how many records it has out.
    private let registration = RotorFSPeerControlLockedValue(
        (since: UInt64?.none, records: 0))
    // Connections between accept and TLS .ready, keyed by identity.
    // The 32-session limiter only applies after authentication, so
    // without this bound a client that stalls its handshakes could
    // hold unbounded sockets. Confined to `queue`.
    private var pendingHandshakes = Set<ObjectIdentifier>()
    private static let pendingHandshakeLimit = 32
    private static let handshakeGraceSeconds: TimeInterval = 10

    init(
        configuration: RotorFSPeerControlListenerConfiguration,
        identity: SecIdentity,
        accessPolicy: RotorFSPeerControlServerAccessPolicy,
        accepted: @escaping @Sendable (
            RotorFSPeerControlAcceptedChannel
        ) -> Void,
        failed: @escaping @Sendable (String) -> Void,
        permissionDenied: @escaping @Sendable (String, UUID) -> Void,
        permissionRestored: @escaping @Sendable (String, UUID) -> Void
    ) throws {
        guard configuration.port ==
                RotorFSPeerControlConstants.controlPort,
              configuration.minimumTLSVersion == "1.3",
              configuration.maximumTLSVersion == "1.3",
              configuration.requiresPeerCertificate,
              configuration.allowLocalEndpointReuse,
              configuration.requiredLocalEndpoint != nil else {
            throw RotorFSPeerControlServerError.configuration(
                "the listener policy is not the fixed peer-control policy")
        }
        self.interfaceName = configuration.interfaceName
        self.configuration = configuration
        self.accessPolicy = accessPolicy
        self.accepted = accepted
        self.failed = failed
        self.permissionDenied = permissionDenied
        self.permissionRestored = permissionRestored
        self.queue = DispatchQueue(
            label: "com.dev7a.RotorFS.peer-control.\(configuration.interfaceName)",
            qos: .userInitiated)

        let tls = NWProtocolTLS.Options()
        guard let protocolIdentity = sec_identity_create(identity) else {
            throw RotorFSPeerControlServerError.configuration(
                "the local Keychain identity is unusable")
        }
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, protocolIdentity)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(security, true)
        let verificationQueue = queue
        sec_protocol_options_set_verify_block(
            security,
            { [accessPolicy, interfaceName = configuration.interfaceName,
               standaloneListener = configuration.standaloneInterface != nil]
                _, trust, complete in
                let trustReference = sec_trust_copy_ref(trust)
                    .takeRetainedValue()
                guard let fingerprint =
                        RotorFSPeerControlTLSLeafTrust.evaluate(trustReference),
                      accessPolicy.permitsTLS(
                        fingerprint: fingerprint.rawValue,
                        interfaceName: interfaceName,
                        standaloneListener: standaloneListener) else {
                    complete(false)
                    return
                }
                complete(true)
            },
            verificationQueue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        guard let localEndpoint = configuration.requiredLocalEndpoint else {
            throw RotorFSPeerControlServerError.configuration(
                "port 19819 is invalid")
        }
        parameters.requiredLocalEndpoint = localEndpoint
        guard let requiredInterface = configuration.requiredInterface else {
            throw RotorFSPeerControlServerError.interfaceScope(
                configuration.interfaceName)
        }
        parameters.requiredInterface = requiredInterface
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw RotorFSPeerControlServerError.listener(
                "\(configuration.interfaceName): \(error.localizedDescription)")
        }
        listener.newConnectionLimit = 32
        var service = NWListener.Service(
            name: configuration.serviceName,
            type: configuration.serviceType,
            domain: configuration.serviceDomain,
            txtRecord: NWTXTRecord(configuration.txtRecord))
        service.noAutoRename = true
        listener.service = service
    }

    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let error):
                self.failed(
                    "\(self.interfaceName): \(error.localizedDescription)")
            case .waiting(let error):
                // Where a local-network privacy denial parks the
                // listener in .waiting without failing it, report the
                // denial. macOS 27 reports .ready instead and refuses
                // only the registration, which `announcement` shows.
                if RotorFSLocalNetworkPermission.denies(error),
                   !self.stoppedReportingLocalNetwork,
                   !self.reportedLocalNetworkDenial {
                    self.reportedLocalNetworkDenial = true
                    self.permissionDenied(
                        self.interfaceName, self.permissionWaitID)
                }
            case .ready:
                // The listener no longer waits, so the denial that
                // was reported no longer holds.
                self.takeBackLocalNetworkDenial()
                self.registration.withLock {
                    if $0.since == nil {
                        $0.since = DispatchTime.now().uptimeNanoseconds
                    }
                }
            default:
                break
            }
        }
        listener.serviceRegistrationUpdateHandler = { [registration] change in
            registration.withLock {
                switch change {
                case .add:
                    $0.records += 1
                case .remove:
                    $0.records = max(0, $0.records - 1)
                    // A record that is registered again gets the time
                    // a first registration gets.
                    if $0.records == 0, $0.since != nil {
                        $0.since = DispatchTime.now().uptimeNanoseconds
                    }
                @unknown default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            // newConnectionLimit is a cumulative accept budget, not a
            // concurrency bound: it decrements per accepted connection
            // and, once exhausted, the listener silently stops
            // accepting forever while the kernel socket still shows
            // LISTEN. Re-arm it on every accept; the session limiter
            // enforces the real concurrency bound.
            self.listener.newConnectionLimit = 32
            self.start(connection)
        }
        listener.start(queue: queue)
    }

    var announcement: RotorFSPeerControlListenerAnnouncement {
        let state = registration.get()
        guard state.records == 0 else { return .announced }
        guard let since = state.since,
              DispatchTime.now().uptimeNanoseconds >= since +
                RotorFSPeerControlAnnouncementCheck
                    .registrationGraceNanoseconds else { return .pending }
        return .missing
    }

    func cancel() {
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        listener.serviceRegistrationUpdateHandler = nil
        listener.cancel()
        // A listener that is gone no longer waits for the permission.
        queue.async {
            self.stoppedReportingLocalNetwork = true
            self.takeBackLocalNetworkDenial()
        }
    }

    private func takeBackLocalNetworkDenial() {
        guard reportedLocalNetworkDenial else { return }
        reportedLocalNetworkDenial = false
        permissionRestored(interfaceName, permissionWaitID)
    }

    private func start(_ connection: NWConnection) {
        guard pendingHandshakes.count < Self.pendingHandshakeLimit else {
            connection.cancel()
            return
        }
        let identifier = ObjectIdentifier(connection)
        pendingHandshakes.insert(identifier)
        queue.asyncAfter(
            deadline: .now() + Self.handshakeGraceSeconds
        ) { [weak self, weak connection] in
            guard let self,
                  self.pendingHandshakes.contains(identifier) else { return }
            guard let connection else {
                self.pendingHandshakes.remove(identifier)
                return
            }
            connection.cancel()
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.pendingHandshakes.remove(ObjectIdentifier(connection))
                connection.stateUpdateHandler = nil
                let path = connection.currentPath
                guard RotorFSPeerControlListenerBindingPolicy.permits(
                    localEndpoint: path?.localEndpoint,
                    interfaceNames: path?.availableInterfaces.map(\.name) ?? [],
                    configuration: self.configuration),
                      let fingerprint =
                        RotorFSPeerControlTLSLeafTrust.fingerprint(
                            from: connection) else {
                    connection.cancel()
                    return
                }
                let context = RotorFSPeerAuthenticatedContext(
                    fingerprint: fingerprint.rawValue,
                    interfaceName: self.interfaceName,
                    localEndpoint: path?.localEndpoint.map(String.init(
                        describing:)) ?? "unavailable",
                    remoteEndpoint: path?.remoteEndpoint.map(String.init(
                        describing:)) ?? String(describing: connection.endpoint))
                let channel = RotorFSPeerControlNWTLSChannel(
                    connection: connection,
                    authenticatedContext: context)
                self.accepted(RotorFSPeerControlAcceptedChannel(
                    value: channel))
            case .failed, .cancelled:
                self.pendingHandshakes.remove(ObjectIdentifier(connection))
                connection.stateUpdateHandler = nil
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}

enum RotorFSPeerControlNetworkAddressFamily: Int, Sendable {
    case ipv4
    case ipv6
}

struct RotorFSPeerControlNetworkAddressCandidate: Equatable, Sendable {
    let interfaceName: String
    let localAddress: String
    let family: RotorFSPeerControlNetworkAddressFamily
    let isUp: Bool
    let isRunning: Bool
    let isLoopback: Bool
}

enum RotorFSPeerControlNetworkInventory {
    /// The interfaces the server listens on, from one reading of the
    /// interface list, one SystemConfiguration walk and the bridge
    /// membership kept for that reading: a pass spawns nothing while the
    /// interfaces stay as they were.
    static func eligibleInterfaces(
        requiringThunderboltReading: Bool = false
    ) throws -> [
        RotorFSPeerControlInterfaceBinding
    ] {
        // The one walk of the pass also gives the reading the hardware
        // addresses getifaddrs redacts for a development build.
        let system = RotorFSInterfaceSnapshot.systemInterfaces()
        guard let interfaces = RotorFSInterfaceSnapshot.read(
            hardwareAddresses: { system.hardwareAddresses }) else {
            throw RotorFSPeerControlServerError.listener(
                "network interface address enumeration failed")
        }
        // The advertised bridge's own members decide its advertisement;
        // another bridge that cannot be read says nothing about this one.
        let bridgeMembers = RotorFSBridgeMembership.live
            .members(of: interfaces)[RotorFSPeerControlConstants.bridgeInterface]
        let linkLayerAddresses: [String] = (bridgeMembers ?? nil)
            .flatMap { members in
                bridgeMemberLinkLayerAddresses(
                    members: members,
                    hardwareAddresses: system.hardwareAddresses) ??
                bridgeMemberLinkLayerAddresses(
                    members: members,
                    hardwareAddresses: interfaces.interfaces.compactMapValues {
                        $0.linkLayerAddress.flatMap(
                            RotorFSPeerLinkLayerAddress.canonical)
                    })
            } ?? []
        let ordinary = selectedInterfaces(
            from: addressCandidates(in: interfaces),
            classifiedInterfaceNames: system.classifiedNames,
            bridgeLinkLayerAddresses: linkLayerAddresses)
        let inventory = RotorFSThunderboltInterfaces.liveInventory(
            interfaces: { interfaces })
        if inventory == nil, requiringThunderboltReading {
            throw RotorFSPeerControlThunderboltUnreadable(interfaces: ordinary)
        }
        let standalone = inventory?.evidence ?? []
        let names = Set(standalone.map(\.interfaceName))
        return ordinary.filter { !names.contains($0.interfaceName) } + standalone.map {
            RotorFSPeerControlInterfaceBinding(
                interfaceName: $0.interfaceName, localAddress: $0.address,
                linkLayerAddresses: [$0.linkLayerAddress], standaloneInterface: $0)
        }
    }

    /// The hardware addresses of a bridge's `enN` members, sorted, or nil
    /// where any of them has none, two of them share one, or there are
    /// none or more than an advertisement carries.
    static func bridgeMemberLinkLayerAddresses(
        members: Set<String>, hardwareAddresses: [String: String]
    ) -> [String]? {
        let members = members.filter {
            $0.count > 2 && $0.hasPrefix("en") &&
                $0.dropFirst(2).allSatisfy(\.isNumber)
        }
        guard !members.isEmpty,
              members.count <=
                RotorFSPeerControlConstants.maximumAdvertisedLinkLayerAddresses
        else { return nil }
        let addresses = members.compactMap { hardwareAddresses[$0] }.compactMap(
            RotorFSPeerLinkLayerAddress.canonical)
        guard addresses.count == members.count,
              Set(addresses).count == members.count else { return nil }
        return addresses.sorted()
    }

    static func selectedInterfaces(
        from candidates: [RotorFSPeerControlNetworkAddressCandidate],
        classifiedInterfaceNames: Set<String>,
        bridgeLinkLayerAddresses: [String] = []
    ) -> [RotorFSPeerControlInterfaceBinding] {
        var selected = [String: RotorFSPeerControlNetworkAddressCandidate]()
        for candidate in candidates {
            guard candidate.isUp, candidate.isRunning,
                  !candidate.isLoopback,
                  !candidate.interfaceName.isEmpty,
                  !candidate.localAddress.isEmpty,
                  (candidate.interfaceName ==
                    RotorFSPeerControlConstants.bridgeInterface ||
                    classifiedInterfaceNames.contains(
                        candidate.interfaceName)) else { continue }
            if let current = selected[candidate.interfaceName],
               !prefers(candidate, over: current) {
                continue
            }
            selected[candidate.interfaceName] = candidate
        }
        return selected.values.map {
            RotorFSPeerControlInterfaceBinding(
                interfaceName: $0.interfaceName,
                localAddress: $0.localAddress,
                linkLayerAddresses: $0.interfaceName ==
                    RotorFSPeerControlConstants.bridgeInterface
                    ? bridgeLinkLayerAddresses : [])
        }.sorted {
            if $0.interfaceName == RotorFSPeerControlConstants.bridgeInterface,
               $1.interfaceName != RotorFSPeerControlConstants.bridgeInterface {
                return true
            }
            if $1.interfaceName == RotorFSPeerControlConstants.bridgeInterface,
               $0.interfaceName != RotorFSPeerControlConstants.bridgeInterface {
                return false
            }
            return $0.interfaceName < $1.interfaceName
        }
    }

    /// Every IPv4 and IPv6 address of the reading, with the flags of the
    /// interface that holds it.
    static func addressCandidates(
        in interfaces: RotorFSInterfaceSnapshot
    ) -> [RotorFSPeerControlNetworkAddressCandidate] {
        interfaces.interfaces.sorted { $0.key < $1.key }.flatMap {
            name, interface -> [RotorFSPeerControlNetworkAddressCandidate] in
            let addresses =
                interface.ipv4Addresses.map {
                    ($0, RotorFSPeerControlNetworkAddressFamily.ipv4)
                } + interface.ipv6Addresses.map {
                    ($0.address, RotorFSPeerControlNetworkAddressFamily.ipv6)
                }
            return addresses.map { address, family in
                RotorFSPeerControlNetworkAddressCandidate(
                    interfaceName: name, localAddress: address, family: family,
                    isUp: interface.isUp, isRunning: interface.isRunning,
                    isLoopback: interface.isLoopback)
            }
        }
    }

    private static func prefers(
        _ candidate: RotorFSPeerControlNetworkAddressCandidate,
        over current: RotorFSPeerControlNetworkAddressCandidate
    ) -> Bool {
        if candidate.family != current.family {
            return candidate.family == .ipv4
        }
        return candidate.localAddress < current.localAddress
    }
}

private final class RotorFSPeerControlIdentityBox: @unchecked Sendable {
    let value: SecIdentity
    init(_ value: SecIdentity) { self.value = value }
}

extension RotorFSPeerControlServerSystem {
    static func live(
        identity: SecIdentity,
        accessPolicy: RotorFSPeerControlServerAccessPolicy,
        sink: RotorFSPeerControlServerSink
    ) throws -> RotorFSPeerControlServerSystem {
        let identity = RotorFSPeerControlIdentityBox(identity)
        let permissionDenied = sink.localNetworkPermissionRequired
        let permissionRestored = sink.localNetworkPermissionRestored
        return RotorFSPeerControlServerSystem(
            interfaces: {
                try RotorFSPeerControlNetworkInventory.eligibleInterfaces(
                    requiringThunderboltReading: true)
            },
            makeListener: { configuration, accepted, failed in
                try RotorFSPeerControlNWListener(
                    configuration: configuration,
                    identity: identity.value, accessPolicy: accessPolicy,
                    accepted: accepted, failed: failed,
                    permissionDenied: permissionDenied,
                    permissionRestored: permissionRestored)
            },
            localNetworkDenied: { interfaceName in
                RotorFSPeerDNSServiceBrowser.localNetworkDenied(
                    interfaceIndex: if_nametoindex(interfaceName))
            },
            localNetworkPermissionRequired: permissionDenied,
            localNetworkPermissionRestored: permissionRestored)
    }
}

private final class RotorFSPeerControlStoreBox: @unchecked Sendable {
    let store: TLProductStore
    init(_ store: TLProductStore) { self.store = store }
}

struct RotorFSPeerProofResponderBinding: Equatable, Sendable {
    let localAddress: String
    let peerAddress: String
    let peerLinkLayerAddress: String
    let bridgeMember: String
    let rdmaDevice: String
}

struct RotorFSPeerProofResponderBindingResolver: Sendable {
    let resolve: @Sendable (
        RotorFSPeerAuthenticatedContext, RotorFSPeerControlPrepareRequest
    ) throws -> RotorFSPeerProofResponderBinding
    let resolveTransaction: @Sendable (
        RotorFSPeerAuthenticatedContext, TLPeerTrustTransaction
    ) throws -> RotorFSPeerProofResponderBinding

    static let live = RotorFSPeerProofResponderBindingResolver(
        resolve: { context, request in
            let binding = try liveBinding(
                context: context,
                linkLayerAddresses:
                    request.requesterBridgeMemberLinkLayerAddresses)
            guard RotorFSThunderboltInterfaces.sameHost(
                binding.localAddress, request.physicalAddress) else {
                throw RotorFSPeerControlServerError.unauthorized(
                    "the requested proof address is not this authenticated bridge endpoint")
            }
            return binding
        },
        resolveTransaction: { context, transaction in
            try liveBinding(
                context: context,
                linkLayerAddresses: [transaction.peerLinkLayerAddress])
        })

    private static func liveBinding(
        context: RotorFSPeerAuthenticatedContext,
        linkLayerAddresses: [String]
    ) throws -> RotorFSPeerProofResponderBinding {
        if context.interfaceName != RotorFSPeerControlConstants.bridgeInterface {
            guard let interface = RotorFSThunderboltInterfaces.matching(context: context),
                  linkLayerAddresses.count == 1,
                  let peerMAC = RotorFSPeerLinkLayerAddress.canonical(linkLayerAddresses[0]),
                  let remote = RotorFSThunderboltInterfaces.endpointAddress(context.remoteEndpoint),
                  let peerAddress = RotorFSThunderboltInterfaces.scopedLinkLocalAddress(
                    remote, interfaceName: interface.interfaceName) else {
                throw RotorFSPeerControlServerError.unauthorized(
                    "the trust transaction has no unique live standalone Thunderbolt binding")
            }
            // The advertised MAC is a routing hint. The authenticated,
            // bidirectional RDMA challenge proves the peer on this port.
            return RotorFSPeerProofResponderBinding(
                localAddress: interface.address, peerAddress: peerAddress,
                peerLinkLayerAddress: peerMAC, bridgeMember: interface.interfaceName,
                rdmaDevice: interface.rdmaDevice)
        }
        guard context.interfaceName ==
                RotorFSPeerControlConstants.bridgeInterface,
              let localAddress = endpointAddress(context.localEndpoint),
              let peerAddress = endpointAddress(context.remoteEndpoint) else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the trust transaction is not on an authenticated bridge endpoint")
        }
        guard let bridge = RotorFSPeerReadOnlyCommand.output(
                "/sbin/ifconfig",
                [RotorFSPeerControlConstants.bridgeInterface]),
              let rdma = TLRDMADeviceEnumeration.activeThunderboltDevices(),
              let route = RotorFSPeerDiscovery.physicalRoute(
                linkLayerAddresses: linkLayerAddresses,
                bridgeOutput: bridge, activeRDMADevices: Set(rdma)) else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the authenticated requester has no unique live bridge-to-RDMA mapping")
        }
        return RotorFSPeerProofResponderBinding(
            localAddress: localAddress, peerAddress: peerAddress,
            peerLinkLayerAddress: route.peerLinkLayerAddress,
            bridgeMember: route.bridgeMember, rdmaDevice: route.rdmaDevice)
    }

    private static func endpointAddress(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            candidate = String(text[text.index(after: text.startIndex)..<close])
        } else if let colon = text.lastIndex(of: ":"),
                  UInt16(text[text.index(after: colon)...]) != nil {
            candidate = String(text[..<colon])
        } else {
            candidate = text
        }
        return try? TLProductStore.validatedAddress(candidate)
    }
}

final class RotorFSPeerTrustOperationCoordinator: @unchecked Sendable {
    private let condition = NSCondition()
    private var activeTrustIDs = Set<UUID>()
    private var activeRemoteTrustIDs = Set<UUID>()
    /// Told, under the coordinator's lock, each time a caller finds its
    /// trust busy and waits for it. Only tests pass one.
    private let onWait: (@Sendable () -> Void)?

    init(onWait: (@Sendable () -> Void)? = nil) {
        self.onWait = onWait
    }

    func withOperation<Result>(
        trustID: UUID, _ operation: () throws -> Result
    ) rethrows -> Result {
        condition.lock()
        while activeTrustIDs.contains(trustID) {
            onWait?()
            condition.wait()
        }
        activeTrustIDs.insert(trustID)
        condition.unlock()
        defer {
            condition.lock()
            activeTrustIDs.remove(trustID)
            condition.broadcast()
            condition.unlock()
        }
        return try operation()
    }

    func withRemoteOperation<Result>(
        trustID: UUID, _ operation: () throws -> Result
    ) rethrows -> Result {
        condition.lock()
        while activeRemoteTrustIDs.contains(trustID) {
            onWait?()
            condition.wait()
        }
        activeRemoteTrustIDs.insert(trustID)
        condition.unlock()
        defer {
            condition.lock()
            activeRemoteTrustIDs.remove(trustID)
            condition.broadcast()
            condition.unlock()
        }
        return try operation()
    }

    func ensureRevoked(
        store: TLProductStore,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        trustID: UUID, allowActiveTransition: Bool
    ) throws -> TLPeerTrust {
        try withOperation(trustID: trustID) {
            var peer = try store.peerTrust(id: trustID)
            if peer.state == .active {
                guard allowActiveTransition else {
                    throw TLProductError.invalidConfiguration(
                        "Only a revoking or revoked peer trust can be maintained.")
                }
                do {
                    peer = try store.transitionPeerTrust(
                        id: peer.id, from: .active, to: .revoking)
                } catch {
                    let current = try store.peerTrust(id: trustID)
                    guard current.state == .revoking ||
                            current.state == .revoked else { throw error }
                    peer = current
                }
            }
            guard peer.state == .revoking || peer.state == .revoked else {
                throw TLProductError.invalidConfiguration(
                    "Only an active, revoking, or revoked peer trust can be revoked.")
            }
            if peer.state == .revoking {
                try runtimeLifecycle.revoke(peer.id)
                peer = try store.peerTrust(id: peer.id)
                if peer.state == .revoking {
                    do {
                        peer = try store.transitionPeerTrust(
                            id: peer.id, from: .revoking, to: .revoked)
                    } catch {
                        let current = try store.peerTrust(id: trustID)
                        guard current.state == .revoked else { throw error }
                        peer = current
                    }
                }
            }
            guard peer.state == .revoked else {
                throw TLProductError.invalidConfiguration(
                    "The peer trust did not reach its revoked tombstone.")
            }
            Self.forgetRevokedConnections(store: store, trustID: peer.id)
            return peer
        }
    }

    /// A revoked epoch's saved connections go with it. Nothing can be
    /// opened through a tombstone, so a record left behind is only a dead
    /// second row beside the live one once the two Macs trust each other
    /// again — the duplicate the Connections view shows by attaching a revoked
    /// epoch's rows to that Mac's card.
    ///
    /// `removeConnection` is already the rule: it refuses a connection
    /// whose runtime lease a live session still holds, and one whose
    /// volume it cannot prove unmounted. So a refusal is the keep — that
    /// record stays with its eject fence, and the revocation maintenance
    /// pass over the epoch forgets it once the user has ejected. Every
    /// refusal is tolerated for the same reason, an unreadable mount table
    /// included: forgetting is convergence, never a reason to fail a
    /// revocation whose runtime removal already succeeded.
    private static func forgetRevokedConnections(
        store: TLProductStore, trustID: UUID
    ) {
        guard let saved = try? store.load().connections else { return }
        for connection in saved where connection.peerTrustID == trustID {
            try? store.removeConnection(id: connection.id)
        }
    }
}

enum RotorFSPeerRevocationTransactionID {
    static func make(for trustID: UUID) -> UUID {
        var source = trustID.uuid
        let bytes = withUnsafeBytes(of: &source) { Array($0) }
        let mask: [UInt8] = [
            0x72, 0x6f, 0x74, 0x6f, 0x72, 0x66, 0x73, 0x2d,
            0x72, 0x65, 0x76, 0x6f, 0x6b, 0x65, 0x2d, 0x31,
        ]
        let value = zip(bytes, mask).map { $0.0 ^ $0.1 }
        return UUID(uuid: (
            value[0], value[1], value[2], value[3],
            value[4], value[5], value[6], value[7],
            value[8], value[9], value[10], value[11],
            value[12], value[13], value[14], value[15]))
    }
}

struct RotorFSPeerActivationRecoveryRemote: Sendable {
    let status: @Sendable (
        TLPeerTrust, RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlTransactionState
    let resolve: @Sendable (
        TLPeerTrust, RotorFSPeerControlTransactionReference
    ) throws -> RotorFSPeerControlResolution
}

struct RotorFSPeerRuntimeRecoveryFailure: Equatable, Sendable {
    let trustID: UUID
    let detail: String
}

final class RotorFSPeerActivationRecoveryMaintainer: @unchecked Sendable {
    private struct PendingRecovery {
        let transaction: TLPeerTrustTransaction
        let peer: TLPeerTrust
    }

    private let store: TLProductStore
    private let runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle
    private let remote: RotorFSPeerActivationRecoveryRemote
    private let operationCoordinator: RotorFSPeerTrustOperationCoordinator
    private let rotationSlot: @Sendable () -> UInt64
    private let activeRetryLock = NSLock()
    private var activeRetryTrustIDs = Set<UUID>()
    private static let maximumAttemptsPerPass = 32
    private static let rotationInterval: TimeInterval = 30

    init(
        store: TLProductStore,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        remote: RotorFSPeerActivationRecoveryRemote,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator(),
        rotationSlot: (@Sendable () -> UInt64)? = nil
    ) {
        self.store = store
        self.runtimeLifecycle = runtimeLifecycle
        self.remote = remote
        self.operationCoordinator = operationCoordinator
        self.rotationSlot = rotationSlot ?? {
            UInt64(max(0, floor(
                Date().timeIntervalSince1970 / Self.rotationInterval)))
        }
    }

    @discardableResult
    func reconcileActiveTrustsAfterRestart() throws -> [
        RotorFSPeerRuntimeRecoveryFailure
    ] {
        let trustIDs = try store.load().peerTrusts.filter {
            $0.state == .active
        }.map(\.id).sorted { $0.uuidString < $1.uuidString }
        var failures = [RotorFSPeerRuntimeRecoveryFailure]()
        for trustID in trustIDs {
            do {
                try reconcileActiveTrust(trustID)
                forgetActiveRetry(trustID)
            } catch {
                rememberActiveRetry(trustID)
                failures.append(RotorFSPeerRuntimeRecoveryFailure(
                    trustID: trustID,
                    detail: String(error.localizedDescription.prefix(
                        RotorFSPeerControlConstants.maximumDetailBytes))))
            }
        }
        return failures
    }

    @discardableResult
    func attempt(
        _ reference: RotorFSPeerControlTransactionReference
    ) throws -> TLPeerTrust {
        let initial = try pendingRecovery(reference)
        let status: RotorFSPeerControlTransactionState
        do {
            status = try remote.status(initial.peer, reference)
        } catch let error as RotorFSPeerControlClientError {
            // An exact, non-retryable not-found answer arrives over TLS
            // pinned to the trust fingerprint: the peer authenticated
            // and does not hold the transaction, so this pending epoch
            // can never converge. Pending trust is not authorization;
            // abort it instead of retrying forever.
            if case .remote(let failure) = error,
               failure.code == RotorFSPeerControlFailureCode.transactionNotFound,
               !failure.retryable {
                _ = try operationCoordinator.withOperation(
                    trustID: reference.trustID
                ) {
                    try store.abortPendingPeerTrustActivation(
                        transactionID: reference.transactionID,
                        trustID: reference.trustID)
                }
                forgetActiveRetry(reference.trustID)
            }
            throw error
        }
        try validate(
            status, against: initial.transaction,
            allowedPhases: [.committed, .resolved])

        // A resolved status proves durable remote state only. Replaying
        // resolve is required to repeat remote runtime reconciliation after a
        // lost reply.
        let resolved = try remote.resolve(initial.peer, reference)
        try validate(
            resolved.transaction, against: initial.transaction,
            allowedPhases: [.resolved])
        guard let remotePeer = resolved.peer,
              remotePeer.id == initial.peer.id,
              remotePeer.fingerprint ==
                initial.transaction.localFingerprint.rawValue,
              remotePeer.state == .active else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the recovered remote peer does not match the exact trust epoch")
        }

        return try operationCoordinator.withOperation(
            trustID: reference.trustID
        ) {
            let current = try pendingRecovery(
                reference, allowActive: true)
            guard current.transaction == initial.transaction else {
                throw TLProductError.staleState(
                    "The durable trust transcript changed during recovery.")
            }
            let local = try store.resolvePeerTrustActivation(
                transactionID: reference.transactionID,
                trustID: reference.trustID)
            if local.didBecomeActive {
                runtimeLifecycle.trustDidBecomeActive(local.peer.id)
            }
            do {
                try runtimeLifecycle.activate(local.peer.id)
                let rechecked = try store.peerTrust(id: local.peer.id)
                guard rechecked.state == .active,
                      rechecked.fingerprint == initial.peer.fingerprint else {
                    throw TLProductError.staleState(
                        "The peer trust changed during runtime recovery.")
                }
                forgetActiveRetry(local.peer.id)
                return rechecked
            } catch {
                rememberActiveRetry(local.peer.id)
                throw error
            }
        }
    }

    func runPending() {
        runActiveRetries()
        let pending: [PendingRecovery]
        do {
            _ = try store.expirePeerTrustTransactions()
            let configuration = try store.load()
            pending = configuration.peerTrustTransactions.compactMap {
                transaction in
                guard transaction.hasCompleteActivationTranscript,
                      let peer = configuration.peerTrusts.first(where: {
                          $0.id == transaction.trustID &&
                              $0.state == .activePendingConfirmation &&
                              $0.fingerprint == transaction.peerFingerprint
                      }) else { return nil }
                return PendingRecovery(
                    transaction: transaction, peer: peer)
            }.sorted {
                if $0.transaction.transactionID !=
                        $1.transaction.transactionID {
                    return $0.transaction.transactionID.uuidString <
                        $1.transaction.transactionID.uuidString
                }
                return $0.transaction.trustID.uuidString <
                    $1.transaction.trustID.uuidString
            }
        } catch {
            return
        }
        guard !pending.isEmpty else { return }
        let count = min(Self.maximumAttemptsPerPass, pending.count)
        let slot = Int(rotationSlot() % UInt64(pending.count))
        let start = (slot * (Self.maximumAttemptsPerPass % pending.count)) %
            pending.count
        let batch = (0..<count).map {
            pending[(start + $0) % pending.count]
        }
        for value in batch {
            let reference = RotorFSPeerControlTransactionReference(
                transactionID: value.transaction.transactionID,
                trustID: value.transaction.trustID)
            _ = try? attempt(reference)
        }
    }

    static func live(
        store: TLProductStore, identity: SecIdentity,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator()
    ) -> RotorFSPeerActivationRecoveryMaintainer {
        let identity = RotorFSPeerControlIdentityBox(identity)
        let remote = RotorFSPeerActivationRecoveryRemote(
            status: { peer, reference in
                let client = try RotorFSPeerControlClient(
                    trustedPeer: RotorFSPeerControlStoreService.wirePeer(peer),
                    identity: identity.value, requireActive: false)
                defer { client.cancel() }
                return try client.status(reference)
            },
            resolve: { peer, reference in
                let client = try RotorFSPeerControlClient(
                    trustedPeer: RotorFSPeerControlStoreService.wirePeer(peer),
                    identity: identity.value, requireActive: false)
                defer { client.cancel() }
                return try client.resolve(reference)
            })
        return RotorFSPeerActivationRecoveryMaintainer(
            store: store, runtimeLifecycle: runtimeLifecycle, remote: remote,
            operationCoordinator: operationCoordinator)
    }

    private func pendingRecovery(
        _ reference: RotorFSPeerControlTransactionReference,
        allowActive: Bool = false
    ) throws -> PendingRecovery {
        let configuration = try store.load()
        guard let transaction = configuration.peerTrustTransactions.first(
            where: {
                $0.transactionID == reference.transactionID &&
                    $0.trustID == reference.trustID
            }),
              transaction.hasCompleteActivationTranscript,
              let peer = configuration.peerTrusts.first(where: {
                  $0.id == reference.trustID &&
                      $0.fingerprint == transaction.peerFingerprint &&
                      ($0.state == .activePendingConfirmation ||
                        (allowActive && $0.state == .active))
              }),
              transaction.peerRDMACertificateFingerprint ==
                transaction.peerFingerprint else {
            throw TLProductError.invalidConfiguration(
                "The durable trust transaction is not complete and recoverable.")
        }
        return PendingRecovery(transaction: transaction, peer: peer)
    }

    private func validate(
        _ remote: RotorFSPeerControlTransactionState,
        against local: TLPeerTrustTransaction,
        allowedPhases: [RotorFSPeerControlTransactionPhase]
    ) throws {
        guard allowedPhases.contains(remote.phase),
              remote.transactionID == local.transactionID,
              remote.trustID == local.trustID,
              remote.requesterPreparationReceipt ==
                local.localPreparationReceipt,
              remote.responderPreparationReceipt ==
                local.remotePreparationReceipt,
              remote.requesterActivationCommitment ==
                local.localActivationCommitment,
              remote.responderActivationCommitment ==
                local.remoteActivationCommitment,
              remote.expiresAt == local.expiresAt else {
            throw RotorFSPeerControlClientError.unexpectedResponse(
                "the remote recovery state changed the durable trust transcript")
        }
    }

    private func runActiveRetries() {
        activeRetryLock.lock()
        let values = activeRetryTrustIDs.sorted {
            $0.uuidString < $1.uuidString
        }
        activeRetryLock.unlock()
        guard !values.isEmpty else { return }
        let count = min(Self.maximumAttemptsPerPass, values.count)
        let slot = Int(rotationSlot() % UInt64(values.count))
        let start = (slot * (Self.maximumAttemptsPerPass % values.count)) %
            values.count
        for index in 0..<count {
            let trustID = values[(start + index) % values.count]
            do {
                try reconcileActiveTrust(trustID)
                forgetActiveRetry(trustID)
            } catch {
                rememberActiveRetry(trustID)
            }
        }
    }

    private func reconcileActiveTrust(_ trustID: UUID) throws {
        try operationCoordinator.withOperation(trustID: trustID) {
            let current = try store.peerTrust(id: trustID)
            guard current.state == .active else { return }
            try runtimeLifecycle.activate(trustID)
            let rechecked = try store.peerTrust(id: trustID)
            guard rechecked.state == .active,
                  rechecked.fingerprint == current.fingerprint else {
                throw TLProductError.staleState(
                    "The peer trust changed during active reconciliation.")
            }
        }
    }

    private func rememberActiveRetry(_ trustID: UUID) {
        activeRetryLock.lock()
        activeRetryTrustIDs.insert(trustID)
        activeRetryLock.unlock()
    }

    private func forgetActiveRetry(_ trustID: UUID) {
        activeRetryLock.lock()
        activeRetryTrustIDs.remove(trustID)
        activeRetryLock.unlock()
    }
}

struct RotorFSPeerRevocationMaintenanceAttempt {
    let peer: TLPeerTrust
    let remoteFailure: String?
}

final class RotorFSPeerRevocationMaintainer: @unchecked Sendable {
    /// Sends the revoke notice for this epoch under this transaction, over
    /// the links the reach allows, and returns when the other Mac
    /// acknowledged it.
    typealias RemoteRevoke = @Sendable (
        TLPeerTrust, UUID, RotorFSPeerControlRouteReach
    ) throws -> Date

    private let store: TLProductStore
    private let runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle
    private let remoteRevoke: RemoteRevoke
    private let operationCoordinator: RotorFSPeerTrustOperationCoordinator
    private let rotationSlot: @Sendable () -> UInt64
    private static let maximumAttemptsPerPass = 32
    private static let rotationInterval: TimeInterval = 30

    init(
        store: TLProductStore,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        remoteRevoke: @escaping RemoteRevoke,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator(),
        rotationSlot: (@Sendable () -> UInt64)? = nil
    ) {
        self.store = store
        self.runtimeLifecycle = runtimeLifecycle
        self.remoteRevoke = remoteRevoke
        self.operationCoordinator = operationCoordinator
        self.rotationSlot = rotationSlot ?? {
            UInt64(max(0, floor(
                Date().timeIntervalSince1970 / Self.rotationInterval)))
        }
    }

    /// Fail-closed startup pass: every durably revoking epoch has its
    /// local runtime removal completed before the server begins
    /// serving, mirroring the active-trust restart reconciliation. The
    /// remote revoke and acknowledgment stay background maintenance so
    /// an offline peer cannot delay startup.
    @discardableResult
    func reconcileRevokingTrustsAfterRestart() throws -> [
        RotorFSPeerRuntimeRecoveryFailure
    ] {
        let trustIDs = try store.load().peerTrusts.filter {
            $0.state == .revoking
        }.map(\.id).sorted { $0.uuidString < $1.uuidString }
        var failures = [RotorFSPeerRuntimeRecoveryFailure]()
        for trustID in trustIDs {
            do {
                _ = try operationCoordinator.ensureRevoked(
                    store: store, runtimeLifecycle: runtimeLifecycle,
                    trustID: trustID, allowActiveTransition: false)
            } catch {
                failures.append(RotorFSPeerRuntimeRecoveryFailure(
                    trustID: trustID,
                    detail: String(error.localizedDescription.prefix(
                        RotorFSPeerControlConstants.maximumDetailBytes))))
            }
        }
        return failures
    }

    @discardableResult
    func attempt(trustID: UUID) throws
        -> RotorFSPeerRevocationMaintenanceAttempt
    {
        let locallyRevoked = try operationCoordinator.ensureRevoked(
            store: store, runtimeLifecycle: runtimeLifecycle,
            trustID: trustID, allowActiveTransition: false)
        return try operationCoordinator.withRemoteOperation(
            trustID: trustID
        ) {
            var peer = try store.peerTrust(id: trustID)
            guard peer.state == .revoked else {
                throw TLProductError.staleState(
                    "The peer trust changed before remote revocation.")
            }
            guard peer.remoteRevocationAcknowledgedAt == nil else {
                return RotorFSPeerRevocationMaintenanceAttempt(
                    peer: peer, remoteFailure: nil)
            }
            let transactionID = RotorFSPeerRevocationTransactionID.make(
                for: peer.id)
            let reach: RotorFSPeerControlRouteReach =
                Self.noticeCrossesNetworks(peer, at: Date())
                    ? .anyLink : .cable
            do {
                let acknowledgedAt = try remoteRevoke(
                    peer, transactionID, reach)
                peer = try store.acknowledgePeerRevocation(
                    id: peer.id, at: acknowledgedAt)
                return RotorFSPeerRevocationMaintenanceAttempt(
                    peer: peer, remoteFailure: nil)
            } catch {
                if let current = try? store.peerTrust(id: trustID),
                   current.state == .revoked {
                    peer = current
                    if current.remoteRevocationAcknowledgedAt != nil {
                        return RotorFSPeerRevocationMaintenanceAttempt(
                            peer: current, remoteFailure: nil)
                    }
                } else {
                    peer = locallyRevoked
                }
                return RotorFSPeerRevocationMaintenanceAttempt(
                    peer: peer,
                    remoteFailure: String(error.localizedDescription.prefix(
                        RotorFSPeerControlConstants.maximumDetailBytes)))
            }
        }
    }

    func runPending() {
        let pending: [TLPeerTrust]
        do {
            _ = try store.expirePeerTrustTransactions()
            let configuration = try store.load()
            // A revoked epoch that still holds a saved connection is one
            // whose forget was refused, because a volume from that Mac was
            // still in Finder when trust went away. Revisiting it is how
            // that record leaves once the user ejects; an acknowledged
            // epoch with nothing left to forget is never looked at again.
            let epochsHoldingConnections = Set(
                configuration.connections.map(\.peerTrustID))
            let trustedAgain = Self.trustedAgain(configuration.peerTrusts)
            pending = configuration.peerTrusts.filter {
                $0.state == .revoking ||
                    Self.awaitsAcknowledgment(
                        $0, trustedAgain: trustedAgain) ||
                    ($0.state == .revoked &&
                        epochsHoldingConnections.contains($0.id))
            }.sorted { $0.id.uuidString < $1.id.uuidString }
        } catch {
            return
        }
        guard !pending.isEmpty else { return }
        let count = min(Self.maximumAttemptsPerPass, pending.count)
        let slot = Int(rotationSlot() % UInt64(pending.count))
        let start = (slot * (Self.maximumAttemptsPerPass % pending.count)) %
            pending.count
        let peers = (0..<count).map {
            pending[(start + $0) % pending.count]
        }
        for peer in peers {
            _ = try? attempt(trustID: peer.id)
        }
    }

    /// The Macs this one trusts under an active epoch, for
    /// `awaitsAcknowledgment`.
    static func trustedAgain(
        _ trusts: [TLPeerTrust]
    ) -> Set<TLSPKIFingerprint> {
        Set(trusts.filter { $0.state == .active }.map(\.fingerprint))
    }

    /// Whether a removal still waits for the other Mac to acknowledge it:
    /// a revoked epoch it has not acknowledged. A revoked epoch whose Mac
    /// this one trusts again under a newer active epoch needs no
    /// confirmation from it any more: that Mac took part in preparing the
    /// newer epoch, which it refuses while it still holds an unfinished
    /// epoch for this Mac, so it no longer holds the old one. Asking would
    /// never end when that Mac lost its record of the old epoch — a reset
    /// erases it — because the request names an epoch it cannot find.
    /// The maintenance pass and the Ethernet and Wi-Fi listeners read this
    /// one rule.
    static func awaitsAcknowledgment(
        _ trust: TLPeerTrust, trustedAgain: Set<TLSPKIFingerprint>
    ) -> Bool {
        trust.state == .revoked &&
            trust.remoteRevocationAcknowledgedAt == nil &&
            !trustedAgain.contains(trust.fingerprint)
    }

    /// Whether the notice of this removal still goes out on Ethernet and
    /// Wi-Fi as well as the cable: for
    /// `RotorFSPeerControlStoreService.unacknowledgedRemovalWindow` after
    /// this Mac revoked it, the time its listeners there stay open for
    /// it. After that the pass offers the notice on the cable alone,
    /// where this Mac announces itself whatever it trusts. A Mac that was
    /// reset or erased, or that RotorFS was removed from, never
    /// acknowledges, and without the bound this Mac would browse every
    /// network for it, and dial its saved addresses there, every thirty
    /// seconds for good, which tells anyone listening that it runs RotorFS
    /// while it trusts no Mac at all. The other Mac still learns of the
    /// removal the next time a cable joins the two, or when someone
    /// unpairs this Mac there.
    /// A removal with no revocation time is past it.
    static func noticeCrossesNetworks(
        _ trust: TLPeerTrust, at now: Date
    ) -> Bool {
        guard let revokedAt = trust.revokedAt else { return false }
        return now.timeIntervalSince(revokedAt) <
            RotorFSPeerControlStoreService.unacknowledgedRemovalWindow
    }

    static func live(
        store: TLProductStore, identity: SecIdentity,
        localFingerprint: TLSPKIFingerprint,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator()
    ) -> RotorFSPeerRevocationMaintainer {
        let identity = RotorFSPeerControlIdentityBox(identity)
        return RotorFSPeerRevocationMaintainer(
            store: store, runtimeLifecycle: runtimeLifecycle,
            remoteRevoke: { peer, transactionID, reach in
                let client = try RotorFSPeerControlClient(
                    trustedPeer: RotorFSPeerControlStoreService.wirePeer(peer),
                    identity: identity.value, requireActive: false,
                    reach: reach)
                defer { client.cancel() }
                let remote = try client.revoke(
                    RotorFSPeerControlRevokeRequest(
                        transactionID: transactionID, trustID: peer.id,
                        peerFingerprint: localFingerprint.rawValue))
                guard remote.transactionID == transactionID,
                      remote.trustID == peer.id,
                      remote.phase == .revoked else {
                    throw RotorFSPeerControlClientError.unexpectedResponse(
                        "the remote peer did not confirm the exact revocation")
                }
                let acknowledgedAt = Date()
                let acknowledgement = try client.revokeAck(
                    RotorFSPeerControlRevokeAcknowledgement(
                        transactionID: transactionID, trustID: peer.id,
                        revokedAt: peer.revokedAt ?? acknowledgedAt))
                guard acknowledgement.transactionID == transactionID,
                      acknowledgement.trustID == peer.id,
                      acknowledgement.phase == .revoked else {
                    throw RotorFSPeerControlClientError.unexpectedResponse(
                        "the remote peer did not acknowledge the exact revocation")
                }
                return acknowledgedAt
            }, operationCoordinator: operationCoordinator)
    }
}

/// Who answers a trust request on this Mac. Production is `interactive`:
/// the request waits for the person at the responder. The other three
/// answer for a responder with no person to ask: it approves or declines
/// at once, or holds the request unanswered, exactly as a person would.
/// This Mac's Thunderbolt ports as a Mac it is paired with is told them
/// (`RotorFSPeerPort`): which receptacle each is, where it is on the
/// chassis, its hardware address and whether the user turned it off for
/// RotorFS.
enum RotorFSLocalPortLayout {
    /// The list for `ports`, whose interfaces have the hardware addresses
    /// `addresses` gives by name, with the receptacles in `off` turned off.
    /// An address that is not a port's own, such as the one macOS shows a
    /// process it will not tell, is left out.
    static func ports(
        _ ports: [RotorFSThunderboltPort], addresses: [String: String],
        off: Set<Int>
    ) -> [RotorFSPeerPort] {
        ports.prefix(RotorFSPeerControlConstants.maximumCatalogPorts).map { port in
            RotorFSPeerPort(
                receptacle: port.receptacle,
                face: port.position?.face.rawValue,
                slot: port.position?.slot.rawValue,
                linkLayerAddress: addresses[port.interfaceName]
                    .flatMap(RotorFSPeerLinkLayerAddress.canonical),
                isOff: off.contains(port.receptacle))
        }
    }

    /// This Mac's list now, or nil when its ports cannot be read: one
    /// reading of the registry and the interfaces for each catalog a paired
    /// Mac asks for, which is once a quarter of a minute a Mac at most.
    ///
    /// A port is off in it once the core makes no new use of that port
    /// (`RotorFSFolderPorts`), and not as soon as the preference says so.
    /// The other Mac hands its folders over when it reads that a port went
    /// off, and a handover that came before the core refused the port would
    /// land on the same cable again.
    static let live: @Sendable () -> [RotorFSPeerPort]? = {
        guard let described = RotorFSThunderboltPorts.read() else {
            return nil
        }
        let interfaces = RotorFSInterfaceSnapshot.read()?.interfaces ?? [:]
        let interfacesOff = RotorFSFolderPorts.shared.interfacesOff
        return ports(
            described,
            addresses: interfaces.compactMapValues(\.linkLayerAddress),
            off: Set(described.filter { interfacesOff.contains($0.interfaceName) }
                .map(\.receptacle)))
    }
}

extension RotorFSPeerControlCatalog {
    /// The catalog as it is sent: with its port list where that list keeps
    /// its bounds, and without it otherwise.
    var sendable: RotorFSPeerControlCatalog {
        var catalog = self
        catalog.ports = validPorts
        return catalog
    }
}

enum RotorFSPeerTrustApprovalPolicy: String, Equatable, Sendable {
    case interactive
    case autoApprove
    case autoDecline
    case stall

    /// Whether a prepare marks its epoch as unanswered. Only an
    /// auto-approving responder commits without being asked.
    var holdsPreparedEpoch: Bool { self != .autoApprove }
}

final class RotorFSPeerControlStoreService: @unchecked Sendable {
    /// A trust request nobody has polled for this long has lost its
    /// requester — cancelled, quit, or unplugged — so the responder
    /// withdraws it rather than leaving a sheet up for a Mac that is no
    /// longer asking.
    static let unpolledRequestWithdrawalInterval: TimeInterval = 15

    private let storage: RotorFSPeerControlStoreBox
    private let metadata: RotorFSPeerControlServerMetadata
    private let shareAvailability: @Sendable () throws -> [
        UUID: RotorFSPeerControlShareAvailability
    ]
    private let proofCoordinator: RotorFSPeerPhysicalProofServerCoordinator
    private let bindingResolver: RotorFSPeerProofResponderBindingResolver
    private let runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle
    private let operationCoordinator: RotorFSPeerTrustOperationCoordinator
    private let approvalPolicy: RotorFSPeerTrustApprovalPolicy
    /// The live mount table, one saved connection at a time, for the
    /// volume fence Trust stands behind. The process supplies the reader
    /// the trust verbs use.
    private let mounts: @Sendable (UUID) -> TLMountTable
    /// This Mac's Thunderbolt ports as a paired Mac is told them, or nil
    /// where this service is not told them itself.
    private let portLayout: @Sendable () -> [RotorFSPeerPort]?
    /// When each unanswered request was last asked after. Runtime only:
    /// a responder that restarts has no in-flight requester to remember,
    /// and the first pass after the restart starts the count again.
    private let requestPollLock = NSLock()
    private var requestPolls: [UUID: Date] = [:]
    /// The requests this server has already announced, so a person is
    /// asked once rather than on every poll of the wait. Kept to the
    /// requests that are still waiting: every entry whose epoch has
    /// stopped waiting — approved, committed, declined, or swept by the
    /// expiry — leaves through `endAnnouncedRequest`, so a server that has
    /// answered requests for weeks remembers only the ones still on
    /// screen, and the announcement of each one is undone exactly once.
    private var announcedRequests: Set<UUID> = []
    private let offCableLock = NSLock()
    private var lastAdmitsPeersOffCable = false

    init(
        store: TLProductStore,
        metadata: RotorFSPeerControlServerMetadata,
        shareAvailability: @escaping @Sendable () throws -> [
            UUID: RotorFSPeerControlShareAvailability
        ],
        proofCoordinator: RotorFSPeerPhysicalProofServerCoordinator,
        bindingResolver: RotorFSPeerProofResponderBindingResolver,
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        operationCoordinator: RotorFSPeerTrustOperationCoordinator =
            RotorFSPeerTrustOperationCoordinator(),
        portLayout: @escaping @Sendable () -> [RotorFSPeerPort]? = { nil },
        approvalPolicy: RotorFSPeerTrustApprovalPolicy = .interactive,
        mounts: @escaping @Sendable (UUID) -> TLMountTable = {
            TLMountSafety.findExactMounts(connectionID: $0)
        }
    ) {
        self.portLayout = portLayout
        self.storage = RotorFSPeerControlStoreBox(store)
        self.metadata = metadata
        self.shareAvailability = shareAvailability
        self.proofCoordinator = proofCoordinator
        self.bindingResolver = bindingResolver
        self.runtimeLifecycle = runtimeLifecycle
        self.operationCoordinator = operationCoordinator
        self.approvalPolicy = approvalPolicy
        self.mounts = mounts
    }

    /// This service's two answers, for the process that hosts it.
    var requestAnswers: RotorFSPeerTrustRequestAnswers {
        RotorFSPeerTrustRequestAnswers(
            approve: { [weak self] trustID in
                guard let self else {
                    throw RotorFSPeerControlServerError.listener(
                        "the trust request service ended")
                }
                return try self.approvePendingTrust(trustID: trustID)
            },
            decline: { [weak self] trustID in
                guard let self else {
                    throw RotorFSPeerControlServerError.listener(
                        "the trust request service ended")
                }
                return try self.declinePendingTrust(trustID: trustID)
            })
    }

    var accessPolicy: RotorFSPeerControlServerAccessPolicy {
        RotorFSPeerControlServerAccessPolicy(peerTrust: { [weak self] id, fp in
            guard let self else { return nil }
            return try self.peerTrust(id, fp)
        }, standalonePairingAllowed: {
            RotorFSThunderboltInterfaces.matching(context: $0) != nil
        }, admitsPeersOffCable: { [weak self] in
            self?.admitsPeersOffCable() ?? false
        })
    }

    /// How long a removal the other Mac has acknowledged still keeps
    /// Ethernet and Wi-Fi open. The acknowledgment is recorded here before
    /// its reply reaches the other Mac, which retries every thirty seconds
    /// until a reply does, so a reply lost on its way back gets ten tries
    /// rather than none.
    static let acknowledgedRemovalGrace: TimeInterval = 5 * 60

    /// How long a removal the other Mac has not acknowledged keeps
    /// Ethernet and Wi-Fi open, from the moment it was revoked here, and
    /// keeps the maintenance pass asking for it there. A Mac that was
    /// reset, erased or given away never acknowledges, and without a bound
    /// this Mac would announce itself, answer on port 19819 and ask for
    /// that Mac on every network for good while trusting no Mac. After it
    /// the pass offers the notice on the cable alone
    /// (`RotorFSPeerRevocationMaintainer.noticeCrossesNetworks`).
    static let unacknowledgedRemovalWindow: TimeInterval = 24 * 60 * 60

    /// The trusts as `admitsPeersOffCable` last read them. A pass that
    /// cannot read them keeps that answer, so neither a configuration
    /// another process holds locked nor a failed read closes and reopens
    /// every Ethernet and Wi-Fi listener, and the refresh that asked waits
    /// at most a second for the lock.
    private func admitsPeersOffCable() -> Bool {
        let deadline = Date().addingTimeInterval(1)
        let configuration = try? storage.store.load(
            givingUpWhen: { Date() >= deadline })
        offCableLock.lock()
        defer { offCableLock.unlock() }
        if let configuration {
            lastAdmitsPeersOffCable = Self.admitsPeersOffCable(
                configuration.peerTrusts, at: Date())
        }
        return lastAdmitsPeersOffCable
    }

    /// Whether any of these trusts may still need peer control off the
    /// cable: one that is active or awaiting its confirmation, which the
    /// other Mac reaches for catalogs and status, or a removal whose
    /// notice and acknowledgment still cross the network: until the other
    /// Mac has acknowledged it and the grace for a lost reply has passed,
    /// and for at most `unacknowledgedRemovalWindow` after the revocation
    /// while it has not. A removal the maintenance pass no longer asks
    /// about, because this Mac trusts that Mac again, keeps nothing open.
    /// A revoking trust is the local step before revoked, which the next
    /// start or maintenance pass completes. A prepared trust pairs on the
    /// cable.
    static func admitsPeersOffCable(
        _ trusts: [TLPeerTrust], at now: Date
    ) -> Bool {
        let trustedAgain = RotorFSPeerRevocationMaintainer.trustedAgain(
            trusts)
        return trusts.contains { trust in
            switch trust.state {
            case .prepared:
                return false
            case .activePendingConfirmation, .active, .revoking:
                return true
            case .revoked:
                if let acknowledged = trust.remoteRevocationAcknowledgedAt {
                    return now.timeIntervalSince(acknowledged) <
                        acknowledgedRemovalGrace
                }
                return RotorFSPeerRevocationMaintainer.awaitsAcknowledgment(
                        trust, trustedAgain: trustedAgain) &&
                    RotorFSPeerRevocationMaintainer.noticeCrossesNetworks(
                        trust, at: now)
            }
        }
    }

    var handler: RotorFSPeerControlServiceHandler {
        RotorFSPeerControlServiceHandler(handlers:
            RotorFSPeerControlServiceHandlers(
                peerTrust: { [weak self] id, fp in
                    guard let self else { return nil }
                    return try self.peerTrust(id, fp)
                },
                describe: { [metadata] _ in metadata.description },
                catalog: { [weak self] _ in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the catalog service ended")
                    }
                    return try self.catalog()
                },
                prepare: { [weak self] context, request, beforeCommit in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the transaction service ended")
                    }
                    return try self.prepare(
                        request, context: context,
                        beforeCommit: beforeCommit)
                },
                commit: { [weak self] context, request, beforeCommit in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the transaction service ended")
                    }
                    return try self.commit(
                        request, context: context,
                        beforeCommit: beforeCommit)
                },
                status: { [weak self] context, reference in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the transaction service ended")
                    }
                    return try self.status(
                        reference, context: context)
                },
                resolve: { [weak self] context, reference in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the transaction service ended")
                    }
                    return try self.resolve(reference, context: context)
                },
                revoke: { [weak self] context, request in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the revocation service ended")
                    }
                    return try self.revoke(request, context: context)
                },
                revokeAck: { [weak self] context, acknowledgement in
                    guard let self else {
                        throw RotorFSPeerControlServerError.listener(
                            "the revocation service ended")
                    }
                    return try self.acknowledge(
                        acknowledgement, context: context)
                }, standalonePairingAllowed: {
                    RotorFSThunderboltInterfaces.matching(context: $0) != nil
                }, peerPorts: { context, ports in
                    RotorFSPeerPortLayouts.shared.record(
                        fingerprint: context.fingerprint, ports: ports)
                }))
    }

    /// Trust: the person here answered the request, so the requester's
    /// next commit goes through. Idempotent — the question can be
    /// answered from the sheet and from the menu bar, and an epoch that
    /// is already active was answered long ago — and serialized with
    /// this epoch's commit and resolve. A request that expired or was
    /// withdrawn while the sheet stood is nil rather than a failure: the
    /// person answered a question that had already gone, which is what
    /// Don't Trust reports too.
    ///
    /// The answer stands behind the same volume fence the Mac that
    /// presses Trust stands behind: the epoch this request would activate
    /// runs the RDMA peer proof, and a volume this Mac still holds from
    /// that Mac's revoked epoch makes the proof fail inside the helper,
    /// whose own words name no volume. Only the question still
    /// being asked is fenced, so the idempotent second answer to an epoch
    /// that has already stopped waiting stays the no-op it is. The
    /// refusal leaves the mark where it was: the request goes on waiting,
    /// under its own withdrawal and expiry, and the answer given after
    /// the eject settles it.
    @discardableResult
    func approvePendingTrust(trustID: UUID) throws -> RotorFSTrustedPeer? {
        try operationCoordinator.withOperation(trustID: trustID) {
            do {
                let configuration = try storage.store.load()
                if let asked = configuration.peerTrusts.first(where: {
                    $0.id == trustID &&
                        $0.approval == .awaitingLocalApproval
                }) {
                    try TLPeerTrustVolumeFence.requirePreviousVolumeEjected(
                        in: configuration,
                        peerFingerprint: asked.fingerprint, mounts: mounts)
                }
                let peer = RotorFSTrustedPeer(
                    try storage.store.approvePeerTrust(id: trustID))
                // The question is answered, so whatever announced it says
                // so. An answer given elsewhere first — the sheet or the
                // menu bar — leaves this one nothing to report, which is
                // what makes the report one per request.
                endAnnouncedRequest(trustID: trustID)
                return peer
            } catch TLProductError.notFound {
                return nil
            }
        }
    }

    /// Don't Trust: the request and its epoch go together, so nothing of
    /// the refused Mac stays behind and the requester's next poll finds
    /// the transaction gone.
    ///
    /// A refusal answers the question only while it is still being asked,
    /// which is a `prepared` epoch still marked `awaitingLocalApproval`.
    /// Trust can have cleared that mark a moment earlier — from the menu
    /// bar or from the mirror — while the sheet here still stands on the
    /// previous poll's status, and by the time Don't Trust arrives the
    /// requester may already hold a successful commit for that epoch.
    /// Aborting it then would refuse a trust the other Mac considers made:
    /// its resolve would fail and the two Macs would disagree about the
    /// same epoch. So an epoch that has stopped waiting — approved,
    /// committed, or active — is reported as a request that is gone,
    /// exactly as one that expired or was withdrawn under the sheet is,
    /// and nothing is aborted; the App's retire arm already handles that
    /// answer.
    ///
    /// The mark and the removal are one store mutation
    /// (`declineAwaitingPeerTrust`), so the answer that clears the mark
    /// cannot land between them: this epoch's operation serializes the
    /// answers this process makes, and the store's own exclusion serializes
    /// them against the other Mac's commit.
    @discardableResult
    func declinePendingTrust(trustID: UUID) throws -> Bool {
        try operationCoordinator.withOperation(trustID: trustID) {
            guard let transaction = try storage.store
                .declineAwaitingPeerTrust(trustID: trustID) else {
                return false
            }
            // The proof helper this request started has nothing left to
            // prove.
            proofCoordinator.cancel(RotorFSPeerControlTransactionReference(
                transactionID: transaction.transactionID, trustID: trustID))
            endAnnouncedRequest(trustID: trustID)
            return true
        }
    }

    /// The withdrawal timer's own answer: a request nobody has polled
    /// for the withdrawal interval has lost its requester, so it stops
    /// asking the person here. A request never polled since this pass
    /// first saw it starts its count now.
    ///
    /// Only a request whose own proof receipt is durable is counted. Until
    /// then the requester is running the RDMA proof this prepare started
    /// and sends nothing at all — a proof slower than the interval would
    /// otherwise be withdrawn from under a person who is about to be
    /// asked — and the transaction's own five-minute expiry is what covers
    /// a requester that never comes back.
    func withdrawUnpolledTrustRequests(at now: Date = Date()) {
        guard let configuration = try? storage.store.load() else { return }
        let awaiting = configuration.peerTrusts.filter { peer in
            peer.approval == .awaitingLocalApproval &&
                configuration.peerTrustTransactions.contains {
                    $0.trustID == peer.id &&
                        $0.localPreparationReceipt != nil
                }
        }.map(\.id)
        let awaitingIDs = Set(awaiting)
        requestPollLock.lock()
        requestPolls = requestPolls.filter { awaitingIDs.contains($0.key) }
        // An epoch that no longer waits is never announced again — the
        // announcement asks that of the epoch itself on every poll — so
        // dropping its mark here costs nothing and bounds both maps by
        // the requests actually in flight. It is also the only place the
        // two endings nobody calls a verb for are noticed: the expiry
        // that swept the request, and the commit the answer freed.
        let ended = announcedRequests.subtracting(awaitingIDs)
        announcedRequests.formIntersection(awaitingIDs)
        var withdrawn = [UUID]()
        for trustID in awaiting {
            guard let polled = requestPolls[trustID] else {
                requestPolls[trustID] = now
                continue
            }
            if now.timeIntervalSince(polled) >=
                Self.unpolledRequestWithdrawalInterval {
                withdrawn.append(trustID)
            }
        }
        requestPollLock.unlock()
        for trustID in ended.sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            runtimeLifecycle.trustRequestEnded(trustID)
        }
        // The withdrawal is the same refusal the person's Don't Trust is,
        // and takes the same epoch's operation: a request approved
        // between the stamp read above and this line has stopped waiting
        // and is left alone.
        for trustID in withdrawn.sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            _ = try? declinePendingTrust(trustID: trustID)
        }
    }

    /// An auto-declining responder's refusal, on the poll that asks after
    /// the request.
    /// The pre-check is what keeps a poll of an epoch that has stopped
    /// waiting from taking that epoch's operation at all; the refusal
    /// itself requires the same mark again, under that operation.
    private func declineIfAwaiting(trustID: UUID) throws {
        guard (try? storage.store.peerTrust(id: trustID))?.approval ==
                .awaitingLocalApproval else { return }
        _ = try declinePendingTrust(trustID: trustID)
    }

    private func noteRequestPoll(trustID: UUID, at date: Date) {
        requestPollLock.lock()
        requestPolls[trustID] = date
        requestPollLock.unlock()
    }

    /// The end of an announced request, reported once. `announcedRequests`
    /// holds exactly the requests whose announcement may still be standing
    /// somewhere — a banner in Notification Center, on the Mac whose
    /// RotorFS was not running to ask — so the entry leaving that set is
    /// the ending, whichever path reaches it first: the answer, the
    /// refusal, the withdrawal that stands in for one, or the pass that
    /// finds an epoch which has stopped waiting. The paths after it find
    /// nothing left to report. The poll stamp goes with it, because a
    /// request that has stopped waiting is one nobody asks after any more.
    ///
    /// The report runs outside the lock: on the Agent it reaches the
    /// notification center, and this lock is the one every poll of every
    /// request takes.
    private func endAnnouncedRequest(trustID: UUID) {
        requestPollLock.lock()
        requestPolls[trustID] = nil
        let announced = announcedRequests.remove(trustID) != nil
        requestPollLock.unlock()
        guard announced else { return }
        runtimeLifecycle.trustRequestEnded(trustID)
    }

    /// Whether this request still owes its announcement. A responder that
    /// restarts mid-request announces it once more, which is the right
    /// side to err on: the person may have missed the first one, and the
    /// App's own sheet is what carries an unanswered request anyway.
    private func noteRequestAnnounced(trustID: UUID) -> Bool {
        requestPollLock.lock()
        defer { requestPollLock.unlock() }
        return announcedRequests.insert(trustID).inserted
    }

    private func peerTrust(
        _ trustID: UUID?, _ fingerprint: String?
    ) throws -> RotorFSTrustedPeer? {
        let configuration = try storage.store.load()
        let peers = configuration.peerTrusts.filter { peer in
            (trustID == nil || peer.id == trustID) &&
                (fingerprint == nil || peer.fingerprint.rawValue == fingerprint)
        }
        if trustID != nil {
            guard let peer = peers.first, peers.count == 1 else { return nil }
            return Self.wirePeer(peer)
        }
        let active = peers.filter { $0.state == .active }
        if active.count == 1 { return Self.wirePeer(active[0]) }
        guard active.isEmpty else { return nil }
        let recoverablePending = peers.filter { peer in
            peer.state == .activePendingConfirmation &&
                configuration.peerTrustTransactions.contains { transaction in
                    transaction.trustID == peer.id &&
                        transaction.hasCompleteActivationTranscript &&
                        transaction.peerFingerprint == peer.fingerprint
                }
        }
        if recoverablePending.count == 1 {
            return Self.wirePeer(recoverablePending[0])
        }
        guard recoverablePending.isEmpty else { return nil }
        let revocation = peers.filter {
            $0.state == .revoking || $0.state == .revoked
        }.sorted {
            if $0.state != $1.state { return $0.state == .revoking }
            return $0.createdAt > $1.createdAt
        }
        return revocation.first.map(Self.wirePeer)
    }

    private func catalog() throws -> RotorFSPeerControlCatalog {
        let runtime: [UUID: RotorFSPeerControlShareAvailability]
        let runtimeUnavailable: Bool
        do {
            runtime = try shareAvailability()
            runtimeUnavailable = false
        } catch {
            runtime = [:]
            runtimeUnavailable = true
        }
        let shares = try storage.store.load().shares.sorted {
            if $0.name.localizedCaseInsensitiveCompare($1.name) != .orderedSame {
                return $0.name.localizedCaseInsensitiveCompare($1.name) ==
                    .orderedAscending
            }
            return $0.id.uuidString < $1.id.uuidString
        }.prefix(RotorFSPeerControlConstants.maximumCatalogShares).map { share in
            let desiredRunning = share.desiredState == .running
            let observed = runtime[share.id]
            let available = desiredRunning && observed?.available == true
            let reason: String?
            if !desiredRunning {
                reason = "The other Mac isn't sharing it."
            } else if runtimeUnavailable {
                reason = "Sharing isn't available on the other Mac right now."
            } else {
                reason = observed?.unavailableReason ??
                    "The other Mac isn't serving it right now."
            }
            return RotorFSRemoteShare(
                id: share.id, name: share.name, port: share.port,
                access: share.readOnly ? .readOnly : .readWrite,
                desiredState: desiredRunning ? .running : .stopped,
                available: available,
                unavailableReason: available ? nil : reason)
        }
        // A list this Mac could not vouch for is left out: the folders are
        // what the catalog is for.
        return RotorFSPeerControlCatalog(
            revision: UInt64(shares.count), observedAt: Date(),
            shares: Array(shares), ports: portLayout()).sendable
    }

    private func prepare(
        _ request: RotorFSPeerControlPrepareRequest,
        context: RotorFSPeerAuthenticatedContext,
        beforeCommit: @escaping @Sendable () throws -> Void
    ) throws -> RotorFSPeerControlPrepareResult {
        let now = Date()
        guard request.expiresAt > now,
              request.expiresAt <= now.addingTimeInterval(
                RotorFSPeerControlConstants.maximumTransactionLifetime),
              request.expiresAt.timeIntervalSince(request.createdAt) <=
                RotorFSPeerControlConstants.maximumTransactionLifetime,
              request.requesterFingerprint == context.fingerprint,
              request.responderFingerprint == metadata.identityFingerprint,
              request.responderName == metadata.displayName else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the prepared trust identities or epoch do not match")
        }
        let binding = try bindingResolver.resolve(context, request)
        let peerFingerprint = try TLSPKIFingerprint(
            request.requesterFingerprint)
        let localFingerprint = try TLSPKIFingerprint(
            metadata.identityFingerprint)
        let transaction = TLPeerTrustTransaction(
            transactionID: request.transactionID,
            trustID: request.proposedTrustID,
            localFingerprint: localFingerprint,
            localName: metadata.displayName,
            peerFingerprint: peerFingerprint,
            peerName: request.requesterName,
            physicalAddress: binding.peerAddress,
            peerLinkLayerAddress: binding.peerLinkLayerAddress,
            bridgeMember: binding.bridgeMember,
            rdmaDevice: binding.rdmaDevice,
            peerRDMACertificateFingerprint: peerFingerprint,
            physicalProofChallenge: request.physicalProofChallenge,
            localPreparationReceipt: nil,
            remotePreparationReceipt: nil,
            localActivationCommitment: nil,
            remoteActivationCommitment: nil,
            createdAt: request.createdAt,
            expiresAt: request.expiresAt)
        let route = TLPeerRouteHint(
            host: binding.peerAddress,
            controlPort: RotorFSPeerControlConstants.controlPort,
            directAddress: binding.peerAddress,
            rdmaDevice: binding.rdmaDevice,
            authenticatedAt: now,
            // The binding is the physical peer on the bridge with its RDMA
            // device: this route is the cable.
            linkClass: .thunderbolt)
        let saved = try storage.store.preparePeerTrustTransaction(
            transaction, routeHint: route, at: now,
            approval: approvalPolicy.holdsPreparedEpoch
                ? .awaitingLocalApproval : nil,
            beforeCommit: beforeCommit)
        // The withdrawal clock does not start here. What the requester
        // does next is run the RDMA proof against the helper prepared
        // below, which takes as long as the physical link takes and sends
        // no control request while it runs; a clock started at the prepare
        // would withdraw a valid request whose proof outlasted the
        // interval and cancel the helper proving it. The clock starts on
        // the status poll that lands this responder's own proof receipt,
        // which is the moment the question becomes a real one and the
        // banner asks it. Until then the transaction's five-minute expiry
        // covers a requester that never comes back.
        if let superseded = saved.supersededTransaction {
            proofCoordinator.cancel(RotorFSPeerControlTransactionReference(
                transactionID: superseded.transactionID,
                trustID: superseded.trustID))
        }
        let descriptor: RotorFSPeerPhysicalProofDescriptor
        do {
            descriptor = try proofCoordinator.prepare(
                transaction: saved.transaction,
                bindAddress: binding.localAddress, now: now)
        } catch {
            retireUnprovedRequest(saved, transactionID: request.transactionID)
            throw error
        }
        return RotorFSPeerControlPrepareResult(
            transaction: Self.wireTransaction(
                saved.transaction, peer: saved.peer),
            peer: Self.wirePeer(saved.peer), physicalProof: descriptor)
    }

    /// A prepare whose proof never started takes back what it wrote. The
    /// store write above created the epoch already marked
    /// `awaitingLocalApproval`, because the commit gate reads that mark
    /// and a commit that arrives without a single status poll must still
    /// be refused; the mark therefore cannot wait for the proof. But the
    /// requester is answered with the failure rather than a transaction,
    /// so nobody will ever prove or commit this one. Left behind, it sits
    /// here for the full five minutes as a request whose proof receipt can
    /// never land — which is exactly the request the withdrawal timer does
    /// not count, so nothing else would retire it either.
    ///
    /// Only this request's own unproved epoch goes, and only while it is
    /// still this one's. A prepare answered with another attempt's
    /// transaction — the arbitration above — is not this one's to remove,
    /// and neither is an epoch a retry has carried further. A requester
    /// whose prepare response was lost asks again with the same retained
    /// reference: that retry re-enters the prepare above, keeps the epoch
    /// it finds, and starts a proof helper of its own, all while this
    /// invocation is still waiting for a helper it will never get. The
    /// rows it then leaves behind are the retry's request, and the proof
    /// entry under them is the retry's helper. So the state is read where
    /// it can be acted on: the coordinator says whether a helper stands
    /// for this transaction, which after a failed `prepare` is never this
    /// invocation's own, and the store removes the rows only if they are
    /// still a prepared epoch with this prepare's own mark, this
    /// invocation's transaction, and no durable receipt — one mutation,
    /// with nothing between the reading and the removal. The proof helper
    /// is cancelled only for a request actually taken back.
    ///
    /// What this cannot see from here is a retry between its own store
    /// write and its helper becoming ready, which has no proof entry yet
    /// to stand for it. That window is the narrow one, and it is the same
    /// one the requester already recovers from: it asks after a
    /// transaction the responder no longer holds, which is the answer
    /// that starts the attempt afresh.
    private func retireUnprovedRequest(
        _ saved: TLPeerTrustPreparationResult, transactionID: UUID
    ) {
        guard saved.transaction.transactionID == transactionID else { return }
        // The removal is the refusal the person here would have made,
        // made for them, so it takes this epoch's own operation exactly
        // as Don't Trust does and takes the request's poll and
        // announcement bookkeeping with it.
        operationCoordinator.withOperation(trustID: saved.peer.id) {
            guard !proofCoordinator.holdsProof(
                transactionID: transactionID) else { return }
            guard let retired = try? storage.store
                .retireUnprovedPeerTrustPreparation(
                    transactionID: transactionID, trustID: saved.peer.id,
                    approval: approvalPolicy.holdsPreparedEpoch
                        ? .awaitingLocalApproval : nil) else { return }
            proofCoordinator.cancel(RotorFSPeerControlTransactionReference(
                transactionID: retired.transactionID,
                trustID: retired.trustID))
            // A request taken back before its proof landed was never
            // announced — the announcement waits for the receipt — so
            // this reports nothing in practice and keeps the rule whole:
            // an announcement outlives no request.
            endAnnouncedRequest(trustID: retired.trustID)
        }
    }

    private func commit(
        _ request: RotorFSPeerControlCommitRequest,
        context: RotorFSPeerAuthenticatedContext,
        beforeCommit: @escaping @Sendable () throws -> Void
    ) throws -> RotorFSPeerControlTransactionState {
        let now = Date()
        var (transaction, _) = try boundTransaction(
            request.reference, context: context, at: now)
        try proofCoordinator.synchronize(
            request.reference, expiresAt: transaction.expiresAt, now: now)
        (transaction, _) = try boundTransaction(
            request.reference, context: context, at: now)
        guard transaction.localPreparationReceipt != nil,
              request.physicalProofReceipt.transactionID ==
                transaction.transactionID,
              request.physicalProofReceipt.trustID == transaction.trustID,
              request.physicalProofReceipt.peerCertificateFingerprint ==
                transaction.localFingerprint.rawValue else {
            throw RotorFSPeerPhysicalProofError.invalidReceipt(
                "the result from the other Mac didn’t match this pairing")
        }
        transaction.remotePreparationReceipt =
            request.physicalProofReceipt.receiptID
        transaction.remoteActivationCommitment =
            request.requesterActivationCommitment
        if transaction.localActivationCommitment == nil {
            transaction.localActivationCommitment = Self.freshProofID(
                excluding: [
                    transaction.transactionID, transaction.trustID,
                    transaction.localPreparationReceipt,
                    transaction.remotePreparationReceipt,
                    transaction.remoteActivationCommitment,
                ].compactMap { $0 })
        }
        let committed = try storage.store.commitPeerTrustActivation(
            transaction, at: now, beforeCommit: beforeCommit)
        proofCoordinator.cancel(request.reference)
        return Self.wireTransaction(
            committed.transaction, peer: committed.peer)
    }

    private func status(
        _ reference: RotorFSPeerControlTransactionReference,
        context: RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlTransactionState {
        if approvalPolicy == .autoDecline {
            // An auto-declining responder answers the request the first
            // time its requester asks after it, so the requester sees
            // the transaction gone rather than a prepare that failed.
            try declineIfAwaiting(trustID: reference.trustID)
        }
        let configuration = try storage.store.load()
        guard configuration.peerTrustTransactions.contains(where: {
            $0.transactionID == reference.transactionID &&
                $0.trustID == reference.trustID
        }) else {
            let hasCollidingTransaction =
                configuration.peerTrustTransactions.contains {
                    $0.transactionID == reference.transactionID ||
                        $0.trustID == reference.trustID
                }
            let hasTrustEpoch = configuration.peerTrusts.contains {
                $0.id == reference.trustID
            }
            guard !hasCollidingTransaction, !hasTrustEpoch else {
                throw RotorFSPeerControlServerError.unauthorized(
                    "the requested status does not match the saved trust epoch")
            }
            throw RotorFSPeerControlServiceError.transactionNotFound
        }
        let now = Date()
        var (transaction, peer) = try boundTransaction(
            reference, context: context, at: now,
            allowExpiredCompleteActivation: true,
            allowExpiredIncompleteStatus: true)
        if transaction.expiresAt <= now &&
                !transaction.hasCompleteActivationTranscript {
            return Self.wireTransaction(
                transaction, peer: peer, phase: .expired)
        }
        if !transaction.hasCompleteActivationTranscript {
            _ = try proofCoordinator.synchronizeIfComplete(
                reference, expiresAt: transaction.expiresAt, now: now)
            (transaction, peer) = try boundTransaction(
                reference, context: context, at: Date(),
                allowExpiredIncompleteStatus: true)
            if transaction.expiresAt <= Date() &&
                    !transaction.hasCompleteActivationTranscript {
                return Self.wireTransaction(
                    transaction, peer: peer, phase: .expired)
            }
        }
        // A durable proof receipt is the moment the question becomes a
        // real one: the code is derivable and the epoch waits on nothing
        // but the answer. That same moment starts the withdrawal clock,
        // and every later poll of the request restarts it — the exact
        // pinned Mac that made the request is asking after it. Both are
        // decided here rather than at the prepare, because between the
        // prepare and this receipt the requester is proving the link and
        // sends nothing. The banner is asked once per request per server
        // run, whichever poll landed the receipt.
        if transaction.localPreparationReceipt != nil,
           peer.approval == .awaitingLocalApproval {
            noteRequestPoll(trustID: reference.trustID, at: Date())
            if noteRequestAnnounced(trustID: peer.id) {
                runtimeLifecycle.trustAwaitsApproval(peer.id)
            }
        }
        return Self.wireTransaction(transaction, peer: peer)
    }

    private func resolve(
        _ reference: RotorFSPeerControlTransactionReference,
        context: RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlResolution {
        try operationCoordinator.withOperation(trustID: reference.trustID) {
            let now = Date()
            _ = try boundTransaction(
                reference, context: context, at: now,
                allowExpiredCompleteActivation: true)
            let resolved = try storage.store.resolvePeerTrustActivation(
                transactionID: reference.transactionID,
                trustID: reference.trustID, at: now)
            if resolved.didBecomeActive {
                runtimeLifecycle.trustDidBecomeActive(resolved.peer.id)
            }
            try runtimeLifecycle.activate(resolved.peer.id)
            let current = try storage.store.peerTrust(id: resolved.peer.id)
            guard current.state == .active,
                  current.fingerprint == resolved.peer.fingerprint else {
                throw TLProductError.staleState(
                    "The trust epoch changed during runtime reconciliation.")
            }
            return RotorFSPeerControlResolution(
                transaction: Self.wireTransaction(
                    resolved.transaction, peer: current),
                peer: Self.wirePeer(current))
        }
    }

    private func boundTransaction(
        _ reference: RotorFSPeerControlTransactionReference,
        context: RotorFSPeerAuthenticatedContext, at date: Date,
        allowExpiredCompleteActivation: Bool = false,
        allowExpiredIncompleteStatus: Bool = false
    ) throws -> (TLPeerTrustTransaction, TLPeerTrust) {
        let configuration = try storage.store.load()
        guard let transaction = configuration.peerTrustTransactions.first(
            where: {
                $0.transactionID == reference.transactionID &&
                    $0.trustID == reference.trustID
            }),
              let peer = configuration.peerTrusts.first(where: {
                $0.id == reference.trustID
              }),
              transaction.peerFingerprint.rawValue == context.fingerprint,
              transaction.peerRDMACertificateFingerprint ==
                transaction.peerFingerprint,
              peer.fingerprint == transaction.peerFingerprint else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the trust transaction epoch, identity, or lifetime does not match")
        }
        let canRecoverCompleteActivation =
            allowExpiredCompleteActivation &&
                transaction.hasCompleteActivationTranscript &&
                (peer.state == .activePendingConfirmation ||
                    peer.state == .active)
        let canReportExpiredPreparation =
            allowExpiredIncompleteStatus &&
                !transaction.hasCompleteActivationTranscript &&
                peer.state == .prepared
        guard transaction.expiresAt > date || canRecoverCompleteActivation ||
                canReportExpiredPreparation else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the trust transaction epoch, identity, or lifetime does not match")
        }
        if transaction.hasCompleteActivationTranscript {
            return (transaction, peer)
        }
        let binding = try bindingResolver.resolveTransaction(
            context, transaction)
        guard binding.peerAddress == transaction.physicalAddress,
              binding.peerLinkLayerAddress ==
                transaction.peerLinkLayerAddress,
              binding.bridgeMember == transaction.bridgeMember,
              binding.rdmaDevice == transaction.rdmaDevice else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the live physical peer no longer matches the trust transcript")
        }
        return (transaction, peer)
    }

    private static func freshProofID(excluding values: [UUID]) -> UUID {
        let excluded = Set(values)
        while true {
            let candidate = UUID()
            if candidate != UUID(
                uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
               !excluded.contains(candidate) {
                return candidate
            }
        }
    }

    private func revoke(
        _ request: RotorFSPeerControlRevokeRequest,
        context: RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlTransactionState {
        let current = try storage.store.peerTrust(id: request.trustID)
        guard current.fingerprint.rawValue == context.fingerprint,
              request.peerFingerprint == context.fingerprint,
              request.transactionID ==
                RotorFSPeerRevocationTransactionID.make(for: request.trustID)
        else {
            throw RotorFSPeerControlServerError.unauthorized(
                "the revocation identity or transaction does not match the trust epoch")
        }
        let peer = try operationCoordinator.ensureRevoked(
            store: storage.store, runtimeLifecycle: runtimeLifecycle,
            trustID: request.trustID, allowActiveTransition: true)
        return Self.revocationTransaction(
            id: request.transactionID, peer: peer)
    }

    private func acknowledge(
        _ acknowledgement: RotorFSPeerControlRevokeAcknowledgement,
        context: RotorFSPeerAuthenticatedContext
    ) throws -> RotorFSPeerControlTransactionState {
        try operationCoordinator.withOperation(
            trustID: acknowledgement.trustID
        ) {
            let current = try storage.store.peerTrust(
                id: acknowledgement.trustID)
            guard current.fingerprint.rawValue == context.fingerprint,
                  acknowledgement.transactionID ==
                    RotorFSPeerRevocationTransactionID.make(
                        for: acknowledgement.trustID),
                  acknowledgement.revokedAt <= Date().addingTimeInterval(
                    RotorFSPeerControlConstants.maximumTransactionLifetime)
            else {
                throw RotorFSPeerControlServerError.unauthorized(
                    "the revocation acknowledgement does not match the trust epoch")
            }
            let peer = try storage.store.acknowledgePeerRevocation(
                id: acknowledgement.trustID,
                at: Date())
            return Self.revocationTransaction(
                id: acknowledgement.transactionID, peer: peer)
        }
    }

    /// The trust row the prepare and resolve responses send to the remote
    /// Mac, and the row the maintainers dial from: identity, state, and
    /// route hints. The hardware model and the last catalog are `status`
    /// fields and never ride a peer-control frame.
    fileprivate static func wirePeer(
        _ peer: TLPeerTrust
    ) -> RotorFSTrustedPeer {
        RotorFSTrustedPeer.remoteRow(peer)
    }

    private static func wireTransaction(
        _ transaction: TLPeerTrustTransaction, peer: TLPeerTrust,
        phase phaseOverride: RotorFSPeerControlTransactionPhase? = nil
    ) -> RotorFSPeerControlTransactionState {
        let phase: RotorFSPeerControlTransactionPhase
        if let phaseOverride {
            phase = phaseOverride
        } else {
            switch peer.state {
            case .prepared: phase = .prepared
            case .activePendingConfirmation: phase = .committed
            case .active: phase = .resolved
            case .revoking: phase = .revoking
            case .revoked: phase = .revoked
            }
        }
        return RotorFSPeerControlTransactionState(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID, phase: phase,
            awaitingApproval: peer.approval == .awaitingLocalApproval,
            requesterPreparationReceipt:
                transaction.remotePreparationReceipt,
            responderPreparationReceipt:
                transaction.localPreparationReceipt,
            requesterActivationCommitment:
                transaction.remoteActivationCommitment,
            responderActivationCommitment:
                transaction.localActivationCommitment,
            updatedAt: peer.activatedAt ?? peer.revokedAt ??
                transaction.createdAt,
            expiresAt: transaction.expiresAt, detail: nil)
    }

    private static func revocationTransaction(
        id: UUID, peer: TLPeerTrust
    ) -> RotorFSPeerControlTransactionState {
        RotorFSPeerControlTransactionState(
            transactionID: id, trustID: peer.id,
            phase: peer.state == .revoked ? .revoked : .revoking,
            requesterPreparationReceipt: nil,
            responderPreparationReceipt: nil,
            requesterActivationCommitment: nil,
            responderActivationCommitment: nil,
            updatedAt: peer.revokedAt ?? Date(), expiresAt: nil,
            detail: nil)
    }
}

enum RotorFSPeerControlServerEntry {
    /// The model this Mac advertises.
    static func localHardwareModel() -> String? {
        return RotorFSHardwareModel.current()
    }

    /// Who answers a trust request on this Mac. Production always asks the
    /// person.
    static func approvalPolicy() -> RotorFSPeerTrustApprovalPolicy {
        return .interactive
    }

    /// `serviceReady` receives this server's answers to trust requests
    /// while it runs, and nil once it ends, so the process hosting it can
    /// answer a request inside the server that holds the epoch.
    static func serve(
        store: TLProductStore, identity: SecIdentity,
        peerIdentity: TLPeerIdentity, localName: String,
        shareAvailability: @escaping @Sendable () throws -> [
            UUID: RotorFSPeerControlShareAvailability
        ],
        runtimeLifecycle: RotorFSPeerControlRuntimeLifecycle,
        stopRequested: @escaping @Sendable () -> Bool,
        sink: RotorFSPeerControlServerSink,
        proofSystem: RotorFSPeerProofHelperSystem,
        serviceReady: @escaping @Sendable (
            RotorFSPeerTrustRequestAnswers?
        ) -> Void = { _ in }
    ) throws {
        let metadata = try RotorFSPeerControlServerMetadata(
            displayName: localName,
            hostName: ProcessInfo.processInfo.hostName,
            identityFingerprint: peerIdentity.fingerprint.rawValue,
            hardwareModel: localHardwareModel())
        let proofCoordinator = RotorFSPeerPhysicalProofServerCoordinator(
            store: store, system: proofSystem)
        let operationCoordinator = RotorFSPeerTrustOperationCoordinator()
        let service = RotorFSPeerControlStoreService(
            store: store, metadata: metadata,
            shareAvailability: shareAvailability,
            proofCoordinator: proofCoordinator,
            bindingResolver: .live,
            runtimeLifecycle: runtimeLifecycle,
            operationCoordinator: operationCoordinator,
            portLayout: RotorFSLocalPortLayout.live,
            approvalPolicy: approvalPolicy())
        // The answers leave with the server: a verb that arrives after it
        // ended finds none rather than mutating a store nothing serves.
        serviceReady(service.requestAnswers)
        defer { serviceReady(nil) }
        let system = try RotorFSPeerControlServerSystem.live(
            identity: identity, accessPolicy: service.accessPolicy,
            sink: sink)
        let server = RotorFSPeerControlServer(
            metadata: metadata, handler: service.handler,
            accessPolicy: service.accessPolicy, system: system,
            diagnostic: sink.diagnostic)
        let activationRecovery =
            RotorFSPeerActivationRecoveryMaintainer.live(
                store: store, identity: identity,
                runtimeLifecycle: runtimeLifecycle,
                operationCoordinator: operationCoordinator)
        // Startup reconciliation can wait on share transitions; a stop
        // requested meanwhile ends the server between its phases.
        guard !stopRequested() else { return }
        let activationFailures = try activationRecovery
            .reconcileActiveTrustsAfterRestart()
        for failure in activationFailures {
            sink.diagnostic(
                "RotorFS could not reconcile active trust " +
                failure.trustID.uuidString.lowercased() + ": " +
                failure.detail)
        }
        let maintainer = RotorFSPeerRevocationMaintainer.live(
            store: store, identity: identity,
            localFingerprint: peerIdentity.fingerprint,
            runtimeLifecycle: runtimeLifecycle,
            operationCoordinator: operationCoordinator)
        guard !stopRequested() else { return }
        let revocationFailures = try maintainer
            .reconcileRevokingTrustsAfterRestart()
        for failure in revocationFailures {
            sink.diagnostic(
                "RotorFS could not complete revoking trust removal " +
                failure.trustID.uuidString.lowercased() + ": " +
                failure.detail)
        }
        let maintenanceQueue = DispatchQueue(
            label: "com.dev7a.RotorFS.peer-control.revocation")
        let maintenanceTimer = DispatchSource.makeTimerSource(
            queue: maintenanceQueue)
        maintenanceTimer.schedule(
            deadline: .now() + .seconds(5), repeating: .seconds(30),
            leeway: .seconds(2))
        maintenanceTimer.setEventHandler {
            activationRecovery.runPending()
            maintainer.runPending()
        }
        maintenanceTimer.resume()
        defer {
            // The serial maintenance queue finishes an in-flight pass,
            // whose calls into the host are bounded by the host's own
            // timeouts, before this marker runs.
            maintenanceTimer.cancel()
            maintenanceQueue.sync {}
        }
        // The withdrawal runs on a timer of its own rather than on the
        // pass above, because what the two do costs nothing alike: the
        // maintenance pass reconciles activations and revocations, which
        // reach the peer and the host and are bounded only by their
        // timeouts, while the withdrawal reads the configuration and
        // compares in-memory stamps and writes nothing at all while every
        // request is still being polled. Running it every five seconds
        // puts an abandoned request off the screen within twenty rather
        // than the forty-five a thirty-second pass would allow; lowering
        // that pass instead would repeat the peer and host work six times
        // as often. It needs its own queue for the same reason: a
        // maintenance pass waiting on a host must not hold a request on
        // screen behind it. Both refusals take the epoch's own operation,
        // so the two timers never write beside each other.
        let withdrawalQueue = DispatchQueue(
            label: "com.dev7a.RotorFS.peer-control.withdrawal")
        let withdrawalTimer = DispatchSource.makeTimerSource(
            queue: withdrawalQueue)
        withdrawalTimer.schedule(
            deadline: .now() + .seconds(5), repeating: .seconds(5),
            leeway: .seconds(1))
        withdrawalTimer.setEventHandler {
            service.withdrawUnpolledTrustRequests()
        }
        withdrawalTimer.resume()
        defer {
            withdrawalTimer.cancel()
            withdrawalQueue.sync {}
        }
        guard !stopRequested() else { return }
        try withExtendedLifetime(service) {
            try withExtendedLifetime(activationRecovery) {
                try withExtendedLifetime(maintainer) {
                    try server.run(stopRequested: stopRequested)
                }
            }
        }
    }
}
