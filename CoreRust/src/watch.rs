//! Control-watch source ownership and response/EOF policy. A watch owns a GCD
//! read source on a duplicate of its control descriptor, delivered on its own
//! serial queue at the transport's QoS, and the state that decides what an
//! event means. Its condition is the sole lock on that state; the reader's
//! monitor serializes start, stop and replacement. No Rust state reference
//! spans a libdispatch call that can run a handler.
//!
//! Source rules: creation takes the duplicate only on success, and only the
//! cancel handler closes it, which libdispatch runs after the final event
//! handler returns, so a stale event's descriptor is never recycled under it.
//! A source starts inactive and suspended once; every later suspension is
//! balanced, and stop cancels before it resumes a suspended source, so the
//! released source is never suspended. Handlers load the native owner and
//! hold it through the call; they never run while a Rust borrow of this state
//! is live.
use crate::{
    control::Control,
    dispatch::{self, Handlers, Queue, Source},
    session::{RotorFSSessionFailed, Session},
};
use rustix::net::RecvFlags;
use std::{
    cell::UnsafeCell,
    ffi::{CStr, c_int, c_void},
    mem::MaybeUninit,
    os::fd::BorrowedFd,
    sync::{Arc, Condvar, Mutex, MutexGuard},
};

/// A lock and its wake-ups. The worker's condition protects its cache and the
/// control watch; the metadata channel's protects its watch alone.
pub(crate) struct Condition {
    lock: Mutex<()>,
    changed: Condvar,
}
impl Condition {
    pub(crate) fn new() -> Self {
        Self {
            lock: Mutex::new(()),
            changed: Condvar::new(),
        }
    }
    pub(crate) fn lock(&self) -> MutexGuard<'_, ()> {
        self.lock.lock().expect("condition poisoned")
    }
    /// Releases the lock, waits for a notify and takes it again. Spurious
    /// wakeups return too: callers recheck their predicate.
    pub(crate) fn wait<'a>(&self, guard: MutexGuard<'a, ()>) -> MutexGuard<'a, ()> {
        self.changed.wait(guard).expect("condition poisoned")
    }
    pub(crate) fn notify(&self) {
        self.changed.notify_all();
    }
}

/// What an event on a watched descriptor runs, given that descriptor.
pub(crate) type Readable = Arc<dyn Fn(c_int) + Send + Sync>;
/// Why a watch could not start: static text and a POSIX error.
pub(crate) type Failure = (&'static CStr, c_int);

/// One source's context: what its events run and the duplicate it closes.
struct Event {
    readable: Readable,
    descriptor: c_int,
}
unsafe extern "C" fn event(context: *mut c_void) {
    // SAFETY: the source holds its context until its finalizer.
    let event = unsafe { &*context.cast_const().cast::<Event>() };
    (event.readable)(event.descriptor);
}
unsafe extern "C" fn cancelled(context: *mut c_void) {
    // SAFETY: as above. The cancel handler runs once, after the last event.
    let event = unsafe { &*context.cast_const().cast::<Event>() };
    // SAFETY: the duplicate the source took; nothing else closes it.
    unsafe { libc::close(event.descriptor) };
}

struct State {
    source: Option<Source>,
    descriptor: c_int,
    pending: bool,
    demands: usize,
    demand_generation: u64,
    failure_observed: bool,
}
impl State {
    /// Whether the source is suspended: a control response owns the channel,
    /// or a failure was observed while foreground borrowers drain.
    fn suspended(&self) -> bool {
        self.pending || (self.failure_observed && self.demands != 0)
    }
}
pub(crate) struct Watch {
    pub(crate) condition: Arc<Condition>,
    pub(crate) queue: Queue,
    state: UnsafeCell<State>,
}
impl Watch {
    /// A stopped watch whose sources deliver on a serial queue labeled `label`.
    pub(crate) fn new(condition: Arc<Condition>, label: &CStr) -> Self {
        Self {
            condition,
            queue: Queue::serial(label, Some(dispatch::USER_INITIATED)),
            state: UnsafeCell::new(State {
                source: None,
                descriptor: -1,
                pending: false,
                demands: 0,
                demand_generation: 0,
                failure_observed: false,
            }),
        }
    }
    /// # Safety
    /// The caller holds the owner's monitor or owns it exclusively.
    pub(crate) unsafe fn stop(&self) {
        let _condition = self.condition.lock();
        // SAFETY: the condition excludes every other state access.
        let state = unsafe { &mut *self.state.get() };
        let Some(source) = state.source.take() else {
            return;
        };
        // A pending response means the source is suspended, including a
        // never-activated one: cancel, then balance it before releasing.
        source.cancel();
        if state.suspended() {
            source.resume();
        }
        state.descriptor = -1;
        drop(source);
    }
    /// Replaces any source with one on a duplicate of `control`'s descriptor
    /// whose events run `readable`.
    ///
    /// # Safety
    /// The caller holds the owner's monitor or owns it exclusively.
    pub(crate) unsafe fn start(
        &self,
        control: Option<&Control>,
        readable: Readable,
    ) -> Result<(), Failure> {
        // SAFETY: the caller's serialization of replacement.
        unsafe { self.stop() };
        // The reader borrows its owned control directly; absence differs from fd zero.
        let Some(control) = control else {
            return Err((
                c"there is no share control channel to watch",
                libc::ECANCELED,
            ));
        };
        let descriptor = control
            .duplicate()
            .map_err(|error| (c"could not watch the share control channel", error))?;
        let handlers = Handlers {
            context: Arc::new(Event {
                readable,
                descriptor,
            }),
            event,
            cancel: cancelled,
        };
        let Some(source) = Source::read(descriptor, &self.queue, handlers) else {
            // SAFETY: no source took the duplicate; close it exactly once.
            unsafe { libc::close(descriptor) };
            return Err((c"could not watch the share control channel", libc::EIO));
        };
        let _condition = self.condition.lock();
        // SAFETY: the monitor excludes other start/stop, the condition the
        // worker's pending updates. Activation follows publication.
        let state = unsafe { &mut *self.state.get() };
        state.descriptor = descriptor;
        state.failure_observed = false;
        let pending = state.pending;
        let source = state.source.insert(source);
        if !pending {
            source.resume();
        }
        Ok(())
    }
    /// # Safety
    /// The caller holds this watch's condition.
    pub(crate) unsafe fn pending_locked(&self, pending: bool) {
        // SAFETY: the caller's condition owns both suspension reasons.
        let state = unsafe { &mut *self.state.get() };
        if state.pending == pending {
            return;
        }
        let before = state.suspended();
        state.pending = pending;
        state.balance(before);
    }
    pub(crate) fn pending(&self, pending: bool) {
        let _condition = self.condition.lock();
        // SAFETY: the condition is held.
        unsafe { self.pending_locked(pending) };
    }
    pub(crate) fn has_demands(&self) -> bool {
        let _condition = self.condition.lock();
        // SAFETY: the condition protects the count.
        unsafe { (*self.state.get()).demands != 0 }
    }
    pub(crate) unsafe fn acquire_demand(&self) -> u64 {
        let _condition = self.condition.lock();
        // SAFETY: the condition protects the token and count; the family
        // retains this watch until normal release or proven final failed
        // retirement.
        let state = unsafe { &mut *self.state.get() };
        let before = state.suspended();
        state.demands += 1;
        state.balance(before);
        state.demand_generation
    }
    pub(crate) unsafe fn release_demand(&self, generation: u64) -> Option<bool> {
        let _condition = self.condition.lock();
        // SAFETY: the condition serializes balanced releases. A callback-held
        // old family cannot release a lease or affect failure in a replacement.
        let state = unsafe { &mut *self.state.get() };
        if state.demand_generation != generation {
            return None;
        }
        let before = state.suspended();
        state.demands = state.demands.checked_sub(1).expect("demand lease");
        state.balance(before);
        Some(state.demands == 0)
    }
    /// All actual foreground borrowers have returned and failed admission is
    /// closed. The reader monitor excludes metadata/watch operations. Callback
    /// ARC leases may survive, but their tokens must never affect a new binding.
    pub(crate) unsafe fn retire_demands(&self) {
        let _condition = self.condition.lock();
        // SAFETY: the caller proves quiescence; the condition balances any
        // failure suspension before terminal stop, leaving pending responses.
        let state = unsafe { &mut *self.state.get() };
        let before = state.suspended();
        state.demands = 0;
        state.demand_generation = state.demand_generation.wrapping_add(1);
        state.balance(before);
    }
    /// Reader monitor held. No resource can retire while a family demand lease
    /// exists; suspend a failed source until the final borrower releases it.
    pub(crate) unsafe fn defer_if_demand(&self) -> bool {
        let _condition = self.condition.lock();
        // SAFETY: the condition owns the state. The reader monitor excludes
        // final family release until the caller publishes its deferred failure.
        let state = unsafe { &mut *self.state.get() };
        if state.demands == 0 {
            return false;
        }
        let before = state.pending || state.failure_observed;
        state.failure_observed = true;
        state.balance(before);
        true
    }
    /// Metadata-only source: the caller owns its transaction monitor. Publish
    /// only atomics here; primary cleanup runs after that monitor is released.
    pub(crate) unsafe fn readable_deferred(&self, session: &Session, watched: c_int) -> bool {
        let _condition = self.condition.lock();
        // SAFETY: the metadata monitor and this condition protect source identity.
        let state = unsafe { &mut *self.state.get() };
        // SAFETY: a live session's atomic flag.
        if unsafe { RotorFSSessionFailed(session) } || state.descriptor != watched || state.pending
        {
            return false;
        }
        // SAFETY: the state still names `watched` under the condition, so its
        // source is live, and only its cancel handler closes it.
        let peeked = unsafe { peek(watched) };
        if matches!(peeked, Err(libc::EINTR | libc::EAGAIN)) {
            return false;
        }
        session.defer_failure(peeked.is_ok_and(|count| count > 0));
        let before = state.suspended();
        state.pending = true;
        state.balance(before);
        true
    }
    /// An event on the control duplicate `watched`.
    ///
    /// # Safety
    /// The event's handler holds the native owner, and so the reader and this
    /// watch, through return; its source keeps `watched` open.
    pub(crate) unsafe fn readable(&self, session: &Session, watched: c_int) {
        let _monitor = session.monitor();
        // SAFETY: a live session; the monitor serializes descriptor changes.
        // The event's own duplicate stays open through return, so it cannot
        // be recycled to a replacement watch even after cancellation/rebind.
        if unsafe { RotorFSSessionFailed(session) || (*self.state.get()).descriptor != watched } {
            return;
        }
        let (peeked, defer) = {
            let _condition = self.condition.lock();
            // SAFETY: response ownership is read under its own condition.
            let state = unsafe { &*self.state.get() };
            if state.pending {
                return;
            }
            // No receive bytes are consumed, and pending cannot change during
            // the peek. Family release takes the reader monitor before
            // balancing leases, so the decision holds until failure is published.
            // SAFETY: the event's source keeps `watched` open (the
            // caller's contract).
            let peeked = unsafe { peek(watched) };
            (peeked, state.demands != 0)
        };
        if matches!(peeked, Err(libc::EINTR | libc::EAGAIN)) {
            return;
        }
        let unsolicited = peeked.is_ok_and(|count| count > 0);
        if defer {
            // Reader monitor held. Publication changes atomic flags only; the
            // family retains every borrower until its final release can retire.
            // It fences the lane at once, as fail_locked does below: the
            // worker starts no stream and nothing posts on a lane whose
            // control ended, while its cleanup waits for the leases. A
            // foreground operation holds the monitor for its whole run, so
            // until it returns, the lane's waits find the end themselves.
            session.defer_failure(unsolicited);
            let _condition = self.condition.lock();
            // SAFETY: stop repeated EOF events while existing borrowers drain.
            // The watch stayed live until this fault, unlike a whole-demand
            // suspension.
            let state = unsafe { &mut *self.state.get() };
            let before = state.suspended();
            state.failure_observed = true;
            state.balance(before);
            return;
        }
        // The condition is released before failure can join/drain a worker.
        // Unsolicited bytes are terminal; EOF/socket error remain broker-
        // classified transport loss. The monitor protects single publication.
        session.fail_locked(unsolicited);
    }
}
impl State {
    /// Suspends or resumes the source when `before`, the suspension before a
    /// transition, differs from now. The caller holds the condition.
    fn balance(&mut self, before: bool) {
        let after = self.suspended();
        if let Some(source) = &self.source
            && before != after
        {
            if after {
                source.suspend();
            } else {
                source.resume();
            }
        }
    }
}
impl Drop for Watch {
    fn drop(&mut self) {
        // SAFETY: exclusive ownership; stop balances and cancels any source.
        unsafe { self.stop() };
    }
}
/// One byte peeked without waiting or consuming: the count recv answered, or
/// its errno.
///
/// # Safety
/// `descriptor` is open throughout the call.
unsafe fn peek(descriptor: c_int) -> Result<usize, c_int> {
    // SAFETY: the caller's open descriptor.
    let descriptor = unsafe { BorrowedFd::borrow_raw(descriptor) };
    let mut byte = [MaybeUninit::<u8>::uninit()];
    rustix::net::recv(descriptor, &mut byte, RecvFlags::PEEK | RecvFlags::DONTWAIT)
        .map(|(_, count)| count)
        .map_err(|error| error.raw_os_error())
}
#[cfg(test)]
#[path = "watch_tests.rs"]
mod tests;
