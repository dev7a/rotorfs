//! Owned control socket, complete I/O and cancellation. Each operation leases
//! the descriptor; invalidation shuts it down but cannot close/recycle its
//! number while an operation is still using it. Darwin's calls are made
//! through rustix, whose functions call the same libc declarations: a read is
//! recv with MSG_DONTWAIT and a write send with MSG_NOSIGNAL, each waiting in
//! poll(2), and deadlines run on CLOCK_MONOTONIC_RAW, which only libc names on
//! Darwin.
//!
//! No read here sleeps in read(2). On macOS a thread asleep in read(2) on an
//! AF_UNIX stream socket can miss the end of file a shutdown(2) delivers, its
//! own descriptor's or the peer's, most often while a dispatch read source
//! watches a duplicate of it, and SO_RCVTIMEO does not end a wait its own
//! descriptor's shutdown failed to wake. poll(2) has not been seen to miss
//! one, so every read here waits in poll(2) (`receive`).
//!
//! Nor does a write sleep in send(2). MSG_DONTWAIT does not keep a send on a
//! blocking AF_UNIX socket from sleeping, so a write could pass its deadline
//! inside the call. The broker's sockets are non-blocking instead (O_NONBLOCK,
//! broker.rs), and a write waits for room in poll(2) (`transmit`), which ends
//! at the deadline, at its own descriptor's shutdown and at the peer's close.
//! A peer that shuts its end down but keeps it open wakes no writer, in poll
//! or in send: only the deadline, or SOCKET_TIMEOUT_SECONDS without room, ends
//! that wait.
//!
//! A non-blocking send can move part of what it was offered, so two threads
//! writing one control at once could interleave their frames. Control does
//! not order its writers; its callers keep one at a time: a lane's operation
//! monitor excludes the channel's other foreground users, and an operation
//! that owns the channel pauses the lane's worker first
//! (`worker::exclusive_begin`).
//!
//! One read and one write pass descriptors with their bytes (SCM_RIGHTS):
//! with the first byte behind the server's config, the Agent's relay
//! passes the slab of a folder's link, the end of the pipe the extension
//! keeps while it maps that slab, and the folder's bell, or a write lane's
//! bell alone (`transmit_rights`); the lane's handshake keeps them as it
//! reads the server's Accepted (`Control::receive_rights`). Every other
//! read is a recv, which would lose a descriptor it met: macOS leaves it
//! open in the process, under a number nobody learns. It never meets one:
//! an AF_UNIX stream's receive stops short of bytes that carry one, and
//! the handshake reads the config, all that is ahead of it, to its last
//! byte and no further.
use rustix::{
    event::{PollFd, PollFlags, Timespec},
    fs::{OFlags, fcntl_getfl, fcntl_setfl},
    net::{
        RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags, SendAncillaryBuffer,
        SendAncillaryMessage, SendFlags, Shutdown, sockopt,
    },
};
use std::{
    ffi::c_int,
    io::{IoSlice, IoSliceMut},
    mem::MaybeUninit,
    os::fd::{BorrowedFd, IntoRawFd, OwnedFd},
    slice,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
/// The owned descriptor, kept as its number rather than an OwnedFd: the
/// library's tests hand owners made-up descriptors (control_hooks.rs), which
/// std's debug check in OwnedFd's drop would find closed and abort on.
struct Socket {
    descriptor: c_int,
}
impl Socket {
    fn fd(&self) -> BorrowedFd<'_> {
        // SAFETY: create() took a non-negative descriptor, which this socket
        // owns until its drop closes it.
        unsafe { BorrowedFd::borrow_raw(self.descriptor) }
    }
}
impl Drop for Socket {
    fn drop(&mut self) {
        // SAFETY: the last lease owns the descriptor and closes it once.
        unsafe { rustix::io::close(self.descriptor) };
    }
}
/// MSG_NOSIGNAL, which Darwin's send honors but rustix names only for other
/// systems: a send to a peer that closed is EPIPE, never SIGPIPE, whatever
/// the socket's options.
const NOSIGNAL: SendFlags = SendFlags::from_bits_retain(libc::MSG_NOSIGNAL as u32);
pub struct Control {
    socket: Mutex<Option<Arc<Socket>>>,
    failed: AtomicBool,
}
#[repr(C)]
pub struct Probe {
    pub(crate) open: bool,
    pub(crate) pending: bool,
    pub(crate) error: c_int,
}
fn posix(error: c_int) -> c_int {
    if error > 0 { error } else { libc::EIO }
}
/// Seconds on the raw monotonic clock, which every control and completion
/// deadline uses.
pub(crate) fn monotonic() -> f64 {
    let mut value = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: an exclusive output record.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut value) };
    value.tv_sec as f64 + value.tv_nsec as f64 / 1e9
}
/// One poll of `descriptor` for reading or writing, for at most `timeout`
/// milliseconds: the ready count and the returned events, or the errno.
fn poll(
    descriptor: BorrowedFd<'_>,
    writing: bool,
    timeout: c_int,
) -> Result<(usize, PollFlags), c_int> {
    let events = if writing {
        PollFlags::OUT
    } else {
        PollFlags::IN
    };
    let mut pending = [PollFd::from_borrowed_fd(descriptor, events)];
    // rustix hands poll(2) this timeout in milliseconds, rounded up, which
    // gives back exactly `timeout`.
    let timeout = Timespec {
        tv_sec: (timeout / 1000).into(),
        tv_nsec: (timeout % 1000 * 1_000_000).into(),
    };
    let ready =
        rustix::event::poll(&mut pending, Some(&timeout)).map_err(|error| error.raw_os_error())?;
    Ok((ready, pending[0].revents()))
}
/// How long, in seconds, a control socket waits on a silent peer before the
/// session counts the peer lost. The broker's sockets carry it as SO_RCVTIMEO
/// and SO_SNDTIMEO (broker.rs); reads and writes wait in poll(2), which
/// neither option bounds, so an untimed one carries it itself (`Wait::Idle`).
pub(crate) const SOCKET_TIMEOUT_SECONDS: c_int = 10;
/// How long a socket read waits for its next bytes, or a write for room.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Wait {
    /// Until SOCKET_TIMEOUT_SECONDS pass with nothing to read or no room,
    /// which fails the call with EAGAIN, as SO_RCVTIMEO's or SO_SNDTIMEO's
    /// expiry fails a blocking one.
    Idle,
    /// Until this deadline on the raw monotonic clock, which fails the call
    /// with ETIMEDOUT.
    Until(f64),
}
/// The poll timeout for one more wait under `wait`, in milliseconds, or
/// ETIMEDOUT for a deadline already past.
fn timeout(wait: Wait) -> Result<c_int, c_int> {
    match wait {
        Wait::Idle => Ok(SOCKET_TIMEOUT_SECONDS * 1000),
        Wait::Until(deadline) => {
            let remaining = deadline - monotonic();
            if remaining <= 0.0 {
                return Err(libc::ETIMEDOUT);
            }
            Ok(milliseconds(remaining))
        }
    }
}
/// The errno of a wait under `wait` that ended with the socket still not
/// ready.
fn expired(wait: Wait) -> c_int {
    match wait {
        Wait::Until(_) => libc::ETIMEDOUT,
        Wait::Idle => libc::EAGAIN,
    }
}
/// The poll timeout of a deadline `remaining` seconds away, in milliseconds:
/// rounded up, and saturated so a distant finite deadline cannot overflow.
fn milliseconds(remaining: f64) -> c_int {
    (remaining * 1000.0).min((c_int::MAX - 1) as f64) as c_int + 1
}
/// Reads up to `length` bytes from the socket `descriptor` into `bytes`
/// without sleeping in read(2) (see the module): recv with MSG_DONTWAIT, and
/// while there is nothing to read, a wait in poll(2) for as long as `wait`
/// allows. Interrupted calls are retried, and a wake with nothing to read
/// waits again. Answers the count recv answered, 0 at the end of the stream,
/// or the errno that ended the read.
///
/// `drained` says the caller's previous recv of the socket, just before this
/// read, answered fewer bytes than it asked for: it emptied the socket, so
/// the read waits in poll before its first recv rather than make one that
/// would only find nothing. Bytes that arrived in between end that poll at
/// once, so the hint saves a call and never delays a read.
///
/// # Safety
/// `bytes` is writable for `length` bytes, and exclusive, throughout the
/// call. A read initializes only the prefix it reports.
pub(crate) unsafe fn receive(
    descriptor: BorrowedFd<'_>,
    bytes: *mut u8,
    length: usize,
    wait: Wait,
    drained: bool,
) -> Result<usize, c_int> {
    // SAFETY: the caller's writable, exclusive range, borrowed as storage
    // that may be uninitialized.
    let storage = unsafe { slice::from_raw_parts_mut(bytes.cast::<MaybeUninit<u8>>(), length) };
    // The count is recv's own, which the caller checks against the length;
    // rustix takes as initialized only the bytes both cover.
    receiving(descriptor, wait, drained, || {
        rustix::net::recv(descriptor, &mut *storage, RecvFlags::DONTWAIT).map(|(_, count)| count)
    })
}
/// The loop of a read of the socket `descriptor` that `receive` describes,
/// with `recv` as each attempt, which never waits.
fn receiving(
    descriptor: BorrowedFd<'_>,
    wait: Wait,
    drained: bool,
    mut recv: impl FnMut() -> rustix::io::Result<usize>,
) -> Result<usize, c_int> {
    let mut empty = drained;
    loop {
        if empty {
            match poll(descriptor, false, timeout(wait)?) {
                Ok((0, _)) => return Err(expired(wait)),
                // Readable, the end of the stream or an error: the recv
                // answers which.
                Ok(_) | Err(libc::EINTR) => {}
                Err(error) => return Err(error),
            }
        }
        let error = match recv() {
            Ok(count) => return Ok(count),
            Err(error) => error.raw_os_error(),
        };
        if error == libc::EINTR {
            empty = false;
            continue;
        }
        if error != libc::EAGAIN && error != libc::EWOULDBLOCK {
            return Err(error);
        }
        empty = true;
    }
}
/// The descriptors a read that keeps some makes room for. A sender passes
/// `PASSED` at most; the room for more lets the read close what an odd
/// sender passed beside them, rather than see the message cut short.
const RIGHTS: usize = 4;
/// The most descriptors one message passes: the slab of a folder's link,
/// the end of the pipe the extension keeps while it maps that slab, and
/// the folder's bell (relay.rs).
pub(crate) const PASSED: usize = 3;
/// `receive` into `bytes`, by recvmsg with room for the descriptors a
/// message passes (SCM_RIGHTS): the first `PASSED` descriptors of the first
/// message that passes any are kept in `rights`, in their order, while it
/// holds none, and every other is closed. A message whose descriptors were
/// cut short (MSG_CTRUNC) gives none.
fn receive_passed(
    descriptor: BorrowedFd<'_>,
    bytes: &mut [u8],
    wait: Wait,
    drained: bool,
    rights: &mut Vec<OwnedFd>,
) -> Result<usize, c_int> {
    receiving(descriptor, wait, drained, || {
        let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(RIGHTS))];
        let mut control = RecvAncillaryBuffer::new(&mut space);
        let message = rustix::net::recvmsg(
            descriptor,
            &mut [IoSliceMut::new(&mut *bytes)],
            &mut control,
            RecvFlags::DONTWAIT,
        )?;
        let whole = !message.flags.contains(ReturnFlags::CTRUNC);
        // Only the first message that passes any is kept.
        let keeping = whole && rights.is_empty();
        for passed in control.drain() {
            if let RecvAncillaryMessage::ScmRights(descriptors) = passed {
                for received in descriptors {
                    // Dropped, and so closed, unless it is one of those
                    // kept.
                    if keeping && rights.len() < PASSED {
                        rights.push(received);
                    }
                }
            }
        }
        Ok(message.bytes)
    })
}
/// Writes up to all of `bytes` to the socket `descriptor` without sleeping
/// in send(2) (see the module): send with MSG_NOSIGNAL, and while the socket
/// has no room, a wait in poll(2) for as long as `wait` allows. Interrupted
/// calls are retried, and a wake that still finds no room waits again,
/// unless the wake was a hang-up, an error or an invalid descriptor, which
/// ends the write with EPIPE rather than wait for room that cannot come.
/// Answers the count send answered, which may be short, or the errno that
/// ended the write. One send is offered at most INT_MAX bytes, the most
/// Darwin's send takes (a longer one is EINVAL), so a longer write answers
/// short.
///
/// `full` says the caller's previous send of the socket, just before this
/// write, answered fewer bytes than it offered: it filled the socket, so the
/// write waits in poll before its first send. Room that came in between ends
/// that poll at once.
///
/// A deadline holds only on a non-blocking descriptor (O_NONBLOCK), as every
/// socket the broker grants is. On a blocking one the send sleeps until it
/// finds room, as write(2) would.
pub(crate) fn transmit(
    descriptor: BorrowedFd<'_>,
    bytes: &[u8],
    wait: Wait,
    full: bool,
) -> Result<usize, c_int> {
    transmitting(descriptor, bytes, wait, full, |bytes| {
        rustix::net::send(descriptor, bytes, NOSIGNAL)
    })
}
/// `transmit`, by sendmsg, with `rights` passed (SCM_RIGHTS) with the bytes
/// the send moves: once it moved any, `rights` went with the first of
/// them, and the caller sends the rest with `transmit`. A send that moved
/// nothing passed nothing.
pub(crate) fn transmit_rights(
    descriptor: BorrowedFd<'_>,
    bytes: &[u8],
    wait: Wait,
    full: bool,
    rights: &[BorrowedFd<'_>],
) -> Result<usize, c_int> {
    transmitting(descriptor, bytes, wait, full, |bytes| {
        let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(PASSED))];
        let mut control = SendAncillaryBuffer::new(&mut space);
        // The space holds a message of `PASSED` descriptors, so no more
        // fit.
        if !control.push(SendAncillaryMessage::ScmRights(rights)) {
            return Err(rustix::io::Errno::INVAL);
        }
        rustix::net::sendmsg(descriptor, &[IoSlice::new(bytes)], &mut control, NOSIGNAL)
    })
}
/// The loop of a write to the socket `descriptor` that `transmit`
/// describes, with `send` as each attempt, which never waits.
fn transmitting(
    descriptor: BorrowedFd<'_>,
    bytes: &[u8],
    wait: Wait,
    full: bool,
    mut send: impl FnMut(&[u8]) -> rustix::io::Result<usize>,
) -> Result<usize, c_int> {
    let bytes = &bytes[..bytes.len().min(c_int::MAX as usize)];
    let mut waiting = full;
    // The last wake was a hang-up, an error or an invalid descriptor.
    let mut ended = false;
    loop {
        if waiting {
            match poll(descriptor, true, timeout(wait)?) {
                Ok((0, _)) => return Err(expired(wait)),
                // Room, a hang-up or an error: the send answers which.
                Ok((_, events)) => {
                    ended = events.intersects(PollFlags::HUP | PollFlags::ERR | PollFlags::NVAL);
                }
                Err(libc::EINTR) => ended = false,
                Err(error) => return Err(error),
            }
        }
        let error = match send(bytes) {
            Ok(count) => return Ok(count),
            Err(error) => error.raw_os_error(),
        };
        if error == libc::EINTR {
            waiting = false;
            continue;
        }
        if error != libc::EAGAIN && error != libc::EWOULDBLOCK {
            return Err(error);
        }
        if ended {
            return Err(libc::EPIPE);
        }
        waiting = true;
    }
}
/// Sets O_NONBLOCK on `descriptor`, keeping its other status flags, so a send
/// or recv that cannot move a byte answers EAGAIN at once and every wait is a
/// poll(2) that `transmit` or `receive` bounds. The flag belongs to the open
/// file description: duplicates see it, the peer's end does not.
pub(crate) fn set_nonblocking(descriptor: BorrowedFd<'_>) -> Result<(), c_int> {
    let flags = fcntl_getfl(descriptor).map_err(|error| error.raw_os_error())?;
    fcntl_setfl(descriptor, flags | OFlags::NONBLOCK).map_err(|error| error.raw_os_error())
}
/// The send and the receive buffer, in bytes, that each end of the Unix
/// sockets between the extension and the Agent asks for: the broker client's
/// sockets (broker.rs) and the relay's local end (relay.rs). Every byte of a
/// TCP share's data crosses one of them, and macOS gives an AF_UNIX stream
/// socket 8 KiB each way (net.local.stream.sendspace and recvspace), so a
/// large write would move 8 KiB for each send and poll. A larger buffer moves
/// a large write in far fewer send-and-poll rounds; past this size the local
/// socket already outruns any TCP link between two Macs, so a bigger buffer
/// would gain nothing end to end. AF_UNIX has no autotuning for a set size to
/// turn off; the physical TCP sockets keep the kernel's sizing
/// (Security/RotorFSTLS.swift).
pub(crate) const SOCKET_BUFFER_BYTES: usize = 256 * 1024;
/// Gives `descriptor` SOCKET_BUFFER_BYTES of send and of receive buffer, as
/// the TLS bridge sizes both buffers of its private loopback socket. On macOS
/// a direction's bytes in flight are bounded by its writer's send buffer: the
/// writer's send buffer sets the rate, and the reader's receive buffer alone
/// does not. Each end both writes and reads, so each gets both. The
/// sizes are an optimisation: an option the kernel refuses keeps its default
/// and the socket carries on with it, so neither a broker exchange nor a
/// relay fails for one, and a refused send buffer does not keep the receive
/// buffer from being asked for.
pub(crate) fn enlarge_buffers(descriptor: BorrowedFd<'_>) {
    let _ = sockopt::set_socket_send_buffer_size(descriptor, SOCKET_BUFFER_BYTES);
    let _ = sockopt::set_socket_recv_buffer_size(descriptor, SOCKET_BUFFER_BYTES);
}
impl Control {
    pub(crate) fn transport_failed(&self) -> bool {
        self.failed.load(Ordering::SeqCst)
    }
    /// An RDMA wait saw this channel end: the failure is transport loss, as
    /// if the channel's own I/O had failed.
    pub(crate) fn mark_failed(&self) {
        self.failed.store(true, Ordering::SeqCst);
    }
    fn lease(&self) -> Option<Arc<Socket>> {
        self.socket.lock().expect("control lock poisoned").clone()
    }
    pub(crate) fn invalidate(&self) {
        let socket = self.socket.lock().expect("control lock poisoned").take();
        if let Some(socket) = socket {
            // The Arc keeps the descriptor open; no mutex is held through
            // the call. Shutdown ends the connection even if watchers hold
            // duplicates. Its result is ignored: the connection ends either
            // way.
            let _ = rustix::net::shutdown(socket.fd(), Shutdown::Both);
        }
    }
    /// # Safety
    /// Read storage is writable/exclusive; write storage initialized/immutable,
    /// and valid for length bytes throughout this synchronous call.
    pub(crate) unsafe fn transfer(
        &self,
        bytes: *mut u8,
        length: usize,
        writing: bool,
        deadline: Option<f64>,
    ) -> c_int {
        if bytes.is_null() {
            return libc::EINVAL;
        }
        self.moving(
            length,
            writing,
            deadline,
            |socket, completed, wait, short| {
                let remaining = length - completed;
                // SAFETY: the remaining range lies within the caller's storage.
                let at = unsafe { bytes.add(completed) };
                if writing {
                    // SAFETY: a write only reads the caller's initialized,
                    // immutable storage, the remaining range of it.
                    let rest = unsafe { slice::from_raw_parts(at, remaining) };
                    transmit(socket, rest, wait, short)
                } else {
                    // SAFETY: the caller's writable, exclusive range.
                    unsafe { receive(socket, at, remaining, wait, short) }
                }
            },
        )
    }
    /// `transfer`'s read of all of `bytes`, whose first bytes may come with
    /// descriptors (SCM_RIGHTS, the module's last paragraph): its code, and
    /// the first `PASSED` descriptors that came, in their order. Any other
    /// that came is closed.
    pub(crate) fn receive_rights(
        &self,
        bytes: &mut [u8],
        deadline: Option<f64>,
    ) -> (c_int, Vec<OwnedFd>) {
        let mut rights = Vec::new();
        let code = self.moving(
            bytes.len(),
            false,
            deadline,
            |socket, completed, wait, short| {
                receive_passed(socket, &mut bytes[completed..], wait, short, &mut rights)
            },
        );
        (code, rights)
    }
    /// The loop of a transfer of `length` bytes, a write's or a read's,
    /// until `deadline` or untimed: `step` moves what it can of the bytes
    /// from `completed` on, waiting as `wait` allows, and `short` says the
    /// step before it moved fewer than it was offered or asked for.
    fn moving(
        &self,
        length: usize,
        writing: bool,
        deadline: Option<f64>,
        mut step: impl FnMut(BorrowedFd<'_>, usize, Wait, bool) -> Result<usize, c_int>,
    ) -> c_int {
        if length == 0
            || length > isize::MAX as usize
            || deadline.is_some_and(|value| !value.is_finite())
        {
            return libc::EINVAL;
        }
        let Some(socket) = self.lease() else {
            return libc::EINVAL;
        };
        // An untimed call waits as long as SO_RCVTIMEO or SO_SNDTIMEO let a
        // blocking one wait, a timed one until the deadline.
        let wait = deadline.map_or(Wait::Idle, Wait::Until);
        let mut completed = 0;
        // The last call moved fewer bytes than it asked for or offered: it
        // emptied or filled the socket, so the next one waits in poll first
        // (`receive`, `transmit`).
        let mut short = false;
        while completed < length {
            let remaining = length - completed;
            // A deadline already past moves nothing more, either way.
            if deadline.is_some_and(|deadline| deadline <= monotonic()) {
                self.failed.store(true, Ordering::SeqCst);
                return libc::ETIMEDOUT;
            }
            let count = match step(socket.fd(), completed, wait, short) {
                Ok(count) => count,
                Err(error) => {
                    self.failed.store(true, Ordering::SeqCst);
                    return posix(error);
                }
            };
            if count == 0 || count > remaining {
                self.failed.store(true, Ordering::SeqCst);
                return if count == 0 {
                    if writing && deadline.is_none() {
                        libc::EIO
                    } else {
                        libc::ECONNRESET
                    }
                } else {
                    libc::EIO
                };
            }
            short = count < remaining;
            completed += count;
        }
        0
    }
    pub(crate) fn inspect(&self) -> Probe {
        let Some(socket) = self.lease() else {
            return Probe {
                open: false,
                pending: true,
                error: libc::ECANCELED,
            };
        };
        match poll(socket.fd(), false, 0) {
            Err(error) => Probe {
                open: error == libc::EINTR,
                pending: error != libc::EINTR,
                error: posix(error),
            },
            Ok((_, events)) => {
                let ended = events.intersects(PollFlags::HUP | PollFlags::ERR | PollFlags::NVAL);
                Probe {
                    open: !ended,
                    pending: ended || events.contains(PollFlags::IN),
                    error: if ended { libc::ECONNRESET } else { 0 },
                }
            }
        }
    }
}
impl Drop for Control {
    fn drop(&mut self) {
        self.invalidate();
    }
}

/// The owner of `descriptor`, which transfers to it, or None for a negative
/// descriptor.
pub(crate) fn create(descriptor: c_int) -> Option<Box<Control>> {
    if descriptor < 0 {
        return None;
    }
    Some(Box::new(Control {
        socket: Mutex::new(Some(Arc::new(Socket { descriptor }))),
        failed: AtomicBool::new(false),
    }))
}
impl Control {
    pub(crate) fn cancel(&self) {
        if let Some(socket) = self.lease() {
            // The independent lease keeps the descriptor open; the result is
            // ignored, as invalidate's is.
            let _ = rustix::net::shutdown(socket.fd(), Shutdown::Both);
        }
    }
    /// A duplicate of the descriptor, made by dup(2), which the caller owns.
    pub(crate) fn duplicate(&self) -> Result<c_int, c_int> {
        let socket = self.lease().ok_or(libc::ECANCELED)?;
        // The socket lease keeps the descriptor from being reused.
        rustix::io::dup(socket.fd())
            .map(IntoRawFd::into_raw_fd)
            .map_err(|error| posix(error.raw_os_error()))
    }
}
