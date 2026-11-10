import Darwin
import Foundation
import Observation

enum RotorFSPerformanceDisplayState: Equatable {
    case loading
    case active
    case idle
    case disconnected
    case unavailable(String)
    case stale(String)
}

enum RotorFSPerformanceUnits {
    static let bytesPerKilobyte = 1_000.0
    static let bytesPerMegabyte = 1_000_000.0
    static let bytesPerGigabyte = 1_000_000_000.0

    /// The locale every figure is written in: the person's, so a rate reads
    /// "7.19 GB/s" in the United States and "7,19 GB/s" in Germany, as
    /// Finder writes sizes there. Tests pin one with `$locale.withValue`.
    @TaskLocal static var locale: Locale = .autoupdatingCurrent

    /// `value` with exactly `digits` decimals, grouped as the locale
    /// groups thousands.
    private static func decimal(_ value: Double, digits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(locale))
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        let parts = rateParts(bytesPerSecond)
        return "\(parts.value) \(parts.unit)"
    }

    /// `rate` as its number and its unit, for the Monitoring dial, which
    /// sets the unit under the number: ("7.19", "GB/s").
    static func rateParts(_ bytesPerSecond: Double) -> (value: String, unit: String) {
        let (scaled, unit) = scaledRate(bytesPerSecond)
        return (decimal(scaled, digits: unit == "B/s" ? 0 : 2), unit)
    }

    /// The same units at three significant digits, so a rate fits one
    /// short line beside its arrow: "5.63 GB/s", "118 MB/s", "12.4 kB/s".
    /// The link and the menu use this; the Monitoring dials and readout keep
    /// `rate`'s two decimals.
    static func compactRate(_ bytesPerSecond: Double) -> String {
        let parts = compactRateParts(bytesPerSecond)
        return "\(parts.value) \(parts.unit)"
    }

    /// `compactRate` as its number and its unit, for the Map's figures,
    /// which set the unit small beside the number: ("5.63", "GB/s").
    static func compactRateParts(
        _ bytesPerSecond: Double
    ) -> (value: String, unit: String) {
        threeDigits(max(0, bytesPerSecond), units: [
            (bytesPerGigabyte, "GB/s"), (bytesPerMegabyte, "MB/s"),
            (bytesPerKilobyte, "kB/s"),
        ], base: "B/s")
    }

    /// `value` at three significant digits in the largest unit it reaches
    /// once rounded: 999.5 MB is "1.00 GB", not "1,000 MB", and 99.95 is
    /// "100", not "100.0". Below the smallest unit it is a whole number of
    /// the base.
    private static func threeDigits(
        _ value: Double, units: [(size: Double, name: String)], base: String
    ) -> (value: String, unit: String) {
        for (index, unit) in units.enumerated() {
            let scaled = value / unit.size
            // A value that rounds up to a thousand of the unit below this
            // one belongs to this one.
            let reaches = index == units.count - 1
                ? scaled >= 1
                : scaled >= 1 || (value / units[index + 1].size).rounded() >= 1000
            guard reaches else { continue }
            if scaled.rounded() >= 100 || (scaled * 10).rounded() >= 1000 {
                return (decimal(scaled, digits: 0), unit.name)
            }
            if (scaled * 10).rounded() >= 100 || (scaled * 100).rounded() >= 1000 {
                return (decimal(scaled, digits: 1), unit.name)
            }
            return (decimal(scaled, digits: 2), unit.name)
        }
        // Just under the smallest unit, a whole number that rounds to a
        // thousand is one of that unit.
        if let smallest = units.last, value.rounded() >= smallest.size {
            return (decimal(1, digits: 2), smallest.name)
        }
        return (decimal(value, digits: 0), base)
    }

    /// A value-axis tick: the unit a rate that size prints in and no
    /// trailing zeros, so a tick reads "2.5 GB/s" or "500 MB/s" rather
    /// than a dial's "2.50 GB/s". Zero is "0", whatever the unit.
    static func axisRate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "0" }
        let (scaled, unit) = scaledRate(bytesPerSecond)
        let tick = scaled.formatted(
            .number.precision(.significantDigits(1...6)).locale(locale))
        return "\(tick) \(unit)"
    }

    /// The value axis's ticks under a `sharedScale` result, zero first:
    /// quarters of a 1 or a 2 and fifths of a 5, so every tick is a round
    /// number — 0, 2.5, 5, 7.5 and 10 GB/s under a 10 GB/s scale.
    static func axisTicks(scale: Double) -> [Double] {
        guard scale > 0 else { return [0] }
        let magnitude = pow(10, floor(log10(scale)))
        let intervals = (scale / magnitude).rounded() == 5 ? 5 : 4
        return (0...intervals).map { scale * Double($0) / Double(intervals) }
    }

    /// A rate in the largest decimal unit it reaches.
    private static func scaledRate(_ bytesPerSecond: Double) -> (Double, String) {
        let value = max(0, bytesPerSecond)
        if value >= bytesPerGigabyte { return (value / bytesPerGigabyte, "GB/s") }
        if value >= bytesPerMegabyte { return (value / bytesPerMegabyte, "MB/s") }
        if value >= bytesPerKilobyte { return (value / bytesPerKilobyte, "kB/s") }
        return (value, "B/s")
    }

    static func bytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if value >= 1_000_000_000_000 {
            return "\(decimal(value / 1_000_000_000_000, digits: 2)) TB"
        }
        if value >= bytesPerGigabyte {
            return "\(decimal(value / bytesPerGigabyte, digits: 2)) GB"
        }
        if value >= bytesPerMegabyte {
            return "\(decimal(value / bytesPerMegabyte, digits: 2)) MB"
        }
        if value >= bytesPerKilobyte {
            return "\(decimal(value / bytesPerKilobyte, digits: 2)) kB"
        }
        return "\(bytes) B"
    }

    /// A byte count at three significant digits, the form every rate on
    /// the page is written in: "1.02 TB", "393 GB", "12.4 MB".
    static func compactBytes(_ bytes: UInt64) -> String {
        let parts = threeDigits(Double(bytes), units: [
            (1_000_000_000_000, "TB"), (bytesPerGigabyte, "GB"),
            (bytesPerMegabyte, "MB"), (bytesPerKilobyte, "kB"),
        ], base: "B")
        return "\(parts.value) \(parts.unit)"
    }

    static func sharedScale(maximum: Double) -> Double {
        let minimum = bytesPerMegabyte
        let value = max(minimum, maximum)
        let magnitude = pow(10, floor(log10(value)))
        let normalized = value / magnitude
        let rounded: Double
        switch normalized {
        case ...1: rounded = 1
        case ...2: rounded = 2
        case ...5: rounded = 5
        default: rounded = 10
        }
        return max(minimum, rounded * magnitude)
    }
}

@MainActor
@Observable
final class RotorFSPerformanceModel {
    static let pollingSeconds: UInt64 = 1
    /// How often the poller looks again while no surface observes it.
    static let unobservedCheckSeconds: UInt64 = 5
    static let historySeconds = rotorFSPerformanceHistorySeconds
    static let maximumHistoryPoints = Int(historySeconds)
    static let maximumBaselines = 256
    private var maximumHistoryContributions: Int { Int(retentionSeconds) * 256 }
    private let retentionSeconds: UInt64

    init(retentionSeconds: UInt64 = 60) {
        self.retentionSeconds = min(3600, max(60, retentionSeconds))
    }

    var monitoringSeconds: UInt64 = 60 {
        didSet { monitorPause?.cancel() }
    }
    private(set) var monitoring: RotorFSMonitoringHistory?

    private struct SourceKey: Hashable {
        let kind: RotorFSServicePerformanceSourceKind
        let sourceID: UUID
    }

    private struct Baseline {
        /// Whose bytes the baseline's counter was attributed to when it was
        /// taken, and so whose the segment from this baseline to the next
        /// counter is. A recorded checkpoint names no Mac and precedes any
        /// owner, so a live counter continues from it; a live baseline
        /// continues only into a counter with the same owner. The Agent
        /// records a checkpoint at every change of a share's session set,
        /// so the bytes before it stay with the link's history and only the
        /// bytes after it reach the live counter's owner. Without that
        /// checkpoint — a share whose sole session changes, or that goes
        /// from several sessions to one, between two samples — the model
        /// re-baselines instead of charging the new Mac for old bytes.
        enum Ownership {
            case checkpoint
            /// A final checkpoint: the source ended here, so the time up
            /// to its next epoch's baseline is nobody's and moves no bytes.
            /// It never continues into a live counter: a live counter that
            /// follows it without the new epoch's checkpoint — the Agent
            /// lost its pending checkpoints, say — would otherwise be
            /// measured from before the downtime, drawing traffic across
            /// it and understating the current rate. The model
            /// re-baselines instead.
            case ended
            case live(UUID?)

            func continues(into trustID: UUID?) -> Bool {
                switch self {
                case .checkpoint: true
                case .ended: false
                case .live(let owner): owner == trustID
                }
            }

            var hasEnded: Bool {
                if case .ended = self { return true }
                return false
            }
        }

        let sessionID: UUID
        let ownership: Ownership
        /// Whether this baseline is the first of a new epoch, so the first
        /// segment measured from it begins one. A checkpoint that follows
        /// a final one, a counter that re-baselines because its epoch had
        /// ended, and the first counter after the Agent reported nothing
        /// connected all open an epoch; the flag rides the baseline until
        /// a segment reaches the history and carries it there.
        let opensEpoch: Bool
        /// The second in which this source's current epoch reached the
        /// history, once a segment carried its flag there. A second keeps
        /// its epoch only while every contribution of a source in it opens
        /// one, so a later segment of the same source inside that second —
        /// a second checkpoint of the returning session, or the live
        /// counter measured from it — reports that epoch again rather than
        /// voting away the one it belongs to. Seconds only advance, so the
        /// field stops matching of itself.
        let epochOpenedAtSecond: UInt64?
        let readBytes: UInt64
        let writtenBytes: UInt64
        let sampledAtNanoseconds: UInt64
    }

    private struct HistoryBucket {
        var sampledAtNanoseconds: UInt64
        var readBytesPerSecond: Double
        var writeBytesPerSecond: Double
        var readBytes: UInt64
        var writtenBytes: UInt64
        /// True only while every live contribution of a source in the
        /// second begins an epoch: one source that carried on across the
        /// boundary makes the second a continuation of the run before it.
        /// The sourceless zero of a disconnected sample and the segment a
        /// final checkpoint closed carry no epoch either way.
        var beginsEpoch: Bool

        var point: RotorFSPerformancePoint {
            RotorFSPerformancePoint(
                sampledAtNanoseconds: sampledAtNanoseconds,
                readBytesPerSecond: readBytesPerSecond,
                writeBytesPerSecond: writeBytesPerSecond,
                readBytes: readBytes,
                writtenBytes: writtenBytes,
                beginsEpoch: beginsEpoch)
        }
    }

    private struct HistoryContribution {
        let source: SourceKey?
        /// The Mac these bytes were attributed to when they were measured,
        /// which is what puts them on that Mac's own line as well as on
        /// the link's. Nil for everything no single Mac owns: the zero of
        /// a disconnected sample, a share serving two sessions, and every
        /// recorded checkpoint — the Agent sets no trust on one, so the
        /// bytes up to a change of owner stay the link's.
        let trustID: UUID?
        let startedAtNanoseconds: UInt64
        let sampledAtNanoseconds: UInt64
        let readBytes: UInt64
        let writtenBytes: UInt64
        let beginsEpoch: Bool
        /// Whether a final checkpoint closed this segment: its source
        /// ended at the far end of it, so the run it belongs to ends
        /// there. Such a segment carries its epoch on from the baseline
        /// before it, but it opens none for whatever follows it inside
        /// the same second, which is why it does not vote on that
        /// second's epoch.
        let endsEpoch: Bool
    }

    private struct SourceBucket {
        var elapsedNanoseconds: UInt64 = 0
        var readBytes: UInt64 = 0
        var writtenBytes: UInt64 = 0
    }

    /// One 60-second history under construction: the seconds, their
    /// sources and their epoch flags. The link keeps one of these and each
    /// Mac with attributed bytes another, so a segment's line and the
    /// link's are the same arithmetic over different contributions rather
    /// than two rules that could drift apart.
    @MainActor
    private struct HistoryAccumulator {
        var buckets: [UInt64: HistoryBucket] = [:]
        var sourceBuckets: [UInt64: [SourceKey: SourceBucket]] = [:]
        /// Each second's epoch flag, as the AND over the contributions
        /// that carry one. The zero a disconnected sample records names no
        /// source and continued nothing across the second, and neither
        /// does a segment a final checkpoint closed, so neither opens the
        /// second's epoch nor votes one away: a reconnection landing in
        /// the same second still begins its epoch.
        var epochs: [UInt64: Bool] = [:]

        mutating func add(_ contribution: HistoryContribution) {
            let second = contribution.sampledAtNanoseconds / 1_000_000_000
            var bucket = buckets[second] ?? HistoryBucket(
                sampledAtNanoseconds: contribution.sampledAtNanoseconds,
                readBytesPerSecond: 0,
                writeBytesPerSecond: 0,
                readBytes: 0,
                writtenBytes: 0,
                beginsEpoch: false)
            bucket.sampledAtNanoseconds = max(
                bucket.sampledAtNanoseconds,
                contribution.sampledAtNanoseconds)
            bucket.readBytes = saturatingAdd(
                bucket.readBytes, contribution.readBytes)
            bucket.writtenBytes = saturatingAdd(
                bucket.writtenBytes, contribution.writtenBytes)
            buckets[second] = bucket

            guard let source = contribution.source else { return }
            // The vote is the live contributions': a segment a final
            // checkpoint closed ends its run inside this second rather
            // than carrying one across it, so it neither opens the
            // second's epoch nor votes one away. A session that comes
            // back in the same second as the old epoch's final therefore
            // still begins its epoch there, and the chart breaks before
            // it instead of drawing a line across the disconnection. A
            // final that opens an epoch of its own — a whole connection
            // inside one second — still carries it.
            if !contribution.endsEpoch || contribution.beginsEpoch {
                epochs[second] =
                    (epochs[second] ?? true) && contribution.beginsEpoch
            }
            guard contribution.sampledAtNanoseconds >
                    contribution.startedAtNanoseconds else { return }
            var values = sourceBuckets[second] ?? [:]
            var sourceBucket = values[source] ?? SourceBucket()
            sourceBucket.elapsedNanoseconds = saturatingAdd(
                sourceBucket.elapsedNanoseconds,
                contribution.sampledAtNanoseconds -
                    contribution.startedAtNanoseconds)
            sourceBucket.readBytes = saturatingAdd(
                sourceBucket.readBytes, contribution.readBytes)
            sourceBucket.writtenBytes = saturatingAdd(
                sourceBucket.writtenBytes, contribution.writtenBytes)
            values[source] = sourceBucket
            sourceBuckets[second] = values
        }

        var points: [RotorFSPerformancePoint] {
            var buckets = self.buckets
            for (second, beginsEpoch) in epochs {
                buckets[second]?.beginsEpoch = beginsEpoch
            }
            for (second, values) in sourceBuckets {
                guard var bucket = buckets[second] else { continue }
                for value in values.values where value.elapsedNanoseconds > 0 {
                    let elapsed = Double(value.elapsedNanoseconds) / 1e9
                    bucket.readBytesPerSecond +=
                        Double(value.readBytes) / elapsed
                    bucket.writeBytesPerSecond +=
                        Double(value.writtenBytes) / elapsed
                }
                buckets[second] = bucket
            }
            let points = buckets.values.sorted {
                $0.sampledAtNanoseconds < $1.sampledAtNanoseconds
            }.map(\.point)
            return points
        }

        private func saturatingAdd(_ left: UInt64, _ right: UInt64) -> UInt64 {
            RotorFSPerformanceModel.saturatingAdd(left, right)
        }

    }

    private(set) var state: RotorFSPerformanceDisplayState = .loading
    private(set) var readBytesPerSecond = 0.0
    private(set) var writeBytesPerSecond = 0.0
    /// The current rate of every live counter attributed to a trusted Mac:
    /// a connection's peer, or the single session of a share. A Mac whose
    /// counter has no rate yet (a fresh baseline) is present at zero.
    private(set) var ratesByTrust: [UUID: RotorFSPerformanceRate] = [:]
    /// The current rate of live counters no single Mac owns — a share
    /// with two or more sessions — which the link aggregate alone shows.
    private(set) var unattributedRate = RotorFSPerformanceRate.zero
    private(set) var history: [RotorFSPerformancePoint] = []
    /// The same 60-second window, kept per Mac from the contributions its
    /// own counters made: what a Map segment draws under its own cable.
    /// A Mac with no attributed bytes in the window is absent, not empty.
    private(set) var historyByTrust: [UUID: [RotorFSPerformancePoint]] = [:]
    private(set) var historyWindowEndNanoseconds: UInt64 = 0
    private(set) var transports: [String] = []
    /// Surfaces currently showing this model. The poller samples at
    /// `pollingSeconds` while this is positive. No view reads it.
    @ObservationIgnored private(set) var observerCount = 0

    private var baselines: [SourceKey: Baseline] = [:]
    /// The last report of nothing connected, and whether the link has yet
    /// returned from it.
    private struct EpochBoundary {
        /// When the Agent last said nothing was connected. No segment is
        /// measured across this instant: whatever a counter measures from
        /// a baseline older than it started before the link went away and
        /// ended after it came back, so that counter re-baselines and
        /// opens a new epoch. A baseline recorded at or after it — the
        /// returning session's own checkpoint — already belongs to the new
        /// epoch, and its counter continues from it. The instant outlives
        /// the return: a source that comes back a sample later than the
        /// first still has its own segment to strand.
        let nanoseconds: UInt64
        /// Whether nothing has been live since the report. A counter with
        /// no baseline at all spans nothing, so it opens the new epoch
        /// only while the link has not yet returned; a share that joins a
        /// link already back is no reconnection and begins no epoch.
        var awaitingReturn: Bool
    }
    private var epochBoundary: EpochBoundary?
    private var previousSampleNanoseconds: UInt64?
    private var hasConfirmedSample = false
    private struct RetainedSecond {
        var contributions: [HistoryContribution] = []
        var earliestStart: UInt64 = .max
        var link: [RotorFSPerformancePoint] = []
        var peers: [UUID: [RotorFSPerformancePoint]] = [:]
    }
    private var retainedSeconds: [UInt64: RetainedSecond] = [:]
    private var contributionCount = 0

    private func appendContributions(_ additions: [HistoryContribution]) {
        for (second, values) in Dictionary(grouping: additions, by: {
            $0.sampledAtNanoseconds / 1_000_000_000
        }) {
            var bucket = retainedSeconds[second] ?? RetainedSecond()
            bucket.contributions.append(contentsOf: values)
            contributionCount += values.count
            bucket.earliestStart = min(bucket.earliestStart,
                values.map(\.startedAtNanoseconds).min() ?? .max)
            var link = HistoryAccumulator()
            var peers: [UUID: HistoryAccumulator] = [:]
            for value in bucket.contributions {
                link.add(value)
                if let trust = value.trustID {
                    peers[trust, default: HistoryAccumulator()].add(value)
                }
            }
            bucket.link = link.points
            bucket.peers = peers.mapValues(\.points)
            retainedSeconds[second] = bucket
        }
    }
    /// The poller's current pause; `beginObserving` cancels it so the first
    /// observer does not wait out an unobserved check interval.
    @ObservationIgnored private var monitorPause: Task<Void, Never>?

    private var agentMinute: RotorFSMonitoringHistory?

    var recentReadBytes: UInt64 {
        if let agentMinute { return agentMinute.link.readBytes }
        return windowContributions(seconds: 60).reduce(0) {
            Self.saturatingAdd($0, $1.readBytes)
        }
    }

    var recentWrittenBytes: UInt64 {
        if let agentMinute { return agentMinute.link.writtenBytes }
        return windowContributions(seconds: 60).reduce(0) {
            Self.saturatingAdd($0, $1.writtenBytes)
        }
    }

    /// What one Mac moved in the window, from that Mac's own 60 seconds —
    /// the same points its sparkline is drawn from, so the row's bytes and
    /// its line can never describe different minutes. A Mac with no
    /// attributed bytes in the window reads zero, which is what its
    /// absent history says.
    ///
    /// These do not sum to `recentReadBytes`, and the page says so: the
    /// aggregate also carries what no single Mac owns — a share serving
    /// two or more Macs, and the bytes every recorded checkpoint closes.
    func recentBytes(for trustID: UUID) -> (read: UInt64, written: UInt64) {
        history(for: trustID).reduce((read: UInt64(0), written: UInt64(0))) {
            (
                read: Self.saturatingAdd($0.read, $1.readBytes),
                written: Self.saturatingAdd($0.written, $1.writtenBytes)
            )
        }
    }

    /// The highest read or write rate seen in the 60-second window,
    /// including the current rates: the scale the Map's single link draws
    /// its sparkline against.
    var peakBytesPerSecond: Double {
        history.reduce(max(readBytesPerSecond, writeBytesPerSecond)) {
            max($0, $1.readBytesPerSecond, $1.writeBytesPerSecond)
        }
    }

    /// One Mac's own 60 seconds, empty until a counter of its has moved
    /// bytes.
    func history(for trustID: UUID) -> [RotorFSPerformancePoint] {
        historyByTrust[trustID] ?? []
    }

    /// The scale one Mac's sparkline is drawn against: that Mac's own
    /// peak, including its current gauge. A segment is read against
    /// itself — the artboard scales each one to its own Mac — so a busy
    /// Mac beside a quiet one does not flatten the quiet one's line.
    func peakBytesPerSecond(for trustID: UUID) -> Double {
        let rate = ratesByTrust[trustID] ?? .zero
        return history(for: trustID).reduce(
            max(rate.readBytesPerSecond, rate.writeBytesPerSecond)
        ) {
            max($0, $1.readBytesPerSecond, $1.writeBytesPerSecond)
        }
    }

    /// The transport as a link label: what the cable carries, without the
    /// protocol names the Activity page spells out.
    var transportShortTitle: String { transportLabel(short: true) }

    /// The transport with its protocol, as the Activity page spells it.
    var transportTitle: String { transportLabel(short: false) }

    private func transportLabel(short: Bool) -> String {
        let values = Set(transports)
        // The same words as RotorFSTransport.title and .shortTitle, spelled
        // out here because this file compiles on its own in the tests.
        if values.contains("mixed") || values.count > 1 {
            return short
                ? "Thunderbolt + Network"
                : "Thunderbolt RDMA + Authenticated TCP"
        }
        switch values.first {
        case "rdma": return short ? "Thunderbolt" : "Thunderbolt RDMA"
        case "authenticated_tcp": return short ? "Network" : "Authenticated TCP"
        default: return "Not connected"
        }
    }

    /// A surface that shows this model has appeared. The first observer
    /// expires the history the idle poller stopped pruning, so nothing
    /// minutes old draws as recent, then wakes the poller so it samples
    /// now rather than after its pause.
    func beginObserving() {
        observerCount += 1
        if observerCount == 1 {
            // Agent projections are fixed windows, not retained samples that
            // pruneHistory can age. Refresh them before showing a new surface.
            monitoring = nil
            agentMinute = nil
            pruneHistory(at: Self.monotonicNanoseconds())
            monitorPause?.cancel()
        }
    }

    /// A surface that showed this model has gone away; extra calls are
    /// ignored so the count never goes negative.
    func endObserving() {
        guard observerCount > 0 else { return }
        observerCount -= 1
    }

    /// Whether the poller asks the Agent at all. Nothing is fetched while
    /// no surface observes the model and the last snapshot said nothing is
    /// connected; the next observer's `beginObserving` resumes fetching.
    /// An unobserved model that is live, unavailable, or stale keeps
    /// checking so its history is warm when a surface returns.
    static func shouldFetch(
        observerCount: Int, state: RotorFSPerformanceDisplayState
    ) -> Bool {
        observerCount > 0 || state != .disconnected
    }

    /// The pause after a poll: `pollingSeconds` while a surface observes
    /// the model, so a fresh connection shows within a second of its row;
    /// `unobservedCheckSeconds` otherwise.
    static func pollingInterval(
        observerCount: Int, state: RotorFSPerformanceDisplayState
    ) -> Duration {
        observerCount > 0
            ? .seconds(pollingSeconds)
            : .seconds(unobservedCheckSeconds)
    }

    func monitor(
        fetch: @escaping @Sendable (UInt64) throws -> RotorFSServicePerformanceSnapshot
    ) async {
        while !Task.isCancelled {
            if Self.shouldFetch(observerCount: observerCount, state: state) {
                let seconds = monitoringSeconds
                let worker = Task.detached(priority: .utility) { try fetch(seconds) }
                do {
                    let sample = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    guard !Task.isCancelled else { return }
                    consume(sample)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    markPollingFailure(
                        error.localizedDescription,
                        sampledAtNanoseconds: Self.monotonicNanoseconds())
                }
            }
            await pause(for: Self.pollingInterval(
                observerCount: observerCount, state: state))
        }
    }

    /// Sleeps for `duration` unless `beginObserving` or the monitor's own
    /// cancellation ends the pause first.
    private func pause(for duration: Duration) async {
        let sleeper = Task { _ = try? await Task.sleep(for: duration) }
        monitorPause = sleeper
        defer { monitorPause = nil }
        await withTaskCancellationHandler {
            await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
    }

    func consume(_ sample: RotorFSServicePerformanceSnapshot) {
        defer {
            if let minute = sample.minute {
                history = minute.link.points
                historyByTrust = minute.byTrust.mapValues(\.points)
                historyWindowEndNanoseconds = minute.endNanoseconds
                agentMinute = minute
            }
        }
        monitoring = sample.monitoring
        if let live = sample.live, sample.minute != nil {
            readBytesPerSecond = live.total.readBytesPerSecond
            writeBytesPerSecond = live.total.writeBytesPerSecond
            ratesByTrust = live.byTrust
            unattributedRate = live.unattributed
            transports = sample.transports
            hasConfirmedSample = true
            switch sample.state {
            case .unavailable: state = .unavailable(sample.detail ?? "Performance unavailable.")
            case .disconnected: state = .disconnected
            case .available: state = readBytesPerSecond > 0 || writeBytesPerSecond > 0 ? .active : .idle
            }
            return
        }
        pruneHistory(at: sample.sampledAtNanoseconds)
        let validTransports = Set(["rdma", "authenticated_tcp", "mixed"])
        guard sample.transports.count <= 3,
              Set(sample.transports).count == sample.transports.count,
              sample.transports.allSatisfy(validTransports.contains),
              sample.state != .disconnected || sample.transports.isEmpty else {
            clearCurrentRates()
            transports = []
            state = .unavailable("RotorFS returned invalid transport telemetry.")
            return
        }
        // Only a snapshot that reports nothing discards the checkpoints it
        // was holding. The flag on any other state is a sample the Agent
        // cannot honestly have sent, and it is refused like every other
        // broken contract rather than silently dropping every baseline
        // the measurement rests on.
        guard !sample.discardedCheckpoints ||
                sample.state == .unavailable else {
            markInvalidPerformanceSample()
            return
        }
        transports = sample.transports
        switch sample.state {
        case .unavailable:
            guard sample.counters.isEmpty else {
                markInvalidPerformanceSample()
                return
            }
            // The Agent lost the checkpoints it was holding, so it can no
            // longer say whether a share changed hands and changed back
            // between this sample and the last one. No segment may be
            // measured across it: every baseline is dropped, and the
            // counters that follow re-baseline and report no rate and no
            // bytes for that one interval rather than charging another
            // Mac's traffic to the one that survived. The history is not
            // broken here — the link never stopped — so the interval
            // draws as a continuation at zero.
            if sample.discardedCheckpoints { baselines = [:] }
            baselines = Self.prunedBaselines(
                baselines, at: sample.sampledAtNanoseconds,
                retaining: [])
            hasConfirmedSample = true
            clearCurrentRates()
            state = .unavailable(
                sample.detail ?? "RotorFS performance telemetry is unavailable.")
        case .disconnected:
            guard sample.counters.allSatisfy({
                $0.completedAtNanoseconds != nil
            }) else {
                markInvalidPerformanceSample()
                return
            }
            hasConfirmedSample = true
            if sample.counters.isEmpty {
                appendZero(at: sample.sampledAtNanoseconds)
                baselines = Self.prunedBaselines(
                    baselines, at: sample.sampledAtNanoseconds,
                    retaining: [])
                previousSampleNanoseconds = sample.sampledAtNanoseconds
            } else if consumeCounters(sample) == nil {
                return
            }
            // Nothing is connected: whatever counter comes next opens a
            // new epoch, and the history breaks here rather than drawing
            // across the downtime. Only a baseline older than this
            // instant is stranded by it; a checkpoint the Agent records
            // after it bounds the epoch that follows.
            epochBoundary = EpochBoundary(
                nanoseconds: sample.sampledAtNanoseconds,
                awaitingReturn: true)
            clearCurrentRates()
            state = .disconnected
        case .available:
            guard !sample.transports.isEmpty else {
                markInvalidPerformanceSample()
                return
            }
            if let hadTransfer = consumeCounters(sample) {
                state = hadTransfer ? .active : .idle
            }
        }
    }

    func markPollingFailure(
        _ detail: String, sampledAtNanoseconds: UInt64
    ) {
        monitoring = nil
        agentMinute = nil
        pruneHistory(at: sampledAtNanoseconds)
        baselines = Self.prunedBaselines(
            baselines, at: sampledAtNanoseconds, retaining: [])
        clearCurrentRates()
        if hasConfirmedSample {
            state = .stale(
                detail.isEmpty
                    ? "The last performance sample is stale."
                    : "The last performance sample is stale: \(detail)")
        } else {
            transports = []
            state = .unavailable(
                detail.isEmpty
                    ? "RotorFS performance telemetry is unavailable."
                    : detail)
        }
    }

    private func consumeCounters(
        _ sample: RotorFSServicePerformanceSnapshot
    ) -> Bool? {
        guard sample.sampledAtNanoseconds > 0,
              !sample.counters.isEmpty,
              sample.counters.count <= 256 else {
            markInvalidPerformanceSample()
            return nil
        }
        if let previousSampleNanoseconds,
           sample.sampledAtNanoseconds <= previousSampleNanoseconds {
            clearCurrentRates()
            state = .stale(
                "The last performance sample is stale: its timestamp did not advance.")
            return nil
        }

        let checkpointCounters = sample.counters.enumerated().filter {
            $0.element.completedAtNanoseconds != nil
        }.sorted { left, right in
            let leftTime = left.element.completedAtNanoseconds!
            let rightTime = right.element.completedAtNanoseconds!
            return leftTime == rightTime
                ? left.offset < right.offset
                : leftTime < rightTime
        }.map(\.element)
        let activeCounters = sample.counters.filter {
            $0.completedAtNanoseconds == nil
        }
        guard checkpointCounters.allSatisfy({ counter in
                  guard let completedAt = counter.completedAtNanoseconds else {
                      return false
                  }
                  return completedAt > 0 &&
                      completedAt <= sample.sampledAtNanoseconds
              }),
              activeCounters.allSatisfy({
                  !$0.isFinal
              }),
              sample.state != .available || !activeCounters.isEmpty else {
            markInvalidPerformanceSample()
            return nil
        }

        var nextBaselines = baselines
        let horizon = Self.historySeconds * 1_000_000_000
        // The last report of nothing connected: no segment may be
        // measured across that instant, whichever sample brings a source
        // back. A counter with no baseline to strand starts the new epoch
        // only while the link has not yet returned.
        let boundary = epochBoundary?.nanoseconds
        let afterLinkEnded = epochBoundary?.awaitingReturn ?? false
        var checkpointContributions: [HistoryContribution] = []
        for counter in checkpointCounters {
            let completedAt = counter.completedAtNanoseconds!
            let isRecent =
                sample.sampledAtNanoseconds - completedAt <= horizon
            let key = SourceKey(
                kind: counter.kind, sourceID: counter.sourceID)
            let previous = nextBaselines[key]
            let readDelta: UInt64
            let writeDelta: UInt64
            let startedAt: UInt64
            // Whether the segment this checkpoint ends — or, when it ends
            // none, the baseline it leaves — is the first of a new epoch.
            let opensEpoch: Bool
            // The second in which the epoch this checkpoint's segment
            // belongs to reached the history, when the checkpoint
            // continues the baseline that carried it there. One that
            // re-baselines belongs to no epoch the history has yet.
            let continuedEpochSecond: UInt64?
            var replacesBaseline = true
            if let previous,
               previous.sessionID == counter.sessionID {
                if completedAt >= previous.sampledAtNanoseconds {
                    let interval =
                        completedAt - previous.sampledAtNanoseconds
                    // A non-final checkpoint after a final one opens a
                    // new epoch: no session existed between them, so the
                    // gap is not a segment. A final after a final is the
                    // stale baseline the Agent retains for a long-lived
                    // share, and its delta counts as before.
                    let afterEnded =
                        previous.ownership.hasEnded && !counter.isFinal
                    // A segment from before the report of nothing
                    // connected to a checkpoint after it spans the
                    // downtime: the difference between its ends is
                    // neither epoch's traffic, so the checkpoint
                    // re-baselines and opens the new epoch instead.
                    let spansDowntime = Self.spansEpochBoundary(
                        from: previous.sampledAtNanoseconds,
                        to: completedAt, boundary: boundary)
                    if interval < horizon, !afterEnded, !spansDowntime {
                        readDelta = counter.readBytes &- previous.readBytes
                        writeDelta = counter.writtenBytes &-
                            previous.writtenBytes
                        startedAt = previous.sampledAtNanoseconds
                        opensEpoch = previous.opensEpoch
                        continuedEpochSecond = previous.epochOpenedAtSecond
                    } else {
                        readDelta = 0
                        writeDelta = 0
                        startedAt = completedAt
                        opensEpoch = afterEnded || spansDowntime
                        continuedEpochSecond = nil
                    }
                } else {
                    readDelta = 0
                    writeDelta = 0
                    startedAt = completedAt
                    opensEpoch = false
                    continuedEpochSecond = nil
                    replacesBaseline = false
                }
            } else {
                readDelta = 0
                writeDelta = 0
                startedAt = completedAt
                // A checkpoint of a different session continues the
                // link's history — a share changing hands never stopped —
                // unless the epoch before it had ended or the Agent
                // reported nothing connected.
                opensEpoch = (previous?.ownership.hasEnded ?? false) ||
                    afterLinkEnded
                continuedEpochSecond = nil
                replacesBaseline = previous == nil ||
                    completedAt >= previous!.sampledAtNanoseconds
            }

            // The segment up to a checkpoint is history whether the
            // checkpoint is final or not: its bytes moved. The gauges show
            // only the live counters' rates since their last baseline, so
            // a Mac that took a share over mid-interval is charged from
            // the checkpoint on, and the bytes before it are the link's.
            let contributes = isRecent &&
                (startedAt < completedAt ||
                    readDelta != 0 || writeDelta != 0)
            // A segment that continues the epoch its source opened inside
            // this very second reports that epoch again: the second holds
            // one only while every contribution of the source in it does,
            // and a reconnection whose checkpoints and live counter share
            // a second would otherwise vote away its own boundary.
            let second = completedAt / 1_000_000_000
            let beginsEpoch = opensEpoch || continuedEpochSecond == second
            if replacesBaseline {
                nextBaselines[key] = Baseline(
                    sessionID: counter.sessionID,
                    ownership: counter.isFinal ? .ended : .checkpoint,
                    opensEpoch: opensEpoch && !contributes,
                    epochOpenedAtSecond: contributes && beginsEpoch
                        ? second : continuedEpochSecond,
                    readBytes: counter.readBytes,
                    writtenBytes: counter.writtenBytes,
                    sampledAtNanoseconds: completedAt)
            }
            guard contributes else { continue }
            checkpointContributions.append(HistoryContribution(
                source: key,
                // A recorded checkpoint names no Mac by contract, so the
                // bytes it closes reach the link's line and nobody's own.
                trustID: nil,
                startedAtNanoseconds: startedAt,
                sampledAtNanoseconds: completedAt,
                readBytes: readDelta,
                writtenBytes: writeDelta,
                beginsEpoch: beginsEpoch,
                endsEpoch: counter.isFinal))
        }

        var activeReadDelta: UInt64 = 0
        var activeWriteDelta: UInt64 = 0
        var activeReadRate = 0.0
        var activeWriteRate = 0.0
        var activeRatesByTrust: [UUID: RotorFSPerformanceRate] = [:]
        var activeUnattributedRate = RotorFSPerformanceRate.zero
        var activeKeys: Set<SourceKey> = []
        var activeContributions: [HistoryContribution] = []
        for counter in activeCounters {
            let key = SourceKey(
                kind: counter.kind, sourceID: counter.sourceID)
            activeKeys.insert(key)
            if let trustID = counter.trustID,
               activeRatesByTrust[trustID] == nil {
                activeRatesByTrust[trustID] = .zero
            }
            var startedAt = sample.sampledAtNanoseconds
            var readDelta: UInt64 = 0
            var writeDelta: UInt64 = 0
            // A counter that continues a baseline inherits that
            // baseline's epoch; one that re-baselines begins an epoch
            // only when the one before it had ended or the Agent reported
            // nothing connected. No segment continues across that report:
            // a baseline older than it and this counter straddle the
            // downtime, so the counter re-baselines and records neither
            // rate nor bytes for them. A baseline recorded at or after
            // the report is the new epoch's own — the returning session's
            // checkpoint — and bounds a segment that moved wholly after
            // the link came back, so the counter continues from it and
            // carries the epoch it opened.
            // A change of owner mid-interval also re-baselines, and is no
            // break in the link's history: the link carried the other
            // Mac's bytes throughout.
            let previousBaseline = nextBaselines[key]
            var beginsEpoch =
                (previousBaseline?.ownership.hasEnded ?? false) ||
                afterLinkEnded
            var continuedEpochSecond: UInt64?
            if let previous = previousBaseline,
               !Self.spansEpochBoundary(
                   from: previous.sampledAtNanoseconds,
                   to: sample.sampledAtNanoseconds,
                   boundary: boundary),
               previous.sessionID == counter.sessionID,
               previous.ownership.continues(into: counter.trustID),
               sample.sampledAtNanoseconds >= previous.sampledAtNanoseconds {
                beginsEpoch = previous.opensEpoch
                continuedEpochSecond = previous.epochOpenedAtSecond
                let interval = sample.sampledAtNanoseconds -
                    previous.sampledAtNanoseconds
                if interval < horizon {
                    startedAt = previous.sampledAtNanoseconds
                    readDelta = counter.readBytes &- previous.readBytes
                    writeDelta = counter.writtenBytes &-
                        previous.writtenBytes
                    activeReadDelta = Self.saturatingAdd(
                        activeReadDelta, readDelta)
                    activeWriteDelta = Self.saturatingAdd(
                        activeWriteDelta, writeDelta)
                    let elapsed = interval > 0
                        ? Double(interval) / 1e9 : 0
                    if elapsed > 0 {
                        let readRate = Double(readDelta) / elapsed
                        let writeRate = Double(writeDelta) / elapsed
                        activeReadRate += readRate
                        activeWriteRate += writeRate
                        if let trustID = counter.trustID {
                            activeRatesByTrust[trustID, default: .zero].add(
                                read: readRate, write: writeRate)
                        } else {
                            activeUnattributedRate.add(
                                read: readRate, write: writeRate)
                        }
                    }
                }
            }
            // As for a checkpoint: a counter measured from the checkpoint
            // that opened this source's epoch inside this very second
            // reports that epoch rather than voting it away.
            let second = sample.sampledAtNanoseconds / 1_000_000_000
            if continuedEpochSecond == second { beginsEpoch = true }
            activeContributions.append(HistoryContribution(
                source: key,
                trustID: counter.trustID,
                startedAtNanoseconds: startedAt,
                sampledAtNanoseconds: sample.sampledAtNanoseconds,
                readBytes: readDelta,
                writtenBytes: writeDelta,
                beginsEpoch: beginsEpoch,
                endsEpoch: false))
            nextBaselines[key] = Baseline(
                sessionID: counter.sessionID,
                ownership: .live(counter.trustID),
                opensEpoch: false,
                epochOpenedAtSecond: beginsEpoch
                    ? second : continuedEpochSecond,
                readBytes: counter.readBytes,
                writtenBytes: counter.writtenBytes,
                sampledAtNanoseconds: sample.sampledAtNanoseconds)
        }

        baselines = Self.prunedBaselines(
            nextBaselines, at: sample.sampledAtNanoseconds,
            retaining: activeKeys)
        // The link has returned, so a source appearing from now on with no
        // baseline at all is a share joining a live link rather than a
        // reconnection. The instant itself stays: a source whose own
        // baseline predates it still strands that baseline whenever it
        // comes back, however many samples later.
        if !activeCounters.isEmpty { epochBoundary?.awaitingReturn = false }
        hasConfirmedSample = true
        previousSampleNanoseconds = sample.sampledAtNanoseconds
        readBytesPerSecond = activeReadRate
        writeBytesPerSecond = activeWriteRate
        ratesByTrust = activeRatesByTrust
        unattributedRate = activeUnattributedRate

        appendContributions(checkpointContributions + activeContributions)
        pruneHistory(at: sample.sampledAtNanoseconds)
        return activeReadDelta != 0 || activeWriteDelta != 0
    }

    /// Whether a segment from `from` to `to` spans `boundary`, the last
    /// report of nothing connected: its baseline was taken before the
    /// downtime and its counter at or after it, so the difference between
    /// them is the traffic of neither epoch. A late checkpoint whose own
    /// instant precedes the report spans nothing: its bytes moved while
    /// the link was up, and they reach the history as that epoch's.
    private static func spansEpochBoundary(
        from: UInt64, to: UInt64, boundary: UInt64?
    ) -> Bool {
        guard let boundary else { return false }
        return from < boundary && to >= boundary
    }

    private func clearCurrentRates() {
        readBytesPerSecond = 0
        writeBytesPerSecond = 0
        ratesByTrust = [:]
        unattributedRate = .zero
    }

    private func markInvalidPerformanceSample() {
        hasConfirmedSample = true
        clearCurrentRates()
        state = .unavailable("RotorFS returned invalid performance telemetry.")
    }

    private func appendZero(at sampledAtNanoseconds: UInt64) {
        guard sampledAtNanoseconds > 0 else { return }
        appendContributions([HistoryContribution(
            source: nil,
            trustID: nil,
            startedAtNanoseconds: sampledAtNanoseconds,
            sampledAtNanoseconds: sampledAtNanoseconds,
            readBytes: 0, writtenBytes: 0, beginsEpoch: false,
            endsEpoch: false)])
        pruneHistory(at: sampledAtNanoseconds)
    }

    private func pruneHistory(at sampledAtNanoseconds: UInt64) {
        guard sampledAtNanoseconds > 0 else { return }
        historyWindowEndNanoseconds = max(
            historyWindowEndNanoseconds, sampledAtNanoseconds)
        let window = retentionSeconds * 1_000_000_000
        let start = historyWindowEndNanoseconds > window ? historyWindowEndNanoseconds - window : 0
        // Drop whole expired seconds without walking an hour of source
        // contributions. Only the boundary second needs interval filtering.
        for second in retainedSeconds.keys.sorted() {
            guard let bucket = retainedSeconds[second] else { continue }
            if (second + 1) * 1_000_000_000 <= start || contributionCount > maximumHistoryContributions {
                contributionCount -= bucket.contributions.count
                retainedSeconds[second] = nil
            }
        }
        rebuildHistory()
        if history.isEmpty {
            clearCurrentRates()
        }
    }

    private static func prunedBaselines(
        _ values: [SourceKey: Baseline], at sampledAtNanoseconds: UInt64,
        retaining requiredKeys: Set<SourceKey>
    ) -> [SourceKey: Baseline] {
        let horizon = historySeconds * 1_000_000_000
        let recent = values.filter { key, baseline in
            requiredKeys.contains(key) ||
                (baseline.sampledAtNanoseconds <= sampledAtNanoseconds &&
                    sampledAtNanoseconds - baseline.sampledAtNanoseconds <
                        horizon)
        }
        guard recent.count > maximumBaselines else { return recent }

        var result = recent.filter { requiredKeys.contains($0.key) }
        let optional = recent.filter { !requiredKeys.contains($0.key) }
            .sorted { left, right in
                if left.value.sampledAtNanoseconds !=
                    right.value.sampledAtNanoseconds {
                    return left.value.sampledAtNanoseconds >
                        right.value.sampledAtNanoseconds
                }
                if left.key.kind != right.key.kind {
                    return left.key.kind.rawValue < right.key.kind.rawValue
                }
                return left.key.sourceID.uuidString <
                    right.key.sourceID.uuidString
            }
        for (key, baseline) in optional.prefix(
            max(0, maximumBaselines - result.count)) {
            result[key] = baseline
        }
        return result
    }

    /// The 60 seconds the surfaces draw, rebuilt from the contributions
    /// still inside the window: the link's own line, and one line for
    /// each Mac whose counters carried a trust. Both are folded in the
    /// same pass, so the cost stays linear in the contributions however
    /// many Macs are on the cable, and a Mac's line is the link's
    /// arithmetic over its own bytes rather than a second rule.
    private func rebuildHistory() {
        var link = HistoryAccumulator()
        var byTrust: [UUID: HistoryAccumulator] = [:]
        for contribution in windowContributions(seconds: 60) {
            link.add(contribution)
            guard let trustID = contribution.trustID else { continue }
            byTrust[trustID, default: HistoryAccumulator()].add(contribution)
        }
        history = link.points
        historyByTrust = byTrust.mapValues(\.points)
    }

    private func windowContributions(seconds: UInt64) -> [HistoryContribution] {
        let duration = seconds * 1_000_000_000
        let start = historyWindowEndNanoseconds > duration
            ? historyWindowEndNanoseconds - duration : 0
        return retainedSeconds.filter { ($0.key + 1) * 1_000_000_000 > start }
            .sorted { $0.key < $1.key }.flatMap { $0.value.contributions }.filter {
                $0.startedAtNanoseconds >= start &&
                    $0.sampledAtNanoseconds <= historyWindowEndNanoseconds
            }
    }

    func projection(seconds requested: UInt64) -> RotorFSMonitoringHistory {
        let seconds: UInt64 = [60, 300, 600, 1800, 3600].contains(requested) ? requested : 60
        let duration = seconds * 1_000_000_000
        let start = historyWindowEndNanoseconds > duration ? historyWindowEndNanoseconds - duration : 0
        var linkPoints: [RotorFSPerformancePoint] = []
        var peerPoints: [UUID: [RotorFSPerformancePoint]] = [:]
        for (second, bucket) in retainedSeconds.sorted(by: { $0.key < $1.key })
            where (second + 1) * 1_000_000_000 > start {
            if bucket.earliestStart >= start {
                linkPoints += bucket.link
                for (trust, points) in bucket.peers { peerPoints[trust, default: []] += points }
            } else {
                var link = HistoryAccumulator()
                var peers: [UUID: HistoryAccumulator] = [:]
                for contribution in bucket.contributions where contribution.startedAtNanoseconds >= start {
                    link.add(contribution)
                    if let trust = contribution.trustID {
                        peers[trust, default: HistoryAccumulator()].add(contribution)
                    }
                }
                linkPoints += link.points
                for (trust, accumulator) in peers { peerPoints[trust, default: []] += accumulator.points }
            }
        }
        func series(_ points: [RotorFSPerformancePoint]) -> RotorFSMonitoringSeries {
            RotorFSMonitoringSeries(
                points: Self.displayPoints(points, seconds: seconds),
                readBytes: points.reduce(0) { Self.saturatingAdd($0, $1.readBytes) },
                writtenBytes: points.reduce(0) { Self.saturatingAdd($0, $1.writtenBytes) },
                peak: points.reduce(0) { max($0, $1.readBytesPerSecond, $1.writeBytesPerSecond) })
        }
        return RotorFSMonitoringHistory(seconds: seconds,
            endNanoseconds: historyWindowEndNanoseconds,
            link: series(linkPoints), byTrust: peerPoints.mapValues(series))
    }

    /// The width of a display bin for a range, or nil for the minute,
    /// whose points are the samples themselves. Bins are aligned to the
    /// clock, so an instant's bin is the instant divided by the width.
    static func displayBinNanoseconds(seconds: UInt64) -> UInt64? {
        seconds == 60 ? nil : max(1, (seconds + 239) / 240) * 1_000_000_000
    }

    /// At most 241 display bins (including partial edge bins). Each bin shows the measured read/write
    /// maxima, never their average; totals always use the unreduced data.
    /// A bin containing a gap is isolated on both sides, so reduction
    /// cannot draw a connection through missing observations.
    static func displayPoints(_ points: [RotorFSPerformancePoint], seconds: UInt64)
        -> [RotorFSPerformancePoint] {
        guard let width = displayBinNanoseconds(seconds: seconds) else { return points }
        var result: [RotorFSPerformancePoint] = []
        var previous: UInt64?
        var breakNext = false
        for group in Dictionary(grouping: points, by: { $0.sampledAtNanoseconds / width })
            .sorted(by: { $0.key < $1.key }) {
            let values = group.value
            var broken = false
            for point in values {
                if point.beginsEpoch || previous.map({ point.sampledAtNanoseconds - $0 >= 6_000_000_000 }) == true {
                    broken = true
                }
                previous = point.sampledAtNanoseconds
            }
            guard let last = values.last else { continue }
            result.append(RotorFSPerformancePoint(
                sampledAtNanoseconds: last.sampledAtNanoseconds,
                readBytesPerSecond: values.map(\.readBytesPerSecond).max() ?? 0,
                writeBytesPerSecond: values.map(\.writeBytesPerSecond).max() ?? 0,
                readBytes: values.reduce(0) { saturatingAdd($0, $1.readBytes) },
                writtenBytes: values.reduce(0) { saturatingAdd($0, $1.writtenBytes) },
                beginsEpoch: broken || breakNext))
            breakNext = broken
        }
        return result
    }

    private static func saturatingAdd(_ left: UInt64, _ right: UInt64) -> UInt64 {
        let (value, overflow) = left.addingReportingOverflow(right)
        return overflow ? UInt64.max : value
    }

    private static func monotonicNanoseconds() -> UInt64 {
        var value = timespec()
        guard clock_gettime(CLOCK_MONOTONIC_RAW, &value) == 0 else { return 0 }
        return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }
}
