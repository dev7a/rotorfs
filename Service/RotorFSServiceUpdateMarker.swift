import Darwin
import Foundation

/// What keeps a replaced Agent from retiring, counted by the supervisor:
/// this user's RotorFS volumes and local connections, the sessions other
/// Macs hold on the folders this Mac shares, and everything else in flight
/// that a retirement would cut short.
struct RotorFSAgentRetirementCensus: Codable, Equatable, Sendable {
    var localVolumes = 0
    var inboundSessions = 0
    var other = 0

    var isIdle: Bool {
        localVolumes == 0 && inboundSessions == 0 && other == 0
    }
}

/// The note a replaced Agent leaves while it waits to retire, so the App,
/// which cannot use it any more, can say that RotorFS is finishing an
/// update rather than that its background service is not responding or is
/// from another version. It is a display hint and nothing more: the App
/// reads it only after its verified XPC client could not reach the Agent
/// or met another build, believes it only while it is from this boot and
/// the process it names is alive, and never acts on it.
///
/// It lives at the top of the App Group container, beside the
/// `Configuration` directory, the one place both the App and the Agent
/// reach. Its name carries the Agent's launchd label, so two builds under
/// different labels that share the container never read each other's.
struct RotorFSServiceUpdateMarker: Codable, Equatable, Sendable {
    let pid: Int32
    let localVolumes: Int
    let inboundSessions: Int
    let other: Int
    /// When the census last changed: the Agent writes the marker only
    /// then, so this is how long it has said what it says.
    let updatedAt: Date
    /// The boot the marker was written in, `kern.bootsessionuuid`. Process
    /// identifiers start over at every boot, so a pid from an earlier one
    /// that names a live process names someone else.
    let bootSession: String?

    init(
        pid: Int32, census: RotorFSAgentRetirementCensus, updatedAt: Date,
        bootSession: String? = RotorFSServiceUpdateMarker.currentBootSession()
    ) {
        self.pid = pid
        localVolumes = census.localVolumes
        inboundSessions = census.inboundSessions
        other = census.other
        self.updatedAt = updatedAt
        self.bootSession = bootSession
    }

    var census: RotorFSAgentRetirementCensus {
        RotorFSAgentRetirementCensus(
            localVolumes: localVolumes, inboundSessions: inboundSessions,
            other: other)
    }

    static let fileName = "\(rotorFSAgentLabel).update.json"

    /// The marker in this process's App Group container, or nil for a
    /// process without the group.
    static func defaultURL(
        bundle: Bundle = .main, fileManager: FileManager = .default
    ) -> URL? {
        RotorFSServiceMarkerFile.url(
            named: fileName, bundle: bundle, fileManager: fileManager)
    }

    /// Writes the marker whole: into a file of mode 0600 beside it, then
    /// renamed over it, so a reader finds the previous marker or this one
    /// and never part of either.
    static func write(_ marker: Self, to url: URL) throws {
        try RotorFSServiceMarkerFile.write(marker, to: url)
    }

    /// The marker at `url` while it is from this boot and the process it
    /// names is alive, else nil: a marker left by an Agent that has since
    /// exited, or by one before a restart whose pid another process now
    /// has, says nothing about the one that will answer next. A boot this
    /// process cannot read believes no marker.
    static func read(
        at url: URL,
        isProcessAlive: (pid_t) -> Bool = Self.processIsAlive,
        bootSession: () -> String? = Self.currentBootSession
    ) -> Self? {
        guard let marker = decoded(at: url), marker.pid > 0,
              let boot = bootSession(), marker.bootSession == boot,
              isProcessAlive(marker.pid) else { return nil }
        return marker
    }

    /// At startup, before the Agent's monitor exists: no marker can be this
    /// Agent's yet, so whatever is there was left by another — one that
    /// exited, or was killed before a restart — and goes, whether or not
    /// it can be read.
    static func remove(at url: URL) {
        unlink(url.path)
    }

    /// At exit: this process's own marker goes with it.
    static func removeIfOwned(at url: URL, by processIdentifier: pid_t) {
        guard decoded(at: url)?.pid == processIdentifier else { return }
        unlink(url.path)
    }

    /// This boot's `kern.bootsessionuuid`, which every sandboxed process
    /// may read; nil if it cannot be.
    static func currentBootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
              size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0
        else { return nil }
        let session = String(
            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self)
        return session.isEmpty ? nil : session
    }

    /// `kill(pid, 0)` succeeds for a live process this one may signal and
    /// fails with EPERM for a live one the sandbox keeps it from
    /// signalling; only ESRCH says the process is gone.
    static func processIsAlive(_ processIdentifier: pid_t) -> Bool {
        guard processIdentifier > 0 else { return false }
        return kill(processIdentifier, 0) == 0 || errno == EPERM
    }

    private static func decoded(at url: URL) -> Self? {
        RotorFSServiceMarkerFile.decoded(Self.self, at: url)
    }
}

/// The note an Agent leaves when launchd started it from a copy of RotorFS
/// that is not the installed one, as launchd does at login from a copy left
/// in the Trash. launchd's job then names that copy, and goes on naming it
/// once the copy is put back, emptied from the Trash or replaced: every
/// spawn after that fails, and launchd tries none again before the next
/// login. The App, which runs only as the installed copy, registers the
/// Agent again when it finds a note from this boot, which submits the job
/// from the installed copy; that is the one time it unregisters an enabled
/// Agent. The note outlives the Agent that wrote it, which has usually
/// exited by then, and the next Agent that starts as the installed copy
/// removes it.
struct RotorFSServiceStrayAgentMarker: Codable, Equatable, Sendable {
    let pid: Int32
    /// The boot the note was written in, `kern.bootsessionuuid`: launchd
    /// loads the job afresh at every login, so a note from an earlier boot
    /// says nothing about the job now.
    let bootSession: String?

    init(
        pid: Int32 = getpid(),
        bootSession: String? = RotorFSServiceUpdateMarker.currentBootSession()
    ) {
        self.pid = pid
        self.bootSession = bootSession
    }

    static let fileName = "\(rotorFSAgentLabel).stray.json"

    /// The note in this process's App Group container, or nil for a process
    /// without the group.
    static func defaultURL(
        bundle: Bundle = .main, fileManager: FileManager = .default
    ) -> URL? {
        RotorFSServiceMarkerFile.url(
            named: fileName, bundle: bundle, fileManager: fileManager)
    }

    /// Writes the note whole, mode 0600, as the update marker is written.
    static func write(_ marker: Self, to url: URL) throws {
        try RotorFSServiceMarkerFile.write(marker, to: url)
    }

    /// The note at `url` while it is from this boot, removed as it is read
    /// so that each one is acted on once; a note from another boot, or one
    /// that cannot be read, goes too. A boot this process cannot read
    /// believes no note.
    static func consume(
        at url: URL,
        bootSession: () -> String? =
            RotorFSServiceUpdateMarker.currentBootSession
    ) -> Self? {
        let marker = RotorFSServiceMarkerFile.decoded(Self.self, at: url)
        unlink(url.path)
        guard let marker, let boot = bootSession(),
              marker.bootSession == boot else { return nil }
        return marker
    }

    /// At the start of an Agent that runs as the installed copy: launchd's
    /// job names that copy again.
    static func remove(at url: URL) {
        unlink(url.path)
    }
}

/// The files both markers are: small JSON at the top of the App Group
/// container, the one place both the App and the Agent reach, written whole
/// and read without following a link.
private enum RotorFSServiceMarkerFile {
    /// A marker is a few dozen bytes; anything larger is not one.
    static let maximumSize = 4_096

    static func url(
        named fileName: String, bundle: Bundle, fileManager: FileManager
    ) -> URL? {
        guard let group = bundle.object(
            forInfoDictionaryKey: rotorFSApplicationGroupInfoKey) as? String,
              !group.isEmpty,
              let container = fileManager.containerURL(
                forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return container.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Into a file of mode 0600 beside it, then renamed over it, so a
    /// reader finds the previous marker or this one and never part of
    /// either.
    static func write<Marker: Encodable>(_ marker: Marker, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(marker)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(getpid()).tmp", isDirectory: false)
        unlink(temporary.path)
        let descriptor = open(
            temporary.path,
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600))
        guard descriptor >= 0 else {
            throw RotorFSServiceUpdateMarkerError.system("open", errno)
        }
        var failure: RotorFSServiceUpdateMarkerError?
        if fchmod(descriptor, 0o600) != 0 {
            failure = .system("fchmod", errno)
        } else {
            let written = data.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress, $0.count)
            }
            if written != data.count { failure = .system("write", errno) }
        }
        close(descriptor)
        if failure == nil, rename(temporary.path, url.path) != 0 {
            failure = .system("rename", errno)
        }
        if let failure {
            unlink(temporary.path)
            throw failure
        }
    }

    /// Read through one descriptor, never through a link, and only while
    /// it is a small regular file.
    static func decoded<Marker: Decodable>(
        _ type: Marker.Type, at url: URL
    ) -> Marker? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              information.st_mode & S_IFMT == S_IFREG,
              information.st_size <= off_t(maximumSize) else { return nil }
        var buffer = [UInt8](repeating: 0, count: maximumSize + 1)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        guard count > 0, count <= maximumSize else { return nil }
        let data = Data(buffer[0..<count])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}

enum RotorFSServiceUpdateMarkerError: LocalizedError, Equatable {
    case system(String, Int32)

    var errorDescription: String? {
        switch self {
        case .system(let call, let code):
            return "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}
