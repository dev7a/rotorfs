import AppKit
import ServiceManagement
import SwiftUI

/// "Show in menu bar": whether the menu bar item is there. On unless the
/// user turned it off. With it off the Dock icon stays, since it is then
/// the one way back to RotorFS with no window open.
enum RotorFSMenuBarPreference {
    static let key = "showsMenuBarExtra"

    static func isShown(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}

/// Settings' General pane: store-free, so it renders on its own. Open at
/// login is the main app's login registration; Show in menu bar is the
/// menu bar item's presence; Show notifications is the App
/// Group preference the Agent reads before it publishes any notification,
/// and `notificationAuthorization` is what macOS says about delivering
/// them at all. The Status pane beside it is this Mac's setup, which only
/// the store can answer for, so it lives with the tabs that join the two.
struct RotorFSAppSettingsView: View {
    /// What macOS answered about RotorFS notifications, as the Agent
    /// reported it in the service status — the Agent posts them, so the
    /// system authorizes its bundle and not the App's. Nil is an Agent
    /// that has not said, which is what the first reply carries.
    ///
    /// The switch stays as it is whatever the answer: it is the user's own
    /// preference, and it would apply again the moment a denial was
    /// lifted. Only the footer changes, because on its own the switch
    /// reads on over a system that has never been asked, or that delivers
    /// nothing.
    var notificationAuthorization: RotorFSNotificationAuthorization?
    /// Asking macOS is the consent its authorization alert needs: the App
    /// asks for nothing at launch, so this is one of the two places the
    /// request starts. The store holds the rule — it asks only while macOS
    /// has never been asked, and it turns the Notifications preference on
    /// with the press, since `Turn On…` means notifications on — so
    /// Settings stays store-free.
    ///
    /// Turning the switch on presses this, and so does the footer's
    /// `Turn On…` while macOS is unasked. The switch alone would not be
    /// enough: the preference is on until someone turns it off, so on a
    /// fresh install turning it on is not a press anybody makes, and
    /// nothing in Settings would ever reach macOS.
    var requestNotificationAuthorization: () -> Void = {}
    @Environment(\.scenePhase) private var scenePhase
    @State private var registrationState =
        RotorFSUIStartupRegistration.state
    @State private var notificationsEnabled =
        RotorFSNotificationPreference.isEnabled()
    @State private var autoReconnect = RotorFSAutoReconnectPreference.isEnabled()
    @State private var autoFasterLink = RotorFSAutoFasterLinkPreference.isEnabled()
    @State private var multiLink = RotorFSMultiLinkPreference.isEnabled()
    @State private var fastReads = RotorFSFastReadsPreference.isEnabled()
    @State private var smallReads = RotorFSSmallReadsPreference.isEnabled()
    @State private var folderUpdates = RotorFSFolderUpdatesPreference.isEnabled()
    @State private var removals = RotorFSRemovalsPreference.isEnabled()
    /// The login item could not be changed. The system's own description
    /// is not a sentence written for this pane, so the footer says what
    /// happened and what to do in RotorFS's words.
    @State private var loginItemFailed = false
    @AppStorage(RotorFSMenuBarPreference.key) private var showsMenuBarExtra = true
    static let loginItemFailure =
        "RotorFS couldn’t change its login item. Try again, or allow it in Login Items Settings."

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Open at login",
                    isOn: Binding(
                        get: {
                            RotorFSUIStartupRegistration.isRequested(
                                in: registrationState)
                        },
                        set: { isEnabled in
                            updateLaunchAtLogin(isEnabled)
                        }))
            } footer: {
                // The switch's own problems sit under it: the approval
                // macOS still needs, or a change that did not take.
                VStack(alignment: .leading, spacing: 6) {
                    if loginItemFailed {
                        RotorFSAttentionLine(sentence: Self.loginItemFailure)
                    } else if registrationState == .requiresApproval {
                        RotorFSReportText(sentence: RotorFSReportCode.rfs156.message)
                    } else {
                        Text("Shared folders and connections keep running even when RotorFS isn't open.")
                    }
                    if loginItemFailed || registrationState == .requiresApproval {
                        Button("Open Login Items Settings…") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle("Show in menu bar", isOn: $showsMenuBarExtra)
            } footer: {
                Text("With it off, RotorFS stays in the Dock.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle(
                    "Show notifications",
                    isOn: Binding(
                        get: { notificationsEnabled },
                        set: { isEnabled in
                            RotorFSNotificationPreference.setEnabled(isEnabled)
                            notificationsEnabled =
                                RotorFSNotificationPreference.isEnabled()
                            if isEnabled { requestNotificationAuthorization() }
                        }))
            } footer: {
                switch notificationAuthorization {
                case .denied:
                    footer(
                        Self.notificationsDeniedFooter,
                        button: "Open System Settings…",
                        action: openNotificationSettings)
                case .notDetermined:
                    footer(
                        Self.notificationsUnaskedFooter,
                        button: Self.notificationsUnaskedButton,
                        action: turnOnNotifications)
                default:
                    Text("When another Mac asks to trust this one or a connection is interrupted.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // The footer says what the switch does, when RotorFS tries, and
            // what turning it off leaves: the press. The Agent reads it at
            // every attempt, so the next one follows the switch.
            Section {
                Toggle("Reconnect folders automatically", isOn: Binding(
                    get: { autoReconnect },
                    set: { enabled in
                        RotorFSAutoReconnectPreference.setEnabled(enabled)
                        autoReconnect = RotorFSAutoReconnectPreference.isEnabled()
                    }))
            } footer: {
                Text(Self.autoReconnectFooter)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer names the cost, which is why this is a switch:
            // apps using the folder wait while RotorFS upgrades its
            // connection. The Agent reads the switch before every upgrade,
            // so the next one follows it.
            Section {
                Toggle("Upgrade connections automatically", isOn: Binding(
                    get: { autoFasterLink },
                    set: { enabled in
                        RotorFSAutoFasterLinkPreference.setEnabled(enabled)
                        autoFasterLink = RotorFSAutoFasterLinkPreference.isEnabled()
                    }))
            } footer: {
                Text(Self.autoFasterLinkFooter)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle("Use multiple Thunderbolt links", isOn: Binding(
                    get: { multiLink },
                    set: { enabled in
                        RotorFSMultiLinkPreference.setEnabled(enabled)
                        multiLink = RotorFSMultiLinkPreference.isEnabled()
                    }))
            } header: {
                Text("Advanced")
            } footer: {
                Text("When a Mac is connected by more than one Thunderbolt cable, folders from it read and write over up to four of them at once. Changes apply after you eject and connect again.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer says what the switch costs: the cores it takes,
            // and only while another Mac reads. The Agent's read lanes read
            // it as they start a read, so nothing has to connect again.
            Section {
                Toggle("Use extra processor cores for shared folders", isOn: Binding(
                    get: { fastReads },
                    set: { enabled in
                        RotorFSFastReadsPreference.setEnabled(enabled)
                        fastReads = RotorFSFastReadsPreference.isEnabled()
                    }))
            } footer: {
                Text("When another Mac reads a folder this Mac shares, RotorFS prepares the data on up to two more processor cores for each Thunderbolt link. Reads are faster; this Mac uses more CPU. Changes apply right away.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer says what the switch costs: one more core for each
            // folder an app reads in many small pieces, and only while those
            // reads stream in. The extension's volumes read it as they start a
            // run of reads, so nothing has to connect again.
            Section {
                Toggle("Use an extra processor core for small reads", isOn: Binding(
                    get: { smallReads },
                    set: { enabled in
                        RotorFSSmallReadsPreference.setEnabled(enabled)
                        smallReads = RotorFSSmallReadsPreference.isEnabled()
                    }))
            } footer: {
                Text("While an app reads many small pieces of a folder on another Mac, RotorFS keeps a processor core ready for that folder's next read. Those reads are about 10% faster; this Mac uses one more core for each folder an app reads this way. Changes apply right away.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer says what the switch fixes, where it cannot, and what
            // it costs: this Mac's checks for ten minutes after a lookup that
            // missed, the other Mac's watch for ten minutes after the last
            // check, a little work on both, and a slower first look into a
            // refreshed folder. The extension's volumes read it at a miss and
            // as they check, so nothing has to connect again.
            Section {
                Toggle("Recheck missing items from other Macs", isOn: Binding(
                    get: { folderUpdates && RotorFSFolderUpdatesPreference.isSupported },
                    set: { enabled in
                        RotorFSFolderUpdatesPreference.setEnabled(enabled)
                        folderUpdates = RotorFSFolderUpdatesPreference.isEnabled()
                    }))
                .disabled(!RotorFSFolderUpdatesPreference.isSupported)
            } footer: {
                // Below macOS 27.2 the switch is off and disabled, and the
                // footer says why before what it would do.
                Text(RotorFSFolderUpdatesPreference.isSupported
                    ? "When an app looks for an item before another Mac adds it, RotorFS finds the item within seconds, except at the top level of a shared folder. With this off, it can stay missing until you eject and connect again. Rechecking takes a little extra work on both Macs, and the first look into a refreshed folder takes a little longer. Changes apply right away."
                    : "Requires macOS 27.2 or later. When an app looks for an item before another Mac adds it, RotorFS finds the item within seconds, except at the top level of a shared folder. With this off, it can stay missing until you eject and connect again. Rechecking takes a little extra work on both Macs, and the first look into a refreshed folder takes a little longer. Changes apply right away.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer says what the switch fixes, what happens without it,
            // and what it costs: a check every 5 seconds for as long as a
            // folder from another Mac is connected, and that Mac's watch of
            // the folder for as long too. The extension's volumes read it as
            // they check and as an operation ends, so nothing has to connect
            // again.
            Section {
                Toggle("Watch for items other Macs remove", isOn: Binding(
                    get: { removals },
                    set: { enabled in
                        RotorFSRemovalsPreference.setEnabled(enabled)
                        removals = RotorFSRemovalsPreference.isEnabled()
                    }))
            } footer: {
                Text("When another Mac deletes, moves or replaces an item, RotorFS has this Mac forget it within about 5 seconds, so you can make a new item with that name, unless an app on this Mac still has the old one open. With this off, making a new folder with that name can fail until this Mac notices the old item is gone. While a folder from another Mac is connected, this Mac checks it every 5 seconds, which takes a little work on both Macs. Changes apply right away.")
                    .fixedSize(horizontal: false, vertical: true)
            }

        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear(perform: refreshSettings)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshSettings()
        }
    }

    static let autoReconnectFooter =
        "When a connection ends and the folder is still in Finder, RotorFS tries to reconnect it: within seconds, then less often for an hour, and again whenever a cable or network comes back. With this off, folders wait for you to click Reconnect. Changes apply from the next attempt."

    static let autoFasterLinkFooter =
        "When a faster way to reach a Mac comes up, such as a Thunderbolt cable, a second cable or Ethernet instead of Wi-Fi, RotorFS upgrades the connection to each folder from that Mac. Apps using a folder pause for a few seconds while RotorFS upgrades its connection. With this off, click Use Faster Link on the folder instead."

    /// Said in the footer of the switch it contradicts, so the two read
    /// as one statement: RotorFS would notify, and the system will not.
    static let notificationsDeniedFooter =
        "Notifications are turned off for RotorFS in System Settings."

    /// Said in the footer of a switch that is already on and has never
    /// reached macOS. The system alert is the step nobody has taken, so
    /// the footer states it and offers to take it; the ellipsis is the
    /// promise that the alert follows the press, as it is on This Mac's
    /// own offer, whose button this repeats word for word.
    static let notificationsUnaskedFooter =
        "macOS has not been asked to allow RotorFS notifications yet."
    static let notificationsUnaskedButton = "Turn On…"

    /// A footer with something to press: the sentence, then the button
    /// under it rather than beside it, since a `Form` footer is as wide as
    /// its section and the sentence takes the whole line.
    private func footer(
        _ sentence: String, button: String, action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RotorFSReportText(sentence: sentence)
                .fixedSize(horizontal: false, vertical: true)
            Button(button, action: action)
        }
    }

    /// The footer's `Turn On…`: the store's request, and then the switch
    /// read back from the preference the store turned on with it. The
    /// press means notifications on, and a footer pressed over a switch
    /// somebody had turned off has to move that switch too, or Settings
    /// would show off over a system that had just been allowed. The store
    /// writes the preference before it asks anything, so the read back is
    /// the value the press left. This Mac's own `Turn On…` writes the same
    /// preference from the other window, and `refreshSettings` picks that
    /// up when this one is brought forward.
    private func turnOnNotifications() {
        requestNotificationAuthorization()
        notificationsEnabled = RotorFSNotificationPreference.isEnabled()
    }

    /// The Notifications pane. The Agent is the bundle macOS lists there,
    /// so the pane is opened without naming one: deep-linking to a
    /// specific app's row is not a documented URL.
    static let notificationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")

    private func openNotificationSettings() {
        guard let url = Self.notificationSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    private func updateLaunchAtLogin(_ isEnabled: Bool) {
        loginItemFailed = false
        do {
            registrationState = try RotorFSUIStartupRegistration
                .setLaunchAtLogin(isEnabled)
        } catch {
            refreshSettings()
            loginItemFailed = true
        }
    }

    private func refreshSettings() {
        registrationState = RotorFSUIStartupRegistration.state
        autoReconnect = RotorFSAutoReconnectPreference.isEnabled()
        autoFasterLink = RotorFSAutoFasterLinkPreference.isEnabled()
        multiLink = RotorFSMultiLinkPreference.isEnabled()
        fastReads = RotorFSFastReadsPreference.isEnabled()
        smallReads = RotorFSSmallReadsPreference.isEnabled()
        folderUpdates = RotorFSFolderUpdatesPreference.isEnabled()
        removals = RotorFSRemovalsPreference.isEnabled()
        notificationsEnabled = RotorFSNotificationPreference.isEnabled()
    }
}

/// `Settings…` in the menu bar's footer, which is where macOS expects a
/// menu bar extra to keep it.
///
/// A `SettingsLink` opens nothing from there while RotorFS is not the
/// active app, and that is the ordinary state of a menu bar extra: after a
/// login launch the app has never been active, and with the Map closed
/// nothing makes it active. Asking for the Settings scene and activating
/// brings the window up key from exactly that state, and equally when a
/// RotorFS window is already in front.
///
/// The panel closes because the app comes to the foreground, exactly as it
/// does behind `Open RotorFS…` and `Share Folder…`, neither of which
/// dismisses it either.
struct RotorFSSettingsEntryPoint: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            // The order `Open RotorFS…` uses: the window is asked for,
            // then the cooperative activation raises it. Both orders were
            // measured to bring the window up key from an inactive
            // accessory app, so the one this panel already uses is kept.
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}
