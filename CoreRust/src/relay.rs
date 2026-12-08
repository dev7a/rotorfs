//! Relay transport only. Swift owns broker policy; the caller retains this
//! handle until both pump calls finish, including after cancellation. Rust
//! moves the bytes of the relay's local socket itself, which it makes
//! non-blocking and gives larger buffers (control.rs): the upload waits for
//! bytes in poll(2), never in read(2), whose wake macOS can lose, and the
//! download waits for room in poll(2) too, and sends with MSG_NOSIGNAL, never
//! raising SIGPIPE.
//!
//! The upload's first bytes are the hello of the folder's extension
//! (handshake.rs), which the relay vets before the server has it whole. The
//! connection to the server presents the Agent's certificate, so a server
//! takes whatever arrives on it for the Agent's own word, and two kinds of
//! hello act on the link the Agent shares between its folders: a link hello
//! (`TLShareFlagLink`), which makes a link and retires every link the
//! server has to this Mac over the route, and an attaching hello
//! (`TLShareFlagAttach`), which opens a channel on the link it names. Only
//! the Agent sends the first (link_client.rs), on a connection of its own,
//! so no relay passes one. And a relay passes the second only for the
//! attachment it is bound to:
//!
//! - A relay that is not bound passes the hello's bytes as they come, up
//!   to the last byte of its flags. That byte goes on only once the flags
//!   are known to have neither Link nor Attach. A hello that has either
//!   stops the relay there, so the server never has it whole.
//! - A bound relay holds the upload until it has a whole hello, and passes
//!   it on, with what follows, only if it is its attachment's: Attach,
//!   neither Link nor AccessQuery, the two GIDs of the attachment's link
//!   and that link's ID. Any other hello stops the relay with nothing
//!   passed on. So when a server answers a bound relay's hello with ESTALE,
//!   it says so of the Agent's own link, under the key and the ID the Agent
//!   holds it by, and of nothing the extension chose
//!   (`Attachment::bind_or_retire`).
//!
//! A relay that stops at a hello says so once in the unified log, category
//! relay: `event=relay_hello_refused rule=<word>`, at the error level. The
//! word names the rule that refused the hello (`Refusal`), from a fixed
//! list, and the line says nothing else: a hello carries a session's ID
//! and its secret, two GIDs and a link's ID, and none of them is logged.
//!
//! A relay may be bound to a folder's attachment to a link
//! (link_client.rs): the relay of the connection on which the folder's
//! extension sends its attaching hello. Beyond the hello such a relay moves
//! the same bytes, none changed and none held back, and does two things
//! beside:
//!
//! - It copies the first bytes of the download as they pass, the length of
//!   a config: the server's answer to the extension's hello. Once the last
//!   of them is on its way to the extension it binds the attachment to the
//!   channel that config names, on the download's thread, and only then
//!   passes on the byte behind the config. So nothing the server sends
//!   after its config, its Accepted first, reaches the extension before
//!   the folder's channel is open on the link and its region reads
//!   attached. The extension never names its channel to the Agent: the
//!   Agent takes the number from the server's own bytes. A config that
//!   binds nothing ends the download, as a failed write does: one with a
//!   status, one that is not this build's config at all, or one the link
//!   refuses.
//! - The bind makes the folder's bell (`Attachment::bind`), and the relay
//!   passes the extension's end of it to the extension (SCM_RIGHTS) with
//!   the first byte behind the config, whichever read of the download
//!   brings that byte, and then closes its own copy. No earlier byte
//!   carries a descriptor, and a bind that fails passes none.
//! - Its upload wakes the link's thread for each read of the local socket
//!   that brought bytes: the extension's doorbell passes there, and the
//!   wake never waits.

use crate::{
    big_endian::u32_at,
    control::{
        Wait, enlarge_buffers, monotonic, receive, set_nonblocking, transmit, transmit_rights,
    },
    helper,
    link_client::Attachment,
    oslog, protocol,
};
use rustix::net::Shutdown;
use std::{
    ffi::{c_int, c_void},
    mem::{self, offset_of},
    os::fd::{AsFd, BorrowedFd, FromRawFd, OwnedFd},
    ptr, slice,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
};
pub(crate) type Consume = unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool;
/// The bytes of the config a bound relay sees pass.
const CONFIG: usize = size_of::<protocol::TLShareConfigWire>();
/// The bytes of the hello an upload begins with, and where its flags, its
/// two GIDs and its link ID lie.
const HELLO: usize = size_of::<protocol::TLShareHelloWire>();
const FLAGS: usize = offset_of!(protocol::TLShareHelloWire, requestedFlags);
const FLAGS_END: usize = FLAGS + size_of::<u32>();
const CLIENT_GID: usize = offset_of!(protocol::TLShareHelloWire, clientGID);
const SERVER_GID: usize = offset_of!(protocol::TLShareHelloWire, serverGID);
const LINK_ID: usize = offset_of!(protocol::TLShareHelloWire, linkID);
const _: () = assert!(
    FLAGS_END <= CLIENT_GID
        && CLIENT_GID + 16 == SERVER_GID
        && SERVER_GID + 16 == LINK_ID
        && LINK_ID + 16 == HELLO
);
/// The most an upload reads from the local socket at once.
const CHUNK: usize = 64 * 1024;
/// How long a pump waits in poll(2) at a time, the upload for bytes and the
/// download for room, before it checks again whether the relay has stopped.
/// poll has not been seen to lose a wake, but one lost at the relay's
/// shutdown would hold the pump, and every later one on its broker's serial
/// queue, until the Agent restarted: the check ends it within this many
/// seconds of the cancel instead.
const SLICE_SECONDS: f64 = 1.0;
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Io {
    pub(crate) write: unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool,
    pub(crate) read: unsafe extern "C" fn(*mut c_void, *mut c_void, Consume) -> c_int,
    pub(crate) cancel: unsafe extern "C" fn(*mut c_void),
    pub(crate) release: unsafe extern "C" fn(*mut c_void),
}

core_layout! {
    RotorFSRelayIO(Io): size 32, align 8 {
        writeRemote = write: 0,
        readRemote = read: 8,
        cancelRemote = cancel: 16,
        releaseRemote = release: 24,
    }
}

struct Remote {
    pointer: *mut c_void,
    io: Io,
}
impl Drop for Remote {
    fn drop(&mut self) {
        // SAFETY: this is the final owner of the native retained reference.
        unsafe { (self.io.release)(self.pointer) }
    }
}
/// What a relay bound to a folder's attachment keeps: its own reference to
/// the attachment, and the first bytes of its download.
struct Bound {
    attachment: Arc<Attachment>,
    /// The download's first bytes as they passed, and how many: at most a
    /// config's. Only the download's pump takes the lock.
    seen: Mutex<([u8; CONFIG], usize)>,
    /// What the byte behind the config carries to the extension, from the
    /// bind until that byte goes: a descriptor of the slab of the folder's
    /// link, which the extension reads its cells in, the end of the pipe
    /// it keeps while it maps that slab, and then its end of the folder's
    /// bell, if the bind made one. Only the download's pump
    /// takes the lock.
    rights: Mutex<Vec<OwnedFd>>,
}
impl Bound {
    /// Copies what `chunk`, the next bytes of the download, holds of the
    /// config: how many of its first bytes are the config's, and the whole
    /// config when they complete it. Both are nothing once the config has
    /// passed. A config carries a session's ID and its secret, so the relay
    /// keeps none of it once it is whole: the caller erases what it is
    /// handed.
    fn observe(&self, chunk: &[u8]) -> (usize, Option<[u8; CONFIG]>) {
        let mut seen = self.seen.lock().unwrap_or_else(PoisonError::into_inner);
        let (config, count) = &mut *seen;
        let ahead = chunk.len().min(CONFIG - *count);
        config[*count..*count + ahead].copy_from_slice(&chunk[..ahead]);
        *count += ahead;
        let whole = (ahead != 0 && *count == CONFIG).then(|| {
            let whole = *config;
            helper::zero(config);
            whole
        });
        (ahead, whole)
    }
    /// The descriptors the relay has yet to pass on.
    fn rights(&self) -> std::sync::MutexGuard<'_, Vec<OwnedFd>> {
        self.rights.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
pub struct Relay {
    fd: OwnedFd,
    remote: Remote,
    stopped: AtomicBool,
    /// The attachment the relay binds, for a relay made with one.
    bound: Option<Bound>,
}
/// The rule by which a relay refuses a hello. Its word is all the relay's
/// log line says of the hello.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Refusal {
    /// A link hello, on any relay: only the Agent sends one.
    Link,
    /// An attaching hello on a relay that is bound to no attachment.
    Unbound,
    /// On a bound relay, a hello that does not attach.
    NotAttach,
    /// On a bound relay, an attaching hello that is a query.
    Query,
    /// On a bound relay, GIDs that are not those of its attachment's link.
    Route,
    /// On a bound relay, a link ID that is not its attachment's link's.
    LinkId,
}
impl Refusal {
    const fn word(self) -> &'static str {
        match self {
            Self::Link => "link_hello",
            Self::Unbound => "attach_unbound",
            Self::NotAttach => "not_attach",
            Self::Query => "query",
            Self::Route => "route",
            Self::LinkId => "link_id",
        }
    }
    /// Writes the refusal's one line to the unified log.
    fn report(self) {
        let word = self.word();
        oslog::RELAY.write(
            libc::OS_LOG_TYPE_ERROR,
            format_args!("event=relay_hello_refused rule={word}"),
        );
    }
}
/// The hello an upload begins with, as far as it has come: its first bytes,
/// and how many. Only the upload's pump has one.
struct Hello {
    bytes: [u8; HELLO],
    count: usize,
}
impl Drop for Hello {
    fn drop(&mut self) {
        // A lane's hello carries its session's ID and secret.
        helper::zero(&mut self.bytes);
    }
}
impl Relay {
    /// What the upload passes on of `chunk`, its next bytes, while `hello`
    /// is not yet vetted: the bytes to write to the remote now, which may
    /// be none, or the rule that refuses the hello, of which the relay
    /// passes nothing more (the module's description).
    ///
    /// A relay that is not bound returns the chunk itself, unless the chunk
    /// completes the flags of a hello it refuses. A bound relay returns
    /// nothing until the hello is whole, and then the hello with the bytes
    /// of the chunk behind it.
    fn vet<'a>(
        &self,
        hello: &mut Hello,
        chunk: &'a [u8],
    ) -> Result<std::borrow::Cow<'a, [u8]>, Refusal> {
        use std::borrow::Cow;
        let before = hello.count;
        let ahead = chunk.len().min(HELLO - before);
        hello.bytes[before..before + ahead].copy_from_slice(&chunk[..ahead]);
        hello.count += ahead;
        let flags = u64::from(u32_at(&hello.bytes, FLAGS));
        let has = |flag| flags & flag as u64 != 0;
        let Some(bound) = &self.bound else {
            // The flags are whole from here on, or not yet.
            if hello.count < FLAGS_END {
                return Ok(Cow::Borrowed(chunk));
            }
            return if has(protocol::TLShareFlagLink) {
                Err(Refusal::Link)
            } else if has(protocol::TLShareFlagAttach) {
                Err(Refusal::Unbound)
            } else {
                Ok(Cow::Borrowed(chunk))
            };
        };
        if hello.count < HELLO {
            return Ok(Cow::Borrowed(&[]));
        }
        let link = bound.attachment.link();
        let key = link.key();
        if has(protocol::TLShareFlagLink) {
            return Err(Refusal::Link);
        }
        if !has(protocol::TLShareFlagAttach) {
            return Err(Refusal::NotAttach);
        }
        if has(protocol::TLShareFlagAccessQuery) {
            return Err(Refusal::Query);
        }
        if hello.bytes[CLIENT_GID..SERVER_GID] != key.local
            || hello.bytes[SERVER_GID..LINK_ID] != key.remote
        {
            return Err(Refusal::Route);
        }
        if hello.bytes[LINK_ID..] != *link.id() {
            return Err(Refusal::LinkId);
        }
        let mut passed = Vec::with_capacity(HELLO + chunk.len() - ahead);
        passed.extend_from_slice(&hello.bytes);
        passed.extend_from_slice(&chunk[ahead..]);
        Ok(Cow::Owned(passed))
    }
    fn stop(&self) {
        if self.stopped.swap(true, Ordering::AcqRel) {
            return;
        }
        // The shutdown ends either pump waiting in poll, and keeps the
        // descriptor until destroy. Its result is ignored: the relay stops
        // either way.
        let _ = rustix::net::shutdown(&self.fd, Shutdown::Both);
        // SAFETY: retained self keeps the remote alive. No state lock is held
        // across native cancellation, which may release a blocked pump.
        unsafe { (self.remote.io.cancel)(self.remote.pointer) };
    }
    fn stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }
    /// Passes the download's next bytes on to the local socket: whether
    /// all of them went. A bound relay binds its attachment between the
    /// config's last byte and the byte behind it, and passes the slab of
    /// the folder's link, the pipe's end and the folder's bell with that
    /// byte; a config
    /// that binds nothing ends the download with the config passed on and
    /// nothing behind it, and so does a slab that cannot be passed: the
    /// extension reads its cells nowhere else.
    fn write_local(&self, bytes: *const c_void, length: usize) -> bool {
        if bytes.is_null() || length == 0 || length > isize::MAX as usize {
            return false;
        }
        // SAFETY: synchronous native read callback lends this full immutable
        // allocation through this call; the sends only read it.
        let bytes = unsafe { slice::from_raw_parts(bytes.cast::<u8>(), length) };
        let Some(bound) = &self.bound else {
            return self.send(bytes, &[]);
        };
        let (ahead, config) = bound.observe(bytes);
        if ahead != 0 && !self.send(&bytes[..ahead], &[]) {
            return false;
        }
        if let Some(mut config) = config {
            // The slab's descriptor first: a folder that cannot be handed
            // it is not bound, and takes no channel and no extent of its
            // link. A write lane reads no cell in the slab, and is handed
            // its bell alone.
            let slab = if bound.attachment.writes() {
                None
            } else {
                let Ok(slab) = bound.attachment.slab() else {
                    helper::zero(&mut config);
                    return false;
                };
                Some(slab)
            };
            let bound_to = bound.attachment.bind_or_retire(&config, true);
            helper::zero(&mut config);
            let Ok(passed) = bound_to else {
                return false;
            };
            let mut rights = bound.rights();
            rights.extend(slab);
            rights.extend(passed.token);
            rights.extend(passed.bell);
        }
        if ahead == length {
            return true;
        }
        // The first byte behind the config carries the descriptors, in
        // this read or a later one; the relay's copies close once they
        // went, or once the send failed.
        let rights = mem::take(&mut *bound.rights());
        let passed: Vec<_> = rights.iter().map(OwnedFd::as_fd).collect();
        self.send(&bytes[ahead..], &passed)
    }
    /// Sends `bytes`, which are not empty, whole to the local socket, with
    /// `rights`, if any, passed with the first of them: whether all of
    /// them went before the relay stopped.
    fn send(&self, bytes: &[u8], mut rights: &[BorrowedFd<'_>]) -> bool {
        let length = bytes.len();
        let mut done = 0;
        // The last send filled the socket, so the next one waits in poll
        // first (control::transmit).
        let mut full = false;
        while done < length && !self.stopped() {
            // The relay has no deadline: only room, the relay's own shutdown,
            // the peer's close or an error ends a wait for room. A slice that
            // ends with none of them checks whether the relay has stopped and
            // waits again, as the upload does. A peer that closed is EPIPE,
            // never SIGPIPE.
            let slice = Wait::Until(monotonic() + SLICE_SECONDS);
            let fd = self.fd.as_fd();
            let rest = &bytes[done..];
            let sent = if rights.is_empty() {
                transmit(fd, rest, slice, full)
            } else {
                transmit_rights(fd, rest, slice, full, rights)
            };
            let count = match sent {
                Ok(count) => count,
                Err(libc::ETIMEDOUT) => {
                    full = true;
                    continue;
                }
                Err(_) => return false,
            };
            if count == 0 || count > length - done {
                return false;
            }
            // The descriptors went with the bytes this send moved.
            rights = &[];
            full = count < length - done;
            done += count;
        }
        done == length
    }
}
impl Drop for Relay {
    fn drop(&mut self) {
        self.stop();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayCreate(
    fd: c_int,
    remote: *mut c_void,
    io: *const Io,
) -> *mut Relay {
    // SAFETY: the caller's descriptor, remote and table.
    unsafe { create(fd, remote, io, None) }
}
/// RotorFSRelayCreate, for a relay that binds the folder's attachment
/// `folder` (Core/RotorFSCore.h). Failure, which a null attachment is too,
/// consumes nothing.
///
/// # Safety
/// RotorFSRelayCreate's contract; `folder` is null or an attachment
/// RotorFSLinkAttach handed out that was not detached.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayCreateBound(
    fd: c_int,
    remote: *mut c_void,
    io: *const Io,
    folder: *const Attachment,
) -> *mut Relay {
    if folder.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: the caller's live attachment, which RotorFSLinkAttach handed
    // out as its reference's pointer: the relay takes a reference of its
    // own, so the attachment outlives the relay whenever its host lets its
    // own go.
    let attachment = unsafe {
        Arc::increment_strong_count(folder);
        Arc::from_raw(folder)
    };
    let bound = Bound {
        attachment,
        seen: Mutex::new(([0; CONFIG], 0)),
        rights: Mutex::new(Vec::new()),
    };
    // SAFETY: the caller's descriptor, remote and table.
    unsafe { create(fd, remote, io, Some(bound)) }
}
/// A relay over `fd` and `remote`, bound to `bound` if it is given one:
/// null, with nothing consumed, for a descriptor, remote or table that is
/// none.
///
/// # Safety
/// RotorFSRelayCreate's contract.
unsafe fn create(
    fd: c_int,
    remote: *mut c_void,
    io: *const Io,
    bound: Option<Bound>,
) -> *mut Relay {
    if fd < 0 || remote.is_null() || io.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: success consumes the caller's exclusively owned descriptor.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    // The pumps then wait only in poll(2) slices that see the relay stop. A
    // descriptor that refuses the flag keeps blocking sends, which the relay's
    // shutdown wakes too, rather than fail a create the Agent counts on.
    let _ = set_nonblocking(fd.as_fd());
    // Larger buffers each way, the twin of the broker client's (control.rs):
    // the Agent's send buffer paces the download. A size the kernel refuses
    // keeps its default, never a failed create, as a refused flag does.
    enlarge_buffers(fd.as_fd());
    Box::into_raw(Box::new(Relay {
        fd,
        remote: Remote {
            pointer: remote,
            // SAFETY: caller supplies a readable table with lifetime-stable callbacks.
            io: unsafe { *io },
        },
        stopped: AtomicBool::new(false),
        bound,
    }))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayCancel(relay: *const Relay) {
    // SAFETY: caller retains the relay through cancellation and outstanding pumps.
    unsafe { &*relay }.stop();
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayDestroy(relay: *mut Relay) {
    if !relay.is_null() {
        // SAFETY: consume the unique handle only after both pump calls return.
        drop(unsafe { Box::from_raw(relay) });
    }
}
unsafe extern "C" fn consume(context: *mut c_void, bytes: *const c_void, length: usize) -> bool {
    // SAFETY: native read invokes synchronously with this live borrowed relay;
    // bytes covers length immutable readable bytes through write_local return.
    unsafe { &*context.cast::<Relay>() }.write_local(bytes, length)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayPump(relay: *const Relay, upload: bool) {
    // SAFETY: caller retains this immutable relay until both pump calls return.
    let relay = unsafe { &*relay };
    if upload {
        let mut bytes = vec![0_u8; CHUNK];
        // The hello the upload begins with, until the relay has vetted it.
        let mut hello = Some(Hello {
            bytes: [0; HELLO],
            count: 0,
        });
        while !relay.stopped() {
            let fd = relay.fd.as_fd();
            // The relay has no deadline: only bytes, the end of the stream or
            // an error end the upload, so the relay's own shutdown, the peer's
            // shutdown or its close. A slice that ends with none of them
            // checks whether the relay has stopped and waits again, so a lost
            // wake cannot hold the upload past its cancel. Each read tries
            // recv first, even after a short one: the remote write between
            // them gives the peer time to send more.
            let slice = Wait::Until(monotonic() + SLICE_SECONDS);
            // SAFETY: the read borrows one exclusive pump buffer.
            let received = unsafe { receive(fd, bytes.as_mut_ptr(), bytes.len(), slice, false) };
            let count = match received {
                Ok(count) if count > 0 && count <= bytes.len() => count,
                Err(libc::ETIMEDOUT) => continue,
                _ => break,
            };
            // The extension rings its doorbell here before a request on an
            // idle lane: the link's thread is awake before the bytes reach
            // the server. The wake never waits.
            if let Some(bound) = &relay.bound {
                bound.attachment.link().wake();
            }
            let mut passed = std::borrow::Cow::Borrowed(&bytes[..count]);
            if let Some(unvetted) = hello.as_mut() {
                let vetted = match relay.vet(unvetted, &bytes[..count]) {
                    Ok(vetted) => vetted,
                    Err(rule) => {
                        // Not a hello this relay passes: the server has
                        // none of it whole, and the relay ends here for
                        // both pumps.
                        rule.report();
                        relay.stop();
                        break;
                    }
                };
                // Vetted once the relay has seen all it judges a hello by.
                let seen = if relay.bound.is_some() {
                    HELLO
                } else {
                    FLAGS_END
                };
                if unvetted.count >= seen {
                    hello = None;
                }
                passed = vetted;
            }
            if passed.is_empty() {
                continue;
            }
            // SAFETY: native TLS copies/consumes this immutable chunk before return.
            let written = unsafe {
                (relay.remote.io.write)(relay.remote.pointer, passed.as_ptr().cast(), passed.len())
            };
            // What a bound relay held of the hello carried a session's
            // secret.
            if let std::borrow::Cow::Owned(mut held) = passed {
                helper::zero(&mut held);
            }
            if !written {
                break;
            }
        }
    } else {
        while !relay.stopped() {
            // SAFETY: relay, context and callback remain live through synchronous
            // native read/consume. Native Data is never retained or copied by Rust.
            if unsafe {
                (relay.remote.io.read)(
                    relay.remote.pointer,
                    (relay as *const Relay).cast_mut().cast(),
                    consume,
                )
            } != 1
            {
                break;
            }
        }
    }
}

#[cfg(test)]
#[path = "relay_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "relay_bound_tests.rs"]
mod bound_tests;
