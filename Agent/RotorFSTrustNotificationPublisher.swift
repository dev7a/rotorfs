import AppKit
import Foundation
import OSLog
@preconcurrency import UserNotifications

struct RotorFSTrustNotificationResult: Sendable {
    let success: Bool
    let message: String?
    /// True when the notification was withheld because the Notifications
    /// preference is off: a success that posted nothing.
    let suppressed: Bool

    init(success: Bool, message: String?, suppressed: Bool = false) {
        self.success = success
        self.message = message
        self.suppressed = suppressed
    }

}

struct RotorFSTrustNotificationDescriptor: Equatable, Sendable {
    let identifier: String
    let title: String
    /// "Pairing code 7K2 · F9Q", or `nil` when the code cannot be derived.
    let subtitle: String?
    let body: String
}

struct RotorFSConnectionInterruptionNotificationDescriptor:
    Equatable, Sendable
{
    let identifier: String
    let title: String
    /// “Projects” from Office Mac: the folder and the Mac it comes from.
    let subtitle: String?
    let body: String
    /// The Mac's thread, so the banners for every folder one pulled cable
    /// interrupted stack as one group in Notification Center.
    let threadIdentifier: String?
}

/// What an interrupted connection is, in the words a banner can use: the
/// folder, the Mac it comes from, and the trust that Mac was reached
/// through. The event itself carries only identifiers, so the Agent reads
/// these off the saved connection where the event lands and hands them to
/// the banner beside the trust and the access.
///
/// The trust is what groups one Mac's banners rather than its name: a
/// cable pulled between two Macs interrupts every folder from the other
/// one at once, and a name can be shared by two Macs or change between
/// one interruption and the next, while the trust stays the Mac's own.
struct RotorFSConnectionInterruptionSubject: Equatable, Sendable {
    let folderName: String
    let macName: String
    let macTrustID: UUID
}

/// The trust an interrupted connection was reached through, as it stands
/// where the banner is written.
///
/// Every verb a stranded folder could offer needs an active trust, so a
/// banner posted while the epoch is gone must name none: the Agent
/// refuses Connect and Reconnect alike there, and the volume's way back
/// is the trust on the other Mac's card. It is read at the publication
/// and never again — a banner already delivered is not rewritten by a
/// revocation that follows it — so this answers the other order, where
/// the revocation is what ended the session it interrupted.
enum RotorFSConnectionInterruptionTrust: Equatable, Sendable {
    /// The epoch is active, or RotorFS could not read the trust at all.
    /// A trust status RotorFS could not read is not a trust that was
    /// removed, and keeps the sentences every other interruption has.
    case standing
    /// Revoked or being revoked. The Mac is named because the press that
    /// restores it is on that Mac's card rather than on the folder's row.
    case removed(peerName: String)
}

/// A volume a replacement Agent found still mounted from the Agent before
/// it, as the one notice for that restart lists it.
struct RotorFSConnectionRestartAdoption: Sendable {
    let interruption: RotorFSConnectionInterruption
    let access: RotorFSWireAccess
    let trust: RotorFSConnectionInterruptionTrust
    let subject: RotorFSConnectionInterruptionSubject
}

/// The last authorization macOS reported for this process's notifications,
/// so a status reply can carry it. `getNotificationSettings` answers
/// asynchronously and the XPC status verb replies at once, so the value is
/// remembered between calls rather than fetched inside one.
final class RotorFSNotificationAuthorizationCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    /// The wire values the App reads. `.ephemeral` is an App Clip status
    /// a Mac app cannot hold, and a status added after this build has no
    /// name here; neither is guessed at, and the App only acts on
    /// `denied`.
    static func value(for status: UNAuthorizationStatus) -> String? {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .notDetermined: return "notDetermined"
        case .provisional: return "provisional"
        case .ephemeral: return nil
        @unknown default: return nil
        }
    }

    func record(_ status: UNAuthorizationStatus) {
        let value = Self.value(for: status)
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// What has become of each announced trust request: when it stopped
/// awaiting an answer, and when a publication for it last began. Both are
/// kept just long enough to catch a banner that was still in flight when
/// one of them happened.
///
/// Taking a banner back is instant, but posting one is not: a publication
/// that has validated the request against the peer file is still one
/// `getNotificationSettings` and one `add` away from a notification
/// existing, and a removal that runs inside that window finds nothing to
/// remove. The `add` then delivers a banner for a question nobody is being
/// asked any more, and the one report the responder makes of that ending
/// has already been spent. So every ending is written down here before it
/// is acted on, and every trust publication reads this once the center has
/// accepted its request, where the removal has something to remove at
/// last.
///
/// The moment is what makes the answer, not the identifier alone: a Mac
/// whose request was withdrawn can ask again a second later, and a banner
/// for that second request must not be taken back for the answer somebody
/// gave the first. A publication is stamped by its caller before the peer
/// file is read, so an ending stamped at or after that is one the
/// publication could not have known, and an earlier one belongs to a
/// request this publication already supersedes. The second request's own
/// publication is written down here for the same reason read from the
/// other end: a banner posted under an identifier replaces whatever stood
/// under it, so once a later publication has begun the banner there is no
/// longer the earlier one's to take back, however late its `add` lands.
///
/// What is remembered is bounded twice, in each of the two records. An
/// entry older than the window covers no publication — the round trip it
/// exists for is milliseconds long — and goes at the next read or write;
/// past the cap the oldest go first, so a Mac a hundred peers ask for
/// trust cannot grow this without bound. The clock is the monotonic uptime
/// one, so a date correction cannot make a moment look older or newer than
/// it is.
final class RotorFSAnnouncedTrustRequests: @unchecked Sendable {
    /// Far longer than the notification-center round trip this covers, and
    /// short enough that nothing accumulates.
    static let memoryNanoseconds: UInt64 = 60_000_000_000
    /// More requests than any Mac has publications in flight.
    static let capacity = 32

    /// One identifier and the moment the thing this record is about
    /// happened to it.
    private struct Moment {
        let identifier: String
        let uptimeNanoseconds: UInt64
    }

    private let lock = NSLock()
    private var endings: [Moment] = []
    private var publications: [Moment] = []

    /// A request that has stopped awaiting an answer. One identifier keeps
    /// one ending — the latest — because that is the only one a
    /// publication can still be racing.
    func recordEnded(
        identifier: String,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        lock.withLock { Self.record(identifier, in: &endings, now: now) }
    }

    /// A publication that has begun for this identifier, written down
    /// before it posts anything. One identifier keeps the latest, which is
    /// the only one whose banner can be standing.
    func recordPublicationBegan(
        identifier: String,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        lock.withLock { Self.record(identifier, in: &publications, now: now) }
    }

    /// Whether the request this identifier names ended after the
    /// publication that is asking was stamped — the one case where a
    /// banner has just been delivered for a question that is over.
    func hasEndedSince(
        identifier: String, publicationBegan: UInt64,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        lock.withLock {
            Self.moment(for: identifier, in: &endings, now: now)
                .map { $0 >= publicationBegan } ?? false
        }
    }

    /// Whether the banner a publication stamped at `publicationBegan` has
    /// just delivered is one to take back: the request ended after that
    /// publication began, and no publication began after that ending. Two
    /// publications of one request whose completions land out of order
    /// both answer yes — the older one's late `add` recreates the banner
    /// the newer one already removed, and it is that older completion that
    /// takes it back again — while a publication that began after the
    /// ending is a new request's, whose banner stands.
    func bannerBelongsToEndedRequest(
        identifier: String, publicationBegan: UInt64,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        lock.withLock {
            guard let ended = Self.moment(for: identifier, in: &endings, now: now),
                  ended >= publicationBegan else { return false }
            guard let latest = Self.moment(
                for: identifier, in: &publications, now: now) else { return true }
            return latest <= ended
        }
    }

    /// Whether a publication for this identifier began after the one that
    /// is asking. The banner under an identifier is whatever the last
    /// publication put there, so this is the question of whether the
    /// banner standing now belongs to the publication asking about it.
    func laterPublicationBegan(
        identifier: String, after publicationBegan: UInt64,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        lock.withLock {
            Self.moment(for: identifier, in: &publications, now: now)
                .map { $0 > publicationBegan } ?? false
        }
    }

    private static func record(
        _ identifier: String, in moments: inout [Moment], now: UInt64
    ) {
        moments.removeAll {
            $0.identifier == identifier ||
                Self.hasExpired($0.uptimeNanoseconds, now: now)
        }
        moments.append(Moment(
            identifier: identifier, uptimeNanoseconds: now))
        if moments.count > Self.capacity {
            moments.removeFirst(moments.count - Self.capacity)
        }
    }

    private static func moment(
        for identifier: String, in moments: inout [Moment], now: UInt64
    ) -> UInt64? {
        moments.removeAll { Self.hasExpired($0.uptimeNanoseconds, now: now) }
        return moments.first {
            $0.identifier == identifier
        }?.uptimeNanoseconds
    }

    private static func hasExpired(
        _ uptimeNanoseconds: UInt64, now: UInt64
    ) -> Bool {
        now >= uptimeNanoseconds &&
            now - uptimeNanoseconds >= memoryNanoseconds
    }
}


final class RotorFSTrustNotificationPublisher: NSObject,
    @unchecked Sendable, UNUserNotificationCenterDelegate
{
    static let trustRequestCategory = "trust-request"
    static let interruptionCategory = "connection-interruption"
    static let disabledMessage = "RotorFS notifications are disabled."

    private let centerProvider: () -> UNUserNotificationCenter
    private let centerLock = NSLock()
    private var resolvedCenter: UNUserNotificationCenter?
    private let notificationsEnabled: @Sendable () -> Bool
    private let authorizationCache = RotorFSNotificationAuthorizationCache()
    private let announcedTrustRequests = RotorFSAnnouncedTrustRequests()

    /// The Agent's publisher: the current center, its delegate installed
    /// here so a notification the user activates reaches this process
    /// from launch, and the Notifications preference of the App Group.
    convenience init(
        center: UNUserNotificationCenter = .current(),
        notificationsEnabled: @escaping @Sendable () -> Bool = {
            RotorFSNotificationPreference.isEnabled()
        }
    ) {
        self.init(
            centerProvider: { center },
            notificationsEnabled: notificationsEnabled)
        _ = self.center
    }

    /// The center is resolved on first use, so a publisher whose every
    /// notification is suppressed never asks for one; a test outside a
    /// bundle, where `UNUserNotificationCenter.current()` traps, relies on
    /// that.
    init(
        centerProvider: @escaping () -> UNUserNotificationCenter,
        notificationsEnabled: @escaping @Sendable () -> Bool
    ) {
        self.centerProvider = centerProvider
        self.notificationsEnabled = notificationsEnabled
        super.init()
    }

    private var center: UNUserNotificationCenter {
        centerLock.lock()
        defer { centerLock.unlock() }
        if let resolvedCenter { return resolvedCenter }
        let center = centerProvider()
        center.delegate = self
        // A category for each kind, so a banner shown with previews
        // hidden says what it is rather than "Notification".
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.trustRequestCategory, actions: [],
                intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "Pairing request",
                options: []),
            UNNotificationCategory(
                identifier: Self.interruptionCategory, actions: [],
                intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "Connection interrupted",
                options: []),
        ])
        resolvedCenter = center
        return center
    }


    /// What the status reply carries: the last answer macOS gave, and a
    /// fresh ask for the next reply. Reading it starts the refresh rather
    /// than waiting on one, so the status verb never blocks on the
    /// notification center; the App polls, so one interval of lag is
    /// invisible. A publication refreshes it too, from the settings it
    /// already reads.
    var notificationAuthorization: String? {
        center.getNotificationSettings { [authorizationCache] settings in
            authorizationCache.record(settings.authorizationStatus)
        }
        return authorizationCache.value
    }

    /// Asks macOS, on the user's own action in the App — the Settings
    /// switch or This Mac's offer — and answers when the user does.
    ///
    /// The answer the user just gave is the one the next status reply must
    /// carry. `notificationAuthorization` hands back what the cache holds
    /// and asks for the refresh the call after it will read, so a reply
    /// sent before the cache is written would still say `notDetermined`,
    /// and the App's offer to turn notifications on would stand for
    /// another poll after the user had allowed them. So every outcome —
    /// granted, refused, or failed — records the settings first and
    /// completes inside that answer.
    func requestAuthorization(
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) {
        let center = self.center
        let authorizationCache = self.authorizationCache
        let finish: @Sendable (RotorFSTrustNotificationResult) -> Void = {
            result in
            center.getNotificationSettings { settings in
                authorizationCache.record(settings.authorizationStatus)
                completion(result)
            }
        }
        center.requestAuthorization(options: [.alert, .sound]) {
            granted, error in
            if let error {
                RotorFSLog.agent.error(
                    "Trust notification authorization failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
                finish(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS could not request notification authorization: \(error.localizedDescription)"))
                return
            }
            guard granted else {
                RotorFSLog.agent.notice("Trust notification authorization was not granted")
                finish(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS notification authorization was not granted."))
                return
            }
            RotorFSLog.agent.notice("Trust notification authorization is active")
            finish(RotorFSTrustNotificationResult(
                success: true,
                message: "RotorFS trust notifications are authorized."))
        }
    }

    /// `publicationBegan` is the caller's, taken before it proved the
    /// request still awaits an answer: an ending recorded between that
    /// proof and this call would otherwise be older than the publication
    /// it belongs to, and the banner would stand for a question already
    /// answered.
    func publish(
        peer: RotorFSTrustedPeer, localFingerprint: String?,
        publicationBegan: UInt64,
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) {
        let descriptor = Self.descriptor(
            for: peer, localFingerprint: localFingerprint)
        announcedTrustRequests.recordPublicationBegan(
            identifier: descriptor.identifier, now: publicationBegan)
        publish(
            descriptor: descriptor, operation: "trust"
        ) { [weak self] result in
            // The window the removal cannot close from its own end: the
            // request was answered, withdrawn or swept while this
            // publication was between that proof and the center accepting
            // it, so the one removal it got ran over a notification that
            // did not exist yet. It exists now, and the ending was written
            // down before that removal, so this is where the banner goes.
            // A publication that posted nothing — suppressed, refused,
            // failed — has nothing to take back and never touches the
            // center here, and neither does one whose ending a newer
            // request has already overtaken. Two publications of the one
            // ended request both take the banner back, in whichever order
            // the center answers them: the completion that lands last is
            // the one whose `add` recreated it.
            if result.success, !result.suppressed, let self,
               self.announcedTrustRequests.bannerBelongsToEndedRequest(
                   identifier: descriptor.identifier,
                   publicationBegan: publicationBegan) {
                self.removeTrustRequestNotification(
                    identifier: descriptor.identifier,
                    reason: "the request ended while the banner was being published")
            }
            completion(result)
        }
    }

    /// The banner for a request that has ended — answered, refused,
    /// withdrawn, or expired — is a question with nothing behind it, and
    /// Notification Center keeps one until it is taken back, so it leaves
    /// with the request. The identifier is the trust's own, which is what
    /// the trust descriptor posts under.
    ///
    /// A banner still deferred at the arrival is not cancelled here; the
    /// look that would post it validates the request against the peer file
    /// first, and a request that has ended posts nothing there. A
    /// publication already in flight is not reached by this removal either
    /// — the center has not accepted its request yet, so there is nothing
    /// under the identifier to take back — which is why the ending is
    /// written down before the removal runs: the publication reads it when
    /// its `add` lands and takes its own banner back there.
    func removeTrustRequestNotification(trustID: UUID) {
        let identifier = trustID.uuidString.lowercased()
        announcedTrustRequests.recordEnded(identifier: identifier)
        removeTrustRequestNotification(
            identifier: identifier,
            reason: "the request is no longer awaiting an answer")
    }

    /// Both lists are cleared: the banner the reader can still see in the
    /// list, and one the center has accepted but not yet shown. The reason
    /// is logged rather than guessed at afterwards, because the two roads
    /// here are worth telling apart — the ending the responder reported,
    /// and the banner a publication took back once its own `add` landed.
    private func removeTrustRequestNotification(
        identifier: String, reason: String
    ) {
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(
            withIdentifiers: [identifier])
        RotorFSLog.agent.notice(
            "Removed the trust request notification \(identifier, privacy: .private): \(reason, privacy: .public)")
    }

    func publish(
        interruption: RotorFSConnectionInterruption,
        access: RotorFSWireAccess,
        trust: RotorFSConnectionInterruptionTrust,
        subject: RotorFSConnectionInterruptionSubject,
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) {
        let descriptor = Self.descriptor(
            for: interruption, access: access, trust: trust,
            subject: subject)
        publish(
            descriptor: descriptor,
            operation: "connection interruption",
            completion: completion)
    }

    /// One notice for the volumes a restart found still mounted, whatever
    /// their number: a restart is one event. A volume whose reading came
    /// back otherwise, gone or unreadable, is the rare race between the
    /// inventory and the reading, and keeps its own notice. `completion`
    /// answers for the restart notice alone, and is not called when no
    /// volume was still mounted.
    func publish(
        restartAdoptions adoptions: [RotorFSConnectionRestartAdoption],
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) {
        for adoption in adoptions
        where adoption.interruption.mountOutcome != .exactPresent {
            publish(
                interruption: adoption.interruption, access: adoption.access,
                trust: adoption.trust, subject: adoption.subject) { _ in }
        }
        guard let descriptor = Self.restartDescriptor(for: adoptions)
        else { return }
        publish(
            descriptor: descriptor,
            operation: "connection restart",
            completion: completion)
    }


    private func publish<Descriptor>(
        descriptor: Descriptor, operation: String,
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) where Descriptor: RotorFSNotificationDescriptor {
        // The preference is read at each publication, so a switch flipped
        // in Settings applies to the next notification without an Agent
        // restart. Suppression is a success: the event was handled, and
        // the row's own warning still carries it.
        guard notificationsEnabled() else {
            RotorFSLog.agent.notice(
                "Suppressed \(operation, privacy: .public) notification \(descriptor.identifier, privacy: .private): notifications are disabled")
            completion(RotorFSTrustNotificationResult(
                success: true, message: Self.disabledMessage,
                suppressed: true))
            return
        }
        center.getNotificationSettings { [weak self] settings in
            guard let self else {
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "The RotorFS notification publisher stopped."))
                return
            }
            // The publication already has the answer the status reply
            // reports, so it is recorded here rather than asked again.
            self.authorizationCache.record(settings.authorizationStatus)
            switch settings.authorizationStatus {
            case .authorized:
                self.add(
                    descriptor: descriptor, operation: operation,
                    completion: completion)
            case .notDetermined:
                RotorFSLog.agent.notice(
                    "Notification was not published because authorization was not requested")
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS notification authorization has not been requested."))
            case .denied:
                RotorFSLog.agent.notice(
                    "Notification was not published because authorization is denied")
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS notification authorization is denied."))
            case .provisional, .ephemeral:
                RotorFSLog.agent.notice(
                    "Notification was not published because normal alert authorization is not active")
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS does not have normal alert notification authorization."))
            @unknown default:
                RotorFSLog.agent.error(
                    "Notification was not published because authorization status is unknown")
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS received an unknown notification authorization status."))
            }
        }
    }

    /// macOS shows the app name above the title, so the title names the
    /// Mac. The subtitle carries the pairing code both Macs show, so the
    /// reader can match the notification to the other screen; it is absent
    /// when this Mac's fingerprint is unavailable or either is not canonical.
    ///
    /// A banner cannot carry Trust and Don't Trust — the decision needs
    /// the code beside the two fingerprints — so it says where the answer
    /// is given rather than pretending to take one.
    static func descriptor(
        for peer: RotorFSTrustedPeer, localFingerprint: String?
    ) -> RotorFSTrustNotificationDescriptor {
        let pairingCode = localFingerprint.flatMap {
            RotorFSPairingCode.derive($0, peer.fingerprint)
        }
        return RotorFSTrustNotificationDescriptor(
            identifier: peer.id.uuidString.lowercased(),
            title: "\(peer.displayName) Wants to Pair with This Mac",
            subtitle: pairingCode.map {
                "Pairing code \(RotorFSPairingCode.display($0))"
            },
            body: "Open RotorFS to compare the code and decide.")
    }

    /// RotorFS never unmounts a volume, so the notification reports what
    /// became of the volume rather than what RotorFS did to it. The event
    /// carries only identifiers, so the folder and the Mac come from the
    /// subject the Agent read off the saved connection: the subtitle names
    /// both, and the thread is the Mac's, so the banners for every folder
    /// one pulled cable interrupted stack as one group rather than as a
    /// column of look-alikes. This is the surface a person sees first when
    /// the cable is pulled with the window closed, so it sends them where
    /// the row's own verb is: a volume still mounted is resumed by Reconnect,
    /// and telling them to eject and connect would open a second volume
    /// instead.
    ///
    /// The body names the Mac as well when that Mac is what ended the
    /// connection — the session heard it close the share session — because
    /// that is news the reader acts on at the other Mac rather than at the
    /// cable. Every other cause keeps the plain sentence: a link that
    /// stopped answering or a session that ended without a report has no
    /// one to name.
    ///
    /// A trust that is gone takes every one of those verbs with it, and
    /// the row says so too: what follows the eject is then the trust,
    /// named with the Mac whose card carries it. Only the sentences that
    /// name a press change — the one outcome that names none, a volume
    /// RotorFS could not prove either way, sends the reader to the row,
    /// which carries the whole answer whatever the trust is doing.
    static func descriptor(
        for interruption: RotorFSConnectionInterruption,
        access: RotorFSWireAccess,
        trust: RotorFSConnectionInterruptionTrust,
        subject: RotorFSConnectionInterruptionSubject
    ) -> RotorFSConnectionInterruptionNotificationDescriptor {
        let writeWarning = (interruption.sessionAccess ?? access) == .readWrite
            ? " Some in-progress changes might not have been saved."
            : ""
        let identifier = "connection-interruption." +
            interruption.eventID.uuidString.lowercased()
        let subtitle =
            "\u{201C}\(subject.folderName)\u{201D} from \(subject.macName)"
        let threadIdentifier = "connection-interruption." +
            subject.macTrustID.uuidString.lowercased()
        let serverEnded = interruption.cause == .serverEnded
        let ending = serverEnded
            ? "\(subject.macName) ended the connection"
            : "The connection ended"
        func notice(
            title: String, body: String
        ) -> RotorFSConnectionInterruptionNotificationDescriptor {
            RotorFSConnectionInterruptionNotificationDescriptor(
                identifier: identifier, title: title, subtitle: subtitle,
                body: body + writeWarning,
                threadIdentifier: threadIdentifier)
        }
        switch interruption.mountOutcome {
        case .exactAbsent:
            let wayBack: String
            switch trust {
            case .standing:
                wayBack = "Open RotorFS to connect again."
            case .removed(let peerName):
                wayBack = "Pairing with \(peerName) again makes its folders available."
            }
            // This body opens on the volume rather than on the ending, so
            // a Mac that ended the connection is named in a sentence of
            // its own ahead of it.
            let lead = serverEnded ? "\(ending). " : ""
            return notice(
                title: "Connection Interrupted",
                body: lead + "The volume is no longer mounted. \(wayBack)")
        case .exactPresent:
            // The volume is the reader's to eject in both sentences
            // below, and what comes after it is the difference. With the
            // trust gone there is no Connect to come after it, resumable
            // or not: the readiness answer this banner carries is the
            // durable half alone, which cannot see a revocation, so the
            // trust is read here instead.
            if case .removed(let peerName) = trust {
                return notice(
                    title: "Connection Needs Attention",
                    body: "\(ending) and the volume is still mounted. Eject it in Finder; pairing with \(peerName) again makes its folders available.")
            }
            // A volume this Agent adopted rather than mounted is exact and
            // present and cannot be resumed by anything: the broker
            // directory a resume needs died with the process that mounted
            // it. Naming a press that RotorFS is bound to refuse would
            // send the reader to a button that answers with a refusal.
            guard interruption.resumable else {
                return notice(
                    title: "Connection Needs Attention",
                    body: "\(ending) and the volume is still mounted. Eject it in Finder, then connect again.")
            }
            // Attempts still coming on their own leave the reader nothing
            // to do, so the banner says what RotorFS is doing rather than
            // asking for a press it will make itself.
            if interruption.reconnectsAutomatically {
                return notice(
                    title: "Connection Interrupted",
                    body: "\(ending) and the volume is still mounted. RotorFS keeps trying to reconnect it.")
            }
            return notice(
                title: "Connection Needs Attention",
                body: "\(ending) and the volume is still mounted. Open RotorFS to reconnect it.")
        case .unproved:
            return notice(
                title: "Connection Needs Attention",
                body: "\(ending) and RotorFS could not tell whether the volume is still mounted. Open RotorFS for details.")
        }
    }

    /// The restart notice: the folder and its Mac for one volume, the
    /// count for several. A trust that is gone takes Connect with it, as in
    /// every interruption notice, so the sentence then ends at the eject.
    static func restartDescriptor(
        for adoptions: [RotorFSConnectionRestartAdoption]
    ) -> RotorFSConnectionInterruptionNotificationDescriptor? {
        let mounted = adoptions.filter {
            $0.interruption.mountOutcome == .exactPresent
        }
        guard let first = mounted.first else { return nil }
        let writeWarning = mounted.contains {
            ($0.interruption.sessionAccess ?? $0.access) == .readWrite
        } ? " Some in-progress changes might not have been saved." : ""
        let body: String
        let subtitle: String
        if mounted.count == 1 {
            subtitle =
                "\u{201C}\(first.subject.folderName)\u{201D} from \(first.subject.macName)"
            switch first.trust {
            case .standing:
                body = "RotorFS restarted and the volume is still mounted. Eject it in Finder, then connect again."
            case .removed(let peerName):
                body = "RotorFS restarted and the volume is still mounted. Eject it in Finder; pairing with \(peerName) again makes its folders available."
            }
        } else {
            subtitle = "\(mounted.count) folders"
            let trustRemoved = mounted.contains {
                if case .removed = $0.trust { return true }
                return false
            }
            body = trustRemoved
                ? "RotorFS restarted and the volumes are still mounted. Eject them in Finder."
                : "RotorFS restarted and the volumes are still mounted. Eject them in Finder, then connect again."
        }
        return RotorFSConnectionInterruptionNotificationDescriptor(
            identifier: "connection-interruption.restart." +
                first.interruption.eventID.uuidString.lowercased(),
            title: "Connection Needs Attention", subtitle: subtitle,
            body: body + writeWarning,
            threadIdentifier: "connection-interruption.restart")
    }

    private func add<Descriptor>(
        descriptor: Descriptor, operation: String,
        completion: @escaping @Sendable (RotorFSTrustNotificationResult) -> Void
    ) where Descriptor: RotorFSNotificationDescriptor {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = descriptor.categoryIdentifier
        content.title = descriptor.title
        if let subtitle = descriptor.subtitle {
            content.subtitle = subtitle
        }
        if let threadIdentifier = descriptor.threadIdentifier {
            content.threadIdentifier = threadIdentifier
        }
        content.body = RotorFSReportCode.display(descriptor.body)
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: descriptor.identifier, content: content,
            trigger: nil)
        center.add(request) { error in
            if let error {
                RotorFSLog.agent.error(
                    "Could not publish \(operation, privacy: .public) notification \(descriptor.identifier, privacy: .private): \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
                completion(RotorFSTrustNotificationResult(
                    success: false,
                    message: "RotorFS could not publish the notification: \(error.localizedDescription)"))
                return
            }
            RotorFSLog.agent.notice(
                "Published \(operation, privacy: .public) notification \(descriptor.identifier, privacy: .private)")
            completion(RotorFSTrustNotificationResult(
                success: true,
                message: "RotorFS published the notification."))
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping
            (UNNotificationPresentationOptions) -> Void
    ) {
        _ = center
        _ = notification
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        _ = center
        _ = response
        // The installed app, by its place rather than its bundle
        // identifier: Launch Services answers the identifier with whichever
        // copy it prefers, and a copy anywhere else, such as one on a
        // mounted disk image, refuses to start.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: rotorFSInstalledApplicationPath,
                    isDirectory: true),
            configuration: configuration) { _, error in
                if let error {
                    RotorFSLog.agent.error(
                        "Opening RotorFS for a notification failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
                }
            }
        completionHandler()
    }
}

private protocol RotorFSNotificationDescriptor: Sendable {
    var identifier: String { get }
    var categoryIdentifier: String { get }
    var title: String { get }
    var subtitle: String? { get }
    var body: String { get }
    /// The group Notification Center stacks the banner in, or `nil` for
    /// the app's one default group.
    var threadIdentifier: String? { get }
}

extension RotorFSTrustNotificationDescriptor: RotorFSNotificationDescriptor {
    var categoryIdentifier: String {
        RotorFSTrustNotificationPublisher.trustRequestCategory
    }
    /// A trust request is a question of its own, so its banner stays in
    /// the app's default group.
    var threadIdentifier: String? { nil }
}
extension RotorFSConnectionInterruptionNotificationDescriptor:
    RotorFSNotificationDescriptor
{
    var categoryIdentifier: String {
        RotorFSTrustNotificationPublisher.interruptionCategory
    }
}

/// When RotorFS is running on this Mac it announces an arriving trust
/// request itself: the window raises the decision sheet, and the menu bar
/// wears the shield badge and offers `Trust…` until somebody answers.
/// The banner is the channel for the Mac whose RotorFS is not running, so
/// the Agent has to know whether one is there, and the app's own poll is
/// the answer — a `reload` every five seconds, and the `status` a Finder
/// eject or mount makes it read. This is when the last one landed, on the
/// monotonic uptime clock rather than the wall clock, so a date correction
/// cannot silence a banner; uptime standing still over sleep is the
/// behaviour this wants, since an app that is still there polls again
/// within five seconds of the wake.
final class RotorFSAppPollRecord: @unchecked Sendable {
    /// Three of the app's five-second polls. One poll that arrives late —
    /// a refresh sitting through the discovery scan, which holds the link
    /// for over a second — must not cost the reader a second announcement
    /// of the same trust, and an app that has quit is silent for at most
    /// fifteen seconds before its banners come back.
    static let appPollWindowNanoseconds: UInt64 = 15_000_000_000

    /// One poll: when it landed, and which process made it. The process is
    /// kept because leaving a banner to the app is a bet that the app is
    /// still there to announce the arrival, and the cheapest way to settle
    /// that bet is to ask whether the process that polled is still
    /// running. Both looks below settle it that way.
    struct Poll: Equatable, Sendable {
        let processIdentifier: pid_t
        let uptimeNanoseconds: UInt64
    }

    private let lock = NSLock()
    private var lastPollValue: Poll?

    /// A poll from a client whose signature is the app's, at the moment the
    /// Agent answered it.
    func record(
        processIdentifier: pid_t,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        lock.withLock {
            lastPollValue = Poll(
                processIdentifier: processIdentifier,
                uptimeNanoseconds: now)
        }
    }

    /// The time and the process of the last poll together, under one lock:
    /// a banner decides on both, and must not read the time of one poll
    /// beside the process of another.
    var lastPoll: Poll? {
        lock.withLock { lastPollValue }
    }

    /// What the Agent does with the banner for a trust request that has
    /// just arrived. The decision is the app's last poll read against the
    /// moment the request was proved, and there are two answers, neither
    /// of them the end of the banner: it is the channel now, or it is the
    /// app's to claim for one window.
    enum TrustNotificationChannel: Equatable, Sendable {
        /// Nothing here is going to ask the person: no poll at all, none
        /// inside the window, or one whose process has already quit. No
        /// RotorFS is running to open its window onto the decision sheet,
        /// so the banner is the channel and it goes out now.
        case publishes
        /// A poll inside the window from a process that is still running.
        /// RotorFS is there, and either the reply to that poll carried the
        /// request or its next poll will, so the banner is neither posted
        /// nor dropped: a reader who quits before the next poll would
        /// otherwise hear about the request from nothing at all until a
        /// later launch, by which time it has expired. That the poll's own
        /// reply carried the request is not enough to end the banner here,
        /// because the stamp goes down before the reply is delivered: an
        /// app that exits or lets its connection go in between never
        /// receives it. The look one window later is what settles both.
        case deferred
    }

    /// The channel for a request proved at `trustRequestedAt`, which is
    /// the same monotonic uptime clock the polls are stamped on. The Agent
    /// reads that moment where the request became answerable rather than
    /// where this decision runs, so a poll answered in between — with a
    /// reply that carried the request — counts as an app that is there
    /// rather than as one that has stopped polling.
    ///
    /// The whole question here is whether anything is around to ask the
    /// person: a poll inside the window from a process that is still
    /// running is that, and everything else — no poll, a poll older than
    /// the window, a poll whose process is gone — is a Mac where the
    /// banner is the only channel. Liveness is asked as a closure so the
    /// rule can be exercised without a process to kill.
    static func trustNotificationChannel(
        lastPoll: Poll?, trustRequestedAt: UInt64,
        window: UInt64 = appPollWindowNanoseconds,
        isProcessRunning: (pid_t) -> Bool
    ) -> TrustNotificationChannel {
        guard let lastPoll else { return .publishes }
        if lastPoll.uptimeNanoseconds < trustRequestedAt,
           trustRequestedAt - lastPoll.uptimeNanoseconds >= window {
            return .publishes
        }
        guard isProcessRunning(lastPoll.processIdentifier) else {
            return .publishes
        }
        return .deferred
    }

    /// Whether the look a deferred banner scheduled publishes it after
    /// all. One case withholds it: a poll stamped at or after the request
    /// was proved, from a process that is still running now. Such an app
    /// was answered with a reply that carried the request and is alive a
    /// whole window later to have read it, or has polled again since and
    /// carries the request in that status — either way the sheet and the
    /// badge have the question.
    ///
    /// Everything else publishes. A poll older than the arrival is an app
    /// that stopped polling — it quit, or it is no longer answering — and
    /// so is a later poll whose process is gone by now, which is the app
    /// that polled, was stamped, and exited before the Agent could deliver
    /// the reply: nothing carried that request anywhere, and no decision
    /// taken at the arrival could have known it. Nothing here can tell
    /// that app from the one that read the request and quit inside the
    /// same window, and both post: a banner over a request somebody has
    /// already answered posts nothing anyway, since the publication asks
    /// the peer file again, while a missed request is a question nobody is
    /// ever asked. The window is not read again here: the look is
    /// scheduled one window after the arrival, so an app that is still
    /// answering has polled three times by the time it runs.
    static func publishesDeferredTrustNotification(
        lastPoll: Poll?, trustRequestedAt: UInt64,
        isProcessRunning: (pid_t) -> Bool
    ) -> Bool {
        guard let lastPoll,
              lastPoll.uptimeNanoseconds >= trustRequestedAt
        else { return true }
        return !isProcessRunning(lastPoll.processIdentifier)
    }

    /// Whether the app that made this poll has quit: the liveness both
    /// decisions above are given. At the arrival it turns the common case
    /// — somebody quit RotorFS seconds after its last poll — into a banner
    /// at once rather than fifteen seconds later, and at the look that
    /// follows a deferral it is what tells an app that read the trust from
    /// one that was stamped and died before the reply reached it. It
    /// answers `true` only for a process that is definitively gone;
    /// anything it cannot establish counts as an app that is there, which
    /// defers the banner at the arrival and holds it at the look, where a
    /// process that really has gone answers plainly.
    static func appProcessHasQuit(processIdentifier: pid_t) -> Bool {
        // `NSRunningApplication` is the question worth asking, and the one
        // a sandboxed Agent can ask: it reads the running-application list
        // this process already reads to open the app for a notification
        // response, while the sandbox refuses it every signal to a process
        // outside its own group, so `kill(pid, 0)` answers `EPERM` for an
        // app that is very much alive. It is the more selective question
        // too — a process identifier the kernel has handed to another app
        // answers with another bundle identifier.
        if let application = NSRunningApplication(
            processIdentifier: processIdentifier),
            !application.isTerminated,
            application.bundleIdentifier == rotorFSAppSigningIdentifier {
            return false
        }
        // Launch Services saying nothing is not the same as the process
        // being gone, and a banner posted while the app is up is the
        // arrival announced twice, which is what the withholding exists to
        // prevent. So the kernel has the last word, and only a process it
        // no longer knows counts as quit: `EPERM`, its answer for a signal
        // the sandbox refuses, is a process that exists.
        if kill(processIdentifier, 0) == 0 { return false }
        return errno == ESRCH
    }
}
