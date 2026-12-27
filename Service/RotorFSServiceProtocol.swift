import Foundation

let rotorFSAgentLabel = "com.dev7a.RotorFS.agent"
let rotorFSAgentPlistName = "com.dev7a.RotorFS.agent.plist"
let rotorFSAppSigningIdentifier = "com.dev7a.RotorFS"
let rotorFSCommandSigningIdentifier = "com.dev7a.RotorFS.command"
let rotorFSAgentSigningIdentifier = "com.dev7a.RotorFS.agent"
let rotorFSFileSystemSigningIdentifier = "com.dev7a.RotorFS.agent.filesystem"
let rotorFSInstalledApplicationPath = "/Applications/RotorFS.app"
let rotorFSInstalledApplicationExecutableName = "RotorFS"
/// The App Group the App, the Agent, and the extension share.
/// A sandboxed process may only reach a Mach service whose name begins with
/// one of its groups, so the Agent's XPC service is named below it. The
/// launchd job keeps its own label, which names the job, not the service.
let rotorFSApplicationGroupSuffix = "com.dev7a.RotorFS.ipc"
/// The Info.plist key naming the App Group in every RotorFS bundle.
let rotorFSApplicationGroupInfoKey = "RotorFSIPCApplicationGroup"

/// The App Group the Agent and the extension name POSIX shared memory below.
/// A sandboxed process may only create or open a shared memory object whose
/// name is one of its groups, a slash and the object's own name, and the
/// whole name holds at most 31 bytes. The group above takes 32 with its
/// 10-character team prefix. This one takes 18, which leaves an object's own
/// name 12.
enum RotorFSSharedMemoryGroup {
    static let suffix = "rotorfs"
    /// The Info.plist key naming the group in the Agent's and the
    /// extension's bundles.
    static let infoDictionaryKey = "RotorFSSharedMemoryGroup"

    /// The group with its team prefix, or nil for a bundle that names none.
    static func identifier(in bundle: Bundle = .main) -> String? {
        identifier(from: bundle.object(
            forInfoDictionaryKey: infoDictionaryKey))
    }

    /// An unsigned build has no team prefix, so its key holds the bare
    /// suffix, which names no group.
    static func identifier(from rawValue: Any?) -> String? {
        guard let value = rawValue as? String,
              value.hasSuffix(".\(suffix)"),
              value.utf8.count > suffix.utf8.count + 1 else { return nil }
        return value
    }
}

private let rotorFSAgentServiceSuffix = "agent"
private let rotorFSAgentCommandServiceSuffix = "command"

/// `<team>.com.dev7a.RotorFS.ipc.agent`, the name both the Agent's listener
/// and its clients use.
func rotorFSAgentMachServiceName(teamIdentifier: String) -> String {
    "\(teamIdentifier).\(rotorFSApplicationGroupSuffix).\(rotorFSAgentServiceSuffix)"
}

/// `<team>.com.dev7a.RotorFS.ipc.command`, the Agent's second service, for
/// the `rotorfs` command alone. It is named below the same App Group as the
/// first, so the sandboxed Agent can check in to it.
func rotorFSAgentCommandMachServiceName(teamIdentifier: String) -> String {
    "\(teamIdentifier).\(rotorFSApplicationGroupSuffix).\(rotorFSAgentCommandServiceSuffix)"
}

/// Whether a job in this session advertises the Mach service `name`,
/// asked of the bootstrap server as an XPC connection would ask it; nil
/// when the lookup cannot be made. `bootstrap_look_up` is in libSystem but
/// not in Swift's Darwin module.
func rotorFSMachServiceIsAdvertised(_ name: String) -> Bool? {
    typealias LookUp = @convention(c) (
        mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>
    ) -> kern_return_t
    let unknownService: kern_return_t = 1102  // BOOTSTRAP_UNKNOWN_SERVICE
    var bootstrap: mach_port_t = 0
    guard let symbol = dlsym(
            UnsafeMutableRawPointer(bitPattern: -2),  // RTLD_DEFAULT
            "bootstrap_look_up"),
          task_get_special_port(
            mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS
    else { return nil }
    defer { mach_port_deallocate(mach_task_self_, bootstrap) }
    let lookUp = unsafeBitCast(symbol, to: LookUp.self)
    var port: mach_port_t = 0
    let result = name.withCString { lookUp(bootstrap, $0, &port) }
    switch result {
    case KERN_SUCCESS:
        mach_port_deallocate(mach_task_self_, port)
        return true
    case unknownService:
        return false
    default:
        return nil
    }
}

let rotorFSServiceProtocolVersion = 32
let rotorFSPerformanceHistorySeconds: UInt64 = 60

struct RotorFSServiceHandshake: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let buildIdentifier: String
}

enum RotorFSServiceBuildIdentity {
    static let infoDictionaryKey = "RotorFSBuildIdentifier"

    static func current(in bundle: Bundle = .main) -> String {
        value(from: bundle.object(
            forInfoDictionaryKey: infoDictionaryKey))
    }

    static func value(from rawValue: Any?) -> String {
        guard let value = rawValue as? String else {
            return "development"
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "development" : trimmed
    }
}

enum RotorFSServiceCompatibility {
    static func accepts(
        _ handshake: RotorFSServiceHandshake,
        expectedBuildIdentifier: String = RotorFSServiceBuildIdentity.current()
    ) -> Bool {
        handshake.protocolVersion == rotorFSServiceProtocolVersion &&
            handshake.buildIdentifier == expectedBuildIdentifier
    }
}

final class RotorFSServiceProtocolGate: @unchecked Sendable {
    private enum State {
        case awaitingHandshake
        case accepted
        case rejected
    }

    private let lock = NSLock()
    private let buildIdentifier: String
    private var state = State.awaitingHandshake

    init(
        buildIdentifier: String = RotorFSServiceBuildIdentity.current()
    ) {
        self.buildIdentifier = buildIdentifier
    }

    func negotiate(clientProtocolVersion: Int) -> RotorFSServiceHandshake {
        lock.lock()
        switch (state, clientProtocolVersion == rotorFSServiceProtocolVersion) {
        case (.rejected, _), (_, false):
            state = .rejected
        case (_, true):
            state = .accepted
        }
        lock.unlock()
        return RotorFSServiceHandshake(
            protocolVersion: rotorFSServiceProtocolVersion,
            buildIdentifier: buildIdentifier)
    }

    @discardableResult
    func perform(_ operation: () -> Void) -> Bool {
        lock.lock()
        guard case .accepted = state else {
            state = .rejected
            lock.unlock()
            return false
        }
        lock.unlock()
        operation()
        return true
    }
}

/// "Use multiple Thunderbolt links": one switch for reads and writes, on
/// unless the user turned it off. The App writes it from Settings and the
/// Agent reads it when a folder is newly opened, through the App Group suite.
enum RotorFSMultiLinkPreference {
    static let key = "multiLink"
    static func sessionPolicy(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> RotorFSConnectionShardingPolicy {
        isEnabled(in: defaults) ? .multiLink : .singleLink
    }
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Reconnect folders automatically": when a connection is interrupted
/// and its volume stays mounted, the Agent starts the same resume a
/// Reconnect press starts, on its own schedule, until one takes. On
/// unless the user turned it off. The App writes it from Settings and the
/// Agent reads it through the App Group suite each time it would start an
/// attempt, so turning it off stops the next one.
enum RotorFSAutoReconnectPreference {
    static let key = "autoReconnect"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Look for paired computers on the network": the App asks each paired Mac that
/// is not online for its folders once a minute, which is the one way a Mac
/// on Ethernet or Wi-Fi is found while no folder of its is open. On unless
/// the user turned it off. The App writes it from Settings and reads it
/// before each look, so turning it off stops the next one.
enum RotorFSNetworkPresencePreference {
    static let key = "networkPresence"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Upgrade connections automatically": when a network interface changes
/// and a faster route to a running folder's Mac appears — the cable while
/// it reads over the network, Ethernet while it reads over Wi-Fi, or more
/// Thunderbolt links than it reads across — the Agent starts the same
/// connection upgrade a Use Faster Link press starts. On unless the user
/// turned it off. The App writes it from Settings and the Agent reads it
/// through the App Group suite before each look and each upgrade, so
/// turning it off stops the next one.
enum RotorFSAutoFasterLinkPreference {
    static let key = "autoFasterLink"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Use extra processor cores for shared folders": when another Mac reads a folder this Mac
/// shares, each Thunderbolt link's read lane prepares the data on two helper
/// threads besides its own, on unless the user turned it off. The App writes
/// it from Settings through the App Group suite; the Agent's read lanes read
/// it through `isEnabled(inApplicationGroup:)` at most once a second, as a
/// lane takes a read from idle, so a change applies right away.
enum RotorFSFastReadsPreference {
    static let key = "fastReads"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }

    /// The switch in the suite of App Group `group`, as a serving Mac's read
    /// lanes read it: on unless the suite holds false. A bundle that names no
    /// App Group passes nil, which reads on. It synchronizes the suite first,
    /// so it sees the App's latest write.
    static func isEnabled(inApplicationGroup group: String?) -> Bool {
        guard let group, !group.isEmpty else { return true }
        let suite = group as CFString
        CFPreferencesAppSynchronize(suite)
        guard let value = CFPreferencesCopyAppValue(key as CFString, suite),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return true }
        return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }
}

/// "Use an extra processor core for small reads": while an app reads many
/// small pieces of a folder on another Mac, the volume's read drain spins
/// briefly for the next read instead of letting the next one wake it, on
/// unless the user turned it off. The App writes it from Settings through
/// the App Group suite; the extension's volumes read it under the same key
/// (RotorFSVolumeSmallReadsKey in Core/RotorFSCore.h) at most once a second,
/// as a run of reads starts, so a change applies right away.
enum RotorFSSmallReadsPreference {
    static let key = "smallReads"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Read ahead in large files": on a folder connected over Thunderbolt RDMA
/// (Read Only, or Read & Write for files this Mac doesn't have open for
/// writing), the extension detects sequential mapped or buffered scans and
/// the Agent asks macOS to read upcoming blocks ahead in parallel
/// (`F_RDADVISE`), on unless the user turned it off. The App writes it from
/// Settings through the App Group suite; the Agent reads it when a folder
/// connects or resumes (so turning it off skips both the worker and macOS's
/// Network Volumes prompt for new connections) and polls it through
/// `isEnabled(inApplicationGroup:)` about once a second while a worker runs.
/// Turning it off pauses read-ahead hints on connected folders within about a
/// second; turning it back on resumes within about a second on folders with a
/// running worker, and applies on connect or resume for folders connected
/// while it was off.
enum RotorFSReadAheadPreference {
    static let key = "readAhead"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }

    /// The switch in the suite of App Group `group`, as a running read-ahead
    /// worker reads it: on unless the suite holds false. A bundle that names
    /// no App Group passes nil, which reads on. It synchronizes the suite
    /// first, so it sees the App's latest write.
    static func isEnabled(inApplicationGroup group: String?) -> Bool {
        guard let group, !group.isEmpty else { return true }
        let suite = group as CFString
        CFPreferencesAppSynchronize(suite)
        guard let value = CFPreferencesCopyAppValue(key as CFString, suite),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return true }
        return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
    }
}

/// "Recheck missing items from other computers": after a lookup in a folder
/// from another Mac misses, this Mac checks that Mac's change journal and
/// clears the miss from the kernel's name cache once a name may have
/// appeared, on unless the user turned it off. The App writes it from
/// Settings through the App Group suite; the extension's volumes read it
/// under the same key (RotorFSVolumeFolderUpdatesKey in Core/RotorFSCore.h)
/// at most once a second, at a miss and as they check, so a change applies
/// right away.
enum RotorFSFolderUpdatesPreference {
    static let key = "folderUpdates"
    /// macOS 27.2 is the first whose directory invalidation also drops a
    /// missed name (27.0 keeps it), so below it the switch is off and
    /// disabled; the extension checks the same version
    /// (RotorFSVolumeFolderUpdatesMinimum* in Core/RotorFSCore.h).
    static let minimumSystem = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)
    static var isSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(minimumSystem)
    }
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// "Watch for items removed on other computers": while a folder from another Mac is
/// connected, this Mac checks that Mac's change journal every 5 seconds and
/// has macOS forget the items that Mac removed, moved or replaced, so a new
/// item can take the name, on unless the user turned it off. The App writes
/// it from Settings through the App Group suite; the extension's volumes
/// read it under the same key (RotorFSVolumeRemovalsKey in
/// Core/RotorFSCore.h) at most once a second, as they check and as an
/// operation ends, so a change applies right away.
enum RotorFSRemovalsPreference {
    static let key = "removals"
    static func isEnabled(in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) -> Bool {
        defaults?.object(forKey: key) as? Bool ?? true
    }
    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = RotorFSNotificationPreference.sharedDefaults()) {
        defaults?.set(enabled, forKey: key)
    }
}

/// The user's one switch for every RotorFS notification, the trust banner
/// and the connection-interruption banners alike. The App writes it from
/// Settings and the Agent reads it before it publishes, through the
/// `UserDefaults` suite of the App Group both bundles share, named by
/// `RotorFSIPCApplicationGroup` in each Info.plist. Absent means enabled.
enum RotorFSNotificationPreference {
    static let key = "notificationsEnabled"
    static let applicationGroupInfoDictionaryKey =
        rotorFSApplicationGroupInfoKey

    /// The shared suite, or nil when the running bundle names no App
    /// Group; then the preference reads as enabled and cannot be changed.
    static func sharedDefaults(in bundle: Bundle = .main) -> UserDefaults? {
        guard let group = bundle.object(
            forInfoDictionaryKey: applicationGroupInfoDictionaryKey) as? String,
              !group.isEmpty else { return nil }
        return UserDefaults(suiteName: group)
    }

    static func isEnabled(
        in defaults: UserDefaults? = sharedDefaults()
    ) -> Bool {
        guard let value = defaults?.object(forKey: key) as? Bool else {
            return true
        }
        return value
    }

    static func setEnabled(
        _ enabled: Bool, in defaults: UserDefaults? = sharedDefaults()
    ) {
        defaults?.set(enabled, forKey: key)
    }
}

enum RotorFSServiceRegistrationState: String, Codable, Sendable {
    case notRegistered = "not-registered"
    case enabled
    case requiresApproval = "requires-approval"
    case notFound = "not-found"
}

extension RotorFSConnectionRecord {
    func withLiveState(
        mounted: Bool, trustState: String, runtimeTransport: String?,
        routeClass: String?,
        runtimeAccess: RotorFSWireAccess? = nil
    ) -> RotorFSConnectionRecord {
        RotorFSConnectionRecord(
            id: id, peerTrustID: peerTrustID, remoteShareID: remoteShareID,
            cachedPeerName: cachedPeerName,
            cachedShareName: cachedShareName, cachedPort: cachedPort,
            mountPath: mountPath, mounted: mounted,
            cachedAccess: cachedAccess, catalogObservedAt: catalogObservedAt,
            trustState: trustState,
            runtimeTransport: runtimeTransport, routeClass: routeClass,
            runtimeAccess: mounted ? (runtimeAccess ?? self.runtimeAccess) : nil,
            readLanes: mounted ? readLanes : nil)
    }

    func hasSameConfiguration(as other: RotorFSConnectionRecord) -> Bool {
        // Only the saved intent counts as configuration. The cached*
        // fields, catalogObservedAt, and the system-chosen mount path are
        // runtime or presentation state, so comparing them here would make
        // each inventory reload bounce a healthy running connection.
        id == other.id && peerTrustID == other.peerTrustID &&
            remoteShareID == other.remoteShareID
    }
}

struct RotorFSServiceRuntimeSession: Codable, Equatable, Sendable {
    let shareID: UUID
    let trustID: UUID
    let clientFingerprint: String
    let access: RotorFSWireAccess
    let runtimeTransport: String
    var linkClass: RotorFSLinkClass? = nil
}

enum RotorFSServiceRuntimeState: String, Codable, Sendable {
    case starting
    case running
    case stopping
    case stopped
    case failed
}

struct RotorFSServiceShareStatus: Codable, Equatable, Sendable {
    let share: RotorFSShareRecord
    let state: RotorFSServiceRuntimeState
    let processIdentifier: Int32?
    let detail: String?
    let runtimeSessions: [RotorFSServiceRuntimeSession]?
    let runtimeSessionError: String?

    init(
        share: RotorFSShareRecord, state: RotorFSServiceRuntimeState,
        processIdentifier: Int32?, detail: String?,
        runtimeSessions: [RotorFSServiceRuntimeSession]? = nil,
        runtimeSessionError: String? = nil
    ) {
        self.share = share
        self.state = state
        self.processIdentifier = processIdentifier
        self.detail = detail
        self.runtimeSessions = runtimeSessions
        self.runtimeSessionError = runtimeSessionError
    }
}

struct RotorFSServiceConnectionStatus: Codable, Equatable, Sendable {
    let connection: RotorFSConnectionRecord
    let state: RotorFSServiceRuntimeState
    let processIdentifier: Int32?
    let detail: String?
    let interruption: RotorFSConnectionInterruption?
    /// Whether the Agent is upgrading this folder's connection to a faster
    /// link right now: from the moment an upgrade asks the volume to hand
    /// over — a press or the Agent's own — until the resume that takes it
    /// over is ready or has failed. A later attempt on an upgrade whose
    /// resume failed is a reconnect like any other.
    let movingToFasterLink: Bool
    /// Whether the Agent is about to look for a faster route for this
    /// running folder on its own: an interface change's looks are still to
    /// come, **Upgrade connections automatically** is on, and the folder's
    /// connection could be upgraded. The App says RotorFS is upgrading the
    /// connection, rather than offering Use Faster Link, while its own
    /// evidence finds the faster link too.
    let awaitsFasterLinkLook: Bool
    /// Whether read-ahead's first open of the folder's volume is in
    /// progress. It takes a moment, unless macOS holds it while it asks
    /// whether RotorFS may access files on a network volume: then it lasts
    /// until someone answers, and the volume cannot unmount before that. The
    /// open can outlast the connection, so this can be true in any state.
    let readAheadIsOpeningVolume: Bool

    init(
        connection: RotorFSConnectionRecord, state: RotorFSServiceRuntimeState,
        processIdentifier: Int32?, detail: String?,
        interruption: RotorFSConnectionInterruption? = nil,
        movingToFasterLink: Bool = false,
        awaitsFasterLinkLook: Bool = false,
        readAheadIsOpeningVolume: Bool = false
    ) {
        self.connection = connection
        self.state = state
        self.processIdentifier = processIdentifier
        self.detail = detail
        self.interruption = interruption
        self.movingToFasterLink = movingToFasterLink
        self.awaitsFasterLinkLook = awaitsFasterLinkLook
        self.readAheadIsOpeningVolume = readAheadIsOpeningVolume
    }
}

struct RotorFSServicePeerControlStatus: Codable, Equatable, Sendable {
    let state: RotorFSServiceRuntimeState
    let processIdentifier: Int32?
    let detail: String?
}


struct RotorFSServiceStatus: Codable, Equatable, Sendable {
    let agentProcessIdentifier: Int32
    let inventoryError: String?
    let presentationError: String?
    let identity: RotorFSIdentityStatus?
    let discoveryAvailable: Bool?
    let trustedPeers: [RotorFSTrustedPeer]?
    let peerControl: RotorFSServicePeerControlStatus
    let shares: [RotorFSServiceShareStatus]
    let connections: [RotorFSServiceConnectionStatus]
    /// What macOS last told the Agent about notification delivery:
    /// `authorized`, `denied`, `notDetermined` or `provisional`. The
    /// notifications are the Agent's, so only the Agent can ask — a
    /// center in the App would answer for the App's own bundle — and the
    /// App's Settings switch would otherwise read on while the system
    /// drops every banner. Nil while the Agent has no answer yet: the
    /// settings read is asynchronous, so the first status of a session
    /// carries none and the next one carries the truth.
    var notificationAuthorization: String? = nil
    /// Set while `inventoryError` is there because the configuration
    /// itself is damaged or from a newer RotorFS: the one state the App
    /// offers Reset RotorFS… in. Nil for every other inventory failure,
    /// which Try Again can still answer.
    var configurationProblem: RotorFSConfigurationProblem? = nil
}

enum RotorFSServicePerformanceState: String, Codable, Sendable {
    case available
    case disconnected
    case unavailable
}

enum RotorFSServicePerformanceSourceKind: String, Codable, Hashable, Sendable {
    case connection
    case share
}

struct RotorFSServicePerformanceCounter: Codable, Equatable, Sendable {
    let sourceID: UUID
    let sessionID: UUID
    let kind: RotorFSServicePerformanceSourceKind
    let readBytes: UInt64
    let writtenBytes: UInt64
    let completedAtNanoseconds: UInt64?
    let isFinal: Bool
    /// The trusted Mac the live counter belongs to: a connection's peer
    /// trust, or the one authenticated session of a share. Nil when the
    /// share has no session or more than one, and on every recorded
    /// checkpoint (baseline or final); only live counters are attributed.
    let trustID: UUID?

    init(
        sourceID: UUID, sessionID: UUID,
        kind: RotorFSServicePerformanceSourceKind,
        readBytes: UInt64, writtenBytes: UInt64,
        completedAtNanoseconds: UInt64?, isFinal: Bool,
        trustID: UUID? = nil
    ) {
        self.sourceID = sourceID
        self.sessionID = sessionID
        self.kind = kind
        self.readBytes = readBytes
        self.writtenBytes = writtenBytes
        self.completedAtNanoseconds = completedAtNanoseconds
        self.isFinal = isFinal
        self.trustID = trustID
    }
}

struct RotorFSPerformancePoint: Codable, Equatable, Identifiable, Sendable {
    let sampledAtNanoseconds: UInt64
    let readBytesPerSecond: Double
    let writeBytesPerSecond: Double
    let readBytes: UInt64
    let writtenBytes: UInt64
    /// Whether this point opens a new connection epoch: nothing that
    /// reached it was connected before it, because the previous epoch had
    /// ended or the Agent reported nothing connected. A history view
    /// starts a new run here, so no line is drawn across the downtime
    /// between two epochs even when they are closer together than a gap.
    let beginsEpoch: Bool

    var id: UInt64 { sampledAtNanoseconds }
}

/// A current read and write rate pair, in bytes per second.
struct RotorFSPerformanceRate: Codable, Equatable, Sendable {
    var readBytesPerSecond: Double
    var writeBytesPerSecond: Double

    static let zero = RotorFSPerformanceRate(
        readBytesPerSecond: 0, writeBytesPerSecond: 0)

    mutating func add(read: Double, write: Double) {
        readBytesPerSecond += read
        writeBytesPerSecond += write
    }
}

struct RotorFSPerformanceLive: Codable, Equatable, Sendable {
    var total: RotorFSPerformanceRate
    var byTrust: [UUID: RotorFSPerformanceRate]
    var unattributed: RotorFSPerformanceRate
}

/// A bounded display projection. Totals and peak are computed before display reduction.
struct RotorFSMonitoringSeries: Codable, Equatable, Sendable {
    var points: [RotorFSPerformancePoint]
    var readBytes: UInt64
    var writtenBytes: UInt64
    var peak: Double
}

struct RotorFSMonitoringHistory: Codable, Equatable, Sendable {
    var seconds: UInt64
    var endNanoseconds: UInt64
    var link: RotorFSMonitoringSeries
    var byTrust: [UUID: RotorFSMonitoringSeries]
}

struct RotorFSServicePerformanceSnapshot: Codable, Equatable, Sendable {
    let sampledAtNanoseconds: UInt64
    let state: RotorFSServicePerformanceState
    let counters: [RotorFSServicePerformanceCounter]
    let transports: [String]
    let detail: String?
    /// Whether the Agent discarded the checkpoints it was holding for
    /// this sample: a data plane did not provide its counters at a
    /// session change, a completion timestamp was not monotonic, or more
    /// completed sessions or sources accumulated than one snapshot
    /// carries. The changes of owner they recorded are gone with them, so
    /// nothing may be measured across this sample: a share that changed
    /// hands and changed back inside the interval would otherwise be
    /// charged to the Mac that survived it. Only an unavailable snapshot
    /// reports it, and only for those losses; an unavailable snapshot
    /// that kept its checkpoints delivers them in a later sample and is
    /// no break in the measurement.
    let discardedCheckpoints: Bool
    /// Present on the Agent RPC reply; absent on raw supervisor samples
    /// consumed by the shared reducer. This is not a legacy wire fallback.
    var live: RotorFSPerformanceLive? = nil
    var monitoring: RotorFSMonitoringHistory? = nil
    var minute: RotorFSMonitoringHistory? = nil

    init(
        sampledAtNanoseconds: UInt64,
        state: RotorFSServicePerformanceState,
        counters: [RotorFSServicePerformanceCounter],
        transports: [String], detail: String?,
        discardedCheckpoints: Bool = false
    ) {
        self.sampledAtNanoseconds = sampledAtNanoseconds
        self.state = state
        self.counters = counters
        self.transports = transports
        self.detail = detail
        self.discardedCheckpoints = discardedCheckpoints
    }
}

struct RotorFSServiceReply: Codable, Equatable, Sendable {
    let success: Bool
    let message: String?
    /// What the refused verb asks the reader to do, where the failure
    /// named it. A refusal the Agent writes for the person — a volume to
    /// eject before the answer can be given — is a message and a recovery
    /// together, and the App shows both; without this the App can only
    /// put its own generic recovery under the Agent's sentence. nil
    /// leaves the surface its own.
    let recovery: String?
    let status: RotorFSServiceStatus
    let pauseToken: String?

    init(
        success: Bool, message: String?, status: RotorFSServiceStatus,
        recovery: String? = nil, pauseToken: String? = nil
    ) {
        self.success = success
        self.message = message
        self.recovery = recovery
        self.status = status
        self.pauseToken = pauseToken
    }
}

/// The runtime side of a trust transaction or a share connection, which
/// the Agent reaches in its own supervisor.
protocol RotorFSPeerTrustControlling: Sendable {
    func reconcilePeerTrust(trustID: UUID) throws -> RotorFSServiceReply
    func reloadConnection(id: UUID) throws -> RotorFSServiceReply
    func startConnection(id: UUID) throws -> RotorFSServiceReply
}

/// A folder chosen in the Agent's panel or passed from Finder: its path
/// and name for the App to show, and the Agent's own grant for it, opaque
/// to the App, which `addShare` takes back.
struct RotorFSChosenShareFolder: Codable, Equatable, Sendable {
    let path: String
    let name: String
    let grant: Data
}

/// The `chooseShareFolder` reply: the chosen folder, or none when the
/// user cancelled the panel.
struct RotorFSShareFolderChoice: Codable, Equatable, Sendable {
    let folder: RotorFSChosenShareFolder?
}

/// One App verb's reply: the value, or the bounded command error the App
/// shows for it.
struct RotorFSServiceValueReply<Value: Codable & Equatable & Sendable>:
    Codable, Equatable, Sendable
{
    let value: Value?
    let error: RotorFSCommandError?

    init(value: Value) {
        self.value = value
        self.error = nil
    }

    init(error: RotorFSCommandError) {
        self.value = nil
        self.error = error
    }
}

/// Readiness as the App shows it: the check result and the identity.
struct RotorFSServiceReadiness: Codable, Equatable, Sendable {
    let readiness: RotorFSReadiness
    let identity: RotorFSIdentityStatus
}

struct RotorFSServiceMessage: Codable, Equatable, Sendable {
    let message: String
}

@objc protocol RotorFSAgentXPCProtocol {
    func handshake(
        clientProtocolVersion: Int, reply: @escaping (Data) -> Void)
    func status(reply: @escaping (Data) -> Void)
    func performance(historySeconds: UInt64, reply: @escaping (Data) -> Void)
    func reload(reply: @escaping (Data) -> Void)
    func reloadShare(
        id: UUID, pauseToken: String?,
        reply: @escaping (Data) -> Void)
    func reloadConnection(
        id: UUID, pauseToken: String?, reply: @escaping (Data) -> Void)
    func startShare(id: UUID, reply: @escaping (Data) -> Void)
    func stopShare(id: UUID, reply: @escaping (Data) -> Void)
    func pauseShare(id: UUID, reply: @escaping (Data) -> Void)
    func resumeShare(
        id: UUID, pauseToken: String,
        reply: @escaping (Data) -> Void)
    func markShareConfigurationAmbiguous(
        id: UUID, pauseToken: String, detail: String,
        reply: @escaping (Data) -> Void)
    func startConnection(id: UUID, reply: @escaping (Data) -> Void)
    /// Resumes the interrupted connection `id` on the volume it left
    /// mounted, over whatever route is available now. `eventID` is the
    /// interruption the row showed when the person pressed Reconnect, so
    /// a press that predates a newer interruption, or an eject, acts on
    /// nothing. The verb records the intent and returns; the row reaches
    /// ready the way a Connect's does.
    func reconnectConnection(
        id: UUID, eventID: UUID, reply: @escaping (Data) -> Void)
    /// Upgrades the running connection `id` to the fastest route its Mac
    /// has now without ejecting its volume. The reply comes once the volume
    /// answered the handover; the resume that takes it over reaches ready
    /// the way a Reconnect's does.
    func upgradeConnection(id: UUID, reply: @escaping (Data) -> Void)
    func stopConnection(id: UUID, reply: @escaping (Data) -> Void)
    func dismissConnectionInterruption(
        connectionID: UUID, eventID: UUID,
        reply: @escaping (Data) -> Void)
    func pauseConnection(id: UUID, reply: @escaping (Data) -> Void)
    func resumeConnection(
        id: UUID, pauseToken: String,
        reply: @escaping (Data) -> Void)
    func disconnectPeer(trustID: UUID, reply: @escaping (Data) -> Void)
    func reconcilePeerTrust(trustID: UUID, reply: @escaping (Data) -> Void)
    func revokePeerRuntime(trustID: UUID, reply: @escaping (Data) -> Void)
    /// Trust and Don't Trust, as the person here answers a request the
    /// other Mac is waiting on. Both are one store mutation inside the
    /// peer-control server that holds the epoch, so they answer on the
    /// control queue rather than behind a trust transaction.
    func approvePendingTrust(trustID: UUID, reply: @escaping (Data) -> Void)
    func declinePendingTrust(trustID: UUID, reply: @escaping (Data) -> Void)
    /// A trust request awaits the person here: the Agent publishes its
    /// banner unless a running app is there to ask instead.
    func trustAwaitsApproval(
        trustID: UUID, reply: @escaping (Data) -> Void)
    func requestTrustNotificationAuthorization(
        reply: @escaping (Data) -> Void)
    // The App's verbs, performed by the Agent in-process.
    // Each replies with a `RotorFSServiceValueReply`.
    func readiness(reply: @escaping (Data) -> Void)
    func createIdentity(reply: @escaping (Data) -> Void)
    /// Shows the Agent's own open panel for a folder to share and replies
    /// with a `RotorFSShareFolderChoice`: the chosen folder with the grant
    /// the Agent minted for it, or no folder when the user cancelled. One
    /// panel at a time; a client that goes away closes it.
    func chooseShareFolder(reply: @escaping (Data) -> Void)
    /// Adopts the temporary, implicit bookmark the App creates from a
    /// Finder selection and returns the Agent's own persistent folder
    /// grant. This prepares the existing confirmation; it creates no
    /// share and saves no configuration.
    func adoptSelectedShareFolder(bookmark: Data, reply: @escaping (Data) -> Void)
    /// `bookmark` is the Agent's grant returned by either folder-selection
    /// verb; the App names no path when creating the share. A nil
    /// `name` lets the Agent name the share after the folder, "Projects 2"
    /// when "Projects" is taken; an explicit duplicate is refused.
    ///
    /// `id` is the share the client is asking for, so the request survives
    /// a lost reply: a retry with the same ID, folder, and access returns
    /// the share the first attempt committed instead of exporting the
    /// folder a second time, and one that changes the folder or the access
    /// is refused as a conflicting request.
    func addShare(
        id: UUID, name: String?, bookmark: Data, readOnly: Bool,
        reply: @escaping (Data) -> Void)
    func removeShare(id: UUID, reply: @escaping (Data) -> Void)
    func removeConnection(id: UUID, reply: @escaping (Data) -> Void)
    /// Reset RotorFS…: erases a configuration this Mac cannot read, and
    /// nothing else, then reloads. Replies with a `RotorFSServiceReply`
    /// whose status is the reload's; a refusal carries the catalog's
    /// sentence and recovery.
    func resetConfiguration(reply: @escaping (Data) -> Void)
    /// `access` is a `RotorFSWireAccess` raw value.
    func changeShareAccess(
        id: UUID, access: String, reply: @escaping (Data) -> Void)
    func discoverPhysicalPeers(reply: @escaping (Data) -> Void)
    func peerCatalog(discoveryID: UUID, reply: @escaping (Data) -> Void)
    func browsePeer(trustID: UUID, reply: @escaping (Data) -> Void)
    // Long verbs: the client waits with its long request timeout, and a
    // client that goes away stops them.
    /// `expectation` is a `RotorFSTrustLinkExpectation` encoded by
    /// `RotorFSServiceCoding`: what the Trust sheet showed the person —
    /// the link its line named, or the one link there was to name — and
    /// the request of a caller with no sheet, which names none. The Agent
    /// pairs over what the sheet said or refuses the request, so the sheet
    /// and the proof cannot name two different cables, and a sheet that
    /// named nothing because there was one cable cannot pair over one of
    /// two.
    func trustPeer(
        discoveryID: UUID, expectation: Data,
        reply: @escaping (Data) -> Void)
    func trustAndConnect(
        discoveryID: UUID, shareID: UUID, reply: @escaping (Data) -> Void)
    func connectShare(
        trustID: UUID, shareID: UUID, reply: @escaping (Data) -> Void)
    func revokePeerTrust(trustID: UUID, reply: @escaping (Data) -> Void)
}

/// The Agent's second interface, for the `rotorfs` command alone, on its
/// own Mach service and listener: the handshake, the status, and the verbs
/// that start, reconnect and connect a folder and refresh a paired Mac's
/// folder list. Each one is declared as `RotorFSAgentXPCProtocol` declares
/// it and replies with the same encoding, so one client decodes both. It
/// cannot pair, answer a pairing request, share a folder, open the folder
/// chooser, ask for notification permission or change a setting.
@objc protocol RotorFSAgentCommandXPCProtocol {
    func handshake(
        clientProtocolVersion: Int, reply: @escaping (Data) -> Void)
    func status(reply: @escaping (Data) -> Void)
    func startConnection(id: UUID, reply: @escaping (Data) -> Void)
    func reconnectConnection(
        id: UUID, eventID: UUID, reply: @escaping (Data) -> Void)
    func connectShare(
        trustID: UUID, shareID: UUID, reply: @escaping (Data) -> Void)
    func browsePeer(trustID: UUID, reply: @escaping (Data) -> Void)
}

enum RotorFSServiceCoding {
    /// Dates cross the wire as ISO-8601, so a value reply and a status
    /// reply decode with the same strategy.
    static func encode<Value: Encodable>(_ value: Value) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(value)) ?? Data()
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func decodeHandshake(_ data: Data) throws -> RotorFSServiceHandshake {
        try JSONDecoder().decode(RotorFSServiceHandshake.self, from: data)
    }

    static func decodeReply(_ data: Data) throws -> RotorFSServiceReply {
        try decoder().decode(RotorFSServiceReply.self, from: data)
    }

}

enum RotorFSServiceStatusError: LocalizedError {
    case unavailable(String)
    case duplicateShare

    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        case .duplicateShare:
            return "The RotorFS service status lists one share twice."
        }
    }
}

extension RotorFSPeerControlShareAvailability {
    /// The shares a peer may attach to, from one service status reply;
    /// the Agent hosting peer-control feeds its own status here.
    static func fromServiceStatus(
        _ reply: RotorFSServiceReply
    ) throws -> [UUID: RotorFSPeerControlShareAvailability] {
        guard reply.success, reply.status.inventoryError == nil else {
            throw RotorFSServiceStatusError.unavailable(
                reply.message ?? reply.status.inventoryError ??
                    "The RotorFS service inventory is unavailable.")
        }
        var result = [UUID: RotorFSPeerControlShareAvailability]()
        for status in reply.status.shares {
            guard result[status.share.id] == nil else {
                throw RotorFSServiceStatusError.duplicateShare
            }
            let available = status.state == .running &&
                status.processIdentifier != nil
            let reason: String?
            switch status.state {
            // Read on the other Mac's card, under its `Unavailable`, so
            // each says what this Mac is doing with the folder.
            case .starting: reason = "The other Mac is starting to share it."
            case .running:
                reason = available ? nil : "The other Mac isn't serving it right now."
            case .stopping: reason = "The other Mac is stopping sharing it."
            case .stopped: reason = "The other Mac isn't sharing it right now."
            case .failed: reason = "The other Mac couldn't start sharing it."
            }
            result[status.share.id] = RotorFSPeerControlShareAvailability(
                available: available, unavailableReason: reason)
        }
        return result
    }
}
