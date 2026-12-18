//! The cell wire model: the server's lane loop over fixed-length cells
//! (server_operations::run, with cells::server_read and
//! cells::server_write) on one end of the made-up Thunderbolt device of
//! ibv::fake (`Wire::pair`), over a real file in a share's tree. This
//! module is the model's rig: the wire and its tap, the session's TLS
//! channel, clock and hooks, the share and its file, and the server's end.
//! The client's end is played by the nested modules: the Agent's lane and
//! a folder's port, as an extension uses them (cell_wire_port_tests.rs),
//! and scripted channels on a link of the client's own
//! (link_wire_tests.rs).
//!
//! The server's session runs on a thread of its own. The server's end of
//! the wire is a link of a registry of the test's own (links.rs), whose
//! thread runs it, and the session is the link's first channel
//! (`Link::found`): a link hello's connection makes the link once it has
//! proved its queue pair, and an attaching hello's connection opens the
//! session's channel on it (server/connection.rs, `join`). The wire holds a
//! SEND until its peer has a receive, lands every cell at one length, and
//! fails the test if a completion queue overflows or a sender changes a
//! posted cell. Its tap sees every cell either end posts: it records the
//! header, and it damages, loses or holds the cells a test names. Each test
//! has its own wire, clock and TLS channel, so the tests run side by side.
//!
//! The server's clock is fake and moves only when a test, or a sleeping
//! server slice, moves it: no wait of the server reaches a deadline. An
//! end whose poll finds nothing sleeps a little in it, in real time, and
//! so does a server session that keeps warm, in its TLS check, so no
//! thread spins while another works. A test in which no cell moves for
//! the model's horizon, or that runs past its lifetime, closes TLS, which
//! ends the server's waits through its liveness checks, and fails.
use super::*;
use crate::{
    cell,
    cells::pool::Pool,
    clock_hooks,
    crc::checksum as crc,
    endpoint,
    fence::Fence,
    file_hooks::{self, Call},
    ibv::{
        self,
        fake::{self, Device, Fate, Wire},
    },
    links,
    protocol::{self, ReadBatchEntry},
    response::Response,
    server::connection::{self, Staging},
    server_operations,
};
use errno::{Errno, set_errno};
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    ffi::c_char,
    os::unix::fs::MetadataExt,
    slice,
    sync::{
        Condvar, LazyLock, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed},
    },
    thread::{self, ScopedJoinHandle, ThreadId},
    time::{Duration, Instant},
};

const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
/// A cell's payload at most.
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
const MIB: usize = protocol::TLSharePayloadBytes as usize;
/// The length of every SEND.
const CELL: usize = protocol::TLShareCellBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
/// The slots of the slab of the server's link.
const SERVER_SLOTS: usize = links::SLOTS;
/// The key of each end's memory region.
const KEY: u32 = 0x5eed;
/// The channel number of the model's one lane, at both ends: the first its
/// server draws on their link. The server's GID is the higher of the
/// route's two, so it draws the even numbers.
const CHANNEL: u32 = 2;
/// The ID of the model's link.
const LINK: [u8; 16] = [0x4c; 16];
const CLIENT: usize = 0;
const SERVER: usize = 1;
/// Two READ windows: the most a stream read's eight banks hold.
const FILE: usize = 24 * MIB;
/// The cells of 1 MiB: of a full batch entry, and of a run a write commits
/// at once.
const RUN: usize = MIB / PAYLOAD;
/// The cells of a READ's window (24 MiB = 384 cells), a WRITE's window
/// (12 MiB = 192 cells), and a bank (3 MiB = 48 cells).
const READ_WINDOW: u64 = protocol::TLRangeWindowMessages as u64 * RUN as u64;
const WRITE_WINDOW: u64 = protocol::TLShareWindowMessages as u64 * RUN as u64;
const GROUP: u64 = 3 * RUN as u64;
const REQUEST: u32 = protocol::TLShareCellKindRequest;
const DATA: u32 = protocol::TLShareCellKindData;
const ACK: u32 = protocol::TLShareCellKindAck;
const FINAL: u32 = protocol::TLShareCellKindFinal;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
const BAD: u32 = libc::EBADMSG as u32;
/// The empty polls in a row an end makes before each further one sleeps.
const SPINS: u32 = 32;
const NAP: Duration = Duration::from_micros(50);
/// How long a lane thread's pread waits for a helper's before it reads on
/// and notes that it gave up: a hang guard, which helpers that run never
/// reach.
const HELPER_WAIT: Duration = Duration::from_secs(60);
/// How long no cell may move on the wire, in real time, before the model
/// closes TLS and fails the test: longer than any wait's guard, until()'s
/// and a pread's, so a stalled wait reports what it waited for first.
const HORIZON: Duration = Duration::from_secs(120);
/// How long a test may run, in real time, before the model closes TLS and
/// fails it: a hang guard for ends that trade cells and never finish, far
/// past any test's whole run.
const LIFETIME: Duration = Duration::from_secs(600);

fn pattern(position: usize) -> u8 {
    (position * 31 + position / 257) as u8
}
fn rewritten(position: usize) -> u8 {
    pattern(position) ^ 0x5a
}
/// The wire file's first bytes, which every test's share starts with.
fn file() -> Arc<Vec<u8>> {
    static BYTES: LazyLock<Arc<Vec<u8>>> =
        LazyLock::new(|| Arc::new((0..FILE).map(pattern).collect()));
    Arc::clone(&BYTES)
}
fn entry(handle: u64, offset: usize, length: usize) -> ReadBatchEntry {
    ReadBatchEntry {
        handle,
        offset: offset as u64,
        length: length as u32,
    }
}
/// `count` entries of the wire file from `at`: sixteen cells, one cell and
/// a few bytes in turn. The last cell of each is short, so each has a cell
/// whose payload is checked.
fn entries(h: u64, at: usize, count: usize) -> Vec<ReadBatchEntry> {
    (0..count)
        .map(|i| entry(h, at + i * 70_000, [MIB - 5, 4096, 17][i % 3]))
        .collect()
}
fn doorbell() -> Vec<u8> {
    crate::response::transfer_request(protocol::TLShareOperationDoorbell as u64, 1, 0, 0, 0)
        .to_vec()
}

/// What the wire's tap saw, and what it does to the cells a test names.
#[derive(Default)]
struct Tapped {
    /// When either end last posted a SEND: the test's sign of progress,
    /// which the horizon counts from.
    moved: Option<Instant>,
    /// Every cell posted, in order: the end that sent it and its header.
    cells: Vec<(usize, cell::Header)>,
    /// SENDs that were no cell: another length, a header that does not
    /// decode, or padding that is not zero.
    unclean: usize,
    /// For each (end, request, sequence, times): one payload byte of that
    /// end's first DATA cell of the request, at or after the sequence,
    /// whose payload is checked changes on the wire, each of the first
    /// `times` times that cell is posted.
    damage: Vec<(usize, u64, u64, u32)>,
    /// The cells still to damage again, as (end, request, sequence, times).
    again: Vec<(usize, u64, u64, u32)>,
    /// The (request, sequence) of each cell damaged.
    damaged: Vec<(u64, u64)>,
    /// This end's cell of this kind, request and sequence is lost on the
    /// wire.
    lose: Option<(usize, u32, u64, u64)>,
    lost: usize,
    /// Every SEND from this (end, request, sequence) on, and every one
    /// posted after it by either end, is held.
    hold_at: Option<(usize, u64, u64)>,
    /// Nothing posted from now on moves.
    frozen: bool,
    /// This end's cell of this kind, request and sequence is held, and its
    /// end's later SENDs wait behind it, while the other end's move. It is
    /// None again once that cell is posted.
    stall: Option<(usize, u32, u64, u64)>,
}
/// The TLS channel, the server's clock and its hooks of one connection.
struct World {
    /// TLS bytes from the client (doorbells) the server has not read.
    tls: VecDeque<u8>,
    closed: bool,
    stopped: bool,
    server_now: f64,
    /// The ReadBatch preflight's injected status, one per call (0 once spent).
    inject: VecDeque<c_int>,
    doorbells: usize,
    slices: usize,
    /// Keep-warm TLS checks that found TLS open and empty.
    quiet_checks: usize,
    /// The session's liveness checks: each look at whether TLS closed
    /// (`closed`), which a lane makes once per CHECK_POLLS idle steps.
    checks: usize,
    tls_writes: usize,
    events: Vec<String>,
    /// The serving Mac's fastReads setting is off; the times a lane read it.
    fast_reads_off: bool,
    fast_reads_reads: usize,
    /// The server's session has its channel on its link: a cell the client
    /// sends from here finds the channel open, as one sent after Accepted
    /// does.
    ready: bool,
    /// What the connection's server wrote on TLS before its session's
    /// loop: its config and its Accepted record. And its terminal finishes.
    replies: Vec<Vec<u8>>,
    finishes: usize,
    /// The server's session ended and its channel is detached.
    left: bool,
    started: Instant,
    /// When bytes last moved on a link hello's made-up TLS channel, which
    /// link_hello_tests.rs and the wired server's `reply` keep up to date:
    /// that channel times its waits from here.
    moved: Instant,
    /// Why the model closed TLS: no cell moved for HORIZON, or the test
    /// ran past LIFETIME.
    outlived: Option<String>,
}
impl World {
    /// The reads the server reported served. The server reports a read
    /// once its closing ACK landed and the read is over: a read whose
    /// every cell its client has may still be open at the server.
    fn served(&self) -> usize {
        let served = |event: &&String| event.starts_with("served ");
        self.events.iter().filter(served).count()
    }
}
struct Shared {
    world: Mutex<World>,
    tapped: Mutex<Tapped>,
}
impl Shared {
    /// A connection's TLS channel, open and empty, with the server's clock
    /// at `now`.
    fn new(now: f64) -> Arc<Self> {
        Arc::new(Self {
            world: Mutex::new(World {
                tls: VecDeque::new(),
                closed: false,
                stopped: false,
                server_now: now,
                inject: VecDeque::new(),
                doorbells: 0,
                slices: 0,
                quiet_checks: 0,
                checks: 0,
                tls_writes: 0,
                events: Vec::new(),
                fast_reads_off: false,
                fast_reads_reads: 0,
                ready: false,
                replies: Vec::new(),
                finishes: 0,
                left: false,
                started: Instant::now(),
                moved: Instant::now(),
                outlived: None,
            }),
            tapped: Mutex::new(Tapped::default()),
        })
    }
    fn world(&self) -> MutexGuard<'_, World> {
        self.world.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// The tap's record. The tap takes it inside the wire's lock, so no
    /// holder of it calls the wire.
    fn tapped(&self) -> MutexGuard<'_, Tapped> {
        self.tapped.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Closes TLS with a doorbell left unread.
    fn close(&self) {
        let mut world = self.world();
        world.closed = true;
        world.tls.extend(doorbell());
    }
    /// One SEND that `end` posts: recorded, and what becomes of it.
    fn tap(&self, end: usize, bytes: &mut [u8]) -> Fate {
        let mut tapped = self.tapped();
        tapped.moved = Some(Instant::now());
        let header = Some(&*bytes)
            .filter(|bytes| bytes.len() == CELL)
            .and_then(|bytes| cell::Header::decode(bytes, crc));
        let Some(header) = header else {
            tapped.unclean += 1;
            return Fate::Deliver;
        };
        // The sender zeroes what follows the payload.
        if bytes[HEADER + header.payload as usize..]
            .iter()
            .any(|&b| b != 0)
        {
            tapped.unclean += 1;
        }
        tapped.cells.push((end, header));
        if tapped.frozen {
            return Fate::Hold;
        }
        let (id, sequence) = (header.request, header.sequence);
        if tapped.hold_at == Some((end, id, sequence)) {
            tapped.frozen = true;
            return Fate::Hold;
        }
        if tapped.lose == Some((end, header.kind, id, sequence)) {
            tapped.lose = None;
            tapped.lost += 1;
            return Fate::Lose;
        }
        if header.kind == DATA && header.flags & CHECKED != 0 {
            let posted = (end, id, sequence);
            let again = tapped
                .again
                .iter()
                .position(|&(e, of, at, _)| (e, of, at) == posted);
            let times = match again {
                Some(again) => Some(tapped.again.remove(again).3),
                None => {
                    let order = tapped
                        .damage
                        .iter()
                        .position(|&(from, of, at, _)| from == end && of == id && at <= sequence);
                    order.map(|order| {
                        tapped.damaged.push((id, sequence));
                        tapped.damage.remove(order).3
                    })
                }
            };
            if let Some(times) = times {
                bytes[HEADER + header.payload as usize / 2] ^= 0x80;
                if times > 1 {
                    tapped.again.push((end, id, sequence, times - 1));
                }
            }
        }
        if tapped.stall == Some((end, header.kind, id, sequence)) {
            tapped.stall = None;
            return Fate::Hold;
        }
        Fate::Deliver
    }
}
/// The server ends whose links run: each device's address, with its
/// connection and the wire's own poll. The server's loop runs its link on
/// a thread of its own, which finds its end here at its first poll.
static LINKS: Mutex<Vec<(usize, Arc<Shared>, fake::PollCq)>> = Mutex::new(Vec::new());
/// Keeps a server end in LINKS until it drops.
struct Linked(usize);
impl Drop for Linked {
    fn drop(&mut self) {
        let mut links = LINKS.lock().unwrap_or_else(PoisonError::into_inner);
        links.retain(|(device, ..)| *device != self.0);
    }
}
thread_local! {
    /// The connection this thread is an end of, and which end.
    static HERE: RefCell<Option<(Arc<Shared>, usize)>> = const { RefCell::new(None) };
    /// The wire's own poll, which `paced_poll` forwards to.
    static POLL: Cell<Option<fake::PollCq>> = const { Cell::new(None) };
    /// This end's empty polls in a row.
    static EMPTY: Cell<u32> = const { Cell::new(0) };
    /// The server session's keep-warm TLS checks in a row that found
    /// nothing.
    static QUIET: Cell<u32> = const { Cell::new(0) };
}
fn here<R>(call: impl FnOnce(&Shared, usize) -> R) -> Option<R> {
    HERE.with_borrow(|here| here.as_ref().map(|(shared, end)| call(shared, *end)))
}
/// An end's poll of either completion queue. After SPINS empty polls in a
/// row each further one sleeps, so an end that waits for the other does not
/// spin; the server's fake clock never reaches a deadline, so once no cell
/// has moved for HORIZON, or the test has run for LIFETIME, the sleeping
/// end closes TLS, and the server's liveness checks end its waits. It notes
/// why, which fails the test (`Rig::failures`): a slow test is not cut
/// short while its cells move, and a stalled one never passes by the close.
unsafe extern "C" fn paced_poll(
    cq: *mut ibv::ibv_cq,
    limit: c_int,
    records: *mut ibv::ibv_wc,
) -> c_int {
    // SAFETY: a device's completion queue, which points back at it.
    let device = unsafe { Device::of((*cq).cq_context) };
    if POLL.get().is_none() {
        // The thread of a server's link, at its first poll: it is the
        // server's end of the connection its device belongs to.
        let links = LINKS.lock().unwrap_or_else(PoisonError::into_inner);
        let address = ptr::from_ref(device) as usize;
        if let Some((_, shared, poll)) = links.iter().find(|(of, ..)| *of == address) {
            HERE.set(Some((Arc::clone(shared), SERVER)));
            POLL.set(Some(*poll));
            EMPTY.set(0);
        }
    }
    let Some(poll) = POLL.get() else {
        return -1;
    };
    // SAFETY: the wire's own poll, given what the lane passed.
    let found = unsafe { poll(cq, limit, records) };
    if found != 0 {
        EMPTY.set(0);
        return found;
    }
    let empty = EMPTY.get().saturating_add(1);
    EMPTY.set(empty);
    if empty > SPINS {
        here(|shared, _| {
            let moved = shared.tapped().moved;
            let mut world = shared.world();
            let why = if world.closed {
                None
            } else if moved.unwrap_or(world.started).elapsed() > HORIZON {
                Some(format!("no cell moved for {HORIZON:?}"))
            } else if world.started.elapsed() > LIFETIME {
                Some(format!("the test ran past {LIFETIME:?}"))
            } else {
                None
            };
            if let Some(why) = why {
                eprintln!("cell wire model: {why}; closing TLS");
                world.outlived = Some(why);
                world.closed = true;
            }
        });
        thread::sleep(NAP);
    }
    found
}
/// Routes `device`'s polls through `paced_poll` on this thread, which is
/// `end` of `shared`'s connection from here on.
fn attach(device: &mut Device, shared: &Arc<Shared>, end: usize) {
    HERE.set(Some((Arc::clone(shared), end)));
    POLL.set(device.context.ops.poll_cq.replace(paced_poll));
    EMPTY.set(0);
}

/// The connection a server callback was given as its native pointer.
///
/// # Safety
/// `native` is the pointer serve() projected, whose connection outlives its
/// lane.
unsafe fn shared<'a>(native: *mut c_void) -> &'a Shared {
    // SAFETY: the caller's live connection.
    unsafe { &*native.cast::<Shared>() }
}
// The server lane's TLS channel and its read events.
unsafe extern "C" fn tls_read(native: *mut c_void, out: *mut u8, count: usize, _: f64) -> c_int {
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    if world.tls.len() < count {
        return libc::EIO;
    }
    let bytes: Vec<u8> = world.tls.drain(..count).collect();
    if count == size_of::<protocol::TLShareRequestWire>()
        && crate::big_endian::u32_at(&bytes, 8) as u64 == protocol::TLShareOperationDoorbell as u64
    {
        world.doorbells += 1;
    }
    // SAFETY: the lane lends `count` writable bytes.
    unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, count) };
    0
}
unsafe extern "C" fn tls_write(native: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    // SAFETY: the lane's connection.
    unsafe { shared(native) }.world().tls_writes += 1;
    0
}
unsafe extern "C" fn no_wait(_: *mut c_void) -> c_int {
    unreachable!("an RDMA lane waits through its link")
}
unsafe extern "C" fn readable(native: *mut c_void, milliseconds: c_int) -> c_int {
    let result = {
        // SAFETY: the lane's connection.
        let mut world = unsafe { shared(native) }.world();
        if !world.tls.is_empty() {
            1
        } else if world.closed || world.stopped {
            -1
        } else {
            if milliseconds > 0 {
                // One sleep slice passes on the server's clock.
                world.slices += 1;
                world.server_now += milliseconds as f64 / 1000.;
            } else {
                world.quiet_checks += 1;
            }
            0
        }
    };
    if result != 0 {
        QUIET.set(0);
    } else if milliseconds > 0 {
        thread::sleep(Duration::from_micros(200));
    } else {
        // A session that keeps warm checks TLS between its looks for an
        // event, and its fake clock never ends the keep-warm: after SPINS
        // quiet checks in a row each further one sleeps, as an end's
        // empty polls do.
        let quiet = QUIET.get().saturating_add(1);
        QUIET.set(quiet);
        if quiet > SPINS {
            thread::sleep(NAP);
        }
    }
    result
}
unsafe extern "C" fn closed(native: *mut c_void) -> c_int {
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    world.checks += 1;
    if world.stopped {
        libc::EINTR
    } else if world.closed {
        libc::ECONNRESET
    } else {
        0
    }
}
unsafe extern "C" fn stopped(native: *mut c_void) -> bool {
    // SAFETY: the lane's connection.
    unsafe { shared(native) }.world().stopped
}
/// The server's clock, which only its lane thread reads.
unsafe extern "C" fn clock() -> f64 {
    here(|shared, _| shared.world().server_now).unwrap_or(0.)
}
unsafe extern "C" fn failure(native: *mut c_void, stage: *const c_char, error: c_int, _: u64) {
    // SAFETY: the engine names its failing stage with a static C string.
    let stage = unsafe { std::ffi::CStr::from_ptr(stage) }.to_string_lossy();
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    world.events.push(format!("failure {stage} {error}"));
}
unsafe extern "C" fn read_profile(native: *mut c_void, length: u64, entries: u32) {
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    world.events.push(format!("served {length} {entries}"));
}
unsafe extern "C" fn injection(native: *mut c_void, operation: u32) -> c_int {
    if operation as u64 != protocol::TLShareOperationReadBatch as u64 {
        return 0;
    }
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    world.inject.pop_front().unwrap_or(0)
}
unsafe extern "C" fn finish(_: *mut c_void, _: f64) -> c_int {
    unreachable!("RDMA operation streams must not use TCP terminal completion")
}
unsafe extern "C" fn fast_reads(native: *mut c_void) -> bool {
    // SAFETY: the lane's connection.
    let mut world = unsafe { shared(native) }.world();
    world.fast_reads_reads += 1;
    !world.fast_reads_off
}
static OPERATIONS: server_operations::Io = server_operations::Io {
    read: tls_read,
    write: tls_write,
    finish,
    wait: no_wait,
    readable,
    closed,
    stopped,
    clock,
    read_failure: failure,
    read_profile,
    injected_status: injection,
    fast_reads,
};

/// What the hook of a share's file does and counts.
#[derive(Default)]
struct Files {
    /// The thread that runs the share's lane: a pread on any other thread
    /// is a prepare helper's.
    lane: Mutex<Option<ThreadId>>,
    /// Preads the server's prepare helpers made.
    helped: Mutex<usize>,
    /// Wakes a lane thread's pread that waits for a helper's.
    help: Condvar,
    /// While `helped` is below it, a lane thread's pread waits for a
    /// helper's, so a lane with helpers has them prepare its parts.
    await_helped: AtomicUsize,
    /// A lane thread's pread waited HELPER_WAIT for a helper's, cleared
    /// `await_helped` and read on.
    gave_up: AtomicBool,
    /// The file fills at this offset: a write past it is cut there, and one
    /// that starts there fails with ENOSPC.
    full_at: Mutex<Option<u64>>,
    /// A read that reaches this offset fails with EIO.
    broken_at: Mutex<Option<u64>>,
}
impl Files {
    /// The preads the server's prepare helpers made so far.
    fn helped(&self) -> usize {
        *self.helped.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// A pread of the share's file. Failures read as EIO.
    fn pread(&self, fd: c_int, bytes: *mut u8, count: usize, offset: u64) -> isize {
        let lane = *self.lane.lock().unwrap_or_else(PoisonError::into_inner);
        if lane != Some(thread::current().id()) {
            *self.helped.lock().unwrap_or_else(PoisonError::into_inner) += 1;
            self.help.notify_all();
        } else {
            let helped = self.helped.lock().unwrap_or_else(PoisonError::into_inner);
            let short = |helped: &mut usize| *helped < self.await_helped.load(Relaxed);
            let waited = self.help.wait_timeout_while(helped, HELPER_WAIT, short);
            let (helped, waited) = waited.unwrap_or_else(PoisonError::into_inner);
            // The read below runs with no lock held, beside the helpers'.
            drop(helped);
            if waited.timed_out() {
                self.gave_up.store(true, Relaxed);
                self.await_helped.store(0, Relaxed);
            }
        }
        let broken = *self
            .broken_at
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if broken.is_some_and(|at| offset + count as u64 > at) {
            set_errno(Errno(libc::EIO));
            return -1;
        }
        // SAFETY: the engine lends `count` writable staging bytes.
        let read = unsafe { file_hooks::system_pread(fd, bytes, count, offset) };
        if read < 0 {
            set_errno(Errno(libc::EIO));
        }
        read
    }
    /// A pwritev of the share's file, cut where the file fills. Other
    /// failures read as EIO.
    fn pwritev(&self, fd: c_int, vectors: *const libc::iovec, count: c_int, offset: u64) -> isize {
        // SAFETY: the engine lends `count` vectors of initialized payload.
        let vectors = unsafe { slice::from_raw_parts(vectors, count as usize) };
        let full = *self.full_at.lock().unwrap_or_else(PoisonError::into_inner);
        let mut room = full.map_or(usize::MAX, |at| at.saturating_sub(offset) as usize);
        if room == 0 {
            set_errno(Errno(libc::ENOSPC));
            return -1;
        }
        let mut cut = Vec::with_capacity(vectors.len());
        for vector in vectors {
            let length = vector.iov_len.min(room);
            if length == 0 {
                break;
            }
            cut.push(libc::iovec {
                iov_base: vector.iov_base,
                iov_len: length,
            });
            room -= length;
        }
        // SAFETY: the engine's vectors, each no longer than it lent.
        let written =
            unsafe { file_hooks::system_pwritev(fd, cut.as_ptr(), cut.len() as c_int, offset) };
        if written < 0 {
            set_errno(Errno(libc::EIO));
        }
        written
    }
}
/// Claims the reads and writes of the file at `path`, whatever descriptor
/// the lane holds it by.
fn claim_file(path: &std::path::Path, files: &Arc<Files>) -> file_hooks::Installed {
    let file = std::fs::metadata(path).unwrap();
    let identity = Some((file.dev(), file.ino()));
    let files = Arc::clone(files);
    file_hooks::install(move |call| {
        if file_hooks::identity(call.fd()) != identity {
            return None;
        }
        Some(match *call {
            Call::Read {
                fd,
                bytes,
                count,
                offset,
            } => files.pread(fd, bytes, count, offset),
            Call::Gather {
                fd,
                vectors,
                count,
                offset,
            } => files.pwritev(fd, vectors, count, offset),
            // A lane over cells commits with pwritev.
            Call::Write { .. } => return None,
        })
    })
}

struct Share {
    _file: file_hooks::Installed,
    files: Arc<Files>,
    server: Arc<Server>,
    r: Reference,
    fs: Arc<filesystem::Session>,
    handle: u64,
    writer: u64,
    path: std::path::PathBuf,
}
impl Drop for Share {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}
fn share(name: &str, file: &[u8]) -> Share {
    share_with(name, file, false)
}
/// A share with a read handle and a writable one; a striped share admits
/// an auxiliary lane too.
fn share_with(name: &str, file: &[u8], striped: bool) -> Share {
    share_of(server(), name, file, striped)
}
/// The same, of `server`.
fn share_of(server: Arc<Server>, name: &str, file: &[u8], striped: bool) -> Share {
    let r = prepare(&server, striped, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.session.filesystem.clone().unwrap()
    };
    let name = format!("rotorfs-cell-wire-{}-{name}", std::process::id());
    let path = std::path::Path::new("/private/tmp").join(&name);
    std::fs::write(&path, file).unwrap();
    let (handle, _) = fs
        .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        .unwrap();
    let modes = protocol::TLShareRequestFlagOpenRead | protocol::TLShareRequestFlagOpenWrite;
    let (writer, _) = fs.open_handle(name.as_bytes(), modes as u32).unwrap();
    if striped {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.lanes[0] = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: lane_hello(e),
            worker: Worker::default(),
            stopping: false,
        });
    }
    let files = Arc::new(Files::default());
    Share {
        _file: claim_file(&path, &files),
        files,
        server,
        r,
        fs,
        handle,
        writer,
        path,
    }
}
/// Gives the share's session its write lane: the one write lane of a
/// session with one read lane, on the primary's link.
fn write_lane(share: &Share) {
    let mut state = share.server.lock();
    let e = state.resolve_mut(share.r).unwrap();
    let primary = e.hello.clone();
    e.lanes[write_lane_slot(0)] = Some(Lane {
        channel: Channel(ptr::null_mut()),
        hello: write_lane_hello(e, &primary, 0, 1),
        worker: Worker::default(),
        stopping: false,
    });
}
/// Lends the share to the server thread, which the test joins first.
struct Lent<'a>(&'a Share);
// SAFETY: the scoped server thread is joined before the share is used again
// or dropped; the owner's own state is behind its mutex.
unsafe impl Send for Lent<'_> {}
impl Lent<'_> {
    fn share(&self) -> &Share {
        self.0
    }
}
/// Closes TLS when it drops: when the server lane returns, however it
/// returns, and when a test's thread leaves its scope, a failed assertion
/// included, so the lane it is about to join ends.
struct Closing(Arc<Shared>);
impl Drop for Closing {
    fn drop(&mut self) {
        self.0.world().closed = true;
    }
}

/// One connection: its wire, its channel and clock, and the server's end
/// until its lane takes it.
struct Rig {
    shared: Arc<Shared>,
    wire: Arc<Wire>,
    server: Mutex<Option<Box<Device>>>,
    /// The fence of the server's link, which its link watch would set.
    fence: Arc<Fence>,
}
impl Rig {
    /// A connection after its proof, with the server's clock at `now`, and
    /// the client's end of its wire.
    fn connect(now: f64) -> (Self, Box<Device>) {
        let shared = Shared::new(now);
        let (wire, [client, server]) = Wire::pair(KEY, ENTRIES);
        let tap = Arc::clone(&shared);
        wire.tap(move |end, bytes| tap.tap(end, bytes));
        let rig = Self {
            shared,
            wire,
            server: Mutex::new(Some(server)),
            fence: Arc::new(Fence::new()),
        };
        (rig, client)
    }
    fn world<R>(&self, call: impl FnOnce(&mut World) -> R) -> R {
        call(&mut self.shared.world())
    }
    fn tapped<R>(&self, call: impl FnOnce(&mut Tapped) -> R) -> R {
        call(&mut self.shared.tapped())
    }
    /// Runs the connection's server lane on its own thread, as the primary
    /// or as the share's first auxiliary lane, with the serving Mac's
    /// fastReads setting on or off, until its TLS channel closes or it ends
    /// the lane: the loop's result.
    fn serve<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        share: &'scope Share,
        auxiliary: bool,
        fast_reads: bool,
    ) -> ScopedJoinHandle<'scope, c_int> {
        self.serve_in(scope, registry(QUICK), share, auxiliary, fast_reads)
    }
    /// The same, with the server's link in `registry`, where the sessions
    /// of other connections find it.
    fn serve_in<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        registry: &'static links::Registry,
        share: &'scope Share,
        auxiliary: bool,
        fast_reads: bool,
    ) -> ScopedJoinHandle<'scope, c_int> {
        let role = if auxiliary {
            Role::Lane(share.r, 0)
        } else {
            Role::Primary(share.r)
        };
        self.serve_as(scope, registry, share, role, 0, fast_reads)
    }
    /// Runs the connection's server lane on its own thread as the share's
    /// write lane (`write_lane`), which serves writes only.
    fn serve_writer<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        share: &'scope Share,
    ) -> ScopedJoinHandle<'scope, c_int> {
        let role = Role::Lane(share.r, write_lane_slot(0));
        self.serve_as(scope, registry(QUICK), share, role, 1, true)
    }
    /// Runs the connection's server lane on its own thread as `role`, one
    /// of the session's `write_lanes` write lanes unless that is 0.
    fn serve_as<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        registry: &'static links::Registry,
        share: &'scope Share,
        role: Role,
        write_lanes: u32,
        fast_reads: bool,
    ) -> ScopedJoinHandle<'scope, c_int> {
        self.world(|w| w.fast_reads_off = !fast_reads);
        let (lent, shared) = (Lent(share), Arc::clone(&self.shared));
        let device = self.server.lock().unwrap().take();
        let device = device.expect("one lane per connection");
        let fence = Arc::clone(&self.fence);
        let server =
            scope.spawn(move || serve(lent, shared, registry, device, fence, role, write_lanes));
        // The model has no handshake: the client sends once the server's
        // channel is open, as it does once it has read Accepted.
        until("the server's channel", || {
            self.world(|w| w.ready) || server.is_finished()
        });
        server
    }
    /// Closes TLS when the returned guard drops.
    fn hangup(&self) -> Closing {
        Closing(Arc::clone(&self.shared))
    }
    fn close(&self) {
        self.world(|w| w.closed = true);
    }
    /// How many cells the tap has seen: a mark for the calls below.
    fn mark(&self) -> usize {
        self.tapped(|t| t.cells.len())
    }
    /// The REQUEST, ACK and FINAL cells `end` posted since `mark`, as
    /// (kind, request, sequence, status).
    fn control(&self, end: usize, mark: usize) -> Vec<(u32, u64, u64, u32)> {
        self.tapped(|t| {
            t.cells[mark..]
                .iter()
                .filter(|(from, header)| *from == end && header.kind != DATA)
                .map(|(_, h)| (h.kind, h.request, h.sequence, h.status))
                .collect()
        })
    }
    /// The (sequence, status) of each ACK the client posted for `request`
    /// since `mark`.
    fn acks(&self, request: u64, mark: usize) -> Vec<(u64, u32)> {
        self.control(CLIENT, mark)
            .into_iter()
            .filter(|&(kind, of, ..)| kind == ACK && of == request)
            .map(|(_, _, next, status)| (next, status))
            .collect()
    }
    /// The (kind, sequence, status, flags) of each ACK and FINAL the server
    /// posted since `mark`.
    fn answers(&self, mark: usize) -> Vec<(u32, u64, u32, u32)> {
        self.tapped(|t| {
            t.cells[mark..]
                .iter()
                .filter(|(from, header)| *from == SERVER && header.kind != DATA)
                .map(|(_, h)| (h.kind, h.sequence, h.status, h.flags))
                .collect()
        })
    }
    /// How many DATA cells of `request` `end` posted since `mark`.
    fn data(&self, end: usize, request: u64, mark: usize) -> usize {
        self.tapped(|t| {
            t.cells[mark..]
                .iter()
                .filter(|(from, h)| *from == end && h.kind == DATA && h.request == request)
                .count()
        })
    }
    /// Damages `end`'s first checked DATA cell of `request` at or after
    /// `sequence`, once.
    fn damage(&self, end: usize, request: u64, sequence: u64) {
        self.damage_each(end, request, sequence, 1);
    }
    /// Damages that cell each of the first `times` times it is posted.
    fn damage_each(&self, end: usize, request: u64, sequence: u64, times: u32) {
        self.tapped(|t| t.damage.push((end, request, sequence, times)));
    }
    /// The sequence of the cell of `request` the tap damaged.
    fn damaged(&self, request: u64) -> u64 {
        self.tapped(|t| {
            let damaged = t.damaged.iter().find(|&&(of, _)| of == request);
            damaged.expect("a damaged cell of the request").1
        })
    }
    /// Waits until the server keeps warm after its last cell or doorbell,
    /// which the caller has already seen. Each idle() sets its keep-warm
    /// deadline from the server's clock as it starts, so a clock jump made
    /// before that only moves the deadline. A quiet TLS check made after
    /// this call starts comes from the idle() that has already set it.
    fn keeping_warm(&self) {
        let checks = self.world(|w| w.quiet_checks);
        until("the server keeping warm", || {
            self.world(|w| w.quiet_checks > checks)
        });
    }
    /// Waits until the server has read `count` doorbells: it reads one at
    /// its first TLS check after the ring, between its turns.
    fn doorbells(&self, count: usize) {
        until("the doorbell read", || self.world(|w| w.doorbells == count));
    }
    /// The reads the session's server reported served (`World::served`).
    fn served(&self) -> usize {
        self.world(|w| w.served())
    }
    /// The read failures the server reported. Every SEND so far was a
    /// whole cell with zero padding, and no stall or overrun of the test
    /// let the model close TLS.
    fn failures(&self) -> Vec<String> {
        assert_eq!(self.tapped(|t| t.unclean), 0);
        self.world(|w| {
            if let Some(why) = &w.outlived {
                panic!("{why}: the model closed TLS");
            }
            let failures = w.events.iter().filter(|e| e.starts_with("failure"));
            failures.cloned().collect()
        })
    }
}
/// Waits, in real time, until `ready` holds. It fails after 60 s, naming
/// `what`: a hang guard, which a wait for an event that comes never
/// reaches.
fn until(what: &str, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(60);
    while !ready() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        thread::sleep(Duration::from_micros(200));
    }
}
/// How the links of the model's registries wait: they poll for 10 ms after
/// anything happened and then turn every millisecond, on the real clock,
/// and silence never retires them. A session wakes its link for each cell
/// it queues and before each of its sleeps, so no test waits for a slice.
const QUICK: links::Timing = links::Timing {
    warm: 0.01,
    slice: Duration::from_millis(1),
    stall: 1e9,
    clock: crate::queue::monotonic,
};
/// A registry of a test's own. A link's thread borrows its registry for as
/// long as the process runs, so a test's is never freed.
fn registry(timing: links::Timing) -> &'static links::Registry {
    Box::leak(Box::new(links::Registry::new(timing)))
}
/// A hello's route, as far as a link's key and a session's stripe read it:
/// the two GIDs, and no stripe.
fn route() -> Hello {
    let mut hello = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
    hello.0[96] = 1;
    hello.0[112] = 2;
    hello
}
/// The server's end of a wire, whose queue pair a link of `registry` runs:
/// the device, which outlives the link's thread, and its place in LINKS.
struct Link {
    registry: &'static links::Registry,
    device: Option<Box<Device>>,
    _linked: Linked,
}
impl Link {
    /// Routes `device`'s polls through `paced_poll`, as the server's end of
    /// `shared`'s connection: the link's thread finds it at its first poll.
    fn new(
        registry: &'static links::Registry,
        mut device: Box<Device>,
        shared: &Arc<Shared>,
    ) -> Self {
        let poll = device.context.ops.poll_cq.replace(paced_poll).unwrap();
        let address = ptr::from_ref(&*device) as usize;
        let mut links = LINKS.lock().unwrap_or_else(PoisonError::into_inner);
        links.push((address, Arc::clone(shared), poll));
        Self {
            registry,
            device: Some(device),
            _linked: Linked(address),
        }
    }
    /// Makes the link of the device's queue pair, as the connection of a
    /// link hello does once it proved it, under LINK and the key of
    /// `role`'s peer over the route, and opens the session's channel on it,
    /// as the connection of the session's attaching hello does: the
    /// session's place, on the link's first channel.
    fn found(&mut self, server: &Server, role: Role, fence: Arc<Fence>) -> connection::Place {
        let device = self.device.as_mut().unwrap();
        let setup = endpoint::Setup {
            created: device.created(SERVER_SLOTS * SLOT),
            ..endpoint::Setup::default()
        };
        let key = connection::key(server, role, &route()).expect("the session's entry");
        let made = self
            .registry
            .answered(key, LINK, setup, fence, None)
            .and_then(connection::Place::open);
        let place = made.unwrap_or_else(|code| panic!("no link: {code}"));
        assert_eq!(place.number, CHANNEL);
        assert_eq!(place.link.id(), &LINK);
        place
    }
}
/// A test that fails leaves its link's thread running: it keeps its device.
impl Drop for Link {
    fn drop(&mut self) {
        if thread::panicking() {
            std::mem::forget(self.device.take());
        }
    }
}
/// Runs one session's loop over cells on this thread, on `place`, with a
/// staging of its own, as a connection does (server/connection.rs,
/// session): the loop's result. The place is detached when the loop has
/// returned.
fn session(
    share: &Share,
    shared: &Arc<Shared>,
    role: Role,
    write_lanes: u32,
    mut place: connection::Place,
) -> c_int {
    HERE.set(Some((Arc::clone(shared), SERVER)));
    let transport = projection(Arc::as_ptr(shared).cast_mut().cast(), &OPERATIONS);
    let staging = Staging::new().unwrap();
    let read = connection::read_context(&place.link, &staging, &transport, 0, 0);
    let context = server_operations::Context {
        native: transport.native,
        io: transport.operations,
        read: &read,
        timeout: 10.,
        writable: true,
        bulk_tcp: false,
        auxiliary: matches!(role, Role::Lane(..)),
        lanes: 0,
        lane: 0,
        write_lanes,
        channel: place.number,
    };
    // SAFETY: every table, the context and the staging stay live through
    // the loop, and the place's channel is attached under its number.
    unsafe { server_operations::run(&context, &share.fs, &share.server, role, place.seated()) }
}
/// Runs one connection's server lane over cells on this thread: the link of
/// its queue pair, whose thread posts the link's first receives, and the
/// session on the link's first channel. The session's end detaches the
/// channel, the link's last, and the link's thread ends before the device
/// goes.
fn serve(
    lent: Lent<'_>,
    shared: Arc<Shared>,
    registry: &'static links::Registry,
    device: Box<Device>,
    fence: Arc<Fence>,
    role: Role,
    write_lanes: u32,
) -> c_int {
    let share = lent.share();
    let _closing = Closing(Arc::clone(&shared));
    let lane = Some(thread::current().id());
    *share
        .files
        .lane
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = lane;
    let mut link = Link::new(registry, device, &shared);
    let place = link.found(&share.server, role, fence);
    shared.world().ready = true;
    let handle = Arc::clone(&place.link);
    let code = session(share, &shared, role, write_lanes, place);
    // The session's channel is detached. The link's thread ends once every
    // channel of the link is, and the device stays until then.
    shared.world().left = true;
    handle.join();
    code
}

/// The ACKs of a READ of `cells` cells whose cell `bad` lands damaged once:
/// each window's end, and the damaged cell's bank in place of the end of
/// the pass it is in, from which the pass is sent again.
fn read_acks(cells: u64, mut bad: Option<u64>) -> Vec<(u64, u32)> {
    let mut acks = Vec::new();
    let mut start = 0;
    while start < cells {
        let end = (start + READ_WINDOW).min(cells);
        start = match bad.take_if(|bad| (start..end).contains(bad)) {
            Some(bad) => {
                let next = bad / GROUP * GROUP;
                acks.push((next, BAD));
                next
            }
            None => {
                acks.push((end, 0));
                end
            }
        };
    }
    acks
}
/// The server's answers to a WRITE of `cells` cells, its table among them,
/// whose cell `bad` lands damaged once, as (kind, sequence, status, flags):
/// an ACK after each window but the last, a retry ACK for the damaged cell
/// at the end of its window, and the FINAL.
fn write_answers(cells: u64, mut bad: Option<u64>) -> Vec<(u32, u64, u32, u32)> {
    let mut answers = Vec::new();
    let (mut start, mut end) = (0, cells.min(1 + WRITE_WINDOW));
    loop {
        if let Some(bad) = bad.take_if(|bad| (start..end).contains(bad)) {
            answers.push((ACK, bad, BAD, 0));
            start = bad;
            continue;
        }
        if end == cells {
            break;
        }
        answers.push((ACK, end, 0, 0));
        start = end;
        end = cells.min(end + WRITE_WINDOW);
    }
    // A FINAL's response record is shorter than a full payload, so its
    // payload is always checked.
    answers.push((FINAL, 0, 0, CHECKED));
    answers
}

#[path = "link_wire_tests.rs"]
mod shared_link;

#[path = "cell_wire_port_tests.rs"]
mod port_agent_tests;
