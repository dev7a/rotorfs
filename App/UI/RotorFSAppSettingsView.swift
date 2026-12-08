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

/// Settings' three panes of switches: store-free, so each renders on its
/// own. General is the app itself — Open at login is the main app's login
/// registration, Show in menu bar is the menu bar item's presence, Show
/// notifications is the App Group preference the Agent reads before it
/// publishes any notification, and `notificationAuthorization` is what
/// macOS says about delivering them at all. Connections is how folders
/// reconnect and which links they use. Advanced is the switches that trade
/// processor time or background work for speed or freshness, which most
/// people never open.
/// The Status pane beside them is this Mac's setup, which only the store
/// can answer for, so it lives with the tabs that join them.
///
/// Every switch that costs something says what in a line or two under it,
/// and no more: ten switches under paragraphs of up to ninety words each
/// were one pane taller than a MacBook's screen.
struct RotorFSAppSettingsView: View {
    enum Pane: String, Sendable {
        case general
        case connections
        case advanced
    }

    /// Which of the three panes this is.
    var pane = Pane.general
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
    @State private var networkPresence = RotorFSNetworkPresencePreference.isEnabled()
    /// This Mac's Thunderbolt ports, read when the pane appears and when
    /// RotorFS becomes active again, and the ones turned off for RotorFS.
    var readThunderboltPorts: () -> [RotorFSThunderboltPort] = {
        RotorFSThunderboltPorts.read() ?? []
    }
    @State private var readPorts: [RotorFSThunderboltPort]?
    private var thunderboltPorts: [RotorFSThunderboltPort] {
        readPorts ?? readThunderboltPorts()
    }
    @State private var portsOff = RotorFSPortPreference.receptaclesOff()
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
            switch pane {
            case .general:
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
                        RotorFSReportText(
                            sentence: RotorFSReportCode.rfs156.message,
                            showsCode: false)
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
                    Text("When another Mac asks to pair with this one or a connection is interrupted.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            case .connections:
            // The footer says what the switch does and what turning it off
            // leaves: the press. The Agent reads it at every attempt, so
            // the next one follows the switch.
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
            } footer: {
                Text(Self.multiLinkFooter)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // One switch a Thunderbolt port, named by where the port is on
            // this Mac. The footer says what a port that is off still does,
            // and that the other Mac has a say: the two things a person
            // would otherwise find out by surprise. The Agent reads the
            // switches at its next poll, so nothing has to connect again.
            let ports = thunderboltPorts
            if !ports.isEmpty {
                Section {
                    ForEach(ports) { port in
                        Toggle(isOn: Binding(
                            get: { !portsOff.contains(port.receptacle) },
                            set: { allowed in
                                RotorFSPortPreference.setAllowed(
                                    allowed, receptacle: port.receptacle)
                                portsOff = RotorFSPortPreference.receptaclesOff()
                            })) {
                            // One line a port: the pane has to fit a
                            // notebook's three under the other switches.
                            HStack(spacing: 8) {
                                Text(RotorFSThunderboltPorts.name(of: port))
                                if port.isLinked {
                                    Text(Self.portLinked)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(Self.portsHeader)
                } footer: {
                    Text(Self.portsFooter)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            case .advanced:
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
                Text(Self.fastReadsFooter)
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
                Text(Self.smallReadsFooter)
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
                    ? Self.folderUpdatesFooter
                    : "Requires macOS 27.2 or later. \(Self.folderUpdatesFooter)")
                    .fixedSize(horizontal: false, vertical: true)
            }

            // The footer says what the switch shows and what it costs: a
            // look once a minute for each paired Mac that is not online,
            // which a sleeping Mac may wake for. The App reads the switch
            // before each look, so the next one follows it.
            Section {
                Toggle("Look for paired Macs on the network", isOn: Binding(
                    get: { networkPresence },
                    set: { enabled in
                        RotorFSNetworkPresencePreference.setEnabled(enabled)
                        networkPresence = RotorFSNetworkPresencePreference.isEnabled()
                    }))
            } footer: {
                Text(Self.networkPresenceFooter)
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
                Text(Self.removalsFooter)
                    .fixedSize(horizontal: false, vertical: true)
            }
            }
        }
        .formStyle(.grouped)
        // Each pane is as tall as what it holds, so the window fits the
        // tab: a fixed height left General half empty and made Advanced
        // scroll for its fourth switch.
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 480)
        .onAppear(perform: refreshSettings)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshSettings()
        }
    }

    // What each switch does, what it costs, and what turning it off
    // leaves, in a line or two. The user guide has the long form.

    static let autoReconnectFooter =
        "When a connection ends and the folder is still in Finder, RotorFS reconnects it. With this off, folders wait for you to click Reconnect."

    static let autoFasterLinkFooter =
        "When a faster link to a Mac comes up, RotorFS upgrades the connection to each of its folders. Apps using a folder pause for a few seconds. With this off, click Use Faster Link on the folder."

    static let multiLinkFooter =
        "Folders from a Mac on more than one Thunderbolt cable use up to four of them at once. Applies after you eject and connect again."

    static let networkPresenceFooter =
        "Looks on Ethernet or Wi-Fi once a minute, which may wake a sleeping Mac."

    static let portsHeader = "Thunderbolt ports RotorFS can use"

    static let portLinked = "Cable connected"

    static let portsFooter =
        "A cable carries folders only if both Macs have its port on. With a port off, RotorFS leaves its cable to other apps, and still finds and pairs with Macs on it."

    static let fastReadsFooter =
        "Other Macs read this Mac\u{2019}s folders faster. Uses up to two more processor cores for each Thunderbolt link while they read."

    static let smallReadsFooter =
        "About 10% faster when an app reads a folder on another Mac in many small pieces. Uses one more processor core for each such folder."

    static let folderUpdatesFooter =
        "Finds an item another Mac adds after an app has looked for it, within seconds, except at the top level of a shared folder. Takes a little extra work on both Macs."

    static let removalsFooter =
        "Forgets an item another Mac deletes, moves or replaces within about 5 seconds, so its name can be used again. Checks every 5 seconds while a folder is connected."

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
        networkPresence = RotorFSNetworkPresencePreference.isEnabled()
        readPorts = readThunderboltPorts()
        portsOff = RotorFSPortPreference.receptaclesOff()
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
/// login launch the app has never been active, and with the window closed
/// nothing makes it active. Asking for the Settings scene and activating
/// brings the window up key from exactly that state, and equally when a
/// RotorFS window is already in front.
///
/// The panel closes because the app comes to the foreground, exactly as it
/// does behind `Open RotorFS` and `Share Folder…`, neither of which
/// dismisses it either.
struct RotorFSSettingsEntryPoint: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            // The order `Open RotorFS` uses: the window is asked for,
            // then the cooperative activation raises it. Both orders were
            // measured to bring the window up key from an inactive
            // accessory app, so the one this panel already uses is kept.
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}
