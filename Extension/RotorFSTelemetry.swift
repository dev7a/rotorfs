import Foundation
import OSLog
import RotorFSCore

/// The extension's telemetry, at the info level under the `fskit` category
/// (RotorFSLog.fskit): the readers' events, and the read report over windows
/// of about a second, the first of which opens when the telemetry is first
/// used, at the latest when the extension's first share connects. The
/// report's counters are Rust's (CoreRust/src/read_report.rs), kept as the
/// share volume admits and answers each read; each report is followed by the
/// process's cumulative read profile and the read timeline since the last
/// report. The process's cumulative write profile is logged about once a
/// second while the volume writes, with a read report or without one
/// (CoreRust/src/write_profile.rs). Every field is a `key=value` pair whose
/// key, place in its line and format stay fixed, so a script can parse the
/// log. Labels, event names, counters and an event's detail are public; an
/// event's text is private.
final class RotorFSTelemetry: Sendable {
    static let shared = RotorFSTelemetry()

    private init() { RotorFSReadReportOpen() }

    /// Logs `event` with its `detail`, fixed words and numbers only, such
    /// as an errno, and its `text`, free-form text such as an error's, which
    /// the line carries private; an event either always has a text or never
    /// does.
    func recordEvent(_ event: String, detail: String, text: String? = nil) {
        if let text {
            RotorFSLog.fskit.info(
                "event=\(event, privacy: .public) detail=\(detail, privacy: .public) text=\(text, privacy: .private)")
        } else {
            RotorFSLog.fskit.info("event=\(event, privacy: .public) detail=\(detail, privacy: .public)")
        }
    }

    /// Logs a report labeled `label` now.
    func flush(label: String) { report(label: label, force: true) }

    /// Logs a report labeled `label` when one is due: when `force` asks for
    /// one, or once a second has passed since the last; an unforced report
    /// another thread is logging is left to it. A read or a flush of writes
    /// asks: the read report is logged only when a read was admitted since
    /// the last, or when forced, and the write profile when it is due.
    func report(label: String, force: Bool) {
        var writes = RotorFSWriteProfileSnapshot()
        if RotorFSWriteProfileTake(force, &writes) { writeProfile(label: label, writes) }
        var report = RotorFSReadReport()
        guard RotorFSReadReportTake(force, &report), force || report.callbacks != 0 else { return }
        // A Mac in Low Power Mode does not keep its clock up for reads
        // (CoreRust/src/read_warmth.rs); a change shows with the next report.
        RotorFSReadWarmthAllow(!ProcessInfo.processInfo.isLowPowerModeEnabled)
        RotorFSLog.fskit.info(
            """
            read_report label=\(label, privacy: .public) callbacks=\(report.callbacks) \
            callbacks_per_s=\(report.callbacksPerSecond, format: .fixed(precision: 1)) \
            bytes=\(report.bytes) GB_per_s=\(report.gigabytesPerSecond, format: .fixed(precision: 3)) \
            request_min=\(report.requestMinimum) request_max=\(report.requestMaximum) \
            request_latest=\(report.requestLatest) max_concurrency=\(report.maximumConcurrency) \
            extension_cpu_percent=\(report.cpuPercent, format: .fixed(precision: 1)) \
            total_callbacks=\(report.totalCallbacks) total_bytes=\(report.totalBytes)
            """)
        profile(label: label, RotorFSReadProfileReadSnapshot())
        trace(label: label)
    }

    /// Logs the process's cumulative read profile `p`, labeled `label`, as
    /// one line. One log message carries at most 48 arguments and about a
    /// kilobyte, in which a number takes ten bytes whatever its digits and a
    /// string its characters: the label and the first 41 counters are the
    /// message's own arguments, and the last twelve are composed into its
    /// last, so the whole line is kept at any count.
    func profile(label: String, _ p: RotorFSReadProfileSnapshot) {
        let gaps = p.arrivalGaps
        let groups = p.laneGroups
        let tail = """
            lane_groups_1=\(groups.0) lane_groups_2=\(groups.1) lane_groups_3_4=\(groups.2) \
            lane_groups_5_8=\(groups.3) lane_groups_9_11=\(groups.4) lane_groups_12=\(groups.5) \
            lane_group_jobs=\(p.laneGroupJobs) verified_replies=\(p.verifiedReplies) \
            verified_reply_lead_ns=\(p.verifiedReplyLeadNS) event_waits=\(p.eventWaits) \
            event_sleeps=\(p.eventSleeps) event_sleep_ns=\(p.eventSleepNS)
            """
        RotorFSLog.fskit.info(
            """
            read_profile label=\(label, privacy: .public) cumulative=1 \
            queued=\(p.queuedReads) queue_wait_ns=\(p.queueWaitNS) reads=\(p.executedReads) \
            execution_ns=\(p.readExecutionNS) read_bytes=\(p.readBytes) failed=\(p.failedReads) \
            cache_hits=\(p.cacheHits) cache_misses=\(p.cacheMisses) cache_wait_ns=\(p.cacheWaitNS) \
            handle_switches=\(p.handleSwitches) handle_drain_ns=\(p.handleDrainNS) \
            demand_ranges=\(p.demandRanges) demand_bytes=\(p.demandBytes) \
            prefetch_ranges=\(p.prefetchRanges) prefetch_bytes=\(p.prefetchBytes) \
            control_requests=\(p.controlRequests) control_setup_ns=\(p.controlSetupNS) \
            dma_wait_ns=\(p.dmaWaitNS) batch_cohorts=\(p.batchCohorts) \
            batch_entries=\(p.batchEntries) batch_failures=\(p.batchFailures) \
            batch_requests=\(p.batchRequests) batch_miss_entries=\(p.batchMissEntries) \
            batch_join_ns=\(p.batchJoinNS) batch_engine_ns=\(p.batchEngineNS) \
            batch_post_ns=\(p.batchPostNS) batch_verify_ns=\(p.batchVerifyNS) \
            batch_ack_ns=\(p.batchAckNS) batch_hit_copy_ns=\(p.batchHitCopyNS) \
            batch_miss_copy_ns=\(p.batchMissCopyNS) batch_control_ns=\(p.batchControlNS) \
            batch_receive_ns=\(p.batchReceiveNS) batch_early_polls=\(p.batchEarlyPolls) \
            batch_early_retired_groups=\(p.batchEarlyRetiredGroups) \
            batch_early_ns=\(p.batchEarlyNS) gap_lt10us=\(gaps.0) gap_lt50us=\(gaps.1) \
            gap_lt100us=\(gaps.2) gap_lt250us=\(gaps.3) gap_lt1ms=\(gaps.4) gap_ge1ms=\(gaps.5) \
            \(tail, privacy: .public)
            """)
    }

    /// Logs the process's cumulative write profile `p`, labeled `label`, as
    /// one line.
    func writeProfile(label: String, _ p: RotorFSWriteProfileSnapshot) {
        RotorFSLog.fskit.info(
            """
            write_profile label=\(label, privacy: .public) cumulative=1 \
            writes=\(p.writes) write_bytes=\(p.writeBytes) waits=\(p.waits) \
            wait_ns=\(p.waitNS) wait_line_max_ns=\(p.waitLineMaxNS) \
            waits_full=\(p.waitsFull) waits_reads=\(p.waitsReads) \
            waits_fenced=\(p.waitsFenced) flushes=\(p.flushes) flush_ns=\(p.flushNS) \
            batches=\(p.batches) batch_bytes=\(p.batchBytes) \
            batch_failures=\(p.batchFailures) batch_copy_wait_ns=\(p.batchCopyWaitNS) \
            batch_read_wait_ns=\(p.batchReadWaitNS) batch_send_ns=\(p.batchSendNS) \
            drains=\(p.drains) drain_ns=\(p.drainNS)
            """)
    }

    /// Logs the read timeline since the last report, sixteen events per
    /// line. A busy interval is drained unlogged so the ring keeps the next
    /// quiet one.
    private func trace(label: String) {
        let events = 16
        let busy: UInt64 = 4096
        let pending = RotorFSReadTracePending()
        var words = [UInt64](repeating: 0, count: events * 3)
        var dropped: UInt64 = 0
        var drained: UInt64 = 0
        while drained < pending {
            let count = words.withUnsafeMutableBufferPointer {
                RotorFSReadTraceDrain($0.baseAddress, events * 3, &dropped)
            }
            if count == 0 { break }
            drained += UInt64(count)
            if pending > busy { continue }
            let data = words[..<(count * 3)].map(Self.hex).joined()
            RotorFSLog.fskit.info(
                "read_trace label=\(label, privacy: .public) events=\(count) data=\(data, privacy: .public)"
            )
        }
        if pending > busy || dropped != 0 {
            RotorFSLog.fskit.info(
                """
                read_trace label=\(label, privacy: .public) unlogged=\(pending > busy ? drained : 0) \
                dropped=\(dropped)
                """)
        }
    }

    /// A word as sixteen lowercase hexadecimal digits.
    private static func hex(_ word: UInt64) -> String {
        let digits = String(word, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}
