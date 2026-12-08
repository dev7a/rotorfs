import Foundation
import RotorFSCore

/// The extension's broker client. Swift finds the App Group container and
/// spells the two paths a broker request names as Foundation spells them;
/// Rust (CoreRust/src/broker.rs) checks the socket path, connects, checks
/// the peer, moves the request and the response, and decodes the
/// credential.
enum RotorFSBrokerClient {
    /// The App Group container the Agent's brokers bind their sockets in,
    /// for the group the bundle's Info.plist names.
    static func container() -> URL? {
        guard
            let group = Bundle.main.object(forInfoDictionaryKey: "RotorFSIPCApplicationGroup")
                as? String,
            !group.isEmpty
        else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    /// The container's broker root as the broker check reads it: the `b`
    /// directory with symlinks resolved and then standardized, in UTF-8.
    /// None without a container, for one that is not a file URL, and for a
    /// root that holds U+0000.
    static func root(of container: URL?) -> Data? {
        guard let container, container.isFileURL else { return nil }
        let resolved = container.appendingPathComponent("b", isDirectory: true)
            .resolvingSymlinksInPath()
        let root = (resolved.path as NSString).standardizingPath
        guard !root.utf8.contains(0) else { return nil }
        return Data(root.utf8)
    }

    /// Whether `socket` names a socket a broker of this user bound under
    /// `root`.
    static func socketIsValid(_ socket: String, root: Data?) -> Bool {
        withPaths(socket, root) { RotorFSBrokerValid($0) }
    }

    /// A new mount's credential for `connection`, from the broker at
    /// `socket` under `root`, which must be this user's process `pid`.
    static func credential(
        connection: UUID, socket: String, pid: pid_t, root: Data?
    ) throws(RotorFSBrokerFailure) -> RotorFSBrokerGrant {
        var value = RotorFSBrokerCredential()
        let result = withPaths(socket, root) { paths in
            withUnsafeBytes(of: connection.uuid) { identifier in
                // Operation 0 asks for a credential, argument 0 with a new
                // mount's access intent.
                RotorFSBrokerExchange(
                    paths, pid, identifier.assumingMemoryBound(to: UInt8.self).baseAddress, 0, 0,
                    &value)
            }
        }
        guard result.success else { throw RotorFSBrokerFailure(result) }
        return RotorFSBrokerGrant(
            credential: RotorFSShareCredential(value),
            control: RotorFSBrokerControl(result.descriptor))
    }

    /// Lends Rust the socket path's file-system representation and the
    /// root for the call.
    private static func withPaths<Result>(
        _ socket: String, _ root: Data?, _ body: (UnsafePointer<RotorFSBrokerPaths>) -> Result
    ) -> Result {
        lend(representation(socket)) { socket in
            lend(root) { root in
                var paths = RotorFSBrokerPaths(
                    socket: socket?.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    socketLength: socket?.count ?? 0,
                    root: root?.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    rootLength: root?.count ?? 0)
                return body(&paths)
            }
        }
    }

    private static func lend<Bytes: ContiguousBytes, Result>(
        _ bytes: Bytes?, _ body: (UnsafeRawBufferPointer?) -> Result
    ) -> Result {
        guard let bytes else { return body(nil) }
        return bytes.withUnsafeBytes { body($0) }
    }

    /// A path's file-system representation as NSString spells it, which
    /// decomposes it. A path that holds U+0000 anywhere has none, since the
    /// representation would drop one at the end, and neither does a path
    /// that Foundation cannot represent, the empty path among them.
    private static func representation(_ path: String) -> [UInt8]? {
        guard !path.utf8.contains(0) else { return nil }
        var bytes = [CChar](
            repeating: 0, count: CFStringGetMaximumSizeOfFileSystemRepresentation(path as CFString))
        guard (path as NSString).getFileSystemRepresentation(&bytes, maxLength: bytes.count) else {
            return nil
        }
        return bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    }
}

/// A share's credential as its broker granted it. Every text keeps every
/// character its bytes carry, a leading byte-order mark included.
struct RotorFSShareCredential: Sendable {
    let shareName: String
    let trustID: UUID
    let shareID: UUID
    let readWrite: Bool
    let initialTCP: Bool
    /// The RDMA device and the client's and server's GIDs; none over TCP.
    let rdmaDevice: String?
    let clientGID: Data?
    let serverGID: Data?
    /// The read lanes beside the primary, and the metadata sibling, if any.
    let readLaneSockets: [String]
    let metadataSocket: String?
    /// The session's write lanes, in the read lanes' order, the primary's
    /// first: none, or one for each read lane.
    let writeLaneSockets: [String]
    /// The region the lane shares with the Agent and the ID of the Agent's
    /// link, as Rust decoded them: all zero for a credential that names no
    /// region, a TCP lane's and the metadata sibling's.
    let region: RotorFSReaderRegion

    /// The credential Rust decoded, whose texts it validated: the device is
    /// ASCII, the share name and socket paths UTF-8.
    fileprivate init(_ value: RotorFSBrokerCredential) {
        func text<Field>(_ field: Field, _ length: some BinaryInteger) -> String {
            withUnsafeBytes(of: field) {
                String(decoding: $0.prefix(Int(length)), as: UTF8.self)
            }
        }
        shareName = text(value.name, value.nameLength)
        trustID = UUID(uuid: value.trust)
        shareID = UUID(uuid: value.share)
        readWrite = value.writable
        initialTCP = value.tcp
        rdmaDevice = value.deviceLength == 0 ? nil : text(value.device, value.deviceLength)
        clientGID = value.tcp ? nil : withUnsafeBytes(of: value.client) { Data($0) }
        serverGID = value.tcp ? nil : withUnsafeBytes(of: value.server) { Data($0) }
        let socketBytes = MemoryLayout.size(ofValue: value.metadataSocket)
        let lengths = withUnsafeBytes(of: value.laneLengths) {
            Array($0.assumingMemoryBound(to: UInt16.self))
        }
        readLaneSockets = withUnsafeBytes(of: value.lanes) { lanes in
            (0..<Int(value.laneCount)).map { lane in
                String(
                    decoding: lanes[lane * socketBytes..<lane * socketBytes + Int(lengths[lane])],
                    as: UTF8.self)
            }
        }
        metadataSocket =
            value.metadataSocketLength == 0
            ? nil : text(value.metadataSocket, value.metadataSocketLength)
        let writerLengths = withUnsafeBytes(of: value.writerLengths) {
            Array($0.assumingMemoryBound(to: UInt16.self))
        }
        writeLaneSockets = withUnsafeBytes(of: value.writers) { writers in
            (0..<Int(value.writerCount)).map { lane in
                String(
                    decoding: writers[
                        lane * socketBytes..<lane * socketBytes + Int(writerLengths[lane])],
                    as: UTF8.self)
            }
        }
        region = RotorFSReaderRegion(
            name: value.regionName, bytes: value.regionBytes, link: value.link)
    }
}

/// A credential and the connection it arrived on.
struct RotorFSBrokerGrant: ~Copyable {
    let credential: RotorFSShareCredential
    let control: RotorFSBrokerControl
}

/// The connection a credential arrived on, which carries the share's
/// control channel from then on. It closes when it is dropped, unless it is
/// taken first.
struct RotorFSBrokerControl: ~Copyable {
    private let descriptor: Int32

    init(_ descriptor: Int32) { self.descriptor = descriptor }

    /// Hands the descriptor to its next owner.
    consuming func take() -> Int32 {
        let descriptor = self.descriptor
        discard self
        return descriptor
    }

    deinit { close(descriptor) }
}

/// A broker request that failed, as Rust reports it: an errno and its
/// static text. A mount replies with it as an NSError in the broker domain.
struct RotorFSBrokerFailure: Error {
    let code: Int32
    let message: String

    fileprivate init(_ result: RotorFSBrokerResult) {
        code = result.error
        message = result.message.map { String(cString: $0) } ?? ""
    }

    var error: NSError {
        NSError(
            domain: "com.dev7a.RotorFS.broker", code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: message])
    }
}
