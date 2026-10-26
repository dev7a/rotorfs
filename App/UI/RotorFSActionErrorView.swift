import SwiftUI

/// One failed action, as the sheets report it: the message in red and the
/// recovery under it. Shared by the Trust and Share a Folder sheets.
struct RotorFSActionErrorView: View {
    let error: RotorFSActionErrorPresentation
    var mac: String = Host.current().localizedName ?? "This Mac"
    var route: RotorFSReportCode.Route = .notConnected

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(RotorFSReportCode.display(error.message))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
            Text(error.recovery)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            RotorFSReportCopyButton(
                sentence: error.message, mac: mac, route: route, recovery: error.recovery)
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }
}
