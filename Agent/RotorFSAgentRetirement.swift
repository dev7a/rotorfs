import Darwin
import Foundation
import OSLog

/// The Agent as it started: the code the process runs, and where its own
/// bundle and the app around it were. The places are taken at startup
/// because the bundles may move later — a drag to the Trash moves the app —
/// and the question is always what stands now where this
/// Agent was launched from, which is what launchd will launch next.
struct RotorFSRunningAgent: Equatable, Sendable {
    let code: RotorFSCodeIdentity
    let agentBundleURL: URL
    let applicationBundleURL: URL
    /// The one place RotorFS is installed, which the app runs and registers
    /// this Agent from. launchd can still start the Agent from a copy
    /// elsewhere: at login it has started one from the Trash.
    let installedApplicationURL: URL
    /// The paths an update or an uninstall changes first: the Agent's
    /// executable and its Info.plist, which a copy rewrites, and the app
    /// itself, which a drag to the Trash moves without touching anything
    /// inside it.
    let watchedPaths: [String]

    /// This process, which runs from
    /// `RotorFS.app/Contents/Helpers/RotorFSAgent.app`.
    static func current(bundle: Bundle = .main) throws -> Self {
        let agent = bundle.bundleURL.standardizedFileURL
        let application = agent.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return RotorFSRunningAgent(
            code: try RotorFSCodeSigning.runningCodeIdentity(),
            agentBundleURL: agent, applicationBundleURL: application,
            installedApplicationURL: URL(
                fileURLWithPath: rotorFSInstalledApplicationPath,
                isDirectory: true),
            watchedPaths: [
                bundle.executableURL?.standardizedFileURL.path,
                agent.appendingPathComponent("Contents/Info.plist").path,
                application.path,
            ].compactMap { $0 })
    }
}

/// The reads the replacement decision makes of what is installed now, at
/// the places the Agent started from.
struct RotorFSAgentReplacementProbe: Sendable {
    /// Whether the app this Agent started from is no longer installed:
    /// nothing stands at its place, or what stands there is not the app at
    /// the installed place, by device and inode, so a path that reaches the
    /// installed app another way is that app. A place that cannot be read
    /// for another reason is not gone: the hash read then defers.
    var applicationIsGone: @Sendable () -> Bool
    /// The unique hash the installed Agent's signature claims, unvalidated:
    /// the steady poll's cheap question, which can only say that nothing
    /// changed.
    var installedAgentHash: @Sendable () throws -> Data
    /// The installed Agent validated against the team this one was signed
    /// by and the Agent's own signing identifier — nested code and every
    /// architecture — answering the unique hash it validated.
    var validatedAgentHash: @Sendable () throws -> Data
    /// The app around it validated against the same team.
    var validateApplication: @Sendable () throws -> Void

    /// The probe over the real bundles, pinned to the team the running
    /// code was signed by; a running build with none validates nothing.
    static func live(_ running: RotorFSRunningAgent) -> Self {
        let team = running.code.teamIdentifier
        let noTeam = RotorFSCodeSigningError.unavailable(
            "The running build has no team identifier.")
        return RotorFSAgentReplacementProbe(
            applicationIsGone: {
                var started = stat()
                var installed = stat()
                guard lstat(running.applicationBundleURL.path, &started) == 0,
                      lstat(running.installedApplicationURL.path,
                            &installed) == 0 else {
                    return errno == ENOENT || errno == ENOTDIR
                }
                return started.st_dev != installed.st_dev ||
                    started.st_ino != installed.st_ino
            },
            installedAgentHash: {
                try RotorFSCodeSigning.claimedUniqueHash(
                    at: running.agentBundleURL)
            },
            validatedAgentHash: {
                guard let team else { throw noTeam }
                return try RotorFSCodeSigning.validatedUniqueHash(
                    at: running.agentBundleURL, teamIdentifier: team,
                    signingIdentifier: rotorFSAgentSigningIdentifier,
                    checkingNestedCode: true)
            },
            validateApplication: {
                guard let team else { throw noTeam }
                _ = try RotorFSCodeSigning.validatedUniqueHash(
                    at: running.applicationBundleURL, teamIdentifier: team,
                    signingIdentifier: rotorFSAppSigningIdentifier,
                    checkingNestedCode: false)
            })
    }
}

/// What the supervisor answers when a replaced Agent asks to retire.
enum RotorFSAgentRetirementAdmission: Equatable, Sendable {
    /// Nothing was in use, and in the same step the supervisor closed
    /// itself to new runtimes and trust verbs: the Agent stops next.
    case closed
    /// Something is in use; the census says what.
    case busy(RotorFSAgentRetirementCensus)
    /// The Agent is already stopping.
    case stopping
}

/// The Agent's half of an update. Someone drags a new RotorFS.app over
/// the old one, or an update installs it; launchd keeps this `KeepAlive`
/// job running its old image, and the new app cannot use it. Every client
/// checks the process it reaches against the code now on disk: an Agent
/// whose bundle was overwritten or deleted in place fails that check and
/// the connection, and one whose bundle was moved aside, which still
/// validates where it went, passes it and fails the handshake as another
/// build. This monitor notices the replacement, waits until nothing on
/// this Mac or another is using the Agent, and retires it through the
/// orderly SIGTERM path: launchd relaunches the job from the installed
/// bundle.
///
/// "Replaced" means the Agent bundle at the place this one started from
/// validates against the startup team and the Agent's signing identifier
/// and has another unique hash, and the app around it validates against
/// the startup team. A partial or invalid candidate defers the decision.
/// A relaunched Agent runs exactly what is on disk, so it never
/// sees a difference and never retires again. A downgrade — an older
/// build of the same team over a newer one — is a replacement like any
/// other: the installed app is the one the person chose. An Agent with no
/// team identifier, an ad hoc or unsigned build, never retires.
///
/// Volumes on this Mac and sessions from other Macs keep a replaced Agent
/// for as long as they last. What the census counts besides them ends on
/// its own or through a client verb the new app cannot send to this
/// Agent, so once nothing but that has kept it for `otherGrace` the Agent
/// retires anyway, as soon as no operation's caller still waits for it,
/// and the orderly stop ends the rest as a reload or a logout would.
///
/// An app that is no longer installed is an uninstall: nothing stands
/// where it was, because it was moved to the Trash, emptied from it or
/// deleted, or this Agent started from a copy that is not the installed
/// app, as launchd did from the Trash at login. Unless the installed app
/// stands there again within `uninstallGrace`, the Agent stops sharing at
/// once, whatever is in use, through the same orderly stop, and exits.
/// Whatever comes back within the grace is decided as above: the same
/// build keeps the Agent, and another one replaces it. An Agent that
/// starts from a copy that is not installed never starts sharing.
///
/// The decisions are made by `check()`, on the monitor's queue in the
/// Agent and on a test's own thread in the tests; the queue also owns the
/// timer and the file watches that call it.
final class RotorFSAgentRetirementMonitor: @unchecked Sendable {
    enum Phase: Equatable, Sendable {
        /// No team identifier: the feature is off.
        case disabled
        /// The installed Agent is this one.
        case watching
        /// Something changed and does not validate yet.
        case deferred
        /// The app is not installed, for less than the grace.
        case missing
        /// Replaced, and waiting for what the census counts to end.
        case waiting(RotorFSAgentRetirementCensus)
        case retired
        /// The app stayed gone: the Agent stops sharing and exits.
        case uninstalled
    }

    /// The backstop for a replacement no file event reported, such as a
    /// bundle moved aside and a new one put in its place.
    static let steadyInterval: TimeInterval = 15
    /// A candidate that does not validate yet is asked again after this,
    /// then after twice as long each time, up to the steady interval.
    static let firstDeferral: TimeInterval = 1
    /// How often a replaced Agent counts what keeps it, between the
    /// supervisor's and the mount table's own reports.
    static let idleInterval: TimeInterval = 5
    /// A file event is read once the copy that caused it has had a moment.
    static let settleDelay: TimeInterval = 1
    /// Reports that arrive together are counted once.
    static let coalescingDelay: TimeInterval = 0.2
    /// How long the census may hold a replaced Agent with nothing but what
    /// it counts as other: no volume here and no session from another
    /// Mac. Longer than the longest operation it waits for that ends on
    /// its own — a trust exchange waiting for the person at the other Mac,
    /// which the supervisor bounds at 330 s — so only a state that a
    /// client verb or a share restart would have cleared outlasts it: a
    /// share whose sessions the Agent cannot vouch for, a pause an
    /// ambiguous access change left, a share server that never confirmed
    /// its stop, an unreadable mount table.
    static let otherGrace: TimeInterval = 6 * 60
    /// How long the app may be missing before the Agent takes it for an
    /// uninstall. An update leaves the place empty for
    /// milliseconds: a Finder Replace from the disk image deletes the old
    /// app and creates the new one's folder 4.4 ms later, which then fills
    /// in place and defers as any partial copy does, and
    /// `script/install_release.sh` renames the new app in 4 ms after the
    /// old one steps aside.
    static let uninstallGrace: TimeInterval = 10
    /// How often the Agent looks while the app is missing.
    static let missingInterval: TimeInterval = 1
    /// The status a deferral logs when the running build has no team to
    /// validate against, and when the installed Agent changed while it was
    /// validated: no code-signing read failed, so no Security status says
    /// why. Positive, where every Security status is negative.
    static let noTeamStatus = 1
    static let changedWhileValidatedStatus = 2

    private let running: RotorFSRunningAgent
    private let probe: RotorFSAgentReplacementProbe
    private let closeIfIdle:
        @Sendable (_ ignoringOther: Bool) -> RotorFSAgentRetirementAdmission
    private let publish: @Sendable (RotorFSAgentRetirementCensus?) -> Void
    private let retire: @Sendable () -> Void
    private let uptime: @Sendable () -> TimeInterval
    private let queue = DispatchQueue(
        label: "com.dev7a.RotorFS.agent.retirement", qos: .utility)

    private(set) var phase: Phase
    /// The installed hash last proved a valid replacement; nil until one
    /// is, and again after any file event, so a change is validated anew.
    private var validatedHash: Data?
    /// The watched files as they were when `validatedHash` was proved. The
    /// hash is believed again only while the same files stand at those
    /// paths: a bundle moved aside and another copied in its place sends
    /// no event to the files watched in it, and the copy's claimed hash is
    /// readable before the rest of it has arrived.
    private var validatedFiles: [FileIdentity?] = []
    /// When the census first held the Agent with nothing but what it
    /// counts as other, on the `uptime` clock; nil while anything else
    /// holds it or it is not waiting.
    private var otherOnlySince: TimeInterval?
    /// When a look first found the app missing, on the `uptime` clock; nil
    /// once it stands there again.
    private var missingSince: TimeInterval?
    /// Set by `sharesAtStartup()` when the Agent did not activate.
    private var startedWithoutSharing = false
    private var deferral = RotorFSAgentRetirementMonitor.firstDeferral
    private var timer: DispatchSourceTimer?
    private var watches: [String: Watch] = [:]
    private var recheckScheduled = false
#if ROTORFS_SERVICE_TESTING
    /// Test seams: `fileChangeTestObserver` runs on the monitor's queue as
    /// a watch reports a change, `lookTestObserver` after a look has armed
    /// the watches for the next change, and `deferralTestObserver` is
    /// given the status and reason of each deferral the log reports. A
    /// test sets them on its own thread.
    var fileChangeTestObserver: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { fileChangeTestObserverValue } }
        set { testSeamLock.withLock { fileChangeTestObserverValue = newValue } }
    }
    var lookTestObserver: (@Sendable () -> Void)? {
        get { testSeamLock.withLock { lookTestObserverValue } }
        set { testSeamLock.withLock { lookTestObserverValue = newValue } }
    }
    var deferralTestObserver: (@Sendable (Int, String) -> Void)? {
        get { testSeamLock.withLock { deferralTestObserverValue } }
        set { testSeamLock.withLock { deferralTestObserverValue = newValue } }
    }
    private let testSeamLock = NSLock()
    private var fileChangeTestObserverValue: (@Sendable () -> Void)?
    private var lookTestObserverValue: (@Sendable () -> Void)?
    private var deferralTestObserverValue: (@Sendable (Int, String) -> Void)?
#endif

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Watch {
        let source: DispatchSourceFileSystemObject
        let file: FileIdentity
    }

    /// `closeIfIdle` is the supervisor's census and fence, asked to ignore
    /// what it counts as other once that alone has outlasted `otherGrace`;
    /// `publish` writes the census into the App's marker, or removes the
    /// marker for nil; `retire` starts the orderly stop, for a replaced
    /// Agent with nothing in use or an uninstalled one; `uptime` is a
    /// clock that only moves forward.
    init(
        running: RotorFSRunningAgent,
        probe: RotorFSAgentReplacementProbe,
        closeIfIdle: @escaping @Sendable (_ ignoringOther: Bool)
            -> RotorFSAgentRetirementAdmission,
        publish: @escaping @Sendable (RotorFSAgentRetirementCensus?) -> Void,
        retire: @escaping @Sendable () -> Void,
        uptime: @escaping @Sendable () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }
    ) {
        self.running = running
        self.probe = probe
        self.closeIfIdle = closeIfIdle
        self.publish = publish
        self.retire = retire
        self.uptime = uptime
        phase = running.code.teamIdentifier == nil ? .disabled : .watching
    }

    /// Nothing on the queue holds the monitor once it is let go, so its
    /// timer and file watches end with it.
    deinit { stopWatching() }

    /// The marker as `publish` writes it: the census under this process's
    /// identifier, this boot's session and the clock's time, or no marker
    /// for nil. A marker that cannot be written costs the App its hint and
    /// nothing else.
    static func marker(
        at url: URL?, processIdentifier: pid_t = getpid(),
        bootSession: String? = RotorFSServiceUpdateMarker.currentBootSession(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> @Sendable (RotorFSAgentRetirementCensus?) -> Void {
        { census in
            guard let url else { return }
            guard let census else {
                RotorFSServiceUpdateMarker.removeIfOwned(
                    at: url, by: processIdentifier)
                return
            }
            do {
                try RotorFSServiceUpdateMarker.write(
                    RotorFSServiceUpdateMarker(
                        pid: processIdentifier, census: census,
                        updatedAt: now(), bootSession: bootSession),
                    to: url)
            } catch {
                RotorFSLog.agent.error(
                    "RotorFS could not write the update marker: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    // MARK: - Decisions

    /// Whether the Agent may share at all, asked once before `start()`: an
    /// Agent that starts from a copy that is not installed, as launchd did
    /// from the Trash at login, shares nothing and stops after the grace.
    /// One with no team shares as it always has. The answer is kept: an
    /// Agent that did not share and then finds the installed app in place
    /// exits rather than going on without sharing.
    func sharesAtStartup() -> Bool {
        let shares = phase == .disabled || !probe.applicationIsGone()
        startedWithoutSharing = !shares
        return shares
    }

    /// One look: what is installed, and when the Agent should look again,
    /// or nil once it never will.
    @discardableResult
    func check() -> TimeInterval? {
        switch phase {
        case .disabled, .retired, .uninstalled: return nil
        case .watching, .deferred, .missing, .waiting: break
        }
        let found = replacement()
        if found != .missing { missingSince = nil }
        switch found {
        case .missing:
            let now = uptime()
            if missingSince == nil {
                RotorFSLog.agent.notice(
                    "The RotorFS.app this background service started from is not installed; it stops sharing in \(Int(Self.uninstallGrace), privacy: .public) s unless the app comes back")
                if case .waiting = phase { publish(nil) }
                missingSince = now
            }
            phase = .missing
            deferral = Self.firstDeferral
            otherOnlySince = nil
            let gone = now - (missingSince ?? now)
            guard gone >= Self.uninstallGrace else {
                return min(Self.missingInterval, Self.uninstallGrace - gone)
            }
            RotorFSLog.agent.notice(
                "RotorFS.app stayed uninstalled for \(Int(Self.uninstallGrace), privacy: .public) s; this background service stops sharing and exits")
            phase = .uninstalled
            retire()
            return nil
        case .current:
            // Back before the first look or after a partial copy, but this
            // Agent never activated: launchd starts it afresh from the app.
            if startedWithoutSharing {
                RotorFSLog.agent.notice(
                    "The installed RotorFS.app is in place again; this background service, which started without sharing, exits so launchd starts it from the app")
                phase = .retired
                retire()
                return nil
            }
            if phase != .watching {
                RotorFSLog.agent.notice(
                    "The installed RotorFS app is this background service's build again; it keeps running")
                if case .waiting = phase { publish(nil) }
            }
            phase = .watching
            deferral = Self.firstDeferral
            otherOnlySince = nil
            return Self.steadyInterval
        case .deferred(let status, let reason):
            if phase != .deferred {
                RotorFSLog.agent.notice(
                    "RotorFS.app changed on disk and does not validate yet; looking again shortly: status \(status, privacy: .public) \(reason, privacy: .private)")
#if ROTORFS_SERVICE_TESTING
                deferralTestObserver?(status, reason)
#endif
                if case .waiting = phase { publish(nil) }
            }
            phase = .deferred
            otherOnlySince = nil
            let delay = deferral
            deferral = min(deferral * 2, Self.steadyInterval)
            return delay
        case .replaced:
            deferral = Self.firstDeferral
            let now = uptime()
            let otherOutlasted = otherOnlySince.map {
                now - $0 >= Self.otherGrace
            } ?? false
            switch closeIfIdle(otherOutlasted) {
            case .closed:
                if otherOutlasted, case .waiting(let census) = phase {
                    RotorFSLog.agent.notice(
                        "RotorFS.app was replaced and only \(census.other, privacy: .public) other things in use have held this background service for \(Int(Self.otherGrace), privacy: .public) s; retiring so launchd relaunches the installed build")
                } else {
                    RotorFSLog.agent.notice(
                        "RotorFS.app was replaced and nothing is in use; retiring so launchd relaunches the installed build")
                }
                // The App says the update is finishing while the orderly
                // stop runs; the stop takes the marker with it.
                publish(RotorFSAgentRetirementCensus())
                phase = .retired
                retire()
                return nil
            case .busy(let census):
                if census.localVolumes == 0, census.inboundSessions == 0 {
                    if otherOnlySince == nil { otherOnlySince = now }
                } else {
                    otherOnlySince = nil
                }
                if phase != .waiting(census) {
                    RotorFSLog.agent.notice(
                        "RotorFS.app was replaced; retiring once nothing is in use: \(census.localVolumes, privacy: .public) local volumes, \(census.inboundSessions, privacy: .public) sessions from other Macs, \(census.other, privacy: .public) other")
                    publish(census)
                }
                phase = .waiting(census)
                return Self.idleInterval
            case .stopping:
                phase = .retired
                return nil
            }
        }
    }

    private enum Replacement: Equatable {
        case current
        case replaced
        /// Not yet, with the status the log shows public, a failed
        /// read's error code (a code-signing read's Security status) or
        /// one of the fixed statuses above, and the reason it keeps
        /// private.
        case deferred(status: Int, reason: String)
        case missing
    }

    private func replacement() -> Replacement {
        if probe.applicationIsGone() {
            validatedHash = nil
            return .missing
        }
        // Read before the hash, so a file swapped while it is read is
        // another file at the next look, and validated again.
        let files = watchedFiles()
        let installed: Data
        do {
            installed = try probe.installedAgentHash()
        } catch {
            validatedHash = nil
            return .deferred(
                status: (error as NSError).code,
                reason: error.localizedDescription)
        }
        if installed == running.code.uniqueHash {
            validatedHash = nil
            return .current
        }
        if installed == validatedHash, files == validatedFiles {
            return .replaced
        }
        guard let team = running.code.teamIdentifier else {
            return .deferred(
                status: Self.noTeamStatus,
                reason: "The running build has no team identifier.")
        }
        do {
            guard try probe.validatedAgentHash() == installed else {
                validatedHash = nil
                return .deferred(
                    status: Self.changedWhileValidatedStatus,
                    reason: "The installed background service changed while it was validated.")
            }
            try probe.validateApplication()
        } catch {
            validatedHash = nil
            return .deferred(
                status: (error as NSError).code,
                reason: error.localizedDescription)
        }
        validatedHash = installed
        validatedFiles = files
        RotorFSLog.agent.notice(
            "RotorFS.app was replaced with another build signed by team \(team, privacy: .private); the background service retires once nothing is in use")
        return .replaced
    }

    /// The device and inode at each watched path, nil for a path with no
    /// file.
    private func watchedFiles() -> [FileIdentity?] {
        running.watchedPaths.map { path in
            var information = stat()
            guard stat(path, &information) == 0 else { return nil }
            return FileIdentity(
                device: information.st_dev, inode: information.st_ino)
        }
    }

    /// A watched file changed: whatever was validated is asked again,
    /// after the settle delay, with the deferral starting over. Nil once
    /// the monitor has nothing more to decide.
    func noteFileChange() -> TimeInterval? {
        switch phase {
        case .disabled, .retired, .uninstalled: return nil
        case .watching, .deferred, .missing, .waiting: break
        }
        validatedHash = nil
        deferral = Self.firstDeferral
        return Self.settleDelay
    }

    // MARK: - Scheduling

    /// Starts watching, and makes the first look now. The watches are armed
    /// before that look, so a change made while it reads is reported too.
    func start() {
        queue.async { [self] in
            guard phase != .disabled else {
                RotorFSLog.agent.notice(
                    "This background service has no team identifier, so it does not retire after an update")
                return
            }
            armWatches()
            runCheck()
        }
    }

    /// Something a waiting Agent counts may have ended: a session, a
    /// runtime, a mount. Only a waiting Agent looks, and reports that
    /// arrive together are counted once.
    func inputsChanged() {
        queue.async { [self] in
            guard case .waiting = phase, !recheckScheduled else { return }
            recheckScheduled = true
            queue.asyncAfter(deadline: .now() + Self.coalescingDelay) {
                [self] in
                recheckScheduled = false
                guard case .waiting = phase else { return }
                runCheck()
            }
        }
    }

    private func runCheck() {
        let next = check()
        guard let next else {
            stopWatching()
            return
        }
        schedule(after: next)
        armWatches()
#if ROTORFS_SERVICE_TESTING
        lookTestObserver?()
#endif
    }

    private func schedule(after interval: TimeInterval) {
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.runCheck() }
            timer.schedule(deadline: .now() + interval)
            timer.resume()
            self.timer = timer
        } else {
            timer?.schedule(deadline: .now() + interval)
        }
    }

    private func fileChanged() {
#if ROTORFS_SERVICE_TESTING
        fileChangeTestObserver?()
#endif
        guard let delay = noteFileChange() else { return }
        schedule(after: delay)
    }

    /// A vnode source on each watched file reports the first change to it.
    /// It is read as a change and the source is dropped, so the next look
    /// opens whatever file stands at the path then: the replaced file, not
    /// the one renamed away. A path that now names another file than the
    /// one watched — a bundle moved aside and another put in its place
    /// without the watched file being touched — is a change too.
    private func armWatches() {
        var changed = false
        for path in running.watchedPaths {
            var current = stat()
            let exists = stat(path, &current) == 0
            if let watch = watches[path] {
                if exists, current.st_dev == watch.file.device,
                   current.st_ino == watch.file.inode { continue }
                watch.source.cancel()
                watches[path] = nil
                changed = true
            }
            guard exists else { continue }
            let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0 else {
                close(descriptor)
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.delete, .rename, .write, .attrib, .revoke],
                queue: queue)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source, let watch = self.watches[path],
                      watch.source === source else { return }
                watch.source.cancel()
                self.watches[path] = nil
                self.fileChanged()
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            watches[path] = Watch(
                source: source,
                file: FileIdentity(
                    device: opened.st_dev, inode: opened.st_ino))
        }
        if changed { fileChanged() }
    }

    private func stopWatching() {
        timer?.cancel()
        timer = nil
        for watch in watches.values { watch.source.cancel() }
        watches.removeAll()
    }
}
