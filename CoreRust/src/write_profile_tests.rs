use super::*;

const SECOND: u64 = LINE_INTERVAL_NS;

#[test]
fn a_line_is_due_a_second_after_the_last_once_a_write_moved_a_count() {
    let counters = Counters::new();
    assert_eq!(counters.take(false, SECOND), None, "nothing was written");
    assert_eq!(counters.take(true, SECOND), None, "nor does force take it");

    counters.write(4096);
    let first = counters.take(false, 5 * SECOND).expect("the first line");
    assert_eq!((first.writes, first.write_bytes), (1, 4096));
    assert_eq!(
        counters.take(false, 7 * SECOND),
        None,
        "no count moved since the line"
    );

    counters.write(100);
    assert_eq!(
        counters.take(false, 5 * SECOND + SECOND - 1),
        None,
        "no line is due within the second"
    );
    let forced = counters
        .take(true, 5 * SECOND + 1)
        .expect("force takes a line at once");
    assert_eq!((forced.writes, forced.write_bytes), (2, 4196));
    assert_eq!(
        counters.take(true, 5 * SECOND + 2),
        Some(forced),
        "force takes the line again, though nothing moved"
    );

    counters.write(1);
    let due = counters
        .take(false, 6 * SECOND + 2)
        .expect("a second after the latest forced line");
    assert_eq!(due.writes, 3);
}

#[test]
fn a_wait_or_a_batch_alone_makes_a_line_due() {
    let counters = Counters::new();
    counters.wait(Wait::Full, 10);
    assert!(counters.take(false, SECOND).is_some(), "a wait moved");
    counters.batch(1, false, &BatchPhases::default());
    assert!(counters.take(false, 2 * SECOND).is_some(), "a batch moved");
    counters.flush(1);
    counters.drain(1);
    assert_eq!(
        counters.take(false, 3 * SECOND),
        None,
        "a flush and a drain come with their batch"
    );
}

#[test]
fn waits_are_counted_by_cause_and_the_longest_starts_again_with_each_line() {
    let counters = Counters::new();
    counters.wait(Wait::Full, 300);
    counters.wait(Wait::Full, 200);
    counters.wait(Wait::Reads, 700);
    counters.wait(Wait::Fenced, 50);
    let line = counters.take(true, SECOND).unwrap();
    assert_eq!(
        (line.waits, line.wait_ns, line.wait_line_max_ns),
        (4, 1250, 700)
    );
    assert_eq!(
        (line.waits_full, line.waits_reads, line.waits_fenced),
        (2, 1, 1)
    );

    counters.wait(Wait::Fenced, 60);
    let next = counters.take(true, 2 * SECOND).unwrap();
    assert_eq!(
        (next.waits, next.wait_ns, next.wait_line_max_ns),
        (5, 1310, 60),
        "the totals are cumulative; the longest is the line's own"
    );
}

#[test]
fn flushes_batches_and_drains_add_their_counts_and_times() {
    let counters = Counters::new();
    counters.batch(
        64 << 20,
        false,
        &BatchPhases {
            copy_wait_ns: 1,
            read_wait_ns: 20,
            send_ns: 300,
        },
    );
    counters.batch(
        1 << 20,
        true,
        &BatchPhases {
            copy_wait_ns: 4,
            read_wait_ns: 50,
            send_ns: 600,
        },
    );
    counters.flush(1000);
    counters.drain(7);
    counters.drain(8);
    let line = counters.take(true, SECOND).unwrap();
    assert_eq!(
        (line.batches, line.batch_bytes, line.batch_failures),
        (2, 65 << 20, 1)
    );
    assert_eq!(
        (
            line.batch_copy_wait_ns,
            line.batch_read_wait_ns,
            line.batch_send_ns
        ),
        (5, 70, 900)
    );
    assert_eq!((line.flushes, line.flush_ns), (1, 1000));
    assert_eq!((line.drains, line.drain_ns), (2, 15));
}

#[test]
fn the_process_counters_reach_the_snapshot() {
    // Other tests of this binary write through the same process counters,
    // so only growth is checked.
    let mut before = Snapshot::default();
    record_write(0);
    // SAFETY: a local snapshot.
    assert!(unsafe { RotorFSWriteProfileTake(true, &mut before) });
    record_write(10);
    record_wait(Wait::Full, 5);
    record_flush(3);
    record_batch(10, false, &BatchPhases::default());
    record_drain(2);
    let mut after = Snapshot::default();
    // SAFETY: a local snapshot.
    assert!(unsafe { RotorFSWriteProfileTake(true, &mut after) });
    assert!(after.writes > before.writes && after.write_bytes >= before.write_bytes + 10);
    assert!(after.waits > before.waits && after.waits_full > before.waits_full);
    assert!(after.flushes > before.flushes && after.batches > before.batches);
    assert!(after.drains > before.drains && after.drain_ns >= before.drain_ns + 2);
}
