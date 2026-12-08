import CryptoKit
import Foundation

enum RotorFSPeerControlConstants {
    /// Version 4 announces a contact tag (`RotorFSPeerContactTag`) in every
    /// DNS-SD record and keeps the Mac's identity to the Thunderbolt
    /// records, so a trusted peer finds this Mac on Ethernet and Wi-Fi by
    /// the tag alone. Version 3 put the link class on every route hint,
    /// which the prepare, resolve and status responses carry. A Mac on any
    /// other version can read neither, so discovery and the describe
    /// handshake refuse it outright rather than letting the mismatch
    /// surface mid-transaction.
    static let version: UInt16 = 4
    static let serviceType = "_rotorfs._tcp"
    static let serviceDomain = "local."
    static let bridgeInterface = "bridge0"
    static let controlPort: UInt16 = 19_819
    static let maximumFrameBytes = 64 * 1024
    /// How many requests one accepted TLS session serves before the
    /// responder ends it. A bound on what a single authenticated
    /// connection can ask for, so a client that wants more comes back for
    /// a fresh handshake; a workflow that outlives it — the wait for a
    /// person's answer is polls — renews its own connection before the
    /// budget runs out (`RotorFSPeerTrustTransactionClient`).
    static let maximumRequestsPerSession = 64
    static let maximumCatalogShares = 128
    /// More Thunderbolt ports than any Mac has.
    static let maximumCatalogPorts = 16
    static let maximumRouteHints = 8
    static let maximumAdvertisedLinkLayerAddresses = 12
    static let maximumNameBytes = 255
    static let maximumHostBytes = 255
    static let maximumDetailBytes = 512
    /// The advertised model code ("Mac15,14"): one line, never a secret,
    /// only a picture hint for the cards.
    static let maximumHardwareModelBytes = 64
    static let maximumTransactionLifetime: TimeInterval = 5 * 60

    static func physicalServiceName(discoveryID: UUID) -> String {
        "rfs-\(discoveryID.uuidString.lowercased())-\(bridgeInterface)"
    }

    /// The discovery ID of a canonical fingerprint: its first 16 bytes,
    /// shaped as a version 5 UUID, so it adds no identifier of its own.
    static func discoveryID(fingerprint: String) -> UUID? {
        guard RotorFSPeerControlCodec.isCanonicalFingerprint(fingerprint),
              var bytes = RotorFSPeerContactTag.bytes(
                String(fingerprint.prefix(32)))
        else { return nil }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes {
            UUID(uuid: $0.load(as: uuid_t.self))
        }
    }
}

/// What every DNS-SD record carries for a trusted Mac to recognize it by:
/// a random nonce, new each time a listener starts, and the HMAC-SHA256 of
/// that nonce keyed by the announcing Mac's SPKI fingerprint, cut to 128
/// bits. A Mac that holds the fingerprint recognizes the record. A device
/// that only reads records sees two random values that change with every
/// listener, so nothing in them follows the Mac from one network, or one
/// login, to the next. The tag is a lookup key, never authority: the
/// pinned TLS handshake still decides who answered.
struct RotorFSPeerContactTag: Equatable, Sendable {
    static let byteCount = 16

    let nonce: String
    let tag: String

    /// A record's two values, or nil where either is not 32 lowercase
    /// hexadecimal digits.
    init?(nonce: String, tag: String) {
        guard Self.bytes(nonce)?.count == Self.byteCount,
              Self.bytes(tag)?.count == Self.byteCount else { return nil }
        self.nonce = nonce
        self.tag = tag
    }

    /// A fresh nonce and its tag, or nil for a fingerprint that is not
    /// canonical.
    static func fresh(fingerprint: String) -> Self? {
        var generator = SystemRandomNumberGenerator()
        let nonce = Data((0..<byteCount).map { _ in
            UInt8.random(in: .min ... .max, using: &generator)
        })
        guard let tag = tag(fingerprint: fingerprint, nonce: nonce) else {
            return nil
        }
        return Self(nonce: hexadecimal(nonce), tag: tag)
    }

    /// Whether the Mac with this fingerprint announced the record.
    func identifies(fingerprint: String) -> Bool {
        guard let nonce = Self.bytes(nonce) else { return false }
        return Self.tag(fingerprint: fingerprint, nonce: nonce) == tag
    }

    private static func tag(fingerprint: String, nonce: Data) -> String? {
        guard RotorFSPeerControlCodec.isCanonicalFingerprint(fingerprint),
              let key = bytes(fingerprint) else { return nil }
        let code = HMAC<SHA256>.authenticationCode(
            for: nonce, using: SymmetricKey(data: key))
        return hexadecimal(Data(code.prefix(byteCount)))
    }

    /// The bytes of lowercase hexadecimal digits, or nil for anything else.
    static func bytes(_ value: String) -> Data? {
        let digits = Array(value.utf8)
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else {
            return nil
        }
        var bytes = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]),
                  let low = nibble(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 0x30...0x39: return digit - 0x30
        case 0x61...0x66: return digit - 0x61 + 10
        default: return nil
        }
    }

    private static func hexadecimal(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension RotorFSPeerControlCodec {
    /// A paired Mac's port list is bounded like everything else it sends:
    /// few ports, each receptacle once, each word a short lowercase token,
    /// each address canonical and on one port only.
    static func validatePorts(_ ports: [RotorFSPeerPort]) throws {
        func token(_ value: String?) -> Bool {
            guard let value else { return true }
            return (1...16).contains(value.utf8.count) &&
                value.utf8.allSatisfy { (0x61...0x7a).contains($0) }
        }
        let addresses = ports.compactMap(\.linkLayerAddress)
        guard ports.count <= RotorFSPeerControlConstants.maximumCatalogPorts,
              Set(ports.map(\.receptacle)).count == ports.count,
              ports.allSatisfy({
                  (0...255).contains($0.receptacle) && token($0.face) &&
                      token($0.slot)
              }),
              addresses.allSatisfy({
                  RotorFSPeerLinkLayerAddress.canonical($0) == $0
              }),
              Set(addresses).count == addresses.count else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the catalog's Thunderbolt ports are invalid")
        }
    }
}

enum RotorFSPeerLinkLayerAddress {
    static func canonical(_ value: String) -> String? {
        let components = value.split(
            separator: ":", omittingEmptySubsequences: false)
        guard components.count == 6 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(6)
        for component in components {
            guard component.count == 1 || component.count == 2,
                  let byte = UInt8(component, radix: 16) else { return nil }
            bytes.append(byte)
        }
        guard bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }) else {
            return nil
        }
        let canonical = bytes.map { String(format: "%02x", $0) }
            .joined(separator: ":")
        guard canonical != "02:00:00:00:00:00" else { return nil }
        return canonical
    }
}

enum RotorFSPeerMappingState: String, Codable, Equatable, Sendable {
    case ready
    case incompatibleVersion = "incompatible_version"
    case neighborUnavailable = "neighbor_unavailable"
    case bridgeMemberUnavailable = "bridge_member_unavailable"
    case rdmaUnavailable = "rdma_unavailable"
    case ambiguous

    var isEnabled: Bool { self == .ready }
}

struct RotorFSPhysicalPeer: Codable, Equatable, Sendable {
    let discoveryID: UUID
    let displayName: String
    let hostName: String
    let address: String
    let identityFingerprint: String
    let controlPort: UInt16
    let protocolVersion: UInt16
    let linkLayerAddress: String?
    let bridgeMember: String?
    let rdmaDevice: String?
    let mappingState: RotorFSPeerMappingState
    let disabledReason: String?
    let hardwareModel: String?
    /// How many usable contacts of this Mac folded into this one card: one
    /// per Thunderbolt link between the two Macs. Two cables to one Mac are
    /// one Mac, so the card is one of them and this says how many there
    /// were.
    let linkCount: Int
    /// How many of those links are standalone Thunderbolt ports rather than
    /// the bridge: the links a multi-link connection can read and write
    /// over, one lane each. The bridge is a link for pairing and a single
    /// route, never a lane. A port the user turned off for RotorFS is no
    /// lane and is not counted.
    let standaloneLinkCount: Int
    /// What System Settings calls the local port this card presents, such
    /// as `Thunderbolt 4`; nil for the bridge and for a port macOS names
    /// nothing.
    let portLabel: String?
    /// How many of the links may carry folders: those on a port of this Mac
    /// that the user has not turned off for RotorFS. Nil from a scan that
    /// did not say, which reads as every link.
    private let folderLinks: Int?
    /// The links to this Mac that may carry folders. `linkCount` says how
    /// many links there are, which is what pairing asks; with every one of
    /// them turned off this is 0, and the Mac's folders use the network.
    var folderLinkCount: Int { folderLinks ?? linkCount }
    /// Each usable link to this Mac: which of this Mac's ports the cable is
    /// in, and, once the Mac has said which ports it has, which of its own
    /// the other end is in. Nil from a scan that did not say.
    let links: [RotorFSPeerLink]?

    init(
        discoveryID: UUID, displayName: String, hostName: String,
        address: String, identityFingerprint: String, controlPort: UInt16,
        protocolVersion: UInt16, linkLayerAddress: String? = nil,
        bridgeMember: String?, rdmaDevice: String?,
        mappingState: RotorFSPeerMappingState, disabledReason: String?,
        hardwareModel: String? = nil, linkCount: Int = 1,
        standaloneLinkCount: Int = 0, portLabel: String? = nil,
        folderLinkCount: Int? = nil, links: [RotorFSPeerLink]? = nil
    ) {
        self.discoveryID = discoveryID
        self.displayName = displayName
        self.hostName = hostName
        self.address = address
        self.identityFingerprint = identityFingerprint
        self.controlPort = controlPort
        self.protocolVersion = protocolVersion
        self.linkLayerAddress = linkLayerAddress.flatMap(
            RotorFSPeerLinkLayerAddress.canonical)
        self.bridgeMember = bridgeMember
        self.rdmaDevice = rdmaDevice
        self.mappingState = mappingState
        self.disabledReason = disabledReason
        self.hardwareModel = hardwareModel
        self.linkCount = linkCount
        self.standaloneLinkCount = standaloneLinkCount
        self.portLabel = portLabel
        self.folderLinks = folderLinkCount
        self.links = links
    }

    var isEnabled: Bool { mappingState.isEnabled }
}

enum RotorFSPeerDiscoveryStatus: String, Codable, Equatable, Sendable {
    case available
    case bridgeUnavailable = "bridge_unavailable"
    case noLink = "no_link"
}

struct RotorFSPeerDiscoveryResult: Codable, Equatable, Sendable {
    let status: RotorFSPeerDiscoveryStatus
    let peers: [RotorFSPhysicalPeer]
    let detail: String?
}

struct RotorFSPeerAuthenticatedContext: Codable, Equatable, Sendable {
    let fingerprint: String
    let interfaceName: String
    let localEndpoint: String
    let remoteEndpoint: String
}

struct RotorFSRemoteShare: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let port: UInt16
    let access: RotorFSWireAccess
    let desiredState: RotorFSShareDesiredState
    let available: Bool
    let unavailableReason: String?
}

/// A trusted Mac's last authenticated folder list as status presents it:
/// the same secret-free rows the wire catalog carries, with the moment they
/// were fetched. Absent until the first authenticated catalog fetch.
struct RotorFSPeerCatalogSnapshot: Codable, Equatable, Sendable {
    let observedAt: Date
    let shares: [RotorFSRemoteShare]
}

struct RotorFSPeerRouteHint: Codable, Equatable, Sendable {
    let host: String
    let controlPort: UInt16
    let directAddress: String?
    let rdmaDevice: String?
    let authenticatedAt: Date
    /// The local link this route authenticated over, as the Mac that
    /// recorded it named the interface. `.unknown` where it could not.
    let linkClass: RotorFSLinkClass

    init(
        host: String, controlPort: UInt16, directAddress: String?,
        rdmaDevice: String?, authenticatedAt: Date,
        linkClass: RotorFSLinkClass = .unknown
    ) {
        self.host = host
        self.controlPort = controlPort
        self.directAddress = directAddress
        self.rdmaDevice = rdmaDevice
        self.authenticatedAt = authenticatedAt
        self.linkClass = linkClass
    }
}

enum RotorFSTrustedPeerState: String, Codable, Equatable, Sendable {
    case prepared
    case activePendingConfirmation = "active_pending_confirmation"
    case active
    case revoking
    case revoked
}

/// The unanswered half of a trust confirmation as status reports it: the
/// other Mac started this and the person here has not answered
/// (`awaitingLocalApproval`), or this Mac started it and the other Mac's
/// person has not (`awaitingRemoteApproval`). Nil on every settled row.
enum RotorFSTrustPendingApproval: String, Codable, Equatable, Sendable {
    case awaitingLocalApproval = "awaiting_local_approval"
    case awaitingRemoteApproval = "awaiting_remote_approval"
}

struct RotorFSTrustedPeer: Codable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let fingerprint: String
    let state: RotorFSTrustedPeerState
    let createdAt: Date
    let activatedAt: Date?
    let revokedAt: Date?
    let remoteRevocationAcknowledgedAt: Date?
    let routeHints: [RotorFSPeerRouteHint]
    /// The peer's advertised model code; nil until it described one.
    /// Status only: the rows a peer-control response sends leave it nil.
    let hardwareModel: String?
    /// The folder list the peer last served; nil until the first
    /// authenticated catalog fetch and cleared once the epoch revokes.
    /// Status only: the codec refuses a catalog on a peer-control row.
    let catalog: RotorFSPeerCatalogSnapshot?
    /// The trust request this epoch is still waiting on; nil once it is
    /// answered, and on every settled epoch. Status only: a peer has no
    /// business reading the other Mac's approval bookkeeping, so the
    /// codec refuses it on a peer-control row.
    let pendingApproval: RotorFSTrustPendingApproval?

    init(
        id: UUID, displayName: String, fingerprint: String,
        state: RotorFSTrustedPeerState, createdAt: Date,
        activatedAt: Date?, revokedAt: Date?,
        remoteRevocationAcknowledgedAt: Date?,
        routeHints: [RotorFSPeerRouteHint],
        hardwareModel: String? = nil,
        catalog: RotorFSPeerCatalogSnapshot? = nil,
        pendingApproval: RotorFSTrustPendingApproval? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.fingerprint = fingerprint
        self.state = state
        self.createdAt = createdAt
        self.activatedAt = activatedAt
        self.revokedAt = revokedAt
        self.remoteRevocationAcknowledgedAt = remoteRevocationAcknowledgedAt
        self.routeHints = routeHints
        self.hardwareModel = hardwareModel
        self.catalog = catalog
        self.pendingApproval = pendingApproval
    }
}

enum RotorFSPeerControlTransactionPhase: String, Codable, Equatable, Sendable {
    case prepared
    case committed
    case resolved
    case revoking
    case revoked
    case rejected
    case expired
}

struct RotorFSPeerControlTransactionState: Codable, Equatable, Sendable {
    let transactionID: UUID
    let trustID: UUID
    let phase: RotorFSPeerControlTransactionPhase
    /// True while the responder holds this transaction for the person at
    /// its Mac. The requester waits on it: only a false answer, or a
    /// phase past `prepared`, lets it mint its activation commitment.
    let awaitingApproval: Bool
    let requesterPreparationReceipt: UUID?
    let responderPreparationReceipt: UUID?
    let requesterActivationCommitment: UUID?
    let responderActivationCommitment: UUID?
    let updatedAt: Date
    let expiresAt: Date?
    let detail: String?

    init(
        transactionID: UUID, trustID: UUID,
        phase: RotorFSPeerControlTransactionPhase,
        awaitingApproval: Bool = false,
        requesterPreparationReceipt: UUID?,
        responderPreparationReceipt: UUID?,
        requesterActivationCommitment: UUID?,
        responderActivationCommitment: UUID?,
        updatedAt: Date, expiresAt: Date?, detail: String?
    ) {
        self.transactionID = transactionID
        self.trustID = trustID
        self.phase = phase
        self.awaitingApproval = awaitingApproval
        self.requesterPreparationReceipt = requesterPreparationReceipt
        self.responderPreparationReceipt = responderPreparationReceipt
        self.requesterActivationCommitment = requesterActivationCommitment
        self.responderActivationCommitment = responderActivationCommitment
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
        self.detail = detail
    }
}

enum RotorFSTrustAndConnectOutcome: String, Codable, Equatable, Sendable {
    case trustActiveMountStarted = "trust_active_mount_started"
    case trustActiveMountFailed = "trust_active_mount_failed"
}

struct RotorFSTrustAndConnectResult: Codable, Equatable, Sendable {
    let peer: RotorFSTrustedPeer
    let share: RotorFSRemoteShare
    let connection: RotorFSConnectionRecord
    let transaction: RotorFSPeerControlTransactionState?
    let outcome: RotorFSTrustAndConnectOutcome
    let mountError: RotorFSCommandError?
}

/// What the Trust sheet showed the person, as the request carries it: the
/// pairing runs over the link the two of them are reading about, or it
/// does not run at all.
///
/// - `named` is a sheet whose line names a local port. The Agent pairs
///   over it while the Mac is still on it and refuses otherwise, so the
///   sheet and the proof cannot name two different cables.
/// - `single` is a sheet with no line, because the Mac was on one link
///   when it opened. The Agent requires the card its own scan folds to be
///   one link too, and refuses a second one that appeared under the open
///   sheet: the proof would run over one of two cables while the sheet,
///   frozen at the press, names neither. Retry reads the card again, the
///   line appears, and the next press is `named`.
/// - `any` is a request no sheet made — trust-and-connect — which names
///   no link and expects none: the scan's own card, on the lowest-numbered
///   port.
enum RotorFSTrustLinkExpectation: Equatable, Sendable {
    case named(String)
    case single
    case any
}

extension RotorFSTrustLinkExpectation: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case port
    }

    private enum Kind: String, Codable {
        case named
        case single
        case any
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let port = try container.decodeIfPresent(String.self, forKey: .port)
        switch kind {
        case .named:
            guard let port else {
                throw DecodingError.dataCorruptedError(
                    forKey: .port, in: container,
                    debugDescription:
                        "a named link expectation carries the port its sheet named")
            }
            self = .named(port)
        case .single: self = .single
        case .any: self = .any
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .named(let port):
            try container.encode(Kind.named, forKey: .kind)
            try container.encode(port, forKey: .port)
        case .single:
            try container.encode(Kind.single, forKey: .kind)
            try container.encode(String?.none, forKey: .port)
        case .any:
            try container.encode(Kind.any, forKey: .kind)
            try container.encode(String?.none, forKey: .port)
        }
    }
}

/// The `trustPeer` result: the mutual trust epoch active on both Macs and
/// the catalog the peer served, persisted on the trust row; no saved
/// connection.
/// `catalog` is the served catalog as the peer described it, stamped with
/// the peer's observation time; `peer.catalog` is the persisted copy of the
/// same shares, stamped when this Mac recorded it.
struct RotorFSTrustResult: Codable, Equatable, Sendable {
    let peer: RotorFSTrustedPeer
    let catalog: RotorFSPeerCatalogSnapshot
    let transaction: RotorFSPeerControlTransactionState?
}

struct RotorFSPeerDisconnectResult: Codable, Equatable, Sendable {
    let trustID: UUID
    let disconnectedAt: Date
}

struct RotorFSPeerRevocationResult: Codable, Equatable, Sendable {
    let peer: RotorFSTrustedPeer
    let transaction: RotorFSPeerControlTransactionState
}

struct RotorFSPeerControlDescription: Codable, Equatable, Sendable {
    let discoveryID: UUID
    let displayName: String
    let hostName: String
    let identityFingerprint: String
    let controlPort: UInt16
    let protocolVersion: UInt16
    /// The Mac's model code ("Mac15,14"); absent when it could not read
    /// its own.
    let hardwareModel: String?

    init(
        discoveryID: UUID, displayName: String, hostName: String,
        identityFingerprint: String, controlPort: UInt16,
        protocolVersion: UInt16, hardwareModel: String? = nil
    ) {
        self.discoveryID = discoveryID
        self.displayName = displayName
        self.hostName = hostName
        self.identityFingerprint = identityFingerprint
        self.controlPort = controlPort
        self.protocolVersion = protocolVersion
        self.hardwareModel = hardwareModel
    }
}

struct RotorFSPeerControlCatalogRequest: Codable, Equatable, Sendable {
    let trustID: UUID?
    /// The asking Mac's own Thunderbolt ports, where it names its pairing:
    /// a Mac whose ports changed asks each Mac it is paired with for its
    /// catalog at once, and this is how that Mac hears of the change. Nil
    /// from a Mac that does not say, which is every Mac on an earlier
    /// version, and one such a Mac does not read. Read it through
    /// `validPorts`.
    var ports: [RotorFSPeerPort]? = nil

    /// The list where it keeps its bounds, and nil otherwise: a request
    /// with a list that breaks them is answered as one with none.
    var validPorts: [RotorFSPeerPort]? {
        guard let ports,
              (try? RotorFSPeerControlCodec.validatePorts(ports)) != nil
        else { return nil }
        return ports
    }
}

struct RotorFSPeerControlCatalog: Codable, Equatable, Sendable {
    let revision: UInt64
    let observedAt: Date
    let shares: [RotorFSRemoteShare]
    /// The answering Mac's Thunderbolt ports, for a Mac it is paired with
    /// and no other: the catalog a Mac reads before pairing has none, and
    /// neither has any discovery record. Nil from a Mac that does not say,
    /// which is every Mac on an earlier version; it reads as nothing known,
    /// and never as no port. Read it through `validPorts`.
    var ports: [RotorFSPeerPort]? = nil

    /// The list, or nil for none and for one that breaks its bounds, which
    /// tells this Mac nothing it can use.
    var validPorts: [RotorFSPeerPort]? {
        guard let ports,
              (try? RotorFSPeerControlCodec.validatePorts(ports)) != nil
        else { return nil }
        return ports
    }
}

/// What each paired Mac last said of its Thunderbolt ports: held in memory
/// by the Agent, for as long as it runs and the Mac stays paired. Nothing
/// here is stored. A Mac's list arrives with its catalog and with each
/// catalog it asks this Mac for, over the authenticated channel.
final class RotorFSPeerPortLayouts: @unchecked Sendable {
    static let shared = RotorFSPeerPortLayouts()

    private let lock = NSLock()
    private var listed: [String: [RotorFSPeerPort]] = [:]
    private var changed: (@Sendable (String, Bool) -> Void)?
    private var local: (@Sendable () -> [RotorFSPeerPort]?)?

    /// Installs what is told when a Mac's list changes, with that Mac's
    /// fingerprint and whether a port went off in it since its last list. A port that came on
    /// at the other Mac is a link that came up; one that went off is a
    /// link about to go, which the folders on it are handed over from.
    func install(changed: @escaping @Sendable (String, Bool) -> Void) {
        lock.lock()
        self.changed = changed
        lock.unlock()
    }

    /// Installs what reads this Mac's own list for the catalog requests it
    /// sends. The Agent installs it; nothing else names its ports.
    func install(local: @escaping @Sendable () -> [RotorFSPeerPort]?) {
        lock.lock()
        self.local = local
        lock.unlock()
    }

    /// This Mac's own list now, where it keeps its bounds, for a catalog
    /// request that names a pairing.
    func localPorts() -> [RotorFSPeerPort]? {
        lock.lock()
        let local = self.local
        lock.unlock()
        guard let ports = local?(),
              (try? RotorFSPeerControlCodec.validatePorts(ports)) != nil
        else { return nil }
        return ports
    }

    /// Keeps the ports the Mac with this fingerprint listed in the catalog
    /// it just served. A catalog with no list, from a Mac on an earlier
    /// version, or with one that breaks its bounds, forgets the last one:
    /// nothing is known of that Mac's ports.
    func record(fingerprint: String, catalog: RotorFSPeerControlCatalog) {
        record(fingerprint: fingerprint, ports: catalog.validPorts)
    }

    /// Keeps `ports` as the last list of the Mac with this fingerprint,
    /// and tells of a change.
    func record(fingerprint: String, ports: [RotorFSPeerPort]?) {
        func off(_ ports: [RotorFSPeerPort]?) -> Set<Int> {
            Set((ports ?? []).filter(\.isOff).map(\.receptacle))
        }
        lock.lock()
        let key = fingerprint.lowercased()
        let before = listed[key]
        listed[key] = ports
        let changed = before != ports ? self.changed : nil
        lock.unlock()
        // A first list says what is off, not what went off: no folder
        // can be on a port that was off before this Mac heard of it.
        changed?(
            key, before != nil && !off(ports).subtracting(off(before)).isEmpty)
    }

    func ports(fingerprint: String) -> [RotorFSPeerPort]? {
        lock.lock()
        defer { lock.unlock() }
        return listed[fingerprint.lowercased()]
    }

    /// Forgets every Mac but those with these fingerprints: the Macs this
    /// one is still paired with.
    func keep(fingerprints: Set<String>) {
        let kept = Set(fingerprints.map { $0.lowercased() })
        lock.lock()
        defer { lock.unlock() }
        listed = listed.filter { kept.contains($0.key) }
    }
}

/// One cable between this Mac and another: its two ends.
struct RotorFSPeerLink: Codable, Equatable, Sendable {
    /// The interface, `enN`, of this Mac's port the cable is in.
    let localPort: String
    /// The other Mac's port the cable is in, when that Mac is paired with
    /// this one and has listed its ports; nil otherwise.
    let remotePort: RotorFSPeerPort?
    /// Whether this Mac's user turned its end off for RotorFS.
    let isOffHere: Bool

    /// Whether the cable may carry folders: both ends are on.
    var carriesFolders: Bool { !isOffHere && remotePort?.isOff != true }
}

/// One Thunderbolt port of a paired Mac, as that Mac describes it: which
/// receptacle, where it is on the chassis, the hardware address a cable in
/// it shows the Mac at its other end, and whether that Mac's user turned
/// the port off for RotorFS.
///
/// The address is what ties a cable's two ends together. This Mac's scan
/// reads, on each of its own ports, the address of the port at the far end;
/// the far Mac's own list says which of its receptacles that address is.
struct RotorFSPeerPort: Codable, Equatable, Sendable {
    /// The number the hardware gives the receptacle.
    let receptacle: Int
    /// The side of the chassis the port is on, `back`, `front`, `left` or
    /// `right`, and where along it; nil on a Mac that does not say.
    let face: String?
    let slot: String?
    /// The port's hardware address, in canonical form; nil where the Mac
    /// could not read it.
    let linkLayerAddress: String?
    /// The port carries no folder: its Mac's user turned it off.
    let isOff: Bool
}

struct RotorFSPeerControlPrepareRequest: Codable, Equatable, Sendable {
    let transactionID: UUID
    let proposedTrustID: UUID
    let requesterName: String
    let requesterFingerprint: String
    let responderName: String
    let responderFingerprint: String
    let requesterBridgeMemberLinkLayerAddresses: [String]
    let physicalAddress: String
    let physicalProofChallenge: String
    let createdAt: Date
    let expiresAt: Date
}

struct RotorFSPeerPhysicalProofDescriptor: Codable, Equatable, Sendable {
    let transactionID: UUID
    let port: UInt16
    let challenge: String
}

struct RotorFSPeerPhysicalProofReceipt: Codable, Equatable, Sendable {
    let transactionID: UUID
    let trustID: UUID
    let peerCertificateFingerprint: String
    let receiptID: UUID
}

struct RotorFSPeerControlPrepareResult: Codable, Equatable, Sendable {
    let transaction: RotorFSPeerControlTransactionState
    let peer: RotorFSTrustedPeer
    let physicalProof: RotorFSPeerPhysicalProofDescriptor
}

struct RotorFSPeerControlTransactionReference: Codable, Equatable, Sendable {
    let transactionID: UUID
    let trustID: UUID
}

struct RotorFSPeerControlCommitRequest: Codable, Equatable, Sendable {
    let reference: RotorFSPeerControlTransactionReference
    let physicalProofReceipt: RotorFSPeerPhysicalProofReceipt
    let requesterActivationCommitment: UUID
}

struct RotorFSPeerControlResolution: Codable, Equatable, Sendable {
    let transaction: RotorFSPeerControlTransactionState
    let peer: RotorFSTrustedPeer?
}

struct RotorFSPeerControlRevokeRequest: Codable, Equatable, Sendable {
    let transactionID: UUID
    let trustID: UUID
    let peerFingerprint: String
}

struct RotorFSPeerControlRevokeAcknowledgement: Codable, Equatable, Sendable {
    let transactionID: UUID
    let trustID: UUID
    let revokedAt: Date
}

struct RotorFSPeerControlFailure: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let retryable: Bool
}

enum RotorFSPeerControlOperation: String, Codable, Equatable, Sendable {
    case describe
    case catalog
    case prepare
    case commit
    case status
    case resolve
    case revoke
    case revokeAck
}

enum RotorFSPeerControlDirection: String, Codable, Equatable, Sendable {
    case request
    case response
    case error
}

private struct RotorFSPeerControlEmptyBody: Codable, Equatable, Sendable {}

enum RotorFSPeerControlMessage: Equatable, Sendable {
    case describeRequest
    case describeResponse(RotorFSPeerControlDescription)
    case catalogRequest(RotorFSPeerControlCatalogRequest)
    case catalogResponse(RotorFSPeerControlCatalog)
    case prepareRequest(RotorFSPeerControlPrepareRequest)
    case prepareResponse(RotorFSPeerControlPrepareResult)
    case commitRequest(RotorFSPeerControlCommitRequest)
    case commitResponse(RotorFSPeerControlTransactionState)
    case statusRequest(RotorFSPeerControlTransactionReference)
    case statusResponse(RotorFSPeerControlTransactionState)
    case resolveRequest(RotorFSPeerControlTransactionReference)
    case resolveResponse(RotorFSPeerControlResolution)
    case revokeRequest(RotorFSPeerControlRevokeRequest)
    case revokeResponse(RotorFSPeerControlTransactionState)
    case revokeAckRequest(RotorFSPeerControlRevokeAcknowledgement)
    case revokeAckResponse(RotorFSPeerControlTransactionState)
    case failure(RotorFSPeerControlOperation, RotorFSPeerControlFailure)

    var operation: RotorFSPeerControlOperation {
        switch self {
        case .describeRequest, .describeResponse: return .describe
        case .catalogRequest, .catalogResponse: return .catalog
        case .prepareRequest, .prepareResponse: return .prepare
        case .commitRequest, .commitResponse: return .commit
        case .statusRequest, .statusResponse: return .status
        case .resolveRequest, .resolveResponse: return .resolve
        case .revokeRequest, .revokeResponse: return .revoke
        case .revokeAckRequest, .revokeAckResponse: return .revokeAck
        case .failure(let operation, _): return operation
        }
    }

    var direction: RotorFSPeerControlDirection {
        switch self {
        case .describeRequest, .catalogRequest, .prepareRequest, .commitRequest,
             .statusRequest, .resolveRequest, .revokeRequest, .revokeAckRequest:
            return .request
        case .describeResponse, .catalogResponse, .prepareResponse, .commitResponse,
             .statusResponse, .resolveResponse, .revokeResponse, .revokeAckResponse:
            return .response
        case .failure:
            return .error
        }
    }
}

extension RotorFSPeerControlMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case direction
        case operation
        case body
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(direction, forKey: .direction)
        try values.encode(operation, forKey: .operation)
        switch self {
        case .describeRequest:
            try values.encode(RotorFSPeerControlEmptyBody(), forKey: .body)
        case .catalogRequest(let body):
            try values.encode(body, forKey: .body)
        case .describeResponse(let body):
            try values.encode(body, forKey: .body)
        case .catalogResponse(let body):
            try values.encode(body, forKey: .body)
        case .prepareRequest(let body):
            try values.encode(body, forKey: .body)
        case .prepareResponse(let body):
            try values.encode(body, forKey: .body)
        case .commitRequest(let body):
            try values.encode(body, forKey: .body)
        case .statusRequest(let body), .resolveRequest(let body):
            try values.encode(body, forKey: .body)
        case .commitResponse(let body), .statusResponse(let body),
             .revokeResponse(let body), .revokeAckResponse(let body):
            try values.encode(body, forKey: .body)
        case .resolveResponse(let body):
            try values.encode(body, forKey: .body)
        case .revokeRequest(let body):
            try values.encode(body, forKey: .body)
        case .revokeAckRequest(let body):
            try values.encode(body, forKey: .body)
        case .failure(_, let body):
            try values.encode(body, forKey: .body)
        }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let direction = try values.decode(
            RotorFSPeerControlDirection.self, forKey: .direction)
        let operation = try values.decode(
            RotorFSPeerControlOperation.self, forKey: .operation)
        if direction == .error {
            self = .failure(
                operation,
                try values.decode(RotorFSPeerControlFailure.self, forKey: .body))
            return
        }
        switch (direction, operation) {
        case (.request, .describe):
            _ = try values.decode(RotorFSPeerControlEmptyBody.self, forKey: .body)
            self = .describeRequest
        case (.response, .describe):
            self = .describeResponse(try values.decode(
                RotorFSPeerControlDescription.self, forKey: .body))
        case (.request, .catalog):
            self = .catalogRequest(try values.decode(
                RotorFSPeerControlCatalogRequest.self, forKey: .body))
        case (.response, .catalog):
            self = .catalogResponse(try values.decode(
                RotorFSPeerControlCatalog.self, forKey: .body))
        case (.request, .prepare):
            self = .prepareRequest(try values.decode(
                RotorFSPeerControlPrepareRequest.self, forKey: .body))
        case (.response, .prepare):
            self = .prepareResponse(try values.decode(
                RotorFSPeerControlPrepareResult.self, forKey: .body))
        case (.request, .commit):
            self = .commitRequest(try values.decode(
                RotorFSPeerControlCommitRequest.self, forKey: .body))
        case (.response, .commit):
            self = .commitResponse(try values.decode(
                RotorFSPeerControlTransactionState.self, forKey: .body))
        case (.request, .status):
            self = .statusRequest(try values.decode(
                RotorFSPeerControlTransactionReference.self, forKey: .body))
        case (.response, .status):
            self = .statusResponse(try values.decode(
                RotorFSPeerControlTransactionState.self, forKey: .body))
        case (.request, .resolve):
            self = .resolveRequest(try values.decode(
                RotorFSPeerControlTransactionReference.self, forKey: .body))
        case (.response, .resolve):
            self = .resolveResponse(try values.decode(
                RotorFSPeerControlResolution.self, forKey: .body))
        case (.request, .revoke):
            self = .revokeRequest(try values.decode(
                RotorFSPeerControlRevokeRequest.self, forKey: .body))
        case (.response, .revoke):
            self = .revokeResponse(try values.decode(
                RotorFSPeerControlTransactionState.self, forKey: .body))
        case (.request, .revokeAck):
            self = .revokeAckRequest(try values.decode(
                RotorFSPeerControlRevokeAcknowledgement.self, forKey: .body))
        case (.response, .revokeAck):
            self = .revokeAckResponse(try values.decode(
                RotorFSPeerControlTransactionState.self, forKey: .body))
        case (.error, _):
            preconditionFailure("error messages decode before the operation switch")
        }
    }
}

struct RotorFSPeerControlEnvelope: Codable, Equatable, Sendable {
    let version: UInt16
    let requestID: UUID
    let message: RotorFSPeerControlMessage

    init(
        version: UInt16 = RotorFSPeerControlConstants.version,
        requestID: UUID = UUID(), message: RotorFSPeerControlMessage
    ) {
        self.version = version
        self.requestID = requestID
        self.message = message
    }
}

enum RotorFSPeerControlContractError: LocalizedError, Equatable {
    case emptyFrame
    case frameTooLarge(Int)
    case invalidVersion(UInt16)
    case invalidValue(String)
    case malformedFrame(String)
    case unexpectedMessage(String)

    var errorDescription: String? {
        switch self {
        case .emptyFrame:
            return "The peer-control frame is empty."
        case .frameTooLarge(let bytes):
            return "The peer-control frame is too large (\(bytes) bytes)."
        case .invalidVersion(let version):
            return "Peer-control protocol version \(version) is not supported."
        case .invalidValue(let detail):
            return "The peer-control value is invalid: \(detail)."
        case .malformedFrame(let detail):
            return "The peer-control frame is malformed: \(detail)."
        case .unexpectedMessage(let detail):
            return "The peer-control response is invalid: \(detail)."
        }
    }
}

enum RotorFSPeerControlCodec {
    static func encode(_ envelope: RotorFSPeerControlEnvelope) throws -> Data {
        try validate(envelope)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(envelope)
        guard !payload.isEmpty else { throw RotorFSPeerControlContractError.emptyFrame }
        guard payload.count <= RotorFSPeerControlConstants.maximumFrameBytes else {
            throw RotorFSPeerControlContractError.frameTooLarge(payload.count)
        }
        let length = UInt32(payload.count)
        var frame = Data([
            UInt8(truncatingIfNeeded: length >> 24),
            UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8),
            UInt8(truncatingIfNeeded: length),
        ])
        frame.append(payload)
        return frame
    }

    static func decodePayload(_ payload: Data) throws -> RotorFSPeerControlEnvelope {
        guard !payload.isEmpty else { throw RotorFSPeerControlContractError.emptyFrame }
        guard payload.count <= RotorFSPeerControlConstants.maximumFrameBytes else {
            throw RotorFSPeerControlContractError.frameTooLarge(payload.count)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let envelope = try decoder.decode(
                RotorFSPeerControlEnvelope.self, from: payload)
            try validate(envelope)
            return envelope
        } catch let error as RotorFSPeerControlContractError {
            throw error
        } catch {
            throw RotorFSPeerControlContractError.malformedFrame(
                error.localizedDescription)
        }
    }

    static func validate(_ envelope: RotorFSPeerControlEnvelope) throws {
        guard envelope.version == RotorFSPeerControlConstants.version else {
            throw RotorFSPeerControlContractError.invalidVersion(envelope.version)
        }
        try validate(envelope.message)
    }

    private static func validate(_ message: RotorFSPeerControlMessage) throws {
        switch message {
        case .describeRequest:
            return
        case .catalogRequest(let value):
            if let trustID = value.trustID, trustID == zeroUUID {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the catalog trust epoch ID is zero")
            }
        case .describeResponse(let value):
            try validateName(value.displayName, label: "display name")
            try validateHost(value.hostName)
            try validateFingerprint(value.identityFingerprint)
            guard value.controlPort == RotorFSPeerControlConstants.controlPort,
                  value.protocolVersion == RotorFSPeerControlConstants.version else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the other Mac runs a different version of RotorFS")
            }
            if let model = value.hardwareModel,
               !isBoundedHardwareModel(model) {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the hardware model is not one bounded line")
            }
        case .catalogResponse(let value):
            guard value.shares.count <= RotorFSPeerControlConstants.maximumCatalogShares,
                  Set(value.shares.map(\.id)).count == value.shares.count else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the catalog is too large or has duplicate share IDs")
            }
            try value.shares.forEach(validateShare)
            // The port list is not checked here. It is an extra a Mac may
            // send, and one this Mac cannot read must not cost it the
            // folders the same frame lists: the sender leaves out a list
            // it could not vouch for, and the reader drops one that fails
            // `validatePorts` and keeps the catalog.
        case .prepareRequest(let value):
            try validateReference(RotorFSPeerControlTransactionReference(
                transactionID: value.transactionID,
                trustID: value.proposedTrustID))
            try validateName(value.requesterName, label: "requester name")
            try validateFingerprint(value.requesterFingerprint)
            try validateName(value.responderName, label: "responder name")
            try validateFingerprint(value.responderFingerprint)
            let canonicalLinkLayerAddresses =
                value.requesterBridgeMemberLinkLayerAddresses.compactMap(
                    RotorFSPeerLinkLayerAddress.canonical)
            guard !value.requesterBridgeMemberLinkLayerAddresses.isEmpty,
                  value.requesterBridgeMemberLinkLayerAddresses.count <=
                    RotorFSPeerControlConstants.maximumAdvertisedLinkLayerAddresses,
                  canonicalLinkLayerAddresses ==
                    value.requesterBridgeMemberLinkLayerAddresses,
                  canonicalLinkLayerAddresses ==
                    canonicalLinkLayerAddresses.sorted(),
                  Set(canonicalLinkLayerAddresses).count ==
                    canonicalLinkLayerAddresses.count else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the requester bridge-member addresses are invalid")
            }
            try validateBounded(
                value.physicalAddress,
                maximum: RotorFSPeerControlConstants.maximumHostBytes,
                label: "physical bridge address")
            guard value.physicalProofChallenge.utf8.count == 64,
                  value.physicalProofChallenge ==
                    value.physicalProofChallenge.lowercased(),
                  value.physicalProofChallenge.allSatisfy({ $0.isHexDigit }) else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the physical proof binding is invalid")
            }
            guard value.expiresAt > value.createdAt,
                  value.expiresAt.timeIntervalSince(value.createdAt) <=
                    RotorFSPeerControlConstants.maximumTransactionLifetime else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "the trust transaction lifetime is invalid")
            }
        case .prepareResponse(let value):
            try validateTransaction(value.transaction)
            try validatePeer(value.peer)
            try validatePhysicalProof(
                value.physicalProof,
                transactionID: value.transaction.transactionID)
        case .commitRequest(let value):
            try validateReference(value.reference)
            try validateProofReceipt(
                value.physicalProofReceipt, reference: value.reference)
            try validateProofs([
                value.physicalProofReceipt.receiptID,
                value.requesterActivationCommitment,
            ])
        case .statusRequest(let value), .resolveRequest(let value):
            try validateReference(value)
        case .commitResponse(let value), .statusResponse(let value),
             .revokeResponse(let value), .revokeAckResponse(let value):
            try validateTransaction(value)
        case .resolveResponse(let value):
            try validateTransaction(value.transaction)
            if let peer = value.peer { try validatePeer(peer) }
        case .revokeRequest(let value):
            try validateReference(RotorFSPeerControlTransactionReference(
                transactionID: value.transactionID, trustID: value.trustID))
            try validateFingerprint(value.peerFingerprint)
        case .revokeAckRequest(let value):
            try validateReference(RotorFSPeerControlTransactionReference(
                transactionID: value.transactionID, trustID: value.trustID))
        case .failure(_, let value):
            try validateBounded(value.code, maximum: 64, label: "error code")
            try validateBounded(
                value.message,
                maximum: RotorFSPeerControlConstants.maximumDetailBytes,
                label: "error message")
        }
    }

    private static func validateShare(_ share: RotorFSRemoteShare) throws {
        guard share.id != zeroUUID else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the share ID is zero")
        }
        try validateName(share.name, label: "share name")
        guard share.port != 0 else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the share port is zero")
        }
        guard share.desiredState != .stopped || !share.available else {
            throw RotorFSPeerControlContractError.invalidValue(
                "a stopped share is marked available")
        }
        if share.available, share.unavailableReason != nil {
            throw RotorFSPeerControlContractError.invalidValue(
                "an available share has an unavailable reason")
        }
        if let reason = share.unavailableReason {
            try validateBounded(
                reason,
                maximum: RotorFSPeerControlConstants.maximumDetailBytes,
                label: "share unavailable reason")
        }
    }

    /// The trusted-peer row of a prepare or resolve response: identity,
    /// state, and route hints. The hardware model is bounded like the
    /// describe field; a catalog never rides this row (the remote has no
    /// use for its own folder list, and a frame stays small).
    private static func validatePeer(_ peer: RotorFSTrustedPeer) throws {
        try validateName(peer.displayName, label: "trusted peer name")
        try validateFingerprint(peer.fingerprint)
        if let model = peer.hardwareModel, !isBoundedHardwareModel(model) {
            throw RotorFSPeerControlContractError.invalidValue(
                "the trusted peer hardware model is not one bounded line")
        }
        guard peer.catalog == nil else {
            throw RotorFSPeerControlContractError.invalidValue(
                "a trusted peer row carries a catalog")
        }
        guard peer.pendingApproval == nil else {
            throw RotorFSPeerControlContractError.invalidValue(
                "a trusted peer row carries a pending approval")
        }
        guard peer.routeHints.count <= RotorFSPeerControlConstants.maximumRouteHints else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the trusted peer has too many route hints")
        }
        for hint in peer.routeHints {
            try validateHost(hint.host)
            guard hint.controlPort == RotorFSPeerControlConstants.controlPort else {
                throw RotorFSPeerControlContractError.invalidValue(
                    "a route hint uses a non-control port")
            }
            if let address = hint.directAddress {
                try validateBounded(
                    address,
                    maximum: RotorFSPeerControlConstants.maximumHostBytes,
                    label: "direct address")
            }
            if let device = hint.rdmaDevice {
                try validateBounded(device, maximum: 32, label: "RDMA device")
            }
        }
    }

    private static func validateReference(
        _ reference: RotorFSPeerControlTransactionReference
    ) throws {
        guard reference.transactionID != reference.trustID,
              reference.transactionID != zeroUUID,
              reference.trustID != zeroUUID else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the transaction and trust epoch IDs must be distinct nonzero UUIDs")
        }
    }

    private static func validateTransaction(
        _ transaction: RotorFSPeerControlTransactionState
    ) throws {
        try validateReference(RotorFSPeerControlTransactionReference(
            transactionID: transaction.transactionID,
            trustID: transaction.trustID))
        try validateProofs([
            transaction.requesterPreparationReceipt,
            transaction.responderPreparationReceipt,
            transaction.requesterActivationCommitment,
            transaction.responderActivationCommitment,
        ].compactMap { $0 })
        if let detail = transaction.detail {
            try validateBounded(
                detail,
                maximum: RotorFSPeerControlConstants.maximumDetailBytes,
                label: "transaction detail")
        }
    }

    private static func validateProofs(_ proofs: [UUID]) throws {
        guard proofs.allSatisfy({ $0 != zeroUUID }),
              Set(proofs).count == proofs.count else {
            throw RotorFSPeerControlContractError.invalidValue(
                "transaction receipts must be distinct nonzero UUIDs")
        }
    }

    private static func validatePhysicalProof(
        _ proof: RotorFSPeerPhysicalProofDescriptor,
        transactionID: UUID
    ) throws {
        guard proof.transactionID == transactionID, proof.port != 0,
              proof.challenge.utf8.count == 64,
              proof.challenge == proof.challenge.lowercased(),
              proof.challenge.allSatisfy({ $0.isHexDigit }) else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the one-time physical proof descriptor is invalid")
        }
    }

    private static func validateProofReceipt(
        _ receipt: RotorFSPeerPhysicalProofReceipt,
        reference: RotorFSPeerControlTransactionReference
    ) throws {
        guard receipt.transactionID == reference.transactionID,
              receipt.trustID == reference.trustID else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the physical proof receipt does not match the trust transaction")
        }
        try validateFingerprint(receipt.peerCertificateFingerprint)
    }

    private static let zeroUUID = UUID(
        uuidString: "00000000-0000-0000-0000-000000000000")!

    private static func validateName(_ value: String, label: String) throws {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the \(label) is empty or has outer whitespace")
        }
        try validateBounded(
            value,
            maximum: RotorFSPeerControlConstants.maximumNameBytes,
            label: label)
    }

    private static func validateHost(_ value: String) throws {
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the host is empty or has outer whitespace")
        }
        try validateBounded(
            value,
            maximum: RotorFSPeerControlConstants.maximumHostBytes,
            label: "host")
    }

    /// 64 ASCII lowercase hexadecimal digits, the wire and pinning form.
    /// `Character.isHexDigit` also accepts fullwidth digits, so the check is
    /// on scalars, matching the Agent's fingerprint normalizer.
    static func isCanonicalFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 &&
            value.unicodeScalars.allSatisfy { scalar in
                (0x30...0x39).contains(scalar.value) ||
                    (0x61...0x66).contains(scalar.value)
            }
    }

    /// One non-empty line without outer whitespace, at most 64 UTF-8
    /// bytes: the same bound for the describe field and the TXT key.
    static func isBoundedHardwareModel(_ value: String) -> Bool {
        !value.isEmpty &&
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.rangeOfCharacter(from: .newlines) == nil &&
            value.utf8.count <=
                RotorFSPeerControlConstants.maximumHardwareModelBytes
    }

    private static func validateFingerprint(_ value: String) throws {
        guard isCanonicalFingerprint(value) else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the peer fingerprint is not 64 lowercase hexadecimal characters")
        }
    }

    private static func validateBounded(
        _ value: String, maximum: Int, label: String
    ) throws {
        guard value.utf8.count <= maximum else {
            throw RotorFSPeerControlContractError.invalidValue(
                "the \(label) exceeds \(maximum) UTF-8 bytes")
        }
    }
}

struct RotorFSPeerControlFrameDecoder: Sendable {
    private static let maximumBufferedBytes =
        RotorFSPeerControlConstants.maximumFrameBytes + 4 + 64 * 1024
    private var buffer = Data()

    mutating func append(_ bytes: Data) throws -> [RotorFSPeerControlEnvelope] {
        guard bytes.count <= Self.maximumBufferedBytes else {
            throw RotorFSPeerControlContractError.frameTooLarge(bytes.count)
        }
        buffer.append(bytes)
        guard buffer.count <= Self.maximumBufferedBytes else {
            buffer.removeAll(keepingCapacity: false)
            throw RotorFSPeerControlContractError.frameTooLarge(
                Self.maximumBufferedBytes + 1)
        }
        var frames: [RotorFSPeerControlEnvelope] = []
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
            let frameBytes = Int(length) + 4
            guard buffer.count >= frameBytes else { break }
            let payloadStart = buffer.index(buffer.startIndex, offsetBy: 4)
            let frameEnd = buffer.index(buffer.startIndex, offsetBy: frameBytes)
            let payload = Data(buffer[payloadStart..<frameEnd])
            buffer.removeFirst(frameBytes)
            frames.append(try RotorFSPeerControlCodec.decodePayload(payload))
        }
        return frames
    }
}

struct RotorFSPeerControlShareAvailability: Equatable, Sendable {
    let available: Bool
    let unavailableReason: String?
}

/// The two answers a person gives a trust request, handed out of the
/// peer-control server so the process hosting it can run them inside it.
/// Approve and decline then take the same per-trust operation the epoch's
/// commit and resolve take, which is why the Agent's verbs go through
/// these rather than through the store directly.
struct RotorFSPeerTrustRequestAnswers: Sendable {
    /// Nil means the request was already gone — expired, withdrawn, or
    /// answered — which is not a failure to answer it, the same way a
    /// decline of a request nobody is making any more is not.
    let approve: @Sendable (UUID) throws -> RotorFSTrustedPeer?
    /// False means the request was already gone, for the same reason.
    let decline: @Sendable (UUID) throws -> Bool
}

/// What the peer-control server calls when a trust request reaches the
/// person here, and when a trust becomes active or is revoked. The Agent
/// hosting the server passes its supervisor directly.
struct RotorFSPeerControlRuntimeLifecycle: Sendable {
    let activate: @Sendable (UUID) throws -> Void
    let revoke: @Sendable (UUID) throws -> Void
    /// A request whose proof has just landed and whose answer this Mac
    /// owes. It is called once per request, where the receipt becomes
    /// durable, because that is the first moment the question is real:
    /// the code the two people compare is derivable and the epoch is
    /// waiting on nothing but the answer. The banner rides on this.
    let trustAwaitsApproval: @Sendable (UUID) -> Void
    /// An epoch that has just become active. Nothing is announced here:
    /// the person answered the request that led to it, so a banner would
    /// tell them what they already decided.
    let trustDidBecomeActive: @Sendable (UUID) -> Void
    /// A request that has stopped awaiting the answer here, however it
    /// stopped: approved, refused, withdrawn from under the reader, or
    /// swept by the expiry. It is called once per request, and only for
    /// one this server announced, because what rides on it is the undoing
    /// of that announcement — a banner left in Notification Center says a
    /// Mac wants trust with no request behind it, and nothing but this
    /// tells the process that posted it to take it back.
    let trustRequestEnded: @Sendable (UUID) -> Void

    init(
        activate: @escaping @Sendable (UUID) throws -> Void,
        revoke: @escaping @Sendable (UUID) throws -> Void,
        trustAwaitsApproval: @escaping @Sendable (UUID) -> Void = { _ in },
        trustDidBecomeActive: @escaping @Sendable (UUID) -> Void = { _ in },
        trustRequestEnded: @escaping @Sendable (UUID) -> Void = { _ in }
    ) {
        self.activate = activate
        self.revoke = revoke
        self.trustAwaitsApproval = trustAwaitsApproval
        self.trustDidBecomeActive = trustDidBecomeActive
        self.trustRequestEnded = trustRequestEnded
    }
}

/// The six-character pairing code two Macs show each other.
///
/// The code is static per identity pair: it is derived from the two SPKI
/// fingerprints alone, so the same two Macs always show the same code, and
/// both Macs derive it without talking to each other. It has 30 bits. A
/// different code on the two screens proves the Macs do not hold the same
/// identity pair; the same code makes that very likely but is not a proof,
/// since a party that generates its own identity can search for one whose
/// code collides. It adds no replay resistance beyond mTLS pinning and the
/// RDMA proof, and it does not gate trust; it is a human-readable check on
/// the fingerprints, not a secret.
enum RotorFSPairingCode {
    /// Digits and capitals without 0, 1, I, and O: 32 symbols, five bits each.
    static let alphabet: [Character] =
        Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    static let length = 6

    /// The code for two canonical (64 lowercase hexadecimal) fingerprints,
    /// in either order; `nil` when either is not canonical.
    static func derive(_ a: String, _ b: String) -> String? {
        guard RotorFSPeerControlCodec.isCanonicalFingerprint(a),
              RotorFSPeerControlCodec.isCanonicalFingerprint(b) else {
            return nil
        }
        let (low, high) = a <= b ? (a, b) : (b, a)
        let digest = SHA256.hash(data: Data((low + "\n" + high).utf8))
        let bytes = Array(digest.prefix(4))
        let leading = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 |
            UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        var symbols = [Character]()
        symbols.reserveCapacity(length)
        for position in 0..<length {
            let shift = 32 - 5 * (position + 1)
            let index = Int((leading >> UInt32(shift)) & 0x1F)
            symbols.append(alphabet[index])
        }
        return String(symbols)
    }

    /// "7K2F9Q" shown as "7K2 · F9Q".
    static func display(_ code: String) -> String {
        let characters = Array(code)
        guard characters.count == length else { return code }
        return String(characters[0..<3]) + " \u{00B7} " +
            String(characters[3..<6])
    }
}
