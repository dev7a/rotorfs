//! Process-cumulative write diagnostics, which the extension logs as its
//! `write_profile` line (Extension/RotorFSTelemetry.swift): what a write
//! waited for on FSKit's queue before the volume admitted it, and what its
//! flush did on the volume's executor. Relaxed counters are observational,
//! never synchronization, and change nothing a write does.
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

/// How long after a line the next is due, in nanoseconds.
const LINE_INTERVAL_NS: u64 = 1_000_000_000;

/// What a write waited behind before the volume admitted it
/// (`Core::write_waits`), as it found it when the wait began.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Wait {
    /// An operation on the volume or on the write's file, or a hold.
    Fenced,
    /// A read of the write's file that the write conflicts with.
    Reads,
    /// The buffer, which had no room for the write.
    Full,
}

/// One batch's times on the executor, each in nanoseconds: waiting for its
/// first write's copy, waiting for the reads in flight to retire, and
/// sending it, the open of its file's handle included.
#[derive(Default)]
pub(crate) struct BatchPhases {
    pub(crate) copy_wait_ns: u64,
    pub(crate) read_wait_ns: u64,
    pub(crate) send_ns: u64,
}

struct Counters {
    writes: AtomicU64,
    write_bytes: AtomicU64,
    waits: AtomicU64,
    wait_ns: AtomicU64,
    wait_line_max_ns: AtomicU64,
    waits_full: AtomicU64,
    waits_reads: AtomicU64,
    waits_fenced: AtomicU64,
    flushes: AtomicU64,
    flush_ns: AtomicU64,
    batches: AtomicU64,
    batch_bytes: AtomicU64,
    batch_failures: AtomicU64,
    batch_copy_wait_ns: AtomicU64,
    batch_read_wait_ns: AtomicU64,
    batch_send_ns: AtomicU64,
    drains: AtomicU64,
    drain_ns: AtomicU64,
    /// When the latest line was taken, on the raw monotonic clock; zero
    /// before the first.
    line_ns: AtomicU64,
    /// The writes, waits and batches the latest line counted, in all: no
    /// line is due, unless forced, until that sum moved.
    line_mark: AtomicU64,
}

/// The counters as one line reports them (RotorFSWriteProfileSnapshot).
/// The C field order is the header's. This is a local process ABI, not an
/// extension to the on-disk telemetry or wire formats.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Snapshot {
    writes: u64,
    write_bytes: u64,
    waits: u64,
    wait_ns: u64,
    wait_line_max_ns: u64,
    waits_full: u64,
    waits_reads: u64,
    waits_fenced: u64,
    flushes: u64,
    flush_ns: u64,
    batches: u64,
    batch_bytes: u64,
    batch_failures: u64,
    batch_copy_wait_ns: u64,
    batch_read_wait_ns: u64,
    batch_send_ns: u64,
    drains: u64,
    drain_ns: u64,
}

core_layout! {
    RotorFSWriteProfileSnapshot(Snapshot): size 144, align 8 {
        writes: 0,
        writeBytes = write_bytes: 8,
        waits: 16,
        waitNS = wait_ns: 24,
        waitLineMaxNS = wait_line_max_ns: 32,
        waitsFull = waits_full: 40,
        waitsReads = waits_reads: 48,
        waitsFenced = waits_fenced: 56,
        flushes: 64,
        flushNS = flush_ns: 72,
        batches: 80,
        batchBytes = batch_bytes: 88,
        batchFailures = batch_failures: 96,
        batchCopyWaitNS = batch_copy_wait_ns: 104,
        batchReadWaitNS = batch_read_wait_ns: 112,
        batchSendNS = batch_send_ns: 120,
        drains: 128,
        drainNS = drain_ns: 136,
    }
}

impl Counters {
    const fn new() -> Self {
        Self {
            writes: AtomicU64::new(0),
            write_bytes: AtomicU64::new(0),
            waits: AtomicU64::new(0),
            wait_ns: AtomicU64::new(0),
            wait_line_max_ns: AtomicU64::new(0),
            waits_full: AtomicU64::new(0),
            waits_reads: AtomicU64::new(0),
            waits_fenced: AtomicU64::new(0),
            flushes: AtomicU64::new(0),
            flush_ns: AtomicU64::new(0),
            batches: AtomicU64::new(0),
            batch_bytes: AtomicU64::new(0),
            batch_failures: AtomicU64::new(0),
            batch_copy_wait_ns: AtomicU64::new(0),
            batch_read_wait_ns: AtomicU64::new(0),
            batch_send_ns: AtomicU64::new(0),
            drains: AtomicU64::new(0),
            drain_ns: AtomicU64::new(0),
            line_ns: AtomicU64::new(0),
            line_mark: AtomicU64::new(0),
        }
    }
    fn write(&self, bytes: u64) {
        self.writes.fetch_add(1, Relaxed);
        self.write_bytes.fetch_add(bytes, Relaxed);
    }
    fn wait(&self, cause: Wait, elapsed_ns: u64) {
        self.waits.fetch_add(1, Relaxed);
        self.wait_ns.fetch_add(elapsed_ns, Relaxed);
        self.wait_line_max_ns.fetch_max(elapsed_ns, Relaxed);
        match cause {
            Wait::Fenced => &self.waits_fenced,
            Wait::Reads => &self.waits_reads,
            Wait::Full => &self.waits_full,
        }
        .fetch_add(1, Relaxed);
    }
    fn flush(&self, elapsed_ns: u64) {
        self.flushes.fetch_add(1, Relaxed);
        self.flush_ns.fetch_add(elapsed_ns, Relaxed);
    }
    fn batch(&self, bytes: u64, failed: bool, phases: &BatchPhases) {
        self.batches.fetch_add(1, Relaxed);
        self.batch_bytes.fetch_add(bytes, Relaxed);
        self.batch_failures.fetch_add(u64::from(failed), Relaxed);
        self.batch_copy_wait_ns
            .fetch_add(phases.copy_wait_ns, Relaxed);
        self.batch_read_wait_ns
            .fetch_add(phases.read_wait_ns, Relaxed);
        self.batch_send_ns.fetch_add(phases.send_ns, Relaxed);
    }
    fn drain(&self, elapsed_ns: u64) {
        self.drains.fetch_add(1, Relaxed);
        self.drain_ns.fetch_add(elapsed_ns, Relaxed);
    }
    /// The counters for a line at `now`, when one is due. No line is due
    /// before the process's first write. After it, `force` takes a line at
    /// once; without it a line is due when a write was admitted, waited or
    /// sent since the latest line and a second has passed since that line,
    /// and a line another thread is taking is left to it. The longest wait
    /// starts again from zero with each line taken.
    fn take(&self, force: bool, now: u64) -> Option<Snapshot> {
        let mark = self
            .writes
            .load(Relaxed)
            .wrapping_add(self.waits.load(Relaxed))
            .wrapping_add(self.batches.load(Relaxed));
        if mark == 0 {
            return None;
        }
        let latest = self.line_ns.load(Relaxed);
        if !force {
            if mark == self.line_mark.load(Relaxed)
                || (latest != 0 && now.saturating_sub(latest) < LINE_INTERVAL_NS)
            {
                return None;
            }
            if self
                .line_ns
                .compare_exchange(latest, now.max(1), Relaxed, Relaxed)
                .is_err()
            {
                return None;
            }
        } else {
            self.line_ns.store(now.max(1), Relaxed);
        }
        self.line_mark.store(mark, Relaxed);
        Some(Snapshot {
            writes: self.writes.load(Relaxed),
            write_bytes: self.write_bytes.load(Relaxed),
            waits: self.waits.load(Relaxed),
            wait_ns: self.wait_ns.load(Relaxed),
            wait_line_max_ns: self.wait_line_max_ns.swap(0, Relaxed),
            waits_full: self.waits_full.load(Relaxed),
            waits_reads: self.waits_reads.load(Relaxed),
            waits_fenced: self.waits_fenced.load(Relaxed),
            flushes: self.flushes.load(Relaxed),
            flush_ns: self.flush_ns.load(Relaxed),
            batches: self.batches.load(Relaxed),
            batch_bytes: self.batch_bytes.load(Relaxed),
            batch_failures: self.batch_failures.load(Relaxed),
            batch_copy_wait_ns: self.batch_copy_wait_ns.load(Relaxed),
            batch_read_wait_ns: self.batch_read_wait_ns.load(Relaxed),
            batch_send_ns: self.batch_send_ns.load(Relaxed),
            drains: self.drains.load(Relaxed),
            drain_ns: self.drain_ns.load(Relaxed),
        })
    }
}

static COUNTERS: Counters = Counters::new();

/// The volume admitted a write of `bytes` bytes into its buffer.
pub(crate) fn record_write(bytes: u64) {
    COUNTERS.write(bytes);
}

/// A write waited `elapsed_ns` on FSKit's queue behind `cause` before the
/// volume admitted or refused it.
pub(crate) fn record_wait(cause: Wait, elapsed_ns: u64) {
    COUNTERS.wait(cause, elapsed_ns);
}

/// A flush that sent at least one batch held the volume's executor for
/// `elapsed_ns`, its waits included. A session with write lanes sends a
/// batch beside the executor, and counts each batch it starts as a flush
/// that held the executor until the batch left (`Core::launch`).
pub(crate) fn record_flush(elapsed_ns: u64) {
    COUNTERS.flush(elapsed_ns);
}

/// A flush sent a batch of `bytes` bytes, which `failed` or not, in `phases`.
pub(crate) fn record_batch(bytes: u64, failed: bool, phases: &BatchPhases) {
    COUNTERS.batch(bytes, failed, phases);
}

/// A write took `elapsed_ns` to end reads before it went out: every read
/// on its lanes (`read_operations::drain`), or, for a session with write
/// lanes, the read-ahead of the file it writes
/// (`read_operations::retire_handle`).
pub(crate) fn record_drain(elapsed_ns: u64) {
    COUNTERS.drain(elapsed_ns);
}

/// Writes the counters to `snapshot` when a line is due, which none is
/// before the process's first write: when `force` asks for one, or when a
/// write was admitted, waited or sent since the latest line and a second has
/// passed since that line. Without `force`, a line another thread is taking
/// is not waited for.
///
/// # Safety
/// `snapshot` is writable for one snapshot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSWriteProfileTake(force: bool, snapshot: *mut Snapshot) -> bool {
    let now = crate::clock::nanoseconds(libc::CLOCK_MONOTONIC_RAW);
    match COUNTERS.take(force, now) {
        Some(value) => {
            // SAFETY: the caller's writable snapshot.
            unsafe { snapshot.write(value) };
            true
        }
        None => false,
    }
}

const _: () = assert!(size_of::<Snapshot>() == 18 * size_of::<u64>());

#[cfg(test)]
#[path = "write_profile_tests.rs"]
mod tests;
