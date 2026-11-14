import SwiftUI

/// The Settings window: General, Connections and Advanced, the store-free
/// panes of switches, and Status, this Mac's setup. It is a `TabView`,
/// which is the shape macOS Settings windows take.
///
/// Settings is where the store meets a view that has none: General is
/// handed the two things it cannot know — what macOS answered about
/// RotorFS notifications, which arrives in the service status because the
/// Agent posts the notifications and so is the bundle macOS authorizes,
/// and the call that asks macOS for that authorization.
///
/// The whole answer goes down, not just the denial: a system that has
/// never been asked is the state Settings can do something about, and it
/// is the state a fresh install is in.
struct RotorFSSettingsContent: View {
    @Bindable var store: RotorFSUIStore
    /// The pane Settings was last left on, which is the one it reopens on.
    @AppStorage("RotorFSSettingsPane") private var pane = Pane.general

    enum Pane: String { case general, connections, advanced, status }

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: Pane.general) {
                RotorFSAppSettingsView(
                    notificationAuthorization:
                        store.snapshot.notificationAuthorization,
                    requestNotificationAuthorization: {
                        store.requestNotificationAuthorization()
                    })
            }
            Tab("Connections", systemImage: "arrow.left.arrow.right",
                value: Pane.connections) {
                RotorFSAppSettingsView(pane: .connections)
            }
            Tab("Advanced", systemImage: "gearshape.2",
                value: Pane.advanced) {
                RotorFSAppSettingsView(pane: .advanced)
            }
            Tab("Status", systemImage: "checklist", value: Pane.status) {
                RotorFSSettingsStatusView(store: store)
            }
        }
    }
}

/// The Status pane: every setup item this Mac has, with its state and its
/// remedy, and the identifier of the build that is running.
///
/// The Map's card draws the same checklist only while setup is unfinished
/// and no folder is shared, and hands the space to the SHARING list the
/// moment everything passes — which on a first launch is a list that
/// appears for as long as it takes the first status to land. Here it has a
/// place that does not move, readable before anything has gone wrong and
/// while something has.
///
/// It is the card's own rows over the card's own model, read from the same
/// store, so the two cannot disagree while both are on screen, and every
/// remedy is the call the card's row makes. The remedies need no window
/// first, for the reason the card's do not: the sentence the File System
/// Extensions remedy writes when it can only reach Login Items lands on a
/// checklist item, and this pane draws those items.
///
/// The card's offer to turn notifications on is the one row of it that
/// does not come here. It is an offer rather than a setup item, and the
/// pane beside this one already carries the same one under the
/// Notifications switch, in the same window: a second `Turn On…` two tabs
/// apart would be the same press said twice.
struct RotorFSSettingsStatusView: View {
    /// The identifier this copy of RotorFS expects of the Agent: the
    /// handshake compares it and refuses a client from another build, so
    /// a connection that fails after an install that replaced one half is
    /// read against this line, and it is the value a report of one
    /// carries. The Agent's own identifier is not in the snapshot, and a
    /// handshake that succeeded already proves the two are equal.
    static let buildLabel = "Build"
    static let buildCopyTitle = "Copy Build Identifier"

    @Bindable var store: RotorFSUIStore

    var body: some View {
        let checklist = store.setupChecklist
        Form {
            Section {
                RotorFSSetupChecklistView(checklist: checklist, store: store)
            } header: {
                RotorFSSetupHeadlineView(checklist: checklist)
                    .accessibilityIdentifier("settings-status-headline")
            }

            Section {
                LabeledContent(Self.buildLabel) {
                    RotorFSCopyableValue(
                        RotorFSServiceBuildIdentity.current(),
                        copy: Self.buildCopyTitle)
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 480)
        .accessibilityIdentifier("settings-status")
    }
}
