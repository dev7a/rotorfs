//! The server lane against a scripted client and a scripted TLS channel.
//! The lane's link is end 1 of a made-up wire (ibv_fake.rs) and the client
//! is a second link on end 0, so every cell either side sends lands as the
//! device lands it. One thread runs everything: the session's front turns
//! its link itself (Runner::Inline), once for each of its polls that finds
//! no event, and the client acts between the front's calls, or from inside
//! one of the link's turns, at a time of the fake clock or after a count of
//! turns. The turns are counted at the link's receive queue's polls, one
//! per turn. The tests at the end of the file run a link on a thread of
//! its own, as the product does, with a session's thread for each front.
use super::*;
use crate::{
    cells::{lane, link::Link},
    frame,
    ibv::{
        self,
        fake::{self, Device, Fate, Wire},
    },
    pace, queue, resources, server_operations, verbs,
};
use std::{
    cell::{Cell, RefCell},
    ffi::c_char,
    rc::Rc,
    sync::{
        Arc, Barrier, LazyLock,
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc,
    },
    thread::{self, ScopedJoinHandle},
    time::{Duration, Instant},
};

const KEY: u32 = 0x77;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
/// The channel number of the fixture's lane, and the first of those a
/// link with several sessions carries.
pub(crate) const CHANNEL: u32 = 0x1717;
/// How many channel numbers from CHANNEL on the scripted client takes
/// cells of.
const CHANNELS: u32 = 4;
/// The slots of the scripted client's slab.
const CLIENT_SLOTS: u16 = 260;
const REQUEST: u32 = protocol::TLShareCellKindRequest;
const DATA: u32 = protocol::TLShareCellKindData;
const ACK: u32 = protocol::TLShareCellKindAck;
const FINAL: u32 = protocol::TLShareCellKindFinal;
const CANCEL: u32 = protocol::TLShareCellKindCancel;
const BAD: u32 = libc::EBADMSG as u32;
const CANCELLED: u32 = libc::ECANCELED as u32;

/// The pool of a link's slab as a link makes it: the whole cell slots in
/// the context's data.
///
/// # Safety
/// The context is live, and its slab stays live while the pool is used.
unsafe fn pool(verbs: *const verbs::Context) -> Option<Pool> {
    // SAFETY: the caller's live context.
    let c = unsafe { &*verbs };
    let slots = u16::try_from(c.data.min(c.slab_bytes) / SLOT).ok()?;
    Pool::new(c.slab, c.slab_bytes, SLOT, slots)
}

/// When a scripted act runs: at the lane's first turn at or after a time of
/// the fake clock, or once the lane has made this many turns.
pub(crate) enum When {
    Time(f64),
    Turn(u32),
}
/// The lane's TLS channel and clock, and what the script still owes.
#[derive(Default)]
pub(crate) struct World {
    pub(crate) now: f64,
    pub(crate) tick: f64,
    /// The lane's turns so far.
    pub(crate) turns: u32,
    /// (time, milliseconds, turns so far) of each readable() call.
    readable: Vec<(f64, c_int, u32)>,
    readable_at: Option<f64>,
    /// An unread doorbell: TLS reads as readable even after EOF.
    buffered: bool,
    pub(crate) closed_at: Option<(f64, c_int)>,
    pub(crate) stopped: bool,
    due: Vec<(When, Box<dyn FnOnce()>)>,
}
thread_local! {
    static WORLD: RefCell<World> = RefCell::new(World::default());
    static CLIENT: RefCell<Option<Client>> = const { RefCell::new(None) };
    /// The wire's poll, which the lane's device forwards to.
    static POLL: Cell<Option<fake::PollCq>> = const { Cell::new(None) };
}
pub(crate) fn world<R>(call: impl FnOnce(&mut World) -> R) -> R {
    WORLD.with_borrow_mut(call)
}
pub(crate) fn client<R>(call: impl FnOnce(&mut Client) -> R) -> R {
    CLIENT.with_borrow_mut(|client| call(client.as_mut().unwrap()))
}
/// Scripts `act` for one of the lane's later turns.
pub(crate) fn script(when: When, act: impl FnOnce() + 'static) {
    world(|w| w.due.push((when, Box::new(act))));
}
/// The lane's poll of either completion queue. A poll of the receive queue
/// is one turn: it runs the acts that are due, then polls the wire.
unsafe extern "C" fn counted_poll(
    cq: *mut ibv::ibv_cq,
    limit: c_int,
    records: *mut ibv::ibv_wc,
) -> c_int {
    // SAFETY: a device's completion queue, which points back at it.
    let receive = unsafe { ptr::eq(cq, &Device::of((*cq).cq_context).receive) };
    if receive {
        let due = world(|w| {
            w.turns += 1;
            let (now, turns) = (w.now, w.turns);
            let (due, later) = std::mem::take(&mut w.due)
                .into_iter()
                .partition(|(when, _)| match *when {
                    When::Time(at) => at <= now,
                    When::Turn(at) => at <= turns,
                });
            w.due = later;
            due
        });
        for (_, act) in due {
            act();
        }
    }
    // SAFETY: the wire's own poll, given what the lane passed.
    unsafe { (POLL.get().unwrap())(cq, limit, records) }
}
/// No test's fake clock gets this far. A lane still asleep here has missed
/// a cell, so TLS reads as closed: the lane ends instead of sleeping, and
/// recording each slice, forever.
const HORIZON: f64 = 1000.;
unsafe extern "C" fn readable(_: *mut c_void, milliseconds: c_int) -> c_int {
    world(|w| {
        if w.now > HORIZON {
            return -1;
        }
        w.readable.push((w.now, milliseconds, w.turns));
        let closed = w.closed_at.is_some_and(|(at, _)| at <= w.now);
        if w.stopped || (closed && !w.buffered) {
            return -1;
        }
        if w.buffered || w.readable_at.is_some_and(|at| at <= w.now) {
            return 1;
        }
        w.now += milliseconds as f64 / 1000.;
        0
    })
}
unsafe extern "C" fn closed(_: *mut c_void) -> c_int {
    world(|w| {
        if w.stopped {
            return libc::EINTR;
        }
        match w.closed_at {
            Some((at, error)) if at <= w.now => error,
            _ => 0,
        }
    })
}
unsafe extern "C" fn stopped(_: *mut c_void) -> bool {
    world(|w| w.stopped)
}
unsafe extern "C" fn clock() -> f64 {
    world(|w| {
        w.now += w.tick;
        w.now
    })
}
unsafe extern "C" fn no_read(_: *mut c_void, _: *mut u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_write(_: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_wait(_: *mut c_void) -> c_int {
    unreachable!("an RDMA lane waits through its link")
}
unsafe extern "C" fn no_finish(_: *mut c_void, _: f64) -> c_int {
    unreachable!("an RDMA lane has no terminal TCP write response")
}
unsafe extern "C" fn no_failure(_: *mut c_void, _: *const c_char, _: c_int, _: u64) {
    unreachable!()
}
unsafe extern "C" fn no_read_profile(_: *mut c_void, _: u64, _: u32) {
    unreachable!()
}
unsafe extern "C" fn no_status(_: *mut c_void, _: u32) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_fast_reads(_: *mut c_void) -> bool {
    unreachable!()
}
static IO: server_operations::Io = server_operations::Io {
    read: no_read,
    write: no_write,
    finish: no_finish,
    wait: no_wait,
    readable,
    closed,
    stopped,
    clock,
    read_failure: no_failure,
    read_profile: no_read_profile,
    injected_status: no_status,
    fast_reads: no_fast_reads,
};

/// The scripted client: a link on end 0 of the wire, over its own pool and
/// slab, posting on its owner's view as a client lane does. The fields
/// drop in this order, so the device leaves the wire before its slab goes.
pub(crate) struct Client {
    link: Link,
    pool: Pool,
    /// The channel the cells it queues carry.
    channel: u32,
    context: verbs::Context,
    /// The header and payload of each cell that landed and no test took.
    landed: Vec<(cell::Header, Vec<u8>)>,
    _view: Box<resources::Resources>,
    _device: Box<Device>,
    _slab: Vec<u8>,
}
impl Client {
    fn new(mut device: Box<Device>) -> Self {
        // Zeroed, so the pages no cell uses are never touched.
        let mut slab = vec![0; SLOT * CLIENT_SLOTS as usize];
        let (base, bytes) = (slab.as_mut_ptr(), slab.len());
        let mut view = Box::new(device.view(base, bytes, bytes));
        let context = verbs::Context {
            native: (&raw mut *view).cast(),
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: base,
            data: bytes,
            slab_bytes: bytes,
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        };
        let mut client = Self {
            link: Link::new(),
            pool: Pool::new(base, bytes, SLOT, CLIENT_SLOTS).unwrap(),
            channel: CHANNEL,
            context,
            landed: Vec::new(),
            _view: view,
            _device: device,
            _slab: slab,
        };
        // SAFETY: the device, its view and the slab outlive the context,
        // and this thread alone posts and polls them.
        let r = unsafe { verbs::Runtime::new(&raw const client.context) };
        client.link.start(&r, &client.pool).unwrap();
        client
    }
    /// One turn of the client's link. Each cell that landed is copied out,
    /// and its slot goes back to the pool.
    fn turn(&mut self) {
        let mut cells = Vec::new();
        // SAFETY: as in new().
        let r = unsafe { verbs::Runtime::new(&raw const self.context) };
        let mut landed = |cell: Landed| {
            // The fixture's queue pair carries its channels.
            let carried = (CHANNEL..CHANNEL + CHANNELS).contains(&cell.header.channel);
            if carried {
                cells.push(cell);
            }
            carried
        };
        self.link.collect(&r, &self.pool, &mut landed).unwrap();
        self.link.post(&r, &self.pool).unwrap();
        for Landed { slot, header } in cells {
            // SAFETY: a slot the client holds, whose cell landed whole.
            let payload = unsafe {
                slice::from_raw_parts(self.pool.at(slot).add(HEADER), header.payload as usize)
            };
            self.landed.push((header, payload.to_vec()));
            self.pool.give(&[slot]);
        }
    }
    /// A free slot with `payload` after the header's place.
    fn filled(&mut self, payload: &[u8]) -> u16 {
        let mut slot = [0];
        assert!(self.pool.take(&mut slot));
        // SAFETY: a slot the client holds, at least a cell long.
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr(),
                self.pool.at(slot[0]).add(HEADER),
                payload.len(),
            )
        };
        slot[0]
    }
    /// Queues a control cell of `kind` with `payload`.
    fn control(&mut self, kind: u32, id: u64, sequence: u64, status: u32, payload: &[u8]) {
        let slot = self.filled(payload);
        let mut header = cell::Header::data(self.channel, id, 0, 0, payload, false, crc::checksum);
        header.kind = kind;
        header.sequence = sequence;
        header.status = status;
        self.link.control(slot, header);
    }
    /// Queues the REQUEST that opens `request` as `id`.
    pub(crate) fn request(&mut self, id: u64, request: &cell::Request) {
        let mut record = [0; size_of::<protocol::TLShareCellRequest>()];
        cell::encode_request(request, &mut record);
        self.control(REQUEST, id, 0, 0, &record);
    }
    /// Queues an ACK of read `id`.
    pub(crate) fn ack(&mut self, id: u64, next: u64, status: u32) {
        self.control(ACK, id, next, status, &[]);
    }
    /// Queues the CANCEL of request `id`.
    pub(crate) fn cancel(&mut self, id: u64) {
        self.control(CANCEL, id, 0, 0, &[]);
    }
    /// Queues a DATA cell of `id`, checked as the rule draws it, or always.
    pub(crate) fn data(
        &mut self,
        id: u64,
        sequence: u64,
        offset: u64,
        payload: &[u8],
        always: bool,
    ) {
        let slot = self.filled(payload);
        let header = cell::Header::data(
            self.channel,
            id,
            sequence,
            offset,
            payload,
            always,
            crc::checksum,
        );
        self.link.data(slot, header);
    }
    /// Queues DATA cell `sequence` of the write `request` opened as `id`,
    /// as the request puts it: the table, always checked, then the data.
    fn write_cell(&mut self, id: u64, request: &cell::Request, sequence: u64) {
        let (offset, bytes) =
            cell::write_cell(request.count as usize, request.length, sequence).unwrap();
        let payload = pattern(sequence, bytes as usize);
        self.data(id, sequence, offset, &payload, sequence == 0);
    }
}
/// The client queues what `act` says and posts it.
pub(crate) fn sends(act: impl FnOnce(&mut Client)) {
    client(|c| {
        act(c);
        c.turn();
    });
}
/// One turn of the client, then the header and payload of each cell that
/// landed since the last call, oldest first.
pub(crate) fn received() -> Vec<(cell::Header, Vec<u8>)> {
    client(|c| {
        c.turn();
        std::mem::take(&mut c.landed)
    })
}

/// The lane's end of the wire, and the wire. The fields drop in this
/// order, so the device leaves the wire before its slab goes.
pub(crate) struct Rig {
    pub(crate) wire: Arc<Wire>,
    pub(crate) context: Box<verbs::Context>,
    pub(crate) queue: Box<queue::Queue>,
    device: Box<Device>,
    _slab: Vec<u8>,
}
impl Rig {
    /// A wire with the scripted client on end 0, and the lane's verbs
    /// context on end 1 over a slab of `slots` slots. This thread turns
    /// the lane's link, and its turns are counted.
    fn new(slots: usize) -> Self {
        Self::made(slots, true)
    }
    /// As new(); with `counted` the lane's polls count its turns and run
    /// the script, on this thread, and without they are the wire's own,
    /// for a link another thread turns.
    pub(crate) fn made(slots: usize, counted: bool) -> Self {
        let (wire, [first, mut device]) = Wire::pair(KEY, ENTRIES);
        CLIENT.set(Some(Client::new(first)));
        if counted {
            POLL.set(device.context.ops.poll_cq.replace(counted_poll));
        }
        let mut slab = vec![0; SLOT * slots];
        let (base, bytes) = (slab.as_mut_ptr(), slab.len());
        let mut queue = Box::new(device.queue(base, bytes, 0, CELL as u32));
        let context = Box::new(verbs::Context {
            native: (&raw mut *queue).cast(),
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: base,
            data: bytes,
            slab_bytes: bytes,
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        });
        Self {
            wire,
            context,
            queue,
            device,
            _slab: slab,
        }
    }
    pub(crate) fn fence(&self) -> &crate::fence::Fence {
        &self.device.fence
    }
    /// The lane's receives the wire holds.
    pub(crate) fn receives(&self) -> usize {
        self.wire.posted(1).1
    }
    /// Holds every SEND the lane posts from now on.
    pub(crate) fn hold(&self) {
        self.wire.tap(|end, _| match end {
            1 => Fate::Hold,
            _ => Fate::Deliver,
        });
    }
    /// Changes the next SEND the client posts, and no other.
    fn damage(&self, change: impl Fn(&mut Vec<u8>) -> Fate + Send + 'static) {
        let mut changed = false;
        self.wire.tap(move |end, bytes| {
            if end == 0 && !std::mem::replace(&mut changed, true) {
                change(bytes)
            } else {
                Fate::Deliver
            }
        });
    }
}
/// Lets every SEND on `wire` go, held or posted from now on.
pub(crate) fn release(wire: &Wire) {
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
}
/// One turn of `link` on the calling thread, as the thread that runs a
/// link turns it: once per KEEP_WARM_CONTROL_POLLS turns in a row that
/// bring nothing it reads the queue pair's state, and a state that reads
/// ERR retires the link.
fn turn(rig: &Rig, link: &RefCell<lane::Lane>, quiet: &Cell<u32>) {
    // SAFETY: the rig's device, queue and slab outlive the link; this
    // thread alone posts and polls them.
    let r = unsafe { verbs::Runtime::direct(&*rig.context) };
    let mut link = link.borrow_mut();
    match link.turn(&r) {
        Ok(turn) if turn.landed == 0 && turn.completed == 0 => {
            quiet.set(quiet.get() + 1);
            if quiet.get().is_multiple_of(KEEP_WARM_CONTROL_POLLS) && r.errored() {
                link.retire(&r, libc::ENOTCONN);
            }
        }
        Ok(_) => quiet.set(0),
        Err(_) => {}
    }
}
/// A connected session after its proof: its front and its channel on a
/// link whose first receives are posted, as the client's are. The front
/// turns the link.
pub(crate) fn connected(tick: f64, test: impl FnOnce(&mut Lane<'_>, &Rig)) {
    linked(tick, |lane, rig, _| test(lane, rig));
}
/// As connected(), for a test that also asks the link what its thread
/// asks it between two turns.
fn linked(tick: f64, test: impl FnOnce(&mut Lane<'_>, &Rig, &RefCell<lane::Lane>)) {
    world(|w| {
        *w = World {
            now: 100.,
            tick,
            ..World::default()
        }
    });
    let rig = Rig::new(SLOTS);
    // SAFETY: the rig's slab outlives the pool.
    let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
    let link = RefCell::new(lane::Lane::new(Arc::clone(&pool)));
    let quiet = Cell::new(0);
    let runner = Runner::Inline(Box::new(|| turn(&rig, &link, &quiet)));
    let (seat, end) = channel(pool);
    // SAFETY: the static table; no callback reads the native pointer.
    let made = unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., CHANNEL, runner) };
    let mut lane = made.unwrap();
    {
        // SAFETY: as in turn().
        let r = unsafe { verbs::Runtime::direct(&*rig.context) };
        let mut link = link.borrow_mut();
        assert_eq!(link.attach(CHANNEL, Box::new(end)), Ok(()));
        assert_eq!(link.start(&r), Ok(()));
    }
    assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
    test(&mut lane, &rig, &link);
    world(|w| w.due.clear());
    CLIENT.set(None);
}
/// The lane's free slots while it holds nothing but its receives.
pub(crate) const IDLE: usize = SLOTS - RECEIVES;

/// `length` bytes that differ from cell to cell.
fn pattern(sequence: u64, length: usize) -> Vec<u8> {
    (0..length)
        .map(|index| (index as u64 * 31 + sequence * 7 + 1) as u8)
        .collect()
}
/// A batch of one entry per length.
fn batch(lengths: &[u32]) -> cell::Request {
    let mut entries = [protocol::ReadBatchEntry::default(); 12];
    for (entry, &length) in entries.iter_mut().zip(lengths) {
        *entry = protocol::ReadBatchEntry {
            handle: 1,
            offset: 0,
            length,
        };
    }
    cell::Request {
        operation: protocol::TLShareCellOperationBatch,
        count: lengths.len() as u32,
        entries,
        ..cell::Request::default()
    }
}
/// A read of `cells` full cells.
pub(crate) fn read(cells: u64) -> cell::Request {
    cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: 1,
        length: cells * PAYLOAD as u64,
        ..cell::Request::default()
    }
}
/// A write of `length` bytes in `count` ranges.
fn write(count: u32, length: u64) -> cell::Request {
    cell::Request {
        operation: protocol::TLShareCellOperationWrite,
        count,
        handle: 1,
        length,
        ..cell::Request::default()
    }
}
fn response(id: u64, status: u32) -> [u8; RESPONSE] {
    let mut r = [0; RESPONSE];
    r[0..4].copy_from_slice(&(protocol::TLShareResponseMagic as u32).to_be_bytes());
    r[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    r[8..12].copy_from_slice(&status.to_be_bytes());
    r[16..24].copy_from_slice(&id.to_be_bytes());
    r
}
/// Seals a cell's header again after a test changed it.
fn reseal(bytes: &mut [u8]) {
    let sum = crc::checksum(&bytes[..HEADER - 4]);
    bytes[HEADER - 4..HEADER].copy_from_slice(&sum.to_be_bytes());
}
/// The client opens `request` as `id`, and the lane takes its event.
pub(crate) fn opens(lane: &mut Lane<'_>, id: u64, request: &cell::Request) {
    sends(|c| c.request(id, request));
    let event = Event::Request {
        id,
        request: *request,
    };
    assert_eq!(lane.poll(), Ok(Some(event)));
    assert!(lane.open(id));
}
/// Takes a free slot of the lane's pool and queues it as DATA cell
/// `sequence` of read `id`, as a read operation does.
fn serves(lane: &mut Lane<'_>, id: u64, sequence: u64) {
    let mut slot = [0];
    assert!(lane.pool().take(&mut slot));
    queues(lane, slot[0], id, sequence);
}
/// Queues `slot`, which the caller took, as DATA cell `sequence` of read
/// `id`.
pub(crate) fn queues(lane: &mut Lane<'_>, slot: u16, id: u64, sequence: u64) {
    let payload = pattern(sequence, 24);
    // SAFETY: a slot the test holds, at least a cell long.
    unsafe {
        ptr::copy_nonoverlapping(
            payload.as_ptr(),
            lane.pool().at(slot).add(HEADER),
            payload.len(),
        )
    };
    let offset = sequence * PAYLOAD as u64;
    let header = cell::Header::data(
        lane.channel(),
        id,
        sequence,
        offset,
        &payload,
        false,
        crc::checksum,
    );
    assert!(lane.data(slot, header));
}
/// The payload of a DATA event's staging slot.
fn landed(lane: &Lane<'_>, slot: u16, payload: u32) -> Vec<u8> {
    // SAFETY: a staging slot the test holds, whose cell's payload was
    // copied whole.
    unsafe { slice::from_raw_parts(lane.staged(slot), payload as usize) }.to_vec()
}
/// The events that wait for the front.
fn waiting(lane: &Lane<'_>) -> usize {
    lane.seat.0.lock().requests.inbox.len()
}
/// The staging slots no event and no taker holds: all of them before the
/// staging is made.
pub(crate) fn unstaged(lane: &Lane<'_>) -> usize {
    let state = lane.seat.0.lock();
    if state.staging.base.is_null() {
        STAGED
    } else {
        state.staging.free.len()
    }
}

#[test]
fn idle_spins_then_sleeps_and_a_doorbell_restarts_the_spin() {
    connected(0.001, |lane, rig| {
        world(|w| w.readable_at = Some(103.0));
        assert_eq!(lane.idle(), Ok(Idle::Control));
        let (calls, turns) = world(|w| (std::mem::take(&mut w.readable), w.turns));
        let spin: Vec<_> = calls.iter().filter(|c| c.1 == 0).collect();
        let sleep: Vec<_> = calls.iter().filter(|c| c.1 == SLEEP_MILLISECONDS).collect();
        assert_eq!(spin.len() + sleep.len(), calls.len());
        // Keep-warm: TLS once per 16 turns, for the whole second.
        for (index, call) in spin.iter().enumerate() {
            assert_eq!(call.2, KEEP_WARM_CONTROL_POLLS * (index as u32 + 1));
        }
        assert!(spin.len() >= 999 && sleep[0].0 - 100.0 >= 1.0 - 1e-6);
        assert!(calls.iter().position(|c| c.1 != 0).unwrap() == spin.len());
        // Asleep on TLS: one turn per slice, and none after TLS woke it.
        for pair in sleep.windows(2) {
            assert_eq!(pair[1].2, pair[0].2 + 1);
        }
        assert_eq!(turns, sleep.last().unwrap().2);
        // The doorbell is read by the control path; the next idle() spins
        // again.
        world(|w| w.readable_at = Some(w.now + 0.5));
        assert_eq!(lane.idle(), Ok(Idle::Control));
        let calls = world(|w| std::mem::take(&mut w.readable));
        assert!(calls.iter().all(|c| c.1 == 0));
        // Stop and TLS closure end an idle session. Its link, which may
        // carry other channels, is not fenced for it.
        world(|w| w.closed_at = Some((w.now, libc::ECONNRESET)));
        assert_eq!(lane.idle(), Ok(Idle::Closed));
        world(|w| w.stopped = true);
        assert_eq!(lane.idle(), Ok(Idle::Stopped));
        assert!(!rig.fence().is_set());
        // The idle lane kept its receives and sent nothing.
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
    });
}

#[test]
fn sleeping_lane_finds_an_unrung_request_within_one_slice() {
    connected(0.001, |lane, rig| {
        let request = batch(&[4096]);
        script(When::Time(105.0), move || sends(|c| c.request(7, &request)));
        assert_eq!(
            lane.idle(),
            Ok(Idle::Event(Event::Request { id: 7, request }))
        );
        let (now, calls) = world(|w| (w.now, w.readable.clone()));
        assert!(calls.iter().any(|c| c.1 == SLEEP_MILLISECONDS));
        assert!((105.0..=105.0 + 0.25 + 0.001).contains(&now));
        // The cell's receive was replaced and its slot is free again.
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
    });
}

/// An event that waits is idle()'s first answer: no turn, and no TLS.
#[test]
fn idle_hands_out_an_event_that_waits() {
    connected(0.001, |lane, _| {
        sends(|c| {
            c.request(7, &batch(&[4096]));
            c.request(8, &read(2));
        });
        assert!(matches!(
            lane.poll(),
            Ok(Some(Event::Request { id: 7, .. }))
        ));
        let turns = world(|w| w.turns);
        assert!(matches!(
            lane.idle(),
            Ok(Idle::Event(Event::Request { id: 8, .. }))
        ));
        assert_eq!(world(|w| (w.turns, w.readable.len())), (turns, 0));
    });
}

/// A cell's slot is back in the pool, and its receive replaced, before the
/// lane judges the next cell: a request record that fails its check ends
/// the lane with nothing held, and without a fence, since the queue pair's
/// state is known.
#[test]
fn a_damaged_request_record_ends_the_lane() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &batch(&[4096]));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        rig.damage(|bytes| {
            bytes[HEADER + 100] ^= 1;
            Fate::Deliver
        });
        sends(|c| c.request(8, &batch(&[4096])));
        assert_eq!(lane.idle().err(), Some(libc::EPROTO));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        assert!(!rig.fence().is_set() && !lane.open(8));
        // The lane stays ended.
        assert_eq!(lane.poll(), Err(libc::EPROTO));
        assert_eq!(lane.wait(0.), Err(libc::EPROTO));
    });
    // A record that is no request ends it the same way: a read of no bytes.
    connected(0.001, |lane, _| {
        sends(|c| c.request(7, &read(0)));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
}

/// What the link refuses ends the lane and fences it: a cell of another
/// length, a damaged header, another channel's cell, a kind no cell has,
/// and a lost cell, which shows at the next one.
#[test]
fn a_cell_the_link_refuses_ends_and_fences_the_lane() {
    type Fault = fn(&mut Vec<u8>) -> Fate;
    let faults: [(&str, Fault); 5] = [
        ("short", |bytes| {
            bytes.truncate(CELL - 1);
            Fate::Deliver
        }),
        ("damaged header", |bytes| {
            bytes[20] ^= 0x10;
            Fate::Deliver
        }),
        ("foreign channel", |bytes| {
            bytes[12..16].copy_from_slice(&(CHANNEL + 1).to_be_bytes());
            reseal(bytes);
            Fate::Deliver
        }),
        ("unassigned kind", |bytes| {
            bytes[8..12].copy_from_slice(&5_u32.to_be_bytes());
            reseal(bytes);
            Fate::Deliver
        }),
        ("lost", |_| Fate::Lose),
    ];
    for (name, fault) in faults {
        connected(0.001, |lane, rig| {
            opens(lane, 7, &batch(&[4096]));
            // A good cell, the faulty one and one more land in one turn.
            sends(|c| c.request(8, &batch(&[4096])));
            rig.damage(fault);
            sends(|c| {
                c.request(9, &batch(&[4096]));
                c.request(10, &batch(&[4096]));
            });
            assert_eq!(lane.idle().err(), Some(libc::EPROTO), "{name}");
            assert!(rig.fence().is_set(), "{name}");
            // The lane stays ended: the good cell's event is not handed
            // out.
            assert_eq!(lane.poll(), Err(libc::EPROTO), "{name}");
            assert_eq!(lane.wait(f64::MAX), Err(libc::EPROTO), "{name}");
            assert_eq!(lane.idle().err(), Some(libc::EPROTO), "{name}");
        });
    }
}

#[test]
fn a_request_id_must_be_above_the_last() {
    for (first, second, valid) in [(7, 8, true), (7, 7, false), (7, 6, false), (7, 1, false)] {
        connected(0.001, |lane, _| {
            opens(lane, first, &batch(&[4096]));
            let request = batch(&[1, 2]);
            sends(|c| c.request(second, &request));
            let event = Event::Request {
                id: second,
                request,
            };
            let expected = if valid {
                Ok(Some(event))
            } else {
                Err(libc::EPROTO)
            };
            assert_eq!(lane.poll(), expected, "{first} then {second}");
        });
    }
    // No request has ID 0.
    connected(0.001, |lane, _| {
        sends(|c| c.request(0, &batch(&[4096])));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
    // The order holds across requests that closed.
    connected(0.001, |lane, _| {
        opens(lane, 7, &batch(&[4096]));
        sends(|c| c.ack(7, 1, 0));
        let ack = Event::Ack {
            id: 7,
            next: 1,
            status: 0,
        };
        assert_eq!(lane.poll(), Ok(Some(ack)));
        assert!(!lane.open(7));
        sends(|c| c.request(7, &batch(&[4096])));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
    // A cell that fails ends the lane before the events of the cells that
    // landed with it are handed out.
    connected(0.001, |lane, _| {
        sends(|c| {
            c.request(7, &batch(&[4096]));
            c.request(7, &batch(&[4096]));
        });
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
}

/// At most two reads are open. A read is open from its REQUEST until its
/// ACK with status 0 for all of its cells; a retry ACK and a window's ACK
/// leave it open.
#[test]
fn two_reads_are_open_at_most() {
    connected(0.001, |lane, _| {
        // 200 cells, and a batch of 2 + 1 cells.
        opens(lane, 7, &read(200));
        opens(lane, 8, &batch(&[PAYLOAD as u32 + 1, 9]));
        for (id, next, status) in [(7, 192, 0), (7, 48, BAD), (8, 2, BAD), (7, 200, 0)] {
            sends(|c| c.ack(id, next, status));
            assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
            assert_eq!(lane.open(7), next != 200);
            assert!(lane.open(8));
        }
        // One read closed: a third request opens beside the second.
        opens(lane, 9, &read(1));
        sends(|c| c.ack(8, 3, 0));
        assert!(matches!(lane.poll(), Ok(Some(Event::Ack { id: 8, .. }))));
        assert!(!lane.open(8) && lane.open(9));
        opens(lane, 10, &batch(&[1]));
        // A third open read ends the lane.
        sends(|c| c.request(11, &read(1)));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
        assert!(!lane.open(11));
    });
}

/// A REQUEST's landing is stamped as it lands, and the session takes the
/// stamp once (`Lane::landed`): when the cell landed, and whether the front
/// slept then, which a front that turns its lane itself never does. A
/// request that closed, at its FINAL, at its last ACK or at its CANCEL,
/// leaves no stamp.
#[test]
fn a_request_records_when_it_landed() {
    connected(0.001, |lane, _| {
        let before = Instant::now();
        opens(lane, 7, &read(3));
        let after = Instant::now();
        let landing = lane.landed(7).expect("the REQUEST's landing");
        assert!((before..=after).contains(&landing.at), "{landing:?}");
        assert!(!landing.parked);
        assert_eq!(lane.landed(7), None);
        // A FINAL closes a request, and its landing goes with it.
        opens(lane, 8, &read(3));
        assert_eq!(lane.last(8, libc::EIO, false, None), Ok(()));
        assert_eq!(lane.landed(8), None);
        // So does a CANCEL.
        sends(|c| {
            c.request(9, &read(3));
            c.cancel(9);
        });
        assert!(matches!(
            lane.poll(),
            Ok(Some(Event::Request { id: 9, .. }))
        ));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 9 })));
        assert_eq!(lane.landed(9), None);
        // And the ACK for all of a read's cells.
        opens(lane, 10, &read(1));
        sends(|c| c.ack(10, 1, 0));
        assert!(matches!(lane.poll(), Ok(Some(Event::Ack { id: 10, .. }))));
        assert!(!lane.open(10));
        assert_eq!(lane.landed(10), None);
        // The read that is still open lost nothing but the stamp it gave.
        assert!(lane.open(7));
    });
}

/// An ACK names an open read and a cell the read has; a retry names one to
/// send again. Anything else ends the lane, and so does a FINAL, which
/// only a server sends.
#[test]
fn an_ack_the_lane_does_not_expect_ends_it() {
    /// What the client sends in place of an ACK the read expects.
    type Fault = fn(&mut Client);
    let faults: [(&str, Fault); 6] = [
        ("no such read", |c| c.ack(8, 1, 0)),
        ("a request not yet sent", |c| c.ack(9, 0, 0)),
        ("past the read's cells", |c| c.ack(7, 4, 0)),
        ("a retry of nothing", |c| c.ack(7, 3, BAD)),
        ("a FINAL", |c| c.control(FINAL, 7, 0, 0, &[])),
        ("a closed read", |c| {
            c.ack(7, 3, 0);
            c.ack(7, 3, 0);
        }),
    ];
    for (name, fault) in faults {
        connected(0.001, |lane, rig| {
            opens(lane, 7, &read(3));
            sends(fault);
            assert_eq!(lane.poll(), Err(libc::EPROTO), "{name}");
            assert!(!rig.fence().is_set(), "{name}");
            assert_eq!(lane.pool().free(), IDLE, "{name}");
        });
    }
}

/// A write is open alone: a REQUEST while one is open ends the lane, and
/// so does a write's REQUEST while a read is open.
#[test]
fn a_write_is_open_alone() {
    for (first, second) in [
        (write(1, 9), batch(&[4096])),
        (write(1, 9), write(1, 9)),
        (read(1), write(1, 9)),
    ] {
        connected(0.001, |lane, _| {
            opens(lane, 7, &first);
            sends(|c| c.request(8, &second));
            assert_eq!(lane.poll(), Err(libc::EPROTO));
        });
    }
}

#[test]
fn poll_is_one_turn_that_never_reads_tls() {
    connected(0.001, |lane, rig| {
        // A doorbell buffered behind its request is left for the next
        // idle().
        world(|w| w.buffered = true);
        sends(|c| c.request(7, &batch(&[4096])));
        assert!(matches!(lane.idle(), Ok(Idle::Event(_))));
        let (calls, turns) = world(|w| (w.readable.len(), w.turns));
        // Nothing landed: one turn, no wait, no TLS.
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(world(|w| (w.readable.len(), w.turns)), (calls, turns + 1));
        // A second request taken while the first is open, then the first's
        // ACK: one turn each, and each cell's receive is replaced.
        opens(lane, 8, &batch(&[4096]));
        sends(|c| c.ack(7, 1, 0));
        assert!(matches!(lane.poll(), Ok(Some(Event::Ack { id: 7, .. }))));
        assert_eq!(world(|w| (w.readable.len(), w.turns)), (calls, turns + 3));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        // TLS EOF is the operation's liveness check, not poll()'s.
        world(|w| w.closed_at = Some((w.now, libc::ECONNRESET)));
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.live(), Err(libc::ECONNRESET));
    });
}

#[test]
fn buffered_doorbell_does_not_hide_eof() {
    connected(0.001, |lane, rig| {
        world(|w| {
            w.buffered = true;
            w.closed_at = Some((w.now, libc::ECONNRESET));
        });
        assert_eq!(lane.live(), Err(libc::ECONNRESET));
        // The EOF ends the session's waits and leaves its link alone.
        assert!(!rig.fence().is_set());
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.wait(f64::MAX), Err(libc::ECONNRESET));
        // idle() reads the doorbell first; the read then meets the EOF.
        assert_eq!(lane.idle(), Ok(Idle::Control));
        // A fenced link retires at its next turn, which ends the channel:
        // the session's waits then end without TLS.
        rig.fence().set();
        assert_eq!(lane.poll(), Err(libc::ENOTCONN));
        assert_eq!(lane.live(), Err(libc::ENOTCONN));
        assert_eq!(lane.idle().err(), Some(libc::ENOTCONN));
        assert_eq!(lane.wait(f64::MAX), Err(libc::ENOTCONN));
    });
}

/// A front needs its channel's number: 0 names no channel.
#[test]
fn a_front_needs_its_channel() {
    world(|w| *w = World::default());
    let rig = Rig::new(SLOTS);
    let lane = |channel| {
        // SAFETY: the rig's slab outlives the call, and the table is
        // static.
        unsafe {
            let (seat, _) = super::channel(Arc::new(pool(&*rig.context).unwrap()));
            let runner = Runner::Inline(Box::new(|| ()));
            Lane::new(seat, &IO, ptr::null_mut(), 10., channel, runner).map(|_| ())
        }
    };
    assert_eq!(lane(0), Err(libc::EINVAL));
    assert_eq!(lane(CHANNEL), Ok(()));
    // Nothing was posted for a link that was not started.
    assert_eq!(rig.receives(), 0);
    CLIENT.set(None);
}

/// A write's cells reach its operation in order, each in a staging slot
/// the operation owns until it frees it. A damaged payload is the
/// operation's to answer: its retry ACK takes the write back to that cell.
#[test]
fn a_write_takes_its_cells_in_order() {
    connected(0.001, |lane, rig| {
        // The table, two full cells and 5 bytes.
        let request = write(2, 2 * PAYLOAD as u64 + 5);
        opens(lane, 7, &request);
        // The payload of cell 3, which is always checked, is damaged on
        // the way.
        let mut count = 0;
        rig.wire.tap(move |end, bytes| {
            count += usize::from(end == 0);
            if end == 0 && count == 4 {
                bytes[HEADER + 2] ^= 1;
            }
            Fate::Deliver
        });
        sends(|c| (0..4).for_each(|sequence| c.write_cell(7, &request, sequence)));
        release(&rig.wire);
        let mut held = Vec::new();
        for sequence in 0..4 {
            let Ok(Some(Event::Data {
                id: 7,
                sequence: found,
                offset,
                slot,
                payload,
                intact,
            })) = lane.poll()
            else {
                panic!("cell {sequence} is a DATA event");
            };
            assert_eq!(
                Some((offset, payload)),
                cell::write_cell(2, request.length, sequence)
            );
            assert_eq!((found, intact), (sequence, sequence != 3));
            let mut expected = pattern(sequence, payload as usize);
            if sequence == 3 {
                expected[2] ^= 1;
            }
            assert_eq!(landed(lane, slot, payload), expected);
            held.push(slot);
            // Each cell's payload is in a staging slot of its own from the
            // turn it landed in, its event's and then the operation's.
            // Its slot of the pool went back in that turn, and its receive
            // is replaced.
            assert_eq!(unstaged(lane), STAGED - 4);
            assert_eq!((lane.pool().free(), rig.receives()), (IDLE, RECEIVES));
        }
        held.sort_unstable();
        held.dedup();
        assert_eq!(held.len(), 4);
        assert_eq!(lane.poll(), Ok(None));
        lane.free(&held);
        assert_eq!(unstaged(lane), STAGED);

        // Only an ACK the write can send is queued.
        for (id, next, status) in [
            (8, 4, 0),
            (7, 3, 0),
            (7, 5, 0),
            (7, 4, libc::EBADMSG),
            (7, 4, libc::EIO),
            (7, 4, -1),
        ] {
            assert_eq!(lane.ack(id, next, status), Err(libc::EINVAL));
        }
        assert_eq!((lane.unsent(), lane.pool().free()), (0, IDLE));
        // The retry ACK takes the write back two cells: the client sends
        // cells 2 and 3 again.
        assert_eq!(lane.ack(7, 2, libc::EBADMSG), Ok(()));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        sends(|c| (2..4).for_each(|sequence| c.write_cell(7, &request, sequence)));
        for sequence in 2..4 {
            let Ok(Some(Event::Data {
                sequence: found,
                slot,
                intact: true,
                ..
            })) = lane.poll()
            else {
                panic!("cell {sequence} is sent again");
            };
            assert_eq!(found, sequence);
            lane.free(&[slot]);
        }
        assert_eq!(lane.ack(7, 4, 0), Ok(()));
        let result = response(7, 0);
        assert!(lane.open(7));
        assert_eq!(lane.last(7, 0, false, Some(&result)), Ok(()));
        assert!(!lane.open(7));
        assert_eq!(lane.unsent(), 2);
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!((lane.unsent(), lane.in_flight()), (0, 0));
        assert_eq!(lane.pool().free(), IDLE);

        // What the client received: each cell on the lane's channel,
        // counted from 1, and the FINAL's response checked.
        let cells = received();
        let seen: Vec<_> = cells
            .iter()
            .map(|(h, _)| (h.kind, h.request, h.sequence, h.status, h.flags))
            .collect();
        assert_eq!(
            seen,
            [
                (ACK, 7, 2, BAD, 0),
                (ACK, 7, 4, 0, 0),
                (FINAL, 7, 0, 0, CHECKED)
            ]
        );
        for (index, (header, payload)) in cells.iter().enumerate() {
            assert_eq!(
                (header.channel, header.link_sequence),
                (CHANNEL, index as u32 + 1)
            );
            assert!(header.intact(payload, crc::checksum));
        }
        assert_eq!(cells[2].1, result);
        // The write took every cell: one more is no cell of an open
        // request.
        sends(|c| c.data(7, 4, 0, &[1], false));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
        assert_eq!((lane.pool().free(), unstaged(lane)), (IDLE, STAGED));
    });
}

/// A window of a write's DATA, as fast as the client can send it, never
/// holds a slot of the pool past the turn it landed in, so the link keeps
/// its receives and its control cells' slots whatever the operation does:
/// the payloads wait in the staging, which holds the whole window, and the
/// operation frees each run of 16 cells.
#[test]
fn a_window_of_write_data_waits_in_the_staging() {
    connected(0.001, |lane, rig| {
        const CELLS: u64 = 193;
        let request = write(1, (CELLS - 1) * PAYLOAD as u64);
        opens(lane, 7, &request);
        client(|c| {
            for sequence in 0..CELLS {
                let (offset, bytes) = cell::write_cell(1, request.length, sequence).unwrap();
                let payload = vec![sequence as u8; bytes as usize];
                c.data(7, sequence, offset, &payload, sequence == 0);
            }
        });
        let (mut next, mut held) = (0, Vec::new());
        while next < CELLS {
            client(|c| c.turn());
            while let Some(event) = lane.poll().unwrap() {
                let Event::Data { sequence, slot, .. } = event else {
                    panic!("a DATA event");
                };
                assert_eq!(sequence, next);
                next += 1;
                held.push(slot);
                if held.len() == 16 {
                    lane.free(&held);
                    held.clear();
                }
                // A turn lands a receive depth at most.
                assert!(waiting(lane) <= RECEIVES);
                assert_eq!(unstaged(lane), STAGED - waiting(lane) - held.len());
                assert_eq!((lane.pool().free(), rig.receives()), (IDLE, RECEIVES));
            }
        }
        lane.free(&held);
        assert_eq!(unstaged(lane), STAGED);
        assert_eq!(lane.ack(7, CELLS, 0), Ok(()));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
    });
}

/// A DATA cell is the open write's next one, where its request puts it,
/// and the table is always checked. Anything else ends the lane, and the
/// cell takes no staging slot.
#[test]
fn a_data_cell_the_write_does_not_expect_ends_the_lane() {
    // A full table whose check the rule does not draw: 4,096 ranges.
    let id = (8..)
        .find(|&id| !frame::required(id, 0, PAYLOAD as u32))
        .unwrap();
    let full = write(4096, 9);
    let small = write(2, PAYLOAD as u64 + 5);
    /// What the client sends of the write it opened under an ID.
    type Fault = fn(&mut Client, u64);
    let faults: [(&str, cell::Request, Fault); 7] = [
        ("cell 1 first", small, |c, id| {
            c.data(id, 1, 0, &pattern(1, PAYLOAD), false)
        }),
        ("a table of another length", small, |c, id| {
            c.data(id, 0, 0, &pattern(0, 16), true)
        }),
        ("a table at an offset", small, |c, id| {
            c.data(id, 0, 1, &pattern(0, 32), true)
        }),
        ("an unchecked table", full, |c, id| {
            c.data(id, 0, 0, &pattern(0, PAYLOAD), false)
        }),
        ("a short full cell", small, |c, id| {
            c.write_cell(id, &write(2, PAYLOAD as u64 + 5), 0);
            c.data(id, 1, 0, &pattern(1, PAYLOAD - 1), false);
        }),
        ("a cell past the write", small, |c, id| {
            (0..3).for_each(|sequence| c.write_cell(id, &write(2, PAYLOAD as u64 + 5), sequence));
            c.data(id, 3, 2 * PAYLOAD as u64, &[1], false);
        }),
        ("another request's cell", small, |c, id| {
            c.data(id + 1, 0, 0, &pattern(0, 32), true)
        }),
    ];
    for (name, request, fault) in faults {
        connected(0.001, |lane, rig| {
            opens(lane, id, &request);
            sends(|c| fault(c, id));
            assert_eq!(lane.poll(), Err(libc::EPROTO), "{name}");
            assert!(!rig.fence().is_set(), "{name}");
            // The events of the cells before it hold their staging slots;
            // the refused cell holds none, and no cell holds a slot of the
            // pool.
            let held = waiting(lane);
            assert_eq!(lane.pool().free(), IDLE, "{name}");
            assert_eq!(unstaged(lane), STAGED - held, "{name}");
        });
    }
    // The same table, checked, is the write's first cell.
    connected(0.001, |lane, _| {
        opens(lane, id, &full);
        sends(|c| c.write_cell(id, &full, 0));
        assert!(matches!(
            lane.poll(),
            Ok(Some(Event::Data {
                sequence: 0,
                intact: true,
                ..
            }))
        ));
    });
    // With no write open, and with a read open, a DATA cell ends the lane.
    for request in [None, Some(read(2))] {
        connected(0.001, |lane, _| {
            if let Some(request) = request {
                opens(lane, 7, &request);
            }
            sends(|c| c.data(7, 0, 0, &pattern(0, 32), true));
            assert_eq!(lane.poll(), Err(libc::EPROTO));
            assert_eq!(lane.pool().free(), IDLE);
        });
    }
}

/// A write that ends before its last DATA cell: its events not yet handed
/// out are dropped with its FINAL, and its DATA that still arrives is
/// dropped until the next REQUEST. After that it is no open request's.
#[test]
fn an_early_final_drops_the_writes_data_until_the_next_request() {
    connected(0.001, |lane, rig| {
        let request = write(1, 4 * PAYLOAD as u64);
        opens(lane, 7, &request);
        sends(|c| (0..2).for_each(|sequence| c.write_cell(7, &request, sequence)));
        // The operation takes the table and refuses the write while cell 1
        // waits.
        let Ok(Some(Event::Data {
            sequence: 0, slot, ..
        })) = lane.poll()
        else {
            panic!("the table is a DATA event");
        };
        assert_eq!((waiting(lane), unstaged(lane)), (1, STAGED - 2));
        let refusal = response(7, libc::EROFS as u32);
        assert_eq!(lane.last(7, libc::EROFS, true, Some(&refusal)), Ok(()));
        assert!(!lane.open(7));
        // Cell 1's staging slot is free; the table's is the operation's
        // to free.
        assert_eq!((waiting(lane), unstaged(lane)), (0, STAGED - 1));
        lane.free(&[slot]);
        // The client had cells 2 and 3 posted: they are dropped, in the
        // settle that sends the FINAL and after it.
        sends(|c| c.write_cell(7, &request, 2));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        sends(|c| c.write_cell(7, &request, 3));
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        assert_eq!(unstaged(lane), STAGED);
        let cells = received();
        assert_eq!(cells.len(), 1);
        let header = cells[0].0;
        assert_eq!(
            (header.kind, header.request, header.status, header.flags),
            (FINAL, 7, libc::EROFS as u32, CHECKED | REFUSED)
        );
        assert_eq!(cells[0].1, refusal);
        // The next REQUEST ends the dropping.
        opens(lane, 8, &batch(&[4096]));
        sends(|c| c.write_cell(7, &request, 4));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
    // An ACK names the open write only: none after its FINAL.
    connected(0.001, |lane, _| {
        opens(lane, 7, &write(1, 9));
        assert_eq!(lane.last(7, libc::EIO, false, None), Ok(()));
        assert_eq!(lane.ack(7, 0, 0), Err(libc::EINVAL));
        assert_eq!(lane.last(7, libc::EIO, false, None), Err(libc::EINVAL));
        assert_eq!(lane.unsent(), 1);
    });
}

/// A read's FINAL is its refusal or its failure: it leaves ahead of the
/// read's DATA that waits, which is dropped, closes the read, and takes
/// the read's ACK that was not handed out with it. The other open read
/// keeps its cells.
#[test]
fn a_reads_final_drops_its_data_that_waits() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &read(60));
        opens(lane, 8, &read(60));
        // A FINAL the lane cannot send queues nothing and closes nothing.
        let record = response(7, 0);
        for (id, status, refused, response) in [
            (9, libc::EIO, false, None),
            (7, 0, false, None),
            (7, 0, true, None),
            (7, -1, false, None),
            (7, libc::EIO, false, Some(&record)),
        ] {
            assert_eq!(lane.last(id, status, refused, response), Err(libc::EINVAL));
        }
        assert!(lane.open(7) && lane.unsent() == 0);

        rig.hold();
        for sequence in 0..50 {
            serves(lane, 7, sequence);
        }
        serves(lane, 8, 0);
        // The link takes a SEND depth of the cells in its first turn and
        // posts them; the front counts them as posted at the next.
        assert_eq!((lane.poll(), lane.poll()), (Ok(None), Ok(None)));
        assert_eq!((lane.in_flight() as usize, lane.unsent()), (SENDS, 3));
        // A retry ACK of the read lands and waits.
        sends(|c| c.ack(7, 0, BAD));
        assert_eq!(lane.settle(0.).err(), Some(libc::ETIMEDOUT));
        assert_eq!(waiting(lane), 1);
        assert_eq!(lane.last(7, libc::EIO, false, None), Ok(()));
        assert!(!lane.open(7) && lane.open(8));
        // Cells 48 and 49 are dropped and the ACK with them; the FINAL and
        // the other read's cell wait.
        assert_eq!((lane.unsent(), waiting(lane)), (2, 0));
        assert_eq!(lane.last(8, libc::EACCES, true, None), Ok(()));
        assert_eq!(lane.unsent(), 2);
        release(&rig.wire);
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!((lane.poll(), lane.pool().free()), (Ok(None), IDLE));

        let cells = received();
        assert_eq!(cells.len(), SENDS + 2);
        for (index, (header, payload)) in cells[..SENDS].iter().enumerate() {
            assert_eq!(
                (header.kind, header.request, header.sequence),
                (DATA, 7, index as u64)
            );
            assert_eq!(*payload, pattern(index as u64, 24));
        }
        let finals: Vec<_> = cells[SENDS..]
            .iter()
            .map(|(h, payload)| (h.kind, h.request, h.status, h.flags, payload.len()))
            .collect();
        assert_eq!(
            finals,
            [
                (FINAL, 7, libc::EIO as u32, 0, 0),
                (FINAL, 8, libc::EACCES as u32, REFUSED, 0)
            ]
        );
    });
}

/// A read's CANCEL closes it as the cell lands, with no call of the
/// session: the read's DATA that waits is dropped, its ACK that was not
/// handed out goes with it, and one FINAL with ECANCELED leaves ahead of
/// the other read's cells. The session's calls about the read then find it
/// closed, `cancelled` tells why, once, and the REQUEST that follows the
/// CANCEL opens beside the other read.
#[test]
fn a_cancel_closes_a_read_and_drops_its_data_that_waits() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &read(60));
        opens(lane, 8, &read(60));
        rig.hold();
        for sequence in 0..50 {
            serves(lane, 7, sequence);
        }
        serves(lane, 8, 0);
        assert_eq!((lane.poll(), lane.poll()), (Ok(None), Ok(None)));
        assert_eq!((lane.in_flight() as usize, lane.unsent()), (SENDS, 3));
        // A retry ACK of the read lands and waits, and then its CANCEL.
        sends(|c| c.ack(7, 0, BAD));
        assert_eq!(lane.settle(0.).err(), Some(libc::ETIMEDOUT));
        assert_eq!(waiting(lane), 1);
        sends(|c| c.cancel(7));
        assert_eq!(lane.settle(0.).err(), Some(libc::ETIMEDOUT));
        assert!(!lane.open(7) && lane.open(8));
        // Cells 48 and 49 are dropped and the ACK with them: the CANCEL's
        // event waits, and the FINAL and the other read's cell.
        assert_eq!((lane.unsent(), waiting(lane)), (2, 1));
        // The session's calls about the read find it closed.
        let mut slot = [0];
        assert!(lane.pool().take(&mut slot));
        let free = lane.pool().free();
        let payload = pattern(50, 24);
        let header = cell::Header::data(
            CHANNEL,
            7,
            50,
            50 * PAYLOAD as u64,
            &payload,
            false,
            crc::checksum,
        );
        assert!(!lane.data(slot[0], header));
        assert_eq!(lane.pool().free(), free + 1);
        assert_eq!(lane.last(7, libc::EIO, false, None), Err(libc::EINVAL));
        assert_eq!(lane.unsent(), 2);
        // Why, and once: the call takes the event.
        assert!(!lane.cancelled(8) && lane.cancelled(7));
        assert!(!lane.cancelled(7));
        assert_eq!((waiting(lane), lane.poll()), (0, Ok(None)));
        // The next REQUEST opens beside the other read.
        opens(lane, 9, &read(1));
        assert_eq!(lane.last(9, libc::ENOENT, true, None), Ok(()));
        assert_eq!(lane.last(8, libc::EACCES, true, None), Ok(()));
        release(&rig.wire);
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!((lane.poll(), lane.pool().free()), (Ok(None), IDLE));

        let cells = received();
        assert_eq!(cells.len(), SENDS + 3);
        for (index, (header, _)) in cells[..SENDS].iter().enumerate() {
            assert_eq!(
                (header.kind, header.request, header.sequence),
                (DATA, 7, index as u64)
            );
        }
        let finals: Vec<_> = cells[SENDS..]
            .iter()
            .map(|(h, payload)| (h.kind, h.request, h.status, h.flags, payload.len()))
            .collect();
        assert_eq!(
            finals,
            [
                (FINAL, 7, CANCELLED, 0, 0),
                (FINAL, 9, libc::ENOENT as u32, REFUSED, 0),
                (FINAL, 8, libc::EACCES as u32, REFUSED, 0)
            ]
        );
    });
    // A session that polls takes the CANCEL as an event, in its order
    // behind the events of the cells that landed before it.
    connected(0.001, |lane, _| {
        opens(lane, 7, &batch(&[9]));
        sends(|c| {
            c.request(8, &batch(&[9]));
            c.cancel(7);
            c.request(9, &batch(&[9]));
        });
        let request = batch(&[9]);
        assert_eq!(lane.poll(), Ok(Some(Event::Request { id: 8, request })));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
        assert_eq!(lane.poll(), Ok(Some(Event::Request { id: 9, request })));
        assert!(!lane.open(7) && lane.open(8) && lane.open(9));
        assert!(!lane.cancelled(7));
    });
}

/// A write's CANCEL closes it as the cell lands: the cells of it that were
/// staged and not handed out are discarded, an ACK of it that waited is
/// dropped, one FINAL with ECANCELED and no response leaves, the write
/// takes no ACK and no FINAL of the session's, its DATA that still arrives
/// is dropped until the next REQUEST, and that REQUEST opens as after any
/// other end.
#[test]
fn a_cancel_closes_a_write_and_discards_its_staged_cells() {
    connected(0.001, |lane, rig| {
        let request = write(1, 4 * PAYLOAD as u64);
        opens(lane, 7, &request);
        sends(|c| (0..3).for_each(|sequence| c.write_cell(7, &request, sequence)));
        // The operation holds the table while cells 1 and 2 wait.
        let Ok(Some(Event::Data {
            sequence: 0, slot, ..
        })) = lane.poll()
        else {
            panic!("the table is a DATA event");
        };
        assert_eq!((waiting(lane), unstaged(lane)), (2, STAGED - 3));
        // The CANCEL lands in the turn that would post an ACK the session
        // queued for the write: the ACK is dropped with the write.
        sends(|c| c.cancel(7));
        assert_eq!(lane.ack(7, 3, 0), Ok(()));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert!(!lane.open(7));
        // The staged cells are free, and the CANCEL's event waits; the
        // table's slot is the operation's to free.
        assert_eq!((waiting(lane), unstaged(lane)), (1, STAGED - 1));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
        lane.free(&[slot]);
        assert_eq!(lane.ack(7, 3, 0), Err(libc::EINVAL));
        let record = response(7, 0);
        assert_eq!(lane.last(7, 0, false, Some(&record)), Err(libc::EINVAL));
        // The event was handed out: nothing says cancelled twice.
        assert!(!lane.cancelled(7));
        // The lane drops what still arrives of the write.
        sends(|c| c.write_cell(7, &request, 3));
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        assert_eq!(unstaged(lane), STAGED);
        let cells = received();
        assert_eq!(cells.len(), 1);
        let header = cells[0].0;
        assert_eq!(
            (header.kind, header.request, header.status, header.flags),
            (FINAL, 7, CANCELLED, 0)
        );
        assert!(cells[0].1.is_empty());
        // The next REQUEST opens, and ends the dropping.
        opens(lane, 8, &write(1, 9));
        sends(|c| c.write_cell(7, &request, 4));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
}

/// A CANCEL that crossed its request's own end is ignored: for a read its
/// client's last ACK closed, for a request the session's FINAL closed, and
/// for any ID a REQUEST has carried. One for an ID above every REQUEST's is
/// a protocol error.
#[test]
fn a_cancel_for_a_request_that_ended_is_ignored() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &read(1));
        serves(lane, 7, 0);
        sends(|c| c.ack(7, 1, 0));
        let (next, status) = (1, 0);
        assert_eq!(
            lane.poll(),
            Ok(Some(Event::Ack {
                id: 7,
                next,
                status
            }))
        );
        assert!(!lane.open(7));
        opens(lane, 9, &read(1));
        assert_eq!(lane.last(9, libc::ENOENT, true, None), Ok(()));
        sends(|c| {
            c.cancel(7);
            c.cancel(9);
            c.cancel(8);
            c.cancel(0);
        });
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert!(!lane.cancelled(7) && !lane.cancelled(9) && !lane.cancelled(8));
        assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        let cells: Vec<_> = received()
            .iter()
            .map(|(h, _)| (h.kind, h.request, h.status))
            .collect();
        assert_eq!(cells, [(DATA, 7, 0), (FINAL, 9, libc::ENOENT as u32)]);
        // The channel goes on.
        opens(lane, 10, &read(1));
        sends(|c| c.cancel(11));
        assert_eq!(lane.poll(), Err(libc::EPROTO));
    });
}

/// A wait for the lane's SENDs keeps receiving: a cell that lands
/// meanwhile is an event for the next poll, which needs no turn.
#[test]
fn settle_receives_while_it_waits_to_send() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &read(3));
        rig.hold();
        for sequence in 0..3 {
            serves(lane, 7, sequence);
        }
        let start = world(|w| w.turns);
        script(When::Turn(start + 3), || sends(|c| c.ack(7, 1, BAD)));
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(start + 5), move || release(&wire));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        // The SENDs completed in the turn after their release.
        let turns = world(|w| w.turns);
        assert_eq!(turns, start + 6);
        let ack = Event::Ack {
            id: 7,
            next: 1,
            status: BAD,
        };
        assert_eq!(lane.poll(), Ok(Some(ack)));
        assert_eq!(world(|w| w.turns), turns);
        assert_eq!(received().len(), 3);
        // Nothing queued: settle is no wait, and no turn.
        assert_eq!(lane.settle(0.), Ok(()));
        assert_eq!(world(|w| w.turns), turns);
    });
}

/// The waits for a SEND and for an event end with TLS, even behind a
/// buffered doorbell, with stop, and at their deadline; each checks once
/// per CHECK_POLLS turns that bring nothing.
#[test]
fn waits_end_with_the_lane_and_at_their_deadline() {
    for (fault, expected) in [
        ("eof", libc::ECONNRESET),
        ("stop", libc::EINTR),
        ("deadline", libc::ETIMEDOUT),
    ] {
        for settle in [true, false] {
            connected(
                if fault == "deadline" { 1.0 } else { 0.001 },
                |lane, rig| {
                    opens(lane, 7, &write(1, 9));
                    rig.hold();
                    assert_eq!(lane.ack(7, 0, 0), Ok(()));
                    world(|w| match fault {
                        "eof" => {
                            w.buffered = true;
                            w.closed_at = Some((w.now, libc::ECONNRESET));
                        }
                        "stop" => w.stopped = true,
                        _ => {}
                    });
                    let turns = world(|w| w.turns);
                    let deadline = lane.clock() + lane.timeout();
                    let result = if settle {
                        lane.settle(deadline)
                    } else {
                        lane.wait(deadline).map(|_| ())
                    };
                    assert_eq!(result, Err(expected), "{fault}");
                    let spent = world(|w| w.turns) - turns;
                    assert!(spent >= CHECK_POLLS && spent % CHECK_POLLS == 0);
                    // The session's end leaves its link to the others.
                    assert!(!rig.fence().is_set(), "{fault}");
                    assert_eq!(world(|w| w.readable.len()), 0, "{fault}");
                    // The held ACK was posted once, and is the lane's still.
                    assert_eq!((lane.in_flight(), lane.unsent()), (1, 0));
                },
            );
        }
    }
}

/// A wait for an event returns the one that lands, however many turns
/// that takes, and the one that waits without a turn.
#[test]
fn wait_returns_the_next_event() {
    connected(0.001, |lane, _| {
        let request = batch(&[4096]);
        let start = world(|w| w.turns);
        script(When::Turn(start + 3000), move || {
            sends(|c| {
                c.request(7, &request);
                c.ack(7, 0, BAD);
            })
        });
        let deadline = lane.clock() + lane.timeout();
        assert_eq!(lane.wait(deadline), Ok(Event::Request { id: 7, request }));
        let turns = world(|w| w.turns);
        assert_eq!(turns, start + 3000);
        assert!(matches!(lane.wait(deadline), Ok(Event::Ack { id: 7, .. })));
        assert_eq!(world(|w| w.turns), turns);
        // With nothing in flight there is nothing to sleep through.
        assert_eq!(lane.pace(), None);
    });
}

/// The thread that runs an idle link checks its queue pair as often as an
/// idle session checks TLS: once the state reads ERR, as the provider's
/// poll leaves it after the kernel's error, the link is fenced and retired,
/// the session's idle wait ends with ENOTCONN, before TLS is read, and
/// nothing is posted on the queue pair again.
#[test]
fn an_idle_lane_whose_queue_pair_errored_is_fenced() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &write(1, 9));
        // SAFETY: the rig's made-up queue pair, polled by this thread.
        unsafe { (*rig.queue.qp).state = ibv::IBV_QPS_ERR };
        let turns = world(|w| w.turns);
        assert_eq!(lane.idle().err(), Some(libc::ENOTCONN));
        assert!(rig.fence().is_set());
        assert_eq!(
            world(|w| (w.readable.len(), w.turns - turns)),
            (0, KEEP_WARM_CONTROL_POLLS)
        );
        // A cell the lane queues now is refused at its post, which retires
        // the link.
        let posted = rig.wire.posted(1);
        assert_eq!(lane.ack(7, 0, 0), Ok(()));
        assert_eq!(lane.poll(), Err(libc::ENOTCONN));
        assert_eq!(lane.settle(f64::MAX), Err(libc::ENOTCONN));
        assert_eq!(rig.wire.posted(1), posted);
    });
}

/// A client's REQUESTs and ACKs that wait for the session are bounded: one
/// more than EVENTS of them ends the channel, and the link goes on.
#[test]
fn events_that_wait_are_bounded() {
    for (acks, expected) in [(EVENTS - 1, Ok(())), (EVENTS, Err(libc::EPROTO))] {
        connected(0.001, |lane, rig| {
            let request = read(3);
            // The request and the retry ACKs land in one turn.
            sends(|c| {
                c.request(7, &request);
                (0..acks).for_each(|_| c.ack(7, 0, BAD));
            });
            let first = lane.poll();
            assert_eq!(
                first.map(|_| ()),
                expected,
                "{acks} retry ACKs behind a request"
            );
            if expected.is_ok() {
                assert_eq!(first, Ok(Some(Event::Request { id: 7, request })));
                assert_eq!(waiting(lane), acks);
            }
            assert!(!rig.fence().is_set());
            assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
        });
    }
}

/// A read whose slots the pool does not have waits for them, and has them
/// in the turn that brings enough back: here the turn that takes the
/// completions of the SENDs that held them.
#[test]
fn slots_wait_for_the_pool_and_resume_when_slots_return() {
    connected(0.001, |lane, rig| {
        opens(lane, 7, &read(200));
        rig.hold();
        // A SEND depth of the read in flight, and cells that wait behind
        // it: with the cells asked for below, the session's whole bound.
        const QUEUED: usize = PREPARED - 16;
        let mut slots = [0; QUEUED];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        for (sequence, &slot) in slots.iter().enumerate() {
            queues(lane, slot, 7, sequence as u64);
        }
        assert_eq!((lane.poll(), lane.poll()), (Ok(None), Ok(None)));
        assert_eq!(
            (lane.in_flight() as usize, lane.unsent()),
            (SENDS, QUEUED - SENDS)
        );
        // The pool's other slots have holders too.
        let mut rest = [0; IDLE - QUEUED];
        assert!(lane.pool().take(&mut rest));
        assert_eq!(lane.pool().free(), 0);
        let turns = world(|w| w.turns);
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(turns + 30), move || release(&wire));
        // Within the session's bound: what the call waits for is the pool.
        let mut more = [0; 16];
        assert_eq!(lane.slots(&mut more), Ok(()));
        // The SENDs completed in the turn after their release, which gave
        // the group its slots and posted the cells that waited.
        assert_eq!(world(|w| w.turns), turns + 31);
        assert_eq!(lane.pool().free(), SENDS - more.len());
        assert!(more.iter().all(|slot| slots[..SENDS].contains(slot)));
        lane.pool().give(&more);
        lane.pool().give(&rest);
        // The client takes what landed across its receive batches until every
        // queued cell has crossed and settled.
        let mut landed = 0;
        while lane.in_flight() != 0 || lane.unsent() != 0 {
            landed += received().len();
            assert_eq!(lane.poll(), Ok(None));
        }
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!(landed + received().len(), QUEUED);
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// The sessions of a link share its pool, and each has its own bound in
/// it. Two sessions that read at once each hold a bound's cells, prepared
/// and queued behind a SEND depth that does not move, and neither waits
/// for a slot. A session at its bound takes no more, with slots free: it
/// waits for its own SENDs, to its timeout while they do not complete, and
/// has its slots once they do. No call takes more than the bound.
#[test]
fn each_session_of_a_link_holds_its_own_bound_of_the_pool() {
    const B: u32 = CHANNEL + 1;
    world(|w| {
        *w = World {
            now: 100.,
            tick: 0.001,
            ..World::default()
        }
    });
    let rig = Rig::new(SLOTS);
    // SAFETY: the rig's slab outlives the pool.
    let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
    let link = RefCell::new(lane::Lane::new(Arc::clone(&pool)));
    let quiet = Cell::new(0);
    let front = |number: u32| {
        let (seat, end) = channel(Arc::clone(&pool));
        assert_eq!(link.borrow_mut().attach(number, Box::new(end)), Ok(()));
        let runner = Runner::Inline(Box::new(|| turn(&rig, &link, &quiet)));
        // SAFETY: the static table; no callback reads the native pointer.
        unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., number, runner) }.unwrap()
    };
    let (mut a, mut b) = (front(CHANNEL), front(B));
    {
        // SAFETY: as in turn().
        let r = unsafe { verbs::Runtime::direct(&*rig.context) };
        assert_eq!(link.borrow_mut().start(&r), Ok(()));
    }
    let request = read(200);
    for (number, lane) in [(CHANNEL, &mut a), (B, &mut b)] {
        on(number, |c| c.request(7, &request));
        assert_eq!(lane.poll(), Ok(Some(Event::Request { id: 7, request })));
    }
    // No SEND of the link completes from here.
    rig.hold();
    let turns = world(|w| w.turns);
    for lane in [&mut a, &mut b] {
        let mut slots = [0; PREPARED];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        for (sequence, &slot) in slots.iter().enumerate() {
            queues(lane, slot, 7, sequence as u64);
        }
    }
    // Neither session waited: the lane made no turn for either's slots.
    assert_eq!(world(|w| w.turns), turns);
    assert_eq!(pool.free(), IDLE - 2 * PREPARED);
    assert_eq!((a.poll(), b.poll()), (Ok(None), Ok(None)));
    // The link shares its SEND depth between the two, in rounds.
    assert_eq!((a.in_flight(), b.in_flight()), (32, 16));
    assert_eq!((a.unsent(), b.unsent()), (PREPARED - 32, PREPARED - 16));
    // More than a bound is never taken.
    assert_eq!(a.slots(&mut [0; PREPARED + 1]), Err(libc::EINVAL));
    // The first session is at its bound. It gets no slot, though the
    // pool has more free than it asks for: the wait ends at its timeout.
    let free = pool.free();
    assert!(free > 2 * GROUP);
    let mut more = [0; 16];
    world(|w| w.tick = 1.);
    assert_eq!(a.slots(&mut more), Err(libc::ETIMEDOUT));
    world(|w| w.tick = 0.001);
    assert_eq!(pool.free(), free);
    assert_eq!(a.in_flight() as usize + a.unsent(), PREPARED);
    // Its SENDs complete, and it has the slots in the turn that took the
    // completions.
    let turns = world(|w| w.turns);
    release(&rig.wire);
    assert_eq!(a.slots(&mut more), Ok(()));
    assert_eq!(world(|w| w.turns), turns + 1);
    pool.give(&more);
    // The client takes every cell of both reads.
    let mut landed = 0;
    for _ in 0..16 {
        landed += received().len();
        assert_eq!((a.poll(), b.poll()), (Ok(None), Ok(None)));
    }
    assert_eq!(landed, 2 * PREPARED);
    assert_eq!((a.in_flight(), a.unsent()), (0, 0));
    assert_eq!((b.in_flight(), b.unsent()), (0, 0));
    assert_eq!((rig.receives(), pool.free()), (RECEIVES, IDLE));
    assert!(!rig.fence().is_set());
    drop((a, b));
    world(|w| w.due.clear());
    CLIENT.set(None);
}

/// The wait for slots ends with the channel, and with the session: a link
/// that retires, a stop, and the lane's timeout each end it with no slot
/// taken.
#[test]
fn a_wait_for_slots_ends_with_the_lane_and_at_its_deadline() {
    for (fault, expected) in [
        ("link", libc::EPROTO),
        ("stop", libc::EINTR),
        ("deadline", libc::ETIMEDOUT),
    ] {
        let tick = if fault == "deadline" { 1.0 } else { 0.001 };
        connected(tick, |lane, rig| {
            opens(lane, 7, &read(200));
            let mut held = [0; IDLE];
            assert!(lane.pool().take(&mut held));
            let turns = world(|w| w.turns);
            match fault {
                // A cell of a channel the link never carried retires it.
                "link" => {
                    rig.damage(|bytes| {
                        bytes[12..16].copy_from_slice(&(CHANNEL + CHANNELS).to_be_bytes());
                        reseal(bytes);
                        Fate::Deliver
                    });
                    script(When::Turn(turns + 30), || sends(|c| c.ack(7, 0, BAD)));
                }
                "stop" => script(When::Turn(turns + 30), || world(|w| w.stopped = true)),
                _ => {}
            }
            let mut slots = [0; 16];
            assert_eq!(lane.slots(&mut slots), Err(expected), "{fault}");
            let spent = world(|w| w.turns) - turns;
            if fault == "link" {
                assert_eq!(spent, 30);
            } else {
                assert!(spent >= CHECK_POLLS && spent % CHECK_POLLS == 0, "{fault}");
            }
            // No slot was taken, and none is taken later for the wait that
            // ended.
            lane.pool().give(&held);
            let _ = lane.poll();
            assert_eq!(lane.pool().free(), IDLE, "{fault}");
        });
    }
}

/// A channel is busy only while the next cell of one of its requests is
/// its client's to send. A read expects its ACK once the session queued
/// every cell of the read's pass and the lane took them, and not while the
/// session has yet to answer, has queued part of the pass, or has the
/// next pass to queue. A write expects DATA while cells of the window its
/// client may send are still to land, and not while the session has every
/// cell of the window, nor before the lane took the ACK that asks for
/// more. A request its FINAL closed expects nothing.
#[test]
fn a_channel_is_busy_only_while_its_client_owes_a_cell() {
    linked(0.001, |lane, _rig, link| {
        let busy = || link.borrow().busy();
        // Queues cells of read 7 as a read's loop does, and lets the link
        // post them and the client take them so the session stays within
        // its bound.
        let queue = |lane: &mut Lane<'_>, cells: std::ops::Range<u64>| {
            for sequence in cells {
                let mut slot = [0];
                assert_eq!(lane.slots(&mut slot), Ok(()));
                queues(lane, slot[0], 7, sequence);
                // Not after the last cell of a pass here: the test says
                // when the lane takes that one.
                if sequence % 32 == 0 && sequence + 1 < READ_WINDOW {
                    assert_eq!(lane.poll(), Ok(None));
                    received();
                    assert_eq!(lane.poll(), Ok(None));
                }
            }
        };
        // The client acknowledges read 7, and the session takes the ACK.
        let acks = |lane: &mut Lane<'_>, next: u64, status: u32| {
            sends(|c| c.ack(7, next, status));
            let id = 7;
            assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        };
        assert!(!busy(), "an idle channel");

        // A READ of a window and one cell more: two passes.
        opens(lane, 7, &read(READ_WINDOW + 1));
        assert!(!busy(), "a request the session has yet to answer");
        queue(lane, 0..READ_WINDOW - 1);
        assert_eq!(lane.poll(), Ok(None));
        assert!(!busy(), "a pass one cell short");
        queue(lane, READ_WINDOW - 1..READ_WINDOW);
        assert!(!busy(), "a pass whose last cell the lane has not taken");
        assert_eq!(lane.poll(), Ok(None));
        assert!(busy(), "a pass the lane has: the ACK is next");
        received();
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert!(busy(), "a pass that landed");
        acks(lane, READ_WINDOW, 0);
        assert!(!busy(), "the next pass, not queued");
        queue(lane, READ_WINDOW..READ_WINDOW + 1);
        assert_eq!(lane.poll(), Ok(None));
        assert!(busy(), "the last pass");
        // A retry ACK asks for the pass again.
        acks(lane, READ_WINDOW, BAD);
        assert!(!busy(), "a pass to send again");
        queue(lane, READ_WINDOW..READ_WINDOW + 1);
        assert_eq!(lane.poll(), Ok(None));
        assert!(busy(), "the pass sent again");
        acks(lane, READ_WINDOW + 1, 0);
        assert!(!busy() && !lane.open(7), "a read its last ACK closed");
        // A read the session refuses expects nothing.
        opens(lane, 8, &read(1));
        assert_eq!(lane.last(8, libc::EACCES, true, None), Ok(()));
        assert!(!busy(), "a refused read");
        received();
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        received();

        // A write of a window of data and 8 cells more, behind its table.
        let request = write(1, (WRITE_WINDOW + 8) * PAYLOAD as u64);
        let cells = WRITE_WINDOW + 9;
        // The client sends cells of the write, and the session takes them.
        let lands = |lane: &mut Lane<'_>, cells: std::ops::Range<u64>| {
            for sequence in cells {
                sends(|c| c.write_cell(9, &request, sequence));
                let Ok(Some(Event::Data {
                    id: 9,
                    sequence: found,
                    slot,
                    ..
                })) = lane.poll()
                else {
                    panic!("cell {sequence} of the write is a DATA event");
                };
                assert_eq!(found, sequence);
                lane.free(&[slot]);
            }
        };
        opens(lane, 9, &request);
        assert!(busy(), "a write's first window, which follows its REQUEST");
        lands(lane, 0..WRITE_WINDOW);
        assert!(busy(), "a window one cell short");
        lands(lane, WRITE_WINDOW..WRITE_WINDOW + 1);
        assert!(!busy(), "a window the session has, and commits");
        assert_eq!(lane.ack(9, WRITE_WINDOW + 1, 0), Ok(()));
        assert!(!busy(), "an ACK the lane has not taken");
        assert_eq!(lane.poll(), Ok(None));
        assert!(busy(), "the window the ACK asked for");
        lands(lane, WRITE_WINDOW + 1..cells);
        assert!(!busy(), "a write whose last cell landed");
        // A retry ACK asks for the window's cells again, from one of them.
        assert_eq!(lane.ack(9, WRITE_WINDOW + 3, libc::EBADMSG), Ok(()));
        assert!(!busy(), "a retry ACK the lane has not taken");
        assert_eq!(lane.poll(), Ok(None));
        assert!(busy(), "the cells the retry asked for");
        lands(lane, WRITE_WINDOW + 3..cells);
        assert!(!busy(), "the cells sent again");
        assert_eq!(lane.last(9, 0, false, Some(&response(9, 0))), Ok(()));
        assert!(!busy(), "a write its FINAL closed");
        // A write the session refuses while its client still sends.
        opens(lane, 10, &request);
        assert!(busy());
        let refusal = response(10, libc::EROFS as u32);
        assert_eq!(lane.last(10, libc::EROFS, true, Some(&refusal)), Ok(()));
        assert!(!busy(), "a refused write");
        sends(|c| c.write_cell(10, &request, 0));
        assert_eq!(lane.poll(), Ok(None));
        assert!(!busy(), "the DATA of a write that closed");
        received();
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        received();
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// What a test that watches a channel's need asks of it and of its link,
/// after a turn.
struct Watch<'a> {
    probe: Box<dyn Fn(u64) -> (Need, bool, Option<u64>) + 'a>,
    link: &'a RefCell<lane::Lane>,
}
impl Watch<'_> {
    fn new<'a>(lane: &Lane<'_>, link: &'a RefCell<lane::Lane>) -> Watch<'a> {
        Watch {
            probe: Box::new(lane.probe()),
            link,
        }
    }
    fn need(&self) -> Need {
        (self.probe)(0).0
    }
    fn listens(&self) -> bool {
        (self.probe)(0).1
    }
    fn pace(&self) -> lane::Pace {
        self.link.borrow().pace()
    }
    /// The link's SENDs in flight can have crossed by this.
    fn crossed(&self) -> Instant {
        self.link.borrow().crossed().expect("SENDs in flight")
    }
}
/// The need of a channel that watches cell `sequence` of request `request`.
fn watches(request: u64, sequence: u64) -> Need {
    Need::Answer(Trigger { request, sequence })
}
/// The crossing of one cell at the link's rate.
fn cell_crossing() -> Duration {
    let now = Instant::now();
    pace::crossed(now, CELL as u64) - now
}

/// A batch's successor cell is where its client may first offer to open
/// the next batch behind it: the end of the first entry after which at
/// most SUCCESSOR_LEAD_BYTES of the batch are left, as the client finds its
/// entries ready one whole entry at a time (port_batch.rs).
#[test]
fn the_successor_cell_is_where_the_client_may_offer_a_batch_behind() {
    const MIB: u32 = protocol::TLSharePayloadBytes as u32;
    // The client's offer: its ready cells move to each entry's end in
    // turn, and it offers once one is ready and the entries not ready hold
    // at most the lead. The cell whose landing made it offer.
    let offered = |lengths: &[u32]| {
        let mut ready = 0;
        for whole in 1..=lengths.len() {
            ready += cell::cells(u64::from(lengths[whole - 1]));
            let left: usize = lengths[whole..].iter().map(|&length| length as usize).sum();
            if ready > 0 && left <= SUCCESSOR_LEAD_BYTES {
                return ready - 1;
            }
        }
        unreachable!("no entry is left after the last");
    };
    let cases: [(&[u32], u64); 8] = [
        (&[MIB], 15),
        (&[MIB; 2], 15),
        (&[MIB; 4], 15),
        (&[MIB; 5], 31),
        (&[MIB; 8], 79),
        (&[MIB; 12], 143),
        (&[4096, MIB, MIB, MIB, MIB], 16),
        (&[4096; 3], 0),
    ];
    for (lengths, cell) in cases {
        assert_eq!(successor(batch(lengths).entries()), cell, "{lengths:?}");
        assert_eq!(offered(lengths), cell, "{lengths:?}");
    }
}

/// A stream READ's successor cell is where `port_read` first stages the next
/// contiguous READ: after a whole group (bank) has landed and at most
/// `READ_SUCCESSOR_LEAD_GROUPS` (4) groups remain, and None for a READ of at
/// most one group.
#[test]
fn the_read_successor_cell_is_where_the_client_may_stage_a_read_behind() {
    let g = GROUP as u64;
    let lead = READ_SUCCESSOR_LEAD_GROUPS as u64 * g;
    let staged = |cells: u64| {
        let mut first = 0;
        while first < cells {
            first += (cells - first).min(g);
            if first < cells && cells - first <= lead {
                return Some(first - 1);
            }
        }
        None
    };
    for cells in [
        1, 16, 48, 49, 96, 144, 145, 192, 240, 241, 288, 289, 336, 337, 384, 480,
    ] {
        assert_eq!(read_successor(cells), staged(cells), "{cells}");
    }
    assert_eq!(read_successor(48), None);
    assert_eq!(read_successor(49), Some(47));
    assert_eq!(read_successor(96), Some(47));
    assert_eq!(read_successor(240), Some(47));
    assert_eq!(read_successor(241), Some(95));
    assert_eq!(read_successor(288), Some(95));
    assert_eq!(read_successor(289), Some(143));
    assert_eq!(read_successor(336), Some(143));
    assert_eq!(read_successor(337), Some(191));
    assert_eq!(read_successor(384), Some(191));
    assert_eq!(read_successor(480), Some(287));
}

/// A read's pass names its last cell for the link's thread to watch from
/// the turn the lane takes it: the ACK cannot land before that cell has
/// crossed and the ACK has crossed back, so the thread naps toward that,
/// and polls once the cell's SEND completed. Of two reads the pass taken
/// first is watched. A read's last ACK moves the watch to the other, and
/// the last read's leaves the session listening for its next REQUEST.
#[test]
fn a_handed_pass_waits_for_its_last_cell_to_cross() {
    linked(0.001, |lane, rig, link| {
        let watch = Watch::new(lane, link);
        let c = cell_crossing();
        rig.hold();
        opens(lane, 7, &read(3));
        assert_eq!(
            watch.need(),
            Need::Idle,
            "a request the session has yet to answer"
        );
        for sequence in 0..3 {
            serves(lane, 7, sequence);
        }
        assert_eq!(watch.need(), Need::Idle, "a pass the lane has not taken");
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(watch.need(), watches(7, 2), "a pass the lane took");
        let first = watch.crossed();
        assert_eq!(watch.pace(), lane::Pace::Until(first));
        // A second read's pass, taken after the first's.
        opens(lane, 8, &read(2));
        serves(lane, 8, 0);
        serves(lane, 8, 1);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(watch.need(), watches(7, 2));
        assert_eq!(watch.pace(), lane::Pace::Until(first + c));
        // Both passes crossed: their ACKs may land at any moment.
        release(&rig.wire);
        assert_eq!(lane.poll(), Ok(None));
        let polls = lane::Pace::Poll(Hold::ANSWER);
        assert_eq!((watch.need(), watch.pace()), (watches(7, 2), polls));
        assert_eq!(received().len(), 5);
        sends(|c| c.ack(7, 3, 0));
        let (id, next, status) = (7, 3, 0);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert_eq!((watch.need(), watch.pace()), (watches(8, 1), polls));
        assert!(!watch.listens(), "a read left");
        sends(|c| c.ack(8, 2, 0));
        let (id, next) = (8, 2);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(watch.listens(), "the last read's last ACK");
        // Nothing else on the link to nap toward: the listener polls.
        let listens = lane::Pace::Poll(Hold::LISTEN);
        assert_eq!((watch.need(), watch.pace()), (Need::Listen, listens));
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A retry ACK asks for a pass again from a cell: nothing is watched until
/// the lane takes the pass's last cell anew, and then that cell is, not
/// the one sent before.
#[test]
fn a_pass_sent_again_is_watched_from_its_own_last_cell() {
    linked(0.001, |lane, rig, link| {
        let watch = Watch::new(lane, link);
        opens(lane, 7, &read(3));
        for sequence in 0..3 {
            serves(lane, 7, sequence);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(received().len(), 3);
        assert_eq!(lane.poll(), Ok(None));
        let polls = lane::Pace::Poll(Hold::ANSWER);
        assert_eq!((watch.need(), watch.pace()), (watches(7, 2), polls));
        sends(|c| c.ack(7, 1, BAD));
        let (id, next, status) = (7, 1, BAD);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert_eq!(watch.need(), Need::Idle, "a pass to send again");
        rig.hold();
        serves(lane, 7, 1);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(watch.need(), Need::Idle, "a pass one cell short");
        serves(lane, 7, 2);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(watch.need(), watches(7, 2), "the pass sent again");
        assert_eq!(watch.pace(), lane::Pace::Until(watch.crossed()));
        release(&rig.wire);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(watch.pace(), polls);
        assert_eq!(received().len(), 2);
        sends(|c| c.ack(7, 3, 0));
        let (next, status) = (3, 0);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(watch.listens());
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A batch names its successor cell first: once that cell landed its
/// client may open the next batch. Once the next batch opened, the first's
/// last cell is the one its client answers next, and with the SEND depth
/// in flight behind it the watch stays there. The batch behind names its
/// own cells once the first's last ACK closed the first.
#[test]
fn a_batch_watches_its_successor_cell_then_its_last() {
    const MIB: u32 = protocol::TLSharePayloadBytes as u32;
    linked(0.001, |lane, rig, link| {
        let watch = Watch::new(lane, link);
        let c = cell_crossing();
        rig.hold();
        opens(lane, 7, &batch(&[MIB, MIB]));
        for sequence in 0..32 {
            serves(lane, 7, sequence);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(link.borrow().in_flight(), 32);
        // The 32 cells cross one after the other.
        let x = watch.crossed();
        assert_eq!(watch.need(), watches(7, 15), "the successor cell");
        assert_eq!(watch.pace(), lane::Pace::Until(x - 15 * c));
        // The successor opens: its client answers the first's last cell
        // next.
        opens(lane, 8, &batch(&[MIB]));
        assert_eq!(watch.need(), watches(7, 31), "the first's last cell");
        assert_eq!(watch.pace(), lane::Pace::Until(x));
        // The successor's cells behind it, to the SEND depth.
        for sequence in 0..16 {
            serves(lane, 8, sequence);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(link.borrow().in_flight() as usize, SENDS);
        assert_eq!(watch.need(), watches(7, 31));
        assert_eq!(watch.pace(), lane::Pace::Until(x + c));
        release(&rig.wire);
        assert_eq!(lane.poll(), Ok(None));
        let polls = lane::Pace::Poll(Hold::ANSWER);
        assert_eq!(watch.pace(), polls);
        assert_eq!(received().len(), SENDS);
        sends(|c| c.ack(7, 32, 0));
        let (id, next, status) = (7, 32, 0);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert_eq!((watch.need(), watch.pace()), (watches(8, 15), polls));
        assert!(!watch.listens(), "a batch left");
        sends(|c| c.ack(8, 16, 0));
        let (id, next) = (8, 16);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(watch.listens(), "the last batch's ACK");
        let listens = lane::Pace::Poll(Hold::LISTEN);
        assert_eq!((watch.need(), watch.pace()), (Need::Listen, listens));
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A CANCEL closes its read as it lands, so the turn that takes it moves
/// the watch to the read that is left before the link plans its wait,
/// whatever the session does.
#[test]
fn a_cancel_moves_the_watch_before_the_link_paces() {
    linked(0.001, |lane, rig, link| {
        let watch = Watch::new(lane, link);
        let c = cell_crossing();
        rig.hold();
        opens(lane, 7, &read(2));
        opens(lane, 8, &read(1));
        serves(lane, 7, 0);
        serves(lane, 7, 1);
        serves(lane, 8, 0);
        assert_eq!(lane.poll(), Ok(None));
        let x = watch.crossed();
        assert_eq!(watch.need(), watches(7, 1));
        assert_eq!(watch.pace(), lane::Pace::Until(x));
        // The CANCEL lands in a turn of the link's, which queues its FINAL
        // behind the cells in flight.
        sends(|c| c.cancel(7));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
        assert_eq!(watch.need(), watches(8, 0));
        assert_eq!(watch.pace(), lane::Pace::Until(x + c));
        assert!(!watch.listens(), "a read left");
        release(&rig.wire);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(received().len(), 4);
        sends(|c| c.ack(8, 1, 0));
        let (id, next, status) = (8, 1, 0);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(watch.listens());
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// The lane's thread starts the session listening for its next REQUEST at
/// the ACK that closes the session's last read, and at the CANCEL of a
/// read the session took up when no read is left, and stops at the next
/// REQUEST that lands. The CANCEL of a read whose landing the session has
/// not taken, and an ACK with a read left, start nothing.
#[test]
fn a_last_ack_or_cancel_listens_until_a_request_lands() {
    connected(0.001, |lane, _rig| {
        let probe = lane.probe();
        let listens = || probe(0).1;
        // A read served and acknowledged.
        opens(lane, 7, &read(1));
        serves(lane, 7, 0);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(received().len(), 1);
        sends(|c| c.ack(7, 1, 0));
        let (id, next, status) = (7, 1, 0);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(listens(), "a read its last ACK closed");
        assert_eq!(probe(0).0, Need::Listen);
        // The next REQUEST, which the session takes up, then its CANCEL.
        opens(lane, 8, &read(1));
        assert!(!listens(), "a REQUEST that landed");
        assert!(lane.landed(8).is_some());
        sends(|c| c.cancel(8));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 8 })));
        assert!(listens(), "a read the session took up, cancelled");
        // The CANCEL of a read the session has not taken up.
        opens(lane, 9, &read(1));
        sends(|c| c.cancel(9));
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 9 })));
        assert!(!listens(), "a read the session never took up");
        // Two batches: the first's last ACK leaves the second.
        opens(lane, 10, &batch(&[4096]));
        opens(lane, 11, &batch(&[4096]));
        serves(lane, 10, 0);
        serves(lane, 11, 0);
        assert_eq!(lane.poll(), Ok(None));
        received();
        sends(|c| c.ack(10, 1, 0));
        let (id, next) = (10, 1);
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(!listens(), "a batch left");
        sends(|c| c.ack(11, 1, 0));
        let id = 11;
        assert_eq!(lane.poll(), Ok(Some(Event::Ack { id, next, status })));
        assert!(listens(), "the last batch's ACK");
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        received();
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A channel that ended, and one whose session left, watch no cell and do
/// not listen: the lane's thread asks nothing of them, and a publish after,
/// as the lane's next feed of the channel makes, changes none of that. A
/// seat that leaves keeps its requests, and its End stays on the lane until
/// the lane's owner detaches it, so its read's last cell or its write's
/// window must not hold the thread polling meanwhile. No lane path feeds a
/// channel after its end: for one that ended, the publish checks a guard
/// that only defends.
#[test]
fn a_channel_that_ended_or_whose_seat_left_watches_nothing() {
    // Publishes as the lane's next feed of the channel would.
    fn publish(shared: &Shared) {
        shared.publish(&shared.lock());
    }
    let mut slab = vec![0; SLOT * 4];
    let pool = Arc::new(Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, 4).unwrap());
    // A read whose pass's last cell the lane took, as the lane's thread
    // publishes it, and a session that listens.
    let watched = |seat: &Seat, end: &mut End| {
        land_request(end, &pool, 7, &read(1));
        let shared = &seat.0;
        let mut state = shared.lock();
        state.requests.handed(7, 0, 1);
        shared.publish(&state);
        drop(state);
        assert_eq!(shared.need(), watches(7, 0));
        shared.listening.store(true, Ordering::Release);
    };
    let (seat, mut end) = channel(Arc::clone(&pool));
    watched(&seat, &mut end);
    end.end(libc::EIO, false);
    assert_eq!(seat.0.need(), Need::Idle, "a channel that ended");
    assert!(!seat.0.listening.load(Ordering::Acquire));
    publish(&seat.0);
    assert_eq!(seat.0.need(), Need::Idle, "a channel that ended, published");
    let (seat, mut end) = channel(Arc::clone(&pool));
    watched(&seat, &mut end);
    let shared = Arc::clone(&seat.0);
    drop(seat);
    assert_eq!(shared.need(), Need::Idle, "a session that left");
    assert!(!shared.listening.load(Ordering::Acquire));
    publish(&shared);
    assert_eq!(shared.need(), Need::Idle, "a read whose session left");
    drop(end);
    // A write whose first window is due.
    let (seat, mut end) = channel(Arc::clone(&pool));
    land_request(
        &mut end,
        &pool,
        9,
        &write(1, (WRITE_WINDOW + 2) * PAYLOAD as u64),
    );
    assert_eq!(seat.0.need(), Need::Poll(Hold::EXPECTS));
    let shared = Arc::clone(&seat.0);
    drop(seat);
    publish(&shared);
    assert!(!shared.expects.load(Ordering::Acquire));
    assert_eq!(shared.need(), Need::Idle, "a write whose session left");
    drop(end);
    assert_eq!(pool.free(), 4);
}

/// A session that listens and needs nothing else says Listen, so its
/// link's thread may nap toward another target, capped. Beside a flag of
/// the channel's that holds the thread polling it adds its own cause, and
/// beside an answer the channel watches, which a session that listens
/// never has, it holds the thread polling, so no nap passes the answer's
/// floor.
#[test]
fn listening_yields_to_every_hold_that_polls() {
    let mut slab = vec![0; SLOT * 4];
    let pool = Arc::new(Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, 4).unwrap());
    let (seat, end) = channel(Arc::clone(&pool));
    let shared = &seat.0;
    let set = |flag: &AtomicBool, on: bool| flag.store(on, Ordering::Release);
    assert_eq!(shared.need(), Need::Idle);
    set(&shared.listening, true);
    assert_eq!(shared.need(), Need::Listen, "listening alone");
    set(&shared.starved, true);
    assert_eq!(shared.need(), Need::Poll(Hold::STARVED | Hold::LISTEN));
    set(&shared.starved, false);
    set(&shared.expects, true);
    assert_eq!(shared.need(), Need::Poll(Hold::EXPECTS | Hold::LISTEN));
    set(&shared.expects, false);
    set(&shared.answers, true);
    assert_eq!(shared.need(), Need::Poll(Hold::LISTEN), "beside an answer");
    set(&shared.listening, false);
    assert_eq!(shared.need(), watches(0, 0), "the answer alone");
    set(&shared.answers, false);
    assert_eq!(shared.need(), Need::Idle);
    drop(seat);
    drop(end);
    assert_eq!(pool.free(), 4);
}

/// A write holds the link's thread polling while DATA of the window its
/// client may send is still to land: from its REQUEST, and from when the
/// lane took the ACK that asks for the next window, until the window's
/// last cell landed. A write its FINAL closed holds it no more.
#[test]
fn a_write_polls_while_its_data_is_due() {
    connected(0.001, |lane, _rig| {
        let probe = lane.probe();
        let need = || probe(0).0;
        // A window of data and 2 cells more, behind its table.
        let request = write(1, (WRITE_WINDOW + 2) * PAYLOAD as u64);
        let cells = WRITE_WINDOW + 3;
        let lands = |lane: &mut Lane<'_>, cells: std::ops::Range<u64>| {
            for sequence in cells {
                sends(|c| c.write_cell(9, &request, sequence));
                let Ok(Some(Event::Data { slot, .. })) = lane.poll() else {
                    panic!("cell {sequence} of the write is a DATA event");
                };
                lane.free(&[slot]);
            }
        };
        opens(lane, 9, &request);
        assert_eq!(
            need(),
            Need::Poll(Hold::EXPECTS),
            "the first window follows the REQUEST"
        );
        lands(lane, 0..WRITE_WINDOW);
        assert_eq!(need(), Need::Poll(Hold::EXPECTS), "a window one cell short");
        lands(lane, WRITE_WINDOW..WRITE_WINDOW + 1);
        assert_eq!(need(), Need::Idle, "a window the session has");
        assert_eq!(lane.ack(9, WRITE_WINDOW + 1, 0), Ok(()));
        assert_eq!(need(), Need::Idle, "an ACK the lane has not taken");
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(
            need(),
            Need::Poll(Hold::EXPECTS),
            "the window the ACK asked for"
        );
        lands(lane, WRITE_WINDOW + 1..cells);
        assert_eq!(need(), Need::Idle, "a write whose every cell landed");
        let answer = response(9, 0);
        assert_eq!(lane.last(9, 0, false, Some(&answer)), Ok(()));
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(need(), Need::Idle, "a write its FINAL closed");
        received();
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        received();
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A session that listens for its next REQUEST tells its link's thread,
/// which then naps capped beside another target or polls, and wakes it
/// once as it starts to, so a nap begun before ends: idle() listens
/// through its keep-warm second, and not while it sleeps on TLS nor once
/// it returns.
#[test]
fn a_listening_front_lets_its_link_nap_capped_and_wakes_it_once() {
    woken(|lane, _rig, _turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        let probe = lane.probe();
        assert_eq!(probe(0).0, Need::Idle);
        lane.listen(true);
        assert_eq!((probe(0).0, woken()), (Need::Listen, 1));
        assert!(probe(0).1, "a session that listens");
        lane.listen(true);
        assert_eq!(woken(), 1, "a session that listens already");
        lane.listen(false);
        assert_eq!((probe(0).0, woken()), (Need::Idle, 1));
        lane.listen(true);
        assert_eq!(woken(), 2, "a session that listens again");
        lane.listen(false);
    });
    connected(0.001, |lane, _rig| {
        let probe = lane.probe();
        let needs = Rc::new(RefCell::new(Vec::new()));
        // Within the keep-warm second, then asleep on TLS.
        for at in [100.5, 101.6] {
            let (needs, probe) = (Rc::clone(&needs), probe.clone());
            script(When::Time(at), move || needs.borrow_mut().push(probe(0).0));
        }
        let request = batch(&[4096]);
        script(When::Time(102.0), move || sends(|c| c.request(7, &request)));
        assert!(matches!(
            lane.idle(),
            Ok(Idle::Event(Event::Request { id: 7, .. }))
        ));
        assert_eq!(*needs.borrow(), [Need::Listen, Need::Idle]);
        assert_eq!(probe(0).0, Need::Idle, "a session that took its REQUEST");
    });
}

/// Lands a REQUEST that opens `request` as `id` in `end`, as the lane's
/// thread hands one over: from a slot of `pool`, which goes back after.
fn land_request(end: &mut End, pool: &Pool, id: u64, request: &cell::Request) {
    let mut record = [0; size_of::<protocol::TLShareCellRequest>()];
    cell::encode_request(request, &mut record);
    let mut slot = [0];
    assert!(pool.take(&mut slot));
    // SAFETY: a slot the test holds, at least a cell long.
    unsafe {
        ptr::copy_nonoverlapping(record.as_ptr(), pool.at(slot[0]).add(HEADER), record.len())
    };
    let mut header = cell::Header::data(CHANNEL, id, 0, 0, &record, false, crc::checksum);
    header.kind = REQUEST;
    let landed = Landed {
        slot: slot[0],
        header,
    };
    assert_eq!(end.land(pool, landed), Ok(()));
    pool.give(&slot);
}

/// Rests with `rest` from count `seen` until one rest lasts its whole
/// slice: how long that rest took. A park may end early with the count
/// unchanged, as the kernel allows, and the front then rests again, as
/// every loop around its rests does. A rest that ends any other way fails.
fn sliced(lane: &Lane<'_>, seen: u32, mut rest: impl FnMut() -> Option<Rest>) -> Duration {
    loop {
        let start = Instant::now();
        match rest() {
            Some(Rest::Slice) => return start.elapsed(),
            Some(Rest::Woken) if lane.changes() == seen => {}
            other => panic!(
                "a rest from count {seen} ended as {other:?} at count {}",
                lane.changes()
            ),
        }
    }
}

/// A front whose lane another thread turns parks while it waits, and wakes
/// no thread for it: with nothing to end it, a park lasts its slice, and a
/// REQUEST that lands ends it.
#[test]
fn a_rest_parks_until_a_cell_lands_and_wakes_no_link() {
    world(|w| *w = World::default());
    let mut slab = vec![0; SLOT * 4];
    let pool = Arc::new(Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, 4).unwrap());
    let (seat, mut end) = channel(Arc::clone(&pool));
    let wakes = AtomicUsize::new(0);
    let runner = Runner::Thread(Box::new(|| {
        wakes.fetch_add(1, Ordering::Relaxed);
    }));
    // SAFETY: the static table; no callback reads the native pointer.
    let mut lane = unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., CHANNEL, runner) }.unwrap();
    let parking = lane.parking();
    let seen = lane.changes();
    assert!(sliced(&lane, seen, || Some(lane.rest(seen))) >= SPIN + SLICE);
    // The REQUEST lands once the front parks, from another thread: a park
    // that it ends, or the next one, which finds the count moved, ends
    // the rests.
    let request = batch(&[4096]);
    thread::scope(|scope| {
        scope.spawn(|| {
            until("the park", &parking);
            land_request(&mut end, &pool, 7, &request);
        });
        let rest = loop {
            match lane.rest(seen) {
                Rest::Slice => {}
                Rest::Woken if lane.changes() == seen => {}
                rest => break rest,
            }
        };
        assert_ne!(rest, Rest::Slice);
    });
    assert!(!parking());
    assert_eq!(lane.poll(), Ok(Some(Event::Request { id: 7, request })));
    assert_eq!(wakes.load(Ordering::Relaxed), 0, "a rest wakes no link");
    drop(lane);
    drop(end);
    assert_eq!(pool.free(), 4);
}

/// A poll at the count of a poll that found no event looks at nothing, so
/// an event queued with no signal, which moves no count, waits there. After
/// `relook` the next poll takes it under the lock, and one that then finds
/// nothing leaves the front quiet at the same count, so it rests from it.
#[test]
fn a_relook_takes_an_event_that_came_with_no_signal() {
    let mut slab = vec![0; SLOT * 4];
    let pool = Arc::new(Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, 4).unwrap());
    let (seat, end) = channel(Arc::clone(&pool));
    let runner = Runner::Thread(Box::new(|| ()));
    // SAFETY: the static table; no callback reads the native pointer.
    let mut lane = unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., CHANNEL, runner) }.unwrap();
    let seen = lane.changes();
    assert_eq!(lane.poll(), Ok(None));
    assert_eq!(
        lane.seat.0.lock().requests.queue(Event::Cancel { id: 7 }),
        Ok(())
    );
    assert_eq!(lane.changes(), seen);
    assert_eq!(lane.poll(), Ok(None), "a poll at the quiet count");
    lane.relook();
    assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
    lane.relook();
    assert_eq!(lane.poll(), Ok(None));
    assert_eq!(lane.quiet.get(), Some(seen));
    drop(lane);
    drop(end);
    assert_eq!(pool.free(), 4);
}

/// A loop that read the count before it looked at what it waits for rests
/// from that count, not from its poll's: a change between the look and
/// the poll, here a helper's part, which brings no event, ends the rest at
/// once, where a rest from the poll's count lasts a slice. With nothing
/// changed since the look, the rest lasts its slice.
#[test]
fn a_change_between_a_look_and_the_poll_ends_the_rest_at_once() {
    woken(|lane, _rig, _turns, wakes| {
        let notify = lane.notifier();
        let seen = lane.changes();
        notify();
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.pace_since(seen), None);
        // From the poll's count.
        let polled = lane.changes();
        assert!(sliced(lane, polled, || lane.pace()) >= SPIN + SLICE);
        let seen = lane.changes();
        assert_eq!(lane.poll(), Ok(None));
        assert!(sliced(lane, seen, || lane.pace_since(seen)) >= SPIN + SLICE);
        // A change after the poll ends it too.
        notify();
        assert_eq!(lane.pace_since(seen), Some(Rest::Watched));
        assert_eq!(wakes.load(Ordering::Relaxed), 0, "a rest wakes no link");
    });
}

/// The lane's feed moves the count a front parks on only for what a front
/// waits for: the request whose last cell on the link completed, the mark
/// a read set for room for its next group, and the slots a front waits
/// for. Cells it takes, posts and sees complete move nothing else.
#[test]
fn feed_signals_only_a_grant_a_drained_request_or_a_threshold() {
    connected(0.001, |lane, _rig| {
        let shared = Arc::clone(&lane.seat.0);
        let version = || shared.version.load(Ordering::SeqCst);
        // The lane posts a turn's cells in one turn and learns of their
        // completion in the next.
        opens(lane, 7, &read(64));
        let opened = version();
        for sequence in 0..2 {
            serves(lane, 7, sequence);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(version(), opened, "cells taken and posted");
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(version(), opened + 1, "a request whose cells all completed");
        // A read that waits for room until 10 cells are left: the client's
        // 60 receives take all but 4 of the 64 cells, which stay on the
        // link until it posts more.
        for sequence in 2..64 {
            serves(lane, 7, sequence);
        }
        assert!(!lane.fits(PREPARED - 10, PREPARED));
        let marked = version();
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.poll(), Ok(None));
        assert!(lane.owed(7) > 10);
        assert_eq!(version(), marked, "completions above the mark");
        while lane.owed(7) > 10 {
            assert_eq!(lane.poll(), Ok(None));
        }
        assert_eq!((lane.owed(7), version()), (4, marked + 1), "the mark");
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(version(), marked + 1, "the mark is spent");
        // The client takes the cells and posts receives: the last cells
        // complete, and the request drains.
        assert_eq!(received().len(), 60);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!((lane.owed(7), version()), (0, marked + 2));
        assert_eq!(received().len(), 4);
        // Room again: no mark.
        assert!(lane.fits(PREPARED, PREPARED));
        // The slots a front waits for.
        let granted = version();
        {
            let mut state = shared.lock();
            state.want = 4;
            shared.work.store(true, Ordering::Release);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(version(), granted + 1, "a grant");
        let mut state = shared.lock();
        assert_eq!(state.granted.len(), 4);
        lane.pool().give(&state.granted);
        state.granted.clear();
        state.want = 0;
    });
}

/// `Lane::fits` publishes the SEND completions needed to reach its mark so
/// the link caps its nap to that horizon, wakes the link if nothing waits
/// unsent behind a long nap, and clears the refill target once completions
/// meet the mark (or the channel ends).
#[test]
fn fits_publishes_refill_horizon_and_clears_it_once_met() {
    linked(0.001, |lane, rig, link| {
        let watch = Watch::new(lane, link);
        let c = cell_crossing();
        rig.hold();
        opens(lane, 7, &read(200));
        for sequence in 0..SENDS as u64 {
            serves(lane, 7, sequence);
        }
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(link.borrow().in_flight() as usize, SENDS);
        let x = watch.crossed();
        // No mark and nothing unsent: full crossing target.
        assert_eq!(lane.seat.0.refill.load(Ordering::Acquire), 0);
        assert_eq!(watch.pace(), lane::Pace::Until(x));
        // Asking for PREPARED - 40 cells when 48 are owed sets low = 40 -> need 8.
        assert!(!lane.fits(PREPARED - 40, PREPARED));
        assert_eq!(lane.seat.0.refill.load(Ordering::Acquire), 8);
        assert_eq!(watch.pace(), lane::Pace::Until(x - c * (SENDS - 8) as u32));
        // Release the wire: SENDs complete, mark is met, refill clears to 0.
        release(&rig.wire);
        assert_eq!(lane.poll(), Ok(None));
        assert_eq!(lane.seat.0.refill.load(Ordering::Acquire), 0);
        assert_eq!(received().len(), SENDS);
        assert_eq!(lane.pool().free(), IDLE);
    });
    // On a threaded lane with nothing unsent, failing `fits` wakes the link
    // once so an in-progress nap re-evaluates to the shorter refill horizon.
    woken(|lane, rig, turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        opened(lane, turns, 7, &read(200));
        rig.hold();
        for sequence in 0..SENDS as u64 {
            serves(lane, 7, sequence);
        }
        turns();
        turns();
        assert_eq!((lane.in_flight() as usize, lane.unsent()), (SENDS, 0));
        let before = woken();
        assert!(!lane.fits(PREPARED - 40, PREPARED));
        assert_eq!(woken(), before + 1, "first unsent=0 mark wakes link");
        assert!(!lane.fits(PREPARED - 40, PREPARED));
        assert_eq!(woken(), before + 1, "repeated mark needs no extra wake");
        release(&rig.wire);
        turns();
        assert_eq!(lane.seat.0.refill.load(Ordering::Acquire), 0);
        received();
    });
}

/// Three sessions on one 524-slot link can each hold their full 144-cell
/// prepared bound concurrently while still leaving room for control cells,
/// and a fourth waits in order until SENDs complete.
#[test]
fn three_sessions_hold_their_full_prepared_bound_on_one_link() {
    world(|w| {
        *w = World {
            now: 100.,
            tick: 0.001,
            ..World::default()
        }
    });
    let rig = Rig::new(SLOTS);
    // SAFETY: the rig's slab outlives the pool.
    let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
    let link = RefCell::new(lane::Lane::new(Arc::clone(&pool)));
    let quiet = Cell::new(0);
    let front = |number: u32| {
        let (seat, end) = channel(Arc::clone(&pool));
        assert_eq!(link.borrow_mut().attach(number, Box::new(end)), Ok(()));
        let runner = Runner::Inline(Box::new(|| turn(&rig, &link, &quiet)));
        // SAFETY: the static table; no callback reads the native pointer.
        unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., number, runner) }.unwrap()
    };
    let mut lanes = [front(CHANNEL), front(CHANNEL + 1), front(CHANNEL + 2)];
    let mut fourth = front(CHANNEL + 3);
    {
        // SAFETY: as in turn().
        let r = unsafe { verbs::Runtime::direct(&*rig.context) };
        assert_eq!(link.borrow_mut().start(&r), Ok(()));
    }
    let request = read(200);
    for (idx, lane) in lanes.iter_mut().enumerate() {
        on(CHANNEL + idx as u32, |c| c.request(7, &request));
        assert_eq!(lane.poll(), Ok(Some(Event::Request { id: 7, request })));
    }
    on(CHANNEL + 3, |c| c.request(7, &request));
    assert_eq!(fourth.poll(), Ok(Some(Event::Request { id: 7, request })));
    rig.hold();
    for lane in &mut lanes {
        let mut slots = [0; PREPARED];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        for (sequence, &slot) in slots.iter().enumerate() {
            queues(lane, slot, 7, sequence as u64);
        }
    }
    assert_eq!(pool.free(), IDLE - 3 * PREPARED);
    assert_eq!(pool.free(), CONTROL);
    // Fourth session asks for a full group (48 > 32 free): waits for SENDs.
    let turns = world(|w| w.turns);
    let wire = Arc::clone(&rig.wire);
    script(When::Turn(turns + 10), move || release(&wire));
    let mut group = [0; GROUP];
    assert_eq!(fourth.slots(&mut group), Ok(()));
    pool.give(&group);
    // Drain all 3 * PREPARED cells cleanly.
    let mut landed = 0;
    for _ in 0..32 {
        landed += received().len();
        for lane in &mut lanes {
            assert_eq!(lane.poll(), Ok(None));
        }
    }
    assert_eq!(landed, 3 * PREPARED);
    assert_eq!((rig.receives(), pool.free()), (RECEIVES, IDLE));
    drop((lanes, fourth));
    world(|w| w.due.clear());
    CLIENT.set(None);
}

/// A session that waits between requests on a link another thread turns
/// watches for its next REQUEST, then parks a slice at a time; a REQUEST
/// that lands while it parks is its next event. Its clock stands still, so
/// its keep-warm parks until the REQUEST comes.
#[test]
fn idle_spins_then_parks_and_takes_a_request_that_lands() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    let request = batch(&[4096]);
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let (parks, parking) = mpsc::channel();
        let session = running.session(CHANNEL, &FROZEN, move |lane| {
            parks.send(lane.parking()).unwrap();
            lane.idle()
        });
        running.starts(&rig, 1);
        let parking = parking.recv().unwrap();
        until("the park", &parking);
        on(CHANNEL, |c| c.request(7, &request));
        let idle = joined("the idle session's event", session);
        assert_eq!(idle, Ok(Idle::Event(Event::Request { id: 7, request })));
        running.stops();
    });
    CLIENT.set(None);
}

/// A session that waits between requests on a link another thread turns
/// reads TLS within its keep-warm: a doorbell there ends the wait as
/// Control, with no sleep on TLS. It listened meanwhile, and woke its link
/// once for that.
#[test]
fn idle_returns_control_for_tls_bytes_in_phase_one() {
    woken(|lane, _rig, _turns, wakes| {
        world(|w| w.readable_at = Some(w.now + 0.05));
        assert_eq!(lane.idle(), Ok(Idle::Control));
        let checks = world(|w| std::mem::take(&mut w.readable));
        assert!(!checks.is_empty() && checks.iter().all(|check| check.1 == 0));
        assert_eq!(wakes.load(Ordering::Relaxed), 1);
        assert_eq!(lane.probe()(0).0, Need::Idle);
    });
}

/// A session that waits between requests on a link another thread turns
/// reads TLS every few microseconds while it watches for its next REQUEST,
/// and after each short park once it parks, so a metadata request there
/// waits no 250 us slice. Here the fake clock moves once per read of TLS,
/// so the keep-warm second ends after a set count of reads: a few fit in
/// the watch, and the rest follow a short park each. The front's log of
/// its waits shows each watch and park short, and each that brought no
/// change followed by a read of TLS. A watch lasts KEEP_WARM_CONTROL at
/// least, so no more of them fit in the IDLE_SPIN of watching, and parks
/// take the rest of the reads.
#[test]
fn idle_reads_tls_while_it_watches_and_after_each_short_park() {
    for reads in [20_u32, 400] {
        woken(|lane, _rig, _turns, _wakes| {
            world(|w| w.tick = 1. / f64::from(reads));
            let log = Arc::new(Mutex::new(Vec::new()));
            STEPS.set(Some(Arc::clone(&log)));
            assert_eq!(lane.keep_warm(), Ok(None));
            STEPS.set(None);
            let checks = world(|w| std::mem::take(&mut w.readable));
            assert!(checks.len().abs_diff(reads as usize) <= 1, "{checks:?}");
            assert!(checks.iter().all(|check| check.1 == 0));
            let steps = std::mem::take(&mut *log.lock().unwrap());
            assert_eq!(steps.last(), Some(&Step::Readable), "{steps:?}");
            for (at, step) in steps.iter().enumerate() {
                let read = steps.get(at + 1) == Some(&Step::Readable);
                match *step {
                    Step::Watch(spin, changed) => {
                        assert_eq!(spin, KEEP_WARM_CONTROL, "step {at}");
                        assert!(!changed && read, "step {at}: {steps:?}");
                    }
                    Step::Park(slice, rest) => {
                        assert_eq!(slice, KEEP_WARM_PARK, "step {at}");
                        assert!(rest == Rest::Woken || read, "step {at}: {steps:?}");
                    }
                    Step::Readable => {}
                }
            }
            let watches = steps.iter().filter(|step| matches!(step, Step::Watch(..)));
            let fit = (IDLE_SPIN.as_nanos() / KEEP_WARM_CONTROL.as_nanos()) as usize + 1;
            assert!(watches.count() <= fit, "{steps:?}");
            let parks = steps.iter().filter(|step| matches!(step, Step::Park(..)));
            assert!(reads as usize <= fit + 1 || parks.count() != 0, "{steps:?}");
        });
    }
}

/// The real time of idle_reads_tls_while_it_watches_and_after_each_short_park:
/// its keep-warm next to another thread that parks a whole slice for each
/// read of TLS, from the same moment. Each read would take a slice or more
/// if TLS were read only after the watch and after each slice's park. It
/// prints its timings and checks none of them: run it at idle and under
/// load, with `cargo test --lib
/// cells::server::tests::keep_warm_time_against_whole_slices -- --ignored
/// --nocapture`.
#[test]
#[ignore = "a measurement, not a check"]
fn keep_warm_time_against_whole_slices() {
    for reads in [20_u32, 400] {
        woken(|lane, _rig, _turns, _wakes| {
            world(|w| w.tick = 1. / f64::from(reads));
            let begin = Barrier::new(2);
            let (elapsed, slices) = thread::scope(|scope| {
                let parks = scope.spawn(|| {
                    let word = AtomicU32::new(0);
                    begin.wait();
                    let start = Instant::now();
                    for _ in 0..reads {
                        park(&word, 0, SLICE);
                    }
                    start.elapsed()
                });
                begin.wait();
                let start = Instant::now();
                assert_eq!(lane.keep_warm(), Ok(None));
                (start.elapsed(), parks.join().unwrap())
            });
            let checks = world(|w| std::mem::take(&mut w.readable)).len();
            println!("{checks} reads of TLS in {elapsed:?}, {reads} slices in {slices:?}");
        });
    }
}

/// A front whose lane another thread turns, as in the product, where that
/// thread is the test's own: the test turns the link between the front's
/// calls with the closure it is given, and the front's wakes are counted.
fn woken(test: impl FnOnce(&mut Lane<'_>, &Rig, &dyn Fn(), &AtomicUsize)) {
    world(|w| {
        *w = World {
            now: 100.,
            tick: 0.001,
            ..World::default()
        }
    });
    let rig = Rig::new(SLOTS);
    // SAFETY: the rig's slab outlives the pool.
    let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
    let link = RefCell::new(lane::Lane::new(Arc::clone(&pool)));
    let quiet = Cell::new(0);
    let wakes = AtomicUsize::new(0);
    let runner = Runner::Thread(Box::new(|| {
        wakes.fetch_add(1, Ordering::Relaxed);
    }));
    let (seat, end) = channel(pool);
    // SAFETY: the static table; no callback reads the native pointer.
    let made = unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., CHANNEL, runner) };
    let mut lane = made.unwrap();
    {
        // SAFETY: as in turn().
        let r = unsafe { verbs::Runtime::direct(&*rig.context) };
        let mut link = link.borrow_mut();
        assert_eq!(link.attach(CHANNEL, Box::new(end)), Ok(()));
        assert_eq!(link.start(&r), Ok(()));
    }
    test(&mut lane, &rig, &|| turn(&rig, &link, &quiet), &wakes);
    world(|w| w.due.clear());
    CLIENT.set(None);
}
/// The client opens `request` as `id`, the link takes the REQUEST in one
/// turn, and the front takes its event.
fn opened(lane: &mut Lane<'_>, turns: &dyn Fn(), id: u64, request: &cell::Request) {
    sends(|c| c.request(id, request));
    turns();
    let event = Event::Request {
        id,
        request: *request,
    };
    assert_eq!(lane.poll(), Ok(Some(event)));
}
/// The kind, request and sequence of each cell that landed at the client
/// since the last call.
fn kinds() -> Vec<(u32, u64, u64)> {
    let cells = received().into_iter();
    cells
        .map(|(h, _)| (h.kind, h.request, h.sequence))
        .collect()
}

/// A front wakes its link for the first cell it queues after the link last
/// fed the channel, and not for the cells, ACKs and FINALs it queues behind
/// that one: the feed the first wake brings takes them all. The first cell
/// after that feed wakes the link again.
#[test]
fn a_front_wakes_its_link_once_per_feed() {
    woken(|lane, _rig, turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        opened(lane, turns, 7, &read(200));
        assert_eq!(woken(), 0, "a poll wakes nothing");
        for sequence in 0..16 {
            serves(lane, 7, sequence);
        }
        assert_eq!(woken(), 1, "a round of cells before a feed");
        turns();
        serves(lane, 7, 16);
        assert_eq!(woken(), 2, "the first cell after the feed");
        // The session fails the read behind that cell, which the FINAL
        // drops.
        assert_eq!(lane.last(7, libc::EIO, false, None), Ok(()));
        assert_eq!(woken(), 2, "a FINAL queued behind a cell");
        turns();
        let mut cells: Vec<_> = (0..16).map(|sequence| (DATA, 7, sequence)).collect();
        cells.push((FINAL, 7, 0));
        assert_eq!(kinds(), cells);

        // A write's ACKs, the same way.
        let request = write(1, 2 * PAYLOAD as u64);
        opened(lane, turns, 9, &request);
        sends(|c| {
            c.write_cell(9, &request, 0);
            c.write_cell(9, &request, 1);
        });
        turns();
        for sequence in 0..2 {
            let Ok(Some(Event::Data {
                id: 9,
                sequence: found,
                slot,
                ..
            })) = lane.poll()
            else {
                panic!("cell {sequence} of the write is a DATA event");
            };
            assert_eq!(found, sequence);
            lane.free(&[slot]);
        }
        assert_eq!(lane.ack(9, 2, 0), Ok(()));
        assert_eq!(woken(), 3, "the first ACK after the feed");
        assert_eq!(lane.ack(9, 1, libc::EBADMSG), Ok(()));
        assert_eq!(woken(), 3, "an ACK queued behind an ACK");
        turns();
        assert_eq!(kinds(), [(ACK, 9, 2), (ACK, 9, 1)]);
    });
}

/// A channel whose FINAL found no pool slot keeps cells waiting with none
/// of its own in flight, so its link may sleep: while that lasts, every
/// cell the front queues wakes the link, before a feed and after one. Once
/// a feed finds the slot, only the first cell after a feed wakes it again.
#[test]
fn a_starved_channel_wakes_its_link_for_every_cell() {
    woken(|lane, rig, turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        opened(lane, turns, 7, &read(200));
        opened(lane, turns, 8, &read(1));
        let mut slots = [0; 6];
        assert!(lane.pool().take(&mut slots));
        // Every other slot of the pool has a holder, and no SEND the lane
        // posts completes and gives its slot back.
        let mut held = vec![0; lane.pool().free()];
        assert!(lane.pool().take(&mut held));
        rig.hold();
        // The session refuses read 8: its FINAL wakes the link, whose feed
        // finds no slot for it.
        assert_eq!(lane.last(8, libc::EACCES, true, None), Ok(()));
        assert_eq!(woken(), 1);
        turns();
        let probe = lane.probe();
        assert_eq!(probe(0).0, Need::Poll(Hold::STARVED));
        for (sequence, &slot) in slots[..4].iter().enumerate() {
            queues(lane, slot, 7, sequence as u64);
            assert_eq!(woken(), 2 + sequence, "cell {sequence}");
            if sequence == 1 {
                // A feed that takes the cells and still finds no slot.
                turns();
            }
        }
        lane.pool().give(&held);
        turns();
        queues(lane, slots[4], 7, 4);
        assert_eq!(
            woken(),
            6,
            "the first cell after the feed that found a slot"
        );
        queues(lane, slots[5], 7, 5);
        assert_eq!(woken(), 6, "a cell behind it");
        // Every cell goes out: the link's next feed takes the last two.
        release(&rig.wire);
        turns();
        let mut cells = kinds();
        cells.sort();
        let mut expected: Vec<_> = (0..6).map(|sequence| (DATA, 7, sequence)).collect();
        expected.push((FINAL, 8, 0));
        expected.sort();
        assert_eq!(cells, expected);
    });
}

/// On a threaded lane, `Lane::slots` takes directly from the pool in one
/// bulk lock without waking the link thread whenever no control cell waits,
/// the session is within PREPARED, and the pool has enough slots. When a
/// control cell waits or the pool is short, it falls back to the link thread.
#[test]
fn threaded_slots_takes_directly_without_waking_link_when_uncontended() {
    woken(|lane, _rig, turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        opened(lane, turns, 7, &read(200));
        opened(lane, turns, 8, &read(1));
        let mut slots = [0; GROUP];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        assert_eq!(woken(), 0, "uncontended slots take wakes no link");
        assert_eq!(lane.pool().free(), IDLE - GROUP);
        lane.pool().give(&slots);
        // When a control cell waits in `state.control`, `slots` does not
        // jump ahead of it and instead waits for the link thread to feed.
        assert_eq!(lane.last(8, libc::EACCES, true, None), Ok(()));
        assert_eq!(woken(), 1);
        assert!(lane.seat.0.lock().control.len() == 1);
        // After the link feeds the FINAL, the fast path works again with 0 wakes.
        turns();
        received();
        let mut more = [0; 16];
        assert_eq!(lane.slots(&mut more), Ok(()));
        assert_eq!(woken(), 1, "direct fast-path after control drained");
        lane.pool().give(&more);
    });
    // When the pool is short on a threaded lane, `slots` falls back to the
    // link thread and resumes once slots return. The test takes the slots
    // once the link posted its receives, and gives them back once the
    // session waits for its own.
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let pool = Arc::clone(&running.pool);
        let (go, gate) = mpsc::channel::<()>();
        let (seats, seat) = mpsc::channel();
        let session = running.session(CHANNEL, &REAL, move |lane| -> Result<(), c_int> {
            seats.send(Arc::clone(&lane.seat.0)).unwrap();
            gate.recv_timeout(STALL).expect("the test's go");
            let mut slots = [0; 16];
            lane.slots(&mut slots)?;
            lane.pool().give(&slots);
            Ok(())
        });
        running.starts(&rig, 1);
        let shared = seat.recv().unwrap();
        until("the link's receives", || rig.receives() == RECEIVES);
        let mut held = vec![0; IDLE - 8];
        assert!(pool.take(&mut held));
        go.send(()).unwrap();
        until("the session's wait for its slots", || {
            shared.lock().want == 16
        });
        assert_eq!((pool.free(), rig.fence().is_set()), (8, false));
        pool.give(&held);
        assert_eq!(session.join().unwrap(), Ok(()));
        running.stops();
        assert_eq!(pool.free(), IDLE);
    });
    CLIENT.set(None);
}

/// `Lane::slots` bypasses the direct fast path and routes through the link
/// thread's feed whenever the channel is marked `starved` or the pool has
/// fewer than `out.len() + CONTROL` free slots (protecting control-cell
/// headroom and FIFO fairness across contended sessions), while still
/// granting cleanly once the link feeds or slots return.
#[test]
fn slots_falls_back_when_starved_or_within_control_headroom() {
    // Part 1: exact headroom boundary on an inline lane (0 turns at
    // `want + CONTROL`, 1 link turn at `want + CONTROL - 1`, and 1 link turn
    // when `starved` is set even with plenty of headroom).
    connected(0.001, |lane, _rig| {
        opens(lane, 7, &read(200));
        const WANT: usize = 16;
        // Hold slots leaving exactly WANT + CONTROL free: direct fast path (0 turns).
        let mut held = vec![0; IDLE - (WANT + CONTROL)];
        assert!(lane.pool().take(&mut held));
        let turns = world(|w| w.turns);
        let mut slots = [0; WANT];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        assert_eq!(
            world(|w| w.turns),
            turns,
            "exact CONTROL headroom takes fast path"
        );
        lane.pool().give(&slots);
        // One slot tighter (`WANT + CONTROL - 1` free): falls back to link feed (1 turn).
        let mut extra = [0; 1];
        assert!(lane.pool().take(&mut extra));
        assert_eq!(lane.pool().free(), WANT + CONTROL - 1);
        let turns = world(|w| w.turns);
        assert_eq!(lane.slots(&mut slots), Ok(()));
        assert_eq!(
            world(|w| w.turns),
            turns + 1,
            "below CONTROL headroom routes through End::feed"
        );
        lane.pool().give(&slots);
        lane.pool().give(&extra);
        lane.pool().give(&held);
        assert_eq!(lane.pool().free(), IDLE);
        // With plenty of free slots but `starved` set: falls back to link feed (1 turn).
        lane.seat.0.starved.store(true, Ordering::Release);
        let turns = world(|w| w.turns);
        assert_eq!(lane.slots(&mut slots), Ok(()));
        assert_eq!(
            world(|w| w.turns),
            turns + 1,
            "starved channel routes through End::feed"
        );
        assert!(!lane.seat.0.starved.load(Ordering::Acquire));
        lane.pool().give(&slots);
        assert_eq!(lane.pool().free(), IDLE);
    });
    // Part 2: on a threaded lane with `pool.free() == WANT + CONTROL - 1`,
    // `Lane::slots` falls back to the link thread and completes cleanly.
    // The test takes the slots once the link posted its receives, so the
    // pool has that many free when the session asks.
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let pool = Arc::clone(&running.pool);
        let (go, gate) = mpsc::channel::<()>();
        let session = running.session(CHANNEL, &REAL, move |lane| -> Result<(), c_int> {
            gate.recv_timeout(STALL).expect("the test's go");
            let mut slots = [0; 16];
            lane.slots(&mut slots)?;
            lane.pool().give(&slots);
            Ok(())
        });
        running.starts(&rig, 1);
        until("the link's receives", || rig.receives() == RECEIVES);
        let mut held = vec![0; IDLE - (16 + CONTROL - 1)];
        assert!(pool.take(&mut held));
        assert_eq!(pool.free(), 16 + CONTROL - 1);
        go.send(()).unwrap();
        assert_eq!(session.join().unwrap(), Ok(()));
        pool.give(&held);
        running.stops();
        assert_eq!(pool.free(), IDLE);
    });
    CLIENT.set(None);
}

/// `Lane::data_batch` queues a whole part under one lock and one wake, and
/// returns every slot to the pool at once if the read was closed or the
/// channel ended.
#[test]
fn data_batch_queues_part_in_one_wake_and_returns_slots_when_closed() {
    woken(|lane, _rig, turns, wakes| {
        let woken = || wakes.load(Ordering::Relaxed);
        opened(lane, turns, 7, &read(32));
        let mut slots = [0; 16];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        let headers: [cell::Header; 16] = std::array::from_fn(|i| {
            let sequence = i as u64;
            let payload = pattern(sequence, 24);
            // SAFETY: a slot the test holds, at least a cell long.
            unsafe {
                ptr::copy_nonoverlapping(
                    payload.as_ptr(),
                    lane.pool().at(slots[i]).add(HEADER),
                    payload.len(),
                )
            };
            lane.pool().mark(
                slots[i],
                lane.pool().dirty(slots[i]).max(HEADER + payload.len()),
            );
            cell::Header::data(
                CHANNEL,
                7,
                sequence,
                sequence * PAYLOAD as u64,
                &payload,
                false,
                crc::checksum,
            )
        });
        assert!(lane.data_batch(&slots, &headers));
        assert_eq!(woken(), 1, "one wake for a whole 16-cell batch");
        turns();
        let landed = kinds();
        assert_eq!(landed.len(), 16);
        assert_eq!(landed, (0..16).map(|s| (DATA, 7, s)).collect::<Vec<_>>());
        // Cancel the read; a subsequent batch returns false and frees all slots.
        sends(|c| c.cancel(7));
        turns();
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
        let mut more = [0; 16];
        assert_eq!(lane.slots(&mut more), Ok(()));
        let next_headers: [cell::Header; 16] = std::array::from_fn(|i| {
            let sequence = 16 + i as u64;
            let payload = pattern(sequence, 24);
            cell::Header::data(
                CHANNEL,
                7,
                sequence,
                sequence * PAYLOAD as u64,
                &payload,
                false,
                crc::checksum,
            )
        });
        assert!(!lane.data_batch(&more, &next_headers));
        // Wait for the CANCEL's FINAL to finish, then all slots are free.
        turns();
        received();
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// `End::feed` fast-skips when no SEND completed or was posted and no work is
/// queued, refreshes `in_flight`/`unsent` on the turn after a post, and
/// updates and signals once completions arrive.
#[test]
fn feed_fast_skips_quiet_turns_and_refreshes_on_post_and_completion() {
    woken(|lane, rig, turns, _wakes| {
        opened(lane, turns, 7, &read(64));
        rig.hold();
        let mut slots = [0; 16];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        let headers: [cell::Header; 16] = std::array::from_fn(|i| {
            let sequence = i as u64;
            let payload = pattern(sequence, 24);
            // SAFETY: a slot the test holds, at least a cell long.
            unsafe {
                ptr::copy_nonoverlapping(
                    payload.as_ptr(),
                    lane.pool().at(slots[i]).add(HEADER),
                    payload.len(),
                )
            };
            lane.pool().mark(
                slots[i],
                lane.pool().dirty(slots[i]).max(HEADER + payload.len()),
            );
            cell::Header::data(
                CHANNEL,
                7,
                sequence,
                sequence * PAYLOAD as u64,
                &payload,
                false,
                crc::checksum,
            )
        });
        assert!(lane.data_batch(&slots, &headers));
        // Turn 1 feeds the 16 cells and posts them (`posted` becomes true).
        turns();
        assert_eq!(lane.traffic(), (0, 16));
        // Turn 2 sees `link_changed == true` from Turn 1's post and refreshes
        // the ledger to `(16, 0)` even though `completed == 0` and `work == false`.
        turns();
        assert_eq!(lane.traffic(), (16, 0));
        // Quiet turns while held skip `End::feed` and leave traffic accurate.
        let version = lane.seat.0.version.load(Ordering::SeqCst);
        for _ in 0..5 {
            turns();
        }
        assert_eq!(lane.traffic(), (16, 0));
        assert_eq!(lane.seat.0.version.load(Ordering::SeqCst), version);
        // Release the wire: completions trigger `End::feed` and signal drain.
        release(&rig.wire);
        turns();
        assert_eq!(lane.traffic(), (0, 0));
        assert_eq!(lane.seat.0.version.load(Ordering::SeqCst), version + 1);
        assert_eq!(received().len(), 16);
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A channel its lane lets go without ending it, detached or dropped with
/// the lane, ends its session's waits, and a session that lets its seat go
/// gives back the slots it held.
#[test]
fn a_channel_or_a_seat_that_is_let_go_ends_the_other_half() {
    world(|w| *w = World::default());
    let rig = Rig::new(SLOTS);
    // SAFETY: the rig's slab outlives the pool.
    let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
    let (seat, end) = channel(Arc::clone(&pool));
    let runner = Runner::Inline(Box::new(|| ()));
    // SAFETY: the static table; no callback reads the native pointer.
    let mut lane = unsafe { Lane::new(seat, &IO, ptr::null_mut(), 10., CHANNEL, runner) }.unwrap();
    assert_eq!((lane.poll(), lane.live()), (Ok(None), Ok(())));
    drop(end);
    assert_eq!(lane.poll(), Err(libc::ENOTCONN));
    assert_eq!(lane.live(), Err(libc::ENOTCONN));
    assert_eq!(lane.idle().err(), Some(libc::ENOTCONN));
    assert_eq!(lane.wait(f64::MAX), Err(libc::ENOTCONN));
    assert_eq!(lane.settle(f64::MAX), Err(libc::ENOTCONN));
    assert_eq!(lane.slots(&mut [0; 4]), Err(libc::ENOTCONN));
    assert_eq!(pool.free(), SLOTS);

    // A seat that goes while its channel waits for slots it was given.
    let (seat, mut end) = channel(Arc::clone(&pool));
    {
        let mut state = seat.0.lock();
        let mut granted = [0; 4];
        assert!(pool.take(&mut granted));
        state.granted.extend(granted);
        state.want = granted.len();
    }
    assert_eq!(pool.free(), SLOTS - 4);
    drop(seat);
    assert_eq!(pool.free(), SLOTS);
    // The next cell that lands for the channel closes it.
    let mut slot = [0];
    assert!(pool.take(&mut slot));
    let header = cell::Header {
        kind: ACK,
        channel: CHANNEL,
        request: 7,
        ..cell::Header::default()
    };
    let cell = Landed {
        slot: slot[0],
        header,
    };
    assert_eq!(end.land(&pool, cell), Err(libc::ENOTCONN));
    pool.give(&slot);
    CLIENT.set(None);
}

/// A session's TLS channel and clock on a thread of its own: TLS is open
/// and never readable, a sleep on it is a millisecond, and the clock is
/// the real one. A session's waits on it end at STALL, a hang guard.
pub(crate) static REAL: server_operations::Io = server_operations::Io {
    read: no_read,
    write: no_write,
    finish: no_finish,
    wait: no_wait,
    readable: quiet,
    closed: open,
    stopped: running,
    clock: real,
    read_failure: no_failure,
    read_profile: no_read_profile,
    injected_status: no_status,
    fast_reads: no_fast_reads,
};
unsafe extern "C" fn quiet(_: *mut c_void, milliseconds: c_int) -> c_int {
    if milliseconds > 0 {
        thread::sleep(Duration::from_millis(1));
    }
    0
}
unsafe extern "C" fn open(_: *mut c_void) -> c_int {
    0
}
unsafe extern "C" fn running(_: *mut c_void) -> bool {
    false
}
unsafe extern "C" fn real() -> f64 {
    static START: LazyLock<Instant> = LazyLock::new(Instant::now);
    START.elapsed().as_secs_f64()
}
/// REAL with a clock that stands still: a session's keep-warm never ends,
/// so an idle session watches and parks until an event comes, however
/// late the test's thread gets to it, and no deadline passes.
static FROZEN: server_operations::Io = server_operations::Io {
    read: no_read,
    write: no_write,
    finish: no_finish,
    wait: no_wait,
    readable: quiet,
    closed: open,
    stopped: running,
    clock: frozen,
    read_failure: no_failure,
    read_profile: no_read_profile,
    injected_status: no_status,
    fast_reads: no_fast_reads,
};
unsafe extern "C" fn frozen() -> f64 {
    0.
}
/// How long a test waits for an event on another thread before it fails
/// instead of hanging: a hang guard, which no step of a test that works
/// comes near.
pub(crate) const STALL: Duration = Duration::from_secs(60);
/// What a session's thread returned, once it ended within STALL: for a
/// session on FROZEN, whose waits have no deadline that ends them.
pub(crate) fn joined<R>(what: &str, session: ScopedJoinHandle<'_, R>) -> R {
    until(what, || session.is_finished());
    session.join().unwrap()
}
/// What a scoped thread borrows of the test's thread, which joins it
/// before the lender goes.
pub(crate) struct Lent<T>(pub(crate) T);
// SAFETY: the test lends what the thread alone uses until it is joined.
unsafe impl<T> Send for Lent<T> {}
/// Waits, in real time, until `ready` holds, for STALL at most.
pub(crate) fn until(what: &str, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + STALL;
    while !ready() {
        assert!(
            Instant::now() < deadline,
            "timed out after {STALL:?} waiting for {what}"
        );
        thread::sleep(Duration::from_micros(200));
    }
}
/// The client queues what `act` says on `channel` and posts it.
pub(crate) fn on(channel: u32, act: impl FnOnce(&mut Client)) {
    client(|c| {
        c.channel = channel;
        act(c);
        c.channel = CHANNEL;
        c.turn();
    });
}
/// Turns the client until `count` more cells landed at it: those cells, as
/// (channel, kind, request, sequence).
pub(crate) fn lands(what: &str, count: usize) -> Vec<(u32, u32, u64, u64)> {
    let mut cells = Vec::new();
    until(what, || {
        cells.extend(received());
        cells.len() >= count
    });
    assert_eq!(cells.len(), count, "{what}");
    cells
        .iter()
        .map(|(h, _)| (h.channel, h.kind, h.request, h.sequence))
        .collect()
}
/// A link on a thread of its own, as the product runs one, and the
/// sessions on it, each on its own thread.
pub(crate) struct Running<'scope, 'env> {
    scope: &'scope thread::Scope<'scope, 'env>,
    pool: Arc<Pool>,
    /// The link until its thread takes it, and that thread.
    link: Option<lane::Lane>,
    thread: Option<ScopedJoinHandle<'scope, lane::Lane>>,
    stop: &'scope AtomicBool,
    /// The link's open channels, as its thread last counted them.
    open: &'scope AtomicUsize,
    /// The channels the sessions' threads made, for the link: where each
    /// sends its own, and where the test takes them.
    made: mpsc::Sender<(u32, End)>,
    ends: mpsc::Receiver<(u32, End)>,
}
impl<'scope, 'env> Running<'scope, 'env> {
    pub(crate) fn new(
        scope: &'scope thread::Scope<'scope, 'env>,
        rig: &Rig,
        stop: &'scope AtomicBool,
        open: &'scope AtomicUsize,
    ) -> Self {
        // SAFETY: the rig's slab outlives the pool.
        let pool = Arc::new(unsafe { pool(&*rig.context) }.unwrap());
        let (made, ends) = mpsc::channel();
        Self {
            scope,
            link: Some(lane::Lane::new(Arc::clone(&pool))),
            pool,
            thread: None,
            stop,
            open,
            made,
            ends,
        }
    }
    /// Starts a session's thread: it makes the front of channel `number`
    /// on `io`, hands its channel over for the link, and runs `body`, whose
    /// first wait ends once the link runs. Its waits end at STALL on a
    /// clock that moves.
    pub(crate) fn session<R: Send + 'scope>(
        &self,
        number: u32,
        io: &'static server_operations::Io,
        body: impl FnOnce(&mut Lane<'_>) -> R + Send + 'scope,
    ) -> ScopedJoinHandle<'scope, R> {
        let (pool, ends) = (Arc::clone(&self.pool), self.made.clone());
        self.scope.spawn(move || {
            // The link's own thread turns it without a wake.
            let runner = Runner::Thread(Box::new(|| ()));
            let (seat, end) = channel(pool);
            ends.send((number, end)).unwrap();
            let timeout = STALL.as_secs_f64();
            // SAFETY: the static table; no callback reads the native
            // pointer.
            let made = unsafe { Lane::new(seat, io, ptr::null_mut(), timeout, number, runner) };
            body(&mut made.unwrap())
        })
    }
    /// Attaches the channels of `sessions` sessions to the link and starts
    /// its thread, which turns it until the test stops it or it retires.
    pub(crate) fn starts(&mut self, rig: &Rig, sessions: usize) {
        let mut link = self.link.take().unwrap();
        for _ in 0..sessions {
            let made = self.ends.recv_timeout(STALL);
            let (number, end) = made.expect("a session's thread made its channel");
            assert_eq!(link.attach(number, Box::new(end)), Ok(()));
        }
        let context = Lent(&raw const *rig.context);
        let (stop, open) = (self.stop, self.open);
        self.thread = Some(self.scope.spawn(move || {
            let context = context;
            // SAFETY: the rig's device, queue and slab outlive the thread,
            // which alone posts and polls them.
            let r = unsafe { verbs::Runtime::direct(context.0) };
            assert_eq!(link.start(&r), Ok(()));
            while !stop.load(Ordering::SeqCst) {
                let turn = link.turn(&r);
                open.store(link.open(), Ordering::SeqCst);
                match turn {
                    // Nothing to do: the test's other threads run.
                    Ok(turn) if turn.landed == 0 && turn.completed == 0 => {
                        thread::sleep(Duration::from_micros(20));
                    }
                    Ok(_) => {}
                    Err(_) => break,
                }
            }
            link
        }));
    }
    /// Stops the link's thread: the link as it left it.
    pub(crate) fn stops(&mut self) -> lane::Lane {
        self.stop.store(true, Ordering::SeqCst);
        self.thread.take().unwrap().join().unwrap()
    }
}
impl Drop for Running<'_, '_> {
    /// Stops the link's thread when the test's thread leaves its scope, a
    /// failed assertion included, so the scope can join it.
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}
/// The next event of a session on its own thread, within its timeout.
pub(crate) fn takes(lane: &mut Lane<'_>) -> Result<Event, c_int> {
    lane.wait(lane.clock() + lane.timeout())
}
/// Sends the `cells` cells of read `id`, as a read operation does: it
/// takes their slots from the lane.
fn answers(lane: &mut Lane<'_>, id: u64, cells: u64) {
    let mut slots = vec![0; cells as usize];
    assert_eq!(lane.slots(&mut slots), Ok(()));
    for (sequence, &slot) in slots.iter().enumerate() {
        queues(lane, slot, id, sequence as u64);
    }
}

/// Two sessions on one link, each on its own thread: each channel has its
/// own requests, under IDs the other uses too, and its own rule for what
/// may be open. A cell that one channel's requests do not expect ends that
/// channel alone, the cells that still arrive for it are dropped, and the
/// other session goes on serving. A session that is gone closes its
/// channel at the next cell that lands for it.
#[test]
fn two_sessions_on_one_link_keep_their_own_requests() {
    const A: u32 = CHANNEL;
    const B: u32 = CHANNEL + 1;
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    let written = write(1, 2 * PAYLOAD as u64);
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let (took, taken) = mpsc::channel();
        let a = running.session(A, &REAL, move |lane| {
            // Two reads, open at once.
            let opened = [takes(lane), takes(lane)];
            assert!(matches!(opened[0], Ok(Event::Request { id: 7, .. })));
            assert!(matches!(opened[1], Ok(Event::Request { id: 8, .. })));
            assert!(lane.open(7) && lane.open(8));
            answers(lane, 7, 2);
            answers(lane, 8, 1);
            let acks = [takes(lane), takes(lane)];
            let ack = |id, next| {
                Ok(Event::Ack {
                    id,
                    next,
                    status: 0,
                })
            };
            assert_eq!(acks, [ack(7, 2), ack(8, 1)]);
            took.send(()).unwrap();
            // The cell no open request of this channel expects ends it.
            let ended = takes(lane);
            (ended, lane.live(), lane.poll())
        });
        let b = running.session(B, &REAL, |lane| {
            // A write, open alone on its channel while the other has two
            // reads open, under the first one's ID.
            let opened = takes(lane);
            let request = written;
            assert_eq!(opened, Ok(Event::Request { id: 7, request }));
            for sequence in 0..3 {
                let Ok(Event::Data {
                    id: 7,
                    sequence: found,
                    slot,
                    payload,
                    intact: true,
                    ..
                }) = takes(lane)
                else {
                    panic!("cell {sequence} of the write is a DATA event");
                };
                assert_eq!(found, sequence);
                assert_eq!(
                    landed(lane, slot, payload),
                    pattern(sequence, payload as usize)
                );
                lane.free(&[slot]);
            }
            assert_eq!(lane.last(7, 0, false, Some(&response(7, 0))), Ok(()));
            assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
            // Two more reads, after the other channel closed.
            for id in [8, 9] {
                assert!(matches!(takes(lane), Ok(Event::Request { id: of, .. }) if of == id));
                answers(lane, id, 1);
                let (next, status) = (1, 0);
                assert_eq!(takes(lane), Ok(Event::Ack { id, next, status }));
            }
            // The ACK may reach the session from inside the turn that
            // took the cell's completion, before that turn counts it.
            assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
            assert_eq!((lane.in_flight(), lane.unsent()), (0, 0));
        });
        running.starts(&rig, 2);
        on(A, |c| {
            c.request(7, &read(2));
            c.request(8, &batch(&[9]));
        });
        on(B, |c| {
            c.request(7, &written);
            (0..3).for_each(|sequence| c.write_cell(7, &written, sequence));
        });
        let mut cells = lands("both sessions' answers", 4);
        // Each channel's cells are in its own order.
        cells.sort_by_key(|cell| cell.0);
        assert_eq!(
            cells,
            [
                (A, DATA, 7, 0),
                (A, DATA, 7, 1),
                (A, DATA, 8, 0),
                (B, FINAL, 7, 0)
            ]
        );
        on(A, |c| {
            c.ack(7, 2, 0);
            c.ack(8, 1, 0);
        });
        // A channel that ends hands out no event that still waits, so the
        // session takes its ACKs first.
        taken.recv_timeout(STALL).expect("the first session's ACKs");
        on(A, |c| c.ack(9, 0, 0));
        let ended = a.join().unwrap();
        let gone = Err(libc::EPROTO);
        assert_eq!(ended, (gone, Err(libc::EPROTO), Err(libc::EPROTO)));
        until("the first channel closed", || {
            open.load(Ordering::SeqCst) == 1
        });
        on(B, |c| c.request(8, &read(1)));
        assert_eq!(lands("the second session's cell", 1), [(B, DATA, 8, 0)]);
        // A cell that still arrives for the closed channel is dropped.
        on(A, |c| c.request(10, &read(1)));
        on(B, |c| {
            c.ack(8, 1, 0);
            c.request(9, &read(1));
        });
        assert_eq!(lands("the second session's cell", 1), [(B, DATA, 9, 0)]);
        on(B, |c| c.ack(9, 1, 0));
        b.join().unwrap();
        // The second session is gone, and its channel still open.
        assert_eq!(open.load(Ordering::SeqCst), 1);
        on(B, |c| c.request(10, &read(1)));
        until("the second channel closed", || {
            client(|c| c.turn());
            open.load(Ordering::SeqCst) == 0
        });
        let link = running.stops();
        // The link took no harm, and holds its receives alone.
        assert_eq!((link.retired(), rig.fence().is_set()), (None, false));
        assert_eq!((rig.receives(), link.pool().free()), (RECEIVES, IDLE));
    });
    CLIENT.set(None);
}

/// A CANCEL for a request its channel has never seen ends that channel
/// and no other: the session on it ends with EPROTO, and the session on
/// the link's other channel serves a read, and a read its client cancels,
/// after it.
#[test]
fn a_cancel_for_a_request_never_opened_ends_its_channel_alone() {
    const A: u32 = CHANNEL;
    const B: u32 = CHANNEL + 1;
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let a = running.session(A, &REAL, |lane| {
            let ended = takes(lane);
            (ended, lane.live())
        });
        let b = running.session(B, &REAL, |lane| {
            assert!(matches!(takes(lane), Ok(Event::Request { id: 7, .. })));
            answers(lane, 7, 1);
            let (next, status) = (1, 0);
            assert_eq!(
                takes(lane),
                Ok(Event::Ack {
                    id: 7,
                    next,
                    status
                })
            );
            // A read its client gives up: the session learns of it, and
            // the channel had sent its FINAL.
            assert!(matches!(takes(lane), Ok(Event::Request { id: 8, .. })));
            assert_eq!(takes(lane), Ok(Event::Cancel { id: 8 }));
            assert!(matches!(takes(lane), Ok(Event::Request { id: 9, .. })));
            answers(lane, 9, 1);
            assert_eq!(
                takes(lane),
                Ok(Event::Ack {
                    id: 9,
                    next,
                    status
                })
            );
            assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        });
        running.starts(&rig, 2);
        on(A, |c| c.cancel(5));
        let ended = a.join().unwrap();
        assert_eq!(ended, (Err(libc::EPROTO), Err(libc::EPROTO)));
        until("the first channel closed", || {
            client(|c| c.turn());
            open.load(Ordering::SeqCst) == 1
        });
        on(B, |c| c.request(7, &read(1)));
        assert_eq!(lands("the second session's cell", 1), [(B, DATA, 7, 0)]);
        on(B, |c| {
            c.ack(7, 1, 0);
            c.request(8, &read(1));
            c.cancel(8);
            c.request(9, &read(1));
        });
        let mut cells = lands("the cancelled read's FINAL and the next read", 2);
        cells.sort_by_key(|cell| cell.2);
        assert_eq!(cells, [(B, FINAL, 8, 0), (B, DATA, 9, 0)]);
        on(B, |c| c.ack(9, 1, 0));
        b.join().unwrap();
        let link = running.stops();
        assert_eq!((link.retired(), rig.fence().is_set()), (None, false));
        assert_eq!((rig.receives(), link.pool().free()), (RECEIVES, IDLE));
    });
    CLIENT.set(None);
}

/// A write whose client sends on without the window's ACK: the link's
/// thread stages its cells however slowly the session takes them, up to
/// one window and its table, and the cell after that ends the channel,
/// whatever the staging has free. The link goes on.
#[test]
fn a_write_sent_past_its_window_ends_its_channel() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    // The table and 194 cells of data: two more than a window's.
    let request = write(1, 194 * PAYLOAD as u64);
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let (staged, full) = mpsc::channel();
        let session = running.session(CHANNEL, &REAL, move |lane| {
            assert_eq!(takes(lane), Ok(Event::Request { id: 7, request }));
            // The session takes none of the write's cells. The link's
            // thread takes a cell's staging slot before it copies the
            // payload and queues the event, so the events are what says
            // that every cell of the window is staged.
            until("a window in the staging", || {
                waiting(lane) as u64 == 1 + WRITE_WINDOW
            });
            // The run the staging keeps for a write its client cancelled.
            assert_eq!(unstaged(lane), RUN);
            staged.send(()).unwrap();
            until("the channel's end", || lane.live().is_err());
            (lane.live(), lane.poll(), lane.open(7))
        });
        running.starts(&rig, 1);
        client(|c| {
            c.request(7, &request);
            (0..=WRITE_WINDOW).for_each(|sequence| c.write_cell(7, &request, sequence));
        });
        until("the window sent", || {
            client(|c| c.turn());
            full.try_recv().is_ok()
        });
        // The pool has every slot but the receives': no cell waits in one.
        // The session saw the last event from inside the turn that landed
        // its cell, which then gives the slot back and posts a receive.
        until("the link's turn over", || {
            (rig.receives(), running.pool.free()) == (RECEIVES, IDLE)
        });
        assert_eq!(open.load(Ordering::SeqCst), 1);
        sends(|c| c.write_cell(7, &request, 1 + WRITE_WINDOW));
        let ended = session.join().unwrap();
        assert_eq!(
            ended,
            (Err(libc::EPROTO), Err(libc::EPROTO), true),
            "the cell past the window"
        );
        until("the channel closed", || open.load(Ordering::SeqCst) == 0);
        let link = running.stops();
        assert_eq!((link.retired(), rig.fence().is_set()), (None, false));
        assert_eq!((rig.receives(), link.pool().free()), (RECEIVES, IDLE));
    });
    CLIENT.set(None);
}

/// A link that retires ends every session on it, in whatever wait its
/// thread is: for an event, between requests, for a SEND's completion, and
/// for slots. Each ends with the link's error, and the sessions hold no
/// slot of the pool afterwards. The link retires once each session parks
/// in its wait; the idle one's clock stands still, so it stays in its
/// keep-warm.
#[test]
fn a_retired_link_ends_a_session_in_each_of_its_waits() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let (parks, parking) = mpsc::channel();
        let waits = running.session(CHANNEL, &REAL, {
            let parks = parks.clone();
            move |lane| {
                parks.send(("a wait for an event", lane.parking())).unwrap();
                takes(lane).map(|_| ())
            }
        });
        let idles = running.session(CHANNEL + 1, &FROZEN, {
            let parks = parks.clone();
            move |lane| {
                parks.send(("an idle session", lane.parking())).unwrap();
                lane.idle().map(|_| ())
            }
        });
        let (queued, acked) = mpsc::channel();
        let settles = running.session(CHANNEL + 2, &REAL, {
            let parks = parks.clone();
            move |lane| {
                parks.send(("a wait for a SEND", lane.parking())).unwrap();
                assert!(matches!(takes(lane), Ok(Event::Request { id: 7, .. })));
                assert_eq!(lane.ack(7, 0, 0), Ok(()));
                queued.send(()).unwrap();
                lane.settle(lane.clock() + lane.timeout())
            }
        });
        let (go, gate) = mpsc::channel::<()>();
        let takes_slots = running.session(CHANNEL + 3, &REAL, move |lane| {
            parks.send(("a wait for slots", lane.parking())).unwrap();
            gate.recv_timeout(STALL).expect("the test's go");
            let mut slots = [0; 4];
            lane.slots(&mut slots)
        });
        // Every SEND the link posts is held.
        rig.hold();
        running.starts(&rig, 4);
        on(CHANNEL + 2, |c| c.request(7, &write(1, 9)));
        acked.recv_timeout(STALL).expect("the ACK queued");
        until("the held ACK", || rig.wire.posted(1).0 == 1);
        // The pool's free slots have a holder, so no slot returns.
        let pool = Arc::clone(&running.pool);
        let mut rest = vec![0; IDLE - 1];
        assert!(pool.take(&mut rest));
        go.send(()).unwrap();
        // Each session parks in its wait, and in no other: the one that
        // settles took its REQUEST, and the one that takes slots has its go.
        for _ in 0..4 {
            let (what, parks) = parking.recv_timeout(STALL).expect("a session's start");
            until(what, parks);
        }
        rig.fence().set();
        let gone = Err(libc::ENOTCONN);
        assert_eq!(waits.join().unwrap(), gone, "a wait for an event");
        let idle = joined("the idle session's end", idles);
        assert_eq!(idle, gone, "an idle session");
        assert_eq!(settles.join().unwrap(), gone, "a wait for a SEND");
        assert_eq!(takes_slots.join().unwrap(), gone, "a wait for slots");
        let mut link = running.stops();
        assert_eq!((link.retired(), link.open()), (Some(libc::ENOTCONN), 0));
        pool.give(&rest);
        // What the pool lacks is the link's: its receives and the held
        // ACK, which go back once its queue pair is gone.
        assert_eq!(pool.free(), IDLE - 1);
        // SAFETY: the made-up queue pair is used no more.
        unsafe { link.release() };
        assert_eq!(pool.free(), SLOTS);
    });
    CLIENT.set(None);
}

/// A client that gives a write up may open the next one at once and send
/// its whole first window, the table and a window of data, while the
/// session still holds the run of the cancelled write that it was
/// committing. The CANCEL frees only the cells no one took, so the
/// staging has one run more than a window and its table: every cell of the
/// next write finds a slot, and the channel goes on.
#[test]
fn a_write_behind_a_cancelled_one_finds_staging_for_its_window() {
    linked(0.001, |lane, rig, link| {
        let first = write(1, 2 * RUN as u64 * PAYLOAD as u64);
        opens(lane, 7, &first);
        sends(|c| (0..=RUN as u64).for_each(|sequence| c.write_cell(7, &first, sequence)));
        // The operation freed the table and holds a run, as while its
        // pwritev commits it.
        let mut held = Vec::new();
        while held.len() < RUN {
            let Ok(Some(Event::Data { sequence, slot, .. })) = lane.poll() else {
                panic!("a DATA event");
            };
            if sequence == 0 {
                lane.free(&[slot]);
            } else {
                held.push(slot);
            }
        }
        assert_eq!(unstaged(lane), STAGED - RUN);
        // The client gives the write up and opens the next one at once.
        let second = write(1, WRITE_WINDOW * PAYLOAD as u64);
        sends(|c| {
            c.cancel(7);
            c.request(8, &second);
        });
        // The link's thread turns. The session's thread is still in its
        // commit, and takes no event.
        let quiet = Cell::new(0);
        let cells: Vec<_> = (0..=WRITE_WINDOW).collect();
        for chunk in cells.chunks(32) {
            client(|c| {
                for &sequence in chunk {
                    c.write_cell(8, &second, sequence);
                }
            });
            for _ in 0..8 {
                client(|c| c.turn());
                turn(rig, link, &quiet);
            }
        }
        // The whole window is staged beside the run the session holds.
        assert_eq!(lane.live(), Ok(()));
        assert_eq!(
            (waiting(lane) as u64, unstaged(lane)),
            (2 + 1 + WRITE_WINDOW, 0)
        );
        // The commit returns: the session frees its run, learns of the
        // CANCEL, and takes the next write with every cell of its window.
        lane.free(&held);
        assert_eq!(lane.poll(), Ok(Some(Event::Cancel { id: 7 })));
        let opened = Event::Request {
            id: 8,
            request: second,
        };
        assert_eq!(lane.poll(), Ok(Some(opened)));
        for expected in 0..=WRITE_WINDOW {
            let Ok(Some(Event::Data {
                id: 8,
                sequence,
                slot,
                intact: true,
                ..
            })) = lane.poll()
            else {
                panic!("a DATA event of the next write");
            };
            assert_eq!(sequence, expected);
            lane.free(&[slot]);
        }
        assert_eq!((lane.poll(), unstaged(lane)), (Ok(None), STAGED));
    });
}

/// The free slots of the lane's pool that hold a byte other than zero
/// past their dirty watermark, with that watermark.
fn unmarked(lane: &Lane<'_>) -> Vec<(u16, usize)> {
    let pool = lane.pool();
    (0..SLOTS as u16)
        .filter_map(|slot| {
            let dirty = pool.dirty(slot);
            // SAFETY: a slot of the rig's live slab.
            let bytes = unsafe { slice::from_raw_parts(pool.at(slot), SLOT) };
            let stale = bytes[dirty..].iter().any(|&byte| byte != 0);
            stale.then_some((slot, dirty))
        })
        .collect()
}
/// A FINAL's response record is written under its slot's watermark. A
/// FINAL that waits on the link when its channel is detached is dropped
/// before its post, and its slot goes back to the pool as it is: a slot
/// whose watermark did not cover the record would later carry it as the
/// padding of a shorter cell, to whichever session took the slot.
#[test]
fn a_final_dropped_before_its_post_keeps_its_slots_watermark() {
    linked(0.001, |lane, rig, link| {
        let quiet = Cell::new(0);
        let request = write(1, 4 * PAYLOAD as u64);
        opens(lane, 7, &request);
        // Every slot the channel takes next last carried a cell with no
        // payload: its watermark is a header's length.
        for _ in 0..80 {
            assert_eq!(lane.ack(7, 0, 0), Ok(()));
        }
        for _ in 0..16 {
            turn(rig, link, &quiet);
            received();
        }
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!(unmarked(lane), []);
        // A SEND depth in flight, which the wire holds.
        rig.hold();
        for _ in 0..SENDS {
            assert_eq!(lane.ack(7, 0, 0), Ok(()));
        }
        turn(rig, link, &quiet);
        turn(rig, link, &quiet);
        assert_eq!(lane.in_flight() as usize, SENDS);
        // The write's FINAL, with its response record, waits on the link
        // in a slot whose watermark was a header's length.
        let record = response(7, libc::EROFS as u32);
        assert_eq!(lane.last(7, libc::EROFS, true, Some(&record)), Ok(()));
        turn(rig, link, &quiet);
        assert_eq!(link.borrow().unsent(), 1);
        let pool = lane.pool();
        let carries = |slot: &u16| {
            // SAFETY: a slot of the rig's live slab.
            let payload = unsafe { slice::from_raw_parts(pool.at(*slot).add(HEADER), RESPONSE) };
            payload == record
        };
        let with: Vec<_> = (0..SLOTS as u16).filter(carries).collect();
        assert_eq!(with.len(), 1, "the FINAL's slot");
        assert_eq!(pool.dirty(with[0]), HEADER + RESPONSE);
        // The session ends, and its channel is detached: the FINAL is
        // dropped, and its slot is free with the record still in it.
        drop(link.borrow_mut().detach(CHANNEL));
        assert_eq!(link.borrow().unsent(), 0);
        assert_eq!(unmarked(lane), []);
        assert_eq!(pool.dirty(with[0]), HEADER + RESPONSE);
    });
}

/// Server control cells (ACK / FINAL) prefer slots from the pool's clean
/// sub-pool (`Outbox::take_control`) instead of dirty general slots.
#[test]
fn server_control_cells_prefer_clean_subpool_slots() {
    linked(0.001, |lane, rig, link| {
        let quiet = Cell::new(0);
        let request = write(1, 4 * PAYLOAD as u64);
        opens(lane, 7, &request);
        let mut clean = [0_u16; 1];
        assert!(lane.pool().take(&mut clean));
        lane.pool().mark(clean[0], HEADER);
        lane.pool().give_completed(&[], &clean);

        rig.hold();
        assert_eq!(lane.ack(7, 0, 0), Ok(()));
        turn(rig, link, &quiet);
        assert_eq!(
            lane.pool().take_clean(),
            None,
            "server ACK took the clean sub-pool slot"
        );
        rig.wire.release();
        turn(rig, link, &quiet);
        received();
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert_eq!(
            lane.pool().take_clean(),
            Some(clean[0]),
            "completed ACK returned its slot to the clean sub-pool"
        );
        lane.pool().give(&clean);
    });
}
