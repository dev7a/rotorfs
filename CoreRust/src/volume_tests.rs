//! The volume's admission and write-buffer limits: the read barrier an
//! operation's scope takes, the operation limit and a stopping volume, the
//! ranges a write may cover, which reads a write waits for, when a buffered
//! write waits for the buffer and when it flushes at once.
use super::*;

const NONE: u32 = crate::volume::RotorFSVolumeReadBarrierNone as u32;
const FILES: u32 = crate::volume::RotorFSVolumeReadBarrierFiles as u32;
const ALL: u32 = crate::volume::RotorFSVolumeReadBarrierAll as u32;

#[test]
fn unknown_barrier_scopes_wait_for_every_read() {
    assert_eq!(barrier_scope(NONE), NONE);
    assert_eq!(barrier_scope(FILES), FILES);
    assert_eq!(barrier_scope(ALL), ALL);
    for scope in [ALL + 1, u32::MAX] {
        assert_eq!(barrier_scope(scope), ALL, "{scope}");
    }
}

#[test]
fn admission_refuses_a_stopping_or_full_volume() {
    let limit = crate::volume::RotorFSVolumeOperationLimit as u64;
    assert_eq!(admission(false, 0, false), 0);
    assert_eq!(admission(false, limit - 1, false), 0);
    assert_eq!(admission(false, limit, false), libc::EAGAIN);
    assert_eq!(admission(false, u64::MAX, false), libc::EAGAIN);
    // A handover holds every operation back until it resumes the volume.
    assert_eq!(admission(false, 0, true), libc::EAGAIN);
    // A stopping volume refuses at once, full, held or not, so no waiter
    // stays.
    assert_eq!(admission(true, 0, false), libc::ENXIO);
    assert_eq!(admission(true, limit, false), libc::ENXIO);
    assert_eq!(admission(true, 0, true), libc::ENXIO);
}

#[test]
fn write_ranges_stay_inside_file_offsets_and_the_buffer() {
    let memory = crate::volume::RotorFSVolumeWriteMemoryLimit as usize;
    assert!(write_range_valid(0, 0));
    assert!(write_range_valid(0, memory));
    assert!(!write_range_valid(0, memory + 1));
    assert!(!write_range_valid(-1, 0));
    assert!(!write_range_valid(i64::MIN, 1));
    assert!(write_range_valid(i64::MAX, 0));
    assert!(!write_range_valid(i64::MAX, 1));
    assert!(write_range_valid(i64::MAX - memory as i64, memory));
    assert!(!write_range_valid(i64::MAX - memory as i64 + 1, memory));
}

#[test]
fn a_write_waits_only_for_the_reads_it_conflicts_with() {
    const PAGE: u64 = 16384;
    const SIZE: u64 = 1 << 30;
    let reads = [(PAGE, 2 * PAGE), (8 * PAGE, 9 * PAGE)];
    // No read of the file is in flight: nothing to wait for, growing or not.
    assert!(!read_conflict([], 0, PAGE, 0));
    assert!(!read_conflict([], SIZE, PAGE, SIZE));
    // A write over a byte of a read waits for it.
    assert!(read_conflict(reads, 0, PAGE + 1, SIZE));
    assert!(read_conflict(reads, 2 * PAGE - 1, 1, SIZE));
    assert!(read_conflict(reads, 0, SIZE, SIZE));
    // Beside the reads, inside the file, it does not.
    for offset in [0, 2 * PAGE, 3 * PAGE, 9 * PAGE] {
        assert!(!read_conflict(reads, offset, PAGE, SIZE), "{offset}");
    }
    // A write that grows the file waits for every read of it.
    assert!(read_conflict(reads, SIZE - 1, 2, SIZE));
    assert!(!read_conflict(reads, SIZE - 1, 1, SIZE));
    // An empty write never waits.
    assert!(!read_conflict(reads, PAGE, 0, 0));
}

#[test]
fn a_write_waits_while_the_buffer_is_full() {
    let requests = crate::volume::RotorFSVolumeWriteRequestLimit as usize;
    let memory = crate::volume::RotorFSVolumeWriteMemoryLimit as u64;
    assert!(!buffer_full(0, 0, 1));
    assert!(!buffer_full(requests - 1, 0, 1));
    assert!(buffer_full(requests, 0, 1));
    assert!(!buffer_full(0, memory - 10, 10));
    assert!(buffer_full(0, memory - 10, 11));
    assert!(buffer_full(0, memory + 5, 1));
    // An empty write buffers nothing and never waits.
    assert!(!buffer_full(requests, memory, 0));
}

#[test]
fn a_batch_worth_of_unsent_bytes_flushes() {
    let threshold = crate::volume::RotorFSVolumeFlushThreshold as u64;
    assert!(!flush_due(threshold - 1, 0));
    assert!(flush_due(threshold, 0));
    assert!(flush_due(threshold + 9, 9));
    // The batch being sent does not count: the next one flushes once its own
    // bytes fill a batch, while that one is still sending.
    assert!(!flush_due(threshold + 10, 11));
    assert!(flush_due(2 * threshold, threshold));
    // A buffer a resume emptied under a sending batch.
    assert!(!flush_due(0, threshold));
    // The buffer holds two batches: one sending, one filling.
    assert_eq!(
        crate::volume::RotorFSVolumeWriteMemoryLimit as u64,
        2 * threshold
    );
}

/// Every job the volume queues on its executor at once goes through
/// `Core::submit_job`, which counts it first, so a read that arrives after it
/// starts behind it (volume_reads.rs): revocation and purge completions and
/// pump turns included. Only `submit_job` itself and the read drain call the
/// executor's `submit`; delayed jobs use `submit_after`.
#[test]
fn every_immediate_executor_job_counts_itself() {
    let sources = [
        ("volume.rs", include_str!("volume.rs")),
        ("volume_backend.rs", include_str!("volume_backend.rs")),
        ("volume_changes.rs", include_str!("volume_changes.rs")),
        ("volume_names.rs", include_str!("volume_names.rs")),
        ("volume_reads.rs", include_str!("volume_reads.rs")),
        ("volume_views.rs", include_str!("volume_views.rs")),
        ("volume_writes.rs", include_str!("volume_writes.rs")),
    ];
    let mut submits = Vec::new();
    for (name, source) in sources {
        // Code only, with rustfmt's line breaks inside a call chain undone.
        let code: String = source
            .lines()
            .map(|line| line.split("//").next().unwrap_or(""))
            .collect::<String>()
            .split_whitespace()
            .collect();
        submits.extend(code.match_indices("executor.submit(").map(|(at, _)| {
            (
                name,
                code[..at].rsplit("fn").next().unwrap_or("").to_owned(),
            )
        }));
    }
    let callers: Vec<_> = submits
        .iter()
        .map(|(name, before)| format!("{name}: fn {}", before.split('(').next().unwrap_or("")))
        .collect();
    assert_eq!(
        callers,
        [
            "volume.rs: fn submit_job",
            "volume_reads.rs: fn submit_drain"
        ],
        "an immediate executor job bypasses Core::submit_job"
    );
}

#[test]
fn flight_active_tracks_inflight_and_crossed_state() {
    let mut state = State::default();
    assert!(!flight_active(&state));
    // Launching a flight activates the lock path.
    state.flight = Some(42);
    state.crossed.insert(42);
    assert!(flight_active(&state));
    // Settling clears `flight` while keeping `crossed` active until begin_unit.
    state.flight = None;
    assert!(flight_active(&state));
    // begin_unit clears `crossed` once no flight travels, restoring fast path.
    state.crossed.clear();
    state.crossed.extend(state.flight);
    assert!(!flight_active(&state));
}
