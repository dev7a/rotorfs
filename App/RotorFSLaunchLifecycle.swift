import Foundation
import CoreServices
import Observation

enum RotorFSLaunchMode: Equatable {
    case manual
    case login
    case serviceCommand(String)

    static func resolve(
        arguments: [String], launchedAsLoginItem: Bool
    ) -> RotorFSLaunchMode {
        if let command = arguments.dropFirst().first,
           command.hasPrefix("--service-") {
            return .serviceCommand(command)
        }
        return launchedAsLoginItem ? .login : .manual
    }

    static func launchedAsLoginItem(
        in event: NSAppleEventDescriptor?
    ) -> Bool {
        event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue ==
                keyAELaunchedAsLogInItem
    }
}

@MainActor
@Observable
final class RotorFSAppLifecycle {
    private(set) var managementRequestGeneration = 0
    private var consumedManagementRequestGeneration = 0
    /// A window request the window on screen has not met yet. The app
    /// stays a regular app meanwhile: a policy recompute that runs before
    /// SwiftUI orders the window in would otherwise make it an accessory,
    /// which hands the front to the app that was there before, and the
    /// window then opens behind it, since a later `NSApp.activate()` is a
    /// request the system refuses once another app is in front.
    private(set) var awaitsManagementWindow = false

    func handleLaunch(_ mode: RotorFSLaunchMode) {
        guard mode == .manual else { return }
        requestManagementWindow()
    }

    func handleReopen() {
        requestManagementWindow()
    }

    /// A trust request arrived with no window on screen. The sheet that
    /// answers a request is the window's, so it is asked for the same
    /// way a launch and a Dock click ask for it; that each request asks
    /// once per launch is the store's rule.
    func handleTrustRequest() {
        requestManagementWindow()
    }

    func consumeManagementRequest() -> Bool {
        guard managementRequestGeneration >
                consumedManagementRequestGeneration else {
            return false
        }
        consumedManagementRequestGeneration = managementRequestGeneration
        return true
    }

    /// The RotorFS window is on screen, which meets every request so far.
    func managementWindowShown() {
        awaitsManagementWindow = false
    }

    private func requestManagementWindow() {
        managementRequestGeneration += 1
        awaitsManagementWindow = true
    }
}

/// RotorFS is a regular app — Dock icon and main menu — exactly while one
/// of its own windows is on screen or asked for and not yet shown
/// (RotorFSAppLifecycle.awaitsManagementWindow), and lives in the menu bar
/// alone the rest of the time.
///
/// Hiding the app (Cmd-H) orders every window off screen without closing
/// or miniaturising it; AppKit then reports those windows as not visible,
/// so the window count alone already answers. `isAppHidden` is defence in
/// depth for a window that refuses to hide (`canHide == false`), which
/// RotorFS has none of today: such a window would still take the Dock icon
/// away with the rest of the app.
enum RotorFSAppPresence: Equatable {
    case regular
    case accessory

    /// With the menu bar item turned off the Dock icon is the one way back
    /// to RotorFS, so the app stays regular whatever is on screen.
    static func resolve(
        hasVisibleAppWindow: Bool, isAppHidden: Bool,
        showsMenuBarExtra: Bool = true
    ) -> RotorFSAppPresence {
        guard showsMenuBarExtra else { return .regular }
        return hasVisibleAppWindow && !isAppHidden ? .regular : .accessory
    }
}
