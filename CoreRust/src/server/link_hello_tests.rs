//! A link the client's Agent makes itself, end to end: two Macs, each with a
//! registry of links of its own, joined by the made-up Thunderbolt device of
//! ibv::fake (`Wire::pair`) and by made-up TLS channels.
//!
//! The client's end is the real one (link_client.rs): `ensure` runs the link
//! hello, the route exchange and the proof over a TLS channel, and adopts
//! its queue pair. The server's end is the real one too: each link hello's
//! connection runs `connection::serve` on a thread of its own, from the
//! hello on, as an admission worker hands it over, and creates its queue
//! pair through its server's effects table, which here hands out the
//! server's end of the wire.
//!
//! A folder then attaches as it does in the product: its extension's hello,
//! with Attach and the link's ID, reaches a share's server on a TLS channel
//! of its own (link_wire_tests.rs, `Attached`), the server opens the
//! session's channel and answers its config, and the Agent binds the
//! folder's attachment to the channel that config names. The test plays the
//! extension on a second mapping of the folder's region: it opens requests
//! in the region's seats, the Agent's channel runs them over the link, the
//! server's session serves them from a real file, and the test reads the
//! file's bytes out of the region's slots.
//!
//! No test depends on how long a thread takes. The raw clock of each thread
//! that runs a link hello stands still, so no step of one reaches its
//! deadline, and a made-up TLS channel ends a wait when its other end closes
//! it, or once no byte has moved on it for LIMIT, a hang guard. A gate that
//! holds a hello back waits as its channel does. A registry whose time
//! matters reads a clock only its test moves. A folder's channel times the
//! writes the test's extension feeds on the slowed clock (link_client.rs,
//! clock_hooks.rs), on which its stall is a hang guard. A test waits for
//! what another thread does by looking again, and fails after `until`'s
//! deadline.
use super::*;
use crate::{
    channel::{ChannelIo, ChannelTable},
    link_client::{self, Attachment, Host, Peer},
    links::Origin,
    region::{self, Descriptor, Region, Word},
};
use std::{
    ffi::CString,
    sync::atomic::{AtomicI32, AtomicU32, AtomicU64, Ordering},
};

const HELLO: usize = size_of::<protocol::TLShareHelloWire>();
const CONFIG: usize = size_of::<protocol::TLShareConfigWire>();
const EXTENT: usize = size_of::<protocol::TLShareWriteExtentWire>();
/// The lower and the higher of a route's two GIDs: the model's client's and
/// its server's (`route`).
const LOW: [u8; 16] = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const HIGH: [u8; 16] = [2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
/// The fingerprint of the server's certificate as the client's host pins
/// it, in mixed case, and as the server's TLS layer presents it.
const PINNED: &[u8; 64] = b"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef";
const PRESENTED: &[u8; 64] = b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
/// The fingerprint of the client's certificate, which the server trusts.
const TRUSTED: u8 = b'a';
/// Every object of a made-up device that an owner's retirement destroys.
const ALL: u32 = fake::QUEUE_PAIR | fake::SEND_QUEUE | fake::RECEIVE_QUEUE;
/// The slots of each end's slab: both ends of a link have a link's.
const LINK_SLOTS: usize = links::SLOTS;
const OPEN: u32 = region::TLRegionOperationOpen;
const FEED: u32 = region::TLRegionOperationFeed;
const DONE: u32 = region::TLRegionSeatDone as u32;
const RESPONDED: u32 = region::TLRegionSeatResponse as u32;
const PENDING: u32 = region::TLRegionStatePending;
const ATTACHED: u32 = region::TLRegionStateAttached;
const LOST: u32 = region::TLRegionStateLost;
const FAILED: u32 = region::TLRegionStateFailed;
const DETACHED: u32 = region::TLRegionStateDetached;
const BATCH: u32 = protocol::TLShareCellOperationBatch;
const READ: u32 = protocol::TLShareCellOperationRead;
const WRITE: u32 = protocol::TLShareCellOperationWrite;
/// The seat of a region that serves a write.
const WRITE_SEAT: usize = 2;
/// The cells an extension may have fed that its Agent has not taken, and
/// the slots the scripted extension prepares a write's cells in, in turn.
const FED: u64 = region::TLRegionSeatFeed as u64;
const RING: u64 = 2 * FED;
/// How long a made-up TLS channel waits, in real time, with no byte moving
/// on it, written or read by either end: only a guard against a hang. A
/// test may hold a hello back at its gate, or a call at one of its steps,
/// across several of its own waits, each under `until`'s guard: this one
/// is longer, so a test that stalls names what it waited for first.
const LIMIT: Duration = Duration::from_secs(120);

/// How often the client's host saw a link hello's channel cancelled and
/// released.
#[derive(Default)]
struct Calls {
    cancels: AtomicUsize,
    releases: AtomicUsize,
}
/// The client's end of a link hello's TLS channel: it writes what the
/// connection's server reads, and reads what that server wrote, in order.
struct Tls {
    shared: Arc<Shared>,
    /// The bytes of the server's replies the client has read.
    taken: AtomicUsize,
    presents: [u8; 64],
    calls: Arc<Calls>,
}
impl Tls {
    /// # Safety
    /// `channel` is a channel `Port::connect` made and nothing released.
    unsafe fn of<'a>(channel: *mut c_void) -> &'a Self {
        // SAFETY: the caller's live channel.
        unsafe { &*channel.cast::<Self>() }
    }
    /// Copies what the server wrote and the client has not read into `out`,
    /// at most `count` bytes: how many, or the errno of a channel that
    /// closed with nothing left or on which nothing moved for LIMIT.
    fn read(&self, out: *mut u8, count: usize) -> Result<usize, c_int> {
        let mut world = self.shared.world();
        let taken = self.taken.load(Relaxed);
        let written = world.replies.iter().flatten();
        let rest: Vec<u8> = written.skip(taken).take(count.max(1)).copied().collect();
        if rest.is_empty() {
            return if world.closed {
                Err(libc::ECONNRESET)
            } else if world.moved.elapsed() > LIMIT {
                Err(libc::ETIMEDOUT)
            } else {
                Ok(0)
            };
        }
        if count == 0 {
            return Ok(0);
        }
        // SAFETY: the caller lends `count` writable bytes.
        unsafe { ptr::copy_nonoverlapping(rest.as_ptr(), out, rest.len()) };
        self.taken.store(taken + rest.len(), Relaxed);
        world.moved = Instant::now();
        Ok(rest.len())
    }
}
unsafe extern "C" fn tls_take(channel: *mut c_void, out: *mut u8, count: usize, _: c_int) -> isize {
    // SAFETY: the host's retained channel.
    match unsafe { Tls::of(channel) }.read(out, count) {
        Ok(0) => {
            thread::sleep(NAP);
            0
        }
        Ok(read) => read as isize,
        Err(code) => -(code as isize),
    }
}
unsafe extern "C" fn tls_give(
    channel: *mut c_void,
    bytes: *const u8,
    count: usize,
    _: c_int,
) -> c_int {
    // SAFETY: the host's retained channel, and the bytes its caller lends.
    let (tls, bytes) = unsafe { (Tls::of(channel), slice::from_raw_parts(bytes, count)) };
    let mut world = tls.shared.world();
    if world.closed {
        return libc::EPIPE;
    }
    world.tls.extend(bytes);
    world.moved = Instant::now();
    0
}
unsafe extern "C" fn tls_finish(_: *mut c_void, _: c_int) -> c_int {
    0
}
unsafe extern "C" fn tls_readable(channel: *mut c_void, _: c_int) -> c_int {
    // SAFETY: the host's retained channel.
    match unsafe { Tls::of(channel) }.read(ptr::null_mut(), 0) {
        Err(code) => -code,
        Ok(_) => 0,
    }
}
unsafe extern "C" fn tls_closed(channel: *mut c_void) -> c_int {
    // SAFETY: the host's retained channel.
    c_int::from(unsafe { Tls::of(channel) }.shared.world().closed)
}
unsafe extern "C" fn tls_cancel(channel: *mut c_void) {
    // SAFETY: the host's retained channel.
    let tls = unsafe { Tls::of(channel) };
    tls.calls.cancels.fetch_add(1, Relaxed);
    tls.shared.world().closed = true;
}
unsafe extern "C" fn tls_retain(_: *mut c_void) -> *mut c_void {
    unreachable!("a link hello keeps the one retain its host handed it")
}
unsafe extern "C" fn tls_release(channel: *mut c_void) {
    // SAFETY: the channel `Port::connect` boxed, released once.
    let tls = unsafe { Box::from_raw(channel.cast::<Tls>()) };
    tls.calls.releases.fetch_add(1, Relaxed);
}
unsafe extern "C" fn tls_class(_: *mut c_void) -> *const c_char {
    c"thunderbolt".as_ptr()
}
unsafe extern "C" fn tls_fingerprint(channel: *mut c_void, out: *mut c_char) -> c_int {
    // SAFETY: the host's retained channel and a 65-byte output.
    unsafe {
        let tls = Tls::of(channel);
        ptr::copy_nonoverlapping(tls.presents.as_ptr(), out.cast::<u8>(), 64);
        out.add(64).write(0);
    }
    0
}
unsafe extern "C" fn tls_certificate(_: *mut c_void, _: *mut u8, _: *mut usize) -> c_int {
    libc::ENOTSUP
}
unsafe extern "C" fn tls_interface(_: *mut c_void, _: *mut c_char) -> c_int {
    libc::ENOTSUP
}
static TLS: ChannelTable = ChannelTable {
    read: Some(tls_take),
    write: Some(tls_give),
    finish: Some(tls_finish),
    wait_readable: Some(tls_readable),
    peer_closed: Some(tls_closed),
    cancel: Some(tls_cancel),
    retain: Some(tls_retain),
    release: Some(tls_release),
    link_class: Some(tls_class),
    peer_fingerprint: Some(tls_fingerprint),
    peer_certificate: Some(tls_certificate),
    arrival_interface: Some(tls_interface),
};

// The effects of a server that takes link hellos (`linking`): what its
// connection reads from TLS, the queue pair it creates, and the IDs it
// draws.
/// Fills `out` with what the client wrote, in order, once it wrote that
/// much.
unsafe extern "C" fn take(channel: *mut c_void, out: *mut u8, count: usize, _: f64) -> c_int {
    // SAFETY: the connection's channel.
    let shared = unsafe { shared(channel) };
    loop {
        {
            let mut world = shared.world();
            if world.tls.len() >= count {
                let bytes: Vec<u8> = world.tls.drain(..count).collect();
                world.moved = Instant::now();
                // SAFETY: the connection lends `count` writable bytes.
                unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, count) };
                drop(world);
                // The one proof record a server reads from TLS is the
                // client's confirmation, the last step of its proof.
                if count == size_of::<protocol::TLShareRDMAProofWire>()
                    && let Some((server, r)) = REVOKED.take()
                {
                    server.lock().resolve_mut(r).unwrap().authorized = false;
                }
                return 0;
            }
            if world.closed {
                return libc::ECONNRESET;
            }
            if world.moved.elapsed() > LIMIT {
                return libc::ETIMEDOUT;
            }
        }
        thread::sleep(NAP);
    }
}
thread_local! {
    /// The queue pair the connection this thread runs creates, once.
    static QUEUE_PAIR: RefCell<Option<endpoint::Setup>> = const { RefCell::new(None) };
    /// Where the connection this thread runs notes the queue pair it
    /// creates.
    static YARD: RefCell<Option<Arc<Yard>>> = const { RefCell::new(None) };
    /// The connection this thread runs loses its admission once it has
    /// read the client's last proof record: the entry to revoke.
    static REVOKED: RefCell<Option<(Arc<Server>, Reference)>> = const { RefCell::new(None) };
}
/// A connection's queue pair on the route of `gid`: the one its test gave
/// its thread, which must be a link's and on that route.
fn create(gid: &[u8; 16], proof: bool) -> endpoint::Setup {
    let given = QUEUE_PAIR.take();
    match given {
        Some(setup) if !proof && setup.peer[20..36] == *gid => {
            if let Some(yard) = YARD.take() {
                yard.created(&setup);
            }
            setup
        }
        _ => endpoint::Setup {
            error: libc::ENODEV,
            stage: 3,
            ..endpoint::Setup::default()
        },
    }
}
/// Each ID a server draws differs from every other one the process draws,
/// and none is zero: a nonzero byte and a count, low byte first, repeated
/// for the output's length. The count is the process's, and every test
/// moves it, so it must never come round again.
unsafe extern "C" fn draw(out: *mut u8, length: usize) {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let mut pattern = [0xa5; 9];
    pattern[1..].copy_from_slice(&NEXT.fetch_add(1, Relaxed).to_le_bytes());
    // SAFETY: the server's exclusive output range.
    let out = unsafe { std::slice::from_raw_parts_mut(out, length) };
    for (byte, value) in out.iter_mut().zip(pattern.iter().cycle()) {
        *byte = *value;
    }
}
/// A share's server that takes link hellos and attaching sessions, and
/// whose one authorized peer presents the certificate `fingerprint`.
fn linking(fingerprint: u8) -> (Arc<Server>, Reference) {
    let (mut server, r) = wired(fingerprint);
    let io = &mut Arc::get_mut(&mut server).unwrap().io;
    io.read = take;
    io.check = closed;
    io.endpoint = create;
    io.random = draw;
    (server, r)
}

/// Hands a value to the one thread that takes it.
struct Handed<T>(T);
// SAFETY: a queue pair's resources move whole to the thread that creates
// its connection's queue pair, and no other thread uses them.
unsafe impl<T> Send for Handed<T> {}

/// The queue pairs one Mac's Agent created, on any cable: how many, and
/// the most that were alive at one moment. A cable's devices outlive what
/// their test asks of this.
#[derive(Default)]
struct Yard {
    devices: Mutex<Vec<Handed<*const Device>>>,
    peak: AtomicUsize,
}
impl Yard {
    /// Whether the queue pair of `device` is alive.
    fn alive_at(device: &Handed<*const Device>) -> bool {
        // SAFETY: a device of a cable its test still holds.
        unsafe { &*device.0 }.destroyed() & fake::QUEUE_PAIR == 0
    }
    /// Notes the queue pair `setup` holds, at the moment of its creation:
    /// the most alive at once is reached at a creation.
    fn created(&self, setup: &endpoint::Setup) {
        assert!(!setup.created.owner.is_null(), "a queue pair");
        // SAFETY: the queue pair of a cable's live device, which points
        // back at it.
        let device = unsafe { (*setup.created.view.qp).qp_context };
        let mut devices = self.devices.lock().unwrap();
        devices.push(Handed(device.cast::<Device>().cast_const()));
        let alive = devices
            .iter()
            .filter(|device| Self::alive_at(device))
            .count();
        self.peak.fetch_max(alive, Relaxed);
    }
    /// The queue pairs created so far, and the most alive at once.
    fn counts(&self) -> (usize, usize) {
        (self.devices.lock().unwrap().len(), self.peak.load(Relaxed))
    }
    /// The queue pairs alive now.
    fn alive(&self) -> usize {
        let devices = self.devices.lock().unwrap();
        devices
            .iter()
            .filter(|device| Self::alive_at(device))
            .count()
    }
}

/// One cable between the two Macs: a wire, and the device at each end,
/// which outlives the thread of the link on it.
struct Cable {
    wire: Arc<Wire>,
    devices: Option<[Box<Device>; 2]>,
}
impl Cable {
    fn new() -> Self {
        let (wire, devices) = Wire::pair(KEY, ENTRIES);
        Self {
            wire,
            devices: Some(devices),
        }
    }
    /// The queue pair of `end` as its creation hands it out, on the route
    /// of `gid`: an owner of the device's objects and of a slab of a link's
    /// slots, and its local peer record.
    fn queue_pair(&mut self, end: usize, gid: &[u8; 16]) -> endpoint::Setup {
        let device = &mut self.devices.as_mut().unwrap()[end];
        let mut peer = [0; size_of::<protocol::TLRangePeerWire>()];
        peer[0..4].copy_from_slice(&(protocol::TLRangePeerMagic as u32).to_be_bytes());
        peer[4..8].copy_from_slice(&(protocol::TLRangeProtocolVersion as u32).to_be_bytes());
        peer[8..10].copy_from_slice(&(0x1234 + end as u16).to_be_bytes());
        peer[10..12].copy_from_slice(&1u16.to_be_bytes());
        peer[16..20].copy_from_slice(&(0x200 + end as u32).to_be_bytes());
        peer[20..36].copy_from_slice(gid);
        endpoint::Setup {
            created: device.created(LINK_SLOTS * SLOT),
            peer,
            ..endpoint::Setup::default()
        }
    }
    /// The objects of `end`'s device that were destroyed.
    fn destroyed(&self, end: usize) -> u32 {
        self.devices.as_ref().unwrap()[end].destroyed()
    }
    /// The queue pair of `end` is destroyed, and nothing of it is on the
    /// wire.
    fn gone(&self, end: usize) {
        assert_eq!(self.destroyed(end), ALL);
        assert_eq!(self.wire.posted(end), (0, 0));
    }
}
/// A test that fails leaves its links' threads running: they keep their
/// devices.
impl Drop for Cable {
    fn drop(&mut self) {
        if thread::panicking() {
            std::mem::forget(self.devices.take());
        }
    }
}

/// How a link hello's connection is admitted.
#[derive(Clone, Copy)]
enum Admit {
    /// On this entry of its server, as the owner admits a link hello of a
    /// peer it trusts (owner.rs, `Role::Link`).
    As(Reference),
    /// The same, and the entry's trust is revoked once the connection has
    /// proved its queue pair, before it answers.
    Revoked(Reference),
    /// By the owner, whose TLS layer saw the peer present this fingerprint
    /// (owner.rs, start): one the share does not trust is refused, as an
    /// admission worker refuses it.
    Presenting([u8; 64]),
}
/// What a test gives the connections of a port besides their queue pair:
/// where each notes the queue pair it creates, and a gate that holds each
/// hello back, as a network does, until its test lets it arrive.
#[derive(Clone, Default)]
struct Script {
    yard: Option<Arc<Yard>>,
    gate: Option<Arc<AtomicBool>>,
}
/// Runs one link hello's connection on this thread: reads the hello, as an
/// admission worker does, and serves it in `registry`. The connection
/// creates the queue pair `setup`, if it creates one.
fn admission(
    registry: &'static links::Registry,
    server: &Arc<Server>,
    admit: Admit,
    channel: Arc<Shared>,
    setup: Option<Handed<endpoint::Setup>>,
    script: Script,
) {
    let _closing = Closing(Arc::clone(&channel));
    // The server's clock stands still (owner_tests.rs, clock), and so does
    // this thread's raw one: no wait of the proof reaches its deadline.
    let _clock = clock_hooks::arm(|| 100., None);
    QUEUE_PAIR.set(setup.map(|handed| handed.0));
    YARD.set(script.yard);
    // The hello arrives once its gate opens, and waits as its channel does:
    // until the client closes the channel, or nothing moved on it for LIMIT.
    if let Some(gate) = script.gate {
        while !gate.load(Relaxed) {
            let (closed, idle) = {
                let world = channel.world();
                (world.closed, world.moved.elapsed())
            };
            if closed {
                break;
            }
            assert!(
                idle <= LIMIT,
                "timed out waiting for the hello's arrival: nothing moved on its channel for {LIMIT:?}"
            );
            thread::sleep(NAP);
        }
    }
    let native = Channel(Arc::as_ptr(&channel).cast_mut().cast());
    let mut hello = Hello([0; HELLO]);
    // SAFETY: the connection's channel, and the hello's own bytes.
    if unsafe { take(native.0, hello.0.as_mut_ptr(), HELLO, 0.) } == 0 {
        match admit {
            Admit::As(r) => connection::serve(registry, server, Role::Link(r), native, hello),
            Admit::Revoked(r) => {
                REVOKED.set(Some((Arc::clone(server), r)));
                connection::serve(registry, server, Role::Link(r), native, hello);
                assert!(REVOKED.take().is_none(), "the proof read its confirmation");
            }
            Admit::Presenting(fingerprint) => {
                let trust = hello.trust();
                assert_eq!(server.start(native, fingerprint, hello), Err(libc::EACCES));
                connection::reject(server, native, trust);
            }
        }
    }
    HERE.set(None);
    YARD.set(None);
    assert!(
        QUEUE_PAIR.take().is_none(),
        "the connection created its queue pair"
    );
}

/// The port of a share's server, as the client's host reaches it for a link
/// hello: each connect opens a made-up TLS channel and runs the server's
/// connection on a thread of its own.
struct Port<'scope, 'env> {
    scope: &'scope thread::Scope<'scope, 'env>,
    registry: &'static links::Registry,
    server: Arc<Server>,
    admit: Admit,
    /// The queue pair the next connection creates.
    setup: Mutex<Option<Handed<endpoint::Setup>>>,
    /// The fingerprint the server's TLS layer presents to the client.
    presents: [u8; 64],
    /// What each connection is given besides its queue pair.
    script: Script,
    calls: Arc<Calls>,
    /// Each connection so far: its channel and its thread.
    dialed: Mutex<Vec<(Arc<Shared>, ScopedJoinHandle<'scope, ()>)>>,
}
impl<'scope, 'env> Port<'scope, 'env> {
    fn new(
        scope: &'scope thread::Scope<'scope, 'env>,
        registry: &'static links::Registry,
        server: &Arc<Server>,
        admit: Admit,
        setup: Option<endpoint::Setup>,
    ) -> Self {
        Self {
            scope,
            registry,
            server: Arc::clone(server),
            admit,
            setup: Mutex::new(setup.map(Handed)),
            presents: *PRESENTED,
            script: Script::default(),
            calls: Arc::default(),
            dialed: Mutex::new(Vec::new()),
        }
    }
    /// What the host's connect does: the client's end of a new channel.
    fn connect(&self) -> Result<*mut c_void, c_int> {
        let shared = Shared::new(1000.);
        let setup = self.setup.lock().unwrap().take();
        let (registry, admit) = (self.registry, self.admit);
        let (server, channel) = (Arc::clone(&self.server), Arc::clone(&shared));
        let script = self.script.clone();
        let thread = self
            .scope
            .spawn(move || admission(registry, &server, admit, channel, setup, script));
        let mut dialed = self.dialed.lock().unwrap();
        dialed.push((Arc::clone(&shared), thread));
        let tls = Box::new(Tls {
            shared,
            taken: AtomicUsize::new(0),
            presents: self.presents,
            calls: Arc::clone(&self.calls),
        });
        Ok(Box::into_raw(tls).cast())
    }
    /// How many channels the host opened.
    fn connects(&self) -> usize {
        self.dialed.lock().unwrap().len()
    }
    /// How many of the port's channels their client has released.
    fn released(&self) -> usize {
        self.calls.releases.load(Relaxed)
    }
    /// Whether the client of the port's first channel has sent its hello,
    /// which the connection has not read.
    fn hello_sent(&self) -> bool {
        let dialed = self.dialed.lock().unwrap();
        dialed
            .first()
            .is_some_and(|(shared, _)| shared.world().tls.len() >= HELLO)
    }
    /// Waits for every connection's thread: what each server wrote on its
    /// channel, and how often it finished it. The client cancelled and
    /// released every channel.
    fn join(&self) -> Vec<(Vec<Vec<u8>>, usize)> {
        let dialed = std::mem::take(&mut *self.dialed.lock().unwrap());
        let count = dialed.len();
        let served = dialed.into_iter().map(|(shared, thread)| {
            thread.join().unwrap();
            let world = shared.world();
            (world.replies.clone(), world.finishes)
        });
        let served = served.collect();
        let calls = &self.calls;
        assert_eq!(
            (calls.cancels.load(Relaxed), calls.releases.load(Relaxed)),
            (count, count)
        );
        served
    }
}

/// Two Macs on one route, as one mounts the other's shares: the client's
/// Agent, whose links are in one registry, and the Mac whose shares it
/// mounts, whose links are in another. `gids` are the client's and the
/// server's.
struct Macs {
    client: &'static links::Registry,
    server: &'static links::Registry,
    gids: [[u8; 16]; 2],
    /// The fingerprint of the server's certificate as the client's host
    /// pins it.
    pinned: [u8; 64],
    /// The fingerprint of the client's certificate, which the server's
    /// shares trust, is all this.
    trusted: u8,
}
impl Macs {
    fn new(timing: links::Timing, gids: [[u8; 16]; 2]) -> Self {
        Self {
            client: registry(timing),
            server: registry(timing),
            gids,
            pinned: *PINNED,
            trusted: TRUSTED,
        }
    }
    /// The key each end keeps the link under: the client's as the call
    /// that makes a link builds it, and the server's as a share's server
    /// builds it from the client's hello.
    fn key(&self, end: usize) -> links::Key {
        if end == CLIENT {
            link_client::key(&self.pinned, &self.gids[CLIENT], &self.gids[SERVER]).unwrap()
        } else {
            links::Key {
                fingerprint: [self.trusted; 64],
                local: self.gids[SERVER],
                remote: self.gids[CLIENT],
            }
        }
    }
    /// The link each end has up, if it has one.
    fn up(&self, end: usize) -> Option<Arc<links::Handle>> {
        let registry = if end == CLIENT {
            self.client
        } else {
            self.server
        };
        registry.up(&self.key(end))
    }
    /// The first channel number the server's end draws on a link.
    fn first(&self) -> u32 {
        links::first_channel(&self.gids[SERVER], &self.gids[CLIENT])
    }
    /// The Agent's `ensure` for a folder of `server`'s share, whose host
    /// opens its channels with `connect`. A link that is made takes the
    /// queue pair `setup`, the client's end of a cable.
    fn ensure_with(
        &self,
        connect: &dyn Fn(f64) -> Result<*mut c_void, c_int>,
        server: &Server,
        setup: Option<endpoint::Setup>,
    ) -> Result<Arc<links::Handle>, c_int> {
        // This thread's raw clock stands still while it makes the link, so
        // no step of the hello reaches its deadline.
        let _clock = clock_hooks::arm(|| 500., None);
        let stop = AtomicI32::new(0);
        let peer = Peer {
            fingerprint: &self.pinned,
            device: c"rdma_en7",
            local: self.gids[CLIENT],
            remote: self.gids[SERVER],
            share: server.share,
            trust: identity().trust,
        };
        let host = Host {
            io: ChannelIo::complete(&TLS).unwrap(),
            stop: &stop,
            deadline: f64::INFINITY,
            connect,
        };
        link_client::ensure(self.client, &peer, &host, |device, gid| {
            assert_eq!(device, c"rdma_en7");
            assert_eq!(gid, &self.gids[CLIENT]);
            setup.expect("a queue pair for the link that is made")
        })
    }
    /// The same, through `port`.
    fn ensure(
        &self,
        port: &Port<'_, '_>,
        setup: Option<endpoint::Setup>,
    ) -> Result<Arc<links::Handle>, c_int> {
        self.ensure_with(&|_| port.connect(), &port.server, setup)
    }
    /// Makes the link over `cable` with a link hello to `server`, whose
    /// entry `r` the client's certificate is trusted on: the client's end
    /// and the server's.
    fn link<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        cable: &mut Cable,
        (server, r): &(Arc<Server>, Reference),
    ) -> (Arc<links::Handle>, Arc<links::Handle>) {
        let served = cable.queue_pair(SERVER, &self.gids[SERVER]);
        let port = Port::new(scope, self.server, server, Admit::As(*r), Some(served));
        let made = cable.queue_pair(CLIENT, &self.gids[CLIENT]);
        let link = self.ensure(&port, Some(made)).unwrap();
        port.join();
        (link, self.up(SERVER).expect("the server's end"))
    }
    /// The hello of a folder's extension that attaches to the link `link`
    /// over the Macs' route, for a session of `server`.
    fn attaching(&self, server: &Server, link: [u8; 16]) -> Hello {
        let mut hello = attaching(server, link);
        hello.0[96..112].copy_from_slice(&self.gids[CLIENT]);
        hello.0[112..128].copy_from_slice(&self.gids[SERVER]);
        assert!(hello.valid(&server.share));
        hello
    }
    /// Runs the connection of a folder's attaching hello to `server`, whose
    /// share's file is `file`, and binds `folder` to the channel its config
    /// names, as the Agent does when it sees the config pass: the session,
    /// once it is accepted.
    fn attach<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        server: &(Arc<Server>, Reference),
        folder: &Folder,
        name: &str,
        file: &[u8],
    ) -> Attached<'scope> {
        let id = *folder.link.id();
        let server = (Arc::clone(&server.0), server.1);
        let attached = Attached::on(scope, self.server, server, name, file, |server| {
            self.attaching(server, id)
        });
        let (status, channel, link) = attached.config();
        assert_eq!((status, link), (0, id));
        assert_eq!(folder.bind(&attached), Ok(()));
        assert_eq!(folder.state(), (ATTACHED, 0));
        assert_eq!(folder.extension.channel(), channel);
        attached.accepted();
        attached
    }
}
/// The link's thread has ended, its queue pair is destroyed, and every slot
/// is back in its pool: `end` of `cable`.
fn ended(link: &links::Handle, cable: &Cable, end: usize) {
    link.join();
    cable.gone(end);
    // Every slot, with those of the extents its folders brought.
    let pool = link.pool();
    assert!(pool.bytes() >= LINK_SLOTS * SLOT);
    assert_eq!(pool.free(), pool.bytes() / SLOT);
}
/// A config that names `channel` of the link `link`, as a server answers an
/// attaching hello.
fn naming(link: &[u8; 16], channel: u32) -> [u8; CONFIG] {
    let mut config = [0; CONFIG];
    for (at, value) in [
        (0, protocol::TLShareConfigMagic as u32),
        (4, protocol::TLShareProtocolVersion as u32),
        (16, CELL as u32),
        (20, RECEIVES as u32),
        (116, protocol::TLShareTransportRDMA),
        (120, channel),
    ] {
        config[at..at + 4].copy_from_slice(&value.to_be_bytes());
    }
    config[36..52].copy_from_slice(link);
    config
}
/// A handle of the file of `attached`'s share, in its session, with these
/// open modes.
fn opened(attached: &Attached<'_>, modes: c_int) -> u64 {
    let fs = {
        let state = attached.server.lock();
        let entry = state.resolve(attached.r).unwrap();
        entry.session.filesystem.clone().unwrap()
    };
    let name = attached.path.file_name().unwrap().as_encoded_bytes();
    fs.open_handle(name, modes as u32).unwrap().0
}
/// A read handle of the share's file.
fn reader(attached: &Attached<'_>) -> u64 {
    opened(attached, protocol::TLShareRequestFlagOpenRead)
}
/// A read-write handle of the share's file.
fn writer(attached: &Attached<'_>) -> u64 {
    let modes = protocol::TLShareRequestFlagOpenRead | protocol::TLShareRequestFlagOpenWrite;
    opened(attached, modes)
}

/// One mounted folder: the Agent's attachment to a link, and the
/// extension's mapping of the folder's region, which the test plays.
struct Folder {
    attachment: Option<Attachment>,
    extension: Region,
    name: CString,
    link: Arc<links::Handle>,
    /// The ID of the request opened last: IDs ascend.
    last: Cell<u64>,
    /// The next slot of the slab the extension gives a request.
    cursor: Cell<u16>,
}
impl Folder {
    /// A folder on `link`: the Agent creates its attachment, and the
    /// extension maps the region by the name and length its credential
    /// would carry, before it sends its hello.
    fn new(link: &Arc<links::Handle>) -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Relaxed);
        let name = CString::new(format!("/rfs-l{}-{next}", std::process::id())).unwrap();
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before the attachment makes the
        // region.
        let _ = region::unlink(&name);
        let attachment = Attachment::create(Arc::clone(link), &name).unwrap();
        assert!(Arc::ptr_eq(attachment.link(), link));
        assert_eq!(
            attachment.region_bytes(),
            region::TLRegionBytes as usize,
            "2,468 slots of 69,632 bytes behind the head"
        );
        let extension = Region::open(&name, attachment.region_bytes()).unwrap();
        assert_eq!(extension.state(), PENDING);
        Self {
            attachment: Some(attachment),
            extension,
            name,
            link: Arc::clone(link),
            last: Cell::new(100),
            cursor: Cell::new(0),
        }
    }
    /// Binds the attachment to the channel the config of `attached` names.
    fn bind(&self, attached: &Attached<'_>) -> Result<(), c_int> {
        until("the config", || !attached.shared.world().replies.is_empty());
        let config: [u8; CONFIG] = attached.shared.world().replies[0]
            .as_slice()
            .try_into()
            .unwrap();
        self.attachment
            .as_ref()
            .unwrap()
            .bind(&config, false)
            .map(drop)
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
    /// The next `count` slots of the slab, which no open request uses: the
    /// requests of a test list fewer slots together than the slab has.
    fn slots(&self, count: usize) -> Vec<u16> {
        let total = self.extension.slots() as usize;
        assert!(count <= total);
        let mut first = self.cursor.get() as usize;
        if first + count > total {
            first = 0;
        }
        self.cursor.set((first + count) as u16);
        (first..first + count).map(|slot| slot as u16).collect()
    }
    /// The cell the Agent handed over under `slot` of the slab, where it
    /// is: in a slot of the link's slab.
    fn slot(&self, slot: u16) -> &[u8] {
        let at = self.extension.handed(slot).expect("a cell handed over");
        // SAFETY: a slot of the link's live slab, read once its request is
        // done: no receive is posted in it while the folder holds it.
        unsafe { slice::from_raw_parts(self.link.pool().at(at), SLOT) }
    }
    /// Pushes a descriptor, once the ring has room, and wakes the link, as
    /// the Agent's relay does when the extension's doorbell passes.
    fn push(&self, operation: u32, seat: usize, id: u64, a: u64, b: u64) {
        let descriptor = Descriptor {
            operation,
            seat: seat as u32,
            id,
            a,
            b,
        };
        until("room in the ring", || {
            let pushed = self.extension.push(descriptor);
            self.link.wake();
            match pushed {
                Ok(()) => true,
                Err(code) => {
                    assert_eq!(code, libc::EAGAIN);
                    false
                }
            }
        });
    }
    /// Opens `request` on `seat`, with `slots` for its cells: its ID.
    fn open(&self, seat: usize, request: &cell::Request, slots: &[u16]) -> u64 {
        let id = self.last.get() + 1;
        self.last.set(id);
        let mut record = [0; region::REQUEST];
        cell::encode_request(request, &mut record);
        self.extension.put_request(seat, &record);
        self.extension.put_slots(seat, slots);
        self.push(OPEN, seat, id, slots.len() as u64, 0);
        id
    }
    /// The status and the flags of request `id` on `seat`, once it is Done.
    /// As an extension does, it reads the seat's words only once the seat
    /// serves that request.
    fn done(&self, seat: usize, id: u64) -> Option<(u32, u32)> {
        if self.extension.serving(seat) != id {
            return None;
        }
        let flags = self.extension.flags(seat);
        (flags & DONE != 0).then(|| (self.extension.status(seat), flags))
    }
    /// Waits until request `id` on `seat` is Done: its status and flags.
    fn ends(&self, seat: usize, id: u64) -> (u32, u32) {
        until("the request's end", || self.done(seat, id).is_some());
        self.done(seat, id).unwrap()
    }
    /// Opens a READ of `length` bytes of `handle` at `offset` on `seat`.
    fn reading(&self, seat: usize, handle: u64, offset: usize, length: usize) -> Asked {
        let request = cell::Request {
            operation: READ,
            handle,
            offset: offset as u64,
            length: length as u64,
            ..cell::Request::default()
        };
        let slots = self.slots(cell::cells(length as u64) as usize);
        let id = self.open(seat, &request, &slots);
        Asked {
            seat,
            id,
            request,
            slots,
        }
    }
    /// Opens a BATCH of `entries` on `seat`.
    fn batching(&self, seat: usize, entries: &[ReadBatchEntry]) -> Asked {
        let mut request = cell::Request {
            operation: BATCH,
            count: entries.len() as u32,
            ..cell::Request::default()
        };
        request.entries[..entries.len()].copy_from_slice(entries);
        let cells: u64 = entries
            .iter()
            .map(|entry| cell::cells(u64::from(entry.length)))
            .sum();
        let slots = self.slots(cells as usize);
        let id = self.open(seat, &request, &slots);
        Asked {
            seat,
            id,
            request,
            slots,
        }
    }
    /// Waits for the read `asked` to end well, and checks what the region
    /// holds for it: every cell verified and in place, each in the slot the
    /// extension listed for it, with its own header and the bytes of
    /// `file` it names.
    fn holds(&self, asked: &Asked, file: &[u8]) {
        assert_eq!(self.ends(asked.seat, asked.id), (0, DONE));
        let ready = self.extension.get(asked.seat, Word::Ready);
        assert_eq!(ready as usize, asked.slots.len());
        let request = &asked.request;
        for (sequence, &slot) in asked.slots.iter().enumerate() {
            let sequence = sequence as u64;
            let (offset, bytes) = if request.operation == BATCH {
                let (_, offset, bytes) = cell::batch_cell(request.entries(), sequence).unwrap();
                (offset, bytes)
            } else {
                cell::read_cell(request.offset, request.length, sequence).unwrap()
            };
            let cell = self.slot(slot);
            let header = cell::Header::decode(cell, crc).expect("a cell's header");
            assert_eq!(
                (header.kind, header.channel, header.request),
                (DATA, self.extension.channel(), asked.id)
            );
            assert_eq!(
                (header.sequence, header.offset, header.payload),
                (sequence, offset, bytes)
            );
            let payload = &cell[HEADER..HEADER + bytes as usize];
            assert!(
                payload == &file[offset as usize..][..bytes as usize],
                "cell {sequence} of request {} holds other bytes",
                asked.id
            );
        }
    }
    /// Writes `bytes` at `offset` of `handle`, as an extension does on the
    /// write seat: it prepares each cell's payload in a slot of the slab,
    /// feeds the cells one at a time, never more than the seat's feed
    /// holds ahead of the cells the Agent has taken, and waits for the
    /// write's end: its status and flags.
    fn write(&self, handle: u64, offset: usize, bytes: &[u8]) -> (u32, u32) {
        let extent = protocol::WriteExtent {
            offset: offset as u64,
            length: bytes.len() as u64,
        };
        let mut table = [0; EXTENT];
        protocol::encode_write_extents(&[extent], &mut table);
        let request = cell::Request {
            operation: WRITE,
            count: 1,
            handle,
            length: bytes.len() as u64,
            ..cell::Request::default()
        };
        let base = self.slots(RING as usize)[0];
        let id = self.open(WRITE_SEAT, &request, &[]);
        let total = 1 + cell::cells(request.length);
        let mut next = 0;
        until("the write's end", || {
            if self.done(WRITE_SEAT, id).is_some() {
                return true;
            }
            // The seat's words are this write's once it serves it.
            let taken = match self.extension.serving(WRITE_SEAT) == id {
                true => u64::from(self.extension.get(WRITE_SEAT, Word::Taken)),
                false => 0,
            };
            while next < total && next < taken + FED {
                let payload = match next {
                    0 => &table[..],
                    _ => {
                        let (at, length) = cell::write_cell(1, request.length, next).unwrap();
                        &bytes[at as usize..][..length as usize]
                    }
                };
                // A slot fed RING cells ago is the extension's again: the
                // Agent has taken that cell.
                let slot = base + (next % RING) as u16;
                // SAFETY: within a slot of the live slab, which the Agent
                // reads only once the cell is fed.
                unsafe {
                    let at = self.extension.slab().add(slot as usize * SLOT + HEADER);
                    ptr::copy_nonoverlapping(payload.as_ptr(), at, payload.len());
                }
                self.extension.put_feed(WRITE_SEAT, next, slot);
                self.push(FEED, WRITE_SEAT, id, next, 1);
                next += 1;
            }
            self.link.wake();
            false
        });
        assert_eq!(self.extension.get(WRITE_SEAT, Word::Pass), 0);
        self.done(WRITE_SEAT, id).unwrap()
    }
}
impl Drop for Folder {
    fn drop(&mut self) {
        // The attachment unlinks the name; a test that failed before it
        // did leaves none either.
        self.attachment = None;
        let _ = region::unlink(&self.name);
    }
}
/// A read the scripted extension opened: its seat, its ID, its request and
/// the slots it listed.
struct Asked {
    seat: usize,
    id: u64,
    request: cell::Request,
    slots: Vec<u16>,
}

/// A link hello makes a link at both ends, under one ID, which the server
/// draws: the client's end in the client's registry, as the link it made,
/// and the server's in the server's, as the link it answered. Each is the
/// link of its key in its registry. The server's config names the link's
/// cells, the RDMA transport, the ID and no channel, and its Accepted
/// follows the adoption of its end. The hello's TLS channel then ends; the
/// link stays. A second call finds the link and opens no channel.
///
/// A folder then attaches with its extension's hello, which draws the
/// server's first channel number, and the Agent binds the folder to it. A
/// stream read and batches, two at once, go end to end: the region's slots
/// hold the bytes of the share's file. When the folder goes the client's
/// link retires and its queue pair is destroyed, the session's end retires
/// the server's, and no slot, name or thread is left.
#[test]
fn a_link_hello_makes_a_link_and_a_folder_reads_through_it() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let port = Port::new(
            scope,
            macs.server,
            &share.0,
            Admit::As(share.1),
            Some(served),
        );
        assert!(macs.up(CLIENT).is_none());
        let made = cable.queue_pair(CLIENT, &LOW);
        let link = macs.ensure(&port, Some(made)).unwrap();
        // The server adopted its end before it wrote Accepted, which the
        // client read before it adopted its own.
        let served = macs.up(SERVER).expect("the server's end");
        assert_eq!(link.id(), served.id());
        assert_ne!(link.id(), &[0; 16]);
        assert_eq!(
            (link.origin(), served.origin()),
            (Origin::Made, Origin::Answered)
        );
        assert!(Arc::ptr_eq(&macs.up(CLIENT).unwrap(), &link));
        for (end, handle) in [(CLIENT, &link), (SERVER, &served)] {
            assert_eq!(handle.pool().slot_bytes(), SLOT);
            until("the link's receives", || {
                cable.wire.posted(end) == (0, RECEIVES)
            });
            assert_eq!(handle.pool().free(), LINK_SLOTS - RECEIVES);
        }
        // The connection ended at Accepted: its config, its peer record,
        // its challenge and Accepted, then the finish of a query.
        let connections = port.join();
        let [(replies, finishes)] = connections.as_slice() else {
            panic!("one link hello");
        };
        assert_eq!((replies.len(), *finishes), (4, 1));
        assert_eq!(status(&replies[0]), (0, 0, *link.id()));
        let word =
            |reply: &[u8], at: usize| u32::from_be_bytes(reply[at..at + 4].try_into().unwrap());
        assert_eq!(word(&replies[0], 116), protocol::TLShareTransportRDMA);
        assert_eq!(
            (word(&replies[0], 16), word(&replies[0], 20)),
            (CELL as u32, RECEIVES as u32)
        );
        assert!(replies[0][156..204].iter().all(|&b| b == 0));
        let accepted = &replies[3];
        assert_eq!(accepted.len(), 80);
        assert_eq!(
            word(accepted, 8) as u64,
            protocol::TLShareRDMAProofAccepted as u64
        );
        assert_ne!(accepted[16..48], [0; 32]);
        // The link is up: the next call returns it, and opens no channel
        // beyond the one joined above, and no queue pair.
        let again = macs.ensure(&port, None).unwrap();
        assert!(Arc::ptr_eq(&again, &link));
        assert_eq!(port.connects(), 0);

        // The folder's extension attaches, on the link's first channel.
        let folder = Folder::new(&link);
        assert!(folder.linked());
        let mut attached = macs.attach(scope, &share, &folder, "hello-reads", &file);
        assert_eq!(attached.config(), (0, 2, *link.id()));
        assert_eq!(macs.first(), 2);
        assert!(!folder.linked());
        let handle = reader(&attached);
        // A stream read whose last cell is short.
        let read = folder.reading(0, handle, 5, 3 * MIB + 17);
        folder.holds(&read, &file);
        // Two batches at once, one on each read seat.
        let first = folder.batching(0, &entries(handle, 4096, 5));
        let second = folder.batching(1, &entries(handle, MIB, 3));
        folder.holds(&second, &file);
        folder.holds(&first, &file);
        // A read the server refuses ends with its status, and the folder
        // goes on.
        let refused = folder.reading(0, handle + 1000, 0, 4096);
        let (status, flags) = folder.ends(refused.seat, refused.id);
        assert_eq!(status, libc::EBADF as u32);
        assert_ne!(flags & region::TLRegionSeatRefused as u32, 0);
        let read = folder.reading(1, handle, MIB, MIB);
        folder.holds(&read, &file);
        assert_eq!((link.retired(), served.retired()), (None, None));

        // The folder goes: its channel was the client's link's last.
        drop(folder);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        assert!(macs.up(CLIENT).is_none());
        ended(&link, &cable, CLIENT);
        assert_eq!(served.retired(), None);
        attached.hangup();
        attached.join();
        assert_eq!(served.retired(), Some(libc::ENOTCONN));
        ended(&served, &cable, SERVER);
    });
}

/// Two calls at once for one peer and route run one link hello: the second
/// waits for the first, and takes the link it made, with no channel and no
/// queue pair of its own.
#[test]
fn two_calls_at_once_run_one_link_hello() {
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let port = Port::new(
            scope,
            macs.server,
            &share.0,
            Admit::As(share.1),
            Some(served),
        );
        let (macs, port, server) = (&macs, &port, &share.0);
        let second = Mutex::new(None);
        // The first call is the one that makes the link: its host is asked
        // for a channel. The second starts then, and waits.
        let connect = |_: f64| {
            let waits = scope.spawn(move || {
                let unasked = |_: f64| unreachable!("one link hello");
                macs.ensure_with(&unasked, server, None)
            });
            *second.lock().unwrap() = Some(waits);
            until("the second call", || {
                macs.client.waiting(&macs.key(CLIENT)) == 1
            });
            port.connect()
        };
        let made = cable.queue_pair(CLIENT, &LOW);
        let link = macs.ensure_with(&connect, server, Some(made)).unwrap();
        let waited = second.lock().unwrap().take().unwrap().join().unwrap();
        assert!(Arc::ptr_eq(&waited.unwrap(), &link));
        assert_eq!(port.join().len(), 1);
        let served = macs.up(SERVER).unwrap();
        assert_eq!(served.id(), link.id());
        // Nothing attached: each end goes when it is told.
        link.retire(libc::ECANCELED);
        ended(&link, &cable, CLIENT);
        served.retire(libc::ECANCELED);
        ended(&served, &cable, SERVER);
    });
}

/// A write goes end to end: the extension feeds its cells through the
/// region, the Agent's channel sends them over the link, a window and
/// more, and the server's session commits them to the share's file and
/// answers the write's response.
#[test]
fn a_folder_writes_through_its_link() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let (link, served) = macs.link(scope, &mut cable, &share);
        let folder = Folder::new(&link);
        let mut attached = macs.attach(scope, &share, &folder, "hello-writes", &file);
        let handle = writer(&attached);
        // More than a window of 12 MiB, from the middle of the file's
        // first cell, with a short last cell.
        let written: Vec<u8> = (0..12 * MIB + 70_001).map(pattern).collect();
        assert_eq!(folder.write(handle, 4097, &written), (0, DONE | RESPONDED));
        // And a small one behind it, on the same seat.
        assert_eq!(
            folder.write(handle, 17, &written[..300]),
            (0, DONE | RESPONDED)
        );
        let stored = std::fs::read(&attached.path).unwrap();
        assert_eq!(stored.len(), 4097 + written.len());
        assert!(stored[4097..] == written[..]);
        assert!(stored[17..317] == written[..300]);
        assert!(stored[..17] == file[..17] && stored[317..4097] == file[317..4097]);
        // The folder reads back what it wrote.
        let read = folder.reading(0, handle, MIB, 2 * MIB);
        folder.holds(&read, &stored);
        assert_eq!((link.retired(), served.retired()), (None, None));
        drop(folder);
        ended(&link, &cable, CLIENT);
        attached.hangup();
        attached.join();
        ended(&served, &cable, SERVER);
    });
}

/// Two folders of two shares are two channels of the one link: the second
/// folder's `ensure` finds the link the first one's made, each share's
/// server draws the folder's number on the link, and the two read and
/// write at once, each its own file. One folder's end leaves the link and
/// the other folder as they are.
#[test]
fn two_folders_of_two_shares_share_one_link() {
    let (one, two) = (other(), file());
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let (first, second) = (linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let (link, served) = macs.link(scope, &mut cable, &first);
        // The second folder's share is another server: its port is not
        // asked for a link.
        let port = Port::new(scope, macs.server, &second.0, Admit::As(second.1), None);
        assert!(Arc::ptr_eq(&macs.ensure(&port, None).unwrap(), &link));
        assert_eq!(port.join().len(), 0);

        let a = Folder::new(&link);
        let b = Folder::new(&link);
        let mut session_a = macs.attach(scope, &first, &a, "hello-first", &one);
        let mut session_b = macs.attach(scope, &second, &b, "hello-second", &two);
        assert_eq!(
            (a.extension.channel(), b.extension.channel()),
            (macs.first(), macs.first() + 2)
        );
        let (read_a, read_b) = (reader(&session_a), reader(&session_b));
        let write_a = writer(&session_a);
        // Both folders with requests open at once.
        let stream = b.reading(0, read_b, 9, 6 * MIB + 5);
        let batch = a.batching(0, &entries(read_a, 70_000, 6));
        let beside = a.batching(1, &entries(read_a, 0, 2));
        a.holds(&batch, &one);
        b.holds(&stream, &two);
        a.holds(&beside, &one);
        // One folder writes while the other reads.
        let stream = b.reading(1, read_b, 3 * MIB, 8 * MIB);
        let written: Vec<u8> = (0..2 * MIB + 3).map(rewritten).collect();
        assert_eq!(a.write(write_a, MIB, &written), (0, DONE | RESPONDED));
        b.holds(&stream, &two);
        let stored = std::fs::read(&session_a.path).unwrap();
        assert!(stored[MIB..][..written.len()] == written[..]);
        // A handle is its own session's.
        let stray = b.reading(0, write_a + 1000, 0, 4096);
        assert_eq!(b.ends(stray.seat, stray.id).0, libc::EBADF as u32);

        // The first folder goes, and its session: the link and the other
        // folder stay.
        drop(a);
        session_a.hangup();
        session_a.join();
        assert_eq!((link.retired(), served.retired()), (None, None));
        for round in 0..3 {
            let read = b.reading(round % 2, read_b, round * 70_000, MIB + round);
            b.holds(&read, &two);
        }
        assert_eq!(b.state(), (ATTACHED, 0));
        drop(b);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, CLIENT);
        session_b.hangup();
        session_b.join();
        assert_eq!(served.retired(), Some(libc::ENOTCONN));
        ended(&served, &cable, SERVER);
    });
}

/// A link hello is admitted only from a certificate its share trusts, as
/// any hello is. From a certificate the share
/// does not trust it is refused by the owner, and from one whose trust was
/// revoked by the connection: each answers a config with EACCES, creates
/// no queue pair and makes no link, and the client, which creates its
/// queue pair only once its hello is answered, creates none either. A
/// channel whose TLS peer is not the pinned one is given no hello at all. Once the share trusts the certificate, the next call
/// makes the link.
#[test]
fn a_link_hello_from_an_untrusted_certificate_is_refused() {
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let share = linking(TRUSTED);
    let untrusted = Admit::Presenting([b'b'; 64]);
    let revoke = |authorized: bool| {
        let mut state = share.0.lock();
        state.resolve_mut(share.1).unwrap().authorized = authorized;
    };
    thread::scope(|scope| {
        for (case, admit) in [("untrusted", untrusted), ("revoked", Admit::As(share.1))] {
            revoke(case != "revoked");
            let port = Port::new(scope, macs.server, &share.0, admit, None);
            assert_eq!(macs.ensure(&port, None).err(), Some(libc::EACCES));
            let connections = port.join();
            let [(replies, finishes)] = connections.as_slice() else {
                panic!("{case}: one link hello");
            };
            assert_eq!((replies.len(), *finishes), (1, 1), "{case}");
            assert_eq!(status(&replies[0]), (libc::EACCES as u32, 0, [0; 16]));
            assert!(macs.up(CLIENT).is_none() && macs.up(SERVER).is_none());
            assert!(macs.client.empty() && macs.server.empty(), "{case}");
        }
        revoke(true);
        // Another certificate at the share's port: the client sends it
        // nothing, and creates no queue pair.
        let mut port = Port::new(scope, macs.server, &share.0, Admit::As(share.1), None);
        port.presents[63] = b'0';
        assert_eq!(macs.ensure(&port, None).err(), Some(libc::EACCES));
        let connections = port.join();
        assert_eq!(connections, [(Vec::new(), 0)]);
        assert!(macs.up(CLIENT).is_none() && macs.up(SERVER).is_none());

        let mut cable = Cable::new();
        let (link, served) = macs.link(scope, &mut cable, &share);
        link.retire(libc::ECANCELED);
        ended(&link, &cable, CLIENT);
        served.retire(libc::ECANCELED);
        ended(&served, &cable, SERVER);
    });
}

/// A config that does not open a channel for the folder fails the folder's
/// attachment and nothing else: the region reads failed, with the error,
/// its name is unlinked, and the link stays up for the folders on it. That
/// is a config with a status, as the ESTALE of a server that does not know
/// the link, one that is not this build's, not for the RDMA transport, not
/// on the attachment's link or with no channel, and one that names a
/// number of the client's own parity or a channel that is open. A bound
/// attachment is bound once.
#[test]
fn a_config_that_opens_no_channel_fails_its_attachment_alone() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    let stale = linking(TRUSTED);
    thread::scope(|scope| {
        let (link, served) = macs.link(scope, &mut cable, &share);
        let id = *link.id();
        let folder = Folder::new(&link);
        let mut attached = macs.attach(scope, &share, &folder, "hello-bound", &file);
        let channel = folder.extension.channel();
        assert_eq!(channel, 2);
        let handle = reader(&attached);

        // The server's own refusal: an attach that names a link it does
        // not have.
        let refused = Folder::new(&link);
        let mut unknown = id;
        unknown[0] ^= 1;
        let stale = (Arc::clone(&stale.0), stale.1);
        let mut session = Attached::on(scope, macs.server, stale, "hello-stale", &file, |server| {
            macs.attaching(server, unknown)
        });
        assert_eq!(session.config(), (libc::ESTALE as u32, 0, [0; 16]));
        assert_eq!(refused.bind(&session), Err(libc::ESTALE));
        assert_eq!(refused.state(), (FAILED, libc::ESTALE as u32));
        assert!(!refused.linked());
        // A failed attachment stays failed, whatever it is shown.
        let good = naming(&id, 4);
        let attachment = refused.attachment.as_ref().unwrap();
        assert_eq!(attachment.bind(&good, false).map(drop), Err(libc::ESTALE));
        session.join();

        type Change = fn(&mut [u8; CONFIG]);
        let cases: [(&str, c_int, Change); 9] = [
            ("another magic", libc::EPROTO, |c| c[3] ^= 1),
            ("another version", libc::EPROTO, |c| c[7] ^= 1),
            ("a status", libc::EMFILE, |c| {
                c[8..12].copy_from_slice(&(libc::EMFILE as u32).to_be_bytes());
            }),
            ("the TCP transport", libc::EPROTO, |c| {
                c[116..120].copy_from_slice(&protocol::TLShareTransportTCP.to_be_bytes());
            }),
            ("another link", libc::EPROTO, |c| c[51] ^= 0x80),
            ("no link", libc::EPROTO, |c| c[36..52].fill(0)),
            ("no channel", libc::EPROTO, |c| c[120..124].fill(0)),
            // The client's end has the lower GID: it draws the odd numbers
            // itself, and the server never drew one.
            ("a number of the client's own", libc::EINVAL, |c| c[123] = 5),
            ("a channel that is open", libc::EEXIST, |c| c[123] = 2),
        ];
        for (case, error, change) in cases {
            let failed = Folder::new(&link);
            let mut config = naming(&id, 4);
            change(&mut config);
            let attachment = failed.attachment.as_ref().unwrap();
            assert_eq!(
                attachment.bind(&config, false).map(drop),
                Err(error),
                "{case}"
            );
            assert_eq!(failed.state(), (FAILED, error as u32), "{case}");
            assert!(!failed.linked(), "{case}");
            assert_eq!(
                attachment.bind(&config, false).map(drop),
                Err(error),
                "{case}"
            );
            assert_eq!(link.retired(), None, "{case}");
        }
        // The folder that is bound is bound once, and reads on.
        let attachment = folder.attachment.as_ref().unwrap();
        assert_eq!(attachment.bind(&good, false).map(drop), Err(libc::EALREADY));
        assert_eq!(folder.state(), (ATTACHED, 0));
        let read = folder.reading(0, handle, 0, 2 * MIB);
        folder.holds(&read, &file);
        // A number the server has yet to draw is taken as the config
        // names it: the Agent does not draw the server's numbers.
        let early = Folder::new(&link);
        assert_eq!(
            early
                .attachment
                .as_ref()
                .unwrap()
                .bind(&good, false)
                .map(drop),
            Ok(())
        );
        assert_eq!(
            (early.state(), early.extension.channel()),
            ((ATTACHED, 0), 4)
        );
        drop(early);
        assert_eq!(link.retired(), None);
        let read = folder.reading(1, handle, MIB, MIB);
        folder.holds(&read, &file);

        drop(folder);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, CLIENT);
        attached.hangup();
        attached.join();
        ended(&served, &cable, SERVER);
    });
}

/// A link nobody attaches to retires at both ends once the registry's time
/// for a first channel has passed, ten seconds on each registry's clock,
/// and its queue pairs are destroyed. An attachment that was made for it
/// holds its end past that time, though it is not bound: the server's end,
/// which nothing holds, retires alone. An attachment that goes unbound says
/// so to its extension, and the link stays for the other. When that one has
/// gone too, nothing holds the link, and it retires as one nothing was
/// attached to in time. No attachment is made for it after that.
#[test]
fn a_link_nobody_attaches_to_retires_at_both_ends() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let scripted = links::Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let macs = Macs::new(scripted, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let (link, served) = macs.link(scope, &mut cable, &share);
        let mut unbound = Folder::new(&link);
        let late = Folder::new(&link);
        // Each check reads the clock, and three turns include one that
        // began after the clock moved.
        let checked = |end: &Arc<links::Handle>| {
            let target = end.turns() + 3;
            until("turn", || end.turns() >= target);
        };
        CLOCK.store(9_999, Ordering::SeqCst);
        checked(&link);
        checked(&served);
        assert_eq!((link.retired(), served.retired()), (None, None));
        assert!(macs.up(CLIENT).is_some() && macs.up(SERVER).is_some());
        CLOCK.store(10_001, Ordering::SeqCst);
        until("retirement", || served.retired().is_some());
        assert_eq!(served.retired(), Some(libc::ETIMEDOUT));
        assert!(macs.up(SERVER).is_none());
        ended(&served, &cable, SERVER);
        // The client's end is held.
        checked(&link);
        assert_eq!(link.retired(), None);
        assert!(macs.up(CLIENT).is_some());

        assert!(unbound.linked());
        assert_eq!(unbound.state(), (PENDING, 0));
        unbound.attachment = None;
        assert_eq!(unbound.state(), (DETACHED, 0));
        assert!(!unbound.linked());
        checked(&link);
        assert_eq!(link.retired(), None);

        drop(late);
        until("retirement", || link.retired().is_some());
        assert_eq!(link.retired(), Some(libc::ETIMEDOUT));
        assert!(macs.up(CLIENT).is_none());
        ended(&link, &cable, CLIENT);
        let name = CString::new(format!("/rfs-late-{}", std::process::id())).unwrap();
        // A run that was killed may leave an object under the name: it goes
        // first, so the check below sees what the refused attachment left.
        let _ = region::unlink(&name);
        let refused = Attachment::create(Arc::clone(&link), &name);
        assert_eq!(refused.err(), Some(libc::ETIMEDOUT));
        assert_eq!(
            Region::open(&name, region::TLRegionBytes as usize).err(),
            Some(libc::ENOENT)
        );
    });
}

/// A client that lost its end of a link makes the link again, with a link
/// hello to any share of the peer. The server's end of the old link is
/// still up, with the session of another share on it: it retires before
/// the new queue pair is created, that session ends as one whose lane
/// failed, and the old queue pair goes once the session let go. The new
/// link has a new ID at both ends, and a folder attaches to it and reads.
#[test]
fn a_second_link_hello_retires_the_link_its_peer_lost() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let (mut old, mut new) = (Cable::new(), Cable::new());
    let (first, second) = (linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let (lost, stale) = macs.link(scope, &mut old, &first);
        let folder = Folder::new(&lost);
        let mut session = macs.attach(scope, &first, &folder, "hello-lost", &file);
        let handle = reader(&session);
        let read = folder.reading(0, handle, 0, MIB);
        folder.holds(&read, &file);

        // The client's end goes, alone: its folder's region says so.
        lost.retire(libc::EIO);
        assert_eq!(folder.state(), (LOST, libc::EIO as u32));
        assert!(macs.up(CLIENT).is_none());
        assert_eq!(stale.retired(), None);

        // The link is made again, at the other share's port.
        let (link, served) = macs.link(scope, &mut new, &second);
        assert_eq!(stale.retired(), Some(libc::ESTALE));
        assert_eq!(link.id(), served.id());
        assert_ne!(link.id(), lost.id());
        assert!(!Arc::ptr_eq(&served, &stale));
        assert!(macs.server.find(&macs.key(SERVER), lost.id()).is_none());
        // No test closed the old session's TLS channel: its lane's end
        // ended it, and its detach let the old queue pair go.
        session.join();
        ended(&stale, &old, SERVER);
        drop(folder);
        ended(&lost, &old, CLIENT);

        let folder = Folder::new(&link);
        let mut session = macs.attach(scope, &second, &folder, "hello-again", &file);
        let handle = reader(&session);
        let read = folder.reading(0, handle, 4096, 3 * MIB);
        folder.holds(&read, &file);
        assert_eq!((link.retired(), served.retired()), (None, None));
        drop(folder);
        ended(&link, &new, CLIENT);
        session.hangup();
        session.join();
        ended(&served, &new, SERVER);
    });
}

/// The end with the lower GID draws the odd channel numbers, whichever end
/// made the link. Here the client's GID is the higher: the server draws 1
/// and 3 for the folders' sessions, the client's end opens its channels
/// under them, and it refuses a config that names an even number, which
/// only the client's own end draws.
#[test]
fn a_server_with_the_lower_gid_draws_the_odd_numbers() {
    let file = other();
    let macs = Macs::new(QUICK, [HIGH, LOW]);
    let mut cable = Cable::new();
    let (first, second) = (linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let (link, served) = macs.link(scope, &mut cable, &first);
        assert_eq!(macs.first(), 1);
        let a = Folder::new(&link);
        let b = Folder::new(&link);
        let mut session_a = macs.attach(scope, &first, &a, "hello-odd-first", &file);
        let mut session_b = macs.attach(scope, &second, &b, "hello-odd-second", &file);
        assert_eq!((a.extension.channel(), b.extension.channel()), (1, 3));
        for (folder, session) in [(&a, &session_a), (&b, &session_b)] {
            let read = folder.reading(0, reader(session), 70_000, MIB + 9);
            folder.holds(&read, &file);
        }
        let even = Folder::new(&link);
        let attachment = even.attachment.as_ref().unwrap();
        assert_eq!(
            attachment.bind(&naming(link.id(), 2), false).map(drop),
            Err(libc::EINVAL)
        );
        assert_eq!(even.state(), (FAILED, libc::EINVAL as u32));
        drop((a, b, even));
        ended(&link, &cable, CLIENT);
        for session in [&mut session_a, &mut session_b] {
            session.hangup();
            session.join();
        }
        ended(&served, &cable, SERVER);
    });
}

/// A link whose Accepted is not written has no other end: the server
/// retires the link it had just made, and destroys its queue pair. Here the
/// client's trust is revoked between the proof and the answer. The client's
/// call fails, and it destroys its queue pair too.
#[test]
fn a_link_that_is_not_accepted_is_retired_at_once() {
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::Revoked(share.1);
        let port = Port::new(scope, macs.server, &share.0, admit, Some(served));
        let made = cable.queue_pair(CLIENT, &LOW);
        // The server's TLS channel ends with no Accepted on it.
        assert_eq!(macs.ensure(&port, Some(made)).err(), Some(libc::ECONNRESET));
        let connections = port.join();
        let [(replies, finishes)] = connections.as_slice() else {
            panic!("one link hello");
        };
        // The config, the peer record and the challenge, and no finish.
        assert_eq!((replies.len(), *finishes), (3, 0));
        assert_ne!(status(&replies[0]).2, [0; 16]);
        assert!(macs.up(CLIENT).is_none() && macs.up(SERVER).is_none());
        cable.gone(CLIENT);
        // The server's link had no channel: its thread destroys the queue
        // pair by itself.
        until("the server's queue pair", || cable.destroyed(SERVER) == ALL);
        assert_eq!(cable.wire.posted(SERVER), (0, 0));
    });
}

/// An attaching hello finds the link of its peer and route whichever end
/// made it: here this process made the link itself, with a link hello of
/// its own, for the folders it mounts from that peer. The peer's session
/// opens its channel on that link, under a number this end draws, and the
/// link stays for as long as the session's channel does.
#[test]
fn an_attach_finds_a_link_its_process_made() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    let id = [9; 16];
    let made = macs.server.made(
        macs.key(SERVER),
        c"rdma_en1",
        id,
        cable.queue_pair(SERVER, &HIGH),
        Arc::new(Fence::new()),
        None,
    );
    let made = made.unwrap();
    assert!(Arc::ptr_eq(&macs.up(SERVER).unwrap(), &made));
    thread::scope(|scope| {
        let mut session = Attached::on(scope, macs.server, share, "hello-made", &file, |server| {
            macs.attaching(server, id)
        });
        assert_eq!(session.config(), (0, macs.first(), id));
        session.accepted();
        assert_eq!(made.retired(), None);
        session.hangup();
        session.join();
    });
    assert_eq!(made.retired(), Some(libc::ENOTCONN));
    ended(&made, &cable, SERVER);
    assert!(macs.server.empty());
}

#[path = "link_entry_tests.rs"]
mod link_entry_tests;

#[path = "link_both_tests.rs"]
mod link_both_tests;
