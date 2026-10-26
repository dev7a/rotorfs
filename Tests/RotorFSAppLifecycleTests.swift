import Foundation
import CoreServices

@main
@MainActor
private enum RotorFSAppLifecycleTests {
    static func main() {
        check(
            RotorFSLaunchMode.resolve(
                arguments: ["RotorFS"], launchedAsLoginItem: false) == .manual,
            "a deliberate launch is manual")
        check(
            RotorFSLaunchMode.resolve(
                arguments: ["RotorFS"], launchedAsLoginItem: true) == .login,
            "a login-item launch stays distinct from a manual launch")
        checkLoginLaunchAppleEvent()
        // The lifecycle's window rule cannot see the UI's scene ids, so it
        // spells the Map's own; both are compiled here.
        check(
            RotorFSAppWindows.managementSceneID == RotorFSSceneID.management,
            "the window rule counts the scene the Map opens as an app window")

        for command in [
            "--service-register", "--service-unregister", "--service-status",
            "--service-extension-status",
        ] {
            check(
                RotorFSLaunchMode.resolve(
                    arguments: ["RotorFS", command],
                    launchedAsLoginItem: true) == .serviceCommand(command),
                "service-only mode \(command) takes precedence over UI launch")
        }

        let loginLifecycle = RotorFSAppLifecycle()
        loginLifecycle.handleLaunch(.login)
        check(
            !loginLifecycle.consumeManagementRequest(),
            "a login launch may remain menu-only")
        check(
            !loginLifecycle.awaitsManagementWindow,
            "a login launch awaits no window, so it may become an accessory")

        let manualLifecycle = RotorFSAppLifecycle()
        manualLifecycle.handleLaunch(.manual)
        check(
            manualLifecycle.consumeManagementRequest(),
            "a manual launch requests the management window")
        // Consuming the request opens the window; it is awaited until it
        // is on screen, so the app stays regular and in front meanwhile.
        check(
            manualLifecycle.awaitsManagementWindow,
            "a manual launch awaits its window after the request is taken")
        manualLifecycle.managementWindowShown()
        check(
            !manualLifecycle.awaitsManagementWindow,
            "the window on screen meets the launch's request")
        check(
            !manualLifecycle.consumeManagementRequest(),
            "one manual launch presents one management window")
        manualLifecycle.handleReopen()
        check(
            manualLifecycle.consumeManagementRequest(),
            "opening an already-running login UI presents management")
        check(
            manualLifecycle.awaitsManagementWindow,
            "a reopen awaits its window too")
        manualLifecycle.managementWindowShown()

        let relaunchedLifecycle = RotorFSAppLifecycle()
        relaunchedLifecycle.handleLaunch(.manual)
        check(
            relaunchedLifecycle.consumeManagementRequest(),
            "a manual relaunch after quitting the UI presents management again")

        // The Map is where a trust request is answered, so a request that
        // lands with no window on screen asks for the same one a launch
        // does — even on a login launch, which shows no window of its own.
        let requestLifecycle = RotorFSAppLifecycle()
        requestLifecycle.handleLaunch(.login)
        check(
            !requestLifecycle.consumeManagementRequest(),
            "a login launch still shows no window of its own")
        requestLifecycle.handleTrustRequest()
        check(
            requestLifecycle.consumeManagementRequest(),
            "a trust request arriving with no Map open asks for the management window")
        check(
            requestLifecycle.awaitsManagementWindow,
            "a trust request awaits its window")
        requestLifecycle.managementWindowShown()
        check(
            !requestLifecycle.consumeManagementRequest(),
            "one request asks for one window")
        requestLifecycle.handleTrustRequest()
        check(
            requestLifecycle.consumeManagementRequest(),
            "a later request asks for the window again")

        checkInstallationLocation()
        checkRegistrationChanges()
        checkNotificationPreference()
        checkAppWindows()
        checkAppPresence()
        // What this suite can say about Settings' General pane is that it
        // builds with no store in the binary at all, which is the whole
        // worth of its being store-free; the binary compiling is that
        // proof. What the pane draws is captured by the off-screen hosts
        // in Tests/RotorFSUIViewTests.swift.
        print("RotorFSAppLifecycleTests passed")
    }

    /// Only the Map and Settings make RotorFS a regular app; the menu
    /// bar's own windows, and anything unnamed, never do.
    private static func checkAppWindows() {
        check(
            RotorFSAppWindows.isAppWindow(
                identifier: RotorFSAppWindows.managementSceneID),
            "the management scene's window is an app window")
        check(
            RotorFSAppWindows.isAppWindow(
                identifier:
                    "\(RotorFSAppWindows.managementSceneID)-AppWindow-1"),
            "a numbered management window is still an app window")
        check(
            RotorFSAppWindows.isAppWindow(
                identifier: RotorFSAppWindows.settingsWindowIdentifier) &&
                RotorFSAppWindows.settingsWindowIdentifier ==
                "com_apple_SwiftUI_Settings_window",
            "the SwiftUI Settings window is an app window")
        check(
            !RotorFSAppWindows.isAppWindow(identifier: nil) &&
                !RotorFSAppWindows.isAppWindow(identifier: ""),
            "an unnamed window is never an app window")
        check(
            !RotorFSAppWindows.isAppWindow(
                identifier: "menu-bar-extra") &&
                !RotorFSAppWindows.isAppWindow(
                    identifier: "com.apple.SwiftUI.MenuBarExtra") &&
                !RotorFSAppWindows.isAppWindow(
                    identifier: "NSStatusBarWindow") &&
                !RotorFSAppWindows.isAppWindow(
                    identifier: "managementless"),
            "the menu bar's panels and a merely similar name stay out")
        // The trust request sheet is raised on the RotorFS window alone,
        // whichever page it is showing, so that window is told apart from
        // Settings by the same pure rule.
        check(
            RotorFSAppWindows.isRotorFSWindow(
                identifier: RotorFSAppWindows.managementSceneID) &&
                RotorFSAppWindows.isRotorFSWindow(
                    identifier:
                        "\(RotorFSAppWindows.managementSceneID)-AppWindow-1") &&
                !RotorFSAppWindows.isRotorFSWindow(
                    identifier: RotorFSAppWindows.settingsWindowIdentifier) &&
                !RotorFSAppWindows.isRotorFSWindow(identifier: nil) &&
                !RotorFSAppWindows.isRotorFSWindow(identifier: "managementless"),
            "the RotorFS window is told apart from Settings and the panels")
    }

    /// The policy is a function of two facts, so a recompute that reads
    /// the same windows sets the same policy.
    private static func checkAppPresence() {
        check(
            RotorFSAppPresence.resolve(
                hasVisibleAppWindow: true, isAppHidden: false) == .regular,
            "a visible app window makes RotorFS a regular app")
        check(
            RotorFSAppPresence.resolve(
                hasVisibleAppWindow: false, isAppHidden: false) ==
                .accessory,
            "no visible app window leaves RotorFS in the menu bar alone")
        check(
            RotorFSAppPresence.resolve(
                hasVisibleAppWindow: true, isAppHidden: true) == .accessory,
            "hiding the app takes the Dock icon with its windows")
        check(
            RotorFSAppPresence.resolve(
                hasVisibleAppWindow: false, isAppHidden: true) == .accessory,
            "a hidden app with nothing on screen stays in the menu bar")
        check(
            RotorFSAppPresence.resolve(
                hasVisibleAppWindow: false, isAppHidden: false,
                showsMenuBarExtra: false) == .regular &&
                RotorFSAppPresence.resolve(
                    hasVisibleAppWindow: false, isAppHidden: true,
                    showsMenuBarExtra: false) == .regular,
            "with the menu bar item off the Dock icon stays, the one way back")
        check(
            RotorFSMenuBarPreference.isShown(in: UserDefaults(suiteName: "RotorFSMenuBarPreferenceTest-\(UUID())")!),
            "the menu bar item is shown until the user turns it off")
    }

    /// The Notifications preference round-trips through a `UserDefaults`
    /// suite as it does through the App Group's, and reads as enabled
    /// until Settings writes it.
    private static func checkNotificationPreference() {
        let suiteName = "com.dev7a.RotorFS.tests.\(UUID().uuidString)"
        guard let suite = UserDefaults(suiteName: suiteName) else {
            check(false, "a temporary preference suite opens")
            return
        }
        defer { suite.removePersistentDomain(forName: suiteName) }
        check(
            RotorFSNotificationPreference.isEnabled(in: suite),
            "notifications are enabled until the preference is written")
        RotorFSNotificationPreference.setEnabled(false, in: suite)
        check(
            !RotorFSNotificationPreference.isEnabled(in: suite) &&
                suite.object(
                    forKey: RotorFSNotificationPreference.key) as? Bool ==
                false,
            "turning notifications off is stored under notificationsEnabled")
        RotorFSNotificationPreference.setEnabled(true, in: suite)
        check(
            RotorFSNotificationPreference.isEnabled(in: suite),
            "turning notifications back on round-trips")
        suite.removeObject(forKey: RotorFSNotificationPreference.key)
        check(
            RotorFSNotificationPreference.isEnabled(in: suite) &&
                RotorFSNotificationPreference.isEnabled(in: nil),
            "a cleared or absent suite reads as enabled")
        check(
            RotorFSNotificationPreference.sharedDefaults(in: .main) == nil,
            "a bundle without an App Group has no shared suite")
    }

    private static func checkLoginLaunchAppleEvent() {
        let loginEvent = NSAppleEventDescriptor(
            eventClass: kCoreEventClass,
            eventID: kAEOpenApplication,
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        loginEvent.setParam(
            NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem),
            forKeyword: keyAEPropData)
        check(
            RotorFSLaunchMode.launchedAsLoginItem(in: loginEvent),
            "the login marker is decoded from the open-event property data")

        let manualEvent = NSAppleEventDescriptor(
            eventClass: kCoreEventClass,
            eventID: kAEOpenApplication,
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        check(
            !RotorFSLaunchMode.launchedAsLoginItem(in: manualEvent),
            "an open event without the login marker remains manual")
    }

    private static func checkRegistrationChanges() {
        check(
            RotorFSRegistrationChange.required(
                current: .notRegistered, enabled: true) == .register,
            "enabling an unregistered login item registers it")
        check(
            RotorFSRegistrationChange.required(
                current: .notFound, enabled: true) == .register,
            "enabling a missing registration retries registration")
        check(
            RotorFSRegistrationChange.required(
                current: .enabled, enabled: true) == .none &&
                RotorFSRegistrationChange.required(
                    current: .requiresApproval, enabled: true) == .none,
            "an existing login registration is not duplicated")
        check(
            RotorFSRegistrationChange.required(
                current: .enabled, enabled: false) == .unregister &&
                RotorFSRegistrationChange.required(
                    current: .requiresApproval, enabled: false) == .unregister,
            "disabling removes enabled or approval-pending UI registration")
        check(
            RotorFSRegistrationChange.required(
                current: .notRegistered, enabled: false) == .none,
            "disabling an absent login registration is idempotent")
        check(
            RotorFSUIStartupRegistration.isRequested(in: .enabled) &&
                RotorFSUIStartupRegistration.isRequested(
                    in: .requiresApproval) &&
                !RotorFSUIStartupRegistration.isRequested(
                    in: .notRegistered),
            "the Settings toggle reflects only the main-app login request")
    }

    private static func checkInstallationLocation() {
        let installed = URL(
            fileURLWithPath: "/Applications/RotorFS.app",
            isDirectory: true)
        let diskImage = URL(
            fileURLWithPath: "/Volumes/RotorFS/RotorFS.app",
            isDirectory: true)
        let build = URL(
            fileURLWithPath: "/private/tmp/RotorFS.app",
            isDirectory: true)
        check(
            RotorFSInstallation.isInstalledApplication(at: installed) &&
                !RotorFSInstallation.isInstalledApplication(at: diskImage) &&
                !RotorFSInstallation.isInstalledApplication(at: build),
            "service registration accepts only /Applications/RotorFS.app")

        let installedExtension = installed.appendingPathComponent(
            "Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex",
            isDirectory: true)
        let diskImageExtension = diskImage.appendingPathComponent(
            "Contents/Helpers/RotorFSAgent.app/Contents/Extensions/RotorFSFileSystem.appex",
            isDirectory: true)
        check(
            RotorFSInstallation.isPackagedFileSystemExtension(
                at: installedExtension, in: installed) &&
                !RotorFSInstallation.isPackagedFileSystemExtension(
                    at: diskImageExtension, in: installed),
            "FSKit readiness accepts only the extension in the running app")

        do {
            try RotorFSInstallation.requireInstalledApplication(at: diskImage)
            check(false, "a disk-image copy cannot enable the service")
        } catch RotorFSInstallationError.applicationNotInstalled {
            // Expected.
        } catch {
            check(false, "the installation fence returns its exact error")
        }

        // The bootstrap lookup that tells a missing Agent job: the system
        // logger is advertised in every session, and a name no job has is
        // not. This test process has no team, so the Agent's own job is
        // never called missing here.
        check(
            RotorFSServiceRegistration.isAdvertised(
                "com.apple.system.logger") == true &&
                RotorFSServiceRegistration.isAdvertised(
                    "com.dev7a.RotorFS.test.\(UUID().uuidString)") == false &&
                !RotorFSServiceRegistration.agentJobIsMissing(),
            "the lookup tells an advertised service from a name no job has")
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else { fatalError("Failed: \(message)") }
    }
}
