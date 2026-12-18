//! The helper engines' shared pieces, and the fixtures the peer proof, route
//! probe and route proof tests share: a channel table over one end of a
//! socketpair that keeps the RotorFSChannelIO contract, two made-up devices
//! joined as two Macs' Thunderbolt ports are, and a frozen clock for the
//! threads that wait on each other over them.
use super::*;
use crate::{
    channel::{ChannelIo, ChannelTable},
    clock_hooks,
    ibv::{
        self,
        fake::{self, Calls, Device},
    },
};
use errno::errno;
use std::{
    cell::Cell,
    collections::VecDeque,
    ffi::c_void,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    slice,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU32, AtomicUsize, Ordering::SeqCst},
    },
    time::{Duration, Instant},
};

/// How often a channel's host saw it cancelled and released.
#[derive(Default)]
pub(crate) struct HostCalls {
    pub(crate) cancels: AtomicUsize,
    pub(crate) releases: AtomicUsize,
}
/// A channel over one end of a socketpair, whose TLS peer presents
/// `fingerprint` and `certificate`. A retain is its own duplicate of the
/// descriptor.
pub(crate) struct Socket {
    fd: OwnedFd,
    fingerprint: [u8; 64],
    certificate: Vec<u8>,
    /// The errno each identity copy returns after it copied all the same:
    /// (fingerprint, certificate).
    pub(crate) copy_errors: (c_int, c_int),
    pub(crate) calls: Arc<HostCalls>,
}
impl Socket {
    pub(crate) fn new(fd: OwnedFd, fingerprint: &[u8; 64], certificate: &[u8]) -> Self {
        Self {
            fd,
            fingerprint: *fingerprint,
            certificate: certificate.to_vec(),
            copy_errors: (0, 0),
            calls: Arc::default(),
        }
    }
    /// The channel pointer a run takes; socket_release frees it.
    pub(crate) fn into_channel(self) -> *mut c_void {
        Box::into_raw(Box::new(self)).cast()
    }
}
/// Releases a channel into_channel made.
///
/// # Safety
/// The channel, released once, which nothing uses any more.
pub(crate) unsafe fn release(channel: *mut c_void) {
    // SAFETY: the caller's channel.
    unsafe { socket_release(channel) };
}
/// # Safety
/// A live socket channel.
unsafe fn socket<'a>(channel: *mut c_void) -> &'a Socket {
    // SAFETY: the caller's live channel.
    unsafe { &*channel.cast::<Socket>() }
}
fn poll(fd: c_int, events: i16, timeout: c_int) -> (c_int, i16) {
    let mut event = libc::pollfd {
        fd,
        events,
        revents: 0,
    };
    // SAFETY: one exclusive poll record.
    let ready = unsafe { libc::poll(&mut event, 1, timeout) };
    (ready, event.revents)
}
unsafe extern "C" fn socket_read(
    channel: *mut c_void,
    bytes: *mut u8,
    length: usize,
    timeout: c_int,
) -> isize {
    // SAFETY: the run's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, timeout) {
        (0, _) => return 0,
        (ready, _) if ready < 0 => return -(errno().0 as isize),
        _ => {}
    }
    // SAFETY: the run's writable range.
    match unsafe { libc::recv(fd, bytes.cast(), length, libc::MSG_DONTWAIT) } {
        count if count > 0 => count,
        0 => -(libc::ECONNRESET as isize),
        _ if matches!(errno().0, libc::EAGAIN | libc::EINTR) => 0,
        _ => -(errno().0 as isize),
    }
}
/// Refuses an empty write, as the TLS channel does.
unsafe extern "C" fn socket_write(
    channel: *mut c_void,
    bytes: *const u8,
    length: usize,
    timeout: c_int,
) -> c_int {
    if length == 0 {
        return libc::EINVAL;
    }
    // SAFETY: the run's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    let deadline = queue::monotonic() + timeout as f64 / 1000.;
    let mut done = 0;
    while done < length {
        if queue::monotonic() >= deadline {
            return libc::ETIMEDOUT;
        }
        if poll(fd, libc::POLLOUT, 10).0 <= 0 {
            continue;
        }
        // SAFETY: the run's initialized range.
        let count = unsafe {
            libc::send(
                fd,
                bytes.add(done).cast(),
                length - done,
                libc::MSG_DONTWAIT,
            )
        };
        if count < 0 && matches!(errno().0, libc::EAGAIN | libc::EINTR) {
            continue;
        }
        if count <= 0 {
            return queue::errno_or(libc::EIO);
        }
        done += count as usize;
    }
    0
}
unsafe extern "C" fn socket_finish(channel: *mut c_void, _: c_int) -> c_int {
    // SAFETY: the run's live channel and its own descriptor.
    unsafe { libc::shutdown(socket(channel).fd.as_raw_fd(), libc::SHUT_WR) }
}
/// 1 when a byte can be read, 0 after the timeout, and a negated
/// ECONNRESET once the peer closed and nothing is left to read.
unsafe extern "C" fn socket_wait_readable(channel: *mut c_void, timeout: c_int) -> c_int {
    // SAFETY: the run's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, timeout) {
        (0, _) => return 0,
        (ready, _) if ready < 0 => return -errno().0,
        _ => {}
    }
    let mut byte = 0u8;
    // SAFETY: one writable byte, peeked, never consumed.
    let peeked = unsafe {
        libc::recv(
            fd,
            (&raw mut byte).cast(),
            1,
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        )
    };
    match peeked {
        1 => 1,
        0 => -libc::ECONNRESET,
        _ if errno().0 == libc::EAGAIN => 0,
        _ => -queue::errno_or(libc::EIO),
    }
}
unsafe extern "C" fn socket_peer_closed(channel: *mut c_void) -> c_int {
    // SAFETY: the run's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, 0) {
        (ready, revents) if ready > 0 && revents & libc::POLLHUP != 0 => libc::ECONNRESET,
        _ => 0,
    }
}
unsafe extern "C" fn socket_cancel(channel: *mut c_void) {
    // SAFETY: the run's live channel.
    let socket = unsafe { socket(channel) };
    socket.calls.cancels.fetch_add(1, SeqCst);
    // SAFETY: the channel's own descriptor.
    unsafe { libc::shutdown(socket.fd.as_raw_fd(), libc::SHUT_RDWR) };
}
unsafe extern "C" fn socket_retain(channel: *mut c_void) -> *mut c_void {
    // SAFETY: the run's live channel.
    let socket = unsafe { socket(channel) };
    Socket {
        fd: socket.fd.try_clone().unwrap(),
        fingerprint: socket.fingerprint,
        certificate: socket.certificate.clone(),
        copy_errors: socket.copy_errors,
        calls: Arc::clone(&socket.calls),
    }
    .into_channel()
}
unsafe extern "C" fn socket_release(channel: *mut c_void) {
    // SAFETY: one retain of a socket channel, dropped once.
    let socket = unsafe { Box::from_raw(channel.cast::<Socket>()) };
    socket.calls.releases.fetch_add(1, SeqCst);
}
unsafe extern "C" fn socket_link_class(_: *mut c_void) -> *const c_char {
    ptr::null()
}
unsafe extern "C" fn socket_arrival_interface(_: *mut c_void, _: *mut c_char) -> c_int {
    libc::ENOENT
}
unsafe extern "C" fn socket_peer_fingerprint(channel: *mut c_void, out: *mut c_char) -> c_int {
    // SAFETY: the run's live channel and its 65-byte output.
    unsafe {
        let socket = socket(channel);
        ptr::copy_nonoverlapping(socket.fingerprint.as_ptr(), out.cast(), 64);
        *out.add(64) = 0;
        socket.copy_errors.0
    }
}
unsafe extern "C" fn socket_peer_certificate(
    channel: *mut c_void,
    out: *mut u8,
    length: *mut usize,
) -> c_int {
    // SAFETY: the run's live channel and its output of `*length` bytes.
    unsafe {
        let socket = socket(channel);
        let certificate = &socket.certificate;
        if *length < certificate.len() {
            *length = certificate.len();
            return libc::EMSGSIZE;
        }
        ptr::copy_nonoverlapping(certificate.as_ptr(), out, certificate.len());
        *length = certificate.len();
        socket.copy_errors.1
    }
}
pub(crate) static SOCKETS: ChannelTable = ChannelTable {
    read: Some(socket_read),
    write: Some(socket_write),
    finish: Some(socket_finish),
    wait_readable: Some(socket_wait_readable),
    peer_closed: Some(socket_peer_closed),
    cancel: Some(socket_cancel),
    retain: Some(socket_retain),
    release: Some(socket_release),
    link_class: Some(socket_link_class),
    peer_fingerprint: Some(socket_peer_fingerprint),
    peer_certificate: Some(socket_peer_certificate),
    arrival_interface: Some(socket_arrival_interface),
};
/// A connected socketpair whose ends raise no SIGPIPE and close on exec.
pub(crate) fn pair() -> (OwnedFd, OwnedFd) {
    let mut ends = [0; 2];
    // SAFETY: an exclusive two-descriptor output.
    let made = unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM, 0, ends.as_mut_ptr()) };
    assert_eq!(made, 0);
    for fd in ends {
        let yes: c_int = 1;
        // SAFETY: a socket of the pair and an initialized option.
        unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                (&raw const yes).cast(),
                size_of::<c_int>() as libc::socklen_t,
            );
            libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        }
    }
    // SAFETY: the pair's descriptors are this call's alone.
    unsafe { (OwnedFd::from_raw_fd(ends[0]), OwnedFd::from_raw_fd(ends[1])) }
}
/// An unlinked file a run's records land in.
pub(crate) struct EventFile(std::fs::File);
impl EventFile {
    pub(crate) fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = format!(
            "/private/tmp/rotorfs-helper-events-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, SeqCst)
        );
        // A run killed before the remove below leaves the name, and a later
        // process may have its ID: such a file goes first.
        let _ = std::fs::remove_file(&path);
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        Self(file)
    }
    pub(crate) fn fd(&self) -> c_int {
        self.0.as_raw_fd()
    }
    pub(crate) fn text(&self) -> String {
        use std::os::unix::fs::FileExt;
        let length = self.0.metadata().unwrap().len() as usize;
        let mut bytes = vec![0; length];
        self.0.read_exact_at(&mut bytes, 0).unwrap();
        String::from_utf8(bytes).unwrap()
    }
}

/// Two made-up devices joined as two Macs' Thunderbolt ports are: a SEND
/// lands in the oldest receive the other side posted, or waits for its next
/// one, since Thunderbolt holds a SEND until a receive exists; both complete
/// once it lands. A side's tamper rewrites the frames it sends.
pub(crate) struct Wire {
    sides: Mutex<[Side; 2]>,
}
#[derive(Default)]
struct Side {
    /// Posted receives: (address, length, work ID).
    receives: VecDeque<(usize, u32, u64)>,
    /// Frames sent to this side before it posted a receive, each with the
    /// sender's work ID.
    waiting: VecDeque<(Vec<u8>, u64)>,
    sent: VecDeque<u64>,
    received: VecDeque<(u64, u32)>,
    tamper: Option<fn(&mut [u8])>,
}
impl Wire {
    fn sides(&self) -> MutexGuard<'_, [Side; 2]> {
        self.sides.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Rewrites every frame `side` sends from now on.
    pub(crate) fn tamper(&self, side: usize, tamper: fn(&mut [u8])) {
        self.sides()[side].tamper = Some(tamper);
    }
}
fn deliver(sides: &mut [Side; 2], to: usize) {
    while !sides[to].waiting.is_empty() && !sides[to].receives.is_empty() {
        let (frame, sent) = sides[to].waiting.pop_front().unwrap();
        let (address, capacity, id) = sides[to].receives.pop_front().unwrap();
        let length = frame.len().min(capacity as usize);
        // SAFETY: a receive the other side posted into its live slab, which
        // nothing reads until this completion is polled.
        unsafe {
            ptr::copy_nonoverlapping(
                frame.as_ptr(),
                ptr::with_exposed_provenance_mut(address),
                length,
            )
        };
        sides[to].received.push_back((id, length as u32));
        sides[1 - to].sent.push_back(sent);
    }
}
/// A device's poster, and each of its completion queues.
struct Port {
    wire: Arc<Wire>,
    side: usize,
}
struct Tag {
    wire: Arc<Wire>,
    side: usize,
    receive: bool,
}
unsafe extern "C" fn wire_post(
    native: *mut c_void,
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    // SAFETY: the device's port, which its Mac keeps.
    let port = unsafe { &*native.cast::<Port>() };
    let mut sides = port.wire.sides();
    let side = port.side;
    if send {
        // SAFETY: a SEND's registered range, untouched until it completes.
        let mut frame = unsafe { slice::from_raw_parts(bytes, length as usize) }.to_vec();
        if let Some(tamper) = sides[side].tamper {
            tamper(&mut frame);
        }
        sides[1 - side].waiting.push_back((frame, id));
        deliver(&mut sides, 1 - side);
    } else {
        sides[side]
            .receives
            .push_back((bytes.expose_provenance(), length, id));
        deliver(&mut sides, side);
    }
    0
}
unsafe extern "C" fn wire_poll(queue: *mut c_void, limit: c_int, records: *mut c_void) -> c_int {
    // SAFETY: the completion queue's tag, which its Mac keeps.
    let tag = unsafe { &*queue.cast::<Tag>() };
    let mut sides = tag.wire.sides();
    let side = &mut sides[tag.side];
    let mut found = 0;
    while found < limit as usize {
        let record = if tag.receive {
            side.received
                .pop_front()
                .map(|(id, length)| (ibv::IBV_WC_RECV, id, length))
        } else {
            side.sent.pop_front().map(|id| (ibv::IBV_WC_SEND, id, 0))
        };
        let Some((opcode, id, length)) = record else {
            break;
        };
        // SAFETY: the poll's output has room for `limit` records.
        unsafe {
            fake::complete(
                records.cast(),
                found,
                ibv::IBV_WC_SUCCESS,
                opcode,
                id,
                length,
            )
        };
        found += 1;
    }
    found as c_int
}
static WIRE: Calls = Calls {
    post: wire_post,
    poll: wire_poll,
};
/// One side of a wire: its device, its slab and its local peer record.
pub(crate) struct Mac {
    pub(crate) device: Box<Device>,
    pub(crate) slab: Vec<u8>,
    pub(crate) peer: [u8; PEER_BYTES],
    _port: Box<Port>,
    _tags: [Box<Tag>; 2],
}
impl Mac {
    /// The endpoint a run takes: no owner, and the device's objects over the
    /// slab, all of it data.
    pub(crate) fn endpoint(&mut self) -> Endpoint {
        let (slab, length) = (self.slab.as_mut_ptr(), self.slab.len());
        Endpoint {
            owner: ptr::null_mut(),
            view: self.device.view(slab, length, length),
            peer: self.peer,
            fence: Arc::new(crate::fence::Fence::new()),
            _link: None,
        }
    }
    /// The number of the device's queue pair, which its moves record.
    pub(crate) fn qp(&self) -> u32 {
        self.device.qp.qp_num
    }
}
/// Two Macs on one wire, each with a slab of `slab` bytes, whose ports carry
/// `gids`: LID 0x1234 + side, and queue pairs numbered for this wire alone,
/// so that each test reads its own moves.
pub(crate) fn linked(slab: usize, gids: [[u8; 16]; 2]) -> (Arc<Wire>, [Mac; 2]) {
    static NUMBERS: AtomicU32 = AtomicU32::new(0x1_0000);
    let first = NUMBERS.fetch_add(2, SeqCst);
    let wire = Arc::new(Wire {
        sides: Mutex::default(),
    });
    let mac = |side: usize| {
        let mut port = Box::new(Port {
            wire: Arc::clone(&wire),
            side,
        });
        let mut tags = [false, true].map(|receive| {
            Box::new(Tag {
                wire: Arc::clone(&wire),
                side,
                receive,
            })
        });
        let mut device = Device::with_calls(
            &WIRE,
            (&raw mut *port).cast(),
            (&raw mut *tags[0]).cast(),
            (&raw mut *tags[1]).cast(),
        );
        device.qp.qp_num = first + side as u32;
        let mut peer = [0; PEER_BYTES];
        peer[0..4].copy_from_slice(&(protocol::TLRangePeerMagic as u32).to_be_bytes());
        peer[4..8].copy_from_slice(&(protocol::TLRangeProtocolVersion as u32).to_be_bytes());
        peer[8..10].copy_from_slice(&(0x1234 + side as u16).to_be_bytes());
        peer[10..12].copy_from_slice(&1u16.to_be_bytes());
        peer[12..16].copy_from_slice(&(first + side as u32).to_be_bytes());
        peer[16..20].copy_from_slice(&(0x200 + side as u32).to_be_bytes());
        peer[20..36].copy_from_slice(&gids[side]);
        Mac {
            device,
            slab: vec![0; slab],
            peer,
            _port: port,
            _tags: tags,
        }
    };
    let macs = [mac(0), mac(1)];
    (wire, macs)
}
/// The moves made-up queue pair `qp` made: (state, destination).
pub(crate) fn moves(qp: u32) -> Vec<(u32, u32)> {
    crate::endpoint::tests::MADE_UP_MOVES
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .filter(|(moved, _, _)| *moved == qp)
        .map(|&(_, state, peer)| (state, peer))
        .collect()
}

/// Runs `f` with standard error captured, and returns what it wrote. The
/// descriptor is the process's, so only one capture runs at a time, and a
/// concurrent test's diagnostic could land in it: callers look for their
/// own lines. A thread reads the capture as it is written, so no writer
/// waits for room while `f` runs, and reads its end once standard error is
/// put back.
pub(crate) fn stderr_of(f: impl FnOnce()) -> String {
    static STDERR: Mutex<()> = Mutex::new(());
    let _held = STDERR.lock().unwrap_or_else(PoisonError::into_inner);
    let (read, write) = pair();
    let reading = std::thread::spawn(move || {
        let mut text = String::new();
        std::io::Read::read_to_string(&mut std::fs::File::from(read), &mut text).unwrap();
        text
    });
    // SAFETY: standard error duplicated aside and replaced by the pair's
    // writing end.
    let saved = unsafe {
        let saved = libc::dup(libc::STDERR_FILENO);
        assert!(saved >= 0);
        assert_eq!(
            libc::dup2(write.as_raw_fd(), libc::STDERR_FILENO),
            libc::STDERR_FILENO
        );
        saved
    };
    drop(write);
    f();
    // SAFETY: the saved descriptor, duplicated back over standard error.
    unsafe {
        libc::dup2(saved, libc::STDERR_FILENO);
        libc::close(saved);
    }
    reading.join().unwrap()
}

/// How long a frozen clock stands still in real time: a hang guard, far
/// past any test's whole run.
const ESCAPE: Duration = Duration::from_secs(120);
/// What a frozen clock says once a wait outlived ESCAPE.
const OUTLIVED: &str = "a wait outlived the hang guard of a frozen test clock";
thread_local! {
    /// This thread's frozen clock: where it stands, in seconds, when it was
    /// armed, and whether a wait outlived ESCAPE.
    static FROZEN: Cell<(f64, Option<Instant>, bool)> = const { Cell::new((0., None, false)) };
}
/// This thread's raw monotonic clock (clock_hooks): where freeze() or
/// advance() left it. Once it has stood still for ESCAPE, it says so on
/// standard error, and each read moves it on past every deadline, so every
/// wait on the thread ends with ETIMEDOUT.
fn frozen() -> f64 {
    let (now, armed, escaped) = FROZEN.get();
    if !escaped && !armed.is_some_and(|armed| armed.elapsed() > ESCAPE) {
        return now;
    }
    if !escaped {
        let _ = writeln!(io::stderr(), "{OUTLIVED} ({ESCAPE:?})");
    }
    FROZEN.set((now + 1e6, armed, true));
    now + 1e6
}
/// This thread's frozen clock, armed until it drops. Its drop fails the
/// test once a wait on the thread outlived ESCAPE, even a wait whose
/// ETIMEDOUT the code under test absorbed.
#[must_use]
pub(crate) struct Frozen {
    _armed: clock_hooks::Armed,
}
impl Drop for Frozen {
    fn drop(&mut self) {
        let (_, _, escaped) = FROZEN.replace((0., None, false));
        if escaped && !std::thread::panicking() {
            panic!("{OUTLIVED} ({ESCAPE:?})");
        }
    }
}
/// Freezes this thread's raw monotonic clock at 1000 s until the guard
/// drops: a deadline passes only when the test moves the clock with
/// advance(), however long the thread waits for another, or once a wait
/// outlives ESCAPE, which fails the test.
pub(crate) fn freeze() -> Frozen {
    FROZEN.set((1000., Some(Instant::now()), false));
    Frozen {
        _armed: clock_hooks::arm(frozen, None),
    }
}
/// Moves this thread's frozen clock to `now`.
pub(crate) fn advance(now: f64) {
    let (_, armed, escaped) = FROZEN.get();
    FROZEN.set((now, armed, escaped));
}

#[test]
fn reports_cut_the_failure_and_default_the_errno() {
    let mut buffer = [0x55 as c_char; 8];
    let text = |buffer: &[c_char]| {
        // SAFETY: a terminated buffer.
        unsafe { CStr::from_ptr(buffer.as_ptr()) }
            .to_str()
            .unwrap()
            .to_owned()
    };
    // SAFETY: a writable eight-byte buffer, or null, or one of no bytes.
    unsafe {
        assert_eq!(report(Ok(()), buffer.as_mut_ptr(), 8), 0);
        assert_eq!(text(&buffer), "");
        let failed = Failed::new(libc::EACCES, "a long failure text");
        assert_eq!(report(Err(failed), buffer.as_mut_ptr(), 8), libc::EACCES);
        assert_eq!(text(&buffer), "a long ");
        assert_eq!(
            report(Err(Failed::bare(0)), buffer.as_mut_ptr(), 8),
            libc::EIO
        );
        assert_eq!(text(&buffer), "");
        assert_eq!(
            report(Err(Failed::new(libc::EPERM, "x")), ptr::null_mut(), 8),
            libc::EPERM
        );
        buffer[0] = 0x55;
        assert_eq!(
            report(Err(Failed::new(libc::EPERM, "x")), buffer.as_mut_ptr(), 0),
            libc::EPERM
        );
        assert_eq!(buffer[0], 0x55);
    }
}

#[test]
fn texts_records_stop_and_zeroing() {
    assert_eq!(strerror(libc::ECONNRESET), "Connection reset by peer");
    assert_eq!(strerror(libc::EPROTO), "Protocol error");
    assert_eq!(strerror(-7), "Unknown error: -7");
    assert_eq!(hex(&[0x00, 0x7f, 0xa0, 0xff]), "007fa0ff");
    assert_eq!(
        uuid(&[
            0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x47, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd,
            0xee, 0xff
        ]),
        "11223344-5566-4777-8899-aabbccddeeff"
    );
    assert!(equal(b"abc", b"abc") && !equal(b"abc", b"abd") && !equal(b"abc", b"ab"));
    let mut secret = [7u8; 5];
    zero(&mut secret);
    assert_eq!(secret, [0; 5]);
    let events = EventFile::new();
    assert_eq!(emit(events.fd(), b"one\n"), Ok(()));
    assert_eq!(emit(events.fd(), b"two\n"), Ok(()));
    assert_eq!(events.text(), "one\ntwo\n");
    assert_eq!(emit(-1, b"x"), Err(libc::EBADF));
    let flag = AtomicI32::new(0);
    assert_eq!(stop_flag(&flag).load(SeqCst), 0);
    // SAFETY: a live flag, then null.
    unsafe {
        RotorFSHelperRequestStop(&flag);
        RotorFSHelperRequestStop(&flag);
        RotorFSHelperRequestStop(ptr::null());
    }
    assert_eq!(flag.load(SeqCst), 1);
    assert_eq!(stop_flag(&flag).load(SeqCst), 1);
    assert_eq!(stop_flag(ptr::null()).load(SeqCst), 0);
    assert!(stderr_of(|| diagnose("a helper diagnostic")).contains("a helper diagnostic\n"));
}

/// The shared transfers over a channel table: a full read waits through
/// empty timeouts and ends at its deadline or once stopped, and reports a
/// closed peer; the liveness check sees the stop and a peer that closed with
/// nothing left to read, but not one whose bytes are still buffered.
#[test]
fn channel_transfers_and_liveness() {
    // A deadline that only guards against a hang: a call that should end at
    // once ends long before it, with a result its expiry does not give.
    const GUARD: f64 = 60.;
    let (ours, theirs) = pair();
    let io = ChannelIo::complete(&SOCKETS).unwrap();
    let channel = Socket::new(ours, &[b'a'; 64], b"").into_channel();
    let stop = AtomicI32::new(0);
    let mut theirs = std::os::unix::net::UnixStream::from(theirs);
    let mut bytes = [0u8; 3];
    let started = queue::monotonic();
    assert_eq!(
        io.read_full(channel, bytes.as_mut_ptr(), 3, started + 0.3, &stop),
        libc::ETIMEDOUT
    );
    assert!(queue::monotonic() - started >= 0.29);
    std::io::Write::write_all(&mut theirs, b"xyz").unwrap();
    assert_eq!(
        io.read_full(
            channel,
            bytes.as_mut_ptr(),
            3,
            queue::monotonic() + GUARD,
            &stop
        ),
        0
    );
    assert_eq!(&bytes, b"xyz");
    assert_eq!(
        io.write_full(channel, b"ok".as_ptr(), 2, queue::monotonic() + GUARD),
        0
    );
    assert_eq!(
        io.write_full(channel, b"ok".as_ptr(), 2, queue::monotonic() - 1.),
        libc::ETIMEDOUT
    );
    assert_eq!(io.check(channel, &stop), 0);
    std::io::Write::write_all(&mut theirs, b"w").unwrap();
    // The peer ends its socket, which a child that is mid-spawn and holds a
    // copy of the descriptor cannot hold back, as it could a close alone.
    theirs.shutdown(std::net::Shutdown::Both).unwrap();
    drop(theirs);
    assert_eq!(io.check(channel, &stop), 0);
    assert_eq!(
        io.read_full(
            channel,
            bytes.as_mut_ptr(),
            1,
            queue::monotonic() + GUARD,
            &stop
        ),
        0
    );
    assert_eq!(io.check(channel, &stop), libc::ECONNRESET);
    assert_eq!(
        io.read_full(
            channel,
            bytes.as_mut_ptr(),
            1,
            queue::monotonic() + GUARD,
            &stop
        ),
        libc::ECONNRESET
    );
    stop.store(1, SeqCst);
    assert_eq!(io.check(channel, &stop), libc::EINTR);
    assert_eq!(
        io.read_full(
            channel,
            bytes.as_mut_ptr(),
            1,
            queue::monotonic() + GUARD,
            &stop
        ),
        libc::EINTR
    );
    // SAFETY: the test's own channel, released once.
    unsafe { release(channel) };
}
