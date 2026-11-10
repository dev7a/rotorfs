import SwiftUI

/// The link's telemetry as the window draws it: the display state's dot
/// and name, the history geometry the Monitoring chart plots from, and the
/// sparkline the Map's link and the Monitoring rows draw.
extension RotorFSPerformanceDisplayState {
    /// The status-dot color every performance surface shares.
    var tint: Color {
        switch self {
        case .active: return .green
        case .idle: return .green
        case .unavailable: return .red
        case .stale: return .orange
        default: return .secondary
        }
    }

    /// The one- or two-word name of the state, without its detail.
    var shortTitle: String {
        switch self {
        case .loading: return "Loading…"
        case .active: return "Transferring"
        case .idle: return "Idle"
        case .disconnected: return "Disconnected"
        case .unavailable: return "Unavailable"
        case .stale: return "Data stale"
        }
    }
}

extension RotorFSPerformanceModel {
    /// "<title> · <link>" while the link's state is known — the transport
    /// when connected, `resuming` while nothing is connected and a folder's
    /// connection is being resumed, "Not connected" otherwise — and the
    /// state itself while telemetry is loading, unavailable, or stale. The
    /// Monitoring card's state line.
    func linkTitle(named title: String, resuming: String? = nil) -> String {
        if let resuming = resumeWord(resuming) {
            return "\(title) · \(resuming)"
        }
        switch state {
        case .active, .idle, .disconnected:
            return "\(title) · \(transportShortTitle)"
        case .loading, .unavailable, .stale:
            return "\(title) · \(state.shortTitle)"
        }
    }

    /// `resuming` where the state line would otherwise say "Not
    /// connected": a resume ends the session before the next one is up,
    /// and the link is coming back, as the folder's row says, rather than
    /// down. nil while the link carries anything, or while telemetry is
    /// loading, unavailable, or stale and the line names that instead.
    func resumeWord(_ resuming: String?) -> String? {
        guard transports.isEmpty else { return nil }
        switch state {
        case .active, .idle, .disconnected: return resuming
        case .loading, .unavailable, .stale: return nil
        }
    }
}

@MainActor
struct RotorFSPerformanceHistoryGeometry {
    /// Samples further apart than this start a new run. The unobserved
    /// poller samples every `unobservedCheckSeconds`, so a surface that
    /// reopens onto that history sees a line, not a row of dots. Downtime
    /// shorter than this does not hide inside a run: the model marks the
    /// first point of each new epoch, and a run breaks there too.
    static let gapNanoseconds =
        (RotorFSPerformanceModel.unobservedCheckSeconds + 1) * 1_000_000_000

    static let accessibilityLabel =
        "Read and write transfer-rate history for the last 60 seconds"

    /// The latest read and write rates, as every history view announces
    /// them.
    static func accessibilityValue(
        for points: [RotorFSPerformancePoint]
    ) -> String {
        "Read \(RotorFSPerformanceUnits.rate(points.last?.readBytesPerSecond ?? 0)); write \(RotorFSPerformanceUnits.rate(points.last?.writeBytesPerSecond ?? 0))"
    }

    /// The time-axis label for a tick `secondsAgo` before the window end:
    /// "60 s ago", "30 s", "now" for the minute, and whole minutes for a
    /// longer window — "10 min ago", "4 min", "now". The oldest tick says
    /// "ago" so the axis reads as a span and not as durations.
    static func axisLabel(
        secondsAgo: Double, windowSeconds: UInt64
    ) -> String {
        guard secondsAgo > 0 else { return "now" }
        let text = windowSeconds > 60
            ? "\(Int((secondsAgo / 60).rounded())) min"
            : "\(Int(secondsAgo)) s"
        return secondsAgo >= Double(windowSeconds) ? "\(text) ago" : text
    }

    /// The Monitoring chart's time ticks, oldest first, in seconds before
    /// the window's end: the smallest round step that cuts the window into
    /// at most six — 15 s for the minute, 1 min for five, 10 min for the
    /// hour.
    static func timeTicks(windowSeconds: UInt64) -> [Double] {
        let window = Double(windowSeconds)
        let step = [15.0, 30, 60, 120, 300, 600, 900, 1800]
            .first { window / $0 <= 6 } ?? window
        return Array(stride(from: window, through: 0, by: -step))
    }

    /// How long before the window's end a sample the pointer is over was
    /// taken: "now", "4 s ago", "12 min ago".
    nonisolated static func sampleAge(secondsAgo: Double) -> String {
        let seconds = Int(secondsAgo.rounded())
        if seconds <= 0 { return "now" }
        if seconds < 120 { return "\(seconds) s ago" }
        return "\(Int((secondsAgo / 60).rounded())) min ago"
    }

    /// The drawn point nearest a time `secondsAgo` before the window's
    /// end, for the Monitoring chart's pointer readout. Only points the
    /// runs keep are candidates, so the readout never names a sample the
    /// lines leave out; the earlier of two equally near points wins.
    static func nearestPoint(
        to secondsAgo: Double, in points: [RotorFSPerformancePoint],
        windowEndNanoseconds: UInt64, windowSeconds: UInt64
    ) -> RotorFSPerformancePoint? {
        runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)
            .joined()
            .min { first, second in
                let distance = { (point: RotorFSPerformancePoint) in
                    abs(Double(windowEndNanoseconds - point.sampledAtNanoseconds)
                        / 1_000_000_000 - secondsAgo)
                }
                return distance(first) < distance(second)
            }
    }

    /// The drawn point a pinned readout shows. A minute's points are the
    /// samples themselves, so it is the pinned sample exactly. A longer
    /// range's bin carries its last sample's timestamp, so it is the point
    /// of the bin holding the instant, at or after it, and the newest bin
    /// keeps its pin as samples join it and its timestamp moves on. Never
    /// a later sample or bin: the oldest one can leave the projection a
    /// moment before its instant leaves the window, and a pin that moved
    /// on to the next would creep forward instead of letting go. Nil while
    /// no point is drawn for it, and once the instant has left the window.
    static func pinnedPoint(
        at pinnedNanoseconds: UInt64, in points: [RotorFSPerformancePoint],
        windowEndNanoseconds: UInt64, windowSeconds: UInt64
    ) -> RotorFSPerformancePoint? {
        guard pinnedNanoseconds <= windowEndNanoseconds,
              windowEndNanoseconds - pinnedNanoseconds <=
                windowSeconds * 1_000_000_000 else { return nil }
        let bin = RotorFSPerformanceModel.displayBinNanoseconds(
            seconds: windowSeconds)
        return runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)
            .joined().first { point in
                guard let bin else {
                    return point.sampledAtNanoseconds == pinnedNanoseconds
                }
                return point.sampledAtNanoseconds >= pinnedNanoseconds &&
                    point.sampledAtNanoseconds / bin == pinnedNanoseconds / bin
            }
    }

    /// Where a pin stands once the window or the range has moved: on its
    /// point's timestamp, so a pin on a filling bin follows the bin and
    /// lets go exactly when the bin leaves the window; where it was while
    /// nothing is drawn there, as while a newly chosen range is loading;
    /// and nil, let go, once the instant is older than the window.
    static func followedPin(
        _ pinnedNanoseconds: UInt64, in points: [RotorFSPerformancePoint],
        windowEndNanoseconds: UInt64, windowSeconds: UInt64
    ) -> UInt64? {
        guard pinnedNanoseconds > windowEndNanoseconds ||
                windowEndNanoseconds - pinnedNanoseconds <=
                    windowSeconds * 1_000_000_000 else { return nil }
        return pinnedPoint(
            at: pinnedNanoseconds, in: points,
            windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)?.sampledAtNanoseconds
            ?? pinnedNanoseconds
    }

    /// The chart's marks: each point of each run as a read sample and a
    /// write sample, at its age before the window's end, with the run it
    /// belongs to so a line breaks where the run does.
    static func samples(
        points: [RotorFSPerformancePoint], windowEndNanoseconds: UInt64,
        windowSeconds: UInt64
    ) -> [RotorFSPerformanceHistorySample] {
        var result: [RotorFSPerformanceHistorySample] = []
        let runs = runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)
        for (runIndex, run) in runs.enumerated() {
            for point in run {
                let age = Double(windowEndNanoseconds - point.sampledAtNanoseconds)
                    / 1_000_000_000
                for (series, value) in [
                    ("Read", point.readBytesPerSecond),
                    ("Write", point.writeBytesPerSecond),
                ] {
                    result.append(RotorFSPerformanceHistorySample(
                        id: "\(series)-\(point.sampledAtNanoseconds)",
                        run: runIndex, series: series, secondsAgo: -age,
                        value: value, isSingleton: run.count == 1))
                }
            }
        }
        return result
    }

    /// One direction of one run, as VoiceOver's chart rotor and Audio
    /// Graphs read it: seconds before the window end against the rate.
    struct AccessibilitySeries: Equatable {
        let name: String
        let isContinuous: Bool
        let secondsAgo: [Double]
        let rates: [Double]
    }

    /// The chart's lines as accessibility series: one per run and
    /// direction, so a gap the drawing breaks at is not interpolated over
    /// by Audio Graphs. A history of one run is `Read` and `Write`; more
    /// runs are numbered in time order, read first. A run of one sample is
    /// a dot on the chart and a discrete point here.
    static func accessibilitySeries(
        points: [RotorFSPerformancePoint], windowEndNanoseconds: UInt64,
        windowSeconds: UInt64 = 60
    ) -> [AccessibilitySeries] {
        let parts = runs(
            points: points, windowEndNanoseconds: windowEndNanoseconds,
            windowSeconds: windowSeconds)
        let directions: [(String, KeyPath<RotorFSPerformancePoint, Double>)] = [
            ("Read", \.readBytesPerSecond), ("Write", \.writeBytesPerSecond),
        ]
        return directions.flatMap { name, rate in
            parts.enumerated().map { index, run in
                AccessibilitySeries(
                    name: parts.count == 1
                        ? name : "\(name), part \(index + 1) of \(parts.count)",
                    isContinuous: run.count > 1,
                    secondsAgo: run.map {
                        -Double(windowEndNanoseconds - $0.sampledAtNanoseconds)
                            / 1_000_000_000
                    },
                    rates: run.map { $0[keyPath: rate] })
            }
        }
    }

    /// Splits the points inside the history window into runs of contiguous
    /// samples. Minute histories split at gaps longer than one missed
    /// unobserved check; reduced histories carry gaps in their epoch markers.
    /// A point that begins an epoch starts a new run: a link that dropped
    /// and returned between two unobserved checks is two runs, not one
    /// line across the time it was gone.
    static func runs(
        points: [RotorFSPerformancePoint], windowEndNanoseconds: UInt64,
        windowSeconds: UInt64 = 60
    ) -> [[RotorFSPerformancePoint]] {
        let windowNanoseconds = windowSeconds * 1_000_000_000
        // Reduced bins carry raw gaps in beginsEpoch. Their representative
        // timestamps can drift with sampling cadence without a real gap.
        guard windowEndNanoseconds > 0, windowNanoseconds > 0 else { return [] }
        let windowStart = windowEndNanoseconds >= windowNanoseconds
            ? windowEndNanoseconds - windowNanoseconds : 0
        var result: [[RotorFSPerformancePoint]] = []
        var run: [RotorFSPerformancePoint] = []
        var previousTimestamp: UInt64?
        for point in points {
            let timestamp = point.sampledAtNanoseconds
            guard timestamp >= windowStart,
                  timestamp <= windowEndNanoseconds else { continue }
            if let previousTimestamp,
               point.beginsEpoch ||
                timestamp < previousTimestamp ||
                (windowSeconds == 60 &&
                    timestamp - previousTimestamp >= Self.gapNanoseconds) {
                if !run.isEmpty { result.append(run) }
                run = []
            }
            run.append(point)
            previousTimestamp = timestamp
        }
        if !run.isEmpty { result.append(run) }
        return result
    }

    static func segments(
        points: [RotorFSPerformancePoint],
        value: KeyPath<RotorFSPerformancePoint, Double>,
        scale: Double, windowEndNanoseconds: UInt64,
        size: CGSize, windowSeconds: UInt64 = 60
    ) -> [[CGPoint]] {
        let windowNanoseconds = windowSeconds * 1_000_000_000
        guard scale > 0 else { return [] }
        let windowStart = windowEndNanoseconds >= windowNanoseconds
            ? windowEndNanoseconds - windowNanoseconds : 0
        return runs(points: points, windowEndNanoseconds: windowEndNanoseconds, windowSeconds: windowSeconds)
            .map { run in
                run.map { point in
                    let elapsed = point.sampledAtNanoseconds - windowStart
                    let x = size.width * CGFloat(
                        Double(elapsed) / Double(windowNanoseconds))
                    let fraction = min(1, max(0, point[keyPath: value] / scale))
                    let y = size.height * CGFloat(1 - fraction)
                    return CGPoint(x: x, y: y)
                }
            }
    }

    static func singletonMarkers(in segments: [[CGPoint]]) -> [CGPoint] {
        segments.compactMap { segment in
            segment.count == 1 ? segment[0] : nil
        }
    }
}

/// One series' value at one sampled time, as the Monitoring chart plots it.
struct RotorFSPerformanceHistorySample: Identifiable {
    let id: String
    let run: Int
    let series: String
    let secondsAgo: Double
    let value: Double
    let isSingleton: Bool
}

// MARK: - The link's colours

// Here rather than with the rest of the Map's chrome: the history below
// draws the two series, and this file is everything it is built with.

/// The link's own colours, as one appearance draws them.
///
/// The cable, its node and the two series are the app's, taken from the
/// ring in its icon: cyan at This Mac, violet at the other. They are the
/// one place RotorFS does not follow the system accent — under Graphite a
/// grey cable beside grey tiles left the window with no colour at all,
/// and the link is what the window is about. Switches, selection and
/// folder tiles still follow the system.
///
/// Each colour has four values, for light and dark and for Increase
/// Contrast in both, and a view takes the set for its own appearance from
/// the environment (`\.rotorFSLinkColors`). Read and write never rely on
/// the colour alone: they differ by arrow and by dash wherever they are
/// drawn.
struct RotorFSLinkColors: Equatable, Sendable {
    /// The cable from This Mac to the other: its two ends and its middle.
    let cableStart: Color
    let cableMiddle: Color
    let cableEnd: Color
    /// The streak that travels a cable while bytes move, and how much of
    /// the line it covers at its middle. On a dark window nearly all of
    /// it, which reads as light on the cable; on a light one that would
    /// read as a gap in it, so the streak stops at half and the line
    /// stays whole.
    let cableHighlight: Color
    let cableHighlightStrength: Double
    /// The glyph on the node's disc: dark on the bright disc of a dark
    /// window, white on the deeper one of a light window.
    let nodeGlyph: Color
    /// The spine that joins several Macs' cables: structure, so quieter
    /// than a cable.
    let spine: Color
    /// The two series, wherever a rate or its history is drawn.
    let read: Color
    let write: Color

    var cable: [Color] { [cableStart, cableMiddle, cableEnd] }

    init(scheme: ColorScheme, contrast: ColorSchemeContrast) {
        let isDark = scheme == .dark
        let column = (isDark ? 1 : 0) + (contrast == .increased ? 2 : 0)
        // Light, dark, light with Increase Contrast, dark with it.
        func pick(_ values: [UInt32]) -> Color {
            let value = values[column]
            return Color(
                .sRGB,
                red: Double((value >> 16) & 0xFF) / 255,
                green: Double((value >> 8) & 0xFF) / 255,
                blue: Double(value & 0xFF) / 255)
        }
        cableStart = pick([0x0C9CC0, 0x4DE3FF, 0x007F9E, 0x8AEEFF])
        cableMiddle = pick([0x5B8DF0, 0x6FA8FF, 0x2F62D0, 0x9CC3FF])
        cableEnd = pick([0x7A64E8, 0x9B84FF, 0x5540C8, 0xBDADFF])
        cableHighlight = pick([0xFFFFFF, 0xEBF6FF, 0xFFFFFF, 0xFFFFFF])
        cableHighlightStrength = isDark ? 0.9 : 0.5
        nodeGlyph = pick([0xFFFFFF, 0x0F1633, 0xFFFFFF, 0x000A26])
        spine = pick([0x6C8FD8, 0x4F71A5, 0x4A6FC0, 0x86A8DC])
        read = pick([0x0A93B8, 0x4DE3FF, 0x006F8F, 0x8AEEFF])
        write = pick([0x6B52E0, 0xA995FF, 0x4F36C8, 0xC9BCFF])
    }
}

extension EnvironmentValues {
    /// The link's colours for the appearance this view is drawn under.
    var rotorFSLinkColors: RotorFSLinkColors {
        RotorFSLinkColors(scheme: colorScheme, contrast: colorSchemeContrast)
    }
}

/// The link's 60-second history as a shape rather than two strokes: a band
/// with a floor, each series a line over its own tint fading to nothing at
/// that floor, and a dot on the newest sample so a line ends at now instead
/// of somewhere in the middle. The runs are the Monitoring chart's — split at
/// a gap or an epoch boundary — and an isolated sample still draws as a dot.
struct RotorFSSparkline: View {
    /// Write's dash in a band this thin: short enough to read as dashed
    /// over a few points of line.
    static let writeDash: [CGFloat] = [3, 3.5]
    /// The band is 180 by 32. Four of those points are
    /// headroom above the peak line and three are the floor the drawing
    /// stands on, which leaves 25 to plot.
    static let defaultSize = CGSize(width: 180, height: 32)
    static let lineWidth: CGFloat = 1.5
    /// The baseline — zero, and the hairline drawn on it — sits 3 pt above
    /// the band's bottom edge: the newest sample's dot is centred on the
    /// baseline when its rate is zero, and its 2.5 pt radius has to end
    /// inside the canvas, which clips. Half a point of band is left under
    /// the dot.
    static let baselineInset: CGFloat = 3
    /// The 1 pt hairline the card rows' dividers draw, laid on the
    /// baseline: the band has a floor whether or not a sample stands on it.
    static let baselineWidth: CGFloat = 1
    /// The samples are held 3 pt in from either edge, which is the end
    /// dot's radius and a half, so the dot on the newest sample is whole.
    static let horizontalInset: CGFloat = 3
    /// Where a full-scale sample sits: 4 pt below the top edge, which
    /// clears the dot's 2.5 pt radius at the peak.
    static let peakInset: CGFloat = 4
    /// The dot on the newest sample of each series, larger than the
    /// singleton marker it may land on so the latest reading reads as the
    /// end of the line.
    static let endDotRadius: CGFloat = 2.5
    /// The area under a run: the series' colour at the height that run
    /// reached, gone by the baseline. The gradient spans the run and not
    /// the band, as the design does, so a quiet minute is still a
    /// legible wash and not a stain too faint to read.
    static let areaOpacity: Double = 0.28

    /// Zero, in canvas coordinates: the line the area closes on, and where
    /// the hairline is drawn.
    static func baselineY(in canvasSize: CGSize) -> CGFloat {
        canvasSize.height - baselineInset
    }

    let history: [RotorFSPerformancePoint]
    let windowSeconds: UInt64
    let windowEndNanoseconds: UInt64
    let scale: Double
    let size: CGSize
    /// What names this line to VoiceOver and to the view tests. The Map
    /// draws one sparkline per Mac card once more than one Mac is on the
    /// cable, and two elements cannot answer to one identifier, so each
    /// segment passes its own card's.
    let identifier: String
    @Environment(\.rotorFSLinkColors) private var colors

    /// Without a window end the last sample is "now"; without a scale the
    /// highest rate in the history fills the height.
    init(
        history: [RotorFSPerformancePoint],
        windowEndNanoseconds: UInt64? = nil,
        scale: Double? = nil,
        size: CGSize = defaultSize,
        identifier: String = "performance-sparkline",
        windowSeconds: UInt64 = 60
    ) {
        self.history = history
        self.windowSeconds = windowSeconds
        self.windowEndNanoseconds = windowEndNanoseconds
            ?? history.last?.sampledAtNanoseconds ?? 0
        self.scale = scale ?? max(1, history.reduce(0) {
            max($0, $1.readBytesPerSecond, $1.writeBytesPerSecond)
        })
        self.size = size
        self.identifier = identifier
    }

    init(model: RotorFSPerformanceModel, size: CGSize = defaultSize) {
        self.init(
            history: model.history,
            windowEndNanoseconds: model.historyWindowEndNanoseconds,
            scale: max(1, model.peakBytesPerSecond),
            size: size)
    }

    /// The chart geometry for one series, in the band's own coordinates:
    /// held in from either edge so the end dot is whole, from the peak
    /// line down to the baseline, which is zero and the floor at once.
    func plotSegments(
        value: KeyPath<RotorFSPerformancePoint, Double>, in canvasSize: CGSize
    ) -> [[CGPoint]] {
        let plot = CGSize(
            width: max(0, canvasSize.width - 2 * Self.horizontalInset),
            height: max(0, Self.baselineY(in: canvasSize) - Self.peakInset))
        return RotorFSPerformanceHistoryGeometry.segments(
            points: history, value: value, scale: scale,
            windowEndNanoseconds: windowEndNanoseconds, size: plot, windowSeconds: windowSeconds
        ).map { segment in
            segment.map {
                CGPoint(
                    x: $0.x + Self.horizontalInset,
                    y: $0.y + Self.peakInset)
            }
        }
    }

    /// Where a series' end dot goes: the newest sample in the window,
    /// which is the last point of the last run. Nil while the series has
    /// no sample at all, and then the band carries its baseline alone.
    static func endDot(in segments: [[CGPoint]]) -> CGPoint? {
        segments.last?.last
    }

    var body: some View {
        // Read here, where the environment is: the canvas draws with
        // the colours it is handed.
        let colors = colors
        Canvas { context, canvasSize in
            let baseline = Self.baselineY(in: canvasSize)
            // The floor, drawn first and drawn always: an empty history
            // leaves the band a hairline and nothing else, rather than a
            // blank rectangle where a minute should be.
            context.fill(
                Path(CGRect(
                    x: 0, y: baseline,
                    width: canvasSize.width, height: Self.baselineWidth)),
                with: .style(.separator))
            // Write, then read: the two washes overlap, and read's is
            // drawn over write's.
            // Write dashed, as the Monitoring chart draws it, so the two
            // lines are told apart without their colours.
            let series: [(KeyPath<RotorFSPerformancePoint, Double>, Color, [CGFloat])] = [
                (\.writeBytesPerSecond, colors.write, Self.writeDash),
                (\.readBytesPerSecond, colors.read, []),
            ]
            for (value, color, dash) in series {
                let segments = plotSegments(value: value, in: canvasSize)
                var line = Path()
                for segment in segments where segment.count > 1 {
                    let first = segment[0]
                    let last = segment[segment.count - 1]
                    // A run's own area: down to the floor at either end,
                    // so a run inside the window is a shape standing on
                    // the baseline and not a ribbon hanging in the band.
                    var area = Path()
                    area.move(to: CGPoint(x: first.x, y: baseline))
                    for point in segment { area.addLine(to: point) }
                    area.addLine(to: CGPoint(x: last.x, y: baseline))
                    area.closeSubpath()
                    // Full strength at the height this run reached and
                    // gone by the baseline, so the wash is the run's own
                    // shape rather than a share of the whole band.
                    let peak = segment.map(\.y).min() ?? baseline
                    context.fill(
                        area,
                        with: .linearGradient(
                            Gradient(stops: [
                                .init(
                                    color: color.opacity(Self.areaOpacity),
                                    location: 0),
                                .init(color: color.opacity(0), location: 1),
                            ]),
                            startPoint: CGPoint(x: 0, y: peak),
                            endPoint: CGPoint(x: 0, y: baseline)))
                    line.move(to: first)
                    for point in segment.dropFirst() { line.addLine(to: point) }
                }
                context.stroke(
                    line, with: .color(color),
                    // Butt caps on the dashed line: round ones would close
                    // the gaps at this width and it would read as solid.
                    style: StrokeStyle(
                        lineWidth: Self.lineWidth,
                        lineCap: dash.isEmpty ? .round : .butt,
                        lineJoin: .round, dash: dash))
                for marker in RotorFSPerformanceHistoryGeometry
                    .singletonMarkers(in: segments) {
                    context.fill(
                        Path(ellipseIn: CGRect(
                            x: marker.x - Self.lineWidth,
                            y: marker.y - Self.lineWidth,
                            width: 2 * Self.lineWidth,
                            height: 2 * Self.lineWidth)),
                        with: .color(color))
                }
                // The newest sample, last so it sits over the marker an
                // isolated sample may have drawn in the same place.
                if let latest = Self.endDot(in: segments) {
                    context.fill(
                        Path(ellipseIn: CGRect(
                            x: latest.x - Self.endDotRadius,
                            y: latest.y - Self.endDotRadius,
                            width: 2 * Self.endDotRadius,
                            height: 2 * Self.endDotRadius)),
                        with: .color(color))
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Read and write transfer-rate history for the last \(windowSeconds) seconds")
        .accessibilityValue(
            (windowSeconds > 60 ? "Sampled peaks. " : "") +
            RotorFSPerformanceHistoryGeometry.accessibilityValue(for: history))
        .accessibilityIdentifier(identifier)
    }
}

/// The key for a line: a short stroke drawn as the chart draws that
/// series — solid for read, dashed for write — in its colour, so the key
/// says which line is which without the colour.
struct RotorFSLineSwatch: View {
    let tint: Color
    let isDashed: Bool

    var body: some View {
        Canvas { context, size in
            var line = Path()
            line.move(to: CGPoint(x: 0, y: size.height / 2))
            line.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(line, with: .color(tint), style: StrokeStyle(
                lineWidth: 2, lineCap: .butt,
                dash: isDashed ? [4, 2.5] : []))
        }
        .frame(width: 16, height: 6)
        .accessibilityHidden(true)
    }
}
