import CryptoKit
import Darwin
import Foundation

/// Claims a one-time action, so two concurrent signal handlers cannot both
/// end the session.
private final class RotorFSSessionOneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// The signals a session answers: SIGTERM and SIGINT stop it, SIGUSR1 is
/// an eject and SIGUSR2 a handover. They are blocked from the start of
/// main in every thread, and one thread takes them with sigwait, so a
/// signal that arrives before the session installs its answer stays
/// pending and is answered once it does, instead of ending the process by
/// its default action.
private final class RotorFSSessionSignals: @unchecked Sendable {
    private enum Answer {
        /// Runs on the signal's own serial queue: an answer that waits at
        /// a gate holds the next answer to the same signal, as a signal
        /// source's handler does, but not the answers to other signals.
        case run(@Sendable () -> Void)
        /// Ends the process by the signal's own default action.
        case end
    }

    private static let answered = [SIGTERM, SIGINT, SIGUSR1, SIGUSR2]
    private let lock = NSLock()
    private var answers: [Int32: Answer] = [:]
    private var arrived: Set<Int32> = []
    private let queues: [Int32: DispatchQueue]

    /// Blocks the signals in the calling thread, whose mask the threads it
    /// starts inherit; dispatch's worker threads start with them blocked
    /// too. It runs first in main, before any other thread exists.
    init() {
        var signals = Self.signalSet(Self.answered)
        pthread_sigmask(SIG_BLOCK, &signals, nil)
        queues = Dictionary(uniqueKeysWithValues: Self.answered.map {
            ($0, DispatchQueue(label: "rotorfs.mock.signal.\($0)"))
        })
        Thread { [self] in receive() }.start()
    }

    /// Answers `signal` with `handler` from now on, and at once if it
    /// arrived before.
    func answer(
        _ signal: Int32, with handler: @escaping @Sendable () -> Void
    ) {
        install(.run(handler), for: signal)
    }

    /// Ends the process on each of `signals` as the signal's default action
    /// does.
    func end(on signals: [Int32]) {
        for signal in signals { install(.end, for: signal) }
    }

    private static func signalSet(_ members: [Int32]) -> sigset_t {
        var signals = sigset_t()
        sigemptyset(&signals)
        for signal in members { sigaddset(&signals, signal) }
        return signals
    }

    private func install(_ answer: Answer, for signal: Int32) {
        let pending = lock.withLock { () -> Bool in
            answers[signal] = answer
            return arrived.remove(signal) != nil
        }
        if pending { perform(answer, for: signal) }
    }

    private func receive() {
        var signals = Self.signalSet(Self.answered)
        while true {
            var signal: Int32 = 0
            guard sigwait(&signals, &signal) == 0 else { continue }
            let answer = lock.withLock { () -> Answer? in
                if let answer = answers[signal] { return answer }
                arrived.insert(signal)
                return nil
            }
            if let answer { perform(answer, for: signal) }
        }
    }

    private func perform(_ answer: Answer, for signal: Int32) {
        switch answer {
        case .run(let handler):
            queues[signal]?.async(execute: handler)
        case .end:
            // Delivered to this thread alone, with nothing to answer it.
            Darwin.signal(signal, SIG_DFL)
            var only = Self.signalSet([signal])
            pthread_sigmask(SIG_UNBLOCK, &only, nil)
            raise(signal)
        }
    }
}

@main
private enum RotorFSHostedSessionMock {
    private static let signals = RotorFSSessionSignals()

    private struct RuntimeIdentity: Decodable {
        let id: UUID
    }

    private struct RuntimeSessionFixture: Equatable, Decodable {
        let shareID: UUID
        let trustID: UUID
        let clientFingerprint: String
        let access: String
        let runtimeTransport: String
    }

    private struct TrustedPeerRouteHintFixture: Decodable {
        let rdmaDevice: String?
    }

    private struct TrustedPeerFixture: Decodable {
        let id: UUID
        let fingerprint: String
        let state: String
        let routeHints: [TrustedPeerRouteHintFixture]
    }

    private struct AuthorizedPeer: Hashable {
        let trustID: UUID
        let fingerprint: String
    }

    static func main() throws {
        // The signals are blocked before anything else runs.
        _ = signals
        var arguments = Array(CommandLine.arguments.dropFirst())
        let resources = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let environment = ProcessInfo.processInfo.environment
        // A session replays the fixture files of the bundle the mock was
        // copied into when it is told to, and otherwise reads the
        // `ROTORFS_TEST_SERVICE_*` environment.
        let fromResources = arguments.last == "--resources"
        if fromResources { arguments.removeLast() }

        if arguments.count == 4, arguments[0] == "--hosted-share",
           let shareID = UUID(uuidString: arguments[1]),
           arguments[2] == "--telemetry-path" {
            if fromResources {
                try runHostedResourceShareSession(
                    telemetryPath: arguments[3], resources: resources)
            } else {
                try runHostedShareSession(
                    shareID: shareID, environment: environment)
            }
            return
        }
        if arguments.count == 2 || arguments.count == 4,
           arguments[0] == "--hosted-connection",
           let connectionID = UUID(uuidString: arguments[1]) {
            // A resume names the broker session directory the connection
            // kept; a connect names none. The shape is the whole
            // difference between the two sessions here, as it is in the
            // Agent's own launcher.
            // The Agent resumes on exactly the directory the mount announced.
            var resumingSessionDirectory: String?
            if arguments.count == 4 {
                guard arguments[2] == "--resume-session",
                      arguments[3] == Self.mockSessionDirectory else { exit(64) }
                resumingSessionDirectory = arguments[3]
            }
            if fromResources {
                try runHostedShortestSession(resources: resources)
            } else {
                try runHostedConnectionSession(
                    connectionID: connectionID,
                    resumingSessionDirectory: resumingSessionDirectory,
                    environment: environment)
            }
            return
        }
        // Inventory is the Agent's own now; this executable is only the
        // hosted data-plane child.
        exit(64)
    }

    private static func requiredEnvironment(
        _ name: String, _ environment: [String: String]
    ) -> String {
        guard let value = environment[name], !value.isEmpty else {
            FileHandle.standardError.write(Data(
                "Missing required test environment variable \(name).\n".utf8))
            exit(64)
        }
        return value
    }

    // MARK: - Environment-driven data-plane sessions

    /// A share the Agent hosts: the session over stdin (control) and
    /// stdout (events).
    private static func runHostedShareSession(
        shareID: UUID, environment: [String: String]
    ) throws {
        answerShareStop(shareID: shareID, environment: environment)
        signals.end(on: [SIGINT, SIGUSR1, SIGUSR2])
        try runShareSessionEvents(
            shareID: shareID, input: STDIN_FILENO, output: STDOUT_FILENO,
            environment: environment)
    }

    /// The hosted share session: readiness, session events, and control
    /// handling over one input and one output descriptor.
    private static func runShareSessionEvents(
        shareID: UUID, input: Int32, output: Int32,
        environment: [String: String]
    ) throws {
        let lowercasedShareID = shareID.uuidString.lowercased()
        let shares = try JSONDecoder().decode(
            [RuntimeIdentity].self,
            from: Data(contentsOf: URL(fileURLWithPath: requiredEnvironment(
                "ROTORFS_TEST_SERVICE_SHARES", environment))))
        guard shares.contains(where: { $0.id == shareID }) else { exit(42) }

        let telemetrySessionID = uuidVersion5(
            namespace: oidNamespace, name: lowercasedShareID)
        var sessions = try JSONDecoder().decode(
            [RuntimeSessionFixture].self,
            from: Data(
                (environment["ROTORFS_TEST_SERVICE_RUNTIME_SESSIONS"] ??
                    "[]").utf8)
        ).filter { $0.shareID == shareID }
        let peers = try JSONDecoder().decode(
            [TrustedPeerFixture].self,
            from: Data(contentsOf: URL(fileURLWithPath: requiredEnvironment(
                "ROTORFS_TEST_SERVICE_PEERS", environment))))
        var authorizedPeers: [AuthorizedPeer: String] = [:]
        for peer in peers where peer.state == "active" {
            authorizedPeers[AuthorizedPeer(
                trustID: peer.id,
                fingerprint: peer.fingerprint.lowercased())] =
                peer.routeHints.first.map { $0.rdmaDevice ?? "" } ?? ""
        }

        try emitDocument(
            ["event": "share_ready", "shareID": lowercasedShareID],
            to: output)
        for session in sessions {
            try emitDocument(sessionEvent(
                event: "session_connected", shareID: lowercasedShareID,
                trustID: session.trustID.uuidString,
                clientFingerprint: session.clientFingerprint,
                access: session.access,
                runtimeTransport: session.runtimeTransport,
                telemetrySessionID: telemetrySessionID), to: output)
        }
        if environment["ROTORFS_TEST_SERVICE_MALFORMED_SESSION_EVENT"] ==
            "true" {
            try emitDocument([
                "event": "session_connected",
                "shareID": lowercasedShareID,
                "trustID": "00000000-0000-0000-0000-000000000000",
                "clientFingerprint": "invalid",
                "access": "owner",
                "runtimeTransport": "plaintext",
            ], to: output)
            if !sessions.isEmpty {
                let followup = sessions.removeLast()
                try emitDocument(sessionEvent(
                    event: "session_disconnected",
                    shareID: lowercasedShareID,
                    trustID: followup.trustID.uuidString,
                    clientFingerprint: followup.clientFingerprint,
                    access: followup.access,
                    runtimeTransport: followup.runtimeTransport,
                    telemetrySessionID: telemetrySessionID),
                    to: output)
            }
        }

        while true {
            guard let request = try readControlRequest(from: input)
            else { exit(0) }
            let magic = bigEndianUInt32(request, at: 0)
            let version = bigEndianUInt32(request, at: 4)
            let command = bigEndianUInt32(request, at: 8)
            let requestID = uuid(request, at: 12)
            let requestedShareID = uuid(request, at: 28)
            let trustID = uuid(request, at: 44)
            let fingerprint = String(
                decoding: request[60..<124], as: UTF8.self).lowercased()
            let rdmaDevice = String(
                decoding: request[124..<188].prefix { $0 != 0 },
                as: UTF8.self)
            var mode = ""
            if let modePath = environment[
                "ROTORFS_TEST_SERVICE_CONTROL_MODE"], !modePath.isEmpty,
               let text = try? String(
                contentsOfFile: modePath, encoding: .utf8) {
                mode = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // The request is logged once its mode is read, so a test that
            // sees the line may change the mode for the next request only.
            if let logPath = environment[
                "ROTORFS_TEST_SERVICE_CONTROL_LOG"], !logPath.isEmpty {
                try appendJSONLine([
                    "bytes": request.count,
                    "magic": Int(magic),
                    "version": Int(version),
                    "command": Int(command),
                    "requestID": requestID.uuidString.lowercased(),
                    "shareID": requestedShareID.uuidString.lowercased(),
                    "trustID": trustID.uuidString.lowercased(),
                    "clientFingerprint": fingerprint,
                    "rdmaDevice": rdmaDevice,
                ], toFile: logPath)
            }
            if let separator = mode.firstIndex(of: ":") {
                let scopedMode = String(mode[..<separator])
                let scopedShareID = String(
                    mode[mode.index(after: separator)...])
                mode = scopedShareID.lowercased() == lowercasedShareID
                    ? scopedMode : ""
            }
            if mode == "timeout" { continue }
            let matchingIndex = sessions.firstIndex { session in
                session.shareID == requestedShareID &&
                    session.trustID == trustID &&
                    session.clientFingerprint.lowercased() == fingerprint
            }
            let matching = matchingIndex.map { sessions[$0] }
            let authorizedKey = AuthorizedPeer(
                trustID: trustID, fingerprint: fingerprint)
            let validWire = magic == 0x5253_4643 && version == 2 &&
                (1...3).contains(command)
            let authorized = authorizedPeers[authorizedKey] != nil
            var success = validWire && requestedShareID == shareID
            var code: String?
            if success, command == 1, matching == nil {
                success = false
                code = "not_connected"
            } else if success, command == 3, !authorized {
                success = false
                code = "not_authorized"
            }
            let access = matching?.access ?? "read_only"
            let transport = matching?.runtimeTransport
            if success, command == 2 {
                authorizedPeers[authorizedKey] = rdmaDevice
            } else if success, command == 3 {
                authorizedPeers.removeValue(forKey: authorizedKey)
            }
            if success, command == 1 || command == 3,
               let matchingIndex {
                sessions.remove(at: matchingIndex)
                try emitDocument(sessionEvent(
                    event: "session_disconnected",
                    shareID: lowercasedShareID,
                    trustID: trustID.uuidString.lowercased(),
                    clientFingerprint: fingerprint,
                    access: access,
                    runtimeTransport: transport,
                    telemetrySessionID: telemetrySessionID),
                    to: output)
            }
            var result: [String: Any] = [
                "event": "control_result",
                "shareID": requestedShareID.uuidString.lowercased(),
                "trustID": trustID.uuidString.lowercased(),
                "clientFingerprint": fingerprint,
                "access": access,
                "runtimeTransport": transport ?? NSNull(),
                "requestID": requestID.uuidString.lowercased(),
                "command": Int(command),
                "success": success,
            ]
            if !success {
                result["code"] = code ?? "invalid_request"
                result["message"] =
                    "No matching authenticated session is active."
            }
            try emitDocument(result, to: output)
        }
    }

    /// A connection the Agent hosts: the session over one socket on stdin
    /// and stdout.
    private static func runHostedConnectionSession(
        connectionID: UUID, resumingSessionDirectory: String?,
        environment: [String: String]
    ) throws {
        // A stop before the session answers it ends the process, as a
        // session that never started does; an eject or a handover waits
        // for its answer.
        signals.end(on: [SIGTERM, SIGINT])
        try awaitReleaseIfRequested(command: "connection before admission")
        try runConnectionSessionEvents(
            connectionID: connectionID,
            resumingSessionDirectory: resumingSessionDirectory,
            descriptor: STDIN_FILENO, environment: environment)
    }

    /// The hosted connection session: readiness, its telemetry
    /// acknowledgement, and the terminal event, over one descriptor.
    private static func runConnectionSessionEvents(
        connectionID: UUID, resumingSessionDirectory: String?,
        descriptor: Int32,
        environment: [String: String]
    ) throws {
        if resumingSessionDirectory != nil,
           environment["ROTORFS_TEST_SERVICE_CONNECTION_RESUME_FAIL"] ==
            "true" {
            FileHandle.standardError.write(Data(
                "The mounted folder did not ask RotorFS to reconnect it.\n".utf8))
            exit(44)
        }
        // A resume has a second way to fail, past the credential: the
        // module takes it, rebinds on it, and answers that the rebind was
        // refused. The session says the folder is back on that answer and
        // on nothing else, so the mock fails here with the module's own
        // sentence rather than reaching ready.
        if resumingSessionDirectory != nil,
           let refusal = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL"],
           !refusal.isEmpty {
            FileHandle.standardError.write(Data((refusal + "\n").utf8))
            // A refusal no later resume can change ends with the status
            // that tells the Agent so; any other ends as a failure.
            exit(environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_RESUME_REFUSAL_FINAL"] ==
                    "true" ? RotorFSSessionExitStatus.resumeRefused : 44)
        }
        if environment["ROTORFS_TEST_SERVICE_CONNECTION_START_FAIL"] ==
            "true" {
            FileHandle.standardError.write(Data(
                "File System Extensions approval is required.\n".utf8))
            exit(41)
        }
        // Another session holds the connection's runtime lease, which a
        // session takes before it writes or mounts anything, so it ends
        // here with the status that says so.
        let busy = environment["ROTORFS_TEST_SERVICE_CONNECTION_BUSY"]
        func endBusy() -> Never {
            FileHandle.standardError.write(Data(
                "This connection is already active or changing.\n".utf8))
            exit(RotorFSSessionExitStatus.busy)
        }
        if busy == "true" { endBusy() }

        // A session ends once. Two answers on two queues could otherwise
        // both write a terminal event, and the Agent treats their stop
        // reasons differently, so the outcome would depend on which one
        // won.
        let terminalOnce = RotorFSSessionOneShot()
        let stopHandler: @Sendable () -> Void = {
            guard terminalOnce.claim() else { return }
            // A sandboxed RotorFS cannot take its volume with it, so an
            // administrative stop may honestly report the volume left
            // behind. The default stays unmounted for every other test.
            let volumeLeftMounted = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_STOP_LEAVES_MOUNT"] == "true"
            try? emitDocument(connectionEvent(
                event: "connection_stopped",
                trustState: "pinned_unverified",
                runtimeTransport: nil, routeClass: nil,
                mounted: volumeLeftMounted,
                environment: environment,
                stopReason: .administrative), to: descriptor)
            exit(0)
        }
        signals.answer(SIGTERM, with: stopHandler)
        signals.answer(SIGINT, with: stopHandler)

        // SIGUSR1 stands in for the user ejecting the volume in Finder,
        // which is how a mounted connection stops. A signal is the only
        // way in: the session's own loop blocks reading its channel, so
        // a file gate would need a thread of its own to notice.
        signals.answer(SIGUSR1) {
            // The same gates the Stop path uses, so a test can hold the
            // eject between its event and the channel close and exercise
            // the order in which the Agent sees them. The gate is waited
            // on BEFORE claiming the terminal shot, so a test that fails
            // while holding it leaves a process SIGTERM can still end.
            if let startedPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_STARTED"],
               !startedPath.isEmpty,
               let releasePath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_RELEASE"],
               !releasePath.isEmpty {
                guard (try? "ejecting\n".write(
                    toFile: startedPath, atomically: false,
                    encoding: .utf8)) != nil else {
                    FileHandle.standardError.write(Data(
                        "The test eject marker could not be written.\n".utf8))
                    exit(65)
                }
                let releaseDescriptor = Darwin.open(
                    releasePath, O_RDONLY | O_CLOEXEC)
                guard releaseDescriptor >= 0 else {
                    FileHandle.standardError.write(Data(
                        "The test eject gate could not be opened.\n".utf8))
                    exit(65)
                }
                Darwin.close(releaseDescriptor)
            }
            guard terminalOnce.claim() else { return }
            try? emitDocument(connectionEvent(
                event: "connection_stopped",
                trustState: "pinned_unverified",
                runtimeTransport: nil, routeClass: nil, mounted: false,
                environment: environment,
                stopReason: .mountDisappeared), to: descriptor)
            if let closedPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_STOP_CLOSED"],
               !closedPath.isEmpty {
                guard Darwin.shutdown(descriptor, SHUT_WR) == 0 ||
                        errno == ENOTCONN else {
                    FileHandle.standardError.write(Data(
                        "The test eject could not close its channel.\n".utf8))
                    exit(65)
                }
                try? "closed\n".write(
                    toFile: closedPath, atomically: false, encoding: .utf8)
            }
            exit(0)
        }

        try awaitReleaseIfRequested(command: "connection before ready")
        // The mount, which only a connect performs: the volume is on the
        // machine, mounted through the socket path inside this session's
        // broker directory, and where it stands is still the mount
        // table's to say. A resume emits none of this — its directory is
        // the one the Agent handed it.
        if resumingSessionDirectory == nil {
            try emitDocument(connectionEvent(
                event: "connection_mounted",
                trustState: "verified",
                runtimeTransport: nil, routeClass: nil, mounted: true,
                environment: environment,
                mountPath: "",
                sessionDirectory: Self.mockSessionDirectory), to: descriptor)
            // Held between the mount and the readiness that carries the
            // telemetry path, so a test can be sure the Agent has already
            // taken the mounted event when the ready event arrives.
            try awaitReleaseIfRequested(command: "connection after mount")
            // The mount table a session cannot read after its mount: the
            // volume is there, this session can neither say where nor
            // stay, and the directory it claimed is left for the Agent's
            // own reading of the mount table to adopt.
            if environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_TABLE_UNREADABLE"] ==
                "true" {
                FileHandle.standardError.write(Data(
                    "Could not inspect mounted folders: the test mount table is unavailable.\n".utf8))
                exit(45)
            }
            // A busy end after a mount is one RotorFS never writes, so a
            // test can prove the Agent reads the mount table for it anyway.
            if busy == "after_mount" { endBusy() }
        }
        // A resume selects its route from the network as it is now, so
        // the volume that was reached over the cable comes back over TCP,
        // unless the test leaves a cable up for it.
        let readyTransport = resumingSessionDirectory == nil
            ? "rdma"
            : environment["ROTORFS_TEST_SERVICE_CONNECTION_RESUME_TRANSPORT"]
                ?? "authenticated_tcp"
        // The cable names its own link; a route over the network names
        // the one the test asked for, and none where the test asked for
        // no link at all, which is what a route nothing could classify
        // reports.
        let readyRouteClass = readyTransport == "rdma"
            ? "thunderbolt"
            : environment["ROTORFS_TEST_SERVICE_CONNECTION_ROUTE_CLASS"]
                .flatMap { $0.isEmpty ? nil : $0 }
        try emitDocument(connectionEvent(
            event: "connection_ready", trustState: "verified",
            runtimeTransport: readyTransport, routeClass: readyRouteClass,
            mounted: true,
            environment: environment), to: descriptor)
        var acknowledgement: UInt8 = 0
        let acknowledgementCount = withUnsafeMutableBytes(
            of: &acknowledgement
        ) { buffer in
            Darwin.read(descriptor, buffer.baseAddress, 1)
        }
        guard acknowledgementCount == 1,
              acknowledgement ==
                RotorFSConnectionTelemetryAcquisitionWire.acknowledged ||
                acknowledgement ==
                    RotorFSConnectionTelemetryAcquisitionWire.rejected
        else { throw POSIXError(.EPROTO) }
        if environment["ROTORFS_TEST_SERVICE_CONNECTION_TERMINAL"] ==
            "true" {
            let mountOutcome = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_MOUNT_OUTCOME"
            ].flatMap(
                RotorFSConnectionInterruptionMountOutcome.init(rawValue:)
            ) ?? .exactAbsent
            let mounted = mountOutcome == .exactPresent
            // A test may have the session claim a cause that is not its
            // to report, to prove the Agent refuses it.
            let cause = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_CAUSE"
            ].flatMap(
                RotorFSConnectionInterruptionCause.init(rawValue:)
            ) ?? .serverEnded
            let interruption = RotorFSConnectionInterruption(
                eventID: UUID(), connectionID: connectionID,
                // A resumed session drops from the route it came back
                // over, the network.
                occurredAt: Date(), previousTransport: readyTransport,
                cause: cause,
                mountOutcome: mountOutcome,
                detail: "The authenticated server ended the test share session.",
                // The session never decides this; the Agent stamps its
                // own answer onto every status it publishes.
                resumable: false, diagnosticReason: .extensionTerminalReport)
            // A test may hold the report until the Agent has asked the
            // session to stop, as a session that saw its transport go just
            // before the stop does: the interruption is its one terminal
            // event, so the stop that follows reports nothing.
            if let holdPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_HOLD"] {
                _ = terminalOnce.claim()
                FileManager.default.createFile(
                    atPath: holdPath + ".held", contents: Data())
                while Darwin.access(holdPath, F_OK) != 0 {
                    usleep(10_000)
                }
            }
            try emitDocument(connectionEvent(
                event: "connection_interrupted",
                trustState: "pinned_unverified",
                runtimeTransport: mounted ? readyTransport : nil,
                routeClass: mounted ? readyRouteClass : nil,
                mounted: mounted,
                environment: environment,
                // A volume that outlives its session keeps the broker
                // directory it was mounted through, and the session says
                // which one. Nothing else is resumable, so nothing else
                // names one.
                sessionDirectory: mounted ? Self.mockSessionDirectory : nil,
                stopReason: .interrupted,
                interruption: interruption), to: descriptor)
            if let readyPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_READY"] {
                try "ready\n".write(
                    toFile: readyPath, atomically: true,
                    encoding: .utf8)
            }
            if let releasePath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_INTERRUPTION_RELEASE"] {
                while Darwin.access(releasePath, F_OK) != 0 {
                    usleep(10_000)
                }
            }
            exit(0)
        }

        // SIGUSR2 stands in for the Agent asking the session to hand its
        // volume over for a faster route. The volume answers drained
        // unless the test has it refuse — while the file the environment
        // names exists, read when the signal comes, since a test decides
        // after the session started — and the session then ends as an
        // interrupted one does, naming the directory its mount names. A
        // request that came before this answer is answered here.
        signals.answer(SIGUSR2) {
            if let refusePath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_REFUSE"],
               Darwin.access(refusePath, F_OK) == 0 {
                try? emitDocument(connectionEvent(
                    event: "connection_handover_refused",
                    trustState: "pinned_unverified",
                    runtimeTransport: readyTransport,
                    routeClass: readyRouteClass, mounted: true,
                    environment: environment), to: descriptor)
                return
            }
            // A test may hold the drained answer to look at the folder
            // while RotorFS upgrades its connection to a faster link: the
            // marker says the hold began, and the file the environment
            // names ends it.
            if let holdPath = environment[
                    "ROTORFS_TEST_SERVICE_CONNECTION_HANDOVER_HOLD"] {
                FileManager.default.createFile(
                    atPath: holdPath + ".held", contents: Data())
                while Darwin.access(holdPath, F_OK) != 0 {
                    usleep(10_000)
                }
            }
            guard terminalOnce.claim() else { return }
            let interruption = RotorFSConnectionInterruption(
                eventID: UUID(), connectionID: connectionID,
                occurredAt: Date(), previousTransport: readyTransport,
                cause: .handover, mountOutcome: .exactPresent,
                detail: "RotorFS is upgrading the connection to a faster link. The volume is still mounted.",
                resumable: false, diagnosticReason: .handover)
            try? emitDocument(connectionEvent(
                event: "connection_interrupted",
                trustState: "pinned_unverified",
                runtimeTransport: readyTransport,
                routeClass: readyRouteClass, mounted: true,
                environment: environment,
                sessionDirectory: Self.mockSessionDirectory,
                stopReason: .interrupted,
                interruption: interruption), to: descriptor)
            exit(0)
        }

        // Nothing else arrives on this channel: the Agent has no control
        // command for a connection session. A session ends by signal —
        // SIGTERM for an administrative stop, SIGUSR1 for the user's
        // eject — so park on the descriptor to stay alive to be
        // signalled, and end if the Agent closes its end.
        var discarded: UInt8 = 0
        while true {
            let count = withUnsafeMutableBytes(of: &discarded) {
                Darwin.read(descriptor, $0.baseAddress, 1)
            }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { exit(0) }
        }
    }

    /// A share's stop is SIGTERM, which ends its server, unless the test
    /// holds the stop of this share: then the stop says it began and the
    /// server ends once the release file exists.
    private static func answerShareStop(
        shareID: UUID, environment: [String: String]
    ) {
        guard environment["ROTORFS_TEST_SERVICE_SHARE_STOP_ID"]?
                .lowercased() == shareID.uuidString.lowercased(),
              let startedPath = environment[
                "ROTORFS_TEST_SERVICE_SHARE_STOP_STARTED"],
              !startedPath.isEmpty,
              let releasePath = environment[
                "ROTORFS_TEST_SERVICE_SHARE_STOP_RELEASE"],
              !releasePath.isEmpty else {
            signals.end(on: [SIGTERM])
            return
        }
        signals.answer(SIGTERM) {
            try? "stopping\n".write(
                toFile: startedPath, atomically: false, encoding: .utf8)
            while Darwin.access(releasePath, F_OK) != 0 {
                usleep(10_000)
            }
            exit(0)
        }
    }

    /// The six alphanumerics a real broker directory is named with, which
    /// is what the module's path validator insists on.
    static let mockSessionDirectory = "mockbr"

    private static func connectionEvent(
        event: String, trustState: String,
        runtimeTransport: String?, routeClass: String?, mounted: Bool,
        environment: [String: String],
        /// Where the volume stands, for the events that know it. The
        /// mount event does not: the read that learns it comes after.
        mountPath: String? = nil,
        sessionDirectory: String? = nil,
        stopReason: RotorFSConnectionStopReason? = nil,
        interruption: RotorFSConnectionInterruption? = nil
    ) -> [String: Any] {
        var object: [String: Any] = [
            "cachedAccess": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_ACCESS", environment),
            "cachedPeerName": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_PEER", environment),
            "cachedShareName": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_SHARE", environment),
            "connectionID": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_ID", environment),
            "event": event,
            "mountPath": mountPath ?? requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_MOUNT_PATH", environment),
            "mounted": mounted,
            "peerTrustID": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_TRUST_ID", environment),
            "remoteShareID": requiredEnvironment(
                "ROTORFS_TEST_SERVICE_CONNECTION_REMOTE_SHARE_ID",
                environment),
            "runtimeTransport": runtimeTransport ?? NSNull(),
            "routeClass": routeClass ?? NSNull(),
            "trustState": trustState,
        ]
        if let sessionDirectory {
            object["sessionDirectory"] = sessionDirectory
        }
        if event == "connection_mounted" {
            object["shardingPolicy"] = environment["ROTORFS_TEST_SERVICE_CONNECTION_SHARDING_POLICY"] ?? "single_link"
        }
        // The lanes a session over the cable reads across, where the test
        // names them; a route over the network reads over none.
        if event == "connection_ready", runtimeTransport == "rdma",
           let lanes = environment[
                "ROTORFS_TEST_SERVICE_CONNECTION_READ_LANES"].flatMap(Int.init) {
            object["readLanes"] = lanes
        }
        // A session that took a route over the network because its
        // Thunderbolt port had no RDMA queue pair to give says so, where
        // the test asks it to.
        if event == "connection_ready", runtimeTransport != "rdma",
           environment["ROTORFS_TEST_SERVICE_CONNECTION_QUEUE_PAIRS_TAKEN"] ==
            "true" {
            object["queuePairsUnavailable"] = true
        }
        // Omit access on interruption to exercise retention from the ready event.
        if ["connection_mounted", "connection_ready"].contains(event), let access = environment[
            "ROTORFS_TEST_SERVICE_CONNECTION_RUNTIME_ACCESS"] {
            object["runtimeAccess"] = access
        }
        if let stopReason { object["stopReason"] = stopReason.rawValue }
        if let interruption {
            let interruptionObject: [String: Any] = [
                "eventID": interruption.eventID.uuidString.lowercased(),
                "connectionID":
                    interruption.connectionID.uuidString.lowercased(),
                "occurredAt": ISO8601DateFormatter().string(
                    from: interruption.occurredAt),
                "previousTransport": interruption.previousTransport
                    .map { $0 as Any } ?? NSNull(),
                "cause": interruption.cause.rawValue,
                "mountOutcome": interruption.mountOutcome.rawValue,
                "detail": interruption.detail,
                "resumable": interruption.resumable,
                "diagnosticReason": interruption.diagnosticReason.rawValue,
                "reconnectsAutomatically":
                    interruption.reconnectsAutomatically,
            ]
            object["interruption"] = interruptionObject
        }
        if let telemetryPath = environment[
            "ROTORFS_TEST_SERVICE_TELEMETRY_PATH"], !telemetryPath.isEmpty {
            object["telemetryPath"] = telemetryPath
        }
        return object
    }

    private static func sessionEvent(
        event: String, shareID: String, trustID: String,
        clientFingerprint: String, access: String,
        runtimeTransport: String?, telemetrySessionID: UUID
    ) -> [String: Any] {
        [
            "event": event,
            "shareID": shareID,
            "trustID": trustID,
            "clientFingerprint": clientFingerprint,
            "access": access,
            "runtimeTransport": runtimeTransport ?? NSNull(),
            "telemetryObservedAtNanoseconds": 1,
            "telemetrySessionID":
                telemetrySessionID.uuidString.lowercased(),
            "telemetryReadBytes": 0,
            "telemetryWrittenBytes": 0,
        ]
    }

    private static func emitDocument(
        _ object: [String: Any], to descriptor: Int32
    ) throws {
        var data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])
        data.append(0x0a)
        try writeAll(data, to: descriptor)
    }

    private static func appendJSONLine(
        _ object: [String: Any], toFile path: String
    ) throws {
        var data = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])
        data.append(0x0a)
        let logDescriptor = Darwin.open(
            path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard logDescriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(logDescriptor) }
        try writeAll(data, to: logDescriptor)
    }

    private static func readControlRequest(
        from descriptor: Int32
    ) throws -> [UInt8]? {
        var request = [UInt8](repeating: 0, count: 188)
        var offset = 0
        while offset < request.count {
            let count = request.withUnsafeMutableBytes { buffer in
                Darwin.read(
                    descriptor, buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            offset += count
        }
        return request
    }

    private static func bigEndianUInt32(
        _ bytes: [UInt8], at offset: Int
    ) -> UInt32 {
        (UInt32(bytes[offset]) << 24) |
            (UInt32(bytes[offset + 1]) << 16) |
            (UInt32(bytes[offset + 2]) << 8) |
            UInt32(bytes[offset + 3])
    }

    private static func uuid(_ bytes: [UInt8], at offset: Int) -> UUID {
        UUID(uuid: (
            bytes[offset], bytes[offset + 1], bytes[offset + 2],
            bytes[offset + 3], bytes[offset + 4], bytes[offset + 5],
            bytes[offset + 6], bytes[offset + 7], bytes[offset + 8],
            bytes[offset + 9], bytes[offset + 10], bytes[offset + 11],
            bytes[offset + 12], bytes[offset + 13], bytes[offset + 14],
            bytes[offset + 15]))
    }

    private static let oidNamespace = UUID(
        uuidString: "6ba7b812-9dad-11d1-80b4-00c04fd430c8")!

    private static func uuidVersion5(
        namespace: UUID, name: String
    ) -> UUID {
        var message = withUnsafeBytes(of: namespace.uuid) { Data($0) }
        message.append(contentsOf: Array(name.utf8))
        let digest = Array(Insecure.SHA1.hash(data: message))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return uuid(bytes, at: 0)
    }

    // MARK: - Resources-driven deterministic hosted sessions

    private static func awaitReleaseIfRequested(
        command: String
    ) throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["ROTORFS_TEST_HOSTED_BLOCK_COMMAND"] == command,
              let startedPath = environment[
                "ROTORFS_TEST_HOSTED_BLOCK_STARTED"],
              let releasePath = environment[
                "ROTORFS_TEST_HOSTED_BLOCK_RELEASE"] else { return }
        FileManager.default.createFile(
            atPath: startedPath, contents: Data())
        let descriptor = Darwin.open(releasePath, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        Darwin.close(descriptor)
    }

    /// The resource-driven connection session for a connection the Agent
    /// hosts: a gate the test releases, fixture documents, and exit markers
    /// over stdin and stdout. An exit-before-authorization marker means the
    /// session ends before it emits anything.
    private static func runHostedShortestSession(resources: URL) throws {
        signals.end(on: [SIGTERM, SIGINT, SIGUSR1, SIGUSR2])
        let control = ProcessInfo.processInfo.environment[
            "ROTORFS_TEST_HOSTED_CONTROL_DIR"].map { URL(fileURLWithPath: $0) }
            ?? resources
        let exitedMarker = control.appendingPathComponent("connection-exited")
        if FileManager.default.fileExists(
            atPath: control.appendingPathComponent("connection-exit-before-authorization").path) {
            FileHandle.standardError.write(Data(
                "The test connection session ended before its admission.\n"
                    .utf8))
            try String(getpid()).write(
                to: exitedMarker, atomically: true, encoding: .utf8)
            exit(43)
        }
        FileManager.default.createFile(
            atPath: control.appendingPathComponent("connection-gate-started").path,
            contents: Data())
        let gateDescriptor = Darwin.open(
            control.appendingPathComponent("connection-gate").path,
            O_RDONLY | O_CLOEXEC)
        guard gateDescriptor >= 0 else { throw POSIXError(.EIO) }
        Darwin.close(gateDescriptor)

        try writeAll(
            Data(contentsOf: resources.appendingPathComponent("ready.json")),
            to: STDOUT_FILENO)
        var acknowledgement: UInt8 = 0
        let readCount = withUnsafeMutableBytes(of: &acknowledgement) { buffer in
            Darwin.read(STDIN_FILENO, buffer.baseAddress, 1)
        }
        guard readCount == 1, acknowledgement == 0x41 else {
            throw POSIXError(.EPROTO)
        }
        // The page the Agent reads lives beside the gates, outside the
        // bundle this session runs from.
        let finalTelemetry = resources.appendingPathComponent("connection-final-telemetry")
        if FileManager.default.fileExists(atPath: finalTelemetry.path) {
            try replaceFileContents(
                at: control.appendingPathComponent("telemetry"),
                with: Data(contentsOf: finalTelemetry))
        }
        try writeAll(
            Data(contentsOf: resources.appendingPathComponent("stopped.json")),
            to: STDOUT_FILENO)
        Darwin.shutdown(STDOUT_FILENO, SHUT_RDWR)
        try String(getpid()).write(
            to: exitedMarker, atomically: true, encoding: .utf8)
    }

    /// The resource-driven share session for a share the Agent hosts: a
    /// gate the test releases, fixture documents, and exit markers over
    /// stdin and stdout. An exit-before-authorization marker means the
    /// server exits before it emits anything.
    private static func runHostedResourceShareSession(
        telemetryPath: String, resources: URL
    ) throws {
        signals.end(on: [SIGTERM, SIGINT, SIGUSR1, SIGUSR2])
        let control = ProcessInfo.processInfo.environment[
            "ROTORFS_TEST_HOSTED_CONTROL_DIR"].map { URL(fileURLWithPath: $0) }
            ?? resources
        // Tells the test the session is about to block on its gate. Control
        // files live outside the bundle: a write into an application
        // bundle within milliseconds of an executable inside it being
        // spawned fails with EPERM and stalls that executable.
        try String(getpid()).write(
            to: control.appendingPathComponent("share-gate-waiting"),
            atomically: true, encoding: .utf8)
        let gateDescriptor = Darwin.open(
            control.appendingPathComponent("share-gate").path,
            O_RDONLY | O_CLOEXEC)
        guard gateDescriptor >= 0 else { throw POSIXError(.EIO) }
        Darwin.close(gateDescriptor)
        let exitedMarker = control.appendingPathComponent("share-exited")
        if FileManager.default.fileExists(
            atPath: control.appendingPathComponent("share-exit-before-authorization").path) {
            try String(getpid()).write(
                to: exitedMarker, atomically: true, encoding: .utf8)
            return
        }
        let telemetryFixture = resources.appendingPathComponent("share-telemetry")
        if FileManager.default.fileExists(atPath: telemetryFixture.path) {
            try Data(contentsOf: telemetryFixture).write(
                to: URL(fileURLWithPath: telemetryPath))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: telemetryPath)
        }
        let eventsURL = resources.appendingPathComponent("share-events.json")
        if FileManager.default.fileExists(atPath: eventsURL.path) {
            try writeAll(Data(contentsOf: eventsURL), to: STDOUT_FILENO)
            var request = [UInt8](repeating: 0, count: 188)
            var offset = 0
            let requestSize = request.count
            while offset < requestSize {
                let count = request.withUnsafeMutableBytes { buffer in
                    Darwin.read(
                        STDIN_FILENO, buffer.baseAddress!.advanced(by: offset),
                        requestSize - offset)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                offset += count
            }
            try Data().write(
                to: control.appendingPathComponent("control-request-read"))
            return
        }
        try String(getpid()).write(
            to: exitedMarker, atomically: true, encoding: .utf8)
    }

    private static func replaceFileContents(
        at url: URL, with data: Data
    ) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(
                    descriptor, buffer.baseAddress!.advanced(by: offset),
                    buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(.EPIPE) }
                offset += count
            }
        }
    }

}
