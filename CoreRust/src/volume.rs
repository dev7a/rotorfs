//! FSKit volume coordination. One std mutex and condition protect the volume's
//! state, its namespace and its files' records; no mutable state reference
//! survives a wait, user callback or executor turn. The serial executor and the
//! foreground read workers are libdispatch's, at the read lanes' QoS class,
//! and so is the flusher job that sends a batch beside the executor for a
//! session with write lanes (volume_backend.rs, `launch`).
//! Errors are plain values: native builds the NSError from one when it replies.
#[path = "volume_backend.rs"]
mod backend;
#[path = "volume_changes.rs"]
mod changes;
#[path = "volume_reads.rs"]
mod reads;
#[path = "volume_views.rs"]
mod views;
#[path = "volume_writes.rs"]
mod writes;
use crate::{
    dispatch::{self, Handlers, Source, USER_INITIATED},
    file_state::Object,
    namespace::{Facts, FileRef},
    native, protocol,
    write_profile::Wait,
};
#[cfg(test)]
pub(crate) use backend::{CORE_LAYOUT as BACKEND_LAYOUT, NAMES_LAYOUT};
#[cfg(test)]
pub(crate) use reads::CORE_LAYOUT as READS_LAYOUT;
use std::{
    cell::UnsafeCell,
    collections::{BTreeMap, BTreeSet},
    ffi::{CStr, c_char, c_int, c_void},
    os::fd::{AsRawFd, IntoRawFd, OwnedFd},
    ptr,
    sync::{
        Arc, Condvar, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
// The volume's admission bounds: the operations it runs at once, and the
// requests and bytes it buffers for writes, which it flushes while the bytes
// not yet sending reach the threshold. The threshold is the largest batch and
// half the buffer, so one batch fills while the one before it is sent.
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSVolumeOperationLimit: c_int = 128;
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSVolumeWriteRequestLimit: c_int = 4096;
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSVolumeWriteMemoryLimit: c_int = 2 * RotorFSVolumeFlushThreshold;
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSVolumeFlushThreshold: c_int = protocol::TLShareMaximumCoalescedWriteBytes;
header_constants! {
    RotorFSVolumeAdmissionSeconds: c_int = 60;
    // How long a session over more than one link that failed waits to
    // learn whether one of its links went down, in the module's hold and
    // in the Agent's choice of the interruption's cause (session.rs).
    RotorFSLaneLossSettleMilliseconds: c_int = 1000;
    RotorFSVolumeCacheNone: c_int = 0;
    RotorFSVolumeCacheRead: c_int = 1;
    RotorFSVolumeCacheWrite: c_int = 2;
    // What a kernel cache call does to an item: revoke a file the share lost,
    // or invalidate a directory's names because the share's change journal
    // named the directory (Changed), named a subtree that covers it, a name
    // at which a directory moved away, went away or was replaced (Subtree),
    // or reset (Reset), because the share keeps no journal and the
    // directory's latest miss is old enough (Due), because a top-level
    // directory's name resolves again after its purge waited for it
    // (TopLevel), or because no lookup missed in the directory for ten
    // minutes, after which it is disarmed (Expired).
    RotorFSVolumeMissingItemRevoke: c_int = 0;
    RotorFSVolumeDirectoryChanged: c_int = 1;
    RotorFSVolumeDirectoryReset: c_int = 2;
    RotorFSVolumeDirectoryDue: c_int = 3;
    RotorFSVolumeDirectoryTopLevel: c_int = 4;
    RotorFSVolumeDirectorySubtree: c_int = 5;
    RotorFSVolumeDirectoryExpired: c_int = 6;
    // The key of the user's folder-updates switch in the App Group's suite
    // (RotorFSFolderUpdatesPreference in Service/RotorFSServiceProtocol.swift),
    // which the extension's followChanges reads.
    RotorFSVolumeFolderUpdatesKey: &str = "folderUpdates";
    // The key of the user's removals switch in the App Group's suite
    // (RotorFSRemovalsPreference in Service/RotorFSServiceProtocol.swift),
    // which the extension's followRemovals reads: on, the volume polls the
    // share's change journal while it runs and has the kernel forget the
    // items the share took away.
    RotorFSVolumeRemovalsKey: &str = "removals";
    // The key of the user's "Use an extra processor core for small reads"
    // switch in the App Group's suite (RotorFSSmallReadsPreference in
    // Service/RotorFSServiceProtocol.swift), which the extension's smallReads
    // reads: on, a read drain spins briefly for the next read.
    RotorFSVolumeSmallReadsKey: &str = "smallReads";
    // The first macOS whose directory invalidation also drops the names a
    // lookup missed (macOS 27.2 drops them; 27.0 keeps them). Below it the
    // switch is off, and followChanges answers false.
    RotorFSVolumeFolderUpdatesMinimumMajor: c_int = 27;
    RotorFSVolumeFolderUpdatesMinimumMinor: c_int = 2;
    // Why an operation failed: native builds the reply's NSError, in the
    // POSIX domain, with no description for None, the static text for Text,
    // and "share <text> failed: <strerror(code)>" for Operation, whose text
    // names the operation.
    RotorFSVolumeWordsNone: c_int = 0;
    RotorFSVolumeWordsText: c_int = 1;
    RotorFSVolumeWordsOperation: c_int = 2;
    // The reads an operation waits behind; separate from admission fences
    // for buffered writes.
    RotorFSVolumeReadBarrierNone: c_int = 0;
    RotorFSVolumeReadBarrierFiles: c_int = 1;
    RotorFSVolumeReadBarrierAll: c_int = 2;
}
/// How long a buffered write waits before the volume flushes it.
#[allow(non_upper_case_globals)]
const RotorFSVolumeFlushDelayNS: c_int = 4000000;
// A file record's revocation: none, a cache revoke pending, or complete.
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSFileRevocationNone: c_int = 0;
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSFileRevocationPending: c_int = 1;
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSFileRevocationComplete: c_int = 2;

type JobFn = unsafe extern "C" fn(*mut c_void);
type Emit = unsafe extern "C" fn(*mut c_void, *mut c_void);
/// The volume's condition held: the proof every state access is made under.
type Held<'a> = MutexGuard<'a, ()>;

/// The read barrier an operation waits behind: none, its files' reads, or
/// every read, which an unknown scope also takes.
fn barrier_scope(scope: u32) -> u32 {
    const NONE: u64 = RotorFSVolumeReadBarrierNone as u64;
    const FILES: u64 = RotorFSVolumeReadBarrierFiles as u64;
    match scope as u64 {
        NONE | FILES => scope,
        _ => RotorFSVolumeReadBarrierAll as u32,
    }
}
/// Why an operation is refused admission: the volume is stopping (ENXIO),
/// or `operations` already fill it or a handover is `holding` it (EAGAIN,
/// which a caller waits out); zero admits it.
fn admission(stopping: bool, operations: u64, holding: bool) -> c_int {
    if stopping {
        libc::ENXIO
    } else if operations >= RotorFSVolumeOperationLimit as u64 || holding {
        libc::EAGAIN
    } else {
        0
    }
}
/// Whether a write of `length` bytes at `offset` can be buffered at all: a
/// range inside the file offsets and no larger than the buffer.
fn write_range_valid(offset: i64, length: usize) -> bool {
    offset >= 0
        && length as u64 <= i64::MAX as u64 - offset as u64
        && length as u64 <= RotorFSVolumeWriteMemoryLimit as u64
}
/// Whether a write of `length` bytes waits for the buffer, which holds
/// `count` writes of `bytes` in all, to drain: an empty write never waits.
fn buffer_full(count: usize, bytes: u64, length: usize) -> bool {
    length != 0
        && (count as u64 >= RotorFSVolumeWriteRequestLimit as u64
            || length as u64 > (RotorFSVolumeWriteMemoryLimit as u64).saturating_sub(bytes))
}
/// Whether a write of `length` bytes at `offset` must wait for the reads of
/// its file admitted and not yet answered, which cover `reads`, while the
/// file shows `visible` bytes: one overlaps it, or it would make the file
/// longer under them. A read's reply carries its bytes and the file's size,
/// so a write that overlaps it or grows the file waits for it; any other
/// write changes neither, whenever a flush sends it. An empty write never
/// waits.
fn read_conflict(
    reads: impl IntoIterator<Item = (u64, u64)>,
    offset: u64,
    length: u64,
    visible: u64,
) -> bool {
    let end = offset.saturating_add(length);
    let mut reads = reads.into_iter().peekable();
    length != 0
        && reads.peek().is_some()
        && (end > visible || reads.any(|(start, stop)| offset < stop && start < end))
}
/// Whether a buffer of `bytes`, `sending` of them in the batch being sent,
/// holds enough for the next batch, which a flush then sends at once.
fn flush_due(bytes: u64, sending: u64) -> bool {
    bytes.saturating_sub(sending) >= RotorFSVolumeFlushThreshold as u64
}

/// Why an operation failed, as FSKit is answered: an errno and the words
/// native gives it (RotorFSVolumeFailure).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Failure {
    code: c_int,
    words: Words,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Words {
    /// The bare errno of one of the volume's own refusals.
    None,
    /// The reader's static text for its refusal.
    Text(&'static CStr),
    /// The server's own errno, which comes without text: native words it as
    /// the named operation of the share failing.
    Operation(&'static CStr),
}
impl Failure {
    /// The volume's own refusal with `code`.
    pub(crate) const fn new(code: c_int) -> Self {
        Self {
            code,
            words: Words::None,
        }
    }
    /// The reader's refusal of `operation` ("operation", "read" or "write").
    pub(crate) fn reader(failure: crate::reader::Failure, operation: &'static CStr) -> Self {
        Self {
            code: failure.code,
            words: failure
                .message
                .map_or(Words::Operation(operation), Words::Text),
        }
    }
    pub(crate) fn code(&self) -> c_int {
        self.code
    }
}
/// A failure as native code reads it; code 0 for none.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct NativeFailure {
    code: c_int,
    words: u32,
    text: *const c_char,
}
impl NativeFailure {
    const NONE: Self = Self {
        code: 0,
        words: RotorFSVolumeWordsNone as u32,
        text: ptr::null(),
    };
}
impl From<Failure> for NativeFailure {
    fn from(failure: Failure) -> Self {
        let (words, text) = match failure.words {
            Words::None => (RotorFSVolumeWordsNone as u64, ptr::null()),
            Words::Text(text) => (RotorFSVolumeWordsText as u64, text.as_ptr()),
            Words::Operation(name) => (RotorFSVolumeWordsOperation as u64, name.as_ptr()),
        };
        Self {
            code: failure.code,
            words: words as u32,
            text,
        }
    }
}
fn native_failure(failure: Option<Failure>) -> NativeFailure {
    failure.map_or(NativeFailure::NONE, NativeFailure::from)
}

/// FSKit's object effects, which native performs on Rust's behalf.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Io {
    item_file: unsafe extern "C" fn(*mut c_void) -> FileRef,
    run: unsafe extern "C" fn(*mut c_void),
    complete: unsafe extern "C" fn(*mut c_void),
    reject: unsafe extern "C" fn(*mut c_void, NativeFailure),
    visit_items: unsafe extern "C" fn(*mut c_void, *mut c_void, Emit),
    reply: unsafe extern "C" fn(*mut c_void, NativeFailure),
    record: unsafe extern "C" fn(*mut c_void) -> *mut crate::file_record::Record,
    cache_state: unsafe extern "C" fn(*mut c_void, *mut c_void, u32) -> std::ffi::c_long,
    read_result: unsafe extern "C" fn(*const backend::Projection, usize) -> *mut c_void,
    read_reply: unsafe extern "C" fn(*mut c_void, *mut c_void, NativeFailure),
    /// The read report may be due (crate::read_report::started).
    report: unsafe extern "C" fn(),
    backend: backend::Io,
    /// The user's folder-updates switch (volume_changes.rs).
    follow_changes: unsafe extern "C" fn(*mut c_void) -> bool,
    /// A read took the failure its file's record held: the file's
    /// identifier and the errno, which native logs.
    stored_failure: unsafe extern "C" fn(u64, c_int),
    /// The user's small-reads switch (volume_reads.rs).
    small_reads: unsafe extern "C" fn(*mut c_void) -> bool,
    /// The user's removals switch (volume_changes.rs).
    follow_removals: unsafe extern "C" fn(*mut c_void) -> bool,
}

core_layout! {
    RotorFSVolumeFailure(NativeFailure): size 16, align 8 {
        code: 0,
        words: 4,
        text: 8,
    }
    RotorFSVolumeIO(Io): size 136, align 8 {
        itemFile = item_file: 0,
        run: 8,
        complete: 16,
        reject: 24,
        visitItems = visit_items: 32,
        reply: 40,
        record: 48,
        cacheState = cache_state: 56,
        readResult = read_result: 64,
        readReply = read_reply: 72,
        report: 80,
        reference = backend.reference: 88,
        pack = backend.pack: 96,
        followChanges = follow_changes: 104,
        storedFailure = stored_failure: 112,
        smallReads = small_reads: 120,
        followRemovals = follow_removals: 128,
    }
}

#[derive(Default)]
struct State {
    operations: u64,
    global: u64,
    /// A handover holds every new operation, read and write at admission
    /// until the session that takes the volume over has resumed it, or the
    /// hold has lasted `HANDOVER_HOLD_SECONDS`: an app meets a pause where
    /// an interruption would have answered EIO.
    holding: bool,
    /// Which hold an expiry belongs to: one that outlived its hold finds a
    /// newer one, or none, and leaves it alone.
    hold_generation: u64,
    /// The hold is a lost link's (hold_for_lane_loss): the session failed
    /// and the reads that met it wait for the one that resumes the volume.
    lane_hold: bool,
    /// The failure the latest lost link's hold was for (Session::lane_loss):
    /// a failure is held once, so a resume that did not take, or a settle
    /// the link watcher said nothing in, leaves what follows to meet it.
    lane_hold_for: u64,
    fences: BTreeMap<u64, u64>,
    stopping: bool,
    invalidated: bool,
    /// The file whose batch a flusher job is sending beside the executor,
    /// by its key (`Core::launch`): one batch travels at a time. The
    /// executor starts no read of that file, no operation on it and no
    /// operation on the whole volume before the batch settles.
    flight: Option<u64>,
    /// The last write the flush in progress sends: a flight's settle asks
    /// the executor for the flush's next batch while one remains. Zero
    /// with no such flush.
    flush_through: u64,
    /// The files a batch was travelling for, or settled for, since the
    /// executor's unit of work began (`Core::begin_unit`): an answer that
    /// unit gets about one of them may be older than the batch's own
    /// (`Core::settled`).
    crossed: BTreeSet<u64>,
    /// The delayed flush is armed.
    flush_scheduled: bool,
    /// An immediate flush is queued and has not started.
    flush_queued: bool,
    /// The admitted writes whose reply has not returned
    /// (RotorFSVolumeWriteCopy): a stop completes only once none remains.
    replying: u64,
    /// The failures records hold and no operation has reported yet, oldest
    /// first; each is the very value its records hold.
    failures: Vec<Arc<Failure>>,
    stop_replies: Vec<Object>,
    stop_error: Option<Failure>,
    revocations: BTreeMap<(u64, usize), Vec<Object>>,
    changes: changes::State,
    space: backend::Space,
    settled_growth: u64,
    sample_time: u64,
    /// A sample of the share's space is asked for and not taken yet.
    sampling: bool,
    /// The sample asked for found a batch travelling, and is taken once no
    /// batch travels (`Core::sample_space`).
    sample_waits: bool,
    writes: writes::Buffer,
    views: views::Views,
    reads: reads::State,
}
pub struct Core {
    reader: *mut crate::reader::Reader,
    native: *mut c_void,
    io: Io,
    read_only: bool,
    /// How long admission and a write wait for room before they give up.
    admission: Duration,
    monitor: Mutex<()>,
    changed: Condvar,
    /// The serial executor: every operation and read preparation runs here.
    executor: dispatch::Queue,
    /// The reads in `reads::State::intake`, which a drain waiting for the
    /// next read watches without taking the condition (volume_reads.rs).
    intake_len: AtomicUsize,
    /// The volume jobs ever queued on the executor at once: a read begins a
    /// new batch, and a drain stops waiting, once it moves (volume_reads.rs).
    jobs: AtomicU64,
    /// The time between the two latest read callbacks, in nanoseconds:
    /// whether reads come fast enough for a drain to wait for the next.
    arrival_gap: AtomicU64,
    /// The user's small-reads switch, as smallReads answered it last: only
    /// the serial executor reads it (volume_reads.rs).
    small_reads: UnsafeCell<crate::setting::Setting>,
    /// True while a write flight travels (`State::flight.is_some()`) or
    /// `State::crossed` is non-empty. Updated under `monitor` on every
    /// `Core::state` call so `wait_flight` and `begin_unit` on the serial
    /// executor skip locking `monitor` when no write flight or crossed entry
    /// exists.
    flight_or_crossed: AtomicBool,
    /// True while `State::reads.scan` tracks or actively advises a file.
    /// Updated under `monitor` only on state transitions so failed read
    /// completions skip taking the volume condition when no scan is engaged.
    scan_engaged: AtomicBool,
    namespace: UnsafeCell<crate::namespace::Namespace>,
    state: UnsafeCell<State>,
    /// The user's folder-updates switch, as followChanges answered it last:
    /// only the serial executor reads it (volume_changes.rs).
    follow_changes: UnsafeCell<crate::setting::Setting>,
    /// The user's removals switch, as followRemovals answered it last: only
    /// the serial executor reads it (volume_changes.rs).
    follow_removals: UnsafeCell<crate::setting::Setting>,
    /// The time the folder changes read, in nanoseconds, once a test holds
    /// it (RotorFSVolumeHoldChangesClock); 0 reads the raw monotonic clock.
    changes_clock: AtomicU64,
    /// The serial queue the handover notice is read on.
    notice_queue: dispatch::Queue,
    /// The source watching the broker's answer to this volume's standing
    /// handover request, while there is one.
    notice: Mutex<Option<Notice>>,
    /// The reader's native owner, which keeps the reader alive until every
    /// other field has gone: it is declared last, so it drops last.
    _reader_owner: native::Strong,
}
/// How long a wait for reads to retire sleeps before it looks again.
const RETIREMENT_WAIT: Duration = Duration::from_secs(RotorFSVolumeAdmissionSeconds as u64);
/// Whether a write flight is currently travelling or a settled flight's key
/// remains in `crossed` until the next `begin_unit` clears it.
fn flight_active(state: &State) -> bool {
    state.flight.is_some() || !state.crossed.is_empty()
}
/// The raw monotonic clock in nanoseconds.
fn monotonic() -> u64 {
    crate::clock::nanoseconds(libc::CLOCK_MONOTONIC_RAW)
}
impl Core {
    fn reader(&self) -> &crate::reader::Reader {
        // SAFETY: the core holds its reader's native owner until it is
        // destroyed, after all core jobs quiesce; the constructor rejects a
        // missing reader.
        unsafe { &*self.reader }
    }
    fn failed(&self) -> bool {
        // SAFETY: retained reader/session, atomic status supports unlocked query.
        unsafe { crate::session::RotorFSSessionFailed(self.reader().session()) }
    }
    /// Whether the volume's session has write lanes: its batches then
    /// travel beside its reads. A session over TCP has none, and neither
    /// has one whose family has ended.
    fn duplex(&self) -> bool {
        self.reader().writer_count() != 0
    }
    /// Waits, on the serial executor, until no batch travels for a file
    /// whose key `covers` takes: the batch settles on its flusher job,
    /// which never waits for the executor. Armed lanes dispatch before a
    /// wait, as before the executor's every wait: a read of another file
    /// that it admitted just before is asked meanwhile.
    ///
    /// # Safety
    /// The caller is the serial executor and holds no condition.
    unsafe fn wait_flight(&self, covers: impl Fn(u64) -> bool) {
        if !self.flight_or_crossed.load(Ordering::Acquire) {
            return;
        }
        // SAFETY: condition held at each look; no borrow crosses the wait.
        let travelling = || unsafe { self.state(|s| s.flight.is_some_and(&covers)) };
        let held = self.lock();
        if !travelling() {
            return;
        }
        drop(held);
        // SAFETY: serial executor with no condition held, as for the wait.
        unsafe { reads::dispatch_armed(self, true) };
        let mut held = self.lock();
        while travelling() {
            held = self.wait_retirement(held);
        }
        drop(held);
    }
    /// Begins a unit of the executor's work, a job or a read's admission:
    /// from here the answers it gets are told apart from a batch that
    /// travels now or settles before the unit ends.
    ///
    /// # Safety
    /// The caller is the serial executor and holds no condition.
    unsafe fn begin_unit(&self) {
        if !self.flight_or_crossed.load(Ordering::Acquire) {
            return;
        }
        let held = self.lock();
        // SAFETY: condition held.
        unsafe {
            self.state(|s| {
                s.crossed.clear();
                s.crossed.extend(s.flight);
            })
        };
        drop(held);
    }
    /// The facts to keep for `file` from an answer that gave `facts`, and
    /// whether a batch of the file crossed the answer: one that travelled
    /// when the executor's unit of work began, or settled since. Such an
    /// answer may be older than the batch's own, which the file's record
    /// then holds or will hold, so the record's size, allocation and
    /// modification time stand, and the caller leaves the record's
    /// observation time alone. Without this an answer taken in the middle
    /// of a batch could shorten the file after the batch's own answer
    /// lengthened it. A null `file` is one the volume does not know yet.
    ///
    /// # Safety
    /// The caller holds the condition and lends a live record or null.
    unsafe fn settled(&self, file: *mut c_void, facts: &Facts) -> (Facts, bool) {
        if file.is_null() {
            return (*facts, false);
        }
        // SAFETY: the caller's condition and live record.
        let (key, old) = unsafe {
            (
                self.file_reference(file).identifier,
                self.record_locked(file).facts,
            )
        };
        // SAFETY: condition held.
        let crossed = unsafe { self.state(|s| s.crossed.contains(&key)) }
            && old.identity == facts.identity
            && old.kind == facts.kind;
        if !crossed {
            return (*facts, false);
        }
        (
            Facts {
                size: old.size,
                allocated: old.allocated,
                modified_seconds: old.modified_seconds,
                modified_nanoseconds: old.modified_nanoseconds,
                ..*facts
            },
            true,
        )
    }
    /// Raw namespace access under the volume's condition. No namespace
    /// reference may survive an unlocking wait or reentrant platform callback.
    fn ns(&self) -> *mut crate::namespace::Namespace {
        self.namespace.get()
    }
    unsafe fn file_for_item(&self, item: *mut c_void) -> FileRef {
        // SAFETY: caller retains FSKit item and holds condition. Native callback
        // only checks its class and borrows its immutable file identity.
        unsafe {
            let file = (self.io.item_file)(item);
            if file.object.is_null()
                || crate::namespace::file_for_item(self.ns(), file, item).is_null()
            {
                FileRef::default()
            } else {
                file
            }
        }
    }

    /// Serial executor only. In-flight enumeration leases remain immutable;
    /// clearing membership cannot alter the entries borrowed by an FSKit packer.
    fn invalidate_views(&self) {
        let held = self.lock();
        // SAFETY: condition held; dropping entries releases identities, which
        // cannot reenter the volume.
        unsafe { self.state(|s| s.views.invalidate()) };
        drop(held);
    }

    fn lock(&self) -> Held<'_> {
        self.monitor.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Waits for the condition until `deadline`, releasing it meanwhile:
    /// false once the deadline passed.
    fn wait<'a>(&'a self, held: Held<'a>, deadline: Instant) -> (Held<'a>, bool) {
        let remaining = deadline.saturating_duration_since(Instant::now());
        let (held, result) = self
            .changed
            .wait_timeout(held, remaining)
            .unwrap_or_else(PoisonError::into_inner);
        (held, !result.timed_out())
    }
    /// Waits for the condition while reads retire; the caller looks again.
    fn wait_retirement<'a>(&'a self, held: Held<'a>) -> Held<'a> {
        self.wait(held, Instant::now() + RETIREMENT_WAIT).0
    }
    fn notify(&self) {
        self.changed.notify_all();
    }
    /// Caller holds the condition; closure cannot wait or reenter the owner.
    unsafe fn state<R>(&self, f: impl FnOnce(&mut State) -> R) -> R {
        // SAFETY: the condition provides exclusive access until closure ends.
        let state = unsafe { &mut *self.state.get() };
        let result = f(state);
        let active = flight_active(state);
        if active != self.flight_or_crossed.load(Ordering::Relaxed) {
            self.flight_or_crossed.store(active, Ordering::Release);
        }
        result
    }
    /// A new lease on a live native object the caller lends.
    unsafe fn keep(&self, pointer: *mut c_void) -> Object {
        // SAFETY: live borrowed native object; the lease releases it once.
        unsafe { native::retain(pointer) };
        Object {
            pointer,
            release: native::release,
        }
    }
    fn error(&self, code: u64) -> Failure {
        Failure::new(code as c_int)
    }
    fn deadline(&self) -> Instant {
        Instant::now() + self.admission
    }
    /// Queues `work(context)` on the serial executor at once, counting it
    /// first, so a read that arrives once this returns starts behind it
    /// (volume_reads.rs).
    ///
    /// # Safety
    /// `work` must take ownership of whatever `context` holds, as for any
    /// executor job.
    unsafe fn submit_job(&self, context: *mut c_void, work: JobFn) {
        self.jobs.fetch_add(1, std::sync::atomic::Ordering::Release);
        // SAFETY: the caller's contract.
        unsafe { self.executor.submit(context, work) };
    }
    /// Submits `kind` to the serial executor after `delay` nanoseconds,
    /// retaining the native owner through the job's return.
    unsafe fn schedule(&self, kind: Kind, delay: u64) {
        let job = Box::into_raw(Box::new(Job {
            core: ptr::from_ref(self),
            // SAFETY: the native owner is live while it calls into its core.
            owner: unsafe { native::Strong::retain(self.native) },
            kind,
        }));
        // SAFETY: run_job consumes the job exactly once.
        // A delayed job is queued uncounted when its delay ends and keeps no
        // order with reads (volume_reads.rs).
        unsafe {
            if delay == 0 {
                self.submit_job(job.cast(), run_job);
            } else {
                self.executor.submit_after(delay, job.cast(), run_job);
            }
        }
    }
    /// Runs `work(context)` on a foreground read worker, which retains the
    /// native owner through its return. The read lanes' stream queues are
    /// never one.
    unsafe fn submit_read(&self, work: JobFn, context: *mut c_void) {
        let job = Box::into_raw(Box::new(ReadJob {
            // SAFETY: the native owner is live while it calls into its core.
            owner: unsafe { native::Strong::retain(self.native) },
            work,
            context,
        }));
        // SAFETY: run_read_job consumes the job exactly once.
        unsafe { dispatch::submit_global(USER_INITIATED, job.cast(), run_read_job) };
    }
    /// Whether the volume is stopping, taking the condition to look.
    unsafe fn stopping_now(&self) -> bool {
        let held = self.lock();
        // SAFETY: condition held.
        let stopping = unsafe { self.stopping() };
        drop(held);
        stopping
    }
    unsafe fn stopping(&self) -> bool {
        // SAFETY: caller holds condition; only copies a value.
        unsafe { self.state(|s| s.stopping) }
    }
    unsafe fn record_error(&self, file: *mut c_void, error: Failure) {
        // SAFETY: caller holds condition; live record borrowed throughout call.
        if unsafe { self.failure(file) }.is_none() {
            let error = Arc::new(error);
            // SAFETY: the record and the ledger hold the same value.
            unsafe {
                self.set_failure(file, Some(Arc::clone(&error)));
                self.state(|s| s.failures.push(error));
            }
        }
    }
    unsafe fn take_error(&self, file: *mut c_void) -> Option<Failure> {
        // SAFETY: caller holds condition, record stays live.
        let error = unsafe { self.failure(file) }?;
        // SAFETY: condition held; the ledger forgets the very value.
        unsafe {
            self.set_failure(file, None);
            self.state(|s| s.failures.retain(|e| !Arc::ptr_eq(e, &error)));
        }
        Some(*error)
    }
    /// What a write of `length` bytes at `offset` of `object`, whose key is
    /// `file`, waits behind, if anything: a global or file operation, a read
    /// it conflicts with (read_conflict) or a full buffer.
    unsafe fn write_waits(
        &self,
        file: u64,
        object: *mut c_void,
        offset: u64,
        length: usize,
    ) -> Option<Wait> {
        // SAFETY: condition held, copy fence state without retaining a borrow.
        if unsafe { self.state(|s| s.global != 0 || s.holding || s.fences.contains_key(&file)) } {
            return Some(Wait::Fenced);
        }
        // SAFETY: condition held; the caller retains the record.
        let size = unsafe { self.record_locked(object).facts.size };
        // SAFETY: condition held; only copies leave the state.
        if unsafe {
            self.state(|s| {
                read_conflict(
                    s.reads.ranges(file),
                    offset,
                    length as u64,
                    s.writes.visible_size(object, size),
                )
            })
        } {
            return Some(Wait::Reads);
        }
        // SAFETY: the condition serializes pending-write accounting.
        let (count, bytes) = unsafe { self.state(|s| (s.writes.count(), s.writes.bytes)) };
        buffer_full(count, bytes, length).then_some(Wait::Full)
    }
    /// Asks the broker to tell this volume when its session hands it over
    /// to another route, and watches for the answer. A volume with no
    /// broker, or whose broker does not take the request, never hears of a
    /// handover, and its session ends at any interruption.
    fn listen_for_handover(&self) {
        let Some(broker) = self.reader().broker.as_ref() else {
            return;
        };
        let Ok(socket) = broker.notice() else {
            return;
        };
        let descriptor = socket.into_raw_fd();
        let handlers = Handlers {
            context: Arc::new(NoticeEvent {
                core: ptr::from_ref(self),
                // SAFETY: the native volume is live while it calls into its
                // core, and allows weak references.
                owner: unsafe { native::Weak::new(self.native) },
                descriptor,
            }),
            event: notice_event,
            cancel: notice_cancelled,
        };
        let Some(source) = Source::read(descriptor, &self.notice_queue, handlers) else {
            // SAFETY: no source took the descriptor; it is closed once, here.
            unsafe { libc::close(descriptor) };
            return;
        };
        source.resume();
        let old = self
            .notice
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .replace(Notice { source, descriptor });
        drop(old);
    }
    /// The notice connection `descriptor` is readable: the broker's notice,
    /// or the connection's end. Either way the request is over: a request
    /// hears of one handover at most, and the session that takes the volume
    /// over is asked again once it has.
    fn notice_readable(&self, descriptor: c_int) {
        let mut word = [0u8; 4];
        // SAFETY: the event's source keeps the descriptor open through its
        // handlers; four writable bytes.
        let count = unsafe {
            libc::recv(
                descriptor,
                word.as_mut_ptr().cast(),
                word.len(),
                libc::MSG_DONTWAIT,
            )
        };
        if count < 0
            && matches!(
                std::io::Error::last_os_error().raw_os_error(),
                Some(libc::EAGAIN | libc::EINTR)
            )
        {
            return;
        }
        let notice = count == word.len() as isize
            && u32::from_be_bytes(word) == crate::broker::TLConnectionBrokerHandoverNotice as u32;
        // The answer goes out on a duplicate: the source's cancel handler
        // closes the descriptor it watched.
        let answer = notice
            .then(|| {
                // SAFETY: as above.
                unsafe { std::os::fd::BorrowedFd::borrow_raw(descriptor) }
                    .try_clone_to_owned()
                    .ok()
            })
            .flatten();
        let mut current = self.notice.lock().unwrap_or_else(PoisonError::into_inner);
        let old = if current.as_ref().is_some_and(|n| n.descriptor == descriptor) {
            current.take()
        } else {
            None
        };
        drop(current);
        drop(old);
        if let Some(answer) = answer {
            self.handover(answer);
        }
    }
    /// Starts handing the volume over: from here every new operation waits
    /// at admission, and the handover job runs behind every operation
    /// admitted before it. Refused at once while the volume stops, while a
    /// hold is already running, or once the session has failed.
    fn handover(&self, answer: OwnedFd) {
        let held = self.lock();
        // SAFETY: condition held; only copies leave the state.
        let refused = unsafe { self.state(|s| s.stopping || s.holding) } || self.failed();
        if refused {
            drop(held);
            reply_to_notice(answer, crate::broker::TLConnectionBrokerHandoverRefused);
            return;
        }
        let deadline =
            Instant::now() + Duration::from_secs_f64(crate::session::HANDOVER_DRAIN_SECONDS);
        // SAFETY: condition held, admission and scheduling ordered with
        // every operation admitted before the hold.
        unsafe {
            self.state(|s| {
                s.holding = true;
                s.hold_generation += 1;
            });
            self.cancel_advice(None);
            self.schedule(Kind::Handover { answer, deadline }, 0);
        }
        drop(held);
    }
    /// On the serial executor, behind every operation admitted before the
    /// notice and the reads the job's barrier waited for: waits for the
    /// writes still copying, sends every buffered write on the old session
    /// and lets that session go. False when nothing was handed over: the
    /// volume is stopping, the session failed before or during the flush,
    /// a file open on its handle could not be opened again on the next
    /// session (strands_open_file), or the drain outlived `deadline` or the
    /// Agent's wait on `answer`, so the session the Agent keeps running is
    /// the one the volume keeps.
    unsafe fn hand_over(&self, answer: &OwnedFd, deadline: Instant) -> bool {
        let mut held = self.lock();
        // SAFETY: condition held at each look; no borrow crosses the wait.
        while unsafe { self.state(|s| s.replying) } != 0 {
            held = self.wait_retirement(held);
        }
        // SAFETY: condition held.
        let stopping = unsafe { self.stopping() };
        drop(held);
        if stopping || self.failed() {
            return false;
        }
        // SAFETY: serial flush with no condition or state borrow held.
        unsafe { self.flush(ptr::null_mut()) };
        let gave_up = || Instant::now() >= deadline || agent_left(answer);
        // SAFETY: serial executor with no condition or state borrow held.
        if unsafe { self.strands_open_file(gave_up) } || gave_up() {
            return false;
        }
        let session = self.reader().session();
        let _monitor = session.monitor();
        session.hand_over_locked()
    }
    /// Ends the hold, every one or only the one of `generation`, and wakes
    /// what it held back: the reads a lost link's hold kept run again on a
    /// session that resumed, or meet the failed one.
    fn release_hold(&self, generation: Option<u64>) {
        let held = self.lock();
        // SAFETY: condition held.
        let parked = unsafe {
            self.state(|s| {
                if s.holding && generation.is_none_or(|g| g == s.hold_generation) {
                    s.holding = false;
                    s.lane_hold = false;
                    std::mem::take(&mut s.reads.parked)
                } else {
                    Vec::new()
                }
            })
        };
        self.notify();
        drop(held);
        // SAFETY: no condition or state borrow held.
        unsafe { reads::release_parked(self, parked) };
    }
    /// Holds every new operation, as a handover does, once the session that
    /// failed may have lost one of its links while another stays up
    /// (Session::lane_loss): the Agent then downgrades the folder's
    /// connection to the links still up at once, and what the hold keeps
    /// back, the reads that met the failed session included, runs on the
    /// session that resumes the volume.
    /// True while a lost link's hold holds the volume. A read that met the
    /// failure passes the demand family it ran on (`family`), whose failure
    /// fails the session only once its last read has retired.
    ///
    /// # Safety
    /// The caller holds the condition.
    pub(super) unsafe fn hold_for_lane_loss(
        &self,
        family: Option<&crate::reader::read_operations::DemandFamily>,
    ) -> bool {
        // SAFETY: the caller holds the condition.
        let (holding, lane_hold, stopping) =
            unsafe { self.state(|s| (s.holding, s.lane_hold, s.stopping)) };
        if holding || stopping {
            return holding && lane_hold;
        }
        let session = self.reader().session();
        // A read that fails fails its family once the family's last read
        // has retired (reads::retire): until then only the reads know.
        // SAFETY: the caller holds the condition.
        let failing = unsafe { self.state(|s| s.reads.failed) };
        let family_failed = family.is_some_and(|family| {
            (failing || family.failed()) && self.reader().is_current(&family.family)
        });
        if family_failed {
            session.note_family_failure();
        }
        let Some(at) = session.lane_loss(family_failed) else {
            return false;
        };
        // SAFETY: the caller holds the condition.
        if unsafe { self.state(|s| s.lane_hold_for) } == at {
            return false;
        }
        // SAFETY: the caller holds the condition, which orders the hold with
        // admission and with every expiry of an older one.
        unsafe {
            let generation = self.state(|s| {
                s.holding = true;
                s.lane_hold = true;
                s.lane_hold_for = at;
                s.hold_generation += 1;
                s.hold_generation
            });
            self.cancel_advice(None);
            let settled = at + (crate::session::LANE_LOSS_SETTLE_SECONDS * 1e9) as u64;
            self.schedule(
                Kind::LaneLoss(generation),
                settled.saturating_sub(monotonic()),
            );
        }
        true
    }
    /// On serial executor only. No state borrow crosses native work or replies.
    unsafe fn finish_stop(&self) {
        // SAFETY: serial executor, no condition/monitor held. Revocation callbacks
        // can reach stop outside the normal job dispatcher; workers retire alone.
        unsafe { self.wait_reads() };
        // The reads a lost link's hold kept meet the stop.
        let held = self.lock();
        // SAFETY: condition held.
        let parked = unsafe { self.state(|s| std::mem::take(&mut s.reads.parked)) };
        drop(held);
        // SAFETY: serial executor, no condition or state borrow held.
        unsafe { reads::release_parked(self, parked) };
        let mut held = self.lock();
        // Every write admitted before the stop answers FSKit first. Its
        // copier never waits for the executor, and admission refuses new
        // writes once the volume is stopping.
        // SAFETY: condition held at each look; no borrow crosses the wait.
        while unsafe { self.state(|s| s.replying) } != 0 {
            held = self.wait_retirement(held);
        }
        // SAFETY: condition held for inspection; nothing stays armed.
        let invalidate = unsafe {
            self.state(|s| {
                s.changes.clear();
                !s.invalidated
            })
        };
        drop(held);
        if invalidate {
            // SAFETY: serial executor, no lock/borrow held. Synchronize may
            // consume core errors; invalidation may trigger a suppressed resume.
            let error = unsafe { self.synchronize().err() };
            // Invalidation ends the reader's resume poll; a credential it
            // granted already finds this volume stopping and is dropped.
            self.reader().session().invalidate();
            self.reader().stop_coordinating(self);
            drop(
                self.notice
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .take(),
            );
            self.invalidate_views();
            let held = self.lock();
            // SAFETY: state locked; only this serial executor can finalize stop.
            unsafe {
                self.state(|s| {
                    s.stop_error = error;
                    s.invalidated = true;
                })
            };
            drop(held);
        }
        let held = self.lock();
        // SAFETY: remove waiters before any reentrant reply; the stop error is
        // final once the volume is invalidated. A pending revocation or purge
        // finalizes the stop when it completes.
        let (replies, error) = unsafe {
            self.state(|s| {
                let replies = if s.revocations.is_empty() && s.changes.idle() {
                    std::mem::take(&mut s.stop_replies)
                } else {
                    Vec::new()
                };
                (replies, s.stop_error)
            })
        };
        drop(held);
        for reply in replies {
            // SAFETY: replies are locally owned; the callback may reenter: no
            // lock or state reference survives here.
            unsafe { (self.io.reply)(reply.pointer, native_failure(error)) };
        }
    }
}
/// The source watching a handover notice connection, cancelled on drop.
struct Notice {
    source: Source,
    descriptor: c_int,
}
impl Drop for Notice {
    fn drop(&mut self) {
        self.source.cancel();
    }
}
/// A notice source's context: the volume it answers for, held weakly, and
/// the connection it watches, which its cancel handler closes.
struct NoticeEvent {
    core: *const Core,
    owner: native::Weak,
    descriptor: c_int,
}
// SAFETY: the core is only reached through a loaded owner, which keeps it
// alive, and every call it takes is safe from any thread; the descriptor is
// a plain number.
unsafe impl Send for NoticeEvent {}
// SAFETY: as above; the handlers only read the fields.
unsafe impl Sync for NoticeEvent {}
unsafe extern "C" fn notice_event(context: *mut c_void) {
    // SAFETY: the source holds its context until its finalizer.
    let event = unsafe { &*context.cast_const().cast::<NoticeEvent>() };
    if let Some(_owner) = event.owner.load() {
        // SAFETY: the loaded owner keeps the core alive through the call.
        unsafe { &*event.core }.notice_readable(event.descriptor);
    }
}
unsafe extern "C" fn notice_cancelled(context: *mut c_void) {
    // SAFETY: as above. The cancel handler runs once, after the last event.
    let event = unsafe { &*context.cast_const().cast::<NoticeEvent>() };
    // SAFETY: the descriptor the source watched; nothing else closes it.
    unsafe { libc::close(event.descriptor) };
}
/// Whether the Agent has closed the notice connection `answer`, as it does
/// once it stops waiting for the volume's answer.
fn agent_left(answer: &OwnedFd) -> bool {
    let mut byte = [0u8; 1];
    // SAFETY: an open descriptor and one writable byte; nothing is consumed.
    let count = unsafe {
        libc::recv(
            answer.as_raw_fd(),
            byte.as_mut_ptr().cast(),
            1,
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        )
    };
    count == 0
        || (count < 0
            && !matches!(
                std::io::Error::last_os_error().raw_os_error(),
                Some(libc::EAGAIN | libc::EINTR)
            ))
}
/// Answers a handover notice with `word`. A broker that stopped waiting
/// reads nothing, so the answer is the volume's last word either way.
fn reply_to_notice(answer: OwnedFd, word: c_int) {
    let bytes = (word as u32).to_be_bytes();
    // SAFETY: an open descriptor and four readable bytes. The socket does
    // not raise SIGPIPE (broker.rs).
    unsafe { libc::write(answer.as_raw_fd(), bytes.as_ptr().cast(), bytes.len()) };
}
enum Kind {
    Operation {
        work: Object,
        keys: BTreeSet<u64>,
        global: bool,
        read_barrier: u32,
    },
    Stop(Object),
    /// A granted credential, which the job's attempt consumes.
    Resume(Option<crate::broker::Grant>),
    /// The broker's handover notice, answered on this connection once the
    /// operations admitted before it have run and the old session is let go,
    /// or refused once `deadline` has passed first.
    Handover {
        answer: OwnedFd,
        deadline: Instant,
    },
    /// The end of the hold of this generation (`State::hold_generation`).
    HoldExpired(u64),
    /// The end of the settle of the lost link's hold of this generation:
    /// it goes on to its expiry once the link watcher said a link went down,
    /// and ends otherwise.
    LaneLoss(u64),
    Flush(bool),
    /// The next batch of the flush through this write, which a flight's
    /// settle asks for (`Core::launch`).
    Continue(u64),
    Sample,
    /// The folder-change tick of this generation (volume_changes.rs).
    Changes(u64),
}
struct Job {
    core: *const Core,
    /// Held through the job's return, so a final native release on the
    /// executor never ends the core under it.
    owner: native::Strong,
    kind: Kind,
}
struct ReadJob {
    owner: native::Strong,
    work: JobFn,
    context: *mut c_void,
}
unsafe extern "C" fn run_read_job(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: submit_read leaked exactly this box for exactly one call.
    let ReadJob {
        owner,
        work,
        context,
    } = *unsafe { Box::from_raw(context.cast::<ReadJob>()) };
    // SAFETY: the work owns its context; the owner keeps the core alive.
    unsafe { work(context) };
    // The native owner goes last, after every Rust value the work dropped.
    drop(owner);
}
struct Keys<'a> {
    core: &'a Core,
    keys: BTreeSet<u64>,
}
unsafe extern "C" fn collect_key(context: *mut c_void, item: *mut c_void) {
    // SAFETY: synchronous visitor borrows this disjoint collector only until return.
    let collector = unsafe { &mut *context.cast::<Keys<'_>>() };
    // SAFETY: condition held, item borrowed by native work collection.
    let file = unsafe { collector.core.file_for_item(item) };
    if !file.object.is_null() {
        collector.keys.insert(file.identifier);
    }
}
unsafe extern "C" fn run_job(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: schedule leaked exactly this box for exactly one call.
    let Job { core, owner, kind } = *unsafe { Box::from_raw(context.cast::<Job>()) };
    // SAFETY: the job's owner keeps the core alive through this call.
    unsafe { execute(&*core, kind) };
    // The native owner goes last, after every Rust value the job dropped.
    drop(owner);
}
unsafe fn execute(core: &Core, kind: Kind) {
    // SAFETY: serial executor, no condition held. An armed read burst never
    // waits behind another volume job or the barriers below. Reads reach the
    // executor through the intake's drain instead (volume_reads.rs).
    unsafe { reads::dispatch_armed(core, true) };
    // Metadata remains on this serial executor. Only preceding admitted reads
    // enter active-file counts; queued operations and their own fences cannot
    // make an affected-file barrier wait on itself or on a later executor turn.
    match &kind {
        // A hold's end touches no session: the reads still running finish
        // on their own, and the reads it kept wait for it, not for them.
        Kind::Sample | Kind::Changes(_) | Kind::HoldExpired(_) | Kind::LaneLoss(_) => {}
        Kind::Operation {
            keys, read_barrier, ..
        } => {
            if *read_barrier == RotorFSVolumeReadBarrierFiles as u32 {
                // SAFETY: no condition or reader monitor held while lanes retire.
                unsafe { core.wait_file_reads(keys) };
            } else if *read_barrier != RotorFSVolumeReadBarrierNone as u32 {
                // SAFETY: conservative default, including unknown scopes.
                unsafe { core.wait_reads() };
            }
        }
        // A session with write lanes sends a batch beside the reads of
        // other files: the launch waits for the reads of its batch's file.
        Kind::Flush(_) | Kind::Continue(_) if core.duplex() => {}
        _ => {
            // SAFETY: writes, stop and resume preserve the global read barrier.
            unsafe { core.wait_reads() };
        }
    }
    // A batch that travels beside the executor settles before anything
    // here touches its file: an operation on the file, and one on the
    // whole volume. A flush decides for itself (`Core::flush`, `launch`).
    // SAFETY: serial executor, no condition held.
    unsafe {
        match &kind {
            Kind::Flush(_) | Kind::Continue(_) => {}
            Kind::Operation { keys, global, .. } => {
                core.wait_flight(|key| *global || keys.contains(&key));
                core.begin_unit();
            }
            Kind::Stop(_) | Kind::Resume(_) | Kind::Handover { .. } => {
                core.wait_flight(|_| true);
                core.begin_unit();
            }
            Kind::Sample | Kind::Changes(_) | Kind::HoldExpired(_) | Kind::LaneLoss(_) => {
                core.begin_unit();
            }
        }
    }
    match kind {
        Kind::Operation {
            work, keys, global, ..
        } => {
            // SAFETY: work retained by job; no state borrow or lock across operation.
            unsafe { (core.io.run)(work.pointer) };
            let held = core.lock();
            // SAFETY: condition held. Retire all fences BEFORE reentrant completion.
            let untimed = unsafe {
                core.state(|s| {
                    for key in &keys {
                        let count = s.fences.get_mut(key).expect("admitted fence");
                        *count -= 1;
                        if *count == 0 {
                            s.fences.remove(key);
                        }
                    }
                    if global {
                        s.global -= 1;
                    }
                    s.operations -= 1;
                    !s.stopping && !s.changes.ticking()
                })
            };
            core.notify();
            drop(held);
            // SAFETY: the job retains the work; its completion can freely
            // reenter once the fences cleared.
            unsafe { (core.io.complete)(work.pointer) };
            if untimed {
                // SAFETY: serial executor, no condition held.
                unsafe { core.follow_removals() };
            }
        }
        Kind::Stop(reply) => {
            let held = core.lock();
            // SAFETY: condition held, owned reply transferred into stop queue.
            unsafe { core.state(|s| s.stop_replies.push(reply)) };
            drop(held);
            // SAFETY: on serial executor after all pre-stop admitted operations.
            unsafe { core.finish_stop() };
        }
        Kind::Resume(grant) => {
            let held = core.lock();
            // SAFETY: locked observation; native reader query does not reenter core.
            let resume = unsafe { !core.stopping() && core.failed() };
            if resume {
                // SAFETY: visits records/write owners under the same condition;
                // no core state borrow survives the callbacks.
                unsafe {
                    core.cancel_advice(None);
                    crate::namespace::files(
                        core.ns(),
                        ptr::from_ref(core).cast_mut().cast(),
                        reset_file,
                    );
                    let writes = core.state(|s| s.writes.take_all());
                    let mut seen = BTreeSet::new();
                    for write in &writes {
                        if seen.insert(write.file.pointer as usize) {
                            core.record_error(write.file.pointer, core.error(libc::EIO as u64));
                        }
                    }
                    // Release old-session payloads before the resume handoff.
                    drop(writes);
                }
            }
            drop(held);
            if resume {
                // No state borrow or lock.
                core.invalidate_views();
                if let Some(grant) = grant {
                    core.reader().session().attempt(grant);
                }
                // SAFETY: synchronous reader observation on this executor.
                if !core.failed() {
                    // SAFETY: executor owns sampling; no lock or state borrow.
                    unsafe { core.resumed_space() };
                    let held = core.lock();
                    // SAFETY: condition held.
                    unsafe { core.state(|s| s.changes.resumed()) };
                    drop(held);
                }
            }
            let held = core.lock();
            // SAFETY: balance the resume fence even when stop suppressed
            // attempt. A hold ends with the attempt that ends a handover or
            // a lost link's hold, whichever way it went: what it held back
            // runs on the session it took, or meets the failed one as at any
            // interruption.
            let parked = unsafe {
                core.state(|s| {
                    s.global -= 1;
                    s.holding = false;
                    s.lane_hold = false;
                    std::mem::take(&mut s.reads.parked)
                })
            };
            core.notify();
            drop(held);
            // SAFETY: serial executor, no condition or state borrow held.
            unsafe { reads::release_parked(core, parked) };
            // SAFETY: synchronous reader observation on this executor.
            if resume && !core.failed() {
                // The session that took the volume over is a new broker's,
                // which hears nothing of the request the old one held.
                core.listen_for_handover();
            }
        }
        Kind::Handover { answer, deadline } => {
            // SAFETY: serial executor, no condition held.
            let handed = unsafe { core.hand_over(&answer, deadline) };
            if handed {
                // The resume gets its whole window from the moment the old
                // session went, however long the drain took.
                let held = core.lock();
                // SAFETY: condition held; the hold this job began.
                unsafe {
                    let generation = core.state(|s| s.hold_generation);
                    core.schedule(
                        Kind::HoldExpired(generation),
                        (crate::session::HANDOVER_HOLD_SECONDS * 1e9) as u64,
                    );
                }
                drop(held);
            } else {
                core.release_hold(None);
            }
            // A volume that kept its session asks to hear of the next
            // handover: the notice it answered was its only request.
            // SAFETY: condition-free observations on the serial executor.
            let keeps = !handed && !core.failed() && !unsafe { core.stopping_now() };
            reply_to_notice(
                answer,
                if handed {
                    crate::broker::TLConnectionBrokerHandoverDrained
                } else {
                    crate::broker::TLConnectionBrokerHandoverRefused
                },
            );
            if keeps {
                core.listen_for_handover();
            }
        }
        Kind::HoldExpired(generation) => core.release_hold(Some(generation)),
        Kind::LaneLoss(generation) => {
            let held = core.lock();
            // SAFETY: condition held; only copies leave the state. A family
            // whose reads have not all retired has not yet failed the
            // session.
            let (current, failing) = unsafe {
                core.state(|s| {
                    (
                        s.holding && s.lane_hold && s.hold_generation == generation,
                        s.reads.failed,
                    )
                })
            };
            drop(held);
            if current {
                // The settle is over: a link that went down while another
                // stayed up keeps the hold for the Agent's resume, to the
                // handover's window from the failure; nothing said lets
                // what it held meet the failed session.
                match core.reader().session().lane_loss(failing) {
                    Some(at) => {
                        let expires = at + (crate::session::HANDOVER_HOLD_SECONDS * 1e9) as u64;
                        let held = core.lock();
                        // SAFETY: condition held; the expiry of this hold.
                        unsafe {
                            core.schedule(
                                Kind::HoldExpired(generation),
                                expires.saturating_sub(monotonic()),
                            )
                        };
                        drop(held);
                    }
                    None => core.release_hold(Some(generation)),
                }
            }
        }
        Kind::Sample => {
            let held = core.lock();
            // SAFETY: condition held. A sample taken since this one was
            // asked for, between two batches or by an operation, answers it.
            let asked = unsafe { core.state(|s| s.sampling) };
            drop(held);
            if asked {
                // SAFETY: admitted sampling runs serially, before stop finalization.
                unsafe { core.sample_space() };
            }
        }
        Kind::Changes(generation) => {
            // SAFETY: serial executor, no condition held.
            unsafe { core.tick(generation) };
        }
        Kind::Flush(delayed) => {
            let held = core.lock();
            // SAFETY: locked state copy, no borrow crosses flush callback.
            let active = unsafe {
                core.state(|s| {
                    if delayed {
                        s.flush_scheduled = false;
                    } else {
                        s.flush_queued = false;
                    }
                    !s.invalidated
                })
            };
            drop(held);
            if active && core.duplex() {
                let held = core.lock();
                // SAFETY: condition held; the flush sends what was admitted
                // before it.
                let through = unsafe { core.state(|s| s.writes.last) };
                drop(held);
                // SAFETY: serial executor with no condition or state borrow held.
                unsafe { core.launch(through) };
            } else if active {
                // SAFETY: serial flush with no condition or state borrow held.
                unsafe { core.flush(ptr::null_mut()) };
            }
        }
        Kind::Continue(through) => {
            let held = core.lock();
            // SAFETY: condition held.
            let active = unsafe { core.state(|s| !s.invalidated) };
            drop(held);
            if active && core.duplex() {
                // SAFETY: serial executor with no condition or state borrow held.
                unsafe { core.launch(through) };
            } else if active {
                // The session lost its write lanes since the flight: what
                // the flush has left goes out as any flush of such a session.
                // SAFETY: serial flush with no condition or state borrow held.
                unsafe { core.flush(ptr::null_mut()) };
            }
        }
    }
}
unsafe extern "C" fn reset_file(context: *mut c_void, file: *mut c_void) {
    // SAFETY: synchronous visitor; core and native record borrowed until return.
    let core = unsafe { &*context.cast::<Core>() };
    // A file whose dropped handle wrote since its last Synchronize stays
    // unsynchronized: its next close synchronizes that data through a new
    // handle, which it opens when the file has none, and keeps a failure it
    // meets. A file FSKit opened for writing also keeps its local `write_open`
    // mark until `close_file`, so read-ahead stays suppressed after resume.
    // SAFETY: caller holds condition, record borrowed through synchronous visitor.
    unsafe {
        core.set_handle(file, 0, false);
        core.set_observed(file, 0);
    };
}
struct Clear {
    core: *const Core,
    error: Arc<Failure>,
}
unsafe extern "C" fn clear_error(context: *mut c_void, file: *mut c_void) {
    // SAFETY: synchronous visitor with a live record and disjoint stack context.
    let clear = unsafe { &*context.cast::<Clear>() };
    // SAFETY: the visitor's caller holds the condition.
    let core = unsafe { &*clear.core };
    // SAFETY: record callbacks cannot reenter the owner; condition held.
    unsafe {
        if core
            .failure(file)
            .is_some_and(|failure| Arc::ptr_eq(&failure, &clear.error))
        {
            core.set_failure(file, None);
        }
    }
}
/// # Safety
/// `native` is the live native volume that destroys the core from its
/// deinit and allows weak references; the tables are valid and copied.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeCreate(
    reader: *mut crate::reader::Reader,
    native: *mut c_void,
    io: *const Io,
    read_only: bool,
    writable: bool,
    admission_ns: u64,
    namespace_context: *mut c_void,
    namespace_io: *const crate::namespace::Io,
    root: *const Facts,
    root_identifier: u64,
) -> *mut Core {
    if reader.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: caller supplies live native object effects/context and root facts.
    // Namespace construction acquires its own leases and unwinds partial failure.
    let namespace =
        unsafe { crate::namespace::create(namespace_context, namespace_io, root, root_identifier) };
    if namespace.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: unique just-created namespace is transferred into the volume.
    let namespace = unsafe { *Box::from_raw(namespace) };
    // SAFETY: caller supplies initialized process-lifetime callbacks, copied.
    let io = unsafe { *io };
    let core = Box::into_raw(Box::new(Core {
        reader,
        native,
        io,
        read_only: read_only || !writable,
        admission: Duration::from_nanos(admission_ns),
        monitor: Mutex::new(()),
        changed: Condvar::new(),
        // Every read is admitted here: it runs at the read lanes' class
        // instead of the QoS each FSKit callback happens to arrive with.
        executor: dispatch::Queue::serial(c"com.dev7a.RotorFS.filesystem", Some(USER_INITIATED)),
        intake_len: AtomicUsize::new(0),
        jobs: AtomicU64::new(0),
        arrival_gap: AtomicU64::new(u64::MAX),
        small_reads: UnsafeCell::new(crate::setting::Setting::new(io.small_reads, native)),
        flight_or_crossed: AtomicBool::new(false),
        scan_engaged: AtomicBool::new(false),
        namespace: UnsafeCell::new(namespace),
        state: UnsafeCell::default(),
        follow_changes: UnsafeCell::new(crate::setting::Setting::new(io.follow_changes, native)),
        follow_removals: UnsafeCell::new(crate::setting::Setting::new(io.follow_removals, native)),
        changes_clock: AtomicU64::new(0),
        notice_queue: dispatch::Queue::serial(
            c"com.dev7a.RotorFS.handover-notice",
            Some(USER_INITIATED),
        ),
        notice: Mutex::new(None),
        // SAFETY: the caller's live reader, whose native owner is a live
        // Objective-C object, or null in the library's own tests.
        _reader_owner: unsafe { native::Strong::retain((*reader).native) },
    }));
    // From here until it stops, this volume runs the reader's resumes.
    // SAFETY: the native volume destroys the core from its deinit.
    unsafe { (*reader).coordinate_with(native, core) };
    // SAFETY: the core just made, which the native volume now owns.
    unsafe { (*core).listen_for_handover() };
    core
}
/// # Safety
/// Live volume retained by native activation; returned FSItem is borrowed until
/// the caller's independent FSKit result retains it. Root membership is permanent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeRoot(core: *const Core) -> *mut c_void {
    // SAFETY: native owner outlives this observation.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: condition held; immutable root item has the volume's lifetime.
    let root = unsafe { crate::namespace::root(core.ns()) };
    drop(held);
    root
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeDestroy(core: *mut Core) {
    if !core.is_null() {
        // SAFETY: the core holds its reader's owner until it drops.
        unsafe { (*core).reader() }.stop_coordinating(core);
        // SAFETY: owner uniquely transferred after every foreground call/job ends.
        drop(unsafe { Box::from_raw(core) });
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeReadOnly(core: *const Core) -> bool {
    // SAFETY: live owner, immutable field supports concurrent observations.
    unsafe { &*core }.read_only
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeSubmit(
    core: *const Core,
    work: *mut c_void,
    global: bool,
    read_barrier: u32,
) {
    let read_barrier = barrier_scope(read_barrier);
    // SAFETY: caller keeps core/work alive through this synchronous call.
    let core = unsafe { &*core };
    let mut held = core.lock();
    // SAFETY: condition held.
    unsafe { core.hold_for_lane_loss(None) };
    let deadline = core.deadline();
    // SAFETY: condition held at each inspection, no borrow across wait.
    while unsafe { core.state(|s| admission(s.stopping, s.operations, s.holding)) } == libc::EAGAIN
    {
        let (again, signalled) = core.wait(held, deadline);
        held = again;
        if !signalled {
            break;
        }
    }
    // SAFETY: locked snapshot.
    let error = unsafe { core.state(|s| admission(s.stopping, s.operations, s.holding)) };
    if error != 0 {
        drop(held);
        // SAFETY: borrowed work live, rejection may reenter after unlocking.
        unsafe { (core.io.reject)(work, Failure::new(error).into()) };
        return;
    }
    let mut collector = Keys {
        core,
        keys: BTreeSet::new(),
    };
    // SAFETY: native collection and stack context live through visitor; no state borrow.
    unsafe { (core.io.visit_items)(work, ptr::from_mut(&mut collector).cast(), collect_key) };
    // SAFETY: caller still lends work; queued job takes an independent native lease.
    let work = unsafe { core.keep(work) };
    // SAFETY: condition held, admission and scheduling ordered with Stop.
    unsafe {
        core.state(|s| {
            for key in &collector.keys {
                *s.fences.entry(*key).or_default() += 1;
            }
            if global {
                s.global += 1;
            }
            s.operations += 1;
        });
        core.schedule(
            Kind::Operation {
                work,
                keys: collector.keys,
                global,
                read_barrier,
            },
            0,
        );
    }
    drop(held);
}
unsafe fn take_first_error(core: &Core) -> Option<Failure> {
    // SAFETY: locked ledger, move first ownership out before visiting records.
    let error = unsafe {
        core.state(|s| {
            if s.failures.is_empty() {
                None
            } else {
                Some(s.failures.remove(0))
            }
        })
    }?;
    let mut clear = Clear {
        core: ptr::from_ref(core),
        error,
    };
    // SAFETY: synchronous visitor; the stack context survives it.
    unsafe { crate::namespace::files(core.ns(), ptr::from_mut(&mut clear).cast(), clear_error) };
    Some(*clear.error)
}
/// A write admission placed in the buffer, which its copier fills
/// (RotorFSVolumeWriteCopy).
pub struct PendingWrite {
    core: *const Core,
    /// The native volume, which keeps the core alive through the copy.
    owner: native::Strong,
    /// Cloned and dropped under the volume's condition, like every Rc of
    /// the buffer's.
    write: std::rc::Rc<writes::Write>,
    file: Object,
}
/// Admits a write of `length` bytes at `offset`, in the order FSKit sends
/// writes, once the buffer has room: on success `pending` holds the admitted
/// write, which RotorFSVolumeWriteCopy must fill, or, for an empty write,
/// null, with `attributes` holding the file's projection.
///
/// # Safety
/// The caller lends the core, the item and the outputs through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeWrite(
    core: *const Core,
    item: *mut c_void,
    offset: i64,
    length: usize,
    pending: *mut *mut PendingWrite,
    attributes: *mut backend::Projection,
) -> NativeFailure {
    // SAFETY: borrowed owner and disjoint writable outputs live for this call.
    let core = unsafe { &*core };
    // SAFETY: initialize outputs before any failure/reentrant native work.
    unsafe {
        *pending = ptr::null_mut();
        *attributes = backend::Projection::default();
    }
    if !write_range_valid(offset, length) {
        return Failure::new(libc::EINVAL).into();
    }
    let mut held = core.lock();
    // SAFETY: locked namespace adapter, borrowed FSKit item remains live.
    let file = unsafe { core.file_for_item(item) };
    if file.object.is_null() {
        drop(held);
        return Failure::new(libc::ESTALE).into();
    }
    // SAFETY: retain record across waits, which may permit reclaim/replacement.
    let owned_file = unsafe { core.keep(file.object) };
    // SAFETY: condition held, only copied state survives the wait.
    let record = unsafe { core.record_locked(file.object) };
    let mut error = if record.facts.kind as u64 != protocol::TLShareItemTypeFile as u64 {
        Some(core.error(libc::EISDIR as u64))
    } else if core.read_only {
        Some(core.error(libc::EROFS as u64))
    } else {
        None
    };
    // SAFETY: condition held.
    unsafe { core.hold_for_lane_loss(None) };
    let deadline = core.deadline();
    // What the write first waited behind, and since when (write_profile).
    let mut waited = None;
    while error.is_none() {
        // SAFETY: each observation made under condition; no state reference crosses wait.
        let cause = unsafe {
            if core.stopping() {
                None
            } else {
                core.write_waits(file.identifier, file.object, offset as u64, length)
            }
        };
        let Some(cause) = cause else {
            break;
        };
        waited.get_or_insert_with(|| (Instant::now(), cause));
        let (again, signalled) = core.wait(held, deadline);
        held = again;
        if !signalled {
            error = Some(core.error(libc::EAGAIN as u64));
        }
    }
    if let Some((started, cause)) = waited {
        crate::write_profile::record_wait(cause, crate::read_profile::elapsed_ns(started));
    }
    if error.is_none() {
        // SAFETY: locked state snapshot and native reader observation.
        if unsafe { core.stopping() } {
            error = Some(core.error(libc::ENXIO as u64));
        }
        // SAFETY: native reader accessor does not reenter core.
        else if core.failed() {
            error = Some(core.error(libc::EIO as u64));
        }
    }
    if error.is_none() {
        // SAFETY: caller holds condition, independently retained file stays live.
        error = unsafe { core.take_error(file.object) };
    }
    if error.is_none() {
        // SAFETY: revalidate AFTER waits; adapters read current namespace/record state.
        let record = unsafe { core.record_locked(file.object) };
        // SAFETY: metadata/namespace only under the condition.
        let valid = unsafe {
            core.file_for_item(item).object == file.object
                && record.revocation == RotorFSFileRevocationNone as u64
                && (record.handle != 0 || !(&*core.ns()).paths(file).is_empty())
        };
        if !valid {
            error = Some(core.error(libc::ESTALE as u64));
        }
    }
    let mut write = None;
    if error.is_none() && length != 0 {
        // SAFETY: condition held; reject overflow before allocating or retaining.
        if !unsafe { core.state(|s| s.writes.accepts(offset as u64, length)) } {
            error = Some(core.error(libc::EOVERFLOW as u64));
        } else {
            let mut storage = Vec::new();
            if storage.try_reserve_exact(length).is_err() {
                drop(held);
                return Failure::new(libc::ENOMEM).into();
            }
            // SAFETY: the reserved capacity; uninitialized bytes need no
            // initialization as MaybeUninit, and the copier fills them all.
            unsafe { storage.set_len(length) };
            // SAFETY: condition still held; file remains retained across waits,
            // and both leases move into the authoritative buffer. The write
            // takes its place in FSKit's order now; its copier fills it. No
            // failure follows: the returned Rc leaves the condition only
            // inside the PendingWrite, whose copier drops it under it.
            write = Some(unsafe {
                let file_lease = core.keep(file.object);
                let pending = core.state(|s| {
                    s.replying += 1;
                    s.writes.append(
                        file_lease,
                        storage.into_boxed_slice(),
                        offset as u64,
                        length,
                    )
                });
                core.cancel_advice(Some(file.identifier));
                pending
            });
            crate::write_profile::record_write(length as u64);
            // SAFETY: locked state transition: one delayed flush armed at a
            // time, and an immediate one queued while the bytes not yet
            // sending fill a batch and none is queued already.
            let (timer, now) = unsafe {
                core.state(|s| {
                    let timer = !s.flush_scheduled;
                    s.flush_scheduled = true;
                    let now = !s.flush_queued && flush_due(s.writes.bytes, s.writes.sending);
                    s.flush_queued |= now;
                    (timer, now)
                })
            };
            if timer {
                // SAFETY: queued job retained by asynchronous native adapter.
                unsafe { core.schedule(Kind::Flush(true), RotorFSVolumeFlushDelayNS as u64) };
            }
            if now {
                // SAFETY: serial immediate flush, ordered before Stop under same condition.
                unsafe { core.schedule(Kind::Flush(false), 0) };
            }
        }
    }
    drop(held);
    if let Some(error) = error {
        return error.into();
    }
    if let Some(write) = write {
        // SAFETY: the caller's output; the copier consumes the box once.
        unsafe {
            *pending = Box::into_raw(Box::new(PendingWrite {
                core: ptr::from_ref(core),
                // SAFETY: the native owner is live while it calls into its core.
                owner: native::Strong::retain(core.native),
                write,
                file: owned_file,
            }))
        };
        return NativeFailure::NONE;
    }
    // SAFETY: the retained file's projection, under its own lock.
    unsafe { *attributes = core.projection(owned_file.pointer, ptr::null_mut()) };
    NativeFailure::NONE
}
/// A write's reply: native answers FSKit with the file's projection.
type WriteReply = unsafe extern "C" fn(*mut c_void, *const backend::Projection);
/// Fills the write admission placed in the buffer with its `length` bytes
/// from `data`, outside the volume's condition, then calls `reply` with
/// `context` and the file's projection, and consumes `pending`. Any thread
/// may copy, and writes admitted one after another copy at once: a batch
/// waits for its writes' copies. The write counts as admitted until `reply`
/// returns, so a stop completes only after it.
///
/// # Safety
/// `pending` came from RotorFSVolumeWrite and is consumed once; the caller
/// lends the write's length readable bytes at `data` through return, and
/// `reply` may use `context` until it returns; it may reenter the volume.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeWriteCopy(
    pending: *mut PendingWrite,
    data: *const u8,
    reply: WriteReply,
    context: *mut c_void,
) {
    let _pool = native::Pool::push();
    // SAFETY: RotorFSVolumeWrite leaked exactly this box for exactly one copy.
    let PendingWrite {
        core,
        owner,
        write,
        file,
    } = *unsafe { Box::from_raw(pending) };
    // SAFETY: the owner keeps the core alive through this call.
    let core = unsafe { &*core };
    // SAFETY: the storage holds the write's length bytes; only this copier
    // writes it, and no batch reads it before the write is filled. The Rc's
    // count is neither read nor changed outside the condition.
    unsafe { ptr::copy_nonoverlapping(data, write.storage(), write.length as usize) };
    let held = core.lock();
    write.fill();
    // Rc counts change only under the condition; a flush waiting for this
    // copy wakes.
    drop(write);
    core.notify();
    drop(held);
    // SAFETY: the retained file's projection, under its own lock.
    let attributes = unsafe { core.projection(file.pointer, ptr::null_mut()) };
    // SAFETY: the caller's reply; no lock or state borrow is held.
    unsafe { reply(context, &attributes) };
    let held = core.lock();
    // SAFETY: condition held; a stop waiting for the reply wakes.
    unsafe { core.state(|s| s.replying -= 1) };
    core.notify();
    drop(held);
    drop(file);
    // The native owner goes last.
    drop(owner);
}
/// Stops the volume: admission closes at once, and `reply` runs once every
/// operation admitted before it finished and the volume synchronized.
///
/// # Safety
/// The caller lends the core and the reply, which this call retains.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeStop(core: *const Core, reply: *mut c_void) {
    // SAFETY: owner/reply borrowed through call; stop job retains its reply.
    let core = unsafe { &*core };
    // SAFETY: native reply object live through this call.
    let reply = unsafe { core.keep(reply) };
    let held = core.lock();
    // SAFETY: admission closure and job submission under same condition.
    unsafe {
        core.state(|s| s.stopping = true);
        core.cancel_advice(None);
        core.schedule(Kind::Stop(reply), 0);
    }
    core.notify();
    drop(held);
}
/// Runs `grant`'s resume attempt on the volume's serial executor, behind every
/// operation admitted before it and ahead of every later one, unless the
/// volume is stopping, which drops it.
///
/// # Safety
/// The caller holds the native volume, which keeps `core` alive.
pub(crate) unsafe fn resume(core: *const Core, grant: crate::broker::Grant) {
    // SAFETY: the caller's contract.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: locked admission observation.
    if !unsafe { core.stopping() } {
        // SAFETY: serialized state mutation and asynchronous submission, no borrowed state.
        unsafe {
            core.state(|s| s.global += 1);
            core.schedule(Kind::Resume(Some(grant)), 0);
        }
    }
    drop(held);
}
struct Revocation {
    core: *const Core,
    owner: native::Strong,
    item: Object,
    file: Object,
    key: (u64, usize),
}
impl Core {
    /// Starts, or joins, the revocation of `item`'s cached data, whose file
    /// is `file`: `reply`, when there is one, gets ENOENT once the
    /// platform's revoke returned. The revoke runs on a foreground worker and
    /// its completion on the serial executor; a stop waits for it. Serial
    /// executor, no condition held; the caller lends the item and its file.
    unsafe fn revoke(&self, item: *mut c_void, file: *mut c_void, reply: Option<Object>) {
        let held = self.lock();
        // SAFETY: the record's identity, under the condition.
        let reference = unsafe { self.file_reference(file) };
        // SAFETY: condition held; withdraw any active read-ahead hint for the revoked file.
        unsafe { self.cancel_advice(Some(reference.identifier)) };
        let key = (reference.identifier, file as usize);
        // SAFETY: condition protects waiter membership, no callback inside
        // this borrow.
        let joined = unsafe {
            self.state(|s| {
                let joined = s.revocations.contains_key(&key);
                s.revocations.entry(key).or_default().extend(reply);
                joined
            })
        };
        drop(held);
        if joined {
            return;
        }
        let job = Box::new(Revocation {
            core: ptr::from_ref(self),
            // SAFETY: the native owner is live while it calls into its core.
            owner: unsafe { native::Strong::retain(self.native) },
            key,
            // SAFETY: native item/file are live; retain until asynchronous
            // completion.
            item: unsafe { self.keep(item) },
            // SAFETY: independently retain the record used by completion.
            file: unsafe { self.keep(file) },
        });
        // SAFETY: start_revoke consumes the job exactly once.
        unsafe { dispatch::submit_global(USER_INITIATED, Box::into_raw(job).cast(), start_revoke) };
    }
}
/// Starts, or joins, the revocation of `item`'s cached data: `reply` gets
/// ENOENT once the platform's revoke returned. The revoke runs on a
/// foreground worker and its completion on the serial executor.
///
/// # Safety
/// The caller lends the core, the item, its file and the reply, on the
/// serial executor.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeRevoke(
    core: *const Core,
    item: *mut c_void,
    file: *mut c_void,
    reply: *mut c_void,
) {
    // SAFETY: caller lends live owner, item, file and reply on serial
    // executor; the reply is retained through the eventual completion.
    unsafe {
        let core = &*core;
        core.revoke(item, file, Some(core.keep(reply)));
    }
}
unsafe extern "C" fn start_revoke(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: RotorFSVolumeRevoke leaked exactly this job.
    let job = unsafe { Box::from_raw(context.cast::<Revocation>()) };
    // SAFETY: the job's owner keeps the core alive.
    let core = unsafe { &*job.core };
    // SAFETY: the platform revoke borrows the retained owner and item.
    let revoked = unsafe {
        (core.io.cache_state)(
            core.native,
            job.item.pointer,
            RotorFSVolumeMissingItemRevoke as u32,
        )
    } == 0;
    let job = Box::into_raw(Box::new(Revoked { job: *job, revoked }));
    // SAFETY: finish_revoke consumes the completion exactly once.
    unsafe { core.submit_job(job.cast(), finish_revoke) };
}
struct Revoked {
    job: Revocation,
    revoked: bool,
}
unsafe extern "C" fn finish_revoke(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: start_revoke leaked exactly this completion.
    let Revoked { job, revoked } = *unsafe { Box::from_raw(context.cast::<Revoked>()) };
    let Revocation {
        core,
        owner,
        item,
        file,
        key,
    } = job;
    // SAFETY: the job's owner keeps the core alive through this call.
    let core = unsafe { &*core };
    let held = core.lock();
    if revoked {
        // SAFETY: retained file under condition, metadata-only setter.
        unsafe { core.set_revocation(file.pointer, RotorFSFileRevocationComplete as u64) };
    }
    // Only the Stop job, or a completion after it, may finalize the stop. A
    // completion queued ahead of the Stop job may run ahead of operations
    // admitted before the stop, which must still find the session live, so
    // it leaves finalization to the Stop job. The Stop job leaves its replies
    // queued exactly while revocations are pending, so a reply waiting there
    // says that it ran.
    // SAFETY: detach waiters before replies can reenter/start another revoke.
    let (replies, stop_waits) = unsafe {
        core.state(|s| {
            (
                s.revocations.remove(&key).unwrap_or_default(),
                !s.stop_replies.is_empty(),
            )
        })
    };
    drop(held);
    for reply in replies {
        // SAFETY: locally owned reply; reentry allowed outside lock.
        unsafe { (core.io.reply)(reply.pointer, Failure::new(libc::ENOENT).into()) };
    }
    if stop_waits {
        // SAFETY: on serial executor; all state borrows/replies ended.
        unsafe { core.finish_stop() };
    }
    drop((item, file));
    // The native owner goes last.
    drop(owner);
}
#[cfg(test)]
#[path = "volume_tests.rs"]
mod tests;
