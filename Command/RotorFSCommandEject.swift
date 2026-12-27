import DiskArbitration
import Foundation

/// One record of the kernel's mount table, as `getmntinfo` gives it.
struct RotorFSCommandMountRecord: Equatable {
    let source: String
    let fileSystemType: String
    let mountPoint: String
}

protocol RotorFSCommandMountTableReading {
    func records() throws -> [RotorFSCommandMountRecord]
}

/// A process that has files open on a volume.
struct RotorFSCommandHolder: Equatable {
    let processIdentifier: pid_t
    let name: String
}

/// Sendable, since the check runs on a thread of its own.
protocol RotorFSCommandProcessListing: Sendable {
    /// The processes this user can see that have a file, a working folder
    /// or a mapped file open on the volume mounted at `mountPoint`.
    func holders(of mountPoint: String) throws -> [RotorFSCommandHolder]
}

/// Runs work that can wait in the kernel without a limit, such as the
/// open-file check, and waits for it until a deadline.
protocol RotorFSCommandBoundedWaiting {
    /// What `work` returns, or nil when it has not returned by `deadline`,
    /// a reading of the command's clock. Work that is still running then
    /// ends with the process.
    func result<Value: Sendable>(
        by deadline: UInt64, of work: @escaping @Sendable () -> Value
    ) -> Value?
}

/// What Disk Arbitration did with an unmount request.
enum RotorFSCommandUnmountOutcome: Equatable {
    case unmounted
    /// A dissenter's status, and its text where it has one.
    case dissented(status: Int32, text: String?)
    /// No disk for the path: another unmount may have hidden the mount.
    case diskUnavailable
    /// The disk at the path is not a volume of this file system there.
    case notThisVolume
    case timedOut
    case sessionUnavailable
}

protocol RotorFSCommandUnmounting {
    func unmount(
        mountPoint: String, force: Bool, timeoutSeconds: UInt64
    ) -> RotorFSCommandUnmountOutcome
}

/// What a dissenter's status means for the command.
enum RotorFSCommandUnmountDissent: Equatable {
    case busy
    /// The volume is not this user's, and macOS could not ask for an
    /// administrator: a standard account over SSH.
    case notPermitted
    /// Disk Arbitration has no mounted volume there: it is gone, or another
    /// unmount has hidden it.
    case notFound
    case other

    init(status: Int32) {
        switch Int(status) {
        case kDAReturnBusy: self = .busy
        case kDAReturnNotPrivileged, kDAReturnNotPermitted: self = .notPermitted
        case kDAReturnNotFound, kDAReturnNotMounted: self = .notFound
        default: self = .other
        }
    }
}

/// Which mount of the kernel's table is a connection's volume.
enum RotorFSCommandMountMatch: Equatable {
    case absent
    case mounted(String)
    case ambiguous(Int)

    static let fileSystemTypes: Set<String> = ["rotorfs"]
    static let scheme = "rotorfs"

    /// The connection a record's volume belongs to: a record of this file
    /// system whose source is `rotorfs://connection/<UUID>`. Both have to
    /// hold, so no other volume is ever taken for a connection's.
    static func connectionID(of record: RotorFSCommandMountRecord) -> UUID? {
        guard fileSystemTypes.contains(record.fileSystemType),
              let url = URL(string: record.source),
              url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == "connection" else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 1 else { return nil }
        return UUID(uuidString: components[0])
    }

    /// This user's broker folder: `<home>/Library/Group
    /// Containers/<team>.com.dev7a.RotorFS.ipc/b/`, the App Group folder in
    /// which the background service's credential brokers bind the sockets
    /// its volumes are mounted with.
    static func brokerRoot(home: String, teamIdentifier: String) -> String {
        let base = RotorFSCommandPath.normalized(home)
        return (base == "/" ? "" : base) + "/Library/Group Containers/"
            + "\(teamIdentifier).\(rotorFSApplicationGroupSuffix)/b/"
    }

    /// Whether `record` is a volume of this user's: a record of this file
    /// system whose source names, as its `brokerSocket`, an absolute path
    /// in `brokerRoot`. Every user's mounts are in the kernel's table, and
    /// a record that names no socket is taken as another user's. The path
    /// is read from its text alone, so nothing asks a volume about it, and
    /// a path with a `..` component is refused rather than resolved.
    static func isThisUsers(
        _ record: RotorFSCommandMountRecord, brokerRoot: String
    ) -> Bool {
        guard connectionID(of: record) != nil,
              let url = URL(string: record.source),
              let socket = URLComponents(
                url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "brokerSocket" })?.value,
              socket.hasPrefix("/"),
              !socket.split(separator: "/").contains("..") else { return false }
        return RotorFSCommandPath.normalized(socket).hasPrefix(brokerRoot)
    }

    /// The one volume of the connection `id` in `records`.
    static func volume(
        of id: UUID, in records: [RotorFSCommandMountRecord]
    ) -> Self {
        let matches = records.filter { connectionID(of: $0) == id }
        switch matches.count {
        case 0: return .absent
        case 1: return .mounted(matches[0].mountPoint)
        default: return .ambiguous(matches.count)
        }
    }
}

extension RotorFSCommandRunner {
    /// Ejects a connection's volume. The mount point comes from the
    /// kernel's record of that connection, never from the command line, a
    /// volume with files open is left mounted unless `force`, and the
    /// kernel's mount table and the service's status are then read until
    /// neither shows the volume. `timeoutSeconds` bounds the open-file
    /// check and the unmount together.
    func eject(
        target: String, from mac: String?, force: Bool, timeoutSeconds: UInt64
    ) throws {
        let status = try currentStatus()
        guard let root = brokerRoot() else {
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "rotorfs could not find this user’s home folder, so it cannot tell this user’s volumes from another user’s.")
        }
        let records = try ownMountRecords(in: root)
        let saved = try ejectTarget(target, from: mac, status: status, records: records)
        let id = saved.connection.id
        let name = saved.connection.cachedShareName
        let mountPoint: String
        switch RotorFSCommandMountMatch.volume(of: id, in: records) {
        case .absent:
            throw Self.notMounted(name)
        case .ambiguous(let count):
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "\(count) volumes claim the connection of \u{201C}\(name)\u{201D}, so rotorfs ejects neither.")
        case .mounted(let point):
            mountPoint = point
        }
        // An unmount waits for an open in progress, even a forced one: the
        // volume leaves the mount table and its connection stops, but it is
        // not gone, and the folder cannot connect again. The open-file check
        // below cannot see such an open, so the service is asked.
        guard try volumesAwaitingAccess(
            among: status.connections.filter { $0.connection.id == id }
        ).isEmpty else {
            throw RotorFSCommandFailure(
                exit: .busy,
                message: "\u{201C}\(name)\u{201D} can\u{2019}t be ejected yet: RotorFS is still waiting to open it for read-ahead.",
                details: [
                    Self.awaitedAccess,
                    "Answer the prompt at the screen or through Screen Sharing, then eject the folder again."
                        + (force ? " --force can\u{2019}t eject it before that." : ""),
                ])
        }
        // A volume macOS fails to unmount because it is busy can stop
        // working for good, so a busy one is not tried. The check reads the
        // open files of every process this user can see, and a file system
        // that does not answer holds it, so it gets the eject's time and no
        // more.
        let deadline = clock.nowNanoseconds + timeoutSeconds * 1_000_000_000
        let check = waiter.result(by: deadline) { [processes] in
            Result { try processes.holders(of: mountPoint) }
        }
        let holders: [RotorFSCommandHolder]
        switch check {
        case .success(let found)?:
            holders = found
        case .failure(let error)?:
            guard force else {
                throw RotorFSCommandFailure(
                    exit: .failure,
                    message: "rotorfs could not check which processes have files open on \(mountPoint): \(error.localizedDescription)",
                    details: ["Add --force to eject it without the check."])
            }
            holders = []
            output.message(
                "Could not check which processes have files open on \(mountPoint). Ejecting it anyway.")
        case nil:
            guard force else {
                throw RotorFSCommandFailure(
                    exit: .timedOut,
                    message: "rotorfs could not check which processes have files open on \(mountPoint) in \(Self.seconds(timeoutSeconds)).",
                    details: ["Add --force to eject it without the check."])
            }
            holders = []
            output.message(
                "Could not check which processes have files open on \(mountPoint). Ejecting it anyway.")
        }
        // The check lists the processes of whatever volume is at the mount
        // point. The kernel's table, read again without waiting on any file
        // system, shows whether that is still this connection's volume.
        guard RotorFSCommandMountMatch.volume(
            of: id, in: try ownMountRecords(in: root)) == .mounted(mountPoint) else {
            throw Self.notMounted(name)
        }
        if !holders.isEmpty {
            guard force else {
                throw RotorFSCommandFailure(
                    exit: .busy,
                    message: "\u{201C}\(name)\u{201D} is in use. These processes have files open on \(mountPoint):",
                    details: Self.lines(holders) + [
                        "Quit them, or add --force to eject the volume anyway.",
                    ])
            }
            output.message("These processes lose the files they have open on \(mountPoint):")
            Self.lines(holders).forEach(output.message)
        }
        output.message("Ejecting \u{201C}\(name)\u{201D}\u{2026}")
        let unmountSeconds = secondsLeft(until: deadline)
        switch unmounter.unmount(
            mountPoint: mountPoint, force: force, timeoutSeconds: unmountSeconds) {
        case .unmounted:
            try confirmEject(id, name: name, root: root, unmounted: true)
        case .dissented(let status, let text):
            RotorFSLog.interruption.error(
                "The command's unmount was refused: status \(status, privacy: .public)")
            switch RotorFSCommandUnmountDissent(status: status) {
            case .busy:
                // The list is only a hint, so it gets a second at least.
                let now = waiter.result(
                    by: max(deadline, clock.nowNanoseconds + 1_000_000_000)
                ) { [processes] in
                    (try? processes.holders(of: mountPoint)) ?? []
                } ?? []
                throw RotorFSCommandFailure(
                    exit: .busy,
                    message: "macOS says \u{201C}\(name)\u{201D} is in use.",
                    details: now.isEmpty ? [] :
                        ["These processes have files open on \(mountPoint):"]
                        + Self.lines(now))
            case .notPermitted:
                throw RotorFSCommandFailure(
                    exit: .notPermitted,
                    message: "macOS refused to eject \u{201C}\(name)\u{201D}.",
                    details: [
                        "Ejecting a volume over SSH needs an administrator account.",
                    ])
            case .notFound:
                output.message(
                    "macOS does not find the volume: it is ejected, or another eject is under way.")
                try confirmEject(id, name: name, root: root, unmounted: false)
            case .other:
                let hex = String(UInt32(bitPattern: status), radix: 16)
                throw RotorFSCommandFailure(
                    exit: .failure,
                    message: "macOS could not eject \u{201C}\(name)\u{201D} (0x\(hex))"
                        + (text.flatMap(RotorFSCommandRunner.nonEmpty)
                            .map { ": \($0)" } ?? "."))
            }
        case .diskUnavailable:
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "macOS does not recognize the volume at \(mountPoint) right now.",
                details: [
                    "Another eject may be under way. Check again in a moment.",
                ])
        case .notThisVolume:
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "The disk macOS has at \(mountPoint) is not the volume of \u{201C}\(name)\u{201D}, so rotorfs leaves it alone.")
        case .timedOut:
            throw RotorFSCommandFailure(
                exit: .timedOut,
                message: "macOS did not finish ejecting \u{201C}\(name)\u{201D} in \(Self.seconds(unmountSeconds)).",
                details: ["The eject may still finish."])
        case .sessionUnavailable:
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "rotorfs could not reach Disk Arbitration to eject the volume.")
        }
    }

    /// The saved connection the command line names: by its folder's name,
    /// from the Mac `--from` names, or by a path its volume is mounted at.
    private func ejectTarget(
        _ target: String, from mac: String?, status: RotorFSServiceStatus,
        records: [RotorFSCommandMountRecord]
    ) throws -> RotorFSServiceConnectionStatus {
        let connected = RotorFSCommandInventory.macs(in: status)
            .flatMap(\.folders).filter { $0.connection != nil }
        guard target.hasPrefix("/") else {
            let folder = try RotorFSCommandInventory.match(
                target, from: mac, in: connected,
                unmatched: "No saved connection is named \u{201C}\(target)\u{201D}.")
            guard let saved = folder.connection else {
                throw RotorFSCommandFailure(
                    exit: .noMatch,
                    message: "No saved connection is named \u{201C}\(target)\u{201D}.")
            }
            return saved
        }
        // The kernel's record at the path names its connection; the path
        // the service last saw is the answer only where no record does.
        let path = RotorFSCommandPath.normalized(target)
        let named = Set(records.filter {
            RotorFSCommandPath.normalized($0.mountPoint) == path
        }.compactMap(RotorFSCommandMountMatch.connectionID))
        let byKernel = connected.filter {
            $0.connection.map { named.contains($0.connection.id) } == true
        }
        var matches = byKernel.isEmpty ? connected.filter {
            $0.connection.map {
                !$0.connection.mountPath.isEmpty &&
                    RotorFSCommandPath.normalized($0.connection.mountPath) == path
            } == true
        } : byKernel
        if let mac {
            matches = matches.filter {
                $0.macName.caseInsensitiveCompare(mac) == .orderedSame
            }
        }
        guard matches.count == 1, let saved = matches[0].connection else {
            throw RotorFSCommandFailure(
                exit: .noMatch,
                message: matches.isEmpty
                    ? "No RotorFS volume of this Mac is mounted at \(path)."
                    : "More than one saved connection names \(path).",
                details: matches.map { "  \($0.name) from \($0.macName)" })
        }
        return saved
    }

    /// The kernel's mount table, read without waiting on any file system,
    /// with this user's volumes alone: another user's volume is never the
    /// one ejected, and never makes a match ambiguous.
    private func ownMountRecords(
        in root: String
    ) throws -> [RotorFSCommandMountRecord] {
        do {
            return try mountTable.records().filter {
                RotorFSCommandMountMatch.isThisUsers($0, brokerRoot: root)
            }
        } catch {
            throw RotorFSCommandFailure(
                exit: .failure,
                message: "RotorFS could not read the mount table: \(error.localizedDescription)")
        }
    }

    /// Reads the kernel's mount table and the service's status once a
    /// second, for a few seconds at most, until the volume is gone from
    /// both, after Disk Arbitration unmounted it: "Ejected" is printed only
    /// once the table holds no record of the connection, and a record still
    /// there when the time runs out ends the command with status 1. Where
    /// Disk Arbitration found no volume (`unmounted` false), the stricter
    /// `confirmEjectNotFound` decides.
    private func confirmEject(
        _ id: UUID, name: String, root: String, unmounted: Bool
    ) throws {
        guard unmounted else {
            return try confirmEjectNotFound(id, name: name, root: root)
        }
        let deadline = clock.nowNanoseconds +
            Self.ejectConfirmationSeconds * 1_000_000_000
        while true {
            let kernelMounted = kernelHolds(id, root: root)
            let serviceMounted = serviceHolds(id, by: deadline)
            let timeIsUp = clock.nowNanoseconds >= deadline
            switch (kernelMounted, serviceMounted) {
            case (true?, _):
                guard !timeIsUp else {
                    throw RotorFSCommandFailure(
                        exit: .failure,
                        message: "\u{201C}\(name)\u{201D} is mounted again.")
                }
            case (false?, false?):
                output.message("Ejected \u{201C}\(name)\u{201D}.")
                return
            case (_, false?), (_, nil):
                // Disk Arbitration unmounted it, and nothing says otherwise.
                output.message("macOS ejected \u{201C}\(name)\u{201D}.")
                return
            case (_, true?):
                guard !timeIsUp else {
                    output.message(
                        "macOS ejected \u{201C}\(name)\u{201D}, and the background service has not seen it yet.")
                    return
                }
            }
            clock.pause()
        }
    }

    /// The confirmation after Disk Arbitration found no volume to unmount.
    /// A volume leaves the kernel's table while another process tries to
    /// unmount it and comes back when that attempt fails, so one read
    /// without it proves nothing: the table must be readable and hold no
    /// record of the connection at every read for the whole time.
    private func confirmEjectNotFound(
        _ id: UUID, name: String, root: String
    ) throws {
        let deadline = clock.nowNanoseconds +
            Self.ejectConfirmationSeconds * 1_000_000_000
        while true {
            switch kernelHolds(id, root: root) {
            case true?:
                throw RotorFSCommandFailure(
                    exit: .failure,
                    message: "\u{201C}\(name)\u{201D} is still mounted; another eject may be under way.")
            case nil:
                throw RotorFSCommandFailure(
                    exit: .failure,
                    message: "The mount table could not be read, so rotorfs cannot tell whether \u{201C}\(name)\u{201D} is ejected.")
            case false?:
                break
            }
            if clock.nowNanoseconds >= deadline {
                switch serviceHolds(id, by: deadline) {
                case false?:
                    output.message("Ejected \u{201C}\(name)\u{201D}.")
                case true?:
                    output.message(
                        "macOS ejected \u{201C}\(name)\u{201D}, and the background service has not seen it yet.")
                case nil:
                    output.message("macOS ejected \u{201C}\(name)\u{201D}.")
                }
                return
            }
            clock.pause()
        }
    }

    /// Whether the kernel's table holds a volume of the connection `id`,
    /// or nil where the table cannot be read.
    private func kernelHolds(_ id: UUID, root: String) -> Bool? {
        (try? ownMountRecords(in: root)).map {
            RotorFSCommandMountMatch.volume(of: id, in: $0) != .absent
        }
    }

    /// Whether the service counts the connection `id` as mounted, or nil
    /// where its status cannot be read. The read waits until `deadline`,
    /// one second at least, so the confirmation keeps to its time.
    private func serviceHolds(_ id: UUID, by deadline: UInt64) -> Bool? {
        (try? currentStatus(seconds: min(
            RotorFSCommandServiceClient.requestSeconds,
            secondsLeft(until: deadline)))).map { status in
            status.connections.first {
                $0.connection.id == id
            }?.connection.mounted == true
        }
    }

    /// The whole seconds left until `deadline`, and one at least.
    private func secondsLeft(until deadline: UInt64) -> UInt64 {
        let now = clock.nowNanoseconds
        guard deadline > now else { return 1 }
        return max(1, (deadline - now + 999_999_999) / 1_000_000_000)
    }

    /// "1 second" or "N seconds".
    private static func seconds(_ count: UInt64) -> String {
        count == 1 ? "1 second" : "\(count) seconds"
    }

    private static func notMounted(_ name: String) -> RotorFSCommandFailure {
        RotorFSCommandFailure(
            exit: .failure,
            message: "\u{201C}\(name)\u{201D} is not mounted.")
    }

    private static func lines(_ holders: [RotorFSCommandHolder]) -> [String] {
        holders.map { "  \($0.name) (\($0.processIdentifier))" }
    }
}

// MARK: The system

/// The kernel's mount table, read without waiting on any file system.
struct RotorFSCommandKernelMountTable: RotorFSCommandMountTableReading {
    func records() throws -> [RotorFSCommandMountRecord] {
        var fileSystems: UnsafeMutablePointer<statfs>?
        errno = 0
        let count = getmntinfo_r_np(&fileSystems, MNT_NOWAIT)
        let failure = errno
        defer { if let fileSystems { free(fileSystems) } }
        guard count > 0, let fileSystems else {
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        return (0..<Int(count)).map { index in
            let entry = fileSystems[index]
            return RotorFSCommandMountRecord(
                source: Self.string(entry.f_mntfromname),
                fileSystemType: Self.string(entry.f_fstypename),
                mountPoint: Self.string(entry.f_mntonname))
        }
    }

    private static func string<Characters>(_ characters: Characters) -> String {
        withUnsafeBytes(of: characters) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// The processes with files open on a volume, as libproc finds them, this
/// command among them when it holds the volume. Its working folder is the
/// root folder, so only a descriptor it inherited can hold one, such as
/// output redirected to a file on the volume.
struct RotorFSCommandProcessLister: RotorFSCommandProcessListing {
    func holders(of mountPoint: String) throws -> [RotorFSCommandHolder] {
        let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME) |
            UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        var capacity = 1_024
        while true {
            var identifiers = [pid_t](repeating: 0, count: capacity)
            let bytes = identifiers.withUnsafeMutableBytes { buffer in
                proc_listpidspath(
                    UInt32(PROC_ALL_PIDS), 0, mountPoint, flags,
                    buffer.baseAddress, Int32(buffer.count))
            }
            guard bytes >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let count = Int(bytes) / MemoryLayout<pid_t>.stride
            // A full buffer may have left some out.
            if count == capacity, capacity < 1 << 20 {
                capacity *= 8
                continue
            }
            return identifiers.prefix(count).filter { $0 > 0 }
                .sorted().map { identifier in
                    var name = [CChar](repeating: 0, count: 4 * Int(MAXCOMLEN) + 1)
                    let length = proc_name(identifier, &name, UInt32(name.count))
                    let text = length > 0
                        ? String(decoding: name.prefix(Int(length)).map {
                            UInt8(bitPattern: $0)
                        }, as: UTF8.self)
                        : "process"
                    return RotorFSCommandHolder(
                        processIdentifier: identifier, name: text)
                }
        }
    }
}

/// Runs the work on a thread of its own and waits for it until the
/// deadline. A thread blocked in the kernel is left there: the command
/// exits soon after, and that ends it.
struct RotorFSCommandThreadWaiter: RotorFSCommandBoundedWaiting {
    func result<Value: Sendable>(
        by deadline: UInt64, of work: @escaping @Sendable () -> Value
    ) -> Value? {
        guard DispatchTime.now().uptimeNanoseconds < deadline else { return nil }
        let completion = RotorFSCommandCompletion<Value>()
        Thread.detachNewThread { completion.finish(work()) }
        return completion.wait(until: DispatchTime(uptimeNanoseconds: deadline))
    }
}

/// Unmounts a volume through Disk Arbitration in this process, as Finder
/// does, without opening the volume: a tool that reads its root first can
/// wait for a privacy approval nobody can give over SSH.
struct RotorFSCommandDiskArbitrationUnmounter: RotorFSCommandUnmounting {
    func unmount(
        mountPoint: String, force: Bool, timeoutSeconds: UInt64
    ) -> RotorFSCommandUnmountOutcome {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return .sessionUnavailable
        }
        let queue = DispatchQueue(label: "com.dev7a.RotorFS.command.unmount")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }
        // Told it is a folder, URL does not look at the mount point, which
        // the mounted volume would answer.
        let volume = URL(fileURLWithPath: mountPoint, isDirectory: true)
        guard let disk = DADiskCreateFromVolumePath(
            kCFAllocatorDefault, session, volume as CFURL) else {
            return .diskUnavailable
        }
        let description = DADiskCopyDescription(disk) as NSDictionary?
        let kind = description?[kDADiskDescriptionVolumeKindKey] as? String
        let path = (description?[kDADiskDescriptionVolumePathKey] as? URL)?.path
        guard let kind, RotorFSCommandMountMatch.fileSystemTypes.contains(kind),
              let path,
              RotorFSCommandPath.normalized(path) ==
                RotorFSCommandPath.normalized(mountPoint) else {
            return .notThisVolume
        }
        let completion = RotorFSCommandCompletion<RotorFSCommandUnmountOutcome>()
        DADiskUnmount(
            disk,
            DADiskUnmountOptions(
                force ? kDADiskUnmountOptionForce : kDADiskUnmountOptionDefault),
            { _, dissenter, context in
                guard let context else { return }
                let completion = Unmanaged<
                    RotorFSCommandCompletion<RotorFSCommandUnmountOutcome>
                >.fromOpaque(context).takeRetainedValue()
                guard let dissenter else {
                    completion.finish(.unmounted)
                    return
                }
                completion.finish(.dissented(
                    status: DADissenterGetStatus(dissenter),
                    text: DADissenterGetStatusString(dissenter) as String?))
            },
            Unmanaged.passRetained(completion).toOpaque())
        // On a timeout the request stays with diskarbitrationd, and
        // detaching the session's queue drops its answer.
        let interval = DispatchTimeInterval.seconds(Int(clamping: timeoutSeconds))
        return completion.wait(until: .now() + interval) ?? .timedOut
    }
}

/// One answer, from whichever thread gives it first, for one waiter.
private final class RotorFSCommandCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var value: Value?

    func finish(_ answer: Value) {
        lock.lock()
        let first = value == nil
        if first { value = answer }
        lock.unlock()
        if first { finished.signal() }
    }

    func wait(until deadline: DispatchTime) -> Value? {
        guard finished.wait(timeout: deadline) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
