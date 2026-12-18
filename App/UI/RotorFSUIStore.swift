import AppKit
import FSKit
import Foundation
import Observation
import ServiceManagement

enum RotorFSFinderOpenPolicy {
    static func currentMountPath(
        connectionID: UUID, reply: RotorFSServiceReply
    ) -> String? {
        guard reply.success, reply.status.inventoryError == nil else {
            return nil
        }
        let matches = reply.status.connections.filter {
            $0.connection.id == connectionID
        }
        // A mount the user still has to eject is revealed too, so the
        // instruction to eject has a button beside it. `mounted` is the
        // whole test, including while stopped: a session told to stop
        // cannot take its volume with it, and that stranded volume is
        // exactly the one the row tells the user to go and eject.
        //
        // An unproved outcome is revealed on the same reasoning. RotorFS
        // reports it unmounted because it could not prove otherwise, and
        // tells the user the volume may still be in Finder; withholding
        // the path would leave that instruction with nowhere to go.
        guard matches.count == 1, let current = matches.first,
              current.connection.mounted ||
                current.interruption?.mountOutcome == .unproved,
              !current.connection.mountPath.isEmpty else { return nil }
        return current.connection.mountPath
    }
}

/// Whose trouble a reply's refusal is. A status, a reload and the verbs
/// that answer for the whole service speak as `.service`; a row's own
/// Start, Stop, Connect or removal speaks as `.row`, and its refusal
/// stays on that row, which shows the sentence with a Dismiss under it,
/// out of what the service reports wrong with itself. The menu bar's
/// notice still takes it, as it takes a row's failed runtime.
enum RotorFSReplyAttribution: Equatable, Sendable {
    case service
    case row
}

enum RotorFSRemovalProgress: Equatable, Sendable {
    case notStopped
    case stopped
    case configurationRemoved

    func shouldRestoreRuntime(restoreRequested: Bool) -> Bool {
        restoreRequested && self == .stopped
    }
}

/// A service client off the main actor that a task's cancellation reaches:
/// cancelling before the client registers refuses it, after that it
/// invalidates the client's connection, which ends the request in flight.
final class RotorFSCancellableClientCall: @unchecked Sendable {
    private let lock = NSLock()
    private var client: RotorFSServiceClient?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// False when the call was cancelled already.
    func register(_ client: RotorFSServiceClient) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.client = client
            return true
        }
    }

    func cancel() {
        let client = lock.withLock { () -> RotorFSServiceClient? in
            cancelled = true
            return self.client
        }
        client?.cancel()
    }
}

enum RotorFSRemovalRestoration: Equatable, Sendable {
    case restored
    case retrying(String)
    case failed(String)

    static func shareProof(
        status: RotorFSServiceStatus, shareID: UUID
    ) -> RotorFSRemovalRestoration? {
        guard status.inventoryError == nil,
              let item = status.shares.first(where: { $0.share.id == shareID }),
              item.share.desiredState == .running else { return nil }
        guard item.state == .failed else { return .restored }
        let detail = item.detail?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let detail, !detail.isEmpty { return .retrying(detail) }
        return .retrying(
            "RotorFS will continue retrying this shared folder in the background.")
    }
}

private struct RotorFSPhysicalPeerRetentionRecord {
    let peer: RotorFSPhysicalPeerPresentation
    let disappearedAt: ContinuousClock.Instant
    /// The wall-clock moment the Mac left the link, for its card's Last seen.
    let disappearedDate: Date

    func remainsVisible(
        at observedAt: ContinuousClock.Instant, for duration: Duration
    ) -> Bool {
        observedAt < disappearedAt.advanced(by: duration)
    }

    var unavailablePeer: RotorFSPhysicalPeerPresentation {
        RotorFSPhysicalPeerPresentation(
            id: peer.id, displayName: peer.displayName,
            address: peer.address,
            fingerprint: peer.fingerprint, controlPort: peer.controlPort,
            bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
            mappingState: .recentlyUnavailable,
            disabledReason:
                "Plug the two computers together again to pair them.",
            // The trust association is derived, not observed, so it is not
            // frozen here: `reassociatePhysicalPeers()` recomputes it for
            // the retained row from the current trust records, as it does
            // for a present one.
            trustedPeerID: nil,
            hardwareModel: peer.hardwareModel,
            lastSeenAt: disappearedDate,
            portLabel: peer.portLabel, linkCount: peer.linkCount,
            standaloneLinkCount: peer.standaloneLinkCount,
            folderLinkCount: peer.folderLinkCount,
            links: peer.links)
    }
}

@MainActor
@Observable
final class RotorFSUIStore {
    var snapshot = RotorFSUISnapshot()
    var accessChange: RotorFSAccessChangeState?
    var trustRevocation: RotorFSTrustRevocationState?
    /// The Trust sheet for a Mac found on the link.
    var pairing: RotorFSPairingSheetState?
    /// The decision sheet on the Mac the other one is asking to trust,
    /// raised by the store itself while the request is pending here, and
    /// by Trust… in the menu bar.
    private(set) var trustRequest: RotorFSTrustRequestState?
    /// The Share a Folder sheet: Folder and Access only.
    var shareFolderSheet: RotorFSShareFolderSheetState?
    /// Remove Share…, Forget Connection… and a share's switch turned off
    /// while a Mac has the folder open, waiting on their confirmation.
    /// The alert is the window's, like Remove Trust and Change Access, so the
    /// state is the store's: a confirmation held on the row itself was
    /// invisible to `windowIsModal`, and the menu bar — clickable while the
    /// window is modal — could start a second presentation over it.
    private(set) var destructiveConfirmation: RotorFSDestructiveConfirmation?
    /// Reset RotorFS…, waiting on the window's confirmation. Like the
    /// other destructive alerts it is the window's and counts toward
    /// `windowIsModal`, so nothing else asks over it.
    private(set) var configurationReset: RotorFSConfigurationResetState?

    /// Per-folder Connect state in the Connections view, keyed by row ID — the
    /// trust and the remote share, the one identity a folder keeps from
    /// catalog-only row to saved connection. A press marks its row pending
    /// at once; the folders connect one at a time behind `connectTurn`, and
    /// the other rows stay interactive meanwhile.
    private(set) var pendingFolders: Set<RotorFSMacFolderRow.ID> = []
    /// The rows of `pendingFolders` whose press is a Use Faster Link, so
    /// the row can say RotorFS is upgrading the connection rather than
    /// reconnecting.
    private(set) var upgradingFolders: Set<RotorFSMacFolderRow.ID> = []
    /// The last refusal of a folder row's verb — Connect, Show in Finder,
    /// either dismissal, Forget Connection… — keyed like `pendingFolders`
    /// and shown on the row until dismissed or the row's next verb.
    private(set) var folderErrors:
        [RotorFSMacFolderRow.ID: RotorFSActionErrorPresentation] = [:]
    /// A Connect the other Mac's catalog refused, by row, while the row
    /// still carries the refusal: the store's error for the press or the
    /// failed session's record says it. `followCatalogRefusals` keeps it,
    /// and a press clears it with the row's error.
    private(set) var catalogRefusals:
        [RotorFSMacFolderRow.ID: RotorFSCatalogRefusal] = [:]
    /// The rows whose volume was mounted at the last error prune, the
    /// pass each row's volume was last seen leave Finder in, and the pass
    /// each row's Reconnect was last pressed in. A Reconnect's refusal
    /// clears once its volume was ejected after the press, whenever the
    /// refusal itself arrives — one can land after the very status that
    /// showed the eject — and stays when the volume was already gone.
    @ObservationIgnored
    private var foldersMountedAtLastPrune: Set<RotorFSMacFolderRow.ID> = []
    @ObservationIgnored private var pruneGeneration = 0
    @ObservationIgnored
    private var folderEjectedAtPrune: [RotorFSMacFolderRow.ID: Int] = [:]
    @ObservationIgnored
    private var reconnectPressedAtPrune: [RotorFSMacFolderRow.ID: Int] = [:]
    /// The last refusal of a share row's verb — the switch, Remove
    /// Share… — keyed by share ID and shown on the row the same way.
    private(set) var shareErrors: [UUID: RotorFSActionErrorPresentation] = [:]
    /// The last `ensureIdentity()` failure, shown on the checklist's
    /// Identity item.
    private(set) var identityError: RotorFSActionErrorPresentation?
    /// The one background catalog batch in flight, walking its Macs one at
    /// a time; nil when none is running.
    private(set) var catalogRefreshTask: Task<Void, Never>?

    /// A failed Remove Trust or Change Access, for the window's alert.
    private(set) var sheetActionError: RotorFSActionErrorPresentation?
    /// What to do in System Settings when the File System Extensions pane
    /// could not be opened directly; the Finder integration checklist item
    /// shows it until the extension is allowed.
    private(set) var fileSystemExtensionSettingsInstruction: String?
    private(set) var isRefreshing = false
    /// The row or card a click chose in the Connections view: what the Folder and
    /// Mac menus act on. Nil until something is clicked, and again when
    /// the thing it named leaves the Connections view.
    var selection: RotorFSMapSelection?
    /// Appearance › Folder color as last read, so the folder tiles follow
    /// it (`RotorFSPalette.folderColor(named:)`). macOS posts nothing an
    /// app can observe for it, so it is read with every poll, which is
    /// how a change reaches the Connections view within one interval.
    private(set) var folderColorName: String? =
        RotorFSPalette.currentFolderColorName()
    /// The defaults the folder colour is read through: the standard ones,
    /// which search the global domain Appearance writes; a property so a
    /// test reads a suite of its own.
    @ObservationIgnored var folderColorDefaults: UserDefaults = .standard
    private(set) var isPerformingServiceAction = false
    /// A Remove Trust or Change Access the user confirmed and that is still
    /// running. Its only report is `sheetActionError`, an alert of the
    /// window's, so the window stays modal until the verb lands: a sheet
    /// opened from the menu bar meanwhile would take that alert's place and
    /// leave the refusal unsaid.
    private(set) var isPerformingWindowAlertAction = false
    /// RotorFS's folder dialog is open, shown by its background service.
    private(set) var isChoosingShareFolder = false
    /// A Finder selection is being checked and adopted by the Agent.
    /// This keeps the App in front; no Agent folder dialog is involved.
    private(set) var isPreparingSelectedShareFolder = false
    /// macOS's notification alert is on screen, raised by the Agent at the
    /// user's request. The offer's button is disabled meanwhile, so one
    /// press cannot stack a second alert behind the first.
    private(set) var isRequestingNotificationAuthorization = false
    private(set) var activity: [RotorFSActivityEvent] = []

    private var isRefreshInFlight = false
    /// Whether the RotorFS window is on screen, as the host delegate
    /// reports it. The decision sheet is the one thing the store presents
    /// without a press, so it needs to know: raised over a window that is
    /// closed, miniaturised or hidden with the app, it would be drawn
    /// where nobody can see it while every other verb waited on it. A
    /// pending request asks for a window instead of being left to a
    /// banner — the Agent posts none while RotorFS is running here — and
    /// the badge and the menu bar's request line carry the rest.
    private var windowIsVisible = false
    /// The App Group's defaults, the suite `RotorFSNotificationPreference`
    /// names — one App Group and one accessor for it. The notification
    /// switch the Agent reads is kept there, which is why the store holds
    /// the suite rather than the preference's own store. Nil in a bundle
    /// that names no App Group, and then the switch reads as on and
    /// cannot be changed.
    private let appGroupDefaults: UserDefaults?
    /// The epochs this launch has already asked for a window for. A
    /// request that the user closed the window on must not pull it
    /// back up five seconds later; from then on the badge and the menu
    /// bar's request line carry it, and the request expires on its own.
    /// In memory only: it says what this process has already done, not
    /// what anybody answered.
    private var windowRequestedTrustIDs: Set<UUID> = []
    /// The requests the reader put off with Not Now. The window does not
    /// raise them again by itself — neither on the next status nor when
    /// it next opens — so a reader who has said "not now" is not asked
    /// every five seconds until they answer. The badge, the card's
    /// Trust… and the menu bar's request line still carry each one, and
    /// either Trust… raises it again. In memory only, like the set above.
    private var postponedTrustIDs: Set<UUID> = []
    /// The requests an approve or a decline is running for. Approve leaves
    /// the epoch prepared until the other Mac commits, so the poll in
    /// between would raise the sheet again over the answer the user just
    /// gave; this is what one press lands once by, the way `pendingFolders`
    /// is for Connect.
    private var answeringTrustIDs: Set<UUID> = []
    /// The requests this Mac's own Trust press has already answered as its
    /// mirror. The press answers once: an approve the Agent refused leaves
    /// the request standing for the person to answer on its own sheet,
    /// rather than being sent again by every poll behind the Trust sheet.
    /// Pruned to the requests still pending, so a later epoch from the
    /// same Mac is mirrored on its own merits.
    private var mirroredTrustIDs: Set<UUID> = []
    /// How many mirror answers this store has started. A mirror is decided
    /// within the status pass and answered on a task after it, so a test
    /// reads this to know no answer was started rather than waiting to
    /// see none arrive.
    @ObservationIgnored private(set) var mirroredTrustAnswers = 0
    private var shareFolderChoiceTask: Task<Void, Never>?
    private var selectedShareFolderTask: Task<Void, Never>?
    private var selectedShareFolderID: UUID?
    private(set) var notificationAuthorizationTask: Task<Void, Never>?
    private var physicalPeerRetention: [
        UUID: RotorFSPhysicalPeerRetentionRecord
    ] = [:]
    private var folderTasks: [RotorFSMacFolderRow.ID: Task<Void, Never>] = [:]
    /// A row whose observation window ended still owns the eventual error
    /// from that same Agent attempt, even though no foreground task waits.
    private struct PendingConnectionObservation {
        let rowID: RotorFSMacFolderRow.ID
        let resuming: Bool
        let interruptionID: UUID?
        let agentPID: Int32?
    }
    private var pendingConnectionObservations: [UUID: PendingConnectionObservation] = [:]
    /// The turn of the verbs that reach the Agent's serial trust-verb
    /// queue, handed on in the order they were pressed. See
    /// `admittingTrustVerb(_:)`.
    private let trustVerbTurn = RotorFSUITurn()
    /// The turn of a folder's Connect or Reconnect, held from the press's
    /// first verb until no folder is `starting` any more (or a bound), so
    /// the folders this Mac opens connect one at a time. See
    /// `connect(_:of:)` and `holdTurnWhileStarting()`.
    private let connectTurn = RotorFSUITurn()
    /// How many presses wait for each turn: a test reads them to know a
    /// press is parked behind the one that holds the turn before it says
    /// that press has not reached the Agent.
    var trustVerbTurnWaiters: Int { trustVerbTurn.waiting }
    var connectTurnWaiters: Int { connectTurn.waiting }
    /// When each Mac's last background browse was *started*, which is what
    /// the refresh throttle is measured from; a Mac waiting its turn in a
    /// batch has no stamp yet, and a cancelled browse gives its stamp back
    /// because nothing was learned from it.
    private(set) var catalogRefreshAttempts: [UUID: Date] = [:]
    /// When each Mac's last background browse was *started*, kept for the
    /// fair order alone. A cancellation does not erase this one: the Mac
    /// did take its turn, so the Macs queued behind it lead the next batch
    /// instead of being passed over again by every user verb.
    private var catalogRefreshStarts: [UUID: Date] = [:]
    /// The Trust sheet's Agent call in flight; Cancel while trusting
    /// cancels it.
    private(set) var pairingTask: Task<Void, Never>?
    /// The identity creation in flight, from `ensureIdentity()` or
    /// `retryIdentity()`.
    private(set) var identityTask: Task<Void, Never>?
    /// `ensureIdentity()` tries once per stretch of service availability;
    /// `retryIdentity()` gives the attempt back.
    private var identityAttemptedThisEpoch = false
    private var mountObservers: [NSObjectProtocol] = []
    private var mountEventRefreshTask: Task<Void, Never>?

    /// The store's clock and its catalog browse, as properties so a test
    /// can drive the refresh throttle without an Agent. The browse receives the handle a cancellation reaches and
    /// registers its client there, so a user verb that cancels the browse
    /// invalidates the connection and frees the Agent's peer-verb queue
    /// instead of waiting behind it.
    @ObservationIgnored var catalogClock: @Sendable () -> Date = { Date() }
    @ObservationIgnored var browseCatalog:
        @Sendable (UUID, RotorFSCancellableClientCall) throws
            -> [RotorFSRemoteShare] = { trustID, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.browsePeer(trustID: trustID)
        }
    /// The Agent's mutual-trust verb for the Trust sheet, as a property so
    /// a test can drive Cancel while trusting without an Agent. Like the
    /// browse, it registers its client on the handle a cancellation
    /// reaches, so Cancel invalidates the connection instead of waiting
    /// for the request to return.
    @ObservationIgnored var trustPeerCall:
        @Sendable (
            UUID, RotorFSTrustLinkExpectation, RotorFSCancellableClientCall
        ) throws -> RotorFSTrustResult = { discoveryID, expectation, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.trustPeer(
                discoveryID: discoveryID, expectation: expectation)
        }
    /// The Agent's two answers to a trust request, as properties so a test
    /// can drive the decision sheet without an Agent. Neither crosses the
    /// cable — each is one mutation of this Mac's own store — so neither
    /// takes the cancellable-call handle the trust verb does, and neither
    /// can hold the sheet past the ordinary request timeout.
    @ObservationIgnored var approveTrustRequestCall:
        @Sendable (UUID) throws -> RotorFSServiceReply = { trustID in
            try RotorFSServiceClient().approvePendingTrust(trustID: trustID)
        }
    @ObservationIgnored var declineTrustRequestCall:
        @Sendable (UUID) throws -> RotorFSServiceReply = { trustID in
            try RotorFSServiceClient().declinePendingTrust(trustID: trustID)
        }
    /// The Share a Folder sheet's create verb, as a property so a test can
    /// drive the sheet's failure and its Retry without an Agent. It takes
    /// the share ID the sheet proposes, the folder grant, and the access,
    /// and never a name: the Agent names an App-created share after its
    /// folder.
    @ObservationIgnored var addShareCall:
        @Sendable (UUID, Data, Bool) throws -> RotorFSShareRecord = {
            id, bookmark, readOnly in
            try RotorFSServiceClient().addShare(
                id: id, name: nil, bookmark: bookmark, readOnly: readOnly)
        }
    /// The Agent's identity creation, as a property so a test can drive
    /// the checklist's Identity item and its Retry without an Agent.
    @ObservationIgnored var requestIdentityCreation:
        @Sendable () throws -> RotorFSIdentityStatus = {
            try RotorFSServiceClient().createIdentity()
        }
    /// The Agent's reset of a configuration it cannot read, as a property
    /// so a test can drive the confirmation and both of its outcomes
    /// without an Agent.
    @ObservationIgnored var resetConfigurationCall:
        @Sendable () throws -> RotorFSServiceReply = {
            try RotorFSServiceClient().resetConfiguration()
        }
    /// The update marker the background service from before an update
    /// leaves in the App Group container, while it is from this boot and
    /// the process it names is alive; a property so a test can say what the
    /// marker holds.
    @ObservationIgnored var serviceUpdateMarkerRead:
        @Sendable () -> RotorFSServiceUpdateMarker? = {
            RotorFSServiceUpdateMarker.defaultURL().flatMap {
                RotorFSServiceUpdateMarker.read(at: $0)
            }
        }
    /// Whether the Agent left a note this boot that launchd started it from
    /// a copy of RotorFS that is not installed, removed as it is read; a
    /// property so a test can say whether there is one.
    @ObservationIgnored var strayAgentMarkerConsume: @Sendable () -> Bool = {
        RotorFSServiceStrayAgentMarker.defaultURL().flatMap {
            RotorFSServiceStrayAgentMarker.consume(at: $0)
        } != nil
    }
    /// Whether launchd has no job for an enabled Agent; a property so a
    /// test can say there is none.
    @ObservationIgnored var agentJobIsMissing: @Sendable () -> Bool = {
        RotorFSServiceRegistration.agentJobIsMissing()
    }
    /// The Agent's registration as ServiceManagement reports it, which
    /// decides whether a refresh asks the Agent at all; a property so a
    /// test can say what it is.
    @ObservationIgnored var registrationStateRead:
        @Sendable () -> RotorFSServiceRegistrationState = {
            RotorFSServiceRegistration.state
        }
    /// A note taken whose registration has not succeeded yet: it stays
    /// until one does, since the note itself is gone.
    @ObservationIgnored private var strayAgentRepairPending = false
    /// When the store last tried to register the Agent again, on
    /// `registrationClock`: a failed try, or a job registering does not
    /// bring back, is tried again only after `registrationRetryInterval`,
    /// and a new note at once.
    @ObservationIgnored private var registrationAttemptedAt: TimeInterval?
    static let registrationRetryInterval: TimeInterval = 60
    /// A clock that only moves forward; a property so a test can move it.
    @ObservationIgnored var registrationClock: @Sendable () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }
    /// Registering the Agent again from this copy, which is the installed
    /// one; a property so a test counts the calls.
    @ObservationIgnored var serviceReregister:
        @Sendable () throws -> RotorFSServiceRegistrationState = {
            try RotorFSServiceRegistration.reregister()
        }
    /// The clock the marker's time is read against, to tell the last
    /// moment of an update from one that is not ending on its own; a
    /// property so a test can say how long the marker has said the same.
    @ObservationIgnored var serviceUpdateClock: @Sendable () -> Date = {
        Date()
    }
    /// Whether this app was replaced on disk since it launched, by an
    /// update that moved it aside or deleted it. The launch sets it from
    /// the code the app ran then (`applicationReplacementCheck`); until
    /// then, and in a test that does not set it, nothing was replaced.
    @ObservationIgnored var applicationWasReplaced: @Sendable () -> Bool = {
        false
    }

    /// The check behind `applicationWasReplaced`: the identity of the code
    /// this app was running when it launched, against what the bundle it
    /// launched from claims now. It was replaced when the bundle there
    /// claims another unique hash — an update moved this copy aside or
    /// deleted it and put a new one in its place — or cannot be read at
    /// all, deleted or part-way through being copied. An app whose own
    /// code could not be read at launch never says it was replaced.
    nonisolated static func applicationReplacementCheck(
        running: RotorFSCodeIdentity?, bundleURL: URL,
        installedHash: @escaping @Sendable (URL) throws -> Data = {
            try RotorFSCodeSigning.claimedUniqueHash(at: $0)
        }
    ) -> @Sendable () -> Bool {
        guard let running else { return { false } }
        return {
            guard let installed = try? installedHash(bundleURL) else {
                return true
            }
            return installed != running.uniqueHash
        }
    }
    /// The Agent's notification-authorization verb, as a property so a
    /// test can drive the Settings switch and This Mac's offer without an
    /// Agent. The Agent owns the notification center — its bundle is the
    /// one macOS authorizes — and its alert waits on the user, so the call
    /// registers its client on the handle a cancellation reaches: quitting
    /// with the alert up ends the wait rather than leaving it behind.
    @ObservationIgnored var requestNotificationAuthorizationCall:
        @Sendable (RotorFSCancellableClientCall) throws
            -> RotorFSServiceReply = { call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.requestTrustNotificationAuthorization()
        }
    /// The Agent's start verb for a saved connection the Connections view's Connect
    /// takes, as a property so a test can drive the whole per-row Connect
    /// without an Agent. Like the browse and the trust call it registers
    /// its client on the handle a cancellation reaches, so terminating the
    /// app ends the request instead of waiting the long timeout out.
    @ObservationIgnored var startConnectionCall:
        @Sendable (UUID, RotorFSCancellableClientCall) throws
            -> RotorFSServiceReply = { connectionID, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.startConnection(id: connectionID)
        }
    /// The Agent's upgrade verb for a running connection, which answers
    /// once the volume has answered its handover.
    @ObservationIgnored var upgradeConnectionCall:
        @Sendable (UUID, RotorFSCancellableClientCall) throws
            -> RotorFSServiceReply = { connectionID, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.upgradeConnection(id: connectionID)
        }
    /// The Agent's resume verb for a connection whose session ended under
    /// a volume that is still mounted, on the same terms. It is its own
    /// verb, not a relabelled start: the Agent refuses a start in exactly
    /// this state. The interruption's event id rides with it, so a press
    /// that answers an older interruption than the one the Agent now has
    /// is refused rather than acting on a state nobody saw.
    @ObservationIgnored var reconnectConnectionCall:
        @Sendable (UUID, UUID, RotorFSCancellableClientCall) throws
            -> RotorFSServiceReply = { connectionID, eventID, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.reconnectConnection(
                id: connectionID, eventID: eventID)
        }
    /// Status observation has its own finite UI window; the Agent owns the
    /// connection attempt and continues after that window. Like the verbs,
    /// these calls can be driven without a live Agent in a row-action test.
    @ObservationIgnored var connectionStatusCall:
        @Sendable () throws -> RotorFSServiceReply = {
            try RotorFSServiceClient().status()
        }
    @ObservationIgnored var connectionObservationPause:
        @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(1))
        }
    /// The Agent's connect verb for a catalog folder with no saved
    /// connection yet, on the same terms.
    @ObservationIgnored var connectShareCall:
        @Sendable (UUID, UUID, RotorFSCancellableClientCall) throws
            -> RotorFSTrustAndConnectResult = { trustID, shareID, call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.connectShare(trustID: trustID, shareID: shareID)
        }
    /// How the store asks for the window when a trust request arrives with
    /// none to raise its sheet on. The App wires it to the launch lifecycle's
    /// management request — the one a manual launch and a Dock click
    /// already make — so the window comes up the single way it ever does,
    /// and a test counts the calls. `@MainActor` rather than `@Sendable`,
    /// unlike the Agent calls above: this one is answered on the main
    /// actor by an observable model, and nothing off it ever calls it.
    @ObservationIgnored var requestWindow: @MainActor () -> Void = {}

    private static let physicalPeerRetentionDuration = Duration.seconds(15)
    /// An online trusted Mac's catalog is browsed again no more than this
    /// often; the Agent persists what it fetched and status carries it. A
    /// minute is long enough that a folder the other Mac has just shared
    /// or stopped sharing sits wrong on the card while the user watches
    /// it, which reads as the Connections view being broken rather than behind.
    /// It is declared beside the snapshot because the wired sentence a row
    /// can carry is only as current as this browse makes its evidence.
    private static let catalogRefreshInterval =
        RotorFSUISnapshot.catalogRefreshInterval
    /// How many Macs one background batch walks. Each browse can hold the
    /// Agent's peer-verb deadline (35 s), so a bounded batch keeps the
    /// coordinator from running for many minutes across a row of
    /// unreachable Macs; the Macs it did not reach keep their unstamped
    /// attempt, which the fair order puts first in the next batch.
    private static let catalogRefreshBatchLimit = 4
    private static let mountEventRefreshDelay = Duration.milliseconds(300)

    /// Nothing about a trust is remembered across launches: a request is a
    /// live question with its own expiry, and status carries it until it is
    /// answered or gone. The App Group's suite is here for the
    /// notification switch alone.
    init(appGroupDefaults: UserDefaults? =
            RotorFSNotificationPreference.sharedDefaults()) {
        self.appGroupDefaults = appGroupDefaults
        snapshot.localDisplayName = Host.current().localizedName
    }

    var canStartConnections: Bool {
        snapshot.fileSystemExtension.allowsConnections
    }

    /// The Connections view's cards, with the store's per-row Connect state.
    var macCards: [RotorFSMacCardPresentation] {
        snapshot.macCards(
            pending: pendingFolders, upgrading: upgradingFolders,
            errors: folderErrors, refusals: catalogRefusals,
            now: catalogClock())
    }


    /// This Mac's setup checklist, with the store's identity failure and
    /// the System Settings instruction the Finder integration item shows.
    var setupChecklist: RotorFSSetupChecklist {
        snapshot.setupChecklist(
            identityError: identityError,
            fileSystemExtensionInstruction:
                fileSystemExtensionSettingsInstruction)
    }

    /// The RotorFS window already presents a sheet: the Trust sheet, the Share
    /// a Folder sheet, or the Agent's folder dialog in front of it. One
    /// window presents one sheet, and no alert appears over a sheet at all,
    /// so a verb that asks in an alert is refused here rather than asking
    /// nothing.
    private var windowPresentsSheet: Bool {
        pairing != nil || trustRequest != nil || shareFolderSheet != nil ||
            isChoosingShareFolder || isPreparingSelectedShareFolder
    }

    /// The RotorFS window already presents something modal, or owes an answer
    /// on something it asked: one of those sheets, one of the window's
    /// alerts — Remove Trust, Change Access, Remove Share, Stop Sharing,
    /// Forget Connection, or the failure any of them leaves behind — or a verb
    /// confirmed in one of those alerts that is still running. Every flow
    /// that would present a second one waits: this is the one predicate
    /// `canBeginShareFolder`, `beginPairing(with:)`, `beginAccessChange`,
    /// `beginTrustRevocation` and the destructive confirmations read, and
    /// the one the disabled reasons are drawn from.
    private var windowIsModal: Bool {
        windowPresentsSheet || trustRevocation != nil ||
            accessChange != nil || destructiveConfirmation != nil ||
            configurationReset != nil ||
            sheetActionError != nil || isPerformingWindowAlertAction
    }

    /// Why Connect… is disabled while the window is busy with something
    /// else than the Trust sheet, which names itself. Share Folder…,
    /// Change Access… and Remove Trust… borrow the same sentence: the
    /// window is asking one thing, and the menu bar reaches all four while
    /// it asks.
    static let windowModalConnectReason =
        RotorFSReportCode.rfs131.message

    /// Why the same flows are refused while a verb the user already
    /// confirmed is still running: nothing is on screen to finish, so the
    /// sentence above would name nothing.
    static let windowAlertActionReason =
        RotorFSReportCode.rfs133.message

    /// Why Change Access…, Remove Trust… and the destructive confirmations
    /// — Remove Share…, Forget Connection… and a share's switch — are
    /// refused right now: the window already presents a sheet or an alert,
    /// or is still running the verb its last alert confirmed, and the alert
    /// each of them asks in is that same window's, so pressing them would
    /// ask nothing at all. All of them are reachable from the menu bar
    /// while the window is modal, so all of them disable by this and their
    /// `begin…` verbs refuse by the same predicate.
    var windowModalActionReason: String? {
        if isPerformingWindowAlertAction { return Self.windowAlertActionReason }
        return windowIsModal ? Self.windowModalConnectReason : nil
    }

    /// Why nothing that opens a folder in Finder can start: Finder
    /// integration is not on. Nil while the state is still being checked:
    /// it answers a moment after launch and there is nothing true to say
    /// until it does. The menu bar's notice says this sentence, since the
    /// menu draws no checklist to say it.
    var finderIntegrationReason: String? {
        switch snapshot.fileSystemExtension {
        case .enabled, .checking: return nil
        case .requiresApproval: return RotorFSReportCode.rfs122.message
        case .unavailable(let detail): return detail
        }
    }

    /// Why Connect, Connect All, Reconnect and Reconnect Now are
    /// unavailable right now: the window is asking something, or Finder
    /// integration is not on. Each of those buttons disables on it and
    /// says it as its tooltip and its VoiceOver hint; the verbs keep
    /// their own guards for a press that waited its turn. Use Faster Link
    /// is not held by Finder integration: its folder is already in Finder.
    var folderConnectDisabledReason: String? {
        windowModalActionReason ?? finderIntegrationReason
    }

    /// Why Connect… on a discovered card is disabled right now: the open
    /// Trust sheet, anything else the window is presenting or running,
    /// else what the card says of the Mac. The menu bar's Connect… stays
    /// clickable while the window is modal, so it needs this reason as much
    /// as the card does, and both disable the button by it.
    func connectDisabledReason(
        for card: RotorFSMacCardPresentation
    ) -> String? {
        if pairing != nil {
            return RotorFSReportCode.rfs132.message
        }
        if let reason = windowModalActionReason { return reason }
        return card.trustDisabledReason
    }

    private static var fileSystemExtensionRequiredError:
        RotorFSActionErrorPresentation {
        RotorFSActionErrorPresentation(
            code: "fskit_not_enabled", step: "connection",
            message: RotorFSReportCode.rfs122.message,
            recovery: "Open System Settings, enable RotorFS in File System Extensions, then retry.",
            remedy: .openFileSystemExtensionsSettings)
    }

    func monitor() async {
        installMountObservers()
        defer { removeMountObservers() }
        while !Task.isCancelled {
            await refresh(presentsActivity: false)
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Finder's eject and the kernel's mount reach the Agent's status on
    /// its next call, so a volume change refreshes within one round trip
    /// instead of waiting on the 5 s poll, which stays as the fallback.
    /// Several events inside 300 ms share one refresh.
    private func installMountObservers() {
        guard mountObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
        ] {
            mountObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleMountEventRefresh()
                }
            })
        }
    }

    private func removeMountObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in mountObservers { center.removeObserver(observer) }
        mountObservers = []
        mountEventRefreshTask?.cancel()
        mountEventRefreshTask = nil
    }

    /// The Agent resolves a Finder eject on every status call, so the
    /// event path asks for status alone: the full refresh would first sit
    /// through the discovery scan, which holds the link for over a
    /// second. Whatever this misses, the poll reports.
    private func scheduleMountEventRefresh() {
        guard mountEventRefreshTask == nil else { return }
        mountEventRefreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: Self.mountEventRefreshDelay) }
            catch {
                self?.mountEventRefreshTask = nil
                return
            }
            guard let self else { return }
            self.mountEventRefreshTask = nil
            guard self.snapshot.serviceAvailable,
                  !self.isPerformingServiceAction else { return }
            do {
                let reply = try await Task.detached(
                    priority: .userInitiated
                ) {
                    try RotorFSServiceClient().status()
                }.value
                self.apply(reply)
            } catch {
                // The poll is the fallback.
            }
        }
    }

    func refresh() async {
        await refresh(presentsActivity: true)
    }

    /// The global preference behind Appearance › Folder color, as it is
    /// now; nil while it is Automatic.
    func readFolderColor() {
        let name = RotorFSPalette.currentFolderColorName(
            in: folderColorDefaults)
        if name != folderColorName { folderColorName = name }
    }

    private func refresh(presentsActivity: Bool) async {
        readFolderColor()
        guard !isPerformingServiceAction else { return }
        if isRefreshInFlight {
            guard presentsActivity, !isRefreshing else { return }
            isRefreshing = true
            defer { isRefreshing = false }
            while isRefreshInFlight {
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
            return
        }

        isRefreshInFlight = true
        if presentsActivity { isRefreshing = true }
        defer {
            isRefreshInFlight = false
            if presentsActivity { isRefreshing = false }
        }

        // launchd started the Agent from a copy that is not installed, and
        // its job goes on naming that copy; or launchd has no job, though
        // the registration is enabled. Either way nothing starts the Agent
        // again before the next login unless this copy submits the job
        // again.
        let now = registrationClock()
        let noteArrived = strayAgentMarkerConsume()
        if noteArrived { strayAgentRepairPending = true }
        let retryDue = registrationAttemptedAt.map {
            now - $0 >= Self.registrationRetryInterval
        } ?? true
        let reason: String?
        if strayAgentRepairPending, noteArrived || retryDue {
            reason = "launchd had started it from a copy of RotorFS that is not installed"
        } else if retryDue, agentJobIsMissing() {
            reason = "launchd had no job for it"
        } else {
            reason = nil
        }
        if let reason {
            registrationAttemptedAt = now
            let reregister = serviceReregister
            do {
                let state = try await Task.detached(priority: .userInitiated) {
                    try reregister()
                }.value
                strayAgentRepairPending = false
                RotorFSLog.host.notice(
                    "Registered the background service again: \(reason, privacy: .public) (\(state.rawValue, privacy: .public))")
            } catch {
                RotorFSLog.host.error(
                    "The background service could not be registered again, and is tried again in a minute: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
            }
        }

        let registrationState = registrationStateRead()
        // Raised here, lowered only with the answer that replaces the
        // approval-era snapshot: a registration just allowed still has
        // the scan and the reload to wait for, and until they return the
        // snapshot holds nothing but what approval left in it. Lowering
        // the flag first would show that as an outage for a moment.
        if registrationState == .requiresApproval {
            snapshot.registrationNeedsApproval = true
        }

        // Readiness, the identity, and discovery come from the Agent,
        // which performs these verbs in-process.
        if registrationState == .enabled {
            async let discoveryOutcome: Result<
                RotorFSPeerDiscoveryResult, Error
            > = Task.detached(priority: .userInitiated) {
                do {
                    return .success(
                        try RotorFSServiceClient().discoverPhysicalPeers())
                } catch {
                    return .failure(error)
                }
            }.value
            do {
                let readiness = try await Task.detached(
                    priority: .userInitiated
                ) {
                    try RotorFSServiceClient().readiness()
                }.value
                snapshot.identity =
                    RotorFSIdentityPresentation(readiness.identity)
                followIdentityOnPairingSheet()
            } catch {
                record(.failure, "Readiness check failed: \(error.localizedDescription)")
            }
            switch await discoveryOutcome {
            case .success(let discovery):
                applyPhysicalPeerDiscovery(discovery)
            case .failure(let error):
                snapshot.physicalPeerInventoryStale =
                    snapshot.physicalPeerInventoryAvailable
                snapshot.physicalPeerDiscoveryDetail = error.localizedDescription
                notePhysicalPeerScanFailure(error)
                if !snapshot.physicalPeerInventoryAvailable {
                    snapshot.physicalPeers = []
                }
                invalidateIneligiblePairingPeer()
            }
        } else {
            // Readiness, the identity, and discovery come from the Agent;
            // until the service is enabled they are unknown, and the
            // registration guidance below is the one thing to show.
            snapshot.physicalPeerInventoryStale =
                snapshot.physicalPeerInventoryAvailable
            snapshot.physicalPeerDiscoveryDetail = nil
            snapshot.physicalPeerScanDeniedLocalNetwork = false
            invalidateIneligiblePairingPeer()
        }

        switch registrationState {
        case .requiresApproval:
            unavailableService(
                .actionRequired(
                    "Turn on RotorFS under Background App Activity in System Settings to enable background sharing."))
            return
        case .notRegistered:
            snapshot.registrationNeedsApproval = false
            unavailableService(.unavailable(
                "RotorFS background sharing is not registered."))
            return
        case .notFound:
            snapshot.registrationNeedsApproval = false
            unavailableService(.unavailable(
                "RotorFS background sharing is missing from the app."))
            return
        case .enabled:
            break
        }

        do {
            let reply = try await Task.detached(priority: .userInitiated) {
                try RotorFSServiceClient().reload()
            }.value
            snapshot.registrationNeedsApproval = false
            apply(reply)
            record(
                reply.success ? .information : .warning,
                reply.message ?? "Service status refreshed.")
            ensureIdentity()
            refreshCatalogsIfNeeded()
        } catch {
            snapshot.registrationNeedsApproval = false
            applyServiceFailure(error)
            record(.failure, snapshot.serviceHealth.detail
                ?? error.localizedDescription)
        }
    }

    /// A scan that Local Network permission refused is the one scan
    /// failure that is a setup step: the cable cannot be browsed without
    /// the permission, and no listener need have met the refusal for
    /// status to report it. A failure of any other kind says nothing
    /// about the permission, so it leaves the last answer standing.
    func notePhysicalPeerScanFailure(_ error: Error) {
        if (error as? RotorFSCommandError)?.code
            == "local_network_access_denied" {
            snapshot.physicalPeerScanDeniedLocalNetwork = true
        }
    }

    private func unavailableService(_ health: RotorFSServiceHealth) {
        snapshot.serviceAvailable = false
        snapshot.configurationProblem = nil
        identityAttemptedThisEpoch = false
        snapshot.serviceHealth = health
        snapshot.serviceTrouble = health.detail ?? health.title
        markInventoriesStale()
        snapshot.lastUpdated = Date()
        invalidateIneligiblePairingPeer()
        record(.warning, health.detail ?? health.title)
    }

    func setFileSystemExtensionState(_ state: RotorFSFileSystemExtensionState) {
        snapshot.fileSystemExtension = state
        // The System Settings instruction has been followed once the
        // extension is allowed.
        if state.allowsConnections {
            fileSystemExtensionSettingsInstruction = nil
        }
        pruneObsoleteFolderErrors()
    }

    /// The row a saved connection sits on in the Connections view: its trust and
    /// remote share.
    private static func rowID(
        of mount: RotorFSMountPresentation
    ) -> RotorFSMacFolderRow.ID {
        RotorFSMacFolderRow.ID(
            trustID: mount.peerTrustID, shareID: mount.remoteShareID)
    }

    /// A row's error stays until the user dismisses it or it no longer
    /// applies: a Connect refused for the missing Finder extension is clear
    /// once the extension is allowed, and a Connect that timed out or lost
    /// its reply is clear once status shows the connection mounted and
    /// running, since the Agent finished the mount after all. An error about
    /// something that has since gone goes too, since it answers a press
    /// about something that no longer exists: a Reconnect refused for a
    /// volume the reader then ejected — the row's volume going from
    /// mounted to not between two passes — and a dismissal of a warning or
    /// failure that is no longer there. A refusal about a volume already
    /// gone when Reconnect was pressed stays for the reader to read, and a
    /// Reconnect refused while the volume is still in Finder stays, as
    /// `Last reconnect attempt`, however the catalog moves. A Connect the
    /// other Mac's catalog refused stays as well, but a newer catalog can
    /// answer it: see `followCatalogRefusals`. Runs on every status
    /// application and extension-state change, and once a Connect's error
    /// is set; the row projection hides the same error by the same test
    /// until the next one runs.
    private func pruneObsoleteFolderErrors() {
        let extensionAllowsConnections =
            snapshot.fileSystemExtension.allowsConnections
        // One pass over the rows the Connections view shows, so the prune binds a
        // folder to the same mount the row does.
        let rows = snapshot.macCards().flatMap(\.folders)
        let rowsByID = Dictionary(
            rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mountedNow = Set(rows.filter { $0.mount?.isMounted == true }.map(\.id))
        pruneGeneration += 1
        for rowID in foldersMountedAtLastPrune.subtracting(mountedNow) {
            folderEjectedAtPrune[rowID] = pruneGeneration
        }
        foldersMountedAtLastPrune = mountedNow
        folderErrors = folderErrors.filter { rowID, error in
            if extensionAllowsConnections,
               error.code == Self.fileSystemExtensionRequiredError.code {
                return false
            }
            // A row the projection no longer produces — its trust revoked,
            // its share withdrawn by the other Mac — has nowhere to show
            // the error and no Dismiss to clear it, so it would otherwise
            // stay for the life of the process.
            guard let row = rowsByID[rowID] else {
                return pendingFolders.contains(rowID)
            }
            // A refused Use Faster Link says why RotorFS did not upgrade
            // the folder's connection for as long as the offer stands, or
            // while the handover it began has left the folder interrupted;
            // once the connection is upgraded, or there is nothing faster
            // to upgrade it to, the sentence is history.
            if error.step == "connection_upgrade" {
                return row.upgradeIsAvailable || row.mount?.interruption != nil
            }
            if row.isConnected { return false }
            switch error.step {
            case "connection_reconnect":
                return (folderEjectedAtPrune[rowID] ?? -1) <=
                    (reconnectPressedAtPrune[rowID] ?? Int.max)
            case "connection_interruption_dismissal":
                return row.mount?.interruption != nil
            case "connection_failure_dismissal":
                return row.mount?.state == .failed
            default:
                return true
            }
        }
        followCatalogRefusals(rowsByID)
    }

    /// Keeps each row's record of a Connect the other Mac's catalog
    /// refused. The record starts once the row's catalog entry gives, as
    /// its reason for not serving the folder, the sentence the row's error
    /// or failed session says. It is answered once a newer entry no longer
    /// gives that reason: the folder is shared again, or not served for
    /// another reason. An answered record stays answered until the next
    /// press clears it. It goes once nothing on the row says the refusal
    /// any more. When the failed session's record says an answered refusal,
    /// the store's own copy goes: that record and its Dismiss Failure
    /// Warning carry it from then on, so one dismissal takes it away.
    private func followCatalogRefusals(
        _ rowsByID: [RotorFSMacFolderRow.ID: RotorFSMacFolderRow]
    ) {
        var followed: [RotorFSMacFolderRow.ID: RotorFSCatalogRefusal] = [:]
        for (rowID, row) in rowsByID {
            let errorSentence = folderErrors[rowID]?.connectRefusalSentence
            let recordSentence = row.failedStartSentence
            func isSaid(_ sentence: String) -> Bool {
                sentence == errorSentence || sentence == recordSentence
            }
            let kept = catalogRefusals[rowID].flatMap {
                isSaid($0.sentence) ? $0 : nil
            }
            let started = row.share?.refusalSentence.flatMap {
                isSaid($0) ? RotorFSCatalogRefusal(sentence: $0) : nil
            }
            guard var refusal = kept ?? started else { continue }
            if let share = row.share,
               share.refusalSentence != refusal.sentence {
                refusal.isAnswered = true
            }
            if refusal.isAnswered, recordSentence == refusal.sentence,
               errorSentence == refusal.sentence {
                folderErrors[rowID] = nil
            }
            followed[rowID] = refusal
        }
        if followed != catalogRefusals { catalogRefusals = followed }
    }

    /// A share row's refusal stays until the user dismisses it or it no
    /// longer applies: the share is gone from a current inventory, or the
    /// state its refused verb asked for is the state the share is in now —
    /// a stop the Agent refused while a client was still connected does not
    /// go on accusing the row once the share has stopped. The verb is read
    /// from the error's own step, so nothing else has to be remembered.
    /// Runs on every status application, as the folder-row prune does.
    private func pruneObsoleteShareErrors() {
        guard snapshot.shareInventoryState.hasCurrentTruth else { return }
        let sharesByID = Dictionary(
            snapshot.shares.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in
                first
            })
        shareErrors = shareErrors.filter { shareID, error in
            sharesByID[shareID]?.stillRefuses(error) ?? false
        }
    }

    private func markInventoriesStale() {
        snapshot.shareInventoryStale = snapshot.shareInventoryAvailable
        snapshot.mountInventoryStale = snapshot.mountInventoryAvailable
        snapshot.trustInventoryStale = snapshot.trustInventoryAvailable
        snapshot.shares = snapshot.shares.map {
            $0.withStaleRuntimeSessions(
                "Runtime session status is unavailable until RotorFS refreshes.")
        }
        // Every path that stales the inventories — a service that went
        // away, a registration that needs approval or is gone, an alert
        // action that never reached an answer — passes here, so this is
        // where a decision sheet loses the inventory that vouched for it.
        presentTrustRequest()
    }

    func applyPhysicalPeerDiscovery(
        _ discovery: RotorFSPeerDiscoveryResult,
        observedAt: ContinuousClock.Instant = ContinuousClock().now
    ) {
        let previousPeers = snapshot.physicalPeers
        // Only a scan that followed a scan can say when a Mac left: rows
        // carried through a stretch with no discovery at all are of
        // unknown age, so a Mac missing from the first scan after one is
        // not stamped as having left just now.
        let previousWereScanned = snapshot.hasCurrentPhysicalPeerTruth
        let currentPeers = discovery.peers.map(mapPhysicalPeer)
        let currentIDs = Set(currentPeers.map(\.id))

        physicalPeerRetention = physicalPeerRetention.filter {
            !currentIDs.contains($0.key) && $0.value.remainsVisible(
                at: observedAt,
                for: Self.physicalPeerRetentionDuration)
        }
        for peer in previousPeers where !currentIDs.contains(peer.id) {
            guard previousWereScanned,
                  peer.mappingState != .recentlyUnavailable,
                  physicalPeerRetention[peer.id] == nil else { continue }
            physicalPeerRetention[peer.id] = RotorFSPhysicalPeerRetentionRecord(
                peer: peer, disappearedAt: observedAt,
                disappearedDate: Date())
        }

        let unavailablePeers = previousPeers.compactMap {
            physicalPeerRetention[$0.id]?.unavailablePeer
        }
        snapshot.physicalPeerInventoryAvailable = true
        snapshot.physicalPeerInventoryStale = false
        snapshot.physicalPeerDiscoveryDetail = discovery.detail
        // Any result lowers it, one that found no cable to browse
        // included: with no listener there is then nothing that could
        // say the permission was given, and a step that stays after the
        // person took it is worse than one that returns with the cable.
        snapshot.physicalPeerScanDeniedLocalNetwork = false
        snapshot.physicalPeers = currentPeers + unavailablePeers
        // Retained rows carry no trust association of their own, and a
        // present row's was derived a moment ago; one pass gives both the
        // association the current trust records imply.
        reassociatePhysicalPeers()
        invalidateIneligiblePairingPeer()

        // A trusted Mac back on the cable gets its catalog looked at; the
        // throttle inside decides whether a browse is due.
        refreshCatalogsIfNeeded()
    }

    /// The Trust sheet follows this Mac's identity. A sheet opened before
    /// the automatic identity creation finished captured no fingerprint and
    /// so shows no code; every place the store takes the identity from the
    /// Agent (readiness, status, the creation result) hands the current
    /// fingerprint to the open sheet, so Trust enables on its own instead
    /// of after a Cancel and reopen. A sheet with the verb in flight is
    /// left alone, waiting on the other Mac's person included: the code
    /// the user verified is the code the Agent is verifying. A failed
    /// sheet takes the fingerprint so Try Again has the code; the
    /// disappeared notice takes it harmlessly.
    private func followIdentityOnPairingSheet() {
        guard var state = pairing, !state.isTrusting else { return }
        let fingerprint = snapshot.identity?.fingerprint
        let notice = snapshot.pairingIdentityNotice(
            identityError: identityError)
        guard state.localFingerprint != fingerprint ||
                state.identityNotice != notice else { return }
        state.updateLocalIdentity(fingerprint: fingerprint, notice: notice)
        pairing = state
    }

    /// The Trust sheet stops offering Trust the moment the discovered card
    /// would, by the card's own rule (`trustEligibility(of:)`): the sheet's
    /// Mac left the link before Trust was pressed, the scan went stale, the
    /// service went away, or the Mac's mapping changed. A Mac gone from the
    /// current inventory is the disappeared notice; any other refusal is a
    /// failure the user can Try Again from once the Mac is back. Neither
    /// revives on its own; the one thing that closes either without the
    /// user is status confirming the trust for the sheet's Mac, which
    /// `apply(_:)` acts on.
    /// `trust()` runs the same check before starting the verb, so a sheet
    /// left ready by a plain snapshot change cannot reach the Agent with a
    /// stale discovery ID.
    ///
    /// A card that is still the sheet's own Mac is also taken: this is the
    /// one place a ready sheet reads the current scan, so it is where the
    /// sheet follows its Mac's card, and Retry comes back through here
    /// after a refusal.
    private func invalidateIneligiblePairingPeer() {
        guard var state = pairing, state.phase == .ready else { return }
        guard let peer = snapshot.physicalPeers.first(where: {
            $0.id == state.peer.id
        }), peer.isPresent else {
            state.phase = .peerDisappeared
            pairing = state
            return
        }
        // The code the user is comparing describes one pair of
        // fingerprints, and the Agent's verb pins whatever identity the
        // discovery ID it carries advertises when it runs. An honest Mac
        // derives its discovery ID from its fingerprint, so an ID that
        // has changed identity under an open sheet is exactly the
        // substitution the code exists to defeat: it is a failure, not
        // the disappeared notice, and Try Again starts from a fresh
        // sheet.
        guard peer.fingerprint == state.peer.fingerprint else {
            state.phase = .failed(RotorFSActionErrorPresentation(
                code: "peer_identity_changed", step: "peer_trust",
                message: RotorFSReportCode.rfs400.message,
                recovery: RotorFSReportCode.rfs400.recovery))
            pairing = state
            return
        }
        // Same Mac, same identity: the card the current scan draws is the
        // one the sheet describes, including the port it presents and how
        // many links folded into it. The sheet takes it, so a second cable
        // plugged in under an open sheet, or a Mac that moved to another
        // port, moves the line under the code — and the Trust that follows
        // names the port the reader is looking at. Only the ready phase
        // reaches here, so nothing follows once Trust is pressed.
        state.follow(peer)
        let eligibility = snapshot.trustEligibility(of: peer)
        guard !eligibility.canTrust else {
            if pairing != state { pairing = state }
            return
        }
        state.phase = .failed(RotorFSActionErrorPresentation(
            code: "peer_trust_unavailable", step: "peer_trust",
            message: eligibility.disabledReason ??
                RotorFSUISnapshot.staleDiscoveryTrustDisabledReason,
            recovery: snapshot.serviceAvailable
                ? "Check the Thunderbolt cable, then wait for RotorFS to scan again."
                : "Wait for RotorFS's background service to come back, then try again."))
        pairing = state
    }

    private func mapPhysicalPeer(
        _ peer: RotorFSPhysicalPeer
    ) -> RotorFSPhysicalPeerPresentation {
        let trustID = snapshot.trustedMacs.first(where: {
            $0.canUseTrust && $0.fingerprint == peer.identityFingerprint
        })?.id
        return RotorFSPhysicalPeerPresentation(
            id: peer.discoveryID, displayName: peer.displayName,
            address: peer.address,
            fingerprint: peer.identityFingerprint,
            controlPort: peer.controlPort,
            bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
            mappingState: RotorFSThunderboltPeerMappingState(
                rawValue: peer.mappingState.rawValue) ?? .unavailable,
            disabledReason: peer.disabledReason, trustedPeerID: trustID,
            hardwareModel: peer.hardwareModel,
            portLabel: peer.portLabel, linkCount: peer.linkCount,
            standaloneLinkCount: peer.standaloneLinkCount,
            folderLinkCount: peer.folderLinkCount,
            links: peer.links ?? [])
    }

    private func reassociatePhysicalPeers() {
        snapshot.physicalPeers = snapshot.physicalPeers.map { peer in
            RotorFSPhysicalPeerPresentation(
                id: peer.id, displayName: peer.displayName,
                address: peer.address,
                fingerprint: peer.fingerprint,
                controlPort: peer.controlPort,
                bridgeMember: peer.bridgeMember,
                rdmaDevice: peer.rdmaDevice,
                mappingState: peer.mappingState,
                disabledReason: peer.disabledReason,
                trustedPeerID: snapshot.trustedMacs.first(where: {
                    $0.canUseTrust && $0.fingerprint == peer.fingerprint
                })?.id,
                hardwareModel: peer.hardwareModel,
                lastSeenAt: peer.lastSeenAt,
                portLabel: peer.portLabel, linkCount: peer.linkCount,
            standaloneLinkCount: peer.standaloneLinkCount,
            folderLinkCount: peer.folderLinkCount,
            links: peer.links)
        }
    }

    // MARK: - Share a Folder: the Agent's folder dialog

    /// The folder dialog belongs to RotorFS's background service, which
    /// keeps access to the chosen folder for as long as it is shared. The
    /// app yields activation so the dialog opens in front. Cancelling the
    /// task closes the dialog.
    private func launchShareFolderChoice(closesEmptySheet: Bool) {
        guard shareFolderChoiceTask == nil,
              let sheetID = shareFolderSheet?.id else { return }
        isChoosingShareFolder = true
        NSApplication.shared.yieldActivation(
            toApplicationWithBundleIdentifier: rotorFSAgentSigningIdentifier)
        shareFolderChoiceTask = Task { @MainActor [weak self] in
            defer {
                self?.shareFolderChoiceTask = nil
                self?.isChoosingShareFolder = false
                // The dialog is the last thing the window had open when
                // the sheet behind it was cancelled, so this is where that
                // window becomes free.
                self?.presentDeferredTrustRequest()
            }
            do {
                let folder = try await Self.chooseShareFolderOnThread()
                guard let self, !Task.isCancelled else { return }
                self.finishShareFolderChoice(
                    folder, sheetID: sheetID,
                    closesEmptySheet: closesEmptySheet)
            } catch {
                guard let self, !Task.isCancelled,
                      !(error is CancellationError) else { return }
                self.failShareFolderChoice(error, sheetID: sheetID)
            }
        }
    }

    /// The choice waits on the user for as long as the dialog is open, so
    /// it runs on a thread of its own rather than on the cooperative pool;
    /// cancelling invalidates the client's connection, which closes the
    /// dialog and ends the wait.
    private static func chooseShareFolderOnThread() async throws
        -> RotorFSChosenShareFolder?
    {
        try await userAnsweredClientCall(name: "RotorFS folder choice") {
            call in
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            return try client.chooseShareFolder()
        }
    }

    /// One Agent verb whose reply waits on a person — the folder dialog,
    /// macOS's notification alert — run on a thread of its own. Both are
    /// open for as long as the user leaves them open, which is no wait to
    /// hold a cooperative-pool thread through. The body registers its
    /// client on the handle this task's cancellation reaches, so
    /// cancelling invalidates that connection, which ends the request the
    /// Agent is holding; the failure it then reports reads as the
    /// cancellation rather than as an Agent that went away.
    private static func userAnsweredClientCall<Value: Sendable>(
        name: String,
        _ body: @escaping @Sendable (RotorFSCancellableClientCall) throws
            -> Value
    ) async throws -> Value {
        let call = RotorFSCancellableClientCall()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let thread = Thread {
                    continuation.resume(with: Result {
                        do {
                            return try body(call)
                        } catch {
                            if call.isCancelled { throw CancellationError() }
                            throw error
                        }
                    })
                }
                thread.name = name
                thread.qualityOfService = .userInitiated
                thread.start()
            }
        } onCancel: {
            call.cancel()
        }
    }

    /// The folder dialog has closed. A chosen folder lands on the sheet.
    /// The dialog Share Folder… opened by itself, cancelled, closes the
    /// sheet with it: nothing was chosen, so there is nothing on it to
    /// confirm, and leaving it up made the user cancel twice to back out.
    /// A dialog the user opened with Choose… on the sheet is theirs to
    /// cancel, and leaves the sheet and whatever it holds as they were.
    func finishShareFolderChoice(
        _ folder: RotorFSChosenShareFolder?, sheetID: UUID,
        closesEmptySheet: Bool
    ) {
        if let folder {
            applyShareFolderChoice(folder, sheetID: sheetID)
            return
        }
        guard closesEmptySheet,
              let sheet = shareFolderSheet, sheet.id == sheetID,
              sheet.phase == .editing, sheet.folder == nil else { return }
        shareFolderSheet = nil
    }

    /// The chosen folder lands on the sheet while it is still editing; a
    /// sheet past Share keeps what it has.
    private func applyShareFolderChoice(
        _ folder: RotorFSChosenShareFolder, sheetID: UUID
    ) {
        guard var sheet = shareFolderSheet, sheet.id == sheetID,
              sheet.phase == .editing else {
            return
        }
        sheet.folder = RotorFSShareFolderSelection(
            path: folder.path, name: folder.name, grant: folder.grant)
        shareFolderSheet = sheet
    }

    private func failShareFolderChoice(_ error: Error, sheetID: UUID) {
        guard var sheet = shareFolderSheet, sheet.id == sheetID,
              sheet.phase == .editing else {
            return
        }
        sheet.phase = .failed(actionError(
            error, step: "share_creation",
            recovery: "Try choosing the folder again."))
        shareFolderSheet = sheet
        record(.failure, "share_creation failed: \(error.localizedDescription)")
    }

    /// Choose… on the sheet: the same dialog, replacing the folder.
    var canChooseShareFolder: Bool {
        snapshot.serviceAvailable && hasShareFolderIdentity &&
            !isChoosingShareFolder && !isPreparingSelectedShareFolder &&
            shareFolderSheet?.phase == .editing
    }

    func chooseShareFolder() {
        guard canChooseShareFolder else { return }
        launchShareFolderChoice(closesEmptySheet: false)
    }

    /// Asks the Agent for this Mac's identity and refreshes; `ensureIdentity`
    /// owns what happens on failure.
    private func createIdentityAndRefresh() async throws {
        let create = requestIdentityCreation
        let identity = try await Task.detached(priority: .userInitiated) {
            try create()
        }.value
        snapshot.identity = RotorFSIdentityPresentation(identity)
        followIdentityOnPairingSheet()
        record(.success, "RotorFS identity created.")
        await refreshAfterMutation()
    }

    func cancelActiveOperationsForTermination() {
        pendingConnectionObservations.removeAll()
        shareFolderChoiceTask?.cancel()
        selectedShareFolderTask?.cancel()
        notificationAuthorizationTask?.cancel()
        cancelBackgroundCatalogRefreshes()
        for task in folderTasks.values { task.cancel() }
        pairingTask?.cancel()
        identityTask?.cancel()
        mountEventRefreshTask?.cancel()
    }

    // MARK: - The Connections view: per-folder Connect

    /// Connect on one folder row. A saved connection is started; a
    /// catalog-only folder is connected through its Mac's trust, and the
    /// Agent hands back the existing connection when one is already saved
    /// for that share. The row then waits for its mount and shows it in
    /// Finder. The other rows stay interactive and `refresh()` keeps
    /// running, but the folders connect one at a time: a press made while
    /// another folder connects waits for `connectTurn` until that folder
    /// has left `starting`, mounted or failed, for at most about two
    /// minutes of observation. The Finder-integration gate is a
    /// per-row error rather than a sheet. The row and card a button
    /// captured may predate a status or scan that took the Mac offline,
    /// revoked its trust or staled an inventory, so the verb re-derives
    /// the current row from `macCards` and acts only if that row still
    /// offers Connect; a stale press is quietly refused, the projection
    /// having already withdrawn the button. Both Agent verbs go through
    /// `startConnectionCall` and `connectShareCall`, which a test drives
    /// without an Agent and which carry the cancellation handle, so
    /// terminating the app ends the request rather than waiting out the
    /// long connect timeout.
    func connect(
        _ row: RotorFSMacFolderRow, of mac: RotorFSMacCardPresentation
    ) {
        // The menu bar draws this row too, and it stays clickable while
        // the window asks, so the verb refuses by the same predicate its
        // button disables on.
        guard windowModalActionReason == nil else { return }
        guard row.macID == mac.id,
              let current = macCards.first(where: { $0.id == mac.id })?
                  .folders.first(where: { $0.id == row.id }),
              current.offersConnect,
              folderTasks[current.id] == nil else { return }
        guard canStartConnections else {
            if let refusal = fileSystemExtensionRefusal {
                folderErrors[current.id] = refusal
            }
            return
        }
        let rowID = current.id
        // A verb to the other Mac follows; the background browses give up
        // the link rather than making it wait behind them.
        cancelBackgroundCatalogRefreshes()
        pendingFolders.insert(rowID)
        folderErrors[rowID] = nil
        catalogRefusals[rowID] = nil
        folderTasks[rowID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pendingFolders.remove(rowID)
                self.folderTasks[rowID] = nil
            }
            // Folders on this Mac connect one at a time: two connects that
            // set up their Thunderbolt links in the same moment can fail
            // one of them. A press made while another folder connects
            // waits here with its row reading Connecting…, and one
            // cancelled while it waits never reaches the Agent.
            do { try await self.connectTurn.take() } catch { return }
            defer { self.connectTurn.handOn() }
            // The press may have waited, so it acts on the row as it is
            // now, and only if that row still offers Connect.
            guard let row = self.currentRow(current), row.connectIsAvailable
            else { return }
            guard self.canStartConnections else {
                if let refusal = self.fileSystemExtensionRefusal {
                    self.folderErrors[rowID] = refusal
                }
                return
            }
            if let error = await self.connectSelectedShare(
                trustID: row.trustID, shareID: row.shareID, name: row.name,
                macDisplayName: row.macDisplayName, mount: row.mount) {
                self.folderErrors[rowID] = error
                // The failed Connect's own status may already have brought
                // the catalog that gives this refusal's reason; the record
                // starts now rather than on whichever pass comes next, so
                // a catalog that shares the folder again before then still
                // answers it.
                self.pruneObsoleteFolderErrors()
            }
            await self.holdTurnWhileStarting()
        }
    }

    /// Why a folder cannot be opened until Finder integration is settled,
    /// as the row shows it. The extension state is checked at launch and
    /// answers a moment later; until it does there is nothing true to
    /// tell the user, and the button will work on its own — so that state
    /// refuses the press and records nothing. A state that is unavailable
    /// for its own reason says that reason, not the approval instruction,
    /// which would be wrong advice.
    private var fileSystemExtensionRefusal:
        RotorFSActionErrorPresentation? {
        switch snapshot.fileSystemExtension {
        case .enabled, .checking: return nil
        case .requiresApproval: return Self.fileSystemExtensionRequiredError
        case .unavailable(let detail):
            return RotorFSActionErrorPresentation(
                code: "fskit_unavailable", step: "connection",
                message: detail,
                recovery: "Resolve the Finder integration issue, then connect again.")
        }
    }

    /// Reconnect on an interrupted row: the same shape as Connect, and
    /// deliberately the same `folderTasks`/`pendingFolders` key, so one
    /// row can never have a Connect and a Reconnect in flight together.
    /// The row is re-derived from `macCards` for the same reason Connect
    /// re-derives it — the press may predate the status that withdrew the
    /// button — and the interruption's event id is read from that current
    /// row, so what the Agent is asked to resume is what the user last
    /// saw. The volume stays mounted throughout; what the wait watches
    /// for is the resumed session reporting the connection running again.
    func reconnect(
        _ row: RotorFSMacFolderRow, of mac: RotorFSMacCardPresentation
    ) {
        guard windowModalActionReason == nil else { return }
        guard row.macID == mac.id,
              let current = macCards.first(where: { $0.id == mac.id })?
                  .folders.first(where: { $0.id == row.id }),
              current.offersReconnect,
              let eventID = current.mount?.interruption?.eventID,
              folderTasks[current.id] == nil else { return }
        guard canStartConnections else {
            if let refusal = fileSystemExtensionRefusal {
                folderErrors[current.id] = refusal
            }
            return
        }
        let rowID = current.id
        // A verb to the other Mac follows; the background browses give up
        // the link rather than making it wait behind them.
        cancelBackgroundCatalogRefreshes()
        pendingFolders.insert(rowID)
        folderErrors[rowID] = nil
        catalogRefusals[rowID] = nil
        reconnectPressedAtPrune[rowID] = pruneGeneration
        folderTasks[rowID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pendingFolders.remove(rowID)
                self.folderTasks[rowID] = nil
            }
            // The same turn as Connect, with the same check once it comes.
            // The event id stays the one the row showed at the press, so a
            // newer interruption that arrived while the press waited is the
            // Agent's to refuse, never resumed unseen.
            do { try await self.connectTurn.take() } catch { return }
            defer { self.connectTurn.handOn() }
            guard let row = self.currentRow(current), row.reconnectIsAvailable,
                  let mount = row.mount else { return }
            guard self.canStartConnections else {
                if let refusal = self.fileSystemExtensionRefusal {
                    self.folderErrors[rowID] = refusal
                }
                return
            }
            if let error = await self.resumeConnection(
                id: mount.id, eventID: eventID, name: row.name) {
                self.folderErrors[rowID] = error
            }
            await self.holdTurnWhileStarting()
        }
    }

    /// Use Faster Link on a running row: the Agent hands the volume over
    /// and resumes it over the fastest route it finds, without an eject.
    /// The same `folderTasks`/`pendingFolders` key and turn as Connect and
    /// Reconnect, so one row has one press in flight, and the row is
    /// re-derived from `macCards` for the same reason theirs is. The volume
    /// stays in Finder throughout, so nothing is revealed when it is back.
    func upgrade(
        _ row: RotorFSMacFolderRow, of mac: RotorFSMacCardPresentation
    ) {
        guard windowModalActionReason == nil else { return }
        guard row.macID == mac.id,
              let current = macCards.first(where: { $0.id == mac.id })?
                  .folders.first(where: { $0.id == row.id }),
              current.offersUpgrade, let mount = current.mount,
              folderTasks[current.id] == nil else { return }
        let rowID = current.id
        cancelBackgroundCatalogRefreshes()
        pendingFolders.insert(rowID)
        upgradingFolders.insert(rowID)
        folderErrors[rowID] = nil
        folderTasks[rowID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pendingFolders.remove(rowID)
                self.upgradingFolders.remove(rowID)
                self.folderTasks[rowID] = nil
            }
            do { try await self.connectTurn.take() } catch { return }
            defer { self.connectTurn.handOn() }
            guard let row = self.currentRow(current), row.upgradeIsAvailable
            else { return }
            if let error = await self.moveConnection(
                id: mount.id, name: row.name) {
                self.folderErrors[rowID] = error
            }
            await self.holdTurnWhileStarting()
        }
    }

    /// One row's Use Faster Link, as its task runs it: the Agent's upgrade
    /// verb, which answers once the volume answered its handover and the
    /// resume that takes it over has started, then the same wait for the
    /// row to report ready that a Reconnect makes. A refusal — a volume
    /// that kept its session, a connection that is not running — is the
    /// Agent's own sentence on the row.
    private func moveConnection(
        id: UUID, name: String
    ) async -> RotorFSActionErrorPresentation? {
        let recovery = "Review the folder's status, then try again."
        do {
            let upgradeConnection = upgradeConnectionCall
            let reply = try await cancellableClientCall {
                try upgradeConnection(id, $0)
            }
            try Task.checkCancellation()
            apply(reply, attribution: .row)
            guard reply.success else {
                throw RotorFSCommandError(
                    code: "connection_upgrade_rejected",
                    step: "connection_upgrade",
                    message: reply.message ??
                        "The RotorFS service rejected the request to use a faster link.",
                    recovery: recovery)
            }
            guard try await waitForConnection(
                id: id, resuming: true, revealing: false) == .ready
            else { return nil }
        } catch is CancellationError {
            return nil
        } catch {
            record(
                .failure,
                "Use Faster Link for \(name) failed: \(error.localizedDescription)")
            return actionError(
                error, step: "connection_upgrade", recovery: recovery)
        }
        record(.success, "Upgraded the connection to \(name).")
        return nil
    }

    /// One row's Reconnect, as its task runs it: the Agent's resume verb,
    /// which records intent and answers at once as its start verb does,
    /// then the same wait for the row to report ready. A refusal — trust
    /// removed, the volume ejected meanwhile, an Agent that has since
    /// restarted, a press that answers a stale interruption — is the
    /// Agent's own sentence, and it lands on the row rather than on the
    /// service, since the service is answering perfectly well.
    private func resumeConnection(
        id: UUID, eventID: UUID, name: String
    ) async -> RotorFSActionErrorPresentation? {
        do {
            let reconnectConnection = reconnectConnectionCall
            let reply = try await cancellableClientCall {
                try reconnectConnection(id, eventID, $0)
            }
            try Task.checkCancellation()
            apply(reply, attribution: .row)
            guard reply.success else {
                throw RotorFSCommandError(
                    code: "connection_reconnect_rejected",
                    step: "connection_reconnect",
                    message: reply.message ??
                        "The RotorFS service rejected the reconnect request.",
                    recovery: "Review the folder's status, then reconnect.")
            }
            guard try await waitForConnection(id: id, resuming: true) == .ready else { return nil }
        } catch is CancellationError {
            return nil
        } catch {
            record(
                .failure,
                "Reconnect \(name) failed: \(error.localizedDescription)")
            return actionError(
                error, step: "connection_reconnect",
                recovery: "Review the folder's status, then reconnect.")
        }
        record(.success, "Reconnected \(name).")
        return nil
    }

    /// One row's Connect, as its task runs it: a saved connection through
    /// `retryMount`, a catalog-only folder through its Mac's trust; either
    /// way the task then waits for the mount and shows it in Finder. A
    /// failure first asks status whether one exact saved connection for
    /// this share became active anyway, an overlapping result, and waits
    /// for that instead of reporting an error. Returns the row's error, or
    /// nil once the folder is ready, still starting, or the task was cancelled.
    private func connectSelectedShare(
        trustID: UUID, shareID: UUID, name: String, macDisplayName: String,
        mount: RotorFSMountPresentation?
    ) async -> RotorFSActionErrorPresentation? {
        let observation: ConnectionObservation
        do {
            if let mount {
                observation = try await retryMount(connectionID: mount.id)
            } else {
                let connectShare = connectShareCall
                // Connects already wait for each other at `connectTurn`;
                // what can still hold one here is the Trust sheet's
                // transaction or Remove Trust ahead of it in the Agent's
                // trust-verb queue, which it waits behind rather than
                // spending its deadline in that queue.
                let result = try await admittingTrustVerb {
                    try await cancellableClientCall {
                        try connectShare(trustID, shareID, $0)
                    }
                }
                try Task.checkCancellation()
                // The Agent saved the connection either way; the row
                // shows it beside any mount error rather than on the
                // next poll.
                await refreshAfterMutation()
                if result.outcome == .trustActiveMountFailed {
                    throw result.mountError.map {
                        RotorFSCommandError(
                            code: $0.code, step: $0.step,
                            message: $0.message, recovery: $0.recovery)
                    } ?? RotorFSCommandError(
                        code: "trust_active_mount_failed",
                        step: "connection",
                        message: RotorFSReportCode.rfs401.message,
                        recovery: "Connect again. RotorFS keeps the saved connection.")
                }
                observation = try await waitForConnection(id: result.connection.id)
            }
        } catch is CancellationError {
            return nil
        } catch {
            if let reconciled = await reconcileActiveConnection(
                trustID: trustID, shareID: shareID) {
                if reconciled == .ready { record(.success, "Connected \(name).") }
                return nil
            }
            record(
                .failure,
                "Connect \(name) failed: \(error.localizedDescription)")
            // Both mappers take the Agent's sentence and put it in the
            // row's own words, naming the Mac as the card names it; each
            // passes every other code straight through.
            return actionError(
                error,
                step: mount == nil ? "peer_connect_share" : "connection",
                recovery: "Review the folder's status, then connect again."
            ).namingDroppedShare(of: macDisplayName)
                .namingUnreachablePeer(of: macDisplayName)
        }
        if observation == .ready { record(.success, "Connected \(name).") }
        return nil
    }

    /// Starts a saved connection: a transition already under way is
    /// accepted as it is; otherwise the Agent's start verb runs, through
    /// the `startConnectionCall` seam and the cancellation handle it
    /// carries. Either way the task then waits for the mount.
    ///
    /// The row's mount is the Agent's own inventory, so there is nothing
    /// to reload before starting it: a connection the Agent does not have
    /// says so in the reply, on the row.
    private func retryMount(connectionID id: UUID) async throws -> ConnectionObservation {
        if let observation = try await waitForActiveConnection(id: id) { return observation }
        let startConnection = startConnectionCall
        let startReply = try await cancellableClientCall {
            try startConnection(id, $0)
        }
        try Task.checkCancellation()
        apply(startReply, attribution: .row)
        guard startReply.success else {
            throw RotorFSCommandError(
                code: "connection_start_rejected", step: "connection",
                message: startReply.message ??
                    "The RotorFS service rejected the connection request.",
                recovery: "Resolve the service issue, then connect again.")
        }
        return try await waitForConnection(id: id)
    }

    /// After a failed Connect: status says whether exactly one saved
    /// connection for `shareID` through `trustID` is starting, running, or
    /// mounted regardless, an overlapping result. If so the task waits for
    /// that mount and reports ready or pending; a status failure leaves
    /// the original error to the caller.
    private func reconcileActiveConnection(
        trustID: UUID, shareID: UUID
    ) async -> ConnectionObservation? {
        do {
            let status = connectionStatusCall
            let reply = try await Task.detached(priority: .userInitiated) {
                try status()
            }.value
            guard reply.success, reply.status.inventoryError == nil else {
                return nil
            }
            apply(reply)
            let matches = snapshot.mounts.filter {
                $0.peerTrustID == trustID &&
                    $0.remoteShareID == shareID &&
                    ($0.state == .starting || $0.state == .running ||
                        $0.mounted)
            }
            guard matches.count == 1, let mount = matches.first else {
                return nil
            }
            return try await waitForConnection(id: mount.id)
        } catch {
            return nil
        }
    }

    /// Status says whether the saved connection is already starting,
    /// running, or mounted. If so the task observes it and reports ready
    /// or pending, leaving the Agent's transition alone; nil lets the
    /// caller start the connection itself.
    private func waitForActiveConnection(id: UUID) async throws -> ConnectionObservation? {
        let reply: RotorFSServiceReply
        do {
            let status = connectionStatusCall
            reply = try await Task.detached(priority: .userInitiated) {
                try status()
            }.value
        } catch {
            return nil
        }
        guard reply.success, reply.status.inventoryError == nil else {
            return nil
        }
        apply(reply)
        guard let mount = snapshot.mounts.first(where: { $0.id == id }),
              mount.state == .starting || mount.state == .running ||
                mount.mounted else { return nil }
        return try await waitForConnection(id: id)
    }

    private enum ConnectionObservation { case ready, pending }

    /// Keeps a connect press's turn while a folder is still `starting`
    /// after the press's own observation ended: its links may still be
    /// setting up, and the next press would set up its own beside them.
    /// The regular status refresh keeps the snapshot current; this only
    /// looks again at the observation's pace, for at most ninety more
    /// pauses, and gives the turn up on cancellation.
    private func holdTurnWhileStarting() async {
        for _ in 0..<90 {
            guard snapshot.mounts.contains(where: { $0.state == .starting }),
                  (try? await connectionObservationPause()) != nil else { return }
        }
    }

    /// Observes the Agent for thirty polls, then leaves a still-starting
    /// connection to the normal status refresh. Observation ending is not a
    /// failed attempt or a ready folder: only the Agent can report either.
    private func waitForConnection(
        id: UUID, resuming: Bool = false, revealing: Bool = true
    ) async throws -> ConnectionObservation {
        for observation in 0...30 {
            try Task.checkCancellation()
            if let mount = snapshot.mounts.first(where: { $0.id == id }) {
                // A current trust inventory is authoritative even when the
                // interrupted volume remains mounted during a reconnect.
                if snapshot.trustInventoryState.hasCurrentTruth,
                   !mount.trust.isTrusted {
                    throw RotorFSCommandError(
                        code: "trust_inactive",
                        step: resuming ? "connection_reconnect" : "connection",
                        message: RotorFSReportCode.rfs402.message,
                        recovery: "Open the details for that Mac from its card to review the pairing before reconnecting.")
                }
                // A mounted volume alone does not prove its session is ready.
                if mount.canReveal, mount.state == .running {
                    if revealing { reveal(mount) }
                    return .ready
                }
                if mount.state == .failed {
                    throw connectionFailure(for: mount, resuming: resuming)
                }
                if mount.state == .stopped {
                    throw RotorFSCommandError(
                        code: "connection_stopped",
                        step: resuming ? "connection_reconnect" : "connection",
                        message: mount.detail ?? RotorFSReportCode.rfs118.message,
                        recovery: "Review the folder's status before connecting again.")
                }
                if observation == 30, mount.state == .starting {
                    pendingConnectionObservations[id] = PendingConnectionObservation(
                        rowID: Self.rowID(of: mount), resuming: resuming,
                        interruptionID: mount.interruption?.eventID,
                        agentPID: snapshot.agentProcessIdentifier)
                    return .pending
                }
            }
            guard observation < 30 else { break }
            try await connectionObservationPause()
            let status = connectionStatusCall
            let reply = try await Task.detached(priority: .userInitiated) {
                try status()
            }.value
            // A service action may have started after this status read;
            // the next observation will read its result instead.
            guard !isPerformingServiceAction else { continue }
            apply(reply)
        }
        throw RotorFSCommandError(
            code: "connection_timeout",
            step: resuming ? "connection_reconnect" : "connection",
            message: resuming
                ? RotorFSReportCode.rfs116.message
                : RotorFSReportCode.rfs117.message,
            recovery: resuming
                ? "Review the folder's status before reconnecting. The volume stays in Finder."
                : "Review the folder's status before connecting again.")
    }

    private func connectionFailure(
        for mount: RotorFSMountPresentation, resuming: Bool
    ) -> RotorFSCommandError {
        if let multiLink = RotorFSMultiLinkConnectionFailure.matching(mount.detail) {
            return multiLink.commandError(
                step: resuming ? "connection_reconnect" : "connection")
        }
        return RotorFSCommandError(
            code: "connection_failed",
            step: resuming ? "connection_reconnect" : "connection",
            message: mount.detail ?? (resuming
                ? "The connection could not be resumed."
                : "The saved connection could not mount."),
            recovery: resuming
                ? "Review the folder's status, then reconnect."
                : "Confirm Finder integration, then connect again.")
    }

    /// Current status can finish a pending observation, but cannot turn it
    /// into a new attempt. Eject, Forget, replacement Agent/interruption, and
    /// successful readiness discard the context without a reveal or success.
    private func settlePendingConnectionObservations() {
        guard snapshot.mountInventoryState.hasCurrentTruth else { return }
        for (id, context) in pendingConnectionObservations {
            guard let mount = snapshot.mounts.first(where: { $0.id == id }),
                  Self.rowID(of: mount) == context.rowID,
                  snapshot.agentProcessIdentifier == context.agentPID,
                  mount.interruption?.eventID == context.interruptionID,
                  !context.resuming || mount.mounted,
                  mount.state == .starting || mount.state == .failed else {
                pendingConnectionObservations[id] = nil
                continue
            }
            guard mount.state == .failed else { continue }
            pendingConnectionObservations[id] = nil
            folderErrors[context.rowID] = actionError(
                connectionFailure(for: mount, resuming: context.resuming),
                step: context.resuming ? "connection_reconnect" : "connection",
                recovery: "Review the folder's status, then connect again.")
        }
    }

    /// Runs one service call off the main actor with a handle this task's
    /// cancellation reaches: the body registers its client on the handle,
    /// cancelling invalidates that client's connection, and the failure
    /// the request then reports reads as the cancellation.
    private func cancellableClientCall<Value: Sendable>(
        _ body: @escaping @Sendable (RotorFSCancellableClientCall) throws
            -> Value
    ) async throws -> Value {
        let call = RotorFSCancellableClientCall()
        let task = Task.detached(priority: .userInitiated) {
            // Cancelled before it started: no connection is worth opening.
            guard !call.isCancelled else { throw CancellationError() }
            do {
                return try body(call)
            } catch {
                if call.isCancelled { throw CancellationError() }
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            call.cancel()
        }
    }

    /// Runs one verb that reaches the Agent's serial trust-verb queue —
    /// a catalog-only folder's Connect, the Trust sheet's transaction,
    /// Remove Trust — once every such verb pressed before it has come
    /// back.
    ///
    /// That queue's deadline starts when a request is enqueued rather
    /// than when it reaches the head, so two verbs sent together do not
    /// each get their own budget: a first Mac that never answers spends
    /// the second verb's deadline as well as its own, and the second row
    /// fails with a timeout without a network attempt of its own.
    /// Admitted one at a time, each verb has the whole deadline for its
    /// own attempt. Nothing else waits on this turn: the rows keep their
    /// buttons, every other verb reaches the Agent's other queues as
    /// before, and `refresh()` keeps running. (A folder's Connect also
    /// waits for the connect turn, around this one; see `connect(_:of:)`.)
    ///
    /// A caller cancelled while it waits leaves at once and never enters
    /// XPC, which is what Cancel in the Trust sheet and terminating the
    /// app need; a caller admitted in the same turn gives its place up
    /// when its request returns, not when the row it came from settles.
    private func admittingTrustVerb<Value>(
        _ verb: () async throws -> Value
    ) async throws -> Value {
        try await trustVerbTurn.take()
        defer { trustVerbTurn.handOn() }
        return try await verb()
    }

    /// The row verbs below report a refusal on the row they came from, in
    /// `folderErrors`, since no other surface shows one; a lost Agent goes
    /// to the service notice instead.
    func showInFinder(_ row: RotorFSMacFolderRow) {
        guard let mount = row.mount, row.canReveal else { return }
        reveal(mount)
    }

    func dismissFolderError(_ row: RotorFSMacFolderRow) {
        folderErrors[row.id] = nil
    }

    /// The row a button captured may predate the status that withdrew the
    /// verb — the service went away, the connection inventory went stale,
    /// a Connect started on the row — so every row verb re-derives the
    /// current row from `macCards` and acts only if that row still offers
    /// it, exactly as Connect does. Only the row's identity is carried
    /// forward; the mount comes from the projection as it is now.
    private func currentRow(
        _ row: RotorFSMacFolderRow
    ) -> RotorFSMacFolderRow? {
        macCards.first { $0.id == row.macID }?
            .folders.first { $0.id == row.id }
    }

    func dismissInterruption(_ row: RotorFSMacFolderRow) async {
        guard let current = currentRow(row), let mount = current.mount,
              current.canDismissInterruption else { return }
        await dismissConnectionInterruption(mount)
    }

    func clearFailure(_ row: RotorFSMacFolderRow) async {
        guard let current = currentRow(row), let mount = current.mount,
              current.canClearFailure else { return }
        await clearConnectionFailure(mount)
    }

    // MARK: - The Connections view: background catalogs

    /// Browses the shared folders of every trusted Mac that is active and
    /// online (on the cable, or with a folder in Finder over a live route)
    /// and whose persisted catalog is older than `catalogRefreshInterval`
    /// or missing: at most one attempt per interval per Mac even when the
    /// browse fails, never while a service action or a user's own peer
    /// verb is in flight. An interrupted mounted volume also keeps browsing
    /// while its peer is offline, so its availability can recover. The Agent
    /// persists what it fetched and status carries it from then on; the
    /// row is updated here too so the folders appear before the next poll.
    ///
    /// An active Mac that is not online is browsed as well, once every
    /// `presenceProbeInterval` and after the Macs that are online. Before
    /// each such look, every Mac that is online by a network answer alone
    /// is browsed, due or not, so the look cannot outlast its answer. The
    /// browse that reaches it writes a route hint, and a recent hint for a
    /// network link is what puts a Mac on Ethernet or Wi-Fi online with
    /// no folder open (`RotorFSUISnapshot.networkProof(_:)`). One that
    /// finds no Mac is not a failure and is not recorded.
    ///
    /// Online is `RotorFSUISnapshot.isOnline(_ mac:)`, which has four
    /// arms: the Mac is on the cable by a current scan, this Mac has a
    /// folder of its mounted over a live route, the Mac holds a live
    /// session on a folder this Mac shares, or a route to it over the
    /// network answered a moment ago. The third arm is deliberate
    /// and is kept: a peer reading here has proved its identity over a
    /// live authenticated route, which is the same route the browse asks
    /// on, and it is the only evidence there is while the scan is stale.
    /// It is also the weakest — the browse is outbound and that session is
    /// inbound — so an unreachable peer is bounded by the same throttle as
    /// any other failure: one attempt per interval, a warning, nothing
    /// else.
    /// The rows are not gated on any of this: `allowsFolderActions` no
    /// longer reads the Mac's presence, because the Agent's own route
    /// walk answers that question properly a moment after the press, and
    /// a Connect it cannot serve fails on the row that asked for it. The
    /// background browse is the one that waits for evidence, since
    /// nobody asked for it.
    ///
    /// One coordinator task walks a bounded batch of the due Macs in turn.
    /// The Agent runs `browsePeer` on a single serial peer-verb queue whose
    /// deadline starts when the request is enqueued, so browses started
    /// together do not each get their own budget: a slow first Mac spends
    /// the deadlines of the healthy Macs queued behind it, and they expire
    /// before their own network attempt while each failure counts against
    /// their interval. Started one at a time, every Mac gets the whole
    /// deadline for its own attempt.
    ///
    /// There is one coordinator at a time and the handle proves it: a
    /// coordinator that was cancelled but is still awaiting its request
    /// holds the handle until it has unwound, and this refuses to start
    /// another until then.
    func refreshCatalogsIfNeeded() {
        guard catalogRefreshTask == nil, allowsBackgroundCatalogRefresh
        else { return }
        let batch = dueCatalogRefreshTrustIDs(now: catalogClock())
        guard !batch.isEmpty else { return }
        catalogRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The slot is the coordinator's for as long as it runs, and it
            // is the coordinator itself that gives it up: a cancelled batch
            // still holds it while it unwinds its request, so no second
            // coordinator can start a browse beside the one the Agent's
            // serial peer-verb queue is still carrying.
            defer { self.catalogRefreshTask = nil }
            var browsed: Set<UUID> = []
            for trustID in batch {
                if Task.isCancelled { return }
                // The batch was chosen before the first request; by this
                // Mac's turn the user may have started a verb, the Mac may
                // have left the cable, or a status reply may have brought
                // its catalog. Only what is still true is browsed.
                guard self.allowsBackgroundCatalogRefresh,
                      let mac = self.snapshot.trustedMacs.first(where: {
                          $0.id == trustID
                      }),
                      self.isDueForCatalogRefresh(
                        mac, now: self.catalogClock()) else { continue }
                let isProbe = self.isPresenceProbe(mac)
                if isProbe {
                    // A look for a Mac that is away can hold the Agent's
                    // peer queue for a whole failed walk, which is most of
                    // the life of a network answer. Each Mac that is online
                    // by that answer alone is browsed first, due or not, so
                    // its answer is new when the look starts and outlives
                    // it.
                    for held in self.snapshot.trustedMacs
                    where !browsed.contains(held.id) &&
                        self.isOnlineByNetworkAlone(held) {
                        guard self.allowsBackgroundCatalogRefresh else { return }
                        guard await self.browseInBackground(
                            held, isProbe: false) else { return }
                        browsed.insert(held.id)
                    }
                    // Those browses took time, in which the switch for
                    // the look may have been turned off or the Mac may
                    // have come online: the look starts only if it is
                    // still one that is due.
                    guard self.allowsBackgroundCatalogRefresh,
                          let now = self.snapshot.trustedMacs.first(where: {
                              $0.id == trustID
                          }),
                          self.isPresenceProbe(now),
                          self.isDueForCatalogRefresh(
                            now, now: self.catalogClock()) else { continue }
                }
                guard await self.browseInBackground(mac, isProbe: isProbe)
                else { return }
                browsed.insert(trustID)
                // The look may have taken that long: before the next one
                // those Macs are browsed again.
                if isProbe { browsed.removeAll() }
            }
        }
    }

    /// One background browse of `mac`, a step of the coordinator's batch.
    /// False when the browse was cancelled, which ends the batch.
    private func browseInBackground(
        _ mac: RotorFSTrustedMacPresentation, isProbe: Bool
    ) async -> Bool {
        let trustID = mac.id
        let started = catalogClock()
        // The interval is measured from the request that actually starts,
        // not from when the batch was scheduled, and so is this Mac's place
        // in the next batch's order.
        catalogRefreshAttempts[trustID] = started
        catalogRefreshStarts[trustID] = started
        let browse = browseCatalog
        do {
            let shares = try await cancellableClientCall {
                try browse(trustID, $0)
            }
            try Task.checkCancellation()
            applyCatalog(shares, trustID: trustID, observedAt: catalogClock())
        } catch is CancellationError {
            // A user verb cancelled this browse and owns the link; nothing
            // was learned, so the attempt does not count against the
            // interval, and the rest of the batch is not started behind the
            // verb.
            if catalogRefreshAttempts[trustID] == started {
                catalogRefreshAttempts[trustID] = nil
            }
            return false
        } catch {
            // An ordinary failure is this Mac's alone; the batch goes on to
            // the next one. A Mac that was only being looked for and is not
            // there is no failure at all.
            if !isProbe {
                record(
                    .warning,
                    "Could not read the shared folders of \(mac.displayName): \(error.localizedDescription)")
            }
        }
        return true
    }

    /// Whether `mac` is online only because a route to it over the network
    /// answered a moment ago: no cable, no folder open either way.
    private func isOnlineByNetworkAlone(
        _ mac: RotorFSTrustedMacPresentation
    ) -> Bool {
        mac.state == .active && snapshot.isOnline(mac) &&
            !snapshot.isOnline(mac, countingNetworkProof: false)
    }

    /// Background browsing at all: the service is there, this Mac's trust
    /// records are current, and no user verb is in flight to compete for
    /// the Agent's peer-verb queue.
    private var allowsBackgroundCatalogRefresh: Bool {
        !isPerformingServiceAction && snapshot.serviceAvailable &&
            !snapshot.trustInventoryStale && pairingTask == nil &&
            folderTasks.isEmpty
    }

    private func isDueForCatalogRefresh(
        _ mac: RotorFSTrustedMacPresentation, now: Date
    ) -> Bool {
        guard mac.state == .active else { return false }
        guard !isPresenceProbe(mac) else {
            // A Mac that is not online is asked all the same, but seldom:
            // nothing else can find it on Ethernet or Wi-Fi while no
            // folder is open. A Mac never asked is asked now. With the
            // switch off it is not asked at all.
            guard looksForNetworkMacs else { return false }
            guard let attempted = catalogRefreshAttempts[mac.id] else { return true }
            let elapsed = now.timeIntervalSince(attempted)
            return !(elapsed >= 0 &&
                elapsed < RotorFSUISnapshot.presenceProbeInterval)
        }
        // A clock correction can put either stamp in the future. A negative
        // age is not freshness, it is an unusable measurement, so it reads
        // as due rather than suppressing every browse for the length of the
        // jump.
        if let catalog = mac.catalog,
           Self.isWithinRefreshInterval(
            since: catalog.observedAt, now: now) { return false }
        if let attempted = catalogRefreshAttempts[mac.id],
           Self.isWithinRefreshInterval(
            since: attempted, now: now) { return false }
        return true
    }

    /// Whether a browse of `mac` would only learn whether the Mac is
    /// there: it is not online, and no interrupted volume is waiting for
    /// it. An interrupted mounted volume still needs availability updates
    /// even when its lost session was the only evidence that the Mac was
    /// online, so its Mac is browsed as an online Mac is.
    ///
    /// With **Look for paired computers on the network** off, a Mac that is
    /// online only because a route to it answered a moment ago is one of
    /// these too: a browse of it would renew that answer, and the Mac
    /// would be browsed every 15 seconds for as long as it was there,
    /// which is the look the switch turns off. Its answer ages instead.
    private func isPresenceProbe(_ mac: RotorFSTrustedMacPresentation) -> Bool {
        let awaitingReconnect = snapshot.mountInventoryState.hasCurrentTruth &&
            snapshot.mounts.contains {
                $0.peerTrustID == mac.id && $0.state == .failed &&
                    $0.isMounted && $0.interruptionIsResumable
            }
        return !(snapshot.isOnline(
            mac, countingNetworkProof: looksForNetworkMacs) || awaitingReconnect)
    }

    /// **Look for paired computers on the network**, read at each look.
    private var looksForNetworkMacs: Bool {
        RotorFSNetworkPresencePreference.isEnabled(in: appGroupDefaults)
    }

    /// The due Macs a batch will walk, longest since its last started
    /// browse first and a Mac never attempted before any that has been, so
    /// the Mac that happens to sit first in the trust records cannot take
    /// every batch. Ties keep the trust records' own order.
    ///
    /// The order is read from the started stamps, never from the throttle
    /// ones: a cancelled browse gives its throttle stamp back, and ranking
    /// on that would put the cancelled Mac at the head of the next batch
    /// too, so under a run of user verbs the Mac that leads would keep the
    /// lead and the Macs behind it would never be browsed at all.
    private func dueCatalogRefreshTrustIDs(now: Date) -> [UUID] {
        let due = snapshot.trustedMacs.enumerated().filter {
            isDueForCatalogRefresh($0.element, now: now)
        }
        let ordered = due.sorted { left, right in
            // The Macs that are online come first: a Mac that is away can
            // hold the Agent's peer queue for a whole failed walk, and the
            // folders of a Mac that is there must not wait behind it.
            let leftProbe = isPresenceProbe(left.element)
            let rightProbe = isPresenceProbe(right.element)
            if leftProbe != rightProbe { return rightProbe }
            let leftStart = catalogRefreshStarts[left.element.id]
            let rightStart = catalogRefreshStarts[right.element.id]
            switch (leftStart, rightStart) {
            case (nil, nil): return left.offset < right.offset
            case (nil, .some): return true
            case (.some, nil): return false
            case (.some(let leftDate), .some(let rightDate)):
                if leftDate != rightDate { return leftDate < rightDate }
                return left.offset < right.offset
            }
        }
        return Array(
            ordered.prefix(Self.catalogRefreshBatchLimit).map(\.element.id))
    }

    private static func isWithinRefreshInterval(
        since stamp: Date, now: Date
    ) -> Bool {
        let elapsed = now.timeIntervalSince(stamp)
        return elapsed >= 0 && elapsed < catalogRefreshInterval
    }

    /// A background browse is a slow — or doomed — round trip to the other
    /// Mac, held open for the Agent's peer-verb deadline. A user's own verb
    /// to a peer ends the batch first so it does not compete for the link,
    /// and so the Agent's peer-verb queue, which every peer verb shares, is
    /// free for the verb the user asked for. The browse in flight is
    /// cancelled through its `RotorFSCancellableClientCall`
    /// and the Macs the batch had not reached yet are simply not started;
    /// they keep their unstamped attempt for the next batch. The verbs that
    /// reach no peer at all do not need to.
    ///
    /// Cancelling only cancels. The coordinator keeps its slot until its
    /// request has actually come back, because a cancelled browse is still
    /// on the Agent's serial peer-verb queue while it unwinds: giving the
    /// slot up here would let the next `refreshCatalogsIfNeeded()` open a
    /// second coordinator beside it, which is the very thing one
    /// coordinator exists to prevent.
    func cancelBackgroundCatalogRefreshes() {
        catalogRefreshTask?.cancel()
    }

    private func applyCatalog(
        _ shares: [RotorFSRemoteShare], trustID: UUID, observedAt: Date
    ) {
        guard let index = snapshot.trustedMacs.firstIndex(where: {
            $0.id == trustID
        }) else { return }
        let mac = snapshot.trustedMacs[index]
        snapshot.trustedMacs[index] = RotorFSTrustedMacPresentation(
            id: mac.id, displayName: mac.displayName,
            fingerprint: mac.fingerprint, state: mac.state,
            createdAt: mac.createdAt, activatedAt: mac.activatedAt,
            revokedAt: mac.revokedAt,
            remoteRevocationAcknowledgedAt: mac.remoteRevocationAcknowledgedAt,
            activeSessionCount: mac.activeSessionCount,
            sessionTransports: mac.sessionTransports,
            sessionInventoryStale: mac.sessionInventoryStale,
            hardwareModel: mac.hardwareModel,
            catalog: RotorFSCatalogPresentation(
                observedAt: observedAt,
                shares: shares.map(RotorFSRemoteSharePresentation.init)),
            // The route evidence stays: a browse changes the catalog, and
            // the status poll behind it is what carries the route hint the
            // browse just refreshed.
            lastAuthenticatedAt: mac.lastAuthenticatedAt,
            lastAuthenticatedLinkClass: mac.lastAuthenticatedLinkClass,
            pendingApproval: mac.pendingApproval)
    }

    // MARK: - The Connections view: Trust sheet

    /// The Trust sheet for a Mac on the link that no finished trust record
    /// claims. Both Macs know both fingerprints already, so the code is on
    /// the card before anyone presses Trust. Opened before this Mac's
    /// identity is configured the sheet waits for the code, which
    /// `followIdentityOnPairingSheet()` supplies once the Agent reports
    /// it, and says why there is none meanwhile.
    ///
    /// Refused while the window already presents a sheet or an alert:
    /// Connect… is reachable from the menu bar with the window modal, and
    /// a second sheet on one window presents nothing at all.
    func beginPairing(with peer: RotorFSPhysicalPeerPresentation) {
        guard !windowIsModal, pairingTask == nil,
              peer.isSelectable, peer.trustedPeerID == nil,
              // A `.prepared` epoch nobody is waiting on is the durable
              // first step of a transaction the Agent resumes, and its
              // card offers Trust for exactly that, so the sheet opens
              // over it. A prepared epoch with a confirmation waiting on
              // it is not that: one Mac owes an answer and the other is
              // waiting for it, and neither is a transaction to start
              // again. Every other non-revoked record means the Mac
              // already has a trust this sheet has nothing to add to.
              snapshot.trustedMacs.allSatisfy({
                  $0.fingerprint != peer.fingerprint ||
                      $0.state == .revoked ||
                      ($0.state == .prepared && $0.pendingApproval == nil)
              }) else { return }
        pairing = RotorFSPairingSheetState(
            peer: peer, localFingerprint: snapshot.identity?.fingerprint,
            identityNotice: snapshot.pairingIdentityNotice(
                identityError: identityError))
        // The card's Trust and the sheet's Trust share one rule, so a
        // sheet opened from a button a status or scan has since withdrawn
        // opens carrying the card's own reason instead of a Trust that
        // would be refused on the press.
        invalidateIneligiblePairingPeer()
    }

    /// Cancel, and Escape, on the Trust sheet. While Trust is running —
    /// pressed, or waiting on the person at the other Mac, which is one
    /// call either way — the sheet does not simply close: the Agent's call
    /// is cancelled instead,
    /// which invalidates its connection once the client has registered on
    /// the handle, so a peer that stopped answering after Trust was pressed
    /// ends the request in flight rather than holding the sheet for the
    /// long request timeout (an Agent that never answers the handshake
    /// still runs that shorter timeout out). The Agent sees the
    /// cancellation as its stop request and stops at its next checkpoint;
    /// a stop once the epoch is active leaves the trust active on both Macs
    /// and the next refresh shows the card; a stop while the other Mac's
    /// person is deciding leaves a prepared transaction nobody commits,
    /// which the responder withdraws and the expiry sweeps. The task's
    /// cancellation arm then closes the sheet.
    func cancelPairing() {
        if pairing?.isTrusting == true {
            pairingTask?.cancel()
            return
        }
        pairing = nil
        presentDeferredTrustRequest()
    }

    /// Retry after a failed Trust: back to ready, the code still shown,
    /// unless the Mac still cannot be trusted from here, in which case the
    /// sheet fails again with the current reason rather than offering a
    /// Trust the card would refuse.
    func retryPairing() {
        // The Mac at the sheet's connection now has another identity, so
        // the code the reader compared describes a Mac that is no longer
        // there. Try Again shows the code for the one that is — the code a
        // Cancel and a fresh Connect… would show — and the reader compares
        // that one on both Macs before Trust. Nothing is trusted here: the
        // sheet only takes the card the current scan draws for its ID.
        if let state = pairing, state.error?.code == "peer_identity_changed",
           let current = snapshot.physicalPeers.first(where: {
               $0.id == state.peer.id && $0.isPresent
           }) {
            pairing = RotorFSPairingSheetState(
                peer: current,
                localFingerprint: snapshot.identity?.fingerprint,
                identityNotice: snapshot.pairingIdentityNotice(
                    identityError: identityError))
        } else {
            pairing?.retry()
        }
        invalidateIneligiblePairingPeer()
    }

    /// Status lists an active trust for the Mac: the authority on whether
    /// a pairing sheet still has anything to verify. Only `.active` counts.
    /// A `.prepared` epoch is the durable first step of a transaction that
    /// may still fail, and a trust awaiting the other Mac's confirmation
    /// is not yet authorization either; both leave the sheet open so Try
    /// Again can finish the work, since a pending card offers no verb.
    private func hasRecordedTrust(
        for peer: RotorFSPhysicalPeerPresentation
    ) -> Bool {
        snapshot.trustedMacs.contains {
            $0.state == .active && $0.fingerprint == peer.fingerprint
        }
    }

    /// A trust epoch this sheet can neither finish nor add to has claimed
    /// the Mac: the Agent is confirming an activation it already committed
    /// durably, or a revocation is running. Both resolve without the user,
    /// the Mac's card already carries the progress, and the Agent refuses
    /// to prepare a second epoch over an unfinished one — so a Trust from
    /// here is a verb that cannot succeed. `.prepared` is not one of these:
    /// its card offers Trust, and the Agent resumes the saved transaction.
    private func hasUnfinishedTrustEpoch(
        for peer: RotorFSPhysicalPeerPresentation
    ) -> Bool {
        snapshot.trustedMacs.contains {
            $0.fingerprint == peer.fingerprint &&
                ($0.state == .activePendingConfirmation ||
                    $0.state == .revoking)
        }
    }

    /// Trust: the Agent's mutual-trust verb for the sheet's Mac. It is the
    /// press that asks rather than the one that settles it: the person at
    /// the other Mac answers the same code before either epoch commits,
    /// and the sheet waits on that answer. The catalog the Agent fetched
    /// with the trust lists the Mac's folders.
    /// The sheet's Mac is checked against the discovered card's rule first:
    /// a scan gone stale or a service gone away since the sheet opened
    /// turns the sheet into its failure, or its disappeared notice, and the
    /// Agent is not called with a discovery ID that may no longer hold.
    /// Success closes the sheet. A failure asks status first: the Agent
    /// may have committed the trust before the call failed (the catalog
    /// fetch, or the reply itself), and status is the authority on trust,
    /// so a trust that status already lists closes the sheet as a success
    /// rather than showing a failure over a trusted Mac. A Don't Trust at
    /// the other Mac and a request nobody answered in time arrive as
    /// failures too, each carrying its own sentence and the same Retry.
    /// `apply(_:)` leaves a sheet with the verb in flight to this task;
    /// the sheet's own dismissal is the one other way it can be gone by
    /// the time a failure is reported.
    func trust() {
        invalidateIneligiblePairingPeer()
        guard let state = pairing, state.canTrust, pairingTask == nil else {
            return
        }
        cancelBackgroundCatalogRefreshes()
        pairing?.phase = .trusting
        let discoveryID = state.peer.id
        // The request carries exactly what the sheet says: the port its
        // line names, so the Agent pairs over that cable or refuses and
        // what the two people read here is the cable the proof runs on;
        // or the one link a sheet with no line was opened over, so a
        // second cable plugged in since is refused rather than pairing
        // over a cable that was never on the sheet.
        let expectation = state.linkExpectation
        let trustPeer = trustPeerCall
        pairingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pairingTask = nil
                // Every arm that closes the sheet passes here — trusted,
                // cancelled, or trusted already by the time the call
                // failed — so a request deferred under this sheet is asked
                // again the moment the window is free.
                self.presentDeferredTrustRequest()
            }
            do {
                // The trust transaction shares that queue with the
                // catalog-only Connects, and the sheet can be opened over
                // a row whose own Connect is still running.
                let result = try await self.admittingTrustVerb {
                    try await self.cancellableClientCall {
                        try trustPeer(discoveryID, expectation, $0)
                    }
                }
                try Task.checkCancellation()
                self.record(.success, "Paired with \(result.peer.displayName).")
                await self.refreshAfterMutation()
                // Status carries the catalog the Agent persisted with the
                // trust; the served copy fills in if the refresh did not.
                if let index = self.snapshot.trustedMacs.firstIndex(where: {
                    $0.id == result.peer.id
                }), self.snapshot.trustedMacs[index].catalog == nil {
                    self.applyCatalog(
                        result.catalog.shares, trustID: result.peer.id,
                        observedAt: result.catalog.observedAt)
                }
                self.pairing = nil
            } catch is CancellationError {
                self.pairing = nil
            } catch {
                // The trust may have committed before the call failed:
                // status already carried it while the sheet was mid-Trust,
                // or a fresh status shows it now. Either way the Mac is
                // trusted and the sheet has nothing left to verify.
                if !self.hasRecordedTrust(for: state.peer) {
                    await self.refreshAfterMutation()
                    // Cancel during that refresh still means Cancel: the
                    // refresh does not propagate it, so it is asked here.
                    if Task.isCancelled {
                        self.pairing = nil
                        return
                    }
                }
                if self.hasRecordedTrust(for: state.peer) {
                    // The record is the authority on the trust, so it
                    // names the Mac: the discovery advertisement and the
                    // recorded trust can carry different display names,
                    // and one event must not be logged under both.
                    let name = self.snapshot.trustedMacs.first {
                        $0.state == .active &&
                            $0.fingerprint == state.peer.fingerprint
                    }?.displayName ?? state.peer.displayName
                    self.record(.success, "Paired with \(name).")
                    self.pairing = nil
                    return
                }
                // The Trust failed for good — the Agent threw, or refused,
                // which arrives here as the same error. The two answers
                // that are not this Mac's failure carry their own sentence
                // and reach the sheet through it: a Don't Trust at the
                // other Mac, and a request nobody answered in time.
                // Only a sheet still open takes the failure; one the user
                // dismissed meanwhile is not put back.
                if var current = self.pairing {
                    current.phase = .failed(self.actionError(
                        error, step: "peer_trust",
                        recovery: "Confirm the Thunderbolt cable and the code on the other Mac, then try again."))
                    self.pairing = current
                }
                self.record(
                    .failure, "Pairing failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Trust requests waiting for an answer here

    /// The trust requests the other Mac started and nobody here has
    /// answered, in the order status lists them. Each is the decision
    /// sheet's own state, so the menu bar's request line, its Trust… and
    /// the sheet itself all name one thing. A trust inventory the last
    /// status could not vouch for says nothing about now, and a pair that
    /// derives no code has nothing to compare, which is the whole of what
    /// the sheet asks. Each carries the folder this Mac still holds from
    /// that Mac's revoked epoch, where there is one: the Agent refuses the
    /// answer until it is ejected, and the sheet reads that off the same
    /// status rather than offering a press that cannot succeed.
    var pendingTrustRequests: [RotorFSTrustRequestState] {
        guard snapshot.trustInventoryState.hasCurrentTruth,
              let localFingerprint = snapshot.identity?.fingerprint else {
            return []
        }
        return snapshot.trustedMacs.compactMap { mac in
            guard mac.awaitsLocalApproval,
                  let code = snapshot.pairingCode(
                      peerFingerprint: mac.fingerprint) else { return nil }
            return RotorFSTrustRequestState(
                trustID: mac.id, displayName: mac.displayName,
                peerFingerprint: mac.fingerprint,
                localFingerprint: localFingerprint, code: code,
                hardwareModel: mac.hardwareModel,
                previousVolumeName: snapshot.previousEpochVolume(
                    peerFingerprint: mac.fingerprint))
        }
    }

    /// The shield the menu bar glyph wears while a trust request waits for
    /// an answer. The half-filled one, which is this app's own mark for a
    /// prepared epoch: nothing is trusted yet, and a checkmark would say
    /// it was. It stays legible where the exclamation and the cross are
    /// read at the same 7 pt.
    static let pendingTrustRequestBadgeSystemImage = "shield.lefthalf.filled"

    /// The badge on the menu bar glyph, or nil for none. The service comes
    /// first: a Mac whose RotorFS needs attention cannot act on a trust
    /// either, and the 18 pt canvas holds one badge.
    var menuBarBadgeSystemImage: String? {
        switch snapshot.serviceHealth {
        case .actionRequired: return "exclamationmark.circle.fill"
        case .unavailable: return "xmark.circle.fill"
        case .checking, .ready, .updating:
            return pendingTrustRequests.isEmpty
                ? nil : Self.pendingTrustRequestBadgeSystemImage
        }
    }

    /// What the menu bar item reads as: the service's own health, and the
    /// count of Macs asking to trust this one, which is all the badge says
    /// silently.
    var menuBarAccessibilityLabel: String {
        let waiting = pendingTrustRequests.count
        guard waiting > 0 else {
            return "RotorFS, \(snapshot.serviceHealth.title)"
        }
        return waiting == 1
            ? "RotorFS, \(snapshot.serviceHealth.title), 1 Mac wants to pair with this Mac"
            : "RotorFS, \(snapshot.serviceHealth.title), \(waiting) computers want to pair with this Mac"
    }

    /// Why Trust… in the menu bar is disabled: the window is asking
    /// something else. A request whose own sheet is up is the exception —
    /// the press then only brings the window forward onto the question it
    /// is already asking, which is what a person who reached for the menu
    /// meant by it.
    func trustRequestActionReason(
        for request: RotorFSTrustRequestState
    ) -> String? {
        trustRequest?.trustID == request.trustID
            ? nil : windowModalActionReason
    }

    /// Trust… in the menu bar: the decision sheet for a request nobody has
    /// answered. The menu opens the window first, since the sheet is the
    /// window's, and the visibility signal arrives from the delegate a
    /// moment later — so this does not wait for it. A request whose sheet
    /// is already up takes that window and nothing more.
    func showTrustRequest(_ request: RotorFSTrustRequestState) {
        guard pendingTrustRequests.contains(where: { $0.id == request.id })
        else { return }
        guard trustRequest?.trustID != request.trustID, !windowIsModal
        else { return }
        postponedTrustIDs.remove(request.trustID)
        presentTrustRequestSheet(request)
    }

    /// Puts one question in front of the reader on the window's own sheet.
    /// Every path that raises the sheet passes here, because the window is
    /// asked for at most once per epoch and the sheet having been on
    /// screen is what spends that — whether the window was opened for the
    /// request, opened by hand, or already open. A window closed over the
    /// sheet without answering leaves the request to the badge and the
    /// menu bar's request line, which is where it waits.
    private func presentTrustRequestSheet(
        _ request: RotorFSTrustRequestState
    ) {
        trustRequest = request
        windowRequestedTrustIDs.insert(request.trustID)
    }

    /// The RotorFS window came on screen, or went off it: opened or closed,
    /// miniaturised or restored, hidden with the app or brought back. The
    /// host delegate is what knows — it already recomputes the activation
    /// policy on exactly those transitions, while a view's own `onAppear`
    /// and `onDisappear` hear a scene come and go and nothing else — so one
    /// setter takes all of it.
    ///
    /// A request that arrived while there was no window — the App closed,
    /// or launched at login with its window suppressed — gets its sheet
    /// here. A window that goes away takes the sheet with it and answers
    /// nothing, so the request is still pending for the next window; the
    /// badge and the menu bar's request line carry it in between.
    func windowVisibilityChanged(to isVisible: Bool) {
        guard isVisible != windowIsVisible else { return }
        windowIsVisible = isVisible
        if isVisible {
            presentTrustRequest()
        } else {
            trustRequest = nil
        }
    }

    /// The decision sheet taken down by something other than the reader —
    /// the window closing under it, which clears the sheet's binding.
    /// Nothing is answered: the request is a live question with its own
    /// expiry, so it stays pending, the badge goes on counting it, and the
    /// next window puts it back on screen. That is why this is one of the
    /// paths giving the window back that does not hand it to a deferred
    /// request — the request it would hand it to is this one.
    func dismissTrustRequest() {
        trustRequest = nil
    }

    /// Not Now on the decision sheet, and Escape. Nothing is answered and
    /// the request stays pending, as for a dismissal, but the window stops
    /// raising it on its own: the reader has seen the question and put it
    /// off, so the badge, the card's Trust… and the menu bar's request
    /// line carry it until they come back to it or it expires.
    ///
    /// Each of the sheet's three presses names the request it was drawn
    /// for, and lands only while that is still the request up: a status
    /// pass can retire one request and raise another under a sheet that is
    /// still animating away, and a press meant for the first must not
    /// answer, or put off, a second the reader never saw.
    func postponeTrustRequest(_ shown: RotorFSTrustRequestState) {
        guard let request = trustRequest,
              request.trustID == shown.trustID else { return }
        postponedTrustIDs.insert(request.trustID)
        trustRequest = nil
    }

    /// Trust on the decision sheet: the Agent clears the mark, which is
    /// what lets the other Mac's Trust verb commit the epoch on both Macs.
    func approveTrustRequest(_ shown: RotorFSTrustRequestState) async {
        guard let request = trustRequest,
              request.trustID == shown.trustID else { return }
        await answerTrustRequest(request, approve: true)
    }

    /// Don't Trust on the decision sheet. The sheet is the confirmation —
    /// it showed the code and said what a mismatch means — so no alert
    /// asks again, and the Agent aborts the prepared epoch on this Mac,
    /// which the other Mac reads as the refusal it is. Nothing was ever
    /// active, so there is no trust to revoke.
    func declineTrustRequest(_ shown: RotorFSTrustRequestState) async {
        guard let request = trustRequest,
              request.trustID == shown.trustID else { return }
        await answerTrustRequest(request, approve: false)
    }

    /// Either answer. The sheet closes on the press rather than on the
    /// reply: the question has been answered, a second press must not ask
    /// again, and a refusal belongs in the window's alert rather than back
    /// on a sheet the user has finished with. The window is held modal
    /// meanwhile, so no poll raises the next request over that alert. An
    /// answer the Agent could not carry out leaves the request pending and
    /// the badge counting, which is the honest report.
    ///
    /// The mirror is the exception, and takes no alert: it is answered
    /// under this Mac's own Trust sheet, and no alert appears over a
    /// sheet, so a refusal there would set an alert nobody can see and
    /// hold the window modal behind the sheet. It goes to the activity
    /// log, and the request itself stays pending for the person to answer
    /// once their own sheet is done.
    private func answerTrustRequest(
        _ request: RotorFSTrustRequestState, approve: Bool,
        mirrored: Bool = false
    ) async {
        guard answeringTrustIDs.insert(request.trustID).inserted else {
            return
        }
        if trustRequest?.trustID == request.trustID { trustRequest = nil }
        isPerformingWindowAlertAction = true
        defer {
            answeringTrustIDs.remove(request.trustID)
            isPerformingWindowAlertAction = false
            presentDeferredTrustRequest()
        }
        if !mirrored { sheetActionError = nil }
        cancelBackgroundCatalogRefreshes()
        let trustID = request.trustID
        let answer = approve
            ? approveTrustRequestCall : declineTrustRequestCall
        do {
            let reply = try await Task.detached(priority: .userInitiated) {
                try answer(trustID)
            }.value
            guard reply.success else {
                // A refusal that named what the reader must do keeps its
                // own recovery — the eject the volume fence asks for is
                // the whole of what answers that refusal — and only a
                // failure that named none is a service issue to wait out.
                throw RotorFSCommandError(
                    code: approve
                        ? "peer_trust_approve_rejected"
                        : "peer_trust_decline_rejected",
                    step: "peer_trust_request",
                    message: reply.message ??
                        "RotorFS couldn’t send your answer to the pairing request.",
                    recovery: reply.recovery ??
                        "Resolve the service issue, then answer the request again.")
            }
            // The reply carries the status the Agent read back after the
            // answer, so the request is already gone from it: nothing has
            // to be asked for a second time to retire the badge and the
            // menu bar's line.
            apply(reply)
            // The answer is what happened here: approving lets the other
            // Mac commit, and the epoch becomes active when it does, so
            // the line says the request was approved rather than claiming
            // a trust that is still a moment away.
            record(
                .success,
                approve
                    ? "Approved \(request.displayName)’s request."
                    : "Did not pair with \(request.displayName).")
        } catch {
            staleInventoriesAfterFailedAlertAction(error)
            if !mirrored {
                sheetActionError = actionError(
                    error, step: "peer_trust_request",
                    recovery: "Wait for RotorFS's background service, then answer the request again from the menu bar.")
                sheetActionError?.reportMac = request.displayName
                sheetActionError?.reportRoute = .thunderbolt
            }
            record(
                .failure,
                "Answering the pairing request failed: \(error.localizedDescription)")
        }
    }

    /// Keeps the decision sheet in step with status: retires one whose
    /// request has been answered or has expired, approves the mirror of a
    /// Trust pressed here, asks for a window where there is none, and
    /// raises the sheet on a window that is free.
    ///
    /// A pending request is a live question rather than news, so nothing
    /// here is bounded by age: the request exists until it is answered or
    /// its transaction expires, and the badge and the menu bar's request
    /// line carry it wherever the sheet cannot be shown.
    private func presentTrustRequest() {
        // A trust inventory the last status could not vouch for says
        // nothing about now: the request may have been answered or
        // withdrawn during the outage, so a stale inventory neither raises
        // the sheet nor keeps it.
        guard snapshot.trustInventoryState.hasCurrentTruth else {
            trustRequest = nil
            return
        }
        let requests = pendingTrustRequests
        // The request behind an open sheet was answered elsewhere,
        // withdrawn by the Mac that started it, or expired: the sheet goes
        // with it rather than holding the window over a question nobody is
        // asking any more. Cleared before the modal guard below, which the
        // sheet itself would otherwise fail.
        if let open = trustRequest,
           !requests.contains(where: { $0.trustID == open.trustID }) {
            trustRequest = nil
        }
        // Both people pressed Trust over the same code. The person here
        // has already answered this Mac's own question — that is what the
        // press was — so the mirror request is approved rather than put in
        // front of them a second time; two Macs each holding the other's
        // sheet behind their own would otherwise wait for each other until
        // both requests expired.
        mirroredTrustIDs.formIntersection(requests.map(\.trustID))
        if let pairing, pairing.isTrusting {
            for request in requests
            where request.peerFingerprint == pairing.peer.fingerprint {
                approveMirroredTrustRequest(request)
            }
        }
        // A window this launch has already asked for is not asked for
        // again: a window the user closed over the sheet must not be pulled
        // back up under them five seconds later. The window reports its
        // visibility a moment later and the arm below is what hands it the
        // request. Nothing is asked for while the window is already asking
        // something else: that window is not free to present the sheet, and
        // the next status finds the request again.
        windowRequestedTrustIDs.formIntersection(requests.map(\.trustID))
        postponedTrustIDs.formIntersection(requests.map(\.trustID))
        if !windowIsVisible, !windowIsModal {
            requestWindowForPendingTrustRequest(requests)
        }
        guard windowIsVisible, !windowIsModal else { return }
        guard let request = requests.first(where: {
            !answeringTrustIDs.contains($0.trustID) &&
                !postponedTrustIDs.contains($0.trustID)
        }) else { return }
        presentTrustRequestSheet(request)
    }

    /// The mirror of a Trust pressed here, answered without asking. It runs
    /// off the pass rather than in it: the answer refreshes and asks the
    /// pass again at its end, which re-entering from inside would not
    /// survive. That end is also why the press answers a request exactly
    /// once: a refusal leaves the request pending, and a second pass would
    /// otherwise send the same answer again for as long as the sheet
    /// stood.
    ///
    /// A request the Agent is bound to refuse is not answered at all, so
    /// the one answer is not spent on it: a volume from that Mac's revoked
    /// epoch is still mounted here, and the answer that settles the
    /// request is the one given on the status after the eject.
    private func approveMirroredTrustRequest(
        _ request: RotorFSTrustRequestState
    ) {
        guard request.canApprove,
              !answeringTrustIDs.contains(request.trustID),
              mirroredTrustIDs.insert(request.trustID).inserted else { return }
        mirroredTrustAnswers += 1
        Task { @MainActor [weak self] in
            await self?.answerTrustRequest(
                request, approve: true, mirrored: true)
        }
    }

    /// Asks for the window for the first pending request this launch has
    /// not already asked for one for. A request the window was closed on
    /// waits for the menu bar's Trust… or for the next window to open, and
    /// expires on its own if nobody comes back to it.
    ///
    /// `NSApp.activate()` at the far end of this request is cooperative:
    /// macOS may defer a background app's activation, so the window can
    /// come up behind whatever is in front. Nothing here waits on that
    /// outcome and nothing is spent by it — the badge and the request line
    /// stand until the question is answered either way.
    private func requestWindowForPendingTrustRequest(
        _ requests: [RotorFSTrustRequestState]
    ) {
        for request in requests {
            guard windowRequestedTrustIDs.insert(request.trustID).inserted else {
                continue
            }
            requestWindow()
            return
        }
    }

    /// The window has stopped asking, so a request that arrived while it
    /// was asking is asked again here rather than at the next status. The
    /// pass raises its sheet only on a window that is on screen and
    /// presenting nothing else, so a request that lands under the Trust
    /// sheet, the Share a Folder sheet, the Agent's folder dialog, one of
    /// the window's alerts, or a verb one of those alerts confirmed is
    /// deferred, and the sheet appears the moment the window is free.
    ///
    /// Every path that gives the window back ends here, and only those:
    /// the pass clears `trustRequest` on two of its own paths, so calling
    /// this from inside it — or from anything it calls — would re-enter
    /// it. A path that hands the window straight to another verb does not
    /// call it either: the sheet it would raise takes the window from a
    /// verb whose failure is reported in an alert, and no alert appears
    /// over a sheet. That verb's own end asks instead. The decision
    /// sheet's own Not Now and its dismissal are the exits that do not
    /// ask: the request just closed is the one this would raise, and any
    /// other waiting request is raised by the next status.
    private func presentDeferredTrustRequest() {
        presentTrustRequest()
    }

    // MARK: - The Connections view: Share a Folder sheet

    /// Share Folder… may begin: the Agent is reachable for its folder
    /// dialog and the share, this Mac has the identity a saved share is
    /// published under, and the window presents nothing modal — no sheet,
    /// no folder dialog of an earlier press, none of its alerts — and
    /// setup is not held up. While the checklist waits on an item, This
    /// Mac's card does not draw the shared folders, so a folder shared
    /// then would start sharing and appear nowhere in the window. The
    /// toolbar's button, the Cmd-N command, the menu bar's item, a folder
    /// dropped on the window and `beginShareFolder()` read this one
    /// predicate.
    var canBeginShareFolder: Bool {
        snapshot.serviceAvailable && hasShareFolderIdentity &&
            !windowIsModal && shareFolderSetupReason == nil
    }

    /// Why sharing a folder waits on setup: the sentence of the first
    /// item that holds the checklist up. Finder integration that is not
    /// allowed yet says the sentence Connect says for it. Nil while setup
    /// is finished or RotorFS is only checking.
    private var shareFolderSetupReason: String? {
        guard let item = setupChecklist.blockingItem else { return nil }
        if item.kind == .finderIntegration, let reason = finderIntegrationReason {
            return reason
        }
        // The item's detail also says what to click when macOS asks,
        // which is no reason for a button to be dimmed.
        if item.kind == .backgroundSharing,
           snapshot.awaitsLocalNetworkPermission {
            return RotorFSLocalNetworkPermission.pendingDiagnosis
        }
        return item.detail
    }

    /// Why Share Folder… is disabled while the service is there: the
    /// window is presenting something else, or this Mac's identity is
    /// still being created — or its creation failed and the checklist's
    /// Identity item offers Retry. The menu bar's Share Folder… is
    /// clickable while the window is modal and carries no other
    /// explanation, so it reads the modal sentence the way Connect… does;
    /// the toolbar's button is behind that modal but says the same thing.
    /// With the identity in place, an unfinished setup item is the
    /// reason, in that item's own sentence. Nil while the button is live,
    /// and nil while the service itself is away, which the checklist says
    /// on its own.
    var shareFolderDisabledReason: String? {
        guard snapshot.serviceAvailable else { return nil }
        if let reason = windowModalActionReason { return reason }
        guard hasShareFolderIdentity else {
            return RotorFSReportCode.rfs102.message
        }
        return shareFolderSetupReason
    }

    private var hasShareFolderIdentity: Bool {
        snapshot.identity?.state == .configured
    }

    /// Share a Folder: the sheet opens with the Agent's folder dialog in
    /// front of it. The Agent names the share after the folder.
    func beginShareFolder() {
        guard canBeginShareFolder else { return }
        shareFolderSheet = RotorFSShareFolderSheetState()
        launchShareFolderChoice(closesEmptySheet: true)
    }

    /// Finder has already chosen the folder. Reserve the existing sheet
    /// immediately, including on a cold launch whose first status has not
    /// arrived, and keep its selection alive until the Agent owns a grant.
    /// An accepted request owns and releases Finder's implicit URL access.
    /// Only Share commits the configuration; Cancel discards this request.
    ///
    /// Setup is checked once the status has arrived, not before: a cold
    /// launch from Finder's Services menu reserves the sheet before
    /// anything is known. A folder sent while a setup item holds the
    /// checklist up is refused on the sheet in that item's sentence.
    @discardableResult
    func beginShareFolder(from url: URL) -> Bool {
        guard !windowIsModal, selectedShareFolderTask == nil else {
            return false
        }
        let sheet = RotorFSShareFolderSheetState()
        shareFolderSheet = sheet
        selectedShareFolderID = sheet.id
        isPreparingSelectedShareFolder = true
        let observedAt = snapshot.lastUpdated
        let observedIdentity = snapshot.identity
        selectedShareFolderTask = Task { @MainActor [weak self] in
            defer {
                // Finder already began implicit access. This release is
                // separate from any extra explicit scope on the worker,
                // and also runs if cancellation precedes that worker.
                url.stopAccessingSecurityScopedResource()
                if let self, self.selectedShareFolderID == sheet.id {
                    self.selectedShareFolderTask = nil
                    self.selectedShareFolderID = nil
                    self.isPreparingSelectedShareFolder = false
                    self.presentDeferredTrustRequest()
                }
            }
            do {
                try Task.checkCancellation()
                let (status, folder) = try await Self.adoptSelectedShareFolderOnThread(url)
                guard let self, !Task.isCancelled,
                      self.shareFolderSheet?.id == sheet.id else { return }
                self.applySelectedShareFolderStatus(
                    status, observedAt: observedAt,
                    observedIdentity: observedIdentity)
                self.ensureIdentity()
                await self.identityTask?.value
                guard !Task.isCancelled,
                      self.shareFolderSheet?.id == sheet.id else { return }
                if let refusal = self.selectedShareFolderRefusal {
                    throw refusal
                }
                self.applyShareFolderChoice(folder, sheetID: sheet.id)
            } catch {
                guard let self, !Task.isCancelled,
                      !(error is CancellationError) else { return }
                self.failShareFolderChoice(error, sheetID: sheet.id)
            }
        }
        return true
    }

    /// Why a folder Finder sent, or one dropped on the Dock icon, cannot
    /// be shared now that the status is known: the service or this Mac's
    /// identity is not ready, or a setup item holds the checklist up, said
    /// in that item's own sentence. The sheet shows it as its failure.
    var selectedShareFolderRefusal: RotorFSCommandError? {
        let message: String
        if !snapshot.serviceAvailable || !hasShareFolderIdentity {
            message = identityError?.message ??
                "RotorFS background sharing and the identity of this Mac must be ready before sharing a folder."
        } else if let reason = shareFolderSetupReason {
            message = reason
        } else {
            return nil
        }
        return RotorFSCommandError(
            code: "share_not_ready", step: "share_creation",
            message: message,
            recovery: "Finish setting up RotorFS, then choose Share with RotorFS again in Finder.")
    }

    /// A completed status refresh supersedes the selection's reply. A
    /// readiness or identity result can arrive before that full refresh;
    /// keep its newer identity while still admitting the successful status
    /// that establishes service availability on a cold launch.
    func applySelectedShareFolderStatus(
        _ status: RotorFSServiceReply, observedAt: Date?,
        observedIdentity: RotorFSIdentityPresentation?
    ) {
        guard snapshot.lastUpdated == observedAt else { return }
        let currentIdentity = snapshot.identity
        apply(status)
        if currentIdentity != observedIdentity {
            snapshot.identity = currentIdentity
        }
    }

    /// The URL is the object Finder granted, not one reconstructed from
    /// its path. Explicit scope, when supplied, spans metadata, transient
    /// bookmark creation and the Agent's adoption reply. The Agent returns
    /// its own persistent bookmark before this temporary access is released.
    private static func adoptSelectedShareFolderOnThread(
        _ url: URL
    ) async throws -> (RotorFSServiceReply, RotorFSChosenShareFolder) {
        try await userAnsweredClientCall(name: "RotorFS Finder folder") { call in
            guard !call.isCancelled else { throw CancellationError() }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard url.isFileURL else {
                throw RotorFSCommandError(
                    code: "invalid_path", step: "share_creation",
                    message: "Choose a folder in Finder to share.",
                    recovery: "Select one folder, then choose Share with RotorFS.")
            }
            let values = try url.resourceValues(forKeys: [
                .isDirectoryKey, .isPackageKey, .isAliasFileKey,
                .isSymbolicLinkKey,
            ])
            guard values.isDirectory == true, values.isPackage != true,
                  values.isAliasFile != true, values.isSymbolicLink != true else {
                throw RotorFSCommandError(
                    code: "invalid_path", step: "share_creation",
                    message: "Choose a folder, not a file, package, alias or symbolic link.",
                    recovery: "Select the original folder in Finder, then choose Share with RotorFS.")
            }
            // Empty options preserve the implicit sandbox extension for
            // transfer to another process. An App-scoped bookmark would
            // belong to this App instead of the Agent that serves it.
            let bookmark = try url.bookmarkData(
                options: [], includingResourceValuesForKeys: nil,
                relativeTo: nil)
            guard !call.isCancelled else { throw CancellationError() }
            let client = try RotorFSServiceClient()
            guard call.register(client) else { throw CancellationError() }
            let folder = try client.adoptSelectedShareFolder(bookmark: bookmark)
            guard !call.isCancelled else { throw CancellationError() }
            let status = try client.status()
            guard status.success else {
                throw RotorFSCommandError(
                    code: "service_unavailable", step: "share_creation",
                    message: status.message ?? "RotorFS background sharing is not ready.",
                    recovery: "Finish setting up RotorFS, then choose Share with RotorFS again in Finder.")
            }
            return (status, folder)
        }
    }

    func cancelShareFolder() {
        guard let sheet = shareFolderSheet, !sheet.isCreating else { return }
        shareFolderChoiceTask?.cancel()
        selectedShareFolderTask?.cancel()
        shareFolderSheet = nil
        // A folder dialog still winding down keeps the window modal, and
        // the task's own end asks again once it has.
        presentDeferredTrustRequest()
    }

    /// The sheet's Access picker; ignored once Share has been pressed.
    func setShareFolderAccess(_ access: RotorFSAccess) {
        guard shareFolderSheet?.phase == .editing else { return }
        shareFolderSheet?.access = access
    }

    /// Try Again after a failed Share: back to editing, the folder kept.
    func retryShareFolder() {
        shareFolderSheet?.retry()
    }

    /// Share: one Agent call that runs to completion. Cancellation could
    /// not reach the call itself, and the sheet has to report what the
    /// Agent did with the grant, so it refuses to close while creating
    /// instead of carrying a task handle.
    ///
    /// The sheet's own ID is the share it is asking for, and Retry asks for
    /// the same one. A create whose reply was lost or timed out fails with
    /// Retry while the Agent has in fact committed the share; without the
    /// ID the retry would send a second unnamed add for the same reusable
    /// grant and the folder would be exported twice, as "Projects" and
    /// "Projects 2". With it the Agent answers the retry with the share it
    /// already made — and refuses it as a conflicting request when the user
    /// changed Access first, since that share is already serving under the
    /// other setting.
    func createShareFromSheet() async {
        guard var sheet = shareFolderSheet, sheet.canCreate,
              !isPreparingSelectedShareFolder,
              sheet.phase == .editing, let folder = sheet.folder else { return }
        // Setup is read again here. A sheet can open while RotorFS is
        // still checking, or while setup is finished, and an item can
        // need attention before Share is pressed.
        // A service that went away is left to the call below, which
        // fails with the service's own words.
        if let reason = shareFolderSetupReason {
            sheet.phase = .failed(RotorFSActionErrorPresentation(
                code: "share_not_ready", step: "share_creation",
                message: reason,
                recovery: "Finish setting up RotorFS, then click Try Again."))
            shareFolderSheet = sheet
            record(.failure, "share_creation refused: setup is not finished")
            return
        }
        sheet.phase = .creating
        shareFolderSheet = sheet
        let grant = folder.grant
        let readOnly = sheet.access == .readOnly
        let shareID = sheet.id
        let add = addShareCall
        do {
            let share = try await Task.detached(priority: .userInitiated) {
                try add(shareID, grant, readOnly)
            }.value
            record(.success, "Created shared folder \(share.name).")
            await refreshAfterMutation()
            shareFolderSheet = nil
            // That refresh ran the pass with this sheet still up, so the
            // ask happens here rather than at the next status.
            presentDeferredTrustRequest()
        } catch {
            guard var current = shareFolderSheet else { return }
            var presented = actionError(
                error, step: "share_creation",
                recovery: "Resolve the issue and retry sharing the folder.")
            if presented.code == "conflicting_request" {
                // The shared catalog's sentence names no dialog. This sheet
                // *is* the dialog the refusal is about, and it can say where
                // the setting lives.
                presented = RotorFSActionErrorPresentation(
                    code: presented.code, step: presented.step,
                    message: presented.message,
                    recovery: "Click Cancel, then choose Change Access… on the folder under This Mac.")
            }
            current.phase = .failed(presented)
            shareFolderSheet = current
            record(
                .failure,
                "share_creation failed: \(error.localizedDescription)")
        }
    }

    // MARK: - This Mac: identity

    /// Creates this Mac's identity once the service is available and none
    /// exists, once per stretch of availability; a failure shows on the
    /// checklist's Identity item.
    func ensureIdentity() {
        guard snapshot.serviceAvailable,
              snapshot.identity?.state == .notConfigured,
              !identityAttemptedThisEpoch, identityTask == nil else { return }
        identityAttemptedThisEpoch = true
        identityTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.identityTask = nil }
            do {
                try await self.createIdentityAndRefresh()
                self.identityError = nil
            } catch is CancellationError {
                return
            } catch {
                self.identityError = self.actionError(
                    error, step: "identity_creation",
                    recovery: "Try creating the identity again.")
                self.record(
                    .failure,
                    "identity_creation failed: \(error.localizedDescription)")
            }
        }
    }

    /// The checklist's Retry on a failed Identity item: the failure is
    /// cleared, the epoch's one attempt is given back, and the creation
    /// runs again; a creation already in flight is left to finish.
    func retryIdentity() {
        guard identityTask == nil else { return }
        identityError = nil
        identityAttemptedThisEpoch = false
        ensureIdentity()
    }

    // MARK: - This Mac: notifications

    /// Turning the Notifications switch on in Settings, and Turn On… on
    /// This Mac's card, both land here: the press is the consent, and
    /// nothing else asks — the App requests no authorization at launch, so
    /// the system alert never arrives without the user having asked for
    /// it. macOS is asked only while it has never been asked; an
    /// authorization already granted or refused is changed in System
    /// Settings, and a second request would raise no alert at all. The
    /// rule lives here rather than in the two surfaces, so both press the
    /// same button and Settings needs no state of its own.
    ///
    /// The Agent owns the alert, so its reply arrives only once the user
    /// has answered, and it carries the answer they gave: the offer
    /// withdraws itself on that reply rather than on the poll after it,
    /// and nothing else has to be fetched. Only the status the reply
    /// carries is applied. Don't Allow answers with a refusal, and a
    /// refusal applied as one is what the service says is wrong with
    /// itself: it turns This Mac's Background sharing item orange, raises
    /// the menu bar's notice, and draws the exclamation badge over an
    /// answer the user gave to a question they asked for. No attribution
    /// keeps a refusal out of the notice — a row's refusal belongs there,
    /// which is the point of the notice — so this one is not applied as a
    /// refusal at all. The sentence macOS's answer came with still speaks,
    /// on the activity line, where the answer is a fact rather than a
    /// fault.
    ///
    /// `Turn On…` means notifications on, so it turns RotorFS's own switch
    /// on as well as asking macOS. macOS's alert is only half of the
    /// answer: the Agent reads the App Group's `notificationsEnabled`
    /// before it publishes anything, so a Mac whose switch somebody turned
    /// off in Settings would go on posting nothing after Allow, and the
    /// alert the press raised would have bought silence. The switch is
    /// written here rather than in the two surfaces for the reason the
    /// asking rule is — both press the same button — and it is written
    /// before the rule runs, since a press that finds macOS already asked,
    /// or an alert already standing, still means the same thing. Settings
    /// reads the preference back after the press, so the switch shows what
    /// the press did.
    func requestNotificationAuthorization() {
        RotorFSNotificationPreference.setEnabled(true, in: appGroupDefaults)
        guard notificationAuthorizationTask == nil,
              snapshot.notificationAuthorization == .notDetermined else {
            return
        }
        isRequestingNotificationAuthorization = true
        let request = requestNotificationAuthorizationCall
        notificationAuthorizationTask = Task { @MainActor [weak self] in
            defer {
                self?.notificationAuthorizationTask = nil
                self?.isRequestingNotificationAuthorization = false
            }
            do {
                let reply = try await Self.userAnsweredClientCall(
                    name: "RotorFS notification authorization", request)
                guard let self, !Task.isCancelled else { return }
                self.apply(RotorFSServiceReply(
                    success: true, message: nil, status: reply.status))
                self.record(
                    reply.success ? .success : .information,
                    reply.message
                        ?? "RotorFS asked macOS about notifications.")
            } catch {
                guard let self, !Task.isCancelled,
                      !(error is CancellationError) else { return }
                // The alert is macOS's own and stands until somebody
                // answers it, so this verb's client timeout is half an
                // hour: reaching it means the alert was left there, not
                // that the Agent went away. Reported as a service failure
                // it would black out the whole service, turn This Mac's
                // Background sharing item orange and badge the menu bar
                // over an unanswered prompt — exactly what Don't Allow is
                // already kept from doing. So the timeout answers the row
                // that asked: it says so on the activity line, the offer
                // and the switch's footer keep their button, and the
                // request can simply be made again. Every other failure is
                // the service's, and takes the service's path.
                if let failure = error as? RotorFSServiceClientError,
                   case .unavailable(let detail) = failure,
                   detail == RotorFSServiceClient
                       .notificationAuthorizationTimedOutMessage
                {
                    self.record(.warning, detail)
                    return
                }
                self.applyServiceFailure(error)
                self.record(
                    .failure,
                    "notification_authorization failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Inventory actions

    /// The share row's switch. A refusal lands on the row; the switch
    /// itself springs back through `RotorFSPendingSwitchState`.
    func startShare(_ share: RotorFSSharePresentation) async {
        shareErrors[share.id] = await runServiceAction(
            "Start sharing \(share.name)", failureStep: "share_start",
            failureRecovery: "Review the shared folder's status, then share it again."
        ) {
            try RotorFSServiceClient().startShare(id: share.id)
        }
    }

    func stopShare(_ share: RotorFSSharePresentation) async {
        shareErrors[share.id] = await runServiceAction(
            "Stop sharing \(share.name)", failureStep: "share_stop",
            failureRecovery: "Review the shared folder's status, then stop sharing it again."
        ) {
            try RotorFSServiceClient().stopShare(id: share.id)
        }
    }

    func dismissShareError(_ share: RotorFSSharePresentation) {
        shareErrors[share.id] = nil
    }

    func dismissConnectionInterruption(
        _ mount: RotorFSMountPresentation
    ) async {
        guard let interruption = mount.interruption else { return }
        folderErrors[Self.rowID(of: mount)] = await runServiceAction(
            "Dismiss connection warning",
            failureStep: "connection_interruption_dismissal",
            failureRecovery: "Review the connection's status, then dismiss the warning again."
        ) {
            try RotorFSServiceClient().dismissConnectionInterruption(
                connectionID: mount.id,
                eventID: interruption.eventID)
        }
    }

    /// The Agent's Stop is the verb that records an idle failure as
    /// Not Connected and drops its detail. It is never offered as Stop: a
    /// mounted volume is ejected in Finder, and the Agent refuses Stop for
    /// anything live or unproved. A refusal is shown rather than
    /// swallowed: a row that passes `canClearFailure` can still meet a
    /// reconnect fence the status does not carry, so the recovery stays
    /// neutral.
    func clearConnectionFailure(_ mount: RotorFSMountPresentation) async {
        guard mount.canClearFailure else { return }
        folderErrors[Self.rowID(of: mount)] = await runServiceAction(
            "Dismiss the failure warning for \(mount.shareName)",
            failureStep: "connection_failure_dismissal",
            failureRecovery:
                "Review the connection's status. If \u{201C}\(mount.name)\u{201D} is still in Finder, eject it, then connect again."
        ) {
            try RotorFSServiceClient().stopConnection(id: mount.id)
        }
    }

    /// Remove Share… and Forget Connection…, from either surface: the
    /// window asks in an alert of its own, so the rows open it first and
    /// the flow waits for whatever that window is already presenting, the
    /// way Change Access… and Remove Trust… do.
    func beginRemoveShare(_ share: RotorFSSharePresentation) {
        guard !windowIsModal else { return }
        destructiveConfirmation = .removeShare(
            share, use: snapshot.use(of: share))
    }

    func beginForgetConnection(_ mount: RotorFSMountPresentation) {
        guard !windowIsModal else { return }
        destructiveConfirmation = .forgetConnection(mount)
    }

    /// A share's switch turned off while a Mac has the folder open, or
    /// may have: stopping it ends their sessions, so the window asks
    /// first, and names who from the snapshot as it stands now rather than
    /// from what a row drew. A share nobody is using opens nothing here
    /// and stops straight from its switch.
    func beginStopShare(_ share: RotorFSSharePresentation) {
        let use = snapshot.use(of: share)
        guard !windowIsModal, use != .none else { return }
        destructiveConfirmation = .stopShare(share, use: use)
    }

    func cancelDestructiveConfirmation() {
        destructiveConfirmation = nil
        presentDeferredTrustRequest()
    }

    /// The confirmation's destructive button. Its dismissal clears the
    /// state before this runs, as the other alerts' does, so the verb takes
    /// what was confirmed rather than reading it back.
    func performDestructiveAction(
        _ confirmation: RotorFSDestructiveConfirmation
    ) async {
        guard confirmation.destructiveIsAvailable else { return }
        destructiveConfirmation = nil
        // The stop-and-remove transaction reports in the row, but it holds
        // the window like the other confirmed verbs do, so the menu bar
        // cannot start a sheet over a mutation the user just confirmed.
        isPerformingWindowAlertAction = true
        defer {
            isPerformingWindowAlertAction = false
            presentDeferredTrustRequest()
        }
        switch confirmation {
        case .removeShare(let share, _): await removeShare(share)
        case .forgetConnection(let mount): await forgetConnection(mount)
        case .stopShare(let share, _): await stopShare(share)
        }
    }

    /// Reset RotorFS…, from This Mac's Background sharing item wherever it
    /// is drawn. It is offered only while the Agent says its configuration
    /// cannot be read, and asks in the window's alert, so it waits for
    /// whatever the window is already presenting.
    func beginConfigurationReset() {
        guard snapshot.offersConfigurationReset,
              let problem = snapshot.configurationProblem, !windowIsModal,
              !isPerformingServiceAction else { return }
        configurationReset = RotorFSConfigurationResetState(problem: problem)
    }

    func cancelConfigurationReset() {
        guard !isPerformingServiceAction else { return }
        configurationReset = nil
        presentDeferredTrustRequest()
    }

    /// The alert's Reset RotorFS. Its dismissal clears the state before
    /// this runs, as the other alerts' does; the verb needs nothing from
    /// it, since the Agent decides on the file as it finds it then. The
    /// Agent answers with the reload after the reset, which takes every
    /// list back to an empty Mac; a refusal — the data became readable,
    /// or something still runs — is said in the window's failure alert
    /// with the Agent's own recovery.
    func resetConfiguration() async {
        guard !isPerformingServiceAction else {
            sheetActionError = Self.busyActionError(step: "configuration_reset")
            return
        }
        configurationReset = nil
        isPerformingServiceAction = true
        isPerformingWindowAlertAction = true
        defer {
            isPerformingWindowAlertAction = false
            presentDeferredTrustRequest()
        }
        sheetActionError = nil
        await waitForRefreshToFinish()
        let call = resetConfigurationCall
        do {
            let reply = try await Task.detached(priority: .userInitiated) {
                try call()
            }.value
            isPerformingServiceAction = false
            apply(reply)
            if reply.success {
                record(.success, reply.message ?? "RotorFS was reset on this Mac.")
                await refreshAfterMutation()
            } else {
                sheetActionError = RotorFSActionErrorPresentation(
                    code: "configuration_reset_refused",
                    step: "configuration_reset",
                    message: reply.message ?? RotorFSReportCode.rfs370.message,
                    recovery: reply.recovery ?? Self.configurationResetRecovery)
                record(.failure, "Reset RotorFS failed: \(reply.message ?? "refused")")
            }
        } catch {
            isPerformingServiceAction = false
            staleInventoriesAfterFailedAlertAction(error)
            sheetActionError = actionError(
                error, step: "configuration_reset",
                recovery: Self.configurationResetRecovery)
            record(.failure, "Reset RotorFS failed: \(error.localizedDescription)")
        }
    }

    /// What a reset that did not answer, or answered without a recovery
    /// of its own, asks for next: the reset may have gone through, and
    /// This Mac's card is where that shows.
    static let configurationResetRecovery = RotorFSReportCode.rfs372.recovery

    func removeShare(_ share: RotorFSSharePresentation) async {
        guard snapshot.shareInventoryState.hasCurrentTruth,
              snapshot.serviceAvailable,
              let current = snapshot.shares.first(where: { $0.id == share.id }),
              !current.state.isTransitioning else { return }
        shareErrors[share.id] = await removeConfiguredItem(
            itemID: current.id, isShare: true,
            whileRefreshInFlight: { self.isRefreshInFlight },
            stopOperation: { try RotorFSServiceClient().stopShare(id: $0) },
            operation: { try RotorFSServiceClient().removeShare(id: $0) })
    }

    /// Forget removes the saved connection, so it is refused while that
    /// row's own Connect is in flight: the row's `canForget` withdraws the
    /// menu item, and the verb asks again here, since the confirmation the
    /// user answered may have been opened before the Connect started.
    func forgetConnection(_ mount: RotorFSMountPresentation) async {
        guard snapshot.mountInventoryState.hasCurrentTruth,
              snapshot.serviceAvailable,
              !pendingFolders.contains(Self.rowID(of: mount)),
              let current = snapshot.mounts.first(where: { $0.id == mount.id }),
              !current.state.isTransitioning else { return }
        folderErrors[Self.rowID(of: mount)] = await removeConfiguredItem(
            itemID: current.id, isShare: false,
            whileRefreshInFlight: { self.isRefreshInFlight },
            stopOperation: {
                try RotorFSServiceClient().stopConnection(id: $0)
            },
            operation: {
                try RotorFSServiceClient().removeConnection(id: $0)
            })
    }

    /// Change Access…: the window asks in an alert, so it waits for whatever
    /// the window is already presenting — including a sheet, over which
    /// no alert appears.
    func beginAccessChange(_ share: RotorFSSharePresentation) {
        guard !windowIsModal,
              snapshot.shareInventoryState.hasCurrentTruth,
              !isPerformingServiceAction else { return }
        accessChange = RotorFSAccessChangeState(share: share)
    }

    func cancelAccessChange() {
        guard !isPerformingServiceAction else { return }
        accessChange = nil
        sheetActionError = nil
        presentDeferredTrustRequest()
    }

    /// A failed Remove Trust or Change Access, once read.
    func dismissSheetActionError() {
        sheetActionError = nil
        presentDeferredTrustRequest()
    }

    /// Change `share` to `access` for every trusted Mac. The window asks in
    /// an alert, whose dismissal clears `accessChange` before this runs, so
    /// the verb takes the share and the access rather than reading them
    /// back from the state.
    func applyAccessChange(
        _ share: RotorFSSharePresentation, to access: RotorFSAccess
    ) async {
        guard access != share.access else { return }
        // The alert is already gone when this runs, so a refusal has to be
        // said rather than returned: another change can take the one
        // service-action lock between the alert opening and its button —
        // the menu bar's own row verbs stay clickable while it is up.
        guard !isPerformingServiceAction else {
            sheetActionError = Self.busyActionError(step: "share_access")
            return
        }
        isPerformingServiceAction = true
        isPerformingWindowAlertAction = true
        defer {
            isPerformingWindowAlertAction = false
            presentDeferredTrustRequest()
        }
        sheetActionError = nil
        await waitForRefreshToFinish()
        do {
            let shareID = share.id
            let wireAccess: RotorFSWireAccess =
                access == .readOnly ? .readOnly : .readWrite
            _ = try await Task.detached(priority: .userInitiated) {
                try RotorFSServiceClient().changeShareAccess(
                    id: shareID, access: wireAccess)
            }.value
            accessChange = nil
            record(
                .success,
                "Changed \(share.name) to \(access.title) for every paired Mac.")
            isPerformingServiceAction = false
            await refreshAfterMutation()
        } catch {
            isPerformingServiceAction = false
            staleInventoriesAfterFailedAlertAction(error)
            sheetActionError = actionError(
                error, step: "share_access",
                recovery: "Wait for RotorFS to update its status, then confirm this share's current state before retrying.")
            record(.failure, "Change access failed: \(error.localizedDescription)")
        }
    }

    /// The refusal an alert's verb reports when another change already
    /// holds the one service-action lock. Its alert has been dismissed by
    /// the press, so silence would leave the press unanswered.
    private static func busyActionError(
        step: String
    ) -> RotorFSActionErrorPresentation {
        RotorFSActionErrorPresentation(
            code: "service_busy", step: step,
            message: RotorFSReportCode.rfs403.message,
            recovery: "Wait for that change to finish, then try again.")
    }

    /// A coherent refusal is not a lost Agent, the same rule
    /// `removeConfiguredItem` follows: an Agent that answered in
    /// milliseconds and said no has left its inventories current, and
    /// staling them here disabled every row — including the very control
    /// the failure's recovery names. Only a call that never reached an
    /// answer stales them.
    private func staleInventoriesAfterFailedAlertAction(_ error: Error) {
        guard !(error is RotorFSCommandError) else { return }
        markInventoriesStale()
    }

    /// Remove Trust…: as with Change Access…, the alert is the window's,
    /// so the verb waits for the window to be free of sheets and alerts.
    func beginTrustRevocation(_ mac: RotorFSTrustedMacPresentation) {
        guard mac.canRemoveTrust, !windowIsModal,
              !isPerformingServiceAction else { return }
        // The alert says what removing trust does to this Mac's saved
        // connections and to the volumes in Finder, and only this Mac's
        // card knows how many there are of either.
        let card = macCards.first { $0.trustID == mac.id }
        trustRevocation = RotorFSTrustRevocationState(
            mac: mac,
            mountedFolderCount: card?.mountedVolumeCount ?? 0,
            savedConnectionCount: card?.savedConnectionCount ?? 0)
    }

    func cancelTrustRevocation() {
        guard !isPerformingServiceAction else { return }
        trustRevocation = nil
        sheetActionError = nil
        presentDeferredTrustRequest()
    }

    /// Remove trust for `mac`. As with `applyAccessChange`, the window's
    /// alert has already cleared `trustRevocation` when this runs, so the
    /// verb takes the Mac.
    func removeTrust(_ mac: RotorFSTrustedMacPresentation) async {
        guard mac.canRemoveTrust else { return }
        let reportRoute = RotorFSReportCode.Route(
            macCards.first { $0.trustID == mac.id }?.route?.title)
        // As with Change Access, the alert has already closed, so a lock
        // another change took meanwhile is reported rather than returned.
        guard !isPerformingServiceAction else {
            sheetActionError = Self.busyActionError(step: "trust_revocation")
            sheetActionError?.reportMac = mac.displayName
            sheetActionError?.reportRoute = reportRoute
            return
        }
        cancelBackgroundCatalogRefreshes()
        isPerformingServiceAction = true
        isPerformingWindowAlertAction = true
        defer {
            isPerformingWindowAlertAction = false
            presentDeferredTrustRequest()
        }
        sheetActionError = nil
        do {
            let trustID = mac.id
            // The revocation is the third verb on the Agent's serial
            // trust-verb queue: the window is modal while it runs, but a
            // Connect pressed before the alert opened can still be with
            // the Agent, and this waits for it rather than spending its
            // deadline behind it.
            let result = try await admittingTrustVerb {
                try await Task.detached(priority: .userInitiated) {
                    try RotorFSServiceClient().revokePeerTrust(
                        trustID: trustID)
                }.value
            }
            trustRevocation = nil
            if result.peer.remoteRevocationAcknowledgedAt == nil {
                record(
                    .warning,
                    "Unpaired \(mac.displayName) here. \(mac.displayName) hasn’t confirmed yet.")
            } else {
                record(.success, "Unpaired \(mac.displayName).")
            }
            isPerformingServiceAction = false
            await refreshAfterMutation()
        } catch {
            isPerformingServiceAction = false
            staleInventoriesAfterFailedAlertAction(error)
            sheetActionError = actionError(
                error, step: "trust_revocation",
                recovery: "Open the details for that Mac from its card, then try unpairing again.")
            sheetActionError?.reportMac = mac.displayName
            sheetActionError?.reportRoute = reportRoute
            record(.failure, "Unpairing failed: \(error.localizedDescription)")
        }
    }

    /// Show in Finder for a connection, from its row or right after its
    /// Connect. A refusal lands on the folder row.
    private func reveal(_ mount: RotorFSMountPresentation) {
        let rowID = Self.rowID(of: mount)
        Task { @MainActor [weak self] in
            guard let self,
                  let error = await self.revealCurrentMount(id: mount.id)
            else { return }
            self.folderErrors[rowID] = error
        }
    }

    /// Every Show in Finder goes through here. Under cooperative activation
    /// only the active app can yield, and RotorFS reached from the menu bar
    /// with its window closed is not active — a MenuBarExtra panel never
    /// activates the app that owns it — so a yield on its own is ignored
    /// and Finder's window opens behind everything, for example after a
    /// login launch. The click that chose the verb makes RotorFS
    /// eligible to activate itself, so it does that first, waits for the
    /// system to grant it (activation is asynchronous; half a second is the
    /// cap, after which Finder is asked anyway), then yields to Finder and
    /// asks it to select the folder. An app that is already active goes
    /// straight to the yield. Sandboxed, the app holds no access to the
    /// mounted path, so Finder is given the URL and nothing more.
    private static func showInFinder(_ url: URL) {
        guard !NSApplication.shared.isActive else {
            yieldToFinderSelecting(url)
            return
        }
        NSApplication.shared.activate()
        Task { @MainActor in
            for _ in 0..<10 where !NSApplication.shared.isActive {
                try? await Task.sleep(for: .milliseconds(50))
            }
            yieldToFinderSelecting(url)
        }
    }

    private static func yieldToFinderSelecting(_ url: URL) {
        NSApplication.shared.yieldActivation(
            toApplicationWithBundleIdentifier: "com.apple.finder")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Opens Finder at the last path RotorFS published for a connection.
    ///
    /// Opening Finder at a stranded volume must not depend on the Agent
    /// that lost it: the published path is the last thing RotorFS knew,
    /// and Finder can say better than RotorFS can whether the volume is
    /// still there. Only used when the Agent could not answer — a reply
    /// that says there is no volume is believed.
    @discardableResult
    private func revealLastKnownMount(id: UUID, because reason: String) -> Bool {
        guard let fallback = snapshot.mounts.first(where: { $0.id == id }),
              fallback.canReveal else { return false }
        Self.showInFinder(
            URL(fileURLWithPath: fallback.mountPath, isDirectory: true))
        record(
            .warning,
            "Asked Finder to show the last known RotorFS mount without a current answer from the Agent: \(reason)")
        return true
    }

    /// Returns the error the row shows when the Agent answered that there
    /// is no volume to show; nil once Finder was asked, or when the Agent
    /// could not answer and the service notice carries that instead.
    private func revealCurrentMount(
        id: UUID
    ) async -> RotorFSActionErrorPresentation? {
        // A service action suppresses status refreshes so it cannot be
        // clobbered mid-flight — and a trust revoke is exactly when a
        // volume gets stranded and the user reaches for this. Show what
        // RotorFS last published rather than making an enabled control do
        // nothing; the button's own enablement comes from that same
        // snapshot.
        guard !isPerformingServiceAction else {
            revealLastKnownMount(
                id: id,
                because: RotorFSReportCode.rfs403.message)
            return nil
        }
        do {
            let reply = try await Task.detached(priority: .userInitiated) {
                try RotorFSServiceClient().status()
            }.value
            apply(reply)
            guard let mountPath = RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: id, reply: reply) else {
                // A reply RotorFS cannot read is not the same answer as a
                // reply that says there is no volume. The Agent can be
                // reachable and still unable to present its inventory, and
                // a volume the user has to eject must not become
                // unreachable because of it.
                if !reply.success || reply.status.inventoryError != nil,
                   revealLastKnownMount(
                       id: id,
                       because: reply.message ??
                        "RotorFS could not read its inventory.") {
                    return nil
                }
                record(
                    .warning,
                    "RotorFS did not open a stopped or interrupted mount directory in Finder.")
                return RotorFSActionErrorPresentation(
                    code: "mount_not_running", step: "connection",
                    message:
                        "RotorFS did not open Finder because this connection has no mounted volume.",
                    recovery: "Connect this folder again. If a previous volume is still in Finder, eject it first.")
            }
            Self.showInFinder(
                URL(fileURLWithPath: mountPath, isDirectory: true))
            record(
                .information,
                "Asked Finder to show the current RotorFS mount.")
        } catch {
            // The Agent is unreachable either way, so say so before doing
            // anything else: revealing the cached path is a convenience,
            // not evidence that the service is healthy, and leaving the UI
            // advertising it as available would keep stale row actions
            // enabled until the next monitor pass.
            applyServiceFailure(error)
            if revealLastKnownMount(
                id: id, because: error.localizedDescription) {
                return nil
            }
            record(
                .failure,
                "Show in Finder failed: \(error.localizedDescription)")
        }
        return nil
    }

    /// Asks Finder to show a folder.
    ///
    /// The sandboxed app holds no grant for a shared folder — the grant
    /// is the Agent's, taken through its own panel — and it cannot even
    /// stat the path. Handing the URL to Finder is a different thing from
    /// reading it, and is the sandbox's own route for showing a file in
    /// another app, which is why the same call is what reveals a mounted
    /// volume. `activateFileViewerSelecting` reports nothing back, so the
    /// record says what RotorFS did rather than claiming an outcome it
    /// cannot observe.
    func reveal(_ share: RotorFSSharePresentation) {
        guard share.canOpenInFinder else { return }
        Self.showInFinder(URL(fileURLWithPath: share.path, isDirectory: true))
        record(.information, "Asked Finder to show \(share.name).")
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Privacy & Security > Local Network. macOS lists RotorFS there,
    /// as `RotorFSLocalNetworkPermission.listedName`, once it has asked;
    /// the pane is opened without naming an app.
    static let localNetworkSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")

    func openLocalNetworkSettings() {
        guard let url = Self.localNetworkSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openFileSystemExtensionsSettings() {
        fileSystemExtensionSettingsInstruction = nil
        if RotorFSFileSystemExtensionSettingsRoute.current
            == .fileSystemExtensions
        {
            if #available(macOS 27.0, *),
               FSClient.shared.openFileSystemExtensionsSettings()
            {
                return
            }
        }

        SMAppService.openSystemSettingsLoginItems()
        let instruction =
            "In Login Items & Extensions, select the info button next to " +
            "File System Extensions, then enable RotorFS."
        fileSystemExtensionSettingsInstruction = instruction
        record(.information, instruction)
    }

    /// One service verb under the action lock. A refusal comes back as the
    /// error the caller shows on its row; success, a verb skipped because
    /// another holds the lock, and a lost Agent, which the service notice
    /// reports, all come back nil.
    private func runServiceAction(
        _ label: String,
        failureStep: String,
        failureRecovery: String,
        operation: @escaping @Sendable () throws -> RotorFSServiceReply
    ) async -> RotorFSActionErrorPresentation? {
        guard !isPerformingServiceAction else { return nil }
        isPerformingServiceAction = true
        defer { isPerformingServiceAction = false }
        await waitForRefreshToFinish()
        do {
            let reply = try await Task.detached(
                priority: .userInitiated, operation: operation).value
            apply(reply, attribution: .row)
            record(
                reply.success ? .success : .warning,
                reply.message ?? label)
            guard !reply.success else { return nil }
            return RotorFSActionErrorPresentation(
                code: "service_action_failed", step: failureStep,
                message: RotorFSActionErrorPresentation.readableMessage(
                    reply.message ?? "\(label) failed."),
                recovery: failureRecovery)
        } catch {
            applyServiceFailure(error)
            record(.failure, "\(label) failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func waitForRefreshToFinish() async {
        while isRefreshInFlight {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
        }
    }

    private func refreshAfterMutation() async {
        await waitForRefreshToFinish()
        await refresh(presentsActivity: false)
    }

    // MARK: - Conservative removal transaction

    /// Stops, removes and reloads one saved item. Returns the error the
    /// item's row shows when any step failed, with what RotorFS restored
    /// appended; nil once the item is gone or when nothing ran.
    func removeConfiguredItem(
        itemID: UUID, isShare: Bool,
        whileRefreshInFlight: @MainActor () -> Bool,
        stopOperation: @escaping @Sendable (UUID) throws -> RotorFSServiceReply,
        operation: @escaping @Sendable (UUID) throws -> String
    ) async -> RotorFSActionErrorPresentation? {
        guard !isPerformingServiceAction else { return nil }
        isPerformingServiceAction = true
        let step = isShare ? "share_removal" : "connection_removal"
        let noun = isShare ? "share" : "connection"

        while whileRefreshInFlight() {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch {
                isPerformingServiceAction = false
                return nil
            }
        }

        let name: String
        let restoreOnFailure: Bool
        // Removing an item stops it first, and a mounted connection can
        // only be stopped by ejecting it, so the recovery has to name
        // that rather than leave the reader waiting on a status update.
        var stopFailureRecovery =
            "Wait for RotorFS to update its status, then retry."
        if isShare {
            guard snapshot.shareInventoryState.hasCurrentTruth,
                  snapshot.serviceAvailable,
                  let item = snapshot.shares.first(where: { $0.id == itemID }),
                  !item.state.isTransitioning else {
                isPerformingServiceAction = false
                return nil
            }
            name = item.name
            restoreOnFailure = item.shouldRestoreAfterFailedRemoval
        } else {
            guard snapshot.mountInventoryState.hasCurrentTruth,
                  snapshot.serviceAvailable,
                  let item = snapshot.mounts.first(where: { $0.id == itemID }),
                  !item.state.isTransitioning else {
                isPerformingServiceAction = false
                return nil
            }
            name = item.shareName
            restoreOnFailure = item.shouldRestoreAfterFailedRemoval
            if item.mustEjectToDisconnect {
                stopFailureRecovery =
                    "Eject the volume in Finder, then forget the connection."
            } else if item.mayNeedEjectToReconnect {
                stopFailureRecovery =
                    "If the volume is still in Finder, eject it, then forget the connection."
            }
        }

        var progress = RotorFSRemovalProgress.notStopped
        do {
            let stop = try await Task.detached(priority: .userInitiated) {
                try stopOperation(itemID)
            }.value
            apply(stop, attribution: .row)
            guard stop.success else {
                throw RotorFSCommandError(
                    code: "service_action_failed", step: step,
                    message: stop.message ??
                        "RotorFS could not stop the \(noun) before removing it.",
                    recovery: stopFailureRecovery)
            }
            progress = .stopped
            try await waitUntilStopped(
                id: itemID, name: name, isShare: isShare)
            let message = try await Task.detached(priority: .userInitiated) {
                try operation(itemID)
            }.value
            progress = .configurationRemoved
            let reload = try await Task.detached(priority: .userInitiated) {
                try RotorFSServiceClient().reload()
            }.value
            apply(reload)
            guard reload.success else {
                throw RotorFSCommandError(
                    code: "inventory_unavailable", step: step,
                    message: reload.message ??
                        "RotorFS removed the \(noun) but could not confirm the saved state.",
                    recovery:
                        "Wait for RotorFS to update its status before another change.")
            }
            isPerformingServiceAction = false
            record(.success, message)
            return nil
        } catch {
            let presented = actionError(
                error, step: step,
                recovery:
                    "Wait for RotorFS to update its status, confirm the current \(noun) state, and retry.")
            var recovery = presented.recovery
            if progress.shouldRestoreRuntime(restoreRequested: restoreOnFailure) {
                let restoration = await restoreRuntimeAfterFailedRemoval(
                    id: itemID, isShare: isShare)
                switch restoration {
                case .restored:
                    recovery += " RotorFS restored the prior active state."
                case .retrying(let detail):
                    recovery += " RotorFS restored the running intent: \(detail)"
                case .failed(let detail):
                    recovery += " RotorFS could not restore the prior state: \(detail)"
                }
            }
            isPerformingServiceAction = false
            // A coherent refusal is not a lost Agent. Marking the
            // inventory stale here disabled every row and announced that
            // changes were blocked until RotorFS reconnected — none of
            // which is true when the Agent answered in milliseconds and
            // simply said no.
            if presented.code != "service_action_failed" {
                markInventoriesStale()
            }
            return RotorFSActionErrorPresentation(
                code: presented.code, step: presented.step,
                message: presented.message, recovery: recovery)
        }
    }

    private func restoreRuntimeAfterFailedRemoval(
        id: UUID, isShare: Bool
    ) async -> RotorFSRemovalRestoration {
        do {
            let reply = try await Task.detached(priority: .userInitiated) {
                let client = try RotorFSServiceClient()
                return isShare
                    ? try client.startShare(id: id)
                    : try client.startConnection(id: id)
            }.value
            apply(reply, attribution: .row)
            if isShare,
               let proof = RotorFSRemovalRestoration.shareProof(
                   status: reply.status, shareID: id) {
                return proof
            }
            return reply.success
                ? .restored
                : .failed(reply.message ?? "The service rejected the restart.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func waitUntilStopped(
        id: UUID, name: String, isShare: Bool
    ) async throws {
        for _ in 0..<60 {
            let reply = try await Task.detached(priority: .userInitiated) {
                try RotorFSServiceClient().status()
            }.value
            apply(reply)
            let stopped: Bool
            if isShare {
                stopped = reply.status.shares.first(where: {
                    $0.share.id == id
                })?.state == .stopped
            } else {
                stopped = reply.status.connections.first(where: {
                    $0.connection.id == id
                }).map {
                    $0.state == .stopped && !$0.connection.mounted
                } ?? false
            }
            if stopped { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw RotorFSCommandError(
            code: "stop_timeout",
            step: isShare ? "share_removal" : "connection_removal",
            message: "RotorFS did not confirm that “\(name)” stopped.",
            recovery: "Wait for RotorFS to update its status, then retry.")
    }

    // MARK: - Service mapping

    func applyServiceFailure(_ detail: String) {
        applyServiceLoss(.unavailable(detail))
    }

    /// A client call that failed. A verified client that could not use
    /// the service asks whether an update is the reason. The service from
    /// before an update fails the connection when its bundle was
    /// overwritten or deleted, and answers as another build when its
    /// bundle was moved aside; either way it leaves a marker while it
    /// finishes, and while that marker is from this boot and the process
    /// it names is alive the App says RotorFS is finishing an update
    /// rather than that the service is not responding or is from another
    /// version. The marker is a hint for these words and nothing else.
    /// Without one, a copy of this app that an update replaced while it
    /// ran says to quit and open RotorFS again, whatever failed: the
    /// service that answers is the new one, and Login Items would only
    /// restart it. Every other failure shows the error's own description.
    func applyServiceFailure(_ error: Error) {
        switch error {
        case RotorFSServiceClientError.unavailable,
             RotorFSServiceClientError.incompatible:
            if let marker = serviceUpdateMarkerRead() {
                applyServiceLoss(.updating(RotorFSServiceUpdate(
                    localVolumes: marker.localVolumes,
                    inboundSessions: marker.inboundSessions,
                    unchangedFor: serviceUpdateClock().timeIntervalSince(
                        marker.updatedAt))))
                return
            }
        default:
            break
        }
        if applicationWasReplaced() {
            applyServiceLoss(.applicationReplaced)
            return
        }
        applyServiceFailure(error.localizedDescription)
    }

    private func applyServiceLoss(_ health: RotorFSServiceHealth) {
        snapshot.serviceAvailable = false
        snapshot.configurationProblem = nil
        identityAttemptedThisEpoch = false
        snapshot.serviceHealth = health
        snapshot.serviceTrouble = health.detail
        markInventoriesStale()
        snapshot.lastUpdated = Date()
        invalidateIneligiblePairingPeer()
    }

    private func actionError(
        _ error: Error, step: String, recovery: String
    ) -> RotorFSActionErrorPresentation {
        let command = error as? RotorFSCommandError
        return RotorFSActionErrorPresentation(
            code: command?.code ?? "operation_failed",
            step: command?.step ?? step,
            // The Agent's configuration failures arrive with its own
            // taxonomy in front of the sentence; a row shows the sentence.
            message: RotorFSActionErrorPresentation.readableMessage(
                command?.message ?? error.localizedDescription),
            recovery: command?.recovery ?? recovery)
    }

    func apply(
        _ reply: RotorFSServiceReply,
        attribution: RotorFSReplyAttribution = .service
    ) {
        let status = reply.status
        var problems: [String] = []
        if let value = status.presentationError { problems.append(value) }

        let peersByID = Dictionary(
            grouping: status.trustedPeers ?? [], by: \.id)
        let invalidSession = status.shares.contains { item in
            item.runtimeSessions?.contains { session in
                Self.mapRuntimeSession(
                    session, shareID: item.share.id,
                    peersByID: peersByID) == nil
            } ?? false
        }
        if invalidSession {
            problems.append(
                "RotorFS found a connection it can’t match to a paired Mac.")
        }
        if status.connections.contains(where: { item in
            item.connection.runtimeTransport.map {
                RotorFSTransport(serviceValue: $0) == nil
            } ?? false
        }) {
            problems.append("A connection reported an unknown transport.")
        }
        if let inventoryError = status.inventoryError {
            problems.insert(inventoryError, at: 0)
        }

        snapshot.agentProcessIdentifier = status.agentProcessIdentifier
        snapshot.serviceAvailable = true
        // Each problem as a person reads it, before they are joined: one
        // sentence standing in for a joined run would show the first
        // problem's and drop the rest.
        snapshot.inventoryError = problems.isEmpty
            ? nil
            : problems.map(RotorFSReportCode.display).joined(separator: " ")
        snapshot.configurationProblem = status.inventoryError == nil
            ? nil : status.configurationProblem
        // A status whose identity inventory failed carries no identity at
        // all, and says why in `presentationError` rather than
        // `inventoryError`. That is not "this Mac has none" — an absent
        // identity is reported as `not_configured` — so the last reported
        // identity is kept, the way every other inventory keeps its last
        // value. Blanking it would take the code off an open Trust sheet
        // and disable the Trust the user was about to press.
        if let identity = status.identity {
            snapshot.identity = RotorFSIdentityPresentation(identity)
        }
        // A reply without an answer means the Agent has not heard back
        // from the notification center yet, not that the authorization
        // became unknown; the last answer stands, as every other
        // inventory's does.
        if let authorization = status.notificationAuthorization.flatMap(
            RotorFSNotificationAuthorization.init(serviceValue:)) {
            snapshot.notificationAuthorization = authorization
        }
        // An identity the Agent confirms outranks a creation that failed.
        if snapshot.identity?.state == .configured { identityError = nil }
        followIdentityOnPairingSheet()
        snapshot.peerControl = RotorFSPeerControlPresentation(
            state: RotorFSRunState(status.peerControl.state),
            detail: status.peerControl.detail)

        let activePeerCount = status.trustedPeers.map { _ in
            peersByID.values.filter {
                Self.exactActivePeer(in: $0) != nil
            }.count
        }
        let mappedShares = mapShares(
            status.shares, activePeerCount: activePeerCount,
            peersByID: peersByID)
        let trustByID: [UUID: RotorFSTrustState] =
            peersByID.compactMapValues { peers -> RotorFSTrustState? in
                guard peers.count == 1, let peer = peers.first else {
                    return nil
                }
                return RotorFSTrustState(peer.state)
            }
        let mappedMounts = status.connections.map { item in
            let connection = item.connection
            return RotorFSMountPresentation(
                id: connection.id,
                peerTrustID: connection.peerTrustID,
                remoteShareID: connection.remoteShareID,
                name: connection.cachedShareName,
                peerName: connection.cachedPeerName,
                shareName: connection.cachedShareName,
                mountPath: connection.mountPath,
                access: RotorFSAccess(wireValue: connection.runtimeAccess ?? connection.cachedAccess),
                catalogObservedAt: connection.catalogObservedAt,
                state: RotorFSRunState(item.state),
                mounted: connection.mounted,
                sessionActive: item.processIdentifier != nil,
                transport: connection.runtimeTransport.flatMap(
                    RotorFSTransport.init(serviceValue:)),
                routeClass: connection.routeClass.flatMap(
                    RotorFSLinkClass.init(rawValue:)),
                trust: trustByID[connection.peerTrustID] ?? .unavailable,
                detail: item.detail,
                interruption: item.interruption,
                readLanes: connection.readLanes,
                multiLink: connection.multiLink,
                movingToFasterLink: item.movingToFasterLink,
                awaitsFasterLinkLook: item.awaitsFasterLinkLook)
        }
        snapshot.multiLinkEnabled = RotorFSMultiLinkPreference.isEnabled()

        if status.inventoryError == nil {
            snapshot.shareInventoryAvailable = true
            snapshot.shareInventoryStale = false
            snapshot.shares = mappedShares
            snapshot.mountInventoryAvailable = true
            snapshot.mountInventoryStale = false
            snapshot.mounts = mappedMounts
        } else {
            snapshot.shareInventoryStale = snapshot.shareInventoryAvailable
            snapshot.mountInventoryStale = snapshot.mountInventoryAvailable
            snapshot.shares = snapshot.shares.map {
                $0.withStaleRuntimeSessions(status.inventoryError)
            }
            if !snapshot.shareInventoryAvailable { snapshot.shares = [] }
            if !snapshot.mountInventoryAvailable { snapshot.mounts = [] }
        }

        if let peers = status.trustedPeers, status.inventoryError == nil {
            snapshot.trustInventoryAvailable = true
            snapshot.trustInventoryStale = false
            snapshot.trustedMacs = mapTrustedPeers(
                peers, shares: mappedShares, connections: mappedMounts)
        } else if snapshot.trustInventoryAvailable {
            snapshot.trustInventoryStale = true
        } else {
            snapshot.trustedMacs = []
        }
        reassociatePhysicalPeers()
        settlePendingConnectionObservations()
        pruneObsoleteFolderErrors()
        pruneObsoleteShareErrors()
        // The Trust verb does not return while the person at the other
        // Mac is deciding, so the sheet learns the wait from status
        // instead: this Mac's own epoch carries the mark until they
        // answer. Trust is disabled through the phase, Cancel still
        // cancels the call that is running, and the arm below is what
        // closes the sheet once the epoch is active.
        if var state = pairing, state.phase == .trusting,
           snapshot.trustedMacs.contains(where: {
               $0.awaitsRemoteApproval &&
                   $0.fingerprint == state.peer.fingerprint
           }) {
            state.phase = .waitingForPeer
            pairing = state
        }
        // The other Mac may press Trust first, and a Trust from this Mac
        // can commit the mutual trust and still end in an error — the
        // catalog fetch after it, or the reply itself, failing leaves the
        // sheet showing a failure over a Mac that is by then trusted.
        // Either way, once status lists the sheet's Mac as trusted there
        // is nothing left to verify and nothing to Try Again, so the sheet
        // closes from whatever phase it is in. A sheet mid-Trust is the
        // one exception: its own task is still running and settles the
        // sheet itself, with the code the user verified still on it.
        if let state = pairing, state.phase != .trusting,
           hasRecordedTrust(for: state.peer) ||
               hasUnfinishedTrustEpoch(for: state.peer) {
            pairing = nil
        }
        // The arm above clears the Trust sheet and nothing else. The
        // decision sheet is raised and retired here instead, where status
        // is the thing that carries the request it reports.
        presentTrustRequest()
        snapshot.lastUpdated = Date()

        let failedRuntime = status.shares.first(where: {
            $0.state == .failed
        })?.detail ?? status.connections.first(where: {
            $0.state == .failed
        })?.detail
        // A live listener denial keeps peer control running with a
        // detail; any detail is action-worthy, not just failures. A scan
        // that Local Network refused is the same trouble met first: the
        // server reports a refusal only for a listener whose record is
        // not out, a few seconds after it finds that, so until then, or
        // with no listener at all, status is silent while this Mac can
        // find and reach nobody.
        let peerControlFailure = status.peerControl.detail ??
            (snapshot.physicalPeerScanDeniedLocalNetwork
                ? RotorFSLocalNetworkPermission.guidance : nil) ??
            (status.peerControl.state == .failed
                ? "Peer control needs attention." : nil)
        let replyFailure = reply.success
            ? nil
            : reply.message ?? "The RotorFS service needs attention."
        // What the service says is wrong with itself, apart from the rows'.
        // The setup checklist asks only this, so a share that failed to start,
        // a connection that dropped, and a row verb the Agent refused do not
        // mark background sharing failed or put another card's own sentence on
        // This Mac's checklist. What the reply says about the whole service
        // still counts: an inventory it could not read comes through
        // `inventoryError` however the reply was addressed.
        let rowRefusal = attribution == .row
        snapshot.serviceTrouble = snapshot.inventoryError ??
            peerControlFailure ?? (rowRefusal ? nil : replyFailure)
        // The health takes any of it, the rows' trouble included, so the
        // menu bar glyph's badge says something needs attention; the
        // menu's notice reads only the service's own trouble, and a row's
        // is said on the row.
        if let detail = snapshot.inventoryError ?? failedRuntime
            ?? peerControlFailure ?? replyFailure {
            snapshot.serviceHealth = .actionRequired(detail)
        } else {
            snapshot.serviceHealth = .ready
        }
    }

    private func mapShares(
        _ items: [RotorFSServiceShareStatus], activePeerCount: Int?,
        peersByID: [UUID: [RotorFSTrustedPeer]]
    ) -> [RotorFSSharePresentation] {
        items.map { item in
            let previous = snapshot.shares.first(where: {
                $0.id == item.share.id
            })
            var sessionMappingFailed = false
            let mapped = item.runtimeSessions.flatMap { sessions ->
                [RotorFSRuntimeSessionPresentation]? in
                var values: [RotorFSRuntimeSessionPresentation] = []
                values.reserveCapacity(sessions.count)
                for session in sessions {
                    guard let value = Self.mapRuntimeSession(
                        session, shareID: item.share.id,
                        peersByID: peersByID) else {
                        sessionMappingFailed = true
                        return nil
                    }
                    values.append(value)
                }
                return values
            }
            let mappingError = sessionMappingFailed
                ? "RotorFS found a session it can’t match to this folder and a paired Mac."
                : nil
            let sessionError = item.runtimeSessionError ?? mappingError
            let hasCurrentTruth = mapped != nil && sessionError == nil
            let available = hasCurrentTruth ||
                (previous?.runtimeSessionsAvailable ?? false)
            let stale = !hasCurrentTruth &&
                (item.runtimeSessions != nil || available ||
                    sessionError != nil)
            return RotorFSSharePresentation(
                id: item.share.id, name: item.share.name,
                path: item.share.path, port: item.share.port,
                access: RotorFSAccess(wireValue: item.share.access),
                desiredState: item.share.desiredState,
                state: RotorFSRunState(item.state),
                trustedMacs: activePeerCount,
                detail: item.detail,
                runtimeSessionsAvailable: available,
                runtimeSessionsStale: stale,
                runtimeSessionError: sessionError,
                runtimeSessions: hasCurrentTruth
                    ? mapped ?? [] : previous?.runtimeSessions ?? [])
        }
    }

    private static func mapRuntimeSession(
        _ session: RotorFSServiceRuntimeSession, shareID: UUID,
        peersByID: [UUID: [RotorFSTrustedPeer]]
    ) -> RotorFSRuntimeSessionPresentation? {
        guard session.shareID == shareID,
              let peers = peersByID[session.trustID],
              let peer = exactActivePeer(in: peers),
              let fingerprint = normalizedFingerprint(
                session.clientFingerprint),
              fingerprint == peer.fingerprint,
              let transport = RotorFSTransport(
                serviceValue: session.runtimeTransport) else { return nil }
        return RotorFSRuntimeSessionPresentation(
            shareID: session.shareID, trustID: session.trustID,
            clientFingerprint: fingerprint,
            access: RotorFSAccess(wireValue: session.access),
            transport: transport, linkClass: session.linkClass)
    }

    private static func exactActivePeer(
        in peers: [RotorFSTrustedPeer]
    ) -> RotorFSTrustedPeer? {
        guard peers.count == 1, let peer = peers.first,
              peer.state == .active,
              normalizedFingerprint(peer.fingerprint) == peer.fingerprint
        else { return nil }
        return peer
    }

    private static func normalizedFingerprint(_ value: String) -> String? {
        let normalized = value.lowercased()
        guard normalized.utf8.count == 64,
              normalized.unicodeScalars.allSatisfy({ scalar in
                  (scalar.value >= 48 && scalar.value <= 57) ||
                      (scalar.value >= 97 && scalar.value <= 102)
              }) else { return nil }
        return normalized
    }

    private func mapTrustedPeers(
        _ peers: [RotorFSTrustedPeer],
        shares: [RotorFSSharePresentation],
        connections: [RotorFSMountPresentation]
    ) -> [RotorFSTrustedMacPresentation] {
        let sessionsKnown = shares.allSatisfy {
            $0.hasCurrentRuntimeSessionTruth
        }
        return peers.map { peer in
            // Only shares whose session list describes now: a share that
            // carried its sessions forward through a status the Agent could
            // not answer still lists them, and a session that has ended
            // must not name the Mac's route or count towards its sessions.
            // `RotorFSUISnapshot.inboundSessions(from:)` filters by the
            // same rule, so both arrive at one answer.
            let inbound = shares.filter(\.reportsCurrentSessions)
                .flatMap(\.runtimeSessions).filter { $0.trustID == peer.id }
            let outbound = connections.filter {
                peer.state == .active && $0.peerTrustID == peer.id &&
                    $0.isMounted &&
                    $0.state == .running
            }
            let transports = Set(
                inbound.map(\.transport) + outbound.compactMap(\.transport))
                .sorted { $0.rawValue < $1.rawValue }
            // The newest route hint, and its link: one contact, described
            // once, so the moment and the link cannot come from two
            // different routes. Two routes that share the newest moment
            // are settled by link rank, as the route title settles a tie.
            let newestRoute = peer.routeHints.min {
                if $0.authenticatedAt != $1.authenticatedAt {
                    return $0.authenticatedAt > $1.authenticatedAt
                }
                return $0.linkClass.rank < $1.linkClass.rank
            }
            return RotorFSTrustedMacPresentation(
                id: peer.id, displayName: peer.displayName,
                fingerprint: peer.fingerprint,
                state: RotorFSTrustState(peer.state),
                createdAt: peer.createdAt,
                activatedAt: peer.activatedAt,
                revokedAt: peer.revokedAt,
                remoteRevocationAcknowledgedAt:
                    peer.remoteRevocationAcknowledgedAt,
                activeSessionCount: sessionsKnown
                    ? inbound.count + outbound.count : nil,
                sessionTransports: transports,
                sessionInventoryStale: !sessionsKnown,
                hardwareModel: peer.hardwareModel,
                catalog: newestCatalog(for: peer),
                lastAuthenticatedAt: newestRoute?.authenticatedAt,
                lastAuthenticatedLinkClass: newestRoute?.linkClass,
                pendingApproval: peer.pendingApproval)
        }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// The catalog a status reply carries is the Agent's cached peer
    /// list, refreshed only when the Agent reloads its presentation; a
    /// background browse persists a newer one without touching that cache,
    /// so every status reply in the seconds after a browse still carries
    /// the catalog from before it. Newest wins, as the runtime-session
    /// mapping already is: an active peer keeps the catalog this Mac
    /// observed later, and status wins whenever it carries a newer one. A
    /// peer that is not active keeps nothing — the Agent clears a revoked
    /// epoch's catalog deliberately.
    private func newestCatalog(
        for peer: RotorFSTrustedPeer
    ) -> RotorFSCatalogPresentation? {
        let reported = peer.catalog.map(RotorFSCatalogPresentation.init)
        guard peer.state == .active,
              let stored = snapshot.trustedMacs.first(where: {
                  $0.id == peer.id
              })?.catalog,
              reported.map({ stored.observedAt > $0.observedAt }) ?? true
        else { return reported }
        return stored
    }

    private func record(_ kind: RotorFSActivityKind, _ message: String) {
        guard activity.first?.kind != kind ||
                activity.first?.message != message else { return }
        activity.insert(RotorFSActivityEvent(kind: kind, message: message), at: 0)
        if activity.count > 100 { activity.removeLast(activity.count - 100) }
    }
}

private extension RotorFSRunState {
    init(_ state: RotorFSServiceRuntimeState) {
        switch state {
        case .starting: self = .starting
        case .running: self = .running
        case .stopping: self = .stopping
        case .stopped: self = .stopped
        case .failed: self = .failed
        }
    }
}

/// A turn the store hands from one caller to the next, in the order they
/// asked for it.
///
/// The turn is handed from one caller to the next rather than released and
/// taken again: a caller that finishes while others wait leaves the turn
/// held and wakes the one that has waited longest with it, so a press made
/// in the moment between the two cannot take the place of a row that has
/// been waiting. A woken waiter therefore owns the turn the instant it runs
/// and does not test the flag again.
///
/// The one thing a waiter must not do is leave with a turn it was given: a
/// cancellation that lands in that moment hands it on to the next waiter
/// instead, since nothing else would ever wake them. A waiter woken by its
/// own cancellation was given nothing and takes nothing away.
@MainActor
final class RotorFSUITurn {
    private var held = false
    /// Each waiter is resumed with whether the turn came with it: true from
    /// the caller that handed it over, false from the waiter's own
    /// cancellation.
    private var waiters: [(
        ticket: UUID, continuation: CheckedContinuation<Bool, Never>
    )] = []

    /// How many callers wait for the turn now.
    var waiting: Int { waiters.count }

    /// Waits until the turn is this caller's, and returns holding it; a
    /// caller cancelled while it waits throws and holds nothing.
    func take() async throws {
        while true {
            try Task.checkCancellation()
            guard held else {
                held = true
                return
            }
            let ticket = UUID()
            let handed = await withTaskCancellationHandler {
                await withCheckedContinuation {
                    (continuation: CheckedContinuation<Bool, Never>) in
                    // A cancellation that arrived before the waiter was
                    // recorded has nothing to resume it, so it is
                    // answered here; the main actor orders the two.
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                    } else {
                        waiters.append((ticket, continuation))
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeCancelled(ticket)
                }
            }
            if Task.isCancelled {
                if handed { handOn() }
                throw CancellationError()
            }
            if handed { return }
        }
    }

    /// Hands the turn to the caller that has waited longest, and gives it
    /// up when none is waiting.
    func handOn() {
        guard !waiters.isEmpty else {
            held = false
            return
        }
        waiters.removeFirst().continuation.resume(returning: true)
    }

    /// Wakes one waiter that was cancelled; it throws its own cancellation
    /// rather than taking the turn.
    private func resumeCancelled(_ ticket: UUID) {
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket })
        else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

// MARK: - The Folder and Mac menus

/// What a click in the Connections view selects: a folder this Mac shares, a
/// folder on another Mac, or a Mac.
enum RotorFSMapSelection: Hashable, Sendable {
    case share(UUID)
    case folder(trustID: UUID, shareID: UUID)
    case mac(String)
}

/// A command in the Folder or the Mac menu. Every one of them is also on
/// the row or the card it acts on: the menus are the same verbs for a
/// selection, where the menu bar is where a Mac user looks for them and
/// where a shortcut can live.
enum RotorFSMapCommand: String, CaseIterable, Identifiable, Sendable {
    case connect, useFasterLink, showInFinder, copyPath, changeAccess
    case toggleSharing, forgetConnection, removeShare
    case pair, connectAll, copyPairingCode, unpair

    var id: String { rawValue }

    static let folderMenu: [[Self]] = [
        [.connect, .useFasterLink, .showInFinder, .copyPath],
        [.changeAccess, .toggleSharing],
        [.forgetConnection, .removeShare],
    ]
    static let macMenu: [[Self]] = [
        [.pair, .connectAll, .copyPairingCode], [.unpair],
    ]
}

extension RotorFSUIStore {
    /// The share the selection names, while it is still one of this Mac's
    /// and the checklist is not up. The checklist takes the place of the
    /// shared folders, and a menu command must not act on a row it
    /// replaced. The commands stay live for the moment the card is still
    /// checking, when the list is about to be drawn.
    var selectedShare: RotorFSSharePresentation? {
        guard case .share(let id) = selection,
              setupChecklist.mode != .checklist else { return nil }
        return snapshot.shares.first { $0.id == id }
    }

    /// The other Mac's folder the selection names, with the card it is on.
    var selectedFolder: (row: RotorFSMacFolderRow, card: RotorFSMacCardPresentation)? {
        guard case .folder(let trustID, let shareID) = selection else {
            return nil
        }
        for card in macCards {
            if let row = card.folders.first(where: {
                $0.trustID == trustID && $0.shareID == shareID
            }) { return (row, card) }
        }
        return nil
    }

    /// The Mac the selection names: its own card, or the card of the
    /// folder that is selected, so the Mac menu acts on a folder's Mac too.
    var selectedMac: RotorFSMacCardPresentation? {
        if case .mac(let id) = selection {
            return macCards.first { $0.id == id }
        }
        return selectedFolder?.card
    }

    /// As on a folder row: nothing acts while the window is asking, the
    /// service is away or the inventory has no current truth.
    private var folderCommandsHeld: Bool {
        isPerformingServiceAction || !snapshot.serviceAvailable ||
            !snapshot.mountInventoryState.hasCurrentTruth ||
            windowModalActionReason != nil
    }

    private var shareCommandsHeld: Bool {
        isPerformingServiceAction || !snapshot.serviceAvailable ||
            !snapshot.shareInventoryState.hasCurrentTruth ||
            windowModalActionReason != nil
    }

    /// The command's title for the selection as it stands: Connect is
    /// Reconnect on a folder that offers that, and the sharing command
    /// names the way the switch would go.
    func title(of command: RotorFSMapCommand) -> String {
        switch command {
        case .connect:
            return selectedFolder?.row.offersReconnect == true
                ? "Reconnect" : "Connect"
        case .useFasterLink: return "Use Faster Link"
        case .showInFinder: return "Show in Finder"
        case .copyPath: return "Copy Path"
        case .changeAccess: return "Change Access…"
        case .toggleSharing:
            return selectedShare?.switchIsOn == false
                ? "Start Sharing" : "Stop Sharing"
        case .forgetConnection: return "Forget Connection…"
        case .removeShare: return "Remove Share…"
        case .pair: return "Pair…"
        case .connectAll: return "Connect All"
        case .copyPairingCode: return "Copy Pairing Code"
        case .unpair: return "Unpair…"
        }
    }

    /// Whether the command can act on the selection now, by the rule the
    /// row or the card applies to its own copy of it.
    func isEnabled(_ command: RotorFSMapCommand) -> Bool {
        let folder = selectedFolder?.row
        let share = selectedShare
        switch command {
        case .connect:
            guard let folder, folderConnectDisabledReason == nil else {
                return false
            }
            return folder.offersConnect || folder.offersReconnect
        case .useFasterLink:
            return folder?.offersUpgrade == true &&
                windowModalActionReason == nil
        case .showInFinder:
            return folder?.canReveal == true || share?.canOpenInFinder == true
        case .copyPath:
            return folder?.mountPath != nil || share != nil
        case .changeAccess, .removeShare:
            guard let share else { return false }
            return !shareCommandsHeld && !share.state.isTransitioning
        case .toggleSharing:
            guard let share else { return false }
            return !shareCommandsHeld && !share.state.isTransitioning
        case .forgetConnection:
            guard let folder, folder.mount != nil else { return false }
            return folder.canForget && !folderCommandsHeld &&
                !folder.connectionState.isTransitioning
        case .pair:
            guard let mac = selectedMac else { return false }
            // The card's own three cases: a Mac just found, a Mac asking
            // to pair with this one, and a pairing this Mac began and can
            // take up again.
            if mac.offersTrustRequest {
                return windowModalActionReason == nil &&
                    pendingTrustRequests.contains { $0.trustID == mac.trustID }
            }
            guard mac.kind == .discovered || mac.offersTrustResume else {
                return false
            }
            return connectDisabledReason(for: mac) == nil
        case .connectAll:
            guard let mac = selectedMac else { return false }
            return RotorFSMacCard.offersConnectAll(mac) &&
                folderConnectDisabledReason == nil
        case .copyPairingCode:
            return selectedMac?.pairingCode != nil
        case .unpair:
            guard let mac = selectedMac, mac.kind == .trusted,
                  let trusted = snapshot.trustedMacs.first(where: {
                      $0.id == mac.trustID
                  }) else { return false }
            return trusted.canRemoveTrust && !isPerformingServiceAction &&
                snapshot.trustInventoryState.hasCurrentTruth &&
                windowModalActionReason == nil
        }
    }

    /// Runs the command on the selection, through the verb the row or the
    /// card uses, so a menu and a button cannot do different things.
    func perform(_ command: RotorFSMapCommand) {
        guard isEnabled(command) else { return }
        let folder = selectedFolder
        let share = selectedShare
        switch command {
        case .connect:
            guard let folder else { return }
            if folder.row.offersReconnect {
                reconnect(folder.row, of: folder.card)
            } else {
                connect(folder.row, of: folder.card)
            }
        case .useFasterLink:
            if let folder { upgrade(folder.row, of: folder.card) }
        case .showInFinder:
            if let folder { showInFinder(folder.row) } else if let share {
                reveal(share)
            }
        case .copyPath:
            if let path = folder?.row.mountPath ?? share?.path {
                RotorFSPasteboard.copy(path)
            }
        case .changeAccess:
            if let share { beginAccessChange(share) }
        case .toggleSharing:
            guard let share else { return }
            if share.switchIsOn, snapshot.use(of: share) != .none {
                beginStopShare(share)
            } else {
                Task {
                    if share.switchIsOn {
                        await stopShare(share)
                    } else {
                        await startShare(share)
                    }
                }
            }
        case .forgetConnection:
            if let mount = folder?.row.mount { beginForgetConnection(mount) }
        case .removeShare:
            if let share { beginRemoveShare(share) }
        case .pair:
            if selectedMac?.offersTrustRequest == true,
               let request = pendingTrustRequests.first(where: {
                   $0.trustID == selectedMac?.trustID
               }) {
                showTrustRequest(request)
            } else if let peer = snapshot.physicalPeers.first(where: {
                $0.id == selectedMac?.discoveryID
            }) { beginPairing(with: peer) }
        case .connectAll:
            guard let mac = selectedMac else { return }
            for row in mac.folders where row.offersConnect {
                connect(row, of: mac)
            }
        case .copyPairingCode:
            if let code = selectedMac?.pairingCode {
                RotorFSPasteboard.copy(RotorFSPairingCode.display(code))
            }
        case .unpair:
            if let trusted = snapshot.trustedMacs.first(where: {
                $0.id == selectedMac?.trustID
            }) { beginTrustRevocation(trusted) }
        }
    }
}
