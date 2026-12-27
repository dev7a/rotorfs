import Foundation

/// How a request to the background service failed, before anything the
/// service answered was read as a result.
enum RotorFSCommandServiceError: Error, Equatable {
    /// The service could not be reached, or its connection failed.
    case unavailable
    /// The service did not answer in the time the request allows.
    case timedOut
    /// The service runs another protocol or another build.
    case incompatible
    /// The answer could not be read.
    case invalidReply
    /// The service refused the request and said why.
    case refused(RotorFSCommandError)
}

/// The background service as the command uses it: the requests its second
/// service accepts. One instance holds one connection for the whole
/// command, and dropping or cancelling it ends the request in flight, which
/// the service cancels.
protocol RotorFSCommandService: AnyObject {
    /// The build identifier the service answered the handshake with.
    var buildIdentifier: String { get }
    /// The service's status, start and reconnect requests each wait at
    /// most `seconds` for the answer, and never longer than a request to
    /// the service's own state.
    func status(seconds: UInt64) throws -> RotorFSServiceReply
    func startConnection(id: UUID, seconds: UInt64) throws -> RotorFSServiceReply
    func reconnectConnection(
        id: UUID, eventID: UUID, seconds: UInt64
    ) throws -> RotorFSServiceReply
    func connectShare(
        trustID: UUID, shareID: UUID, timeoutSeconds: UInt64
    ) throws -> RotorFSTrustAndConnectResult
    /// The folders the paired Mac shares, which the service saves as its
    /// folder list, waiting at most `seconds` for the answer and never
    /// longer than a request to the service's own state.
    func browsePeer(trustID: UUID, seconds: UInt64) throws -> [RotorFSRemoteShare]
    func cancel()
}

/// The client of the background service's second Mach service, which
/// admits the `rotorfs` command alone. It makes the same handshake as the
/// app's client and refuses a service from another protocol or another
/// build: the build identifier is the one in the information property list
/// embedded in this executable.
final class RotorFSCommandServiceClient: RotorFSCommandService, @unchecked Sendable {
    private static let handshakeSeconds: UInt64 = 10
    /// The requests that answer from the service's own state.
    static let requestSeconds: UInt64 = 40
    private let connection: NSXPCConnection
    let buildIdentifier: String

    /// Connects to the service of the team that signed this executable,
    /// and requires the service's signature to be that team's background
    /// service.
    init(teamIdentifier: String) throws {
        let connection = NSXPCConnection(
            machServiceName: rotorFSAgentCommandMachServiceName(
                teamIdentifier: teamIdentifier),
            options: [])
        connection.remoteObjectInterface = NSXPCInterface(
            with: RotorFSAgentCommandXPCProtocol.self)
        connection.setCodeSigningRequirement(
            RotorFSCodeSigning.agentRequirement(
                teamIdentifier: teamIdentifier))
        connection.resume()
        let handshake: RotorFSServiceHandshake
        do {
            let data = try Self.requestData(
                connection: connection, seconds: Self.handshakeSeconds
            ) { proxy, reply in
                proxy.handshake(
                    clientProtocolVersion: rotorFSServiceProtocolVersion,
                    reply: reply)
            }
            guard let decoded = try? RotorFSServiceCoding.decodeHandshake(data)
            else { throw RotorFSCommandServiceError.invalidReply }
            guard RotorFSServiceCompatibility.accepts(decoded) else {
                throw RotorFSCommandServiceError.incompatible
            }
            handshake = decoded
        } catch {
            connection.invalidate()
            throw error
        }
        self.connection = connection
        buildIdentifier = handshake.buildIdentifier
    }

    deinit { connection.invalidate() }

    /// Ends the request in flight from another thread: the connection is
    /// invalidated, the request fails, and the service treats the loss of
    /// its client as that request's cancellation.
    func cancel() { connection.invalidate() }

    func status(seconds: UInt64) throws -> RotorFSServiceReply {
        try reply(seconds: seconds) { proxy, reply in proxy.status(reply: reply) }
    }

    func startConnection(id: UUID, seconds: UInt64) throws -> RotorFSServiceReply {
        try reply(seconds: seconds) { proxy, reply in
            proxy.startConnection(id: id, reply: reply)
        }
    }

    func reconnectConnection(
        id: UUID, eventID: UUID, seconds: UInt64
    ) throws -> RotorFSServiceReply {
        try reply(seconds: seconds) { proxy, reply in
            proxy.reconnectConnection(id: id, eventID: eventID, reply: reply)
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID, timeoutSeconds: UInt64
    ) throws -> RotorFSTrustAndConnectResult {
        try value(seconds: timeoutSeconds) { proxy, reply in
            proxy.connectShare(trustID: trustID, shareID: shareID, reply: reply)
        }
    }

    func browsePeer(
        trustID: UUID, seconds: UInt64
    ) throws -> [RotorFSRemoteShare] {
        try value(seconds: min(Self.requestSeconds, seconds)) { proxy, reply in
            proxy.browsePeer(trustID: trustID, reply: reply)
        }
    }

    private func reply(
        seconds: UInt64,
        _ body: (RotorFSAgentCommandXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> RotorFSServiceReply {
        let data = try Self.requestData(
            connection: connection, seconds: min(Self.requestSeconds, seconds), body)
        guard let reply = try? RotorFSServiceCoding.decodeReply(data) else {
            throw RotorFSCommandServiceError.invalidReply
        }
        return reply
    }

    private func value<Value: Codable & Equatable & Sendable>(
        seconds: UInt64,
        _ body: (RotorFSAgentCommandXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> Value {
        let data = try Self.requestData(
            connection: connection, seconds: seconds, body)
        guard let decoded = try? RotorFSServiceCoding.decoder().decode(
            RotorFSServiceValueReply<Value>.self, from: data) else {
            throw RotorFSCommandServiceError.invalidReply
        }
        if let error = decoded.error {
            throw RotorFSCommandServiceError.refused(error)
        }
        guard let value = decoded.value else {
            throw RotorFSCommandServiceError.invalidReply
        }
        return value
    }

    /// One request and its answer. The wait is a guard against a service
    /// that never answers; the service bounds its own requests.
    private static func requestData(
        connection: NSXPCConnection, seconds: UInt64,
        _ body: (RotorFSAgentCommandXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> Data {
        let answer = RotorFSCommandReplyBox()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            answer.store(error: error)
        }
        guard let service = proxy as? RotorFSAgentCommandXPCProtocol else {
            throw RotorFSCommandServiceError.unavailable
        }
        body(service) { data in answer.store(data: data) }
        guard let result = answer.wait(seconds: seconds) else {
            throw RotorFSCommandServiceError.timedOut
        }
        switch result {
        case .data(let data):
            // An empty answer is the service's protocol gate refusing a
            // request made before an accepted handshake.
            guard !data.isEmpty else {
                throw RotorFSCommandServiceError.invalidReply
            }
            return data
        case .error(let error):
            // The connection's own error names XPC, not anything the
            // person can act on, so it goes to the log.
            let failure = error as NSError
            RotorFSLog.xpc.error(
                "The command's service connection failed: \(failure.domain, privacy: .public) \(failure.code, privacy: .public) \(failure.localizedDescription, privacy: .private)")
            throw RotorFSCommandServiceError.unavailable
        }
    }
}

/// The first answer a request gets: its reply, or its connection's error.
private final class RotorFSCommandReplyBox: @unchecked Sendable {
    enum Answer {
        case data(Data)
        case error(Error)
    }

    private let lock = NSLock()
    private let answered = DispatchSemaphore(value: 0)
    private var answer: Answer?

    func store(data: Data) { store(.data(data)) }

    func store(error: Error) { store(.error(error)) }

    private func store(_ value: Answer) {
        lock.lock()
        let first = answer == nil
        if first { answer = value }
        lock.unlock()
        if first { answered.signal() }
    }

    func wait(seconds: UInt64) -> Answer? {
        let interval = DispatchTimeInterval.seconds(Int(clamping: seconds))
        guard answered.wait(timeout: .now() + interval) == .success else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return answer
    }
}
