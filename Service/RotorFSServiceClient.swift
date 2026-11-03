import Foundation

enum RotorFSServiceClientError: LocalizedError {
    case unavailable(String)
    case invalidReply
    case incompatible

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail): return detail
        case .invalidReply: return "The RotorFS service returned an invalid response."
        case .incompatible:
            let entry = RotorFSReportCode.rfs321
            return "\(entry.message) \(entry.recovery)"
        }
    }
}

final class RotorFSServiceClient {
    private static let handshakeTimeout: DispatchTimeInterval = .seconds(10)
    private static let requestTimeout: DispatchTimeInterval = .seconds(40)
    /// A trust transaction proves, waits for the person at the other Mac
    /// to press Trust, commits, resolves, and starts a connection; the
    /// wait ends at the prepared transaction's five-minute expiry, and
    /// the Agent bounds the whole verb at 330 s.
    private static let longRequestTimeout: DispatchTimeInterval = .seconds(360)
    /// The folder chooser waits on the user; a client that stops waiting
    /// invalidates its connection, which closes the panel.
    private static let folderChoiceTimeout: DispatchTimeInterval =
        .seconds(30 * 60)
    /// The notification-authorization request shows macOS's own alert and
    /// answers when the user does, so it waits on the same terms as the
    /// folder chooser: a client that stops waiting invalidates its
    /// connection, and the ordinary request timeout would report the
    /// service unresponsive while the alert was still on screen.
    private static let notificationAuthorizationTimeout: DispatchTimeInterval =
        .seconds(30 * 60)
    private static let cancellationCheckNanoseconds: UInt64 = 100_000_000
    private let connection: NSXPCConnection

    init() throws {
        let teamIdentifier = try RotorFSCodeSigning.currentTeamIdentifier()
        connection = NSXPCConnection(
            machServiceName: rotorFSAgentMachServiceName(
                teamIdentifier: teamIdentifier),
            options: [])
        connection.remoteObjectInterface = NSXPCInterface(
            with: RotorFSAgentXPCProtocol.self)
        connection.setCodeSigningRequirement(
            RotorFSCodeSigning.agentRequirement(
                teamIdentifier: teamIdentifier))
        connection.resume()
        do {
            let data = try Self.requestData(
                connection: connection, timeout: Self.handshakeTimeout
            ) { proxy, reply in
                proxy.handshake(
                    clientProtocolVersion: rotorFSServiceProtocolVersion,
                    reply: reply)
            }
            let handshake: RotorFSServiceHandshake
            do {
                handshake = try RotorFSServiceCoding.decodeHandshake(data)
            } catch {
                throw RotorFSServiceClientError.invalidReply
            }
            guard RotorFSServiceCompatibility.accepts(handshake) else {
                throw RotorFSServiceClientError.incompatible
            }
        } catch let failure {
            connection.invalidate()
            throw failure
        }
    }

    deinit { connection.invalidate() }

    /// Ends a request in flight from another thread: the connection is
    /// invalidated, the request fails as unavailable, and the Agent treats
    /// the loss of the client as that verb's stop request.
    func cancel() { connection.invalidate() }

    func status() throws -> RotorFSServiceReply {
        try request { proxy, reply in proxy.status(reply: reply) }
    }

    func performance(historySeconds: UInt64 = 60) throws -> RotorFSServicePerformanceSnapshot {
        let data = try Self.requestData(
            connection: connection, timeout: Self.requestTimeout
        ) { $0.performance(historySeconds: historySeconds, reply: $1) }
        return try JSONDecoder().decode(
            RotorFSServicePerformanceSnapshot.self, from: data)
    }

    func reload() throws -> RotorFSServiceReply {
        try request { proxy, reply in proxy.reload(reply: reply) }
    }

    func reloadShare(
        id: UUID, pauseToken: String? = nil
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.reloadShare(
                id: id, pauseToken: pauseToken, reply: reply)
        }
    }

    func reloadConnection(
        id: UUID, pauseToken: String? = nil
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.reloadConnection(id: id, pauseToken: pauseToken, reply: reply)
        }
    }

    func startShare(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.startShare(id: id, reply: reply)
        }
    }

    func stopShare(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.stopShare(id: id, reply: reply)
        }
    }

    func pauseShare(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.pauseShare(id: id, reply: reply)
        }
    }

    func resumeShare(
        id: UUID, pauseToken: String
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.resumeShare(
                id: id, pauseToken: pauseToken, reply: reply)
        }
    }

    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.markShareConfigurationAmbiguous(
                id: id, pauseToken: pauseToken, detail: detail,
                reply: reply)
        }
    }

    func startConnection(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.startConnection(id: id, reply: reply)
        }
    }

    func reconnectConnection(
        id: UUID, eventID: UUID
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.reconnectConnection(
                id: id, eventID: eventID, reply: reply)
        }
    }

    func upgradeConnection(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.upgradeConnection(id: id, reply: reply)
        }
    }

    func stopConnection(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.stopConnection(id: id, reply: reply)
        }
    }

    func dismissConnectionInterruption(
        connectionID: UUID, eventID: UUID
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.dismissConnectionInterruption(
                connectionID: connectionID, eventID: eventID, reply: reply)
        }
    }

    func pauseConnection(id: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.pauseConnection(id: id, reply: reply)
        }
    }

    func resumeConnection(
        id: UUID, pauseToken: String
    ) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.resumeConnection(
                id: id, pauseToken: pauseToken, reply: reply)
        }
    }

    func disconnectPeer(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.disconnectPeer(trustID: trustID, reply: reply)
        }
    }

    func reconcilePeerTrust(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.reconcilePeerTrust(trustID: trustID, reply: reply)
        }
    }

    func revokePeerRuntime(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.revokePeerRuntime(trustID: trustID, reply: reply)
        }
    }

    func approvePendingTrust(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.approvePendingTrust(trustID: trustID, reply: reply)
        }
    }

    func declinePendingTrust(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.declinePendingTrust(trustID: trustID, reply: reply)
        }
    }

    func trustAwaitsApproval(trustID: UUID) throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.trustAwaitsApproval(trustID: trustID, reply: reply)
        }
    }

    /// The sentence this verb's own timeout fails with. It is a static so
    /// the App can recognise it: an alert nobody answered for half an hour
    /// is that request's own answer, not a service that went away, and the
    /// App has nothing else in the error to tell the two apart.
    static let notificationAuthorizationTimedOutMessage =
        "The notification request was left unanswered too long. Turn notifications on again."

    func requestTrustNotificationAuthorization() throws
        -> RotorFSServiceReply
    {
        try request(
            timeout: Self.notificationAuthorizationTimeout,
            timedOut: Self.notificationAuthorizationTimedOutMessage
        ) { proxy, reply in
            proxy.requestTrustNotificationAuthorization(reply: reply)
        }
    }

    func readiness() throws -> RotorFSServiceReadiness {
        try requestValue { proxy, reply in proxy.readiness(reply: reply) }
    }

    func createIdentity() throws -> RotorFSIdentityStatus {
        try requestValue { proxy, reply in
            proxy.createIdentity(reply: reply)
        }
    }

    /// The folder the user chose in the Agent's open panel, or nil when
    /// the user cancelled it.
    func chooseShareFolder() throws -> RotorFSChosenShareFolder? {
        let choice: RotorFSShareFolderChoice = try requestValue(
            timeout: Self.folderChoiceTimeout,
            timedOut: "The folder dialog was left open too long. Choose the folder again."
        ) { proxy, reply in
            proxy.chooseShareFolder(reply: reply)
        }
        return choice.folder
    }

    /// Transfers a Finder selection's temporary access to the Agent,
    /// which returns its own persistent grant for the share confirmation.
    /// This does not create or start a share.
    func adoptSelectedShareFolder(bookmark: Data) throws -> RotorFSChosenShareFolder {
        try requestValue { proxy, reply in
            proxy.adoptSelectedShareFolder(bookmark: bookmark, reply: reply)
        }
    }

    /// A nil `name` asks the Agent to name the share after its folder.
    /// `id` is the share being asked for: retrying the same request after a
    /// lost reply returns the share the Agent already committed under that
    /// ID rather than creating a second one.
    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool
    ) throws -> RotorFSShareRecord {
        try requestValue { proxy, reply in
            proxy.addShare(
                id: id, name: name, bookmark: bookmark, readOnly: readOnly,
                reply: reply)
        }
    }

    func removeShare(id: UUID) throws -> String {
        let message: RotorFSServiceMessage = try requestValue { proxy, reply in
            proxy.removeShare(id: id, reply: reply)
        }
        return message.message
    }

    func removeConnection(id: UUID) throws -> String {
        let message: RotorFSServiceMessage = try requestValue { proxy, reply in
            proxy.removeConnection(id: id, reply: reply)
        }
        return message.message
    }

    func resetConfiguration() throws -> RotorFSServiceReply {
        try request { proxy, reply in
            proxy.resetConfiguration(reply: reply)
        }
    }

    func changeShareAccess(
        id: UUID, access: RotorFSWireAccess
    ) throws -> RotorFSShareRecord {
        try requestValue { proxy, reply in
            proxy.changeShareAccess(
                id: id, access: access.rawValue, reply: reply)
        }
    }

    func discoverPhysicalPeers() throws -> RotorFSPeerDiscoveryResult {
        try requestValue { proxy, reply in
            proxy.discoverPhysicalPeers(reply: reply)
        }
    }

    func peerCatalog(discoveryID: UUID) throws -> [RotorFSRemoteShare] {
        try requestValue { proxy, reply in
            proxy.peerCatalog(discoveryID: discoveryID, reply: reply)
        }
    }

    func browsePeer(trustID: UUID) throws -> [RotorFSRemoteShare] {
        try requestValue { proxy, reply in
            proxy.browsePeer(trustID: trustID, reply: reply)
        }
    }

    func trustPeer(
        discoveryID: UUID, expectation: RotorFSTrustLinkExpectation
    ) throws -> RotorFSTrustResult {
        let encoded = RotorFSServiceCoding.encode(expectation)
        return try requestValue(
            timeout: Self.longRequestTimeout
        ) { proxy, reply in
            proxy.trustPeer(
                discoveryID: discoveryID, expectation: encoded, reply: reply)
        }
    }

    func trustAndConnect(
        discoveryID: UUID, shareID: UUID
    ) throws -> RotorFSTrustAndConnectResult {
        try requestValue(timeout: Self.longRequestTimeout) { proxy, reply in
            proxy.trustAndConnect(
                discoveryID: discoveryID, shareID: shareID, reply: reply)
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID
    ) throws -> RotorFSTrustAndConnectResult {
        try requestValue(timeout: Self.longRequestTimeout) { proxy, reply in
            proxy.connectShare(trustID: trustID, shareID: shareID, reply: reply)
        }
    }

    func revokePeerTrust(trustID: UUID) throws -> RotorFSPeerRevocationResult {
        try requestValue(timeout: Self.longRequestTimeout) { proxy, reply in
            proxy.revokePeerTrust(trustID: trustID, reply: reply)
        }
    }

    /// A verb reply: the value, or the command error the Agent presented,
    /// thrown as it arrived.
    private func requestValue<Value: Codable & Equatable & Sendable>(
        timeout: DispatchTimeInterval = RotorFSServiceClient.requestTimeout,
        timedOut: String = RotorFSServiceClient.unresponsiveMessage,
        _ body: (RotorFSAgentXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> Value {
        let data = try Self.requestData(
            connection: connection, timeout: timeout, timedOut: timedOut,
            body)
        let decoded: RotorFSServiceValueReply<Value>
        do {
            decoded = try RotorFSServiceCoding.decoder().decode(
                RotorFSServiceValueReply<Value>.self, from: data)
        } catch {
            throw RotorFSServiceClientError.invalidReply
        }
        if let error = decoded.error { throw error }
        guard let value = decoded.value else {
            throw RotorFSServiceClientError.invalidReply
        }
        return value
    }

    private func request(
        timeout: DispatchTimeInterval = RotorFSServiceClient.requestTimeout,
        timedOut: String = RotorFSServiceClient.unresponsiveMessage,
        _ body: (RotorFSAgentXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> RotorFSServiceReply {
        let data = try Self.requestData(
            connection: connection, timeout: timeout, timedOut: timedOut,
            body)
        return try RotorFSServiceCoding.decodeReply(data)
    }

    /// A service that never answers and one whose connection failed read
    /// the same to the person: the background service is not responding,
    /// and the one thing they can do about it is in Login Items.
    static let unresponsiveMessage =
        "\(RotorFSReportCode.rfs366.message) \(RotorFSReportCode.rfs366.recovery)"

    private static func requestData(
        connection: NSXPCConnection, timeout: DispatchTimeInterval,
        timedOut: String = RotorFSServiceClient.unresponsiveMessage,
        _ body: (RotorFSAgentXPCProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> Data {
        let result = RotorFSServiceReplyBox()
        let semaphore = DispatchSemaphore(value: 0)
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            result.store(error: error)
            semaphore.signal()
        }
        guard let service = proxy as? RotorFSAgentXPCProtocol else {
            throw RotorFSServiceClientError.unavailable(
                "The RotorFS service interface is unavailable.")
        }
        body(service) { data in
            result.store(data: data)
            semaphore.signal()
        }
        let deadline = DispatchTime.now() + timeout
        while true {
            if Task.isCancelled {
                connection.invalidate()
                throw CancellationError()
            }
            let now = DispatchTime.now()
            guard now.uptimeNanoseconds < deadline.uptimeNanoseconds else {
                throw RotorFSServiceClientError.unavailable(timedOut)
            }
            let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let interval = min(remaining, cancellationCheckNanoseconds)
            if semaphore.wait(
                timeout: now + .nanoseconds(Int(interval))) == .success {
                break
            }
        }
        if let error = result.error {
            // Every build's Agent answers the same service name. One this
            // client accepts but that runs another build fails the
            // handshake (RFS-321): an Agent whose bundle was moved aside
            // when RotorFS.app was replaced, which still validates where
            // it went. One it refuses fails the connection here: an Agent
            // whose bundle was overwritten or deleted under it, or no
            // Agent at all. On either failure the App asks the update
            // marker whether that Agent is finishing an update. The
            // connection's own error names XPC, not anything the person
            // can act on, so it goes to the log and the sentence says what
            // they can do.
            let failure = error as NSError
            RotorFSLog.xpc.error(
                "The Agent connection failed: \(failure.domain, privacy: .public) \(failure.code, privacy: .public) \(failure.localizedDescription, privacy: .private)")
            throw RotorFSServiceClientError.unavailable(unresponsiveMessage)
        }
        guard let data = result.data, !data.isEmpty else {
            throw RotorFSServiceClientError.invalidReply
        }
        return data
    }
}

private final class RotorFSServiceReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var storedError: Error?

    var data: Data? { lock.withLock { storedData } }
    var error: Error? { lock.withLock { storedError } }

    func store(data: Data) {
        lock.withLock { storedData = data }
    }

    func store(error: Error) {
        lock.withLock { storedError = error }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
