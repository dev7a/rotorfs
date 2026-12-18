//! Internal lifecycle transitions and the wait/stop race, on the worker's real
//! executor and condition. The test holds the executor (dispatch_hooks): a
//! submitted job is kept for the test, which completes it as the producer
//! would or runs it, instead of libdispatch running it on a null reader.
use super::*;
use crate::{
    cache::{CELLS, SLOTS, TLRemoteReaderRangeBankCount},
    cache::{publish_bank, reserve_banks},
    dispatch_hooks::{self, Hold},
    protocol::{TLRangeDepth, TLRangePayloadBytes},
};
use std::{cell::Cell, ffi::c_uint};
const BANK: u64 = TLRangeDepth as u64 * TLRangePayloadBytes as u64;
const RANGE: u64 = BANK * TLRemoteReaderRangeBankCount as u64;
/// The slab under the fixture's pool, a byte for each slot: no test reads a
/// payload, so nothing touches it.
static SLAB: [u8; SLOTS] = [0; SLOTS];
/// Fields drop in order: the hold goes before the worker releases its
/// executor, whose address a later queue may take.
struct Fixture {
    hold: Hold,
    worker: Arc<Worker>,
    /// Jobs the test took from the executor.
    taken: Cell<usize>,
    /// Completions the test delivered.
    finished: Cell<usize>,
}
impl Fixture {
    fn new() -> Self {
        Self::owned_by(ptr::null_mut())
    }
    /// A worker whose jobs retain `owner`, an Objective-C object or null.
    fn owned_by(owner: *mut c_void) -> Self {
        let worker = create(owner);
        let hold = dispatch_hooks::hold(worker.executor.raw());
        Self {
            worker,
            hold,
            taken: Cell::new(0),
            finished: Cell::new(0),
        }
    }
    /// Jobs submitted so far, taken or still kept.
    fn submitted(&self) -> usize {
        self.taken.get() + self.hold.pending()
    }
    fn pending(&self) -> usize {
        self.hold.pending()
    }
    /// The oldest kept job, which the test now owns.
    fn take(&self) -> (*mut c_void, unsafe extern "C" fn(*mut c_void)) {
        let mut work = self.hold.take_work();
        assert!(!work.is_empty());
        let first = work.remove(0);
        // Later jobs stay kept: put them back in order.
        for (context, job) in work {
            // SAFETY: re-queues a kept job to the same held executor.
            unsafe { self.worker.executor.submit(context, job) };
        }
        self.taken.set(self.taken.get() + 1);
        first
    }
    fn begin(&self, offset: u64, length: u64, mode: u32) -> bool {
        let _condition = self.worker.condition.lock();
        // SAFETY: condition held for admission; the held executor keeps the job.
        unsafe { self.worker.begin(RANGE * 10, offset, length, mode) }
    }
    /// Completes the oldest kept job as its producer would: reserves its
    /// range's banks, publishes them when `publish`, and completes with
    /// `error`. Returns the range's length.
    fn arrive(&self, error: c_int, publish: bool) -> u64 {
        let (context, _) = self.take();
        assert_eq!(context, Arc::as_ptr(&self.worker).cast_mut().cast());
        // SAFETY: the job's own Arc count, which the test now returns.
        drop(unsafe { Arc::from_raw(context.cast_const().cast::<Worker>()) });
        let range = {
            let _condition = self.worker.condition.lock();
            // SAFETY: all state transitions in this fixture are serialized.
            let state = unsafe { &mut *self.worker.state.get() };
            let range = state.range;
            let count = range.length.div_ceil(BANK) as usize;
            let mut banks = [0; TLRemoteReaderRangeBankCount as usize];
            // SAFETY: the condition owns the cache; the output holds count banks.
            assert!(unsafe { reserve_banks(&mut state.cache, banks.as_mut_ptr(), count as u32) });
            if publish {
                let pool = state
                    .cache
                    .pool(SLAB.as_ptr().cast_mut(), SLAB.len(), 1)
                    .unwrap();
                for (i, bank) in banks[..count].iter().enumerate() {
                    let stopped = self.worker.stopped.load(Ordering::Acquire);
                    let length = (range.length - i as u64 * BANK).min(BANK);
                    // The producer's slots, one for each cell: a published
                    // bank takes them, and a refused one leaves them.
                    let mut slots = [0; CELLS];
                    let slots = &mut slots[..crate::cell::cells(length) as usize];
                    assert!(pool.take(slots));
                    // SAFETY: a bank this fixture reserved, under the condition.
                    let published = unsafe {
                        publish_bank(
                            &mut state.cache,
                            *bank,
                            range.offset + i as u64 * BANK,
                            length as u32,
                            stopped,
                            slots,
                        )
                    };
                    assert_eq!(published, !stopped);
                    if !published {
                        pool.give(slots);
                    }
                }
            }
            range
        };
        self.finished.set(self.finished.get() + 1);
        // SAFETY: the producer's completion, with no condition held.
        unsafe {
            self.worker
                .complete(error, (error != 0).then_some(c"test stream failed"), false)
        };
        range.length
    }
}
#[test]
fn demand_completion_preserves_failure_and_consumes_error_once() {
    for code in [0, libc::EACCES] {
        let f = Fixture::new();
        assert!(f.begin(7, 19, RotorFSCacheDemand as u32));
        assert!(!f.begin(7, 19, RotorFSCacheDemand as u32));
        assert_eq!(f.arrive(code, code == 0), 19);
        let mut copy = CopyView::default();
        // SAFETY: live owner with completed producer, output local and disjoint.
        assert_eq!(
            // SAFETY: completed worker and disjoint stack output remain live.
            unsafe {
                prepare(
                    ptr::from_ref(f.worker.as_ref()).cast_mut(),
                    100,
                    7,
                    1,
                    &mut copy,
                )
            },
            code
        );
        assert_eq!(f.submitted(), 1);
        // A failed producer publishes its failure for the next operation.
        assert_eq!(
            f.worker.failure(),
            (code != 0).then_some((c"test stream failed", code))
        );
        if code == 0 {
            assert_eq!((copy.offset, copy.length), (7, 19));
        }
    }
}

#[test]
fn stream_completion_keeps_a_failed_batch_suppression() {
    // A failed direct batch suspends the lane's watch until terminal stop. A
    // stream job that completes afterwards expects no control bytes: it must
    // not resume the watch and expose the failed lane's EOF or bytes.
    let f = Fixture::new();
    let watch = dispatch_hooks::hold(f.worker.watch.queue.raw());
    let (local, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
    let control = crate::control::create(std::os::fd::IntoRawFd::into_raw_fd(local)).unwrap();
    // SAFETY: the fixture owns the watch and control; no event is delivered.
    unsafe { f.worker.watch.start(Some(&control), Arc::new(|_| {})) }.unwrap();
    assert_eq!(watch.sources()[0].suspended, 0);
    // The failed batch's suppression, under the worker condition.
    {
        let _condition = f.worker.condition.lock();
        // SAFETY: the condition is held.
        unsafe { f.worker.watch.pending_locked(true) };
    }
    assert_eq!(watch.sources()[0].suspended, 1);
    for error in [0, libc::EIO] {
        assert!(f.begin(0, 4096, RotorFSCacheDemand as u32));
        f.arrive(error, error == 0);
        assert_eq!(
            watch.sources()[0].suspended,
            1,
            "stream completion resumed the watch"
        );
    }
    // Terminal stop balances the suspension.
    // SAFETY: exclusive fixture teardown.
    unsafe { f.worker.watch.stop() };
    assert_eq!(watch.sources()[0].suspended, 0);
}
#[test]
fn retiring_another_handle_does_not_join_or_cancel_an_admitted_producer() {
    let f = Fixture::new();
    // SAFETY: fixture owns the only foreground selection and stable worker.
    unsafe { select(f.worker.as_ref(), 20, RANGE * 10, 0, 0) };
    assert!(f.begin(0, 4096, RotorFSCacheDemand as u32));
    // The fixture's join rejects outstanding jobs: unrelated retirement must
    // leave this admitted producer alone, including its unpublished owned bank.
    // SAFETY: no foreground read of handle 10 exists; worker condition is free.
    assert_eq!(unsafe { retire_handle(f.worker.as_ref(), 10) }, 0);
    assert_eq!(f.pending(), 1);
    assert_eq!(f.arrive(0, true), 4096);
    // SAFETY: completed producer, serialized fixture condition protects cache.
    unsafe {
        let condition = f.worker.condition.lock();
        assert!((*f.worker.state.get()).cache.covers(0, 4096));
        drop(condition);
    }
}
#[test]
fn stop_and_drain_discard_late_data_and_allow_joined_restart() {
    for stopping in [false, true] {
        let f = Fixture::new();
        assert!(f.begin(0, RANGE, RotorFSCacheDemand as u32));
        // SAFETY: no parallel fixture code; model admission closure before I/O returns.
        unsafe {
            if stopping {
                stop(ptr::from_ref(f.worker.as_ref()).cast_mut());
            } else {
                (*f.worker.state.get()).cache.drain();
            }
        }
        assert!(!f.begin(0, 1, RotorFSCacheDemand as u32));
        assert_eq!(f.finished.get(), 0);
        f.arrive(if stopping { libc::EIO } else { 0 }, true);
        // A stopped producer's failure is never published.
        assert!(f.worker.failure().is_none());
        // SAFETY: producer completion is quiesced before cache observation/reset.
        unsafe {
            assert!(!(*f.worker.state.get()).cache.contains(0));
            assert!(!(*f.worker.state.get()).cache.in_flight);
            super::join(ptr::from_ref(f.worker.as_ref()).cast_mut());
            f.worker.restart();
        }
        assert!(f.worker.failure().is_none() && f.worker.attached());
        // A stop fences the lane; the restart, for a new queue pair, lifts it.
        assert!(!f.worker.fence().is_set());
        assert!(f.begin(7, 1, RotorFSCacheDemand as u32));
        f.arrive(0, true);
    }
}
/// A lane that starts on a new queue pair forgets its pool: the cache drops
/// the old slab's pool with every bank's table, so nothing it publishes
/// names a slot of that slab, and the pool the next read takes starts full.
/// What the worker published as a failure, its fence and its stop stay as
/// they are: only a restart lifts those.
#[test]
fn a_new_lane_forgets_the_pool_and_every_bank() {
    let f = Fixture::new();
    assert!(f.begin(0, BANK, RotorFSCacheDemand as u32));
    assert_eq!(f.arrive(0, true), BANK);
    // SAFETY: the producer completed; this thread alone touches the worker.
    unsafe {
        let old = (*f.worker.state.get())
            .cache
            .pool(SLAB.as_ptr().cast_mut(), SLAB.len(), 1)
            .unwrap();
        assert_eq!(old.free(), SLOTS - CELLS);
        assert!((*f.worker.state.get()).cache.contains(0));
        f.worker.fence().set();
        f.worker.forget_pool();
        assert!(!(*f.worker.state.get()).cache.contains(0));
        assert!(!(*f.worker.state.get()).cache.in_flight);
        assert!(f.worker.fence().is_set(), "only a restart lifts the fence");
        // The same slab again, as a new queue pair's may lie where the old
        // one's did: a new pool, with every slot free.
        let new = (*f.worker.state.get())
            .cache
            .pool(SLAB.as_ptr().cast_mut(), SLAB.len(), 1)
            .unwrap();
        assert!(!Arc::ptr_eq(&old, &new));
        assert_eq!(new.free(), SLOTS);
    }
}
#[test]
fn stopped_queued_job_never_enters_reader_stream() {
    let f = Fixture::new();
    assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
    // SAFETY: live worker; stop is allowed before an admitted job starts.
    unsafe {
        stop(ptr::from_ref(f.worker.as_ref()).cast_mut());
    }
    let (context, job) = f.take();
    assert_eq!(Arc::strong_count(&f.worker), 2);
    // SAFETY: the actual production job owns its worker reference through
    // this call. The null reader back-reference is never touched by a stopped
    // job, and its null owner is never released.
    unsafe {
        job(context);
    }
    // The job returned its reference and published nothing.
    assert_eq!(Arc::strong_count(&f.worker), 1);
    assert!(f.worker.failure().is_none());
    // SAFETY: job completed and no remaining access.
    assert!(!unsafe { (*f.worker.state.get()).cache.in_flight });
}
#[test]
fn prefetch_stops_at_the_selected_ahead_budget() {
    let f = Fixture::new();
    // SAFETY: exclusive fixture ownership; configure real sequential planner.
    unsafe {
        (*f.worker.state.get()).cache.select(0, 1, RANGE);
    }
    assert!(f.begin(1, 1, RotorFSCacheDemand as u32));
    let bytes = f.arrive(0, true) + f.arrive(0, true);
    assert_eq!(bytes, RANGE);
    assert_eq!(f.submitted(), 2);
    assert!((f.pending() == 0));
    // SAFETY: two producers complete, retained banks remain for demand reads.
    assert!(unsafe {
        (*f.worker.state.get()).cache.contains(1) && (*f.worker.state.get()).cache.contains(RANGE)
    });
}
#[test]
fn a_page_waits_for_both_demand_and_producer_and_never_chains() {
    for producer_first in [true, false] {
        let f = Fixture::new();
        let worker = Arc::as_ptr(&f.worker);
        // SAFETY: retained worker, sole foreground owner and balanced demand.
        unsafe {
            select(worker, 7, RANGE * 10, 0, 0);
            demand_admit(worker, 7, false);
            assert!(f.begin(0, 16384, RotorFSCacheDemand as u32));
            f.worker.plan_page(BANK, 16384);
            if producer_first {
                f.arrive(0, true);
                assert_eq!(f.pending(), 0);
                demand_finished(worker, 7, false, true);
            } else {
                demand_finished(worker, 7, false, true);
                assert_eq!(f.submitted(), 1);
                f.arrive(0, true);
            }
            assert_eq!(f.arrive(0, true), 16384);
            assert_eq!(f.pending(), 0);
            assert!((*f.worker.state.get()).cache.contains(BANK));
        }
    }
}

#[test]
fn failed_retirement_cancels_the_page_before_the_producer_finishes() {
    let f = Fixture::new();
    let worker = Arc::as_ptr(&f.worker);
    // SAFETY: the fixture holds the executor while a sibling fails.
    unsafe {
        select(worker, 7, RANGE * 10, 0, 0);
        demand_admit(worker, 7, false);
        assert!(f.begin(0, 16384, RotorFSCacheDemand as u32));
        f.worker.plan_page(BANK, 16384);
        demand_finished(worker, 7, false, false);
    }
    f.arrive(0, true);
    assert_eq!(f.pending(), 0);
}

#[test]
fn a_prediction_yields_to_other_demand_and_dies_on_reselection_retirement_or_stop() {
    for action in 0..3 {
        let f = Fixture::new();
        let worker = Arc::as_ptr(&f.worker);
        // SAFETY: the held executor and retained worker serialize the fixture.
        unsafe {
            select(worker, 7, RANGE * 10, 0, 0);
            demand_admit(worker, 7, false);
            demand_admit(worker, 9, true);
            f.worker.plan_page(BANK, 16384);
            demand_finished(worker, 7, false, true);
            assert_eq!(f.pending(), 0, "queued streaming demand wins");
            match action {
                0 => select(worker, 9, RANGE * 10, 0, 0),
                1 => assert_eq!(retire_handle(worker, 7), 0),
                _ => stop(worker.cast_mut()),
            }
            demand_finished(worker, 9, true, true);
            assert_eq!(f.pending(), 0);
        }
    }
}

#[test]
fn random_demand_for_another_file_or_a_seek_wins_over_fresh_speculation() {
    // Queued random demand for another file, then a seek within the
    // streaming file itself: demand without a window either way.
    for random in [9, 7] {
        let f = Fixture::new();
        let worker = ptr::from_ref(f.worker.as_ref());
        // SAFETY: retained fixture and balanced foreground announcements: the
        // selected stream's demand and the random demand.
        unsafe {
            select(worker, 7, RANGE * 10, 0, RANGE);
            demand_admit(worker, 7, true);
            demand_admit(worker, random, false);
        }
        assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
        f.arrive(0, true);
        assert_eq!(f.submitted(), 1);
        // SAFETY: the stream's demand retires; the random demand still
        // holds the lane.
        unsafe { demand_finished(worker, 7, true, true) };
        assert_eq!(f.submitted(), 1);
        // SAFETY: the random demand retires; speculation may now begin.
        unsafe { demand_finished(worker, random, false, true) };
        assert_eq!(f.submitted(), 2);
        f.arrive(0, true);
        assert!((f.pending() == 0));
    }
}
#[test]
fn another_files_streaming_demand_shares_the_lane_until_random_demand_arrives() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: retained fixture and balanced foreground announcements.
    unsafe {
        select(worker, 7, RANGE * 10, 0, RANGE);
        demand_admit(worker, 7, true);
        demand_admit(worker, 9, true);
    }
    assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
    assert_eq!(f.arrive(0, true), 1);
    // The other stream's queued demand does not stop this file's refill.
    assert_eq!(f.submitted(), 2);
    assert_eq!(f.arrive(0, true), RANGE - 1);
    // SAFETY: fixture owns the cache; the foreground consumes the window, and
    // the other file adds a random read beside its streaming one.
    unsafe {
        let condition = f.worker.condition.lock();
        crate::cache::read_progress(&mut (*f.worker.state.get()).cache, RANGE);
        drop(condition);
        demand_admit(worker, 9, false);
        demand_finished(worker, 7, true, true);
    }
    assert_eq!(f.submitted(), 2);
    // SAFETY: the random read retires; only streaming demand remains queued.
    unsafe { demand_finished(worker, 9, false, true) };
    assert_eq!(f.submitted(), 3);
    assert_eq!(f.arrive(0, true), RANGE);
    // SAFETY: balance the final announcement; the tally is empty again.
    unsafe { demand_finished(worker, 9, true, true) };
    assert!(f.worker.demands.lock().unwrap().is_empty());
    assert!((f.pending() == 0));
}
#[test]
fn streaming_files_cap_each_others_windows_at_their_pool_share() {
    const MIB: u64 = TLRangePayloadBytes as u64;
    // Other streaming files, then this file's read-ahead front in MiB after
    // the first fill and after the stream reads 12 MiB, with pool shares of
    // 144, 72, 48, 36, 24 and 18 MiB. Refills wait for half the window, at most
    // a range: alone or beside one other stream, the 72 MiB policy window fits
    // the share and the 12 MiB gap stays under 24; beside two, the 48 MiB share
    // caps it; beside three, the first fill stops after one range with 12 MiB
    // left, under 18.
    for (policy, others, first, front) in [
        (2 * RANGE, &[][..], 48, 48),
        (2 * RANGE, &[9][..], 48, 48),
        (3 * RANGE, &[][..], 72, 72),
        (3 * RANGE, &[9][..], 72, 72),
        (3 * RANGE, &[9, 11][..], 48, 48),
        (3 * RANGE, &[9, 11, 13][..], 24, 12 + 36),
        (3 * RANGE, &[9, 11, 13, 15, 17][..], 24, 12 + 24),
        (3 * RANGE, &[9, 11, 13, 15, 17, 19, 21][..], 18, 12 + 18),
    ] {
        let (first, front) = (first * MIB, front * MIB);
        let f = Fixture::new();
        let worker = ptr::from_ref(f.worker.as_ref());
        let drain = || {
            let mut fetched = 0;
            while !(f.pending() == 0) {
                fetched += f.arrive(0, true);
            }
            fetched
        };
        // SAFETY: retained fixture; this file's retired demand starts its
        // stream, and the other files' announcements are balanced below.
        unsafe {
            for &other in others {
                demand_admit(worker, other, true);
            }
            select(worker, 7, RANGE * 10, 0, policy);
            demand_admit(worker, 7, true);
            demand_finished(worker, 7, true, true);
        }
        assert_eq!(drain(), first, "{} streams", others.len() + 1);
        // SAFETY: fixture owns the cache; the foreground reads 12 MiB and its
        // next retired demand resumes the stream.
        unsafe {
            let condition = f.worker.condition.lock();
            crate::cache::read_progress(&mut (*f.worker.state.get()).cache, 12 * MIB);
            drop(condition);
            demand_admit(worker, 7, true);
            demand_finished(worker, 7, true, true);
        }
        assert_eq!(first + drain(), front, "{} streams", others.len() + 1);
        // SAFETY: balance the other files' announcements without resuming.
        unsafe {
            for &other in others {
                demand_finished(worker, other, true, false);
            }
        }
        assert!(f.worker.demands.lock().unwrap().is_empty());
    }
}
#[test]
fn demand_tally_balances_streaming_and_random_announcements() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    let tally = || {
        let mut demands = f.worker.demands.lock().unwrap().clone();
        demands.sort_unstable();
        demands
    };
    // SAFETY: retained fixture; every announcement is balanced below.
    unsafe {
        demand_admit(worker, 9, true);
        demand_admit(worker, 9, false);
        demand_admit(worker, 7, true);
        demand_admit(worker, 9, true);
    }
    assert_eq!(tally(), [(7, 1, 1), (9, 3, 2)]);
    // SAFETY: each retirement repeats its admission's flag.
    unsafe { demand_finished(worker, 9, true, false) };
    assert_eq!(tally(), [(7, 1, 1), (9, 2, 1)]);
    // SAFETY: as above.
    unsafe { demand_finished(worker, 9, false, false) };
    assert_eq!(tally(), [(7, 1, 1), (9, 1, 1)]);
    // SAFETY: as above.
    unsafe {
        demand_finished(worker, 9, true, false);
        demand_finished(worker, 7, true, false);
    }
    assert!(tally().is_empty());
    assert_eq!(f.submitted(), 0);
}
#[test]
#[should_panic(expected = "announced streaming demand")]
fn retiring_streaming_demand_that_was_announced_random_panics() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: retained fixture; the mismatched retirement panics before any
    // condition is taken.
    unsafe {
        demand_admit(worker, 9, false);
        demand_finished(worker, 9, true, false);
    }
}
#[test]
fn a_files_own_queued_demand_keeps_its_stream_in_half_window_ranges() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: retained fixture and balanced foreground announcements.
    unsafe {
        select(worker, 7, RANGE * 10, 0, 2 * RANGE);
        demand_admit(worker, 7, true);
        demand_admit(worker, 7, true);
    }
    assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
    assert_eq!(f.arrive(0, true), 1);
    // Completion chains speculation although the same file's demand is queued.
    assert_eq!(f.submitted(), 2);
    assert_eq!(f.arrive(0, true), RANGE);
    // Less than half of the window is free: wait rather than fetch a sliver.
    assert_eq!(f.submitted(), 2);
    // SAFETY: fixture owns the cache; model the foreground consuming RANGE bytes.
    unsafe {
        let condition = f.worker.condition.lock();
        crate::cache::read_progress(&mut (*f.worker.state.get()).cache, RANGE);
        drop(condition);
        demand_finished(worker, 7, true, true);
    }
    assert_eq!(f.submitted(), 3);
    assert_eq!(f.arrive(0, true), RANGE);
    // SAFETY: balance the final announcement.
    unsafe { demand_finished(worker, 7, true, true) };
    assert!((f.pending() == 0));
}
#[test]
fn an_exclusive_owner_pauses_speculation_until_demand_resumes_it() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: retained fixture; exclusivity is balanced below.
    unsafe {
        select(worker, 7, RANGE * 10, 0, RANGE);
        exclusive_begin(worker);
    }
    assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
    f.arrive(0, true);
    assert_eq!(f.submitted(), 1);
    // SAFETY: ending exclusivity never schedules speculation by itself.
    unsafe { exclusive_end(worker) };
    assert_eq!(f.submitted(), 1);
    // SAFETY: a retired demand of the selected file resumes the stream.
    unsafe {
        demand_admit(worker, 7, true);
        demand_finished(worker, 7, true, true);
    }
    assert_eq!(f.submitted(), 2);
    f.arrive(0, true);
    assert!((f.pending() == 0));
}
#[test]
fn failed_retirement_never_resumes_speculation() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: retained fixture and balanced foreground announcements.
    unsafe {
        select(worker, 7, RANGE * 10, 0, RANGE);
        demand_admit(worker, 7, true);
        demand_finished(worker, 7, true, false);
    }
    assert_eq!(f.submitted(), 0);
    // SAFETY: the same retirement after success does resume the window.
    unsafe {
        demand_admit(worker, 7, true);
        demand_finished(worker, 7, true, true);
    }
    assert_eq!(f.submitted(), 1);
    f.arrive(0, true);
}
#[test]
fn producer_keeps_its_handle_when_foreground_selects_another_file() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: fixture owns the foreground selection and retained worker.
    unsafe { select(worker, 7, RANGE * 10, 0, 0) };
    assert!(f.begin(0, 1024, RotorFSCacheDemand as u32));
    // SAFETY: selecting another file cannot mutate the admitted range.
    unsafe {
        select(worker, 9, RANGE * 10, 0, 0);
        assert_eq!((*f.worker.state.get()).range.handle, 7);
    }
    f.arrive(0, true);
    // SAFETY: completed producer, no fixture callbacks or parallel users.
    unsafe {
        assert!(!(*f.worker.state.get()).cache.contains(0));
        select(worker, 7, RANGE * 10, 0, 0);
        assert!((*f.worker.state.get()).cache.contains(0));
    }
}

// Genuine condition wait/stop race. The kept job models a producer blocked
// inside platform I/O; only completion retires it, even after a stopped
// foreground waiter has already returned.
mod concurrent {
    use super::*;
    use std::time::{Duration, Instant};
    /// Waits until `done`, with a guard of 60 s against a hang: whether it
    /// came.
    fn within(done: impl Fn() -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(60);
        while !done() {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
        true
    }
    #[test]
    fn stop_wakes_waiter_before_producer_completion_and_spurious_wake_does_not_resubmit() {
        let f = Fixture::new();
        let address = Arc::as_ptr(&f.worker) as usize;
        std::thread::scope(|scope| {
            let waiter = scope.spawn(move || {
                let mut view = CopyView {
                    offset: 99,
                    length: 99,
                    slots: [99; crate::cache::CELLS],
                    ..CopyView::default()
                };
                // SAFETY: the owner outlives the scope. The condition
                // serializes all cache access; only this waiter owns the output.
                let status = unsafe { prepare(address as *mut Worker, 100, 7, 19, &mut view) };
                assert_eq!(
                    (view.offset, view.length, view.slots),
                    (99, 99, [99; crate::cache::CELLS])
                );
                status
            });
            // The waiter submits under the condition before it waits, and
            // counts the wait under it. Each count is read before the stop
            // and asserted after it, so a failed check ends the waiter's
            // wait and the scope.
            let waits = || f.worker.waits.load(Ordering::SeqCst);
            let waited = within(|| waits() != 0).then(|| {
                // A genuine spurious wake under the same condition: taking
                // the lock waits for the waiter to release it in its wait.
                let _condition = f.worker.condition.lock();
                f.worker.condition.notify();
                (waits(), f.submitted())
            });
            // The waiter waits again only after it rechecked its bank.
            let rechecked = waited.is_some_and(|(waited, _)| within(|| waits() > waited));
            let submitted = f.submitted();
            // SAFETY: stop may race the waiter and the producer; it does not join.
            unsafe { stop(address as *mut Worker) };
            assert_eq!(waiter.join().unwrap(), libc::ECANCELED);
            let (_, before) = waited.expect("no wait of the waiter within 60 s");
            assert_eq!(before, 1);
            assert!(rechecked, "no second wait of the waiter within 60 s");
            assert_eq!(submitted, 1, "the spurious wake submitted again");
        });
        assert_eq!(f.finished.get(), 0);
        // SAFETY: the waiter joined, and the kept producer has not completed.
        assert!(unsafe { (*f.worker.state.get()).cache.in_flight });
        // One real completion retires its late error without publication.
        f.arrive(libc::EIO, false);
        // SAFETY: the producer's completion returned; the fence sees its state.
        unsafe { super::super::join(address as *mut Worker) };
        assert!(f.worker.failure().is_none());
        // SAFETY: every user joined before the final cache inspection.
        assert!(!unsafe { (*f.worker.state.get()).cache.in_flight });
    }
}

#[test]
fn join_returns_on_its_own_executor_and_waits_elsewhere() {
    let worker = create(ptr::null_mut());
    let (finished, done) = std::sync::mpsc::channel::<()>();
    unsafe extern "C" fn joined(context: *mut c_void) {
        // SAFETY: the test's boxed pair, consumed once.
        let (worker, finished) =
            *unsafe { Box::from_raw(context.cast::<(Arc<Worker>, std::sync::mpsc::Sender<()>)>()) };
        // On its own executor, join must not wait for itself.
        worker.join();
        finished.send(()).unwrap();
    }
    let context = Box::into_raw(Box::new((Arc::clone(&worker), finished)));
    // SAFETY: the job consumes its box.
    unsafe { worker.executor.submit(context.cast(), joined) };
    // The job starts on libdispatch's threads, which the tests share: the
    // wait is only a guard against a join that waits for itself.
    done.recv_timeout(std::time::Duration::from_secs(60))
        .expect("a join on its own executor did not return within 60 s");
    // Elsewhere join waits for the executor's earlier work: a job that ends
    // only once a caller is inside join.
    let ran = Arc::new(AtomicBool::new(false));
    unsafe extern "C" fn mark(context: *mut c_void) {
        // SAFETY: the test's boxed pair, consumed once.
        let (worker, ran) =
            *unsafe { Box::from_raw(context.cast::<(Arc<Worker>, Arc<AtomicBool>)>()) };
        // A guard against a join that never comes: the job then ends
        // without its mark.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
        while worker.joining.load(Ordering::SeqCst) == 0 {
            if std::time::Instant::now() >= deadline {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        ran.store(true, Ordering::SeqCst);
    }
    let context = Box::into_raw(Box::new((Arc::clone(&worker), Arc::clone(&ran))));
    // SAFETY: the job consumes its box.
    unsafe { worker.executor.submit(context.cast(), mark) };
    worker.join();
    assert!(
        ran.load(Ordering::SeqCst),
        "join returned before the job it was called behind"
    );
}
#[test]
fn the_executor_runs_at_the_user_initiated_qos() {
    unsafe extern "C" {
        fn dispatch_queue_get_qos_class(queue: *mut c_void, priority: *mut c_int) -> c_uint;
    }
    let worker = create(ptr::null_mut());
    for queue in [&worker.executor, &worker.watch.queue] {
        let mut priority = 0;
        // SAFETY: live queues and an exclusive output word.
        let class = unsafe { dispatch_queue_get_qos_class(queue.raw(), &mut priority) };
        assert_eq!((class, priority), (dispatch::USER_INITIATED, 0));
    }
}
#[test]
fn a_job_holds_the_native_owner_from_submission_through_return() {
    unsafe extern "C" {
        fn objc_getClass(name: *const std::ffi::c_char) -> *mut c_void;
        fn class_createInstance(class: *mut c_void, extra: usize) -> *mut c_void;
    }
    // A plain Objective-C object stands in for the native reader.
    // SAFETY: libobjc's root class, instantiated with one reference.
    let owner = unsafe { class_createInstance(objc_getClass(c"NSObject".as_ptr()), 0) };
    // SAFETY: a live object that allows weak references.
    let weak = unsafe { native::Weak::new(owner) };
    let f = Fixture::owned_by(owner);
    assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
    // The creator's reference goes; the kept job's retain keeps the owner.
    // SAFETY: the one reference class_createInstance returned.
    drop(unsafe { native::Strong::adopt(owner) });
    assert!(weak.load().is_some());
    // A stopped job completes without a reader, and its return releases the
    // owner, which deallocates.
    // SAFETY: a live worker; stop may precede the job.
    unsafe { stop(Arc::as_ptr(&f.worker).cast_mut()) };
    let (context, job) = f.take();
    // SAFETY: the kept production job and the references it owns.
    unsafe { job(context) };
    assert!(weak.load().is_none());
    assert_eq!(Arc::strong_count(&f.worker), 1);
}

/// What the per-request executor and condition operations cost, beside the
/// equivalent Objective-C primitives: a block that captured the reader,
/// submitted with dispatch_async and copied with its owner's retain, an
/// empty block's dispatch_sync, and NSCondition. A
/// measurement, not a check, run by hand:
/// `cargo test --release --lib -- --ignored --nocapture executor_and_condition_cost`.
/// This binary's dispatch_async_f passes through dispatch_hooks (a lock and a
/// scan of the held queues), so the Rust submissions measured here are an
/// upper bound of the product's.
#[test]
#[ignore = "a measurement, not a check"]
fn executor_and_condition_cost() {
    use std::{ffi::c_char, hint::black_box, time::Instant};
    #[link(name = "objc")]
    unsafe extern "C" {
        fn objc_getClass(name: *const c_char) -> *mut c_void;
        fn class_createInstance(class: *mut c_void, extra: usize) -> *mut c_void;
        fn sel_registerName(name: *const c_char) -> *const c_void;
        fn objc_msgSend(receiver: *mut c_void, selector: *const c_void) -> *mut c_void;
    }
    unsafe extern "C" {
        static _NSConcreteStackBlock: [*const c_void; 32];
        fn _Block_object_assign(destination: *mut c_void, object: *const c_void, flags: c_int);
        fn _Block_object_dispose(object: *const c_void, flags: c_int);
        fn dispatch_async(queue: *mut c_void, block: *mut c_void);
        fn dispatch_sync(queue: *mut c_void, block: *mut c_void);
    }
    /// A block literal that captured two objects, as clang lays one out.
    #[repr(C)]
    struct Block {
        isa: *const c_void,
        flags: c_int,
        reserved: c_int,
        invoke: unsafe extern "C" fn(*mut Block),
        descriptor: *const Descriptor,
        owner: *mut c_void,
        condition: *mut c_void,
    }
    #[repr(C)]
    struct Descriptor {
        reserved: usize,
        size: usize,
        copy: unsafe extern "C" fn(*mut Block, *const Block),
        dispose: unsafe extern "C" fn(*const Block),
    }
    const HAS_COPY_DISPOSE: c_int = 1 << 25;
    const FIELD_IS_OBJECT: c_int = 3;
    unsafe extern "C" fn copy(destination: *mut Block, source: *const Block) {
        // SAFETY: the runtime's copy of a live block: retain each capture.
        unsafe {
            _Block_object_assign(
                (&raw mut (*destination).owner).cast(),
                (*source).owner,
                FIELD_IS_OBJECT,
            );
            _Block_object_assign(
                (&raw mut (*destination).condition).cast(),
                (*source).condition,
                FIELD_IS_OBJECT,
            );
        }
    }
    unsafe extern "C" fn dispose(block: *const Block) {
        // SAFETY: the runtime's disposal of a copied block: release each capture.
        unsafe {
            _Block_object_dispose((*block).owner, FIELD_IS_OBJECT);
            _Block_object_dispose((*block).condition, FIELD_IS_OBJECT);
        }
    }
    static DESCRIPTOR: Descriptor = Descriptor {
        reserved: 0,
        size: size_of::<Block>(),
        copy,
        dispose,
    };
    struct Selectors {
        lock: *const c_void,
        unlock: *const c_void,
        broadcast: *const c_void,
    }
    // SAFETY: registered selectors are immutable and process-wide.
    unsafe impl Sync for Selectors {}
    // SAFETY: as above.
    unsafe impl Send for Selectors {}
    static SELECTORS: std::sync::OnceLock<Selectors> = std::sync::OnceLock::new();
    /// The comparison job's use of the worker's condition: lock and unlock it.
    unsafe extern "C" fn job(block: *mut Block) {
        let selectors = SELECTORS.get().unwrap();
        // SAFETY: the block's retained NSCondition.
        unsafe {
            objc_msgSend((*block).condition, selectors.lock);
            objc_msgSend((*block).condition, selectors.unlock);
        }
    }
    unsafe extern "C" fn empty(_: *mut Block) {}
    // NSCondition is Foundation's; this binary loads it for the comparison.
    // SAFETY: a system framework's path; it stays loaded.
    let foundation = unsafe {
        libc::dlopen(
            c"/System/Library/Frameworks/Foundation.framework/Foundation".as_ptr(),
            libc::RTLD_NOW,
        )
    };
    assert!(!foundation.is_null());
    // SAFETY: registered selector names and classes, each instantiated once.
    let (owner, ns_condition) = unsafe {
        SELECTORS.get_or_init(|| Selectors {
            lock: sel_registerName(c"lock".as_ptr()),
            unlock: sel_registerName(c"unlock".as_ptr()),
            broadcast: sel_registerName(c"broadcast".as_ptr()),
        });
        let new = sel_registerName(c"new".as_ptr());
        (
            class_createInstance(objc_getClass(c"NSObject".as_ptr()), 0),
            objc_msgSend(objc_getClass(c"NSCondition".as_ptr()), new),
        )
    };
    let selectors = SELECTORS.get().unwrap();
    let worker = create(ptr::null_mut());
    let queue = &worker.executor;
    const JOBS: u32 = 200_000;
    const NOTIFIES: u32 = 2_000_000;
    let per = |start: Instant, count: u32| start.elapsed().as_nanos() as f64 / count as f64;
    for pass in 0..3 {
        // The worker's submission: one Arc count and one retain of the native
        // owner pass to the job, which locks the condition and returns both.
        unsafe extern "C" fn run(context: *mut c_void) {
            // SAFETY: the count and the retain the submission lent this job.
            let worker = unsafe { Arc::from_raw(context.cast_const().cast::<Worker>()) };
            // SAFETY: as above.
            let _owner = unsafe { native::Strong::adopt(worker.native) };
            drop(black_box(worker.condition.lock()));
        }
        let start = Instant::now();
        for _ in 0..JOBS {
            // SAFETY: as Worker::begin submits: the job returns both.
            unsafe {
                Arc::increment_strong_count(Arc::as_ptr(&worker));
                std::mem::forget(native::Strong::retain(owner));
                queue.submit(Arc::as_ptr(&worker).cast_mut().cast(), run);
            }
        }
        queue.fence();
        let rust_submit = per(start, JOBS);
        let start = Instant::now();
        for _ in 0..JOBS {
            let mut block = Block {
                // SAFETY: the address of libSystem's stack block class.
                isa: unsafe { _NSConcreteStackBlock.as_ptr().cast() },
                flags: HAS_COPY_DISPOSE,
                reserved: 0,
                invoke: job,
                descriptor: &DESCRIPTOR,
                owner,
                condition: ns_condition,
            };
            // SAFETY: libdispatch copies the stack block, retaining its
            // captures, and releases the copy after it ran.
            unsafe { dispatch_async(queue.raw(), (&raw mut block).cast()) };
        }
        queue.fence();
        let block_submit = per(start, JOBS);
        let start = Instant::now();
        for _ in 0..JOBS {
            queue.fence();
        }
        let rust_join = per(start, JOBS);
        let start = Instant::now();
        for _ in 0..JOBS {
            let mut block = Block {
                // SAFETY: as above.
                isa: unsafe { _NSConcreteStackBlock.as_ptr().cast() },
                flags: 0,
                reserved: 0,
                invoke: empty,
                descriptor: &DESCRIPTOR,
                owner: ptr::null_mut(),
                condition: ptr::null_mut(),
            };
            // SAFETY: a stack block that runs before the call returns.
            unsafe { dispatch_sync(queue.raw(), (&raw mut block).cast()) };
        }
        let block_join = per(start, JOBS);
        let condition = Condition::new();
        let start = Instant::now();
        for _ in 0..NOTIFIES {
            let guard = black_box(&condition).lock();
            condition.notify();
            drop(guard);
        }
        let rust_notify = per(start, NOTIFIES);
        let start = Instant::now();
        for _ in 0..NOTIFIES {
            // SAFETY: the live NSCondition, locked and unlocked on this thread.
            unsafe {
                objc_msgSend(black_box(ns_condition), selectors.lock);
                objc_msgSend(ns_condition, selectors.broadcast);
                objc_msgSend(ns_condition, selectors.unlock);
            }
        }
        let objc_notify = per(start, NOTIFIES);
        if pass > 0 {
            eprintln!(
                "pass {pass}: submit and run, Rust {rust_submit:.1} ns, block {block_submit:.1} ns; \
                 idle join, dispatch_sync_f {rust_join:.1} ns, dispatch_sync {block_join:.1} ns; \
                 lock, notify, unlock, Condvar {rust_notify:.1} ns, NSCondition {objc_notify:.1} ns"
            );
        }
    }
    // SAFETY: the references this measurement made.
    unsafe {
        drop(native::Strong::adopt(owner));
        drop(native::Strong::adopt(ns_condition));
    }
}

/// A stop fences the lane before it sets the stop flag, and a fence alone,
/// set by the lane's posts and polls, its session or the link watcher, is
/// enough to refuse a new stream of either mode and a direct batch.
#[test]
fn a_fenced_lane_admits_no_stream() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref()).cast_mut();
    // SAFETY: a live worker; no producer runs.
    unsafe { stop(worker) };
    assert!(f.worker.fence().is_set());
    assert!(!f.begin(0, 1, RotorFSCacheDemand as u32));
    // SAFETY: nothing was admitted, so nothing needs joining.
    unsafe { f.worker.restart() };
    assert!(!f.worker.fence().is_set());
    f.worker.fence().set();
    // SAFETY: exclusive fixture; select a window so prefetch could speculate.
    unsafe { (*f.worker.state.get()).cache.select(0, 1, RANGE) };
    assert!(!f.begin(0, 1, RotorFSCacheDemand as u32));
    assert!(!f.begin(0, 0, RotorFSCachePrefetch as u32));
    let _condition = f.worker.condition.lock();
    // SAFETY: the condition is held.
    assert_eq!(unsafe { idle_error_locked(worker) }, libc::ENOTCONN);
    assert_eq!(f.submitted(), 0);
}

/// The control of a lane ends while a family's demand lease is outstanding:
/// the session's failure waits for the lease, but the lane is fenced at once,
/// so the worker admits no stream before cleanup. The watch's event is
/// delivered by calling its handler with the watched descriptor, the end of
/// the stream already there.
#[test]
fn control_end_with_a_demand_lease_fences_the_lane_and_begin_refuses() {
    use std::os::{fd::IntoRawFd, unix::net::UnixStream};
    let f = Fixture::new();
    let watched = dispatch_hooks::hold(f.worker.watch.queue.raw());
    let (local, peer) = UnixStream::pair().unwrap();
    let control = crate::control::create(local.into_raw_fd()).unwrap();
    let session = crate::session::Session::new(false, Arc::clone(f.worker.fence()));
    // The source's own events change nothing: the case delivers its event.
    let readable: crate::watch::Readable = Arc::new(|_| {});
    // SAFETY: the case stands in for the reader monitor.
    assert!(unsafe { f.worker.watch.start(Some(&control), readable) }.is_ok());
    let descriptor = watched.sources()[0].descriptor;
    // SAFETY: the case's family keeps the lease through the case.
    unsafe { f.worker.watch.acquire_demand() };
    {
        let _condition = f.worker.condition.lock();
        // SAFETY: the condition is held.
        let error = unsafe { idle_error_locked(ptr::from_ref(f.worker.as_ref())) };
        assert_eq!(error, 0);
    }
    // The peer ends its socket, which a child that is mid-spawn and holds a
    // copy of the descriptor cannot hold back, as it could a close alone.
    peer.shutdown(std::net::Shutdown::Both).unwrap();
    drop(peer);
    // SAFETY: the worker, its watch and the session outlive the call, and
    // the source keeps the duplicate open.
    unsafe { f.worker.watch.readable(&session, descriptor) };
    // The failure is deferred to the lease's release, not run: the lane is
    // still attached, and only fenced.
    assert!(session.failed());
    assert!(f.worker.attached());
    assert!(f.worker.fence().is_set());
    assert!(!f.begin(0, 1, RotorFSCacheDemand as u32));
    assert_eq!(f.submitted(), 0);
    let _condition = f.worker.condition.lock();
    // SAFETY: the condition is held.
    let error = unsafe { idle_error_locked(ptr::from_ref(f.worker.as_ref())) };
    assert_eq!(error, libc::ENOTCONN);
}

#[test]
fn staged_range_and_inline_finish_respect_exclusive_joining_and_handle_switch() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: exclusive fixture setup.
    unsafe {
        select(worker, 7, RANGE * 10, 0, 2 * RANGE);
        assert!(
            f.worker
                .begin(RANGE * 10, RANGE, RANGE, RotorFSCacheDemand as u32)
        );
        // Advance high_water so begin_staged qualifies (desired >= 24 MiB).
        select(worker, 7, RANGE * 10, RANGE, 2 * RANGE);
        // While an exclusive owner holds the lane, staging is declined.
        exclusive_begin(worker);
        assert!(f.worker.stage_next().is_none());
        exclusive_end(worker);
        // While a caller is joining, staging is declined.
        f.worker.joining.store(1, Ordering::SeqCst);
        assert!(f.worker.stage_next().is_none());
        f.worker.joining.store(0, Ordering::SeqCst);
        // Normal case: stage_next reserves the next 24 MiB range.
        let (staged, _, count) = f.worker.stage_next().expect("staged range");
        assert_eq!(
            (staged.handle, staged.offset, staged.length, count),
            (7, 2 * RANGE, RANGE, 8)
        );
        // If exclusive_begin arrives before promotion, promote_staged declines
        // and abort_staged cleans up.
        exclusive_begin(worker);
        assert!(!f.worker.promote_staged());
        exclusive_end(worker);
        // If joining arrives before promotion, promote_staged declines.
        f.worker.joining.store(1, Ordering::SeqCst);
        assert!(!f.worker.promote_staged());
        f.worker.joining.store(0, Ordering::SeqCst);
        // If foreground switches to another handle, promote_staged declines.
        select(worker, 9, RANGE * 10, 0, 2 * RANGE);
        assert!(!f.worker.promote_staged());
        f.worker.abort_staged();
        // Switch back to handle 7, stage again, and verify promote_staged succeeds.
        select(worker, 7, RANGE * 10, RANGE, 2 * RANGE);
        let (staged, _, _) = f.worker.stage_next().expect("staged again");
        assert!(f.worker.promote_staged());
        assert_eq!((*f.worker.state.get()).range.offset, staged.offset);
        // Inline finish returns Some(next) on same handle without submitting to
        // the executor when joining == 0, and falls back to executor submission
        // when joining != 0.
        let submitted_before = f.submitted();
        select(worker, 7, RANGE * 10, 2 * RANGE, 2 * RANGE);
        let inline_next = f.worker.finish(0, None, false, true);
        assert!(inline_next.is_some());
        assert_eq!(
            f.submitted(),
            submitted_before,
            "chained inline without GCD submit"
        );
        f.worker.joining.store(1, Ordering::SeqCst);
        select(worker, 7, RANGE * 10, 3 * RANGE, 2 * RANGE);
        let yielded = f.worker.finish(0, None, false, true);
        f.worker.joining.store(0, Ordering::SeqCst);
        assert!(yielded.is_none(), "yielded to executor when joining");
        assert_eq!(f.submitted(), submitted_before + 1);
    }
}

#[test]
fn select_and_prepare_fuses_selection_high_water_and_pinning() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref()).cast_mut();
    // SAFETY: exclusive fixture setup.
    unsafe {
        // Publish two speculative banks for handle 7 (ahead = 0 so arrive does
        // not auto-chain another prefetch) and one demand bank for handle 9.
        select(worker, 7, RANGE * 10, 0, 0);
        assert!(f.begin(
            0,
            2 * BANK,
            crate::cache::RotorFSCacheExplicitPrefetch as u32
        ));
        assert_eq!(f.arrive(0, true), 2 * BANK);
        select(worker, 9, RANGE * 10, 0, 0);
        assert!(f.begin(0, BANK, RotorFSCacheDemand as u32));
        assert_eq!(f.arrive(0, true), BANK);

        // `reselect = true` selects handle 7 and pins bank 0 under one lock.
        let mut view = CopyView::default();
        assert_eq!(
            select_and_prepare(
                worker,
                7,
                RANGE * 10,
                0,
                2 * RANGE,
                BANK as usize,
                true,
                &mut view,
            ),
            0
        );
        assert_eq!(
            (view.offset, view.length, view.consumed),
            (0, BANK as u32, 0)
        );
        assert!(f.worker.speculating.load(Ordering::Relaxed));

        // `reselect = false` updates `high_water` and pins bank 1 without
        // disturbing the selected handle or ahead window.
        let mut view2 = CopyView::default();
        assert_eq!(
            select_and_prepare(
                worker,
                7,
                RANGE * 10,
                BANK,
                2 * RANGE,
                BANK as usize,
                false,
                &mut view2,
            ),
            0
        );
        assert_eq!(
            (view2.offset, view2.length, view2.consumed),
            (BANK, BANK as u32, 0)
        );
        assert!(f.worker.speculating.load(Ordering::Relaxed));

        // Switching to handle 9 with `ahead = 0` clears `speculating` and pins
        // its non-speculative bank (`consumed == u32::MAX`).
        let mut view3 = CopyView::default();
        assert_eq!(
            select_and_prepare(worker, 9, RANGE * 10, 0, 0, BANK as usize, true, &mut view3),
            0
        );
        assert_eq!(
            (view3.offset, view3.length, view3.consumed),
            (0, BANK as u32, u32::MAX)
        );
        assert!(!f.worker.speculating.load(Ordering::Relaxed));
    }
}

#[test]
fn demand_finished_tracks_stream_in_flight_and_resumes_after_blockers_clear() {
    let f = Fixture::new();
    let worker = ptr::from_ref(f.worker.as_ref());
    // SAFETY: exclusive fixture setup and balanced demand announcements.
    unsafe {
        select(worker, 7, RANGE * 10, 0, RANGE);
        demand_admit(worker, 7, true);
        demand_admit(worker, 9, false);
        assert!(!f.worker.stream_in_flight.load(Ordering::Acquire));
        assert!(f.begin(0, 1, RotorFSCacheDemand as u32));
        assert!(f.worker.stream_in_flight.load(Ordering::Acquire));

        // While the stream is in flight, retiring streaming demand does not
        // submit another stream or disturb `stream_in_flight`.
        demand_finished(worker, 7, true, true);
        assert_eq!(f.submitted(), 1);
        assert!(f.worker.stream_in_flight.load(Ordering::Acquire));

        // Completing the stream clears `stream_in_flight`; the remaining
        // random demand blocks prefetch during `finish()`.
        assert_eq!(f.arrive(0, true), 1);
        assert!(!f.worker.stream_in_flight.load(Ordering::Acquire));
        assert_eq!(f.submitted(), 1);

        // Retiring the blocking random demand sees `!stream_in_flight` and
        // immediately resumes prefetch.
        demand_finished(worker, 9, false, true);
        assert_eq!(f.submitted(), 2);
        assert!(f.worker.stream_in_flight.load(Ordering::Acquire));

        // `forget_pool` and `restart` clear `stream_in_flight`.
        assert_eq!(f.arrive(0, true), RANGE - 1);
        assert!(!f.worker.stream_in_flight.load(Ordering::Acquire));
    }
}
