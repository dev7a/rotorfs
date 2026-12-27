import Foundation
import Synchronization

/// Where the command writes: results on standard output, messages on
/// standard error.
protocol RotorFSCommandOutput: AnyObject {
    func result(_ text: String)
    func message(_ text: String)
}

/// A line as the command writes it. A name a paired Mac chose, and a
/// sentence that quotes one, can hold control characters, and a terminal
/// acts on them: they can move the cursor and rewrite earlier lines, set
/// the window title or write the clipboard. Standard error, and standard
/// output on a terminal, show each one as U+FFFD. Standard output to a
/// pipe or a file gets the text exactly, so `$(rotorfs connect …)` reads
/// the path as it is, and JSON as encoded.
enum RotorFSCommandTerminalText {
    static func result(_ text: String, toTerminal: Bool) -> String {
        toTerminal ? safe(text) : text
    }

    static func message(_ text: String) -> String { safe(text) }

    static func safe(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(acts(scalar) ? "\u{FFFD}" : scalar)
        }
        return String(scalars)
    }

    /// Whether a terminal acts on `scalar`: a control character other than
    /// a line feed or a tab (C0, DEL and C1), or a bidirectional embedding,
    /// override or isolate control, which reorders what follows it.
    static func acts(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A: return false
        case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069:
            return true
        default: return false
        }
    }
}

/// Standard output and standard error, each line written as
/// RotorFSCommandTerminalText gives it. Once a stop signal arrives nothing
/// more is written, so the failure of the request the signal cancelled
/// does not reach the terminal.
final class RotorFSCommandStandardOutput: RotorFSCommandOutput, Sendable {
    enum Stream: Sendable {
        case standardOutput, standardError
    }

    /// Keeps lines from two threads apart. A write holds it while it waits
    /// on a pipe whose reader stopped reading, so silence() never takes it:
    /// a stop signal must end the command even then.
    private let lock = NSLock()
    private let silenced = Atomic<Bool>(false)
    /// Whether standard output is a terminal rather than a pipe or a file.
    private let resultsReachTerminal: Bool
    private let send: @Sendable (Data, Stream) -> Void

    init(
        resultsReachTerminal: Bool = isatty(STDOUT_FILENO) != 0,
        send: @escaping @Sendable (Data, Stream) -> Void =
            RotorFSCommandStandardOutput.writeToFile
    ) {
        self.resultsReachTerminal = resultsReachTerminal
        self.send = send
    }

    func result(_ text: String) {
        write(
            RotorFSCommandTerminalText.result(
                text, toTerminal: resultsReachTerminal),
            to: .standardOutput)
    }

    func message(_ text: String) {
        write(RotorFSCommandTerminalText.message(text), to: .standardError)
    }

    /// Only the stop signal's handler calls this, and the signal then ends
    /// the command.
    func silence() { silenced.store(true, ordering: .sequentiallyConsistent) }

    var isSilenced: Bool { silenced.load(ordering: .sequentiallyConsistent) }

    private func write(_ text: String, to stream: Stream) {
        lock.lock()
        defer { lock.unlock() }
        guard !isSilenced else { return }
        send(Data((text + "\n").utf8), stream)
    }

    @Sendable static func writeToFile(_ data: Data, _ stream: Stream) {
        let handle: FileHandle =
            stream == .standardOutput ? .standardOutput : .standardError
        // A terminal that went away with its SSH session fails the write;
        // there is no one left to tell.
        try? handle.write(contentsOf: data)
    }
}

/// The time the command waits by.
protocol RotorFSCommandClock: AnyObject {
    /// A monotonic reading, in nanoseconds.
    var nowNanoseconds: UInt64 { get }
    /// The time of day, for how old a folder list is.
    var date: Date { get }
    /// One second, between two reads of the service's status.
    func pause()
}

/// A command that ends with an exit status other than 0, and the lines it
/// writes to standard error first.
struct RotorFSCommandFailure: Error, Equatable {
    let exit: RotorFSCommandExit
    let message: String
    var code: String? = nil
    var details: [String] = []

    /// A sentence the background service wrote, as a person reads it,
    /// with the report code it carries beside it, never in it. A sentence
    /// that says to eject the volume in Finder and connect again is
    /// followed by the commands that do the same from Terminal, where
    /// `naming` holds the arguments that name its folder
    /// (`RotorFSCommandRunner.commandArguments`).
    static func service(
        _ sentence: String, recovery: String? = nil, naming: String? = nil,
        exit: RotorFSCommandExit = .failure
    ) -> Self {
        let message = RotorFSReportCode.display(sentence)
        var details = recovery.map {
            $0.isEmpty || sentence.hasSuffix($0) ? [] : [$0]
        } ?? []
        let lines = ([message] + details).map { $0.lowercased() }
        if let naming, lines.contains(where: { $0.contains("in finder") }),
           lines.contains(where: {
               $0.contains("connect again") || $0.contains("connect this folder again")
           }) {
            details.append(
                "From Terminal, run: rotorfs eject \(naming), then rotorfs connect \(naming).")
        }
        return Self(
            exit: exit, message: message,
            code: RotorFSReportCode.matching(sentence)?.code,
            details: details)
    }

    static func request(_ error: RotorFSCommandServiceError) -> Self {
        switch error {
        case .unavailable, .timedOut:
            return Self(
                exit: .serviceUnavailable,
                message: "RotorFS’s background service isn’t running for this user, or isn’t responding.",
                details: [
                    "It runs while this user is logged in at the screen of this Mac.",
                    "If RotorFS was just updated, try again once the update finishes.",
                ])
        case .incompatible:
            let entry = RotorFSReportCode.rfs321
            return Self(
                exit: .serviceUnavailable, message: entry.message,
                code: entry.code,
                details: [
                    "Use the rotorfs command inside the RotorFS app that is installed.",
                    "If RotorFS is finishing an update, try again once no volume on this Mac and no other computer uses its folders.",
                ])
        case .invalidReply:
            return Self(
                exit: .failure,
                message: "RotorFS’s background service sent an answer this command cannot read.")
        case .refused(let error):
            return service(error.message, recovery: error.recovery)
        }
    }

    /// launchd's job for the background service advertises the app's
    /// service and not the command's: the job was loaded, at login, from a
    /// copy of RotorFS without the command, and runs the current one.
    /// Turning RotorFS off and on in Login Items submits the job again from
    /// the installed copy, and so does the next login.
    static let serviceJobPredatesCommand = Self(
        exit: .serviceUnavailable,
        message: "RotorFS’s background service started before RotorFS was updated, so it doesn’t accept the rotorfs command yet.",
        details: [
            "Eject RotorFS volumes in Finder, then turn RotorFS off and on in System Settings → General → Login Items & Extensions.",
            "Logging out of this Mac and back in, or restarting it, works too.",
        ])

    var lines: [String] {
        ["rotorfs: " + message + (code.map { " (\($0))" } ?? "")] + details
    }
}

/// Runs one request against the background service and the system, and
/// answers with the exit status.
final class RotorFSCommandRunner {
    static let ejectConfirmationSeconds: UInt64 = 10

    let clock: RotorFSCommandClock
    let output: RotorFSCommandOutput
    let mountTable: RotorFSCommandMountTableReading
    let processes: RotorFSCommandProcessListing
    let unmounter: RotorFSCommandUnmounting
    let waiter: RotorFSCommandBoundedWaiting
    /// This user's broker folder (RotorFSCommandMountMatch.brokerRoot), or
    /// nil where it cannot be found.
    let brokerRoot: () -> String?
    /// Whether a job in this session advertises the Mach service that
    /// `service` names for the team that signed the command
    /// (rotorFSMachServiceIsAdvertised); nil where it cannot be told.
    let isAdvertised: (_ service: (_ teamIdentifier: String) -> String) -> Bool?
    private let makeService: () throws -> RotorFSCommandService
    private let versionLine: String
    private var connected: RotorFSCommandService?

    /// `makeService` makes the one connection the command keeps for its
    /// whole run, when a request first needs the service.
    init(
        makeService: @escaping () throws -> RotorFSCommandService,
        clock: RotorFSCommandClock, output: RotorFSCommandOutput,
        mountTable: RotorFSCommandMountTableReading,
        processes: RotorFSCommandProcessListing,
        unmounter: RotorFSCommandUnmounting,
        waiter: RotorFSCommandBoundedWaiting,
        brokerRoot: @escaping () -> String?,
        isAdvertised: @escaping (
            _ service: (_ teamIdentifier: String) -> String
        ) -> Bool?,
        versionLine: String
    ) {
        self.makeService = makeService
        self.clock = clock
        self.output = output
        self.mountTable = mountTable
        self.processes = processes
        self.unmounter = unmounter
        self.waiter = waiter
        self.brokerRoot = brokerRoot
        self.isAdvertised = isAdvertised
        self.versionLine = versionLine
    }

    func run(_ request: RotorFSCommandRequest) -> RotorFSCommandExit {
        do {
            switch request {
            case .help:
                output.result(RotorFSCommandArguments.usage)
            case .version:
                output.result(versionLine)
            case .list(let refresh, let json):
                try list(refresh: refresh, json: json)
            case .connect(let folder, let mac, let timeoutSeconds):
                try connect(
                    folder: folder, from: mac, timeoutSeconds: timeoutSeconds)
            case .eject(let target, let mac, let force, let timeoutSeconds):
                try eject(
                    target: target, from: mac, force: force,
                    timeoutSeconds: timeoutSeconds)
            case .status(let json):
                try status(json: json)
            }
            return .success
        } catch let failure as RotorFSCommandFailure {
            failure.lines.forEach(output.message)
            return failure.exit
        } catch let error as RotorFSCommandServiceError {
            let failure = self.failure(for: error)
            failure.lines.forEach(output.message)
            return failure.exit
        } catch {
            output.message("rotorfs: \(error.localizedDescription)")
            return .failure
        }
    }

    // MARK: The service

    /// The failure a request's error ends the command with. A service the
    /// command cannot reach is told apart from one whose launchd job
    /// advertises the app's service and not the command's.
    private func failure(
        for error: RotorFSCommandServiceError
    ) -> RotorFSCommandFailure {
        if error == .unavailable,
           isAdvertised(rotorFSAgentMachServiceName(teamIdentifier:)) == true,
           isAdvertised(rotorFSAgentCommandMachServiceName(teamIdentifier:)) == false {
            return .serviceJobPredatesCommand
        }
        return .request(error)
    }

    func service() throws -> RotorFSCommandService {
        if let connected { return connected }
        let made = try makeService()
        connected = made
        return made
    }

    /// The service's status, or the failure that says why it has none: the
    /// configuration it could not read is the person's to hear about. The
    /// request waits at most `seconds` for the answer.
    func currentStatus(
        seconds: UInt64 = RotorFSCommandServiceClient.requestSeconds
    ) throws -> RotorFSServiceStatus {
        let reply = try service().status(seconds: seconds)
        guard reply.success, reply.status.inventoryError == nil else {
            throw RotorFSCommandFailure.service(
                reply.message ?? reply.status.inventoryError ??
                    "RotorFS cannot read its configuration right now.")
        }
        return reply.status
    }

    /// Those of `connections` whose volume read-ahead has still not opened a
    /// second later. macOS holds that open while it asks at the screen whether
    /// RotorFS may access files on a network volume, and an open in progress
    /// keeps the volume from unmounting, though no process has a file open on
    /// it. An open nothing holds is over within the second. The wait and the
    /// second read, of at most `seconds`, are made only where one of
    /// `connections` shows such an open.
    func volumesAwaitingAccess(
        among connections: [RotorFSServiceConnectionStatus],
        seconds: UInt64 = RotorFSCommandServiceClient.requestSeconds
    ) throws -> Set<UUID> {
        func opening(_ connections: [RotorFSServiceConnectionStatus]) -> Set<UUID> {
            Set(connections.filter(\.readAheadIsOpeningVolume)
                .map(\.connection.id))
        }
        let first = opening(connections)
        guard !first.isEmpty else { return [] }
        clock.pause()
        return first.intersection(
            opening(try currentStatus(seconds: seconds).connections))
    }

    /// Why a volume awaits access. The service knows that the open waits, and
    /// not what it waits for, so the sentence says "probably".
    static let awaitedAccess =
        "macOS is probably asking, on the screen of this Mac, whether RotorFS may access files on a network volume."

    // MARK: list

    private func list(refresh: Bool, json: Bool) throws {
        var status = try currentStatus()
        if refresh {
            for peer in status.trustedPeers ?? [] where peer.state == .active {
                do {
                    _ = try service().browsePeer(
                        trustID: peer.id,
                        seconds: RotorFSCommandServiceClient.requestSeconds)
                } catch RotorFSCommandServiceError.refused(let error) {
                    output.message(
                        "Could not refresh the folders of \(peer.displayName).")
                    RotorFSCommandFailure.service(error.message).lines
                        .forEach(output.message)
                } catch RotorFSCommandServiceError.timedOut {
                    output.message(
                        "Could not refresh the folders of \(peer.displayName): it did not answer in time.")
                }
            }
            // The service saves each list it fetched, so its status carries
            // them with the time they were fetched.
            status = try currentStatus()
        }
        if status.trustedPeers == nil {
            let entry = RotorFSReportCode.rfs107
            output.message("rotorfs: \(entry.message) (\(entry.code))")
        }
        let macs = RotorFSCommandInventory.macs(in: status)
        if json {
            output.result(Self.json(RotorFSCommandListDocument(
                macs: macs.map { RotorFSCommandMacDocument($0) })))
            return
        }
        guard !macs.isEmpty else {
            output.message(
                "No Mac is paired with this one. Pair them in the RotorFS app.")
            return
        }
        let folders = macs.flatMap(\.folders)
        let nameWidth = folders.map(\.name.count).max() ?? 0
        let stateWidth = folders.map { $0.state.words.count }.max() ?? 0
        for mac in macs {
            var notes: [String] = []
            switch mac.paired {
            case true?:
                notes.append(mac.listedAt.map {
                    "folders listed \(Self.age(from: $0, to: clock.date))"
                } ?? "no folder list yet")
            case false?:
                notes.append("not paired")
            case nil:
                break
            }
            output.result(mac.name + (notes.isEmpty ? "" : " (\(notes.joined(separator: ", ")))"))
            if mac.folders.isEmpty { output.result("  No folders.") }
            for folder in mac.folders {
                var line = "  " + Self.padded(folder.name, nameWidth)
                if let path = folder.mountPath {
                    line += "  " + Self.padded(folder.state.words, stateWidth)
                        + "  " + path
                } else {
                    line += "  " + folder.state.words
                }
                output.result(line)
            }
        }
    }

    // MARK: connect

    private func connect(
        folder name: String, from mac: String?, timeoutSeconds: UInt64
    ) throws {
        let deadline = clock.nowNanoseconds +
            timeoutSeconds * 1_000_000_000
        var status = try statusBefore(
            deadline, timedOut: Self.ranOut(before: name))
        var hint = "Run rotorfs list to see the folders."
        // The folder lists are the ones the service saved last. A name that
        // none of them holds is looked for again once each paired Mac has
        // been asked for its current list; an ambiguous one is not.
        if RotorFSCommandInventory.candidates(
            name, from: mac,
            in: RotorFSCommandInventory.macs(in: status).flatMap(\.folders)
        ).isEmpty {
            let refresh = try refreshFolderLists(
                of: mac, in: status, deadline: deadline)
            // The lists the Mac computers sent are read even when asking
            // them took the time that was left, so the answer says which
            // folders they list.
            if refresh.asked {
                status = try statusBefore(
                    deadline, timedOut: Self.ranOut(before: name),
                    oneSecondAtLeast: true)
            }
            if !refresh.complete {
                hint = "Run rotorfs list --refresh to see the folders."
            }
        }
        let folders = RotorFSCommandInventory.macs(in: status).flatMap(\.folders)
        let folder = try RotorFSCommandInventory.match(
            name, from: mac, in: folders,
            unmatched: "No paired Mac lists a folder named \u{201C}\(name)\u{201D}, and no saved connection has that name.",
            hint: hint)
        let naming = Self.commandArguments(for: folder, in: folders)
        if let saved = folder.savedConnection(in: status), Self.isReady(saved) {
            finish(saved)
            return
        }
        if let saved = folder.savedConnection(in: status), Self.isLeftMounted(saved) {
            throw Self.stillMounted(folder.name, naming: naming)
        }
        output.message(
            "Connecting \u{201C}\(folder.name)\u{201D} from \(folder.macName)\u{2026}")
        // Folders on this Mac connect one at a time: two connections that
        // set up their links in the same moment can fail one of them. A
        // folder that is already on its way, or there, is watched instead.
        var announcedWait = false
        while true {
            if let saved = folder.savedConnection(in: status) {
                if Self.isReady(saved) {
                    finish(saved)
                    return
                }
                if saved.state == .starting || saved.state == .running {
                    try watch(
                        saved.connection.id, naming: naming,
                        resuming: saved.connection.mounted,
                        first: status, deadline: deadline)
                    return
                }
            }
            guard let other = status.connections.first(where: {
                $0.state == .starting &&
                    !folder.isSaved(as: $0.connection)
            }) else { break }
            let waited = RotorFSCommandFailure(
                exit: .timedOut,
                message: "\u{201C}\(other.connection.cachedShareName)\u{201D} was still connecting when the time ran out.")
            guard clock.nowNanoseconds < deadline else { throw waited }
            if !announcedWait {
                output.message(
                    "Waiting for \u{201C}\(other.connection.cachedShareName)\u{201D} to finish connecting\u{2026}")
                announcedWait = true
            }
            clock.pause()
            status = try statusBefore(deadline, timedOut: waited)
        }
        if let saved = folder.savedConnection(in: status) {
            let id = saved.connection.id
            // An interrupted connection whose volume is still mounted is
            // resumed in place, through the interruption it is resuming.
            if saved.connection.mounted, saved.state == .failed,
               let interruption = saved.interruption {
                let now = try requireTimeLeft(connecting: folder.name, by: deadline)
                let reply: RotorFSServiceReply
                do {
                    reply = try service().reconnectConnection(
                        id: id, eventID: interruption.eventID,
                        seconds: Self.requestSeconds(from: now, until: deadline))
                } catch RotorFSCommandServiceError.timedOut
                    where clock.nowNanoseconds >= deadline {
                    throw Self.timedOut(resuming: true)
                }
                guard reply.success else {
                    throw RotorFSCommandFailure.service(
                        reply.message ??
                            "RotorFS’s background service did not reconnect the folder.",
                        recovery: reply.recovery, naming: naming)
                }
                try watch(
                    id, naming: naming, resuming: true,
                    first: reply.status, deadline: deadline)
            } else {
                // A volume left mounted by a connection that is stopped, or
                // that failed with nothing to resume, is ejected before the
                // folder connects again.
                if Self.isLeftMounted(saved) {
                    throw Self.stillMounted(folder.name, naming: naming)
                }
                let now = try requireTimeLeft(connecting: folder.name, by: deadline)
                let reply: RotorFSServiceReply
                do {
                    reply = try service().startConnection(
                        id: id,
                        seconds: Self.requestSeconds(from: now, until: deadline))
                } catch RotorFSCommandServiceError.timedOut
                    where clock.nowNanoseconds >= deadline {
                    throw Self.timedOut(resuming: false)
                }
                guard reply.success else {
                    throw RotorFSCommandFailure.service(
                        reply.message ??
                            "RotorFS’s background service did not start the connection.",
                        recovery: reply.recovery, naming: naming)
                }
                try watch(
                    id, naming: naming, resuming: false,
                    first: reply.status, deadline: deadline)
            }
            return
        }
        let now = try requireTimeLeft(connecting: folder.name, by: deadline)
        let result: RotorFSTrustAndConnectResult
        do {
            result = try service().connectShare(
                trustID: folder.macID, shareID: folder.shareID,
                timeoutSeconds: Self.seconds(from: now, until: deadline))
        } catch RotorFSCommandServiceError.timedOut {
            // The service cancels the request whose client went away.
            try service().cancel()
            throw Self.timedOut(resuming: false)
        } catch RotorFSCommandServiceError.refused(let error) {
            throw RotorFSCommandFailure.service(
                error.message, recovery: error.recovery, naming: naming)
        }
        guard result.outcome == .trustActiveMountStarted else {
            let error = result.mountError
            throw RotorFSCommandFailure.service(
                error?.message ?? RotorFSReportCode.rfs401.message,
                recovery: error?.recovery, naming: naming)
        }
        try watch(
            result.connection.id, naming: naming, resuming: false,
            first: nil, deadline: deadline)
    }

    /// Asks each paired Mac, or each one `mac` names, for its folders,
    /// within the time left; the service saves each list it fetches. A Mac
    /// that refuses or does not answer in time is passed over, and the
    /// asking stops at the deadline. Answers whether any Mac was asked, and
    /// whether every one of them answered.
    private func refreshFolderLists(
        of mac: String?, in status: RotorFSServiceStatus, deadline: UInt64
    ) throws -> (asked: Bool, complete: Bool) {
        let peers = (status.trustedPeers ?? []).filter { peer in
            guard peer.state == .active else { return false }
            guard let mac else { return true }
            return peer.displayName == mac ||
                peer.displayName.caseInsensitiveCompare(mac) == .orderedSame
        }
        var asked = false
        var complete = true
        for peer in peers {
            let now = clock.nowNanoseconds
            guard now < deadline else { return (asked, false) }
            output.message("Asking \(peer.displayName) for its folders\u{2026}")
            asked = true
            do {
                _ = try service().browsePeer(
                    trustID: peer.id, seconds: Self.seconds(from: now, until: deadline))
            } catch RotorFSCommandServiceError.refused,
                    RotorFSCommandServiceError.timedOut {
                complete = false
            }
        }
        return (asked, complete)
    }

    /// The time on the clock, while it is before the deadline. At the
    /// deadline the command ends with status 6 before it asks the service
    /// to connect `name`, so nothing starts after the time it was given.
    @discardableResult
    private func requireTimeLeft(
        connecting name: String, by deadline: UInt64
    ) throws -> UInt64 {
        let now = clock.nowNanoseconds
        guard now < deadline else { throw Self.ranOut(before: name) }
        return now
    }

    private static func ranOut(before name: String) -> RotorFSCommandFailure {
        RotorFSCommandFailure(
            exit: .timedOut,
            message: "The time ran out before \u{201C}\(name)\u{201D} started connecting.",
            details: ["Try again with a longer --timeout."])
    }

    /// The service's status, read in the time left before `deadline`. At
    /// the deadline, or when the service has not answered by then, the
    /// command ends with `timedOut`, as when the time runs out between two
    /// reads. With `oneSecondAtLeast`, a read at or past the deadline is
    /// still made, and waits one second. The first request also connects
    /// to the service, whose handshake waits its own time.
    private func statusBefore(
        _ deadline: UInt64, timedOut: @autoclosure () -> RotorFSCommandFailure,
        oneSecondAtLeast: Bool = false
    ) throws -> RotorFSServiceStatus {
        // The connection and its handshake come first, on their own time:
        // a service that does not answer the handshake is not responding,
        // however much of the timeout is left.
        _ = try service()
        let now = clock.nowNanoseconds
        guard now < deadline || oneSecondAtLeast else { throw timedOut() }
        do {
            return try currentStatus(seconds: now < deadline
                ? Self.requestSeconds(from: now, until: deadline) : 1)
        } catch RotorFSCommandServiceError.timedOut
            where clock.nowNanoseconds >= deadline {
            throw timedOut()
        }
    }

    /// The seconds a request to the service may wait from `now` until
    /// `deadline`: those left, rounded up, and no more than any request.
    private static func requestSeconds(
        from now: UInt64, until deadline: UInt64
    ) -> UInt64 {
        min(RotorFSCommandServiceClient.requestSeconds,
            seconds(from: now, until: deadline))
    }

    /// The whole seconds from `now` to `deadline`, rounded up.
    private static func seconds(from now: UInt64, until deadline: UInt64) -> UInt64 {
        (deadline - now + 999_999_999) / 1_000_000_000
    }

    /// Reads the status once a second until the connection is running with
    /// its volume mounted, which prints the volume's path, or it fails, it
    /// stops, its Mac is unpaired or the time runs out. `naming` holds the
    /// arguments that name its folder in a hint, if any.
    private func watch(
        _ id: UUID, naming: String?, resuming: Bool,
        first: RotorFSServiceStatus?, deadline: UInt64
    ) throws {
        func poll() throws -> RotorFSServiceStatus {
            try statusBefore(deadline, timedOut: Self.timedOut(resuming: resuming))
        }
        var status = try first ?? poll()
        while true {
            guard let current = status.connections.first(where: {
                $0.connection.id == id
            }) else {
                throw RotorFSCommandFailure(
                    exit: .failure,
                    message: "The saved connection was removed before the folder was ready.")
            }
            if let peers = status.trustedPeers, !peers.contains(where: {
                $0.id == current.connection.peerTrustID && $0.state == .active
            }) {
                throw RotorFSCommandFailure.service(
                    RotorFSReportCode.rfs402.message)
            }
            if Self.isReady(current) {
                finish(current)
                return
            }
            switch current.state {
            case .failed:
                throw RotorFSCommandFailure.service(
                    Self.nonEmpty(current.detail) ?? (resuming
                        ? RotorFSReportCode.rfs154.message
                        : RotorFSReportCode.rfs155.message),
                    naming: naming)
            case .stopped:
                throw RotorFSCommandFailure.service(
                    Self.nonEmpty(current.detail) ??
                        RotorFSReportCode.rfs118.message,
                    naming: naming)
            case .starting, .running, .stopping:
                break
            }
            guard clock.nowNanoseconds < deadline else {
                throw Self.timedOut(resuming: resuming)
            }
            clock.pause()
            status = try poll()
        }
    }

    /// Prints the path of a ready connection's volume, then says whether the
    /// volume still awaits access. The folder is connected either way, so a
    /// status that cannot be read then changes nothing.
    private func finish(_ ready: RotorFSServiceConnectionStatus) {
        output.result(ready.connection.mountPath)
        let awaiting = try? volumesAwaitingAccess(among: [ready], seconds: 1)
        if awaiting?.isEmpty == false {
            sayAwaitsAccess(ready.connection.cachedShareName)
        }
    }

    private func sayAwaitsAccess(_ name: String) {
        output.message(
            "RotorFS is still waiting to open \u{201C}\(name)\u{201D} for read-ahead. \(Self.awaitedAccess)")
        output.message(
            "Answer the prompt at the screen or through Screen Sharing. Until then, macOS cannot eject the volume.")
    }

    /// Whether a saved connection left its volume mounted with nothing to
    /// resume: stopped, or failed with no interruption to reconnect through.
    private static func isLeftMounted(_ saved: RotorFSServiceConnectionStatus) -> Bool {
        saved.connection.mounted && (saved.state == .stopped ||
            (saved.state == .failed && saved.interruption == nil))
    }

    private static func stillMounted(
        _ name: String, naming: String?
    ) -> RotorFSCommandFailure {
        RotorFSCommandFailure(
            exit: .failure,
            message: "\u{201C}\(name)\u{201D} is still mounted from an earlier session. "
                + (naming.map { "Run rotorfs eject \($0), then connect again." }
                    ?? "Eject it with rotorfs eject, then connect again."))
    }

    private static func timedOut(resuming: Bool) -> RotorFSCommandFailure {
        let entry = resuming ? RotorFSReportCode.rfs116 : RotorFSReportCode.rfs117
        return RotorFSCommandFailure(
            exit: .timedOut, message: entry.message, code: entry.code,
            details: ["Run rotorfs status to see where it stands."])
    }

    /// Ready means running with the volume mounted where the system put
    /// it: a mounted volume alone does not prove its session is ready.
    static func isReady(_ status: RotorFSServiceConnectionStatus) -> Bool {
        status.state == .running && status.connection.mounted &&
            !status.connection.mountPath.isEmpty
    }

    // MARK: status

    private func status(json: Bool) throws {
        let status = try currentStatus()
        let build = try service().buildIdentifier
        let connections = RotorFSCommandInventory.macs(in: status)
            .flatMap(\.folders).filter { $0.connection != nil }
        if json {
            let awaiting = try? volumesAwaitingAccess(among: status.connections)
            output.result(Self.json(RotorFSCommandStatusDocument(
                service: .init(
                    running: true, buildIdentifier: build,
                    processIdentifier: status.agentProcessIdentifier),
                connections: connections.map { folder in
                    RotorFSCommandConnectionDocument(
                        folder, awaitsAccess: folder.connection.flatMap {
                            awaiting?.contains($0.connection.id)
                        })
                })))
            return
        }
        output.result("Background service: running, build \(build)")
        guard !connections.isEmpty else {
            output.result("No saved connections.")
            return
        }
        output.result("Connections:")
        let nameWidth = connections
            .map { "\($0.name) from \($0.macName)".count }.max() ?? 0
        let stateWidth = connections.map { $0.state.words.count }.max() ?? 0
        for folder in connections {
            var line = "  " + Self.padded(
                "\(folder.name) from \(folder.macName)", nameWidth)
            if let path = folder.mountPath {
                line += "  " + Self.padded(folder.state.words, stateWidth)
                    + "  " + path
            } else {
                line += "  " + folder.state.words
            }
            output.result(line)
        }
        // The list stands whatever the second read does, so a status that
        // cannot be read then only leaves the note out.
        let awaiting = try? volumesAwaitingAccess(among: status.connections)
        for folder in connections {
            if let id = folder.connection?.connection.id, awaiting?.contains(id) == true {
                sayAwaitsAccess(folder.name)
            }
        }
    }

    // MARK: Formatting

    /// The document as JSON. JSONEncoder escapes the C0 controls, but it
    /// writes DEL, the C1 controls and the bidirectional controls as they
    /// are, so those are written as `\u` escapes too: the JSON reads back
    /// as the same text, and a terminal shows it as it is.
    static func json<Document: Encodable>(_ document: Document) -> String {
        let encoded = String(
            decoding: RotorFSServiceCoding.encode(document), as: UTF8.self)
        var escaped = ""
        for scalar in encoded.unicodeScalars {
            guard RotorFSCommandTerminalText.acts(scalar) else {
                escaped.unicodeScalars.append(scalar)
                continue
            }
            let hex = String(scalar.value, radix: 16)
            escaped += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
        }
        return escaped
    }

    static func padded(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - text.count))
    }

    /// `text` as one word that bash and zsh read back unchanged, for a
    /// command the person may paste: as it is where every scalar is a
    /// letter, a digit or one of `._-+@%:/`, else in single quotes. Each
    /// scalar is judged on its own, since a character, a grapheme cluster,
    /// can join a letter to the ASCII punctuation after it.
    static func shellWord(_ text: String) -> String {
        let plain = !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
                || "._-+@%:/".unicodeScalars.contains($0)
        }
        return plain ? text : "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The arguments that name `folder` in a command the person may paste:
    /// its name as `shellWord` writes it, after `--` where it starts with a
    /// hyphen, and after `--from` and its Mac where the name alone answers
    /// to another folder of `folders` too. nil where no such command names
    /// it: a name that starts with a slash is read as a mount point, and a
    /// control character is not printed as it is.
    static func commandArguments(
        for folder: RotorFSCommandFolder, in folders: [RotorFSCommandFolder]
    ) -> String? {
        func printable(_ text: String) -> Bool {
            !text.isEmpty && !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control
                    || RotorFSCommandTerminalText.acts($0)
            }
        }
        let name = folder.name
        guard printable(name), !name.hasPrefix("/") else { return nil }
        let word = (name.hasPrefix("-") ? "-- " : "") + shellWord(name)
        // Another folder that answers to the name even ignoring case: the
        // matcher falls back to that where the exact one is missing, as it
        // is from eject's connected folders when this one has no saved
        // connection.
        func shared(from mac: String?) -> Bool {
            folders.contains { other in
                other != folder
                    && (mac.map { other.macName.caseInsensitiveCompare($0) == .orderedSame } ?? true)
                    && other.names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            }
        }
        if !shared(from: nil) { return word }
        let mac = folder.macName
        guard printable(mac), !mac.hasPrefix("-"), !shared(from: mac) else { return nil }
        return "--from \(shellWord(mac)) " + word
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// How long ago a folder list was fetched, in whole units.
    static func age(from then: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(then)))
        func ago(_ count: Int, _ unit: String) -> String {
            "\(count) \(unit)\(count == 1 ? "" : "s") ago"
        }
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return ago(seconds / 60, "minute")
        case ..<86_400: return ago(seconds / 3_600, "hour")
        default: return ago(seconds / 86_400, "day")
        }
    }
}

// MARK: The folders the service knows

/// One folder as the command lists and finds it: a folder a paired Mac
/// shares, a saved connection, or both.
struct RotorFSCommandFolder: Equatable {
    let macID: UUID
    let macName: String
    let shareID: UUID
    let share: RotorFSRemoteShare?
    let connection: RotorFSServiceConnectionStatus?
    /// Whether the folder list of the Mac is known, so a saved connection
    /// missing from it is a folder the Mac does not share.
    let listed: Bool

    var name: String {
        share?.name ?? connection?.connection.cachedShareName ?? ""
    }

    /// Every name the folder answers to: the one its Mac shares it under
    /// and the one its saved connection remembers.
    var names: [String] {
        [share?.name, connection?.connection.cachedShareName].compactMap { $0 }
    }

    var mountPath: String? {
        guard let record = connection?.connection, record.mounted,
              !record.mountPath.isEmpty else { return nil }
        return record.mountPath
    }

    var state: RotorFSCommandFolderState {
        if let connection {
            switch connection.state {
            case .running:
                return connection.connection.mounted ? .connected : .connecting
            case .starting: return .connecting
            case .stopping: return .disconnecting
            case .failed:
                return connection.connection.mounted ? .interrupted : .failed
            case .stopped:
                if connection.connection.mounted { return .mounted }
            }
        }
        if listed, share == nil { return .notShared }
        if let share, !share.available { return .unavailable }
        return .notConnected
    }

    func isSaved(as record: RotorFSConnectionRecord) -> Bool {
        record.peerTrustID == macID && record.remoteShareID == shareID
    }

    /// The folder's saved connection as `status` has it, which can be one
    /// that another client saved after the folder was found.
    func savedConnection(
        in status: RotorFSServiceStatus
    ) -> RotorFSServiceConnectionStatus? {
        status.connections.first { isSaved(as: $0.connection) }
    }
}

enum RotorFSCommandFolderState: String, Equatable {
    case connected
    case connecting
    case disconnecting
    case interrupted
    case failed
    /// Stopped with its volume still mounted: it is ejected to disconnect.
    case mounted
    case notConnected = "not_connected"
    case unavailable
    case notShared = "not_shared"

    var words: String {
        switch self {
        case .notConnected: return "not connected"
        case .notShared: return "not shared"
        default: return rawValue
        }
    }
}

/// A Mac and its folders, in the order the service lists them.
struct RotorFSCommandMac: Equatable {
    let id: UUID
    let name: String
    /// nil while the service cannot read the paired Mac computers.
    let paired: Bool?
    let listedAt: Date?
    let folders: [RotorFSCommandFolder]
}

enum RotorFSCommandInventory {
    /// The paired Mac computers with their folder lists and saved
    /// connections, then the saved connections of Mac computers that are
    /// not paired, each under the name it remembers.
    static func macs(in status: RotorFSServiceStatus) -> [RotorFSCommandMac] {
        var macs: [RotorFSCommandMac] = []
        var placed = Set<UUID>()
        for peer in status.trustedPeers ?? [] where peer.state == .active {
            let listed = peer.catalog != nil
            var folders: [RotorFSCommandFolder] = []
            for share in peer.catalog?.shares ?? [] {
                let saved = status.connections.first {
                    $0.connection.peerTrustID == peer.id &&
                        $0.connection.remoteShareID == share.id
                }
                if let saved { placed.insert(saved.connection.id) }
                folders.append(RotorFSCommandFolder(
                    macID: peer.id, macName: peer.displayName,
                    shareID: share.id, share: share, connection: saved,
                    listed: listed))
            }
            for saved in status.connections where
                saved.connection.peerTrustID == peer.id &&
                !placed.contains(saved.connection.id) {
                placed.insert(saved.connection.id)
                folders.append(RotorFSCommandFolder(
                    macID: peer.id, macName: peer.displayName,
                    shareID: saved.connection.remoteShareID, share: nil,
                    connection: saved, listed: listed))
            }
            macs.append(RotorFSCommandMac(
                id: peer.id, name: peer.displayName, paired: true,
                listedAt: peer.catalog?.observedAt, folders: folders))
        }
        let paired: Bool? = status.trustedPeers == nil ? nil : false
        var others: [UUID: [RotorFSCommandFolder]] = [:]
        var order: [UUID] = []
        for saved in status.connections where !placed.contains(saved.connection.id) {
            let record = saved.connection
            if others[record.peerTrustID] == nil { order.append(record.peerTrustID) }
            others[record.peerTrustID, default: []].append(RotorFSCommandFolder(
                macID: record.peerTrustID, macName: record.cachedPeerName,
                shareID: record.remoteShareID, share: nil, connection: saved,
                listed: false))
        }
        for id in order {
            let folders = others[id] ?? []
            macs.append(RotorFSCommandMac(
                id: id, name: folders.first?.macName ?? "", paired: paired,
                listedAt: nil, folders: folders))
        }
        return macs
    }

    /// The folders `name` names, among `folders`, from the Mac `mac` names
    /// when it is given. An exact name wins over one that differs only in
    /// case. Empty when no folder has the name, or when `mac` names no Mac
    /// with a folder.
    static func candidates(
        _ name: String, from mac: String?, in folders: [RotorFSCommandFolder]
    ) -> [RotorFSCommandFolder] {
        let pool = mac.map { mac in
            preferringExact(folders, mac) { [$0.macName] }
        } ?? folders
        return preferringExact(pool, name) { $0.names }
    }

    /// The one folder `name` names, as `candidates` finds it. No folder,
    /// or more than one, ends the command with status 7: no folder with
    /// `unmatched` and `hint`, more than one naming the candidates and
    /// their Mac computers.
    static func match(
        _ name: String, from mac: String?, in folders: [RotorFSCommandFolder],
        unmatched: String, hint: String = "Run rotorfs list to see the folders."
    ) throws -> RotorFSCommandFolder {
        if let mac, preferringExact(folders, mac, { [$0.macName] }).isEmpty {
            throw RotorFSCommandFailure(
                exit: .noMatch,
                message: "No Mac named \u{201C}\(mac)\u{201D} has a folder for this Mac.",
                details: ["Run rotorfs list to see the paired Mac computers and their folders."])
        }
        let matches = candidates(name, from: mac, in: folders)
        switch matches.count {
        case 1:
            return matches[0]
        case 0:
            throw RotorFSCommandFailure(
                exit: .noMatch, message: unmatched, details: [hint])
        default:
            throw RotorFSCommandFailure(
                exit: .noMatch,
                message: "More than one folder is named \u{201C}\(name)\u{201D}."
                    + (mac == nil ? " Name its Mac with --from:" : ""),
                details: matches.map { "  \($0.name) from \($0.macName)" })
        }
    }

    private static func preferringExact(
        _ folders: [RotorFSCommandFolder], _ wanted: String,
        _ names: (RotorFSCommandFolder) -> [String]
    ) -> [RotorFSCommandFolder] {
        let exact = folders.filter { names($0).contains(wanted) }
        guard exact.isEmpty else { return exact }
        return folders.filter {
            names($0).contains {
                $0.caseInsensitiveCompare(wanted) == .orderedSame
            }
        }
    }
}

// MARK: JSON documents

struct RotorFSCommandListDocument: Encodable {
    let macs: [RotorFSCommandMacDocument]
}

struct RotorFSCommandMacDocument: Encodable {
    let id: UUID
    let name: String
    let paired: Bool?
    let foldersListedAt: Date?
    let folders: [RotorFSCommandFolderDocument]

    init(_ mac: RotorFSCommandMac) {
        id = mac.id
        name = mac.name
        paired = mac.paired
        foldersListedAt = mac.listedAt
        folders = mac.folders.map(RotorFSCommandFolderDocument.init)
    }
}

struct RotorFSCommandFolderDocument: Encodable {
    let name: String
    let shareID: UUID
    let connectionID: UUID?
    let state: String
    let mountPath: String?
    let access: String
    let detail: String?

    init(_ folder: RotorFSCommandFolder) {
        name = folder.name
        shareID = folder.shareID
        connectionID = folder.connection?.connection.id
        state = folder.state.rawValue
        mountPath = folder.mountPath
        access = (folder.share?.access ??
            folder.connection?.connection.cachedAccess ?? .readOnly).rawValue
        detail = RotorFSCommandRunner.nonEmpty(folder.connection?.detail)
            .map(RotorFSReportCode.display) ??
            RotorFSCommandRunner.nonEmpty(folder.share?.unavailableReason)
    }
}

struct RotorFSCommandStatusDocument: Encodable {
    struct Service: Encodable {
        let running: Bool
        let buildIdentifier: String
        let processIdentifier: Int32
    }

    let service: Service
    let connections: [RotorFSCommandConnectionDocument]
}

struct RotorFSCommandConnectionDocument: Encodable {
    let id: UUID
    let name: String
    let mac: String
    let state: String
    let mountPath: String?
    /// Whether RotorFS still waits to open the volume, which macOS cannot
    /// eject until then. Left out when the status could not be read again to
    /// tell.
    let awaitsAccess: Bool?
    let detail: String?

    init(_ folder: RotorFSCommandFolder, awaitsAccess: Bool?) {
        self.awaitsAccess = awaitsAccess
        id = folder.connection?.connection.id ?? folder.shareID
        name = folder.name
        mac = folder.macName
        state = folder.state.rawValue
        mountPath = folder.mountPath
        detail = RotorFSCommandRunner.nonEmpty(folder.connection?.detail)
            .map(RotorFSReportCode.display)
    }
}

// MARK: Paths

enum RotorFSCommandPath {
    /// A path's spelling without empty or `.` components, made from its
    /// text alone: asking the file system would make the mounted volume
    /// answer for its own mount point.
    static func normalized(_ path: String) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
        return "/" + components.joined(separator: "/")
    }
}
