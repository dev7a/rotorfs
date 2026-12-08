//! Process-cumulative read diagnostics, separate from the performance page and
//! wire protocol. Relaxed counters are observational, never synchronization.
use std::{
    sync::atomic::{AtomicU64, Ordering::Relaxed},
    time::{Duration, Instant},
};

static QUEUED_READS: AtomicU64 = AtomicU64::new(0);
static QUEUE_WAIT_NS: AtomicU64 = AtomicU64::new(0);
static EXECUTED_READS: AtomicU64 = AtomicU64::new(0);
static READ_EXECUTION_NS: AtomicU64 = AtomicU64::new(0);
static READ_BYTES: AtomicU64 = AtomicU64::new(0);
static FAILED_READS: AtomicU64 = AtomicU64::new(0);
static CACHE_HITS: AtomicU64 = AtomicU64::new(0);
static CACHE_MISSES: AtomicU64 = AtomicU64::new(0);
static CACHE_WAIT_NS: AtomicU64 = AtomicU64::new(0);
static HANDLE_SWITCHES: AtomicU64 = AtomicU64::new(0);
static HANDLE_DRAIN_NS: AtomicU64 = AtomicU64::new(0);
static DEMAND_RANGES: AtomicU64 = AtomicU64::new(0);
static DEMAND_BYTES: AtomicU64 = AtomicU64::new(0);
static PREFETCH_RANGES: AtomicU64 = AtomicU64::new(0);
static PREFETCH_BYTES: AtomicU64 = AtomicU64::new(0);
static CONTROL_REQUESTS: AtomicU64 = AtomicU64::new(0);
static CONTROL_SETUP_NS: AtomicU64 = AtomicU64::new(0);
static DMA_WAIT_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_COHORTS: AtomicU64 = AtomicU64::new(0);
static BATCH_ENTRIES: AtomicU64 = AtomicU64::new(0);
static BATCH_FAILURES: AtomicU64 = AtomicU64::new(0);
static BATCH_REQUESTS: AtomicU64 = AtomicU64::new(0);
static BATCH_MISS_ENTRIES: AtomicU64 = AtomicU64::new(0);
static BATCH_JOIN_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_ENGINE_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_POST_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_VERIFY_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_ACK_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_HIT_COPY_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_MISS_COPY_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_CONTROL_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_RECEIVE_NS: AtomicU64 = AtomicU64::new(0);
static BATCH_EARLY_POLLS: AtomicU64 = AtomicU64::new(0);
static BATCH_EARLY_RETIRED_GROUPS: AtomicU64 = AtomicU64::new(0);
static BATCH_EARLY_NS: AtomicU64 = AtomicU64::new(0);
static ARRIVAL_GAPS: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
static LANE_GROUPS: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
static LANE_GROUP_JOBS: AtomicU64 = AtomicU64::new(0);
static VERIFIED_REPLIES: AtomicU64 = AtomicU64::new(0);
static VERIFIED_REPLY_LEAD_NS: AtomicU64 = AtomicU64::new(0);

/// Stack-only accumulation for one foreground cohort. Phase clocks include
/// failed attempts and retry work. Engine contains control/post/receive/verify/
/// ACK; control also contains the initial receive post, so these are not all
/// additive. Copy phases include the selected cache lookup/copy/accounting call.
#[derive(Default)]
pub(crate) struct BatchPhases {
    pub(crate) requests: u64,
    pub(crate) miss_entries: u64,
    pub(crate) join_ns: u64,
    pub(crate) engine_ns: u64,
    pub(crate) post_ns: u64,
    pub(crate) verify_ns: u64,
    pub(crate) ack_ns: u64,
    pub(crate) hit_copy_ns: u64,
    // Every group's copies precede the ACK, nested inside engine_ns.
    pub(crate) miss_copy_ns: u64,
    pub(crate) control_ns: u64,
    pub(crate) receive_ns: u64,
    pub(crate) early_polls: u64,
    pub(crate) early_retired_groups: u64,
    // Early CQ poll plus next-group posting, nested inside engine_ns; its poll
    // subset also contributes to receive_ns. No waiting/control/CRC is included.
    pub(crate) early_ns: u64,
}

// The C field order is RotorFSReadProfileSnapshot's. This is a local
// process ABI, not an extension to the on-disk telemetry or wire formats.
#[repr(C)]
pub struct Snapshot {
    queued_reads: u64,
    queue_wait_ns: u64,
    executed_reads: u64,
    read_execution_ns: u64,
    read_bytes: u64,
    failed_reads: u64,
    cache_hits: u64,
    cache_misses: u64,
    cache_wait_ns: u64,
    handle_switches: u64,
    handle_drain_ns: u64,
    demand_ranges: u64,
    demand_bytes: u64,
    prefetch_ranges: u64,
    prefetch_bytes: u64,
    control_requests: u64,
    control_setup_ns: u64,
    dma_wait_ns: u64,
    batch_cohorts: u64,
    batch_entries: u64,
    batch_failures: u64,
    batch_requests: u64,
    batch_miss_entries: u64,
    batch_join_ns: u64,
    batch_engine_ns: u64,
    batch_post_ns: u64,
    batch_verify_ns: u64,
    batch_ack_ns: u64,
    batch_hit_copy_ns: u64,
    batch_miss_copy_ns: u64,
    batch_control_ns: u64,
    batch_receive_ns: u64,
    batch_early_polls: u64,
    batch_early_retired_groups: u64,
    batch_early_ns: u64,
    arrival_gaps: [u64; 6],
    lane_groups: [u64; 6],
    lane_group_jobs: u64,
    verified_replies: u64,
    verified_reply_lead_ns: u64,
    pub(crate) event_waits: u64,
    pub(crate) event_sleeps: u64,
    pub(crate) event_sleep_ns: u64,
}

core_layout! {
    RotorFSReadProfileSnapshot(Snapshot): size 424, align 8 {
        queuedReads = queued_reads: 0,
        queueWaitNS = queue_wait_ns: 8,
        executedReads = executed_reads: 16,
        readExecutionNS = read_execution_ns: 24,
        readBytes = read_bytes: 32,
        failedReads = failed_reads: 40,
        cacheHits = cache_hits: 48,
        cacheMisses = cache_misses: 56,
        cacheWaitNS = cache_wait_ns: 64,
        handleSwitches = handle_switches: 72,
        handleDrainNS = handle_drain_ns: 80,
        demandRanges = demand_ranges: 88,
        demandBytes = demand_bytes: 96,
        prefetchRanges = prefetch_ranges: 104,
        prefetchBytes = prefetch_bytes: 112,
        controlRequests = control_requests: 120,
        controlSetupNS = control_setup_ns: 128,
        dmaWaitNS = dma_wait_ns: 136,
        batchCohorts = batch_cohorts: 144,
        batchEntries = batch_entries: 152,
        batchFailures = batch_failures: 160,
        batchRequests = batch_requests: 168,
        batchMissEntries = batch_miss_entries: 176,
        batchJoinNS = batch_join_ns: 184,
        batchEngineNS = batch_engine_ns: 192,
        batchPostNS = batch_post_ns: 200,
        batchVerifyNS = batch_verify_ns: 208,
        batchAckNS = batch_ack_ns: 216,
        batchHitCopyNS = batch_hit_copy_ns: 224,
        batchMissCopyNS = batch_miss_copy_ns: 232,
        batchControlNS = batch_control_ns: 240,
        batchReceiveNS = batch_receive_ns: 248,
        batchEarlyPolls = batch_early_polls: 256,
        batchEarlyRetiredGroups = batch_early_retired_groups: 264,
        batchEarlyNS = batch_early_ns: 272,
        arrivalGaps = arrival_gaps: 280,
        laneGroups = lane_groups: 328,
        laneGroupJobs = lane_group_jobs: 376,
        verifiedReplies = verified_replies: 384,
        verifiedReplyLeadNS = verified_reply_lead_ns: 392,
        eventWaits = event_waits: 400,
        eventSleeps = event_sleeps: 408,
        eventSleepNS = event_sleep_ns: 416,
    }
}

pub(crate) fn elapsed_ns(started: Instant) -> u64 {
    started.elapsed().as_nanos().min(u64::MAX as u128) as u64
}

pub(crate) fn record_queue_wait(elapsed_ns: u64) {
    QUEUED_READS.fetch_add(1, Relaxed);
    QUEUE_WAIT_NS.fetch_add(elapsed_ns, Relaxed);
}

pub(crate) fn record_read(elapsed_ns: u64, bytes: usize, failed: bool) {
    EXECUTED_READS.fetch_add(1, Relaxed);
    READ_EXECUTION_NS.fetch_add(elapsed_ns, Relaxed);
    READ_BYTES.fetch_add(bytes as u64, Relaxed);
    if failed {
        FAILED_READS.fetch_add(1, Relaxed);
    }
}

pub(crate) fn record_cache_hit() {
    CACHE_HITS.fetch_add(1, Relaxed);
}

pub(crate) fn record_cache_miss() {
    CACHE_MISSES.fetch_add(1, Relaxed);
}

pub(crate) fn record_cache_wait(elapsed_ns: u64) {
    CACHE_WAIT_NS.fetch_add(elapsed_ns, Relaxed);
}

pub(crate) fn record_handle_switch(elapsed_ns: u64) {
    HANDLE_SWITCHES.fetch_add(1, Relaxed);
    HANDLE_DRAIN_NS.fetch_add(elapsed_ns, Relaxed);
}

pub(crate) fn record_range(prefetch: bool, bytes: u64) {
    let (ranges, total_bytes) = if prefetch {
        (&PREFETCH_RANGES, &PREFETCH_BYTES)
    } else {
        (&DEMAND_RANGES, &DEMAND_BYTES)
    };
    ranges.fetch_add(1, Relaxed);
    total_bytes.fetch_add(bytes, Relaxed);
}

pub(crate) fn record_control(elapsed_ns: u64) {
    CONTROL_REQUESTS.fetch_add(1, Relaxed);
    CONTROL_SETUP_NS.fetch_add(elapsed_ns, Relaxed);
}

pub(crate) fn record_dma_wait(elapsed_ns: u64) {
    DMA_WAIT_NS.fetch_add(elapsed_ns, Relaxed);
}

pub(crate) fn record_batch(entries: usize, failed: bool, phases: &BatchPhases) {
    BATCH_COHORTS.fetch_add(1, Relaxed);
    BATCH_ENTRIES.fetch_add(entries as u64, Relaxed);
    BATCH_FAILURES.fetch_add(u64::from(failed), Relaxed);
    BATCH_REQUESTS.fetch_add(phases.requests, Relaxed);
    BATCH_MISS_ENTRIES.fetch_add(phases.miss_entries, Relaxed);
    BATCH_JOIN_NS.fetch_add(phases.join_ns, Relaxed);
    BATCH_ENGINE_NS.fetch_add(phases.engine_ns, Relaxed);
    BATCH_POST_NS.fetch_add(phases.post_ns, Relaxed);
    BATCH_VERIFY_NS.fetch_add(phases.verify_ns, Relaxed);
    BATCH_ACK_NS.fetch_add(phases.ack_ns, Relaxed);
    BATCH_HIT_COPY_NS.fetch_add(phases.hit_copy_ns, Relaxed);
    BATCH_MISS_COPY_NS.fetch_add(phases.miss_copy_ns, Relaxed);
    BATCH_CONTROL_NS.fetch_add(phases.control_ns, Relaxed);
    BATCH_RECEIVE_NS.fetch_add(phases.receive_ns, Relaxed);
    BATCH_EARLY_POLLS.fetch_add(phases.early_polls, Relaxed);
    BATCH_EARLY_RETIRED_GROUPS.fetch_add(phases.early_retired_groups, Relaxed);
    BATCH_EARLY_NS.fetch_add(phases.early_ns, Relaxed);
}

/// Gap between consecutive read callbacks on a volume: <10 us, <50 us,
/// <100 us, <250 us, <1 ms or longer.
pub(crate) fn record_arrival_gap(gap: Duration) {
    const BOUNDS_NS: [u128; 5] = [10_000, 50_000, 100_000, 250_000, 1_000_000];
    let gap = gap.as_nanos();
    ARRIVAL_GAPS[BOUNDS_NS.iter().take_while(|&&bound| gap >= bound).count()].fetch_add(1, Relaxed);
}

/// One lane-owner turn serving `jobs` requests: 1, 2, 3-4, 5-8, 9-11 or 12.
pub(crate) fn record_lane_group(jobs: usize) {
    let bucket = match jobs {
        ..=1 => 0,
        2 => 1,
        3..=4 => 2,
        5..=8 => 3,
        9..=11 => 4,
        _ => 5,
    };
    LANE_GROUPS[bucket].fetch_add(1, Relaxed);
    LANE_GROUP_JOBS.fetch_add(jobs as u64, Relaxed);
}

/// A read callback replied once its bytes were verified, `lead_ns` before
/// the lane transaction that delivered them returned.
pub(crate) fn record_verified_reply(lead_ns: u64) {
    VERIFIED_REPLIES.fetch_add(1, Relaxed);
    VERIFIED_REPLY_LEAD_NS.fetch_add(lead_ns, Relaxed);
}

#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReadProfileReadSnapshot() -> Snapshot {
    // The extension's waits on its region's seats (region.rs).
    let [event_waits, event_sleeps, event_sleep_ns] = crate::region::event_waits();
    Snapshot {
        queued_reads: QUEUED_READS.load(Relaxed),
        queue_wait_ns: QUEUE_WAIT_NS.load(Relaxed),
        executed_reads: EXECUTED_READS.load(Relaxed),
        read_execution_ns: READ_EXECUTION_NS.load(Relaxed),
        read_bytes: READ_BYTES.load(Relaxed),
        failed_reads: FAILED_READS.load(Relaxed),
        cache_hits: CACHE_HITS.load(Relaxed),
        cache_misses: CACHE_MISSES.load(Relaxed),
        cache_wait_ns: CACHE_WAIT_NS.load(Relaxed),
        handle_switches: HANDLE_SWITCHES.load(Relaxed),
        handle_drain_ns: HANDLE_DRAIN_NS.load(Relaxed),
        demand_ranges: DEMAND_RANGES.load(Relaxed),
        demand_bytes: DEMAND_BYTES.load(Relaxed),
        prefetch_ranges: PREFETCH_RANGES.load(Relaxed),
        prefetch_bytes: PREFETCH_BYTES.load(Relaxed),
        control_requests: CONTROL_REQUESTS.load(Relaxed),
        control_setup_ns: CONTROL_SETUP_NS.load(Relaxed),
        dma_wait_ns: DMA_WAIT_NS.load(Relaxed),
        batch_cohorts: BATCH_COHORTS.load(Relaxed),
        batch_entries: BATCH_ENTRIES.load(Relaxed),
        batch_failures: BATCH_FAILURES.load(Relaxed),
        batch_requests: BATCH_REQUESTS.load(Relaxed),
        batch_miss_entries: BATCH_MISS_ENTRIES.load(Relaxed),
        batch_join_ns: BATCH_JOIN_NS.load(Relaxed),
        batch_engine_ns: BATCH_ENGINE_NS.load(Relaxed),
        batch_post_ns: BATCH_POST_NS.load(Relaxed),
        batch_verify_ns: BATCH_VERIFY_NS.load(Relaxed),
        batch_ack_ns: BATCH_ACK_NS.load(Relaxed),
        batch_hit_copy_ns: BATCH_HIT_COPY_NS.load(Relaxed),
        batch_miss_copy_ns: BATCH_MISS_COPY_NS.load(Relaxed),
        batch_control_ns: BATCH_CONTROL_NS.load(Relaxed),
        batch_receive_ns: BATCH_RECEIVE_NS.load(Relaxed),
        batch_early_polls: BATCH_EARLY_POLLS.load(Relaxed),
        batch_early_retired_groups: BATCH_EARLY_RETIRED_GROUPS.load(Relaxed),
        batch_early_ns: BATCH_EARLY_NS.load(Relaxed),
        arrival_gaps: ARRIVAL_GAPS.each_ref().map(|count| count.load(Relaxed)),
        lane_groups: LANE_GROUPS.each_ref().map(|count| count.load(Relaxed)),
        lane_group_jobs: LANE_GROUP_JOBS.load(Relaxed),
        verified_replies: VERIFIED_REPLIES.load(Relaxed),
        verified_reply_lead_ns: VERIFIED_REPLY_LEAD_NS.load(Relaxed),
        event_waits,
        event_sleeps,
        event_sleep_ns,
    }
}

const _: () = assert!(size_of::<Snapshot>() == 53 * size_of::<u64>());

/// One server read transaction, from becoming the lane's current one (taken
/// at idle, or promoted from successor) until the next does or the lane is
/// idle; excluding preflight/control and aggregate updates. These phases are
/// exclusive lane-thread time, charged per callback. Preparation includes
/// speculative/retry and successor work on the lane thread; messages its
/// helper threads prepare count only in helper_parts. SEND polling is the
/// session's polls of its channel made while a cell of it was queued or in
/// flight, and ACK polling those made with none, failed ones included: a
/// threaded front's poll reads its channel's version and the events that
/// wait, and polls no queue, since the link's thread does. Overhead is the
/// rest of the transaction's time. The successor counts and times and the
/// cold first post time are no phases: they overlap the phases and the
/// preflight. Neither are the waits below: the slot waits and the rests lie
/// within overhead, and a take lies before its transaction began, or within
/// the one it followed. Clocks/counters never alter transfer decisions.
/// Concurrent operation totals may exceed process wall time.
#[derive(Clone, Default)]
pub(crate) struct ServerReadPhases {
    pub(crate) prepare_calls: u64,
    pub(crate) send_posts: u64,
    pub(crate) send_polls: u64,
    pub(crate) ack_polls: u64,
    pub(crate) total_ns: u64,
    pub(crate) prepare_ns: u64,
    pub(crate) post_ns: u64,
    pub(crate) send_poll_ns: u64,
    pub(crate) ack_poll_ns: u64,
    pub(crate) overhead_ns: u64,
    /// Successor batches admitted while this transaction was in flight; of
    /// those, the ones whose first part was prepared when the final group of
    /// the pass in progress completed, and the ones a retry of that pass
    /// dropped. The boundary sums, per successor, the time from that final
    /// completion to the successor's first post.
    pub(crate) successors: u64,
    pub(crate) successors_ready: u64,
    pub(crate) successors_abandoned: u64,
    pub(crate) boundary_ns: u64,
    /// For a transaction an idle lane took: the time from the take to its
    /// first data SEND post, its checks and first part included.
    pub(crate) cold_first_post_ns: u64,
    /// Messages prepared on helper threads, outside the lane thread's phases.
    pub(crate) helper_parts: u64,
    /// Batch entries or READ messages advised before their preads
    /// (read_advice.rs).
    pub(crate) advised: u64,
    /// The requests the session took, at idle or as a successor, and the
    /// time from each REQUEST's landing to its take; of those, the ones
    /// that landed while the session slept.
    pub(crate) takes: u64,
    pub(crate) take_ns: u64,
    pub(crate) takes_parked: u64,
    /// The groups planned, and the time each took to get its pool slots
    /// (`Lane::slots`), its fill's start included.
    pub(crate) slot_waits: u64,
    pub(crate) slot_wait_ns: u64,
    /// The rests of the lane loop while no part could be queued
    /// (`Lane::pace`), by how each ended, each kind with its time: those a
    /// change ended while the loop watched the count, those a wake ended
    /// once it parked, and those that rested their whole slice. Then the
    /// rests of the last kind after which the loop at once found news that
    /// moved no count: a part a helper prepared, an event or a group to
    /// plan (`missed`), whose change came with no signal.
    pub(crate) rests_watched: u64,
    pub(crate) rest_watched_ns: u64,
    pub(crate) rests_woken: u64,
    pub(crate) rest_woken_ns: u64,
    pub(crate) rests_slice: u64,
    pub(crate) rest_slice_ns: u64,
    pub(crate) rest_missed: u64,
}

impl ServerReadPhases {
    pub(crate) fn finish(&mut self, started: Instant) {
        self.total_ns = elapsed_ns(started);
        self.overhead_ns = self
            .total_ns
            .saturating_sub(self.prepare_ns + self.post_ns + self.send_poll_ns + self.ack_poll_ns);
    }
}

/// One kind's totals, as the server's read profile lines report them.
#[derive(Default)]
#[repr(C)]
pub(crate) struct ServerReadSnapshot {
    pub(crate) operations: u64,
    pub(crate) failures: u64,
    pub(crate) entries: u64,
    pub(crate) bytes: u64,
    pub(crate) successful_bytes: u64,
    pub(crate) prepare_calls: u64,
    pub(crate) send_posts: u64,
    pub(crate) send_polls: u64,
    pub(crate) ack_polls: u64,
    pub(crate) total_ns: u64,
    pub(crate) prepare_ns: u64,
    pub(crate) post_ns: u64,
    pub(crate) send_poll_ns: u64,
    pub(crate) ack_poll_ns: u64,
    pub(crate) overhead_ns: u64,
    pub(crate) successors: u64,
    pub(crate) successors_ready: u64,
    pub(crate) successors_abandoned: u64,
    pub(crate) boundary_ns: u64,
    pub(crate) cold_first_post_ns: u64,
    pub(crate) helper_parts: u64,
    pub(crate) advised: u64,
    pub(crate) takes: u64,
    pub(crate) take_ns: u64,
    pub(crate) takes_parked: u64,
    pub(crate) slot_waits: u64,
    pub(crate) slot_wait_ns: u64,
    pub(crate) rests_watched: u64,
    pub(crate) rest_watched_ns: u64,
    pub(crate) rests_woken: u64,
    pub(crate) rest_woken_ns: u64,
    pub(crate) rests_slice: u64,
    pub(crate) rest_slice_ns: u64,
    pub(crate) rest_missed: u64,
}

struct ServerReadCounters {
    operations: AtomicU64,
    failures: AtomicU64,
    entries: AtomicU64,
    bytes: AtomicU64,
    successful_bytes: AtomicU64,
    prepare_calls: AtomicU64,
    send_posts: AtomicU64,
    send_polls: AtomicU64,
    ack_polls: AtomicU64,
    total_ns: AtomicU64,
    prepare_ns: AtomicU64,
    post_ns: AtomicU64,
    send_poll_ns: AtomicU64,
    ack_poll_ns: AtomicU64,
    overhead_ns: AtomicU64,
    successors: AtomicU64,
    successors_ready: AtomicU64,
    successors_abandoned: AtomicU64,
    boundary_ns: AtomicU64,
    cold_first_post_ns: AtomicU64,
    helper_parts: AtomicU64,
    advised: AtomicU64,
    takes: AtomicU64,
    take_ns: AtomicU64,
    takes_parked: AtomicU64,
    slot_waits: AtomicU64,
    slot_wait_ns: AtomicU64,
    rests_watched: AtomicU64,
    rest_watched_ns: AtomicU64,
    rests_woken: AtomicU64,
    rest_woken_ns: AtomicU64,
    rests_slice: AtomicU64,
    rest_slice_ns: AtomicU64,
    rest_missed: AtomicU64,
}
impl ServerReadCounters {
    const fn new() -> Self {
        Self {
            operations: AtomicU64::new(0),
            failures: AtomicU64::new(0),
            entries: AtomicU64::new(0),
            bytes: AtomicU64::new(0),
            successful_bytes: AtomicU64::new(0),
            prepare_calls: AtomicU64::new(0),
            send_posts: AtomicU64::new(0),
            send_polls: AtomicU64::new(0),
            ack_polls: AtomicU64::new(0),
            total_ns: AtomicU64::new(0),
            prepare_ns: AtomicU64::new(0),
            post_ns: AtomicU64::new(0),
            send_poll_ns: AtomicU64::new(0),
            ack_poll_ns: AtomicU64::new(0),
            overhead_ns: AtomicU64::new(0),
            successors: AtomicU64::new(0),
            successors_ready: AtomicU64::new(0),
            successors_abandoned: AtomicU64::new(0),
            boundary_ns: AtomicU64::new(0),
            cold_first_post_ns: AtomicU64::new(0),
            helper_parts: AtomicU64::new(0),
            advised: AtomicU64::new(0),
            takes: AtomicU64::new(0),
            take_ns: AtomicU64::new(0),
            takes_parked: AtomicU64::new(0),
            slot_waits: AtomicU64::new(0),
            slot_wait_ns: AtomicU64::new(0),
            rests_watched: AtomicU64::new(0),
            rest_watched_ns: AtomicU64::new(0),
            rests_woken: AtomicU64::new(0),
            rest_woken_ns: AtomicU64::new(0),
            rests_slice: AtomicU64::new(0),
            rest_slice_ns: AtomicU64::new(0),
            rest_missed: AtomicU64::new(0),
        }
    }
    fn record(&self, entries: u64, bytes: u64, failed: bool, phases: &ServerReadPhases) {
        self.operations.fetch_add(1, Relaxed);
        self.failures.fetch_add(u64::from(failed), Relaxed);
        self.entries.fetch_add(entries, Relaxed);
        self.bytes.fetch_add(bytes, Relaxed);
        self.successful_bytes
            .fetch_add(if failed { 0 } else { bytes }, Relaxed);
        self.prepare_calls.fetch_add(phases.prepare_calls, Relaxed);
        self.send_posts.fetch_add(phases.send_posts, Relaxed);
        self.send_polls.fetch_add(phases.send_polls, Relaxed);
        self.ack_polls.fetch_add(phases.ack_polls, Relaxed);
        self.total_ns.fetch_add(phases.total_ns, Relaxed);
        self.prepare_ns.fetch_add(phases.prepare_ns, Relaxed);
        self.post_ns.fetch_add(phases.post_ns, Relaxed);
        self.send_poll_ns.fetch_add(phases.send_poll_ns, Relaxed);
        self.ack_poll_ns.fetch_add(phases.ack_poll_ns, Relaxed);
        self.overhead_ns.fetch_add(phases.overhead_ns, Relaxed);
        self.successors.fetch_add(phases.successors, Relaxed);
        self.successors_ready
            .fetch_add(phases.successors_ready, Relaxed);
        self.successors_abandoned
            .fetch_add(phases.successors_abandoned, Relaxed);
        self.boundary_ns.fetch_add(phases.boundary_ns, Relaxed);
        self.cold_first_post_ns
            .fetch_add(phases.cold_first_post_ns, Relaxed);
        self.helper_parts.fetch_add(phases.helper_parts, Relaxed);
        self.advised.fetch_add(phases.advised, Relaxed);
        self.takes.fetch_add(phases.takes, Relaxed);
        self.take_ns.fetch_add(phases.take_ns, Relaxed);
        self.takes_parked.fetch_add(phases.takes_parked, Relaxed);
        self.slot_waits.fetch_add(phases.slot_waits, Relaxed);
        self.slot_wait_ns.fetch_add(phases.slot_wait_ns, Relaxed);
        self.rests_watched.fetch_add(phases.rests_watched, Relaxed);
        self.rest_watched_ns
            .fetch_add(phases.rest_watched_ns, Relaxed);
        self.rests_woken.fetch_add(phases.rests_woken, Relaxed);
        self.rest_woken_ns.fetch_add(phases.rest_woken_ns, Relaxed);
        self.rests_slice.fetch_add(phases.rests_slice, Relaxed);
        self.rest_slice_ns.fetch_add(phases.rest_slice_ns, Relaxed);
        self.rest_missed.fetch_add(phases.rest_missed, Relaxed);
    }
    fn snapshot(&self) -> ServerReadSnapshot {
        ServerReadSnapshot {
            operations: self.operations.load(Relaxed),
            failures: self.failures.load(Relaxed),
            entries: self.entries.load(Relaxed),
            bytes: self.bytes.load(Relaxed),
            successful_bytes: self.successful_bytes.load(Relaxed),
            prepare_calls: self.prepare_calls.load(Relaxed),
            send_posts: self.send_posts.load(Relaxed),
            send_polls: self.send_polls.load(Relaxed),
            ack_polls: self.ack_polls.load(Relaxed),
            total_ns: self.total_ns.load(Relaxed),
            prepare_ns: self.prepare_ns.load(Relaxed),
            post_ns: self.post_ns.load(Relaxed),
            send_poll_ns: self.send_poll_ns.load(Relaxed),
            ack_poll_ns: self.ack_poll_ns.load(Relaxed),
            overhead_ns: self.overhead_ns.load(Relaxed),
            successors: self.successors.load(Relaxed),
            successors_ready: self.successors_ready.load(Relaxed),
            successors_abandoned: self.successors_abandoned.load(Relaxed),
            boundary_ns: self.boundary_ns.load(Relaxed),
            cold_first_post_ns: self.cold_first_post_ns.load(Relaxed),
            helper_parts: self.helper_parts.load(Relaxed),
            advised: self.advised.load(Relaxed),
            takes: self.takes.load(Relaxed),
            take_ns: self.take_ns.load(Relaxed),
            takes_parked: self.takes_parked.load(Relaxed),
            slot_waits: self.slot_waits.load(Relaxed),
            slot_wait_ns: self.slot_wait_ns.load(Relaxed),
            rests_watched: self.rests_watched.load(Relaxed),
            rest_watched_ns: self.rest_watched_ns.load(Relaxed),
            rests_woken: self.rests_woken.load(Relaxed),
            rest_woken_ns: self.rest_woken_ns.load(Relaxed),
            rests_slice: self.rests_slice.load(Relaxed),
            rest_slice_ns: self.rest_slice_ns.load(Relaxed),
            rest_missed: self.rest_missed.load(Relaxed),
        }
    }
}
static SERVER_ORDINARY: ServerReadCounters = ServerReadCounters::new();
static SERVER_BATCH: ServerReadCounters = ServerReadCounters::new();

pub(crate) fn record_server_read(
    batch: bool,
    entries: u64,
    bytes: u64,
    failed: bool,
    phases: &ServerReadPhases,
) {
    // One call after all operation phases, before the lane's success or
    // failure callback can report the cumulative lines.
    let counters = if batch {
        &SERVER_BATCH
    } else {
        &SERVER_ORDINARY
    };
    counters.record(entries, bytes, failed, phases);
}

pub(crate) struct ServerSnapshot {
    pub(crate) ordinary: ServerReadSnapshot,
    pub(crate) batch: ServerReadSnapshot,
}

/// The process's RDMA server read totals, ordinary reads and batches.
pub(crate) fn server_snapshot() -> ServerSnapshot {
    ServerSnapshot {
        ordinary: SERVER_ORDINARY.snapshot(),
        batch: SERVER_BATCH.snapshot(),
    }
}

const _: () = assert!(size_of::<ServerReadSnapshot>() == 34 * size_of::<u64>());

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verified_replies_follow_the_lane_group_counters() {
        let before = RotorFSReadProfileReadSnapshot();
        record_verified_reply(5);
        record_verified_reply(7);
        let after = RotorFSReadProfileReadSnapshot();
        // SAFETY: a repr(C) struct of 53 u64 fields.
        let words = |snapshot| unsafe { std::mem::transmute::<Snapshot, [u64; 53]>(snapshot) };
        let (before, after) = (words(before), words(after));
        assert_eq!((after[48] - before[48], after[49] - before[49]), (2, 12));
    }
}

#[cfg(test)]
mod server_tests {
    use super::*;

    #[test]
    fn server_aggregation_counts_only_complete_success_bytes() {
        let counters = ServerReadCounters::new();
        let phases = ServerReadPhases {
            prepare_calls: 1,
            send_posts: 2,
            send_polls: 3,
            ack_polls: 4,
            total_ns: 5,
            prepare_ns: 6,
            post_ns: 7,
            send_poll_ns: 8,
            ack_poll_ns: 9,
            overhead_ns: 10,
            successors: 11,
            successors_ready: 12,
            successors_abandoned: 13,
            boundary_ns: 14,
            cold_first_post_ns: 15,
            helper_parts: 16,
            advised: 17,
            takes: 18,
            take_ns: 19,
            takes_parked: 20,
            slot_waits: 21,
            slot_wait_ns: 22,
            rests_watched: 23,
            rest_watched_ns: 24,
            rests_woken: 25,
            rest_woken_ns: 26,
            rests_slice: 27,
            rest_slice_ns: 28,
            rest_missed: 29,
        };
        counters.record(12, 4096, false, &phases);
        counters.record(12, 8192, true, &phases);
        let snapshot = counters.snapshot();
        assert_eq!(
            (snapshot.operations, snapshot.failures, snapshot.bytes),
            (2, 1, 12288)
        );
        assert_eq!(snapshot.successful_bytes, 4096);
        // Every phase field sums, in ServerReadSnapshot's order after the
        // five operation counts.
        // SAFETY: a repr(C) struct of 34 u64 fields.
        let words: [u64; 34] = unsafe { std::mem::transmute(snapshot) };
        assert_eq!(words[..5], [2, 1, 24, 12288, 4096]);
        assert_eq!(words[5..], *(1..=29).map(|n| 2 * n).collect::<Vec<_>>());
    }
}
