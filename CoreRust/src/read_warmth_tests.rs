use super::*;
use std::time::{Duration, Instant};

/// A warmth of the test's own, with a thread of its own once touched.
fn warmth() -> &'static Warmth {
    Box::leak(Box::new(Warmth::new()))
}

/// Waits until `condition` holds, for five seconds at most.
fn eventually(condition: impl Fn() -> bool) -> bool {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if condition() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    condition()
}

/// Whether the thread stops spinning: no spell within twice the hold.
fn rests(w: &Warmth) -> bool {
    eventually(|| {
        let before = w.spells.0.load(Relaxed);
        std::thread::sleep(Duration::from_nanos(2 * HOLD_NS));
        w.spells.0.load(Relaxed) == before
    })
}

#[test]
fn spins_only_within_the_hold_of_a_read_and_when_allowed() {
    assert!(!due(1, 0, true), "no read yet");
    assert!(due(1, 1, true));
    assert!(due(HOLD_NS, 1, true));
    assert!(!due(HOLD_NS + 1, 1, true), "the hold ended");
    assert!(!due(1, 1, false), "not allowed");
    assert!(due(1, 2, true), "a read stamped after this look");
}

#[test]
fn a_read_starts_the_spinning_and_the_hold_ends_it() {
    let w = warmth();
    assert!(w.worker.get().is_none(), "no thread before the first read");
    w.touch(clock());
    assert!(
        eventually(|| w.spells.0.load(Relaxed) != 0),
        "the thread spins"
    );
    assert!(rests(w), "the thread rests once the hold ended");
    assert!(eventually(|| w.parked.0.load(SeqCst)), "and parks");
    // A later read wakes it.
    let before = w.spells.0.load(Relaxed);
    w.touch(clock());
    assert!(
        eventually(|| w.spells.0.load(Relaxed) != before),
        "a read wakes the thread"
    );
    assert!(rests(w));
}

#[test]
fn a_stream_of_reads_keeps_it_spinning() {
    let w = warmth();
    w.touch(clock());
    assert!(eventually(|| w.spells.0.load(Relaxed) != 0));
    // Reads a fifth of the hold apart, for four holds.
    let end = Instant::now() + Duration::from_nanos(4 * HOLD_NS);
    let mut spells = w.spells.0.load(Relaxed);
    let mut grew = 0;
    let mut steps = 0;
    while Instant::now() < end {
        w.touch(clock());
        std::thread::sleep(Duration::from_nanos(HOLD_NS / 5));
        let now = w.spells.0.load(Relaxed);
        grew += u32::from(now != spells);
        steps += 1;
        spells = now;
    }
    // A busy machine may keep the thread off a processor for a step or two.
    assert!(
        grew * 2 > steps,
        "it spun through the stream: {grew} of {steps} steps"
    );
    assert!(rests(w));
}

#[test]
fn nothing_spins_while_it_is_not_allowed() {
    let w = warmth();
    w.allow(false);
    w.touch(clock());
    std::thread::sleep(Duration::from_nanos(HOLD_NS / 2));
    assert!(w.worker.get().is_none(), "a read starts no thread");
    w.allow(true);
    w.touch(clock());
    assert!(
        eventually(|| w.spells.0.load(Relaxed) != 0),
        "allowed again, a read spins"
    );
    // Forbidden in the middle of a hold, it stops at once.
    w.touch(clock());
    w.allow(false);
    assert!(rests(w));
    let before = w.spells.0.load(Relaxed);
    w.touch(clock());
    std::thread::sleep(Duration::from_nanos(HOLD_NS / 2));
    assert_eq!(w.spells.0.load(Relaxed), before, "a read does not wake it");
}

#[test]
fn hot_fields_sit_on_distinct_cache_lines() {
    let w = Warmth::new();
    let latest = (&raw const w.latest).addr();
    let parked = (&raw const w.parked).addr();
    let spells = (&raw const w.spells).addr();
    assert!(latest.abs_diff(parked) >= 128);
    assert!(latest.abs_diff(spells) >= 128);
    assert!(parked.abs_diff(spells) >= 128);
}

#[test]
fn touch_throttles_redundant_refreshes_within_interval() {
    let w = warmth();
    let t0 = clock();
    w.touch(t0);
    assert!(eventually(|| w.spells.0.load(Relaxed) != 0));
    // A touch within TOUCH_INTERVAL_NS while awake skips rewriting `latest`.
    w.touch(t0 + TOUCH_INTERVAL_NS / 2);
    assert_eq!(w.latest.0.load(Relaxed), t0);
    // Once TOUCH_INTERVAL_NS elapses, `latest` refreshes.
    let t1 = t0 + TOUCH_INTERVAL_NS;
    w.touch(t1);
    assert_eq!(w.latest.0.load(Relaxed), t1);
    assert!(rests(w));
}
