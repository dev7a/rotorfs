import AppKit
import CoreServices
import FSKit
import OSLog
import SwiftUI

private let extensionBundleIdentifier =
    rotorFSFileSystemSigningIdentifier

/// What FSKit says of this app's own module. FSKit keeps its own list of the
/// modules a person turned on under File System Extensions, apart from
/// pluginkit's election, and a module off in that list mounts nothing; the
/// app's status and `--service-extension-status` read it the same way.
private enum RotorFSExtensionStatus: String {
    case enabled
    case disabled
    /// FSKit lists no RotorFS module.
    case notFound = "not-found"
    /// FSKit lists a RotorFS module, and none of them is this app's own.
    case otherCopy = "other-copy"

    init(identities: [FSModuleIdentity]) {
        let rotorFSIdentities = identities.filter {
            $0.bundleIdentifier == extensionBundleIdentifier
        }
        if let identity = rotorFSIdentities.first(where: {
            RotorFSInstallation.isPackagedFileSystemExtension(at: $0.url)
        }) {
            self = identity.isEnabled ? .enabled : .disabled
        } else {
            self = rotorFSIdentities.isEmpty ? .notFound : .otherCopy
        }
    }

    /// The reading the install scripts print. They ask the app because a
    /// tool of their own is not shown RotorFS's module by FSKit, and
    /// pluginkit's "+" is pkd's election, which FSKit does not consult.
    /// FSKit answers on a queue of its own.
    static func printCurrent() -> Never {
        let answered = DispatchSemaphore(value: 0)
        FSClient.shared.fetchInstalledExtensions { identities, error in
            if let error {
                fputs("RotorFS: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            print(Self(identities: identities ?? []).rawValue)
            answered.signal()
        }
        guard answered.wait(timeout: .now() + 10) == .success else {
            fputs("RotorFS: FSKit did not answer\n", stderr)
            exit(1)
        }
        exit(0)
    }
}

@MainActor
private final class RotorFSHostDelegate: NSObject, NSApplicationDelegate {
    let store = RotorFSUIStore()
    /// One performance model for the window and the menu bar. Its poller
    /// lives as long as the app and samples at one second only while a
    /// surface observes it and something is connected.
    let performance = RotorFSPerformanceModel()
    let lifecycle = RotorFSAppLifecycle()
    private var statusMonitor: Task<Void, Never>?
    private var performanceMonitor: Task<Void, Never>?
    private var serviceApprovalMonitor: Task<Void, Never>?
    private var extensionStateMonitor: Task<Void, Never>?
    private var extensionQueryInFlight = false
    private var windowObservers: [any NSObjectProtocol] = []
    /// The policy the app is in. Every recompute compares against it so a
    /// burst of window notifications calls `setActivationPolicy` once.
    private var presence = RotorFSAppPresence.accessory
    /// Whether one of RotorFS's own windows is open, as of the last pass
    /// made while the app was not hidden (RotorFSAppPresence.hasOpenWindow).
    private var hasOpenAppWindow = false
    private var pendingServiceActivationSheetID: UUID?
    /// Launch has run its checks and set the app up. A folder dropped on
    /// the Dock icon of a RotorFS that is not running arrives before
    /// that, so it waits here until then.
    private var hasFinishedLaunching = false
    private var foldersDroppedBeforeLaunch: [URL] = []
    /// RotorFS is quitting because it may not run where it is: no notice
    /// about sharing belongs on the way out.
    private var isRefusingToRun = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard checkInstallationLocation() else { return }
        defer {
            hasFinishedLaunching = true
            if !foldersDroppedBeforeLaunch.isEmpty {
                let urls = foldersDroppedBeforeLaunch
                foldersDroppedBeforeLaunch = []
                shareDroppedFolder(urls)
            }
        }
        // Read now, before an update can replace the app: a copy replaced
        // while it runs knows only by comparing the code it launched with
        // what stands at its place later.
        store.applicationWasReplaced = RotorFSUIStore.applicationReplacementCheck(
            running: try? RotorFSCodeSigning.runningCodeIdentity(),
            bundleURL: Bundle.main.bundleURL)
        NSApplication.shared.servicesProvider = self
        let launchedAsLoginItem = RotorFSLaunchMode.launchedAsLoginItem(
            in: NSAppleEventManager.shared().currentAppleEvent)
        let launchMode = RotorFSLaunchMode.resolve(
            arguments: CommandLine.arguments,
            launchedAsLoginItem: launchedAsLoginItem)
        // A launch the user asked for opens the window, so the app stays the
        // regular app its Info.plist declares (no LSUIElement: macOS never
        // activates an agent-style app at launch, and with the key set the
        // window opens behind Finder), and the launch activation brings the
        // window up in front. A login-item launch shows no window, so it
        // becomes an accessory here, before any window could appear.
        presence = launchMode == .manual || !RotorFSMenuBarPreference.isShown()
            ? .regular : .accessory
        NSApplication.shared.setActivationPolicy(
            presence == .regular ? .regular : .accessory)
        observeAppWindows()
        // A trust request that lands with no window on screen asks for
        // one. The decision sheet is the window's, and this is the request
        // a launch and a Dock click already make, so the window opens and
        // the app activates exactly as it does for them.
        store.requestWindow = { [lifecycle] in
            lifecycle.handleTrustRequest()
        }
        lifecycle.handleLaunch(launchMode)

        statusMonitor?.cancel()
        let store = store
        statusMonitor = Task { @MainActor [weak store] in
            await store?.monitor()
        }
        performanceMonitor?.cancel()
        let performance = performance
        performanceMonitor = Task { @MainActor [weak performance] in
            await performance?.monitor { seconds in
                try RotorFSServiceClient().performance(historySeconds: seconds)
            }
        }
        guard checkServiceRegistration() else { return }
        checkExtensionRegistration()
    }

    /// Finder sends URL objects with the user's temporary file access. Keep
    /// that authority intact: the store hands it to the Agent as a bookmark,
    /// then shows the normal confirmation before creating any share.
    @objc func shareFolderService(
        _ pasteboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        var transferredSelection = false
        defer {
            if !transferredSelection {
                for url in urls { url.stopAccessingSecurityScopedResource() }
            }
        }
        guard urls.count == 1, let url = urls.first, url.isFileURL else {
            error.pointee = String(localized:
                "Select one folder in Finder to share with RotorFS.") as NSString
            return
        }
        guard store.beginShareFolder(from: url) else {
            error.pointee = String(localized:
                "Finish or cancel the open RotorFS dialog, then try again.") as NSString
            // Bring that dialog forward: Finder may not show the error,
            // and the window is where the dialog to finish is — unless the
            // dialog is the Agent's folder chooser, which is already in
            // front: the window request activates RotorFS, and that would
            // cancel the yield the chooser was given and cover it.
            if !store.isChoosingShareFolder {
                lifecycle.handleReopen()
                NSApp.activate()
            }
            return
        }
        transferredSelection = true
        pendingServiceActivationSheetID = store.shareFolderSheet?.id
        lifecycle.handleReopen()
        NSApp.activate()
    }

    private func checkInstallationLocation() -> Bool {
        guard RotorFSInstallation.isInstalledApplication() else {
            RotorFSLog.host.error(
                "RotorFS refused to start outside \(rotorFSInstalledApplicationPath, privacy: .private)")
            NSApplication.shared.setActivationPolicy(.regular)
            NSApp.activate()
            let alert = NSAlert()
            alert.alertStyle = .warning
            // The title says what is wrong; the text says what to do, and
            // names the disk image only when that is where RotorFS runs.
            alert.messageText = "RotorFS isn’t in the Applications folder."
            alert.informativeText = Bundle.main.bundlePath.hasPrefix("/Volumes/")
                ? "Quit RotorFS, move it to \(rotorFSInstalledApplicationPath), eject the disk image, and open the installed copy."
                : "Quit RotorFS, move it to \(rotorFSInstalledApplicationPath), and open the installed copy."
            alert.informativeText = RotorFSReportCode.display(alert.informativeText)
            let copy = NSHostingView(rootView: RotorFSReportCopyButton(
                sentence: alert.informativeText,
                mac: Host.current().localizedName ?? "This Mac", route: .notConnected))
            copy.frame.size = NSSize(width: 140, height: 28)
            alert.accessoryView = copy
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            isRefusingToRun = true
            NSApplication.shared.terminate(nil)
            return false
        }
        return true
    }

    /// The Dock icon and the main menu follow the app's own windows: the
    /// RotorFS window or Settings open makes RotorFS a regular app, and
    /// closing the last one puts it back in the menu bar alone. A window
    /// in the Dock and the windows of a hidden app are still open
    /// (RotorFSAppPresence).
    ///
    /// Which window it is, and what opened it, make no difference: the menu
    /// bar's `Settings…` asks for the Settings scene and activates the app,
    /// and the window that appears is an app window here, so the Dock icon
    /// and the main menu come up with it exactly as they do behind
    /// `Open RotorFS`.
    private func observeAppWindows() {
        let center = NotificationCenter.default
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            // A window ordered on screen while the app is not frontmost
            // never becomes key or main, and `NSApp.activate()` is a
            // request the system may refuse; `didUpdate` is the one
            // notification that fires when the window merely appears, so
            // the policy follows what is on screen either way.
            NSWindow.didUpdateNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            // Hide (Cmd-H) orders a window off screen without closing or
            // miniaturising it, and there is no public `didOrderOffScreen`
            // notification: the symbol is exported but declared in no
            // header, so using it would be SPI. Occlusion is the public
            // signal that does fire when a window is ordered out or back
            // in. It also fires when another window merely covers this
            // one, which leaves `isVisible` true, so it only ever asks for
            // a recompute that reads the same answer.
            NSWindow.didChangeOcclusionStateNotification,
            // A hidden app is hidden as a whole, and its own two
            // notifications are the exact transitions; an unhide also
            // arrives as `didBecomeKey` / `didUpdate`, and the recompute
            // is idempotent either way.
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            // "Show in menu bar" turned off keeps the Dock icon; the
            // recompute reads the preference.
            UserDefaults.didChangeNotification,
            // A scene's root view tagged its window, which can happen after
            // the window is already on screen.
            RotorFSAppWindows.didTagWindow,
        ] {
            windowObservers.append(center.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                // `willClose` arrives while the closing window is still
                // visible in `NSApp.windows`, and a scene tears down after
                // its window; every recompute waits for the next
                // main-actor turn so it reads the settled list.
                Task { @MainActor in self?.updatePresence() }
            })
        }
    }

    /// Idempotent: the policy is set only when it actually changes, so the
    /// several notifications one window open sends cost one call.
    private func updatePresence() {
        hasOpenAppWindow = RotorFSAppPresence.hasOpenWindow(
            previous: hasOpenAppWindow,
            onScreenOrMiniaturized: NSApp.windows.contains { window in
                (window.isVisible || window.isMiniaturized) &&
                    RotorFSAppWindows.kind(of: window) != nil
            },
            isAppHidden: NSApp.isHidden)
        // The RotorFS window, which the store's trust request sheet is
        // presented on and which a scene's `onAppear` cannot answer for: a
        // miniaturised window and a hidden app both leave the view in the
        // hierarchy, and this delegate already recomputes on exactly those
        // transitions.
        let hasVisibleRotorFSWindow = NSApp.windows.contains { window in
            window.isVisible && !window.isMiniaturized &&
                RotorFSAppWindows.kind(of: window) == .management
        }
        // A window a launch, a reopen or a trust request asked for counts
        // as on screen until it is: a recompute before SwiftUI orders it in
        // must not make RotorFS an accessory, which gives the front away
        // and leaves the window behind (RotorFSAppLifecycle).
        if hasVisibleRotorFSWindow {
            lifecycle.managementWindowShown()
        }
        let resolved = RotorFSAppPresence.resolve(
            hasOpenAppWindow: hasOpenAppWindow || lifecycle.awaitsManagementWindow,
            showsMenuBarExtra: RotorFSMenuBarPreference.isShown())
        // A cold Services launch can request activation before SwiftUI
        // creates the window. Retry once after it appears, including when
        // launch already established the regular activation policy.
        defer {
            activatePendingServiceWindow(isVisible: hasVisibleRotorFSWindow)
        }
        // Every pass, not only a change: the window a reopen asks for can be
        // tagged after the policy has already turned regular.
        defer {
            if presence == .regular { RotorFSAppWindows.allowFullScreen() }
        }
        // Told before the policy's own early return: Settings on screen
        // holds the policy at `.regular` while the window opens and closes
        // behind it, and the store has to hear both.
        store.windowVisibilityChanged(
            to: hasVisibleRotorFSWindow && !NSApp.isHidden)
        guard resolved != presence else { return }
        presence = resolved
        switch resolved {
        case .regular:
            NSApp.setActivationPolicy(.regular)
            // Never while the Agent's folder dialog is coming up: the
            // store has already yielded activation to the Agent, and
            // activating cancels a pending yield, which would open the
            // dialog behind this app.
            if !store.isChoosingShareFolder {
                NSApp.activate()
            }
        case .accessory:
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func activatePendingServiceWindow(isVisible: Bool) {
        guard let sheetID = pendingServiceActivationSheetID else { return }
        guard store.shareFolderSheet?.id == sheetID, !NSApp.isHidden else {
            pendingServiceActivationSheetID = nil
            return
        }
        guard isVisible else { return }
        pendingServiceActivationSheetID = nil
        // Do not take focus back if the user has moved to another app.
        // Finder is the only declared source of this Service.
        guard !NSApp.isActive, !store.isChoosingShareFolder,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier ==
                "com.apple.finder" else { return }
        NSApp.activate()
    }

    /// The first Quit with a folder still shared or open says that it
    /// stays so, once (`RotorFSQuitNotice`). Every other Quit quits.
    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        // RotorFS's own Quit — the menu's, ⌘Q, the panel's — calls
        // terminate directly, with no Apple event in hand. A quit that
        // arrives as an event was asked for by something else.
        let isQuitFromRotorFS =
            NSAppleEventManager.shared().currentAppleEvent == nil
        let snapshot = store.snapshot
        guard !isRefusingToRun, RotorFSQuitNotice.isDue(
            hasSharingToContinue:
                snapshot.shares.contains(where: \.switchIsOn) ||
                snapshot.hasLiveConnection,
            isQuitFromRotorFS: isQuitFromRotorFS) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = RotorFSQuitNotice.title
        alert.informativeText = RotorFSQuitNotice.message
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        // Quit from the panel with no window open leaves RotorFS behind
        // whatever app is in front; the alert has to come forward to be
        // answered.
        NSApp.activate()
        let reply = alert.runModal()
        // Said once it has been answered, not before: an alert nobody
        // saw has told nobody.
        RotorFSQuitNotice.markShown()
        return reply == .alertFirstButtonReturn
            ? .terminateNow : .terminateCancel
    }

    /// A folder dropped on the Dock icon: the same Share a Folder a folder
    /// dropped on the window starts, in the window, which comes forward to
    /// show it. One folder, as from Finder's Services menu.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard hasFinishedLaunching else {
            foldersDroppedBeforeLaunch += urls
            return
        }
        shareDroppedFolder(urls)
    }

    private func shareDroppedFolder(_ urls: [URL]) {
        var transferred = false
        defer {
            if !transferred {
                for url in urls { url.stopAccessingSecurityScopedResource() }
            }
        }
        guard urls.count == 1, let url = urls.first,
              RotorFSFolderDrop.isFolder(url) else { return }
        if store.beginShareFolder(from: url) {
            transferred = true
            pendingServiceActivationSheetID = store.shareFolderSheet?.id
        }
        // Forward either way: with a dialog already open the window is
        // where the dialog to finish is, as it is for Finder's service.
        if !store.isChoosingShareFolder {
            lifecycle.handleReopen()
            NSApp.activate()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = notification
        pendingServiceActivationSheetID = nil
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
        statusMonitor?.cancel()
        performanceMonitor?.cancel()
        serviceApprovalMonitor?.cancel()
        extensionStateMonitor?.cancel()
        store.cancelActiveOperationsForTermination()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        _ = sender
        _ = flag
        lifecycle.handleReopen()
        return false
    }

    private func checkServiceRegistration() -> Bool {
        do {
            let state = try RotorFSServiceRegistration.register()
            switch state {
            case .enabled:
                RotorFSLog.host.notice("Per-user service agent is enabled")
                return true
            case .requiresApproval:
                RotorFSLog.host.notice(
                    "Login Items approval is required for the per-user service")
                monitorServiceApproval()
            case .notRegistered, .notFound:
                RotorFSLog.host.error(
                    "The bundled per-user service could not be registered (\(state.rawValue, privacy: .public))")
                monitorServiceAnswer()
            }
        } catch {
            RotorFSLog.host.error(
                "Per-user service registration failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
            monitorServiceAnswer()
        }
        return false
    }

    /// Registration failed here, but the service can still answer: the
    /// store registers the job again when it repairs a replaced copy.
    /// Finder integration is asked about once it does, so its item never
    /// stays on Checking… beside a service that runs.
    private func monitorServiceAnswer() {
        serviceApprovalMonitor?.cancel()
        serviceApprovalMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                if self.store.snapshot.serviceAvailable {
                    self.checkExtensionRegistration()
                    return
                }
            }
        }
    }

    private func monitorServiceApproval() {
        serviceApprovalMonitor?.cancel()
        serviceApprovalMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                guard let self else { return }
                switch RotorFSServiceRegistration.state {
                case .requiresApproval:
                    continue
                case .enabled:
                    RotorFSLog.host.notice(
                        "Per-user service approval detected; continuing setup")
                    guard self.checkServiceRegistration() else { return }
                    self.checkExtensionRegistration()
                    return
                case .notRegistered, .notFound:
                    RotorFSLog.host.error(
                        "Per-user service became unavailable while awaiting approval")
                    self.monitorServiceAnswer()
                    return
                }
            }
        }
    }

    private func checkExtensionRegistration() {
        monitorExtensionState()
        guard !extensionQueryInFlight else { return }
        extensionQueryInFlight = true
        FSClient.shared.fetchInstalledExtensions { identities, error in
            Task { @MainActor in
                self.extensionQueryInFlight = false
                if let error {
                    self.store.setFileSystemExtensionState(
                        .unavailable(error.localizedDescription))
                    RotorFSLog.host.error("FSKit extension query failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code, privacy: .public) \(error.localizedDescription, privacy: .private)")
                    return
                }
                switch RotorFSExtensionStatus(identities: identities ?? []) {
                case .enabled:
                    let wasEnabled =
                        self.store.snapshot.fileSystemExtension == .enabled
                    self.store.setFileSystemExtensionState(.enabled)
                    if !wasEnabled {
                        RotorFSLog.host.notice("FSKit extension is enabled")
                    }
                case .disabled, .notFound:
                    self.noteApprovalRequired()
                case .otherCopy:
                    // What FSKit has found is another copy of RotorFS
                    // somewhere on this Mac — an older build, or one
                    // outside Applications — and the way out is to take
                    // that copy away, which is what the text names. A
                    // mounted disk image is not named: macOS does not
                    // register the extension of a copy on one.
                    self.store.setFileSystemExtensionState(.unavailable(
                        "macOS registered a different copy of RotorFS on this Mac. Remove the other copies — an old build, or one outside Applications — then retry."))
                    RotorFSLog.host.error(
                        "FSKit registered a RotorFS extension outside the installed app")
                }
            }
        }
    }

    /// The check runs every two seconds; the line is written once per
    /// transition into the approval-required state.
    private func noteApprovalRequired() {
        let wasRequired =
            store.snapshot.fileSystemExtension == .requiresApproval
        store.setFileSystemExtensionState(.requiresApproval)
        if !wasRequired {
            RotorFSLog.host.notice(
                "File System Extensions approval is required")
        }
    }

    private func monitorExtensionState() {
        guard extensionStateMonitor == nil else { return }
        extensionStateMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                self.checkExtensionRegistration()
            }
        }
    }
}

@main
private struct RotorFSHost: App {
    @NSApplicationDelegateAdaptor(RotorFSHostDelegate.self)
    private var appDelegate

    init() {
        if case .serviceCommand(let command) = RotorFSLaunchMode.resolve(
            arguments: CommandLine.arguments,
            launchedAsLoginItem: false) {
            Self.runServiceCommand(command)
            exit(0)
        }
    }

    /// "Show in menu bar" in Settings, and the menu bar's own removal: the
    /// label stays alive while the item is out, so the window a launch or a
    /// trust request asks for still opens.
    @AppStorage(RotorFSMenuBarPreference.key) private var showsMenuBarExtra = true

    var body: some Scene {
        MenuBarExtra(isInserted: $showsMenuBarExtra) {
            RotorFSMenuBarView(
                store: appDelegate.store,
                performance: appDelegate.performance)
        } label: {
            RotorFSMenuBarLabel(
                store: appDelegate.store,
                lifecycle: appDelegate.lifecycle)
        }
        .menuBarExtraStyle(.window)

        Settings {
            RotorFSSettingsContent(store: appDelegate.store)
                .background { RotorFSWindowTag(kind: .settings) }
        }

        // The scene keeps RotorFS as its own name: that is what its item
        // in the Window menu is called (`RotorFSOpenWindowCommand`) and
        // what `openWindow(id:)` targets, while the window's own title
        // is the view the toolbar's switcher has selected. Nothing keys off
        // the title — every window rule reads the tag the root view puts
        // on its window — so the activation sweep and the visibility
        // signal survive a title that follows the selection.
        Window("RotorFS", id: RotorFSSceneID.management) {
            RotorFSWindowView(
                store: appDelegate.store,
                performance: appDelegate.performance)
                .background { RotorFSWindowTag(kind: .management) }
        }
        // The 920 pt the Connections view's sidebar and stage take, and 640 pt of
        // page under the 52 pt toolbar.
        .defaultSize(width: 920, height: 692)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)
        // The app's main window, which goes full screen and into a
        // full-screen tile. Without the role, SwiftUI makes a window the
        // menu bar label opens a full-screen auxiliary, with a Zoom button.
        .windowManagerRole(.principal)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About RotorFS") {
                    let buildIdentifier = RotorFSServiceBuildIdentity.current()
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.alignment = .center
                    let credits = NSAttributedString(
                        string: String(localized: "Build identifier\n\(buildIdentifier)")
                            + "\n\n" + RotorFSTrademarkNotice.text,
                        attributes: [
                            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: paragraph,
                        ])
                    // AppKit supplies the version/build from the bundle and
                    // displays the source identifier in its selectable info area.
                    NSApplication.shared.orderFrontStandardAboutPanel(
                        options: [.credits: credits])
                }
            }
            CommandGroup(after: .newItem) {
                RotorFSShareFolderCommand(store: appDelegate.store)
            }
            // Folder and Mac: the rows' and the cards' own verbs, for
            // whatever a click in the Connections view last selected.
            CommandMenu("Folder") {
                RotorFSMapCommands(
                    store: appDelegate.store,
                    groups: RotorFSMapCommand.folderMenu)
            }
            CommandMenu("Mac") {
                RotorFSMapCommands(
                    store: appDelegate.store,
                    groups: RotorFSMapCommand.macMenu)
            }
            // View: the two pages, ahead of Enter Full Screen. The window
            // has no sidebar, so there is no Show Sidebar to list; the
            // group is placed before the sidebar's rather than in its
            // place, because that placement is also where the system puts
            // Enter Full Screen.
            CommandGroup(before: .sidebar) {
                RotorFSPageCommands()
            }
            // Window: the RotorFS window by name. SwiftUI lists no item
            // for this scene, so with the window closed and the menu bar
            // item off, Share Folder… was the only command that brought
            // the window back.
            CommandGroup(before: .windowList) {
                RotorFSOpenWindowCommand()
            }
            // Help: RotorFS has no help book, so the default "RotorFS
            // Help" item would only say help is unavailable. The guide is
            // on the website, and these items open it in the browser.
            CommandGroup(replacing: .help) {
                RotorFSHelpCommands()
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit RotorFS") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
    }

    private static func runServiceCommand(_ command: String) {
        if command == "--service-extension-status" {
            RotorFSExtensionStatus.printCurrent()
        }
        do {
            let state: RotorFSServiceRegistrationState
            switch command {
            case "--service-register":
                state = try RotorFSServiceRegistration.register()
                if state == .enabled {
                    try RotorFSServiceRegistration.verifyRunningAgent()
                }
            case "--service-unregister":
                state = try RotorFSServiceRegistration.unregister()
            case "--service-status":
                state = RotorFSServiceRegistration.state
            default:
                fputs("RotorFS: unknown service command\n", stderr)
                exit(2)
            }
            print(state.rawValue)
            if state == .requiresApproval { exit(3) }
            if state == .notFound { exit(4) }
        } catch {
            fputs("RotorFS: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

}

/// Share Folder… (Cmd-N): the window first, since it hosts the sheet, then
/// the store's share flow.
private struct RotorFSShareFolderCommand: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: RotorFSUIStore

    var body: some View {
        Button("Share Folder…") {
            // The window first: the folder dialog yields activation from
            // the active app, and activating afterwards would cancel that
            // yield.
            openWindow(id: RotorFSSceneID.management)
            NSApp.activate()
            store.beginShareFolder()
        }
        .keyboardShortcut("n", modifiers: .command)
        .disabled(!store.canBeginShareFolder)
    }
}

/// Window › RotorFS (Cmd-0): opens the RotorFS window, or brings it to the
/// front, whichever page it is on.
private struct RotorFSOpenWindowCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("RotorFS") {
            openWindow(id: RotorFSSceneID.management)
            NSApp.activate()
        }
        .keyboardShortcut("0", modifiers: .command)
        Divider()
    }
}

/// Where the Help menu's items go. The website's address is written once
/// for the site, as `SITE_URL` in `site/build.py`; these are the two pages
/// under it that the app opens.
enum RotorFSHelpLink {
    static let guide = "https://dev7a.github.io/rotorfs/guide/"
    static let troubleshooting =
        "https://dev7a.github.io/rotorfs/troubleshooting/"
}

/// Help › RotorFS Help (Cmd-?) and Troubleshooting, each a page of the
/// website opened in the default browser.
private struct RotorFSHelpCommands: View {
    var body: some View {
        Button("RotorFS Help") { open(RotorFSHelpLink.guide) }
            .keyboardShortcut("?", modifiers: .command)
        Button("Troubleshooting") { open(RotorFSHelpLink.troubleshooting) }
    }

    private func open(_ address: String) {
        guard let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct RotorFSMenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: RotorFSUIStore
    @Bindable var lifecycle: RotorFSAppLifecycle

    var body: some View {
        // The glyph and its badge belong to the menu bar's own file, with
        // the menu they open; what the scene adds is the window a launch
        // asked for.
        RotorFSMenuBarIcon(store: store)
            .task(id: lifecycle.managementRequestGeneration) {
                guard lifecycle.consumeManagementRequest() else { return }
                openWindow(id: RotorFSSceneID.management)
                NSApp.activate()
            }
    }
}
