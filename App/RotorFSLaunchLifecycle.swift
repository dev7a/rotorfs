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

/// RotorFS is a regular app — Dock icon, Command-Tab entry and main menu —
/// while one of its own windows is open, or asked for and not yet shown
/// (RotorFSAppLifecycle.awaitsManagementWindow), and lives in the menu bar
/// alone the rest of the time.
///
/// Quitting RotorFS stops none of what it set up: the background service
/// keeps this Mac's folders shared and other Macs' folders open, which is
/// the point of it and not what Quit means anywhere else. So the first
/// Quit with something still running says so, once, and offers a way back.
/// It is never said again: a second time it would be a hurdle.
enum RotorFSQuitNotice {
    static let key = "RotorFSQuitNoticeShown"
    static let title = "Shared folders stay on after you quit RotorFS."
    static let message =
        "RotorFS’s background service keeps sharing the folders on this Mac and keeps folders from other computers open. To stop sharing a folder, turn off its switch. To close a folder from another Mac, eject it in Finder."

    /// Whether this Quit is the one that says it: something is shared or
    /// open, nobody has been told yet, and the Quit came from RotorFS's own
    /// menu, its ⌘Q or its panel. A quit another process asks for — macOS
    /// logging out or restarting, the Dock, a script — is never held up:
    /// there may be nobody at the screen to answer, and an installer that
    /// asks RotorFS to quit would wait on an alert and spend the notice.
    static func isDue(
        hasSharingToContinue: Bool, isQuitFromRotorFS: Bool,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        hasSharingToContinue && isQuitFromRotorFS &&
            !defaults.bool(forKey: key)
    }

    static func markShown(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: key)
    }
}

/// Open is not the same as on screen. A window in the Dock is open, and so
/// is every window of a hidden app: Minimize and Hide are undone from the
/// Dock and the app switcher, so both have to leave RotorFS there. Only
/// closing its last window sends it back to the menu bar.
enum RotorFSAppPresence: Equatable {
    case regular
    case accessory

    /// With the menu bar item turned off the Dock icon is the one way back
    /// to RotorFS, so the app stays regular whatever is open.
    static func resolve(
        hasOpenAppWindow: Bool, showsMenuBarExtra: Bool = true
    ) -> RotorFSAppPresence {
        guard showsMenuBarExtra else { return .regular }
        return hasOpenAppWindow ? .regular : .accessory
    }

    /// Whether an app window is open, from what AppKit reports now and
    /// what was true before. Hiding the app (Cmd-H) orders every window
    /// off screen without closing it, and AppKit then reports each one as
    /// neither visible nor miniaturised, exactly as it reports a closed
    /// window. So while the app is hidden the last answer stands: nothing
    /// can be closed or opened by hand in a hidden app.
    static func hasOpenWindow(
        previous: Bool, onScreenOrMiniaturized: Bool, isAppHidden: Bool
    ) -> Bool {
        isAppHidden ? previous : onScreenOrMiniaturized
    }
}
