import Darwin
import Foundation
import RotorFSCore

/// One share server as a host serves it: the folder, the share it is, where
/// its authenticated listener binds and the peers it trusts from the start.
/// The Agent hands it to its hosted server.
struct RotorFSShareServerConfiguration: Equatable, Sendable {
    /// A trusted peer: its trust ID, its SPKI fingerprint as 64 hexadecimal
    /// digits, and the RDMA device of its direct route, or "" for a peer
    /// that has none.
    struct Peer: Equatable, Sendable {
        var trustID: UUID
        var fingerprint: String
        var rdmaDevice: String
    }

    /// Why a configuration was refused: the one value that is wrong.
    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalid(String)

        var description: String {
            switch self {
            case .invalid(let detail): return detail
            }
        }
    }

    var bindAddress: String
    var port: UInt16
    var root: String
    var shareID: UUID
    var name: String
    var readOnly: Bool
    var telemetryPath: String?
    var peers: [Peer]

    init(
        bindAddress: String, port: UInt16, root: String, shareID: UUID,
        name: String, readOnly: Bool, telemetryPath: String?, peers: [Peer]
    ) {
        self.bindAddress = bindAddress
        self.port = port
        self.root = root
        self.shareID = shareID
        self.name = name
        self.readOnly = readOnly
        self.telemetryPath = telemetryPath
        self.peers = peers
    }

    /// Refuses a configuration the server cannot serve: an empty or
    /// NUL-bearing path or address, port 0, a name that is not 1 to 64
    /// bytes, or a peer the registry would refuse.
    func validate() throws {
        for text in [bindAddress, root, name] + (telemetryPath.map { [$0] } ?? [])
            where text.isEmpty || text.utf8.contains(0) {
            throw Failure.invalid(
                "the address, paths and share name must be nonempty text")
        }
        guard port != 0 else { throw Failure.invalid("port must not be 0") }
        guard name.utf8.count <= Self.nameBytes else {
            throw Failure.invalid("share-name must be at most 64 bytes")
        }
        for peer in peers where !Self.valid(peer) {
            throw Failure.invalid(Self.peerFormat)
        }
    }

    private static let nameBytes = MemoryLayout.size(
        ofValue: TLShareConfigWire().shareName)
    static let peerFormat =
        "authorized-peer must be TRUST_UUID:SPKI_FINGERPRINT:RDMA_DEVICE"

    /// A nonzero trust ID, 64 hexadecimal digits, and a device name of
    /// letters, digits and underscores that fits the record with its NUL.
    static func valid(_ peer: Peer) -> Bool {
        let device = peer.rdmaDevice.utf8
        return withUnsafeBytes(of: peer.trustID.uuid, { $0.contains { $0 != 0 } }) &&
            peer.fingerprint.utf8.count == 64 &&
            peer.fingerprint.utf8.allSatisfy(\.isHexDigit) &&
            device.count < Int(TLShareRDMADeviceBytes) &&
            device.allSatisfy { $0.isLetterOrDigit || $0 == UInt8(ascii: "_") }
    }
}

/// The ASCII classes the share-server and helper configurations check bytes
/// of their text against.
extension UInt8 {
    var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self) ||
            (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self) ||
            (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }

    var isLetterOrDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self) ||
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(self) ||
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(self)
    }
}

