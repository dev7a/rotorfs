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

/// The visible sentence and its public code stay together during wrapping.
/// Reports are assembled from the catalog, never from the displayed detail.
struct RotorFSReportText: View {
    let sentence: String
    var mac: String = Host.current().localizedName ?? "This Mac"
    var route: RotorFSReportCode.Route = .notConnected
    var showsCopy = true
    var recovery: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(RotorFSReportCode.display(sentence))
            if showsCopy, let entry = RotorFSReportCode.matching(sentence) {
                Button("Copy Report") {
                    RotorFSPasteboard.copy(entry.report(
                        build: RotorFSServiceBuildIdentity.current(), mac: mac, route: route, recovery: recovery ?? entry.recoveryIn(sentence)))
                }
                // A link in the accent colour: the sentence above is often
                // drawn secondary, and a borderless title in that grey read
                // as more of the sentence rather than as something to press.
                .buttonStyle(.link)
                .foregroundStyle(.tint)
                .help("Copy report \(entry.code)")
            }
        }
    }
}

/// Copy Report: the one name for the command everywhere. Where one menu
/// can hold two of them — a row's, for its status and its attention line —
/// `namesCode` adds the code so the two items are told apart; elsewhere
/// the code is the tooltip.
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
