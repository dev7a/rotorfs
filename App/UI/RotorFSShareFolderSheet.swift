import SwiftUI

/// The Share a Folder sheet: Folder and Access, nothing else. The Agent's
/// open panel chooses the folder and the Agent names the share after it,
/// so there is nothing to type; one footer sentence says what the chosen
/// access means for trusted Macs.
///
/// It is laid out the system way: a grouped form at the form sheet size,
/// and Cancel and Share as the sheet's cancellation and confirmation
/// actions, which macOS draws along the bottom edge and binds to Escape
/// and Return.
struct RotorFSShareFolderSheet: View {
    /// The state the sheet was presented on; the store's current state
    /// draws while it has one, and this carries the sheet through its
    /// dismissal once the store has cleared it.
    let sheet: RotorFSShareFolderSheetState
    @Bindable var store: RotorFSUIStore

    var body: some View {
        let sheet = store.shareFolderSheet ?? sheet
        VStack(alignment: .leading, spacing: 0) {
            Text(RotorFSShareFolderSheetState.title)
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 0, trailing: 24))
            Form {
                Section {
                    folderRow(sheet)
                    accessRow(sheet)
                } footer: {
                    footer(sheet)
                }
            }
            .formStyle(.grouped)
            // The title above the form and the form share the sheet's own
            // background, so the title does not sit on a band of its own.
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
        }
        .toolbar { actions(sheet) }
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .interactiveDismissDisabled(sheet.isCreating)
        .accessibilityIdentifier("share-folder-sheet")
    }

    private func folderRow(_ sheet: RotorFSShareFolderSheetState) -> some View {
        LabeledContent("Folder") {
            HStack(spacing: 8) {
                if let folder = sheet.folder {
                    RotorFSCardRowIcon(
                        systemImage: "folder.fill",
                        tint: RotorFSPalette.folderColor(
                            named: store.folderColorName))
                    Text(folder.name)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(RotorFSUISnapshot.abbreviatedPath(folder.path))
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                } else {
                    Text(store.isPreparingSelectedShareFolder
                        ? "Preparing…" : store.isChoosingShareFolder
                            ? "Choosing…" : "No folder chosen")
                }
                Button("Choose…") { store.chooseShareFolder() }
                    .controlSize(.small)
                    .disabled(!store.canChooseShareFolder)
                    .accessibilityIdentifier("share-folder-choose")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(sheet.folder.map {
            "Folder \($0.name), \(RotorFSUISnapshot.abbreviatedPath($0.path))"
        } ?? "No folder chosen")
    }

    private func accessRow(_ sheet: RotorFSShareFolderSheetState) -> some View {
        Picker("Access", selection: Binding(
            get: { sheet.access },
            set: { store.setShareFolderAccess($0) }
        )) {
            Text(RotorFSAccess.readOnly.controlTitle).tag(RotorFSAccess.readOnly)
            Text(RotorFSAccess.readWrite.controlTitle).tag(RotorFSAccess.readWrite)
        }
        .pickerStyle(.segmented)
        .disabled(sheet.phase != .editing)
        .accessibilityIdentifier("share-folder-access")
    }

    /// Under the box: what the access means, then, while the Agent creates
    /// the share, that it is doing so, or what went wrong.
    @ViewBuilder
    private func footer(_ sheet: RotorFSShareFolderSheetState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(sheet.accessFootnote)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "info.circle")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("share-folder-footnote")
            if sheet.isCreating {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Sharing…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Sharing")
            }
            if let error = sheet.error {
                RotorFSActionErrorView(error: error)
                    .accessibilityIdentifier("share-folder-error")
            }
        }
    }

    /// Cancel and Share; a failure offers Try Again instead of Share. The
    /// store refuses to close the sheet while the Agent is creating the
    /// share, so Cancel waits with it.
    @ToolbarContentBuilder
    private func actions(_ sheet: RotorFSShareFolderSheetState) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { store.cancelShareFolder() }
                .disabled(sheet.isCreating)
        }
        switch sheet.phase {
        case .editing, .creating:
            ToolbarItem(placement: .confirmationAction) {
                Button("Share") {
                    Task { await store.createShareFromSheet() }
                }
                .disabled(!sheet.canCreate || sheet.isCreating ||
                          store.isPreparingSelectedShareFolder)
                .accessibilityIdentifier("share-folder-share")
            }
        case .failed(let error):
            // A folder that is already shared fails the same way on every
            // try, so Cancel is the way out and the recovery says where its
            // access is changed.
            if error.code != "conflicting_request" {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Try Again") { store.retryShareFolder() }
                        .accessibilityIdentifier("share-folder-retry")
                }
            }
        }
    }
}
