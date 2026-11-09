import Accessibility
import Charts
import SwiftUI

/// The link's activity: the aggregate, the split it aggregates under it,
/// then what this Mac's folders are serving. Its toolbar carries the time
/// range, the one control that is this page's alone, before the Share
/// Folder… every page carries; the sidebar and the View menu reach the
/// page itself.
///
/// The page promises no sum. The aggregate is the link's and the BY MAC
/// rows are what each Mac owns; a folder two or more Macs have open at
/// once belongs to no one Mac, and the current part of that remainder is
/// the one row under SHARED BY TWO OR MORE MACS.
struct RotorFSMonitoringView: View {
    /// What SESSIONS is, under its table.
    static let footer =
        "The Macs using this Mac\u{2019}s shared folders right now."
    /// The columns the sessions table draws, and their ideal widths.
    /// Everything a session carries is four cells and not six: there is no
    /// start time and no per-session byte count.
    static let sessionColumns: [(title: String, width: CGFloat?)] = [
        ("Folder", 200), ("Mac", 200), ("Access", 160), ("Transport", nil),
    ]
    /// The dials' column: a dial and the words beside it — the direction
    /// with its line swatch, and the scale — and no wider, so the chart
    /// keeps the rest of the card. At 168 the swatch left `Write` too
    /// little room and it broke mid-word.
    static let dialColumnWidth: CGFloat = 192
    /// The band the dials and the chart share: two dials one above the
    /// other, and the chart's plot with its time labels under it. The
    /// chart is the page's reason to exist, so it takes the height and
    /// the sessions card waits below the window's edge for a scroll.
    static let chartHeight: CGFloat = 212
    /// The table does not scroll inside the page: it is as tall as its
    /// header and rows, so the page's own scroll is the only one.
    static let sessionHeaderHeight: CGFloat = 28
    static let sessionRowHeight: CGFloat = 24
    /// A row's three trailing columns are fixed, so the numbers line up
    /// down the card whatever a Mac is called.
    static let rateColumn: CGFloat = 104
    static let bytesColumn: CGFloat = 190

    @Bindable var model: RotorFSPerformanceModel
    @SceneStorage("monitoring-range-seconds") private var seconds = 60
    @State private var sessionOrder = [RotorFSSessionOrder(column: .folder)]
    @State private var selectedSessions = Set<RotorFSSessionRow.ID>()

    private var selectedHistory: RotorFSMonitoringHistory? {
        guard model.monitoring?.seconds == UInt64(seconds) else { return nil }
        return model.monitoring
    }
    private var scale: Double {
        RotorFSPerformanceUnits.sharedScale(maximum: max(selectedHistory?.link.peak ?? 0,
            model.readBytesPerSecond, model.writeBytesPerSecond))
    }
    @Bindable var store: RotorFSUIStore
    /// The link these numbers describe, by `RotorFSActivityTitle`'s rule.
    let title: String

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 16) {
                activityCard
                byMacCard
                sessionsCard
            }
            .padding(.top, 26)
            .padding(.horizontal, 40)
            .padding(.bottom, 18)
        }
        .scrollIndicators(.automatic)
        .background(.background)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { rangePicker }
            RotorFSShareFolderToolbarItem(store: store)
        }
        .accessibilityIdentifier("monitoring-page")
        .onAppear { model.monitoringSeconds = UInt64(seconds) }
        .onDisappear { model.monitoringSeconds = 60 }
        .onChange(of: seconds) { _, value in model.monitoringSeconds = UInt64(value) }
    }

    // MARK: The aggregate, and the Macs it is made of

    /// The whole: the link's two dials, its chart, and the range's totals.
    /// The parts are the card under it, which says what of the whole no
    /// row claims, so the two read as one claim and its split.
    private var activityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .top, spacing: 20) {
                // The dials stand against the plot and stop short of the
                // time labels under it, so each is level with the part of
                // the chart it reads.
                VStack(alignment: .leading, spacing: 0) {
                    RotorFSMonitoringDial(
                        title: "Read", systemImage: "arrow.down",
                        value: model.readBytesPerSecond,
                        scale: scale, tint: .blue)
                    Spacer(minLength: 12)
                    RotorFSMonitoringDial(
                        title: "Write", systemImage: "arrow.up",
                        value: model.writeBytesPerSecond,
                        scale: scale, tint: .purple, isDashed: true)
                }
                .padding(.bottom, 20)
                .frame(width: Self.dialColumnWidth, alignment: .leading)
                Divider()
                RotorFSMonitoringChart(
                    points: selectedHistory?.link.points ?? [],
                    scale: scale,
                    windowEndNanoseconds: selectedHistory?.endNanoseconds ?? model.historyWindowEndNanoseconds,
                    windowSeconds: UInt64(seconds))
            }
            .frame(height: Self.chartHeight)
            rangeFooter
        }
        .rotorFSCard(width: nil)
    }

    /// The parts: a row per Mac, the folders no one Mac owns, and the
    /// sentence that ties them to the total above.
    private var byMacCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            RotorFSCardCaption("By Mac")
            VStack(spacing: 0) {
                ForEach(Array(macRows.enumerated()), id: \.element.card.id) {
                    index, row in
                    if index > 0 { Divider() }
                    macRow(row.card, trustID: row.trustID)
                }
            }
            if let shared = store.snapshot.sharedFolderRow {
                RotorFSCardCaption("Shared by two or more Macs")
                sharedRow(shared)
            }
            // Under the rows it explains: the aggregate above them can
            // hold bytes no row claims.
            Text("Traffic that no single Mac owns counts only in the total above.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .rotorFSCard(width: nil)
    }

    /// The ranges the Time Range menu offers, in seconds.
    private static let ranges = [60, 300, 600, 1800, 3600]

    /// A range as the menu names it: "1 minute", "10 minutes", "1 hour".
    private static func rangeTitle(_ seconds: Int) -> LocalizedStringKey {
        switch seconds {
        case ...60: "1 minute"
        case 3600...: "1 hour"
        default: "\(seconds / 60) minutes"
        }
    }

    /// A menu and not a pop-up picker, so its label can carry a clock
    /// beside the range, as Share Folder… carries its plus: in the toolbar
    /// "1 hour" alone does not say what it is the range of. The picker
    /// inside checks the selected range.
    private var rangePicker: some View {
        Menu {
            Picker("Time Range", selection: $seconds) {
                ForEach(Self.ranges, id: \.self) { range in
                    Text(Self.rangeTitle(range)).tag(range)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            // The toolbar's glass fits the label closely; 4 pt a side
            // gives the clock and the range room in their capsule.
            Label(Self.rangeTitle(seconds), systemImage: "clock")
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 4)
        }
        .fixedSize()
        .accessibilityLabel("Time Range")
        .accessibilityValue(Text(Self.rangeTitle(seconds)))
        .accessibilityIdentifier("monitoring-time-range")
        .help("Choose the range for history, totals and peak; speeds stay live")
    }

    /// The selected range as a phrase: "the last minute", "the last 10
    /// minutes", "the last hour".
    private var rangePhrase: String {
        switch seconds {
        case ...60: return "the last minute"
        case 3600...: return "the last hour"
        default: return "the last \(seconds / 60) minutes"
        }
    }

    private var rangeFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let history = selectedHistory {
                HStack {
                    Text("Read \(RotorFSPerformanceUnits.bytes(history.link.readBytes)) · Written \(RotorFSPerformanceUnits.bytes(history.link.writtenBytes)) in \(rangePhrase)")
                    Spacer()
                    Text("Peak \(RotorFSPerformanceUnits.rate(history.link.peak))")
                }
            } else {
                if case .stale = model.state {
                    Text("History unavailable. Waiting for RotorFS’s background service…")
                } else {
                    Text("Loading history…")
                }
            }
            if seconds > 60 { Text("Chart shows sampled peaks.") }
            Text("Totals count complete intervals. Gaps mean missing history.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .accessibilityIdentifier("monitoring-range-summary")
    }

    /// The card's title and the link's state line under it, so the chart
    /// needs no caption row over it. The range it is drawn over is the
    /// toolbar's.
    private var header: some View {
        let resuming = model.resumeWord(
            RotorFSActivityTitle.resumeTitle(cards: store.macCards))
        let linkTitle = model.linkTitle(named: title, resuming: resuming)
        return VStack(alignment: .leading, spacing: 3) {
            Text("Activity")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                RotorFSCardStatusDot(tint: model.state.tint)
                Text(linkTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            // A resume's words are the state: "Disconnected" after
            // "Reconnecting…" would contradict them.
            .accessibilityLabel(resuming == nil
                ? "\(linkTitle). \(model.state.shortTitle)" : linkTitle)
            .accessibilityIdentifier("monitoring-link")
        }
    }

    /// One row per Mac the model attributes bytes to, in the Mac column's
    /// own order. A disconnected Mac remains while the selected range
    /// still contains its attributed history.
    private var macRows: [(card: RotorFSMacCardPresentation, trustID: UUID)] {
        store.macCards.compactMap { card in
            guard card.isTrusted, let trustID = card.trustID,
                  (model.ratesByTrust[trustID] != nil || selectedHistory?.byTrust[trustID] != nil) else { return nil }
            return (card, trustID)
        }
    }

    /// One Mac's selected range: its sparkline against its own peak, its two
    /// current rates, and what it moved in the window — summed over that
    /// Mac's own points, the way the footer above is summed over every
    /// point, so a row's bytes and its line describe the same range.
    @ViewBuilder
    private func macRow(
        _ card: RotorFSMacCardPresentation, trustID: UUID
    ) -> some View {
        let rate = model.ratesByTrust[trustID] ?? .zero
        let series = selectedHistory?.byTrust[trustID]
        let moved = (read: series?.readBytes ?? 0, written: series?.writtenBytes ?? 0)
        let identifier = trustID.uuidString.lowercased()
        HStack(spacing: 12) {
            RotorFSMacPicture(modelCode: card.hardwareModel, size: 32)
            RotorFSCardRowLabel(
                title: card.displayName,
                status: card.route?.title
                    ?? RotorFSMacCardPresentation.notConnectedLine)
            HStack(spacing: 16) {
                RotorFSSparkline(
                    history: series?.points ?? [],
                    windowEndNanoseconds: model.historyWindowEndNanoseconds,
                    scale: max(1, series?.peak ?? 0),
                    identifier: "monitoring-sparkline-\(identifier)",
                    windowSeconds: UInt64(seconds))
                ratePair(rate)
                VStack(alignment: .trailing, spacing: 2) {
                    if selectedHistory == nil {
                        Text("—")
                    } else {
                        let lines = Self.movedLines(
                            read: moved.read, written: moved.written)
                        Text(lines.read)
                        Text(lines.written)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: Self.bytesColumn, alignment: .trailing)
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowLabel(
            [card.displayName,
             card.route?.title
                 ?? RotorFSMacCardPresentation.notConnectedLine],
            rate: rate, moved: selectedHistory == nil ? nil : moved))
        .accessibilityIdentifier("monitoring-row-\(identifier)")
    }

    /// What a Mac's row moved in the window, one total to a line: on one
    /// line, two totals of hundreds of gigabytes would overrun the column
    /// and cut the written one short.
    static func movedLines(
        read: UInt64, written: UInt64
    ) -> (read: String, written: String) {
        ("Read \(RotorFSPerformanceUnits.bytes(read))",
         "Written \(RotorFSPerformanceUnits.bytes(written))")
    }

    /// This Mac's folders that two or more Macs are reading at once, as
    /// one row and not a row each: the model keeps one rate for every
    /// counter no single Mac owns, so a row per folder would have to
    /// invent a split. It carries that rate and nothing else — no
    /// sparkline and no totals, since the model keeps no minute for the
    /// remainder — and the two empty columns keep the rates in the one
    /// column the rows above them use.
    private func sharedRow(_ row: RotorFSSharedFolderRow) -> some View {
        let rate = model.unattributedRate
        return HStack(spacing: 12) {
            RotorFSCardRowIcon(
                systemImage: "folder.fill",
                tint: RotorFSPalette.folderColor(named: store.folderColorName))
                .frame(width: 32, height: 32)
            RotorFSCardRowLabel(title: row.title, status: row.subtitle)
            HStack(spacing: 16) {
                Color.clear
                    .frame(width: RotorFSSparkline.defaultSize.width, height: 0)
                    .accessibilityHidden(true)
                ratePair(rate)
                Color.clear
                    .frame(width: Self.bytesColumn, height: 0)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowLabel(
            [row.title, "serving \(row.macCount) Macs"], rate: rate))
        .accessibilityIdentifier("monitoring-shared-row")
    }

    private func ratePair(_ rate: RotorFSPerformanceRate) -> some View {
        HStack(spacing: 0) {
            RotorFSRatePair(
                systemImage: "arrow.down", tint: .blue,
                rate: rate.readBytesPerSecond,
                accessibilityPrefix: "Reading")
                .frame(width: Self.rateColumn, alignment: .leading)
            RotorFSRatePair(
                systemImage: "arrow.up", tint: .purple,
                rate: rate.writeBytesPerSecond,
                accessibilityPrefix: "Writing")
                .frame(width: Self.rateColumn, alignment: .leading)
        }
    }

    /// A row's sentence, carrying up the `Reading` and `Writing` prefixes
    /// the rate pair already speaks under the link.
    /// The row as one sentence: the head, the two rates, and — for a Mac
    /// row, whose minute is drawn — what it moved in the window, so the
    /// label carries the same minute the sparkline and the bytes draw.
    private func rowLabel(
        _ head: [String], rate: RotorFSPerformanceRate,
        moved: (read: UInt64, written: UInt64)? = nil
    ) -> String {
        var parts = head + [
            "reading \(RotorFSPerformanceUnits.compactRate(rate.readBytesPerSecond))",
            "writing \(RotorFSPerformanceUnits.compactRate(rate.writeBytesPerSecond))",
        ]
        if let moved {
            let duration = rangePhrase
            parts.append(
                "read \(RotorFSPerformanceUnits.bytes(moved.read)) and written \(RotorFSPerformanceUnits.bytes(moved.written)) in \(duration)")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Sessions

    private var sessionsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            RotorFSCardCaption("Sessions")
            table
            // What the table lists, said under the table: over the line
            // that stands in for it, it describes rows that are not there.
            if store.snapshot.sessionsTable.line == nil {
                Text(Self.footer)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .rotorFSCard(width: nil)
        // A session that ends leaves the selection, so a later session
        // with the same share and Mac does not come back selected. Watched
        // here rather than on the table, which is gone while a state line
        // stands in for it — the last session ending among them.
        .onChange(of: drawnSessionIDs) { _, ids in
            selectedSessions.formIntersection(ids)
        }
    }

    /// The sessions the table is drawing now, and none while a state line
    /// stands in for it.
    private var drawnSessionIDs: [RotorFSSessionRow.ID] {
        let sessions = store.snapshot.sessionsTable
        guard sessions.line == nil, case .rows(let rows) = sessions else {
            return []
        }
        return rows.map(\.id)
    }

    /// The rows, or the one line that stands in for them. Session truth is
    /// the gate: a share carried forward through a refresh the Agent could
    /// not answer describes no session that is running now, so the table
    /// says so rather than listing what may already have ended.
    @ViewBuilder
    private var table: some View {
        let sessions = store.snapshot.sessionsTable
        if let line = sessions.line {
            RotorFSReportText(sentence: line)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sessions-state")
        } else if case .rows(let rows) = sessions {
            sessionsTable(rows)
        }
    }

    /// A system table: rows the reader can select, sort by any column,
    /// resize, and copy with Command-C or the context menu. One copied
    /// row is its four cells separated by tabs, so it pastes into a
    /// spreadsheet as a row.
    private func sessionsTable(_ rows: [RotorFSSessionRow]) -> some View {
        let columns = Self.sessionColumns
        return Table(
            rows.sorted(using: sessionOrder),
            selection: $selectedSessions, sortOrder: $sessionOrder
        ) {
            TableColumn(columns[0].title,
                        sortUsing: RotorFSSessionOrder(column: .folder)) { row in
                Text(row.folder)
                    .accessibilityIdentifier("session-row-\(row.id)")
            }
            .width(min: 120, ideal: columns[0].width)
            TableColumn(columns[1].title,
                        sortUsing: RotorFSSessionOrder(column: .mac)) {
                Text($0.mac)
            }
            .width(min: 120, ideal: columns[1].width)
            TableColumn(columns[2].title,
                        sortUsing: RotorFSSessionOrder(column: .access)) {
                Text($0.access)
            }
            .width(min: 90, ideal: columns[2].width)
            TableColumn(columns[3].title,
                        sortUsing: RotorFSSessionOrder(column: .transport)) {
                Text($0.transport)
            }
            // "Authenticated TCP" and "Thunderbolt RDMA" whole.
            .width(min: 170)
        }
        .contextMenu(forSelectionType: RotorFSSessionRow.ID.self) { ids in
            Button("Copy") { copySessions(ids, from: rows) }
                .disabled(ids.isEmpty)
        }
        .onCopyCommand {
            copySessionLines(selectedSessions, from: rows).map {
                NSItemProvider(object: $0 as NSString)
            }
        }
        .alternatingRowBackgrounds(.disabled)
        .scrollContentBackground(.hidden)
        // The table is as tall as its rows, so it has nothing to scroll
        // vertically and does not bounce; a column widened past the card
        // still scrolls the table sideways, so the trailing columns and
        // the divider that narrows it again stay in reach.
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: Self.sessionHeaderHeight
            + Self.sessionRowHeight * CGFloat(rows.count))
        .accessibilityIdentifier("sessions-table")
    }

    private func copySessionLines(
        _ ids: Set<RotorFSSessionRow.ID>, from rows: [RotorFSSessionRow]
    ) -> [String] {
        let chosen = rows.sorted(using: sessionOrder).filter { ids.contains($0.id) }
        return chosen.isEmpty ? [] : [chosen.map {
            [$0.folder, $0.mac, $0.access, $0.transport]
                .map(Self.tsvCell).joined(separator: "\t")
        }.joined(separator: "\n")]
    }

    /// One copied cell: a folder or a Mac name may hold a tab or a line
    /// break, which would split the pasted row, so each becomes a space.
    static func tsvCell(_ value: String) -> String {
        String(value.map { $0 == "\t" || $0.isNewline ? " " : $0 })
    }

    private func copySessions(
        _ ids: Set<RotorFSSessionRow.ID>, from rows: [RotorFSSessionRow]
    ) {
        guard let text = copySessionLines(ids, from: rows).first else { return }
        RotorFSPasteboard.copy(text)
    }
}

/// The sessions table's sort: one column, either way, in Finder's order
/// for names — numbers by value, case ignored.
struct RotorFSSessionOrder: SortComparator, Hashable, Sendable {
    enum Column: Hashable, Sendable { case folder, mac, access, transport }

    var column: Column
    var order: SortOrder = .forward

    func compare(
        _ lhs: RotorFSSessionRow, _ rhs: RotorFSSessionRow
    ) -> ComparisonResult {
        let result = cell(lhs).localizedStandardCompare(cell(rhs))
        guard order == .reverse else { return result }
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    private func cell(_ row: RotorFSSessionRow) -> String {
        switch column {
        case .folder: return row.folder
        case .mac: return row.mac
        case .access: return row.access
        case .transport: return row.transport
        }
    }
}

/// One direction's live rate as a dial on the chart's own scale: three
/// quarters of a ring from the lower left round to the lower right, filled
/// to the rate, with the rate in its middle and the direction and the
/// scale beside it. The chart beside the dials is drawn to the same scale,
/// so a dial and the newest sample of its line are one reading.
struct RotorFSMonitoringDial: View {
    static let size: CGFloat = 84
    static let lineWidth: CGFloat = 7

    let title: String
    let systemImage: String
    let value: Double
    let scale: Double
    let tint: Color
    /// Whether this direction's line in the chart is dashed: write's is.
    var isDashed = false

    var body: some View {
        let parts = RotorFSPerformanceUnits.rateParts(value)
        Gauge(value: min(value, scale), in: 0...max(scale, 1)) {
            Label {
                HStack(spacing: 6) {
                    Text(title)
                    // The key for this direction's line in the chart.
                    RotorFSLineSwatch(tint: tint, isDashed: isDashed)
                }
                // One line, whatever the column: a word never breaks.
                .fixedSize()
            } icon: {
                Image(systemName: systemImage).foregroundStyle(tint)
            }
        } currentValueLabel: {
            VStack(spacing: 0) {
                Text(parts.value).font(.title3.weight(.medium))
                Text(parts.unit).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
        } minimumValueLabel: {
            // Gauge wants both ends; the dial draws only the scale.
            Text("0")
        } maximumValueLabel: {
            Text("of \(RotorFSPerformanceUnits.axisRate(scale))")
        }
        .gaugeStyle(RotorFSDialGaugeStyle(tint: tint))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) speed")
        .accessibilityValue(
            "\(RotorFSPerformanceUnits.rate(value)) of \(RotorFSPerformanceUnits.axisRate(scale))")
    }
}

/// The dial's drawing: the ring's track, the filled part of it, and the
/// current value inside, with the label and the scale to its right.
struct RotorFSDialGaugeStyle: GaugeStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        let stroke = StrokeStyle(
            lineWidth: RotorFSMonitoringDial.lineWidth, lineCap: .round)
        return HStack(spacing: 12) {
            ZStack {
                Self.arc(to: 1).stroke(.quaternary, style: stroke)
                Self.arc(to: configuration.value).stroke(tint, style: stroke)
                configuration.currentValueLabel
            }
            .frame(
                width: RotorFSMonitoringDial.size,
                height: RotorFSMonitoringDial.size)
            VStack(alignment: .leading, spacing: 2) {
                configuration.label
                configuration.maximumValueLabel
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Three quarters of a circle at most, turned so its gap is at the
    /// bottom: a fraction of 0 starts at the lower left and 1 ends at the
    /// lower right.
    private static func arc(to fraction: Double) -> some Shape {
        Circle()
            .inset(by: RotorFSMonitoringDial.lineWidth / 2)
            .trim(from: 0, to: 0.75 * min(1, max(0, fraction)))
            .rotation(.degrees(135))
    }
}

/// The page's chart: the link's history with the scale written on the
/// trailing axis, the time ticks under the plot, a wash under each line,
/// and a readout of both rates at the sample under the pointer. Runs break
/// at a gap and an isolated sample is a dot, as in the sparklines. Write is
/// dashed, so the two lines are told apart without their colours, and
/// VoiceOver offers both through the chart descriptor, Audio Graphs
/// included, one series per run so a gap stays a gap.
struct RotorFSMonitoringChart: View {
    let points: [RotorFSPerformancePoint]
    let scale: Double
    let windowEndNanoseconds: UInt64
    let windowSeconds: UInt64
    /// The drawn sample nearest the pointer, by its timestamp; nil while
    /// the pointer is off the plot. The pointer moving within one
    /// sample's reach sets the same value, so the chart redraws only when
    /// the readout changes.
    @State private var hoveredNanoseconds: UInt64?
    /// The timestamp of the drawn sample the readout is pinned to, by a
    /// click or by the arrows moving a pinned readout. A pinned readout
    /// stays when the pointer leaves the plot and rides its sample as the
    /// chart scrolls; another click or Escape lets it go, and so does its
    /// sample leaving the range.
    @State private var pinnedNanoseconds: UInt64?
    /// Keyboard focus on the chart: Left and Right step the readout from
    /// sample to sample, so the readout does not need a pointer.
    @FocusState private var isFocused: Bool

    var body: some View {
        let window = Double(windowSeconds)
        let upper = max(scale, 1)
        let samples = RotorFSPerformanceHistoryGeometry.samples(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)
        let pinned = pinnedPoint
        let hovered = hoveredNanoseconds.flatMap { hovered in
            RotorFSPerformanceHistoryGeometry.runs(
                points: points, windowEndNanoseconds: windowEndNanoseconds,
                windowSeconds: windowSeconds)
                .joined().first { $0.sampledAtNanoseconds == hovered }
        }
        let selected = (pinned ?? hovered).map { point in
            (secondsAgo: -Double(windowEndNanoseconds - point.sampledAtNanoseconds)
                / 1_000_000_000,
             point: point)
        }
        Chart {
            ForEach(samples) { sample in
                AreaMark(
                    x: .value("Time", sample.secondsAgo),
                    y: .value("Rate", sample.value),
                    series: .value("Series", "\(sample.series)-\(sample.run)"),
                    stacking: .unstacked)
                    .foregroundStyle(Self.wash(sample.series))
                    .alignsMarkStylesWithPlotArea()
                    .interpolationMethod(.monotone)
                LineMark(
                    x: .value("Time", sample.secondsAgo),
                    y: .value("Rate", sample.value),
                    series: .value("Series", "\(sample.series)-\(sample.run)"))
                    .foregroundStyle(by: .value("Series", sample.series))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(
                        lineWidth: 2, lineJoin: .round,
                        dash: sample.series == "Write" ? [5, 3] : []))
                if sample.isSingleton {
                    PointMark(
                        x: .value("Time", sample.secondsAgo),
                        y: .value("Rate", sample.value))
                        .foregroundStyle(by: .value("Series", sample.series))
                        .symbolSize(24)
                }
            }
            if let selected {
                // The readout stands on the side of the rule with more
                // room, so it never covers the line it reads out.
                RuleMark(x: .value("Time", selected.secondsAgo))
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(
                        position: selected.secondsAgo < -window / 2
                            ? .trailing : .leading,
                        alignment: .top, spacing: 8,
                        overflowResolution: .init(
                            x: .fit(to: .chart), y: .fit(to: .chart))
                    ) {
                        readout(selected, isPinned: pinned != nil)
                    }
                PointMark(
                    x: .value("Time", selected.secondsAgo),
                    y: .value("Rate", selected.point.readBytesPerSecond))
                    .foregroundStyle(Color.blue)
                    .symbolSize(48)
                PointMark(
                    x: .value("Time", selected.secondsAgo),
                    y: .value("Rate", selected.point.writeBytesPerSecond))
                    .foregroundStyle(Color.purple)
                    .symbolSize(48)
            }
        }
        .chartForegroundStyleScale(["Read": Color.blue, "Write": Color.purple])
        .chartLegend(.hidden)
        .chartXScale(domain: -window...0)
        .chartYScale(domain: 0...upper)
        // The oldest label starts at the plot's leading edge and "now"
        // ends at its trailing one, so neither hangs off the plot.
        .chartXAxis {
            AxisMarks(values: RotorFSPerformanceHistoryGeometry
                .timeTicks(windowSeconds: windowSeconds).map { -$0 }
            ) { value in
                let secondsAgo = -(value.as(Double.self) ?? 0)
                // Solid, as the value axis's lines are, and fainter than
                // them: the rates are what the grid is for.
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color.primary.opacity(0.1))
                AxisValueLabel(
                    anchor: secondsAgo >= window
                        ? .topLeading : secondsAgo <= 0 ? .topTrailing : .top
                ) {
                    Text(RotorFSPerformanceHistoryGeometry.axisLabel(
                        secondsAgo: secondsAgo, windowSeconds: windowSeconds))
                }
            }
        }
        .chartYAxis {
            AxisMarks(
                position: .trailing,
                values: RotorFSPerformanceUnits.axisTicks(scale: upper)
            ) { value in
                AxisGridLine()
                AxisValueLabel {
                    Text(RotorFSPerformanceUnits.axisRate(
                        value.as(Double.self) ?? 0))
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let location) = phase else {
                            hoveredNanoseconds = nil
                            return
                        }
                        hoveredNanoseconds = sample(
                            at: location, proxy: proxy, geometry: geometry)
                    }
                    // A click pins the readout to the sample under it, and
                    // a click while it is pinned lets it go. The click
                    // focuses the chart, so Escape and the arrows reach
                    // the pin.
                    .onTapGesture { location in
                        isFocused = true
                        pinnedNanoseconds = pinnedNanoseconds == nil
                            ? sample(at: location, proxy: proxy, geometry: geometry)
                            : nil
                    }
            }
        }
        .focusable()
        .focused($isFocused)
        .onMoveCommand { direction in step(direction) }
        // Space or Return does what a click does, so a pin needs no
        // pointer: it pins the sample the arrows chose, or lets a pin go.
        .onKeyPress(keys: [.space, .return]) { _ in
            togglePin()
            return .handled
        }
        .onExitCommand {
            pinnedNanoseconds = nil
            hoveredNanoseconds = nil
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { hoveredNanoseconds = nil }
        }
        // The pin lets go once its sample has left the range, rather
        // than coming back if a longer range is chosen later, and holds
        // while a newly chosen range is still loading.
        .onChange(of: windowEndNanoseconds) { followPin() }
        .onChange(of: windowSeconds) { followPin() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(windowSeconds == 60
            ? RotorFSPerformanceHistoryGeometry.accessibilityLabel
            : windowSeconds >= 3600
                ? "Read and write transfer-rate history for the last hour"
                : "Read and write transfer-rate history for the last \(windowSeconds / 60) minutes")
        // The readout the eye reads, pinned or chosen with the arrows,
        // leads the value, so VoiceOver hears which sample is shown and
        // whether it is held.
        .accessibilityValue(
            (selected.map { "\(pinned == nil ? "Showing" : "Pinned") \(Self.readoutSentence($0.point, windowEndNanoseconds: windowEndNanoseconds)). " } ?? "") +
            (windowSeconds > 60 ? "Sampled peaks. " : "") +
            RotorFSPerformanceHistoryGeometry.accessibilityValue(for: points))
        .accessibilityChartDescriptor(ChartDescriptor(
            series: RotorFSPerformanceHistoryGeometry.accessibilitySeries(
                points: points, windowEndNanoseconds: windowEndNanoseconds,
                windowSeconds: windowSeconds),
            windowSeconds: window, upper: upper))
    }

    /// The chart as VoiceOver's chart rotor and Audio Graphs read it:
    /// seconds before now against the rate, one series per run and
    /// direction, so the gaps the drawing leaves stay gaps.
    private struct ChartDescriptor: AXChartDescriptorRepresentable {
        let series: [RotorFSPerformanceHistoryGeometry.AccessibilitySeries]
        let windowSeconds: Double
        let upper: Double

        func makeChartDescriptor() -> AXChartDescriptor {
            let time = AXNumericDataAxisDescriptor(
                title: "Time", range: -windowSeconds...0,
                gridlinePositions: []
            ) { value in
                RotorFSPerformanceHistoryGeometry.sampleAge(secondsAgo: -value)
            }
            let rate = AXNumericDataAxisDescriptor(
                title: "Transfer rate", range: 0...upper,
                gridlinePositions: []
            ) { value in
                RotorFSPerformanceUnits.rate(value)
            }
            let range = windowSeconds >= 3600 ? "hour"
                : windowSeconds <= 60 ? "minute"
                : "\(Int(windowSeconds / 60)) minutes"
            return AXChartDescriptor(
                title: "Transfer history",
                summary: "Line chart of read and write speed over the last \(range), from 0 to \(RotorFSPerformanceUnits.axisRate(upper)). Read is solid, write is dashed.",
                xAxis: time, yAxis: rate, additionalAxes: [],
                series: series.map { part in
                    AXDataSeriesDescriptor(
                        name: part.name, isContinuous: part.isContinuous,
                        dataPoints: zip(part.secondsAgo, part.rates).map {
                            AXDataPoint(x: $0, y: $1)
                        })
                })
        }

        /// The chart keeps its identity while its samples move every
        /// second and while the range changes, so the descriptor
        /// VoiceOver already holds is brought up to date rather than left
        /// with the first second it saw.
        func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
            let current = makeChartDescriptor()
            descriptor.title = current.title
            descriptor.summary = current.summary
            descriptor.xAxis = current.xAxis
            descriptor.yAxis = current.yAxis
            descriptor.series = current.series
        }
    }

    /// A line's wash: its colour at the top of the plot, gone by zero.
    private static func wash(_ series: String) -> LinearGradient {
        let tint = series == "Read" ? Color.blue : Color.purple
        return LinearGradient(
            colors: [tint.opacity(0.26), tint.opacity(0)],
            startPoint: .top, endPoint: .bottom)
    }

    /// The drawn sample the pin holds, while it is still in the range.
    private var pinnedPoint: RotorFSPerformancePoint? {
        pinnedNanoseconds.flatMap { pinned in
            RotorFSPerformanceHistoryGeometry.pinnedPoint(
                at: pinned, in: points,
                windowEndNanoseconds: windowEndNanoseconds,
                windowSeconds: windowSeconds)
        }
    }

    private func followPin() {
        pinnedNanoseconds = pinnedNanoseconds.flatMap { pinned in
            RotorFSPerformanceHistoryGeometry.followedPin(
                pinned, in: points,
                windowEndNanoseconds: windowEndNanoseconds,
                windowSeconds: windowSeconds)
        }
    }

    /// The timestamp of the drawn sample nearest a point on the chart, or
    /// nil off the plot.
    private func sample(
        at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy
    ) -> UInt64? {
        guard let plotFrame = proxy.plotFrame,
              geometry[plotFrame].contains(location),
              let secondsAgo = proxy.value(
                atX: location.x - geometry[plotFrame].minX,
                as: Double.self) else { return nil }
        return RotorFSPerformanceHistoryGeometry
            .nearestPoint(
                to: -secondsAgo, in: points,
                windowEndNanoseconds: windowEndNanoseconds,
                windowSeconds: windowSeconds)?
            .sampledAtNanoseconds
    }

    /// Space or Return: a pinned readout lets go; otherwise the sample the
    /// readout shows is pinned — the one the arrows or the pointer chose,
    /// or the newest when it shows none.
    /// The keyboard's press is announced, since the pin glyph is all the
    /// eye gets to say it happened.
    ///
    /// A pin is released by the stored instant, not the drawn sample: while
    /// a newly chosen range loads, the pin is held with nothing drawn for
    /// it, and the press still lets it go and says so.
    private func togglePin() {
        guard pinnedNanoseconds == nil else {
            pinnedNanoseconds = nil
            AccessibilityNotification.Announcement("Readout released").post()
            return
        }
        let drawn = Array(RotorFSPerformanceHistoryGeometry.runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds).joined())
        let shown = hoveredNanoseconds.flatMap { hovered in
            drawn.first { $0.sampledAtNanoseconds == hovered }
        } ?? drawn.last
        pinnedNanoseconds = shown?.sampledAtNanoseconds
        if let shown {
            AccessibilityNotification.Announcement(
                "Pinned \(Self.readoutSentence(shown, windowEndNanoseconds: windowEndNanoseconds))"
            ).post()
        }
    }

    /// The readout as words: its age and both rates, as the readout draws
    /// them.
    private static func readoutSentence(
        _ point: RotorFSPerformancePoint, windowEndNanoseconds: UInt64
    ) -> String {
        let age = RotorFSPerformanceHistoryGeometry.sampleAge(
            secondsAgo: Double(windowEndNanoseconds - point.sampledAtNanoseconds)
                / 1_000_000_000)
        return "\(age), read \(RotorFSPerformanceUnits.rate(point.readBytesPerSecond)), write \(RotorFSPerformanceUnits.rate(point.writeBytesPerSecond))"
    }

    /// Left and Right from the keyboard: the readout moves to the drawn
    /// sample before or after the one it shows, and starts at the newest.
    /// A pinned readout moves and stays pinned.
    private func step(_ direction: MoveCommandDirection) {
        let drawn = Array(RotorFSPerformanceHistoryGeometry.runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds).joined())
        guard !drawn.isEmpty else { return }
        let pinned = pinnedPoint
        let current = (pinned?.sampledAtNanoseconds ?? hoveredNanoseconds)
            .flatMap { shown in
                drawn.firstIndex { $0.sampledAtNanoseconds == shown }
            }
        let index: Int
        switch direction {
        case .left: index = current.map { max(0, $0 - 1) } ?? drawn.count - 1
        case .right: index = current.map { min(drawn.count - 1, $0 + 1) } ?? drawn.count - 1
        default: return
        }
        if pinned != nil {
            pinnedNanoseconds = drawn[index].sampledAtNanoseconds
        } else {
            hoveredNanoseconds = drawn[index].sampledAtNanoseconds
        }
    }

    private func readout(
        _ selected: (secondsAgo: Double, point: RotorFSPerformancePoint),
        isPinned: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // A pinned readout wears a pin, so a readout that stays when
            // the pointer leaves reads as held rather than stuck.
            HStack(spacing: 4) {
                if isPinned {
                    Image(systemName: "pin.fill")
                        .imageScale(.small)
                }
                Text(RotorFSPerformanceHistoryGeometry.sampleAge(
                    secondsAgo: -selected.secondsAgo))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 3) {
                GridRow {
                    RotorFSLineSwatch(tint: .blue, isDashed: false)
                    Text("Read").foregroundStyle(.secondary)
                    Text(RotorFSPerformanceUnits.rate(
                        selected.point.readBytesPerSecond))
                }
                GridRow {
                    RotorFSLineSwatch(tint: .purple, isDashed: true)
                    Text("Write").foregroundStyle(.secondary)
                    Text(RotorFSPerformanceUnits.rate(
                        selected.point.writeBytesPerSecond))
                }
            }
            .font(.callout)
            .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).strokeBorder(.separator)
        }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }
}
