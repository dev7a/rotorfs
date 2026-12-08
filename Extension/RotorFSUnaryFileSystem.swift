import FSKit
import Foundation
import OSLog
import RotorFSCore

/// The FSKit entry point. It presents one resource as one volume: a share
/// the Agent's broker hands over, or the no-network synthetic control.
///
/// One volume is admitted at a time. A load reserves the file system while
/// it sets up and an unload while its volume deactivates; while either is
/// pending, every other load and unload is refused with EBUSY, and so is a
/// load while a volume is mounted. The lock guards only that reservation
/// and the mounted volume: no setup step, FSKit call, deactivation or reply
/// runs under it, so any of them may reenter, and every reply runs after
/// the reservation is released. Replies may be called from any thread, and
/// a volume may complete its deactivation on one of Rust's.
final class RotorFSUnaryFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var changing = false
    private var volume: (any FSVolume & FSVolume.Handler)?

    func probeResource(
        resource: FSResource,
        replyHandler reply: @escaping @Sendable (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let description = RotorFSResourceDescription(resource) else {
            reply(.notRecognized, nil)
            return
        }
        // A load presents the container's volume.
        reply(
            .usable(
                name: description.route == .synthetic ? "RotorFS Synthetic" : "RotorFS Remote",
                containerID: FSContainerIdentifier(uuid: description.connection)),
            nil)
    }

    func loadResource(
        resource: FSResource, options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable (FSVolume?, (any Error)?) -> Void
    ) {
        // The reply may drop the last reference to this file system.
        withExtendedLifetime(self) {
            do throws(RotorFSMountFailure) {
                let volume = try load(
                    resource, readOnly: options.taskOptions.contains("--rdonly"),
                    format: options.taskOptions.contains("-f"))
                reply(volume, nil)
            } catch {
                reply(nil, error.error)
            }
        }
    }

    func unloadResource(
        resource: FSResource, options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        withExtendedLifetime(self) {
            let (reserved, mounted) = lock.withLock {
                () -> (Bool, (any FSVolume & FSVolume.Handler)?) in
                guard !changing else { return (false, nil) }
                changing = true
                return (true, volume)
            }
            guard reserved else {
                reply(RotorFSMountFailure.posix(EBUSY).error)
                return
            }
            guard let mounted else {
                unloaded(nil, reply: reply)
                return
            }
            // A completion that runs before deactivateVolume returns drops the
            // mounted lease; this one keeps the volume until the call returns.
            withExtendedLifetime(mounted) {
                mounted.deactivateVolume(options: []) { error in
                    // The completion holds this file system through its reply.
                    withExtendedLifetime(self) { self.unloaded(error, reply: reply) }
                }
            }
        }
    }

    /// Reserves the file system and sets the resource up. Formatting is not
    /// supported, and a resource that does not decode is refused before any
    /// broker sees it.
    private func load(
        _ resource: FSResource, readOnly: Bool, format: Bool
    ) throws(RotorFSMountFailure) -> any FSVolume & FSVolume.Handler {
        if format { throw .posix(ENOTSUP) }
        guard let description = RotorFSResourceDescription(resource) else {
            throw .unrecognized
        }
        let admitted = lock.withLock {
            guard !changing, volume == nil else { return false }
            changing = true
            return true
        }
        guard admitted else { throw .posix(EBUSY) }
        let result = Result { () throws(RotorFSMountFailure) in
            try setUp(description, readOnly: readOnly)
        }
        // The container is ready while the load still holds its reservation.
        if case .success = result { containerStatus = .ready }
        lock.withLock {
            volume = try? result.get()
            changing = false
        }
        return try result.get()
    }

    /// The volume for `description`. A share's credential comes from its
    /// broker, and its reader (RotorFSShareReader) connects the session,
    /// then its read lanes and metadata channel, then stats the share's
    /// root; a failure after the reader connected invalidates it before the
    /// reply.
    private func setUp(
        _ description: RotorFSResourceDescription, readOnly: Bool
    ) throws(RotorFSMountFailure) -> any FSVolume & FSVolume.Handler {
        let volumeID = FSContainerIdentifier(uuid: description.connection).volumeIdentifier
        guard case .broker(let socket, let pid) = description.route else {
            return RotorFSSyntheticVolume(
                identifier: volumeID, name: FSFileName(string: "RotorFS Synthetic"),
                fileSize: 32 << 30)
        }
        let root = RotorFSBrokerClient.root(of: RotorFSBrokerClient.container())
        let grant: RotorFSBrokerGrant
        do throws(RotorFSBrokerFailure) {
            grant = try RotorFSBrokerClient.credential(
                connection: description.connection, socket: socket, pid: pid, root: root)
        } catch {
            throw .broker(error)
        }
        let credential = grant.credential
        let setup = RotorFSShareReader.Setup(
            trust: credential.trustID, share: credential.shareID,
            connection: description.connection, brokerSocket: socket, brokerPID: pid,
            brokerRoot: root,
            telemetryPath: ((socket as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent("t"),
            device: credential.rdmaDevice, clientGID: credential.clientGID,
            serverGID: credential.serverGID, write: credential.readWrite && !readOnly,
            tcp: credential.initialTCP, lanes: UInt32(credential.readLaneSockets.count + 1),
            region: credential.region)
        let reader: RotorFSShareReader
        do throws(RotorFSReaderError) {
            reader = try RotorFSShareReader.connect(setup, control: grant.control.take())
        } catch {
            throw .reader(error)
        }
        do throws(RotorFSMountFailure) {
            let volume = try attach(
                reader, credential: credential, volumeID: volumeID, readOnly: readOnly)
            RotorFSLog.fskit.info(
                "event=share_connected detail=\(credential.shareName, privacy: .private)")
            // The read report's first window, wall time and process CPU,
            // opens when the extension's first share connects.
            _ = RotorFSTelemetry.shared
            return volume
        } catch {
            reader.invalidate()
            throw error
        }
    }

    /// The connected reader's volume, once its lanes and metadata channel
    /// are attached and it has found the credential's share with a
    /// directory at its root. Each step enters the reader's monitor; the
    /// caller holds the reader through the call.
    private func attach(
        _ reader: RotorFSShareReader, credential: RotorFSShareCredential,
        volumeID: FSVolume.Identifier, readOnly: Bool
    ) throws(RotorFSMountFailure) -> any FSVolume & FSVolume.Handler {
        var failure = RotorFSReaderFailure()
        // A broker socket path as the reader's broker requests spell it: its
        // UTF-8.
        let admitted = Self.lend(credential.readLaneSockets) { sockets in
            RotorFSReaderAdmitLanes(reader.core, sockets.baseAddress, sockets.count, &failure)
        }
        guard admitted else {
            throw .reader(RotorFSReaderError(failure, operation: "lane admission"))
        }
        // The write lanes, one on each read lane's link. A reader that does
        // not write connects none, whatever its credential lists.
        let joined = Self.lend(credential.writeLaneSockets) { sockets in
            RotorFSReaderAdmitWriteLanes(reader.core, sockets.baseAddress, sockets.count, &failure)
        }
        guard joined else {
            throw .reader(RotorFSReaderError(failure, operation: "write lane admission"))
        }
        let attached = Self.lend(credential.metadataSocket.map { [$0] } ?? []) { sockets in
            RotorFSReaderAttachMetadata(reader.core, sockets.first ?? RotorFSReaderText(), &failure)
        }
        guard attached else {
            throw .reader(RotorFSReaderError(failure, operation: "metadata attachment"))
        }
        // The names are compared scalar for scalar, as NSString compares
        // them, not by Swift's canonical equivalence.
        guard let name = Self.text(RotorFSReaderShareName(reader.core)),
            name.unicodeScalars.elementsEqual(credential.shareName.unicodeScalars)
        else { throw .posix(EPROTO) }
        let root = try Self.root(of: reader.core)
        guard root.type == TLShareItemTypeDirectory else { throw .posix(ENOTDIR) }
        guard
            let volume = RotorFSRemoteVolume(
                identifier: volumeID, name: FSFileName(string: credential.shareName),
                reader: reader.core, root: root, readOnly: readOnly)
        else { throw .posix(EIO) }
        return volume
    }

    /// The facts of the share's root, the empty path, as the reader looks
    /// it up.
    private static func root(of reader: OpaquePointer) throws(RotorFSMountFailure)
        -> RotorFSFileFacts
    {
        var input = RotorFSMetadataInput()
        input.request.operation = TLShareOperationLookup.rawValue
        input.validPaths = true
        let result = RotorFSReaderMetadata(reader, &input)
        defer { RotorFSMetadataProjectionRelease(result.value) }
        guard result.success else {
            throw .reader(RotorFSReaderError(result.failure, operation: "operation"))
        }
        guard RotorFSMetadataProjectionKind(result.value) == 1,
            let wire = RotorFSMetadataProjectionItem(result.value, 0).wire
        else { throw .posix(EIO) }
        let item = UnsafeRawPointer(wire).loadUnaligned(as: TLShareResponseWire.self)
        return RotorFSFileFacts(
            identity: UInt64(bigEndian: item.itemID),
            parentIdentity: UInt64(bigEndian: item.parentID),
            size: UInt64(bigEndian: item.size), allocated: UInt64(bigEndian: item.allocatedSize),
            type: UInt32(bigEndian: item.itemType), mode: UInt32(bigEndian: item.mode),
            uid: UInt32(bigEndian: item.uid), gid: UInt32(bigEndian: item.gid),
            links: UInt32(bigEndian: item.linkCount),
            modifiedSeconds: Int64(bigEndian: item.modifySeconds),
            modifiedNanoseconds: Int32(bigEndian: item.modifyNanoseconds))
    }

    /// A name the reader reports, as UTF-8 text in which every character
    /// stays, a leading byte-order mark included; nil for none and for text
    /// that is not UTF-8.
    private static func text(_ name: RotorFSReaderName) -> String? {
        guard name.length != 0 else { return nil }
        return withUnsafeBytes(of: name.bytes) {
            String(validating: $0.prefix(name.length), as: UTF8.self)
        }
    }

    /// Lends `body` each text's UTF-8, in one allocation that lives through
    /// the call.
    private static func lend<Value>(
        _ texts: [String], _ body: (UnsafeBufferPointer<RotorFSReaderText>) -> Value
    ) -> Value {
        let bytes = Array(texts.joined().utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            var start = 0
            let lent = texts.map { text in
                defer { start += text.utf8.count }
                return RotorFSReaderText(
                    bytes: buffer.baseAddress.map { $0 + start }, length: text.utf8.count)
            }
            return lent.withUnsafeBufferPointer(body)
        }
    }

    /// Ends an unload whatever its deactivation reported: the extension's
    /// read report (RotorFSTelemetry) is logged, the mounted volume and the
    /// reservation are released, and only then does the reply run.
    private func unloaded(_ error: (any Error)?, reply: @Sendable ((any Error)?) -> Void) {
        RotorFSTelemetry.shared.flush(label: "unload")
        let retired = lock.withLock {
            changing = false
            return volume.take()
        }
        // The volume's lease ends outside the lock, before the reply.
        _ = consume retired
        reply(error)
    }
}

/// Why a load or an unload failed. The reply's error is made from it when
/// the reply is sent.
enum RotorFSMountFailure: Error {
    /// A POSIX error with no text: ENOTSUP, EBUSY, EPROTO, ENOTDIR or EIO.
    case posix(Int32)
    /// The broker's refusal, in the broker's domain with Rust's text.
    case broker(RotorFSBrokerFailure)
    /// FSKit's code for a resource this module does not recognize.
    case unrecognized
    /// The reader's refusal, in the POSIX domain with Rust's text.
    case reader(RotorFSReaderError)

    var error: any Error {
        switch self {
        case .posix(let code): NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        case .unrecognized:
            NSError(domain: FSKitErrorDomain, code: FSError.Code.resourceUnrecognized.rawValue)
        case .broker(let failure): failure.error
        case .reader(let failure): failure.error
        }
    }
}

/// The resource a load names: `rotorfs://connection/<connection UUID>`
/// with exactly the `brokerPID` and `brokerSocket` query items, or
/// `rotorfs://synthetic`. Foundation decomposes the URL and Rust's
/// RotorFSMountDecode decides, consulting the broker socket check only for a
/// resource that is otherwise well formed.
struct RotorFSResourceDescription: Sendable {
    enum Route: Equatable, Sendable {
        case synthetic
        case broker(socket: String, pid: pid_t)
    }

    let connection: UUID
    let route: Route

    init?(_ resource: FSResource) {
        var input = RotorFSMountResourceInput()
        let url = (resource as? FSGenericURLResource).flatMap {
            NSURLComponents(url: $0.url, resolvingAgainstBaseURL: false)
        }
        input.generic = resource is FSGenericURLResource
        input.user = url?.user != nil
        input.password = url?.password != nil
        input.port = url?.port != nil
        input.fragment = url?.fragment != nil
        let path = (url?.path as NSString?)?.pathComponents ?? []
        input.pathCount = path.count
        if let uuid = path.last.flatMap(NSUUID.init(uuidString:)) {
            input.validUUID = true
            input.connection = (uuid as UUID).uuid
        }
            let scheme = url?.scheme?.lowercased()
        var texts = [scheme, url?.host?.lowercased(), path.first]
        // Each query name and value is percent-decoded here, because
        // queryItems drops a leading byte-order mark, which stays part of
        // the text.
        let query = url?.percentEncodedQueryItems ?? []
        input.queryCount = query.count
        if query.count == 2 {
            for item in query {
                texts.append((item.name as NSString).removingPercentEncoding)
                texts.append(item.value.flatMap { ($0 as NSString).removingPercentEncoding })
            }
        }
        let decoded = Self.lend(texts) { text -> (connection: UUID, route: Route)? in
            input.scheme = text[0]
            input.host = text[1]
            input.firstPath = text[2]
            if text.count == 7 {
                input.query = (
                    RotorFSMountQuery(name: text[3], value: text[4]),
                    RotorFSMountQuery(name: text[5], value: text[6]))
            }
            var output = RotorFSMountResource()
            guard
                RotorFSMountDecode(
                    &input, nil, { _, socket in
                        RotorFSResourceDescription.brokerSocketIsValid(String(mountText: socket))
                    },
                    &output)
            else { return nil }
            let route: Route =
                output.synthetic
                ? .synthetic
                : .broker(socket: String(mountText: output.socket), pid: output.broker)
            return (UUID(uuid: output.connection), route)
        }
        guard let decoded else { return nil }
        (connection, route) = decoded
    }

    /// Whether `socket` names a socket a broker of this user bound in the
    /// App Group container.
    static func brokerSocketIsValid(_ socket: String) -> Bool {
        RotorFSBrokerClient.socketIsValid(
            socket, root: RotorFSBrokerClient.root(of: RotorFSBrokerClient.container()))
    }

    /// Lends `body` each text's UTF-8 bytes, in one allocation that lives
    /// through the call; an absent or empty text is lent as no bytes.
    private static func lend<Value>(
        _ texts: [String?], _ body: ([RotorFSMountText]) -> Value
    ) -> Value {
        var bytes: [UInt8] = []
        let ranges = texts.map { text -> Range<Int> in
            let start = bytes.count
            bytes.append(contentsOf: text?.utf8 ?? "".utf8)
            return start..<bytes.count
        }
        return bytes.withUnsafeBufferPointer { buffer in
            body(
                ranges.map { range in
                    range.isEmpty
                        ? RotorFSMountText(bytes: nil, length: 0)
                        : RotorFSMountText(
                            bytes: buffer.baseAddress! + range.lowerBound, length: range.count)
                })
        }
    }
}

extension String {
    /// Text Rust validated as UTF-8 and lends for the call; every scalar,
    /// a leading byte-order mark included, stays part of the string.
    fileprivate init(mountText text: RotorFSMountText) {
        self.init(
            decoding: UnsafeBufferPointer(start: text.bytes, count: text.length), as: UTF8.self)
    }
}
