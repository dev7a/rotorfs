import AppKit
import SwiftUI

enum RotorFSPasteboard {
    static func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

/// A visible route to a copy command. A context menu is hidden by default, so
/// the guidelines ask for the same command in the main interface; this is that
/// route, as a borderless image button carrying the system copy symbol.
struct RotorFSCopyButton: View {
    private let title: String
    private let value: String
    /// The tooltip, sentence case. Given where the title holds a name —
    /// a Mac's — that sentence casing would lowercase.
    private let help: String?

    init(_ title: String, value: String, help: String? = nil) {
        self.title = title
        self.value = value
        self.help = help
    }

    var body: some View {
        Button { RotorFSPasteboard.copy(value) } label: {
            Image(systemName: "doc.on.doc")
                .imageScale(.small)
        }
        .buttonStyle(.borderless)
        .frame(width: 28, height: 28)
        .contentShape(Rectangle())
        .help(help ?? Self.sentenceCase(title))
        .accessibilityLabel(title)
    }

    /// A tooltip is sentence case where the button's name is title case:
    /// "Copy Build Identifier" becomes "Copy build identifier". A word in
    /// capitals, such as "ID", keeps them.
    static func sentenceCase(_ title: String) -> String {
        let words = title.split(separator: " ", omittingEmptySubsequences: false)
        return words.enumerated().map { index, word in
            index == 0 || word.allSatisfy(\.isUppercase) || word.first?.isUppercase != true
                ? String(word)
                : word.prefix(1).lowercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}

/// A technical value the reader will want to paste somewhere else. What is
/// shown may be abbreviated or grouped so it reads well in a row; what is
/// copied is always the value a terminal or a bug report expects, which is
/// rarely the same string.
struct RotorFSCopyableValue: View {
    private let displayed: String
    private let canonical: String
    private let copyTitle: String
    private let spoken: Text?

    /// `spoken` is what VoiceOver reads for the value, where its display
    /// form would be read wrong, as a pairing code's would.
    init(_ displayed: String, canonical: String? = nil, copy copyTitle: String,
         spoken: Text? = nil) {
        self.displayed = displayed
        self.canonical = canonical ?? displayed
        self.copyTitle = copyTitle
        self.spoken = spoken
    }

    var body: some View {
        HStack(spacing: 4) {
            if canonical == displayed, let spoken {
                // The spoken form goes on a container that stands in for
                // the text, never on the text: see the branch below.
                HStack(spacing: 0) {
                    Text(displayed)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
                .accessibilityAddTraits(.isStaticText)
            } else if canonical == displayed {
                // No label of its own: selectable text reads what it shows.
                // A label on selectable text crashes the app. Asked for its
                // title by VoiceOver, or any accessibility client, once its
                // pane has been reached by switching Settings tabs, SwiftUI
                // looks the label up through the text view, which asks
                // SwiftUI again, without end (macOS 27.2). script/test.sh
                // refuses the pair anywhere in the app.
                Text(displayed)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            } else {
                // Selecting a transformed display form would copy it
                // verbatim; only the button and menu produce the
                // canonical value, so ordinary selection stays off.
                Text(displayed)
                    .font(.callout.monospaced())
                    .accessibilityLabel(spoken ?? Text(displayed))
            }
            RotorFSCopyButton(copyTitle, value: canonical)
        }
        .contextMenu {
            Button(copyTitle) { RotorFSPasteboard.copy(canonical) }
        }
    }
}

/// A sentence RotorFS may have a report code for, as a person reads it:
/// the sentence alone, and, where the surface is reporting a problem, the
/// code under it as a chip that copies the report. The code is never part
/// of the sentence. Reports are assembled from the catalog, never from the
/// displayed detail.
///
/// `showsCode` is the surface's to decide. A sentence that states a
/// condition or the reason a button is disabled may well have a code, and
/// still is not a failure to report: a card's subtitle, the reason under
/// Pair…, a setup step that is simply not done yet. Those pass false.
struct RotorFSReportText: View {
    let sentence: String
    var mac: String = Host.current().localizedName ?? "This Mac"
    var route: RotorFSReportCode.Route = .notConnected
    var showsCode = true
    var recovery: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(RotorFSReportCode.display(sentence))
            if showsCode, let entry = RotorFSReportCode.matching(sentence) {
                RotorFSReportChip(
                    entry: entry, mac: mac, route: route,
                    recovery: recovery ?? entry.recoveryIn(sentence))
            }
        }
    }
}

/// A report code as something to press: the code in a small grey capsule,
/// which copies the report and shows a checkmark for a moment to say so.
/// It is the one place a code is drawn. Its own size and colour, whatever
/// the sentence above it wears: under a card's title it would otherwise
/// draw as a second headline.
struct RotorFSReportChip: View {
    let entry: RotorFSReportCode
    let mac: String
    let route: RotorFSReportCode.Route
    var recovery: String?
    @State private var hasCopied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            RotorFSPasteboard.copy(entry.report(
                build: RotorFSServiceBuildIdentity.current(), mac: mac,
                route: route, recovery: recovery))
            hasCopied = true
            AccessibilityNotification.Announcement("Report copied").post()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: hasCopied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
                    .imageScale(.small)
                    .accessibilityHidden(true)
                Text(entry.code)
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            // 20 pt tall: the least a click target should be.
            .frame(minHeight: 20)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: hasCopied)
        .task(id: hasCopied) {
            guard hasCopied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            hasCopied = false
        }
        .help("Copy report \(entry.code)")
        .accessibilityLabel("Copy report \(entry.code)")
        .accessibilityIdentifier("report-chip-\(entry.code)")
    }
}

/// Copy Report: the command's name in a menu and beside an alert, where a
/// chip cannot go. Where one menu can hold two of them — a row's, for its
/// status and its attention line — `namesCode` adds the code so the two
/// items are told apart; elsewhere the code is the tooltip.
struct RotorFSReportCopyButton: View {
    let sentence: String?
    let mac: String
    let route: RotorFSReportCode.Route
    var recovery: String?
    var namesCode = false

    var body: some View {
        if let sentence, let entry = RotorFSReportCode.matching(sentence) {
            Button(namesCode ? "Copy Report \(entry.code)" : "Copy Report") {
                RotorFSPasteboard.copy(entry.report(
                    build: RotorFSServiceBuildIdentity.current(), mac: mac, route: route, recovery: recovery ?? entry.recoveryIn(sentence)))
            }
            .help("Copy report \(entry.code)")
        }
    }
}

/// A sentence that needs the reader: an orange warning glyph before it and
/// the sentence in primary text, so it stands out without colour alone and
/// keeps its contrast on a light card.
struct RotorFSAttentionLine: View {
    let sentence: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
                .accessibilityHidden(true)
            Text(RotorFSReportCode.display(sentence))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
    }
}
