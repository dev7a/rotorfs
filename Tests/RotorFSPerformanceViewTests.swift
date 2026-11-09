import AppKit
import SwiftUI

@main
@MainActor
private enum RotorFSPerformanceViewTests {
    static func main() {
        let model = RotorFSPerformanceModel()
        let source = UUID()
        let session = UUID()
        model.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .available,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: .connection,
                readBytes: 1_000_000_000, writtenBytes: 500_000_000,
                completedAtNanoseconds: nil, isFinal: false)],
            transports: ["rdma"], detail: nil))
        model.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000, state: .available,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: .connection,
                readBytes: 2_000_000_000, writtenBytes: 750_000_000,
                completedAtNanoseconds: nil, isFinal: false)],
            transports: ["rdma"], detail: nil))

        let isolatedModel = RotorFSPerformanceModel()
        isolatedModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000,
            state: .disconnected,
            counters: [
                RotorFSServicePerformanceCounter(
                    sourceID: source, sessionID: session,
                    kind: .connection, readBytes: 0, writtenBytes: 0,
                    completedAtNanoseconds: 1_000_000_000,
                    isFinal: false),
                RotorFSServicePerformanceCounter(
                    sourceID: source, sessionID: session,
                    kind: .connection, readBytes: 1_000,
                    writtenBytes: 500,
                    completedAtNanoseconds: 2_000_000_000,
                    isFinal: true),
            ], transports: [], detail: nil))

        let geometry = RotorFSPerformanceHistoryGeometry.segments(
            points: [
                point(at: 50, readRate: 10),
                point(at: 90, readRate: 20),
                point(at: 91, readRate: 30),
            ],
            value: \.readBytesPerSecond,
            scale: 100,
            windowEndNanoseconds: 100_000_000_000,
            size: CGSize(width: 600, height: 100))
        check(
            geometry.count == 2 &&
                geometry[0].count == 1 &&
                geometry[1].count == 2 &&
                geometry[0][0] == CGPoint(x: 100, y: 90) &&
                geometry[1][0] == CGPoint(x: 500, y: 80) &&
                geometry[1][1] == CGPoint(x: 510, y: 70) &&
                RotorFSPerformanceHistoryGeometry.singletonMarkers(
                    in: geometry) == [CGPoint(x: 100, y: 90)],
            "history geometry uses rolling timestamps and breaks across a missing interval")
        let isolatedSegments = RotorFSPerformanceHistoryGeometry.segments(
            points: [
                point(at: 50, readRate: 10),
                point(at: 70, readRate: 20),
                point(at: 90, readRate: 30),
            ],
            value: \.readBytesPerSecond,
            scale: 100,
            windowEndNanoseconds: 100_000_000_000,
            size: CGSize(width: 600, height: 100))
        check(
            RotorFSPerformanceHistoryGeometry.singletonMarkers(
                in: isolatedSegments) == [
                    CGPoint(x: 100, y: 90),
                    CGPoint(x: 300, y: 80),
                    CGPoint(x: 500, y: 70),
                ],
            "multiple isolated timestamp buckets render as separate markers without reconnecting gaps")

        let weightedModel = RotorFSPerformanceModel()
        let weightedSource = UUID()
        let weightedSession = UUID()
        for (timestamp, readBytes) in [
            (750_000_000 as UInt64, 0 as UInt64),
            (1_000_000_000, 25),
            (1_250_000_000, 100),
        ] {
            weightedModel.consume(RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: timestamp, state: .available,
                counters: [RotorFSServicePerformanceCounter(
                    sourceID: weightedSource, sessionID: weightedSession,
                    kind: .connection, readBytes: readBytes, writtenBytes: 0,
                    completedAtNanoseconds: nil, isFinal: false)],
                transports: ["rdma"], detail: nil))
        }
        weightedModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000,
            state: .disconnected,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: weightedSource, sessionID: weightedSession,
                kind: .connection, readBytes: 150, writtenBytes: 0,
                completedAtNanoseconds: 1_750_000_000, isFinal: true)],
            transports: [], detail: nil))
        weightedModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 8_000_000_000,
            state: .disconnected, counters: [], transports: [], detail: nil))
        let weightedSegments = RotorFSPerformanceHistoryGeometry.segments(
            points: weightedModel.history,
            value: \.readBytesPerSecond,
            scale: 150,
            windowEndNanoseconds:
                weightedModel.historyWindowEndNanoseconds,
            size: CGSize(width: 600, height: 100))
        check(
            weightedModel.history[1].readBytesPerSecond == 150 &&
                weightedSegments.count == 2 &&
                weightedSegments[0].count == 2 &&
                weightedSegments[1].count == 1 &&
                RotorFSPerformanceHistoryGeometry.singletonMarkers(
                    in: weightedSegments) == [CGPoint(x: 80, y: 100)],
            "duration-weighted buckets preserve chart gaps and singleton markers")
        let unobservedRuns = RotorFSPerformanceHistoryGeometry.runs(
            points: [
                point(at: 80, readRate: 10),
                point(at: 85, readRate: 20),
                point(at: 90, readRate: 30),
                point(at: 96, readRate: 40),
            ],
            windowEndNanoseconds: 100_000_000_000)
        check(
            unobservedRuns.count == 2 &&
                unobservedRuns[0].count == 3 && unobservedRuns[1].count == 1,
            "five-second unobserved samples join into one run; a six-second hole still splits")
        let continuous = (1...1000).map { index in
            RotorFSPerformancePoint(
                sampledAtNanoseconds: UInt64(index) * 1_067_000_000,
                readBytesPerSecond: 10, writeBytesPerSecond: 0,
                readBytes: 10, writtenBytes: 0, beginsEpoch: false)
        }
        let reduced = RotorFSPerformanceModel.displayPoints(continuous, seconds: 3600)
        check(zip(reduced, reduced.dropFirst()).contains {
            $1.sampledAtNanoseconds - $0.sampledAtNanoseconds > 16_000_000_000
        }, "the cadence fixture exercises representatives more than sixteen seconds apart")
        check(RotorFSPerformanceHistoryGeometry.runs(
            points: reduced, windowEndNanoseconds: 1067_000_000_000,
            windowSeconds: 3600).count == 1,
            "continuous raw samples remain one run after hour-range reduction")
        let interrupted = continuous.filter {
            $0.sampledAtNanoseconds < 40_000_000_000 ||
                $0.sampledAtNanoseconds > 50_000_000_000
        }
        check(RotorFSPerformanceHistoryGeometry.runs(
            points: RotorFSPerformanceModel.displayPoints(interrupted, seconds: 3600),
            windowEndNanoseconds: 1067_000_000_000, windowSeconds: 3600).count > 1,
            "reduced gap markers still break the chart across missing raw observations")
        // The link dropped and returned between two unobserved checks:
        // four seconds apart, inside the gap threshold, but the model
        // marked the first point of the new epoch.
        let epochRuns = RotorFSPerformanceHistoryGeometry.runs(
            points: [
                point(at: 85, readRate: 10),
                point(at: 89, readRate: 20),
                point(at: 93, readRate: 30, beginsEpoch: true),
                point(at: 94, readRate: 40),
                point(at: 100, readRate: 50, beginsEpoch: true),
            ],
            windowEndNanoseconds: 100_000_000_000)
        check(
            epochRuns.count == 3 &&
                epochRuns[0].count == 2 && epochRuns[1].count == 2 &&
                epochRuns[2].count == 1 &&
                epochRuns[1][0].sampledAtNanoseconds == 93_000_000_000,
            "a point that begins an epoch starts a new run inside the gap threshold, and a long gap still splits")
        // Which points begin an epoch is the model's: RotorFSPerformanceTests
        // follows a link that dropped and came back, with a final
        // checkpoint and with none, to the point that marks the new one.

        let epochSparkline = RotorFSSparkline(
            history: [
                point(at: 96, readRate: 10),
                point(at: 100, readRate: 20, beginsEpoch: true),
            ],
            windowEndNanoseconds: 100_000_000_000,
            scale: 100)
        let epochSegments = epochSparkline.plotSegments(
            value: \.readBytesPerSecond, in: RotorFSSparkline.defaultSize)
        check(
            epochSegments.count == 2 &&
                RotorFSPerformanceHistoryGeometry.singletonMarkers(
                    in: epochSegments).count == 2,
            "the sparkline draws two dots, not a line, across an epoch boundary")
        check(
            RotorFSPerformanceHistoryGeometry.axisLabel(
                secondsAgo: 60, windowSeconds: 60) ==
                "60 s ago" &&
                RotorFSPerformanceHistoryGeometry.axisLabel(
                secondsAgo: 30, windowSeconds: 60) ==
                    "30 s" &&
                RotorFSPerformanceHistoryGeometry.axisLabel(
                secondsAgo: 0, windowSeconds: 60) ==
                    "now",
            "the time axis reads 60 s ago, 30 s, now")
        check(
            RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 60) ==
                [60, 45, 30, 15, 0] &&
                RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 300) ==
                    [300, 240, 180, 120, 60, 0] &&
                RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 600) ==
                    [600, 480, 360, 240, 120, 0] &&
                RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 1800) ==
                    [1800, 1500, 1200, 900, 600, 300, 0] &&
                RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 3600) ==
                    [3600, 3000, 2400, 1800, 1200, 600, 0],
            "each range's time axis steps in round units, at most six to a window")
        check(
            RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 60).map {
                RotorFSPerformanceHistoryGeometry.axisLabel(
                    secondsAgo: $0, windowSeconds: 60)
            } == ["60 s ago", "45 s", "30 s", "15 s", "now"] &&
                RotorFSPerformanceHistoryGeometry.timeTicks(windowSeconds: 3600).map {
                    RotorFSPerformanceHistoryGeometry.axisLabel(
                        secondsAgo: $0, windowSeconds: 3600)
                } == ["60 min ago", "50 min", "40 min", "30 min", "20 min",
                      "10 min", "now"],
            "a longer range labels its ticks in whole minutes, the oldest with ago")
        check(
            RotorFSPerformanceHistoryGeometry.sampleAge(secondsAgo: 0.2) == "now" &&
                RotorFSPerformanceHistoryGeometry.sampleAge(secondsAgo: 3.75) ==
                    "4 s ago" &&
                RotorFSPerformanceHistoryGeometry.sampleAge(secondsAgo: 119) ==
                    "119 s ago" &&
                RotorFSPerformanceHistoryGeometry.sampleAge(secondsAgo: 725) ==
                    "12 min ago",
            "the pointer readout says how long ago its sample was taken")
        let charted = RotorFSPerformanceHistoryGeometry.samples(
            points: [
                point(at: 96, readRate: 10),
                point(at: 100, readRate: 20, beginsEpoch: true),
            ],
            windowEndNanoseconds: 100_000_000_000, windowSeconds: 60)
        check(
            charted.count == 4 &&
                charted.map(\.series) == ["Read", "Write", "Read", "Write"] &&
                charted.map(\.run) == [0, 0, 1, 1] &&
                charted.map(\.secondsAgo) == [-4, -4, 0, 0] &&
                charted.allSatisfy(\.isSingleton) &&
                Set(charted.map(\.id)).count == 4,
            "the charts plot each point as a read and a write sample in its own run")
        let hovered = [
            point(at: 40, readRate: 1),
            point(at: 90, readRate: 2),
            point(at: 94, readRate: 3),
            point(at: 98, readRate: 4),
            point(at: 101, readRate: 5),
        ]
        let nearest = { (secondsAgo: Double) in
            RotorFSPerformanceHistoryGeometry.nearestPoint(
                to: secondsAgo, in: hovered,
                windowEndNanoseconds: 100_000_000_000, windowSeconds: 60)?
                .readBytesPerSecond
        }
        check(
            nearest(0) == 4 && nearest(3) == 4 && nearest(4) == 3 &&
                nearest(7) == 3 && nearest(8) == 2 && nearest(59) == 1,
            "the pointer reads out the drawn sample nearest it, the earlier of two equally near")
        check(
            RotorFSPerformanceHistoryGeometry.nearestPoint(
                to: 30, in: [point(at: 20, readRate: 1), point(at: 101, readRate: 2)],
                windowEndNanoseconds: 100_000_000_000, windowSeconds: 60) == nil,
            "a point outside the window is never read out")
        let pinned = { (pin: UInt64, end: UInt64, window: UInt64,
                        points: [RotorFSPerformancePoint]) in
            RotorFSPerformanceHistoryGeometry.pinnedPoint(
                at: pin * 1_000_000_000, in: points,
                windowEndNanoseconds: end * 1_000_000_000,
                windowSeconds: window)?.readBytesPerSecond
        }
        check(
            pinned(94, 100, 60, hovered) == 3 &&
                pinned(94, 150, 60, hovered) == 3 &&
                pinned(94, 155, 60, hovered) == nil &&
                pinned(40, 100, 60, hovered) == 1 &&
                pinned(40, 101, 60, hovered) == nil &&
                pinned(102, 101, 60, hovered) == nil,
            "a pinned readout keeps its sample as the window moves and lets go once the sample leaves it")
        // A longer range's bin takes the timestamp of its last sample, so
        // once samples join the newest bin its point moves past the pinned
        // instant; the pin reads that bin, never the older one whose point
        // is nearer.
        check(
            pinned(600, 610, 600,
                   [point(at: 580, readRate: 1), point(at: 601, readRate: 2)]) == 2 &&
                pinned(600, 602, 600,
                       [point(at: 599, readRate: 1), point(at: 602, readRate: 2)]) == 2,
            "a pin on the newest bin of a longer range follows the bin as it fills")
        let followed = { (pin: UInt64, end: UInt64, window: UInt64,
                          points: [RotorFSPerformancePoint]) in
            RotorFSPerformanceHistoryGeometry.followedPin(
                pin * 1_000_000_000, in: points,
                windowEndNanoseconds: end * 1_000_000_000,
                windowSeconds: window).map { $0 / 1_000_000_000 }
        }
        check(
            followed(600, 602, 600,
                     [point(at: 599, readRate: 1), point(at: 602, readRate: 2)]) == 602 &&
                followed(94, 100, 60, hovered) == 94 &&
                followed(94, 100, 300, []) == 94 &&
                followed(40, 101, 60, hovered) == nil,
            "a pin moves onto its bin's point, holds while a new range loads, and lets go once older than the window")
        // The oldest sample or bin can leave the projection a moment
        // before its instant leaves the window. The pin then shows nothing
        // and lets go when the instant does, never moving on to the next
        // one, which would creep forward poll after poll.
        check(
            pinned(94, 100, 60, [point(at: 98, readRate: 4)]) == nil &&
                followed(94, 100, 60, [point(at: 98, readRate: 4)]) == 94 &&
                pinned(600, 620, 600, [point(at: 603, readRate: 2)]) == nil &&
                followed(600, 620, 600, [point(at: 603, readRate: 2)]) == 600,
            "a pin whose sample or bin has left the projection holds its instant rather than moving to a newer one")
        RotorFSPerformanceUnits.$locale.withValue(Locale(identifier: "en_US")) {
            check(
                RotorFSPerformanceHistoryGeometry.accessibilityValue(
                    for: [point(at: 1, readRate: 2_000_000)]) ==
                    "Read 2.00 MB/s; write 0 B/s",
                "the chart and the sparkline announce the latest rates the same way")
        }
        check(
            model.peakBytesPerSecond == 1_000_000_000,
            "the peak is the highest rate in the window")
        let peakModel = RotorFSPerformanceModel()
        peakModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 1_000_000_000, state: .available,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: .connection,
                readBytes: 0, writtenBytes: 0,
                completedAtNanoseconds: nil, isFinal: false)],
            transports: ["rdma"], detail: nil))
        peakModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 2_000_000_000, state: .available,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: .connection,
                readBytes: 300, writtenBytes: 900,
                completedAtNanoseconds: nil, isFinal: false)],
            transports: ["rdma"], detail: nil))
        peakModel.consume(RotorFSServicePerformanceSnapshot(
            sampledAtNanoseconds: 3_000_000_000, state: .available,
            counters: [RotorFSServicePerformanceCounter(
                sourceID: source, sessionID: session, kind: .connection,
                readBytes: 400, writtenBytes: 950,
                completedAtNanoseconds: nil, isFinal: false)],
            transports: ["rdma"], detail: nil))
        check(
            peakModel.writeBytesPerSecond == 50 &&
                peakModel.peakBytesPerSecond == 900,
            "the peak outlives the sample that set it while it stays in the window")
        peakModel.markPollingFailure(
            "gone", sampledAtNanoseconds: 70_000_000_000)
        check(
            peakModel.peakBytesPerSecond == 0,
            "the peak leaves with the window")

        // The band is a shape rather than two strokes: the samples are
        // held in from either edge so the newest one's dot is whole, a
        // full-scale sample sits on the peak line and zero sits on the
        // baseline the hairline is drawn on. Every expectation below is
        // derived from the view's own constants.
        let sparkline = RotorFSSparkline(
            history: [
                point(at: 50, readRate: 10, writeRate: 5),
                point(at: 90, readRate: 20, writeRate: 100),
                point(at: 91, readRate: 30, writeRate: 0),
            ],
            windowEndNanoseconds: 100_000_000_000,
            scale: 100)
        let canvasSize = RotorFSSparkline.defaultSize
        let baseline = RotorFSSparkline.baselineY(in: canvasSize)
        let sideInset = RotorFSSparkline.horizontalInset
        let peakInset = RotorFSSparkline.peakInset
        func plotRect(
            _ value: KeyPath<RotorFSPerformancePoint, Double>
        ) -> [[CGPoint]] {
            RotorFSPerformanceHistoryGeometry.segments(
                points: sparkline.history,
                value: value,
                scale: 100,
                windowEndNanoseconds: 100_000_000_000,
                size: CGSize(
                    width: canvasSize.width - 2 * sideInset,
                    height: baseline - peakInset)
            ).map {
                $0.map { CGPoint(x: $0.x + sideInset, y: $0.y + peakInset) }
            }
        }
        let expected = plotRect(\.readBytesPerSecond)
        let plotted = sparkline.plotSegments(
            value: \.readBytesPerSecond, in: canvasSize)
        check(
            canvasSize == CGSize(width: 180, height: 32) &&
                baseline == canvasSize.height - 3 &&
                plotted == expected &&
                plotted.count == 2 && plotted[0].count == 1 &&
                RotorFSPerformanceHistoryGeometry.singletonMarkers(
                    in: plotted).count == 1,
            "the sparkline plots the chart geometry inside its band — three points in from either edge, the peak line to the baseline — with the same runs and markers")

        // The rest of the artboard's numbers, held here rather than only
        // derived from: every expectation above is written in these
        // constants and so cannot see one of them move.
        check(
            sideInset == 3 &&
                peakInset == 4 &&
                RotorFSSparkline.lineWidth == 1.5 &&
                RotorFSSparkline.endDotRadius == 2.5 &&
                RotorFSSparkline.baselineWidth == 1 &&
                RotorFSSparkline.areaOpacity == 0.28,
            "the drawing keeps the artboard's numbers: the plot three points in and four down, a 1.5 pt line, a 2.5 pt dot, a 1 pt hairline and a wash at 0.28")

        // The ends of the plot rect, measured on a run of two: the peak
        // touches the peak line and zero lands on the baseline, where the
        // area closes and the hairline is drawn.
        let extremes = RotorFSSparkline(
            history: [
                point(at: 99, readRate: 100),
                point(at: 100, readRate: 0),
            ],
            windowEndNanoseconds: 100_000_000_000,
            scale: 100)
            .plotSegments(value: \.readBytesPerSecond, in: canvasSize)
            .flatMap { $0 }
        check(
            extremes.count == 2 &&
                extremes[0].y == peakInset &&
                extremes[1].y == baseline &&
                extremes[1].x == canvasSize.width - sideInset,
            "a full-scale sample sits on the peak line, a zero sample on the baseline, and the newest sample three points in from the trailing edge")

        // Each series ends in a dot on its own newest sample, so a line
        // stops at now rather than somewhere in the band. Write's last
        // sample is zero here, so its dot sits on the baseline.
        let plottedWrite = sparkline.plotSegments(
            value: \.writeBytesPerSecond, in: canvasSize)
        check(
            RotorFSSparkline.endDot(in: plotted) == expected.last?.last &&
                RotorFSSparkline.endDot(in: plottedWrite) ==
                    plotRect(\.writeBytesPerSecond).last?.last &&
                RotorFSSparkline.endDot(in: plottedWrite)?.y == baseline &&
                RotorFSSparkline.endDotRadius > RotorFSSparkline.lineWidth,
            "each series wears a dot on its newest sample, larger than the marker an isolated sample draws")

        let inferred = RotorFSSparkline(history: sparkline.history)
        check(
            inferred.windowEndNanoseconds == 91_000_000_000 &&
                inferred.scale == 100,
            "without a window or scale the sparkline ends at its last sample and fills its height")

        // A band with nothing in it is the baseline and nothing else: no
        // run, no dot, and the floor still drawn. The band is rendered at
        // its own size over a known white, so the hairline's row can be
        // read back off the image and the rows either side of it shown to
        // be untouched — which is the only way the floor is watched at
        // all, since it is drawn straight into the canvas.
        let emptySparkline = RotorFSSparkline(history: [])
        let emptyRenderer = ImageRenderer(content:
            emptySparkline
                .background(Color.white)
                .environment(\.colorScheme, .light))
        emptyRenderer.scale = 1
        let emptySegments = emptySparkline.plotSegments(
            value: \.readBytesPerSecond, in: canvasSize)
        guard let emptyImage = emptyRenderer.nsImage,
            let emptyTIFF = emptyImage.tiffRepresentation,
            let emptyPixels = NSBitmapImageRep(data: emptyTIFF) else {
            fatalError("Failed: an empty history renders")
        }
        func bandIsPainted(row: Int) -> Bool {
            guard row >= 0, row < emptyPixels.pixelsHigh,
                let colour = emptyPixels
                    .colorAt(x: emptyPixels.pixelsWide / 2, y: row)?
                    .usingColorSpace(.sRGB) else { return false }
            return colour.redComponent < 0.99
        }
        let baselineRow = Int(baseline)
        check(
            emptySegments.isEmpty &&
                RotorFSSparkline.endDot(in: emptySegments) == nil &&
                emptyPixels.pixelsHigh == Int(canvasSize.height) &&
                emptyPixels.pixelsWide == Int(canvasSize.width) &&
                bandIsPainted(row: baselineRow) &&
                !bandIsPainted(row: baselineRow - 1) &&
                !bandIsPainted(row: baselineRow + 1),
            "an empty history draws the baseline alone — one hairline on the floor, no run and no dot")

        let loadingModel = RotorFSPerformanceModel()
        let staleModel = RotorFSPerformanceModel()
        staleModel.markPollingFailure(
            "gone", sampledAtNanoseconds: 1_000_000_000)
        check(
            model.transportShortTitle == "Thunderbolt" &&
                isolatedModel.transportShortTitle == "Not connected" &&
                model.state.shortTitle == "Transferring",
            "the state line names the link, not the protocol")
        check(
            loadingModel.linkTitle(named: "Studio") == "Studio · Loading…" &&
                staleModel.linkTitle(named: "Studio") == "Studio · Unavailable" &&
                isolatedModel.linkTitle(named: "Studio") ==
                    "Studio · Not connected" &&
                model.linkTitle(named: "mac-laptop") ==
                    "mac-laptop · Thunderbolt",
            "the state line says Not connected only once the link is known to be down")
        // A resume ends the session before the next one is up: the sample
        // that reports the ended session's last checkpoint has no link,
        // and the line says what the folder's row says rather than Not
        // connected. A link that carries anything, and telemetry that
        // cannot say, keep their own words.
        let reconnecting = "Reconnecting…"
        check(
            isolatedModel.linkTitle(named: "Studio", resuming: reconnecting) ==
                "Studio · Reconnecting…" &&
                isolatedModel.resumeWord(reconnecting) == reconnecting &&
                isolatedModel.resumeWord(nil) == nil &&
                model.linkTitle(named: "Studio", resuming: reconnecting) ==
                    "Studio · Thunderbolt" &&
                model.resumeWord(reconnecting) == nil &&
                loadingModel.linkTitle(named: "Studio", resuming: reconnecting) ==
                    "Studio · Loading…" &&
                staleModel.linkTitle(named: "Studio", resuming: reconnecting) ==
                    "Studio · Unavailable",
            "a resume replaces Not connected and nothing else")

        // One Mac's own minute, from the same points its sparkline is
        // drawn from: the Analytics row prints these bytes beside that
        // line, so the two have to describe one window. The aggregate is
        // larger by what no single Mac owns — here the share two Macs are
        // reading, which the Agent attributes to neither.
        let attributed = RotorFSPerformanceModel()
        let busy = UUID()
        let idle = UUID()
        let busySource = UUID()
        let sharedSource = UUID()
        for second in 1...3 {
            attributed.consume(RotorFSServicePerformanceSnapshot(
                sampledAtNanoseconds: UInt64(second) * 1_000_000_000,
                state: .available,
                counters: [
                    RotorFSServicePerformanceCounter(
                        sourceID: busySource, sessionID: busySource,
                        kind: .connection,
                        readBytes: UInt64(second) * 1_000,
                        writtenBytes: UInt64(second) * 400,
                        completedAtNanoseconds: nil, isFinal: false,
                        trustID: busy),
                    RotorFSServicePerformanceCounter(
                        sourceID: sharedSource, sessionID: sharedSource,
                        kind: .share,
                        readBytes: UInt64(second) * 10_000,
                        writtenBytes: UInt64(second) * 2_000,
                        completedAtNanoseconds: nil, isFinal: false,
                        trustID: nil),
                ],
                transports: ["rdma"], detail: nil))
        }
        let busyBytes = attributed.recentBytes(for: busy)
        let idleBytes = attributed.recentBytes(for: idle)
        check(
            busyBytes.read == 2_000 && busyBytes.written == 800,
            "a Mac's minute is the sum of its own history points")
        check(
            idleBytes.read == 0 && idleBytes.written == 0 &&
                attributed.history(for: idle).isEmpty,
            "a Mac with no attributed bytes in the window reads zero")
        check(
            attributed.recentReadBytes == 22_000 &&
                attributed.recentWrittenBytes == 4_800 &&
                attributed.recentReadBytes > busyBytes.read &&
                attributed.recentWrittenBytes > busyBytes.written,
            "the aggregate also carries what no single Mac owns, so the rows do not sum to it")
        // VoiceOver hears the same breaks the chart draws: one series per
        // run and direction, a lone sample a discrete point, and the
        // plain names when nothing is broken.
        let spoken = RotorFSPerformanceHistoryGeometry.accessibilitySeries(
            points: [
                point(at: 85, readRate: 10, writeRate: 1),
                point(at: 89, readRate: 20, writeRate: 2),
                point(at: 93, readRate: 30, writeRate: 3, beginsEpoch: true),
                point(at: 94, readRate: 40, writeRate: 4),
                point(at: 100, readRate: 50, writeRate: 5, beginsEpoch: true),
            ],
            windowEndNanoseconds: 100_000_000_000)
        check(
            spoken.map(\.name) == [
                "Read, part 1 of 3", "Read, part 2 of 3", "Read, part 3 of 3",
                "Write, part 1 of 3", "Write, part 2 of 3", "Write, part 3 of 3",
            ] &&
                spoken[0] == .init(
                    name: "Read, part 1 of 3", isContinuous: true,
                    secondsAgo: [-15, -11], rates: [10, 20]) &&
                spoken[2].isContinuous == false &&
                spoken[2].secondsAgo == [0] &&
                spoken[4].rates == [3, 4],
            "the accessibility series break where the chart breaks, rather than joining across a gap")
        let unbroken = RotorFSPerformanceHistoryGeometry.accessibilitySeries(
            points: [point(at: 98, readRate: 1), point(at: 99, readRate: 2)],
            windowEndNanoseconds: 100_000_000_000)
        check(unbroken.map(\.name) == ["Read", "Write"] &&
                unbroken.allSatisfy(\.isContinuous),
              "an unbroken history is one Read and one Write series")

        print("RotorFSPerformanceViewTests passed")
    }

    private static func point(
        at seconds: UInt64, readRate: Double, writeRate: Double = 0,
        beginsEpoch: Bool = false
    ) -> RotorFSPerformancePoint {
        RotorFSPerformancePoint(
            sampledAtNanoseconds: seconds * 1_000_000_000,
            readBytesPerSecond: readRate,
            writeBytesPerSecond: writeRate,
            readBytes: 0, writtenBytes: 0,
            beginsEpoch: beginsEpoch)
    }

    private static func check(
        _ condition: @autoclosure () -> Bool, _ message: String
    ) {
        guard condition() else { fatalError("Failed: \(message)") }
    }
}
