import Accessibility
import AppKit
import Charts
import SwiftUI

/// The link's activity: the aggregate, the split it aggregates under it,
/// then what this Mac's folders are serving. Its toolbar carries the time
/// range, the one control that is this page's alone, before the Share
/// Folder… every page carries; the toolbar's switcher and the View menu
/// reach the page itself.
///
/// The page promises no sum. The aggregate is the link's and the rows
/// under "By Mac" are what each Mac owns; a folder two or more Macs have
/// open at once belongs to no one Mac, and the current part of that
/// remainder is the one row under "Used by two or more computers".
struct RotorFSMonitoringView: View {
    /// What the sessions table lists, as the header over it.
    static let sessionsCaption = "Using folders on this Mac now"
    /// The columns the sessions table draws, and their ideal widths.
    /// Everything a session carries is four cells and not six: there is no
    /// start time and no per-session byte count.
    static let sessionColumns: [(title: String, width: CGFloat?)] = [
        ("Folder", 200), ("Mac", 200), ("Access", 160), ("Link", nil),
    ]
    /// The gauges' column: a gauge with its direction and its reference
    /// under it, and no wider, so the chart keeps the rest of the card.
    static let dialColumnWidth: CGFloat = 150
    /// The band the gauges and the chart share: two gauges one above the
    /// other, and the chart's plot with its time labels under it. The
    /// chart is the page's reason to exist, so it takes the height and
    /// the sessions card waits below the window's edge for a scroll.
    static let chartHeight: CGFloat = 286
    /// The table does not scroll inside the page: it is as tall as its
    /// header and rows, so the page's own scroll is the only one.
    static let sessionHeaderHeight: CGFloat = 28
    static let sessionRowHeight: CGFloat = 24
    /// A row's three trailing columns are fixed, so the numbers line up
    /// down the card whatever a Mac is called.
    static let rateColumn: CGFloat = 104
    static let bytesColumn: CGFloat = 190

    @Bindable var model: RotorFSPerformanceModel
    /// The range is the reader's choice and outlives the window: the
    /// window does not restore its scene, so scene storage forgot it at
    /// every reopen.
    @AppStorage(Self.rangeKey) private var seconds = 60
    /// Where the range is kept, for the View menu's copy of the command.
    static let rangeKey = "RotorFSMonitoringRangeSeconds"
    @State private var sessionOrder = [RotorFSSessionOrder(column: .folder)]
    @State private var selectedSessions = Set<RotorFSSessionRow.ID>()
    @Environment(\.rotorFSLinkColors) private var linkColors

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
                // Each gauge fills towards the most its own direction
                // reached in the range shown, and says so under it. On
                // the chart's shared axis a write of 200 MB/s beside a
                // read of 7 GB/s would fill a sliver of its ring.
                VStack(spacing: 0) {
                    RotorFSMonitoringDial(
                        title: "Read", systemImage: "arrow.down",
                        value: model.readBytesPerSecond,
                        peak: peak(\.readBytesPerSecond),
                        tint: linkColors.read)
                    Spacer(minLength: 8)
                    RotorFSMonitoringDial(
                        title: "Write", systemImage: "arrow.up",
                        value: model.writeBytesPerSecond,
                        peak: peak(\.writeBytesPerSecond),
                        tint: linkColors.write, isDashed: true)
                }
                .frame(width: Self.dialColumnWidth)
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
        .rotorFSCard()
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
                RotorFSCardCaption("Used by two or more computers")
                sharedRow(shared)
            }
            // Under the rows it explains, and only while there is some:
            // the aggregate above them can hold bytes no row claims.
            if store.snapshot.sharedFolderRow != nil ||
                model.unattributedRate != .zero {
                Text("Traffic that no single Mac owns counts only in the total above.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .rotorFSCard()
    }

    /// The most one direction reached in the range shown, which is what
    /// its gauge fills towards; nil until the range's history has loaded.
    private func peak(
        _ rate: KeyPath<RotorFSPerformancePoint, Double>
    ) -> Double? {
        selectedHistory?.link.points.map { $0[keyPath: rate] }.max()
    }

    /// Whether the chart has a hole in it: more than one run of samples
    /// in the range. The sentence about gaps is drawn only then.
    private var historyHasGaps: Bool {
        guard let history = selectedHistory else { return false }
        return RotorFSPerformanceHistoryGeometry.runs(
            points: history.link.points,
            windowEndNanoseconds: history.endNanoseconds,
            windowSeconds: UInt64(seconds)).count > 1
    }

    /// The ranges the Time Range menu offers, in seconds.
    static let ranges = [60, 300, 600, 1800, 3600]

    /// A range as the menu names it: "1 minute", "10 minutes", "1 hour".
    static func rangeTitle(_ seconds: Int) -> LocalizedStringKey {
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
                Text("\(RotorFSPerformanceUnits.compactBytes(history.link.readBytes)) read and \(RotorFSPerformanceUnits.compactBytes(history.link.writtenBytes)) written in \(rangePhrase).")
            } else {
                if case .stale = model.state {
                    Text("History unavailable. Waiting for RotorFS’s background service…")
                } else {
                    Text("Loading history…")
                }
            }
            // A note is drawn where it applies and nowhere else: a range
            // longer than a minute is sampled, and a chart with a hole in
            // it has a hole in its totals too.
            if seconds > 60 { Text("Chart shows sampled peaks.") }
            if historyHasGaps {
                Text("Gaps are times RotorFS has no history for, and the totals leave them out.")
            }
        }
        .font(.subheadline)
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

    /// One row per Mac the model attributes bytes to, in the order the
    /// Connections view's Other Macs list has them. A disconnected Mac remains
    /// while the selected range still contains its attributed history.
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
        ("Read \(RotorFSPerformanceUnits.compactBytes(read))",
         "Written \(RotorFSPerformanceUnits.compactBytes(written))")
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
            [row.title, "serving \(row.macCount) computers"], rate: rate))
        .accessibilityIdentifier("monitoring-shared-row")
    }

    private func ratePair(_ rate: RotorFSPerformanceRate) -> some View {
        HStack(spacing: 0) {
            RotorFSRatePair(series: .read, rate: rate.readBytesPerSecond)
                .frame(width: Self.rateColumn, alignment: .leading)
            RotorFSRatePair(series: .write, rate: rate.writeBytesPerSecond)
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
            // The header says what the table lists, so nothing has to
            // say it again under the table.
            RotorFSCardCaption(Self.sessionsCaption)
            table
        }
        .rotorFSCard()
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

/// One direction's live rate as a gauge: three quarters of a ring from the
/// lower left round to the lower right, with the rate in its middle and the
/// direction and the gauge's reference under it.
///
/// The ring fills towards the most this direction reached in the range
/// shown, and the line under it says so: "of 18.1 GB/s peak". The chart's
/// axis is a round number over both directions, so as the gauge's scale it
/// would read as a limit the link does not have and leave the smaller
/// direction a dot. Before the range's history has loaded, and
/// while the direction has moved nothing in it, the ring is empty and the
/// line says so instead.
struct RotorFSMonitoringDial: View {
    static let size: CGFloat = 104
    static let lineWidth: CGFloat = 9

    let title: String
    let systemImage: String
    let value: Double
    /// The most this direction reached in the range shown; nil while the
    /// range has no history to say.
    let peak: Double?
    let tint: Color
    /// Whether this direction's line in the chart is dashed: write's is.
    var isDashed = false

    /// What the ring fills towards: the range's peak, or the rate itself
    /// when it has just passed a peak the history has not caught up with.
    private var reference: Double { max(peak ?? 0, value) }

    /// The line under the direction: what a full ring would be. Nil
    /// while the range's history has not loaded — the card says that once,
    /// under the chart, and a peak named before it is known would be the
    /// rate's own echo.
    static func referenceLine(peak: Double?, value: Double) -> String? {
        guard let peak else { return nil }
        let reference = max(peak, value)
        guard reference > 0 else { return "Nothing in this range" }
        return "of \(RotorFSPerformanceUnits.compactRate(reference)) peak"
    }

    var body: some View {
        let parts = RotorFSPerformanceUnits.compactRateParts(value)
        // Empty until the range's history says what full is: the rate
        // against itself would be a full ring at every rate.
        Gauge(
            value: peak == nil ? 0 : min(value, reference),
            in: 0...max(reference, 1)
        ) {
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
                Text(parts.value)
                    .font(.system(.title, design: .rounded, weight: .semibold))
                Text(parts.unit).font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
        } minimumValueLabel: {
            // Gauge wants both ends; the gauge draws only the reference.
            Text("0")
        } maximumValueLabel: {
            // A space holds the line's place while there is nothing to
            // say, so the gauges do not move when the history arrives.
            Text(Self.referenceLine(peak: peak, value: value) ?? " ")
        }
        .gaugeStyle(RotorFSDialGaugeStyle(tint: tint))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) speed")
        .accessibilityValue(
            [RotorFSPerformanceUnits.compactRate(value),
             Self.referenceLine(peak: peak, value: value)]
                .compactMap { $0 }.joined(separator: ", "))
    }
}

/// The gauge's drawing: the ring's track, the filled part of it and the
/// current value inside, with the direction and the reference under it.
struct RotorFSDialGaugeStyle: GaugeStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        let stroke = StrokeStyle(
            lineWidth: RotorFSMonitoringDial.lineWidth, lineCap: .round)
        return VStack(spacing: 2) {
            ZStack {
                Self.arc(to: 1).stroke(.quaternary, style: stroke)
                Self.arc(to: configuration.value).stroke(tint, style: stroke)
                configuration.currentValueLabel
            }
            .frame(
                width: RotorFSMonitoringDial.size,
                height: RotorFSMonitoringDial.size)
            configuration.label
                // The ring is open at the bottom, and the direction sits
                // in the opening.
                .padding(.top, -10)
            configuration.maximumValueLabel
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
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
    /// Whether the chart can hold keyboard focus yet: at once where Tab
    /// moves between controls (Keyboard Navigation in System Settings),
    /// and otherwise only once it has been clicked. It is the one
    /// focusable view on the page, so without this a window that opens on
    /// Monitoring would give it the focus, and draw the focus ring round
    /// the chart, before anyone has touched it.
    @State private var takesFocus = NSApplication.shared.isFullKeyboardAccessEnabled
    @Environment(\.rotorFSLinkColors) private var linkColors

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
                    .foregroundStyle(wash(sample.series))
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
                    .foregroundStyle(linkColors.read)
                    .symbolSize(48)
                PointMark(
                    x: .value("Time", selected.secondsAgo),
                    y: .value("Rate", selected.point.writeBytesPerSecond))
                    .foregroundStyle(linkColors.write)
                    .symbolSize(48)
            }
        }
        .chartForegroundStyleScale(
            ["Read": linkColors.read, "Write": linkColors.write])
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
                        // Focus on the next turn: the chart only becomes
                        // focusable once this change is drawn.
                        takesFocus = true
                        Task { @MainActor in isFocused = true }
                        pinnedNanoseconds = pinnedNanoseconds == nil
                            ? sample(at: location, proxy: proxy, geometry: geometry)
                            : nil
                    }
            }
        }
        .focusable(takesFocus)
        .focused($isFocused)
        // Keyboard Navigation is switched in System Settings, so RotorFS
        // is in the background when it changes.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            if NSApplication.shared.isFullKeyboardAccessEnabled {
                takesFocus = true
            }
        }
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
    private func wash(_ series: String) -> LinearGradient {
        let tint = series == "Read" ? linkColors.read : linkColors.write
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
                    RotorFSLineSwatch(tint: linkColors.read, isDashed: false)
                    Text("Read").foregroundStyle(.secondary)
                    Text(RotorFSPerformanceUnits.rate(
                        selected.point.readBytesPerSecond))
                }
                GridRow {
                    RotorFSLineSwatch(tint: linkColors.write, isDashed: true)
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

// MARK: - Rates

/// One of the two things a link carries. The arrow, its colour, the word
/// and what VoiceOver says of a rate are one decision wherever RotorFS
/// prints one.
enum RotorFSRateSeries: Sendable {
    case read
    case write

    var systemImage: String { self == .read ? "arrow.down" : "arrow.up" }
    func tint(_ colors: RotorFSLinkColors) -> Color {
        self == .read ? colors.read : colors.write
    }
    var title: String { self == .read ? "Read" : "Write" }
    var spokenPrefix: String { self == .read ? "Reading" : "Writing" }
}

/// "↓ 5.63 GB/s": the arrow in the series colour, the number in tabular
/// digits, in the compact form the menu's Mac line uses too. Drawn down
/// Monitoring's By Mac rows.
struct RotorFSRatePair: View {
    let series: RotorFSRateSeries
    let rate: Double
    @Environment(\.rotorFSLinkColors) private var colors

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: series.systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(series.tint(colors))
                .accessibilityHidden(true)
            Text(RotorFSPerformanceUnits.compactRate(rate))
                .font(.callout.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(series.spokenPrefix) \(RotorFSPerformanceUnits.compactRate(rate))")
    }
}
