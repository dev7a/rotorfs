import SwiftUI

/// The Share a Folder sheet: Folder and Access, nothing else. The Agent's
/// open panel chooses the folder and the Agent names the share after it,
/// so there is nothing to type; one footer sentence says what the chosen
/// access means for trusted Macs.
struct RotorFSShareFolderSheet: View {
    static let width: CGFloat = 560
    static let height: CGFloat = 290

    /// The state the sheet was presented on; the store's current state
    /// draws while it has one, and this carries the sheet through its
    /// dismissal once the store has cleared it.
    let sheet: RotorFSShareFolderSheetState
    @Bindable var store: RotorFSUIStore

    var body: some View {
        let sheet = store.shareFolderSheet ?? sheet
        VStack(spacing: 0) {
            Text(RotorFSShareFolderSheetState.title)
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 0, trailing: 24))

            VStack(alignment: .leading, spacing: 14) {
                well(sheet)
                Label {
                    Text(sheet.accessFootnote)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 2)
                .accessibilityIdentifier("share-folder-footnote")
                if let error = sheet.error {
                    RotorFSActionErrorView(error: error)
                        .accessibilityIdentifier("share-folder-error")
                }
            }
            .padding(EdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24))
            .frame(maxHeight: .infinity, alignment: .top)

            footer(sheet)
                .padding(EdgeInsets(top: 0, leading: 20, bottom: 18, trailing: 20))
        }
        .frame(width: Self.width)
        .frame(minHeight: Self.height)
        .interactiveDismissDisabled(sheet.isCreating)
        .accessibilityIdentifier("share-folder-sheet")
    }

    /// The Folder and Access rows in one rounded well; not a grouped Form,
    /// which draws its own chrome inside a sheet this small.
    private func well(_ sheet: RotorFSShareFolderSheetState) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Folder")
                Spacer(minLength: 8)
                if let folder = sheet.folder {
                    RotorFSCardRowIcon(
                        systemImage: "folder.fill",
                        tint: RotorFSPalette.folderColor(
                            named: store.folderColorName))
                    Text(folder.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(RotorFSUISnapshot.abbreviatedPath(folder.path))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                } else {
                    Text(store.isPreparingSelectedShareFolder
                        ? "Preparing…" : store.isChoosingShareFolder
                            ? "Choosing…" : "No folder chosen")
                        .foregroundStyle(.secondary)
                }
                Button("Choose…") { store.chooseShareFolder() }
                    .controlSize(.small)
                    .disabled(!store.canChooseShareFolder)
                    .accessibilityIdentifier("share-folder-choose")
            }
            .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(sheet.folder.map {
                "Folder \($0.name), \(RotorFSUISnapshot.abbreviatedPath($0.path))"
            } ?? "No folder chosen")
            Divider()
            HStack(spacing: 16) {
                Text("Access")
                Spacer(minLength: 8)
                Picker("Access", selection: Binding(
                    get: { sheet.access },
                    set: { store.setShareFolderAccess($0) }
                )) {
                    Text(RotorFSAccess.readOnly.controlTitle).tag(RotorFSAccess.readOnly)
                    Text(RotorFSAccess.readWrite.controlTitle).tag(RotorFSAccess.readWrite)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(sheet.phase != .editing)
                .accessibilityIdentifier("share-folder-access")
            }
            .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        }
        .background(
            .quaternary,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Cancel and Share; a failure offers Try Again instead of Share. The
    /// store refuses to close the sheet while the Agent is creating the
    /// share, so Cancel waits with it.
    private func footer(_ sheet: RotorFSShareFolderSheetState) -> some View {
        HStack(spacing: 10) {
            Spacer()
            if sheet.isCreating {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Sharing")
            }
            Button("Cancel") { store.cancelShareFolder() }
                .keyboardShortcut(.cancelAction)
                .disabled(sheet.isCreating)
            switch sheet.phase {
            case .editing, .creating:
                Button("Share") {
                    Task { await store.createShareFromSheet() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!sheet.canCreate || sheet.isCreating ||
                          store.isPreparingSelectedShareFolder)
                .accessibilityIdentifier("share-folder-share")
            case .failed(let error):
                // A folder that is already shared fails the same way on
                // every try, so Cancel is the way out and the recovery
                // says where its access is changed.
                if error.code != "conflicting_request" {
                    Button("Try Again") { store.retryShareFolder() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("share-folder-retry")
                }
            }
        }
    }
}
