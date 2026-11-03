//! The wire model: the real client read and write engines against the
//! production server loop, over a fake UC queue pair. A SEND lands only in
//! the peer's head receive and at
//! exactly its length, waits while no receive is posted (the Thunderbolt
//! hold), and completes only then. The model fails the test if a data frame
//! reaches U or an uplink frame a data receive, or a downlink frame anything
//! but the client's downlink receive, and each step ends with the client's RQ
//! empty and the server's holding U alone. Clocks are fake and move only when
//! a test (or a sleeping server slice) moves them; the client's is its
//! thread's raw monotonic clock (clock_hooks). Each end posts and polls a
//! made-up queue pair (ibv::fake) whose requests and polls reach the model,
//! and the server's file reads and writes reach it through a hook
//! (file_hooks).
use super::*;
use crate::big_endian::{u32_at, u64_at};
use crate::crc::checksum as crc;
use crate::ibv;
use crate::{
    client::{ClientContext, ClientResult},
    client_read::{self, ReadState},
    client_read_batch::{self, Delivery, Pending, Successor},
    client_write::{self, Segment},
    control::{self, Control},
    file_hooks::{self, Call},
    ibv::fake::{self, Device},
    protocol::{self, Downlink, ReadBatchEntry, Uplink},
    resources,
    response::Response,
    server::connection::LaneContexts,
    server_operations, uplink, verbs,
};
use errno::{Errno, set_errno};
use std::mem::offset_of;
use std::{
    cell::Cell,
    collections::VecDeque,
    ffi::c_char,
    os::unix::fs::MetadataExt,
    slice,
    sync::{
        Condvar, Mutex,
        atomic::{AtomicUsize, Ordering::Relaxed},
    },
    time::{Duration, Instant},
};

const SLOT: usize = protocol::TLShareSlotBytes as usize;
const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const PAYLOAD: usize = protocol::TLSharePayloadBytes as usize;
const CLIENT_DATA: usize = 24 * 3 * SLOT;

/// Damages a data message on the wire: a payload byte where its header
/// checks the payload, else a header byte the checksum covers.
fn damage(bytes: &mut [u8]) {
    let checked = crate::frame::DataHeader::decode(bytes).is_some_and(|h| h.checks_payload());
    bytes[if checked { 64 } else { 44 }] ^= 1;
}
const SERVER_DATA: usize = 2 * 3 * SLOT;
const CLIENT: usize = 0;
const SERVER: usize = 1;
/// Two READ windows: the most a stream read's eight banks hold.
const FILE: usize = 24 * PAYLOAD;

fn pattern(position: usize) -> u8 {
    (position * 31 + position / 257) as u8
}
fn tag(value: usize) -> *mut c_void {
    ptr::without_provenance_mut(value)
}

struct Receive {
    at: usize,
    length: u32,
    id: u64,
}
struct Outgoing {
    bytes: Vec<u8>,
    id: u64,
}
#[derive(Default)]
struct End {
    rq: VecDeque<Receive>,
    held: VecDeque<Outgoing>,
    sends: VecDeque<u64>,
    receives: VecDeque<(u64, u32)>,
}
#[derive(Default)]
struct Wire {
    ends: [End; 2],
    /// TLS bytes from the client (doorbells) the server has not read.
    tls: VecDeque<u8>,
    closed: bool,
    client_now: f64,
    server_now: f64,
    server_slab: usize,
    /// Damage this server data frame (request, sequence) once.
    corrupt: Option<(u64, u64)>,
    /// Damage this frame (sequence) of the nth successor BATCH (from 0), once.
    corrupt_successor: Option<(usize, u64)>,
    /// Lose the next client uplink frame on the wire, or the next successor
    /// BATCH.
    lose: bool,
    lose_successor: bool,
    lost: usize,
    /// Close TLS, with a doorbell left unread, at this step (Step). Then
    /// nothing held moves again: both ends find the EOF on their own.
    close_at: Option<Step>,
    frozen: bool,
    /// The server's SENDs reach the client one at a time: each lands once
    /// the client polled the one before, and a client poll takes one.
    trickle: bool,
    /// Successor BATCH requests (follows != 0) delivered, in order.
    successors: Vec<u64>,
    /// The ReadBatch preflight's injected status, one per call (0 once spent).
    inject: VecDeque<c_int>,
    /// Client data receives posted and uplink frames delivered, in order:
    /// (true, request) for a receive, (false, request) for a BATCH.
    order: Vec<(bool, u64)>,
    uplinks: Vec<Uplink>,
    /// Server frames delivered: (request, sequence, magic).
    frames: Vec<(u64, u64, u64)>,
    /// Downlink frames delivered, and client write messages delivered.
    downlinks: Vec<Downlink>,
    messages: usize,
    /// Damage this client write message (request, sequence) once; fail the
    /// server's pwrite with ENOSPC from this file offset.
    corrupt_write: Option<(u64, u64)>,
    full_at: Option<u64>,
    doorbells: usize,
    slices: usize,
    /// Keep-warm TLS checks that found TLS open and empty.
    quiet_checks: usize,
    tls_writes: usize,
    events: Vec<String>,
    /// When rewire() made this wire, in real time.
    started: Option<Instant>,
    /// The serving Mac's fastReads setting is off; the times a lane read it.
    fast_reads_off: bool,
    fast_reads_reads: usize,
}
/// Where a test closes TLS: when a successor BATCH lands, when the first
/// frame of a successor's first group lands, or after the ACK of the
/// transaction it follows.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Step {
    Successor,
    First,
    Ack,
}
fn close(w: &mut Wire) {
    w.closed = true;
    w.frozen = true;
    w.tls.extend(doorbell());
}
static WIRE: Mutex<Option<Wire>> = Mutex::new(None);
static CHANGED: Condvar = Condvar::new();
/// The model is one process-wide wire: its tests run one at a time.
static SERIAL: Mutex<()> = Mutex::new(());
fn wire<R>(call: impl FnOnce(&mut Wire) -> R) -> R {
    let mut guard = WIRE.lock().unwrap_or_else(|e| e.into_inner());
    let w = guard.as_mut().expect("a wire");
    horizon(w);
    call(w)
}
/// Longer than any test's whole run, in real time, and than until()'s
/// deadline: a stalled wait reports what it waited for before TLS closes.
const HORIZON: Duration = Duration::from_secs(60);
/// Fake clocks never reach a deadline on their own, so a step that stalls (a
/// server that never takes a frame, a client that never sends) would spin
/// forever. Past the horizon the wire closes TLS: both ends' liveness checks
/// then end their waits, and the test fails instead of hanging.
fn horizon(w: &mut Wire) {
    if !w.closed && w.started.is_some_and(|at| at.elapsed() > HORIZON) {
        eprintln!("wire model: the test outlived {HORIZON:?}; closing TLS");
        w.closed = true;
        CHANGED.notify_all();
    }
}
/// Waits (in real time) until `ready` holds on the wire.
fn until(what: &str, mut ready: impl FnMut(&mut Wire) -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut guard = WIRE.lock().unwrap_or_else(|e| e.into_inner());
    while !ready(guard.as_mut().unwrap()) {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        guard = CHANGED
            .wait_timeout(guard, Duration::from_millis(5))
            .unwrap_or_else(|e| e.into_inner())
            .0;
    }
}

/// Moves held SENDs from `from` into the peer's posted receives, in order.
fn deliver(w: &mut Wire, from: usize) {
    let to = 1 - from;
    while !w.frozen && !w.ends[from].held.is_empty() && !w.ends[to].rq.is_empty() {
        if from == SERVER && w.trickle && !w.ends[CLIENT].receives.is_empty() {
            break;
        }
        let send = w.ends[from].held.pop_front().unwrap();
        let uplink = send.id == protocol::TLShareUplinkWorkID as u64;
        let successor = uplink
            && protocol::uplink(&send.bytes, crc).is_some_and(|u| {
                u.kind as u64 == protocol::TLShareUplinkBatch as u64 && u.ack_request != 0
            });
        if from == CLIENT && uplink && (w.lose || w.lose_successor && successor) {
            // UC loses a frame silently: the SEND completes, and the posted
            // receive stays empty.
            w.lose = false;
            w.lose_successor = false;
            w.lost += 1;
            w.ends[from].sends.push_back(send.id);
            continue;
        }
        let receive = w.ends[to].rq.pop_front().unwrap();
        assert_eq!(
            uplink,
            receive.id == protocol::TLShareUplinkWorkID as u64,
            "an uplink frame lands only in U, and U takes only uplink frames"
        );
        let downlink = send.id == protocol::TLShareDownlinkWorkID as u64;
        assert_eq!(
            downlink,
            receive.id == protocol::TLShareDownlinkWorkID as u64,
            "a downlink frame lands only in R, and R takes only downlink frames"
        );
        assert_eq!(
            send.bytes.len(),
            receive.length as usize,
            "mismatched frame counts put the ring in an error state"
        );
        let mut bytes = send.bytes;
        if downlink {
            let d = protocol::downlink(&bytes, u64_at(&bytes, 16), crc).expect("a valid downlink");
            w.downlinks.push(d);
        } else if from == SERVER {
            let (magic, request, sequence) = (
                u32_at(&bytes, 0) as u64,
                u64_at(&bytes, 8),
                u64_at(&bytes, 16),
            );
            w.frames.push((request, sequence, magic));
            if w.corrupt == Some((request, sequence)) {
                w.corrupt = None;
                damage(&mut bytes);
            }
            if let Some((nth, frame)) = w.corrupt_successor
                && w.successors.get(nth) == Some(&request)
                && frame == sequence
            {
                w.corrupt_successor = None;
                damage(&mut bytes);
            }
            if w.close_at == Some(Step::First) && w.successors.contains(&request) {
                w.close_at = None;
                close(w);
            }
        } else if !uplink {
            // A write message, at its exact length: the table or data.
            w.messages += 1;
            let (request, sequence) = (u64_at(&bytes, 8), u64_at(&bytes, 16));
            if w.corrupt_write == Some((request, sequence)) {
                w.corrupt_write = None;
                damage(&mut bytes);
            }
        } else {
            let frame = protocol::uplink(&bytes, crc).expect("a valid uplink frame");
            if successor {
                w.successors.push(frame.request);
                if w.close_at == Some(Step::Successor) {
                    w.close_at = None;
                    close(w);
                }
            }
            if frame.kind as u64 == protocol::TLShareUplinkBatch as u64 {
                w.order.push((false, frame.request));
            }
            if w.close_at == Some(Step::Ack)
                && frame.kind as u64 == protocol::TLShareUplinkReadAck as u64
                && w.successors.len() == 1
            {
                w.close_at = None;
                close(w);
            }
            w.uplinks.push(frame);
        }
        // SAFETY: the receive's owner keeps its registered memory posted
        // until the completion this delivery queues.
        unsafe {
            ptr::copy_nonoverlapping(
                bytes.as_ptr(),
                ptr::with_exposed_provenance_mut(receive.at),
                bytes.len(),
            )
        };
        w.ends[to].receives.push_back((receive.id, receive.length));
        w.ends[from].sends.push_back(send.id);
        assert!(
            w.ends[to].receives.len() <= 11 && w.ends[from].sends.len() <= 11,
            "a CQ holds depth + 8 completions"
        );
    }
    CHANGED.notify_all();
}
fn doorbell() -> Vec<u8> {
    crate::response::transfer_request(protocol::TLShareOperationDoorbell as u64, 1, 0, 0, 0)
        .to_vec()
}
fn side(native: *mut c_void) -> usize {
    if native == tag(10) { CLIENT } else { SERVER }
}

unsafe extern "C" fn post(
    native: *mut c_void,
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    let side = side(native);
    wire(|w| {
        if send {
            // SAFETY: the sender lends `length` initialized bytes and leaves
            // them unchanged until the completion.
            let frame = unsafe { slice::from_raw_parts(bytes, length as usize) }.to_vec();
            w.ends[side].held.push_back(Outgoing { bytes: frame, id });
            deliver(w, side);
        } else {
            if side == SERVER && id == protocol::TLShareUplinkWorkID as u64 {
                assert!(
                    w.ends[SERVER].rq.is_empty(),
                    "U is posted only on an otherwise empty RQ"
                );
            } else if side == SERVER {
                // A write's message receive: slot `sequence % 3` of the data
                // banks, at most a slot, work ID `sequence`; delivery checks
                // that it matches its SEND.
                assert_eq!(at_slot(w, id), bytes.expose_provenance());
                assert!(length <= SLOT as u32);
            } else if id != protocol::TLShareDownlinkWorkID as u64 {
                w.order.push((true, id >> 32));
            }
            w.ends[side].rq.push_back(Receive {
                at: bytes.expose_provenance(),
                length,
                id,
            });
            assert!(
                w.ends[CLIENT]
                    .rq
                    .iter()
                    .filter(|r| r.id != protocol::TLShareDownlinkWorkID as u64)
                    .count()
                    <= 3,
                "the client RQ holds three data receives at most"
            );
            deliver(w, 1 - side);
        }
        0
    })
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    let (side, send) = match queue.addr() {
        1 => (CLIENT, true),
        2 => (CLIENT, false),
        3 => (SERVER, true),
        _ => (SERVER, false),
    };
    let found = wire(|w| {
        let trickle = side == CLIENT && !send && w.trickle;
        let limit = if trickle { 1 } else { limit as usize };
        let mut found = 0;
        while found < limit {
            let end = &mut w.ends[side];
            let record = if send {
                end.sends.pop_front().map(|id| (ibv::IBV_WC_SEND, id, 0))
            } else {
                end.receives
                    .pop_front()
                    .map(|(id, length)| (ibv::IBV_WC_RECV, id, length))
            };
            let Some((opcode, id, length)) = record else {
                break;
            };
            let p = out
                .cast::<u8>()
                .wrapping_add(found * size_of::<ibv::ibv_wc>());
            // SAFETY: the poller lends `limit` SDK-aligned completion records.
            unsafe {
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
                    ibv::IBV_WC_SUCCESS,
                );
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(), opcode);
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), id);
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, byte_len)).cast::<u32>(),
                    length,
                );
            }
            found += 1;
        }
        if trickle {
            // The next SEND lands behind the one just taken.
            deliver(w, SERVER);
        }
        found as c_int
    });
    // An empty poll lets the other end run, as the lane's spins do.
    if found == 0 && side == SERVER {
        std::thread::yield_now();
    }
    found
}
/// The client thread's raw monotonic clock.
fn client_clock() -> f64 {
    wire(|w| w.client_now)
}

// The server lane's TLS channel and read transfers.
unsafe extern "C" fn tls_read(_: *mut c_void, out: *mut u8, count: usize, _: f64) -> c_int {
    wire(|w| {
        if w.tls.len() < count {
            return libc::EIO;
        }
        let bytes: Vec<u8> = w.tls.drain(..count).collect();
        if count == size_of::<protocol::TLShareRequestWire>()
            && u32_at(&bytes, 8) as u64 == protocol::TLShareOperationDoorbell as u64
        {
            w.doorbells += 1;
        }
        // SAFETY: the lane lends `count` writable bytes.
        unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, count) };
        0
    })
}
unsafe extern "C" fn tls_write(_: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    wire(|w| w.tls_writes += 1);
    0
}
unsafe extern "C" fn no_wait(_: *mut c_void) -> c_int {
    unreachable!("an RDMA lane waits through its uplink")
}
unsafe extern "C" fn readable(_: *mut c_void, milliseconds: c_int) -> c_int {
    let result = wire(|w| {
        if !w.tls.is_empty() {
            1
        } else if w.closed {
            -1
        } else {
            if milliseconds > 0 {
                // One sleep slice passes on the server's clock.
                w.slices += 1;
                w.server_now += milliseconds as f64 / 1000.;
                CHANGED.notify_all();
            } else {
                w.quiet_checks += 1;
            }
            0
        }
    });
    if result == 0 && milliseconds > 0 {
        std::thread::sleep(Duration::from_micros(200));
    }
    result
}
unsafe extern "C" fn closed(_: *mut c_void) -> c_int {
    wire(|w| if w.closed { libc::ECONNRESET } else { 0 })
}
unsafe extern "C" fn stopped(_: *mut c_void) -> bool {
    false
}
unsafe extern "C" fn clock() -> f64 {
    wire(|w| w.server_now)
}
unsafe extern "C" fn failure(_: *mut c_void, stage: *const c_char, error: c_int, _: u64) {
    // SAFETY: the engine names its failing stage with a static C string.
    let stage = unsafe { std::ffi::CStr::from_ptr(stage) }.to_string_lossy();
    wire(|w| w.events.push(format!("failure {stage} {error}")));
}
unsafe extern "C" fn read_profile(_: *mut c_void, length: u64, entries: u32) {
    wire(|w| w.events.push(format!("served {length} {entries}")));
}
unsafe extern "C" fn injection(_: *mut c_void, operation: u32) -> c_int {
    if operation as u64 != protocol::TLShareOperationReadBatch as u64 {
        return 0;
    }
    wire(|w| w.inject.pop_front().unwrap_or(0))
}
unsafe extern "C" fn finish(_: *mut c_void, _: f64) -> c_int {
    panic!("RDMA operation streams must not use TCP terminal completion")
}
unsafe extern "C" fn fast_reads(_: *mut c_void) -> bool {
    wire(|w| {
        w.fast_reads_reads += 1;
        !w.fast_reads_off
    })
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
thread_local! {
    /// This thread runs a server lane: a pread on any other thread is a
    /// prepare helper's.
    static LANE: Cell<bool> = const { Cell::new(false) };
}
/// Preads the server's prepare helpers made.
static HELPED: AtomicUsize = AtomicUsize::new(0);
/// While HELPED is below it, a lane thread's pread waits for a helper's, so a
/// lane with helpers has them prepare its messages. A lane without them
/// clears it after five seconds.
static AWAIT_HELPED: AtomicUsize = AtomicUsize::new(0);
/// A pread of a share's file: on a thread other than the lane's it counts as
/// a helper's, and a lane's pread waits for a helper's while AWAIT_HELPED is
/// above HELPED. Failures read as EIO.
fn file_pread(fd: c_int, b: *mut u8, n: usize, offset: u64) -> isize {
    if !LANE.get() {
        HELPED.fetch_add(1, Relaxed);
    } else {
        let deadline = Instant::now() + Duration::from_secs(5);
        while HELPED.load(Relaxed) < AWAIT_HELPED.load(Relaxed) {
            if Instant::now() > deadline {
                AWAIT_HELPED.store(0, Relaxed);
            }
            std::thread::yield_now();
        }
    }
    // SAFETY: the engine lends `n` writable scratch bytes.
    let count = unsafe { file_hooks::system_pread(fd, b, n, offset) };
    if count < 0 {
        set_errno(Errno(libc::EIO));
    }
    count
}
/// A pwrite of a share's file, which fills at `full_at` (ENOSPC). Other
/// failures read as EIO.
fn file_pwrite(fd: c_int, b: *const u8, n: usize, offset: u64) -> isize {
    let n = match wire(|w| w.full_at) {
        Some(at) if offset + n as u64 > at => at.saturating_sub(offset) as usize,
        _ => n,
    };
    if n == 0 {
        set_errno(Errno(libc::ENOSPC));
        return -1;
    }
    // SAFETY: the engine lends `n` initialized payload bytes.
    let count = unsafe { file_hooks::system_pwrite(fd, b, n, offset) };
    if count < 0 {
        set_errno(Errno(libc::EIO));
    }
    count
}
/// Claims the reads and writes of the file at `path`, whatever descriptor
/// the lane holds it by.
fn claim_file(path: &std::path::Path) -> file_hooks::Installed {
    let file = std::fs::metadata(path).unwrap();
    let identity = Some((file.dev(), file.ino()));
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
            } => file_pread(fd, bytes, count, offset),
            Call::Write {
                fd,
                bytes,
                count,
                offset,
            } => file_pwrite(fd, bytes, count, offset),
        })
    })
}
/// Where the server lane's write receive for message `sequence` lands: slot
/// `sequence % 3` of its data banks.
fn at_slot(w: &Wire, sequence: u64) -> usize {
    w.server_slab + (sequence % 3) as usize * SLOT
}
/// Each end's queue pair: its requests and polls reach the model, the
/// client's send CQ as queue 1 and its receive CQ as queue 2, the server's
/// as queues 3 and 4.
static CALLS: fake::Calls = fake::Calls { post, poll };

// The client lane's control: doorbells go to the server's TLS buffer, and
// the probe reports hang-up once TLS closes.
fn control_transfer(bytes: *mut u8, length: usize, writing: bool, _: bool) -> Result<usize, c_int> {
    assert!(writing, "no read transaction reads the control");
    // SAFETY: the control lends the initialized bytes being written.
    let bytes = unsafe { slice::from_raw_parts(bytes, length) };
    wire(|w| {
        w.tls.extend(bytes);
        CHANGED.notify_all();
    });
    Ok(length)
}
fn control_poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    let closed = wire(|w| w.closed);
    Ok(if closed {
        (1, (libc::POLLIN | libc::POLLHUP) as c_int)
    } else {
        (0, 0)
    })
}
fn control_duplicate() -> Result<c_int, c_int> {
    unreachable!()
}
const CONTROL: crate::control_hooks::Peer = crate::control_hooks::Peer {
    transfer: control_transfer,
    poll: control_poll,
    duplicate: control_duplicate,
};

/// One client lane: its registered slab, uplink and request IDs. It plays
/// the reader's ReadState with the production verbs and uplink paths.
struct Client {
    control: Box<Control>,
    slab: Vec<u8>,
    lane: uplink::Lane,
    next: Cell<u64>,
    file: std::sync::Arc<Vec<u8>>,
    published: Cell<usize>,
    /// The lane's queue pair and the view its contexts lend it through.
    device: Box<Device>,
    view: crate::resources::Resources,
    /// The lane's fence, which a reader's worker holds and its link watch
    /// shares.
    fence: std::sync::Arc<crate::fence::Fence>,
    _clock: crate::clock_hooks::Armed,
}
impl Client {
    /// A client lane on this thread, whose clock is the wire's client clock.
    fn new(file: std::sync::Arc<Vec<u8>>) -> Box<Self> {
        let mut device = Device::with_calls(&CALLS, tag(10), tag(1), tag(2));
        let mut slab = vec![0; CLIENT_DATA + 2 * FRAME];
        let view = device.view(slab.as_mut_ptr(), slab.len(), CLIENT_DATA);
        Box::new(Self {
            control: control::create(crate::control_hooks::open(CONTROL)).unwrap(),
            slab,
            lane: uplink::Lane::default(),
            next: Cell::new(100),
            file,
            published: Cell::new(0),
            device,
            view,
            fence: std::sync::Arc::new(crate::fence::Fence::new()),
            _clock: crate::clock_hooks::arm(
                client_clock,
                Some(|| unreachable!("no proof on the model wire")),
            ),
        })
    }
    fn id(&self) -> u64 {
        self.next.set(self.next.get() + 1);
        self.next.get()
    }
    fn verbs(&self) -> verbs::Context {
        verbs::Context {
            // Posts and polls only read the view and the queues.
            native: ptr::from_ref(&self.view).cast_mut().cast(),
            send: (&raw const self.device.send).cast_mut().cast(),
            receive: (&raw const self.device.receive).cast_mut().cast(),
            slab: self.slab.as_ptr().cast_mut(),
            data: CLIENT_DATA,
            slab_bytes: self.slab.len(),
            slot: SLOT as u32,
            depth: 3,
            stop: ptr::null(),
            control: ptr::from_ref(self.control.as_ref()),
            fence: std::sync::Arc::as_ptr(&self.fence),
            posts: std::ptr::null(),
        }
    }
    fn context(&self) -> client_read::ReadContext {
        client_read::ReadContext {
            control: ClientContext {
                control: ptr::from_ref(self.control.as_ref()),
            },
            slab: self.slab.as_ptr().cast_mut(),
            slab_bytes: CLIENT_DATA,
            slot_bytes: SLOT as u32,
            maximum_retries: 3,
        }
    }
    /// A direct batch into fresh outputs, which must then hold the file.
    fn batch(&self, entries: &[ReadBatchEntry], set: u32, successor: &mut dyn Successor) -> c_int {
        let mut outputs: Vec<Vec<u8>> =
            entries.iter().map(|e| vec![0; e.length as usize]).collect();
        let pointers: Vec<*mut u8> = outputs.iter_mut().map(|o| o.as_mut_ptr()).collect();
        let banks: Vec<u32> = (0..entries.len() as u32).map(|i| set * 12 + i).collect();
        let mut phases = Default::default();
        let mut deliveries = Deliveries(vec![0; entries.len()]);
        // SAFETY: the client's slab, control and outputs outlive the read.
        let code = unsafe {
            client_read_batch::read(
                &self.context(),
                self,
                self.id(),
                entries,
                &banks,
                &pointers,
                &mut phases,
                successor,
                &mut deliveries,
            )
        };
        deliveries.check(code);
        if code == 0 {
            self.check(entries, &outputs);
        }
        code
    }
    /// A write of `bytes` at `offset` through the production client engine.
    fn write(&self, handle: u64, offset: usize, bytes: &[u8]) -> ClientResult {
        let extents = [protocol::WriteExtent {
            offset: offset as u64,
            length: bytes.len() as u64,
        }];
        self.write_ranges(handle, &extents, bytes)
    }
    /// A write of `bytes` into the file ranges `extents`, in order.
    fn write_ranges(
        &self,
        handle: u64,
        extents: &[protocol::WriteExtent],
        bytes: &[u8],
    ) -> ClientResult {
        let segments = [Segment {
            bytes: bytes.as_ptr(),
            length: bytes.len(),
        }];
        let doorbell = || self.id();
        let context = client_write::WriteContext {
            control: ClientContext {
                control: ptr::from_ref(self.control.as_ref()),
            },
            transport: self.verbs(),
            uplink: &self.lane,
            doorbell: &doorbell,
            maximum_retries: 3,
        };
        let id = self.id();
        // SAFETY: the client's slab, control and source outlive the write.
        unsafe {
            client_write::write(
                &context,
                id,
                handle,
                extents,
                segments.as_ptr(),
                1,
                bytes.len(),
            )
        }
    }
    fn check(&self, entries: &[ReadBatchEntry], outputs: &[Vec<u8>]) {
        for (entry, output) in entries.iter().zip(outputs) {
            let at = entry.offset as usize;
            assert_eq!(output[..], self.file[at..at + output.len()]);
        }
    }
}
impl ReadState for Client {
    fn ready(&self) -> c_int {
        // SAFETY: the client's context, live for the call.
        unsafe { verbs::ready(&self.verbs()) }
    }
    fn post(&self, id: u64, sequence: u64, bank: u32, slot: u32, lengths: &[u32]) -> c_int {
        // SAFETY: the client's slab stays registered through the transaction.
        unsafe { verbs::post_receives(&self.verbs(), id, sequence, bank, slot, lengths) }
    }
    fn poll_progress(
        &self,
        id: u64,
        sequence: u64,
        lengths: &[u32],
        progress: &mut verbs::ReceiveProgress,
        wait: bool,
        until: usize,
        slack: bool,
    ) -> c_int {
        // SAFETY: this thread is the client CQ's only consumer.
        unsafe {
            verbs::poll_receive_progress(
                &self.verbs(),
                id,
                sequence,
                lengths,
                progress,
                wait,
                until,
                slack,
            )
        }
    }
    fn uplink(&self, frame: &mut Uplink, starts: bool) -> c_int {
        // SAFETY: as above; the lane's send CQ has this one consumer.
        unsafe { uplink::send(&self.lane, &self.verbs(), frame, starts, || self.id()) }
    }
    fn publish(&self, bank: u32, offset: u64, length: u32) -> bool {
        let mut checked = 0;
        for slot in 0..3 {
            if checked == length as usize {
                break;
            }
            let at = (bank as usize * 3 + slot) * SLOT;
            let frame = &self.slab[at..at + SLOT];
            let bytes = u32_at(frame, 32) as usize;
            let logical = u64_at(frame, 24) as usize;
            assert_eq!(logical, offset as usize + checked);
            assert_eq!(frame[64..64 + bytes], self.file[logical..logical + bytes]);
            checked += bytes;
        }
        assert_eq!(checked, length as usize);
        self.published.set(self.published.get() + checked);
        true
    }
    // A failed lane keeps every bank until its QP retires.
    fn discard(&self, _: u32) {
        assert!(
            !self.control.transport_failed(),
            "a failed lane frees a bank"
        );
    }
    fn rearm(&self, _: &[u32]) -> bool {
        assert!(
            !self.control.transport_failed(),
            "a failed lane rearms a bank"
        );
        true
    }
}

/// Sends each queued batch as the successor of the one before, into the
/// other bank set: the model of the lane owner's successor chain.
struct Chain<'a> {
    client: &'a Client,
    queued: VecDeque<Vec<ReadBatchEntry>>,
    next: Option<Pending>,
    set: u32,
    /// Retire each successor's receives through early progress before its
    /// owner runs, as the lane owner of the transaction ahead does.
    progress: bool,
}
impl<'a> Chain<'a> {
    fn new(client: &'a Client, queued: Vec<Vec<ReadBatchEntry>>) -> Self {
        Self {
            client,
            queued: queued.into(),
            next: None,
            set: 0,
            progress: false,
        }
    }
}
impl Successor for Chain<'_> {
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int> {
        let client = self.client;
        if self.next.as_ref().is_none() {
            let Some(entries) = self.queued.pop_front() else {
                return Ok(());
            };
            self.set ^= 1;
            let mut banks = [0; 12];
            for (index, bank) in banks.iter_mut().enumerate() {
                *bank = self.set * 12 + index as u32;
            }
            self.next = Some(Pending {
                id: client.id(),
                entries,
                banks,
                phases: Default::default(),
                received: 0,
                receive: Default::default(),
                sent: false,
                posted: false,
                refusal: 0,
            });
        }
        let pending = self.next.as_mut().unwrap();
        if pending.sent {
            return Ok(());
        }
        // SAFETY: the chain's client owns the lane and both bank sets.
        match unsafe {
            client_read_batch::request(&client.context(), client, pending, follows, remaining)
        } {
            0 => Ok(()),
            error => Err(error),
        }
    }
    fn post_first(&mut self) -> Result<(), c_int> {
        match &mut self.next {
            Some(pending) if pending.sent && !pending.posted => {
                // SAFETY: every receive of the pass ahead retired.
                match unsafe {
                    client_read_batch::post_first(&self.client.context(), self.client, pending)
                } {
                    0 => Ok(()),
                    error => Err(error),
                }
            }
            _ => Ok(()),
        }
    }
    fn absorb(&mut self) -> Result<(), c_int> {
        let client = self.client;
        match &mut self.next {
            // SAFETY: as above; its frames land before the retried suffix.
            Some(pending) => match unsafe {
                client_read_batch::absorb(&client.context(), client, pending, || client.id())
            } {
                0 => Ok(()),
                error => Err(error),
            },
            None => Ok(()),
        }
    }
}
impl Chain<'_> {
    /// Finishes each successor in turn, as the next lane owner does;
    /// returns the first failure.
    fn drain(&mut self) -> c_int {
        while let Some(mut pending) = self.next.take() {
            let mut outputs: Vec<Vec<u8>> = pending
                .entries
                .iter()
                .map(|e| vec![0; e.length as usize])
                .collect();
            let pointers: Vec<*mut u8> = outputs.iter_mut().map(|o| o.as_mut_ptr()).collect();
            let client = self.client;
            let started = Instant::now();
            while self.progress
                && pending.refusal == 0
                && pending.received < pending.entries.len().min(3)
            {
                // SAFETY: as in request(): one poll, no wait.
                let code =
                    unsafe { client_read_batch::progress(&client.context(), client, &mut pending) };
                if code != 0 {
                    return code;
                }
                assert!(started.elapsed() < Duration::from_secs(30));
                std::thread::yield_now();
            }
            let mut deliveries = Deliveries(vec![0; pending.entries.len()]);
            // SAFETY: as in request(); the outputs outlive the call.
            let code = unsafe {
                client_read_batch::finish(
                    &client.context(),
                    client,
                    &mut pending,
                    &pointers,
                    self,
                    &mut deliveries,
                )
            };
            deliveries.check(code);
            if code != 0 {
                return code;
            }
            client.check(&pending.entries, &outputs);
        }
        0
    }
}

/// How often the engine delivered each entry of one transaction.
struct Deliveries(Vec<u32>);
impl Delivery for Deliveries {
    fn delivered(&mut self, first: usize, end: usize) {
        for count in &mut self.0[first..end] {
            *count += 1;
        }
    }
}
impl Deliveries {
    /// Every entry once after a success, and none twice whatever happened.
    fn check(&self, code: c_int) {
        assert!(self.0.iter().all(|&count| count <= 1), "{:?}", self.0);
        if code == 0 {
            assert!(self.0.iter().all(|&count| count == 1), "{:?}", self.0);
        }
    }
}

struct Share {
    _file: file_hooks::Installed,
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
    let server = server();
    let r = prepare(&server, striped, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.session.filesystem.clone().unwrap()
    };
    let name = format!("rotorfs-wire-{}-{name}", std::process::id());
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
    Share {
        _file: claim_file(&path),
        server,
        r,
        fs,
        handle,
        writer,
        path,
    }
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
/// Closes TLS when the server lane returns, however it returns.
struct Closing;
impl Drop for Closing {
    fn drop(&mut self) {
        wire(|w| w.closed = true);
        CHANGED.notify_all();
    }
}
/// Runs one connection's server lane, U posted as after its proof, until
/// its TLS channel closes or it ends the lane; returns the loop's result.
fn serve(lent: Lent<'_>) -> c_int {
    serve_as(lent, false, true)
}
/// As serve(), as the primary or as the share's first auxiliary lane, with
/// the serving Mac's fastReads setting on or off.
fn serve_as(lent: Lent<'_>, auxiliary: bool, fast_reads: bool) -> c_int {
    let share = lent.share();
    let _closing = Closing;
    LANE.set(true);
    wire(|w| w.fast_reads_off = !fast_reads);
    let mut slab = vec![0_u8; SERVER_DATA + 2 * FRAME];
    let mut staging = vec![0_u8; 3 * PAYLOAD];
    wire(|w| w.server_slab = slab.as_mut_ptr().expose_provenance());
    let mut device = Device::with_calls(&CALLS, tag(11), tag(3), tag(4));
    let view = resources::Resources {
        staging: staging.as_mut_ptr().cast(),
        staging_bytes: staging.len(),
        ..device.view(slab.as_mut_ptr(), slab.len(), SERVER_DATA)
    };
    let transport = projection(tag(11), &OPERATIONS);
    // SAFETY: the device's live memory region and fence, and the static
    // operation table.
    let lane = unsafe { LaneContexts::new(&view, &transport, &device.fence, 0, 0) };
    let verbs = lane.verbs();
    // SAFETY: the slab outlives the lane, which owns this QP's receives.
    unsafe { crate::server_uplink::post(&verbs) }.unwrap();
    let context = server_operations::Context {
        native: transport.native,
        io: transport.operations,
        read: &lane.read,
        write: &lane.write,
        verbs: &verbs,
        timeout: 10.,
        writable: true,
        bulk_tcp: false,
        auxiliary,
        lanes: 0,
        lane: 0,
    };
    let role = if auxiliary {
        Role::Lane(share.r, 0)
    } else {
        Role::Primary(share.r)
    };
    // SAFETY: every table, context and slab stays live through the loop.
    unsafe { server_operations::run(&context, &share.fs, &share.server, role) }
}
/// A fresh wire at the given clocks; the returned guard serializes tests.
fn connect(now: f64) -> std::sync::MutexGuard<'static, ()> {
    let serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    rewire(now);
    serial
}
/// A fresh wire for the next connection of a test that holds the guard.
fn rewire(now: f64) {
    *WIRE.lock().unwrap_or_else(|e| e.into_inner()) = Some(Wire {
        client_now: now,
        server_now: now,
        started: Some(Instant::now()),
        ..Wire::default()
    });
}
/// Waits until the server keeps warm after its last frame or doorbell, which
/// the caller has already seen. Each idle() sets its keep-warm deadline from
/// the server's clock as it starts, so a clock jump made before that only
/// moves the deadline. A quiet TLS check made after this call starts comes
/// from the idle() that has already set it.
fn keeping_warm() {
    let checks = wire(|w| w.quiet_checks);
    until("the server keeping warm", |w| w.quiet_checks > checks);
}
/// A step boundary (S0): the client's RQ is empty and the server's holds U
/// alone, with nothing held or unpolled on either side.
fn settle() {
    until("S0 at a step boundary", |w| {
        let server = &w.ends[SERVER];
        let client = &w.ends[CLIENT];
        server.rq.len() == 1
            && server.rq[0].id == protocol::TLShareUplinkWorkID as u64
            && client.rq.is_empty()
            && server.held.is_empty()
            && client.held.is_empty()
            && server.receives.is_empty()
            && client.receives.is_empty()
            && server.sends.is_empty()
            && client.sends.is_empty()
    });
}
fn entry(handle: u64, offset: usize, length: usize) -> ReadBatchEntry {
    ReadBatchEntry {
        handle,
        offset: offset as u64,
        length: length as u32,
    }
}
fn kinds(from: usize) -> Vec<u32> {
    wire(|w| w.uplinks[from..].iter().map(|u| u.kind).collect())
}
fn file() -> std::sync::Arc<Vec<u8>> {
    std::sync::Arc::new((0..FILE).map(pattern).collect())
}

#[test]
fn wire_serves_batches_retries_chains_reads_and_refusals() {
    let _serial = connect(1000.);
    let file = file();
    let s = share("serve", &file);
    let h = s.handle;
    let client = Client::new(file.clone());
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        // One batch: its first step rings the doorbell first.
        let entries = [
            entry(h, 5, 1),
            entry(h, 4096, 4096),
            entry(h, 70_000, 16384),
            entry(h, 3 * PAYLOAD, PAYLOAD),
            entry(h, 9 * PAYLOAD - 17, 17),
        ];
        assert_eq!(client.batch(&entries, 0, &mut ()), 0);
        settle();
        assert_eq!(
            kinds(0),
            [protocol::TLShareUplinkBatch, protocol::TLShareUplinkReadAck]
        );
        // A damaged frame: the client retries the suffix from it.
        let entries: Vec<_> = (0..6).map(|i| entry(h, i * 100_000, 5000)).collect();
        let before = wire(|w| {
            w.corrupt = Some((client.next.get() + 1, 4));
            w.uplinks.len()
        });
        assert_eq!(client.batch(&entries, 0, &mut ()), 0);
        settle();
        wire(|w| {
            let acks: Vec<_> = w.uplinks[before + 1..]
                .iter()
                .map(|u| (u.ack_next, u.ack_status))
                .collect();
            assert_eq!(acks, [(4, libc::EBADMSG as u32), (6, 0)]);
        });
        // Five successors, each sent behind its predecessor before that
        // one's ACK.
        let before = wire(|w| w.uplinks.len());
        let mut chain = Chain::new(
            &client,
            (1..=5)
                .map(|n| {
                    (0..n * 2)
                        .map(|i| entry(h, (n * 20 + i) * 65536, 4096 * n))
                        .collect()
                })
                .collect(),
        );
        let first: Vec<_> = (0..12).map(|i| entry(h, i * 131072, 8192)).collect();
        assert_eq!(client.batch(&first, 0, &mut chain), 0);
        assert_eq!(chain.drain(), 0);
        settle();
        let (batch, ack) = (protocol::TLShareUplinkBatch, protocol::TLShareUplinkReadAck);
        let mut expected = vec![batch];
        for _ in 0..5 {
            expected.extend([batch, ack]);
        }
        expected.push(ack);
        assert_eq!(kinds(before), expected);
        // Each successor names the transaction it follows.
        wire(|w| {
            let requests: Vec<_> = w.uplinks[before..]
                .iter()
                .filter(|u| u.kind == batch)
                .map(|u| (u.request, u.ack_request))
                .collect();
            for pair in requests.windows(2) {
                assert_eq!(pair[1].1, pair[0].0);
            }
        });
        // A successor the server refuses: its refusal frames fill its first
        // group, and the lane goes back to idle.
        let mut chain = Chain::new(
            &client,
            vec![
                vec![entry(h, 0, 4096)],
                vec![entry(999, 0, 4096), entry(h, 1, 1)],
            ],
        );
        assert_eq!(client.batch(&[entry(h, 8192, 100)], 0, &mut chain), 0);
        assert_eq!(chain.drain(), libc::EBADF);
        settle();
        // A refused standalone batch; the idle lane then serves the next.
        assert_eq!(client.batch(&[entry(999, 0, 1)], 0, &mut ()), libc::EBADF);
        settle();
        assert_eq!(client.batch(&[entry(h, 0, 1)], 0, &mut ()), 0);
        settle();
        // A two-window READ with a damaged frame in its second window.
        wire(|w| w.corrupt = Some((client.next.get() + 1, 14)));
        let banks: Vec<u32> = (0..8).collect();
        let before = wire(|w| w.uplinks.len());
        // SAFETY: the client's slab and control outlive the read.
        let code = unsafe {
            client_read::read(&client.context(), &*client, client.id(), h, 0, FILE, &banks)
        };
        assert_eq!(code, 0);
        assert_eq!(client.published.get(), FILE);
        settle();
        wire(|w| {
            let acks: Vec<_> = w.uplinks[before + 1..]
                .iter()
                .map(|u| (u.ack_next, u.ack_status))
                .collect();
            assert_eq!(acks, [(12, 0), (12, libc::EBADMSG as u32), (24, 0)]);
        });
        // Refused READs: an unknown handle, and a range past the end.
        for (handle, offset, expected) in [(999, 0, libc::EBADF), (h, FILE - 1, libc::EIO)] {
            // SAFETY: as above.
            let code = unsafe {
                client_read::read(
                    &client.context(),
                    &*client,
                    client.id(),
                    handle,
                    offset as u64,
                    2 * PAYLOAD,
                    &banks[..1],
                )
            };
            assert_eq!(code, expected as c_int);
            settle();
        }
        // Revoked admission is refused with EACCES, and that ends the lane.
        s.server.lock().resolve_mut(s.r).unwrap().connected = false;
        assert_eq!(client.batch(&[entry(h, 0, 1)], 0, &mut ()), libc::EACCES);
        assert_eq!(server.join().unwrap(), -1);
    });
    wire(|w| {
        assert_eq!(w.tls_writes, 0, "no uplink step answers on TLS");
        assert!(w.tls.is_empty() && w.doorbells == 1);
        assert!(
            w.events.iter().all(|e| !e.starts_with("failure")),
            "{:?}",
            w.events
        );
    });
    assert!(!client.control.transport_failed());
}

/// The uplink frames since `from` as (kind, request, follows or acked, next,
/// status).
fn frames_since(from: usize) -> Vec<(u32, u64, u64, u64, u32)> {
    wire(|w| {
        w.uplinks[from..]
            .iter()
            .map(|u| (u.kind, u.request, u.ack_request, u.ack_next, u.ack_status))
            .collect()
    })
}
/// `count` entries of the wire file from `at`, each of a different length.
fn entries(h: u64, at: usize, count: usize) -> Vec<ReadBatchEntry> {
    (0..count)
        .map(|i| entry(h, at + i * 70_000, [PAYLOAD, 4096, 17][i % 3]))
        .collect()
}

#[test]
fn wire_chains_send_each_successor_before_its_predecessor_ack() {
    let file = file();
    let (batch, ack) = (protocol::TLShareUplinkBatch, protocol::TLShareUplinkReadAck);
    for fast_reads in [false, true] {
        let _serial = connect(1000.);
        let s = share("chains", &file);
        let h = s.handle;
        let client = Client::new(file.clone());
        std::thread::scope(|scope| {
            let lent = Lent(&s);
            let server = scope.spawn(move || serve_as(lent, false, fast_reads));
            // Chains of 1, 2, 3, 4 and 12 entries: each successor goes once
            // its predecessor was accepted and at most three of its frames are
            // left to land, before that one's ACK.
            for count in [1, 2, 3, 4, 12] {
                let before = wire(|w| w.uplinks.len());
                let mut chain = Chain::new(
                    &client,
                    (1..=4).map(|k| entries(h, k * 1_000_000, count)).collect(),
                );
                assert_eq!(client.batch(&entries(h, 0, count), 0, &mut chain), 0);
                assert_eq!(chain.drain(), 0, "{count}");
                settle();
                let kinds: Vec<_> = frames_since(before).iter().map(|f| f.0).collect();
                let mut expected = vec![batch];
                for _ in 0..4 {
                    expected.extend([batch, ack]);
                }
                expected.push(ack);
                assert_eq!(kinds, expected, "{count} fast reads {fast_reads}");
            }
            // A promoted successor whose only group early progress already
            // retired: its own successor's first group is posted before its
            // BATCH is sent.
            let before = wire(|w| (w.uplinks.len(), w.order.len()));
            let mut chain = Chain::new(&client, vec![entries(h, 0, 3), entries(h, 5_000_000, 2)]);
            chain.progress = true;
            assert_eq!(client.batch(&entries(h, 9_000_000, 12), 0, &mut chain), 0);
            assert_eq!(chain.drain(), 0);
            settle();
            wire(|w| {
                let successors = &w.successors[w.successors.len() - 2..];
                let order = &w.order[before.1..];
                let posted = order.iter().position(|&o| o == (true, successors[1]));
                let sent = order.iter().position(|&o| o == (false, successors[1]));
                assert!(posted.unwrap() < sent.unwrap(), "{order:?}");
            });
            wire(|w| w.closed = true);
            CHANGED.notify_all();
            assert_eq!(server.join().unwrap(), -1);
        });
        wire(|w| {
            assert!(
                w.events.iter().all(|e| !e.starts_with("failure")),
                "{:?}",
                w.events
            )
        });
    }
}

#[test]
fn wire_failed_passes_absorb_and_resend_their_successor() {
    let file = file();
    let (batch, ack, bad) = (
        protocol::TLShareUplinkBatch,
        protocol::TLShareUplinkReadAck,
        libc::EBADMSG as u32,
    );
    let _serial = connect(1000.);
    let s = share("absorb", &file);
    let h = s.handle;
    let client = Client::new(file.clone());
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        // A damaged frame in the batch's final group, with its successor
        // sent: the client absorbs the successor's first group, retries the
        // suffix and sends the successor again under a new request ID. In a
        // trickle, the absorbed group's frames land one at a time, and the
        // whole group is absorbed before the suffix is posted behind it.
        for (successor, trickle) in [(1, false), (2, false), (6, false), (2, true), (6, true)] {
            let before = wire(|w| w.uplinks.len());
            let id = client.next.get() + 1;
            wire(|w| {
                w.corrupt = Some((id, 10));
                w.trickle = trickle;
            });
            let mut chain = Chain::new(&client, vec![entries(h, 2_000_000, successor)]);
            assert_eq!(client.batch(&entries(h, 0, 12), 0, &mut chain), 0);
            assert_eq!(chain.drain(), 0);
            settle();
            let frames = frames_since(before);
            let kinds: Vec<_> = frames.iter().map(|f| (f.0, f.3, f.4)).collect();
            assert_eq!(
                kinds,
                [
                    (batch, 0, 0),
                    (batch, 0, 0),
                    (ack, 10, bad),
                    (batch, 0, 0),
                    (ack, 12, 0),
                    (ack, successor as u64, 0)
                ]
            );
            // Both successor BATCHes follow the batch; the resend's ID is new.
            assert_eq!((frames[1].2, frames[3].2), (id, id));
            assert!(frames[3].1 > frames[1].1);
            assert_eq!(frames[5].2, frames[3].1);
            // The dropped successor's first group was sent, and only that.
            let dropped = wire(|w| w.frames.iter().filter(|f| f.0 == frames[1].1).count());
            assert_eq!(dropped, successor.min(3));
            wire(|w| w.trickle = false);
        }
        // A damaged frame in the first group: the pass fails before any
        // successor is due, so the successor goes in the retry pass.
        let before = wire(|w| w.uplinks.len());
        wire(|w| w.corrupt = Some((client.next.get() + 1, 1)));
        let mut chain = Chain::new(&client, vec![entries(h, 2_000_000, 4)]);
        assert_eq!(client.batch(&entries(h, 0, 12), 0, &mut chain), 0);
        assert_eq!(chain.drain(), 0);
        settle();
        let kinds: Vec<_> = frames_since(before)
            .iter()
            .map(|f| (f.0, f.3, f.4))
            .collect();
        assert_eq!(
            kinds,
            [
                (batch, 0, 0),
                (ack, 1, bad),
                (batch, 0, 0),
                (ack, 12, 0),
                (ack, 4, 0)
            ]
        );
        // A promoted successor damaged at entry 0 or 1 retries itself, with
        // its own successor absorbed and resent when that one went already.
        for (frame, count) in [(0, 6), (1, 6), (0, 2), (1, 2)] {
            let before = wire(|w| (w.uplinks.len(), w.successors.len()));
            wire(|w| w.corrupt_successor = Some((before.1, frame)));
            let mut chain = Chain::new(
                &client,
                vec![entries(h, 3_000_000, count), entries(h, 4_000_000, 3)],
            );
            assert_eq!(client.batch(&entries(h, 0, 5), 0, &mut chain), 0);
            assert_eq!(chain.drain(), 0, "{frame} {count}");
            settle();
            let acks: Vec<_> = frames_since(before.0)
                .iter()
                .filter(|f| f.0 == ack)
                .map(|f| (f.3, f.4))
                .collect();
            assert_eq!(
                acks,
                [(5, 0), (frame, bad), (count as u64, 0), (3, 0)],
                "{frame} {count}"
            );
        }
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
    wire(|w| assert!(w.events.iter().all(|e| !e.starts_with("failure"))));
    assert!(!client.control.transport_failed());
}

#[test]
fn wire_refused_batches_fail_the_session_and_leave_the_lane_idle() {
    let file = file();
    // In a trickle, the refusal frames land one at a time: the client
    // retires the whole refused group before it returns.
    for (refused, trickle) in [(1, false), (2, false), (1, true), (2, true)] {
        let _serial = connect(1000.);
        let s = share("refused", &file);
        let h = s.handle;
        let client = Client::new(file.clone());
        std::thread::scope(|scope| {
            let lent = Lent(&s);
            let server = scope.spawn(move || serve(lent));
            // The nth ReadBatch preflight refuses with EBADF.
            wire(|w| {
                w.inject = std::iter::repeat_n(0, refused - 1)
                    .chain([libc::EBADF])
                    .collect();
                w.trickle = trickle;
            });
            let mut chain = Chain::new(&client, vec![entries(h, 2_000_000, 4)]);
            let code = client.batch(&entries(h, 0, 4), 0, &mut chain);
            if refused == 1 {
                // A refused batch was never accepted: nothing went behind it.
                assert_eq!(code, libc::EBADF);
                assert!(chain.next.is_none());
            } else {
                assert_eq!(code, 0);
                assert_eq!(chain.drain(), libc::EBADF);
            }
            settle();
            // The lane is idle: it serves the next batch.
            assert_eq!(client.batch(&entries(h, 0, 2), 0, &mut ()), 0);
            settle();
            wire(|w| w.closed = true);
            CHANGED.notify_all();
            assert_eq!(server.join().unwrap(), -1);
        });
        wire(|w| assert!(w.events.iter().all(|e| !e.starts_with("failure"))));
    }
}

/// A client lane whose link the watcher reports lost after a served READ,
/// as IOKit ends its device's peer interface, posts nothing more: its next
/// stream fails its check and answers EIO, and its direct batch and write
/// fail on their first post, so no receive, uplink frame or data SEND
/// reaches the wire and the server stays idle until TLS ends.
#[test]
fn wire_a_lane_whose_link_is_lost_posts_nothing_and_its_reads_answer_eio() {
    let file = file();
    let _serial = connect(1000.);
    let s = share("fenced", &file);
    let h = s.handle;
    let client = Client::new(file.clone());
    crate::iokit_hooks::interface(b"rdma_test70", 370);
    let _watched = crate::link_watch::watch(b"rdma_test70", &client.fence);
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        let banks: Vec<u32> = (0..8).collect();
        // SAFETY: the client's slab and control outlive the read.
        let code = unsafe {
            client_read::read(&client.context(), &*client, client.id(), h, 0, FILE, &banks)
        };
        assert_eq!(code, 0);
        settle();
        assert_eq!(crate::iokit_hooks::end(Some(370)), 0);
        assert!(client.fence.is_set());
        let before = wire(|w| (w.order.len(), w.uplinks.len(), w.messages));
        // SAFETY: as above.
        let code = unsafe {
            client_read::read(&client.context(), &*client, client.id(), h, 0, FILE, &banks)
        };
        assert_eq!(code, libc::EIO);
        assert_eq!(client.batch(&[entry(h, 0, 4096)], 0, &mut ()), libc::EIO);
        let written = client.write(h, 0, &file[..4096]);
        assert_ne!(written.error, 0);
        wire(|w| {
            assert_eq!((w.order.len(), w.uplinks.len(), w.messages), before);
            assert!(w.ends[CLIENT].rq.is_empty() && w.ends[CLIENT].held.is_empty());
        });
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
    wire(|w| assert!(w.events.iter().all(|e| !e.starts_with("failure"))));
}

#[test]
fn wire_a_revoked_successor_found_by_absorb_fails_the_batch_ahead() {
    // The batch's final group is damaged and its successor's preflight
    // finds admission revoked: the client absorbs the successor's refusal
    // and fails the batch with EACCES, sending no retry ACK to a lane that
    // is ending.
    let file = file();
    let _serial = connect(1000.);
    let s = share("revoked", &file);
    let h = s.handle;
    let client = Client::new(file.clone());
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        let id = client.next.get() + 1;
        wire(|w| {
            w.corrupt = Some((id, 10));
            w.inject = [0, libc::EACCES].into();
        });
        let mut chain = Chain::new(&client, vec![entries(h, 2_000_000, 4)]);
        assert_eq!(
            client.batch(&entries(h, 0, 12), 0, &mut chain),
            libc::EACCES
        );
        let successor = chain.next.as_ref().unwrap();
        assert_eq!(successor.refusal, libc::EACCES);
        wire(|w| {
            assert_eq!(w.successors, [successor.id]);
            assert!(
                w.uplinks
                    .iter()
                    .all(|u| u.kind as u64 != protocol::TLShareUplinkReadAck as u64),
                "no READ_ACK of the batch"
            );
            w.closed = true;
        });
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
}

#[test]
fn wire_loss_and_tls_eof_fail_within_the_control_liveness() {
    let file = file();
    // A lost BATCH: the client fails when the control ends, long before its
    // CQ deadline (the clocks never move), and the server, which never saw
    // the frame, stays idle until that EOF.
    {
        let _serial = connect(1000.);
        let s = share("lost", &file);
        let client = Client::new(file.clone());
        std::thread::scope(|scope| {
            let lent = Lent(&s);
            let server = scope.spawn(move || serve(lent));
            wire(|w| w.lose = true);
            let closer = scope.spawn(|| {
                until("the lost frame", |w| w.lost == 1);
                wire(|w| w.closed = true);
                CHANGED.notify_all();
            });
            assert_eq!(
                client.batch(&[entry(s.handle, 0, 4096)], 0, &mut ()),
                libc::EIO
            );
            closer.join().unwrap();
            assert_eq!(server.join().unwrap(), -1);
        });
        assert!(client.control.transport_failed());
        wire(|w| assert!(w.frames.is_empty() && w.uplinks.is_empty()));
    }
    // A lost successor BATCH: the server finds the next frame, the ACK of
    // the transaction ahead, out of sequence and ends the lane; that
    // transaction had all its frames, and the successor fails with the lane.
    let _serial = connect(1000.);
    let s = share("lost-successor", &file);
    let client = Client::new(file.clone());
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        wire(|w| w.lose_successor = true);
        let mut chain = Chain::new(&client, vec![vec![entry(s.handle, 0, 4096)]]);
        let first: Vec<_> = (0..4).map(|i| entry(s.handle, i * 8192, 100)).collect();
        assert_eq!(client.batch(&first, 0, &mut chain), 0);
        assert_eq!(chain.drain(), libc::EIO);
        assert_eq!(server.join().unwrap(), -1);
        wire(|w| {
            assert_eq!(w.lost, 1);
            let failure = format!("failure read_uplink {}", libc::EPROTO);
            assert!(w.events.contains(&failure), "{:?}", w.events);
        });
    });
    assert!(client.control.transport_failed());
}

#[test]
fn wire_tls_eof_during_a_successor_ends_both_ends() {
    let file = file();
    // TLS closes, a doorbell still unread, as the successor's BATCH lands,
    // as its first frame lands, or after the ACK of the transaction ahead,
    // and nothing held moves again: both ends find the EOF through their
    // liveness checks, without waiting for their deadlines (the clocks never
    // move). The client keeps every bank (its discard and rearm assert).
    for step in [Step::Successor, Step::First, Step::Ack] {
        for count in [1, 4, 12] {
            let _serial = connect(1000.);
            let s = share("eof", &file);
            let client = Client::new(file.clone());
            std::thread::scope(|scope| {
                let lent = Lent(&s);
                let server = scope.spawn(move || serve(lent));
                wire(|w| w.close_at = Some(step));
                let successor: Vec<_> = (0..count)
                    .map(|i| entry(s.handle, 65536 * i, 4096))
                    .collect();
                let mut chain = Chain::new(&client, vec![successor, vec![entry(s.handle, 1, 9)]]);
                let first: Vec<_> = (0..count)
                    .map(|i| entry(s.handle, 8192 + 65536 * i, 100))
                    .collect();
                let code = client.batch(&first, 0, &mut chain);
                let code = if code == 0 { chain.drain() } else { code };
                // The client fails as the lane is lost: EIO from a receive
                // wait or an ACK, ECONNRESET from a BATCH's send.
                assert!(
                    code == libc::EIO || code == libc::ECONNRESET,
                    "{step:?} {count}: {code}"
                );
                assert!(client.control.transport_failed(), "{step:?} {count}");
                assert_eq!(server.join().unwrap(), -1, "{step:?} {count}");
                wire(|w| {
                    assert!(w.closed && w.close_at.is_none(), "{step:?}");
                    // The one transaction the lane was serving fails with it.
                    let failures: Vec<_> = w
                        .events
                        .iter()
                        .filter(|e| e.starts_with("failure"))
                        .collect();
                    let lost = format!(" {}", libc::ECONNRESET);
                    assert!(
                        failures.len() == 1 && failures[0].ends_with(&lost),
                        "{step:?} {count}: {failures:?}"
                    );
                });
            });
        }
    }
}

#[test]
fn wire_lane_reads_fast_reads_at_most_once_a_second() {
    let file = file();
    let _serial = connect(1000.);
    let s = share("fast-reads", &file);
    let client = Client::new(file.clone());
    let entries: Vec<_> = (0..12)
        .map(|i| entry(s.handle, i * 100_000, 5000))
        .collect();
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve_as(lent, false, false));
        let step = || {
            assert_eq!(client.batch(&entries, 0, &mut ()), 0);
            settle();
        };
        let helped = HELPED.load(Relaxed);
        // The idle lane reads the setting as it takes a transaction: off, so
        // the lane thread prepares every message itself.
        step();
        assert_eq!(wire(|w| w.fast_reads_reads), 1);
        // Turned on within the second, the next transaction keeps the value
        // read. The server stays warm on its clock.
        keeping_warm();
        wire(|w| {
            w.fast_reads_off = false;
            w.server_now += 0.6;
        });
        step();
        assert_eq!(wire(|w| w.fast_reads_reads), 1);
        assert_eq!(HELPED.load(Relaxed), helped);
        // A second after that read, the next transaction reads it again, and
        // its helpers prepare messages: the lane thread's preads wait for one
        // of theirs.
        keeping_warm();
        wire(|w| w.server_now += 0.6);
        AWAIT_HELPED.store(helped + 1, Relaxed);
        step();
        AWAIT_HELPED.store(0, Relaxed);
        assert_eq!(wire(|w| w.fast_reads_reads), 2);
        assert!(HELPED.load(Relaxed) > helped);
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
}

#[test]
fn wire_cold_wake_with_and_without_a_doorbell() {
    let file = file();
    let _serial = connect(1000.);
    let s = share("wake", &file);
    let client = Client::new(file.clone());
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        let step = || assert_eq!(client.batch(&[entry(s.handle, 0, 4096)], 0, &mut ()), 0);
        step();
        settle();
        until("the first doorbell read", |w| w.doorbells == 1);
        // The server's keep-warm ends and it sleeps on TLS. A client idle
        // past the doorbell interval rings, and TLS wakes the server.
        keeping_warm();
        wire(|w| w.server_now += 2.);
        until("the server asleep on TLS", |w| w.slices > 0);
        wire(|w| w.client_now += 1.);
        step();
        settle();
        until("the second doorbell read", |w| w.doorbells == 2);
        // A client that still counts itself warm does not ring: the frame
        // waits in U until the sleeping server polls it, once per slice.
        keeping_warm();
        wire(|w| {
            w.server_now += 2.;
            w.slices = 0;
        });
        until("the server asleep on TLS", |w| w.slices > 0);
        wire(|w| w.client_now += 0.4);
        step();
        settle();
        assert_eq!(wire(|w| w.doorbells), 2);
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
}

/// (kind, next, status, flags) of each downlink frame since `from`.
fn answers(from: usize) -> Vec<(u32, u64, u32, u32)> {
    wire(|w| {
        w.downlinks[from..]
            .iter()
            .map(|d| (d.kind, d.next, d.status, d.flags))
            .collect()
    })
}
fn rewritten(position: usize) -> u8 {
    pattern(position) ^ 0x5a
}
const ACK: u32 = protocol::TLShareDownlinkWindowAck;
const FINAL: u32 = protocol::TLShareDownlinkFinal;

#[test]
fn wire_writes_windows_retries_partials_and_refusals() {
    let _serial = connect(1000.);
    let file = file();
    let s = share("writes", &file);
    let client = Client::new(file.clone());
    let source = |at: usize, n: usize| (at..at + n).map(rewritten).collect::<Vec<_>>();
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        // A refused write (a read-only handle) of 13 data messages behind
        // its table: the server absorbs exactly the client's first window,
        // answers, and the lane goes on to serve a batch. The first step
        // rings the doorbell.
        let (answered, delivered) = wire(|w| (w.downlinks.len(), w.messages));
        let r = client.write(s.handle, 0, &source(0, 13 * PAYLOAD - 9));
        assert!(r.error == libc::EACCES && r.refused_before_data && !r.terminal);
        settle();
        let refused = protocol::TLShareDownlinkRefused as u32;
        assert_eq!(
            answers(answered),
            [(FINAL, 0, libc::EACCES as u32, refused)]
        );
        assert_eq!(wire(|w| w.messages) - delivered, 12);
        assert_eq!(client.batch(&[entry(s.handle, 5, 4096)], 0, &mut ()), 0);
        settle();
        // A single-message write past the end of the file.
        let answered = wire(|w| w.downlinks.len());
        let r = client.write(s.writer, FILE, &source(FILE, 4096));
        assert!(r.error == 0 && !r.terminal);
        assert_eq!(Response(r.response).u64(48), (FILE + 4096) as u64);
        settle();
        assert_eq!(answers(answered), [(FINAL, 0, 0, 0)]);
        // A file error mid-window: the window drains, the FINAL carries the
        // written prefix, and the lane goes on.
        let at = FILE + 4096;
        wire(|w| w.full_at = Some((at + 5 * PAYLOAD + 100) as u64));
        let (answered, delivered) = wire(|w| (w.downlinks.len(), w.messages));
        let r = client.write(s.writer, at, &source(at, 13 * PAYLOAD));
        assert!(r.error == libc::ENOSPC && r.has_partial && !r.terminal);
        assert_eq!(Response(r.response).transferred(), 5 * PAYLOAD as u64 + 100);
        settle();
        assert_eq!(answers(answered), [(FINAL, 0, libc::ENOSPC as u32, 0)]);
        assert_eq!(wire(|w| w.messages) - delivered, 12);
        wire(|w| w.full_at = None);
        assert_eq!(client.batch(&[entry(s.handle, 5, 4096)], 0, &mut ()), 0);
        settle();
        // Thirty data messages behind the table, over three windows, a
        // damaged message in the second: the server asks for it again, and
        // nothing is lost.
        let at = FILE + 20 * PAYLOAD;
        let answered = wire(|w| {
            w.corrupt_write = Some((client.next.get() + 1, 14));
            w.downlinks.len()
        });
        let length = 30 * PAYLOAD - 11;
        let r = client.write(s.writer, at, &source(at, length));
        assert!(r.error == 0 && !r.terminal);
        let response = Response(r.response);
        assert_eq!(response.transferred(), length as u64);
        assert_eq!(response.u64(48), (at + length) as u64);
        settle();
        assert_eq!(
            answers(answered),
            [
                (ACK, 12, 0, 0),
                (ACK, 14, libc::EBADMSG as u32, 0),
                (ACK, 24, 0, 0),
                (FINAL, 0, 0, 0)
            ]
        );
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
    let written = std::fs::read(&s.path).unwrap();
    assert_eq!(written.len(), FILE + 50 * PAYLOAD - 11);
    assert_eq!(written[..FILE], file[..]);
    let checked = |from: usize, to: usize| (from..to).all(|i| written[i] == rewritten(i));
    assert!(checked(FILE, FILE + 4096 + 5 * PAYLOAD + 100));
    assert!(
        written[FILE + 4096 + 5 * PAYLOAD + 100..FILE + 20 * PAYLOAD]
            .iter()
            .all(|&b| b == 0)
    );
    assert!(checked(FILE + 20 * PAYLOAD, written.len()));
    wire(|w| {
        assert_eq!(w.tls_writes, 0, "no uplink step answers on TLS");
        assert!(w.tls.is_empty() && w.doorbells == 1);
        assert!(w.events.iter().all(|e| !e.starts_with("failure")));
    });
    assert!(!client.control.transport_failed());
}

#[test]
fn wire_writes_scattered_ranges_in_one_transaction() {
    let _serial = connect(1000.);
    let file = file();
    let s = share("ranges", &file);
    let client = Client::new(file.clone());
    // Out of file order, inside and past the end, one range crossing both
    // data payload boundaries and one a single byte.
    let ranges = [
        (FILE + 3 * PAYLOAD, 16384),
        (100, 4096),
        (FILE + PAYLOAD - 7, PAYLOAD + 20),
        (5000, 1),
    ];
    let extents: Vec<_> = ranges
        .iter()
        .map(|&(at, length)| protocol::WriteExtent {
            offset: at as u64,
            length: length as u64,
        })
        .collect();
    let bytes: Vec<u8> = ranges
        .iter()
        .flat_map(|&(at, length)| (at..at + length).map(rewritten))
        .collect();
    std::thread::scope(|scope| {
        let lent = Lent(&s);
        let server = scope.spawn(move || serve(lent));
        // A damaged table: the server asks for it again before writing.
        let (answered, delivered) = wire(|w| {
            w.corrupt_write = Some((client.next.get() + 1, 0));
            (w.downlinks.len(), w.messages)
        });
        let r = client.write_ranges(s.writer, &extents, &bytes);
        assert!(r.error == 0 && !r.terminal);
        let response = Response(r.response);
        assert_eq!(response.transferred(), bytes.len() as u64);
        assert_eq!(response.u64(48), (FILE + 3 * PAYLOAD + 16384) as u64);
        settle();
        assert_eq!(
            answers(answered),
            [(ACK, 0, libc::EBADMSG as u32, 0), (FINAL, 0, 0, 0)]
        );
        // The table and two data messages, then all three again.
        assert_eq!(wire(|w| w.messages) - delivered, 6);
        wire(|w| w.closed = true);
        CHANGED.notify_all();
        assert_eq!(server.join().unwrap(), -1);
    });
    let written = std::fs::read(&s.path).unwrap();
    assert_eq!(written.len(), FILE + 3 * PAYLOAD + 16384);
    let inside = |i: usize| ranges.iter().any(|&(at, n)| (at..at + n).contains(&i));
    for (i, &byte) in written.iter().enumerate() {
        let expected = if inside(i) {
            rewritten(i)
        } else if i < FILE {
            file[i]
        } else {
            0
        };
        assert_eq!(byte, expected, "byte {i}");
    }
    assert!(!client.control.transport_failed());
}

#[test]
fn wire_two_lanes_write_one_file_and_the_latest_final_wins() {
    let file = file();
    let _serial = connect(1000.);
    let s = share_with("lanes", &file, true);
    // The auxiliary lane writes inside the file, then the primary extends it:
    // the primary's FINAL has the higher generation and the latest stat.
    let mut finals = Vec::new();
    for (auxiliary, at, length) in [(true, 0, PAYLOAD), (false, FILE, PAYLOAD + 17)] {
        rewire(1000.);
        let client = Client::new(file.clone());
        std::thread::scope(|scope| {
            let lent = Lent(&s);
            let server = scope.spawn(move || serve_as(lent, auxiliary, true));
            let bytes: Vec<u8> = (at..at + length).map(rewritten).collect();
            let r = client.write(s.writer, at, &bytes);
            assert!(r.error == 0 && !r.terminal, "auxiliary={auxiliary}");
            finals.push(Some(Response(r.response)));
            settle();
            wire(|w| w.closed = true);
            CHANGED.notify_all();
            assert_eq!(server.join().unwrap(), -1);
        });
    }
    let (inside, extended) = (finals[0].as_ref().unwrap(), finals[1].as_ref().unwrap());
    assert_eq!(extended.u64(32), inside.u64(32) + 1);
    assert_eq!(
        (inside.u64(48), extended.u64(48)),
        (FILE as u64, (FILE + PAYLOAD + 17) as u64)
    );
    let merged = crate::lanes::merge_finals(&finals).unwrap();
    assert_eq!(merged.0, extended.0);
    assert_eq!(s.fs.generation(), extended.u64(32));
}
