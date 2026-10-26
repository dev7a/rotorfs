//! The control socket calls the library's tests see. This test binary defines
//! read, write, send, recv, poll, dup, shutdown, close and setsockopt, so the
//! static linker binds every call in it to these definitions, the control
//! owner's and std's alike. Each but setsockopt forwards to libSystem's
//! through dlsym(RTLD_NEXT) unless it names a made-up descriptor, at or above
//! FAKE, where no file can be: a test opens one served by a made-up peer and
//! hands it to a control owner, whose calls the peer answers, and closing it
//! stops the peer serving. setsockopt forwards every descriptor's call, made
//! up or real, except one a test armed a fault for. A test may also fail the
//! next dup or shutdown of one real descriptor, or the next setsockopt of one
//! of its socket options, or record whether a real descriptor has been
//! closed: the number of one already closed may be open again, for another
//! test's file, so only the close call says it was. A test may likewise wait for a poll of a real descriptor to
//! begin, and learn its timeout, and script the recv and send calls of a real
//! descriptor it owns: each call is recorded, and takes the next scripted
//! step, a fault or a short count, before the real call, and the
//! descriptor's polls are counted. The tests that run beside them, and every
//! other descriptor, are untouched.
use errno::{Errno, set_errno};
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CStr, c_int, c_void},
    sync::{
        Condvar, Mutex,
        atomic::{AtomicBool, AtomicI32, AtomicPtr, AtomicU64, Ordering},
    },
    time::Duration,
};

/// The lowest made-up descriptor, above any descriptor limit.
const FAKE: c_int = 0x4000_0000;
static NEXT: AtomicI32 = AtomicI32::new(FAKE);

/// What a made-up peer answers. A transfer moves up to `count` bytes, from
/// `bytes` when writing and into them when reading, as recv or send when
/// `socket` (every control read and write), else as read or write, and
/// answers the count or an errno. A poll for reading or writing answers
/// the ready count and the returned events, or an errno. A dup answers a
/// descriptor or an errno.
#[derive(Clone, Copy)]
pub(crate) struct Peer {
    pub(crate) transfer:
        fn(bytes: *mut u8, count: usize, writing: bool, socket: bool) -> Result<usize, c_int>,
    pub(crate) poll: fn(writing: bool, timeout: c_int) -> Result<(c_int, c_int), c_int>,
    pub(crate) duplicate: fn() -> Result<c_int, c_int>,
}
static PEERS: Mutex<Option<HashMap<c_int, Peer>>> = Mutex::new(None);
static DUP_FAULTS: Mutex<Vec<(c_int, c_int)>> = Mutex::new(Vec::new());
static SHUTDOWN_FAULTS: Mutex<Vec<(c_int, c_int)>> = Mutex::new(Vec::new());
/// Each armed setsockopt fault: the descriptor, the SOL_SOCKET option and the
/// errno.
static SETSOCKOPT_FAULTS: Mutex<Vec<(c_int, c_int, c_int)>> = Mutex::new(Vec::new());
/// Each watch on a real descriptor's close: its ID, the descriptor and
/// whether a close came since the watch began.
static CLOSES: Mutex<Vec<(u64, c_int, bool)>> = Mutex::new(Vec::new());
static WATCHING: AtomicBool = AtomicBool::new(false);
static WATCHES: AtomicU64 = AtomicU64::new(1);
/// Each watch on a real descriptor's polls: its ID, the descriptor and the
/// timeout of the first poll of it that began since the watch began.
static POLLS: Mutex<Vec<(u64, c_int, Option<c_int>)>> = Mutex::new(Vec::new());
static POLLED: Condvar = Condvar::new();
static WATCHING_POLLS: AtomicBool = AtomicBool::new(false);
static SCRIPTS: Mutex<Vec<Scripted>> = Mutex::new(Vec::new());
static SCRIPTING: AtomicBool = AtomicBool::new(false);

/// A fresh made-up descriptor that `peer` serves until it is closed.
pub(crate) fn open(peer: Peer) -> c_int {
    let fd = NEXT.fetch_add(1, Ordering::Relaxed);
    PEERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get_or_insert_with(HashMap::new)
        .insert(fd, peer);
    fd
}
/// Whether the made-up descriptor is still open.
pub(crate) fn is_open(fd: c_int) -> bool {
    PEERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .is_some_and(|peers| peers.contains_key(&fd))
}
fn peer(fd: c_int) -> Option<Peer> {
    PEERS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .and_then(|peers| peers.get(&fd).copied())
}
/// A watch on one real descriptor's close, removed when it drops. Another
/// test's watch on the same number, once it is reused, is its own.
#[must_use]
pub(crate) struct CloseWatch(u64);
impl CloseWatch {
    /// Whether the descriptor has been closed since the watch began.
    pub(crate) fn closed(&self) -> bool {
        CLOSES
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .any(|&(id, _, closed)| id == self.0 && closed)
    }
}
impl Drop for CloseWatch {
    fn drop(&mut self) {
        let mut closes = CLOSES.lock().unwrap_or_else(|e| e.into_inner());
        closes.retain(|&(id, ..)| id != self.0);
    }
}
/// Records from now on whether the real descriptor `fd` is closed.
pub(crate) fn watch_close(fd: c_int) -> CloseWatch {
    let id = WATCHES.fetch_add(1, Ordering::Relaxed);
    CLOSES
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push((id, fd, false));
    WATCHING.store(true, Ordering::SeqCst);
    CloseWatch(id)
}
/// A watch on one real descriptor's polls, removed when it drops.
#[must_use]
pub(crate) struct PollWatch(u64);
impl PollWatch {
    /// The timeout of the first poll of the descriptor that began since the
    /// watch began, waiting up to `within` for one to begin, or None.
    pub(crate) fn began(&self, within: Duration) -> Option<c_int> {
        let polls = POLLS.lock().unwrap_or_else(|e| e.into_inner());
        let (polls, _) = POLLED
            .wait_timeout_while(polls, within, |polls| {
                !polls
                    .iter()
                    .any(|&(id, _, timeout)| id == self.0 && timeout.is_some())
            })
            .unwrap_or_else(|e| e.into_inner());
        polls
            .iter()
            .find(|&&(id, ..)| id == self.0)
            .and_then(|&(.., timeout)| timeout)
    }
}
impl Drop for PollWatch {
    fn drop(&mut self) {
        let mut polls = POLLS.lock().unwrap_or_else(|e| e.into_inner());
        polls.retain(|&(id, ..)| id != self.0);
    }
}
/// Records from now on the first poll of the real descriptor `fd` to begin.
pub(crate) fn watch_poll(fd: c_int) -> PollWatch {
    let id = WATCHES.fetch_add(1, Ordering::Relaxed);
    POLLS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push((id, fd, None));
    WATCHING_POLLS.store(true, Ordering::SeqCst);
    PollWatch(id)
}
/// Notes that a poll of `records` with `timeout` begins, for each watch on
/// one of their descriptors that has seen none yet.
fn polling(records: &[libc::pollfd], timeout: c_int) {
    let mut polls = POLLS.lock().unwrap_or_else(|e| e.into_inner());
    let mut began = false;
    for (_, fd, first) in polls.iter_mut() {
        if first.is_none() && records.iter().any(|record| record.fd == *fd) {
            *first = Some(timeout);
            began = true;
        }
    }
    if began {
        POLLED.notify_all();
    }
}
/// Fails the next dup of the real descriptor `fd` with `error`, setting
/// errno to it.
pub(crate) fn fail_next_dup(fd: c_int, error: c_int) {
    DUP_FAULTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push((fd, error));
}
/// Fails the next shutdown of the real descriptor `fd` with `error`, setting
/// errno to it and leaving the socket as it was.
pub(crate) fn fail_next_shutdown(fd: c_int, error: c_int) {
    SHUTDOWN_FAULTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push((fd, error));
}
/// Fails the next setsockopt of the SOL_SOCKET option `name` on the real
/// descriptor `fd` with `error`, setting errno to it and leaving the option
/// as it was.
pub(crate) fn fail_next_setsockopt(fd: c_int, name: c_int, error: c_int) {
    SETSOCKOPT_FAULTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push((fd, name, error));
}
/// The armed fault of the next call of `fd` in `faults`, taken.
fn take_fault(faults: &Mutex<Vec<(c_int, c_int)>>, fd: c_int) -> Option<c_int> {
    let mut faults = faults.lock().unwrap_or_else(|e| e.into_inner());
    let index = faults.iter().position(|&(armed, _)| armed == fd);
    index.map(|index| faults.remove(index).1)
}
/// What one scripted recv or send of a real descriptor does.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Step {
    /// Fails with this errno, moving nothing.
    Fail(c_int),
    /// Moves at most this many bytes through the real call.
    Short(usize),
    /// Answers this count without touching the socket.
    Claim(isize),
}
/// One recv or send of a scripted descriptor: whether it was a send, the
/// address of the caller's bytes, how many it offered or asked for, and its
/// flags.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Call {
    pub(crate) sending: bool,
    pub(crate) bytes: usize,
    pub(crate) length: usize,
    pub(crate) flags: c_int,
}
struct Scripted {
    id: u64,
    fd: c_int,
    /// The descriptor has closed: a later file may take its number.
    closed: bool,
    receives: VecDeque<Step>,
    sends: VecDeque<Step>,
    calls: Vec<Call>,
    polls: usize,
}
/// A script of one real descriptor's recv and send calls, removed when it
/// drops. It stops at the descriptor's close, so a file that later takes the
/// number is not scripted.
#[must_use]
pub(crate) struct Script(u64);
impl Script {
    /// Every recv and send of the descriptor since the script began, until
    /// its close.
    pub(crate) fn calls(&self) -> Vec<Call> {
        let scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
        scripts
            .iter()
            .find(|script| script.id == self.0)
            .map(|script| script.calls.clone())
            .unwrap_or_default()
    }
    /// How many polls of the descriptor began since the script began, until
    /// its close.
    pub(crate) fn polls(&self) -> usize {
        let scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
        scripts
            .iter()
            .find(|script| script.id == self.0)
            .map_or(0, |script| script.polls)
    }
}
impl Drop for Script {
    fn drop(&mut self) {
        let mut scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
        scripts.retain(|script| script.id != self.0);
    }
}
/// Scripts the real descriptor `fd`, which the test keeps open while it
/// scripts it: each recv takes the next of `receives` and each send the next
/// of `sends`, and once a list runs out its calls are the real ones.
pub(crate) fn script(fd: c_int, receives: &[Step], sends: &[Step]) -> Script {
    let id = WATCHES.fetch_add(1, Ordering::Relaxed);
    SCRIPTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .push(Scripted {
            id,
            fd,
            closed: false,
            receives: receives.iter().copied().collect(),
            sends: sends.iter().copied().collect(),
            calls: Vec::new(),
            polls: 0,
        });
    SCRIPTING.store(true, Ordering::SeqCst);
    Script(id)
}
/// Records `call` on the real descriptor `fd` if a script names it, and
/// answers the script's next step for it, None once it has run out; or None
/// outside, for a descriptor no script names.
fn scripted(fd: c_int, call: Call) -> Option<Option<Step>> {
    if !SCRIPTING.load(Ordering::SeqCst) {
        return None;
    }
    let mut scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
    let script = scripts
        .iter_mut()
        .find(|script| script.fd == fd && !script.closed)?;
    script.calls.push(call);
    let steps = if call.sending {
        &mut script.sends
    } else {
        &mut script.receives
    };
    Some(steps.pop_front())
}
/// A scripted call: its step, or the real call through `real` for at most
/// `count` bytes.
fn apply(step: Option<Step>, count: usize, real: impl FnOnce(usize) -> isize) -> isize {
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

/// libSystem's definition of `name`, looked up once into `cache`. A race
/// only stores the same pointer twice.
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
/// A made-up descriptor's transfer, as the system call returns it.
fn transfer(fd: c_int, bytes: *mut u8, count: usize, writing: bool, socket: bool) -> isize {
    let Some(peer) = peer(fd) else {
        set_errno(Errno(libc::EBADF));
        return -1;
    };
    match (peer.transfer)(bytes, count, writing, socket) {
        Ok(count) => count as isize,
        Err(error) => {
            set_errno(Errno(error));
            -1
        }
    }
}

/// Darwin's read, or a made-up peer's.
///
/// # Safety
/// read's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn read(fd: c_int, bytes: *mut c_void, count: usize) -> isize {
    if fd >= FAKE {
        return transfer(fd, bytes.cast(), count, false, false);
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's read has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize) -> isize =
        unsafe { std::mem::transmute(system(&REAL, c"read")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, count) }
}
/// Darwin's write, or a made-up peer's.
///
/// # Safety
/// write's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn write(fd: c_int, bytes: *const c_void, count: usize) -> isize {
    if fd >= FAKE {
        return transfer(fd, bytes.cast_mut().cast(), count, true, false);
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's write has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize) -> isize =
        unsafe { std::mem::transmute(system(&REAL, c"write")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, count) }
}
/// Darwin's recv, or a made-up peer's.
///
/// # Safety
/// recv's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn recv(fd: c_int, bytes: *mut c_void, count: usize, flags: c_int) -> isize {
    if fd >= FAKE {
        return transfer(fd, bytes.cast(), count, false, true);
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's recv has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(&REAL, c"recv")) };
    let call = Call {
        sending: false,
        bytes: bytes as usize,
        length: count,
        flags,
    };
    if let Some(step) = scripted(fd, call) {
        // SAFETY: the caller's arguments, with at most its count.
        return apply(step, count, |count| unsafe {
            real(fd, bytes, count, flags)
        });
    }
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, count, flags) }
}
/// Darwin's send, or a made-up peer's.
///
/// # Safety
/// send's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn send(fd: c_int, bytes: *const c_void, count: usize, flags: c_int) -> isize {
    if fd >= FAKE {
        return transfer(fd, bytes.cast_mut().cast(), count, true, true);
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's send has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(&REAL, c"send")) };
    let call = Call {
        sending: true,
        bytes: bytes as usize,
        length: count,
        flags,
    };
    if let Some(step) = scripted(fd, call) {
        // SAFETY: the caller's arguments, with at most its count.
        return apply(step, count, |count| unsafe {
            real(fd, bytes, count, flags)
        });
    }
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, count, flags) }
}
/// Darwin's poll, or a made-up peer's for one made-up descriptor. A real
/// poll that a watch is waiting for notes that it began, and one of a
/// scripted descriptor is counted.
///
/// # Safety
/// poll's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn poll(fds: *mut libc::pollfd, count: libc::nfds_t, timeout: c_int) -> c_int {
    // SAFETY: the caller's live records.
    if count == 1 && unsafe { (*fds).fd } >= FAKE {
        // SAFETY: as above.
        let record = unsafe { &mut *fds };
        let Some(peer) = peer(record.fd) else {
            set_errno(Errno(libc::EBADF));
            return -1;
        };
        return match (peer.poll)(record.events & libc::POLLOUT != 0, timeout) {
            Ok((ready, events)) => {
                record.revents = events as i16;
                ready
            }
            Err(error) => {
                set_errno(Errno(error));
                -1
            }
        };
    }
    if WATCHING_POLLS.load(Ordering::SeqCst) && count > 0 && !fds.is_null() {
        // SAFETY: the caller's `count` live records, read before the call.
        let records = unsafe { std::slice::from_raw_parts(fds, count as usize) };
        polling(records, timeout);
    }
    if SCRIPTING.load(Ordering::SeqCst) && count > 0 && !fds.is_null() {
        // SAFETY: the caller's `count` live records, read before the call.
        let records = unsafe { std::slice::from_raw_parts(fds, count as usize) };
        let mut scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
        for script in scripts.iter_mut().filter(|script| !script.closed) {
            if records.iter().any(|record| record.fd == script.fd) {
                script.polls += 1;
            }
        }
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's poll has this signature.
    let real: unsafe extern "C" fn(*mut libc::pollfd, libc::nfds_t, c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"poll")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fds, count, timeout) }
}
/// Darwin's dup, a made-up peer's, or an armed fault's.
///
/// # Safety
/// dup's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dup(fd: c_int) -> c_int {
    if fd >= FAKE {
        let Some(peer) = peer(fd) else {
            set_errno(Errno(libc::EBADF));
            return -1;
        };
        return (peer.duplicate)().unwrap_or_else(|error| {
            set_errno(Errno(error));
            -1
        });
    }
    if let Some(error) = take_fault(&DUP_FAULTS, fd) {
        set_errno(Errno(error));
        return -1;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's dup has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"dup")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(fd) }
}
/// Darwin's close, or a made-up descriptor's, which stops its peer serving.
///
/// # Safety
/// close's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn close(fd: c_int) -> c_int {
    if fd >= FAKE {
        let closed = PEERS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_mut()
            .and_then(|peers| peers.remove(&fd));
        if closed.is_none() {
            set_errno(Errno(libc::EBADF));
            return -1;
        }
        return 0;
    }
    if WATCHING.load(Ordering::SeqCst) {
        let mut closes = CLOSES.lock().unwrap_or_else(|e| e.into_inner());
        for (_, watched, closed) in closes.iter_mut() {
            if *watched == fd {
                *closed = true;
            }
        }
    }
    if SCRIPTING.load(Ordering::SeqCst) {
        let mut scripts = SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
        for script in scripts.iter_mut().filter(|script| script.fd == fd) {
            script.closed = true;
        }
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's close has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"close")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(fd) }
}
/// Darwin's setsockopt, or an armed fault's.
///
/// # Safety
/// setsockopt's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn setsockopt(
    fd: c_int,
    level: c_int,
    name: c_int,
    value: *const c_void,
    length: libc::socklen_t,
) -> c_int {
    if level == libc::SOL_SOCKET {
        let fault = {
            let mut faults = SETSOCKOPT_FAULTS.lock().unwrap_or_else(|e| e.into_inner());
            let index = faults
                .iter()
                .position(|&(armed, option, _)| armed == fd && option == name);
            index.map(|index| faults.remove(index).2)
        };
        if let Some(error) = fault {
            set_errno(Errno(error));
            return -1;
        }
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's setsockopt has this signature.
    let real: unsafe extern "C" fn(c_int, c_int, c_int, *const c_void, libc::socklen_t) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"setsockopt")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, level, name, value, length) }
}
/// Darwin's shutdown, or an armed fault's; on a made-up descriptor, nothing.
///
/// # Safety
/// shutdown's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn shutdown(fd: c_int, how: c_int) -> c_int {
    if fd >= FAKE {
        return if peer(fd).is_some() {
            0
        } else {
            set_errno(Errno(libc::EBADF));
            -1
        };
    }
    if let Some(error) = take_fault(&SHUTDOWN_FAULTS, fd) {
        set_errno(Errno(error));
        return -1;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's shutdown has this signature.
    let real: unsafe extern "C" fn(c_int, c_int) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"shutdown")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, how) }
}
