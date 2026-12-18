//! A relay bound to a folder's attachment, over a real socket pair. The test
//! plays the folder's extension at the other end of the pair, and the native
//! remote callbacks, which stand in for the TLS connection to the server:
//! what the test queues there is the relay's download, one remote read per
//! queued chunk, so a test chooses how the server's bytes are cut.
//!
//! The attachment is a real one, to a real link: the client's end of a
//! made-up cable (ibv::fake), made as the Agent's own link hello makes one,
//! in a registry of the test's own.
//! Nothing answers at the cable's other end, and nothing has to: a bind opens
//! the folder's channel on the client's end alone, under the number its
//! config names, and no test here sends a request. A server's own config, and
//! requests through a bound folder, are in server/link_entry_tests.rs.
//!
//! The upload of a bound relay begins with the extension's hello, which the
//! relay passes on only if it is its attachment's: a test that sends
//! anything else first sends that hello (`Bound::greets`).
use super::*;
use crate::{
    big_endian::put_u32,
    endpoint,
    fence::Fence,
    ibv::fake::{self, Device, Wire},
    link_client::{
        AdviceStarterGuard, RotorFSLinkBind, RotorFSLinkDetach, RotorFSLinkStartAdvice,
        RotorFSLinkWake,
    },
    links::{self, Handle, Key, Registry, Timing},
    region::{self, Region},
};
use std::{
    collections::VecDeque,
    ffi::CString,
    io::{ErrorKind, Read, Write},
    mem,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::{Condvar, MutexGuard, atomic::AtomicU32},
    thread::{self, JoinHandle, ThreadId},
    time::{Duration, Instant},
};

const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// The slots of the link's slab: a server's end's, as both ends have.
const SLOTS: usize = links::SLOTS;
/// Every object of a made-up device that an owner's retirement destroys.
const ALL: u32 = fake::QUEUE_PAIR | fake::SEND_QUEUE | fake::RECEIVE_QUEUE;
/// The link's route. The client's GID is the lower, so its server draws the
/// even channel numbers.
const LOCAL: [u8; 16] = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const REMOTE: [u8; 16] = [2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const KEY: Key = Key {
    fingerprint: [b'e'; 64],
    local: LOCAL,
    remote: REMOTE,
};
const LINK: [u8; 16] = [0x62; 16];
/// The channel a test's config names.
const CHANNEL: u32 = 2;
const PENDING: u32 = region::TLRegionStatePending;
const ATTACHED: u32 = region::TLRegionStateAttached;
const FAILED: u32 = region::TLRegionStateFailed;
const DETACHED: u32 = region::TLRegionStateDetached;
/// What a server sends behind its config: Accepted, a proof record.
const ACCEPTED: usize = size_of::<protocol::TLShareRDMAProofWire>();
/// How long a test waits for a pump, a byte or a link before it fails
/// instead of hanging.
const STALL: Duration = Duration::from_secs(60);
/// A link that turns every millisecond, and that silence never retires.
const QUICK: Timing = Timing {
    warm: 0.01,
    slice: Duration::from_millis(1),
    stall: 1e9,
    clock: crate::queue::monotonic,
};
/// A link that sleeps as soon as nothing happens, until it is woken.
const ASLEEP: Timing = Timing {
    warm: 0.,
    slice: Duration::from_secs(3600),
    stall: 1e9,
    clock: crate::queue::monotonic,
};

/// Waits, in real time, until `ready` holds.
fn until(what: &str, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + STALL;
    while !ready() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        thread::sleep(Duration::from_micros(200));
    }
}

/// The client's end of a link on a made-up cable, in a registry of its own.
struct Linked {
    registry: &'static Registry,
    link: Arc<Handle>,
    wire: Arc<Wire>,
    /// The cable's devices, which outlive the link's thread.
    devices: Option<[Box<Device>; 2]>,
}
impl Linked {
    fn new(timing: Timing) -> Self {
        let (wire, mut devices) = Wire::pair(0x5eed, RECEIVES + 8);
        // A link's thread borrows its registry for as long as the process
        // runs, so a test's is never freed.
        let registry: &'static Registry = Box::leak(Box::new(Registry::new(timing)));
        let setup = endpoint::Setup {
            created: devices[0].created(SLOTS * SLOT),
            ..endpoint::Setup::default()
        };
        let fence = Arc::new(Fence::new());
        let link = registry.made(KEY, c"rdma_en1", LINK, setup, fence, None);
        Self {
            registry,
            link: link.unwrap(),
            wire,
            devices: Some(devices),
        }
    }
    /// Whether the link is up in its registry.
    fn up(&self) -> bool {
        self.registry.up(&KEY).is_some()
    }
    /// The link retired with `code`: its thread has ended, its queue pair
    /// is destroyed, every slot is back in its pool, and its registry holds
    /// nothing.
    fn ended(&self, code: c_int) {
        assert_eq!(self.link.retired(), Some(code));
        self.link.join();
        assert_eq!(self.devices.as_ref().unwrap()[0].destroyed(), ALL);
        assert_eq!(self.wire.posted(0), (0, 0));
        // Every slot, with those of the extent each folder brought.
        let pool = self.link.pool();
        assert!(pool.bytes() >= SLOTS * SLOT);
        assert_eq!(pool.free(), pool.bytes() / SLOT);
        assert!(!self.up());
    }
    /// Retires a link that no folder was bound to, and checks its end.
    fn retire(&self) {
        self.link.retire(libc::ECANCELED);
        self.ended(libc::ECANCELED);
    }
}
/// A test that fails leaves its link's thread running: it keeps its devices.
impl Drop for Linked {
    fn drop(&mut self) {
        if thread::panicking() {
            mem::forget(self.devices.take());
        }
    }
}

/// One folder: the Agent's attachment as RotorFSLinkAttach hands it out, a
/// reference's pointer, and the extension's mapping of the folder's region.
struct Folder {
    pointer: *const Attachment,
    /// The test's own reference, which counts the others.
    attachment: Arc<Attachment>,
    extension: Region,
    name: CString,
}
impl Folder {
    fn new(link: &Arc<Handle>) -> Self {
        Self::made(link, false)
    }
    /// A folder's write lane: an attachment whose channel opens writes
    /// only.
    fn writer(link: &Arc<Handle>) -> Self {
        Self::made(link, true)
    }
    fn made(link: &Arc<Handle>, writes: bool) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = CString::new(format!("/rfs-r{}-{next}", std::process::id())).unwrap();
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before the region is made.
        let _ = region::unlink(&name);
        let link = Arc::clone(link);
        let attachment = if writes {
            Attachment::create_writer(link, &name)
        } else {
            Attachment::create(link, &name)
        };
        let attachment = Arc::new(attachment.unwrap());
        assert_eq!(attachment.writes(), writes);
        let extension = Region::open(&name, attachment.region_bytes()).unwrap();
        assert_eq!(extension.state(), PENDING);
        Self {
            pointer: Arc::into_raw(Arc::clone(&attachment)),
            attachment,
            extension,
            name,
        }
    }
    /// The region's state and its errno, as the extension reads them.
    fn state(&self) -> (u32, u32) {
        (self.extension.state(), self.extension.error())
    }
    /// Whether the region's name is still linked.
    fn linked(&self) -> bool {
        match Region::open(&self.name, self.extension.bytes()) {
            Ok(_) => true,
            Err(code) => {
                assert_eq!(code, libc::ENOENT);
                false
            }
        }
    }
    /// The references to the attachment besides the test's own.
    fn references(&self) -> usize {
        Arc::strong_count(&self.attachment) - 1
    }
    /// RotorFSLinkBind with `config`.
    fn bind(&self, config: &[u8]) -> c_int {
        // SAFETY: the folder's live attachment and the config's bytes.
        unsafe { RotorFSLinkBind(self.pointer, config.as_ptr(), config.len()) }
    }
    /// RotorFSLinkDetach, once.
    fn detach(&self) {
        // SAFETY: the reference `new` took for the host, given back once.
        unsafe { RotorFSLinkDetach(self.pointer) };
    }
}
impl Drop for Folder {
    fn drop(&mut self) {
        // A test that failed before its detach leaves no name either.
        let _ = region::unlink(&self.name);
    }
}

/// A config that names `channel` of the link `link`, as a server answers an
/// attaching hello, and has `status`.
fn config(link: &[u8; 16], channel: u32, status: c_int) -> [u8; CONFIG] {
    let mut config = [0; CONFIG];
    for (at, value) in [
        (0, protocol::TLShareConfigMagic as u32),
        (4, protocol::TLShareProtocolVersion as u32),
        (8, status as u32),
        (16, protocol::TLShareCellBytes as u32),
        (20, RECEIVES as u32),
        (116, protocol::TLShareTransportRDMA),
        (120, channel),
    ] {
        put_u32(&mut config, at, value);
    }
    if status == 0 {
        config[36..52].copy_from_slice(link);
    }
    // A share's name and IDs and a session's ID and secret, which the
    // relay passes on as they are.
    for (at, byte) in config.iter_mut().enumerate().skip(124) {
        *byte = (at % 251) as u8 + 1;
    }
    config
}
/// The hello of the extension of a folder attached to the link `link`, over
/// the link's route: a lane's, with Attach, the two GIDs of the link's key
/// and the link's ID, and a share, a trust and a session's ID and secret,
/// which the relay passes on as they are.
fn hello(link: &[u8; 16]) -> [u8; HELLO] {
    let mut hello = [0; HELLO];
    for (at, byte) in hello.iter_mut().enumerate().skip(16) {
        *byte = (at % 249) as u8 + 3;
    }
    let flags = protocol::TLShareFlagAttach as u32 | protocol::TLShareFlagReadWrite as u32;
    for (at, value) in [
        (0, protocol::TLShareHelloMagic as u32),
        (4, protocol::TLShareProtocolVersion as u32),
        (8, flags),
    ] {
        put_u32(&mut hello, at, value);
    }
    hello[CLIENT_GID..SERVER_GID].copy_from_slice(&LOCAL);
    hello[SERVER_GID..LINK_ID].copy_from_slice(&REMOTE);
    hello[LINK_ID..].copy_from_slice(link);
    hello
}
/// A download: `config`, then what a server sends behind it, Accepted and
/// the first responses of a session, made up.
fn stream(config: &[u8; CONFIG]) -> Vec<u8> {
    let behind = (0..ACCEPTED + 3000).map(|at| (at % 241) as u8 + 7);
    config.iter().copied().chain(behind).collect()
}

/// The TLS connection's side of a relay.
#[derive(Default)]
struct TlsState {
    /// The chunks no remote read has taken yet.
    incoming: VecDeque<Vec<u8>>,
    /// The remote stream ends behind the chunks.
    ended: bool,
    cancelled: bool,
    cancels: u32,
    releases: u32,
    /// What the upload wrote, and the length of each of its writes.
    sent: Vec<u8>,
    writes: Vec<usize>,
}
#[derive(Default)]
struct Tls {
    state: Mutex<TlsState>,
    changed: Condvar,
}
impl Tls {
    /// Callbacks must not unwind, so they never panic on a poisoned lock.
    fn state(&self) -> MutexGuard<'_, TlsState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Queues one remote read's bytes.
    fn give(&self, chunk: &[u8]) {
        self.state().incoming.push_back(chunk.to_vec());
        self.changed.notify_all();
    }
    /// Ends the remote stream behind what is queued.
    fn end(&self) {
        self.state().ended = true;
        self.changed.notify_all();
    }
}
unsafe extern "C" fn tls_write(context: *mut c_void, bytes: *const c_void, length: usize) -> bool {
    // SAFETY: the relay passes the remote it was given, which the fixture
    // keeps alive, and lends `length` readable bytes until this returns.
    let (tls, bytes) = unsafe {
        (
            &*context.cast::<Tls>(),
            slice::from_raw_parts(bytes.cast::<u8>(), length),
        )
    };
    let mut state = tls.state();
    state.sent.extend_from_slice(bytes);
    state.writes.push(length);
    drop(state);
    tls.changed.notify_all();
    true
}
unsafe extern "C" fn tls_read(
    context: *mut c_void,
    destination: *mut c_void,
    consume: Consume,
) -> c_int {
    // SAFETY: the relay passes the remote it was given, which the fixture
    // keeps alive.
    let tls = unsafe { &*context.cast::<Tls>() };
    let mut state = tls.state();
    let chunk = loop {
        if state.cancelled {
            return -1;
        }
        if let Some(chunk) = state.incoming.pop_front() {
            break chunk;
        }
        if state.ended {
            return 0;
        }
        let waited = tls.changed.wait_timeout(state, STALL);
        let (next, timeout) = waited.unwrap_or_else(PoisonError::into_inner);
        if timeout.timed_out() {
            return -1;
        }
        state = next;
    };
    drop(state);
    // SAFETY: consume is the relay's synchronous callback for destination,
    // and the chunk outlives it.
    if unsafe { consume(destination, chunk.as_ptr().cast(), chunk.len()) } {
        1
    } else {
        -1
    }
}
unsafe extern "C" fn tls_cancel(context: *mut c_void) {
    // SAFETY: as in tls_read.
    let tls = unsafe { &*context.cast::<Tls>() };
    let mut state = tls.state();
    state.cancelled = true;
    state.cancels += 1;
    tls.changed.notify_all();
}
unsafe extern "C" fn tls_release(context: *mut c_void) {
    // SAFETY: as in tls_read.
    unsafe { &*context.cast::<Tls>() }.state().releases += 1;
}
const IO: Io = Io {
    write: tls_write,
    read: tls_read,
    cancel: tls_cancel,
    release: tls_release,
};

/// A relay, for the thread that runs one of its pumps.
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

/// A relay bound to a folder's attachment, with both pumps running, and the
/// extension's end of its socket.
struct Bound {
    relay: *mut Relay,
    tls: Arc<Tls>,
    extension: UnixStream,
    pumps: Vec<(bool, JoinHandle<()>)>,
}
impl Bound {
    fn new(folder: &Folder) -> Self {
        let (mine, extension) = UnixStream::pair().unwrap();
        let tls = Arc::new(Tls::default());
        let before = folder.references();
        // SAFETY: the descriptor is the relay's on success, the fixture
        // keeps the remote alive past destroy, and the folder's attachment
        // is live.
        let relay = unsafe {
            RotorFSRelayCreateBound(
                mine.into_raw_fd(),
                Arc::as_ptr(&tls).cast_mut().cast(),
                &IO,
                folder.pointer,
            )
        };
        assert!(!relay.is_null());
        // The relay holds a reference of its own.
        assert_eq!(folder.references(), before + 1);
        extension.set_read_timeout(Some(STALL)).unwrap();
        let pumps = [true, false].map(|upload| {
            let shared = Shared(relay);
            let kept = Arc::clone(&tls);
            let thread = thread::spawn(move || {
                shared.pump(upload);
                drop(kept);
            });
            (upload, thread)
        });
        Self {
            relay,
            tls,
            extension,
            pumps: pumps.into(),
        }
    }
    /// The next `count` bytes the extension reads.
    fn read(&mut self, count: usize) -> Vec<u8> {
        let mut bytes = vec![0; count];
        self.extension.read_exact(&mut bytes).unwrap();
        bytes
    }
    /// The next `count` bytes the extension reads, each read a recvmsg with
    /// room for descriptors, as the lane's handshake reads Accepted, and the
    /// descriptors that came, each with the place in those bytes of the
    /// first byte of the read that brought it.
    fn receive(&mut self, count: usize) -> (Vec<u8>, Vec<(usize, OwnedFd)>) {
        use rustix::net::{RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags};
        use std::{io::IoSliceMut, mem::MaybeUninit};
        let mut bytes = vec![0; count];
        let mut passed = Vec::new();
        let mut done = 0;
        while done < count {
            let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(4))];
            let mut control = RecvAncillaryBuffer::new(&mut space);
            let message = rustix::net::recvmsg(
                &self.extension,
                &mut [IoSliceMut::new(&mut bytes[done..])],
                &mut control,
                RecvFlags::empty(),
            )
            .unwrap();
            assert_ne!(message.bytes, 0, "the stream ended at {done} of {count}");
            for message in control.drain() {
                if let RecvAncillaryMessage::ScmRights(descriptors) = message {
                    passed.extend(descriptors.map(|descriptor| (done, descriptor)));
                }
            }
            done += message.bytes;
        }
        (bytes, passed)
    }
    /// Whether no byte waits for the extension at the call.
    fn empty(&mut self) -> bool {
        self.extension.set_nonblocking(true).unwrap();
        let mut byte = [0];
        let read = self.extension.read(&mut byte);
        self.extension.set_nonblocking(false).unwrap();
        match read {
            Err(error) => {
                assert_eq!(error.kind(), ErrorKind::WouldBlock);
                true
            }
            Ok(_) => false,
        }
    }
    /// The thread the upload's pump runs on, which writes the relay's lines
    /// to the unified log.
    fn upload(&self) -> ThreadId {
        let (_, pump) = self.pumps.iter().find(|(upload, _)| *upload).unwrap();
        pump.thread().id()
    }
    /// Waits for the download's pump, which a failed bind or the remote
    /// stream's end ends.
    fn download_ends(&mut self) {
        let at = self.pumps.iter().position(|(upload, _)| !upload);
        self.pumps.remove(at.unwrap()).1.join().unwrap();
    }
    /// Sends the hello of the folder's extension, which attaches to the
    /// test's link, and waits until the relay has passed it on: the hello.
    fn greets(&mut self) -> Vec<u8> {
        let hello = hello(&LINK);
        self.extension.write_all(&hello).unwrap();
        until("the hello's remote write", || {
            self.tls.state().sent == hello
        });
        hello.to_vec()
    }
    /// Waits for both pumps, which a relay that stopped itself ends.
    fn ends(&mut self) {
        let waited = Instant::now();
        while self.pumps.iter().any(|(_, pump)| !pump.is_finished()) {
            assert!(waited.elapsed() < STALL, "the relay did not stop itself");
            thread::sleep(Duration::from_micros(200));
        }
        for (_, pump) in self.pumps.drain(..) {
            pump.join().unwrap();
        }
    }
    /// Cancels the relay, joins its pumps and destroys it: what the
    /// extension had not read. The remote was cancelled and released once.
    fn finish(mut self) -> Vec<u8> {
        // SAFETY: the relay is live until destroy.
        unsafe { RotorFSRelayCancel(self.relay) };
        for (_, pump) in self.pumps.drain(..) {
            pump.join().unwrap();
        }
        // SAFETY: both pumps have returned; the handle is consumed once.
        unsafe { RotorFSRelayDestroy(self.relay) };
        let state = self.tls.state();
        assert_eq!((state.cancels, state.releases), (1, 1));
        drop(state);
        let mut rest = Vec::new();
        self.extension.read_to_end(&mut rest).unwrap();
        rest
    }
}

/// The config passes unchanged, byte for byte, with what follows it,
/// however the remote reads cut the download: a byte at a time, cut one
/// byte before the config's end, at its end and one byte past it, and all
/// at once with Accepted behind it. In each case the folder is bound once
/// the extension can read the byte behind the config, to the channel the
/// config names, exactly once: what follows changes nothing, a second
/// config among it included, and the folder's detach is its link's last.
#[test]
fn a_config_passes_unchanged_and_binds_its_folder_however_it_is_cut() {
    let cuts: [(&str, &[usize]); 5] = [
        ("a byte at a time", &[1]),
        ("one byte short", &[CONFIG - 1]),
        ("at the config's end", &[CONFIG]),
        ("one byte past", &[CONFIG + 1]),
        ("all at once", &[usize::MAX]),
    ];
    for (case, cut) in cuts {
        let linked = Linked::new(QUICK);
        let folder = Folder::new(&linked.link);
        assert!(folder.linked());
        let mut bound = Bound::new(&folder);
        let config = config(&LINK, CHANNEL, 0);
        let mut stream = stream(&config);
        // A second config, for another channel, behind the first.
        stream.extend_from_slice(&self::config(&LINK, CHANNEL + 2, 0));
        let mut rest = stream.as_slice();
        for index in 0.. {
            if rest.is_empty() {
                break;
            }
            // The first cut, then the same again, or what is left.
            let length = cut[index.min(cut.len() - 1)].min(rest.len());
            let (chunk, behind) = rest.split_at(length);
            bound.tls.give(chunk);
            rest = behind;
        }
        assert_eq!(bound.read(CONFIG), config, "{case}");
        // The byte behind the config comes only after the bind.
        assert_eq!(bound.read(1), stream[CONFIG..=CONFIG], "{case}");
        assert_eq!(folder.state(), (ATTACHED, 0), "{case}");
        assert_eq!(folder.extension.channel(), CHANNEL, "{case}");
        assert!(!folder.linked(), "{case}");
        let behind = stream.len() - CONFIG - 1;
        assert!(bound.read(behind) == stream[CONFIG + 1..], "{case}");
        // Bound once, to the first config's channel.
        assert_eq!(folder.bind(&config), libc::EALREADY, "{case}");
        assert_eq!(folder.extension.channel(), CHANNEL, "{case}");
        assert_eq!(linked.link.retired(), None, "{case}");
        bound.tls.end();
        bound.download_ends();
        assert_eq!(bound.finish(), [0; 0], "{case}");
        assert_eq!(folder.references(), 1, "{case}");
        // The one channel the relay opened was the link's last.
        folder.detach();
        assert_eq!(folder.references(), 0, "{case}");
        assert_eq!(folder.state(), (DETACHED, 0), "{case}");
        linked.ended(libc::ENOTCONN);
    }
}

/// The relay holds back the byte behind the config until the bind has
/// returned. Here the bind waits: the test holds the attachment. The
/// extension reads the whole config, and once the relay's pump is in the
/// bind, which comes after anything the pump passes ahead of it, nothing
/// behind it, and the region reads pending. Once the bind goes on, the rest
/// passes, and the region reads attached before the extension has the next
/// byte.
#[test]
fn the_byte_behind_the_config_waits_for_the_bind() {
    for cut in [CONFIG, usize::MAX] {
        let linked = Linked::new(QUICK);
        let folder = Folder::new(&linked.link);
        let mut bound = Bound::new(&folder);
        let config = config(&LINK, CHANNEL, 0);
        let stream = stream(&config);
        let held = folder.attachment.hold();
        let (first, behind) = stream.split_at(cut.min(stream.len()));
        bound.tls.give(first);
        if !behind.is_empty() {
            bound.tls.give(behind);
        }
        assert_eq!(bound.read(CONFIG), config);
        until("the bind", || folder.attachment.binds() == 1);
        assert!(bound.empty(), "a byte passed before the bind");
        assert_eq!(folder.state(), (PENDING, 0));
        assert!(folder.linked());
        drop(held);
        assert_eq!(bound.read(1), stream[CONFIG..=CONFIG]);
        assert_eq!(folder.state(), (ATTACHED, 0));
        assert!(bound.read(stream.len() - CONFIG - 1) == stream[CONFIG + 1..]);
        assert_eq!(bound.finish(), [0; 0]);
        folder.detach();
        linked.ended(libc::ENOTCONN);
    }
}

/// A download whose first bytes bind nothing ends there, as a failed write
/// ends one: the extension has those bytes, a config's length, and nothing
/// behind them, and the download's pump returns. That is a first message
/// that is no config of this build, by its magic or by its version, a
/// config with a status, and a config that names no channel of the link.
/// The folder's region reads failed with the error, and its name is
/// unlinked. Only ESTALE touches the link: the server no longer has it, so
/// it is retired, and the next folder's attach makes a new one.
#[test]
fn a_download_that_binds_nothing_ends_at_its_config() {
    type Change = fn(&mut [u8; CONFIG]);
    let cases: [(&str, c_int, c_int, Change); 6] = [
        ("another magic", 0, libc::EPROTO, |c| c[0] ^= 0x40),
        ("another version", 0, libc::EPROTO, |c| c[7] ^= 1),
        ("a refusal", libc::EACCES, libc::EACCES, |_| {}),
        ("a link that is full", libc::EMFILE, libc::EMFILE, |_| {}),
        ("no channel", 0, libc::EPROTO, |c| c[120..124].fill(0)),
        ("a link the server lost", libc::ESTALE, libc::ESTALE, |_| {}),
    ];
    for (case, status, error, change) in cases {
        let linked = Linked::new(QUICK);
        let other = Folder::new(&linked.link);
        assert_eq!(other.bind(&config(&LINK, CHANNEL + 2, 0)), 0, "{case}");
        let folder = Folder::new(&linked.link);
        let mut bound = Bound::new(&folder);
        let mut first = config(&LINK, CHANNEL, status);
        change(&mut first);
        let stream = stream(&first);
        // In two reads, and in one: the bytes behind are in hand both
        // times, and are not passed on.
        bound.tls.give(&stream[..CONFIG + 40]);
        bound.tls.give(&stream[CONFIG + 40..]);
        bound.download_ends();
        assert_eq!(bound.read(CONFIG), first, "{case}");
        assert_eq!(folder.state(), (FAILED, error as u32), "{case}");
        assert!(!folder.linked(), "{case}");
        assert_eq!(folder.bind(&config(&LINK, CHANNEL, 0)), error, "{case}");
        // The relay's owner cancels it when a pump returns: the extension
        // reads the end of its stream, with nothing behind the config.
        assert_eq!(bound.finish(), [0; 0], "{case}");
        folder.detach();
        if error == libc::ESTALE {
            assert_eq!(other.state().0, region::TLRegionStateLost, "{case}");
            assert_eq!(other.state().1, libc::ESTALE as u32, "{case}");
            assert!(!linked.up(), "{case}");
            other.detach();
            linked.ended(libc::ESTALE);
        } else {
            assert_eq!(other.state(), (ATTACHED, 0), "{case}");
            assert_eq!(linked.link.retired(), None, "{case}");
            other.detach();
            linked.ended(libc::ENOTCONN);
        }
    }
}

/// The upload wakes the link's thread for the bytes the extension sends,
/// whether the folder is bound yet or not, and passes them on unchanged.
/// The link sleeps until something wakes it, so each turn its thread makes
/// here follows a wake. RotorFSLinkWake wakes it the same way.
#[test]
fn bytes_from_the_extension_wake_the_link() {
    let linked = Linked::new(ASLEEP);
    let folder = Folder::new(&linked.link);
    let mut bound = Bound::new(&folder);
    let link = &linked.link;
    // The extension's hello comes first, and wakes the link as well.
    let mut sent = bound.greets();
    let asleep = || {
        until("the link at rest", || link.rests());
        link.turns()
    };
    for round in 0..4u8 {
        if round == 2 {
            // The folder's config passes, and its channel opens.
            let config = config(&LINK, CHANNEL, 0);
            bound.tls.give(&config);
            assert_eq!(bound.read(CONFIG), config);
            until("the folder's channel", || folder.state() == (ATTACHED, 0));
        }
        let turns = asleep();
        let bytes = [round; 37];
        bound.extension.write_all(&bytes).unwrap();
        sent.extend_from_slice(&bytes);
        until("the link's turn", || link.turns() > turns);
        until("the upload's write", || bound.tls.state().sent == sent);
    }
    let turns = asleep();
    // SAFETY: the folder's live attachment, and no attachment.
    unsafe {
        RotorFSLinkWake(folder.pointer);
        RotorFSLinkWake(ptr::null());
    }
    until("the link's turn", || link.turns() > turns);
    assert_eq!(bound.finish(), [0; 0]);
    folder.detach();
    linked.ended(libc::ENOTCONN);
}

/// A relay keeps its attachment alive whenever its host lets its own
/// reference go. A folder that is detached before its config passes binds
/// nothing: the download ends at the config, no channel is opened on the
/// link, and the region reads detached, as the detach left it. The relay
/// is destroyed after the detach here, and before it in every other test.
#[test]
fn a_relay_outlives_its_hosts_detach_and_binds_nothing_after_it() {
    let linked = Linked::new(QUICK);
    let folder = Folder::new(&linked.link);
    let mut bound = Bound::new(&folder);
    assert_eq!(folder.references(), 2);
    folder.detach();
    assert_eq!(folder.references(), 1);
    assert_eq!(folder.state(), (DETACHED, 0));
    assert!(!folder.linked());
    let config = config(&LINK, CHANNEL, 0);
    bound.tls.give(&stream(&config));
    bound.download_ends();
    assert_eq!(bound.read(CONFIG), config);
    assert_eq!(folder.state(), (DETACHED, 0));
    assert_eq!(folder.bind(&config), libc::ECANCELED);
    // The upload still wakes the link the attachment was made on, and
    // still passes its attachment's hello and what follows it.
    let mut sent = bound.greets();
    bound.extension.write_all(b"late").unwrap();
    sent.extend_from_slice(b"late");
    until("the upload's write", || bound.tls.state().sent == sent);
    assert_eq!(bound.finish(), [0; 0]);
    assert_eq!(folder.references(), 0);
    // No channel was ever opened: the link is as it was adopted.
    assert_eq!(linked.link.retired(), None);
    linked.retire();
}

/// A bound relay is made of what a relay is made of, and an attachment:
/// without any of them there is none, and nothing is consumed. The
/// descriptor stays open, the remote is neither cancelled nor released, and
/// the attachment has no new reference.
#[test]
fn a_bound_relay_needs_its_attachment() {
    let linked = Linked::new(QUICK);
    let folder = Folder::new(&linked.link);
    let (mine, mut peer) = UnixStream::pair().unwrap();
    let tls = Arc::new(Tls::default());
    let remote: *mut c_void = Arc::as_ptr(&tls).cast_mut().cast();
    let fd = std::os::fd::AsRawFd::as_raw_fd(&mine);
    // SAFETY: each call is refused, and consumes nothing.
    unsafe {
        assert!(RotorFSRelayCreateBound(fd, remote, &IO, ptr::null()).is_null());
        assert!(RotorFSRelayCreateBound(-1, remote, &IO, folder.pointer).is_null());
        assert!(RotorFSRelayCreateBound(fd, ptr::null_mut(), &IO, folder.pointer).is_null());
        assert!(RotorFSRelayCreateBound(fd, remote, ptr::null(), folder.pointer).is_null());
    }
    assert_eq!(folder.references(), 1);
    let state = tls.state();
    assert_eq!((state.cancels, state.releases), (0, 0));
    drop(state);
    // The descriptor is still the test's.
    (&mine).write_all(b"open").unwrap();
    let mut read = [0; 4];
    peer.read_exact(&mut read).unwrap();
    assert_eq!(&read, b"open");
    // RotorFSLinkBind refuses what is no config's length, and no pointer,
    // and leaves the attachment as it was.
    let config = config(&LINK, CHANNEL, 0);
    assert_eq!(folder.bind(&config[..CONFIG - 1]), libc::EINVAL);
    // SAFETY: null arguments, which the call refuses.
    unsafe {
        assert_eq!(
            RotorFSLinkBind(ptr::null(), config.as_ptr(), CONFIG),
            libc::EINVAL
        );
        assert_eq!(
            RotorFSLinkBind(folder.pointer, ptr::null(), CONFIG),
            libc::EINVAL
        );
        RotorFSLinkDetach(ptr::null());
    }
    assert_eq!(folder.state(), (PENDING, 0));
    assert!(folder.linked());
    folder.detach();
    assert_eq!(folder.state(), (DETACHED, 0));
    assert!(!folder.linked());
    linked.retire();
}

/// A bound relay holds the upload until the extension's hello is whole, and
/// then passes the hello and what follows it unchanged, however the
/// extension's writes cut them: a byte at a time, one byte short of the
/// hello, at its end, one byte past it, and all at once. The first bytes
/// the server has are the whole hello.
#[test]
fn a_hello_is_held_until_it_is_whole_and_passes_unchanged_however_it_is_cut() {
    let cuts: [(&str, usize); 5] = [
        ("a byte at a time", 1),
        ("one byte short", HELLO - 1),
        ("at the hello's end", HELLO),
        ("one byte past", HELLO + 1),
        ("all at once", usize::MAX),
    ];
    for (case, cut) in cuts {
        // The link sleeps until something wakes it, and each read of the
        // upload wakes it: a turn says that the upload took the bytes.
        let linked = Linked::new(ASLEEP);
        let folder = Folder::new(&linked.link);
        let mut bound = Bound::new(&folder);
        let link = &linked.link;
        let mut stream = hello(&LINK).to_vec();
        // What an extension sends behind its hello, made up.
        stream.extend((0..300).map(|at| (at % 239) as u8 + 5));
        for piece in stream.chunks(cut.min(stream.len())) {
            until("the link at rest", || link.rests());
            let turns = link.turns();
            bound.extension.write_all(piece).unwrap();
            until("the upload's read", || link.turns() > turns);
        }
        until("the upload's writes", || {
            bound.tls.state().sent.len() == stream.len()
        });
        let state = bound.tls.state();
        assert!(state.sent == stream, "{case}");
        assert!(state.writes[0] >= HELLO, "{case}: {:?}", state.writes);
        drop(state);
        assert_eq!(folder.state(), (PENDING, 0), "{case}");
        assert_eq!(bound.finish(), [0; 0], "{case}");
        folder.detach();
        assert_eq!(linked.link.retired(), None, "{case}");
        linked.retire();
    }
}

/// A bound relay passes no hello but its attachment's: a lane's, with
/// Attach, that names the two GIDs of the attachment's link and the link's
/// ID. The connection to the server presents the Agent's certificate, so
/// the server would take any other hello for the Agent's word. One that
/// names another link, or another route, is answered with ESTALE, which
/// the Agent takes to mean that the server lost the link its folders share,
/// and retires it. A link hello retires every link the server has to this
/// Mac. So the relay stops with nothing passed on, and what the extension
/// chose changes nothing for the folder beside it: its channel stays open,
/// and the link stays up.
#[test]
fn a_bound_relay_passes_no_hello_but_its_attachments() {
    type Change = fn(&mut [u8; HELLO]);
    fn flags(hello: &mut [u8; HELLO], flags: u64) {
        put_u32(hello, FLAGS, flags as u32);
    }
    const ATTACH: u64 = protocol::TLShareFlagAttach as u64;
    const QUERY: u64 = protocol::TLShareFlagAccessQuery as u64;
    const LINKING: u64 = protocol::TLShareFlagLink as u64;
    const RDMA: u64 = protocol::TLShareFlagRequireRDMA as u64;
    let cases: [(&str, &str, Change); 9] = [
        ("another link", "link_id", |h| h[LINK_ID..].fill(0x4d)),
        ("no link", "link_id", |h| h[LINK_ID..].fill(0)),
        ("another client GID", "route", |h| h[CLIENT_GID] ^= 1),
        ("another server GID", "route", |h| h[SERVER_GID + 15] ^= 1),
        ("another route and link", "route", |h| {
            h[SERVER_GID] ^= 1;
            h[LINK_ID..].fill(0x4d);
        }),
        ("no Attach", "not_attach", |h| flags(h, 0)),
        ("a query", "query", |h| flags(h, ATTACH | QUERY)),
        ("Attach and Link", "link_hello", |h| {
            flags(h, ATTACH | LINKING)
        }),
        ("a link hello", "link_hello", |h| {
            flags(h, QUERY | RDMA | LINKING);
            h[LINK_ID..].fill(0);
        }),
    ];
    for (case, rule, change) in cases {
        let linked = Linked::new(QUICK);
        let other = Folder::new(&linked.link);
        assert_eq!(other.bind(&config(&LINK, CHANNEL + 2, 0)), 0, "{case}");
        let folder = Folder::new(&linked.link);
        let mut bound = Bound::new(&folder);
        let mut refused = hello(&LINK);
        change(&mut refused);
        let upload = bound.upload();
        // The hello, and bytes behind it, in hand at once: one write, so
        // the upload's pump reads them in one chunk.
        let mut sent = refused.to_vec();
        sent.extend_from_slice(&[0x5a; 64]);
        bound.extension.write_all(&sent).unwrap();
        // The relay stops itself: both pumps return. Its one line in the
        // log names the rule that refused the hello.
        bound.ends();
        assert_eq!(super::tests::refusals(upload), [rule], "{case}");
        let state = bound.tls.state();
        assert!(state.sent.is_empty(), "{case}: {:?}", state.writes);
        assert_eq!(state.cancels, 1, "{case}");
        drop(state);
        // Nothing was bound and nothing failed: the folder's host lets the
        // attachment go when its relay ends.
        assert_eq!(folder.state(), (PENDING, 0), "{case}");
        assert_eq!(other.state(), (ATTACHED, 0), "{case}");
        assert_eq!(linked.link.retired(), None, "{case}");
        assert!(linked.up(), "{case}");
        assert_eq!(bound.finish(), [0; 0], "{case}");
        folder.detach();
        assert_eq!(other.state(), (ATTACHED, 0), "{case}");
        other.detach();
        linked.ended(libc::ENOTCONN);
    }
}

/// The folder's bell reaches the extension with the first byte behind the
/// config, however the remote reads cut the download: a byte at a time, at
/// the config's end, one byte past it, and all at once. The extension reads
/// the whole download as the lane's handshake reads Accepted, with room for
/// descriptors in every read, and one descriptor comes, with the read that
/// starts at the byte behind the config: no byte of the config carries one,
/// and a read that would run from the config into that byte stops at it.
/// The descriptor is a datagram socket whose other end is open: the
/// folder's channel holds it.
#[test]
fn the_bell_rides_on_the_byte_behind_the_config() {
    let cuts: [(&str, usize); 4] = [
        ("a byte at a time", 1),
        ("at the config's end", CONFIG),
        ("one byte past", CONFIG + 1),
        ("all at once", usize::MAX),
    ];
    for (case, cut) in cuts {
        let linked = Linked::new(QUICK);
        let folder = Folder::new(&linked.link);
        let mut bound = Bound::new(&folder);
        let config = config(&LINK, CHANNEL, 0);
        let stream = stream(&config);
        for chunk in stream.chunks(cut.min(stream.len())) {
            bound.tls.give(chunk);
        }
        let (bytes, mut passed) = bound.receive(stream.len());
        assert!(bytes == stream, "{case}");
        // The link's slab, the end of the pipe the extension keeps with
        // its mapping of it, then the bell, all with the byte behind the
        // config.
        assert_eq!(passed.len(), 3, "{case}");
        let (place, bell) = passed.pop().unwrap();
        assert_eq!(
            (place, passed[0].0, passed[1].0),
            (CONFIG, CONFIG, CONFIG),
            "{case}"
        );
        assert_eq!(folder.state(), (ATTACHED, 0), "{case}");
        let kind = rustix::net::sockopt::socket_type(&bell).unwrap();
        assert_eq!(kind, rustix::net::SocketType::DGRAM, "{case}");
        assert_eq!(
            rustix::net::send(&bell, &[0], rustix::net::SendFlags::empty()),
            Ok(1)
        );
        assert_eq!(bound.finish(), [0; 0], "{case}");
        folder.detach();
        linked.ended(libc::ENOTCONN);
    }
}

/// A write lane's attachment binds as a folder's does, and its relay passes
/// the lane's extension the bell alone, with the byte behind the config: no
/// slab and no pipe, since a write lane's channel hands the extension no
/// cell. The link adds no extent for it, where it adds one for a folder.
#[test]
fn a_write_lanes_relay_passes_its_bell_alone() {
    let linked = Linked::new(QUICK);
    let slab = linked.link.pool().bytes();
    let folder = Folder::writer(&linked.link);
    let mut bound = Bound::new(&folder);
    let config = config(&LINK, CHANNEL, 0);
    let stream = stream(&config);
    bound.tls.give(&stream);
    let (bytes, mut passed) = bound.receive(stream.len());
    assert!(bytes == stream);
    assert_eq!(passed.len(), 1);
    let (place, bell) = passed.pop().unwrap();
    assert_eq!(place, CONFIG);
    assert_eq!(folder.state(), (ATTACHED, 0));
    let kind = rustix::net::sockopt::socket_type(&bell).unwrap();
    assert_eq!(kind, rustix::net::SocketType::DGRAM);
    assert_eq!(linked.link.pool().bytes(), slab);
    assert_eq!(bound.finish(), [0; 0]);
    folder.detach();
    linked.ended(libc::ENOTCONN);

    // A folder on a link of its own brings that link an extent.
    let linked = Linked::new(QUICK);
    let slab = linked.link.pool().bytes();
    let folder = Folder::new(&linked.link);
    let mut bound = Bound::new(&folder);
    bound.tls.give(&stream);
    let (_, passed) = bound.receive(stream.len());
    assert_eq!(passed.len(), 3);
    assert!(linked.link.pool().bytes() > slab);
    assert_eq!(bound.finish(), [0; 0]);
    folder.detach();
    linked.ended(libc::ENOTCONN);
}

/// A config that binds nothing passes no bell: the extension reads the
/// config, with room for descriptors, and the end of the stream behind it,
/// and no descriptor comes.
#[test]
fn a_bind_that_fails_passes_no_bell() {
    let linked = Linked::new(QUICK);
    let folder = Folder::new(&linked.link);
    let mut bound = Bound::new(&folder);
    let refused = config(&LINK, CHANNEL, libc::EACCES);
    bound.tls.give(&stream(&refused));
    bound.download_ends();
    let (bytes, passed) = bound.receive(CONFIG);
    assert!(bytes == refused && passed.is_empty());
    assert_eq!(folder.state(), (FAILED, libc::EACCES as u32));
    assert_eq!(bound.finish(), [0; 0]);
    folder.detach();
    // No channel was ever opened: the link is as it was adopted.
    linked.retire();
}

/// The bell the relay passes the extension ends each sleep of the link,
/// and the folder's channel reads it each time: the bind registered the
/// Agent's end on the link's queue under the channel's number. The link
/// sleeps until something wakes it, and each datagram the extension sends
/// on its end, the first, which confirms the bell, and every later one,
/// ends a sleep with a turn. The bell holds only so many datagrams: more
/// rounds than that all send, so the channel read every one of them.
#[test]
fn a_bound_folders_bell_ends_each_sleep_of_its_link_and_is_read() {
    use rustix::net::{SendFlags, send};
    use std::os::unix::net::UnixDatagram;
    // What a bell holds unread: the datagrams a socket pair like it takes.
    let (full, _end) = UnixDatagram::pair().unwrap();
    full.set_nonblocking(true).unwrap();
    let holds = (0..).take_while(|_| full.send(&[0]).is_ok()).count();
    assert!((1..1000).contains(&holds), "{holds}");

    let linked = Linked::new(ASLEEP);
    let folder = Folder::new(&linked.link);
    let mut bound = Bound::new(&folder);
    let config = config(&LINK, CHANNEL, 0);
    let stream = stream(&config);
    bound.tls.give(&stream);
    let (bytes, mut passed) = bound.receive(stream.len());
    assert!(bytes == stream && passed.len() == 3);
    let (_, bell) = passed.pop().unwrap();
    let link = &linked.link;
    for round in 0..holds + 2 {
        until("the link at rest", || link.rests());
        let turns = link.turns();
        assert_eq!(
            send(&bell, &[0], SendFlags::DONTWAIT),
            Ok(1),
            "round {round}"
        );
        until("the bell's turn", || link.turns() > turns);
    }
    assert_eq!(bound.finish(), [0; 0]);
    folder.detach();
    linked.ended(libc::ENOTCONN);
}

/// RotorFSLinkStartAdvice refuses null/empty arguments, unbound attachments,
/// write lanes, spawn failures and detached attachments; detaching a bound
/// read attachment marks the worker stopped, clears advice_enable, and lets a
/// blocked worker holding Weak<Region> release the detached region immediately.
#[test]
fn kernel_advice_start_refuses_unbound_writer_and_detached_and_detach_clears_enable() {
    use std::cell::{Cell, RefCell};
    use std::sync::Weak;

    thread_local! {
        static STARTS: Cell<usize> = const { Cell::new(0) };
        static ALLOW_START: Cell<bool> = const { Cell::new(true) };
        static CAPTURED_REGION: RefCell<Option<Weak<Region>>> = const { RefCell::new(None) };
    }

    fn fake_starter(
        region: Weak<Region>,
        _path: &std::ffi::CStr,
        _source: &std::ffi::CStr,
        _stopped: Arc<std::sync::atomic::AtomicBool>,
        _read_ahead: Option<crate::kernel_advice::AdviceEnabled>,
    ) -> bool {
        STARTS.with(|n| n.set(n.get() + 1));
        if !ALLOW_START.with(Cell::get) {
            return false;
        }
        CAPTURED_REGION.with(|slot| *slot.borrow_mut() = Some(region));
        true
    }

    STARTS.with(|n| n.set(0));
    ALLOW_START.with(|a| a.set(true));
    CAPTURED_REGION.with(|slot| *slot.borrow_mut() = None);
    let _guard = AdviceStarterGuard::install(fake_starter);

    let path = CString::new("/Volumes/nonexistent-rotorfs-test").unwrap();
    let source = CString::new("rotorfs://test-session").unwrap();
    let empty = CString::new("").unwrap();

    // SAFETY: null pointers are ignored.
    unsafe {
        assert!(!RotorFSLinkStartAdvice(
            ptr::null(),
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert_eq!(STARTS.with(Cell::get), 0);

    // A write-lane attachment refuses start even once bound through its relay.
    {
        let linked = Linked::new(QUICK);
        let writer = Folder::writer(&linked.link);
        let mut writer_bound = Bound::new(&writer);
        let writer_config = config(&LINK, CHANNEL, 0);
        let writer_stream = stream(&writer_config);
        writer_bound.tls.give(&writer_stream);
        let (bytes, passed) = writer_bound.receive(writer_stream.len());
        assert!(bytes == writer_stream && passed.len() == 1);
        // SAFETY: live bound write-lane attachment and NUL-terminated C strings.
        unsafe {
            assert!(!RotorFSLinkStartAdvice(
                writer.pointer,
                path.as_ptr(),
                source.as_ptr(),
                None
            ));
        }
        assert!(writer.attachment.advice_stop().is_none());
        assert_eq!(STARTS.with(Cell::get), 0);
        assert_eq!(writer_bound.finish(), [0; 0]);
        writer.detach();
        linked.ended(libc::ENOTCONN);
    }

    // Unbound read attachment refuses; spawn failure rolls back state.advice;
    // bound read attachment starts once; detach marks stop, clears enable,
    // releases the region mapping despite a retained Weak<Region>, and refuses
    // subsequent starts.
    let linked = Linked::new(QUICK);
    let folder = Folder::new(&linked.link);
    // SAFETY: live attachment and NUL-terminated C strings.
    unsafe {
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            ptr::null(),
            source.as_ptr(),
            None
        ));
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            ptr::null(),
            None
        ));
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            empty.as_ptr(),
            source.as_ptr(),
            None
        ));
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            empty.as_ptr(),
            None
        ));
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert!(folder.attachment.advice_stop().is_none());
    assert_eq!(STARTS.with(Cell::get), 0);

    assert_eq!(folder.bind(&config(&LINK, CHANNEL, 0)), 0);

    // If spawning the worker fails, RotorFSLinkStartAdvice returns false and
    // clears state.advice so a subsequent attempt can still succeed.
    ALLOW_START.with(|a| a.set(false));
    // SAFETY: live bound read attachment and NUL-terminated C strings.
    unsafe {
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert_eq!(STARTS.with(Cell::get), 1);
    assert!(folder.attachment.advice_stop().is_none());

    ALLOW_START.with(|a| a.set(true));
    // SAFETY: live bound read attachment and NUL-terminated C strings.
    unsafe {
        assert!(RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert_eq!(STARTS.with(Cell::get), 2);
    let stop = folder
        .attachment
        .advice_stop()
        .expect("bound read attachment starts advice worker");
    let weak_region = CAPTURED_REGION
        .with(|slot| slot.borrow_mut().take())
        .expect("starter captured Weak<Region>");
    assert!(weak_region.upgrade().is_some());

    // A second start on the same attachment is refused without invoking starter.
    // SAFETY: live bound read attachment and NUL-terminated C strings.
    unsafe {
        assert!(!RotorFSLinkStartAdvice(
            folder.pointer,
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert_eq!(STARTS.with(Cell::get), 2);
    assert!(Arc::ptr_eq(
        &stop,
        &folder.attachment.advice_stop().unwrap()
    ));

    // Deterministic check: no real background worker races on advice_enable.
    folder.extension.advice_enable(true);
    assert!(folder.extension.advice_enabled());
    folder.detach();
    assert!(stop.load(Ordering::Acquire));
    assert!(folder.attachment.advice_stop().is_none());
    assert!(!folder.extension.advice_enabled());

    // After detach, start is refused and leaves advice disabled.
    // SAFETY: Arc retains the attachment even after host detach.
    unsafe {
        assert!(!RotorFSLinkStartAdvice(
            Arc::as_ptr(&folder.attachment),
            path.as_ptr(),
            source.as_ptr(),
            None
        ));
    }
    assert_eq!(STARTS.with(Cell::get), 2);
    assert!(folder.attachment.advice_stop().is_none());
    assert!(!folder.extension.advice_enabled());

    // Dropping the detached folder releases the Agent's Region mapping even
    // while a simulated blocked worker still holds its Weak<Region>.
    drop(folder);
    assert!(weak_region.upgrade().is_none());
    linked.ended(libc::ENOTCONN);
}
