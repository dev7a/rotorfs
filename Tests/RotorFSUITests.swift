import Foundation

@main
private enum RotorFSUITests {
    static func main() {
        var pendingStop = RotorFSPendingSwitchState()
        check(
            pendingStop.begin(false) &&
                !pendingStop.displayedValue(fallback: true),
            "a pending Stop sharing moves the switch to Off once")
        pendingStop.complete()
        check(
            pendingStop.displayedValue(fallback: true),
            "a failed Stop sharing returns the switch to the current running state")

        check(
            RotorFSFileSystemExtensionState.enabled.allowsConnections &&
                !RotorFSFileSystemExtensionState.checking.allowsConnections &&
                !RotorFSFileSystemExtensionState.requiresApproval
                    .allowsConnections &&
                !RotorFSFileSystemExtensionState.unavailable("Unavailable")
                    .allowsConnections,
            "only an enabled Finder extension permits connection starts")

        check(
            RotorFSServiceHealth.checking.title == "Checking" &&
                RotorFSServiceHealth.ready.title == "Ready" &&
                RotorFSServiceHealth.actionRequired("d").title ==
                    "Needs attention" &&
                RotorFSServiceHealth.unavailable("d").title == "Unavailable" &&
                RotorFSServiceHealth.ready.detail == nil &&
                RotorFSServiceHealth.actionRequired("d").detail == "d",
            "the service health the menu bar item announces speaks the app's vocabulary")
        check(
            RotorFSServiceHealth.updating(.finishing).title == "Updating" &&
                !RotorFSServiceHealth.updating(.localVolumes).isProblem &&
                !RotorFSServiceHealth.checking.isProblem &&
                !RotorFSServiceHealth.ready.isProblem &&
                RotorFSServiceHealth.actionRequired("d").isProblem &&
                RotorFSServiceHealth.unavailable("d").isProblem &&
                RotorFSServiceHealth.updating(.anotherMac).detail ==
                    RotorFSServiceUpdate.anotherMac.sentence,
            "an update RotorFS is finishing is news, announced as Updating")
        // The person's own volumes come first: they are the ones they can
        // eject. With neither volumes nor another Mac left, the first
        // minute of what the marker says is the moment before the service
        // restarts; past it, what is left is not ending on its own.
        let window = RotorFSServiceUpdate.finishingWindow
        check(
            window == 60 &&
                RotorFSServiceUpdate(
                    localVolumes: 1, inboundSessions: 2,
                    unchangedFor: window * 10) == .localVolumes &&
                RotorFSServiceUpdate(
                    localVolumes: 0, inboundSessions: 2,
                    unchangedFor: window * 10) == .anotherMac &&
                RotorFSServiceUpdate(
                    localVolumes: 0, inboundSessions: 0,
                    unchangedFor: 0) == .finishing &&
                RotorFSServiceUpdate(
                    localVolumes: 0, inboundSessions: 0,
                    unchangedFor: window - 1) == .finishing &&
                RotorFSServiceUpdate(
                    localVolumes: 0, inboundSessions: 0,
                    unchangedFor: -5) == .finishing &&
                RotorFSServiceUpdate(
                    localVolumes: 0, inboundSessions: 0,
                    unchangedFor: window) == .stalled,
            "the update names what it waits for, this Mac's volumes first, and stops calling a long wait the last moment")
        // The words, pinned: RFS-375 with its recovery, with the recovery
        // variant for another Mac, with RFS-366's Login Items recovery
        // once the wait is not ending on its own, and a transient line
        // with no code.
        check(
            RotorFSServiceUpdate.localVolumes.sentence ==
                "RotorFS is finishing an update. Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected." &&
                RotorFSServiceUpdate.anotherMac.sentence ==
                    "RotorFS is finishing an update. Another Mac is using a folder this Mac shares. RotorFS finishes the update when that Mac ejects it." &&
                RotorFSServiceUpdate.stalled.sentence ==
                    "RotorFS is finishing an update. If this continues, turn RotorFS off and on in System Settings → General → Login Items & Extensions." &&
                RotorFSServiceUpdate.finishing.sentence ==
                    "Finishing the update…" &&
                RotorFSReportCode.recoveryVariants.contains(
                    RotorFSServiceUpdate.anotherMacRecovery) &&
                RotorFSReportCode.catalog.map(\.recovery).contains(
                    RotorFSReportCode.rfs366.recovery),
            "the update's sentences are the catalog's")
        // A copy of the app an update replaced: it needs the person, and
        // what it asks for is quitting and opening RotorFS again.
        check(
            RotorFSServiceHealth.applicationReplaced ==
                .actionRequired("RotorFS was updated. Quit RotorFS and open it again.") &&
                RotorFSServiceHealth.applicationReplaced.isProblem &&
                RotorFSServiceHealth.applicationReplaced.title ==
                    "Needs attention" &&
                RotorFSReportCode.matching(
                    RotorFSServiceHealth.applicationReplaced.detail ?? "")?
                    .code == "RFS-376",
            "a replaced copy of the app says RFS-376 and needs the person")
        for sentence in [RotorFSServiceUpdate.localVolumes, .anotherMac, .finishing, .stalled]
            .map(\.sentence) + [RotorFSServiceHealth.applicationReplaced.detail ?? ""] {
            check(
                !sentence.isEmpty && ["Agent", "XPC", "launchd", "'"].allSatisfy {
                    !sentence.contains($0)
                },
                "the update's words name no internals and use curly apostrophes: \(sentence)")
        }

        let startRefusal = RotorFSActionErrorPresentation(
            code: "service_action_failed", step: "share_start",
            message: "m", recovery: "r")
        let stopRefusal = RotorFSActionErrorPresentation(
            code: "service_action_failed", step: "share_stop",
            message: "m", recovery: "r")
        let removalRefusal = RotorFSActionErrorPresentation(
            code: "service_action_failed", step: "share_removal",
            message: "m", recovery: "r")
        func shareRow(
            desired: RotorFSShareDesiredState, state: RotorFSRunState
        ) -> RotorFSSharePresentation {
            RotorFSSharePresentation(
                id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
                port: 19_820, access: .readOnly, desiredState: desired,
                state: state, trustedMacs: 1, detail: nil)
        }
        let running = shareRow(desired: .running, state: .running)
        let stopped = shareRow(desired: .stopped, state: .stopped)
        check(
            !running.stillRefuses(startRefusal) &&
                stopped.stillRefuses(startRefusal) &&
                running.stillRefuses(stopRefusal) &&
                !stopped.stillRefuses(stopRefusal) &&
                running.stillRefuses(removalRefusal) &&
                stopped.stillRefuses(removalRefusal) &&
                shareRow(desired: .stopped, state: .stopping)
                    .stillRefuses(stopRefusal) &&
                shareRow(desired: .running, state: .failed)
                    .stillRefuses(startRefusal) &&
                shareRow(desired: .stopped, state: .failed)
                    .stillRefuses(stopRefusal),
            "a refused start or stop stops accusing its row only once the runtime reaches the state it asked for; a saved intent whose runtime failed keeps the explanation")

        var scanning = RotorFSUISnapshot()
        scanning.physicalPeerDiscoveryDetail = "The RDMA device is unavailable."
        check(
            scanning.physicalPeerScanFailure == "The RDMA device is unavailable.",
            "a scan that could not run has a sentence for the Other Macs list that would otherwise keep looking")
        scanning.physicalPeerInventoryAvailable = true
        scanning.physicalPeerDiscoveryDetail = "Scanned 1 peer."
        check(
            scanning.physicalPeerScanFailure == nil,
            "a scan that succeeded reports no failure")
        check(
            !scanning.physicalPeerScanDeniedLocalNetwork &&
                !scanning.awaitsLocalNetworkPermission,
            "a snapshot no scan has been refused in waits on no Local Network permission")

        check(
            RotorFSTransport.rdma.title == "Thunderbolt RDMA" &&
                RotorFSTransport.authenticatedTCP.title ==
                    "Authenticated TCP" &&
                RotorFSTransport.rdma.shortTitle == "Thunderbolt" &&
                RotorFSTransport.authenticatedTCP.shortTitle == "Network",
            "transports name their protocol in full and their route in short")

        // The transport is the protocol; the link is what this Mac
        // reaches the other over, and it is what the Connections view names. A
        // link nothing named has no name of its own, so the transport's
        // short title is its name — one name per link, in one place,
        // rather than a fallback beside each reader.
        check(
            RotorFSLinkClass.thunderbolt.routeTitle == "Thunderbolt" &&
                RotorFSLinkClass.ethernet.routeTitle == "Ethernet" &&
                RotorFSLinkClass.wifi.routeTitle == "Wi-Fi" &&
                RotorFSLinkClass.unknown.routeTitle == "Network" &&
                RotorFSLinkClass.unknown.routeTitle ==
                    RotorFSTransport.authenticatedTCP.shortTitle,
            "each link has one name, and an unnamed one wears the transport's")

        // The Agent posts the notifications, so it is the process macOS
        // answers about them; these are the words its status reply uses.
        check(
            RotorFSNotificationAuthorization(serviceValue: "authorized")
                == .authorized &&
                RotorFSNotificationAuthorization(serviceValue: "denied")
                    == .denied &&
                RotorFSNotificationAuthorization(serviceValue: "notDetermined")
                    == .notDetermined &&
                RotorFSNotificationAuthorization(serviceValue: "provisional")
                    == .provisional &&
                RotorFSNotificationAuthorization(serviceValue: "Denied")
                    == nil &&
                RotorFSNotificationAuthorization(serviceValue: "ephemeral")
                    == nil,
            "the notification authorization reads the exact statuses the Agent reports and nothing else")
        check(
            RotorFSUISnapshot().notificationAuthorization == nil,
            "a snapshot no status has answered yet knows nothing about notification authorization")

        check(
            RotorFSTrustState(.active).isTrusted &&
                !RotorFSTrustState(.activePendingConfirmation).isTrusted &&
                !RotorFSTrustState(.prepared).isTrusted &&
                !RotorFSTrustState(.revoking).isTrusted &&
                !RotorFSTrustState(.revoked).isTrusted,
            "only active peer epochs authorize connection actions")
        check(
            RotorFSTrustState.prepared.title == "Pairing incomplete" &&
                RotorFSTrustState.prepared.systemImage ==
                    "shield.lefthalf.filled" &&
                RotorFSTrustState.activePendingConfirmation.title ==
                    "Confirming pairing" &&
                RotorFSTrustState.activePendingConfirmation.systemImage ==
                    "clock.badge.exclamationmark" &&
                RotorFSTrustState.active.title == "Paired" &&
                RotorFSTrustState.active.systemImage ==
                    "checkmark.shield.fill" &&
                RotorFSTrustState.revoking.title == "Unpairing" &&
                RotorFSTrustState.revoking.systemImage == "xmark.shield" &&
                RotorFSTrustState.revoked.title == "Unpaired" &&
                RotorFSTrustState.revoked.systemImage == "xmark.shield.fill" &&
                RotorFSTrustState.unavailable.title ==
                    "Pairing status unavailable" &&
                RotorFSTrustState.unavailable.systemImage == "shield.slash",
            "trust lifecycle states use truthful state-derived text and symbols")

        let stoppedShare = RotorFSRemoteSharePresentation(
            id: uuid(10), name: "Archive", port: 19_820,
            access: .readOnly, desiredState: .stopped,
            available: false, detail: nil)
        let activeShare = RotorFSRemoteSharePresentation(
            id: uuid(11), name: "Files", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)
        check(
            !stoppedShare.isSelectable &&
                stoppedShare.availabilityTitle == "Not sharing" &&
                activeShare.isSelectable,
            "catalog rows disable stopped shares without exposing storage locations")

        let localShare = RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 2, detail: nil)
        let accessChange = RotorFSAccessChangeState(share: localShare)
        check(
            accessChange.warningMessage.contains("every paired Mac") &&
                accessChange.warningMessage.contains("only “Projects”") &&
                accessChange.warningMessage.contains("Other shared folders stay connected"),
            "share-wide access warns about exact session scope")
        check(
            accessChange.otherAccess == .readWrite &&
                accessChange.alertTitle == "Change “Projects” to Read & write?" &&
                accessChange.alertActionTitle == "Change to Read & Write",
            "the Change Access alert in the Connections view offers the access the share does not have")

        let preparedTrust = RotorFSTrustedMacPresentation(
            id: uuid(38), displayName: "MacBook",
            fingerprint: String(repeating: "a", count: 64),
            state: .prepared,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)
        check(
            preparedTrust.stateTitle == "Pairing incomplete" &&
                preparedTrust.stateDate ==
                    Date(timeIntervalSince1970: 1_700_000_000) &&
                !preparedTrust.accessibilitySummary.contains("Paired") &&
                !preparedTrust.remoteRevocationAcknowledgmentPending,
            "prepared trust reports an incomplete preparation without claiming trust")

        let pendingActivation = RotorFSTrustedMacPresentation(
            id: uuid(39), displayName: "MacBook",
            fingerprint: String(repeating: "a", count: 64),
            state: .activePendingConfirmation,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)
        check(
            pendingActivation.stateTitle == "Confirming pairing" &&
                pendingActivation.stateDate ==
                    Date(timeIntervalSince1970: 1_700_000_000) &&
                !pendingActivation.accessibilitySummary.contains("Paired") &&
                !pendingActivation.remoteRevocationAcknowledgmentPending,
            "pending activation reports its preparation date without claiming trust")

        let pendingRevoke = RotorFSTrustedMacPresentation(
            id: uuid(40), displayName: "MacBook",
            fingerprint: String(repeating: "a", count: 64),
            state: .revoking,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_010),
            revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)
        check(
            pendingRevoke.stateTitle == "Unpairing" &&
                pendingRevoke.stateDate ==
                    Date(timeIntervalSince1970: 1_700_000_010) &&
                !pendingRevoke.remoteRevocationAcknowledgmentPending &&
                !pendingRevoke.accessibilitySummary.contains("Unpaired") &&
                !pendingRevoke.accessibilitySummary.contains(
                    "remote revocation acknowledgment pending"),
            "revoking remains an in-progress state without a completion claim")

        let revokedTombstone = RotorFSTrustedMacPresentation(
            id: uuid(42), displayName: "MacBook",
            fingerprint: String(repeating: "a", count: 64),
            state: .revoked,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_010),
            revokedAt: Date(timeIntervalSince1970: 1_700_000_020),
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)
        check(
            revokedTombstone.stateTitle == "Unpaired" &&
                revokedTombstone.stateDate ==
                    Date(timeIntervalSince1970: 1_700_000_020) &&
                revokedTombstone.remoteRevocationAcknowledgmentPending &&
                revokedTombstone.accessibilitySummary.contains(
                    "remote revocation acknowledgment pending"),
            "only an unacknowledged revoked tombstone reports remote acknowledgment pending")

        let activeMac = RotorFSTrustedMacPresentation(
            id: uuid(41), displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .active,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_010),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 2,
            sessionTransports: [.rdma, .authenticatedTCP],
            sessionInventoryStale: false)
        check(
            activeMac.stateTitle == "Paired" &&
                activeMac.stateDate ==
                    Date(timeIntervalSince1970: 1_700_000_010) &&
                !activeMac.remoteRevocationAcknowledgmentPending &&
                activeMac.sessionSummary.contains("2 active sessions") &&
                activeMac.sessionSummary.contains("Thunderbolt RDMA") &&
                activeMac.sessionSummary.contains("Authenticated TCP"),
            "trust rows summarize sessions and current transports")

        let uncertainActiveMac = RotorFSTrustedMacPresentation(
            id: uuid(43), displayName: "Studio",
            fingerprint: String(repeating: "b", count: 64),
            state: .active,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_010),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: nil, sessionTransports: [],
            sessionInventoryStale: true)
        check(
            uncertainActiveMac.canUseTrust &&
                uncertainActiveMac.canRemoveTrust &&
                uncertainActiveMac.accessibilitySummary.contains(
                    "Session status unavailable"),
            "uncertain sessions say so without blocking fail-closed trust removal")

        let mount = RotorFSMountPresentation(
            id: uuid(60), peerTrustID: activeMac.id,
            remoteShareID: activeShare.id, name: activeShare.name,
            peerName: activeMac.displayName, shareName: activeShare.name,
            mountPath: "/Volumes/Files",
            access: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .running, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .active, detail: nil)
        check(
            mount.name == "Files" && mount.canReveal &&
                mount.accessibilitySummary.contains("from Studio"),
            "remote inventory titles use the share and subtitle data uses the peer")
        check(
            mount.accessibilitySummary.contains(
                "mounted at /Volumes/Files"),
            "a mounted connection announces where it lives on this Mac")
        check(
            mount.mustEjectToDisconnect && mount.canReveal &&
                mount.ejectInstruction ==
                    "\u{201C}Files\u{201D} is mounted. Eject it in Finder to disconnect." &&
                mount.isOn &&
                mount.accessibilitySummary.contains(
                    "Eject it in Finder to disconnect"),
            "a mounted connection names its volume and says to eject it")
        let interruptedMount = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: true, transport: nil,
            routeClass: nil,
            trust: .active, detail: nil)
        check(
            interruptedMount.mustEjectToDisconnect &&
                interruptedMount.canReveal,
            "a mount left behind by a failure still says to eject and can be revealed")
        // A session told to stop cannot take its volume with it, so
        // stopped-and-mounted is a real volume, not a stale cached path.
        // Every affordance the row offers has to work in it.
        let strandedMount = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .stopped, mounted: true, transport: nil,
            routeClass: nil,
            trust: .active,
            detail: "RotorFS disconnected “Files”. The volume is still mounted and is now unreachable — eject it in Finder.")
        check(
            strandedMount.mustEjectToDisconnect && strandedMount.canReveal &&
                strandedMount.ejectInstruction != nil &&
                strandedMount.stoppedDetail == strandedMount.detail &&
                strandedMount.attentionLine == strandedMount.detail &&
                !RotorFSDestructiveConfirmation
                    .forgetConnection(strandedMount).destructiveIsAvailable,
            "a stopped connection that left its volume mounted still says to eject, can reveal it, and says the Agent's sentence on the row")
        let startingMount = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: "", access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .starting, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: nil)
        check(
            !startingMount.mustEjectToDisconnect &&
                !startingMount.canReveal &&
                startingMount.ejectInstruction == nil &&
                startingMount.isOn,
            "a connection that is starting is on, so it offers neither Connect nor an eject instruction")
        let cleanupDetail =
            "The mount stopped, but its owned mount directory was preserved."
        let stoppedWithCleanupWarning = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .stopped, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: cleanupDetail)
        check(
            stoppedWithCleanupWarning.stoppedDetail == cleanupDetail &&
                stoppedWithCleanupWarning.rowDetail == cleanupDetail &&
                stoppedWithCleanupWarning.failureDetail == nil &&
                stoppedWithCleanupWarning.accessibilitySummary.contains(
                    cleanupDetail),
            "a successful Stop presents its preserved-directory warning without labeling the connection failed")
        for failure in RotorFSMultiLinkConnectionFailure.allCases {
            let failed = RotorFSMountPresentation(
                id: mount.id, peerTrustID: mount.peerTrustID,
                remoteShareID: mount.remoteShareID, name: mount.name,
                peerName: mount.peerName, shareName: mount.shareName,
                mountPath: "", access: .readOnly,
                catalogObservedAt: mount.catalogObservedAt,
                state: .failed, mounted: false, transport: nil, routeClass: nil,
                trust: .active, detail: failure.message)
            check(failed.failureDetail == failure.message + " " + failure.recovery &&
                failed.rowDetail == failed.failureDetail && failed.attentionLine == failed.failureDetail,
                "multi-link failures name their actual recovery in the folder row")
            let resumed = failure.commandError(step: "connection_reconnect")
            check(resumed.step == "connection_reconnect" && resumed.recovery == failure.reconnectRecovery,
                "an asynchronous reconnect refusal retains the same multi-link recovery")
            let mountedFailure = RotorFSMountPresentation(
                id: mount.id, peerTrustID: mount.peerTrustID,
                remoteShareID: mount.remoteShareID, name: mount.name,
                peerName: mount.peerName, shareName: mount.shareName,
                mountPath: mount.mountPath, access: .readOnly,
                catalogObservedAt: mount.catalogObservedAt,
                state: .failed, mounted: true, transport: nil, routeClass: nil,
                trust: .active, detail: failure.message)
            check(mountedFailure.failureDetail == failure.message + " " + failure.reconnectRecovery,
                "a mounted folder explains that changed sharding settings require eject and Connect")
        }
        let failureDetail =
            "The hosted connection session stopped before becoming ready."
        let idleFailure = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: "", access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: failureDetail)
        let idleFailureNoDetail = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: "", access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: nil)
        let liveFailure = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: "", access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: false, sessionActive: true,
            transport: nil,
            routeClass: nil, trust: .active, detail: failureDetail)
        let mountedFailure = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .active, detail: failureDetail)
        check(
            idleFailure.canClearFailure && idleFailure.offersConnect &&
                idleFailure.rowDetail == failureDetail &&
                idleFailureNoDetail.canClearFailure &&
                !liveFailure.canClearFailure && liveFailure.isOn &&
                !mountedFailure.canClearFailure &&
                !mount.canClearFailure &&
                !startingMount.canClearFailure &&
                !stoppedWithCleanupWarning.canClearFailure,
            "only an idle start failure, with no session, no volume and no interruption, offers Dismiss Failure Warning")
        let unprovedInterruption = RotorFSConnectionInterruption(
            eventID: uuid(61), connectionID: mount.id,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_040),
            previousTransport: "rdma",
            cause: .supervisingProcessEnded,
            mountOutcome: .unproved,
            detail: "The mount state could not be inspected.",
            resumable: false,
            diagnosticReason: .sessionEndedWithoutReport)
        let absentInterruption = RotorFSConnectionInterruption(
            eventID: uuid(62), connectionID: mount.id,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
            previousTransport: "rdma",
            cause: .serverEnded, mountOutcome: .exactAbsent,
            detail: "The exact mount is absent.",
            resumable: false,
            diagnosticReason: .extensionTerminalReport)
        let presentInterruption = RotorFSConnectionInterruption(
            eventID: uuid(63), connectionID: mount.id,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_042),
            previousTransport: "rdma",
            cause: .transportLost, mountOutcome: .exactPresent,
            detail: "The exact mount is still present.",
            resumable: true,
            diagnosticReason: .relayEnded)
        let unknownMount = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: unprovedInterruption.detail,
            interruption: unprovedInterruption)
        let confirmedUnmount = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .stopped, mounted: false, transport: nil,
            routeClass: nil,
            trust: .active, detail: nil,
            interruption: absentInterruption)
        let confirmedPresent = RotorFSMountPresentation(
            id: mount.id, peerTrustID: mount.peerTrustID,
            remoteShareID: mount.remoteShareID, name: mount.name,
            peerName: mount.peerName, shareName: mount.shareName,
            mountPath: mount.mountPath, access: .readWrite,
            catalogObservedAt: mount.catalogObservedAt,
            state: .failed, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .active, detail: presentInterruption.detail,
            interruption: presentInterruption)
        check(
            unknownMount.interruptionNeedsAttention &&
                !confirmedUnmount.interruptionNeedsAttention &&
                confirmedPresent.interruptionNeedsAttention &&
                unknownMount.interruptionWarning?.contains(
                "Connection Needs Attention") == true &&
                unknownMount.interruptionWarning?.contains(
                    "could not tell whether") == true &&
                confirmedUnmount.interruptionWarning?.contains(
                    "Connection Was Interrupted") == true &&
                confirmedUnmount.interruptionWarning?.contains(
                    "is no longer mounted") == true &&
                confirmedUnmount.interruptionWarning?.contains(
                    absentInterruption.detail) == false &&
                confirmedPresent.interruptionWarning?.contains(
                    "Connection Needs Attention") == true &&
                // The volume RotorFS proved is still there is resumed in
                // place, so the warning names Reconnect — and still says
                // the eject, which is what disconnects the folder.
                confirmedPresent.interruptionWarning?.contains(
                    "Reconnect to use it again") == true &&
                confirmedPresent.interruptionWarning?.contains(
                    "the volume stays in Finder, and ejecting it there is still how you disconnect") == true,
            "the UI distinguishes unproved, exact-absent, and exact-present interruptions")
        check(
            !unknownMount.canClearFailure && !confirmedUnmount.canClearFailure &&
                !confirmedPresent.canClearFailure,
            "an interruption keeps Dismiss Interruption Warning as its only dismissal")
        // RotorFS holds no unmount authority, so no state may claim it
        // used one.
        check(
            [unknownMount, confirmedUnmount, confirmedPresent]
                .compactMap(\.interruptionWarning)
                .allSatisfy { !$0.contains("RotorFS unmounted") },
            "no interruption warning claims RotorFS unmounted the folder")
        check(
            unknownMount.mayNeedEjectToReconnect &&
                !confirmedUnmount.mayNeedEjectToReconnect &&
                !confirmedPresent.mayNeedEjectToReconnect,
            "only an unproved outcome asks the user to check Finder")
        // The row tells the user the volume may still be in Finder, so it
        // has to be able to point them at it — RotorFS reports it
        // unmounted only because it could not prove otherwise.
        check(
            unknownMount.canReveal && !unknownMount.isMounted,
            "an unproved volume can be revealed even though it reports unmounted")
        let failure = RotorFSActionErrorPresentation(
            code: "fskit_not_enabled", step: "connection",
            message: "RotorFS Finder integration is not enabled.",
            recovery: "Enable it in System Settings.")
        check(
            failure.diagnosticDescription.contains("connection · fskit_not_enabled") &&
                failure.diagnosticDescription.contains("Mount the shared folder") &&
                failure.diagnosticDescription.contains(failure.message) &&
                failure.diagnosticDescription.contains(failure.recovery),
            "a copied error carries the step and code the row never shows")

        let forgotten = RotorFSDestructiveConfirmation.forgetConnection(mount)
        check(
            forgotten.message.contains("The pairing between the two computers") &&
                forgotten.message.contains("remain unchanged"),
            "Forget preserves trust")
        // Forgetting stops the connection first, so a mounted one has to be
        // ejected before it can be removed. The sheet says so up front.
        check(
            forgotten.message.contains(
                "\u{201C}Files\u{201D} is still mounted. Eject it in Finder") &&
                forgotten.title == "Eject \u{201C}Files\u{201D} first." &&
                !forgotten.destructiveIsAvailable,
            "Forget tells the user to eject a mounted volume and offers no button that would fail")
        let forgetStopped =
            RotorFSDestructiveConfirmation.forgetConnection(startingMount)
        check(
            !forgetStopped.message.contains("Eject") &&
                forgetStopped.title ==
                    "Forget the connection to \u{201C}\(startingMount.shareName)\u{201D}?" &&
                forgetStopped.destructiveIsAvailable,
            "Forget promises no eject for a connection with no volume on disk")

        // A folder row on a Mac's card delegates every action predicate to
        // the connection it wraps, so the eject model above holds row by
        // row over the same fixtures.
        for fixture in [
            mount, interruptedMount, strandedMount, startingMount,
            stoppedWithCleanupWarning, idleFailure, idleFailureNoDetail,
            liveFailure, mountedFailure, unknownMount, confirmedUnmount,
            confirmedPresent,
        ] {
            let rows = RotorFSUISnapshot.folderRows(
                catalog: nil, mounts: [fixture], macID: activeMac.fingerprint,
                macDisplayName: activeMac.displayName, trustID: activeMac.id,
                isOnline: true, allowsActions: true, allowsRecordActions: true,
                pending: [], errors: [:])
            check(
                rows.count == 1 &&
                    rows[0].id == RotorFSMacFolderRow.ID(
                        trustID: activeMac.id,
                        shareID: fixture.remoteShareID) &&
                    rows[0].trustID == activeMac.id &&
                    rows[0].shareID == fixture.remoteShareID &&
                    rows[0].offersConnect == fixture.offersConnect &&
                    rows[0].canReveal == fixture.canReveal &&
                    rows[0].mustEjectToDisconnect ==
                        fixture.mustEjectToDisconnect &&
                    rows[0].mayNeedEjectToReconnect ==
                        fixture.mayNeedEjectToReconnect &&
                    rows[0].canClearFailure == fixture.canClearFailure &&
                    rows[0].canDismissInterruption ==
                        (fixture.interruption != nil &&
                            !fixture.interruptionIsResumable) &&
                    rows[0].canForget &&
                    rows[0].interruptionWarning == fixture.interruptionWarning &&
                    (rows[0].ejectCaption != nil) ==
                        fixture.mustEjectToDisconnect &&
                    rows[0].connectionTitle == fixture.state.connectionTitle &&
                    (fixture.state != .failed || rows[0].needsAttention),
                "a folder row agrees with its connection on every action predicate (\(fixture.state.rawValue), mounted \(fixture.mounted))")
        }
        check(
            RotorFSUISnapshot.folderRows(
                catalog: nil, mounts: [idleFailureNoDetail],
                macID: activeMac.fingerprint,
                macDisplayName: activeMac.displayName, trustID: activeMac.id,
                isOnline: true, allowsActions: true, allowsRecordActions: true,
                pending: [], errors: [:]
            )[0].attentionLine == "Needs attention",
            "a failed connection without a detail still says Needs Attention on its row")
        let preservedRow = RotorFSUISnapshot.folderRows(
            catalog: nil, mounts: [stoppedWithCleanupWarning],
            macID: activeMac.fingerprint,
            macDisplayName: activeMac.displayName, trustID: activeMac.id,
            isOnline: true, allowsActions: true, allowsRecordActions: true,
            pending: [], errors: [:])[0]
        check(
            preservedRow.statusLine == "Not connected" &&
                preservedRow.attentionLine == cleanupDetail &&
                preservedRow.offersConnect &&
                preservedRow.mountPath == mount.mountPath &&
                !preservedRow.accessibilitySummary.contains("mounted at"),
            "a stop that preserved the mount directory reads Not connected with its sentence as the attention line, still offers Connect, and speaks no mounted volume")
        check(
            RotorFSUISnapshot.folderRows(
                catalog: nil, mounts: [unknownMount],
                macID: activeMac.fingerprint,
                macDisplayName: activeMac.displayName, trustID: activeMac.id,
                isOnline: true, allowsActions: true, allowsRecordActions: true,
                pending: [], errors: [:]
            )[0].attentionLine ==
                "Disconnected unexpectedly. If it is still in Finder, eject it, then connect again." &&
                confirmedUnmount.attentionLine ==
                    "\(mount.peerName) ended the connection. Connect to open it again." &&
                confirmedPresent.attentionLine ==
                    "Disconnected unexpectedly. Reconnect to use it again." &&
                idleFailure.attentionLine == failureDetail &&
                stoppedWithCleanupWarning.attentionLine == cleanupDetail &&
                mount.attentionLine == nil &&
                [unknownMount, confirmedUnmount, confirmedPresent]
                    .compactMap(\.attentionLine)
                    .allSatisfy { !$0.contains("RotorFS unmounted") },
            "the one-sentence attention line distinguishes the three interruption outcomes without claiming an unmount, and says who ended a connection the other Mac closed")
        // A connection the other Mac closed says so, as its notification
        // does; one whose pairing is gone keeps the form whose advice is
        // to pair again, and a link that dropped is still unexpected.
        check(
            RotorFSReportCode.interruptionSentence(
                absentInterruption, trustRemoved: false, mac: "Studio") ==
                "Studio ended the connection. Connect to open it again." &&
                RotorFSReportCode.interruptionSentence(
                    absentInterruption, trustRemoved: true, mac: "Studio") ==
                "Disconnected unexpectedly. Pairing with Studio again makes its folders available." &&
                RotorFSReportCode.interruptionSentence(
                    presentInterruption, trustRemoved: false, mac: "Studio") ==
                "Disconnected unexpectedly. Reconnect to use it again." &&
                RotorFSReportCode.matching(
                    "Studio ended the connection. Connect to open it again.") == nil,
            "a row says the other Mac ended the connection where it did, with no report code, and calls only a dropped link unexpected")
        // Every outcome of a connection the other Mac ended, with the
        // pairing kept and with it gone. Kept, the row names that Mac and
        // gives the outcome's own advice, and carries no report code: the
        // other Mac closing a connection is not this Mac's failure to
        // report. Gone, it keeps the unexpected form and its code.
        func serverEnded(
            _ outcome: RotorFSConnectionInterruptionMountOutcome, resumable: Bool
        ) -> RotorFSConnectionInterruption {
            RotorFSConnectionInterruption(
                eventID: uuid(64), connectionID: mount.id,
                occurredAt: Date(timeIntervalSince1970: 1_700_000_043),
                previousTransport: "rdma",
                cause: .serverEnded, mountOutcome: outcome,
                detail: "The other Mac ended the session.",
                resumable: resumable,
                diagnosticReason: .extensionTerminalReport)
        }
        let endedHere: [(RotorFSConnectionInterruption, String)] = [
            (serverEnded(.exactPresent, resumable: false),
             "Studio ended the connection. Eject it in Finder, then connect again."),
            (serverEnded(.exactAbsent, resumable: false),
             "Studio ended the connection. Connect to open it again."),
            (serverEnded(.unproved, resumable: false),
             "Studio ended the connection. If it is still in Finder, eject it, then connect again."),
        ]
        check(
            endedHere.allSatisfy { interruption, sentence in
                RotorFSReportCode.interruptionSentence(
                    interruption, trustRemoved: false, mac: "Studio") ==
                    sentence &&
                    RotorFSReportCode.matching(sentence) == nil
            },
            "a connection the other Mac ended names that Mac for every outcome, with the outcome's own advice and no report code")
        let resumed = RotorFSReportCode.interruptionSentence(
            serverEnded(.exactPresent, resumable: true),
            trustRemoved: false, mac: "Studio")
        check(
            ["Studio ended the connection. Reconnect to use it again.",
             "Studio ended the connection. RotorFS keeps trying to reconnect it."]
                .contains(resumed),
            "a resumable connection the other Mac ended names that Mac and how it comes back")
        check(
            endedHere.allSatisfy { interruption, _ in
                let sentence = RotorFSReportCode.interruptionSentence(
                    interruption, trustRemoved: true, mac: "Studio")
                return sentence.hasPrefix("Disconnected unexpectedly. ") &&
                    sentence.lowercased().contains(
                        "pairing with studio again") &&
                    RotorFSReportCode.matching(sentence) != nil
            },
            "with the pairing gone the same endings keep the unexpected form, its advice to pair again and its report code")

        testShareRecoveryPresentation()
        testMacsViewProjection()
        testLiveConnectionBeyondOneMac()
        testShareUse()
        testRequestStandsForItsMac()
        testMacsViewSecondOrderStates()
        testOffCableConnectAndReconnect()
        testRestartPresentation()
        testSetupChecklist()
        testNotificationOffer()
        testInventoryPlaceholders()
        testSheetStates()
        testAlertStates()
        testRouteValue()
        testMonitoringNamesItsLink()
        testFasterLinkPlural()
        testQueuePairsNote()
        testUpgradeOffer()
        testSessionsAndSharedFolders()

        print("RotorFS UI model tests passed")
    }

    private static let localFingerprint = String(repeating: "1", count: 64)
    private static let studioFingerprint = String(repeating: "b", count: 64)
    /// A second Mac, for the questions that are about one Mac only.
    private static let laptopFingerprint = String(repeating: "c", count: 64)
    private static let now = Date(timeIntervalSince1970: 1_700_001_000)

    private static func trustedStudio(
        id: UUID = uuid(41),
        fingerprint: String = studioFingerprint,
        state: RotorFSTrustState = .active,
        catalog: RotorFSCatalogPresentation?,
        sessionTransports: [RotorFSTransport] = [],
        lastAuthenticatedLinkClass: RotorFSLinkClass? = nil,
        pendingApproval: RotorFSTrustPendingApproval? = nil
    ) -> RotorFSTrustedMacPresentation {
        RotorFSTrustedMacPresentation(
            id: id, displayName: "Studio",
            fingerprint: fingerprint, state: state,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: state == .prepared ||
                state == .activePendingConfirmation
                ? nil : Date(timeIntervalSince1970: 1_700_000_010),
            revokedAt: state == .revoked
                ? Date(timeIntervalSince1970: 1_700_000_020) : nil,
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: sessionTransports,
            sessionInventoryStale: false,
            hardwareModel: "Mac17,2",
            catalog: catalog,
            lastAuthenticatedAt: Date(timeIntervalSince1970: 1_700_000_400),
            lastAuthenticatedLinkClass: lastAuthenticatedLinkClass,
            pendingApproval: pendingApproval)
    }

    private static func mount(
        _ value: Int, share: RotorFSRemoteSharePresentation,
        trustID: UUID = uuid(41), state: RotorFSRunState, mounted: Bool,
        catalogObservedAt: Date = Date(timeIntervalSince1970: 1_700_000_030),
        trust: RotorFSTrustState = .active,
        transport: RotorFSTransport? = nil,
        routeClass: RotorFSLinkClass? = nil,
        access: RotorFSAccess? = nil,
        interruption: RotorFSConnectionInterruption? = nil,
        readLanes: Int? = nil, multiLink: Bool? = nil,
        movingToFasterLink: Bool = false, awaitsFasterLinkLook: Bool = false,
        detail: String? = nil
    ) -> RotorFSMountPresentation {
        RotorFSMountPresentation(
            id: uuid(value), peerTrustID: trustID, remoteShareID: share.id,
            name: share.name, peerName: "Studio", shareName: share.name,
            mountPath: mounted ? "/Volumes/\(share.name)" : "",
            access: access ?? share.access,
            catalogObservedAt: catalogObservedAt,
            state: state, mounted: mounted,
            transport: transport ?? (mounted ? .rdma : nil),
            routeClass: routeClass, trust: trust,
            detail: detail, interruption: interruption,
            readLanes: readLanes, multiLink: multiLink,
            movingToFasterLink: movingToFasterLink,
            awaitsFasterLinkLook: awaitsFasterLinkLook)
    }

    /// RotorFS reaches a trusted Mac over the cable or over
    /// authenticated TCP, so a Mac that is only on the network is
    /// connectable and a folder whose session ended under a volume that
    /// is still mounted is resumable. This is the whole of what the
    /// Connections view offers for both, and the whole of what it withholds.
    private static func testOffCableConnectAndReconnect() {
        let projects = RotorFSRemoteSharePresentation(
            id: uuid(103), name: "Projects", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)
        let catalog = RotorFSCatalogPresentation(
            observedAt: Date(timeIntervalSince1970: 1_700_000_500),
            shares: [projects])
        let studio = trustedStudio(catalog: catalog)
        var offCable = RotorFSUISnapshot()
        offCable.serviceAvailable = true
        offCable.mountInventoryAvailable = true
        offCable.trustInventoryAvailable = true
        offCable.physicalPeerInventoryAvailable = true
        offCable.trustedMacs = [studio]

        let card = offCable.macCards()[0]
        check(
            card.kind == .trusted && !card.isOnline && card.isFaded &&
                card.route == nil &&
                card.stateLine == "Not connected" &&
                card.allowsFolderActions &&
                card.folders[0].isFaded &&
                card.folders[0].presence == .lastKnown &&
                card.folders[0].offersConnect,
            "a trusted Mac off the cable stays faded and Not connected, and its folder still offers Connect")

        // The two states where there is no trust to connect through: a
        // transaction still being prepared, and an epoch that was
        // removed, whose stranded volume keeps a card of its own.
        var preparing = offCable
        preparing.trustedMacs = [trustedStudio(
            state: .prepared, catalog: catalog)]
        check(
            preparing.macCards()[0].kind == .pending &&
                !preparing.macCards()[0].allowsFolderActions &&
                !preparing.macCards()[0].folders[0].offersConnect,
            "a trust still being prepared offers no Connect off the cable either")
        let presentInterruption = RotorFSConnectionInterruption(
            eventID: uuid(80), connectionID: uuid(60),
            occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
            previousTransport: "rdma",
            cause: .transportLost, mountOutcome: .exactPresent,
            detail: "The exact mount is present.",
            resumable: true,
            diagnosticReason: .extensionTerminalReport)
        var revoked = offCable
        revoked.trustedMacs = [trustedStudio(state: .revoked, catalog: nil)]
        revoked.mounts = [mount(
            60, share: projects, state: .failed, mounted: true,
            trust: .revoked, interruption: presentInterruption)]
        let orphanRow = revoked.macCards()[0].folders[0]
        check(
            revoked.macCards()[0].kind == .pending &&
                !orphanRow.offersConnect && !orphanRow.offersReconnect &&
                orphanRow.canForget,
            "a revoked epoch's stranded volume offers neither verb, whatever became of its mount")
        // The same volume is what the decision sheet asks about before
        // anyone presses Trust: the Agent refuses to trust a Mac again
        // while this Mac still holds a folder from its revoked epoch, in
        // either direction, so the sheet reads the refusal off status.
        // The prepared epoch asking the question does not answer it, the
        // other Mac's fingerprint is not this one's, and the eject is
        // what clears it.
        var askedAgain = revoked
        askedAgain.trustedMacs = [
            trustedStudio(state: .revoked, catalog: nil),
            trustedStudio(
                id: uuid(42), state: .prepared, catalog: nil,
                pendingApproval: .awaitingLocalApproval),
        ]
        check(
            askedAgain.previousEpochVolume(
                peerFingerprint: studioFingerprint) == "Projects" &&
                askedAgain.previousEpochVolume(
                    peerFingerprint: localFingerprint) == nil,
            "a volume left from the revoked epoch did not answer for the Mac asking to be trusted again")
        var ejected = askedAgain
        ejected.mounts = [mount(
            60, share: projects, state: .stopped, mounted: false,
            trust: .revoked)]
        check(
            ejected.previousEpochVolume(
                peerFingerprint: studioFingerprint) == nil,
            "the eject did not give the answer back")
        // Another Mac's revoked epoch holds a volume of its own. Each
        // question is about the Mac it names: neither volume answers for
        // the other, and each is ejected on its own Mac's account.
        let archive = RotorFSRemoteSharePresentation(
            id: uuid(105), name: "Archive", port: 19_822,
            access: .readOnly, desiredState: .running,
            available: true, detail: nil)
        var twoRevoked = askedAgain
        twoRevoked.trustedMacs.append(trustedStudio(
            id: uuid(43), fingerprint: laptopFingerprint,
            state: .revoked, catalog: nil))
        twoRevoked.mounts = [
            mount(
                61, share: archive, trustID: uuid(43), state: .failed,
                mounted: true, trust: .revoked),
        ] + twoRevoked.mounts
        check(
            twoRevoked.previousEpochVolume(
                peerFingerprint: studioFingerprint) == "Projects" &&
                twoRevoked.previousEpochVolume(
                    peerFingerprint: laptopFingerprint) == "Archive",
            "a revoked epoch's volume answered for a Mac whose fingerprint it does not carry")
        // An active epoch's own mounted volume is the ordinary open
        // folder, and never the fence.
        var openFolder = offCable
        openFolder.mounts = [mount(
            60, share: projects, state: .running, mounted: true)]
        check(
            openFolder.previousEpochVolume(
                peerFingerprint: studioFingerprint) == nil,
            "an active epoch's own mounted folder was read as a volume from a previous trust")
        // With the trust gone the way back is the trust, so no sentence
        // may name a Connect the card cannot offer and the Agent would
        // refuse. The volume is still the reader's to eject; the press
        // that follows is on that Mac's card, which is why the Mac is
        // named. The Agent says the same of a Reconnect that races the
        // revocation.
        func strandedByRevocation(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            trust: RotorFSTrustState
        ) -> RotorFSMountPresentation {
            mount(
                60, share: projects, state: .failed,
                mounted: outcome == .exactPresent, trust: trust,
                interruption: RotorFSConnectionInterruption(
                    eventID: uuid(80), connectionID: uuid(60),
                    occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                    previousTransport: "rdma", cause: .transportLost,
                    mountOutcome: outcome,
                    detail: "The session ended.", resumable: false,
                    diagnosticReason: .extensionTerminalReport))
        }
        var revokedStranded = revoked
        revokedStranded.mounts = [
            strandedByRevocation(.exactPresent, trust: .revoked)]
        let revokedRow = revokedStranded.macCards()[0].folders[0]
        check(
            revokedRow.attentionLine ==
                "Disconnected unexpectedly. Eject it in Finder; pairing with Studio again makes its folders available." &&
                revokedRow.interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and \u{201C}Projects\u{201D} is still mounted. Eject it in Finder; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved." &&
                !revokedRow.offersConnect && !revokedRow.offersReconnect &&
                revokedRow.mustEjectToDisconnect,
            "a stranded row whose trust was removed names the trust as the way back rather than a Connect")
        check(
            strandedByRevocation(.unproved, trust: .revoking).attentionLine ==
                "Disconnected unexpectedly. If it is still in Finder, eject it; pairing with Studio again makes its folders available." &&
                strandedByRevocation(.unproved, trust: .revoking)
                    .interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether \u{201C}Projects\u{201D} is still mounted. If it is still in Finder, eject it; pairing with Studio again makes its folders available. Some in-progress changes might not have been saved." &&
                strandedByRevocation(.exactAbsent, trust: .revoked)
                    .attentionLine ==
                    "Disconnected unexpectedly. Pairing with Studio again makes its folders available." &&
                strandedByRevocation(.exactAbsent, trust: .revoked)
                    .interruptionWarning ==
                    "RotorFS Connection Was Interrupted. \u{201C}Projects\u{201D} is no longer mounted. Pairing with Studio again makes its folders available. Some in-progress changes might not have been saved.",
            "a trust on its way out reads the same, and a volume that is gone names the trust in place of the Connect")
        // Only a record the Agent presented says the epoch is gone. A
        // trust the app could not read, and one still being prepared,
        // keep the sentences every other row has.
        check(
            strandedByRevocation(.exactPresent, trust: .unavailable)
                .attentionLine ==
                "Disconnected unexpectedly. Eject it in Finder, then connect again." &&
                strandedByRevocation(.exactPresent, trust: .prepared)
                    .attentionLine ==
                    "Disconnected unexpectedly. Eject it in Finder, then connect again." &&
                !strandedByRevocation(.exactPresent, trust: .unavailable)
                    .trustWasRemoved &&
                strandedByRevocation(.exactPresent, trust: .revoking)
                    .trustWasRemoved,
            "a trust status the app could not read is not a trust that was removed")

        // The press failed because the other Mac is asleep or on another
        // network. The row that offered it says so, greyed as it is.
        let unreachable = RotorFSActionErrorPresentation(
            code: RotorFSActionErrorPresentation.peerUnreachableCode,
            step: "peer_connect_share",
            message: "Studio isn't reachable on the cable or the network.",
            recovery: "Check that Studio is awake and on this network, or plug the two computers together, then connect again.")
            .namingUnreachablePeer(of: "Studio")
        let rowID = RotorFSMacFolderRow.ID(
            trustID: studio.id, shareID: projects.id)
        let refusedRow = offCable.macCards(
            errors: [rowID: unreachable])[0].folders[0]
        check(
            unreachable.message ==
                "Studio isn\u{2019}t reachable on the cable or the network." &&
                unreachable.recovery ==
                    "Check that Studio is awake and on this network, or plug the two computers together, then connect again." &&
                unreachable.remedy == nil &&
                unreachable.stepTitle == "Connect to the shared folder" &&
                refusedRow.presence == .lastKnown &&
                refusedRow.activeError == unreachable &&
                refusedRow.attentionLine == unreachable.message &&
                refusedRow.attentionRemedy == nil &&
                refusedRow.needsAttention,
            "the unreachable refusal is the last-known row's own sentence, with no button under it")

        // One outcome resumes the volume it left standing; the other two
        // do not, and keep the verb and the advice they had.
        func interruption(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            resumable: Bool, reconnectsAutomatically: Bool
        ) -> RotorFSConnectionInterruption {
            RotorFSConnectionInterruption(
                eventID: uuid(80), connectionID: uuid(60),
                occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                previousTransport: "rdma", cause: .transportLost,
                mountOutcome: outcome,
                detail: "The session ended.", resumable: resumable,
                diagnosticReason: .extensionTerminalReport,
                reconnectsAutomatically: reconnectsAutomatically)
        }
        func interrupted(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            state: RotorFSRunState = .failed,
            pending: Bool = false,
            resumable: Bool = true,
            reconnectsAutomatically: Bool = false
        ) -> RotorFSMacFolderRow {
            var snapshot = offCable
            snapshot.mounts = [mount(
                60, share: projects, state: state,
                mounted: outcome == .exactPresent,
                interruption: interruption(
                    outcome, resumable: resumable,
                    reconnectsAutomatically: reconnectsAutomatically))]
            return snapshot.macCards(
                pending: pending ? [rowID] : [])[0].folders[0]
        }
        let resumable = interrupted(.exactPresent)
        check(
            resumable.offersReconnect && !resumable.offersConnect &&
                resumable.attentionLine ==
                    "Disconnected unexpectedly. Reconnect to use it again." &&
                resumable.mustEjectToDisconnect &&
                resumable.ejectCaption == "Eject in Finder to disconnect" &&
                resumable.canReveal &&
                resumable.statusLine == "Not connected",
            "the volume RotorFS proved is still its own offers Reconnect, reads Not connected rather than its access, and ejecting is still how it disconnects")
        // While RotorFS keeps trying on its own the row reads as
        // reconnecting and says why, rather than asking for the press,
        // which the row's menu keeps to try now.
        let trying = interrupted(.exactPresent, reconnectsAutomatically: true)
        check(
            trying.isReconnecting && trying.reconnectsOnItsOwn &&
                trying.statusLine == RotorFSMacFolderRow.reconnectingTitle &&
                trying.unsavedChangesWarning ==
                    "Some in-progress changes might not have been saved." &&
                trying.offersReconnect && !trying.offersConnect &&
                trying.attentionLine ==
                    "Disconnected unexpectedly. RotorFS keeps trying to reconnect it." &&
                trying.interruptionWarning ==
                    "RotorFS Connection Was Interrupted. The connection ended and \u{201C}Projects\u{201D} is still mounted. RotorFS keeps trying to reconnect it: the volume stays in Finder, and ejecting it there is still how you disconnect. Some in-progress changes might not have been saved." &&
                RotorFSReportCode.matching(trying.attentionLine ?? "")?
                    .code == "RFS-166" &&
                RotorFSReportCode.matching(trying.interruptionWarning ?? "")?
                    .code == "RFS-167" &&
                !trying.canDismissInterruption &&
                trying.mustEjectToDisconnect,
            "a volume RotorFS keeps trying reads as reconnecting, says why under its own codes, and keeps Reconnect for the menu")
        let gone = interrupted(.exactAbsent)
        let unproved = interrupted(.unproved)
        check(
            !gone.offersReconnect && gone.offersConnect &&
                gone.attentionLine ==
                    "Disconnected unexpectedly. Connect to open it again." &&
                !unproved.offersReconnect &&
                unproved.mayNeedEjectToReconnect &&
                unproved.attentionLine ==
                    "Disconnected unexpectedly. If it is still in Finder, eject it, then connect again.",
            "a volume that is gone opens again with Connect, and one RotorFS could not prove keeps the eject advice")
        // A volume a session left behind with no session directory to
        // resume it through: exact, present and mounted, and still not
        // resumable. The Agent says so on the status, and the row has to
        // read that rather than the outcome, or it offers a press the
        // Agent is bound to refuse and a sentence telling the reader to
        // make it.
        let stranded = interrupted(.exactPresent, resumable: false)
        check(
            !stranded.offersReconnect && !stranded.offersConnect &&
                stranded.attentionLine ==
                    "Disconnected unexpectedly. Eject it in Finder, then connect again." &&
                stranded.interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and \u{201C}Projects\u{201D} is still mounted. Eject it in Finder, then connect again. Some in-progress changes might not have been saved." &&
                stranded.mustEjectToDisconnect &&
                stranded.ejectCaption == "Eject in Finder to disconnect" &&
                stranded.canReveal && !stranded.isReconnecting,
            "an exact volume the Agent cannot resume offers no verb and says to eject, then connect again")
        // Dismiss takes away a notice, and never a way back. The row a
        // press can still act on keeps its warning — clearing it would
        // leave a mounted volume with no Reconnect and no Connect, and
        // only the eject — while a warning with no press behind it is a
        // warning and dismisses.
        check(
            !resumable.canDismissInterruption &&
                stranded.canDismissInterruption &&
                gone.canDismissInterruption &&
                unproved.canDismissInterruption,
            "only an interruption a Reconnect can still resume withholds its dismissal")
        check(
            [resumable, gone, unproved, stranded].allSatisfy {
                !($0.offersConnect && $0.offersReconnect)
            },
            "no row offers both verbs")

        // In flight: the press the store holds, and the resume the Agent
        // reports on a volume that never left Finder. Both draw the same
        // word and take the button away, which is what keeps a second
        // press off a row that already has one running.
        let pressed = interrupted(.exactPresent, pending: true)
        let resuming = interrupted(.exactPresent, state: .starting)
        check(
            pressed.isReconnecting && !pressed.offersReconnect &&
                pressed.statusLine == "Reconnecting…" &&
                resuming.isReconnecting && !resuming.offersReconnect &&
                resuming.statusLine == "Reconnecting…" &&
                resuming.occupiesSessionOrVolume &&
                !resumable.isReconnecting &&
                // The press is made and the interruption is what it acts
                // on, so the dismissal goes with the button rather than
                // waiting to be pressed under a resume.
                !pressed.canDismissInterruption &&
                !resuming.canDismissInterruption,
            "a resume in flight reads Reconnecting… and withdraws the button, though the volume is mounted throughout")
    }

    /// The volumes a replacement Agent found still mounted. A restart is
    /// RotorFS's own, not an unexpected disconnect, so the row says so in
    /// both its forms while the volume stands and after the eject; what it
    /// cannot prove, and a trust that is gone, keep the sentences they
    /// have without a restart. The row reads its sentence from the one
    /// writer in `RotorFSReportCode`, and the Connections view counts these
    /// volumes as waiting on an eject.
    private static func testRestartPresentation() {
        let fixture = routeFixture()
        let projects = fixture.projects
        let renders = fixture.renders
        let archive = fixture.archive
        func restart(
            _ outcome: RotorFSConnectionInterruptionMountOutcome,
            eventID: UUID = uuid(90)
        ) -> RotorFSConnectionInterruption {
            RotorFSConnectionInterruption(
                eventID: eventID, connectionID: uuid(70),
                occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                previousTransport: "rdma", cause: .agentRestarted,
                mountOutcome: outcome,
                detail: "RotorFS restarted and the volume is still mounted.",
                resumable: false,
                diagnosticReason: .mountAdoptedAtAgentStart)
        }
        let present = mount(
            70, share: projects, state: .failed, mounted: true,
            interruption: restart(.exactPresent))
        // The same event after the user's eject: the outcome carries the
        // news and the cause stays the restart's.
        let ejected = mount(
            70, share: projects, state: .stopped, mounted: false,
            interruption: restart(.exactAbsent))
        let unproved = mount(
            70, share: projects, state: .failed, mounted: false,
            interruption: restart(.unproved))
        let revokedPresent = mount(
            70, share: projects, state: .failed, mounted: true,
            trust: .revoked, interruption: restart(.exactPresent))
        let revokedEjected = mount(
            70, share: projects, state: .stopped, mounted: false,
            trust: .revoked, interruption: restart(.exactAbsent))
        let readOnlyPresent = mount(
            70, share: projects, state: .failed, mounted: true,
            access: .readOnly, interruption: restart(.exactPresent))
        let writeWarning = " Some in-progress changes might not have been saved."
        check(
            present.attentionLine ==
                "RotorFS restarted. Eject it in Finder, then connect again." &&
                present.interruptionWarning ==
                    "RotorFS Connection Needs Attention. RotorFS restarted and \u{201C}Projects\u{201D} is still mounted. Eject it in Finder, then connect again." +
                        writeWarning &&
                readOnlyPresent.interruptionWarning ==
                    "RotorFS Connection Needs Attention. RotorFS restarted and \u{201C}Projects\u{201D} is still mounted. Eject it in Finder, then connect again." &&
                !present.interruptionIsResumable &&
                present.interruptionNeedsAttention,
            "a volume a restart found still mounted says RotorFS restarted and to eject it, never Reconnect")
        check(
            ejected.attentionLine ==
                "RotorFS restarted while this folder was open." &&
                ejected.interruptionWarning ==
                    "RotorFS Connection Was Interrupted. RotorFS restarted while \u{201C}Projects\u{201D} was open. Connect will choose its route again." +
                        writeWarning &&
                !ejected.interruptionNeedsAttention &&
                ejected.offersConnect,
            "after the eject the restart's row says what happened and offers Connect")
        check(
            unproved.attentionLine ==
                "Disconnected unexpectedly. If it is still in Finder, eject it, then connect again." &&
                unproved.interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and RotorFS could not tell whether \u{201C}Projects\u{201D} is still mounted. If it is still in Finder, eject it, then connect again." +
                        writeWarning,
            "a restart that could not read the mount table keeps the unproved sentences")
        check(
            revokedPresent.attentionLine ==
                "Disconnected unexpectedly. Eject it in Finder; pairing with Studio again makes its folders available." &&
                revokedPresent.interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and \u{201C}Projects\u{201D} is still mounted. Eject it in Finder; pairing with Studio again makes its folders available." +
                        writeWarning &&
                revokedEjected.attentionLine ==
                    "Disconnected unexpectedly. Pairing with Studio again makes its folders available." &&
                revokedEjected.interruptionWarning ==
                    "RotorFS Connection Was Interrupted. \u{201C}Projects\u{201D} is no longer mounted. Pairing with Studio again makes its folders available." +
                        writeWarning,
            "a restart under a trust that is gone keeps the trust's sentences, which name the way back")
        let fixtures = [
            present, ejected, unproved, revokedPresent, revokedEjected,
            readOnlyPresent,
        ]
        check(
            fixtures.allSatisfy {
                guard let interruption = $0.interruption else { return false }
                return $0.attentionLine ==
                    RotorFSReportCode.interruptionSentence(
                        interruption, trustRemoved: $0.trustWasRemoved,
                        mac: $0.peerName)
            },
            "the row reads the restart's sentence from the report catalog's one writer")
        check(
            RotorFSReportCode.matching(present.attentionLine ?? "")?.code ==
                "RFS-162" &&
                RotorFSReportCode.matching(ejected.attentionLine ?? "")?.code ==
                    "RFS-163" &&
                RotorFSReportCode.matching(
                    present.interruptionWarning ?? "")?.code == "RFS-164" &&
                RotorFSReportCode.matching(
                    ejected.interruptionWarning ?? "")?.code == "RFS-165" &&
                RotorFSReportCode.matching(
                    readOnlyPresent.interruptionWarning ?? "")?.code ==
                    "RFS-164" &&
                RotorFSReportCode.matching(
                    unproved.attentionLine ?? "")?.code == "RFS-115" &&
                RotorFSReportCode.matching(
                    revokedPresent.attentionLine ?? "")?.code == "RFS-148" &&
                RotorFSReportCode.matching(
                    revokedEjected.attentionLine ?? "")?.code == "RFS-150",
            "every restart sentence carries its own report code")
        check(
            fixtures.compactMap(\.interruptionWarning)
                .allSatisfy {
                    !$0.contains("Reconnect") &&
                        !$0.contains("RotorFS unmounted")
                },
            "no restart warning offers Reconnect or claims RotorFS unmounted the volume")

        // The rows, as the card draws them.
        var snapshot = fixture.snapshot
        snapshot.mounts = [present]
        let presentRow = snapshot.macCards()[0].folders.first {
            $0.shareID == projects.id
        }
        snapshot.mounts = [ejected]
        let ejectedRow = snapshot.macCards()[0].folders.first {
            $0.shareID == projects.id
        }
        check(
            presentRow?.attentionLine == present.attentionLine &&
                presentRow?.interruptionWarning ==
                    present.interruptionWarning &&
                presentRow?.offersReconnect == false &&
                presentRow?.offersConnect == false &&
                presentRow?.mustEjectToDisconnect == true &&
                presentRow?.canDismissInterruption == true &&
                ejectedRow?.attentionLine == ejected.attentionLine &&
                ejectedRow?.offersConnect == true &&
                ejectedRow?.offersReconnect == false,
            "the restart's folder row offers no verb while the volume stands and Connect once it is ejected")

        // Folders waiting on an eject: mounted, not connected, and not a
        // volume a Reconnect can resume.
        let resumable = mount(
            71, share: renders, state: .failed, mounted: true,
            interruption: RotorFSConnectionInterruption(
                eventID: uuid(91), connectionID: uuid(71),
                occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                previousTransport: "rdma", cause: .transportLost,
                mountOutcome: .exactPresent,
                detail: "The exact mount is still present.",
                resumable: true, diagnosticReason: .relayEnded))
        let connected = mount(
            72, share: archive, state: .running, mounted: true,
            transport: .rdma)
        let stoppedMounted = mount(
            73, share: renders, state: .stopped, mounted: true,
            transport: .rdma)
        // A press in flight: the Agent stamps the interruption
        // unresumable while the resume runs, and the row says
        // Reconnecting, so the count must not call it one to eject.
        let reconnecting = mount(
            74, share: archive, state: .starting, mounted: true,
            interruption: RotorFSConnectionInterruption(
                eventID: uuid(92), connectionID: uuid(74),
                occurredAt: Date(timeIntervalSince1970: 1_700_000_042),
                previousTransport: "rdma", cause: .transportLost,
                mountOutcome: .exactPresent,
                detail: "The exact mount is still present.",
                resumable: false, diagnosticReason: .relayEnded))
        var inFlight = fixture.snapshot
        inFlight.mounts = [reconnecting]
        let inFlightCard = inFlight.macCards()[0]
        var mixed = fixture.snapshot
        mixed.mounts = [present, resumable, connected]
        let mixedCard = mixed.macCards()[0]
        var waiting = fixture.snapshot
        waiting.mounts = [present, stoppedMounted]
        let waitingCard = waiting.macCards()[0]
        var oneWaiting = fixture.snapshot
        oneWaiting.mounts = [present]
        let oneWaitingCard = oneWaiting.macCards()[0]
        var none = fixture.snapshot
        none.mounts = [ejected]
        let noneCard = none.macCards()[0]
        check(
            mixedCard.mountedVolumeCount == 3 &&
                mixedCard.foldersToEject == 1 &&
                waitingCard.foldersToEject == 2 &&
                oneWaitingCard.foldersToEject == 1 &&
                noneCard.foldersToEject == 0 &&
                inFlightCard.folders.first(where: {
                    $0.mount?.id == uuid(74)
                })?.isReconnecting == true &&
                inFlightCard.foldersToEject == 0,
            "a folder waits on an eject when it is mounted, not connected, not reconnecting and not resumable")
        check(
            RotorFSMacRoute.openFoldersLine(0, toEject: 1) ==
                "1 folder to eject" &&
                RotorFSMacRoute.openFoldersLine(0, toEject: 3) ==
                    "3 folders to eject" &&
                RotorFSMacRoute.openFoldersLine(0, toEject: 0) ==
                    "No folders open" &&
                RotorFSMacRoute.openFoldersLine(1, toEject: 2) ==
                    "1 folder open" &&
                RotorFSMacRoute.openFoldersLine(2, toEject: 1) ==
                    "2 folders open" &&
                mixedCard.route.map {
                    RotorFSMacRoute.openFoldersLine(
                        $0.openFolders, toEject: mixedCard.foldersToEject)
                } == "1 folder open" &&
                waitingCard.route.map {
                    RotorFSMacRoute.openFoldersLine(
                        $0.openFolders, toEject: waitingCard.foldersToEject)
                } == "2 folders to eject" &&
                oneWaitingCard.route.map {
                    RotorFSMacRoute.openFoldersLine(
                        $0.openFolders, toEject: oneWaitingCard.foldersToEject)
                } == "1 folder to eject",
            "while no folder is open, the line counts the folders waiting on an eject; an open folder outranks them")
    }

    private static func testShareRecoveryPresentation() {
        let interruptedAt = Date(timeIntervalSince1970: 1_700_000_041)
        let now = interruptedAt.addingTimeInterval(20)
        func row(available: Bool, observedAt: Date, state: RotorFSRunState = .failed,
                 resumable: Bool = true, pending: Bool = false,
                 listed: Bool = true, reconnectsAutomatically: Bool = false,
                 error: RotorFSActionErrorPresentation? = nil) -> RotorFSMacFolderRow {
            let share = RotorFSRemoteSharePresentation(
                id: uuid(30), name: "Projects", port: 19_820, access: .readOnly,
                desiredState: available ? .running : .stopped,
                available: available, detail: available ? nil : "The share is stopped.")
            let connection = mount(
                60, share: share, state: state, mounted: true,
                interruption: RotorFSConnectionInterruption(
                    eventID: uuid(80), connectionID: uuid(60), occurredAt: interruptedAt,
                    previousTransport: "rdma", cause: .transportLost,
                    mountOutcome: .exactPresent,
                    detail: "The session ended.", resumable: resumable,
                    diagnosticReason: .extensionTerminalReport,
                    reconnectsAutomatically: reconnectsAutomatically))
            return RotorFSUISnapshot.folderRows(
                catalog: RotorFSCatalogPresentation(
                    observedAt: observedAt, shares: listed ? [share] : []),
                mounts: [connection], macID: "studio", macDisplayName: "Studio",
                trustID: connection.peerTrustID, isOnline: true, allowsActions: true,
                allowsRecordActions: true,
                pending: pending ? [.init(trustID: connection.peerTrustID, shareID: share.id)] : [],
                errors: error.map { [.init(trustID: connection.peerTrustID, shareID: share.id): $0] } ?? [:],
                now: now)[0]
        }
        let stopped = row(available: false, observedAt: now)
        check(!stopped.offersReconnect && stopped.attentionLine == "The share is stopped." &&
                stopped.interruptionWarning?.contains("when Studio shares it again") == true,
              "a stopped share explains why Reconnect is unavailable in both the row and its help")
        let available = row(available: true, observedAt: now)
        check(available.offersReconnect && available.attentionLine == nil &&
                available.recoveryLine == "The folder is available again. Reconnect to use it." &&
                available.accessibilitySummary.contains("The folder is available again"),
              "a catalog received after interruption announces availability without claiming the volume is connected")
        // While RotorFS's own attempts are still coming, the news names no
        // press: the attempts will take the folder the Mac serves again.
        let automatic = row(available: true, observedAt: now,
                            reconnectsAutomatically: true)
        check(automatic.isReconnecting &&
                automatic.statusLine == RotorFSMacFolderRow.reconnectingTitle &&
                automatic.recoveryLine == nil &&
                automatic.attentionLine ==
                    "Disconnected unexpectedly. RotorFS keeps trying to reconnect it." &&
                automatic.interruptionWarning?.hasPrefix(
                    "RotorFS Connection Was Interrupted.") == true &&
                automatic.offersReconnect,
              "a catalog that serves the folder again while RotorFS keeps trying reads as reconnecting, not as a press to make")
        let previousFailure = row(available: true, observedAt: now,
            error: RotorFSActionErrorPresentation(code: "connection_failed", step: "connection_reconnect",
                message: "The share is stopped.", recovery: "Review the folder's status, then reconnect."))
        check(previousFailure.recoveryLine != nil && previousFailure.attentionLine ==
                "Last reconnect attempt: The share is stopped.",
              "a failed attempt is labelled as history when newer catalog evidence says the share is available")
        let dropped = row(available: true, observedAt: now, listed: false)
        check(!dropped.offersReconnect && dropped.attentionLine == "No longer shared by Studio.",
              "a fresh catalog that removes the share also withdraws Reconnect")
        let priorErrors = [
            RotorFSActionErrorPresentation(
                code: "peer_unreachable", step: "connection_reconnect",
                message: "Studio is unreachable.", recovery: "Try again."),
            RotorFSActionErrorPresentation(
                code: "fskit_not_enabled", step: "connection_reconnect",
                message: "Finder integration is not enabled.", recovery: "Open System Settings.",
                remedy: .openFileSystemExtensionsSettings),
        ]
        for error in priorErrors {
            for listed in [true, false] {
                let current = row(available: false, observedAt: now, listed: listed, error: error)
                let explanation = listed ? "The share is stopped." : "No longer shared by Studio."
                check(!current.offersReconnect && current.attentionLine == explanation &&
                        current.activeError == nil && current.attentionRemedy == nil &&
                        current.accessibilitySummary.contains(explanation),
                      "a fresh unavailable or removed share supersedes the previous attempt and its remedy")
                let stale = row(available: false, observedAt: now.addingTimeInterval(-60),
                                listed: listed, error: error)
                check(stale.offersReconnect && stale.activeError == error &&
                        stale.attentionLine == error.message && stale.attentionRemedy == error.remedy,
                      "expired catalog evidence does not hide a failed attempt or its remedy")
            }
        }
        for observedAt in [interruptedAt.addingTimeInterval(-1), now.addingTimeInterval(-60), now.addingTimeInterval(1)] {
            let unknown = row(available: false, observedAt: observedAt)
            check(unknown.offersReconnect && unknown.recoveryLine == nil,
                  "old or future catalog evidence cannot fence a manual reconnect")
        }
        for pending in [false, true] {
            let starting = row(available: true, observedAt: now, state: .starting,
                               resumable: false, pending: pending)
            check(starting.isReconnecting && starting.attentionLine == nil &&
                    starting.interruptionWarning == nil && starting.recoveryLine == nil,
                  "an accepted resume with resumable false shows progress without RFS-113 or eject advice")
        }
        let pressed = row(available: false, observedAt: now, pending: true)
        check(pressed.attentionLine == nil && pressed.interruptionWarning == nil,
              "a pending reconnect does not repeat the previous catalog warning")
        let stranded = row(available: true, observedAt: now, resumable: false)
        check(!stranded.offersReconnect && stranded.recoveryLine == nil &&
                stranded.attentionLine?.contains("Eject it in Finder") == true,
              "a genuinely stranded volume retains its eject recovery")
    }

    private static func testMacsViewProjection() {
        check(
            RotorFSRunState.starting.connectionTitle == "Connecting…" &&
                RotorFSRunState.running.connectionTitle == "Connected" &&
                RotorFSRunState.stopping.connectionTitle == "Disconnecting…" &&
                RotorFSRunState.stopped.connectionTitle == "Not connected" &&
                RotorFSRunState.failed.connectionTitle == "Needs attention",
            "a connection is Connected or Not connected, never Running or Stopped")
        check(
            RotorFSRunState.starting.title == "Starting" &&
                RotorFSRunState.running.title == "Sharing" &&
                RotorFSRunState.stopping.title == "Stopping" &&
                RotorFSRunState.stopped.title == "Not sharing" &&
                RotorFSRunState.failed.title == "Needs attention",
            "a share is Sharing or Not Sharing")
        check(
            RotorFSFileSystemExtensionState.requiresApproval.title ==
                "Needs approval",
            "an approval the user still owes is Needs approval")

        // The families resolve through the types this Mac's macOS declares
        // for each model code, so the codes are ones every supported macOS
        // knows.
        let families: [(String?, RotorFSMacFamily, String)] = [
            ("Mac15,14", .macStudio, "macstudio"),
            ("Mac16,9", .macStudio, "macstudio"),
            ("Mac16,7", .macBook, "macbook"),
            ("Mac17,2", .macBook, "macbook"),
            ("Mac16,10", .macMini, "macmini"),
            ("Mac14,8", .macPro, "macpro.gen3"),
            ("iMac21,1", .iMac, "desktopcomputer"),
        ]
        for (code, family, symbol) in families {
            check(
                RotorFSMacFamily(modelCode: code) == family &&
                    family.symbolName == symbol &&
                    RotorFSMacFamily.modelType(code)
                        .map { $0.isDeclared } == true,
                "the model code \(code ?? "nil") is a declared \(symbol)")
        }
        // A newer model this macOS does not declare, a marketing name,
        // another device's code, a virtual Mac, and no
        // code at all are each a Mac of no family it knows, with no model
        // type: the picture is macOS's generic Mac.
        for code in [
            "Mac99,1", "Mac Studio (2025)", "iPhone15,2", "VirtualMac2,1",
            "", nil,
        ] as [String?] {
            check(
                RotorFSMacFamily(modelCode: code) == .mac &&
                    RotorFSMacFamily.modelType(code) == nil &&
                    RotorFSMacFamily.mac.symbolName == "desktopcomputer",
                "the model code \(code ?? "nil") is a Mac of no known family")
        }
        check(RotorFSMacFamily.macType?.isDeclared == true,
              "macOS declares the generic Mac whose picture an unknown model draws")

        check(
            RotorFSActionErrorPresentation(
                code: "peer_unavailable", step: "peer_trust",
                message: "m", recovery: "r").stepTitle == "Pair with the Mac",
            "a failed trust-only verb names its step")
        // Every step the store hands `runServiceAction` or
        // `removeConfiguredItem` has a title here, so a typo between the
        // store's literal and this table cannot pass as a step title.
        for (step, title) in [
            ("identity_creation", "Create the RotorFS identity"),
            ("helper_authentication", "Verify the RotorFS installation"),
            ("share_creation", "Create the shared folder"),
            ("share_access", "Change shared-folder access"),
            ("share_start", "Share the folder"),
            ("share_stop", "Stop sharing the folder"),
            ("share_removal", "Remove the shared folder"),
            ("peer_trust", "Pair with the Mac"),
            ("peer_connect_share", "Connect to the shared folder"),
            ("connection", "Mount the shared folder"),
            ("connection_failure_dismissal", "Dismiss the failure warning"),
            ("connection_interruption_dismissal",
             "Dismiss the interruption warning"),
            ("connection_removal", "Forget the connection"),
            ("trust_revocation", "Unpair the Mac"),
            ("configuration_reset", "Reset RotorFS"),
        ] {
            check(
                RotorFSActionErrorPresentation(
                    code: "service_action_failed", step: step,
                    message: "m", recovery: "r").stepTitle == title,
                "the step \(step) is titled \(title)")
        }
        let unknownStep = RotorFSActionErrorPresentation(
            code: "service_action_failed", step: "share_strat",
            message: "m", recovery: "r")
        check(
            unknownStep.stepTitle == "Complete the operation" &&
                unknownStep.diagnosticDescription ==
                    "Complete the operation (share_strat · service_action_failed)\nm\nr",
            "a step the models do not know falls back, and the report carries the raw step")

        let projects = RotorFSRemoteSharePresentation(
            id: uuid(101), name: "Projects", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)
        let renders = RotorFSRemoteSharePresentation(
            id: uuid(102), name: "Renders", port: 19_822,
            access: .readOnly, desiredState: .running,
            available: true, detail: nil)
        let paused = RotorFSRemoteSharePresentation(
            id: uuid(104), name: "Paused", port: 19_823,
            access: .readOnly, desiredState: .stopped,
            available: false, detail: nil)
        let archive = RotorFSRemoteSharePresentation(
            id: uuid(103), name: "Archive", port: 19_824,
            access: .readOnly, desiredState: .running,
            available: true, detail: nil)
        let catalog = RotorFSCatalogPresentation(
            observedAt: Date(timeIntervalSince1970: 1_700_000_500),
            shares: [projects, renders, paused])
        check(
            RotorFSCatalogPresentation(RotorFSPeerCatalogSnapshot(
                observedAt: catalog.observedAt,
                shares: [RotorFSRemoteShare(
                    id: projects.id, name: "Projects", port: 19_821,
                    access: .readWrite, desiredState: .running,
                    available: true, unavailableReason: nil)]))
                == RotorFSCatalogPresentation(
                    observedAt: catalog.observedAt, shares: [projects]),
            "a persisted status catalog maps row for row")
        let studio = trustedStudio(catalog: catalog)
        let projectsMount = mount(
            60, share: projects, state: .running, mounted: true)
        let studioPeer = RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil,
            trustedPeerID: studio.id,
            hardwareModel: "Mac17,2")

        var snapshot = RotorFSUISnapshot()
        snapshot.serviceAvailable = true
        snapshot.mountInventoryAvailable = true
        snapshot.trustInventoryAvailable = true
        // The moment this snapshot describes, which is what the age of a
        // route hint is read against.
        snapshot.lastUpdated = Date(timeIntervalSince1970: 1_700_000_410)
        snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil,
            hardwareModel: "Mac15,14")
        snapshot.trustedMacs = [studio]
        snapshot.mounts = [projectsMount]
        snapshot.physicalPeerInventoryAvailable = true
        snapshot.physicalPeers = [studioPeer]
        check(
            snapshot.identity?.hardwareModel == "Mac15,14" &&
                studio.hardwareModel == "Mac17,2",
            "this Mac and a trusted Mac carry their own model codes")

        let code = RotorFSPairingCode.derive(localFingerprint, studioFingerprint)
        let cards = snapshot.macCards()
        check(
            cards.count == 1 && cards[0].kind == .trusted &&
                cards[0].id == studioFingerprint &&
                cards[0].trustID == studio.id &&
                cards[0].discoveryID == studioPeer.id &&
                cards[0].glyph == "macbook",
            "a trusted Mac on the cable is one card keyed by its fingerprint that knows its trust, its peer row, and its hardware")
        check(
            cards[0].isOnline && cards[0].lastSeen == nil &&
                !cards[0].isFaded && cards[0].stateLine == nil &&
                cards[0].trustedSince ==
                    Date(timeIntervalSince1970: 1_700_000_010),
            "an online trusted card reports no Last seen, is not faded, and is dated by its trust")
        check(
            snapshot.macCards() == cards,
            "two projections of one unchanged snapshot are equal, so the views can diff them")
        check(
            code != nil && cards[0].pairingCode == code &&
                cards[0].pairingCodeDisplay ==
                    code.map(RotorFSPairingCode.display) &&
                cards[0].route?.title == "Thunderbolt",
            "a trusted card carries the canonical pairing code, its display form, and the cable as its route")
        check(
            cards[0].allowsFolderActions &&
                cards[0].folderFooter ==
                    "Eject a folder in Finder to disconnect it." &&
                cards[0].mountedVolumeCount == 1 && cards[0].hasCatalog,
            "an online trusted card allows folder actions, counts its mounted folder, and says to eject")
        var noFolders = snapshot
        noFolders.trustedMacs = [trustedStudio(
            catalog: RotorFSCatalogPresentation(
                observedAt: catalog.observedAt, shares: []))]
        noFolders.mounts = []
        // "This Mac" is this Mac everywhere else, so a peer's own card
        // names the peer.
        check(
            noFolders.macCards()[0].folderFooter ==
                "Studio shares no folders yet." &&
                noFolders.macCards()[0].hasCatalog,
            "a trusted Mac serving nothing says so by name, and its card knows its folders were read")
        var neverBrowsed = noFolders
        neverBrowsed.trustedMacs = [trustedStudio(catalog: nil)]
        check(
            !neverBrowsed.macCards()[0].hasCatalog,
            "a Mac whose folders have never been read carries no catalog, so nothing may assert it shares none")
        for stale in [\RotorFSUISnapshot.serviceAvailable,
                      \RotorFSUISnapshot.mountInventoryAvailable,
                      \RotorFSUISnapshot.trustInventoryAvailable] {
            var unsure = snapshot
            unsure[keyPath: stale] = false
            let card = unsure.macCards()[0]
            check(
                card.isOnline && !card.allowsFolderActions &&
                    card.folders.allSatisfy { !$0.offersConnect } &&
                    card.folders[0].canReveal,
                "without the service or a current inventory an online card offers no Connect but still reveals its volume")
        }
        check(
            neverBrowsed.macCards()[0].folderFooter ==
                "No folders known yet.",
            "a trusted Mac whose catalog was never fetched has unknown folders, not none")

        let folders = cards[0].folders
        check(
            folders.map(\.shareID) == [projects.id, renders.id, paused.id] &&
                folders.allSatisfy {
                    $0.presence == .listed && $0.macID == studioFingerprint &&
                        $0.trustID == studio.id && !$0.isFaded
                },
            "folder rows follow the catalog order and belong to their card")
        check(
            folders[0].isMounted && folders[0].canReveal &&
                !folders[0].offersConnect &&
                folders[0].mustEjectToDisconnect &&
                folders[0].ejectCaption == "Eject in Finder to disconnect" &&
                folders[0].statusLine == "Read & write" &&
                folders[0].mountPath == "/Volumes/Projects" &&
                folders[0].attentionLine == nil && !folders[0].needsAttention &&
                folders[0].accessibilitySummary.contains(
                    "Eject in Finder to disconnect"),
            "a mounted folder offers Show in Finder and says to eject, never a switch")
        check(
            folders[0].accessibilitySummary ==
                "Projects, from Studio, Read & write, mounted at /Volumes/Projects, Thunderbolt, Eject in Finder to disconnect" &&
                !folders[1].accessibilitySummary.contains("mounted at"),
            "a mounted row's label speaks the volume's raw path and its route, by the name the drawn surfaces give it, after the status line; a catalog-only row speaks neither")
        check(
            folders[1].mount == nil && folders[1].offersConnect &&
                !folders[1].canReveal && !folders[1].mustEjectToDisconnect &&
                !folders[1].canForget && !folders[1].canClearFailure &&
                folders[1].statusLine == "Read only" &&
                folders[1].connectionTitle == "Not connected" &&
                folders[1].attentionLine == nil,
            "a catalog-only folder offers Connect and nothing else")
        check(
            !folders[2].offersConnect && folders[2].mount == nil &&
                folders[2].statusLine == "Not sharing" &&
                folders[2].accessibilitySummary.contains("Not sharing"),
            "a stopped remote share is listed as Not Sharing and cannot be connected")
        // A folder the other Mac serves no longer, with a connection still
        // saved to it: the row has to say so, and must not offer a Connect
        // the peer is bound to refuse.
        var stoppedWithMount = snapshot
        stoppedWithMount.mounts = [mount(
            62, share: paused, state: .stopped, mounted: false)]
        let stoppedRow = stoppedWithMount.macCards()[0].folders[2]
        check(
            stoppedRow.mount != nil && !stoppedRow.offersConnect &&
                stoppedRow.canForget &&
                stoppedRow.statusLine == "Not sharing",
            "a saved connection to a folder the Mac stopped sharing says Not Sharing and offers no Connect")
        let unavailable = RotorFSRemoteSharePresentation(
            id: uuid(105), name: "Vault", port: 19_825,
            access: .readOnly, desiredState: .running,
            available: false, detail: "The share is not running.")
        var unavailableCatalog = snapshot
        unavailableCatalog.trustedMacs = [trustedStudio(
            catalog: RotorFSCatalogPresentation(
                observedAt: catalog.observedAt, shares: [unavailable]))]
        unavailableCatalog.mounts = []
        let unavailableRow = unavailableCatalog.macCards()[0].folders[0]
        check(
            !unavailableRow.offersConnect &&
                unavailableRow.statusLine == "Unavailable" &&
                unavailableRow.availabilityNote == "The share is not running." &&
                unavailableRow.attentionLine == nil &&
                unavailableRow.accessibilitySummary.contains(
                    "The share is not running."),
            "a catalog row the Mac cannot serve says Unavailable, with the other Mac's reason once, as a quiet note")

        let rendersRow = RotorFSMacFolderRow.ID(
            trustID: studio.id, shareID: renders.id)
        check(
            folders[1].id == rendersRow,
            "a row's identity is its trust and its remote share together")
        let pendingRows = snapshot.macCards(
            pending: [rendersRow])[0].folders
        check(
            pendingRows[1].isPending && !pendingRows[1].offersConnect &&
                pendingRows[1].statusLine == "Connecting…" &&
                !pendingRows[0].isPending && pendingRows[0].canReveal,
            "a Connect in flight marks only its own row and keeps the others interactive")
        let refused = RotorFSActionErrorPresentation(
            code: "fskit_not_enabled", step: "connection",
            message: "RotorFS Finder integration is not enabled.",
            recovery: "Open System Settings.",
            remedy: .openFileSystemExtensionsSettings)
        let erroredRows = snapshot.macCards(
            errors: [rendersRow: refused])[0].folders
        check(
            erroredRows[1].error == refused &&
                erroredRows[1].activeError == refused &&
                erroredRows[1].attentionLine == refused.message &&
                erroredRows[1].attentionRemedy ==
                    .openFileSystemExtensionsSettings &&
                erroredRows[1].needsAttention && erroredRows[1].offersConnect &&
                erroredRows[0].error == nil &&
                erroredRows[0].attentionRemedy == nil,
            "a refused Connect shows its message and its Open System Settings… on its own row, and leaves Connect available")
        let projectsRow = RotorFSMacFolderRow.ID(
            trustID: studio.id, shareID: projects.id)
        // The remedy is on this fixture so that the suppression can be
        // seen at all: a row that keeps an error it is not showing must
        // not offer the button for it either, and only an error that
        // carries one can prove that.
        let timedOut = RotorFSActionErrorPresentation(
            code: "connection_timeout", step: "connection",
            message: "RotorFS saved the connection but did not report the folder ready in time.",
            recovery: "Use Retry.",
            remedy: .openFileSystemExtensionsSettings)
        let connectedRows = snapshot.macCards(
            errors: [projectsRow: timedOut])[0].folders
        check(
            connectedRows[0].isConnected && connectedRows[0].error == timedOut &&
                connectedRows[0].attentionLine == nil &&
                !connectedRows[0].needsAttention &&
                connectedRows[0].statusLine == "Read & write" &&
                !snapshot.macCards(
                    errors: [projectsRow: timedOut])[0].needsAttention,
            "a connection mounted and running outranks a Connect error recorded before the Agent finished")
        check(
            connectedRows[0].activeError == nil &&
                connectedRows[0].attentionRemedy == nil,
            "a connection mounted and running takes away the remedy with the attention line it answered")
        for (state, mounted) in [
            (RotorFSRunState.stopped, false), (.failed, false),
            (.failed, true), (.running, false), (.starting, false),
        ] {
            var unconfirmed = snapshot
            unconfirmed.mounts = [mount(
                60, share: projects, state: state, mounted: mounted)]
            let row = unconfirmed.macCards(
                errors: [projectsRow: timedOut])[0].folders[0]
            check(
                !row.isConnected && row.attentionLine == timedOut.message &&
                    row.needsAttention,
                "a Connect error stays visible while the connection is \(state.title) and \(mounted ? "mounted" : "not mounted")")
        }

        let archiveMount = mount(
            61, share: archive, state: .stopped, mounted: false)
        var dropped = snapshot
        dropped.mounts = [projectsMount, archiveMount]
        let droppedRows = dropped.macCards()[0].folders
        check(
            droppedRows.count == 4 && droppedRows[3].shareID == archive.id &&
                droppedRows[3].name == "Archive" &&
                droppedRows[3].presence == .dropped &&
                droppedRows[3].attentionLine == "No longer shared by Studio." &&
                dropped.macCards()[0].needsAttention,
            "a saved connection missing from a newer catalog is a dropped row that says so")
        // The catalog is this Mac's current word on what that Mac serves,
        // so the row offers no Connect the peer is bound to refuse. What
        // is left to do with it is Forget.
        check(
            !droppedRows[3].offersConnect && droppedRows[3].canForget &&
                droppedRows[3].mount != nil &&
                !droppedRows[3].occupiesSessionOrVolume &&
                droppedRows[0].offersConnect == false &&
                droppedRows[1].offersConnect,
            "a saved connection whose share left a fresh catalog offers no Connect and offers Forget")
        // A dropped row whose volume RotorFS could not prove absent is not
        // a row with nothing left in Finder: it is the row that has to go
        // and look, so Finder can still be pointed at it.
        var unprovedDrop = dropped
        unprovedDrop.mounts = [projectsMount, RotorFSMountPresentation(
            id: uuid(62), peerTrustID: studio.id, remoteShareID: archive.id,
            name: archive.name, peerName: "Studio", shareName: archive.name,
            mountPath: "/Volumes/Archive", access: archive.access,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .failed, mounted: false, transport: nil,
            routeClass: nil, trust: .active,
            detail: nil,
            interruption: RotorFSConnectionInterruption(
                eventID: uuid(63), connectionID: uuid(62),
                occurredAt: Date(timeIntervalSince1970: 1_700_000_040),
                previousTransport: "rdma",
                cause: .supervisingProcessEnded, mountOutcome: .unproved,
                detail: "The mount state could not be inspected.",
                resumable: false,
                diagnosticReason: .sessionEndedWithoutReport))]
        let unprovedRow = unprovedDrop.macCards()[0].folders.first(
            where: { $0.shareID == archive.id })
        check(
            unprovedRow?.presence == .dropped &&
                unprovedRow?.offersConnect == false &&
                unprovedRow?.occupiesSessionOrVolume == false &&
                unprovedRow?.mayNeedEjectToReconnect == true &&
                unprovedRow?.canReveal == true &&
                unprovedRow?.mountPath == "/Volumes/Archive" &&
                unprovedRow?.accessibilitySummary.contains("mounted at") ==
                    false,
            "a dropped row whose volume may still be in Finder keeps its reveal, and its path is drawn without the label calling it mounted")
        var olderCatalog = dropped
        olderCatalog.trustedMacs = [trustedStudio(
            catalog: RotorFSCatalogPresentation(
                observedAt: Date(timeIntervalSince1970: 1_700_000_020),
                shares: [projects, renders]))]
        let olderRows = olderCatalog.macCards()[0].folders
        check(
            olderRows.count == 3 && olderRows[2].shareID == archive.id &&
                olderRows[2].presence == .listed &&
                olderRows[2].attentionLine == nil,
            "a catalog older than the connection cannot drop the folder")
        var noCatalog = dropped
        noCatalog.trustedMacs = [trustedStudio(catalog: nil)]
        let noCatalogRows = noCatalog.macCards()[0].folders
        check(
            noCatalogRows.map(\.shareID) == [projects.id, archive.id] &&
                noCatalogRows.allSatisfy { $0.presence == .listed },
            "without a catalog the saved connections are the folder list")

        var offline = dropped
        offline.physicalPeers = []
        offline.mounts = [archiveMount]
        let offlineCard = offline.macCards()[0]
        check(
            !offlineCard.isOnline && offlineCard.isFaded &&
                offlineCard.kind == .trusted &&
                offlineCard.lastSeen ==
                    Date(timeIntervalSince1970: 1_700_000_400) &&
                offlineCard.stateLine == "Not connected" &&
                offlineCard.folders.count == 4 &&
                offlineCard.folders.allSatisfy {
                    $0.presence == .lastKnown && $0.isFaded &&
                        $0.attentionLine == nil
                } &&
                offlineCard.folders[3].name == "Archive",
            "an offline Mac shows its last-known folders greyed with its last authentication as Last seen")
        // The Agent's route walk tries the cable first and then
        // authenticated TCP over any interface, so the card that is not on
        // the cable still offers the press that would find the network.
        // The folder the other Mac is not serving keeps its own refusal.
        check(
            offlineCard.allowsFolderActions &&
                offlineCard.folderFooter ==
                    "Connect tries the cable first, then the network." &&
                offlineCard.folders.map(\.offersConnect) ==
                    [true, true, false, true] &&
                offlineCard.folders.allSatisfy { !$0.offersReconnect },
            "an off-cable trusted Mac keeps Connect on the folders it can serve, and its footer says what the press tries")
        var offlineEmpty = offline
        offlineEmpty.trustedMacs = [trustedStudio(
            catalog: RotorFSCatalogPresentation(
                observedAt: catalog.observedAt, shares: []))]
        offlineEmpty.mounts = []
        check(
            offlineEmpty.macCards()[0].folders.isEmpty &&
                offlineEmpty.macCards()[0].folderFooter ==
                    "Studio shares no folders yet.",
            "an off-cable card with no rows says what it knows of the folders rather than promising a press it cannot offer")
        var retained = offline
        retained.physicalPeers = [RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .recentlyUnavailable,
            disabledReason: "No longer detected",
            trustedPeerID: studio.id,
            lastSeenAt: Date(timeIntervalSince1970: 1_700_000_900))]
        let retainedCards = retained.macCards()
        check(
            retainedCards.count == 1 && !retainedCards[0].isOnline &&
                retainedCards[0].lastSeen ==
                    Date(timeIntervalSince1970: 1_700_000_900),
            "a Mac that just left the cable reports when it left, not an older authentication")
        // A folder open over authenticated TCP is a live route the cable
        // knows nothing about, so it keeps the Mac online even while a
        // current scan reports no peer at all.
        var reachable = offline
        reachable.mounts = [mount(
            60, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP)]
        check(
            reachable.macCards()[0].isOnline &&
                reachable.macCards()[0].folders[0].presence == .listed &&
                reachable.macCards()[0].allowsFolderActions &&
                reachable.isOnline(studio) && !offline.isOnline(studio) &&
                snapshot.isOnline(studio),
            "a folder open over the network keeps a Mac online without the cable, by the same test the catalog refresh uses")
        // The cable is what an RDMA volume runs over, and a current scan
        // that reports the Mac gone settles the cable: a volume the Agent
        // has not reaped yet cannot answer for it.
        var cableGone = offline
        cableGone.mounts = [projectsMount]
        check(
            !cableGone.isOnline(studio) &&
                !cableGone.macCards()[0].isOnline &&
                cableGone.macCards()[0].route == nil &&
                // Offline is about the route, not about the verbs: the
                // card names no transport and still offers the press that
                // would find one.
                cableGone.macCards()[0].allowsFolderActions &&
                cableGone.macCards()[0].lastSeen ==
                    Date(timeIntervalSince1970: 1_700_000_400),
            "an RDMA volume the Agent has not reaped does not keep an unplugged Mac online")
        var lastKnownMounts = reachable
        lastKnownMounts.mountInventoryStale = true
        check(
            !lastKnownMounts.isOnline(studio),
            "a last-known connection inventory proves no route at all")
        // A scan succeeded once and a later one failed: the peer rows are
        // kept for reading, but a `.ready` row among them no longer proves
        // the cable, so the card is offline with its last-known folders and
        // the catalog refresh leaves the Mac alone.
        var staleScan = dropped
        staleScan.physicalPeerInventoryStale = true
        staleScan.mounts = [archiveMount]
        let staleCard = staleScan.macCards()[0]
        check(
            !staleScan.hasCurrentPhysicalPeerTruth &&
                !staleScan.isOnLink(fingerprint: studioFingerprint) &&
                !staleScan.isOnline(studio) &&
                !staleCard.isOnline && staleCard.isFaded &&
                staleCard.kind == .trusted &&
                staleCard.stateLine == "Not connected" &&
                staleCard.lastSeen ==
                    Date(timeIntervalSince1970: 1_700_000_400) &&
                staleCard.folders.count == 4 &&
                staleCard.folders.allSatisfy { $0.presence == .lastKnown },
            "a Mac a stale scan still lists as ready is offline: the cable may be gone")
        // The scan answers for the cable, and the press does not need the
        // cable. What the verbs need current is the trust they act
        // through and the connections they act on: either one stale takes
        // every folder verb, and the failed scan takes none of them.
        check(
            staleCard.allowsFolderActions &&
                staleCard.folders.map(\.offersConnect) ==
                    [true, true, false, true],
            "a stale scan takes the route from the card, not the verbs from its rows")
        for stale in [\RotorFSUISnapshot.trustInventoryStale,
                      \RotorFSUISnapshot.mountInventoryStale] {
            var staleInventory = staleScan
            staleInventory[keyPath: stale] = true
            let card = staleInventory.macCards()[0]
            check(
                !card.allowsFolderActions &&
                    card.folders.allSatisfy {
                        !$0.offersConnect && !$0.offersReconnect
                    },
                "a stale inventory the folder verbs act through withdraws them")
        }
        staleScan.mounts = [projectsMount]
        check(
            staleScan.isOnline(studio) &&
                staleScan.macCards()[0].isOnline &&
                staleScan.macCards()[0].allowsFolderActions,
            "a running mounted connection is proof of its own when the scan is stale")
        // The retained peer row is still `.ready` after the failed scan,
        // but it no longer proves the cable: a Mac kept online by a
        // connection over the network reports the network — and goes on
        // reporting it once a scan has the Mac on the cable, since that
        // folder's bytes still travel the network.
        let networkMount = mount(
            62, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP)
        var networkStale = staleScan
        networkStale.mounts = [networkMount]
        var networkCurrent = networkStale
        networkCurrent.physicalPeerInventoryStale = false
        check(
            networkStale.isOnline(studio) &&
                !networkStale.isOnLink(fingerprint: studioFingerprint) &&
                networkStale.route(studio)?.title == "Network" &&
                networkStale.macCards()[0].route?.title == "Network" &&
                networkCurrent.isOnLink(fingerprint: studioFingerprint) &&
                networkCurrent.route(studio)?.title == "Network" &&
                networkCurrent.macCards()[0].route?.title == "Network",
            "a Mac reached over the network reports the network whatever the scan says of the cable, since its folder travels the network")
        // The cable is there and this folder is not on it. The row states
        // the fact and offers Use Faster Link, which upgrades the running
        // folder's connection to the cable; the Mac's details say the same
        // of the folder. It needs both halves — a current scan with the
        // Mac on the link, and a live route over the network — so it is
        // not there while the scan is stale.
        let cableBesideNetwork = networkCurrent.macCards()[0]
        let networkRow = cableBesideNetwork.folders.first {
            $0.shareID == projects.id
        }
        check(
            networkCurrent.cableIsAvailable(to: networkMount, of: studio) &&
                // The card is about the Mac, so its sentence names the
                // folder "it" would leave unnamed.
                cableBesideNetwork.fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Thunderbolt is available.", naming: "Projects") &&
                networkRow?.cableIsAvailable == true &&
                networkRow?.fasterLinkLine == "Thunderbolt is available." &&
                // The row upgrades the folder's connection itself: Use Faster Link.
                networkRow?.offersUpgrade == true &&
                networkRow?.attentionLine == nil &&
                networkRow?.statusLine == "Read & write" &&
                !networkStale.cableIsAvailable(to: networkMount, of: studio) &&
                networkStale.macCards()[0].fasterLinkLine == nil &&
                networkStale.macCards()[0].folders.allSatisfy {
                    $0.fasterLinkLine == nil
                },
            "a folder open over the network while a current scan has its Mac on the cable says the cable is available, and says it nowhere else")
        // The same cable on a Thunderbolt port the user turned off for
        // RotorFS: the Mac is still found on it, and the folder stays on
        // the network by the user's own choice. The row says where that
        // choice is, quietly, and offers no Use Faster Link, which would
        // find nothing faster.
        var portsOff = networkCurrent
        portsOff.physicalPeers = portsOff.physicalPeers.map { peer in
            RotorFSPhysicalPeerPresentation(
                id: peer.id, displayName: peer.displayName,
                address: peer.address, fingerprint: peer.fingerprint,
                controlPort: peer.controlPort,
                bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
                mappingState: peer.mappingState,
                disabledReason: peer.disabledReason,
                trustedPeerID: peer.trustedPeerID,
                hardwareModel: peer.hardwareModel,
                lastSeenAt: peer.lastSeenAt, portLabel: peer.portLabel,
                linkCount: peer.linkCount, standaloneLinkCount: 0,
                folderLinkCount: 0)
        }
        let portsOffRow = portsOff.macCards()[0].folders.first {
            $0.shareID == projects.id
        }
        check(
            portsOff.isOnLink(fingerprint: studioFingerprint) &&
                portsOff.portsAreOff(to: networkMount, of: studio) &&
                !portsOff.cableIsAvailable(to: networkMount, of: studio) &&
                !networkCurrent.portsAreOff(to: networkMount, of: studio) &&
                portsOffRow?.portsAreOff == true &&
                portsOffRow?.cableIsAvailable == false &&
                portsOffRow?.fasterLinkLine == RotorFSMacFolderRow.portsOffLine &&
                portsOffRow?.offersUpgrade == false &&
                portsOffRow?.attentionLine == nil &&
                portsOffRow?.statusLine == "Read & write" &&
                portsOff.macCards()[0].route?.title == "Network",
            "a folder on the network because its Mac's cables are on ports that are off for RotorFS says so and offers no upgrade: \(portsOffRow?.fasterLinkLine ?? "nil")")
        // The port that is off is the other Mac's: this Mac's Settings
        // have nothing to change, so the row says whose do.
        var farPortsOff = portsOff
        farPortsOff.physicalPeers = farPortsOff.physicalPeers.map { peer in
            RotorFSPhysicalPeerPresentation(
                id: peer.id, displayName: peer.displayName,
                address: peer.address, fingerprint: peer.fingerprint,
                controlPort: peer.controlPort,
                bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
                mappingState: peer.mappingState,
                disabledReason: peer.disabledReason,
                trustedPeerID: peer.trustedPeerID,
                hardwareModel: peer.hardwareModel,
                lastSeenAt: peer.lastSeenAt, portLabel: peer.portLabel,
                linkCount: peer.linkCount, standaloneLinkCount: 0,
                folderLinkCount: 0,
                links: [RotorFSPeerLink(
                    localPort: "en5",
                    remotePort: RotorFSPeerPort(
                        receptacle: 1, face: "back", slot: "left",
                        linkLayerAddress: "36:00:00:00:00:07", isOff: true),
                    isOffHere: false)])
        }
        let farPortsOffRow = farPortsOff.macCards()[0].folders.first {
            $0.shareID == projects.id
        }
        check(
            farPortsOffRow?.portsAreOff == true &&
                farPortsOffRow?.portsAreOffOnOtherMac == true &&
                farPortsOffRow?.fasterLinkLine ==
                    RotorFSMacFolderRow.portsOffOnOtherMacLine &&
                farPortsOffRow?.offersUpgrade == false &&
                portsOffRow?.portsAreOffOnOtherMac == false,
            "a folder kept off the cable by the other Mac's port says whose port it is: \(farPortsOffRow?.fasterLinkLine ?? "nil")")
        // A Mac the scan has on the cable with no usable link at all, such
        // as one whose RDMA device is not up, has no link the ports could
        // have turned off: the cable reads as available, as it does with
        // every port on, and no row says the ports are off.
        var noUsableLink = networkCurrent
        noUsableLink.physicalPeers = noUsableLink.physicalPeers.map { peer in
            RotorFSPhysicalPeerPresentation(
                id: peer.id, displayName: peer.displayName,
                address: peer.address, fingerprint: peer.fingerprint,
                controlPort: peer.controlPort,
                bridgeMember: peer.bridgeMember, rdmaDevice: peer.rdmaDevice,
                mappingState: peer.mappingState,
                disabledReason: peer.disabledReason,
                trustedPeerID: peer.trustedPeerID,
                hardwareModel: peer.hardwareModel,
                lastSeenAt: peer.lastSeenAt, portLabel: peer.portLabel,
                linkCount: 0, standaloneLinkCount: 0, folderLinkCount: 0)
        }
        check(
            !noUsableLink.portsAreOff(to: networkMount, of: studio) &&
                noUsableLink.cableIsAvailable(to: networkMount, of: studio) ==
                    networkCurrent.cableIsAvailable(to: networkMount, of: studio) &&
                noUsableLink.macCards()[0].folders.allSatisfy {
                    $0.fasterLinkLine != RotorFSMacFolderRow.portsOffLine
                },
            "a Mac with no usable link on the cable was said to be on a port that is off")
        // A connection inventory the Agent could not present is not a live
        // route either, whatever the scan says: the route above names the
        // cable from the scan alone there, the card has withdrawn every
        // folder verb, and a line asking for an eject and a Connect would
        // stand over a row that offers neither.
        var cableOverStaleMounts = networkCurrent
        cableOverStaleMounts.mountInventoryStale = true
        let staleMountsCard = cableOverStaleMounts.macCards()[0]
        check(
            !cableOverStaleMounts.cableIsAvailable(
                to: networkMount, of: studio) &&
                staleMountsCard.fasterLinkLine == nil &&
                !staleMountsCard.allowsFolderActions &&
                staleMountsCard.route?.title == "Thunderbolt" &&
                staleMountsCard.folders.allSatisfy {
                    $0.fasterLinkLine == nil
                },
            "a last-known connection inventory says nothing about the cable, on a card whose folder verbs are already withdrawn")
        // Both ways the line goes: the folder's connection was upgraded to
        // the cable, and the cable went away. A stopped volume over the
        // network is not a live route either, so it carries no line while
        // it waits on its eject.
        var cableInUse = networkCurrent
        cableInUse.mounts = [mount(
            62, share: projects, state: .running, mounted: true,
            transport: .rdma)]
        var cableUnplugged = networkCurrent
        cableUnplugged.physicalPeers = []
        var networkStopped = networkCurrent
        networkStopped.mounts = [mount(
            62, share: projects, state: .stopped, mounted: true,
            transport: .authenticatedTCP)]
        // A card whose trust is not active says nothing about the cable
        // either: what the line asks for ends in a Connect that card does
        // not offer.
        var preparingBesideCable = networkCurrent
        preparingBesideCable.trustedMacs = [trustedStudio(
            state: .prepared, catalog: catalog)]
        check(
            cableInUse.macCards()[0].fasterLinkLine == nil &&
                cableInUse.macCards()[0].route?.title == "Thunderbolt" &&
                cableUnplugged.macCards()[0].fasterLinkLine == nil &&
                !cableUnplugged.isOnLink(fingerprint: studioFingerprint) &&
                networkStopped.macCards()[0].fasterLinkLine == nil &&
                preparingBesideCable.macCards()[0].kind == .pending &&
                preparingBesideCable.macCards()[0].folders.contains {
                    $0.mount?.transport == .authenticatedTCP
                } &&
                preparingBesideCable.macCards()[0].fasterLinkLine == nil,
            "the line goes once the folder runs over the cable, once the cable is gone, and is never on a volume waiting for its eject or on a card whose trust is not active")
        // The network has names of its own once a session proved the link
        // it ran over. The best-ranked link wins where two live routes
        // disagree, so one Mac is named once, and a cable plugged back in
        // under them changes nothing they travel, so it changes no name.
        var overWiFi = networkStale
        overWiFi.mounts = [mount(
            66, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)]
        var overBoth = overWiFi
        overBoth.mounts.append(mount(
            67, share: renders, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .ethernet))
        var overBothOnCable = overBoth
        overBothOnCable.physicalPeerInventoryStale = false
        check(
            overWiFi.route(studio)?.title == "Wi-Fi" &&
                overWiFi.macCards()[0].route?.title == "Wi-Fi" &&
                overBoth.route(studio)?.title == "Ethernet" &&
                overBoth.macCards()[0].route?.title == "Ethernet" &&
                overBothOnCable.route(studio)?.title == "Ethernet" &&
                overBothOnCable.macCards()[0].route?.title == "Ethernet",
            "a network route is named by the link it proved, the best-ranked link speaks where two disagree, and a cable the folders do not travel renames neither")
        // Ethernet reaching a Mac whose folder runs over Wi-Fi is the
        // cable's statement one rank down, and it rests on the one wired
        // proof the Connections view receives: the newest route hint, which the
        // background browse rewrites every fifteen seconds over a walk
        // that tries wired routes first. So a Mac whose last authenticated
        // contact ran over Ethernet says so; one whose last contact ran
        // over Wi-Fi says nothing, and neither does a remembered cable,
        // which the scan answers for.
        let wifiMount = mount(
            66, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)
        let ethernetStudio = trustedStudio(
            catalog: catalog, lastAuthenticatedLinkClass: .ethernet)
        var wiredBesideWiFi = overWiFi
        wiredBesideWiFi.trustedMacs = [ethernetStudio]
        let wiredCard = wiredBesideWiFi.macCards()[0]
        let wiredRow = wiredCard.folders.first { $0.shareID == projects.id }
        check(
            wiredBesideWiFi.ethernetIsAvailable(
                to: wifiMount, of: ethernetStudio) &&
                wiredRow?.ethernetIsAvailable == true &&
                wiredRow?.cableIsAvailable == false &&
                wiredRow?.fasterLinkLine ==
                    "Ethernet is available." &&
                wiredCard.fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Ethernet is available.", naming: "Projects") &&
                wiredRow?.attentionLine == nil &&
                wiredCard.route?.title == "Wi-Fi" &&
                wiredRow?.accessibilitySummary.contains(
                    RotorFSMacFolderRow.ethernetAvailableLine) == true,
            "a folder running over Wi-Fi to a Mac whose last authenticated route was Ethernet says Ethernet is available, and says it as the row's own quiet line")
        for remembered in [RotorFSLinkClass.wifi, .thunderbolt, .unknown] {
            var otherLink = overWiFi
            otherLink.trustedMacs = [trustedStudio(
                catalog: catalog, lastAuthenticatedLinkClass: remembered)]
            check(
                otherLink.macCards()[0].fasterLinkLine == nil,
                "only a Mac whose newest authenticated route is Ethernet says Ethernet is available")
        }
        // The browse bounds how old that proof can be only while the
        // browses are answering. One that has stopped writing newer hints
        // — the wire pulled with nothing else to reach the Mac over, or
        // the App holding its background refreshes back — leaves a hint
        // that ages, and a remembered wired route is not a route that is
        // there. Nothing authenticated at all says nothing either.
        var staleWiredProof = wiredBesideWiFi
        staleWiredProof.lastUpdated = Date(
            timeIntervalSince1970: 1_700_000_400 +
                RotorFSUISnapshot.wiredRouteProofInterval)
        var freshWiredProof = wiredBesideWiFi
        freshWiredProof.lastUpdated = Date(
            timeIntervalSince1970: 1_700_000_400 +
                RotorFSUISnapshot.wiredRouteProofInterval - 1)
        var neverAuthenticated = wiredBesideWiFi
        neverAuthenticated.trustedMacs = [RotorFSTrustedMacPresentation(
            id: ethernetStudio.id, displayName: ethernetStudio.displayName,
            fingerprint: ethernetStudio.fingerprint, state: .active,
            createdAt: ethernetStudio.createdAt,
            activatedAt: ethernetStudio.activatedAt, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, activeSessionCount: 0,
            sessionTransports: [], sessionInventoryStale: false,
            hardwareModel: ethernetStudio.hardwareModel, catalog: catalog,
            lastAuthenticatedAt: nil,
            lastAuthenticatedLinkClass: .ethernet)]
        check(
            !staleWiredProof.ethernetIsAvailable(
                to: wifiMount, of: ethernetStudio) &&
                staleWiredProof.macCards()[0].fasterLinkLine == nil &&
                freshWiredProof.macCards()[0].fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Ethernet is available.", naming: "Projects") &&
                neverAuthenticated.macCards()[0].fasterLinkLine == nil,
            "a wired route hint no browse has replaced in three intervals stops being called available, and a Mac with no authenticated route never was")
        // A Mac on Ethernet or Wi-Fi with no folder open is online while
        // a route to it has just answered on that link, and is named by
        // the link. Nothing scans the network as the scan scans the cable,
        // so the newest route hint is the whole of the evidence: one that
        // has aged, one that never was, and one for the cable, which the
        // scan answers for, put no Mac online.
        func idle(_ snapshot: RotorFSUISnapshot) -> RotorFSUISnapshot {
            var idle = snapshot
            idle.mounts = []
            return idle
        }
        let idleWired = idle(freshWiredProof)
        var idleWiFi = idleWired
        idleWiFi.trustedMacs = [trustedStudio(
            catalog: catalog, lastAuthenticatedLinkClass: .wifi)]
        var idleCable = idleWired
        idleCable.trustedMacs = [trustedStudio(
            catalog: catalog, lastAuthenticatedLinkClass: .thunderbolt)]
        let idleNever = idle(neverAuthenticated)
        check(
            idleWired.isOnline(ethernetStudio) &&
                idleWired.networkProof(ethernetStudio) == .ethernet &&
                idleWired.route(ethernetStudio)?.title == "Ethernet" &&
                idleWired.route(ethernetStudio)?.link == .ethernet &&
                idleWired.route(ethernetStudio)?.openFolders == 0 &&
                idleWired.macCards()[0].isOnline &&
                idleWired.macCards()[0].route?.title == "Ethernet" &&
                idleWiFi.macCards()[0].isOnline &&
                idleWiFi.macCards()[0].route?.title == "Wi-Fi",
            "a Mac with no folder open is online while a route to it has just answered over the network, and is named by that link")
        check(
            !idleWired.isOnline(ethernetStudio, countingNetworkProof: false),
            "the network answer is the one arm the background browse can leave out, as it does with the network look off")
        check(
            !idle(staleWiredProof).isOnline(ethernetStudio) &&
                idle(staleWiredProof).route(ethernetStudio) == nil &&
                !idle(staleWiredProof).macCards()[0].isOnline &&
                !idleNever.isOnline(idleNever.trustedMacs[0]) &&
                !idleCable.isOnline(idleCable.trustedMacs[0]) &&
                idleCable.networkProof(idleCable.trustedMacs[0]) == nil,
            "a route hint that has aged, one that never was and one for the cable put no Mac online")
        // The folder's own route has to be Wi-Fi by its own proof: a route
        // whose link nothing named reads Network, and Ethernet cannot be
        // called faster than a link nobody named. A folder already on
        // Ethernet is where the line asks the reader to get to.
        for running in [RotorFSLinkClass.ethernet, .unknown] {
            var alreadyThere = overWiFi
            alreadyThere.trustedMacs = [ethernetStudio]
            alreadyThere.mounts = [mount(
                66, share: projects, state: .running, mounted: true,
                transport: .authenticatedTCP, routeClass: running)]
            check(
                alreadyThere.macCards()[0].fasterLinkLine == nil,
                "a folder that is not running over Wi-Fi is offered no wired link")
        }
        // The cable wins where both are there: one eject and Connect is
        // the whole remedy either way, and the cable is the faster of the
        // two. A stopped volume waiting on its eject is not a live route,
        // so it says neither.
        var cableOverWiFi = networkCurrent
        cableOverWiFi.trustedMacs = [ethernetStudio]
        cableOverWiFi.mounts = [wifiMount]
        var wiredOverStopped = wiredBesideWiFi
        wiredOverStopped.mounts = [mount(
            66, share: projects, state: .stopped, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)]
        var wiredBesidePrepared = wiredBesideWiFi
        wiredBesidePrepared.trustedMacs = [trustedStudio(
            state: .prepared, catalog: catalog,
            lastAuthenticatedLinkClass: .ethernet)]
        check(
            cableOverWiFi.cableIsAvailable(to: wifiMount, of: ethernetStudio) &&
                cableOverWiFi.ethernetIsAvailable(
                    to: wifiMount, of: ethernetStudio) &&
                cableOverWiFi.macCards()[0].fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Thunderbolt is available.", naming: "Projects") &&
                wiredOverStopped.macCards()[0].fasterLinkLine == nil &&
                wiredBesidePrepared.macCards()[0].fasterLinkLine == nil,
            "the cable's sentence wins where both links are there, and a volume waiting on its eject or a trust still being prepared says neither")
        // A folder newly opened over the cable beside one still running
        // over Ethernet: the current scan that has the Mac on the cable
        // makes that RDMA volume the cable's own traffic, and the cable
        // names the Mac first, as it does wherever a route uses it.
        var cableBesideEthernet = overBothOnCable
        cableBesideEthernet.mounts.append(mount(
            69, share: projects, state: .running, mounted: true,
            transport: .rdma))
        check(
            cableBesideEthernet.route(studio)?.title == "Thunderbolt",
            "a folder running over the cable names the cable ahead of one still running over Ethernet")
        var overUnnamedLink = networkStale
        overUnnamedLink.mounts = [mount(
            68, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .unknown)]
        check(
            overUnnamedLink.route(studio)?.title == "Network" &&
                overUnnamedLink.macCards()[0].route?.title == "Network",
            "a route whose link nothing named is the network with no name")
        // A volume left in Finder after its connection stopped is not a
        // route: it waits on an eject, and the running network connection
        // is what reaches the Mac. A running RDMA one names the cable only
        // where the cable is still open to question: the route reads the
        // connections that keep the Mac online, so a current scan with the
        // Mac gone settles it there too.
        let strandedCableMount = mount(
            63, share: archive, state: .stopped, mounted: true,
            transport: .rdma)
        var strandedBesideNetwork = reachable
        strandedBesideNetwork.mounts = [networkMount, strandedCableMount]
        var cableRunning = strandedBesideNetwork
        cableRunning.mounts.append(mount(
            64, share: renders, state: .running, mounted: true,
            transport: .rdma))
        var cableRunningStaleScan = cableRunning
        cableRunningStaleScan.physicalPeerInventoryStale = true
        // The store's own summary of the Mac lists the transport of every
        // running mounted connection, the unreaped RDMA one included; the
        // route must not read the cable off that summary after refusing
        // the mount itself.
        let studioSummed = trustedStudio(
            catalog: catalog, sessionTransports: [.rdma, .authenticatedTCP])
        var cableRunningSummed = cableRunning
        cableRunningSummed.trustedMacs = [studioSummed]
        check(
            strandedBesideNetwork.isOnline(studio) &&
                strandedBesideNetwork.route(studio)?.title == "Network" &&
                strandedBesideNetwork.macCards()[0].route?.title == "Network" &&
                cableRunning.route(studio)?.title == "Network" &&
                cableRunning.macCards()[0].route?.title == "Network" &&
                cableRunningSummed.route(studioSummed)?.title == "Network" &&
                cableRunningSummed.macCards()[0].route?.title == "Network" &&
                cableRunningStaleScan.route(studio)?.title == "Thunderbolt" &&
                cableRunningStaleScan.macCards()[0].route?.title ==
                    "Thunderbolt",
            "a stopped volume still in Finder names no route beside a running network connection; an unreaped RDMA one names the cable only while no current scan denies it, whatever the Mac's own transport summary lists")
        // The other Mac is reading a folder this Mac shares: no scan has
        // the cable, nothing of theirs is in Finder here, and the peer is
        // on an authenticated route all the same. The card names that
        // route rather than saying Not connected while the bytes move.
        func servedShare(
            transport: RotorFSTransport, trustID: UUID = uuid(41),
            available: Bool = true, stale: Bool = false,
            linkClass: RotorFSLinkClass? = nil
        ) -> RotorFSSharePresentation {
            RotorFSSharePresentation(
                id: uuid(30), name: "Renders", path: "/Users/tester/Renders",
                port: 19_820, access: .readOnly, desiredState: .running,
                state: .running, trustedMacs: 1, detail: nil,
                runtimeSessionsAvailable: available,
                runtimeSessionsStale: stale,
                runtimeSessions: [RotorFSRuntimeSessionPresentation(
                    shareID: uuid(30), trustID: trustID,
                    clientFingerprint: studioFingerprint, access: .readOnly,
                    transport: transport, linkClass: linkClass)])
        }
        var served = offline
        served.shares = [servedShare(transport: .authenticatedTCP)]
        let servedCard = served.macCards()[0]
        check(
            served.hasInboundSession(from: studio) &&
                served.inboundSessions(from: studio).count == 1 &&
                served.isOnline(studio) &&
                served.route(studio)?.title == "Network" &&
                servedCard.kind == .trusted && servedCard.isOnline &&
                servedCard.route?.title == "Network" &&
                servedCard.stateLine == nil && !servedCard.isFaded &&
                servedCard.lastSeen == nil,
            "a Mac reading a folder this Mac shares is online over the network, with no cable and nothing of theirs in Finder")
        for (link, title) in [(RotorFSLinkClass.ethernet, "Ethernet"), (.wifi, "Wi-Fi"),
                              (.unknown, "Network")] {
            var classed = served
            classed.shares = [servedShare(transport: .authenticatedTCP, linkClass: link)]
            let cards = classed.macCards()
            check(classed.route(studio)?.title == title &&
                    cards[0].route?.link == link &&
                    classed.route(studio)?.folderLinks.isEmpty == true,
                  "an inbound-only \(title) session names the route in the Connections view without counting a mounted folder")
            classed.shares.append(servedShare(transport: .authenticatedTCP,
                                              linkClass: .ethernet))
            check(classed.route(studio)?.link == .ethernet,
                  "inbound Ethernet ranks ahead of Wi-Fi and unknown")
            classed.shares.append(servedShare(transport: .rdma, linkClass: .wifi))
            check(classed.route(studio)?.link == .thunderbolt,
                  "RDMA ranks ahead of inbound link evidence")
        }
        var overCable = served
        overCable.shares = [servedShare(transport: .rdma)]
        check(
            overCable.isOnline(studio) &&
                overCable.route(studio)?.title == "Thunderbolt" &&
                overCable.macCards()[0].route?.title == "Thunderbolt",
            "an inbound session over RDMA names the cable as its route")
        var staleSessions = served
        staleSessions.shares = [servedShare(
            transport: .authenticatedTCP, stale: true)]
        var unavailableSessions = served
        unavailableSessions.shares = [servedShare(
            transport: .authenticatedTCP, available: false)]
        var otherTrust = served
        otherTrust.shares = [servedShare(
            transport: .authenticatedTCP, trustID: uuid(78))]
        let staleCardBySession = staleSessions.macCards()[0]
        check(
            !staleSessions.hasInboundSession(from: studio) &&
                !staleSessions.isOnline(studio) &&
                staleCardBySession.stateLine == "Not connected" &&
                staleCardBySession.route == nil &&
                !unavailableSessions.isOnline(studio) &&
                !otherTrust.isOnline(studio) &&
                !otherTrust.macCards()[0].isOnline,
            "a stale or unread session inventory, and a session another trust holds, leave the Mac offline")
        // The inbound session proves the Mac without the connection
        // inventory, so a last-known volume must not name the cable behind
        // it: only a current inventory's live connections speak. The scan
        // is stale here too, so the connection inventory is the only thing
        // keeping that running RDMA volume out of the route.
        var strandedByStaleInventory = served
        strandedByStaleInventory.physicalPeerInventoryStale = true
        strandedByStaleInventory.mounts = [mount(
            65, share: archive, state: .running, mounted: true,
            transport: .rdma)]
        strandedByStaleInventory.mountInventoryStale = true
        // The link a last-known volume once proved is last-known too: an
        // inbound session says the Mac is reachable, not how.
        var strandedClassByStaleInventory = strandedByStaleInventory
        strandedClassByStaleInventory.mounts = [mount(
            69, share: archive, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .ethernet)]
        check(
            strandedByStaleInventory.isOnline(studio) &&
                strandedByStaleInventory.route(studio)?.title == "Network" &&
                strandedByStaleInventory.macCards()[0].route?.title == "Network" &&
                strandedClassByStaleInventory.route(studio)?.title == "Network" &&
                strandedClassByStaleInventory.macCards()[0].route?.title ==
                    "Network",
            "a last-known mounted volume names no route, and no link, for a Mac an inbound session proves")

        var neverScanned = dropped
        neverScanned.physicalPeerInventoryAvailable = false
        neverScanned.mounts = [archiveMount]
        check(
            !neverScanned.isOnline(studio) &&
                !neverScanned.macCards()[0].isOnline &&
                snapshot.hasCurrentPhysicalPeerTruth &&
                snapshot.isOnLink(fingerprint: studioFingerprint),
            "peer rows count as the cable only once a scan has completed")
        var strandedOffline = offline
        strandedOffline.mounts = [mount(
            60, share: projects, state: .stopped, mounted: true)]
        let strandedRow = strandedOffline.macCards()[0].folders[0]
        check(
            strandedRow.presence == .lastKnown && strandedRow.canReveal &&
                strandedRow.mustEjectToDisconnect && !strandedRow.offersConnect,
            "an offline Mac's volume left mounted still says to eject and can be revealed")

        let absentInterruption = RotorFSConnectionInterruption(
            eventID: uuid(62), connectionID: projectsMount.id,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
            previousTransport: "rdma",
            cause: .transportLost, mountOutcome: .exactAbsent,
            detail: "The exact mount is absent.",
            resumable: false,
            diagnosticReason: .extensionTerminalReport)
        var interrupted = snapshot
        interrupted.mounts = [mount(
            60, share: projects, state: .stopped, mounted: false,
            interruption: absentInterruption)]
        let interruptedRow = interrupted.macCards()[0].folders[0]
        check(
            interruptedRow.attentionLine ==
                "Disconnected unexpectedly. Connect to open it again." &&
                interruptedRow.offersConnect &&
                interruptedRow.canDismissInterruption &&
                interruptedRow.interruptionWarning?.contains(
                    "Connection Was Interrupted") == true &&
                interruptedRow.statusLine == "Read & write",
            "an interrupted folder shows one sentence and keeps the full warning for help text")
        // The cable comes out: the Mac is offline at once and the Agent
        // records the interruption. The row keeps its sentence and its
        // press, since the route the press walks is not the cable's alone
        // — a row that went plain here would answer the outage with
        // silence on the one card the user is looking at.
        var unplugged = interrupted
        unplugged.physicalPeers = []
        let unpluggedCard = unplugged.macCards()[0]
        check(
            !unpluggedCard.isOnline &&
                unpluggedCard.folders[0].presence == .lastKnown &&
                unpluggedCard.folders[0].isFaded &&
                unpluggedCard.folders[0].attentionLine ==
                    "Disconnected unexpectedly. Connect to open it again." &&
                unpluggedCard.folders[0].offersConnect &&
                !unpluggedCard.folders[0].offersReconnect &&
                unpluggedCard.folders[0].canDismissInterruption &&
                unpluggedCard.needsAttention,
            "an offline Mac's interrupted folder keeps the sentence and the Connect that answers it")
        var unpluggedVolume = unplugged
        unpluggedVolume.mounts = [mount(
            60, share: projects, state: .stopped, mounted: true,
            interruption: RotorFSConnectionInterruption(
                eventID: uuid(63), connectionID: projectsMount.id,
                occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                previousTransport: "rdma",
                cause: .transportLost, mountOutcome: .exactPresent,
                detail: "The exact mount is present.",
                resumable: true,
                diagnosticReason: .extensionTerminalReport))]
        // The volume is still in Finder and RotorFS proved it is the one
        // it mounted, so the sentence names the press that resumes it.
        // The row is `.stopped` rather than `.failed`, which is not an
        // interrupted session's own state, so the verb stays withheld
        // here: the button follows the connection the Agent describes.
        let unpluggedVolumeRow = unpluggedVolume.macCards()[0].folders[0]
        check(
            unpluggedVolumeRow.attentionLine ==
                "Disconnected unexpectedly. Reconnect to use it again." &&
                unpluggedVolume.macCards()[0].needsAttention &&
                unpluggedVolumeRow.mustEjectToDisconnect &&
                !unpluggedVolumeRow.offersReconnect &&
                !unpluggedVolumeRow.offersConnect,
            "an offline Mac's volume left behind names the Reconnect that resumes it")

        for (state, line) in [
            (RotorFSTrustState.prepared, "Pairing incomplete"),
            (.activePendingConfirmation, "Confirming pairing…"),
            (.revoking, "Unpairing…"),
        ] {
            var pendingTrust = snapshot
            pendingTrust.trustedMacs = [trustedStudio(
                state: state, catalog: catalog)]
            let card = pendingTrust.macCards()[0]
            check(
                pendingTrust.macCards().count == 1 &&
                    card.kind == .pending && card.isFaded &&
                    card.stateLine == line && !card.allowsFolderActions &&
                    card.folderFooter == nil && card.pairingCode == code &&
                    card.folders.count == 3 &&
                    card.folders.allSatisfy { !$0.offersConnect } &&
                    card.accessibilitySummary.contains(line),
                "a trust in progress is one faded card without folder actions (\(line))")
        }
        var revoked = snapshot
        revoked.trustedMacs = [trustedStudio(state: .revoked, catalog: nil)]
        revoked.mounts = []
        revoked.physicalPeers = []
        check(
            revoked.macCards().isEmpty,
            "a revoked trust has no card")
        revoked.mounts = [mount(
            61, share: archive, state: .stopped, mounted: false,
            trust: .revoked)]
        let revokedCards = revoked.macCards()
        check(
            revokedCards.count == 1 && revokedCards[0].kind == .pending &&
                revokedCards[0].id == studioFingerprint &&
                revokedCards[0].displayName == "Studio" &&
                revokedCards[0].fingerprint == studioFingerprint &&
                revokedCards[0].glyph == "macbook" &&
                revokedCards[0].trustState == .revoked &&
                revokedCards[0].stateLine == "Unpaired" &&
                revokedCards[0].trustedSince ==
                    Date(timeIntervalSince1970: 1_700_000_020) &&
                revokedCards[0].accessibilitySummary.contains("Unpaired"),
            "a saved connection whose trust was removed keeps a card that says so and knows the Mac")
        check(
            revokedCards[0].folders.count == 1 &&
                revokedCards[0].folders[0].canForget &&
                !revokedCards[0].folders[0].offersConnect &&
                !revokedCards[0].allowsFolderActions &&
                revokedCards[0].pairingCode == nil,
            "a revoked Mac's saved connection can be forgotten and nothing else")
        // The same Mac is on the cable while its old trust is revoked: the
        // discovered card is the Mac, and the revoked trust's saved
        // connection is one of its rows rather than a second card.
        let unclaimedStudioPeer = RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil, trustedPeerID: nil)
        var revokedOnCable = revoked
        revokedOnCable.physicalPeers = [unclaimedStudioPeer]
        let revokedOnCableCards = revokedOnCable.macCards()
        let revokedOnCableRow = revokedOnCableCards.first?.folders.first
        check(
            revokedOnCableCards.count == 1 &&
                revokedOnCableCards[0].kind == .discovered &&
                revokedOnCableCards[0].id == studioFingerprint &&
                revokedOnCableCards[0].isOnline &&
                revokedOnCableCards[0].canTrust &&
                revokedOnCableCards[0].folders.count == 1 &&
                revokedOnCableRow?.shareID == archive.id &&
                revokedOnCableRow?.macID == revokedOnCableCards[0].id &&
                revokedOnCableRow?.trustID == studio.id &&
                revokedOnCableRow?.presence == .lastKnown &&
                revokedOnCableRow?.isFaded == true &&
                revokedOnCableRow?.canForget == true &&
                revokedOnCableRow?.offersConnect == false,
            "a revoked trust's saved connection joins the discovered card of the same Mac, greyed and Forget only")
        // The Mac is trusted again under a new record while the old revoked
        // one still owns a connection: the active trust's card is the Mac.
        let studioAgain = trustedStudio(id: uuid(42), catalog: catalog)
        let projectsAgain = mount(
            62, share: projects, trustID: studioAgain.id,
            state: .running, mounted: true)
        var retrusted = revokedOnCable
        retrusted.trustedMacs = [
            trustedStudio(state: .revoked, catalog: nil), studioAgain,
        ]
        retrusted.mounts = [revoked.mounts[0], projectsAgain]
        let retrustedCards = retrusted.macCards()
        let retrustedRows = retrustedCards.first?.folders ?? []
        check(
            retrustedCards.count == 1 &&
                retrustedCards[0].kind == .trusted &&
                retrustedCards[0].id == studioFingerprint &&
                retrustedCards[0].trustID == studioAgain.id &&
                retrustedCards[0].isOnline &&
                retrustedCards[0].allowsFolderActions &&
                retrustedRows.map(\.shareID) ==
                    [projects.id, renders.id, paused.id, archive.id] &&
                retrustedRows[0].trustID == studioAgain.id &&
                retrustedRows[0].isMounted && retrustedRows[1].offersConnect &&
                retrustedRows[3].trustID == studio.id &&
                retrustedRows[3].presence == .lastKnown &&
                retrustedRows[3].canForget && !retrustedRows[3].offersConnect &&
                retrustedRows[3].macID == studioFingerprint,
            "a revoked trust's saved connection joins the card of the Mac's new trust, after the new trust's own rows")
        // Remove Trust forgets the connections of the trust it removes, so
        // the count the alert takes from the card stops at the card's own
        // trust. The revoked epoch's row sits on the same card and is not
        // one of them.
        check(
            retrustedCards[0].savedConnectionCount == 1 &&
                retrustedRows.filter { $0.mount != nil }.count == 2,
            "the card's saved-connection count is its own trust's, not every saved connection the card carries")
        // The revoked trust's connection points to a share the new trust
        // still advertises: the active share row and the old connection
        // are two rows with distinct ids, and only the old one forgets.
        let projectsRevoked = mount(
            61, share: projects, state: .stopped, mounted: false,
            trust: .revoked)
        retrusted.mounts = [projectsRevoked]
        let sharedRows = retrusted.macCards()[0].folders
        check(
            retrusted.macCards().count == 1 &&
                sharedRows.map(\.shareID) ==
                    [projects.id, renders.id, paused.id, projects.id] &&
                sharedRows[0].id == RotorFSMacFolderRow.ID(
                    trustID: studioAgain.id, shareID: projects.id) &&
                sharedRows[3].id == RotorFSMacFolderRow.ID(
                    trustID: studio.id, shareID: projects.id) &&
                sharedRows[0].id != sharedRows[3].id &&
                sharedRows[0].mount == nil && sharedRows[0].offersConnect &&
                !sharedRows[0].isFaded && !sharedRows[0].canForget &&
                sharedRows[3].mount == projectsRevoked &&
                sharedRows[3].presence == .lastKnown &&
                sharedRows[3].isFaded && sharedRows[3].canForget &&
                !sharedRows[3].offersConnect &&
                sharedRows[3].macID == studioFingerprint,
            "a revoked trust's connection to a share the new trust lists is its own greyed Forget-only row beside the active share row")
        // The same connection while the Mac is on the cable untrusted: the
        // discovered card carries it as its one row.
        var revokedSameShareOnCable = revokedOnCable
        revokedSameShareOnCable.mounts = [projectsRevoked]
        let sameShareCards = revokedSameShareOnCable.macCards()
        check(
            sameShareCards.count == 1 &&
                sameShareCards[0].kind == .discovered &&
                sameShareCards[0].folders.map(\.id) == [
                    RotorFSMacFolderRow.ID(
                        trustID: studio.id, shareID: projects.id),
                ] &&
                sameShareCards[0].folders[0].isFaded &&
                sameShareCards[0].folders[0].canForget &&
                !sameShareCards[0].folders[0].offersConnect,
            "a revoked Mac found on the cable carries its old connection as the discovered card's one row")
        var retrustedOffline = retrusted
        retrustedOffline.physicalPeers = []
        retrustedOffline.mounts = [revoked.mounts[0]]
        check(
            retrustedOffline.macCards().count == 1 &&
                retrustedOffline.macCards()[0].id == studioFingerprint &&
                retrustedOffline.macCards()[0].folders.map(\.shareID) ==
                    [projects.id, renders.id, paused.id, archive.id],
            "off the cable the new trust's card still owns the revoked trust's connection")

        var discovered = snapshot
        discovered.trustedMacs = []
        discovered.mounts = []
        let lab = peer(7)
        discovered.physicalPeers = [lab]
        let labCode = RotorFSPairingCode.derive(localFingerprint, lab.fingerprint)
        let discoveredCards = discovered.macCards()
        check(
            discoveredCards.count == 1 &&
                discoveredCards[0].kind == .discovered &&
                discoveredCards[0].id == lab.fingerprint &&
                discoveredCards[0].displayName == "Mac 7" &&
                discoveredCards[0].fingerprint == lab.fingerprint &&
                discoveredCards[0].discoveryID == lab.id &&
                discoveredCards[0].trustID == nil,
            "a Mac found on the cable is one discovered card keyed by its fingerprint with no trust")
        check(
            discoveredCards[0].isOnline && discoveredCards[0].canTrust &&
                discoveredCards[0].trustDisabledReason == nil &&
                discoveredCards[0].stateLine ==
                    "On the cable · Not paired yet",
            "a discovered Mac on the cable can be trusted and says it is not yet")
        check(
            labCode != nil && discoveredCards[0].pairingCode == labCode,
            "a discovered card shows the code before anyone presses Pair")
        check(
            discoveredCards[0].folders.isEmpty &&
                discoveredCards[0].folderFooter == nil &&
                !discoveredCards[0].allowsFolderActions,
            "a discovered card lists no folders and offers no folder actions")
        check(
            discovered.trustEligibility(of: lab) == (true, nil) &&
                discovered.isOnline(lab),
            "the card's Pair rule is the snapshot's own, for the pairing sheet to share")
        var staleDiscovery = discovered
        staleDiscovery.physicalPeerInventoryStale = true
        let staleFound = staleDiscovery.macCards()[0]
        check(
            staleFound.kind == .discovered && !staleFound.isOnline &&
                staleFound.isFaded && !staleFound.canTrust &&
                staleFound.trustDisabledReason ==
                    RotorFSUISnapshot.staleDiscoveryTrustDisabledReason &&
                staleFound.lastSeen == nil &&
                staleFound.pairingCode == labCode &&
                !staleDiscovery.isOnline(lab) &&
                staleDiscovery.trustEligibility(of: lab) ==
                    (false, RotorFSUISnapshot.staleDiscoveryTrustDisabledReason),
            "a discovered Mac a stale scan lists cannot be trusted until a scan succeeds again")
        var serviceless = discovered
        serviceless.serviceAvailable = false
        let servicelessFound = serviceless.macCards()[0]
        check(
            servicelessFound.isOnline && !servicelessFound.canTrust &&
                servicelessFound.trustDisabledReason ==
                    RotorFSUISnapshot.serviceUnavailableTrustDisabledReason &&
                serviceless.trustEligibility(of: lab) ==
                    (false, RotorFSUISnapshot.serviceUnavailableTrustDisabledReason),
            "a discovered Mac on the cable cannot be trusted without the service that performs the verb")
        serviceless.physicalPeerInventoryStale = true
        check(
            serviceless.macCards()[0].trustDisabledReason ==
                RotorFSUISnapshot.serviceUnavailableTrustDisabledReason,
            "the missing service is named before the stale scan")
        discovered.physicalPeers = [peer(
            8, mapping: .rdmaUnavailable, bridgeMember: "en3", rdmaDevice: nil)]
        let unmapped = discovered.macCards()[0]
        check(
            unmapped.kind == .discovered && !unmapped.canTrust &&
                unmapped.trustDisabledReason ==
                    RotorFSThunderboltPeerMappingState.rdmaUnavailable.title,
            "a discovered Mac without an RDMA map cannot be trusted and says why")
        discovered.physicalPeers = [
            lab,
            RotorFSPhysicalPeerPresentation(
                id: uuid(9), displayName: "Mac 7", address: "fe80::9%en3",
                fingerprint: lab.fingerprint, controlPort: 19_819,
                bridgeMember: nil, rdmaDevice: nil,
                mappingState: .recentlyUnavailable, disabledReason: "gone",
                trustedPeerID: nil,
                lastSeenAt: Date(timeIntervalSince1970: 1_700_000_950)),
        ]
        check(
            discovered.macCards().count == 1 &&
                discovered.macCards()[0].isOnline,
            "a present row and a retained row for the same Mac make one card")
        discovered.physicalPeers = [discovered.physicalPeers[1]]
        let gone = discovered.macCards()[0]
        check(
            gone.kind == .discovered && !gone.isOnline &&
                gone.lastSeen == Date(timeIntervalSince1970: 1_700_000_950) &&
                !gone.canTrust,
            "a discovered Mac that left the cable stays a dimmed card that cannot be trusted")
        discovered.physicalPeers = [lab]
        discovered.identity = nil
        check(
            discovered.macCards()[0].pairingCode == nil,
            "no identity means no pairing code yet")

        var mixed = snapshot
        mixed.physicalPeers = [studioPeer, lab]
        let mixedCards = mixed.macCards()
        check(
            mixedCards.map(\.kind) == [.trusted, .discovered] &&
                mixedCards.map(\.id) == [
                    studioFingerprint, lab.fingerprint,
                ],
            "trusted cards come before discovered ones and a trusted Mac's own peer row makes no second card")

        var orphan = RotorFSUISnapshot()
        orphan.mounts = [RotorFSMountPresentation(
            id: uuid(60), peerTrustID: uuid(77), remoteShareID: projects.id,
            name: "Projects", peerName: "Studio", shareName: "Projects",
            mountPath: "/Volumes/Projects", access: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .running, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .unavailable, detail: nil)]
        let orphanCards = orphan.macCards()
        check(
            orphanCards.count == 1 && orphanCards[0].kind == .pending &&
                orphanCards[0].id == "trust-\(uuid(77).uuidString)" &&
                orphanCards[0].displayName == "Studio" &&
                orphanCards[0].trustID == uuid(77) &&
                orphanCards[0].trustState == .unavailable &&
                orphanCards[0].stateLine == "Pairing status unavailable" &&
                orphanCards[0].pairingCode == nil &&
                orphanCards[0].folders.count == 1 &&
                orphanCards[0].folders[0].canReveal &&
                orphanCards[0].folders[0].mustEjectToDisconnect &&
                !orphanCards[0].folders[0].offersConnect,
            "a mounted connection whose trust record is missing still gets a card whose row can be revealed and ejected")

        var live = RotorFSUISnapshot()
        live.mountInventoryAvailable = true
        check(!live.hasLiveConnection, "nothing live in an empty snapshot")
        live.mountInventoryAvailable = true
        live.mounts = [projectsMount]
        check(live.hasLiveConnection, "a running connection is live")
        // A lost Agent keeps the rows it last described, so without the
        // stale gate a connection that is gone would still read as live.
        live.mountInventoryStale = true
        check(!live.hasLiveConnection,
              "a running connection RotorFS can no longer describe is not live")
        live.mountInventoryStale = false
        live.mounts = [archiveMount]
        check(!live.hasLiveConnection, "a stopped connection is not live")
        let liveSession = RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [RotorFSRuntimeSessionPresentation(
                shareID: uuid(30), trustID: uuid(41),
                clientFingerprint: studioFingerprint, access: .readOnly,
                transport: .rdma)])
        live.shares = [liveSession]
        check(live.hasLiveConnection, "another Mac's session on a share is live")
        live.shares = [liveSession.withStaleRuntimeSessions(
            "Runtime session status is unavailable until RotorFS refreshes.")]
        check(!live.hasLiveConnection,
              "a session carried forward through a status RotorFS could not read is not live")
        live.shares = [liveSession]

        // A refresh that failed keeps the rows it last read and marks them
        // stale. Last known is not now: neither the running connection nor
        // the inbound session may keep the aggregate live while RotorFS
        // cannot say the connection still exists.
        var stale = live
        stale.mounts = [projectsMount]
        stale.shares = [liveSession]
        check(stale.hasLiveConnection,
              "a running connection and an inbound session are live while both inventories are current")
        stale.mountInventoryStale = true
        stale.shares = [liveSession.withStaleRuntimeSessions(nil)]
        check(!stale.hasLiveConnection,
              "stale inventories leave nothing live, even with a running mount and a session on the rows")
        stale.mountInventoryStale = false
        check(stale.hasLiveConnection,
              "the running connection is live again once its inventory is current")
        stale.mounts = []
        check(!stale.hasLiveConnection,
              "a stale share's own inbound session alone does not read as live")
        stale.shares = [liveSession]
        check(stale.hasLiveConnection,
              "a current inbound session reads as live again")
        check(
            snapshot.localDisplayName == nil,
            "the snapshot carries this Mac's name only once the store sets it")
    }

    /// Who a share's switch would cut off: the question the share row's
    /// quiet line and the Stop Sharing alert both answer from. The rule
    /// that matters most is the last one a reader would think of: a
    /// running share RotorFS cannot describe is not a share nobody is
    /// using, so its switch still asks.
    private static func testShareUse() {
        func mac(_ id: UUID, _ name: String, _ fingerprint: String)
            -> RotorFSTrustedMacPresentation
        {
            RotorFSTrustedMacPresentation(
                id: id, displayName: name, fingerprint: fingerprint,
                state: .active,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                activatedAt: Date(timeIntervalSince1970: 1_700_000_010),
                revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
                activeSessionCount: 1, sessionTransports: [.rdma],
                sessionInventoryStale: false)
        }
        func session(_ trust: UUID, _ fingerprint: String,
                     _ access: RotorFSAccess)
            -> RotorFSRuntimeSessionPresentation
        {
            RotorFSRuntimeSessionPresentation(
                shareID: uuid(30), trustID: trust,
                clientFingerprint: fingerprint, access: access,
                transport: .rdma)
        }
        func share(
            access: RotorFSAccess = .readWrite,
            state: RotorFSRunState = .running,
            sessions: [RotorFSRuntimeSessionPresentation]
        ) -> RotorFSSharePresentation {
            RotorFSSharePresentation(
                id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
                port: 19_820, access: access,
                desiredState: state == .stopped ? .stopped : .running,
                state: state, trustedMacs: 2, detail: nil,
                runtimeSessionsAvailable: true, runtimeSessions: sessions)
        }
        let otherFingerprint = String(repeating: "c", count: 64)
        var snapshot = RotorFSUISnapshot()
        snapshot.trustedMacs = [
            mac(uuid(41), "Studio", studioFingerprint),
            mac(uuid(42), "MacBook", otherFingerprint),
        ]

        check(snapshot.use(of: share(sessions: [])) == .none &&
                RotorFSShareUse.none.note == nil,
              "a running share with no session is used by nobody, and its row says nothing")
        // Two sessions from one Mac are one Mac, and a Mac reading a
        // folder it could write to has nothing unsaved to lose: the
        // session's own access decides, as the sessions table's Access
        // column prints it.
        let reader = snapshot.use(of: share(sessions: [
            session(uuid(41), studioFingerprint, .readOnly),
            session(uuid(41), studioFingerprint, .readOnly),
        ]))
        check(reader == .macs(["Studio"], canWrite: false) &&
                reader.note == "Studio is using it." &&
                reader.stopMessage ==
                    "Studio is using this folder and will be disconnected.",
              "one Mac with two sessions is named once, and a session that only reads loses nothing")
        let writers = snapshot.use(of: share(sessions: [
            session(uuid(41), studioFingerprint, .readOnly),
            session(uuid(42), otherFingerprint, .readWrite),
        ]))
        check(writers == .macs(["Studio", "MacBook"], canWrite: true) &&
                writers.note == "2 computers are using it." &&
                writers.stopMessage ==
                    "2 computers are using this folder and will be disconnected. Some in-progress changes might not be saved.",
              "more Macs are counted in the order their sessions are listed, and one that can write adds what stopping may cost")
        check(RotorFSShareUse.macs(["Studio"], canWrite: true).stopMessage ==
                "Studio is using this folder and will be disconnected. Some in-progress changes might not be saved.",
              "one Mac that can write is named, with what stopping may cost it")

        // Sessions RotorFS cannot vouch for are not an empty list. The row
        // stays quiet, since the sessions table, captioned "Using this
        // Mac's folders now", already says they are unavailable, but the
        // switch must still ask.
        let stale = share(sessions: [
            session(uuid(41), studioFingerprint, .readOnly),
        ]).withStaleRuntimeSessions(nil)
        let unknown = snapshot.use(of: stale)
        check(unknown == .unknown(canWrite: true) && unknown.note == nil &&
                unknown.stopMessage ==
                    "A Mac might be using this folder, and would be disconnected. Some in-progress changes might not be saved." &&
                snapshot.use(of: share(access: .readOnly, sessions: [])
                    .withStaleRuntimeSessions(nil)) == .unknown(canWrite: false) &&
                RotorFSShareUse.unknown(canWrite: false).stopMessage ==
                    "A Mac might be using this folder, and would be disconnected.",
              "a running share whose sessions are not current may be in use: the row says nothing and the alert says might")
        check(snapshot.use(of: share(sessions: [
                session(uuid(99), otherFingerprint, .readOnly),
              ])) == .unknown(canWrite: true),
              "a session that names no trusted Mac is still somebody, though nobody RotorFS can name")
        check(snapshot.use(of: share(state: .stopped, sessions: [])
                .withStaleRuntimeSessions(nil)) == .none &&
                snapshot.use(of: share(state: .failed, sessions: [])
                    .withStaleRuntimeSessions(nil)) == .none,
              "a share that is not running serves nobody, whatever its last session list said")
    }

    /// A Mac asking to trust this one leads the menu bar's list on a row
    /// of its own, and that row is the Mac's row while the question
    /// stands. The card it stands for is the pending one the request
    /// names, and only while that card has no folder rows to head.
    private static func testRequestStandsForItsMac() {
        let fingerprint = String(repeating: "a", count: 64)
        func request(_ trust: UUID) -> RotorFSTrustRequestState {
            RotorFSTrustRequestState(
                trustID: trust, displayName: "MacBook",
                peerFingerprint: fingerprint,
                localFingerprint: String(repeating: "d", count: 64),
                code: "7K2F9Q", hardwareModel: nil, previousVolumeName: nil)
        }
        var asking = RotorFSUISnapshot()
        asking.trustedMacs = [RotorFSTrustedMacPresentation(
            id: uuid(38), displayName: "MacBook", fingerprint: fingerprint,
            state: .prepared,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)]
        let pendingCards = asking.macCards()
        check(pendingCards.count == 1 && pendingCards[0].kind == .pending &&
                pendingCards[0].folders.isEmpty &&
                pendingCards[0].trustID == uuid(38),
              "a prepared trust is one pending card with no folder rows")
        let pending = pendingCards[0]
        check(pending.isStoodFor(by: [request(uuid(38))]) &&
                !pending.isStoodFor(by: []) &&
                !pending.isStoodFor(by: [request(uuid(39))]),
              "a request stands in for the pending card it names, and for no other Mac's")

        var holding = RotorFSUISnapshot()
        holding.mounts = [RotorFSMountPresentation(
            id: uuid(60), peerTrustID: uuid(77), remoteShareID: uuid(31),
            name: "Projects", peerName: "Studio", shareName: "Projects",
            mountPath: "/Volumes/Projects", access: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .running, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .unavailable, detail: nil)]
        let heldCards = holding.macCards()
        check(heldCards.count == 1 && heldCards[0].kind == .pending &&
                heldCards[0].trustID == uuid(77) &&
                !heldCards[0].folders.isEmpty,
              "a connection whose trust record is missing is a pending card with a folder row")
        check(!heldCards[0].isStoodFor(by: [request(uuid(77))]),
              "a pending card with folder rows keeps its own row, which those rows need over them")
    }

    /// The cases where something is live that no one Mac owns, and where
    /// a running volume is not live: a folder two Macs read, a mount under
    /// a missing or revoked trust, and an RDMA volume over a cable a
    /// current scan denies.
    private static func testLiveConnectionBeyondOneMac() {
        let otherFingerprint = String(repeating: "c", count: 64)
        let projects = RotorFSRemoteSharePresentation(
            id: uuid(101), name: "Projects", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)

        // Two Macs reading one folder: the Agent attributes that share's
        // counter to neither of them, but the folder is open, and the
        // aggregate says so.
        var sharedByTwo = RotorFSUISnapshot()
        sharedByTwo.mountInventoryAvailable = true
        sharedByTwo.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 2, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [
                RotorFSRuntimeSessionPresentation(
                    shareID: uuid(30), trustID: uuid(41),
                    clientFingerprint: studioFingerprint,
                    access: .readOnly, transport: .rdma),
                RotorFSRuntimeSessionPresentation(
                    shareID: uuid(30), trustID: uuid(42),
                    clientFingerprint: otherFingerprint,
                    access: .readOnly, transport: .rdma)])]
        check(sharedByTwo.hasLiveConnection,
              "a folder two Macs are reading keeps the aggregate live")

        // Traffic no card claims — a revoked or missing trust record —
        // still moves bytes, so it keeps the aggregate live.
        var orphan = RotorFSUISnapshot()
        orphan.mountInventoryAvailable = true
        orphan.mounts = [mount(
            62, share: projects, trustID: uuid(77), state: .running,
            mounted: true)]
        check(orphan.hasLiveConnection,
              "traffic no card claims keeps the aggregate live")
        // The scan speaks only about a Mac it can name. A revoked record
        // still names its Mac's fingerprint, so a current scan that has
        // that Mac off the cable denies its unreaped volume like any
        // other; a connection whose record status does not list at all is
        // denied by nothing, and keeps the aggregate live.
        var revokedOrphan = orphan
        revokedOrphan.physicalPeerInventoryAvailable = true
        revokedOrphan.trustInventoryAvailable = true
        revokedOrphan.trustedMacs = [trustedStudio(
            id: uuid(77), state: .revoked, catalog: nil)]
        var namelessOrphan = revokedOrphan
        namelessOrphan.trustedMacs = []
        check(
            revokedOrphan.hasCurrentPhysicalPeerTruth &&
                !revokedOrphan.countsAsLiveConnection(
                    revokedOrphan.mounts[0]) &&
                !revokedOrphan.hasLiveConnection &&
                namelessOrphan.hasLiveConnection,
            "a current scan denies a revoked trust's unreaped volume and says nothing about a connection whose record it cannot name")

        // A current scan settles the cable. An RDMA volume the Agent has
        // not reaped yet still reports running, and
        // `countsAsLiveConnection(_:)` refuses it the card, so the card
        // reads `Not connected`; the aggregate, which asks the same rule,
        // says the same.
        var unplugged = RotorFSUISnapshot()
        unplugged.mountInventoryAvailable = true
        unplugged.trustInventoryAvailable = true
        unplugged.physicalPeerInventoryAvailable = true
        unplugged.trustedMacs = [trustedStudio(catalog: nil)]
        unplugged.mounts = [mount(
            65, share: projects, state: .running, mounted: true,
            transport: .rdma)]
        let unpluggedCards = unplugged.macCards()
        check(
            unplugged.hasCurrentPhysicalPeerTruth &&
                unpluggedCards.count == 1 && !unpluggedCards[0].isOnline &&
                unpluggedCards[0].stateLine == "Not connected" &&
                !unplugged.countsAsLiveConnection(unplugged.mounts[0]) &&
                !unplugged.hasLiveConnection,
            "an unreaped RDMA volume leaves its card Not connected and the aggregate not live while a current scan has its Mac off the cable")
        // The one card's own folder is still in Finder and still has to be
        // ejected: what the scan denies is the route, not the volume.
        check(
            unpluggedCards[0].folders.count == 1 &&
                unpluggedCards[0].folders[0].mustEjectToDisconnect,
            "the unreaped volume is still a row waiting on its eject")
        var plugged = unplugged
        plugged.physicalPeers = [RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil,
            trustedPeerID: uuid(41))]
        // A scan that failed says nothing either way, so the volume the
        // Agent last described is counted again: only a scan that reports
        // can deny the cable.
        var unpluggedStaleScan = unplugged
        unpluggedStaleScan.physicalPeerInventoryStale = true
        check(
            plugged.macCards()[0].isOnline &&
                plugged.hasLiveConnection &&
                unpluggedStaleScan.hasLiveConnection,
            "the same connection is live again once a scan has its Mac back on the cable, and a scan that could not run denies nothing")
    }

    /// The row and card states the first matrix does not reach: a folder
    /// the other Mac stopped, a connection tearing down, the record verbs
    /// without the service that performs them, a Mac with more than one
    /// revoked epoch, a trust inventory that could not be read, and an
    /// unfinished trust.
    private static func testMacsViewSecondOrderStates() {
        let projects = RotorFSRemoteSharePresentation(
            id: uuid(101), name: "Projects", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)
        let stopped = RotorFSRemoteSharePresentation(
            id: uuid(104), name: "Paused", port: 19_823,
            access: .readOnly, desiredState: .stopped,
            available: false, detail: "The share is stopped.")
        let catalog = RotorFSCatalogPresentation(
            observedAt: Date(timeIntervalSince1970: 1_700_000_500),
            shares: [projects, stopped])
        let studio = trustedStudio(catalog: catalog)
        func studioOnCable(
            trustedPeerID: UUID? = nil
        ) -> RotorFSPhysicalPeerPresentation {
            RotorFSPhysicalPeerPresentation(
                id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
                fingerprint: studioFingerprint, controlPort: 19_819,
                bridgeMember: "en3", rdmaDevice: "rdma_en3",
                mappingState: .ready, disabledReason: nil,
                trustedPeerID: trustedPeerID)
        }
        var snapshot = RotorFSUISnapshot()
        snapshot.serviceAvailable = true
        snapshot.mountInventoryAvailable = true
        snapshot.trustInventoryAvailable = true
        snapshot.trustedMacs = [studio]
        snapshot.physicalPeerInventoryAvailable = true
        snapshot.physicalPeers = [studioOnCable(trustedPeerID: studio.id)]

        let stoppedRow = snapshot.macCards()[0].folders[1]
        check(
            stoppedRow.statusLine == "Not sharing" &&
                stoppedRow.attentionLine == nil &&
                stoppedRow.availabilityNote == nil &&
                !stoppedRow.needsAttention && !stoppedRow.offersConnect,
            "a remote share the other Mac turned off says Not sharing and nothing more: it was the other Mac's choice, not this Mac's to fix")
        var savedToStopped = snapshot
        savedToStopped.mounts = [mount(
            61, share: stopped, state: .stopped, mounted: false)]
        let savedStoppedRow = savedToStopped.macCards()[0].folders[1]
        check(
            savedStoppedRow.mount != nil && !savedStoppedRow.offersConnect &&
                savedStoppedRow.statusLine == "Not sharing",
            "a saved connection to a stopped remote share offers no Connect either")

        var stopping = snapshot
        stopping.mounts = [mount(
            60, share: projects, state: .stopping, mounted: true)]
        let stoppingRow = stopping.macCards()[0].folders[0]
        check(
            stoppingRow.statusLine == "Disconnecting…" &&
                !stoppingRow.offersConnect,
            "a mounted connection that is tearing down says so instead of In Finder")

        var changedAccess = snapshot
        changedAccess.trustedMacs = [trustedStudio(
            catalog: RotorFSCatalogPresentation(
                observedAt: catalog.observedAt,
                shares: [RotorFSRemoteSharePresentation(
                    id: projects.id, name: "Projects", port: 19_821,
                    access: .readOnly, desiredState: .running,
                    available: true, detail: nil), stopped]))]
        changedAccess.mounts = [mount(
            60, share: projects, state: .running, mounted: true,
            access: .readWrite)]
        check(
            changedAccess.macCards()[0].folders[0].statusLine ==
                "Read & write",
            "a mounted row reports the access its volume carries, not the catalog's newer one")

        var failed = snapshot
        failed.mounts = [mount(
            60, share: projects, state: .failed, mounted: false)]
        let failedRow = failed.macCards()[0].folders[0]
        check(
            failedRow.canForget && failedRow.canClearFailure,
            "a failed connection can be forgotten and its failure dismissed")
        var serviceGone = failed
        serviceGone.serviceAvailable = false
        let strandedRow = serviceGone.macCards()[0].folders[0]
        check(
            !strandedRow.canForget && !strandedRow.canClearFailure &&
                !strandedRow.canDismissInterruption &&
                !strandedRow.offersConnect,
            "without the service that performs them the record verbs are withdrawn, not offered and then refused")
        var staleMounts = failed
        staleMounts.mountInventoryStale = true
        check(
            !staleMounts.macCards()[0].folders[0].canForget,
            "a last-known connection is not forgotten on the strength of a stale inventory")
        let projectsRow = RotorFSMacFolderRow.ID(
            trustID: studio.id, shareID: projects.id)
        check(
            !failed.macCards(pending: [projectsRow])[0].folders[0].canForget,
            "a row with a Connect in flight cannot be forgotten under its own poller")

        var offlineWithError = snapshot
        offlineWithError.physicalPeers = []
        // As in testMacsViewProjection, the remedy rides this fixture so a
        // row can be seen withholding it along with the line.
        let refused = RotorFSActionErrorPresentation(
            code: "peer_unavailable", step: "peer_connect_share",
            message: "The Mac did not answer.", recovery: "Retry.",
            remedy: .openFileSystemExtensionsSettings)
        let offlineRow = offlineWithError.macCards(
            errors: [projectsRow: refused])[0].folders[0]
        // The row is greyed and its Mac is not on the cable, and it still
        // offers the press that produced this: an off-cable Connect that
        // failed has to say so where it was pressed.
        check(
            offlineRow.presence == .lastKnown && offlineRow.isFaded &&
                offlineRow.offersConnect &&
                offlineRow.activeError == refused &&
                offlineRow.attentionLine == refused.message &&
                offlineRow.needsAttention &&
                offlineRow.attentionRemedy ==
                    .openFileSystemExtensionsSettings,
            "a Connect refused off the cable is shown on the last-known row that offered it")
        var offlineNoVerb = offlineWithError
        offlineNoVerb.trustInventoryStale = true
        let silentRow = offlineNoVerb.macCards(
            errors: [projectsRow: refused])[0].folders[0]
        check(
            silentRow.presence == .lastKnown && !silentRow.offersConnect &&
                silentRow.error == refused && silentRow.activeError == nil &&
                silentRow.attentionLine == nil &&
                !silentRow.needsAttention &&
                silentRow.attentionRemedy == nil,
            "a last-known row with no verb left keeps its error without showing it: nothing can be done about it until the Mac is back")

        var twiceRevoked = RotorFSUISnapshot()
        twiceRevoked.serviceAvailable = true
        twiceRevoked.mountInventoryAvailable = true
        twiceRevoked.trustInventoryAvailable = true
        twiceRevoked.trustedMacs = [
            trustedStudio(id: uuid(41), state: .revoked, catalog: nil),
            trustedStudio(id: uuid(42), state: .revoked, catalog: nil),
        ]
        twiceRevoked.mounts = [
            mount(
                60, share: projects, trustID: uuid(41), state: .stopped,
                mounted: false),
            mount(
                61, share: stopped, trustID: uuid(42), state: .stopped,
                mounted: false),
        ]
        let orphanCards = twiceRevoked.macCards()
        check(
            orphanCards.count == 1 &&
                orphanCards[0].id == studioFingerprint &&
                orphanCards[0].fingerprint == studioFingerprint &&
                orphanCards[0].folders.map(\.trustID) == [uuid(41), uuid(42)] &&
                orphanCards[0].folders.allSatisfy(\.canForget),
            "every revoked epoch of one Mac shares that Mac's card, with one forgettable row each")
        var backOnCable = twiceRevoked
        backOnCable.physicalPeerInventoryAvailable = true
        backOnCable.physicalPeers = [studioOnCable()]
        check(
            backOnCable.macCards().map(\.id) == orphanCards.map(\.id) &&
                backOnCable.macCards()[0].kind == .discovered &&
                backOnCable.macCards()[0].folders.map(\.id) ==
                    orphanCards[0].folders.map(\.id),
            "the cable coming and going does not change a Mac's card identity, so its rows keep theirs too")

        var trustUnknown = backOnCable
        trustUnknown.trustInventoryAvailable = false
        trustUnknown.trustedMacs = []
        trustUnknown.lastUpdated = Date(timeIntervalSince1970: 1_700_001_000)
        check(
            trustUnknown.trustInventoryState == .unavailable &&
                trustUnknown.macCards().allSatisfy { $0.kind != .discovered } &&
                trustUnknown.trustEligibility(of: studioOnCable()) == (
                    false,
                    RotorFSUISnapshot
                        .trustInventoryUnavailableTrustDisabledReason),
            "no Mac is presented as discovered, and none can be trusted, while this Mac cannot read its own trust records")

        var prepared = snapshot
        prepared.trustedMacs = [trustedStudio(state: .prepared, catalog: nil)]
        prepared.physicalPeers = [studioOnCable()]
        let preparedCard = prepared.macCards()[0]
        check(
            preparedCard.kind == .pending &&
                preparedCard.stateLine == "Pairing incomplete" &&
                preparedCard.canTrust && preparedCard.offersTrustResume &&
                !preparedCard.offersTrustRequest &&
                preparedCard.trustDisabledReason == nil,
            "an unfinished trust nobody is waiting on keeps Pair while the Mac is on the cable, rather than becoming a card with no verb")

        // The same prepared epoch with a confirmation waiting on it reads
        // as the half it is, and offers no resume from either side: the
        // Mac that owes the answer offers the decision, and the Mac
        // waiting for it offers nothing at all.
        var asking = prepared
        asking.trustedMacs = [trustedStudio(
            state: .prepared, catalog: nil,
            pendingApproval: .awaitingLocalApproval)]
        let askingCard = asking.macCards()[0]
        check(
            askingCard.kind == .pending &&
                askingCard.stateLine == "Wants to pair with this Mac" &&
                askingCard.offersTrustRequest &&
                !askingCard.offersTrustResume && !askingCard.canTrust &&
                askingCard.accessibilitySummary.contains(
                    "Wants to pair with this Mac"),
            "an epoch the other Mac is asking about leads with the question and offers no resume")
        var waiting = prepared
        waiting.trustedMacs = [trustedStudio(
            state: .prepared, catalog: nil,
            pendingApproval: .awaitingRemoteApproval)]
        let waitingCard = waiting.macCards()[0]
        check(
            waitingCard.kind == .pending &&
                waitingCard.stateLine == "Waiting for Studio" &&
                !waitingCard.offersTrustRequest &&
                !waitingCard.offersTrustResume && !waitingCard.canTrust,
            "an epoch this Mac is waiting on names who it is waiting for and offers nothing")
        check(
            waiting.trustedMacs[0].awaitsRemoteApproval &&
                !waiting.trustedMacs[0].awaitsLocalApproval &&
                asking.trustedMacs[0].awaitsLocalApproval &&
                !asking.trustedMacs[0].awaitsRemoteApproval &&
                !prepared.trustedMacs[0].awaitsLocalApproval &&
                !prepared.trustedMacs[0].awaitsRemoteApproval,
            "the mark on the epoch is the whole of which half of the confirmation it is")
        var preparedOffLink = prepared
        preparedOffLink.physicalPeers = []
        check(
            !preparedOffLink.macCards()[0].canTrust &&
                preparedOffLink.macCards()[0].trustDisabledReason ==
                    RotorFSUISnapshot.trustIncompleteOffLinkReason,
            "an unfinished trust with the Mac away says what would finish it")
        for state in [
            RotorFSTrustState.activePendingConfirmation, .revoking,
        ] {
            var settling = prepared
            settling.trustedMacs = [trustedStudio(
                state: state, catalog: catalog)]
            let card = settling.macCards()[0]
            check(
                !card.canTrust && card.trustDisabledReason == nil &&
                    card.isFaded && card.folders.count == 2 &&
                    card.folders.allSatisfy {
                        $0.presence == .lastKnown && $0.isFaded
                    },
                "a trust the Agent is settling offers no verb, and a faded card's rows fade with it (\(card.stateLine ?? ""))")
        }
    }

    /// This Mac's card offers to turn notifications on, and the offer is
    /// not a fourth setup item: it stands on the answer macOS has not
    /// given yet, and leaves the headline, the item count and the card's
    /// mode exactly as they were.
    private static func testNotificationOffer() {
        var snapshot = RotorFSUISnapshot()
        check(
            !snapshot.offersNotificationAuthorization,
            "an Agent that has not answered offers nothing, since the answer may already exist")
        snapshot.notificationAuthorization = .notDetermined
        check(
            snapshot.offersNotificationAuthorization,
            "the offer stands while macOS has not been asked")
        for answered in [RotorFSNotificationAuthorization.authorized,
                         .denied, .provisional] {
            snapshot.notificationAuthorization = answered
            check(
                !snapshot.offersNotificationAuthorization,
                "an authorization macOS has already answered — \(answered.rawValue) — withdraws the offer")
        }

        // The same snapshot, asked and unasked, must make the same
        // checklist: the offer is drawn beside it, not inside it.
        snapshot.serviceAvailable = true
        snapshot.serviceHealth = .ready
        snapshot.fileSystemExtension = .enabled
        snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        snapshot.shares = [RotorFSSharePresentation(
            id: uuid(31), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        snapshot.notificationAuthorization = .authorized
        let answered = snapshot.setupChecklist()
        snapshot.notificationAuthorization = .notDetermined
        let unanswered = snapshot.setupChecklist()
        check(
            unanswered.items.count == 3 &&
                unanswered.items.map(\.kind) == answered.items.map(\.kind) &&
                unanswered.headline == answered.headline &&
                unanswered.mode == answered.mode &&
                unanswered.remainingCount == answered.remainingCount &&
                unanswered.mode == .ready &&
                snapshot.offersNotificationAuthorization,
            "the offer is not a setup item: it cannot hold the headline back or keep the checklist up")
    }

    private static func testSetupChecklist() {
        var snapshot = RotorFSUISnapshot()
        // Before the service has answered for the first time nothing is
        // known, and a checklist drawn from unknowns would open every
        // launch on an orange Setup: the card waits instead.
        let checking = snapshot.setupChecklist()
        check(
            checking.mode == .checking && !checking.allDone &&
                checking.remainingCount == 3 &&
                checking.headline == "Checking…" &&
                !checking.headlineNeedsUser && !checking.headlineIsUpdating &&
                checking.blockingItem == nil &&
                checking.items.map(\.kind) == [
                    .backgroundSharing, .finderIntegration, .identity,
                ] &&
                checking.items.allSatisfy {
                    $0.state == .pending && $0.detail == "Checking…" &&
                        $0.remedy == nil
                },
            "a fresh snapshot is still checking: three pending items, no orange dot and nothing to press")
        // Finder integration can answer before the service does. What it
        // says is not shown until the service has answered too: the
        // pairings have not been read, so the checklist would greet a Mac
        // in use for months as a first run.
        var extensionFirst = snapshot
        extensionFirst.fileSystemExtension = .requiresApproval
        let extensionFirstChecklist = extensionFirst.setupChecklist()
        check(
            extensionFirstChecklist.mode == .checking &&
                extensionFirstChecklist.headline == "Checking…" &&
                !extensionFirstChecklist.headlineNeedsUser &&
                extensionFirstChecklist.items[1].state == .needsApproval,
            "an approval Finder integration reports before the service has answered waits for that answer")

        snapshot.registrationNeedsApproval = true
        snapshot.serviceHealth = .actionRequired("Allow RotorFS in Login Items.")
        let loginItemsChecklist = snapshot.setupChecklist()
        let loginItems = loginItemsChecklist.items[0]
        check(
            loginItems.state == .needsApproval &&
                loginItems.detail ==
                    "Not allowed yet. In System Settings, scroll to Background App Activity and turn on RotorFS." &&
                loginItems.remedy == .openLoginItemsSettings &&
                loginItems.remedy?.title == "Open System Settings…" &&
                loginItems.title == "Background sharing" &&
                loginItemsChecklist.mode == .checklist &&
                loginItemsChecklist.headline == "Setup" &&
                loginItemsChecklist.caption == "Setup" &&
                loginItemsChecklist.headlineNeedsUser &&
                loginItemsChecklist.blockingItem?.kind == .backgroundSharing &&
                loginItemsChecklist.items[1...].allSatisfy {
                    $0.state == .pending && $0.remedy == nil &&
                        $0.detail == "Waiting for Background sharing"
                },
            "background sharing waiting on Login Items needs approval and says where the switch is, and the two items read after it say they wait on it")
        // What Finder integration has answered outranks the waiting line,
        // and an identity that is done stays done.
        var answeredWhileWaiting = snapshot
        answeredWhileWaiting.fileSystemExtension = .requiresApproval
        answeredWhileWaiting.identity = RotorFSIdentityPresentation(
            state: .notConfigured, fingerprint: nil, detail: nil)
        let answeredItems = answeredWhileWaiting.setupChecklist().items
        answeredWhileWaiting.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        check(
            answeredItems[1].state == .needsApproval &&
                answeredItems[1].detail ==
                    "Not allowed yet. Turn on RotorFS in File System Extensions." &&
                answeredItems[2].state == .pending &&
                answeredItems[2].detail == "Waiting for Background sharing" &&
                answeredWhileWaiting.setupChecklist().items[2].state == .done,
            "only an item still pending waits on Background sharing: an answer Finder integration has given, and an identity already created, say their own")
        snapshot.registrationNeedsApproval = false
        snapshot.serviceHealth = .unavailable("The RotorFS service is not installed.")
        let brokenChecklist = snapshot.setupChecklist()
        let broken = brokenChecklist.items[0]
        check(
            broken.state == .failed &&
                broken.detail == "The RotorFS service is not installed." &&
                broken.remedy == .refresh && broken.remedy?.title == "Try Again" &&
                brokenChecklist.mode == .checklist &&
                brokenChecklist.headlineNeedsUser,
            "an unavailable service fails its item with Retry: a service that never answers still reaches the checklist")

        snapshot.serviceAvailable = true
        snapshot.serviceHealth = .ready
        snapshot.fileSystemExtension = .requiresApproval
        snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        let oneLeft = snapshot.setupChecklist()
        check(
            oneLeft.mode == .checklist && oneLeft.headline == "One step left" &&
                oneLeft.remainingCount == 1 &&
                oneLeft.blockingItem?.kind == .finderIntegration &&
                oneLeft.items[0].state == .done &&
                oneLeft.items[0].detail == "Allowed in Login Items" &&
                oneLeft.items[1].state == .needsApproval &&
                oneLeft.items[1].detail ==
                    "Not allowed yet. Turn on RotorFS in File System Extensions." &&
                oneLeft.items[1].remedy == .openFileSystemExtensionsSettings &&
                oneLeft.items[1].systemImage ==
                    "exclamationmark.triangle.fill" &&
                oneLeft.items[2].state == .done &&
                oneLeft.items[2].detail == "Created for this user",
            "with no share yet, one unfinished item is the One step left checklist")
        let instruction =
            "In Login Items & Extensions, select the info button next to File System Extensions, then enable RotorFS."
        let instructed = snapshot.setupChecklist(
            fileSystemExtensionInstruction: instruction)
        check(
            instructed.items[1].state == .needsApproval &&
                instructed.items[1].detail == instruction &&
                instructed.items[1].remedy == .openFileSystemExtensionsSettings &&
                instructed.items[0].detail == "Allowed in Login Items",
            "the System Settings instruction becomes the Finder integration item's detail while approval is owed")

        snapshot.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        // The checklist stays until every item is done, with folders
        // shared or without: the folders keep sharing, and the card shows
        // what is left to do rather than a list over an alarm.
        let sharing = snapshot.setupChecklist()
        check(
            sharing.mode == .checklist &&
                sharing.headline == "One step left" &&
                sharing.headlineNeedsUser &&
                sharing.caption == "Setup" &&
                sharing.blockingItem?.kind == .finderIntegration &&
                sharing.items[1].state == .needsApproval &&
                sharing.items[1].remedy == .openFileSystemExtensionsSettings,
            "with a share, an unfinished item still shows the checklist, never the shared folders under a green Ready")
        // An item RotorFS is still checking or creating has nothing to
        // press and is about to be done. Every launch of a Mac already in
        // use passes through this state, since the service and Finder
        // integration answer in either order, so the card waits quietly
        // rather than flashing the checklist.
        snapshot.fileSystemExtension = .checking
        let stillChecking = snapshot.setupChecklist()
        check(
            stillChecking.mode == .checking &&
                stillChecking.headline == "Checking…" &&
                !stillChecking.headlineNeedsUser &&
                stillChecking.blockingItem == nil &&
                stillChecking.items[1].state == .pending,
            "on a Mac that shares a folder, an item RotorFS is still checking keeps the card quiet: neither the checklist nor Ready")
        snapshot.fileSystemExtension = .enabled
        let configuredIdentity = snapshot.identity
        snapshot.identity = RotorFSIdentityPresentation(
            state: .notConfigured, fingerprint: nil, detail: nil)
        check(
            snapshot.setupChecklist().mode == .checking &&
                snapshot.setupChecklist().headline == "Checking…",
            "an identity RotorFS is creating keeps that card quiet too")
        snapshot.identity = configuredIdentity
        // A Mac that has paired is in use as much as one that shares.
        var paired = snapshot
        paired.shares = []
        paired.fileSystemExtension = .checking
        paired.trustedMacs = [RotorFSTrustedMacPresentation(
            id: uuid(60), displayName: "Studio",
            fingerprint: String(repeating: "c", count: 64),
            state: .active,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            activatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            activeSessionCount: 0, sessionTransports: [],
            sessionInventoryStale: false)]
        check(
            paired.setupChecklist().mode == .checking,
            "a Mac that has paired before waits quietly on a pending item as well")
        // A Mac being set up for the first time keeps its checklist while
        // an item is checked: the person has just approved Login Items
        // and is reading it, and blanking the card until Finder
        // integration answers would take it from under them.
        paired.trustedMacs = []
        let firstRunPending = paired.setupChecklist()
        check(
            firstRunPending.mode == .checklist &&
                firstRunPending.headline == "One step left" &&
                firstRunPending.items[1].state == .pending &&
                firstRunPending.blockingItem == nil,
            "a Mac with no share and no pairing keeps its checklist, pending rows included, and a pending row holds nothing up")

        snapshot.fileSystemExtension = .enabled
        let ready = snapshot.setupChecklist()
        check(
            ready.mode == .ready && ready.allDone && ready.headline == "Ready" &&
                ready.caption == "Shared from this Mac" &&
                ready.blockingItem == nil &&
                ready.remainingCount == 0 &&
                ready.items.allSatisfy(\.isDone) &&
                ready.items[1].detail == "Allowed",
            "everything done reads Ready")
        snapshot.shares = []
        check(
            snapshot.setupChecklist().mode == .ready &&
                snapshot.setupChecklist().headline == "Ready",
            "Ready does not depend on having a share")

        snapshot.identity = RotorFSIdentityPresentation(
            state: .notConfigured, fingerprint: nil, detail: nil)
        let creating = snapshot.setupChecklist()
        check(
            creating.mode == .checklist && creating.headline == "One step left" &&
                creating.items[2].state == .pending &&
                creating.items[2].detail == "Creating…" &&
                creating.items[2].remedy == nil &&
                creating.items[2].systemImage == "clock",
            "a missing identity is being created, not asked for")
        let failure = RotorFSActionErrorPresentation(
            code: "identity_store", step: "identity_creation",
            message: "The identity could not be saved.",
            recovery: "Unlock this Mac and retry.")
        let failed = snapshot.setupChecklist(identityError: failure)
        check(
            failed.items[2].state == .failed &&
                failed.items[2].detail == failure.message &&
                failed.items[2].remedy == .retryIdentity &&
                failed.items[2].remedy?.title == "Try Again" &&
                failed.items[2].systemImage == "exclamationmark.triangle.fill",
            "an identity creation failure surfaces in its item with a Retry that asks for the identity again")
        check(
            failed.headline == "One step left" &&
                failed.items[0].systemImage == "checkmark",
            "a done item draws a bare check inside its circle")
        snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        let recovered = snapshot.setupChecklist(identityError: failure)
        check(
            recovered.items[2].state == .done &&
                recovered.items[2].detail == "Created for this user" &&
                recovered.items[2].remedy == nil && recovered.allDone,
            "an identity the service reports as configured outranks a stored creation failure")
        snapshot.identity = RotorFSIdentityPresentation(
            state: .inaccessible, fingerprint: nil,
            detail: "The keychain is locked.")
        check(
            snapshot.setupChecklist().items[2].state == .failed &&
                snapshot.setupChecklist().items[2].detail ==
                    "The keychain is locked." &&
                snapshot.setupChecklist().items[2].remedy == .refresh,
            "an inaccessible identity fails its item with its detail")
        snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        snapshot.fileSystemExtension = .unavailable("FSKit is unavailable.")
        snapshot.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        let attention = snapshot.setupChecklist()
        check(
            attention.mode == .checklist &&
                attention.headline == "One step left" &&
                attention.headlineNeedsUser &&
                attention.items[1].state == .failed &&
                attention.items[1].detail == "FSKit is unavailable." &&
                attention.items[1].remedy == .refresh &&
                attention.blockingItem?.kind == .finderIntegration,
            "a failed item with a share is the checklist with its own detail and Retry")

        // A failed item below a pending one still brings the checklist
        // up: only a card whose unfinished items are all pending waits
        // quietly, so the Retry is never hidden behind Checking….
        var pending = snapshot
        pending.fileSystemExtension = .checking
        let identityFailure = RotorFSActionErrorPresentation(
            code: "identity_creation_failed", step: "identity_creation",
            message: "The keychain is locked.",
            recovery: "Unlock the keychain.")
        pending.identity = RotorFSIdentityPresentation(
            state: .notConfigured, fingerprint: nil, detail: nil)
        let hidden = pending.setupChecklist(identityError: identityFailure)
        check(
            hidden.mode == .checklist &&
                hidden.items[1].state == .pending &&
                hidden.items[2].state == .failed &&
                hidden.items[2].detail == "The keychain is locked." &&
                hidden.items[2].remedy == .retryIdentity &&
                hidden.blockingItem?.kind == .identity,
            "a failed item below a pending one shows the checklist, so its Retry is reachable")

        // The Agent answered, and what it answered with is trouble: the
        // service is available, its health is action-required, and the
        // inventories the window draws went stale with it. Background
        // sharing fails there and carries the trouble, since its item
        // is the window's only place to say so — the Connections view draws no
        // notice of its own.
        let unreadableError = "RotorFS could not read the share inventory."
        var unreadable = RotorFSUISnapshot()
        unreadable.serviceAvailable = true
        unreadable.fileSystemExtension = .enabled
        unreadable.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: localFingerprint, detail: nil)
        unreadable.lastUpdated = now
        unreadable.inventoryError = unreadableError
        unreadable.serviceTrouble = unreadableError
        unreadable.serviceHealth = .actionRequired(unreadableError)
        let unread = unreadable.setupChecklist()
        check(
            unreadable.notice == unreadableError && !unread.allDone &&
                unread.mode == .checklist &&
                unread.headline == "One step left" &&
                unread.items[0].state == .failed &&
                unread.items[0].detail == unreadableError &&
                unread.items[0].remedy == .refresh &&
                unread.items[0].systemImage == "exclamationmark.triangle.fill",
            "an available service reporting an inventory it could not read is not a Ready Mac: the item carries the notice with a Retry")
        var unreadableSharing = unreadable
        unreadableSharing.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        let unreadWithShare = unreadableSharing.setupChecklist()
        check(
            unreadWithShare.mode == .checklist &&
                unreadWithShare.blockingItem?.kind == .backgroundSharing &&
                unreadWithShare.items[0].detail == unreadableError &&
                unreadWithShare.items[0].remedy == .refresh,
            "with a share still listed the same trouble is the checklist, not a list of folders the service could not read")
        // Some service trouble Try Again cannot clear. A Local Network
        // permission that was denied leaves the service running and
        // waiting, so the checklist stays up for as long as it is denied.
        // It is a step in System Settings, not a failure: the item says
        // where to allow it, in words that hold while macOS is still
        // asking, and its button opens the pane.
        var localNetwork = unreadableSharing
        localNetwork.inventoryError = nil
        localNetwork.serviceTrouble = RotorFSLocalNetworkPermission.guidance
        localNetwork.serviceHealth = .actionRequired(
            RotorFSLocalNetworkPermission.guidance)
        let localNetworkChecklist = localNetwork.setupChecklist()
        check(
            localNetworkChecklist.mode == .checklist &&
                localNetwork.awaitsLocalNetworkPermission &&
                localNetworkChecklist.items.count == 3 &&
                localNetworkChecklist.items[0].state == .needsApproval &&
                localNetworkChecklist.items[0].detail ==
                    "RotorFS is waiting for Local Network permission. Click Allow when macOS asks, or turn RotorFSAgent on in System Settings > Privacy & Security > Local Network." &&
                localNetworkChecklist.items[0].detail ==
                    RotorFSLocalNetworkPermission.setupDetail &&
                localNetworkChecklist.items[0].remedy ==
                    .openLocalNetworkSettings &&
                RotorFSSetupRemedy.openLocalNetworkSettings.title ==
                    "Open System Settings…" &&
                localNetworkChecklist.blockingItem?.detail ==
                    RotorFSLocalNetworkPermission.setupDetail &&
                localNetwork.notice ==
                    RotorFSLocalNetworkPermission.setupDetail,
            "a denied Local Network permission keeps the checklist up as a step that needs approval: its item and the menu's notice say where to allow it, and the button opens the pane")
        // The same sentence from a service that is not answering is that
        // service's failure, with Try Again.
        var localNetworkGone = localNetwork
        localNetworkGone.serviceAvailable = false
        check(
            !localNetworkGone.awaitsLocalNetworkPermission &&
                localNetworkGone.setupChecklist().items[0].state == .failed,
            "only a service that answers waits on Local Network permission")
        // A configuration the Agent says nothing can read is the one
        // inventory failure Try Again cannot answer: the item offers
        // Reset RotorFS… instead, with the Agent's catalog sentence as
        // the detail. Every other failure keeps Try Again.
        let damaged = RotorFSReportCode.rfs367
        let damagedSentence = "\(damaged.message) \(damaged.recovery)"
        var damagedSnapshot = unreadable
        damagedSnapshot.inventoryError = damagedSentence
        damagedSnapshot.serviceTrouble = damagedSentence
        damagedSnapshot.serviceHealth = .actionRequired(damagedSentence)
        damagedSnapshot.configurationProblem = .unreadable
        let damagedChecklist = damagedSnapshot.setupChecklist()
        check(
            damagedChecklist.items[0].state == .failed &&
                damagedChecklist.items[0].detail == damagedSentence &&
                damagedChecklist.items[0].remedy == .resetConfiguration &&
                damagedChecklist.items[0].remedy?.title == "Reset RotorFS…" &&
                damagedSnapshot.notice == damagedSentence &&
                damagedSnapshot.offersConfigurationReset,
            "a configuration nothing can read offers Reset RotorFS… on its item and under the menu's notice")
        var damagedSharing = damagedSnapshot
        damagedSharing.shares = unreadableSharing.shares
        check(
            damagedSharing.setupChecklist().mode == .checklist &&
                damagedSharing.setupChecklist().items[0].remedy ==
                    .resetConfiguration,
            "with folders shared, the checklist offers the same reset")
        var gone = damagedSnapshot
        gone.serviceAvailable = false
        check(
            gone.setupChecklist().items[0].remedy == .refresh &&
                !gone.offersConfigurationReset,
            "a reset is never offered for a service that is not answering")
        check(
            unread.items[0].remedy == .refresh &&
                unreadWithShare.items[0].remedy == .refresh,
            "an inventory failure the Agent does not call a configuration problem keeps Try Again")

        // The confirmation says what goes, what stays, and the one step on
        // the other Macs nothing else tells the reader, in three short
        // sentences; a configuration from a newer RotorFS opens with the way
        // to keep it.
        let reset = RotorFSConfigurationResetState(problem: .unreadable)
        let newerReset = RotorFSConfigurationResetState(problem: .newerVersion)
        check(
            RotorFSConfigurationResetState.alertTitle ==
                "Reset RotorFS on this Mac?" &&
                RotorFSConfigurationResetState.actionTitle == "Reset RotorFS" &&
                reset.message ==
                    "RotorFS will forget the folders this Mac shares, its saved connections, and the computers it is paired with. Your folders and their files aren’t changed. Before another Mac pairs with this one again, choose Unpair… for this Mac on that Mac." &&
                reset.message.split(separator: " ").count <= 45 &&
                newerReset.message ==
                    "The configuration on this Mac was saved by a newer version of RotorFS. To keep it, install the latest version instead. " +
                    reset.message,
            "the reset confirmation says what it forgets, what it keeps and what comes after, briefly")

        var stopped = unreadable
        stopped.inventoryError = nil
        stopped.serviceTrouble = "The RotorFS service stopped answering."
        stopped.serviceHealth = .unavailable("The RotorFS service stopped answering.")
        let stoppedChecklist = stopped.setupChecklist()
        check(
            stoppedChecklist.mode == .checklist &&
                stoppedChecklist.headline == "One step left" &&
                stoppedChecklist.items[0].state == .failed &&
                stoppedChecklist.items[0].detail ==
                    "The RotorFS service stopped answering." &&
                stoppedChecklist.items[0].remedy == .refresh,
            "a service that answers no more fails its item however available it last was")
        check(
            stopped.notice == "The RotorFS service stopped answering.",
            "the notice says what the item says: one sentence for one trouble")

        // The service from before an update, finishing: news, not a fault.
        // The item says what it waits for and offers nothing to press, the
        // notice says the same, and the headline reads Updating in gray
        // rather than Ready or an orange alarm, with folders shared or
        // without.
        let finishingLocal = "RotorFS is finishing an update. Eject RotorFS volumes in Finder. RotorFS finishes the update when they’re ejected."
        var updating = stopped
        updating.serviceTrouble = finishingLocal
        updating.serviceHealth = .updating(.localVolumes)
        let updatingChecklist = updating.setupChecklist()
        check(
            updatingChecklist.mode == .checklist &&
                updatingChecklist.items[0].state == .updating &&
                updatingChecklist.items[0].detail == finishingLocal &&
                updatingChecklist.items[0].remedy == nil &&
                updatingChecklist.items[0].systemImage ==
                    "arrow.triangle.2.circlepath" &&
                !updatingChecklist.items[0].isDone &&
                updating.notice == finishingLocal,
            "an update RotorFS is finishing is the item's detail and the notice, with nothing to press")
        // With no folder the App knows of — after an update it often knows
        // none, since the service from before cannot answer — the card is
        // the checklist, and the update is not setup left to do: Updating,
        // in grey, under the SETUP caption that names the list. That holds
        // with the identity still being checked, as on a fresh launch.
        var freshUpdate = updating
        freshUpdate.identity = nil
        for (name, snapshot) in [("configured", updating), ("fresh", freshUpdate)] {
            let checklist = snapshot.setupChecklist()
            check(
                checklist.mode == .checklist &&
                    checklist.headline == "Updating" &&
                    !checklist.headlineNeedsUser &&
                    checklist.headlineIsUpdating &&
                    checklist.caption == "Setup" &&
                    checklist.blockingItem?.state == .updating,
                "the checklist says an update is under way in grey, not setup left to do (\(name) identity)")
        }
        check(
            freshUpdate.setupChecklist().items[2].state == .pending,
            "a fresh launch still checks the identity while it updates")
        // An item that waits on the user outranks the update: the
        // checklist stays orange, with folders shared or without.
        var updatingAndApproval = updating
        updatingAndApproval.fileSystemExtension = .requiresApproval
        let approvalChecklist = updatingAndApproval.setupChecklist()
        check(
            approvalChecklist.headline == "Setup" &&
                approvalChecklist.headlineNeedsUser &&
                !approvalChecklist.headlineIsUpdating,
            "an approval still owed keeps the checklist orange while RotorFS updates")
        updating.shares = [RotorFSSharePresentation(
            id: uuid(31), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        let updatingSharing = updating.setupChecklist()
        check(
            updatingSharing.mode == .checklist &&
                updatingSharing.items[0].state == .updating &&
                updatingSharing.items[0].detail == finishingLocal &&
                updatingSharing.items[0].remedy == nil &&
                updatingSharing.headline == "Updating" &&
                !updatingSharing.headlineNeedsUser &&
                updatingSharing.headlineIsUpdating,
            "with folders shared, the update is the checklist's Background sharing item under a gray Updating, not swallowed by Checking…")
        updatingAndApproval.shares = updating.shares
        let approvalSharing = updatingAndApproval.setupChecklist()
        check(
            approvalSharing.mode == .checklist &&
                approvalSharing.items[1].state == .needsApproval &&
                approvalSharing.headline == "Setup" &&
                approvalSharing.headlineNeedsUser &&
                !approvalSharing.headlineIsUpdating,
            "with folders shared, an approval still owed outranks the update in the headline")
        // A copy of the app an update replaced: orange, with nothing to
        // press, since Try Again would meet the new service again.
        var replaced = stopped
        replaced.serviceHealth = .applicationReplaced
        replaced.serviceTrouble = RotorFSServiceHealth.applicationReplaced.detail
        let replacedChecklist = replaced.setupChecklist()
        check(
            replacedChecklist.items[0].state == .failed &&
                replacedChecklist.items[0].detail ==
                    "RotorFS was updated. Quit RotorFS and open it again." &&
                replacedChecklist.items[0].remedy == nil &&
                replacedChecklist.headlineNeedsUser &&
                replaced.notice == replacedChecklist.items[0].detail,
            "a replaced copy of the app asks to be quit and opened again, with nothing else to press")
        check(
            RotorFSSetupItemState.allCases ==
                [.done, .pending, .needsApproval, .failed, .updating],
            "every setup state is listed, so the symbol sweep reaches each one")
        var stoppedSharing = stopped
        stoppedSharing.shares = updating.shares
        let stoppedSharingChecklist = stoppedSharing.setupChecklist()
        check(
            stoppedSharingChecklist.mode == .checklist &&
                stoppedSharingChecklist.items[0].state == .failed &&
                stoppedSharingChecklist.headline == "One step left" &&
                stoppedSharingChecklist.headlineNeedsUser &&
                !stoppedSharingChecklist.headlineIsUpdating,
            "a service that stopped answering stays an orange alarm")

        // A folder that failed to start, a connection that dropped, or a
        // Start the Agent refused is the row's trouble, not the service's,
        // and the row says it. Background sharing stays done, so the card
        // keeps its Ready headline and its list of folders.
        var rowTrouble = unreadable
        rowTrouble.inventoryError = nil
        rowTrouble.serviceTrouble = nil
        rowTrouble.serviceHealth = .actionRequired(
            "Disconnected unexpectedly. Connect to open it again.")
        rowTrouble.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        let rowChecklist = rowTrouble.setupChecklist()
        check(
            rowChecklist.allDone && rowChecklist.mode == .ready &&
                rowChecklist.headline == "Ready" &&
                rowChecklist.items[0].state == .done &&
                rowChecklist.items[0].detail == "Allowed in Login Items" &&
                rowChecklist.blockingItem == nil,
            "a row's own failure is not this Mac's setup: background sharing stays done and the checklist stays away")
    }

    /// One rule decides what a list with no rows says of itself, so the
    /// menu and the This Mac card in the Connections view cannot disagree about
    /// an outage: only a current inventory that holds nothing is empty.
    private static func testInventoryPlaceholders() {
        let noShares = "No folders shared yet."
        let noMacs = "No other Mac yet. Plug one in with Thunderbolt."
        var snapshot = RotorFSUISnapshot()
        check(
            snapshot.shareInventoryState == .loading &&
                snapshot.trustInventoryState == .loading &&
                snapshot.sharesPlaceholder(empty: noShares) == "Loading…" &&
                snapshot.macsPlaceholder(empty: noMacs) == "Loading…" &&
                snapshot.macsOutage == nil,
            "before the Agent has described anything both lists are loading, not empty")

        let failure = "RotorFS could not read the share inventory."
        snapshot.lastUpdated = now
        snapshot.inventoryError = failure
        snapshot.serviceHealth = .actionRequired(failure)
        check(
            snapshot.shareInventoryState == .unavailable &&
                snapshot.trustInventoryState == .unavailable &&
                snapshot.sharesPlaceholder(empty: noShares) ==
                    "Shared folders unavailable." &&
                snapshot.macsPlaceholder(empty: noMacs) ==
                    "Other computers unavailable." &&
                snapshot.macsOutage == "Other computers unavailable.",
            "an inventory the Agent could not describe is unavailable, never empty")

        // Background sharing that macOS has not been told to allow has
        // read nothing and failed at nothing: neither list reports an
        // outage, and neither says it is empty.
        var awaitingApproval = snapshot
        awaitingApproval.inventoryError = nil
        awaitingApproval.registrationNeedsApproval = true
        check(
            awaitingApproval.trustInventoryState == .unavailable &&
                awaitingApproval.macsOutage == nil &&
                awaitingApproval.macsPlaceholder(empty: noMacs) ==
                    "Turn on Background sharing to find other computers." &&
                awaitingApproval.sharesPlaceholder(
                    empty: noShares,
                    awaitingSetup: RotorFSUISnapshot.sharesAwaitingSetupLine) ==
                    "Turn on Background sharing to share folders." &&
                awaitingApproval.noticeRemedy == .openLoginItemsSettings,
            "while background sharing waits on approval the lists say what the step brings, not that they are unavailable, and the menu's notice opens the page its sentence names")
        // That line is the menu bar panel's. Monitoring's table lists
        // sessions, where shared folders never appear, so it keeps the
        // family's own placeholder.
        check(
            awaitingApproval.sharesPlaceholder(empty: noShares) ==
                "Shared folders unavailable." &&
                awaitingApproval.sessionsTable ==
                    .state("Shared folders unavailable."),
            "only a surface that has a line for the approval says it: Monitoring's sessions table does not promise folders")

        snapshot.shareInventoryAvailable = true
        snapshot.trustInventoryAvailable = true
        check(
            snapshot.shareInventoryState == .empty &&
                snapshot.trustInventoryState == .empty &&
                snapshot.sharesPlaceholder(empty: noShares) == noShares &&
                snapshot.macsPlaceholder(empty: noMacs) == noMacs &&
                snapshot.macsOutage == nil,
            "only a current inventory that holds nothing is empty, and only there does the surface's own sentence show")

        snapshot.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "Projects", path: "/Users/tester/Projects",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil)]
        check(
            snapshot.shareInventoryState == .available &&
                snapshot.sharesPlaceholder(empty: noShares) == nil,
            "a list with rows draws its rows and no placeholder")

        snapshot.shares = []
        snapshot.shareInventoryStale = true
        snapshot.trustInventoryStale = true
        check(
            snapshot.shareInventoryState == .stale &&
                snapshot.trustInventoryState == .stale &&
                snapshot.sharesPlaceholder(empty: noShares) ==
                    "Shared folders unavailable." &&
                snapshot.macsPlaceholder(empty: noMacs) ==
                    "Other computers unavailable.",
            "an inventory carried forward with nothing left in it is an outage, not an empty list")
    }

    private static func testSheetStates() {
        let lab = peer(7)
        var pairing = RotorFSPairingSheetState(
            peer: lab, localFingerprint: localFingerprint)
        let expected = RotorFSPairingCode.derive(localFingerprint, lab.fingerprint)
        check(
            expected != nil && pairing.code == expected &&
                pairing.id == lab.id,
            "the pairing sheet derives the same code both Macs show")
        check(
            pairing.phase == .ready && pairing.canTrust &&
                !pairing.isTrusting && pairing.error == nil,
            "a fresh pairing sheet is ready to trust")
        check(
            pairing.title == "Pair with Mac 7?" &&
                pairing.message(localDisplayName: "Studio") ==
                    "Studio and Mac 7 will be able to open each other’s shared folders." &&
                pairing.message(localDisplayName: nil) ==
                    "This Mac and Mac 7 will be able to open each other’s shared folders.",
            "the pairing sheet names both Macs, falling back to This Mac")
        check(
            pairing.codeInstruction ==
                "Mac 7 shows the same code while this sheet is open. Pair only if the codes match." &&
                RotorFSPairingSheetState.consequence.contains(
                    "now and later") &&
                pairing.showsConsequence &&
                pairing.disappearedNotice == "Mac 7 is no longer on the cable.",
            "the pairing sheet verifies the code rather than approving anything")
        // With one cable there is nothing to say; with two, the sheet says
        // which of them this pairing is running over, by the name System
        // Settings gives the port where there is one and by the interface
        // where there is not.
        check(
            pairing.linkLine == nil &&
                RotorFSPairingSheetState(
                    peer: peer(7, portLabel: "Thunderbolt 4", linkCount: 2),
                    localFingerprint: localFingerprint).linkLine ==
                    "Pairing over Thunderbolt 4." &&
                RotorFSPairingSheetState(
                    peer: peer(7, bridgeMember: "en5", linkCount: 2),
                    localFingerprint: localFingerprint).linkLine ==
                    "Pairing over en5." &&
                RotorFSPairingSheetState(
                    peer: peer(7, bridgeMember: nil, rdmaDevice: nil,
                               linkCount: 2),
                    localFingerprint: localFingerprint).linkLine == nil,
            "the sheet names the cable it pairs over only where there is more than one")
        // The request carries exactly what the line says: that port where
        // there is a line, and the single link the sheet was opened over
        // where there is none. A sheet with one cable binds the trust to
        // that one link, so the Agent refuses a second one that appeared
        // under it, and the refusal about a named link can only follow a
        // line the reader was shown.
        check(
            pairing.linkExpectation == .single &&
                RotorFSPairingSheetState(
                    peer: peer(7, bridgeMember: "en5",
                               portLabel: "Thunderbolt 4", linkCount: 2),
                    localFingerprint: localFingerprint).linkExpectation ==
                    .named("en5") &&
                RotorFSPairingSheetState(
                    peer: peer(7, bridgeMember: "en5", linkCount: 2),
                    localFingerprint: localFingerprint).linkExpectation ==
                    .named("en5") &&
                RotorFSPairingSheetState(
                    peer: peer(7, bridgeMember: nil, rdmaDevice: nil,
                               linkCount: 2),
                    localFingerprint: localFingerprint).linkExpectation ==
                    .single,
            "the pairing request does not carry what the sheet's line says, and only that")
        // While the sheet is ready it follows its own Mac's card, so a
        // second cable plugged in under it, or a Mac that moved to another
        // port, moves the line under the code. The code describes one pair
        // of fingerprints, so a card carrying another identity is not this
        // sheet's Mac whatever its discovery ID says, and neither is
        // another Mac's card: both leave the sheet where it was.
        var followed = pairing
        followed.follow(peer(7, bridgeMember: "en5",
                             portLabel: "Thunderbolt 4", linkCount: 2))
        let substituted = RotorFSPhysicalPeerPresentation(
            id: lab.id, displayName: "Mac 7", address: "fe80::7%en9",
            fingerprint: String(repeating: "8", count: 64),
            controlPort: 19_819, bridgeMember: "en9",
            rdmaDevice: "rdma_en9", mappingState: .ready,
            disabledReason: nil, trustedPeerID: nil)
        var pinned = followed
        pinned.follow(substituted)
        var otherMac = followed
        otherMac.follow(peer(8))
        check(
            followed.peer.bridgeMember == "en5" &&
                followed.linkLine == "Pairing over Thunderbolt 4." &&
                followed.code == pairing.code &&
                pinned.peer == followed.peer &&
                otherMac.peer == followed.peer,
            "the sheet did not follow its own Mac's card, or followed a card that is not its Mac's")
        pairing.phase = .trusting
        check(
            !pairing.canTrust && pairing.isTrusting &&
                pairing.showsConsequence,
            "Pair is disabled while trusting")
        pairing.phase = .peerDisappeared
        check(!pairing.canTrust && pairing.showsConsequence,
              "Pair is disabled once the Mac left the cable")
        let failure = RotorFSActionErrorPresentation(
            code: "peer_unavailable", step: "peer_trust",
            message: "The Mac did not answer.", recovery: "Retry.")
        pairing.phase = .failed(failure)
        // The failure and its recovery are the message the reader acts
        // on; the standing sentence about what trusting does is withheld
        // under them rather than read as the rest of it.
        check(
            pairing.error == failure && !pairing.canTrust &&
                !pairing.showsConsequence,
            "a failed trust keeps its error for the sheet and withholds the standing explanation under it")
        pairing.retry()
        check(
            pairing.phase == .ready && pairing.canTrust &&
                pairing.showsConsequence,
            "Retry returns a failed pairing to ready, with the explanation back")
        pairing.phase = .trusting
        pairing.retry()
        check(pairing.phase == .trusting, "Retry does not interrupt a trust in flight")
        // The wait on the other Mac's person is the same call still
        // running, so Cancel keeps meaning "cancel it" and Trust stays
        // disabled; the line under the code keeps the comparison up.
        pairing.phase = .waitingForPeer
        check(
            pairing.isTrusting && !pairing.canTrust &&
                pairing.showsConsequence &&
                pairing.waitingNotice ==
                    "Waiting for Mac 7 to confirm. Compare the codes.",
            "the wait counts as trusting, disables Pair, and says what both people are comparing")
        // A sheet with no code says why instead of showing a code
        // instruction over an empty code with a disabled Trust and no
        // other route: the notice is the store's, and the fallback covers
        // an identity the service calls ready that still yields no code.
        // The decision sheet on the Mac the other one is asking to trust:
        // the same code both Macs derive, the Trust sheet's own question,
        // and its own consequence, since it is one trust and there is one
        // description of it. Nothing is active while it is up, so Don't
        // Trust refuses rather than removing anything.
        let request = RotorFSTrustRequestState(
            trustID: uuid(41), displayName: "Studio",
            peerFingerprint: studioFingerprint,
            localFingerprint: localFingerprint,
            code: RotorFSPairingCode.derive(
                localFingerprint, studioFingerprint) ?? "",
            hardwareModel: "Mac15,14",
            previousVolumeName: nil)
        check(
            request.id == uuid(41) && request.trustID == uuid(41) &&
                request.code == RotorFSPairingCode.derive(
                    studioFingerprint, localFingerprint) &&
                request.hardwareModel == "Mac15,14",
            "the decision sheet is the epoch being asked about, with the code both Macs derive in either order")
        check(
            request.title == "Pair with Studio?" &&
                request.message ==
                    "Studio shows the same code. Pair only if the codes match.",
            "the decision sheet asks the pairing sheet's own question and says what the code is for")
        // A volume this Mac still holds from that Mac's revoked epoch:
        // the Agent refuses the answer until it is ejected, so the sheet
        // states the refusal in the Agent's own words and withholds
        // Trust. Don't Trust is never withheld.
        check(
            request.canApprove && request.refusal == nil,
            "the decision sheet withheld Pair with nothing mounted from a previous trust")
        let fenced = RotorFSTrustRequestState(
            trustID: uuid(41), displayName: "Studio",
            peerFingerprint: studioFingerprint,
            localFingerprint: localFingerprint,
            code: RotorFSPairingCode.derive(
                localFingerprint, studioFingerprint) ?? "",
            hardwareModel: "Mac15,14",
            previousVolumeName: "media")
        check(
            !fenced.canApprove &&
                fenced.refusal?.message ==
                    "\u{201C}media\u{201D} is still mounted from the previous pairing." &&
                fenced.refusal?.recovery ==
                    "Eject it in Finder, then pair again." &&
                fenced.refusal?.code == "peer_trust_volume_mounted",
            "the decision sheet offered Pair over a volume the Agent would refuse, or lost the refusal's own words")

        var noIdentity = RotorFSPairingSheetState(
            peer: lab, localFingerprint: nil,
            identityNotice: "RotorFS is still creating the identity of this Mac.")
        check(
            noIdentity.code == nil && noIdentity.localFingerprint == nil &&
                !noIdentity.canTrust && noIdentity.codeInstruction == nil &&
                noIdentity.codeUnavailableNotice ==
                    "RotorFS is still creating the identity of this Mac.",
            "without a local identity there is no code, no Pair, no code instruction, and a notice saying why")
        let unexplained = RotorFSPairingSheetState(
            peer: lab, localFingerprint: nil)
        check(
            unexplained.codeUnavailableNotice ==
                RotorFSPairingSheetState.unusableIdentityNotice,
            "a missing code with nothing known about the identity still explains itself")
        noIdentity.updateLocalIdentity(
            fingerprint: localFingerprint, notice: nil)
        check(
            noIdentity.localFingerprint == localFingerprint &&
                noIdentity.code == expected && noIdentity.canTrust &&
                noIdentity.codeUnavailableNotice == nil &&
                noIdentity.codeInstruction != nil,
            "the identity arriving after the sheet opened derives the code and enables Pair")
        noIdentity.updateLocalIdentity(
            fingerprint: nil, notice: "The identity is unavailable.")
        check(
            noIdentity.localFingerprint == nil && noIdentity.code == nil &&
                !noIdentity.canTrust &&
                noIdentity.codeUnavailableNotice ==
                    "The identity is unavailable.",
            "the identity going away clears the code and Pair and says why")
        noIdentity.phase = .failed(failure)
        noIdentity.updateLocalIdentity(
            fingerprint: localFingerprint, notice: nil)
        check(
            noIdentity.code == expected && !noIdentity.canTrust &&
                noIdentity.error == failure,
            "a failed sheet takes the code without leaving its failure")
        noIdentity.retry()
        check(noIdentity.canTrust, "Try Again on it then offers Pair with the code")
        let uncanonical = RotorFSPairingSheetState(
            peer: lab, localFingerprint: "ABC")
        check(
            uncanonical.code == nil && !uncanonical.canTrust &&
                uncanonical.codeUnavailableNotice ==
                    RotorFSPairingSheetState.unusableIdentityNotice,
            "a non-canonical fingerprint yields no code")
        noIdentity.updateLocalIdentity(fingerprint: "ABC", notice: nil)
        check(
            noIdentity.localFingerprint == "ABC" && noIdentity.code == nil,
            "a non-canonical fingerprint arriving later clears the code too")

        var sheet = RotorFSShareFolderSheetState()
        check(
            !sheet.canCreate && sheet.access == .readOnly &&
                sheet.phase == .editing && !sheet.isCreating &&
                sheet.error == nil &&
                RotorFSShareFolderSheetState.title == "Share a Folder" &&
                sheet.accessFootnote ==
                    "Paired computers can open files in this folder but can’t change them.",
            "the share sheet opens empty, read only, and cannot share yet")
        sheet.folder = RotorFSShareFolderSelection(
            path: "/Users/tester/notes", name: "notes", grant: Data([0x01]))
        sheet.access = .readWrite
        check(
            sheet.canCreate &&
                sheet.accessFootnote ==
                    "Paired computers can change and delete files in this folder. You can switch to Read only at any time.",
            "Share needs the folder grant only; Read & write is explained, not confirmed")
        sheet.phase = .creating
        check(sheet.isCreating && sheet.canCreate, "creating keeps the folder")
        let shareFailure = RotorFSActionErrorPresentation(
            code: "share_exists", step: "share_creation",
            message: "That folder is already shared.", recovery: "Choose another.")
        sheet.phase = .failed(shareFailure)
        check(sheet.error == shareFailure, "a failed share keeps its error")
        sheet.retry()
        check(
            sheet.phase == .editing && sheet.folder != nil &&
                sheet.access == .readWrite,
            "Try Again returns to editing with the folder and access kept")
    }

    /// The alerts the Connections view raises: what Remove Trust promises, the
    /// sentence it adds where the Mac has a saved connection to forget,
    /// and the last one it owes while a volume from that Mac is in
    /// Finder. Each sentence is earned by the card's own counts, so a Mac
    /// trusted but never connected to hears only the first.
    private static func testAlertStates() {
        let studio = trustedStudio(catalog: nil)
        let quiet = RotorFSTrustRevocationState(mac: studio)
        check(
            quiet.alertTitle == "Unpair “Studio”?" &&
                quiet.mountedFolderCount == 0 &&
                quiet.savedConnectionCount == 0 &&
                quiet.message == RotorFSTrustRevocationState.consequence &&
                quiet.message ==
                    "Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again.",
            "Unpair over a Mac with nothing saved states what it does and stops there")
        let saved = RotorFSTrustRevocationState(
            mac: studio, savedConnectionCount: 1)
        check(
            saved.message ==
                "Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again. RotorFS also forgets the saved connections to folders on this Mac." &&
                saved.message.hasSuffix(
                    RotorFSTrustRevocationState.forgottenConnections),
            "Unpair over a Mac with a saved connection says the connection goes with the trust")
        let mounted = RotorFSTrustRevocationState(
            mac: studio, mountedFolderCount: 1, savedConnectionCount: 1)
        check(
            mounted.message ==
                "Every folder open between the two computers closes, and neither Mac can open the other’s folders until they are paired again. RotorFS also forgets the saved connections to folders on this Mac. A folder still in Finder stays, with its saved connection, until you eject it." &&
                mounted.message.hasSuffix(
                    RotorFSTrustRevocationState.mountedConsequence),
            "Unpair over a mounted volume names the eject step RotorFS cannot take, and the record it keeps with it")

        // The Agent's configuration failures carry its own taxonomy in
        // front of the sentence; a row shows the sentence.
        let raw = RotorFSActionErrorPresentation(
            code: "invalid_configuration", step: "connection",
            message: "Invalid RotorFS configuration: the authenticated peer no longer publishes this share",
            recovery: "Review the RotorFS configuration requirement shown in the message.")
        check(
            RotorFSActionErrorPresentation.readableMessage(raw.message) ==
                "The authenticated peer no longer publishes this share." &&
                // Most details are written as clause tails to follow the
                // prefix; the few written as whole sentences keep the one
                // stop they already have.
                RotorFSActionErrorPresentation.readableMessage(
                    "Invalid RotorFS configuration: Only an active peer trust can create a saved connection.") ==
                    "Only an active peer trust can create a saved connection." &&
                RotorFSActionErrorPresentation.readableMessage(
                    "RotorFS could not read its inventory.") ==
                    "RotorFS could not read its inventory." &&
                RotorFSActionErrorPresentation.readableMessage(
                    RotorFSActionErrorPresentation
                        .invalidConfigurationPrefix) ==
                    RotorFSActionErrorPresentation.invalidConfigurationPrefix,
            "the Agent's configuration prefix is dropped and the detail reads as a finished sentence")
        let readable = RotorFSActionErrorPresentation(
            code: raw.code, step: raw.step,
            message: RotorFSActionErrorPresentation.readableMessage(
                raw.message),
            recovery: raw.recovery)
        let named = readable.namingDroppedShare(of: "Studio")
        check(
            named.message == "Studio no longer shares this folder." &&
                named.recovery ==
                    "Ask Studio to share the folder again, or forget this saved connection." &&
                named.code == "invalid_configuration" &&
                named.step == "connection",
            "the refusal for a folder its Mac stopped sharing is said in the row's own words")
        let other = RotorFSActionErrorPresentation(
            code: "invalid_configuration", step: "connection",
            message: "The authenticated remote share is stopped.",
            recovery: "r")
        check(
            other.namingDroppedShare(of: "Studio") == other &&
                readable.namingDroppedShare(of: "Studio") != readable,
            "only that one refusal is renamed; every other configuration failure keeps its own words")

        // A Connect the Agent refused with the catalog's own reason for not
        // serving the folder, and how a row reads it against newer catalog
        // entries.
        func catalogEntry(
            _ desired: RotorFSShareDesiredState, reason: String?
        ) -> RotorFSRemoteSharePresentation {
            RotorFSRemoteSharePresentation(
                id: uuid(12), name: "media", port: 19_822, access: .readOnly,
                desiredState: desired, available: reason == nil,
                detail: reason)
        }
        let turnedOff = catalogEntry(
            .stopped, reason: "The other Mac isn't sharing it.")
        let notServing = catalogEntry(.running, reason: "Stopped by its owner")
        let sharedAgain = catalogEntry(.running, reason: nil)
        check(
            turnedOff.refusalSentence == "The other Mac isn't sharing it." &&
                notServing.refusalSentence == "Stopped by its owner." &&
                sharedAgain.refusalSentence == nil,
            "a folder the catalog does not serve is refused in its reason, read as a row reads the Agent's configuration refusals")
        func refusal(
            code: String = "invalid_configuration",
            step: String = "peer_connect_share", _ message: String
        ) -> RotorFSActionErrorPresentation {
            RotorFSActionErrorPresentation(
                code: code, step: step,
                message: RotorFSActionErrorPresentation.readableMessage(message),
                recovery: "r")
        }
        let refusedOff = refusal(
            "Invalid RotorFS configuration: The other Mac isn't sharing it.")
        let refusedUnavailable = refusal(
            "Invalid RotorFS configuration: Stopped by its owner")
        check(
            refusedOff.connectRefusalSentence ==
                "The other Mac isn't sharing it." &&
                refusal(code: "connection_failed", step: "connection",
                        "Invalid RotorFS configuration: The other Mac isn't sharing it.")
                    .connectRefusalSentence == "The other Mac isn't sharing it." &&
                refusal(code: "connection_failed", step: "connection_reconnect",
                        "Invalid RotorFS configuration: The other Mac isn't sharing it.")
                    .connectRefusalSentence == nil &&
                refusal(code: "mount_failed", step: "connection",
                        "The other Mac isn't sharing it.")
                    .connectRefusalSentence == nil,
            "a Connect's configuration refusal and its failed session can be the catalog's refusal; a Reconnect's or a mount's never is")

        // The row reads the store's record against the folder's entry.
        let failedOff = RotorFSMountPresentation(
            id: uuid(14), peerTrustID: uuid(13), remoteShareID: uuid(12),
            name: "media", peerName: "Studio", shareName: "media",
            mountPath: "", access: .readOnly,
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 1),
            state: .failed, mounted: false, transport: nil, routeClass: nil,
            trust: .active,
            detail: "Invalid RotorFS configuration: The other Mac isn't sharing it.")
        func mediaRow(
            _ entry: RotorFSRemoteSharePresentation,
            error: RotorFSActionErrorPresentation? = nil,
            refusal: RotorFSCatalogRefusal? = nil,
            mount: RotorFSMountPresentation? = nil
        ) -> RotorFSMacFolderRow {
            let id = RotorFSMacFolderRow.ID(trustID: uuid(13), shareID: entry.id)
            return RotorFSUISnapshot.folderRows(
                catalog: RotorFSCatalogPresentation(
                    observedAt: Date(timeIntervalSinceReferenceDate: 9),
                    shares: [entry]),
                mounts: mount.map { [$0] } ?? [], macID: "studio",
                macDisplayName: "Studio", trustID: uuid(13), isOnline: true,
                allowsActions: true, allowsRecordActions: true, pending: [],
                errors: error.map { [id: $0] } ?? [:],
                refusals: refusal.map { [id: $0] } ?? [:])[0]
        }
        let offRecord = RotorFSCatalogRefusal(
            sentence: "The other Mac isn't sharing it.")
        let unavailableRecord = RotorFSCatalogRefusal(
            sentence: "Stopped by its owner.")
        var answeredOff = offRecord
        answeredOff.isAnswered = true
        let refusedHere = mediaRow(
            notServing, error: refusedUnavailable, refusal: unavailableRecord)
        check(
            refusedHere.statusLine == "Unavailable" &&
                refusedHere.attentionLine == "Stopped by its owner." &&
                refusedHere.availabilityNote == nil &&
                refusedHere.offersDismissError &&
                mediaRow(notServing).availabilityNote == "Stopped by its owner",
            "a Connect refused in the reason of an unavailable folder says that reason once, as its attention line")
        let answeredEarly = mediaRow(
            sharedAgain, error: refusedOff, refusal: offRecord)
        let answeredLater = mediaRow(
            sharedAgain, error: refusedOff, refusal: answeredOff)
        check(
            answeredEarly.attentionLine == nil &&
                answeredEarly.activeError == nil &&
                answeredEarly.offersConnect &&
                answeredEarly.statusLine == "Read only" &&
                answeredEarly.recoveryLine ==
                    "The folder is available again. Connect to use it." &&
                answeredEarly.offersDismissError &&
                answeredLater.recoveryLine == answeredEarly.recoveryLine &&
                answeredLater.attentionLine == nil,
            "a shared entry answers the refusal on the row, before the store's next pass and after it")
        let offAgain = mediaRow(turnedOff, error: refusedOff, refusal: answeredOff)
        check(
            offAgain.statusLine == "Not sharing" &&
                offAgain.attentionLine == nil &&
                offAgain.recoveryLine == nil &&
                offAgain.availabilityNote == nil &&
                !offAgain.offersDismissError,
            "an answered refusal does not come back with its old reason, and leaves nothing to dismiss")
        let superseded = mediaRow(notServing, error: refusedOff, refusal: offRecord)
        check(
            superseded.statusLine == "Unavailable" &&
                superseded.attentionLine == nil &&
                superseded.availabilityNote == "Stopped by its owner" &&
                superseded.recoveryLine == nil,
            "an entry that gives another reason answers the refusal too: the row says the current reason, once")
        check(
            mediaRow(sharedAgain, refusal: answeredOff).recoveryLine == nil &&
                mediaRow(sharedAgain, refusal: answeredOff).attentionLine == nil,
            "a record nothing on the row says any more, such as a dismissed error, shows no note")

        // A saved connection whose session the catalog check refused: the
        // Agent's failed record says the same sentence, and a shared entry
        // answers it the same way.
        let failedHere = mediaRow(turnedOff, refusal: offRecord, mount: failedOff)
        check(
            failedHere.failedStartSentence ==
                "The other Mac isn't sharing it." &&
                failedHere.statusLine == "Not sharing" &&
                failedHere.attentionLine == "The other Mac isn't sharing it." &&
                !failedHere.offersConnect,
            "a saved connection refused in the catalog's reason says it under Not sharing, with no Connect")
        let failedAnswered = mediaRow(
            sharedAgain, refusal: offRecord, mount: failedOff)
        check(
            failedAnswered.statusLine == "Read only" &&
                failedAnswered.offersConnect &&
                failedAnswered.attentionLine == nil &&
                failedAnswered.recoveryLine ==
                    "The folder is available again. Connect to use it." &&
                failedAnswered.canClearFailure &&
                mediaRow(sharedAgain, error: refusedOff, refusal: offRecord,
                       mount: failedOff).attentionLine == nil,
            "a shared entry answers the failed session's record as it answers the store's copy")
        let otherFailure = refusal(
            code: "connection_failure_dismissal",
            step: "connection_failure_dismissal", "The service is busy.")
        check(
            mediaRow(sharedAgain, error: otherFailure, refusal: answeredOff,
                   mount: failedOff).attentionLine == "The service is busy.",
            "another error beside the note keeps its own words, with no Reconnect label")
        let mountFailure = refusal(code: "mount_failed", "The folder did not mount.")
        check(
            mediaRow(sharedAgain, error: mountFailure).attentionLine ==
                "The folder did not mount." &&
                mediaRow(sharedAgain, error: mountFailure).recoveryLine == nil &&
                mediaRow(sharedAgain, error: mountFailure).offersDismissError,
            "a mount failure keeps its sentence beside a shared entry")
    }

    private static func peer(
        _ value: Int,
        mapping: RotorFSThunderboltPeerMappingState = .ready,
        bridgeMember: String? = "en3",
        rdmaDevice: String? = "rdma_en3",
        portLabel: String? = nil,
        linkCount: Int = 1
    ) -> RotorFSPhysicalPeerPresentation {
        RotorFSPhysicalPeerPresentation(
            id: uuid(value), displayName: "Mac \(value)",
            address: "fe80::\(value)%en3",
            fingerprint: String(repeating: String(value % 10), count: 64),
            controlPort: 19_819, bridgeMember: bridgeMember,
            rdmaDevice: rdmaDevice, mappingState: mapping,
            disabledReason: mapping == .ready ? nil : mapping.title,
            trustedPeerID: nil,
            portLabel: portLabel, linkCount: linkCount)
    }

    private static func uuid(_ value: Int) -> UUID {
        UUID(uuidString: String(
            format: "00000000-0000-0000-0000-%012d", value))!
    }

    /// The fixture the route and Monitoring questions are asked over:
    /// one trusted Mac, its folders, and the peer row that puts it on the
    /// cable. Every case below starts here and changes one thing.
    private static func routeFixture() -> (
        snapshot: RotorFSUISnapshot, mac: RotorFSTrustedMacPresentation,
        projects: RotorFSRemoteSharePresentation,
        renders: RotorFSRemoteSharePresentation,
        archive: RotorFSRemoteSharePresentation
    ) {
        let projects = RotorFSRemoteSharePresentation(
            id: uuid(101), name: "Projects", port: 19_821,
            access: .readWrite, desiredState: .running,
            available: true, detail: nil)
        let renders = RotorFSRemoteSharePresentation(
            id: uuid(102), name: "Renders", port: 19_822,
            access: .readOnly, desiredState: .running,
            available: true, detail: nil)
        let archive = RotorFSRemoteSharePresentation(
            id: uuid(103), name: "Archive", port: 19_823,
            access: .readOnly, desiredState: .running,
            available: true, detail: nil)
        let mac = trustedStudio(catalog: RotorFSCatalogPresentation(
            observedAt: Date(timeIntervalSince1970: 1_700_000_500),
            shares: [projects, renders, archive]))
        var snapshot = RotorFSUISnapshot()
        snapshot.serviceAvailable = true
        snapshot.mountInventoryAvailable = true
        snapshot.trustInventoryAvailable = true
        snapshot.physicalPeerInventoryAvailable = true
        snapshot.lastUpdated = Date(timeIntervalSince1970: 1_700_000_410)
        snapshot.trustedMacs = [mac]
        snapshot.physicalPeers = [RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil,
            trustedPeerID: mac.id,
            hardwareModel: "Mac17,2")]
        return (snapshot, mac, projects, renders, archive)
    }

    /// The route that reaches a Mac: the name the line under the Mac's
    /// name starts with, the link that name stands for, so no reader
    /// parses the name back to learn it, and the folders open over it,
    /// which the Connections view's line counts.
    private static func testRouteValue() {
        let fixture = routeFixture()
        let projects = fixture.projects
        let renders = fixture.renders
        let archive = fixture.archive
        let mac = fixture.mac

        var overCable = fixture.snapshot
        overCable.mounts = [mount(
            60, share: projects, state: .running, mounted: true,
            transport: .rdma)]
        check(
            overCable.route(mac)?.link == .thunderbolt &&
                overCable.route(mac)?.title == "Thunderbolt" &&
                overCable.route(mac)?.folderLinks == [.thunderbolt] &&
                overCable.route(mac)?.openFolders == 1,
            "a folder over the cable names the cable and counts itself")

        var offCable = overCable
        offCable.physicalPeers = []
        offCable.mounts = []
        check(
            offCable.route(mac) == nil &&
                offCable.macCards()[0].route == nil,
            "an offline Mac has no route at all")

        // The scan alone names the cable for a Mac with nothing open, and
        // the count says so rather than borrowing a number from the link.
        var cableOnly = fixture.snapshot
        cableOnly.mounts = []
        check(
            cableOnly.route(mac)?.link == .thunderbolt &&
                cableOnly.route(mac)?.title == "Thunderbolt" &&
                cableOnly.route(mac)?.folderLinks.isEmpty == true &&
                cableOnly.route(mac)?.openFolders == 0,
            "a Mac on the cable with nothing open is on the cable with no folders open")

        // The best-ranked class names the Mac; each folder keeps the link
        // it opened over, so the two numbers come from one population.
        var twoLinks = fixture.snapshot
        twoLinks.physicalPeerInventoryStale = true
        twoLinks.mounts = [
            mount(
                61, share: projects, state: .running, mounted: true,
                transport: .authenticatedTCP, routeClass: .ethernet),
            mount(
                62, share: renders, state: .running, mounted: true,
                transport: .authenticatedTCP, routeClass: .wifi),
        ]
        check(
            twoLinks.route(mac)?.link == .ethernet &&
                twoLinks.route(mac)?.title == "Ethernet" &&
                twoLinks.route(mac)?.folderLinks == [.ethernet, .wifi] &&
                twoLinks.route(mac)?.openFolders == 2,
            "a Mac with folders over two links is named by the better and counts both")

        var threeLinks = twoLinks
        threeLinks.physicalPeerInventoryStale = false
        threeLinks.mounts.append(mount(
            63, share: archive, state: .running, mounted: true,
            transport: .rdma))
        check(
            threeLinks.route(mac)?.link == .thunderbolt &&
                threeLinks.route(mac)?.folderLinks ==
                    [.thunderbolt, .ethernet, .wifi] &&
                threeLinks.route(mac)?.openFolders == 3,
            "folders over three links are listed best first")

        // Authenticated TCP with nothing naming the link is the network
        // with no name, which is the unknown link's whole meaning.
        var unnamed = fixture.snapshot
        unnamed.physicalPeerInventoryStale = true
        unnamed.mounts = [mount(
            64, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP)]
        check(
            unnamed.route(mac)?.link == .unknown &&
                unnamed.route(mac)?.title == "Network" &&
                unnamed.route(mac)?.folderLinks == [.unknown],
            "a network route nothing named is the unknown link, named Network")

        // The live gate is the route's: an RDMA volume the Agent has not
        // reaped over a cable a current scan denies carries nothing, so
        // it is neither a folder open nor a reason to name the cable.
        var unreaped = fixture.snapshot
        unreaped.physicalPeers = []
        unreaped.mounts = [
            mount(
                65, share: projects, state: .running, mounted: true,
                transport: .rdma),
            mount(
                66, share: renders, state: .running, mounted: true,
                transport: .authenticatedTCP, routeClass: .wifi),
        ]
        check(
            unreaped.route(mac)?.link == .wifi &&
                unreaped.route(mac)?.folderLinks == [.wifi] &&
                unreaped.route(mac)?.openFolders == 1,
            "an unreaped volume over a denied cable is no folder open and names no cable")
        var stopped = fixture.snapshot
        stopped.mounts = [mount(
            67, share: projects, state: .stopped, mounted: true,
            transport: .rdma)]
        check(
            stopped.route(mac)?.folderLinks.isEmpty == true &&
                stopped.route(mac)?.openFolders == 0,
            "a stopped volume waiting on its eject is not a folder open")

        // An inbound session is a folder of this Mac's being read, not a
        // folder this Mac has open, so it names the route and counts for
        // nothing.
        var inbound = fixture.snapshot
        inbound.physicalPeers = []
        inbound.mounts = []
        inbound.shares = [RotorFSSharePresentation(
            id: uuid(30), name: "notes", path: "/Users/tester/notes",
            port: 19_820, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [RotorFSRuntimeSessionPresentation(
                shareID: uuid(30), trustID: mac.id,
                clientFingerprint: studioFingerprint, access: .readOnly,
                transport: .rdma)])]
        check(
            inbound.route(mac)?.link == .thunderbolt &&
                inbound.route(mac)?.folderLinks.isEmpty == true &&
                inbound.route(mac)?.openFolders == 0,
            "a Mac reading a folder here names the route it reads over and opens none")

        // A session names the route as a connection does, and the cable
        // wins wherever a route uses it, so a Mac reading a folder here
        // over the cable while its own folder is open over Ethernet is
        // reached over Thunderbolt and counts that folder as one open over
        // a lesser link.
        var mixed = inbound
        mixed.physicalPeerInventoryStale = true
        mixed.mounts = [mount(
            67, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .ethernet)]
        check(
            mixed.route(mac)?.link == .thunderbolt &&
                mixed.route(mac)?.folderLinks == [.ethernet] &&
                mixed.route(mac)?.openFolders == 1 &&
                mixed.macCards().first?.route?.folderLinks == [.ethernet],
            "a Mac read over the cable with its own folder open over Ethernet is named by the cable and counts the folder as one over Ethernet")

        check(
            RotorFSMacRoute.openFoldersLine(0, toEject: 0) == "No folders open" &&
                RotorFSMacRoute.openFoldersLine(1, toEject: 0) == "1 folder open" &&
                RotorFSMacRoute.openFoldersLine(2, toEject: 0) == "2 folders open" &&
                RotorFSMacRoute.openFoldersLine(7, toEject: 0) == "7 folders open",
            "how many folders are open has three forms and no fourth")

        // "Folders open" and "volumes in Finder" are two questions. A
        // revoked epoch's volume is still in Finder — the revocation
        // alert has to say so — and is carried by no live route.
        var revoked = fixture.snapshot
        revoked.trustedMacs = [
            mac,
            trustedStudio(
                id: uuid(44), fingerprint: studioFingerprint,
                state: .revoked, catalog: nil),
        ]
        revoked.mounts = [
            mount(
                68, share: projects, state: .running, mounted: true,
                transport: .rdma),
            mount(
                69, share: renders, trustID: uuid(44), state: .running,
                mounted: true, trust: .revoked, transport: .rdma),
        ]
        let revokedCard = revoked.macCards()[0]
        check(
            revokedCard.mountedVolumeCount == 2 &&
                revokedCard.route?.openFolders == 1,
            "a revoked epoch's volume is still in Finder and is not a folder open")
    }

    /// What Monitoring calls the link, from the Connections view's own cards:
    /// the one trusted Mac online by name, how many where there are more.
    private static func testMonitoringNamesItsLink() {
        let fixture = routeFixture()
        let projects = fixture.projects
        let laptop = trustedStudio(
            id: uuid(42), fingerprint: laptopFingerprint, catalog: nil)
        var snapshot = fixture.snapshot
        snapshot.trustedMacs = [fixture.mac, laptop]
        snapshot.mounts = [
            mount(
                70, share: projects, state: .running, mounted: true,
                transport: .authenticatedTCP, routeClass: .wifi),
            mount(
                71, share: projects, trustID: laptop.id, state: .running,
                mounted: true, transport: .authenticatedTCP,
                routeClass: .ethernet),
        ]
        var offline = snapshot
        offline.physicalPeers = []
        offline.mounts = [mount(
            72, share: projects, trustID: laptop.id, state: .running,
            mounted: true, transport: .authenticatedTCP,
            routeClass: .ethernet)]
        // A trust being confirmed and a Mac merely found on the cable are
        // cards too, and neither counts as a Mac on the link.
        var mixed = offline
        mixed.trustedMacs = [
            fixture.mac,
            laptop,
            trustedStudio(
                id: uuid(45), fingerprint: String(repeating: "d", count: 64),
                state: .prepared, catalog: nil),
        ]
        mixed.physicalPeers = [RotorFSPhysicalPeerPresentation(
            id: uuid(8), displayName: "Booth", address: "fe80::8%en3",
            fingerprint: String(repeating: "e", count: 64),
            controlPort: 19_819, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil, trustedPeerID: nil,
            hardwareModel: "Mac16,10")]
        let cards = mixed.macCards()
        check(cards.count == 4 && cards.filter(\.isTrusted).count == 2,
              "the mixed fixture is two trusted Macs, one trust being confirmed and one Mac found on the cable")
        // Monitoring names its link after the Macs on it: the one online
        // trusted Mac by name, how many where there are more, and RotorFS
        // while none is. A trust being confirmed and a Mac merely found on
        // the cable are not on it.
        check(
            RotorFSActivityTitle.of(cards: snapshot.macCards()) == "2 computers" &&
                RotorFSActivityTitle.of(cards: cards) == laptop.displayName &&
                RotorFSActivityTitle.of(cards: []) == "RotorFS",
            "Monitoring names its link by the trusted Macs online")

        // A folder whose session ended under a volume still in Finder is on
        // its way back while RotorFS resumes it. With both cables out
        // nothing reaches its Mac, but the link keeps that Mac's name and
        // says what the folder's row says. A folder waiting for a press is
        // not on its way back, and the link is RotorFS's again.
        func resuming(
            state: RotorFSRunState, interrupted: Bool = true,
            movingToFasterLink: Bool = false
        ) -> [RotorFSMacCardPresentation] {
            var resume = offline
            resume.trustedMacs = [fixture.mac]
            resume.mounts = [mount(
                73, share: projects, state: state, mounted: true,
                transport: .rdma,
                interruption: interrupted ? RotorFSConnectionInterruption(
                    eventID: uuid(81), connectionID: uuid(73),
                    occurredAt: Date(timeIntervalSince1970: 1_700_000_400),
                    previousTransport: "rdma", cause: .transportLost,
                    mountOutcome: .exactPresent,
                    detail: "The session ended.", resumable: true,
                    diagnosticReason: .extensionTerminalReport,
                    reconnectsAutomatically: false) : nil,
                movingToFasterLink: movingToFasterLink)]
            return resume.macCards()
        }
        let reconnecting = resuming(state: .starting)
        let upgrading = resuming(
            state: .starting, interrupted: false, movingToFasterLink: true)
        let waiting = resuming(state: .failed)
        check(
            reconnecting.count == 1 && !reconnecting[0].isOnline &&
                reconnecting[0].resumeTitle ==
                    RotorFSMacFolderRow.reconnectingTitle &&
                RotorFSActivityTitle.of(cards: reconnecting) ==
                    fixture.mac.displayName &&
                RotorFSActivityTitle.resumeTitle(cards: reconnecting) ==
                    RotorFSMacFolderRow.reconnectingTitle &&
                RotorFSActivityTitle.of(cards: upgrading) ==
                    fixture.mac.displayName &&
                RotorFSActivityTitle.resumeTitle(cards: upgrading) ==
                    RotorFSMacFolderRow.upgradingTitle &&
                RotorFSActivityTitle.resumeTitle(
                    cards: upgrading + reconnecting) ==
                    RotorFSMacFolderRow.reconnectingTitle &&
                !waiting[0].isOnline && waiting[0].resumeTitle == nil &&
                RotorFSActivityTitle.of(cards: waiting) == "RotorFS" &&
                RotorFSActivityTitle.resumeTitle(cards: waiting) == nil,
            "a Mac whose folder is resuming names the link, which says the row's words")
    }

    /// Use Faster Link: offered on a folder that runs, mounted, on a route
    /// slower than one now reaching its Mac — the network beside the cable,
    /// or fewer Thunderbolt links than reach it where the volume reads
    /// across several — and never on a volume mounted to read over one
    /// link, whose more-links line names the eject and a new Connect
    /// instead. A press in flight withdraws the button and says RotorFS is
    /// upgrading the connection, and so does the resume that takes the
    /// handed-over volume, and so does an upgrade the Agent says it is
    /// making with no press here.
    private static func testUpgradeOffer() {
        let fixture = routeFixture()
        let projects = fixture.projects
        func row(_ cards: [RotorFSMacCardPresentation]) -> RotorFSMacFolderRow? {
            cards.first?.folders.first { $0.shareID == projects.id }
        }
        var overNetwork = fixture.snapshot
        overNetwork.mounts = [mount(
            90, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)]
        let offered = row(overNetwork.macCards())
        check(
            offered?.offersUpgrade == true &&
                offered?.fasterLinkLine == RotorFSMacFolderRow.cableAvailableLine &&
                offered?.offersReconnect == false &&
                offered?.statusLine == "Read & write",
            "a folder over the network beside the cable offers Use Faster Link")
        let pressed = row(overNetwork.macCards(
            pending: [offered!.id], upgrading: [offered!.id]))
        check(
            pressed?.offersUpgrade == false && pressed?.isUpgrading == true &&
                pressed?.statusLine == RotorFSMacFolderRow.upgradingTitle &&
                pressed?.attentionLine == nil,
            "a press in flight withdraws the button and says the folder is upgrading its connection")
        let handover = RotorFSConnectionInterruption(
            eventID: uuid(93), connectionID: uuid(91),
            occurredAt: Date(timeIntervalSince1970: 1_700_000_400),
            previousTransport: "authenticated_tcp", cause: .handover,
            mountOutcome: .exactPresent,
            detail: "RotorFS is upgrading the connection to a faster link. The volume is still mounted.",
            resumable: false, diagnosticReason: .handover)
        var resuming = fixture.snapshot
        resuming.mounts = [mount(
            91, share: projects, state: .starting, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi,
            interruption: handover)]
        let moving = row(resuming.macCards(
            pending: [offered!.id], upgrading: [offered!.id]))
        check(
            moving?.isUpgrading == true &&
                moving?.statusLine == RotorFSMacFolderRow.upgradingTitle &&
                moving?.offersUpgrade == false &&
                moving?.offersReconnect == false,
            "the resume that takes the handed-over volume says the folder is upgrading its connection while the press waits for it")
        let retried = row(resuming.macCards())
        check(
            retried?.isUpgrading == false &&
                retried?.statusLine == RotorFSMacFolderRow.reconnectingTitle,
            "an attempt on a handover nobody is pressing reads as a reconnect")
        // The Agent's own upgrade, or a press from another window: the
        // Agent says the folder is upgrading its connection, from the
        // handover to the resume.
        var draining = overNetwork
        draining.mounts = [mount(
            90, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi,
            movingToFasterLink: true)]
        let automatic = row(draining.macCards())
        check(
            automatic?.isUpgrading == true &&
                automatic?.statusLine == RotorFSMacFolderRow.upgradingTitle &&
                automatic?.offersUpgrade == false,
            "an upgrade the Agent makes with no press here withdraws the button and says the folder is upgrading its connection")
        resuming.mounts = [mount(
            91, share: projects, state: .starting, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi,
            interruption: handover, movingToFasterLink: true)]
        let automaticResume = row(resuming.macCards())
        check(
            automaticResume?.isUpgrading == true &&
                automaticResume?.statusLine ==
                    RotorFSMacFolderRow.upgradingTitle &&
                automaticResume?.offersReconnect == false,
            "the resume of the Agent's own upgrade says the folder is upgrading its connection, not reconnecting")
        // The Agent is about to look after the cable came up: the row says
        // the folder is upgrading its connection rather than offering the
        // press, and neither the row nor its Mac names the link. Once the
        // looks are done, the offer stands again.
        var looking = overNetwork
        looking.mounts = [mount(
            90, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi,
            awaitsFasterLinkLook: true)]
        let lookingCards = looking.macCards()
        let awaiting = row(lookingCards)
        check(
            awaiting?.awaitsAutomaticMove == true &&
                awaiting?.isUpgrading == true &&
                awaiting?.statusLine == RotorFSMacFolderRow.upgradingTitle &&
                awaiting?.offersUpgrade == false &&
                awaiting?.fasterLinkLine == nil &&
                lookingCards.first?.fasterLinkLine == nil,
            "while the Agent is about to upgrade the folder's connection to a faster link, the row says RotorFS is upgrading the connection and offers nothing")
        var quiet = overNetwork
        quiet.mounts = [mount(
            90, share: projects, state: .running, mounted: true,
            transport: .rdma, routeClass: .thunderbolt,
            awaitsFasterLinkLook: true)]
        check(
            row(quiet.macCards())?.isUpgrading == false &&
                row(quiet.macCards())?.statusLine == "Read & write",
            "a look the App sees nothing faster for changes nothing on the row")

        // More links than the folder reads over: the button where the
        // volume reads across several, the eject where it reads over one.
        var lanes = fixture.snapshot
        lanes.multiLinkEnabled = true
        lanes.physicalPeers = [RotorFSPhysicalPeerPresentation(
            id: uuid(5), displayName: "Studio", address: "fe80::5%en3",
            fingerprint: studioFingerprint, controlPort: 19_819,
            bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil,
            trustedPeerID: fixture.mac.id, hardwareModel: "Mac17,2",
            standaloneLinkCount: 2)]
        lanes.mounts = [mount(
            92, share: projects, state: .running, mounted: true,
            transport: .rdma, routeClass: .thunderbolt,
            readLanes: 1, multiLink: true)]
        let several = lanes.macCards()
        check(
            row(several)?.offersUpgrade == true &&
                row(several)?.moreLinksLine == RotorFSMacFolderRow.moreLinksLine &&
                several.first?.moreLinksLine ==
                    "More Thunderbolt links are available. Click Use Faster Link on \u{201C}Projects\u{201D}.",
            "a volume reading across several links offers Use Faster Link for the links it does not use")
        lanes.mounts = [mount(
            92, share: projects, state: .running, mounted: true,
            transport: .rdma, routeClass: .thunderbolt,
            readLanes: 1, multiLink: false)]
        let single = lanes.macCards()
        check(
            row(single)?.offersUpgrade == false &&
                row(single)?.moreLinksLine == RotorFSMacFolderRow.moreLinksEjectLine &&
                single.first?.moreLinksLine ==
                    "More Thunderbolt links are available. Eject \u{201C}Projects\u{201D} in Finder, then connect it again to use them.",
            "a volume mounted to read over one link names the eject and a new Connect")
    }

    /// A folder that runs over the network because its Thunderbolt port
    /// had no RDMA queue pair to give says so on its row while it runs: the
    /// catalog's sentence and what frees the port, under its report code,
    /// beside the offer of the cable and the Use Faster Link the recovery
    /// names. The folder is connected, so its status line is its access. A
    /// folder that could not connect at all, with no other route, says the
    /// same sentence with the recovery of a Connect. A folder with no such
    /// note says nothing.
    private static func testQueuePairsNote() {
        let fixture = routeFixture()
        let projects = fixture.projects
        func row(_ snapshot: RotorFSUISnapshot) -> RotorFSMacFolderRow? {
            snapshot.macCards().first?.folders.first { $0.shareID == projects.id }
        }
        let message = RotorFSQueuePairsUnavailable.message
        var downgraded = fixture.snapshot
        downgraded.mounts = [mount(
            94, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .ethernet,
            detail: message)]
        let noted = row(downgraded)
        check(
            noted?.attentionLine ==
                message + " " + RotorFSQueuePairsUnavailable.recovery &&
                noted?.attentionLine.flatMap(RotorFSReportCode.matching)?.code ==
                    "RFS-434",
            "a folder downgraded for want of a queue pair says why, under its code: \(noted?.attentionLine ?? "nil")")
        check(
            noted?.fasterLinkLine == RotorFSMacFolderRow.cableAvailableLine &&
                noted?.offersUpgrade == true &&
                noted?.statusLine == "Read & write",
            "the note takes neither the cable's offer nor the folder's status")

        var quiet = fixture.snapshot
        quiet.mounts = [mount(
            94, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .ethernet)]
        check(
            row(quiet)?.attentionLine == nil,
            "a folder over the network with no note needs no attention")

        var failed = fixture.snapshot
        failed.mounts = [mount(
            94, share: projects, state: .failed, mounted: false,
            detail: message)]
        check(
            row(failed)?.attentionLine ==
                message + " " + RotorFSQueuePairsUnavailable.connectRecovery &&
                row(failed)?.attentionLine.flatMap(
                    RotorFSReportCode.matching)?.code == "RFS-434",
            "a folder that could not connect for want of a queue pair says to connect again: \(row(failed)?.attentionLine ?? "nil")")
    }

    /// The faster link's sentence, which is one statement per Mac and has
    /// a plural because "it" cannot name either of two folders.
    private static func testFasterLinkPlural() {
        let fixture = routeFixture()
        let projects = fixture.projects
        let renders = fixture.renders
        let mac = fixture.mac
        var overNetwork = fixture.snapshot
        overNetwork.mounts = [mount(
            80, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)]
        let single = overNetwork.macCards()[0]
        check(
            single.folders.filter(\.cableIsAvailable).count == 1 &&
                single.fasterLinkLine ==
                    "Thunderbolt is available. Click Use Faster Link on \u{201C}Projects\u{201D}.",
            "one folder over the network beside the cable names it on the Mac's surfaces, where it would name the link")
        var two = overNetwork
        two.mounts.append(mount(
            81, share: renders, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi))
        let plural = two.macCards()[0]
        check(
            plural.folders.filter(\.cableIsAvailable).count == 2 &&
                plural.fasterLinkLine ==
                    RotorFSMacFolderRow.cableAvailableLines &&
                plural.fasterLinkLine ==
                    "Thunderbolt is available. Click Use Faster Link on each folder." &&
                plural.folders.allSatisfy {
                    $0.fasterLinkLine == nil ||
                        $0.fasterLinkLine ==
                            RotorFSMacFolderRow.cableAvailableLine
                },
            "two such folders say to eject each of them, while a row is still about one folder")

        // Ethernet's pair is the cable's one rank down, and the cable
        // wins wherever both are there.
        let ethernetMac = trustedStudio(
            catalog: mac.catalog, lastAuthenticatedLinkClass: .ethernet)
        var wired = fixture.snapshot
        wired.physicalPeerInventoryStale = true
        wired.trustedMacs = [ethernetMac]
        wired.mounts = [mount(
            82, share: projects, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi)]
        let wiredSingle = wired.macCards()[0]
        var wiredTwo = wired
        wiredTwo.mounts.append(mount(
            83, share: renders, state: .running, mounted: true,
            transport: .authenticatedTCP, routeClass: .wifi))
        let wiredPlural = wiredTwo.macCards()[0]
        check(
            wiredSingle.fasterLinkLine ==
                "Ethernet is available. Click Use Faster Link on \u{201C}Projects\u{201D}." &&
                wiredPlural.fasterLinkLine ==
                    RotorFSMacFolderRow.ethernetAvailableLines &&
                wiredPlural.fasterLinkLine ==
                    "Ethernet is available. Click Use Faster Link on each folder.",
            "Ethernet's statement has the same two forms as the cable's")
        var both = wiredTwo
        both.physicalPeerInventoryStale = false
        check(
            both.macCards()[0].fasterLinkLine ==
                RotorFSMacFolderRow.cableAvailableLines,
            "the cable's sentence wins where both links are available")
        var onCable = fixture.snapshot
        onCable.mounts = [mount(
            84, share: projects, state: .running, mounted: true,
            transport: .rdma)]
        check(
            onCable.macCards()[0].fasterLinkLine == nil,
            "a Mac whose folders are already on the best link says nothing")
        // An offer, not a fault: nothing is wrong, so neither link's line
        // carries a report code.
        check(
            RotorFSReportCode.matching(
                RotorFSMacFolderRow.cableAvailableLine) == nil &&
                RotorFSReportCode.matching(
                    RotorFSMacFolderRow.ethernetAvailableLine) == nil,
            "a faster link's line carries no report code")
    }

    /// The two Monitoring readings of this Mac's own shares: the folders
    /// more than one Mac is reading, and the sessions table. Both are
    /// gated by session truth, so a share carried forward through a
    /// refresh the Agent could not answer contributes neither.
    private static func testSessionsAndSharedFolders() {
        let studioTrust = uuid(41)
        let laptopTrust = uuid(42)
        var snapshot = RotorFSUISnapshot()
        snapshot.serviceAvailable = true
        snapshot.shareInventoryAvailable = true
        snapshot.trustedMacs = [
            trustedStudio(catalog: nil),
            trustedStudio(
                id: laptopTrust, fingerprint: laptopFingerprint,
                catalog: nil),
        ]
        check(
            snapshot.sessionsTable == .state("This Mac shares no folders yet.") &&
                snapshot.sessionsTable.line ==
                    "This Mac shares no folders yet." &&
                snapshot.sharedFolderRow == nil,
            "a Mac that shares nothing says so in the words its own card uses")
        var loading = snapshot
        loading.shareInventoryAvailable = false
        check(
            loading.sessionsTable ==
                .state(RotorFSUISnapshot.loadingPlaceholder) &&
                loading.sharedFolderRow == nil,
            "a share inventory still loading is never called no sessions")

        let notes = RotorFSSharePresentation(
            id: uuid(30), name: "notes", path: "/Users/tester/notes",
            port: 19_820, access: .readWrite, desiredState: .running,
            state: .running, trustedMacs: 2, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [
                RotorFSRuntimeSessionPresentation(
                    shareID: uuid(30), trustID: studioTrust,
                    clientFingerprint: studioFingerprint,
                    access: .readWrite, transport: .rdma),
                RotorFSRuntimeSessionPresentation(
                    shareID: uuid(30), trustID: laptopTrust,
                    clientFingerprint: laptopFingerprint,
                    access: .readWrite, transport: .authenticatedTCP),
            ])
        let test = RotorFSSharePresentation(
            id: uuid(31), name: "Project-Data", path: "/Users/tester/test",
            port: 19_821, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [RotorFSRuntimeSessionPresentation(
                shareID: uuid(31), trustID: studioTrust,
                clientFingerprint: studioFingerprint,
                access: .readOnly, transport: .rdma)])
        var serving = snapshot
        serving.shares = [notes, test]
        check(
            serving.sessionsTable == .rows([
                RotorFSSessionRow(
                    shareID: uuid(30), trustID: studioTrust, folder: "notes",
                    mac: "Studio", access: "Read & write",
                    transport: "Thunderbolt"),
                RotorFSSessionRow(
                    shareID: uuid(30), trustID: laptopTrust, folder: "notes",
                    mac: "Studio", access: "Read & write",
                    transport: "Network"),
                RotorFSSessionRow(
                    shareID: uuid(31), trustID: studioTrust,
                    folder: "Project-Data", mac: "Studio",
                    access: "Read only", transport: "Thunderbolt"),
            ]) && serving.sessionsTable.line == nil,
            "the table lists a session per share in share order, with the four cells a session carries and the link in the Connections view's own words")
        check(
            serving.sharedFolderRow?.names == ["notes"] &&
                serving.sharedFolderRow?.title == "notes" &&
                serving.sharedFolderRow?.macCount == 2 &&
                serving.sharedFolderRow?.subtitle == "Serving 2 computers" &&
                serving.sharedFolderRow?.shareIDs == [uuid(30)] &&
                serving.sharedFolderRow?.id == uuid(30).uuidString,
            "a folder two Macs are reading is one row that counts the Macs")

        var onlyOne = snapshot
        onlyOne.shares = [test]
        check(
            onlyOne.sharedFolderRow == nil,
            "a folder one Mac is reading belongs to that Mac's row and to no shared one")
        for suppressed in [
            notes.withStaleRuntimeSessions(nil),
            notes.withStaleRuntimeSessions("The Agent could not list sessions."),
            RotorFSSharePresentation(
                id: uuid(30), name: "notes", path: "/Users/tester/notes",
                port: 19_820, access: .readWrite, desiredState: .running,
                state: .running, trustedMacs: 2, detail: nil,
                runtimeSessionsAvailable: false,
                runtimeSessions: notes.runtimeSessions),
        ] {
            var stale = snapshot
            stale.shares = [suppressed]
            check(
                stale.sharedFolderRow == nil,
                "a share whose session list does not describe now serves nobody the page can count")
        }

        var errored = snapshot
        errored.shares = [
            notes.withStaleRuntimeSessions(
                "The Agent could not list sessions."),
            test,
        ]
        check(
            errored.sessionsTable ==
                .state("The Agent could not list sessions.") &&
                errored.sharedFolderRow == nil,
            "a share the Agent could not answer for puts its own sentence where the rows were")
        var staleOnly = snapshot
        staleOnly.shares = [notes.withStaleRuntimeSessions(nil), test]
        check(
            staleOnly.sessionsTable ==
                .state(RotorFSUISnapshot.sessionsUnavailablePlaceholder) &&
                staleOnly.sessionsTable.line == "Sessions unavailable." &&
                staleOnly.sharedFolderRow == nil,
            "session truth that is merely stale says so in the placeholder family's own words")

        // A stopped share serves nothing and describes nothing, which is
        // not an outage: the table still lists what the running shares
        // are serving.
        var stopped = snapshot
        stopped.shares = [
            RotorFSSharePresentation(
                id: uuid(32), name: "Archive", path: "/Users/tester/Archive",
                port: 19_822, access: .readOnly, desiredState: .stopped,
                state: .stopped, trustedMacs: 1, detail: nil),
            test,
        ]
        check(
            stopped.sessionsTable == .rows([RotorFSSessionRow(
                shareID: uuid(31), trustID: studioTrust,
                folder: "Project-Data", mac: "Studio",
                access: "Read only", transport: "Thunderbolt")]),
            "a stopped share has no sessions to describe and makes no outage of it")

        var quiet = snapshot
        quiet.shares = [RotorFSSharePresentation(
            id: uuid(31), name: "Project-Data", path: "/Users/tester/test",
            port: 19_821, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil,
            runtimeSessionsAvailable: true)]
        check(
            quiet.sessionsTable == .rows([]) &&
                quiet.sessionsTable.line ==
                    RotorFSSessionsTable.noSessionsLine &&
                quiet.sessionsTable.line == "No other Mac is using folders on this Mac." &&
                quiet.sharedFolderRow == nil,
            "a Mac whose folders nobody is reading says so rather than showing an empty table")

        // A session whose trust resolves to no trusted Mac is dropped:
        // the store already refuses one that does not match exactly one
        // active peer, so there is no name left to invent.
        var unknownMac = snapshot
        unknownMac.shares = [RotorFSSharePresentation(
            id: uuid(31), name: "Project-Data", path: "/Users/tester/test",
            port: 19_821, access: .readOnly, desiredState: .running,
            state: .running, trustedMacs: 1, detail: nil,
            runtimeSessionsAvailable: true,
            runtimeSessions: [RotorFSRuntimeSessionPresentation(
                shareID: uuid(31), trustID: uuid(99),
                clientFingerprint: laptopFingerprint,
                access: .readOnly, transport: .rdma)])]
        check(
            unknownMac.sessionsTable == .rows([]),
            "a session no trusted Mac claims is dropped rather than given a name")
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
}
