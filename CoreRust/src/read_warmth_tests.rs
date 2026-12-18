use super::*;
use std::ops::Deref;
use std::time::{Duration, Instant};

/// Where a test's clock starts: any time but zero, which is no read yet.
const START: u64 = 1_000 * HOLD_NS;
/// How long a wait for the thread may take before the test fails: a hang
/// guard, which a thread that runs at all never reaches.
const GUARD: Duration = Duration::from_secs(60);

/// A warmth of the test's own, on a clock of the test's own that stands at
/// `START` until the test moves it. Its thread, started by the first read,
/// outlives the test. The warmth is forbidden when the test ends, passing
/// or failing, so the thread parks rather than spin on in a hold whose
/// clock stands still.
struct Own(&'static Warmth);

impl Deref for Own {
    type Target = &'static Warmth;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl Drop for Own {
    fn drop(&mut self) {
        self.0.allow(false);
    }
}

fn warmth() -> Own {
    let w = Box::leak(Box::new(Warmth::new(true)));
    w.time.store(START, SeqCst);
    Own(w)
}

impl Warmth {
    fn set_time(&self, time: u64) {
        self.time.store(time, SeqCst);
    }
    fn spells(&self) -> u64 {
        self.spells.0.load(SeqCst)
    }
    fn parks(&self) -> u64 {
        self.parks.load(SeqCst)
    }
}

/// Waits until `condition` holds. It fails after `GUARD`, naming what the
/// thread did not do.
fn wait(what: &str, condition: impl Fn() -> bool) {
    let deadline = Instant::now() + GUARD;
    while !condition() {
        assert!(
            Instant::now() < deadline,
            "the warmth's thread did not {what} within {GUARD:?}"
        );
        std::thread::sleep(Duration::from_millis(1));
    }
}

/// Moves the clock to `time` and waits until the thread looked at it: until
/// it parks, or counts its second spell after the move. The first may have
/// begun with a look before the move. A park counts from before the move,
/// so one the move causes is never taken for the baseline.
fn moves(w: &Warmth, time: u64) {
    let parks = w.parks();
    w.set_time(time);
    let spells = w.spells();
    wait("look at the clock", || {
        w.spells() >= spells + 2 || w.parks() > parks
    });
}

/// Moves the clock to `time`, past the hold of the latest read, and waits
/// until the thread parks. Called while the thread spins within the hold,
/// so the park it waits for is the one the move causes.
fn hold_ends(w: &Warmth, time: u64) {
    let parks = w.parks();
    w.set_time(time);
    wait("park once the hold ended", || w.parks() > parks);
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
    w.touch();
    // The clock stands within the hold, so the thread spins until it moves.
    wait("spin after a read", || w.spells() != 0);
    hold_ends(&w, START + HOLD_NS);
    // A later read wakes it.
    let spells = w.spells();
    w.touch();
    wait("spin after a later read", || w.spells() != spells);
    hold_ends(&w, START + 2 * HOLD_NS);
}

#[test]
fn a_stream_of_reads_keeps_it_spinning() {
    let w = warmth();
    w.touch();
    wait("spin after a read", || w.spells() != 0);
    // Reads a fifth of the hold apart, for four holds. The thread looks at
    // the clock just before each, at the end of the gap, and spins on.
    let mut time = START;
    for _ in 0..20 {
        time += HOLD_NS / 5;
        moves(&w, time);
        assert_eq!(w.parks(), 0, "the thread parked within the stream");
        w.touch();
    }
    hold_ends(&w, time + HOLD_NS);
}

#[test]
fn nothing_spins_while_it_is_not_allowed() {
    let w = warmth();
    w.allow(false);
    w.touch();
    assert!(w.worker.get().is_none(), "a read starts no thread");
    w.allow(true);
    w.touch();
    wait("spin after a read, allowed again", || w.spells() != 0);
    // Forbidden in the middle of a hold, it parks at its next look.
    let parks = w.parks();
    w.allow(false);
    wait("park once forbidden", || w.parks() > parks);
    // A read does not make it spin: woken all the same, it looks at the
    // clock and parks again without a spell.
    let spells = w.spells();
    let parks = w.parks();
    w.touch();
    let worker = w.worker.get().cloned().flatten();
    worker.expect("the thread started").unpark();
    wait("park again once woken", || w.parks() > parks);
    assert_eq!(w.spells(), spells, "a read while forbidden makes no spell");
}

#[test]
fn hot_fields_sit_on_distinct_cache_lines() {
    let w = Warmth::new(true);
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
    w.touch();
    wait("spin after a read", || w.spells() != 0);
    // A touch within TOUCH_INTERVAL_NS while awake skips rewriting `latest`.
    // The clock stands within the hold, so the thread stays awake.
    w.set_time(START + TOUCH_INTERVAL_NS / 2);
    w.touch();
    assert_eq!(w.latest.0.load(SeqCst), START);
    // Once TOUCH_INTERVAL_NS elapses, `latest` refreshes.
    let later = START + TOUCH_INTERVAL_NS;
    w.set_time(later);
    w.touch();
    assert_eq!(w.latest.0.load(SeqCst), later);
    hold_ends(&w, later + HOLD_NS);
}
