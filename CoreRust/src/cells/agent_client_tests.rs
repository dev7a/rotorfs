//! The Agent's client channel (agent_client.rs) between its two peers. The
//! Agent's lane, with a folder's channel attached, is one end of a made-up
//! wire (ibv_fake.rs), and a scripted server (scripted.rs) is the other. The
//! folder's region is a real shared memory object mapped twice, as the Agent
//! and the extension map one: the channel holds the Agent's mapping, and
//! the test plays the extension on the other. One thread turns the lane and
//! the server and makes the extension's moves between their turns, so every
//! case runs the same way each time, and a wait is a bounded count of turns.
//! Every object's name is unlinked as soon as both mappings exist, and when
//! its test lets it go, however the test ends.
use super::*;
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    cells::{
        lane::{Hold, Lane, Need},
        link::Turn,
        scripted::{Arrived, CHANNEL, Server, file},
    },
    frame,
    ibv::fake::{Device, Fate, Wire},
    protocol::ReadBatchEntry,
    queue,
    region::{TLRegionHead, TLRegionSeat},
    verbs,
};
use proptest::{prelude::*, sample::Index};
use std::{
    cell::Cell,
    collections::{BTreeMap, HashMap, HashSet},
    ffi::CString,
    mem::offset_of,
    os::unix::net::UnixDatagram,
    sync::{
        Mutex,
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

const KEY: u32 = 0x77;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const PAYLOAD: u64 = protocol::TLShareCellPayloadBytes as u64;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES_OF_A_QUEUE: usize = RECEIVES + 8;
const HEAD: usize = region::TLRegionHeadBytes as usize;
const SEAT: usize = size_of::<TLRegionSeat>();
const SEATS_AT: usize = offset_of!(TLRegionHead, seats);
const RING_AT: usize = offset_of!(TLRegionHead, ring);
const TAIL: usize = offset_of!(TLRegionHead, tail);
/// Where the Agent's words start in a seat.
const SEAT_AGENT: usize = offset_of!(TLRegionSeat, event);
const CANCEL: u32 = region::TLRegionOperationCancel;
const DONE: u32 = region::TLRegionSeatDone as u32;
const RESPONDED: u32 = region::TLRegionSeatResponse as u32;
const REFUSED_SEAT: u32 = region::TLRegionSeatRefused as u32;
const PENDING: u32 = region::TLRegionStatePending;
const ATTACHED: u32 = region::TLRegionStateAttached;
const LOST: u32 = region::TLRegionStateLost;
const FAILED: u32 = region::TLRegionStateFailed;
const DETACHED: u32 = region::TLRegionStateDetached;
const FAULTED: u32 = region::TLRegionStateFaulted;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const EPROTO: u32 = libc::EPROTO as u32;
/// The slots of the Agent's pool, and of the server's.
const POOL: u16 = 200;
const SERVED: u16 = 512;
/// The turns one wait may take: a wait that lasts this long failed.
const TURNS: usize = 20_000;
/// A second folder's channel on the same link.
const OTHER: u32 = CHANNEL + 2;
/// How long a thread that watches a seat may look: only a guard against a
/// hang. It ends on the Done it waits for, or on the Stop flag its test
/// sets however it ends, while the test's own waits count TURNS.
const LONG: Duration = Duration::from_secs(60);

/// Sets a flag when it drops, so that a thread that runs until the flag
/// stops however its test ends.
struct Stop<'a>(&'a AtomicBool);
impl Drop for Stop<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// A name no other test of this process and no other process uses, which is
/// unlinked when its test lets it go, however the test ends.
struct Name(CString);
impl Name {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = CString::new(format!("/rfs-a{}-{next}", std::process::id())).unwrap();
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before a region is made under it.
        let _ = region::unlink(&name);
        Self(name)
    }
}
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// The Agent's end of the wire: its lane, over a pool of its own slab, and
/// the context its runtime borrows. The fields drop in this order, so the
/// lane lets its channels go and the device leaves the wire before the slab
/// goes.
/// The slots a rig's Agent's slab has room for beyond its own. A mounted
/// folder brings its link an extent, a slot for each cell it may hold
/// (links.rs), so the cells it holds take no slot from the link's other
/// uses. Here a folder brings the pool one slot with each cell it comes to
/// hold (`Watched::land`), which keeps the same true to the slot: a test
/// counts the pool's free slots as if no cell were held.
const ROOM: usize = 4 * region::TLRegionSlots as usize;

struct Agent {
    lane: Lane,
    slots: u16,
    context: verbs::Context,
    _queue: Box<queue::Queue>,
    device: Box<Device>,
    _slab: Vec<u8>,
}
impl Agent {
    /// A started lane on `device`, over `slots` slots.
    fn new(mut device: Box<Device>, slots: u16) -> Self {
        // Zeroed, so the pages no cell uses are never touched: the slab
        // has room for the slots its folders bring.
        let mut slab = vec![0; SLOT * (slots as usize + ROOM)];
        let (base, bytes) = (slab.as_mut_ptr(), slab.len());
        let mut queue = Box::new(device.queue(base, bytes, 0, CELL as u32));
        let context = verbs::Context {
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
        };
        let pool = Pool::reserved(base, bytes, SLOT, slots).unwrap();
        let mut agent = Self {
            lane: Lane::new(Arc::new(pool)),
            slots,
            context,
            _queue: queue,
            device,
            _slab: slab,
        };
        // SAFETY: the device, its queue and the slab outlive the context,
        // and this thread alone posts and polls them.
        let r = unsafe { verbs::Runtime::direct(&agent.context) };
        assert_eq!(agent.lane.start(&r), Ok(()));
        agent
    }
    fn turn(&mut self) -> Result<Turn, c_int> {
        // SAFETY: as in new().
        let r = unsafe { verbs::Runtime::direct(&self.context) };
        self.lane.turn(&r)
    }
    fn retire(&mut self, code: c_int) -> c_int {
        // SAFETY: as in new().
        let r = unsafe { verbs::Runtime::direct(&self.context) };
        self.lane.retire(&r, code)
    }
    fn free(&self) -> usize {
        self.lane.pool().free()
    }
}

/// What one call of a channel's `feed` did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Call {
    /// The highest request ID the channel had taken when it returned.
    last: u64,
    /// The cells of a write it copied.
    copied: u64,
    /// The descriptors it took out of the ring.
    popped: u32,
    /// The cells of its open reads that had landed when it began: the sum
    /// of the sequences each expects next.
    landed: u64,
    /// The channel's mark of a wake its bell ended, when the call began:
    /// every call of the first turn after such a wake has it.
    woke: Option<u64>,
}
/// A folder's channel, and a record of each call of its `feed`.
struct Watched {
    client: Client,
    calls: Arc<Mutex<Vec<Call>>>,
}
impl Channel for Watched {
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        let holding = |client: &Client| client.held.iter().filter(|&&held| held != 0).count();
        let before = holding(&self.client);
        let landed = self.client.land(pool, cell);
        // One slot for each cell the folder holds more (`ROOM`).
        assert!(pool.grow((holding(&self.client) - before) as u16));
        landed
    }
    fn kept(&mut self) -> bool {
        self.client.kept()
    }
    fn hands(&self) -> bool {
        self.client.hands()
    }
    fn forsake(&mut self) -> crate::cells::lane::Forsaken {
        self.client.forsake()
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let taken = |client: &Client| client.write.as_ref().map(|write| (write.id, write.taken));
        let popped = |client: &Client| client.region.taken().load(Ordering::Relaxed);
        let before = taken(&self.client);
        let head = popped(&self.client);
        let landed = self
            .client
            .reads
            .iter()
            .flatten()
            .map(|read| read.landed)
            .sum();
        let woke = self.client.woke;
        self.client.feed(pool, out);
        let copied = match (before, taken(&self.client)) {
            (Some((id, before)), Some((same, after))) if id == same => after - before,
            (None, Some((_, after))) => after,
            _ => 0,
        };
        self.calls.lock().unwrap().push(Call {
            last: self.client.last,
            copied,
            popped: popped(&self.client).wrapping_sub(head),
            landed,
            woke,
        });
    }
    fn end(&mut self, code: c_int, lost: bool) {
        self.client.end(code, lost);
    }
    fn busy(&self) -> bool {
        self.client.busy()
    }
    fn need(&self) -> Need {
        self.client.need()
    }
    fn pending(&self) -> bool {
        self.client.pending()
    }
    fn arm(&self, wait: u32) -> bool {
        self.client.arm(wait)
    }
    fn disarm(&self) {
        self.client.disarm();
    }
    fn rung(&mut self, woke: u64) {
        self.client.rung(woke);
    }
    fn turned(&mut self) {
        self.client.turned();
    }
    fn listen(&mut self) {
        self.client.listen();
    }
}

/// One folder: the extension's mapping of its region, whose other mapping
/// its channel on the Agent's lane holds.
struct Folder {
    extension: Region,
    /// The Agent's slab, where the cells handed to the folder are.
    link: *const u8,
    channel: u32,
    slots: u16,
    calls: Arc<Mutex<Vec<Call>>>,
    /// The request `open` opened last on each seat.
    opened: [AtomicU64; 3],
}
impl Folder {
    /// The 32-bit word `at` bytes into the head, as a process that follows
    /// no rule reaches it.
    fn word(&self, at: usize) -> &AtomicU32 {
        assert!(at.is_multiple_of(4) && at + 4 <= HEAD);
        // SAFETY: an aligned word of the head, which starts HEAD before the
        // slab, in a mapping that lives as long as the region.
        unsafe { &*self.extension.slab().sub(HEAD).add(at).cast::<AtomicU32>() }
    }
    /// Writes `bytes` over the head from `at`.
    fn scribble(&self, at: usize, bytes: &[u8]) {
        assert!(at + bytes.len() <= HEAD);
        // SAFETY: within the head of a live mapping; a raw copy, as the
        // other process writes.
        unsafe {
            ptr::copy_nonoverlapping(
                bytes.as_ptr(),
                self.extension.slab().sub(HEAD).add(at),
                bytes.len(),
            )
        };
    }
    /// A copy of `length` bytes of the head from `at`.
    fn head(&self, at: usize, length: usize) -> Vec<u8> {
        assert!(at + length <= HEAD);
        // SAFETY: within the head of a live mapping, which nothing writes
        // while the test reads it: the lane turns on this thread.
        unsafe { slice::from_raw_parts(self.extension.slab().sub(HEAD).add(at), length) }.to_vec()
    }
    /// The bytes of `slot` of the slab.
    fn slot(&self, slot: u16) -> &[u8] {
        assert!(slot < self.slots);
        // SAFETY: a slot of the live slab, which nothing writes while the
        // test reads it: the lane turns on this thread.
        unsafe { slice::from_raw_parts(self.extension.slab().add(slot as usize * SLOT), SLOT) }
    }
    /// Writes `bytes` into `slot` from `at`, as the extension prepares a
    /// cell there.
    fn put(&self, slot: u16, at: usize, bytes: &[u8]) {
        assert!(slot < self.slots && at + bytes.len() <= SLOT);
        // SAFETY: within a slot of the live slab; a raw copy.
        unsafe {
            ptr::copy_nonoverlapping(
                bytes.as_ptr(),
                self.extension.slab().add(slot as usize * SLOT + at),
                bytes.len(),
            )
        };
    }
    /// Fills the whole slab with `byte`.
    fn fill(&self, byte: u8) {
        // SAFETY: the slab of the live mapping.
        unsafe { ptr::write_bytes(self.extension.slab(), byte, self.slots as usize * SLOT) };
    }
    /// The slot of the Agent's slab that holds the cell handed over under
    /// `slot`, if one was.
    fn handed(&self, slot: u16) -> Option<u16> {
        self.extension.handed(slot)
    }
    /// The cell handed over under `slot`, as the extension reads it in the
    /// Agent's slab: its header and its payload.
    fn cell(&self, slot: u16) -> (cell::Header, Vec<u8>) {
        let at = self.handed(slot).expect("a cell handed over") as usize;
        // SAFETY: a slot of the Agent's live slab, which no receive is
        // posted in while the folder holds it.
        let bytes = unsafe { slice::from_raw_parts(self.link.add(at * SLOT), SLOT) };
        let header = cell::Header::decode(bytes, crc::checksum).expect("a cell's header");
        (
            header,
            bytes[HEADER..HEADER + header.payload as usize].to_vec(),
        )
    }
    fn push(&self, operation: u32, seat: u32, id: u64, a: u64, b: u64) -> Result<(), c_int> {
        self.extension.push(Descriptor {
            operation,
            seat,
            id,
            a,
            b,
        })
    }
    /// Writes `request` and `slots` into `seat` and pushes its OPEN, as an
    /// extension does, with no push time.
    fn open(&self, seat: usize, id: u64, request: &cell::Request, slots: &[u16]) {
        self.open_stamped(seat, id, request, slots, 0);
    }
    /// The same, with `stamp` as the push time the OPEN carries.
    fn open_stamped(
        &self,
        seat: usize,
        id: u64,
        request: &cell::Request,
        slots: &[u16],
        stamp: u64,
    ) {
        let mut record = [0; REQUEST];
        cell::encode_request(request, &mut record);
        self.extension.put_request(seat, &record);
        self.extension.put_slots(seat, slots);
        self.opened[seat].store(id, Ordering::Relaxed);
        self.push(OPEN, seat as u32, id, slots.len() as u64, stamp)
            .unwrap();
    }
    fn ready(&self, seat: usize) -> u64 {
        u64::from(self.extension.get(seat, Word::Ready))
    }
    fn get(&self, word: Word) -> u64 {
        u64::from(self.extension.get(WRITE_SEAT, word))
    }
    /// The status and the flags of the request opened last on the seat,
    /// once it is Done. As an extension does, it reads the seat's words
    /// only once the seat serves that request.
    fn done(&self, seat: usize) -> Option<(u32, u32)> {
        if self.extension.serving(seat) != self.opened[seat].load(Ordering::Relaxed) {
            return None;
        }
        let flags = self.extension.flags(seat);
        (flags & DONE != 0).then(|| (self.extension.status(seat), flags))
    }
    /// The region's state and its errno.
    fn state(&self) -> (u32, u32) {
        (self.extension.state(), self.extension.error())
    }
    /// Asserts that the slots hold the cells of read `id`, each the cell
    /// its sequence names with the file's bytes.
    fn holds(&self, id: u64, request: &cell::Request, slots: &[u16]) {
        assert_eq!(slots.len() as u64, cells(request));
        for (sequence, &slot) in slots.iter().enumerate() {
            let (offset, bytes) = expects(request, sequence as u64).unwrap();
            let (header, payload) = self.cell(slot);
            assert_eq!(
                (header.kind, header.channel, header.request),
                (KIND_DATA, self.channel, id)
            );
            assert_eq!(
                (header.sequence, header.offset, header.payload),
                (sequence as u64, offset, bytes)
            );
            assert!(
                payload == file(offset, bytes as usize),
                "cell {sequence} holds other bytes"
            );
        }
    }
    /// The calls of the channel's `feed` so far.
    fn calls(&self) -> Vec<Call> {
        self.calls.lock().unwrap().clone()
    }
}

fn batch(entries: &[(u64, u64, u32)]) -> cell::Request {
    let mut request = cell::Request {
        operation: BATCH,
        count: entries.len() as u32,
        ..Default::default()
    };
    for (place, &(handle, offset, length)) in request.entries.iter_mut().zip(entries) {
        *place = ReadBatchEntry {
            handle,
            offset,
            length,
        };
    }
    request
}
fn read(offset: u64, length: u64) -> cell::Request {
    cell::Request {
        operation: READ,
        handle: 7,
        offset,
        length,
        ..Default::default()
    }
}
fn write(count: u32, length: u64) -> cell::Request {
    cell::Request {
        operation: WRITE,
        count,
        handle: 7,
        length,
        ..Default::default()
    }
}
/// The DATA cells of a request: a read's, or a write's with its table.
fn cells(request: &cell::Request) -> u64 {
    match request.operation {
        BATCH => request
            .entries()
            .iter()
            .map(|entry| cell::cells(u64::from(entry.length)))
            .sum(),
        READ => cell::cells(request.length),
        _ => 1 + cell::cells(request.length),
    }
}
/// What DATA cell `sequence` of a read carries.
fn expects(request: &cell::Request, sequence: u64) -> Option<(u64, u32)> {
    if request.operation == BATCH {
        cell::batch_cell(request.entries(), sequence).map(|(_, offset, bytes)| (offset, bytes))
    } else {
        cell::read_cell(request.offset, request.length, sequence)
    }
}
/// `count` distinct slots of a slab of `slots`, a power of two, in an order
/// that is not the slab's.
fn scattered(count: u64, slots: u16) -> Vec<u16> {
    assert!(slots.is_power_of_two() && count <= u64::from(slots));
    (0..count as u16)
        .map(|index| (index * 5 + 3) % slots)
        .collect()
}
/// A write's response record.
fn response(id: u64, status: c_int, handle: u64, transferred: u64) -> [u8; RESPONSE] {
    let mut response = [0; RESPONSE];
    put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut response, 8, status as u32);
    put_u32(&mut response, 12, protocol::TLShareItemTypeFile as u32);
    put_u64(&mut response, 16, id);
    put_u64(&mut response, 24, handle);
    put_u64(&mut response, 32, 9);
    put_u64(&mut response, 40, transferred);
    put_u64(&mut response, 56, 8192);
    response
}

/// Queues DATA cell `sequence` of `channel`'s read `id`, its payload
/// checked.
fn data(server: &mut Server, channel: u32, id: u64, sequence: u64, offset: u64, payload: &[u8]) {
    let header = cell::Header::data(channel, id, sequence, offset, payload, true, crc::checksum);
    server.queue(header, payload);
}
fn ack(server: &mut Server, channel: u32, id: u64, next: u64, status: c_int) {
    let header = cell::Header {
        kind: KIND_ACK,
        channel,
        request: id,
        sequence: next,
        status: status as u32,
        ..cell::Header::default()
    };
    server.queue(header, &[]);
}
/// Queues a FINAL: a refusal when `refused`, with a write's response.
fn last(
    server: &mut Server,
    channel: u32,
    id: u64,
    status: c_int,
    refused: bool,
    response: Option<&[u8; RESPONSE]>,
) {
    let payload = response.map_or(&[][..], |response| &response[..]);
    let mut header = cell::Header::data(channel, id, 0, 0, payload, false, crc::checksum);
    header.kind = KIND_FINAL;
    header.status = status as u32;
    if refused {
        header.flags |= REFUSED;
    }
    server.queue(header, payload);
}

/// A write as the server took it.
struct Written {
    request: cell::Request,
    /// The cell it expects next, and where its window ends.
    next: u64,
    end: u64,
    /// The payload of each cell it took, by sequence: the latest one.
    cells: BTreeMap<u64, Vec<u8>>,
    /// The server asked for a window of it again.
    stumbled: bool,
}
/// What the server does with the cells that land: a share server's part of
/// the operations, as far as a client sees it.
#[derive(Default)]
struct Model {
    /// Every REQUEST and ACK that landed, in order: (channel, kind,
    /// request, sequence, status).
    control: Vec<(u32, u32, u64, u64, u32)>,
    /// Every REQUEST's record, in order.
    asked: Vec<(u32, u64, cell::Request)>,
    /// Every DATA cell that landed, in order: (channel, request, sequence).
    data: Vec<(u32, u64, u64)>,
    reads: HashMap<(u32, u64), cell::Request>,
    writes: HashMap<(u32, u64), Written>,
    /// The writes whose last cell landed.
    written: HashMap<(u32, u64), Written>,
    /// The ACKs the server sent for writes, in order: (request, next,
    /// status).
    answered: Vec<(u64, u64, c_int)>,
    /// The requests the server refuses, each with its errno.
    refuse: HashMap<u64, c_int>,
    /// The requests the server takes and never answers.
    mute: HashSet<u64>,
    /// The windows of a write the server asks for again, oldest first: the
    /// write, the window's end, and the cell to send again from.
    again: Vec<(u64, u64, u64)>,
    /// A write the server ends early: the write, the cells it takes first,
    /// its FINAL's status and the bytes its response names.
    early: Option<(u64, u64, c_int, u64)>,
    /// The channels whose every write the server asks for again once,
    /// from the middle of its first window.
    stumble: HashSet<u32>,
    /// The requests whose CANCEL landed, and the DATA cells of them that
    /// landed after it.
    cancelled: HashSet<(u32, u64)>,
    late: u64,
    /// The server only records: the test sends its cells.
    manual: bool,
}
impl Model {
    /// Sends the pass of read `key` from cell `from`.
    fn pass(server: &mut Server, key: (u32, u64), request: &cell::Request, from: u64) {
        let total = cells(request);
        let end = if request.operation == READ {
            (from + READ_WINDOW).min(total)
        } else {
            total
        };
        for sequence in from..end {
            let (offset, bytes) = expects(request, sequence).unwrap();
            let payload = file(offset, bytes as usize);
            data(server, key.0, key.1, sequence, offset, &payload);
        }
    }
    fn serve(&mut self, server: &mut Server, landed: &[Arrived]) {
        for (header, payload) in landed {
            assert!(header.intact(payload, crc::checksum));
            let (channel, id) = (header.channel, header.request);
            let key = (channel, id);
            if header.kind != KIND_DATA {
                self.control
                    .push((channel, header.kind, id, header.sequence, header.status));
            }
            match header.kind {
                KIND_REQUEST => {
                    let request = cell::request(payload).expect("a REQUEST's record");
                    self.asked.push((channel, id, request));
                    if self.manual || self.mute.contains(&id) {
                        continue;
                    }
                    if let Some(errno) = self.refuse.remove(&id) {
                        last(server, channel, id, errno, true, None);
                    } else if request.operation == WRITE {
                        let total = cells(&request);
                        let written = Written {
                            request,
                            next: 0,
                            end: total.min(1 + WRITE_WINDOW),
                            cells: BTreeMap::new(),
                            stumbled: false,
                        };
                        self.writes.insert(key, written);
                    } else {
                        Self::pass(server, key, &request, 0);
                        self.reads.insert(key, request);
                    }
                }
                KIND_ACK => {
                    if self.manual {
                        continue;
                    }
                    let request = *self.reads.get(&key).expect("an ACK for an open read");
                    if header.status == 0 && header.sequence == cells(&request) {
                        self.reads.remove(&key);
                    } else {
                        Self::pass(server, key, &request, header.sequence);
                    }
                }
                KIND_DATA => {
                    self.data.push((channel, id, header.sequence));
                    self.late += u64::from(self.cancelled.contains(&key));
                    // The server drops the DATA of a write it does not have
                    // open.
                    let Some(write) = self.writes.get_mut(&key) else {
                        continue;
                    };
                    let request = write.request;
                    let total = cells(&request);
                    assert_eq!(header.sequence, write.next, "a write's cell out of order");
                    let place =
                        cell::write_cell(request.count as usize, request.length, header.sequence);
                    assert_eq!(place, Some((header.offset, header.payload)));
                    assert!(
                        header.sequence != 0 || header.flags & CHECKED != 0,
                        "a table that is not checked"
                    );
                    write.cells.insert(header.sequence, payload.clone());
                    write.next += 1;
                    if let Some((_, _, status, bytes)) = self
                        .early
                        .filter(|&(of, after, ..)| of == id && after == write.next)
                    {
                        let record = response(id, status, request.handle, bytes);
                        last(server, channel, id, status, false, Some(&record));
                        self.writes.remove(&key);
                        continue;
                    }
                    if write.next != write.end {
                        continue;
                    }
                    let again = self
                        .again
                        .first()
                        .is_some_and(|&(of, end, _)| of == id && end == write.end);
                    let stumbles = self.stumble.contains(&channel) && !write.stumbled;
                    if stumbles {
                        write.stumbled = true;
                        write.next = write.end / 2;
                        ack(server, channel, id, write.next, libc::EBADMSG);
                        self.answered.push((id, write.next, libc::EBADMSG));
                    } else if again {
                        let (_, _, from) = self.again.remove(0);
                        ack(server, channel, id, from, libc::EBADMSG);
                        self.answered.push((id, from, libc::EBADMSG));
                        write.next = from;
                    } else if write.end < total {
                        ack(server, channel, id, write.end, 0);
                        self.answered.push((id, write.end, 0));
                        write.end = (write.end + WRITE_WINDOW).min(total);
                    } else {
                        let record = response(id, 0, request.handle, request.length);
                        last(server, channel, id, 0, false, Some(&record));
                        let write = self.writes.remove(&key).unwrap();
                        self.written.insert(key, write);
                    }
                }
                KIND_CANCEL => {
                    self.cancelled.insert(key);
                    if self.manual {
                        continue;
                    }
                    // An open request ends with one FINAL, after no DATA
                    // of it. One that ended by itself crossed its CANCEL,
                    // and one the server never answers stays unanswered.
                    let open =
                        self.reads.remove(&key).is_some() | self.writes.remove(&key).is_some();
                    if open {
                        server.drop_data(channel, id);
                        last(server, channel, id, libc::ECANCELED, false, None);
                    }
                }
                _ => panic!("a FINAL from a client"),
            }
        }
    }
    /// The CANCELs that landed: (channel, request).
    fn cancels(&self) -> Vec<(u32, u64)> {
        let cancel = |cell: &&(u32, u32, u64, u64, u32)| cell.1 == KIND_CANCEL;
        let named = |cell: &(u32, u32, u64, u64, u32)| (cell.0, cell.2);
        self.control.iter().filter(cancel).map(named).collect()
    }
    /// The ACKs of `id` that landed: (next, status).
    fn acks(&self, id: u64) -> Vec<(u64, u32)> {
        self.control
            .iter()
            .filter(|cell| cell.1 == KIND_ACK && cell.2 == id)
            .map(|cell| (cell.3, cell.4))
            .collect()
    }
    /// The REQUESTs that landed: (channel, request).
    fn requests(&self) -> Vec<(u32, u64)> {
        self.asked.iter().map(|asked| (asked.0, asked.1)).collect()
    }
}

/// The Agent's lane and the scripted server on the two ends of a wire. The
/// Agent drops first, then the server.
struct Rig {
    wire: Arc<Wire>,
    agent: Agent,
    server: Server,
    model: Model,
    /// The cells that landed at the Agent.
    landed: u64,
    /// The waits and clocks of the rig's folders' channels, unless a test
    /// names others (`folder_timed`).
    timing: Timing,
}
impl Rig {
    fn new() -> Self {
        Self::over(POOL, SERVED)
    }
    /// A rig whose Agent has a pool of `pool` slots and whose server has
    /// one of `served`.
    fn over(pool: u16, served: u16) -> Self {
        let (wire, [first, second]) = Wire::pair(KEY, ENTRIES_OF_A_QUEUE);
        Self {
            wire,
            agent: Agent::new(first, pool),
            server: Server::new(second, served),
            model: Model::default(),
            landed: 0,
            timing: PRODUCT,
        }
    }
    /// A folder with a slab of `slots` slots, its channel `channel` open on
    /// the Agent's lane.
    fn folder(&mut self, channel: u32, slots: u16) -> Folder {
        self.folder_timed(channel, slots, self.timing)
    }
    /// A folder whose channel waits for its extension as `timing` says.
    fn folder_timed(&mut self, channel: u32, slots: u16, timing: Timing) -> Folder {
        self.folder_with(channel, slots, timing, None)
    }
    /// A folder whose channel has a bell, and the extension's end of it,
    /// which has sent nothing yet.
    fn belled(&mut self, channel: u32, slots: u16) -> (Folder, UnixDatagram) {
        let (agent, extension) = UnixDatagram::pair().unwrap();
        agent.set_nonblocking(true).unwrap();
        let folder = self.folder_with(channel, slots, self.timing, Some(agent.into()));
        (folder, extension)
    }
    /// A folder whose channel's bell is confirmed: the extension's first
    /// datagram came, and the channel read it on a turn that reads the
    /// clock.
    fn confirmed(&mut self, channel: u32, slots: u16) -> (Folder, UnixDatagram) {
        let (folder, extension) = self.belled(channel, slots);
        extension.send(&[0]).unwrap();
        self.agent.lane.listen();
        (folder, extension)
    }
    /// A folder's write lane: a folder whose channel opens writes only
    /// (`Client::writing`).
    fn writer(&mut self, channel: u32, slots: u16) -> Folder {
        self.folder_as(channel, slots, self.timing, None, true)
    }
    /// A folder whose channel waits as `timing` says, with `bell` as the
    /// Agent's end of its bell.
    fn folder_with(
        &mut self,
        channel: u32,
        slots: u16,
        timing: Timing,
        bell: Option<OwnedFd>,
    ) -> Folder {
        self.folder_as(channel, slots, timing, bell, false)
    }
    /// The same, as a write lane's channel when `writes`.
    fn folder_as(
        &mut self,
        channel: u32,
        slots: u16,
        timing: Timing,
        bell: Option<OwnedFd>,
        writes: bool,
    ) -> Folder {
        let name = Name::new();
        let agent = Arc::new(Region::create(&name.0, slots, SLOT).unwrap());
        let extension = Region::open(&name.0, agent.bytes()).unwrap();
        // Both mappings exist: nothing opens the object again.
        drop(name);
        assert_eq!(extension.state(), PENDING);
        let calls = Arc::new(Mutex::new(Vec::new()));
        let client = Client::timed(agent, channel, timing, bell).unwrap();
        let watched = Watched {
            client: if writes { client.writing() } else { client },
            calls: Arc::clone(&calls),
        };
        assert_eq!(watched.hands(), !writes);
        assert_eq!(watched.client.channel(), channel);
        assert_eq!(self.agent.lane.attach(channel, Box::new(watched)), Ok(()));
        if channel != CHANNEL {
            self.server.carried.push(channel);
        }
        Folder {
            extension,
            link: self.agent.lane.pool().at(0),
            channel,
            slots,
            calls,
            opened: Default::default(),
        }
    }
    /// One turn of the Agent's lane, then one of the server, which answers
    /// what landed.
    fn step(&mut self) {
        let turn = self.agent.turn().expect("the Agent's lane retired");
        self.landed += u64::from(turn.landed);
        let cells = self.server.turn();
        self.model.serve(&mut self.server, &cells);
        assert_eq!(self.server.failed, 0, "the server's link retired");
    }
    /// Steps until `done`, which it asks before each step.
    fn until(&mut self, what: &str, mut done: impl FnMut(&mut Self) -> bool) {
        for _ in 0..TURNS {
            if done(self) {
                return;
            }
            self.step();
        }
        panic!("{what} did not happen in {TURNS} turns");
    }
    /// Steps until nothing is on its way, and asserts that the Agent's lane
    /// then holds only its receives' slots, beside those its folders hold
    /// (`ROOM`).
    fn settle(&mut self) {
        let mut quiet = 0;
        self.until("the link going quiet", |rig| {
            let busy = rig.agent.lane.in_flight() != 0
                || rig.agent.lane.unsent() != 0
                || rig.wire.posted(1).0 != 0;
            quiet = if busy { 0 } else { quiet + 1 };
            quiet == 3
        });
        assert_eq!(self.agent.free(), self.agent.slots as usize - RECEIVES);
    }
}

/// Damages the payload of DATA cell `sequence` of request `id` on the wire,
/// the first `times` times an end sends it, and counts them.
fn damage(wire: &Wire, id: u64, sequence: u64, times: u32) -> Arc<AtomicU32> {
    let count = Arc::new(AtomicU32::new(0));
    let done = Arc::clone(&count);
    wire.tap(move |_, bytes| {
        let named = u32_at(bytes, 8) == KIND_DATA
            && u64_at(bytes, 16) == id
            && u64_at(bytes, 24) == sequence;
        if named && done.load(Ordering::Relaxed) < times {
            done.fetch_add(1, Ordering::Relaxed);
            bytes[HEADER] ^= 0x80;
        }
        Fate::Deliver
    });
    count
}

/// The constructor publishes the channel and then the state, and refuses a
/// channel no cell carries and a region whose slots hold no cell. A channel
/// dropped while it serves the region leaves it detached.
#[test]
fn a_new_channel_publishes_its_number_and_attaches() {
    let name = Name::new();
    let agent = Arc::new(Region::create(&name.0, 8, SLOT).unwrap());
    let extension = Region::open(&name.0, agent.bytes()).unwrap();
    assert_eq!(
        Client::new(Arc::clone(&agent), 0, None).err(),
        Some(libc::EINVAL)
    );
    assert_eq!((extension.state(), extension.channel()), (PENDING, 0));
    let client = Client::new(Arc::clone(&agent), 0x51, None).unwrap();
    assert_eq!(client.channel(), 0x51);
    assert_eq!((extension.state(), extension.channel()), (ATTACHED, 0x51));
    assert!(!client.busy());
    let events: Vec<u32> = (0..3).map(|seat| extension.event(seat)).collect();
    drop(client);
    assert_eq!((extension.state(), extension.error()), (DETACHED, 0));
    // Every seat's waiter is told.
    for (seat, before) in events.into_iter().enumerate() {
        assert_ne!(extension.event(seat), before);
    }

    let short = Name::new();
    let small = Arc::new(Region::create(&short.0, 8, CELL - 1).unwrap());
    let mapped = Region::open(&short.0, small.bytes()).unwrap();
    assert_eq!(Client::new(small, 5, None).err(), Some(libc::EINVAL));
    assert_eq!((mapped.state(), mapped.channel()), (PENDING, 0));
}

/// A channel arms its region for each wait of the link's thread: a
/// descriptor the extension pushed before it keeps the thread from
/// waiting, and the first push during the wait rings. The channel reads
/// its bell when it rang, BELL_READS datagrams at a time, and the first
/// datagram confirms it. Until then the turns that read the clock read the
/// bell too, and from then on they leave it. A channel with no bell is
/// never confirmed, and still arms.
#[test]
fn a_channel_arms_its_region_and_reads_its_bell() {
    let name = Name::new();
    let agent = Arc::new(Region::create(&name.0, 8, SLOT).unwrap());
    let extension = Region::open(&name.0, agent.bytes()).unwrap();
    let (bell, ring) = UnixDatagram::pair().unwrap();
    bell.set_nonblocking(true).unwrap();
    let mut client = Client::new(Arc::clone(&agent), 0x51, Some(bell.into())).unwrap();
    let held = |client: &Client| {
        let bell = client.bell.as_ref().unwrap();
        let mut byte = [0_u8; 1];
        let peeked = rustix::net::recv(bell, &mut byte, RecvFlags::PEEK | RecvFlags::DONTWAIT);
        peeked.is_ok()
    };
    client.listen();
    assert!(!client.confirmed());
    ring.send(&[1]).unwrap();
    client.listen();
    assert!(client.confirmed() && !held(&client));
    // A wait: the first push rings, the next does not.
    let cancel = |id| Descriptor {
        operation: CANCEL,
        seat: 0,
        id,
        a: 0,
        b: 0,
    };
    assert!(!client.arm(3));
    extension.push(cancel(1)).unwrap();
    assert!(extension.rings());
    ring.send(&[0]).unwrap();
    extension.push(cancel(2)).unwrap();
    assert!(!extension.rings());
    client.disarm();
    assert!(!extension.rings());
    // A confirmed bell is read when it rang, not on the clock's turns.
    client.listen();
    assert!(held(&client));
    client.rung(0);
    assert!(!held(&client));
    // The two descriptors wait: the next wait is not taken.
    assert!(client.arm(4));
    client.disarm();
    // A bell that holds more datagrams than one read takes.
    for _ in 0..BELL_READS + 2 {
        ring.send(&[0]).unwrap();
    }
    client.rung(0);
    assert!(held(&client));
    client.rung(0);
    assert!(!held(&client));
    drop(client);

    let other = Name::new();
    let agent = Arc::new(Region::create(&other.0, 8, SLOT).unwrap());
    let extension = Region::open(&other.0, agent.bytes()).unwrap();
    let mut client = Client::new(Arc::clone(&agent), 0x53, None).unwrap();
    client.listen();
    client.rung(0);
    assert!(!client.confirmed());
    assert!(!client.arm(1));
    extension.push(cancel(1)).unwrap();
    assert!(extension.rings());
    assert!(client.arm(2));
    client.disarm();
}

/// A datagram on the bell that passes descriptors (SCM_RIGHTS) leaves none
/// of them open in the Agent, however many it passes: Darwin installs them
/// in the receiving process whatever its read asks for, and the read closes
/// them. Each datagram here passes copies of one end of a socket pair, and
/// the test closes its own: the other end reads its end of stream only once
/// no copy is left. The datagrams still confirm the bell, and are read when
/// it rang.
#[test]
fn a_bell_closes_the_descriptors_a_datagram_passes() {
    use rustix::net::{SendAncillaryBuffer, SendAncillaryMessage, SendFlags};
    use std::{
        io::{ErrorKind, IoSlice, Read},
        mem::MaybeUninit,
        os::{fd::AsFd, unix::net::UnixStream},
    };
    let name = Name::new();
    let agent = Arc::new(Region::create(&name.0, 8, SLOT).unwrap());
    let (bell, ring) = UnixDatagram::pair().unwrap();
    bell.set_nonblocking(true).unwrap();
    let mut client = Client::new(agent, 0x51, Some(bell.into())).unwrap();
    for count in [1, 3, BELL_RIGHTS] {
        let (mut kept, passed) = UnixStream::pair().unwrap();
        kept.set_nonblocking(true).unwrap();
        let rights = vec![passed.as_fd(); count];
        let mut space = vec![MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(count))];
        let mut control = SendAncillaryBuffer::new(&mut space);
        assert!(control.push(SendAncillaryMessage::ScmRights(&rights)));
        let sent = rustix::net::sendmsg(
            &ring,
            &[IoSlice::new(&[0])],
            &mut control,
            SendFlags::empty(),
        );
        assert_eq!(sent, Ok(1), "{count} descriptors");
        drop(rights);
        drop(passed);
        if client.confirmed() {
            client.rung(0);
        } else {
            client.listen();
            assert!(client.confirmed());
        }
        // The bell's read closed them before it returned. The stream reads
        // its end after a wait only while a child that is mid-spawn holds
        // a copy.
        crate::child_process::await_end(
            &kept,
            &format!("the stream whose other end {count} descriptors passed"),
        );
        let mut byte = [0_u8; 1];
        match kept.read(&mut byte) {
            Ok(read) => assert_eq!(read, 0, "{count} descriptors"),
            Err(error) => {
                assert_ne!(
                    error.kind(),
                    ErrorKind::WouldBlock,
                    "{count} descriptors left open"
                );
                panic!("{error}");
            }
        }
    }
}

/// A batch of entries of mixed lengths: the REQUEST carries the record the
/// seat held, each cell lands in the slot the seat listed for it, `ready`
/// moves entry by entry and never into an entry that has not landed whole,
/// and the closing ACK ends the request.
#[test]
fn a_batch_lands_in_its_slots_entry_by_entry() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    let entries = [
        (7, 0, 1),
        (7, 100_000, 16 * 1024),
        (8, 65_536, 65_536),
        (8, 5, 65_537),
        (9, 1 << 20, 1 << 20),
        (9, 3, 200_000),
    ];
    let request = batch(&entries);
    // Where each entry's cells end.
    let ends = [1, 2, 3, 5, 21, 25];
    let total = cells(&request);
    assert_eq!(total, 25);
    let slots = scattered(total, 64);
    let id = 11;
    folder.open(0, id, &request, &slots);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    assert_eq!(rig.model.control, [(CHANNEL, KIND_REQUEST, id, 0, 0)]);
    assert_eq!(rig.model.asked, [(CHANNEL, id, request)]);
    assert_eq!(folder.extension.serving(0), id);
    assert_eq!((folder.ready(0), folder.done(0)), (0, None));
    assert!(rig.agent.lane.busy());

    for sequence in 0..total {
        let (offset, bytes) = expects(&request, sequence).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, id, sequence, offset, &payload);
        rig.until("a cell to land", |rig| rig.landed == sequence + 1);
        let whole = ends
            .iter()
            .copied()
            .take_while(|&end| end <= sequence + 1)
            .last()
            .unwrap_or(0);
        assert_eq!(folder.ready(0), whole, "after cell {sequence}");
        if sequence + 1 < total {
            assert_eq!((rig.model.acks(id), folder.done(0)), (vec![], None));
        }
    }
    rig.until("the closing ACK", |rig| rig.model.control.len() == 2);
    assert_eq!(rig.model.acks(id), [(total, 0)]);
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.ready(0), total);
    assert_eq!(folder.extension.get(0, Word::Retries), 0);
    folder.holds(id, &request, &slots);
    // No other slot was written.
    for slot in (0..64).filter(|slot| !slots.contains(slot)) {
        assert!(folder.slot(slot).iter().all(|&byte| byte == 0));
    }
    assert!(!rig.agent.lane.busy());
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// A stream read of a full 24 MiB window and one with a short last group:
/// `ready` moves by whole groups as they land, and one closing ACK finishes
/// each read with no mid-read window ACK.
#[test]
fn a_stream_read_takes_its_windows_group_by_group() {
    for (id, total, tail) in [(5, READ_WINDOW, PAYLOAD), (6, 7 * GROUP + 2, 100)] {
        let mut rig = Rig::new();
        let folder = rig.folder(CHANNEL, 512);
        let request = read(3 << 30, (total - 1) * PAYLOAD + tail);
        assert_eq!(cells(&request), total);
        let slots = scattered(total, 512);
        folder.open(1, id, &request, &slots);
        let mut seen = vec![0];
        rig.until("the read's end", |rig| {
            let ready = folder.ready(1);
            // Whole groups, in order, of the cells that landed.
            let whole = if rig.landed == total {
                total
            } else {
                rig.landed / GROUP * GROUP
            };
            assert_eq!(ready, whole);
            if seen.last() != Some(&ready) {
                seen.push(ready);
            }
            // The closing ACK waits for the read's last cell.
            if rig.landed < total {
                assert_eq!(rig.model.acks(id), []);
            }
            folder.done(1).is_some()
        });
        assert!(seen.windows(2).all(|pair| pair[0] < pair[1]));
        assert!(seen.len() >= 4 && seen.last() == Some(&total));
        assert_eq!(rig.model.acks(id), [(total, 0)]);
        assert_eq!(rig.model.requests(), [(CHANNEL, id)]);
        assert_eq!(folder.done(1), Some((0, DONE)));
        folder.holds(id, &request, &slots);
        assert_eq!(folder.extension.serving(0), 0);
        rig.settle();
    }
    // Verify Read::pass() sliding-window arithmetic when a request exceeds
    // READ_WINDOW (384 cells).
    {
        let mut rig = Rig::new();
        let folder = rig.folder(CHANNEL, 64);
        let dummy = read(0, PAYLOAD);
        folder.open(0, 9, &dummy, &[1]);
        let slots = folder.extension.landing(0, &dummy, 1).unwrap();
        let long = read(0, (READ_WINDOW + GROUP + 2) * PAYLOAD);
        let mut state = Read::new(9, long, slots);
        assert_eq!(state.total, READ_WINDOW + GROUP + 2);
        assert_eq!(state.pass(), READ_WINDOW);
        state.base = READ_WINDOW;
        assert_eq!(state.pass(), READ_WINDOW + GROUP + 2);
    }
}

/// A batch with a damaged payload: `ready` stops ahead of the entry, the
/// rest of the pass lands and is not delivered, the ACK names EBADMSG and
/// the entry's first cell, and the pass sent again makes the data right.
#[test]
fn a_bad_payload_in_a_batch_is_asked_for_again_from_its_entry() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    // Entries of 2, 3, 16 and 1 cells: cell 3 is the second entry's.
    let request = batch(&[
        (7, 0, 70_000),
        (7, 1 << 20, 140_000),
        (7, 8 << 20, 1 << 20),
        (9, 0, 9),
    ]);
    let total = cells(&request);
    assert_eq!(total, 22);
    let slots = scattered(total, 64);
    let id = 3;
    let damaged = damage(&rig.wire, id, 3, 1);
    folder.open(0, id, &request, &slots);
    rig.until("the batch's end", |rig| {
        let ready = folder.ready(0);
        if rig.model.acks(id).is_empty() {
            // Not past the entry with the bad payload, whatever landed.
            assert!(ready <= 2, "ready is {ready}");
        } else {
            assert!(ready == 2 || ready == 5 || ready >= 21, "ready is {ready}");
        }
        folder.done(0).is_some()
    });
    assert_eq!(damaged.load(Ordering::Relaxed), 1);
    assert_eq!(rig.model.acks(id), [(2, RETRY), (total, 0)]);
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.ready(0), total);
    assert_eq!(folder.extension.get(0, Word::Retries), 1);
    folder.holds(id, &request, &slots);
    // The first pass landed whole, and the second from the entry on.
    assert_eq!(rig.landed, total + (total - 2));
    rig.settle();
}

/// A stream read with damaged payloads: the retry ACK comes at the window's
/// end and names the first cell of the first bad group, the pass after it
/// runs from that cell, and up to RETRIES consecutive retries succeed.
#[test]
fn a_bad_payload_in_a_read_is_asked_for_again_from_its_group() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 512);
    let total = READ_WINDOW;
    let request = read(1 << 40, total * PAYLOAD);
    let slots = scattered(total, 512);
    let id = 9;
    // Cell 50 is in the second group, damaged RETRIES times in a row.
    let first = Arc::new(AtomicU32::new(0));
    let one = Arc::clone(&first);
    rig.wire.tap(move |_, bytes| {
        if u32_at(bytes, 8) == KIND_DATA
            && u64_at(bytes, 16) == id
            && u64_at(bytes, 24) == 50
            && one.fetch_add(1, Ordering::Relaxed) < RETRIES
        {
            bytes[HEADER + 5] ^= 1;
        }
        Fate::Deliver
    });
    folder.open(0, id, &request, &slots);
    rig.until("the read's end", |_rig| {
        let ready = folder.ready(0);
        // The group with the bad payload is not delivered before a pass
        // without it has landed.
        if first.load(Ordering::Relaxed) <= RETRIES {
            assert!(ready <= GROUP, "ready is {ready}");
        }
        folder.done(0).is_some()
    });
    assert_eq!(
        rig.model.acks(id),
        [(48, RETRY), (48, RETRY), (48, RETRY), (total, 0)]
    );
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.extension.get(0, Word::Retries), RETRIES);
    folder.holds(id, &request, &slots);
    rig.settle();
}

/// More bad passes in a row than the protocol allows end the request with
/// EIO, and then its channel, since the server still holds the request: no
/// further retry ACK is sent, the seat is Done, and the region is faulted,
/// since the passes were the server's. The other folder's read, on the same
/// lane, ends right.
#[test]
fn the_retry_limit_ends_the_request_and_then_its_channel() {
    for stream in [false, true] {
        let mut shared = Shared::new(SERVED);
        let request = if stream {
            read(0, 50 * PAYLOAD)
        } else {
            batch(&[(7, 0, 70_000), (7, 1 << 20, 140_000)])
        };
        let total = cells(&request);
        let slots = scattered(total, 64);
        // The read's second group, or the batch's second entry.
        let (bad, unit) = if stream { (49, 48) } else { (4, 2) };
        let id = 21;
        let damaged = damage(&shared.rig.wire, id, bad, u32::MAX);
        shared.bad.open(0, id, &request, &slots);
        shared.faulted(libc::EIO as u32);
        assert_eq!(shared.bad.done(0), Some((libc::EIO as u32, DONE)));
        assert_eq!(shared.bad.ready(0), unit);
        assert_eq!(shared.bad.extension.get(0, Word::Retries), 3);
        assert_eq!(damaged.load(Ordering::Relaxed), 4);
        shared.ends_well();
        shared.rig.settle();
        // Three retry ACKs, and none after the fourth bad pass.
        assert_eq!(shared.rig.model.acks(id), [(unit, RETRY); 3]);
        assert_eq!(shared.bad.state(), (FAULTED, libc::EIO as u32));
    }
}

/// A read the server refuses ends with the server's errno and Refused, and
/// the seat serves the next request.
#[test]
fn a_refused_read_ends_with_the_servers_errno() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    rig.model.refuse.insert(4, libc::EACCES);
    folder.open(0, 4, &request, &slots);
    rig.until("the refusal", |_| folder.done(0).is_some());
    assert_eq!(
        folder.done(0),
        Some((libc::EACCES as u32, DONE | REFUSED_SEAT))
    );
    assert_eq!((folder.ready(0), rig.model.acks(4)), (0, vec![]));
    assert!(!rig.agent.lane.busy());
    assert_eq!(folder.state(), (ATTACHED, 0));

    folder.open(0, 6, &request, &slots);
    rig.until("the next read", |_| folder.done(0).is_some());
    assert_eq!(folder.extension.serving(0), 6);
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.holds(6, &request, &slots);
    rig.settle();
}

thread_local! {
    /// The uptime the channels a test makes with UPTIMED read, in
    /// nanoseconds: a rig turns its lane on its test's thread, so each test
    /// has a clock of its own, which only the test moves. It starts at
    /// BOOTED, so an OPEN with no stamp times nothing, as in the product.
    static UPTIME: Cell<u64> = const { Cell::new(BOOTED) };
}
fn uptime() -> u64 {
    UPTIME.get()
}
/// The product's timing, on this thread's uptime.
const UPTIMED: Timing = Timing { uptime, ..PRODUCT };
/// An uptime a test starts its clock at: past the second of ring time an
/// OPEN's stamp may show, so a stamp of zero times nothing.
const BOOTED: u64 = 5_000_000_000;

/// An OPEN's push time, which the extension stamps in its `b`, times its
/// wait in the ring, from the push to the channel's pop, and the longest
/// wait. Other tests' OPENs add to the same counts, so the test asserts
/// what this one adds at least.
#[test]
fn an_open_counts_the_time_from_its_push() {
    let mut rig = Rig::new();
    rig.timing = UPTIMED;
    let folder = rig.folder(CHANNEL, 64);
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    let before = profile();
    // The channel pops the OPEN 2 ms after its push.
    let pushed = BOOTED;
    UPTIME.set(pushed + 2_000_000);
    folder.open_stamped(0, 4, &request, &slots, pushed);
    rig.until("the read", |_| folder.done(0).is_some());
    let after = profile();
    assert!(after.opens_other > before.opens_other);
    assert!(after.open_pickup_other_ns >= before.open_pickup_other_ns + 2_000_000);
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.holds(4, &request, &slots);
    rig.settle();
}

/// An OPEN popped in the first turn after a wait its bell ended is rung
/// only when the extension pushed it no later than that wake, and is timed
/// from the wake to its pop; with no wake, or pushed after it, it is not.
#[test]
fn an_open_is_rung_only_when_pushed_before_the_wake() {
    assert_eq!(rang(5, Some(7), 10), Some(3));
    assert_eq!(rang(7, Some(7), 10), Some(3));
    assert_eq!(rang(8, Some(7), 10), None);
    assert_eq!(rang(5, None, 10), None);
}

/// An OPEN that waits in the ring through a wait its bell ended is counted
/// as rung by the feed that pops it, with its wait from its push and its
/// time from the wake. The turn of that feed ends the mark, so an OPEN
/// popped in a later turn with no new wake is counted as other, even one
/// pushed before it. Other tests add to the same counts, as above.
#[test]
fn a_rung_open_counts_from_the_wake_to_its_pop() {
    let mut rig = Rig::new();
    rig.timing = UPTIMED;
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    let before = profile();
    // Pushed, a wake 1 ms later, and the pop 1 ms after that.
    let pushed = BOOTED;
    let woke = pushed + 1_000_000;
    UPTIME.set(woke + 1_000_000);
    folder.open_stamped(0, 4, &request, &slots, pushed);
    rig.agent.lane.rung(CHANNEL, woke);
    rig.until("the read", |_| folder.done(0).is_some());
    let after = profile();
    assert!(after.opens_rung > before.opens_rung);
    assert!(after.open_pickup_rung_ns >= before.open_pickup_rung_ns + 2_000_000);
    assert!(after.open_wake_to_pop_ns >= before.open_wake_to_pop_ns + 1_000_000);
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.holds(4, &request, &slots);
    // Pushed at the wake, but popped by a later feed, 2 ms after it.
    UPTIME.set(woke + 2_000_000);
    folder.open_stamped(0, 6, &request, &slots, woke);
    rig.until("the second read", |_| folder.done(0).is_some());
    let last = profile();
    assert!(last.opens_other > after.opens_other);
    assert!(last.open_pickup_other_ns >= after.open_pickup_other_ns + 2_000_000);
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.holds(6, &request, &slots);
    rig.settle();
}

/// The stamp is the extension's to write: one from the future, or more
/// than a second before the pop, times nothing, and the OPEN is taken as
/// any other.
#[test]
fn an_open_stamp_from_the_future_or_over_a_second_old_is_dropped() {
    let now = 5_000_000_000;
    assert_eq!(pickup(now, now), Some(0));
    assert_eq!(pickup(now - 1_000_000_000, now), Some(1_000_000_000));
    assert_eq!(pickup(now - 1_000_000_001, now), None);
    assert_eq!(pickup(now + 1, now), None);
    assert_eq!(pickup(0, now), None);
    assert_eq!(pickup(u64::MAX, now), None);
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    for (id, stamp) in [(4, u64::MAX), (6, 1)] {
        folder.open_stamped(0, id, &request, &slots, stamp);
        rig.until("the read", |_| folder.done(0).is_some());
        assert_eq!(folder.done(0), Some((0, DONE)));
        folder.holds(id, &request, &slots);
    }
    rig.settle();
}

/// A pass's turnaround runs from the moment its REQUEST, or the ACK that
/// asked for it, is queued to its first DATA cell's landing: a READ whose
/// server waits before the initial pass and before a retry pass counts two
/// passes, each at least that wait. Other tests add to the same counts, as
/// above.
#[test]
fn a_pass_counts_its_turnaround() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 128);
    rig.model.manual = true;
    let total = 2 * GROUP;
    let request = read(0, total * PAYLOAD);
    let slots = scattered(total, 128);
    let id = 9;
    let damaged = damage(&rig.wire, id, 50, 1);
    let before = profile();
    folder.open(1, id, &request, &slots);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    thread::sleep(Duration::from_millis(2));
    Model::pass(&mut rig.server, (CHANNEL, id), &request, 0);
    rig.until("the retry ACK", |rig| !rig.model.acks(id).is_empty());
    thread::sleep(Duration::from_millis(2));
    Model::pass(&mut rig.server, (CHANNEL, id), &request, GROUP);
    rig.until("the read's end", |_| folder.done(1).is_some());
    let after = profile();
    assert_eq!(damaged.load(Ordering::Relaxed), 1);
    assert!(after.passes >= before.passes + 2);
    assert!(after.turnaround_ns >= before.turnaround_ns + 4_000_000);
    assert_eq!(rig.model.acks(id), [(GROUP, RETRY), (total, 0)]);
    assert_eq!(folder.done(1), Some((0, DONE)));
    folder.holds(id, &request, &slots);
    rig.settle();
}

/// Two batches open at once, one on each read seat: one call of `feed`
/// takes both OPENs, the REQUESTs leave in the order of their IDs, the cells
/// of each land in its own slots, a retry of the first does not disturb the
/// second, and a seat serves another batch beside the one still open.
#[test]
fn a_batch_runs_beside_a_batch() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 128);
    let first = batch(&[(7, 0, 300_000), (7, 1 << 30, 1 << 20)]);
    let second = batch(&[(8, 4096, 4096), (8, 1 << 20, 65_536), (8, 9, 131_073)]);
    let third = batch(&[(9, 77, 500_000)]);
    let all = scattered(64, 128);
    let (one, rest) = all.split_at(cells(&first) as usize);
    let (two, rest) = rest.split_at(cells(&second) as usize);
    let three = &rest[..cells(&third) as usize];
    damage(&rig.wire, 31, 7, 1);
    folder.open(0, 31, &first, one);
    folder.open(1, 32, &second, two);
    rig.until("the second batch's end", |_| folder.done(1).is_some());
    // The third goes beside whichever is open.
    folder.open(1, 40, &third, three);
    rig.until("every batch's end", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    assert_eq!(folder.extension.serving(1), 40);
    assert_eq!(
        (folder.done(0), folder.done(1)),
        (Some((0, DONE)), Some((0, DONE)))
    );
    assert_eq!(
        rig.model.requests(),
        [(CHANNEL, 31), (CHANNEL, 32), (CHANNEL, 40)]
    );
    // Cell 7 of the first batch is its second entry's, which starts at 5.
    assert_eq!(rig.model.acks(31), [(5, RETRY), (21, 0)]);
    assert_eq!(rig.model.acks(32), [(5, 0)]);
    assert_eq!(rig.model.acks(40), [(8, 0)]);
    folder.holds(31, &first, one);
    folder.holds(40, &third, three);
    // The second batch's slots still hold its cells: the third had its own.
    folder.holds(32, &second, two);
    // Both OPENs waited in the ring: the first call took them both.
    let call = folder.calls()[0];
    assert_eq!((call.popped, call.last), (2, 32));
    rig.settle();
}

/// The descriptors the extension pushed during one wait are taken in one
/// call of `feed`, in the ring's order, with the control cells that are due
/// queued after each: the REQUESTs leave in the turn that takes them, in
/// the order of their IDs, whichever seats they name.
#[test]
fn descriptors_taken_in_one_feed_send_their_requests_in_id_order() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    let first = batch(&[(7, 0, 1 << 20)]);
    let second = batch(&[(8, 0, 70_000)]);
    let all = scattered(18, 64);
    let (one, two) = all.split_at(16);
    folder.open(1, 12, &first, one);
    folder.open(0, 13, &second, two);
    rig.step();
    let call = folder.calls()[0];
    assert_eq!((call.popped, call.last), (2, 13));
    assert_eq!(rig.model.requests(), [(CHANNEL, 12), (CHANNEL, 13)]);
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    for sequence in 0..16 {
        deliver(&mut rig, CHANNEL, 12, &first, sequence);
    }
    for sequence in 0..2 {
        deliver(&mut rig, CHANNEL, 13, &second, sequence);
    }
    rig.until("both batches' ends", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    assert_eq!(
        (folder.done(0), folder.done(1)),
        (Some((0, DONE)), Some((0, DONE)))
    );
    folder.holds(12, &first, one);
    folder.holds(13, &second, two);
    rig.settle();
}

/// An OPEN and its CANCEL, pushed during one wait, are taken in one call:
/// the seat ends at once with ECANCELED, and the REQUEST leaves ahead of
/// the CANCEL, so the server never has a CANCEL for a request it does not
/// know. The server's FINAL ends the remembering.
#[test]
fn an_open_and_its_cancel_taken_together_send_the_request_first() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    folder.open(0, 21, &request, &slots);
    folder.push(CANCEL, 0, 21, 0, 0).unwrap();
    rig.step();
    assert_eq!(folder.calls()[0].popped, 2);
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    assert_eq!(
        rig.model.control,
        [
            (CHANNEL, KIND_REQUEST, 21, 0, 0),
            (CHANNEL, KIND_CANCEL, 21, 0, 0)
        ]
    );
    assert!(rig.agent.lane.busy());
    last(&mut rig.server, CHANNEL, 21, libc::ECANCELED, false, None);
    let landed = rig.landed + 1;
    rig.until("the FINAL", |rig| rig.landed == landed);
    assert!(!rig.agent.lane.busy());
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// One call of `feed` takes POPS descriptors at most, and a later call
/// takes the rest: an OPEN, then POPS CANCELs that come too late, for a
/// seat that serves no request, which change nothing and send nothing.
#[test]
fn a_feed_takes_at_most_pops_descriptors() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    folder.open(0, 5, &request, &slots);
    for _ in 0..POPS {
        folder.push(CANCEL, 1, 5, 0, 0).unwrap();
    }
    rig.until("the read", |_| folder.done(0).is_some());
    let popped: Vec<u32> = folder.calls().iter().map(|call| call.popped).collect();
    assert_eq!(popped[0], POPS as u32);
    assert!(popped.iter().all(|&count| count <= POPS as u32));
    assert_eq!(popped.iter().sum::<u32>(), POPS as u32 + 1);
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(rig.model.cancels(), []);
    assert_eq!(folder.state(), (ATTACHED, 0));
    folder.holds(5, &request, &slots);
    rig.settle();
}

/// A REQUEST that finds no free slot stops the taking: the descriptor
/// behind it keeps its place in the ring, and the link polls. Once a SEND
/// gives its slot back the REQUEST leaves, and then the rest is taken, in
/// the ring's order. Here the one slot beside the receives carries the
/// first REQUEST, held on the wire.
#[test]
fn a_request_that_finds_no_slot_stops_the_taking_and_keeps_its_place() {
    let mut rig = Rig::over(RECEIVES as u16 + 1, SERVED);
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    rig.wire
        .tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    let first = batch(&[(7, 0, 70_000)]);
    let second = batch(&[(8, 0, 70_000)]);
    folder.open(0, 12, &first, &[1, 2]);
    folder.open(1, 13, &second, &[3, 4]);
    folder.push(CANCEL, 0, 12, 0, 0).unwrap();
    let waiting = |folder: &Folder| {
        let head = folder.word(offset_of!(TLRegionHead, head));
        let tail = folder.word(TAIL).load(Ordering::Relaxed);
        tail.wrapping_sub(head.load(Ordering::Relaxed))
    };
    for _ in 0..3 {
        rig.step();
    }
    let popped: u32 = folder.calls().iter().map(|call| call.popped).sum();
    assert_eq!((popped, waiting(&folder)), (2, 1));
    assert_eq!(rig.agent.lane.in_flight(), 1);
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
    assert_eq!(folder.done(0), None);
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();
    rig.until("the CANCEL", |rig| !rig.model.cancels().is_empty());
    let sent: Vec<(u32, u64)> = rig
        .model
        .control
        .iter()
        .map(|cell| (cell.1, cell.2))
        .collect();
    assert_eq!(
        sent,
        [(KIND_REQUEST, 12), (KIND_REQUEST, 13), (KIND_CANCEL, 12)]
    );
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    // The server ends the request given up, and sends the other.
    last(&mut rig.server, CHANNEL, 12, libc::ECANCELED, false, None);
    let landed = rig.landed + 1;
    rig.until("the FINAL", |rig| rig.landed == landed);
    for sequence in 0..2 {
        deliver(&mut rig, CHANNEL, 13, &second, sequence);
    }
    rig.until("the batch's end", |_| folder.done(1).is_some());
    assert_eq!(folder.done(1), Some((0, DONE)));
    folder.holds(13, &second, &[3, 4]);
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// A turn takes the ring before it lands the cells a nap left: with nine
/// cells of a batch waiting in the Agent's completion queue, an OPEN the
/// extension pushed meanwhile is taken by the turn's first call of `feed`,
/// before any of the nine landed, and the call after the landing finds
/// them. Both REQUESTs leave in the order of their IDs.
#[test]
fn a_rung_channel_is_fed_before_its_link_lands_a_backlog() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    let first = batch(&[(7, 0, 1 << 20)]);
    let second = batch(&[(8, 0, 70_000)]);
    let all = scattered(18, 64);
    let (one, two) = all.split_at(16);
    folder.open(0, 12, &first, one);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    for sequence in 0..9 {
        let (offset, bytes) = expects(&first, sequence).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, 12, sequence, offset, &payload);
    }
    let arrived = rig.server.turn();
    rig.model.serve(&mut rig.server, &arrived);
    folder.open(1, 13, &second, two);
    let at = folder.calls().len();
    rig.step();
    assert_eq!(rig.landed, 9);
    let calls = folder.calls();
    let early = calls[at];
    assert_eq!((early.last, early.popped, early.landed), (13, 1, 0));
    assert_eq!(calls.last().map(|call| call.landed), Some(9));
    assert_eq!(rig.model.requests(), [(CHANNEL, 12), (CHANNEL, 13)]);
    for sequence in 9..16 {
        deliver(&mut rig, CHANNEL, 12, &first, sequence);
    }
    for sequence in 0..2 {
        deliver(&mut rig, CHANNEL, 13, &second, sequence);
    }
    rig.until("both batches' ends", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    folder.holds(12, &first, one);
    folder.holds(13, &second, two);
    rig.settle();
}

/// While a channel remembers CANCELLING requests a CANCEL more closes it,
/// unless the FINAL that frees a place lands first, so the turn's first
/// step leaves that channel's ring to the feed after the landing. Here the
/// server's refusal of a request given up waits in the Agent's completion
/// queue as the extension gives up one more, and a second folder's OPEN
/// makes the first step run: the first folder stays attached, its seat
/// ends with ECANCELED, and the second folder's read ends right.
#[test]
fn a_cancel_past_the_bound_waits_for_the_turns_landing() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let other = rig.folder(OTHER, 64);
    let request = batch(&[(7, 0, PAYLOAD as u32)]);
    let first = 100;
    for id in first..first + CANCELLING as u64 {
        rig.model.mute.insert(id);
        folder.open(0, id, &request, &[1]);
        folder.push(CANCEL, 0, id, 0, 0).unwrap();
        rig.until("the seat's end", |_| folder.done(0).is_some());
        assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    }
    rig.until("every CANCEL", |rig| {
        rig.model.cancels().len() == CANCELLING
    });
    rig.model.mute.insert(200);
    folder.open(0, 200, &request, &[1]);
    rig.until("the REQUEST", |rig| {
        rig.model.requests().contains(&(CHANNEL, 200))
    });
    last(&mut rig.server, CHANNEL, first, libc::EACCES, true, None);
    let arrived = rig.server.turn();
    rig.model.serve(&mut rig.server, &arrived);
    folder.push(CANCEL, 0, 200, 0, 0).unwrap();
    let wanted = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    other.open(0, 7, &wanted, &slots);
    let (mine, theirs) = (folder.calls().len(), other.calls().len());
    rig.step();
    // The second folder was fed twice in the turn, and took its OPEN first;
    // the first folder only once, after the landing.
    let fed: Vec<u32> = other.calls()[theirs..]
        .iter()
        .map(|call| call.popped)
        .collect();
    assert_eq!(fed, [1, 0]);
    let fed: Vec<u32> = folder.calls()[mine..]
        .iter()
        .map(|call| call.popped)
        .collect();
    assert_eq!(fed, [1]);
    assert_eq!(folder.state(), (ATTACHED, 0));
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    rig.until("the second folder's read", |_| other.done(0).is_some());
    assert_eq!(other.done(0), Some((0, DONE)));
    other.holds(7, &wanted, &slots);
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// A wake the bell ended marks the channel's calls of `feed` in the first
/// turn after it, and none after: with the ring empty, the turn's one call;
/// with two OPENs pushed during the wait, one of which rang, the turn's
/// first step, which takes them both, and its round. Both were pushed
/// before the wake, so both count as rung. Other tests add to the same
/// counts, so the test asserts what this one adds at least.
#[test]
fn a_wake_marks_the_first_feed_after_it() {
    let mut rig = Rig::new();
    rig.timing = UPTIMED;
    let (folder, bell) = rig.confirmed(CHANNEL, 64);
    // The pushes, the wakes and the pops all read one moment.
    UPTIME.set(BOOTED);
    assert!(!rig.agent.lane.arm(1));
    rig.agent.lane.disarm();
    let woke = uptime();
    rig.agent.lane.rung(CHANNEL, woke);
    let at = folder.calls().len();
    rig.step();
    rig.step();
    let marks: Vec<(Option<u64>, u32)> = folder.calls()[at..]
        .iter()
        .map(|call| (call.woke, call.popped))
        .collect();
    assert_eq!(marks, [(Some(woke), 0), (None, 0)]);

    let first = batch(&[(7, 0, 70_000)]);
    let second = batch(&[(8, 0, 70_000)]);
    let before = profile();
    assert!(!rig.agent.lane.arm(2));
    folder.open_stamped(1, 12, &first, &[1, 2], uptime());
    assert!(folder.extension.rings());
    bell.send(&[0]).unwrap();
    folder.open_stamped(0, 13, &second, &[3, 4], uptime());
    assert!(!folder.extension.rings());
    rig.agent.lane.disarm();
    let woke = uptime();
    rig.agent.lane.rung(CHANNEL, woke);
    let at = folder.calls().len();
    rig.step();
    // The turn's first step and its round.
    let calls = folder.calls();
    assert_eq!(calls.len() - at, 2);
    assert_eq!((calls[at].woke, calls[at].popped), (Some(woke), 2));
    assert_eq!((calls[at + 1].woke, calls[at + 1].popped), (Some(woke), 0));
    assert!(profile().opens_rung >= before.opens_rung + 2);
    rig.until("both batches' ends", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    assert_eq!(
        (folder.done(0), folder.done(1)),
        (Some((0, DONE)), Some((0, DONE)))
    );
    folder.holds(12, &first, &[1, 2]);
    folder.holds(13, &second, &[3, 4]);
    rig.settle();
}

/// The turn's first step may stop at a REQUEST that finds no pool slot,
/// when the slot comes back only with the turn's poll: here the one slot
/// beside the receives carries another folder's REQUEST, whose SEND
/// completed and is not yet polled. Of two OPENs pushed during the wait,
/// that step takes one and the round after the landing the other, and the
/// round keeps the wake's mark: both count as rung, each timed from the
/// wake, and the next turn has no mark. The wake is set well in the past,
/// so the time from it of two OPENs passes what other tests add.
#[test]
fn a_wake_marks_every_feed_of_its_turn_when_the_first_finds_no_slot() {
    const AGO: u64 = 100_000_000;
    let mut rig = Rig::over(RECEIVES as u16 + 1, SERVED);
    rig.timing = UPTIMED;
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    let other = rig.folder(OTHER, 64);
    let wanted = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    rig.model.mute.insert(7);
    rig.wire
        .tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    other.open(0, 7, &wanted, &slots);
    rig.until("the other folder's REQUEST", |rig| {
        rig.wire.posted(0).0 == 1
    });
    UPTIME.set(BOOTED + AGO);
    let woke = uptime() - AGO;
    let first = batch(&[(7, 0, 70_000)]);
    let second = batch(&[(8, 0, 70_000)]);
    folder.open_stamped(1, 12, &first, &[1, 2], woke);
    folder.open_stamped(0, 13, &second, &[3, 4], woke);
    // The REQUEST's SEND completes during the wait.
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();
    assert_eq!(rig.wire.posted(0).0, 0);
    assert_eq!(rig.agent.free(), 0, "a SEND that completed, not yet polled");
    let before = profile();
    rig.agent.lane.rung(CHANNEL, woke);
    let at = folder.calls().len();
    rig.step();
    let calls = folder.calls();
    let turn: Vec<(Option<u64>, u32)> = calls[at..]
        .iter()
        .map(|call| (call.woke, call.popped))
        .collect();
    assert_eq!(turn[0], (Some(woke), 1), "the first step: {turn:?}");
    assert!(turn.iter().all(|&(mark, _)| mark == Some(woke)), "{turn:?}");
    assert_eq!(turn.iter().map(|&(_, popped)| popped).sum::<u32>(), 2);
    let after = profile();
    assert!(after.opens_rung >= before.opens_rung + 2);
    assert!(after.open_wake_to_pop_ns >= before.open_wake_to_pop_ns + 2 * AGO);
    let at = calls.len();
    rig.step();
    assert!(folder.calls()[at..].iter().all(|call| call.woke.is_none()));
    // The server sends the muted read's pass after all.
    rig.model.reads.insert((OTHER, 7), wanted);
    Model::pass(&mut rig.server, (OTHER, 7), &wanted, 0);
    rig.until("the three reads' ends", |_| {
        other.done(0).is_some() && folder.done(0).is_some() && folder.done(1).is_some()
    });
    assert_eq!(other.done(0), Some((0, DONE)));
    assert_eq!(
        (folder.done(0), folder.done(1)),
        (Some((0, DONE)), Some((0, DONE)))
    );
    other.holds(7, &wanted, &slots);
    folder.holds(12, &first, &[1, 2]);
    folder.holds(13, &second, &[3, 4]);
    rig.settle();
}

/// The extension's side of a write: the cells it prepares in its slab and
/// feeds, as the seat's words let it.
struct Writer<'a> {
    folder: &'a Folder,
    id: u64,
    request: cell::Request,
    table: Vec<u8>,
    /// Where the write's data starts in the made-up file.
    base: u64,
    total: u64,
    /// The cell it feeds next, and the pass it has seen.
    next: u64,
    pass: u64,
    /// The slots it prepares cells in, in a ring: more than a feed lists.
    ring: u64,
    /// The cells it prepared whose FEED the ring had no room for: from
    /// this cell to `next`.
    held: u64,
    /// The most cells it ever fed: one past the highest sequence. It is
    /// stored before the FEED is pushed.
    most: Arc<AtomicU64>,
}
impl<'a> Writer<'a> {
    /// Opens write `id` of `length` bytes under a table of `count` ranges.
    fn open(folder: &'a Folder, id: u64, count: u32, length: u64) -> Self {
        let request = write(count, length);
        folder.open(WRITE_SEAT, id, &request, &[]);
        Self {
            folder,
            id,
            request,
            table: file(id, count as usize * 16),
            base: id << 32,
            total: cells(&request),
            next: 0,
            pass: 0,
            ring: u64::from(folder.slots.min(160)),
            held: 0,
            most: Arc::default(),
        }
    }
    /// Prepares cell `sequence` in its slot and lists it in the feed.
    fn prepare(&self, sequence: u64) {
        let slot = (sequence % self.ring) as u16;
        self.folder.put(slot, HEADER, &self.payload(sequence));
        self.folder.extension.put_feed(WRITE_SEAT, sequence, slot);
    }
    /// The payload of cell `sequence`.
    fn payload(&self, sequence: u64) -> Vec<u8> {
        if sequence == 0 {
            return self.table.clone();
        }
        let (offset, bytes) =
            cell::write_cell(self.request.count as usize, self.request.length, sequence).unwrap();
        file(self.base + offset, bytes as usize)
    }
    /// Prepares the next `count` cells and feeds them as one run.
    fn feed(&mut self, count: u64) {
        for sequence in self.next..self.next + count {
            self.prepare(sequence);
        }
        self.most.fetch_max(self.next + count, Ordering::SeqCst);
        self.folder
            .push(FEED, WRITE_SEAT as u32, self.id, self.next, count)
            .unwrap();
        self.next += count;
        self.held = self.next;
    }
    /// Follows a rewind: the cells go on from the one the seat names.
    fn follow(&mut self) {
        let pass = self.folder.get(Word::Pass);
        if pass != self.pass {
            self.pass = pass;
            self.next = self.folder.get(Word::Rewind);
            self.held = self.next;
        }
    }
    /// What the extension's port does between two looks at the seat: it
    /// follows a rewind, then feeds every cell the cells taken allow, each
    /// as a run of its own while the ring has room. The cells the ring had
    /// no room for go as one run once it has: how many such runs it fed.
    fn drip(&mut self) -> u64 {
        self.follow();
        let taken = self.folder.get(Word::Taken);
        let end = (taken + SEAT_FEED as u64).min(self.total);
        let mut joined = 0;
        while self.held < end {
            // The cells prepared and not fed, and one more.
            if self.next < end {
                self.prepare(self.next);
                self.next += 1;
            }
            self.most.fetch_max(self.next, Ordering::SeqCst);
            let (first, count) = (self.held, self.next - self.held);
            match self
                .folder
                .push(FEED, WRITE_SEAT as u32, self.id, first, count)
            {
                Ok(()) => {
                    joined += u64::from(count > 1);
                    self.held = self.next;
                }
                Err(code) => {
                    assert_eq!(code, libc::EAGAIN);
                    if self.next == end {
                        break;
                    }
                }
            }
        }
        joined
    }
    /// What an extension does between two looks at the seat: it follows a
    /// rewind, then feeds a run of at most `run` cells, as far as the cells
    /// taken allow.
    fn step(&mut self, run: u64) {
        self.follow();
        let taken = self.folder.get(Word::Taken);
        let room = (taken + SEAT_FEED as u64)
            .min(self.total)
            .saturating_sub(self.next);
        if room.min(run) != 0 {
            self.feed(room.min(run));
        }
    }
    /// Asserts that the server took exactly the write's cells.
    fn landed(&self, written: &Written) {
        assert_eq!(written.cells.len() as u64, self.total);
        for (&sequence, payload) in &written.cells {
            assert!(
                *payload == self.payload(sequence),
                "cell {sequence} is not the write's"
            );
        }
    }
}

/// A write of several windows, fed in runs of many lengths: `taken` follows
/// the cells fed and stops at each window's end until the server's ACK, a
/// call copies at most TAKE cells, the server takes the write's bytes in
/// order, and the FINAL's response record is published.
#[test]
fn a_write_goes_out_in_windows_as_it_is_fed() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    let data = 2 * WRITE_WINDOW + 20;
    let id = 17;
    let event = || folder.extension.event(WRITE_SEAT);
    let first = event();
    let mut writer = Writer::open(&folder, id, 3, (data - 1) * PAYLOAD + 777);
    assert_eq!(writer.total, data + 1);
    let runs = [1, 7, 40, 128, 3, 64, 12, 5];
    let mut turn = 0;
    let mut most = 0;
    let mut told = first;
    rig.until("the write's end", |rig| {
        let taken = folder.get(Word::Taken);
        assert!(taken >= most && taken <= writer.next);
        // The seat's waiter is told whenever `taken` moves.
        assert!(taken == most || event() != told);
        told = event();
        most = taken;
        // No cell of a window leaves before the ACK of the window before.
        let windows = rig.model.answered.len() as u64 + 1;
        assert!(taken <= 1 + windows * WRITE_WINDOW);
        writer.step(runs[turn % runs.len()]);
        turn += 1;
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    assert_eq!(
        folder.extension.response(WRITE_SEAT),
        response(id, 0, 7, writer.request.length)
    );
    assert_eq!(folder.get(Word::Taken), writer.total);
    assert_eq!((folder.get(Word::Pass), folder.get(Word::Retries)), (0, 0));
    // The Agent sent the REQUEST and no other control cell.
    assert_eq!(rig.model.control, [(CHANNEL, KIND_REQUEST, id, 0, 0)]);
    assert_eq!(
        rig.model.answered,
        [(id, 1 + WRITE_WINDOW, 0), (id, 1 + 2 * WRITE_WINDOW, 0)]
    );
    assert_eq!(rig.model.asked, [(CHANNEL, id, writer.request)]);
    writer.landed(&rig.model.written[&(CHANNEL, id)]);
    // Every call copied at most TAKE cells, and some copied that many.
    let copied: Vec<u64> = folder.calls().iter().map(|call| call.copied).collect();
    assert_eq!(copied.iter().copied().max(), Some(TAKE as u64));
    assert_eq!(copied.iter().sum::<u64>(), writer.total);
    // The seat was signalled once for each call that moved `taken`, and
    // once for its end (none for `begin`).
    let moved = copied.iter().filter(|&&cells| cells != 0).count() as u32;
    assert_eq!(event().wrapping_sub(first), 1 + moved);
    assert!(!rig.agent.lane.busy());
    rig.settle();
}

/// A write whose table is a whole cell, under an ID for which the rule
/// draws no check of the table's cell: the table is checked all the same.
#[test]
fn a_writes_table_is_always_checked() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let count = protocol::TLShareMaximumWriteExtents as u32;
    let id = (1..)
        .find(|&id| !frame::required(id, 0, PAYLOAD as u32))
        .unwrap();
    let mut writer = Writer::open(&folder, id, count, 3 * PAYLOAD);
    assert_eq!(writer.table.len() as u64, PAYLOAD);
    rig.until("the write's end", |_| {
        writer.step(2);
        folder.done(WRITE_SEAT).is_some()
    });
    // The model asserts the flag on every table it takes.
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    writer.landed(&rig.model.written[&(CHANNEL, id)]);
    rig.settle();
}

/// The server finds a window of a write bad: the Agent publishes the cell
/// to go on from, in `rewind` and `taken`, and counts the pass. The runs
/// the extension fed before it saw that are skipped, the write goes on from
/// the cell named, and the server takes every cell in order.
#[test]
fn a_write_the_server_rewinds_goes_on_from_the_cell_named() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    let id = 23;
    let first = 1 + WRITE_WINDOW;
    let mut writer = Writer::open(&folder, id, 2, (WRITE_WINDOW + 30) * PAYLOAD);
    assert_eq!(writer.total, first + 30);
    // The first window is asked for again from cell 100, then from 150.
    rig.model.again = vec![(id, first, 100), (id, first, 150)];
    // The extension feeds up to cell 215, past the window, and then looks
    // away.
    rig.until("the first rewind", |_| {
        if folder.get(Word::Pass) != 0 {
            return true;
        }
        let run = 215 - writer.next;
        let taken = folder.get(Word::Taken);
        let room = taken + SEAT_FEED as u64 - writer.next;
        if run.min(room) != 0 {
            writer.feed(run.min(room).min(50));
        }
        false
    });
    assert_eq!((writer.next, folder.done(WRITE_SEAT)), (215, None));
    assert_eq!(
        (
            folder.get(Word::Pass),
            folder.get(Word::Rewind),
            folder.get(Word::Taken),
            folder.get(Word::Retries)
        ),
        (1, 100, 100, 1)
    );
    // Runs it had prepared go out before it looks: the Agent drops every
    // run that starts past the cell named, whatever it says.
    writer.feed(8);
    folder.push(FEED, WRITE_SEAT as u32, id, 180, 5).unwrap();
    folder.push(FEED, WRITE_SEAT as u32, id, 101, 0).unwrap();
    folder
        .push(FEED, WRITE_SEAT as u32, id, u64::MAX, u64::MAX)
        .unwrap();
    for _ in 0..8 {
        rig.step();
    }
    assert_eq!(
        (folder.get(Word::Taken), folder.state()),
        (100, (ATTACHED, 0))
    );
    let before = rig.model.data.len();
    // It then follows the rewinds as it finds them.
    rig.until("the write's end", |_| {
        writer.step(50);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    assert_eq!(
        (
            folder.get(Word::Pass),
            folder.get(Word::Rewind),
            folder.get(Word::Retries)
        ),
        (2, 150, 2)
    );
    // The server took the window again from cell 100, and again from 150.
    let again: Vec<u64> = rig.model.data[before..].iter().map(|cell| cell.2).collect();
    let expected: Vec<u64> = (100..first).chain(150..writer.total).collect();
    assert_eq!(again, expected);
    writer.landed(&rig.model.written[&(CHANNEL, id)]);
    assert_eq!(
        folder.extension.response(WRITE_SEAT),
        response(id, 0, 7, writer.request.length)
    );
    rig.settle();
}

/// A write that ends before its last cell, by a refusal or by a file error:
/// the seat is Done with the FINAL's status and what it carried, the runs
/// the extension still feeds are not a fault, the cells that waited are
/// dropped, and the seat serves the next write.
#[test]
fn a_write_that_ends_early_leaves_the_channel_as_it_was() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    // Refused: the FINAL answers the REQUEST.
    rig.model.refuse.insert(50, libc::EACCES);
    let mut writer = Writer::open(&folder, 50, 1, 60 * PAYLOAD);
    writer.feed(30);
    rig.until("the refusal", |_| folder.done(WRITE_SEAT).is_some());
    assert_eq!(
        folder.done(WRITE_SEAT),
        Some((libc::EACCES as u32, DONE | REFUSED_SEAT))
    );
    // The extension had not looked yet.
    writer.feed(20);
    for _ in 0..4 {
        rig.step();
    }
    assert_eq!(folder.state(), (ATTACHED, 0));
    assert!(!rig.agent.lane.busy());

    // A file error after 40 cells, with the bytes written so far. The
    // wire holds the write's cells from cell 44 on, so the FINAL lands
    // while cells of the write are in flight and others wait.
    rig.model.early = Some((51, 40, libc::ENOSPC, 39 * PAYLOAD));
    rig.wire.tap(|end, bytes| {
        let held = end == 0
            && u32_at(bytes, 8) == KIND_DATA
            && u64_at(bytes, 16) == 51
            && u64_at(bytes, 24) >= 44;
        if held { Fate::Hold } else { Fate::Deliver }
    });
    let mut writer = Writer::open(&folder, 51, 1, 300 * PAYLOAD);
    rig.until("the file error", |_| {
        writer.step(128);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(
        folder.done(WRITE_SEAT),
        Some((libc::ENOSPC as u32, DONE | RESPONDED))
    );
    assert_eq!(
        folder.extension.response(WRITE_SEAT),
        response(51, libc::ENOSPC, 7, 39 * PAYLOAD)
    );
    let taken = folder.get(Word::Taken);
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();

    // The next request leaves at once, after no DATA of the write before:
    // the cells of it that waited were dropped. A run of the write before
    // is dropped too.
    let mut writer = Writer::open(&folder, 52, 1, 5 * PAYLOAD);
    folder.push(FEED, WRITE_SEAT as u32, 51, 40, 3).unwrap();
    rig.until("the next REQUEST", |rig| {
        rig.model.requests().contains(&(CHANNEL, 52))
    });
    let mark = rig.model.data.len();
    rig.until("the next write", |_| {
        writer.step(128);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    writer.landed(&rig.model.written[&(CHANNEL, 52)]);
    assert!(rig.model.data[mark..].iter().all(|cell| cell.1 == 52));
    let landed = rig.model.data.iter().filter(|cell| cell.1 == 51).count() as u64;
    assert!(landed < taken, "{landed} cells landed of {taken} taken");
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// A write fed as the extension's port feeds one: a run for each cell while
/// the ring has room, and the cells that waited for room as one run. The
/// server rewinds it once, with one-cell runs of the pass before still in
/// the ring, which are dropped.
#[test]
fn a_write_fed_cell_by_cell_goes_out_whole() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    let id = 29;
    let mut writer = Writer::open(&folder, id, 1, 299 * PAYLOAD + 1);
    rig.model.again = vec![(id, 1 + WRITE_WINDOW, 120)];
    let mut joined = 0;
    rig.until("the write's end", |_| {
        joined += writer.drip();
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    assert_eq!((folder.get(Word::Pass), folder.get(Word::Rewind)), (1, 120));
    assert_eq!(folder.state(), (ATTACHED, 0));
    writer.landed(&rig.model.written[&(CHANNEL, id)]);
    // The ring filled, so some runs were of several cells.
    assert!(joined != 0);
    // The server took every cell once, and those from the rewind twice.
    let order: Vec<u64> = rig.model.data.iter().map(|cell| cell.2).collect();
    let expected: Vec<u64> = (0..=WRITE_WINDOW).chain(120..writer.total).collect();
    assert_eq!(order, expected);
    rig.settle();
}

/// A write lane's channel (`Client::writing`) serves a write as a folder's
/// channel does, and opens no read: a READ's or a BATCH's OPEN fails its
/// region with EPROTO and closes the channel alone, as any descriptor that
/// breaks the seat's rules does, and no REQUEST of it leaves. The channel
/// hands the extension no cell, so its link adds no extent for it.
#[test]
fn a_write_lanes_channel_writes_and_opens_no_read() {
    let small = batch(&[(7, 0, 5000)]);
    for (what, request) in [("a READ", read(0, 3 * PAYLOAD)), ("a BATCH", small)] {
        let mut rig = Rig::new();
        let folder = rig.writer(CHANNEL, 256);
        let id = 29;
        let mut writer = Writer::open(&folder, id, 1, 20 * PAYLOAD + 1);
        rig.until("the write's end", |_| {
            writer.drip();
            folder.done(WRITE_SEAT).is_some()
        });
        assert_eq!(
            folder.done(WRITE_SEAT),
            Some((0, DONE | RESPONDED)),
            "{what}"
        );
        assert_eq!(folder.state(), (ATTACHED, 0), "{what}");
        writer.landed(&rig.model.written[&(CHANNEL, id)]);
        let sent = rig.model.requests();

        let slots: Vec<u16> = (0..cells(&request) as u16).collect();
        folder.open(0, id + 1, &request, &slots);
        rig.until("the channel's end", |_| folder.state().0 != ATTACHED);
        assert_eq!(folder.state(), (FAILED, EPROTO), "{what}");
        assert_eq!(rig.agent.lane.open(), 0, "{what}");
        assert_eq!(rig.agent.lane.retired(), None, "{what}");
        rig.settle();
        assert_eq!(rig.model.requests(), sent, "{what}");
    }
}

/// After a rewind a run that starts before the cell the server named is no
/// run of the pass before: it closes the channel, alone.
#[test]
fn a_run_before_the_cell_a_rewind_names_closes_the_channel() {
    let mut shared = Shared::new(SERVED);
    let id = 90;
    shared.rig.model.again = vec![(id, 1 + WRITE_WINDOW, 100)];
    let mut writer = Writer::open(&shared.bad, id, 1, 300 * PAYLOAD);
    shared.rig.until("the rewind", |_| {
        if shared.bad.get(Word::Pass) != 0 {
            return true;
        }
        writer.step(128);
        false
    });
    assert_eq!(shared.bad.state(), (ATTACHED, 0));
    shared.bad.push(FEED, WRITE_SEAT as u32, id, 99, 1).unwrap();
    shared.closed();
    assert_eq!(shared.bad.get(Word::Taken), 100);
    shared.ends_well();
    shared.rig.settle();
}

/// An extension that loads a seat's words at any moment never reads what
/// no request reaches. Of a read: `ready` only grows, in whole groups, to
/// the read's cells at most, and Done with status 0 comes with all of them.
/// Of a write: `taken` is never past the cells fed, a rewind names a cell
/// that was fed and is not past `taken`, `pass` only grows, and Done with
/// status 0 comes with every cell taken. Both are asked again, so the
/// words move both ways while the reader looks.
#[test]
fn a_seat_never_shows_what_no_request_reaches() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 512);
    let extension = &folder.extension;
    let (stop, stopped) = (AtomicBool::new(false), AtomicBool::new(false));

    let total = 7 * GROUP + 2;
    let request = read(1 << 40, total * PAYLOAD);
    let slots = scattered(total, 512);
    let (first, second) = (Arc::new(AtomicU32::new(0)), Arc::new(AtomicU32::new(0)));
    let (one, two) = (Arc::clone(&first), Arc::clone(&second));
    rig.wire.tap(move |_, bytes| {
        if u32_at(bytes, 8) == KIND_DATA && u64_at(bytes, 16) == 5 {
            let damage = match u64_at(bytes, 24) {
                50 => one.fetch_add(1, Ordering::Relaxed) < 2,
                290 => one.load(Ordering::Relaxed) >= 3 && two.fetch_add(1, Ordering::Relaxed) < 1,
                _ => false,
            };
            if damage {
                bytes[HEADER] ^= 4;
            }
        }
        Fate::Deliver
    });
    let samples = thread::scope(|scope| {
        let _stop = Stop(&stop);
        let reader = scope.spawn(|| {
            let (mut most, mut samples) = (0, 0_u64);
            let start = Instant::now();
            while !stop.load(Ordering::Relaxed) {
                assert!(
                    start.elapsed() < LONG,
                    "the read did not end within {LONG:?}"
                );
                if extension.serving(0) != 5 {
                    std::hint::spin_loop();
                    continue;
                }
                let flags = extension.flags(0);
                let status = extension.status(0);
                let ready = u64::from(extension.get(0, Word::Ready));
                assert!(ready <= total, "ready is {ready}");
                assert!(
                    ready.is_multiple_of(GROUP) || ready == total,
                    "ready is {ready}"
                );
                assert!(ready >= most, "ready went from {most} to {ready}");
                most = ready;
                samples += 1;
                if flags & DONE != 0 {
                    assert_eq!((status, ready), (0, total));
                    break;
                }
            }
            samples
        });
        folder.open(0, 5, &request, &slots);
        rig.until("the read's end", |_| folder.done(0).is_some());
        reader.join().unwrap()
    });
    assert!(samples != 0);
    assert_eq!(rig.model.acks(5).len(), 4);
    folder.holds(5, &request, &slots);

    let id = 6;
    let mut writer = Writer::open(&folder, id, 1, (WRITE_WINDOW + 60) * PAYLOAD);
    let (cells, fed) = (writer.total, Arc::clone(&writer.most));
    rig.model.again = vec![(id, 1 + WRITE_WINDOW, 100), (id, 1 + WRITE_WINDOW, 150)];
    let samples = thread::scope(|scope| {
        let _stop = Stop(&stopped);
        let reader = scope.spawn(|| {
            let word = |word| u64::from(extension.get(WRITE_SEAT, word));
            let (mut passes, mut samples) = (0, 0_u64);
            let start = Instant::now();
            while !stopped.load(Ordering::Relaxed) {
                assert!(
                    start.elapsed() < LONG,
                    "the write did not end within {LONG:?}"
                );
                if extension.serving(WRITE_SEAT) != id {
                    std::hint::spin_loop();
                    continue;
                }
                let pass = word(Word::Pass);
                let taken = word(Word::Taken);
                let rewind = word(Word::Rewind);
                let flags = extension.flags(WRITE_SEAT);
                let (again, later) = (word(Word::Pass), word(Word::Taken));
                // Loaded last: the cells fed only grow.
                let fed = fed.load(Ordering::SeqCst);
                assert!(taken <= fed, "{taken} cells taken of {fed} fed");
                assert!(
                    rewind == 0 || rewind < fed,
                    "a rewind to {rewind} of {fed} fed"
                );
                assert!(passes <= pass && pass <= again && again <= 2);
                passes = again;
                // With no store between the loads, the words are one state.
                if pass == again && taken == later {
                    assert!(rewind <= taken, "a rewind to {rewind} past {taken}");
                }
                samples += 1;
                if flags & DONE != 0 {
                    let status = extension.status(WRITE_SEAT);
                    assert_eq!((status, word(Word::Taken)), (0, cells));
                    break;
                }
            }
            samples
        });
        rig.until("the write's end", |_| {
            writer.step(40);
            folder.done(WRITE_SEAT).is_some()
        });
        reader.join().unwrap()
    });
    assert!(samples != 0);
    assert_eq!(folder.get(Word::Pass), 2);
    writer.landed(&rig.model.written[&(CHANNEL, id)]);
    rig.settle();
}

thread_local! {
    /// The clock of the channels a test makes with SLOW, in seconds.
    static NOW: Cell<f64> = const { Cell::new(0.) };
}
fn clock() -> f64 {
    NOW.get()
}
/// Moves this thread's clock on.
fn later(seconds: f64) {
    NOW.set(NOW.get() + seconds);
}
/// The product's stall time on this thread's clock, which only `later`
/// moves.
const SLOW: Timing = Timing {
    stall: 10.,
    clock,
    ..PRODUCT
};

/// A write whose extension feeds nothing is not busy, so the link does not
/// count its silence against the peer. The channel bounds that wait
/// itself: it starts again whenever the cells fed are sent, and after the
/// stall time the channel closes with ETIMEDOUT, alone. The other folder
/// on the lane reads on.
#[test]
fn a_write_whose_extension_stalls_closes_its_channel_alone() {
    let mut rig = Rig::new();
    let good = rig.folder(CHANNEL, 128);
    let slow = rig.folder_timed(OTHER, 256, SLOW);
    let wait = |rig: &mut Rig, seconds| {
        later(seconds);
        for _ in 0..4 {
            rig.step();
        }
    };
    let mut writer = Writer::open(&slow, 7, 1, 300 * PAYLOAD);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    wait(&mut rig, 9.5);
    assert_eq!(slow.state(), (ATTACHED, 0));
    assert!(!rig.agent.lane.busy());

    writer.feed(50);
    rig.until("the cells fed", |_| slow.get(Word::Taken) == 50);
    wait(&mut rig, 0.);
    assert!(!rig.agent.lane.busy());
    // 19 s after the write's OPEN, and 9.5 s after its last cell was sent.
    wait(&mut rig, 9.5);
    assert_eq!(slow.state(), (ATTACHED, 0));
    wait(&mut rig, 1.);
    assert_eq!(rig.agent.lane.open(), 1);
    assert_eq!(slow.state(), (FAILED, libc::ETIMEDOUT as u32));
    assert_eq!(slow.done(WRITE_SEAT), None);

    let request = read(1 << 33, 100 * PAYLOAD - 5);
    let slots = scattered(100, 128);
    good.open(0, GOOD, &request, &slots);
    rig.until("the other folder's read", |_| good.done(0).is_some());
    good.holds(GOOD, &request, &slots);
    assert_eq!(good.state(), (ATTACHED, 0));
    assert_eq!(rig.agent.lane.retired(), None);
    rig.settle();
}

/// A write is busy while it waits for the server, and only then: once a
/// whole window is sent and its ACK is not here, and once every cell is
/// sent and the FINAL is not here. That wait is the link's to bound, so
/// the channel's own stall time does not end it.
#[test]
fn a_write_is_busy_only_while_it_waits_for_the_server() {
    // A window's end, short of the write's, and the write's end.
    for (data, fed) in [(WRITE_WINDOW + 30, 1 + WRITE_WINDOW), (4, 5)] {
        let mut rig = Rig::new();
        let folder = rig.folder_timed(CHANNEL, 256, SLOW);
        rig.model.mute.insert(9);
        let mut writer = Writer::open(&folder, 9, 1, data * PAYLOAD);
        rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
        assert!(!rig.agent.lane.busy());
        // All but the last cell: the channel waits for the extension.
        let most = (fed - 1).min(100);
        writer.feed(most);
        rig.until("the cells fed", |_| folder.get(Word::Taken) == most);
        rig.settle();
        assert!(!rig.agent.lane.busy());
        writer.feed(fed - most);
        rig.until("the window's last cell", |_| folder.get(Word::Taken) == fed);
        assert!(rig.agent.lane.busy());
        later(100.);
        rig.settle();
        assert!(rig.agent.lane.busy());
        assert_eq!(
            (folder.state(), folder.done(WRITE_SEAT)),
            ((ATTACHED, 0), None)
        );
    }
}

/// Two folders write on one link: each call of a channel's `feed` copies at
/// most TAKE cells, so the two take turns, and each server side takes its
/// own write's bytes.
#[test]
fn two_writes_share_the_link_in_turns() {
    let mut rig = Rig::new();
    let (one, two) = (rig.folder(CHANNEL, 128), rig.folder(OTHER, 128));
    let mut first = Writer::open(&one, 61, 1, 100 * PAYLOAD);
    let mut second = Writer::open(&two, 62, 1, 100 * PAYLOAD);
    // All of each write is fed before the lane turns.
    first.feed(101);
    second.feed(101);
    rig.until("both writes' ends", |_| {
        one.done(WRITE_SEAT).is_some() && two.done(WRITE_SEAT).is_some()
    });
    first.landed(&rig.model.written[&(CHANNEL, 61)]);
    second.landed(&rig.model.written[&(OTHER, 62)]);
    for folder in [&one, &two] {
        let copied: Vec<u64> = folder.calls().iter().map(|call| call.copied).collect();
        assert_eq!(copied.iter().copied().max(), Some(TAKE as u64));
    }
    // Neither write waited for the other's end: their cells alternate.
    let order: Vec<u32> = rig.model.data.iter().map(|cell| cell.0).collect();
    let changes = order.windows(2).filter(|pair| pair[0] != pair[1]).count();
    assert!(changes >= 12, "the writes changed places {changes} times");
    rig.settle();
}

/// A pool with two slots beside the receives': a call that finds none
/// queues nothing and loses nothing, and reads and writes still end right.
#[test]
fn a_pool_with_no_free_slot_only_slows_the_channel() {
    let mut rig = Rig::over(RECEIVES as u16 + 2, SERVED);
    let folder = rig.folder(CHANNEL, 128);
    let first = batch(&[(7, 0, 300_000), (7, 1 << 30, 1 << 20)]);
    let second = read(5, 70 * PAYLOAD);
    let one = scattered(cells(&first), 128);
    let two: Vec<u16> = (20..90).collect();
    damage(&rig.wire, 3, 2, 1);
    folder.open(0, 3, &first, &one);
    rig.until("the batch's end", |_| folder.done(0).is_some());
    folder.holds(3, &first, &one);
    folder.open(1, 4, &second, &two);
    rig.until("the read's end", |_| folder.done(1).is_some());
    folder.holds(4, &second, &two);
    let mut writer = Writer::open(&folder, 5, 1, 250 * PAYLOAD);
    rig.model.again = vec![(5, 1 + WRITE_WINDOW, 9)];
    rig.until("the write's end", |_| {
        writer.step(128);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    writer.landed(&rig.model.written[&(CHANNEL, 5)]);
    assert_eq!(
        rig.model.requests(),
        [(CHANNEL, 3), (CHANNEL, 4), (CHANNEL, 5)]
    );
    rig.settle();
}

/// What `channel` needs of the link's thread (`Channel::need`).
fn need(rig: &Rig, channel: u32) -> Need {
    rig.agent.lane.need(channel).expect("an open channel")
}
/// Sends DATA cell `sequence` of `channel`'s read `id` from the server, and
/// steps until it lands.
fn deliver(rig: &mut Rig, channel: u32, id: u64, request: &cell::Request, sequence: u64) {
    let (offset, bytes) = expects(request, sequence).unwrap();
    let payload = file(offset, bytes as usize);
    data(&mut rig.server, channel, id, sequence, offset, &payload);
    let landed = rig.landed + 1;
    rig.until("a cell to land", |rig| rig.landed == landed);
}

/// A batch's cells come entry by entry, and the extension waits for each
/// entry's last: with its bell confirmed, the channel awaits the cells to
/// the end of the entry its next cell is in, and once the closing ACK is
/// queued it awaits none. With two batches open it awaits the fewer of the
/// two counts.
#[test]
fn a_batch_read_awaits_the_end_of_its_entry() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    // Entries of 16, 1 and 3 cells.
    let request = batch(&[(7, 0, 1 << 20), (7, 1 << 30, 9), (8, 0, 140_000)]);
    let ends = [16, 17, 20];
    let total = cells(&request);
    assert_eq!(total, 20);
    let slots = scattered(total, 64);
    folder.open(0, 11, &request, &slots);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    for sequence in 0..total {
        let end = ends.into_iter().find(|&end| end > sequence).unwrap();
        let awaited = Need::Cells(end - sequence);
        assert_eq!(need(&rig, CHANNEL), awaited, "before cell {sequence}");
        deliver(&mut rig, CHANNEL, 11, &request, sequence);
    }
    rig.until("the closing ACK", |rig| !rig.model.acks(11).is_empty());
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    folder.holds(11, &request, &slots);

    // A batch of one 16-cell entry, and beside it one of 2 cells.
    let first = batch(&[(7, 0, 1 << 20)]);
    let second = batch(&[(8, 0, 70_000)]);
    let all = scattered(18, 64);
    let (one, two) = all.split_at(16);
    folder.open(0, 12, &first, one);
    folder.open(1, 13, &second, two);
    rig.until("both REQUESTs", |rig| rig.model.asked.len() == 3);
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    for sequence in 0..16 {
        deliver(&mut rig, CHANNEL, 12, &first, sequence);
    }
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    deliver(&mut rig, CHANNEL, 13, &second, 0);
    assert_eq!(need(&rig, CHANNEL), Need::Cells(1));
    deliver(&mut rig, CHANNEL, 13, &second, 1);
    rig.until("both batches' ends", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    folder.holds(12, &first, one);
    folder.holds(13, &second, two);
    rig.settle();
}

/// A READ's cells are published group by group: the channel awaits the cells
/// to the end of the group its next cell is in, a full 24 MiB window and a
/// short last group among them.
#[test]
fn a_read_awaits_its_group_or_window_end() {
    for (id, total) in [(5, READ_WINDOW), (6, 5 * GROUP + 2)] {
        let mut rig = Rig::new();
        let (folder, _bell) = rig.confirmed(CHANNEL, 512);
        rig.model.manual = true;
        let request = read(0, total * PAYLOAD);
        let slots = scattered(total, 512);
        folder.open(1, id, &request, &slots);
        rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
        for sequence in 0..total {
            let end = ((sequence / GROUP + 1) * GROUP).min(total);
            let awaited = Need::Cells(end - sequence);
            assert_eq!(need(&rig, CHANNEL), awaited, "before cell {sequence}");
            deliver(&mut rig, CHANNEL, id, &request, sequence);
        }
        rig.until("the read's end", |_| folder.done(1).is_some());
        assert_eq!(rig.model.acks(id), [(total, 0)]);
        assert_eq!(need(&rig, CHANNEL), Need::Idle);
        folder.holds(id, &request, &slots);
        rig.settle();
    }
}

/// After a bad payload nothing of the pass is published before its end,
/// where the ACK asks for the pass again: the channel awaits the cells to
/// the pass's end, and then those to the end of the entry the pass starts
/// again from.
#[test]
fn a_bad_payload_moves_the_wait_to_the_end_of_the_pass() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    // Entries of 2, 3 and 16 cells: cell 3 is the second entry's.
    let request = batch(&[(7, 0, 70_000), (7, 1 << 20, 140_000), (7, 8 << 20, 1 << 20)]);
    let total = cells(&request);
    assert_eq!(total, 21);
    let slots = scattered(total, 64);
    let id = 3;
    damage(&rig.wire, id, 3, 1);
    folder.open(0, id, &request, &slots);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    for sequence in 0..3 {
        deliver(&mut rig, CHANNEL, id, &request, sequence);
    }
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    deliver(&mut rig, CHANNEL, id, &request, 3);
    assert_eq!(need(&rig, CHANNEL), Need::Cells(total - 4));
    for sequence in 4..total {
        deliver(&mut rig, CHANNEL, id, &request, sequence);
    }
    rig.until("the retry ACK", |rig| !rig.model.acks(id).is_empty());
    assert_eq!(rig.model.acks(id), [(2, RETRY)]);
    assert_eq!(need(&rig, CHANNEL), Need::Cells(3));
    for sequence in 2..total {
        deliver(&mut rig, CHANNEL, id, &request, sequence);
    }
    rig.until("the batch's end", |_| folder.done(0).is_some());
    assert_eq!(rig.model.acks(id), [(2, RETRY), (total, 0)]);
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    folder.holds(id, &request, &slots);
    rig.settle();
}

/// A control cell that is due and found no free slot keeps the link
/// polling, so it leaves in the turn after a SEND gives a slot back: a
/// REQUEST in a pool whose every slot holds a receive, and an ACK while the
/// one free slot carries the REQUEST, held on the wire.
#[test]
fn a_due_ack_or_unsent_request_keeps_the_link_polling() {
    let request = read(0, 2 * PAYLOAD);
    let slots = scattered(2, 64);
    let mut rig = Rig::over(RECEIVES as u16, SERVED);
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    folder.open(0, 4, &request, &slots);
    for _ in 0..4 {
        rig.step();
    }
    assert!(rig.model.asked.is_empty());
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));

    let mut rig = Rig::over(RECEIVES as u16 + 1, SERVED);
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    rig.wire
        .tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    folder.open(0, 4, &request, &slots);
    rig.until("the REQUEST in flight", |rig| {
        rig.agent.lane.in_flight() == 1
    });
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    for sequence in 0..2 {
        deliver(&mut rig, CHANNEL, 4, &request, sequence);
    }
    // Every cell is in place, and the closing ACK waits for a slot.
    assert_eq!((folder.ready(0), folder.done(0)), (2, None));
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();
    rig.until("the closing ACK", |rig| !rig.model.acks(4).is_empty());
    assert_eq!(rig.model.acks(4), [(2, 0)]);
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    rig.settle();
}

/// A descriptor the extension pushed keeps the link polling until the
/// channel takes it, with every other one in the ring, whatever the reads
/// open await.
#[test]
fn a_descriptor_in_the_ring_keeps_the_link_polling() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    let first = batch(&[(7, 0, 1 << 20)]);
    let second = batch(&[(8, 0, 70_000)]);
    let all = scattered(18, 64);
    let (one, two) = all.split_at(16);
    folder.open(0, 12, &first, one);
    folder.open(1, 13, &second, two);
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
    rig.step();
    let taken = |folder: &Folder| folder.calls().last().map(|call| call.last);
    assert_eq!(taken(&folder), Some(13));
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));
    for sequence in 0..16 {
        deliver(&mut rig, CHANNEL, 12, &first, sequence);
    }
    for sequence in 0..2 {
        deliver(&mut rig, CHANNEL, 13, &second, sequence);
    }
    rig.until("both batches' ends", |_| {
        folder.done(0).is_some() && folder.done(1).is_some()
    });
    folder.holds(12, &first, one);
    folder.holds(13, &second, two);
    rig.settle();
}

/// A channel whose bell has carried no datagram, or that has none, holds
/// the link polling while reads are open: a push during a nap would wait
/// for the nap's end. With no request open it awaits nothing, so the link
/// may sleep. Once the extension's first datagram comes and a turn that
/// reads the clock reads it, the channel awaits its cells.
#[test]
fn a_channel_without_a_confirmed_bell_keeps_the_link_polling() {
    let mut rig = Rig::new();
    rig.model.manual = true;
    let plain = rig.folder(CHANNEL, 64);
    let (belled, bell) = rig.belled(OTHER, 64);
    let needs = |rig: &Rig| (need(rig, CHANNEL), need(rig, OTHER));
    assert_eq!(needs(&rig), (Need::Idle, Need::Idle));
    let request = read(0, 3 * PAYLOAD);
    let slots = scattered(3, 64);
    plain.open(0, 4, &request, &slots);
    belled.open(0, 4, &request, &slots);
    rig.until("both REQUESTs", |rig| rig.model.asked.len() == 2);
    assert_eq!(
        needs(&rig),
        (Need::Poll(Hold::CLIENT), Need::Poll(Hold::CLIENT))
    );
    rig.agent.lane.listen();
    assert_eq!(
        needs(&rig),
        (Need::Poll(Hold::CLIENT), Need::Poll(Hold::CLIENT))
    );
    bell.send(&[0]).unwrap();
    rig.agent.lane.listen();
    assert_eq!(needs(&rig), (Need::Poll(Hold::CLIENT), Need::Cells(3)));
    for (channel, folder) in [(CHANNEL, &plain), (OTHER, &belled)] {
        for sequence in 0..3 {
            deliver(&mut rig, channel, 4, &request, sequence);
        }
        rig.until("the read's end", |_| folder.done(0).is_some());
        folder.holds(4, &request, &slots);
        assert_eq!(need(&rig, channel), Need::Idle);
    }
    rig.settle();
}

/// A write whose window is sent keeps the link polling until the server
/// answers, so the next window leaves as the answer lands. Before the
/// window is whole the channel waits for its extension, whose pushes its
/// bell rings for, and lets the link nap.
#[test]
fn a_sent_write_window_keeps_the_link_polling() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 256);
    rig.model.mute.insert(9);
    let fed = 1 + WRITE_WINDOW;
    let mut writer = Writer::open(&folder, 9, 1, (WRITE_WINDOW + 30) * PAYLOAD);
    // The OPEN waits in the ring.
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    let most = (fed - 1).min(100);
    writer.feed(most);
    rig.until("the cells fed", |_| folder.get(Word::Taken) == most);
    assert_eq!(need(&rig, CHANNEL), Need::Idle);
    writer.feed(fed - most);
    rig.until("the window's last cell", |_| folder.get(Word::Taken) == fed);
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
    rig.settle();
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));
}

/// The extension gives a read up mid-pass. The seat is Done with ECANCELED
/// in the call that takes the descriptor, before the server knows, and the
/// CANCEL cell goes out. The cells of the read that still land are dropped:
/// nothing more is written into the slots the read listed. The seat serves
/// a new request meanwhile, and the channel stays busy until the server's
/// FINAL, which ends the remembering: a cell of the read after it is one no
/// request expects, the server's fault, for which the region is faulted.
#[test]
fn a_cancelled_read_frees_its_seat_at_once() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    folder.fill(0xa5);
    let request = read(1 << 20, 6 * PAYLOAD);
    let slots = scattered(6, 64);
    let send = |rig: &mut Rig, id: u64, request: &cell::Request, sequence: u64| {
        let (offset, bytes) = expects(request, sequence).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, id, sequence, offset, &payload);
        let landed = rig.landed + 1;
        rig.until("a cell to land", |rig| rig.landed == landed);
    };
    folder.open(0, 11, &request, &slots);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    for sequence in 0..2 {
        send(&mut rig, 11, &request, sequence);
    }
    assert_eq!((folder.ready(0), folder.done(0)), (0, None));

    folder.push(CANCEL, 0, 11, 0, 0).unwrap();
    rig.until("the seat's end", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    assert_eq!(folder.ready(0), 0);
    rig.until("the CANCEL", |rig| !rig.model.cancels().is_empty());
    assert_eq!(rig.model.cancels(), [(CHANNEL, 11)]);
    assert_eq!(
        rig.model.control,
        [
            (CHANNEL, KIND_REQUEST, 11, 0, 0),
            (CHANNEL, KIND_CANCEL, 11, 0, 0)
        ]
    );
    // The server owes the request's FINAL.
    assert!(rig.agent.lane.busy());

    // The seat serves a new request while the old one is cancelling, and
    // the cells of the two interleave.
    let held: Vec<Vec<u8>> = slots
        .iter()
        .map(|&slot| folder.slot(slot).to_vec())
        .collect();
    let next = batch(&[(9, 4096, 2 * PAYLOAD as u32)]);
    let others = [40, 41];
    folder.open(0, 12, &next, &others);
    rig.until("the next REQUEST", |rig| rig.model.asked.len() == 2);
    send(&mut rig, 11, &request, 2);
    send(&mut rig, 12, &next, 0);
    send(&mut rig, 11, &request, 3);
    send(&mut rig, 12, &next, 1);
    rig.until("the next read's end", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.holds(12, &next, &others);
    assert_eq!(rig.model.acks(12), [(2, 0)]);
    // Nothing of the cancelled read was copied after its end, and nothing
    // was acknowledged.
    for (&slot, before) in slots.iter().zip(&held) {
        assert!(folder.slot(slot) == &before[..], "slot {slot} was written");
    }
    for &slot in &slots[2..] {
        assert!(folder.slot(slot).iter().all(|&byte| byte == 0xa5));
    }
    assert_eq!(rig.model.acks(11), []);
    assert_eq!(folder.state(), (ATTACHED, 0));
    assert!(rig.agent.lane.busy());

    // The FINAL ends the remembering.
    last(&mut rig.server, CHANNEL, 11, libc::ECANCELED, false, None);
    let landed = rig.landed + 1;
    rig.until("the FINAL", |rig| rig.landed == landed);
    assert!(!rig.agent.lane.busy());
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
    // A cell of the read after its FINAL is one no request expects.
    let (offset, bytes) = expects(&request, 4).unwrap();
    let payload = file(offset, bytes as usize);
    data(&mut rig.server, CHANNEL, 11, 4, offset, &payload);
    rig.until("the channel's end", |rig| rig.agent.lane.open() == 0);
    assert_eq!(folder.state(), (FAULTED, EPROTO));
}

/// A CANCEL that comes too late changes nothing: for a read whose closing
/// ACK is queued, for a write whose FINAL landed, and for a seat that serves
/// another request or none. No CANCEL cell leaves, and the request the seat
/// serves goes on.
#[test]
fn a_cancel_that_comes_too_late_is_dropped() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    let request = read(0, 3 * PAYLOAD);
    // Slots the write below prepares no cell in.
    let slots = [200, 201, 202];
    folder.open(0, 4, &request, &slots);
    rig.until("the read's end", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((0, DONE)));
    folder.push(CANCEL, 0, 4, 0, 0).unwrap();

    let mut writer = Writer::open(&folder, 5, 1, 5 * PAYLOAD);
    rig.until("the write's end", |_| {
        writer.step(128);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    folder.push(CANCEL, WRITE_SEAT as u32, 5, 0, 0).unwrap();

    // A seat that serves another request, and one that serves none.
    rig.model.mute.insert(6);
    let other = batch(&[(7, 0, 2 * PAYLOAD as u32)]);
    folder.open(1, 6, &other, &[210, 211]);
    folder.push(CANCEL, 1, 4, 0, 0).unwrap();
    folder.push(CANCEL, 0, 6, 0, 0).unwrap();
    folder.push(CANCEL, WRITE_SEAT as u32, 6, 0, 0).unwrap();
    rig.until("every descriptor to be taken", |_| {
        folder.word(TAIL).load(Ordering::Relaxed)
            == folder
                .word(offset_of!(TLRegionHead, head))
                .load(Ordering::Relaxed)
    });
    for _ in 0..4 {
        rig.step();
    }
    assert_eq!(rig.model.cancels(), []);
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    assert_eq!(folder.done(1), None);
    assert_eq!(folder.state(), (ATTACHED, 0));
    folder.holds(4, &request, &slots);

    // The request the seat serves is still the extension's to give up.
    folder.push(CANCEL, 1, 6, 0, 0).unwrap();
    rig.until("the seat's end", |_| folder.done(1).is_some());
    assert_eq!(folder.done(1), Some((libc::ECANCELED as u32, DONE)));
    rig.until("the CANCEL", |rig| !rig.model.cancels().is_empty());
    assert_eq!(rig.model.cancels(), [(CHANNEL, 6)]);
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// The extension gives a write up while cells of it are in flight and
/// others wait. The seat is Done with ECANCELED at once, the cells that
/// waited are dropped, so none follows the CANCEL to the server, the runs
/// the extension fed before it looked are dropped, and the next write
/// leaves after the CANCEL and goes out whole.
#[test]
fn a_cancelled_write_sends_nothing_after_its_cancel() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    // The wire holds the write's cells from cell 44 on, so the CANCEL is
    // taken while cells of the write are in flight and others wait.
    rig.wire.tap(|end, bytes| {
        let held = end == 0
            && u32_at(bytes, 8) == KIND_DATA
            && u64_at(bytes, 16) == 51
            && u64_at(bytes, 24) >= 44;
        if held { Fate::Hold } else { Fate::Deliver }
    });
    let mut writer = Writer::open(&folder, 51, 1, 300 * PAYLOAD);
    rig.until("the write's first cells to land", |rig| {
        writer.step(128);
        rig.model.data.len() == 44 && rig.agent.lane.unsent() != 0
    });
    let taken = folder.get(Word::Taken);
    assert!(taken > 44);
    folder.push(CANCEL, WRITE_SEAT as u32, 51, 0, 0).unwrap();
    rig.until("the seat's end", |_| folder.done(WRITE_SEAT).is_some());
    assert_eq!(
        folder.done(WRITE_SEAT),
        Some((libc::ECANCELED as u32, DONE))
    );
    // The extension had not looked yet: its next run is dropped.
    writer.feed(8);
    // The cells that waited were dropped as the CANCEL was queued: of the
    // write only the cells in flight are left on the link, and the CANCEL
    // waits behind them.
    rig.until("the cells that waited to go", |rig| {
        rig.agent.lane.unsent() <= 1
    });
    assert!(rig.agent.lane.busy());
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();

    let mut writer = Writer::open(&folder, 52, 1, 5 * PAYLOAD);
    rig.until("the next write's end", |_| {
        writer.step(128);
        folder.done(WRITE_SEAT).is_some()
    });
    assert_eq!(folder.done(WRITE_SEAT), Some((0, DONE | RESPONDED)));
    writer.landed(&rig.model.written[&(CHANNEL, 52)]);
    assert_eq!(rig.model.cancels(), [(CHANNEL, 51)]);
    assert_eq!(rig.model.requests(), [(CHANNEL, 51), (CHANNEL, 52)]);
    // No cell of the write followed its CANCEL, and fewer landed than the
    // channel had taken.
    assert_eq!(rig.model.late, 0);
    let landed = rig.model.data.iter().filter(|cell| cell.1 == 51).count() as u64;
    assert!(landed < taken, "{landed} cells landed of {taken} taken");
    assert!(!rig.agent.lane.busy());
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// What the server still sends for a write the extension gave up is
/// dropped: an ACK that asks for a window again rewinds nothing, and the
/// FINAL, with the status the server ended the write with before it had the
/// CANCEL, ends the remembering and leaves the seat's result as it was.
#[test]
fn a_cancelled_writes_late_answers_are_dropped() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    let mut writer = Writer::open(&folder, 60, 1, 9 * PAYLOAD);
    writer.feed(5);
    rig.until("the write's cells", |rig| rig.model.data.len() == 5);
    folder.push(CANCEL, WRITE_SEAT as u32, 60, 0, 0).unwrap();
    rig.until("the CANCEL", |rig| !rig.model.cancels().is_empty());
    assert_eq!(
        folder.done(WRITE_SEAT),
        Some((libc::ECANCELED as u32, DONE))
    );
    ack(&mut rig.server, CHANNEL, 60, 3, libc::EBADMSG);
    let landed = rig.landed + 1;
    rig.until("the ACK", |rig| rig.landed == landed);
    assert_eq!((folder.get(Word::Pass), folder.get(Word::Rewind)), (0, 0));
    assert!(rig.agent.lane.busy());
    let record = response(60, libc::ENOSPC, 7, 2 * PAYLOAD);
    last(
        &mut rig.server,
        CHANNEL,
        60,
        libc::ENOSPC,
        false,
        Some(&record),
    );
    let landed = rig.landed + 1;
    rig.until("the FINAL", |rig| rig.landed == landed);
    assert!(!rig.agent.lane.busy());
    assert_eq!(
        folder.done(WRITE_SEAT),
        Some((libc::ECANCELED as u32, DONE))
    );
    assert_eq!(folder.state(), (ATTACHED, 0));
    rig.settle();
}

/// A channel remembers CANCELLING requests as cancelling at most. A FINAL,
/// here a refusal the server sent before it had the CANCEL, frees a place,
/// and one request more than the channel remembers closes it with EPROTO.
#[test]
fn a_channel_remembers_a_bounded_number_of_cancelled_requests() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    let request = batch(&[(7, 0, PAYLOAD as u32)]);
    // Opens a batch the server never answers on seat 0 and gives it up.
    let give_up = |rig: &mut Rig, id: u64| {
        rig.model.mute.insert(id);
        folder.open(0, id, &request, &[1]);
        folder.push(CANCEL, 0, id, 0, 0).unwrap();
        rig.until("the seat's end or the channel's", |rig| {
            folder.done(0).is_some() || rig.agent.lane.open() == 0
        });
    };
    let first = 100;
    for id in first..first + CANCELLING as u64 {
        give_up(&mut rig, id);
        assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    }
    assert_eq!(folder.state(), (ATTACHED, 0));
    assert!(rig.agent.lane.busy());
    rig.until("every CANCEL", |rig| {
        rig.model.cancels().len() == CANCELLING
    });

    last(&mut rig.server, CHANNEL, first, libc::EACCES, true, None);
    let landed = rig.landed + 1;
    rig.until("the FINAL", |rig| rig.landed == landed);
    give_up(&mut rig, 200);
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    assert_eq!(folder.state(), (ATTACHED, 0));

    give_up(&mut rig, 201);
    assert_eq!(folder.state(), (FAILED, EPROTO));
    assert_eq!(rig.agent.lane.open(), 0);
    assert_eq!(rig.agent.lane.retired(), None);
    // The request that was one too many was not cancelled at the server.
    rig.settle();
    assert!(!rig.model.cancels().contains(&(CHANNEL, 201)));
}

/// Two folders on one lane, each with a read open whose server sends in its
/// own time. Cells keep landing for one folder and none for the other: the
/// lane closes the silent folder's channel alone, with ETIMEDOUT, and its
/// region is faulted with that errno: the silence is the server's, and the
/// link is up. The other folder's read ends right, and the lane goes on. A
/// request the extension gave up keeps its channel expecting the server's
/// FINAL, and a server that never sends it ends the channel the same way.
#[test]
fn a_folder_whose_server_goes_silent_is_closed_alone() {
    const STALL: f64 = 10.;
    let mut rig = Rig::new();
    let heard = rig.folder(CHANNEL, 64);
    let silent = rig.folder(OTHER, 64);
    rig.model.manual = true;
    let request = read(1 << 20, 6 * PAYLOAD);
    let slots = scattered(6, 64);
    heard.open(0, 11, &request, &slots);
    silent.open(0, 11, &request, &slots);
    rig.until("both REQUESTs", |rig| rig.model.asked.len() == 2);
    assert_eq!(rig.agent.lane.stalled(100., STALL), 0);
    // A cell of the first folder's read lands every 4 s.
    for (sequence, now) in [(0, 104.), (1, 108.), (2, 109.9)] {
        let (offset, bytes) = expects(&request, sequence).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, 11, sequence, offset, &payload);
        let landed = rig.landed + 1;
        rig.until("a cell to land", |rig| rig.landed == landed);
        assert_eq!(rig.agent.lane.stalled(now, STALL), 0);
    }
    assert_eq!(
        (heard.state(), silent.state()),
        ((ATTACHED, 0), (ATTACHED, 0))
    );
    assert_eq!(rig.agent.lane.stalled(110., STALL), 1);
    assert_eq!(silent.state(), (FAULTED, libc::ETIMEDOUT as u32));
    assert_eq!((heard.state(), rig.agent.lane.open()), ((ATTACHED, 0), 1));
    assert_eq!(rig.agent.lane.retired(), None);
    // The first folder's read ends right.
    for sequence in 3..6 {
        let (offset, bytes) = expects(&request, sequence).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, 11, sequence, offset, &payload);
    }
    rig.until("the read's end", |_| heard.done(0).is_some());
    assert_eq!(heard.done(0), Some((0, DONE)));
    heard.holds(11, &request, &slots);
    rig.settle();
    // The folder expects nothing: its time starts again at each look.
    assert_eq!(rig.agent.lane.stalled(1e6, STALL), 0);
    assert_eq!(rig.agent.lane.stalled(2e6, STALL), 0);

    // A request the extension gave up: the server owes its FINAL.
    heard.open(1, 12, &request, &slots);
    rig.until("the next REQUEST", |rig| rig.model.asked.len() == 3);
    heard.push(CANCEL, 1, 12, 0, 0).unwrap();
    rig.until("the CANCEL", |rig| !rig.model.cancels().is_empty());
    assert_eq!(heard.done(1), Some((libc::ECANCELED as u32, DONE)));
    assert_eq!(rig.agent.lane.stalled(2e6 + 9.9, STALL), 0);
    assert_eq!(heard.state(), (ATTACHED, 0));
    assert_eq!(rig.agent.lane.stalled(2e6 + 10., STALL), 1);
    assert_eq!(heard.state(), (FAULTED, libc::ETIMEDOUT as u32));
    assert_eq!((rig.agent.lane.open(), rig.agent.lane.retired()), (0, None));
    rig.settle();
}

/// What a hostile test starts from: a rig with a well-behaved folder, whose
/// read is on its way, and a second folder on the same lane.
struct Shared {
    rig: Rig,
    good: Folder,
    bad: Folder,
    request: cell::Request,
    slots: Vec<u16>,
}
/// The well-behaved folder's read.
const GOOD: u64 = 1000;
impl Shared {
    fn new(served: u16) -> Self {
        let mut rig = Rig::over(POOL, served);
        let good = rig.folder(CHANNEL, 128);
        let bad = rig.folder(OTHER, 64);
        let request = read(1 << 33, 100 * PAYLOAD - 5);
        let slots = scattered(100, 128);
        good.open(1, GOOD, &request, &slots);
        // Its REQUEST leaves, and nothing more yet.
        rig.step();
        Self {
            rig,
            good,
            bad,
            request,
            slots,
        }
    }
    /// Lets the well-behaved folder's read end, and asserts that it ended
    /// right, that its folder then reads again, and that the link and the
    /// server never noticed the other folder's end.
    fn ends_well(&mut self) {
        let Self {
            rig,
            good,
            request,
            slots,
            ..
        } = self;
        rig.until("the good read's end", |_| good.done(1).is_some());
        assert_eq!(good.done(1), Some((0, DONE)));
        good.holds(GOOD, request, slots);
        for slot in (0..128).filter(|slot| !slots.contains(slot)) {
            assert!(good.slot(slot).iter().all(|&byte| byte == 0));
        }
        good.open(0, GOOD + 1, request, slots);
        rig.until("the good folder's next read", |_| good.done(0).is_some());
        assert_eq!(good.done(0), Some((0, DONE)));
        assert_eq!(good.state(), (ATTACHED, 0));
        assert_eq!(rig.agent.lane.retired(), None);
        assert!(!rig.agent.device.fence.is_set());
    }
    /// Asserts that the hostile folder's channel closed with EPROTO, alone,
    /// for what the folder did: its region is failed.
    fn closed(&mut self) {
        self.ended(FAILED, EPROTO);
    }
    /// Asserts that the second folder's channel closed with `code`, alone,
    /// for a fault of the server's: its region is faulted.
    fn faulted(&mut self, code: u32) {
        self.ended(FAULTED, code);
    }
    /// Asserts that the second folder's channel closed alone, and that its
    /// region reads `state` with `code`.
    fn ended(&mut self, state: u32, code: u32) {
        self.rig
            .until("the second channel's end", |rig| rig.agent.lane.open() == 1);
        assert_eq!(self.bad.state(), (state, code));
    }
}

/// A folder that breaks the seat's rules ends alone: each of these moves
/// fails its region with EPROTO and closes its channel, and no cell leaves
/// for the request that broke them. The other folder's read, on the same
/// lane, ends right, and the link goes on.
#[test]
fn a_folder_that_breaks_the_rules_ends_alone() {
    type Move = fn(&mut Rig, &Folder);
    /// Opens a batch of two cells on `seat`, which the server never
    /// answers.
    fn held(rig: &mut Rig, bad: &Folder, seat: usize, id: u64) {
        rig.model.mute.insert(id);
        let slots = if seat == 0 { [1, 2] } else { [3, 4] };
        bad.open(seat, id, &batch(&[(7, 0, 2 * PAYLOAD as u32)]), &slots);
    }
    /// Opens a write of 400 cells, which the server never answers.
    fn writing(rig: &mut Rig, bad: &Folder, id: u64) {
        rig.model.mute.insert(id);
        bad.open(WRITE_SEAT, id, &write(1, 399 * PAYLOAD), &[]);
    }
    fn feed(bad: &Folder, id: u64, first: u64, count: u64) {
        for sequence in first..first.saturating_add(count.min(SEAT_FEED as u64)) {
            bad.extension.put_feed(WRITE_SEAT, sequence, 5);
        }
        bad.push(FEED, WRITE_SEAT as u32, id, first, count).unwrap();
    }
    let moves: [(&str, Move); 33] = [
        ("a tail past the ring", |_, bad| {
            let tail = bad.word(TAIL);
            tail.store(
                tail.load(Ordering::Relaxed).wrapping_add(33),
                Ordering::SeqCst,
            );
        }),
        ("an operation that is none", |_, bad| {
            bad.push(9, 0, 1, 0, 0).unwrap();
        }),
        ("a seat the region has not", |_, bad| {
            bad.push(OPEN, 3, 1, 0, 0).unwrap();
        }),
        ("a CANCEL with a count", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.push(CANCEL, 0, 1, 1, 0).unwrap();
        }),
        ("a CANCEL with a second count", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.push(CANCEL, 0, 1, 0, 1).unwrap();
        }),
        ("a CANCEL of request 0", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.push(CANCEL, 0, 0, 0, 0).unwrap();
        }),
        ("a CANCEL of a request never opened", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.push(CANCEL, 0, 2, 0, 0).unwrap();
        }),
        ("a record the codec refuses", |_, bad| {
            bad.extension.put_request(0, &[0xff; REQUEST]);
            bad.extension.put_slots(0, &[1]);
            bad.push(OPEN, 0, 1, 1, 0).unwrap();
        }),
        ("a read on the write's seat", |_, bad| {
            bad.open(WRITE_SEAT, 1, &read(0, PAYLOAD), &[1]);
        }),
        ("a write on a read's seat", |_, bad| {
            bad.open(0, 1, &write(1, PAYLOAD), &[]);
        }),
        ("a slot past the slab", |_, bad| {
            bad.open(0, 1, &read(0, 3 * PAYLOAD), &[1, 64, 2]);
        }),
        ("a slot listed twice", |_, bad| {
            bad.open(0, 1, &read(0, 3 * PAYLOAD), &[1, 2, 1]);
        }),
        ("too few slots", |_, bad| {
            bad.open(0, 1, &read(0, 3 * PAYLOAD), &[1, 2]);
        }),
        ("too many slots", |_, bad| {
            bad.open(0, 1, &read(0, 3 * PAYLOAD), &[1, 2, 3, 4]);
        }),
        ("slots for a write", |_, bad| {
            bad.open(WRITE_SEAT, 1, &write(1, PAYLOAD), &[1]);
        }),
        ("a seat that is taken", |rig, bad| {
            held(rig, bad, 0, 1);
            held(rig, bad, 0, 2);
        }),
        ("an ID that is 0", |_, bad| {
            bad.open(0, 0, &read(0, PAYLOAD), &[1]);
        }),
        ("an ID used before", |rig, bad| {
            held(rig, bad, 0, 5);
            held(rig, bad, 1, 5);
        }),
        ("an ID below the last", |rig, bad| {
            held(rig, bad, 0, 5);
            held(rig, bad, 1, 4);
        }),
        ("a READ beside a batch", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.open(1, 2, &read(0, PAYLOAD), &[9]);
        }),
        ("a batch beside a READ", |rig, bad| {
            rig.model.mute.insert(1);
            bad.open(1, 1, &read(0, PAYLOAD), &[9]);
            held(rig, bad, 0, 2);
        }),
        ("a write beside a batch", |rig, bad| {
            held(rig, bad, 0, 1);
            writing(rig, bad, 2);
        }),
        ("a batch beside a write", |rig, bad| {
            writing(rig, bad, 1);
            held(rig, bad, 0, 2);
        }),
        ("a FEED with no write", |_, bad| {
            feed(bad, 1, 0, 1);
        }),
        ("a FEED for another request", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 2, 0, 1);
        }),
        ("a FEED on a read's seat", |rig, bad| {
            held(rig, bad, 0, 1);
            bad.push(FEED, 0, 1, 0, 1).unwrap();
        }),
        ("a FEED that skips a cell", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 1, 1, 1);
        }),
        ("a FEED of a cell fed before", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 1, 0, 2);
            feed(bad, 1, 1, 1);
        }),
        ("a FEED of no cell", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 1, 0, 0);
        }),
        ("a FEED of more cells than a feed lists", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 1, 0, SEAT_FEED as u64 + 1);
        }),
        ("a FEED past the cells taken", |rig, bad| {
            writing(rig, bad, 1);
            feed(bad, 1, 0, SEAT_FEED as u64);
            feed(bad, 1, SEAT_FEED as u64, SEAT_FEED as u64);
        }),
        ("a FEED past the write's end", |rig, bad| {
            rig.model.mute.insert(1);
            bad.open(WRITE_SEAT, 1, &write(1, 3 * PAYLOAD), &[]);
            feed(bad, 1, 0, 5);
        }),
        ("a fed slot past the slab", |rig, bad| {
            writing(rig, bad, 1);
            bad.extension.put_feed(WRITE_SEAT, 0, 64);
            bad.push(FEED, WRITE_SEAT as u32, 1, 0, 1).unwrap();
        }),
    ];
    for (what, attack) in moves {
        let mut shared = Shared::new(SERVED);
        shared.bad.fill(0xa5);
        attack(&mut shared.rig, &shared.bad);
        let pushed = shared.bad.word(TAIL).load(Ordering::Relaxed);
        shared.closed();
        shared.ends_well();
        assert_eq!(shared.bad.state(), (FAILED, EPROTO), "{what}");
        // Only the requests opened by the rules reached the server, and
        // the one that broke them left nothing.
        let asked: Vec<u64> = shared
            .rig
            .model
            .asked
            .iter()
            .filter(|asked| asked.0 == OTHER)
            .map(|asked| asked.1)
            .collect();
        assert!(asked.len() < pushed as usize, "{what}: {asked:?}");
        assert!(
            asked.iter().all(|id| shared.rig.model.mute.contains(id)),
            "{what}: {asked:?}"
        );
        // Nothing was written into its slab.
        for slot in 0..64 {
            assert!(
                shared.bad.slot(slot).iter().all(|&byte| byte == 0xa5),
                "{what}"
            );
        }
        shared.rig.settle();
    }
}

/// A cell from the server that no open request expects closes its channel
/// alone: the region is faulted with EPROTO, which tells the extension that
/// the server is at fault and the link up, and the other folder's read, on
/// the same lane, ends right.
#[test]
fn a_cell_no_request_expects_closes_its_channel_alone() {
    type Fault = fn(&mut Rig, u64);
    /// DATA cell `sequence` of the hostile folder's read `id`, of two full
    /// cells at offset 0.
    fn cell_of(server: &mut Server, id: u64, sequence: u64, offset: u64) {
        data(
            server,
            OTHER,
            id,
            sequence,
            offset,
            &file(offset, PAYLOAD as usize),
        );
    }
    let faults: [(&str, bool, Fault); 13] = [
        ("DATA for a request that is not open", false, |rig, id| {
            let server = &mut rig.server;
            cell_of(server, id + 1, 0, 0);
        }),
        ("DATA out of its turn", false, |rig, id| {
            let server = &mut rig.server;
            cell_of(server, id, 1, PAYLOAD);
        }),
        ("DATA at another offset", false, |rig, id| {
            let server = &mut rig.server;
            cell_of(server, id, 0, 4096);
        }),
        ("DATA of another length", false, |rig, id| {
            let server = &mut rig.server;
            data(server, OTHER, id, 0, 0, &file(0, 100));
        }),
        ("an ACK for a read", false, |rig, id| {
            let server = &mut rig.server;
            ack(server, OTHER, id, 0, 0);
        }),
        ("a FINAL after a read's DATA", false, |rig, id| {
            cell_of(&mut rig.server, id, 0, 0);
            // The FINAL would leave ahead of a DATA cell that waits.
            for _ in 0..4 {
                rig.step();
            }
            last(&mut rig.server, OTHER, id, libc::EACCES, true, None);
        }),
        ("a read's FINAL that is no refusal", false, |rig, id| {
            let server = &mut rig.server;
            last(server, OTHER, id, libc::EIO, false, None);
        }),
        ("DATA for a write", true, |rig, id| {
            let server = &mut rig.server;
            cell_of(server, id, 0, 0);
        }),
        ("an ACK before the window was sent", true, |rig, id| {
            // The write's four cells are one window, of which none is fed.
            let server = &mut rig.server;
            ack(server, OTHER, id, 4, 0);
        }),
        ("a retry ACK before the window was sent", true, |rig, id| {
            let server = &mut rig.server;
            ack(server, OTHER, id, 0, libc::EBADMSG);
        }),
        ("a FINAL without a response", true, |rig, id| {
            let server = &mut rig.server;
            last(server, OTHER, id, libc::EIO, false, None);
        }),
        ("a response for another request", true, |rig, id| {
            let server = &mut rig.server;
            let record = response(id + 1, libc::EIO, 7, 0);
            last(server, OTHER, id, libc::EIO, false, Some(&record));
        }),
        ("a response with another status", true, |rig, id| {
            let server = &mut rig.server;
            let record = response(id, libc::EIO, 7, 0);
            last(server, OTHER, id, libc::ENOSPC, false, Some(&record));
        }),
    ];
    for (what, writes, fault) in faults {
        let mut shared = Shared::new(SERVED);
        let id = 70;
        shared.rig.model.mute.insert(id);
        if writes {
            shared.bad.open(WRITE_SEAT, id, &write(1, 3 * PAYLOAD), &[]);
        } else {
            shared.bad.open(0, id, &read(0, 2 * PAYLOAD), &[1, 2]);
        }
        shared.rig.until("the REQUEST", |rig| {
            rig.model.requests().contains(&(OTHER, id))
        });
        fault(&mut shared.rig, id);
        shared.faulted(EPROTO);
        shared.ends_well();
        assert_eq!(shared.bad.state(), (FAULTED, EPROTO), "{what}");
        assert_eq!(
            shared.bad.done(0).or(shared.bad.done(WRITE_SEAT)),
            None,
            "{what}"
        );
        shared.rig.settle();
    }
}

/// A read expects no cell while the ACK of its pass waits for a slot: the
/// server cannot have sent the next pass without it. A cell that lands
/// then closes the channel.
#[test]
fn a_cell_ahead_of_the_ack_it_follows_closes_the_channel() {
    let mut rig = Rig::over(RECEIVES as u16 + 1, SERVED);
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    // The wire holds the Agent's REQUEST, and with it the pool's one slot
    // beside the receives'.
    rig.wire
        .tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    let request = batch(&[(7, 0, 2 * PAYLOAD as u32)]);
    folder.open(0, 8, &request, &[1, 2]);
    rig.step();
    assert_eq!((rig.agent.free(), rig.agent.lane.in_flight()), (0, 1));
    // A pass with a bad payload: its retry ACK is due, and has no slot.
    let first = file(0, PAYLOAD as usize);
    rig.server.data(8, 0, 0, &first, true);
    rig.server
        .data(8, 1, PAYLOAD, &file(PAYLOAD, PAYLOAD as usize), false);
    rig.until("the pass", |rig| rig.landed == 2);
    for _ in 0..3 {
        rig.step();
    }
    assert_eq!(folder.state(), (ATTACHED, 0));
    assert_eq!(folder.extension.get(0, Word::Retries), 1);
    assert_eq!((rig.agent.free(), rig.agent.lane.unsent()), (0, 0));
    // The server sends the pass again all the same.
    rig.server.data(8, 0, 0, &first, false);
    rig.until("the channel's end", |rig| rig.agent.lane.open() == 0);
    assert_eq!(folder.state(), (FAULTED, EPROTO));
    assert_eq!((folder.ready(0), folder.done(0)), (0, None));
}

/// A server that asks for a window of a write again more times in a row
/// than the protocol allows closes the channel.
#[test]
fn a_write_rewound_past_the_limit_closes_the_channel() {
    let mut shared = Shared::new(SERVED);
    let id = 80;
    let end = 1 + WRITE_WINDOW;
    shared.rig.model.again = (0..=u64::from(RETRIES)).map(|_| (id, end, 3)).collect();
    let mut writer = Writer::open(&shared.bad, id, 1, 300 * PAYLOAD);
    shared.rig.until("the channel's end", |_| {
        if shared.bad.state().0 != ATTACHED {
            return true;
        }
        writer.step(128);
        false
    });
    assert_eq!(shared.bad.state(), (FAULTED, EPROTO));
    assert_eq!(
        (shared.bad.get(Word::Pass), shared.bad.get(Word::Retries)),
        (3, 3)
    );
    assert!(shared.rig.model.again.is_empty());
    shared.faulted(EPROTO);
    shared.ends_well();
    shared.rig.settle();
}

/// The link's end reaches every folder: each region is lost, with the
/// link's errno, each seat's waiter is told, and no request is Done. A
/// channel the lane lets go while the link is up leaves its region
/// detached.
#[test]
fn the_lanes_end_is_the_state_the_extension_sees() {
    let mut rig = Rig::new();
    let (one, two) = (rig.folder(CHANNEL, 64), rig.folder(OTHER, 64));
    let three = rig.folder(OTHER + 2, 64);
    rig.model.mute.insert(1);
    one.open(0, 1, &read(0, 2 * PAYLOAD), &[1, 2]);
    rig.until("the REQUEST", |rig| !rig.model.asked.is_empty());
    assert!(rig.agent.lane.busy());

    let events: Vec<u32> = (0..3).map(|seat| three.extension.event(seat)).collect();
    drop(rig.agent.lane.detach(OTHER + 2));
    assert_eq!(three.state(), (DETACHED, 0));
    for (seat, before) in events.into_iter().enumerate() {
        assert_ne!(three.extension.event(seat), before);
    }

    let events: Vec<[u32; 3]> = [&one, &two]
        .map(|folder| [0, 1, 2].map(|seat| folder.extension.event(seat)))
        .to_vec();
    assert_eq!(rig.agent.retire(libc::ENETDOWN), libc::ENETDOWN);
    for (folder, before) in [&one, &two].into_iter().zip(events) {
        assert_eq!(folder.state(), (LOST, libc::ENETDOWN as u32));
        for (seat, before) in before.into_iter().enumerate() {
            assert_ne!(folder.extension.event(seat), before);
        }
    }
    assert_eq!((one.done(0), one.extension.serving(0)), (None, 1));
    assert_eq!(rig.agent.turn(), Err(libc::ENETDOWN));
    assert!(!rig.agent.lane.busy());
    // The channels drop with the lane, and the state stays.
    drop(rig);
    assert_eq!(one.state(), (LOST, libc::ENETDOWN as u32));
    assert_eq!(three.state(), (DETACHED, 0));
}

/// What an extension that follows no rule changes in a move.
#[derive(Clone, Debug)]
enum Bend {
    /// The request goes on this seat.
    Seat(usize),
    /// The request's ID is the last one drawn, moved by this.
    Id(u64),
    /// The count of slots an OPEN names, or of cells a FEED names, is
    /// moved by this.
    Count(i64),
    /// One slot of the list is this one.
    Slot(Index, u16),
    /// The run starts this far from the cell after the last one fed.
    First(i64),
}
/// One move of an extension. Without a bend it is a move by the rules, or
/// none when the rules allow none.
#[derive(Clone, Debug)]
enum Step {
    /// A request, with slots from `start` in steps of `step`.
    Open {
        request: Box<cell::Request>,
        start: u16,
        step: u16,
        bend: Option<Bend>,
    },
    /// A run of at most `count` cells fed to the open write, all in `slot`.
    Feed {
        count: u64,
        slot: u16,
        bend: Option<Bend>,
    },
    /// A descriptor with any words.
    Raw {
        operation: u32,
        seat: u32,
        id: u64,
        a: u64,
        b: u64,
    },
    /// Bytes written over the extension's part of the head.
    Scribble { at: Index, bytes: Vec<u8> },
    /// The tail moved.
    Tail(u32),
    /// Turns of the lane and the server.
    Turns(usize),
}
/// A request an extension may ask for, small enough for a slab of 64 slots.
fn asked() -> impl Strategy<Value = cell::Request> {
    let length = prop_oneof![1..=4 * PAYLOAD as u32, Just(1), Just(PAYLOAD as u32)];
    prop_oneof![
        3 => prop::collection::vec((1..4_u64, 0..1_u64 << 40, length), 1..=4)
            .prop_map(|entries| batch(&entries)),
        2 => (0..1_u64 << 40, 1..=20 * PAYLOAD).prop_map(|(offset, length)| read(offset, length)),
        3 => (1..4_u32, 1..=40 * PAYLOAD).prop_map(|(count, length)| write(count, length)),
    ]
}
fn steps() -> impl Strategy<Value = Vec<Step>> {
    let near = || prop_oneof![Just(-1_i64), Just(1_i64)];
    let slot = || {
        (
            any::<Index>(),
            prop_oneof![0..64_u16, 64..70_u16, any::<u16>()],
        )
    };
    let opened = prop_oneof![
        (0..3_usize).prop_map(Bend::Seat),
        prop_oneof![Just(0_u64), Just(u64::MAX)].prop_map(Bend::Id),
        near().prop_map(Bend::Count),
        slot().prop_map(|(at, slot)| Bend::Slot(at, slot)),
    ];
    let fed = prop_oneof![
        prop_oneof![near(), Just(5_i64), any::<i64>()].prop_map(Bend::First),
        prop_oneof![near(), Just(SEAT_FEED as i64), any::<i64>()].prop_map(Bend::Count),
        slot().prop_map(|(at, slot)| Bend::Slot(at, slot)),
    ];
    let step = prop_oneof![
        16 => (
            asked(),
            0..64_u16,
            (0..32_u16).prop_map(|half| 2 * half + 1),
            prop::option::weighted(0.05, opened),
        )
            .prop_map(|(request, start, step, bend)| Step::Open {
                request: Box::new(request),
                start,
                step,
                bend,
            }),
        24 => (1..=60_u64, 0..64_u16, prop::option::weighted(0.03, fed))
            .prop_map(|(count, slot, bend)| Step::Feed { count, slot, bend }),
        1 => (0..5_u32, 0..4_u32, 0..8_u64, any::<u64>(), any::<u64>()).prop_map(
            |(operation, seat, id, a, b)| Step::Raw { operation, seat, id, a, b }
        ),
        1 => (any::<Index>(), prop::collection::vec(any::<u8>(), 1..=8))
            .prop_map(|(at, bytes)| Step::Scribble { at, bytes }),
        1 => prop_oneof![1..40_u32, any::<u32>()].prop_map(Step::Tail),
        28 => (1..6_usize).prop_map(Step::Turns),
    ];
    prop::collection::vec(step, 1..=80)
}
/// The parts of the head the extension writes: the tail, the ring, and in
/// each seat the words before the Agent's.
fn extensions() -> Vec<(usize, usize)> {
    let mut parts = vec![(TAIL, 4), (RING_AT, SEATS_AT - RING_AT)];
    parts.extend((0..3).map(|seat| (SEATS_AT + seat * SEAT, SEAT_AGENT)));
    parts
}
/// What the extension of the property below knows of its own requests.
#[derive(Default)]
struct Moves {
    /// The ID drawn last.
    id: u64,
    /// The operation of the request it has open on each read seat.
    reads: [Option<u32>; READS],
    /// The write it has open: its cells, the cell it feeds next and the
    /// pass it has seen.
    write: Option<(u64, u64, u64)>,
    /// It made a move the rules may not allow.
    bent: bool,
}
impl Moves {
    /// Forgets the requests that ended.
    fn look(&mut self, bad: &Folder) {
        for (seat, open) in self.reads.iter_mut().enumerate() {
            if bad.done(seat).is_some() {
                *open = None;
            }
        }
        if bad.done(WRITE_SEAT).is_some() {
            self.write = None;
        }
    }
    /// The seat the rules give a new request of `operation`, if any.
    fn seat(&self, operation: u32) -> Option<usize> {
        let idle = self.write.is_none() && self.reads.iter().all(Option::is_none);
        match operation {
            WRITE => idle.then_some(WRITE_SEAT),
            READ => idle.then_some(0),
            _ if self.write.is_some() || self.reads.contains(&Some(READ)) => None,
            _ => self.reads.iter().position(Option::is_none),
        }
    }
    /// Opens a request. False when it made no move.
    fn open(
        &mut self,
        bad: &Folder,
        request: &cell::Request,
        start: u16,
        step: u16,
        bend: Option<Bend>,
    ) -> bool {
        let operation = request.operation;
        let natural = if operation == WRITE { WRITE_SEAT } else { 0 };
        let Some(mut seat) = self.seat(operation).or(bend.is_some().then_some(natural)) else {
            return false;
        };
        let needed = if operation == WRITE {
            0
        } else {
            cells(request) as u16
        };
        let mut slots: Vec<u16> = (0..needed)
            .map(|index| start.wrapping_add(index.wrapping_mul(step)) % 64)
            .collect();
        let mut count = slots.len() as u64;
        self.id = self.id.wrapping_add(1);
        match bend {
            Some(Bend::Seat(other)) => seat = other,
            Some(Bend::Id(moved)) => self.id = self.id.wrapping_sub(1).wrapping_add(moved),
            Some(Bend::Count(moved)) => count = count.wrapping_add_signed(moved),
            Some(Bend::Slot(at, slot)) if !slots.is_empty() => {
                let at = at.index(slots.len());
                slots[at] = slot;
            }
            _ => {}
        }
        self.bent |= bend.is_some();
        let mut record = [0; REQUEST];
        cell::encode_request(request, &mut record);
        bad.extension.put_request(seat, &record);
        bad.extension.put_slots(seat, &slots);
        bad.opened[seat].store(self.id, Ordering::Relaxed);
        // A full ring is the lane's to drain: the move is made or not.
        if bad.push(OPEN, seat as u32, self.id, count, 0).is_err() {
            self.bent = true;
        }
        match self.reads.get_mut(seat) {
            Some(open) => *open = Some(operation),
            None => self.write = Some((cells(request), 0, 0)),
        }
        true
    }
    /// Feeds a run to the open write. False when it made no move.
    fn feed(&mut self, bad: &Folder, count: u64, slot: u16, bend: Option<Bend>) -> bool {
        let Some((total, mut next, mut pass)) = self.write.or(bend.is_some().then_some((0, 0, 0)))
        else {
            return false;
        };
        // A rewind is followed, as the rules say.
        if bad.get(Word::Pass) != pass {
            pass = bad.get(Word::Pass);
            next = bad.get(Word::Rewind);
        }
        let room = (bad.get(Word::Taken) + SEAT_FEED as u64)
            .min(total)
            .saturating_sub(next);
        let (mut first, mut count, mut slot) = (next, count.min(room), slot);
        match bend {
            Some(Bend::First(moved)) => first = first.wrapping_add_signed(moved),
            Some(Bend::Count(moved)) => count = count.wrapping_add_signed(moved),
            Some(Bend::Slot(_, other)) => slot = other,
            None if count == 0 => return false,
            _ => {}
        }
        self.bent |= bend.is_some();
        for sequence in first..first.saturating_add(count.min(SEAT_FEED as u64)) {
            bad.extension.put_feed(WRITE_SEAT, sequence, slot);
        }
        if bad
            .push(FEED, WRITE_SEAT as u32, self.id, first, count)
            .is_err()
        {
            self.bent = true;
        }
        if self.write.is_some() {
            self.write = Some((total, first.saturating_add(count), pass));
        }
        true
    }
}

crate::property::properties! {
    cases = 128;

    /// An extension makes moves by the rules, and now and then one that
    /// may break them: a request or a run bent, a descriptor with any
    /// words, bytes over its seats, the tail moved. Meanwhile the server
    /// damages a payload of each of its reads and asks for each of its
    /// writes again. Whatever it does, the Agent's lane does not panic,
    /// writes into that folder's slab only where a seat listed a slot, a
    /// cell at most, and writes nothing over the extension's words. At
    /// most that folder's channel closes, with EPROTO, and it stays open
    /// when every move was by the rules. The other folder's read, on the
    /// same lane, ends right, and the link and the server go on.
    #[test]
    fn any_moves_of_an_extension_end_only_its_folder(steps in steps()) {
        let mut shared = Shared::new(2 * SERVED);
        let Shared { rig, bad, .. } = &mut shared;
        bad.fill(0xa5);
        rig.model.stumble.insert(OTHER);
        // The server damages cell 1 of each read of the folder once.
        let mut damaged = HashSet::new();
        rig.wire.tap(move |end, bytes| {
            let named = end == 1
                && u32_at(bytes, 8) == KIND_DATA
                && u32_at(bytes, 12) == OTHER
                && u64_at(bytes, 24) == 1;
            if named && damaged.insert(u64_at(bytes, 16)) {
                bytes[HEADER] ^= 0x10;
            }
            Fate::Deliver
        });
        let parts = extensions();
        let within: usize = parts.iter().map(|part| part.1).sum();
        // The slots a seat listed when the lane could read it.
        let mut listed = HashSet::new();
        let mut turn = |rig: &mut Rig, bad: &Folder| {
            for seat in 0..READS {
                let at = SEATS_AT + seat * SEAT + offset_of!(TLRegionSeat, slots);
                let bytes = bad.head(at, 2 * SEAT_SLOTS);
                let (pairs, _) = bytes.as_chunks::<2>();
                listed.extend(pairs.iter().map(|pair| u16::from_ne_bytes(*pair)));
            }
            rig.step();
        };
        let mut moves = Moves::default();
        for step in steps {
            moves.look(bad);
            let moved = match step {
                Step::Open { request, start, step, bend } => {
                    moves.open(bad, &request, start, step, bend)
                }
                Step::Feed { count, slot, bend } => moves.feed(bad, count, slot, bend),
                Step::Raw { operation, seat, id, a, b } => {
                    moves.bent = true;
                    let _ = bad.push(operation, seat, id, a, b);
                    true
                }
                Step::Scribble { at, bytes } => {
                    moves.bent = true;
                    // A place in the extension's parts, taken end to end.
                    let mut at = at.index(within);
                    for &(start, length) in &parts {
                        if at < length {
                            let count = bytes.len().min(length - at);
                            bad.scribble(start + at, &bytes[..count]);
                            break;
                        }
                        at -= length;
                    }
                    true
                }
                Step::Tail(by) => {
                    moves.bent = true;
                    let tail = bad.word(TAIL);
                    tail.store(tail.load(Ordering::Relaxed).wrapping_add(by), Ordering::SeqCst);
                    true
                }
                Step::Turns(turns) => {
                    for _ in 0..turns {
                        turn(rig, bad);
                    }
                    true
                }
            };
            // A move the rules did not allow waits for the lane.
            if !moved {
                turn(rig, bad);
            }
        }
        // The extension writes no more: what the lane leaves of its words
        // is what it wrote.
        turn(rig, bad);
        let before: Vec<Vec<u8>> = parts.iter().map(|&(at, length)| bad.head(at, length)).collect();
        for _ in 0..64 {
            rig.step();
        }
        shared.ends_well();
        let Shared { rig, bad, .. } = &mut shared;
        let after: Vec<Vec<u8>> = parts.iter().map(|&(at, length)| bad.head(at, length)).collect();
        prop_assert!(before == after, "the lane wrote over the extension's words");
        match rig.agent.lane.open() {
            1 => {
                prop_assert!(moves.bent, "a folder that kept the rules was closed");
                prop_assert_eq!(bad.state(), (FAILED, EPROTO));
            }
            open => {
                prop_assert_eq!(open, 2);
                prop_assert_eq!(bad.state(), (ATTACHED, 0));
            }
        }
        if !moves.bent {
            // Every read it still had open ended right.
            for seat in 0..READS {
                if moves.reads[seat].is_some() {
                    prop_assert_eq!(bad.done(seat), Some((0, DONE)));
                }
            }
        }
        for slot in 0..64 {
            let bytes = bad.slot(slot);
            let from = if listed.contains(&slot) { CELL } else { 0 };
            prop_assert!(
                bytes[from..].iter().all(|&byte| byte == 0xa5),
                "slot {} was written from byte {}", slot, from
            );
        }
        prop_assert_eq!(rig.server.failed, 0);
    }
}

/// A read's cells stay in the slots of the link's slab where they landed,
/// and the region names those slots under the slots the read listed: no
/// slot of the region's own slab is written, and no other is named. A
/// second read under the same slots is handed over in other slots of the
/// link's slab, and those the first read held go back to the link's
/// receives. A channel that is detached leaves with the slots it holds,
/// which no receive takes again.
#[test]
fn a_read_hands_its_cells_over_where_they_landed() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 64);
    folder.fill(0xa5);
    let total = 5;
    let slots = scattered(total, 64);
    let mut before: Vec<u16> = Vec::new();
    for id in [1, 2] {
        let request = read((id - 1) * total * PAYLOAD, total * PAYLOAD);
        folder.open(0, id, &request, &slots);
        rig.until("the read's end", |_| folder.done(0).is_some());
        assert_eq!(folder.done(0), Some((0, DONE)));
        folder.holds(id, &request, &slots);
        let links: Vec<u16> = slots
            .iter()
            .map(|&slot| folder.handed(slot).unwrap())
            .collect();
        let mut distinct = links.clone();
        distinct.sort_unstable();
        distinct.dedup();
        assert_eq!(distinct.len(), total as usize, "a slot for each cell");
        assert!(links.iter().all(|link| !before.contains(link)));
        for slot in 0..64 {
            assert!(folder.slot(slot).iter().all(|&byte| byte == 0xa5));
            assert_eq!(folder.handed(slot).is_some(), slots.contains(&slot));
        }
        // The folder holds five slots, and the receives the rest of what
        // is not free: the first read's five went back to them.
        rig.settle();
        before = links;
    }
    let free = rig.agent.free();
    drop(rig.agent.lane.detach(CHANNEL));
    assert_eq!(folder.state(), (DETACHED, 0));
    rig.step();
    assert_eq!(rig.agent.free(), free);
}

/// A multi-group stream READ emits zero signals on `begin()`, one signal
/// per intermediate group, and a single coalesced signal when the final
/// group reaches `ready == total` and `control()` finishes the seat.
#[test]
fn read_final_group_coalesces_ready_and_finish_into_one_signal() {
    let mut rig = Rig::new();
    let folder = rig.folder(CHANNEL, 256);
    let total = 2 * GROUP;
    let request = read(0, total * PAYLOAD);
    let slots = scattered(total, 256);
    let before = folder.extension.event(0);
    folder.open(0, 1, &request, &slots);
    rig.until("the read's end", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.ready(0), total);
    // Group 0 (`ready == GROUP`) + coalesced group 1 (`ready == 2*GROUP` + Done) = 2.
    assert_eq!(folder.extension.event(0).wrapping_sub(before), 2);
    folder.holds(1, &request, &slots);
    // Subsequent control cells reuse a clean slot from the sub-pool.
    let before_second = folder.extension.event(0);
    folder.open(0, 2, &read(0, GROUP * PAYLOAD), &slots[..GROUP as usize]);
    rig.until("the second read's end", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((0, DONE)));
    // Single-group read: 1 coalesced signal total.
    assert_eq!(folder.extension.event(0).wrapping_sub(before_second), 1);
    rig.settle();
}

/// When the pool has no slot for the closing ACK in the turn a read's final
/// cell lands, `control()` flushes the deferred `Ready == total` signal in
/// that turn so the extension never stalls, and `finish()` signals `Done`
/// once a slot frees up.
#[test]
fn read_final_group_signals_ready_when_closing_ack_starves() {
    let mut rig = Rig::over(RECEIVES as u16 + 1, SERVED);
    let folder = rig.folder(CHANNEL, 64);
    rig.model.manual = true;
    // Hold the Agent's REQUEST on the wire so the pool's sole non-receive
    // slot stays in flight while the server delivers the read's cells.
    rig.wire
        .tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    let request = batch(&[(7, 0, 2 * PAYLOAD as u32)]);
    let before = folder.extension.event(0);
    folder.open(0, 1, &request, &[1, 2]);
    rig.step();
    assert_eq!((rig.agent.free(), rig.agent.lane.in_flight()), (0, 1));
    // `begin()` did not signal.
    assert_eq!(folder.extension.event(0), before);

    // Server delivers both cells; closing ACK starves for a slot, so
    // `flush_ready()` must still signal `ready == 2` without `Done`.
    rig.server.data(1, 0, 0, &file(0, PAYLOAD as usize), false);
    rig.server
        .data(1, 1, PAYLOAD, &file(PAYLOAD, PAYLOAD as usize), false);
    rig.until("both cells landed", |rig| rig.landed == 2);
    assert_eq!(folder.ready(0), 2);
    assert_eq!(folder.done(0), None);
    assert_eq!(folder.extension.event(0).wrapping_sub(before), 1);

    // Releasing the wire frees the REQUEST slot; the closing ACK queues and
    // `finish()` delivers the `Done` signal.
    rig.wire.tap(|_, _| Fate::Deliver);
    rig.wire.release();
    rig.until("closing ACK", |_| folder.done(0).is_some());
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(folder.extension.event(0).wrapping_sub(before), 2);
    rig.settle();
}

/// In protocol 34, a staged stream READ on the second seat sends its REQUEST
/// immediately on the wire while the active READ is still finishing, accepts
/// DATA cells for the successor even before the predecessor's ACK lands, and
/// alternates cleanly across seat 0 -> seat 1 -> seat 0.
#[test]
fn staged_read_request_pipelines_while_active_read_finishes() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    let first = read(0, 2 * PAYLOAD);
    let second = read(2 * PAYLOAD, 2 * PAYLOAD);
    let third = read(4 * PAYLOAD, PAYLOAD);

    // 1. Open READ 1 on seat 0, then stage READ 2 on seat 1 while READ 1 is
    // still active: REQUEST 2 leaves immediately on the wire.
    folder.open(0, 1, &first, &[1, 2]);
    rig.until("REQUEST 1 sent", |rig| {
        rig.model.requests() == [(CHANNEL, 1)]
    });
    folder.open(1, 2, &second, &[3, 4]);
    rig.until("REQUEST 2 pipelined ahead of ACK 1", |rig| {
        rig.model.requests() == [(CHANNEL, 1), (CHANNEL, 2)]
    });
    assert_eq!(
        rig.model
            .control
            .iter()
            .map(|c| (c.1, c.2, c.3))
            .collect::<Vec<_>>(),
        [(KIND_REQUEST, 1, 0), (KIND_REQUEST, 2, 0)]
    );
    assert_eq!(need(&rig, CHANNEL), Need::Cells(2));

    // Deliver READ 1's cells and READ 2's first cell right behind them:
    // READ 2's cell lands on seat 1 cleanly.
    deliver(&mut rig, CHANNEL, 1, &first, 0);
    deliver(&mut rig, CHANNEL, 1, &first, 1);
    deliver(&mut rig, CHANNEL, 2, &second, 0);
    rig.until("READ 1 closed and READ 2 cell 0 landed", |_| {
        folder.done(0).is_some()
    });
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(
        rig.model
            .control
            .iter()
            .map(|c| (c.1, c.2, c.3))
            .collect::<Vec<_>>(),
        [(KIND_REQUEST, 1, 0), (KIND_REQUEST, 2, 0), (KIND_ACK, 1, 2),]
    );
    folder.holds(1, &first, &[1, 2]);

    // 2. Seat alternation (seat 1 -> seat 0): while READ 2 is active on seat
    // 1, stage READ 3 on seat 0: REQUEST 3 leaves immediately!
    folder.open(0, 3, &third, &[5]);
    rig.until("REQUEST 3 pipelined ahead of ACK 2", |rig| {
        rig.model.requests() == [(CHANNEL, 1), (CHANNEL, 2), (CHANNEL, 3)]
    });
    assert_eq!(need(&rig, CHANNEL), Need::Cells(1));

    deliver(&mut rig, CHANNEL, 2, &second, 1);
    deliver(&mut rig, CHANNEL, 3, &third, 0);
    rig.until("READ 2 and READ 3 closed", |_| {
        folder.done(1).is_some() && folder.done(0).is_some()
    });
    assert_eq!(folder.done(1), Some((0, DONE)));
    assert_eq!(folder.done(0), Some((0, DONE)));
    assert_eq!(
        rig.model
            .control
            .iter()
            .map(|c| (c.1, c.2, c.3))
            .collect::<Vec<_>>(),
        [
            (KIND_REQUEST, 1, 0),
            (KIND_REQUEST, 2, 0),
            (KIND_ACK, 1, 2),
            (KIND_REQUEST, 3, 0),
            (KIND_ACK, 2, 2),
            (KIND_ACK, 3, 1),
        ]
    );
    folder.holds(2, &second, &[3, 4]);
    folder.holds(3, &third, &[5]);
    rig.settle();
}

/// Cancelling a staged READ whose REQUEST has not yet hit the wire (held
/// behind an earlier cancelled request awaiting FINAL) finishes the seat
/// locally with ECANCELED and emits zero KIND_CANCEL cells for it.
/// Conversely, cancelling an early-pipelined READ whose REQUEST already left
/// emits KIND_CANCEL, drops late DATA cells, and leaves the active READ clean.
#[test]
fn cancelling_unsent_and_early_sent_staged_reads() {
    // 1. Unsent staged READ (held behind cancelled READ 1): no wire CANCEL(2).
    {
        let mut rig = Rig::new();
        let folder = rig.folder(CHANNEL, 64);
        rig.model.manual = true;
        let first = read(0, PAYLOAD);
        let second = read(PAYLOAD, PAYLOAD);

        folder.open(0, 1, &first, &[1]);
        rig.until("REQUEST 1 sent", |rig| {
            rig.model.requests() == [(CHANNEL, 1)]
        });
        folder.push(CANCEL, 0, 1, 0, 0).unwrap();
        rig.until("CANCEL 1 sent", |rig| rig.model.cancels() == [(CHANNEL, 1)]);
        folder.open(1, 2, &second, &[2]);
        rig.step();
        assert_eq!(rig.model.requests(), [(CHANNEL, 1)]);

        // Cancel unsent staged READ 2 before FINAL(1) lands.
        folder.push(CANCEL, 1, 2, 0, 0).unwrap();
        rig.until("seat 1 cancelled locally", |_| folder.done(1).is_some());
        assert_eq!(folder.done(1), Some((libc::ECANCELED as u32, DONE)));
        assert_eq!(
            rig.model.cancels(),
            [(CHANNEL, 1)],
            "no wire CANCEL for unsent READ 2"
        );
        last(&mut rig.server, CHANNEL, 1, libc::ECANCELED, false, None);
        rig.settle();
    }

    // 2. Early-sent staged READ cancelled while READ 1 is still active:
    // emits CANCEL(2), drops late DATA(2), drains FINAL(2), READ 1 succeeds.
    {
        let mut rig = Rig::new();
        let folder = rig.folder(CHANNEL, 64);
        rig.model.manual = true;
        let first = read(0, PAYLOAD);
        let second = read(PAYLOAD, 2 * PAYLOAD);

        folder.open(0, 1, &first, &[1]);
        rig.until("REQUEST 1 sent", |rig| {
            rig.model.requests() == [(CHANNEL, 1)]
        });
        folder.open(1, 2, &second, &[2, 3]);
        rig.until("REQUEST 2 pipelined", |rig| {
            rig.model.requests() == [(CHANNEL, 1), (CHANNEL, 2)]
        });

        // Queue a server DATA cell for READ 2 in flight right as CANCEL 2 is
        // pushed, so the late DATA cell crosses CANCEL 2 and lands ahead of
        // the server's FINAL(ECANCELED).
        let (offset, bytes) = expects(&second, 0).unwrap();
        let payload = file(offset, bytes as usize);
        data(&mut rig.server, CHANNEL, 2, 0, offset, &payload);
        folder.push(CANCEL, 1, 2, 0, 0).unwrap();
        rig.until("CANCEL 2 sent", |rig| rig.model.cancels() == [(CHANNEL, 2)]);
        assert_eq!(folder.done(1), Some((libc::ECANCELED as u32, DONE)));
        // Model answers CANCEL 2 with FINAL(ECANCELED) automatically once it
        // lands; READ 1 completes cleanly afterward.
        deliver(&mut rig, CHANNEL, 1, &first, 0);
        rig.until("READ 1 done", |_| folder.done(0).is_some());
        assert_eq!(folder.done(0), Some((0, DONE)));
        folder.holds(1, &first, &[1]);
        rig.settle();
    }
}

/// A stream READ opened while an earlier cancelled request still awaits its
/// server FINAL is held back until that FINAL clears `cancelling` (never
/// racing the pending CANCEL teardown), and `need()` polls while waiting.
#[test]
fn staged_read_waits_for_cancelled_predecessor_final_before_sending() {
    let mut rig = Rig::new();
    let (folder, _bell) = rig.confirmed(CHANNEL, 64);
    rig.model.manual = true;
    let first = read(0, PAYLOAD);
    let second = read(PAYLOAD, PAYLOAD);

    folder.open(0, 1, &first, &[1]);
    rig.until("REQUEST 1 sent", |rig| {
        rig.model.requests() == [(CHANNEL, 1)]
    });
    // Cancel active READ 1, then immediately open READ 2 before FINAL(1) lands.
    folder.push(CANCEL, 0, 1, 0, 0).unwrap();
    rig.until("CANCEL 1 sent", |rig| rig.model.cancels() == [(CHANNEL, 1)]);
    assert_eq!(folder.done(0), Some((libc::ECANCELED as u32, DONE)));
    folder.open(1, 2, &second, &[2]);
    rig.step();
    assert_eq!(
        rig.model.requests(),
        [(CHANNEL, 1)],
        "REQUEST 2 waits for FINAL 1"
    );
    assert_eq!(need(&rig, CHANNEL), Need::Poll(Hold::CLIENT));

    // Once server sends FINAL(1), REQUEST(2) is immediately queued.
    last(&mut rig.server, CHANNEL, 1, libc::ECANCELED, false, None);
    rig.until("REQUEST 2 sent after FINAL 1", |rig| {
        rig.model.requests() == [(CHANNEL, 1), (CHANNEL, 2)]
    });
    deliver(&mut rig, CHANNEL, 2, &second, 0);
    rig.until("READ 2 done", |_| folder.done(1).is_some());
    assert_eq!(folder.done(1), Some((0, DONE)));
    folder.holds(2, &second, &[2]);
    rig.settle();
}
