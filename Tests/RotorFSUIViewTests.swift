import AppKit
import Foundation
import Security
import RealityKit
import SwiftUI
import Vision

@main
@MainActor
private enum RotorFSUIViewTests {
    private static let trustID = uuid(1)
    private static let shareID = uuid(2)
    private static let connectionID = uuid(3)

    static func main() async throws {
        // Appearance › Folder color is a global preference, and this
        // binary's own domain sits over it: a value left there would
        // colour the folder tiles of every capture below, whatever the
        // Mac's own setting. No test writes it.
        UserDefaults.standard.removeObject(
            forKey: RotorFSPalette.folderColorKey)
        try testPublicReportCodes()
        testPortsTopology()
        testPortsCableRoute()
        testPortsEveryMac()
        testPortsFocus()
        testPortsNamesInOnePlace()
        try testMacsViewLinesAndColors()
        testPortsCameraFocus()
        testPortsCameraKeepsNeighboursClear()
        testPortsStageFloor()
        testFileSystemExtensionSettingsRoutes()
        try testServiceV5Mapping()
        try await testInboundLinkMapping()
        try testCatalogMapping()
        try testFolderConnectGate()
        try testConnectedRowOutranksStaleError()
        try testInterruptionRetainsSessionAccess()
        try await testFolderConnectVerb()
        try await testCatalogAnswersAnUnservedConnect()
        try await testFolderReconnectVerb()
        try await testFolderUpgradeVerb()
        try await testConnectionObservationCanRemainPending()
        try await testTrustVerbsEnterTheAgentOneAtATime()
        try await testFoldersConnectOneAtATime()
        try testBeginPairingRefusals()
        try testPairingOverAnUnfinishedTrust()
        testPairingPeerDisappears()
        try await testStatusTrustClosesThePairingSheet()
        try await testTrustRequestArrivesFromTheOtherMac()
        try await testTrustRequestAsksForTheWindow()
        try await testDeferredTrustRequestIsAskedAgainWhenTheWindowIsFree()
        try await testTrustWaitsForThePeerToConfirm()
        try await testPairingSheetFollowsIdentity()
        try testPairingSheetPinsTheIdentityItShows()
        try await testPairingSheetFollowsTheCardItPairsOver()
        try testRowErrorsDoNotOutliveTheirRows()
        try await testTrustRequiresCurrentEligibility()
        try await testCancelPairingWhileTrusting()
        try testShareFolderRequiresIdentity()
        try testSetupHoldsSharingAndConnecting()
        try await testFinderFolderAdmission()
        try await testFinderFolderSelectionValidation()
        try await testFinderFolderCancellationAndReplacement()
        try testFinderFolderStartupStatusRaces()
        try testOneModalFlowAtATime()
        try await testConfirmedAlertVerbsReportABusyRotorFS()
        try await testRefusedRowVerbStaysOnItsRow()
        try await testCatalogRefreshThrottle()
        try await testInterruptedShareAvailability()
        try await testCatalogRefreshKeepsRouteEvidence()
        try await testCatalogRefreshIsFair()
        try await testLooksRenewNetworkAnswers()
        try await testShareSheetRetryAsksForTheSameShare()
        try await testShareSheetIsRefusedOnceSetupIsOwed()
        try await testIdentityRetry()
        try testPeerEpochIsTrustAuthority()
        try testRuntimeSessionsRequireExactActiveTrust()
        try testFinderOpenRequiresCurrentExactMount()
        try testPhysicalPeerPresentationRetention()
        testFingerprintGrid()
        testLastSeenNamesTheDay()
        testFolderTilesFollowFinder()
        try testMacsViewRenders()
        try testMacsViewSurfacesFollowTheAppearance()
        try testDiscoveredCardShowsTheCodeLarge()
        try testOtherMacsRowKeepsItsLineOnOneLine()
        try testFirstFiveMinutes()
        try testMenusActOnTheSelection()
        try testMacsViewSheetsRender()
        try testMoreThunderboltLinksHint()
        try testWindowAndPagesRender()
        testWindowKeepsThePagesFloor()
        testMonitoringRowTotalsFitTheirColumn()
        try testWindowPresentsAFlowRaisedOnAnyPage()
        try testMenuBarRenders()
        try testNotificationAuthorizationReachesSettings()
        try testSettingsStatusPaneRenders()
        try testEverySymbolTheAppNamesExists()
        testMacPicturesFollowTheModel()
        try await testNotificationAuthorizationIsAsked()
        try await testConfigurationResetFlow()
        try testServiceUpdateIsNotAnError()
        try await testStrayAgentNoteReregisters()
        try testSourceGuards()
        testWindowTags()
        print("RotorFS UI view tests passed")
    }

    private static func testPublicReportCodes() throws {
        check(RotorFSReportCode.Route(transport: "rdma", routeClass: "thunderbolt") == .thunderbolt &&
              RotorFSReportCode.Route(transport: "authenticated_tcp", routeClass: "wifi") == .wifi,
              "a report's route names the verified link a real transport runs over")

        for apostrophe in ["'", "’"] {
            let sentence = "Other Mac isn\(apostrophe)t reachable on the cable or the network."
            check(RotorFSReportCode.matching(sentence)?.code == "RFS-119" &&
                  RotorFSReportCode.display(sentence) == sentence,
                  "both existing unreachable spellings retain the sentence and same public code")
        }
        for (entry, sentence) in [
            (RotorFSReportCode.rfs119, "Alex’s Mac isn't reachable on the cable or the network."),
            (RotorFSReportCode.rfs129, "Alex’s Mac did not pair with this Mac."),
            (RotorFSReportCode.rfs130, "Alex’s Mac did not confirm in time.")
        ] {
            let peer = entry.mac(in: sentence)
            let report = entry.fields(build: "build-123", mac: peer ?? "Local Mac", route: .notConnected)
            check(peer == "Alex’s Mac" && report.mac == "Alex’s Mac" &&
                  report.message.hasPrefix("Alex’s Mac") && !report.line.contains("Local Mac"),
                  "public reports preserve the matched remote Mac, including its apostrophe")
        }
        check(RotorFSReportCode.rfs129.mac(in:
              "Remote Mac did not pair with this Mac. Lab did not pair with this Mac.") ==
              "Remote Mac did not pair with this Mac. Lab",
              "a Mac name containing the template suffix is captured in full")
        let mount = interruptedConnection(mountPath: "/Volumes/private")
        let confirmation = RotorFSDestructiveConfirmation.forgetConnection(mount)
        let context = confirmation.reportContext(localMac: "Local Mac")
        let forgetReport = RotorFSReportCode.rfs300.fields(
            build: "build-123", mac: context.mac, route: context.route)
        check(forgetReport.mac == mount.peerName && forgetReport.route == "Thunderbolt" &&
              !forgetReport.line.contains("Local Mac") && !forgetReport.line.contains(mount.mountPath),
              "the mounted-folder refusal reports the remote Mac and retained route, never the mount path")
        let entry = RotorFSReportCode.rfs215
        check(RotorFSReportCode.matching(entry.message)?.code == "RFS-215" &&
              RotorFSReportCode.display(entry.message) == entry.message,
              "the multi-link sentence keeps its public code and is shown unchanged")
        let report = entry.report(build: "build-123", mac: "Studio", route: .thunderbolt,
                                  time: Date(timeIntervalSince1970: 0))
        check(report == "RFS-215 · " + entry.message + " · " + entry.recovery +
              " · Build: build-123 · Mac: Studio · Route: Thunderbolt · Time: 1970-01-01T00:00:00Z",
              "the copied line contains exactly the approved fields in a stable order")
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            entry.fields(build: "build-123", mac: "Studio", route: .thunderbolt))) as! [String: Any]
        check(Set(fields.keys) == ["code", "message", "recovery", "build", "mac", "route", "time"],
              "encoded report fields and UI Copy share exactly the approved field allowlist")
        let reconnect = RotorFSMultiLinkConnectionFailure.inconsistentLinks.reconnectRecovery
        let combined = entry.message + " " + reconnect
        check(entry.recoveryIn(combined) == reconnect &&
              entry.report(build: "build-123", mac: "Studio", route: .thunderbolt,
                           recovery: entry.recoveryIn(combined)).contains(reconnect),
              "copying an asynchronous reconnect refusal keeps its eject-first recovery")
        let mounted = interruptedConnection(mountPath: "/Volumes/private")
        check(RotorFSReportCode.interruptionSentence(mounted.interruption!,
              trustRemoved: false, mac: mounted.peerName) == mounted.attentionLine,
              "the folder row chooses the catalog's resumable interruption sentence")
        let newlineReport = entry.fields(build: "build-123\n", mac: "Studio\u{2028}Mac",
                                         route: .init("192.0.2.10"))
        check(newlineReport.build == "Unavailable" && newlineReport.mac == "Studio Mac" &&
              newlineReport.route == "Not connected" &&
              newlineReport.line.rangeOfCharacter(from: .newlines) == nil,
              "Unicode line separators and invalid build/route metadata cannot escape the report line")
        let secrets = ["/Volumes/private/report", "192.0.2.10", "fe80::1234", String(repeating: "ab", count: 32)]
        for secret in secrets {
            let sentence = "The Thunderbolt check with the other Mac failed: " + secret
            let matched = RotorFSReportCode.matching(sentence)
            check(matched?.code == "RFS-314", "helper failures keep one stable template code")
            let line = matched!.report(build: "build-123", mac: secret, route: .network)
            check(!line.contains(secret) && !line.contains("\n"),
                  "neither private interpolation nor hostile Mac metadata enters Copy")
        }
        check(RotorFSReportCode.matching("Connected") == nil,
              "a healthy state does not acquire a refusal code")
        for entry in RotorFSReportCode.catalog {
            let concrete = entry.message.replacingOccurrences(of: "<Mac>", with: "Studio")
                .replacingOccurrences(of: "<Folder>", with: "/Volumes/private")
                .replacingOccurrences(of: "<name>", with: "Engineering")
                .replacingOccurrences(of: "<detail>", with: "private diagnostic")
                .replacingOccurrences(of: "<installed path>", with: "/Applications/RotorFS.app")
            check(RotorFSReportCode.matching(concrete)?.code == entry.code,
                  "catalog sentence \(entry.code) resolves to its own code")
        }
        // The catalog is what the App says, and the App ships no command
        // line: no sentence, recovery or variant asks anyone to run one.
        for text in RotorFSReportCode.catalog.flatMap({ [$0.message, $0.recovery] }) +
            RotorFSReportCode.recoveryVariants {
            check(text.range(of: #"rotorfs [a-z]"#, options: .regularExpression) == nil &&
                      text.range(of: #"\b[a-z]+-reset\b"#,
                                 options: .regularExpression) == nil,
                  "the catalog names no command to run: \(text)")
        }
        // The service client's own sentences are the catalog's, so the
        // code Copy Report finds is the one for the words on screen.
        check(RotorFSServiceClientError.incompatible.errorDescription ==
                "\(RotorFSReportCode.rfs321.message) \(RotorFSReportCode.rfs321.recovery)" &&
                RotorFSServiceClient.unresponsiveMessage ==
                "\(RotorFSReportCode.rfs366.message) \(RotorFSReportCode.rfs366.recovery)",
              "the service client says RFS-321 and RFS-366 in the catalog's words")
        // The Thunderbolt check's details follow its catalog sentence on
        // the Trust sheet, and Copy Report leaves them out, so they are
        // the only diagnostic a reader sees: they speak as plainly as the
        // sentence, with nothing of how the check is built showing.
        var proofDetails: [String] = []
        for path in [
            "Product/RotorFSPeerControlProofCoordinator.swift",
            "Agent/RotorFSHostedProofSystem.swift",
            "Product/RotorFSPeerTrustService.swift",
            "Product/RotorFSPeerControlServer.swift",
        ] {
            proofDetails += proofErrorDetailLiterals(in: try source(path))
        }
        check(proofDetails.count >= 40,
              "the Thunderbolt check's detail sentences are all found")
        let internalWords = [
            "helper", "hosted", "responder", "coordinator", "durable",
            "receipt", "transaction", "binding", "descriptor", "json",
            "kernel", "team id",
        ]
        for detail in proofDetails {
            let lowered = detail.lowercased()
            check(!internalWords.contains { lowered.contains($0) },
                  "a Thunderbolt check detail speaks plainly: \(detail)")
        }
        guard sessionHasGraphicAccess else {
            print("SKIP: public report rendering needs a graphic session")
            return
        }
        func failure(_ message: String) -> RotorFSActionErrorPresentation {
            RotorFSActionErrorPresentation(code: "multi_link_unavailable",
                step: "connection", message: message, recovery: entry.recovery)
        }
        func failedRow(_ message: String) -> RotorFSMacFolderRow {
            RotorFSMacFolderRow(id: .init(trustID: trustID, shareID: shareID),
                macID: "studio", macDisplayName: "Studio", name: "Engineering", access: .readOnly,
                share: nil, mount: nil, presence: .listed, allowsActions: true,
                allowsRecordActions: true, cableIsAvailable: false, ethernetIsAvailable: false,
                isPending: false, error: failure(message))
        }
        let error = failure(entry.message)
        let rowImage = folderRowCapture(failedRow(entry.message), height: 210)
        // A folder row draws the sentence alone: its code is in the
        // row menu's Copy Report item, not after the words.
        try checkVisibleReport(rowImage, code: "RFS-215", sentence: entry.message, drawsCode: false)
        saveCapture(rowImage, as: "report-code-row", "coded refusal row renders")
        let sheetStore = stubbedStore()
        sheetStore.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [cabledStudioMac()]))
        var state = RotorFSPairingSheetState(peer: sheetStore.snapshot.physicalPeers[0],
            localFingerprint: String(repeating: "a", count: 64))
        state.phase = .failed(error)
        let sheetImage = capture(RotorFSPairingSheet(state: state, store: stubbedStore()),
                                 width: 560, height: 500)
        try checkVisibleReport(sheetImage, code: "RFS-215", sentence: entry.message)
        saveCapture(sheetImage, as: "report-code-sheet", "coded refusal sheet renders")

        // The chip is a line of its own under the sentence, so the height
        // a surface lays out says whether it draws one, with no text read
        // off a capture. The same sentence with its full stop changed is
        // in no catalog entry and draws no chip: one value apart, and the
        // chip is the difference.
        let uncoded = String(entry.message.dropLast()) + "!"
        check(RotorFSReportCode.matching(uncoded) == nil,
              "the sentence with its full stop changed carries no report code")
        func laidOutHeight<V: View>(_ view: V, width: CGFloat) -> CGFloat {
            let hosting = NSHostingView(rootView: view.frame(width: width))
            hosting.layoutSubtreeIfNeeded()
            return hosting.fittingSize.height
        }
        // The Trust sheet's failure, at the width its well gives it.
        func sheetFailureHeight(_ message: String) -> CGFloat {
            laidOutHeight(
                RotorFSActionErrorView(
                    error: failure(message), mac: "Studio", route: .thunderbolt),
                width: RotorFSPairingSheet.width - 48)
        }
        check(sheetFailureHeight(entry.message) >=
                sheetFailureHeight(uncoded) + 20,
              "the sheet draws the chip under a coded sentence, a line no uncoded sentence has")
        // The folder row, at the width of a Mac's panel.
        func rowHeight(_ message: String) -> CGFloat {
            laidOutHeight(
                RotorFSFolderRowView(
                    row: failedRow(message), style: .card, store: stubbedStore(),
                    connect: {}, reconnect: {})
                    .padding(14),
                width: PortsStageMetrics.panelWidth(stageWidth: 0))
        }
        check(abs(rowHeight(entry.message) - rowHeight(uncoded)) < 1,
              "a folder row draws a coded sentence without the chip, as tall as an uncoded one")
    }

    /// `appearance` is the one `bitmap` was captured in, nil for the
    /// session's, as `capture` takes it. The surface must draw, and a
    /// surface that draws the chip draws the code the catalog gives its
    /// sentence; what text recognition reads is noted, not gated on (see
    /// `noteReading`).
    private static func checkVisibleReport(
        _ bitmap: NSBitmapImageRep?, code: String, sentence: String, drawsCode: Bool = true,
        appearance: NSAppearance.Name? = nil
    ) throws {
        guard sessionHasGraphicAccess else { return }
        guard let image = bitmap?.cgImage else { fail("the coded surface must draw") }
        if drawsCode {
            check(RotorFSReportCode.matching(sentence)?.code == code,
                  "the chip under the sentence copies \(code), the code the catalog gives it")
        }
        guard let text = try recognizedText(
            image, appearance: appearance,
            expecting: drawsCode ? [sentence, code] : [sentence]) else { return }
        if drawsCode {
            // The code is the chip under the sentence, the one thing on
            // the surface that copies the report.
            noteReading(text.contains(code), "rendered surface visibly draws \(code) as its chip: \(text)")
        } else {
            noteReading(!text.contains(code), "rendered surface leaves \(code) out of the sentence: \(text)")
        }
        noteReading(text.contains(sentence), "rendered surface draws the sentence whole: \(text)")
    }

    /// Reports a reading that disagrees with what a surface should draw,
    /// and goes on. The recognizer is a model this Mac compiles for its
    /// Neural Engine, and one compile can misread a surface on every run,
    /// so a word missing from a reading is as likely the recognizer's
    /// miss as the surface's: the run does not fail on it.
    private static func noteReading(_ agrees: Bool, _ message: String) {
        guard !agrees else { return }
        print("NOTE: text recognition disagrees, which fails nothing: \(message)")
    }

    /// An offer draws its words and no report code: nothing is wrong. The
    /// recognizer reads curly quotes as straight ones, so the check reads
    /// the offer's opening and the folder it names.
    private static func checkVisibleOffer(
        _ bitmap: NSBitmapImageRep?, opening: String, folder: String
    ) throws {
        guard sessionHasGraphicAccess else { return }
        guard let image = bitmap?.cgImage else { fail("the offer's surface must draw") }
        guard let text = try recognizedText(
            image, appearance: nil, expecting: [opening, folder]) else { return }
        noteReading(text.contains(opening) && text.contains(folder),
                    "rendered surface draws the offer naming its folder: \(text)")
        noteReading(!text.contains("RFS-"), "rendered surface draws no report code for an offer: \(text)")
    }

    /// The text Vision reads on a rendered surface, or nil where it cannot
    /// read. A virtual Mac, such as GitHub's macOS runner, lacks the image
    /// hardware accurate recognition needs, and every request there fails
    /// without an error. The visible-text checks then report a skip, as the
    /// rendering checks do without graphic access; a real Mac always reads.
    ///
    /// A capture holds its drawing over a ground it does not paint, and
    /// Vision drops the alpha, which puts every pixel on black: the light
    /// appearance's black text then reads as nothing at all. So the
    /// capture is read on the window ground of `appearance`, the one it
    /// was taken in (nil for the session's), which is the ground the
    /// surface sits on in the App.
    ///
    /// The recognizer is a model this Mac compiles for its Neural Engine,
    /// with a function for each range of line widths. The compiled model
    /// is cached under `~/Library/Caches/` by the binary's name, for the
    /// signing identifier that compiled it, so every run of this binary
    /// reuses one compile. A compile can misread: one dropped every long
    /// line of the denied Notifications capture on every run, and still
    /// read every other surface whole. Deleting
    /// `~/Library/Caches/RotorFSUIViewTests` makes the next run compile
    /// the model again.
    ///
    /// So a reading that lacks any of `expected` is taken again with the
    /// capture narrowed to three quarters and then three fifths of its width:
    /// its long lines then go through the functions for narrower ones.
    /// Words a surface does not draw are missing however it is narrowed.
    /// The result is the first reading that holds every one of
    /// `expected`, or the reading at full width.
    private static func recognizedText(
        _ image: CGImage, appearance: NSAppearance.Name?, expecting expected: [String]
    ) throws -> String? {
        var fullWidth: String?
        for widthScale: CGFloat in [1, 0.75, 0.6] {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(
                    cgImage: onWindowGround(
                        image, appearance: appearance, widthScale: widthScale)
                ).perform([request])
            } catch where runsInVirtualMachine {
                if !textChecksSkipped {
                    textChecksSkipped = true
                    print("Visible-text checks skipped: text recognition fails on this virtual Mac (\(error))")
                }
                return nil
            }
            let text = (request.results ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: " ")
            if expected.allSatisfy(text.contains) { return text }
            fullWidth = fullWidth ?? text
        }
        return fullWidth
    }

    /// `image` drawn over an opaque window background, resolved in
    /// `appearance` or, for nil, in the session's, which is the one a
    /// capture window without an appearance of its own inherits. The
    /// result keeps the capture's pixel height, and its width times
    /// `widthScale`.
    private static func onWindowGround(
        _ image: CGImage, appearance: NSAppearance.Name?, widthScale: CGFloat
    ) -> CGImage {
        let resolved = appearance.flatMap(NSAppearance.init(named:))
            ?? NSApplication.shared.effectiveAppearance
        var ground = CGColor(gray: 0, alpha: 1)
        resolved.performAsCurrentDrawingAppearance {
            ground = NSColor.windowBackgroundColor.cgColor
        }
        let width = Int((CGFloat(image.width) * widthScale).rounded())
        let bounds = CGRect(x: 0, y: 0, width: width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { fail("a capture can be laid on its window ground") }
        context.interpolationQuality = .high
        context.setFillColor(ground)
        context.fill(bounds)
        context.draw(image, in: bounds)
        guard let opaque = context.makeImage() else {
            fail("a capture can be laid on its window ground")
        }
        return opaque
    }

    private static func testFileSystemExtensionSettingsRoutes() {
        let version26 = OperatingSystemVersion(
            majorVersion: 26, minorVersion: 4, patchVersion: 0)
        let version27 = OperatingSystemVersion(
            majorVersion: 27, minorVersion: 0, patchVersion: 0)
        check(
            RotorFSFileSystemExtensionSettingsRoute.route(for: version26)
                == .loginItemsAndExtensions,
            "macOS 26 uses the Login Items & Extensions settings route")
        check(
            RotorFSFileSystemExtensionSettingsRoute.route(for: version27)
                == .fileSystemExtensions,
            "macOS 27 uses the dedicated File System Extensions settings route")
    }

    private static func testServiceV5Mapping() throws {
        let store = stubbedStore()
        store.apply(try serviceReply(peerState: "active"))

        check(store.snapshot.peerControl?.state == .running,
              "peer-control status maps into the UI")
        check(store.snapshot.trustedMacs.count == 1,
              "one peer epoch maps to one trusted-Mac row")
        check(store.snapshot.trustedMacs[0].id == trustID &&
                store.snapshot.trustedMacs[0].activeSessionCount == 2,
              "inbound and outbound sessions join through the exact trust ID")
        check(store.snapshot.trustedMacs[0].sessionTransports ==
                [.authenticatedTCP, .rdma],
              "the trusted-Mac row summarizes current transports")

        let mount = store.snapshot.mounts[0]
        check(mount.name == "Engineering" &&
                mount.shareName == "Engineering" &&
                mount.peerName == "Studio Mac" &&
                mount.remoteShareID == shareID,
              "remote rows use cached peer and share fields without a saved name")
        check(mount.access == .readOnly &&
                mount.transport == .authenticatedTCP && mount.canReveal,
              "remote rows map cached access and current transport")
        check(store.snapshot.shares[0].runtimeSessions[0].trustID == trustID &&
                store.snapshot.shares[0].runtimeSessions[0]
                    .clientFingerprint == fingerprint("c"),
              "share sessions retain their trust ID and normalized matching fingerprint")
    }

    private static func testInboundLinkMapping() async throws {
        for link in [RotorFSLinkClass.ethernet, .wifi, .unknown] {
            let base = try serviceReply(peerState: "active")
            var json = try JSONSerialization.jsonObject(
                with: RotorFSServiceCoding.encode(base)) as! [String: Any]
            var status = json["status"] as! [String: Any]
            status["connections"] = []
            var shares = status["shares"] as! [[String: Any]]
            var sessions = shares[0]["runtimeSessions"] as! [[String: Any]]
            sessions[0]["runtimeTransport"] = "authenticated_tcp"
            sessions[0]["linkClass"] = link.rawValue
            shares[0]["runtimeSessions"] = sessions
            status["shares"] = shares
            json["status"] = status
            let reply = try RotorFSServiceCoding.decodeReply(
                JSONSerialization.data(withJSONObject: json))
            let store = stubbedStore()
            store.apply(reply)
            let mac = store.snapshot.trustedMacs[0]
            check(store.snapshot.shares[0].runtimeSessions[0].linkClass == link &&
                    store.snapshot.route(mac)?.link == link &&
                    store.snapshot.route(mac)?.title == link.routeTitle &&
                    mac.sessionTransports == [.authenticatedTCP],
                  "service mapping preserves inbound link class independently of transport")

            // Exercise the actual alert path: this Mac has no mounted
            // connection whose route could mask the inbound session's.
            // A local transaction holds the lock, so no service call or
            // trust mutation can occur during the refused Remove Trust.
            let share = store.snapshot.shares[0]
            let holder = Task { @MainActor in
                _ = await store.removeConfiguredItem(
                    itemID: share.id, isShare: true,
                    whileRefreshInFlight: { true },
                    stopOperation: { _ in
                        fputs("FAIL: the route fixture must not stop a share\n", stderr)
                        exit(1)
                    },
                    operation: { _ in
                        fputs("FAIL: the route fixture must not remove a share\n", stderr)
                        exit(1)
                    })
            }
            try await waitUntil(store.isPerformingServiceAction,
                                "the route fixture holds the local mutation lock")
            await store.removeTrust(mac)
            let report = store.sheetActionError?.publicReport(
                build: "integration-build", localMac: "Local Mac")
            check(report?.code == "RFS-403" && report?.mac == mac.displayName &&
                    report?.route == link.routeTitle &&
                    report?.message == "RotorFS is busy with another change." &&
                    store.snapshot.trustedMacs.count == 1,
                  "an inbound-only \(link.routeTitle) refusal keeps its peer and verified route in the public report")
            check(report?.line.contains(share.path) == false &&
                    report?.line.contains(mac.fingerprint) == false &&
                    report?.line.contains("192.168.") == false &&
                    report?.line.contains("fe80::") == false,
                  "the combined link and error presentation copies no private path, fingerprint, or address")
            holder.cancel()
            _ = await holder.value
            check(!store.isPerformingServiceAction,
                  "the refused route test releases its local mutation lock")
        }
    }

    /// The active-peer fixture enriched the way status now reports it:
    /// this Mac's identity (fingerprint "a"), the peer's hardware model,
    /// two route hints, and a persisted catalog of Engineering (the saved
    /// connection's share) and Renders (catalog-only).
    ///
    /// `catalogShares` and `catalogObservedAt` replace the persisted
    /// catalog; `connectionIsLive` false turns the saved connection into a
    /// stopped, unmounted one, so the Mac is offline without the cable;
    /// `sharesHaveSessions` false reports this Mac's share with no one
    /// reading it, so nothing keeps the link live; `catalogShareCount`
    /// keeps only the first of the fixture's shares when no explicit list
    /// is given.
    ///
    /// `failedShareDetail` and `failedConnectionDetail` are a runtime the
    /// Agent reports as failed with its own sentence — a folder that could
    /// not be shared, a connection that dropped — while the Agent itself
    /// is answering perfectly well.
    private static func catalogServiceReply(
        catalogShares: [RotorFSRemoteShare]? = nil,
        catalogObservedAt: Date = Date(timeIntervalSinceReferenceDate: 9),
        connectionIsLive: Bool = true,
        sharesHaveSessions: Bool = true,
        inventoryError: String? = nil,
        failedShareDetail: String? = nil,
        failedConnectionDetail: String? = nil,
        catalogShareCount: Int = 2
    ) throws -> RotorFSServiceReply {
        let current = try serviceReply(peerState: "active")
        guard let peer = current.status.trustedPeers?.first else {
            fail("the service fixture carries one trusted peer")
        }
        let engineering = engineeringShare
        let renders = rendersShare
        let connections = connectionIsLive
            ? current.status.connections
            : [RotorFSServiceConnectionStatus(
                connection: current.status.connections[0].connection
                    .withLiveState(
                        mounted: false, trustState: "pinned_unverified",
                        runtimeTransport: nil, routeClass: nil),
                state: .stopped, processIdentifier: nil, detail: nil)]
        let reportedConnections = failedConnectionDetail.map { detail in
            connections.map {
                RotorFSServiceConnectionStatus(
                    connection: $0.connection, state: .failed,
                    processIdentifier: nil, detail: detail)
            }
        } ?? connections
        let reportedShares = sharesHaveSessions
            ? current.status.shares
            : current.status.shares.map {
                RotorFSServiceShareStatus(
                    share: $0.share, state: $0.state,
                    processIdentifier: $0.processIdentifier,
                    detail: $0.detail, runtimeSessions: [],
                    runtimeSessionError: nil)
            }
        let failedShares = failedShareDetail.map { detail in
            reportedShares.map {
                RotorFSServiceShareStatus(
                    share: $0.share, state: .failed, processIdentifier: nil,
                    detail: detail, runtimeSessions: [],
                    runtimeSessionError: nil)
            }
        }
        let enriched = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint, state: peer.state,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: peer.revokedAt,
            remoteRevocationAcknowledgedAt:
                peer.remoteRevocationAcknowledgedAt,
            routeHints: [
                RotorFSPeerRouteHint(
                    host: "peer-a.local", controlPort: 19_819,
                    directAddress: nil, rdmaDevice: nil,
                    authenticatedAt: Date(timeIntervalSinceReferenceDate: 40)),
                RotorFSPeerRouteHint(
                    host: "fe80::1%en3", controlPort: 19_819,
                    directAddress: "fe80::1%en3", rdmaDevice: "rdma_en3",
                    authenticatedAt: Date(timeIntervalSinceReferenceDate: 50)),
            ],
            hardwareModel: "Mac15,14",
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: catalogObservedAt,
                shares: catalogShares ??
                    Array([engineering, renders].prefix(catalogShareCount))))
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: current.status.agentProcessIdentifier,
                inventoryError: inventoryError, presentationError: nil,
                identity: RotorFSIdentityStatus(
                    status: "configured", fingerprint: fingerprint("a"),
                    detail: nil, hardwareModel: "Mac17,2"),
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: [enriched],
                peerControl: current.status.peerControl,
                shares: failedShares ?? reportedShares,
                connections: reportedConnections))
    }

    /// The catalog fixture's two folders: the saved connection's share and
    /// a catalog-only one.
    private static var engineeringShare: RotorFSRemoteShare {
        RotorFSRemoteShare(
            id: shareID, name: "Engineering", port: 19_821,
            access: .readOnly, desiredState: .running,
            available: true, unavailableReason: nil)
    }
    private static var rendersShare: RotorFSRemoteShare {
        RotorFSRemoteShare(
            id: uuid(4), name: "Renders", port: 19_822,
            access: .readWrite, desiredState: .running,
            available: true, unavailableReason: nil)
    }

    /// Connect on a folder row is gated per row: with Finder integration
    /// awaiting approval the row records `fskit_not_enabled` and never
    /// becomes pending — a catalog-only folder, a saved connection and a
    /// Reconnect alike — a row that offers no Connect is left alone, and
    /// the error clears with Dismiss or once the extension is allowed. The
    /// extension still being checked, or unavailable, is the per-row
    /// Connect's own case in `testFolderConnectVerb()`.
    private static func testFolderConnectGate() throws {
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        store.setFileSystemExtensionState(.requiresApproval)
        let card = store.macCards[0]
        guard card.folders.count == 2 else {
            fail("the catalog fixture lists two folders")
        }
        let engineering = card.folders[0]
        let renders = card.folders[1]
        check(card.allowsFolderActions && renders.offersConnect &&
                !engineering.offersConnect,
              "the catalog-only folder offers Connect; the mounted one does not")

        store.connect(renders, of: card)
        let gated = store.macCards[0].folders[1]
        check(store.folderErrors[renders.id]?.code == "fskit_not_enabled" &&
                store.folderErrors[renders.id]?.remedy ==
                    .openFileSystemExtensionsSettings &&
                !store.pendingFolders.contains(renders.id) &&
                gated.error?.code == "fskit_not_enabled" &&
                gated.attentionLine ==
                    "RotorFS Finder integration is not enabled." &&
                gated.attentionRemedy == .openFileSystemExtensionsSettings &&
                gated.needsAttention && !gated.isPending &&
                gated.offersConnect,
              "Connect without Finder integration records the gate and its Open System Settings… on the row, leaves it not pending, and still offers Connect for after approval")

        store.connect(engineering, of: card)
        check(store.folderErrors[engineering.id] == nil &&
                store.pendingFolders.isEmpty,
              "a row that offers no Connect is not connected")

        // A button's row may predate the status that withdrew it: the verb
        // acts on the current projection, not on the captured row.
        store.dismissFolderError(renders)
        store.snapshot.trustInventoryStale = true
        check(!store.macCards[0].folders[1].offersConnect,
              "a stale trust inventory withdraws Connect from the current row")
        store.connect(renders, of: card)
        check(store.pendingFolders.isEmpty && store.folderErrors.isEmpty,
              "a Connect pressed with a row the current projection no longer offers is refused without a request or an error")
        store.snapshot.trustInventoryStale = false

        store.dismissFolderError(renders)
        check(store.folderErrors.isEmpty &&
                store.macCards[0].folders[1].error == nil &&
                !store.macCards[0].folders[1].needsAttention,
              "Dismiss clears the row's error")

        store.connect(renders, of: card)
        check(store.folderErrors[renders.id]?.code == "fskit_not_enabled",
              "a second refused Connect records the gate again")
        store.setFileSystemExtensionState(.enabled)
        check(store.folderErrors.isEmpty &&
                !store.macCards[0].folders[1].needsAttention &&
                store.canStartConnections,
              "allowing the File System Extension clears the gate from every row")

        // The menu bar draws this row too and stays clickable while the
        // window asks, so a Connect pressed there must not start a mount
        // ahead of the trust change the user is being asked about.
        store.beginTrustRevocation(store.snapshot.trustedMacs[0])
        check(store.trustRevocation != nil &&
                store.windowModalActionReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "the Unpair alert is up and names the reason the row's Connect carries")
        store.connect(store.macCards[0].folders[1], of: store.macCards[0])
        check(store.pendingFolders.isEmpty && store.folderErrors.isEmpty,
              "Connect pressed while the window asks starts nothing and leaves no error behind")
        store.cancelTrustRevocation()
        check(store.windowModalActionReason == nil &&
                store.macCards[0].folders[1].offersConnect,
              "answering the alert gives the row its Connect back")

        // The same gate on a Mac that is not on the cable at all. The row
        // offers the press — the Agent's route walk tries the cable and
        // then the network — so the press has to reach the gate rather
        // than be dropped for want of a scan.
        let offCable = stubbedStore()
        offCable.browseCatalog = { _, _ in throw CancellationError() }
        offCable.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        offCable.setFileSystemExtensionState(.requiresApproval)
        let offCableCard = offCable.macCards[0]
        let offCableRow = offCableCard.folders[1]
        check(!offCableCard.isOnline && offCableCard.isFaded &&
                offCableCard.allowsFolderActions &&
                offCableCard.folderFooter ==
                    "Connect tries the cable first, then the network." &&
                offCableRow.isFaded && offCableRow.offersConnect,
              "a trusted Mac off the cable keeps its folder rows' Connect under a faded card")
        offCable.connect(offCableRow, of: offCableCard)
        check(offCable.folderErrors[offCableRow.id]?.code ==
                "fskit_not_enabled" &&
                offCable.macCards[0].folders[1].attentionLine ==
                    "RotorFS Finder integration is not enabled." &&
                !offCable.pendingFolders.contains(offCableRow.id),
              "an off-cable Connect meets the same gate, and its refusal shows on the faded row that offered it")

        // The same Mac on the cable with its connection stopped: the saved
        // connection's row offers Connect and meets the same gate.
        let saved = stubbedStore()
        saved.apply(try catalogServiceReply(connectionIsLive: false))
        saved.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        saved.setFileSystemExtensionState(.requiresApproval)
        let savedCard = saved.macCards[0]
        let savedRow = savedCard.folders[0]
        check(savedRow.mount != nil && savedRow.offersConnect,
              "a stopped saved connection on an online Mac offers Connect")
        saved.connect(savedRow, of: savedCard)
        check(saved.folderErrors[savedRow.id]?.code == "fskit_not_enabled" &&
                saved.pendingFolders.isEmpty,
              "a saved connection cannot start before Finder integration is enabled")

        // Reconnect takes the same gate: without Finder integration there
        // is no session to resume the volume with either.
        let interrupted = stubbedStore()
        interrupted.browseCatalog = { _, _ in throw CancellationError() }
        interrupted.apply(try interruptedReply(eventID: uuid(88)))
        interrupted.setFileSystemExtensionState(.requiresApproval)
        let interruptedCard = interrupted.macCards[0]
        let interruptedRow = interruptedCard.folders[0]
        check(interruptedRow.offersReconnect && !interruptedRow.offersConnect,
              "the interrupted row is the one that offers Reconnect")
        interrupted.reconnect(interruptedRow, of: interruptedCard)
        check(interrupted.folderErrors[interruptedRow.id]?.code ==
                "fskit_not_enabled" &&
                !interrupted.pendingFolders.contains(interruptedRow.id) &&
                interrupted.macCards[0].folders[0].offersReconnect,
              "a Reconnect without Finder integration records the gate and leaves the row offering the verb for after approval")
    }

    /// A Connect that timed out or lost its reply leaves an error on the
    /// row; once status shows that connection mounted and running the
    /// Agent finished after all, and the error goes without a Dismiss. A
    /// status that does not show it connected keeps the error.
    private static func testInterruptionRetainsSessionAccess() throws {
        let base = try catalogServiceReply()
        let template = base.status.connections[0].connection
        for access in [RotorFSWireAccess.readOnly, .readWrite] {
            for outcome in [RotorFSConnectionInterruptionMountOutcome.exactAbsent,
                            .unproved, .exactPresent] {
                let store = stubbedStore()
                func connection(mounted: Bool, grant: RotorFSWireAccess) -> RotorFSConnectionRecord {
                    RotorFSConnectionRecord(
                        id: template.id, peerTrustID: template.peerTrustID,
                        remoteShareID: template.remoteShareID,
                        cachedPeerName: template.cachedPeerName,
                        cachedShareName: template.cachedShareName,
                        cachedPort: template.cachedPort, mountPath: template.mountPath,
                        mounted: mounted, cachedAccess: grant,
                        catalogObservedAt: Date(timeIntervalSince1970: grant == .readWrite ? 100 : 200),
                        trustState: "verified", runtimeTransport: mounted ? "rdma" : nil,
                        routeClass: nil, runtimeAccess: mounted ? access : nil)
                }
                func apply(_ connection: RotorFSConnectionRecord,
                           _ interruption: RotorFSConnectionInterruption?) throws {
                    let status = RotorFSServiceConnectionStatus(
                        connection: connection,
                        state: interruption == nil ? .running : (connection.mounted ? .failed : .stopped),
                        processIdentifier: interruption == nil ? 790 : nil,
                        detail: nil, interruption: interruption)
                    // Cross the actual status serialization boundary as well as UIStore mapping.
                    let decoded = try JSONDecoder().decode(RotorFSServiceConnectionStatus.self,
                        from: JSONEncoder().encode(status))
                    store.apply(RotorFSServiceReply(success: true, message: nil,
                        status: RotorFSServiceStatus(
                            agentProcessIdentifier: base.status.agentProcessIdentifier,
                            inventoryError: nil, presentationError: nil,
                            identity: base.status.identity,
                            discoveryAvailable: base.status.discoveryAvailable,
                            trustedPeers: base.status.trustedPeers, peerControl: base.status.peerControl,
                            shares: base.status.shares, connections: [decoded])))
                }
                func checkWarnings(_ eventID: UUID) {
                    let mount = store.snapshot.mounts[0]
                    let folder = store.macCards.flatMap(\.folders).first { $0.mount?.id == template.id }!
                    let expected = access == .readWrite
                    for text in [folder.interruptionWarning, mount.rowDetail, mount.accessibilitySummary] {
                        check(text?.contains("might not have been saved") == expected,
                              "tooltip, copied details and accessibility use the ended session grant")
                    }
                    check(mount.interruption?.sessionAccess == access &&
                          mount.interruption?.eventID == eventID,
                          "status and UI retain interruption identity and access")
                }
                try apply(connection(mounted: true, grant: .readWrite), nil)
                var interruption = RotorFSConnectionInterruption(
                    eventID: UUID(), connectionID: template.id, occurredAt: Date(),
                    previousTransport: "rdma", cause: .serverEnded, mountOutcome: outcome,
                    detail: "The session ended.",
                    resumable: false, sessionAccess: access,
                    diagnosticReason: .extensionTerminalReport)
                try apply(connection(mounted: outcome == .exactPresent, grant: .readWrite), interruption)
                checkWarnings(interruption.eventID)
                if outcome == .exactPresent {
                    interruption = RotorFSConnectionInterruption(
                        eventID: interruption.eventID, connectionID: template.id,
                        occurredAt: interruption.occurredAt, previousTransport: "rdma",
                        cause: interruption.cause, mountOutcome: .exactAbsent,
                        detail: "Finder eject resolved the mount.",
                        resumable: false, sessionAccess: interruption.sessionAccess,
                        diagnosticReason: interruption.diagnosticReason)
                    try apply(connection(mounted: false, grant: .readWrite), interruption)
                    checkWarnings(interruption.eventID)
                }
                // A later read-only catalog grant must not erase a writable
                // ended session's warning; a later writable grant must not add one.
                for grant in [RotorFSWireAccess.readOnly, .readWrite] {
                    try apply(connection(mounted: false, grant: grant), interruption)
                    checkWarnings(interruption.eventID)
                }
            }
        }
    }

    private static func testConnectedRowOutranksStaleError() throws {
        let store = stubbedStore()
        let reply = try catalogServiceReply()
        store.apply(reply)
        store.setFileSystemExtensionState(.requiresApproval)
        let card = store.macCards[0]
        let renders = card.folders[1]
        store.connect(renders, of: card)
        check(store.folderErrors[renders.id] != nil,
              "the refused Connect records its error on the row")
        store.apply(reply)
        check(store.folderErrors[renders.id] != nil &&
                store.macCards[0].folders[1].needsAttention,
              "a status that does not show the folder connected keeps the error")

        let rendersConnection = RotorFSServiceConnectionStatus(
            connection: RotorFSConnectionRecord(
                id: uuid(5), peerTrustID: trustID, remoteShareID: uuid(4),
                cachedPeerName: "Studio Mac", cachedShareName: "Renders",
                cachedPort: 19_822, mountPath: "/Volumes/Renders",
                mounted: true, cachedAccess: .readWrite,
                catalogObservedAt: Date(timeIntervalSinceReferenceDate: 9),
                trustState: "verified", runtimeTransport: "rdma",
                routeClass: nil, runtimeAccess: .readOnly),
            state: .running, processIdentifier: 790, detail: nil)
        let connected = RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: reply.status.identity,
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: reply.status.trustedPeers,
                peerControl: reply.status.peerControl,
                shares: reply.status.shares,
                connections: reply.status.connections + [rendersConnection]))
        store.apply(connected)
        let mounted = store.macCards[0].folders[1]
        check(store.folderErrors.isEmpty && mounted.id == renders.id &&
                mounted.isMounted && mounted.isConnected &&
                mounted.error == nil && !mounted.needsAttention &&
                mounted.statusLine == "Read only" &&
                !store.canStartConnections,
              "a running mount reports effective read-only access despite its writable catalog grant and clears the stale Connect error")
        check(mounted.accessibilitySummary.contains(
                "mounted at /Volumes/Renders, Thunderbolt") &&
                !mounted.accessibilitySummary.contains("RDMA") &&
                !renders.accessibilitySummary.contains("mounted at"),
              "a mounted row's label speaks the volume's raw path and its route by the name the Connections view gives it, which the location line draws for the eye alone; a row with no volume speaks neither")
    }

    /// The Trust sheet opens only for a selectable Mac on the link that no
    /// trust record claims, and closes with Cancel.
    /// The catalog fixture with its saved connection off, so Engineering is
    /// a row that offers Connect through the Agent's start verb.
    private static func stoppedConnectionCatalogReply(
        catalogShares: [RotorFSRemoteShare]? = nil
    ) throws -> RotorFSServiceReply {
        let base = try catalogServiceReply(catalogShares: catalogShares)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: base.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: base.status.identity,
                discoveryAvailable: base.status.discoveryAvailable,
                trustedPeers: base.status.trustedPeers,
                peerControl: base.status.peerControl,
                shares: base.status.shares,
                connections: [RotorFSServiceConnectionStatus(
                    connection: base.status.connections[0].connection
                        .withLiveState(
                            mounted: false, trustState: "pinned_unverified",
                            runtimeTransport: nil, routeClass: nil),
                    state: .stopped, processIdentifier: nil, detail: nil)]))
    }

    /// The same saved connection in another state the Agent reports, with
    /// the Agent's sentence for it.
    private static func savedConnectionReply(
        state: RotorFSServiceRuntimeState, detail: String? = nil
    ) throws -> RotorFSServiceReply {
        let stopped = try stoppedConnectionCatalogReply()
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: stopped.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: stopped.status.identity,
                discoveryAvailable: stopped.status.discoveryAvailable,
                trustedPeers: stopped.status.trustedPeers,
                peerControl: stopped.status.peerControl,
                shares: stopped.status.shares,
                connections: [RotorFSServiceConnectionStatus(
                    connection: stopped.status.connections[0].connection,
                    state: state, processIdentifier: nil, detail: detail)]))
    }

    /// The per-row Connect through its Agent seams: the Finder-integration
    /// gate keeps the extension state's own reason, each branch reaches the
    /// verb its row implies, a refused start and a saved connection that
    /// did not mount land on the row, cancellation ends the request through
    /// its client and records nothing, and no exit leaves the row pending.
    /// Forget is withheld while a Connect owns the row.
    private static func testFolderConnectVerb() async throws {
        let catalogReply = try catalogServiceReply()
        let stoppedReply = try stoppedConnectionCatalogReply()
        // The stopped-connection fixture has nothing in Finder, so its
        // Mac is only online while a scan has it on the cable; the browse
        // that a scan schedules is not part of this test.
        let cabled = RotorFSPhysicalPeer(
            discoveryID: uuid(9), displayName: "Studio Mac",
            hostName: "peer-a.local", address: "fe80::1%en3",
            identityFingerprint: fingerprint("c"), controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil)
        func store(
            _ reply: RotorFSServiceReply, onCable: Bool = false
        ) -> RotorFSUIStore {
            let value = stubbedStore()
            value.browseCatalog = { _, _ in throw CancellationError() }
            value.apply(reply)
            value.setFileSystemExtensionState(.enabled)
            if onCable {
                value.applyPhysicalPeerDiscovery(
                    physicalDiscovery(peers: [cabled]))
            }
            return value
        }

        let checking = store(catalogReply)
        checking.setFileSystemExtensionState(.checking)
        var card = checking.macCards[0]
        check(card.folders[1].offersConnect && !checking.canStartConnections,
              "the catalog folder offers Connect while Finder integration is still being checked")
        checking.connect(card.folders[1], of: card)
        check(checking.folderErrors.isEmpty && checking.pendingFolders.isEmpty,
              "a Connect while the Finder extension is still being checked says nothing and starts nothing")
        let unavailable = store(catalogReply)
        unavailable.setFileSystemExtensionState(
            .unavailable("macOS registered RotorFS from another location."))
        card = unavailable.macCards[0]
        unavailable.connect(card.folders[1], of: card)
        check(unavailable.folderErrors[card.folders[1].id]?.code ==
                "fskit_unavailable" &&
                unavailable.folderErrors[card.folders[1].id]?.message ==
                    "macOS registered RotorFS from another location.",
              "an unavailable Finder extension puts its own reason on the row, not the approval instruction")

        let catalogOnly = store(catalogReply)
        let probe = ConnectProbe()
        catalogOnly.connectShareCall = { trustID, shareID, _ in
            probe.noteShare(trustID: trustID, shareID: shareID)
            throw RotorFSCommandError(
                code: "peer_unavailable", step: "peer_connect_share",
                message: "The Mac did not answer.", recovery: "Retry.")
        }
        card = catalogOnly.macCards[0]
        let renders = card.folders[1]
        catalogOnly.connect(renders, of: card)
        check(catalogOnly.pendingFolders == [renders.id] &&
                catalogOnly.macCards[0].folders[1].isPending &&
                !catalogOnly.macCards[0].folders[1].offersConnect,
              "Connect marks its own row pending and withdraws its own button")
        try await waitUntil(
            catalogOnly.pendingFolders.isEmpty, "the Connect settles")
        check(probe.shareTrustIDs == [trustID] &&
                probe.shareIDs == [uuid(4)] &&
                catalogOnly.folderErrors[renders.id]?.code ==
                    "peer_unavailable" &&
                catalogOnly.macCards[0].folders[1].attentionLine ==
                    "The Mac did not answer." &&
                catalogOnly.macCards[0].folders[1].offersConnect,
              "a catalog-only row reaches the connect verb with its own trust and share, and its failure lands on the row with Connect back")

        let saved = store(stoppedReply, onCable: true)
        let refusal = ConnectProbe()
        saved.startConnectionCall = { id, _ in
            refusal.noteStart(id)
            return RotorFSServiceReply(
                success: false, message: "The service refused the connection.",
                status: stoppedReply.status)
        }
        card = saved.macCards[0]
        let engineering = card.folders[0]
        check(engineering.offersConnect && engineering.mount != nil,
              "the saved connection is off, so its row offers Connect")
        saved.connect(engineering, of: card)
        try await waitUntil(
            saved.pendingFolders.isEmpty, "the refused start settles")
        check(refusal.starts == [connectionID] &&
                saved.folderErrors[engineering.id]?.code ==
                    "connection_start_rejected" &&
                saved.folderErrors[engineering.id]?.message ==
                    "The service refused the connection." &&
                saved.snapshot.serviceTrouble == nil &&
                saved.setupChecklist.items[0].state == .done,
              "a saved connection's Connect starts that connection, and a refused start lands on its row, not on background sharing")

        let mountFailed = store(catalogReply)
        let mountFailedResult = RotorFSTrustAndConnectResult(
                peer: catalogReply.status.trustedPeers![0],
                share: RotorFSRemoteShare(
                    id: uuid(4), name: "Renders", port: 19_822,
                    access: .readWrite, desiredState: .running,
                    available: true, unavailableReason: nil),
                connection: stoppedReply.status.connections[0].connection,
                transaction: nil, outcome: .trustActiveMountFailed,
                mountError: RotorFSCommandError(
                    code: "mount_failed", step: "connection",
                    message: "The folder did not mount.",
                    recovery: "Connect again."))
        mountFailed.connectShareCall = { _, _, _ in mountFailedResult }
        card = mountFailed.macCards[0]
        mountFailed.connect(card.folders[1], of: card)
        try await waitUntil(
            mountFailed.pendingFolders.isEmpty, "the failed mount settles")
        check(mountFailed.folderErrors[renders.id]?.code == "mount_failed",
              "a connection the Agent saved but could not mount reports the mount's own error on the row")

        // The Agent's own words for a folder its Mac has stopped sharing,
        // exactly as the reply carries them. The row shows neither the
        // "Invalid RotorFS configuration:" taxonomy nor a sentence about
        // publishing: it names the Mac and the folder the reader is
        // looking at. `offersConnect` keeps this button off a row a
        // fetched catalog has already dropped; what reaches here is the
        // narrower race, a catalog this Mac still believes current.
        //
        // The fixture throws it from the catalog-only Connect for reach;
        // in production it comes from a saved connection's own start
        // (Agent/RotorFSConnectionSession.swift), which is why the recovery can
        // offer to forget one. The catalog-only branch of the peer trust
        // service throws `notFound` for a share that has left the catalog.
        let stoppedSharing = store(catalogReply)
        stoppedSharing.connectShareCall = { _, _, _ in
            throw RotorFSCommandError(
                code: "invalid_configuration", step: "peer_connect_share",
                message: "Invalid RotorFS configuration: the authenticated peer no longer publishes this share",
                recovery: "Review the RotorFS configuration requirement shown in the message.")
        }
        card = stoppedSharing.macCards[0]
        stoppedSharing.connect(card.folders[1], of: card)
        try await waitUntil(
            stoppedSharing.pendingFolders.isEmpty,
            "the refused Connect settles")
        let stoppedError = stoppedSharing.folderErrors[renders.id]
        check(stoppedError?.message == "Studio Mac no longer shares this folder." &&
                stoppedError?.recovery ==
                    "Ask Studio Mac to share the folder again, or forget this saved connection." &&
                stoppedError?.code == "invalid_configuration" &&
                stoppedSharing.macCards[0].folders[1].attentionLine ==
                    "Studio Mac no longer shares this folder." &&
                stoppedError?.diagnosticDescription.contains(
                    "Invalid RotorFS configuration") == false,
              "Connect refused because the Mac stopped sharing the folder says so, without the Agent's configuration prefix")

        // Any other configuration failure keeps its own sentence, minus
        // that prefix, which no reader of a row can act on.
        let otherConfiguration = store(catalogReply)
        otherConfiguration.connectShareCall = { _, _, _ in
            throw RotorFSCommandError(
                code: "invalid_configuration", step: "peer_connect_share",
                message: "Invalid RotorFS configuration: the authenticated remote share is stopped",
                recovery: "Review the RotorFS configuration requirement shown in the message.")
        }
        card = otherConfiguration.macCards[0]
        otherConfiguration.connect(card.folders[1], of: card)
        try await waitUntil(
            otherConfiguration.pendingFolders.isEmpty,
            "the second refused Connect settles")
        check(otherConfiguration.folderErrors[renders.id]?.message ==
                "The authenticated remote share is stopped.",
              "another configuration refusal keeps its own words, capitalized and stopped, without the prefix")

        // No route reached the other Mac. Now that Connect is offered off
        // the cable this is the ordinary failure of the press, so the row
        // names the Mac as the card names it rather than as the trust
        // record cached it, keeps the App's apostrophe, and offers no
        // button: nothing one press here can do wakes a sleeping Mac.
        let unreachable = store(catalogReply)
        unreachable.connectShareCall = { _, _, _ in
            throw RotorFSCommandError(
                code: "peer_unreachable", step: "peer_connect_share",
                message: "peer-a.local isn't reachable on the cable or the network.",
                recovery: "Check that peer-a.local is awake and on this network, or plug the two computers together, then connect again.")
        }
        card = unreachable.macCards[0]
        unreachable.connect(card.folders[1], of: card)
        try await waitUntil(
            unreachable.pendingFolders.isEmpty,
            "the unreachable Connect settles")
        let unreachableRow = unreachable.macCards[0].folders[1]
        check(unreachable.folderErrors[renders.id]?.code ==
                "peer_unreachable" &&
                unreachableRow.attentionLine ==
                    "Studio Mac isn\u{2019}t reachable on the cable or the network." &&
                unreachable.folderErrors[renders.id]?.recovery ==
                    "Check that Studio Mac is awake and on this network, or plug the two computers together, then connect again." &&
                unreachableRow.attentionRemedy == nil,
              "a Connect that reached no route reads the card's name for the Mac and offers no button")

        let cancelled = store(catalogReply)
        let held = ConnectProbe()
        cancelled.connectShareCall = { _, _, call in try held.hold(call) }
        card = cancelled.macCards[0]
        cancelled.connect(card.folders[1], of: card)
        try await waitUntil(held.isHolding, "the held connect call starts")
        cancelled.cancelActiveOperationsForTermination()
        try await waitUntil(
            cancelled.pendingFolders.isEmpty, "the cancelled Connect settles")
        check(held.cancelledHandles == 1 && cancelled.folderErrors.isEmpty,
              "terminating ends the connect request through its client rather than waiting out the long timeout, and records no failure")

        // Forget would remove the connection from under the poller the
        // row's own Connect is running.
        let busy = store(stoppedReply, onCable: true)
        let holding = ConnectProbe()
        busy.startConnectionCall = { _, call in try holding.hold(call) }
        card = busy.macCards[0]
        let busyRow = card.folders[0]
        busy.connect(busyRow, of: card)
        try await waitUntil(holding.isHolding, "the held start call begins")
        guard let busyMount = busyRow.mount else {
            fail("the saved connection's row carries its mount")
        }
        await busy.forgetConnection(busyMount)
        check(busy.folderErrors[busyRow.id] == nil &&
                busy.sheetActionError == nil &&
                busy.snapshot.mounts.count == 1 &&
                !busy.isPerformingServiceAction,
              "Forget is refused while the row's own Connect is in flight, without reaching the service")
        busy.cancelActiveOperationsForTermination()
        try await waitUntil(
            busy.pendingFolders.isEmpty, "the held start settles")
    }

    /// A Connect the Agent refused with the catalog's own reason for not
    /// serving the folder, as when the other Mac has turned the folder's
    /// sharing off. Once a newer catalog lists the folder as
    /// shared, the row drops that sentence and says the folder is available
    /// again, with Connect's verb, until the next press. A newer catalog
    /// that gives another reason drops it too, and the row says the current
    /// reason. The refusal does not come back when the old reason does.
    /// The same holds for a saved connection, whose failed session says the
    /// sentence in the Agent's record as well as in the store's copy. Any
    /// other refusal, such as a mount that failed, keeps its sentence
    /// through the same catalogs. Each catalog arrives as one status reply
    /// or one browse result handed over by the test.
    private static func testCatalogAnswersAnUnservedConnect() async throws {
        let notSharingReason = "The other Mac isn't sharing it."
        let notSharing = RotorFSRemoteShare(
            id: uuid(4), name: "Renders", port: 19_822, access: .readWrite,
            desiredState: .stopped, available: false,
            unavailableReason: notSharingReason)
        // What status carries once the other Mac has turned sharing off:
        // the catalog the Agent fetched for the refused Connect.
        let notSharingReply = try catalogServiceReply(
            catalogShares: [engineeringShare, notSharing],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 20))
        let availableAgain =
            "The folder is available again. Connect to use it."
        let notSharingRefusal = RotorFSCommandError(
            code: "invalid_configuration", step: "peer_connect_share",
            message: "Invalid RotorFS configuration: \(notSharingReason)",
            recovery: "Review the RotorFS configuration requirement shown in the message.")

        /// A store whose Connect of Renders the Agent refused with
        /// `refusal`, after the status poll that follows it unless
        /// `followedByStatus` is false.
        func refused(
            by refusal: RotorFSCommandError, followedByStatus: Bool = true
        ) async throws -> RotorFSUIStore {
            let store = stubbedStore()
            store.browseCatalog = { _, _ in throw CancellationError() }
            store.catalogClock = { Date(timeIntervalSinceReferenceDate: 100) }
            // This Mac's catalog predates the stop, so the row offers
            // Connect.
            store.apply(try catalogServiceReply())
            store.setFileSystemExtensionState(.enabled)
            store.connectShareCall = { _, _, _ in throw refusal }
            store.connectionStatusCall = { notSharingReply }
            let card = store.macCards[0]
            check(card.folders[1].offersConnect,
                  "Renders offers Connect before the press")
            store.connect(card.folders[1], of: card)
            try await waitUntil(
                store.pendingFolders.isEmpty, "the refused Connect settles")
            if followedByStatus { store.apply(notSharingReply) }
            return store
        }
        /// One background browse that finds `shares`.
        func browse(
            _ shares: [RotorFSRemoteShare], into store: RotorFSUIStore
        ) async {
            store.browseCatalog = { _, _ in shares }
            store.refreshCatalogsIfNeeded()
            await settleCatalogRefreshes(store)
        }
        func renders(_ store: RotorFSUIStore) -> RotorFSMacFolderRow {
            store.macCards[0].folders[1]
        }

        let store = try await refused(by: notSharingRefusal)
        var row = renders(store)
        check(row.statusLine == "Not sharing" &&
                row.attentionLine == notSharingReason &&
                !row.offersConnect && row.recoveryLine == nil &&
                row.offersDismissError &&
                store.catalogRefusals[row.id] ==
                    RotorFSCatalogRefusal(sentence: notSharingReason),
              "the refused Connect shows the other Mac's reason under Not sharing, with no Connect")
        let refusedRow = row

        // Sharing is back on. The browse's catalog reaches the row before
        // the next status pass does.
        await browse([engineeringShare, rendersShare], into: store)
        row = renders(store)
        check(row.statusLine == "Read & write" && row.offersConnect &&
                row.attentionLine == nil && row.activeError == nil &&
                !row.needsAttention && row.recoveryLine == availableAgain &&
                row.offersDismissError &&
                row.accessibilitySummary.contains(availableAgain) &&
                !row.accessibilitySummary.contains("isn't sharing"),
              "a catalog that lists the folder as shared again drops the refusal and says the folder is available again")
        for (appearance, name) in appearances {
            for (shown, state) in [(refusedRow, "refused"), (row, "available")] {
                captureForReview(
                    RotorFSFolderRowView(row: shown, style: .card, store: store,
                                        connect: {}, reconnect: {}).padding(18)
                        .frame(width: 300, height: 140)
                        .background(Color(nsColor: .windowBackgroundColor)),
                    width: 300, height: 140, appearance: appearance,
                    as: "connect-refusal-\(state)-\(name)",
                    "the refused Connect's row renders as \(state) in \(name)")
            }
        }
        // A status reply in the seconds after a browse still carries the
        // catalog from before it; the browse's newer one stands.
        store.apply(notSharingReply)
        row = renders(store)
        check(store.catalogRefusals[row.id]?.isAnswered == true &&
                store.folderErrors[row.id] != nil &&
                row.attentionLine == nil &&
                row.recoveryLine == availableAgain && row.offersConnect,
              "the status pass records that the refusal is answered, and the row reads the same")

        // The other Mac turns sharing off again, then on.
        store.apply(try catalogServiceReply(
            catalogShares: [engineeringShare, notSharing],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 200)))
        row = renders(store)
        check(row.statusLine == "Not sharing" && row.attentionLine == nil &&
                row.recoveryLine == nil && row.availabilityNote == nil &&
                !row.offersDismissError &&
                store.catalogRefusals[row.id]?.isAnswered == true,
              "an answered refusal does not come back when the folder stops being shared again: the row says Not sharing and nothing more")
        store.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 300)))
        row = renders(store)
        check(row.recoveryLine == availableAgain && row.attentionLine == nil &&
                row.offersDismissError,
              "the note returns with the shared folder until the next press")

        // The next press clears it, as it clears any refusal. This one
        // never reaches the Agent's answer.
        store.connectShareCall = { _, _, _ in throw CancellationError() }
        store.connect(row, of: store.macCards[0])
        try await waitUntil(
            store.pendingFolders.isEmpty, "the second Connect settles")
        row = renders(store)
        check(store.folderErrors[row.id] == nil &&
                store.catalogRefusals[row.id] == nil &&
                row.recoveryLine == nil && row.attentionLine == nil &&
                row.offersConnect,
              "the next press clears the note")

        // A newer catalog that gives another reason answers the refusal as
        // well: the row says what that catalog says, once, and the note
        // comes when the folder is shared.
        let superseded = try await refused(by: notSharingRefusal)
        let couldNotStart = RotorFSRemoteShare(
            id: uuid(4), name: "Renders", port: 19_822, access: .readWrite,
            desiredState: .running, available: false,
            unavailableReason: "The other Mac couldn't start sharing it.")
        superseded.apply(try catalogServiceReply(
            catalogShares: [engineeringShare, couldNotStart],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 200)))
        row = renders(superseded)
        check(row.statusLine == "Unavailable" && row.attentionLine == nil &&
                row.availabilityNote ==
                    "The other Mac couldn't start sharing it." &&
                row.recoveryLine == nil && !row.offersDismissError &&
                superseded.catalogRefusals[row.id]?.isAnswered == true,
              "a catalog with another reason drops the refusal, and the row says the current reason once")
        superseded.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 300)))
        check(renders(superseded).recoveryLine == availableAgain,
              "the folder shared after another reason says it is available again")

        // The status the refused Connect reads for itself already brings
        // the catalog that gives the reason, so the record starts with the
        // error, and a browse that comes before any other status pass
        // still answers it.
        let quick = try await refused(by: notSharingRefusal, followedByStatus: false)
        row = renders(quick)
        check(quick.catalogRefusals[row.id] ==
                RotorFSCatalogRefusal(sentence: notSharingReason),
              "the refused Connect starts its record with its error, from the catalog its own status brought")
        await browse([engineeringShare, rendersShare], into: quick)
        row = renders(quick)
        check(row.statusLine == "Read & write" && row.offersConnect &&
                row.attentionLine == nil && row.activeError == nil &&
                row.recoveryLine == availableAgain,
              "a folder shared again before any status pass follows the refusal still answers it")

        // A saved connection: the Agent's start succeeds, and the session
        // fails on the same catalog check. The Agent's failed record and
        // the store's copy of it say the same sentence.
        let failedDetail = "Invalid RotorFS configuration: \(notSharingReason)"
        let engineeringNotSharing = RotorFSRemoteShare(
            id: shareID, name: "Engineering", port: 19_821,
            access: .readOnly, desiredState: .stopped, available: false,
            unavailableReason: notSharingReason)
        let savedRefusedReply = try catalogServiceReply(
            catalogShares: [engineeringNotSharing, rendersShare],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 20),
            connectionIsLive: false, failedConnectionDetail: failedDetail)
        let saved = stubbedStore()
        saved.browseCatalog = { _, _ in throw CancellationError() }
        saved.catalogClock = { Date(timeIntervalSinceReferenceDate: 100) }
        saved.apply(try catalogServiceReply(connectionIsLive: false))
        saved.setFileSystemExtensionState(.enabled)
        saved.startConnectionCall = { _, _ in savedRefusedReply }
        saved.connectionStatusCall = { savedRefusedReply }
        let card = saved.macCards[0]
        check(card.folders[0].offersConnect && card.folders[0].mount != nil,
              "Engineering's saved connection is off and offers Connect")
        saved.connect(card.folders[0], of: card)
        try await waitUntil(
            saved.pendingFolders.isEmpty, "the refused session settles")
        row = saved.macCards[0].folders[0]
        check(saved.folderErrors[row.id]?.code == "connection_failed" &&
                saved.folderErrors[row.id]?.message == notSharingReason &&
                row.statusLine == "Not sharing" &&
                row.attentionLine == notSharingReason &&
                !row.offersConnect &&
                saved.catalogRefusals[row.id] ==
                    RotorFSCatalogRefusal(sentence: notSharingReason),
              "a saved connection whose session the catalog check refused says the reason under Not sharing, with no Connect")
        saved.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 30),
            connectionIsLive: false, failedConnectionDetail: failedDetail))
        row = saved.macCards[0].folders[0]
        check(row.statusLine == "Read only" && row.offersConnect &&
                row.attentionLine == nil && row.recoveryLine == availableAgain &&
                row.canClearFailure && !row.offersDismissError &&
                saved.folderErrors[row.id] == nil &&
                saved.catalogRefusals[row.id]?.isAnswered == true,
              "a shared catalog answers the failed session too: the note stands in its place, and the Agent's record and its dismissal carry it")
        // Dismiss Failure Warning: the Agent records the connection as
        // stopped and drops its sentence.
        saved.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 40),
            connectionIsLive: false))
        row = saved.macCards[0].folders[0]
        check(row.attentionLine == nil && row.recoveryLine == nil &&
                row.offersConnect && saved.catalogRefusals[row.id] == nil,
              "once the failed record is gone, so is the note")

        // The Agent's record alone, as after a relaunch: the store has no
        // copy of the refusal, and reads it from the record.
        let relaunched = stubbedStore()
        relaunched.browseCatalog = { _, _ in throw CancellationError() }
        relaunched.catalogClock = { Date(timeIntervalSinceReferenceDate: 100) }
        relaunched.apply(savedRefusedReply)
        row = relaunched.macCards[0].folders[0]
        check(row.statusLine == "Not sharing" &&
                row.attentionLine == notSharingReason &&
                relaunched.folderErrors.isEmpty &&
                relaunched.catalogRefusals[row.id] ==
                    RotorFSCatalogRefusal(sentence: notSharingReason),
              "the failed record alone shows the refusal and starts the store's record")
        relaunched.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 30),
            connectionIsLive: false, failedConnectionDetail: failedDetail))
        row = relaunched.macCards[0].folders[0]
        check(row.attentionLine == nil && row.recoveryLine == availableAgain &&
                row.offersConnect,
              "a shared catalog answers the failed record alone the same way")

        // A saved connection that failed for another reason keeps its
        // sentence through the same catalogs.
        let mountFailure =
            "The hosted connection session stopped before becoming ready."
        let realFailure = stubbedStore()
        realFailure.browseCatalog = { _, _ in throw CancellationError() }
        realFailure.catalogClock = { Date(timeIntervalSinceReferenceDate: 100) }
        realFailure.apply(try catalogServiceReply(
            catalogShares: [engineeringNotSharing, rendersShare],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 20),
            connectionIsLive: false, failedConnectionDetail: mountFailure))
        realFailure.apply(try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 30),
            connectionIsLive: false, failedConnectionDetail: mountFailure))
        row = realFailure.macCards[0].folders[0]
        check(row.attentionLine == mountFailure && row.recoveryLine == nil &&
                realFailure.catalogRefusals.isEmpty,
              "a saved connection's other failure keeps its sentence once the folder is shared again")

        // Any other refusal of a catalog-only Connect keeps its sentence
        // through the same catalogs: a mount that failed, and a
        // configuration refusal that says nothing about availability.
        let others = [
            (RotorFSCommandError(
                code: "mount_failed", step: "connection",
                message: "The folder did not mount.",
                recovery: "Connect again."),
             "The folder did not mount."),
            (RotorFSCommandError(
                code: "invalid_configuration", step: "peer_connect_share",
                message: "Invalid RotorFS configuration: Only an active peer trust can create a saved connection.",
                recovery: "Review the RotorFS configuration requirement shown in the message."),
             "Only an active peer trust can create a saved connection."),
        ]
        for (refusal, sentence) in others {
            let kept = try await refused(by: refusal)
            check(renders(kept).statusLine == "Not sharing" &&
                    renders(kept).attentionLine == sentence,
                  "\(refusal.code) shows its own sentence under Not sharing")
            await browse([engineeringShare, rendersShare], into: kept)
            kept.apply(notSharingReply)
            let after = renders(kept)
            check(after.statusLine == "Read & write" && after.offersConnect &&
                    after.attentionLine == sentence &&
                    after.recoveryLine == nil && after.offersDismissError &&
                    kept.catalogRefusals.isEmpty,
                  "\(refusal.code) keeps its sentence once the folder is shared again: only the catalog's own reason is answered by the catalog")
        }
    }

    /// A status whose one connection ended under the volume it mounted:
    /// the session is gone, the volume is what the Agent proved it left
    /// standing, and the interruption the row answers carries `eventID`.
    private static func interruptedReply(
        eventID: UUID,
        outcome: RotorFSConnectionInterruptionMountOutcome = .exactPresent,
        resumable: Bool = true
    ) throws -> RotorFSServiceReply {
        // No session on this Mac's own shares either: the cable is out,
        // so nothing but the press can prove a route.
        let current = try catalogServiceReply(sharesHaveSessions: false)
        let live = current.status.connections[0].connection
        let interruption = RotorFSConnectionInterruption(
            eventID: eventID, connectionID: live.id,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
            previousTransport: "rdma", cause: .transportLost,
            mountOutcome: outcome,
            detail: "The Thunderbolt link was lost.",
            resumable: resumable,
            diagnosticReason: .relayEnded)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [RotorFSServiceConnectionStatus(
                    connection: live.withLiveState(
                        mounted: outcome == .exactPresent,
                        trustState: "verified", runtimeTransport: nil,
                        routeClass: nil),
                    state: .failed, processIdentifier: nil,
                    detail: "The Thunderbolt link was lost.",
                    interruption: interruption)]))
    }

    /// Use Faster Link on a folder reading over one of two links: a volume
    /// that keeps its session answers the press with why, which the row
    /// keeps while the offer stands; one that hands over is waited for as a
    /// Reconnect is, with the row saying RotorFS is upgrading the
    /// connection, and nothing opens in Finder, where the folder already
    /// is.
    private static func testFolderUpgradeVerb() async throws {
        let refused = try moreLinksStore(lanes: 1, standalone: 2)
        refused.browseCatalog = { _, _ in throw CancellationError() }
        final class Presses: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [UUID] = []
            var value: [UUID] { lock.withLock { ids } }
            func note(_ id: UUID) { lock.withLock { ids.append(id) } }
        }
        let presses = Presses()
        let refusal = "RotorFS could not upgrade the connection to \u{201C}Engineering\u{201D} right now. The folder stays connected as it was."
        let status = withReadLanes(
            1, try catalogServiceReply(), multiLinkVolume: true).status
        refused.upgradeConnectionCall = { id, _ in
            presses.note(id)
            return RotorFSServiceReply(
                success: false, message: refusal, status: status)
        }
        guard let card = refused.macCards.first,
              let row = card.folders.first(where: \.isMounted) else {
            fail("the live fixture mounts one folder")
        }
        check(row.offersUpgrade && !row.offersReconnect && !row.offersConnect,
              "the folder on one of two links offers Use Faster Link alone")
        refused.upgrade(row, of: card)
        try await waitUntil(
            refused.pendingFolders.isEmpty, "the refused upgrade settles")
        let after = refused.macCards[0].folders.first(where: \.isMounted)
        check(presses.value == [row.mount!.id] &&
                refused.folderErrors[row.id]?.code ==
                    "connection_upgrade_rejected" &&
                refused.folderErrors[row.id]?.stepTitle ==
                    "Upgrade the connection to the shared folder" &&
                after?.attentionLine == refusal &&
                after?.offersUpgrade == true &&
                refused.upgradingFolders.isEmpty,
              "a refused Use Faster Link says why on the connected row, which keeps the offer")
    }

    /// The per-row Reconnect through its own Agent seam: the interrupted
    /// row offers the one verb though its Mac is off the cable, the press
    /// carries the interruption the row was showing, the row reads
    /// Reconnecting… while the resume runs even though its volume never
    /// left Finder, a refusal is that row's own error until the volume is
    /// ejected after the press — however late the refusal lands — and
    /// cancelling ends the request through its client.
    private static func testFolderReconnectVerb() async throws {
        let eventID = uuid(88)
        let reply = try interruptedReply(eventID: eventID)
        func store() -> RotorFSUIStore {
            let value = stubbedStore()
            value.browseCatalog = { _, _ in throw CancellationError() }
            value.apply(reply)
            value.setFileSystemExtensionState(.enabled)
            return value
        }

        let refused = store()
        let probe = ConnectProbe()
        // The Agent's own sentence for a press that raced the revocation,
        // as it writes it: the eject, and the trust that has to come
        // before any Connect.
        let refusal = "Studio Mac is no longer paired with this Mac, so RotorFS cannot reconnect \u{201C}Engineering\u{201D}. Eject it in Finder; pairing with Studio Mac again makes its folders available."
        refused.reconnectConnectionCall = { id, event, _ in
            probe.noteReconnect(id: id, eventID: event)
            return RotorFSServiceReply(
                success: false, message: refusal, status: reply.status)
        }
        var card = refused.macCards[0]
        let row = card.folders[0]
        check(!card.isOnline && row.isFaded && row.isMounted &&
                row.offersReconnect && !row.offersConnect &&
                row.attentionLine ==
                    "Disconnected unexpectedly. Reconnect to use it again." &&
                row.canReveal,
              "the interrupted row offers Reconnect alone, off the cable, with its volume still in Finder")
        refused.reconnect(row, of: card)
        try await waitUntil(
            refused.pendingFolders.isEmpty, "the refused reconnect settles")
        check(probe.reconnects == [connectionID] &&
                probe.reconnectEventIDs == [eventID] &&
                refused.folderErrors[row.id]?.code ==
                    "connection_reconnect_rejected" &&
                refused.folderErrors[row.id]?.message == refusal &&
                refused.folderErrors[row.id]?.stepTitle ==
                    "Reconnect the shared folder" &&
                refused.macCards[0].folders[0].attentionLine == refusal &&
                refused.macCards[0].folders[0].attentionRemedy == nil &&
                refused.snapshot.serviceTrouble == nil &&
                refused.setupChecklist.items[0].state == .done,
              "a refused Reconnect lands on the row it was pressed on, naming the resume as its step")

        // The refusal answers a press about a volume in Finder. While the
        // volume stays there the refusal stays too, however often status
        // comes; once the reader ejects it the refusal goes by itself.
        refused.apply(reply)
        check(refused.folderErrors[row.id]?.code ==
                "connection_reconnect_rejected",
              "a Reconnect refused over a volume still in Finder stays across the next status")
        let ejected = try interruptedReply(eventID: eventID, outcome: .exactAbsent)
        refused.apply(ejected)
        check(refused.folderErrors[row.id] == nil,
              "the status that shows the volume ejected takes the refusal with it")
        // The refusal can land after the very status that showed the
        // eject: the reply that carries it is that status. The volume left
        // Finder after the press, so the next status clears it all the same.
        let raced = store()
        raced.reconnectConnectionCall = { _, _, _ in
            RotorFSServiceReply(
                success: false, message: refusal, status: ejected.status)
        }
        card = raced.macCards[0]
        raced.reconnect(card.folders[0], of: card)
        try await waitUntil(
            raced.pendingFolders.isEmpty, "the raced refusal settles")
        check(raced.folderErrors[row.id]?.message == refusal,
              "a refusal whose own reply shows the eject still lands on its row")
        raced.apply(ejected)
        check(raced.folderErrors[row.id] == nil,
              "the next status clears a refusal that landed after the eject it answers")
        // An eject seen before the press is not the reader answering it.
        let remounted = store()
        remounted.apply(ejected)
        remounted.apply(reply)
        remounted.reconnectConnectionCall = { _, _, _ in
            RotorFSServiceReply(
                success: false, message: refusal, status: reply.status)
        }
        card = remounted.macCards[0]
        remounted.reconnect(card.folders[0], of: card)
        try await waitUntil(
            remounted.pendingFolders.isEmpty, "the remounted refusal settles")
        remounted.apply(reply)
        check(remounted.folderErrors[row.id]?.message == refusal,
              "a refusal over a volume that left Finder before the press, and is back, stays")

        // A resume the Agent accepts and then fails is the ordinary
        // failure of this verb — a mount proved gone, a module that never
        // asked — and the volume never left Finder, so the row keeps its
        // own step and its own advice rather than being told to confirm
        // Finder integration and connect.
        let failing = store()
        let failingProbe = ConnectProbe()
        let neverAsked = "The mounted folder did not ask RotorFS to reconnect it."
        let previous = reply.status.connections[0]
        let failedStatus = RotorFSServiceStatus(
            agentProcessIdentifier: reply.status.agentProcessIdentifier,
            inventoryError: nil, presentationError: nil,
            identity: reply.status.identity,
            discoveryAvailable: reply.status.discoveryAvailable,
            trustedPeers: reply.status.trustedPeers,
            peerControl: reply.status.peerControl,
            shares: reply.status.shares,
            connections: [RotorFSServiceConnectionStatus(
                connection: previous.connection, state: .failed,
                processIdentifier: nil, detail: neverAsked,
                interruption: previous.interruption)])
        failing.reconnectConnectionCall = { id, event, _ in
            failingProbe.noteReconnect(id: id, eventID: event)
            return RotorFSServiceReply(
                success: true, message: nil, status: failedStatus)
        }
        let failingRow = failing.macCards[0].folders[0]
        failing.reconnect(failingRow, of: failing.macCards[0])
        try await waitUntil(
            failing.pendingFolders.isEmpty, "the failed resume settles")
        check(failingProbe.reconnects == [connectionID] &&
                failing.folderErrors[failingRow.id]?.code ==
                    "connection_failed" &&
                failing.folderErrors[failingRow.id]?.message == neverAsked &&
                failing.folderErrors[failingRow.id]?.stepTitle ==
                    "Reconnect the shared folder" &&
                failing.folderErrors[failingRow.id]?.recovery ==
                    "Review the folder's status, then reconnect." &&
                failing.macCards[0].folders[0].offersReconnect,
              "a resume that fails on the session side names the resume as its step and sends the person back to the row, not to Connect")

        // Nor is the exact volume an Agent restart left behind. It is
        // mounted, it is the one RotorFS proved, and the replacement
        // Agent holds no session directory to resume it through, so the
        // Agent publishes the interruption as not resumable and the row
        // reads that: no verb, and a sentence that names the eject
        // instead of a press that would be refused.
        let stranded = stubbedStore()
        stranded.browseCatalog = { _, _ in throw CancellationError() }
        stranded.apply(try interruptedReply(
            eventID: eventID, resumable: false))
        stranded.setFileSystemExtensionState(.enabled)
        let strandedProbe = ConnectProbe()
        stranded.reconnectConnectionCall = { id, event, _ in
            strandedProbe.noteReconnect(id: id, eventID: event)
            return RotorFSServiceReply(
                success: true, message: nil, status: reply.status)
        }
        let strandedCard = stranded.macCards[0]
        let strandedRow = strandedCard.folders[0]
        check(!strandedRow.offersReconnect && !strandedRow.offersConnect &&
                strandedRow.isMounted && strandedRow.canReveal &&
                strandedRow.attentionLine ==
                    "Disconnected unexpectedly. Eject it in Finder, then connect again." &&
                strandedRow.interruptionWarning ==
                    "RotorFS Connection Needs Attention. The connection ended and \u{201C}Engineering\u{201D} is still mounted. Eject it in Finder, then connect again.",
              "a mount no Agent can resume offers no verb and says to eject, then connect again")
        stranded.reconnect(strandedRow, of: strandedCard)
        check(strandedProbe.reconnects.isEmpty &&
                stranded.pendingFolders.isEmpty &&
                stranded.folderErrors.isEmpty,
              "a Reconnect pressed on the stranded row reaches no service")

        // The other two outcomes are not this verb, and a press meant for
        // it reaches nothing.
        let absent = stubbedStore()
        absent.browseCatalog = { _, _ in throw CancellationError() }
        absent.apply(try interruptedReply(
            eventID: eventID, outcome: .exactAbsent))
        absent.setFileSystemExtensionState(.enabled)
        let absentProbe = ConnectProbe()
        absent.reconnectConnectionCall = { id, event, _ in
            absentProbe.noteReconnect(id: id, eventID: event)
            return RotorFSServiceReply(
                success: true, message: nil, status: reply.status)
        }
        let absentCard = absent.macCards[0]
        check(!absentCard.folders[0].offersReconnect &&
                absentCard.folders[0].offersConnect,
              "a volume that is gone offers Connect, not Reconnect")
        absent.reconnect(absentCard.folders[0], of: absentCard)
        check(absentProbe.reconnects.isEmpty &&
                absent.pendingFolders.isEmpty && absent.folderErrors.isEmpty,
              "a Reconnect pressed on a row that does not offer it reaches no service and leaves no error")

        // In flight, over a volume that is still mounted: the row says so
        // and takes its own button away, and the Connect that shares the
        // row's task key cannot start beside it.
        let held = store()
        let holding = ConnectProbe()
        held.reconnectConnectionCall = { _, _, call in try holding.hold(call) }
        card = held.macCards[0]
        held.reconnect(card.folders[0], of: card)
        try await waitUntil(holding.isHolding, "the held reconnect begins")
        let inFlight = held.macCards[0].folders[0]
        check(inFlight.isPending && inFlight.isReconnecting &&
                inFlight.isMounted && !inFlight.offersReconnect &&
                !inFlight.offersConnect &&
                inFlight.statusLine == "Reconnecting…" &&
                inFlight.accessibilitySummary.contains("Reconnecting…"),
              "a resume in flight reads Reconnecting… on a row whose volume never left Finder")
        held.connect(inFlight, of: held.macCards[0])
        held.reconnect(inFlight, of: held.macCards[0])
        // A press that started would queue a task that parks behind the
        // reconnect holding the turn; once the main actor has run what it
        // had queued, no press waits there.
        await drainMainActor()
        check(held.connectTurnWaiters == 0 &&
                holding.reconnects.isEmpty && holding.shareIDs.isEmpty &&
                holding.starts.isEmpty && held.folderErrors.isEmpty,
              "neither verb starts a second request on a row that already has one running")
        held.cancelActiveOperationsForTermination()
        try await waitUntil(
            held.pendingFolders.isEmpty, "the cancelled reconnect settles")
        check(holding.cancelledHandles == 1 && held.folderErrors.isEmpty,
              "terminating ends the reconnect request through its client and records no failure")
    }

    /// Ending the UI observation window leaves an admitted Agent attempt
    /// running. Later normal status drives the row without a timeout alarm,
    /// success activity, Finder reveal, or a second start.
    private static func testConnectionObservationCanRemainPending() async throws {
        let interrupted = try interruptedReply(eventID: uuid(88))
        let stopped = try stoppedConnectionCatalogReply()
        func reply(
            _ base: RotorFSServiceReply, state: RotorFSServiceRuntimeState,
            detail: String? = nil, trustRemoved: Bool = false,
            mounted: Bool? = nil, inventoryError: String? = nil,
            omitted: Bool = false
        ) -> RotorFSServiceReply {
            let prior = base.status.connections[0]
            return RotorFSServiceReply(success: true, message: nil,
                status: RotorFSServiceStatus(
                    agentProcessIdentifier: base.status.agentProcessIdentifier,
                    inventoryError: inventoryError, presentationError: nil,
                    identity: base.status.identity,
                    discoveryAvailable: base.status.discoveryAvailable,
                    trustedPeers: trustRemoved ? [] : base.status.trustedPeers,
                    peerControl: base.status.peerControl, shares: base.status.shares,
                    connections: omitted ? [] : [RotorFSServiceConnectionStatus(
                        connection: prior.connection.withLiveState(
                            mounted: mounted ?? (prior.connection.mounted || state == .running),
                            trustState: state == .running ? "verified" : "pinned_unverified",
                            runtimeTransport: state == .running ? "rdma" : nil,
                            routeClass: nil),
                        state: state, processIdentifier: state == .starting || state == .running ? 790 : nil,
                        detail: detail,
                        interruption: state == .running ? nil :
                            (state == .starting ? prior.interruption?.withResumable(false) : prior.interruption))]))
        }
        func store(_ initial: RotorFSServiceReply) -> RotorFSUIStore {
            let value = stubbedStore()
            value.browseCatalog = { _, _ in throw CancellationError() }
            value.connectionObservationPause = { try Task.checkCancellation() }
            value.apply(initial)
            value.setFileSystemExtensionState(.enabled)
            value.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [RotorFSPhysicalPeer(
                discoveryID: uuid(9), displayName: "Studio Mac", hostName: "peer-a.local",
                address: "fe80::1%en3", identityFingerprint: fingerprint("c"),
                controlPort: 19_819, protocolVersion: 2, bridgeMember: "en3",
                rdmaDevice: "rdma_en3", mappingState: .ready, disabledReason: nil)]))
            return value
        }
        func connectionActivity(_ value: RotorFSUIStore) -> [RotorFSActivityEvent] {
            value.activity.filter {
                $0.message.hasPrefix("Connected ") || $0.message.hasPrefix("Reconnected ") ||
                    $0.message.hasPrefix("Connect Engineering failed:") ||
                    $0.message.hasPrefix("Reconnect Engineering failed:") ||
                    $0.message.contains("Finder")
            }
        }
        let startingResume = reply(interrupted, state: .starting)
        let multiLinkFailure = RotorFSMultiLinkConnectionFailure.inconsistentLinks
        for (laterState, detail) in [
            (RotorFSServiceRuntimeState.running, Optional<String>.none),
            (.failed, "A later lane failed."), (.failed, multiLinkFailure.message),
        ] {
            let value = store(interrupted)
            let observations = ConnectionStatusProbe([startingResume])
            let accepted = ConnectProbe()
            value.connectionStatusCall = { observations.next() }
            value.reconnectConnectionCall = { id, event, _ in
                accepted.noteReconnect(id: id, eventID: event)
                return startingResume
            }
            let card = value.macCards[0], row = card.folders[0]
            value.reconnect(row, of: card)
            try await waitUntil(value.pendingFolders.isEmpty, "the reconnect observation settles")
            let pending = value.macCards[0].folders[0]
            check(observations.count == 30 && accepted.reconnects == [connectionID] &&
                    value.folderErrors.isEmpty && connectionActivity(value).isEmpty &&
                    pending.isReconnecting && pending.statusLine == "Reconnecting…" &&
                    !pending.offersReconnect && pending.attentionLine == nil &&
                    pending.interruptionWarning == nil && value.snapshot.serviceTrouble == nil,
                  "thirty pending observations leave the Agent's resume running without a false failure, success or Finder reveal")
            if laterState == .running {
                for (appearance, name) in appearances {
                    captureForReview(
                        RotorFSFolderRowView(row: pending, style: .card, store: value,
                                            connect: {}, reconnect: {}).padding(18)
                            .frame(width: 300, height: 180)
                            .background(Color(nsColor: .windowBackgroundColor)),
                        width: 300, height: 180, appearance: appearance,
                        as: "share-recovery-reconnecting-\(name)",
                        "an accepted resume renders without an obsolete error in \(name)")
                }
            }
            // An outage carries no current runtime evidence and must not
            // consume the context before the real result becomes available.
            value.apply(reply(interrupted, state: .failed,
                detail: "Stale failure from an unreadable inventory.", inventoryError: "Unavailable"))
            check(value.folderErrors.isEmpty,
                  "a failed inventory cannot become the pending attempt's failure")
            value.apply(reply(interrupted, state: laterState, detail: detail))
            let updated = value.macCards[0].folders[0]
            check(!updated.isReconnecting && connectionActivity(value).isEmpty,
                  "normal status settles pending without a synthetic success or Finder reveal")
            if laterState == .running {
                check(updated.isConnected && value.folderErrors.isEmpty,
                      "a late ready result completes the row without an error")
                value.apply(interrupted)
                check(value.folderErrors.isEmpty && value.macCards[0].folders[0].attentionLine ==
                        "Disconnected unexpectedly. Reconnect to use it again.",
                      "readiness discards the old attempt context; a later initial interruption keeps its original wording")
            } else {
                let recovery = detail == multiLinkFailure.message
                    ? multiLinkFailure.reconnectRecovery
                    : "Review the folder's status, then reconnect."
                check(updated.offersReconnect && updated.attentionLine == detail &&
                        updated.activeError?.recovery == recovery &&
                        updated.activeError?.diagnosticDescription.contains(detail!) == true &&
                        updated.activeError?.diagnosticDescription.contains(recovery) == true &&
                        updated.mount?.interruption?.eventID == uuid(88),
                      "the actual late reconnect failure and recovery reach the rendered row and Copy Error Details while retaining the interruption")
                value.dismissFolderError(updated)
                value.apply(reply(interrupted, state: .failed, detail: detail))
                check(value.folderErrors.isEmpty,
                      "a settled late failure is not recreated after the user dismisses it")
            }
        }
        for cleanup in 0..<4 {
            let value = store(interrupted)
            value.connectionStatusCall = { startingResume }
            value.reconnectConnectionCall = { _, _, _ in startingResume }
            let card = value.macCards[0], row = card.folders[0]
            value.reconnect(row, of: card)
            try await waitUntil(value.pendingFolders.isEmpty, "the cleanup fixture reaches pending")
            switch cleanup {
            case 0: value.cancelActiveOperationsForTermination()
            case 1: value.apply(reply(interrupted, state: .stopped, mounted: false))
            case 2: value.apply(reply(interrupted, state: .stopped, omitted: true))
            default: value.apply(try interruptedReply(eventID: uuid(89)))
            }
            value.apply(reply(interrupted, state: .failed, detail: multiLinkFailure.message))
            check(value.folderErrors.isEmpty && value.macCards[0].folders[0].attentionLine ==
                    "Disconnected unexpectedly. Reconnect to use it again.",
                  "termination, eject, forget and replacement interruption discard the pending context")
        }
        // A terminal result on the last observation must win over pending.
        for (terminal, removed, code) in [
            (RotorFSServiceRuntimeState.failed, false, "connection_failed"),
            (.stopped, false, "connection_stopped"),
            (.starting, true, "trust_inactive"),
        ] {
            let value = store(interrupted)
            let terminalReply = reply(interrupted, state: terminal,
                detail: "The Agent ended this attempt.", trustRemoved: removed)
            let observations = ConnectionStatusProbe(
                Array(repeating: startingResume, count: 29) + [terminalReply])
            value.connectionStatusCall = { observations.next() }
            value.reconnectConnectionCall = { _, _, _ in startingResume }
            let card = value.macCards[0], row = card.folders[0]
            value.reconnect(row, of: card)
            try await waitUntil(value.pendingFolders.isEmpty, "the terminal observation settles")
            check(observations.count == 30 && value.folderErrors[row.id]?.code == code &&
                    !value.activity.contains { $0.message.hasPrefix("Reconnected ") },
                  "failed, stopped and removed-trust results remain errors at the observation boundary")
        }
        let startingConnect = reply(stopped, state: .starting)
        let cleanupConnect = reply(stopped, state: .stopping)
        // New start, already admitted attempt, and a refused request whose
        // reconciliation finds an overlapping attempt all mean pending.
        for mode in 0..<3 {
            let value = store(stopped)
            let observations = ConnectionStatusProbe(
                mode == 1 ? [startingConnect] : [stopped, startingConnect])
            let starts = ConnectProbe()
            value.connectionStatusCall = { observations.next() }
            value.startConnectionCall = { id, _ in
                starts.noteStart(id)
                if mode == 2 {
                    throw RotorFSCommandError(code: "start_uncertain", step: "connection",
                        message: "The start reply was lost.", recovery: "Check status.")
                }
                return mode == 0 ? cleanupConnect : startingConnect
            }
            let card = value.macCards[0], row = card.folders[0]
            value.connect(row, of: card)
            try await waitUntil(value.pendingFolders.isEmpty, "the connect observation settles")
            check(starts.starts.count == (mode == 1 ? 0 : 1) &&
                    value.folderErrors.isEmpty && connectionActivity(value).isEmpty &&
                    value.macCards[0].folders[0].statusLine == "Connecting…" &&
                    !value.macCards[0].folders[0].offersConnect,
                  "all Connect callers preserve pending through cleanup without a second start or a false success")
        }
    }

    /// A status the test changes while the store polls it.
    private final class StatusSwitch: @unchecked Sendable {
        private let lock = NSLock()
        private var reply: RotorFSServiceReply
        init(_ reply: RotorFSServiceReply) { self.reply = reply }
        var current: RotorFSServiceReply { lock.withLock { reply } }
        func set(_ next: RotorFSServiceReply) { lock.withLock { reply = next } }
    }

    private final class ConnectionStatusProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let replies: [RotorFSServiceReply]
        private var calls = 0
        init(_ replies: [RotorFSServiceReply]) { self.replies = replies }
        var count: Int { lock.withLock { calls } }
        func next() -> RotorFSServiceReply {
            lock.withLock {
                defer { calls += 1 }
                return replies[min(calls, replies.count - 1)]
            }
        }
    }

    /// The injected Connect verbs: they record what they were asked for,
    /// and a held call waits the way an XPC request does until the handle
    /// it received is cancelled, then fails as unavailable the way the
    /// client reports an invalidated connection.
    private final class ConnectProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var trustIDs: [UUID] = []
        private var shares: [UUID] = []
        private var started: [UUID] = []
        private var resumed: [UUID] = []
        private var resumedEvents: [UUID] = []
        private var holding = false
        private var cancelledHandleCount = 0

        var shareTrustIDs: [UUID] { lock.withLock { trustIDs } }
        var shareIDs: [UUID] { lock.withLock { shares } }
        var starts: [UUID] { lock.withLock { started } }
        var reconnects: [UUID] { lock.withLock { resumed } }
        var reconnectEventIDs: [UUID] { lock.withLock { resumedEvents } }
        var isHolding: Bool { lock.withLock { holding } }
        var cancelledHandles: Int { lock.withLock { cancelledHandleCount } }

        func noteShare(trustID: UUID, shareID: UUID) {
            lock.withLock {
                trustIDs.append(trustID)
                shares.append(shareID)
            }
        }

        func noteStart(_ id: UUID) { lock.withLock { started.append(id) } }

        func noteReconnect(id: UUID, eventID: UUID) {
            lock.withLock {
                resumed.append(id)
                resumedEvents.append(eventID)
            }
        }

        func hold<Value>(
            _ call: RotorFSCancellableClientCall
        ) throws -> Value {
            lock.withLock { holding = true }
            RotorFSUIViewTests.block(
                until: { call.isCancelled },
                "the held connect call is cancelled")
            lock.withLock {
                holding = false
                cancelledHandleCount += 1
            }
            throw RotorFSServiceClientError.unavailable(
                "The connection to the RotorFS service was invalidated.")
        }
    }

    /// The Agent runs a catalog-only folder's Connect and the Trust
    /// sheet's transaction on one serial queue whose deadline starts when
    /// a request is enqueued, so the store admits them one at a time. Two
    /// Connects are now held apart first by the connect turn
    /// (`testFoldersConnectOneAtATime`): a second press waits in the app
    /// with its row pending and reaches the Agent only once the first
    /// folder has finished. What the trust-verb turn still settles is a
    /// Connect against the Trust sheet's transaction. A press cancelled
    /// while it waits never reaches the Agent at all.
    private static func testTrustVerbsEnterTheAgentOneAtATime() async throws {
        let archiveID = uuid(5)
        let catalog = try catalogServiceReply(catalogShares: [
            engineeringShare, rendersShare,
            RotorFSRemoteShare(
                id: archiveID, name: "Archive", port: 19_823,
                access: .readWrite, desiredState: .running,
                available: true, unavailableReason: nil),
        ])

        func store() -> RotorFSUIStore {
            let value = stubbedStore()
            value.browseCatalog = { _, _ in throw CancellationError() }
            value.apply(catalog)
            value.setFileSystemExtensionState(.enabled)
            value.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            return value
        }

        func folders(
            _ value: RotorFSUIStore
        ) -> (card: RotorFSMacCardPresentation, renders: RotorFSMacFolderRow,
              archive: RotorFSMacFolderRow) {
            guard let card = value.macCards.first(where: { card in
                card.folders.contains { $0.name == "Renders" }
            }),
                let renders = card.folders.first(where: {
                    $0.name == "Renders"
                }),
                let archive = card.folders.first(where: {
                    $0.name == "Archive"
                }) else {
                fail("the catalog fixture carries two catalog-only folders")
            }
            return (card, renders, archive)
        }

        let serial = store()
        let probe = AdmissionProbe()
        serial.connectShareCall = { _, shareID, call in
            try probe.hold(shareID, call: call)
        }
        var rows = folders(serial)
        serial.connect(rows.renders, of: rows.card)
        try await waitUntil(
            probe.started == [rendersShare.id],
            "the first Connect reaches the Agent")
        serial.connect(rows.archive, of: rows.card)
        try await awaitParked(serial, connects: 1)
        check(probe.started == [rendersShare.id] &&
                serial.pendingFolders == [rows.renders.id, rows.archive.id],
              "the second Connect waits in the app, its row pending, while the first folder connects")
        probe.release(rendersShare.id)
        try await waitUntil(
            probe.started == [rendersShare.id, archiveID],
            "the second Connect reaches the Agent once the first folder has finished")
        probe.release(archiveID)
        try await waitUntil(
            serial.pendingFolders.isEmpty, "both Connects settle")
        check(probe.events == [
                "start:\(rendersShare.id)", "finish:\(rendersShare.id)",
                "start:\(archiveID)", "finish:\(archiveID)",
              ] &&
                serial.folderErrors[rows.renders.id]?.code ==
                    "peer_unavailable" &&
                serial.folderErrors[rows.archive.id]?.code ==
                    "peer_unavailable",
              "the two verbs reach the Agent in the order they were pressed, one at a time, and each failure lands on its own row")

        // The Trust sheet opens over a row whose Connect is still
        // running, and its transaction shares that queue.
        let withTrust = store()
        let connectProbe = AdmissionProbe()
        let trustProbe = AdmissionProbe()
        withTrust.connectShareCall = { _, shareID, call in
            try connectProbe.hold(shareID, call: call)
        }
        withTrust.trustPeerCall = { discoveryID, _, call in
            try trustProbe.hold(discoveryID, call: call)
        }
        rows = folders(withTrust)
        withTrust.connect(rows.renders, of: rows.card)
        try await waitUntil(
            connectProbe.started == [rendersShare.id],
            "the Connect the sheet opens over reaches the Agent")
        guard let peer = withTrust.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        withTrust.beginPairing(with: peer)
        withTrust.trust()
        try await awaitParked(withTrust, trusts: 1)
        check(trustProbe.started.isEmpty &&
                withTrust.pairing?.phase == .trusting,
              "Pair pressed while a Connect is with the Agent waits its turn with the sheet trusting")
        connectProbe.release(rendersShare.id)
        try await waitUntil(
            trustProbe.started == [uuid(9)],
            "the trust transaction reaches the Agent once the Connect has come back")
        trustProbe.release(uuid(9))
        try await waitUntil(
            withTrust.pairingTask == nil, "the trust attempt settles")

        // Quitting cancels every verb at once — the one with the Agent
        // and each of the ones waiting behind it — and those
        // cancellations can land in any order. A waiter cancelled in the
        // moment the turn reached it hands that turn on rather than
        // taking it away, so nothing is left parked behind a verb that
        // has gone: both rows and the sheet unwind.
        let quitting = store()
        let quitConnectProbe = AdmissionProbe()
        let quitTrustProbe = AdmissionProbe()
        quitting.connectShareCall = { _, shareID, call in
            try quitConnectProbe.hold(shareID, call: call)
        }
        quitting.trustPeerCall = { discoveryID, _, call in
            try quitTrustProbe.hold(discoveryID, call: call)
        }
        rows = folders(quitting)
        quitting.connect(rows.renders, of: rows.card)
        try await waitUntil(
            quitConnectProbe.started == [rendersShare.id],
            "the verb the others queue behind reaches the Agent")
        quitting.connect(rows.archive, of: rows.card)
        guard let quitPeer = quitting.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        quitting.beginPairing(with: quitPeer)
        quitting.trust()
        try await awaitParked(quitting, connects: 1, trusts: 1)
        check(quitConnectProbe.started == [rendersShare.id] &&
                quitTrustProbe.started.isEmpty &&
                quitting.pendingFolders ==
                    [rows.renders.id, rows.archive.id] &&
                quitting.pairing?.phase == .trusting,
              "a row and the sheet both wait behind the verb that is with the Agent")
        quitting.cancelActiveOperationsForTermination()
        try await waitUntil(
            quitting.pendingFolders.isEmpty && quitting.pairingTask == nil,
            "every verb that was waiting unwinds when the app quits")
        check(quitConnectProbe.started == [rendersShare.id] &&
                quitTrustProbe.started.isEmpty &&
                quitting.folderErrors.isEmpty,
              "nothing that was waiting reached the Agent, and no row records a failure for it")

        // A press cancelled while it waits its turn never reaches the
        // Agent: quitting ends it where it stands.
        let cancelled = store()
        let cancelledProbe = AdmissionProbe()
        cancelled.connectShareCall = { _, shareID, call in
            try cancelledProbe.hold(shareID, call: call)
        }
        rows = folders(cancelled)
        cancelled.connect(rows.renders, of: rows.card)
        try await waitUntil(
            cancelledProbe.started == [rendersShare.id],
            "the held Connect reaches the Agent")
        cancelled.connect(rows.archive, of: rows.card)
        try await awaitParked(cancelled, connects: 1)
        cancelled.cancelActiveOperationsForTermination()
        try await waitUntil(
            cancelled.pendingFolders.isEmpty,
            "both Connects unwind on termination")
        check(cancelledProbe.started == [rendersShare.id] &&
                cancelled.folderErrors.isEmpty,
              "a Connect cancelled while it waits its turn never reaches the Agent, and records no failure")
    }

    /// The folders this Mac opens connect one at a time, whichever verb
    /// each press needs: a Connect pressed while another folder's start is
    /// with the Agent waits in the app with its row pending, reaches the
    /// Agent only once that folder has finished, and never reaches it when
    /// it is cancelled while it waits. Before the connect turn, a saved
    /// connection's start and a catalog-only Connect ran side by side.
    private static func testFoldersConnectOneAtATime() async throws {
        let reply = try stoppedConnectionCatalogReply()
        func store(_ probe: AdmissionProbe) -> RotorFSUIStore {
            let value = stubbedStore()
            value.browseCatalog = { _, _ in throw CancellationError() }
            value.apply(reply)
            value.setFileSystemExtensionState(.enabled)
            value.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            value.startConnectionCall = { id, call in
                try probe.hold(id, call: call)
            }
            value.connectShareCall = { _, shareID, call in
                try probe.hold(shareID, call: call)
            }
            return value
        }

        let probe = AdmissionProbe()
        let serial = store(probe)
        var card = serial.macCards[0]
        let saved = card.folders[0]
        let catalogOnly = card.folders[1]
        guard let savedID = saved.mount?.id, catalogOnly.mount == nil,
              saved.offersConnect, catalogOnly.offersConnect else {
            fail("the fixture's Mac offers a saved connection and a catalog-only folder")
        }
        serial.connect(saved, of: card)
        try await waitUntil(
            probe.started == [savedID],
            "the saved connection's start reaches the Agent")
        card = serial.macCards[0]
        serial.connect(card.folders[1], of: card)
        try await awaitParked(serial, connects: 1)
        check(probe.started == [savedID] &&
                serial.pendingFolders == [saved.id, catalogOnly.id] &&
                serial.macCards[0].folders[1].isPending,
              "a Connect pressed while another folder connects waits in the app, its row pending")
        probe.release(savedID)
        try await waitUntil(
            probe.started == [savedID, catalogOnly.shareID],
            "the waiting Connect reaches the Agent once the first folder has finished")
        probe.release(catalogOnly.shareID)
        try await waitUntil(
            serial.pendingFolders.isEmpty, "both Connects settle")
        check(probe.events == [
                "start:\(savedID)", "finish:\(savedID)",
                "start:\(catalogOnly.shareID)",
                "finish:\(catalogOnly.shareID)",
              ],
              "the two folders connect in the order they were pressed, never together")

        let heldProbe = AdmissionProbe()
        let cancelled = store(heldProbe)
        card = cancelled.macCards[0]
        cancelled.connect(card.folders[0], of: card)
        try await waitUntil(
            heldProbe.started == [savedID],
            "the first folder's start reaches the Agent")
        card = cancelled.macCards[0]
        cancelled.connect(card.folders[1], of: card)
        try await awaitParked(cancelled, connects: 1)
        cancelled.cancelActiveOperationsForTermination()
        try await waitUntil(
            cancelled.pendingFolders.isEmpty, "both cancelled Connects settle")
        check(heldProbe.started == [savedID] &&
                cancelled.folderErrors.isEmpty,
              "a Connect cancelled while it waits for another folder never reaches the Agent and records nothing")

        // The turn is held through the wait for the first folder's mount,
        // where its links are set up, and not only through its verb.
        let starting = try savedConnectionReply(state: .starting)
        let status = StatusSwitch(starting)
        // The press ahead watches its folder between pauses, and the gate
        // holds it at the first pause until the test opens it: it keeps
        // the turn for as long as the test looks, never for a stretch of
        // the clock.
        let watchProbe = AdmissionProbe()
        let watching = store(watchProbe)
        let pauses = ObservationGate()
        watching.connectionObservationPause = { try await pauses.pause() }
        watching.startConnectionCall = { _, _ in starting }
        watching.connectionStatusCall = { status.current }
        card = watching.macCards[0]
        watching.connect(card.folders[0], of: card)
        try await waitUntil(
            pauses.entered > 0,
            "the first folder's start has come back and its press watches the folder")
        check(watching.snapshot.mounts.first?.state == .starting,
              "the folder the press watches is starting")
        card = watching.macCards[0]
        watching.connect(card.folders[1], of: card)
        try await awaitParked(watching, connects: 1)
        check(watchProbe.started.isEmpty &&
                watching.pendingFolders == [saved.id, catalogOnly.id],
              "a Connect waits while the folder ahead is still starting, after that folder's verb came back")
        status.set(try savedConnectionReply(
            state: .failed, detail: "The saved connection could not mount."))
        pauses.open()
        try await waitUntil(
            watchProbe.started == [catalogOnly.shareID],
            "the waiting Connect reaches the Agent once the folder ahead has failed")
        watchProbe.release(catalogOnly.shareID)
        try await waitUntil(
            watching.pendingFolders.isEmpty, "both watched Connects settle")

        // A press whose row stops offering its verb while it waits leaves
        // without reaching the Agent, and records nothing.
        let dropProbe = AdmissionProbe()
        let dropping = store(dropProbe)
        card = dropping.macCards[0]
        dropping.connect(card.folders[0], of: card)
        try await waitUntil(
            dropProbe.started == [savedID], "the first folder's start reaches the Agent")
        card = dropping.macCards[0]
        dropping.connect(card.folders[1], of: card)
        try await awaitParked(dropping, connects: 1)
        dropping.apply(try stoppedConnectionCatalogReply(catalogShares: [
            engineeringShare,
            RotorFSRemoteShare(
                id: rendersShare.id, name: rendersShare.name,
                port: rendersShare.port, access: rendersShare.access,
                desiredState: .stopped, available: false,
                unavailableReason: "The folder is not shared."),
        ]))
        dropProbe.release(savedID)
        try await waitUntil(
            dropping.pendingFolders.isEmpty, "both Connects settle")
        check(dropProbe.started == [savedID] &&
                dropping.folderErrors[catalogOnly.id] == nil,
              "a waiting Connect whose folder stopped being shared leaves without reaching the Agent and records nothing")

        // A queued Connect on a folder whose last attempt failed reads
        // Connecting… alone: the old sentence and its Dismiss wait for the
        // press's own outcome.
        let failedProbe = AdmissionProbe()
        let failedFirst = store(failedProbe)
        failedFirst.apply(try savedConnectionReply(
            state: .failed, detail: "The saved connection could not mount."))
        card = failedFirst.macCards[0]
        guard card.folders[0].attentionLine != nil,
              card.folders[0].canClearFailure else {
            fail("the failed saved connection shows its sentence and offers Dismiss")
        }
        failedFirst.connect(card.folders[1], of: card)
        try await waitUntil(
            failedProbe.started == [catalogOnly.shareID],
            "the catalog-only Connect reaches the Agent")
        card = failedFirst.macCards[0]
        failedFirst.connect(card.folders[0], of: card)
        try await awaitParked(failedFirst, connects: 1)
        let queuedRow = failedFirst.macCards[0].folders[0]
        check(queuedRow.isPending && queuedRow.attentionLine == nil &&
                !queuedRow.canClearFailure,
              "a queued Connect hides the last attempt's sentence and Dismiss until it has its own outcome")
        failedFirst.cancelActiveOperationsForTermination()
        try await waitUntil(
            failedFirst.pendingFolders.isEmpty, "the queued Connects settle")

        // A Reconnect waits its turn the same way, its row reading
        // Reconnecting…, and resumes the interruption its row showed at
        // the press even when a newer one arrived while it waited.
        let pressedEvent = uuid(88)
        let resumeProbe = AdmissionProbe()
        let resumes = ConnectProbe()
        let queuedResume = stubbedStore()
        queuedResume.browseCatalog = { _, _ in throw CancellationError() }
        queuedResume.apply(try interruptedReply(eventID: pressedEvent))
        queuedResume.setFileSystemExtensionState(.enabled)
        queuedResume.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
            observedAt: ContinuousClock().now)
        queuedResume.connectShareCall = { _, shareID, call in
            try resumeProbe.hold(shareID, call: call)
        }
        queuedResume.reconnectConnectionCall = { id, event, _ in
            resumes.noteReconnect(id: id, eventID: event)
            throw CancellationError()
        }
        card = queuedResume.macCards[0]
        guard card.folders[0].offersReconnect, card.folders[1].offersConnect else {
            fail("the interrupted fixture offers Reconnect beside a catalog-only Connect")
        }
        queuedResume.connect(card.folders[1], of: card)
        try await waitUntil(
            resumeProbe.started == [card.folders[1].shareID],
            "the catalog-only Connect reaches the Agent")
        card = queuedResume.macCards[0]
        queuedResume.reconnect(card.folders[0], of: card)
        try await awaitParked(queuedResume, connects: 1)
        check(resumes.reconnects.isEmpty &&
                queuedResume.macCards[0].folders[0].isReconnecting,
              "a Reconnect pressed while another folder connects waits, its row reading Reconnecting\u{2026}")
        queuedResume.apply(try interruptedReply(eventID: uuid(89)))
        resumeProbe.release(card.folders[1].shareID)
        try await waitUntil(
            resumes.reconnects.count == 1,
            "the waiting Reconnect reaches the Agent once the folder ahead has finished")
        check(resumes.reconnectEventIDs == [pressedEvent],
              "the Reconnect names the interruption its row showed at the press, for the Agent to refuse if it is no longer current")
        try await waitUntil(
            queuedResume.pendingFolders.isEmpty, "the Connect and the Reconnect settle")
    }

    /// Waits until the presses the gate should be holding back are parked
    /// at its turns: `connects` behind the connect turn and `trusts` behind
    /// the trust-verb turn. A parked press has not reached the Agent and
    /// cannot until the turn is handed to it, so what the test then says
    /// it did not do is a fact of the gate rather than of how long the
    /// test waited.
    private static func awaitParked(
        _ store: RotorFSUIStore, connects: Int = 0, trusts: Int = 0
    ) async throws {
        try await waitUntil(
            store.connectTurnWaiters == connects &&
                store.trustVerbTurnWaiters == trusts,
            "\(connects) press(es) wait for the connect turn and \(trusts) for the trust-verb turn")
    }

    /// The observation pause, shut until the test opens it: a press that
    /// watches its folder waits here, counted, and every pause after the
    /// gate opens returns at once. A cancelled press leaves the wait as it
    /// leaves a sleep.
    private final class ObservationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var entries = 0

        var entered: Int { lock.withLock { entries } }

        func open() { lock.withLock { isOpen = true } }

        func pause() async throws {
            lock.withLock { entries += 1 }
            while !lock.withLock({ isOpen }) {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// The injected verb for the admission tests: it records when each
    /// call starts and finishes, waits until the test releases it or its
    /// handle is cancelled, and then fails the way an unreachable Mac
    /// does.
    private final class AdmissionProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var startedValues: [UUID] = []
        private var releasedValues: Set<UUID> = []

        var started: [UUID] { lock.withLock { startedValues } }
        var events: [String] { lock.withLock { log } }

        func release(_ id: UUID) {
            lock.withLock { _ = releasedValues.insert(id) }
        }

        func hold<Value>(
            _ id: UUID, call: RotorFSCancellableClientCall
        ) throws -> Value {
            lock.withLock {
                startedValues.append(id)
                log.append("start:\(id)")
            }
            RotorFSUIViewTests.block(
                until: {
                    call.isCancelled ||
                        lock.withLock { releasedValues.contains(id) }
                },
                "the held verb is released or cancelled")
            if !lock.withLock({ releasedValues.contains(id) }) {
                lock.withLock { log.append("cancelled:\(id)") }
                throw RotorFSServiceClientError.unavailable(
                    "The connection to the RotorFS service was invalidated.")
            }
            lock.withLock { log.append("finish:\(id)") }
            throw RotorFSCommandError(
                code: "peer_unavailable", step: "peer_connect_share",
                message: "The Mac did not answer.", recovery: "Retry.")
        }
    }

    private static func testBeginPairingRefusals() throws {
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        func peer(
            _ id: Int, fingerprint value: Character,
            mappingState: RotorFSThunderboltPeerMappingState = .ready,
            trustedPeerID: UUID? = nil
        ) -> RotorFSPhysicalPeerPresentation {
            RotorFSPhysicalPeerPresentation(
                id: uuid(id), displayName: "MacBook", address: "fe80::2%en5",
                fingerprint: fingerprint(value), controlPort: 19_819,
                bridgeMember: "en5", rdmaDevice: "rdma_en5",
                mappingState: mappingState, disabledReason: nil,
                trustedPeerID: trustedPeerID)
        }

        // The sheet is opened from a discovered card, so the Mac is in
        // the current scan; the sheet applies the card's own rule on the
        // way in and would otherwise open over a Mac that is not there.
        store.snapshot.physicalPeerInventoryAvailable = true
        func open(_ value: RotorFSPhysicalPeerPresentation) {
            store.snapshot.physicalPeers = [value]
            store.beginPairing(with: value)
        }

        open(peer(9, fingerprint: "e", trustedPeerID: trustID))
        check(store.pairing == nil,
              "a Mac that a trust record already claims gets no pairing sheet")
        open(peer(9, fingerprint: "e", mappingState: .incompatibleVersion))
        check(store.pairing == nil,
              "a Mac that is not selectable gets no pairing sheet")
        open(peer(9, fingerprint: "c"))
        check(store.pairing == nil,
              "a Mac whose fingerprint a non-revoked trust carries gets no pairing sheet")
        // A Mac the card's rule has withdrawn Trust from opens a sheet
        // that already says why, rather than one whose Trust is refused on
        // the press.
        store.snapshot.serviceAvailable = false
        open(peer(9, fingerprint: "e"))
        check(store.pairing?.error?.message ==
                RotorFSUISnapshot.serviceUnavailableTrustDisabledReason &&
                store.pairing?.canTrust == false,
              "a sheet opened after the card withdrew Pair carries the card's own reason")
        store.cancelPairing()
        store.snapshot.serviceAvailable = true

        open(peer(9, fingerprint: "e"))
        guard let pairing = store.pairing else {
            fail("a selectable untrusted Mac opens the pairing sheet")
        }
        check(pairing.phase == .ready && pairing.canTrust &&
                pairing.peer.id == uuid(9) &&
                pairing.localFingerprint == fingerprint("a") &&
                pairing.code ==
                    RotorFSPairingCode.derive(fingerprint("a"), fingerprint("e")) &&
                pairing.title == "Pair with MacBook?" &&
                pairing.message(localDisplayName: "Studio")
                    == "Studio and MacBook will be able to open each other’s shared folders.",
              "the pairing sheet carries the peer, both fingerprints, and the code both Macs show")
        store.beginPairing(with: peer(10, fingerprint: "d"))
        check(store.pairing?.peer.id == uuid(9),
              "one pairing sheet at a time")
        store.cancelPairing()
        check(store.pairing == nil, "Cancel closes the pairing sheet")
    }

    /// A `.prepared` epoch nobody is waiting on is the durable first step
    /// of a transaction the Agent resumes. Its card offers Trust rather
    /// than becoming a card with no verb at all, so the sheet opens over
    /// it; the two halves of a confirmation are not that — one Mac owes an
    /// answer and the other is waiting for it — and every other unfinished
    /// epoch is the Agent's own work.
    private static func testPairingOverAnUnfinishedTrust() throws {
        for state in ["prepared", "active_pending_confirmation", "revoking"] {
            let store = stubbedStore()
            store.apply(try serviceReply(peerState: state))
            store.snapshot.physicalPeerInventoryAvailable = true
            let discovered = RotorFSPhysicalPeerPresentation(
                id: uuid(9), displayName: "Studio Mac",
                address: "fe80::2%en5", fingerprint: fingerprint("c"),
                controlPort: 19_819, bridgeMember: "en5",
                rdmaDevice: "rdma_en5", mappingState: .ready,
                disabledReason: nil, trustedPeerID: nil)
            store.snapshot.physicalPeers = [discovered]
            store.beginPairing(with: discovered)
            check((store.pairing != nil) == (state == "prepared"),
                  "only an unfinished trust the Agent resumes opens a pairing sheet again (\(state))")
            store.cancelPairing()
        }

        // The same prepared epoch with a confirmation waiting on it is not
        // a transaction to resume from here: one Mac's card asks the
        // question and the other's says who it is waiting for, and neither
        // offers Connect… or opens a Trust sheet over it.
        for approval in [
            RotorFSTrustPendingApproval.awaitingLocalApproval,
            .awaitingRemoteApproval,
        ] {
            let store = stubbedStore()
            store.apply(trustPending(
                try catalogServiceReply(), approval: approval,
                fingerprint: fingerprint("c")))
            store.snapshot.physicalPeerInventoryAvailable = true
            let discovered = RotorFSPhysicalPeerPresentation(
                id: uuid(9), displayName: "Studio Mac",
                address: "fe80::2%en5", fingerprint: fingerprint("c"),
                controlPort: 19_819, bridgeMember: "en5",
                rdmaDevice: "rdma_en5", mappingState: .ready,
                disabledReason: nil, trustedPeerID: nil)
            store.snapshot.physicalPeers = [discovered]
            store.beginPairing(with: discovered)
            guard let card = store.macCards.first else {
                fail("the pending fixture makes one card")
            }
            check(store.pairing == nil && !card.canTrust &&
                    !card.offersTrustResume &&
                    card.offersTrustRequest ==
                        (approval == .awaitingLocalApproval),
                  "a prepared epoch waiting on a confirmation opens no pairing sheet and offers no resume (\(approval.rawValue))")
            check(card.pendingStateLine == (
                approval == .awaitingLocalApproval
                    ? "Wants to pair with this Mac"
                    : "Waiting for Studio Mac"),
                  "and its card says which half of the confirmation it is (\(approval.rawValue))")
        }

        // An epoch the Agent is settling landing under an open sheet
        // closes it: the card carries the progress, and a Trust from here
        // could not succeed.
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        store.snapshot.physicalPeerInventoryAvailable = true
        let peer = RotorFSPhysicalPeerPresentation(
            id: uuid(9), displayName: "MacBook", address: "fe80::2%en5",
            fingerprint: fingerprint("e"), controlPort: 19_819,
            bridgeMember: "en5", rdmaDevice: "rdma_en5",
            mappingState: .ready, disabledReason: nil, trustedPeerID: nil)
        store.snapshot.physicalPeers = [peer]
        store.beginPairing(with: peer)
        check(store.pairing?.canTrust == true,
              "the sheet opens over a Mac no record claims")
        store.snapshot.trustedMacs.append(RotorFSTrustedMacPresentation(
            id: uuid(11), displayName: "MacBook",
            fingerprint: fingerprint("e"), state: .revoking,
            createdAt: Date(timeIntervalSinceReferenceDate: 0),
            activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, activeSessionCount: 0,
            sessionTransports: [], sessionInventoryStale: false,
            hardwareModel: nil, catalog: nil, lastAuthenticatedAt: nil))
        store.apply(try catalogServiceReplyKeepingTrustedMacs(store))
        check(store.pairing == nil,
              "a trust epoch the Agent is settling closes a sheet that has nothing left to offer")
    }

    /// The catalog fixture with its epoch active, activated at a moment
    /// the test chooses and optionally carrying the discovery fixture's
    /// fingerprint.
    private static func trustActivated(
        _ reply: RotorFSServiceReply, at activatedAt: Date,
        fingerprint value: String? = nil,
        state: RotorFSTrustedPeerState = .active,
        id: UUID? = nil
    ) -> RotorFSServiceReply {
        guard let peer = reply.status.trustedPeers?.first else {
            fail("the fixture carries one trusted peer")
        }
        let activated = RotorFSTrustedPeer(
            id: id ?? peer.id, displayName: peer.displayName,
            fingerprint: value ?? peer.fingerprint, state: state,
            createdAt: peer.createdAt, activatedAt: activatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints, hardwareModel: peer.hardwareModel,
            catalog: peer.catalog)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: reply.status.identity,
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: [activated],
                peerControl: reply.status.peerControl,
                shares: reply.status.shares,
                connections: reply.status.connections))
    }

    /// The catalog fixture with its epoch prepared and a confirmation
    /// waiting on it: the mark says which half — the question this Mac
    /// owes, or the answer it is waiting for — and `nil` is the prepared
    /// epoch nobody is waiting on, the transaction the Agent resumes. It
    /// is the one field that tells the two Macs apart, so this is
    /// everything the App has to work from. Nothing runs over an epoch
    /// that is not active, so the fixture carries no session and no
    /// connection.
    private static func trustPending(
        _ reply: RotorFSServiceReply,
        approval: RotorFSTrustPendingApproval?,
        createdAt: Date = Date(timeIntervalSinceReferenceDate: 0),
        displayName: String? = nil,
        fingerprint value: String? = nil,
        id: UUID? = nil
    ) -> RotorFSServiceReply {
        guard let peer = reply.status.trustedPeers?.first else {
            fail("the fixture carries one trusted peer")
        }
        let bare = withoutRuntimeSessions(reply)
        let pending = RotorFSTrustedPeer(
            id: id ?? peer.id,
            displayName: displayName ?? peer.displayName,
            fingerprint: value ?? peer.fingerprint, state: .prepared,
            createdAt: createdAt, activatedAt: nil, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints, hardwareModel: peer.hardwareModel,
            catalog: nil, pendingApproval: approval)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: bare.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: bare.status.identity,
                discoveryAvailable: bare.status.discoveryAvailable,
                trustedPeers: [pending],
                peerControl: bare.status.peerControl,
                shares: bare.status.shares, connections: []))
    }

    /// The same reply with nothing trusted, and no session or connection
    /// that would name a trust: the status a Mac that has never trusted
    /// anything answers with.
    private static func withoutTrustedPeers(
        _ reply: RotorFSServiceReply
    ) -> RotorFSServiceReply {
        let bare = withoutRuntimeSessions(reply)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: bare.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: bare.status.identity,
                discoveryAvailable: bare.status.discoveryAvailable,
                trustedPeers: [], peerControl: bare.status.peerControl,
                shares: bare.status.shares, connections: []))
    }

    /// The same reply with no live share session in it. A session names one
    /// exact active trust, so a fixture that renames the epoch — a trust
    /// this Mac learns of only after a relaunch — has to drop the sessions
    /// with it, or status reports one that matches nothing.
    private static func withoutRuntimeSessions(
        _ reply: RotorFSServiceReply
    ) -> RotorFSServiceReply {
        RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: reply.status.identity,
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: reply.status.trustedPeers,
                peerControl: reply.status.peerControl,
                shares: reply.status.shares.map {
                    RotorFSServiceShareStatus(
                        share: $0.share, state: $0.state,
                        processIdentifier: $0.processIdentifier,
                        detail: $0.detail, runtimeSessions: [],
                        runtimeSessionError: nil)
                },
                connections: reply.status.connections))
    }

    /// Runs `body` with `store` holding its one service-action lock, so a
    /// verb that would reach the Agent is refused before it does.
    private static func whileServiceActionIsHeld(
        _ store: RotorFSUIStore, _ body: () async -> Void
    ) async throws {
        guard let share = store.snapshot.shares.first else {
            fail("the catalog fixture carries one local share")
        }
        let holder = Task { @MainActor in
            _ = await store.removeConfiguredItem(
                itemID: share.id, isShare: true,
                whileRefreshInFlight: { true },
                stopOperation: { _ in
                    fputs("FAIL: the lock holder must not reach the Agent\n", stderr)
                    exit(1)
                },
                operation: { _ in
                    fputs("FAIL: the lock holder must not reach the Agent\n", stderr)
                    exit(1)
                })
        }
        try await waitUntil(
            store.isPerformingServiceAction,
            "the removal transaction takes the service lock")
        await body()
        holder.cancel()
        _ = await holder.value
    }

    /// Trust is a confirmation: the other Mac's Trust press prepares an
    /// epoch here and commits nothing, and the person at this Mac answers
    /// the question on the decision sheet. Status carries the question —
    /// a prepared epoch marked as awaiting the answer here — and the sheet
    /// is raised on a window and nowhere else, retired when the question
    /// stops being asked, and answered by exactly one of two verbs.
    private static func testTrustRequestArrivesFromTheOtherMac() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let untrusted = try catalogServiceReply()
        let expected = RotorFSPairingCode.derive(
            fingerprint("a"), fingerprint("c"))

        let requestReply = trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5))

        func requestedStore(
            _ probe: TrustAnswerProbe = TrustAnswerProbe()
        ) -> RotorFSUIStore {
            let store = stubbedStore()
            store.catalogClock = { now }
            store.approveTrustRequestCall = { try probe.approve($0) }
            store.declineTrustRequestCall = { try probe.decline($0) }
            store.apply(requestReply)
            return store
        }

        // A request that arrives with the window closed raises no sheet
        // where nobody could see it; the window reporting itself on screen
        // presents the question then.
        let arriving = requestedStore()
        check(arriving.trustRequest == nil,
              "a trust request that arrives with the window closed raises no sheet")
        arriving.windowVisibilityChanged(to: true)
        guard let request = arriving.trustRequest else {
            fail("the window opening presents the request that arrived while it was closed")
        }
        check(expected != nil && request.code == expected &&
                request.trustID == trustID &&
                request.displayName == "Studio Mac" &&
                request.peerFingerprint == fingerprint("c") &&
                request.localFingerprint == fingerprint("a") &&
                request.title == "Pair with Studio Mac?" &&
                request.message ==
                    "Studio Mac shows the same code. Pair only if the codes match.",
              "the decision sheet names the Mac, both fingerprints, and the code both Macs derive")
        check(arriving.windowModalActionReason ==
                RotorFSUIStore.windowModalConnectReason,
              "the decision sheet holds the window as every other sheet does")
        check(arriving.menuBarBadgeSystemImage ==
                RotorFSUIStore.pendingTrustRequestBadgeSystemImage &&
                RotorFSUIStore.pendingTrustRequestBadgeSystemImage ==
                    "shield.lefthalf.filled" &&
                arriving.menuBarAccessibilityLabel ==
                    "RotorFS, Ready, 1 Mac wants to pair with this Mac",
              "an unanswered request badges the menu bar with the prepared shield and says what it counts")
        // The service outranks the question: a RotorFS that needs
        // attention cannot act on a trust either, and the 18 pt glyph holds
        // one badge. Each badge goes once what raised it has.
        let troubled = requestedStore()
        troubled.apply(RotorFSServiceReply(
            success: false, message: "The RotorFS service needs attention.",
            status: requestReply.status))
        check(troubled.pendingTrustRequests.count == 1 &&
                troubled.menuBarBadgeSystemImage ==
                    "exclamationmark.circle.fill" &&
                troubled.menuBarAccessibilityLabel ==
                    "RotorFS, \(RotorFSServiceHealth.actionRequired("").title), 1 Mac wants to pair with this Mac",
              "a service that needs attention badges the menu bar over a waiting request, which the label still counts")
        troubled.applyServiceFailure("The RotorFS service stopped answering.")
        check(troubled.menuBarBadgeSystemImage == "xmark.circle.fill" &&
                troubled.menuBarAccessibilityLabel ==
                    "RotorFS, \(RotorFSServiceHealth.unavailable("").title)",
              "an unavailable service badges the menu bar with the cross")
        troubled.apply(requestReply)
        check(troubled.menuBarBadgeSystemImage ==
                RotorFSUIStore.pendingTrustRequestBadgeSystemImage,
              "with the service back, the waiting request's shield returns")
        arriving.apply(requestReply)
        check(arriving.trustRequest?.trustID == trustID,
              "the status that repeats the request leaves the open sheet alone")

        // A sheet taken down under the reader — its binding cleared by
        // the window — answers nothing. The question is still being asked,
        // so the badge keeps counting it and the next status puts it back:
        // a request is a live question, not news that goes stale.
        arriving.dismissTrustRequest()
        check(arriving.trustRequest == nil &&
                arriving.windowModalActionReason == nil &&
                arriving.pendingTrustRequests.count == 1,
              "a dismissal closes the sheet, gives the window back, and leaves the request pending")
        arriving.apply(requestReply)
        check(arriving.trustRequest?.trustID == trustID,
              "and the next status asks the question again")

        // A press lands only on the request its sheet was drawn for: one
        // meant for a sheet a status pass has already replaced does not
        // put off, or answer, the request raised in its place.
        let replaced = RotorFSTrustRequestState(
            trustID: UUID(), displayName: request.displayName,
            peerFingerprint: request.peerFingerprint,
            localFingerprint: request.localFingerprint, code: request.code,
            hardwareModel: request.hardwareModel, previousVolumeName: nil)
        arriving.postponeTrustRequest(replaced)
        await arriving.approveTrustRequest(replaced)
        await arriving.declineTrustRequest(replaced)
        check(arriving.trustRequest?.trustID == trustID,
              "a press drawn for another request leaves the sheet that is up alone")

        // Not Now — and Escape, its shortcut — answers nothing either, but
        // the reader has put the question off, so neither the next status
        // nor the window's next opening raises it again. The badge, the
        // card and the menu bar still carry it, and Trust… raises it.
        arriving.postponeTrustRequest(request)
        check(arriving.trustRequest == nil &&
                arriving.windowModalActionReason == nil &&
                arriving.pendingTrustRequests.count == 1 &&
                arriving.menuBarBadgeSystemImage ==
                    RotorFSUIStore.pendingTrustRequestBadgeSystemImage,
              "Later closes the sheet and leaves the request pending on the badge")
        arriving.apply(requestReply)
        check(arriving.trustRequest == nil,
              "and the next status does not put a postponed question back")
        arriving.windowVisibilityChanged(to: false)
        arriving.windowVisibilityChanged(to: true)
        check(arriving.trustRequest == nil,
              "nor does the window opening again")
        guard let postponed = arriving.pendingTrustRequests.first else {
            fail("the postponed request is still pending")
        }
        arriving.showTrustRequest(postponed)
        check(arriving.trustRequest?.trustID == trustID,
              "Pair… raises the postponed question on request")
        arriving.dismissTrustRequest()
        arriving.apply(requestReply)
        check(arriving.trustRequest?.trustID == trustID,
              "and, asked again, it is back under the window's own rule")

        // The card and the menu name the same question, and the card's
        // verb is the decision rather than a Connect… that would start a
        // second transaction over this one.
        guard let card = arriving.macCards.first(where: {
            $0.trustID == trustID
        }) else {
            fail("the request fixture makes a card for the Mac asking")
        }
        check(card.kind == .pending && card.offersTrustRequest &&
                !card.offersTrustResume && !card.canTrust &&
                card.pendingStateLine == "Wants to pair with this Mac" &&
                card.pairingCode == expected,
              "the card of a Mac asking to trust this one leads with the question and its code")

        // Trust answers it through the Agent's approve verb, and the
        // status the reply carries no longer lists the request.
        let approving = TrustAnswerProbe()
        let approver = requestedStore(approving)
        approver.windowVisibilityChanged(to: true)
        approving.answer(with: trustActivated(untrusted, at: now))
        await approver.approveTrustRequest(request)
        check(approving.approved == [trustID] && approving.declined == [] &&
                approver.trustRequest == nil &&
                approver.pendingTrustRequests.isEmpty &&
                approver.menuBarBadgeSystemImage == nil &&
                approver.snapshot.trustedMacs.first?.state == .active &&
                approver.sheetActionError == nil,
              "Pair approves the epoch, retires the sheet, and takes the badge with it")

        // Don't Trust asks nothing further: the sheet showed the code and
        // said what a mismatch means, and the Agent aborts the epoch
        // rather than revoking a trust that never existed.
        let declining = TrustAnswerProbe()
        let decliner = requestedStore(declining)
        decliner.windowVisibilityChanged(to: true)
        declining.answer(with: withoutTrustedPeers(untrusted))
        await decliner.declineTrustRequest(request)
        check(declining.declined == [trustID] && declining.approved == [] &&
                decliner.trustRequest == nil &&
                decliner.pendingTrustRequests.isEmpty &&
                decliner.snapshot.trustedMacs.isEmpty &&
                decliner.sheetActionError == nil,
              "Decline aborts the epoch through the decline verb, with no second alert")

        // One press lands once. The epoch stays prepared until the other
        // Mac commits, so the five-second poll would raise the same
        // question over the answer the user just gave.
        let racing = TrustAnswerProbe()
        let pressedTwice = requestedStore(racing)
        pressedTwice.windowVisibilityChanged(to: true)
        racing.hold()
        let firstPress = Task { await pressedTwice.approveTrustRequest(request) }
        try await waitUntil(racing.isHolding, "the held approve call starts")
        pressedTwice.apply(requestReply)
        check(pressedTwice.trustRequest == nil,
              "the status that repeats a request being answered raises no sheet over the answer")
        pressedTwice.showTrustRequest(request)
        check(pressedTwice.trustRequest == nil,
              "and the menu bar cannot ask it again while the answer is in flight")
        racing.answer(with: trustActivated(untrusted, at: now))
        racing.release()
        await firstPress.value
        check(racing.approved == [trustID],
              "and the request reaches the Agent exactly once")

        // An answer the Agent refused leaves the request pending and the
        // badge counting: the refusal is the window's alert, and the menu
        // bar's Trust… is where the question is picked up again.
        let refusing = TrustAnswerProbe()
        let refused = requestedStore(refusing)
        refused.windowVisibilityChanged(to: true)
        refusing.answer(with: RotorFSServiceReply(
            success: false,
            message: "RotorFS’s background service isn’t listening for other computers, so the pairing request can’t be answered here.",
            status: requestReply.status))
        await refused.approveTrustRequest(request)
        check(refused.trustRequest == nil &&
                refused.sheetActionError?.step == "peer_trust_request" &&
                refused.sheetActionError?.message ==
                    "RotorFS’s background service isn’t listening for other computers, so the pairing request can’t be answered here." &&
                refused.sheetActionError?.recovery ==
                    "Resolve the service issue, then answer the request again." &&
                refused.pendingTrustRequests.count == 1 &&
                refused.menuBarBadgeSystemImage ==
                    RotorFSUIStore.pendingTrustRequestBadgeSystemImage,
              "an answer the Agent refused reports on the window and leaves the question standing")
        // The refusal is the window's alert, so it holds the window as the
        // sheets and the confirmations do: nothing begins over it, and the
        // status that repeats the question raises no sheet over it.
        refused.beginRemoveShare(refused.snapshot.shares[0])
        refused.apply(requestReply)
        check(refused.windowModalActionReason ==
                RotorFSUIStore.windowModalConnectReason &&
                !refused.canBeginShareFolder &&
                refused.destructiveConfirmation == nil &&
                refused.trustRequest == nil,
              "the refusal holds the window: no flow begins over it, and the repeated request waits behind it")
        refused.dismissSheetActionError()
        check(refused.trustRequest?.trustID == trustID,
              "and reading the refusal gives the window back to the question")

        // A refusal that said what to do keeps its own recovery. The
        // volume fence asks for an eject, and that sentence under a
        // recovery about the service would send the reader looking for
        // the wrong thing.
        let fencedVolume = RotorFSPeerTrustPreviousVolumeMounted(
            volumeName: "media")
        let fencing = TrustAnswerProbe()
        let fencedAnswer = requestedStore(fencing)
        fencedAnswer.windowVisibilityChanged(to: true)
        fencing.answer(with: RotorFSServiceReply(
            success: false, message: fencedVolume.message,
            status: requestReply.status, recovery: fencedVolume.recovery))
        await fencedAnswer.approveTrustRequest(request)
        check(fencedAnswer.sheetActionError?.message ==
                fencedVolume.message &&
                fencedAnswer.sheetActionError?.recovery ==
                    fencedVolume.recovery &&
                fencedAnswer.pendingTrustRequests.count == 1,
              "the Agent's refusal reached the window without the eject it asks for")

        let copiedRefusal = fencedAnswer.sheetActionError?.publicReport(build: "test-build", localMac: "Local Mac")
        check(copiedRefusal?.mac == fencedAnswer.pendingTrustRequests.first?.displayName &&
              copiedRefusal?.mac != "Local Mac" && copiedRefusal?.route == "Thunderbolt",
              "the refused trust answer retains the requesting Mac and cable in its copied report")

        // A trust inventory the last status could not vouch for says
        // nothing about now: the request may have been answered or
        // withdrawn during the outage. A stale inventory raises no sheet
        // and takes an open one down.
        let unvouched = requestedStore()
        unvouched.applyServiceFailure("The service went away.")
        unvouched.windowVisibilityChanged(to: true)
        check(unvouched.trustRequest == nil,
              "a request the last status could not vouch for raises no sheet")
        let losing = requestedStore()
        losing.windowVisibilityChanged(to: true)
        check(losing.trustRequest != nil,
              "the decision sheet is up before the service goes away")
        losing.applyServiceFailure("The service went away.")
        check(losing.trustRequest == nil,
              "a service outage takes the decision sheet down with the inventory it vouched for")

        // The request withdrawn while the sheet is up — the other Mac
        // cancelled, quit, or unplugged, and the responder withdrew it —
        // leaves nothing to answer, so the sheet goes rather than holding
        // the window over a question nobody is asking.
        let withdrawn = requestedStore()
        withdrawn.windowVisibilityChanged(to: true)
        check(withdrawn.trustRequest != nil,
              "the decision sheet is up before the request is withdrawn")
        withdrawn.apply(withoutTrustedPeers(untrusted))
        check(withdrawn.trustRequest == nil &&
                withdrawn.windowModalActionReason == nil,
              "a request withdrawn while the sheet is up takes the sheet with it")

        // An epoch that stops being the question this Mac owes is the same
        // thing: approved here and waiting for the other Mac to commit, it
        // is no longer a question at all.
        let approved = requestedStore()
        approved.windowVisibilityChanged(to: true)
        approved.apply(trustPending(
            untrusted, approval: nil,
            createdAt: now.addingTimeInterval(-5)))
        check(approved.trustRequest == nil &&
                approved.pendingTrustRequests.isEmpty &&
                approved.menuBarBadgeSystemImage == nil,
              "an epoch nobody is waiting on here is no longer a question")

        // The window going away takes the sheet with it — closed,
        // miniaturised, or hidden with the app, which is one setter and
        // one answer — and the question is still pending for the next
        // window, and for the menu bar's Trust… in between.
        let closing = requestedStore()
        closing.windowVisibilityChanged(to: true)
        check(closing.trustRequest != nil,
              "the decision sheet is up before the window closes")
        closing.windowVisibilityChanged(to: false)
        check(closing.trustRequest == nil &&
                closing.windowModalActionReason == nil &&
                closing.pendingTrustRequests.count == 1,
              "the window closing takes the decision sheet with it and answers nothing")
        guard let waiting = closing.pendingTrustRequests.first else {
            fail("the closed store still has the request waiting")
        }
        check(closing.trustRequestActionReason(for: waiting) == nil,
              "the menu bar's Pair… is live while the window asks nothing else")
        // The menu opens the window first and the visibility signal follows a
        // moment later, so the press presents the question rather than
        // waiting for the window to report itself.
        closing.showTrustRequest(waiting)
        check(closing.trustRequest?.trustID == trustID,
              "Pair… presents the question on the window the menu has just opened")
        check(closing.trustRequestActionReason(for: waiting) == nil,
              "and stays live over its own sheet, where the press only brings the window forward")
        closing.dismissTrustRequest()
        closing.windowVisibilityChanged(to: true)
        check(closing.trustRequest?.trustID == trustID,
              "a window closed on rather than answered is offered the question again")

        // The menu bar's Trust… on a window that is asking something else
        // carries the store's reason, as Connect… does.
        let busy = requestedStore()
        busy.windowVisibilityChanged(to: true)
        busy.dismissTrustRequest()
        guard let share = busy.snapshot.shares.first else {
            fail("the catalog fixture carries one local share")
        }
        busy.beginRemoveShare(share)
        guard let queued = busy.pendingTrustRequests.first else {
            fail("the busy store still has the request waiting")
        }
        check(busy.trustRequestActionReason(for: queued) ==
                RotorFSUIStore.windowModalConnectReason,
              "Pair… over a window asking something else carries the store's reason")
        busy.showTrustRequest(queued)
        check(busy.trustRequest == nil,
              "and presents nothing over it")
    }

    /// The sheet that answers a request is the window's, so a request that
    /// arrives with no window asks for one, the way macOS puts a sign-in
    /// code or a pairing request on screen. It asks once per epoch per
    /// launch: a window the user closed over the question must not be pulled
    /// back up under them five seconds later, and the badge and the menu
    /// bar's request line carry it from there.
    private static func testTrustRequestAsksForTheWindow() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let untrusted = try catalogServiceReply()
        // A counter the store writes and the checks read. It is a class so
        // the escaping closure the store keeps shares one box with the test
        // rather than capturing a copy of a local.
        final class Requests {
            var count = 0
        }
        let requests = Requests()

        func requestedStore() -> RotorFSUIStore {
            let store = stubbedStore()
            store.catalogClock = { now }
            store.requestWindow = { requests.count += 1 }
            store.apply(withoutTrustedPeers(untrusted))
            store.apply(trustPending(
                untrusted, approval: .awaitingLocalApproval,
                createdAt: now.addingTimeInterval(-5)))
            return store
        }

        let asking = requestedStore()
        check(requests.count == 1 && asking.trustRequest == nil,
              "a request that arrives with no window asks for one")
        // The five-second poll repeats the same status until somebody
        // answers; one window is asked for, not one per poll.
        asking.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 1,
              "the status that repeats the same request does not ask again")
        asking.windowVisibilityChanged(to: true)
        check(asking.trustRequest?.trustID == trustID && requests.count == 1,
              "the window that opens is handed the question it was opened for")
        // Closed with Cmd-W over the sheet, without answering: the request
        // is still pending and still badged, and the window is not pulled
        // back up under the user at the next poll.
        asking.windowVisibilityChanged(to: false)
        asking.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 1 && asking.trustRequest == nil &&
                asking.pendingTrustRequests.count == 1 &&
                asking.menuBarBadgeSystemImage ==
                    RotorFSUIStore.pendingTrustRequestBadgeSystemImage,
              "a window closed over the decision sheet is not opened again for the same request")
        // A later epoch is a different question and asks for its own
        // window: the bound is per epoch, not per Mac.
        requests.count = 0
        asking.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now, id: uuid(77)))
        check(requests.count == 1 &&
                asking.pendingTrustRequests.first?.trustID == uuid(77),
              "a later request from the same Mac asks for a window of its own")

        // With a window already on screen there is nothing to ask for: the
        // sheet is raised on the window that is there.
        requests.count = 0
        let watching = stubbedStore()
        watching.catalogClock = { now }
        watching.requestWindow = { requests.count += 1 }
        watching.apply(withoutTrustedPeers(untrusted))
        watching.windowVisibilityChanged(to: true)
        watching.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 0 &&
                watching.trustRequest?.trustID == trustID,
              "a window already on screen presents the question rather than asking for a window")
        // And the sheet having been on screen once is what the window is
        // asked for at most once by: a window the user opened and then closed
        // over the sheet is no more pulled back up under them than one
        // opened for the request.
        watching.windowVisibilityChanged(to: false)
        watching.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 0 && watching.trustRequest == nil &&
                watching.pendingTrustRequests.count == 1,
              "a window opened by hand and closed over the decision sheet is not opened again for that request")

        // A trust inventory the last status could not vouch for says
        // nothing about now, so it neither raises a sheet nor opens a
        // window for one.
        requests.count = 0
        let stale = requestedStore()
        requests.count = 0
        stale.applyServiceFailure("The service went away.")
        check(requests.count == 0 && stale.trustRequest == nil,
              "a status the Agent could not vouch for asks for no window")

        // A window that is already asking something else — here its own
        // Trust sheet, over a different Mac — is not fronted onto a
        // question it could not present. The next status finds it again
        // once the window is free.
        requests.count = 0
        let asked = stubbedStore()
        asked.catalogClock = { now }
        asked.requestWindow = { requests.count += 1 }
        asked.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
            observedAt: ContinuousClock().now)
        asked.apply(withoutTrustedPeers(untrusted))
        guard let peer = asked.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        asked.beginPairing(with: peer)
        asked.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 0 && asked.pairing != nil,
              "a window already asking something else is not opened onto a request")
        asked.cancelPairing()
        check(requests.count == 1,
              "the window freed is asked for then, rather than at the next status")
        asked.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            createdAt: now.addingTimeInterval(-5)))
        check(requests.count == 1,
              "and the status that follows does not ask a second time for the same epoch")
    }

    /// One window presents one thing, and no alert appears over a sheet, so
    /// a request that arrives while the window is asking something else
    /// raises no sheet then. Every path that gives the window back asks the
    /// deferred question again, and the sheet appears the moment the
    /// window is free rather than at the next five-second status.
    private static func testDeferredTrustRequestIsAskedAgainWhenTheWindowIsFree() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 200_000)
        let untrusted = try catalogServiceReply()

        /// A window that is on screen, with a Mac on the cable to open the
        /// Trust sheet over. That Mac is not the one the request comes
        /// from, so the status that carries the request neither closes the
        /// Trust sheet nor is answered by this Mac's own press: the
        /// question is deferred rather than swallowed.
        func deferringStore() -> RotorFSUIStore {
            let store = stubbedStore()
            store.catalogClock = { now }
            store.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            store.apply(withoutTrustedPeers(untrusted))
            store.windowVisibilityChanged(to: true)
            return store
        }

        func cabledPeer(
            _ store: RotorFSUIStore
        ) -> RotorFSPhysicalPeerPresentation {
            guard let peer = store.snapshot.physicalPeers.first else {
                fail("the discovery fixture maps one peer")
            }
            return peer
        }

        func requested(_ store: RotorFSUIStore) {
            store.apply(trustPending(
                untrusted, approval: .awaitingLocalApproval,
                createdAt: now.addingTimeInterval(-2)))
        }

        // The sheet: the request lands under this Mac's own Trust sheet
        // over another Mac, and Cancel is what frees the window.
        let sheeted = deferringStore()
        sheeted.beginPairing(with: cabledPeer(sheeted))
        check(sheeted.pairing != nil,
              "the pairing sheet is up before the request arrives")
        requested(sheeted)
        check(sheeted.trustRequest == nil && sheeted.pairing != nil &&
                sheeted.pendingTrustRequests.count == 1,
              "a request that lands under the pairing sheet raises no second sheet, and is not lost")
        sheeted.cancelPairing()
        check(sheeted.pairing == nil &&
                sheeted.trustRequest?.trustID == trustID,
              "cancelling the pairing sheet asks the waiting question again, without another status")

        // An alert of the window's own holds it the same way, and its
        // Cancel gives the window back the same way.
        let confirming = deferringStore()
        guard let share = confirming.snapshot.shares.first else {
            fail("the catalog fixture carries one local share")
        }
        confirming.beginRemoveShare(share)
        check(confirming.destructiveConfirmation != nil,
              "the Remove Share confirmation is up before the request arrives")
        requested(confirming)
        check(confirming.trustRequest == nil &&
                confirming.pendingTrustRequests.count == 1,
              "a request that lands under one of the window's alerts raises no sheet over it")
        confirming.cancelDestructiveConfirmation()
        check(confirming.trustRequest?.trustID == trustID,
              "answering the alert asks the waiting question again")

        // The failure a confirmed verb leaves behind is the window's too:
        // the alert is gone, but its refusal is still to be read, and the
        // question waits for that rather than covering it.
        let refused = deferringStore()
        guard let refusedShare = refused.snapshot.shares.first else {
            fail("the catalog fixture carries one local share")
        }
        let other: RotorFSAccess =
            refusedShare.access == .readOnly ? .readWrite : .readOnly
        try await whileServiceActionIsHeld(refused) {
            await refused.applyAccessChange(refusedShare, to: other)
        }
        check(refused.sheetActionError?.code == "service_busy" &&
                refused.accessChange == nil,
              "the refused Change Access leaves its failure on the window")
        requested(refused)
        check(refused.trustRequest == nil &&
                refused.pendingTrustRequests.count == 1,
              "a request that lands while a failure is still to be read raises no sheet over it")
        refused.dismissSheetActionError()
        check(refused.trustRequest?.trustID == trustID,
              "reading the failure gives the window back, and the question is asked again")
    }

    /// The Mac that presses Trust waits for the other one. Its own epoch
    /// carries the mark while the person there decides, which is what the
    /// sheet reads its waiting phase from — the Agent's verb does not
    /// return until the answer lands. Cancel stays live through the wait,
    /// a Don't Trust at the other Mac and a request nobody answered in
    /// time each come back with their own sentence and a Retry, and two
    /// people pressing Trust at once do not end up holding each other's
    /// sheet.
    private static func testTrustWaitsForThePeerToConfirm() async throws {
        let untrusted = try catalogServiceReply()

        func pressingStore() -> RotorFSUIStore {
            let store = stubbedStore()
            store.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            store.apply(withoutTrustedPeers(untrusted))
            store.windowVisibilityChanged(to: true)
            return store
        }

        func press(_ store: RotorFSUIStore) {
            guard let peer = store.snapshot.physicalPeers.first else {
                fail("the discovery fixture maps one peer")
            }
            store.beginPairing(with: peer)
            store.trust()
        }

        // The verb is in flight and the epoch this Mac prepared says who
        // it is waiting for, so the sheet says it too.
        let probe = TrustProbe()
        let waiting = pressingStore()
        waiting.trustPeerCall = { _, _, call in try probe.trust(call) }
        press(waiting)
        guard let inFlight = waiting.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(probe.isHolding, "the held trust call starts")
        check(waiting.pairing?.phase == .trusting,
              "the sheet is trusting while the verb runs and nothing has been prepared")
        waiting.apply(trustPending(
            untrusted, approval: .awaitingRemoteApproval,
            displayName: "MacBook", fingerprint: fingerprint("e")))
        guard let sheet = waiting.pairing else {
            fail("the waiting sheet is still up")
        }
        check(sheet.phase == .waitingForPeer && sheet.isTrusting &&
                !sheet.canTrust &&
                sheet.waitingNotice ==
                    "Waiting for MacBook to confirm. Compare the codes.",
              "this Mac's own awaiting-remote epoch turns the sheet into the wait, with Pair disabled")
        guard let card = waiting.macCards.first(where: {
            $0.fingerprint == fingerprint("e")
        }) else {
            fail("the waiting epoch makes a card")
        }
        check(card.pendingStateLine == "Waiting for MacBook" &&
                !card.offersTrustResume && !card.offersTrustRequest &&
                !card.canTrust,
              "and its card says who it is waiting for and offers no verb")
        // Cancel is still the cancellation of the call that is running:
        // there is one verb, and it is waiting on a person.
        waiting.cancelPairing()
        await inFlight.value
        check(probe.cancelledHandles == 1 && waiting.pairing == nil,
              "Cancel through the wait cancels the Agent call and closes the sheet")

        // The other Mac pressed Don't Trust. That is not this Mac's
        // failure, so the sentence is the other Mac's own and Retry starts
        // the sheet again with the code still on it.
        for (code, message, recovery) in [
            (
                "peer_trust_declined",
                "MacBook did not pair with this Mac.",
                "Ask the person at MacBook and try again."
            ),
            (
                "peer_trust_approval_timeout",
                "MacBook did not confirm in time.",
                "Ask the person at MacBook and try again."
            ),
        ] {
            let answered = pressingStore()
            answered.trustPeerCall = { _, _, _ in
                throw RotorFSCommandError(
                    code: code, step: "peer_trust",
                    message: message, recovery: recovery)
            }
            press(answered)
            guard let task = answered.pairingTask else {
                fail("Pair starts the Agent call (\(code))")
            }
            await task.value
            check(answered.pairing?.error?.code == code &&
                    answered.pairing?.error?.message == message &&
                    answered.pairing?.error?.recovery == recovery,
                  "the other Mac's answer reaches the sheet as its own sentence (\(code))")
            // The failure asked the Agent for a status, which no test
            // process can answer; the inventories it stales are what the
            // card's own Trust rule reads, so they are given back before
            // Retry is asked for the sheet the user would see.
            answered.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            answered.apply(withoutTrustedPeers(untrusted))
            answered.retryPairing()
            check(answered.pairing?.phase == .ready &&
                    answered.pairing?.canTrust == true,
                  "and Retry offers Pair again with the code still on the sheet (\(code))")
        }

        // Both people pressed Trust over the same code. The person here
        // has already answered — that is what the press was — so the
        // mirror request is approved rather than put in front of them
        // behind their own sheet, which is how two Macs would otherwise
        // wait for each other until both requests expired.
        let mirrorProbe = TrustProbe()
        let answers = TrustAnswerProbe()
        let mirroring = pressingStore()
        mirroring.trustPeerCall = { _, _, call in try mirrorProbe.trust(call) }
        mirroring.approveTrustRequestCall = { try answers.approve($0) }
        mirroring.declineTrustRequestCall = { try answers.decline($0) }
        answers.answer(with: trustActivated(
            untrusted, at: Date(timeIntervalSinceReferenceDate: 1),
            fingerprint: fingerprint("e")))
        press(mirroring)
        guard let mirrored = mirroring.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(mirrorProbe.isHolding, "the held trust call starts")
        mirroring.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            fingerprint: fingerprint("e")))
        // The answer runs on a task after the pass, applies the Agent's
        // reply and then records the approval: that record is what says
        // the answer is over.
        guard let asking = mirroring.pendingTrustRequests.first?.displayName else {
            fail("the mirror fixture is one pending request")
        }
        let recordedBeforeMirror = mirroring.activity.count
        check(mirroring.mirroredTrustAnswers == 1,
              "the pass starts the press's one mirror answer")
        try await waitUntil(
            mirroring.activity.count > recordedBeforeMirror,
            "the mirror's answer reaches the activity log")
        check(answers.approved == [trustID] &&
                mirroring.activity.first?.message ==
                    "Approved \(asking)’s request.",
              "the mirror of this Mac's own press is approved without asking")
        check(mirroring.trustRequest == nil,
              "and no decision sheet is raised behind the pairing sheet")
        mirroring.cancelPairing()
        await mirrored.value

        // A mirror the Agent refused takes no alert. It is answered under
        // this Mac's own Trust sheet, and no alert appears over a sheet:
        // one set behind it would say nothing to the person and hold the
        // window modal with nothing on screen to dismiss. The activity log
        // carries the refusal and the question itself stays pending.
        let refusedMirror = TrustAnswerProbe()
        let refusing = pressingStore()
        let pendingMirror = trustPending(
            untrusted, approval: .awaitingLocalApproval,
            fingerprint: fingerprint("e"))
        refusing.trustPeerCall = { _, _, call in try mirrorProbe.trust(call) }
        refusing.approveTrustRequestCall = { try refusedMirror.approve($0) }
        refusedMirror.answer(with: RotorFSServiceReply(
            success: false,
            message: "RotorFS’s background service isn’t listening for other computers, so the pairing request can’t be answered here.",
            status: pendingMirror.status))
        press(refusing)
        guard let refusedTask = refusing.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(mirrorProbe.isHolding, "the held trust call starts")
        refusing.apply(pendingMirror)
        // The answer runs on a task after the pass, and records its
        // outcome once the Agent call has come back: that record is what
        // says the answer is over.
        let recordedBeforeAnswer = refusing.activity.count
        check(refusing.mirroredTrustAnswers == 1,
              "the pass starts the press's one mirror answer")
        try await waitUntil(
            refusing.activity.count > recordedBeforeAnswer,
            "the refused mirror's answer reaches the activity log")
        check(refusedMirror.approved == [trustID],
              "the mirror of this Mac's own press is attempted")
        check(refusing.sheetActionError == nil &&
                refusing.pairing != nil &&
                refusing.trustRequest == nil,
              "a refused mirror raises no alert under the pairing sheet it was answered beneath")
        check(refusing.activity.first?.message ==
                "Answering the pairing request failed: RotorFS’s background service isn’t listening for other computers, so the pairing request can’t be answered here.",
              "and the refusal is the activity log's to carry")
        // The press answers once. The refusal leaves the request pending,
        // and every poll behind the sheet would otherwise send the same
        // answer again for as long as the sheet stood. Each pass decides
        // within `apply` whether to answer, so the count of answers
        // started says what the polls did as soon as they return.
        for _ in 0..<3 { refusing.apply(pendingMirror) }
        check(refusing.mirroredTrustAnswers == 1 &&
                refusedMirror.approved == [trustID] &&
                refusing.pendingTrustRequests.count == 1,
              "and the polls behind the sheet do not answer it again, with the question still standing")
        refusing.cancelPairing()
        await refusedTask.value

        // A mirror the Agent is bound to refuse is not answered at all:
        // a folder from that Mac's revoked epoch is still mounted here,
        // and the press carries one answer, which belongs to the status
        // after the eject rather than to a refusal.
        guard let askedPeer = pendingMirror.status.trustedPeers?.first else {
            fail("the mirror fixture carries the epoch being asked about")
        }
        let strandedEpoch = RotorFSTrustedPeer(
            id: uuid(46), displayName: askedPeer.displayName,
            fingerprint: askedPeer.fingerprint, state: .revoked,
            createdAt: Date(timeIntervalSinceReferenceDate: -500),
            activatedAt: Date(timeIntervalSinceReferenceDate: -400),
            revokedAt: Date(timeIntervalSinceReferenceDate: -100),
            remoteRevocationAcknowledgedAt: nil,
            routeHints: askedPeer.routeHints,
            hardwareModel: askedPeer.hardwareModel,
            catalog: nil, pendingApproval: nil)
        let strandedMount = RotorFSServiceConnectionStatus(
            connection: RotorFSConnectionRecord(
                id: uuid(47), peerTrustID: strandedEpoch.id,
                remoteShareID: uuid(4),
                cachedPeerName: askedPeer.displayName,
                cachedShareName: "media", cachedPort: 19_822,
                mountPath: "/Volumes/media", mounted: true,
                cachedAccess: .readOnly,
                catalogObservedAt: Date(timeIntervalSinceReferenceDate: -300),
                trustState: "revoked", runtimeTransport: nil,
                routeClass: nil),
            state: .failed, processIdentifier: nil, detail: nil)
        let fencedMirrorStatus = RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    pendingMirror.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: pendingMirror.status.identity,
                discoveryAvailable: pendingMirror.status.discoveryAvailable,
                trustedPeers: [strandedEpoch] +
                    (pendingMirror.status.trustedPeers ?? []),
                peerControl: pendingMirror.status.peerControl,
                shares: pendingMirror.status.shares,
                connections: [strandedMount]))
        let fencedMirrorAnswers = TrustAnswerProbe()
        let fencedMirror = pressingStore()
        fencedMirror.trustPeerCall = { _, _, call in try mirrorProbe.trust(call) }
        fencedMirror.approveTrustRequestCall = {
            try fencedMirrorAnswers.approve($0)
        }
        press(fencedMirror)
        guard let fencedMirrorTask = fencedMirror.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(mirrorProbe.isHolding, "the held trust call starts")
        for _ in 0..<3 { fencedMirror.apply(fencedMirrorStatus) }
        check(fencedMirror.mirroredTrustAnswers == 0 &&
                fencedMirrorAnswers.approved.isEmpty &&
                fencedMirror.pendingTrustRequests.first?.canApprove == false &&
                fencedMirror.pendingTrustRequests.count == 1,
              "the mirror spent its one answer on a request the Agent would refuse")
        // The eject is what settles it: the status that carries no volume
        // is the one the mirror answers.
        fencedMirrorAnswers.answer(with: trustActivated(
            untrusted, at: Date(timeIntervalSinceReferenceDate: 1),
            fingerprint: fingerprint("e")))
        fencedMirror.apply(pendingMirror)
        check(fencedMirror.mirroredTrustAnswers == 1,
              "the status after the eject starts the mirror's one answer")
        try await waitUntil(
            fencedMirrorAnswers.approved == [trustID],
            "the mirror answers the request the eject gave back")
        fencedMirror.cancelPairing()
        await fencedMirrorTask.value

        // A request from a different Mac is not the mirror of anything:
        // the press said nothing about that Mac, so the question waits for
        // the window rather than being answered by it.
        let elsewhere = TrustAnswerProbe()
        let unrelated = pressingStore()
        unrelated.trustPeerCall = { _, _, call in try mirrorProbe.trust(call) }
        unrelated.approveTrustRequestCall = { try elsewhere.approve($0) }
        press(unrelated)
        guard let running = unrelated.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(mirrorProbe.isHolding, "the held trust call starts")
        unrelated.apply(trustPending(
            untrusted, approval: .awaitingLocalApproval,
            fingerprint: fingerprint("c")))
        check(unrelated.mirroredTrustAnswers == 0 &&
                elsewhere.approved.isEmpty &&
                unrelated.pendingTrustRequests.count == 1 &&
                unrelated.trustRequest == nil,
              "a request from another Mac is not answered by a Pair pressed for this one")
        unrelated.cancelPairing()
        await running.value
    }

    /// The Agent's two answers to a trust request, driven without an
    /// Agent: which trust ID each verb was given, a refusal to report, and
    /// a hold so a second press can be attempted while the first is in
    /// flight.
    private final class TrustAnswerProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var approvedIDs: [UUID] = []
        private var declinedIDs: [UUID] = []
        private var reply: RotorFSServiceReply?
        private var holds = false
        private var holding = false

        var approved: [UUID] { lock.withLock { approvedIDs } }
        var declined: [UUID] { lock.withLock { declinedIDs } }
        var isHolding: Bool { lock.withLock { holding } }

        func answer(with reply: RotorFSServiceReply) {
            lock.withLock { self.reply = reply }
        }

        func hold() { lock.withLock { holds = true } }
        func release() { lock.withLock { holds = false } }

        func approve(_ trustID: UUID) throws -> RotorFSServiceReply {
            lock.withLock { approvedIDs.append(trustID) }
            return try answered()
        }

        func decline(_ trustID: UUID) throws -> RotorFSServiceReply {
            lock.withLock { declinedIDs.append(trustID) }
            return try answered()
        }

        private func answered() throws -> RotorFSServiceReply {
            lock.withLock { holding = true }
            defer { lock.withLock { holding = false } }
            RotorFSUIViewTests.block(
                until: { !lock.withLock { holds } },
                "the held answer is released")
            guard let reply = lock.withLock({ self.reply }) else {
                throw RotorFSCommandError(
                    code: "test_unset", step: "peer_trust_request",
                    message: "The test set no reply for the answer.",
                    recovery: "Fix the test.")
            }
            return reply
        }
    }

    /// The catalog fixture with the store's current trusted Macs carried
    /// into status, so an epoch added by hand survives the next `apply`.
    private static func catalogServiceReplyKeepingTrustedMacs(
        _ store: RotorFSUIStore
    ) throws -> RotorFSServiceReply {
        let base = try catalogServiceReply()
        let extra = store.snapshot.trustedMacs.filter {
            $0.fingerprint == fingerprint("e")
        }.map { mac in
            RotorFSTrustedPeer(
                id: mac.id, displayName: mac.displayName,
                fingerprint: mac.fingerprint, state: .revoking,
                createdAt: mac.createdAt, activatedAt: nil, revokedAt: nil,
                remoteRevocationAcknowledgedAt: nil, routeHints: [],
                hardwareModel: nil, catalog: nil)
        }
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: base.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: base.status.identity,
                discoveryAvailable: base.status.discoveryAvailable,
                trustedPeers: (base.status.trustedPeers ?? []) + extra,
                peerControl: base.status.peerControl,
                shares: base.status.shares,
                connections: base.status.connections))
    }

    /// The Trust sheet's Mac leaving the link before Trust is pressed turns
    /// the sheet into its disappeared notice; a later scan does not
    /// silently revive it.
    private static func testPairingPeerDisappears() {
        let store = stubbedStore()
        let start = ContinuousClock().now
        let discovered = physicalPeer(id: uuid(9))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [discovered]), observedAt: start)
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        // The card's Trust rule is the sheet's, and it needs the service
        // and a trust inventory this bare store has not been given.
        store.snapshot.serviceAvailable = true
        store.snapshot.trustInventoryAvailable = true
        store.beginPairing(with: peer)
        check(store.pairing?.phase == .ready && store.pairing?.code == nil &&
                store.pairing?.canTrust == false &&
                store.pairing?.codeInstruction == nil &&
                store.pairing?.codeUnavailableNotice ==
                    "RotorFS is still creating the identity of this Mac. The code appears as soon as it exists.",
              "without an identity the sheet opens, says why it has no code, and waits for it")

        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: start.advanced(by: .seconds(1)))
        check(store.pairing?.phase == .peerDisappeared &&
                store.pairing?.disappearedNotice ==
                    "MacBook is no longer on the cable.",
              "a missing peer turns the pairing sheet into its disappeared notice")

        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [discovered]),
            observedAt: start.advanced(by: .seconds(2)))
        check(store.pairing?.phase == .peerDisappeared,
              "a reappearing peer does not revive the sheet on its own")
        store.cancelPairing()
        check(store.pairing == nil, "the disappeared sheet closes with Cancel")
    }

    /// The trust can arrive without this sheet finishing it: the other Mac
    /// may press Trust first, and a Trust from this Mac may commit the
    /// mutual trust and still end in an error — the catalog fetch after it,
    /// or the reply itself, failing. Whatever phase the sheet is in when
    /// status carries the trust, there is nothing left to verify and
    /// nothing to Try Again, so ready, failed and disappeared sheets all
    /// close. A sheet mid-Trust is the exception: its own task settles it,
    /// and status leaves it alone.
    private static func testStatusTrustClosesThePairingSheet() async throws {
        let untrusted = try catalogServiceReply()
        let trusted = trustingDiscoveredPeer(untrusted)

        func openSheet() -> RotorFSUIStore {
            let store = stubbedStore()
            store.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
                observedAt: ContinuousClock().now)
            store.apply(untrusted)
            guard let peer = store.snapshot.physicalPeers.first else {
                fail("the discovery fixture maps one peer")
            }
            store.beginPairing(with: peer)
            check(store.pairing?.canTrust == true,
                  "the pairing sheet opens ready over the untrusted Mac")
            return store
        }

        let ready = openSheet()
        ready.apply(trusted)
        check(ready.pairing == nil,
              "status listing the sheet's Mac as trusted closes a ready sheet")

        let failed = openSheet()
        failed.pairing?.phase = .failed(RotorFSActionErrorPresentation(
            code: "peer_catalog", step: "peer_trust",
            message: "The folder list could not be read.",
            recovery: "Confirm the cable and try again."))
        failed.apply(trusted)
        check(failed.pairing == nil,
              "a failure raised after the trust committed does not outlive the status that carries the trust")

        let disappeared = openSheet()
        disappeared.pairing?.phase = .peerDisappeared
        disappeared.apply(trusted)
        check(disappeared.pairing == nil,
              "the disappeared notice closes once the Mac is trusted")

        let trusting = openSheet()
        trusting.pairing?.phase = .trusting
        trusting.apply(trusted)
        check(trusting.pairing?.phase == .trusting &&
                trusting.pairing?.peer.id == uuid(9),
              "a sheet mid-Pair is left for its own task to settle")

        // A prepared epoch is the durable first step of a transaction that
        // may still fail; it is not authorization, and a pending card
        // offers no verb, so the sheet stays for Try Again.
        let prepared = trustingDiscoveredPeer(untrusted, state: .prepared)
        let readyOverPrepared = openSheet()
        readyOverPrepared.apply(prepared)
        check(readyOverPrepared.pairing?.phase == .ready,
              "a prepared epoch does not close a ready sheet")
        let failedOverPrepared = openSheet()
        failedOverPrepared.pairing?.phase = .failed(RotorFSActionErrorPresentation(
            code: "peer_prepare_wait", step: "peer_trust",
            message: "The other Mac did not finish preparing.",
            recovery: "Try again."))
        failedOverPrepared.apply(prepared)
        check(failedOverPrepared.pairing?.error != nil,
              "a failure over a prepared epoch keeps the sheet and its Try Again")

        // The race itself: the Agent commits the trust, status carries it
        // while the sheet is mid-Trust, then the call fails (the catalog
        // fetch or the reply). The task asks status and closes the sheet as
        // a success instead of showing a failure over a trusted Mac.
        let committed = openSheet()
        let gate = GatedTrustFailure()
        committed.trustPeerCall = { _, _, _ in try gate.trust() }
        committed.trust()
        guard let task = committed.pairingTask else {
            fail("Pair starts the Agent call")
        }
        committed.apply(trusted)
        check(committed.pairing?.phase == .trusting,
              "status landing mid-Pair leaves the sheet to its task")
        gate.release()
        await task.value
        // The record is the authority on the trust, so it names the Mac:
        // here the advertisement says MacBook and the record says Studio
        // Mac, and one event must not be logged under both names.
        check(committed.pairing == nil &&
                committed.activity.contains {
                    $0.message == "Paired with Studio Mac."
                } &&
                !committed.activity.contains { $0.message == "Paired with MacBook." } &&
                !committed.activity.contains { $0.message.hasPrefix("Pairing failed") },
              "a failure reported after the trust committed closes the sheet as a success, under the trusted record's own name")
    }

    /// A trust call that waits until the test releases it, then fails the
    /// way a lost catalog fetch does.
    private final class GatedTrustFailure: @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        func release() { gate.signal() }
        func trust() throws -> RotorFSTrustResult {
            RotorFSUIViewTests.block(
                on: gate, "the gated trust call is released")
            throw RotorFSCommandError(
                code: "peer_catalog", step: "peer_trust",
                message: "The folder list could not be read.",
                recovery: "Confirm the cable and try again.")
        }
    }

    /// The catalog fixture as status reports it once the discovered Mac is
    /// trusted: the same active trust, carrying the discovery fixture's
    /// fingerprint instead of its own.
    private static func trustingDiscoveredPeer(
        _ reply: RotorFSServiceReply,
        state: RotorFSTrustedPeerState? = nil
    ) -> RotorFSServiceReply {
        guard let peer = reply.status.trustedPeers?.first else {
            fail("the fixture carries one trusted peer")
        }
        let matching = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: fingerprint("e"), state: state ?? peer.state,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: peer.revokedAt,
            remoteRevocationAcknowledgedAt:
                peer.remoteRevocationAcknowledgedAt,
            routeHints: peer.routeHints,
            hardwareModel: peer.hardwareModel, catalog: peer.catalog)
        return RotorFSServiceReply(
            success: reply.success, message: reply.message,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: reply.status.identity,
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: [matching],
                peerControl: reply.status.peerControl,
                shares: reply.status.shares,
                connections: reply.status.connections))
    }

    /// A Trust sheet opened before this Mac's identity exists has no code
    /// and no Trust; it does not need a Cancel and reopen to get them.
    /// Status reporting the identity gives the same sheet the code and
    /// enables Trust, and so does the store's own identity creation; a
    /// sheet that a later status leaves without an identity loses the code
    /// again; and a sheet mid-Trust keeps the code the user verified.
    private static func testPairingSheetFollowsIdentity() async throws {
        let store = stubbedStore()
        let discovered = physicalPeer(id: uuid(9))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [discovered]),
            observedAt: ContinuousClock().now)
        let configured = try catalogServiceReply()
        let missing = withoutIdentity(configured)
        store.apply(missing)
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        let expected = RotorFSPairingCode.derive(fingerprint("a"), peer.fingerprint)
        check(expected != nil, "the fixture fingerprints derive a code")

        store.beginPairing(with: peer)
        check(store.pairing?.phase == .ready && store.pairing?.code == nil &&
                store.pairing?.localFingerprint == nil &&
                store.pairing?.canTrust == false,
              "before the identity exists the sheet opens ready with no code and no Pair")

        store.apply(configured)
        check(store.pairing?.peer.id == peer.id &&
                store.pairing?.phase == .ready &&
                store.pairing?.localFingerprint == fingerprint("a") &&
                store.pairing?.code == expected &&
                store.pairing?.canTrust == true,
              "status reporting the identity gives the open sheet its code and enables Pair")

        store.apply(missing)
        check(store.pairing?.code == nil && store.pairing?.canTrust == false,
              "status losing the identity takes the code back")

        store.apply(configured)
        store.pairing?.phase = .trusting
        store.apply(missing)
        check(store.pairing?.code == expected &&
                store.pairing?.localFingerprint == fingerprint("a"),
              "a sheet mid-Pair keeps the code the user verified")
        store.pairing?.phase = .ready
        store.apply(missing)
        check(store.pairing?.code == nil,
              "once no longer trusting the sheet follows the identity again")
        store.cancelPairing()

        // The store's own identity creation is the other source of the
        // fingerprint: the sheet gets the code as soon as the Agent's
        // creation result lands, before the refresh that follows it.
        let probe = IdentityProbe()
        store.requestIdentityCreation = { try probe.create() }
        store.beginPairing(with: peer)
        check(store.pairing?.code == nil,
              "the sheet reopens without a code while the identity is missing")
        store.ensureIdentity()
        guard let creation = store.identityTask else {
            fail("ensureIdentity creates the missing identity")
        }
        await creation.value
        guard var pairing = store.pairing else {
            fail("the sheet stays open across the identity creation")
        }
        check(probe.creations == 1 &&
                pairing.localFingerprint == fingerprint("a") &&
                pairing.code == expected,
              "the identity the store creates gives the open sheet its code")
        // The refresh after the creation may have failed the sheet for the
        // service; Try Again returns it to ready, where the code now
        // enables Trust.
        pairing.retry()
        check(pairing.phase == .ready && pairing.canTrust,
              "with its code the sheet offers Pair")
    }

    /// Trust runs only while the discovered card would offer it, by the
    /// card's own rule re-derived at the press: a scan gone stale since the
    /// sheet opened, or a service gone away, turns the sheet into its
    /// failure without reaching the Agent, the service reason outranking
    /// the stale one; a Mac gone from the inventory is the disappeared
    /// notice; and the service going away while the sheet is ready fails it
    /// at once. A current scan with the Mac present lets Trust proceed.
    /// The sheet exists to verify one pair of fingerprints, and the Agent's
    /// verb takes a discovery ID that it re-resolves when it runs. So the
    /// sheet holds the discovery ID to the identity the displayed code was
    /// derived from, and a status that could not read this Mac's identity
    /// does not take that code away.
    private static func testPairingSheetPinsTheIdentityItShows() throws {
        let store = stubbedStore()
        let discovered = physicalPeer(id: uuid(9))
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [discovered]))
        store.apply(try catalogServiceReply())
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        store.beginPairing(with: peer)
        let code = store.pairing?.code
        check(code != nil && store.pairing?.canTrust == true,
              "the sheet opens with the code both Macs show")

        // An identity inventory that failed reports no identity at all and
        // says why in presentationError. Keeping it is what leaves the
        // code the user is comparing on the sheet.
        let base = try catalogServiceReply()
        let unreadable = RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: base.status.agentProcessIdentifier,
                inventoryError: nil,
                presentationError: "identity status: the keychain is locked.",
                identity: nil,
                discoveryAvailable: base.status.discoveryAvailable,
                trustedPeers: nil,
                peerControl: base.status.peerControl,
                shares: base.status.shares,
                connections: base.status.connections))
        store.apply(unreadable)
        check(store.pairing?.code == code &&
                store.pairing?.canTrust == true &&
                store.snapshot.identity?.state == .configured &&
                store.setupChecklist.items[2].state == .done,
              "a status whose identity inventory failed keeps the identity it last read, so the sheet keeps its code")

        // The same discovery ID now advertises another identity: that is
        // the substitution the code exists to defeat, not a Mac that left.
        let impostor = RotorFSPhysicalPeer(
            discoveryID: uuid(9), displayName: "MacBook",
            hostName: "macbook.local", address: "fe80::2%en5",
            identityFingerprint: fingerprint("f"), controlPort: 19_819,
            protocolVersion: 2,
            linkLayerAddress: "36:a0:02:0c:0d:40", bridgeMember: "en5",
            rdmaDevice: "rdma_en5", mappingState: .ready,
            disabledReason: nil)
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [impostor]))
        check(store.pairing?.error?.code == "peer_identity_changed" &&
                store.pairing?.canTrust == false &&
                store.pairing?.phase != .peerDisappeared,
              "a discovery ID that changed identity under an open sheet fails it rather than reading as a Mac that left")
        check(store.pairing?.error?.recovery ==
                "Click Try Again to see the new code, then compare it on both computers.",
              "the refusal names the button that shows the new code")

        // Try Again shows the code for the Mac that is there now, which is
        // what the reader compares next; the old code is gone with it. The
        // trusted Macs are readable again first, so the sheet can offer
        // Trust at all.
        store.apply(try catalogServiceReply())
        store.retryPairing()
        let localFingerprint = store.snapshot.identity?.fingerprint
        check(store.pairing?.phase == .ready &&
                store.pairing?.peer.fingerprint == fingerprint("f") &&
                store.pairing?.code != code &&
                store.pairing?.code == localFingerprint.flatMap {
                    RotorFSPairingCode.derive($0, fingerprint("f"))
                } &&
                store.pairing?.canTrust == true,
              "Try Again after a changed identity shows the new Mac's own code")
    }

    /// The request carries exactly what the sheet says. A sheet with one
    /// cable to choose between shows no line and carries no port, so the
    /// Agent pairs over the link it has. A ready sheet follows its own
    /// Mac's card, so a second cable plugged in under it moves the line
    /// under the code before anyone presses Trust; that press carries the
    /// port to the Agent; and a scan that lands while the request is in
    /// flight moves nothing, because the line is then what the request
    /// carries. Either refusal — the Mac has left the port the sheet
    /// named, or a second link appeared under a sheet that named none —
    /// says so in the sheet's own words, and the Retry each offers reads
    /// the card again, so the next press names the link the sheet names
    /// then.
    private static func testPairingSheetFollowsTheCardItPairsOver() async throws {
        let store = stubbedStore()
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), bridgeMember: "en7"),
        ]))
        store.apply(try catalogServiceReply())
        let probe = TrustLinkProbe()
        store.trustPeerCall = { _, expectation, call in
            try probe.trust(expectation, call)
        }
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        store.beginPairing(with: peer)
        let code = store.pairing?.code
        check(code != nil && store.pairing?.peer.bridgeMember == "en7" &&
                store.pairing?.linkLine == nil,
              "the sheet opens over its card's own port, with one cable and nothing to choose between")

        // With nothing to choose between, the sheet names no cable and its
        // press binds none: the Agent is asked for the link it has, and
        // the refusal below cannot follow a line this sheet never showed.
        store.trust()
        guard let unnamed = store.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(probe.isHolding, "the one-link trust call starts")
        check(probe.expectations == [.single],
              "a sheet with one cable to name did not ask for that one link")
        store.cancelPairing()
        await unnamed.value
        check(store.pairing == nil,
              "the cancelled one-link trust closed the sheet")

        // That cancellation asked the Agent for a status no test process
        // can answer, so the inventories the card's Trust rule reads are
        // given back — with the Mac where it was, on one cable — and the
        // sheet is opened over it again.
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [
                physicalPeer(id: uuid(9), bridgeMember: "en7"),
            ]),
            observedAt: ContinuousClock().now)
        store.apply(try catalogServiceReply())
        guard let again = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        store.beginPairing(with: again)
        check(store.pairing?.canTrust == true &&
                store.pairing?.linkLine == nil,
              "the sheet did not come back ready over the one cable it had")

        // A second cable, into a lower-numbered port: one Mac, one card,
        // now that port's and two links. It is the same pairing — the same
        // code — and the line names the cable the Trust would run over.
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), bridgeMember: "en5",
                         portLabel: "Thunderbolt 4", linkCount: 2),
        ]))
        check(store.pairing?.peer.bridgeMember == "en5" &&
                store.pairing?.linkLine == "Pairing over Thunderbolt 4." &&
                store.pairing?.code == code &&
                store.pairing?.canTrust == true,
              "a ready sheet did not follow its Mac's card to the port the pairing would take")

        store.trust()
        guard let inFlight = store.pairingTask else {
            fail("Pair starts the Agent call")
        }
        try await waitUntil(probe.isHolding, "the held trust call starts")
        check(probe.expectations == [.single, .named("en5")],
              "the trust request did not carry the port the sheet named")

        // The Agent is proving en5, so the sheet keeps saying en5: a scan
        // that moves the card back while the request is in flight leaves
        // the line where the request is.
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), bridgeMember: "en7"),
        ]))
        check(store.pairing?.isTrusting == true &&
                store.pairing?.peer.bridgeMember == "en5" &&
                store.pairing?.linkLine == "Pairing over Thunderbolt 4.",
              "the sheet followed a scan while its trust was with the Agent")
        store.cancelPairing()
        await inFlight.value
        check(store.pairing == nil && store.pairingTask == nil,
              "the cancelled trust closed the sheet")

        // The Agent refuses a press whose port its own scan no longer puts
        // the Mac on. Only a sheet that named a port can be refused that
        // way, so this one starts over a Mac on two cables — with no
        // System Settings name for the port it pairs over, the line falls
        // back to the interface. That refusal is the reader's, so the
        // sheet says it in its own words, and the Retry it offers reads
        // the card again: the next press carries the port the sheet names
        // then, which is what the recovery promises.
        let refused = stubbedStore()
        refused.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), bridgeMember: "en7", linkCount: 2),
        ]))
        refused.apply(try catalogServiceReply())
        let gonePort = RefusedTrustProbe(
            message: "The link this sheet named is no longer one this Mac can pair over.",
            recovery: "Try again. The next attempt pairs over the link this Mac has to that Mac now.")
        refused.trustPeerCall = { _, expectation, _ in
            try gonePort.trust(expectation)
        }
        guard let left = refused.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        refused.beginPairing(with: left)
        check(refused.pairing?.linkLine == "Pairing over en7.",
              "the refusable sheet did not name the cable its press binds the trust to")
        refused.trust()
        guard let refusedTrust = refused.pairingTask else {
            fail("Pair starts the Agent call")
        }
        await refusedTrust.value
        check(refused.pairing?.error?.code == "peer_mapping_disabled" &&
                refused.pairing?.error?.message ==
                    "The link this sheet named is no longer one this Mac can pair over." &&
                refused.pairing?.error?.recovery ==
                    "Try again. The next attempt pairs over the link this Mac has to that Mac now.",
              "the refused link does not reach the sheet in its own words")

        // The failure asked the Agent for a status no test process can
        // answer, so the inventories the card's Trust rule reads are given
        // back — with the Mac where the next scan finds it, a second cable
        // into a lower-numbered port.
        refused.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [
                physicalPeer(id: uuid(9), bridgeMember: "en5",
                             portLabel: "Thunderbolt 4", linkCount: 2),
            ]),
            observedAt: ContinuousClock().now)
        refused.apply(try catalogServiceReply())
        refused.retryPairing()
        check(refused.pairing?.phase == .ready &&
                refused.pairing?.canTrust == true &&
                refused.pairing?.linkLine == "Pairing over Thunderbolt 4.",
              "Retry after the refusal does not come back on the link the next attempt would take")
        refused.trust()
        guard let retried = refused.pairingTask else {
            fail("Retry's Pair starts the Agent call")
        }
        await retried.value
        check(gonePort.expectations == [.named("en7"), .named("en5")],
              "Retry's request did not carry the port the sheet named after the scan moved the Mac")

        // The other refusal is the one a sheet with nothing to name can
        // draw: a second cable plugged in between the press and the
        // Agent's own scan folds two links into one card, and the press
        // named neither of them. The Agent refuses rather than proving one
        // of the two, in its own words; Retry reads the card again, which
        // now has two links and so a line, and the next press names the
        // link the pairing takes.
        let appeared = stubbedStore()
        appeared.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), bridgeMember: "en7"),
        ]))
        appeared.apply(try catalogServiceReply())
        let secondLink = RefusedTrustProbe(
            message: "A second link to this Mac appeared while the sheet was open.",
            recovery: "Try again. The sheet then says which link the pairing runs over.")
        appeared.trustPeerCall = { _, expectation, _ in
            try secondLink.trust(expectation)
        }
        guard let alone = appeared.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        appeared.beginPairing(with: alone)
        check(appeared.pairing?.linkLine == nil &&
                appeared.pairing?.linkExpectation == .single,
              "the one-cable sheet did not bind its press to the one link it was opened over")
        appeared.trust()
        guard let refusedSingle = appeared.pairingTask else {
            fail("Pair starts the Agent call")
        }
        await refusedSingle.value
        check(appeared.pairing?.error?.code == "peer_mapping_disabled" &&
                appeared.pairing?.error?.message ==
                    "A second link to this Mac appeared while the sheet was open." &&
                appeared.pairing?.error?.recovery ==
                    "Try again. The sheet then says which link the pairing runs over.",
              "the second link that appeared under the sheet does not reach it in its own words")

        // That failure asked the Agent for a status no test process can
        // answer, so the inventories the card's Trust rule reads are given
        // back — with the Mac on the two cables the Agent's scan found.
        appeared.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [
                physicalPeer(id: uuid(9), bridgeMember: "en5",
                             portLabel: "Thunderbolt 4", linkCount: 2),
            ]),
            observedAt: ContinuousClock().now)
        appeared.apply(try catalogServiceReply())
        appeared.retryPairing()
        check(appeared.pairing?.phase == .ready &&
                appeared.pairing?.canTrust == true &&
                appeared.pairing?.linkLine == "Pairing over Thunderbolt 4.",
              "Retry after the refusal does not say which link the pairing runs over")
        appeared.trust()
        guard let namedAfterRetry = appeared.pairingTask else {
            fail("Retry's Pair starts the Agent call")
        }
        await namedAfterRetry.value
        check(secondLink.expectations == [.single, .named("en5")],
              "the press after Retry did not name the link the sheet then shows")
    }

    /// A row's error is shown on that row and dismissed from it, so an
    /// error for a row the projection no longer produces has nowhere to
    /// live and is dropped rather than kept for the life of the process.
    private static func testRowErrorsDoNotOutliveTheirRows() throws {
        let store = stubbedStore()
        let reply = try catalogServiceReply()
        store.apply(reply)
        store.setFileSystemExtensionState(.requiresApproval)
        let card = store.macCards[0]
        let renders = card.folders[1]
        store.connect(renders, of: card)
        check(store.folderErrors[renders.id] != nil,
              "the refused Connect records its error on the row")

        store.apply(try serviceReply(peerState: "revoked"))
        check(store.macCards.allSatisfy { card in
                  card.folders.allSatisfy { $0.id != renders.id }
              } && store.folderErrors.isEmpty,
              "an error for a row the projection no longer produces is dropped, since nothing could dismiss it")
    }

    private static func testTrustRequiresCurrentEligibility() async throws {
        let store = stubbedStore()
        let discovered = physicalPeer(id: uuid(9))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [discovered]),
            observedAt: ContinuousClock().now)
        store.apply(try catalogServiceReply())
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        let counter = TrustCallCounter()
        store.trustPeerCall = { _, _, _ in try counter.trust() }
        store.beginPairing(with: peer)
        check(store.pairing?.canTrust == true &&
                store.macCards.contains {
                    $0.discoveryID == peer.id && $0.canTrust
                },
              "the pairing sheet opens ready while the card offers Pair")

        store.snapshot.physicalPeerInventoryStale = true
        store.trust()
        check(counter.calls == 0 && store.pairingTask == nil &&
                store.pairing?.error?.step == "peer_trust" &&
                store.pairing?.error?.message ==
                    RotorFSUISnapshot.staleDiscoveryTrustDisabledReason &&
                store.pairing?.error?.recovery ==
                    "Check the Thunderbolt cable, then wait for RotorFS to scan again." &&
                store.macCards.contains {
                    $0.discoveryID == peer.id && !$0.canTrust &&
                        $0.trustDisabledReason ==
                            RotorFSUISnapshot.staleDiscoveryTrustDisabledReason
                },
              "Pair after a stale scan fails the sheet with the card's reason and never calls the Agent")
        store.retryPairing()
        check(store.pairing?.canTrust == false &&
                store.pairing?.error?.message ==
                    RotorFSUISnapshot.staleDiscoveryTrustDisabledReason,
              "Try Again while the scan is still stale fails the sheet again with the current reason")
        store.snapshot.physicalPeerInventoryStale = false
        store.retryPairing()
        check(store.pairing?.canTrust == true, "Try Again returns the sheet to ready once the Mac is eligible again")

        store.applyServiceFailure("The service went away.")
        check(counter.calls == 0 &&
                store.pairing?.error?.message ==
                    RotorFSUISnapshot.serviceUnavailableTrustDisabledReason &&
                store.pairing?.error?.recovery ==
                    "Wait for RotorFS's background service to come back, then try again.",
              "the service going away fails a ready sheet at once")
        // The sheet draws `store.pairing`, not the state it was presented
        // on, so this failed phase is what the user sees: Retry, no Trust.
        check(store.pairing?.canTrust == false &&
                store.pairing?.phase != .ready,
              "the failed sheet the window draws from the store offers no Pair")
        store.trust()
        check(counter.calls == 0 && store.pairing?.error != nil &&
                store.pairingTask == nil,
              "Pair on a failed sheet does nothing")
        store.pairing?.retry()
        store.snapshot.physicalPeerInventoryStale = true
        store.trust()
        check(counter.calls == 0 &&
                store.pairing?.error?.message ==
                    RotorFSUISnapshot.serviceUnavailableTrustDisabledReason,
              "the missing service outranks the stale scan, as on the card")

        store.snapshot.physicalPeerInventoryStale = false
        store.apply(try catalogServiceReply())
        store.pairing?.retry()
        store.snapshot.physicalPeers = []
        store.trust()
        check(counter.calls == 0 && store.pairing?.phase == .peerDisappeared,
              "Pair for a Mac gone from the inventory is the disappeared notice")

        store.cancelPairing()
        store.snapshot.physicalPeers = [peer]
        store.beginPairing(with: peer)
        check(store.pairing?.canTrust == true,
              "a current scan with the Mac present reopens the sheet ready")
        store.trust()
        guard let task = store.pairingTask else {
            fail("Pair with a current scan starts the Agent call")
        }
        await task.value
        check(counter.calls == 1 && store.pairing?.error?.code == "test_refused",
              "Pair with a current scan reaches the Agent once and shows its refusal")
    }

    /// Share Folder… needs the service and this Mac's identity, the thing a
    /// saved share is published under: while the identity is still being
    /// created, failed, or unreadable the button is disabled with its
    /// reason and `beginShareFolder()` opens nothing. The service's
    /// absence disables it without the identity reason, since the
    /// checklist already says so. What the rest of setup does to it is
    /// `testSetupHoldsSharingAndConnecting`'s.
    private static func testShareFolderRequiresIdentity() throws {
        let store = readyStore()
        check(store.canBeginShareFolder &&
                store.shareFolderDisabledReason == nil &&
                store.setupChecklist.mode == .ready,
              "a configured identity on a Mac that is set up lets Share Folder begin")

        for state in [RotorFSIdentityState.notConfigured, .inaccessible,
                      .unavailable] {
            store.snapshot.identity = RotorFSIdentityPresentation(
                state: state, fingerprint: nil, detail: nil)
            store.beginShareFolder()
            check(!store.canBeginShareFolder &&
                    store.shareFolderSheet == nil &&
                    !store.isChoosingShareFolder &&
                    store.shareFolderDisabledReason ==
                        "Share Folder needs the identity of this Mac first.",
                  "an identity that is \(state.rawValue) disables Share Folder with its reason and opens nothing")
        }
        store.snapshot.identity = nil
        store.beginShareFolder()
        check(!store.canBeginShareFolder && store.shareFolderSheet == nil &&
                store.shareFolderDisabledReason != nil,
              "no identity report at all disables Share Folder")

        store.applyServiceFailure("The service went away.")
        check(!store.canBeginShareFolder &&
                store.shareFolderDisabledReason == nil,
              "without the service the checklist explains itself and the button carries no identity reason")

        store.apply(try catalogServiceReply())
        check(store.snapshot.identity?.state == .configured &&
                store.canBeginShareFolder &&
                store.shareFolderDisabledReason == nil,
              "status reporting a configured identity makes Share Folder live again")
        store.shareFolderSheet = RotorFSShareFolderSheetState()
        check(!store.canBeginShareFolder &&
                store.shareFolderDisabledReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "an open sheet holds Share Folder with the modal sentence, not an identity reason")
    }

    /// This Mac's card shows the checklist until every setup item is done,
    /// and the window waits with it. A folder shared then would start
    /// sharing and appear nowhere, so every way to share one is
    /// unavailable or answers in the unfinished item's sentence. Connect,
    /// Connect All and Reconnect need Finder integration, so they are
    /// unavailable with that reason until it is on. Before the service
    /// has answered at all the card says nothing: no welcome, and no
    /// invitation to pair on a Mac whose pairings have not been read.
    private static func testSetupHoldsSharingAndConnecting() throws {
        // A launch, before anything has answered.
        let cold = stubbedStore()
        let coldChecklist = cold.setupChecklist
        check(cold.snapshot.serviceHealth == .checking &&
                coldChecklist.mode == .checking &&
                coldChecklist.headline == "Checking…" &&
                !coldChecklist.headlineNeedsUser &&
                !RotorFSThisMacCard.showsWelcome(
                    coldChecklist, isInUse: false) &&
                cold.macCards.isEmpty,
              "a window that opens before the service has answered shows no welcome and no orange dot")
        // Finder integration can answer first. Its approval is not shown
        // as a first run before the pairings have been read.
        cold.setFileSystemExtensionState(.requiresApproval)
        check(cold.setupChecklist.mode == .checking &&
                !RotorFSThisMacCard.showsWelcome(
                    cold.setupChecklist, isInUse: false),
              "Finder integration answering before the service does not bring the welcome up early")
        // A service that never answers ends the wait: the failure is an
        // answer, and its item carries the way out.
        cold.applyServiceFailure("The RotorFS service is not answering.")
        check(cold.snapshot.serviceHealth != .checking &&
                cold.setupChecklist.mode == .checklist &&
                cold.setupChecklist.items[0].state == .failed &&
                cold.setupChecklist.items[0].remedy == .refresh,
              "a service that fails to answer brings the checklist up with Try Again")

        // A Mac in use for months, after an update turned Finder
        // integration off: its folders and its paired Mac are known, and
        // the card is the checklist all the same.
        let store = stubbedStore()
        store.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        check(store.setupChecklist.mode == .checking &&
                store.canBeginShareFolder &&
                store.folderConnectDisabledReason == nil,
              "while Finder integration is still being checked on a Mac in use the card waits quietly and nothing is refused yet")
        store.setFileSystemExtensionState(.requiresApproval)
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        let finderOff = RotorFSReportCode.rfs122.message
        guard let card = store.macCards.first, card.kind == .trusted,
              let share = store.snapshot.shares.first,
              let open = card.folders.first(where: \.offersConnect) else {
            fail("the idle fixture is one paired Mac with a folder to connect, and a share")
        }
        check(store.setupChecklist.mode == .checklist &&
                store.setupChecklist.blockingItem?.kind ==
                    .finderIntegration &&
                !RotorFSThisMacCard.showsWelcome(
                    store.setupChecklist,
                    isInUse: store.snapshot.hasEverTrustedAMac),
              "with folders shared and a Mac paired, an item that is not done still shows the checklist, and no welcome")

        // The paired Mac's card keeps its folders and Connect All; what
        // would open one in Finder is unavailable, with the reason.
        check(RotorFSMacCard.offersConnectAll(card) &&
                store.finderIntegrationReason == finderOff &&
                store.folderConnectDisabledReason == finderOff,
              "Connect and Connect All are unavailable while Finder integration is off, with the reason to show")
        store.selection = .folder(
            trustID: open.trustID, shareID: open.shareID)
        check(store.selectedFolder?.row == open &&
                !store.isEnabled(.connect) && !store.isEnabled(.connectAll),
              "the Folder and Mac menus hold Connect and Connect All by the same rule")
        store.perform(.connect)
        check(store.pendingFolders.isEmpty && store.folderErrors.isEmpty,
              "a held Connect starts nothing")

        // Sharing a folder, by each way in. The toolbar's button, the
        // File menu's command, the menu bar's item and a folder dropped
        // on the window all read the one predicate and the one reason.
        check(!store.canBeginShareFolder &&
                store.shareFolderDisabledReason == finderOff,
              "Share Folder… is unavailable during setup and says the unfinished item's sentence")
        store.beginShareFolder()
        check(store.shareFolderSheet == nil && !store.isChoosingShareFolder,
              "Share Folder… opens nothing during setup")
        let dropTarget = unspaced(try source("App/UI/RotorFSWindowView.swift"))
        let app = unspaced(try source("App/RotorFSApp.swift"))
        let menu = unspaced(try source("App/UI/RotorFSMenuBarView.swift"))
        check(dropTarget.contains(
                "info.itemProviders(for:[.fileURL]).count==1&&store.canBeginShareFolder") &&
                dropTarget.contains(
                    ".disabled(!store.canBeginShareFolder).rotorFSHelp(store.shareFolderDisabledReason)") &&
                app.contains(".disabled(!store.canBeginShareFolder)") &&
                menu.contains(
                    ".disabled(!store.canBeginShareFolder).rotorFSHelp(store.shareFolderDisabledReason)"),
              "the toolbar's button, the File menu's command, the menu bar's item and a drop on the window all wait on the one predicate")
        // A folder from Finder's Services menu or dropped on the Dock
        // icon arrives before any status on a cold launch, so it is
        // answered once the status is in, on the sheet it reserved.
        let refusal = store.selectedShareFolderRefusal
        check(refusal?.code == "share_not_ready" &&
                refusal?.message == finderOff &&
                refusal?.recovery ==
                    "Finish setting up RotorFS, then choose Share with RotorFS again in Finder.",
              "a folder sent from Finder or dropped on the Dock during setup is refused in the unfinished item's sentence")
        let storeSource = unspaced(try source("App/UI/RotorFSUIStore.swift"))
        let selected = storeSource.components(
            separatedBy: "funcbeginShareFolder(fromurl:URL)->Bool{")
        let selectedBody = selected.count == 2
            ? selected[1].components(separatedBy: "funcapplySelectedShareFolderStatus(")[0]
            : ""
        let statusApplied = selectedBody.range(
            of: "self.applySelectedShareFolderStatus(")
        let refused = selectedBody.range(
            of: "ifletrefusal=self.selectedShareFolderRefusal{throwrefusal}")
        let chosen = selectedBody.range(
            of: "self.applyShareFolderChoice(folder,sheetID:sheet.id)")
        check(app.components(separatedBy: "store.beginShareFolder(from:url)")
                .count == 3 &&
                statusApplied != nil && refused != nil && chosen != nil &&
                statusApplied!.upperBound <= refused!.lowerBound &&
                refused!.upperBound <= chosen!.lowerBound,
              "Finder's service and the Dock both go through the one verb, which refuses after the status is known and before the folder reaches the sheet")

        // The shares keep running, and the menu bar still lists them. In
        // the window their rows are not drawn, so a selection made before
        // the checklist came up names nothing a menu command may act on.
        store.selection = .share(share.id)
        check(store.snapshot.shares.contains(share) &&
                store.selectedShare == nil &&
                !store.isEnabled(.toggleSharing) &&
                !store.isEnabled(.changeAccess) &&
                !store.isEnabled(.removeShare),
              "a share selected before the checklist came up is not acted on from the Folder menu while its row is not drawn")

        // Service trouble that keeps the checklist up while the service
        // runs says its own sentence, since the identity and Finder
        // integration are fine. A denied Local Network permission is the
        // one Try Again cannot clear, so the sentence says where to
        // allow it and the item opens the pane.
        let denied = stubbedStore()
        denied.apply(try catalogServiceReply())
        denied.setFileSystemExtensionState(.enabled)
        denied.snapshot.serviceTrouble = RotorFSLocalNetworkPermission.guidance
        check(denied.snapshot.serviceAvailable &&
                denied.setupChecklist.mode == .checklist &&
                denied.setupChecklist.items[0].detail ==
                    RotorFSLocalNetworkPermission.setupDetail &&
                denied.setupChecklist.items[0].remedy ==
                    .openLocalNetworkSettings &&
                !denied.canBeginShareFolder &&
                denied.shareFolderDisabledReason ==
                    "RotorFS is waiting for Local Network permission." &&
                denied.selectedShareFolderRefusal?.message ==
                    RotorFSLocalNetworkPermission.pendingDiagnosis &&
                denied.folderConnectDisabledReason == nil &&
                RotorFSUIStore.localNetworkSettingsURL?.absoluteString ==
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork",
              "service trouble that holds the checklist up holds Share Folder… with the step's reason, without the instruction for a prompt that a tooltip cannot use, and leaves Connect alone")

        // Finder integration that is unavailable for its own reason says
        // that reason, not the approval sentence.
        store.setFileSystemExtensionState(.unavailable(
            "macOS registered RotorFS from another location."))
        check(store.folderConnectDisabledReason ==
                "macOS registered RotorFS from another location." &&
                store.shareFolderDisabledReason ==
                    "macOS registered RotorFS from another location.",
              "an unavailable Finder integration gives its own detail as the reason")
        // The window's own asking comes first, as on every other button.
        store.setFileSystemExtensionState(.requiresApproval)
        store.shareFolderSheet = RotorFSShareFolderSheetState()
        check(store.folderConnectDisabledReason ==
                RotorFSUIStore.windowModalConnectReason,
              "a window that is asking something gives that as the reason first")
        store.shareFolderSheet = nil

        // Setup finished: everything is live again, selection included.
        store.setFileSystemExtensionState(.enabled)
        check(store.setupChecklist.mode == .ready &&
                store.canBeginShareFolder &&
                store.shareFolderDisabledReason == nil &&
                store.selectedShareFolderRefusal == nil &&
                store.folderConnectDisabledReason == nil &&
                store.finderIntegrationReason == nil &&
                store.selectedShare == share &&
                store.isEnabled(.toggleSharing),
              "once every item is done the shared folders and every verb come back")
        store.selection = .folder(
            trustID: open.trustID, shareID: open.shareID)
        check(store.isEnabled(.connect) && store.isEnabled(.connectAll),
              "and Connect and Connect All with them")

        // The buttons say the reason twice: as a tooltip, and as the
        // VoiceOver hint in place of what the press would do. The menu
        // bar draws no checklist, so it says the reason in a notice with
        // the item's remedy, which opens the window first.
        let rows = unspaced(try source("App/UI/RotorFSRows.swift"))
        let macCard = unspaced(try source("App/UI/RotorFSMacCard.swift"))
        let portsView = unspaced(try source("App/UI/RotorFSPortsView.swift"))
        check(rows.contains(
                #"Button("Connect",action:connect).controlSize(.small).disabled(connectDisabledReason!=nil).rotorFSHelp(connectDisabledReason).accessibilityLabel("Connect\(row.name)").accessibilityHint(connectHint("Opensthefolder"#) &&
                rows.contains(
                    #"Button("Reconnect",action:reconnect).controlSize(.small).disabled(connectDisabledReason!=nil).rotorFSHelp(connectDisabledReason).accessibilityLabel("Reconnect\(row.name)").accessibilityHint(connectHint("#) &&
                rows.contains(
                    #"Button("ReconnectNow",action:reconnect).disabled(connectDisabledReason!=nil).rotorFSHelp(connectDisabledReason).accessibilityHint(connectHint("#) &&
                rows.contains(
                    "privatevarconnectDisabledReason:String?{store.folderConnectDisabledReason}") &&
                rows.contains(
                    "connectDisabledReason.map(RotorFSReportCode.display)??enabledHint") &&
                rows.contains(
                    #"Button("UseFasterLink",action:upgrade).controlSize(.small).disabled(store.windowModalActionReason!=nil)"#),
              "Connect, Reconnect and Reconnect Now are disabled by the one reason and say it as tooltip and hint; Use Faster Link is not held by Finder integration")
        check(macCard.contains(
                ".disabled(store.folderConnectDisabledReason!=nil).rotorFSHelp(store.folderConnectDisabledReason)") &&
                macCard.contains(
                    ".accessibilityHint(store.folderConnectDisabledReason.map(RotorFSReportCode.display)??"),
              "Connect All is disabled by the same reason and says it as tooltip and hint")
        check(menu.contains(
                "}elseifstore.snapshot.serviceHealth!=.checking,letreason=store.finderIntegrationReason{") &&
                menu.contains(
                    "NoticeView(text:reason,isProblem:true,remedy:store.setupChecklist.items.first{$0.kind==.finderIntegration}?.remedy,store:store,openWindow:{openRotorFS()})") &&
                menu.contains(
                    "RotorFSSetupRemedyButton(remedy:remedy,store:store,openWindow:openWindow)"),
              "the menu bar says why Connect is unavailable in a notice, once the service has answered, with the remedy that opens the window first")
        // The waiting card and This Mac's checklist wait on the same fact.
        check(portsView.contains(
                "privatevarplaceholder:someView{ifstore.snapshot.serviceHealth!=.checking{RotorFSOtherMacsPlaceholder("),
              "Other Macs holds back its invitation to pair until the service has answered, as This Mac's card holds back its checklist")
        // What This Mac's card and Other Macs draw before the first
        // answer, in the source, since the captures that show it need a
        // graphic session.
        let thisMac = unspaced(try source("App/UI/RotorFSThisMacCard.swift"))
        let sidebar = unspaced(try source("App/UI/RotorFSPortsView.swift"))
        let checkingCase = thisMac.range(of: "case.checking:")
        let checklistCase = thisMac.range(of: "case.checklist:")
        check(checkingCase != nil && checklistCase != nil &&
                checkingCase!.upperBound <= checklistCase!.lowerBound &&
                thisMac[checkingCase!.upperBound..<checklistCase!.lowerBound]
                    .hasSuffix("EmptyView()") &&
                thisMac.contains(
                    "ifchecklist.mode!=.checking,store.snapshot.offersNotificationAuthorization{") &&
                sidebar.contains(
                    "privatevarplaceholder:someView{ifstore.snapshot.serviceHealth!=.checking{RotorFSOtherMacsPlaceholder("),
              "a card that is still checking draws its header alone, with no notifications offer, and Other Macs draws no invitation until the service has answered")

        // A Mac that shares folders and has never paired is in use too:
        // an item that is not done brings its checklist up, without the
        // first-run welcome, and with a line that says the folders are
        // still shared.
        let base = try catalogServiceReply()
        let sharingOnly = stubbedStore()
        sharingOnly.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: base.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: base.status.identity,
                discoveryAvailable: base.status.discoveryAvailable,
                trustedPeers: [],
                peerControl: base.status.peerControl,
                shares: base.status.shares, connections: [])))
        sharingOnly.setFileSystemExtensionState(.requiresApproval)
        check(!sharingOnly.snapshot.shares.isEmpty &&
                !sharingOnly.snapshot.hasEverTrustedAMac &&
                sharingOnly.macCards.isEmpty &&
                sharingOnly.setupChecklist.mode == .checklist &&
                !RotorFSThisMacCard.showsWelcome(
                    sharingOnly.setupChecklist,
                    isInUse: !sharingOnly.snapshot.shares.isEmpty) &&
                thisMac.contains(
                    "checklist,isInUse:store.snapshot.hasEverTrustedAMac||!store.snapshot.shares.isEmpty||store.macCards.contains{$0.kind!=.discovered})") &&
                thisMac.contains(
                    "RotorFSSetupChecklistView(checklist:checklist,store:store)if!store.snapshot.shares.isEmpty{Text(Self.sharingContinuesLine)") &&
                thisMac.contains(
                    "}elseifchecklist.mode==.checklist,!store.snapshot.shares.isEmpty{parts.append(Self.sharingContinuesLine)}") &&
                RotorFSThisMacCard.sharingContinuesLine ==
                    "Your folders stay shared during setup.",
              "a Mac that shares folders and never paired gets the checklist with no welcome, and the card says its folders stay shared")

        // The service reporting a Local Network denial, and then that it
        // is over, through the status the store applies: the checklist
        // comes up and goes again without a restart.
        func reply(peerControlDetail: String?) -> RotorFSServiceReply {
            RotorFSServiceReply(
                success: true, message: nil,
                status: RotorFSServiceStatus(
                    agentProcessIdentifier: base.status.agentProcessIdentifier,
                    inventoryError: nil, presentationError: nil,
                    identity: base.status.identity,
                    discoveryAvailable: base.status.discoveryAvailable,
                    trustedPeers: base.status.trustedPeers,
                    peerControl: RotorFSServicePeerControlStatus(
                        state: .running,
                        processIdentifier:
                            base.status.peerControl.processIdentifier,
                        detail: peerControlDetail),
                    shares: base.status.shares,
                    connections: base.status.connections))
        }
        let network = stubbedStore()
        network.setFileSystemExtensionState(.enabled)
        network.apply(reply(
            peerControlDetail: RotorFSLocalNetworkPermission.guidance))
        check(network.setupChecklist.mode == .checklist &&
                network.setupChecklist.blockingItem?.kind ==
                    .backgroundSharing &&
                network.setupChecklist.blockingItem?.detail ==
                    RotorFSLocalNetworkPermission.setupDetail,
              "a status that carries the Local Network guidance brings the checklist up with it on Background sharing")
        network.apply(reply(peerControlDetail: nil))
        check(network.setupChecklist.mode == .ready &&
                network.canBeginShareFolder,
              "a status without the guidance, once macOS allows RotorFS, brings the shared folders back")

        // A scan the permission refused is the same step when no listener
        // has reported it: status is silent, and the card must not read
        // Ready on a Mac that can find nobody.
        network.notePhysicalPeerScanFailure(RotorFSCommandError(
            code: "discovery_timeout", step: "peer_discovery",
            message: "The scan timed out.", recovery: "Retry."))
        check(!network.snapshot.physicalPeerScanDeniedLocalNetwork,
              "a scan that failed for another reason raises no Local Network step")
        // The error the Agent's scan sends for the refusal; the trust
        // workflow tests pin that the Product mapping gives this code.
        network.notePhysicalPeerScanFailure(RotorFSCommandError(
            code: "local_network_access_denied", step: "peer_discovery",
            message: RotorFSLocalNetworkPermission.pendingDiagnosis,
            recovery: RotorFSLocalNetworkPermission.pendingAction))
        network.apply(reply(peerControlDetail: nil))
        check(network.snapshot.physicalPeerScanDeniedLocalNetwork &&
                network.snapshot.awaitsLocalNetworkPermission &&
                network.setupChecklist.mode == .checklist &&
                network.setupChecklist.headline == "One step left" &&
                network.setupChecklist.items.count == 3 &&
                network.setupChecklist.blockingItem?.state ==
                    .needsApproval &&
                network.setupChecklist.blockingItem?.detail ==
                    RotorFSLocalNetworkPermission.setupDetail &&
                network.setupChecklist.blockingItem?.remedy ==
                    .openLocalNetworkSettings &&
                network.snapshot.notice ==
                    RotorFSLocalNetworkPermission.setupDetail &&
                network.snapshot.noticeRemedy == .openLocalNetworkSettings,
              "a scan refused for Local Network permission brings the same step up with no listener's word for it")
        // A failure that says nothing of the permission leaves the last
        // answer standing, so the step does not blink for one poll.
        network.notePhysicalPeerScanFailure(RotorFSCommandError(
            code: "discovery_timeout", step: "peer_discovery",
            message: "The scan timed out.", recovery: "Retry."))
        network.apply(reply(peerControlDetail: nil))
        check(network.snapshot.awaitsLocalNetworkPermission,
              "a scan that then fails for another reason keeps the Local Network step")
        network.applyPhysicalPeerDiscovery(physicalDiscovery(peers: []))
        network.apply(reply(peerControlDetail: nil))
        check(!network.snapshot.physicalPeerScanDeniedLocalNetwork &&
                network.setupChecklist.mode == .ready,
              "a scan that runs again clears the step")
        // What refresh() does with the registration and the scan cannot
        // be driven from here, so its statements are pinned as written.
        check(storeSource.contains(
                "case.failure(leterror):snapshot.physicalPeerInventoryStale=snapshot.physicalPeerInventoryAvailablesnapshot.physicalPeerDiscoveryDetail=error.localizedDescriptionnotePhysicalPeerScanFailure(error)") &&
                storeSource.contains(
                    "snapshot.physicalPeerDiscoveryDetail=nilsnapshot.physicalPeerScanDeniedLocalNetwork=falseinvalidateIneligiblePairingPeer()}switchregistrationState{case.requiresApproval:unavailableService(.actionRequired(\"TurnonRotorFSunderBackgroundAppActivityinSystemSettingstoenablebackgroundsharing.\"))return") &&
                !storeSource.contains("scanforThunderboltpeers"),
              "refresh maps the scan's failure through the one rule, writes no scan sentence while the service is not enabled, and names Background App Activity in the approval notice")
        // The approval flag is raised before refresh()'s awaits and
        // lowered only beside the answer that replaces the approval-era
        // snapshot: lowered first, the scan's second or two would show
        // that snapshot as an outage right after the switch was turned on.
        check(storeSource.contains(
                "letregistrationState=registrationStateRead()") &&
                storeSource.contains(
                    "varregistrationStateRead:@Sendable()->RotorFSServiceRegistrationState={RotorFSServiceRegistration.state}") &&
                storeSource.contains(
                    "ifregistrationState==.requiresApproval{snapshot.registrationNeedsApproval=true}") &&
                storeSource.contains(
                    "case.enabled:break}do{letreply=tryawaitTask.detached(priority:.userInitiated){tryRotorFSServiceClient().reload()}.valuesnapshot.registrationNeedsApproval=falseapply(reply)") &&
                storeSource.contains(
                    "}catch{snapshot.registrationNeedsApproval=falseapplyServiceFailure(error)") &&
                storeSource.components(
                    separatedBy: "snapshot.registrationNeedsApproval=false")
                    .count == 5,
              "a registration just allowed keeps the approval-era snapshot whole until the service's first answer")
        check(menu.contains("remedy:store.snapshot.noticeRemedy,") &&
                macCard.contains(
                    "ifscanFailure!=nil,letlocalNetworkStore{RotorFSSetupRemedyButton(remedy:.openLocalNetworkSettings,store:localNetworkStore)") &&
                portsView.contains(
                    "localNetworkStore:store.snapshot.awaitsLocalNetworkPermission?store:nil)"),
              "the menu's notice and the waiting card's scan line carry the step's own button")
    }

    /// A sheet can be open when the checklist comes up: it opened while
    /// RotorFS was still checking Finder integration, or setup was done
    /// and an item was turned off since. Share reads setup again, so the
    /// folder is not shared into a window that would not show it, and Try
    /// Again shares it once setup is finished.
    private static func testShareSheetIsRefusedOnceSetupIsOwed() async throws {
        let store = stubbedStore()
        let probe = ShareCreationProbe()
        store.addShareCall = { id, bookmark, readOnly in
            try probe.add(id, bookmark, readOnly)
        }
        store.apply(try catalogServiceReply())
        check(store.setupChecklist.mode == .checking &&
                store.canBeginShareFolder,
              "the sheet may open while Finder integration is still being checked on a Mac in use")
        store.shareFolderSheet = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/tester/Projects", name: "Projects",
                grant: Data([0x0b])))
        store.setFileSystemExtensionState(.requiresApproval)
        await store.createShareFromSheet()
        check(store.shareFolderSheet?.error?.code == "share_not_ready" &&
                store.shareFolderSheet?.error?.message ==
                    RotorFSReportCode.rfs122.message &&
                store.shareFolderSheet?.error?.recovery ==
                    "Finish setting up RotorFS, then click Try Again." &&
                probe.calls.isEmpty,
              "Share on a sheet that was open when the checklist came up is refused in the unfinished item's sentence, and nothing is asked of the service")
        store.setFileSystemExtensionState(.enabled)
        store.shareFolderSheet?.retry()
        await store.createShareFromSheet()
        check(probe.calls.count == 1,
              "Try Again shares the folder once setup is finished")
    }

    /// A Finder request can arrive before the initial service snapshot.
    /// It owns one ordinary confirmation sheet while preparation runs,
    /// without opening the Agent's chooser or authorizing a share.
    private static func testFinderFolderAdmission() async throws {
        let store = stubbedStore()
        let invalidURL = URL(string: "https://example.invalid/folder")!
        check(store.beginShareFolder(from: invalidURL),
              "Finder can enter before cold-start readiness has arrived")
        guard let sheet = store.shareFolderSheet else {
            fail("Finder reserves a confirmation sheet immediately")
        }
        check(sheet.access == .readOnly && !sheet.canCreate &&
                store.isPreparingSelectedShareFolder &&
                !store.isChoosingShareFolder,
              "Finder preparation keeps read-only default, no usable grant and no Agent chooser")
        check(!store.beginShareFolder(from: invalidURL) &&
                store.shareFolderSheet?.id == sheet.id,
              "a second Finder request cannot replace the pending selection")
        store.chooseShareFolder()
        await store.createShareFromSheet()
        check(!store.isChoosingShareFolder &&
                store.shareFolderSheet?.isCreating == false,
              "Choose and Share cannot bypass pending selection adoption")
        try await waitUntil(!store.isPreparingSelectedShareFolder,
                            "invalid Finder selection finishes")
        check(store.shareFolderSheet?.id == sheet.id &&
                store.shareFolderSheet?.error?.code == "invalid_path" &&
                store.shareFolderSheet?.folder == nil &&
                !store.isChoosingShareFolder,
              "a preparation failure stays on the same sheet without sharing or opening a picker")
        store.retryShareFolder()
        store.chooseShareFolder()
        check(!store.canChooseShareFolder && !store.isChoosingShareFolder,
              "Retry from a cold-start failure cannot bypass service and identity readiness with Choose")

        let busy = readyStore()
        let existing = RotorFSShareFolderSheetState()
        busy.shareFolderSheet = existing
        check(!busy.beginShareFolder(from: invalidURL) &&
                busy.shareFolderSheet == existing &&
                !busy.isPreparingSelectedShareFolder,
              "Finder cannot enter over another modal flow")

        // The folder dialog cancelled before any folder was chosen leaves
        // a sheet with nothing on it to confirm, so the sheet closes with
        // the dialog. Choose… cancelled over a folder keeps the folder, and
        // a dialog that answers for another sheet changes nothing.
        let cancelled = readyStore()
        let empty = RotorFSShareFolderSheetState()
        cancelled.shareFolderSheet = empty
        cancelled.finishShareFolderChoice(
            nil, sheetID: UUID(), closesEmptySheet: true)
        check(cancelled.shareFolderSheet == empty,
              "a folder dialog that belongs to another sheet closes nothing")
        // Choose… on the sheet is the user's own dialog: cancelling it
        // leaves the sheet as it was, even with no folder on it yet, which
        // is where a failed choice and Try Again leave it.
        cancelled.finishShareFolderChoice(
            nil, sheetID: empty.id, closesEmptySheet: false)
        check(cancelled.shareFolderSheet == empty,
              "cancelling a dialog opened with Choose… keeps the sheet, folder or no folder")
        cancelled.finishShareFolderChoice(
            nil, sheetID: empty.id, closesEmptySheet: true)
        check(cancelled.shareFolderSheet == nil &&
                cancelled.canBeginShareFolder,
              "cancelling the dialog Share Folder… opened closes the sheet with it")
        let filled = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/tester/Other", name: "Other", grant: Data([1])))
        cancelled.shareFolderSheet = filled
        cancelled.finishShareFolderChoice(
            nil, sheetID: filled.id, closesEmptySheet: true)
        check(cancelled.shareFolderSheet == filled,
              "a cancelled dialog never closes a sheet that has a folder")
    }

    /// Validate the original URL before bookmark construction can resolve
    /// an alias to its target. These failures never need a live Agent.
    private static func testFinderFolderSelectionValidation() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(
            "rotorfs-finder-selection-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        let package = root.appendingPathComponent("Package.app", isDirectory: true)
        let file = root.appendingPathComponent("file.txt")
        let link = root.appendingPathComponent("link")
        let alias = root.appendingPathComponent("Folder alias")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try files.createDirectory(at: package, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: file)
        try files.createSymbolicLink(at: link, withDestinationURL: folder)
        let aliasBookmark = try folder.bookmarkData(
            options: [.suitableForBookmarkFile],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(aliasBookmark, to: alias)
        for selected in [file, package, link, alias] {
            let store = readyStore()
            check(store.beginShareFolder(from: selected),
                  "the selected URL enters asynchronous validation")
            try await waitUntil(!store.isPreparingSelectedShareFolder,
                                "original Finder selection is checked")
            check(store.shareFolderSheet?.error?.code == "invalid_path" &&
                    store.shareFolderSheet?.folder == nil &&
                    !store.isChoosingShareFolder,
                  "files, packages, symbolic links and aliases cannot become shared-folder grants")
        }
    }

    private static func testFinderFolderCancellationAndReplacement() async throws {
        let selected = URL(string: "https://example.invalid/folder")!
        let replacement = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/tester/Other", name: "Other", grant: Data([1])))
        for cancel in [false, true] {
            let store = readyStore()
            check(store.beginShareFolder(from: selected),
                  "Finder preparation starts before replacement")
            if cancel { store.cancelShareFolder() }
            store.shareFolderSheet = replacement
            try await waitUntil(!store.isPreparingSelectedShareFolder,
                                "superseded Finder request finishes")
            check(store.shareFolderSheet == replacement &&
                    !store.isChoosingShareFolder,
                  "a late selection error or cancellation cannot alter a different confirmation sheet")
        }

        let terminating = readyStore()
        check(terminating.beginShareFolder(from: selected),
              "Finder request is admitted before termination")
        terminating.cancelActiveOperationsForTermination()
        try await waitUntil(!terminating.isPreparingSelectedShareFolder,
                            "termination cancels Finder preparation")
        check(terminating.shareFolderSheet?.error == nil &&
                terminating.shareFolderSheet?.folder == nil,
              "termination discards selection work without presenting a failure")
    }

    /// A readiness result can publish the new identity before the main
    /// refresh publishes service availability. The selected-folder status
    /// must fill that missing state without rolling the identity back.
    private static func testFinderFolderStartupStatusRaces() throws {
        let oldIdentity = RotorFSIdentityStatus(
            status: "not_configured", fingerprint: nil, detail: nil)
        let olderStatus = RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: 123,
                inventoryError: nil, presentationError: nil,
                identity: oldIdentity, discoveryAvailable: false,
                trustedPeers: [],
                peerControl: RotorFSServicePeerControlStatus(
                    state: .running, processIdentifier: 123, detail: nil),
                shares: [], connections: []))
        let configuredIdentity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: fingerprint("a"), detail: nil)

        let partial = stubbedStore()
        let observedAt = partial.snapshot.lastUpdated
        let observedIdentity = partial.snapshot.identity
        partial.snapshot.identity = configuredIdentity
        partial.applySelectedShareFolderStatus(
            olderStatus, observedAt: observedAt,
            observedIdentity: observedIdentity)
        check(partial.snapshot.serviceAvailable &&
                partial.snapshot.identity == configuredIdentity &&
                partial.snapshot.agentProcessIdentifier == 123 &&
                partial.snapshot.lastUpdated != nil &&
                partial.canBeginShareFolder,
              "partial startup progress preserves the configured identity and still learns service availability")

        let newer = stubbedStore()
        let beforeRefreshAt = newer.snapshot.lastUpdated
        let beforeRefreshIdentity = newer.snapshot.identity
        newer.apply(try catalogServiceReply())
        let completedSnapshot = newer.snapshot
        newer.applySelectedShareFolderStatus(
            olderStatus, observedAt: beforeRefreshAt,
            observedIdentity: beforeRefreshIdentity)
        check(newer.snapshot == completedSnapshot,
              "a full newer refresh wins over every field in the selected-folder reply")

        let unchanged = stubbedStore()
        unchanged.applySelectedShareFolderStatus(
            olderStatus, observedAt: unchanged.snapshot.lastUpdated,
            observedIdentity: unchanged.snapshot.identity)
        check(unchanged.snapshot.serviceAvailable &&
                unchanged.snapshot.identity == RotorFSIdentityPresentation(oldIdentity) &&
                unchanged.snapshot.lastUpdated != nil,
              "an unchanged cold-start snapshot accepts the selected-folder status and its identity")
    }

    /// One modal flow at a time on the window, in both directions. The
    /// Trust sheet, the Share a Folder sheet and the window's alerts each
    /// hold Share Folder… — the toolbar's button, the menu's, and
    /// Cmd-N all read `canBeginShareFolder` — and each holds Connect…,
    /// whose reason the card and the menu show; the menu's Connect… is
    /// reachable while the window is modal, so it must be disabled by that
    /// reason rather than by the Trust sheet alone. The other way round,
    /// an open sheet holds Change Access… and Remove Trust…, whose alerts
    /// would not appear over it: both are on menu rows that stay clickable
    /// while the window is modal, so both refuse and both carry the
    /// reason. `sheetActionError`, the last arm, is the store's own to set:
    /// `testTrustRequestArrivesFromTheOtherMac()` raises one with a refused
    /// answer and holds the window with it.
    private static func testOneModalFlowAtATime() throws {
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        store.setFileSystemExtensionState(.enabled)
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture yields one Mac on the cable")
        }
        guard let discovered = store.macCards.first(where: {
            $0.kind == .discovered
        }) else {
            fail("the Mac on the cable that no trust claims is one card")
        }
        let trusted = store.snapshot.trustedMacs[0]
        let localShare = store.snapshot.shares[0]
        check(store.canBeginShareFolder && discovered.canTrust &&
                store.connectDisabledReason(for: discovered) == nil,
              "with nothing presented, both flows may begin")

        store.beginPairing(with: peer)
        check(store.pairing != nil, "Pair… opens the pairing sheet")
        store.beginShareFolder()
        check(!store.canBeginShareFolder && store.shareFolderSheet == nil &&
                !store.isChoosingShareFolder &&
                store.shareFolderDisabledReason ==
                    RotorFSUIStore.windowModalConnectReason &&
                store.connectDisabledReason(for: discovered) ==
                    "Finish or cancel the open pairing sheet first.",
              "the open pairing sheet holds Share Folder…, which opens nothing, and names itself on Pair…")
        store.beginAccessChange(localShare)
        store.beginTrustRevocation(trusted)
        check(store.accessChange == nil && store.trustRevocation == nil &&
                store.pairing != nil &&
                store.windowModalActionReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "the open pairing sheet refuses Change Access… and Unpair…, which would ask over a sheet, and gives them their reason")
        store.cancelPairing()

        store.shareFolderSheet = RotorFSShareFolderSheetState()
        store.beginPairing(with: peer)
        check(store.pairing == nil && !store.canBeginShareFolder &&
                store.connectDisabledReason(for: discovered) ==
                    RotorFSUIStore.windowModalConnectReason,
              "the open Share a Folder sheet refuses a pairing sheet and disables Pair… with its reason")
        store.beginAccessChange(localShare)
        store.beginTrustRevocation(trusted)
        check(store.accessChange == nil && store.trustRevocation == nil &&
                store.shareFolderSheet != nil &&
                store.windowModalActionReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "the open Share a Folder sheet refuses Change Access… and Unpair… too, with the same reason")
        store.cancelShareFolder()
        check(store.canBeginShareFolder && store.shareFolderSheet == nil &&
                store.connectDisabledReason(for: discovered) == nil &&
                store.windowModalActionReason == nil,
              "closing the sheet gives every flow back")

        store.trustRevocation = RotorFSTrustRevocationState(mac: trusted)
        store.beginShareFolder()
        store.beginPairing(with: peer)
        store.beginAccessChange(localShare)
        check(!store.canBeginShareFolder && store.shareFolderSheet == nil &&
                !store.isChoosingShareFolder && store.pairing == nil &&
                store.accessChange == nil &&
                store.connectDisabledReason(for: discovered) ==
                    RotorFSUIStore.windowModalConnectReason,
              "the Unpair alert holds every flow and opens none")
        store.cancelTrustRevocation()

        store.accessChange = RotorFSAccessChangeState(share: localShare)
        store.beginShareFolder()
        store.beginPairing(with: peer)
        store.beginTrustRevocation(trusted)
        check(!store.canBeginShareFolder && store.shareFolderSheet == nil &&
                !store.isChoosingShareFolder && store.pairing == nil &&
                store.trustRevocation == nil &&
                store.connectDisabledReason(for: discovered) ==
                    RotorFSUIStore.windowModalConnectReason,
              "the Change Access alert holds every flow and opens none")
        store.cancelAccessChange()
        check(store.canBeginShareFolder && store.windowModalActionReason == nil &&
                store.connectDisabledReason(for: discovered) == nil,
              "with every alert answered, every flow may begin again")
        store.beginAccessChange(localShare)
        check(store.accessChange != nil,
              "with the window free, Change Access… opens its alert")
        store.cancelAccessChange()

        // The two destructive confirmations are alerts of this window too,
        // so they are held by it and hold it in turn. Held on the row they
        // came from, they would be invisible here and the menu bar could
        // raise a sheet over one.
        store.beginRemoveShare(localShare)
        check(store.destructiveConfirmation?.id ==
                "remove-share-\(localShare.id.uuidString)",
              "with the window free, Remove Share… opens its confirmation")
        store.beginShareFolder()
        store.beginPairing(with: peer)
        store.beginAccessChange(localShare)
        store.beginTrustRevocation(trusted)
        check(!store.canBeginShareFolder && store.shareFolderSheet == nil &&
                !store.isChoosingShareFolder && store.pairing == nil &&
                store.accessChange == nil && store.trustRevocation == nil &&
                store.connectDisabledReason(for: discovered) ==
                    RotorFSUIStore.windowModalConnectReason,
              "the Remove Share confirmation holds every flow and opens none")
        store.cancelDestructiveConfirmation()

        guard let mount = store.snapshot.mounts.first else {
            fail("the catalog fixture carries one saved connection")
        }
        store.accessChange = RotorFSAccessChangeState(share: localShare)
        store.beginRemoveShare(localShare)
        store.beginForgetConnection(mount)
        check(store.destructiveConfirmation == nil &&
                store.windowModalActionReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "an open alert refuses both destructive confirmations, which would ask over it")
        store.cancelAccessChange()
        store.beginForgetConnection(mount)
        check(store.destructiveConfirmation?.id ==
                "forget-connection-\(mount.id.uuidString)",
              "with the window free again, Forget Connection… opens its confirmation")
        store.cancelDestructiveConfirmation()
        check(store.canBeginShareFolder && store.windowModalActionReason == nil,
              "cancelling the confirmation gives every flow back")

        // A share's switch turned off while a Mac has the folder open asks
        // in the same alert and names who is cut off, from the snapshot as
        // it stands when the alert opens. With nobody there is nothing to
        // ask, and the switch stops the share itself.
        let use = store.snapshot.use(of: localShare)
        guard case .macs(let users, _) = use, users == [trusted.displayName]
        else {
            fail("the catalog fixture's share has its one trusted Mac reading it")
        }
        store.beginStopShare(localShare)
        check(store.destructiveConfirmation ==
                .stopShare(localShare, use: use) &&
                store.destructiveConfirmation?.id ==
                    "stop-share-\(localShare.id.uuidString)" &&
                store.destructiveConfirmation?.title ==
                    "Stop sharing “\(localShare.name)”?" &&
                store.destructiveConfirmation?.message == use.stopMessage &&
                store.destructiveConfirmation?.destructiveTitle ==
                    "Stop Sharing" &&
                store.destructiveConfirmation?.destructiveIsAvailable == true &&
                !store.canBeginShareFolder &&
                store.windowModalActionReason ==
                    RotorFSUIStore.windowModalConnectReason,
              "a share in use asks before it stops, in the window's own alert, which holds every other flow")
        store.beginRemoveShare(localShare)
        check(store.destructiveConfirmation?.id ==
                "stop-share-\(localShare.id.uuidString)",
              "the open Stop Sharing confirmation refuses a second one over it")
        store.cancelDestructiveConfirmation()
        // Remove Share… cuts the same Mac off, so its alert names it too,
        // ahead of what removing a share leaves alone. Its title is a
        // sentence that names the folder, as every alert's is.
        store.beginRemoveShare(localShare)
        check(store.destructiveConfirmation ==
                .removeShare(localShare, use: use) &&
                store.destructiveConfirmation?.title ==
                    "Remove “\(localShare.name)” from shared folders?" &&
                store.destructiveConfirmation?.message.hasPrefix(
                    use.stopMessage + " RotorFS will stop sharing") == true,
              "Remove Share… on a folder a Mac has open says who is disconnected before what stays unchanged")
        store.cancelDestructiveConfirmation()
        store.accessChange = RotorFSAccessChangeState(share: localShare)
        store.beginStopShare(localShare)
        check(store.destructiveConfirmation == nil,
              "an open alert refuses the Stop Sharing confirmation, which would ask over it")
        store.cancelAccessChange()

        let unused = stubbedStore()
        unused.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        unused.setFileSystemExtensionState(.enabled)
        let idleShare = unused.snapshot.shares[0]
        unused.beginStopShare(idleShare)
        check(unused.snapshot.use(of: idleShare) == .none &&
                unused.destructiveConfirmation == nil &&
                unused.windowModalActionReason == nil,
              "a share nobody is using opens no confirmation, so its switch stops it")
    }

    /// A verb confirmed in one of the window's alerts and refused because
    /// another change already holds the one service-action lock says so.
    /// The alert is dismissed by the press itself, so returning in silence
    /// would leave the user with no change, no error and nothing to read —
    /// and the lock is reachable from the menu bar, whose row verbs stay
    /// clickable while the window asks.
    private static func testConfirmedAlertVerbsReportABusyRotorFS() async throws {
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        let share = store.snapshot.shares[0]
        let mac = store.snapshot.trustedMacs[0]
        let other: RotorFSAccess =
            share.access == .readOnly ? .readWrite : .readOnly
        check(mac.canRemoveTrust && !store.isPerformingServiceAction &&
                store.windowModalActionReason == nil,
              "the fixture starts with the lock free and an active trust")

        // A removal transaction takes the lock and then waits, so it holds
        // it without reaching the Agent; cancelling ends its wait.
        let holder = Task { @MainActor in
            _ = await store.removeConfiguredItem(
                itemID: share.id, isShare: true,
                whileRefreshInFlight: { true },
                stopOperation: { _ in
                    fputs("FAIL: the lock holder must not reach the Agent\n", stderr)
                    exit(1)
                },
                operation: { _ in
                    fputs("FAIL: the lock holder must not reach the Agent\n", stderr)
                    exit(1)
                })
        }
        try await waitUntil(
            store.isPerformingServiceAction,
            "the removal transaction takes the service lock")

        await store.applyAccessChange(share, to: other)
        check(store.sheetActionError?.code == "service_busy" &&
                store.sheetActionError?.step == "share_access" &&
                store.snapshot.shares[0].access == share.access &&
                !store.snapshot.shareInventoryStale,
              "Change Access refused for a busy RotorFS reports it and leaves the inventories current")
        store.dismissSheetActionError()
        await store.removeTrust(mac)
        check(store.sheetActionError?.code == "service_busy" &&
                store.sheetActionError?.step == "trust_revocation" &&
                store.snapshot.trustedMacs.count == 1 &&
                !store.snapshot.trustInventoryStale,
              "Unpair does the same rather than closing its alert over nothing")
        check(store.sheetActionError?.publicReport(build: "test-build", localMac: "Local Mac")?.mac == mac.displayName,
              "a raced Unpair refusal retains the remote Mac in its copied report")
        store.dismissSheetActionError()
        check(!store.isPerformingWindowAlertAction,
              "neither refusal claims the window while nothing of theirs runs")

        holder.cancel()
        _ = await holder.value
        check(!store.isPerformingServiceAction &&
                store.windowModalActionReason == nil,
              "the transaction gives the lock back and the window is free again")
    }

    /// A row's own verb the Agent refuses while its status is coherent.
    /// The removal transaction stops the share first, and the refusal it
    /// gets back is the row's error — so the This Mac card's Background
    /// sharing item stays done rather than failing over a service that
    /// answered and replacing the shared folders with the checklist.
    private static func testRefusedRowVerbStaysOnItsRow() async throws {
        let store = stubbedStore()
        let coherent = try catalogServiceReply()
        store.apply(coherent)
        store.setFileSystemExtensionState(.enabled)
        let share = store.snapshot.shares[0]
        let refusal = RotorFSServiceReply(
            success: false,
            message: "RotorFS could not stop sharing \(share.name).",
            status: coherent.status)
        let rowError = await store.removeConfiguredItem(
            itemID: share.id, isShare: true,
            whileRefreshInFlight: { false },
            stopOperation: { _ in refusal },
            operation: { _ in
                fputs("FAIL: a refused stop must not remove the share\n", stderr)
                exit(1)
            })
        let checklist = store.setupChecklist
        check(rowError?.code == "service_action_failed" &&
                rowError?.message == refusal.message &&
                store.snapshot.serviceAvailable &&
                store.snapshot.serviceTrouble == nil &&
                checklist.items[0].state == .done &&
                checklist.mode == .ready,
              "a refused stop is the row's error and leaves background sharing done")
    }

    /// The injected trust call for the eligibility test: it counts its
    /// calls and refuses, so the test can tell whether the Agent would
    /// have been reached.
    private final class TrustCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var calls: Int { lock.withLock { count } }

        func trust() throws -> RotorFSTrustResult {
            lock.withLock { count += 1 }
            throw RotorFSCommandError(
                code: "test_refused", step: "peer_trust",
                message: "The test refused the trust.",
                recovery: "Nothing to do.")
        }
    }

    /// Cancel on the Trust sheet while Trust is running cancels the Agent
    /// call through its client, the way a user verb cancels a browse; the
    /// task's cancellation then closes the sheet without recording a
    /// failure. Cancel while not trusting simply closes the sheet.
    private static func testCancelPairingWhileTrusting() async throws {
        let store = stubbedStore()
        // The sheet's Mac is on the cable by a current scan, as it is when
        // the sheet opens from its discovered card.
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]),
            observedAt: ContinuousClock().now)
        store.apply(try catalogServiceReply())
        let probe = TrustProbe()
        store.trustPeerCall = { _, _, call in try probe.trust(call) }
        guard let peer = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        store.beginPairing(with: peer)
        check(store.pairing?.canTrust == true, "the pairing sheet opens ready")
        store.cancelPairing()
        check(store.pairing == nil && store.pairingTask == nil,
              "Cancel before Pair closes the sheet")

        store.beginPairing(with: peer)
        let failuresBefore = trustFailures(store)
        store.trust()
        guard let inFlight = store.pairingTask else {
            fail("Pair starts the Agent call")
        }
        check(store.pairing?.isTrusting == true &&
                store.pairing?.canTrust == false,
              "the sheet is trusting while the call runs")
        // The call is waiting on the Agent the way an XPC request does,
        // with its client registered on the cancellation handle.
        try await waitUntil(probe.isHolding, "the held trust call starts")
        store.cancelPairing()
        check(store.pairing?.isTrusting == true &&
                store.pairingTask != nil && inFlight.isCancelled,
              "Cancel while trusting cancels the call rather than closing the sheet on its own")
        await inFlight.value
        check(store.pairing == nil && store.pairingTask == nil &&
                probe.cancelledHandles == 1 &&
                trustFailures(store) == failuresBefore,
              "the cancelled call ends through its handle, closes the sheet, and records no failure")
    }

    private static func trustFailures(_ store: RotorFSUIStore) -> Int {
        store.activity.filter { $0.message.hasPrefix("Pairing failed") }.count
    }

    /// Background catalog browsing is for online active Macs only, once
    /// per refresh interval at most, with one browse in flight per Mac; a
    /// user verb cancels it, and a cancelled attempt does not count
    /// against the interval — though the cancelled batch keeps its slot
    /// until its own request has unwound, so no second batch browses
    /// beside it. Online is the card's own test: on the cable, or with a
    /// folder in Finder over a live route.
    /// A background browse replaces the catalog and nothing else: the
    /// route evidence a Mac carries — its newest authenticated route's
    /// link and moment — stays with it, so a browse that answered cannot
    /// take the Ethernet line away; the status poll behind the browse is
    /// what carries the hint the browse refreshed.
    private static func testCatalogRefreshKeepsRouteEvidence() async throws {
        let current = try serviceReply(peerState: "active")
        guard let peer = current.status.trustedPeers?.first,
              let connection = current.status.connections.first else {
            fail("the catalog fixture carries one trusted peer and one connection")
        }
        let contact = Date()
        let store = stubbedStore()
        let probe = CatalogProbe(
            now: contact.addingTimeInterval(120), shares: [])
        store.catalogClock = { probe.now }
        store.browseCatalog = { _, call in try probe.browse(call) }
        store.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: [RotorFSTrustedPeer(
                    id: peer.id, displayName: peer.displayName,
                    fingerprint: peer.fingerprint, state: peer.state,
                    createdAt: peer.createdAt,
                    activatedAt: peer.activatedAt,
                    revokedAt: peer.revokedAt,
                    remoteRevocationAcknowledgedAt:
                        peer.remoteRevocationAcknowledgedAt,
                    routeHints: [RotorFSPeerRouteHint(
                        host: "studio.lan", controlPort: 19_819,
                        directAddress: nil, rdmaDevice: nil,
                        authenticatedAt: contact.addingTimeInterval(-5),
                        linkClass: .ethernet)],
                    hardwareModel: peer.hardwareModel,
                    catalog: peer.catalog)],
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [RotorFSServiceConnectionStatus(
                    connection: connection.connection.withLiveState(
                        mounted: true, trustState: "verified",
                        runtimeTransport: "authenticated_tcp",
                        routeClass: "wifi"),
                    state: .running,
                    processIdentifier: connection.processIdentifier,
                    detail: nil)])))
        store.setFileSystemExtensionState(.enabled)
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: []))
        // The route's age is read against the moment the snapshot was
        // taken, which is the moment of contact, not whenever `apply` ran.
        store.snapshot.lastUpdated = contact
        check(store.macCards[0].fasterLinkLine ==
                RotorFSMacFolderRow.offer(
                    "Ethernet is available.",
                    naming: store.macCards[0].folders.first(
                        where: \.ethernetIsAvailable)?.name ?? ""),
              "the fixture says Ethernet is available before the browse")
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(probe.browses == 1 &&
                store.snapshot.trustedMacs[0].lastAuthenticatedLinkClass ==
                    .ethernet &&
                store.macCards[0].fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Ethernet is available.",
                        naming: store.macCards[0].folders.first(
                            where: \.ethernetIsAvailable)?.name ?? ""),
              "a browse that replaced the catalog left the route evidence, and the Ethernet line, in place")
    }

    private static func testInterruptedShareAvailability() async throws {
        let store = stubbedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_061)
        let stopped = RotorFSRemoteShare(
            id: shareID, name: "Engineering", port: 19_821, access: .readOnly,
            desiredState: .stopped, available: false,
            unavailableReason: "The share is stopped.")
        let stoppedProbe = CatalogProbe(now: now, shares: [stopped])
        store.catalogClock = { stoppedProbe.now }
        store.browseCatalog = { _, call in try stoppedProbe.browse(call) }
        let interrupted = try interruptedReply(eventID: uuid(88))
        store.apply(interrupted)
        store.setFileSystemExtensionState(.enabled)
        let before = store.macCards[0]
        check(!before.isOnline && before.folders[0].offersReconnect,
              "the interrupted session no longer proves a live route")
        store.reconnectConnectionCall = { _, _, _ in
            RotorFSServiceReply(success: false, message: "Studio is unreachable.",
                                status: interrupted.status)
        }
        store.reconnect(before.folders[0], of: before)
        try await waitUntil(store.pendingFolders.isEmpty, "the unreachable reconnect settles")
        check(store.macCards[0].folders[0].attentionLine == "Studio is unreachable.",
              "a failed attempt is visible before newer catalog evidence arrives")
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        let unavailable = store.macCards[0].folders[0]
        check(stoppedProbe.browses == 1 && !unavailable.offersReconnect &&
                unavailable.attentionLine == "The share is stopped." &&
                unavailable.activeError == nil && unavailable.attentionRemedy == nil,
              "a successful browse supersedes the previous failure with the current unavailable share")
        let reconnectProbe = ConnectProbe()
        store.reconnectConnectionCall = { id, event, _ in
            reconnectProbe.noteReconnect(id: id, eventID: event)
            throw CancellationError()
        }
        store.reconnect(before.folders[0], of: before)
        check(store.pendingFolders.isEmpty && reconnectProbe.reconnects.isEmpty,
              "a press from before the stop is revalidated against the current catalog")
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(stoppedProbe.browses == 1, "recovery browsing keeps the ordinary throttle")

        let readyProbe = CatalogProbe(now: now.addingTimeInterval(20), shares: [
            RotorFSRemoteShare(
                id: shareID, name: "Engineering", port: 19_821, access: .readOnly,
                desiredState: .running, available: true, unavailableReason: nil)])
        store.catalogClock = { readyProbe.now }
        store.browseCatalog = { _, call in try readyProbe.browse(call) }
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        let available = store.macCards[0].folders[0]
        check(readyProbe.browses == 1 && available.offersReconnect &&
                available.recoveryLine != nil &&
                available.attentionLine == "Last reconnect attempt: Studio is unreachable." &&
                !available.isConnected,
              "a later available share retains the earlier failure as history without pretending to have resumed it")
        for (appearance, name) in appearances {
            for (row, state) in [(unavailable, "stopped"), (available, "available")] {
                captureForReview(
                    RotorFSFolderRowView(row: row, style: .card, store: store,
                                        connect: {}, reconnect: {}).padding(18)
                        .frame(width: 300, height: 180)
                        .background(Color(nsColor: .windowBackgroundColor)),
                    width: 300, height: 180, appearance: appearance,
                    as: "share-recovery-\(state)-\(name)",
                    "the recovery row renders its availability in \(name)")
            }
        }
        readyProbe.advance(by: 60)
        readyProbe.fails = true
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(store.macCards[0].folders[0].recoveryLine == nil &&
                store.macCards[0].folders[0].offersReconnect,
              "an expired catalog and failed browse restore a manual retry without claiming availability")
        store.snapshot.mountInventoryAvailable = false
        readyProbe.advance(by: 20)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil,
              "an unreadable mount inventory cannot authorize recovery browsing")
    }

    private static func testCatalogRefreshThrottle() async throws {
        let store = stubbedStore()
        let probe = CatalogProbe(
            now: Date(timeIntervalSinceReferenceDate: 1_000),
            shares: [
                RotorFSRemoteShare(
                    id: shareID, name: "Engineering", port: 19_821,
                    access: .readOnly, desiredState: .running,
                    available: true, unavailableReason: nil),
                RotorFSRemoteShare(
                    id: uuid(4), name: "Renders", port: 19_822,
                    access: .readWrite, desiredState: .running,
                    available: true, unavailableReason: nil),
            ])
        store.catalogClock = { probe.now }
        store.browseCatalog = { _, call in try probe.browse(call) }
        let current = try serviceReply(peerState: "active")
        // The fixture's connection is in Finder over authenticated TCP, so
        // the Mac is online without the cable; a Mac with nothing in
        // Finder, nobody reading this Mac's shares, and no cable is not.
        let offline = RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares.map {
                    RotorFSServiceShareStatus(
                        share: $0.share, state: $0.state,
                        processIdentifier: $0.processIdentifier,
                        detail: $0.detail, runtimeSessions: [],
                        runtimeSessionError: nil)
                },
                connections: [RotorFSServiceConnectionStatus(
                    connection: current.status.connections[0].connection
                        .withLiveState(
                            mounted: false, trustState: "pinned_unverified",
                            runtimeTransport: nil, routeClass: nil),
                    state: .stopped, processIdentifier: nil, detail: nil)]))
        store.apply(offline)

        // With "Look for paired computers on the network" off, a Mac that is
        // not online is never asked: the look is what the switch turns off.
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            fail("a temporary preference suite opens")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        RotorFSNetworkPresencePreference.setEnabled(false, in: suite)
        let quiet = stubbedStore(appGroupDefaults: suite)
        quiet.catalogClock = { probe.now }
        quiet.browseCatalog = { _, call in try probe.browse(call) }
        quiet.apply(offline)
        quiet.refreshCatalogsIfNeeded()
        check(quiet.catalogRefreshTask == nil && probe.browses == 0,
              "with the network look off, a Mac that is not online is not asked")
        RotorFSNetworkPresencePreference.setEnabled(true, in: suite)
        check(RotorFSNetworkPresencePreference.isEnabled(in: suite) &&
                RotorFSNetworkPresencePreference.isEnabled(in: nil),
              "the network look is on unless it was turned off")

        // A Mac that is not online is asked all the same, so that one on
        // Ethernet or Wi-Fi with no folder open is found, but only once in
        // a while, and a Mac that is not there is no failure to record.
        probe.fails = true
        let activityBefore = store.activity.count
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask != nil,
              "a trusted Mac that is not on the cable and has nothing in Finder is asked whether it is there")
        await settleCatalogRefreshes(store)
        check(probe.browses == 1 && !store.macCards[0].isOnline &&
                store.activity.count == activityBefore,
              "a Mac that did not answer stays offline, and looking for it records nothing")
        probe.advance(by: RotorFSUISnapshot.presenceProbeInterval - 1)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil && probe.browses == 1,
              "a Mac that is not online is not asked again inside the probe interval")
        probe.advance(by: 2)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask != nil,
              "a Mac that is not online is asked again once the probe interval has passed")
        await settleCatalogRefreshes(store)
        check(probe.browses == 2, "the second look ran")
        probe.fails = false
        probe.advance(by: RotorFSUISnapshot.catalogRefreshInterval + 1)
        let probed = probe.browses

        store.apply(current)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask != nil &&
                store.macCards[0].isOnline,
              "a trusted Mac with a folder in Finder over the network is online and browsed without the cable")
        await settleCatalogRefreshes(store)
        check(probe.browses == probed + 1 &&
                store.snapshot.trustedMacs[0].catalog?.observedAt == probe.now &&
                store.snapshot.trustedMacs[0].catalog?.shares.map(\.id) ==
                    [shareID, uuid(4)] &&
                store.macCards[0].folders.map(\.name) ==
                    ["Engineering", "Renders"] &&
                store.macCards[0].folders[1].offersConnect,
              "the browse result becomes the Mac's catalog and the card's folders")

        let cabled = RotorFSPhysicalPeer(
            discoveryID: uuid(9), displayName: "Studio Mac",
            hostName: "peer-a.local", address: "fe80::1%en3",
            identityFingerprint: fingerprint("c"), controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil)
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [cabled]))
        store.refreshCatalogsIfNeeded()
        probe.advance(by: 7)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil && probe.browses == probed + 1,
              "a catalog inside the refresh interval is not browsed again, not even when the cable appears")

        probe.advance(by: 9)
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [cabled]))
        check(store.catalogRefreshTask != nil,
              "a Mac seen on the cable with a catalog past the interval is browsed again")
        await settleCatalogRefreshes(store)
        check(probe.browses == probed + 2 &&
                store.snapshot.trustedMacs[0].catalog?.observedAt == probe.now,
              "the second browse refreshes the catalog's observation time")

        probe.fails = true
        probe.advance(by: 20)
        let before = store.snapshot.trustedMacs[0].catalog
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        store.refreshCatalogsIfNeeded()
        check(probe.browses == probed + 3 && store.catalogRefreshTask == nil &&
                store.snapshot.trustedMacs[0].catalog == before,
              "a failed browse keeps the last catalog and is not retried within the interval")

        probe.fails = false
        probe.holds = true
        probe.advance(by: 20)
        store.refreshCatalogsIfNeeded()
        guard let inFlight = store.catalogRefreshTask else {
            fail("a stale catalog is browsed after a failed attempt ages out")
        }
        // The browse is waiting on the Agent the way an XPC request does,
        // with its client registered on the cancellation handle.
        try await waitUntil(probe.isHolding, "the held browse starts")
        let warningsBefore = catalogWarnings(store)
        store.cancelBackgroundCatalogRefreshes()
        // The cancelled browse is still on the Agent's serial peer-verb
        // queue while it unwinds. A refresh asked for in that window must
        // not open a second coordinator beside it: the batch keeps its slot
        // until its own request has come back.
        let browsesWhileUnwinding = probe.browses
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == inFlight &&
                probe.browses == browsesWhileUnwinding,
              "a refresh while the cancelled batch is still unwinding starts no second browse")
        await inFlight.value
        check(store.catalogRefreshTask == nil &&
                probe.cancelledHandles == 1 &&
                store.snapshot.trustedMacs[0].catalog == before &&
                catalogWarnings(store) == warningsBefore,
              "a user verb cancels the browse in flight through its client, and the request's failure is the cancellation, not a warning")
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask != nil,
              "a cancelled browse does not count as the interval's attempt")
        await settleCatalogRefreshes(store)
        check(probe.browses == probed + 5 &&
                store.snapshot.trustedMacs[0].catalog?.observedAt == probe.now,
              "the browse after a cancelled one lands")

        // A scan that fails after the cable was seen keeps the peer rows
        // but no longer proves the cable: with nothing in Finder the Mac
        // is offline and left alone until a scan succeeds again.
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [cabled]))
        store.apply(offline)
        probe.advance(by: 20)
        store.snapshot.physicalPeerInventoryStale = true
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil &&
                store.snapshot.physicalPeers.contains {
                    $0.isPresent && $0.fingerprint == fingerprint("c")
                } &&
                !store.macCards[0].isOnline,
              "a Mac a stale scan still lists as ready is neither online nor browsed")
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [cabled]))
        check(store.catalogRefreshTask != nil && store.macCards[0].isOnline,
              "a scan that succeeds again puts the Mac back online and browses it")
        await settleCatalogRefreshes(store)

        let browsesSoFar = probe.browses
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: []))
        let browsed = store.snapshot.trustedMacs[0].catalog
        store.apply(offline)
        probe.advance(by: 20)
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil &&
                probe.browses == browsesSoFar,
              "a Mac off the cable with nothing in Finder is not browsed again")
        // The Agent's status carries its own cached peer list, which the
        // browse did not touch; it must not take the folders it found back
        // out of the Connections view.
        check(browsed != nil && store.snapshot.trustedMacs[0].catalog == browsed,
              "a status reply that carries no catalog leaves the browsed one alone")
    }

    /// The Agent runs every browse on one serial peer-verb queue whose
    /// deadline starts at enqueue, so background browsing may not start
    /// them together: a slow Mac would spend the deadlines of the healthy
    /// Macs queued behind it, and each of them would count a failure it
    /// never got to attempt. One coordinator walks the due Macs in turn,
    /// in a fair order, and stops where a user verb cancels it. The order
    /// is measured from the browses that started, which a cancellation does
    /// not rewrite, so a run of verbs cannot leave the leading Mac ahead
    /// for good while the Macs behind it are never browsed.
    private static func testCatalogRefreshIsFair() async throws {
        let store = stubbedStore()
        let probe = FairCatalogProbe(
            now: Date(timeIntervalSinceReferenceDate: 5_000),
            shares: [RotorFSRemoteShare(
                id: shareID, name: "Engineering", port: 19_821,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil)])
        store.catalogClock = { probe.now }
        store.browseCatalog = { trustID, call in
            try probe.browse(trustID, call)
        }
        store.apply(try fairTrustedMacsReply())
        check(store.catalogRefreshTask == nil && probe.browses == 0,
              "a status reply alone starts no browse")
        // Macs that are not online are asked whether they are there, in
        // the trust records' order, once: none answers, which is no
        // warning, and none is asked again until the probe interval has
        // passed, which this test never reaches.
        probe.fails = [studioMacID, labMacID, deskMacID]
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        let deskLookedFor = store.catalogRefreshAttempts[deskMacID]
        check(probe.browsedIDs == [studioMacID, labMacID, deskMacID] &&
                catalogWarnings(store) == 0 && deskLookedFor != nil &&
                store.snapshot.trustedMacs.allSatisfy { $0.catalog == nil },
              "trusted Macs with neither a cable nor a folder in Finder are each looked for once, and a Mac that is not there is no warning")
        probe.fails = []
        probe.advance(by: 20)

        // Studio and Lab come up on the cable; Desk stays away.
        let start = probe.now
        store.applyPhysicalPeerDiscovery(physicalDiscovery(
            peers: [fairPeer(studioMacID, "c"), fairPeer(labMacID, "d")]))
        check(store.catalogRefreshTask != nil && probe.browses == 3,
              "one coordinator is scheduled for the two Macs that came online, and no browse has started yet")
        // Studio does not answer. Every browse spends time on the wire,
        // whichever way it ends.
        probe.fails = [studioMacID]
        await settleCatalogRefreshes(store)
        check(Array(probe.browsedIDs.dropFirst(3)) ==
                [studioMacID, labMacID] &&
                catalogWarnings(store) == 1,
              "the batch browses one Mac at a time and only the Mac that failed is reported")
        check(store.snapshot.trustedMacs[0].catalog == nil &&
                store.snapshot.trustedMacs[1].catalog?.shares.map(\.id) ==
                    [shareID],
              "the healthy Mac behind the failing one still gets its catalog")
        check(store.catalogRefreshAttempts[studioMacID] == start &&
                store.catalogRefreshAttempts[labMacID] ==
                    start.addingTimeInterval(probe.step),
              "each Mac's interval is stamped when its own browse started, not when the batch was scheduled")
        check(store.catalogRefreshTask == nil,
              "the batch releases its slot when it is done")

        // Studio's failure is Studio's alone: Lab keeps the catalog it
        // fetched, and neither is browsed again inside its own interval.
        probe.fails = []
        store.refreshCatalogsIfNeeded()
        check(store.catalogRefreshTask == nil && probe.browses == 5,
              "neither Mac is browsed again within the interval its own browse started")

        // Both are due again. Studio, whose browse started first, waited
        // longest, so it leads; its browse is held on the wire.
        probe.advance(by: 20)
        let secondBatchStart = probe.now
        probe.holds = studioMacID
        store.refreshCatalogsIfNeeded()
        guard let inFlight = store.catalogRefreshTask else {
            fail("a batch is scheduled once both Macs are due again")
        }
        try await waitUntil(probe.isHolding, "the held browse starts")
        check(probe.browsedIDs.last == studioMacID,
              "the Mac waiting longest since its own browse leads the batch")

        // Desk comes online while the batch runs. It must wait for the
        // next batch rather than open a second one behind this browse.
        store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            fairPeer(studioMacID, "c"), fairPeer(labMacID, "d"),
            fairPeer(deskMacID, "e"),
        ]))
        check(probe.browsedIDs.count == 6 &&
                store.macCards.count == 3,
              "a Mac that becomes due while a batch runs starts no second batch")

        let labAttempt = store.catalogRefreshAttempts[labMacID]
        store.cancelBackgroundCatalogRefreshes()
        await inFlight.value
        check(probe.cancelledHandles == 1 &&
                probe.browsedIDs.count == 6 &&
                store.catalogRefreshAttempts[studioMacID] == nil &&
                store.catalogRefreshAttempts[labMacID] == labAttempt &&
                store.catalogRefreshAttempts[deskMacID] == deskLookedFor,
              "a user verb stops the batch at the browse in flight: the Macs behind it are never started and keep their own stamps")

        // The next batch takes the Mac not browsed since it was looked for
        // first — Desk — then
        // Lab, and Studio last: the cancelled browse gave Studio its stamp
        // back, so it is due again at once, but it did take its turn, and
        // the order is measured from the browses that started. Ranking on
        // the throttle stamp instead would hand the lead back to the Mac the
        // verb interrupted, batch after batch.
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(Array(probe.browsedIDs.dropFirst(6)) ==
                [deskMacID, labMacID, studioMacID],
              "the next batch rotates: the Macs waiting longest since their own browse first, the cancelled leader last")
        check(store.snapshot.trustedMacs.allSatisfy {
                $0.catalog?.shares.map(\.id) == [shareID]
              } && catalogWarnings(store) == 1 &&
                store.catalogRefreshAttempts[deskMacID] != nil &&
                secondBatchStart < probe.now,
              "every Mac ends the batch with its catalog and its own attempt time")

        // Two user verbs in a row, each cancelling the batch at its leader.
        // The lead has to move on with every cancellation, or the Macs
        // behind the leader are never browsed at all.
        probe.advance(by: 20)
        probe.holds = deskMacID
        let beforeFirstCancellation = probe.browses
        store.refreshCatalogsIfNeeded()
        guard let firstCancelled = store.catalogRefreshTask else {
            fail("a batch is scheduled once every Mac is due again")
        }
        try await waitUntil(probe.isHolding, "the held browse starts")
        check(Array(probe.browsedIDs.dropFirst(beforeFirstCancellation)) ==
                [deskMacID],
              "the Mac that has waited longest since its own browse leads this batch")
        store.cancelBackgroundCatalogRefreshes()
        await firstCancelled.value

        probe.holds = labMacID
        let beforeSecondCancellation = probe.browses
        store.refreshCatalogsIfNeeded()
        guard let secondCancelled = store.catalogRefreshTask else {
            fail("a batch is scheduled again after the first cancellation")
        }
        try await waitUntil(probe.isHolding, "the second held browse starts")
        check(Array(probe.browsedIDs.dropFirst(beforeSecondCancellation)) ==
                [labMacID],
              "the batch after a cancellation leads with the Mac behind the cancelled leader, not the cancelled leader again")
        store.cancelBackgroundCatalogRefreshes()
        await secondCancelled.value

        // Studio was behind both cancelled leaders and has been browsed
        // least recently of the three: the third batch reaches it first,
        // and reaches every Mac.
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(Array(probe.browsedIDs.dropFirst(9)) ==
                [deskMacID, labMacID,
                 studioMacID, deskMacID, labMacID] &&
                probe.cancelledHandles == 3,
              "two cancellations in a row still leave the Macs behind the leader browsed")
    }

    /// A look for a Mac that is away can hold the Agent's peer queue for
    /// most of the life of a network answer, and a batch may hold several
    /// looks. A Mac that is online by that answer alone is browsed before
    /// each of them, due or not, so no run of looks outlasts its answer.
    private static func testLooksRenewNetworkAnswers() async throws {
        let store = stubbedStore()
        let probe = FairCatalogProbe(
            now: Date(timeIntervalSinceReferenceDate: 7_000),
            shares: [RotorFSRemoteShare(
                id: shareID, name: "Engineering", port: 19_821,
                access: .readOnly, desiredState: .running,
                available: true, unavailableReason: nil)])
        store.catalogClock = { probe.now }
        store.browseCatalog = { trustID, call in
            try probe.browse(trustID, call)
        }
        store.apply(try fairTrustedMacsReply(answeredOnEthernet: studioMacID))
        // The answer's age is read against the snapshot's moment, pinned
        // five seconds after it rather than whenever `apply` ran.
        store.snapshot.lastUpdated = fairNetworkAnswer.addingTimeInterval(5)
        check(store.macCards.first { $0.trustID == studioMacID }?.isOnline == true &&
                store.macCards.filter(\.isOnline).count == 1,
              "the fixture has one Mac online by a network answer and two away")
        probe.fails = [labMacID, deskMacID]
        store.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(store)
        check(probe.browsedIDs ==
                [studioMacID, labMacID, studioMacID, deskMacID] &&
                catalogWarnings(store) == 0,
              "a Mac online by a network answer alone is browsed before each look for a Mac that is away")

        // The switch for the look is turned off while the online Mac is
        // browsed ahead of a look: that look does not start.
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            fail("a temporary preference suite opens")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        let switched = stubbedStore(appGroupDefaults: suite)
        let second = FairCatalogProbe(
            now: Date(timeIntervalSinceReferenceDate: 8_000), shares: [])
        switched.catalogClock = { second.now }
        let afterFirstLook = [studioMacID, labMacID]
        switched.browseCatalog = { trustID, call in
            if second.browsedIDs == afterFirstLook {
                RotorFSNetworkPresencePreference.setEnabled(
                    false, in: UserDefaults(suiteName: suiteName))
            }
            return try second.browse(trustID, call)
        }
        switched.apply(try fairTrustedMacsReply(answeredOnEthernet: studioMacID))
        switched.snapshot.lastUpdated =
            fairNetworkAnswer.addingTimeInterval(5)
        second.fails = [labMacID, deskMacID]
        switched.refreshCatalogsIfNeeded()
        await settleCatalogRefreshes(switched)
        check(second.browsedIDs == [studioMacID, labMacID, studioMacID],
              "a look does not start once its switch is off, though the batch chose it while the switch was on")
    }

    /// The Share a Folder sheet asks for one share, by ID. A create whose
    /// reply is lost fails with Retry while the Agent may already have
    /// committed the share; Retry must therefore ask for the same share
    /// again — with the same ID — instead of sending a second unnamed add
    /// for the same reusable grant, which would export the folder twice as
    /// "Projects" and "Projects 2". A changed Access before Retry travels
    /// under that same ID, so the Agent can answer with the share it made
    /// or refuse the change rather than adding a second export.
    private static func testShareSheetRetryAsksForTheSameShare() async throws {
        let store = stubbedStore()
        let probe = ShareCreationProbe()
        store.addShareCall = { id, bookmark, readOnly in
            try probe.add(id, bookmark, readOnly)
        }
        let grant = Data([0x0b, 0x0c, 0x0d])
        store.shareFolderSheet = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/tester/Projects", name: "Projects",
                grant: grant))
        guard let sheetID = store.shareFolderSheet?.id else {
            fail("the sheet carries the share ID it is asking for")
        }

        await store.createShareFromSheet()
        check(store.shareFolderSheet?.error?.code == "service_unavailable" &&
                probe.calls.count == 1 &&
                probe.calls[0].id == sheetID &&
                probe.calls[0].bookmark == grant &&
                probe.calls[0].readOnly,
              "a create whose reply is lost leaves the sheet failed, having asked for the sheet's own share ID")

        store.shareFolderSheet?.retry()
        check(store.shareFolderSheet?.phase == .editing,
              "Retry puts the sheet back to editing")
        await store.createShareFromSheet()
        check(probe.calls.count == 2 && probe.calls[1].id == sheetID &&
                probe.calls[1].bookmark == grant &&
                probe.calls[1].readOnly,
              "Retry asks for the same share again rather than a second one")

        // Access changed before Retry: the same share, the new setting.
        store.shareFolderSheet?.retry()
        store.shareFolderSheet?.access = .readWrite
        // The Agent's recovery comes from the shared command-error catalog,
        // which names no dialog; the sheet says it in its own words.
        probe.failure = RotorFSCommandError(
            code: "conflicting_request", step: "share_creation",
            message: "This request already created the shared folder 'Projects' with Read only access.",
            recovery: "The folder is already shared under this request. Change the existing share's access instead of creating another.")
        await store.createShareFromSheet()
        check(probe.calls.count == 3 && probe.calls[2].id == sheetID &&
                !probe.calls[2].readOnly,
              "a changed Access travels under the same share ID")
        check(store.shareFolderSheet?.error?.code == "conflicting_request" &&
                store.shareFolderSheet?.error?.message.contains(
                    "already created the shared folder") == true &&
                store.shareFolderSheet?.error?.recovery ==
                    "Click Cancel, then choose Change Access… on the folder under This Mac.",
              "the sheet shows the Agent's conflicting-request refusal and says, in its own words, where the setting lives")
        check(store.shareFolderSheet?.id == sheetID,
              "the sheet keeps the share ID it has been asking for")
    }

    /// A create that never answers, the way a lost reply reads.
    private final class ShareCreationProbe: @unchecked Sendable {
        struct Call: Sendable {
            let id: UUID
            let bookmark: Data
            let readOnly: Bool
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        private var thrown: Error?

        var calls: [Call] { lock.withLock { recorded } }
        var failure: Error? {
            get { lock.withLock { thrown } }
            set { lock.withLock { thrown = newValue } }
        }

        func add(
            _ id: UUID, _ bookmark: Data, _ readOnly: Bool
        ) throws -> RotorFSShareRecord {
            let failure = lock.withLock { () -> Error? in
                recorded.append(
                    Call(id: id, bookmark: bookmark, readOnly: readOnly))
                return thrown
            }
            if let failure { throw failure }
            throw RotorFSCommandError(
                code: "service_unavailable", step: "share_creation",
                message: "The RotorFS background service did not answer.",
                recovery: "Retry sharing the folder.")
        }
    }

    private static let studioMacID = uuid(11)
    private static let labMacID = uuid(12)
    private static let deskMacID = uuid(13)

    /// When the fair fixture's network answer authenticated, five seconds
    /// before the moment its tests pin as the snapshot's.
    private static let fairNetworkAnswer =
        Date(timeIntervalSinceReferenceDate: 6_995)

    /// Three active trusted Macs, none with a catalog and none with a
    /// saved connection, so each is online exactly while the cable has it.
    private static func fairTrustedMacsReply(
        answeredOnEthernet: UUID? = nil
    ) throws -> RotorFSServiceReply {
        let current = try serviceReply(peerState: "active")
        guard let peer = current.status.trustedPeers?.first else {
            fail("the service fixture carries one trusted peer")
        }
        let macs = [
            (studioMacID, "Studio Mac", fingerprint("c")),
            (labMacID, "Lab Mac", fingerprint("d")),
            (deskMacID, "Desk Mac", fingerprint("e")),
        ].map { id, displayName, print in
            RotorFSTrustedPeer(
                id: id, displayName: displayName, fingerprint: print,
                state: peer.state, createdAt: peer.createdAt,
                activatedAt: peer.activatedAt, revokedAt: nil,
                remoteRevocationAcknowledgedAt: nil,
                routeHints: id == answeredOnEthernet
                    ? [RotorFSPeerRouteHint(
                        host: "mac.lan", controlPort: 19_819,
                        directAddress: nil, rdmaDevice: nil,
                        authenticatedAt: fairNetworkAnswer,
                        linkClass: .ethernet)]
                    : [],
                hardwareModel: nil, catalog: nil)
        }
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: macs, peerControl: current.status.peerControl,
                shares: current.status.shares, connections: []))
    }

    private static func fairPeer(
        _ discoveryID: UUID, _ character: Character
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: discoveryID, displayName: "Mac",
            hostName: "mac.local", address: "fe80::1%en3",
            identityFingerprint: fingerprint(character), controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil)
    }

    private static func settleCatalogRefreshes(_ store: RotorFSUIStore) async {
        await store.catalogRefreshTask?.value
    }

    private static func catalogWarnings(_ store: RotorFSUIStore) -> Int {
        store.activity.filter {
            $0.message.hasPrefix("Could not read the shared folders")
        }.count
    }

    /// A store whose system services are the test's own. A refresh, which
    /// a failed Connect or Pair runs, reads the Agent's registration from
    /// ServiceManagement and looks for launchd's job and the Agent's
    /// notes: here the registration is not found, as it is for a binary
    /// with no bundle, there is no job to miss and there are no notes, on
    /// every Mac, so the refresh takes one path and asks no Agent. A test
    /// that drives one of these sets its own over the stub.
    private static func stubbedStore(
        appGroupDefaults: UserDefaults? = nil
    ) -> RotorFSUIStore {
        let store = RotorFSUIStore(appGroupDefaults: appGroupDefaults)
        store.registrationStateRead = { .notFound }
        store.agentJobIsMissing = { false }
        store.strayAgentMarkerConsume = { false }
        store.serviceUpdateMarkerRead = { nil }
        return store
    }

    /// Runs everything the main actor already has queued, in order, and
    /// returns after it. A press queues its task there, so a task a
    /// refused press would have started has reached its first wait once
    /// this returns.
    private static func drainMainActor() async {
        await Task { @MainActor in }.value
    }

    /// How long any wait in this file gives an event that is sure to come
    /// before it fails the run. It only catches a hang: every wait ends on
    /// its event, and a slow Mac reaches it later, never fails it.
    nonisolated private static let hangGuard: TimeInterval = 60

    /// Polls a condition off another thread until it holds, and fails the
    /// run if it has not within the hang guard.
    private static func waitUntil(
        _ condition: @autoclosure () -> Bool, _ what: String
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(hangGuard)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                fail("\(what) within \(Int(hangGuard)) seconds")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Holds a probe's thread, where an Agent request would wait, until
    /// `released` holds: the test released the call, or the store
    /// cancelled its handle. Nothing signals either, so it looks again
    /// every few milliseconds. A wait nothing ends fails the run with
    /// `what` rather than throwing into the store, which would report the
    /// timeout as the verb's own failure.
    nonisolated private static func block(
        until released: () -> Bool, _ what: String
    ) {
        let deadline = Date().addingTimeInterval(hangGuard)
        while !released() {
            guard Date() < deadline else {
                fputs("FAIL: \(what) within \(Int(hangGuard)) seconds\n", stderr)
                exit(1)
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    /// Holds a probe's thread on `gate` until the test signals it, and
    /// fails the run with `what` if nothing has within the hang guard.
    nonisolated private static func block(
        on gate: DispatchSemaphore, _ what: String
    ) {
        guard gate.wait(timeout: .now() + hangGuard) == .timedOut else {
            return
        }
        fputs("FAIL: \(what) within \(Int(hangGuard)) seconds\n", stderr)
        exit(1)
    }

    /// The injected trust call for the Cancel-while-trusting test: it waits
    /// the way an XPC request does until its handle is cancelled, then
    /// fails as unavailable the way the client reports an invalidated
    /// connection.
    private final class TrustProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var holding = false
        private var cancelledHandleCount = 0

        var isHolding: Bool { lock.withLock { holding } }
        var cancelledHandles: Int { lock.withLock { cancelledHandleCount } }

        func trust(
            _ call: RotorFSCancellableClientCall
        ) throws -> RotorFSTrustResult {
            lock.withLock { holding = true }
            RotorFSUIViewTests.block(
                until: { call.isCancelled },
                "the held trust call is cancelled")
            lock.withLock {
                holding = false
                cancelledHandleCount += 1
            }
            throw RotorFSServiceClientError.unavailable(
                "The connection to the RotorFS service was invalidated.")
        }
    }

    /// The injected trust call for the link test: it records what each
    /// request expected — the port its sheet named, or the one link a
    /// sheet with no line was opened over — then holds the way an XPC
    /// request does until its handle is cancelled, so the sheet stays
    /// trusting while the scan moves under it.
    private final class TrustLinkProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var observed = [RotorFSTrustLinkExpectation]()
        private var holding = false

        var expectations: [RotorFSTrustLinkExpectation] {
            lock.withLock { observed }
        }
        var isHolding: Bool { lock.withLock { holding } }

        func trust(
            _ expectation: RotorFSTrustLinkExpectation,
            _ call: RotorFSCancellableClientCall
        ) throws -> RotorFSTrustResult {
            lock.withLock {
                observed.append(expectation)
                holding = true
            }
            RotorFSUIViewTests.block(
                until: { call.isCancelled },
                "the held trust call is cancelled")
            lock.withLock { holding = false }
            throw RotorFSServiceClientError.unavailable(
                "The connection to the RotorFS service was invalidated.")
        }
    }

    /// The injected trust call for the refusal round trips: it records
    /// what each request expected and refuses it in the words the Agent
    /// refuses it with — the port its own scan no longer puts the Mac on,
    /// or the second link that appeared under a sheet that showed one.
    private final class RefusedTrustProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var observed = [RotorFSTrustLinkExpectation]()
        private let message: String
        private let recovery: String

        init(message: String, recovery: String) {
            self.message = message
            self.recovery = recovery
        }

        var expectations: [RotorFSTrustLinkExpectation] {
            lock.withLock { observed }
        }

        func trust(
            _ expectation: RotorFSTrustLinkExpectation
        ) throws -> RotorFSTrustResult {
            lock.withLock { observed.append(expectation) }
            throw RotorFSCommandError(
                code: "peer_mapping_disabled", step: "peer_trust",
                message: message, recovery: recovery)
        }
    }

    /// The injected clock and browse for the catalog-refresh test. A held
    /// browse waits the way an XPC request does, until the cancellation
    /// handle it received is cancelled, and then fails as unavailable the
    /// way the client reports an invalidated connection.
    private final class CatalogProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let shares: [RotorFSRemoteShare]
        private var current: Date
        private var browseCount = 0
        private var shouldFail = false
        private var shouldHold = false
        private var holding = false
        private var cancelledHandleCount = 0

        init(now: Date, shares: [RotorFSRemoteShare]) {
            current = now
            self.shares = shares
        }

        var now: Date { lock.withLock { current } }
        var browses: Int { lock.withLock { browseCount } }
        var fails: Bool {
            get { lock.withLock { shouldFail } }
            set { lock.withLock { shouldFail = newValue } }
        }
        /// The next browse holds until its handle is cancelled.
        var holds: Bool {
            get { lock.withLock { shouldHold } }
            set { lock.withLock { shouldHold = newValue } }
        }
        var isHolding: Bool { lock.withLock { holding } }
        var cancelledHandles: Int { lock.withLock { cancelledHandleCount } }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }

        func browse(
            _ call: RotorFSCancellableClientCall
        ) throws -> [RotorFSRemoteShare] {
            let (fail, hold) = lock.withLock {
                browseCount += 1
                let hold = shouldHold
                shouldHold = false
                holding = hold
                return (shouldFail, hold)
            }
            if hold {
                RotorFSUIViewTests.block(
                    until: { call.isCancelled },
                    "the held browse is cancelled")
                lock.withLock {
                    holding = false
                    cancelledHandleCount += 1
                }
                throw RotorFSServiceClientError.unavailable(
                    "The connection to the RotorFS service was invalidated.")
            }
            if fail {
                throw RotorFSCommandError(
                    code: "peer_unreachable", step: "peer_catalog",
                    message: "The Mac did not answer.", recovery: "Retry.")
            }
            return shares
        }
    }

    /// A browse that spends time on the wire, whichever way it ends: the
    /// shared clock moves inside the call, so a stamp taken when a request
    /// starts is not the stamp the batch was scheduled with. Each browse
    /// records the Mac it was for, so the batch's order is observable.
    private final class FairCatalogProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let shares: [RotorFSRemoteShare]
        private var current: Date
        private var order: [UUID] = []
        private var failing: Set<UUID> = []
        private var holdID: UUID?
        private var holdingID: UUID?
        private var cancelledHandleCount = 0

        /// How long one browse takes; shorter than the refresh interval,
        /// so a batch does not leave its own Macs due again behind it.
        let step: TimeInterval = 5

        init(now: Date, shares: [RotorFSRemoteShare]) {
            current = now
            self.shares = shares
        }

        var now: Date { lock.withLock { current } }
        var browsedIDs: [UUID] { lock.withLock { order } }
        var browses: Int { lock.withLock { order.count } }
        var fails: Set<UUID> {
            get { lock.withLock { failing } }
            set { lock.withLock { failing = newValue } }
        }
        /// The next browse of this Mac holds until its handle is cancelled.
        var holds: UUID? {
            get { lock.withLock { holdID } }
            set { lock.withLock { holdID = newValue } }
        }
        var isHolding: Bool { lock.withLock { holdingID != nil } }
        var cancelledHandles: Int { lock.withLock { cancelledHandleCount } }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }

        func browse(
            _ trustID: UUID, _ call: RotorFSCancellableClientCall
        ) throws -> [RotorFSRemoteShare] {
            let (fail, hold) = lock.withLock { () -> (Bool, Bool) in
                order.append(trustID)
                let hold = holdID == trustID
                if hold {
                    holdID = nil
                    holdingID = trustID
                }
                current = current.addingTimeInterval(step)
                return (failing.contains(trustID), hold)
            }
            if hold {
                RotorFSUIViewTests.block(
                    until: { call.isCancelled },
                    "the held browse is cancelled")
                lock.withLock {
                    holdingID = nil
                    cancelledHandleCount += 1
                }
                throw RotorFSServiceClientError.unavailable(
                    "The connection to the RotorFS service was invalidated.")
            }
            if fail {
                throw RotorFSCommandError(
                    code: "peer_unreachable", step: "peer_catalog",
                    message: "The Mac did not answer.", recovery: "Retry.")
            }
            return shares
        }
    }

    /// A failed identity creation shows on the checklist's Identity item
    /// with Retry and is not repeated on its own; Retry is
    /// `retryIdentity()`, which clears the failure and tries again; and a
    /// status that reports the identity as configured clears a stored
    /// failure without a Retry.
    private static func testIdentityRetry() async throws {
        let store = stubbedStore()
        let probe = IdentityProbe()
        store.requestIdentityCreation = { try probe.create() }
        let configured = try catalogServiceReply()
        let missing = withoutIdentity(configured)
        store.apply(missing)
        check(store.setupChecklist.items[2].state == .pending &&
                store.setupChecklist.items[2].detail == "Creating…",
              "a missing identity is pending on the checklist while the store creates it")

        probe.fails = true
        store.ensureIdentity()
        guard let first = store.identityTask else {
            fail("ensureIdentity creates a missing identity once the service is available")
        }
        await first.value
        check(probe.creations == 1 &&
                store.identityError?.step == "identity_creation" &&
                store.setupChecklist.items[2].state == .failed &&
                store.setupChecklist.items[2].detail ==
                    "The identity could not be saved." &&
                store.setupChecklist.items[2].remedy == .retryIdentity,
              "a failed creation shows on the Identity item with its message and Retry")
        store.ensureIdentity()
        check(store.identityTask == nil && probe.creations == 1,
              "a failed creation is not repeated on its own within the epoch")

        store.retryIdentity()
        guard let second = store.identityTask else {
            fail("Retry runs the creation again")
        }
        check(store.identityError == nil,
              "Retry clears the failure while the new attempt runs")
        await second.value
        check(probe.creations == 2 && store.identityError != nil &&
                store.setupChecklist.items[2].state == .failed,
              "a Retry that fails shows the new failure with Retry again")

        store.apply(configured)
        check(store.identityError == nil &&
                store.setupChecklist.items[2].state == .done &&
                store.setupChecklist.items[2].remedy == nil,
              "status reporting a configured identity clears the stored failure")

        store.apply(missing)
        probe.fails = false
        store.retryIdentity()
        guard let third = store.identityTask else {
            fail("Retry runs the creation again after status lost the identity")
        }
        await third.value
        check(probe.creations == 3 && store.identityError == nil &&
                store.snapshot.identity?.state == .configured &&
                store.snapshot.identity?.fingerprint == fingerprint("a") &&
                store.setupChecklist.items[2].state == .done,
              "a Retry that succeeds makes the identity configured with no failure left")
    }

    /// The same status with this Mac's identity not configured, as the
    /// Agent reports it before the automatic creation has run.
    private static func withoutIdentity(
        _ reply: RotorFSServiceReply
    ) -> RotorFSServiceReply {
        RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: RotorFSIdentityStatus(
                    status: "not_configured", fingerprint: nil, detail: nil),
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: reply.status.trustedPeers,
                peerControl: reply.status.peerControl,
                shares: reply.status.shares,
                connections: reply.status.connections))
    }

    /// The injected identity creation for the identity-retry and
    /// pairing-sheet tests.
    private final class IdentityProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var creationCount = 0
        private var shouldFail = false

        var creations: Int { lock.withLock { creationCount } }
        var fails: Bool {
            get { lock.withLock { shouldFail } }
            set { lock.withLock { shouldFail = newValue } }
        }

        func create() throws -> RotorFSIdentityStatus {
            let fail = lock.withLock {
                creationCount += 1
                return shouldFail
            }
            if fail {
                throw RotorFSCommandError(
                    code: "identity_store", step: "identity_creation",
                    message: "The identity could not be saved.",
                    recovery: "Unlock this Mac and retry.")
            }
            return RotorFSIdentityStatus(
                status: "configured",
                fingerprint: String(repeating: "a", count: 64),
                detail: nil, hardwareModel: "Mac17,2")
        }
    }

    /// Status carries each Mac's hardware model, its persisted catalog and
    /// its route hints; `apply()` lifts them onto the trusted-Mac row, and
    /// the Connections view's projection lists the catalog as the card's folders.
    private static func testCatalogMapping() throws {
        let store = stubbedStore()
        store.apply(try catalogServiceReply())
        let current = try serviceReply(peerState: "active")
        let mac = store.snapshot.trustedMacs[0]
        check(mac.hardwareModel == "Mac15,14" &&
                mac.catalog?.observedAt ==
                    Date(timeIntervalSinceReferenceDate: 9) &&
                mac.catalog?.shares.map(\.id) == [shareID, uuid(4)] &&
                mac.catalog?.shares[1].access == .readWrite &&
                mac.lastAuthenticatedAt ==
                    Date(timeIntervalSinceReferenceDate: 50),
              "status lifts the hardware model, the persisted catalog and the newest authentication onto the trusted-Mac row")
        check(store.snapshot.identity?.hardwareModel ==
                "Mac17,2",
              "status lifts this Mac's hardware model onto its identity")

        let cards = store.snapshot.macCards()
        check(cards.count == 1 && cards[0].kind == .trusted &&
                cards[0].id == fingerprint("c") && cards[0].isOnline &&
                cards[0].folders.map(\.shareID) == [shareID, uuid(4)] &&
                cards[0].folders[0].isMounted && cards[0].folders[0].canReveal &&
                !cards[0].folders[0].offersConnect &&
                cards[0].folders[1].mount == nil &&
                cards[0].folders[1].offersConnect &&
                cards[0].pairingCode ==
                    RotorFSPairingCode.derive(fingerprint("a"), fingerprint("c")) &&
                cards[0].pairingCode != nil,
              "apply() with a catalog fixture populates the card's folders and code")

        // A status that never carried a catalog lists the saved
        // connection as the Mac's only folder.
        let bareStore = stubbedStore()
        bareStore.apply(current)
        let bare = bareStore.snapshot.macCards()
        check(bare.count == 1 && bare[0].folders.map(\.shareID) == [shareID] &&
                bare[0].folders[0].presence == .listed &&
                bareStore.snapshot.trustedMacs[0].catalog == nil &&
                bareStore.snapshot.trustedMacs[0].lastAuthenticatedAt == nil,
              "without a persisted catalog the saved connections are the folder list")

        // The Agent caches its peer list and refreshes it only when it
        // reloads its presentation, so a status reply in the seconds after
        // a browse still carries the catalog from before it. Newest wins:
        // an older catalog, or none at all, does not take the Mac's
        // folders out of the Connections view.
        store.apply(current)
        check(store.snapshot.trustedMacs[0].catalog?.shares.map(\.id) ==
                [shareID, uuid(4)] &&
                store.snapshot.macCards()[0].folders.count == 2,
              "a status reply carrying no catalog leaves the newer one this Mac observed alone")
        let stale = try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 5),
            catalogShareCount: 1)
        store.apply(stale)
        check(store.snapshot.trustedMacs[0].catalog?.observedAt ==
                Date(timeIntervalSinceReferenceDate: 9) &&
                store.snapshot.trustedMacs[0].catalog?.shares.count == 2,
              "a status catalog older than the one on hand does not replace it")
        let newer = try catalogServiceReply(
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 90),
            catalogShareCount: 1)
        store.apply(newer)
        check(store.snapshot.trustedMacs[0].catalog?.observedAt ==
                Date(timeIntervalSinceReferenceDate: 90) &&
                store.snapshot.trustedMacs[0].catalog?.shares.count == 1,
              "a newer status catalog is the Mac's catalog")
        // A revoked epoch's catalog is cleared by the Agent deliberately,
        // so nothing is kept for it.
        let revoked = try revokingCatalogPeer(newer)
        store.apply(revoked)
        check(store.snapshot.trustedMacs[0].catalog == nil,
              "a peer that is no longer active keeps no catalog of its own")
    }

    /// The catalog fixture's peer with its epoch revoked and no catalog,
    /// the shape the Agent reports once a trust is removed.
    private static func revokingCatalogPeer(
        _ reply: RotorFSServiceReply
    ) throws -> RotorFSServiceReply {
        guard let peer = reply.status.trustedPeers?.first else {
            fail("the catalog fixture carries one trusted peer")
        }
        let revoked = RotorFSTrustedPeer(
            id: peer.id, displayName: peer.displayName,
            fingerprint: peer.fingerprint, state: .revoked,
            createdAt: peer.createdAt, activatedAt: peer.activatedAt,
            revokedAt: Date(timeIntervalSinceReferenceDate: 95),
            remoteRevocationAcknowledgedAt: nil,
            routeHints: peer.routeHints, hardwareModel: peer.hardwareModel,
            catalog: nil)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: reply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: reply.status.identity,
                discoveryAvailable: reply.status.discoveryAvailable,
                trustedPeers: [revoked],
                peerControl: reply.status.peerControl,
                shares: reply.status.shares,
                connections: reply.status.connections))
    }

    private static func testFinderOpenRequiresCurrentExactMount() throws {
        let current = try serviceReply(peerState: "active")
        check(
            RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: connectionID, reply: current) ==
                "/Volumes/Engineering",
            "Finder opens only the current exact running mount")

        func statusReply(
            _ connection: RotorFSServiceConnectionStatus
        ) -> RotorFSServiceReply {
            RotorFSServiceReply(
                success: true, message: nil,
                status: RotorFSServiceStatus(
                    agentProcessIdentifier:
                        current.status.agentProcessIdentifier,
                    inventoryError: nil, presentationError: nil,
                    identity: current.status.identity,
                    discoveryAvailable: current.status.discoveryAvailable,
                    trustedPeers: current.status.trustedPeers,
                    peerControl: current.status.peerControl,
                    shares: current.status.shares,
                    connections: [connection]))
        }
        // A stopped connection that took its volume with it has only a
        // stale cached path, and Finder must not be sent to it.
        let stoppedConnection = RotorFSServiceConnectionStatus(
            connection: current.status.connections[0].connection
                .withLiveState(
                    mounted: false, trustState: "pinned_unverified",
                    runtimeTransport: nil, routeClass: nil),
            state: .stopped, processIdentifier: nil, detail: nil)
        check(
            RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: connectionID,
                reply: statusReply(stoppedConnection)) == nil,
            "Finder rejects a saved path after Stop")
        // A session told to stop cannot take its volume with it, and that
        // stranded volume is the one the row tells the user to eject, so
        // the reveal that sits beside the instruction has to work.
        let strandedConnection = RotorFSServiceConnectionStatus(
            connection: current.status.connections[0].connection,
            state: .stopped, processIdentifier: nil,
            detail: "RotorFS disconnected it. The volume is still mounted.")
        check(
            RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: connectionID,
                reply: statusReply(strandedConnection)) ==
                "/Volumes/Engineering",
            "Finder opens a volume a stopped connection left mounted")

        let duplicateStatus = RotorFSServiceStatus(
            agentProcessIdentifier: current.status.agentProcessIdentifier,
            inventoryError: nil, presentationError: nil,
            identity: current.status.identity,
            discoveryAvailable: current.status.discoveryAvailable,
            trustedPeers: current.status.trustedPeers,
            peerControl: current.status.peerControl,
            shares: current.status.shares,
            connections: [
                current.status.connections[0],
                current.status.connections[0],
            ])
        check(
            RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: connectionID,
                reply: RotorFSServiceReply(
                    success: true, message: nil, status: duplicateStatus)) == nil,
            "Finder rejects ambiguous current connection inventory")

        for (label, detail) in [
            (
                "wrong-mount",
                "RotorFS Connection Needs Attention. The mount location does not contain the exact RotorFS connection."
            ),
            (
                "inspection-unavailable",
                "RotorFS Connection Needs Attention. RotorFS could not confirm the mount state."
            ),
        ] {
            let unresolvedConnection = RotorFSServiceConnectionStatus(
                connection: current.status.connections[0].connection
                    .withLiveState(
                        mounted: false, trustState: "pinned_unverified",
                        runtimeTransport: nil, routeClass: nil),
                state: .failed, processIdentifier: 777,
                detail: detail)
            let unresolvedStatus = RotorFSServiceStatus(
                agentProcessIdentifier:
                    current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [unresolvedConnection])
            let unresolvedReply = RotorFSServiceReply(
                success: true, message: nil, status: unresolvedStatus)
            check(
                RotorFSFinderOpenPolicy.currentMountPath(
                    connectionID: connectionID,
                    reply: unresolvedReply) == nil,
                "Finder rejects a \(label) unproved Stop state")

            let store = stubbedStore()
            store.apply(unresolvedReply)
            let mount = store.snapshot.mounts[0]
            check(
                mount.state == .failed && !mount.isMounted &&
                    mount.sessionActive && mount.isOn &&
                    !mount.canReveal &&
                    mount.state.title == "Needs attention" &&
                    mount.rowDetail == detail &&
                    mount.accessibilitySummary.contains(
                        "connection session active"),
                "the UI presents \(label) Stop truth as Needs Attention with the live session on and Finder disabled")
        }

        let exitedUnprovedDetail =
            "RotorFS Connection Needs Attention. The connection process ended, and RotorFS could not read the mount table: the test mount table is unavailable."
        let exitedUnprovedConnection = RotorFSServiceConnectionStatus(
            connection: current.status.connections[0].connection
                .withLiveState(
                    mounted: false, trustState: "pinned_unverified",
                    runtimeTransport: nil, routeClass: nil),
            state: .failed, processIdentifier: nil,
            detail: exitedUnprovedDetail)
        let exitedUnprovedReply = RotorFSServiceReply(
            success: false, message: exitedUnprovedDetail,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [exitedUnprovedConnection]))
        check(
            RotorFSFinderOpenPolicy.currentMountPath(
                connectionID: connectionID,
                reply: exitedUnprovedReply) == nil,
            "Finder rejects an unproved Stop after its session exits")
        let exitedUnprovedStore = stubbedStore()
        exitedUnprovedStore.apply(exitedUnprovedReply)
        let exitedUnprovedMount = exitedUnprovedStore.snapshot.mounts[0]
        check(
            exitedUnprovedMount.state == .failed &&
                !exitedUnprovedMount.isMounted &&
                !exitedUnprovedMount.sessionActive &&
                !exitedUnprovedMount.isOn &&
                exitedUnprovedMount.offersConnect &&
                exitedUnprovedMount.canClearFailure &&
                !exitedUnprovedMount.canReveal &&
                exitedUnprovedMount.state.title == "Needs attention" &&
                exitedUnprovedMount.rowDetail == exitedUnprovedDetail,
            "the UI retains visible Needs Attention detail, offers Connect, and disables Finder after an unproved Stop's session exits")

        let stoppedLiveState = current.status.connections[0].connection
            .withLiveState(
                mounted: false, trustState: "pinned_unverified",
                runtimeTransport: nil, routeClass: nil)
        let stoppingAfterSuccessfulStop = RotorFSServiceConnectionStatus(
            connection: stoppedLiveState,
            state: .stopping, processIdentifier: 778,
            detail: "The mount stopped, but its directory was preserved.")
        let stoppingStore = stubbedStore()
        stoppingStore.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [stoppingAfterSuccessfulStop])))
        let stoppingMount = stoppingStore.snapshot.mounts[0]
        check(
            stoppingMount.sessionActive &&
                stoppingMount.state == .stopping &&
                !stoppingMount.isOn && !stoppingMount.offersConnect &&
                !stoppingMount.canClearFailure &&
                !stoppingMount.canReveal &&
                !stoppingMount.accessibilitySummary.contains(
                    "connection session active"),
            "a successful Stop shows its teardown alone, with no Connect yet")

        let exactAbsentInterruption = RotorFSConnectionInterruption(
            eventID: UUID(), connectionID: connectionID,
            occurredAt: Date(timeIntervalSince1970: 10),
            previousTransport: "authenticated_tcp",
            cause: .transportLost, mountOutcome: .exactAbsent,
            detail: "The exact mount is absent.",
            resumable: false,
            diagnosticReason: .relayEnded)
        let interruptedWithTeardownPID = RotorFSServiceConnectionStatus(
            connection: stoppedLiveState,
            state: .stopping, processIdentifier: 779, detail: nil,
            interruption: exactAbsentInterruption)
        let interruptedStore = stubbedStore()
        interruptedStore.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    current.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: current.status.identity,
                discoveryAvailable: current.status.discoveryAvailable,
                trustedPeers: current.status.trustedPeers,
                peerControl: current.status.peerControl,
                shares: current.status.shares,
                connections: [interruptedWithTeardownPID])))
        let interruptedMount = interruptedStore.snapshot.mounts[0]
        check(
            interruptedMount.sessionActive &&
                interruptedMount.interruption?.mountOutcome == .exactAbsent &&
                !interruptedMount.isOn &&
                !interruptedMount.offersConnect &&
                !interruptedMount.canClearFailure &&
                !interruptedMount.canReveal,
            "an exact-absent interruption shows its teardown alone, with no Connect yet")
    }

    /// The peer epoch a reply carries is the trust's authority: the state
    /// it names reaches the trusted Mac and its connections whatever the
    /// runtime text says, a pending activation authorizes nothing, and the
    /// remote acknowledgment decides whether a revoked tombstone still
    /// waits on the other Mac. What each state is called, and how a row
    /// says it, is the model's and is checked in RotorFSUITests.
    private static func testPeerEpochIsTrustAuthority() throws {
        let store = stubbedStore()
        store.apply(try serviceReply(peerState: "revoked"))

        let mount = store.snapshot.mounts[0]
        check(mount.trust == .revoked && !mount.trust.isTrusted,
              "a revoked peer disables a connection even when its runtime text says verified")
        check(store.snapshot.trustedMacs[0].state == .revoked &&
                store.snapshot.trustedMacs[0]
                    .remoteRevocationAcknowledgmentPending,
              "an unacknowledged revoked tombstone keeps its pending acknowledgment")

        let pendingStore = stubbedStore()
        pendingStore.apply(try serviceReply(
            peerState: "active_pending_confirmation"))
        check(
            pendingStore.snapshot.shares[0].trustedMacs == 0 &&
                pendingStore.snapshot.trustedMacs[0].state ==
                    .activePendingConfirmation &&
                pendingStore.snapshot.trustedMacs[0].canUseTrust == false,
            "a pending activation never counts as an authorized trusted Mac")

        let revokingStore = stubbedStore()
        revokingStore.apply(try serviceReply(peerState: "revoking"))
        check(
            revokingStore.snapshot.trustedMacs[0].state == .revoking &&
                !revokingStore.snapshot.trustedMacs[0]
                    .remoteRevocationAcknowledgmentPending,
            "revoking remains in progress without a remote-acknowledgment claim")

        let acknowledgedRevoked = stubbedStore()
        acknowledgedRevoked.apply(try serviceReply(
            peerState: "revoked", remoteAcknowledgedAt: 3))
        check(
            !acknowledgedRevoked.snapshot.trustedMacs[0]
                .remoteRevocationAcknowledgmentPending,
            "an acknowledged revoked tombstone does not report pending remote acknowledgment")
    }

    private static func testRuntimeSessionsRequireExactActiveTrust() throws {
        let wrongFingerprint = stubbedStore()
        wrongFingerprint.apply(try serviceReply(
            peerState: "active", sessionFingerprint: fingerprint("d")))
        assertRejectedRuntimeSession(
            in: wrongFingerprint,
            "a wrong client fingerprint cannot become a confirmed session")
        check(wrongFingerprint.snapshot.trustedMacs[0].canRemoveTrust,
              "session inconsistency does not block fail-closed trust removal")

        for state in ["active_pending_confirmation", "revoked"] {
            let inactiveTrust = stubbedStore()
            inactiveTrust.apply(try serviceReply(peerState: state))
            assertRejectedRuntimeSession(
                in: inactiveTrust,
                "an exact \(state) trust ID cannot authorize a runtime session")
        }
    }

    private static func assertRejectedRuntimeSession(
        in store: RotorFSUIStore, _ message: String
    ) {
        let share = store.snapshot.shares[0]
        let mac = store.snapshot.trustedMacs[0]
        check(
            share.runtimeSessions.isEmpty &&
                share.runtimeSessionsStale &&
                share.runtimeSessionError?.contains(
                    "can’t match to this folder and a paired Mac") == true &&
                mac.activeSessionCount == nil &&
                mac.sessionInventoryStale &&
                mac.sessionSummary == "Session status unavailable" &&
                mac.accessibilitySummary.contains(
                    "Session status unavailable"),
            message)
    }

    private static func testPhysicalPeerPresentationRetention() throws {
        let store = stubbedStore()
        // The service is there, so the card's reason is the Mac's own.
        store.apply(try catalogServiceReply())
        let peerID = uuid(9)
        // The Mac is on two of this Mac's ports, so the record kept for it
        // while it is briefly away has both links and the port it presents
        // to carry: a retained row that drops them is a Trust sheet that
        // stops saying which cable it pairs over.
        let peer = physicalPeer(
            id: peerID, portLabel: "Thunderbolt 4", linkCount: 2)
        let start = ContinuousClock().now

        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [peer]), observedAt: start)
        check(store.snapshot.physicalPeers.first?.isSelectable == true,
              "a current physical peer is selectable")

        guard let current = store.snapshot.physicalPeers.first else {
            fail("the discovery fixture maps one peer")
        }
        store.beginPairing(with: current)
        check(store.pairing?.phase == .ready,
              "the pairing sheet opens for the peer on the cable")
        let disappearedAt = start.advanced(by: .seconds(1))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(
                status: .noLink, peers: [], detail: "No cable is connected."),
            observedAt: disappearedAt)

        let retained = store.snapshot.physicalPeers.first
        check(store.snapshot.physicalPeers.count == 1 &&
                retained?.mappingState == .recentlyUnavailable &&
                retained?.isSelectable == false &&
                retained?.disabledReason ==
                    "Plug the two computers together again to pair them.",
              "a missing physical peer remains briefly with truthful disabled detail that names no command RotorFS lacks")
        check(retained?.linkCount == 2 && retained?.portLabel == "Thunderbolt 4",
              "the record kept for a Mac off the link lost the cables it was found on")
        let retainedCards = store.macCards.filter { $0.kind == .discovered }
        check(retainedCards.count == 1 &&
                retainedCards[0].kind == .discovered &&
                !retainedCards[0].isOnline && retainedCards[0].isFaded &&
                !retainedCards[0].canTrust &&
                retainedCards[0].trustDisabledReason?.contains(
                    "Plug the two computers together again") == true,
              "the vanished peer stays a dimmed discovered card that cannot be trusted")
        check(store.pairing?.phase == .peerDisappeared,
              "the pairing sheet for the missing peer shows its disappeared notice")
        store.trust()
        check(store.pairing?.phase == .peerDisappeared &&
                store.pairing?.isTrusting == false,
              "Pair is refused for a retained unavailable peer")
        store.cancelPairing()

        let reappearedAt = disappearedAt.advanced(by: .seconds(2))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [peer]), observedAt: reappearedAt)
        check(store.snapshot.physicalPeers.count == 1 &&
                store.snapshot.physicalPeers[0].isSelectable &&
                store.snapshot.physicalPeers[0].mappingState == .ready,
              "a reappearing peer immediately returns to selectable current state")

        let secondDisappearance = reappearedAt.advanced(by: .seconds(1))
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []), observedAt: secondDisappearance)
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: secondDisappearance.advanced(by: .seconds(14)))
        check(store.snapshot.physicalPeers.count == 1,
              "the missing peer remains during the retention horizon")
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: secondDisappearance.advanced(by: .seconds(16)))
        check(store.snapshot.physicalPeers.isEmpty &&
                !store.macCards.contains { $0.kind == .discovered },
              "a later successful scan prunes the peer after the retention horizon")

        // A retained row's trust association is derived, not observed: a
        // trust revoked while the Mac is off the cable must not be
        // re-injected by the next scan, or the Mac loses its card
        // altogether — the trusted loop skips a revoked record and the
        // discovered loop skips a peer a trust claims.
        let revoking = stubbedStore()
        let studioPeer = RotorFSPhysicalPeer(
            discoveryID: uuid(9), displayName: "Studio Mac",
            hostName: "peer-a.local", address: "fe80::1%en3",
            identityFingerprint: fingerprint("c"), controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil)
        revoking.browseCatalog = { _, _ in throw CancellationError() }
        revoking.apply(try! serviceReply(peerState: "active"))
        revoking.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [studioPeer]), observedAt: start)
        check(revoking.snapshot.physicalPeers[0].trustedPeerID == trustID,
              "a Mac on the cable that an active trust claims carries its trust")
        revoking.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: start.advanced(by: .seconds(5)))
        revoking.apply(try! serviceReply(peerState: "revoked"))
        check(revoking.snapshot.physicalPeers[0].trustedPeerID == nil &&
                revoking.macCards.count == 1,
              "revoking the trust of a retained Mac leaves it one card")
        revoking.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: start.advanced(by: .seconds(10)))
        check(revoking.snapshot.physicalPeers[0].trustedPeerID == nil &&
                revoking.macCards.count == 1,
              "the next scan does not re-inject the revoked trust and blank the Mac's card")

        // A Mac that left while discovery was unavailable has an unknown
        // age: the first scan after the outage must not stamp it as having
        // left just now.
        let afterOutage = stubbedStore()
        afterOutage.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [peer]), observedAt: start)
        afterOutage.applyServiceFailure("The service went away.")
        afterOutage.snapshot.physicalPeerInventoryStale = true
        afterOutage.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: []),
            observedAt: start.advanced(by: .seconds(1)))
        check(afterOutage.snapshot.physicalPeers.isEmpty,
              "a Mac missing from the first scan after a discovery outage is not reported as having just left")
    }

    private static func testFingerprintGrid() {
        let full = RotorFSFingerprintText.grid(of: fingerprint("a"))
        let lines = full.split(separator: "\n")
        check(lines.count == 4,
              "a 64-character fingerprint draws as four lines, never an orphan")
        check(lines.allSatisfy { $0.split(separator: " ").count == 4 },
              "every line carries four groups")
        check(lines.allSatisfy { line in
            line.split(separator: " ").allSatisfy { $0.count == 4 }
        }, "every group is four characters")
        check(full.filter { !$0.isWhitespace } == fingerprint("a"),
              "the grid reorders nothing; only spacing separates it from the value")
        check(RotorFSFingerprintText.grid(of: "abc") == "abc",
              "a short fingerprint still renders rather than vanishing")
        check(RotorFSFingerprintText.grid(of: "").isEmpty,
              "an empty fingerprint draws nothing")
    }

    /// Appearance › Folder color is a global preference, so the folder
    /// tiles wear what Finder's folders wear: each name the picker offers
    /// maps to its system colour, Automatic (no value) and an unknown name
    /// fall to the accent, and the store re-reads it on every refresh.
    private static func testFolderTilesFollowFinder() {
        check(RotorFSPalette.folderColorKey == "AppleIconAppearanceTintColor",
              "the folder colour is read from the preference Appearance writes")
        let named: [(String, Color)] = [
            ("Blue", .blue), ("Purple", .purple), ("Pink", .pink),
            ("Red", .red), ("Orange", .orange), ("Yellow", .yellow),
            ("Green", .green), ("Graphite", .gray)]
        check(named.allSatisfy { RotorFSPalette.folderColor(named: $0.0) == $0.1 },
              "every folder colour the picker offers maps to its system colour")
        check(RotorFSPalette.folderColor(named: nil) == RotorFSPalette.accent &&
                RotorFSPalette.folderColor(named: "Mauve") == RotorFSPalette.accent,
              "Automatic and a name this build does not know wear the accent")
        // The store's copy: set in a suite of this run's own, which sits
        // over the global domain the way a value set in Appearance would,
        // and which no other run of this binary, and no capture, reads.
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fail("a temporary preference suite opens")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = stubbedStore()
        store.folderColorDefaults = defaults
        defaults.set("Pink", forKey: RotorFSPalette.folderColorKey)
        store.readFolderColor()
        check(store.folderColorName == "Pink",
              "a refresh reads the folder colour Appearance set")
        defaults.removeObject(forKey: RotorFSPalette.folderColorKey)
        store.readFolderColor()
        check(store.folderColorName ==
                RotorFSPalette.currentFolderColorName(in: defaults),
              "a refresh follows the folder colour back to Automatic")
    }

    /// A Mac seen today is named by the time alone: the time already says
    /// today, so the word would spend width on nothing.
    /// `Not connected \u{00B7} Last seen 1:49 AM` is then one line in its
    /// Other Macs row, as `testOtherMacsRowKeepsItsLineOnOneLine` measures.
    /// Yesterday and older keep the day that makes them readable.
    private static func testLastSeenNamesTheDay() {
        // Today is the day of one moment the test holds, so a midnight
        // that passes during the run moves nothing.
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        guard let today = calendar.date(
            bySettingHour: 1, minute: 49, second: 0, of: now),
            let yesterday = calendar.date(
                byAdding: .day, value: -1, to: today),
            let older = calendar.date(byAdding: .day, value: -8, to: today)
        else { fail("the calendar can name a time today and two before it") }
        let time = today.formatted(date: .omitted, time: .shortened)
        check(RotorFSDateText.lastSeenText(
                today, calendar: calendar, now: now) == time,
              "a Mac last seen today is named by the time alone")
        check(RotorFSDateText.lastSeenText(
                yesterday, calendar: calendar, now: now) ==
                "yesterday at \(yesterday.formatted(date: .omitted, time: .shortened))",
              "yesterday keeps the word that tells it from today")
        check(RotorFSDateText.lastSeenText(
                older, calendar: calendar, now: now) ==
                older.formatted(date: .abbreviated, time: .shortened),
              "anything older is the full date")
    }

    /// The Connections view and its cards lay out in each of these states:
    /// first run, an online trusted Mac with the link live, that Mac
    /// offline, a folder it no longer shares, the checklist on a Mac that
    /// already shares folders, a Mac found on the cable, and a trust in
    /// progress.
    /// What the Connections view draws is compared where its captures are; the
    /// folder row is then compared pixel for pixel across the one value
    /// each pair changes.
    private static func testMacsViewRenders() throws {
        guard sessionHasGraphicAccess else {
            print("SKIP: rendering the Connections view needs a session with graphic access")
            return
        }
        let performance = RotorFSPerformanceModel()
        check(!render(Color.clear, width: 200, height: 200, within: 0.3),
              "the render check rejects a capture that holds no drawing")

        let firstRun = readyStore()
        firstRun.snapshot.fileSystemExtension = .requiresApproval
        // First run is also when macOS has not been asked about
        // notifications, so This Mac's offer is on screen in this capture
        // — under the checklist, and without changing what it says.
        firstRun.snapshot.notificationAuthorization = .notDetermined
        let firstRunChecklist = firstRun.setupChecklist
        check(firstRunChecklist.mode == .checklist &&
                firstRunChecklist.headline == "One step left" &&
                firstRun.snapshot.offersNotificationAuthorization &&
                firstRun.macCards.isEmpty,
              "a Mac with no share and Finder integration pending is one step from ready, and is offered notifications")
        checkMacsViewLaysOut(
            firstRun, performance: performance,
            "the first-run Connections view lays out the checklist and the waiting card under Other Macs")

        let online = stubbedStore()
        online.apply(try catalogServiceReply())
        online.setFileSystemExtensionState(.enabled)
        online.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        check(online.macCards.count == 1 && online.macCards[0].isTrusted &&
                online.macCards[0].isOnline &&
                online.snapshot.hasLiveConnection &&
                online.setupChecklist.mode == .ready,
              "the catalog fixture on the cable is one online trusted Mac with a live link")
        checkMacsViewLaysOut(
            online, performance: performance,
            "the Connections view with a trusted Mac online lays out with the live link")

        let offline = stubbedStore()
        offline.apply(try catalogServiceReply(connectionIsLive: false))
        offline.setFileSystemExtensionState(.enabled)
        // The fixture's share is still being read by the other Mac, which
        // keeps that Mac online and the link live with no cable and
        // nothing of theirs in Finder; drop that session for the no-cable
        // picture.
        check(offline.macCards[0].isOnline &&
                offline.macCards[0].stateLine == nil &&
                offline.macCards[0].route?.title == "Thunderbolt",
              "a Mac reading a share of this one is online by its own session, without a cable")
        offline.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        let offlineCard = offline.macCards[0]
        check(!offlineCard.isOnline && offlineCard.isFaded &&
                offlineCard.folders.count == 2 &&
                offlineCard.folders.allSatisfy(\.isFaded) &&
                offlineCard.stateLine == "Not connected" &&
                offlineCard.route == nil &&
                PortsMacState.of(card: offlineCard) == .away(lastSeen: offlineCard.lastSeen),
              "a trusted Mac off the cable with nothing in Finder is away with its folders last known")
        checkMacsViewLaysOut(
            offline, performance: performance,
            "the Connections view with the Mac offline lays out the faded card")

        let dropped = stubbedStore()
        dropped.apply(try catalogServiceReply(
            catalogShares: [rendersShare],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 100)))
        dropped.setFileSystemExtensionState(.enabled)
        dropped.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        let droppedRows = dropped.macCards[0].folders
        check(droppedRows.count == 2 &&
                droppedRows[1].presence == .dropped &&
                droppedRows[1].attentionLine ==
                    "No longer shared by Studio Mac.",
              "a saved connection the newer catalog no longer lists reads as dropped")
        // No Connect the other Mac is bound to refuse. This one's volume
        // is still in Finder, so Show in Finder keeps the trailing edge
        // and Forget waits behind the eject; the row with nothing mounted
        // is the one that offers Forget there.
        check(!droppedRows[1].offersConnect &&
                droppedRows[1].occupiesSessionOrVolume &&
                droppedRows[1].mustEjectToDisconnect,
              "a dropped row whose volume is still in Finder offers no Connect and keeps Show in Finder")
        checkMacsViewLaysOut(
            dropped, performance: performance,
            "the Connections view with a dropped folder lays out the attention line")

        // The same folder with nothing left in Finder: the row offers
        // Forget rather than Connect, which is all there is to do with a
        // connection the other Mac has stopped serving. The button sits
        // under the sentence that says the folder is gone, where its
        // whole title fits; at the trailing edge of a Mac's panel it
        // would be cut to "Forget Connec…".
        let droppedIdle = stubbedStore()
        droppedIdle.apply(try catalogServiceReply(
            catalogShares: [rendersShare],
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 100),
            connectionIsLive: false))
        droppedIdle.setFileSystemExtensionState(.enabled)
        droppedIdle.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        let idleRow = droppedIdle.macCards[0].folders[1]
        check(idleRow.presence == .dropped && !idleRow.offersConnect &&
                !idleRow.occupiesSessionOrVolume && idleRow.canForget &&
                idleRow.mount != nil,
              "a dropped row with nothing in Finder offers no Connect and can be forgotten")
        captureForReview(
            RotorFSPortsView(store: droppedIdle, performance: performance),
            width: 920, height: 420,
            as: "macs-dropped-folder-forget",
            "the Connections view with a dropped folder renders Forget Connection… under the row's own sentence")

        let approval = stubbedStore()
        approval.apply(try catalogServiceReply())
        approval.setFileSystemExtensionState(.requiresApproval)
        let approvalChecklist = approval.setupChecklist
        check(!approval.snapshot.shares.isEmpty &&
                approvalChecklist.mode == .checklist &&
                approvalChecklist.headline == "One step left" &&
                approvalChecklist.items[1].state == .needsApproval &&
                approvalChecklist.items[1].remedy ==
                    .openFileSystemExtensionsSettings &&
                !approval.macCards.isEmpty &&
                !RotorFSThisMacCard.showsWelcome(
                    approvalChecklist,
                    isInUse: approval.snapshot.hasEverTrustedAMac),
              "a Mac that shares folders shows the checklist, without the welcome, while Finder integration is not allowed, beside the Macs it is paired with")
        captureForReview(
            RotorFSPortsView(store: approval, performance: performance),
            width: 920, height: 640,
            as: "macs-setup-with-shares",
            "the Connections view renders the checklist on a Mac that already shares folders, beside its paired Mac")

        // The Agent answers and reports an inventory it could not read:
        // the service stays available, its health turns action-required,
        // the shares carried forward go stale and their actions with them.
        // The Connections view has no notice of its own, so the This Mac card is
        // where that text has to reach the window — the checklist's
        // Background sharing item, with the Retry the trouble implies.
        let unreadableError =
            "RotorFS could not read the share inventory."
        let unreadable = stubbedStore()
        unreadable.apply(try catalogServiceReply())
        unreadable.setFileSystemExtensionState(.enabled)
        unreadable.apply(try catalogServiceReply(
            inventoryError: unreadableError))
        let unreadableChecklist = unreadable.setupChecklist
        check(unreadable.snapshot.serviceAvailable &&
                unreadable.snapshot.serviceHealth ==
                    .actionRequired(unreadableError) &&
                unreadable.snapshot.notice == unreadableError &&
                unreadable.snapshot.shareInventoryState == .stale &&
                !unreadableChecklist.allDone &&
                unreadableChecklist.mode == .checklist &&
                unreadableChecklist.items[0].state == .failed &&
                unreadableChecklist.items[0].detail == unreadableError &&
                unreadableChecklist.items[0].remedy == .refresh,
              "an inventory the Agent could not read reaches the window through the This Mac card, not a Ready headline over disabled actions")
        checkMacsViewLaysOut(
            unreadable, performance: performance,
            "the Connections view lays out the service notice the This Mac card carries")

        // The same trouble before any inventory ever arrived: nothing is
        // left to list, so the card is the checklist and its headline is
        // not Ready.
        let unreadableFirst = stubbedStore()
        unreadableFirst.apply(try catalogServiceReply(
            inventoryError: unreadableError))
        unreadableFirst.setFileSystemExtensionState(.enabled)
        let firstChecklist = unreadableFirst.setupChecklist
        check(unreadableFirst.snapshot.shares.isEmpty &&
                unreadableFirst.snapshot.shareInventoryState == .unavailable &&
                firstChecklist.mode == .checklist &&
                firstChecklist.headline != "Ready" &&
                firstChecklist.items[0].state == .failed &&
                firstChecklist.items[0].detail == unreadableError &&
                firstChecklist.items[0].remedy == .refresh,
              "with no inventory ever read the same trouble is the checklist's own item, Retry and all")
        checkMacsViewLaysOut(
            unreadableFirst, performance: performance,
            "the Connections view lays out the checklist that carries the service notice")

        // A folder that failed to start is the row's own trouble, not the
        // service's: the Agent answered, its inventories are current, and
        // background sharing — which is working — stays done. Sweeping it
        // into the checklist would take the list away from the row that
        // already says it.
        let shareFailure = "The folder could not be shared."
        let failedShare = stubbedStore()
        failedShare.apply(try catalogServiceReply(
            failedShareDetail: shareFailure))
        failedShare.setFileSystemExtensionState(.enabled)
        let failedShareChecklist = failedShare.setupChecklist
        check(failedShare.snapshot.serviceAvailable &&
                failedShare.snapshot.serviceTrouble == nil &&
                failedShare.snapshot.serviceHealth ==
                    .actionRequired(shareFailure) &&
                failedShare.snapshot.shares.contains {
                    $0.state == .failed && $0.detail == shareFailure
                } &&
                failedShareChecklist.items[0].state == .done &&
                failedShareChecklist.mode == .ready &&
                failedShareChecklist.headline == "Ready",
              "a share that failed to start is the row's trouble: background sharing stays done and the list stays on screen")
        checkMacsViewLaysOut(
            failedShare, performance: performance,
            "the Connections view lays out a failed share on its row, under a Ready headline")

        // A Start the Agent refused is the row's trouble too. The status
        // that came with the refusal is coherent, so the service has
        // nothing wrong with itself, and the row shows the sentence with
        // its own Dismiss — the checklist must not say it again. The menu
        // bar's notice still speaks it, as it speaks a row's failed
        // runtime: only the service's own trouble is scoped away.
        let refusedStart = stubbedStore()
        let coherent = try catalogServiceReply()
        refusedStart.apply(coherent)
        refusedStart.setFileSystemExtensionState(.enabled)
        refusedStart.apply(
            RotorFSServiceReply(
                success: false,
                message: "RotorFS could not share Engineering.",
                status: coherent.status),
            attribution: .row)
        let refusedChecklist = refusedStart.setupChecklist
        check(refusedStart.snapshot.serviceAvailable &&
                refusedStart.snapshot.serviceTrouble == nil &&
                refusedStart.snapshot.serviceHealth ==
                    .actionRequired("RotorFS could not share Engineering.") &&
                refusedChecklist.items[0].state == .done &&
                refusedChecklist.mode == .ready &&
                refusedChecklist.headline == "Ready",
              "a refused Start leaves background sharing done: the row carries the refusal, not the checklist")
        checkMacsViewLaysOut(
            refusedStart, performance: performance,
            "the Connections view lays out a refused row verb under a Ready headline")

        // The same for a connection to another Mac that dropped: it is the
        // other Mac's card that says so, and this Mac's background sharing
        // is not what needs attention.
        let connectionFailure =
            "Disconnected unexpectedly. Connect to open it again."
        let droppedConnection = stubbedStore()
        droppedConnection.apply(try catalogServiceReply(
            failedConnectionDetail: connectionFailure))
        droppedConnection.setFileSystemExtensionState(.enabled)
        let droppedChecklist = droppedConnection.setupChecklist
        check(droppedConnection.snapshot.serviceTrouble == nil &&
                droppedConnection.snapshot.serviceHealth ==
                    .actionRequired(connectionFailure) &&
                droppedChecklist.items[0].state == .done &&
                droppedChecklist.mode == .ready,
              "a connection that dropped belongs to the other Mac's card, not to this Mac's setup")
        checkMacsViewLaysOut(
            droppedConnection, performance: performance,
            "the Connections view lays out a dropped connection under a Ready This Mac card")

        // The Agent stops answering after reporting an inventory it could
        // not read. A service that is gone has no current inventory
        // verdict, so both surfaces say the newer sentence: the card's
        // item and the menu's notice cannot disagree.
        let stoppedDetail = "The RotorFS service stopped answering."
        let stopped = stubbedStore()
        stopped.apply(try catalogServiceReply(inventoryError: unreadableError))
        stopped.setFileSystemExtensionState(.enabled)
        stopped.applyServiceFailure(stoppedDetail)
        let stoppedChecklist = stopped.setupChecklist
        check(stopped.snapshot.notice == stoppedDetail &&
                stopped.snapshot.serviceTrouble == stoppedDetail &&
                stoppedChecklist.items[0].state == .failed &&
                stoppedChecklist.items[0].detail == stoppedDetail &&
                stoppedChecklist.items[0].remedy == .refresh,
              "a service that stopped answering after an inventory error leaves one sentence on both surfaces")

        // The trust records the Mac cards come from could not be
        // described. The menu says "Other computers unavailable."; the dashed
        // card in the Connections view may not go on inviting the user to connect
        // a Mac it cannot know is absent, nor claim it is still looking.
        let macsUnavailable = stubbedStore()
        macsUnavailable.apply(try catalogServiceReply(
            inventoryError: unreadableError))
        macsUnavailable.setFileSystemExtensionState(.enabled)
        check(macsUnavailable.macCards.isEmpty &&
                macsUnavailable.snapshot.trustInventoryState == .unavailable &&
                macsUnavailable.snapshot.macsOutage ==
                    RotorFSUISnapshot.macsUnavailablePlaceholder &&
                macsUnavailable.snapshot.macsOutage ==
                    macsUnavailable.snapshot.macsPlaceholder(
                        empty: "No other Mac yet."),
              "with the trust inventory unreadable the Connections view's Other Macs has the sentence the menu draws")
        checkMacsViewLaysOut(
            macsUnavailable, performance: performance,
            "the Connections view lays out the outage under Other Macs in place of the invitation")
        // The invitation itself is what a list confirmed empty draws, and
        // a cold launch has nothing to report either way.
        check(readyStore().snapshot.macsOutage == nil &&
                stubbedStore().snapshot.macsOutage == nil,
              "a Macs list that is current, or not described yet, is no outage")
        // Background sharing macOS has not been told to allow: the same
        // unread list, and no outage. The card says what the step brings.
        let macsAwaitSetup = stubbedStore()
        macsAwaitSetup.applyServiceFailure("Not allowed yet.")
        check(macsAwaitSetup.snapshot.macsOutage ==
                RotorFSUISnapshot.macsUnavailablePlaceholder,
              "a service that fails for any other reason is still an outage")
        macsAwaitSetup.snapshot.registrationNeedsApproval = true
        check(macsAwaitSetup.macCards.isEmpty &&
                macsAwaitSetup.snapshot.trustInventoryState == .unavailable &&
                macsAwaitSetup.snapshot.macsOutage == nil &&
                macsAwaitSetup.snapshot.macsPlaceholder(
                    empty: "No other Mac yet.") ==
                    "Turn on Background sharing to find other computers.",
              "while background sharing waits on approval Other Macs reports no outage, and the menu says the card's line")
        checkMacsViewLaysOut(
            macsAwaitSetup, performance: performance,
            "the Connections view lays out the setup card under Other Macs in place of the outage")
        // The card's arguments default to off, so dropping one compiles
        // and lays out: its wiring and its words are pinned as written.
        let setupCard = unspaced(try source("App/UI/RotorFSMacCard.swift"))
        let sidebar = unspaced(try source("App/UI/RotorFSPortsView.swift"))
        check(sidebar.contains(
                "scanFailure:store.snapshot.physicalPeerScanFailure,awaitsSetup:store.snapshot.registrationNeedsApproval,") &&
                setupCard.contains(
                    "privatevarisKnownEmpty:Bool{outage==nil&&!awaitsSetup}") &&
                setupCard.contains(
                    "ifawaitsSetup{Text(\"Othercomputers\")}else{RotorFSReportText(sentence:outage??\"PairanotherMac\")}") &&
                setupCard.contains(
                    "Text(awaitsSetup?RotorFSUISnapshot.macsAwaitingSetupLine:isKnownEmpty?") &&
                setupCard.contains("ifletscanFailure,!awaitsSetup{"),
              "while approval is owed the card is titled Other computers, says the setup line, and draws no invitation, outage, spinner or scan warning")
        checkLaysOut(
            RotorFSOtherMacsPlaceholder(
                outage: nil, isLooking: false,
                scanFailure: RotorFSLocalNetworkPermission.pendingDiagnosis,
                localNetworkStore: macsAwaitSetup),
            width: 340,
            "the waiting card lays out the Local Network line with its button")

        let discovered = readyStore()
        discovered.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        let discoveredCard = discovered.macCards.first
        check(discoveredCard?.kind == .discovered &&
                discoveredCard?.canTrust == true &&
                discoveredCard?.pairingCode != nil &&
                discoveredCard.map(PortsMacState.of(card:)) == .notPaired(onCable: true),
              "a Mac on the cable that no trust claims is a discovered card with its code")
        checkMacsViewLaysOut(
            discovered, performance: performance,
            "the Connections view with a discovered Mac lays out")

        let pending = stubbedStore()
        pending.apply(try serviceReply(
            peerState: "active_pending_confirmation"))
        pending.setFileSystemExtensionState(.enabled)
        check(pending.macCards.first?.kind == .pending &&
                pending.macCards.first?.pendingStateLine == "Confirming pairing…",
              "a trust awaiting confirmation is a pending card")
        checkMacsViewLaysOut(
            pending, performance: performance,
            "the Connections view with a trust pending lays out")
        // The same Mac found on the cable: it is online and not drawn
        // paired, and its line is its pairing words rather than "On the
        // cable, not paired", because the card is pending, not discovered.
        pending.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        // (The fixture's share is being read, but a pending card's state
        // comes from its pairing alone, so the live connection does not
        // make it paired.)
        check(pending.macCards.first?.kind == .pending &&
                pending.macCards.first?.isOnline == true &&
                pending.macCards.first.map(PortsMacState.of(card:))?.isPaired == false,
              "an online pending Mac is not drawn paired, so its cables are dashed")

        // A prepared epoch is the one pending state the user can finish:
        // its card offers Connect… while the Mac is on the cable.
        let prepared = stubbedStore()
        prepared.apply(try serviceReply(peerState: "prepared"))
        prepared.setFileSystemExtensionState(.enabled)
        prepared.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        check(prepared.macCards.first?.kind == .pending &&
                prepared.macCards.first?.trustState == .prepared &&
                prepared.macCards.first?.canTrust == true,
              "a prepared trust on the cable is a pending card that can be resumed")
        checkMacsViewLaysOut(
            prepared, performance: performance,
            "the Connections view with a prepared trust lays out its card with Pair…")

        // The folder row, one value at a time.
        let revealRow = folderRow(
            mount: mountedConnection(mountPath: "/Volumes/Engineering"))
        let connectRow = folderRow(mount: nil)
        check(revealRow.canReveal && !revealRow.offersConnect &&
                connectRow.offersConnect && !connectRow.canReveal,
              "a mounted row offers Show in Finder and a catalog-only row offers Connect")

        // The row a lost link leaves behind: the volume is still in
        // Finder, the sentence names the press that resumes it, and the
        // trailing edge carries that press instead of Show in Finder,
        // which keeps its place in the row's menu.
        let reconnectRow = folderRow(mount: interruptedConnection(
            mountPath: "/Volumes/Engineering"))
        check(reconnectRow.offersReconnect && !reconnectRow.offersConnect &&
                !reconnectRow.isReconnecting && reconnectRow.canReveal &&
                reconnectRow.attentionLine ==
                    "Disconnected unexpectedly. Reconnect to use it again.",
              "the interrupted fixture row offers Reconnect under its own sentence")
        let reconnectCapture = folderRowCapture(reconnectRow, height: 140)
        saveCapture(
            reconnectCapture, as: "folder-row-reconnect",
            "the interrupted folder row captures with Reconnect")
        let revealTall = folderRowCapture(revealRow, height: 140)
        check(reconnectCapture != nil && revealTall != nil &&
                reconnectCapture?.tiffRepresentation !=
                    revealTall?.tiffRepresentation,
              "the interrupted row draws its own verb and sentence, not the mounted row's Show in Finder")

        // The cable is there and this folder is not on it: the row gains
        // one quiet line and nothing else — no verb moves, no orange, and
        // the status line still says the access. The line is the Mac
        // details popover's sentence too, which is why the row reads it
        // from the one place it is written.
        let overNetwork = folderRow(
            mount: mountedConnection(
                mountPath: "/Volumes/Engineering",
                transport: .authenticatedTCP),
            cableIsAvailable: true)
        let overNetworkOnly = folderRow(
            mount: mountedConnection(
                mountPath: "/Volumes/Engineering",
                transport: .authenticatedTCP))
        // The wired link one rank down says the same thing in the same
        // shape, and the cable's sentence wins on a row where both are
        // true: one eject and Connect is the whole remedy either way.
        let overWiFi = folderRow(
            mount: mountedConnection(
                mountPath: "/Volumes/Engineering",
                transport: .authenticatedTCP),
            ethernetIsAvailable: true)
        let overWiFiBesideCable = folderRow(
            mount: mountedConnection(
                mountPath: "/Volumes/Engineering",
                transport: .authenticatedTCP),
            cableIsAvailable: true, ethernetIsAvailable: true)
        check(overNetwork.fasterLinkLine ==
                RotorFSMacFolderRow.cableAvailableLine &&
                overWiFi.fasterLinkLine ==
                    RotorFSMacFolderRow.ethernetAvailableLine &&
                overWiFiBesideCable.fasterLinkLine ==
                    RotorFSMacFolderRow.cableAvailableLine &&
                overNetworkOnly.fasterLinkLine == nil &&
                overNetwork.attentionLine == nil &&
                overWiFi.attentionLine == nil &&
                overNetwork.statusLine == overNetworkOnly.statusLine &&
                overWiFi.statusLine == overNetworkOnly.statusLine &&
                overNetwork.offersConnect == overNetworkOnly.offersConnect &&
                overNetwork.offersReconnect == overNetworkOnly.offersReconnect &&
                overWiFi.offersConnect == overNetworkOnly.offersConnect &&
                overWiFi.offersReconnect == overNetworkOnly.offersReconnect &&
                overNetwork.accessibilitySummary.contains(
                    RotorFSMacFolderRow.cableAvailableLine) &&
                overWiFi.accessibilitySummary.contains(
                    RotorFSMacFolderRow.ethernetAvailableLine),
              "the faster link's line is all the row gains, whichever link it names, and a reader who hears the row hears it")
        let cableAvailable = folderRowCapture(overNetwork, height: 140)
        let wiredAvailable = folderRowCapture(overWiFi, height: 140)
        let cableUnmentioned = folderRowCapture(overNetworkOnly, height: 140)
        saveCapture(
            cableAvailable, as: "folder-row-cable-available",
            "the folder row captures its line about the unused cable")
        saveCapture(
            wiredAvailable, as: "folder-row-ethernet-available",
            "the folder row captures its line about the wired link it is not on")
        check(cableAvailable != nil && cableUnmentioned != nil &&
                wiredAvailable != nil &&
                cableAvailable?.tiffRepresentation !=
                    cableUnmentioned?.tiffRepresentation &&
                wiredAvailable?.tiffRepresentation !=
                    cableUnmentioned?.tiffRepresentation &&
                wiredAvailable?.tiffRepresentation !=
                    cableAvailable?.tiffRepresentation,
              "each faster-link line is what a row over the slower one draws, and the two lines are not the same row")

        // The refused rows are captured as tall as the others here: an
        // orange sentence with a button under it does not fit a plain row's
        // 60 pt of height, and a clipped capture would let the comparison
        // pass on a button that was never drawn. The width is the narrow
        // panel's 244 pt of content, which is what the button has to say
        // "Open System Settings…" in.
        let refusal = RotorFSActionErrorPresentation(
            code: "fskit_not_enabled", step: "connection",
            message: "RotorFS Finder integration is not enabled.",
            recovery: "Open System Settings, enable RotorFS in File System Extensions, then retry.")
        let gated = folderRow(mount: nil, error: refusal)
        let remedied = folderRow(
            mount: nil,
            error: RotorFSActionErrorPresentation(
                code: refusal.code, step: refusal.step,
                message: refusal.message, recovery: refusal.recovery,
                remedy: .openFileSystemExtensionsSettings))
        check(gated.attentionLine != nil && connectRow.attentionLine == nil,
              "the store's own error is the row's attention line")
        check(remedied.attentionRemedy == .openFileSystemExtensionsSettings &&
                gated.attentionRemedy == nil,
              "only an error with a remedy puts a button under the attention line")
        let tallConnect = folderRowCapture(connectRow, height: 140)
        let attention = folderRowCapture(gated, height: 140)
        let remedyCapture = folderRowCapture(remedied, height: 140)
        check(tallConnect != nil &&
                revealTall?.tiffRepresentation !=
                    tallConnect?.tiffRepresentation,
              "Show in Finder and Connect draw different rows")
        check(attention != nil,
              "a folder row renders with its attention line")
        check(attention?.tiffRepresentation != tallConnect?.tiffRepresentation,
              "the attention line is what an attended row draws")
        check(remedyCapture != nil &&
                remedyCapture?.tiffRepresentation !=
                    attention?.tiffRepresentation,
              "the remedy button is what a refused row draws under its attention line")

        // The location alone: a row's mount path also decides Show in
        // Finder, so the label is compared by itself.
        let located = capture(
            RotorFSCardRowLabel(
                title: "Engineering", status: "Connected",
                location: "/Volumes/Engineering")
                .padding(18),
            width: 300, height: 96)
        let unlocated = capture(
            RotorFSCardRowLabel(
                title: "Engineering", status: "Connected", location: nil)
                .padding(18),
            width: 300, height: 96)
        check(located != nil && unlocated != nil,
              "the row label renders with and without a location")
        check(located?.tiffRepresentation != unlocated?.tiffRepresentation,
              "the location line is what a row label draws for its path")
    }

    /// The Folder and Mac menus are the rows' and the cards' own verbs for
    /// whatever a click selected: every command is listed once, enabled by
    /// the rule its row applies, and run through the verb its row runs.
    private static func testMenusActOnTheSelection() throws {
        let listed = (RotorFSMapCommand.folderMenu +
            RotorFSMapCommand.macMenu).flatMap { $0 }
        check(Set(listed).count == listed.count &&
                Set(listed) == Set(RotorFSMapCommand.allCases),
              "every command is in the Folder menu or the Mac menu, once")

        let store = stubbedStore()
        store.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        store.setFileSystemExtensionState(.enabled)
        store.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let card = store.macCards.first, card.kind == .trusted,
              let share = store.snapshot.shares.first,
              let open = card.folders.first(where: \.offersConnect) else {
            fail("the idle fixture is one paired Mac with a folder to connect, and a share")
        }
        check(RotorFSMapCommand.allCases.allSatisfy {
            !store.isEnabled($0) && !store.title(of: $0).isEmpty
        }, "with nothing selected every command is listed and none can act")

        // A folder this Mac shares: the sharing commands, and none of a
        // folder on another Mac or of a Mac.
        store.selection = .share(share.id)
        check(store.selectedShare == share && store.selectedMac == nil &&
                store.isEnabled(.changeAccess) &&
                store.isEnabled(.removeShare) &&
                store.isEnabled(.toggleSharing) &&
                store.isEnabled(.copyPath) &&
                store.title(of: .toggleSharing) ==
                    (share.switchIsOn ? "Stop Sharing" : "Start Sharing") &&
                !store.isEnabled(.connect) &&
                !store.isEnabled(.forgetConnection) &&
                !store.isEnabled(.unpair) && !store.isEnabled(.pair),
              "a selected share enables the sharing commands and nothing of another Mac's")
        // The window asking something holds the commands its rows hold.
        store.perform(.changeAccess)
        check(store.accessChange?.share == share &&
                !store.isEnabled(.removeShare) &&
                !store.isEnabled(.toggleSharing),
              "Change Access… from the menu asks in the window's alert, which holds the other commands as it holds the rows")
        store.cancelAccessChange()

        // A folder on another Mac: Connect, and the Mac menu acts on the
        // Mac it is on.
        store.selection = .folder(
            trustID: open.trustID, shareID: open.shareID)
        check(store.selectedFolder?.row == open &&
                store.selectedMac == card &&
                store.isEnabled(.connect) &&
                store.title(of: .connect) == "Connect" &&
                !store.isEnabled(.changeAccess) &&
                !store.isEnabled(.pair) &&
                card.pairingCode != nil &&
                store.isEnabled(.copyPairingCode) &&
                store.isEnabled(.connectAll),
              "a selected folder enables Connect, and the Mac menu acts on the Mac it is on: its code to copy, and Connect All for its two idle folders")
        // Unpair… asks in the window's alert, through the card's verb.
        guard let trusted = store.snapshot.trustedMacs.first(where: {
            $0.id == card.trustID
        }), trusted.canRemoveTrust else {
            fail("the idle fixture's paired Mac can be unpaired")
        }
        check(store.isEnabled(.unpair), "a paired Mac that can be unpaired enables Unpair…")
        store.perform(.unpair)
        check(store.trustRevocation?.mac.id == card.trustID &&
                !store.isEnabled(.unpair) && !store.isEnabled(.connect),
              "Unpair… from the menu asks in the window's alert, which holds the other commands")
        store.cancelTrustRevocation()

        // A Mac that is not paired: Pair…, through the card's own verb.
        let found = readyStore()
        found.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let stranger = found.macCards.first else {
            fail("the discovered fixture is one card")
        }
        found.selection = .mac(stranger.id)
        check(found.isEnabled(.pair) ==
                (found.connectDisabledReason(for: stranger) == nil) &&
                !found.isEnabled(.unpair) && !found.isEnabled(.connectAll),
              "a Mac that is not paired offers Pair… by the card's rule, and nothing of a paired Mac")
        found.perform(.pair)
        check(found.pairing != nil && !found.isEnabled(.pair),
              "Pair… from the menu opens the pairing sheet, which then holds it")

        // A share another Mac has open: Stop Sharing and Remove Share…
        // ask first, as the switch and the row's menu do.
        let busy = stubbedStore()
        busy.apply(try catalogServiceReply())
        busy.setFileSystemExtensionState(.enabled)
        guard let used = busy.snapshot.shares.first,
              busy.snapshot.use(of: used) != .none else {
            fail("the live fixture's share has a Mac using it")
        }
        busy.selection = .share(used.id)
        check(busy.title(of: .toggleSharing) == "Stop Sharing",
              "a share that is on offers Stop Sharing")
        busy.perform(.toggleSharing)
        check(busy.destructiveConfirmation ==
                .stopShare(used, use: busy.snapshot.use(of: used)),
              "Stop Sharing from the menu on a folder in use asks before it stops")
        busy.cancelDestructiveConfirmation()
        busy.perform(.removeShare)
        check(busy.destructiveConfirmation ==
                .removeShare(used, use: busy.snapshot.use(of: used)),
              "Remove Share… from the menu asks, naming who is using the folder")
        busy.cancelDestructiveConfirmation()

        // A selection whose row has left the Connections view selects nothing.
        store.selection = .share(uuid(250))
        check(store.selectedShare == nil &&
                !store.isEnabled(.toggleSharing),
              "a selection that names nothing in the Connections view enables nothing")
    }

    /// What a new user meets, in order: a welcome over a checklist whose
    /// items say what they are for, a found Mac whose one button is the
    /// card's width, and — once the two Macs are paired — a card that says
    /// so in the Connections view and offers every folder at once.
    private static func testFirstFiveMinutes() throws {
        // Monitoring's gauges read against the most their own direction
        // reached in the range, and say so; before the range has loaded
        // they name no peak, and a direction that moved nothing says that.
        check(RotorFSMonitoringDial.referenceLine(
                peak: 18.1e9, value: 17.3e9) == "of 18.1 GB/s peak" &&
                RotorFSMonitoringDial.referenceLine(
                    peak: 7e9, value: 7.2e9) == "of 7.20 GB/s peak" &&
                RotorFSMonitoringDial.referenceLine(peak: nil, value: 7e9)
                    == nil &&
                RotorFSMonitoringDial.referenceLine(peak: 0, value: 0) ==
                    "Nothing in this range",
              "a gauge names the peak it fills towards, never one the history has not shown, and says when its direction moved nothing")
        // One number format on the page: three significant digits.
        check(RotorFSPerformanceUnits.compactBytes(1_020_000_000_000) ==
                "1.02 TB" &&
                RotorFSPerformanceUnits.compactBytes(393_000_000_000) ==
                "393 GB" &&
                RotorFSPerformanceUnits.compactBytes(12_400_000) ==
                "12.4 MB" &&
                RotorFSPerformanceUnits.compactBytes(512) == "512 B" &&
                RotorFSMonitoringView.movedLines(
                    read: 283_580_000_000, written: 5_940_000_000) ==
                    (read: "Read 284 GB", written: "Written 5.94 GB"),
              "totals are written at three significant digits, as the rates are")
        // A session's link is said in the Connections view's words, and the
        // table's header says what it lists.
        check(RotorFSTransport.rdma.linkTitle == "Thunderbolt" &&
                RotorFSTransport.authenticatedTCP.linkTitle == "Network" &&
                RotorFSMonitoringView.sessionColumns.map(\.title) ==
                    ["Folder", "Mac", "Access", "Link"] &&
                RotorFSMonitoringView.sessionsCaption ==
                    "Using folders on this Mac now",
              "the sessions table is headed by what it lists and names each session's link as the Connections view does")

        // A drop on the window or the Dock icon takes a folder, and not a
        // file or a package, which Finder shows as one thing.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotorfs-drop-\(UUID().uuidString)")
        let package = scratch.appendingPathComponent("Thing.app")
        let file = scratch.appendingPathComponent("note.txt")
        try FileManager.default.createDirectory(
            at: package, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: scratch) }
        check(RotorFSFolderDrop.isFolder(scratch) &&
                !RotorFSFolderDrop.isFolder(file) &&
                !RotorFSFolderDrop.isFolder(package) &&
                !RotorFSFolderDrop.isFolder(
                    scratch.appendingPathComponent("missing")) &&
                !RotorFSFolderDrop.isFolder(
                    URL(string: "https://example.com/folder/")!),
              "a drop is taken when it is one real folder, and not a file, a package, something missing or a web address")

        // Each setup item says what it buys, in words of its own, and the
        // welcome says the one thing a window cannot show.
        let purposes = RotorFSSetupItemKind.allCases.map(\.purpose)
        check(Set(purposes).count == RotorFSSetupItemKind.allCases.count &&
                purposes.allSatisfy { $0.hasSuffix(".") && $0.count > 20 } &&
                RotorFSThisMacCard.welcomeDetail.contains("menu bar") &&
                RotorFSThisMacCard.welcomeDetail.contains("Thunderbolt"),
              "every setup item says what it is for, and the welcome names the cable and the menu bar")

        let fresh = stubbedStore()
        fresh.apply(try catalogServiceReply())
        fresh.setFileSystemExtensionState(.enabled)
        fresh.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let paired = fresh.macCards.first, paired.trustedSince != nil else {
            fail("the catalog fixture is one paired Mac with the day it was paired")
        }

        // Connect All has something to say only where a row's Connect
        // does not: two folders or more to open, and none open or coming.
        // The live fixture has one of its two folders open already.
        check(paired.folders.count == 2 &&
                paired.folders.contains(where: \.occupiesSessionOrVolume) &&
                !RotorFSMacCard.offersConnectAll(paired),
              "a Mac with a folder already open offers no Connect All: a row's own Connect does what is left")
        let offline = stubbedStore()
        offline.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        offline.setFileSystemExtensionState(.enabled)
        offline.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let idle = offline.macCards.first else {
            fail("the idle fixture is one paired Mac")
        }
        check(idle.folders.filter(\.offersConnect).count == 2 &&
                !idle.folders.contains(where: \.occupiesSessionOrVolume) &&
                RotorFSMacCard.offersConnectAll(idle),
              "a paired Mac with two folders to open and none open offers Connect All")
        let found = readyStore()
        found.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        check(found.macCards.first.map(RotorFSMacCard.offersConnectAll) == false,
              "a Mac that is not paired offers no Connect All")

        guard sessionHasGraphicAccess else {
            print("SKIP: first-run rendering needs a session with graphic access")
            return
        }
        // The welcome is drawn on a Mac that has never been set up, and
        // not on one whose setup is done.
        let unset = stubbedStore()
        unset.snapshot.serviceAvailable = true
        unset.snapshot.serviceHealth = .ready
        unset.snapshot.shareInventoryAvailable = true
        unset.snapshot.mountInventoryAvailable = true
        unset.snapshot.trustInventoryAvailable = true
        unset.snapshot.lastUpdated = Date()
        unset.setFileSystemExtensionState(.requiresApproval)
        check(unset.setupChecklist.mode == .checklist,
              "a Mac with Finder integration still to allow is on its checklist")
        // The welcome is for a first run: the checklist is the card and no
        // Mac is known. A Mac that has paired before, and a Mac whose
        // setup is done, get none.
        check(RotorFSThisMacCard.showsWelcome(
                unset.setupChecklist, isInUse: false) &&
                !RotorFSThisMacCard.showsWelcome(
                    unset.setupChecklist, isInUse: true) &&
                !RotorFSThisMacCard.showsWelcome(
                    readyStore().setupChecklist, isInUse: false),
              "the welcome is drawn over the checklist of a Mac that has never paired, and nowhere else")
        // A window that opens before the service has answered. This Mac's
        // card is its header with Checking…, and Other Macs is empty:
        // neither the welcome, the checklist, Looking on Thunderbolt… nor
        // the invitation to pair is drawn for a Mac whose setup and
        // pairings are not known yet.
        let launching = stubbedStore()
        for (appearance, name) in appearances {
            let launch = capture(
                RotorFSPortsView(
                    store: launching, performance: RotorFSPerformanceModel()),
                width: 920, height: 640, appearance: appearance)
            if let image = launch?.cgImage,
               let text = try recognizedText(
                image, appearance: appearance, expecting: ["Checking"]) {
                noteReading(text.contains("Checking") &&
                        !text.contains("Welcome") &&
                        !text.contains("Pair another Mac") &&
                        !text.contains("Background sharing") &&
                        !text.contains("Thunderbolt"),
                      "the \(name) Connections view before the first answer draws Checking… and neither the welcome, the checklist, Looking on Thunderbolt… nor the invitation to pair: \(text)")
            }
            saveCapture(
                launch, as: "macs-launch-checking-\(name)",
                "the \(name) Connections view before the service has answered captures")
        }
        for (appearance, name) in appearances {
            captureForReview(
                RotorFSPortsView(
                    store: unset, performance: RotorFSPerformanceModel()),
                width: 920, height: 640, appearance: appearance,
                as: "macs-welcome-\(name)",
                "the \(name) Connections view on a Mac being set up captures for review")
            captureForReview(
                RotorFSPortsView(
                    store: offline, performance: RotorFSPerformanceModel()),
                width: 920, height: 640, appearance: appearance,
                as: "macs-connect-all-\(name)",
                "the \(name) Connections view with a paired Mac and nothing open captures for review")
        }
    }

    /// A second trusted Mac beside the catalog fixture's, with its own
    /// folder and its own running connection: two Macs on two cables, both
    /// moving bytes.
    private static func twoTrustedMacsReply() throws -> RotorFSServiceReply {
        let base = try catalogServiceReply()
        guard let first = base.status.trustedPeers?.first else {
            fail("the catalog fixture carries one trusted peer")
        }
        let secondTrust = uuid(21)
        let captures = RotorFSRemoteShare(
            id: uuid(22), name: "Captures", port: 19_823,
            access: .readWrite, desiredState: .running,
            available: true, unavailableReason: nil)
        let second = RotorFSTrustedPeer(
            id: secondTrust, displayName: "Lab Mac mini",
            fingerprint: fingerprint("e"), state: first.state,
            createdAt: first.createdAt, activatedAt: first.activatedAt,
            revokedAt: nil, remoteRevocationAcknowledgedAt: nil,
            routeHints: first.routeHints,
            hardwareModel: "Mac16,10",
            catalog: RotorFSPeerCatalogSnapshot(
                observedAt: Date(timeIntervalSinceReferenceDate: 9),
                shares: [captures]))
        let connection = RotorFSServiceConnectionStatus(
            connection: RotorFSConnectionRecord(
                id: uuid(23), peerTrustID: secondTrust,
                remoteShareID: captures.id,
                cachedPeerName: "Lab Mac mini", cachedShareName: "Captures",
                cachedPort: captures.port, mountPath: "/Volumes/Captures",
                mounted: true, cachedAccess: .readWrite,
                catalogObservedAt: Date(timeIntervalSinceReferenceDate: 9),
                trustState: "verified", runtimeTransport: "rdma",
                routeClass: nil),
            state: .running, processIdentifier: 790, detail: nil)
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: base.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: base.status.identity,
                discoveryAvailable: base.status.discoveryAvailable,
                trustedPeers: [first, second],
                peerControl: base.status.peerControl,
                shares: base.status.shares,
                connections: base.status.connections + [connection]))
    }

    /// A Mac on the cable under a fingerprint of its own, so two trusted
    /// Macs — or a trusted Mac and a stranger — can be on it at once.
    private static func cabledPeer(
        id: UUID, name: String, fingerprint: String
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: id, displayName: name,
            hostName: "\(id.uuidString.prefix(4)).local",
            address: "fe80::\(id.uuidString.prefix(2))%en5",
            identityFingerprint: fingerprint, controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en5", rdmaDevice: "rdma_en5",
            mappingState: .ready, disabledReason: nil)
    }

    /// The pairing code on a Mac this one has not trusted yet, drawn the
    /// size the Trust sheet draws it. Both Macs derive the code from the
    /// two fingerprints alone, so it is on both cards the moment the cable
    /// is in; making it the loudest thing on the card is what lets the two
    /// people read it to each other before either of them presses
    /// Connect…, whichever Mac that turns out to be.
    private static func testDiscoveredCardShowsTheCodeLarge() throws {
        // 34 pt is the sheet's size and the card takes it unscaled, so the
        // fit is measured rather than assumed: the widest code the
        // alphabet can spell has to stay inside the panel's content width
        // in the least window. Measured here, a
        // change to the size, the weight or the tracking is caught by a
        // failing test rather than by a clipped code on someone's screen.
        let system = NSFont.systemFont(ofSize: 34, weight: .semibold)
        let rounded = system.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: 34) } ?? system
        func codeWidth(_ text: String) -> CGFloat {
            NSAttributedString(string: text, attributes: [
                .font: rounded, .kern: 2,
            ]).size().width
        }
        guard let widest = RotorFSPairingCode.alphabet.max(by: {
            codeWidth(String($0)) < codeWidth(String($1))
        }) else { fail("the pairing alphabet has a widest symbol") }
        let worstCase = RotorFSPairingCode.display(
            String(repeating: widest, count: RotorFSPairingCode.length))
        // The narrow panel, in the least window, less its 14 pt sides.
        check(codeWidth(worstCase) <= PortsStageMetrics.panelWidth(stageWidth: 0) - 28,
              "the widest code the alphabet can spell fits the narrow panel at the pairing sheet's own size")

        let discovered = readyStore()
        discovered.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let card = discovered.macCards.first else {
            fail("the discovered fixture is one card")
        }
        // VoiceOver hears the code spelled out, group by group, never its
        // display form, whose separator it would read and whose "7K2" it
        // would read as a number.
        check(RotorFSPairingCode.spoken("7K2F9Q") ==
                Text("\(Text(verbatim: "7K2").speechSpellsOutCharacters()), \(Text(verbatim: "F9Q").speechSpellsOutCharacters())"),
              "a pairing code is spoken character by character, group by group")
        check(card.kind == .discovered && card.pairingCode != nil &&
                !card.accessibilitySummary.contains("pairing code") &&
                card.spokenSummary == Text(
                    "\(Text(card.accessibilitySummary)), pairing code \(RotorFSPairingCode.spoken(card.pairingCode!))"),
              "the discovered card has a code, and says it once as a card, spelled out")

        // A Mac whose own identity has no fingerprint derives no code, so
        // the card draws no plate rather than a large dash nothing on the
        // card explains. The two captures differ for that reason alone.
        let codeless = readyStore()
        codeless.snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: nil, detail: nil,
            hardwareModel: "Mac15,14")
        codeless.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let codelessCard = codeless.macCards.first else {
            fail("the codeless fixture is one card")
        }
        check(codelessCard.kind == .discovered &&
                codelessCard.pairingCode == nil,
              "a Mac with no fingerprint of its own has a discovered card and no code")

        // A disabled Connect… writes its reason under the button as well
        // as into its tooltip: a dimmed button whose explanation is a
        // hover away leaves the reader of the card with nothing to read.
        // The open Trust sheet is that reason here.
        let refused = readyStore()
        refused.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let refusedPeer = refused.snapshot.physicalPeers.first,
              let refusedCard = refused.macCards.first else {
            fail("the refused fixture is one discovered Mac")
        }
        refused.beginPairing(with: refusedPeer)
        check(refused.connectDisabledReason(for: refusedCard) ==
                "Finish or cancel the open pairing sheet first.",
              "an open pairing sheet is why Pair… on the card behind it is disabled")

        guard sessionHasGraphicAccess else {
            print("SKIP: card rendering needs a session with graphic access")
            return
        }
        // The reason takes room the card did not need without one, which
        // is what proves it is drawn rather than only held.
        let unexplained = NSHostingView(
            rootView: RotorFSMacCard(card: card, store: discovered)
                .frame(width: 300))
        unexplained.layoutSubtreeIfNeeded()
        let explained = NSHostingView(
            rootView: RotorFSMacCard(card: refusedCard, store: refused)
                .frame(width: 300))
        explained.layoutSubtreeIfNeeded()
        check(explained.fittingSize.height > unexplained.fittingSize.height,
              "a disabled Pair… on the card says nothing under the button")
        // The card at its own width, in both appearances, so the code can
        // be read against the rest of the card rather than against a
        // window's worth of other drawing.
        for (appearance, name) in appearances {
            let withCode = capture(
                RotorFSMacCard(card: card, store: discovered).padding(20),
                width: 340, height: 260, appearance: appearance)
            saveCapture(withCode, as: "mac-card-discovered-\(name)",
                        "the \(name) discovered card captures with its code")
            let withoutCode = capture(
                RotorFSMacCard(card: codelessCard, store: codeless)
                    .padding(20),
                width: 340, height: 260, appearance: appearance)
            saveCapture(withoutCode, as: "mac-card-discovered-codeless-\(name)",
                        "the \(name) discovered card captures without a code")
            check(withCode != nil && withoutCode != nil &&
                    withCode?.tiffRepresentation
                        != withoutCode?.tiffRepresentation,
                  "the \(name) discovered card draws its code plate, and drops it with no code to draw")
            // The whole Connections view in the two states a first run passes
            // through: nothing on the cable, then a Mac found on it.
            captureForReview(
                RotorFSPortsView(
                    store: readyStore(),
                    performance: RotorFSPerformanceModel()),
                width: 920, height: 640, appearance: appearance,
                as: "macs-first-run-\(name)",
                "the \(name) Connections view with no Mac on the cable captures for review")
            captureForReview(
                RotorFSPortsView(
                    store: discovered,
                    performance: RotorFSPerformanceModel()),
                width: 920, height: 640, appearance: appearance,
                as: "macs-new-mac-\(name)",
                "the \(name) Connections view with a Mac found on the cable captures for review")
        }
    }

    /// The line a reader sees most under another Mac's name — a trusted
    /// Mac off the cable, whose line carries the time it left — is one line
    /// in its Other Macs row.
    ///
    /// Both halves measure rather than assume: the width against the row,
    /// then the row's laid-out height against the same row whose line is
    /// the state word alone. The string is the one the row will draw, so a
    /// locale whose time format is far longer than `8:29 PM` fails this
    /// honestly rather than being waved through by a literal.
    private static func testOtherMacsRowKeepsItsLineOnOneLine() throws {
        let offline = stubbedStore()
        offline.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        offline.setFileSystemExtensionState(.enabled)
        // The Mac was on the cable a moment ago, so the card is dated by
        // the clock and its subtitle takes the `Last seen <time>` form.
        let seen = ContinuousClock().now
        offline.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]), observedAt: seen)
        offline.applyPhysicalPeerDiscovery(
            physicalDiscovery(
                status: .noLink, peers: [], detail: "No cable is connected."),
            observedAt: seen.advanced(by: .seconds(1)))
        guard let card = offline.macCards.first else {
            fail("the offline fixture is one card")
        }
        guard card.kind == .trusted && !card.isOnline,
              let lastSeen = card.lastSeen else {
            fail("the fixture is one trusted Mac off the cable, dated by when it left")
        }

        // The line is named on the day the Mac left, so a midnight that
        // passes during the run moves nothing.
        let line = PortsMacState.of(card: card).line(link: nil, now: lastSeen)
        let width = NSAttributedString(string: line, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .caption1),
        ]).size().width
        // The row the sidebar gives Other Macs: the sidebar less its 16 pt
        // sides.
        check(line.hasPrefix(RotorFSMacCardPresentation.notConnectedLine + " \u{00B7} Last seen") &&
                width <= PortsStageMetrics.sidebarWidth - 32,
              "a trusted Mac's state line with its last-seen time fits its Other Macs row")

        guard sessionHasGraphicAccess else {
            print("SKIP: card layout needs a session with graphic access")
            return
        }
        // Two rows differing in one value: the time. The state word alone
        // is one line at any width, so a row no taller than that one is a
        // row whose time laid out on the line rather than under it.
        func row(_ status: String) -> NSHostingView<some View> {
            let mac = PortsStageMac(
                id: card.id, name: card.displayName, isThisMac: false, chassis: nil,
                ports: [], status: status)
            let view = NSHostingView(rootView: PortsOtherMacRow(
                mac: mac, rate: nil, readColor: .cyan, writeColor: .purple)
                .frame(width: PortsStageMetrics.sidebarWidth - 32))
            view.layoutSubtreeIfNeeded()
            return view
        }
        check(abs(row(line).fittingSize.height -
                    row(RotorFSMacCardPresentation.notConnectedLine).fittingSize.height) < 1,
              "the row of a Mac off the cable is no taller than the same row whose line is the state word alone")
    }

    /// The two appearances every capture of the Connections view is taken in.
    /// Dark is the reference look and must stay as it is; light is held to
    /// the same checks.
    private static let appearances: [(NSAppearance.Name, String)] = [
        (.aqua, "light"), (.darkAqua, "dark"),
    ]

    /// The Connections view in both appearances, measured rather than merely
    /// rendered: it paints its own ground, which a Mac going away does not
    /// change, and each capture is the appearance it is named for.
    private static func testMacsViewSurfacesFollowTheAppearance() throws {
        guard sessionHasGraphicAccess else {
            print("SKIP: appearance rendering needs a session with graphic access")
            return
        }
        let performance = RotorFSPerformanceModel()
        let online = stubbedStore()
        online.apply(try catalogServiceReply())
        online.setFileSystemExtensionState(.enabled)
        online.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        check(online.macCards.count == 1 && !online.macCards[0].isFaded,
              "the online fixture is one card at full strength")

        let offline = stubbedStore()
        offline.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        offline.setFileSystemExtensionState(.enabled)
        // The Mac was on the cable a moment ago, so the card is dated by
        // the clock rather than by the fixture's epoch, and the capture
        // carries the header a reader sees most:
        // `Not connected \u{00B7} Last seen 1:49 AM`.
        let seen = ContinuousClock().now
        offline.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]), observedAt: seen)
        offline.applyPhysicalPeerDiscovery(
            physicalDiscovery(
                status: .noLink, peers: [], detail: "No cable is connected."),
            observedAt: seen.advanced(by: .seconds(1)))
        guard let offlineCard = offline.macCards.first,
              let lastSeen = offlineCard.lastSeen else {
            fail("the offline fixture is one card dated by when its Mac left")
        }
        check(offline.macCards.count == 1 && offlineCard.isFaded &&
                !offlineCard.isOnline && offlineCard.kind == .trusted &&
                // The faded card still carries its verbs, so the capture
                // is of a card with live buttons on greyed rows.
                offlineCard.allowsFolderActions &&
                offlineCard.folders.contains(where: \.offersConnect) &&
                // Dated by the moment the store stamped as the Mac left
                // the cable, not by the trust's last authentication.
                offline.snapshot.physicalPeers.compactMap(\.lastSeenAt) == [lastSeen] &&
                offline.snapshot.trustedMacs.first?.lastAuthenticatedAt != lastSeen &&
                RotorFSDateText.lastSeenText(lastSeen, now: lastSeen) ==
                    lastSeen.formatted(date: .omitted, time: .shortened),
              "the offline fixture is one faded card dated by the moment its Mac left the cable, which reads as the time alone")

        var grounds: [String: CGFloat] = [:]
        for (appearance, name) in appearances {
            let onlineMacs = capture(
                RotorFSPortsView(store: online, performance: performance),
                width: 920, height: 640, appearance: appearance)
            saveCapture(onlineMacs, as: "macs-online-\(name)",
                        "the \(name) Connections view captures with a trusted Mac online")
            let offlineMacs = capture(
                RotorFSPortsView(store: offline, performance: performance),
                width: 920, height: 640, appearance: appearance)
            saveCapture(offlineMacs, as: "macs-offline-\(name)",
                        "the \(name) Connections view captures with the Mac away")
            guard let onlineMacs, let offlineMacs else {
                fail("the \(name) Connections view captures online and offline")
            }
            // The sidebar's foot, under everything it lists: the page's
            // own ground, the same with the Mac online and away.
            let ground = color(of: onlineMacs, x: 900, y: 630, width: 920)
            grounds[name] = luminance(ground)
            check(ground.alphaComponent == 1,
                  "the \(name) Connections view paints its own ground rather than leaving the window to it")
            check(color(of: offlineMacs, x: 900, y: 630, width: 920) == ground,
                  "the \(name) Connections view keeps its ground with the Mac away")
            // The panel a click on the Mac docks, on the window's ground:
            // its folders with their verbs, and Details at its foot.
            for (store, state) in [(online, "online"), (offline, "away")] {
                guard let card = store.macCards.first else { continue }
                captureForReview(
                    PortsPanel(
                        title: card.displayName,
                        subtitle: PortsMacState.of(card: card).line(link: nil),
                        close: {}
                    ) {
                        RotorFSMacCard(card: card, store: store)
                    }
                    .frame(width: 320)
                    .padding(12)
                    .background(.background),
                    width: 344, height: 420, appearance: appearance,
                    as: "macs-panel-\(state)-\(name)",
                    "the \(name) panel of a Mac \(state) captures for review")
            }
        }

        // Every check above compares a capture with itself, so all of them
        // would pass on two captures of the same appearance — which is what
        // a capture window that ignored the appearance it was handed would
        // write. The two grounds are most of the scale apart, so one
        // comparison across the pair proves each capture is the appearance
        // it is named for.
        guard let darkGround = grounds["dark"], let lightGround = grounds["light"] else {
            fail("the Connections view captures in both appearances")
        }
        check(darkGround + 0.3 < lightGround,
              "the dark Connections view is darker than the light one, so each capture took the appearance it asked for")
    }

    /// The Trust sheet on the store's current pairing state, as the window
    /// presents it.
    private static func pairingSheet(
        _ store: RotorFSUIStore, showsFingerprints: Bool = false
    ) -> RotorFSPairingSheet {
        guard let state = store.pairing else {
            fail("the pairing sheet needs a pairing state to present")
        }
        return RotorFSPairingSheet(
            state: state, store: store, showsFingerprints: showsFingerprints)
    }

    private static func shareFolderSheet(
        _ store: RotorFSUIStore
    ) -> RotorFSShareFolderSheet {
        guard let sheet = store.shareFolderSheet else {
            fail("the Share a Folder sheet needs a sheet state to present")
        }
        return RotorFSShareFolderSheet(sheet: sheet, store: store)
    }

    /// The window's sheets and the Mac card's popover lay out in each phase
    /// the store puts them in: the Trust sheet ready, trusting, with its Mac
    /// gone and failed; the decision sheet, and its refusal; Share a Folder
    /// with a folder, without one, and failed; the Mac details popover for
    /// an online trusted Mac and for one off the cable. Each draws where
    /// two captures differ by one line, or, for the two sheets nothing else
    /// compares, in one capture of its fullest phase.
    private static func testMacsViewSheetsRender() throws {
        guard sessionHasGraphicAccess else {
            print("SKIP: sheet rendering needs a session with graphic access")
            return
        }
        let pairing = readyStore()
        pairing.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let peer = pairing.snapshot.physicalPeers.first else {
            fail("the discovery fixture yields one Mac on the cable")
        }
        pairing.beginPairing(with: peer)
        check(pairing.pairing?.phase == .ready &&
                pairing.pairing?.canTrust == true &&
                pairing.pairing?.code?.count == 6 &&
                pairing.pairing?.code.map(RotorFSPairingCode.display)?.count == 9 &&
                pairing.pairing?.title == "Pair with MacBook?",
              "Pair… on a discovered Mac opens the pairing sheet with the code derived")
        check(pairing.pairing?.linkLine == nil,
              "one cable to a Mac put a line about the cable on its sheet")

        // The same sheet for a Mac on both of this Mac's ports: one more
        // line under the code, naming the port the pairing runs over. The
        // two captures differ for that line alone.
        let twoLinks = readyStore()
        twoLinks.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            physicalPeer(id: uuid(9), portLabel: "Thunderbolt 4",
                         linkCount: 2),
        ]))
        guard let twoLinkPeer = twoLinks.snapshot.physicalPeers.first else {
            fail("the two-link fixture yields one Mac on the cable")
        }
        twoLinks.beginPairing(with: twoLinkPeer)
        check(twoLinks.pairing?.linkLine == "Pairing over Thunderbolt 4.",
              "a Mac found on two ports did not carry the port its sheet pairs over")
        // The same count reaches the Connections view: the card carries the links
        // the scan has the Mac on now, and the cable's label says how many
        // once there is more than one — in words to VoiceOver, which would
        // read the sign as "times". A label that names another transport
        // takes no count, since the count is of Thunderbolt links.
        check(twoLinks.macCards.first?.thunderboltLinks == 2 &&
                pairing.macCards.first?.thunderboltLinks == 1,
              "a discovered card counts the Thunderbolt links the scan found")
        let trustedTwoLinks = stubbedStore()
        trustedTwoLinks.apply(try twoTrustedMacsReply())
        trustedTwoLinks.setFileSystemExtensionState(.enabled)
        trustedTwoLinks.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            cabledStudioMac(),
            RotorFSPhysicalPeer(
                discoveryID: uuid(20), displayName: "Lab Mac mini",
                hostName: "lab.local", address: "fe80::20%en5",
                identityFingerprint: fingerprint("e"), controlPort: 19_819,
                protocolVersion: 2, bridgeMember: "en5",
                rdmaDevice: "rdma_en5", mappingState: .ready,
                disabledReason: nil, linkCount: 2),
        ]))
        let trustedLinks = Dictionary(uniqueKeysWithValues:
            trustedTwoLinks.macCards.map { ($0.displayName, $0.thunderboltLinks) })
        var staleScan = trustedTwoLinks.snapshot
        staleScan.physicalPeerInventoryStale = true
        check(trustedLinks["Lab Mac mini"] == 2 &&
                trustedLinks.values.filter { $0 == 1 }.count == 1 &&
                staleScan.macCards().allSatisfy { $0.thunderboltLinks == 1 },
              "a trusted card counts its Mac's links while the scan is current, and one when it is not")
        let labMac = PortsStageMac(
            id: "lab", name: "Lab Mac mini", isThisMac: false, chassis: nil, ports: [],
            status: PortsMacState.routeTitle(transport: "Thunderbolt", thunderboltLinks: 3))
        check(PortsMacState.routeTitle(transport: "Thunderbolt", thunderboltLinks: 2) ==
                "Thunderbolt · 2 links" &&
                PortsMacState.routeTitle(transport: "Thunderbolt", thunderboltLinks: 1) ==
                    "Thunderbolt" &&
                PortsMacState.routeTitle(transport: "Ethernet", thunderboltLinks: 2) ==
                    "Ethernet" &&
                PortsMacState.routeTitle(
                    transport: "Thunderbolt + Network", thunderboltLinks: 3) ==
                    "Thunderbolt + Network" &&
                PortsStageMetrics.spokenLabel(for: labMac, rate: nil) ==
                    "Lab Mac mini, Thunderbolt, 3 links",
              "a Mac's route counts its Thunderbolt links, and says the count in words")
        if sessionHasGraphicAccess {
            let oneLink = capture(pairingSheet(pairing), width: 560, height: 430)
            let bothLinks = capture(
                pairingSheet(twoLinks), width: 560, height: 430)
            check(oneLink != nil && bothLinks != nil &&
                    oneLink?.tiffRepresentation != bothLinks?.tiffRepresentation,
                  "the pairing sheet draws the same thing with one cable and with two")
        }
        // Each phase the store puts the sheet in lays out; what Trust and
        // Retry may do in each is the sheet state's own, in RotorFSUITests.
        pairing.pairing?.phase = .trusting
        checkLaysOut(pairingSheet(pairing),
                     width: 560,
                     "the pairing sheet lays out its progress")
        // The wait on the other Mac's person: the same sheet, the same
        // code, a spinner and the sentence that keeps the comparison in
        // front of both of them, with Cancel live and Trust disabled.
        // Captured in both appearances, since it is the half of a pairing
        // a person spends the longest looking at.
        pairing.pairing?.phase = .waitingForPeer
        for (appearance, name) in appearances {
            captureForReview(
                pairingSheet(pairing)
                    .background(Color(nsColor: .windowBackgroundColor)),
                width: RotorFSPairingSheet.width,
                height: RotorFSPairingSheet.height,
                appearance: appearance,
                as: "trust-waiting-\(name)",
                "the \(name) pairing sheet captures its wait for the other Mac")
        }
        pairing.pairing?.phase = .peerDisappeared
        checkLaysOut(pairingSheet(pairing),
                     width: 560,
                     "the pairing sheet lays out the Mac having left the cable")
        pairing.pairing?.phase = .failed(RotorFSActionErrorPresentation(
            code: "peer_unreachable", step: "peer_trust",
            message: "MacBook did not answer on the Thunderbolt link.",
            recovery: "Confirm the Thunderbolt cable and the code on the other Mac, then try again."))
        checkLaysOut(pairingSheet(pairing),
                     width: 560,
                     "the pairing sheet lays out its failure and Retry")
        // The failed sheet's own laid-out height, taken with the
        // fingerprints expanded so the measurement is the content's
        // rather than the 430 pt floor's. It is compared with the ready
        // sheet's below, where that one is measured.
        let failedSheet = NSHostingView(
            rootView: pairingSheet(pairing, showsFingerprints: true))
        failedSheet.layoutSubtreeIfNeeded()
        let failedHeight = failedSheet.fittingSize.height
        pairing.retryPairing()
        check(pairing.pairing?.phase == .ready,
              "Retry returns the pairing sheet to ready")
        // Expanded, the sheet still fits the window it is presented on:
        // the two fingerprints sit side by side and the sheet is capped at
        // 560 pt, so the footer draws inside the frame rather than being
        // pushed off the bottom of the window.
        check(pairing.pairing?.localFingerprint != nil,
              "the ready sheet has both fingerprints to show")
        // The sheet's own laid-out height, not merely that something draws
        // at the bottom: stacked, the two grids measure 622 pt, which the
        // cap then clamps to exactly 560 — a clamp that cuts the title
        // and the buttons off both ends. Two columns lay out at 517, so
        // the strict comparison is what tells the two apart.
        let expandedSheet = NSHostingView(
            rootView: pairingSheet(pairing, showsFingerprints: true))
        expandedSheet.layoutSubtreeIfNeeded()
        check(expandedSheet.fittingSize.height <
                RotorFSPairingSheet.maximumHeight,
              "the expanded pairing sheet lays out inside its cap instead of being clamped to it")
        // The standing explanation leaves the sheet while a failure is on
        // it. The failure's message and recovery lay out within 2 pt of
        // the instruction they replace, so the two sheets are comparable:
        // a sheet keeping the sentence measures 519 against this one's
        // 517, and one withholding it measures 475 — the paragraph's two
        // lines and the spacing above them.
        check(failedHeight + 20 < expandedSheet.fittingSize.height,
              "the pairing sheet kept its standing explanation under the failure")
        // A failure long enough to want more than the cap is the one case
        // the cap cannot fit; the well scrolls it, so the sheet still
        // draws its title and its buttons.
        pairing.pairing?.phase = .failed(RotorFSActionErrorPresentation(
            code: "invalid_configuration", step: "peer_trust",
            message: "The transport probe did not prove the selected RDMA route between the two Macs on this cable.",
            recovery: "Confirm the Thunderbolt cable and the code on the other Mac, then try again, and remove the trust on both Macs and pair them again if it still fails."))
        checkLaysOut(pairingSheet(pairing, showsFingerprints: true),
                     width: RotorFSPairingSheet.width,
                     "the pairing sheet lays out a long failure under the expanded fingerprints")
        pairing.retryPairing()

        // The decision sheet on the Mac the other one is asking to trust:
        // the Trust sheet's own drawing — the two Macs, the cable, the
        // code, the fingerprints behind their button — asking the same
        // question, with Don't Trust where Cancel sits. Captured in both
        // appearances, since it is the one sheet a person meets without
        // asking for it.
        let asked = stubbedStore()
        let askedNow = Date(timeIntervalSinceReferenceDate: 100_000)
        asked.catalogClock = { askedNow }
        asked.apply(trustPending(
            try catalogServiceReply(), approval: .awaitingLocalApproval,
            createdAt: askedNow.addingTimeInterval(-5)))
        asked.windowVisibilityChanged(to: true)
        guard let request = asked.trustRequest else {
            fail("the request fixture raises the decision sheet")
        }
        check(asked.windowModalActionReason ==
                RotorFSUIStore.windowModalConnectReason,
              "the window's other verbs carry their reason while the decision sheet is up")
        for (appearance, name) in appearances {
            // A sheet paints no background of its own — the window it is
            // presented on does — so the capture supplies the window's, or
            // the dark one would be its own label colour on nothing.
            captureForReview(
                RotorFSTrustRequestSheet(request: request, store: asked)
                    .background(Color(nsColor: .windowBackgroundColor)),
                width: RotorFSTrustRequestSheet.width,
                height: RotorFSTrustRequestSheet.height,
                appearance: appearance,
                as: "trust-request-\(name)",
                "the \(name) decision sheet captures with its code and both buttons")
        }
        // The same cap the Trust sheet keeps, reached the same way: two
        // columns rather than two stacked grids.
        let expandedRequest = NSHostingView(
            rootView: RotorFSTrustRequestSheet(
                request: request, store: asked, showsFingerprints: true))
        expandedRequest.layoutSubtreeIfNeeded()
        check(expandedRequest.fittingSize.height <
                RotorFSTrustRequestSheet.maximumHeight,
              "the expanded decision sheet lays out inside its cap instead of being clamped to it")

        // The one thing that withholds Trust on this sheet: a folder this
        // Mac still holds from that same Mac's revoked epoch. The Agent
        // refuses that answer, so the sheet states the refusal in the
        // Agent's own words and the press is withheld until the eject;
        // Don't Trust is not, since refusing asks nothing of the mount
        // table.
        let base = try catalogServiceReply()
        guard let knownPeer = base.status.trustedPeers?.first else {
            fail("the fixture carries one trusted peer")
        }
        let askedAgain = trustPending(
            base, approval: .awaitingLocalApproval,
            createdAt: askedNow.addingTimeInterval(-5), id: uuid(44))
        let removedEpoch = RotorFSTrustedPeer(
            id: knownPeer.id, displayName: knownPeer.displayName,
            fingerprint: knownPeer.fingerprint, state: .revoked,
            createdAt: askedNow.addingTimeInterval(-500),
            activatedAt: askedNow.addingTimeInterval(-400),
            revokedAt: askedNow.addingTimeInterval(-100),
            remoteRevocationAcknowledgedAt: nil,
            routeHints: knownPeer.routeHints,
            hardwareModel: knownPeer.hardwareModel,
            catalog: nil, pendingApproval: nil)
        let strandedVolume = RotorFSServiceConnectionStatus(
            connection: RotorFSConnectionRecord(
                id: uuid(45), peerTrustID: knownPeer.id,
                remoteShareID: uuid(4),
                cachedPeerName: knownPeer.displayName,
                cachedShareName: "media",
                cachedPort: 19_822, mountPath: "/Volumes/media",
                mounted: true, cachedAccess: .readOnly,
                catalogObservedAt: askedNow.addingTimeInterval(-300),
                trustState: "revoked", runtimeTransport: nil,
                routeClass: nil),
            state: .failed, processIdentifier: nil, detail: nil)
        let fenced = stubbedStore()
        fenced.catalogClock = { askedNow }
        fenced.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier:
                    askedAgain.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: askedAgain.status.identity,
                discoveryAvailable: askedAgain.status.discoveryAvailable,
                trustedPeers: [removedEpoch] +
                    (askedAgain.status.trustedPeers ?? []),
                peerControl: askedAgain.status.peerControl,
                shares: askedAgain.status.shares,
                connections: [strandedVolume])))
        fenced.windowVisibilityChanged(to: true)
        guard let fencedRequest = fenced.trustRequest else {
            fail("the fenced request fixture raises the decision sheet")
        }
        check(!fencedRequest.canApprove &&
                fencedRequest.refusal?.message ==
                "\u{201C}media\u{201D} is still mounted from the previous pairing." &&
                fencedRequest.refusal?.recovery ==
                "Eject it in Finder, then pair again.",
              "the decision sheet offered Pair over a volume the Agent would refuse, or lost the refusal's own words")
        checkRenders(
            RotorFSTrustRequestSheet(request: fencedRequest, store: fenced),
            width: RotorFSTrustRequestSheet.width,
            height: RotorFSTrustRequestSheet.maximumHeight,
            "the decision sheet renders its refusal under the code")

        // At the width a form sheet takes on macOS 27, about 470 pt: the
        // system sizes the sheet, so the test lays it out at what it gets.
        let shareSheetWidth: CGFloat = 470
        let sharing = readyStore()
        sharing.shareFolderSheet = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/test/notes", name: "notes", grant: Data([1])),
            access: .readWrite)
        checkLaysOut(shareFolderSheet(sharing),
                     width: shareSheetWidth,
                     "the Share a Folder sheet lays out with its folder")
        sharing.setShareFolderAccess(.readOnly)
        check(sharing.shareFolderSheet?.access == .readOnly,
              "the sheet's Access picker writes through the store")
        sharing.shareFolderSheet = RotorFSShareFolderSheetState()
        checkLaysOut(shareFolderSheet(sharing),
                     width: shareSheetWidth,
                     "the Share a Folder sheet lays out before a folder is chosen")
        sharing.shareFolderSheet = RotorFSShareFolderSheetState(
            folder: RotorFSShareFolderSelection(
                path: "/Users/test/notes", name: "notes", grant: Data([1])),
            phase: .failed(RotorFSActionErrorPresentation(
                code: "share_exists", step: "share_creation",
                message: "A share already uses this folder.",
                recovery: "Resolve the issue and retry sharing the folder.")))
        // Tall enough for the error under the form, which the fitted
        // sheet grows to hold.
        checkRenders(shareFolderSheet(sharing),
                     width: shareSheetWidth, height: 360,
                     "the Share a Folder sheet renders its failure")
        sharing.setShareFolderAccess(.readWrite)
        check(sharing.shareFolderSheet?.access == .readOnly,
              "a failed sheet keeps its access until Try Again")
        sharing.retryShareFolder()
        check(sharing.shareFolderSheet?.phase == .editing,
              "Try Again returns the Share a Folder sheet to editing")

        let online = stubbedStore()
        online.apply(try catalogServiceReply())
        online.setFileSystemExtensionState(.enabled)
        online.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        let onlineCard = online.macCards[0]
        check(onlineCard.isTrusted && onlineCard.isOnline &&
                onlineCard.pairingCode != nil &&
                onlineCard.route?.title == "Thunderbolt" &&
                onlineCard.mountedVolumeCount == 1 &&
                onlineCard.folders.count == 2,
              "the online trusted Mac has a code, the cable as its route, and one of two folders open")
        // Each sentence the alert adds is earned by a count taken from
        // this Mac's card as the alert opens, never by the alert's own
        // guess: of the card's two folders one has a saved connection,
        // and that one is in Finder.
        online.beginTrustRevocation(online.snapshot.trustedMacs[0])
        check(onlineCard.savedConnectionCount == 1 &&
                online.trustRevocation?.mountedFolderCount == 1 &&
                online.trustRevocation?.savedConnectionCount == 1 &&
                online.trustRevocation?.message.contains(
                    RotorFSTrustRevocationState.forgottenConnections)
                    == true &&
                online.trustRevocation?.message.hasSuffix(
                    RotorFSTrustRevocationState.mountedConsequence) == true,
              "Unpair over a Mac with a folder in Finder takes both counts from its card, says the saved connection goes, and names the eject step")
        online.cancelTrustRevocation()
        checkLaysOut(RotorFSMacDetailsPopover(card: onlineCard, store: online),
                     width: 360,
                     "the Mac details popover lays out for an online trusted Mac")
        check(onlineCard.pairingCode?.count == 6 &&
                onlineCard.pairingCodeDisplay ==
                    onlineCard.pairingCode.map(RotorFSPairingCode.display),
              "the card carries the canonical code Copy Pairing Code copies and the display form it draws")

        // The same Mac with its open folder running over the network
        // while a current scan has it on the cable: the route reads
        // Network, and under it the popover repeats the sentence the rows
        // of those folders carry. The same fixture over the cable is the
        // comparison: one value apart, and the line is the difference.
        let routed = try catalogServiceReply(sharesHaveSessions: false)
        func storeRouting(_ transport: String) -> RotorFSUIStore {
            let store = stubbedStore()
            store.apply(RotorFSServiceReply(
                success: true, message: nil,
                status: RotorFSServiceStatus(
                    agentProcessIdentifier:
                        routed.status.agentProcessIdentifier,
                    inventoryError: nil, presentationError: nil,
                    identity: routed.status.identity,
                    discoveryAvailable: routed.status.discoveryAvailable,
                    trustedPeers: routed.status.trustedPeers,
                    peerControl: routed.status.peerControl,
                    shares: routed.status.shares,
                    connections: routed.status.connections.map {
                        RotorFSServiceConnectionStatus(
                            connection: $0.connection.withLiveState(
                                mounted: true, trustState: "verified",
                                runtimeTransport: transport, routeClass: nil),
                            state: .running,
                            processIdentifier: $0.processIdentifier,
                            detail: nil)
                    })))
            store.setFileSystemExtensionState(.enabled)
            store.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [cabledStudioMac()]))
            return store
        }
        let cableUnused = storeRouting("authenticated_tcp")
        let cableInUse = storeRouting("rdma")
        let cableUnusedCard = cableUnused.macCards[0]
        let cableInUseCard = cableInUse.macCards[0]
        let cableUnusedFolder = cableUnusedCard.folders.first(
            where: \.cableIsAvailable)?.name ?? ""
        check(cableUnusedCard.route?.title == "Network" &&
                cableUnusedCard.fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Thunderbolt is available.", naming: cableUnusedFolder) &&
                cableUnusedCard.folders.contains {
                    $0.fasterLinkLine == RotorFSMacFolderRow.cableAvailableLine
                } &&
                cableInUseCard.route?.title == "Thunderbolt" &&
                cableInUseCard.fasterLinkLine == nil &&
                cableInUseCard.folders.allSatisfy {
                    $0.fasterLinkLine == nil
                },
              "a Mac whose folder runs over the network while the cable reaches it carries the line; the same folder on the cable does not")
        let unusedCapture = capture(
            RotorFSMacDetailsPopover(card: cableUnusedCard, store: cableUnused),
            width: 360, height: 420)
        try checkVisibleOffer(unusedCapture, opening: "Thunderbolt is available.",
                              folder: cableUnusedFolder)
        let inUseCapture = capture(
            RotorFSMacDetailsPopover(card: cableInUseCard, store: cableInUse),
            width: 360, height: 420)
        saveCapture(
            unusedCapture, as: "mac-details-cable-available",
            "the Mac details popover captures its line about the unused cable")
        check(unusedCapture != nil && inUseCapture != nil &&
                unusedCapture?.tiffRepresentation !=
                    inUseCapture?.tiffRepresentation,
              "the line under the route is what the popover draws while the cable is there and unused")

        // No cable at all, the folder running over Wi-Fi, and the Mac's
        // newest authenticated route wired and recent: the popover reads
        // `Wi-Fi` and says under it that Ethernet is there. The
        // comparisons are the same fixture whose newest route is the
        // Wi-Fi one, and the one whose wired route no browse has replaced
        // for minutes: a remembered wired route is no claim at all.
        func storeOverWiFi(
            newestIsWired: Bool, wiredAnsweredSecondsAgo: TimeInterval = 5
        ) -> RotorFSUIStore {
            let contact = Date()
            guard let peer = routed.status.trustedPeers?.first else {
                fail("the catalog fixture carries one trusted peer")
            }
            let store = stubbedStore()
            store.apply(RotorFSServiceReply(
                success: true, message: nil,
                status: RotorFSServiceStatus(
                    agentProcessIdentifier:
                        routed.status.agentProcessIdentifier,
                    inventoryError: nil, presentationError: nil,
                    identity: routed.status.identity,
                    discoveryAvailable: routed.status.discoveryAvailable,
                    trustedPeers: [RotorFSTrustedPeer(
                        id: peer.id, displayName: peer.displayName,
                        fingerprint: peer.fingerprint, state: peer.state,
                        createdAt: peer.createdAt,
                        activatedAt: peer.activatedAt,
                        revokedAt: peer.revokedAt,
                        remoteRevocationAcknowledgedAt:
                            peer.remoteRevocationAcknowledgedAt,
                        routeHints: [
                            RotorFSPeerRouteHint(
                                host: "peer-a.local", controlPort: 19_819,
                                directAddress: nil, rdmaDevice: nil,
                                authenticatedAt: contact.addingTimeInterval(
                                    newestIsWired
                                        ? -wiredAnsweredSecondsAgo - 5 : 0),
                                linkClass: .wifi),
                            RotorFSPeerRouteHint(
                                host: "studio.lan", controlPort: 19_819,
                                directAddress: nil, rdmaDevice: nil,
                                authenticatedAt: contact.addingTimeInterval(
                                    -wiredAnsweredSecondsAgo),
                                linkClass: .ethernet),
                        ],
                        hardwareModel: peer.hardwareModel,
                        catalog: peer.catalog)],
                    peerControl: routed.status.peerControl,
                    shares: routed.status.shares,
                    connections: routed.status.connections.map {
                        RotorFSServiceConnectionStatus(
                            connection: $0.connection.withLiveState(
                                mounted: true, trustState: "verified",
                                runtimeTransport: "authenticated_tcp",
                                routeClass: "wifi"),
                            state: .running,
                            processIdentifier: $0.processIdentifier,
                            detail: nil)
                    })))
            store.setFileSystemExtensionState(.enabled)
            store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: []))
            // The routes' ages are read against the moment the snapshot
            // was taken, which is the moment of contact.
            store.snapshot.lastUpdated = contact
            return store
        }
        let wiredAvailable = storeOverWiFi(newestIsWired: true)
        let wiredRemembered = storeOverWiFi(newestIsWired: false)
        let wiredStale = storeOverWiFi(
            newestIsWired: true,
            wiredAnsweredSecondsAgo:
                RotorFSUISnapshot.wiredRouteProofInterval + 5)
        let wiredCard = wiredAvailable.macCards[0]
        let rememberedCard = wiredRemembered.macCards[0]
        let staleCard = wiredStale.macCards[0]
        check(wiredCard.route?.title == "Wi-Fi" &&
                wiredCard.fasterLinkLine ==
                    RotorFSMacFolderRow.offer(
                        "Ethernet is available.",
                        naming: wiredCard.folders.first(
                            where: \.ethernetIsAvailable)?.name ?? "") &&
                wiredCard.folders.contains {
                    $0.fasterLinkLine ==
                        RotorFSMacFolderRow.ethernetAvailableLine
                } &&
                rememberedCard.route?.title == "Wi-Fi" &&
                rememberedCard.fasterLinkLine == nil &&
                rememberedCard.folders.allSatisfy {
                    $0.fasterLinkLine == nil
                } &&
                staleCard.route?.title == "Wi-Fi" &&
                staleCard.fasterLinkLine == nil &&
                staleCard.folders.allSatisfy { $0.fasterLinkLine == nil },
              "a Mac whose newest authenticated route is wired and recent says Ethernet is available under a Wi-Fi route; one whose newest route is the Wi-Fi one, and one whose wired route no browse has replaced in minutes, say nothing")
        let wiredCapture = capture(
            RotorFSMacDetailsPopover(card: wiredCard, store: wiredAvailable),
            width: 360, height: 420)
        let rememberedCapture = capture(
            RotorFSMacDetailsPopover(
                card: rememberedCard, store: wiredRemembered),
            width: 360, height: 420)
        saveCapture(
            wiredCapture, as: "mac-details-ethernet-available",
            "the Mac details popover captures its line about the wired link")
        check(wiredCapture != nil && rememberedCapture != nil &&
                wiredCapture?.tiffRepresentation !=
                    rememberedCapture?.tiffRepresentation,
              "the wired line under the route is what the popover draws while Ethernet answered last")

        let offline = stubbedStore()
        offline.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        offline.setFileSystemExtensionState(.enabled)
        check(!offline.macCards[0].isOnline &&
                offline.macCards[0].route == nil,
              "the same Mac off the cable, with nobody reading this Mac's shares, is offline in its popover, with no route")
        checkLaysOut(
            RotorFSMacDetailsPopover(card: offline.macCards[0], store: offline),
            width: 360,
            "the Mac details popover lays out for a Mac off the cable")
    }

    /// A store whose service is up, identity configured, and inventories
    /// current and empty: this Mac ready for its first share, no Mac yet.
    private static func readyStore() -> RotorFSUIStore {
        let store = stubbedStore()
        store.snapshot.serviceAvailable = true
        store.snapshot.serviceHealth = .ready
        store.snapshot.identity = RotorFSIdentityPresentation(
            state: .configured, fingerprint: fingerprint("a"), detail: nil,
            hardwareModel: "Mac15,14")
        store.snapshot.fileSystemExtension = .enabled
        store.snapshot.shareInventoryAvailable = true
        store.snapshot.mountInventoryAvailable = true
        store.snapshot.trustInventoryAvailable = true
        store.snapshot.lastUpdated = Date()
        return store
    }

    /// The catalog fixture's Mac on the cable, so its card is online.
    private static func cabledStudioMac() -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: uuid(9), displayName: "Studio Mac",
            hostName: "peer-a.local", address: "fe80::1%en3",
            identityFingerprint: fingerprint("c"), controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en3", rdmaDevice: "rdma_en3",
            mappingState: .ready, disabledReason: nil)
    }

    /// One folder row for the render pairs: Engineering from Studio Mac,
    /// listed by an online trusted Mac whose inventories are current.
    private static func folderRow(
        mount: RotorFSMountPresentation?,
        cableIsAvailable: Bool = false,
        ethernetIsAvailable: Bool = false,
        moreLinksAreAvailable: Bool = false,
        error: RotorFSActionErrorPresentation? = nil
    ) -> RotorFSMacFolderRow {
        RotorFSMacFolderRow(
            id: RotorFSMacFolderRow.ID(trustID: trustID, shareID: shareID),
            macID: fingerprint("c"), macDisplayName: "Studio Mac",
            name: "Engineering", access: .readWrite,
            share: RotorFSRemoteSharePresentation(
                id: shareID, name: "Engineering", port: 19_821,
                access: .readWrite, desiredState: .running,
                available: true, detail: nil),
            mount: mount, presence: .listed, allowsActions: true,
            allowsRecordActions: true,
            cableIsAvailable: cableIsAvailable,
            ethernetIsAvailable: ethernetIsAvailable,
            isPending: false, error: error,
            moreLinksAreAvailable: moreLinksAreAvailable)
    }

    private static func mountedConnection(
        mountPath: String, transport: RotorFSTransport = .rdma
    ) -> RotorFSMountPresentation {
        RotorFSMountPresentation(
            id: connectionID, peerTrustID: trustID, remoteShareID: shareID,
            name: "Engineering", peerName: "Studio Mac",
            shareName: "Engineering", mountPath: mountPath,
            access: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .running, mounted: true, transport: transport,
            routeClass: nil,
            trust: .active, detail: nil)
    }

    /// The same mounted connection after its session ended under it: the
    /// exact volume RotorFS mounted is still there, which is the one
    /// outcome a Reconnect resumes.
    private static func interruptedConnection(
        mountPath: String
    ) -> RotorFSMountPresentation {
        RotorFSMountPresentation(
            id: connectionID, peerTrustID: trustID, remoteShareID: shareID,
            name: "Engineering", peerName: "Studio Mac",
            shareName: "Engineering", mountPath: mountPath,
            access: .readWrite,
            catalogObservedAt: Date(timeIntervalSince1970: 1_700_000_030),
            state: .failed, mounted: true, transport: .rdma,
            routeClass: nil,
            trust: .active, detail: "The Thunderbolt link was lost.",
            interruption: RotorFSConnectionInterruption(
                eventID: uuid(88), connectionID: connectionID,
                occurredAt: Date(timeIntervalSince1970: 1_700_000_041),
                previousTransport: "rdma", cause: .transportLost,
                mountOutcome: .exactPresent,
                detail: "The Thunderbolt link was lost.",
                resumable: true,
                diagnosticReason: .relayEnded))
    }

    private static func folderRowCapture(
        _ row: RotorFSMacFolderRow, height: CGFloat
    ) -> NSBitmapImageRep? {
        capture(
            RotorFSFolderRowView(
                row: row, style: .card, store: stubbedStore(),
                connect: {}, reconnect: {})
                .padding(14),
            width: PortsStageMetrics.panelWidth(stageWidth: 0), height: height)
    }

    /// The menu bar extra lays out in each state it shows: the service not
    /// ready, one trusted Mac with its folders and a live rate, a Mac found
    /// on the cable, and nothing on the cable at all. Each is captured and
    /// written to `ROTORFS_UI_CAPTURE_DIR` when that is set, for comparison
    /// against the approved Popover screen; what the menu draws is checked
    /// where its captures differ by one name.
    private static func testMenuBarRenders() throws {
        guard sessionHasGraphicAccess else {
            print("SKIP: menu bar rendering needs a session with graphic access")
            return
        }
        let idle = RotorFSPerformanceModel()
        let width = RotorFSMenuBarView.width

        let checking = stubbedStore()
        check(checking.snapshot.serviceHealth == .checking &&
                checking.snapshot.notice == "Checking the RotorFS service." &&
                checking.macCards.isEmpty,
              "a fresh store is still checking the service, with nothing on the cable")
        captureForReview(
            RotorFSMenuBarView(store: checking, performance: idle),
            width: width, height: 360,
            as: "menu-service-not-ready",
            "the menu bar extra renders while the service is not ready")

        // Finder integration off on a Mac in use: Connect is dimmed on
        // every row, and the menu has no checklist beside them to say
        // why, so its notice does, with the button that opens the window
        // and System Settings.
        let finderOff = stubbedStore()
        finderOff.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        finderOff.setFileSystemExtensionState(.requiresApproval)
        finderOff.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        check(finderOff.snapshot.serviceHealth == .ready &&
                finderOff.snapshot.notice == nil &&
                finderOff.finderIntegrationReason ==
                    RotorFSReportCode.rfs122.message,
              "a ready service with Finder integration off has no service notice, so the menu's notice is the Finder integration reason")
        let finderOffMenu = capture(
            RotorFSMenuBarView(store: finderOff, performance: idle),
            width: width, height: 520)
        if let image = finderOffMenu?.cgImage,
           let text = try recognizedText(
            image, appearance: nil,
            expecting: [RotorFSReportCode.rfs122.message, "Open System Settings"]) {
            noteReading(text.contains(RotorFSReportCode.rfs122.message) &&
                    text.contains("Open System Settings"),
                  "the menu says why Connect is unavailable and offers the way to System Settings: \(text)")
        }
        saveCapture(
            finderOffMenu, as: "menu-finder-integration-off",
            "the menu bar extra renders its Finder integration notice over dimmed Connect buttons")

        let online = stubbedStore()
        online.apply(try catalogServiceReply())
        online.setFileSystemExtensionState(.enabled)
        online.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        let live = RotorFSPerformanceModel()
        let source = uuid(70)
        let session = uuid(71)
        // The model prunes against the monotonic clock when a surface
        // appears, so the samples sit just before now.
        let now = monotonicNanoseconds()
        for (at, read, written) in [
            (now - 2_000_000_000, UInt64(1_000_000_000), UInt64(100_000_000)),
            (now - 1_000_000_000, UInt64(6_630_000_000), UInt64(218_000_000)),
        ] {
            live.consume(RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: at, state: .available,
                counters: [RotorFSServicePerformanceCounter(
                    sourceID: source, sessionID: session, kind: .connection,
                    readBytes: read, writtenBytes: written,
                    completedAtNanoseconds: nil, isFinal: false,
                    trustID: trustID)],
                transports: ["rdma"], detail: nil))
        }
        check(live.ratesByTrust[trustID] == RotorFSPerformanceRate(
                readBytesPerSecond: 5_630_000_000,
                writeBytesPerSecond: 118_000_000),
              "two samples attribute a live rate to the trusted Mac")
        check(online.macCards.count == 1 && online.macCards[0].isOnline &&
                online.macCards[0].route?.title == "Thunderbolt" &&
                online.macCards[0].folders.count == 2 &&
                online.snapshot.shares.count == 1,
              "the online fixture has one trusted Mac with two folders and one share")
        for (appearance, name) in appearances {
            captureForReview(
                RotorFSMenuBarView(store: online, performance: live),
                width: width, height: 420, appearance: appearance,
                as: "menu-trusted-live-\(name)",
                "the \(name) menu bar extra renders one trusted Mac with folders and a live rate")
        }

        // A Mac that is only reading a folder this Mac shares: no scan has
        // the cable and nothing of theirs is in Finder here, so its live
        // session is the whole route. The header names it and carries the
        // rate rather than reading Not connected.
        let inbound = stubbedStore()
        inbound.apply(try catalogServiceReply(connectionIsLive: false))
        inbound.setFileSystemExtensionState(.enabled)
        guard let inboundCard = inbound.macCards.first else {
            fail("the catalog fixture is one trusted Mac")
        }
        check(inboundCard.isTrusted && inboundCard.isOnline &&
                inboundCard.stateLine == nil &&
                inboundCard.route?.title == "Thunderbolt" &&
                inbound.snapshot.hasInboundSession(
                    from: inbound.snapshot.trustedMacs[0]) &&
                !inbound.snapshot.physicalPeerInventoryAvailable &&
                inbound.snapshot.mounts.allSatisfy { $0.state != .running },
              "a Mac reading this Mac's share is online in the menu with its session's route, with no scan and nothing mounted here")
        // The share that Mac has open says so on its own row, which is
        // what its switch asks about before it stops the share. The rule
        // itself is checked without a window, in RotorFSUITests.
        if let inUse = inbound.snapshot.shares.first(where: {
            inbound.snapshot.use(of: $0).note != nil
        }) {
            captureForReview(
                RotorFSShareRowView(share: inUse, style: .card, store: inbound)
                    .padding(.horizontal, 18),
                width: 300, height: 90,
                as: "share-row-in-use",
                "the share row renders who has the folder open under its access")
        }
        captureForReview(
            RotorFSMenuBarView(store: inbound, performance: live),
            width: width, height: 420,
            as: "menu-inbound-session",
            "the menu bar extra renders a Mac that is only reading a folder this Mac shares")

        // A Mac asking to trust this one: the line that leads the
        // inventory, with Trust… beside it, and the badge the menu bar
        // item wears while the question stands.
        let asking = stubbedStore()
        asking.apply(trustPending(
            try catalogServiceReply(), approval: .awaitingLocalApproval))
        asking.setFileSystemExtensionState(.enabled)
        asking.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        check(asking.pendingTrustRequests.count == 1 &&
                asking.pendingTrustRequests[0].displayName == "Studio Mac" &&
                asking.macCards.first?.pendingStateLine ==
                    "Wants to pair with this Mac" &&
                asking.menuBarBadgeSystemImage == "shield.lefthalf.filled",
              "the fixture's request leads the menu and badges the menu bar")
        // The request row is that Mac's row while the question stands:
        // drawn again in a block of its own, the same Mac said the same
        // sentence twice, one under the other.
        check(asking.macCards[0].isStoodFor(
                by: asking.pendingTrustRequests) &&
                !asking.macCards[0].isStoodFor(by: []) &&
                !inboundCard.isStoodFor(by: asking.pendingTrustRequests),
              "the request at the head of the menu stands in for its own Mac's row, and never for a trusted Mac's")
        for (appearance, name) in appearances {
            captureForReview(
                RotorFSMenuBarView(store: asking, performance: idle),
                width: width, height: 460, appearance: appearance,
                as: "menu-trust-request-\(name)",
                "the \(name) menu bar extra renders the request line leading its inventory")
            // The rotor glyph under the badge is the app's own asset and
            // no test bundle carries it, so what this capture holds is the
            // badge on the 18 pt canvas it is placed in — which is the
            // thing to look at, at the size it is read at. The item is a
            // template image the menu bar tints, and the capture supplies
            // the ground that tint is read against, as the sheet captures
            // supply the window's. Whether there is a badge at all is the
            // store's own answer, checked above.
            captureForReview(
                RotorFSMenuBarIcon(store: asking)
                    .padding(12)
                    .background(Color(nsColor: .windowBackgroundColor)),
                width: 42, height: 42, appearance: appearance,
                colorFloor: 2,
                as: "menu-bar-icon-trust-request-\(name)",
                "the \(name) menu bar item renders its trust-request badge")
        }

        // A name too long for the line it is on. The name is the only
        // thing that may be cut, and it is cut in its middle, where a
        // name's own ends are what tell two Macs apart: two Macs whose
        // names differ only inside what a middle truncation elides draw
        // the same request row, pixel for pixel, while a short name draws
        // a different one — so the band compared is the band the name is
        // drawn in. Said as one sentence beside the button, the words
        // that say what the row is for would be what the width takes, and
        // two long names would draw them cut at different places. The
        // panel is captured at its own height, so the band is the top of
        // the menu rather than wherever a taller frame centred it, and the
        // three heights being equal is the name never taking a second
        // line for itself.
        let request = try catalogServiceReply()
        func requestFrom(_ name: String) -> RotorFSUIStore {
            let store = stubbedStore()
            store.apply(trustPending(
                request, approval: .awaitingLocalApproval,
                displayName: name))
            store.setFileSystemExtensionState(.enabled)
            store.applyPhysicalPeerDiscovery(
                physicalDiscovery(peers: [cabledStudioMac()]))
            return store
        }
        // The filler is what a middle truncation elides, so it is kept
        // well away from both visible ends: a row a little wider — a
        // shorter button, another locale, another font — shows more of
        // the name's head and tail, and a fixture whose filler reached
        // either one would fail for the width rather than for the rule
        // being pinned here.
        func longName(_ filler: Character) -> String {
            "mac-laptop-on-the-second-floor-01" +
                String(repeating: filler, count: 40) +
                "-second-half-of-a-long-example"
        }
        func panelHeight(of store: RotorFSUIStore) -> CGFloat {
            let panel = NSHostingView(
                rootView: RotorFSMenuBarView(store: store, performance: idle)
                    .frame(width: width))
            panel.layoutSubtreeIfNeeded()
            return panel.fittingSize.height
        }
        let longA = requestFrom(longName("a"))
        let longB = requestFrom(longName("b"))
        let short = requestFrom("mac-laptop")
        let panel = panelHeight(of: longA)
        check(longA.snapshot.serviceHealth == .ready &&
                longA.pendingTrustRequests.count == 1 &&
                longName("a") != longName("b") &&
                longName("a").count > 70 &&
                RotorFSTrustRequestState.stateLine ==
                    "Wants to pair with this Mac" &&
                longA.macCards.first?.pendingStateLine ==
                    RotorFSTrustRequestState.stateLine &&
                panel > 0 &&
                abs(panelHeight(of: longB) - panel) < 1 &&
                abs(panelHeight(of: short) - panel) < 1,
              "the long-name fixtures ask one question under two names, in the words the Mac's own card uses, and a name that does not fit costs the menu no height")
        let longACapture = capture(
            RotorFSMenuBarView(store: longA, performance: idle),
            width: width, height: panel)
        let longBCapture = capture(
            RotorFSMenuBarView(store: longB, performance: idle),
            width: width, height: panel)
        let shortCapture = capture(
            RotorFSMenuBarView(store: short, performance: idle),
            width: width, height: panel)
        saveCapture(
            longACapture, as: "menu-trust-request-long-name",
            "the menu bar extra renders the request line under a name too long for it")
        check(longBCapture != nil && shortCapture != nil &&
                !capturesMatch(
                    longACapture, shortCapture, inTop: 40, height: panel) &&
                capturesMatch(
                    longACapture, longBCapture, inTop: 40, height: panel),
              "the request row draws its name in the band compared, and draws two long names alike: the name's middle is what the width takes, and the words beside the button keep their own line")

        let discovered = readyStore()
        discovered.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        check(discovered.macCards.first?.kind == .discovered &&
                discovered.macCards.first?.canTrust == true,
              "a Mac on the cable that no trust claims is one discovered row")
        captureForReview(
            RotorFSMenuBarView(store: discovered, performance: idle),
            width: width, height: 300,
            as: "menu-discovered",
            "the menu bar extra renders a Mac found on the cable with Pair…")

        // The menu has no tooltip a reader will go looking for, so a
        // disabled Connect… writes its reason under the button there too.
        // The row is the discovered one above with the Trust sheet open,
        // so the two captures differ by that reason alone.
        let menuRefused = readyStore()
        menuRefused.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [physicalPeer(id: uuid(9))]))
        guard let menuPeer = menuRefused.snapshot.physicalPeers.first,
              let menuCard = menuRefused.macCards.first else {
            fail("the refused menu fixture is one discovered Mac")
        }
        menuRefused.beginPairing(with: menuPeer)
        check(menuRefused.connectDisabledReason(for: menuCard) ==
                "Finish or cancel the open pairing sheet first.",
              "an open pairing sheet is why Pair… in the menu is disabled")
        // The reason takes height the row did not need without one, which
        // is what proves it is drawn rather than only held: a button that
        // is merely dimmed leaves the row the height it always had.
        check(panelHeight(of: menuRefused) > panelHeight(of: discovered),
              "a disabled Pair… in the menu says nothing under the button")

        // An interrupted trust the user can finish: the Agent's saved
        // first step, with that Mac back on the cable. The menu row carries
        // the card's own Connect…, so the menu is not the surface where a
        // resumable trust dead-ends.
        let incomplete = stubbedStore()
        incomplete.apply(try serviceReply(peerState: "prepared"))
        incomplete.setFileSystemExtensionState(.enabled)
        incomplete.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let resumable = incomplete.macCards.first else {
            fail("the prepared fixture is one pending Mac")
        }
        check(incomplete.macCards.count == 1 &&
                resumable.kind == .pending &&
                resumable.trustState == .prepared &&
                resumable.pendingStateLine == "Pairing incomplete" &&
                incomplete.connectDisabledReason(for: resumable) == nil,
              "a prepared trust whose Mac is back on the cable is one pending row with Pair… enabled")
        captureForReview(
            RotorFSMenuBarView(store: incomplete, performance: idle),
            width: width, height: 300,
            as: "menu-trust-incomplete",
            "the menu bar extra renders a resumable trust with Pair…")
        // The same trust with that Mac never seen by this scan: the row
        // stays, its button says why it cannot finish yet.
        let unplugged = stubbedStore()
        unplugged.apply(try serviceReply(peerState: "prepared"))
        unplugged.setFileSystemExtensionState(.enabled)
        unplugged.applyPhysicalPeerDiscovery(physicalDiscovery(peers: []))
        guard let away = unplugged.macCards.first else {
            fail("a prepared trust keeps its row with the Mac away")
        }
        check(away.kind == .pending && away.trustState == .prepared &&
                unplugged.connectDisabledReason(for: away) ==
                    "Plug the two computers together to finish pairing.",
              "with that Mac away the row's Pair… is disabled and says why")

        // A revoked trust whose connection is still saved: a pending card
        // carrying a folder row. The menu draws the row under the header:
        // dropped, it would leave the one place it can be forgotten out
        // of reach.
        let orphan = stubbedStore()
        orphan.apply(try serviceReply(peerState: "revoked"))
        orphan.setFileSystemExtensionState(.enabled)
        check(orphan.macCards.count == 1 &&
                orphan.macCards[0].kind == .pending &&
                orphan.macCards[0].folders.count == 1 &&
                orphan.macCards[0].folders[0].canForget,
              "a revoked trust with a saved connection is one pending card with a folder to forget")
        captureForReview(
            RotorFSMenuBarView(store: orphan, performance: idle),
            width: width, height: 320,
            as: "menu-pending-folders",
            "the menu bar extra renders a pending Mac's folder rows")

        let empty = readyStore()
        check(empty.macCards.isEmpty && empty.snapshot.shares.isEmpty &&
                empty.snapshot.notice == nil &&
                empty.snapshot.sharesPlaceholder(
                    empty: "No folders shared yet.") ==
                    "No folders shared yet." &&
                empty.snapshot.macsPlaceholder(empty: "No other Mac yet.") ==
                    "No other Mac yet.",
              "a ready Mac with nothing on the cable shows no notice, and its lists are confirmed empty")
        captureForReview(
            RotorFSMenuBarView(store: empty, performance: idle),
            width: width, height: 240,
            as: "menu-nothing-on-cable",
            "the menu bar extra renders with nothing on the cable")

        // A cold launch: the Agent has described nothing yet. Saying no
        // folder is shared there contradicts the notice above it and makes
        // saved shares look absent, so both lists read as loading.
        let loading = stubbedStore()
        check(loading.snapshot.shares.isEmpty &&
                loading.snapshot.shareInventoryState == .loading &&
                loading.snapshot.trustInventoryState == .loading &&
                loading.snapshot.sharesPlaceholder(
                    empty: "No folders shared yet.") ==
                    RotorFSUISnapshot.loadingPlaceholder &&
                loading.snapshot.macsPlaceholder(empty: "No other Mac yet.") ==
                    RotorFSUISnapshot.loadingPlaceholder,
              "a cold launch has no inventory to call empty")
        captureForReview(
            RotorFSMenuBarView(store: loading, performance: idle),
            width: width, height: 260,
            as: "menu-inventory-loading",
            "the menu bar extra renders the loading placeholders under its notice")

        // The Agent answered with an inventory it could not read, before
        // any share or trust was ever listed: the lists are unavailable,
        // not empty.
        let unavailable = stubbedStore()
        unavailable.apply(try catalogServiceReply(
            inventoryError: "RotorFS could not read the share inventory."))
        check(unavailable.snapshot.shares.isEmpty &&
                unavailable.macCards.isEmpty &&
                unavailable.snapshot.shareInventoryState == .unavailable &&
                unavailable.snapshot.trustInventoryState == .unavailable &&
                unavailable.snapshot.sharesPlaceholder(
                    empty: "No folders shared yet.") ==
                    RotorFSUISnapshot.sharesUnavailablePlaceholder &&
                unavailable.snapshot.macsPlaceholder(
                    empty: "No other Mac yet.") ==
                    RotorFSUISnapshot.macsUnavailablePlaceholder,
              "an inventory the Agent could not read leaves both menu lists unavailable, never empty")
        captureForReview(
            RotorFSMenuBarView(store: unavailable, performance: idle),
            width: width, height: 280,
            as: "menu-inventory-unavailable",
            "the menu bar extra renders the unavailable placeholders under its notice")

        // A notice the scroll arm cannot shrink: the inventory keeps its
        // 96 pt whatever the chrome measures, so a service error that wraps
        // across the whole screen would otherwise size the panel past it.
        // The content's laid-out height stops at the screen cap exactly,
        // which is the clamp engaging on content that wanted more.
        let flood = stubbedStore()
        flood.apply(try catalogServiceReply(
            inventoryError: String(
                repeating: "RotorFS could not read the share inventory. ",
                count: 80)))
        check((flood.snapshot.notice?.count ?? 0) > 3_000,
              "the flooded store carries its long error as the menu notice")
        let cap = RotorFSMenuLayout.maximumHeight(
            visibleScreenHeight: NSScreen.main?.visibleFrame.height ?? 640)
        let flooded = NSHostingView(
            rootView: RotorFSMenuBarView(store: flood, performance: idle))
        flooded.layoutSubtreeIfNeeded()
        check(abs(flooded.fittingSize.height - cap) < 1,
              "a notice taller than the screen leaves the menu bar content at the screen cap, not past it")
    }

    // MARK: - The window shell and Monitoring

    private static let macbookTrust = uuid(101)
    private static let miniTrust = uuid(102)
    private static let boothTrust = uuid(103)
    private static let editBayTrust = uuid(104)
    private static let notesShare = uuid(111)
    private static let testShare = uuid(112)

    /// The fixture Monitoring's captures are drawn from: four trusted
    /// Macs over three links — two on the cable, one whose two folders
    /// run over Ethernet and Wi-Fi while the cable is in and unused, and
    /// one nothing reaches — and two folders this Mac shares, one of them
    /// serving two Macs at once.
    ///
    /// The Connections view's own fixtures are built from a service reply; this
    /// one is built on the snapshot, because four Macs over three links is
    /// four trust records, four route classes and three scan rows, and a
    /// reply carrying them would say nothing the presentation does not.
    private static func monitoringStore(
        macs: Bool = true,
        shares: Bool = true,
        sessionsAvailable: Bool = true,
        sessionsStale: Bool = false,
        sessionError: String? = nil,
        macsStale: Bool = false
    ) -> RotorFSUIStore {
        let store = readyStore()
        let calendar = Calendar(identifier: .gregorian)
        let observed = Date()
        // A wired proof recent by the snapshot's own moment, which is what
        // lets the Sound Booth's folders be told a faster link is there.
        let authenticated = observed.addingTimeInterval(-5)
        guard let yesterdayEvening = calendar.date(
            byAdding: .day, value: -1,
            to: calendar.date(
                bySettingHour: 18, minute: 12, second: 0, of: observed)
                ?? observed) else {
            fail("the calendar can name yesterday evening")
        }
        store.snapshot.lastUpdated = observed
        store.snapshot.trustInventoryStale = macsStale
        if macs {
            store.snapshot.trustedMacs = [
                monitoringTrustedMac(
                    macbookTrust, "mac-laptop", "m",
                    hardwareModel: "Mac17,2",
                    trustedSince: fixtureDate(2026, 9, 5),
                    lastAuthenticatedAt: authenticated,
                    lastAuthenticatedLinkClass: .thunderbolt),
                monitoringTrustedMac(
                    miniTrust, "Lab Mac mini", "n",
                    hardwareModel: "Mac16,10",
                    trustedSince: fixtureDate(2026, 9, 7),
                    lastAuthenticatedAt: authenticated,
                    lastAuthenticatedLinkClass: .thunderbolt),
                monitoringTrustedMac(
                    boothTrust, "Sound Booth", "o",
                    hardwareModel: "Mac16,10",
                    trustedSince: fixtureDate(2026, 9, 9),
                    lastAuthenticatedAt: authenticated,
                    lastAuthenticatedLinkClass: .ethernet),
                monitoringTrustedMac(
                    editBayTrust, "Edit Bay", "p",
                    hardwareModel: "Mac15,14",
                    trustedSince: fixtureDate(2026, 8, 30),
                    lastAuthenticatedAt: yesterdayEvening,
                    lastAuthenticatedLinkClass: .ethernet),
            ]
            store.snapshot.mounts = [
                monitoringMount(
                    uuid(201), trust: macbookTrust, share: uuid(211),
                    name: "Projects", peer: "mac-laptop",
                    transport: .rdma, routeClass: nil),
                monitoringMount(
                    uuid(202), trust: miniTrust, share: uuid(212),
                    name: "Captures", peer: "Lab Mac mini",
                    transport: .rdma, routeClass: nil),
                monitoringMount(
                    uuid(203), trust: boothTrust, share: uuid(213),
                    name: "Takes", peer: "Sound Booth",
                    transport: .authenticatedTCP, routeClass: .ethernet),
                monitoringMount(
                    uuid(204), trust: boothTrust, share: uuid(214),
                    name: "Stems", peer: "Sound Booth",
                    transport: .authenticatedTCP, routeClass: .wifi),
            ]
            // The three Macs whose folders are open are on the cable and
            // the fourth is not: that is what lets the Sound Booth's rows
            // say Thunderbolt is available while its folders run over the
            // network, and what leaves Edit Bay not connected.
            store.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
                monitoringPeer(uuid(301), "mac-laptop", fingerprint("m")),
                monitoringPeer(uuid(302), "Lab Mac mini", fingerprint("n")),
                monitoringPeer(uuid(303), "Sound Booth", fingerprint("o")),
            ]))
        }
        store.snapshot.shares = shares ? [
            monitoringShare(
                notesShare, "notes",
                sessions: [
                    runtimeSession(
                        notesShare, macbookTrust, "m", .readWrite, .rdma),
                    runtimeSession(
                        notesShare, boothTrust, "o", .readWrite,
                        .authenticatedTCP),
                ],
                available: sessionsAvailable, stale: sessionsStale,
                error: sessionError),
            monitoringShare(
                testShare, "Project-Data",
                sessions: [
                    runtimeSession(
                        testShare, macbookTrust, "m", .readOnly, .rdma),
                ],
                available: sessionsAvailable, stale: sessionsStale,
                error: sessionError),
        ] : []
        return store
    }

    private static func monitoringTrustedMac(
        _ id: UUID, _ name: String, _ character: Character,
        hardwareModel: String, trustedSince: Date,
        lastAuthenticatedAt: Date?,
        lastAuthenticatedLinkClass: RotorFSLinkClass?
    ) -> RotorFSTrustedMacPresentation {
        RotorFSTrustedMacPresentation(
            id: id, displayName: name, fingerprint: fingerprint(character),
            state: .active, createdAt: trustedSince,
            activatedAt: trustedSince, revokedAt: nil,
            remoteRevocationAcknowledgedAt: nil, activeSessionCount: nil,
            sessionTransports: [], sessionInventoryStale: false,
            hardwareModel: hardwareModel, catalog: nil,
            lastAuthenticatedAt: lastAuthenticatedAt,
            lastAuthenticatedLinkClass: lastAuthenticatedLinkClass)
    }

    private static func monitoringMount(
        _ id: UUID, trust: UUID, share: UUID, name: String, peer: String,
        transport: RotorFSTransport, routeClass: RotorFSLinkClass?
    ) -> RotorFSMountPresentation {
        RotorFSMountPresentation(
            id: id, peerTrustID: trust, remoteShareID: share, name: name,
            peerName: peer, shareName: name,
            mountPath: "/Volumes/\(name)", access: .readWrite,
            catalogObservedAt: Date(timeIntervalSinceReferenceDate: 9),
            state: .running, mounted: true, sessionActive: true,
            transport: transport, routeClass: routeClass,
            trust: .active, detail: nil)
    }

    private static func monitoringShare(
        _ id: UUID, _ name: String,
        sessions: [RotorFSRuntimeSessionPresentation],
        available: Bool, stale: Bool, error: String?
    ) -> RotorFSSharePresentation {
        RotorFSSharePresentation(
            id: id, name: name, path: "/Users/tester/\(name)",
            port: 19_820, access: .readWrite, desiredState: .running,
            state: .running, trustedMacs: 4, detail: nil,
            runtimeSessionsAvailable: available, runtimeSessionsStale: stale,
            runtimeSessionError: error, runtimeSessions: sessions)
    }

    private static func runtimeSession(
        _ share: UUID, _ trust: UUID, _ character: Character,
        _ access: RotorFSAccess, _ transport: RotorFSTransport
    ) -> RotorFSRuntimeSessionPresentation {
        RotorFSRuntimeSessionPresentation(
            shareID: share, trustID: trust,
            clientFingerprint: fingerprint(character),
            access: access, transport: transport)
    }

    private static func monitoringPeer(
        _ id: UUID, _ name: String, _ identity: String
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: id, displayName: name, hostName: "\(name).local",
            address: "fe80::\(id.uuidString.prefix(2))%en5",
            identityFingerprint: identity, controlPort: 19_819,
            protocolVersion: 2, bridgeMember: "en5", rdmaDevice: "rdma_en5",
            mappingState: .ready, disabledReason: nil)
    }

    private static func fixtureDate(
        _ year: Int, _ month: Int, _ day: Int
    ) -> Date {
        guard let date = Calendar(identifier: .gregorian).date(
            from: DateComponents(
                year: year, month: month, day: day, hour: 12))
        else { fail("the calendar can name a day the trust began") }
        return date
    }

    /// The rates the window's captures carry, so a capture can be read
    /// against them: each Mac's own, and one counter no Mac owns, which
    /// is the shared row's.
    private static let captureRates:
        [(trust: UUID?, read: UInt64, write: UInt64)] = [
        (macbookTrust, 5_630_000_000, 118_000_000),
        (miniTrust, 1_210_000_000, 64_000_000),
        (boothTrust, 112_000_000, 9_400_000),
        (nil, 240_000_000, 12_000_000),
    ]

    /// A performance model whose minute ends now, carrying a rate and a
    /// 60-second history for each source.
    ///
    /// A model whose samples are stamped from the epoch is pruned away
    /// the moment the shell appears: the window observes the model for its
    /// whole life, and `beginObserving` drops a history older than its
    /// window — which a minute that ended at the epoch entirely is. So
    /// these are stamped against the same clock the pruning reads. That
    /// clock counts from boot, so on a Mac awake for less than a minute
    /// the history is as many seconds as it has been awake, rather than
    /// samples stamped before boot.
    ///
    /// Each second's bytes wobble around the Mac's rate and the last
    /// second lands on it exactly, so the gauges and the rows print the
    /// series' own numbers over a line that moves.
    private static func livePerformance(
        _ series: [(trust: UUID?, read: UInt64, write: UInt64)]
    ) -> RotorFSPerformanceModel {
        let model = RotorFSPerformanceModel()
        let now = monotonicNanoseconds()
        let seconds = max(1, min(60, Int(now / 1_000_000_000)))
        var totals = series.map { _ in (read: UInt64(0), written: UInt64(0)) }
        for second in 1...seconds {
            let factor = UInt64(
                second == seconds ? 100 : 55 + (second * 23) % 60)
            for index in series.indices {
                totals[index].read += series[index].read * factor / 100
                totals[index].written += series[index].write * factor / 100
            }
            model.consume(RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: now - UInt64(seconds - second) *
                    1_000_000_000,
                state: .available,
                counters: series.indices.map { index in
                    RotorFSServicePerformanceCounter(
                        sourceID: uuid(220 + index),
                        sessionID: uuid(230 + index),
                        kind: series[index].trust == nil
                            ? .share : .connection,
                        readBytes: totals[index].read,
                        writtenBytes: totals[index].written,
                        completedAtNanoseconds: nil, isFinal: false,
                        trustID: series[index].trust)
                },
                transports: ["rdma", "authenticated_tcp"], detail: nil))
        }
        var response = RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: now, state: .available, counters: [],
            transports: model.transports, detail: nil)
        response.minute = model.projection(seconds: 60)
        response.monitoring = response.minute
        response.live = RotorFSPerformanceLive(
            total: RotorFSPerformanceRate(readBytesPerSecond: model.readBytesPerSecond,
                writeBytesPerSecond: model.writeBytesPerSecond),
            byTrust: model.ratesByTrust, unattributed: model.unattributedRate)
        model.consume(response)
        return model
    }

    /// A folder reading over fewer Thunderbolt links than reach its Mac
    /// says so as an offer, not a fault: a quiet note under the row, no
    /// orange, no code, no verb moved. It needs the setting on, the folder
    /// on RDMA with a lane count its session reported, and more standalone
    /// ports in the current scan than that count; the bridge is a link for
    /// the Connections view's label but never a lane, so it does not count here.
    private static func withReadLanes(
        _ lanes: Int?, _ reply: RotorFSServiceReply,
        multiLinkVolume: Bool
    ) -> RotorFSServiceReply {
        let status = reply.status
        return RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: status.agentProcessIdentifier,
                inventoryError: status.inventoryError,
                presentationError: status.presentationError,
                identity: status.identity,
                discoveryAvailable: status.discoveryAvailable,
                trustedPeers: status.trustedPeers,
                peerControl: status.peerControl,
                shares: status.shares,
                connections: status.connections.map { item in
                    // The shared fixture's folder runs over TCP; this
                    // one is on the cable, where lanes exist.
                    var connection = item.connection.withLiveState(
                        mounted: true, trustState: "verified",
                        runtimeTransport: "rdma", routeClass: "thunderbolt")
                    connection.readLanes = lanes
                    connection.multiLink = multiLinkVolume
                    return RotorFSServiceConnectionStatus(
                        connection: connection, state: item.state,
                        processIdentifier: item.processIdentifier,
                        detail: item.detail)
                }))
    }
    private static func moreLinksStore(
        lanes: Int?, standalone: Int, multiLink: Bool = true,
        multiLinkVolume: Bool = true
    ) throws -> RotorFSUIStore {
        let value = stubbedStore()
        value.apply(withReadLanes(
            lanes, try catalogServiceReply(),
            multiLinkVolume: multiLinkVolume))
        value.setFileSystemExtensionState(.enabled)
        value.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            RotorFSPhysicalPeer(
                discoveryID: uuid(9), displayName: "Studio Mac",
                hostName: "peer-a.local", address: "fe80::1%en3",
                identityFingerprint: fingerprint("c"), controlPort: 19_819,
                protocolVersion: 2, bridgeMember: "en3",
                rdmaDevice: "rdma_en3", mappingState: .ready,
                disabledReason: nil, linkCount: 2,
                standaloneLinkCount: standalone),
        ]))
        value.snapshot.multiLinkEnabled = multiLink
        return value
    }

    private static func testMoreThunderboltLinksHint() throws {
        func store(
            lanes: Int?, standalone: Int, multiLink: Bool = true,
            multiLinkVolume: Bool = true
        ) throws -> RotorFSUIStore {
            try moreLinksStore(
                lanes: lanes, standalone: standalone, multiLink: multiLink,
                multiLinkVolume: multiLinkVolume)
        }
        func mountedRow(_ value: RotorFSUIStore) -> RotorFSMacFolderRow? {
            value.macCards.first?.folders.first(where: \.isMounted)
        }
        let oneOfTwo = try store(lanes: 1, standalone: 2)
        guard let row = mountedRow(oneOfTwo) else {
            fail("the live fixture mounts one folder")
        }
        check(row.moreLinksLine == RotorFSMacFolderRow.moreLinksLine &&
                row.moreLinksLine == "More Thunderbolt links are available." &&
                row.offersUpgrade &&
                row.attentionLine == nil && row.fasterLinkLine == nil &&
                row.accessibilitySummary.contains(RotorFSMacFolderRow.moreLinksLine) &&
                oneOfTwo.macCards.first?.moreLinksLine ==
                    RotorFSMacFolderRow.offer(
                        "More Thunderbolt links are available.",
                        naming: row.name) &&
                oneOfTwo.macCards.first?.fasterLinkLine == nil,
              "a folder on one of two standalone links says, quietly, that more are there, and offers Use Faster Link")
        let oneLinkVolume = try store(
            lanes: 1, standalone: 2, multiLinkVolume: false)
        guard let singleRow = mountedRow(oneLinkVolume) else {
            fail("the live fixture mounts one folder")
        }
        check(singleRow.moreLinksLine == RotorFSMacFolderRow.moreLinksEjectLine &&
                singleRow.moreLinksLine ==
                    "More Thunderbolt links are available. Eject it in Finder, then connect again to use them." &&
                !singleRow.offersUpgrade &&
                oneLinkVolume.macCards.first?.moreLinksLine ==
                    RotorFSMacFolderRow.ejectOffer(
                        "More Thunderbolt links are available.",
                        naming: singleRow.name),
              "a volume mounted to read over one link names the eject and a new Connect, since a resume keeps it on one")
        let allLanes = try store(lanes: 2, standalone: 2)
        let bridgeBeside = try store(lanes: 1, standalone: 1)
        let settingOff = try store(lanes: 1, standalone: 2, multiLink: false)
        let noLanes = try store(lanes: nil, standalone: 2)
        check(mountedRow(allLanes)?.moreLinksLine == nil &&
                mountedRow(bridgeBeside)?.moreLinksLine == nil &&
                mountedRow(settingOff)?.moreLinksLine == nil &&
                mountedRow(noLanes)?.moreLinksLine == nil &&
                mountedRow(allLanes) != nil,
              "no offer while every lane is used, the extra link is the bridge, the setting is off, or the session reported no lanes")
        let quiet = folderRow(mount: mountedConnection(mountPath: "/Volumes/Engineering"))
        let offered = folderRow(
            mount: mountedConnection(mountPath: "/Volumes/Engineering"),
            moreLinksAreAvailable: true)
        check(offered.statusLine == quiet.statusLine &&
                offered.offersConnect == quiet.offersConnect &&
                offered.offersReconnect == quiet.offersReconnect &&
                offered.attentionLine == nil &&
                RotorFSReportCode.matching(RotorFSMacFolderRow.moreLinksLine) == nil &&
                RotorFSReportCode.matching(RotorFSMacFolderRow.moreLinksEjectLine) == nil,
              "the offer moves neither Connect nor Reconnect, adds no attention line, and carries no report code")
        guard sessionHasGraphicAccess else { return }
        let quietCapture = folderRowCapture(quiet, height: 140)
        let offeredCapture = folderRowCapture(offered, height: 140)
        saveCapture(offeredCapture, as: "folder-row-more-links",
                    "the folder row captures with its more-links note")
        check(quietCapture != nil && offeredCapture != nil &&
                quietCapture?.tiffRepresentation != offeredCapture?.tiffRepresentation,
              "the offer is drawn under the row")
    }

    /// A Mac's row on Monitoring ends with what it moved in the window, one
    /// total to a line: after a minute of reading and writing at once, both
    /// totals on one line would overrun the row's 190 pt column and lose
    /// the written total to an ellipsis. Each line is measured as the view
    /// draws it, at the widest value every unit can print, so a longer word
    /// or a narrower column fails here rather than on someone's screen.
    private static func testMonitoringRowTotalsFitTheirColumn() {
        let size = NSFont.preferredFont(forTextStyle: .subheadline).pointSize
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
        func width(_ text: String) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font])
                .size().width
        }
        // Each just short of the next unit, which from kB up prints as
        // 1,000.00 of this one in the United States, and an hour at well past the link's speed
        // in TB.
        let widest: [UInt64] = [
            999, 999_999, 999_999_999, 999_999_999_999, 99_990_000_000_000,
        ]
        for bytes in widest {
            let lines = RotorFSMonitoringView.movedLines(
                read: bytes, written: bytes)
            check(width(lines.read) <= RotorFSMonitoringView.bytesColumn &&
                    width(lines.written) <= RotorFSMonitoringView.bytesColumn,
                  "\(lines.read) and \(lines.written) each fit a Mac row's totals column")
        }
    }

    /// The window has no sidebar, so its floor is a page's own: the 920 pt
    /// the Connections view's sidebar and stage take and 600 pt of page. The
    /// window is on screen, as the floor is a real window's, and
    /// transparent, so nothing shows.
    private static func testWindowKeepsThePagesFloor() {
        guard sessionHasGraphicAccess else {
            print("SKIP: the window's floor needs a session with graphic access")
            return
        }
        _ = applicationConfigured
        guard let screen = NSScreen.main?.visibleFrame else {
            print("SKIP: the window's floor needs a screen")
            return
        }
        let controller = NSHostingController(rootView: RotorFSWindowView(
            store: readyStore(), performance: RotorFSPerformanceModel(),
            page: .connections))
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.setContentSize(NSSize(width: 920, height: 692))
        window.setFrameOrigin(NSPoint(x: screen.minX, y: screen.minY))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        func settles(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(hangGuard)
            while !condition(), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            return condition()
        }
        func splitView(_ view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ??
                view.subviews.lazy.compactMap(splitView).first
        }
        check(settles {
                window.contentMinSize.width == RotorFSWindowView.pageWidth
              } && RotorFSWindowView.pageWidth == 920 &&
                RotorFSWindowView.pageHeight == 600,
              "the window narrows to a page's 920 pt")
        check(window.contentView.flatMap(splitView) == nil,
              "the window is one page and no sidebar beside it")
        window.setContentSize(NSSize(width: 700, height: 692))
        check(settles { window.frame.width == RotorFSWindowView.pageWidth },
              "the window stops at the page's 920 pt")
    }

    /// The window and its two pages draw, in both appearances, and each
    /// capture is the appearance it is named for. Each page paints its own
    /// ground, and its cards stand off that ground as a grouped form's
    /// sections do.
    private static func testWindowAndPagesRender() throws {
        // The rules first, outside the graphic-access guard. The View menu
        // reaches both pages with ⌘1 and ⌘2, in the switcher's order; and
        // a copied session row stays four cells, since a tab or a line
        // break inside a name becomes a space rather than a new column or
        // row.
        check(RotorFSWindowPage.allCases.map(\.shortcut) == ["1", "2"] &&
                RotorFSWindowPage.allCases.map(\.title) == ["Connections", "Monitoring"],
              "the View menu lists the two pages with ⌘1 and ⌘2, in the switcher's order")
        check(RotorFSMonitoringView.tsvCell("Tab\there") == "Tab here" &&
                RotorFSMonitoringView.tsvCell("Line\nbreak\r\nend") ==
                    "Line break end" &&
                RotorFSMonitoringView.tsvCell("Plain") == "Plain",
              "a copied session cell keeps its row's separators its own")
        guard sessionHasGraphicAccess else {
            print("SKIP: window rendering needs a session with graphic access")
            return
        }
        let store = monitoringStore()
        let model = livePerformance(captureRates)
        // The Connections view in the window draws two trusted Macs on their own
        // cables, each moving its own bytes.
        let macsStore = stubbedStore()
        macsStore.apply(try twoTrustedMacsReply())
        macsStore.setFileSystemExtensionState(.enabled)
        macsStore.applyPhysicalPeerDiscovery(physicalDiscovery(peers: [
            cabledStudioMac(),
            cabledPeer(
                id: uuid(20), name: "Lab Mac mini",
                fingerprint: fingerprint("e")),
        ]))
        let macsCards = macsStore.macCards
        guard macsCards.count == 2, let firstTrust = macsCards[0].trustID,
              let secondTrust = macsCards[1].trustID else {
            fail("the window's Connections view fixture is two trusted cards")
        }
        let macsModel = livePerformance([
            (firstTrust, captureRates[0].read, captureRates[0].write),
            (secondTrust, captureRates[1].read, captureRates[1].write),
        ])

        var windows: [String: CGFloat] = [:]
        for (appearance, name) in appearances {
            for page in RotorFSWindowPage.allCases {
                let shell = RotorFSWindowView(
                    store: page == .connections ? macsStore : store,
                    performance: page == .connections ? macsModel : model,
                    page: page)
                // The window over the Connections view is measured; over
                // Monitoring it is for review, as the page's own capture
                // below is what is measured.
                guard page == .connections else {
                    captureForReview(
                        shell, width: 920, height: 640,
                        appearance: appearance,
                        as: "window-\(page.rawValue)-\(name)",
                        "the \(name) window captures on \(page.title)")
                    continue
                }
                let window = capture(
                    shell, width: 920, height: 640, appearance: appearance)
                saveCapture(
                    window, as: "window-\(page.rawValue)-\(name)",
                    "the \(name) window captures on \(page.title)")
                guard let window else {
                    fail("the \(name) window captures on \(page.title)")
                }
                // A point on the stage, well clear of the sidebar that
                // holds This Mac's card.
                windows[name] = luminance(
                    color(of: window, x: 200, y: 500, width: 920))
            }
        }
        guard let darkWindow = windows["dark"],
              let lightWindow = windows["light"]
        else { fail("the window captures in both appearances") }
        check(darkWindow + 0.3 < lightWindow,
              "the dark window is darker than the light one, so each capture took the appearance it asked for")

        // Monitoring alone, at the width the Connections view is measured at.
        var grounds: [String: CGFloat] = [:]
        for (appearance, name) in appearances {
            // A model of its own: the window captured above on Monitoring
            // opens a surface on `model`, which drops the Agent's
            // projection until the next poll, and the page would draw an
            // empty chart.
            let monitoring = capture(
                RotorFSMonitoringView(
                    model: livePerformance(captureRates), store: store,
                    title: RotorFSActivityTitle.of(cards: store.macCards)),
                width: 920, height: 640, appearance: appearance)
            saveCapture(monitoring, as: "monitoring-\(name)",
                        "the \(name) Monitoring page captures with its sessions")
            guard let monitoring else {
                fail("the \(name) Monitoring page captures")
            }
            // The page's own ground beside the surface, and the surface's
            // fill where nothing is drawn on it: the Activity card 6 pt
            // below its top edge, which starts 26 pt down and 40 pt in.
            let ground = color(of: monitoring, x: 20, y: 32, width: 920)
            let card = color(of: monitoring, x: 460, y: 32, width: 920)
            check(ground.alphaComponent == 1,
                  "the \(name) Monitoring page paints its own ground rather than leaving the window to it")
            check(standsOff(card, ground, appearance: appearance),
                  "a card stands off the \(name) Monitoring page the way a grouped form's section does")
            grounds[name] = luminance(ground)
        }
        guard let darkGround = grounds["dark"],
              let lightGround = grounds["light"] else {
            fail("the page captures in both appearances")
        }
        check(darkGround + 0.3 < lightGround,
              "the dark page is darker than the light one, so each capture took the appearance it asked for")

        // The sessions card is what the page scrolls to, so its captures
        // are taller than the window: at 640 the card is below the cut and
        // a capture of it would hold nothing to read. The line that stands
        // in for the rows is read off its capture; the table and a Mac that
        // shares nothing are for review.
        let scrolledHeight: CGFloat = 1_000
        for (name, sessions, message) in [
            ("monitoring-sessions", monitoringStore(),
             "Monitoring captures the table of sessions"),
            ("monitoring-no-shares", monitoringStore(shares: false),
             "Monitoring captures a Mac that shares nothing"),
        ] {
            captureForReview(
                RotorFSMonitoringView(
                    model: model, store: sessions, title: "3 computers"),
                width: 920, height: scrolledHeight, appearance: .darkAqua,
                as: name, message)
        }
        let stale = capture(
            RotorFSMonitoringView(
                model: model, store: monitoringStore(sessionsStale: true),
                title: "3 computers"),
            width: 920, height: scrolledHeight, appearance: .darkAqua)
        try checkVisibleReport(stale, code: "RFS-142",
            sentence: RotorFSUISnapshot.sessionsUnavailablePlaceholder,
            appearance: .darkAqua)
        saveCapture(stale, as: "monitoring-sessions-stale",
                    "Monitoring captures the line that stands in for its rows")
    }

    /// Why the shell, not a page, carries the window's sheets and alerts.
    /// A trust request that arrives while Monitoring is selected
    /// still reaches the store, and the window puts up its decision sheet
    /// with that page in front. Presented by the Connections view, the sheet
    /// would not be in the hierarchy at all, and `windowRequestedTrustIDs`
    /// — which the sheet having been on screen spends — would suppress the
    /// ask for the rest of the launch. Share a Folder reaches the same
    /// window from the menu bar and from ⌘N, neither of which knows the
    /// page.
    private static func testWindowPresentsAFlowRaisedOnAnyPage() throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let untrusted = try catalogServiceReply()
        // A store per window: closing a sheet dismisses what raised it.
        func requested() -> RotorFSUIStore {
            let store = stubbedStore()
            store.catalogClock = { now }
            store.apply(withoutTrustedPeers(untrusted))
            store.apply(trustPending(
                untrusted, approval: .awaitingLocalApproval,
                createdAt: now.addingTimeInterval(-5)))
            store.windowVisibilityChanged(to: true)
            return store
        }
        check(requested().trustRequest?.trustID == trustID,
              "a request that arrives with another page selected still reaches the window")
        let asking = monitoringStore()
        asking.beginShareFolder()
        check(asking.shareFolderSheet != nil,
              "the store raises Share a Folder from the menu bar")

        guard sessionHasGraphicAccess else { return }
        check(windowPresentsSheet(RotorFSWindowView(
            store: requested(), performance: RotorFSPerformanceModel(),
            page: .monitoring)),
              "the window puts up the decision sheet with Monitoring selected")
        check(windowPresentsSheet(RotorFSWindowView(
            store: asking, performance: RotorFSPerformanceModel(),
            page: .monitoring)),
              "the window puts up Share a Folder with Monitoring selected")
    }

    /// Hosts `view` as a window's content and waits for that window to put
    /// up a sheet. A sheet is a window of its own, attached to the one that
    /// presents it, so no capture of the content can show one.
    private static func windowPresentsSheet<V: View>(_ view: V) -> Bool {
        _ = applicationConfigured
        let bounds = NSRect(x: 0, y: 0, width: 920, height: 640)
        let window = NSWindow(
            contentRect: bounds, styleMask: [.titled],
            backing: .buffered, defer: false)
        window.contentView = NSHostingView(
            rootView: view.frame(width: bounds.width, height: bounds.height))
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }
        // Attaching a sheet is a window-server round trip, the slowest work
        // in this suite on a freshly booted virtual Mac; the loop ends as
        // soon as it lands.
        let deadline = Date().addingTimeInterval(hangGuard)
        while window.attachedSheet == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return window.attachedSheet != nil
    }

    /// Where a run writes its captures for comparison with the design:
    /// `ROTORFS_UI_CAPTURE_DIR`, when that is set.
    private static let captureDirectory: String? = {
        guard let directory = ProcessInfo.processInfo
            .environment["ROTORFS_UI_CAPTURE_DIR"], !directory.isEmpty
        else { return nil }
        return directory
    }()

    /// Fails on a nil capture; writes it as PNG under `ROTORFS_UI_CAPTURE_DIR`
    /// when that directory is set, so a run can be compared with the design.
    private static func saveCapture(
        _ bitmap: NSBitmapImageRep?, as name: String, _ message: String
    ) {
        guard let bitmap else { fail(message) }
        guard let directory = captureDirectory,
              let png = bitmap.representation(using: .png, properties: [:])
        else { return }
        let url = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(name).png")
        try? png.write(to: url)
    }

    /// A capture nothing in the run reads, taken for design review alone:
    /// captured and written as `name` under `ROTORFS_UI_CAPTURE_DIR` when
    /// that directory is set, and otherwise only laid out, which still
    /// evaluates every body the view holds in its state. Skips where the
    /// session cannot host a window.
    private static func captureForReview<V: View>(
        _ view: V, width: CGFloat, height: CGFloat,
        appearance: NSAppearance.Name? = nil,
        colorFloor: Int = renderedColorFloor,
        as name: String, _ message: String
    ) {
        guard sessionHasGraphicAccess else { return }
        guard captureDirectory != nil else {
            checkLaysOut(view, width: width, message)
            return
        }
        saveCapture(
            capture(view, width: width, height: height,
                    appearance: appearance, colorFloor: colorFloor),
            as: name, message)
    }

    /// Settings shows a switch the Agent obeys and macOS can overrule.
    /// Only the Agent can ask macOS, so the answer rides the status reply,
    /// and the footer says so where the switch alone would read on over a
    /// system that has never been asked, or that delivers nothing.
    private static func testNotificationAuthorizationReachesSettings() throws {
        let store = stubbedStore()
        let base = try serviceReply(peerState: "active")
        func reply(_ authorization: String?) -> RotorFSServiceReply {
            var status = base.status
            status.notificationAuthorization = authorization
            return RotorFSServiceReply(
                success: true, message: nil, status: status)
        }
        store.apply(reply(nil))
        check(
            store.snapshot.notificationAuthorization == nil,
            "an Agent that has not heard back leaves the authorization unknown")
        store.apply(reply("denied"))
        check(
            store.snapshot.notificationAuthorization == .denied,
            "a denied authorization reaches the snapshot")
        store.apply(reply(nil))
        check(
            store.snapshot.notificationAuthorization == .denied,
            "a reply with no answer keeps the last one rather than forgetting it")
        store.apply(reply("bogus"))
        check(
            store.snapshot.notificationAuthorization == .denied,
            "a status value the App does not know is not taken as an answer")
        store.apply(reply("authorized"))
        check(
            store.snapshot.notificationAuthorization == .authorized,
            "authorization restored reaches the snapshot too")

        check(
            RotorFSAppSettingsView.notificationsDeniedFooter ==
                "Notifications are turned off for RotorFS in System Settings." &&
                RotorFSAppSettingsView.notificationSettingsURL?
                    .absoluteString ==
                "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "the denied detail says where the switch is overruled, and its button opens the Notifications pane")
        // A switch that is already on is turned on by nobody, so on a
        // fresh install the switch alone would never reach macOS. The
        // unasked detail is the surface that does, and it says Turn On…
        // in the words This Mac's own offer uses.
        check(
            RotorFSAppSettingsView.notificationsUnaskedFooter ==
                "macOS has not been asked to allow RotorFS notifications yet." &&
                RotorFSAppSettingsView.notificationsUnaskedButton ==
                RotorFSThisMacCard.notificationsOfferButton &&
                RotorFSAppSettingsView.notificationsUnaskedButton ==
                "Turn On…",
            "the unasked detail says macOS has not been asked, and offers the card's own Turn On…")
        // Every switch that costs something says what it does, what it
        // costs or what turning it off leaves, in a line or two: the
        // sentence is short enough to read under a switch, and still
        // names the thing a person would want to know before pressing.
        let footers: [(String, [String])] = [
            (RotorFSAppSettingsView.autoReconnectFooter,
             ["still in Finder", "click Reconnect"]),
            (RotorFSAppSettingsView.autoFasterLinkFooter,
             ["upgrades the connection", "pause for a few seconds",
              "Use Faster Link"]),
            (RotorFSAppSettingsView.multiLinkFooter,
             ["up to four", "eject and connect again"]),
            (RotorFSAppSettingsView.networkPresenceFooter,
             ["Ethernet or Wi-Fi", "once a minute", "wake"]),
            (RotorFSAppSettingsView.portsFooter,
             ["both computers", "other apps", "pairs"]),
            (RotorFSAppSettingsView.fastReadsFooter,
             ["two more processor cores"]),
            (RotorFSAppSettingsView.smallReadsFooter,
             ["10%", "one more processor core"]),
            (RotorFSAppSettingsView.readAheadFooter,
             ["memory-mapped", "Thunderbolt RDMA", "processor time",
              "Network Volumes", "Starts on connect"]),
            (RotorFSAppSettingsView.folderUpdatesFooter,
             ["except at the top level", "both computers"]),
            (RotorFSAppSettingsView.removalsFooter,
             ["about 5 seconds", "every 5 seconds"]),
        ]
        check(footers.allSatisfy { footer, facts in
            footer.count <= 200 && footer.hasSuffix(".") &&
                facts.allSatisfy(footer.contains)
        }, "every Settings detail is a few short sentences and still says what the switch does and what it costs")
        // The faster-link detail says upgrade, as the button's result and
        // the setting do, and never that a folder moves or switches.
        check(!RotorFSAppSettingsView.autoFasterLinkFooter.contains("switch") &&
                !RotorFSAppSettingsView.autoFasterLinkFooter.contains("move"),
              "the faster-link detail upgrades a connection and moves nothing")
        // The answer is what swaps the detail and puts each button there,
        // which a capture of any one state cannot tell apart: captured at
        // one size, the three answers draw three different panes.
        guard sessionHasGraphicAccess else { return }
        checkLaysOut(
            RotorFSAppSettingsView(), width: 480,
            "Settings lays out with the notification switch alone")
        // Three panes of switches, and each lays out far shorter than the
        // screen it has to fit on.
        for pane in [RotorFSAppSettingsView.Pane.general, .connections,
                     .advanced] {
            // No ports: the section they add is measured below, with a
            // Mac Studio's six, whichever Mac runs this.
            let hosting = NSHostingView(
                rootView: RotorFSAppSettingsView(
                    pane: pane, readThunderboltPorts: { [] }))
            hosting.layoutSubtreeIfNeeded()
            check(hosting.fittingSize.height > 0 &&
                    hosting.fittingSize.height < 560,
                  "Settings’ \(pane.rawValue) pane fits a small MacBook’s screen without scrolling")
        }
        // One switch a Thunderbolt port, named by where the port is. A
        // notebook has three at most, and with them the pane still fits a
        // small MacBook's screen. A Mac Studio's six make it taller, on a
        // Mac that has no small screen of its own; and a Mac whose ports
        // cannot be read shows no empty section.
        let sixPorts = (1...6).map {
            RotorFSThunderboltPort(
                receptacle: $0, interfaceName: "en\($0 + 4)", isLinked: $0 < 3)
        }
        func connectionsHeight(_ ports: [RotorFSThunderboltPort]) -> CGFloat {
            let hosting = NSHostingView(rootView: RotorFSAppSettingsView(
                pane: .connections, readThunderboltPorts: { ports }))
            hosting.layoutSubtreeIfNeeded()
            return hosting.fittingSize.height
        }
        let portless = connectionsHeight([])
        let notebook = connectionsHeight(Array(sixPorts.prefix(3)))
        let studio = connectionsHeight(sixPorts)
        check(notebook > portless + 100 && notebook < 560,
              "a notebook’s three Thunderbolt ports each get a switch and Connections still fits a small MacBook’s screen")
        check(studio > notebook + 100 && studio < 720,
              "a Mac Studio’s six Thunderbolt ports each get a switch")
        captureForReview(
            RotorFSAppSettingsView(
                pane: .connections, readThunderboltPorts: { sixPorts }),
            width: 480, height: 700, appearance: appearances[0].0,
            as: "settings-connections-ports",
            "the Connections pane with six Thunderbolt ports captures for review")
        check(RotorFSThunderboltPorts.name(
                of: RotorFSThunderboltPort(
                    receptacle: 3, interfaceName: "en7", isLinked: false,
                    position: PortPosition(face: .back, slot: .left)),
                modelCode: "Mac15,14") == "Back, far left" &&
                RotorFSThunderboltPorts.name(
                    of: sixPorts[2], modelCode: "Mac15,14") == "Port 3" &&
                RotorFSThunderboltPorts.name(
                    of: RotorFSThunderboltPort(
                        receptacle: 2, interfaceName: "en6", isLinked: false,
                        position: PortPosition(face: .back, slot: .left)),
                    modelCode: "Mac99,1") == "Port 2",
              "a port is named by where it is on a Mac the catalogue knows, and by its number anywhere else")
        for (appearance, name) in appearances {
            for pane in [RotorFSAppSettingsView.Pane.general, .connections,
                         .advanced] {
                captureForReview(
                    RotorFSAppSettingsView(
                        pane: pane, readThunderboltPorts: { [] }), width: 480,
                    height: pane == .advanced ? 560 : 520,
                    appearance: appearance,
                    as: "settings-\(pane.rawValue)-\(name)",
                    "the \(name) \(pane.rawValue) pane of Settings captures for review")
            }
        }
        captureForReview(
            RotorFSAppSettingsView(notificationAuthorization: .denied),
            width: 480, height: 380, appearance: appearances[0].0,
            as: "settings-general-denied-light",
            "the denied notifications state in General captures for review")
        let deniedDark = capture(
            RotorFSAppSettingsView(notificationAuthorization: .denied),
            width: 480, height: 380, appearance: .darkAqua)
        try checkVisibleReport(
            deniedDark, code: "RFS-140",
            sentence: RotorFSAppSettingsView.notificationsDeniedFooter,
            appearance: .darkAqua)
        let panes: [Data?] = [
            RotorFSNotificationAuthorization.authorized, .notDetermined,
            .denied,
        ].map {
            capture(
                RotorFSAppSettingsView(notificationAuthorization: $0),
                width: 480, height: 380)?.tiffRepresentation
        }
        check(panes.allSatisfy { $0 != nil } &&
                Set(panes.compactMap { $0 }).count == panes.count,
              "the authorized, unasked and denied systems each draw their own Notifications detail")
    }

    /// A cable is drawn over the floor between its two plugs. Two Macs
    /// cabled back to back and front to front stand back to back, and the
    /// front cable's plugs each face away from the other Mac: drawn straight
    /// across, that cable would pass under both Macs, so it goes round the
    /// side of each Mac.
    private static func testPortsCableRoute() {
        let half = 9.85
        let near = PortsStageScene.Footprint(
            centre: SIMD3(0, 0, 0), radius: half * 2.0.squareRoot())
        let far = PortsStageScene.Footprint(
            centre: SIMD3(0, 0, -60), radius: half * 2.0.squareRoot())
        func isUnder(_ point: SIMD3<Double>, _ mac: PortsStageScene.Footprint) -> Bool {
            abs(point.x - mac.centre.x) < half && abs(point.z - mac.centre.z) < half
        }
        // Front to front: each plug faces away from the other Mac.
        let start = SIMD3(-6.0, 2, half + 4.2), end = SIMD3(-6.0, 2, -60 - half - 4.2)
        let round = PortsStageScene.floorRoute(
            from: start, out: SIMD3(0, 0, 1), mac: near,
            to: end, out: SIMD3(0, 0, -1), mac: far)
        check(round.first == start && round.last == end &&
                !round.contains { isUnder($0, near) || isUnder($0, far) } &&
                round.contains { abs($0.x) > half && abs($0.z) < half } &&
                round.contains { abs($0.x) > half && abs($0.z + 60) < half },
              "a cable between two plugs that face away from each other goes round the side of each Mac and under neither")
        // Back to back: the plugs face each other, and the cable goes
        // straight across.
        let direct = PortsStageScene.floorRoute(
            from: SIMD3(6, 2, -half - 4.2), out: SIMD3(0, 0, -1), mac: near,
            to: SIMD3(6, 2, -60 + half + 4.2), out: SIMD3(0, 0, 1), mac: far)
        check(direct.count == 41 && direct.allSatisfy { abs($0.x - 6) < 0.001 },
              "a cable between two plugs that face each other goes straight across")
        // One plug faces away and the other is beside it: only that Mac is
        // gone round, on the side the other plug is.
        let beside = PortsStageScene.floorRoute(
            from: start, out: SIMD3(0, 0, 1), mac: near,
            to: SIMD3(50, 2, -30), out: SIMD3(-1, 0, 0), mac: nil)
        check(!beside.contains { isUnder($0, near) } &&
                beside.contains { $0.x > half && abs($0.z) < half } &&
                !beside.contains { $0.x < -half },
              "a cable goes round its Mac on the side the other end is")

        // As many cables on the back of the other Mac as on its front: it
        // is turned the way its cables usually go, the same every time.
        func local(_ receptacle: Int, _ interface: String, _ face: PortFace, _ slot: PortSlot)
            -> RotorFSThunderboltPort
        {
            RotorFSThunderboltPort(
                receptacle: receptacle, interfaceName: interface, isLinked: true,
                position: PortPosition(face: face, slot: slot))
        }
        func named(_ receptacle: Int, _ face: String, _ slot: String) -> RotorFSPeerPort {
            RotorFSPeerPort(
                receptacle: receptacle, face: face, slot: slot,
                linkLayerAddress: nil, isOff: false)
        }
        let topology = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: [local(1, "en5", .back, .left), local(5, "en9", .front, .left)],
            receptaclesOff: [],
            peers: [PortsPeer(
                id: "other", name: "Studio 2", modelCode: "Mac17,15",
                links: [
                    RotorFSPeerLink(
                        localPort: "en5", remotePort: named(1, "back", "left"),
                        isOffHere: false),
                    RotorFSPeerLink(
                        localPort: "en9", remotePort: named(5, "front", "left"),
                        isOffHere: false),
                ])])
        let placed = PortsStageScene.layout(topology)["other"]
        check(topology.cables.count == 2 && placed != nil &&
                (placed?.centre.z ?? 0) < 0 && cos(placed?.yaw ?? 0) < -0.99,
              "a Mac cabled as much at its front as at its back stands behind this Mac with its back turned in")
    }

    /// Every Mac listed in the Connections view stands on the stage, and the line
    /// under its name says what the list says of it. One nothing reaches
    /// stands faint; one on the cable that is not paired has its cable
    /// dashed; one with a folder reconnecting has its cable dashed in
    /// orange; and one only the network reaches is joined to this Mac by a
    /// dotted line.
    private static func testPortsEveryMac() {
        func local(_ receptacle: Int, _ interface: String, _ slot: PortSlot)
            -> RotorFSThunderboltPort
        {
            RotorFSThunderboltPort(
                receptacle: receptacle, interfaceName: interface, isLinked: true,
                position: PortPosition(face: .back, slot: slot))
        }
        func link(_ interface: String) -> RotorFSPeerLink {
            RotorFSPeerLink(localPort: interface, remotePort: nil, isOffHere: false)
        }
        let reconnecting = RotorFSMacFolderRow.reconnectingTitle
        let topology = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: [
                local(1, "en5", .left), local(2, "en6", .leftMiddle),
                local(3, "en7", .rightMiddle), local(4, "en8", .right),
            ],
            receptaclesOff: [],
            peers: [
                PortsPeer(
                    id: "m3", name: "studio-a", modelCode: "Mac17,15", links: [link("en5")],
                    state: .online(open: 1, of: 2, attention: 0, hasCatalog: true, route: "Thunderbolt")),
                PortsPeer(
                    id: "m5", name: "studio-b", modelCode: "Mac17,15", links: [link("en6")],
                    state: .notPaired(onCable: true)),
                PortsPeer(
                    id: "back", name: "studio-back", modelCode: "Mac17,15", links: [link("en7")],
                    state: .resuming(reconnecting)),
                PortsPeer(
                    id: "up", name: "studio-up", modelCode: "Mac17,15", links: [link("en8")],
                    state: .resuming(RotorFSMacFolderRow.upgradingTitle)),
                PortsPeer(
                    id: "away", name: "studio-away", modelCode: "Mac17,15", links: [],
                    isOnline: false, state: .away(lastSeen: nil)),
                PortsPeer(
                    id: "wifi", name: "mini", modelCode: nil, links: [], network: .wifi,
                    state: .online(open: 0, of: 2, attention: 0, hasCatalog: true, route: nil)),
                PortsPeer(
                    id: "gone", name: "studio-gone", modelCode: "Mac17,15", links: [],
                    network: .ethernet, isOnline: false, state: .away(lastSeen: nil)),
            ])
        func mac(_ id: String) -> PortsStageMac? { topology.macs.first { $0.id == id } }
        func cable(to id: String) -> PortsStageCable? {
            topology.cables.first { $0.far.hasPrefix("\(id)/") }
        }
        let toM5 = topology.thisMac?.ports.first { $0.peerName == "studio-b" }
        check(
            topology.macs.count == 8 &&
                cable(to: "m3")?.style == .carrying && mac("m3")?.isPaired == true &&
                mac("m3")?.isAway == false &&
                mac("m3")?.status == "Thunderbolt · 1 of 2 folders open" &&
                cable(to: "m5")?.style == .notPaired && mac("m5")?.isPaired == false &&
                mac("m5")?.status == "On the cable, not paired" &&
                toM5?.state == .notPaired &&
                PortsCopy.status(port: toM5!, mac: topology.thisMac!) ==
                    "To studio-b · not paired" &&
                cable(to: "back")?.style == .reconnecting &&
                mac("back")?.status == reconnecting &&
                cable(to: "up")?.style == .carrying,
            "a paired Mac's cable carries, a Mac that is not paired has its cable dashed, and a folder reconnecting dashes its cable in orange")
        check(
            mac("away")?.isAway == true && mac("away")?.status == "Not connected" &&
                cable(to: "away") == nil &&
                mac("gone")?.isAway == true && mac("gone")?.network == nil &&
                mac("wifi")?.network == .wifi && mac("wifi")?.isAway == false &&
                mac("wifi")?.status == "Wi-Fi · No folders open" &&
                topology.networkMacs == ["wifi"] &&
                topology.shape.contains("network|wifi") && topology.ethernetMacs.isEmpty,
            "a Mac nothing reaches stands faint with no network line, and one the network reaches is joined by one")

        let lastSeen = Date(timeIntervalSince1970: 1_800_000_000)
        check(
            PortsMacState.online(open: 2, of: 2, attention: 0, hasCatalog: true, route: "Thunderbolt")
                .line(link: nil) == "Thunderbolt · 2 folders open" &&
                PortsMacState.online(open: 1, of: 1, attention: 1, hasCatalog: true, route: nil)
                .line(link: "Ethernet") == "Ethernet · 1 folder needs attention" &&
                PortsMacState.online(open: 0, of: 0, attention: 0, hasCatalog: true, route: nil)
                .line(link: "Thunderbolt") == "Thunderbolt · No folders shared" &&
                PortsMacState.online(open: 0, of: 0, attention: 0, hasCatalog: false, route: nil)
                .line(link: nil) == "Paired" &&
                PortsMacState.away(lastSeen: lastSeen).line(link: nil, now: lastSeen) ==
                    "Not connected · Last seen \(RotorFSDateText.lastSeenText(lastSeen, now: lastSeen))" &&
                PortsMacState.notPaired(onCable: false).line(link: nil) ==
                    "No longer on the cable" &&
                PortsMacState.pairing("Confirming pairing…").line(link: nil) ==
                    "Confirming pairing…",
            "the line under a Mac's name says how it is reached and what of it is open, or why nothing is")

        func card(
            _ kind: RotorFSMacCardKind, online: Bool, trustState: RotorFSTrustState? = nil,
            approval: RotorFSTrustPendingApproval? = nil, route: RotorFSMacRoute? = nil,
            lastSeen: Date? = nil
        ) -> RotorFSMacCardPresentation {
            RotorFSMacCardPresentation(
                id: "card", kind: kind, displayName: "studio-b", fingerprint: nil,
                hardwareModel: nil, trustID: kind == .discovered ? nil : UUID(),
                trustState: trustState, pendingApproval: approval, trustedSince: nil,
                discoveryID: nil, isOnline: online, lastSeen: lastSeen, pairingCode: nil,
                route: route, canTrust: false, trustDisabledReason: nil,
                allowsFolderActions: true, hasCatalog: true, folders: [])
        }
        let thunderbolt = RotorFSMacRoute(
            link: .thunderbolt, title: "Thunderbolt", folderLinks: [.thunderbolt])
        check(
            PortsMacState.of(card: card(.discovered, online: true)) == .notPaired(onCable: true) &&
                PortsMacState.of(card: card(
                    .pending, online: true, trustState: .prepared,
                    approval: .awaitingLocalApproval)) ==
                    .pairing(RotorFSTrustRequestState.stateLine) &&
                PortsMacState.of(card: card(.trusted, online: false, lastSeen: lastSeen)) ==
                    .away(lastSeen: lastSeen) &&
                PortsMacState.of(card: card(.trusted, online: true, route: thunderbolt)) ==
                    .online(open: 1, of: 0, attention: 0, hasCatalog: true, route: "Thunderbolt") &&
                !PortsMacState.notPaired(onCable: true).isPaired &&
                !PortsMacState.pairing("").isPaired && PortsMacState.away(lastSeen: nil).isPaired,
            "each card in the Connections view is the stage's Mac it describes")

        // A Mac no cable goes to takes the widest gap the cabled ones leave,
        // and no two Macs stand in each other.
        let placements = PortsStageScene.layout(topology)
        let others = topology.otherMacs
        var apart = true
        for (index, left) in others.enumerated() {
            for right in others.dropFirst(index + 1) {
                guard let a = placements[left.id], let b = placements[right.id] else {
                    apart = false
                    continue
                }
                let across = ((left.chassis?.footprintAcross ?? 25) +
                    (right.chassis?.footprintAcross ?? 25)) / 2
                if simd_distance(SIMD2(a.centre.x, a.centre.z), SIMD2(b.centre.x, b.centre.z))
                    < across { apart = false }
            }
        }
        check(
            apart && PortsStageScene.widestGap(in: []) == nil &&
                abs((PortsStageScene.widestGap(in: [0]) ?? 0) - .pi) < 1e-9 &&
                abs((PortsStageScene.widestGap(in: [0, .pi / 2]) ?? 0) - 5 * .pi / 4) < 1e-9,
            "a Mac no cable goes to stands in the widest gap, and no Mac stands in another")

        let dashes = PortsStageScene.dashes(
            along: [SIMD3(0, 0, 0), SIMD3(10, 0, 0), SIMD3(10, 0, 6)], dash: 2, gap: 1)
        let lengths = dashes.map { piece in
            zip(piece, piece.dropFirst()).reduce(0) { $0 + simd_distance($1.0, $1.1) }
        }
        check(
            dashes.count == 6 && lengths.dropLast().allSatisfy { abs($0 - 2) < 1e-9 } &&
                abs((lengths.last ?? 0) - 1) < 1e-9 &&
                dashes[3].contains(SIMD3(10, 0, 0)),
            "a dashed cable is cut into equal dashes along its whole length, round its turns")
    }

    /// One thing is open at a time — a Mac or a port — and opening one
    /// closes the other. This Mac is centred with no panel, since its work
    /// is the sidebar's. A busy cable steps brighter by the busier of its
    /// directions, in a few steps, and a placed Mac knows the face it turns
    /// to this Mac, which is the face the camera opens it from.
    private static func testPortsFocus() {
        let model = PortsStageModel()
        model.topology = PortsTopology.build(
            localName: "MacBook", localModelCode: "Mac17,7", localPorts: [],
            receptaclesOff: [],
            peers: [PortsPeer(id: "m3", name: "studio-a", modelCode: "Mac15,14", links: [])])
        check(model.focus == nil && !model.hasPanel, "nothing is open at first")
        model.open(mac: "m3")
        check(model.focus == .mac("m3") && model.hasPanel, "a Mac opened has its panel")
        model.open(port: "this/left.1")
        check(
            model.focus == .port("this/left.1") && model.openMacID == nil && model.hasPanel,
            "a port opened closes the Mac's panel and has its own")
        model.open(mac: "this")
        check(
            model.focus == .mac("this") && model.selectedPortID == nil && !model.hasPanel,
            "this Mac opened is centred with no panel")
        model.close()
        check(model.focus == nil, "closing closes whichever is open")

        check(
            PortsStageModel.trafficStep(bytesPerSecond: 0) == 0 &&
                PortsStageModel.trafficStep(bytesPerSecond: 40_000) == 1 &&
                PortsStageModel.trafficStep(bytesPerSecond: 1_200_000_000) == 2 &&
                PortsStageModel.trafficStep(bytesPerSecond: 7_800_000_000)
                    == PortsStageModel.trafficSteps,
            "a trickle shows, and the top step is a link near its best")
        check(
            PortsStageScene.litColor(step: 0) == PortsStageScene.cableColor &&
                PortsStageScene.litColor(step: PortsStageModel.trafficSteps)
                    .isEqual(PortsStageScene.trafficColor),
            "an idle cable is the cable's grey and the busiest the traffic tone")

        let placed = PortsStageScene.layout(model.topology)
        check(
            placed["this"]?.facing == nil && placed["m3"]?.facing == .back,
            "another Mac is opened from the face it turns to this Mac")
        check(
            PortsStageMetrics.panelWidth(stageWidth: 639) == 272 &&
                PortsStageMetrics.panelWidth(stageWidth: 900) == 320,
            "the panel is narrower in the least window's stage")
    }

    /// Every Mac's line in the Connections view counts open folders, folders to
    /// eject and the route that reaches it; the compact rate keeps three
    /// significant digits on both sides of a unit's edge; and the app's
    /// colours stand off the page in every appearance.
    private static func testMacsViewLinesAndColors() throws {
        let giga = RotorFSPerformanceUnits.bytesPerGigabyte
        let mega = RotorFSPerformanceUnits.bytesPerMegabyte
        // The same Mac back on the cable with nothing open: its line says
        // so.
        let quiet = stubbedStore()
        quiet.apply(try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false))
        quiet.setFileSystemExtensionState(.enabled)
        quiet.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let quietCard = quiet.macCards.first else {
            fail("the quiet fixture has a card")
        }
        check(quietCard.isOnline && quietCard.mountedVolumeCount == 0 &&
                PortsMacState.of(card: quietCard).line(link: nil)
                    .hasSuffix("No folders open"),
              "a trusted Mac on the cable with nothing open says no folder is open")

        // The same Mac with a volume a restart found still mounted: no
        // folder is open, and the one waiting on its eject is what its
        // line counts, in the sentence the route writes, unless a folder
        // needs attention, which is said first.
        let quietReply = try catalogServiceReply(
            connectionIsLive: false, sharesHaveSessions: false)
        let adopted = stubbedStore()
        adopted.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: quietReply.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: quietReply.status.identity,
                discoveryAvailable: quietReply.status.discoveryAvailable,
                trustedPeers: quietReply.status.trustedPeers,
                peerControl: quietReply.status.peerControl,
                shares: quietReply.status.shares,
                connections: quietReply.status.connections.map {
                    RotorFSServiceConnectionStatus(
                        connection: $0.connection.withLiveState(
                            mounted: true, trustState: "pinned_unverified",
                            runtimeTransport: "rdma", routeClass: nil),
                        state: .failed, processIdentifier: nil,
                        detail: "RotorFS Connection Needs Attention. RotorFS restarted and the volume is still mounted.",
                        interruption: RotorFSConnectionInterruption(
                            eventID: uuid(95),
                            connectionID: $0.connection.id,
                            occurredAt: Date(timeIntervalSinceReferenceDate: 60),
                            previousTransport: "rdma",
                            cause: .agentRestarted,
                            mountOutcome: .exactPresent,
                            detail: "RotorFS restarted and the volume is still mounted.",
                            resumable: false,
                            diagnosticReason: .mountAdoptedAtAgentStart))
                })))
        adopted.setFileSystemExtensionState(.enabled)
        adopted.applyPhysicalPeerDiscovery(
            physicalDiscovery(peers: [cabledStudioMac()]))
        guard let adoptedCard = adopted.macCards.first else {
            fail("the restart-adopted fixture has a card")
        }
        let adoptedLine = PortsMacState.of(card: adoptedCard).line(link: nil)
        check(adoptedCard.isOnline && adoptedCard.mountedVolumeCount == 1 &&
                adoptedCard.foldersToEject == 1 &&
                adoptedCard.route?.openFolders == 0 &&
                !adoptedLine.contains("folder open") &&
                (adoptedLine.hasSuffix("1 folder to eject") ||
                    adoptedLine.hasSuffix("1 folder needs attention")),
              "a volume a restart left mounted is a folder to eject or one that needs attention, not a folder open: \(adoptedLine)")
        // A line with no attention to report counts the folders to eject
        // in the route's own sentence; its forms are the route's, in
        // RotorFSUITests.
        check([1, 3].allSatisfy { eject in
                PortsMacState.online(
                    open: 0, of: 4, attention: 0, hasCatalog: true, route: "Thunderbolt",
                    toEject: eject).line(link: nil) ==
                    "Thunderbolt \u{00B7} " + RotorFSMacRoute.openFoldersLine(0, toEject: eject)
            },
              "a Mac's line counts folders to eject in the route's own sentence")

        // A Mac reached only over the network, with a folder open. Its
        // route is the one that keeps it online, and that is the word its
        // line starts with: never a cable this Mac is not on.
        let idleNetwork = stubbedStore()
        let tcp = try catalogServiceReply(sharesHaveSessions: false)
        idleNetwork.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: tcp.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: tcp.status.identity,
                discoveryAvailable: tcp.status.discoveryAvailable,
                trustedPeers: tcp.status.trustedPeers,
                peerControl: tcp.status.peerControl,
                shares: tcp.status.shares,
                connections: tcp.status.connections.map {
                    RotorFSServiceConnectionStatus(
                        connection: $0.connection.withLiveState(
                            mounted: true, trustState: "verified",
                            runtimeTransport: "authenticated_tcp",
                            routeClass: nil),
                        state: .running,
                        processIdentifier: $0.processIdentifier,
                        detail: nil)
                })))
        idleNetwork.setFileSystemExtensionState(.enabled)
        guard let idleCard = idleNetwork.macCards.first, idleCard.trustID != nil else {
            fail("the idle network fixture keeps its trusted card")
        }
        check(idleCard.isOnline && idleCard.route?.title == "Network" &&
                idleCard.mountedVolumeCount == 1 &&
                PortsMacState.of(card: idleCard).line(link: nil).hasPrefix("Network \u{00B7} "),
              "a Mac reached only over the network reports the network as its route")

        // The same Mac where the session proved which network it ran
        // over: the card names the link rather than the network with no
        // name, all the way through the store.
        let idleEthernet = stubbedStore()
        idleEthernet.apply(RotorFSServiceReply(
            success: true, message: nil,
            status: RotorFSServiceStatus(
                agentProcessIdentifier: tcp.status.agentProcessIdentifier,
                inventoryError: nil, presentationError: nil,
                identity: tcp.status.identity,
                discoveryAvailable: tcp.status.discoveryAvailable,
                trustedPeers: tcp.status.trustedPeers,
                peerControl: tcp.status.peerControl,
                shares: tcp.status.shares,
                connections: tcp.status.connections.map {
                    RotorFSServiceConnectionStatus(
                        connection: $0.connection.withLiveState(
                            mounted: true, trustState: "verified",
                            runtimeTransport: "authenticated_tcp",
                            routeClass: "ethernet"),
                        state: .running,
                        processIdentifier: $0.processIdentifier,
                        detail: nil)
                })))
        idleEthernet.setFileSystemExtensionState(.enabled)
        guard let idleEthernetCard = idleEthernet.macCards.first else {
            fail("the idle Ethernet fixture keeps its trusted card")
        }
        check(idleEthernetCard.isOnline &&
                idleEthernetCard.route?.title == "Ethernet" &&
                idleEthernet.snapshot.mounts.first?.routeClass == .ethernet,
              "a Mac reached over wired Ethernet is named by that link rather than by the network with no name")

        // Monitoring's figure: its number and unit are the compact rate's
        // own, split.
        check(RotorFSPerformanceUnits.compactRate(999.5 * mega) == "1.00 GB/s" &&
                RotorFSPerformanceUnits.compactRate(99.95 * mega) == "100 MB/s" &&
                RotorFSPerformanceUnits.compactRate(9.995 * mega) == "10.0 MB/s" &&
                RotorFSPerformanceUnits.compactRate(999.6) == "1.00 kB/s" &&
                RotorFSPerformanceUnits.compactRate(118 * mega) == "118 MB/s" &&
                RotorFSPerformanceUnits.compactRate(5.63 * giga) == "5.63 GB/s" &&
                RotorFSPerformanceUnits.compactRate(12) == "12 B/s" &&
                RotorFSPerformanceUnits.compactBytes(999_500_000_000) ==
                    "1.00 TB",
              "a figure is three significant digits on both sides of a unit's edge")
        for rate in [0, 12, 12_400, 118 * mega, 5.63 * giga, 17.2 * giga] {
            let parts = RotorFSPerformanceUnits.compactRateParts(rate)
            check("\(parts.value) \(parts.unit)" ==
                    RotorFSPerformanceUnits.compactRate(rate),
                  "a figure's number and unit are the compact rate's own")
        }

        // The app's colours, with a value for each
        // appearance macOS can ask for, and each stands off the page it
        // is drawn on by the 3 to 1 a graphic needs. Computed from the
        // palette's own values, in the sRGB they are written in, against
        // the ground a page paints: the one a text view has.
        let appearanceNames: [NSAppearance.Name] = [
            .aqua, .darkAqua, .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ]
        let palettes: [RotorFSLinkColors] = [
            .init(scheme: .light, contrast: .standard),
            .init(scheme: .dark, contrast: .standard),
            .init(scheme: .light, contrast: .increased),
            .init(scheme: .dark, contrast: .increased),
        ]
        func luminance(red: Double, green: Double, blue: Double) -> Double {
            func linear(_ value: Double) -> Double {
                value <= 0.03928
                    ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) +
                0.0722 * linear(blue)
        }
        func pageLuminance(_ name: NSAppearance.Name) -> Double {
            var value = 0.0
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                guard let ground = NSColor.textBackgroundColor
                    .usingColorSpace(.sRGB) else { return }
                value = luminance(
                    red: ground.redComponent, green: ground.greenComponent,
                    blue: ground.blueComponent)
            }
            return value
        }
        let linkColors: [(String, KeyPath<RotorFSLinkColors, Color>)] = [
            ("read", \.read), ("write", \.write),
            ("the cable's near end", \.cableStart),
            ("the cable's middle", \.cableMiddle),
            ("the cable's far end", \.cableEnd),
        ]
        for (name, keyPath) in linkColors {
            let values = palettes.map {
                $0[keyPath: keyPath].resolve(in: EnvironmentValues())
            }
            check(Set(values.map { [$0.red, $0.green, $0.blue] }).count ==
                    palettes.count,
                  "\(name) has its own value in light, in dark and under Increase Contrast in both")
            for (appearance, value) in zip(appearanceNames, values) {
                let ground = pageLuminance(appearance)
                let own = luminance(
                    red: Double(value.red), green: Double(value.green),
                    blue: Double(value.blue))
                check((max(own, ground) + 0.05) /
                        (min(own, ground) + 0.05) >= 3,
                      "\(name) stands 3 to 1 off the page under \(appearance.rawValue)")
            }
        }
        check(palettes.allSatisfy { $0.read != $0.write },
              "read and write are two colours under every appearance")
    }

    /// A Mac opened on the stage glides to the middle of what its panel
    /// leaves, a click just under its name finds it, and closing puts the
    /// camera back where it was. This Mac opens in the middle, with no
    /// panel to leave room for. The renderer needs a session with a GPU.
    /// Two names the camera puts in one place are not drawn over each other:
    /// the first in the stage's order keeps it, and a name hidden there
    /// hides no other.
    private static func testPortsNamesInOnePlace() {
        let frames: [PortsStageMac.ID: CGRect] = [
            "open": CGRect(x: 100, y: 100, width: 120, height: 30),
            "behind": CGRect(x: 160, y: 110, width: 120, height: 30),
            "past": CGRect(x: 250, y: 100, width: 80, height: 30),
            "apart": CGRect(x: 100, y: 200, width: 120, height: 30),
            "close": CGRect(x: 100, y: 131, width: 120, height: 30),
        ]
        let covered = PortsStageNames.covered(
            frames: frames, order: ["open", "behind", "past", "apart", "close"])
        check(covered.contains("behind"), "a name under the open Mac's is hidden")
        check(!covered.contains("open"), "the open Mac's name is drawn")
        check(!covered.contains("past"),
              "a name that only a hidden one overlaps is drawn")
        check(!covered.contains("apart"), "a name clear of the others is drawn")
        check(covered.contains("close"),
              "a name a point clear of another is still too close to read")
        check(PortsStageNames.covered(frames: frames, order: ["behind", "open"]) == ["open"],
              "the order decides which of two names stays")
        check(PortsStageNames.covered(frames: [:], order: ["open"]).isEmpty,
              "a name not yet laid out hides nothing")
        let panel = CGRect(x: 0, y: 0, width: 200, height: 150)
        check(PortsStageNames.covered(
                frames: frames, order: ["open", "behind", "past", "apart", "close"],
                obstacles: [panel]) == ["open", "behind", "close"],
              "a name the panel would cover is hidden, and hides no other")
    }

    private static func testPortsCameraFocus() {
        guard sessionHasGraphicAccess, let renderer = try? RealityRenderer() else {
            print("SKIP: the stage's camera needs a session with graphic access")
            return
        }
        let model = PortsStageModel()
        model.topology = PortsTopology.build(
            localName: "MacBook", localModelCode: "Mac17,7", localPorts: [],
            receptaclesOff: [],
            peers: [
                PortsPeer(id: "m3", name: "studio-a", modelCode: "Mac15,14", links: []),
                PortsPeer(id: "m5", name: "studio-b", modelCode: "Mac17,15", links: []),
            ])
        // The sidebar floats over the stage's trailing edge and leaves 640
        // points of it.
        let size = CGSize(width: 640 + PortsStageMetrics.sidebarReserve, height: 600)
        let clear = size.width - PortsStageMetrics.sidebarReserve
        let scene = PortsStageScene()
        scene.viewport = size
        scene.trailingReserve = PortsStageMetrics.sidebarReserve
        scene.panelReserve = PortsStageMetrics.panelReserve(stageWidth: clear)
        scene.install(
            topology: model.topology, palette: StagePalette(appearance: StageAppearance()),
            into: renderer, keepingPose: false)
        func settle() {
            for _ in 0..<12 { _ = scene.update(deltaTime: 0.1, model: model) }
        }
        settle()
        guard let before = scene.projection.macs["m3"]?.point else {
            fail("the stage places studio-a's name")
        }
        check(scene.projection.macs.values.allSatisfy { $0.distance > 0 },
              "each name knows how far its Mac is from the camera")
        check(scene.projection.macs.values.allSatisfy { $0.point.x > 0 && $0.point.x < clear },
              "at rest every Mac stands in what the sidebar leaves")
        model.open(mac: "m3")
        settle()
        guard let opened = scene.projection.macs["m3"]?.point else {
            fail("the stage places an opened Mac's name")
        }
        check(abs(opened.x - (clear + scene.panelReserve) / 2) < 30,
              "an opened Mac stands in the middle of what its panel and the sidebar leave: \(opened.x)")
        check(scene.macID(at: CGPoint(x: opened.x, y: opened.y + 30)) == "m3",
              "a click just under an opened Mac's name finds that Mac")
        model.close()
        settle()
        guard let after = scene.projection.macs["m3"]?.point else {
            fail("the stage places studio-a's name again")
        }
        check(hypot(after.x - before.x, after.y - before.y) < 1,
              "closing a Mac puts the camera back where it was")
        model.open(mac: "this")
        settle()
        check(abs((scene.projection.macs["this"]?.point.x ?? 0) - clear / 2) < 30,
              "this Mac opens in the middle of what the sidebar leaves")

        // Moving the stage, as a secondary-button or Shift drag does, moves
        // it with the pointer, a click still finds what it shows, and Fit
        // puts it back.
        model.close()
        settle()
        guard let resting = scene.projection.macs["m3"]?.point else {
            fail("the stage places studio-a's name at rest")
        }
        scene.pan(deltaX: 60, deltaY: 40)
        settle()
        guard let moved = scene.projection.macs["m3"]?.point else {
            fail("the stage places a moved Mac's name")
        }
        check(moved.x - resting.x > 30 && moved.y - resting.y > 20,
              "a Shift-drag moves the stage right and down: \(resting) to \(moved)")
        check(scene.macID(at: CGPoint(x: moved.x, y: moved.y + 30)) == "m3",
              "a click just under a moved Mac's name finds that Mac")
        model.fit()
        settle()
        guard let fitted = scene.projection.macs["m3"]?.point else {
            fail("the stage places studio-a's name after Fit")
        }
        check(hypot(fitted.x - resting.x, fitted.y - resting.y) < 1,
              "Fit puts a moved stage back in the middle: \(fitted)")
    }

    /// The Macs round an opened Mac stand clear of the sidebar: with a Mac
    /// Studio on this Mac and a MacBook Pro cabled to it, opening the Mac
    /// Studio on top from its own side leaves the MacBook Pro clear of the
    /// sidebar.
    private static func testPortsCameraKeepsNeighboursClear() {
        guard sessionHasGraphicAccess, let renderer = try? RealityRenderer() else {
            print("SKIP: the stage's camera needs a session with graphic access")
            return
        }
        var here = PortsStageMac.make(
            id: "here", name: "studio-a", isThisMac: true,
            chassis: MacModelCatalogue.chassis(forModelCode: "Mac15,14"))
        var top = PortsStageMac.make(
            id: "top", name: "studio-b", isThisMac: false,
            chassis: MacModelCatalogue.chassis(forModelCode: "Mac17,15"))
        var book = PortsStageMac.make(
            id: "book", name: "MacBook", isThisMac: false,
            chassis: MacModelCatalogue.chassis(forModelCode: "Mac17,7"))
        func port(_ mac: inout PortsStageMac, _ name: String) -> PortsStagePort.ID? {
            guard let index = mac.ports.firstIndex(where: { $0.name == name }) else { return nil }
            mac.ports[index].state = .carrying
            return mac.ports[index].id
        }
        guard
            let hereBack = port(&here, "Back, far left"), let topBack = port(&top, "Back, far left"),
            let hereFront = port(&here, "Front, right"), let bookSide = port(&book, "Left side, rear")
        else { fail("the stage's chassis have the receptacles this test cables") }
        let model = PortsStageModel()
        model.topology = PortsStageTopology(
            macs: [here, top, book],
            cables: [
                PortsStageCable(near: hereBack, far: topBack, style: .carrying),
                PortsStageCable(near: hereFront, far: bookSide, style: .carrying),
            ])
        let size = CGSize(width: 1120, height: 734)
        let clear = size.width - PortsStageMetrics.sidebarReserve
        let scene = PortsStageScene()
        scene.viewport = size
        scene.trailingReserve = PortsStageMetrics.sidebarReserve
        scene.panelReserve = PortsStageMetrics.panelReserve(stageWidth: clear)
        scene.install(
            topology: model.topology, palette: StagePalette(appearance: StageAppearance()),
            into: renderer, keepingPose: false, stacked: true)
        model.open(mac: "top")
        for _ in 0..<12 { _ = scene.update(deltaTime: 0.1, model: model) }
        guard let opened = scene.projection.macs["top"]?.point,
              let beside = scene.projection.macs["book"]?.point
        else { fail("the stage places the opened Mac's and the MacBook Pro's names") }
        check(abs(opened.x - (clear + scene.panelReserve) / 2) < 30,
              "the opened Mac stands in the middle of what its panel and the sidebar leave")
        check(beside.x < clear,
              "the MacBook Pro stands clear of the sidebar while the Mac Studio on top is open: \(beside.x)")
        // Nothing but the opened Mac reaches the window's edges or the
        // sidebar's: the other Macs are drawn whole.
        let across = stride(from: 0.5, to: clear, by: 4)
        let down = stride(from: 0.5, to: size.height, by: 4)
        let edges = across.flatMap { [CGPoint(x: $0, y: 0.5), CGPoint(x: $0, y: size.height - 0.5)] }
            + down.flatMap { [CGPoint(x: 0.5, y: $0), CGPoint(x: clear - 0.5, y: $0)] }
        let reached = Set(edges.compactMap { scene.macID(at: $0) })
        check(reached.isSubset(of: ["top"]),
              "no other Mac runs off the window's edges or under the sidebar: \(reached.sorted())")
        check(opened.y > 0, "the opened Mac's name stays inside the window: \(opened.y)")
        // A resize keeps the side the opened Mac is seen from: the camera
        // never swings round it while the window's edge is dragged.
        let bookOnLeft = beside.x < opened.x
        for width in stride(from: 920.0, through: 2600, by: 60) {
            for height in [520.0, 734, 900] {
                let previous = scene.viewport
                scene.viewport = CGSize(width: width, height: height)
                scene.panelReserve = PortsStageMetrics.panelReserve(
                    stageWidth: width - PortsStageMetrics.sidebarReserve)
                scene.reframe(previousViewport: previous, model: model)
                _ = scene.update(deltaTime: 0.1, model: model)
                guard let mac = scene.projection.macs["top"]?.point,
                      let book = scene.projection.macs["book"]?.point
                else { fail("the stage places both names at \(width)×\(height)") }
                check((book.x < mac.x) == bookOnLeft,
                      "a resize to \(width)×\(height) keeps the side the opened Mac is seen from")
            }
        }
    }

    /// The Macs stand on a grid that lies just under their feet and reaches
    /// past every one of them, in either appearance.
    private static func testPortsStageFloor() {
        guard sessionHasGraphicAccess, let renderer = try? RealityRenderer() else {
            print("SKIP: the stage's floor needs a session with graphic access")
            return
        }
        let topology = PortsTopology.build(
            localName: "MacBook", localModelCode: "Mac17,7", localPorts: [],
            receptaclesOff: [],
            peers: [
                PortsPeer(id: "m3", name: "studio-a", modelCode: "Mac15,14", links: []),
                PortsPeer(id: "m5", name: "studio-b", modelCode: "Mac17,15", links: []),
            ])
        for appearance in [StageAppearance(), StageAppearance(colorScheme: .dark)] {
            let scene = PortsStageScene()
            scene.appearance = appearance
            scene.install(
                topology: topology, palette: StagePalette(appearance: appearance),
                into: renderer, keepingPose: false)
            guard
                let root = renderer.entities.first(where: { $0.name == "ports.root" }),
                let floor = root.findEntity(named: "ports.floor")
            else { fail("the stage has a floor") }
            let ground = floor.visualBounds(relativeTo: nil)
            check(ground.max.y <= 0, "the floor lies under the Macs' feet: \(ground.max.y)")
            for entity in root.children where entity !== floor {
                let bounds = entity.visualBounds(relativeTo: nil)
                guard !bounds.isEmpty else { continue }
                check(
                    bounds.min.x > ground.min.x && bounds.max.x < ground.max.x
                        && bounds.min.z > ground.min.z && bounds.max.z < ground.max.z,
                    "the floor reaches past \(entity.name)")
            }
        }
    }

    /// What the Ports page draws, from what RotorFS knows: this Mac's ports
    /// as the registry lists them, each with the switch Settings has for
    /// it, and each cable between the two receptacles it is in.
    private static func testPortsTopology() {
        func local(_ receptacle: Int, _ interface: String, _ face: PortFace, _ slot: PortSlot)
            -> RotorFSThunderboltPort
        {
            RotorFSThunderboltPort(
                receptacle: receptacle, interfaceName: interface, isLinked: true,
                position: PortPosition(face: face, slot: slot))
        }
        let studioPorts = [
            local(1, "en5", .back, .left), local(2, "en6", .back, .leftMiddle),
            local(3, "en7", .back, .rightMiddle), local(4, "en8", .back, .right),
            local(5, "en9", .front, .left), local(6, "en10", .front, .right),
        ]
        func far(_ receptacle: Int, _ face: String?, _ slot: String?, off: Bool = false)
            -> RotorFSPeerPort
        {
            RotorFSPeerPort(
                receptacle: receptacle, face: face, slot: slot,
                linkLayerAddress: nil, isOff: off)
        }
        let book = PortsPeer(
            id: "book", name: "MacBook", modelCode: "Mac17,7",
            links: [
                // Its far end is not named: it takes the port that is left.
                RotorFSPeerLink(localPort: "en9", remotePort: nil, isOffHere: false),
                RotorFSPeerLink(
                    localPort: "en5", remotePort: far(1, "left", "rear"),
                    isOffHere: false),
                RotorFSPeerLink(
                    localPort: "en6", remotePort: far(2, "left", "front", off: true),
                    isOffHere: false),
            ])
        let other = PortsPeer(
            id: "other", name: "Studio 2", modelCode: "Mac17,15",
            links: [RotorFSPeerLink(
                localPort: "en7", remotePort: far(4, "back", "right"),
                isOffHere: true)])
        let topology = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: studioPorts, receptaclesOff: [3],
            peers: [book, other])
        let this = topology.thisMac
        func port(_ name: String, of mac: PortsStageMac?) -> PortsStagePort? {
            mac?.ports.first { $0.name == name }
        }
        let farLeft = port("Back, far left", of: this)
        let middleLeft = port("Back, middle left", of: this)
        let middleRight = port("Back, middle right", of: this)
        let farRight = port("Back, far right", of: this)
        let frontLeft = port("Front, left", of: this)
        check(
            this?.ports.filter { $0.receptacle != nil }.count == 6 &&
                this?.ports.filter(\.isThunderbolt).allSatisfy {
                    $0.receptacle != nil
                } == true &&
                farLeft?.receptacle == 1 && middleRight?.receptacle == 3 &&
                middleRight?.isAllowed == false &&
                this?.ports.filter { !$0.isAllowed }.count == 1,
            "each Thunderbolt port the registry lists is the receptacle the catalogue drew in its place, with its own switch")
        let bookMac = topology.macs.first { $0.id == "book" }
        let otherMac = topology.macs.first { $0.id == "other" }
        func cable(from near: PortsStagePort?) -> PortsStageCable? {
            topology.cables.first { $0.near == near?.id }
        }
        check(
            topology.cables.count == 4 &&
                cable(from: farLeft)?.far == port("Left side, rear", of: bookMac)?.id &&
                cable(from: farLeft)?.isCarrying == true &&
                farLeft?.state == .carrying && farLeft?.peerName == "MacBook" &&
                cable(from: middleLeft)?.far ==
                    port("Left side, front", of: bookMac)?.id &&
                cable(from: middleLeft)?.isCarrying == false &&
                middleLeft?.state == .off && middleLeft?.isAllowed == true &&
                middleLeft?.isOffAtFarEnd == true &&
                port("Left side, front", of: bookMac)?.isAllowed == false &&
                cable(from: frontLeft)?.far == port("Right side", of: bookMac)?.id &&
                cable(from: frontLeft)?.isCarrying == true,
            "a cable is drawn between the two ports it is in, a far end the other Mac did not name takes the port that is left, and a far port that is off is no fault of this Mac's switch")
        check(
            cable(from: middleRight)?.far == port("Back, far right", of: otherMac)?.id &&
                cable(from: middleRight)?.isCarrying == false &&
                middleRight?.state == .off && middleRight?.isOffAtFarEnd == false &&
                port("Back, far right", of: otherMac)?.state == .off &&
                port("Back, far right", of: otherMac)?.isAllowed == true &&
                farRight?.state == .noCable,
            "a cable on a port that is off here is drawn off at both ends, and a port with no cable stays as it is")
        check(
            PortsCopy.detail(port: middleLeft!, mac: this!) ==
                "MacBook has this cable\u{2019}s port off for RotorFS." &&
                PortsCopy.status(port: middleLeft!, mac: this!) ==
                    "To MacBook · off at the other end" &&
                PortsCopy.detail(port: middleRight!, mac: this!) ==
                    "Off for RotorFS. Other apps can use this cable." &&
                PortsCopy.status(port: middleRight!, mac: this!) ==
                    "To Studio 2 · off for RotorFS" &&
                PortsCopy.status(port: farLeft!, mac: this!) ==
                    "To MacBook · carrying folders" &&
                PortsCopy.detail(
                    port: port("Left side, front", of: bookMac)!, mac: bookMac!) ==
                    "Off for RotorFS on MacBook." &&
                PortsCopy.detail(
                    port: port("Back, far right", of: otherMac)!, mac: otherMac!) ==
                    "This cable\u{2019}s port is off for RotorFS on this Mac.",
            "each port says whose switch has its cable off")
        // This Mac's switch is read from the preference, which the page
        // changes at once, and not from the scan, which is a poll behind:
        // a port just turned on carries again, and one just turned off is
        // off, whatever the scan last said of this end. Neither blames the
        // other Mac.
        let lagging = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: studioPorts, receptaclesOff: [1],
            peers: [book, other])
        let justOff = port("Back, far left", of: lagging.thisMac)
        let justOn = port("Back, middle right", of: lagging.thisMac)
        check(
            justOff?.state == .off && justOff?.isOffAtFarEnd == false &&
                PortsCopy.status(port: justOff!, mac: lagging.thisMac!) ==
                    "To MacBook · off for RotorFS" &&
                justOn?.state == .carrying && justOn?.isAllowed == true &&
                PortsCopy.status(port: justOn!, mac: lagging.thisMac!) ==
                    "To Studio 2 · carrying folders",
            "a switch this Mac just changed is read at once, and never as the other Mac's")
        // Two contacts of one Mac on one port are one cable, and a far end
        // named on a chassis that has no such port is drawn into a free one.
        let doubled = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: studioPorts, receptaclesOff: [],
            peers: [PortsPeer(
                id: "book", name: "MacBook", modelCode: "Mac17,7",
                links: [
                    RotorFSPeerLink(localPort: "en5", remotePort: nil, isOffHere: false),
                    RotorFSPeerLink(localPort: "en5", remotePort: nil, isOffHere: false),
                    RotorFSPeerLink(
                        localPort: "en6", remotePort: far(9, "back", "left"),
                        isOffHere: false),
                ])])
        check(
            doubled.cables.count == 2 &&
                Set(doubled.cables.map(\.far)).count == 2,
            "one cable a port, and a far end the chassis has no port for is still drawn")
        // A Mac that names none of its ports has each cable drawn into the
        // port in the same place as this Mac's end, so a cable between two
        // fronts is not drawn round to the back.
        let unnamed = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: studioPorts, receptaclesOff: [],
            peers: [PortsPeer(
                id: "other", name: "Studio 2", modelCode: "Mac17,15",
                links: ["en5", "en9", "en10"].map {
                    RotorFSPeerLink(localPort: $0, remotePort: nil, isOffHere: false)
                })])
        let unnamedMac = unnamed.macs.first { $0.id == "other" }
        check(
            unnamed.cables.count == 3 &&
                ["Back, far left", "Front, left", "Front, right"].allSatisfy { name in
                    unnamed.cables.contains {
                        $0.near == port(name, of: unnamed.thisMac)?.id &&
                            $0.far == port(name, of: unnamedMac)?.id
                    }
                },
            "a far end the other Mac did not name is guessed as the port in the same place as this Mac's end")
        // A Mac no cable carries folders to is on the stage because the
        // network reaches it, and the line under its name starts with the
        // link. A cable that carries speaks for itself.
        func reached(_ links: [RotorFSPeerLink], _ network: PortsNetwork?) -> PortsStageTopology {
            PortsTopology.build(
                localName: "Studio", localModelCode: "Mac15,14",
                localPorts: studioPorts, receptaclesOff: [3],
                peers: [PortsPeer(
                    id: "book", name: "MacBook", modelCode: "Mac17,7",
                    links: links, network: network)])
        }
        func summary(_ topology: PortsStageTopology) -> String? {
            topology.otherMacs.first?.status
        }
        let wired = reached([], .ethernet)
        let wireless = reached([], .wifi)
        let cabled = reached(
            [RotorFSPeerLink(localPort: "en5", remotePort: nil, isOffHere: false)], .ethernet)
        let cabledOff = reached(
            [RotorFSPeerLink(localPort: "en7", remotePort: nil, isOffHere: true)], .wifi)
        check(
            summary(wired) == "Ethernet" && wired.ethernetMacs == ["book"] &&
                wired.shape != reached([], nil).shape &&
                summary(wireless) == "Wi-Fi" && wireless.ethernetMacs.isEmpty &&
                summary(reached([], .other)) == "Network" &&
                summary(reached([], nil)) == "Paired" &&
                summary(cabled) == "Thunderbolt" && cabled.otherMacs.first?.network == nil &&
                cabled.ethernetMacs.isEmpty &&
                summary(cabledOff) == "Wi-Fi" && cabledOff.networkMacs == ["book"],
            "a Mac no cable carries folders to says the network link it is reached over, and this Mac's Ethernet cable is drawn only for a Mac reached over it")
        check(
            PortsNetwork.reaching(route: .ethernet, lastAuthenticated: .wifi) == .ethernet &&
                PortsNetwork.reaching(route: .wifi, lastAuthenticated: .ethernet) == .wifi &&
                PortsNetwork.reaching(route: .unknown, lastAuthenticated: .ethernet) == .ethernet &&
                PortsNetwork.reaching(route: .thunderbolt, lastAuthenticated: .wifi) == .wifi &&
                PortsNetwork.reaching(route: .unknown, lastAuthenticated: nil) == .other &&
                PortsNetwork.reaching(route: nil, lastAuthenticated: nil) == nil,
            "the link a Mac's open folders travel names its network, and the newest route that answered names it for a Mac with none open")
        // A port of a drawn Mac whose place the registry does not give is
        // listed once, by number, in place of the receptacle it would have
        // claimed.
        var unplaced = studioPorts
        unplaced[5] = RotorFSThunderboltPort(
            receptacle: 6, interfaceName: "en10", isLinked: false)
        let partly = PortsTopology.build(
            localName: "Studio", localModelCode: "Mac15,14",
            localPorts: unplaced, receptaclesOff: [], peers: [])
        check(
            partly.thisMac?.ports.filter(\.isThunderbolt).count == 6 &&
                partly.thisMac?.ports.filter(\.isThunderbolt).allSatisfy {
                    $0.receptacle != nil
                } == true &&
                partly.thisMac?.ports.contains { $0.name == "Port 6" } == true &&
                partly.thisMac?.ports.contains { $0.name == "Front, right" } == false,
            "a port with no place is listed once, with its switch")
        // A port is drawn in its own receptacle, whichever other port has
        // no place: the port after one with no place does not move into
        // the hole that port left, and the port with no place is not drawn.
        if let farLeft = studioPorts.firstIndex(where: {
            RotorFSThunderboltPorts.name(of: $0, modelCode: "Mac15,14") == "Back, far left"
        }), let chassis = MacModelCatalogue.chassis(forModelCode: "Mac15,14") {
            var shifted = studioPorts
            shifted[farLeft].position = nil
            let listed = PortsTopology.build(
                localName: "Studio", localModelCode: "Mac15,14",
                localPorts: shifted, receptaclesOff: [], peers: []
            ).thisMac?.ports ?? []
            let names = Dictionary(
                uniqueKeysWithValues: listed.map { ($0.id, $0.name) })
            let drawn = chassis.holes(
                for: listed.map { StagePort(id: $0.id, face: $0.face) })
            check(
                drawn.filter { $0.0.kind == .thunderbolt }.count == 5 &&
                    drawn.allSatisfy { ($0.0.positionName ?? $0.0.id) == names[$0.1.id] } &&
                    !drawn.contains { $0.0.positionName == "Back, far left" },
                "a port is drawn in its own receptacle when another has no place")
        } else {
            check(false, "the Mac Studio has a Back, far left port to leave unplaced")
        }
        // Every Thunderbolt receptacle the catalogue draws has the name the
        // registry's place for it is given, on every chassis: a name in one
        // table and not the other would be a port with no switch.
        for archetype in Archetype.allCases {
            guard let chassis = ReceptacleCatalogue.chassis(for: archetype) else { continue }
            let named = Set(PortFace.allCases.flatMap { face in
                [PortSlot.left, .leftMiddle, .middle, .rightMiddle, .right, .rear,
                 .front, .unspecified].compactMap {
                    PortPosition(face: face, slot: $0).name(archetype: archetype)
                }
            })
            let drawn = chassis.receptacles.filter { $0.kind == .thunderbolt }
                .compactMap(\.positionName)
            check(
                !drawn.isEmpty && Set(drawn).count == drawn.count &&
                    Set(drawn).isSubset(of: named),
                "the \(archetype.rawValue) chassis draws a Thunderbolt port the registry's places do not name: \(Set(drawn).subtracting(named))")
        }
        // A Mac the catalogue cannot draw still lists its ports, by number,
        // each with its switch: the list is the whole page for it.
        let unknown = PortsTopology.build(
            localName: "Mac", localModelCode: "Mac99,1",
            localPorts: Array(studioPorts.prefix(2)), receptaclesOff: [2],
            peers: [])
        check(
            unknown.thisMac?.chassis == nil &&
                unknown.thisMac?.ports.map(\.name) == ["Port 1", "Port 2"] &&
                unknown.thisMac?.ports.map(\.receptacle) == [1, 2] &&
                unknown.thisMac?.ports.map(\.isAllowed) == [true, false] &&
                unknown.cables.isEmpty,
            "a Mac the catalogue cannot draw lists its ports by number, with their switches")
    }

    /// The Status pane draws This Mac's checklist with items done, failed,
    /// waiting on approval and in progress, and the Settings tabs it is
    /// one of lay out with it. The card draws the same list only until
    /// setup finishes, so the capture of the three states other than done
    /// is the one that proves the items are readable after it.
    private static func testSettingsStatusPaneRenders() throws {
        check(RotorFSSettingsStatusView.buildLabel == "Build" &&
                RotorFSSettingsStatusView.buildCopyTitle ==
                "Copy Build Identifier",
              "the pane names the build and offers the identifier to copy")
        // A copy command's tooltip is its title in sentence case, which
        // keeps a capitalised abbreviation whole.
        check(RotorFSCopyButton.sentenceCase("Copy Build Identifier") ==
                "Copy build identifier" &&
                RotorFSCopyButton.sentenceCase("Copy Pairing ID") ==
                "Copy pairing ID",
              "a copy command's tooltip is its title in sentence case")

        let complete = readyStore()
        let completeChecklist = complete.setupChecklist
        check(completeChecklist.allDone &&
                completeChecklist.items.count == 3 &&
                completeChecklist.items.allSatisfy { $0.remedy == nil },
              "a Mac that is set up has three done items and nothing to press")
        checkLaysOut(RotorFSSettingsStatusView(store: complete),
                     width: 480,
                     "the Status pane lays out a Mac that is set up")
        // A `TabView` lays out the tab in front and no other, so this is
        // the tabbed shell with General selected; the Status pane's own
        // checks are the ones that reach its rows.
        checkLaysOut(RotorFSSettingsContent(store: complete),
                     width: 480,
                     "Settings lays out as tabs, with General in front")

        // The other three states in one capture: the service answered and
        // reported trouble with itself, Finder integration is waiting on
        // the user, and this Mac's identity has not been read yet.
        let trouble = readyStore()
        trouble.snapshot.serviceTrouble =
            "RotorFS could not read the share inventory."
        trouble.snapshot.fileSystemExtension = .requiresApproval
        trouble.snapshot.identity = nil
        let troubleItems = trouble.setupChecklist.items
        check(troubleItems[0].state == .failed &&
                troubleItems[0].remedy == .refresh &&
                troubleItems[1].state == .needsApproval &&
                troubleItems[1].remedy == .openFileSystemExtensionsSettings &&
                troubleItems[2].state == .pending &&
                troubleItems[2].remedy == nil,
              "a failed item, one waiting on approval and one still being read are the pane's other three states")
        checkRenders(RotorFSSettingsStatusView(store: trouble),
                     width: 480, height: 460,
                     "the Status pane renders a failure, an approval and a check in progress")
    }

    /// A symbol name the system does not know draws nothing at all, and
    /// says nothing about it: no warning, no placeholder, just a gap where
    /// the glyph belonged. `questionmark.shield` — the obvious name for a
    /// trust the app cannot read — is not a name SF Symbols holds, and
    /// nothing but a reader who notices a pending Mac's missing shield
    /// would catch it. So every name the App can hand to SF Symbols is
    /// resolved here, from both of the places names come from: the
    /// literals written at its call sites, and the vocabularies the model
    /// picks from, which never pass a literal to a call site at all.
    private static func testEverySymbolTheAppNamesExists() throws {
        var names = appSymbolVocabulary()
        for path in try appSourcePaths() {
            names.formUnion(symbolNames(inCallSitesOf: try source(path)))
        }
        for name in names.sorted() {
            check(NSImage(
                systemSymbolName: name, accessibilityDescription: nil) != nil,
                  "the App's SF Symbol \(name) exists on this macOS")
        }
        // A sweep that stops matching still passes over the empty set, so
        // the count is the floor under the check above, and the sentinels
        // below prove each of the three ways a name reaches it.
        check(names.count >= 30,
              "the symbol sweep still reaches the App's glyphs")
        check(names.contains("arrow.down") &&
                names.contains("cable.connector.slash"),
              "the sweep reads a symbol named at a call site")
        // The pairing sheet's Fingerprints disclosure and the menu bar's
        // notice line write the name on the line after the label, inside a
        // ternary; a line-based read would miss exactly the arm a typo
        // hides in.
        check(names.contains("info.circle.fill") &&
                names.contains("chevron.down"),
              "the sweep reads a symbol named on the far arm of a ternary")
        check(names.contains("shield.slash") &&
                names.contains("macpro.gen3") &&
                names.contains("xmark.circle.fill") &&
                names.contains("arrow.triangle.2.circlepath"),
              "the sweep reads a glyph the model chooses, not a call site")
    }

    /// The window draws each Mac as Finder pictures its model, at the size
    /// it stands at, and a code macOS declares no Mac for — a newer model,
    /// a marketing name — as macOS's generic Mac. NSWorkspace makes
    /// a new image on every call, so each picture is kept per model and
    /// size. This needs no graphic access.
    private static func testMacPicturesFollowTheModel() {
        let studio = RotorFSMacPicture.picture("Mac15,14", side: 44)
        let generic = RotorFSMacPicture.picture(nil, side: 44)
        check(studio != nil &&
                studio?.size == NSSize(width: 44, height: 44) &&
                studio === RotorFSMacPicture.picture("Mac16,9", side: 44) &&
                studio === RotorFSMacPicture.picture("Mac15,14", side: 44) &&
                RotorFSMacPicture.picture("Mac15,14", side: 64)?.size ==
                    NSSize(width: 64, height: 64),
              "a Mac Studio's code draws its model's picture, kept per model and size")
        check(generic != nil && generic !== studio &&
                RotorFSMacPicture.picture("Mac99,1", side: 44) === generic &&
                RotorFSMacPicture.picture(
                    "Mac Studio (2025)", side: 44) === generic &&
                RotorFSMacPicture.picture("iPhone15,2", side: 44) === generic,
              "an unknown model, a marketing name and another device's code draw the generic Mac")
    }

    /// Every SF Symbol name the App writes at a call site: the literals
    /// passed to `systemName:`, `systemImage:`, `systemSymbolName:` and
    /// `symbolName:`. The scan runs by call span rather than by line
    /// because three real sites put the name on the line after the label,
    /// inside a ternary. From the label the walk runs forward to the
    /// closing parenthesis of the call, stepping over quoted regions so a
    /// parenthesis inside a string cannot unbalance the depth, and the
    /// label itself counts only where an argument label can stand — after
    /// the open parenthesis, or after the comma of the argument before it
    /// — so that a stored property named `systemImage` is not read as a
    /// call.
    private static func symbolNames(
        inCallSitesOf source: String
    ) -> Set<String> {
        var names: Set<String> = []
        let labels = [
            "systemName:", "systemImage:", "systemSymbolName:", "symbolName:",
        ]
        for label in labels {
            var searchStart = source.startIndex
            while let found = source.range(
                of: label, range: searchStart..<source.endIndex) {
                searchStart = found.upperBound
                let preceding = source[source.startIndex..<found.lowerBound]
                    .last { !$0.isWhitespace }
                guard preceding == "(" || preceding == "," else { continue }
                names.formUnion(
                    symbolLiterals(after: found.upperBound, in: source))
            }
        }
        return names
    }

    /// The symbol-shaped string literals of one call, from just after its
    /// argument label to the parenthesis that closes the call. The
    /// look-ahead is bounded so that a call the walk cannot close — a
    /// signature it mistook for a call, say — reads a few lines rather
    /// than the rest of the file.
    private static func symbolLiterals(
        after start: String.Index, in source: String
    ) -> Set<String> {
        var names: Set<String> = []
        var index = start
        var depth = 0
        var scanned = 0
        while index < source.endIndex, scanned < 400 {
            scanned += 1
            let character = source[index]
            if character == "\"" {
                var literal = ""
                index = source.index(after: index)
                while index < source.endIndex, source[index] != "\"" {
                    if source[index] == "\\" {
                        index = source.index(after: index)
                        guard index < source.endIndex else { break }
                    }
                    literal.append(source[index])
                    index = source.index(after: index)
                }
                if index < source.endIndex {
                    index = source.index(after: index)
                }
                if isSymbolShaped(literal) { names.insert(literal) }
                continue
            }
            if character == "(" { depth += 1 }
            if character == ")" {
                if depth == 0 { break }
                depth -= 1
            }
            index = source.index(after: index)
        }
        return names
    }

    /// An SF Symbol name is lowercase words joined by dots, sometimes
    /// carrying a digit ("macpro.gen3"). Holding the sweep to that shape
    /// keeps prose out of it if a call site one day passes a sentence
    /// beside a symbol; a misspelled symbol still has the shape, so the
    /// filter cannot hide the mistake the sweep exists to catch.
    private static func isSymbolShaped(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("."), !value.hasSuffix(".") else { return false }
        return value.allSatisfy { $0 == "." || $0.isLowercase || $0.isNumber }
    }

    /// The glyphs the App chooses in code rather than at a call site: a
    /// trust state's shield, a setup row's mark, a Mac's hardware family,
    /// and the menu bar's badge. Each vocabulary is small and closed, so
    /// it is listed here; the two badge names the store returns as
    /// literals are the store's own answers in
    /// `testTrustRequestArrivesFromTheOtherMac()`, which is what keeps
    /// this list from drifting away from the store.
    private static func appSymbolVocabulary() -> Set<String> {
        var names: Set<String> = []
        // A Mac's label picks its glyph from the network it is reached
        // over, so the names never reach a call site as literals.
        for network in [PortsNetwork.ethernet, .wifi, .other] {
            names.insert(PortsStageMetrics.symbolName(for: network))
        }
        let trustStates: [RotorFSTrustState] = [
            .prepared, .activePendingConfirmation, .active,
            .revoking, .revoked, .unavailable,
        ]
        for state in trustStates { names.insert(state.systemImage) }
        for state in RotorFSSetupItemState.allCases {
            names.insert(RotorFSSetupChecklistItem(
                kind: .identity, state: state, detail: "", remedy: nil)
                .systemImage)
        }
        let families: [RotorFSMacFamily] = [
            .macStudio, .macMini, .macBook, .iMac, .macPro, .mac,
        ]
        for family in families { names.insert(family.symbolName) }
        names.insert(RotorFSUIStore.pendingTrustRequestBadgeSystemImage)
        names.insert("exclamationmark.circle.fill")
        names.insert("xmark.circle.fill")
        return names
    }

    /// A verified client that cannot use the service — it could not reach
    /// it, or met another build — asks the update marker why. While the
    /// background service from before an update is finishing — the marker
    /// is from this boot and the process it names is alive — the notice,
    /// the menu bar and This Mac say RotorFS is finishing an update, in
    /// blue and with no badge, and the next answer from the new service
    /// ends it. A copy of the app an update replaced says to quit and open
    /// RotorFS again. Otherwise a service that does not answer is RFS-366,
    /// another build is RFS-321, and every other failure shows its own
    /// sentence.
    private static func testServiceUpdateIsNotAnError() throws {
        let unresponsive = RotorFSServiceClient.unresponsiveMessage
        let unreachable = RotorFSServiceClientError.unavailable(unresponsive)
        let otherBuild = RotorFSServiceClientError.incompatible
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        func marker(
            local: Int, inbound: Int, other: Int = 0
        ) -> RotorFSServiceUpdateMarker {
            RotorFSServiceUpdateMarker(
                pid: getpid(),
                census: RotorFSAgentRetirementCensus(
                    localVolumes: local, inboundSessions: inbound,
                    other: other),
                updatedAt: written)
        }

        let plain = stubbedStore()
        plain.serviceUpdateMarkerRead = { nil }
        plain.apply(try catalogServiceReply())
        plain.applyServiceFailure(unreachable)
        check(plain.snapshot.serviceHealth == .unavailable(unresponsive) &&
                plain.snapshot.notice == unresponsive &&
                RotorFSReportCode.matching(unresponsive)?.code == "RFS-366" &&
                plain.snapshot.serviceHealth.isProblem &&
                plain.menuBarBadgeSystemImage == "xmark.circle.fill" &&
                plain.setupChecklist.items[0].state == .failed &&
                plain.setupChecklist.items[0].detail == unresponsive &&
                plain.setupChecklist.items[0].remedy == .refresh,
              "without a marker a service that does not answer is RFS-366")
        let waiting = marker(local: 1, inbound: 0)

        // Unreachable — the bundle was overwritten or deleted — or another
        // build — it was moved aside — the marker means the same. With
        // neither volumes nor another Mac left, the first minute is the
        // last moment; past it, RFS-375 with the Login Items recovery.
        let cases: [(RotorFSServiceUpdateMarker, TimeInterval, RotorFSServiceUpdate)] = [
            (marker(local: 1, inbound: 2), 600, .localVolumes),
            (marker(local: 0, inbound: 1), 600, .anotherMac),
            (marker(local: 0, inbound: 0, other: 2), 5, .finishing),
            (marker(local: 0, inbound: 0), 5, .finishing),
            (marker(local: 0, inbound: 0, other: 2), 61, .stalled),
            (marker(local: 0, inbound: 0), 61, .stalled),
        ]
        for failure in [unreachable, otherBuild] {
            for (found, age, update) in cases {
                let store = stubbedStore()
                store.serviceUpdateMarkerRead = { found }
                store.serviceUpdateClock = { written + age }
                store.apply(try catalogServiceReply())
                store.applyServiceFailure(failure)
                let item = store.setupChecklist.items[0]
                check(store.snapshot.serviceHealth == .updating(update) &&
                        !store.snapshot.serviceAvailable &&
                        store.snapshot.notice == update.sentence &&
                        !store.snapshot.serviceHealth.isProblem &&
                        store.menuBarBadgeSystemImage == nil &&
                        store.menuBarAccessibilityLabel == "RotorFS, Updating" &&
                        item.state == .updating &&
                        item.detail == update.sentence &&
                        item.remedy == nil &&
                        store.setupChecklist.mode == .checklist &&
                        store.setupChecklist.headlineIsUpdating &&
                        !store.setupChecklist.headlineNeedsUser &&
                        store.setupChecklist.headline == "Updating",
                      "a marker says RotorFS is finishing an update: \(update) after \(failure)")
                if update == .localVolumes, case .unavailable = failure {
                    captureForReview(
                        RotorFSThisMacCard(store: store), width: 420, height: 460,
                        as: "this-mac-finishing-update",
                        "This Mac's card says RotorFS is finishing an update on its checklist, with folders shared")
                    captureForReview(
                        RotorFSMenuBarView(
                            store: store, performance: RotorFSPerformanceModel()),
                        width: RotorFSMenuBarView.width, height: 480,
                        as: "menu-finishing-update",
                        "the menu's notice says RotorFS is finishing an update")
                }
                // The next poll that reaches the new service is ready.
                store.apply(try catalogServiceReply())
                check(store.snapshot.serviceHealth == .ready &&
                        store.snapshot.serviceAvailable &&
                        store.snapshot.notice == nil,
                      "the new service's first answer ends the update: \(update)")
            }
        }

        // The App as it launches after an update: no answer yet, so no
        // folders and no identity. The card is the checklist, and it says
        // the update in grey under Updating, not setup left to do.
        let launched = stubbedStore()
        launched.serviceUpdateMarkerRead = { waiting }
        launched.serviceUpdateClock = { written }
        launched.applyServiceFailure(unreachable)
        let launchedChecklist = launched.setupChecklist
        check(launched.snapshot.serviceHealth == .updating(.localVolumes) &&
                launchedChecklist.mode == .checklist &&
                launchedChecklist.items[0].state == .updating &&
                launchedChecklist.headline == "Updating" &&
                !launchedChecklist.headlineNeedsUser &&
                launchedChecklist.headlineIsUpdating,
              "an App launched after an update says Updating in grey on its checklist")
        captureForReview(
            RotorFSThisMacCard(store: launched), width: 420, height: 460,
            as: "this-mac-launched-during-update",
            "This Mac's card, launched while the service from before an update finishes")

        // Copy Report finds RFS-375 for every coded sentence and copies
        // the recovery the reader saw; the last moment has no code.
        let entry = RotorFSReportCode.rfs375
        let local = RotorFSServiceUpdate.localVolumes.sentence
        let anotherMac = RotorFSServiceUpdate.anotherMac.sentence
        let stalled = RotorFSServiceUpdate.stalled.sentence
        check(RotorFSReportCode.matching(local)?.code == "RFS-375" &&
                RotorFSReportCode.matching(anotherMac)?.code == "RFS-375" &&
                RotorFSReportCode.matching(stalled)?.code == "RFS-375" &&
                RotorFSReportCode.matching(
                    RotorFSServiceUpdate.finishing.sentence) == nil &&
                entry.recoveryIn(local) == entry.recovery &&
                entry.recoveryIn(anotherMac) ==
                    RotorFSServiceUpdate.anotherMacRecovery &&
                entry.recoveryIn(stalled) ==
                    RotorFSReportCode.rfs366.recovery &&
                entry.fields(
                    build: "build-123", mac: "Studio", route: .notConnected,
                    recovery: entry.recoveryIn(anotherMac)
                ).recovery == RotorFSServiceUpdate.anotherMacRecovery &&
                entry.fields(
                    build: "build-123", mac: "Studio", route: .notConnected,
                    recovery: entry.recoveryIn(stalled)
                ).recovery == RotorFSReportCode.rfs366.recovery &&
                RotorFSReportCode.matching(local)?.code == "RFS-375" &&
                RotorFSReportCode.display(local) == local,
              "the update's sentences carry RFS-375 and their own recovery into a report")

        // Without a marker another build is RFS-321, and a failure that
        // names no client error never reads the marker.
        let incompatible = stubbedStore()
        incompatible.serviceUpdateMarkerRead = { nil }
        incompatible.applyServiceFailure(otherBuild)
        let worded = stubbedStore()
        worded.serviceUpdateMarkerRead = { waiting }
        worded.applyServiceFailure("The service went away.")
        check(incompatible.snapshot.serviceHealth == .unavailable(
                    otherBuild.localizedDescription) &&
                RotorFSReportCode.matching(
                    otherBuild.localizedDescription)?.code == "RFS-321" &&
                worded.snapshot.serviceHealth ==
                    .unavailable("The service went away."),
              "without a marker another build is RFS-321, and a worded failure never reads the marker")

        // A copy of the app an update replaced: with no marker to explain
        // the failure, whichever service answers — the new one, as
        // another build, or none — it says RFS-376, in orange, with
        // nothing to press. A marker still comes first.
        let replacedSentence = "RotorFS was updated. Quit RotorFS and open it again."
        let failures: [Error] = [
            unreachable, otherBuild,
            RotorFSCodeSigningError.unavailable(
                "RotorFS service control requires an Apple-signed build with a Team ID."),
        ]
        for failure in failures {
            let store = stubbedStore()
            store.serviceUpdateMarkerRead = { nil }
            store.applicationWasReplaced = { true }
            store.apply(try catalogServiceReply())
            store.applyServiceFailure(failure)
            check(store.snapshot.serviceHealth == .applicationReplaced &&
                    store.snapshot.notice == replacedSentence &&
                    store.snapshot.serviceHealth.isProblem &&
                    store.menuBarBadgeSystemImage == "exclamationmark.circle.fill" &&
                    store.setupChecklist.items[0].state == .failed &&
                    store.setupChecklist.items[0].detail == replacedSentence &&
                    store.setupChecklist.items[0].remedy == nil &&
                    RotorFSReportCode.matching(replacedSentence)?.code ==
                        "RFS-376",
                  "a replaced copy of the app asks to be quit and opened again: \(failure)")
            if case RotorFSServiceClientError.incompatible = failure {
                captureForReview(
                    RotorFSThisMacCard(store: store), width: 420, height: 460,
                    as: "this-mac-replaced-app",
                    "This Mac's card in a copy of the app an update replaced")
            }
        }
        let replacedWithMarker = stubbedStore()
        replacedWithMarker.serviceUpdateMarkerRead = { waiting }
        replacedWithMarker.serviceUpdateClock = { written }
        replacedWithMarker.applicationWasReplaced = { true }
        replacedWithMarker.applyServiceFailure(unreachable)
        let notReplaced = stubbedStore()
        notReplaced.serviceUpdateMarkerRead = { nil }
        notReplaced.applicationWasReplaced = { false }
        notReplaced.applyServiceFailure(otherBuild)
        check(replacedWithMarker.snapshot.serviceHealth ==
                .updating(.localVolumes) &&
                notReplaced.snapshot.serviceHealth == .unavailable(
                    otherBuild.localizedDescription) &&
                stubbedStore().applicationWasReplaced() == false,
              "a marker comes before the replaced app, and an app that was not replaced shows the failure's own sentence")

        // The check the launch sets: what stands at the app's place now
        // against the code it launched with. Moved aside with a new copy
        // in its place, or deleted, it was replaced; the same build was
        // not; and an app whose own code could not be read at launch, or
        // whose file was replaced before it could be, decides as such.
        let launchedHash = Data(repeating: 0x7A, count: 20)
        let newerHash = Data(repeating: 0x7B, count: 20)
        let place = URL(fileURLWithPath: "/Applications/RotorFS.app")
        let identity = RotorFSCodeIdentity(
            uniqueHash: launchedHash, teamIdentifier: "TEAMID1234",
            signingIdentifier: rotorFSAppSigningIdentifier)
        struct Missing: Error {}
        let movedAside = RotorFSUIStore.applicationReplacementCheck(
            running: identity, bundleURL: place,
            installedHash: { $0 == place ? newerHash : launchedHash })
        let deleted = RotorFSUIStore.applicationReplacementCheck(
            running: identity, bundleURL: place,
            installedHash: { _ in throw Missing() })
        let same = RotorFSUIStore.applicationReplacementCheck(
            running: identity, bundleURL: place,
            installedHash: { _ in launchedHash })
        let unread = RotorFSUIStore.applicationReplacementCheck(
            running: nil, bundleURL: place,
            installedHash: { _ in newerHash })
        let swappedAtLaunch = RotorFSUIStore.applicationReplacementCheck(
            running: RotorFSCodeIdentity(
                uniqueHash: nil, teamIdentifier: "TEAMID1234",
                signingIdentifier: nil),
            bundleURL: place, installedHash: { _ in launchedHash })
        check(movedAside() && deleted() && !same() && !unread() &&
                swappedAtLaunch(),
              "the app was replaced when its place holds another build or nothing")
        // Over real code: this test executable against itself is the
        // same build, and against a place with nothing is replaced.
        let running = try RotorFSCodeSigning.runningCodeIdentity()
        guard let executable = Bundle.main.executableURL else {
            fail("the test executable is known")
        }
        check(!RotorFSUIStore.applicationReplacementCheck(
                running: running, bundleURL: executable)() &&
                RotorFSUIStore.applicationReplacementCheck(
                    running: running,
                    bundleURL: executable.appendingPathExtension("missing"))(),
              "the check reads the claimed hash of the code at the app's place")

        // The marker as the Agent writes it: believed for a live process
        // in this boot, ignored for one that is gone or another boot's.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotorfs-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(
            RotorFSServiceUpdateMarker.fileName)
        try RotorFSServiceUpdateMarker.write(
            marker(local: 1, inbound: 0), to: url)
        let gone = stubbedStore()
        gone.serviceUpdateMarkerRead = {
            RotorFSServiceUpdateMarker.read(at: url, isProcessAlive: { _ in false })
        }
        gone.applyServiceFailure(unreachable)
        let alive = stubbedStore()
        alive.serviceUpdateMarkerRead = { RotorFSServiceUpdateMarker.read(at: url) }
        alive.serviceUpdateClock = { written }
        alive.applyServiceFailure(unreachable)
        check(gone.snapshot.serviceHealth == .unavailable(unresponsive) &&
                alive.snapshot.serviceHealth == .updating(.localVolumes),
              "the App believes a marker only while the process it names is alive")
        try RotorFSServiceUpdateMarker.write(
            RotorFSServiceUpdateMarker(
                pid: getpid(),
                census: RotorFSAgentRetirementCensus(localVolumes: 1),
                updatedAt: written, bootSession: UUID().uuidString),
            to: url)
        let earlierBoot = stubbedStore()
        earlierBoot.serviceUpdateMarkerRead = {
            RotorFSServiceUpdateMarker.read(at: url)
        }
        earlierBoot.applyServiceFailure(unreachable)
        check(earlierBoot.snapshot.serviceHealth == .unavailable(unresponsive),
              "a marker from another boot, whose pid now names someone else, leaves RFS-366")
        check(RotorFSUIStore().serviceUpdateMarkerRead() == nil,
              "a process without the App Group reads no marker")
    }

    /// Reset RotorFS… is offered exactly while the Agent says its saved
    /// data cannot be read, and only while the Agent is answering. It asks
    /// in the window's alert, which is modal like the others; Cancel
    /// leaves everything as it was; a refusal is said in the failure
    /// alert with the Agent's own recovery; and a reset that went through
    /// takes the lists back to an empty Mac.
    private static func testConfigurationResetFlow() async throws {
        let store = stubbedStore()
        let healthy = try catalogServiceReply()
        store.apply(healthy)
        // An inventory failure the Agent does not call a configuration
        // problem keeps Try Again, and a reset cannot be begun over it.
        store.apply(try catalogServiceReply(
            inventoryError: "The RotorFS configuration commit is ambiguous after rename (missing): test"))
        store.beginConfigurationReset()
        check(store.snapshot.configurationProblem == nil &&
                store.setupChecklist.items[0].remedy == .refresh &&
                store.configurationReset == nil,
              "an inventory failure that is not a configuration problem offers no reset")

        let damaged = RotorFSReportCode.rfs367
        var damagedStatus = try catalogServiceReply(
            inventoryError: "\(damaged.message) \(damaged.recovery)").status
        damagedStatus.configurationProblem = .unreadable
        let damagedReply = RotorFSServiceReply(
            success: false, message: damagedStatus.inventoryError,
            status: damagedStatus)
        store.apply(damagedReply)
        check(store.snapshot.configurationProblem == .unreadable &&
                store.setupChecklist.items[0].remedy == .resetConfiguration &&
                store.setupChecklist.items[0].detail ==
                    damagedStatus.inventoryError &&
                RotorFSReportCode.matching(
                    store.setupChecklist.items[0].detail)?.code == "RFS-367",
              "a configuration the Agent cannot read offers Reset RotorFS…")
        captureForReview(
            RotorFSThisMacCard(store: store), width: 420, height: 460,
            as: "this-mac-configuration-unreadable",
            "This Mac's card with a configuration RotorFS cannot read lays out")
        captureForReview(
            RotorFSSettingsStatusView(store: store), width: 480, height: 420,
            as: "settings-status-configuration-unreadable",
            "Settings' Status pane with a configuration RotorFS cannot read lays out")
        captureForReview(
            RotorFSMenuBarView(
                store: store, performance: RotorFSPerformanceModel()),
            width: RotorFSMenuBarView.width, height: 480,
            as: "menu-configuration-unreadable",
            "the menu's notice with Reset RotorFS… under it lays out")

        // The verdict is the Agent's, so it goes with the Agent.
        store.applyServiceFailure("The RotorFS service stopped answering.")
        store.beginConfigurationReset()
        check(store.snapshot.configurationProblem == nil &&
                store.setupChecklist.items[0].remedy == .refresh &&
                store.configurationReset == nil,
              "a service that stopped answering offers no reset")
        store.apply(damagedReply)

        // The alert is the window's: it holds the window while it is up,
        // and Cancel leaves everything as it was.
        let calls = ResetCallCounter()
        store.resetConfigurationCall = {
            calls.increment()
            throw RotorFSServiceClientError.invalidReply
        }
        store.beginConfigurationReset()
        check(store.configurationReset ==
                RotorFSConfigurationResetState(problem: .unreadable) &&
                store.windowModalActionReason != nil,
              "Reset RotorFS… asks in the window's alert, which holds the window")
        store.cancelConfigurationReset()
        check(store.configurationReset == nil &&
                store.windowModalActionReason == nil && calls.count == 0 &&
                store.snapshot.configurationProblem == .unreadable,
              "Cancel resets nothing and offers the reset again")

        // A refusal comes back with the Agent's sentence and recovery.
        let busy = RotorFSReportCode.rfs369
        let refusedStatus = damagedStatus
        store.resetConfigurationCall = {
            calls.increment()
            return RotorFSServiceReply(
                success: false, message: busy.message,
                status: refusedStatus, recovery: busy.recovery)
        }
        store.beginConfigurationReset()
        await store.resetConfiguration()
        check(calls.count == 1 && store.configurationReset == nil &&
                store.sheetActionError?.step == "configuration_reset" &&
                store.sheetActionError?.stepTitle == "Reset RotorFS" &&
                store.sheetActionError?.message == busy.message &&
                store.sheetActionError?.recovery == busy.recovery &&
                store.snapshot.configurationProblem == .unreadable,
              "a refused reset says the Agent's sentence and recovery in the failure alert")
        // The failure alert holds the window, and the reset asks in the
        // same window: it waits rather than ask over another alert.
        store.beginConfigurationReset()
        check(store.configurationReset == nil &&
                store.sheetActionError != nil,
              "Reset RotorFS… asked over the window's failure alert")
        store.dismissSheetActionError()

        // A reset that never answered says what to look at next.
        store.resetConfigurationCall = {
            calls.increment()
            throw RotorFSServiceClientError.invalidReply
        }
        store.beginConfigurationReset()
        await store.resetConfiguration()
        check(calls.count == 2 &&
                store.sheetActionError?.step == "configuration_reset" &&
                store.sheetActionError?.recovery ==
                    RotorFSUIStore.configurationResetRecovery,
              "a reset that did not answer is reported with a next step")
        store.dismissSheetActionError()
        store.apply(damagedReply)

        // A reset that went through answers with the empty inventory the
        // Agent read after it, and the lists start over.
        let emptied = RotorFSServiceStatus(
            agentProcessIdentifier: healthy.status.agentProcessIdentifier,
            inventoryError: nil, presentationError: nil,
            identity: healthy.status.identity,
            discoveryAvailable: healthy.status.discoveryAvailable,
            trustedPeers: [], peerControl: healthy.status.peerControl,
            shares: [], connections: [])
        store.resetConfigurationCall = {
            calls.increment()
            return RotorFSServiceReply(
                success: true, message: "RotorFS was reset on this Mac.",
                status: emptied)
        }
        store.beginConfigurationReset()
        await store.resetConfiguration()
        check(calls.count == 3 && store.sheetActionError == nil &&
                store.configurationReset == nil &&
                store.snapshot.configurationProblem == nil &&
                store.snapshot.shares.isEmpty &&
                store.snapshot.mounts.isEmpty &&
                store.snapshot.trustedMacs.isEmpty &&
                store.activity.contains {
                    $0.message == "RotorFS was reset on this Mac."
                },
              "a reset that went through empties the lists and says so")
    }

    private final class ResetCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }
        func increment() { lock.withLock { calls += 1 } }
    }

    /// The Agent's note that launchd started it from a copy that is not
    /// installed, as the store reads it: there until taken.
    private final class StrayAgentNote: @unchecked Sendable {
        private let lock = NSLock()
        private var present: Bool
        init(present: Bool) { self.present = present }
        func place() { lock.withLock { present = true } }
        func take() -> Bool {
            lock.withLock {
                defer { present = false }
                return present
            }
        }
    }

    /// The store's registration clock, moved by hand.
    private final class RegistrationClock: @unchecked Sendable {
        private let lock = NSLock()
        private var uptime: TimeInterval = 1_000
        var now: TimeInterval { lock.withLock { uptime } }
        func advance(_ seconds: TimeInterval) {
            lock.withLock { uptime += seconds }
        }
    }

    /// A note from this boot that launchd started the Agent from a copy
    /// that is not installed makes the App register the Agent again, once
    /// per note, and a registration that fails is tried again a minute
    /// later until one succeeds; a refresh without a note never unregisters
    /// the Agent, whatever the service answers.
    private static func testStrayAgentNoteReregisters() async throws {
        let note = StrayAgentNote(present: false)
        let reregistrations = ResetCallCounter()
        let clock = RegistrationClock()
        let interval = RotorFSUIStore.registrationRetryInterval
        let store = stubbedStore()
        store.registrationClock = { clock.now }
        store.strayAgentMarkerConsume = { note.take() }
        store.agentJobIsMissing = { false }
        store.serviceReregister = {
            reregistrations.increment()
            return .enabled
        }
        await store.refresh()
        await store.refresh()
        check(reregistrations.count == 0,
              "without a note a refresh never registers the Agent again")
        note.place()
        await store.refresh()
        check(reregistrations.count == 1,
              "a note makes the next refresh register the Agent again")
        clock.advance(interval)
        await store.refresh()
        await store.refresh()
        check(reregistrations.count == 1,
              "a note whose registration succeeded is acted on once")

        // The note is gone once read, so a registration that fails stays
        // pending: tried again once the retry interval has passed, not
        // before, and no more once one succeeds.
        note.place()
        let failing = ResetCallCounter()
        store.serviceReregister = {
            failing.increment()
            throw RotorFSInstallationError.applicationNotInstalled
        }
        await store.refresh()
        await store.refresh()
        check(failing.count == 1,
              "a registration that fails is not tried again within the retry interval")
        clock.advance(interval)
        await store.refresh()
        check(failing.count == 2,
              "a registration that failed is tried again after the retry interval")
        store.serviceReregister = {
            reregistrations.increment()
            return .enabled
        }
        clock.advance(interval)
        await store.refresh()
        clock.advance(interval)
        await store.refresh()
        check(reregistrations.count == 2 && failing.count == 2,
              "once a registration succeeds the note is done with")

        // launchd has no job although the registration is enabled: the
        // Agent is registered again, and a job that does not come back is
        // asked about again only after the retry interval; a note is acted
        // on meanwhile all the same.
        let missing = stubbedStore()
        let missingClock = RegistrationClock()
        let missingRegistrations = ResetCallCounter()
        let lookups = ResetCallCounter()
        let missingNote = StrayAgentNote(present: false)
        missing.registrationClock = { missingClock.now }
        missing.strayAgentMarkerConsume = { missingNote.take() }
        missing.agentJobIsMissing = {
            lookups.increment()
            return true
        }
        missing.serviceReregister = {
            missingRegistrations.increment()
            return .enabled
        }
        await missing.refresh()
        check(missingRegistrations.count == 1,
              "a missing job makes the next refresh register the Agent again")
        await missing.refresh()
        await missing.refresh()
        check(missingRegistrations.count == 1 && lookups.count == 1,
              "a job still missing is not asked about again within the retry interval")
        missingNote.place()
        await missing.refresh()
        check(missingRegistrations.count == 2,
              "a note is acted on within the retry interval")
        missingClock.advance(interval)
        await missing.refresh()
        check(missingRegistrations.count == 3 && lookups.count == 2,
              "a job still missing is asked about again after the retry interval")
        check(interval == 60, "the retry interval is a minute")
    }

    /// RotorFS knows its own windows by the tag each scene's root view puts
    /// on the window it is in, not by SwiftUI's identifiers: the RotorFS
    /// window and Settings are told apart from each other and from any
    /// window no scene tagged, which is every menu bar panel. Full screen
    /// goes to the RotorFS window alone: each window here starts with none,
    /// as SwiftUI leaves a window it opens while RotorFS lives in the menu
    /// bar alone.
    private static func testWindowTags() {
        guard sessionHasGraphicAccess else {
            print("SKIP: window tags need a session with graphic access")
            return
        }
        _ = applicationConfigured
        func window(_ kind: RotorFSAppWindows.Kind?) -> NSWindow {
            let bounds = NSRect(x: 0, y: 0, width: 80, height: 60)
            let window = NSWindow(
                contentRect: bounds, styleMask: [.titled, .resizable],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.fullScreenNone]
            let content = Color.clear.background {
                if let kind { RotorFSWindowTag(kind: kind) }
            }
            window.contentView = NSHostingView(rootView: content)
            window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
            window.orderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        // The untagged window is up first, so by the time both tags have
        // landed on the windows after it, a tag that strayed onto every
        // window would have landed on this one too.
        let panel = window(nil)
        let management = window(.management)
        let settings = window(.settings)
        defer { [management, settings, panel].forEach { $0.orderOut(nil) } }
        // A tag lands when its view moves into the window, which SwiftUI
        // does on a pass of the run loop after the window is up.
        let deadline = Date().addingTimeInterval(hangGuard)
        while RotorFSAppWindows.kind(of: management) != .management ||
                RotorFSAppWindows.kind(of: settings) != .settings {
            guard Date() < deadline else {
                fail("each scene's window carries its tag within \(Int(hangGuard)) seconds")
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        check(RotorFSAppWindows.kind(of: management) == .management &&
                RotorFSAppWindows.kind(of: settings) == .settings &&
                RotorFSAppWindows.kind(of: panel) == nil,
              "each scene's window carries its kind, and an untagged window is not RotorFS's")
        RotorFSAppWindows.allowFullScreen()
        check(management.collectionBehavior.contains(.fullScreenPrimary) &&
                management.collectionBehavior.isDisjoint(
                    with: [.fullScreenAuxiliary, .fullScreenNone]),
              "the RotorFS window goes full screen and into a full-screen tile as the app's main window")
        check(settings.collectionBehavior == [.fullScreenNone] &&
                panel.collectionBehavior == [.fullScreenNone],
              "Settings and the menu bar's panels keep the full-screen behavior SwiftUI gave them")
    }

    /// What only the source can say. Each guard here is a property of how
    /// the App is wired rather than of anything a state draws, so no store
    /// check or capture can see it go: a Return that trusts a Mac or
    /// removes a folder, an activation taken from the front app, an App
    /// launched as an agent, an accent of its own, a presentation that
    /// exists only while one page is in front, and a failed verb reported
    /// under no step. Each reads its file without the whitespace, so
    /// rewrapping a line leaves the guard standing.
    private static func testSourceGuards() throws {
        // The decision sheet can come up while the reader types in another
        // app, so nothing on it is the default: a stray Return must not
        // trust a Mac. Not Now is its cancel.
        let requestSheet = unspaced(declaration(
            "RotorFSTrustRequestSheet",
            in: try source("App/UI/RotorFSPairingSheet.swift")))
        check(requestSheet.contains(".keyboardShortcut(.cancelAction)") &&
                !requestSheet.contains(".keyboardShortcut(.defaultAction)") &&
                !requestSheet.contains(".keyboardShortcut(.return"),
              "nothing on the decision sheet is the default, and Later is its cancel")
        // The destructive confirmation has no default button either: Return
        // removes nothing, and Cancel is Escape through its role. The OK
        // that stands in for it when nothing can be removed is the default.
        let confirmation = unspaced(declaration(
            "RotorFSCardConfirmationAlert",
            in: try source("App/UI/RotorFSRows.swift")))
        let defaultSplit = confirmation.components(
            separatedBy: ".keyboardShortcut(.defaultAction)")
        check(defaultSplit.count == 2 &&
                defaultSplit[0].range(of: "Button(\"OK\"", options: .backwards)
                    .map { !defaultSplit[0][$0.upperBound...].contains("Button(") }
                    == true,
              "the destructive confirmation has no default button, and its lone OK is the default")

        // Reset RotorFS erases this Mac's shares, connections and trusts,
        // so its alert has no default button either: Cancel is Escape
        // through its role, and Reset RotorFS is destructive.
        // Each scene's root view tags its window, which is how the host
        // tells RotorFS's windows from the menu bar's: a scene without its
        // tag would take the Dock icon away while it shows, or, for the
        // RotorFS window, never raise a trust request.
        let entry = unspaced(try source("App/RotorFSApp.swift"))
        check(entry.contains(
                "Settings{RotorFSSettingsContent(store:appDelegate.store).background{RotorFSWindowTag(kind:.settings)}}") &&
                entry.contains(
                    "Window(\"RotorFS\",id:RotorFSSceneID.management){RotorFSWindowView(store:appDelegate.store,performance:appDelegate.performance).background{RotorFSWindowTag(kind:.management)}}"),
              "Settings and the RotorFS window each tag the window their root view is in")
        // SwiftUI's own updates and the host's both give the RotorFS window
        // full screen while RotorFS is regular (RotorFSAppWindows.allowFullScreen).
        check(entry.contains(
                ".windowManagerRole(.principal).commands{CommandGroup(replacing:.appInfo)") &&
                entry.contains(
                    "defer{ifpresence==.regular{RotorFSAppWindows.allowFullScreen()}}"),
              "the RotorFS window is the app's principal window, and every presence pass of a regular app gives it full screen")
        // The View menu lists the two pages ahead of Enter Full Screen and
        // nothing about a sidebar, since the window has none: the pages are
        // placed before the sidebar's group and never in its place, which
        // is where the system puts Enter Full Screen. The Window menu
        // names the RotorFS window, which SwiftUI lists no item for, and
        // Help opens the guide rather than standing empty.
        check(entry.contains(
                "CommandGroup(before:.sidebar){RotorFSPageCommands()}") &&
                !entry.contains("SidebarCommands()") &&
                !entry.contains("CommandGroup(replacing:.sidebar)") &&
                entry.contains(
                    "CommandGroup(before:.windowList){RotorFSOpenWindowCommand()}") &&
                entry.contains(
                    "CommandGroup(replacing:.help){RotorFSHelpCommands()}") &&
                entry.contains(
                    #"Button("RotorFSHelp"){open(RotorFSHelpLink.guide)}"#),
              "the View menu lists the pages and keeps Enter Full Screen, the Window menu opens the RotorFS window, and Help opens the guide")

        let window = unspaced(try source("App/UI/RotorFSWindowView.swift"))
        let resetAlert = window.components(
            separatedBy: ".alert(RotorFSConfigurationResetState.alertTitle,")
        let resetButtons = resetAlert.count == 2
            ? resetAlert[1].components(separatedBy: "}message:")[0] : ""
        check(resetButtons.contains(
                #"Button("Cancel",role:.cancel){store.cancelConfigurationReset()}"#) &&
                resetButtons.contains(
                    "Button(RotorFSConfigurationResetState.actionTitle,role:.destructive)") &&
                !resetButtons.contains(".keyboardShortcut("),
              "the Reset RotorFS alert is the window's, has no default button, and its reset is destructive")
        // The menu bar's notice says the configuration-problem sentence,
        // which names Reset RotorFS…, so it carries the button whenever the
        // reset is offered, and opens the window first.
        let menu = unspaced(try source("App/UI/RotorFSMenuBarView.swift"))
        check(menu.contains(
                "remedy:store.snapshot.noticeRemedy,store:store,openWindow:{openRotorFS()})") &&
                menu.contains(
                    "RotorFSSetupRemedyButton(remedy:remedy,store:store,openWindow:openWindow)") &&
                menu.contains(
                    #"remedy==.resetConfiguration?"menu-notice-reset":"menu-notice-setup-remedy""#),
              "the menu's notice offers Reset RotorFS… whenever its sentence names it")
        // The Agent's live provider is the one place the App's reset
        // reaches the store, and it must ask the store to erase only what
        // cannot be read, against this Mac's own mount table.
        let liveProvider = unspaced(
            try source("Agent/RotorFSAgentInventoryRuntime.swift"))
        check(liveProvider.contains(
                "TLProductStore().resetConfiguration(requiringUnreadable:true)") &&
                !liveProvider.contains("requiringUnreadable:false") &&
                !liveProvider.contains("mountTable:"),
              "the App's reset erases only a configuration the store cannot read, and reads the real mount table")

        for path in try appSourcePaths() {
            let text = unspaced(try source(path))
            check(!text.contains("activate(ignoringOtherApps"),
                  "\(path) activates without stealing the front app")
        }
        // The App is not an agent-style app: macOS activates it at launch,
        // which is what puts the Connections view in front. The Agent stays one.
        let appInfo = try propertyList("App/Info.plist")
        let agentInfo = try propertyList("Agent/Info.plist")
        check(appInfo["LSUIElement"] as? Bool == false &&
                agentInfo["LSUIElement"] as? Bool == true,
              "the App launches as an ordinary app; the Agent stays an agent")
        // About RotorFS shows the license's copyright line under the
        // version AppKit reads from the bundle.
        check(appInfo["NSHumanReadableCopyright"] as? String ==
                "Copyright © 2026 Alessandro Bologna / Dev7A",
              "About RotorFS carries the copyright line")
        // Its credits end with the trademark notice of the website's
        // footer, word for word.
        let footerNotice = try source("site/src/_partials/footer.html")
            .components(separatedBy: "<p>")
            .first { $0.contains("are trademarks of Apple Inc.") }?
            .components(separatedBy: "</p>")[0] ?? ""
        let notice = unspaced(try source("Shared/RotorFSTrademarkNotice.swift"))
        check(!footerNotice.isEmpty &&
                notice.contains(
                    "staticlettext=String(localized:\"\(unspaced(footerNotice))\")") &&
                entry.contains("+\"\\n\\n\"+RotorFSTrademarkNotice.text,"),
              "About RotorFS credits the trademark notice the website's footer carries")
        // The Agent holds the network code, so its purpose string is the
        // one macOS shows; both say the same thing in plain words.
        let appPurpose = appInfo["NSLocalNetworkUsageDescription"] as? String
        let agentPurpose = agentInfo["NSLocalNetworkUsageDescription"] as? String
        check(appPurpose != nil && appPurpose == agentPurpose &&
                appPurpose?.contains("peer control") == false &&
                appPurpose?.contains("trusted Macs can find") == false,
              "the App and the Agent explain the local network the same way, without internal terms")
        let appVolumesPurpose = appInfo["NSNetworkVolumesUsageDescription"] as? String
        let agentVolumesPurpose = agentInfo["NSNetworkVolumesUsageDescription"] as? String
        check(appVolumesPurpose != nil && appVolumesPurpose == agentVolumesPurpose &&
                appVolumesPurpose?.contains("F_RDADVISE") == false &&
                appVolumesPurpose?.contains("kernel_advice") == false,
              "the App and the Agent explain network volume read-ahead access the same way, without internal terms")
        // An app that names an accent of its own gets it under Multicolor
        // while Finder's folders stay the system blue, so RotorFS names
        // none and ships no AccentColor asset.
        let assets = repository.appendingPathComponent("App/Assets.xcassets")
        check(appInfo["NSAccentColorName"] == nil &&
                FileManager.default.fileExists(atPath: assets.path) &&
                !FileManager.default.fileExists(atPath: assets
                    .appendingPathComponent("AccentColor.colorset").path),
              "the app declares no accent of its own, so its tiles wear the colour Finder's folders do")

        // The window's sheets and alerts are the shell's, the destructive
        // confirmation included, and no page or card carries one.
        // Presented by the Connections view, they would exist only while it was
        // the page in front: a trust request arriving on Monitoring would
        // be raised into a sheet that is not in the hierarchy.
        let rows = try source("App/UI/RotorFSRows.swift")
        let confirmationModifier = declaration(
            "RotorFSCardConfirmationAlert", in: rows)
        // Forget Connection… is a line of its own under the folder row's
        // words, where its whole title fits: at the trailing edge it would
        // be cut to "Forget Connec…" inside its own button, so the trailing
        // control carries no Forget Connection… of its own.
        let folderRow = unspaced(declaration("RotorFSFolderRowView", in: rows))
            .components(separatedBy: "privatevartrailing:someView{")
        check(folderRow.count == 2 &&
                folderRow[0].contains(
                    #"ifletmount=forgettableMount{Button("ForgetConnection…")"#) &&
                !folderRow[1].components(
                    separatedBy: "privatevarmenuItems:someView{")[0]
                    .contains("ForgetConnection"),
              "Forget Connection… sits under the folder row's words and not at its trailing edge")
        // The share row's switch asks the store before it stops a folder
        // a Mac has open, or may have: without this branch the switch
        // would go straight to the stop that cuts that Mac off.
        check(unspaced(declaration("RotorFSShareRowView", in: rows)).contains(
                "if!value,use!=.none{openWindow?()store.beginStopShare(share)return}guardpendingSwitch.begin(value)else{return}"),
              "turning a share's switch off asks first while the share is, or may be, in use")
        for path in try appSourcePaths() {
            let text = unspaced(path == "App/UI/RotorFSRows.swift"
                ? rows.replacingOccurrences(of: confirmationModifier, with: "")
                : try source(path))
            let presentations = [".sheet(", ".alert(", ".confirmationDialog("]
                .reduce(0) { $0 + text.components(separatedBy: $1).count - 1 }
            if path == "App/UI/RotorFSWindowView.swift" {
                check(presentations > 0 && text.contains(
                    ".modifier(RotorFSCardConfirmationAlert(store:store))"),
                      "the shell presents the window's sheets and alerts, the destructive confirmation among them")
            } else {
                check(presentations == 0 && !text.contains(
                    ".modifier(RotorFSCardConfirmationAlert("),
                      "\(path) presents no sheet or alert of its own: they are the shell's")
            }
        }

        // Each step listed here, the ones a user's verb can fail at, is one
        // the store names and has a title in the models, so a failed verb is
        // never reported as "Complete the operation". The titles themselves
        // are checked in RotorFSUITests.
        let storeSteps = stepNames(
            in: try source("App/UI/RotorFSUIStore.swift"))
        for step in [
            "identity_creation", "share_creation", "share_access",
            "share_start", "share_stop", "share_removal", "peer_trust",
            "trust_revocation", "connection", "connection_reconnect",
            "connection_interruption_dismissal",
            "connection_failure_dismissal", "connection_removal",
            "configuration_reset",
        ] {
            check(storeSteps.contains(step) &&
                    RotorFSActionErrorPresentation(
                        code: "service_action_failed", step: step,
                        message: "m", recovery: "r").stepTitle !=
                    "Complete the operation",
                  "the store's step \(step) has a title in the models")
        }
    }

    /// Every step name the store gives a failure: after `step:` or
    /// `failureStep:`, or assigned to a `step`, either arm of a ternary
    /// included, however the expression is wrapped.
    private static func stepNames(in source: String) -> Set<String> {
        let pattern = #"\b(?:failureStep|step)\s*[:=]\s*"# +
            #"(?:[A-Za-z_.]+\s*(?:==\s*nil\s*)?\?\s*)?"# +
            #""([a-z_]+)"(?:\s*:\s*"([a-z_]+)")?"#
        guard let expression = try? NSRegularExpression(pattern: pattern)
        else { fail("the step pattern compiles") }
        var names: Set<String> = []
        let whole = NSRange(source.startIndex..., in: source)
        for match in expression.matches(in: source, range: whole) {
            for group in 1..<match.numberOfRanges {
                guard let range = Range(match.range(at: group), in: source)
                else { continue }
                names.insert(String(source[range]))
            }
        }
        return names
    }

    /// `text` without its whitespace, so a guard reads the same however a
    /// line is wrapped or indented.
    private static func unspaced(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    /// The string literals `text` passes to a Thunderbolt check failure —
    /// a `RotorFSPeerPhysicalProofError` case with a detail — and those
    /// its `diagnostic(status:detail:)` builds, each read up to the
    /// parenthesis or brace that closes the call or the body.
    private static func proofErrorDetailLiterals(in text: String) -> [String] {
        let pattern =
            #"\.(invalidReceipt|helperUnavailable|helperFailure|coordinatorUnavailable)\(|static func diagnostic\(status: Int32, detail: String\) -> String \{"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            fail("the proof detail pattern compiles")
        }
        var literals: [String] = []
        for match in expression.matches(
            in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let opening = Range(match.range, in: text) else { continue }
            var index = opening.upperBound
            var depth = 1
            var inLiteral = false
            var escaped = false
            var current = ""
            while index < text.endIndex, depth > 0 {
                let character = text[index]
                if inLiteral {
                    if escaped {
                        escaped = false
                        current.append(character)
                    } else if character == "\\" {
                        escaped = true
                        current.append(character)
                    } else if character == "\"" {
                        inLiteral = false
                        literals.append(current)
                        current = ""
                    } else {
                        current.append(character)
                    }
                } else if character == "\"" {
                    inLiteral = true
                } else if character == "(" || character == "{" {
                    depth += 1
                } else if character == ")" || character == "}" {
                    depth -= 1
                }
                index = text.index(after: index)
            }
        }
        return literals
    }

    /// The top-level `struct` named `name` in `source`, from its opening
    /// line to the brace that closes it at the start of a line; empty if
    /// the file declares no such type, so a guard over a renamed type
    /// fails rather than passing over nothing.
    private static func declaration(
        _ name: String, in source: String
    ) -> String {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.hasPrefix("struct \(name):") || $0.hasPrefix("struct \(name) ")
        }), let end = lines[start...].firstIndex(of: "}") else { return "" }
        return lines[start...end].joined(separator: "\n")
    }

    private static func propertyList(
        _ relativePath: String
    ) throws -> [String: Any] {
        let data = try Data(
            contentsOf: repository.appendingPathComponent(relativePath))
        guard let plist = try PropertyListSerialization.propertyList(
            from: data, format: nil) as? [String: Any] else {
            fail("\(relativePath) is a dictionary")
        }
        return plist
    }

    /// Nothing asks macOS about notifications at launch. The Settings
    /// switch and This Mac's offer both press the store's one method,
    /// which asks the Agent only while macOS has never been asked, one
    /// alert at a time, and takes the answer — including Don't Allow — as
    /// an answer rather than as an outage.
    private static func testNotificationAuthorizationIsAsked() async throws {
        let store = stubbedStore()
        let probe = NotificationAuthorizationProbe()
        store.requestNotificationAuthorizationCall = { _ in
            try probe.answer()
        }
        let base = try serviceReply(peerState: "active")
        func reply(
            authorization: String?, success: Bool = true,
            message: String? = nil
        ) -> RotorFSServiceReply {
            var status = base.status
            status.notificationAuthorization = authorization
            return RotorFSServiceReply(
                success: success, message: message, status: status)
        }
        store.apply(reply(authorization: "notDetermined"))
        check(store.snapshot.offersNotificationAuthorization &&
                !store.isRequestingNotificationAuthorization,
              "the fixture starts with macOS unasked, so This Mac offers to turn notifications on")

        // The alert is up: the press reached the Agent, and the offer's
        // button is disabled while it stands there.
        probe.answer(
            with: reply(
                authorization: "authorized",
                message: "RotorFS trust notifications are authorized."),
            holding: true)
        store.requestNotificationAuthorization()
        try await waitUntil(
            probe.calls > 0, "Turn On… reaches the Agent")
        check(probe.calls == 1 && store.isRequestingNotificationAuthorization,
              "Turn On… asks the Agent, whose alert waits on the user")
        store.requestNotificationAuthorization()
        check(probe.calls == 1,
              "a second press while the alert is up does not stack a second one behind it")
        probe.release()
        guard let asked = store.notificationAuthorizationTask else {
            fail("the request runs as a task the store can cancel")
        }
        await asked.value
        check(probe.calls == 1 &&
                store.snapshot.notificationAuthorization == .authorized &&
                !store.snapshot.offersNotificationAuthorization &&
                !store.isRequestingNotificationAuthorization,
              "the answer rides the reply, so the offer withdraws itself without waiting for a poll")

        // Whichever way macOS answered, nothing asks again. This covers
        // the Settings switch too: it calls the same method whenever it is
        // turned on.
        for answered in ["authorized", "denied"] {
            store.apply(reply(authorization: answered))
            store.requestNotificationAuthorization()
            check(probe.calls == 1 && store.notificationAuthorizationTask == nil,
                  "nothing asks macOS again once it has answered")
        }

        // Nor before it has answered at all. A status carrying no answer
        // keeps the last one, so the state where the Agent has said
        // nothing needs a store that has never been told: the first reply
        // arrives before the Agent has asked the notification center, and
        // an App with no answer may not act on one.
        let unheard = stubbedStore()
        let unheardProbe = NotificationAuthorizationProbe()
        unheard.requestNotificationAuthorizationCall = { _ in
            try unheardProbe.answer()
        }
        unheard.apply(reply(authorization: nil))
        check(unheard.snapshot.notificationAuthorization == nil,
              "an Agent that has not asked macOS leaves the App with no answer at all")
        unheard.requestNotificationAuthorization()
        check(unheardProbe.calls == 0 &&
                unheard.notificationAuthorizationTask == nil,
              "nothing asks before an Agent has said what macOS answered")

        // Don't Allow: a refusal is the user's answer, so it stays out of
        // the service notice, off the menu bar's badge, and off the
        // checklist's Background sharing item.
        store.apply(reply(authorization: "notDetermined"))
        probe.answer(with: reply(
            authorization: "denied", success: false,
            message: "RotorFS notification authorization was not granted."))
        store.requestNotificationAuthorization()
        guard let refused = store.notificationAuthorizationTask else {
            fail("the refusal runs the same way the grant does")
        }
        await refused.value
        check(probe.calls == 2 && store.snapshot.serviceTrouble == nil &&
                store.snapshot.serviceHealth == .ready &&
                store.snapshot.notice == nil &&
                store.menuBarBadgeSystemImage == nil &&
                store.snapshot.serviceAvailable &&
                store.setupChecklist.items[0].state == .done &&
                store.snapshot.notificationAuthorization == .denied &&
                !store.snapshot.offersNotificationAuthorization &&
                store.activity.first?.message ==
                    "RotorFS notification authorization was not granted.",
              "Don't Allow is an answer, not service trouble, and it withdraws the offer too")

        // An alert left standing: the verb waits half an hour before the
        // client gives up, and giving up is that request's own answer. It
        // says so on the activity line and changes nothing else — the
        // service stays available, the menu bar keeps its badge off, and
        // the offer keeps the button that starts it again.
        store.apply(reply(authorization: "notDetermined"))
        store.requestNotificationAuthorizationCall = { _ in
            throw RotorFSServiceClientError.unavailable(
                RotorFSServiceClient.notificationAuthorizationTimedOutMessage)
        }
        store.requestNotificationAuthorization()
        guard let unanswered = store.notificationAuthorizationTask else {
            fail("the unanswered alert runs the same way an answer does")
        }
        await unanswered.value
        check(store.snapshot.serviceAvailable &&
                store.snapshot.serviceTrouble == nil &&
                store.snapshot.serviceHealth == .ready &&
                store.snapshot.notice == nil &&
                store.menuBarBadgeSystemImage == nil &&
                store.snapshot.offersNotificationAuthorization &&
                !store.isRequestingNotificationAuthorization &&
                store.activity.first?.kind == .warning &&
                store.activity.first?.message == RotorFSServiceClient
                    .notificationAuthorizationTimedOutMessage,
              "an alert nobody answered is a warning on the row that asked, not a service that went away")

        // Any other failure is the service's, and takes the service's path.
        store.apply(reply(authorization: "notDetermined"))
        store.requestNotificationAuthorizationCall = { _ in
            throw RotorFSServiceClientError.unavailable(
                "The RotorFS service is unavailable.")
        }
        store.requestNotificationAuthorization()
        guard let lost = store.notificationAuthorizationTask else {
            fail("a lost Agent runs the same way an answer does")
        }
        await lost.value
        check(!store.snapshot.serviceAvailable &&
                store.snapshot.serviceTrouble ==
                    "The RotorFS service is unavailable." &&
                store.activity.first?.kind == .failure,
              "a genuine XPC failure still reports the service unavailable")

        // Turn On… means notifications on, and macOS's alert is only half
        // of that: the Agent reads RotorFS's own switch before it
        // publishes. A press over a switch somebody had turned off in
        // Settings turns it back on, or Allow would be answered by
        // silence for as long as the switch stayed off.
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            fail("a temporary preference suite opens")
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        RotorFSNotificationPreference.setEnabled(false, in: suite)
        let switchedOff = stubbedStore(appGroupDefaults: suite)
        let switchProbe = NotificationAuthorizationProbe()
        switchedOff.requestNotificationAuthorizationCall = { _ in
            try switchProbe.answer()
        }
        switchProbe.answer(with: reply(authorization: "authorized"))
        switchedOff.apply(reply(authorization: "notDetermined"))
        check(switchedOff.snapshot.offersNotificationAuthorization &&
                !RotorFSNotificationPreference.isEnabled(in: suite),
              "the offer stands over a switch that is off: macOS has still never been asked")
        switchedOff.requestNotificationAuthorization()
        check(RotorFSNotificationPreference.isEnabled(in: suite),
              "the press turns the switch on before the alert is even raised")
        guard let switchAsked = switchedOff.notificationAuthorizationTask
        else {
            fail("the press asks macOS the way it does with the switch on")
        }
        await switchAsked.value
        check(switchProbe.calls == 1 &&
                switchedOff.snapshot.notificationAuthorization ==
                    .authorized &&
                RotorFSNotificationPreference.isEnabled(in: suite),
              "and Allow leaves both halves on, so what the alert bought is published")

        // The rule that spares macOS a second question does not spare the
        // switch: an answered system draws neither offer nor footer
        // button, but wherever the press still arrives it means the same
        // thing.
        RotorFSNotificationPreference.setEnabled(false, in: suite)
        switchedOff.requestNotificationAuthorization()
        check(switchProbe.calls == 1 &&
                switchedOff.notificationAuthorizationTask == nil &&
                RotorFSNotificationPreference.isEnabled(in: suite),
              "a press macOS has already answered turns the switch on and asks nothing again")

        // A bundle that names no App Group has no switch to write: the
        // preference reads as on there and the press only asks macOS.
        let unshared = stubbedStore(appGroupDefaults: nil)
        unshared.requestNotificationAuthorizationCall = { _ in
            try switchProbe.answer()
        }
        unshared.apply(reply(authorization: "notDetermined"))
        unshared.requestNotificationAuthorization()
        guard let unsharedAsked = unshared.notificationAuthorizationTask else {
            fail("the press without an App Group still asks macOS")
        }
        await unsharedAsked.value
        check(switchProbe.calls == 2 &&
                unshared.snapshot.notificationAuthorization == .authorized,
              "without an App Group the press asks macOS and writes no preference at all")
    }

    /// The injected notification-authorization verb: it counts its calls,
    /// answers with the reply the test set, and can hold that answer back
    /// so the test can press Turn On… again while macOS's alert is still
    /// on screen.
    private final class NotificationAuthorizationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var count = 0
        private var pending: RotorFSServiceReply?
        private var holds = false

        var calls: Int { lock.withLock { count } }

        func answer(with reply: RotorFSServiceReply, holding: Bool = false) {
            lock.withLock {
                pending = reply
                holds = holding
            }
        }

        func release() { gate.signal() }

        func answer() throws -> RotorFSServiceReply {
            let held = lock.withLock { () -> Bool in
                count += 1
                return holds
            }
            if held {
                RotorFSUIViewTests.block(
                    on: gate, "the held notification question is answered")
            }
            guard let reply = lock.withLock({ pending }) else {
                throw RotorFSCommandError(
                    code: "no_reply", step: "notification_authorization",
                    message: "The probe was asked with no reply set.",
                    recovery: "Set one.")
            }
            return reply
        }
    }

    private static func serviceReply(
        peerState: String, sessionFingerprint: String? = nil,
        remoteAcknowledgedAt: Int? = nil
    ) throws -> RotorFSServiceReply {
        let runtimeFingerprint = sessionFingerprint ?? fingerprint("C")
        let activatedAt = ["active", "revoking", "revoked"]
            .contains(peerState) ? "1" : "null"
        let revokedAt = peerState == "revoked" ? "2" : "null"
        let remoteAcknowledgment = remoteAcknowledgedAt.map(String.init)
            ?? "null"
        let json = """
        {
          "success": true,
          "status": {
            "agentProcessIdentifier": 123,
            "trustedPeers": [{
              "id": "\(trustID.uuidString)",
              "displayName": "Studio Mac",
              "fingerprint": "\(fingerprint("c"))",
              "state": "\(peerState)",
              "createdAt": 0,
              "activatedAt": \(activatedAt),
              "revokedAt": \(revokedAt),
              "remoteRevocationAcknowledgedAt": \(remoteAcknowledgment),
              "routeHints": []
            }],
            "peerControl": {
              "state": "running",
              "processIdentifier": 321
            },
            "shares": [{
              "share": {
                "id": "\(shareID.uuidString)",
                "name": "Local Engineering",
                "path": "/Users/test/Engineering",
                "port": 19820,
                "access": "read_write",
                "desiredState": "running"
              },
              "state": "running",
              "processIdentifier": 456,
              "runtimeSessions": [{
                "shareID": "\(shareID.uuidString)",
                "trustID": "\(trustID.uuidString)",
                "clientFingerprint": "\(runtimeFingerprint)",
                "access": "read_only",
                "runtimeTransport": "rdma"
              }]
            }],
            "connections": [{
              "connection": {
                "id": "\(connectionID.uuidString)",
                "peerTrustID": "\(trustID.uuidString)",
                "remoteShareID": "\(shareID.uuidString)",
                "cachedPeerName": "Studio Mac",
                "cachedShareName": "Engineering",
                "cachedPort": 19821,
                "mountPath": "/Volumes/Engineering",
                "mounted": true,
                "cachedAccess": "read_only",
                "catalogObservedAt": 3,
                "trustState": "verified",
                "runtimeTransport": "authenticated_tcp"
              },
              "state": "running",
              "processIdentifier": 789,
              "movingToFasterLink": false,
              "awaitsFasterLinkLook": false,
              "readAheadIsOpeningVolume": false
            }]
          }
        }
        """
        return try JSONDecoder().decode(
            RotorFSServiceReply.self, from: Data(json.utf8))
    }

    private static func physicalDiscovery(
        status: RotorFSPeerDiscoveryStatus = .available,
        peers: [RotorFSPhysicalPeer], detail: String? = nil
    ) -> RotorFSPeerDiscoveryResult {
        RotorFSPeerDiscoveryResult(
            status: status, peers: peers, detail: detail)
    }

    private static func physicalPeer(
        id: UUID, bridgeMember: String = "en5", portLabel: String? = nil,
        linkCount: Int = 1
    ) -> RotorFSPhysicalPeer {
        RotorFSPhysicalPeer(
            discoveryID: id, displayName: "MacBook",
            hostName: "macbook.local",
            address: "fe80::2%\(bridgeMember)",
            identityFingerprint: fingerprint("e"), controlPort: 19_819,
            protocolVersion: 2,
            linkLayerAddress: "36:a0:02:0c:0d:40",
            bridgeMember: bridgeMember,
            rdmaDevice: "rdma_\(bridgeMember)", mappingState: .ready,
            disabledReason: nil,
            linkCount: linkCount, portLabel: portLabel)
    }

    /// Checks that `view` resolves to drawing, or skips where the session
    /// cannot host a window. Positive render checks go through here so none
    /// can sit outside the graphic-access guard.
    private static func checkRenders<V: View>(
        _ view: V, width: CGFloat, height: CGFloat,
        appearance: NSAppearance.Name? = nil, _ message: String
    ) {
        guard sessionHasGraphicAccess else { return }
        check(render(view, width: width, height: height,
                     appearance: appearance), message)
    }

    /// Lays `view` out at `width` and the height it asks for, without a
    /// window or a drawing, or skips where the session cannot host one.
    /// Laying out evaluates every body the view holds in its store's
    /// current state, so a state whose view traps fails here, and one that
    /// resolves to nothing has no height. What a view draws is proven by
    /// the captures that compare one state with another, and by one
    /// capture of each view nothing else draws; this is the cheap pass for
    /// every other state.
    /// The Connections view lays out, and so does the panel of each Mac it lists,
    /// as a click on that Mac docks it.
    private static func checkMacsViewLaysOut(
        _ store: RotorFSUIStore, performance: RotorFSPerformanceModel, _ message: String
    ) {
        checkLaysOut(
            RotorFSPortsView(store: store, performance: performance), width: 920, message)
        for card in store.macCards {
            checkLaysOut(
                PortsPanel(
                    title: card.displayName,
                    subtitle: PortsMacState.of(card: card).line(link: nil), close: {}
                ) {
                    RotorFSMacCard(card: card, store: store)
                },
                width: 320, "\(message), and the panel of \(card.displayName)")
        }
    }

    private static func checkLaysOut<V: View>(
        _ view: V, width: CGFloat, _ message: String
    ) {
        guard sessionHasGraphicAccess else { return }
        _ = applicationConfigured
        let hosting = NSHostingView(rootView: view.frame(width: width))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        check(size.width == width && size.height > 0, message)
    }

    /// A capture holding at least this many distinct sampled colors carries
    /// real drawing. A blank capture yields exactly one. A view drawn from
    /// one small symbol — the menu bar item and its 7 pt badge — passes a
    /// lower floor of its own, since the template glyph under it lives in
    /// the app's asset catalog and no test bundle has it.
    private static let renderedColorFloor = 8

    /// `NSWindow` needs a session the graphic subsystem serves. A plain SSH
    /// session has none, so the rendering checks report a skip there rather
    /// than failing over something the code under test does not control.
    private static var sessionHasGraphicAccess: Bool {
        var identifier = SecuritySessionId()
        var attributes = SessionAttributeBits()
        guard SessionGetInfo(
            callerSecuritySession, &identifier, &attributes)
            == errSessionSuccess else { return false }
        return attributes.contains(.sessionHasGraphicAccess)
    }

    /// The kernel sets kern.hv_vmm_present when macOS runs on a hypervisor.
    private static let runsInVirtualMachine: Bool = {
        var present: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present == 1
    }()
    private static var textChecksSkipped = false

    /// Windows need an application, and tests do not want a Dock icon.
    private static let applicationConfigured: Bool = {
        NSApplication.shared.setActivationPolicy(.accessory)
        return true
    }()

    /// Reports whether `view` resolves to structured drawing rather than a
    /// blank or uniform capture. The view is hosted in an off-screen window
    /// instead of passed to `ImageRenderer`, because `ImageRenderer` resolves
    /// these grouped forms and inset lists to a blank bitmap it still reports
    /// as an image, so through it this check could not tell a view that
    /// draws from one that draws nothing.
    private static func render<V: View>(
        _ view: V, width: CGFloat, height: CGFloat,
        within budget: TimeInterval = hangGuard,
        appearance: NSAppearance.Name? = nil
    ) -> Bool {
        capture(view, width: width, height: height, within: budget,
                appearance: appearance) != nil
    }

    /// Captures `view` once it resolves, or nil if it has not drawn within
    /// `budget`, which is the hang guard unless a check of a view that
    /// draws nothing passes a shorter one. Two captures of the same row
    /// differing in one value differ only by what that value draws, which
    /// is what makes a comparison meaningful. `inspect` is handed the
    /// hosting view as it was captured, while it is still in its window.
    private static func capture<V: View>(
        _ view: V, width: CGFloat, height: CGFloat,
        within budget: TimeInterval = hangGuard,
        appearance: NSAppearance.Name? = nil,
        colorFloor: Int = renderedColorFloor,
        inspect: (NSView) -> Void = { _ in }
    ) -> NSBitmapImageRep? {
        guard sessionHasGraphicAccess else { return nil }
        _ = applicationConfigured
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        let hosting = NSHostingView(
            rootView: view.frame(width: width, height: height))
        hosting.frame = bounds
        let window = NSWindow(
            contentRect: bounds, styleMask: [.titled],
            backing: .buffered, defer: false)
        // The appearance is the window's, so the view resolves every
        // semantic colour against it. Without one the window keeps the
        // session's.
        if let appearance {
            window.appearance = NSAppearance(named: appearance)
        }
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let deadline = Date().addingTimeInterval(budget)
        repeat {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(
                in: bounds) else { return nil }
            hosting.cacheDisplay(in: bounds, to: bitmap)
            if distinctColorCount(in: bitmap) >= colorFloor {
                inspect(hosting)
                return bitmap
            }
        } while Date() < deadline
        return nil
    }

    /// Whether two captures of the same view at the same size draw the
    /// same thing in the band `points` tall at the top. Two menus whose
    /// stores differ in one value differ only by what that value draws,
    /// so a band that matches is a band where the difference reached
    /// nothing.
    private static func capturesMatch(
        _ lhs: NSBitmapImageRep?, _ rhs: NSBitmapImageRep?,
        inTop points: CGFloat, height: CGFloat
    ) -> Bool {
        guard let lhs, let rhs, lhs.pixelsWide == rhs.pixelsWide,
              lhs.pixelsHigh == rhs.pixelsHigh else { return false }
        let scale = CGFloat(lhs.pixelsHigh) / height
        for y in 0..<min(lhs.pixelsHigh, Int(points * scale)) {
            for x in 0..<lhs.pixelsWide {
                guard let left = lhs.colorAt(x: x, y: y)?
                        .usingColorSpace(.deviceRGB),
                      let right = rhs.colorAt(x: x, y: y)?
                        .usingColorSpace(.deviceRGB) else { return false }
                // Alpha with the colour: a hosted view caches text as
                // coverage over a ground it does not paint, so two
                // different words can carry the same three channels and
                // differ in nothing but how much of each pixel they
                // cover. `distinctColorCount(in:)` keys on all four for
                // the same reason.
                guard channel(left.redComponent) ==
                        channel(right.redComponent),
                      channel(left.greenComponent) ==
                        channel(right.greenComponent),
                      channel(left.blueComponent) ==
                        channel(right.blueComponent),
                      channel(left.alphaComponent) ==
                        channel(right.alphaComponent) else { return false }
            }
        }
        return true
    }

    /// The colour at one point of a capture, in points from its top-left
    /// corner, whatever the backing scale.
    private static func color(
        of rep: NSBitmapImageRep, x: CGFloat, y: CGFloat, width: CGFloat
    ) -> NSColor {
        let scale = CGFloat(rep.pixelsWide) / width
        guard let color = rep.colorAt(x: Int(x * scale), y: Int(y * scale))?
            .usingColorSpace(.deviceRGB) else {
            fail("a capture can be sampled at \(x), \(y)")
        }
        return color
    }

    /// Whether a card's fill stands off the page under it as a grouped
    /// form's section does: the background's next level, a step lighter
    /// in dark and a step darker in light.
    private static func standsOff(
        _ card: NSColor, _ page: NSColor, appearance: NSAppearance.Name
    ) -> Bool {
        let step = luminance(card) - luminance(page)
        return appearance == .darkAqua ? step > 0.005 : step < -0.005
    }

    /// Perceived brightness, which is how a card and its ground are
    /// compared.
    private static func luminance(_ color: NSColor) -> CGFloat {
        0.2126 * color.redComponent + 0.7152 * color.greenComponent +
            0.0722 * color.blueComponent
    }

    /// Counts distinct colors across a sampled grid, stopping once the
    /// capture has proven itself.
    private static func distinctColorCount(in rep: NSBitmapImageRep) -> Int {
        var colors = Set<UInt32>()
        for y in Swift.stride(from: 0, to: rep.pixelsHigh, by: 8) {
            for x in Swift.stride(from: 0, to: rep.pixelsWide, by: 8) {
                guard let color = rep.colorAt(x: x, y: y)?
                    .usingColorSpace(.deviceRGB) else { continue }
                colors.insert(
                    channel(color.redComponent) << 24 |
                        channel(color.greenComponent) << 16 |
                        channel(color.blueComponent) << 8 |
                        channel(color.alphaComponent))
                if colors.count >= renderedColorFloor { return colors.count }
            }
        }
        return colors.count
    }

    private static func channel(_ value: CGFloat) -> UInt32 {
        UInt32(max(0, min(1, value)) * 255)
    }

    /// The checkout this file sits in, whatever directory the binary runs
    /// from.
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Every Swift file under App/, so a guard over the whole shell cannot
    /// be dodged by a file nobody remembered to list.
    private static func appSourcePaths() throws -> [String] {
        let app = repository.appendingPathComponent("App", isDirectory: true)
        guard let walker = FileManager.default.enumerator(
            at: app, includingPropertiesForKeys: nil) else {
            fail("App/ can be walked")
        }
        var paths: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            paths.append("App/" + url.path.dropFirst(app.path.count + 1))
        }
        check(paths.count >= 21, "App/ holds the shell and its UI files")
        return paths.sorted()
    }

    private static func source(_ relativePath: String) throws -> String {
        try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8)
    }

    /// The clock the performance model prunes against.
    private static func monotonicNanoseconds() -> UInt64 {
        var value = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &value) == 0 else { return 0 }
        return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }

    private static func uuid(_ value: Int) -> UUID {
        UUID(uuidString: String(
            format: "00000000-0000-0000-0000-%012d", value))!
    }

    private static func fingerprint(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else { fail(message) }
    }

    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}
