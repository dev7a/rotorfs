//! Client session failure, resume and verifier epochs. The session's monitor,
//! a plain mutex that one thread holds at a time and never enters twice,
//! serializes whole transitions of its reader. Scalar atomics allow unlocked
//! status readers; no mutable Rust state reference spans a wait or a callback.
//!
//! The resume poll runs on the reader's own queue and asks the broker itself.
//! A credential it is granted goes to the volume that coordinates the
//! reader's resumes, or rebinds here when no volume does. The poll's broker
//! round trip, the resume outcome report and their telemetry run outside the
//! monitor. Inside it run the control transactions it serializes; the
//! terminal report, which must reach the broker before cleanup shuts the
//! relay; during a mount's admission and attachment and a resume's rebind,
//! the broker credential request for each read lane and for the metadata
//! sibling and the handshake over each channel they grant; and the native
//! route, endpoint, lane and telemetry callbacks (RotorFSReaderNativeIO). Each
//! is bounded and none calls back into this reader: a broker exchange is one
//! request and answer over a local socket with ten-second timeouts, a
//! handshake talks only to the share server, and a lane's creation or release
//! takes only that lane's monitor, last in the lock order
//! (metadata_control.rs).
use crate::{
    broker::Grant,
    fence::Fence,
    protocol,
    reader::{Failure, Reader},
};
use std::{
    cell::Cell,
    ffi::c_int,
    os::fd::IntoRawFd,
    ptr,
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
};
const EPOCH_STEP: u64 = 1 << 48;
const WIRE_MASK: u64 = EPOCH_STEP - 1;
/// How often a failed session asks the broker for a credential. Each poll
/// is one connect to a Unix socket that answers a rejection until a person
/// presses Reconnect, so it costs nothing to keep asking, and two seconds
/// is short enough that the press feels like the cause of the resume.
const RESUME_POLL_SECONDS: f64 = 2.0;

/// The reader's operation monitor. One thread holds it at a time, for a whole
/// operation, and never enters it again while it holds it: a second entry is
/// a bug, which stops the process instead of deadlocking it. Code that runs
/// under it is named `_locked` and asserts the hold in debug builds.
pub(crate) struct Monitor {
    lock: Mutex<()>,
    /// The holding thread, zero for none. Only its holder writes it.
    holder: AtomicUsize,
}
/// A hold on the monitor, released on drop.
pub(crate) struct Held<'a> {
    monitor: &'a Monitor,
    _guard: MutexGuard<'a, ()>,
}
impl Drop for Held<'_> {
    fn drop(&mut self) {
        // Cleared before the guard field releases the lock.
        self.monitor.holder.store(0, Ordering::Relaxed);
    }
}
fn thread() -> usize {
    // SAFETY: a query of the calling thread; its pthread is never null.
    unsafe { libc::pthread_self() as usize }
}
impl Monitor {
    pub(crate) fn new() -> Self {
        Self {
            lock: Mutex::new(()),
            holder: AtomicUsize::new(0),
        }
    }
    /// Waits for and takes the monitor. This thread's own earlier store is the
    /// only way the holder can name it, so the check needs no ordering.
    pub(crate) fn enter(&self) -> Held<'_> {
        let me = thread();
        assert_ne!(
            self.holder.load(Ordering::Relaxed),
            me,
            "the reader monitor is not re-entrant"
        );
        let guard = self.lock.lock().expect("reader monitor poisoned");
        self.holder.store(me, Ordering::Relaxed);
        Held {
            monitor: self,
            _guard: guard,
        }
    }
    pub(crate) fn held(&self) -> bool {
        self.holder.load(Ordering::Relaxed) == thread()
    }
}

#[derive(Clone, Copy)]
struct Facts {
    primary: bool,
    /// The stream executor still serves the failed session: cleanup has not
    /// taken its transport back.
    attached: bool,
    case_format: bool,
}
pub struct Session {
    reader: Cell<*mut Reader>,
    monitor: Monitor,
    requested_write: bool,
    /// The lane's fence, which its worker holds: a failed session's lane
    /// never posts again, even while its failure waits for demand leases.
    /// A fence the link watcher set marks the lane lost, which makes its
    /// failure transport loss (lost()).
    fence: Arc<Fence>,
    failed: AtomicBool,
    deferred_failure: AtomicBool,
    lost: AtomicBool,
    generation: AtomicU64,
    epoch: AtomicU64,
    stopped: AtomicBool,
    validating: AtomicBool,
}
impl Session {
    /// A session of the lane whose worker holds `fence`.
    pub(crate) fn new(requested_write: bool, fence: Arc<Fence>) -> Self {
        Self {
            reader: Cell::new(ptr::null_mut()),
            monitor: Monitor::new(),
            requested_write,
            fence,
            failed: AtomicBool::new(false),
            deferred_failure: AtomicBool::new(false),
            lost: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            epoch: AtomicU64::new(0),
            stopped: AtomicBool::new(false),
            validating: AtomicBool::new(false),
        }
    }
    pub(crate) fn bind(&self, reader: *mut Reader) {
        self.reader.set(reader);
    }
    fn reader(&self) -> &Reader {
        // SAFETY: the reader binds this back-reference before publication,
        // owns the session and outlives every call into it.
        unsafe { &*self.reader.get() }
    }
    /// Enters this reader's monitor.
    pub(crate) fn monitor(&self) -> Held<'_> {
        self.monitor.enter()
    }
    /// Whether this thread holds the monitor.
    pub(crate) fn held(&self) -> bool {
        self.monitor.held()
    }
    fn assert_held(&self) {
        debug_assert!(self.held(), "the caller holds the reader monitor");
    }
    pub(crate) fn failed(&self) -> bool {
        self.failed.load(Ordering::Relaxed)
    }
    pub(crate) fn generation(&self) -> u64 {
        self.generation.load(Ordering::Relaxed)
    }
    /// Publishes the server's `generation` under the current epoch. The
    /// monitor serializes publication with rebind.
    pub(crate) fn record_generation(&self, generation: u64) {
        let epoch = self.epoch.load(Ordering::Relaxed);
        self.generation
            .store(epoch | (generation & WIRE_MASK), Ordering::Relaxed);
    }
    /// The wire form of a verifier, or ESTALE for one from before a resume.
    pub(crate) fn wire_generation(&self, generation: u64) -> Result<u64, c_int> {
        let epoch = self.epoch.load(Ordering::Relaxed);
        if generation != 0 && generation < epoch {
            return Err(libc::ESTALE);
        }
        Ok(if generation == 0 {
            0
        } else {
            generation - epoch
        })
    }
    pub(crate) fn mark_transport_lost(&self) {
        self.lost.store(true, Ordering::SeqCst);
    }
    /// Whether this lane lost its transport: a failure published as loss,
    /// or a fence that marks the lane lost.
    fn lost(&self) -> bool {
        self.lost.load(Ordering::SeqCst) || self.fence.lost()
    }
    /// A data or metadata monitor pins the binding; publish only atomics without
    /// retiring demand borrowers or acquiring another connection's monitor.
    /// The lane is fenced at once: the worker admits no stream and nothing
    /// posts while the failure waits for its cleanup.
    pub(crate) fn defer_failure(&self, report: bool) {
        self.fence.set();
        // Separate connection monitors can publish concurrently. Cleanup is
        // latched before failed; cause selection is not a first-writer promise.
        // terminal_locked() preserves transport-loss precedence across the family.
        if !self.failed.load(Ordering::SeqCst) {
            self.lost.store(!report, Ordering::SeqCst);
            self.deferred_failure.store(true, Ordering::SeqCst);
            self.failed.store(true, Ordering::SeqCst);
        }
    }
    fn family(&self) -> crate::reader::Family {
        // SAFETY: a short membership mutex protects the retained snapshot.
        unsafe { self.reader().family() }
    }
    fn facts(&self) -> Facts {
        let reader = self.reader();
        // SAFETY: the monitor excludes configuration changes during this copy.
        let state = unsafe { &*reader.metadata.get() };
        Facts {
            primary: state.lane == 0,
            case_format: state.case.load(Ordering::Relaxed) != 0,
            attached: reader.worker().attached(),
        }
    }
    fn waiting(&self, facts: Facts) -> bool {
        facts.primary
            && !self.stopped.load(Ordering::Relaxed)
            && self.failed.load(Ordering::Relaxed)
    }
    /// Queues one resume poll on the reader's resume queue. The poll loads
    /// the native owner weakly and holds it through the poll; once the owner's
    /// dealloc has begun it does nothing.
    fn schedule_locked(&self) {
        let facts = self.facts();
        if facts.primary && !self.stopped.load(Ordering::Relaxed) {
            let reader = self.reader();
            let owner = Arc::clone(&reader.owner);
            let session = SessionRef(ptr::from_ref(self));
            reader.resume.call_after(RESUME_POLL_SECONDS, move || {
                if let Some(_owner) = owner.load() {
                    // SAFETY: the held owner keeps the reader, and so this
                    // session, alive through the poll.
                    unsafe { session.get() }.poll();
                }
            });
        }
    }
    /// Fails the session: fences the lane, reports a terminal end of a
    /// primary's session to the broker when `report`, retires the transport
    /// and starts polling.
    pub(crate) fn fail_locked(&self, report: bool) {
        self.assert_held();
        self.fence.set();
        let reader = self.reader();
        // A live family lease retains every foreground borrower, including
        // auxiliary DMA that can overlap a primary metadata transaction. Its
        // final release retries terminal failure only after balancing all
        // demand leases.
        // SAFETY: the monitor is held.
        if unsafe { reader.watch().defer_if_demand() } {
            self.defer_failure(report);
            return;
        }
        let deferred = self.deferred_failure.swap(false, Ordering::SeqCst);
        if self.failed.load(Ordering::Relaxed) && !deferred {
            return;
        }
        self.lost.store(!report, Ordering::SeqCst);
        self.failed.store(true, Ordering::SeqCst);
        let primary = self.facts().primary;
        if primary && report {
            reader.report_terminal();
        }
        // SAFETY: no mutable Rust state reference spans worker teardown.
        unsafe { reader.cleanup() };
        if primary {
            self.schedule_locked();
        }
    }
    /// Fails the session for a transport fault, reporting it as terminal
    /// unless this lane or any other lost its transport, a fenced lane whose
    /// link went down or whose control ended included.
    pub(crate) fn terminal_locked(&self) {
        self.assert_held();
        let family = self.family();
        // SAFETY: a projection of the held reader's own control.
        let mut lost = self.lost() || unsafe { self.reader().transport_failed() };
        for child in family.children.iter() {
            // SAFETY: the snapshot retains the native child and its Rust reader.
            lost |= unsafe { &*child.reader }.session().lost();
        }
        self.fail_locked(!lost);
    }
    /// The failure a lane's stream published, as its session reports it.
    fn stream_failure(reader: &Reader) -> Option<Failure> {
        reader
            .worker()
            .failure()
            .map(|(message, code)| Failure::new(message, code))
    }
    /// Metadata monitor pins the current family binding. Only atomic session
    /// state and condition-protected failure snapshots are read; no control
    /// alias or mutable transport record is borrowed across another lane's
    /// operation.
    pub(crate) fn ensure_metadata(&self, operation: u32) -> Result<(), Failure> {
        let family = self.family();
        for index in 0..=family.children.len() {
            // SAFETY: retained reader and immutable membership snapshot.
            let lane = unsafe { &*family.reader(index) };
            let child = lane.session();
            let validating = index == 0
                && self.validating.load(Ordering::Relaxed)
                && operation as u64 == protocol::TLShareOperationStatFS as u64;
            let failure = Self::stream_failure(lane);
            if failure.is_some() || (child.failed.load(Ordering::SeqCst) && !validating) {
                self.defer_failure(true);
                return Err(failure.unwrap_or(UNAVAILABLE));
            }
        }
        // SAFETY: the metadata monitor pins this channel and its control.
        if unsafe { self.reader().metadata_control.control() }.is_none() {
            self.defer_failure(true);
            return Err(Failure::new(c"metadata channel is unavailable", libc::EIO));
        }
        Ok(())
    }
    /// Whether every lane can serve `operation`; a lane that cannot fails the
    /// whole family terminally.
    pub(crate) fn ensure_locked(&self, operation: u32) -> Result<(), Failure> {
        let result = self.check_locked(operation);
        if result.is_err() {
            self.terminal_locked();
        }
        result
    }
    /// Whether every lane can serve `operation`, failing nothing: a caller
    /// that holds lane monitors releases them before it fails the family,
    /// whose cleanup takes each of them.
    pub(crate) fn check_locked(&self, operation: u32) -> Result<(), Failure> {
        self.assert_held();
        let family = self.family();
        for index in 0..=family.children.len() {
            // SAFETY: the primary is held by the caller, each child by the
            // snapshot; the primary monitor excludes replacement of every lane.
            let lane = unsafe { &*family.reader(index) };
            let child = lane.session();
            let failure = Self::stream_failure(lane);
            // SAFETY: the snapshot retains this reader through the observation.
            let control = unsafe { lane.has_control() };
            let validating = index == 0
                && self.validating.load(Ordering::Relaxed)
                && operation as u64 == protocol::TLShareOperationStatFS as u64;
            if failure.is_some() || (child.failed.load(Ordering::SeqCst) && !validating) || !control
            {
                return Err(failure.unwrap_or(UNAVAILABLE));
            }
        }
        Ok(())
    }
    fn poll(&self) {
        {
            let _held = self.monitor();
            if !self.waiting(self.facts()) {
                return;
            }
        }
        let reader = self.reader();
        let Some(broker) = reader.broker.as_ref() else {
            return;
        };
        // No monitor spans the broker round trip.
        match broker.credential(None, if self.requested_write { 2 } else { 1 }) {
            Ok(grant) => reader.coordinate(grant),
            Err(_) => {
                let _held = self.monitor();
                self.schedule_locked();
            }
        }
    }
    /// Rebinds the failed session onto `grant`, answers the broker with what
    /// became of it, and goes back to polling when it did not take.
    pub(crate) fn attempt(&self, grant: Grant) {
        let result = {
            let _held = self.monitor();
            self.rebind_locked(grant)
        };
        let outcome = match result {
            Ok(()) => crate::broker::TLConnectionBrokerResumeOutcomeResumed as u64,
            Err(failure) if failure.code == libc::EPERM => {
                crate::broker::TLConnectionBrokerResumeOutcomeIdentityMismatch as u64
            }
            Err(failure) if failure.code == libc::EROFS => {
                crate::broker::TLConnectionBrokerResumeOutcomeReadOnlyDowngrade as u64
            }
            Err(_) => crate::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64,
        };
        let reader = self.reader();
        reader.report_outcome(outcome as u32);
        match result {
            Ok(()) => reader.event_resumed(),
            Err(failure) => reader.event(c"share_session_resume_failed", failure),
        }
        if result.is_err() {
            let _held = self.monitor();
            self.schedule_locked();
        }
    }
    fn rebind_locked(&self, grant: Grant) -> Result<(), Failure> {
        self.assert_held();
        let reader = self.reader();
        // Wait complete metadata transactions before resetting any shared
        // binding, ledger or configuration state.
        let _metadata = reader.metadata_control.monitor();
        let facts = self.facts();
        if !self.waiting(facts) {
            return Err(Failure::new(
                c"the share session is not waiting to resume",
                libc::EINVAL,
            ));
        }
        let credential = &*grant.value;
        if !reader.names_share(credential) {
            return Err(Failure::new(
                c"the credential names a different share",
                libc::EPERM,
            ));
        }
        if facts.attached {
            return Err(Failure::new(
                c"the failed share session is still running",
                libc::EBUSY,
            ));
        }
        let lanes = credential.lane_count as usize;
        if lanes >= protocol::TLShareMaximumReadLanes as usize || (lanes != 0 && credential.tcp) {
            return Err(Failure::new(
                c"invalid resumed read lane assembly",
                libc::EPROTO,
            ));
        }
        let state = reader.metadata.get();
        // SAFETY: the stable reader allocation; an atomic grant observation.
        let writable = unsafe { (*state).writable.load(Ordering::Relaxed) };
        let name = reader.share_name();
        reader.select(credential);
        // The failed session's workers are joined and the monitor excludes
        // foreground work: no count is in flight.
        reader.telemetry.reopen();
        // SAFETY: the prior worker joined; reset the worker and its published
        // failure, and attach its executor, before admitting any replacement
        // operation.
        unsafe { reader.restart() };
        // SAFETY: the previous worker joined, under the same monitor; no
        // borrow spans I/O.
        unsafe {
            (*state).lanes = lanes as u32 + 1;
            (*state).session_id.fill(0);
            (*state).session_secret.fill(0);
        }
        let previous_generation = self.generation.load(Ordering::Relaxed);
        let previous_epoch = self.epoch.fetch_add(EPOCH_STEP, Ordering::Relaxed);
        let input = reader.input(self.requested_write, credential.tcp);
        let lanes: Vec<Vec<u8>> = credential.lanes().map(<[u8]>::to_vec).collect();
        let metadata = credential.metadata().to_vec();
        let descriptor = grant.control.map_or(-1, IntoRawFd::into_raw_fd);
        // SAFETY: the monitor is held; the handshake consumes the descriptor.
        let mut result = unsafe { reader.connect_locked(descriptor, &input) };
        if result.is_ok() && reader.share_name() != name {
            result = Err(Failure::new(
                c"the resumed session serves a different share",
                libc::EPERM,
            ));
        } else {
            if result.is_ok() {
                // SAFETY: the same monitor; the native children and their
                // credentials stay owned through admission.
                result = unsafe { reader.admit_locked(&lanes) };
            }
            if result.is_ok() {
                // SAFETY: the same monitor, after every data lane.
                result = unsafe { reader.attach_metadata_locked(&metadata) };
            }
            if result.is_ok() && self.facts().case_format {
                self.validating.store(true, Ordering::Relaxed);
                let input = crate::reader::metadata::Input::new(
                    crate::protocol::Request {
                        operation: protocol::TLShareOperationStatFS,
                        ..Default::default()
                    },
                    &[],
                    &[],
                );
                // SAFETY: the monitor is held; ensure observes validating
                // before the direct metadata request, preserving resume ordering.
                let checked = unsafe { crate::reader::metadata::execute(self.reader.get(), input) };
                result = if checked.success {
                    Ok(())
                } else {
                    Err(checked.error.unwrap_or(UNAVAILABLE))
                };
                self.validating.store(false, Ordering::Relaxed);
            }
        }
        if let Err(failure) = result {
            // SAFETY: mutable state references never span cleanup.
            unsafe {
                reader.cleanup();
                (*state).writable.store(writable, Ordering::Relaxed);
            }
            reader.set_share_name(&name);
            self.epoch.store(previous_epoch, Ordering::Relaxed);
            self.generation
                .store(previous_generation, Ordering::Relaxed);
            return Err(failure);
        }
        self.lost.store(false, Ordering::SeqCst);
        self.deferred_failure.store(false, Ordering::SeqCst);
        self.failed.store(false, Ordering::SeqCst);
        Ok(())
    }
    /// Stops the session for good: no further poll, then cleanup and the
    /// performance page's close.
    pub(crate) fn invalidate(&self) {
        let _held = self.monitor();
        self.stopped.store(true, Ordering::Relaxed);
        self.deferred_failure.store(false, Ordering::SeqCst);
        let reader = self.reader();
        // SAFETY: the native owner is live; stop publication completed before
        // teardown. Cleanup joins every worker before the page closes.
        unsafe { reader.cleanup() };
        reader.telemetry.close();
    }
}
/// The failure a session reports when a lane cannot serve.
const UNAVAILABLE: Failure = Failure::new(c"share session is not available", libc::EIO);

/// A session the resume poll reaches once it holds the native owner.
struct SessionRef(*const Session);
// SAFETY: the poll dereferences it only while holding the owner, which keeps
// the session alive; the session's own synchronization covers the poll.
unsafe impl Send for SessionRef {}
impl SessionRef {
    /// # Safety
    /// The caller holds the native owner.
    unsafe fn get(&self) -> &Session {
        // SAFETY: the caller's held owner keeps the session alive.
        unsafe { &*self.0 }
    }
}
/// # Safety
/// `session` is null before native initialization completes, else live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSessionFailed(session: *const Session) -> bool {
    // SAFETY: the caller's contract; atomic reads run alongside transitions.
    unsafe { session.as_ref() }.is_some_and(Session::failed)
}
/// The session's generation, read atomically: zero before native
/// initialization completes. Only the reader session tests call it, through
/// their own declaration.
///
/// # Safety
/// As for RotorFSSessionFailed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSessionGeneration(session: *const Session) -> u64 {
    // SAFETY: the caller's contract; the composed value is one atomic word.
    unsafe { session.as_ref() }.map_or(0, Session::generation)
}
/// Rebinds a failed primary onto `credential` and `descriptor`, which the
/// call consumes, outside the poll and any volume: no outcome is reported and
/// no poll follows a refusal. No product code calls it: only the volume
/// concurrency suite's fixture (Tests/RotorFSVolumeConcurrencyFixture.swift)
/// rebinds this way; it is a test-only export.
///
/// # Safety
/// `session` is live and its native owner retained through the call;
/// `credential` is readable; `failure` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSessionRebind(
    session: *const Session,
    credential: *const crate::broker::Credential,
    descriptor: c_int,
    failure: *mut crate::reader::NativeFailure,
) -> bool {
    let grant = Grant {
        // SAFETY: the caller's readable credential, a plain record.
        value: Box::new(unsafe { ptr::read(credential) }),
        // SAFETY: the caller transfers a nonnegative descriptor; a negative
        // one names none.
        control: (descriptor >= 0)
            .then(|| unsafe { std::os::fd::FromRawFd::from_raw_fd(descriptor) }),
    };
    // SAFETY: the caller's contract.
    let session = unsafe { &*session };
    let _held = session.monitor();
    // SAFETY: the caller's output.
    unsafe { crate::reader::export(session.rebind_locked(grant), failure) }
}
#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
