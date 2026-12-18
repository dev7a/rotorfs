//! One mounted folder's client channel on a link the Agent runs (lane.rs):
//! the Agent's half of the folder's requests, between the region the folder's
//! extension shares with the Agent (region.rs) and the link's queue pair.
//!
//! The extension hands over whole requests. It writes a request into one of
//! the region's seats and pushes a descriptor; the channel takes the
//! descriptor, sends the REQUEST, and from there holds every cell that lands
//! for the request to it:
//!
//! - A read, a BATCH or a READ, on seat 0 or 1. The seat lists a slot of the
//!   region's slab for each DATA cell. A cell that is the one the request
//!   expects next, with its payload intact, is handed over under its slot:
//!   it stays in the slot of the link's slab where it landed, which the
//!   extension maps, and the region's table of cells names that slot
//!   (region.rs, "Handing a cell over"). The seat's `ready` counts the
//!   cells that are verified and handed over, in order, and moves only
//!   over whole units: an
//!   entry of a batch, or a group of GROUP cells of a READ. At the end of a
//!   pass, a batch's cells or a READ's window, the channel sends the ACK:
//!   the next cell, which at the request's last cell closes it, or EBADMSG
//!   and the first cell of the first unit with a bad payload, from which the
//!   server sends the pass again. More than RETRIES such passes in a row end
//!   the request with EIO, and the channel with it, as faulted, since the
//!   server still holds the request. A FINAL in place of a read's first
//!   cell is the server's refusal.
//! - A write, on seat 2. The extension prepares each cell's payload in a
//!   slot of the slab and feeds the cells in runs. The channel copies each
//!   payload into a slot of the link's pool, builds the cell's header over
//!   that copy, so the checksum covers what is sent, and queues the cell.
//!   The seat's `taken` counts the cells copied. A window's cells go out,
//!   then the channel holds the rest for the server's ACK. An ACK with
//!   EBADMSG rewinds the write: `rewind` and `taken` are the cell to go on
//!   from, `pass` counts the rewinds, and the extension feeds again from
//!   there. The server's FINAL ends the write, with its response record.
//!   A write whose extension feeds nothing for the stall time, while the
//!   channel has nothing of it to send, closes the channel with ETIMEDOUT.
//!
//!   The extension learns of a rewind and of a write's end only when it
//!   looks at the seat, so runs it fed just before are still in the ring.
//!   They are dropped: after a rewind every run that starts past the cell
//!   named, until the run that starts at it, and after a write's end every
//!   run of that write.
//!
//! A channel has open at most two batches, or two READs, or one write.
//! A request's ID is above every ID the channel took before.
//!
//! The extension gives a request up with a CANCEL descriptor, which names
//! the request's seat and its ID. For the request the seat has open, the
//! channel queues the CANCEL cell, ahead of which the write's DATA cells
//! that wait are dropped, and ends the request on the seat at once, with
//! ECANCELED: the seat is the extension's again, and the slots it listed
//! are written no more. The server still holds the request until it has
//! the CANCEL, and answers with one FINAL, so the channel remembers the
//! request as cancelling: every cell of it that still lands is dropped,
//! uncopied and unchecked, and its FINAL, whatever its status, ends the
//! remembering. A cancelling request is not open: it takes no seat and no
//! place in the rule above. The channel remembers CANCELLING of them at
//! most, and one more closes it with EPROTO.
//!
//! A CANCEL comes too late for a request that ended: a read whose closing
//! ACK is queued, a write whose FINAL landed, or any request the seat no
//! longer serves. It is dropped, and the request ended as it did. One for an
//! ID the channel never took, or with a count, breaks the seat's rules.
//!
//! # Trust
//!
//! The region is the extension's to write, at any time. The channel reads
//! it only through the region's checked copies (`pop`, `request`, `landing`,
//! `fed`), takes a slot's address only from an index one of them returned,
//! and copies a fed payload with a raw read. It keeps every count it
//! publishes and never loads one back, and it stores them in an order in
//! which the seat never shows what no request reaches: `ready` only over
//! cells in place, `taken` only over cells fed, a rewind's cell before the
//! count of the pass, and Done after all of them.
//!
//! What a copy fails, and what breaks the rules above, is the extension's
//! fault: the channel publishes the region as failed with EPROTO and asks
//! the lane to close it (`Outbox::close`). The link and its other channels
//! go on.
//!
//! # How the channel ends
//!
//! The region's last state tells the extension which of two things ended
//! its lane (region.rs, `TLRegionState`), and the extension's session ends
//! accordingly (cells/port.rs, `Port::lost`):
//!
//! - The lane lost its transport. Lost: the link retired, whatever retired
//!   it (`end` with `lost`). Failed: the channel closed alone for what the
//!   extension did, a descriptor or a seat that breaks the rules above
//!   (EPROTO) or a write it fed nothing of for the stall time (ETIMEDOUT).
//!   Detached: the lane let the channel go while it served the region.
//! - The peer is at fault, and the link is up. Faulted, with the fault's
//!   errno, for every close the server causes: a cell that no open request
//!   expects, or that is not the cell its request expects next, a FINAL or
//!   an ACK that breaks the rules of its read or write, a FINAL's response
//!   record that is damaged or names another write or another handle (all
//!   EPROTO, through `land`'s error); a read whose passes failed their
//!   checks more than RETRIES times in a row (EIO); and a channel the lane
//!   closed because no cell landed for it for the stall time while it
//!   expected one (ETIMEDOUT, `Lane::stalled`). The extension ends its
//!   session for each of these with a terminal report.
//!
//! # The lane's thread
//!
//! The lane's one thread makes every call, and none waits. `land` judges a
//! cell before it returns. It keeps the slot of a read's DATA cell that it
//! hands over, and says so (`kept`): any other cell's slot then goes back
//! to the pool. `feed` takes the descriptors in the ring, POPS at most,
//! queues the control cells that are due before the first and after each,
//! and copies at most TAKE cells of a write. So a second OPEN, or the
//! CANCEL of an OPEN, pushed during one wait leaves in the same turn as the
//! first. A call that finds no free slot in the pool queues what it can and
//! takes no more, and the next call goes on from there: a REQUEST or an ACK
//! that is due leaves before the channel takes another descriptor, so
//! REQUESTs leave in the order of their IDs. While the channel remembers
//! CANCELLING requests it takes one descriptor in a call: a CANCEL more
//! would close it, and the FINAL that frees a place may land first.
//!
//! The extension's pushes reach a link's thread that naps or sleeps
//! through the folder's bell: a datagram socket whose other end the
//! extension holds, and which the thread's wait watches (link_client.rs).
//! Before each wait the thread arms the channel, which publishes the wait
//! in the region (`Region::arm`), and a descriptor already in the ring
//! keeps the thread from waiting; a push during the wait rings the bell
//! once. The channel reads the bell after a wait it ended, and on the
//! turns that read the clock until its first datagram, which the
//! extension sends as its port takes the bell, has come: from then on the
//! bell is confirmed. A folder whose extension never got its end of the
//! bell rings nothing: its pushes are taken when a wait ends by itself.
//!
//! The cells that land during a nap wait for its end, and the turn after it
//! hands each to its channel (`land`). A descriptor in the ring does not
//! wait for that: the turn feeds the channel first (`Channel::pending`),
//! so the REQUEST of an OPEN that rang the bell leaves ahead of the
//! backlog, and it lands the cells after. Not while the channel remembers
//! CANCELLING requests: a CANCEL taken then would close the channel unless
//! the FINAL that frees a place lands first, so the ring waits for the
//! turn's landing.
//!
//! Between turns the thread may nap, as the channels let it
//! (`Channel::need`). This one holds it polling while a descriptor waits
//! in the ring, while a control cell that is due found no free slot, and
//! while a write's window is sent and the server's answer may land. While
//! reads are open, it counts the server's cells to the next one it must
//! take at once, the last of a unit, which the extension waits for, or of
//! a pass, whose ACK the server waits for, and the thread naps no later
//! than that cell could land. Only a confirmed bell lets it nap then: a
//! push during the nap would otherwise wait for the nap's end, so without
//! one the channel holds the thread polling while reads are open.
//!
//! The link's thread closes a channel that is busy and for which no cell
//! landed for too long, alone, with ETIMEDOUT (lane.rs, `Lane::stalled`):
//! the region is then faulted, since the silence is the server's. So
//! the channel is busy only while it expects a cell from the server: for a
//! read from its REQUEST to its end, for a write while a whole window is
//! sent and its answer is not here, and for a request the extension gave
//! up until its FINAL. A write that waits for its extension is not busy:
//! that wait is the channel's own to bound.
//!
//! A channel that closes with requests open sends nothing for them: its
//! cells that wait go with it, a CANCEL among them, and the cells that
//! still land for it are dropped. The server's session learns of it from
//! what it then misses: the ACK of a read's pass or the DATA of a write's
//! window, for which its channel waits the same bound and then closes,
//! and from the end of the folder's TLS session, which the extension ends
//! when it finds its region failed or faulted.
use super::{
    lane::{Channel, Forsaken, Hold, Need, Outbox},
    link::Landed,
    pool::Pool,
};
use crate::{
    cache, cell, crc, protocol, queue,
    region::{self, Descriptor, Region, SEAT_FEED, SEAT_SLOTS, Slot, Slots, Word},
    response::Response,
};
use rustix::net::{RecvAncillaryBuffer, RecvFlags};
use std::{
    cell::Cell,
    collections::VecDeque,
    ffi::c_int,
    io::IoSliceMut,
    mem::{self, MaybeUninit},
    os::fd::OwnedFd,
    ptr, slice,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering::Relaxed},
    },
    time::Instant,
};

const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
const REQUEST: usize = region::REQUEST;
const RESPONSE: usize = region::RESPONSE;
const KIND_REQUEST: u32 = protocol::TLShareCellKindRequest;
const KIND_DATA: u32 = protocol::TLShareCellKindData;
const KIND_ACK: u32 = protocol::TLShareCellKindAck;
const KIND_FINAL: u32 = protocol::TLShareCellKindFinal;
const BATCH: u32 = protocol::TLShareCellOperationBatch;
const READ: u32 = protocol::TLShareCellOperationRead;
const WRITE: u32 = protocol::TLShareCellOperationWrite;
const OPEN: u32 = region::TLRegionOperationOpen;
const FEED: u32 = region::TLRegionOperationFeed;
const CANCEL: u32 = region::TLRegionOperationCancel;
const KIND_CANCEL: u32 = protocol::TLShareCellKindCancel;
const CANCELLED: u32 = libc::ECANCELED as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
const RETRY: u32 = libc::EBADMSG as u32;
/// The entries a batch has at most.
const ENTRIES: usize = protocol::TLShareReadBatchMaximum as usize;
/// The cells one full message's payload takes.
const MESSAGE: u64 =
    protocol::TLSharePayloadBytes as u64 / protocol::TLShareCellPayloadBytes as u64;
/// The cells of a READ's window: the server sends this many, then waits for
/// the ACK.
pub(crate) const READ_WINDOW: u64 = protocol::TLRangeWindowMessages as u64 * MESSAGE;
/// The data cells of a write's window: the server answers each window but
/// the last with an ACK. The first window has the table too.
pub(crate) const WRITE_WINDOW: u64 = protocol::TLShareWindowMessages as u64 * MESSAGE;
/// The cells of a READ that are verified together and published together:
/// those of one bank of the extension's cache.
pub(crate) const GROUP: u64 = cache::CELLS as u64;
/// The passes in a row a read asks for again, and the windows in a row a
/// write sends again, at most.
pub(crate) const RETRIES: u32 = protocol::TLShareMaximumRetries as u32;
/// The cells of a write that one call of `feed` copies at most.
pub(crate) const TAKE: usize = 12;
/// The requests a channel remembers as cancelling at most: each from its
/// CANCEL to the server's FINAL. A server answers a CANCEL as it lands, so
/// more than the requests of two full rounds of the read seats wait only on
/// a server that answers none.
pub(crate) const CANCELLING: usize = 4;
/// The datagrams one read of the folder's bell takes at most. The
/// extension sends one as its port takes the bell and at most one for each
/// wait of the link's thread, so a read after a wait finds one or two. The
/// bound keeps an extension that sends more from holding the link's thread.
const BELL_READS: usize = 8;
/// The descriptors one datagram can pass (SCM_RIGHTS): Darwin refuses a
/// sendmsg of more with EINVAL. A read of the bell has room for this many,
/// since Darwin installs every descriptor a datagram passes in the process
/// that reads it, those its read has no room for too, and only the ones the
/// read gets back can be closed.
const BELL_RIGHTS: usize = 254;
/// How a channel waits for its extension, and the clock it times an OPEN's
/// wait in the ring by.
#[derive(Clone, Copy)]
pub(crate) struct Timing {
    /// How long the extension of an open write may feed nothing while the
    /// channel has no cell of the write to send, in seconds of `clock`.
    pub(crate) stall: f64,
    /// The clock, in seconds.
    pub(crate) clock: fn() -> f64,
    /// The clock an OPEN's push stamp is read against (`pickup`), in
    /// nanoseconds: CLOCK_UPTIME_RAW, which the extension stamps it from.
    pub(crate) uptime: fn() -> u64,
}
/// CLOCK_UPTIME_RAW in nanoseconds, which both processes read alike.
fn uptime() -> u64 {
    crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW)
}
/// The waits of the product's channels: 10 s, as a link allows its peer
/// (links.rs), on the clock the lanes' deadlines use.
pub(crate) const PRODUCT: Timing = Timing {
    stall: 10.,
    clock: queue::monotonic,
    uptime,
};
/// The product's waits on the tests' slowed clock (clock_hooks.rs): the
/// stall lasts a minute of real time, a hang guard that a test's extension
/// which runs late does not reach.
#[cfg(test)]
pub(crate) const SLOWED: Timing = Timing {
    clock: crate::clock_hooks::slowed_now,
    ..PRODUCT
};
/// The seats a read may take, the first ones, and the seat of a write.
const READS: usize = 2;
const WRITE_SEAT: usize = 2;
const _: () = assert!(region::TLRegionSeats as usize == READS + 1);
/// The control cells one channel has due at once at most: the REQUEST or
/// the ACK of each read, the REQUEST of its write, and the CANCEL of each
/// request it remembers as cancelling.
const CONTROL: usize = READS + 1 + CANCELLING;
/// The descriptors one call of `feed` takes at most. Each makes at most one
/// control cell due, so those of one call make no more due than a channel
/// has at once, the share of the slab its control cells are sized for
/// (`SLOTS`); one that finds no slot stops the taking.
pub(crate) const POPS: usize = CONTROL;
/// The mounted folders whose cells a link's slab holds at once with none
/// of them waiting for a slot.
const FOLDERS: usize = 4;
/// The slots a link's slab has for the channels of the folders this Mac
/// mounts, beside those of the sessions it serves (server.rs, `SLOTS`),
/// whose count already holds the receives and a SEND depth in flight for
/// both.
///
/// A read takes none: its cells land in the link's receives and stay there
/// once handed over, and the link keeps an extent of its slab for each
/// folder, which covers the cells the folder's extension holds (links.rs,
/// `EXTENT_SLOTS`). A write takes a slot for each DATA cell from the call
/// that copies it until its SEND completes, at most TAKE in a call, and the
/// lane lets DATA wait in the link's queue only up to its bound, WAITING
/// cells, which is FOLDERS calls. A control cell takes a slot for as long.
pub(crate) const SLOTS: usize = FOLDERS * (TAKE + CONTROL);
const _: () = assert!(FOLDERS * TAKE == super::lane::WAITING && SLOTS == 76);
// A window is whole groups, so every pass of a READ starts a group.
const _: () = assert!(READ_WINDOW.is_multiple_of(GROUP));
// A seat lists a slot for every cell of the longest batch.
const _: () = assert!(ENTRIES as u64 * MESSAGE <= SEAT_SLOTS as u64);

/// What the client channels of this process count, for the line their
/// links write to the unified log (links.rs), cumulative from the process's
/// start unless named for the line: the OPENs whose wait in the ring was
/// timed, from the extension's push to the channel's pop, in two kinds.
/// Those popped in the link's first turn after a wait that their channel's
/// bell ended, by any feed of that turn, and pushed before that wake, are
/// rung: their count, the sum of their waits, and the sum of the times
/// from the wake to the pop. Every other OPEN is other: its count and the
/// sum of its waits. Then the
/// longest wait of either kind since the previous line (`line_max`); and
/// the passes of reads, each timed from the moment its REQUEST or ACK was
/// queued to the moment its first DATA cell landed, with their sum.
/// Nanoseconds and counts only.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Profile {
    pub(crate) opens_rung: u64,
    pub(crate) open_pickup_rung_ns: u64,
    pub(crate) open_wake_to_pop_ns: u64,
    pub(crate) opens_other: u64,
    pub(crate) open_pickup_other_ns: u64,
    pub(crate) open_pickup_line_max_ns: u64,
    pub(crate) passes: u64,
    pub(crate) turnaround_ns: u64,
}
impl Profile {
    /// The line the links write: its keys, in this order, are its format.
    pub(crate) fn line(&self) -> String {
        format!(
            "link_client_profile cumulative=1 opens_rung={} \
             open_pickup_rung_ns={} open_wake_to_pop_ns={} opens_other={} \
             open_pickup_other_ns={} open_pickup_line_max_ns={} passes={} \
             turnaround_ns={}",
            self.opens_rung,
            self.open_pickup_rung_ns,
            self.open_wake_to_pop_ns,
            self.opens_other,
            self.open_pickup_other_ns,
            self.open_pickup_line_max_ns,
            self.passes,
            self.turnaround_ns,
        )
    }
}
// Each is bumped by the link's thread of the channel that saw it, so the
// counts need no order between them: a line may show one a moment ahead
// of another.
static OPENS_RUNG: AtomicU64 = AtomicU64::new(0);
static OPEN_PICKUP_RUNG_NS: AtomicU64 = AtomicU64::new(0);
static OPEN_WAKE_TO_POP_NS: AtomicU64 = AtomicU64::new(0);
static OPENS_OTHER: AtomicU64 = AtomicU64::new(0);
static OPEN_PICKUP_OTHER_NS: AtomicU64 = AtomicU64::new(0);
static OPEN_PICKUP_LINE_MAX_NS: AtomicU64 = AtomicU64::new(0);
static PASSES: AtomicU64 = AtomicU64::new(0);
static TURNAROUND_NS: AtomicU64 = AtomicU64::new(0);
/// The counts so far. The line's maximum is read, not taken: only the link
/// that writes the line takes it (`line_max`).
pub(crate) fn profile() -> Profile {
    Profile {
        opens_rung: OPENS_RUNG.load(Relaxed),
        open_pickup_rung_ns: OPEN_PICKUP_RUNG_NS.load(Relaxed),
        open_wake_to_pop_ns: OPEN_WAKE_TO_POP_NS.load(Relaxed),
        opens_other: OPENS_OTHER.load(Relaxed),
        open_pickup_other_ns: OPEN_PICKUP_OTHER_NS.load(Relaxed),
        open_pickup_line_max_ns: OPEN_PICKUP_LINE_MAX_NS.load(Relaxed),
        passes: PASSES.load(Relaxed),
        turnaround_ns: TURNAROUND_NS.load(Relaxed),
    }
}
/// Takes the longest wait of an OPEN in a ring since the last take, for
/// the line being written, and starts the next line's from zero. A wait
/// counted after the take is the next line's.
pub(crate) fn line_max() -> u64 {
    OPEN_PICKUP_LINE_MAX_NS.swap(0, Relaxed)
}

thread_local! {
    /// Cumulative payload CRC nanoseconds executed on this link thread since
    /// `take_crc_ns` last drained it for `link_profile`.
    static CRC_NS: Cell<u64> = const { Cell::new(0) };
}
/// Checksums `bytes` and adds its duration to this link thread's payload CRC
/// counter for `link_profile`. Only invoked for payloads the cell rules
/// check (checked DATA cells, REQUEST records, and FINAL response records).
fn timed_crc(bytes: &[u8]) -> u32 {
    let started = Instant::now();
    let sum = crc::checksum(bytes);
    let elapsed = u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX);
    // A small payload's CRC can end within one tick of the clock and read
    // 0 ns. The tests count it as 1 ns, so a profile shows that it was
    // timed.
    #[cfg(test)]
    let elapsed = elapsed.max(1);
    CRC_NS.with(|cell| cell.set(cell.get().saturating_add(elapsed)));
    sum
}
/// Takes and resets the payload CRC nanoseconds accumulated on this thread
/// since the previous call.
pub(crate) fn take_crc_ns() -> u64 {
    CRC_NS.with(|cell| cell.replace(0))
}
/// The longest wait in the ring an OPEN's stamp may show and be counted.
const PICKUP: u64 = 1_000_000_000;
/// How long an OPEN stamped `stamp` waited in the ring until `now`, both
/// CLOCK_UPTIME_RAW in nanoseconds, which both processes read alike. The
/// stamp is the extension's to write, so it counts only when it is no later
/// than `now` and at most PICKUP before it. Anything else, such as a zero,
/// times no push this channel can see, and is dropped.
fn pickup(stamp: u64, now: u64) -> Option<u64> {
    now.checked_sub(stamp).filter(|&waited| waited <= PICKUP)
}
/// For an OPEN stamped `stamp` and popped at `now` in the link's first
/// turn after a wait its bell ended at `woke`: the time from that wake to
/// the pop, when the OPEN was pushed no later than the wake; else None. An
/// OPEN pushed after the wake did not ring the bell that ended it.
fn rang(stamp: u64, woke: Option<u64>, now: u64) -> Option<u64> {
    woke.filter(|&woke| stamp <= woke)
        .map(|woke| now.saturating_sub(woke))
}

/// An open read: a BATCH or a READ.
struct Read {
    id: u64,
    /// As the region's check decoded it.
    request: cell::Request,
    /// Where each DATA cell goes, by sequence: the slots the seat listed,
    /// as the region's check copied them.
    slots: Slots<SEAT_SLOTS>,
    /// The cells of its data.
    total: u64,
    /// A batch's: where each entry's cells end in the batch's sequence.
    ends: [u64; ENTRIES],
    /// The first cell of the pass it is in: 0, then the `next` of its
    /// latest ACK.
    base: u64,
    /// The sequence of the cell it expects next.
    landed: u64,
    /// The first cell of the first unit of this pass with a bad payload.
    bad: Option<u64>,
    /// A DATA cell of it has landed: the server did not refuse it.
    answered: bool,
    /// The passes in a row that had a bad payload.
    streak: u32,
    /// The passes it asked for again, which the seat's `retries` shows.
    retries: u32,
    /// Its REQUEST is not queued yet.
    unsent: bool,
    /// The ACK of the pass that ended, not queued yet: the next cell and
    /// the status. The request expects no cell until it is.
    due: Option<(u64, u32)>,
    /// When its REQUEST, or the ACK that asked for the pass it is in, was
    /// queued, until the pass's first DATA cell lands: the pass's
    /// turnaround (`Profile`).
    asked: Option<Instant>,
    /// The read's final unit reached `total` and published `Word::Ready`,
    /// deferring `signal()` so `control()` coalesces it with `finish()`'s
    /// signal when the closing ACK is queued in the same turn.
    unsignaled: bool,
}
impl Read {
    fn new(id: u64, request: cell::Request, slots: Slots<SEAT_SLOTS>) -> Self {
        let mut ends = [0; ENTRIES];
        let mut total = 0;
        for (end, entry) in ends.iter_mut().zip(request.entries()) {
            total += cell::cells(u64::from(entry.length));
            *end = total;
        }
        if request.operation == READ {
            total = cell::cells(request.length);
        }
        Self {
            id,
            request,
            slots,
            total,
            ends,
            base: 0,
            landed: 0,
            bad: None,
            answered: false,
            streak: 0,
            retries: 0,
            unsent: true,
            due: None,
            asked: None,
            unsignaled: false,
        }
    }
    /// What DATA cell `sequence` carries: the file offset of its first byte
    /// and its payload's bytes. None past the read's last cell.
    fn expects(&self, sequence: u64) -> Option<(u64, u32)> {
        if self.request.operation == BATCH {
            cell::batch_cell(self.request.entries(), sequence)
                .map(|(_, offset, bytes)| (offset, bytes))
        } else {
            cell::read_cell(self.request.offset, self.request.length, sequence)
        }
    }
    /// The unit cell `sequence` belongs to, an entry of a batch or a group
    /// of a READ: its first cell, and the cell after its last.
    fn unit(&self, sequence: u64) -> (u64, u64) {
        if self.request.operation == READ {
            let start = sequence - sequence % GROUP;
            return (start, (start + GROUP).min(self.total));
        }
        let mut start = 0;
        for &end in &self.ends[..self.request.entries().len()] {
            if sequence < end {
                return (start, end);
            }
            start = end;
        }
        (start, self.total)
    }
    /// Where the pass it is in ends: a READ's window, or the whole of a
    /// batch. The server sends nothing of the request past it before the
    /// ACK.
    fn pass(&self) -> u64 {
        if self.request.operation == READ {
            self.base.saturating_add(READ_WINDOW).min(self.total)
        } else {
            self.total
        }
    }
    /// The cells of it from the next one to the next one the channel must
    /// take at once, that one included: its unit's last cell, which the
    /// extension waits for, or the pass's, whose ACK the server waits for.
    /// After a bad payload nothing is published before the pass's end.
    fn awaits(&self) -> u64 {
        let pass = self.pass();
        let urgent = if self.bad.is_some() {
            pass
        } else {
            self.unit(self.landed).1.min(pass)
        };
        urgent.saturating_sub(self.landed)
    }
}

/// An open write.
struct Write {
    id: u64,
    /// As the region's check decoded it.
    request: cell::Request,
    /// Its cells: the table and the data.
    total: u64,
    /// The window it is in: the first cell the server has not answered
    /// for, and the cell after the window's last.
    start: u64,
    end: u64,
    /// The cells copied out of the region and queued: the sequence of the
    /// next one. The seat's `taken` shows it.
    taken: u64,
    /// The sequence the next FEED starts at.
    fed: u64,
    /// The server rewound the write, and the FEED that starts at the cell
    /// it named has not come. Until it does, a FEED that starts past that
    /// cell is one the extension pushed before it saw the rewind: it names
    /// cells of the pass before, and is dropped.
    rewound: bool,
    /// The slots of the cells fed and not taken, from cell `taken` on, as
    /// the region's check copied them.
    pending: VecDeque<Slot>,
    /// The windows in a row the server asked for again.
    streak: u32,
    /// The rewinds, which the seat's `pass` and `retries` show.
    rewinds: u32,
    /// The server answered a window: a refusal no longer fits.
    answered: bool,
    /// Its REQUEST is not queued yet.
    unsent: bool,
}

/// Queues the REQUEST of request `id`. False when the pool has no slot.
fn request(pool: &Pool, out: &mut Outbox<'_>, id: u64, request: &cell::Request) -> bool {
    let Some(slot) = out.take_control() else {
        return false;
    };
    // The record is sealed again from what the region's check decoded, so
    // no byte of the extension's leaves unchecked.
    let mut record = [0; REQUEST];
    cell::encode_request(request, &mut record);
    // The record goes after the header's place, under the watermark.
    pool.mark(slot, pool.dirty(slot).max(HEADER + REQUEST));
    // SAFETY: a slot of the lane's live slab, at least a cell long, which
    // the channel alone holds until the link takes it.
    unsafe { ptr::copy_nonoverlapping(record.as_ptr(), pool.at(slot).add(HEADER), REQUEST) };
    let header = cell::Header {
        kind: KIND_REQUEST,
        ..cell::Header::data(out.channel(), id, 0, 0, &record, false, timed_crc)
    };
    out.control(slot, header);
    true
}

/// A request the extension gave up, until the server's FINAL for it lands.
struct Cancelling {
    id: u64,
    /// Its CANCEL is not queued yet.
    unsent: bool,
}

/// One folder's client channel: what the lane calls for it.
pub(crate) struct Client {
    /// The region the folder's extension shares with the Agent.
    region: Arc<Region>,
    /// The channel number the server's config named, which only tests read:
    /// the region and the lane carry it.
    #[cfg(test)]
    channel: u32,
    /// The channel is a write lane's (`writing`): it opens writes only, and
    /// hands the extension no cell.
    writes_only: bool,
    /// The open reads, by seat.
    reads: [Option<Read>; READS],
    write: Option<Write>,
    /// The requests the extension gave up whose FINAL has not landed,
    /// oldest first: CANCELLING at most.
    cancelling: Vec<Cancelling>,
    /// The highest request ID the channel took: IDs ascend.
    last: u64,
    /// The ID of the write that ended last, whose FEEDs may still come.
    finished: u64,
    /// The write whose DATA cells that wait are dropped at the next `feed`:
    /// one that ended, or one the server rewound.
    dropping: Option<u64>,
    timing: Timing,
    /// Since when the open write has had no cell to send for want of a
    /// FEED, on the timing's clock: None while it has one, or waits for the
    /// server, or no write is open.
    idle: Option<f64>,
    /// Zero, or what closed the channel: every later call does nothing.
    failed: c_int,
    /// The region's last state is published.
    over: bool,
    /// The Agent's end of the folder's bell (link_client.rs): a datagram
    /// socket whose other end the folder's extension holds, and which the
    /// link's thread watches. None for a folder with no bell.
    bell: Option<OwnedFd>,
    /// A datagram came through the bell: the extension holds its end, so a
    /// push while the link's thread waits ends the wait.
    confirmed: bool,
    /// When the wait the bell last ended ended (CLOCK_UPTIME_RAW, in
    /// nanoseconds), until the end of the next turn (`turned`): the OPENs
    /// that turn's feeds pop are timed from that wake (`rang`). A feed cut
    /// short, such as the turn's first step when a REQUEST finds no pool
    /// slot, leaves the mark to the turn's later feeds.
    woke: Option<u64>,
    /// For each slot of the region's slab, the slot of the link's slab that
    /// holds the cell handed over under it, plus one, and 0 for none: what
    /// the region's table of cells says, kept here because the region is
    /// never read back (region.rs, "Handing a cell over").
    held: Box<[u16]>,
    /// The last `land` kept its cell's slot (`Channel::kept`).
    kept: bool,
    /// The Agent's end of the pipe whose other end the folder's extension
    /// keeps while it maps the link's slab (link_client.rs), or None for a
    /// folder with none: the lane reads it once the channel closed.
    token: Option<OwnedFd>,
}
impl Client {
    /// The channel of the folder whose extension maps `region`, on the
    /// link's channel `channel`, the number the server's config named for
    /// the folder. It publishes the number and then the state attached, so
    /// the extension may push its first request at once; the lane serves
    /// the region from its `attach` on.
    ///
    /// EINVAL for channel 0, which no cell carries, and for a region whose
    /// slots hold no cell: nothing is published.
    ///
    /// The channel publishes the region's last state itself: lost when the
    /// link retires, failed or faulted when the channel closes alone, with
    /// the errno for each, and detached when the channel is dropped open
    /// (the module's "How the channel ends").
    ///
    /// `bell` is the Agent's end of the folder's bell, which the link's
    /// thread watches under the channel's number, or None. The channel
    /// owns it, so the link forgets the bell when the channel goes.
    pub(crate) fn new(
        region: Arc<Region>,
        channel: u32,
        bell: Option<OwnedFd>,
    ) -> Result<Self, c_int> {
        Self::timed(region, channel, PRODUCT, bell)
    }
    /// `new`, with the waits a test gives it.
    pub(crate) fn timed(
        region: Arc<Region>,
        channel: u32,
        timing: Timing,
        bell: Option<OwnedFd>,
    ) -> Result<Self, c_int> {
        if channel == 0 || region.slot_bytes() < CELL {
            return Err(libc::EINVAL);
        }
        region.set_channel(channel);
        region.set_state(region::TLRegionStateAttached, 0);
        Ok(Self {
            held: vec![0; region.slots() as usize].into(),
            kept: false,
            token: None,
            region,
            #[cfg(test)]
            channel,
            writes_only: false,
            reads: [None, None],
            write: None,
            cancelling: Vec::with_capacity(CANCELLING),
            last: 0,
            finished: 0,
            dropping: None,
            timing,
            idle: None,
            failed: 0,
            over: false,
            bell,
            confirmed: false,
            woke: None,
        })
    }
    /// The channel as a write lane's: it opens writes only, and a read's
    /// OPEN is the extension's fault, as any descriptor that breaks the
    /// seat's rules is. A write lands only its ACKs and its FINAL, whose
    /// response the region's seat carries, so the channel hands the
    /// extension no cell of the link's slab (`hands`): its link adds no
    /// extent for it, and its extension maps no slab.
    pub(crate) fn writing(mut self) -> Self {
        self.writes_only = true;
        self
    }
    /// The channel, which answers for its folder's extension with `token`:
    /// the read end of a pipe that reads its end of stream once the
    /// extension maps the link's slab no more.
    pub(crate) fn holding(mut self, token: OwnedFd) -> Self {
        self.token = Some(token);
        self
    }
    /// The channel's number. Only tests ask.
    #[cfg(test)]
    pub(crate) fn channel(&self) -> u32 {
        self.channel
    }
    /// Whether a datagram came through the folder's bell. Only tests ask.
    #[cfg(test)]
    pub(crate) fn confirmed(&self) -> bool {
        self.confirmed
    }
    /// Reads what the folder's bell holds, BELL_READS datagrams at most,
    /// without waiting. Any datagram confirms the bell: only the extension
    /// holds its other end. A datagram carries nothing else: the
    /// descriptors one passes, which Darwin installs in this process
    /// whatever the read asks for, are closed.
    fn read_bell(&mut self) {
        let Some(bell) = &self.bell else {
            return;
        };
        let mut byte = [0_u8; 1];
        let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(BELL_RIGHTS))];
        for _ in 0..BELL_READS {
            let mut passed = RecvAncillaryBuffer::new(&mut space);
            let read = rustix::net::recvmsg(
                bell,
                &mut [IoSliceMut::new(&mut byte)],
                &mut passed,
                RecvFlags::DONTWAIT,
            );
            // Closes each descriptor the datagram passed.
            drop(passed);
            // EAGAIN once the bell is empty. Any other error leaves the
            // datagrams, if any, for the next read.
            if read.is_err() {
                break;
            }
            self.confirmed = true;
        }
    }
    /// Closes the channel with `code`, unless something already did: the
    /// region reads `state`, which ends every seat for the extension.
    fn close(&mut self, state: u32, code: c_int) -> c_int {
        if self.failed == 0 {
            self.failed = code;
            self.reads = [None, None];
            self.write = None;
            self.cancelling.clear();
            if !self.over {
                self.over = true;
                self.region.set_state(state, code as u32);
            }
        }
        self.failed
    }
    /// Closes the channel for what the extension did, with `code`: the
    /// region is failed.
    fn fail(&mut self, code: c_int) -> c_int {
        self.close(region::TLRegionStateFailed, code)
    }
    /// Closes the channel for a fault of the server's, with `code`: the
    /// region is faulted.
    fn fault(&mut self, code: c_int) -> c_int {
        self.close(region::TLRegionStateFaulted, code)
    }

    // What the extension asks.

    /// Takes one descriptor, popped in the first turn after a wait the
    /// bell ended at `woke`, or None. EPROTO for one that breaks the seat's
    /// rules.
    fn take(&mut self, descriptor: Descriptor, woke: Option<u64>) -> Result<(), c_int> {
        match descriptor.operation {
            OPEN => self.open(descriptor, woke),
            FEED => self.run(descriptor),
            CANCEL => self.cancel(descriptor),
            _ => Err(libc::EPROTO),
        }
    }
    /// Takes a CANCEL: ends the request the seat has open under the
    /// descriptor's ID, with ECANCELED. For a request already sent on the
    /// wire, remembers it as cancelling and leaves its CANCEL cell to be
    /// queued; for a pre-staged read whose REQUEST never left, tears it down
    /// locally with no wire traffic. One for a request the seat no longer
    /// serves came too late, and is dropped. EPROTO for an ID of 0 or above
    /// the channel's last, for a count, and for one more wire-cancelling
    /// request than the channel remembers.
    fn cancel(&mut self, descriptor: Descriptor) -> Result<(), c_int> {
        let (seat, id) = (descriptor.seat as usize, descriptor.id);
        if id == 0 || id > self.last || descriptor.a != 0 || descriptor.b != 0 {
            return Err(libc::EPROTO);
        }
        let serves = |open: Option<u64>| open == Some(id);
        let open = match self.reads.get(seat) {
            Some(read) => serves(read.as_ref().map(|read| read.id)),
            None => serves(self.write.as_ref().map(|write| write.id)),
        };
        if !open {
            return Ok(());
        }
        let mut send_cancel = true;
        if let Some(read) = self.reads.get_mut(seat) {
            send_cancel = read.as_ref().is_some_and(|read| !read.unsent);
            if send_cancel && self.cancelling.len() == CANCELLING {
                return Err(libc::EPROTO);
            }
            *read = None;
        } else {
            if self.cancelling.len() == CANCELLING {
                return Err(libc::EPROTO);
            }
            // The FEEDs the extension pushed before it gave the write up
            // are dropped as they come, as after any end of a write.
            self.finished = id;
            self.write = None;
        }
        if send_cancel {
            self.cancelling.push(Cancelling { id, unsent: true });
        }
        // The seat is the extension's again: nothing more is handed over
        // under the slots it listed, and nothing more is read from those
        // it fed.
        self.region.finish(seat, CANCELLED, false, None);
        Ok(())
    }
    /// Takes an OPEN, popped in the first turn after a wait the bell ended
    /// at `woke`, or None: checks the seat's request, and for a read its
    /// slots, begins the request on the seat and leaves its REQUEST to be
    /// queued.
    fn open(&mut self, descriptor: Descriptor, woke: Option<u64>) -> Result<(), c_int> {
        // An OPEN's b is the time of its push, which the extension wrote
        // and nothing else reads.
        let now = (self.timing.uptime)();
        if let Some(waited) = pickup(descriptor.b, now) {
            OPEN_PICKUP_LINE_MAX_NS.fetch_max(waited, Relaxed);
            if let Some(hop) = rang(descriptor.b, woke, now) {
                OPENS_RUNG.fetch_add(1, Relaxed);
                OPEN_PICKUP_RUNG_NS.fetch_add(waited, Relaxed);
                OPEN_WAKE_TO_POP_NS.fetch_add(hop, Relaxed);
            } else {
                OPENS_OTHER.fetch_add(1, Relaxed);
                OPEN_PICKUP_OTHER_NS.fetch_add(waited, Relaxed);
            }
        }
        let seat = descriptor.seat as usize;
        let request = self.region.request(seat)?;
        let write = request.operation == WRITE;
        // A write lane's channel opens no read.
        if self.writes_only && !write {
            return Err(libc::EPROTO);
        }
        // A write alone, a batch beside at most a batch, or a READ beside at
        // most a READ.
        let same_kind = |reads: &[Option<Read>], operation: u32| {
            reads
                .iter()
                .flatten()
                .all(|read| read.request.operation == operation)
        };
        let idle = self.write.is_none() && self.reads.iter().all(Option::is_none);
        let beside = !write && self.write.is_none() && same_kind(&self.reads, request.operation);
        // The seat is its operation's, and free.
        let free = match self.reads.get(seat) {
            Some(read) => !write && read.is_none(),
            None => write && seat == WRITE_SEAT && self.write.is_none(),
        };
        if !free || !(idle || beside) || descriptor.id <= self.last {
            return Err(libc::EPROTO);
        }
        let slots = self.region.landing(seat, &request, descriptor.a)?;
        self.region.begin(seat, descriptor.id)?;
        self.last = descriptor.id;
        if let Some(place) = self.reads.get_mut(seat) {
            *place = Some(Read::new(descriptor.id, request, slots));
        } else {
            let total = 1 + cell::cells(request.length);
            self.write = Some(Write {
                id: descriptor.id,
                request,
                total,
                start: 0,
                end: total.min(1 + WRITE_WINDOW),
                taken: 0,
                fed: 0,
                rewound: false,
                pending: VecDeque::with_capacity(SEAT_FEED),
                streak: 0,
                rewinds: 0,
                answered: false,
                unsent: true,
            });
        }
        Ok(())
    }
    /// Takes a FEED: checks the run it names and keeps the slots of its
    /// cells until `pump` copies them.
    fn run(&mut self, descriptor: Descriptor) -> Result<(), c_int> {
        if descriptor.seat as usize != WRITE_SEAT {
            return Err(libc::EPROTO);
        }
        let open = self
            .write
            .as_mut()
            .filter(|write| write.id == descriptor.id);
        let Some(write) = open else {
            // The extension fed a write on while its FINAL was landing.
            let late = descriptor.id != 0 && descriptor.id == self.finished;
            return if late { Ok(()) } else { Err(libc::EPROTO) };
        };
        let (first, count) = (descriptor.a, descriptor.b);
        // A rewind names a cell that was taken, so a run fed before it
        // starts past that cell.
        if write.rewound && first > write.fed {
            return Ok(());
        }
        if first != write.fed {
            return Err(libc::EPROTO);
        }
        let slots = self
            .region
            .fed(descriptor.seat as usize, &write.request, first, count)?;
        // The feed lists a cell until it is taken, so a run ends within its
        // length of the cell taken last.
        if first + count > write.taken + SEAT_FEED as u64 {
            return Err(libc::EPROTO);
        }
        write.rewound = false;
        write.fed = first + count;
        write.pending.extend(slots.iter().copied());
        Ok(())
    }

    // What the channel sends.

    /// Whether `read`'s REQUEST may be queued on the wire now. A BATCH may
    /// pipeline ahead of an earlier BATCH; in protocol 34 a stream READ may
    /// also pipeline ahead of an earlier active READ once that earlier READ's
    /// REQUEST has already left, while still holding back behind any earlier
    /// cancelled request whose server FINAL has not yet landed.
    fn read_sendable(&self, read: &Read) -> bool {
        if !read.unsent {
            return false;
        }
        if read.request.operation != READ {
            return true;
        }
        !self
            .reads
            .iter()
            .flatten()
            .any(|other| other.id < read.id && other.unsent)
            && !self.cancelling.iter().any(|given| given.id < read.id)
    }
    /// Read seat indices in ascending request ID order so an earlier read's
    /// REQUEST or closing ACK is queued ahead of a successor's REQUEST in the
    /// same link turn.
    fn read_order(&self) -> [usize; READS] {
        match (&self.reads[0], &self.reads[1]) {
            (Some(a), Some(b)) if b.id < a.id => [1, 0],
            _ => [0, 1],
        }
    }
    /// Signals any read seat whose final `Ready == total` wake was deferred
    /// for coalescing with `finish()` when a pool shortage prevented queuing
    /// its closing ACK in this turn.
    fn flush_ready(&mut self) {
        for (seat, place) in self.reads.iter_mut().enumerate() {
            if let Some(read) = place.as_mut()
                && mem::take(&mut read.unsignaled)
            {
                self.region.signal(seat);
            }
        }
    }
    /// Queues the control cells that are due: the CANCEL of a request just
    /// given up, the REQUEST of a request just opened (or of a pre-staged
    /// READ whose predecessor just queued its closing ACK in this same turn),
    /// and the ACK of a read's pass that ended, which at the read's last cell
    /// closes it. False when the pool had no slot for one.
    fn control(&mut self, pool: &Pool, out: &mut Outbox<'_>) -> bool {
        for cancelling in &mut self.cancelling {
            if !cancelling.unsent {
                continue;
            }
            // No DATA cell of a write follows its CANCEL: the server drops
            // the write's staged cells as the CANCEL lands.
            out.drop_data(cancelling.id);
            let Some(slot) = out.take_control() else {
                self.flush_ready();
                return false;
            };
            let header = cell::Header {
                kind: KIND_CANCEL,
                channel: out.channel(),
                request: cancelling.id,
                ..cell::Header::default()
            };
            out.control(slot, header);
            cancelling.unsent = false;
        }
        for seat in self.read_order() {
            let send = self.reads[seat]
                .as_ref()
                .is_some_and(|read| self.read_sendable(read));
            let Some(read) = self.reads[seat].as_mut() else {
                continue;
            };
            if send {
                if !request(pool, out, read.id, &read.request) {
                    self.flush_ready();
                    return false;
                }
                read.unsent = false;
                read.asked = Some(Instant::now());
            }
            let Some((next, status)) = read.due else {
                continue;
            };
            let Some(slot) = out.take_control() else {
                self.flush_ready();
                return false;
            };
            let header = cell::Header {
                kind: KIND_ACK,
                channel: out.channel(),
                request: read.id,
                sequence: next,
                status,
                ..cell::Header::default()
            };
            out.control(slot, header);
            read.due = None;
            if status == 0 && next == read.total {
                // Every cell is verified and in place, and `ready` says so.
                // `finish` emits the single coalesced signal covering both
                // `Ready == total` and `Done`.
                self.region.finish(seat, 0, false, None);
                self.reads[seat] = None;
            } else {
                read.asked = Some(Instant::now());
            }
        }
        if let Some(write) = self.write.as_mut()
            && write.unsent
        {
            if !request(pool, out, write.id, &write.request) {
                self.flush_ready();
                return false;
            }
            write.unsent = false;
        }
        true
    }
    /// Copies cells of the open write out of the region and queues them:
    /// at most TAKE, as many as were fed, as the window, the lane's turn
    /// and the pool allow.
    fn pump(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let Some(write) = self.write.as_mut() else {
            return;
        };
        let count = write.request.count as usize;
        let mut copied = 0;
        while copied < TAKE && write.taken < write.end && out.room() != 0 {
            let Some(&from) = write.pending.front() else {
                break;
            };
            let Some((offset, bytes)) = cell::write_cell(count, write.request.length, write.taken)
            else {
                break;
            };
            let Some(slot) = out.take() else {
                break;
            };
            let bytes = bytes as usize;
            // The payload goes after the header's place, under the
            // watermark.
            pool.mark(slot, pool.dirty(slot).max(HEADER + bytes));
            // SAFETY: the source is a slot of the region's slab, from an
            // index the region checked, and at least a cell long (`new`);
            // the extension may write it meanwhile, so it is read with a
            // raw copy and through no reference. The destination is a slot
            // of the lane's live slab, at least a cell long, which the
            // channel alone holds until the link takes it. The two are
            // different mappings.
            let payload = unsafe {
                let to = pool.at(slot).add(HEADER);
                ptr::copy_nonoverlapping(self.region.slot(from).add(HEADER), to, bytes);
                slice::from_raw_parts(to, bytes)
            };
            // The header is built over the copy, so its checksum covers
            // what is sent. Cell 0 is the write's table, which places every
            // byte after it: always checked.
            let header = cell::Header::data(
                out.channel(),
                write.id,
                write.taken,
                offset,
                payload,
                write.taken == 0,
                timed_crc,
            );
            if !out.data(slot, header) {
                pool.give(&[slot]);
                break;
            }
            write.pending.pop_front();
            write.taken += 1;
            copied += 1;
        }
        if copied != 0 {
            self.region.set(WRITE_SEAT, Word::Taken, write.taken as u32);
            self.region.signal(WRITE_SEAT);
        }
    }

    /// ETIMEDOUT once the open write has waited the stall time for its
    /// extension: it has no cell fed that the channel could send, and its
    /// window is not whole, so the server is not what it waits for.
    fn stalled(&mut self) -> Option<c_int> {
        let waiting = self
            .write
            .as_ref()
            .is_some_and(|write| write.pending.is_empty() && write.taken < write.end);
        if !waiting {
            self.idle = None;
            return None;
        }
        let now = (self.timing.clock)();
        let since = *self.idle.get_or_insert(now);
        (now - since >= self.timing.stall).then_some(libc::ETIMEDOUT)
    }

    // What the server sends.

    /// Check 4 in link.rs, whether a request is open and expects the cell,
    /// and what follows from the cell.
    fn judge(&mut self, pool: &Pool, cell: &Landed) -> Result<(), c_int> {
        let id = cell.header.request;
        // A request the extension gave up: the server sent this cell before
        // it had the CANCEL, or it is the FINAL that answers one. Nothing
        // of it is checked or copied. The FINAL is the request's last cell,
        // whether it says ECANCELED or what the server ended the request
        // with before the CANCEL reached it.
        if let Some(at) = self.cancelling.iter().position(|given| given.id == id) {
            return match cell.header.kind {
                KIND_DATA | KIND_ACK => Ok(()),
                KIND_FINAL => {
                    self.cancelling.remove(at);
                    Ok(())
                }
                _ => Err(libc::EPROTO),
            };
        }
        let seat = self
            .reads
            .iter()
            .position(|read| read.as_ref().is_some_and(|read| read.id == id));
        match (seat, cell.header.kind) {
            (Some(seat), KIND_DATA) => self.data(pool, seat, cell),
            (Some(seat), KIND_FINAL) => self.refusal(seat, cell),
            (None, KIND_ACK) => self.answer(cell),
            (None, KIND_FINAL) => self.last(pool, cell),
            _ => Err(libc::EPROTO),
        }
    }
    /// A DATA cell of the read on `seat`: the next one, verified and handed
    /// over under its slot, and what its unit's or its pass's end brings.
    fn data(&mut self, pool: &Pool, seat: usize, cell: &Landed) -> Result<(), c_int> {
        let Some(read) = self.reads[seat].as_mut() else {
            return Err(libc::EPROTO);
        };
        let header = &cell.header;
        let sequence = header.sequence;
        if read.unsent
            || read.due.is_some()
            || sequence != read.landed
            || read.expects(sequence) != Some((header.offset, header.payload))
        {
            return Err(libc::EPROTO);
        }
        let Some(&to) = read.slots.get(sequence as usize) else {
            return Err(libc::EPROTO);
        };
        if let Some(asked) = read.asked.take() {
            PASSES.fetch_add(1, Relaxed);
            let waited = u64::try_from(asked.elapsed().as_nanos()).unwrap_or(u64::MAX);
            TURNAROUND_NS.fetch_add(waited, Relaxed);
        }
        let (start, end) = read.unit(sequence);
        // The pass is sent again from its first bad unit: nothing after it
        // is checked or handed over.
        if read.bad.is_none() {
            let bytes = header.payload as usize;
            // SAFETY: the cell landed whole in this slot of the lane's live
            // slab, and nothing writes the slot until `land` returns.
            let payload = unsafe { slice::from_raw_parts(pool.at(cell.slot).add(HEADER), bytes) };
            if header.intact(payload, timed_crc) {
                // The cell stays where it landed, and the region says so
                // before the cell is counted ready. The slot that held the
                // cell the extension listed this slot for before, which it
                // reads no more, goes back to the link's receives
                // (region.rs, "Handing a cell over").
                let index = to.index() as usize;
                let before = mem::replace(&mut self.held[index], cell.slot + 1);
                self.region.hand(to, cell.slot);
                if let Some(slot) = before.checked_sub(1) {
                    pool.recycle(slot);
                }
                self.kept = true;
            } else {
                read.bad = Some(start);
            }
        }
        read.landed += 1;
        read.answered = true;
        if read.bad.is_none() && read.landed == end {
            self.region.set(seat, Word::Ready, end as u32);
            if end < read.total {
                self.region.signal(seat);
            } else {
                // Defer the final unit's wake so `control()` coalesces it
                // with `finish()` in the same turn (or flushes it if the
                // closing ACK finds no pool slot).
                read.unsignaled = true;
            }
        }
        let pass = read.pass();
        if read.landed != pass {
            return Ok(());
        }
        match read.bad.take() {
            None => {
                read.due = Some((pass, 0));
                if pass < read.total {
                    // The next window, and a clean one starts the count of
                    // retries again.
                    read.base = pass;
                    read.streak = 0;
                }
            }
            Some(first) => {
                read.streak += 1;
                if read.streak > RETRIES {
                    // No further retry is asked for. The server keeps the
                    // request open, so no other request can follow it on
                    // the channel: the request ends, and then the channel,
                    // as faulted.
                    self.region.finish(seat, libc::EIO as u32, false, None);
                    self.reads[seat] = None;
                    return Err(libc::EIO);
                }
                read.retries += 1;
                self.region.set(seat, Word::Retries, read.retries);
                read.due = Some((first, RETRY));
                read.base = first;
                read.landed = first;
            }
        }
        Ok(())
    }
    /// A FINAL for the read on `seat`: the server's refusal, in place of
    /// the read's first cell.
    fn refusal(&mut self, seat: usize, cell: &Landed) -> Result<(), c_int> {
        let header = &cell.header;
        let fresh = self.reads[seat]
            .as_ref()
            .is_some_and(|read| !read.unsent && !read.answered);
        if !fresh || header.flags & REFUSED == 0 || header.payload != 0 {
            return Err(libc::EPROTO);
        }
        self.region.finish(seat, header.status, true, None);
        self.reads[seat] = None;
        Ok(())
    }
    /// The server's ACK of a window of the open write: the next window may
    /// go, or the window goes again from the cell the ACK names.
    fn answer(&mut self, cell: &Landed) -> Result<(), c_int> {
        let header = &cell.header;
        let Some(write) = self
            .write
            .as_mut()
            .filter(|write| write.id == header.request)
        else {
            return Err(libc::EPROTO);
        };
        let next = header.sequence;
        // The server answers a window once it has all of it.
        if write.taken != write.end || write.start == write.end {
            return Err(libc::EPROTO);
        }
        if header.status == 0 {
            if next != write.end {
                return Err(libc::EPROTO);
            }
            write.start = write.end;
            write.end = (write.end + WRITE_WINDOW).min(write.total);
            write.streak = 0;
        } else {
            if !(write.start..write.end).contains(&next) || write.streak >= RETRIES {
                return Err(libc::EPROTO);
            }
            write.streak += 1;
            write.rewinds += 1;
            write.rewound = true;
            write.start = next;
            write.taken = next;
            write.fed = next;
            write.pending.clear();
            self.dropping = Some(write.id);
            // The pass is counted last: an extension that sees it changed
            // reads the words of this rewind.
            let rewinds = write.rewinds;
            self.region.set(WRITE_SEAT, Word::Rewind, next as u32);
            self.region.set(WRITE_SEAT, Word::Taken, next as u32);
            self.region.set(WRITE_SEAT, Word::Retries, rewinds);
            self.region.set(WRITE_SEAT, Word::Pass, rewinds);
            self.region.signal(WRITE_SEAT);
        }
        write.answered = true;
        Ok(())
    }
    /// The server's FINAL of the open write, which ends it: its response
    /// record is checked against the write and published.
    fn last(&mut self, pool: &Pool, cell: &Landed) -> Result<(), c_int> {
        let header = &cell.header;
        let Some(write) = self
            .write
            .as_ref()
            .filter(|write| write.id == header.request)
        else {
            return Err(libc::EPROTO);
        };
        let refused = header.flags & REFUSED != 0;
        let response = if header.payload as usize == RESPONSE {
            // SAFETY: the cell landed whole in this slot of the lane's live
            // slab, and nothing writes the slot until `land` returns.
            let payload =
                unsafe { slice::from_raw_parts(pool.at(cell.slot).add(HEADER), RESPONSE) };
            if !header.intact(payload, timed_crc) {
                return Err(libc::EPROTO);
            }
            let mut record = [0; RESPONSE];
            record.copy_from_slice(payload);
            Some(Response(record))
        } else {
            None
        };
        let status = header.status as c_int;
        // A response record names the write and carries the FINAL's status.
        if response
            .as_ref()
            .is_some_and(|response| !response.valid(write.id) || response.status() != status)
        {
            return Err(libc::EPROTO);
        }
        let fits = match &response {
            // A refusal answers the REQUEST: no ACK precedes it, and it
            // names no handle and no bytes.
            _ if refused => {
                !write.answered
                    && response.as_ref().is_none_or(|response| {
                        response.handle() == 0 && response.transferred() == 0
                    })
            }
            // Only a refusal leaves its response out.
            None => false,
            Some(response) => {
                let transferred = response.transferred();
                response.handle() == write.request.handle
                    && if status != 0 {
                        transferred <= write.request.length
                    } else {
                        // A write succeeds once its last cell was sent.
                        write.taken == write.total && transferred == write.request.length
                    }
            }
        };
        if !fits {
            return Err(libc::EPROTO);
        }
        self.region.finish(
            WRITE_SEAT,
            header.status,
            refused,
            response.as_ref().map(|response| &response.0),
        );
        // The DATA of it that waits is dropped before the next REQUEST is
        // queued, which would pass it on its way out.
        self.finished = write.id;
        self.dropping = Some(write.id);
        self.write = None;
        Ok(())
    }
}
impl Channel for Client {
    fn kept(&mut self) -> bool {
        mem::take(&mut self.kept)
    }
    fn hands(&self) -> bool {
        !self.writes_only
    }
    fn forsake(&mut self) -> Forsaken {
        Forsaken {
            slots: mem::take(&mut self.held)
                .iter()
                .filter_map(|held| held.checked_sub(1))
                .collect(),
            held: self.token.take(),
        }
    }
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        self.kept = false;
        if self.failed != 0 {
            return Err(self.failed);
        }
        // What the judgement refuses is the server's fault.
        self.judge(pool, &cell).map_err(|code| self.fault(code))
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        if self.failed != 0 {
            return;
        }
        // The feeds of the first turn after the wake pop what the bell rang
        // for: the turn's end clears the mark (`turned`).
        let woke = self.woke;
        if let Some(id) = self.dropping.take() {
            out.drop_data(id);
        }
        // What is due leaves before the next descriptor is taken, so
        // REQUESTs leave in the order of their IDs, and a control cell that
        // found no slot stops the taking.
        let mut sent = self.control(pool, out);
        let mut taken = Ok(());
        let mut pops = 0;
        // Once the channel remembers CANCELLING requests a CANCEL more
        // closes it, so it takes one descriptor in a call: the FINAL that
        // frees a place may land first.
        while sent && pops < POPS && (pops == 0 || self.cancelling.len() < CANCELLING) {
            let descriptor = match self.region.pop() {
                Ok(Some(descriptor)) => descriptor,
                Ok(None) => break,
                Err(code) => {
                    taken = Err(code);
                    break;
                }
            };
            pops += 1;
            taken = self.take(descriptor, woke);
            if taken.is_err() {
                break;
            }
            sent = self.control(pool, out);
        }
        let checked = taken.and_then(|()| self.stalled().map_or(Ok(()), Err));
        if let Err(code) = checked {
            // A descriptor or a seat that breaks the rules, or a write
            // that waited too long to be fed: the extension's doing.
            out.close(self.fail(code));
            return;
        }
        if sent {
            self.pump(pool, out);
        }
    }
    fn end(&mut self, code: c_int, lost: bool) {
        // A channel that closed itself published its state then, and keeps
        // it. Otherwise the link retired, or the lane closed the channel,
        // alone, because the server sent it nothing for the stall time
        // (`Lane::stalled`): no other end comes without `lost`.
        let state = if lost {
            region::TLRegionStateLost
        } else {
            region::TLRegionStateFaulted
        };
        self.close(state, code);
    }
    fn busy(&self) -> bool {
        // A cell of the server's is expected: a read's, once its REQUEST is
        // queued, the answer to a write's whole window, or the FINAL of a
        // request the extension gave up. A write that waits for its
        // extension expects none (`stalled`).
        let read = self.reads.iter().flatten().any(|read| !read.unsent);
        let write = |write: &Write| !write.unsent && write.taken == write.end;
        read || self.write.as_ref().is_some_and(write) || !self.cancelling.is_empty()
    }
    fn need(&self) -> Need {
        if self.failed != 0 {
            return Need::Idle;
        }
        // A descriptor the extension pushed: the next turn takes it.
        if self.region.pending() {
            return Need::Poll(Hold::CLIENT);
        }
        // A control cell that is due and not queued found no free slot: the
        // turn after a SEND completes queues it.
        let unsent = self.cancelling.iter().any(|given| given.unsent)
            || self.write.as_ref().is_some_and(|write| write.unsent)
            || (self.reads.iter().flatten())
                .any(|read| self.read_sendable(read) || read.due.is_some());
        // A write whose window is sent: the next window waits for the
        // server's answer, which may come at any time.
        let answer = self
            .write
            .as_ref()
            .is_some_and(|write| write.taken == write.end);
        // A pre-staged READ held behind a cancelled predecessor awaits that
        // predecessor's FINAL before it can send its REQUEST.
        let waiting_cancel =
            !self.cancelling.is_empty() && self.reads.iter().flatten().any(|read| read.unsent);
        if unsent || answer || waiting_cancel {
            return Need::Poll(Hold::CLIENT);
        }
        // Each sent read's cells come in order, so a read waits for a count of
        // them, the fewest of which is the channel's. A pre-staged READ whose
        // REQUEST has not left yet does not shorten the active read's nap.
        match self
            .reads
            .iter()
            .flatten()
            .filter(|read| !read.unsent)
            .map(Read::awaits)
            .min()
        {
            None => Need::Idle,
            Some(_) if !self.confirmed => Need::Poll(Hold::CLIENT),
            Some(cells) => Need::Cells(cells),
        }
    }
    fn pending(&self) -> bool {
        // A descriptor the extension pushed, which the turn takes before
        // it lands the cells a nap left. Not while the channel remembers
        // CANCELLING requests: a CANCEL more closes it unless the FINAL
        // that frees a place lands first, so that one waits for the turn's
        // landing.
        self.failed == 0 && self.cancelling.len() < CANCELLING && self.region.pending()
    }
    fn arm(&self, wait: u32) -> bool {
        // A descriptor in the ring is the extension's push before the wait:
        // the thread turns to take it instead. A folder with no bell is
        // armed too, which costs a store, and still tells of a descriptor
        // that waits.
        self.region.arm(wait)
    }
    fn disarm(&self) {
        self.region.disarm();
    }
    fn rung(&mut self, woke: u64) {
        self.woke = Some(woke);
        self.read_bell();
    }
    fn turned(&mut self) {
        self.woke = None;
    }
    fn listen(&mut self) {
        // The extension's first datagram, which it sends as its port takes
        // the bell, comes while the thread polls, and only a wait would
        // take its event.
        if !self.confirmed {
            self.read_bell();
        }
    }
}
impl Drop for Client {
    fn drop(&mut self) {
        // Dropped while it served the region: the lane let the channel go.
        if !self.over {
            self.region.set_state(region::TLRegionStateDetached, 0);
        }
    }
}

#[cfg(test)]
#[path = "agent_client_tests.rs"]
mod tests;
