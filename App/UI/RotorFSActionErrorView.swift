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
            // The code, as the chip every other surface draws: the sheet
            // is in the window, where a chip can go.
            if let entry = RotorFSReportCode.matching(error.message) {
                RotorFSReportChip(
                    entry: entry, mac: mac, route: route,
                    recovery: error.recovery)
            }
        }
    }
}
