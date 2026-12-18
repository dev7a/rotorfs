//! Two lanes on the two ends of a made-up wire (ibv_fake.rs), each over its
//! own pool and slab, with scripted channels: which channel a cell reaches,
//! what closes one channel and what retires the link, control cells ahead
//! of DATA, the channels' turns, the channel the pool had no slot for, the
//! channel fed before a turn's landing, and where every slot ends up. One
//! thread turns both lanes, so every case runs the same way each time. End
//! 0 posts as a client lane does, on its owner's view, and end 1 as a share
//! server lane does, on its own queue.
use super::*;
use crate::{
    crc,
    ibv::fake::{Device, Fate, Wire},
    pace, queue, resources,
};
use std::{os::fd::OwnedFd, ptr, slice, sync::Mutex};

const KEY: u32 = 0x77;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
const DATA: u32 = protocol::TLShareCellKindData;
const ACK: u32 = protocol::TLShareCellKindAck;
const FINAL: u32 = protocol::TLShareCellKindFinal;
/// The request every scripted cell belongs to.
const REQUEST: u64 = 5;
/// The bytes of a scripted DATA cell's payload.
const BYTES: usize = 24;

/// What a scripted channel is told to do, and what happened to it.
#[derive(Default)]
struct Script {
    /// The DATA cells still to queue, and the sequence of the next one.
    data: u64,
    next: u64,
    /// The control cells still to queue, oldest first: (kind, sequence).
    control: VecDeque<(u32, u64)>,
    /// The number the channel writes into its headers, when not its own.
    claims: Option<u32>,
    /// With no room left, the channel offers one more DATA cell.
    greedy: bool,
    /// The sequence of the DATA cell whose landing fails, and with what.
    refuses: Option<(u64, c_int)>,
    /// The channel is a mounted folder's (`hands`), whatever it keeps now.
    folder: bool,
    /// The channel keeps the slot of each DATA cell it takes (`kept`), as a
    /// mounted folder's does, and the slots it keeps, in their order. The
    /// last landing kept its slot.
    keeps: bool,
    holds: Vec<u16>,
    kept: bool,
    /// The read end of the pipe the channel leaves with its slots when it
    /// closes (`forsake`), whose other end stands for the folder's
    /// extension.
    token: Option<OwnedFd>,
    /// The channel asks the lane to close it, once it queued what it has:
    /// with what.
    closes: Option<c_int>,
    /// The channel asked the lane to close it.
    asked: bool,
    /// The channel drops its DATA that waits, once: how many cells went.
    drops: bool,
    dropped: usize,
    /// What the link owed the channel's request at each call of `feed`.
    owed: Vec<usize>,
    /// The DATA cells each call of `feed` queued.
    fed: Vec<usize>,
    /// The calls of `feed` in which the pool had no slot, and the DATA
    /// cells the outbox did not take.
    missed: usize,
    refused: usize,
    /// The cells that landed: (kind, sequence).
    landed: Vec<(u32, u64)>,
    /// Every call of `end`.
    ended: Vec<(c_int, bool)>,
    /// What the channel answers `busy`.
    busy: bool,
    /// Why the channel needs its link's thread to poll (`need`): no cause
    /// when it does not.
    polls: Hold,
    /// Otherwise, the channel listens for a cell that may land at any
    /// moment (`need`).
    listens: bool,
    /// Otherwise, the peer's cells to the next one the channel must take
    /// at once (`need`).
    cells: Option<u64>,
    /// Otherwise, the DATA cell of its own whose answer the channel must
    /// take at once (`need`).
    answer: Option<u64>,
    /// SEND completions this channel waits for before refilling (`refill`).
    refill: Option<usize>,
    /// The channel's peer handed it something, which the lane feeds it
    /// first in its next turn for (`pending`). Each call of `feed` clears
    /// it.
    pending: bool,
    /// How many cells had landed at the channel's end when each call of
    /// `feed` began, and when it began.
    seen: Vec<usize>,
    fed_at: Vec<Instant>,
}
/// The cells that landed at one end, in order: (channel, kind, sequence).
type Log = Arc<Mutex<Vec<(u32, u32, u64)>>>;
struct Scripted {
    number: u32,
    script: Arc<Mutex<Script>>,
    log: Log,
}
/// The payload of DATA cell `sequence` of `channel`.
fn pattern(channel: u32, sequence: u64) -> [u8; BYTES] {
    std::array::from_fn(|index| (index as u64 * 31 + sequence * 7 + u64::from(channel)) as u8)
}
impl Channel for Scripted {
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        let mut script = self.script.lock().unwrap();
        assert!(script.ended.is_empty(), "a cell for a channel that ended");
        let header = cell.header;
        assert_eq!(header.channel, self.number);
        // SAFETY: the cell landed whole in this slot of the live slab,
        // which nothing writes during the call.
        let payload = unsafe {
            slice::from_raw_parts(pool.at(cell.slot).add(HEADER), header.payload as usize)
        };
        assert!(header.intact(payload, crc::checksum));
        if header.kind == DATA {
            assert_eq!(payload, pattern(self.number, header.sequence));
            if let Some((_, code)) = script.refuses.filter(|&(at, _)| at == header.sequence) {
                return Err(code);
            }
            if script.keeps {
                script.holds.push(cell.slot);
                script.kept = true;
            }
        }
        script.landed.push((header.kind, header.sequence));
        let mut log = self.log.lock().unwrap();
        log.push((header.channel, header.kind, header.sequence));
        Ok(())
    }
    fn kept(&mut self) -> bool {
        std::mem::take(&mut self.script.lock().unwrap().kept)
    }
    fn hands(&self) -> bool {
        let script = self.script.lock().unwrap();
        script.folder || script.keeps
    }
    fn forsake(&mut self) -> Forsaken {
        let mut script = self.script.lock().unwrap();
        Forsaken {
            slots: std::mem::take(&mut script.holds),
            held: script.token.take(),
        }
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let mut script = self.script.lock().unwrap();
        assert!(script.ended.is_empty(), "a channel that ended is fed");
        assert!(!script.asked, "a channel that asked to close is fed");
        assert_eq!(out.channel(), self.number);
        let channel = script.claims.unwrap_or(self.number);
        script.pending = false;
        // The script, then the log, as `land` locks them.
        let seen = self.log.lock().unwrap().len();
        script.seen.push(seen);
        script.fed_at.push(Instant::now());
        script.owed.push(out.owed(REQUEST));
        if std::mem::take(&mut script.drops) {
            script.dropped += out.drop_data(REQUEST);
        }
        let mut missed = false;
        // DATA first: only the link puts the control cells ahead of it.
        let mut queued = 0;
        while script.data != 0 && (out.room() != 0 || script.greedy) {
            let Some(slot) = out.take() else {
                missed = true;
                break;
            };
            let sequence = script.next;
            let payload = pattern(self.number, sequence);
            // SAFETY: a slot the channel holds, at least a cell long.
            unsafe { ptr::copy_nonoverlapping(payload.as_ptr(), pool.at(slot).add(HEADER), BYTES) };
            pool.mark(slot, pool.dirty(slot).max(HEADER + BYTES));
            let offset = sequence * PAYLOAD as u64;
            let header = cell::Header::data(
                channel,
                REQUEST,
                sequence,
                offset,
                &payload,
                false,
                crc::checksum,
            );
            if !out.data(slot, header) {
                pool.give(&[slot]);
                script.refused += 1;
                break;
            }
            script.data -= 1;
            script.next += 1;
            queued += 1;
        }
        script.fed.push(queued);
        while let Some(&(kind, sequence)) = script.control.front() {
            let Some(slot) = out.take() else {
                missed = true;
                break;
            };
            let header = cell::Header {
                kind,
                channel,
                request: REQUEST,
                sequence,
                ..cell::Header::default()
            };
            out.control(slot, header);
            script.control.pop_front();
        }
        script.missed += usize::from(missed);
        if let Some(code) = script.closes.take() {
            out.close(code);
            // The first code stands.
            out.close(libc::EIO);
            script.asked = true;
        }
    }
    fn end(&mut self, code: c_int, lost: bool) {
        self.script.lock().unwrap().ended.push((code, lost));
    }
    fn busy(&self) -> bool {
        self.script.lock().unwrap().busy
    }
    fn need(&self) -> Need {
        let script = self.script.lock().unwrap();
        if !script.polls.is_empty() {
            return Need::Poll(script.polls);
        }
        if script.listens {
            return Need::Listen;
        }
        match (script.cells, script.answer) {
            (Some(cells), _) => Need::Cells(cells),
            (None, Some(sequence)) => Need::Answer(Trigger {
                request: REQUEST,
                sequence,
            }),
            (None, None) => Need::Idle,
        }
    }
    fn pending(&self) -> bool {
        self.script.lock().unwrap().pending
    }
    fn refill(&self) -> Option<usize> {
        self.script.lock().unwrap().refill
    }
}

/// One end of the wire: its lane, over a pool of its own slab, and the
/// context its runtimes borrow. The fields drop in this order, so the
/// device leaves the wire before its slab goes.
struct End {
    lane: Lane,
    slots: u16,
    log: Log,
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
    /// A started lane on `device`, over `slots` slots.
    fn new(mut device: Box<Device>, slots: u16, client: bool) -> Self {
        // Zeroed, so the pages no cell uses are never touched.
        let mut slab = vec![0; SLOT * slots as usize];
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
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        };
        let pool = Pool::new(base, bytes, SLOT, slots).unwrap();
        let mut end = Self {
            lane: Lane::new(Arc::new(pool)),
            slots,
            log: Log::default(),
            context,
            client,
            _view: view,
            _queue: queue,
            device,
            _slab: slab,
        };
        assert_eq!(
            end.run(|lane, r| lane.start(r), |lane, r| lane.start(r)),
            Ok(())
        );
        end
    }
    /// Calls the lane with the end's runtime: a client lane's, or a share
    /// server lane's.
    fn run<T>(
        &mut self,
        client: impl FnOnce(&mut Lane, &verbs::Runtime<'_>) -> T,
        server: impl FnOnce(&mut Lane, &verbs::Runtime<'_, verbs::Direct>) -> T,
    ) -> T {
        // SAFETY: the device, its view, its queue and the slab outlive the
        // context, and this thread alone posts and polls them.
        unsafe {
            if self.client {
                client(&mut self.lane, &verbs::Runtime::new(&self.context))
            } else {
                server(&mut self.lane, &verbs::Runtime::direct(&self.context))
            }
        }
    }
    fn turn(&mut self) -> Result<Turn, c_int> {
        self.run(|lane, r| lane.turn(r), |lane, r| lane.turn(r))
    }
    /// A turn that must succeed: the cells that landed, and the SENDs that
    /// completed.
    fn turned(&mut self) -> (u32, u32) {
        let turn = self.turn().unwrap();
        (turn.landed, turn.completed)
    }
    fn retire(&mut self, code: c_int) -> c_int {
        self.run(
            |lane, r| lane.retire(r, code),
            |lane, r| lane.retire(r, code),
        )
    }
    /// A scripted channel, not yet attached, and its script.
    fn channel(&self, number: u32) -> (Box<dyn Channel>, Arc<Mutex<Script>>) {
        let script = Arc::new(Mutex::new(Script::default()));
        let channel = Scripted {
            number,
            script: Arc::clone(&script),
            log: Arc::clone(&self.log),
        };
        (Box::new(channel), script)
    }
    /// Opens scripted channel `number`: its script.
    fn open(&mut self, number: u32) -> Arc<Mutex<Script>> {
        let (channel, script) = self.channel(number);
        assert_eq!(self.lane.attach(number, channel), Ok(()));
        script
    }
    /// The cells that landed at this end since the last call.
    fn landed(&self) -> Vec<(u32, u32, u64)> {
        std::mem::take(&mut *self.log.lock().unwrap())
    }
    /// The (cells in flight, cells that wait) of the lane.
    fn sending(&self) -> (usize, usize) {
        (self.lane.in_flight() as usize, self.lane.unsent())
    }
    fn free(&self) -> usize {
        self.lane.pool().free()
    }
    /// The slots free while the lane is idle: all but its receives.
    fn idle(&self) -> usize {
        self.slots as usize - RECEIVES
    }
    fn fenced(&self) -> bool {
        self.device.fence.is_set()
    }
    /// Takes the end's device off the wire and releases its lane: every
    /// slot is then in the pool.
    fn release(self) {
        let Self {
            mut lane,
            slots,
            device,
            ..
        } = self;
        drop(device);
        // SAFETY: the queue pair's device is gone.
        unsafe { lane.release() };
        assert_eq!(lane.pool().free(), slots as usize);
        assert_eq!((lane.in_flight(), lane.unsent(), lane.open()), (0, 0, 0));
        assert!(lane.retired().is_some());
    }
}

/// A started lane at each end of a wire, each over `slots` slots.
fn pair(slots: u16) -> (Arc<Wire>, End, End) {
    let (wire, [first, second]) = Wire::pair(KEY, ENTRIES);
    let a = End::new(first, slots, true);
    let b = End::new(second, slots, false);
    (wire, a, b)
}
/// Tells a channel to queue `count` more DATA cells.
fn send(script: &Mutex<Script>, count: u64) {
    script.lock().unwrap().data += count;
}
/// Tells a channel to queue a control cell.
fn control(script: &Mutex<Script>, kind: u32, sequence: u64) {
    script.lock().unwrap().control.push_back((kind, sequence));
}
/// The cells that landed in a channel: (kind, sequence).
fn landed(script: &Mutex<Script>) -> Vec<(u32, u64)> {
    script.lock().unwrap().landed.clone()
}
fn ended(script: &Mutex<Script>) -> Vec<(c_int, bool)> {
    script.lock().unwrap().ended.clone()
}
/// DATA cells `sequences` as a channel's script records them.
fn data(sequences: std::ops::Range<u64>) -> Vec<(u32, u64)> {
    sequences.map(|sequence| (DATA, sequence)).collect()
}

/// A lane is its thread's alone, and moves to it whole.
#[test]
fn a_lane_moves_to_its_thread() {
    fn moves<T: Send>() {}
    moves::<Lane>();
}

/// A cell lands in the channel its header names, at either end, in the
/// order its channel queued it, and its slot is back in the pool when the
/// turn returns. A channel's cells carry its number whatever its headers
/// say. What a turn queues it posts.
#[test]
fn cells_reach_the_channel_their_header_names() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5, b8) = (b.open(3), b.open(5), b.open(8));
    assert_eq!((a.lane.open(), b.lane.open()), (2, 3));
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    assert_eq!(a.turned(), (0, 0));
    assert_eq!(a.sending(), (0, 0));

    send(&a3, 3);
    control(&a3, ACK, 9);
    send(&a5, 2);
    a5.lock().unwrap().claims = Some(3);
    send(&b5, 1);
    // One turn feeds the channels and posts what they queued.
    assert_eq!(a.turned(), (0, 0));
    assert_eq!((a.sending(), a.free()), ((6, 0), a.idle() - 6));
    assert_eq!(b.turned(), (6, 0));
    assert_eq!(b.sending(), (1, 0));
    // The landed cells' slots are back, and the receives are topped up.
    assert_eq!(b.free(), b.idle() - 1);
    let mut first = vec![(ACK, 9)];
    first.extend(data(0..3));
    assert_eq!(landed(&b3), first);
    assert_eq!(landed(&b5), data(0..2));
    assert_eq!(landed(&b8), []);
    assert_eq!(a.turned(), (1, 6));
    assert_eq!((landed(&a5), landed(&a3)), (data(0..1), vec![]));
    assert_eq!(b.turned(), (0, 1));
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    assert_eq!((a.lane.crossed(), a.lane.retired()), (None, None));
    assert!(!a.fenced() && !b.fenced());
    for script in [a3, a5, b3, b5, b8] {
        assert_eq!(ended(&script), []);
    }
    a.release();
    b.release();
}

/// A channel whose `land` fails closes alone: it ends with that error, not
/// as lost, its cells that wait are dropped and those in flight stay, and
/// the cells that land for it afterwards are dropped, in that turn and in
/// later ones. The link and the other channels go on, and the number stays
/// closed.
#[test]
fn a_failed_landing_closes_that_channel_alone() {
    const SLOTS: u16 = 200;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    b3.lock().unwrap().refuses = Some((1, libc::EBADMSG));
    // Channel 3 at end 1 has the SEND depth in flight, held on the wire,
    // and as much waits.
    wire.tap(|end, _| if end == 1 { Fate::Hold } else { Fate::Deliver });
    send(&b3, 200);
    for _ in 0..2 {
        b.turn().unwrap();
    }
    assert_eq!(b.sending(), (SENDS, WAITING));
    let queued = b3.lock().unwrap().next;
    let free = b.free();

    send(&a3, 4);
    send(&a5, 4);
    a.turn().unwrap();
    // Cell 1 of channel 3 fails: cells 2 and 3 land in the same turn.
    assert_eq!(b.turned().0, 8);
    assert_eq!(ended(&b3), [(libc::EBADMSG, false)]);
    assert_eq!(landed(&b3), data(0..1));
    assert_eq!((landed(&b5), ended(&b5)), (data(0..4), vec![]));
    assert_eq!((b.lane.open(), b.lane.retired()), (1, None));
    assert!(!b.fenced());
    // What waited is dropped, and what was posted is still in flight.
    assert_eq!(b.sending(), (SENDS, 0));
    assert_eq!(b.free(), free + WAITING);
    let (channel, _) = b.channel(3);
    assert_eq!(b.lane.attach(3, channel).err(), Some(libc::EEXIST));

    // Later cells for the closed channel are dropped, and channel 5 works.
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    send(&a3, 3);
    send(&a5, 2);
    send(&b5, 1);
    let mut turns = 0;
    while landed(&b5).len() < 6 || b.lane.in_flight() != 0 || a.lane.in_flight() != 0 {
        turns += 1;
        assert!(turns <= 16, "the lanes stopped");
        a.turn().unwrap();
        b.turn().unwrap();
    }
    assert_eq!(landed(&b3), data(0..1));
    assert_eq!(ended(&b3), [(libc::EBADMSG, false)]);
    assert_eq!(landed(&b5), data(0..6));
    // End 0 took every cell end 1 had posted on channel 3.
    assert_eq!(landed(&a3), data(0..queued - WAITING as u64));
    assert_eq!(landed(&a5), data(0..1));
    assert_eq!((ended(&a3), ended(&a5)), (vec![], vec![]));
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// A channel that asks to close while it queues cells closes alone: it is
/// fed no more, it ends with the first code it gave, not as lost, the cells
/// it queued in that call and before are dropped and those in flight stay,
/// and the cells that land for it afterwards are dropped. The link and the
/// other channels go on, in that turn's later rounds too, and the number
/// stays closed.
#[test]
fn a_channel_that_asks_to_close_closes_alone() {
    const SLOTS: u16 = 200;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    // Channel 3 at end 0 has two cells in flight, held on the wire.
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    send(&a3, 2);
    a.turn().unwrap();
    assert_eq!(a.sending(), (2, 0));
    wire.tap(|_, _| Fate::Deliver);

    // It queues four DATA cells and an ACK in the call that asks. Channel
    // 5 has more than a turn's cells, so the rounds go on after it asked.
    send(&a3, 4);
    control(&a3, ACK, 9);
    a3.lock().unwrap().closes = Some(libc::EPROTO);
    send(&a5, ROUND as u64 + 4);
    a.turn().unwrap();
    assert_eq!(ended(&a3), [(libc::EPROTO, false)]);
    // The first turn fed each channel in two rounds. This one feeds
    // channel 3 once, and channel 5 until it queues nothing.
    assert_eq!(a3.lock().unwrap().fed, [2, 0, 4]);
    assert_eq!(a5.lock().unwrap().fed, [0, 0, ROUND, 4, 0]);
    assert_eq!((a.lane.open(), a.lane.retired()), (1, None));
    assert!(!a.fenced());
    // What it queued is dropped, and what was posted is still in flight,
    // ahead of channel 5's cells.
    assert_eq!(a.sending(), (2 + ROUND + 4, 0));
    assert_eq!(a.free(), a.idle() - (2 + ROUND + 4));
    let (channel, _) = a.channel(3);
    assert_eq!(a.lane.attach(3, channel).err(), Some(libc::EEXIST));

    wire.release();
    assert_eq!(b.turned().0 as usize, 2 + ROUND + 4);
    assert_eq!(landed(&b3), data(0..2));
    assert_eq!(landed(&b5), data(0..ROUND as u64 + 4));

    // Later cells for the closed channel are dropped, and channel 5 works.
    send(&b3, 3);
    send(&b5, 2);
    send(&a5, 1);
    let mut turns = 0;
    while landed(&a5).len() < 2 || a.lane.in_flight() != 0 || b.lane.in_flight() != 0 {
        turns += 1;
        assert!(turns <= 16, "the lanes stopped");
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!((landed(&a3), landed(&a5)), (vec![], data(0..2)));
    assert_eq!(ended(&a3), [(libc::EPROTO, false)]);
    assert_eq!(landed(&b5), data(0..ROUND as u64 + 5));
    assert_eq!(
        (ended(&a5), ended(&b3), ended(&b5)),
        (vec![], vec![], vec![])
    );
    assert_eq!((a.lane.open(), b.lane.open()), (1, 2));
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// A cell for a channel that was never open on the link retires the link:
/// the cells before it reached their channels, the turn and every later
/// one fail with EPROTO, the lane is fenced, and every open channel ends
/// once, as lost. The sending end is not retired.
#[test]
fn a_cell_for_a_channel_never_opened_retires_the_link() {
    const SLOTS: u16 = 96;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a9) = (a.open(3), a.open(9));
    let (b3, b5) = (b.open(3), b.open(5));
    send(&a3, 2);
    send(&a9, 1);
    send(&b5, 1);
    a.turn().unwrap();
    assert_eq!(b.turn(), Err(libc::EPROTO));
    assert_eq!(landed(&b3), data(0..2));
    for script in [&b3, &b5] {
        assert_eq!(ended(script), [(libc::EPROTO, true)]);
    }
    assert!(b.fenced() && !a.fenced());
    assert_eq!((b.lane.open(), b.lane.retired()), (0, Some(libc::EPROTO)));
    // A retired lane posts nothing, feeds nothing and opens nothing.
    let posted = wire.posted(1);
    assert_eq!(b.turn(), Err(libc::EPROTO));
    assert_eq!(wire.posted(1), posted);
    let (channel, script) = b.channel(7);
    assert_eq!(b.lane.attach(7, channel).err(), Some(libc::EPROTO));
    assert_eq!(b.retire(libc::EIO), libc::EPROTO);
    for script in [&b3, &b5] {
        assert_eq!(ended(script), [(libc::EPROTO, true)]);
    }
    assert_eq!(ended(&script), []);
    assert_eq!(b5.lock().unwrap().data, 1);
    assert_eq!(a.turned(), (0, 3));
    assert_eq!((ended(&a3), ended(&a9)), (vec![], vec![]));
    a.release();
    b.release();
}

/// Control cells leave before DATA cells that wait, whichever channel
/// queued them and whenever, and they are taken while the link's queue is
/// at its bound, when no DATA is.
#[test]
fn control_cells_go_before_data() {
    const SLOTS: u16 = 240;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    b.open(3);
    b.open(5);
    // Channel 3 is fed first and queues its DATA first.
    send(&a3, 400);
    control(&a5, ACK, 4);
    control(&a5, FINAL, 0);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 0));
    assert_eq!(b.turned().0 as usize, SENDS);
    let cells = b.landed();
    assert_eq!(cells[..2], [(5, ACK, 4), (5, FINAL, 0)]);
    assert!(cells[2..].iter().all(|cell| (cell.0, cell.1) == (3, DATA)));

    // End 1 stops turning: end 0 fills the SEND depth and its queue.
    for _ in 0..4 {
        a.turn().unwrap();
    }
    assert_eq!(a.sending(), (SENDS, WAITING));
    let queued = a3.lock().unwrap().next;
    a.turn().unwrap();
    assert_eq!(a3.lock().unwrap().next, queued);
    // A control cell is still taken, and is the next cell posted: it lands
    // after the DATA that was in flight and before the DATA that waited.
    control(&a5, ACK, 7);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, WAITING + 1));
    b.turn().unwrap();
    a.turn().unwrap();
    b.turn().unwrap();
    let cells = b.landed();
    let waited = queued - WAITING as u64;
    let ack = cells.iter().position(|&cell| cell == (5, ACK, 7)).unwrap();
    assert_eq!(cells[ack - 1], (3, DATA, waited - 1));
    assert_eq!(cells[ack + 1], (3, DATA, waited));
    let mut turns = 0;
    while a.sending() != (0, 0) {
        turns += 1;
        assert!(turns <= 32, "the lanes stopped");
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!(a3.lock().unwrap().data, 0);
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// Three channels with 200 DATA cells each, and one with five: no call of
/// `feed` queues more than ROUND cells, the outbox takes none past that,
/// the channels' cells leave in turns, so that none is ever more than one
/// turn ahead of another that still has cells, and all of them arrive, in
/// order. The peer turns half as often, so the link's bound cuts turns
/// short.
#[test]
fn channels_take_turns_of_a_round() {
    const SLOTS: u16 = 240;
    const CELLS: u64 = 200;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let big = [2, 4, 6].map(|number| (number, a.open(number), b.open(number)));
    let (small, received) = (a.open(9), b.open(9));
    for (_, script, _) in &big {
        send(script, CELLS);
        script.lock().unwrap().greedy = true;
    }
    send(&small, 5);
    let mut turns = 0;
    while a.sending() != (0, 0)
        || big
            .iter()
            .any(|(_, script, _)| script.lock().unwrap().data != 0)
    {
        turns += 1;
        assert!(turns <= 128, "the lanes stopped");
        a.turn().unwrap();
        assert!(a.lane.unsent() <= WAITING);
        // After a turn, cells wait only behind a full SEND depth.
        assert!(a.lane.unsent() == 0 || a.lane.in_flight() as usize == SENDS);
        if turns % 2 == 0 {
            b.turn().unwrap();
        }
    }
    b.turn().unwrap();
    let mut cut = false;
    for (_, script, received) in &big {
        let script = script.lock().unwrap();
        assert!(script.fed.iter().all(|&queued| queued <= ROUND));
        assert_eq!(script.fed.iter().sum::<usize>() as u64, CELLS);
        assert!(script.refused != 0 && script.missed == 0);
        // A turn the bound cut short takes two calls.
        let calls = script.fed.iter().filter(|&&queued| queued != 0).count();
        cut |= calls > CELLS.div_ceil(ROUND as u64) as usize;
        assert_eq!(landed(received), data(0..CELLS));
    }
    assert!(cut, "the bound cut no turn short");
    assert_eq!(landed(&received), data(0..5));
    // The order the cells left in: at every point, two channels that both
    // have cells left are within one turn of each other.
    let mut counts = [0_u64; 3];
    for (channel, kind, sequence) in b.landed() {
        assert_eq!(kind, DATA);
        let Some(at) = big.iter().position(|(number, ..)| *number == channel) else {
            continue;
        };
        assert_eq!(sequence, counts[at]);
        counts[at] += 1;
        let left = counts.iter().filter(|&&count| count < CELLS);
        let (low, high) = left.fold((CELLS, 0), |(low, high), &count| {
            (low.min(count), high.max(count))
        });
        assert!(high <= low + ROUND as u64 || high == 0, "{counts:?}");
    }
    assert_eq!(counts, [CELLS; 3]);
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// The turn passes a channel with nothing to queue at no cost to the
/// others, and a turn the link's bound cut short goes on where it stopped:
/// the channel it stopped at is the first to queue DATA in the next round,
/// so two channels that fill the queue between them get the same share.
#[test]
fn a_turn_the_bound_cuts_short_goes_on_where_it_stopped() {
    const SLOTS: u16 = 240;
    let (_wire, mut a, b) = pair(SLOTS);
    let (idle, first, second) = (a.open(2), a.open(4), a.open(6));
    send(&first, 200);
    send(&second, 200);
    let fed = |script: &Mutex<Script>| std::mem::take(&mut script.lock().unwrap().fed);
    // Two rounds fill the queue: the second stops at channel 6.
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 0));
    assert_eq!(
        (fed(&idle), fed(&first), fed(&second)),
        (vec![0, 0], vec![16, 16], vec![16, 0])
    );
    // The SENDs completed, and the next rounds start at channel 6.
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 0));
    assert_eq!(
        (fed(&idle), fed(&first), fed(&second)),
        (vec![0, 0], vec![16, 0], vec![16, 16])
    );
    // The peer's receives are taken: 12 more cells are posted, and two
    // rounds fill the queue again. Then it has room for 12 cells, all of
    // them channel 6's, which is 12 cells into its turn.
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 36));
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, WAITING));
    assert_eq!(
        (fed(&first), fed(&second)),
        (vec![16, 16, 0], vec![16, 0, 12])
    );
    // With no room nothing is queued, and channel 6 keeps the rest of its
    // turn.
    a.turn().unwrap();
    assert_eq!((fed(&first), fed(&second)), (vec![0], vec![0]));
    let queued = |script: &Mutex<Script>| script.lock().unwrap().next;
    assert_eq!((queued(&first), queued(&second)), (80, 76));
    // Room again: channel 6 queues the four cells left of its turn, which
    // brings it level, then takes the next turn, since no other channel
    // is open.
    assert!(a.lane.detach(2).is_some());
    let waiting = a.lane.unsent();
    assert!(a.lane.detach(4).is_some());
    assert_eq!(waiting - a.lane.unsent(), 20);
    a.turn().unwrap();
    assert_eq!(fed(&second), [4, 16]);
    assert_eq!(a.sending(), (SENDS, WAITING));
    a.release();
    b.release();
}

/// A channel that finds no slot in the pool fails nothing and queues
/// nothing, and is fed before the others from then on: when a SEND
/// completes it takes the slot, ahead of channels with lower numbers that
/// found none after it and of the channel whose turn it is.
#[test]
fn a_channel_the_pool_had_no_slot_for_is_fed_first() {
    // One slot more than the receives.
    const SLOTS: u16 = RECEIVES as u16 + 1;
    let (wire, mut a, mut b) = pair(SLOTS);
    let scripts = [1, 2, 3].map(|number| a.open(number));
    for number in [1, 2, 3] {
        b.open(number);
    }
    let [first, second, third] = &scripts;
    wire.tap(|_, _| Fate::Hold);
    send(first, 1);
    a.turn().unwrap();
    assert_eq!((a.sending(), a.free()), ((1, 0), 0));
    // Channel 3 finds no slot, then channels 1 and 2 too.
    send(third, 1);
    a.turn().unwrap();
    assert_eq!(third.lock().unwrap().missed, 1);
    send(first, 1);
    send(second, 1);
    for turn in 1..=2 {
        a.turn().unwrap();
        let missed = scripts
            .each_ref()
            .map(|script| script.lock().unwrap().missed);
        assert_eq!(missed, [turn, turn, turn + 1]);
    }
    assert_eq!((a.sending(), a.lane.retired()), ((1, 0), None));
    for script in &scripts {
        assert_eq!(ended(script), []);
    }
    // Each completed SEND frees one slot, for the channel that has waited
    // longest.
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    for _ in 0..4 {
        a.turn().unwrap();
        b.turn().unwrap();
    }
    let order: Vec<_> = b.landed().iter().map(|cell| (cell.0, cell.2)).collect();
    assert_eq!(order, [(1, 0), (3, 0), (1, 1), (2, 0)]);
    assert_eq!(a.turned(), (0, 0));
    assert_eq!((a.sending(), a.free(), b.free()), ((0, 0), 1, 1));
    a.release();
    b.release();
}

/// A channel whose peer handed it something is fed at the start of the
/// turn, before the cells that landed reach any channel, and what it queued
/// leaves ahead of that landing; the turn then feeds it again with the
/// others, after the landing. A turn with nothing pending feeds no channel
/// before its landing.
#[test]
fn a_channel_with_something_pending_is_fed_before_its_link_lands() {
    const SLOTS: u16 = 96;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    // How many cells had landed at end 0 as each of channel 5's ACKs was
    // posted.
    let posted = Arc::new(Mutex::new(Vec::new()));
    let (log, tapped) = (Arc::clone(&a.log), Arc::clone(&posted));
    wire.tap(move |end, bytes| {
        let header = cell::Header::decode(bytes, crc::checksum).expect("a cell's header");
        if end == 0 && (header.channel, header.kind) == (5, ACK) {
            tapped.lock().unwrap().push(log.lock().unwrap().len());
        }
        Fate::Deliver
    });
    let seen = |script: &Mutex<Script>| script.lock().unwrap().seen.clone();
    send(&b3, 9);
    b.turn().unwrap();
    control(&a5, ACK, 1);
    a5.lock().unwrap().pending = true;
    assert_eq!(a.turned().0, 9);
    assert_eq!(*posted.lock().unwrap(), [0]);
    assert_eq!((seen(&a5), seen(&a3)), (vec![0, 9], vec![9]));
    send(&b3, 2);
    b.turn().unwrap();
    assert_eq!(a.turned().0, 2);
    assert_eq!((seen(&a5), seen(&a3)), (vec![0, 9, 11], vec![9, 11]));
    assert_eq!(landed(&b5), [(ACK, 1)]);
    assert_eq!(landed(&a3), data(0..11));
    b.turn().unwrap();
    a.turn().unwrap();
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// The turn's first step comes before the turn's poll, which reads the
/// clock after it: the earliest the peer's next cell can land is still that
/// poll's, here a link's first, and the cells after it follow at the link's
/// rate.
#[test]
fn a_turn_that_feeds_first_floors_at_the_poll_after_its_feed() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let a5 = a.open(5);
    let _b5 = b.open(5);
    control(&a5, ACK, 1);
    a5.lock().unwrap().pending = true;
    let before = Instant::now();
    a.turn().unwrap();
    let fed_at = a5.lock().unwrap().fed_at.clone();
    assert_eq!(fed_at.len(), 2);
    let landing = |cells| a.lane.link.landing(cells).expect("a turn's floor");
    assert!(before <= fed_at[0]);
    assert!(fed_at[0] <= landing(1));
    assert!(landing(1) <= fed_at[1]);
    assert_eq!(landing(16), pace::crossed(landing(1), 15 * CELL as u64));
    a.release();
    b.release();
}

/// While a channel waits for a pool slot, the turn's first step feeds no
/// channel: the next free slot is the waiting channel's. A channel with
/// something pending is then fed only with the others, after the landing,
/// and waits behind it.
#[test]
fn a_lane_with_a_starved_channel_takes_nothing_early() {
    // One slot more than the receives.
    const SLOTS: u16 = RECEIVES as u16 + 1;
    let (wire, mut a, mut b) = pair(SLOTS);
    let [first, third, fifth] = [1, 3, 5].map(|number| a.open(number));
    for number in [1, 3, 5] {
        b.open(number);
    }
    wire.tap(|_, _| Fate::Hold);
    send(&first, 1);
    a.turn().unwrap();
    assert_eq!((a.sending(), a.free()), ((1, 0), 0));
    send(&third, 1);
    a.turn().unwrap();
    assert_eq!(third.lock().unwrap().missed, 1);
    control(&fifth, ACK, 1);
    fifth.lock().unwrap().pending = true;
    let calls = fifth.lock().unwrap().fed.len();
    a.turn().unwrap();
    assert_eq!(fifth.lock().unwrap().fed.len(), calls + 1);
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    for _ in 0..4 {
        a.turn().unwrap();
        b.turn().unwrap();
    }
    let order: Vec<_> = b.landed().iter().map(|cell| (cell.0, cell.1)).collect();
    assert_eq!(order, [(1, DATA), (3, DATA), (5, ACK)]);
    assert_eq!((a.sending(), a.free()), ((0, 0), 1));
    a.release();
    b.release();
}

/// A channel fed in the turn's first step that finds no pool slot is set
/// aside with a whole turn, as one the rounds find short is: it takes the
/// next free slot ahead of a channel that finds none after it in the
/// rounds, and in that turn it queues a DATA cell as well as the control
/// cell it had.
#[test]
fn a_channel_fed_early_that_finds_no_slot_waits_first() {
    // One slot more than the receives.
    const SLOTS: u16 = RECEIVES as u16 + 1;
    let (wire, mut a, mut b) = pair(SLOTS);
    let [first, third, fifth] = [1, 3, 5].map(|number| a.open(number));
    for number in [1, 3, 5] {
        b.open(number);
    }
    wire.tap(|_, _| Fate::Hold);
    send(&first, 1);
    a.turn().unwrap();
    assert_eq!((a.sending(), a.free()), ((1, 0), 0));
    control(&fifth, ACK, 1);
    send(&fifth, 1);
    fifth.lock().unwrap().pending = true;
    send(&third, 1);
    a.turn().unwrap();
    // Channel 5 found none in the first step and again in the rounds,
    // ahead of channel 3, which found none in the cycle.
    let missed = |script: &Mutex<Script>| script.lock().unwrap().missed;
    assert_eq!((missed(&fifth), missed(&third)), (2, 1));
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    for _ in 0..5 {
        a.turn().unwrap();
        b.turn().unwrap();
    }
    let order: Vec<_> = b.landed().iter().map(|cell| (cell.0, cell.1)).collect();
    assert_eq!(order, [(1, DATA), (5, DATA), (5, ACK), (3, DATA)]);
    assert_eq!((a.sending(), a.free()), ((0, 0), 1));
    a.release();
    b.release();
}

/// A channel that asks to close in the turn's first step closes then,
/// alone, before the cells that landed for it reach it: it ends with the
/// code it gave, not as lost, what it queued is dropped, and so are its
/// cells that land. The other channel takes its cell, and the link and
/// that channel go on.
#[test]
fn a_channel_that_asks_to_close_in_the_turns_first_step_closes_alone() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    send(&b3, 1);
    send(&b5, 2);
    b.turn().unwrap();
    control(&a5, ACK, 1);
    {
        let mut script = a5.lock().unwrap();
        script.pending = true;
        script.closes = Some(libc::EIO);
    }
    assert_eq!(a.turned().0, 3);
    assert_eq!(ended(&a5), [(libc::EIO, false)]);
    assert_eq!(a5.lock().unwrap().fed.len(), 1);
    assert_eq!((landed(&a3), landed(&a5)), (data(0..1), vec![]));
    assert_eq!((a.lane.open(), a.lane.retired()), (1, None));
    assert!(!a.fenced());
    assert_eq!(a.sending(), (0, 0));
    let (channel, _) = a.channel(5);
    assert_eq!(a.lane.attach(5, channel).err(), Some(libc::EEXIST));
    // The other channel goes on, and nothing of channel 5's left.
    send(&a3, 1);
    a.turn().unwrap();
    b.turn().unwrap();
    a.turn().unwrap();
    assert_eq!((landed(&b3), landed(&b5)), (data(0..1), vec![]));
    assert_eq!(ended(&a3), []);
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// Detaching a channel calls nothing on it and hands it back: its cells
/// that wait are dropped, control and DATA, those already posted land, the
/// other channels' cells stay, and the cells that land for it afterwards
/// are dropped. Its number stays closed.
#[test]
fn a_detached_channel_drops_what_waits_and_leaves_what_is_posted() {
    const SLOTS: u16 = 240;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    send(&a3, 200);
    for _ in 0..4 {
        a.turn().unwrap();
    }
    control(&a3, ACK, 1);
    control(&a5, ACK, 2);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, WAITING + 2));
    let (queued, free) = (a3.lock().unwrap().next, a.free());

    assert!(a.lane.detach(3).is_some());
    assert_eq!(a.sending(), (SENDS, 1));
    assert_eq!(a.free(), free + WAITING + 1);
    assert_eq!((ended(&a3), a.lane.open()), (vec![], 1));
    assert!(a.lane.detach(3).is_none() && a.lane.detach(4).is_none());
    let (channel, _) = a.channel(3);
    assert_eq!(a.lane.attach(3, channel).err(), Some(libc::EEXIST));

    // The peer's cells for the detached channel are dropped.
    send(&b3, 2);
    send(&b5, 1);
    let mut turns = 0;
    while a.sending() != (0, 0) || b.sending() != (0, 0) || landed(&a5).is_empty() {
        turns += 1;
        assert!(turns <= 16, "the lanes stopped");
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!(landed(&b3), data(0..queued - WAITING as u64));
    assert_eq!(landed(&b5), [(ACK, 2)]);
    assert_eq!((landed(&a3), landed(&a5)), (vec![], data(0..1)));
    // Nothing more is asked of the detached channel.
    assert_eq!(a3.lock().unwrap().data, 200 - queued);
    assert_eq!((a.lane.retired(), b.lane.retired()), (None, None));
    assert_eq!((a.free(), b.free()), (a.idle(), b.idle()));
    a.release();
    b.release();
}

/// A channel sees what the link owes its own request, and drops its own
/// DATA that waits: another channel's cells of a request with the same ID
/// are neither counted nor dropped, and neither is a control cell.
#[test]
fn a_channel_counts_and_drops_its_own_cells() {
    const SLOTS: u16 = 240;
    let (_wire, mut a, b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    send(&a3, 200);
    send(&a5, 200);
    for _ in 0..5 {
        a.turn().unwrap();
    }
    assert_eq!(a.sending(), (SENDS, WAITING));
    let owed = |script: &Mutex<Script>| script.lock().unwrap().owed.last().copied();
    let queued = |script: &Mutex<Script>| script.lock().unwrap().next as usize;
    // The peer took its receive depth of cells, and the rest is owed.
    assert_eq!(
        (owed(&a3), owed(&a5)),
        (Some(queued(&a3) - 32), Some(queued(&a5) - 28))
    );
    assert_eq!(queued(&a3) + queued(&a5), RECEIVES + SENDS + WAITING);

    // Channel 3 stops: its DATA that waits goes, and its ACK stays.
    let free = a.free();
    {
        let mut script = a3.lock().unwrap();
        (script.data, script.drops) = (0, true);
        script.control.push_back((ACK, 1));
    }
    a5.lock().unwrap().data = 0;
    a.turn().unwrap();
    let dropped = a3.lock().unwrap().dropped;
    assert_eq!(dropped, 20);
    assert_eq!(a.sending(), (SENDS, WAITING - dropped + 1));
    assert_eq!(a.free(), free + dropped - 1);
    a.turn().unwrap();
    assert_eq!(owed(&a3), Some(queued(&a3) - 32 - dropped + 1));
    assert_eq!(owed(&a5), Some(queued(&a5) - 28));
    a.release();
    b.release();
}

/// A link has CHANNELS channels open at most, no channel 0, and no number
/// twice: neither one that is open nor one that closed.
#[test]
fn the_open_channels_of_a_link_are_limited() {
    let (_wire, mut a, b) = pair(RECEIVES as u16 + 8);
    let scripts: Vec<_> = (1..=CHANNELS as u32).map(|number| a.open(number)).collect();
    assert_eq!(a.lane.open(), CHANNELS);
    let refused = |a: &mut End, number: u32| {
        let (channel, script) = a.channel(number);
        let result = a.lane.attach(number, channel);
        // A refused channel is dropped with nothing called on it.
        assert_eq!((Arc::strong_count(&script), ended(&script)), (1, vec![]));
        result.err()
    };
    assert_eq!(refused(&mut a, CHANNELS as u32 + 1), Some(libc::EMFILE));
    assert_eq!(refused(&mut a, 7), Some(libc::EEXIST));
    assert_eq!(refused(&mut a, 0), Some(libc::EINVAL));
    // A closed channel makes room for a new number, not for its own.
    assert!(a.lane.detach(7).is_some());
    assert_eq!(refused(&mut a, 0), Some(libc::EINVAL));
    assert_eq!(refused(&mut a, 7), Some(libc::EEXIST));
    a.open(CHANNELS as u32 + 1);
    assert_eq!(refused(&mut a, CHANNELS as u32 + 2), Some(libc::EMFILE));
    // Every open channel is fed in a turn.
    a.turn().unwrap();
    let fed = |script: &Arc<Mutex<Script>>| script.lock().unwrap().fed.len();
    assert_eq!(scripts.iter().map(fed).sum::<usize>(), CHANNELS - 1);
    assert_eq!(fed(&scripts[6]), 0);
    a.release();
    b.release();
}

/// What retires the link ends every open channel once, as lost, and fences
/// the lane: a cell that fails the link's checks, the fence, and the lane's
/// own retirement. A release ends the channels of a lane that had not
/// retired.
#[test]
fn a_retired_link_ends_every_channel() {
    const SLOTS: u16 = 96;
    let lost = |end: &mut End, scripts: &[Arc<Mutex<Script>>], code: c_int| {
        assert_eq!(end.turn(), Err(code));
        assert_eq!((end.lane.open(), end.lane.retired()), (0, Some(code)));
        for script in scripts {
            assert_eq!(ended(script), [(code, true)]);
        }
    };
    // A damaged header.
    let (wire, mut a, mut b) = pair(SLOTS);
    let a3 = a.open(3);
    let scripts = [b.open(3), b.open(5)];
    wire.tap(|_, bytes| {
        bytes[20] ^= 0x10;
        Fate::Deliver
    });
    send(&a3, 1);
    send(&scripts[1], 3);
    a.turn().unwrap();
    assert_eq!(b.turn(), Err(libc::EPROTO));
    assert!(b.fenced());
    lost(&mut b, &scripts, libc::EPROTO);
    // The channel's cells were never fed: the link failed first.
    assert_eq!(scripts[1].lock().unwrap().data, 3);
    a.release();
    b.release();

    // The fence, set while the lane is idle.
    let (_wire, a, mut b) = pair(SLOTS);
    let scripts = [b.open(3), b.open(5)];
    b.turn().unwrap();
    b.device.fence.set();
    lost(&mut b, &scripts, libc::ENOTCONN);
    a.release();
    b.release();

    // The lane's own retirement, with cells in flight and waiting.
    let (wire, a, mut b) = pair(SLOTS);
    let scripts = [b.open(3), b.open(5)];
    wire.tap(|_, _| Fate::Hold);
    send(&scripts[0], 2);
    b.turn().unwrap();
    assert_eq!(b.retire(libc::ETIMEDOUT), libc::ETIMEDOUT);
    assert!(b.fenced());
    lost(&mut b, &scripts, libc::ETIMEDOUT);
    assert_eq!(b.retire(libc::EIO), libc::ETIMEDOUT);
    assert_eq!(b.sending(), (2, 0));
    a.release();
    b.release();

    // A release.
    let (_wire, mut a, b) = pair(SLOTS);
    let scripts = [a.open(3), a.open(5)];
    control(&scripts[0], ACK, 1);
    a.turn().unwrap();
    a.release();
    for script in &scripts {
        assert_eq!(ended(script), [(libc::ENOTCONN, true)]);
    }
    b.release();
}

/// A lane is busy while one of its open channels says it is: a channel
/// that closed, alone or with the link, is not asked.
#[test]
fn a_lane_is_busy_while_an_open_channel_is() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, b) = pair(SLOTS);
    assert!(!a.lane.busy());
    let (a3, a5) = (a.open(3), a.open(5));
    assert!(!a.lane.busy());
    a5.lock().unwrap().busy = true;
    assert!(a.lane.busy());
    assert!(a.lane.detach(5).is_some());
    assert!(!a.lane.busy());
    a3.lock().unwrap().busy = true;
    assert!(a.lane.busy());
    a.retire(libc::EIO);
    assert!(!a.lane.busy());
    a.release();
    b.release();
}

/// With nothing in flight and no channel that needs its thread, a lane is
/// open: before any channel, with idle channels, and once the SENDs it
/// posted completed.
#[test]
fn pace_is_open_with_nothing_in_flight_and_no_need() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    assert_eq!(a.lane.pace(), Pace::Open);
    let (a3, _a5) = (a.open(3), a.open(5));
    let _b3 = b.open(3);
    assert_eq!(a.lane.pace(), Pace::Open);
    send(&a3, 2);
    a.turn().unwrap();
    assert_ne!(a.lane.pace(), Pace::Open);
    assert_eq!(a.turned(), (0, 2));
    assert_eq!((a.sending(), a.lane.pace()), ((0, 0), Pace::Open));
    a.release();
    b.release();
}

/// A lane whose SENDs are in flight rests until they can have crossed,
/// once nothing waits to be posted before one of them completes: a few
/// SENDs with nothing behind them, or the SEND depth with cells waiting
/// behind it.
#[test]
fn the_lane_rests_until_its_sends_cross() {
    const SLOTS: u16 = 240;
    let (wire, mut a, mut b) = pair(SLOTS);
    let a3 = a.open(3);
    let _b3 = b.open(3);
    let crossing = |end: &End| Pace::Until(end.lane.crossed().expect("SENDs in flight"));
    send(&a3, 3);
    a.turn().unwrap();
    assert_eq!(a.sending(), (3, 0));
    assert_eq!(a.lane.pace(), crossing(&a));
    // The depth in flight, held on the wire, and cells behind it: with
    // cells waiting behind a full SEND queue, the nap is capped to REFILL
    // completions so the queue is topped up before it drains dry.
    let now = Instant::now();
    let c = pace::crossed(now, CELL as u64) - now;
    a.turn().unwrap();
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    send(&a3, SENDS as u64 + 12);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 0));
    assert_eq!(a.lane.pace(), crossing(&a));
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 12));
    let crossed = a.lane.crossed().expect("SENDs in flight");
    assert_eq!(
        a.lane.pace(),
        Pace::Until(crossed - c * (SENDS - REFILL) as u32)
    );
    // Once the peer has taken every cell, nothing is in flight.
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    for _ in 0..4 {
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!((a.sending(), a.lane.pace()), ((0, 0), Pace::Open));
    a.release();
    b.release();
}

/// A channel that needs its thread keeps the lane polling, with SENDs in
/// flight and with none: the lane neither rests until they cross nor is
/// open. A channel that closed is not asked.
#[test]
fn a_channel_that_polls_keeps_the_lane_from_resting() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let _b3 = b.open(3);
    a5.lock().unwrap().polls = Hold::STARVED;
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::STARVED));
    send(&a3, 3);
    a.turn().unwrap();
    assert_eq!(a.sending(), (3, 0));
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::STARVED));
    a5.lock().unwrap().polls = Hold::NONE;
    assert!(matches!(a.lane.pace(), Pace::Until(_)));
    a3.lock().unwrap().polls = Hold::CLIENT;
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::CLIENT));
    assert!(a.lane.detach(3).is_some());
    assert!(matches!(a.lane.pace(), Pace::Until(_)));
    a.turn().unwrap();
    assert_eq!(a.lane.pace(), Pace::Open);
    a.release();
    b.release();
}

/// A lane held polling names every cause of every channel that holds it,
/// whichever channel asks first, and only those of the channels that still
/// hold it.
#[test]
fn the_lane_holds_with_every_cause_its_channels_name() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let _b3 = b.open(3);
    a3.lock().unwrap().polls = Hold::LISTEN;
    a5.lock().unwrap().polls = Hold::TAIL | Hold::EXPECTS;
    let all = Hold::LISTEN | Hold::TAIL | Hold::EXPECTS;
    assert_eq!(a.lane.pace(), Pace::Poll(all));
    assert!(all.has(Hold::TAIL) && !all.has(Hold::STARVED));
    a5.lock().unwrap().polls = Hold::NONE;
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::LISTEN));
    a3.lock().unwrap().polls = Hold::NONE;
    assert_eq!((a.sending(), a.lane.pace()), ((0, 0), Pace::Open));
    a.release();
    b.release();
}

/// A lane paces on the peer's cells as on its own SENDs. A channel that
/// awaits a count of the peer's cells lets it rest until the last of them
/// could land, the fewest of the channels' counts, AHEAD cells ahead at most
/// and no further than its receives posted; with SENDs in flight too, until
/// the earlier of the two. A channel that must take the next cell at once
/// keeps it polling, whatever the others await.
#[test]
fn a_lane_paces_on_its_sends_and_its_channels_cells() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let _b3 = b.open(3);
    let landing = |end: &End, cells| end.lane.link.landing(cells).expect("a turn's floor");
    let set = |script: &Mutex<Script>, cells| script.lock().unwrap().cells = cells;
    a.turn().unwrap();
    // The peer's cells alone, and the fewest of two channels'.
    set(&a3, Some(5));
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, 5)));
    set(&a5, Some(3));
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, 3)));
    set(&a5, Some(1000));
    set(&a3, Some(AHEAD + 1));
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, AHEAD)));
    // The next cell must be taken at once: only a folder's channel counts
    // cells.
    set(&a3, Some(0));
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::CLIENT));
    set(&a3, None);
    // SENDs in flight beside: the earlier. The next cell can land as soon
    // as the turn's poll began, before the SENDs were posted.
    send(&a3, 3);
    a.turn().unwrap();
    assert_eq!(a.sending(), (3, 0));
    let crossed = a.lane.crossed().expect("SENDs in flight");
    set(&a5, Some(1));
    assert!(landing(&a, 1) < crossed);
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, 1)));
    set(&a5, Some(AHEAD));
    assert_eq!(a.lane.pace(), Pace::Until(crossed.min(landing(&a, AHEAD))));
    set(&a5, None);
    assert_eq!(a.lane.pace(), Pace::Until(crossed));
    set(&a5, Some(AHEAD));
    a3.lock().unwrap().polls = Hold::EXPECTS;
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::EXPECTS));
    a.release();
    b.release();

    // A slab of ten slots: ten receives posted, so no nap looks further.
    let (_wire, mut a, mut b) = pair(10);
    let a3 = a.open(3);
    let _b3 = b.open(3);
    a.turn().unwrap();
    assert_eq!(a.lane.link.posted(), 10);
    set(&a3, Some(AHEAD));
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, 10)));
    set(&a3, Some(7));
    assert_eq!(a.lane.pace(), Pace::Until(landing(&a, 7)));
    a.release();
    b.release();
}

/// A lane paces on the answers its channels wait for as on its own SENDs.
/// A channel whose next cell of the peer's answers a cell of its own in
/// flight lets it rest until that cell has crossed and the answer has
/// crossed back, the earliest of every channel's and of the SENDs'
/// crossing. A cell that waits to be posted bounds nothing past the SENDs
/// in flight, and one whose SEND completed keeps the lane polling.
#[test]
fn a_lane_paces_on_the_earliest_answer_to_its_channels_cells() {
    const SLOTS: u16 = 240;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (_b3, _b5) = (b.open(3), b.open(5));
    // One cell's crossing.
    let now = Instant::now();
    let c = pace::crossed(now, CELL as u64) - now;
    let watch = |script: &Mutex<Script>, cell| script.lock().unwrap().answer = cell;
    let polls = |script: &Mutex<Script>, hold| script.lock().unwrap().polls = hold;
    let drain = |a: &mut End, b: &mut End| {
        wire.tap(|_, _| Fate::Deliver);
        wire.release();
        while a.sending() != (0, 0) {
            b.turn().unwrap();
            a.turn().unwrap();
        }
    };
    // Six cells of a3's, then two of a5's, posted in one turn and held on
    // the wire: cell k of the eight crosses k + 1 cells after the post.
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    send(&a3, 6);
    send(&a5, 2);
    a.turn().unwrap();
    assert_eq!(a.sending(), (8, 0));
    let x = a.lane.crossed().expect("SENDs in flight");
    watch(&a3, Some(2));
    assert_eq!(a.lane.pace(), Pace::Until(x - 4 * c));
    watch(&a3, Some(5));
    assert_eq!(a.lane.pace(), Pace::Until(x - c));
    // The earlier of two channels', and the crossing of the SENDs before
    // an answer to the last of them.
    watch(&a5, Some(0));
    assert_eq!(a.lane.pace(), Pace::Until(x - c));
    watch(&a3, None);
    assert_eq!(a.lane.pace(), Pace::Until(x));
    watch(&a5, Some(1));
    assert_eq!(a.lane.pace(), Pace::Until(x));
    // A channel that polls holds the lane, whatever the others wait for.
    polls(&a3, Hold::EXPECTS);
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::EXPECTS));
    polls(&a3, Hold::NONE);
    // The cells completed: their answers may land at any moment.
    drain(&mut a, &mut b);
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::ANSWER));
    polls(&a3, Hold::EXPECTS);
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::EXPECTS | Hold::ANSWER));
    polls(&a3, Hold::NONE);
    watch(&a5, None);
    assert_eq!(a.lane.pace(), Pace::Open);

    // The SEND depth in flight, held, and nine of a3's cells behind it,
    // 6 to 53 and 54 to 62: an unsent cell's answer bounds nothing past
    // the SEND refill horizon, and the first in flight crosses before it.
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    send(&a3, SENDS as u64 + 9);
    a.turn().unwrap();
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 9));
    let crossed = a.lane.crossed().expect("SENDs in flight");
    watch(&a3, Some(60));
    assert_eq!(
        a.lane.pace(),
        Pace::Until(crossed - c * (SENDS - REFILL) as u32)
    );
    watch(&a3, Some(6));
    let first = crossed - c * (SENDS as u32 - 2);
    assert_eq!(a.lane.pace(), Pace::Until(first));
    // A cell the link never had is one whose SEND completed.
    watch(&a3, Some(90));
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::ANSWER));
    watch(&a3, None);
    drain(&mut a, &mut b);
    a.release();
    b.release();
}

/// The nap of a capped pace lasts LISTENING however far its target is, and
/// that of an uncapped one LONGEST: the link's thread naps as the pace
/// says (`Runner::live`), so a cell a channel listens for waits no longer
/// than LISTENING and the timer's lateness. A pace that polls, or is open,
/// gives no nap.
#[test]
fn a_capped_pace_naps_listening_at_most() {
    // A target an hour off gives a whole nap, however late it is planned.
    let far = Instant::now() + std::time::Duration::from_secs(3600);
    let capped = Pace::Capped(far).nap().expect("a nap");
    assert_eq!(capped.until - capped.start, pace::LISTENING);
    let open = Pace::Until(far).nap().expect("a nap");
    assert_eq!(open.until - open.start, pace::LONGEST);
    assert!(Pace::Poll(Hold::LISTEN).nap().is_none());
    assert!(Pace::Open.nap().is_none());
}

/// A channel that listens for a cell that may land at any moment lets the
/// lane rest toward every target the others give, its own SENDs, a
/// channel's cells and an answer, but caps that rest; with no target it
/// keeps the lane polling, and a channel that polls holds it with both
/// causes. Without a listener the same targets give an uncapped rest, and
/// with nothing in flight the lane is open.
#[test]
fn a_listening_channel_caps_naps_toward_other_targets() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, _b5) = (b.open(3), b.open(5));
    let now = Instant::now();
    let c = pace::crossed(now, CELL as u64) - now;
    let landing = |end: &End, cells| end.lane.link.landing(cells).expect("a turn's floor");
    a5.lock().unwrap().listens = true;
    // Nothing to rest toward.
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::LISTEN));
    // The lane's own SENDs.
    send(&a3, 3);
    a.turn().unwrap();
    assert_eq!(a.sending(), (3, 0));
    let x = a.lane.crossed().expect("SENDs in flight");
    assert_eq!(a.lane.pace(), Pace::Capped(x));
    // A channel's cells, the earlier, and a count that gives no rest.
    a3.lock().unwrap().cells = Some(1);
    assert!(landing(&a, 1) < x);
    assert_eq!(a.lane.pace(), Pace::Capped(landing(&a, 1)));
    a3.lock().unwrap().cells = Some(0);
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::CLIENT | Hold::LISTEN));
    a3.lock().unwrap().cells = None;
    // An answer to the first cell in flight, which crosses before the
    // SENDs' last.
    a3.lock().unwrap().answer = Some(0);
    assert_eq!(a.lane.pace(), Pace::Capped(x - c));
    // A channel that polls holds the lane with its cause and the
    // listener's.
    a3.lock().unwrap().polls = Hold::EXPECTS;
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::EXPECTS | Hold::LISTEN));
    {
        let mut script = a3.lock().unwrap();
        (script.polls, script.answer) = (Hold::NONE, None);
    }
    // No listener: the rest is not capped.
    a5.lock().unwrap().listens = false;
    assert_eq!(a.lane.pace(), Pace::Until(x));
    a5.lock().unwrap().listens = true;
    while a.sending() != (0, 0) {
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!(landed(&b3), data(0..3));
    assert_eq!(a.lane.pace(), Pace::Poll(Hold::LISTEN));
    assert!(a.lane.detach(5).is_some());
    assert_eq!(a.lane.pace(), Pace::Open);
    a.release();
    b.release();
}

/// A lane whose SENDs have cells queued behind them, or whose channel waits
/// on a SEND threshold (`Channel::refill`), shortens its nap target to the
/// crossing of that many in-flight SENDs (capped at REFILL while cells wait),
/// while an idle drain with no waiting channel still rests until every
/// in-flight SEND crosses.
#[test]
fn a_lane_caps_refill_naps_when_unsent_or_channel_refill_waits() {
    const SLOTS: u16 = 240;
    let (wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (_b3, _b5) = (b.open(3), b.open(5));
    let now = Instant::now();
    let c = pace::crossed(now, CELL as u64) - now;
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    // Full SEND depth in flight, nothing unsent: uncapped without refill.
    send(&a3, SENDS as u64);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 0));
    let x = a.lane.crossed().expect("SENDs in flight");
    assert_eq!(a.lane.pace(), Pace::Until(x));
    // A channel waiting on 10 SEND completions shortens the target to 10 cells.
    a3.lock().unwrap().refill = Some(10);
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - 10) as u32));
    // Two channels waiting take the smaller threshold.
    a5.lock().unwrap().refill = Some(4);
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - 4) as u32));
    // Larger than REFILL with nothing unsent targets that threshold directly.
    a5.lock().unwrap().refill = None;
    a3.lock().unwrap().refill = Some(30);
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - 30) as u32));
    // With a listening channel beside it, the shortened target stays Capped.
    a5.lock().unwrap().listens = true;
    assert_eq!(a.lane.pace(), Pace::Capped(x - c * (SENDS - 30) as u32));
    a5.lock().unwrap().listens = false;
    // Queue unsent cells behind the full SEND depth: capped at REFILL even
    // when the channel's threshold is larger (or None).
    send(&a3, 12);
    a.turn().unwrap();
    assert_eq!(a.sending(), (SENDS, 12));
    let x = a.lane.crossed().expect("SENDs in flight");
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - REFILL) as u32));
    a3.lock().unwrap().refill = None;
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - REFILL) as u32));
    // A threshold smaller than REFILL wins over REFILL.
    a3.lock().unwrap().refill = Some(6);
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - 6) as u32));
    // An answer even earlier still wins.
    a3.lock().unwrap().answer = Some(0);
    assert_eq!(a.lane.pace(), Pace::Until(x - c * (SENDS - 2) as u32));
    a3.lock().unwrap().answer = None;
    a3.lock().unwrap().refill = None;
    // Drain and verify Open when idle.
    wire.tap(|_, _| Fate::Deliver);
    wire.release();
    while a.sending() != (0, 0) {
        b.turn().unwrap();
        a.turn().unwrap();
    }
    assert_eq!(a.lane.pace(), Pace::Open);
    a.release();
    b.release();
}

/// A channel that expects a cell and for which none lands for the stall
/// time closes alone, with ETIMEDOUT and not as lost. Its time is its own:
/// the cells that land for the link's other channel start that channel's
/// time again and not this one's. Time passes freely for a channel that
/// expects nothing, and a channel that closed is asked no more.
#[test]
fn a_channel_that_hears_nothing_it_expects_closes_alone() {
    const SLOTS: u16 = 96;
    const STALL: f64 = 10.;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    // Nothing is expected: an hour passes.
    assert_eq!(a.lane.stalled(0., STALL), 0);
    assert_eq!(a.lane.stalled(3600., STALL), 0);
    a3.lock().unwrap().busy = true;
    a5.lock().unwrap().busy = true;
    // Both expect a cell from 3,600 s on: the call that first finds a
    // channel expecting one starts its time.
    assert_eq!(a.lane.stalled(3600., STALL), 0);
    // Cells land for channel 3 alone, every 4 s.
    for (step, now) in [3604., 3608.].into_iter().enumerate() {
        send(&b3, 1);
        b.turn().unwrap();
        assert_eq!(a.turned().0, 1);
        assert_eq!(landed(&a3).len(), step + 1);
        assert_eq!(a.lane.stalled(now, STALL), 0);
    }
    assert_eq!(a.lane.stalled(3609.9, STALL), 0);
    assert_eq!((a.lane.open(), ended(&a5)), (2, vec![]));
    // Channel 5 heard nothing for 10 s, and channel 3 a cell 2 s ago.
    assert_eq!(a.lane.stalled(3610., STALL), 1);
    assert_eq!(ended(&a5), [(libc::ETIMEDOUT, false)]);
    assert_eq!(
        (ended(&a3), a.lane.open(), a.lane.retired()),
        (vec![], 1, None)
    );
    assert!(!a.fenced());
    let (channel, _) = a.channel(5);
    assert_eq!(a.lane.attach(5, channel).err(), Some(libc::EEXIST));
    // A cell that still lands for the closed channel is dropped, and the
    // other channel goes on in both directions.
    send(&b5, 1);
    send(&b3, 1);
    send(&a3, 2);
    for _ in 0..3 {
        a.turn().unwrap();
        b.turn().unwrap();
    }
    assert_eq!((landed(&a3).len(), landed(&a5).len()), (3, 0));
    assert_eq!((landed(&b3), ended(&b5)), (data(0..2), vec![]));
    // A channel that expects nothing again has its time back, and one
    // that hears nothing from then on closes in its turn.
    a3.lock().unwrap().busy = false;
    assert_eq!(a.lane.stalled(7200., STALL), 0);
    a3.lock().unwrap().busy = true;
    assert_eq!(a.lane.stalled(7200., STALL), 0);
    assert_eq!(a.lane.stalled(7209.9, STALL), 0);
    assert_eq!(a.lane.stalled(7210., STALL), 1);
    assert_eq!(ended(&a3), [(libc::ETIMEDOUT, false)]);
    assert_eq!((a.lane.open(), a.lane.retired()), (0, None));
    assert_eq!(a.lane.stalled(1e9, STALL), 0);
    // A lane that retired closes no channel this way.
    b3.lock().unwrap().busy = true;
    assert_eq!(b.lane.stalled(0., STALL), 0);
    b.retire(libc::EIO);
    assert_eq!(b.lane.stalled(100., STALL), 0);
    assert_eq!(ended(&b3), [(libc::EIO, true)]);
    a.release();
    b.release();
}

/// A channel that keeps the slot of a cell it took has the slot: the lane
/// does not give it back, and posts no receive in it. A slot the channel
/// recycles is a receive's again, ahead of the free slots. A channel that
/// closes leaves the slots it still keeps with the lane, which holds them
/// while its queue pair lives: a folder's extension may still read the
/// cells in them. Once the queue pair is gone every slot is in the pool.
#[test]
fn a_kept_slot_is_the_channels_until_the_queue_pair_is_gone() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, b3) = (a.open(3), b.open(3));
    {
        let mut script = b3.lock().unwrap();
        (script.folder, script.keeps) = (true, true);
    }
    send(&a3, 4);
    assert_eq!(a.turned(), (0, 0));
    assert_eq!(b.turned(), (4, 0));
    assert_eq!(landed(&b3), data(0..4));
    // Four slots are the channel's, and the receives are topped up from
    // the free slots.
    let held = b3.lock().unwrap().holds.clone();
    assert_eq!(held.len(), 4);
    assert_eq!(b.free(), b.idle() - 4);
    assert_eq!(a.turned(), (0, 4));

    // The channel gives two back for the receives, which take them ahead
    // of the free slots: the slots of the next two cells, which it does
    // not keep, are free again, and it holds two.
    let pool = Arc::clone(b.lane.pool());
    for slot in b3.lock().unwrap().holds.drain(..2) {
        pool.recycle(slot);
    }
    b3.lock().unwrap().keeps = false;
    send(&a3, 2);
    assert_eq!(a.turned(), (0, 0));
    assert_eq!(b.turned(), (2, 0));
    assert_eq!(b.free(), b.idle() - 2);
    assert_eq!(pool.reuse(), None);
    assert_eq!(a.turned(), (0, 2));

    // The channel closes with two slots, which stay out of the pool:
    // nothing says that the folder's extension reads them no more.
    drop(b.lane.detach(3));
    assert!(b3.lock().unwrap().holds.is_empty());
    assert_eq!(b.turned(), (0, 0));
    assert_eq!((b.lane.reclaim(), b.free()), (0, b.idle() - 2));
    a.release();
    b.release();
}

/// The slots a folder's channel left go back to the pool once the folder's
/// extension let the link's slab go, and not before: the extension keeps
/// one end of a pipe for as long as it maps the slab, and the lane reads
/// the end of the stream at the other. A folder whose extension still maps
/// the slab keeps its slots, however long, and another folder's are taken
/// back without it.
#[test]
fn a_folders_slots_come_back_once_its_extension_let_go() {
    const SLOTS: u16 = 96;
    let (_wire, mut a, mut b) = pair(SLOTS);
    let (a3, a5) = (a.open(3), a.open(5));
    let (b3, b5) = (b.open(3), b.open(5));
    let mut extensions = Vec::new();
    // A copy of each read end the lane keeps, which reads the end of the
    // stream as the lane's does.
    let mut ends = Vec::new();
    for script in [&b3, &b5] {
        let (held, extension) = crate::link_client::pipe().unwrap();
        ends.push(held.try_clone().unwrap());
        let mut script = script.lock().unwrap();
        script.keeps = true;
        script.token = Some(held);
        extensions.push(extension);
    }
    send(&a3, 3);
    send(&a5, 2);
    assert_eq!(a.turned(), (0, 0));
    assert_eq!(b.turned(), (5, 0));
    assert_eq!(a.turned(), (0, 5));
    assert_eq!(b.free(), b.idle() - 5);

    // Both folders go. Their extensions still map the slab.
    drop(b.lane.detach(3));
    drop(b.lane.detach(5));
    assert_eq!((b.lane.reclaim(), b.free()), (0, b.idle() - 5));
    // The second folder's extension lets go: its two slots come back. The
    // end of stream comes after a wait only while a child that is
    // mid-spawn holds a copy of the pipe's write end.
    drop(extensions.pop());
    crate::child_process::await_end(&ends[1], "the second folder's pipe");
    assert_eq!((b.lane.reclaim(), b.free()), (1, b.idle() - 3));
    assert_eq!((b.lane.reclaim(), b.free()), (0, b.idle() - 3));
    // The first's process ends, which closes its end too.
    extensions.clear();
    crate::child_process::await_end(&ends[0], "the first folder's pipe");
    assert_eq!((b.lane.reclaim(), b.free()), (1, b.idle()));
    // The slots serve the link again.
    let b7 = b.open(7);
    let a7 = a.open(7);
    send(&a7, 4);
    assert_eq!(a.turned(), (0, 0));
    assert_eq!(b.turned(), (4, 0));
    assert_eq!(landed(&b7), data(0..4));
    assert_eq!(a.turned(), (0, 4));
    a.release();
    b.release();
}
