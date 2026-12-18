//! Relay pumps over a real socket pair. The relay reads and writes its own end
//! of the pair; the tests play the peer at the other end, and the native
//! remote callbacks, which stand in for the retained TLS connection. Faults a
//! live socket does not produce on demand, an interrupted or short call or an
//! overlong count, are scripted on the relay's own recv and send calls by the
//! library's test hooks (`control_hooks::script`), which record each call and
//! count the socket's polls, and the same hooks stand in for a lost wake with
//! a shutdown that leaves the socket as it was
//! (`control_hooks::fail_next_shutdown`) and refuse a buffer size the kernel
//! would grant (`control_hooks::fail_next_setsockopt`). A relay's descriptor
//! is open while
//! its number still names the relay's socket in this process. Every Unix
//! socket has its own inode number, so neither another test reusing the
//! number nor a spawning test's brief copy of every descriptor in its child
//! changes the answer.
use super::*;
use crate::control::SOCKET_BUFFER_BYTES;
use crate::control_hooks::{self, Call, Step};
use std::{
    fs::File,
    io::{self, Read, Write},
    mem::{self, offset_of},
    net::Shutdown,
    os::{
        fd::{AsRawFd, BorrowedFd, IntoRawFd},
        unix::net::UnixStream,
    },
    slice,
    sync::{
        Arc, Condvar, Mutex, MutexGuard, PoisonError,
        mpsc::{self, RecvTimeoutError},
    },
    thread::{self, JoinHandle, ThreadId},
    time::Duration,
};

// Swift fills RotorFSRelayIO by field name, so each Rust callback sits at its
// field's offset in the header.
const _: () = assert!(offset_of!(Io, write) == 0);
const _: () = assert!(offset_of!(Io, read) == 8);
const _: () = assert!(offset_of!(Io, cancel) == 16);
const _: () = assert!(offset_of!(Io, release) == 24);

/// How long a test waits for a callback, a poll or a pump before it fails
/// instead of hanging.
const STALL: Duration = Duration::from_secs(60);

/// Callbacks must not unwind, so they never panic on a poisoned lock.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
fn wait<'a, T>(changed: &Condvar, guard: MutexGuard<'a, T>) -> MutexGuard<'a, T> {
    changed.wait(guard).unwrap_or_else(PoisonError::into_inner)
}
/// The test thread waits for a callback to reach a state.
fn wait_until<'a, T>(
    changed: &Condvar,
    guard: MutexGuard<'a, T>,
    what: &str,
    reached: impl Fn(&T) -> bool,
) -> MutexGuard<'a, T> {
    let (guard, _) = changed
        .wait_timeout_while(guard, STALL, |s| !reached(s))
        .unwrap_or_else(PoisonError::into_inner);
    assert!(reached(&guard), "{what} did not happen within {STALL:?}");
    guard
}
/// Fails unless `timeout`, a poll's, is the upload's slice: at most
/// SLICE_SECONDS and never without limit.
fn assert_slice(timeout: Option<c_int>, what: &str) {
    let most = (SLICE_SECONDS * 1000.0) as c_int + 1;
    assert!(
        timeout.is_some_and(|timeout| (1..=most).contains(&timeout)),
        "{what} was not a wait in poll for a slice: {timeout:?}"
    );
}
/// The inode of the Unix socket a descriptor number names in this process,
/// if it names one.
fn socket_inode(fd: c_int) -> Option<u64> {
    let mut stat = mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: fstat(2) only reads what the number names, and fills one record.
    if unsafe { libc::fstat(fd, stat.as_mut_ptr()) } != 0 {
        return None;
    }
    // SAFETY: a successful fstat initialized the whole record.
    let stat = unsafe { stat.assume_init() };
    (stat.st_mode & libc::S_IFMT == libc::S_IFSOCK).then_some(stat.st_ino)
}
/// Whether the descriptor `fd` is non-blocking (O_NONBLOCK).
fn nonblocking(fd: c_int) -> bool {
    // SAFETY: F_GETFL only reads the status flags of what the number names.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    assert!(flags >= 0, "F_GETFL of {fd} failed");
    flags & libc::O_NONBLOCK != 0
}
/// The send and receive buffer sizes of the socket `fd`, as getsockopt(2)
/// reads them back.
fn buffers(fd: c_int) -> (usize, usize) {
    let size = |name| {
        let mut value: c_int = 0;
        let mut length = size_of::<c_int>() as libc::socklen_t;
        // SAFETY: getsockopt(2) fills one c_int of the length given.
        let status = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                name,
                (&raw mut value).cast(),
                &mut length,
            )
        };
        assert_eq!(status, 0, "getsockopt({name}) of {fd} failed");
        value as usize
    };
    (size(libc::SO_SNDBUF), size(libc::SO_RCVBUF))
}
/// A payload four times the relay socket's buffers, so a download of it fills
/// the socket and waits for room until the peer reads.
fn large() -> &'static [u8] {
    let bytes: Vec<u8> = (0..4 * SOCKET_BUFFER_BYTES)
        .map(|i| (i % 251) as u8)
        .collect();
    Box::leak(bytes.into_boxed_slice())
}

/// The retained TLS connection's side of the relay.
#[derive(Default)]
struct TlsState {
    /// Holds a remote read outstanding, past cancellation, until `leave`.
    block: bool,
    entered: bool,
    /// The first write stays outstanding, having taken its bytes, until `leave`.
    hold_write: bool,
    write_held: bool,
    /// A held read lends its bytes even after cancellation, as a TLS read
    /// that already holds them would.
    lend_after_cancel: bool,
    cancelled: bool,
    leave: bool,
    /// A read has handed its bytes to the relay.
    delivered: bool,
    /// A read answered the end of the remote stream.
    ended: bool,
    fail_read: bool,
    fail_write: bool,
    cancels: u32,
    releases: u32,
    /// The remote was released before anything cancelled it.
    released_uncancelled: bool,
    reads: u32,
    writes: u32,
    sent: Vec<u8>,
    incoming: &'static [u8],
}
#[derive(Default)]
struct Tls {
    state: Mutex<TlsState>,
    changed: Condvar,
}
fn context(tls: &Arc<Tls>) -> *mut c_void {
    Arc::as_ptr(tls).cast_mut().cast()
}
unsafe extern "C" fn tls_write(context: *mut c_void, bytes: *const c_void, length: usize) -> bool {
    // SAFETY: the relay passes the remote it was given, which the fixture
    // keeps alive, and lends `length` readable bytes until this call returns.
    let (tls, bytes) = unsafe {
        (
            &*context.cast::<Tls>(),
            slice::from_raw_parts(bytes.cast::<u8>(), length),
        )
    };
    let mut s = lock(&tls.state);
    s.writes += 1;
    if s.fail_write {
        return false;
    }
    s.sent.extend_from_slice(bytes);
    tls.changed.notify_all();
    // Cancellation lands while this write, already done, is outstanding.
    if mem::take(&mut s.hold_write) {
        s.write_held = true;
        tls.changed.notify_all();
        while !s.leave {
            s = wait(&tls.changed, s);
        }
    }
    true
}
unsafe extern "C" fn tls_read(
    context: *mut c_void,
    destination: *mut c_void,
    consume: Consume,
) -> c_int {
    // SAFETY: the relay passes the remote it was given, which the fixture keeps alive.
    let tls = unsafe { &*context.cast::<Tls>() };
    let mut s = lock(&tls.state);
    s.reads += 1;
    s.entered = true;
    tls.changed.notify_all();
    // A relay that took the remote's end for progress would read forever:
    // later reads fail instead, and the test sees it in `reads`.
    if s.ended {
        return -1;
    }
    // A held read stays outstanding after cancellation: the relay must keep
    // its descriptor until destroy.
    while s.block && !s.leave {
        s = wait(&tls.changed, s);
    }
    if s.fail_read {
        return -1;
    }
    if (s.cancelled && !s.lend_after_cancel) || s.delivered || s.incoming.is_empty() {
        s.ended = true;
        return 0;
    }
    s.delivered = true;
    tls.changed.notify_all();
    let incoming = s.incoming;
    drop(s);
    // SAFETY: consume is the relay's synchronous callback for destination; the
    // static incoming bytes outlive it.
    if unsafe { consume(destination, incoming.as_ptr().cast(), incoming.len()) } {
        1
    } else {
        -1
    }
}
unsafe extern "C" fn tls_cancel(context: *mut c_void) {
    // SAFETY: as in tls_read.
    let tls = unsafe { &*context.cast::<Tls>() };
    let mut s = lock(&tls.state);
    s.cancelled = true;
    s.cancels += 1;
    tls.changed.notify_all();
}
unsafe extern "C" fn tls_release(context: *mut c_void) {
    // SAFETY: as in tls_read.
    let mut s = lock(&unsafe { &*context.cast::<Tls>() }.state);
    s.releases += 1;
    if s.cancels == 0 {
        s.released_uncancelled = true;
    }
}
const IO: Io = Io {
    write: tls_write,
    read: tls_read,
    cancel: tls_cancel,
    release: tls_release,
};

/// The relay is shared by its pumps and its canceller, as natively.
struct Shared(*mut Relay);
// SAFETY: pumps and cancel use the relay concurrently by contract, and the
// test destroys it only after joining both pump threads.
unsafe impl Send for Shared {}
impl Shared {
    fn pump(&self, upload: bool) {
        // SAFETY: the relay outlives the pump: destroy follows the join.
        unsafe { RotorFSRelayPump(self.0, upload) }
    }
}
/// One pump running on its own thread, as the native caller runs it.
struct Pump {
    thread: JoinHandle<()>,
    done: mpsc::Receiver<()>,
}
impl Pump {
    /// The thread the pump runs on.
    fn id(&self) -> ThreadId {
        self.thread.thread().id()
    }
    /// Waits for the pump to return, failing instead of hanging.
    fn join(self, what: &str) {
        match self.done.recv_timeout(STALL) {
            Err(RecvTimeoutError::Timeout) => panic!("{what} did not end within {STALL:?}"),
            // A pump that panicked hands its panic on.
            Ok(()) | Err(RecvTimeoutError::Disconnected) => self.thread.join().unwrap(),
        }
    }
}

struct Fixture {
    relay: *mut Relay,
    fd: c_int,
    /// The inode of the relay's socket.
    socket: u64,
    tls: Arc<Tls>,
    /// The other end of the relay's socket, until a case closes it.
    peer: Option<UnixStream>,
}
fn install(tls: TlsState) -> Fixture {
    let (mine, peer) = UnixStream::pair().unwrap();
    let f = create(
        mine,
        peer,
        Arc::new(Tls {
            state: Mutex::new(tls),
            changed: Condvar::new(),
        }),
    );
    // The create gives the relay's socket the larger buffers each way.
    let larger = (SOCKET_BUFFER_BYTES, SOCKET_BUFFER_BYTES);
    assert_eq!(buffers(f.fd), larger, "the relay's socket buffers");
    f
}
fn create(mine: UnixStream, peer: UnixStream, tls: Arc<Tls>) -> Fixture {
    // The socket carries no SO_NOSIGPIPE: the relay's sends carry
    // MSG_NOSIGNAL themselves.
    let fd = mine.into_raw_fd();
    let socket = socket_inode(fd).unwrap();
    // SAFETY: fd is exclusively owned and transfers on success; the fixture
    // keeps the remote alive past destroy.
    let relay = unsafe { RotorFSRelayCreate(fd, context(&tls), &IO) };
    assert!(!relay.is_null());
    // The relay waits only in poll: its socket answers every call at once.
    assert!(nonblocking(fd), "the relay's socket blocks");
    Fixture {
        relay,
        fd,
        socket,
        tls,
        peer: Some(peer),
    }
}
impl Fixture {
    fn tls_state(&self) -> MutexGuard<'_, TlsState> {
        lock(&self.tls.state)
    }
    fn peer(&self) -> &UnixStream {
        self.peer.as_ref().expect("the case closed the peer")
    }
    fn open(&self) -> bool {
        socket_inode(self.fd) == Some(self.socket)
    }
    /// Runs one pump on its own thread, as the native caller does.
    fn spawn(&self, upload: bool) -> Pump {
        let relay = Shared(self.relay);
        // The pump keeps the remote alive even when the test fails first.
        let tls = Arc::clone(&self.tls);
        let (sender, done) = mpsc::channel();
        let thread = thread::spawn(move || {
            relay.pump(upload);
            drop(tls);
            // The test may have stopped waiting.
            let _ = sender.send(());
        });
        Pump { thread, done }
    }
    /// Runs one pump on its own thread until it returns, failing instead of
    /// hanging.
    fn run(&self, upload: bool, what: &str) {
        self.spawn(upload).join(what);
    }
    /// Starts the upload and returns once it has found nothing to read and
    /// waits in poll(2) for a slice.
    fn upload_waiting(&self) -> Pump {
        let polls = control_hooks::watch_poll(self.fd);
        let up = self.spawn(true);
        assert_slice(polls.began(STALL), "the upload's first wait");
        up
    }
    /// Cancels twice, then destroys. Cancellation shuts the descriptor down
    /// and cancels the remote once, keeping both; destroy closes the
    /// descriptor and releases the remote exactly once. Answers the peer,
    /// unless the case closed it.
    fn finish(self) -> Option<UnixStream> {
        // SAFETY: no pump is running; the handle is live until destroy.
        unsafe {
            RotorFSRelayCancel(self.relay);
            RotorFSRelayCancel(self.relay);
        }
        assert!(self.open(), "cancel closed the relay descriptor");
        assert_eq!(self.tls_state().releases, 0);
        // SAFETY: both pump calls have returned; the unique handle is consumed once.
        unsafe { RotorFSRelayDestroy(self.relay) };
        self.end();
        self.peer
    }
    fn end(&self) {
        assert!(!self.open(), "destroy left the relay descriptor open");
        let tls = self.tls_state();
        assert_eq!((tls.cancels, tls.releases), (1, 1));
        assert!(
            !tls.released_uncancelled,
            "the remote was released before it was cancelled"
        );
    }
}

#[test]
fn invalid_create_has_no_side_effects() {
    let (mine, peer) = UnixStream::pair().unwrap();
    let socket = socket_inode(mine.as_raw_fd()).unwrap();
    let defaults = buffers(mine.as_raw_fd());
    let tls = Arc::new(Tls::default());
    // SAFETY: each call is refused before it reads the table or takes the descriptor.
    unsafe {
        assert!(RotorFSRelayCreate(mine.as_raw_fd(), context(&tls), ptr::null()).is_null());
        assert!(RotorFSRelayCreate(-1, context(&tls), &IO).is_null());
        assert!(RotorFSRelayCreate(mine.as_raw_fd(), ptr::null_mut(), &IO).is_null());
    }
    assert_eq!(socket_inode(mine.as_raw_fd()), Some(socket));
    assert!(
        !nonblocking(mine.as_raw_fd()),
        "a refused create set O_NONBLOCK"
    );
    assert_eq!(
        buffers(mine.as_raw_fd()),
        defaults,
        "a refused create sized the buffers"
    );
    let s = lock(&tls.state);
    assert_eq!((s.cancels, s.releases), (0, 0));
    drop(s);
    // The same descriptor and remote still make a relay that ends cleanly.
    create(mine, peer, tls).finish();
    // SAFETY: destroying null does nothing.
    unsafe { RotorFSRelayDestroy(ptr::null_mut()) };
}

#[test]
fn a_descriptor_that_refuses_o_nonblock_still_makes_a_relay() {
    // A kqueue refuses O_NONBLOCK, as no Unix socket has been seen to.
    // SAFETY: kqueue takes no arguments.
    let fd = unsafe { libc::kqueue() };
    assert!(fd >= 0);
    // SAFETY: the kqueue just made, which this test owns.
    let refused = set_nonblocking(unsafe { BorrowedFd::borrow_raw(fd) });
    assert_eq!(refused, Err(libc::ENOTTY));
    let tls = Arc::new(Tls::default());
    // SAFETY: fd is exclusively owned and transfers on success; the test
    // keeps the remote alive past destroy.
    let relay = unsafe { RotorFSRelayCreate(fd, context(&tls), &IO) };
    assert!(
        !relay.is_null(),
        "a descriptor that refuses O_NONBLOCK made no relay"
    );
    let closes = control_hooks::watch_close(fd);
    // SAFETY: no pump ran; the unique handle is consumed once.
    unsafe { RotorFSRelayDestroy(relay) };
    assert!(closes.closed(), "destroy left the descriptor open");
    let s = lock(&tls.state);
    assert_eq!((s.cancels, s.releases), (1, 1));
}

#[test]
fn a_socket_that_refuses_the_buffer_sizes_still_makes_a_relay_that_relays_both_ways() {
    let payload = large();
    for refused in [
        &[libc::SO_SNDBUF][..],
        &[libc::SO_RCVBUF],
        &[libc::SO_SNDBUF, libc::SO_RCVBUF],
    ] {
        let (mine, peer) = UnixStream::pair().unwrap();
        let (send, receive) = buffers(mine.as_raw_fd());
        assert!(send < SOCKET_BUFFER_BYTES && receive < SOCKET_BUFFER_BYTES);
        for &name in refused {
            control_hooks::fail_next_setsockopt(mine.as_raw_fd(), name, libc::ENOBUFS);
        }
        let tls = Arc::new(Tls {
            state: Mutex::new(TlsState {
                incoming: payload,
                ..Default::default()
            }),
            changed: Condvar::new(),
        });
        let f = create(mine, peer, tls);
        // A refused size keeps the kernel's default, and the other one is
        // still the relay's.
        let size = |name, default| {
            if refused.contains(&name) {
                default
            } else {
                SOCKET_BUFFER_BYTES
            }
        };
        let expected = (size(libc::SO_SNDBUF, send), size(libc::SO_RCVBUF, receive));
        assert_eq!(buffers(f.fd), expected, "refused {refused:?}");
        // The relay moves bytes both ways all the same: an upload, and a
        // download larger than the socket's buffers.
        f.peer().write_all(b"upload payload").unwrap();
        f.peer().shutdown(Shutdown::Write).unwrap();
        f.run(true, "the upload");
        assert_eq!(f.tls_state().sent, b"upload payload");
        let mut peer = f.peer().try_clone().unwrap();
        let reader = thread::spawn(move || {
            let mut received = vec![0; payload.len()];
            peer.read_exact(&mut received).unwrap();
            received
        });
        f.run(false, "the download");
        assert!(
            reader.join().unwrap() == payload,
            "the peer read other bytes"
        );
        f.finish();
    }
}

#[test]
fn an_upload_waiting_in_poll_relays_what_arrives_and_ends_at_the_peer_s_shutdown() {
    let f = install(TlsState {
        hold_write: true,
        ..Default::default()
    });
    let up = f.upload_waiting();
    // A slice that ends with nothing to read leaves the upload waiting: it
    // polls again.
    let polls = control_hooks::watch_poll(f.fd);
    assert_slice(polls.began(STALL), "the upload's wait after an empty slice");
    drop(polls);
    f.peer().write_all(b"upload payload").unwrap();
    // The upload's remote write is held, so no poll begins until it returns:
    // the next one the watch sees is the wait after the payload.
    drop(wait_until(
        &f.tls.changed,
        f.tls_state(),
        "the payload's remote write",
        |s| s.write_held,
    ));
    let polls = control_hooks::watch_poll(f.fd);
    f.tls_state().leave = true;
    f.tls.changed.notify_all();
    assert_slice(polls.began(STALL), "the upload's wait after the payload");
    drop(wait_until(
        &f.tls.changed,
        f.tls_state(),
        "the payload's remote writes",
        |s| s.sent == b"upload payload",
    ));
    f.peer().shutdown(Shutdown::Write).unwrap();
    up.join("the upload");
    let t = f.tls_state();
    assert_eq!((t.sent.as_slice(), t.cancels), (&b"upload payload"[..], 0));
    drop(t);
    f.finish();
}

#[test]
fn an_upload_waiting_in_poll_ends_when_the_peer_closes() {
    let mut f = install(TlsState::default());
    let up = f.upload_waiting();
    drop(f.peer.take());
    up.join("the upload");
    let t = f.tls_state();
    assert!(t.sent.is_empty() && t.writes == 0 && t.cancels == 0);
    drop(t);
    f.finish();
}

#[test]
fn an_upload_waiting_in_poll_ends_at_the_relay_s_own_shutdown() {
    let f = install(TlsState::default());
    let up = f.upload_waiting();
    // SAFETY: the handle is live; cancel is thread-safe.
    unsafe { RotorFSRelayCancel(f.relay) };
    up.join("the upload");
    assert!(f.open(), "cancel closed the relay descriptor");
    assert!(f.tls_state().sent.is_empty());
    // The cancel shut the relay's end down: the peer reads the end of the
    // stream.
    assert_eq!(f.peer().read(&mut [0; 8]).unwrap(), 0);
    f.finish();
}

#[test]
fn an_upload_whose_shutdown_wake_is_lost_ends_within_a_slice_of_the_cancel() {
    let f = install(TlsState::default());
    let up = f.upload_waiting();
    // The relay's shutdown leaves the socket as it was, as if the wake it
    // delivers were lost: only the upload's next slice can see the cancel.
    control_hooks::fail_next_shutdown(f.fd, libc::EIO);
    // SAFETY: the handle is live; cancel is thread-safe.
    unsafe { RotorFSRelayCancel(f.relay) };
    up.join("the upload");
    assert_eq!(f.tls_state().cancels, 1);
    // Nothing shut the relay's end down: the peer has nothing to read, not
    // the end of the stream.
    f.peer().set_nonblocking(true).unwrap();
    let pending = f.peer().read(&mut [0]).map_err(|error| error.kind());
    assert_eq!(pending, Err(io::ErrorKind::WouldBlock));
    f.finish();
}

#[test]
fn an_upload_retries_interrupted_receives_and_relays_every_byte() {
    let f = install(TlsState::default());
    let script = control_hooks::script(f.fd, &[Step::Fail(libc::EINTR); 2], &[]);
    let polls = control_hooks::watch_poll(f.fd);
    f.peer().write_all(b"upload payload").unwrap();
    f.peer().shutdown(Shutdown::Write).unwrap();
    f.run(true, "the upload");
    assert_eq!(f.tls_state().sent, b"upload payload");
    // Two interrupted receives, the payload, then the end of the stream, each
    // a recv that does not wait, of a whole chunk into the pump's one buffer;
    // the bytes were there, so nothing waited in poll.
    assert_eq!(polls.began(Duration::ZERO), None, "the upload polled");
    let calls = script.calls();
    assert_eq!(calls.len(), 4, "{calls:?}");
    let first = calls[0];
    assert!(!first.sending && first.flags == libc::MSG_DONTWAIT && first.length == CHUNK);
    assert!(calls.iter().all(|&call| call == first), "{calls:?}");
    f.finish();
}

#[test]
fn a_download_retries_interrupted_sends_and_lends_the_remote_bytes_through_short_ones() {
    let payload: &'static [u8] = b"download payload";
    let f = install(TlsState {
        incoming: payload,
        ..Default::default()
    });
    let mut sends = vec![Step::Fail(libc::EINTR); 2];
    sends.push(Step::Fail(libc::EAGAIN));
    sends.extend([Step::Short(3); 6]);
    let script = control_hooks::script(f.fd, &[], &sends);
    f.run(false, "the download");
    // Two interrupted sends, one that found no room and waited in poll, then
    // six of at most three bytes. Each is lent the remote read's own bytes
    // from where the last one stopped, and each carries MSG_NOSIGNAL alone:
    // a peer that closed is EPIPE, never SIGPIPE, on a socket without
    // SO_NOSIGPIPE. (This binary ignores SIGPIPE, as every Rust program does,
    // so the flag is what a case can see.)
    let base = payload.as_ptr() as usize;
    let expected: Vec<Call> = [0, 0, 0, 0, 3, 6, 9, 12, 15]
        .into_iter()
        .map(|at| Call {
            sending: true,
            bytes: base + at,
            length: payload.len() - at,
            flags: libc::MSG_NOSIGNAL,
        })
        .collect();
    assert_eq!(script.calls(), expected);
    // The download waited in poll once after the send that found no room,
    // and once before each send after a short one, which filled the socket
    // as far as the download knew.
    assert_eq!(script.polls(), 6);
    // One remote read delivers the payload, the next one ends the pump.
    assert_eq!(f.tls_state().reads, 2);
    // Cancellation shuts the relay's end down, so the peer reads what was
    // relayed and then the end of the stream.
    let mut received = Vec::new();
    let mut peer = f.finish().unwrap();
    peer.read_to_end(&mut received).unwrap();
    assert_eq!(received, payload);
}

#[test]
fn a_download_larger_than_the_socket_buffers_reaches_the_peer_whole() {
    let payload = large();
    let f = install(TlsState {
        incoming: payload,
        ..Default::default()
    });
    let mut peer = f.peer().try_clone().unwrap();
    let reader = thread::spawn(move || {
        let mut received = vec![0; payload.len()];
        peer.read_exact(&mut received).unwrap();
        received
    });
    f.run(false, "the download");
    assert!(
        reader.join().unwrap() == payload,
        "the peer read other bytes"
    );
    assert_eq!(f.tls_state().reads, 2);
    f.finish();
}

#[test]
fn a_download_into_a_full_local_socket_waits_in_poll_slices_and_ends_within_a_slice_of_the_cancel()
{
    let payload = large();
    let f = install(TlsState {
        incoming: payload,
        ..Default::default()
    });
    // The peer never reads, so the download fills the socket and waits for
    // room in poll, never in send.
    let polls = control_hooks::watch_poll(f.fd);
    let down = f.spawn(false);
    assert_slice(polls.began(STALL), "the download's first wait for room");
    drop(polls);
    // A slice that ends with no room leaves the download waiting: it polls
    // again.
    let polls = control_hooks::watch_poll(f.fd);
    assert_slice(polls.began(STALL), "the download's wait after a full slice");
    drop(polls);
    // The relay's shutdown leaves the socket as it was, as if the wake it
    // delivers were lost: only the download's next slice can see the cancel.
    control_hooks::fail_next_shutdown(f.fd, libc::EIO);
    // SAFETY: the handle is live; cancel is thread-safe.
    unsafe { RotorFSRelayCancel(f.relay) };
    down.join("the download");
    assert_eq!(f.tls_state().reads, 1, "read after cancel");
    // What the socket held reaches the peer once destroy closes the relay's
    // end: a cut-short prefix of the payload.
    let mut received = Vec::new();
    let mut peer = f.finish().unwrap();
    peer.read_to_end(&mut received).unwrap();
    assert!(
        !received.is_empty() && received.len() < payload.len() && payload.starts_with(&received),
        "the peer read {} bytes, not a cut-short prefix",
        received.len()
    );
}

#[test]
fn local_and_remote_failures_end_the_pump_with_nothing_relayed() {
    /// What the peer does before the pump starts.
    #[derive(Clone, Copy, Debug)]
    enum Before {
        Sends(&'static [u8]),
        ShutsDown,
        Closes,
    }
    let tls = |change: fn(&mut TlsState)| {
        let mut state = TlsState {
            incoming: b"payload",
            ..Default::default()
        };
        change(&mut state);
        state
    };
    let nothing: &[Step] = &[];
    // Each case: upload or download, the remote's behavior, what the peer
    // does first, the steps scripted on the relay's recv and send calls, and
    // the calls the pump makes (local receives and sends, remote reads and
    // writes). A pump that took a failure for progress would call again:
    // the next call is real, and the counts and the peer see it. A failed
    // local read has a byte waiting behind it, so an upload that polled
    // first would still reach it.
    let cases = [
        (
            "local end of stream",
            true,
            tls(|_| {}),
            Before::ShutsDown,
            nothing,
            nothing,
            [1, 0, 0, 0],
        ),
        (
            "local read fails",
            true,
            tls(|_| {}),
            Before::Sends(b"x"),
            &[Step::Fail(libc::EIO)][..],
            nothing,
            [1, 0, 0, 0],
        ),
        (
            "local read overruns",
            true,
            tls(|_| {}),
            Before::Sends(b"x"),
            &[Step::Claim(CHUNK as isize + 1)][..],
            nothing,
            [1, 0, 0, 0],
        ),
        (
            "local write fails",
            false,
            tls(|_| {}),
            Before::Closes,
            nothing,
            nothing,
            [0, 1, 1, 0],
        ),
        (
            "local write overruns",
            false,
            tls(|_| {}),
            Before::Sends(b""),
            nothing,
            &[Step::Claim(b"payload".len() as isize + 1)][..],
            [0, 1, 1, 0],
        ),
        (
            "local write makes no progress",
            false,
            tls(|_| {}),
            Before::Sends(b""),
            nothing,
            &[Step::Claim(0)][..],
            [0, 1, 1, 0],
        ),
        (
            "remote read fails",
            false,
            tls(|s| s.fail_read = true),
            Before::Sends(b""),
            nothing,
            nothing,
            [0, 0, 1, 0],
        ),
        (
            "remote write fails",
            true,
            tls(|s| s.fail_write = true),
            Before::Sends(b"x"),
            nothing,
            nothing,
            [1, 0, 0, 1],
        ),
    ];
    for (name, upload, tls, before, receives, sends, calls) in cases {
        let mut f = install(tls);
        let script = control_hooks::script(f.fd, receives, sends);
        match before {
            Before::Sends(bytes) => f.peer().write_all(bytes).unwrap(),
            Before::ShutsDown => f.peer().shutdown(Shutdown::Write).unwrap(),
            Before::Closes => drop(f.peer.take()),
        }
        f.run(upload, name);
        let local = script.calls();
        let sent = local.iter().filter(|call| call.sending).count() as u32;
        let t = f.tls_state();
        let made = [local.len() as u32 - sent, sent, t.reads, t.writes];
        assert_eq!(made, calls, "{name}: {local:?}");
        assert!(t.sent.is_empty(), "{name}");
        drop(t);
        // Nor did anything reach the local side: the peer reads the end at once.
        if let Some(mut peer) = f.finish() {
            assert_eq!(peer.read(&mut [0; 8]).unwrap(), 0, "{name}");
        }
    }
}

#[test]
fn cancel_ends_both_pumps_and_the_descriptor_outlives_an_outstanding_remote_read() {
    let f = install(TlsState {
        block: true,
        ..Default::default()
    });
    // The upload waits in poll for its local socket, the download in a held
    // remote read.
    let up = f.upload_waiting();
    let down = f.spawn(false);
    drop(wait_until(
        &f.tls.changed,
        f.tls_state(),
        "the download's remote read",
        |s| s.entered,
    ));
    // SAFETY: the handle is live; cancel is thread-safe and idempotent.
    unsafe {
        RotorFSRelayCancel(f.relay);
        RotorFSRelayCancel(f.relay);
    }
    up.join("the upload");
    let tls = f.tls_state();
    assert_eq!((tls.cancels, tls.releases), (1, 0));
    drop(tls);
    // With the remote read outstanding the relay keeps its descriptor, so no
    // new descriptor can take its number.
    assert!(f.open(), "cancel closed the relay descriptor");
    let another = File::open("/dev/null").unwrap();
    assert_ne!(another.as_raw_fd(), f.fd);
    f.tls_state().leave = true;
    f.tls.changed.notify_all();
    down.join("the download");
    // SAFETY: both pump calls have returned; the unique handle is consumed once.
    unsafe { RotorFSRelayDestroy(f.relay) };
    f.end();
    // Destroy closed its own descriptor and nothing else.
    assert!(another.metadata().is_ok());
}

#[test]
fn cancel_landing_inside_a_callback_stops_the_pump_before_its_next_call() {
    // The upload's remote write has taken a chunk when cancel lands, with
    // more bytes waiting behind it.
    let f = install(TlsState {
        hold_write: true,
        ..Default::default()
    });
    let script = control_hooks::script(f.fd, &[], &[]);
    f.peer().write_all(b"x").unwrap();
    let up = f.spawn(true);
    drop(wait_until(
        &f.tls.changed,
        f.tls_state(),
        "the upload's remote write",
        |s| s.write_held,
    ));
    f.peer().write_all(b"y").unwrap();
    // SAFETY: the handle is live; cancel is thread-safe.
    unsafe { RotorFSRelayCancel(f.relay) };
    f.tls_state().leave = true;
    f.tls.changed.notify_all();
    up.join("the upload");
    let t = f.tls_state();
    assert_eq!((t.sent.as_slice(), t.writes), (&b"x"[..], 1));
    drop(t);
    // The recv that took "x" is the upload's only local call: the cancel's
    // own shutdown would answer another with the end of the stream, so only
    // the call itself shows the pump went on.
    let calls = script.calls();
    assert!(
        calls.len() == 1 && !calls[0].sending,
        "a local call after cancel: {calls:?}"
    );
    f.finish();
    // The download's remote read has handed the relay more than the socket
    // holds when cancel lands, so the download is sending, or waiting in poll
    // for room, which the shutdown wakes: it sends no more and reads the
    // remote no more.
    let payload = large();
    let f = install(TlsState {
        incoming: payload,
        ..Default::default()
    });
    let down = f.spawn(false);
    drop(wait_until(
        &f.tls.changed,
        f.tls_state(),
        "the download's delivery",
        |s| s.delivered,
    ));
    // SAFETY: as above.
    unsafe { RotorFSRelayCancel(f.relay) };
    down.join("the download");
    assert_eq!(f.tls_state().reads, 1, "read after cancel");
    let mut received = Vec::new();
    let mut peer = f.finish().unwrap();
    peer.read_to_end(&mut received).unwrap();
    assert!(
        received.len() < payload.len() && payload.starts_with(&received),
        "the peer read {} bytes, not a cut-short prefix",
        received.len()
    );
}

#[test]
fn bytes_a_remote_read_lends_after_cancel_never_reach_the_peer() {
    // The download's remote read is held when cancel lands, then lends its
    // bytes anyway. The relay sends none of them. While the peer is connected,
    // the cancel's shutdown makes a send fail. Once the peer has shut its
    // writing down, macOS refuses the relay's own shutdown (ENOTCONN) and
    // leaves its sending open, so a send would still reach the peer: only the
    // relay's stopped check keeps the bytes back.
    for half_closed in [false, true] {
        let f = install(TlsState {
            block: true,
            lend_after_cancel: true,
            incoming: b"abc",
            ..Default::default()
        });
        if half_closed {
            f.peer().shutdown(Shutdown::Write).unwrap();
        }
        let script = control_hooks::script(f.fd, &[], &[]);
        let down = f.spawn(false);
        drop(wait_until(
            &f.tls.changed,
            f.tls_state(),
            "the download's remote read",
            |s| s.entered,
        ));
        // SAFETY: the handle is live; cancel is thread-safe.
        unsafe { RotorFSRelayCancel(f.relay) };
        f.tls_state().leave = true;
        f.tls.changed.notify_all();
        down.join("the download");
        let t = f.tls_state();
        assert!(
            t.delivered,
            "half closed {half_closed}: the read lent nothing"
        );
        // The relay refused the bytes, so the read failed and the pump ended.
        assert_eq!(t.reads, 1, "half closed {half_closed}: read after cancel");
        drop(t);
        let calls = script.calls();
        assert!(
            calls.is_empty(),
            "half closed {half_closed}: a local call after cancel: {calls:?}"
        );
        let mut received = Vec::new();
        let mut peer = f.finish().unwrap();
        peer.read_to_end(&mut received).unwrap();
        assert!(
            received.is_empty(),
            "half closed {half_closed}: the peer read {received:?} after cancel"
        );
    }
}

#[test]
fn destroy_after_both_pumps_end_on_their_own_cancels_the_remote_before_it_releases_it() {
    let f = install(TlsState::default());
    f.peer().shutdown(Shutdown::Write).unwrap();
    f.run(true, "the upload");
    f.run(false, "the download");
    // The upload read the end of the stream and the download the remote's
    // end; nothing cancelled the remote.
    let t = f.tls_state();
    assert_eq!([t.reads, t.writes, t.cancels], [1, 0, 0]);
    drop(t);
    // Nor did anything shut the relay's end down: the peer has nothing to
    // read, not the end of the stream.
    f.peer().set_nonblocking(true).unwrap();
    let pending = f.peer().read(&mut [0]).map_err(|error| error.kind());
    assert_eq!(pending, Err(io::ErrorKind::WouldBlock));
    // SAFETY: both pump calls have returned; the unique handle is consumed once.
    unsafe { RotorFSRelayDestroy(f.relay) };
    f.end();
}

/// The rules by which the relay whose upload pumped on `thread` refused a
/// hello, one for each line it wrote to the unified log. The upload's pump
/// writes them, and a test that reads only its own pump's lines counts
/// nothing of a relay that another test runs beside it. Every line a relay
/// writes about a hello is one of the fixed lines, at the error level, and
/// so carries nothing of any hello: the tests' hellos are full of bytes that
/// would show.
pub(super) fn refusals(thread: ThreadId) -> Vec<String> {
    const RULES: [&str; 6] = [
        "link_hello",
        "attach_unbound",
        "not_attach",
        "query",
        "route",
        "link_id",
    ];
    let lines = crate::iokit_hooks::logged_by(thread, "relay_hello_refused");
    lines
        .into_iter()
        .map(|(kind, line)| {
            let rule = line.strip_prefix("event=relay_hello_refused rule=");
            assert!(rule.is_some_and(|rule| RULES.contains(&rule)), "{line}");
            assert_eq!(kind, libc::OS_LOG_TYPE_ERROR);
            rule.unwrap().to_owned()
        })
        .collect()
}

/// A relay that is not bound to a folder's attachment passes no link hello
/// and no attaching hello. One it refuses is named once in the log, by the
/// rule that refused it and nothing else. Its connection to the server presents the
/// Agent's certificate, and with it the first would make a link, and retire
/// every link the server has to this Mac, and the second would open a
/// channel on the Agent's link: only the Agent sends the one, and only a
/// bound relay passes the other. The relay stops before the last byte of
/// such a hello's flags has gone, so the server never has the hello whole,
/// however the extension's writes cut it. Every other hello passes
/// unchanged, with what follows it.
#[test]
fn a_relay_that_is_not_bound_passes_no_link_and_no_attaching_hello() {
    const HELLO: usize = size_of::<protocol::TLShareHelloWire>();
    /// The bytes of a hello before the last one of its flags.
    const AHEAD: usize = 11;
    let hello = |flags: u64| {
        let mut bytes: Vec<u8> = (0..HELLO + 100).map(|at| (at % 251) as u8 + 1).collect();
        bytes[..4].copy_from_slice(&(protocol::TLShareHelloMagic as u32).to_be_bytes());
        bytes[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        bytes[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
        bytes
    };
    let write = protocol::TLShareFlagReadWrite as u64;
    let query = protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRequireRDMA as u64;
    let cases = [
        ("a lane's hello", write, None),
        (
            "a TCP session's",
            write | protocol::TLShareFlagBulkTCP as u64,
            None,
        ),
        (
            "a metadata sibling's",
            protocol::TLShareFlagMetadataOnly as u64,
            None,
        ),
        (
            "a link hello",
            query | protocol::TLShareFlagLink as u64,
            Some("link_hello"),
        ),
        (
            "an attaching hello",
            write | protocol::TLShareFlagAttach as u64,
            Some("attach_unbound"),
        ),
        (
            "a link hello that attaches",
            query | (protocol::TLShareFlagLink | protocol::TLShareFlagAttach) as u64,
            Some("link_hello"),
        ),
    ];
    for (name, flags, refused) in cases {
        let passes = refused.is_none();
        let stream = hello(flags);
        // The hello and what follows in one write, and cut before the last
        // byte of the flags.
        for cut in [0, AHEAD] {
            let f = install(TlsState::default());
            let up = f.spawn(true);
            let pump = up.id();
            if cut != 0 {
                f.peer().write_all(&stream[..cut]).unwrap();
                // What comes ahead of the flags' last byte says nothing a
                // server acts on, and passes as it comes.
                drop(wait_until(
                    &f.tls.changed,
                    f.tls_state(),
                    "the bytes ahead of the flags",
                    |s| s.sent == stream[..cut],
                ));
            }
            f.peer().write_all(&stream[cut..]).unwrap();
            if passes {
                f.peer().shutdown(Shutdown::Write).unwrap();
            }
            // A refused hello ends the upload by itself, and the relay with
            // it: the remote is cancelled.
            up.join(name);
            let t = f.tls_state();
            if passes {
                assert!(t.sent == stream, "{name}, cut at {cut}");
                assert_eq!(t.cancels, 0, "{name}, cut at {cut}");
            } else {
                assert!(t.sent == stream[..cut], "{name}, cut at {cut}");
                assert_eq!(t.cancels, 1, "{name}, cut at {cut}");
            }
            drop(t);
            // The refusal is in the log when the upload has ended: one line
            // from its pump that names its rule, and none for a hello that
            // passes.
            assert_eq!(refusals(pump), refused.as_slice(), "{name}, cut at {cut}");
            f.finish();
        }
    }
}
