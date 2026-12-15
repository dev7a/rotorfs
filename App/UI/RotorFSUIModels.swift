import Foundation
import UniformTypeIdentifiers

enum RotorFSSceneID {
    static let management = "management"
}

enum RotorFSFileSystemExtensionSettingsRoute: Equatable, Sendable {
    case fileSystemExtensions
    case loginItemsAndExtensions

    static func route(
        for version: OperatingSystemVersion
    ) -> RotorFSFileSystemExtensionSettingsRoute {
        version.majorVersion >= 27
            ? .fileSystemExtensions
            : .loginItemsAndExtensions
    }

    static var current: RotorFSFileSystemExtensionSettingsRoute {
        route(for: ProcessInfo.processInfo.operatingSystemVersion)
    }
}

enum RotorFSInventoryPresentationState: Equatable, Sendable {
    case loading
    case empty
    case available
    case stale
    case unavailable

    var hasCurrentTruth: Bool { self == .empty || self == .available }
}

enum RotorFSMenuLayout {
    static func maximumHeight(visibleScreenHeight: CGFloat) -> CGFloat {
        min(560, max(280, visibleScreenHeight - 48))
    }
}

struct RotorFSPendingSwitchState: Equatable, Sendable {
    private(set) var requestedValue: Bool?

    var isPending: Bool { requestedValue != nil }

    func displayedValue(fallback: Bool) -> Bool {
        requestedValue ?? fallback
    }

    mutating func begin(_ value: Bool) -> Bool {
        guard requestedValue == nil else { return false }
        requestedValue = value
        return true
    }

    mutating func complete() {
        requestedValue = nil
    }
}

enum RotorFSServiceHealth: Equatable, Sendable {
    case checking
    case ready
    case actionRequired(String)
    case unavailable(String)
    /// The App was updated and the background service from before the
    /// update is still finishing what it was doing, so this app cannot
    /// talk to it yet. Not a fault: it ends on its own, and the next poll
    /// that reaches the new service is ready.
    case updating(RotorFSServiceUpdate)

    /// The menu bar item's accessibility label reads this, so it keeps the
    /// vocabulary the rest of the app uses: Ready, Needs Attention,
    /// Unavailable.
    var title: String {
        switch self {
        case .checking: return "Checking"
        case .ready: return "Ready"
        case .actionRequired: return RotorFSReportCode.rfs145.message
        case .unavailable: return RotorFSReportCode.rfs144.message
        case .updating: return "Updating"
        }
    }

    var detail: String? {
        switch self {
        case .checking, .ready: return nil
        case .actionRequired(let detail), .unavailable(let detail):
            return detail
        case .updating(let update): return update.sentence
        }
    }

    /// Whether the service's notice is a problem — an orange triangle — or
    /// news — a blue circle, as while RotorFS is still checking.
    var isProblem: Bool {
        switch self {
        case .checking, .ready, .updating: return false
        case .actionRequired, .unavailable: return true
        }
    }

    /// This app is a copy from before an update: it was replaced on disk
    /// while it ran, so it cannot use the background service that answers
    /// — the new one, which refuses it — and only quitting RotorFS and
    /// opening it again helps (RFS-376). Login Items would only restart the
    /// new service.
    static let applicationReplaced = RotorFSServiceHealth.actionRequired(
        "\(RotorFSReportCode.rfs376.message) \(RotorFSReportCode.rfs376.recovery)")
}

/// What a background service from before an update is still waiting for,
/// as its marker counts it. The App's own volumes come first: they are
/// the ones the person here can eject.
enum RotorFSServiceUpdate: Equatable, Sendable {
    /// A RotorFS volume on this Mac is still mounted.
    case localVolumes
    /// Another Mac is using a folder this Mac shares.
    case anotherMac
    /// Nothing here or on another Mac holds the service, and what it says
    /// has not lasted `finishingWindow`: the moment before it restarts, or
    /// something that ends on its own.
    case finishing
    /// Nothing here or on another Mac holds the service, yet what it says
    /// has lasted longer: something only a restart clears, which the
    /// service gets to on its own within minutes, and Login Items now.
    case stalled

    /// How long the marker may say the same thing, with no volume and no
    /// other Mac in it, before the App stops calling it the last moment.
    /// The service rewrites the marker whenever its count changes, so its
    /// time is how long it has said this.
    static let finishingWindow: TimeInterval = 60

    init(localVolumes: Int, inboundSessions: Int, unchangedFor: TimeInterval) {
        if localVolumes > 0 {
            self = .localVolumes
        } else if inboundSessions > 0 {
            self = .anotherMac
        } else if unchangedFor < Self.finishingWindow {
            self = .finishing
        } else {
            self = .stalled
        }
    }

    /// RFS-375 with the catalog's recovery, with the recovery variant for
    /// another Mac, or with RFS-366's Login Items recovery once nothing
    /// that ends on its own seems to be left; the last moment is a
    /// transient line with no code.
    static let anotherMacRecovery =
        "Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it."
    static let finishingLine = "Finishing the update…"

    var sentence: String {
        let entry = RotorFSReportCode.rfs375
        switch self {
        case .localVolumes: return "\(entry.message) \(entry.recovery)"
        case .anotherMac: return "\(entry.message) \(Self.anotherMacRecovery)"
        case .finishing: return Self.finishingLine
        case .stalled:
            return "\(entry.message) \(RotorFSReportCode.rfs366.recovery)"
        }
    }
}

enum RotorFSRunState: String, Equatable, Sendable {
    case starting
    case running
    case stopping
    case stopped
    case failed

    var title: String {
        switch self {
        case .starting: return "Starting"
        case .running: return "Sharing"
        case .stopping: return "Stopping"
        case .stopped: return RotorFSReportCode.rfs310.message
        case .failed: return RotorFSReportCode.rfs145.message
        }
    }

    /// The same state as a connection to another Mac's folder says it: a
    /// connection is Connected or Not Connected, never Running or Stopped.
    var connectionTitle: String {
        switch self {
        case .starting: return "Connecting…"
        case .running: return "Connected"
        case .stopping: return "Disconnecting…"
        case .stopped: return "Not connected"
        case .failed: return RotorFSReportCode.rfs145.message
        }
    }

    var isTransitioning: Bool { self == .starting || self == .stopping }
}

/// What a Mac is, from the model code it advertised (`hw.model`, such as
/// "Mac15,14"). macOS declares a type for every Mac model it knows, under
/// the tag class `com.apple.device-model-code`: the type conforms to its
/// family's, and its icon is Finder's picture of the model. A code this
/// Mac's macOS declares no Mac for — a newer model, a model name sent
/// in place of a code ("Mac Studio (2025)"), another device's code — or no
/// code at all is a Mac of no family it knows.
enum RotorFSMacFamily: Equatable, Sendable {
    case macStudio
    case macMini
    case macBook
    case iMac
    case macPro
    case mac

    private static let families: [(String, RotorFSMacFamily)] = [
        ("com.apple.macstudio", .macStudio), ("com.apple.macmini", .macMini),
        ("com.apple.mac.laptop", .macBook), ("com.apple.imac", .iMac),
        ("com.apple.macpro", .macPro),
    ]

    init(modelCode: String?) {
        guard let type = Self.modelType(modelCode) else {
            self = .mac
            return
        }
        self = Self.families.first { identifier, _ in
            UTType(identifier).map { type.conforms(to: $0) } ?? false
        }?.1 ?? .mac
    }

    /// The type macOS declares for the Mac model `code`, such as
    /// `com.apple.macstudio-2025` for "Mac15,14"; nil for a code it does
    /// not declare, or declares for a device that is not a Mac.
    static func modelType(_ code: String?) -> UTType? {
        guard let code, !code.isEmpty,
              let type = UTType(
                tag: code, tagClass: UTTagClass(
                    rawValue: "com.apple.device-model-code"),
                conformingTo: nil),
              type.isDeclared, let mac = macType, type.conforms(to: mac)
        else { return nil }
        return type
    }

    /// A Mac of no particular model, whose icon is macOS's picture of one.
    static let macType = UTType("com.apple.mac")

    /// The family's SF Symbol, for the places macOS tints: the menu bar
    /// extra's rows draw a Mac with it, where the window draws its picture.
    var symbolName: String {
        switch self {
        case .macStudio: return "macstudio"
        case .macMini: return "macmini"
        case .macBook: return "macbook"
        case .macPro: return "macpro.gen3"
        case .iMac, .mac: return "desktopcomputer"
        }
    }
}

enum RotorFSTransport: String, Equatable, Hashable, Sendable {
    case rdma
    case authenticatedTCP = "authenticated_tcp"

    /// The link a session over this transport runs on, in the words the
    /// Connections view uses, where the session names no link of its own: anything
    /// that is not the cable is the network.
    var linkTitle: String {
        switch self {
        case .rdma: return "Thunderbolt"
        case .authenticatedTCP: return "Network"
        }
    }

    var title: String {
        switch self {
        case .rdma: return "Thunderbolt RDMA"
        case .authenticatedTCP: return "Authenticated TCP"
        }
    }

    /// The route by the name the Connections view uses for it: the cable, or the
    /// network, with no protocol.
    var shortTitle: String {
        switch self {
        case .rdma: return "Thunderbolt"
        case .authenticatedTCP: return "Network"
        }
    }

    init?(serviceValue: String) {
        self.init(rawValue: serviceValue.lowercased())
    }
}

extension RotorFSLinkClass {
    /// The link by the name the Connections view uses for it. An unknown link has no
    /// name of its own, so the transport that reached it speaks for it —
    /// the one name every surface prints for a route nothing named, kept
    /// here rather than as a fallback beside each reader.
    var routeTitle: String {
        switch self {
        case .thunderbolt: return "Thunderbolt"
        case .ethernet: return "Ethernet"
        case .wifi: return "Wi-Fi"
        case .unknown: return RotorFSTransport.authenticatedTCP.shortTitle
        }
    }
}

/// The route that reaches an online trusted Mac: the link the Mac is
/// named under, the name that link is printed by, and one entry per
/// folder this Mac has open from it. `RotorFSUISnapshot.route(_:)` is the
/// only writer, so the line under a Mac's name in the Connections view, the menu
/// and the details popover are readings of one value rather than rules
/// that could drift.
struct RotorFSMacRoute: Equatable, Sendable {
    /// The link the Mac is named under: the best one any of its open
    /// folders runs over.
    let link: RotorFSLinkClass
    /// The name `link` is printed by, as `routeLink` names it with the
    /// link.
    let title: String
    /// One entry per open folder, each folder's own link, best first. The
    /// count is how many folders are open, so the row's sentence cannot
    /// say two numbers from two populations: an inbound session is a
    /// folder of this Mac's being read, not a folder this Mac has open.
    let folderLinks: [RotorFSLinkClass]

    var openFolders: Int { folderLinks.count }

    /// How many of a Mac's folders are open, and, while none is, how many
    /// are still in Finder waiting for an eject. The line under a Mac's
    /// name in the Connections view prints it for folders waiting for an eject.
    static func openFoldersLine(_ count: Int, toEject: Int) -> String {
        if count == 0, toEject > 0 {
            return toEject == 1 ? "1 folder to eject" : "\(toEject) folders to eject"
        }
        switch count {
        case 0: return "No folders open"
        case 1: return "1 folder open"
        default: return "\(count) folders open"
        }
    }
}

/// What macOS says about RotorFS notifications, as the Agent reports it in
/// the service status. The Agent posts them, so its bundle is the one the
/// system authorizes; a center opened in the App would answer for the App.
/// Settings acts on the two answers its own switch would otherwise read on
/// over: `denied`, a system that drops every banner, and `notDetermined`, a
/// system nobody has asked.
enum RotorFSNotificationAuthorization: String, Equatable, Sendable {
    case authorized
    case denied
    case notDetermined
    case provisional

    init?(serviceValue: String) {
        self.init(rawValue: serviceValue)
    }
}

/// Peer epochs are the only trust authority presented by the UI. A
/// connection's live `trustState` string is diagnostic runtime text and is
/// never used to authorize a UI action.
enum RotorFSTrustState: Equatable, Sendable {
    case prepared
    case activePendingConfirmation
    case active
    case revoking
    case revoked
    case unavailable

    init(_ state: RotorFSTrustedPeerState) {
        switch state {
        case .prepared: self = .prepared
        case .activePendingConfirmation: self = .activePendingConfirmation
        case .active: self = .active
        case .revoking: self = .revoking
        case .revoked: self = .revoked
        }
    }

    var title: String {
        switch self {
        case .prepared: return "Pairing incomplete"
        case .activePendingConfirmation: return "Confirming pairing"
        case .active: return "Paired"
        case .revoking: return "Unpairing"
        case .revoked: return "Unpaired"
        case .unavailable: return "Pairing status unavailable"
        }
    }

    /// The mark a row or a card draws for the state. A state the app
    /// cannot read wears a shield with a slash rather than the obvious
    /// half-filled one, which is `prepared`'s and sits in the same place
    /// on the same kind of card; the equally obvious
    /// `questionmark.shield` is not a name the system symbol set holds,
    /// so it would draw nothing at all where a shield is meant to stand.
    var systemImage: String {
        switch self {
        case .prepared: return "shield.lefthalf.filled"
        case .activePendingConfirmation: return "clock.badge.exclamationmark"
        case .active: return "checkmark.shield.fill"
        case .revoking: return "xmark.shield"
        case .revoked: return "xmark.shield.fill"
        case .unavailable: return "shield.slash"
        }
    }

    var isTrusted: Bool {
        self == .active
    }

}

enum RotorFSIdentityState: String, Equatable, Sendable {
    case configured
    case notConfigured = "not_configured"
    case inaccessible
    case unavailable

    var title: String {
        switch self {
        case .configured: return "Identity ready"
        case .notConfigured: return "Identity not set up"
        case .inaccessible: return "Identity unavailable"
        case .unavailable: return "Identity status unavailable"
        }
    }

    init(serviceValue: String) {
        self = Self(rawValue: serviceValue.lowercased()) ?? .unavailable
    }
}

enum RotorFSFileSystemExtensionState: Equatable, Sendable {
    case checking
    case enabled
    case requiresApproval
    case unavailable(String)

    var allowsConnections: Bool { self == .enabled }

    var title: String {
        switch self {
        case .checking: return "Checking"
        case .enabled: return "Enabled"
        case .requiresApproval: return "Needs approval"
        case .unavailable: return RotorFSReportCode.rfs144.message
        }
    }

    var detail: String? {
        switch self {
        case .checking, .enabled: return nil
        case .requiresApproval:
            return "Allow RotorFS in File System Extensions settings."
        case .unavailable(let detail): return detail
        }
    }
}

enum RotorFSAccess: String, Equatable, Hashable, Sendable {
    case readOnly = "read-only"
    case readWrite = "read-write"

    init?(serviceValue: String) {
        switch serviceValue.lowercased() {
        case "read-only", "read_only": self = .readOnly
        case "read-write", "read_write": self = .readWrite
        default: return nil
        }
    }

    init(wireValue: RotorFSWireAccess) {
        self = wireValue == .readOnly ? .readOnly : .readWrite
    }

    var title: String {
        switch self {
        case .readOnly: return "Read only"
        case .readWrite: return "Read & write"
        }
    }

    /// The same access on a control — a segment or a button — which takes
    /// title-style capitalization where a status line takes sentence case.
    var controlTitle: String {
        switch self {
        case .readOnly: return "Read Only"
        case .readWrite: return "Read & Write"
        }
    }
}

struct RotorFSIdentityPresentation: Equatable, Sendable {
    let state: RotorFSIdentityState
    let fingerprint: String?
    let detail: String?
    /// This Mac's model code ("Mac15,14"); nil when the Agent could not
    /// read it.
    let hardwareModel: String?

    init(
        state: RotorFSIdentityState, fingerprint: String?, detail: String?,
        hardwareModel: String? = nil
    ) {
        self.state = state
        self.fingerprint = fingerprint
        self.detail = detail
        self.hardwareModel = hardwareModel
    }

    /// The identity as the Agent reports it, from readiness, status, or
    /// a creation result alike.
    init(_ identity: RotorFSIdentityStatus) {
        self.init(
            state: RotorFSIdentityState(serviceValue: identity.status),
            fingerprint: identity.fingerprint, detail: identity.detail,
            hardwareModel: identity.hardwareModel)
    }
}

struct RotorFSPeerControlPresentation: Equatable, Sendable {
    let state: RotorFSRunState
    let detail: String?
}

struct RotorFSRuntimeSessionPresentation: Identifiable, Equatable, Sendable {
    let shareID: UUID
    let trustID: UUID
    let clientFingerprint: String
    let access: RotorFSAccess
    let transport: RotorFSTransport
    var linkClass: RotorFSLinkClass? = nil

    var id: String {
        "\(shareID.uuidString)|\(trustID.uuidString)|\(clientFingerprint)"
    }
}

struct RotorFSSharePresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let path: String
    let port: UInt16
    let access: RotorFSAccess
    let desiredState: RotorFSShareDesiredState
    let state: RotorFSRunState
    let trustedMacs: Int?
    let detail: String?
    let runtimeSessionsAvailable: Bool
    let runtimeSessionsStale: Bool
    let runtimeSessionError: String?
    let runtimeSessions: [RotorFSRuntimeSessionPresentation]

    init(
        id: UUID, name: String, path: String, port: UInt16,
        access: RotorFSAccess, desiredState: RotorFSShareDesiredState,
        state: RotorFSRunState, trustedMacs: Int?, detail: String?,
        runtimeSessionsAvailable: Bool = false,
        runtimeSessionsStale: Bool = false,
        runtimeSessionError: String? = nil,
        runtimeSessions: [RotorFSRuntimeSessionPresentation] = []
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.port = port
        self.access = access
        self.desiredState = desiredState
        self.state = state
        self.trustedMacs = trustedMacs
        self.detail = detail
        self.runtimeSessionsAvailable = runtimeSessionsAvailable
        self.runtimeSessionsStale = runtimeSessionsStale
        self.runtimeSessionError = runtimeSessionError
        self.runtimeSessions = runtimeSessions
    }

    var switchIsOn: Bool { desiredState == .running }
    var canOpenInFinder: Bool { !path.isEmpty }
    var shouldRestoreAfterFailedRemoval: Bool { desiredState == .running }
    var hasCurrentRuntimeSessionTruth: Bool {
        state == .stopped || reportsCurrentSessions
    }

    /// This share's session list describes the sessions it is serving right
    /// now. The one rule every reader of `runtimeSessions` shares: a share
    /// whose sessions were carried forward through a status the Agent could
    /// not answer still lists them, and a session that ended must not name a
    /// route, count towards a Mac's sessions, or claim bytes are moving.
    var reportsCurrentSessions: Bool {
        runtimeSessionsAvailable && !runtimeSessionsStale &&
            runtimeSessionError == nil
    }

    var failureDetail: String? {
        guard state == .failed,
              let value = detail?.trimmingCharacters(
                in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    var accessibilitySummary: String {
        let value = "\(name), shared by this Mac, \(state.title), \(access.title)"
        return failureDetail.map { "\(value), \($0)" } ?? value
    }

    /// Whether a refusal recorded against this share still describes it.
    /// Only the runtime overtakes the Agent's "no": the share the user asked
    /// to start is running, or the one they asked to stop has stopped. The
    /// saved intent is not proof — a start the Agent persisted whose runtime
    /// then failed to launch leaves the switch on and the share failed, and
    /// the reply's explanation is the one thing the row has to offer. The
    /// verb is read from the error's own step; a refusal of anything else —
    /// a removal — stands until the user dismisses it or the share is gone.
    func stillRefuses(_ error: RotorFSActionErrorPresentation) -> Bool {
        guard !state.isTransitioning else { return true }
        switch error.step {
        case "share_start": return state != .running
        case "share_stop": return state != .stopped
        default: return true
        }
    }

    func withStaleRuntimeSessions(_ error: String?) -> Self {
        Self(
            id: id, name: name, path: path, port: port, access: access,
            desiredState: desiredState, state: state,
            trustedMacs: trustedMacs, detail: detail,
            runtimeSessionsAvailable: runtimeSessionsAvailable,
            runtimeSessionsStale: runtimeSessionsAvailable,
            runtimeSessionError: error ?? runtimeSessionError,
            runtimeSessions: runtimeSessions)
    }
}

/// Who a share's switch would cut off if it were turned off now, from
/// `RotorFSUISnapshot.use(of:)`. The row's quiet line and the Stop Sharing
/// alert are both written from it, so the two cannot disagree.
enum RotorFSShareUse: Equatable, Sendable {
    /// No Mac has the folder open, or the share is not running.
    case none
    /// These Macs have it open, each named once. `canWrite` is whether any
    /// of their sessions can write: a session carries its own access, and
    /// only a Mac that can write has anything unsaved to lose.
    case macs([String], canWrite: Bool)
    /// The share is running and its session list is not current, so
    /// RotorFS cannot say that nobody has it open. `canWrite` is the
    /// share's own access, the most any session could have.
    case unknown(canWrite: Bool)

    /// "MacBook is using it.", under the share's access: one Mac by name,
    /// more by their count. Nothing while nobody has the folder open, and
    /// nothing while the sessions are unknown, which Monitoring's sessions
    /// table says in its own words.
    var note: String? {
        switch self {
        case .none, .unknown: return nil
        case .macs(let names, _):
            return names.count == 1
                ? "\(names[0]) is using it."
                : "\(names.count) computers are using it."
        }
    }

    /// The Stop Sharing alert's message: who is cut off, then what that
    /// may cost them.
    var stopMessage: String {
        let who: String
        let canWrite: Bool
        switch self {
        case .none: return ""
        case .macs(let names, let writes):
            who = names.count == 1
                ? "\(names[0]) is using this folder and will be disconnected."
                : "\(names.count) computers are using this folder and will be disconnected."
            canWrite = writes
        case .unknown(let writes):
            who = "A Mac might be using this folder, and would be disconnected."
            canWrite = writes
        }
        return canWrite
            ? "\(who) Some in-progress changes might not be saved." : who
    }
}

struct RotorFSMountPresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let peerTrustID: UUID
    let remoteShareID: UUID
    /// The visible title is always the remote share name.
    let name: String
    let peerName: String
    let shareName: String
    let mountPath: String
    let access: RotorFSAccess
    let catalogObservedAt: Date
    let state: RotorFSRunState
    let mounted: Bool
    let sessionActive: Bool
    let transport: RotorFSTransport?
    /// The local link the running route travels over, where the session
    /// proved one. It names the route the reader sees; nil is the network
    /// with no name, and is what an inventory that predates the mount
    /// carries, since only a live session can prove a link.
    let routeClass: RotorFSLinkClass?
    let trust: RotorFSTrustState
    let detail: String?
    let interruption: RotorFSConnectionInterruption?
    /// How many RDMA lanes the running session reads over, 1 to 4; nil
    /// over TCP and whenever the Agent reported none.
    let readLanes: Int?
    /// Whether the volume reads across more than one Thunderbolt link, as
    /// "Use multiple Thunderbolt links" was when it mounted and every
    /// resume of it keeps: only then can upgrading its connection add
    /// links. Nil when the Agent reported no volume.
    let multiLink: Bool?
    /// The Agent is upgrading the volume's connection to a faster link: a
    /// press, from this Mac or another window, or the Agent's own upgrade
    /// after a link came up.
    let movingToFasterLink: Bool
    /// The Agent is about to look for a faster route for this folder on its
    /// own, after an interface change, and upgrade its connection to that
    /// route if it finds one.
    let awaitsFasterLinkLook: Bool

    init(
        id: UUID, peerTrustID: UUID, remoteShareID: UUID,
        name: String, peerName: String, shareName: String,
        mountPath: String, access: RotorFSAccess,
        catalogObservedAt: Date, state: RotorFSRunState,
        mounted: Bool, sessionActive: Bool = false,
        transport: RotorFSTransport?,
        routeClass: RotorFSLinkClass?,
        trust: RotorFSTrustState, detail: String?,
        interruption: RotorFSConnectionInterruption? = nil,
        readLanes: Int? = nil,
        multiLink: Bool? = nil,
        movingToFasterLink: Bool = false,
        awaitsFasterLinkLook: Bool = false
    ) {
        self.id = id
        self.peerTrustID = peerTrustID
        self.remoteShareID = remoteShareID
        self.name = name
        self.peerName = peerName
        self.shareName = shareName
        self.mountPath = mountPath
        self.access = access
        self.catalogObservedAt = catalogObservedAt
        self.state = state
        self.mounted = mounted
        self.sessionActive = sessionActive
        self.transport = transport
        self.routeClass = routeClass
        self.trust = trust
        self.detail = detail
        self.interruption = interruption
        self.readLanes = readLanes
        self.multiLink = multiLink
        self.movingToFasterLink = movingToFasterLink
        self.awaitsFasterLinkLook = awaitsFasterLinkLook
    }

    var isMounted: Bool { mounted }
    private var failedUnprovedSessionIsActive: Bool {
        sessionActive && state == .failed && !isMounted && interruption == nil
    }
    /// The connection occupies a session or a volume, so Connect does not
    /// apply. There is no Stop to offer instead: a mounted volume is
    /// ejected in Finder, and a session with no volume ends on its own.
    var isOn: Bool {
        failedUnprovedSessionIsActive || isMounted ||
            state == .running || state == .starting
    }
    /// Connect applies once the connection is off and not tearing down;
    /// a stopping row shows its progress alone.
    var offersConnect: Bool { !isOn && !state.isTransitioning }
    /// RotorFS mounts a volume but never unmounts one, so a connection
    /// with a volume on disk is disconnected by ejecting it in Finder,
    /// the same as any other volume. The row's context menu states that
    /// where a Stop would otherwise be listed; there is no Stop that
    /// could run.
    ///
    /// `mounted` is the whole test, including while stopped. A session
    /// told to stop cannot take its volume with it, so stopped-and-mounted
    /// is a real volume the user still has to eject, not a cached path.
    var mustEjectToDisconnect: Bool { isMounted }
    /// A volume RotorFS could not prove absent is the user's to eject
    /// too: it may still be in Finder, and Connect stays fenced until it
    /// is gone.
    var mayNeedEjectToReconnect: Bool {
        interruption?.mountOutcome == .unproved
    }
    /// A start that failed and left nothing behind: no session, no
    /// volume, no interruption. The Agent's Stop verb turns exactly this
    /// row into a clean Not Connected one and refuses every other failure
    /// (mounted, live session, or a mount it could not prove absent), so
    /// this is the only state that offers to dismiss the failure.
    var canClearFailure: Bool {
        state == .failed && !sessionActive && !isMounted && interruption == nil
    }
    /// Finder can be pointed at the volume whenever one is still mounted,
    /// not only while the connection runs: a mount left behind is exactly
    /// what the user has to eject before connecting again.
    ///
    /// An unproved outcome counts too. RotorFS reports `mounted == false`
    /// there because it could not prove otherwise, while telling the user
    /// the volume may still be in Finder — so this is precisely the state
    /// where they need to go and look. Every row that says to eject can
    /// point Finder at the volume.
    var canReveal: Bool {
        (mustEjectToDisconnect || mayNeedEjectToReconnect) &&
            !mountPath.isEmpty
    }
    var ejectInstruction: String? {
        guard mustEjectToDisconnect else { return nil }
        return "\u{201C}\(name)\u{201D} is mounted. Eject it in Finder to disconnect."
    }
    var shouldRestoreAfterFailedRemoval: Bool {
        state == .starting || state == .running
    }

    var failureDetail: String? {
        guard state == .failed,
              let value = detail?.trimmingCharacters(
                in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let multiLink = RotorFSMultiLinkConnectionFailure.matching(value) {
            return multiLink.message + " " +
                (isMounted ? multiLink.reconnectRecovery : multiLink.recovery)
        }
        if RotorFSQueuePairsUnavailable.matches(value) {
            return RotorFSQueuePairsUnavailable.message + " " +
                RotorFSQueuePairsUnavailable.connectRecovery
        }
        return RotorFSActionErrorPresentation.readableMessage(value)
    }

    /// What a folder that runs says about the route it is not on: its
    /// Thunderbolt port had no RDMA queue pair to give RotorFS, because
    /// another app holds them, so the connection runs over the network.
    /// Nothing failed, and the sentence says what frees the port. The row's
    /// Use Faster Link, which a cable that is in offers, is the press its
    /// recovery names.
    var slowerRouteNote: String? {
        guard state == .running, interruption == nil,
              RotorFSQueuePairsUnavailable.matches(detail) else { return nil }
        return RotorFSQueuePairsUnavailable.message + " " +
            RotorFSQueuePairsUnavailable.recovery
    }

    /// The route by the name every drawn surface gives it — the cable,
    /// Ethernet, Wi-Fi, or the network — rather than the protocol, so
    /// VoiceOver hears what the eye reads.
    var routeTitle: String? {
        guard let transport else { return nil }
        return routeClass?.routeTitle ?? transport.shortTitle
    }

    /// What the Agent said when it stopped the connection: a stop that
    /// left the mount directory behind, or one that left the volume
    /// itself mounted and unreachable, which is the one thing a mounted
    /// row whose session ended has to say.
    var stoppedDetail: String? {
        guard state == .stopped, interruption == nil,
              let value = detail?.trimmingCharacters(
                in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    var interruptionNeedsAttention: Bool {
        guard let interruption else { return false }
        return interruption.mountOutcome != .exactAbsent
    }

    /// The volume outlived its session and the Agent can still resume it:
    /// the exact mount RotorFS proved is its own, and the Agent's own
    /// answer, carried on the status, that a Reconnect would be accepted
    /// right now. The row cannot derive the second half — what makes a
    /// resume possible is a credential broker directory that dies with
    /// the Agent that owned the mount — so it reads it rather than
    /// inferring it from the outcome.
    var interruptionIsResumable: Bool {
        guard let interruption else { return false }
        return interruption.mountOutcome == .exactPresent &&
            interruption.resumable
    }

    /// The trust the folder was reached through is gone, or is on its way
    /// out. Every verb this row could offer needs an active trust — a
    /// revoked epoch's card offers none, and the Agent refuses the
    /// presses anyway — so nothing the row says may name a Connect: what
    /// the reader does, once the volume is out of Finder, is trust the
    /// Mac again. A trust inventory the Agent could not present leaves
    /// every mount reading `.unavailable`, which is not this.
    var trustWasRemoved: Bool { trust == .revoked || trust == .revoking }

    /// What to do about an interrupted connection's volume, and what
    /// makes the folders reachable again afterwards. The volume is the
    /// mount outcome's to speak for; the way back is the trust's, and it
    /// names the Mac because the press that restores it is on that Mac's
    /// card rather than on this row.
    private func interruptionAdvice(
        _ outcome: RotorFSConnectionInterruptionMountOutcome
    ) -> String {
        let eject: String
        switch outcome {
        case .exactPresent: eject = "Eject it in Finder"
        case .unproved: eject = "If it is still in Finder, eject it"
        case .exactAbsent:
            // Nothing to eject: the way back is the whole of the advice.
            return trustWasRemoved
                ? "Pairing with \(peerName) again makes its folders available."
                : "Connect to open it again."
        }
        return trustWasRemoved
            ? "\(eject); pairing with \(peerName) again makes its folders available."
            : "\(eject), then connect again."
    }

    /// The part of an interruption a reader must not miss: a read & write
    /// session that ended may have lost changes in flight. The row draws
    /// it, since a tooltip is out of reach of the keyboard.
    var unsavedChangesWarning: String? {
        guard let interruption else { return nil }
        let endedAccess = interruption.sessionAccess.map(RotorFSAccess.init(wireValue:)) ?? access
        return endedAccess == .readWrite
            ? "Some in-progress changes might not have been saved." : nil
    }

    /// RotorFS never unmounts a volume, so the warning reports what became
    /// of the volume rather than claiming RotorFS acted on it.
    var interruptionWarning: String? {
        guard let interruption else { return nil }
        let writeWarning = unsavedChangesWarning.map { " " + $0 } ?? ""
        // A restart is RotorFS's own, not an unexpected end, and the
        // volume it left mounted is never one a Reconnect can resume.
        if interruption.cause == .agentRestarted, !trustWasRemoved {
            switch interruption.mountOutcome {
            case .exactPresent:
                return "RotorFS Connection Needs Attention. RotorFS restarted and \u{201C}\(name)\u{201D} is still mounted. Eject it in Finder, then connect again." +
                    writeWarning
            case .exactAbsent:
                return "RotorFS Connection Was Interrupted. RotorFS restarted while \u{201C}\(name)\u{201D} was open. Connect will choose its route again." +
                    writeWarning
            case .unproved:
                break
            }
        }
        switch interruption.mountOutcome {
        case .exactPresent:
            // The volume RotorFS proved is still there is the one a
            // Reconnect resumes, so the warning names that press rather
            // than the eject. Ejecting is still how the folder is
            // disconnected, which is why the sentence keeps saying so.
            //
            // Unless the Agent says it cannot resume it. The volume is
            // untouched, but the session directory that credentials it
            // died with the Agent that mounted it, and naming a press
            // that is bound to be refused is worse than naming none: the
            // eject is the whole of the way back.
            guard interruption.resumable else {
                return "RotorFS Connection Needs Attention. The connection ended and \u{201C}\(name)\u{201D} is still mounted. \(interruptionAdvice(.exactPresent))" +
                    writeWarning
            }
            // Attempts still coming on their own: nothing needs the
            // reader yet, and Reconnect is only a way to try sooner.
            if interruption.reconnectsAutomatically {
                return "RotorFS Connection Was Interrupted. The connection ended and \u{201C}\(name)\u{201D} is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect." +
                    writeWarning
            }
            return "RotorFS Connection Needs Attention. The connection ended and \u{201C}\(name)\u{201D} is still mounted. Reconnect to use it again: the volume stays in Finder, and ejecting it there is still how you disconnect." +
                writeWarning
        case .unproved:
            return "RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether \u{201C}\(name)\u{201D} is still mounted. \(interruptionAdvice(.unproved))" +
                writeWarning
        case .exactAbsent:
            // With the volume gone the long form says what a Connect
            // would do about the route, which is the one thing the short
            // line has no room for; with the trust gone there is no
            // Connect to say anything about.
            let wayBack = trustWasRemoved
                ? interruptionAdvice(.exactAbsent)
                : "Connect will choose its route again."
            return "RotorFS Connection Was Interrupted. \u{201C}\(name)\u{201D} is no longer mounted. \(wayBack)" +
                writeWarning
        }
    }

    var rowDetail: String? {
        interruptionWarning ?? stoppedDetail ?? failureDetail ?? slowerRouteNote
    }

    /// One short sentence for the folder row where the multi-sentence
    /// `interruptionWarning` stays as help text and accessibility. It
    /// still never claims RotorFS unmounted anything: a volume that may be
    /// left behind is the user's to eject.
    var attentionLine: String? {
        if let interruption {
            return RotorFSReportCode.interruptionSentence(
                interruption, trustRemoved: trustWasRemoved, mac: peerName)
        }
        return failureDetail ?? stoppedDetail ?? slowerRouteNote
    }

    var accessibilitySummary: String {
        var parts = [shareName, "from \(peerName)", state.connectionTitle, access.title]
        if isMounted {
            parts.append(mountPath.isEmpty
                ? "mounted" : "mounted at \(mountPath)")
            if let routeTitle { parts.append(routeTitle) }
            if let ejectInstruction { parts.append(ejectInstruction) }
        } else if failedUnprovedSessionIsActive {
            parts.append("connection session active")
        }
        if !trust.isTrusted { parts.append(trust.title) }
        let value = parts.joined(separator: ", ")
        return rowDetail.map { "\(value), \($0)" } ?? value
    }
}

struct RotorFSActionErrorPresentation: Equatable, Sendable {
    var reportMac: String?
    var reportRoute: RotorFSReportCode.Route = .notConnected

    func publicReport(build: String, localMac: String) -> RotorFSPublicReport? {
        guard let entry = RotorFSReportCode.matching(message) else { return nil }
        return entry.fields(build: build,
            mac: reportMac ?? entry.mac(in: message) ?? localMac,
            route: reportRoute, recovery: recovery)
    }

    let code: String
    let step: String
    let message: String
    let recovery: String
    /// The one button that carries out this error's recovery, where a
    /// setup remedy is that button. The recovery sentence tells the reader
    /// what to do; when what it asks for is a single press RotorFS already
    /// makes elsewhere, the refusal is worth offering as that press, on
    /// the row that was refused, rather than sending the reader to the
    /// sidebar to find the same button on This Mac's checklist. Most
    /// refusals ask for something no button can do and leave this nil.
    let remedy: RotorFSSetupRemedy?

    init(
        code: String, step: String, message: String, recovery: String,
        remedy: RotorFSSetupRemedy? = nil
    ) {
        self.code = code
        self.step = step
        self.message = message
        self.recovery = recovery
        self.remedy = remedy
    }

    /// This error's sentence when it may be the Agent's refusal of a
    /// Connect: a configuration refusal, or a session that failed, from
    /// any press but Reconnect's. A Connect of a folder with no saved
    /// connection is refused as a configuration error, and a saved
    /// connection's session fails with the same sentence. A Reconnect's
    /// refusal is history the row keeps as `Last reconnect attempt`, so it
    /// is never one of these.
    var connectRefusalSentence: String? {
        guard step != "connection_reconnect", step != "connection_upgrade",
              code == "invalid_configuration" || code == "connection_failed"
        else { return nil }
        return message
    }

    /// Internal diagnostic description. Never send this to the pasteboard.
    var diagnosticDescription: String {
        """
        \(stepTitle) (\(step) · \(code))
        \(message)
        \(recovery)
        """
    }

    var stepTitle: String {
        switch step {
        case "identity_creation": return "Create the RotorFS identity"
        case "helper_authentication": return "Verify the RotorFS installation"
        case "share_creation": return "Create the shared folder"
        case "share_access": return "Change shared-folder access"
        case "share_start": return "Share the folder"
        case "share_stop": return "Stop sharing the folder"
        case "share_removal": return "Remove the shared folder"
        case "peer_trust": return "Pair with the Mac"
        case "peer_connect_share": return "Connect to the shared folder"
        case "connection": return "Mount the shared folder"
        case "connection_reconnect": return "Reconnect the shared folder"
        case "connection_upgrade": return "Upgrade the connection to the shared folder"
        case "connection_failure_dismissal": return "Dismiss the failure warning"
        case "connection_interruption_dismissal":
            return "Dismiss the interruption warning"
        case "connection_removal": return "Forget the connection"
        case "trust_revocation": return "Unpair the Mac"
        case "configuration_reset": return "Reset RotorFS"
        default: return "Complete the operation"
        }
    }

    /// The Agent reports every `invalid_configuration` failure as
    /// "Invalid RotorFS configuration: <detail>". The prefix names the
    /// Agent's own error taxonomy, which no reader of a row or a banner
    /// can act on; the detail is the whole of what they can.
    static let invalidConfigurationPrefix = "Invalid RotorFS configuration: "

    /// What the Agent says when the catalog it just fetched no longer
    /// lists the share a saved connection points at, as it writes it.
    static let droppedShareDetail =
        "the authenticated peer no longer publishes this share"

    /// A message as a row, a sheet or an alert shows it: the Agent's
    /// configuration prefix dropped, and what is left capitalized and
    /// stopped so it reads as a sentence rather than as the tail of one.
    /// Most of those details are written as clause tails to follow the
    /// prefix, so without the stop they would reach the reader unfinished;
    /// the few written as whole sentences already carry theirs.
    static func readableMessage(_ message: String) -> String {
        guard message.hasPrefix(invalidConfigurationPrefix) else {
            return message
        }
        let detail = message.dropFirst(invalidConfigurationPrefix.count)
        guard let first = detail.first else { return message }
        let sentence = first.uppercased() + detail.dropFirst()
        guard let last = sentence.last,
              !Self.sentenceTerminators.contains(last) else { return sentence }
        return sentence + "."
    }

    private static let sentenceTerminators: Set<Character> =
        [".", "!", "?", "\u{2026}"]

    /// This refusal in a row's own words when it is the one the Agent
    /// gives for a folder its Mac has stopped sharing. The Agent's
    /// sentence describes its catalog check, which is not what a row that
    /// already names the folder needs, and its recovery points back at a
    /// requirement the new sentence no longer states, so both are
    /// replaced. `offersConnect` withdraws Connect from a row a fetched
    /// catalog has dropped, so what reaches this is the narrower race: a
    /// catalog this Mac believes current that the other Mac has already
    /// moved past.
    func namingDroppedShare(of macDisplayName: String) -> Self {
        // The message may already have been read for a reader, which
        // capitalizes it and stops it, so the comparison is against the
        // detail as the Agent writes it either way.
        let plain = message.lowercased().trimmingCharacters(
            in: CharacterSet(charactersIn: "."))
        guard code == "invalid_configuration",
              plain == Self.droppedShareDetail else {
            return self
        }
        return Self(
            code: code, step: step,
            message: "\(macDisplayName) no longer shares this folder.",
            recovery: "Ask \(macDisplayName) to share the folder again, or forget this saved connection.",
            remedy: remedy)
    }

    /// The Agent's answer when no route it knows reached the other Mac —
    /// not the cable, not a stored network hint, not Bonjour on any
    /// interface — in the row's own words. Now that a Connect is offered
    /// off the cable this is the ordinary failure of that press, so the
    /// row names the Mac as the card names it rather than as the trust
    /// record cached it, and says the two things that change it. There is
    /// no remedy button: a Mac that is asleep or on another network is
    /// nothing one press here can fix.
    func namingUnreachablePeer(of macDisplayName: String) -> Self {
        guard code == Self.peerUnreachableCode else { return self }
        return Self(
            code: code, step: step,
            message: "\(macDisplayName) isn’t reachable on the cable or the network.",
            recovery: "Check that \(macDisplayName) is awake and on this network, or plug the two computers together, then connect again.",
            remedy: nil)
    }

    /// What the Agent's catalog service calls that refusal.
    static let peerUnreachableCode = "peer_unreachable"
}

enum RotorFSThunderboltPeerMappingState: String, Equatable, Sendable {
    case ready
    case recentlyUnavailable = "recently_unavailable"
    case incompatibleVersion = "incompatible_version"
    case neighborUnavailable = "neighbor_unavailable"
    case bridgeMemberUnavailable = "bridge_member_unavailable"
    case rdmaUnavailable = "rdma_unavailable"
    case ambiguous
    case unavailable

    var title: String {
        switch self {
        case .ready: return "Available via Thunderbolt"
        case .recentlyUnavailable: return "No longer detected"
        case .incompatibleVersion: return "Incompatible RotorFS version"
        case .neighborUnavailable: return "Thunderbolt neighbor unavailable"
        case .bridgeMemberUnavailable: return "Thunderbolt interface unavailable"
        case .rdmaUnavailable: return "RDMA map unavailable"
        case .ambiguous: return "Thunderbolt route is ambiguous"
        case .unavailable: return RotorFSReportCode.rfs144.message
        }
    }
}

struct RotorFSPhysicalPeerPresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let address: String
    let fingerprint: String
    let controlPort: UInt16
    let bridgeMember: String?
    let rdmaDevice: String?
    let mappingState: RotorFSThunderboltPeerMappingState
    let disabledReason: String?
    let trustedPeerID: UUID?
    /// The model code the Mac advertised on the link; nil until it
    /// described one.
    let hardwareModel: String?
    /// When a Mac kept visible after leaving the link was last on it; nil
    /// while it is present.
    let lastSeenAt: Date?
    /// macOS's name for the network interface of the local port this card
    /// presents, such as `Thunderbolt 4`; nil for the bridge and for a port
    /// macOS names nothing.
    let portLabel: String?
    /// How many Thunderbolt links to this Mac folded into this one card.
    let linkCount: Int
    /// How many of them are standalone ports, which a multi-link
    /// connection reads and writes over one lane each; the bridge is not.
    let standaloneLinkCount: Int
    /// How many of them may carry folders: the links on a Thunderbolt port
    /// that neither Mac's user turned off for RotorFS.
    let folderLinkCount: Int
    /// Each usable link's two ends, as far as the scan and the other Mac
    /// have said; empty from a scan that did not say.
    let links: [RotorFSPeerLink]

    init(
        id: UUID, displayName: String, address: String, fingerprint: String,
        controlPort: UInt16, bridgeMember: String?, rdmaDevice: String?,
        mappingState: RotorFSThunderboltPeerMappingState,
        disabledReason: String?, trustedPeerID: UUID?,
        hardwareModel: String? = nil, lastSeenAt: Date? = nil,
        portLabel: String? = nil, linkCount: Int = 1,
        standaloneLinkCount: Int = 0, folderLinkCount: Int? = nil,
        links: [RotorFSPeerLink] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.address = address
        self.fingerprint = fingerprint
        self.controlPort = controlPort
        self.bridgeMember = bridgeMember
        self.rdmaDevice = rdmaDevice
        self.mappingState = mappingState
        self.disabledReason = disabledReason
        self.trustedPeerID = trustedPeerID
        self.hardwareModel = hardwareModel
        self.lastSeenAt = lastSeenAt
        self.portLabel = portLabel
        self.linkCount = linkCount
        self.standaloneLinkCount = standaloneLinkCount
        self.folderLinkCount = folderLinkCount ?? linkCount
        self.links = links
    }

    var isSelectable: Bool {
        mappingState == .ready && bridgeMember != nil && rdmaDevice != nil
    }

    /// The Mac is on the cable right now, whatever its mapping says about
    /// RDMA; a retained row for a Mac that left the link is not.
    var isPresent: Bool { mappingState != .recentlyUnavailable }

    var availabilityTitle: String {
        if trustedPeerID != nil, isSelectable {
            return "Paired · Available via Thunderbolt"
        }
        return mappingState.title
    }

    var accessibilitySummary: String {
        let summary = "\(displayName), \(availabilityTitle)"
        guard !isSelectable, let disabledReason else { return summary }
        return "\(summary), \(disabledReason)"
    }
}

struct RotorFSRemoteSharePresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let port: UInt16
    let access: RotorFSAccess
    let desiredState: RotorFSShareDesiredState
    let available: Bool
    let detail: String?

    init(
        id: UUID, name: String, port: UInt16, access: RotorFSAccess,
        desiredState: RotorFSShareDesiredState, available: Bool,
        detail: String?
    ) {
        self.id = id
        self.name = name
        self.port = port
        self.access = access
        self.desiredState = desiredState
        self.available = available
        self.detail = detail
    }

    /// One catalog row as status or a peer verb carries it.
    init(_ share: RotorFSRemoteShare) {
        self.init(
            id: share.id, name: share.name, port: share.port,
            access: RotorFSAccess(wireValue: share.access),
            desiredState: share.desiredState, available: share.available,
            detail: share.unavailableReason)
    }

    var isSelectable: Bool {
        desiredState == .running && available
    }

    /// The sentence a Connect of this folder is refused with while the
    /// catalog lists it as not served, as a row reads it. The Agent checks
    /// a catalog it has just fetched and refuses with that entry's reason,
    /// word for word, behind its configuration prefix, and the row reads
    /// it the way `readableMessage` reads every such message.
    var refusalSentence: String? {
        guard !isSelectable, let detail else { return nil }
        return RotorFSActionErrorPresentation.readableMessage(
            RotorFSActionErrorPresentation.invalidConfigurationPrefix + detail)
    }

    /// A state word, short enough for a status line: why the folder is
    /// unavailable is a sentence, and the row says it once, as its note.
    var availabilityTitle: String {
        if desiredState == .stopped { return RotorFSReportCode.rfs310.message }
        if available { return access.title }
        return RotorFSReportCode.rfs144.message
    }

    var accessibilitySummary: String {
        "\(name), \(access.title), \(availabilityTitle)"
    }
}

/// A trusted Mac's last authenticated folder list, as the Agent persisted
/// it on the trust record: the rows and the moment they were fetched.
struct RotorFSCatalogPresentation: Equatable, Sendable {
    let observedAt: Date
    let shares: [RotorFSRemoteSharePresentation]

    init(observedAt: Date, shares: [RotorFSRemoteSharePresentation]) {
        self.observedAt = observedAt
        self.shares = shares
    }

    init(_ snapshot: RotorFSPeerCatalogSnapshot) {
        self.init(
            observedAt: snapshot.observedAt,
            shares: snapshot.shares.map(RotorFSRemoteSharePresentation.init))
    }
}

struct RotorFSTrustedMacPresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let fingerprint: String
    let state: RotorFSTrustState
    let createdAt: Date
    let activatedAt: Date?
    let revokedAt: Date?
    let remoteRevocationAcknowledgedAt: Date?
    let activeSessionCount: Int?
    let sessionTransports: [RotorFSTransport]
    let sessionInventoryStale: Bool
    /// The model code the Mac advertised; nil until it described one.
    let hardwareModel: String?
    /// The folder list the Mac last served; nil until the first
    /// authenticated catalog fetch.
    let catalog: RotorFSCatalogPresentation?
    /// The newest route hint's authentication time: when this Mac last
    /// proved the peer's identity over any route.
    let lastAuthenticatedAt: Date?
    /// The link that same newest route hint authenticated over, so the two
    /// describe one contact: what this Mac's most recent proof of the
    /// peer's identity travelled. Where two routes share that moment the
    /// best-ranked link speaks, as the route title settles its own tie.
    /// Nil until a route has been recorded.
    let lastAuthenticatedLinkClass: RotorFSLinkClass?
    /// The half of a trust confirmation this epoch is still waiting on:
    /// the other Mac started it and the person here owes the answer, or
    /// this Mac started it and the other Mac's person owes it. Nil on a
    /// settled epoch, and nil on a `prepared` one that nobody is waiting
    /// on — the durable first step of a transaction the Agent resumes.
    let pendingApproval: RotorFSTrustPendingApproval?

    init(
        id: UUID, displayName: String, fingerprint: String,
        state: RotorFSTrustState, createdAt: Date, activatedAt: Date?,
        revokedAt: Date?, remoteRevocationAcknowledgedAt: Date?,
        activeSessionCount: Int?, sessionTransports: [RotorFSTransport],
        sessionInventoryStale: Bool, hardwareModel: String? = nil,
        catalog: RotorFSCatalogPresentation? = nil,
        lastAuthenticatedAt: Date? = nil,
        lastAuthenticatedLinkClass: RotorFSLinkClass? = nil,
        pendingApproval: RotorFSTrustPendingApproval? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.fingerprint = fingerprint
        self.state = state
        self.createdAt = createdAt
        self.activatedAt = activatedAt
        self.revokedAt = revokedAt
        self.remoteRevocationAcknowledgedAt = remoteRevocationAcknowledgedAt
        self.activeSessionCount = activeSessionCount
        self.sessionTransports = sessionTransports
        self.sessionInventoryStale = sessionInventoryStale
        self.hardwareModel = hardwareModel
        self.catalog = catalog
        self.lastAuthenticatedAt = lastAuthenticatedAt
        self.lastAuthenticatedLinkClass = lastAuthenticatedLinkClass
        self.pendingApproval = pendingApproval
    }

    var stateDate: Date {
        switch state {
        case .active:
            return activatedAt ?? createdAt
        case .revoking:
            return activatedAt ?? createdAt
        case .revoked:
            return revokedAt ?? activatedAt ?? createdAt
        case .prepared, .activePendingConfirmation, .unavailable:
            return createdAt
        }
    }

    var canUseTrust: Bool { state.isTrusted }
    var canRemoveTrust: Bool { state.isTrusted }
    /// The other Mac started this trust and nobody here has answered yet:
    /// the question the decision sheet asks, and the one the badge counts.
    var awaitsLocalApproval: Bool {
        state == .prepared && pendingApproval == .awaitingLocalApproval
    }
    /// This Mac started this trust and the other Mac's person has not
    /// answered yet.
    var awaitsRemoteApproval: Bool {
        state == .prepared && pendingApproval == .awaitingRemoteApproval
    }

    var remoteRevocationAcknowledgmentPending: Bool {
        state == .revoked &&
            remoteRevocationAcknowledgedAt == nil
    }

    var stateTitle: String { state.title }

    var sessionSummary: String {
        guard let activeSessionCount else {
            return "Session status unavailable"
        }
        let base = activeSessionCount == 1
            ? "1 active session"
            : "\(activeSessionCount) active sessions"
        let transports = sessionTransports.map(\.title).joined(separator: ", ")
        let value = transports.isEmpty ? base : "\(base) · \(transports)"
        return sessionInventoryStale ? "Last known: \(value)" : value
    }

    var accessibilitySummary: String {
        var parts = [displayName, stateTitle, sessionSummary]
        if remoteRevocationAcknowledgmentPending {
            parts.append("remote revocation acknowledgment pending")
        }
        return parts.joined(separator: ", ")
    }
}

/// The Change Access alert in the Connections view: the share, the one other
/// access it can take, and the share-wide consequence the alert states.
struct RotorFSAccessChangeState: Equatable, Sendable {
    let share: RotorFSSharePresentation

    var warningMessage: String {
        "The new access applies to every paired Mac. RotorFS will briefly stop only “\(share.name)” and disconnect every Mac using it. Other shared folders stay connected."
    }

    /// The access the alert offers: the one the share does not have.
    var otherAccess: RotorFSAccess {
        share.access == .readOnly ? .readWrite : .readOnly
    }

    var alertTitle: String {
        "Change “\(share.name)” to \(otherAccess.title)?"
    }

    var alertActionTitle: String { "Change to \(otherAccess.controlTitle)" }
}

struct RotorFSTrustRevocationState: Equatable, Sendable {
    let mac: RotorFSTrustedMacPresentation
    /// How many of this Mac's folders are in Finder as the alert opens,
    /// from its card. RotorFS never unmounts a volume, so an alert raised
    /// over one has one more sentence to say.
    var mountedFolderCount = 0
    /// How many saved connections this Mac's card lists as the alert
    /// opens. A Mac trusted but never connected to has none, and an alert
    /// that promised to forget them would name something the user never
    /// had.
    var savedConnectionCount = 0

    var alertTitle: String { "Unpair “\(mac.displayName)”?" }

    /// What removing trust does, for the alert under the title.
    static let consequence =
        "Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again."

    /// Removing trust also forgets this Mac's saved connections. Nothing
    /// can be opened through a revoked epoch, so a record kept behind
    /// would only return as a dead second row beside the live one once
    /// the two Macs trust each other again; the alert says so rather than
    /// letting the user discover the rows gone.
    static let forgottenConnections =
        "RotorFS also forgets the saved connections to folders on this Mac."

    /// Added while a volume from this Mac is mounted. Removing trust ends
    /// the sessions; the volume stays in Finder until the user ejects it,
    /// and an alert that promised every folder closes would otherwise be
    /// contradicted by the Finder window still on screen afterwards. Its
    /// saved connection is the record RotorFS cannot forget either, and
    /// naming it keeps the sentence before this one true of the row the
    /// user is left looking at; the Agent forgets it once it sees the
    /// eject.
    static let mountedConsequence =
        "A folder still in Finder stays, with its saved connection, until you eject it."

    /// The alert's message: what removing trust does, then the records it
    /// forgets where the Mac has any, then the volume it cannot take out
    /// of Finder. A mounted folder is a saved connection, so the last
    /// sentence never appears without the one before it.
    var message: String {
        var sentences = [Self.consequence]
        if savedConnectionCount > 0 {
            sentences.append(Self.forgottenConnections)
        }
        if mountedFolderCount > 0 {
            sentences.append(Self.mountedConsequence)
        }
        return sentences.joined(separator: " ")
    }
}

enum RotorFSDestructiveConfirmation: Identifiable, Equatable, Sendable {
    /// `use` is who has the folder open as the alert goes up: removing
    /// the share cuts them off as surely as the switch does, so the alert
    /// says so first.
    case removeShare(RotorFSSharePresentation, use: RotorFSShareUse = .none)
    case forgetConnection(RotorFSMountPresentation)
    /// A share's switch turned off while a Mac has the folder open, or
    /// may have. A share nobody is using stops without asking.
    case stopShare(RotorFSSharePresentation, use: RotorFSShareUse)

    func reportContext(localMac: String) -> (mac: String, route: RotorFSReportCode.Route) {
        switch self {
        case .removeShare, .stopShare: return (localMac, .notConnected)
        case .forgetConnection(let mount):
            let route = RotorFSReportCode.Route(
                transport: mount.transport?.rawValue ?? mount.interruption?.previousTransport,
                routeClass: mount.routeClass?.rawValue)
            return (mount.peerName, route)
        }
    }

    var id: String {
        switch self {
        case .removeShare(let share, _): return "remove-share-\(share.id)"
        case .forgetConnection(let mount): return "forget-connection-\(mount.id)"
        case .stopShare(let share, _): return "stop-share-\(share.id)"
        }
    }

    var title: String {
        switch self {
        case .removeShare(let share, _):
            return "Remove “\(share.name)” from shared folders?"
        case .forgetConnection(let mount):
            return mount.mustEjectToDisconnect
                ? "Eject “\(mount.shareName)” first."
                : "Forget the connection to “\(mount.shareName)”?"
        case .stopShare(let share, _):
            return "Stop sharing “\(share.name)”?"
        }
    }

    /// An alert whose only affirmative button is guaranteed to fail is a
    /// trap, so a mounted connection offers no Forget until it is ejected.
    var destructiveIsAvailable: Bool {
        switch self {
        case .removeShare, .stopShare: return true
        case .forgetConnection(let mount):
            return !mount.mustEjectToDisconnect
        }
    }

    var destructiveTitle: String {
        switch self {
        case .removeShare: return "Remove Share"
        case .forgetConnection: return "Forget Connection"
        case .stopShare: return "Stop Sharing"
        }
    }

    var message: String {
        switch self {
        case .stopShare(_, let use):
            return use.stopMessage
        case .removeShare(let share, let use):
            let consequence = "RotorFS will stop sharing “\(share.name)” and remove only this saved share. The folder, its files, and the pairing between the two computers remain unchanged."
            return use == .none
                ? consequence : "\(use.stopMessage) \(consequence)"
        case .forgetConnection(let mount):
            // Forgetting stops the connection first, and a mounted one
            // stops only by being ejected, so lead with the state of the
            // volume instead of promising a disconnect and then refusing.
            if mount.mustEjectToDisconnect {
                return "“\(mount.shareName)” is still mounted. Eject it in Finder, then forget the connection. The pairing between the two computers and the remote files remain unchanged."
            }
            return "RotorFS will remove only this saved connection. The pairing between the two computers and the remote files remain unchanged."
        }
    }
}

enum RotorFSActivityKind: Equatable, Sendable {
    case information
    case success
    case warning
    case failure
}

struct RotorFSActivityEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let kind: RotorFSActivityKind
    let message: String

    init(
        id: UUID = UUID(), timestamp: Date = Date(),
        kind: RotorFSActivityKind, message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.message = message
    }
}

struct RotorFSUISnapshot: Equatable, Sendable {
    var serviceHealth: RotorFSServiceHealth = .checking
    var serviceAvailable = false
    var registrationNeedsApproval = false
    var agentProcessIdentifier: Int32?
    var identity: RotorFSIdentityPresentation?
    var fileSystemExtension: RotorFSFileSystemExtensionState = .checking
    var peerControl: RotorFSPeerControlPresentation?

    var physicalPeerInventoryAvailable = false
    var physicalPeerInventoryStale = false
    /// What the last Thunderbolt scan said of itself. Read only when the
    /// scan could not report an inventory, through `physicalPeerScanFailure`.
    var physicalPeerDiscoveryDetail: String?
    /// The last Thunderbolt scan was refused for want of Local Network
    /// permission. `apply(_:)` folds it into `serviceTrouble`, so setup
    /// says so even when no listener has reported the refusal.
    var physicalPeerScanDeniedLocalNetwork = false
    var physicalPeers: [RotorFSPhysicalPeerPresentation] = []
    /// "Use multiple Thunderbolt links", as the store last read it: what a
    /// fresh Connect would use.
    var multiLinkEnabled = true

    var shareInventoryAvailable = false
    var shareInventoryStale = false
    var shares: [RotorFSSharePresentation] = []
    var mountInventoryAvailable = false
    var mountInventoryStale = false
    var mounts: [RotorFSMountPresentation] = []
    var trustInventoryAvailable = false
    var trustInventoryStale = false
    var trustedMacs: [RotorFSTrustedMacPresentation] = []

    var inventoryError: String?
    /// What the service says is wrong with *itself*: an inventory it could
    /// not read, a peer control that is not listening, a reply about the
    /// service that failed outright, or the Agent no longer answering. A
    /// folder that failed to start, a connection that dropped and a row's
    /// own Start or Stop the Agent refused are not this — they are the
    /// rows' own trouble, said on the rows — so the setup checklist can
    /// ask this and leave background sharing done while a row is in
    /// trouble. Nil while the service has nothing to report about itself.
    var serviceTrouble: String?
    /// Set while the Agent's last answer said its configuration is damaged
    /// or from a newer RotorFS: the one state Background sharing offers
    /// Reset RotorFS… in. It is the Agent's own verdict, so it goes with
    /// the service — nil while the Agent is not answering.
    var configurationProblem: RotorFSConfigurationProblem?
    /// Whether Reset RotorFS… is offered: a configuration the Agent says
    /// it cannot read, while the Agent is answering. Every surface that
    /// says the configuration-problem sentence asks this — the checklist
    /// and the menu bar's notice — because the sentence names the button.
    var offersConfigurationReset: Bool {
        serviceAvailable && configurationProblem != nil
    }
    var lastUpdated: Date?
    /// An online trusted Mac's catalog is browsed again no more often than
    /// this. The browse is also what rewrites the trust's route hints, so
    /// the store's throttle and the wired sentence that rests on those
    /// hints being rewritten read one number.
    static let catalogRefreshInterval: TimeInterval = 15
    /// How old the newest route hint may be and still say a route is
    /// there. See `hasCurrentRouteProof(_:)`.
    static let wiredRouteProofInterval: TimeInterval =
        catalogRefreshInterval * 3
    /// A paired Mac that is not online is asked for its folders no more
    /// often than this, to learn whether the network reaches it. Nothing
    /// scans Ethernet or Wi-Fi as the Thunderbolt scan scans the cable, so
    /// the asking is the only way such a Mac is found with no folder open.
    /// It is slower than the browse of an online Mac because a Mac that is
    /// away costs the Agent's peer queue a whole failed walk each time.
    static let presenceProbeInterval: TimeInterval = 60
    /// This Mac's name as System Settings shows it, from
    /// `Host.current().localizedName`; the store sets it once.
    var localDisplayName: String?
    /// What macOS told the Agent about notification delivery, from the
    /// last status reply that carried an answer. Nil until one does.
    var notificationAuthorization: RotorFSNotificationAuthorization?

    /// Something is moving bytes right now in either direction: a
    /// connection to another Mac's folder that is running over a route
    /// nothing current denies, or another Mac's live session on a folder
    /// this Mac shares. The quit notice (`RotorFSQuitNotice`) reads it,
    /// with the shares' switches, to tell whether anything stays on after
    /// RotorFS quits. Only current truth counts.
    ///
    /// Both halves ask for current truth first. `markInventoriesStale()`
    /// keeps the rows the Agent last described — a stale mount still reads
    /// running, and a stale share still carries the sessions it had — so
    /// without these gates a connection that ended with the service would
    /// still count as live while every card reads Not connected.
    ///
    /// `countsAsLiveConnection(_:)` is the connection half's whole rule.
    /// A volume the Agent has not reaped over a cable a current scan says
    /// is gone moves nothing, so it does not count.
    var hasLiveConnection: Bool {
        (mountInventoryState.hasCurrentTruth &&
            mounts.contains { countsAsLiveConnection($0) }) ||
            shares.contains {
                $0.reportsCurrentSessions && !$0.runtimeSessions.isEmpty
            }
    }

    var shareInventoryState: RotorFSInventoryPresentationState {
        inventoryState(
            available: shareInventoryAvailable, stale: shareInventoryStale,
            count: shares.count)
    }

    var mountInventoryState: RotorFSInventoryPresentationState {
        inventoryState(
            available: mountInventoryAvailable, stale: mountInventoryStale,
            count: mounts.count)
    }

    var trustInventoryState: RotorFSInventoryPresentationState {
        inventoryState(
            available: trustInventoryAvailable, stale: trustInventoryStale,
            count: trustedMacs.count)
    }

    /// This Mac has recorded a trust at some point, removed ones
    /// included: the Agent keeps a revoked record as a tombstone and
    /// deletes only epochs that never activated, so this outlives the
    /// cards — removing the last trust removes the last paired Mac's card,
    /// not this.
    ///
    /// A record read once answers for good, a stale inventory included:
    /// the rows the Agent last described are still evidence of a trust
    /// this Mac has had, and asking for current truth here would promise a
    /// first Mac again through every outage. Only a snapshot that has never
    /// read the inventory has nothing to go on — `apply(_:)` leaves
    /// `trustedMacs` empty until one is available — and that is the state
    /// the promise is for.
    var hasEverTrustedAMac: Bool { !trustedMacs.isEmpty }

    /// The service's own sentence, wherever a surface reports one. It
    /// reads the health and nothing else: `inventoryError` is what the
    /// last reply's status said, and a service that has since stopped
    /// answering has no current inventory verdict to report — reading it
    /// first would leave the menu quoting an inventory error under a card
    /// that already says the service is gone.
    ///
    /// The health counts the rows' trouble too, so the menu bar glyph
    /// wears its badge for a folder that failed; the notice is the
    /// service's own sentence alone, and a folder's or a share's failure
    /// is said once, on its row, rather than again above the list in the
    /// Agent's raw words.
    var notice: String? {
        switch serviceHealth {
        case .checking: return "Checking the RotorFS service."
        case .actionRequired:
            // One sentence for the step wherever it is said: the menu's
            // notice and This Mac's checklist item.
            return awaitsLocalNetworkPermission
                ? RotorFSLocalNetworkPermission.setupDetail : serviceTrouble
        case .unavailable(let detail): return detail
        case .updating(let update): return update.sentence
        case .ready: return nil
        }
    }

    /// The button under the menu's notice: the remedy of the setup step
    /// the notice asks for. The menu draws no checklist, so without it
    /// the sentence names a switch and offers no way to its page.
    var noticeRemedy: RotorFSSetupRemedy? {
        if offersConfigurationReset { return .resetConfiguration }
        if registrationNeedsApproval { return .openLoginItemsSettings }
        if awaitsLocalNetworkPermission { return .openLocalNetworkSettings }
        return nil
    }

    /// The service answers and its own trouble is Local Network
    /// permission, from a listener or from the scan. A step the person
    /// takes in System Settings, not a failure: nothing here can retry it.
    var awaitsLocalNetworkPermission: Bool {
        serviceAvailable &&
            serviceTrouble == RotorFSLocalNetworkPermission.guidance
    }

    /// What a list with no rows draws in place of them. Only an inventory
    /// that is current and holds nothing is empty: one the Agent has not
    /// described yet is loading, and one it could not describe is
    /// unavailable — the rows it would have listed may well still exist.
    /// Saying "none" through an outage contradicts the service notice
    /// beside it and makes saved rows look deleted.
    static let loadingPlaceholder = "Loading…"
    static let sharesUnavailablePlaceholder = RotorFSReportCode.rfs141.message
    static let macsUnavailablePlaceholder = RotorFSReportCode.rfs103.message
    static let sessionsUnavailablePlaceholder = RotorFSReportCode.rfs142.message
    /// Monitoring's own words for a share list confirmed empty. Its
    /// sessions table is about this Mac's folders, so the line names this
    /// Mac.
    static let analyticsNoSharesLine = "This Mac shares no folders yet."
    /// What a list of the other Macs draws once the trust records have
    /// been read and hold none. The menu and the Connections view list the
    /// same Macs, so they say it in the same words from one home, and
    /// `macsPlaceholder(empty:)` is the one rule that chooses between it
    /// and the two states that are not emptiness.
    static let noOtherMacLine =
        "No other Mac yet. Plug one in with Thunderbolt."
    /// What the two lists say while macOS has not been told to allow
    /// background sharing. Nothing has been read and nothing has failed:
    /// the checklist asks for the step, and these lines only say what
    /// the step brings. Neither invites a pairing or says a list is
    /// empty, since a Mac paired for months whose switch was turned off
    /// reads them too.
    static let macsAwaitingSetupLine =
        "Turn on Background sharing to find other computers."
    static let sharesAwaitingSetupLine =
        "Turn on Background sharing to share folders."
    /// The line the "Shared from this Mac" list draws instead of folder
    /// rows, or nil while `shares` is the truth and the rows speak for
    /// themselves. `empty` is the surface's own words for a list confirmed
    /// empty; the menu and the Connections view's card differ only there, and
    /// read one rule for the two states that are not emptiness.
    ///
    /// `awaitingSetup` is the surface's line while macOS has not been
    /// told to allow background sharing. Only the menu bar panel has
    /// one: This Mac's card draws the checklist then, and Monitoring's
    /// table lists sessions, which that line does not describe.
    func sharesPlaceholder(
        empty: String, awaitingSetup: String? = nil
    ) -> String? {
        guard shares.isEmpty else { return nil }
        if registrationNeedsApproval, let awaitingSetup {
            return awaitingSetup
        }
        return Self.placeholder(
            for: shareInventoryState, empty: empty,
            unavailable: Self.sharesUnavailablePlaceholder)
    }

    /// The same rule for the list of other Macs, whose cards come from the
    /// trust records: with that inventory loading or unreadable there is no
    /// ground to say no other Mac is known. The caller has already found it
    /// has no card to draw.
    func macsPlaceholder(empty: String) -> String {
        guard !registrationNeedsApproval else {
            return Self.macsAwaitingSetupLine
        }
        return Self.placeholder(
            for: trustInventoryState, empty: empty,
            unavailable: Self.macsUnavailablePlaceholder)
    }

    /// The same sentence for the surfaces that draw something other than a
    /// row in place of the missing list — the Connections view's dashed card — or
    /// nil while the list can be believed. Without it the Connections view would
    /// invite the user to connect another Mac, and say RotorFS is still
    /// looking, over the very snapshot whose menu reads "Other computers
    /// unavailable."
    ///
    /// Background sharing that macOS has not been told to allow is not an
    /// outage: the list was never asked for, and the card says what the
    /// step brings instead (`macsAwaitingSetupLine`).
    var macsOutage: String? {
        guard !registrationNeedsApproval else { return nil }
        switch trustInventoryState {
        case .stale, .unavailable: return Self.macsUnavailablePlaceholder
        case .loading, .empty, .available: return nil
        }
    }

    private static func placeholder(
        for state: RotorFSInventoryPresentationState, empty: String,
        unavailable: String
    ) -> String {
        switch state {
        case .loading: return loadingPlaceholder
        case .empty, .available: return empty
        case .stale, .unavailable: return unavailable
        }
    }

    static func abbreviatedPath(
        _ path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        guard path == homeDirectory || path.hasPrefix(homeDirectory + "/")
        else { return path }
        return "~" + path.dropFirst(homeDirectory.count)
    }

    private func inventoryState(
        available: Bool, stale: Bool, count: Int
    ) -> RotorFSInventoryPresentationState {
        if available {
            if stale { return .stale }
            return count == 0 ? .empty : .available
        }
        return lastUpdated == nil ? .loading : .unavailable
    }
}

extension RotorFSUISnapshot {
    /// The pairing code this Mac and the peer with `peerFingerprint` both
    /// show, as `RotorFSPairingCode.derive` produces it ("7K2F9Q"), or
    /// `nil` while this Mac's identity is not configured or either
    /// fingerprint is not canonical. The views draw it through
    /// `RotorFSPairingCode.display`; the canonical form is what Copy
    /// Pairing Code puts on the clipboard.
    func pairingCode(peerFingerprint: String) -> String? {
        guard let local = identity?.fingerprint else { return nil }
        return RotorFSPairingCode.derive(local, peerFingerprint)
    }

    /// The folder this Mac still holds on disk from a revoked epoch of the
    /// Mac behind `peerFingerprint`, named as the row that stayed behind
    /// names it. The Agent refuses to trust that Mac again while one is
    /// mounted, in either direction, so the decision sheet reads the
    /// refusal off status before anyone presses Trust.
    ///
    /// The revoked epochs are the whole test. A Mac asking to be trusted
    /// holds a `prepared` epoch here, which is never the single active
    /// epoch the Agent's fence lets through, so what the Agent would
    /// refuse is exactly a volume of this Mac's revoked or revoking
    /// epochs. The rows are read in status order, as the Agent reads its
    /// connections in the store's, so one volume is named at a time and
    /// ejecting them one at a time converges.
    func previousEpochVolume(peerFingerprint: String) -> String? {
        let previousTrustIDs = Set(
            trustedMacs.lazy.filter {
                $0.fingerprint == peerFingerprint &&
                    ($0.state == .revoked || $0.state == .revoking)
            }.map(\.id))
        guard !previousTrustIDs.isEmpty else { return nil }
        return mounts.first {
            previousTrustIDs.contains($0.peerTrustID) && $0.isMounted
        }?.shareName
    }
}

// MARK: - The Connections view: one Mac, one card

/// How a Mac earned its card. A revoked trust has no card at all.
enum RotorFSMacCardKind: Equatable, Sendable {
    /// An active trust: the card lists the Mac's folders and offers actions.
    case trusted
    /// A trust being prepared, confirmed, or removed, or a saved connection
    /// whose trust record status is unavailable: faded, no folder actions.
    case pending
    /// A Mac found on the Thunderbolt link that this Mac does not trust yet.
    case discovered
}

/// Whether a folder row still describes something the other Mac serves.
enum RotorFSMacFolderPresence: Equatable, Sendable {
    /// The Mac is online and its current catalog lists the folder, or the
    /// catalog is not newer than the connection that saved it.
    case listed
    /// The Mac is online, a catalog fetched after the connection was saved
    /// no longer lists the folder, and the connection is still saved.
    case dropped
    /// The Mac is offline; the row shows what was last known, greyed.
    case lastKnown
}

/// A Connect the other Mac's catalog turned down, as the store keeps it
/// for a row. The Agent refuses a Connect of a folder that the catalog it
/// has just fetched lists as not served, with that catalog's reason, so
/// the refusal says something about the folder's availability and nothing
/// else, and a newer catalog can answer it. The row carries the sentence
/// in up to two places: the store's own error for the press, and, for a
/// saved connection, the Agent's record of the session that failed.
struct RotorFSCatalogRefusal: Equatable, Sendable {
    /// The refusal as the row reads it: the catalog's reason.
    let sentence: String
    /// A newer catalog no longer gives that reason: it lists the folder as
    /// shared, or as not served for another reason. An answered refusal
    /// stays answered until the next press, even if the old reason comes
    /// back: the press it answered is over.
    var isAnswered = false
}

/// One folder on a Mac's card: the catalog row the Mac serves, the saved
/// connection to it, or both, keyed by the trust and the remote share so
/// the row keeps its identity from Connect through the mount and back.
/// Connection actions combine the Agent's volume readiness with the peer's
/// catalog. `offersConnect` withdraws Connect
/// from a folder the catalog no longer serves — an unavailable entry, or
/// one a newer catalog dropped — and a catalog-only row offers Connect
/// exactly when the share is selectable.
struct RotorFSMacFolderRow: Identifiable, Equatable, Sendable {
    /// The one word for a resume in flight, beside the connection's own
    /// `connectionTitle` vocabulary: what is being reconnected is a
    /// volume that never left Finder, which "Connecting…" does not say.
    static let reconnectingTitle = "Reconnecting…"
    /// The words for a Use Faster Link in flight: the folder stays in
    /// Finder and nothing was lost, so neither "Reconnecting…" nor
    /// "Connecting…" says it.
    static let upgradingTitle = "Upgrading the connection…"

    /// The row's identity: the trust the folder is reached through and the
    /// remote share, together. A Mac trusted again under a new record may
    /// still advertise the share a revoked record's saved connection points
    /// to, and those are two rows, so the share alone cannot be the
    /// identity. Stable whether or not a connection exists yet, so
    /// `pendingFolders` and `folderErrors` key on it.
    struct ID: Hashable, Sendable {
        /// The card's trust record, or the saved connection's
        /// `peerTrustID` when status has no record.
        let trustID: UUID
        let shareID: UUID
    }

    let id: ID
    let macID: String
    let macDisplayName: String
    let name: String
    let access: RotorFSAccess
    let share: RotorFSRemoteSharePresentation?
    let mount: RotorFSMountPresentation?
    let presence: RotorFSMacFolderPresence
    /// The Mac's trust is active and the service's inventories are
    /// current, so Connect and Reconnect may be offered. Not whether the
    /// Mac is reachable: RotorFS opens a folder over the cable or over
    /// authenticated TCP, and which of them is available is the Agent's
    /// answer to the press, not the card's to guess.
    let allowsActions: Bool
    /// The service is reachable and the connection inventory is current,
    /// so the verbs that act on the saved connection alone — Forget,
    /// Dismiss Failure, Dismiss Interruption — may be offered. Unlike
    /// `allowsActions` this needs no trust at all: a revoked epoch's
    /// stranded volume is forgotten from the row that stayed behind. The
    /// store re-derives the row before acting, so a press that predates a
    /// withdrawal is refused rather than sent to a service that would
    /// refuse it.
    let allowsRecordActions: Bool
    /// Thunderbolt reaches this folder's Mac while the folder itself is
    /// open over the network, by `RotorFSUISnapshot.cableIsAvailable(to:of:)`.
    /// The row states it and offers Use Faster Link (`offersUpgrade`),
    /// which upgrades the running folder's connection to the cable without
    /// an eject.
    let cableIsAvailable: Bool
    /// Ethernet reaches this folder's Mac while the folder itself runs
    /// over Wi-Fi, by `RotorFSUISnapshot.ethernetIsAvailable(to:of:)`. The
    /// same statement one rank down the link order, with the same verb.
    let ethernetIsAvailable: Bool
    /// A Connect the store started for this row and has not resolved.
    let isPending: Bool
    /// The store's own error for this row, such as a refused Connect. Kept
    /// as recorded; `activeError` decides whether it still applies.
    let error: RotorFSActionErrorPresentation?

    /// The folder reads over fewer Thunderbolt links than now reach its
    /// Mac, by `RotorFSUISnapshot.moreLinksAreAvailable(to:of:)`. A volume
    /// that reads across several links reaches the rest with Use Faster
    /// Link (`offersUpgrade`); one mounted to read over a single link keeps
    /// that through every resume, so for it the row names the eject and a
    /// new Connect instead.
    var moreLinksAreAvailable: Bool = false

    /// A recent authenticated catalog fetched after this interruption.
    /// Older evidence cannot disable a manual attempt or announce recovery.
    var hasCurrentRecoveryCatalog: Bool = false

    /// The store's record of a Connect the other Mac's catalog refused on
    /// this row, which `answeredRefusal` reads against the row's current
    /// catalog entry.
    var catalogRefusal: RotorFSCatalogRefusal? = nil

    /// A Use Faster Link the store started for this row and has not
    /// resolved, which `isUpgrading` reads.
    var isUpgradePending: Bool = false
    /// The folder is open over the network while the only cables to its
    /// Mac are on ports the user turned off for RotorFS, by
    /// `RotorFSUISnapshot.portsAreOff(to:of:)`. The row says so in place of
    /// the cable's offer, which it cannot make: Use Faster Link would find
    /// nothing faster.
    var portsAreOff: Bool = false
    /// The ports that are off are the other Mac's alone, by
    /// `RotorFSUISnapshot.portsAreOffOnOtherMacOnly(fingerprint:)`: the row
    /// then says where they are, since this Mac's Settings cannot turn them
    /// on.
    var portsAreOffOnOtherMac: Bool = false

    /// The trust the folder is reached through.
    var trustID: UUID { id.trustID }
    /// The remote share ID, which the Agent's connect verb takes.
    var shareID: UUID { id.shareID }
    var isMounted: Bool { mount?.isMounted ?? false }
    var connectionState: RotorFSRunState { mount?.state ?? .stopped }
    var connectionTitle: String { connectionState.connectionTitle }
    /// Greyed: the row shows what was last known of an offline Mac.
    var isFaded: Bool { presence == .lastKnown }
    /// The connection holds a session or a volume right now.
    var occupiesSessionOrVolume: Bool { mount?.isOn ?? false }

    /// Connect: the saved connection is off and not tearing down, or the
    /// catalog lists a selectable share with no connection yet. Never
    /// while the Mac is untrusted, and never while a Connect is already
    /// in flight — but a Mac that is not on the cable still offers it,
    /// since the route the press walks is the cable or the network.
    ///
    /// A folder the other Mac has stopped sharing offers no Connect even
    /// when a connection to it is saved: the catalog is this Mac's current
    /// word on what that Mac serves, and a Connect the peer is bound to
    /// refuse is worse than none. A row with no catalog entry at all
    /// (`share == nil`) keeps the saved connection's own rule — unless a
    /// newer catalog dropped it, which is the same fact stated by absence
    /// rather than by an unavailable entry.
    var offersConnect: Bool { !isPending && connectIsAvailable }
    /// Connect's conditions apart from a press of the row's own: what a
    /// press that waited for another folder to connect checks again when
    /// its turn comes.
    var connectIsAvailable: Bool {
        guard allowsActions, presence != .dropped else { return false }
        guard share?.isSelectable != false else { return false }
        if let mount { return mount.offersConnect }
        return share?.isSelectable ?? false
    }
    /// Reconnect: the session ended under a volume RotorFS proved is
    /// still the one it mounted, so a press resumes that volume in place
    /// rather than opening a second one. The other two outcomes are not
    /// this: a volume that is gone opens again with Connect, and one
    /// RotorFS could not prove is ejected first.
    ///
    /// A row never offers both verbs. The mount that makes this true is
    /// mounted, so `RotorFSMountPresentation.offersConnect` has already
    /// withdrawn Connect from it; the two are exclusive by that fact
    /// rather than by a rule stated twice.
    ///
    /// Gated on `allowsActions`, as Connect is: a revoked epoch's
    /// stranded row and a card whose trust is still being prepared offer
    /// nothing, and a stale inventory offers nothing either. It does not
    /// read `mount.trust`, which the model keeps as diagnostic runtime
    /// text; the Agent re-checks the epoch when the press arrives.
    ///
    /// The exact mount is necessary and not sufficient. Whether the
    /// volume can actually be resumed is the Agent's own answer, carried
    /// on the interruption: an Agent that restarted or crashed under a
    /// mounted volume adopts it and publishes it as exact and present,
    /// while the credential broker directory a resume needs died with the
    /// process that mounted it. The mount alone would offer a press on
    /// that row, and the Agent could only refuse it and say to eject.
    /// Recent catalog evidence can also withdraw the press while the peer
    /// is not serving the share; absent or expired evidence permits a retry.
    var offersReconnect: Bool { !isPending && reconnectIsAvailable }
    /// Reconnect's conditions apart from a press of the row's own, which a
    /// press that waited its turn checks again, as Connect's does.
    var reconnectIsAvailable: Bool {
        guard allowsActions, !connectionState.isTransitioning else {
            return false
        }
        guard let mount, mount.isMounted, mount.state == .failed
        else { return false }
        if hasCurrentRecoveryCatalog, share?.isSelectable != true { return false }
        return mount.interruptionIsResumable
    }
    /// Use Faster Link: the folder runs, mounted, on a route slower than
    /// one that reaches its Mac now — the network while the cable is
    /// there, Wi-Fi while Ethernet is, or fewer Thunderbolt links than
    /// reach it where the volume reads across several — so a press
    /// upgrades the running folder's connection to it without an eject.
    /// The Agent hands the volume over and resumes it over the fastest
    /// route it finds; apps using the folder see a pause, not an error.
    var offersUpgrade: Bool { !isPending && upgradeIsAvailable }
    /// Use Faster Link's conditions apart from a press of the row's own:
    /// the faster link is there and the Agent is not about to take it.
    var upgradeIsAvailable: Bool {
        fasterLinkIsThere && !awaitsAutomaticMove
    }
    /// The Agent is about to upgrade this folder's connection to the faster
    /// link the row sees: **Upgrade connections automatically** is on and
    /// the looks after the link came up are still to come. The row says
    /// RotorFS is upgrading the connection rather than offering the press
    /// the Agent is about to make; if the looks end without an upgrade, the
    /// offer comes back.
    var awaitsAutomaticMove: Bool {
        mount?.awaitsFasterLinkLook == true && fasterLinkIsThere
    }
    /// A link faster than this running folder's reaches its Mac, one its
    /// connection could be upgraded to.
    private var fasterLinkIsThere: Bool {
        guard allowsActions, let mount, mount.isMounted,
              mount.state == .running, mount.interruption == nil,
              !mount.movingToFasterLink
        else { return false }
        return cableIsAvailable || ethernetIsAvailable ||
            (moreLinksAreAvailable && mount.multiLink == true)
    }
    /// This row's folder is upgrading its connection to a faster link,
    /// under a volume that never left Finder: the store's press, which
    /// lasts until the resume that takes the handed-over volume reports
    /// ready, or the Agent's own answer, which also covers an upgrade it
    /// started after a link came up and the seconds before it starts one.
    /// It outranks `isReconnecting` for the row's words: nothing was lost.
    /// Neither says it of a later attempt on a handover whose resume
    /// failed, which is a reconnect like any other.
    var isUpgrading: Bool {
        guard let mount, mount.isMounted else { return false }
        return isUpgradePending || mount.movingToFasterLink ||
            awaitsAutomaticMove
    }
    /// A Reconnect is running on this row: the press the store holds, the
    /// Agent's own resume, or the Agent's attempts still coming on their
    /// own, over a volume that never left Finder. The row's own progress
    /// cannot be read from the connection alone — `starting` under a
    /// mounted volume is exactly this and nothing else — and the trailing
    /// spinner and the status line share the one answer, so the button
    /// cannot stay live under a press in flight.
    var isReconnecting: Bool {
        guard let mount, mount.isMounted, mount.interruption != nil else {
            return false
        }
        return isPending || mount.state == .starting || reconnectsOnItsOwn
    }
    /// The Agent says its attempts are still coming on their own:
    /// **Reconnect folders automatically** is on and the interruption's
    /// hour is not over. The row reads as reconnecting between attempts
    /// too, rather than asking for a press RotorFS is about to make, and
    /// keeps the sentence that says why under it; Reconnect Now in the
    /// row's menu tries at once rather than at the next attempt.
    var reconnectsOnItsOwn: Bool {
        guard allowsActions, let mount, mount.isMounted else { return false }
        return mount.interruption?.reconnectsAutomatically == true
    }
    var canReveal: Bool { mount?.canReveal ?? false }
    var mustEjectToDisconnect: Bool { mount?.mustEjectToDisconnect ?? false }
    var mayNeedEjectToReconnect: Bool {
        mount?.mayNeedEjectToReconnect ?? false
    }
    var canClearFailure: Bool {
        allowsRecordActions && !isPending && (mount?.canClearFailure ?? false)
    }
    /// Dismiss takes away a notice, and never a way back. An
    /// interruption a Reconnect can still resume is not only the row's
    /// warning: it is the record the press acts on, and a row that
    /// cleared it would be left with no verb at all — no Reconnect,
    /// because the record is gone, and no Connect, because the volume is
    /// still mounted — with the eject as the only way out of a warning
    /// the person meant only to tidy away. Those rows offer the Reconnect
    /// and the eject instead. A press already in flight is the same fact
    /// a moment later, and nothing may take the record from under it.
    ///
    /// Every interruption with no press behind it keeps Dismiss as it
    /// always had: a volume that is gone, one RotorFS could not prove,
    /// one a replacement Agent adopted and can only ask the reader to
    /// eject. The Agent refuses the same presses, so a row that offered
    /// one anyway would be answered rather than obeyed.
    var canDismissInterruption: Bool {
        guard allowsRecordActions, mount?.interruption != nil,
              !isReconnecting else { return false }
        return !(mount?.interruptionIsResumable ?? false)
    }
    /// Forget while the connection is not being connected: removing it
    /// under a Connect in flight would leave that Connect polling for a
    /// connection that no longer exists.
    var canForget: Bool { allowsRecordActions && !isPending && mount != nil }
    var mountPath: String? {
        guard let mount, !mount.mountPath.isEmpty else { return nil }
        return mount.mountPath
    }

    /// The statement a mounted row's context menu makes where a Stop would
    /// otherwise be listed.
    var ejectCaption: String? {
        mustEjectToDisconnect ? "Eject in Finder to disconnect" : nil
    }

    /// What a folder open over the network says while the cable is there
    /// and unused. It is an offer, not a fault, so like the more-links
    /// offer it carries no report code and is drawn as a quiet note
    /// wherever it appears. The row's Use Faster Link is the remedy, so the
    /// note only states the link. The Mac details popover says it under the
    /// route, naming the folder, so one fact reads one way wherever it is
    /// met.
    static let cableAvailableLine = "Thunderbolt is available."

    /// What a folder open over the network says while the only cables to
    /// its Mac are on ports the user turned off for RotorFS. It is the
    /// user's own choice and not a fault, so like the offers it carries no
    /// report code and is drawn as a quiet note; it names where the choice
    /// is, since the row has no button for it.
    static let portsOffLine =
        "The cable is on a Thunderbolt port that is off for RotorFS in Settings."

    /// The same, where the port that is off is the other Mac's: this Mac's
    /// Settings have nothing to change, so the line says whose do.
    static let portsOffOnOtherMacLine =
        "The cable is on a Thunderbolt port that is off for RotorFS on the other Mac."

    /// The same sentence for the wired link one rank below the cable,
    /// said to a folder running over Wi-Fi. One shape, so a reader who has
    /// met the cable's line reads this one without stopping.
    static let ethernetAvailableLine = "Ethernet is available."

    /// The same two sentences said of a Mac with more than one such
    /// folder, on a surface about the Mac, which has no button of its own:
    /// they name the folders' button. Only
    /// `RotorFSMacCardPresentation.fasterLinkLine` chooses between the
    /// forms: a folder row is always about one folder.
    static let cableAvailableLines =
        "Thunderbolt is available. Click Use Faster Link on each folder."
    static let ethernetAvailableLines =
        "Ethernet is available. Click Use Faster Link on each folder."

    /// An offer said of a Mac with one such folder, on a surface about the
    /// Mac — the details popover — where "it" would name
    /// the link: the folder is named instead, with the button that
    /// upgrades its connection to that link.
    static func offer(_ lead: String, naming folder: String) -> String {
        "\(lead) Click Use Faster Link on \u{201C}\(folder)\u{201D}."
    }

    /// The more-links offer for a volume mounted to read over one link,
    /// which keeps that through every resume: an eject and a new Connect
    /// are the only way it reads across more.
    static func ejectOffer(_ lead: String, naming folder: String) -> String {
        "\(lead) Eject \u{201C}\(folder)\u{201D} in Finder, then connect it again to use them."
    }

    /// The faster link's sentence on this row, or nothing. The cable wins
    /// where both are there: it is the fastest route RotorFS has, and Use
    /// Faster Link upgrades the folder's connection to the fastest route it
    /// finds either way, so naming the slower of two available links would
    /// undersell the press. It is a quiet line rather than an attention
    /// line: nothing is wrong with the folder.
    var fasterLinkLine: String? {
        guard !awaitsAutomaticMove else { return nil }
        if cableIsAvailable { return Self.cableAvailableLine }
        // Ethernet is an offer the row's button answers, so it is said
        // before the cable the user chose not to use.
        if ethernetIsAvailable { return Self.ethernetAvailableLine }
        if portsAreOff {
            return portsAreOffOnOtherMac
                ? Self.portsOffOnOtherMacLine : Self.portsOffLine
        }
        return ethernetIsAvailable ? Self.ethernetAvailableLine : nil
    }

    /// What a folder says while more Thunderbolt links reach its Mac than
    /// it reads over: an offer, not a fault, so it carries no code and is
    /// drawn as a quiet note wherever it appears. It has the faster link's
    /// shape, so the two offers read as one kind of line, and beside Use
    /// Faster Link it states the links alone. A volume mounted to read over
    /// one link names the eject and a new Connect instead.
    static let moreLinksLine = "More Thunderbolt links are available."
    static let moreLinksEjectLine =
        "More Thunderbolt links are available. Eject it in Finder, then connect again to use them."
    static let moreLinksLines =
        "More Thunderbolt links are available. Click Use Faster Link on each folder."
    static let moreLinksEjectLines =
        "More Thunderbolt links are available. Eject each folder in Finder, then connect it again to use them."

    var moreLinksLine: String? {
        guard moreLinksAreAvailable, !awaitsAutomaticMove else { return nil }
        return mount?.multiLink == true ? Self.moreLinksLine : Self.moreLinksEjectLine
    }

    /// The connection's progress while it changes, the access alone while
    /// mounted and connected — the volume's own, not the catalog's newer
    /// value; that the folder is in Finder is the location line's and Show
    /// in Finder's to say, and the line has to fit beside that button —
    /// "Not connected" for a mounted volume whose session ended, and after
    /// a stop the Agent explained, whose sentence is the row's attention
    /// line — a second fact on this line would not fit beside Connect in a
    /// Mac card — then what the catalog says of a folder the other Mac is
    /// not serving, otherwise the access alone.
    ///
    /// A folder the Mac has stopped sharing offers no verb at all, so
    /// without its availability the row would read as a plain "Read only"
    /// with an empty trailing edge and no reason anywhere.
    var statusLine: String {
        // A resume runs under a volume that is still mounted, so the
        // connection's own words — the access, or "Connecting…" once the
        // Agent has the session — would either say nothing was happening
        // or claim a first connect. The row has one word for it.
        if isUpgrading { return Self.upgradingTitle }
        if isReconnecting { return Self.reconnectingTitle }
        if isPending, !occupiesSessionOrVolume {
            return RotorFSRunState.starting.connectionTitle
        }
        if let mount {
            if mount.state.isTransitioning {
                return mount.state.connectionTitle
            }
            // A volume in Finder is connected only while its session
            // runs. One whose session ended — an interruption, or a stop
            // that left it mounted — is not connected, and its access
            // alone would read as healthy above the line that says what
            // happened.
            if mount.isMounted {
                return mount.state == .running
                    ? mount.access.title
                    : RotorFSMacCardPresentation.notConnectedLine
            }
            if mount.stoppedDetail != nil {
                return RotorFSMacCardPresentation.notConnectedLine
            }
        }
        // A folder the current catalog lists as stopped or unavailable
        // has no Connect; the line says what the other Mac is doing with
        // it rather than an access the user cannot reach.
        if presence == .listed, let share, !share.isSelectable {
            return share.availabilityTitle
        }
        return access.title
    }

    /// The connection is mounted and running: confirmed success, which
    /// outranks a Connect error recorded before the Agent finished, such
    /// as a timeout or a lost reply.
    var isConnected: Bool {
        guard let mount else { return false }
        return mount.isMounted && mount.state == .running
    }

    /// The store's own error while it still describes the row: not once
    /// the connection is mounted and running, which outranks a Connect
    /// error recorded before the Agent finished, and not on a last-known
    /// row that offers no verb, where nothing can be done about it until
    /// the Mac is back. The attention line and the remedy under it read
    /// this one rule, so a row never offers a button for a sentence it is
    /// not showing.
    ///
    /// A row that still offers its verb keeps its error whatever the scan
    /// says: an off-cable Connect the other Mac refused — asleep, or not
    /// on this network — is the whole of what the press produced, and a
    /// row that swallowed it would answer a press with silence.
    ///
    /// A Connect the other Mac's catalog refused is the one error a
    /// catalog can answer, and once one has, the refusal is not shown:
    /// see `answeredRefusal`.
    var activeError: RotorFSActionErrorPresentation? {
        // A refused Use Faster Link leaves the folder connected where it
        // was, which is exactly when the row has to say why RotorFS did
        // not upgrade its connection.
        guard let error,
              !isConnected || error.step == "connection_upgrade",
              !isReconnecting, !isUpgrading,
              allowsActions || presence != .lastKnown else {
            return nil
        }
        if let answeredRefusal,
           error.connectRefusalSentence == answeredRefusal.sentence {
            return nil
        }
        // The same current catalog that withdraws Reconnect must explain
        // its absence. A previous attempt and its remedy are history,
        // not evidence against this newer authenticated availability.
        if allowsActions, hasCurrentRecoveryCatalog,
           mount?.interruptionIsResumable == true, share?.isSelectable != true {
            return nil
        }
        return error
    }

    /// What the Agent's record says of a saved connection whose session
    /// failed before it mounted anything: the sentence the row shows for
    /// that failure when the store has no error of its own for the row.
    var failedStartSentence: String? {
        guard let mount, !mount.isMounted, mount.interruption == nil
        else { return nil }
        return mount.failureDetail
    }

    /// The row's catalog refusal once a newer catalog has answered it,
    /// while the row still carries it: the store's own error for the press
    /// or the failed session's record still says it. Its sentence is
    /// history then, and no line on the row repeats it. Answered is the
    /// store's `isAnswered`, or the row's current catalog entry no longer
    /// giving the reason before the store's next pass has said so.
    var answeredRefusal: RotorFSCatalogRefusal? {
        guard let catalogRefusal,
              error?.connectRefusalSentence == catalogRefusal.sentence ||
                failedStartSentence == catalogRefusal.sentence
        else { return nil }
        if catalogRefusal.isAnswered { return catalogRefusal }
        guard let share, share.refusalSentence != catalogRefusal.sentence
        else { return nil }
        return catalogRefusal
    }

    /// The button under the attention line, when the line is the store's
    /// own error and that error's recovery is one press.
    var attentionRemedy: RotorFSSetupRemedy? { activeError?.remedy }

    /// One short sentence when the row needs the user: the store's own
    /// error first, while `activeError` says it still applies, then a
    /// folder the Mac no longer shares, then why the Mac is not serving
    /// this folder, then what became of the connection. A last-known row
    /// with no verb to press is plain unless a volume may still need
    /// ejecting — while one whose verbs are live says everything a row of
    /// an online Mac would, since the press it offers is the thing the
    /// sentence is about; a failed connection without a detail still says
    /// Needs Attention. The multi-sentence `interruptionWarning` stays as
    /// help text and accessibility.
    var attentionLine: String? {
        // A press in flight, Reconnect or a Connect waiting its turn behind
        // another folder, replaces the last attempt's sentence until it
        // has its own outcome. The Agent's own attempts keep theirs: it
        // says why the row reads as reconnecting.
        if isPending || (isReconnecting && !reconnectsOnItsOwn) { return nil }
        if let activeError {
            if activeError.step == "connection_upgrade" {
                return activeError.message
            }
            return reconnectRecoveryLine == nil ? activeError.message :
                "Last reconnect attempt: \(activeError.message)"
        }
        if allowsActions, mount?.interruptionIsResumable == true {
            guard hasCurrentRecoveryCatalog else { return mount?.attentionLine }
            guard let share else { return "No longer shared by \(macDisplayName)." }
            // Served again: the Agent's attempts will take it, so the
            // row keeps saying they are coming rather than naming a press.
            if share.isSelectable {
                return reconnectsOnItsOwn ? mount?.attentionLine : nil
            }
            return share.detail ?? share.availabilityTitle
        }
        if presence == .dropped {
            return "No longer shared by \(macDisplayName)."
        }
        // A folder the other Mac lists but is not serving says so on its
        // status line, and why in its note: nothing about it is this
        // Mac's to fix, so it is not an attention line. A connection of
        // its that still needs something, a volume to eject, says that
        // below.
        guard let mount else { return nil }
        if presence == .lastKnown, !allowsActions {
            return mount.interruptionNeedsAttention ? mount.attentionLine : nil
        }
        if let answeredRefusal,
           failedStartSentence == answeredRefusal.sentence {
            return nil
        }
        if mount.state == .failed {
            return mount.attentionLine ?? mount.state.connectionTitle
        }
        return mount.attentionLine
    }
    var needsAttention: Bool { attentionLine != nil }

    /// Why a folder the other Mac lists is not being served, as a quiet
    /// note under its `Unavailable`. A folder the Mac turned off says
    /// `Not sharing` and needs no reason: that was the other Mac's choice.
    /// A resumable volume's attention line already says it, and so does
    /// the line of a Connect refused for that reason, so the note does not
    /// say it twice.
    var availabilityNote: String? {
        guard presence == .listed, let share, !share.isSelectable,
              share.desiredState != .stopped,
              mount?.interruptionIsResumable != true,
              attentionLine != share.refusalSentence else { return nil }
        return share.detail
    }

    /// The quiet note that says the other Mac serves the folder again:
    /// Connect's after a refused Connect, Reconnect's after an
    /// interruption.
    var recoveryLine: String? { connectRecoveryLine ?? reconnectRecoveryLine }

    /// A Connect the other Mac's catalog refused, once a newer catalog
    /// lists the folder as shared, with the verb the row offers: the
    /// refused folder was never opened, so there is nothing to reconnect.
    /// The note stands where the refusal stood and for as long as the row
    /// carries it, until the next press or the dismissal of the error or
    /// failure that says it, and only while the catalog serves the folder
    /// and the row offers Connect.
    private var connectRecoveryLine: String? {
        guard answeredRefusal != nil, share?.isSelectable == true,
              offersConnect else { return nil }
        return "The folder is available again. Connect to use it."
    }

    /// Availability is distinct from a successful resume: the volume still
    /// needs Reconnect, but the peer is serving the folder again.
    private var reconnectRecoveryLine: String? {
        guard !isReconnecting, allowsActions, hasCurrentRecoveryCatalog,
              mount?.interruptionIsResumable == true, share?.isSelectable == true
        else { return nil }
        return "The folder is available again. Reconnect to use it."
    }

    /// `Dismiss Error` is offered while the row carries the store's own
    /// error, except a refusal a newer catalog answered while no note
    /// stands in its place: the row says nothing a dismissal could take
    /// away.
    var offersDismissError: Bool {
        guard let error else { return false }
        guard let answeredRefusal,
              error.connectRefusalSentence == answeredRefusal.sentence
        else { return true }
        return connectRecoveryLine != nil
    }

    /// What an interrupted read & write session may have lost, under the
    /// row's own rules for saying anything about the interruption: none
    /// while a press reconnects it, and none on a row that says nothing
    /// else about it. The Agent's own attempts can take an hour, so their
    /// row keeps it.
    var unsavedChangesWarning: String? {
        guard !isReconnecting || reconnectsOnItsOwn,
              attentionLine != nil || recoveryLine != nil
        else { return nil }
        return mount?.unsavedChangesWarning
    }

    var interruptionWarning: String? {
        guard !isReconnecting || reconnectsOnItsOwn else { return nil }
        guard allowsActions, hasCurrentRecoveryCatalog,
              let mount, mount.interruptionIsResumable,
              !(reconnectsOnItsOwn && share?.isSelectable == true) else {
            return mount?.interruptionWarning
        }
        let availability: String
        if let recoveryLine {
            availability = recoveryLine
        } else if let share {
            availability = (share.detail ?? share.availabilityTitle) +
                " Reconnect will be available when \(macDisplayName) shares it again."
        } else {
            availability = "No longer shared by \(macDisplayName)."
        }
        let access = mount.interruption?.sessionAccess.map(RotorFSAccess.init(wireValue:)) ?? mount.access
        return availability + " The volume stays in Finder; eject it there to disconnect." +
            (access == .readWrite ? " Some in-progress changes might not have been saved." : "")
    }

    var accessibilitySummary: String {
        var parts = [name, "from \(macDisplayName)", statusLine]
        // The location line is drawn for the eye alone, so the label is
        // the only place a reader hears where a mounted volume is: the
        // raw path, as `RotorFSMountPresentation.accessibilitySummary`
        // speaks it, not the `~` the line abbreviates to.
        if let mount, mount.isMounted, let mountPath {
            parts.append("mounted at \(mountPath)")
            if let route = mount.routeTitle { parts.append(route) }
        }
        if presence == .lastKnown { parts.append("last known") }
        if let ejectCaption { parts.append(ejectCaption) }
        if let recoveryLine { parts.append(recoveryLine) }
        if let availabilityNote { parts.append(availabilityNote) }
        if let fasterLinkLine { parts.append(fasterLinkLine) }
        if let moreLinksLine { parts.append(moreLinksLine) }
        if let attentionLine { parts.append(attentionLine) }
        return parts.joined(separator: ", ")
    }
}

/// One Mac's card, as the Connections view's panel and the menu draw it: a
/// trusted Mac with the folders it serves, a trust in progress, or a Mac
/// discovered on the link. Pure projection of the snapshot; the store's
/// per-row pending set and errors are passed in so the projection has no
/// state of its own.
struct RotorFSMacCardPresentation: Identifiable, Equatable, Sendable {
    /// The Mac's identity fingerprint whenever the card knows one, so the
    /// same Mac keeps the same card — and the same SwiftUI identity —
    /// whether it is reached through a trust record, a discovery row, or a
    /// revoked trust's saved connection, and across a cable that comes and
    /// goes. `trust-<id>` only for a saved connection whose trust record
    /// status does not list at all, which is the one case with no
    /// fingerprint to key on.
    let id: String
    let kind: RotorFSMacCardKind
    let displayName: String
    let fingerprint: String?
    let hardwareModel: String?
    let trustID: UUID?
    let trustState: RotorFSTrustState?
    /// The half of a trust confirmation a `prepared` epoch is waiting on,
    /// as status reports it. It is what tells the two sides of one
    /// unfinished trust apart: the Mac that owes the answer, the Mac that
    /// is waiting for it, and the Mac that started a transaction nobody
    /// is waiting on and can resume it.
    var pendingApproval: RotorFSTrustPendingApproval? = nil
    /// The trust record's state date: when the trust became active for a
    /// trusted card, when it was recorded for a pending one.
    let trustedSince: Date?
    let discoveryID: UUID?
    /// The Mac is on the Thunderbolt link now, has a running connection,
    /// or is reading a folder this Mac shares.
    let isOnline: Bool
    /// When the Mac left the link, else when this Mac last authenticated
    /// it; nil while it is online, since there is nothing to report but
    /// now, and a moving value would make two projections of one unchanged
    /// snapshot unequal and defeat the views' own diffing.
    let lastSeen: Date?
    /// The six-character code both Macs show for this pair, canonical
    /// ("7K2F9Q"); nil while this Mac's identity is not configured.
    let pairingCode: String?
    /// The route that reaches an online trusted Mac now: the cable while
    /// the Mac is on it, otherwise the transport its running connections
    /// or sessions use; nil while the Mac is offline. Computed for every
    /// non-revoked trust, a pending one included, since a trust being
    /// confirmed can already have a route. It carries the link as well as
    /// its name, and how many folders are open over which link, so the
    /// card, the line under the Mac's name in the Connections view and the
    /// details popover all read one value.
    let route: RotorFSMacRoute?
    /// How many Thunderbolt links reach the Mac right now, as the current
    /// scan counts them: the bridge, and each standalone port the Mac
    /// answers on. 1 while the scan does not have it on the cable. Cables
    /// that are all members of the bridge are one link to the scan.
    var thunderboltLinks = 1
    /// A discovered Mac that can be trusted from here right now.
    let canTrust: Bool
    /// Why Connect… is disabled on a discovered card that cannot be trusted.
    let trustDisabledReason: String?
    /// The card's own folder rows may offer Connect: the Mac is trusted
    /// and online and the service's inventories are current. The card's
    /// own rows carry this as their `allowsActions`; rows reached through
    /// a revoked trust are appended after them and always carry false.
    let allowsFolderActions: Bool
    /// This Mac has read the other Mac's folder list at least once. An
    /// empty list means two different things without it: a Mac that serves
    /// nothing, and a Mac whose folders have never been read — which an
    /// inbound-only peer, online because it is reading a folder here, may
    /// well be.
    var hasCatalog = false
    let folders: [RotorFSMacFolderRow]

    /// The family's symbol, which the menu bar extra's rows draw.
    var glyph: String {
        RotorFSMacFamily(modelCode: hardwareModel).symbolName
    }
    var isTrusted: Bool { kind == .trusted }
    /// The other Mac is asking to trust this one and nobody here has
    /// answered: the card leads with Trust… rather than Connect…, since
    /// the decision is the only verb this epoch has.
    var offersTrustRequest: Bool {
        trustState == .prepared && pendingApproval == .awaitingLocalApproval
    }
    /// The unfinished transaction this Mac started and nobody is waiting
    /// on: the durable first step the Agent resumes, which Connect…
    /// offers again. A Mac waiting for the other person's answer offers
    /// nothing, and neither does the Mac that owes it.
    var offersTrustResume: Bool {
        trustState == .prepared && pendingApproval == nil
    }
    /// A card whose Mac cannot be acted on: a trust in progress, or a Mac
    /// that is not on the link. A Mac that is not paired yet is told
    /// apart by `kind`, not this: its cables on the stage are dashed.
    var isFaded: Bool { kind == .pending || !isOnline }
    /// What this card's folder rows say while RotorFS resumes a
    /// connection under a volume still in Finder: `Reconnecting…` where a
    /// row says it, else `Upgrading the connection…` where a row says
    /// that, and nil while no row is resuming. A reconnect on one row
    /// outranks an upgrade on another, since something was lost. The
    /// session has ended meanwhile, so the Mac can be offline by
    /// `isOnline` while its folder is on its way back.
    var resumeTitle: String? {
        var upgrading = false
        for row in folders {
            if row.isUpgrading {
                upgrading = true
            } else if row.isReconnecting {
                return RotorFSMacFolderRow.reconnectingTitle
            }
        }
        return upgrading ? RotorFSMacFolderRow.upgradingTitle : nil
    }
    /// How many volumes of this Mac are still in Finder: every mounted
    /// row on the card, the rows a revoked trust's saved connections add
    /// included, and with no live gate at all. That is the question the
    /// trust-revocation alert asks — a folder still in Finder stays — and
    /// it is not "folders open", which is `route?.openFolders` and counts
    /// only what a live route is carrying.
    var mountedVolumeCount: Int { folders.filter(\.isMounted).count }
    /// How many of those volumes nothing serves and nothing can resume:
    /// each waits for the user's eject in Finder before it can connect
    /// again. A volume being reconnected is on its way back, and the
    /// Agent marks it unresumable only while the press is in flight.
    /// Whether a trust request at the head of the menu bar's list already
    /// is this Mac's row there: a trust in progress that one of `requests`
    /// names, with no folder rows of its own to head. Drawn again in a
    /// block of its own, the same Mac would say the same sentence twice,
    /// one under the other. A card that still carries folder rows keeps
    /// its block, since those rows need a name over them.
    func isStoodFor(by requests: [RotorFSTrustRequestState]) -> Bool {
        guard kind == .pending, folders.isEmpty, let trustID else {
            return false
        }
        return requests.contains { $0.trustID == trustID }
    }

    var foldersToEject: Int {
        folders.filter {
            $0.isMounted && !$0.isConnected && !$0.isReconnecting &&
                !($0.mount?.interruptionIsResumable ?? false)
        }.count
    }
    /// How many saved connections this card's own trust holds, mounted or
    /// not. Removing trust forgets exactly these, so unlike
    /// `mountedVolumeCount` — which counts every volume of this Mac still
    /// in Finder, whichever epoch reached it — the count stops at the
    /// epoch the alert is about.
    var savedConnectionCount: Int {
        guard let trustID else { return 0 }
        return folders.filter {
            $0.trustID == trustID && $0.mount != nil
        }.count
    }
    var needsAttention: Bool { folders.contains(where: \.needsAttention) }
    /// What the details popover says under the route when a folder of
    /// this Mac is running over a link that is not the fastest one
    /// reaching it. The rows it is true of say the same sentence
    /// themselves, and the rule is theirs — the cable's line first, then
    /// Ethernet's — lifted to the card so one Mac says one thing.
    var fasterLinkLine: String? {
        // A folder whose connection the Agent is about to upgrade says so
        // on its own row.
        let offered = folders.filter { !$0.awaitsAutomaticMove }
        let cabled = offered.filter(\.cableIsAvailable)
        if let only = cabled.first {
            return cabled.count == 1
                ? RotorFSMacFolderRow.offer(
                    "Thunderbolt is available.", naming: only.name)
                : RotorFSMacFolderRow.cableAvailableLines
        }
        let wired = offered.filter(\.ethernetIsAvailable)
        guard let only = wired.first else { return nil }
        return wired.count == 1
            ? RotorFSMacFolderRow.offer(
                "Ethernet is available.", naming: only.name)
            : RotorFSMacFolderRow.ethernetAvailableLines
    }
    /// The more-links offer lifted to the card, for the details popover,
    /// which draws it as quietly as the folder row does.
    /// It names Use Faster Link only where every such folder reads across
    /// several links; otherwise the eject, which works for all of them.
    var moreLinksLine: String? {
        let offered = folders.filter {
            $0.moreLinksAreAvailable && !$0.awaitsAutomaticMove
        }
        guard let only = offered.first else { return nil }
        let upgradable = offered.allSatisfy { $0.mount?.multiLink == true }
        let lead = "More Thunderbolt links are available."
        if offered.count == 1 {
            return upgradable
                ? RotorFSMacFolderRow.offer(lead, naming: only.name)
                : RotorFSMacFolderRow.ejectOffer(lead, naming: only.name)
        }
        return upgradable
            ? RotorFSMacFolderRow.moreLinksLines
            : RotorFSMacFolderRow.moreLinksEjectLines
    }
    /// The code as the cards and the sheet draw it: "7K2 · F9Q".
    var pairingCodeDisplay: String? {
        pairingCode.map(RotorFSPairingCode.display)
    }

    /// The one line under the name that is not a date: nil for an online
    /// trusted Mac, whose line the view composes from `trustedSince`.
    /// What a trusted Mac nothing reaches says under its name. One
    /// string, so every surface that names such a Mac agrees.
    static let notConnectedLine = "Not connected"

    /// How a connection is ended, said wherever the app says it: the
    /// card's folder list closes with it of that Mac's folders.
    static let ejectToDisconnectLine =
        "Eject a folder in Finder to disconnect it."

    var stateLine: String? {
        switch kind {
        case .trusted:
            return isOnline ? nil : Self.notConnectedLine
        case .pending:
            return pendingStateLine
        case .discovered:
            return isOnline
                ? "On the cable · Not paired yet"
                : "No longer on the cable · Not paired yet"
        }
    }

    /// What a pending card's trust record says; a saved connection whose
    /// record status does not list reads as unavailable. `.active` cannot
    /// reach here — an active record makes a `.trusted` card — and is
    /// grouped with the unknown states as the safe answer.
    var pendingStateLine: String {
        switch trustState {
        case .prepared:
            // One `prepared` epoch reads three ways, and the mark on it is
            // what says which: the question this Mac owes, the answer this
            // Mac is waiting for, or a transaction nobody is waiting on
            // that the Agent resumes.
            switch pendingApproval {
            case .awaitingLocalApproval:
                return RotorFSTrustRequestState.stateLine
            case .awaitingRemoteApproval: return "Waiting for \(displayName)"
            case nil: return RotorFSReportCode.rfs146.message
            }
        case .activePendingConfirmation: return "Confirming pairing…"
        case .revoking: return "Unpairing…"
        case .revoked: return "Unpaired"
        case .active, .unavailable, nil: return RotorFSReportCode.rfs143.message
        }
    }

    /// The footer under the folder list.
    var folderFooter: String? {
        guard kind == .trusted else { return nil }
        if !isOnline, !folders.isEmpty {
            // The rows of an off-cable Mac keep their Connect, so this is
            // not an instruction the user has to carry out before anything
            // can happen: it is what the press will do. With no rows there
            // is no press, and what the card can say is what it knows of
            // the folders, below.
            return "Connect tries the cable first, then the network."
        }
        // The card belongs to the other Mac, and "This Mac" is this one
        // everywhere else in the app, so the sentence names the Mac it is
        // about, as the menu's placeholder already does. A Mac whose
        // catalog was never fetched — online only through a session it is
        // reading here, or with its browse still failed or throttled — has
        // folders that are unknown, not absent.
        guard folders.isEmpty else {
            return Self.ejectToDisconnectLine
        }
        return hasCatalog
            ? "\(displayName) shares no folders yet."
            : "No folders known yet."
    }

    /// The card's name, state and folders, read as one line; the views'
    /// `spokenSummary` adds the pairing code, spelled out.
    var accessibilitySummary: String {
        var parts = [displayName]
        switch kind {
        case .trusted: parts.append(isOnline ? "Paired" : "Not connected")
        case .pending: parts.append(pendingStateLine)
        case .discovered: parts.append("On the cable, not paired yet")
        }
        if kind == .trusted {
            parts.append(folders.count == 1
                ? "1 folder" : "\(folders.count) folders")
        }
        return parts.joined(separator: ", ")
    }
}

/// What the link's numbers are named after: the one trusted Mac on the
/// link where there is exactly one, `RotorFS` while none is, else how
/// many. A trusted Mac is on the link while it is online or one of its
/// folders is resuming, so a reconnect over another route keeps the Mac's
/// name rather than the app's. The window hands it to the Monitoring
/// page, which names its link by it.
enum RotorFSActivityTitle {
    static func of(cards: [RotorFSMacCardPresentation]) -> String {
        let named = cards.filter {
            $0.isTrusted && ($0.isOnline || $0.resumeTitle != nil)
        }
        switch named.count {
        case 0: return "RotorFS"
        case 1: return named[0].displayName
        default: return "\(named.count) computers"
        }
    }

    /// The words the link's state line says in place of `Not connected`
    /// while a trusted Mac's folder is resuming: its row's own words, and
    /// `Reconnecting…` where one Mac reconnects and another upgrades.
    static func resumeTitle(cards: [RotorFSMacCardPresentation]) -> String? {
        let titles = cards.filter(\.isTrusted).compactMap(\.resumeTitle)
        return titles.contains(RotorFSMacFolderRow.reconnectingTitle)
            ? RotorFSMacFolderRow.reconnectingTitle : titles.first
    }
}

/// This Mac's folders that two or more Macs are reading at once, as one
/// row. The model keeps one rate for every counter no single Mac owns and
/// not one per share, so a row per folder would have to invent a split;
/// this names each such folder and prints that one rate.
struct RotorFSSharedFolderRow: Identifiable, Equatable, Sendable {
    let shareIDs: [UUID]
    let names: [String]
    /// Distinct Macs across those shares, so the count is never one and
    /// "Macs" is never wrongly plural.
    let macCount: Int

    var title: String { names.joined(separator: ", ") }
    /// The subtitle counts the Macs rather than naming them: the sessions
    /// table under the card is where they are named.
    var subtitle: String { "Serving \(macCount) computers" }
    var id: String { shareIDs.map(\.uuidString).joined(separator: "|") }
}

/// One session this Mac's folders are serving: everything a session
/// carries, which is four cells and not six — there is no start time and
/// no per-session byte count.
struct RotorFSSessionRow: Identifiable, Equatable, Sendable {
    let shareID: UUID
    let trustID: UUID
    let folder: String
    let mac: String
    let access: String
    let transport: String

    var id: String {
        "\(shareID.uuidString.lowercased())-\(trustID.uuidString.lowercased())"
    }
}

/// What Monitoring's sessions table draws: its rows, or the one line that
/// stands in for them. Session truth is the gate — a share whose sessions
/// were carried forward through a refresh the Agent could not answer
/// describes no session that is running now — so the table says so rather
/// than listing what may already have ended.
enum RotorFSSessionsTable: Equatable, Sendable {
    case rows([RotorFSSessionRow])
    case state(String)

    /// Session truth is current and this Mac's folders are serving
    /// nobody. It is a statement about now, not an outage, which is why
    /// it is not one of the placeholder family.
    static let noSessionsLine = "No other Mac is using folders on this Mac."

    /// The single line drawn in place of rows, or nil while there are
    /// rows to draw. One reader, so the empty table and the three states
    /// cannot be drawn two different ways.
    var line: String? {
        switch self {
        case .rows(let rows): return rows.isEmpty ? Self.noSessionsLine : nil
        case .state(let line): return line
        }
    }
}

extension RotorFSUISnapshot {
    /// The Thunderbolt inventory describes the cable now: a scan has
    /// succeeded and none has failed since. After a failed scan the rows
    /// stay for the user to read, but a `.ready` row among them is last
    /// known, not present.
    var hasCurrentPhysicalPeerTruth: Bool {
        physicalPeerInventoryAvailable && !physicalPeerInventoryStale
    }

    /// Why the sidebar's Other Macs list has nothing to show when the scan
    /// itself could not run: what the last scan reported, for the
    /// placeholder that would otherwise claim RotorFS is still looking.
    /// Nil while the inventory is current, when the detail describes a
    /// scan that succeeded.
    var physicalPeerScanFailure: String? {
        guard !hasCurrentPhysicalPeerTruth else { return nil }
        return physicalPeerDiscoveryDetail
    }

    /// A current scan has the Mac with this fingerprint on the Thunderbolt
    /// link.
    func isOnLink(fingerprint: String) -> Bool {
        hasCurrentPhysicalPeerTruth && physicalPeers.contains {
            $0.isPresent && $0.fingerprint == fingerprint
        }
    }

    /// The links a card counts: the scan's own count while it has the
    /// Mac on the cable now, and 1 otherwise, so a Mac that left the cable
    /// or a scan gone stale never claims more than the one it was seen on.
    func thunderboltLinks(_ peer: RotorFSPhysicalPeerPresentation?) -> Int {
        guard let peer, isOnline(peer) else { return 1 }
        return max(1, peer.linkCount)
    }

    /// A Mac found on the link is online while a current scan has it
    /// present; a retained row for a Mac that left, or any row after a
    /// failed scan, is last known.
    func isOnline(_ peer: RotorFSPhysicalPeerPresentation) -> Bool {
        hasCurrentPhysicalPeerTruth && peer.isPresent
    }

    /// Why a discovered card cannot offer Trust while the scan is stale.
    /// RotorFS scans again on its own, so the sentence names no command.
    static let staleDiscoveryTrustDisabledReason =
        RotorFSReportCode.rfs105.message
    /// Why a discovered card cannot offer Trust while the service is away.
    static let serviceUnavailableTrustDisabledReason =
        RotorFSReportCode.rfs106.message
    /// Why no Mac can be trusted while this Mac cannot read its own trust
    /// records: a Mac that is already trusted would be offered Trust again.
    /// RotorFS reads them again on its own, so the sentence names no
    /// command, as the stale-scan one does not.
    static let trustInventoryUnavailableTrustDisabledReason =
        RotorFSReportCode.rfs107.message
    /// Why an unfinished trust cannot be finished with the Mac away.
    static let trustIncompleteOffLinkReason =
        RotorFSReportCode.rfs104.message

    /// Whether a Mac found on the link can be trusted from here right now,
    /// and why not otherwise. The discovered card's Trust and the Trust
    /// sheet's verb share this one rule, so the sheet cannot start a Trust
    /// the card would not offer: the Mac must be online by a current scan
    /// and mapped for RDMA, and the service that performs the verb must be
    /// reachable. The reason names the service first, then a stale scan,
    /// then the Mac's own mapping.
    func trustEligibility(
        of peer: RotorFSPhysicalPeerPresentation
    ) -> (canTrust: Bool, disabledReason: String?) {
        let canTrust = isOnline(peer) && peer.isSelectable &&
            serviceAvailable && trustInventoryState.hasCurrentTruth
        if canTrust { return (true, nil) }
        if !serviceAvailable {
            return (false, Self.serviceUnavailableTrustDisabledReason)
        }
        if !trustInventoryState.hasCurrentTruth {
            return (
                false, Self.trustInventoryUnavailableTrustDisabledReason)
        }
        if peer.isSelectable {
            return (false, Self.staleDiscoveryTrustDisabledReason)
        }
        return (false, peer.disabledReason ?? peer.mappingState.title)
    }

    /// The sessions this Mac's own shares are serving to `mac` right now,
    /// from the shares whose session inventory is current. A peer reading
    /// or writing a folder this Mac shares has proved its identity over a
    /// live route, in the one direction neither the cable scan nor this
    /// Mac's mounted connections can see.
    func inboundSessions(
        from mac: RotorFSTrustedMacPresentation
    ) -> [RotorFSRuntimeSessionPresentation] {
        shares.filter(\.reportsCurrentSessions)
            .flatMap(\.runtimeSessions).filter { $0.trustID == mac.id }
    }

    /// `mac` is on a folder this Mac shares right now, by a current session
    /// inventory. `isOnline(_:)` and `route(_:)` share this one test,
    /// so a Mac that is only reading here is online with a route, never
    /// "Not connected" while its bytes move.
    func hasInboundSession(from mac: RotorFSTrustedMacPresentation) -> Bool {
        !inboundSessions(from: mac).isEmpty
    }

    /// This connection is carrying a folder as far as anything current can
    /// say: the Agent has it running with a volume mounted, and nothing
    /// current denies the route it travels. The cable scan is the only
    /// witness that can deny one, since the cable is the only route it
    /// answers for: a connection counts while the scan is stale, a folder
    /// open over authenticated TCP counts even while the scan is current,
    /// and an RDMA volume counts while a current scan has its Mac on the
    /// link. What is left is the volume the Agent has not reaped yet — RDMA
    /// to a Mac a current scan has off the cable — which moves nothing.
    ///
    /// The scan speaks only about a Mac it can name, so a connection whose
    /// trust record status does not list at all is denied by nothing; a
    /// revoked record still names its Mac and is asked like any other.
    ///
    /// This is the whole of what a connection proves, and every answer
    /// about what is live reads it: `hasLiveConnection`, which the quit
    /// notice reads, and `isOnline(_:)` and `route(_:)`, which never name
    /// a cable a current scan denies. Every reader asks
    /// `mountInventoryState.hasCurrentTruth` first: a last-known inventory
    /// proves nothing at all.
    func countsAsLiveConnection(_ mount: RotorFSMountPresentation) -> Bool {
        guard mount.state == .running, mount.isMounted else { return false }
        guard hasCurrentPhysicalPeerTruth,
              let fingerprint = trustedMacs.first(where: {
                  $0.id == mount.peerTrustID
              })?.fingerprint else { return true }
        if isOnLink(fingerprint: fingerprint) { return true }
        // The cable's transport is the one the scan can deny.
        guard let transport = mount.transport else { return false }
        return transport != .rdma
    }

    /// A trusted Mac is online while a current scan has it on the
    /// Thunderbolt link, a connection to it is carrying a folder over a
    /// route the scan cannot speak for, it holds a live session on a
    /// folder this Mac shares — the one direction neither the cable scan
    /// nor this Mac's connections can see — or a route to it over the
    /// network answered a moment ago (`networkProof(_:)`), which is how a
    /// Mac on Ethernet or Wi-Fi is online with no folder open.
    ///
    /// `countsAsLiveConnection(_:)` is what a connection has to pass. A
    /// last-known connection inventory proves nothing. The card's actions
    /// and the background catalog refresh use this one test.
    ///
    /// `countingNetworkProof` is false for the one caller that must not
    /// read the last arm: the background browse with **Look for paired
    /// computers on the network** off, whose own answers would otherwise keep
    /// a Mac online, and browsed, for as long as it answered.
    func isOnline(
        _ mac: RotorFSTrustedMacPresentation, countingNetworkProof: Bool = true
    ) -> Bool {
        if isOnLink(fingerprint: mac.fingerprint) { return true }
        if hasInboundSession(from: mac) { return true }
        if countingNetworkProof, networkProof(mac) != nil { return true }
        guard mountInventoryState.hasCurrentTruth else { return false }
        return mounts.contains {
            $0.peerTrustID == mac.id && countsAsLiveConnection($0)
        }
    }

    /// The network link a route to `mac` answered on a moment ago, or nil.
    ///
    /// The evidence is the trust's newest route hint, which is written
    /// where a route authenticates: the Mac proved its identity on that
    /// link. The background browse writes one for each Mac it reaches,
    /// and it also asks the paired Macs that are not online, every
    /// `presenceProbeInterval`. The hint must be recent by the snapshot's
    /// own moment (`hasCurrentRouteProof(_:)`), so a Mac that stops
    /// answering is offline again within three browse intervals, and the
    /// trust records must be current, since a last-known record proves
    /// nothing. A hint for the cable is not read: the scan answers for
    /// the cable, and a cable just pulled out must not keep its Mac
    /// online for the age of a hint.
    func networkProof(_ mac: RotorFSTrustedMacPresentation) -> RotorFSLinkClass? {
        guard mac.state == .active, trustInventoryState.hasCurrentTruth,
              let link = mac.lastAuthenticatedLinkClass, link != .thunderbolt,
              hasCurrentRouteProof(mac) else { return nil }
        return link
    }

    /// This folder is open over the network while a current scan has its
    /// Mac on the cable: Thunderbolt is there and this connection is not
    /// on it. RotorFS chooses a route when a folder opens and keeps it
    /// until the connection is upgraded to a faster link without an
    /// eject, by Use Faster Link on the row or by the Agent on its own.
    ///
    /// Both halves are the rules the route itself is read by:
    /// `isOnLink(fingerprint:)` is what puts a Mac on the cable, and
    /// `countsAsLiveConnection(_:)` is what makes a connection a folder
    /// being carried rather than a volume the Agent has not reaped. So
    /// this can never contradict the route `route(_:)` names, and it
    /// goes as soon as either half does: the folder opened over the cable,
    /// or the cable is gone.
    ///
    /// A last-known connection inventory is asked first, as every reader
    /// of `countsAsLiveConnection(_:)` asks it: the route above would not
    /// name this folder's transport from a stale inventory, and a card
    /// whose folder actions are withdrawn for that same staleness must
    /// not be told to eject and connect again.
    func cableIsAvailable(
        to mount: RotorFSMountPresentation,
        of mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        mountInventoryState.hasCurrentTruth &&
            mount.peerTrustID == mac.id &&
            mount.transport == .authenticatedTCP &&
            isOnLink(fingerprint: mac.fingerprint) &&
            !portsAreOff(fingerprint: mac.fingerprint) &&
            countsAsLiveConnection(mount)
    }

    /// This folder is open over the network, and the cable is there but
    /// may not carry it: every link to its Mac is on a Thunderbolt port
    /// the user turned off for RotorFS on this Mac. The same reading as
    /// `cableIsAvailable(to:of:)`, with the other answer about the ports.
    func portsAreOff(
        to mount: RotorFSMountPresentation,
        of mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        mountInventoryState.hasCurrentTruth &&
            mount.peerTrustID == mac.id &&
            mount.transport == .authenticatedTCP &&
            portsAreOff(fingerprint: mac.fingerprint) &&
            countsAsLiveConnection(mount)
    }

    /// A current scan has the Mac with this fingerprint on usable
    /// Thunderbolt links, and none of them may carry folders: each is on a
    /// port the user turned off. A Mac the scan found but could not use,
    /// such as one whose RDMA device is not up, has no usable link at all,
    /// and that is not the ports' doing.
    func portsAreOff(fingerprint: String) -> Bool {
        hasCurrentPhysicalPeerTruth && physicalPeers.contains {
            $0.isPresent && $0.fingerprint == fingerprint &&
                $0.linkCount > 0 && $0.folderLinkCount == 0
        }
    }

    /// The ports that are off are all the other Mac's: this Mac has every
    /// port of those links on, so its own Settings have nothing to change.
    func portsAreOffOnOtherMacOnly(fingerprint: String) -> Bool {
        portsAreOff(fingerprint: fingerprint) && physicalPeers.contains {
            $0.isPresent && $0.fingerprint == fingerprint &&
                !$0.links.isEmpty && $0.links.allSatisfy { !$0.isOffHere }
        }
    }

    /// This folder is running over Wi-Fi while Ethernet reaches its Mac:
    /// the same fact the cable's line states, one rank down the link
    /// order. The remedy is the same and so is the reason for it — a
    /// running volume never changes route — so the row states it and
    /// offers nothing.
    ///
    /// Nothing scans for Ethernet the way the Thunderbolt scan scans for
    /// the cable, so this rests on the one wired proof the App already
    /// receives: the trust's route hints, and the newest of them in
    /// particular. A route hint is written where a route authenticates,
    /// and the background catalog browse authenticates one for each online
    /// Mac on a fifteen-second throttle, over a walk that tries wired
    /// routes before wireless ones. So `lastAuthenticatedLinkClass` being
    /// `.ethernet` says that no route has answered this Mac more recently
    /// than a wired one — proved by the same walk a fresh Connect would
    /// run, which is exactly the walk the line asks the reader to run
    /// again. A wired route that dies takes one browse to stop being
    /// named, and none of this adds a probe of its own.
    ///
    /// The age of that proof is its other half, because the browse only
    /// bounds it while the browses are answering: a Mac whose browses
    /// have stopped — the wire pulled and nothing else reachable, or the
    /// App holding its background refreshes back — writes no newer hint
    /// at all, and a hint that stopped being replaced would otherwise
    /// keep the sentence for ever. So the hint must also be recent by the
    /// snapshot's own moment, which is `hasCurrentRouteProof(_:)`.
    ///
    /// The folder's own route must be Wi-Fi by its own proof: a route
    /// whose link nothing named reads `Network`, and Ethernet cannot be
    /// called faster than something unnamed. The cable's sentence wins
    /// where both are true, which `RotorFSMacFolderRow.fasterLinkLine`
    /// settles; the two facts are kept apart here because they rest on
    /// different evidence.
    func ethernetIsAvailable(
        to mount: RotorFSMountPresentation,
        of mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        mountInventoryState.hasCurrentTruth &&
            mount.peerTrustID == mac.id &&
            mount.transport == .authenticatedTCP &&
            mount.routeClass == .wifi &&
            mac.lastAuthenticatedLinkClass == .ethernet &&
            hasCurrentRouteProof(mac) &&
            countsAsLiveConnection(mount)
    }

    /// This folder reads over fewer Thunderbolt links than now reach its
    /// Mac, and a fresh Connect would use more: the setting is on, the
    /// folder runs over RDMA on the lanes its session reported, and the
    /// current scan finds more standalone ports to that Mac — the links a
    /// multi-link connection reads over, up to four. The bridge counts in
    /// the line under the Mac's name in the Connections view but is never a lane,
    /// so it is not counted here.
    func moreLinksAreAvailable(
        to mount: RotorFSMountPresentation,
        of mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        guard multiLinkEnabled,
              mountInventoryState.hasCurrentTruth,
              mount.peerTrustID == mac.id,
              mount.transport == .rdma,
              let lanes = mount.readLanes,
              countsAsLiveConnection(mount),
              let peer = physicalPeers.first(where: {
                  $0.fingerprint == mac.fingerprint && isOnline($0)
              })
        else { return false }
        return min(peer.standaloneLinkCount, 4) > lanes
    }

    /// Whether the newest route hint is recent enough to be read as a
    /// route that is there rather than one that was there once.
    ///
    /// The moment it is read against is the snapshot's own — when this
    /// Mac last heard from the Agent — so the answer is a fact of the
    /// snapshot like every other, and never the clock at the instant a
    /// view happens to draw. The bound is three browse intervals: one
    /// interval is the throttle itself, and the rest is room for a browse
    /// that answers slowly, so an online Mac whose browses are working
    /// keeps the sentence and one whose browses have stopped answering
    /// loses it within a minute. A Mac RotorFS has never authenticated,
    /// and a snapshot from before the first status, claim nothing.
    private func hasCurrentRouteProof(
        _ mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        guard let observedAt = lastUpdated,
              let authenticatedAt = mac.lastAuthenticatedAt else {
            return false
        }
        let age = observedAt.timeIntervalSince(authenticatedAt)
        return age >= 0 && age < Self.wiredRouteProofInterval
    }

    /// The route that reaches an online trusted Mac, named by what the
    /// folders between the two Macs actually travel: the cable while any
    /// live connection or current session uses RDMA, else the link a live
    /// network connection proved it reaches the Mac over, and the network
    /// with no name where nothing proved one; the cable by a current scan
    /// alone (`isOnLink(fingerprint:)`) only while no folder is open over
    /// the network, since a cable plugged back in under a session running
    /// over Ethernet moves no bytes onto it, and a Monitoring row naming
    /// `Thunderbolt` beside Ethernet's rate would say the wrong thing about
    /// both; nil while the Mac is offline. A peer row retained after a
    /// failed scan does not prove the cable, so a Mac kept online by its
    /// running mounted connection reports that connection's route, and one
    /// kept online by a session on a folder this Mac shares reports that
    /// session's. Only the connections `isOnline(_:)` counts as live speak
    /// here, by the same `countsAsLiveConnection(_:)` — a stopped volume
    /// waiting on a Finder eject names a route nothing travels, and an
    /// unreaped RDMA volume names no cable a current scan denies — and a
    /// last-known connection inventory proves nothing, which the
    /// inbound-session path would otherwise reach past.
    ///
    /// The value carries the link as well as its name, and the link of
    /// every folder open over it, so a reader never parses the name back
    /// to learn the link.
    func route(_ mac: RotorFSTrustedMacPresentation) -> RotorFSMacRoute? {
        guard isOnline(mac) else { return nil }
        // Built here, not from `mac.sessionTransports`: the store sums
        // those from every running mounted outbound connection, whatever
        // the scan says, so an unreaped RDMA volume would name the cable
        // through that door after `countsAsLiveConnection` shut the other.
        var transports = Set<RotorFSTransport>()
        var classed: [RotorFSLinkClass] = []
        // One entry per folder this Mac has open from `mac`, the mount
        // half alone: an inbound session is a folder of this Mac's being
        // read, and counting it would make "folders open" a number from
        // two populations.
        var folderLinks: [RotorFSLinkClass] = []
        for session in inboundSessions(from: mac) {
            transports.insert(session.transport)
            if session.transport == .authenticatedTCP, let linkClass = session.linkClass {
                classed.append(linkClass)
            }
        }
        if mountInventoryState.hasCurrentTruth {
            // A running RDMA volume is the one connection the cable scan
            // speaks for, and `countsAsLiveConnection` reads it both ways:
            // a scan that denies the cable makes it a volume the Agent has
            // not reaped and leaves it out, and a scan that has the Mac on
            // the cable makes it the cable's own traffic, which names the
            // Mac ahead of a folder still running beside it over the
            // network.
            for mount in mounts
            where mount.peerTrustID == mac.id &&
                countsAsLiveConnection(mount) {
                guard let transport = mount.transport else { continue }
                transports.insert(transport)
                if transport == .authenticatedTCP {
                    // The folder runs over the link this Mac reached it
                    // over; one nothing named is the network with no
                    // name, which is the unknown link's whole meaning.
                    // Only a named link votes on which of two live routes
                    // names the Mac.
                    if let routeClass = mount.routeClass {
                        classed.append(routeClass)
                        folderLinks.append(routeClass)
                    } else {
                        folderLinks.append(.unknown)
                    }
                } else {
                    // Any other transport is counted as the cable's; the
                    // folder runs over the link the cable is.
                    folderLinks.append(.thunderbolt)
                }
            }
        }
        let named = Self.routeLink(
            transports: transports, classed: classed,
            isOnLink: isOnLink(fingerprint: mac.fingerprint),
            proved: networkProof(mac))
        return RotorFSMacRoute(
            link: named.link, title: named.title,
            folderLinks: folderLinks.sorted { $0.rank < $1.rank })
    }

    /// The link an online Mac is named under and the name it is printed
    /// by, from what its live folders and sessions travel. The cable
    /// wins wherever a route uses it. Otherwise the best-ranked class
    /// wins where two live network routes disagree, so one Mac is named
    /// once, and the cable does not speak even when a current scan has
    /// the Mac on it: those folders are not travelling it. The scan
    /// alone names the cable last, for a Mac with no folder open at all.
    private static func routeLink(
        transports: Set<RotorFSTransport>, classed: [RotorFSLinkClass],
        isOnLink: Bool, proved: RotorFSLinkClass?
    ) -> (link: RotorFSLinkClass, title: String) {
        if transports.contains(.rdma) {
            return (.thunderbolt, RotorFSTransport.rdma.shortTitle)
        }
        if transports.contains(.authenticatedTCP) {
            let best = classed.min(by: { $0.rank < $1.rank }) ?? .unknown
            return (best, best.routeTitle)
        }
        if isOnLink {
            return (.thunderbolt, RotorFSTransport.rdma.shortTitle)
        }
        // No folder is open and the Mac is not on the cable: the link a
        // route to it just answered on is the one it is reached over.
        if let proved { return (proved, proved.routeTitle) }
        return (.unknown, RotorFSLinkClass.unknown.routeTitle)
    }

    /// Folder rows may act only while the service is reachable and the
    /// connection and trust inventories are current, as the older rows
    /// gate; a stale inventory offers nothing rather than a Connect whose
    /// target might be gone.
    private var allowsFolderActionsNow: Bool {
        serviceAvailable && mountInventoryState.hasCurrentTruth &&
            trustInventoryState.hasCurrentTruth
    }

    /// The verbs that act on the saved connection alone — Forget, Dismiss
    /// Failure, Dismiss Interruption — may be offered: the service that
    /// performs them is reachable and the connection inventory is current.
    /// The Mac itself need not be, since a stranded volume is forgotten
    /// while its Mac is off the cable.
    private var allowsRecordActionsNow: Bool {
        serviceAvailable && mountInventoryState.hasCurrentTruth
    }

    /// The Mac cards: every non-revoked trust, every Mac on the link that
    /// no trust record claims, and every saved connection whose trust record
    /// is revoked or not in status, in that order. One Mac is one card,
    /// keyed by its fingerprint wherever one is known: a revoked record
    /// still names the Mac's fingerprint, so its saved connections sit on
    /// the card that represents that Mac, whether the Mac was found on the
    /// link or trusted again, and several revoked epochs of one Mac share
    /// one card. Only a connection whose trust record status does not list
    /// at all — and which therefore has no fingerprint — makes a
    /// `trust-<id>` card of its own. `pending`, `errors` and `refusals` are
    /// the store's per-row Connect state keyed by row ID.
    func macCards(
        pending: Set<RotorFSMacFolderRow.ID> = [],
        upgrading: Set<RotorFSMacFolderRow.ID> = [],
        errors: [RotorFSMacFolderRow.ID: RotorFSActionErrorPresentation] = [:],
        refusals: [RotorFSMacFolderRow.ID: RotorFSCatalogRefusal] = [:],
        now: Date = Date()
    ) -> [RotorFSMacCardPresentation] {
        // A Mac that left the link keeps a retained row for a while; when a
        // present row and a retained row share a fingerprint, the present
        // one describes the Mac.
        var peersByFingerprint: [String: RotorFSPhysicalPeerPresentation] = [:]
        for peer in physicalPeers {
            if let existing = peersByFingerprint[peer.fingerprint],
               existing.isPresent || !peer.isPresent { continue }
            peersByFingerprint[peer.fingerprint] = peer
        }
        let allowsRecordActions = allowsRecordActionsNow

        // Saved connections whose trust is revoked or not in status, by
        // trust in connection order.
        let liveTrustIDs = Set(
            trustedMacs.lazy.filter { $0.state != .revoked }.map(\.id))
        var orphanTrustIDs: [UUID] = []
        var orphanMountsByTrust: [UUID: [RotorFSMountPresentation]] = [:]
        for mount in mounts where !liveTrustIDs.contains(mount.peerTrustID) {
            if orphanMountsByTrust[mount.peerTrustID] == nil {
                orphanTrustIDs.append(mount.peerTrustID)
            }
            orphanMountsByTrust[mount.peerTrustID, default: []].append(mount)
        }
        var attachedTrustIDs = Set<UUID>()
        // The rows of every orphan trust whose record names the card's
        // fingerprint, after the card's own rows: greyed, Forget only,
        // reached through the revoked trust. A share the card lists under
        // its own trust and a revoked trust's connection to that same share
        // are two rows, since a row is the trust and the share together;
        // the card is the one place the older connection can be forgotten.
        // The ids cannot collide: the card's trust is live, no orphan
        // trust is, and `folderRows` lists each share of one trust once.
        func withAttachedRows(
            _ rows: [RotorFSMacFolderRow], fingerprint: String,
            cardID: String, displayName: String
        ) -> [RotorFSMacFolderRow] {
            var rows = rows
            for trustID in orphanTrustIDs
            where trustedMacs.contains(where: {
                $0.id == trustID && $0.fingerprint == fingerprint
            }) {
                attachedTrustIDs.insert(trustID)
                rows += Self.folderRows(
                    catalog: nil, mounts: orphanMountsByTrust[trustID] ?? [],
                    macID: cardID, macDisplayName: displayName,
                    trustID: trustID, isOnline: false, allowsActions: false,
                    allowsRecordActions: allowsRecordActions,
                    pending: pending, errors: errors)
            }
            return rows
        }

        var cards: [RotorFSMacCardPresentation] = []
        var claimedFingerprints = Set<String>()

        for mac in trustedMacs where mac.state != .revoked {
            let peer = peersByFingerprint[mac.fingerprint]
            let macMounts = mounts.filter { $0.peerTrustID == mac.id }
            let isOnline = isOnline(mac)
            let kind: RotorFSMacCardKind =
                mac.state == .active ? .trusted : .pending
            // Not `isOnline`: the Agent's route walk tries the cable
            // first and then authenticated TCP over any interface, so a
            // trusted Mac reachable only over the network is connectable,
            // and hiding the button would let a scan that answers for the
            // cable alone speak for every route. `isOnline` keeps every
            // other meaning — the card and its rows stay faded, the
            // subtitle stays "Not connected", the shield stays grey and
            // the Mac stands faint on the stage unless a cable goes to
            // it — so nothing claims a route that has not been proved;
            // the press is what proves one.
            let allowsActions = kind == .trusted && allowsFolderActionsNow
            // A faded card says nothing about a faster link either: the
            // line is about ejecting and connecting again, and a card
            // whose trust is not active offers no Connect to follow it
            // with.
            let cableAvailableShares: Set<UUID> = kind == .trusted
                ? Set(macMounts.lazy
                    .filter { cableIsAvailable(to: $0, of: mac) }
                    .map(\.remoteShareID))
                : []
            let portsOffShares: Set<UUID> = kind == .trusted
                ? Set(macMounts.lazy
                    .filter { portsAreOff(to: $0, of: mac) }
                    .map(\.remoteShareID))
                : []
            let ethernetAvailableShares: Set<UUID> = kind == .trusted
                ? Set(macMounts.lazy
                    .filter { ethernetIsAvailable(to: $0, of: mac) }
                    .map(\.remoteShareID))
                : []
            let moreLinksShares: Set<UUID> = kind == .trusted
                ? Set(macMounts.lazy
                    .filter { moreLinksAreAvailable(to: $0, of: mac) }
                    .map(\.remoteShareID))
                : []
            // A `.prepared` epoch nobody is waiting on is the one pending
            // state the user can finish: it is the durable first step of a
            // transaction the Agent resumes, so the card keeps Trust under
            // the card's own rule rather than becoming a dead end with no
            // verb. Confirming and Removing are the Agent's own work and
            // offer nothing; so are the two halves of a confirmation —
            // this Mac answers the question or waits for the answer, and
            // neither is a transaction to resume from here.
            let resumable: (canTrust: Bool, disabledReason: String?)? =
                mac.state == .prepared && mac.pendingApproval == nil
                    ? peer.map { trustEligibility(of: $0) } ?? (
                        canTrust: false,
                        disabledReason: Self.trustIncompleteOffLinkReason)
                    : nil
            let cardID = mac.fingerprint
            cards.append(RotorFSMacCardPresentation(
                id: cardID, kind: kind, displayName: mac.displayName,
                fingerprint: mac.fingerprint,
                hardwareModel: mac.hardwareModel ?? peer?.hardwareModel,
                trustID: mac.id, trustState: mac.state,
                pendingApproval: mac.pendingApproval,
                trustedSince: mac.stateDate, discoveryID: peer?.id,
                isOnline: isOnline,
                lastSeen: isOnline
                    ? nil : peer?.lastSeenAt ?? mac.lastAuthenticatedAt,
                pairingCode: pairingCode(peerFingerprint: mac.fingerprint),
                route: route(mac),
                thunderboltLinks: thunderboltLinks(peer),
                canTrust: resumable?.canTrust ?? false,
                trustDisabledReason: resumable?.disabledReason,
                allowsFolderActions: allowsActions,
                hasCatalog: mac.catalog != nil,
                folders: withAttachedRows(
                    Self.folderRows(
                        catalog: mac.catalog, mounts: macMounts,
                        macID: cardID, macDisplayName: mac.displayName,
                        trustID: mac.id,
                        // A faded card's rows fade with it: a trust in
                        // progress serves nothing, whatever the cable says.
                        isOnline: isOnline && kind == .trusted,
                        allowsActions: allowsActions,
                        allowsRecordActions: allowsRecordActions,
                        cableAvailableShares: cableAvailableShares,
                        ethernetAvailableShares: ethernetAvailableShares,
                        moreLinksShares: moreLinksShares,
                        portsOffShares: portsOffShares,
                        portsOffOnOtherMac: portsAreOffOnOtherMacOnly(
                            fingerprint: mac.fingerprint),
                        pending: pending, upgrading: upgrading,
                        errors: errors, refusals: refusals, now: now),
                    fingerprint: mac.fingerprint, cardID: cardID,
                    displayName: mac.displayName)))
            claimedFingerprints.insert(mac.fingerprint)
        }

        // A discovered Mac is on the cable only by a current scan; a stale
        // one cannot offer Trust into a Mac that may have left, and Trust
        // needs the service. `trustEligibility(of:)` is the rule. Without a
        // current trust inventory no Mac can be called untrusted at all, so
        // none is presented as discovered: an already paired Mac would get
        // a "Not paired yet" card offering Pair… beside the card its own
        // saved connection makes.
        if trustInventoryState.hasCurrentTruth {
            for peer in physicalPeers
            where peer.trustedPeerID == nil &&
                !claimedFingerprints.contains(peer.fingerprint) &&
                peersByFingerprint[peer.fingerprint]?.id == peer.id {
                let cardID = peer.fingerprint
                let isOnline = isOnline(peer)
                let (canTrust, trustDisabledReason) = trustEligibility(of: peer)
                cards.append(RotorFSMacCardPresentation(
                    id: cardID, kind: .discovered,
                    displayName: peer.displayName,
                    fingerprint: peer.fingerprint,
                    hardwareModel: peer.hardwareModel, trustID: nil,
                    trustState: nil, trustedSince: nil, discoveryID: peer.id,
                    isOnline: isOnline,
                    lastSeen: isOnline ? nil : peer.lastSeenAt,
                    pairingCode: pairingCode(peerFingerprint: peer.fingerprint),
                    route: nil, thunderboltLinks: thunderboltLinks(peer),
                    canTrust: canTrust,
                    trustDisabledReason: trustDisabledReason,
                    allowsFolderActions: false,
                    folders: withAttachedRows(
                        [], fingerprint: peer.fingerprint, cardID: cardID,
                        displayName: peer.displayName)))
                claimedFingerprints.insert(peer.fingerprint)
            }
        }

        // A saved connection whose trust is revoked and whose Mac no card
        // represents keeps a card so the connection can be forgotten; the
        // revoked record still knows the Mac, and every revoked epoch of
        // one Mac shares that Mac's card. A connection whose record status
        // does not list at all knows only what the connection cached, and
        // is the one card with no fingerprint to key on.
        var orphanCardOrder: [String] = []
        var orphansByCard: [String: [UUID]] = [:]
        for trustID in orphanTrustIDs
        where !attachedTrustIDs.contains(trustID) {
            let key = trustedMacs.first { $0.id == trustID }?.fingerprint
                ?? "trust-\(trustID.uuidString)"
            if orphansByCard[key] == nil { orphanCardOrder.append(key) }
            orphansByCard[key, default: []].append(trustID)
        }
        for cardID in orphanCardOrder {
            let trustIDs = orphansByCard[cardID] ?? []
            let records = trustIDs.compactMap { trustID in
                trustedMacs.first { $0.id == trustID }
            }
            let record = records.first
            let displayName = record?.displayName ??
                trustIDs.lazy.compactMap { orphanMountsByTrust[$0]?.first }
                    .first?.peerName ?? "Mac"
            var folders: [RotorFSMacFolderRow] = []
            for trustID in trustIDs {
                folders += Self.folderRows(
                    catalog: nil, mounts: orphanMountsByTrust[trustID] ?? [],
                    macID: cardID, macDisplayName: displayName,
                    trustID: trustID, isOnline: false, allowsActions: false,
                    allowsRecordActions: allowsRecordActions,
                    pending: pending, errors: errors)
            }
            cards.append(RotorFSMacCardPresentation(
                id: cardID, kind: .pending, displayName: displayName,
                fingerprint: record?.fingerprint,
                hardwareModel: record?.hardwareModel,
                trustID: record?.id ?? trustIDs.first,
                // A mount's own trust string is diagnostic runtime text,
                // never an authority, and a record the status does not
                // list leaves the state unknown by construction.
                trustState: record?.state ?? .unavailable,
                trustedSince: records.map(\.stateDate).max(),
                discoveryID: nil, isOnline: false, lastSeen: nil,
                pairingCode: nil, route: nil, canTrust: false,
                trustDisabledReason: nil, allowsFolderActions: false,
                folders: folders))
        }
        return cards
    }

    /// This Mac's folders that two or more Macs are reading right now, as
    /// one row, or nil while none is. The gate is exactly the one the
    /// byte counter uses: the Agent attributes a share's bytes to one Mac
    /// only while that share serves one session, so a share two Macs are
    /// reading is what the aggregate holds and no Mac's row does.
    ///
    /// A share whose session inventory was carried forward through a
    /// failed refresh contributes no row and no count: it describes no
    /// session that is running now.
    var sharedFolderRow: RotorFSSharedFolderRow? {
        let serving = shares.filter {
            $0.reportsCurrentSessions &&
                Set($0.runtimeSessions.map(\.trustID)).count >= 2
        }
        guard !serving.isEmpty else { return nil }
        let macs = Set(serving.flatMap { $0.runtimeSessions.map(\.trustID) })
        return RotorFSSharedFolderRow(
            shareIDs: serving.map(\.id), names: serving.map(\.name),
            macCount: macs.count)
    }

    /// Who turning `share` off would cut off right now. A running share
    /// whose session list is not current is `.unknown`, never `.none`:
    /// sessions carried forward through a status the Agent could not
    /// answer prove nothing either way, and that is the state in which a
    /// switch must not stop a share in silence. A share that is not
    /// running serves nobody. Otherwise the trusted Macs with a session,
    /// by name, each once, in the order the share lists them; sessions
    /// that resolve to no trusted Mac are not given an invented name, as
    /// the sessions table gives them none, but they still mean somebody is
    /// there.
    func use(of share: RotorFSSharePresentation) -> RotorFSShareUse {
        guard share.reportsCurrentSessions else {
            return share.state == .running
                ? .unknown(canWrite: share.access == .readWrite) : .none
        }
        guard !share.runtimeSessions.isEmpty else { return .none }
        var seen: Set<UUID> = []
        let names = share.runtimeSessions.compactMap { session -> String? in
            guard seen.insert(session.trustID).inserted else { return nil }
            return trustedMacs.first { $0.id == session.trustID }?.displayName
        }
        guard !names.isEmpty else {
            return .unknown(canWrite: share.access == .readWrite)
        }
        return .macs(names, canWrite: share.runtimeSessions.contains {
            $0.access == .readWrite
        })
    }

    /// What the sessions table draws, in order: an inventory with no share
    /// at all says so by the same rule every other list of this Mac's
    /// folders uses, so a list still loading or unreadable is never called
    /// "no sessions"; then a share whose session truth is not current,
    /// which speaks with the store's own sentence where it has one and with
    /// the family's placeholder where it has none; then the rows.
    ///
    /// `hasCurrentRuntimeSessionTruth` is the test, not
    /// `reportsCurrentSessions`: a stopped share serves nothing and has
    /// no sessions to describe, so it is not an outage and must not turn
    /// the whole table into one.
    var sessionsTable: RotorFSSessionsTable {
        if let placeholder = sharesPlaceholder(empty: Self.analyticsNoSharesLine) {
            return .state(placeholder)
        }
        let unanswered = shares.filter { !$0.hasCurrentRuntimeSessionTruth }
        if let sentence = unanswered.compactMap(\.runtimeSessionError).first {
            return .state(sentence)
        }
        if !unanswered.isEmpty {
            return .state(Self.sessionsUnavailablePlaceholder)
        }
        var rows: [RotorFSSessionRow] = []
        for share in shares where share.reportsCurrentSessions {
            for session in share.runtimeSessions {
                // A session whose trust resolves to no trusted Mac is
                // dropped rather than given an invented name: the store
                // already refuses a session that does not match exactly
                // one active peer, so there is nothing left to name.
                guard let mac = trustedMacs.first(where: {
                    $0.id == session.trustID
                }) else { continue }
                rows.append(RotorFSSessionRow(
                    shareID: share.id, trustID: session.trustID,
                    folder: share.name, mac: mac.displayName,
                    access: session.access.title,
                    // The session's own link where it names one, so a
                    // Mac the Connections view calls Ethernet is Ethernet here too.
                    transport: session.transport == .authenticatedTCP
                        ? session.linkClass?.routeTitle
                            ?? session.transport.linkTitle
                        : session.transport.linkTitle))
            }
        }
        return .rows(rows)
    }

    /// The catalog's rows in catalog order, each joined to its saved
    /// connection by remote share ID, then every saved connection the
    /// catalog does not list; every row is keyed by `trustID` and its
    /// share. `cableAvailableShares` and `ethernetAvailableShares` are the
    /// card's own answers to `cableIsAvailable(to:of:)` and
    /// `ethernetIsAvailable(to:of:)`, by remote share: rows reached
    /// through a revoked trust carry no folder at all and so carry
    /// neither, and no catalog refusal either, since there is no catalog
    /// to answer one.
    static func folderRows(
        catalog: RotorFSCatalogPresentation?,
        mounts: [RotorFSMountPresentation],
        macID: String, macDisplayName: String, trustID: UUID,
        isOnline: Bool, allowsActions: Bool, allowsRecordActions: Bool,
        cableAvailableShares: Set<UUID> = [],
        ethernetAvailableShares: Set<UUID> = [],
        moreLinksShares: Set<UUID> = [],
        portsOffShares: Set<UUID> = [],
        portsOffOnOtherMac: Bool = false,
        pending: Set<RotorFSMacFolderRow.ID>,
        upgrading: Set<RotorFSMacFolderRow.ID> = [],
        errors: [RotorFSMacFolderRow.ID: RotorFSActionErrorPresentation],
        refusals: [RotorFSMacFolderRow.ID: RotorFSCatalogRefusal] = [:],
        now: Date = Date()
    ) -> [RotorFSMacFolderRow] {
        var mountsByShare: [UUID: RotorFSMountPresentation] = [:]
        for mount in mounts where mountsByShare[mount.remoteShareID] == nil {
            mountsByShare[mount.remoteShareID] = mount
        }
        func hasCurrentRecoveryCatalog(_ mount: RotorFSMountPresentation?) -> Bool {
            guard let interruption = mount?.interruption, let catalog,
                  catalog.observedAt > interruption.occurredAt else { return false }
            let age = now.timeIntervalSince(catalog.observedAt)
            // Allow three browse intervals for an in-flight refresh. Expiry
            // restores the manual attempt if the peer can no longer answer.
            return age >= 0 && age < catalogRefreshInterval * 3
        }
        var rows: [RotorFSMacFolderRow] = []
        var listed = Set<UUID>()
        for share in catalog?.shares ?? [] where !listed.contains(share.id) {
            listed.insert(share.id)
            let mount = mountsByShare[share.id]
            let id = RotorFSMacFolderRow.ID(trustID: trustID, shareID: share.id)
            rows.append(RotorFSMacFolderRow(
                id: id, macID: macID, macDisplayName: macDisplayName,
                name: share.name, access: share.access,
                share: share, mount: mount,
                presence: isOnline ? .listed : .lastKnown,
                allowsActions: allowsActions,
                allowsRecordActions: allowsRecordActions,
                cableIsAvailable: cableAvailableShares.contains(share.id),
                ethernetIsAvailable:
                    ethernetAvailableShares.contains(share.id),
                isPending: pending.contains(id), error: errors[id],
                moreLinksAreAvailable: moreLinksShares.contains(share.id),
                hasCurrentRecoveryCatalog: hasCurrentRecoveryCatalog(mount),
                catalogRefusal: refusals[id],
                isUpgradePending: upgrading.contains(id),
                portsAreOff: portsOffShares.contains(id.shareID),
                portsAreOffOnOtherMac: portsOffOnOtherMac &&
                    portsOffShares.contains(id.shareID)))
        }
        for mount in mounts where !listed.contains(mount.remoteShareID) {
            listed.insert(mount.remoteShareID)
            let presence: RotorFSMacFolderPresence
            if !isOnline {
                presence = .lastKnown
            } else if let catalog,
                      catalog.observedAt > mount.catalogObservedAt {
                presence = .dropped
            } else {
                presence = .listed
            }
            let id = RotorFSMacFolderRow.ID(
                trustID: trustID, shareID: mount.remoteShareID)
            rows.append(RotorFSMacFolderRow(
                id: id, macID: macID, macDisplayName: macDisplayName,
                name: mount.name, access: mount.access, share: nil,
                mount: mount, presence: presence,
                allowsActions: allowsActions,
                allowsRecordActions: allowsRecordActions,
                cableIsAvailable: cableAvailableShares.contains(
                    mount.remoteShareID),
                ethernetIsAvailable: ethernetAvailableShares.contains(
                    mount.remoteShareID),
                isPending: pending.contains(id), error: errors[id],
                moreLinksAreAvailable: moreLinksShares.contains(
                    mount.remoteShareID),
                hasCurrentRecoveryCatalog: hasCurrentRecoveryCatalog(mount),
                catalogRefusal: refusals[id],
                isUpgradePending: upgrading.contains(id),
                portsAreOff: portsOffShares.contains(id.shareID),
                portsAreOffOnOtherMac: portsOffOnOtherMac &&
                    portsOffShares.contains(id.shareID)))
        }
        return rows
    }
}

// MARK: - This Mac: the setup checklist

enum RotorFSSetupItemKind: String, CaseIterable, Equatable, Sendable {
    case backgroundSharing = "background-sharing"
    case finderIntegration = "finder-integration"
    case identity

    var title: String {
        switch self {
        case .backgroundSharing: return "Background sharing"
        case .finderIntegration: return "Finder integration"
        case .identity: return "Identity"
        }
    }

    /// What the item is for, said under its name while it is not done: a
    /// first run meets three names it has never seen, and each has to say
    /// what it buys before it asks for anything.
    var purpose: String {
        switch self {
        case .backgroundSharing:
            return "Keeps your folders shared after this window closes."
        case .finderIntegration:
            return "Lets folders from other computers open in Finder."
        case .identity:
            return "Lets other computers recognize this one when they pair."
        }
    }
}

enum RotorFSSetupItemState: CaseIterable, Equatable, Sendable {
    case done
    /// RotorFS is doing it or checking it; nothing to press.
    case pending
    /// The user has to allow it in System Settings.
    case needsApproval
    case failed
    /// RotorFS is finishing an update; it ends on its own, or once the
    /// volumes it names are ejected. News, not a fault.
    case updating
}

enum RotorFSSetupRemedy: Equatable, Sendable {
    case openLoginItemsSettings
    case openFileSystemExtensionsSettings
    case openLocalNetworkSettings
    case refresh
    /// Ask the Agent for this Mac's identity again after `ensureIdentity()`
    /// failed; a refresh alone would not retry it.
    case retryIdentity
    /// Erase a configuration the Agent cannot read, after the window's
    /// confirmation, which is what the ellipsis promises.
    case resetConfiguration

    var title: String {
        switch self {
        case .openLoginItemsSettings, .openFileSystemExtensionsSettings,
             .openLocalNetworkSettings:
            return "Open System Settings…"
        case .refresh, .retryIdentity: return "Try Again"
        case .resetConfiguration: return "Reset RotorFS…"
        }
    }
}

struct RotorFSSetupChecklistItem: Identifiable, Equatable, Sendable {
    let kind: RotorFSSetupItemKind
    let state: RotorFSSetupItemState
    let detail: String
    let remedy: RotorFSSetupRemedy?

    var id: RotorFSSetupItemKind { kind }
    var title: String { kind.title }
    var isDone: Bool { state == .done }

    /// The mark the row draws inside its tinted 22 pt circle.
    var systemImage: String {
        switch state {
        case .done: return "checkmark"
        case .pending: return "clock"
        case .needsApproval, .failed: return "exclamationmark.triangle.fill"
        case .updating: return "arrow.triangle.2.circlepath"
        }
    }
}

enum RotorFSSetupMode: Equatable, Sendable {
    /// Nothing to show yet: the service has not answered for the first
    /// time, or a Mac already in use is only waiting on items RotorFS is
    /// still checking or creating. The card body is empty.
    case checking
    /// An item is not done: the card body is the checklist.
    case checklist
    /// Every item is done: the card body is the list of shared folders.
    case ready
}

/// The This Mac card's state: three items, each done, pending, needing
/// approval, or failed with a remedy, and the mode the card body takes.
///
/// The card shows the checklist until every item is done, and only then
/// the shared folders. Folders already shared keep sharing in the
/// background meanwhile; they are not drawn, so nothing about them can be
/// changed from the window until setup is finished.
struct RotorFSSetupChecklist: Equatable, Sendable {
    let items: [RotorFSSetupChecklistItem]
    let mode: RotorFSSetupMode

    /// `awaitingService` is true until the service has answered or failed
    /// for the first time. Before that every item is unknown, and a
    /// checklist drawn from unknowns would show a Mac in use for months
    /// its first-run welcome for a moment at every launch.
    ///
    /// `isInUse` is true when this Mac shares a folder or has paired with
    /// another Mac. On such a Mac, items that are only pending are about
    /// to be done: the service's answer and Finder integration's answer
    /// arrive in either order, and drawing the checklist between the two
    /// would flash it at every launch. A Mac being set up for the first
    /// time keeps its checklist with pending rows instead, so approving
    /// one item does not blank the card while the next is checked.
    init(
        items: [RotorFSSetupChecklistItem], awaitingService: Bool,
        isInUse: Bool
    ) {
        self.items = items
        let unfinished = items.filter { !$0.isDone }
        if unfinished.isEmpty {
            mode = .ready
        } else if awaitingService {
            mode = .checking
        } else if isInUse, unfinished.allSatisfy({ $0.state == .pending }) {
            mode = .checking
        } else {
            mode = .checklist
        }
    }

    var allDone: Bool { mode == .ready }
    var remainingCount: Int { items.filter { !$0.isDone }.count }
    var caption: String { mode == .ready ? "Shared from this Mac" : "Setup" }

    /// The header state: Ready, Checking…, Updating, One step left or
    /// Setup. While RotorFS finishes an update and nothing waits on the
    /// user it reads Updating: after an update the service from before
    /// cannot answer, and an update is not setup left to do.
    var headline: String {
        switch mode {
        case .ready: return "Ready"
        case .checking: return "Checking…"
        case .checklist:
            if updatingOnly { return "Updating" }
            return remainingCount == 1 ? "One step left" : "Setup"
        }
    }

    /// Whether the header's dot is orange: the checklist is up, unless all
    /// that is unfinished is an update RotorFS is finishing and items it
    /// is still checking.
    var headlineNeedsUser: Bool { mode == .checklist && !updatingOnly }

    /// Whether the header says RotorFS is finishing an update: neither
    /// green nor orange, since it is neither ready nor in trouble.
    var headlineIsUpdating: Bool { mode == .checklist && updatingOnly }

    /// An item is updating and none needs approval or failed: an item that
    /// waits on the user outranks the update in the headline and the dot.
    private var updatingOnly: Bool {
        items.contains { $0.state == .updating } && !items.contains {
            $0.state == .needsApproval || $0.state == .failed
        }
    }

    /// The first item that holds setup up while the checklist is shown:
    /// one that waits on the user, failed, or is updating. Sharing a new
    /// folder waits on it, since the folder would start sharing and
    /// appear nowhere in the window. An item RotorFS is still checking or
    /// creating holds nothing up: it is about to be done.
    var blockingItem: RotorFSSetupChecklistItem? {
        guard mode == .checklist else { return nil }
        return items.first { !$0.isDone && $0.state != .pending }
    }
}

/// Reset RotorFS…, waiting on the window's confirmation. The alert says
/// what the reset forgets, that the folders and their files stay, and the
/// one step nothing else in RotorFS would tell the person: another Mac
/// still holds its trust in this one and refuses a new trust until that
/// one is removed there. Sharing the folders again needs no telling —
/// This Mac's card asks for it once it is empty. A configuration from a
/// newer RotorFS opens with the way to keep it.
struct RotorFSConfigurationResetState: Equatable, Sendable {
    let problem: RotorFSConfigurationProblem

    static let alertTitle = "Reset RotorFS on this Mac?"
    static let actionTitle = "Reset RotorFS"
    static let consequence =
        "RotorFS will forget the folders this Mac shares, its saved connections, and the computers it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac."
    static let newerVersionLead =
        "The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead."

    var message: String {
        switch problem {
        case .unreadable: return Self.consequence
        case .newerVersion: return Self.newerVersionLead + " " + Self.consequence
        }
    }
}

extension RotorFSUISnapshot {
    /// The setup checklist for this snapshot. `identityError` is the
    /// store's last `ensureIdentity()` failure, which the Identity item
    /// surfaces with a Try Again; `fileSystemExtensionInstruction` is what
    /// the store learned the user has to do in System Settings when the
    /// File System Extensions pane could not be opened directly, shown as
    /// the Finder integration item's detail while approval is still owed.
    func setupChecklist(
        identityError: RotorFSActionErrorPresentation? = nil,
        fileSystemExtensionInstruction: String? = nil
    ) -> RotorFSSetupChecklist {
        // Finder integration and the identity are read only once macOS
        // allows background sharing, so until then they wait on it and
        // say so, in place of a check that is not running.
        let waits = registrationNeedsApproval
        return RotorFSSetupChecklist(
            items: [
                backgroundSharingItem,
                finderIntegrationItem(
                    instruction: fileSystemExtensionInstruction,
                    waitsOnBackgroundSharing: waits),
                identityItem(
                    error: identityError, waitsOnBackgroundSharing: waits),
            ],
            awaitingService: serviceHealth == .checking,
            isInUse: !shares.isEmpty || hasEverTrustedAMac)
    }

    /// This Mac's card offers to turn notifications on only while macOS
    /// has never been asked about them. The offer is not a fourth setup
    /// item: the three items are what Ready means, and an offer nobody has
    /// to accept must neither hold the headline back nor keep the
    /// checklist up over a Mac that is already sharing. It is drawn under
    /// the checklist and under the shared folders alike, since a Mac with
    /// connections that can be interrupted is exactly the one the offer
    /// is for.
    ///
    /// No answer at all — an Agent that has not heard back from the
    /// notification center — offers nothing: the answer it is about to
    /// carry may well be authorized or denied, and an offer that flickers
    /// in for one poll on every launch would be worse than a late one.
    var offersNotificationAuthorization: Bool {
        notificationAuthorization == .notDetermined
    }

    /// What the Trust sheet says in place of a code: the store's own
    /// identity failure first, then what the service reports of the
    /// identity. nil once the identity is configured with a fingerprint,
    /// which is when a code can be derived.
    func pairingIdentityNotice(
        identityError: RotorFSActionErrorPresentation? = nil
    ) -> String? {
        if let identityError, identity?.state != .configured {
            return identityError.message
        }
        switch identity?.state {
        case .configured:
            return identity?.fingerprint == nil
                ? RotorFSPairingSheetState.unusableIdentityNotice : nil
        case .notConfigured, nil:
            return RotorFSReportCode.rfs123.message
        case .inaccessible, .unavailable:
            return identity?.detail ?? identity?.state.title
        }
    }

    /// Background sharing is done while the service answered and has
    /// nothing wrong with itself. A service that answers and then reports
    /// its own trouble — an inventory it could not read, a peer control
    /// that is not listening — leaves `serviceAvailable` true, and calling
    /// the item done there would leave the window with nowhere to say so:
    /// the card would read Ready while the inventories it draws are stale
    /// and their actions disabled. `serviceTrouble` is that text, so the
    /// item carries it, with the remedy the trouble implies — Open System
    /// Settings… while approval is owed, otherwise Try Again.
    ///
    /// The item is not done while that trouble lasts, so the card keeps
    /// the checklist up for as long as it does. A detail is the only
    /// place the window says what to do, so it says it in full.
    ///
    /// A folder that failed to start, a connection to another Mac that
    /// dropped, and a Start or Stop the Agent refused are not this item's
    /// business: the row says so itself, on the card that owns it. Asking
    /// the health whether the item is done would sweep those in, and
    /// background sharing — which is fine — would take the blame for
    /// another row's trouble.
    private var backgroundSharingItem: RotorFSSetupChecklistItem {
        if serviceAvailable, serviceTrouble == nil {
            return RotorFSSetupChecklistItem(
                kind: .backgroundSharing, state: .done,
                detail: "Allowed in Login Items", remedy: nil)
        }
        if registrationNeedsApproval {
            return RotorFSSetupChecklistItem(
                kind: .backgroundSharing, state: .needsApproval,
                detail: Self.backgroundSharingApprovalDetail,
                remedy: .openLoginItemsSettings)
        }
        // Local Network permission is a step in System Settings, like the
        // one above: Try Again cannot clear it, so the item names the
        // switch and opens the pane.
        if awaitsLocalNetworkPermission {
            return RotorFSSetupChecklistItem(
                kind: .backgroundSharing, state: .needsApproval,
                detail: RotorFSLocalNetworkPermission.setupDetail,
                remedy: .openLocalNetworkSettings)
        }
        if serviceHealth == .checking {
            return RotorFSSetupChecklistItem(
                kind: .backgroundSharing, state: .pending,
                detail: "Checking…", remedy: nil)
        }
        // The service from before an update, finishing: nothing to press
        // here, and Try Again would only meet it again.
        if case .updating(let update) = serviceHealth {
            return RotorFSSetupChecklistItem(
                kind: .backgroundSharing, state: .updating,
                detail: update.sentence, remedy: nil)
        }
        // A configuration nothing can read is the one trouble Try Again
        // cannot answer: every refresh meets the same file. The Agent says
        // so apart from every other failure, and only then is the remedy
        // the reset. A copy of the app an update replaced has nothing to
        // press here either: only quitting and opening RotorFS again helps.
        let remedy: RotorFSSetupRemedy?
        if serviceHealth == .applicationReplaced {
            remedy = nil
        } else {
            remedy = offersConfigurationReset ? .resetConfiguration : .refresh
        }
        return RotorFSSetupChecklistItem(
            kind: .backgroundSharing, state: .failed,
            detail: serviceTrouble ?? serviceHealth.detail ?? "Not available",
            remedy: remedy)
    }

    /// The button opens Login Items & Extensions at its top; the switch
    /// is further down the page, under a heading the sentence has to name.
    static let backgroundSharingApprovalDetail =
        "\(RotorFSReportCode.rfs147.message). In System Settings, scroll to Background App Activity and turn on RotorFS."
    static let finderIntegrationApprovalDetail =
        "\(RotorFSReportCode.rfs147.message). Turn on RotorFS in File System Extensions."
    static let waitsForBackgroundSharingDetail =
        "Waiting for Background sharing"

    private func finderIntegrationItem(
        instruction: String?, waitsOnBackgroundSharing: Bool
    ) -> RotorFSSetupChecklistItem {
        switch fileSystemExtension {
        case .enabled:
            return RotorFSSetupChecklistItem(
                kind: .finderIntegration, state: .done,
                detail: "Allowed", remedy: nil)
        case .requiresApproval:
            return RotorFSSetupChecklistItem(
                kind: .finderIntegration, state: .needsApproval,
                detail: instruction ?? Self.finderIntegrationApprovalDetail,
                remedy: .openFileSystemExtensionsSettings)
        case .checking:
            return RotorFSSetupChecklistItem(
                kind: .finderIntegration, state: .pending,
                detail: waitsOnBackgroundSharing
                    ? Self.waitsForBackgroundSharingDetail : "Checking…",
                remedy: nil)
        case .unavailable(let detail):
            return RotorFSSetupChecklistItem(
                kind: .finderIntegration, state: .failed,
                detail: detail, remedy: .refresh)
        }
    }

    /// An identity the service reports as configured is done whatever a
    /// creation attempt reported; otherwise a creation failure outranks
    /// the pending states, with the store's `retryIdentity()` behind its
    /// Try Again.
    private func identityItem(
        error: RotorFSActionErrorPresentation?, waitsOnBackgroundSharing: Bool
    ) -> RotorFSSetupChecklistItem {
        if let error, identity?.state != .configured {
            return RotorFSSetupChecklistItem(
                kind: .identity, state: .failed, detail: error.message,
                remedy: .retryIdentity)
        }
        switch identity?.state {
        case .configured:
            return RotorFSSetupChecklistItem(
                kind: .identity, state: .done,
                detail: "Created for this user", remedy: nil)
        case .notConfigured:
            // The store creates it on its own once the service is available.
            return RotorFSSetupChecklistItem(
                kind: .identity, state: .pending,
                detail: waitsOnBackgroundSharing
                    ? Self.waitsForBackgroundSharingDetail : "Creating…",
                remedy: nil)
        case nil:
            return RotorFSSetupChecklistItem(
                kind: .identity, state: .pending,
                detail: waitsOnBackgroundSharing
                    ? Self.waitsForBackgroundSharingDetail : "Checking…",
                remedy: nil)
        case .inaccessible, .unavailable:
            return RotorFSSetupChecklistItem(
                kind: .identity, state: .failed,
                detail: identity?.detail ?? identity?.state.title ??
                    RotorFSIdentityState.unavailable.title,
                remedy: .refresh)
        }
    }
}

// MARK: - Sheets

enum RotorFSPairingPhase: Equatable, Sendable {
    case ready
    case trusting
    /// The other Mac's Agent has the request and the person there has not
    /// answered it yet. The Agent's verb is still in flight — it returns
    /// when the trust is active, declined, or out of time — so Cancel
    /// still cancels a running call and Trust is still disabled.
    case waitingForPeer
    case peerDisappeared
    case failed(RotorFSActionErrorPresentation)
}

/// The Trust sheet for a Mac discovered on the link. Both Macs already
/// know both fingerprints, so the code is on screen before anyone presses
/// Trust; the sheet verifies the pair, it does not approve anything. The
/// sheet follows this Mac's identity: opened before the automatic identity
/// creation has finished it has no code, and the store gives it the
/// fingerprint, and so the code, as soon as readiness, status or the creation reports
/// one, so Trust enables without a Cancel and reopen.
struct RotorFSPairingSheetState: Identifiable, Equatable, Sendable {
    /// The card the sheet was opened over, as the last scan the sheet
    /// followed drew it; `follow(_:)` keeps it current while the sheet is
    /// ready, and nothing moves it once Trust is pressed.
    private(set) var peer: RotorFSPhysicalPeerPresentation
    /// This Mac's fingerprint as the store last reported it; nil while the
    /// identity is not configured.
    private(set) var localFingerprint: String?
    /// The pairing code, canonical ("7K2F9Q"); nil while this Mac's
    /// identity is not configured or either fingerprint is not canonical.
    private(set) var code: String?
    /// What the store knows of this Mac's identity when it has no
    /// fingerprint to derive a code from.
    private(set) var identityNotice: String?
    var phase = RotorFSPairingPhase.ready

    init(
        peer: RotorFSPhysicalPeerPresentation, localFingerprint: String?,
        identityNotice: String? = nil
    ) {
        self.peer = peer
        updateLocalIdentity(
            fingerprint: localFingerprint, notice: identityNotice)
    }

    /// Takes this Mac's identity as the store now knows it and derives the
    /// code again: no fingerprint, or one that is not canonical, leaves no
    /// code and so no Trust, and `notice` is then what the sheet says
    /// instead. The store calls this whenever the identity changes while
    /// the sheet is open in any phase but trusting, so a sheet mid-Trust
    /// keeps the code the user verified and a failed sheet can Try Again
    /// with the code it was missing.
    mutating func updateLocalIdentity(
        fingerprint: String?, notice: String?
    ) {
        localFingerprint = fingerprint
        identityNotice = notice
        code = fingerprint.flatMap {
            RotorFSPairingCode.derive($0, peer.fingerprint)
        }
    }

    /// Takes the card the current scan draws for the same Mac, so the line
    /// under the code follows the cable the pairing would take: a Mac that
    /// moved to another port, gained a second link, or whose port acquired
    /// a name moves the sheet with it. The identity is what the code
    /// describes, so a card whose fingerprint or discovery ID is not this
    /// sheet's is not this sheet's Mac and is refused here; the store's own
    /// check turns that into the failure the reader sees. The store calls
    /// this only while the sheet is ready — once Trust is pressed the line
    /// is the port the request carries, and nothing on screen may drift
    /// away from what the Agent is proving.
    mutating func follow(_ peer: RotorFSPhysicalPeerPresentation) {
        guard peer.id == self.peer.id,
              peer.fingerprint == self.peer.fingerprint else { return }
        self.peer = peer
    }

    /// Why the sheet shows no code, and so offers no Trust: what the store
    /// knows of this Mac's identity, or — with an identity the service
    /// calls ready — that the pair cannot derive a code from it. nil once
    /// the code is on the sheet.
    var codeUnavailableNotice: String? {
        guard code == nil else { return nil }
        return identityNotice ?? Self.unusableIdentityNotice
    }

    static let unusableIdentityNotice =
        RotorFSReportCode.rfs124.message

    var id: UUID { peer.id }
    /// The Agent's Trust verb is in flight: pressed and running, or
    /// running and waiting on the person at the other Mac. Both are one
    /// call, so both keep Cancel meaning "cancel that call" and both
    /// leave the code the user verified on the sheet.
    var isTrusting: Bool {
        phase == .trusting || phase == .waitingForPeer
    }
    var canTrust: Bool { phase == .ready && code != nil }
    var error: RotorFSActionErrorPresentation? {
        guard case .failed(let error) = phase else { return nil }
        return error
    }

    var title: String { "Pair with \(peer.displayName)?" }

    func message(localDisplayName: String?) -> String {
        "\(localDisplayName ?? "This Mac") and \(peer.displayName) will be able to open each other’s shared folders."
    }

    /// The line under the code while the other Mac's person decides. It
    /// keeps the comparison in front of the reader: the code is on both
    /// sheets until one of them answers.
    var waitingNotice: String {
        "Waiting for \(peer.displayName) to confirm. Compare the codes."
    }

    /// Which cable the pairing runs over, and nil whenever there is only
    /// one of them: with two Thunderbolt links to the same Mac the card,
    /// and so the sheet, is one port's, and the two people need to know
    /// which — the port RotorFS names here is the port the trust is proved
    /// over. macOS's name for the port's interface where it has one, the
    /// BSD name otherwise.
    var linkLine: String? {
        guard peer.linkCount > 1,
              let portLabel = peer.portLabel ?? peer.bridgeMember
        else { return nil }
        return Self.linkLine(portLabel: portLabel)
    }

    static func linkLine(portLabel: String) -> String {
        "Pairing over \(portLabel)."
    }

    /// What the sheet showed, as the Trust request carries it. A sheet
    /// with a line names its port and binds the trust to it, and the Agent
    /// pairs over that port or refuses; a sheet without one showed nothing
    /// because there was one cable to show, and binds the trust to that —
    /// the Agent pairs over the single link or refuses a second one that
    /// appeared under the open sheet. Either way the proof runs over what
    /// the reader was shown, and a sheet opens only over a Mac this Mac
    /// can pair with, so the request of a caller with no sheet is never
    /// this one's.
    var linkExpectation: RotorFSTrustLinkExpectation {
        guard linkLine != nil, let port = peer.bridgeMember
        else { return .single }
        return .named(port)
    }

    /// nil while there is no code: there is nothing to compare yet, and
    /// `codeUnavailableNotice` says why instead.
    var codeInstruction: String? {
        guard code != nil else { return nil }
        return "\(peer.displayName) shows the same code while this sheet is open. Pair only if the codes match."
    }

    /// What the trust does, said the same way on both Macs: the Trust
    /// sheet here and the decision sheet at the other end of the cable
    /// ask about one trust, so there is one description of it. It is
    /// tense-neutral for that reason — both sheets say it before
    /// anything is active, and either press can still refuse.
    static let consequence =
        "Both computers can open each other’s shared folders, now and later. Each folder keeps its own Read only or Read & write setting."

    /// Whether the sheet says it. A failure and its recovery are what the
    /// reader has to act on, and a standing description of the trust under
    /// them reads as the second half of that message rather than as the
    /// sheet's own explanation, so it is withheld for exactly as long as
    /// the sheet presents a failure with a recovery under it. Try Again,
    /// or the reason going away, brings it back; every other phase says it,
    /// whether or not `Trust` can be pressed there.
    var showsConsequence: Bool { error == nil }

    var disappearedNotice: String {
        "\(peer.displayName) is no longer on the cable."
    }

    mutating func retry() {
        guard case .failed = phase else { return }
        phase = .ready
    }
}

/// The decision sheet on the Mac the other one is asking to trust. Nothing
/// is active while it is up: the other Mac's App is holding its own Trust
/// sheet open on the same code, and this Mac's epoch stays prepared and
/// uncommitted until the person here answers. Both Macs derive the same
/// code from the two fingerprints alone, so the two people compare one
/// value on two screens and either of them can refuse.
struct RotorFSTrustRequestState: Identifiable, Equatable, Sendable {
    /// The prepared epoch the answer settles: Trust approves it, Don't
    /// Trust aborts it.
    let trustID: UUID
    let displayName: String
    let peerFingerprint: String
    /// This Mac's fingerprint, for the sheet's second column.
    let localFingerprint: String
    /// The pairing code, canonical ("7K2F9Q"). The sheet exists to have the
    /// two people compare it, so the store raises none without one.
    let code: String
    /// The model code the Mac advertised, for its picture.
    let hardwareModel: String?
    /// A folder this Mac still holds from a revoked epoch of the same Mac,
    /// from `RotorFSUISnapshot.previousEpochVolume(peerFingerprint:)`. The
    /// Agent refuses the answer while one is mounted, so the sheet states
    /// the refusal and withholds `Trust` rather than offering a press that
    /// is bound to fail. It comes from status, so the eject gives the
    /// press back on the next one.
    let previousVolumeName: String?

    var id: UUID { trustID }

    /// What the request says of itself, under the name of the Mac asking:
    /// the menu bar's line and that Mac's own card carry these words, so
    /// one request reads the same on both surfaces.
    static let stateLine = "Wants to pair with this Mac"

    /// The Trust sheet's own question, asked on this side of the cable:
    /// one trust, one sentence for it, and the same word on the button
    /// that answers it.
    var title: String { "Pair with \(displayName)?" }

    /// What to do with the code, and what a mismatch means. The other
    /// Mac's sheet is open on the same code while this one is, which is
    /// why nothing here says "while this sheet is open".
    var message: String {
        "\(displayName) shows the same code. Pair only if the codes match."
    }

    /// The Agent's own refusal, stated before the press it would refuse:
    /// what is in the way, then the eject that clears it.
    var refusal: RotorFSActionErrorPresentation? {
        guard let previousVolumeName else { return nil }
        let refused = RotorFSPeerTrustPreviousVolumeMounted(
            volumeName: previousVolumeName)
        return RotorFSActionErrorPresentation(
            code: "peer_trust_volume_mounted", step: "peer_trust_request",
            message: refused.message, recovery: refused.recovery)
    }

    /// Whether `Trust` may be pressed. `Don't Trust` never waits on a
    /// volume: refusing a request removes the epoch and asks nothing of
    /// the mount table.
    var canApprove: Bool { previousVolumeName == nil }
}

/// A folder the Agent's open panel returned for the Share a Folder sheet:
/// what the sheet shows, and the Agent's own grant for it, opaque here,
/// which `addShare` takes back.
struct RotorFSShareFolderSelection: Equatable, Sendable {
    let path: String
    let name: String
    let grant: Data
}

enum RotorFSShareFolderPhase: Equatable, Sendable {
    case editing
    case creating
    case failed(RotorFSActionErrorPresentation)
}

/// The Share a Folder sheet: Folder and Access only. The Agent names the
/// share after the folder, so there is no name field, and Read & write
/// needs no separate confirmation beyond its own footer sentence.
struct RotorFSShareFolderSheetState: Identifiable, Equatable, Sendable {
    let id: UUID
    var folder: RotorFSShareFolderSelection?
    var access = RotorFSAccess.readOnly
    var phase = RotorFSShareFolderPhase.editing

    init(
        id: UUID = UUID(), folder: RotorFSShareFolderSelection? = nil,
        access: RotorFSAccess = .readOnly,
        phase: RotorFSShareFolderPhase = .editing
    ) {
        self.id = id
        self.folder = folder
        self.access = access
        self.phase = phase
    }

    static let title = "Share a Folder"

    /// Share needs the folder grant and nothing else.
    var canCreate: Bool { folder != nil }
    var isCreating: Bool { phase == .creating }
    var error: RotorFSActionErrorPresentation? {
        guard case .failed(let error) = phase else { return nil }
        return error
    }

    var accessFootnote: String {
        switch access {
        case .readOnly:
            return "Paired computers can open files in this folder but can’t change them."
        case .readWrite:
            return "Paired computers can change and delete files in this folder. You can switch to Read only at any time."
        }
    }

    mutating func retry() {
        guard case .failed = phase else { return }
        phase = .editing
    }
}
