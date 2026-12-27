import AppKit
import Darwin
import Foundation
import OSLog
import RotorFSCore

private enum RotorFSAgentStartupError: LocalizedError {
    case invalidIPCApplicationGroup
    case invalidSharedMemoryApplicationGroup

    var errorDescription: String? {
        switch self {
        case .invalidIPCApplicationGroup:
            return "The RotorFS IPC App Group is unavailable to the service Agent."
        case .invalidSharedMemoryApplicationGroup:
            return "The RotorFS shared-memory App Group is unavailable to the service Agent."
        }
    }
}

private final class RotorFSAgentDataReply: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Data) -> Void)?

    init(_ handler: @escaping (Data) -> Void) {
        self.handler = handler
    }

    func send(_ data: Data) {
        let pending = lock.withLock { () -> ((Data) -> Void)? in
            defer { handler = nil }
            return handler
        }
        pending?(data)
    }
}

/// One client's open folder panel, so the client's disconnection can
/// close it.
private final class RotorFSFolderChoiceSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RotorFSShareFolderChooser.Session?

    /// Holds the session, returning the one it replaces (a completed
    /// session that had not been released yet).
    func hold(
        _ session: RotorFSShareFolderChooser.Session
    ) -> RotorFSShareFolderChooser.Session? {
        lock.withLock {
            defer { self.session = session }
            return self.session
        }
    }

    /// Releases this session, and only this one.
    func release(_ session: RotorFSShareFolderChooser.Session) {
        lock.withLock {
            if self.session === session { self.session = nil }
        }
    }

    func take() -> RotorFSShareFolderChooser.Session? {
        lock.withLock {
            defer { session = nil }
            return session
        }
    }
}


/// One client's connection to either of the Agent's listeners: the
/// protocol gate its handshake opens, the flag its going away sets, and
/// the verbs the app's interface and the `rotorfs` command's both carry,
/// so the two services perform them through this one copy.
private final class RotorFSAgentClientConnection {
    let supervisor: RotorFSShareSupervisor
    private let protocolGate = RotorFSServiceProtocolGate()
    private(set) weak var connection: NSXPCConnection?
    /// Set when the client's connection goes away: a client invalidates
    /// its connection when its task is cancelled, and a running peer verb
    /// treats that as its stop request.
    let cancellation = RotorFSAbandonedFlag()

    init(supervisor: RotorFSShareSupervisor, connection: NSXPCConnection) {
        self.supervisor = supervisor
        self.connection = connection
    }

    /// Whether a client its listener's code-signing requirement let
    /// through runs as the Agent's own user. NSXPCListener refuses a
    /// client that fails the requirement before the delegate runs, so only
    /// the client can log that refusal; the user check is the Agent's own.
    static func runsAsAgentUser(_ connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else {
            RotorFSLog.xpc.error(
                "XPC connection refused: pid \(connection.processIdentifier, privacy: .public) runs as uid \(connection.effectiveUserIdentifier, privacy: .public), not the Agent's user")
            return false
        }
        return true
    }

    /// Exports `service` through `interface` alone and resumes the
    /// connection. A client that cancels invalidates its connection, and
    /// `disconnected` is what stops the verbs still running for it.
    static func export(
        _ service: NSObject, through interface: Protocol,
        on connection: NSXPCConnection,
        disconnected: @escaping () -> Void
    ) {
        connection.exportedInterface = NSXPCInterface(with: interface)
        connection.exportedObject = service
        connection.invalidationHandler = disconnected
        connection.interruptionHandler = disconnected
        connection.resume()
    }

    /// The client went away: its running peer verbs stop.
    func clientDidDisconnect() {
        cancellation.set()
    }

    func handshake(
        clientProtocolVersion: Int, reply: @escaping (Data) -> Void
    ) {
        reply(RotorFSServiceCoding.encode(protocolGate.negotiate(
            clientProtocolVersion: clientProtocolVersion)))
    }

    func startConnection(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.startConnection(id: id)))
        }
    }

    /// Reconnect: recorded and returned, as a start is. The route walk
    /// off the cable is the slow part and it happens on the session's own
    /// thread, so this must not sit on the delivery queue waiting for it.
    func reconnectConnection(
        id: UUID, eventID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.reconnectConnection(id: id, eventID: eventID)))
        }
    }

    func browsePeer(trustID: UUID, reply: @escaping (Data) -> Void) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(supervisor.browsePeer(
                trustID: trustID, cancellation: cancellation))
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID, reply: @escaping (Data) -> Void
    ) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(supervisor.connectShare(
                trustID: trustID, shareID: shareID,
                cancellation: cancellation))
        }
    }

    /// A verb that does network work or waits on the supervisor replies
    /// off the XPC delivery queue when it ends.
    func performOffDeliveryQueue(
        reply: @escaping (Data) -> Void,
        operation: @escaping @Sendable (RotorFSShareSupervisor) -> Data
    ) {
        perform(reply: reply) {
            let pendingReply = RotorFSAgentDataReply(reply)
            let supervisor = self.supervisor
            DispatchQueue.global(qos: .userInitiated).async {
                pendingReply.send(operation(supervisor))
            }
        }
    }

    func perform(
        reply: @escaping (Data) -> Void, operation: () -> Void
    ) {
        guard protocolGate.perform(operation) else {
            RotorFSLog.xpc.error(
                "XPC verb refused: pid \(self.connection?.processIdentifier ?? 0, privacy: .public) has not negotiated the protocol")
            reply(Data())
            connection?.invalidate()
            return
        }
    }
}

private final class RotorFSAgentService: NSObject, RotorFSAgentXPCProtocol {
    private let client: RotorFSAgentClientConnection
    private let notificationPublisher: RotorFSTrustNotificationPublisher
    private let folderChooser: RotorFSShareFolderChooser
    /// Where the app's own polls are stamped, shared by every connection:
    /// the trust banner asks it whether RotorFS is running here.
    private let appPoll: RotorFSAppPollRecord
    private let folderChoice = RotorFSFolderChoiceSlot()
    private var supervisor: RotorFSShareSupervisor { client.supervisor }
    private var cancellation: RotorFSAbandonedFlag { client.cancellation }

    init(
        client: RotorFSAgentClientConnection,
        notificationPublisher: RotorFSTrustNotificationPublisher,
        folderChooser: RotorFSShareFolderChooser,
        appPoll: RotorFSAppPollRecord
    ) {
        self.client = client
        self.notificationPublisher = notificationPublisher
        self.folderChooser = folderChooser
        self.appPoll = appPoll
    }

    /// The client went away: running peer verbs stop, and its folder
    /// panel closes.
    func clientDidDisconnect() {
        client.clientDidDisconnect()
        folderChoice.take()?.cancel()
    }

    func handshake(
        clientProtocolVersion: Int, reply: @escaping (Data) -> Void
    ) {
        client.handshake(
            clientProtocolVersion: clientProtocolVersion, reply: reply)
    }

    func status(reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            noteAppClientPoll()
            reply(RotorFSServiceCoding.encode(
                carryingNotificationState(supervisor.status())))
        }
    }

    /// The app's own poll is what tells the Agent that RotorFS is running
    /// here, so an arriving trust can be left to it to announce. Both
    /// polling verbs stamp it: the app lives on `reload`, and reads
    /// `status` when Finder ejects or mounts a volume. The stamp goes down
    /// on the XPC delivery queue, before the reply, so no reply carries a
    /// trust the Agent has not yet credited to the app.
    private func noteAppClientPoll() {
        guard let processIdentifier = client.connection?.processIdentifier
        else {
            return
        }
        appPoll.record(processIdentifier: processIdentifier)
    }

    /// Only this process can ask macOS whether its notifications are
    /// delivered, so every reply that carries a status carries the answer
    /// for the App's Settings footer — the five-second `reload` the App
    /// lives on as much as the `status` a mount or eject triggers. Left to
    /// `status` alone, the footer changed only when a volume did.
    private func carryingNotificationState(
        _ current: RotorFSServiceReply
    ) -> RotorFSServiceReply {
        Self.carryingNotificationState(
            current, from: notificationPublisher)
    }

    /// The same stamp, made without the service object. The authorization
    /// verb replies from macOS's own alert, in a completion the publisher
    /// calls whenever the user answers, and that completion carries the
    /// publisher rather than this object.
    private static func carryingNotificationState(
        _ current: RotorFSServiceReply,
        from notificationPublisher: RotorFSTrustNotificationPublisher
    ) -> RotorFSServiceReply {
        var status = current.status
        status.notificationAuthorization =
            notificationPublisher.notificationAuthorization
        return RotorFSServiceReply(
            success: current.success, message: current.message,
            status: status, pauseToken: current.pauseToken)
    }

    func performance(historySeconds: UInt64, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            let pending = RotorFSAgentDataReply(reply)
            Task { @MainActor in
                pending.send(RotorFSServiceCoding.encode(
                    RotorFSAgentPerformanceRecorder.shared.snapshot(seconds: historySeconds)))
            }
        }
    }

    func reload(reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            noteAppClientPoll()
            reply(RotorFSServiceCoding.encode(
                carryingNotificationState(supervisor.reload())))
        }
    }

    func reloadShare(
        id: UUID, pauseToken: String?,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.reloadShare(
                    id: id, pauseToken: pauseToken)))
        }
    }

    func reloadConnection(
        id: UUID, pauseToken: String?, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.reloadConnection(id: id, pauseToken: pauseToken)))
        }
    }

    func startShare(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.startShare(id: id)))
        }
    }

    func stopShare(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.stopShare(id: id)))
        }
    }

    func pauseShare(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.pauseShare(id: id)))
        }
    }

    func resumeShare(
        id: UUID, pauseToken: String,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.resumeShare(id: id, pauseToken: pauseToken)))
        }
    }

    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.markShareConfigurationAmbiguous(
                    id: id, pauseToken: pauseToken, detail: detail)))
        }
    }

    func startConnection(id: UUID, reply: @escaping (Data) -> Void) {
        client.startConnection(id: id, reply: reply)
    }

    func reconnectConnection(
        id: UUID, eventID: UUID, reply: @escaping (Data) -> Void
    ) {
        client.reconnectConnection(id: id, eventID: eventID, reply: reply)
    }

    /// Upgrade: answered once the volume answered its handover, which
    /// waits for what the volume admitted before it, so the reply goes out
    /// from the supervisor's completion rather than this queue.
    func upgradeConnection(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            let pendingReply = RotorFSAgentDataReply(reply)
            supervisor.upgradeConnection(id: id) { result in
                pendingReply.send(RotorFSServiceCoding.encode(result))
            }
        }
    }

    func stopConnection(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            let pendingReply = RotorFSAgentDataReply(reply)
            supervisor.stopConnection(id: id) { result in
                pendingReply.send(RotorFSServiceCoding.encode(result))
            }
        }
    }

    func dismissConnectionInterruption(
        connectionID: UUID, eventID: UUID,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.dismissConnectionInterruption(
                    connectionID: connectionID, eventID: eventID)))
        }
    }

    func pauseConnection(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.pauseConnection(id: id)))
        }
    }

    func resumeConnection(
        id: UUID, pauseToken: String,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.resumeConnection(
                    id: id, pauseToken: pauseToken)))
        }
    }

    func disconnectPeer(trustID: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.disconnectPeer(trustID: trustID)))
        }
    }

    func reconcilePeerTrust(
        trustID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.reconcilePeerTrust(trustID: trustID)))
        }
    }

    func revokePeerRuntime(
        trustID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.revokePeerRuntime(trustID: trustID)))
        }
    }

    func approvePendingTrust(
        trustID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.approvePendingTrust(trustID: trustID)))
        }
    }

    func declinePendingTrust(
        trustID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.declinePendingTrust(trustID: trustID)))
        }
    }

    func trustAwaitsApproval(
        trustID: UUID, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            // The moment the banner speaks for, taken before the proof
            // rather than after it: an ending that lands while the request
            // is being validated is one this publication cannot know
            // about, and a stamp taken later would read it as older than
            // the publication and leave the banner standing.
            let publicationBegan = DispatchTime.now().uptimeNanoseconds
            let subject: (
                peer: RotorFSTrustedPeer, localFingerprint: String?)
            do {
                subject = try supervisor
                    .validatedPendingTrustRequestForNotification(
                        trustID: trustID)
            } catch {
                RotorFSLog.xpc.error(
                    "XPC trust request notification refused for trust \(trustID.uuidString.lowercased(), privacy: .private): \(error.localizedDescription, privacy: .private)")
                reply(RotorFSServiceCoding.encode(RotorFSServiceReply(
                    success: false, message: error.localizedDescription,
                    status: supervisor.status().status)))
                return
            }
            let pendingReply = RotorFSAgentDataReply(reply)
            notificationPublisher.publish(
                peer: subject.peer,
                localFingerprint: subject.localFingerprint,
                publicationBegan: publicationBegan
            ) { [supervisor] result in
                pendingReply.send(RotorFSServiceCoding.encode(
                    RotorFSServiceReply(
                        success: result.success, message: result.message,
                        status: supervisor.status().status)))
            }
        }
    }

    /// The App asks for this on the user's own action — the Settings
    /// switch, or This Mac's offer — and macOS's alert answers when the
    /// user does, so the reply is sent from the completion rather than at
    /// once. The publisher records the answer before it completes, so this
    /// reply carries the authorization the user has just given and the
    /// App's offer withdraws itself on the reply rather than on the poll
    /// after it.
    func requestTrustNotificationAuthorization(
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            let pendingReply = RotorFSAgentDataReply(reply)
            notificationPublisher.requestAuthorization {
                [supervisor, notificationPublisher] result in
                pendingReply.send(RotorFSServiceCoding.encode(
                    Self.carryingNotificationState(
                        RotorFSServiceReply(
                            success: result.success,
                            message: result.message,
                            status: supervisor.status().status),
                        from: notificationPublisher)))
            }
        }
    }

    func readiness(reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.readiness()))
        }
    }

    func createIdentity(reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.createIdentity()))
        }
    }

    func chooseShareFolder(reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            // A client that is gone already gets no panel.
            guard !cancellation.isSet else {
                reply(RotorFSServiceCoding.encode(RotorFSServiceValueReply(
                    value: RotorFSShareFolderChoice(folder: nil))))
                return
            }
            let pendingReply = RotorFSAgentDataReply(reply)
            let slot = folderChoice
            let sessionBox = RotorFSFolderChoiceSlot()
            let session = folderChooser.choose { choice in
                // Released before the reply leaves, so a request the
                // reply prompts finds the slot free.
                sessionBox.take().map { slot.release($0) }
                pendingReply.send(RotorFSServiceCoding.encode(choice))
            }
            guard let session else { return }
            _ = sessionBox.hold(session)
            // A completed session not released yet is replaced; cancelling
            // it is a no-op. A client that went away between the check
            // above and the hold closes its panel here; `take` in
            // `clientDidDisconnect` covers the other order.
            slot.hold(session)?.cancel()
            if cancellation.isSet { slot.take()?.cancel() }
        }
    }

    func adoptSelectedShareFolder(bookmark: Data, reply: @escaping (Data) -> Void) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { _ in
            let result: RotorFSServiceValueReply<RotorFSChosenShareFolder>
            do {
                guard !cancellation.isSet else { throw CancellationError() }
                let folder = try RotorFSShareFolderGrant.adoptSelectedFolder(bookmark)
                guard !cancellation.isSet else { throw CancellationError() }
                result = RotorFSServiceValueReply(value: folder)
            } catch {
                result = RotorFSServiceValueReply(error:
                    RotorFSCommandErrorMapping.commandError(error, step: "share_creation"))
            }
            return RotorFSServiceCoding.encode(result)
        }
    }

    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool,
        reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.addShare(
                id: id, name: name, bookmark: bookmark, readOnly: readOnly)))
        }
    }

    func removeShare(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(supervisor.removeShare(id: id)))
        }
    }

    func removeConnection(id: UUID, reply: @escaping (Data) -> Void) {
        perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(
                supervisor.removeConnection(id: id)))
        }
    }

    /// The reset takes the configuration lock and reloads, so like an
    /// access change its reply is delivered off the XPC delivery queue.
    func resetConfiguration(reply: @escaping (Data) -> Void) {
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(
                supervisor.resetUnreadableConfiguration())
        }
    }

    func changeShareAccess(
        id: UUID, access: String, reply: @escaping (Data) -> Void
    ) {
        perform(reply: reply) {
            guard let wireAccess = RotorFSWireAccess(rawValue: access)
            else {
                reply(RotorFSServiceCoding.encode(
                    RotorFSServiceValueReply<RotorFSShareRecord>(
                        error: RotorFSCommandError(
                            code: "invalid_configuration", step: "share_access",
                            message: "The requested access '\(access)' is not read_only or read_write.",
                            recovery: "Choose Read only or Read & write."))))
                return
            }
            // The change pauses and reloads the share, so the reply is
            // delivered off the XPC delivery queue when it ends.
            let pendingReply = RotorFSAgentDataReply(reply)
            let supervisor = self.supervisor
            DispatchQueue.global(qos: .userInitiated).async {
                pendingReply.send(RotorFSServiceCoding.encode(
                    supervisor.changeShareAccess(id: id, access: wireAccess)))
            }
        }
    }

    func discoverPhysicalPeers(reply: @escaping (Data) -> Void) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(
                supervisor.discoverPhysicalPeers(cancellation: cancellation))
        }
    }

    func peerCatalog(discoveryID: UUID, reply: @escaping (Data) -> Void) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(supervisor.peerCatalog(
                discoveryID: discoveryID, cancellation: cancellation))
        }
    }

    func browsePeer(trustID: UUID, reply: @escaping (Data) -> Void) {
        client.browsePeer(trustID: trustID, reply: reply)
    }

    func trustPeer(
        discoveryID: UUID, expectation: Data,
        reply: @escaping (Data) -> Void
    ) {
        let cancellation = self.cancellation
        perform(reply: reply) {
            guard let linkExpectation = try? RotorFSServiceCoding.decoder()
                .decode(RotorFSTrustLinkExpectation.self, from: expectation)
            else {
                reply(RotorFSServiceCoding.encode(
                    RotorFSServiceValueReply<RotorFSTrustResult>(
                        error: RotorFSCommandError(
                            code: "invalid_configuration", step: "peer_trust",
                            message: "The pairing request does not name the link its sheet showed.",
                            recovery: "Cancel the sheet and pair again."))))
                return
            }
            // The transaction waits for the person at the other Mac, so
            // the reply is delivered off the XPC delivery queue when it
            // ends, like the other long verbs.
            let pendingReply = RotorFSAgentDataReply(reply)
            let supervisor = self.supervisor
            DispatchQueue.global(qos: .userInitiated).async {
                pendingReply.send(RotorFSServiceCoding.encode(
                    supervisor.trustPeer(
                        discoveryID: discoveryID,
                        expectation: linkExpectation,
                        cancellation: cancellation)))
            }
        }
    }

    func trustAndConnect(
        discoveryID: UUID, shareID: UUID, reply: @escaping (Data) -> Void
    ) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(supervisor.trustAndConnect(
                discoveryID: discoveryID, shareID: shareID,
                cancellation: cancellation))
        }
    }

    func connectShare(
        trustID: UUID, shareID: UUID, reply: @escaping (Data) -> Void
    ) {
        client.connectShare(trustID: trustID, shareID: shareID, reply: reply)
    }

    func revokePeerTrust(trustID: UUID, reply: @escaping (Data) -> Void) {
        let cancellation = self.cancellation
        performOffDeliveryQueue(reply: reply) { supervisor in
            RotorFSServiceCoding.encode(supervisor.revokePeerTrust(
                trustID: trustID, cancellation: cancellation))
        }
    }

    private func performOffDeliveryQueue(
        reply: @escaping (Data) -> Void,
        operation: @escaping @Sendable (RotorFSShareSupervisor) -> Data
    ) {
        client.performOffDeliveryQueue(reply: reply, operation: operation)
    }

    private func perform(
        reply: @escaping (Data) -> Void, operation: () -> Void
    ) {
        client.perform(reply: reply, operation: operation)
    }
}

private final class RotorFSAgentListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let supervisor: RotorFSShareSupervisor
    private let notificationPublisher: RotorFSTrustNotificationPublisher
    /// One folder panel for the whole Agent, whichever client asks.
    private let folderChooser = RotorFSShareFolderChooser()
    /// One record of the app's polls for the whole Agent, whichever
    /// connection the app polled on.
    private let appPoll: RotorFSAppPollRecord

    init(
        supervisor: RotorFSShareSupervisor,
        notificationPublisher: RotorFSTrustNotificationPublisher,
        appPoll: RotorFSAppPollRecord
    ) {
        self.supervisor = supervisor
        self.notificationPublisher = notificationPublisher
        self.appPoll = appPoll
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        _ = listener
        guard RotorFSAgentClientConnection.runsAsAgentUser(connection) else {
            return false
        }
        let service = RotorFSAgentService(
            client: RotorFSAgentClientConnection(
                supervisor: supervisor, connection: connection),
            notificationPublisher: notificationPublisher,
            folderChooser: folderChooser,
            appPoll: appPoll)
        // A peer verb still running for a client that went away stops,
        // and its folder panel closes.
        RotorFSAgentClientConnection.export(
            service, through: RotorFSAgentXPCProtocol.self,
            on: connection) { service.clientDidDisconnect() }
        return true
    }
}

/// The `rotorfs` command's side of the Agent, behind a listener of its
/// own: the six verbs `RotorFSAgentCommandXPCProtocol` declares, performed
/// by the same code as the app's, on the same supervisor, and nothing
/// else. It holds the client's connection alone. Its status is the
/// supervisor's own: a command is not the app, so a status it reads never
/// tells the Agent that RotorFS is running here, and a pairing request
/// that arrives while a command polls is announced as it would be with
/// no command running.
private final class RotorFSAgentCommandService:
    NSObject, RotorFSAgentCommandXPCProtocol
{
    private let client: RotorFSAgentClientConnection

    init(client: RotorFSAgentClientConnection) {
        self.client = client
    }

    func handshake(
        clientProtocolVersion: Int, reply: @escaping (Data) -> Void
    ) {
        client.handshake(
            clientProtocolVersion: clientProtocolVersion, reply: reply)
    }

    func status(reply: @escaping (Data) -> Void) {
        client.perform(reply: reply) {
            reply(RotorFSServiceCoding.encode(client.supervisor.status()))
        }
    }

    func startConnection(id: UUID, reply: @escaping (Data) -> Void) {
        client.startConnection(id: id, reply: reply)
    }

    func reconnectConnection(
        id: UUID, eventID: UUID, reply: @escaping (Data) -> Void
    ) {
        client.reconnectConnection(id: id, eventID: eventID, reply: reply)
    }

    func connectShare(
        trustID: UUID, shareID: UUID, reply: @escaping (Data) -> Void
    ) {
        client.connectShare(trustID: trustID, shareID: shareID, reply: reply)
    }

    func browsePeer(trustID: UUID, reply: @escaping (Data) -> Void) {
        client.browsePeer(trustID: trustID, reply: reply)
    }
}

/// Admits the `rotorfs` command, which the listener's code-signing
/// requirement names alone, when it runs as the Agent's own user, and
/// exports to it the command's interface and nothing else.
private final class RotorFSAgentCommandListenerDelegate:
    NSObject, NSXPCListenerDelegate
{
    private let supervisor: RotorFSShareSupervisor

    init(supervisor: RotorFSShareSupervisor) {
        self.supervisor = supervisor
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        _ = listener
        guard RotorFSAgentClientConnection.runsAsAgentUser(connection) else {
            return false
        }
        let client = RotorFSAgentClientConnection(
            supervisor: supervisor, connection: connection)
        // A command that is interrupted, or loses its terminal, drops its
        // connection, and a peer verb still running for it stops.
        RotorFSAgentClientConnection.export(
            RotorFSAgentCommandService(client: client),
            through: RotorFSAgentCommandXPCProtocol.self,
            on: connection) { client.clientDidDisconnect() }
        return true
    }
}

/// The Agent samples independently of UI lifetime. No disk log and no work
/// on the transfer path: counter reads stay on the supervisor queue.
@MainActor
private final class RotorFSAgentPerformanceRecorder {
    static let shared = RotorFSAgentPerformanceRecorder()
    private let model = RotorFSPerformanceModel(retentionSeconds: 3600)
    private var latest = RotorFSServicePerformanceSnapshot(
        sampledAtNanoseconds: 0, state: .unavailable, counters: [],
        transports: [], detail: "Performance history is starting.")
    private var task: Task<Void, Never>?

    func start(supervisor: RotorFSShareSupervisor) {
        task = Task {
            while !Task.isCancelled {
                let sample = await Task.detached(priority: .utility) {
                    supervisor.performance()
                }.value
                model.consume(sample)
                latest = sample
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func snapshot(seconds: UInt64) -> RotorFSServicePerformanceSnapshot {
        var clock = timespec()
        if clock_gettime(CLOCK_MONOTONIC_RAW, &clock) == 0 {
            let now = UInt64(clock.tv_sec) * 1_000_000_000 + UInt64(clock.tv_nsec)
            if latest.sampledAtNanoseconds > 0,
               now > latest.sampledAtNanoseconds,
               now - latest.sampledAtNanoseconds > 3_000_000_000 {
                model.markPollingFailure("The Agent is waiting for a fresh counter sample.",
                    sampledAtNanoseconds: now)
            }
        }
        let state: RotorFSServicePerformanceState
        let detail: String?
        switch model.state {
        case .active, .idle: state = .available; detail = nil
        case .disconnected: state = .disconnected; detail = nil
        case .unavailable(let message), .stale(let message):
            state = .unavailable; detail = message
        case .loading: state = .unavailable; detail = latest.detail
        }
        var snapshot = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: latest.sampledAtNanoseconds, state: state,
            counters: [], transports: latest.transports, detail: detail)
        snapshot.live = RotorFSPerformanceLive(
            total: RotorFSPerformanceRate(readBytesPerSecond: model.readBytesPerSecond,
                writeBytesPerSecond: model.writeBytesPerSecond),
            byTrust: model.ratesByTrust, unattributed: model.unattributedRate)
        snapshot.minute = model.projection(seconds: 60)
        snapshot.monitoring = seconds == 60 ? snapshot.minute : model.projection(seconds: seconds)
        return snapshot
    }
}

@main
private enum RotorFSAgentMain {
    static func main() throws {
        guard let applicationGroup = Bundle.main.object(
            forInfoDictionaryKey: rotorFSApplicationGroupInfoKey) as? String,
              !applicationGroup.isEmpty,
              FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier:
                    applicationGroup) != nil else {
            throw RotorFSAgentStartupError.invalidIPCApplicationGroup
        }
        // A link's slab is shared memory, which the extension of each
        // folder mounted through the link maps: the core creates it under
        // the shared-memory App Group, as this build names its regions. A
        // build that names no group is not sandboxed, and names none here.
        if let group = RotorFSSharedMemoryGroup.identifier(),
           group.withCString({ RotorFSSetSharedMemoryGroup($0) }) != 0 {
            throw RotorFSAgentStartupError.invalidSharedMemoryApplicationGroup
        }
        // The ports the user turned off for folders are in force before
        // the first share is served or folder opened.
        RotorFSFolderPorts.shared.install(
            core: RotorFSRDMADevices.setFolderPortsOff,
            retire: RotorFSRDMADevices.retireFolderPorts,
            linksUp: { Int(RotorFSFolderPortLinksUp()) })
        // A catalog request under a pairing says this Mac's ports.
        RotorFSPeerPortLayouts.shared.install(local: RotorFSLocalPortLayout.live)
        // The App's update marker belongs to an Agent waiting to retire,
        // and this one cannot be waiting yet: whatever marker is there was
        // left by an earlier Agent — one that exited, or was killed before
        // a restart and whose pid another process may now have.
        let updateMarkerURL = RotorFSServiceUpdateMarker.defaultURL()
        if let updateMarkerURL {
            RotorFSServiceUpdateMarker.remove(at: updateMarkerURL)
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        // The Agent enumerates RDMA devices in-process: a child it spawned
        // would hold no RDMA entitlement once the Agent is sandboxed.
        TLRDMADeviceEnumeration.install(RotorFSRDMADevices.activeThunderbolt)
        TLRDMADeviceEnumeration.installDiagnosticHandler(RotorFSRDMADevices.diagnostic)
        let teamIdentifier = try RotorFSCodeSigning.currentTeamIdentifier()
        let notificationPublisher = RotorFSTrustNotificationPublisher()
        // Every interruption is logged here: the session's own report and
        // the Agent's mount-table reading through the first closure, the
        // volumes a restart found still mounted through the second.
        let supervisor = RotorFSShareSupervisor(
            connectionInterruptionPublisher: {
                [notificationPublisher] interruption, access, trust, subject in
                RotorFSLog.interruption.error(
                    "connection \(interruption.connectionID.uuidString.lowercased(), privacy: .public) interrupted cause=\(interruption.cause.rawValue, privacy: .public) reason=\(interruption.diagnosticReason.rawValue, privacy: .public) mount=\(interruption.mountOutcome.rawValue, privacy: .public) previousTransport=\(interruption.previousTransport ?? "none", privacy: .public) event=\(interruption.eventID.uuidString.lowercased(), privacy: .public) detail=\(interruption.detail, privacy: .private)")
                notificationPublisher.publish(
                    interruption: interruption, access: access,
                    trust: trust, subject: subject) { _ in }
            },
            connectionRestartPublisher: { [notificationPublisher] adoptions in
                for adoption in adoptions {
                    let interruption = adoption.interruption
                    RotorFSLog.interruption.error(
                        "connection \(interruption.connectionID.uuidString.lowercased(), privacy: .public) interrupted cause=\(interruption.cause.rawValue, privacy: .public) reason=\(interruption.diagnosticReason.rawValue, privacy: .public) mount=\(interruption.mountOutcome.rawValue, privacy: .public) previousTransport=\(interruption.previousTransport ?? "none", privacy: .public) event=\(interruption.eventID.uuidString.lowercased(), privacy: .public) detail=\(interruption.detail, privacy: .private)")
                }
                notificationPublisher.publish(restartAdoptions: adoptions) { _ in }
            })
        // The app's polls are stamped here, and the arriving trust request
        // below is the one thing that reads them.
        let appPoll = RotorFSAppPollRecord()
        // Every path to the banner comes through here, the request's own
        // decision and the re-evaluation a deferred banner schedules
        // alike, so each one validates the request again against the peer
        // file: one answered, withdrawn, or expired between the arrival
        // and the deferred check is refused there and posts nothing.
        let publishTrustRequestNotification: @Sendable (UUID) -> Void = {
            [supervisor, notificationPublisher] trustID in
            // Stamped before the proof, as the XPC verb above stamps it:
            // the publisher takes its banner back for an ending at or
            // after this moment, and an ending that lands while the
            // request is being validated must be one of those.
            let publicationBegan = DispatchTime.now().uptimeNanoseconds
            do {
                let subject = try supervisor
                    .validatedPendingTrustRequestForNotification(
                        trustID: trustID)
                notificationPublisher.publish(
                    peer: subject.peer,
                    localFingerprint: subject.localFingerprint,
                    publicationBegan: publicationBegan
                ) { result in
                    guard !result.success else { return }
                    RotorFSLog.agent.error(
                        "RotorFS could not publish the trust request notification: \(result.message ?? "unknown error", privacy: .private)")
                }
            } catch {
                // The error names the trust identifier.
                RotorFSLog.agent.error(
                    "RotorFS could not publish the trust request notification: \(error.localizedDescription, privacy: .private)")
            }
        }
        // The hosted peer-control server asks for the request banner
        // directly, through this handler.
        supervisor.trustRequestNotificationHandler = {
            [appPoll, publishTrustRequestNotification] trustID in
            // The moment the whole decision below is read against, taken
            // on the thread that proved the request rather than on the
            // queue the decision runs on. A poll is stamped, in
            // `noteAppClientPoll`, before the status it is answered with
            // is read, so a poll stamped at or after this moment belongs
            // to a reply that carried the request — the one thing that
            // lets the look below leave it to the app. Read inside the
            // block instead, this moment would land after however long
            // the block waited for a thread, and every poll answered in
            // that time would read as one that could not have carried the
            // request. It is still microseconds later than the durable
            // write those replies read, since the server calls this
            // handler once the receipt is saved; a poll stamped inside
            // that gap reads as one that came too early to carry the
            // request, which costs nothing here: the app is running
            // either way, and its next poll settles what it knows.
            let trustRequestedAt = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.global(qos: .utility).async {
                // RotorFS is the channel for a trust request whenever it
                // is running, and the banner is the channel when it is
                // not: an app that is polling opens the window onto the
                // decision sheet and badges the menu bar until somebody
                // answers, so the banner would be the same question asked
                // twice, with a sound. The gate is the app's presence
                // alone: the app raises the question only where it can
                // also derive the pairing code the sheet and the badge
                // are built from, so a status reply that reaches it
                // without this Mac's identity leaves the request on the
                // Mac's card with nothing announced until a reply carries
                // one, after which the badge and the request line carry
                // it rather than a banner.
                //
                // Nothing is withheld for good at the arrival, and a poll
                // that carried the request is not by itself the app
                // knowing it: the stamp goes down before the reply is
                // delivered, so an app that exits or drops its connection
                // in between loses that reply and would be left with
                // neither a sheet nor a banner. So this look decides only
                // whether anything is there to ask the person, and the
                // look one window later decides what it did with it.
                switch RotorFSAppPollRecord.trustNotificationChannel(
                    lastPoll: appPoll.lastPoll,
                    trustRequestedAt: trustRequestedAt,
                    isProcessRunning: {
                        !RotorFSAppPollRecord.appProcessHasQuit(
                            processIdentifier: $0)
                    }) {
                case .publishes:
                    publishTrustRequestNotification(trustID)
                case .deferred:
                    // A running app that polled inside the window, so the
                    // banner is held rather than posted or dropped. A
                    // reader who quits RotorFS seconds after that poll
                    // leaves a request nothing would raise: the window that
                    // would have opened onto the sheet is gone, and the
                    // badge waits for a launch that may come after the
                    // request has expired. The look below is where that
                    // is answered.
                    RotorFSLog.agent.notice(
                        "Held the trust request notification for trust \(trustID.uuidString.lowercased(), privacy: .private): RotorFS is running and is expected to ask the question itself")
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + .nanoseconds(Int(
                            RotorFSAppPollRecord.appPollWindowNanoseconds))
                    ) {
                        // One window on, an app that is still there has
                        // polled three times, and a poll stamped at or
                        // after the arrival from a process that is still
                        // running is the app holding the request: its
                        // reply carried it, or the next one does, and the
                        // sheet and the badge have it. Everything else —
                        // an app that stopped polling, and an app that
                        // was stamped and died before its reply left —
                        // leaves the banner as the only channel. The
                        // publication itself asks the peer file again, so
                        // a request answered or withdrawn inside the
                        // window posts nothing.
                        guard RotorFSAppPollRecord
                            .publishesDeferredTrustNotification(
                                lastPoll: appPoll.lastPoll,
                                trustRequestedAt: trustRequestedAt,
                                isProcessRunning: {
                                    !RotorFSAppPollRecord.appProcessHasQuit(
                                        processIdentifier: $0)
                                })
                        else {
                            RotorFSLog.agent.debug(
                                "Left the trust request notification for trust \(trustID.uuidString.lowercased(), privacy: .private) to the app: it was answered with the request and is still running")
                            return
                        }
                        RotorFSLog.agent.notice(
                            "Publishing the held trust request notification for trust \(trustID.uuidString.lowercased(), privacy: .private): no running RotorFS was answered with the request")
                        publishTrustRequestNotification(trustID)
                    }
                }
            }
        }
        // The other end of that banner. A request that has stopped
        // awaiting an answer — trusted, refused, withdrawn from under the
        // reader, or expired — leaves nothing behind to answer, so the
        // banner announcing it leaves Notification Center with it rather
        // than standing there saying a Mac wants trust. The server reports
        // each ending once, and only for a request it announced. A banner
        // still being published when the ending lands is not reached by
        // this removal — the center has not accepted it yet — so the
        // publisher writes the ending down here and that publication takes
        // its own banner back once the center has it.
        supervisor.trustRequestEndedHandler = {
            [notificationPublisher] trustID in
            notificationPublisher.removeTrustRequestNotification(
                trustID: trustID)
        }
        // An update replaces RotorFS.app under this process: launchd keeps
        // it running its old image, which the new app cannot use — it
        // refuses it by code signature when the bundle was overwritten or
        // deleted, and as another build when the bundle was moved aside.
        // The monitor notices, waits until nothing is in use, and retires
        // the Agent through the SIGTERM path below; launchd relaunches the
        // installed build. While it waits, the App reads the marker to say
        // RotorFS is finishing an update. An app that is gone and stays
        // gone for the monitor's grace was uninstalled: the Agent takes the
        // same path without asking what is in use, so it stops sharing and
        // exits.
        let retirement: RotorFSAgentRetirementMonitor?
        do {
            let running = try RotorFSRunningAgent.current()
            retirement = RotorFSAgentRetirementMonitor(
                running: running, probe: .live(running),
                closeIfIdle: { [supervisor] ignoringOther in
                    supervisor.closeForRetirementIfIdle(
                        ignoringOther: ignoringOther)
                },
                publish: RotorFSAgentRetirementMonitor.marker(
                    at: updateMarkerURL),
                retire: { _ = Darwin.kill(getpid(), SIGTERM) })
        } catch {
            RotorFSLog.agent.error(
                "RotorFS cannot read the code this background service runs, so it does not retire after an update: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
            retirement = nil
        }
        supervisor.retirementInputsChanged = { [retirement] in
            retirement?.inputsChanged()
        }
        let delegate = RotorFSAgentListenerDelegate(
            supervisor: supervisor,
            notificationPublisher: notificationPublisher,
            appPoll: appPoll)
        let listener = NSXPCListener(
            machServiceName: rotorFSAgentMachServiceName(
                teamIdentifier: teamIdentifier))
        listener.delegate = delegate
        listener.setConnectionCodeSigningRequirement(
            RotorFSCodeSigning.controlClientRequirement(
                teamIdentifier: teamIdentifier))
        listener.resume()
        // The `rotorfs` command reaches the Agent on a service of its own,
        // which admits that command alone and exports only its verbs, so
        // the command can neither pair, share, nor open the folder chooser,
        // and its polls are never taken for the app's.
        let commandDelegate = RotorFSAgentCommandListenerDelegate(
            supervisor: supervisor)
        let commandListener = NSXPCListener(
            machServiceName: rotorFSAgentCommandMachServiceName(
                teamIdentifier: teamIdentifier))
        commandListener.delegate = commandDelegate
        commandListener.setConnectionCodeSigningRequirement(
            RotorFSCodeSigning.commandClientRequirement(
                teamIdentifier: teamIdentifier))
        commandListener.resume()

        // Shutdown lets go of every session directory this Agent's
        // connections kept; an Agent that was killed let go of none, and
        // the names went with the process. So the first thing a new Agent
        // does is sweep the broker root of the directories no mounted
        // volume still names — before the supervisor activates, so no
        // session of this Agent is part-way through a mount.
        let sweptSessionDirectories =
            TLCredentialBroker.sweepOrphanedSessionDirectories()
        if !sweptSessionDirectories.isEmpty {
            RotorFSLog.agent.notice(
                "RotorFS removed \(sweptSessionDirectories.count, privacy: .public) orphaned credential broker session directories no mounted volume names")
        }

        Task { @MainActor in
            RotorFSAgentPerformanceRecorder.shared.start(supervisor: supervisor)
        }
        // launchd can start this job from a copy that is not installed — at
        // login it has started one from the Trash — and that copy shares
        // nothing: the monitor stops it once its grace has passed. Its note
        // tells the installed app that the job names that copy and has to
        // be submitted again; an Agent that runs as the installed copy
        // removes the note.
        let strayMarkerURL = RotorFSServiceStrayAgentMarker.defaultURL()
        if retirement?.sharesAtStartup() ?? true {
            if let strayMarkerURL {
                RotorFSServiceStrayAgentMarker.remove(at: strayMarkerURL)
            }
            let activation = supervisor.activate()
            if activation.success {
                RotorFSLog.agent.notice("RotorFS per-user service agent is active")
            } else {
                RotorFSLog.agent.error(
                    "RotorFS service inventory is unavailable: \(activation.message ?? "unknown error", privacy: .private)")
            }
        } else {
            RotorFSLog.agent.notice(
                "This background service started from a RotorFS.app that is not installed, such as a copy in the Trash; it shares nothing")
            if let strayMarkerURL {
                do {
                    try RotorFSServiceStrayAgentMarker.write(
                        RotorFSServiceStrayAgentMarker(), to: strayMarkerURL)
                } catch {
                    RotorFSLog.agent.error(
                        "RotorFS could not leave the note that its background service started from a copy that is not installed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
                }
            }
        }

        Darwin.signal(SIGTERM, SIG_IGN)
        Darwin.signal(SIGINT, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(
            signal: SIGTERM, queue: .main)
        let interrupt = DispatchSource.makeSignalSource(
            signal: SIGINT, queue: .main)
        let stop = { (signal: String) in
            RotorFSLog.agent.notice(
                "RotorFS per-user service agent received \(signal, privacy: .public); shutting down")
            listener.invalidate()
            commandListener.invalidate()
            supervisor.shutdown()
            if let updateMarkerURL {
                RotorFSServiceUpdateMarker.removeIfOwned(
                    at: updateMarkerURL, by: getpid())
            }
            exit(0)
        }
        termination.setEventHandler { stop("SIGTERM") }
        interrupt.setEventHandler { stop("SIGINT") }
        termination.resume()
        interrupt.resume()
        // Finder's eject is the end a waiting Agent most often waits for,
        // and only the mount table hears of it.
        let workspace = NSWorkspace.shared.notificationCenter
        let mountObservers = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
        ].map { name in
            workspace.addObserver(
                forName: name, object: nil, queue: nil
            ) { [retirement] _ in
                retirement?.inputsChanged()
            }
        }
        retirement?.start()
        withExtendedLifetime(mountObservers) {
            withExtendedLifetime(commandDelegate) {
                withExtendedLifetime(delegate) {
                    application.run()
                }
            }
        }
    }
}
