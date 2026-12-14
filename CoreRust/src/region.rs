//! The region one mounted folder's lane shares with the Agent: one POSIX
//! shared memory object, which the Agent creates and the folder's extension
//! maps. The Agent owns the link's queue pair; the extension keeps the
//! folder's cache. The extension hands the Agent whole requests through the
//! region, and the Agent hands the extension each DATA cell that lands for
//! the folder, where it landed, under the slot the extension named for it.
//!
//! A region is a head of `TLRegionHeadBytes` and then a slab: slots of one
//! length, each a cell as a slab holds it. The extension keeps its pool
//! over the slab's slots. A slot names one cell of the folder's cache, and
//! holds the cell itself only for a write: a read's cell is in the link's
//! slab ("Handing a cell over"). The head contains:
//!
//! - The table of the cells the Agent handed over (`TLRegionHead::cells`).
//! - The geometry and the Agent's words about the region as a whole
//!   (`TLRegionHead`): the channel bound to it, its state and an errno.
//! - A ring of `TLRegionRingDescriptors` descriptors, extension to Agent:
//!   OPEN a request on a seat, FEED more cells of a write, CANCEL.
//! - `TLRegionSeats` seats (`TLRegionSeat`), one for each request a lane has
//!   open at most: two reads and one write. In a seat the extension writes
//!   the request record and the slots it names; the Agent writes how far the
//!   request has come.
//! - A single optional kernel read hint block (`adviceEnable` on its own
//!   cache line, followed by `adviceSequence` through `advicePath`).
//!
//! Every integer is in native byte order. Each word has one writer, and both
//! processes load and store it atomically, so neither sees a torn word. The
//! records (a request, a response) and the slots' bytes are copied with raw
//! reads and writes. This module forms no reference to the region's memory
//! but to an atomic.
//!
//! # Handing a cell over
//!
//! A read lists a slab slot for each of its cells, and the Agent copies
//! none of them into the region. A cell that the Agent verified stays in
//! the slot of the link's slab where the device wrote it, and the Agent
//! stores that slot's number, plus one, in the entry of `cells` for the
//! slab slot the read listed (`hand`), before it counts the cell in the
//! seat's `ready`. The link's slab is shared memory that the extension maps
//! read-only, and the extension reads the cell there (`handed`).
//!
//! The link's slot stays the folder's until the extension lists the same
//! slab slot for another cell: the Agent then hands that cell over under
//! the entry, and gives the slot the entry named before back to its link's
//! receives. The extension lists a slab slot again only once nothing reads
//! the cell it named, as it frees a slot of its pool only then. So a folder
//! holds at most as many slots of its link's slab as its region has slots,
//! and the Agent keeps no count of them but the entries themselves, which
//! it keeps in its own memory too and never reads from the region.
//!
//! # Trust
//!
//! The extension maps the whole region writable, so the Agent treats every
//! byte of it as input that may change at any time, its own words included:
//!
//! - It keeps the geometry in its `Region`, from `create`, and never reads
//!   the head's again.
//! - It keeps the ring's head in its `Region` and only publishes it.
//! - It copies a descriptor, a request record and a list of slots out, and
//!   checks the copy (`pop`, `request`, `landing`, `fed`). What a copy fails
//!   is `EPROTO`, and the Agent detaches that folder alone.
//! - It takes a slot's address only from an index one of those checks
//!   returned (`Slot`, `slot`).
//! - A link transaction never loads a word it stores (`set`, `begin`, `finish`,
//!   `set_state`), so the transaction it runs keeps its own counts. `signal` adds to `event` in
//!   place; a changed `event` can only wake or fail to wake the extension
//!   that changed it.
//! - The optional advice worker also checks the shared enable word. It
//!   validates the hint against the mounted file and keeps its stop flag
//!   private. Changing the word cannot override detach or grant access.
//!
//! The extension trusts the Agent, which is the same product at the same
//! version. It still checks the head before it uses the region (`open`).
//!
//! # The ring
//!
//! `tail` is the extension's count of the descriptors it wrote and `head`
//! the Agent's count of those it took, both free-running; a descriptor's
//! place is its count modulo the ring's length, a power of two, so the
//! counts wrap with no step. The extension writes a descriptor's words, then
//! stores `tail`; the Agent loads `tail`, then the words. One thread at a
//! time pushes (`push` takes a lock of its own process) and one thread pops.
//!
//! The Agent's thread polls the ring while it turns its link. Before it
//! naps or sleeps it says so in `waiting`, and a push then rings it through
//! the folder's bell, a socket the extension holds (`Region::arm`,
//! `Region::rings`):
//!
//! - The Agent stores `waiting`, a number of its wait that is never 0, then
//!   loads `tail`. A descriptor it has not taken is there to take: it does
//!   not wait.
//! - The extension stores `tail`, then loads `waiting`. When that holds a
//!   wait it has not rung for, it notes the wait in `rung` and rings.
//!
//! The four accesses are sequentially consistent, so either the Agent sees
//! the descriptor or the extension sees the wait, and no push is left for
//! the end of a wait. Each wait is rung once at most, whatever is pushed
//! during it, and the Agent stores 0 once it waits no more.
//!
//! # A seat's request
//!
//! A seat's words outlive its request, and the next request on the seat must
//! not be read through them. `serving` is the ID of the request the Agent's
//! words describe, and 0 while the seat serves none. When the Agent takes an
//! OPEN for a seat it zeroes the flags, the other words and the response,
//! then stores `serving` (`begin`). When the request
//! ends it stores the response and the status, then the flags,
//! `TLRegionSeatDone` among them, then counts the change (`finish`).
//!
//! The extension, once it pushed a request's OPEN, loads `serving` and reads
//! the seat's other words only when it holds that request's ID; until then
//! it waits on `event`. What it reads then is that request's:
//!
//! - Nothing older. The Agent stored the ID after it zeroed every word of
//!   the request before. Each of its stores releases and each of the
//!   extension's loads acquires, so a thread that loaded the ID sees the
//!   zeroes or what the Agent stored after them.
//! - Nothing newer. The Agent begins the seat's next request only when it
//!   takes that request's OPEN, which the extension pushes only once it is
//!   done with this one.
//! - No other request's ID. An ID is never 0 and never drawn twice, so
//!   `serving` holds a request's ID only from that request's `begin` on.
//!
//! In the same way, flags that say Done were stored after the status, the
//! counts and the response they speak of.
//!
//! # Waiting
//!
//! The extension waits for a seat's `event` to change (`await_event`) and
//! the Agent changes it (`signal`). To save the Agent a system call per
//! change, the extension says when it sleeps:
//!
//! - The waiter loads `event` for a short time. Then it stores `sleeping`,
//!   loads `event` once more and, if it still holds the value seen, waits in
//!   the kernel, which compares `event` with that value again under the lock
//!   a wake takes, and sleeps only if they are equal.
//! - The waker adds to `event`, then loads `sleeping`, and wakes the address
//!   when it is set.
//!
//! No wake is lost. The four accesses are sequentially consistent, so either
//! the waiter's store of `sleeping` comes before the waker's load of it, or
//! the waker's add comes before the waiter's last load of `event`. In the
//! first case the waker calls the kernel after its add: the waiter's compare
//! there either came before the wake, and the wake ends its sleep, or comes
//! after it, sees the changed word and does not sleep. In the second case
//! the waiter sees the changed word and never enters the kernel. A waiter
//! also wakes on its timeout, so a caller waits in slices and looks at
//! whatever else can end its wait between them.
use crate::{
    cell,
    protocol::{
        TLShareBufferBankCount, TLShareCellOperationBatch, TLShareCellOperationRead,
        TLShareCellOperationWrite, TLShareCellPayloadBytes, TLShareCellRequest,
        TLShareCellSlotBytes, TLShareDepth, TLSharePayloadBytes, TLShareReadBatchMaximum,
        TLShareResponseWire,
    },
};
use errno::errno;
use std::{
    ffi::{CStr, c_char, c_int},
    mem::offset_of,
    ops::Deref,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    ptr::{self, NonNull},
    sync::{
        Mutex, PoisonError,
        atomic::{AtomicU16, AtomicU32, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

header_constants! {
    /// 'TLRG', the first word of a region.
    TLRegionMagic: c_int = 0x544c_5247;
    TLRegionVersion: c_int = 3;
    TLRegionHeadBytes: c_int = 16 * 1024;
    TLRegionRingDescriptors: c_int = 32;
    TLRegionSeats: c_int = 3;
    /// The slots a seat lists for a read: one for each cell of the longest
    /// read, `TLShareBufferBankCount` banks.
    TLRegionSeatSlots: c_int = 384;
    /// The slots a seat lists for a write's cells that the Agent has not
    /// taken yet.
    TLRegionSeatFeed: c_int = 128;
    /// The slots of a folder lane's slab (cache.rs), and the region that
    /// holds them.
    TLRegionSlots: c_int = 2468;
    TLRegionBytes: c_int = TLRegionHeadBytes + TLRegionSlots * TLShareCellSlotBytes;
    /// The longest name of a shared memory object, PSHMNAMLEN.
    TLRegionNameBytes: c_int = 31;
    // TLRegionState, `TLRegionHead::state`. Pending: no channel is bound to
    // the region yet. Attached: the Agent serves the ring. Lost: the link
    // the folder ran on is retired. Failed: the Agent stopped serving the
    // region, and `error` says why: it could bind no channel to it, or the
    // extension broke the ring's rules or fed its write nothing in time.
    // Detached: the Agent let the region go. Faulted: the Agent closed the
    // folder's channel, alone, for a fault of the peer's, and `error` is
    // its errno: a cell no open request expects, a read whose passes kept
    // failing their checks, or no cell in time. The link is up. After Lost,
    // Failed and Detached the lane has lost its transport; after Faulted it
    // has not, and its session ended for the fault.
    TLRegionStatePending: u32 = 0;
    TLRegionStateAttached: u32 = 1;
    TLRegionStateLost: u32 = 2;
    TLRegionStateFailed: u32 = 3;
    TLRegionStateDetached: u32 = 4;
    TLRegionStateFaulted: u32 = 5;
    // TLRegionOperation, `TLRegionDescriptor::operation`. Open: the seat's
    // request, and for a read its slots, are written, and `a` is how many
    // slots the seat lists. Feed: the seat's feed lists `b` more cells of
    // its write, from the cell whose sequence is `a`. Cancel: the extension
    // gives the seat's request up.
    TLRegionOperationOpen: u32 = 1;
    TLRegionOperationFeed: u32 = 2;
    TLRegionOperationCancel: u32 = 3;
    /// `TLRegionSeat::flags`: the request ended, and `status` holds its
    /// errno, 0 for success. The Agent sets it last.
    TLRegionSeatDone: c_int = 1 << 0;
    /// `TLRegionSeat::flags`: `response` holds a response record.
    TLRegionSeatResponse: c_int = 1 << 1;
    /// `TLRegionSeat::flags`: the server refused the request.
    TLRegionSeatRefused: c_int = 1 << 2;
}

const HEAD: usize = TLRegionHeadBytes as usize;
const RING: usize = TLRegionRingDescriptors as usize;
const SEATS: usize = TLRegionSeats as usize;
/// The slots a seat lists for a read at most.
pub(crate) const SEAT_SLOTS: usize = TLRegionSeatSlots as usize;
/// The slots a seat's feed holds.
pub(crate) const SEAT_FEED: usize = TLRegionSeatFeed as usize;
/// The largest slab slot count a region allows (`geometry`), and the count
/// of 64-bit bitset words needed to track duplicate slots in `landing`.
const MAX_SLOTS: usize = TLRegionSlots as usize;
const SLOT_WORDS: usize = MAX_SLOTS.div_ceil(64);
const _: () = assert!(MAX_SLOTS <= u16::MAX as usize && SLOT_WORDS * 64 >= MAX_SLOTS);
const DESCRIPTOR: usize = size_of::<TLRegionDescriptor>();
const SEAT: usize = size_of::<TLRegionSeat>();
/// A request record, as a REQUEST cell carries it.
pub(crate) const REQUEST: usize = size_of::<TLShareCellRequest>();
/// A write's response record.
pub(crate) const RESPONSE: usize = size_of::<TLShareResponseWire>();
/// A cache line of every Mac the product runs on (hw.cachelinesize).
const LINE: usize = 128;
/// A page of those Macs, which a region is whole pages of.
const PAGE: usize = 16 * 1024;
const BATCH: u32 = TLShareCellOperationBatch;
const READ: u32 = TLShareCellOperationRead;
const WRITE: u32 = TLShareCellOperationWrite;
/// How long a waiter loads its word before it sleeps: about what a sleep
/// costs it, since a wake reaches a sleeping thread 11 to 42 us after it and
/// a polling one within a microsecond (measured between two sandboxed
/// processes).
pub(crate) const SPIN: Duration = Duration::from_micros(40);
/// The longest one wait in the kernel lasts, whatever its caller asks.
const LONGEST: Duration = Duration::from_secs(60);

/// One entry of the ring. The extension writes it; the Agent copies it out
/// and checks the copy (`Region::pop`). `id` is the request's ID, which the
/// extension draws, ascending. `a` and `b` are the operation's: OPEN's `a`
/// is how many slots the seat lists and its `b` the time of its push
/// (`Descriptor`), and FEED's `a` and `b` are the sequence of the first
/// cell fed and how many cells are.
#[repr(C, packed)]
pub(crate) struct TLRegionDescriptor {
    pub(crate) operation: u32,
    pub(crate) seat: u32,
    pub(crate) id: u64,
    pub(crate) a: u64,
    pub(crate) b: u64,
}

/// One open request's place in the head.
///
/// The extension writes, and the Agent reads as untrusted input:
/// - `request`: the request record, as a REQUEST cell carries it.
/// - `slots`: `slots[i]` is the slab slot that the read's DATA cell `i` is
///   handed over under. The extension reads only the cells below `ready`.
/// - `feed`: `feed[i % TLRegionSeatFeed]` is the slot that holds the payload
///   of the write's cell `i`, after the room of a cell's header. The slot is
///   the extension's again once `taken` passes `i`.
/// - `sleeping`: nonzero while the extension sleeps on `event`.
///
/// The Agent writes, and the extension reads:
/// - `event`: counts the Agent's changes to this seat and to the head's
///   state. The extension waits on it.
/// - `ready`: the read's cells that are verified and handed over under
///   their slots, counted in order.
/// - `status`: the request's errno once it ended.
/// - `taken`: the write's cells the Agent copied out of their slots.
/// - `rewind` and `pass`: the cell a write goes on from after a window the
///   server found bad, and the count of those windows.
/// - `retries`: the passes of a read the Agent asked the server for again.
/// - `flags`: `TLRegionSeatDone`, `TLRegionSeatResponse` and
///   `TLRegionSeatRefused`.
/// - `serving`: the ID of the request these words describe, and 0 while the
///   seat serves none (the module's "A seat's request").
/// - `response`: a write's response record.
///
/// The extension's words end on the cache line before `event`, so the two
/// processes' stores never share a line.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub(crate) struct TLRegionSeat {
    pub(crate) request: TLShareCellRequest,
    pub(crate) slots: [u16; SEAT_SLOTS],
    pub(crate) feed: [u16; SEAT_FEED],
    pub(crate) sleeping: u32,
    pub(crate) reservedExtension: [u8; 60],
    pub(crate) event: u32,
    pub(crate) ready: u32,
    pub(crate) status: u32,
    pub(crate) taken: u32,
    pub(crate) rewind: u32,
    pub(crate) pass: u32,
    pub(crate) retries: u32,
    pub(crate) flags: u32,
    pub(crate) serving: u64,
    pub(crate) reservedWords: [u8; 24],
    pub(crate) response: TLShareResponseWire,
    pub(crate) reserved: [u8; 448],
}

/// The head of a region.
///
/// The Agent writes, and the extension reads:
/// - `magic`, `version`, `regionBytes`, `slotBytes` and `slots`, once,
///   before the region's name leaves the Agent. The extension checks them
///   when it maps the region.
/// - `channel`: the channel bound to the region.
/// - `state` and `error`: a `TLRegionState`, and the errno of one that is
///   lost, failed or faulted.
/// - `waiting`: the number of the wait the Agent's thread is about to
///   begin, and 0 while it does not wait (the module's "The ring").
/// - `head`: the count of the descriptors the Agent took.
/// - `cells`: for each slab slot, where the cell is that the Agent verified
///   for it (the module's "Handing a cell over").
///
/// The extension writes, and the Agent reads as untrusted input:
/// - `tail`: the count of the descriptors the extension wrote.
/// - `rung`: the number of the last wait the extension rang for. The Agent
///   never reads it.
/// - `ring`: the descriptors.
///
/// `seats` are each side's by member (`TLRegionSeat`). `tail` and `head`
/// share a line: each push loads one and stores the other, and each take
/// does the reverse, so one line moves between the processes instead of two.
/// `waiting` and `rung` are on that line too: a push that loads `waiting`
/// finds it there.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub(crate) struct TLRegionHead {
    pub(crate) magic: u32,
    pub(crate) version: u32,
    pub(crate) regionBytes: u64,
    pub(crate) slotBytes: u32,
    pub(crate) slots: u32,
    pub(crate) channel: u32,
    pub(crate) state: u32,
    pub(crate) error: u32,
    pub(crate) waiting: u32,
    pub(crate) reservedAgent: [u8; 24],
    pub(crate) tail: u32,
    pub(crate) head: u32,
    pub(crate) rung: u32,
    pub(crate) reservedRing: [u8; 52],
    pub(crate) ring: [TLRegionDescriptor; RING],
    pub(crate) seats: [TLRegionSeat; SEATS],
    pub(crate) cells: [u16; TLRegionSlots as usize],
    pub(crate) reservedCells: [u8; 56],
    pub(crate) adviceEnable: u32,
    pub(crate) reservedAdviceEnable: [u8; 124],
    pub(crate) adviceSequence: u32,
    pub(crate) reservedAdviceSequence: u32,
    pub(crate) adviceFile: u64,
    pub(crate) adviceSize: u64,
    pub(crate) adviceOffset: u64,
    pub(crate) adviceIssuedNS: u64,
    pub(crate) advicePathLength: u64,
    pub(crate) advicePath: [u8; 1024],
    pub(crate) reserved: [u64; 362],
}

core_layout! {
    TLRegionDescriptor(TLRegionDescriptor): size 32, align 1 {
        operation: 0,
        seat: 4,
        id: 8,
        a: 16,
        b: 24,
    }
    TLRegionSeat(TLRegionSeat): size 2048, align 1 {
        request: 0,
        slots: 320,
        feed: 1088,
        sleeping: 1344,
        reservedExtension: 1348,
        event: 1408,
        ready: 1412,
        status: 1416,
        taken: 1420,
        rewind: 1424,
        pass: 1428,
        retries: 1432,
        flags: 1436,
        serving: 1440,
        reservedWords: 1448,
        response: 1472,
        reserved: 1600,
    }
    TLRegionHead(TLRegionHead): size 16384, align 1 {
        magic: 0,
        version: 4,
        regionBytes: 8,
        slotBytes: 16,
        slots: 20,
        channel: 24,
        state: 28,
        error: 32,
        waiting: 36,
        reservedAgent: 40,
        tail: 64,
        head: 68,
        rung: 72,
        reservedRing: 76,
        ring: 128,
        seats: 1152,
        cells: 7296,
        reservedCells: 12232,
        adviceEnable: 12288,
        reservedAdviceEnable: 12292,
        adviceSequence: 12416,
        reservedAdviceSequence: 12420,
        adviceFile: 12424,
        adviceSize: 12432,
        adviceOffset: 12440,
        adviceIssuedNS: 12448,
        advicePathLength: 12456,
        advicePath: 12464,
        reserved: 13488,
    }
}

const RING_AT: usize = offset_of!(TLRegionHead, ring);
const CELLS_AT: usize = offset_of!(TLRegionHead, cells);
const SEATS_AT: usize = offset_of!(TLRegionHead, seats);

// The head is the records above and whole pages, and so is a folder lane's
// region, whose slots are a cell's.
const _: () = assert!(size_of::<TLRegionHead>() == HEAD && HEAD.is_multiple_of(PAGE));
const _: () = assert!(
    TLRegionBytes as usize == HEAD + TLRegionSlots as usize * TLShareCellSlotBytes as usize
        && (TLRegionBytes as usize).is_multiple_of(PAGE)
        && TLRegionSlots as usize <= u16::MAX as usize
);
// A count that wraps at 2^32 still finds its place in the ring.
const _: () = assert!(RING.is_power_of_two() && SEAT_FEED.is_power_of_two());
// A seat lists a slot for every cell of the longest read, and of the longest
// batch.
const _: () = assert!(
    SEAT_SLOTS as u64 * TLShareCellPayloadBytes as u64
        == TLShareBufferBankCount as u64 * TLShareDepth as u64 * TLSharePayloadBytes as u64
);
const _: () = assert!(
    TLShareReadBatchMaximum as u64 * TLSharePayloadBytes as u64
        <= SEAT_SLOTS as u64 * TLShareCellPayloadBytes as u64
);
// Every word is at its natural alignment from the start of a mapping, which
// is a page's: the head's, the ring's and each seat's.
const _: () = {
    const fn aligned(mut at: &[usize], alignment: usize) {
        while let [first, rest @ ..] = at {
            assert!(first.is_multiple_of(alignment));
            at = rest;
        }
    }
    aligned(
        &[
            offset_of!(TLRegionHead, magic),
            offset_of!(TLRegionHead, version),
            offset_of!(TLRegionHead, slotBytes),
            offset_of!(TLRegionHead, slots),
            offset_of!(TLRegionHead, channel),
            offset_of!(TLRegionHead, state),
            offset_of!(TLRegionHead, error),
            offset_of!(TLRegionHead, waiting),
            offset_of!(TLRegionHead, tail),
            offset_of!(TLRegionHead, head),
            offset_of!(TLRegionHead, rung),
            offset_of!(TLRegionHead, adviceEnable),
            offset_of!(TLRegionHead, adviceSequence),
            RING_AT + offset_of!(TLRegionDescriptor, operation),
            RING_AT + offset_of!(TLRegionDescriptor, seat),
            SEATS_AT + offset_of!(TLRegionSeat, sleeping),
            SEATS_AT + offset_of!(TLRegionSeat, event),
            SEATS_AT + offset_of!(TLRegionSeat, ready),
            SEATS_AT + offset_of!(TLRegionSeat, status),
            SEATS_AT + offset_of!(TLRegionSeat, taken),
            SEATS_AT + offset_of!(TLRegionSeat, rewind),
            SEATS_AT + offset_of!(TLRegionSeat, pass),
            SEATS_AT + offset_of!(TLRegionSeat, retries),
            SEATS_AT + offset_of!(TLRegionSeat, flags),
        ],
        align_of::<AtomicU32>(),
    );
    aligned(
        &[
            offset_of!(TLRegionHead, regionBytes),
            offset_of!(TLRegionHead, adviceFile),
            offset_of!(TLRegionHead, adviceSize),
            offset_of!(TLRegionHead, adviceOffset),
            offset_of!(TLRegionHead, adviceIssuedNS),
            offset_of!(TLRegionHead, advicePathLength),
            offset_of!(TLRegionHead, advicePath),
            RING_AT + offset_of!(TLRegionDescriptor, id),
            RING_AT + offset_of!(TLRegionDescriptor, a),
            RING_AT + offset_of!(TLRegionDescriptor, b),
            SEATS_AT + offset_of!(TLRegionSeat, serving),
            // The next descriptor's words, and the next seat's.
            DESCRIPTOR,
            SEAT,
        ],
        align_of::<AtomicU64>(),
    );
    aligned(
        &[
            SEATS_AT + offset_of!(TLRegionSeat, slots),
            SEATS_AT + offset_of!(TLRegionSeat, feed),
        ],
        align_of::<AtomicU16>(),
    );
};
// The ring and each seat start a cache line, and in a seat the extension's
// last word and the Agent's first are on two.
const _: () = assert!(
    RING_AT.is_multiple_of(LINE)
        && SEATS_AT.is_multiple_of(LINE)
        && SEAT.is_multiple_of(LINE)
        && offset_of!(TLRegionSeat, event).is_multiple_of(LINE)
        && offset_of!(TLRegionSeat, sleeping) + size_of::<u32>() <= offset_of!(TLRegionSeat, event)
        && offset_of!(TLRegionSeat, response) + RESPONSE <= offset_of!(TLRegionSeat, reserved)
        && offset_of!(TLRegionHead, adviceEnable).is_multiple_of(LINE)
        && offset_of!(TLRegionHead, adviceSequence).is_multiple_of(LINE)
        && offset_of!(TLRegionHead, adviceEnable) + size_of::<u32>()
            <= offset_of!(TLRegionHead, adviceSequence)
);

/// One entry of the ring, in host order. Its fields are whatever the
/// extension wrote, but an operation and a seat that `pop` checked.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Descriptor {
    /// A `TLRegionOperation`.
    pub(crate) operation: u32,
    /// Below `TLRegionSeats`.
    pub(crate) seat: u32,
    /// The request's ID.
    pub(crate) id: u64,
    /// OPEN: how many slots the seat lists. FEED: the sequence of the first
    /// cell fed.
    pub(crate) a: u64,
    /// OPEN: CLOCK_UPTIME_RAW in nanoseconds at the push, which the Agent
    /// reads only to time the OPEN's wait in the ring. FEED: how many cells
    /// are fed.
    pub(crate) b: u64,
}

/// One of the words of a seat that the Agent stores while it serves the
/// seat's request, and that the extension loads (`TLRegionSeat`). `begin`
/// zeroes them all. The seat's other words are `begin`'s, `finish`'s and
/// `signal`'s to store.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Word {
    Ready,
    Taken,
    Rewind,
    Pass,
    Retries,
}
impl Word {
    /// Where the word is in its seat.
    const fn at(self) -> usize {
        match self {
            Self::Ready => offset_of!(TLRegionSeat, ready),
            Self::Taken => offset_of!(TLRegionSeat, taken),
            Self::Rewind => offset_of!(TLRegionSeat, rewind),
            Self::Pass => offset_of!(TLRegionSeat, pass),
            Self::Retries => offset_of!(TLRegionSeat, retries),
        }
    }
}

/// The index of a slab slot that one of a region's checks returned: it is
/// below that region's count of slots.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Slot(u16);
impl Slot {
    /// The slot's index.
    pub(crate) fn index(self) -> u16 {
        self.0
    }
}

/// The slots one check returned, in the order their list gave them: at most
/// `N`.
#[derive(Debug)]
pub(crate) struct Slots<const N: usize> {
    count: usize,
    slots: [Slot; N],
}
impl<const N: usize> Deref for Slots<N> {
    type Target = [Slot];
    fn deref(&self) -> &[Slot] {
        &self.slots[..self.count]
    }
}

/// The length of the region whose slab is `slots` slots of `slot_bytes`.
/// None for no slots, for more than the head's table of cells has entries
/// for, for a slot of no bytes or of more than its word in the head holds,
/// and for more than a mapping may be.
fn geometry(slots: u64, slot_bytes: u64) -> Option<usize> {
    if slots == 0
        || slots > TLRegionSlots as u64
        || slot_bytes == 0
        || slot_bytes > u64::from(u32::MAX)
    {
        return None;
    }
    let bytes = (HEAD as u64).checked_add(slots.checked_mul(slot_bytes)?)?;
    usize::try_from(bytes)
        .ok()
        .filter(|&bytes| bytes <= isize::MAX as usize)
}

/// A shared memory object's name: 1 to `TLRegionNameBytes` bytes. In the
/// sandbox it also starts with an App Group's identifier and a slash, which
/// the kernel checks.
fn named(name: &CStr) -> Result<(), c_int> {
    match name.to_bytes().len() {
        0 => Err(libc::EINVAL),
        length if length > TLRegionNameBytes as usize => Err(libc::ENAMETOOLONG),
        _ => Ok(()),
    }
}

/// Unlinks the shared memory object `name`. Its mappings stay; no process
/// can open it again. The Agent calls this once the extension has mapped the
/// region, and for a region it gave up.
pub(crate) fn unlink(name: &CStr) -> Result<(), c_int> {
    named(name)?;
    // SAFETY: a terminated name.
    if unsafe { libc::shm_unlink(name.as_ptr()) } != 0 {
        return Err(errno().0);
    }
    Ok(())
}

/// Blocks while `word` holds `seen`, for at most `timeout` and at most
/// LONGEST, and returns what the word holds then. A wait can end early with
/// the word unchanged, so its caller compares. The word is in memory two
/// processes may share. An errno is the kernel's refusal of the wait itself.
pub(crate) fn wait(word: &AtomicU32, seen: u32, timeout: Duration) -> Result<u32, c_int> {
    let nanoseconds = timeout.min(LONGEST).as_nanos() as u64;
    if nanoseconds != 0 {
        // SAFETY: a live, aligned 32-bit word, which the kernel only reads.
        let woken = unsafe {
            libc::os_sync_wait_on_address_with_timeout(
                word.as_ptr().cast(),
                u64::from(seen),
                size_of::<u32>(),
                libc::OS_SYNC_WAIT_ON_ADDRESS_SHARED,
                libc::OS_CLOCK_MACH_ABSOLUTE_TIME,
                nanoseconds,
            )
        };
        if woken < 0 {
            match errno().0 {
                // The timeout, a signal, or a page the kernel found not
                // mapped here, which the load below maps.
                libc::ETIMEDOUT | libc::EINTR | libc::EFAULT => {}
                error => return Err(error),
            }
        }
    }
    Ok(word.load(Ordering::Acquire))
}

/// How one of the extension's waits on a seat's event went
/// (`Region::await_event`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum EventWait {
    /// The event had changed already: no wait.
    AtOnce,
    /// The event changed while the wait spun, or before it slept.
    Spun,
    /// The wait slept in the kernel, for this long.
    Slept(Duration),
}
// The extension's waits on a seat's event that did not find it changed at
// once, those of them that slept in the kernel, and the time they slept:
// process totals, which the read profile reports (read_profile.rs). They
// are counted here, where the wait is, as this module is also compiled
// alone into a test of two processes.
static EVENT_WAITS: AtomicU64 = AtomicU64::new(0);
static EVENT_SLEEPS: AtomicU64 = AtomicU64::new(0);
static EVENT_SLEEP_NS: AtomicU64 = AtomicU64::new(0);
/// Counts a wait on a seat's event that did not find it changed at once,
/// and its sleep, if it slept.
fn count(wait: EventWait) {
    if wait == EventWait::AtOnce {
        return;
    }
    EVENT_WAITS.fetch_add(1, Ordering::Relaxed);
    if let EventWait::Slept(slept) = wait {
        EVENT_SLEEPS.fetch_add(1, Ordering::Relaxed);
        let nanoseconds = u64::try_from(slept.as_nanos()).unwrap_or(u64::MAX);
        EVENT_SLEEP_NS.fetch_add(nanoseconds, Ordering::Relaxed);
    }
}
/// The waits, the sleeps and the nanoseconds slept so far.
pub(crate) fn event_waits() -> [u64; 3] {
    [&EVENT_WAITS, &EVENT_SLEEPS, &EVENT_SLEEP_NS].map(|count| count.load(Ordering::Relaxed))
}

/// Wakes a thread that waits on `word`, in this process or in another that
/// maps the same memory. Waking no one is not an error.
pub(crate) fn wake(word: &AtomicU32) {
    // SAFETY: the address of a live word, which names the waiters and is not
    // read.
    unsafe {
        libc::os_sync_wake_by_address_any(
            word.as_ptr().cast(),
            size_of::<u32>(),
            libc::OS_SYNC_WAKE_BY_ADDRESS_SHARED,
        )
    };
}

/// The primary's latest kernel read hint, kept in the head: it takes no seat or
/// slab space. The Agent owns `adviceEnable` on its own 128-byte cache line;
/// the extension writes `adviceSequence` through `advicePath` on the following
/// line. `Region::advice_closed` (an innermost leaf mutex: its holder takes no
/// other lock and wakes waiters only after dropping it) serializes
/// `publish_advice` (under the volume condition) against `retire_advice` (from
/// `Reader::end_port` under the reader/session monitor). Odd sequence means
/// being written. All loads and stores use SeqCst so a concurrent replacement
/// always invalidates the snapshot. Every field still needs validation.
const ADVICE_ENABLE: usize = offset_of!(TLRegionHead, adviceEnable);
const SEQUENCE: usize = offset_of!(TLRegionHead, adviceSequence);
const ADVICE_FILE: usize = offset_of!(TLRegionHead, adviceFile);
const ADVICE_SIZE: usize = offset_of!(TLRegionHead, adviceSize);
const ADVICE_OFFSET: usize = offset_of!(TLRegionHead, adviceOffset);
const ADVICE_ISSUED_NS: usize = offset_of!(TLRegionHead, adviceIssuedNS);
const ADVICE_PATH_LEN: usize = offset_of!(TLRegionHead, advicePathLength);
const PATH: usize = offset_of!(TLRegionHead, advicePath);
const PATH_LIMIT: usize = 1024;
const _: () = assert!(PATH + PATH_LIMIT <= HEAD);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Advice {
    pub(crate) file: u64,
    pub(crate) size: u64,
    pub(crate) offset: u64,
    pub(crate) issued_ns: u64,
    pub(crate) path: String,
}

impl Region {
    pub(crate) fn advice_enable(&self, enable: bool) {
        self.word(ADVICE_ENABLE)
            .store(enable as u32, Ordering::SeqCst);
        if !enable {
            wake(self.word(SEQUENCE));
        }
    }
    pub(crate) fn advice_enabled(&self) -> bool {
        self.word(ADVICE_ENABLE).load(Ordering::SeqCst) == 1
    }
    pub(crate) fn advice_sequence(&self) -> u32 {
        self.word(SEQUENCE).load(Ordering::SeqCst)
    }
    pub(crate) fn wait_advice(&self, seen: u32, timeout: Duration) -> Result<u32, c_int> {
        wait(self.word(SEQUENCE), seen, timeout)
    }
    fn write_advice_locked(&self, hint: Option<&Advice>) {
        let sequence = self.word(SEQUENCE);
        let before = self.advice_sequence();
        sequence.store(before.wrapping_add(1), Ordering::SeqCst);
        let length = if let Some(h) = hint.filter(|h| h.path.len() < PATH_LIMIT) {
            for (offset, value) in [
                (ADVICE_FILE, h.file),
                (ADVICE_SIZE, h.size),
                (ADVICE_OFFSET, h.offset),
                (ADVICE_ISSUED_NS, h.issued_ns),
            ] {
                self.long(offset).store(value, Ordering::SeqCst);
            }
            for (i, chunk) in h.path.as_bytes().chunks(8).enumerate() {
                let mut word = [0; 8];
                word[..chunk.len()].copy_from_slice(chunk);
                self.long(PATH + i * 8)
                    .store(u64::from_ne_bytes(word), Ordering::SeqCst);
            }
            h.path.len()
        } else {
            0
        };
        self.long(ADVICE_PATH_LEN)
            .store(length as u64, Ordering::SeqCst);
        sequence.store(before.wrapping_add(2), Ordering::SeqCst);
    }

    pub(crate) fn publish_advice(&self, hint: Option<&Advice>) {
        let closed = self
            .advice_closed
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if *closed {
            return;
        }
        self.write_advice_locked(hint);
        drop(closed);
        wake(self.word(SEQUENCE));
    }

    /// Latches advice publication closed on this region and withdraws any
    /// active hint so no late read completion can re-publish onto a retiring
    /// port.
    pub(crate) fn retire_advice(&self) {
        let mut closed = self
            .advice_closed
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if *closed {
            return;
        }
        *closed = true;
        self.write_advice_locked(None);
        drop(closed);
        wake(self.word(SEQUENCE));
    }

    pub(crate) fn advice_snapshot(&self, seen: u32) -> Option<Advice> {
        if seen & 1 != 0 || self.advice_sequence() != seen || !self.advice_enabled() {
            return None;
        }
        let load = |offset| self.long(offset).load(Ordering::SeqCst);
        let len = usize::try_from(load(ADVICE_PATH_LEN))
            .ok()
            .filter(|n| (1..PATH_LIMIT).contains(n))?;
        let mut path = Vec::with_capacity(len.next_multiple_of(8));
        for i in 0..len.div_ceil(8) {
            path.extend_from_slice(&self.long(PATH + 8 * i).load(Ordering::SeqCst).to_ne_bytes());
        }
        path.truncate(len);
        if !crate::protocol::relative_path(&path, false) {
            return None;
        }
        let hint = Advice {
            file: load(ADVICE_FILE),
            size: load(ADVICE_SIZE),
            offset: load(ADVICE_OFFSET),
            issued_ns: load(ADVICE_ISSUED_NS),
            path: String::from_utf8(path).ok()?,
        };
        (self.advice_sequence() == seen && self.advice_enabled()).then_some(hint)
    }
}

/// One process's mapping of a region. Dropping it unmaps the region and
/// leaves the object and its name.
#[derive(Debug)]
pub(crate) struct Region {
    base: NonNull<u8>,
    bytes: usize,
    /// The geometry, as `create` was given it or `open` checked it. The
    /// head's copy is never read again.
    slots: u16,
    slot_bytes: usize,
    /// The extension's count of the descriptors it wrote, held to write the
    /// next. A leaf lock: its holder calls nothing.
    tail: Mutex<u32>,
    /// The Agent's count of the descriptors it took.
    head: AtomicU32,
    /// Serializes extension advice writes (`publish_advice` / `retire_advice`)
    /// and latches `true` once the port retires. An innermost leaf lock: its
    /// holder touches header atomics alone and never calls out.
    advice_closed: Mutex<bool>,
}
// SAFETY: the mapping is the region's until it drops, and every access to it
// is an atomic's or a raw copy.
unsafe impl Send for Region {}
// SAFETY: as above; the counts kept beside the mapping are locked or atomic.
unsafe impl Sync for Region {}

impl Region {
    /// The Agent's: creates the shared memory object `name`, which must not
    /// exist, mode 0600, as a region of `slots` slots of `slot_bytes`, maps
    /// it and writes its head, state pending. On a failure nothing is left
    /// under the name. EINVAL for an empty name or a geometry no region has,
    /// ENAMETOOLONG for a name the kernel would refuse, else the errno of
    /// the step that failed, with ENOBUFS in place of ENOMEM: an attach's
    /// host takes ENOMEM for a port with no queue pair to give
    /// (endpoint.rs, `creation_error`), and memory the kernel has none of
    /// for a region is not that.
    pub(crate) fn create(name: &CStr, slots: u16, slot_bytes: usize) -> Result<Self, c_int> {
        Self::made(name, slots, slot_bytes).map_err(|error| match error {
            libc::ENOMEM => libc::ENOBUFS,
            error => error,
        })
    }
    /// `create`, with each step's own errno.
    fn made(name: &CStr, slots: u16, slot_bytes: usize) -> Result<Self, c_int> {
        named(name)?;
        let bytes = geometry(u64::from(slots), slot_bytes as u64).ok_or(libc::EINVAL)?;
        let flags = libc::O_RDWR | libc::O_CREAT | libc::O_EXCL;
        // SAFETY: a terminated name; the variadic mode is passed with C
        // integer promotion.
        let fd = unsafe { libc::shm_open(name.as_ptr(), flags, 0o600 as c_int) };
        if fd < 0 {
            return Err(errno().0);
        }
        // SAFETY: shm_open returned this descriptor, which nothing else owns.
        let descriptor = unsafe { OwnedFd::from_raw_fd(fd) };
        // SAFETY: a live descriptor of an object this process just created.
        let sized = unsafe { libc::ftruncate(descriptor.as_raw_fd(), bytes as libc::off_t) };
        let mapped = if sized == 0 {
            Self::map(&descriptor, bytes, slots, slot_bytes)
        } else {
            Err(errno().0)
        };
        let region = match mapped {
            Ok(region) => region,
            Err(error) => {
                // SAFETY: a terminated name, of the object created above.
                unsafe { libc::shm_unlink(name.as_ptr()) };
                return Err(error);
            }
        };
        // A new object is zeros: state pending, an empty ring, idle seats.
        let head = |at| region.word(at);
        head(offset_of!(TLRegionHead, version)).store(TLRegionVersion as u32, Ordering::Relaxed);
        region
            .long(offset_of!(TLRegionHead, regionBytes))
            .store(bytes as u64, Ordering::Relaxed);
        head(offset_of!(TLRegionHead, slotBytes)).store(slot_bytes as u32, Ordering::Relaxed);
        head(offset_of!(TLRegionHead, slots)).store(u32::from(slots), Ordering::Relaxed);
        head(offset_of!(TLRegionHead, magic)).store(TLRegionMagic as u32, Ordering::Release);
        Ok(region)
    }

    /// The extension's: maps the region `name`, which the Agent said is
    /// `bytes` long, and checks it before anything uses it: the object is
    /// this user's and that long, and its head has the magic, the version,
    /// that length and a geometry that makes it. EACCES for another user's
    /// object, EPROTO for one that is not that region, EINVAL for an empty
    /// name or a length no region has, ENAMETOOLONG as `create`, else the
    /// errno of the step that failed.
    pub(crate) fn open(name: &CStr, bytes: usize) -> Result<Self, c_int> {
        named(name)?;
        if bytes <= HEAD || bytes > isize::MAX as usize {
            return Err(libc::EINVAL);
        }
        // SAFETY: a terminated name.
        let fd = unsafe { libc::shm_open(name.as_ptr(), libc::O_RDWR) };
        if fd < 0 {
            return Err(errno().0);
        }
        // SAFETY: shm_open returned this descriptor, which nothing else owns.
        let descriptor = unsafe { OwnedFd::from_raw_fd(fd) };
        let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: a live descriptor and a writable stat record.
        if unsafe { libc::fstat(descriptor.as_raw_fd(), metadata.as_mut_ptr()) } != 0 {
            return Err(errno().0);
        }
        // SAFETY: fstat succeeded and initialized the record.
        let metadata = unsafe { metadata.assume_init() };
        // SAFETY: a plain query of this process's effective user.
        if metadata.st_uid != unsafe { libc::geteuid() } {
            return Err(libc::EACCES);
        }
        // SAFETY: a plain query of the page size.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        // The kernel reports an object's length in whole pages.
        let whole = usize::try_from(page)
            .ok()
            .and_then(|page| bytes.checked_next_multiple_of(page));
        if usize::try_from(metadata.st_size).ok() != whole {
            return Err(libc::EPROTO);
        }
        let mut region = Self::map(&descriptor, bytes, 0, 0)?;
        let head = |at| region.word(at).load(Ordering::Acquire);
        let slots = head(offset_of!(TLRegionHead, slots));
        let slot_bytes = head(offset_of!(TLRegionHead, slotBytes));
        let length = region
            .long(offset_of!(TLRegionHead, regionBytes))
            .load(Ordering::Relaxed);
        if head(offset_of!(TLRegionHead, magic)) != TLRegionMagic as u32
            || head(offset_of!(TLRegionHead, version)) != TLRegionVersion as u32
            || length != bytes as u64
            || geometry(u64::from(slots), u64::from(slot_bytes)) != Some(bytes)
        {
            return Err(libc::EPROTO);
        }
        let tail = head(offset_of!(TLRegionHead, tail));
        region.slots = slots as u16;
        region.slot_bytes = slot_bytes as usize;
        region.tail = Mutex::new(tail);
        Ok(region)
    }

    /// Maps `bytes` of the object shared, readable and writable.
    fn map(
        descriptor: &OwnedFd,
        bytes: usize,
        slots: u16,
        slot_bytes: usize,
    ) -> Result<Self, c_int> {
        // SAFETY: a live descriptor; the kernel picks the address of a new
        // mapping, and refuses one longer than the object.
        let base = unsafe {
            libc::mmap(
                ptr::null_mut(),
                bytes,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                descriptor.as_raw_fd(),
                0,
            )
        };
        if base == libc::MAP_FAILED {
            return Err(errno().0);
        }
        Ok(Self {
            base: NonNull::new(base.cast()).expect("a successful mmap is never at address zero"),
            bytes,
            slots,
            slot_bytes,
            tail: Mutex::new(0),
            head: AtomicU32::new(0),
            advice_closed: Mutex::new(false),
        })
    }

    /// The region's length, head and slab.
    pub(crate) fn bytes(&self) -> usize {
        self.bytes
    }
    /// The slab's slots.
    pub(crate) fn slots(&self) -> u16 {
        self.slots
    }
    /// The length of each slot.
    pub(crate) fn slot_bytes(&self) -> usize {
        self.slot_bytes
    }
    /// The extension's: where the slab starts, for the pool it keeps over
    /// it. The slab is `slots()` slots of `slot_bytes()`.
    pub(crate) fn slab(&self) -> *mut u8 {
        // SAFETY: a region is longer than its head.
        unsafe { self.base.as_ptr().add(HEAD) }
    }
    /// The Agent's: where `slot` starts, for the raw copy of one cell into
    /// it or of one payload out of it. The slot is `slot_bytes()` long.
    pub(crate) fn slot(&self, slot: Slot) -> *mut u8 {
        // A slot another region checked is not this one's.
        assert!(slot.0 < self.slots);
        // SAFETY: the geometry held every slot within the mapping.
        unsafe { self.slab().add(slot.0 as usize * self.slot_bytes) }
    }

    /// The Agent's: says that the cell it verified for `slot` is in slot
    /// `link` of its link's slab, before it counts the cell ready.
    pub(crate) fn hand(&self, slot: Slot, link: u16) {
        // A slot another region checked is not this one's.
        assert!(slot.0 < self.slots && link < u16::MAX);
        self.short(CELLS_AT + 2 * slot.0 as usize)
            .store(link + 1, Ordering::Release);
    }
    /// The extension's: the slot of its link's slab that holds the cell the
    /// Agent verified for slab slot `slot`, or None for a slot it handed no
    /// cell for. The caller asks only for a cell that a seat's `ready`
    /// counts, and until it lists the slot for another cell.
    pub(crate) fn handed(&self, slot: u16) -> Option<u16> {
        if slot >= self.slots {
            return None;
        }
        self.short(CELLS_AT + 2 * slot as usize)
            .load(Ordering::Acquire)
            .checked_sub(1)
    }
    /// The 32-bit word `at` bytes into the head.
    fn word(&self, at: usize) -> &AtomicU32 {
        assert!(at.is_multiple_of(align_of::<AtomicU32>()) && at + size_of::<u32>() <= HEAD);
        // SAFETY: within the head, which the mapping holds as long as self
        // lives, and aligned, since a mapping starts a page. The other
        // process changes the word only as an atomic does.
        unsafe { &*self.base.as_ptr().add(at).cast::<AtomicU32>() }
    }
    /// The 64-bit word `at` bytes into the head.
    fn long(&self, at: usize) -> &AtomicU64 {
        assert!(at.is_multiple_of(align_of::<AtomicU64>()) && at + size_of::<u64>() <= HEAD);
        // SAFETY: as `word`.
        unsafe { &*self.base.as_ptr().add(at).cast::<AtomicU64>() }
    }
    /// The 16-bit word `at` bytes into the head.
    fn short(&self, at: usize) -> &AtomicU16 {
        assert!(at.is_multiple_of(align_of::<AtomicU16>()) && at + size_of::<u16>() <= HEAD);
        // SAFETY: as `word`.
        unsafe { &*self.base.as_ptr().add(at).cast::<AtomicU16>() }
    }
    /// Where the member at `member` of seat `seat` is in the head.
    fn seat(seat: usize, member: usize) -> usize {
        assert!(seat < SEATS && member < SEAT);
        SEATS_AT + seat * SEAT + member
    }

    // The head's words.

    /// The Agent's: publishes the channel bound to the region.
    pub(crate) fn set_channel(&self, channel: u32) {
        self.word(offset_of!(TLRegionHead, channel))
            .store(channel, Ordering::Release);
    }
    /// The Agent's: publishes the region's state, a `TLRegionState`, with
    /// the errno of one that is lost, failed or faulted, and tells every
    /// seat's waiter.
    pub(crate) fn set_state(&self, state: u32, error: u32) {
        self.word(offset_of!(TLRegionHead, error))
            .store(error, Ordering::Release);
        self.word(offset_of!(TLRegionHead, state))
            .store(state, Ordering::Release);
        for seat in 0..SEATS {
            self.signal(seat);
        }
    }
    /// The extension's view of the channel bound to the region.
    pub(crate) fn channel(&self) -> u32 {
        self.word(offset_of!(TLRegionHead, channel))
            .load(Ordering::Acquire)
    }
    /// The extension's view of the region's state, a `TLRegionState` when
    /// the Agent wrote it.
    pub(crate) fn state(&self) -> u32 {
        self.word(offset_of!(TLRegionHead, state))
            .load(Ordering::Acquire)
    }
    /// The extension's view of the errno of a state that is lost, failed
    /// or faulted. Load the state first: the Agent stores the errno before
    /// it.
    pub(crate) fn error(&self) -> u32 {
        self.word(offset_of!(TLRegionHead, error))
            .load(Ordering::Acquire)
    }

    // The ring.

    /// The extension's: writes `descriptor` into the ring. EAGAIN while the
    /// ring holds `TLRegionRingDescriptors` the Agent has not taken.
    pub(crate) fn push(&self, descriptor: Descriptor) -> Result<(), c_int> {
        self.push_sparing(descriptor, 0)
    }
    /// The extension's: `push`, for a descriptor that leaves `spare` places
    /// of the ring to the descriptors that must find room: EAGAIN unless
    /// the ring has that many places free beside the descriptor's own.
    pub(crate) fn push_sparing(&self, descriptor: Descriptor, spare: u32) -> Result<(), c_int> {
        let mut tail = self.tail.lock().unwrap_or_else(PoisonError::into_inner);
        let head = self
            .word(offset_of!(TLRegionHead, head))
            .load(Ordering::Acquire);
        if tail.wrapping_sub(head) >= (RING as u32).saturating_sub(spare) {
            return Err(libc::EAGAIN);
        }
        let at = RING_AT + *tail as usize % RING * DESCRIPTOR;
        let order = Ordering::Relaxed;
        self.word(at + offset_of!(TLRegionDescriptor, operation))
            .store(descriptor.operation, order);
        self.word(at + offset_of!(TLRegionDescriptor, seat))
            .store(descriptor.seat, order);
        self.long(at + offset_of!(TLRegionDescriptor, id))
            .store(descriptor.id, order);
        self.long(at + offset_of!(TLRegionDescriptor, a))
            .store(descriptor.a, order);
        self.long(at + offset_of!(TLRegionDescriptor, b))
            .store(descriptor.b, order);
        *tail = tail.wrapping_add(1);
        // Sequentially consistent, as the load in `rings` that follows it:
        // the module's "The ring".
        self.word(offset_of!(TLRegionHead, tail))
            .store(*tail, Ordering::SeqCst);
        Ok(())
    }
    /// The extension's, after a push: whether the Agent's thread waits, or
    /// is about to, in a wait no push has rung for yet. The caller then
    /// rings the folder's bell, once for that wait: this notes it as rung.
    pub(crate) fn rings(&self) -> bool {
        let waiting = self
            .word(offset_of!(TLRegionHead, waiting))
            .load(Ordering::SeqCst);
        // A swap, so that of two pushes that see the same wait one rings.
        waiting != 0
            && self
                .word(offset_of!(TLRegionHead, rung))
                .swap(waiting, Ordering::Relaxed)
                != waiting
    }

    /// The Agent's, on the thread that serves the ring, before it waits:
    /// publishes `wait`, the wait's number, which is never 0, so that a push
    /// from here on rings the folder's bell, and says whether a descriptor
    /// it has not taken is in the ring already, in which case the thread
    /// does not wait. `tail` is the extension's to write, so a wrong one
    /// costs the thread a turn and nothing else.
    pub(crate) fn arm(&self, wait: u32) -> bool {
        self.word(offset_of!(TLRegionHead, waiting))
            .store(wait, Ordering::SeqCst);
        let tail = self
            .word(offset_of!(TLRegionHead, tail))
            .load(Ordering::SeqCst);
        tail != self.head.load(Ordering::Relaxed)
    }
    /// The Agent's, once its thread waits no more: a push rings nothing.
    pub(crate) fn disarm(&self) {
        self.word(offset_of!(TLRegionHead, waiting))
            .store(0, Ordering::Relaxed);
    }
    /// The Agent's, on the thread that serves the ring: whether a
    /// descriptor it has not taken is in the ring, without taking it.
    /// `tail` is the extension's to write, so a wrong one costs the thread a
    /// turn and nothing else.
    pub(crate) fn pending(&self) -> bool {
        let tail = self
            .word(offset_of!(TLRegionHead, tail))
            .load(Ordering::Acquire);
        tail != self.head.load(Ordering::Relaxed)
    }

    /// The extension's: the Agent's count of the descriptors it took, to
    /// wait on while the ring is full (`wait`). The Agent stores the count
    /// and wakes no one, so a wait on it is a look every so often.
    pub(crate) fn taken(&self) -> &AtomicU32 {
        self.word(offset_of!(TLRegionHead, head))
    }

    /// The Agent's, on the one thread that serves the ring: takes the
    /// oldest descriptor, or None from an empty ring. It copies the
    /// descriptor out and checks the copy. EPROTO, with nothing taken, for a
    /// tail that is not 0 to `TLRegionRingDescriptors` past the Agent's
    /// head, an operation that is none, or a seat the head has not.
    pub(crate) fn pop(&self) -> Result<Option<Descriptor>, c_int> {
        let head = self.head.load(Ordering::Relaxed);
        let tail = self
            .word(offset_of!(TLRegionHead, tail))
            .load(Ordering::Acquire);
        let waiting = tail.wrapping_sub(head);
        if waiting == 0 {
            return Ok(None);
        }
        if waiting > RING as u32 {
            return Err(libc::EPROTO);
        }
        let at = RING_AT + head as usize % RING * DESCRIPTOR;
        let order = Ordering::Relaxed;
        let descriptor = Descriptor {
            operation: self
                .word(at + offset_of!(TLRegionDescriptor, operation))
                .load(order),
            seat: self
                .word(at + offset_of!(TLRegionDescriptor, seat))
                .load(order),
            id: self
                .long(at + offset_of!(TLRegionDescriptor, id))
                .load(order),
            a: self
                .long(at + offset_of!(TLRegionDescriptor, a))
                .load(order),
            b: self
                .long(at + offset_of!(TLRegionDescriptor, b))
                .load(order),
        };
        let known = [
            TLRegionOperationOpen,
            TLRegionOperationFeed,
            TLRegionOperationCancel,
        ]
        .contains(&descriptor.operation);
        if !known || descriptor.seat as usize >= SEATS {
            return Err(libc::EPROTO);
        }
        let next = head.wrapping_add(1);
        self.head.store(next, Ordering::Relaxed);
        self.word(offset_of!(TLRegionHead, head))
            .store(next, Ordering::Release);
        Ok(Some(descriptor))
    }

    // A seat, as the extension writes it.

    /// The extension's: writes the seat's request record, before the OPEN
    /// that names the seat.
    pub(crate) fn put_request(&self, seat: usize, record: &[u8; REQUEST]) {
        let at = Self::seat(seat, offset_of!(TLRegionSeat, request));
        // SAFETY: the record's place is within the head, and nothing holds
        // a reference to it.
        unsafe { ptr::copy_nonoverlapping(record.as_ptr(), self.base.as_ptr().add(at), REQUEST) };
    }
    /// The extension's: lists the slots of the seat's read, in the order of
    /// its cells, before the OPEN that names the seat. At most
    /// `TLRegionSeatSlots`.
    pub(crate) fn put_slots(&self, seat: usize, slots: &[u16]) {
        assert!(slots.len() <= SEAT_SLOTS);
        let at = Self::seat(seat, offset_of!(TLRegionSeat, slots));
        for (index, slot) in slots.iter().enumerate() {
            self.short(at + index * size_of::<u16>())
                .store(*slot, Ordering::Relaxed);
        }
    }
    /// The extension's: lists `slot` as the one that holds the payload of
    /// the cell `sequence` of the seat's write, before the FEED that covers
    /// the cell. The place is free once the Agent took the cell
    /// `TLRegionSeatFeed` before it.
    pub(crate) fn put_feed(&self, seat: usize, sequence: u64, slot: u16) {
        let at = Self::seat(seat, offset_of!(TLRegionSeat, feed));
        self.short(at + (sequence % SEAT_FEED as u64) as usize * size_of::<u16>())
            .store(slot, Ordering::Relaxed);
    }

    // A seat, as the Agent checks it.

    /// The Agent's: the seat's request record, copied out and decoded by the
    /// cell's rules (`cell::request`). EPROTO for a record they refuse.
    pub(crate) fn request(&self, seat: usize) -> Result<cell::Request, c_int> {
        let at = Self::seat(seat, offset_of!(TLRegionSeat, request));
        let mut record = [0_u8; REQUEST];
        // SAFETY: the record's place is within the head; the copy reads it
        // through no reference, whatever the extension writes meanwhile.
        unsafe {
            ptr::copy_nonoverlapping(self.base.as_ptr().add(at), record.as_mut_ptr(), REQUEST)
        };
        cell::request(&record).ok_or(libc::EPROTO)
    }

    /// The Agent's: the slots the seat lists for the DATA cells of
    /// `request`, a copy `request` returned, where `count` is how many the
    /// OPEN said it lists. A batch needs one for each cell of each entry, a
    /// READ one for each cell of its range, a WRITE none. EPROTO unless
    /// `count` is what the request needs, a seat can list that many, every
    /// slot is one of the slab's and none is listed twice.
    pub(crate) fn landing(
        &self,
        seat: usize,
        request: &cell::Request,
        count: u64,
    ) -> Result<Slots<SEAT_SLOTS>, c_int> {
        let needed: u64 = match request.operation {
            BATCH => request
                .entries()
                .iter()
                .map(|entry| cell::cells(u64::from(entry.length)))
                .sum(),
            READ => cell::cells(request.length),
            _ => 0,
        };
        if count != needed || needed > SEAT_SLOTS as u64 {
            return Err(libc::EPROTO);
        }
        let at = Self::seat(seat, offset_of!(TLRegionSeat, slots));
        let mut out = Slots {
            count: needed as usize,
            slots: [Slot(0); SEAT_SLOTS],
        };
        // One bit for each slot a region's slab can have (bounded by
        // `TLRegionSlots` in `geometry`).
        debug_assert!(self.slots as usize <= MAX_SLOTS);
        let mut listed = [0_u64; SLOT_WORDS];
        for (index, place) in out.slots[..needed as usize].iter_mut().enumerate() {
            let slot = self
                .short(at + index * size_of::<u16>())
                .load(Ordering::Relaxed);
            if slot >= self.slots {
                return Err(libc::EPROTO);
            }
            let (word, bit) = (slot as usize / 64, 1_u64 << (slot % 64));
            if listed[word] & bit != 0 {
                return Err(libc::EPROTO);
            }
            listed[word] |= bit;
            *place = Slot(slot);
        }
        Ok(out)
    }

    /// The Agent's: the slots the seat's feed lists for `count` cells of the
    /// write `request`, a copy `request` returned, from the cell `first`, as
    /// a FEED's `a` and `b` say. EPROTO unless the request is a write, the
    /// cells are 1 to `TLRegionSeatFeed` of its cells (its table and its
    /// data) and every slot is one of the slab's. A slot may be listed
    /// twice: the Agent only reads a fed slot. Whether `first` is the cell
    /// the write is at is the caller's to check.
    pub(crate) fn fed(
        &self,
        seat: usize,
        request: &cell::Request,
        first: u64,
        count: u64,
    ) -> Result<Slots<SEAT_FEED>, c_int> {
        let cells = 1 + cell::cells(request.length);
        if request.operation != WRITE
            || !(1..=SEAT_FEED as u64).contains(&count)
            || first.checked_add(count).is_none_or(|end| end > cells)
        {
            return Err(libc::EPROTO);
        }
        let at = Self::seat(seat, offset_of!(TLRegionSeat, feed));
        let mut out = Slots {
            count: count as usize,
            slots: [Slot(0); SEAT_FEED],
        };
        for (index, place) in out.slots[..count as usize].iter_mut().enumerate() {
            let sequence = first + index as u64;
            let slot = self
                .short(at + (sequence % SEAT_FEED as u64) as usize * size_of::<u16>())
                .load(Ordering::Relaxed);
            if slot >= self.slots {
                return Err(libc::EPROTO);
            }
            *place = Slot(slot);
        }
        Ok(out)
    }

    // A seat, as the Agent writes it.

    /// The Agent's, when it takes the OPEN of request `id` for the seat:
    /// zeroes the flags, the status, the counts and the response the request
    /// before left, then publishes `id` as the request the seat serves. In
    /// that order an extension that reads `id` in `serving` reads nothing of
    /// the request before (the module's "A seat's request"). It does not
    /// signal `event`: no waiter makes progress until a count moves or the
    /// request finishes, each of which signals after publishing. EPROTO,
    /// with nothing changed, for an ID of 0, which no request has.
    pub(crate) fn begin(&self, seat: usize, id: u64) -> Result<(), c_int> {
        if id == 0 {
            return Err(libc::EPROTO);
        }
        for member in [
            offset_of!(TLRegionSeat, flags),
            offset_of!(TLRegionSeat, status),
            offset_of!(TLRegionSeat, ready),
            offset_of!(TLRegionSeat, taken),
            offset_of!(TLRegionSeat, rewind),
            offset_of!(TLRegionSeat, pass),
            offset_of!(TLRegionSeat, retries),
        ] {
            self.word(Self::seat(seat, member))
                .store(0, Ordering::Release);
        }
        let at = Self::seat(seat, offset_of!(TLRegionSeat, response));
        // SAFETY: the record's place is within the head, and nothing holds
        // a reference to it.
        unsafe { ptr::write_bytes(self.base.as_ptr().add(at), 0, RESPONSE) };
        self.long(Self::seat(seat, offset_of!(TLRegionSeat, serving)))
            .store(id, Ordering::Release);
        Ok(())
    }
    /// The Agent's: publishes one of the counts of the request the seat
    /// serves. `signal` then tells the extension.
    pub(crate) fn set(&self, seat: usize, word: Word, value: u32) {
        self.word(Self::seat(seat, word.at()))
            .store(value, Ordering::Release);
    }
    /// The Agent's, when the request the seat serves ends: writes the
    /// response record, if the request has one, and the status, 0 or an
    /// errno, then the flags (Done, Response with a record, Refused for a
    /// request the server refused), then tells the extension. The counts the
    /// request reached are stored before. In that order an extension that
    /// reads Done reads the result whole.
    pub(crate) fn finish(
        &self,
        seat: usize,
        status: u32,
        refused: bool,
        response: Option<&[u8; RESPONSE]>,
    ) {
        let mut flags = TLRegionSeatDone as u32;
        if let Some(record) = response {
            let at = Self::seat(seat, offset_of!(TLRegionSeat, response));
            // SAFETY: the record's place is within the head, and nothing
            // holds a reference to it.
            unsafe {
                ptr::copy_nonoverlapping(record.as_ptr(), self.base.as_ptr().add(at), RESPONSE)
            };
            flags |= TLRegionSeatResponse as u32;
        }
        if refused {
            flags |= TLRegionSeatRefused as u32;
        }
        self.word(Self::seat(seat, offset_of!(TLRegionSeat, status)))
            .store(status, Ordering::Release);
        self.word(Self::seat(seat, offset_of!(TLRegionSeat, flags)))
            .store(flags, Ordering::Release);
        self.signal(seat);
    }
    /// The Agent's: counts a change to the seat and wakes the extension if
    /// it sleeps on the seat (the module's "Waiting").
    pub(crate) fn signal(&self, seat: usize) {
        let event = self.word(Self::seat(seat, offset_of!(TLRegionSeat, event)));
        event.fetch_add(1, Ordering::SeqCst);
        let sleeping = self.word(Self::seat(seat, offset_of!(TLRegionSeat, sleeping)));
        if sleeping.load(Ordering::SeqCst) != 0 {
            wake(event);
        }
    }

    // A seat, as the extension reads it.

    /// The extension's view of the ID of the request the seat's words
    /// describe, 0 while it serves none. The extension reads the seat's
    /// other words only once this is the ID of the request it opened, and
    /// loads `event` before this, so that a wait on the count it loaded ends
    /// when this changes.
    pub(crate) fn serving(&self, seat: usize) -> u64 {
        self.long(Self::seat(seat, offset_of!(TLRegionSeat, serving)))
            .load(Ordering::Acquire)
    }
    /// The extension's view of the seat's flags: `TLRegionSeatDone`,
    /// `TLRegionSeatResponse` and `TLRegionSeatRefused`. The status and the
    /// response are read after flags that say Done.
    pub(crate) fn flags(&self, seat: usize) -> u32 {
        self.word(Self::seat(seat, offset_of!(TLRegionSeat, flags)))
            .load(Ordering::Acquire)
    }
    /// The extension's view of the status of a request that is Done: 0 or
    /// its errno.
    pub(crate) fn status(&self, seat: usize) -> u32 {
        self.word(Self::seat(seat, offset_of!(TLRegionSeat, status)))
            .load(Ordering::Acquire)
    }
    /// The extension's view of one of the counts of the request the seat
    /// serves.
    pub(crate) fn get(&self, seat: usize, word: Word) -> u32 {
        self.word(Self::seat(seat, word.at()))
            .load(Ordering::Acquire)
    }
    /// The extension's view of the seat's count of changes, to wait on.
    pub(crate) fn event(&self, seat: usize) -> u32 {
        self.word(Self::seat(seat, offset_of!(TLRegionSeat, event)))
            .load(Ordering::Acquire)
    }
    /// The extension's copy of the seat's response record, which holds one
    /// when the flags say Done and Response.
    pub(crate) fn response(&self, seat: usize) -> [u8; RESPONSE] {
        let at = Self::seat(seat, offset_of!(TLRegionSeat, response));
        let mut record = [0_u8; RESPONSE];
        // SAFETY: the record's place is within the head; the copy reads it
        // through no reference.
        unsafe {
            ptr::copy_nonoverlapping(self.base.as_ptr().add(at), record.as_mut_ptr(), RESPONSE)
        };
        record
    }
    /// The extension's, one thread per seat: waits for the seat's count of
    /// changes to differ from `seen`, for at most `timeout`, and returns the
    /// count then, which is still `seen` after a wait that ended on its
    /// time. It loads the count for SPIN, then sleeps (the module's
    /// "Waiting"). An errno is the kernel's refusal of the wait itself. The
    /// read profile counts the wait, unless it found the count changed at
    /// once, and its sleep.
    pub(crate) fn await_event(
        &self,
        seat: usize,
        seen: u32,
        timeout: Duration,
    ) -> Result<u32, c_int> {
        let (result, waited) = self.watch_event(seat, seen, timeout);
        count(waited);
        result
    }
    /// `await_event`'s wait, and how it waited. Only the sleep reads the
    /// clock again, once.
    pub(crate) fn watch_event(
        &self,
        seat: usize,
        seen: u32,
        timeout: Duration,
    ) -> (Result<u32, c_int>, EventWait) {
        let event = self.word(Self::seat(seat, offset_of!(TLRegionSeat, event)));
        let now = event.load(Ordering::Acquire);
        if now != seen {
            return (Ok(now), EventWait::AtOnce);
        }
        let spin = SPIN.min(timeout);
        let start = Instant::now();
        let spun = loop {
            let now = event.load(Ordering::Acquire);
            if now != seen {
                return (Ok(now), EventWait::Spun);
            }
            let spun = start.elapsed();
            if spun >= spin {
                break spun;
            }
            std::hint::spin_loop();
        };
        let sleeping = self.word(Self::seat(seat, offset_of!(TLRegionSeat, sleeping)));
        sleeping.store(1, Ordering::SeqCst);
        let now = event.load(Ordering::SeqCst);
        let waited = if now == seen {
            let result = wait(event, seen, timeout - spin);
            (
                result,
                EventWait::Slept(start.elapsed().saturating_sub(spun)),
            )
        } else {
            (Ok(now), EventWait::Spun)
        };
        sleeping.store(0, Ordering::SeqCst);
        waited
    }
}
impl Drop for Region {
    fn drop(&mut self) {
        // SAFETY: the region's own mapping of exactly `bytes`; no reference
        // into it outlives self.
        unsafe { libc::munmap(self.base.as_ptr().cast(), self.bytes) };
    }
}

/// shm_open(2) with its mode as an argument like any other
/// (Core/RotorFSCore.h): the descriptor, or -1 with errno set. Swift cannot
/// call a variadic function, and this one's mode is variadic. A test-only
/// export: the product core's tests make a region's name exist with it, and
/// ask whether it does (Tests/TLProductCoreTests.swift).
///
/// # Safety
/// `name` is a terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSharedMemoryOpen(
    name: *const c_char,
    flags: c_int,
    mode: c_int,
) -> c_int {
    // SAFETY: the caller's terminated name; shm_open reads a mode only when
    // the flags ask it to create.
    unsafe { libc::shm_open(name, flags, mode) }
}

#[cfg(test)]
mod advice_retire_tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn retire_advice_withdraws_and_latches_closed() {
        let name = CString::new(format!("/rfs-retire-{}", std::process::id())).unwrap();
        let _ = unlink(&name);
        let agent = Region::create(&name, 4, 4096).expect("create region");
        let extension = Region::open(&name, agent.bytes()).expect("open region");
        let _ = unlink(&name);

        agent.advice_enable(true);
        let hint = Advice {
            file: 42,
            size: 256 * 1024 * 1024,
            offset: 64 * 1024 * 1024,
            issued_ns: 123,
            path: "fixture".into(),
        };
        extension.publish_advice(Some(&hint));
        let published = agent.advice_sequence();
        assert_eq!(published & 1, 0);
        assert_eq!(agent.advice_snapshot(published), Some(hint.clone()));

        extension.retire_advice();
        let retired = agent.advice_sequence();
        assert_eq!(retired & 1, 0);
        assert_ne!(retired, published);
        assert_eq!(agent.advice_snapshot(retired), None);

        // Late publishes and repeated retires after retirement are ignored.
        extension.publish_advice(Some(&hint));
        extension.retire_advice();
        assert_eq!(agent.advice_sequence(), retired);
        assert_eq!(agent.advice_snapshot(retired), None);
    }
}
