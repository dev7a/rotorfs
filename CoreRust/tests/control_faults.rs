//! The control owner over real socketpairs, under Darwin faults a live socket
//! does not produce on demand. This binary defines read, write, recv, send,
//! poll, dup, shutdown, close and clock_gettime itself, so the static linker
//! binds every call in it to these definitions, the owner's and std's alike.
//! Each forwards to libSystem's through dlsym(RTLD_NEXT); for the one
//! descriptor a case watches it also counts the call and applies what the
//! case scripted: an interrupted, would-block, short, failed or overlong
//! transfer, a poll's result and events, a real poll that waits without a
//! timeout, a failed dup, a call held until the case releases it, and
//! CLOCK_MONOTONIC_RAW reading as the case says; it also notes how many bytes
//! each transfer was offered or asked for, and signals when a real poll of
//! that descriptor begins. A case's socket is blocking, or non-blocking as
//! the broker hands its sockets over, which makes a write into a full socket
//! wait for room in poll. The control module is compiled in from its source,
//! so the library carries no test entry point. Cases run one after another
//! on the main thread; only the lifetime and wake cases add threads, and
//! they touch only their descriptor.
use errno::{Errno, set_errno};
use std::{
    collections::VecDeque,
    ffi::{CStr, c_int, c_void},
    io::{Read, Write},
    os::{
        fd::{AsFd, AsRawFd, FromRawFd, IntoRawFd, OwnedFd},
        unix::net::UnixStream,
    },
    sync::{
        Arc, Condvar, Mutex, MutexGuard,
        atomic::{AtomicU64, Ordering},
        mpsc,
    },
    time::Duration,
};

#[allow(dead_code)]
#[path = "../src/control.rs"]
mod control;
use control::{Control, SOCKET_TIMEOUT_SECONDS, create, monotonic, set_nonblocking};

/// How long a case waits for a transfer to reach a call or to end before it
/// fails instead of hanging.
const STALL: Duration = Duration::from_secs(60);

/// What one transfer call on the watched descriptor does.
#[derive(Clone, Copy, Debug)]
enum Step {
    /// Fails with this errno, which may be 0 or -1, moving nothing.
    Fail(c_int),
    /// Moves at most this many bytes through the real call.
    Short(usize),
    /// Returns this count without touching the socket.
    Claim(isize),
}
/// What one poll of the watched descriptor does.
#[derive(Clone, Copy, Debug)]
enum Probe {
    /// Fails with this errno.
    Fail(c_int),
    /// The real poll.
    Real,
    /// Answers this ready count and these events.
    Answer(c_int, c_int),
}
/// The call a hold parks.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Held {
    Read,
    Recv,
    Dup,
    /// A real poll, before it begins.
    Poll,
}
/// Which call a transfer was, with its flags.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Read,
    Write,
    Recv(c_int),
    Send(c_int),
}
#[derive(Default)]
struct Script {
    fd: Option<c_int>,
    steps: VecDeque<Step>,
    probes: VecDeque<Probe>,
    kinds: Vec<Kind>,
    /// How many bytes each transfer call was offered or asked for.
    lengths: Vec<usize>,
    polls: usize,
    timeout: c_int,
    dup_error: Option<c_int>,
    shutdowns: usize,
    closes: usize,
    /// A real poll waits without a timeout, whatever the call asked for, so
    /// only the descriptor's own events end it.
    unbounded: bool,
    /// Hold the next such call of the descriptor until released.
    hold: Option<Held>,
}
static SCRIPT: Mutex<Option<Script>> = Mutex::new(None);
/// The raw monotonic clock's reading while a case fakes it, as the bits of
/// its seconds, or REAL. clock_gettime reads it without a lock, so a thread
/// that holds the script never turns the case's clock back into the real
/// one.
static NOW: AtomicU64 = AtomicU64::new(REAL);
/// NOW while the clock is the real one: a NaN, which no case's clock reads.
const REAL: u64 = u64::MAX;
/// Makes CLOCK_MONOTONIC_RAW read `now` seconds, or the real clock again.
fn clock(now: Option<f64>) {
    NOW.store(now.map_or(REAL, f64::to_bits), Ordering::SeqCst);
}
/// Whether a held call has entered and whether the case released it.
static HELD: (Mutex<(bool, bool)>, Condvar) = (Mutex::new((false, false)), Condvar::new());
/// Whether a real poll of the watched descriptor has begun since the case
/// cleared it.
static POLLING: (Mutex<bool>, Condvar) = (Mutex::new(false), Condvar::new());

fn script() -> MutexGuard<'static, Option<Script>> {
    SCRIPT.lock().unwrap_or_else(|e| e.into_inner())
}
fn with<R>(call: impl FnOnce(&mut Script) -> R) -> R {
    call(script().get_or_insert_with(Script::default))
}
/// What the overrides observed so far, copied out so a failed assertion
/// never panics with the script locked: the panic's own output goes through
/// write, which reads the script.
#[derive(Clone, Debug)]
struct Seen {
    kinds: Vec<Kind>,
    polls: usize,
    timeout: c_int,
    shutdowns: usize,
    closes: usize,
}
fn seen() -> Seen {
    with(|s| Seen {
        kinds: s.kinds.clone(),
        polls: s.polls,
        timeout: s.timeout,
        shutdowns: s.shutdowns,
        closes: s.closes,
    })
}
fn watched(fd: c_int) -> bool {
    fd >= 0 && script().as_ref().is_some_and(|s| s.fd == Some(fd))
}
/// libSystem's definition of a function this binary overrides.
fn system(name: &CStr) -> *mut c_void {
    // SAFETY: a terminated symbol name; RTLD_NEXT searches the images loaded
    // after this one, where libSystem defines it.
    let function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
    assert!(!function.is_null(), "{name:?} is not in libSystem");
    function
}
/// Blocks the call `call` until the case releases it, if the case holds it.
fn hold(call: Held) {
    let held = with(|s| {
        let held = s.hold == Some(call);
        if held {
            s.hold = None;
        }
        held
    });
    if !held {
        return;
    }
    let (state, changed) = &HELD;
    let mut state = state.lock().unwrap();
    state.0 = true;
    changed.notify_all();
    while !state.1 {
        state = changed.wait(state).unwrap();
    }
}
/// A watched transfer: the scripted step, or the real call through `real`
/// for at most `count` bytes.
fn transfer(kind: Kind, count: usize, real: impl FnOnce(usize) -> isize) -> isize {
    let step = with(|s| {
        s.kinds.push(kind);
        s.lengths.push(count);
        s.steps.pop_front()
    });
    match kind {
        Kind::Read => hold(Held::Read),
        Kind::Recv(_) => hold(Held::Recv),
        Kind::Write | Kind::Send(_) => {}
    }
    match step {
        None => real(count),
        Some(Step::Short(most)) => real(count.min(most)),
        Some(Step::Fail(error)) => {
            set_errno(Errno(error));
            -1
        }
        Some(Step::Claim(result)) => result,
    }
}

/// # Safety
/// read's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn read(fd: c_int, bytes: *mut c_void, count: usize) -> isize {
    // SAFETY: libSystem's read has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize) -> isize =
        unsafe { std::mem::transmute(system(c"read")) };
    if !watched(fd) {
        // SAFETY: the caller's arguments, forwarded unchanged.
        return unsafe { real(fd, bytes, count) };
    }
    // SAFETY: as above, with at most the caller's count.
    transfer(Kind::Read, count, |count| unsafe { real(fd, bytes, count) })
}
/// # Safety
/// write's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn write(fd: c_int, bytes: *const c_void, count: usize) -> isize {
    // SAFETY: libSystem's write has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize) -> isize =
        unsafe { std::mem::transmute(system(c"write")) };
    if !watched(fd) {
        // SAFETY: the caller's arguments, forwarded unchanged.
        return unsafe { real(fd, bytes, count) };
    }
    // SAFETY: as above, with at most the caller's count.
    transfer(Kind::Write, count, |count| unsafe {
        real(fd, bytes, count)
    })
}
/// # Safety
/// recv's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn recv(fd: c_int, bytes: *mut c_void, count: usize, flags: c_int) -> isize {
    // SAFETY: libSystem's recv has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(c"recv")) };
    if !watched(fd) {
        // SAFETY: the caller's arguments, forwarded unchanged.
        return unsafe { real(fd, bytes, count, flags) };
    }
    // SAFETY: as above, with at most the caller's count.
    transfer(Kind::Recv(flags), count, |count| unsafe {
        real(fd, bytes, count, flags)
    })
}
/// # Safety
/// send's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn send(fd: c_int, bytes: *const c_void, count: usize, flags: c_int) -> isize {
    // SAFETY: libSystem's send has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(c"send")) };
    if !watched(fd) {
        // SAFETY: the caller's arguments, forwarded unchanged.
        return unsafe { real(fd, bytes, count, flags) };
    }
    // SAFETY: as above, with at most the caller's count.
    transfer(Kind::Send(flags), count, |count| unsafe {
        real(fd, bytes, count, flags)
    })
}
/// # Safety
/// poll's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn poll(fds: *mut libc::pollfd, count: libc::nfds_t, timeout: c_int) -> c_int {
    // SAFETY: libSystem's poll has this signature.
    let real: unsafe extern "C" fn(*mut libc::pollfd, libc::nfds_t, c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"poll")) };
    // SAFETY: the caller's live records.
    if count != 1 || !watched(unsafe { (*fds).fd }) {
        // SAFETY: the caller's arguments, forwarded unchanged.
        return unsafe { real(fds, count, timeout) };
    }
    let (probe, unbounded) = with(|s| {
        s.polls += 1;
        s.timeout = timeout;
        (s.probes.pop_front(), s.unbounded)
    });
    match probe.unwrap_or(Probe::Real) {
        Probe::Real => {
            hold(Held::Poll);
            let (polling, changed) = &POLLING;
            *polling.lock().unwrap_or_else(|e| e.into_inner()) = true;
            changed.notify_all();
            let timeout = if unbounded { -1 } else { timeout };
            // SAFETY: the caller's arguments, with the scripted timeout.
            unsafe { real(fds, count, timeout) }
        }
        Probe::Fail(error) => {
            set_errno(Errno(error));
            -1
        }
        Probe::Answer(ready, events) => {
            // SAFETY: the caller's one live record.
            unsafe { (*fds).revents = events as i16 };
            ready
        }
    }
}
/// # Safety
/// dup's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dup(fd: c_int) -> c_int {
    // SAFETY: libSystem's dup has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int = unsafe { std::mem::transmute(system(c"dup")) };
    if watched(fd) {
        hold(Held::Dup);
        if let Some(error) = with(|s| s.dup_error.take()) {
            set_errno(Errno(error));
            return -1;
        }
    }
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(fd) }
}
/// # Safety
/// shutdown's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn shutdown(fd: c_int, how: c_int) -> c_int {
    if watched(fd) {
        with(|s| s.shutdowns += 1);
    }
    // SAFETY: libSystem's shutdown has this signature.
    let real: unsafe extern "C" fn(c_int, c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"shutdown")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, how) }
}
/// # Safety
/// close's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn close(fd: c_int) -> c_int {
    if watched(fd) {
        with(|s| s.closes += 1);
    }
    // SAFETY: libSystem's close has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"close")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(fd) }
}
/// # Safety
/// clock_gettime's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn clock_gettime(clock: libc::clockid_t, value: *mut libc::timespec) -> c_int {
    let now = NOW.load(Ordering::SeqCst);
    if clock == libc::CLOCK_MONOTONIC_RAW && now != REAL {
        let now = f64::from_bits(now);
        // SAFETY: the caller's exclusive output record.
        unsafe {
            (*value).tv_sec = now.trunc() as libc::time_t;
            (*value).tv_nsec = (now.fract() * 1e9) as libc::c_long;
        }
        return 0;
    }
    // SAFETY: libSystem's clock_gettime has this signature.
    let real: unsafe extern "C" fn(libc::clockid_t, *mut libc::timespec) -> c_int =
        unsafe { std::mem::transmute(system(c"clock_gettime")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(clock, value) }
}

/// A case: an owner of one end of a socketpair, watched, and its peer.
struct Case {
    control: Option<Box<Control>>,
    fd: c_int,
    peer: UnixStream,
}
impl Case {
    fn new() -> Self {
        Self::pair(false)
    }
    /// A case whose socket is non-blocking, as the broker's are.
    fn nonblocking() -> Self {
        Self::pair(true)
    }
    fn pair(nonblocking: bool) -> Self {
        let (local, peer) = UnixStream::pair().unwrap();
        local.set_nonblocking(nonblocking).unwrap();
        let fd = local.into_raw_fd();
        *script() = Some(Script {
            fd: Some(fd),
            ..Script::default()
        });
        clock(None);
        Self {
            control: create(fd),
            fd,
            peer,
        }
    }
    fn control(&self) -> &Control {
        self.control.as_deref().unwrap()
    }
    fn io(&self, bytes: &mut [u8], writing: bool, deadline: Option<f64>) -> c_int {
        // SAFETY: an exclusive initialized slice, live through the call.
        unsafe {
            self.control()
                .transfer(bytes.as_mut_ptr(), bytes.len(), writing, deadline)
        }
    }
    /// Drops the owner: it shuts the socket down and closes it once.
    fn finish(mut self) {
        self.control.take();
        let s = seen();
        assert!(s.closes == 1 && s.shutdowns >= 1);
        // SAFETY: observes the closed number without taking it.
        assert!(unsafe { libc::fcntl(self.fd, libc::F_GETFD) } < 0);
        *script() = None;
        clock(None);
    }
}
/// Fills the non-blocking socket `fd` until a send finds no room. The sends
/// go through a duplicate, which shares the socket and its flags but is not
/// watched, so the case sees none of them.
fn fill(fd: c_int) {
    // SAFETY: dup of the case's open descriptor.
    let duplicate = unsafe { libc::dup(fd) };
    assert!(duplicate >= 0);
    // SAFETY: the duplicate this case now owns.
    let duplicate = unsafe { OwnedFd::from_raw_fd(duplicate) };
    let chunk = [0x5a_u8; 64 * 1024];
    loop {
        // SAFETY: a live descriptor and initialized bytes.
        let sent = unsafe {
            libc::send(
                duplicate.as_raw_fd(),
                chunk.as_ptr().cast(),
                chunk.len(),
                libc::MSG_NOSIGNAL,
            )
        };
        if sent < 0 {
            assert_eq!(errno::errno().0, libc::EAGAIN);
            return;
        }
    }
}
/// Writes `length` bytes through `owner` on a thread of its own, which
/// answers the transfer's code on the channel unless the case stopped
/// waiting.
fn writer(
    owner: &Arc<Control>,
    length: usize,
    deadline: Option<f64>,
) -> (std::thread::JoinHandle<()>, mpsc::Receiver<c_int>) {
    let worker = Arc::clone(owner);
    let (sender, ended) = mpsc::channel();
    let job = std::thread::spawn(move || {
        let mut bytes = vec![0x3c_u8; length];
        // SAFETY: a local buffer, live through the call.
        let code = unsafe { worker.transfer(bytes.as_mut_ptr(), length, true, deadline) };
        let _ = sender.send(code);
    });
    (job, ended)
}
/// Waits for the held call to enter, failing at the case's bound.
fn await_held(what: &str) {
    let (state, changed) = &HELD;
    let state = state.lock().unwrap();
    let (state, _) = changed
        .wait_timeout_while(state, STALL, |state| !state.0)
        .unwrap();
    assert!(state.0, "{what} never reached its held call");
}
/// Lets the held call go on.
fn release_held() {
    let (state, changed) = &HELD;
    state.lock().unwrap().1 = true;
    changed.notify_all();
}
/// Waits for a real poll of the watched descriptor to begin, failing at the
/// case's bound.
fn await_polling(what: &str) {
    let (polling, changed) = &POLLING;
    let polling = polling.lock().unwrap();
    let (polling, _) = changed
        .wait_timeout_while(polling, STALL, |polling| !*polling)
        .unwrap();
    assert!(*polling, "{what} did not wait in poll");
}

fn short_interrupted_io_and_each_mode_s_calls() {
    let payload = [17u8, 18, 19, 20, 21];
    for writing in [false, true] {
        // Untimed: recv with MSG_DONTWAIT, which finds the bytes there, or
        // send with MSG_NOSIGNAL, which finds room, retried through EINTR and
        // short counts. A call that answers short has emptied or filled the
        // socket as far as the transfer knows, so the next one waits in poll
        // first, which finds the rest, or room, at once.
        let mut c = Case::new();
        with(|s| {
            s.steps = VecDeque::from([Step::Fail(libc::EINTR), Step::Short(2), Step::Short(3)]);
        });
        let mut bytes = [0xa5, 0, 0, 0, 0, 0, 0xa5];
        if writing {
            bytes[1..6].copy_from_slice(&payload);
        } else {
            c.peer.write_all(&payload).unwrap();
        }
        assert_eq!(c.io(&mut bytes[1..6], writing, None), 0);
        assert!(!c.control().transport_failed());
        assert_eq!(bytes, [0xa5, 17, 18, 19, 20, 21, 0xa5]);
        if writing {
            let mut sent = [0; 5];
            c.peer.read_exact(&mut sent).unwrap();
            assert_eq!(sent, payload);
        }
        let kind = if writing {
            Kind::Send(libc::MSG_NOSIGNAL)
        } else {
            Kind::Recv(libc::MSG_DONTWAIT)
        };
        let s = seen();
        assert_eq!((s.kinds.as_slice(), s.polls), (&[kind; 3][..], 1));
        c.finish();
        // Timed: a write sends with MSG_NOSIGNAL and a read receives with
        // MSG_DONTWAIT, and each polls when it finds no room or nothing.
        // Each is retried through EINTR, EAGAIN and short counts.
        let mut c = Case::new();
        clock(Some(0.0));
        with(|s| {
            s.probes = VecDeque::from([Probe::Fail(libc::EINTR)]);
            s.steps = VecDeque::from([
                Step::Fail(libc::EAGAIN),
                Step::Short(2),
                Step::Fail(libc::EINTR),
                Step::Short(3),
            ]);
        });
        let mut bytes = payload;
        if !writing {
            bytes = [0; 5];
            c.peer.write_all(&payload).unwrap();
        }
        assert_eq!(c.io(&mut bytes, writing, Some(0.01)), 0);
        assert_eq!(bytes, payload);
        assert!(!c.control().transport_failed());
        let kind = if writing {
            Kind::Send(libc::MSG_NOSIGNAL)
        } else {
            Kind::Recv(libc::MSG_DONTWAIT)
        };
        let s = seen();
        assert_eq!(s.kinds, [kind; 4]);
        // Each polls after its would-block and after its short count; 10 ms
        // rounds up to an 11 ms timeout.
        assert_eq!((s.polls, s.timeout), (2, 11));
        c.finish();
    }
}

fn transfer_failures_end_the_transport() {
    // An untimed read: end of file, an overlong count, errors and errno
    // values that are not errors.
    for (step, expected) in [
        (Step::Claim(0), libc::ECONNRESET),
        (Step::Claim(9), libc::EIO),
        (Step::Fail(libc::EPIPE), libc::EPIPE),
        (Step::Fail(-1), libc::EIO),
        (Step::Fail(0), libc::EIO),
    ] {
        let c = Case::new();
        with(|s| s.steps.push_back(step));
        assert_eq!(c.io(&mut [0; 8], false, None), expected, "{step:?}");
        assert!(c.control().transport_failed());
        c.finish();
    }
    // An untimed read that finds nothing waits in poll for the socket
    // timeout, as SO_RCVTIMEO would bound a blocking read(2), and a wake with
    // nothing to read waits again. The timeout's expiry is EAGAIN, as a
    // blocking read's would be.
    let c = Case::new();
    with(|s| {
        s.steps.push_back(Step::Fail(libc::EAGAIN));
        s.probes = VecDeque::from([
            Probe::Answer(1, c_int::from(libc::POLLIN)),
            Probe::Answer(0, 0),
        ]);
    });
    assert_eq!(c.io(&mut [0; 8], false, None), libc::EAGAIN);
    assert!(c.control().transport_failed());
    let s = seen();
    assert_eq!(s.kinds, [Kind::Recv(libc::MSG_DONTWAIT); 2]);
    assert_eq!((s.polls, s.timeout), (2, SOCKET_TIMEOUT_SECONDS * 1000));
    c.finish();
    // A recv that answered short emptied the socket, so the next wait comes
    // before any recv: one that expires leaves the first recv the only one.
    for (deadline, expected, timeout) in [
        (None, libc::EAGAIN, SOCKET_TIMEOUT_SECONDS * 1000),
        (Some(1.0), libc::ETIMEDOUT, 1001),
    ] {
        let mut c = Case::new();
        c.peer.write_all(&[7]).unwrap();
        clock(Some(0.0));
        with(|s| s.probes.push_back(Probe::Answer(0, 0)));
        let mut bytes = [0; 8];
        assert_eq!(c.io(&mut bytes, false, deadline), expected);
        assert_eq!(bytes[0], 7);
        assert!(c.control().transport_failed());
        let s = seen();
        assert_eq!(s.kinds, [Kind::Recv(libc::MSG_DONTWAIT)]);
        assert_eq!((s.polls, s.timeout), (1, timeout));
        c.finish();
    }
    // An untimed write that moves nothing is an I/O error; a timed one is
    // the peer's reset.
    for (deadline, expected) in [(None, libc::EIO), (Some(1e9), libc::ECONNRESET)] {
        let c = Case::new();
        with(|s| s.steps.push_back(Step::Claim(0)));
        assert_eq!(c.io(&mut [1], true, deadline), expected);
        assert!(c.control().transport_failed());
        c.finish();
    }
    // Timed: an expired poll and a failed poll after a read that found
    // nothing, and a deadline already past (no transfer and no poll).
    for (probe, now, expected) in [
        (Some(Probe::Answer(0, 0)), 0.0, libc::ETIMEDOUT),
        (Some(Probe::Fail(libc::EBADF)), 0.0, libc::EBADF),
        (None, 2.0, libc::ETIMEDOUT),
    ] {
        let c = Case::new();
        clock(Some(now));
        with(|s| s.probes.extend(probe));
        assert_eq!(c.io(&mut [0], false, Some(1.0)), expected);
        assert!(c.control().transport_failed());
        let s = seen();
        let tried = usize::from(probe.is_some());
        assert_eq!((s.kinds.len(), s.polls), (tried, tried));
        c.finish();
    }
    // Invalid storage and deadlines touch nothing and fail nothing.
    let c = Case::new();
    let mut byte = 0;
    // SAFETY: each invalid pointer, length or deadline is refused before use.
    unsafe {
        for (bytes, length, deadline) in [
            (std::ptr::null_mut(), 1, None),
            (&raw mut byte, 0, None),
            (&raw mut byte, usize::MAX, None),
            (&raw mut byte, 1, Some(f64::NAN)),
            (&raw mut byte, 1, Some(f64::INFINITY)),
        ] {
            assert_eq!(
                c.control().transfer(bytes, length, false, deadline),
                libc::EINVAL
            );
        }
    }
    assert!(!c.control().transport_failed());
    with(|s| {
        assert!(s.kinds.is_empty() && s.polls == 0);
        s.probes.push_back(Probe::Answer(0, 0));
    });
    clock(Some(0.0));
    // A distant deadline saturates the poll timeout.
    assert_eq!(c.io(&mut [0], false, Some(1e100)), libc::ETIMEDOUT);
    assert_eq!(seen().timeout, c_int::MAX);
    c.finish();
}

fn probes_cancellation_and_duplicates() {
    for (index, events) in [
        0,
        libc::POLLIN,
        libc::POLLHUP,
        libc::POLLERR,
        libc::POLLNVAL,
    ]
    .into_iter()
    .enumerate()
    {
        let c = Case::new();
        with(|s| {
            s.probes
                .push_back(Probe::Answer(c_int::from(index != 0), c_int::from(events)))
        });
        let p = c.control().inspect();
        assert_eq!(
            (p.open, p.pending, p.error),
            (
                index < 2,
                index != 0,
                if index < 2 { 0 } else { libc::ECONNRESET }
            )
        );
        assert_eq!(seen().timeout, 0);
        assert!(!c.control().transport_failed());
        c.finish();
    }
    for interrupted in [false, true] {
        let c = Case::new();
        with(|s| {
            s.probes.push_back(Probe::Fail(if interrupted {
                libc::EINTR
            } else {
                libc::EBADF
            }))
        });
        let p = c.control().inspect();
        assert_eq!((p.open, p.pending), (interrupted, !interrupted));
        c.finish();
    }
    // The real socket: idle, then an unread byte, then the peer's end.
    let mut c = Case::new();
    let p = c.control().inspect();
    assert_eq!((p.open, p.pending, p.error), (true, false, 0));
    c.peer.write_all(&[1]).unwrap();
    let p = c.control().inspect();
    assert_eq!((p.open, p.pending, p.error), (true, true, 0));
    let mut byte = [0];
    assert_eq!(c.io(&mut byte, false, None), 0);
    c.peer.shutdown(std::net::Shutdown::Both).unwrap();
    let p = c.control().inspect();
    assert_eq!(
        (p.open, p.pending, p.error),
        (false, true, libc::ECONNRESET)
    );
    c.finish();
    // Duplicates are independent descriptors; a failed dup reports its errno.
    let c = Case::new();
    let duplicate = c.control().duplicate().unwrap();
    assert_ne!(duplicate, c.fd);
    // SAFETY: the duplicate this case owns.
    drop(unsafe { OwnedFd::from_raw_fd(duplicate) });
    for (injected, expected) in [(libc::EMFILE, libc::EMFILE), (0, libc::EIO)] {
        with(|s| s.dup_error = Some(injected));
        assert_eq!(c.control().duplicate(), Err(expected));
    }
    // Cancel shuts down without closing; invalidate closes once; later
    // operations find no socket.
    c.control().cancel();
    let s = seen();
    assert_eq!((s.shutdowns, s.closes), (1, 0));
    c.control().invalidate();
    let s = seen();
    assert_eq!((s.shutdowns, s.closes), (2, 1));
    c.control().invalidate();
    c.control().cancel();
    assert_eq!(c.control().duplicate(), Err(libc::ECANCELED));
    let p = c.control().inspect();
    assert_eq!((p.open, p.pending, p.error), (false, true, libc::ECANCELED));
    assert_eq!(c.io(&mut [0], false, None), libc::EINVAL);
    assert!(!c.control().transport_failed());
    assert!(seen().kinds.is_empty());
    c.finish();
}

fn mark_failed_classifies_transport_loss() {
    // An RDMA wait that saw this channel end records transport loss, as a
    // failed read or write on it would, without touching the descriptor.
    let c = Case::new();
    assert!(!c.control().transport_failed());
    c.control().mark_failed();
    assert!(c.control().transport_failed());
    let s = seen();
    assert!(s.kinds.is_empty() && s.polls == 0 && s.shutdowns == 0);
    c.finish();
}

fn concurrent_invalidation_keeps_borrowed_fd_until_io_and_dup_finish() {
    for invalidate in [false, true] {
        for duplicate in [false, true] {
            *HELD.0.lock().unwrap() = (false, false);
            let mut c = Case::new();
            let held = if duplicate { Held::Dup } else { Held::Recv };
            with(|s| s.hold = Some(held));
            let owner: Arc<Control> = Arc::from(c.control.take().unwrap());
            let worker = Arc::clone(&owner);
            let job = std::thread::spawn(move || {
                if duplicate {
                    worker.duplicate().unwrap()
                } else {
                    let mut byte = [0u8];
                    // SAFETY: a one-byte local buffer, live through the call.
                    unsafe { worker.transfer(byte.as_mut_ptr(), 1, false, None) }
                }
            });
            await_held("the transfer or duplicate");
            if invalidate {
                std::thread::scope(|scope| {
                    for _ in 0..8 {
                        scope.spawn(|| {
                            for _ in 0..100 {
                                owner.invalidate();
                            }
                        });
                    }
                });
            } else {
                owner.cancel();
            }
            // The held call's lease keeps the descriptor open.
            let s = seen();
            assert_eq!((s.shutdowns, s.closes), (1, 0));
            assert!(!owner.transport_failed());
            assert_eq!(c.peer.read(&mut [0]).unwrap(), 0);
            let replacement = std::fs::File::open("/dev/null").unwrap();
            assert_ne!(replacement.as_raw_fd(), c.fd);
            release_held();
            let result = job.join().unwrap();
            if duplicate {
                assert_ne!(result, c.fd);
                // SAFETY: a successful duplicate is one independently owned socket.
                let mut socket = unsafe { UnixStream::from_raw_fd(result) };
                assert_eq!(socket.read(&mut [0]).unwrap(), 0);
            } else {
                assert_eq!(result, libc::ECONNRESET);
            }
            assert_eq!(owner.transport_failed(), !duplicate);
            if !invalidate {
                assert_eq!(seen().closes, 0);
                owner.invalidate();
            }
            assert_eq!(seen().closes, 1);
            // The number is now free for reuse; the owner never closes it again.
            // SAFETY: duplicates /dev/null onto the closed number this case reserved.
            assert_eq!(unsafe { libc::dup2(replacement.as_raw_fd(), c.fd) }, c.fd);
            owner.invalidate();
            owner.cancel();
            drop(owner);
            assert_eq!(seen().closes, 1);
            // SAFETY: observes the recycled number without taking it.
            assert!(unsafe { libc::fcntl(c.fd, libc::F_GETFD) } >= 0);
            *script() = None;
            // SAFETY: this case owns exactly the descriptor dup2 created.
            drop(unsafe { OwnedFd::from_raw_fd(c.fd) });
        }
    }
}

/// An untimed read of an empty socket never sleeps in read(2), where macOS
/// can leave a thread unwoken by a shutdown: it waits in poll, which wakes for
/// the peer's shutdown and for its own descriptor's. The case holds any
/// read(2) of the descriptor and never releases it, so a transfer that slept
/// there would never reach poll, and the case would fail at its bound. The
/// poll asks for the socket timeout and waits without one, so only the
/// shutdown ends it, however late it comes.
fn untimed_reads_wait_in_poll_and_never_in_read() {
    for own in [false, true] {
        *HELD.0.lock().unwrap() = (false, false);
        *POLLING.0.lock().unwrap() = false;
        let mut c = Case::new();
        with(|s| {
            s.hold = Some(Held::Read);
            s.unbounded = true;
        });
        let owner: Arc<Control> = Arc::from(c.control.take().unwrap());
        let worker = Arc::clone(&owner);
        let (sender, ended) = mpsc::channel();
        let job = std::thread::spawn(move || {
            let mut byte = [0u8];
            // SAFETY: a one-byte local buffer, live through the call.
            let code = unsafe { worker.transfer(byte.as_mut_ptr(), 1, false, None) };
            // The case may have stopped waiting.
            let _ = sender.send(code);
        });
        {
            let (polling, changed) = &POLLING;
            let polling = polling.lock().unwrap();
            let (polling, _) = changed
                .wait_timeout_while(polling, STALL, |polling| !*polling)
                .unwrap();
            assert!(*polling, "the untimed read did not wait in poll");
        }
        let s = seen();
        assert_eq!(s.kinds, [Kind::Recv(libc::MSG_DONTWAIT)]);
        assert_eq!(s.timeout, SOCKET_TIMEOUT_SECONDS * 1000);
        if own {
            owner.cancel();
        } else {
            c.peer.shutdown(std::net::Shutdown::Both).unwrap();
        }
        let code = ended
            .recv_timeout(STALL)
            .expect("the read did not end at the shutdown");
        job.join().unwrap();
        assert_eq!(code, libc::ECONNRESET, "own {own}");
        assert!(owner.transport_failed());
        assert!(!HELD.0.lock().unwrap().0, "the transfer slept in read(2)");
        let s = seen();
        assert!(s.kinds.len() >= 2);
        assert!(
            s.kinds
                .iter()
                .all(|&kind| kind == Kind::Recv(libc::MSG_DONTWAIT)),
            "{:?}",
            s.kinds
        );
        drop(owner);
        c.finish();
    }
}

/// An untimed write that finds no room waits in poll for the socket
/// timeout, and a wake with room sends again. Progress starts a new wait:
/// after a short send the next one waits in poll first, for a whole socket
/// timeout again, and its expiry fails the write with EAGAIN, as SO_SNDTIMEO
/// fails a blocking one. A wake that is a hang-up, an error or an invalid
/// descriptor and still finds no room fails the write with EPIPE rather than
/// wait again for room that cannot come.
fn write_waits_end_at_the_socket_timeout_or_a_hang_up() {
    let mut c = Case::new();
    with(|s| {
        s.steps = VecDeque::from([Step::Fail(libc::EAGAIN), Step::Short(2)]);
        s.probes = VecDeque::from([
            Probe::Answer(1, c_int::from(libc::POLLOUT)),
            Probe::Answer(0, 0),
        ]);
    });
    assert_eq!(c.io(&mut [1, 2, 3, 4, 5], true, None), libc::EAGAIN);
    assert!(c.control().transport_failed());
    let s = seen();
    assert_eq!(s.kinds, [Kind::Send(libc::MSG_NOSIGNAL); 2]);
    assert_eq!((s.polls, s.timeout), (2, SOCKET_TIMEOUT_SECONDS * 1000));
    let mut sent = [0; 2];
    c.peer.read_exact(&mut sent).unwrap();
    assert_eq!(sent, [1, 2]);
    c.finish();
    for events in [libc::POLLHUP, libc::POLLERR, libc::POLLNVAL] {
        let c = Case::new();
        with(|s| {
            s.steps = VecDeque::from([Step::Fail(libc::EAGAIN); 2]);
            s.probes.push_back(Probe::Answer(1, c_int::from(events)));
        });
        assert_eq!(c.io(&mut [1; 5], true, None), libc::EPIPE, "{events:#x}");
        assert!(c.control().transport_failed());
        let s = seen();
        assert_eq!(s.kinds, [Kind::Send(libc::MSG_NOSIGNAL); 2]);
        assert_eq!(s.polls, 1);
        c.finish();
    }
}

/// A timed write into a full socket keeps its deadline: one send finds no
/// room, one poll waits for the rest of the deadline, and the write fails
/// with ETIMEDOUT. On the non-blocking socket the send cannot sleep; a send
/// on a blocking one would, MSG_DONTWAIT or not, and run past the deadline.
/// The clock stands still, so the deadline is half a second off however late
/// the writer starts, and the real poll waits it out: 500 ms rounds up to
/// 501. The twin, on a blocking socket, scripts the poll too: 200 ms rounds
/// up to 201.
fn timed_writes_into_a_full_socket_keep_their_deadline() {
    let mut c = Case::nonblocking();
    fill(c.fd);
    clock(Some(0.0));
    let owner: Arc<Control> = Arc::from(c.control.take().unwrap());
    let (job, ended) = writer(&owner, 4096, Some(0.5));
    let code = ended
        .recv_timeout(STALL)
        .expect("the timed write ran past its deadline");
    job.join().unwrap();
    assert_eq!(code, libc::ETIMEDOUT);
    assert!(owner.transport_failed());
    let s = seen();
    assert_eq!(s.kinds, [Kind::Send(libc::MSG_NOSIGNAL)]);
    assert_eq!((s.polls, s.timeout), (1, 501));
    drop(owner);
    c.finish();
    let c = Case::new();
    clock(Some(0.0));
    with(|s| {
        s.steps.push_back(Step::Fail(libc::EAGAIN));
        s.probes.push_back(Probe::Answer(0, 0));
    });
    assert_eq!(c.io(&mut [1; 8], true, Some(0.2)), libc::ETIMEDOUT);
    assert!(c.control().transport_failed());
    let s = seen();
    assert_eq!(s.kinds, [Kind::Send(libc::MSG_NOSIGNAL)]);
    assert_eq!((s.polls, s.timeout), (1, 201));
    c.finish();
}

/// A write into a full non-blocking socket never sleeps in send: it waits
/// for room in poll, an untimed one for the socket timeout. Its own
/// descriptor's shutdown and the peer's close each wake that poll with a
/// hang-up, and the send after it fails the write with EPIPE: that poll
/// waits without a timeout, so only the hang-up ends it, however late it
/// comes. A peer that shuts its end down but keeps it open wakes no writer,
/// in poll or in send, so a timed write waits out its deadline and fails
/// with ETIMEDOUT, with no second send. Its clock stands still, so the
/// deadline is half a second off however late the writer starts. The case
/// holds that poll at its start until the peer has shut its end down, and
/// poll reports the state the socket is in, so a shutdown that wakes a
/// writer would end the poll at once, however late the case comes to it.
fn writes_into_a_full_socket_wait_in_poll_and_never_in_send() {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum End {
        Cancel,
        PeerCloses,
        PeerShutsDown,
    }
    for end in [End::Cancel, End::PeerCloses, End::PeerShutsDown] {
        *HELD.0.lock().unwrap() = (false, false);
        *POLLING.0.lock().unwrap() = false;
        let mut c = Case::nonblocking();
        fill(c.fd);
        let owner: Arc<Control> = Arc::from(c.control.take().unwrap());
        let deadline = (end == End::PeerShutsDown).then(|| {
            clock(Some(0.0));
            0.5
        });
        with(|s| {
            s.unbounded = deadline.is_none();
            if deadline.is_some() {
                s.hold = Some(Held::Poll);
            }
        });
        let (job, ended) = writer(&owner, 4096, deadline);
        if deadline.is_some() {
            await_held("the timed write into a full socket");
        } else {
            await_polling("the write into a full socket");
        }
        let s = seen();
        assert_eq!(s.kinds, [Kind::Send(libc::MSG_NOSIGNAL)], "{end:?}");
        if deadline.is_some() {
            assert_eq!(s.timeout, 501, "{end:?}");
        } else {
            assert_eq!(s.timeout, SOCKET_TIMEOUT_SECONDS * 1000, "{end:?}");
        }
        match end {
            End::Cancel => owner.cancel(),
            End::PeerCloses => drop(std::mem::replace(
                &mut c.peer,
                UnixStream::pair().unwrap().0,
            )),
            End::PeerShutsDown => {
                c.peer.shutdown(std::net::Shutdown::Both).unwrap();
                release_held();
            }
        }
        let code = ended
            .recv_timeout(STALL)
            .unwrap_or_else(|_| panic!("{end:?}: the write did not end"));
        job.join().unwrap();
        assert!(owner.transport_failed(), "{end:?}");
        let s = seen();
        let (expected, sends) = if end == End::PeerShutsDown {
            (libc::ETIMEDOUT, 1)
        } else {
            (libc::EPIPE, 2)
        };
        assert_eq!(code, expected, "{end:?}");
        assert_eq!(
            s.kinds,
            vec![Kind::Send(libc::MSG_NOSIGNAL); sends],
            "{end:?}"
        );
        assert_eq!(s.polls, 1, "{end:?}");
        drop(owner);
        c.finish();
    }
}

/// One send is offered at most INT_MAX bytes, the most Darwin's send takes,
/// so a longer write takes more than one. The bytes are a mapping the sends
/// never touch: each claims its count.
fn a_send_is_offered_at_most_int_max_bytes() {
    let length = c_int::MAX as usize + 2;
    // SAFETY: a fresh private anonymous mapping, which no other code uses.
    let mapping = unsafe {
        libc::mmap(
            std::ptr::null_mut(),
            length,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_PRIVATE | libc::MAP_ANON,
            -1,
            0,
        )
    };
    assert_ne!(mapping, libc::MAP_FAILED);
    let c = Case::new();
    with(|s| s.steps = VecDeque::from([Step::Claim(c_int::MAX as isize), Step::Claim(2)]));
    // SAFETY: the mapping is readable and writable for `length` bytes, live
    // through the call.
    let code = unsafe { c.control().transfer(mapping.cast(), length, true, None) };
    assert_eq!(code, 0);
    let lengths = with(|s| s.lengths.clone());
    assert_eq!(lengths, [c_int::MAX as usize, 2]);
    c.finish();
    // SAFETY: the mapping made above, which nothing uses any more.
    assert_eq!(unsafe { libc::munmap(mapping, length) }, 0);
}

/// Making a socket non-blocking keeps its other status flags.
fn set_nonblocking_keeps_the_other_status_flags() {
    let (local, _peer) = UnixStream::pair().unwrap();
    let fd = local.as_raw_fd();
    // SAFETY: status flag calls on the live descriptor.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    assert!(flags >= 0 && flags & libc::O_NONBLOCK == 0);
    // SAFETY: as above.
    let appending = unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_APPEND) };
    assert_eq!(appending, 0);
    assert_eq!(set_nonblocking(local.as_fd()), Ok(()));
    // SAFETY: as above.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    let both = libc::O_APPEND | libc::O_NONBLOCK;
    assert_eq!(flags & both, both);
}

fn the_clock_is_the_raw_monotonic_clock() {
    let before = monotonic();
    clock(Some(12.25));
    // A thread that holds the script leaves the case's clock as it is. The
    // check comes after the script is let go, as a failed one writes.
    let read = {
        let _held = script();
        monotonic()
    };
    assert_eq!(read, 12.25);
    clock(None);
    let after = monotonic();
    assert!(after >= before && after.is_finite());
}

fn main() {
    for (name, case) in [
        (
            "short_interrupted_io_and_each_mode_s_calls",
            short_interrupted_io_and_each_mode_s_calls as fn(),
        ),
        (
            "transfer_failures_end_the_transport",
            transfer_failures_end_the_transport,
        ),
        (
            "probes_cancellation_and_duplicates",
            probes_cancellation_and_duplicates,
        ),
        (
            "mark_failed_classifies_transport_loss",
            mark_failed_classifies_transport_loss,
        ),
        (
            "concurrent_invalidation_keeps_borrowed_fd_until_io_and_dup_finish",
            concurrent_invalidation_keeps_borrowed_fd_until_io_and_dup_finish,
        ),
        (
            "untimed_reads_wait_in_poll_and_never_in_read",
            untimed_reads_wait_in_poll_and_never_in_read,
        ),
        (
            "write_waits_end_at_the_socket_timeout_or_a_hang_up",
            write_waits_end_at_the_socket_timeout_or_a_hang_up,
        ),
        (
            "timed_writes_into_a_full_socket_keep_their_deadline",
            timed_writes_into_a_full_socket_keep_their_deadline,
        ),
        (
            "writes_into_a_full_socket_wait_in_poll_and_never_in_send",
            writes_into_a_full_socket_wait_in_poll_and_never_in_send,
        ),
        (
            "a_send_is_offered_at_most_int_max_bytes",
            a_send_is_offered_at_most_int_max_bytes,
        ),
        (
            "set_nonblocking_keeps_the_other_status_flags",
            set_nonblocking_keeps_the_other_status_flags,
        ),
        (
            "the_clock_is_the_raw_monotonic_clock",
            the_clock_is_the_raw_monotonic_clock,
        ),
    ] {
        case();
        println!("control faults {name} ... ok");
    }
}
