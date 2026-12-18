//! Read worker lifecycle: admission, completion, demand waits, drain and stop.
//! Its producer runs on a serial libdispatch queue of its own at the
//! user-initiated QoS, and one condition, a std Mutex and Condvar, protects
//! its state, cache and control watch. The worker holds its lane's fence
//! (fence::Fence), which the waits of the lane's port load and which
//! admission checks: a fenced lane starts no stream.
use crate::{
    cache::{
        Cache, CopyView, Range, RotorFSCacheDemand, RotorFSCachePrefetch, RotorFSCacheUnavailable,
    },
    dispatch::{self, Queue},
    fence::Fence,
    native,
    watch::{Condition, Watch},
};
use std::{
    cell::UnsafeCell,
    ffi::{CStr, c_int, c_void},
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Instant,
};

/// The key under which each executor holds its worker's address, which join
/// compares to find a worker joining its own executor.
static EXECUTOR: u8 = 0;
/// A published stream failure's text when its stream gave none.
const STREAM_FAILED: &CStr = c"background RDMA stream failed";

#[derive(Default)]
struct State {
    cache: Cache,
    range: Range,
    file_size: u64,
    error: c_int,
    /// The text of a published stream failure, with `error`.
    failure: Option<&'static CStr>,
    /// Direct batches and metadata own this lane's CQ/control: no speculation.
    exclusive: usize,
}
/// Lives in an Arc: each submitted job holds one reference to it, and one
/// retain of the native owner, from submission through its return.
pub struct Worker {
    native: *mut c_void,
    reader: UnsafeCell<*mut crate::reader::Reader>,
    executor: Queue,
    condition: Arc<Condition>,
    pub(crate) watch: Watch,
    stopped: AtomicBool,
    /// The lane's fence, which its session shares: set by a stop, the
    /// session's failure (deferred or not, so also its control's end), the
    /// lane's posts and polls and the link watcher, which also marks it
    /// lost; lifted only by a restart.
    fence: Arc<Fence>,
    /// The executor serves a session: from creation and each joined restart
    /// until cleanup takes the transport back.
    attached: AtomicBool,
    /// Announced foreground demand per file handle: (handle, count, streaming),
    /// where streaming counts requests whose policy has any read-ahead window
    /// (cache::streams). A leaf lock: its holder never acquires the native
    /// condition or calls out.
    demands: Mutex<Vec<(u64, usize, usize)>>,
    /// Last selection may speculate. Only lets retirement skip the condition
    /// for random demand; begin rechecks the real window under the condition.
    speculating: AtomicBool,
    /// Whether a stream range is currently in flight on this worker's cache.
    /// Updated under `condition` alongside `cache.in_flight`; read under
    /// `demands` in `demand_finished` so retiring streaming jobs skip taking
    /// `condition` while a stream is already running.
    stream_in_flight: AtomicBool,
    /// Number of callers waiting inside `join()`: while non-zero, `run()` and
    /// seat-1 pre-staging yield immediately after the active range finishes
    /// instead of chaining inline.
    joining: AtomicUsize,
    /// How many times a foreground caller began to wait on the condition
    /// for its bank (`prepare_locked`), counted under the condition.
    #[cfg(test)]
    waits: AtomicUsize,
    state: UnsafeCell<State>,
}
impl Worker {
    /// Speculation for the selected file keeps streaming while this lane serves
    /// that file's own streaming demand, so fetching overlaps copying, and
    /// another file's streaming demand, so two to four streams keep their
    /// windows. Any demand without a window wins, including a seek within the
    /// selected file, as does an exclusive CQ owner. An isolated page
    /// yields even to queued streaming demand.
    fn demand_blocks_speculation(&self, state: &State) -> bool {
        state.exclusive != 0
            || self
                .demands
                .lock()
                .unwrap()
                .iter()
                .any(|&(_, count, streaming)| count > streaming || state.cache.next_page.is_some())
    }
    /// The sole foreground lane owner just copied a page successfully.
    /// Its non-streaming demand still blocks the producer. Retirement, or
    /// an overlapping fill's completion, rechecks every admission gate.
    pub(crate) fn plan_page(&self, offset: u64, length: usize) {
        let _condition = self.condition.lock();
        // SAFETY: the condition serializes cache access.
        let state = unsafe { &mut *self.state.get() };
        debug_assert!(!state.cache.speculates());
        state.cache.next_page = Some((offset, length));
        self.speculating.store(true, Ordering::Relaxed);
    }
    /// Other files whose streaming demand is announced on this lane.
    fn streaming_others(&self, handle: u64) -> crate::cache::HandleSet {
        let mut set = crate::cache::HandleSet::default();
        for &(h, _, streaming) in self.demands.lock().unwrap().iter() {
            if h != handle && streaming != 0 {
                set.insert(h);
            }
        }
        set
    }
    /// Admits a new range under the held condition without submitting to the
    /// executor yet. Returns the admitted range on success.
    unsafe fn admit_locked(&self, file: u64, offset: u64, length: u64, mode: u32) -> Option<Range> {
        if self.fence.is_set() {
            return None;
        }
        // SAFETY: exclusive state access under the condition.
        let state = unsafe { &mut *self.state.get() };
        if state.error != 0 || !state.cache.can_begin() {
            return None;
        }
        if mode as u64 == RotorFSCachePrefetch
            && (!state.cache.speculates() || self.demand_blocks_speculation(state))
        {
            return None;
        }
        let range = state.cache.begin(file, offset, length, mode);
        if range.length == 0 {
            return None;
        }
        state.file_size = file;
        state.range = range;
        self.stream_in_flight.store(true, Ordering::Release);
        Some(range)
    }
    /// Submits `run` to the serial executor with one worker Arc count and one
    /// native owner retain.
    unsafe fn submit_run(&self) {
        // SAFETY: every worker lives in the Arc create() made; this count and
        // this retain of the native owner pass to the job, which returns them.
        // Submission is asynchronous and serial, and no state borrow lives.
        unsafe {
            Arc::increment_strong_count(ptr::from_ref(self));
            std::mem::forget(native::Strong::retain(self.native));
            self.executor
                .submit(ptr::from_ref(self).cast_mut().cast(), run);
        }
    }
    /// Caller holds the condition. No state borrow crosses the submission.
    /// A fenced lane admits nothing, a stopped one included: stop sets the
    /// fence before the flag.
    unsafe fn begin(&self, file: u64, offset: u64, length: u64, mode: u32) -> bool {
        // SAFETY: caller holds the condition.
        if unsafe { self.admit_locked(file, offset, length, mode) }.is_none() {
            return false;
        }
        // SAFETY: condition held and range admitted.
        unsafe { self.submit_run() };
        true
    }
}

unsafe extern "C" fn run(context: *mut c_void) {
    // SAFETY: begin() lent this job one count of the worker's Arc and one
    // retain of its native owner. The owner drops first: its final release
    // runs the reader's destruction on this queue only after the stream
    // returned, and the worker outlives that destruction until this returns.
    let worker = unsafe { Arc::from_raw(context.cast_const().cast::<Worker>()) };
    // SAFETY: the retain begin() forgot.
    let _owner = unsafe { native::Strong::adopt(worker.native) };
    let mut range = {
        let _condition = worker.condition.lock();
        // SAFETY: copy the admitted range while locked, no borrow across I/O.
        unsafe { (*worker.state.get()).range }
    };
    loop {
        let (error, failure, lost) = if worker.stopped.load(Ordering::Acquire) {
            (libc::ECANCELED, None, false)
        } else {
            // SAFETY: the held owner keeps the reader and its entire Rust engine
            // alive through return. The worker never acquires the operation monitor.
            let (error, failure) = unsafe {
                crate::reader::stream(
                    *worker.reader.get(),
                    range.handle,
                    range.offset,
                    range.length,
                )
            };
            // SAFETY: the admitted worker excludes control replacement until return.
            let lost = error != 0 && unsafe { (&**worker.reader.get()).transport_failed() };
            (error, failure, lost)
        };
        // SAFETY: the job still holds the owner; finish takes the condition.
        let Some(next) = (unsafe { worker.finish(error, failure, lost, true) }) else {
            break;
        };
        range = next;
    }
}
impl Worker {
    pub(crate) unsafe fn bind(&self, reader: *mut crate::reader::Reader) {
        // SAFETY: initialization only, before publication or any submission.
        unsafe { *self.reader.get() = reader };
    }
    #[cfg(test)]
    unsafe fn complete(&self, error: c_int, failure: Option<&'static CStr>, lost: bool) {
        // SAFETY: caller's completion contract; tests expect queued submission.
        let _ = unsafe { self.finish(error, failure, lost, false) };
    }
    /// Completes the active stream range under the condition. When `inline` is
    /// true and the next sequential prefetch continues the same handle with no
    /// caller waiting in `join()`, returns `Some(next)` so `run()` continues
    /// inline without a libdispatch re-enqueue hop.
    unsafe fn finish(
        &self,
        error: c_int,
        failure: Option<&'static CStr>,
        lost: bool,
        inline: bool,
    ) -> Option<Range> {
        let worker = self;
        // Reacquire before completing reservations or publishing failure.
        let _condition = worker.condition.lock();
        let publish = error != 0 && !worker.stopped.load(Ordering::Acquire);
        let (prefetch, file, previous_handle) = {
            // SAFETY: exclusive condition-protected transition; no callback here.
            let state = unsafe { &mut *worker.state.get() };
            let previous_handle = state.range.handle;
            let prefetch = state.cache.complete();
            worker.stream_in_flight.store(false, Ordering::Release);
            if publish {
                state.error = error;
                state.failure = failure;
            }
            (error == 0 && prefetch, state.file_size, previous_handle)
        };
        if publish && lost {
            // SAFETY: only an admitted stream can report transport loss; the
            // job holds its bound reader. Cancellation suppresses late loss.
            unsafe { (&**worker.reader.get()).session().mark_transport_lost() };
        }
        // A stream read expects no control bytes, so it leaves the watch's
        // pending state alone: a failed direct batch's suppression stays.
        let mut next = None;
        if prefetch {
            if inline
                && !worker.stopped.load(Ordering::Acquire)
                && worker.joining.load(Ordering::Acquire) == 0
            {
                // SAFETY: condition held; admit_locked checks fence/error/demand.
                let admitted =
                    unsafe { worker.admit_locked(file, 0, 0, RotorFSCachePrefetch as u32) };
                if let Some(admitted) = admitted {
                    if admitted.handle == previous_handle {
                        next = Some(admitted);
                    } else {
                        // Switching handles yields through the executor queue so
                        // a pending fence for `previous_handle` is never blocked.
                        // SAFETY: condition held and range admitted.
                        unsafe { worker.submit_run() };
                    }
                }
            } else {
                // SAFETY: condition held; begin also excludes stopped/failed/draining.
                unsafe { worker.begin(file, 0, 0, RotorFSCachePrefetch as u32) };
            }
        }
        // Wake waiters after completing every state effect.
        worker.condition.notify();
        next
    }
    /// The failure a stream published for the next foreground operation.
    ///
    /// # Safety
    /// The caller holds the condition.
    pub(crate) unsafe fn failure_locked(&self) -> Option<(&'static CStr, c_int)> {
        // SAFETY: the caller's condition excludes the producer.
        let state = unsafe { &*self.state.get() };
        (state.error != 0).then(|| (state.failure.unwrap_or(STREAM_FAILED), state.error))
    }
    pub(crate) fn failure(&self) -> Option<(&'static CStr, c_int)> {
        let _condition = self.condition.lock();
        // SAFETY: the condition is held.
        unsafe { self.failure_locked() }
    }
    pub(crate) fn condition(&self) -> &Condition {
        &self.condition
    }
    /// The lane's fence, for its session to share.
    pub(crate) fn fence(&self) -> &Arc<Fence> {
        &self.fence
    }
    /// Whether the executor serves a session, so a drain joins it and a
    /// resume must wait for cleanup first.
    pub(crate) fn attached(&self) -> bool {
        self.attached.load(Ordering::SeqCst)
    }
    /// Cleanup has joined the executor and taken the transport back.
    pub(crate) fn detach(&self) {
        self.attached.store(false, Ordering::SeqCst);
    }
    /// Returns once every job submitted before the call has returned; on this
    /// worker's own executor, where waiting would never end, at once.
    pub(crate) fn join(&self) {
        if !Queue::is_current(&raw const EXECUTOR, ptr::from_ref(self).cast()) {
            struct Guard<'a>(&'a AtomicUsize);
            impl Drop for Guard<'_> {
                fn drop(&mut self) {
                    self.0.fetch_sub(1, Ordering::Release);
                }
            }
            self.joining.fetch_add(1, Ordering::AcqRel);
            let _guard = Guard(&self.joining);
            self.executor.fence();
        }
    }
    /// Reserves banks for a pre-staged successor stream range on the second
    /// read seat while the active range finishes.
    pub(crate) unsafe fn stage_next(
        &self,
    ) -> Option<(
        Range,
        [u32; crate::cache::TLRemoteReaderRangeBankCount as usize],
        usize,
    )> {
        let _condition = self.condition.lock();
        if self.fence.is_set()
            || self.stopped.load(Ordering::Acquire)
            || self.joining.load(Ordering::Acquire) != 0
        {
            return None;
        }
        // SAFETY: exclusive state access under the condition.
        let state = unsafe { &mut *self.state.get() };
        if state.error != 0 || self.demand_blocks_speculation(state) {
            return None;
        }
        state.cache.begin_staged(state.file_size)
    }
    /// Promotes a previously staged successor into the active stream range
    /// once the active range ended cleanly, or returns `false` if it must be
    /// cancelled and discarded instead.
    pub(crate) unsafe fn promote_staged(&self) -> bool {
        let _condition = self.condition.lock();
        if self.fence.is_set()
            || self.stopped.load(Ordering::Acquire)
            || self.joining.load(Ordering::Acquire) != 0
        {
            return false;
        }
        // SAFETY: exclusive state access under the condition.
        let state = unsafe { &mut *self.state.get() };
        if state.error != 0 || self.demand_blocks_speculation(state) {
            return false;
        }
        let Some(range) = state.cache.promote_staged(state.file_size) else {
            return false;
        };
        state.range = range;
        self.condition.notify();
        true
    }
    /// Releases a pre-staged successor's reserved banks without promoting it.
    pub(crate) unsafe fn abort_staged(&self) {
        let _condition = self.condition.lock();
        // SAFETY: exclusive state access under the condition.
        unsafe { (*self.state.get()).cache.abort_staged() };
        self.condition.notify();
    }
}

/// An idle worker for `native`'s reader, whose control watch delivers on a
/// queue of its own. No job runs until bind and native initialization
/// finish; destruction follows stop, join and DMA retirement.
pub(crate) fn create(native: *mut c_void) -> Arc<Worker> {
    let condition = Arc::new(Condition::new());
    // Native jobs cross the audited executor boundary, not Rust Send/Sync.
    #[allow(clippy::arc_with_non_send_sync)]
    let worker = Arc::new(Worker {
        native,
        reader: UnsafeCell::new(ptr::null_mut()),
        executor: Queue::serial(
            c"com.dev7a.RotorFS.share-stream",
            Some(dispatch::USER_INITIATED),
        ),
        // The watch is how long an idle volume takes to learn its session
        // ended, so it runs at the transport's own priority rather than the
        // default: a queue the system is free to defer would put that latency
        // behind whatever else the extension happens to be doing, and the
        // person is waiting on the row it turns into.
        watch: Watch::new(
            Arc::clone(&condition),
            c"com.dev7a.RotorFS.share-control-watch",
        ),
        condition,
        stopped: AtomicBool::new(false),
        fence: Arc::new(Fence::new()),
        attached: AtomicBool::new(true),
        demands: Mutex::new(Vec::with_capacity(8)),
        speculating: AtomicBool::new(false),
        stream_in_flight: AtomicBool::new(false),
        joining: AtomicUsize::new(0),
        #[cfg(test)]
        waits: AtomicUsize::new(0),
        state: UnsafeCell::new(State::default()),
    });
    worker
        .executor
        .set_specific(&raw const EXECUTOR, Arc::as_ptr(&worker).cast());
    worker
}
/// # Safety
/// Live owner; returned cache obeys the same external condition/borrow contract.
pub(crate) unsafe fn cache(worker: *mut Worker) -> *mut Cache {
    // SAFETY: derive a raw field pointer without borrowing mutable state.
    unsafe { &raw mut (*(*worker).state.get()).cache }
}
/// Joined foreground owner holds the worker condition. No worker may be
/// admitted while that owner's exclusive announcement remains live.
pub(crate) unsafe fn idle_error_locked(worker: *const Worker) -> c_int {
    // SAFETY: retained owner; caller holds its condition.
    let worker = unsafe { &*worker };
    // SAFETY: no producer can mutate the state while the condition is held.
    let state = unsafe { &*worker.state.get() };
    if state.error != 0 {
        state.error
    } else if worker.stopped.load(Ordering::Acquire) {
        libc::ECANCELED
    } else if worker.fence.is_set() {
        libc::ENOTCONN
    } else if state.cache.in_flight {
        libc::EIO
    } else {
        0
    }
}
/// # Safety
/// Live owner, retained until the final native atomic read.
pub(crate) unsafe fn stop_flag(worker: *const Worker) -> *const AtomicBool {
    // SAFETY: native retains owner; the pointed atomic outlives every read.
    unsafe { &raw const (*worker).stopped }
}
/// The lane's fence, as its verbs context names it.
///
/// # Safety
/// Live owner, retained until the final read.
pub(crate) unsafe fn fence(worker: *const Worker) -> *const Fence {
    // SAFETY: native retains owner, whose Arc keeps the fence.
    Arc::as_ptr(unsafe { &(*worker).fence })
}
/// # Safety
/// Live owner under its condition.
pub(crate) unsafe fn begin_locked(
    worker: *mut Worker,
    file: u64,
    offset: u64,
    length: u64,
    mode: u32,
) -> bool {
    // SAFETY: the caller's condition; the executor retains the job's owner.
    unsafe { (&*worker).begin(file, offset, length, mode) }
}
/// # Safety
/// Live owner under its condition; caller owns lane operation.
pub(crate) unsafe fn worker_prime_locked(
    worker: *mut Worker,
    file: u64,
    offset: u64,
    demand: usize,
) -> c_int {
    // SAFETY: stable owner; condition excludes all other state/cache access.
    let worker = unsafe { &*worker };
    let schedule = {
        // SAFETY: exclusive state borrow, dropped before any submission callback.
        let state = unsafe { &mut *worker.state.get() };
        if state.error != 0 {
            return state.error;
        }
        if worker.stopped.load(Ordering::Acquire) {
            return libc::ECANCELED;
        }
        if demand == 0 {
            return 0;
        }
        !state.cache.in_flight && !state.cache.contains(offset) && offset < file
    };
    if schedule {
        // SAFETY: condition held; no cache borrow crosses the executor callback.
        unsafe { worker.begin(file, offset, demand as u64, RotorFSCacheDemand as u32) };
    }
    0
}
/// Select a foreground file without invalidating another file's ready banks or
/// changing an admitted producer's captured handle. Caller owns the lane monitor.
/// The window is capped at the file's pool share, so both refill paths, demand
/// retirement and producer completion, stay within it.
pub(crate) unsafe fn select(
    worker: *const Worker,
    handle: u64,
    file: u64,
    offset: u64,
    ahead: u64,
) {
    // SAFETY: retained owner; condition serializes the short policy transition.
    let worker = unsafe { &*worker };
    // Leaf demand lock, released before the condition. A stream between
    // requests has no queued demand, so files holding unread read-ahead here
    // count as sharers too.
    let mut sharers = if ahead != 0 {
        worker.streaming_others(handle)
    } else {
        crate::cache::HandleSet::default()
    };
    let _condition = worker.condition.lock();
    // SAFETY: the condition owns the state through this short transition.
    let state = unsafe { &mut *worker.state.get() };
    state.file_size = file;
    let ahead = if ahead != 0 {
        state.cache.window_owners(handle, &mut sharers);
        ahead.min(crate::cache::pool_share(1 + sharers.len()))
    } else {
        0
    };
    state.cache.select(handle, offset, ahead);
    worker
        .speculating
        .store(state.cache.speculates(), Ordering::Relaxed);
}
/// Announcement is made before the volume publishes its queued lane job. It
/// takes only the leaf demand lock, never the worker condition. A streaming
/// request has a read-ahead window; retirement repeats the flag.
pub(crate) unsafe fn demand_admit(worker: *const Worker, handle: u64, streaming: bool) {
    // SAFETY: volume retains the family through every announced foreground job.
    let mut demands = unsafe { &*worker }.demands.lock().unwrap();
    let streaming = usize::from(streaming);
    match demands.iter_mut().find(|(h, ..)| *h == handle) {
        Some((_, count, streams)) => {
            *count += 1;
            *streams += streaming;
        }
        None => demands.push((handle, 1, streaming)),
    }
}
pub(crate) unsafe fn demand_finished(
    worker: *const Worker,
    handle: u64,
    streaming: bool,
    success: bool,
) {
    // SAFETY: retained owner; balances exactly one coordinator announcement.
    let worker = unsafe { &*worker };
    if !success {
        // A sibling can fail after the copy. Withdraw the prediction
        // before removing the demand that still blocks a late completion.
        let _condition = worker.condition.lock();
        // SAFETY: the condition serializes cache access.
        unsafe { (*worker.state.get()).cache.next_page = None };
    }
    let resume = {
        let mut demands = worker.demands.lock().unwrap();
        let index = demands
            .iter()
            .position(|&(h, ..)| h == handle)
            .expect("announced demand");
        let (_, count, streams) = &mut demands[index];
        if streaming {
            *streams = streams.checked_sub(1).expect("announced streaming demand");
        } else {
            assert!(*count > *streams, "announced non-streaming demand");
        }
        *count -= 1;
        if *count == 0 {
            demands.swap_remove(index);
        }
        // `finish()` clears `stream_in_flight` before locking `demands` inside
        // `demand_blocks_speculation`, so either `finish()` sees this removal
        // or we observe `stream_in_flight == false` here.
        success
            && !worker.stream_in_flight.load(Ordering::Acquire)
            && !demands.iter().any(|&(_, count, streams)| count > streams)
    };
    if resume && worker.speculating.load(Ordering::Relaxed) {
        // No volume condition held. Recheck demand priority inside begin
        // under the worker condition; another file's newly admitted demand that
        // does not stream, or an exclusive owner, wins that check. Resuming here
        // restarts a stream a direct batch paused, even while the same file's
        // demand is queued.
        let _condition = worker.condition.lock();
        // SAFETY: the condition is held for the read and the admission.
        unsafe {
            let file = (*worker.state.get()).file_size;
            worker.begin(file, 0, 0, RotorFSCachePrefetch as u32);
        }
    }
}
/// Pauses speculation while the caller owns this lane's CQ or control channel.
/// Taken under the worker condition, so any producer admitted before it is
/// already submitted and a following join waits for it.
pub(crate) unsafe fn exclusive_begin(worker: *const Worker) {
    // SAFETY: retained owner; condition serializes the counter with begin.
    let worker = unsafe { &*worker };
    let _condition = worker.condition.lock();
    // SAFETY: the condition owns the counter.
    unsafe { (*worker.state.get()).exclusive += 1 };
}
/// Balances exclusive_begin. Never resumes speculation itself.
pub(crate) unsafe fn exclusive_end(worker: *const Worker) {
    // SAFETY: retained owner; condition serializes the counter with begin.
    let worker = unsafe { &*worker };
    let _condition = worker.condition.lock();
    // SAFETY: the condition owns the counter.
    let state = unsafe { &mut *worker.state.get() };
    state.exclusive = state.exclusive.checked_sub(1).expect("exclusive owner");
}
impl Worker {
    /// Pins the bank covering `offset` under an already-held condition lock,
    /// waiting on demand fill if necessary and writing the view into `copy`.
    ///
    /// # Safety
    /// Live owner/output, serialized foreground operation; `condition` holds
    /// `self.condition`.
    unsafe fn prepare_locked(
        &self,
        mut condition: std::sync::MutexGuard<'_, ()>,
        file: u64,
        offset: u64,
        length: usize,
        copy: *mut CopyView,
    ) -> c_int {
        let mut miss_started = None;
        let error = loop {
            let (status, view, error, in_flight) = {
                // SAFETY: exclusive condition-protected state; drop before callback.
                let state = unsafe { &mut *self.state.get() };
                let available = state.error == 0 && !self.stopped.load(Ordering::Acquire);
                let (status, view) = state.cache.prepare(offset, available);
                (status, view, state.error, state.cache.in_flight)
            };
            if status as u64 == RotorFSCacheUnavailable {
                break if error != 0 { error } else { libc::ECANCELED };
            }
            if let Some(view) = view {
                if miss_started.is_none() {
                    crate::read_profile::record_cache_hit();
                }
                // SAFETY: caller supplied aligned separate output; pin remains held.
                unsafe { ptr::write(copy, view) };
                break 0;
            }
            if miss_started.is_none() {
                miss_started = Some(Instant::now());
                crate::read_profile::record_cache_miss();
            }
            if !in_flight
                // SAFETY: condition held; no mutable borrow crosses submission.
                && !unsafe { self.begin(file, offset, length as u64, RotorFSCacheDemand as u32) }
            {
                // SAFETY: clear waiting state on failed admission while locked.
                unsafe { (*self.state.get()).cache.prepare(offset, false) };
                break libc::EIO;
            }
            // The wait drops and retakes the condition. No state reference
            // survives it; spurious wakeups retry all predicates.
            #[cfg(test)]
            self.waits.fetch_add(1, Ordering::SeqCst);
            condition = self.condition.wait(condition);
        };
        drop(condition);
        if let Some(started) = miss_started {
            crate::read_profile::record_cache_wait(crate::read_profile::elapsed_ns(started));
        }
        error
    }
}
/// # Safety
/// Live owner/output, serialized foreground operation; condition not held.
pub(crate) unsafe fn prepare(
    worker: *mut Worker,
    file: u64,
    offset: u64,
    length: usize,
    copy: *mut CopyView,
) -> c_int {
    if worker.is_null() || copy.is_null() {
        return libc::EINVAL;
    }
    // SAFETY: stable caller-owned worker.
    let worker = unsafe { &*worker };
    let condition = worker.condition.lock();
    // SAFETY: condition held; caller supplied aligned separate output.
    unsafe { worker.prepare_locked(condition, file, offset, length, copy) }
}
/// Combines file selection (or frontier update when `reselect` is false) with
/// bank pinning under a single worker condition lock.
///
/// # Safety
/// Live owner/output, serialized foreground operation; condition not held.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn select_and_prepare(
    worker: *mut Worker,
    handle: u64,
    file: u64,
    offset: u64,
    ahead: u64,
    length: usize,
    reselect: bool,
    copy: *mut CopyView,
) -> c_int {
    if worker.is_null() || copy.is_null() {
        return libc::EINVAL;
    }
    // SAFETY: stable caller-owned worker.
    let worker = unsafe { &*worker };
    let mut sharers = if reselect && ahead != 0 {
        worker.streaming_others(handle)
    } else {
        crate::cache::HandleSet::default()
    };
    let condition = worker.condition.lock();
    {
        // SAFETY: the condition owns the state through this short transition.
        let state = unsafe { &mut *worker.state.get() };
        if reselect {
            state.file_size = file;
            let capped = if ahead != 0 {
                state.cache.window_owners(handle, &mut sharers);
                ahead.min(crate::cache::pool_share(1 + sharers.len()))
            } else {
                0
            };
            state.cache.select(handle, offset, capped);
            worker
                .speculating
                .store(state.cache.speculates(), Ordering::Relaxed);
        } else {
            state.cache.set_high_water(offset);
        }
    }
    // SAFETY: condition held; caller supplied aligned separate output.
    unsafe { worker.prepare_locked(condition, file, offset, length, copy) }
}
/// # Safety
/// Null or live owner. Native condition is not held on entry.
pub(crate) unsafe fn stop(worker: *mut Worker) {
    // SAFETY: null accepted, otherwise caller retains owner throughout call.
    let Some(worker) = (unsafe { worker.as_ref() }) else {
        return;
    };
    // The fence first: whoever sees the stop also sees the lane fenced.
    worker.fence.set();
    worker.stopped.store(true, Ordering::Release);
    // Synchronize with admission and wake every demand waiter. This does not
    // fence the executor; quiescence requires the separate join.
    let _condition = worker.condition.lock();
    worker.condition.notify();
}
/// # Safety
/// Null or live owner, serialized against new admissions/copies; condition free.
pub(crate) unsafe fn join(worker: *mut Worker) {
    // SAFETY: null accepted, otherwise caller retains owner throughout call.
    let Some(worker) = (unsafe { worker.as_ref() }) else {
        return;
    };
    worker.join();
}
/// Primary operation monitor excludes new demand for the retired handle. Other
/// lane foreground jobs can continue: only the condition guards tagged banks,
/// and only a producer captured for this handle requires an executor fence.
pub(crate) unsafe fn retire_handle(worker: *const Worker, handle: u64) -> c_int {
    // SAFETY: immutable family retains this worker through the complete call.
    let worker = unsafe { &*worker };
    let join = {
        let _condition = worker.condition.lock();
        // SAFETY: bounded tag changes under the condition; no borrow crosses a join.
        unsafe { (*worker.state.get()).cache.retire_handle(handle) }
    };
    if join {
        // No condition held. Matching speculation was suppressed before the
        // fence; unrelated foreground jobs never require this caller's lock.
        worker.join();
    }
    let _condition = worker.condition.lock();
    // SAFETY: completion has released the matching producer's banks; preserve
    // any unrelated foreground reservations and pins, even if now in flight.
    let error = unsafe {
        (*worker.state.get()).cache.retire_handle(handle);
        (*worker.state.get()).error
    };
    worker.condition.notify();
    error
}
/// # Safety
/// Serialized foreground owner, no active copy, condition free. Native executor
/// is not the calling thread; no new admissions until return.
pub(crate) unsafe fn worker_drain_reset(worker: *mut Worker) {
    // SAFETY: live owner; its condition serializes cache against producer.
    let worker = unsafe { &*worker };
    {
        let _condition = worker.condition.lock();
        // SAFETY: bounded state mutation under the condition.
        unsafe { (*worker.state.get()).cache.drain() };
        worker.condition.notify();
    }
    worker.join();
    let _condition = worker.condition.lock();
    // SAFETY: as above, after the producer joined.
    unsafe { (*worker.state.get()).cache.reset() };
    worker.stream_in_flight.store(false, Ordering::Release);
    worker.condition.notify();
}
impl Worker {
    /// Drops the cache's pool with every bank's table, for a lane that
    /// starts on a new queue pair: the pool over its slab starts full.
    ///
    /// # Safety
    /// Live joined owner, no active copy, serialized against new work, condition free.
    pub(crate) unsafe fn forget_pool(&self) {
        let _condition = self.condition.lock();
        // SAFETY: exclusive condition-protected reset; no producer runs.
        unsafe { (*self.state.get()).cache.restart() };
        self.stream_in_flight.store(false, Ordering::Release);
    }
    /// # Safety
    /// Live joined owner, no active copy, serialized against new work, condition free.
    pub(crate) unsafe fn restart(&self) {
        let worker = self;
        let _condition = worker.condition.lock();
        // SAFETY: exclusive condition-protected reset before readmission.
        unsafe {
            let state = &mut *worker.state.get();
            state.cache.restart();
            state.error = 0;
            state.failure = None;
            // A failed direct foreground batch has no worker completion to
            // release control-response ownership. Restart follows the end of
            // the lane's port and precedes the new handshake/watch publication.
            worker.watch.pending_locked(false);
        }
        worker.stream_in_flight.store(false, Ordering::Release);
        // The old port went; the lane of its replacement starts unfenced.
        worker.fence.clear();
        worker.stopped.store(false, Ordering::Release);
        worker.attached.store(true, Ordering::SeqCst);
        worker.condition.notify();
    }
}
#[cfg(test)]
#[path = "worker_tests.rs"]
mod tests;
