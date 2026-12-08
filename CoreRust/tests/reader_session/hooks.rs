//! The libdispatch and libSystem calls this binary defines. Each forwards to
//! the system's definition through dlsym(RTLD_NEXT) and observes, delays or
//! fails only what a case arms; nothing here takes a lock a forwarded call
//! could need.
use crate::broker::BROKER;
use errno::{Errno, errno, set_errno};
use std::{
    cell::RefCell,
    ffi::{CStr, c_char, c_int, c_void},
    os::unix::ffi::OsStrExt,
    ptr,
    sync::{
        Condvar, Mutex,
        atomic::{AtomicI32, AtomicPtr, AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

pub(crate) type Function = unsafe extern "C" fn(*mut c_void);
unsafe extern "C" {
    fn dispatch_queue_get_label(queue: *mut c_void) -> *const c_char;
    fn dispatch_time(when: u64, delta: i64) -> u64;
    fn dispatch_retain(object: *mut c_void);
    fn dispatch_release(object: *mut c_void);
    fn dispatch_get_context(object: *mut c_void) -> *mut c_void;
    fn dispatch_async_f(queue: *mut c_void, context: *mut c_void, work: Function);
}

/// libSystem's definition of a function this binary overrides, looked up
/// once into `cache`.
fn system(cache: &AtomicPtr<c_void>, name: &CStr) -> *mut c_void {
    let mut function = cache.load(Ordering::Relaxed);
    if function.is_null() {
        // SAFETY: a terminated symbol name; RTLD_NEXT searches the images
        // loaded after this one, where libSystem defines it.
        function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
        assert!(!function.is_null(), "{name:?} is not in libSystem");
        cache.store(function, Ordering::Relaxed);
    }
    function
}
fn label(queue: *mut c_void) -> String {
    if queue.is_null() {
        return String::new();
    }
    // SAFETY: a live queue's label, which libdispatch keeps.
    let label = unsafe { dispatch_queue_get_label(queue) };
    if label.is_null() {
        String::new()
    } else {
        // SAFETY: a terminated label.
        unsafe { CStr::from_ptr(label) }
            .to_string_lossy()
            .into_owned()
    }
}

/// A counting semaphore.
pub(crate) struct Signal {
    count: Mutex<usize>,
    changed: Condvar,
}
impl Signal {
    pub(crate) const fn new() -> Self {
        Self {
            count: Mutex::new(0),
            changed: Condvar::new(),
        }
    }
    pub(crate) fn signal(&self) {
        *self.count.lock().unwrap() += 1;
        self.changed.notify_all();
    }
    /// Whether a signal arrived within `seconds`, taking it.
    pub(crate) fn wait(&self, seconds: f64) -> bool {
        let deadline = Instant::now() + Duration::from_secs_f64(seconds);
        let mut count = self.count.lock().unwrap();
        while *count == 0 {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            count = self.changed.wait_timeout(count, deadline - now).unwrap().0;
        }
        *count -= 1;
        true
    }
    /// The signals not yet taken.
    pub(crate) fn pending(&self) -> usize {
        *self.count.lock().unwrap()
    }
}
impl Default for Signal {
    fn default() -> Self {
        Self::new()
    }
}
/// A lock a thread can take in one call and give back in another.
struct Gate {
    busy: Mutex<bool>,
    changed: Condvar,
}
impl Gate {
    const fn new() -> Self {
        Self {
            busy: Mutex::new(false),
            changed: Condvar::new(),
        }
    }
    fn take(&self) {
        let mut busy = self.busy.lock().unwrap();
        while *busy {
            busy = self.changed.wait(busy).unwrap();
        }
        *busy = true;
    }
    fn give(&self) {
        *self.busy.lock().unwrap() = false;
        self.changed.notify_all();
    }
}

// MARK: Queues

/// A queue a core created, retained.
pub(crate) struct Queue(pub(crate) *mut c_void);
// SAFETY: libdispatch queues are thread-safe; this holds one reference.
unsafe impl Send for Queue {}
// SAFETY: as above.
unsafe impl Sync for Queue {}
impl Clone for Queue {
    fn clone(&self) -> Self {
        // SAFETY: a live queue this value holds.
        unsafe { dispatch_retain(self.0) };
        Self(self.0)
    }
}
impl Drop for Queue {
    fn drop(&mut self) {
        // SAFETY: the reference this value holds.
        unsafe { dispatch_release(self.0) };
    }
}
unsafe extern "C" fn nothing(_: *mut c_void) {}
unsafe extern "C" fn run(context: *mut c_void) {
    // SAFETY: `Queue::submit` leaked exactly this box for one call.
    let work = unsafe { Box::from_raw(context.cast::<Box<dyn FnOnce() + Send>>()) };
    work();
}
impl Queue {
    /// Returns once everything submitted to the queue before has run.
    pub(crate) fn fence(&self) {
        // SAFETY: a live queue and an empty work item.
        unsafe { dispatch_sync_f(self.0, ptr::null_mut(), nothing) };
    }
    /// Runs `work` on the queue after everything submitted before.
    pub(crate) fn submit(&self, work: impl FnOnce() + Send + 'static) {
        let work: Box<Box<dyn FnOnce() + Send>> = Box::new(Box::new(work));
        // SAFETY: a live queue; `run` consumes the box once.
        unsafe { dispatch_async_f(self.0, Box::into_raw(work).cast(), run) };
    }
}
pub(crate) const RESUME_QUEUE: &str = "com.dev7a.RotorFS.share-resume";
pub(crate) const WATCH_QUEUE: &str = "com.dev7a.RotorFS.share-control-watch";
pub(crate) const STREAM_QUEUE: &str = "com.dev7a.RotorFS.share-stream";

thread_local! {
    /// The RotorFS queues this thread created since the last take.
    pub(crate) static CREATED: RefCell<Vec<(String, Queue)>> = const { RefCell::new(Vec::new()) };
}
/// libdispatch's dispatch_queue_create, keeping each RotorFS queue this
/// thread creates for the reader being created.
///
/// # Safety
/// dispatch_queue_create's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_queue_create(
    name: *const c_char,
    attributes: *mut c_void,
) -> *mut c_void {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_queue_create has this signature.
    let real: unsafe extern "C" fn(*const c_char, *mut c_void) -> *mut c_void =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_queue_create")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let queue = unsafe { real(name, attributes) };
    let text = label(queue);
    if text == WATCH_QUEUE {
        // A new queue at a freed queue's address: that queue's sources are
        // gone with it.
        WATCHES
            .lock()
            .unwrap()
            .retain(|watch| watch.queue != queue.addr());
    }
    if text == RESUME_QUEUE {
        // As above: a new resume queue has scheduled no poll.
        POLLS
            .lock()
            .unwrap()
            .retain(|(polled, _)| *polled != queue.addr());
    }
    if text.starts_with("com.dev7a.RotorFS.") {
        // SAFETY: a new reference for the record.
        unsafe { dispatch_retain(queue) };
        CREATED.with(|created| created.borrow_mut().push((text, Queue(queue))));
    }
    queue
}
/// How long a failed session's resume poll waits, in milliseconds.
pub(crate) static POLL_MILLISECONDS: AtomicU64 = AtomicU64::new(20);
/// The resume polls scheduled on each resume queue since it was created,
/// by the queue's address.
static POLLS: Mutex<Vec<(usize, usize)>> = Mutex::new(Vec::new());
/// How long the latest resume poll scheduled asked to wait, in
/// milliseconds: the reader's own pace, which the hook replaces. A case
/// clears it to see the next poll's.
pub(crate) static POLL_PACE: AtomicU64 = AtomicU64::new(0);
/// The pace the latest resume poll asked for, in milliseconds.
pub(crate) fn poll_pace() -> u64 {
    POLL_PACE.load(Ordering::SeqCst)
}
/// How many resume polls have been scheduled on `queue`.
pub(crate) fn polls_scheduled(queue: &Queue) -> usize {
    POLLS
        .lock()
        .unwrap()
        .iter()
        .find(|(polled, _)| *polled == queue.0.addr())
        .map_or(0, |(_, count)| *count)
}
/// libdispatch's dispatch_after_f, counting each resume poll and running it
/// after POLL_MILLISECONDS instead of two seconds.
///
/// # Safety
/// dispatch_after_f's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_after_f(
    when: u64,
    queue: *mut c_void,
    context: *mut c_void,
    work: Function,
) {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_after_f has this signature.
    let real: unsafe extern "C" fn(u64, *mut c_void, *mut c_void, Function) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_after_f")) };
    let when = if label(queue) == RESUME_QUEUE {
        // SAFETY: relative times from now, in the clock's own units, which
        // a millisecond's gives the measure of.
        let (now, millisecond) = unsafe { (dispatch_time(0, 0), dispatch_time(0, 1_000_000)) };
        let unit = millisecond.saturating_sub(now).max(1);
        POLL_PACE.store(
            (when.saturating_sub(now) + unit / 2) / unit,
            Ordering::SeqCst,
        );
        let mut polls = POLLS.lock().unwrap();
        match polls.iter_mut().find(|(polled, _)| *polled == queue.addr()) {
            Some((_, count)) => *count += 1,
            None => polls.push((queue.addr(), 1)),
        }
        drop(polls);
        let delay = POLL_MILLISECONDS.load(Ordering::Relaxed) as i64 * 1_000_000;
        // SAFETY: a relative time from now.
        unsafe { dispatch_time(0, delay) }
    } else {
        when
    };
    // SAFETY: the caller's arguments, with the poll's time.
    unsafe { real(when, queue, context, work) }
}
/// The queue whose next synchronous call a case watches for: a reader's
/// join of its executor. It signals JOINED once.
pub(crate) static JOIN_QUEUE: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
pub(crate) static JOINED: Signal = Signal::new();
/// libdispatch's dispatch_sync_f, noting a join of the armed queue.
///
/// # Safety
/// dispatch_sync_f's contract.
#[unsafe(no_mangle)]
pub(crate) unsafe extern "C" fn dispatch_sync_f(
    queue: *mut c_void,
    context: *mut c_void,
    work: Function,
) {
    if !queue.is_null()
        && JOIN_QUEUE
            .compare_exchange(queue, ptr::null_mut(), Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    {
        JOINED.signal();
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_sync_f has this signature.
    let real: unsafe extern "C" fn(*mut c_void, *mut c_void, Function) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_sync_f")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(queue, context, work) }
}

// MARK: Control watch sources

/// A read source a reader's control watch created, as libdispatch holds it:
/// its descriptor, queue, handler and context, the events delivered and its
/// cancellations.
pub(crate) struct WatchSource {
    pub(crate) source: usize,
    pub(crate) descriptor: c_int,
    pub(crate) queue: usize,
    pub(crate) handler: Option<Function>,
    pub(crate) context: usize,
    pub(crate) events: usize,
    pub(crate) cancels: usize,
}
pub(crate) static WATCHES: Mutex<Vec<WatchSource>> = Mutex::new(Vec::new());
/// The newest watch source created on `queue`.
pub(crate) fn watch_on(queue: &Queue, read: impl FnOnce(&WatchSource)) {
    let watches = WATCHES.lock().unwrap();
    let source = watches
        .iter()
        .rev()
        .find(|watch| watch.queue == queue.0.addr())
        .expect("a watch source on the queue");
    read(source);
}
/// What every recorded source's event runs: the count, then the handler.
unsafe extern "C" fn watch_event(context: *mut c_void) {
    let handler = {
        let mut watches = WATCHES.lock().unwrap();
        let watch = watches
            .iter_mut()
            .rev()
            .find(|watch| watch.context == context.addr())
            .expect("a recorded watch context");
        watch.events += 1;
        watch.handler.expect("a recorded handler")
    };
    // SAFETY: the source's own handler and context.
    unsafe { handler(context) };
}
/// libdispatch's dispatch_source_create, recording each read source a
/// control watch queue receives.
///
/// # Safety
/// dispatch_source_create's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_source_create(
    kind: *const c_void,
    handle: usize,
    mask: usize,
    queue: *mut c_void,
) -> *mut c_void {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_source_create has this signature.
    let real: unsafe extern "C" fn(*const c_void, usize, usize, *mut c_void) -> *mut c_void =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_source_create")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let source = unsafe { real(kind, handle, mask, queue) };
    if !source.is_null() && label(queue) == WATCH_QUEUE {
        let mut watches = WATCHES.lock().unwrap();
        // A new source at a freed source's address replaces its record.
        watches.retain(|watch| watch.source != source.addr());
        watches.push(WatchSource {
            source: source.addr(),
            descriptor: handle as c_int,
            queue: queue.addr(),
            handler: None,
            context: 0,
            events: 0,
            cancels: 0,
        });
    }
    source
}
/// libdispatch's dispatch_source_set_event_handler_f, which a recorded
/// source's events reach through watch_event.
///
/// # Safety
/// dispatch_source_set_event_handler_f's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_source_set_event_handler_f(source: *mut c_void, handler: Function) {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_source_set_event_handler_f has this signature.
    let real: unsafe extern "C" fn(*mut c_void, Function) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_source_set_event_handler_f")) };
    let recorded = {
        let mut watches = WATCHES.lock().unwrap();
        match watches
            .iter_mut()
            .find(|watch| watch.source == source.addr())
        {
            Some(watch) => {
                // SAFETY: the caller's live source, whose context is set.
                watch.context = unsafe { dispatch_get_context(source) }.addr();
                watch.handler = Some(handler);
                true
            }
            None => false,
        }
    };
    // SAFETY: the caller's source, with a handler that runs the caller's.
    unsafe { real(source, if recorded { watch_event } else { handler }) }
}
/// libdispatch's dispatch_source_cancel, counting a watch source's
/// cancellation.
///
/// # Safety
/// dispatch_source_cancel's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_source_cancel(source: *mut c_void) {
    let error = errno().0;
    if let Some(watch) = WATCHES
        .lock()
        .unwrap()
        .iter_mut()
        .find(|watch| watch.source == source.addr())
    {
        watch.cancels += 1;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libdispatch's dispatch_source_cancel has this signature.
    let real: unsafe extern "C" fn(*mut c_void) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_source_cancel")) };
    set_errno(Errno(error));
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(source) }
}
/// Runs a watch source's handler as one of its events would, for an event
/// the source never delivers. The caller holds the source, which keeps its
/// context.
pub(crate) fn deliver(handler: Function, context: usize) {
    // SAFETY: the held source's handler and context.
    unsafe { handler(ptr::without_provenance_mut(context)) };
}
/// Holds a source, and with it its context.
pub(crate) struct HeldSource(*mut c_void);
// SAFETY: libdispatch objects are thread-safe; this holds one reference.
unsafe impl Send for HeldSource {}
impl HeldSource {
    pub(crate) fn new(source: usize) -> Self {
        let source = ptr::without_provenance_mut(source);
        // SAFETY: a source libdispatch still holds, retained once more.
        unsafe { dispatch_retain(source) };
        Self(source)
    }
}
impl Drop for HeldSource {
    fn drop(&mut self) {
        // SAFETY: the reference this value holds.
        unsafe { dispatch_release(self.0) };
    }
}

// MARK: Descriptors

/// The descriptor whose next dup fails, and its errno.
pub(crate) static DUP_FAULT: AtomicI32 = AtomicI32::new(-1);
pub(crate) static DUP_ERROR: AtomicI32 = AtomicI32::new(0);
/// Darwin's dup, failing once for the armed descriptor.
///
/// # Safety
/// dup's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dup(fd: c_int) -> c_int {
    if fd >= 0
        && DUP_FAULT
            .compare_exchange(fd, -1, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    {
        set_errno(Errno(DUP_ERROR.load(Ordering::SeqCst)));
        return -1;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libSystem's dup has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"dup")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(fd) }
}

/// One broker exchange at a time: connect takes it, and the request's send,
/// or a close before one, gives it back.
static EXCHANGE: Gate = Gate::new();
static EXCHANGE_CLIENT: AtomicI32 = AtomicI32::new(-1);
/// The broker handled the request of the exchange under way.
pub(crate) static HANDLED: Signal = Signal::new();
/// The descriptor whose close a case waits for; its close signals CLOSED.
pub(crate) static CLOSE_WATCH: AtomicI32 = AtomicI32::new(-1);
pub(crate) static CLOSED: Signal = Signal::new();

fn broker_address(address: *const libc::sockaddr, length: libc::socklen_t) -> bool {
    let Some(broker) = BROKER.get() else {
        return false;
    };
    if address.is_null() || (length as usize) < 2 {
        return false;
    }
    // SAFETY: the caller's address of at least its family.
    if c_int::from(unsafe { (*address).sa_family }) != libc::AF_UNIX {
        return false;
    }
    // SAFETY: a Unix address the caller sized as one.
    let path = unsafe { &(*address.cast::<libc::sockaddr_un>()).sun_path };
    let prefix = broker.container.as_os_str().as_bytes();
    path.iter()
        .take(prefix.len())
        .map(|b| *b as u8)
        .eq(prefix.iter().copied())
}
/// Darwin's connect, taking the exchange for a broker socket.
///
/// # Safety
/// connect's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn connect(
    fd: c_int,
    address: *const libc::sockaddr,
    length: libc::socklen_t,
) -> c_int {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libSystem's connect has this signature.
    let real: unsafe extern "C" fn(c_int, *const libc::sockaddr, libc::socklen_t) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"connect")) };
    let exchange = broker_address(address, length);
    if exchange {
        EXCHANGE.take();
        EXCHANGE_CLIENT.store(fd, Ordering::SeqCst);
    }
    // SAFETY: the caller's arguments, forwarded unchanged.
    let result = unsafe { real(fd, address, length) };
    if exchange && result != 0 {
        let saved = errno();
        EXCHANGE_CLIENT.store(-1, Ordering::SeqCst);
        EXCHANGE.give();
        set_errno(saved);
    }
    result
}
/// The descriptor whose next send moves the sending thread's raw clock a
/// minute ahead, once the bytes are on their way: a case arms it to let a
/// deadline its reader set before that send pass.
pub(crate) static JUMP_AFTER_SEND: AtomicI32 = AtomicI32::new(-1);
/// Darwin's send; a broker request's returns once the broker handled it.
///
/// # Safety
/// send's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn send(fd: c_int, bytes: *const c_void, count: usize, flags: c_int) -> isize {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libSystem's send has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(&REAL, c"send")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let result = unsafe { real(fd, bytes, count, flags) };
    if fd >= 0
        && JUMP_AFTER_SEND
            .compare_exchange(fd, -1, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    {
        JUMPED.store(this_thread(), Ordering::SeqCst);
    }
    if fd >= 0 && result == count as isize && EXCHANGE_CLIENT.load(Ordering::SeqCst) == fd {
        let saved = errno();
        assert!(HANDLED.wait(10.0), "the broker handled the request");
        EXCHANGE_CLIENT.store(-1, Ordering::SeqCst);
        EXCHANGE.give();
        set_errno(saved);
    }
    result
}
/// Darwin's close, giving back an exchange its reader abandoned and noting
/// a watched descriptor's close.
///
/// # Safety
/// close's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn close(fd: c_int) -> c_int {
    if fd >= 0
        && EXCHANGE_CLIENT
            .compare_exchange(fd, -1, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    {
        EXCHANGE.give();
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libSystem's close has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"close")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    let result = unsafe { real(fd) };
    if fd >= 0
        && CLOSE_WATCH
            .compare_exchange(fd, -1, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
    {
        let saved = errno();
        CLOSED.signal();
        set_errno(saved);
    }
    result
}

// MARK: The raw clock

/// The thread whose CLOCK_MONOTONIC_RAW reads a minute ahead, or zero, and
/// the readings it took that way.
pub(crate) static JUMPED: AtomicUsize = AtomicUsize::new(0);
pub(crate) static JUMPS: AtomicUsize = AtomicUsize::new(0);
pub(crate) fn this_thread() -> usize {
    // SAFETY: a query of the calling thread.
    unsafe { libc::pthread_self() as usize }
}
/// Darwin's clock_gettime. Every clock read in this binary comes through
/// here, Rust's own included, so nothing here may wait.
///
/// # Safety
/// clock_gettime's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn clock_gettime(clock: libc::clockid_t, value: *mut libc::timespec) -> c_int {
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    // SAFETY: libSystem's clock_gettime has this signature.
    let real: unsafe extern "C" fn(libc::clockid_t, *mut libc::timespec) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"clock_gettime")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let result = unsafe { real(clock, value) };
    let jumped = JUMPED.load(Ordering::Relaxed);
    if result == 0 && clock == libc::CLOCK_MONOTONIC_RAW && jumped != 0 && jumped == this_thread() {
        // SAFETY: the caller's record, which the call filled.
        unsafe { (*value).tv_sec += 60 };
        JUMPS.fetch_add(1, Ordering::Relaxed);
    }
    result
}
