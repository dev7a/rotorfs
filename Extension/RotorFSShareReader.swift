import Foundation
import RotorFSCore

/// The native owner of a share's Rust reader (CoreRust/src/reader.rs), which
/// it destroys when it goes. The reader connects the share's session, its
/// read lanes and its metadata channel, and runs every operation of the
/// volume made over it; the extension calls its exports directly
/// (Extension/RotorFSUnaryFileSystem.swift).
///
/// The core's stream jobs retain this owner from submission through return,
/// and its watch events and resume polls load it weakly and hold it through
/// the call (CoreRust/src/native.rs), so it is an Objective-C object. The
/// core calls back for what the owner keeps (RotorFSReaderNativeIO): the RDMA
/// route, the queue pair's owner from the handshake's publish until cleanup
/// takes it back, the lane readers it connects, and telemetry events. The
/// core makes each callback under its monitor, and cleanup makes one from
/// this owner's deinit, so every callback only borrows the owner.
final class RotorFSShareReader: NSObject, @unchecked Sendable {
    /// The Rust reader, which this owner destroys when it goes.
    private(set) var core: OpaquePointer!
    // Guarded by the reader's monitor.
    private var route: RotorFSReaderRoute
    /// The requested device's name, which the core borrows through endpoint
    /// creation; nil for none.
    private var device: UnsafeMutablePointer<CChar>?
    /// The queue pair's owner, from the handshake's publish until cleanup
    /// takes it back, and the core's slot for its view, which the core's
    /// posts and polls borrow. The slot holds the view exactly while this
    /// owner holds the queue pair's.
    private var rdma: OpaquePointer?
    private var view: UnsafeMutablePointer<UnsafePointer<RotorFSRDMAResources>?>!

    private init(_ configuration: UnsafePointer<RotorFSReaderConfig>, route: RotorFSReaderRoute) {
        self.route = route
        super.init()
        select(route)
        core = withUnsafePointer(to: Self.io) { io in
            RotorFSReaderCreate(Unmanaged.passUnretained(self).toOpaque(), configuration, io)
        }
        view = RotorFSReaderBorrowStorage(core).transport
    }

    deinit {
        RotorFSReaderDestroyCore(core)
        device?.deallocate()
    }

    /// A share's primary reader for `setup`, connected over the control
    /// channel `control`, which the call consumes.
    static func connect(_ setup: Setup, control: Int32) throws(RotorFSReaderError)
        -> RotorFSShareReader
    {
        let route = setup.route
        return try setup.withConfiguration { configuration in
            Result { () throws(RotorFSReaderError) in
                try connect(configuration, route: route, descriptor: control)
            }
        }.get()
    }

    /// A reader for `configuration` over `route`, whose first control
    /// channel `descriptor` connects; the call consumes the descriptor. A
    /// reader that fails to connect is cleaned up and reported by its
    /// failure.
    private static func connect(
        _ configuration: UnsafePointer<RotorFSReaderConfig>, route: RotorFSReaderRoute,
        descriptor: Int32
    ) throws(RotorFSReaderError) -> RotorFSShareReader {
        let reader = RotorFSShareReader(configuration, route: route)
        var failure = RotorFSReaderFailure()
        guard RotorFSReaderConnect(reader.core, descriptor, &failure) else {
            RotorFSReaderCleanup(reader.core)
            throw RotorFSReaderError(failure, operation: "connection")
        }
        return reader
    }

    /// Stops the mounted reader for good: its session admits no more work
    /// and does no more I/O, whatever still holds this owner. The file
    /// system invalidates a reader whose setup failed after it connected.
    func invalidate() {
        RotorFSReaderInvalidate(core)
    }

    /// What a share's primary reader is made with: the share it serves, its
    /// connection's broker, its performance page, the route it first asks
    /// for, and the access, transport and read lanes its credential grants.
    struct Setup {
        var trust: UUID
        var share: UUID
        var connection: UUID
        /// The broker's socket path, empty for none; the broker's process;
        /// and the container's broker root as the broker check reads it
        /// (RotorFSBrokerClient.root).
        var brokerSocket: String
        var brokerPID: pid_t
        var brokerRoot: Data?
        /// Where the reader keeps its performance page, empty for none.
        var telemetryPath: String
        var device: String?
        var clientGID: Data?
        var serverGID: Data?
        var write: Bool
        var tcp: Bool
        /// The read lanes, the primary among them.
        var lanes: UInt32

        /// The route the reader first asks for.
        var route: RotorFSReaderRoute {
            var route = RotorFSReaderRoute()
            let name = Array(
                (device ?? "").utf8.prefix(MemoryLayout.size(ofValue: route.device.bytes)))
            withUnsafeMutableBytes(of: &route.device.bytes) { $0.copyBytes(from: name) }
            route.device.length = name.count
            route.client = Self.field(clientGID)
            route.server = Self.field(serverGID)
            return route
        }

        /// Lends `body` the core's configuration, whose texts live through
        /// the call: the broker's socket path in UTF-8 and the performance
        /// page's path in its file-system representation.
        func withConfiguration<Value>(_ body: (UnsafePointer<RotorFSReaderConfig>) -> Value)
            -> Value
        {
            var configuration = RotorFSReaderConfig()
            configuration.trust = trust.uuid
            configuration.share = share.uuid
            configuration.connection = connection.uuid
            configuration.brokerPID = brokerPID
            configuration.laneCount = lanes
            configuration.trustPresent = true
            configuration.sharePresent = true
            configuration.brokerPresent = !brokerSocket.isEmpty
            configuration.write = write
            configuration.tcp = tcp
            let socket = configuration.brokerPresent ? Array(brokerSocket.utf8) : nil
            let root = configuration.brokerPresent ? brokerRoot.map(Array.init) : nil
            let page = telemetryPath.isEmpty ? nil : Self.representation(telemetryPath)
            return Self.lend(socket) { socket in
                Self.lend(root) { root in
                    Self.lend(page) { page in
                        configuration.brokerSocket = Self.text(socket)
                        configuration.brokerRoot = Self.text(root)
                        configuration.telemetryPath = page.map {
                            UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self)
                        }
                        return withUnsafePointer(to: configuration, body)
                    }
                }
            }
        }

        private static func field(_ data: Data?) -> RotorFSReaderBytes {
            var field = RotorFSReaderBytes()
            guard let data else { return field }
            field.present = true
            field.length = data.count
            withUnsafeMutableBytes(of: &field.bytes) { $0.copyBytes(from: data.prefix($0.count)) }
            return field
        }

        private static func text(_ bytes: UnsafeBufferPointer<UInt8>?) -> RotorFSReaderText {
            RotorFSReaderText(bytes: bytes?.baseAddress, length: bytes?.count ?? 0)
        }

        private static func lend<Value>(
            _ bytes: [UInt8]?, _ body: (UnsafeBufferPointer<UInt8>?) -> Value
        ) -> Value {
            guard let bytes else { return body(nil) }
            return bytes.withUnsafeBufferPointer { body($0) }
        }

        /// A path's file-system representation as NSString spells it,
        /// terminated; none for a path Foundation cannot represent.
        private static func representation(_ path: String) -> [UInt8]? {
            var bytes = [CChar](
                repeating: 0,
                count: CFStringGetMaximumSizeOfFileSystemRepresentation(path as CFString))
            guard (path as NSString).getFileSystemRepresentation(&bytes, maxLength: bytes.count)
            else { return nil }
            return bytes.map { UInt8(bitPattern: $0) }
        }
    }

    /// The route `route` names, as this owner keeps it: a device name that is
    /// not UTF-8 names no device, and a GID keeps at most 32 bytes.
    private func select(_ route: RotorFSReaderRoute) {
        var kept = route
        let name = withUnsafeBytes(of: route.device.bytes) {
            Array($0.prefix(min(route.device.length, $0.count)))
        }
        kept.device.length = String(validating: name, as: UTF8.self) == nil ? 0 : name.count
        kept.client = Self.kept(route.client)
        kept.server = Self.kept(route.server)
        self.route = kept
        device?.deallocate()
        device = nil
        if kept.device.length != 0 {
            let text = UnsafeMutablePointer<CChar>.allocate(capacity: name.count + 1)
            text.initialize(repeating: 0, count: name.count + 1)
            name.withUnsafeBytes {
                UnsafeMutableRawPointer(text).copyMemory(from: $0.baseAddress!, byteCount: $0.count)
            }
            device = text
        }
    }

    /// A GID as this owner keeps it: at most 32 bytes when given, and no
    /// bytes when not.
    private static func kept(_ gid: RotorFSReaderBytes) -> RotorFSReaderBytes {
        guard gid.present else { return RotorFSReaderBytes() }
        var kept = gid
        kept.length = min(gid.length, 32)
        return kept
    }

    /// What the core asks of its owner. Each borrows the owner.
    private static let io = RotorFSReaderNativeIO(
        release: { owner in Unmanaged<AnyObject>.fromOpaque(owner!).release() },
        route: { owner in borrow(owner) { $0.route } },
        select: { owner, route in borrow(owner) { $0.select(route!.pointee) } },
        device: { owner in borrow(owner) { UnsafePointer($0.device) } },
        publish: { owner, setup in
            borrow(owner) { reader in
                reader.rdma = setup!.pointee.created.owner
                reader.view.pointee = RotorFSRDMAOwnerView(reader.rdma)
            }
        },
        take: { owner in
            borrow(owner) { reader in
                defer { reader.rdma = nil }
                reader.view?.pointee = nil
                return reader.rdma
            }
        },
        child: { _, configuration, route, descriptor, failure in
            do throws(RotorFSReaderError) {
                let lane = try connect(configuration!, route: route!.pointee, descriptor: descriptor)
                return RotorFSReaderChild(
                    native: Unmanaged.passRetained(lane).toOpaque(), core: lane.core)
            } catch {
                failure?.pointee = error.failure
                return RotorFSReaderChild()
            }
        },
        event: { event, detail, text in
            RotorFSTelemetry.shared.recordEvent(
                String(cString: event!), detail: String(cString: detail!),
                text: text.map { String(cString: $0) })
        })

    /// The owner the core names, borrowed for `body`.
    private static func borrow<Result>(
        _ owner: UnsafeMutableRawPointer?, _ body: (RotorFSShareReader) -> Result
    ) -> Result {
        Unmanaged<RotorFSShareReader>.fromOpaque(owner!)._withUnsafeGuaranteedRef(body)
    }
}

/// A reader operation's refusal as Rust reports it: an errno and its static
/// text, or none for the server's own errno. The reply's NSError is made from
/// it when the reply is sent.
struct RotorFSReaderError: Error, @unchecked Sendable {
    /// The failure, whose text is Rust's static data.
    let failure: RotorFSReaderFailure
    /// What the share's failing operation is called.
    let operation: String

    init(_ failure: RotorFSReaderFailure, operation: String) {
        self.failure = failure
        self.operation = operation
    }

    /// The error in the POSIX domain: the text, or for the server's errno
    /// the operation's words for it.
    var error: NSError {
        let description =
            failure.message.map { String(cString: $0) }
            ?? "share \(operation) failed: \(String(cString: strerror(failure.code)))"
        return NSError(
            domain: NSPOSIXErrorDomain, code: Int(failure.code),
            userInfo: [NSLocalizedDescriptionKey: description])
    }
}
