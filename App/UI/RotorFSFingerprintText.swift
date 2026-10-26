import SwiftUI

/// Monospaced fingerprint that wraps inside the trailing column instead of
/// pushing the row onto a second line.
/// The fingerprint grid is four lines tall, so its label sits above it rather
/// than beside it, where a `LabeledContent` row would push it into a narrow
/// trailing column.
struct RotorFSFingerprintRow: View {
    static let defaultTitle = "Fingerprint"

    private let fingerprint: String
    /// The label over the grid: "Fingerprint", or whose fingerprint it is
    /// where two sit together.
    private let title: String
    private let accessibilityLabel: String

    init(
        _ fingerprint: String,
        title: String = RotorFSFingerprintRow.defaultTitle,
        accessibilityLabel: String
    ) {
        self.fingerprint = fingerprint
        self.title = title
        self.accessibilityLabel = accessibilityLabel
    }

    /// Two of these sit in one well, so the copy command names whose
    /// fingerprint it takes rather than leaving the reader two buttons
    /// with the same name. A row that titles itself "Fingerprint" is the
    /// only one there and says just that.
    private var copyTitle: String {
        title == Self.defaultTitle
            ? "Copy Fingerprint" : "Copy \(title) Fingerprint"
    }

    /// The tooltip keeps the Mac's name as it is written.
    private var copyHelp: String {
        title == Self.defaultTitle
            ? "Copy fingerprint" : "Copy the fingerprint of \(title)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                // A title can be a Mac's name, which is as long as its
                // owner made it; the grid under it sets the column's
                // width, so the name gives way rather than widening it.
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                RotorFSCopyButton(copyTitle, value: fingerprint, help: copyHelp)
            }
            RotorFSFingerprintText(
                fingerprint, accessibilityLabel: accessibilityLabel,
                copyTitle: copyTitle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A fingerprint exists to be compared against the other Mac by eye, so it is
/// drawn on a fixed grid: four characters a group, four groups a line. Every
/// fingerprint is then the same shape, two of them line up column for column,
/// and no line is left an orphan. The grid is display only — Copy Fingerprint
/// puts the canonical unspaced hex on the clipboard, which is what a terminal
/// or a bug report wants.
struct RotorFSFingerprintText: View {
    private let fingerprint: String
    private let accessibilityLabel: String
    private let copyTitle: String

    init(
        _ fingerprint: String, accessibilityLabel: String,
        copyTitle: String = "Copy Fingerprint"
    ) {
        self.fingerprint = fingerprint
        self.accessibilityLabel = accessibilityLabel
        self.copyTitle = copyTitle
    }

    var body: some View {
        Text(Self.grid(of: fingerprint))
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(spokenLabel)
            .contextMenu {
                Button(copyTitle) { copy() }
            }
    }

    private func copy() { RotorFSPasteboard.copy(fingerprint) }

    /// The label with the fingerprint in it spelled out character by
    /// character: it is compared aloud, and VoiceOver would otherwise read
    /// a group like "6ed5" as a word or a number.
    private var spokenLabel: Text {
        guard !fingerprint.isEmpty,
              let range = accessibilityLabel.range(of: fingerprint) else {
            return Text(accessibilityLabel)
        }
        let before = String(accessibilityLabel[..<range.lowerBound])
        let after = String(accessibilityLabel[range.upperBound...])
        return Text("\(before)\(Text(fingerprint).speechSpellsOutCharacters())\(after)")
    }

    /// Four characters a group, four groups a line. A fingerprint of another
    /// length still groups, so a short or malformed value stays readable
    /// rather than disappearing.
    static func grid(of fingerprint: String) -> String {
        let characters = Array(fingerprint)
        guard !characters.isEmpty else { return "" }
        let groups = stride(from: 0, to: characters.count, by: 4).map {
            String(characters[$0..<min($0 + 4, characters.count)])
        }
        return stride(from: 0, to: groups.count, by: 4).map {
            groups[$0..<min($0 + 4, groups.count)].joined(separator: " ")
        }.joined(separator: "\n")
    }
}
