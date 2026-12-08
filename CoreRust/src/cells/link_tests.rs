//! Two links on the two ends of a made-up wire (ibv_fake.rs), each over its
//! own pool and slab: the order cells land in, the two depths, control cells
//! ahead of waiting data, both ends sending at once, what retires a link,
//! the cells of several channels, and the padding. One thread turns both
//! links, so every case runs the same way each time. End 0 posts as a
//! client lane does, on its owner's view, and end 1 as a share server lane
//! does, on its own queue. Each end's queue pair carries CHANNEL and OTHER.
//!
//! The wire completes a receive only as the device does. The completions
//! it cannot make, a success of another length among them, come from a
//! device with no wire, whose polls return what the test scripted.
use super::*;
use crate::{
    ibv::{
        self,
        fake::{self, Device, Fate, Wire},
    },
    resources,
};
use std::{
    cell::RefCell,
    sync::{Arc, Mutex},
};

const KEY: u32 = 0x77;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
const CHANNEL: u32 = 7;
/// A second channel the ends' queue pairs carry.
const OTHER: u32 = 12;
const DATA: u32 = protocol::TLShareCellKindData;
const ACK: u32 = protocol::TLShareCellKindAck;
const FINAL: u32 = protocol::TLShareCellKindFinal;
/// What a slab holds before its link's first cell.
const STALE: u8 = 0xa5;

/// One end of the wire: its link, its pool over its own slab, and the
/// context its runtimes borrow. The fields drop in this order, so the
/// device leaves the wire before its slab goes.
struct End {
    link: Link,
    pool: Pool,
    slots: u16,
    context: verbs::Context,
    client: bool,
    /// What the context's native pointer names: the view for a client
    /// lane's runtime, the queue for a share server lane's.
    _view: Box<resources::Resources>,
    _queue: Box<queue::Queue>,
    device: Box<Device>,
    _slab: Vec<u8>,
}
impl End {
    fn new(mut device: Box<Device>, slot_bytes: usize, slots: u16, client: bool) -> Self {
        let mut slab = vec![STALE; slot_bytes * slots as usize];
        let (base, bytes) = (slab.as_mut_ptr(), slab.len());
        let mut view = Box::new(device.view(base, bytes, bytes));
        let mut queue = Box::new(device.queue(base, bytes, 0, CELL as u32));
        let context = verbs::Context {
            native: if client {
                (&raw mut *view).cast()
            } else {
                (&raw mut *queue).cast()
            },
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: base,
            data: bytes,
            slab_bytes: bytes,
            slot: slot_bytes as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        };
        Self {
            link: Link::new(),
            pool: Pool::new(base, bytes, slot_bytes, slots).unwrap(),
            slots,
            context,
            client,
            _view: view,
            _queue: queue,
            device,
            _slab: slab,
        }
    }
    fn start(&mut self) -> Result<(), c_int> {
        // SAFETY: the device, its view, its queue and the slab outlive the
        // context, and this thread alone posts and polls them.
        unsafe {
            if self.client {
                let r = verbs::Runtime::new(&self.context);
                self.link.start(&r, &self.pool)
            } else {
                let r = verbs::Runtime::direct(&self.context);
                self.link.start(&r, &self.pool)
            }
        }
    }
    /// One turn: its result, and the cells it handed out on the channels
    /// the end carries, which the test now owns.
    fn turn(&mut self) -> (Result<Turn, c_int>, Vec<Landed>) {
        let mut cells = Vec::new();
        let mut landed = |cell: Landed| {
            let carried = [CHANNEL, OTHER].contains(&cell.header.channel);
            if carried {
                cells.push(cell);
            }
            carried
        };
        // The two halves of a turn, the second only after the first.
        // SAFETY: as in start().
        let result = unsafe {
            if self.client {
                let r = verbs::Runtime::new(&self.context);
                let turn = self.link.collect(&r, &self.pool, &mut landed);
                turn.and_then(|turn| self.link.post(&r, &self.pool).map(|()| turn))
            } else {
                let r = verbs::Runtime::direct(&self.context);
                let turn = self.link.collect(&r, &self.pool, &mut landed);
                turn.and_then(|turn| self.link.post(&r, &self.pool).map(|()| turn))
            }
        };
        (result, cells)
    }
    /// A turn that must succeed: what it took, and its cells.
    fn turned(&mut self) -> (Turn, Vec<Landed>) {
        let (result, cells) = self.turn();
        (result.unwrap(), cells)
    }
    /// A free slot with `payload` after the header's place.
    fn filled(&mut self, payload: &[u8]) -> u16 {
        let mut slot = [0];
        assert!(self.pool.take(&mut slot));
        // SAFETY: a slot the test holds, at least a cell long.
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr(),
                self.pool.at(slot[0]).add(HEADER),
                payload.len(),
            )
        };
        slot[0]
    }
    /// Queues DATA cell `sequence` of `request` with `payload`, on
    /// CHANNEL: its slot.
    fn data(&mut self, request: u64, sequence: u64, payload: &[u8]) -> u16 {
        self.data_on(CHANNEL, request, sequence, payload)
    }
    /// Queues that cell on `channel`: its slot.
    fn data_on(&mut self, channel: u32, request: u64, sequence: u64, payload: &[u8]) -> u16 {
        let slot = self.filled(payload);
        let offset = sequence * PAYLOAD as u64;
        let header = cell::Header::data(
            channel,
            request,
            sequence,
            offset,
            payload,
            false,
            crc::checksum,
        );
        self.link.data(slot, header);
        slot
    }
    /// Queues a control cell of `kind` with no payload, on CHANNEL: its
    /// slot.
    fn control(&mut self, kind: u32, request: u64, sequence: u64) -> u16 {
        self.control_on(CHANNEL, kind, request, sequence)
    }
    /// Queues that cell on `channel`: its slot.
    fn control_on(&mut self, channel: u32, kind: u32, request: u64, sequence: u64) -> u16 {
        let slot = self.filled(&[]);
        let header = cell::Header {
            kind,
            channel,
            request,
            sequence,
            ..cell::Header::default()
        };
        self.link.control(slot, header);
        slot
    }
    /// `length` bytes of `slot` from `start`.
    fn bytes(&self, slot: u16, start: usize, length: usize) -> &[u8] {
        assert!(start + length <= self.pool.slot_bytes());
        // SAFETY: a range of a slot of the live slab, which nothing writes
        // while the test reads it.
        unsafe { slice::from_raw_parts(self.pool.at(slot).add(start), length) }
    }
    fn payload(&self, cell: &Landed) -> &[u8] {
        self.bytes(cell.slot, HEADER, cell.header.payload as usize)
    }
    /// Gives the slots of cells the test owns back to the pool.
    fn give(&self, cells: &[Landed]) {
        for cell in cells {
            self.pool.give(&[cell.slot]);
        }
    }
    fn fenced(&self) -> bool {
        self.device.fence.is_set()
    }
    /// Takes the end's device off the wire: every slot is then in the pool
    /// or held by the link, so the test gave back each one it owned.
    fn close(self) {
        let Self {
            link,
            pool,
            slots,
            device,
            ..
        } = self;
        drop(device);
        // The link holds the slots of its posted receives, of its SENDs in
        // flight and of its queued cells, and no other.
        let held = link.receives.len() + link.sends.len() + link.unsent();
        assert_eq!(pool.free() + held, slots as usize);
    }
}

/// A started link at each end of a wire, each over `slots` slots of a
/// cell's slot length.
fn pair(slots: u16) -> (Arc<Wire>, End, End) {
    let (wire, [first, second]) = Wire::pair(KEY, ENTRIES);
    let mut a = End::new(first, SLOT, slots, true);
    let mut b = End::new(second, SLOT, slots, false);
    assert_eq!((a.start(), b.start()), (Ok(()), Ok(())));
    (wire, a, b)
}
/// The payload of DATA cell `sequence` of a test's request: `length` bytes
/// that differ from cell to cell.
fn pattern(sequence: u64, length: usize) -> Vec<u8> {
    (0..length)
        .map(|index| (index as u64 * 31 + sequence * 7 + 1) as u8)
        .collect()
}
/// Records every SEND end 0 posts, as it leaves, and delivers it.
fn record(wire: &Wire) -> Arc<Mutex<Vec<Vec<u8>>>> {
    let sent = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&sent);
    wire.tap(move |end, bytes| {
        if end == 0 {
            log.lock().unwrap().push(bytes.clone());
        }
        Fate::Deliver
    });
    sent
}

/// A started link keeps its receive depth posted and nothing else. Cells
/// land in the order they were posted, each counted from 1 by its sender,
/// in each direction on its own, and a landed cell is its receiver's: the
/// link posts another receive in a free slot. A completed SEND's slot is
/// back in the pool.
#[test]
fn cells_land_in_the_order_they_were_posted() {
    const SLOTS: u16 = 72;
    let (wire, mut a, mut b) = pair(SLOTS);
    let idle = SLOTS as usize - RECEIVES;
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 60), (0, 60)));
    assert_eq!((a.pool.free(), b.pool.free()), (idle, idle));
    assert_eq!(a.turned(), (Turn::default(), vec![]));

    let lengths = [1, 100, PAYLOAD, 7, 4096];
    for (sequence, &length) in lengths.iter().enumerate() {
        a.data(5, sequence as u64, &pattern(sequence as u64, length));
    }
    for sequence in 0..3 {
        b.data(9, sequence, &pattern(sequence, 16));
    }
    assert_eq!((a.link.unsent(), a.link.in_flight()), (5, 0));
    // A turn posts what is queued; the next one takes the completions.
    assert_eq!(a.turned(), (Turn::default(), vec![]));
    assert_eq!((a.link.unsent(), a.link.in_flight()), (0, 5));
    assert_eq!(a.pool.free(), idle - 5);

    let (turn, cells) = b.turned();
    assert_eq!((turn.landed, turn.completed), (5, 0));
    for (index, (cell, &length)) in cells.iter().zip(&lengths).enumerate() {
        let header = cell.header;
        assert_eq!(
            (header.kind, header.channel, header.request, header.sequence),
            (DATA, CHANNEL, 5, index as u64)
        );
        assert_eq!(header.link_sequence, index as u32 + 1);
        assert_eq!(header.payload as usize, length);
        assert_eq!(b.payload(cell), pattern(index as u64, length));
        assert!(header.intact(b.payload(cell), crc::checksum));
        // The first receives are in the first slots, oldest first.
        assert_eq!(cell.slot, index as u16);
    }
    // The receives are topped up while the test holds the landed slots.
    assert_eq!(wire.posted(1), (0, 60));
    assert_eq!(b.pool.free(), idle - 3 - 5);
    b.give(&cells);

    let (turn, cells) = a.turned();
    assert_eq!((turn.landed, turn.completed), (3, 5));
    assert_eq!(a.link.in_flight(), 0);
    for (index, cell) in cells.iter().enumerate() {
        assert_eq!(
            (cell.header.request, cell.header.sequence),
            (9, index as u64)
        );
        assert_eq!(cell.header.link_sequence, index as u32 + 1);
        assert_eq!(a.payload(cell), pattern(index as u64, 16));
    }
    a.give(&cells);
    assert_eq!(b.turned().0.completed, 3);
    assert_eq!((a.pool.free(), b.pool.free()), (idle, idle));
    assert!(!a.fenced() && !b.fenced());
    a.close();
    b.close();
}

/// A link never has more SENDs in flight than the SEND depth, nor more
/// receives posted than the receive depth: the rest waits in its queue, and
/// moves as the peer takes cells.
#[test]
fn the_depths_hold() {
    const CELLS: usize = 200;
    const SLOTS: u16 = (RECEIVES + CELLS + 8) as u16;
    let (wire, mut a, mut b) = pair(SLOTS);
    for sequence in 0..CELLS as u64 {
        a.data(5, sequence, &pattern(sequence, 32));
    }
    // The peer does not turn: its receives fill, and the SENDs after them
    // wait on the wire.
    for _ in 0..6 {
        assert_eq!(a.turned().1, vec![]);
        assert!(a.link.in_flight() as usize <= SENDS);
        assert!(wire.posted(0).0 <= SENDS);
    }
    assert_eq!(
        (a.link.in_flight() as usize, wire.posted(0).0),
        (SENDS, SENDS)
    );
    assert_eq!(a.link.unsent(), CELLS - RECEIVES - SENDS);
    assert_eq!(wire.posted(1), (0, 0));

    let mut landed = 0;
    for _ in 0..CELLS {
        let (turn, cells) = b.turned();
        assert!(turn.landed as usize <= RECEIVES);
        assert!(b.link.receives.len() <= RECEIVES && wire.posted(1).1 <= RECEIVES);
        for cell in &cells {
            assert_eq!(cell.header.sequence, landed);
            assert_eq!(cell.header.link_sequence, landed as u32 + 1);
            assert_eq!(b.payload(cell), pattern(landed, 32));
            landed += 1;
        }
        b.give(&cells);
        assert_eq!(a.turned().1, vec![]);
        assert!(a.link.in_flight() as usize <= SENDS && wire.posted(0).0 <= SENDS);
        if landed == CELLS as u64 && a.link.in_flight() == 0 {
            break;
        }
    }
    assert_eq!(landed, CELLS as u64);
    assert_eq!((a.link.unsent(), a.link.in_flight()), (0, 0));
    assert_eq!(b.link.receives.len(), RECEIVES);
    assert_eq!(a.pool.free(), SLOTS as usize - RECEIVES);
    a.close();
    b.close();
}

/// A control cell is posted before the DATA cells that wait, whenever it
/// was queued, and a cell's place in its sender's count is set when it is
/// posted: the receiver sees no gap. The link owes a request each of its
/// cells, of any kind, from its queueing until its SEND completed.
#[test]
fn control_cells_overtake_waiting_data() {
    const SLOTS: u16 = 136;
    let (_wire, mut a, mut b) = pair(SLOTS);
    for sequence in 0..60 {
        a.data(5, sequence, &pattern(sequence, 8));
    }
    a.control(ACK, 4, 3);
    a.control(FINAL, 4, 0);
    let owed = |end: &End| [4, 5, 9].map(|request| end.link.owed(CHANNEL, request));
    assert_eq!(owed(&a), [2, 60, 0]);
    assert_eq!(a.turned().1, vec![]);
    // The two control cells and the first 46 DATA cells are posted.
    assert_eq!((a.link.in_flight() as usize, a.link.unsent()), (SENDS, 14));
    assert_eq!(owed(&a), [2, 60, 0]);
    let (_, first) = b.turned();
    assert_eq!(first.len(), SENDS);
    assert_eq!(
        (
            first[0].header.kind,
            first[0].header.request,
            first[0].header.sequence
        ),
        (ACK, 4, 3)
    );
    assert_eq!((first[1].header.kind, first[1].header.request), (FINAL, 4));
    for (index, cell) in first.iter().enumerate() {
        assert_eq!(cell.header.link_sequence, index as u32 + 1);
        if index >= 2 {
            assert_eq!(
                (cell.header.kind, cell.header.sequence),
                (DATA, index as u64 - 2)
            );
        }
    }
    b.give(&first);

    // An ACK queued behind 14 waiting DATA cells leaves before them.
    a.control(ACK, 4, 7);
    assert_eq!(a.turned().0.completed as usize, SENDS);
    assert_eq!((a.link.in_flight(), a.link.unsent()), (15, 0));
    assert_eq!(owed(&a), [1, 14, 0]);
    let (_, second) = b.turned();
    assert_eq!(second.len(), 15);
    assert_eq!((second[0].header.kind, second[0].header.sequence), (ACK, 7));
    for (index, cell) in second.iter().enumerate() {
        assert_eq!(cell.header.link_sequence, (SENDS + index) as u32 + 1);
        if index >= 1 {
            assert_eq!(
                (cell.header.kind, cell.header.sequence),
                (DATA, 45 + index as u64)
            );
        }
    }
    b.give(&second);
    assert_eq!(a.turned().0.completed, 15);
    a.close();
    b.close();
}

/// Both ends queue more cells than either depth and turn in step: neither
/// stops receiving while it has cells to send, so both finish.
#[test]
fn both_ends_with_cells_queued_finish() {
    const CELLS: u64 = 200;
    const SLOTS: u16 = (RECEIVES as u64 + CELLS + 8) as u16;
    let (wire, mut a, mut b) = pair(SLOTS);
    for sequence in 0..CELLS {
        a.data(5, sequence, &pattern(sequence, 48));
        b.data(6, sequence, &pattern(sequence + 1, 48));
    }
    let mut landed = [0_u64; 2];
    let mut turns = 0;
    while landed != [CELLS; 2] || a.link.in_flight() + b.link.in_flight() != 0 {
        turns += 1;
        assert!(turns <= 64, "the links stopped: {landed:?} landed");
        for (index, end) in [&mut a, &mut b].into_iter().enumerate() {
            let (_, cells) = end.turned();
            for cell in &cells {
                // What this end receives is what the other end sent.
                let (request, shift) = [(6, 1), (5, 0)][index];
                assert_eq!(
                    (cell.header.request, cell.header.sequence),
                    (request, landed[index])
                );
                assert_eq!(cell.header.link_sequence, landed[index] as u32 + 1);
                assert_eq!(end.payload(cell), pattern(landed[index] + shift, 48));
                landed[index] += 1;
            }
            end.give(&cells);
            assert!(end.link.in_flight() as usize <= SENDS);
            assert!(end.link.receives.len() <= RECEIVES);
            let (sends, receives) = wire.posted(index);
            assert!(sends <= SENDS && receives <= RECEIVES);
        }
    }
    for end in [a, b] {
        assert_eq!(end.link.unsent(), 0);
        assert_eq!(end.pool.free(), SLOTS as usize - RECEIVES);
        assert!(!end.fenced());
        end.close();
    }
}

/// Writes `channel` into a cell's header and seals the header again.
fn rechannel(bytes: &mut [u8], channel: u32) {
    bytes[12..16].copy_from_slice(&channel.to_be_bytes());
    let sum = crc::checksum(&bytes[..HEADER - 4]);
    bytes[HEADER - 4..HEADER].copy_from_slice(&sum.to_be_bytes());
}

/// A lost cell, a cell of another length, a damaged header and a cell of
/// a channel its receiver says the queue pair does not carry each retire
/// the link that receives them: the cells before it were handed out, that
/// turn and every later one fail with EPROTO, the lane is fenced, and
/// nothing is posted on it again. The link keeps the slot of the cell that
/// failed. The sending end is not retired.
#[test]
fn a_cell_that_fails_a_check_retires_the_link() {
    const SLOTS: u16 = 72;
    /// What the wire does to a cell in place of delivering it as it is.
    type Fault = fn(&mut Vec<u8>) -> Fate;
    let faults: [(&str, Fault, bool); 5] = [
        ("lost", |_| Fate::Lose, false),
        (
            "short",
            |bytes| {
                bytes.truncate(CELL - 1);
                Fate::Deliver
            },
            true,
        ),
        (
            "long",
            |bytes| {
                bytes.push(0);
                Fate::Deliver
            },
            true,
        ),
        (
            "damaged header",
            |bytes| {
                bytes[20] ^= 0x10;
                Fate::Deliver
            },
            false,
        ),
        (
            "foreign channel",
            |bytes| {
                rechannel(bytes, OTHER + 1);
                Fate::Deliver
            },
            false,
        ),
    ];
    for (name, fault, errored) in faults {
        let (wire, mut a, mut b) = pair(SLOTS);
        let mut count = 0;
        wire.tap(move |end, bytes| {
            count += usize::from(end == 0);
            if end == 0 && count == 2 {
                fault(bytes)
            } else {
                Fate::Deliver
            }
        });
        for sequence in 0..3 {
            a.data(5, sequence, &pattern(sequence, 24));
        }
        assert_eq!(a.turned().1, vec![], "{name}");
        let (result, cells) = b.turn();
        assert_eq!(result, Err(libc::EPROTO), "{name}");
        assert_eq!(cells.len(), 1, "{name}");
        assert_eq!(cells[0].header.sequence, 0, "{name}");
        b.give(&cells);
        assert!(b.fenced() && !a.fenced(), "{name}");
        // Only the slot of the cell handed out left the link: it keeps
        // the failed cell's.
        assert_eq!(b.link.receives.len(), RECEIVES - 1, "{name}");
        assert_eq!(b.device.qp.state == ibv::IBV_QPS_ERR, errored, "{name}");
        // A retired link posts nothing: neither a receive nor a queued cell.
        let posted = wire.posted(1);
        b.control(ACK, 5, 1);
        for _ in 0..2 {
            assert_eq!(b.turn(), (Err(libc::EPROTO), vec![]), "{name}");
        }
        assert_eq!(b.start(), Err(libc::EPROTO), "{name}");
        assert_eq!(wire.posted(1), posted, "{name}");
        assert_eq!((b.link.unsent(), b.link.in_flight()), (1, 0), "{name}");
        assert_eq!(a.turned().1, vec![], "{name}");
        a.close();
        b.close();
    }
}

/// A damaged payload is not the link's to find: the cell is handed out, and
/// its header says it is not intact.
#[test]
fn a_damaged_payload_is_its_receivers_to_find() {
    const SLOTS: u16 = 72;
    let (wire, mut a, mut b) = pair(SLOTS);
    wire.tap(|_, bytes| {
        bytes[HEADER + 3] ^= 1;
        Fate::Deliver
    });
    a.data(5, 0, &pattern(0, 24));
    a.turned();
    let (turn, cells) = b.turned();
    assert_eq!((turn.landed, cells.len()), (1, 1));
    assert!(!cells[0].header.intact(b.payload(&cells[0]), crc::checksum));
    b.give(&cells);
    assert!(!b.fenced());
    a.close();
    b.close();
}

/// The cell after the one counted 0xFFFFFFFF is counted 0, and the next 1.
#[test]
fn the_link_sequence_wraps_through_zero() {
    const SLOTS: u16 = 72;
    let (_wire, mut a, mut b) = pair(SLOTS);
    a.link.sent = u32::MAX - 1;
    b.link.received = u32::MAX - 1;
    for sequence in 0..3 {
        a.data(5, sequence, &pattern(sequence, 8));
    }
    a.turned();
    let (_, cells) = b.turned();
    let counted: Vec<u32> = cells.iter().map(|cell| cell.header.link_sequence).collect();
    assert_eq!(counted, [u32::MAX, 0, 1]);
    assert_eq!((a.link.sent, b.link.received), (1, 1));
    b.give(&cells);
    a.close();
    b.close();
}

/// Every SEND is a whole cell whose bytes after the payload are zero,
/// whatever the slot held: a new slab's contents, a longer cell sent from
/// the slot before, or a cell that landed in it. A short cell zeroes only
/// what an earlier use left, which the slot's watermark records.
#[test]
fn a_senders_padding_is_zero() {
    const SLOTS: u16 = 136;
    let (wire, mut a, mut b) = pair(SLOTS);
    let sent = record(&wire);
    let padded = |index: usize, payload: &[u8]| {
        let sent = sent.lock().unwrap();
        let cell = &sent[index];
        assert_eq!(cell.len(), CELL);
        assert_eq!(&cell[HEADER..HEADER + payload.len()], payload);
        assert!(cell[HEADER + payload.len()..].iter().all(|&byte| byte == 0));
    };
    // A slot the link never sent from holds the slab's first contents, to
    // its end.
    let free = RECEIVES as u16;
    assert_eq!(a.pool.dirty(free), SLOT);
    assert!(a.bytes(free, 0, SLOT).iter().all(|&byte| byte == STALE));
    let lengths = [10, 5000, 3, PAYLOAD, 0, 1];
    for (index, &length) in lengths.iter().enumerate() {
        let payload = pattern(index as u64, length);
        // A completed SEND's slot is the next one taken.
        let slot = if length == 0 {
            a.control(ACK, 5, 1)
        } else {
            a.data(5, index as u64, &payload)
        };
        assert_eq!(slot, free);
        a.turned();
        padded(index, &payload);
        assert_eq!(a.pool.dirty(slot), HEADER + length);
        // The slot past the cell never crosses, and is zero all the same.
        assert!(
            a.bytes(slot, CELL, SLOT - CELL)
                .iter()
                .all(|&byte| byte == 0)
        );
        assert_eq!(a.turned().0.completed, 1);
        if length == 0 {
            // A completed control cell returns to the clean sub-pool so
            // subsequent control cells reuse it without re-zeroing; move
            // it back to general slots here so the loop keeps exercising
            // the same slot `free`.
            assert_eq!(a.pool.take_clean(), Some(free));
            a.pool.give(&[free]);
        }
    }
    let (_, cells) = b.turned();
    assert_eq!(cells.len(), lengths.len());
    b.give(&cells);

    // One cell from the peer lands in the oldest receive, and the link
    // posts a receive in the slot the short cells left clean: from then on
    // a whole cell may be written there.
    assert_eq!(a.pool.dirty(free), HEADER + 1);
    let full = vec![0xff; PAYLOAD];
    b.data(6, 0, &full);
    b.turned();
    let (_, cells) = a.turned();
    assert_eq!((cells.len(), cells[0].slot), (1, 0));
    assert_eq!(a.link.receives.back(), Some(&free));
    assert_eq!(a.pool.dirty(free), CELL);
    a.give(&cells);
    // Full cells through every older receive, then one in that slot.
    for sequence in 1..=RECEIVES as u64 {
        b.data(6, sequence, &full);
    }
    let mut landed = Vec::new();
    while landed.len() < RECEIVES {
        b.turned();
        landed.extend(a.turned().1);
    }
    let last = landed.pop().unwrap();
    assert_eq!(last.slot, free);
    assert_eq!(a.payload(&last), full);
    a.give(&landed);
    a.give(&[last]);
    // The slot is the next one taken: a cell with no payload sent from it
    // carries none of the cell that landed there.
    assert_eq!(a.control(ACK, 6, 61), free);
    a.turned();
    padded(lengths.len(), &[]);
    assert_eq!(a.pool.dirty(free), HEADER);
    assert_eq!(a.turned().0.completed, 1);
    assert_eq!(a.pool.take_clean(), Some(free));
    a.pool.give(&[free]);
    let (_, cells) = b.turned();
    assert_eq!(cells.len(), 1);
    b.give(&cells);
    a.close();
    b.close();
}

/// A link works over any pool whose slots hold a cell, and over none whose
/// slots do not: EINVAL, with nothing posted and nothing taken.
#[test]
fn a_link_needs_slots_that_hold_a_cell() {
    let (wire, [first, _second]) = Wire::pair(KEY, ENTRIES);
    let mut short = End::new(first, CELL - 1, 64, true);
    assert_eq!(short.start(), Err(libc::EINVAL));
    assert_eq!(short.turn(), (Err(libc::EINVAL), vec![]));
    assert_eq!((wire.posted(0), short.pool.free()), ((0, 0), 64));
    // Slots of a cell's exact length, and far longer ones.
    for slot_bytes in [CELL, 1 << 20] {
        let (wire, [first, second]) = Wire::pair(KEY, ENTRIES);
        let mut a = End::new(first, slot_bytes, 64, true);
        let mut b = End::new(second, SLOT, 64, false);
        assert_eq!((a.start(), b.start()), (Ok(()), Ok(())));
        let sent = record(&wire);
        a.data(5, 0, &pattern(0, 9));
        a.turned();
        let (_, cells) = b.turned();
        assert_eq!(b.payload(&cells[0]), pattern(0, 9));
        b.give(&cells);
        let sent = sent.lock().unwrap();
        assert_eq!(sent[0].len(), CELL);
        assert!(sent[0][HEADER + 9..].iter().all(|&byte| byte == 0));
        drop(sent);
        b.data(6, 0, &pattern(1, PAYLOAD));
        b.turned();
        let (_, cells) = a.turned();
        assert_eq!(a.payload(&cells[0]), pattern(1, PAYLOAD));
        a.give(&cells);
        a.close();
        b.close();
    }
}

/// Dropping a request's DATA takes the cells that wait and gives their
/// slots back: other requests' cells and control cells stay, in order, and
/// a cell already posted stays in flight.
#[test]
fn dropped_data_leaves_what_is_posted_and_other_requests() {
    const SLOTS: u16 = 136;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let idle = a.pool.free();
    for (request, sequence) in [(5, 0), (6, 0), (5, 1), (5, 2), (6, 1)] {
        a.data(request, sequence, &pattern(sequence, 8));
    }
    a.control(ACK, 5, 9);
    assert_eq!(a.pool.free(), idle - 6);
    assert_eq!(a.link.drop_data(CHANNEL, 5, &a.pool), 3);
    assert_eq!(a.link.drop_data(CHANNEL, 7, &a.pool), 0);
    assert_eq!((a.link.unsent(), a.pool.free()), (3, idle - 3));
    a.turned();
    let (_, cells) = b.turned();
    let seen: Vec<_> = cells
        .iter()
        .map(|cell| (cell.header.kind, cell.header.request, cell.header.sequence))
        .collect();
    assert_eq!(seen, [(ACK, 5, 9), (DATA, 6, 0), (DATA, 6, 1)]);
    b.give(&cells);
    assert_eq!(a.turned().0.completed, 3);

    // 50 cells queued: 48 are posted, and only the two that wait drop.
    for sequence in 0..50 {
        a.data(8, sequence, &pattern(sequence, 8));
    }
    a.turned();
    assert_eq!((a.link.in_flight() as usize, a.link.unsent()), (SENDS, 2));
    assert_eq!(a.link.drop_data(CHANNEL, 8, &a.pool), 2);
    assert_eq!((a.link.in_flight() as usize, a.link.unsent()), (SENDS, 0));
    let (turn, cells) = b.turned();
    assert_eq!(turn.landed as usize, SENDS);
    b.give(&cells);
    assert_eq!(a.turned().0.completed as usize, SENDS);
    assert_eq!(a.pool.free(), idle);
    a.close();
    b.close();
}

/// The cells of the channels a queue pair carries share its queues: they
/// land in the order they were posted, counted as one run, control cells of
/// either channel ahead of waiting DATA of either. Two channels' requests
/// with one ID are told apart in what the link owes and in what it drops.
#[test]
fn channels_share_a_link() {
    const SLOTS: u16 = 136;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let idle = a.pool.free();
    for sequence in 0..2 {
        a.data_on(CHANNEL, 5, sequence, &pattern(sequence, 8));
        a.data_on(OTHER, 5, sequence, &pattern(sequence + 2, 8));
    }
    a.control_on(OTHER, ACK, 5, 3);
    let owed = |end: &End| [CHANNEL, OTHER, OTHER + 1].map(|channel| end.link.owed(channel, 5));
    assert_eq!(owed(&a), [2, 3, 0]);
    a.turned();
    assert_eq!(owed(&a), [2, 3, 0]);
    let (_, cells) = b.turned();
    let seen: Vec<_> = cells
        .iter()
        .map(|cell| (cell.header.channel, cell.header.kind, cell.header.sequence))
        .collect();
    assert_eq!(
        seen,
        [
            (OTHER, ACK, 3),
            (CHANNEL, DATA, 0),
            (OTHER, DATA, 0),
            (CHANNEL, DATA, 1),
            (OTHER, DATA, 1),
        ]
    );
    for (index, cell) in cells.iter().enumerate() {
        assert_eq!(cell.header.link_sequence, index as u32 + 1);
    }
    assert_eq!(b.payload(&cells[2]), pattern(2, 8));
    b.give(&cells);
    assert_eq!(a.turned().0.completed, 5);
    assert_eq!(owed(&a), [0, 0, 0]);

    // The same request ID on both channels: one channel's DATA drops.
    for sequence in 0..3 {
        a.data_on(CHANNEL, 6, sequence, &pattern(sequence, 8));
        a.data_on(OTHER, 6, sequence, &pattern(sequence, 8));
    }
    assert_eq!(a.link.drop_data(OTHER, 6, &a.pool), 3);
    assert_eq!((a.link.owed(CHANNEL, 6), a.link.owed(OTHER, 6)), (3, 0));
    assert_eq!((a.link.unsent(), a.pool.free()), (3, idle - 3));
    a.turned();
    let (_, cells) = b.turned();
    assert!(cells.iter().all(|cell| cell.header.channel == CHANNEL));
    assert_eq!(cells.len(), 3);
    b.give(&cells);
    assert_eq!(a.turned().0.completed, 3);
    a.close();
    b.close();
}

/// Dropping a channel takes its cells that wait, control and DATA, and
/// gives their slots back: the other channel's cells stay, in order, and a
/// cell already posted stays in flight.
#[test]
fn a_dropped_channel_leaves_what_is_posted_and_other_channels() {
    const SLOTS: u16 = 136;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let idle = a.pool.free();
    // The SEND depth of one channel's DATA is posted; two more cells wait.
    for sequence in 0..SENDS as u64 + 2 {
        a.data_on(OTHER, 8, sequence, &pattern(sequence, 8));
    }
    a.turned();
    assert_eq!((a.link.in_flight() as usize, a.link.unsent()), (SENDS, 2));
    a.control_on(OTHER, ACK, 4, 1);
    a.control_on(CHANNEL, ACK, 4, 2);
    a.data_on(CHANNEL, 5, 0, &pattern(0, 8));
    a.control_on(OTHER, FINAL, 4, 0);
    assert_eq!(a.pool.free(), idle - SENDS - 6);
    assert_eq!(a.link.drop_channel(OTHER, &a.pool), 4);
    assert_eq!(a.link.drop_channel(OTHER + 1, &a.pool), 0);
    assert_eq!((a.link.in_flight() as usize, a.link.unsent()), (SENDS, 2));
    assert_eq!(a.pool.free(), idle - SENDS - 2);
    assert_eq!(a.link.owed(OTHER, 8), SENDS);
    let (turn, cells) = b.turned();
    assert_eq!(turn.landed as usize, SENDS);
    assert!(cells.iter().all(|cell| cell.header.channel == OTHER));
    b.give(&cells);
    assert_eq!(a.turned().0.completed as usize, SENDS);
    let (_, cells) = b.turned();
    let seen: Vec<_> = cells
        .iter()
        .map(|cell| (cell.header.channel, cell.header.kind, cell.header.sequence))
        .collect();
    assert_eq!(seen, [(CHANNEL, ACK, 2), (CHANNEL, DATA, 0)]);
    assert_eq!(cells[0].header.link_sequence, SENDS as u32 + 1);
    b.give(&cells);
    assert_eq!(a.turned().0.completed, 2);
    assert_eq!(a.pool.free(), idle);
    a.close();
    b.close();
}

/// The two halves of a turn are a turn: `collect` takes what completed and
/// what landed and posts no queued cell, and `post` posts what waits, a
/// cell queued between them too.
#[test]
fn a_turn_is_its_two_halves() {
    const SLOTS: u16 = 72;
    let (wire, mut a, mut b) = pair(SLOTS);
    a.data(5, 0, &pattern(0, 8));
    a.turned();
    b.data(6, 0, &pattern(1, 8));
    // SAFETY: as in End::start().
    let r = unsafe { verbs::Runtime::direct(&b.context) };
    let mut cells = Vec::new();
    let turn = b.link.collect(&r, &b.pool, &mut |cell| {
        cells.push(cell);
        true
    });
    assert_eq!(
        turn,
        Ok(Turn {
            landed: 1,
            completed: 0
        })
    );
    assert_eq!((b.link.unsent(), b.link.in_flight()), (1, 0));
    assert_eq!(wire.posted(1), (0, RECEIVES));
    b.control(ACK, 5, 1);
    assert_eq!(b.link.post(&r, &b.pool), Ok(()));
    assert_eq!((b.link.unsent(), b.link.in_flight()), (0, 2));
    b.give(&cells);
    let (turn, cells) = a.turned();
    assert_eq!((turn.landed, turn.completed), (2, 1));
    assert_eq!((cells[0].header.kind, cells[1].header.kind), (ACK, DATA));
    a.give(&cells);
    assert_eq!(b.turned().0.completed, 2);
    a.close();
    b.close();
}

/// A fenced lane refuses each post with ENOTCONN, which retires the link:
/// the slots it took for the refused posts are back in the pool, and a
/// queued cell stays the link's.
#[test]
fn a_refused_post_retires_the_link() {
    const SLOTS: u16 = 72;
    let (wire, [first, second]) = Wire::pair(KEY, ENTRIES);
    let mut a = End::new(first, SLOT, SLOTS, true);
    a.device.fence.set();
    assert_eq!(a.start(), Err(libc::ENOTCONN));
    assert_eq!(a.turn(), (Err(libc::ENOTCONN), vec![]));
    assert_eq!((wire.posted(0), a.pool.free()), ((0, 0), SLOTS as usize));
    a.close();

    let mut b = End::new(second, SLOT, SLOTS, false);
    assert_eq!(b.start(), Ok(()));
    b.data(5, 0, &pattern(0, 8));
    b.device.fence.set();
    assert_eq!(b.turn(), (Err(libc::ENOTCONN), vec![]));
    assert_eq!((b.link.unsent(), b.link.in_flight()), (1, 0));
    assert_eq!(b.link.sent, 0);
    assert_eq!(wire.posted(1), (0, RECEIVES));
    assert_eq!(b.pool.free(), SLOTS as usize - RECEIVES - 1);
    b.close();
}

/// With SENDs in flight a link says when they can all have crossed: no
/// sooner than their bytes at the link's rate after they were posted. With
/// none in flight it says nothing.
#[test]
fn a_link_says_when_its_sends_can_have_crossed() {
    const SLOTS: u16 = 72;
    let (wire, mut a, mut b) = pair(SLOTS);
    assert_eq!(a.link.crossed(), None);
    wire.tap(|_, _| Fate::Hold);
    for sequence in 0..4 {
        a.data(5, sequence, &pattern(sequence, 8));
    }
    let before = Instant::now();
    a.turned();
    let after = Instant::now();
    let crossed = a.link.crossed().unwrap();
    let bytes = 4 * CELL as u64;
    assert!(pace::crossed(before, bytes) <= crossed && crossed <= pace::crossed(after, bytes));
    // More cells cross after those in flight.
    a.data(5, 4, &pattern(4, 8));
    a.turned();
    assert!(a.link.crossed().unwrap() >= pace::crossed(crossed, CELL as u64));
    wire.release();
    assert_eq!(a.turned().0.completed, 5);
    assert_eq!(a.link.crossed(), None);
    let (_, cells) = b.turned();
    assert_eq!(cells.len(), 5);
    b.give(&cells);
    a.close();
    b.close();
}

/// A link says where each of its DATA cells stands for an answer of the
/// peer's: none before its post, while it waits; no sooner than its own
/// crossing and one cell back while its SEND is in flight, the newest one's
/// floor being the link's `crossed`; and at any moment once it completed.
/// A control cell is never the cell asked for, nor is another channel's.
#[test]
fn a_link_says_where_each_of_its_data_cells_stands() {
    const SLOTS: u16 = 72;
    let (wire, mut a, mut b) = pair(SLOTS);
    // One cell's crossing.
    let now = Instant::now();
    let c = pace::crossed(now, CELL as u64) - now;
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    for sequence in 0..3 {
        a.data(5, sequence, &pattern(sequence, 8));
    }
    // A FINAL's sequence is 0, as a first DATA cell's is.
    a.control(FINAL, 6, 0);
    assert_eq!(a.link.answer(CHANNEL, 5, 0), Answer::Unsent);
    a.turned();
    // The FINAL went first, then the three DATA cells.
    let x = a.link.crossed().unwrap();
    assert_eq!(a.link.answer(CHANNEL, 5, 0), Answer::Lands(x - c));
    assert_eq!(a.link.answer(CHANNEL, 5, 2), Answer::Lands(x + c));
    assert_eq!(a.link.answer(CHANNEL, 6, 0), Answer::Crossed, "a FINAL");
    assert_eq!(a.link.answer(OTHER, 5, 0), Answer::Crossed);
    assert_eq!(a.link.answer(CHANNEL, 5, 3), Answer::Crossed);
    // A cell posted later crosses after them.
    a.data(5, 3, &pattern(3, 8));
    a.turned();
    let later = a.link.crossed().unwrap();
    assert_eq!(a.link.answer(CHANNEL, 5, 3), Answer::Lands(later + c));
    assert_eq!(a.link.answer(CHANNEL, 5, 0), Answer::Lands(x - c));
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    assert_eq!(a.turned().0.completed, 5);
    assert_eq!(a.link.answer(CHANNEL, 5, 0), Answer::Crossed);
    // The same cell sent again.
    a.data(5, 1, &pattern(1, 8));
    assert_eq!(a.link.answer(CHANNEL, 5, 1), Answer::Unsent);
    a.turned();
    let again = a.link.crossed().unwrap();
    assert_eq!(a.link.answer(CHANNEL, 5, 1), Answer::Lands(again + c));
    let (_, cells) = b.turned();
    assert_eq!(cells.len(), 6);
    b.give(&cells);
    assert_eq!(a.turned().0.completed, 1);
    a.close();
    b.close();
}

/// A turn whose poll found no cell puts the peer's next one no sooner than
/// that poll began, and the nth no sooner than the crossing of n - 1 cells
/// after it. Before its first turn a link says nothing of the peer's cells.
#[test]
fn the_next_cell_lands_no_sooner_than_the_poll_that_missed_it() {
    const SLOTS: u16 = 72;
    let (_wire, mut a, b) = pair(SLOTS);
    assert_eq!(a.link.landing(1), None);
    for _ in 0..2 {
        let before = Instant::now();
        assert_eq!(a.turned(), (Turn::default(), vec![]));
        let after = Instant::now();
        for n in [1, 2, 16, 60] {
            let behind = (n - 1) * CELL as u64;
            let landing = a.link.landing(n).unwrap();
            assert!(pace::crossed(before, behind) <= landing, "cell {n}");
            assert!(landing <= pace::crossed(after, behind), "cell {n}");
        }
    }
    assert_eq!(a.link.posted(), RECEIVES);
    a.close();
    b.close();
}

/// The cells a poll found landed after the poll before it began, in order
/// and at most at the link's rate: the peer's next cell lands no sooner
/// than their crossing after that poll, when that is later than the poll
/// that found them.
#[test]
fn cells_that_landed_raise_the_floor_by_their_crossing() {
    use std::time::Duration;
    const SLOTS: u16 = 72;
    let start = Instant::now();
    let polled = start + Duration::from_micros(10);
    let crossing = |cells: u64| pace::crossed(start, cells * CELL as u64);
    assert_eq!(floor(polled, None, 5), polled);
    assert_eq!(floor(polled, Some(start), 0), polled);
    // One cell crosses in less than the 10 us between the two polls, and
    // three take longer.
    assert_eq!(floor(polled, Some(start), 1), polled);
    assert_eq!(floor(polled, Some(start), 3), crossing(3));
    assert_eq!(floor(polled, Some(start), 60), crossing(60));

    // On the wire, where the polls' times are known within bounds.
    let (_wire, mut a, mut b) = pair(SLOTS);
    let first = Instant::now();
    a.turned();
    let first_ended = Instant::now();
    for sequence in 0..3 {
        b.data(5, sequence, &pattern(sequence, 8));
    }
    b.turned();
    let second = Instant::now();
    let (turn, cells) = a.turned();
    let second_ended = Instant::now();
    assert_eq!(turn.landed, 3);
    let three = 3 * CELL as u64;
    let low = second.max(pace::crossed(first, three));
    let high = second_ended.max(pace::crossed(first_ended, three));
    let landing = a.link.landing(2).unwrap();
    assert!(pace::crossed(low, CELL as u64) <= landing);
    assert!(landing <= pace::crossed(high, CELL as u64));
    a.give(&cells);
    assert_eq!(b.turned().0.completed, 3);
    a.close();
    b.close();
}

/// One completion as a scripted poll writes it: (status, opcode, work ID,
/// length).
type Record = (u32, u32, u64, u32);
thread_local! {
    /// What the next poll of a scripted device's send queue returns, and of
    /// its receive queue: records, or None for a failed poll.
    static SCRIPT: RefCell<[Option<Option<Vec<Record>>>; 2]> = const { RefCell::new([None, None]) };
}
/// Scripts the next poll of the send queue, or of the receive queue.
fn script(send: bool, polled: Option<Vec<Record>>) {
    SCRIPT.with_borrow_mut(|script| script[usize::from(!send)] = Some(polled));
}
unsafe extern "C" fn accept_send(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    0
}
unsafe extern "C" fn accept_receive(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    0
}
unsafe extern "C" fn scripted_poll(
    cq: *mut ibv::ibv_cq,
    limit: c_int,
    records: *mut ibv::ibv_wc,
) -> c_int {
    // SAFETY: a device's completion queue, which points back at it.
    let send = unsafe { ptr::eq(cq, &Device::of((*cq).cq_context).send) };
    let polled = SCRIPT.with_borrow_mut(|script| script[usize::from(!send)].take());
    match polled {
        None => 0,
        Some(None) => -1,
        Some(Some(found)) => {
            assert!(found.len() <= limit as usize);
            for (index, &(status, opcode, id, length)) in found.iter().enumerate() {
                // SAFETY: one of the caller's `limit` records.
                unsafe { fake::complete(records, index, status, opcode, id, length) };
            }
            found.len() as c_int
        }
    }
}
/// A started link on a device with no wire, which takes every post.
fn scripted() -> End {
    let device = Device::new(accept_send, accept_receive, scripted_poll, KEY);
    let mut end = End::new(device, SLOT, 72, true);
    assert_eq!(end.start(), Ok(()));
    end
}

/// A completion the link does not await retires it with EPROTO and fences
/// the lane: a receive that failed, one of another length, one that names
/// no posted receive, a SEND that failed, and one that names no SEND in
/// flight. The slots of the SENDs that completed before it are back in the
/// pool.
#[test]
fn a_completion_the_link_does_not_await_retires_it() {
    const OK: u32 = ibv::IBV_WC_SUCCESS;
    const RECV: u32 = ibv::IBV_WC_RECV;
    const SEND: u32 = ibv::IBV_WC_SEND;
    const WHOLE: u32 = CELL as u32;
    let free = RECEIVES as u64;
    let receives: [(&str, Record); 6] = [
        ("flushed", (ibv::IBV_WC_WR_FLUSH_ERR, RECV, 0, WHOLE)),
        ("short", (OK, RECV, 0, WHOLE - 1)),
        ("long", (OK, RECV, 0, WHOLE + 1)),
        ("a SEND's", (OK, SEND, 0, WHOLE)),
        ("not posted", (OK, RECV, free, WHOLE)),
        ("past a slot index", (OK, RECV, 1 << 16, WHOLE)),
    ];
    // The cell every case finds in the slot its completion names: the
    // peer's first, which lands when its completion is the awaited one.
    let ack = cell::Header {
        kind: ACK,
        channel: CHANNEL,
        request: 5,
        sequence: 1,
        ..cell::Header::default()
    };
    let arrived = |end: &End| {
        for slot in [0, free as u16] {
            // SAFETY: the header's place in a slot of the live slab, which
            // nothing else reads or writes.
            let place = unsafe { &mut *end.pool.at(slot).cast::<[u8; HEADER]>() };
            ack.seal(1, place, crc::checksum);
        }
    };
    let mut end = scripted();
    arrived(&end);
    script(false, Some(vec![(OK, RECV, 0, WHOLE)]));
    let (turn, cells) = end.turned();
    assert_eq!((turn.landed, cells.len(), cells[0].slot), (1, 1, 0));
    assert_eq!(cells[0].header.link_sequence, 1);
    end.give(&cells);
    end.close();
    for (name, record) in receives {
        let mut end = scripted();
        arrived(&end);
        script(false, Some(vec![record]));
        assert_eq!(end.turn(), (Err(libc::EPROTO), vec![]), "{name}");
        assert!(end.fenced(), "{name}");
        assert_eq!(end.turn(), (Err(libc::EPROTO), vec![]), "{name}");
        assert_eq!(end.link.receives.len(), RECEIVES, "{name}");
        end.close();
    }
    let sends: [(&str, Vec<Record>, usize); 4] = [
        ("failed", vec![(ibv::IBV_WC_LOC_LEN_ERR, SEND, free, 0)], 0),
        ("a receive's", vec![(OK, RECV, free, 0)], 0),
        ("not in flight", vec![(OK, SEND, free + 2, 0)], 0),
        (
            "twice",
            vec![(OK, SEND, free + 1, 0), (OK, SEND, free + 1, 0)],
            1,
        ),
    ];
    for (name, records, completed) in sends {
        let mut end = scripted();
        let idle = end.pool.free();
        for sequence in 0..2 {
            end.data(5, sequence, &pattern(sequence, 8));
        }
        assert_eq!(end.turned(), (Turn::default(), vec![]), "{name}");
        assert_eq!(end.link.in_flight(), 2, "{name}");
        script(true, Some(records));
        assert_eq!(end.turn(), (Err(libc::EPROTO), vec![]), "{name}");
        assert!(end.fenced(), "{name}");
        assert_eq!(end.link.in_flight() as usize, 2 - completed, "{name}");
        assert_eq!(end.pool.free(), idle - 2 + completed, "{name}");
        end.close();
    }
}

/// SENDs complete in any order, each by its slot, and a failed poll of
/// either queue fences the lane and retires the link with EIO.
#[test]
fn completions_are_taken_by_slot_and_a_failed_poll_retires_the_link() {
    const OK: u32 = ibv::IBV_WC_SUCCESS;
    const SEND: u32 = ibv::IBV_WC_SEND;
    let free = RECEIVES as u64;
    let mut end = scripted();
    let idle = end.pool.free();
    for sequence in 0..3 {
        end.data(5, sequence, &pattern(sequence, 8));
    }
    end.turned();
    script(
        true,
        Some(vec![(OK, SEND, free + 2, 0), (OK, SEND, free, 0)]),
    );
    assert_eq!(end.turned().0.completed, 2);
    assert_eq!((end.link.in_flight(), end.pool.free()), (1, idle - 1));
    let left = end
        .link
        .sends
        .front()
        .map(|sent| (sent.slot, sent.channel, sent.request));
    assert_eq!(left, Some((free as u16 + 1, CHANNEL, 5)));
    end.close();
    for send in [true, false] {
        let mut end = scripted();
        script(send, None);
        assert_eq!(end.turn(), (Err(libc::EIO), vec![]));
        assert!(end.fenced());
        assert_eq!(end.turn(), (Err(libc::EIO), vec![]));
        end.close();
    }
}

/// Completed control SENDs move into the pool's clean sub-pool and remain
/// clean across subsequent DATA SENDs and receive replenishments; empty
/// completion polls (`done == 0`) leave the pool untouched.
#[test]
fn control_cells_stay_clean_across_data_and_receives() {
    const SLOTS: u16 = 136;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let idle = a.pool.free();
    // Empty turn (`done == 0`): pool stays untouched.
    assert_eq!(a.turned(), (Turn::default(), vec![]));
    assert_eq!(a.pool.free(), idle);
    assert_eq!(a.pool.take_clean(), None);

    // Send one control ACK: zeroes slot, completes into clean sub-pool.
    let control_slot = a.control(ACK, 5, 1);
    a.turned();
    assert_eq!(a.turned().0.completed, 1);
    assert_eq!(a.pool.dirty(control_slot), HEADER);
    let (_, landed) = b.turned();
    assert_eq!(landed.len(), 1);
    b.give(&landed);

    // Send DATA cells and receive full cells from peer: general slots are
    // used while `control_slot` stays clean in the sub-pool.
    let full = vec![0x5a; PAYLOAD];
    for seq in 0..4 {
        let data_slot = a.data(6, seq, &full);
        assert_ne!(data_slot, control_slot);
        b.data(7, seq, &full);
    }
    a.turned();
    let (_, b_cells) = b.turned();
    assert_eq!(b_cells.len(), 4);
    b.give(&b_cells);
    let (a_turn, a_cells) = a.turned();
    assert_eq!((a_turn.completed, a_turn.landed), (4, 4));
    assert!(a_cells.iter().all(|cell| cell.slot != control_slot));
    a.give(&a_cells);
    assert_eq!(b.turned().0.completed, 4);

    // `control_slot` is still immediately available and clean.
    assert_eq!(a.pool.dirty(control_slot), HEADER);
    assert_eq!(a.pool.take_clean(), Some(control_slot));
    a.pool.give(&[control_slot]);
    assert_eq!(a.pool.free(), idle);
    a.close();
    b.close();
}
