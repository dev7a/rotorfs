//! One lane's region as its two processes hold it, for the tests of the
//! extension's operations over the port (port_batch.rs, port_read.rs,
//! port_write.rs) and of what they borrow (port_io.rs).
//!
//! An operation is one call that opens a request and waits many times, so
//! its Agent cannot take turns with it from the test's own steps. The
//! test's thread is the extension: it runs the operation. A second thread
//! is the scripted Agent, which holds the Agent's mapping of the region and
//! plays the Agent's half of each request with the region's own calls
//! (`play`). The Agent takes a step only once the step before had its
//! effect on the extension: it waits at a `Gate` that the operation's own
//! callbacks move, or until the operation sleeps on its seat. No step waits
//! on a clock, and no outcome hangs on a thread's timing.
//!
//! The operation runs on a clock that stands still (`lend`), so no wait of
//! the port passes its deadline unless the Agent's script lets it (`lapse`),
//! and the port's doorbell rings by the clock the test sets alone.
//!
//! Every wait of a test is bounded: the Agent's by LONG, and the
//! operation's by the rig's `live`, which ends a wait once the operation
//! has run for LIFETIME. That is a hang guard: the wait ends with OUTLIVED,
//! which nothing else returns, and the rig then fails the test. Every
//! region's name is unlinked when its rig is made, however the test ends.
use super::{pool::Pool, port::Port, port_io::Io};
use crate::{
    cell, clock_hooks,
    control::{self, Control},
    control_hooks::{self, Peer},
    crc, protocol,
    region::{self, Descriptor, Region, Slot, TLRegionHead, TLRegionSeat, Word},
    verbs,
};
use std::{
    cell::{Cell, RefCell},
    ffi::{CString, c_int},
    mem::offset_of,
    ops::Range,
    ptr, slice,
    sync::{
        Condvar, Mutex,
        atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

pub(crate) const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
pub(crate) const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
pub(crate) const CELL: usize = protocol::TLShareCellBytes as usize;
pub(crate) const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
/// The seat that serves a write.
pub(crate) const WRITER: usize = 2;
/// The cells of a write the Agent has not taken, at most.
pub(crate) const FEED: u64 = region::SEAT_FEED as u64;
/// The channel the scripted Agent binds.
pub(crate) const CHANNEL: u32 = 0x1717;
pub(crate) const ATTACHED: u32 = region::TLRegionStateAttached;
pub(crate) const LOST: u32 = region::TLRegionStateLost;
/// Longer than any test waits for what must happen at once: a wait that
/// lasts this long failed.
pub(crate) const LONG: Duration = Duration::from_secs(60);
/// How long an operation may run before the rig's `live` ends its wait:
/// longer than LONG, so a wait of the Agent's script that failed reports
/// first.
const LIFETIME: Duration = Duration::from_secs(120);
/// The errno with which the rig's `live` ends a wait that outlived
/// LIFETIME: no path of the port returns it.
const OUTLIVED: c_int = libc::ETIME;
/// Where the clock of a rig's operation stands at first: past the
/// doorbell interval, so the port's first OPEN rings.
const START: f64 = 100.;
/// The first request ID the rig's doorbells draw, apart from any request's.
pub(crate) const DOORBELLS: u64 = 9000;
/// How long the Agent's script sleeps between two looks at what the
/// extension does not wake it for.
const NAP: Duration = Duration::from_micros(100);

thread_local! {
    /// The operation and the request ID of each request this thread sent
    /// over a rig's control.
    static RUNG: RefCell<Vec<(u32, u64)>> = const { RefCell::new(Vec::new()) };
    /// The errno of this thread's next sends over a rig's control, when not
    /// zero.
    static DEAF: Cell<c_int> = const { Cell::new(0) };
    static NOW: Cell<f64> = const { Cell::new(0.) };
}
/// This thread's fake monotonic clock, in seconds, which the operations a
/// rig lends this thread read: the port's doorbell interval and its waits'
/// deadlines.
pub(crate) fn clock() -> f64 {
    NOW.get()
}
/// Moves this thread's fake monotonic clock to `now`, where it stays.
pub(crate) fn set_clock(now: f64) {
    NOW.set(now);
}
fn transfer(bytes: *mut u8, length: usize, writing: bool, socket: bool) -> Result<usize, c_int> {
    if !writing || !socket || length != size_of::<protocol::TLShareRequestWire>() {
        return Err(libc::ENOTSUP);
    }
    if DEAF.get() != 0 {
        return Err(DEAF.get());
    }
    // SAFETY: the control lends the request it sends for this call.
    let request = unsafe { slice::from_raw_parts(bytes, length) };
    let operation = u32::from_be_bytes(request[8..12].try_into().unwrap());
    let id = u64::from_be_bytes(request[16..24].try_into().unwrap());
    RUNG.with_borrow_mut(|rung| rung.push((operation, id)));
    Ok(length)
}
fn probe(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    Ok((0, 0))
}
fn duplicate() -> Result<c_int, c_int> {
    Err(libc::ENOTSUP)
}
/// The request ID of each doorbell this thread rang, in order. Nothing but
/// a doorbell went over a rig's control.
pub(crate) fn rung() -> Vec<u64> {
    RUNG.with_borrow(|rung| {
        let doorbell = protocol::TLShareOperationDoorbell;
        assert!(rung.iter().all(|&(operation, _)| operation == doorbell));
        rung.iter().map(|&(_, id)| id).collect()
    })
}
/// Fails this thread's sends over a rig's control with `code`, or with 0
/// lets them through again.
pub(crate) fn deafen(code: c_int) {
    DEAF.set(code);
}

/// The `length` bytes of file `handle` at `offset`: they differ from place
/// to place and from file to file.
pub(crate) fn pattern(handle: u64, offset: u64, length: usize) -> Vec<u8> {
    let words = offset / 8..(offset + length as u64).div_ceil(8);
    let mut bytes = Vec::with_capacity(length + 16);
    for word in words {
        let mixed = (word ^ handle.rotate_left(29)).wrapping_mul(0x9e37_79b9_7f4a_7c15);
        bytes.extend_from_slice(&(mixed ^ (mixed >> 29)).to_le_bytes());
    }
    bytes.drain(..(offset % 8) as usize);
    bytes.truncate(length);
    bytes
}

/// A count the extension's thread moves on and the Agent's waits for.
pub(crate) struct Gate {
    stage: Mutex<usize>,
    moved: Condvar,
}
impl Gate {
    pub(crate) fn new() -> Self {
        Self {
            stage: Mutex::new(0),
            moved: Condvar::new(),
        }
    }
    /// Moves the count on to `stage`, if it is behind.
    pub(crate) fn reach(&self, stage: usize) {
        let mut reached = self.stage.lock().unwrap();
        *reached = stage.max(*reached);
        self.moved.notify_all();
    }
    /// Returns once the count is at least `stage`.
    pub(crate) fn until(&self, stage: usize) {
        let reached = self.stage.lock().unwrap();
        let (reached, _) = self
            .moved
            .wait_timeout_while(reached, LONG, |reached| *reached < stage)
            .unwrap();
        assert!(*reached >= stage, "stage {stage} was never reached");
    }
}

/// One lane's region: the Agent's mapping, which created it, the
/// extension's port and the pool the extension keeps over the slab, with
/// the control the extension rings on.
pub(crate) struct Rig {
    pub(crate) agent: Region,
    /// The slab of the lane's link as the scripted Agent holds it: a slot
    /// for each slot of the region, where the Agent leaves the cell it
    /// hands over under that slot (`land`). The port maps it for reading.
    link: crate::slab::Slab,
    /// The Agent's end of the pipe whose other end the port keeps while it
    /// maps the link's slab: it reads the end of its stream once the port
    /// is gone.
    _let_go: std::os::fd::OwnedFd,
    pub(crate) port: Port,
    pub(crate) pool: Pool,
    pub(crate) slots: u16,
    control: Box<Control>,
    /// The doorbells' request IDs drawn so far.
    drawn: AtomicU64,
    /// What the rig's `live` answers: zero while the extension lives.
    pub(crate) dead: AtomicI32,
    /// Set by the Agent's script for a wait of the operation to pass its
    /// deadline: the rig's `live`, the next time a wait asks it, moves the
    /// extension's fake clock, which stands still, on by a wait's deadline,
    /// once. The wait that asked passes its deadline at its next slice, and
    /// the wait for the Agent's answer to the CANCEL, which starts behind
    /// it, lasts until the script answers.
    pub(crate) lapse: AtomicBool,
    /// The rig's `live` ended a wait that outlived LIFETIME.
    outlived: AtomicBool,
}
/// A region name no other region of this process has, with no object under
/// it. The rig's regions and the folders' regions of
/// server/link_entry_tests.rs take their names from this one count, so no
/// two tests that run at once share one. A run that was killed leaves its
/// names, and a later process may have its ID: such a name goes before a
/// test uses it.
pub(crate) fn fresh() -> CString {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let next = NEXT.fetch_add(1, Ordering::Relaxed);
    let name = CString::new(format!("/rfs-e{}-{next}", std::process::id())).unwrap();
    let _ = region::unlink(&name);
    name
}
impl Rig {
    /// A region of `slots` slots that the Agent serves. This thread's fake
    /// clock stands at START.
    pub(crate) fn new(slots: u16) -> Self {
        NOW.set(START);
        let name = fresh();
        let agent = Region::create(&name, slots, SLOT);
        let port = agent
            .as_ref()
            .map_err(|&code| code)
            .and_then(|agent| Port::map(&name, agent.bytes()));
        // Both ends hold their mapping, or the test ends here: either way
        // the name goes.
        let _ = region::unlink(&name);
        let (agent, mut port) = (agent.unwrap(), port.unwrap());
        let link = crate::slab::Slab::create(slots as usize * SLOT).unwrap();
        let (let_go, held) = crate::link_client::pipe().unwrap();
        port.take_slab(link.descriptor().try_clone_to_owned().unwrap(), held)
            .unwrap();
        agent.set_channel(CHANNEL);
        agent.set_state(ATTACHED, 0);
        RUNG.with_borrow_mut(Vec::clear);
        DEAF.set(0);
        let peer = Peer {
            transfer,
            poll: probe,
            duplicate,
        };
        Self {
            pool: Pool::new(port.slab(), slots as usize * SLOT, SLOT, slots).unwrap(),
            agent,
            link,
            _let_go: let_go,
            port,
            slots,
            control: control::create(control_hooks::open(peer)).unwrap(),
            drawn: AtomicU64::new(DOORBELLS),
            dead: AtomicI32::new(0),
            lapse: AtomicBool::new(false),
            outlived: AtomicBool::new(false),
        }
    }
    /// Lends `call` what an operation borrows of the lane, on this thread's
    /// fake clock, which stands still for the call. A wait of the call that
    /// outlived LIFETIME fails the test.
    pub(crate) fn lend<R>(&self, call: impl FnOnce(&Io) -> R) -> R {
        let _clock = clock_hooks::arm(clock, None);
        let started = Instant::now();
        let doorbell = || self.drawn.fetch_add(1, Ordering::Relaxed) + 1;
        let live = || {
            if self.lapse.swap(false, Ordering::Relaxed) {
                set_clock(clock() + verbs::TIMEOUT);
            }
            match self.dead.load(Ordering::Relaxed) {
                0 if started.elapsed() > LIFETIME => {
                    eprintln!("a wait of the operation outlived {LIFETIME:?}");
                    self.outlived.store(true, Ordering::Relaxed);
                    OUTLIVED
                }
                code => code,
            }
        };
        let result = call(&Io {
            port: &self.port,
            pool: &self.pool,
            control: &self.control,
            doorbell: &doorbell,
            live: &live,
        });
        assert!(
            !self.outlived.load(Ordering::Relaxed),
            "a wait of the operation outlived {LIFETIME:?}"
        );
        result
    }
    /// The slots that are not free.
    pub(crate) fn out(&self) -> usize {
        self.slots as usize - self.pool.free()
    }

    /// The Agent's: the next descriptor of the ring, once the extension
    /// pushed one.
    pub(crate) fn pop(&self) -> Descriptor {
        let start = Instant::now();
        // A push wakes no one here: a look every nap.
        loop {
            if let Some(descriptor) = self.agent.pop().unwrap() {
                return descriptor;
            }
            assert!(start.elapsed() < LONG, "no descriptor was pushed");
            thread::sleep(NAP);
        }
    }
    /// The Agent's: lets the operation's wait pass its deadline (`lapse`),
    /// takes the CANCEL of request `id` on `seat` that the port then
    /// pushes, behind the FEEDs of a write that it had not taken, and ends
    /// the request on the seat as the Agent does.
    pub(crate) fn give_up(&self, seat: usize, id: u64) {
        self.lapse.store(true, Ordering::Relaxed);
        let cancel = loop {
            let next = self.pop();
            if next.operation != region::TLRegionOperationFeed {
                break next;
            }
        };
        assert_eq!(
            cancel,
            Descriptor {
                operation: region::TLRegionOperationCancel,
                seat: seat as u32,
                id,
                a: 0,
                b: 0
            }
        );
        self.agent.finish(seat, libc::ECANCELED as u32, false, None);
    }
    /// The Agent's: takes the OPEN of request `id` on `seat`, checks it as
    /// the Agent does and begins the request: the request, and the slots
    /// the seat lists for its cells.
    pub(crate) fn admit(&self, seat: usize, id: u64) -> (cell::Request, Vec<Slot>) {
        let open = loop {
            let next = self.pop();
            // The FEEDs of a write that ended are dropped.
            let stale = next.operation == region::TLRegionOperationFeed && next.id < id;
            if !stale {
                break next;
            }
        };
        assert_eq!(
            (open.operation, open.seat, open.id),
            (region::TLRegionOperationOpen, seat as u32, id)
        );
        let request = self.agent.request(seat).unwrap();
        let slots = self.agent.landing(seat, &request, open.a).unwrap().to_vec();
        self.agent.begin(seat, id).unwrap();
        (request, slots)
    }
    /// The Agent's: hands one verified DATA cell over under `slot`, header
    /// and payload, as cell `sequence` of request `id`: the cell is in the
    /// link's slab, in the slot of `slot`'s own number, and the region's
    /// table says so.
    pub(crate) fn land(&self, slot: Slot, id: u64, sequence: u64, offset: u64, payload: &[u8]) {
        let header =
            cell::Header::data(CHANNEL, id, sequence, offset, payload, false, crc::checksum);
        let mut sealed = [0; HEADER];
        header.seal(1 + sequence as u32, &mut sealed, crc::checksum);
        // SAFETY: a slot of the Agent's mapping of the link's slab, at
        // least a cell long, which the extension reads only once the cell
        // is counted ready.
        unsafe {
            let at = self
                .link
                .base()
                .cast::<u8>()
                .add(slot.index() as usize * SLOT);
            ptr::copy_nonoverlapping(sealed.as_ptr(), at, HEADER);
            ptr::copy_nonoverlapping(payload.as_ptr(), at.add(HEADER), payload.len());
        }
        self.agent.hand(slot, slot.index());
    }
    /// The Agent's: lands the cells `cells` of the batch `request`, each
    /// with its file's bytes, in the slots its seat lists.
    pub(crate) fn land_batch(
        &self,
        id: u64,
        request: &cell::Request,
        slots: &[Slot],
        cells: Range<u64>,
    ) {
        for sequence in cells {
            let (entry, offset, bytes) = cell::batch_cell(request.entries(), sequence).unwrap();
            let payload = pattern(request.entries()[entry].handle, offset, bytes as usize);
            self.land(slots[sequence as usize], id, sequence, offset, &payload);
        }
    }
    /// The Agent's: lands the cells `cells` of the READ `request`.
    pub(crate) fn land_read(
        &self,
        id: u64,
        request: &cell::Request,
        slots: &[Slot],
        cells: Range<u64>,
    ) {
        for sequence in cells {
            let (offset, bytes) =
                cell::read_cell(request.offset, request.length, sequence).unwrap();
            let payload = pattern(request.handle, offset, bytes as usize);
            self.land(slots[sequence as usize], id, sequence, offset, &payload);
        }
    }
    /// The Agent's: counts the first `count` cells of the seat's read
    /// ready.
    pub(crate) fn ready(&self, seat: usize, count: u64) {
        self.agent.set(seat, Word::Ready, count as u32);
        self.agent.signal(seat);
    }
    /// Returns once a thread sleeps on `seat`: its call found nothing to
    /// return with and waits for the Agent.
    pub(crate) fn asleep(&self, seat: usize) {
        let at = offset_of!(TLRegionHead, seats)
            + seat * size_of::<TLRegionSeat>()
            + offset_of!(TLRegionSeat, sleeping);
        let head = region::TLRegionHeadBytes as usize;
        // SAFETY: an aligned word of the head, which starts `head` bytes
        // before the slab, in a mapping that lives as long as the region.
        let sleeping = unsafe { &*self.agent.slab().sub(head).add(at).cast::<AtomicU32>() };
        let start = Instant::now();
        // The port wakes no one when it sleeps: a look every nap.
        while sleeping.load(Ordering::SeqCst) == 0 {
            assert!(start.elapsed() < LONG, "no thread slept on seat {seat}");
            thread::sleep(NAP);
        }
    }
    /// The bytes of the cell handed over under `slot`, as the extension
    /// reads them through its port: its header and its payload.
    pub(crate) fn cell(&self, slot: u16) -> (cell::Header, Vec<u8>) {
        let at = self.port.cell(slot).expect("a cell handed over");
        // SAFETY: a cell of the port's mapping of the link's slab, which
        // the test holds and nothing writes.
        let bytes = unsafe { slice::from_raw_parts(at, CELL) };
        let header = cell::Header::decode(bytes, crc::checksum).expect("a cell");
        (
            header,
            bytes[HEADER..HEADER + header.payload as usize].to_vec(),
        )
    }
}

/// The Agent's half of one write: what it took of the write's cells.
pub(crate) struct Taker {
    pub(crate) id: u64,
    pub(crate) request: cell::Request,
    /// The cells it took, in order: the count the seat's `taken` holds.
    pub(crate) taken: u64,
    /// The payload it copied out of each cell, by sequence, as it last took
    /// that cell.
    pub(crate) cells: Vec<Vec<u8>>,
    /// How many times it took each cell.
    pub(crate) times: Vec<u32>,
    /// Where the run in hand ends: the cells below it were fed.
    fed: u64,
    /// The cell a retry goes on from, until its FEED came.
    rewound: Option<u64>,
    passes: u32,
}
impl Rig {
    /// The Agent's: takes the OPEN of write `id` and begins it.
    pub(crate) fn admit_write(&self, id: u64) -> Taker {
        let (request, slots) = self.admit(WRITER, id);
        assert!(slots.is_empty());
        let cells = 1 + cell::cells(request.length) as usize;
        Taker {
            id,
            request,
            taken: 0,
            cells: vec![Vec::new(); cells],
            times: vec![0; cells],
            fed: 0,
            rewound: None,
            passes: 0,
        }
    }
    /// The Agent's: takes the write's cells until it took cell
    /// `until - 1` and no further, from the FEEDs the extension pushes: it
    /// reads where each cell is in the seat's feed, copies the payload out
    /// of that slot and counts the cell taken. Each run starts at the cell
    /// the write is at; after a retry the runs fed before it are dropped.
    pub(crate) fn take(&self, taker: &mut Taker, until: u64) {
        while taker.taken < until {
            if taker.fed <= taker.taken {
                let feed = self.pop();
                assert_eq!(
                    (feed.operation, feed.seat, feed.id),
                    (region::TLRegionOperationFeed, WRITER as u32, taker.id)
                );
                if let Some(rewound) = taker.rewound {
                    if feed.a != rewound {
                        assert!(feed.a > rewound, "a run below the retry's cell");
                        continue;
                    }
                    taker.rewound = None;
                }
                assert_eq!(feed.a, taker.taken, "a run out of order");
                assert!((1..=FEED).contains(&feed.b), "a run of {} cells", feed.b);
                taker.fed = feed.a + feed.b;
            }
            let sequence = taker.taken;
            let listed = self.agent.fed(WRITER, &taker.request, sequence, 1).unwrap();
            let count = taker.request.count as usize;
            let (_, bytes) = cell::write_cell(count, taker.request.length, sequence).unwrap();
            // SAFETY: a slot of the Agent's mapping, at least a cell long,
            // which the extension wrote before it fed the cell.
            let payload = unsafe {
                slice::from_raw_parts(self.agent.slot(listed[0]).add(HEADER), bytes as usize)
            };
            taker.cells[sequence as usize] = payload.to_vec();
            taker.times[sequence as usize] += 1;
            taker.taken += 1;
            self.agent.set(WRITER, Word::Taken, taker.taken as u32);
            self.agent.signal(WRITER);
        }
    }
    /// The Agent's: the server found a window bad, and the write goes on
    /// from cell `next`.
    pub(crate) fn rewind(&self, taker: &mut Taker, next: u64) {
        taker.passes += 1;
        // The rest of the run in hand is dropped.
        taker.taken = next;
        taker.fed = next;
        taker.rewound = Some(next);
        self.agent.set(WRITER, Word::Rewind, next as u32);
        self.agent.set(WRITER, Word::Taken, next as u32);
        self.agent.set(WRITER, Word::Retries, taker.passes);
        self.agent.set(WRITER, Word::Pass, taker.passes);
        self.agent.signal(WRITER);
    }
}

/// Runs `operation` on this thread, as the extension, against `agent` on a
/// thread of its own: what the operation returned, once the Agent's script
/// ran to its end.
pub(crate) fn play<R>(agent: impl FnOnce() + Send, operation: impl FnOnce() -> R) -> R {
    thread::scope(|scope| {
        let agent = scope.spawn(agent);
        let result = operation();
        agent.join().expect("the scripted Agent");
        result
    })
}
