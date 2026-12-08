//! A lane's server reads over fixed-length cells: a BATCH and a stream READ,
//! and a same-kind successor a client opens while one is in flight. The lane
//! (server.rs) took the request and the server's checks admitted it; this
//! module sends its data and takes its ACKs, until the client has every byte
//! or the lane ends. The lane here is the session's front of its channel:
//! the thread that runs the link posts the cells this module queues and
//! hands over the cells that land, and the session's thread runs this
//! module.
//!
//! A transaction is cut twice. A part is what the file is read in: one exact
//! read of up to TLSharePayloadBytes into staging, a READ's next 1 MiB or
//! one batch entry (read.rs, Transfer). A cell is what crosses the link: a
//! part's bytes are copied from staging into up to 16 slots of the lane's
//! pool, a full payload each and the last one the rest, so each batch entry
//! starts a new cell and a sequence counts cells across the whole request.
//! The server never reads a file into registered memory.
//!
//! One loop on the session's thread prepares, queues and waits. A group is
//! up to TLShareDepth consecutive parts, at most 48 cells, prepared by that
//! thread between its polls and by the libdispatch workers the serving Mac's
//! fastReads setting allows (read.rs, Fill). A part's cells are queued on
//! the lane as soon as it is prepared, in order, and the lane's link posts
//! them while its SEND depth allows. One group is prepared at a time, since
//! the staging holds one group's parts, and the next starts only while the
//! lane's reads hold at most three groups' slots between them: 144 cells
//! prepared, queued or in flight. That is the session's bound in the pool
//! its link's sessions share, and the lane holds the session to it as well
//! (server.rs, PREPARED). A group's slots come from the lane
//! (`Lane::slots`), which waits for them while the link's pool is short:
//! the loop asks once the lane has every cell of the group before.
//!
//! A BATCH is one pass over its cells. A READ is sent in windows of
//! TLRangeWindowMessages parts, 384 cells (24 MiB), and each pass waits for
//! the client's ACK: the lane acts on it once every SEND of the pass completed.
//! The first group of a READ's next window is prepared during the window's
//! last cells and queued when the ACK advances. An ACK with EBADMSG names
//! the first cell to send again: a 48-cell boundary of a READ, the first
//! cell of a batch entry, within the pass. The pass from there reads the
//! file again. A pass may be asked for again TLShareMaximumRetries times,
//! counted anew once a window advances: the retry ACK after that ends the
//! lane with EBADMSG, and any other ACK the pass does not expect ends it
//! with EPROTO.
//!
//! Two requests. While a BATCH or stream READ is served, its client may
//! open one more of the same kind: a BATCH within the last 3 MiB of the
//! batch in flight, or a stream READ while the current READ finishes
//! draining. The server's checks run on it at once (Host::admit), and its
//! first pass's cells follow the last cell of the first's final pass, group
//! by group, before the first's ACK is acted on, as far as the 144-cell
//! session bound allows. Each request's cells stay in their own order; the
//! two may interleave on the link only around a retry. A retry pass of the
//! first is prepared before the parts of the second that no group has yet,
//! and its cells are queued behind those the lane already has and those of
//! a group of the second being prepared: the second is not dropped, and
//! nothing of it is sent twice. Each request's ACK is acted on once every
//! SEND of that request's own pass completed, whatever the other has on its
//! way, and each request's SENDs have their own deadline. When the first
//! ends at its last ACK, the second becomes the first, once read admission
//! was checked again (Host::admitted), and a new second may follow it. An
//! ACK of the second that lands before that waits for it. The link's thread
//! watches for the successor's REQUEST itself, from the read's successor
//! cell on (server.rs, `End::need`), so that the REQUEST lands as it comes
//! and not a nap later.
//!
//! No mismatched request may be second. A READ behind a BATCH, a BATCH behind
//! a READ, or a WRITE behind either ends the lane with EPROTO, as does a
//! request beside two the lane serves; the lane itself refuses a third open
//! read. One request is held instead: a same-kind read that lands after the
//! first's last ACK did, while that ACK still waits here for the pass's
//! SENDs. The lane has two reads open again, and the request is checked and
//! becomes the second once the first ended.
//!
//! A request that lands behind the first's last ACK is not beside the
//! first: the lane closed the first at that ACK, and its client may open
//! what it likes next. While the ACK still waits here for the pass's SENDs
//! the loop may take such a request. With no second request served, one
//! that cannot be a second is the caller's: the loop hands it back to the
//! lane, takes no more events, and ends once the pass's SENDs completed.
//!
//! A read that fails ends the lane: the cells queued before the failure are
//! sent and complete, then the caller gets the error, reported for the first
//! request. A request the server's checks refuse gets one FINAL: `refuse` for
//! the request an idle lane took, and for a second one a FINAL in its place,
//! after the last cell of the first's pass was posted. The lane then goes on
//! with the first, and with a new second when one comes. Only a second
//! refused with EACCES, revoked admission, ends the lane, as a second whose
//! admission is found revoked when it becomes the first does: at the first's
//! last ACK, after the first was reported, or at its retry ACK, which is not
//! served.
//!
//! A request its client cancels (the lane's CANCEL event, or a call about
//! the request that finds it closed, `Lane::cancelled`) ends at once and
//! alone. The lane closed it and queued its FINAL, and dropped its cells
//! that waited. This loop ends the fill of its group, gives the slots of
//! the cells it had not queued back, and reports the request as failed with
//! ECANCELED. A cancelled first request gives its place to the second, as
//! one that ended at its last ACK does, and a cancelled second leaves the
//! first as it was. The lane goes on.
//!
//! The link's thread posts and polls, so the read profile counts the time
//! of this loop's poll of the lane as a SEND poll's while cells are queued
//! or in flight and as an ACK poll's otherwise, and its post time is the
//! time to queue prepared cells. A second request counts in the record of
//! the batch it follows: as a successor once admitted, and as a ready one
//! when its first cells were queued while that batch's last were still on
//! their way. Otherwise the boundary is the time from the completion of
//! that batch's pass to the second's first cells. No retry abandons a
//! second request. The profile also times the session's waits: each
//! request's take from its REQUEST's landing, each group's wait for its
//! pool slots, and each rest of the loop by how it ended, with the rests
//! of a whole slice after which the loop found news no signal had told it
//! of (`missed`).
use super::server::{CHECK_POLLS, Event, Lane, PREPARED, Rest};
use crate::{
    cell, crc, protocol,
    read::{self, DEPTH, Failure, Fill, Finished, Prepare, ReadContext, Transfer, Tx},
    read_profile::{self, ServerReadPhases},
};
use std::{ffi::c_int, ptr, rc::Rc, time::Instant};

/// How a request its client cancelled is reported.
const CANCELLED: Failure = (libc::ECANCELED, c"read_cancelled");
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
/// A part's bytes at most, and its staging range.
const PART_BYTES: usize = protocol::TLSharePayloadBytes as usize;
/// The cells of one part at most.
const PART: usize = PART_BYTES / PAYLOAD;
/// The cells of one group at most.
const GROUP: usize = DEPTH * PART;
/// The cells the lane's reads hold at most between them, prepared, queued
/// or in flight: three groups', the session's bound in its link's pool,
/// past which the lane takes no slot for it.
const HELD: usize = 3 * GROUP;
const _: () = assert!(HELD == PREPARED);
// A group keeps one bit for each of its parts (`Group::own`).
const _: () = assert!(DEPTH <= u8::BITS as usize);
// A prepared cell's header waits in the header's place of its slot.
const _: () = assert!(size_of::<cell::Header>() <= HEADER);

/// The server as a lane's reads see it: its checks of a second request,
/// and where a transaction's outcome goes.
pub(crate) trait Host {
    /// The per-request checks of the successor BATCH or READ `request`, which
    /// the client opened as `id` while another read of the same kind is
    /// served: injected status, the handle table, lane-local bounds, and read
    /// admission last. Ok is the transaction, under that ID; Err is the errno
    /// its FINAL carries.
    fn admit(&mut self, id: u64, request: &cell::Request) -> Result<Tx, c_int>;
    /// Read admission still holds.
    fn admitted(&self) -> bool;
    /// One transaction ended: telemetry and the profile on success, the read
    /// failure on error.
    fn finished(&mut self, outcome: &Finished<'_>);
}

/// One part of a group: where its payload comes from, which staging range
/// it passes through and which slots its cells fill.
#[derive(Clone, Copy)]
struct Part {
    descriptor: c_int,
    /// Lane-local logical file offset, which its first cell's header names.
    offset: u64,
    length: usize,
    /// Start of this part's range in the staging buffer.
    scratch: usize,
    /// Its place among the transaction's parts, and in its advice.
    index: usize,
    /// The sequence of its first cell.
    sequence: u64,
    /// Where the slot of each of its cells starts.
    cells: [*mut u8; PART],
}
impl Part {
    /// How many cells it takes.
    fn count(&self) -> usize {
        self.length.div_ceil(PAYLOAD)
    }
}

/// One admitted transaction as the cells it travels in.
struct Cells<'a> {
    transfer: Transfer<'a>,
    /// The lane's channel number, which every cell's header carries.
    channel: u32,
    /// The first cell of each batch entry, then the batch's cell count.
    /// Empty for a READ, whose every part but the last is 16 cells.
    firsts: Vec<u64>,
}
impl<'a> Cells<'a> {
    fn new(context: &'a ReadContext, tx: Tx, helpers: u32, channel: u32) -> Result<Self, c_int> {
        let transfer = Transfer::new(context, tx, helpers)?;
        let mut firsts = Vec::new();
        if transfer.batch() {
            let mut cells = 0;
            for entry in &transfer.tx.entries {
                firsts.push(cells);
                cells += cell::cells(u64::from(entry.length));
            }
            firsts.push(cells);
        }
        Ok(Self {
            transfer,
            channel,
            firsts,
        })
    }
    fn id(&self) -> u64 {
        self.transfer.tx.id
    }
    fn parts(&self) -> u64 {
        self.transfer.messages
    }
    /// The first cell of `part`, or the transaction's cell count for the
    /// part after its last.
    fn first(&self, part: u64) -> u64 {
        if self.transfer.batch() {
            self.firsts[part as usize]
        } else {
            (part * PART as u64).min(cell::cells(self.transfer.tx.length))
        }
    }
    /// The part a retry starts at when it names `cell`: a batch entry whose
    /// first cell it is, or the part at a READ's 48-cell boundary.
    fn boundary(&self, cell: u64) -> Option<u64> {
        if self.transfer.batch() {
            let entries = &self.firsts[..self.firsts.len() - 1];
            let part = entries.iter().position(|&first| first == cell)?;
            Some(part as u64)
        } else {
            cell.is_multiple_of(GROUP as u64)
                .then_some(cell / PART as u64)
        }
    }
    /// The group of parts first..first+count, whose fill starts at once,
    /// with a slot of the lane's pool for each of its cells, which the
    /// lane waits for while the pool has too few (`Lane::slots`): an error
    /// is that wait's.
    fn group(
        self: &Rc<Self>,
        lane: &mut Lane<'_>,
        first: u64,
        count: u32,
        gate: Gate,
    ) -> Result<Group<'a>, c_int> {
        if count == 0 || count as usize > DEPTH {
            return Err(libc::EINVAL);
        }
        let mut sources = [(0, 0, 0); DEPTH];
        let mut cells = 0;
        for (index, source) in sources[..count as usize].iter_mut().enumerate() {
            *source = self.transfer.source(first + index as u64)?;
            cells += source.2.div_ceil(PAYLOAD);
        }
        let mut slots = [0; GROUP];
        lane.slots(&mut slots[..cells])?;
        let pool = lane.pool();
        let mut parts = [Part {
            descriptor: -1,
            offset: 0,
            length: 0,
            scratch: 0,
            index: 0,
            sequence: 0,
            cells: [ptr::null_mut(); PART],
        }; DEPTH];
        let mut taken = slots[..cells].iter();
        for (index, part) in parts[..count as usize].iter_mut().enumerate() {
            let (descriptor, offset, length) = sources[index];
            let place = first + index as u64;
            let mut places = [ptr::null_mut(); PART];
            let lengths = (0..length)
                .step_by(PAYLOAD)
                .map(|at| (length - at).min(PAYLOAD));
            for ((at, bytes), &slot) in places.iter_mut().zip(lengths).zip(&mut taken) {
                // The preparation writes the slot up to its payload's end:
                // the watermark covers that before any thread writes.
                pool.mark(slot, pool.dirty(slot).max(HEADER + bytes));
                *at = pool.at(slot);
            }
            *part = Part {
                descriptor,
                offset,
                length,
                scratch: index * PART_BYTES,
                index: place as usize,
                sequence: self.first(place),
                cells: places,
            };
        }
        // A helper that publishes a part wakes the session if it parked
        // for it.
        let notify = Some(lane.notifier());
        Ok(Group {
            fill: Fill::start(self, parts, count, notify),
            count,
            handed: 0,
            own: 0,
            slots,
            cells,
            queued: 0,
            gate,
        })
    }
}
// SAFETY: a part's preparation writes its own staging range and the slots
// the lane took from the pool for its cells, which no receive or SEND
// names and nothing else reads until the session's thread queues them. It
// reads the transaction, which no thread writes during a fill.
unsafe impl Prepare for Cells<'_> {
    type Part = Part;
    /// Reads one part's payload into its staging range, then cuts it into
    /// its cells: each payload after the header's place of its slot, and
    /// the cell's header, not yet sealed, in that place for the session's
    /// thread to queue. It may run on a helper thread.
    fn fill_part(&self, part: &Part) -> Result<(), c_int> {
        // SAFETY: group() gave each part of the one fill that uses the
        // checked staging its own range, and the fill claims a part once.
        let payload = unsafe {
            self.transfer.stage(
                part.index,
                part.descriptor,
                part.offset,
                part.scratch,
                part.length,
            )
        }?;
        for (index, bytes) in payload.chunks(PAYLOAD).enumerate() {
            let header = cell::Header::data(
                self.channel,
                self.id(),
                part.sequence + index as u64,
                part.offset + (index * PAYLOAD) as u64,
                bytes,
                false,
                crc::checksum,
            );
            let at = part.cells[index];
            // SAFETY: a slot of the lane's live slab, a cell long, that
            // group() took for this cell alone and whose watermark covers
            // these bytes; staging is disjoint from the slab. The slab is
            // not aligned for a header.
            unsafe {
                ptr::copy_nonoverlapping(bytes.as_ptr(), at.add(HEADER), bytes.len());
                at.cast::<cell::Header>().write_unaligned(header);
            }
        }
        Ok(())
    }
    fn transfer(&self) -> &Transfer<'_> {
        &self.transfer
    }
}

/// When a group's cells may be queued.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Gate {
    /// The first request's current pass, in order.
    Pass,
    /// A READ's next window's first group, prepared during this window's
    /// last cells: only after this window's ACK advanced.
    Window,
    /// The second request's cells, in order: behind the cells of the
    /// first's pass, before that pass's ACK is acted on.
    Second,
}

/// Up to TLShareDepth consecutive parts of one pass. A group holds the
/// slots of its cells from the start of its fill until the lane has them,
/// part by part in order, or until it is discarded.
struct Group<'a> {
    fill: Fill<Cells<'a>>,
    /// Its parts, and how many of them the lane has.
    count: u32,
    handed: u32,
    /// One bit for each part the session's thread prepared itself, by its
    /// place in the group: a part it hands that no helper prepared brings
    /// no news a rest could have missed (`helped`).
    own: u8,
    /// The slots of its cells, in sequence order, and how many of them the
    /// lane has.
    slots: [u16; GROUP],
    cells: usize,
    queued: usize,
    gate: Gate,
}
/// Whether the `count` parts of a group from its part `from` on include
/// one that the session's thread did not prepare itself, as `own` says: a
/// helper's, whose publication counts a change (`Lane::notifier`).
fn helped(own: u8, from: u32, count: u32) -> bool {
    (from..from + count).any(|part| own & (1 << part) == 0)
}
/// Whether the step after a rest that slept its whole slice from the count
/// `from` found news while the count reads `now`: parts a helper prepared
/// (`helped`), an event it took, or a group it planned. Each of those
/// counts a change when it comes, so news at an unmoved count is a change
/// whose signal came too late for the rest, or never. The step's poll
/// looks at the inbox itself after such a rest (`Lane::relook`), so an
/// event that came with no signal is taken, and counted, there.
fn missed(from: u32, now: u32, helped: bool, took: bool, planned: bool) -> bool {
    now == from && (helped || took || planned)
}

impl Group<'_> {
    /// The prepared parts after the handed ones, and the error of the part
    /// after them if its preparation failed.
    fn ready(&self) -> (u32, c_int) {
        let handed = self.handed as usize;
        let mut index = handed;
        while index < self.count as usize {
            match self.fill.result(index) {
                Some(0) => index += 1,
                Some(error) => return ((index - handed) as u32, error),
                None => break,
            }
        }
        ((index - handed) as u32, 0)
    }
}

/// What the lane does about a pass's ACK.
#[derive(Debug, PartialEq, Eq)]
enum Ack {
    Advance,
    /// The part the next pass starts at.
    Retry(u64),
    /// The error that ends the lane.
    Reject(c_int),
}

/// The second request the client has open, taken while the first is
/// served.
struct Second<'a> {
    id: u64,
    batch: bool,
    state: State<'a>,
    /// When its cells, or its FINAL, were last queued with none of its own
    /// on their way: their completion deadline starts then.
    since: f64,
}
enum State<'a> {
    /// The server's checks admitted it.
    Admitted {
        cells: Rc<Cells<'a>>,
        /// Parts of it given to groups.
        filled: u64,
        /// Its first cells are with the lane.
        started: bool,
        /// The ACK of its pass, as (status, next), which landed before the
        /// request became the first.
        inbox: Option<(u32, u64)>,
    },
    /// The server's checks refused it with this errno. `sent` once its
    /// FINAL is queued.
    Refused { status: c_int, sent: bool },
}
impl Second<'_> {
    /// Refused because read admission was revoked: the lane ends after it.
    fn revoked(&self) -> bool {
        matches!(self.state, State::Refused { status, .. } if status == libc::EACCES)
    }
}

/// How the lane loop left its requests.
#[derive(Clone, Copy)]
enum Served {
    /// The lane serves no read.
    Idle,
    /// Read admission was revoked: the lane ends with EACCES, as a refusal
    /// for it does.
    Revoked,
}

/// The lane loop. One group exists at a time: the one being prepared, whose
/// parts the lane takes as they are ready, or a READ's next window's first,
/// which waits for the window's ACK. It is the first request's, or the
/// second's once every part of the first's pass has had its group. Only
/// the session's thread queues cells and polls the lane, once per
/// iteration; a pass's ACK is acted on once every SEND of the pass
/// completed.
struct Pipeline<'c, 'l, 'a> {
    context: &'a ReadContext,
    lane: &'c mut Lane<'l>,
    host: &'c mut dyn Host,
    /// The helpers of each transaction's fills: a second request is
    /// prepared with those the first one started with.
    helpers: u32,
    /// The first request: the one whose pass is served.
    cur: Rc<Cells<'a>>,
    /// [start, end) of the current window pass, in parts.
    pass: (u64, u64),
    /// First part of the pass not yet given to a group.
    filled: u64,
    retries: u32,
    /// The first request's phases, since it became the first.
    phases: ServerReadPhases,
    started: Instant,
    /// When the idle lane took the transaction, until its first cells are
    /// posted.
    taken: Option<Instant>,
    /// The first request's outcome was reported.
    retired: bool,
    /// A request of the client's waits in the lane behind the first's last
    /// ACK: it is the caller's, and so is every event from here.
    follows: bool,
    next: Option<Second<'a>>,
    /// A BATCH that landed while the lane served two requests and the
    /// first's last ACK waited in the inbox: the second once the first
    /// ended.
    held: Option<(u64, cell::Request)>,
    group: Option<Group<'a>>,
    /// The current pass's ACK, as (status, next), taken before it can be
    /// acted on.
    inbox: Option<(u32, u64)>,
    /// When cells of the first request were last queued with none of its
    /// own on their way: their completion deadline starts then.
    since: f64,
    /// When the lane found every SEND of a batch's pass complete with no
    /// cell of a second request behind them: that request's first cells
    /// are timed from here.
    completed: Option<Instant>,
    /// When the lane found the pass complete with its ACK still missing.
    waiting: Option<f64>,
    /// Iterations since the lane loop last made progress.
    idle: u32,
    /// The count of the lane's changes before the loop last looked at the
    /// lane and the group (`Lane::changes`): the next step rests only until
    /// a change after it.
    seen: u32,
    /// The count the last rest slept its whole slice from, until the next
    /// step takes it to judge whether a signal was missed (`missed`).
    sliced: Option<u32>,
    /// How the loop ends, once a cancelled first request left no request
    /// to serve.
    over: Option<Served>,
}

impl<'c, 'l, 'a> Pipeline<'c, 'l, 'a> {
    fn new(
        context: &'a ReadContext,
        lane: &'c mut Lane<'l>,
        host: &'c mut dyn Host,
        first: Cells<'a>,
        helpers: u32,
        taken: Instant,
    ) -> Self {
        let pass = read::window(0, first.parts());
        let since = lane.clock();
        let seen = lane.changes();
        Self {
            context,
            lane,
            host,
            helpers,
            cur: Rc::new(first),
            pass,
            filled: 0,
            retries: 0,
            phases: ServerReadPhases::default(),
            started: Instant::now(),
            taken: Some(taken),
            retired: false,
            follows: false,
            next: None,
            held: None,
            group: None,
            inbox: None,
            since,
            completed: None,
            waiting: None,
            idle: 0,
            seen,
            sliced: None,
            over: None,
        }
    }

    fn serve(&mut self) -> Result<Served, Failure> {
        loop {
            if self.follows {
                // Only the SENDs of the first's pass are still awaited, and
                // no event is this loop's to take.
                let deadline = self.lane.clock() + self.lane.timeout();
                self.lane
                    .settle(deadline)
                    .map_err(|error| (error, c"read_send_completion"))?;
            } else {
                self.step()?;
                if let Some(served) = self.over.take() {
                    return Ok(served);
                }
            }
            // The count before the looks the next step may rest on: whether
            // the pass is complete, here, and the group's parts and the
            // lane's cells, there. A change during them ends that rest.
            self.seen = self.lane.changes();
            self.answer(false)?;
            let Some((status, next)) = self.inbox.filter(|_| self.passed()) else {
                continue;
            };
            self.inbox = None;
            self.waiting = None;
            let (_, end) = self.pass;
            let parts = self.cur.parts();
            match self.judge(status, next) {
                Ack::Advance if end < parts && self.next.as_ref().is_some_and(Second::revoked) => {
                    // The lane ends once the revoked second request has its
                    // FINAL: the first does not start another window.
                    self.refused()?;
                    return Ok(Served::Revoked);
                }
                Ack::Advance if end < parts => {
                    // The next window's first group, prepared during this
                    // window's last cells, starts the next pass. A failure
                    // to prepare it shows only now that it is needed.
                    self.filled = match self.group.as_mut() {
                        Some(group) => {
                            debug_assert_eq!(group.gate, Gate::Window);
                            group.gate = Gate::Pass;
                            end + u64::from(group.count)
                        }
                        None => end,
                    };
                    self.retries = 0;
                    self.pass = read::window(end, parts);
                }
                Ack::Advance => {
                    self.retire(None);
                    if let Some(served) = self.follow()? {
                        return Ok(served);
                    }
                }
                Ack::Retry(_) if self.next.as_ref().is_some_and(Second::revoked) => {
                    // The lane ends once the second request has its FINAL:
                    // the first is not served again.
                    self.refused()?;
                    return Ok(Served::Revoked);
                }
                Ack::Retry(part) => {
                    // What was prepared for the next window is discarded:
                    // the pass from `part` reads the file again. A group of
                    // the second request stays, and its cells are queued
                    // before the group of this pass that is planned next.
                    if self
                        .group
                        .as_ref()
                        .is_some_and(|group| group.gate == Gate::Window)
                    {
                        self.discard();
                    }
                    self.retries += 1;
                    self.filled = part;
                    self.pass = read::window(part, parts);
                    self.completed = None;
                }
                Ack::Reject(error) => return Err((error, c"read_ack_rejected")),
            }
        }
    }

    /// Counts the session's take of request `id` at `at`, in the first
    /// request's record: the time since its REQUEST landed, and whether
    /// the front slept then. A request whose landing the lane no longer
    /// has is not counted.
    fn took(&mut self, id: u64, at: Instant) {
        if let Some(landing) = self.lane.landed(id) {
            let waited = at.saturating_duration_since(landing.at);
            self.phases.takes += 1;
            self.phases.take_ns += u64::try_from(waited.as_nanos()).unwrap_or(u64::MAX);
            self.phases.takes_parked += u64::from(landing.parked);
        }
    }

    /// What follows the first request, once its outcome was reported: the
    /// second becomes the first, and the loop goes on (None), or the loop
    /// ends, with no read to serve or with read admission revoked.
    fn follow(&mut self) -> Result<Option<Served>, Failure> {
        match self.next.take() {
            None => Ok(Some(Served::Idle)),
            Some(Second {
                state:
                    State::Admitted {
                        cells,
                        filled,
                        inbox,
                        ..
                    },
                since,
                ..
            }) => {
                // Admission is checked again once the request before it is
                // over; cells of this one may have left already.
                if !self.host.admitted() {
                    return Ok(Some(Served::Revoked));
                }
                self.promote(cells, filled, inbox, since);
                if let Some((id, request)) = self.held.take() {
                    self.admit(id, &request);
                }
                Ok(None)
            }
            Some(refused) => {
                let revoked = refused.revoked();
                self.next = Some(refused);
                self.refused()?;
                Ok(Some(if revoked {
                    Served::Revoked
                } else {
                    Served::Idle
                }))
            }
        }
    }

    /// The client cancelled request `id`, which the lane closed, with its
    /// FINAL: nothing more of it is prepared or queued, and it is reported
    /// as failed with ECANCELED. The first request gives its place to the
    /// second, or ends the loop (`over`). The second leaves the first as it
    /// was, and a request held behind it takes its place.
    fn cancel(&mut self, id: u64) -> Result<(), Failure> {
        // A read behind the first, of which no cell was acknowledged.
        let unserved = |host: &mut dyn Host, batch: bool| {
            host.finished(&Finished {
                id,
                batch,
                messages: 0,
                bytes: 0,
                failure: Some(CANCELLED),
                phases: &ServerReadPhases::default(),
            });
        };
        let second = self
            .group
            .as_ref()
            .is_some_and(|group| group.gate == Gate::Second);
        if id == self.cur.id() {
            // The group of its pass, or of its next window. A group of the
            // second request stays.
            if !second {
                self.discard();
            }
            self.inbox = None;
            self.waiting = None;
            self.retire(Some(CANCELLED));
            self.over = self.follow()?;
        } else if let Some(next) = self.next.take_if(|next| next.id == id) {
            // A refused request is reported nowhere, cancelled or not.
            if let State::Admitted { cells, .. } = next.state {
                if second {
                    self.discard();
                }
                self.phases.successors_abandoned += 1;
                unserved(self.host, cells.transfer.batch());
            }
            if let Some((id, request)) = self.held.take() {
                self.admit(id, &request);
            }
        } else if let Some((_, request)) = self.held.take_if(|held| held.0 == id) {
            unserved(
                self.host,
                request.operation == protocol::TLShareCellOperationBatch,
            );
        }
        Ok(())
    }

    /// The cells of the first request's current pass are all with the lane.
    fn handed(&self) -> bool {
        self.filled == self.pass.1
            && self
                .group
                .as_ref()
                .is_none_or(|group| group.gate != Gate::Pass)
    }

    /// Every SEND of the first request's current pass completed, whatever
    /// the second has on its way; a READ's next window's first group may be
    /// prepared.
    fn passed(&self) -> bool {
        self.handed() && self.lane.owed(self.cur.id()) == 0
    }

    /// Cells are queued on the lane or in flight.
    fn sending(&self) -> bool {
        self.lane.traffic() != (0, 0)
    }

    /// A request's cells have been on their way for longer than the lane's
    /// timeout at `now`.
    fn overdue(&self, now: f64) -> bool {
        let timeout = self.lane.timeout();
        let late = |id: u64, since: f64| now >= since + timeout && self.lane.owed(id) != 0;
        late(self.cur.id(), self.since)
            || self
                .next
                .as_ref()
                .is_some_and(|next| late(next.id, next.since))
    }

    /// The pass's ACK, judged: status 0 for all of the pass advances, and
    /// EBADMSG at a cell of the pass where a retry may start asks for the
    /// pass from there, up to TLShareMaximumRetries times.
    fn judge(&self, status: u32, next: u64) -> Ack {
        let (start, end) = self.pass;
        if status == 0 {
            return if next == self.cur.first(end) {
                Ack::Advance
            } else {
                Ack::Reject(libc::EPROTO)
            };
        }
        let part = self
            .cur
            .boundary(next)
            .filter(|part| status as u64 == libc::EBADMSG as u64 && (start..end).contains(part));
        match part {
            Some(part) if u64::from(self.retries) < protocol::TLShareMaximumRetries as u64 => {
                Ack::Retry(part)
            }
            Some(_) => Ack::Reject(libc::EBADMSG),
            None => Ack::Reject(libc::EPROTO),
        }
    }

    /// Reports the first request's outcome. Every fill of it has ended.
    fn retire(&mut self, failure: Option<Failure>) {
        self.retired = true;
        let outcome = self
            .cur
            .transfer
            .finished(&mut self.phases, self.started, failure);
        self.host.finished(&outcome);
    }

    /// The second request becomes the first: the cells of it that the lane
    /// has, and its group being prepared, are its first pass's, and an ACK
    /// that landed for it is that pass's.
    fn promote(
        &mut self,
        cells: Rc<Cells<'a>>,
        filled: u64,
        inbox: Option<(u32, u64)>,
        since: f64,
    ) {
        if let Some(group) = self.group.as_mut() {
            group.gate = Gate::Pass;
        }
        self.pass = read::window(0, cells.parts());
        self.filled = filled;
        self.retries = 0;
        self.cur = cells;
        self.phases = ServerReadPhases::default();
        self.started = Instant::now();
        self.retired = false;
        self.inbox = inbox;
        self.since = since;
        self.completed = None;
        self.waiting = None;
    }

    /// Runs the server's checks on the successor BATCH or READ `request`,
    /// opened as `id` behind the read being served, and makes it the second
    /// request: admitted, or refused with the errno its FINAL will carry.
    fn admit(&mut self, id: u64, request: &cell::Request) {
        let (context, helpers, channel) = (self.context, self.helpers, self.lane.channel());
        let batch = request.operation == protocol::TLShareCellOperationBatch;
        let admitted = self
            .host
            .admit(id, request)
            .and_then(|tx| Cells::new(context, tx, helpers, channel));
        let state = match admitted {
            Ok(cells) => {
                self.phases.successors += 1;
                State::Admitted {
                    cells: Rc::new(cells),
                    filled: 0,
                    started: false,
                    inbox: None,
                }
            }
            // A FINAL that refuses carries an errno.
            Err(status) => State::Refused {
                status: if status > 0 { status } else { libc::EIO },
                sent: false,
            },
        };
        self.next = Some(Second {
            id,
            batch,
            state,
            since: 0.,
        });
    }

    /// A refused second request's FINAL, in its place: queued once the
    /// last cell of the first's pass was posted, or at once when `now`,
    /// which the end of the first asks for. Once the SEND of a refusal
    /// that does not end the lane completed, the request is forgotten, and
    /// the client may open another.
    fn answer(&mut self, now: bool) -> Result<(), Failure> {
        let ready = now || (self.handed() && self.lane.unsent() == 0);
        let Some(Second {
            id,
            state: State::Refused { status, sent },
            since,
            ..
        }) = self.next.as_mut()
        else {
            return Ok(());
        };
        if !*sent {
            if !ready {
                return Ok(());
            }
            let id = *id;
            if let Err(error) = self.lane.last(id, *status, true, None) {
                // Its client gave the request up first: the lane sent its
                // FINAL.
                if self.lane.cancelled(id) {
                    return self.cancel(id);
                }
                return Err((error, c"read_refusal_prepare"));
            }
            *sent = true;
            *since = self.lane.clock();
        } else if *status != libc::EACCES && self.lane.owed(*id) == 0 {
            self.next = None;
        }
        Ok(())
    }

    /// The end of the first request with a refused second behind it: that
    /// one's FINAL is queued and its SEND completes.
    fn refused(&mut self) -> Result<(), Failure> {
        self.answer(true)?;
        let deadline = self.lane.clock() + self.lane.timeout();
        self.lane
            .settle(deadline)
            .map_err(|error| (error, c"read_refusal_completion"))
    }

    /// Ends the group's fill and gives the slots of the cells the lane does
    /// not have back to the pool.
    fn discard(&mut self) {
        if let Some(group) = self.group.take() {
            let Group {
                fill,
                slots,
                cells,
                queued,
                ..
            } = group;
            // No helper writes a slot once the fill ended.
            drop(fill);
            self.lane.pool().give(&slots[queued..cells]);
        }
    }

    /// The lane loop's end: a failure is reported once every fill ended.
    fn close(mut self, served: Result<Served, Failure>) -> Result<(), c_int> {
        self.discard();
        let failure = match served {
            Ok(Served::Idle) => return Ok(()),
            Ok(Served::Revoked) if self.retired => return Err(libc::EACCES),
            Ok(Served::Revoked) => (libc::EACCES, c"read_successor_refused"),
            Err(failure) => failure,
        };
        if self.retired {
            // The first request ended; the lane failed sending the FINAL
            // of the refused one behind it.
            if let Some(second) = self.next.take() {
                self.host.finished(&Finished {
                    id: second.id,
                    batch: second.batch,
                    messages: 0,
                    bytes: 0,
                    failure: Some(failure),
                    phases: &ServerReadPhases::default(),
                });
            }
        } else {
            self.next = None;
            self.retire(Some(failure));
        }
        Err(failure.0)
    }

    /// The next group to fill, in wire order: the pass's next group, a
    /// READ's next window's first, then the second request's next group.
    /// None while the lane's reads hold too many cells for another group's.
    fn plan(&mut self) -> Result<Option<Group<'a>>, Failure> {
        let (_, end) = self.pass;
        let parts = self.cur.parts();
        let (cells, first, limit, gate) = if self.filled < end {
            (&self.cur, self.filled, end, Gate::Pass)
        } else if end < parts {
            (&self.cur, end, parts, Gate::Window)
        } else if let Some(Second {
            state: State::Admitted { cells, filled, .. },
            ..
        }) = &self.next
            && *filled < read::window(0, cells.parts()).1
        {
            let second_end = read::window(0, cells.parts()).1;
            (cells, *filled, second_end, Gate::Second)
        } else {
            return Ok(None);
        };
        let count = (limit - first).min(DEPTH as u64) as u32;
        let taken = (cells.first(first + u64::from(count)) - cells.first(first)) as usize;
        // Past HELD, the lane signals the session once there is room.
        if !self.lane.fits(taken, HELD) {
            return Ok(None);
        }
        let stage = if gate == Gate::Second {
            c"read_successor_prepare"
        } else {
            c"read_prepare"
        };
        let started = Instant::now();
        let group = cells.group(self.lane, first, count, gate);
        self.phases.slot_waits += 1;
        self.phases.slot_wait_ns += read_profile::elapsed_ns(started);
        let group = group.map_err(|error| (error, stage))?;
        match (gate, self.next.as_mut()) {
            (Gate::Pass, _) => self.filled += u64::from(count),
            (
                Gate::Second,
                Some(Second {
                    state: State::Admitted { filled, .. },
                    ..
                }),
            ) => *filled += u64::from(count),
            _ => {}
        }
        Ok(Some(group))
    }

    /// Queues the cells of the group's prepared parts on the lane, in
    /// order: None when it queued none, and otherwise whether a helper
    /// prepared any of those parts (`helped`). A part whose preparation
    /// failed fails the lane once the cells queued before it were sent and
    /// their SENDs completed.
    fn hand(&mut self) -> Result<Option<bool>, Failure> {
        let Some(group) = self
            .group
            .as_mut()
            .filter(|group| group.gate != Gate::Window)
        else {
            return Ok(None);
        };
        let second = group.gate == Gate::Second;
        let (ready, failed) = group.ready();
        if ready == 0 {
            if failed == 0 {
                return Ok(None);
            }
            // The failure ended the fill's claims, and closing the pipeline
            // waits for the parts still being prepared.
            let deadline = self.lane.clock() + self.lane.timeout();
            self.lane
                .settle(deadline)
                .map_err(|error| (error, c"read_send_completion"))?;
            let stage = if second {
                c"read_successor_prepare"
            } else {
                c"read_prepare"
            };
            return Err((failed, stage));
        }
        // The lane queues no cell of a read that is not open. An ACK for
        // all of a read's cells closed it there, and no client sends one
        // before it has them. One that lands while the cells below are
        // queued shows there. A CANCEL closes a read at any cell: the
        // request then ends here, and the lane goes on.
        let id = match &self.next {
            Some(next) if second => next.id,
            _ => self.cur.id(),
        };
        if !self.lane.open(id) {
            return self.closed(id).map(|_| None);
        }
        // The request's completion deadline starts with the cells queued
        // while none of its own is on its way.
        match self.next.as_mut() {
            Some(Second {
                id,
                state: State::Admitted { started, .. },
                since,
                ..
            }) if second => {
                if self.lane.owed(*id) == 0 {
                    *since = self.lane.clock();
                }
                if !std::mem::replace(started, true) {
                    // Its first cells follow the first request's last on
                    // the link while those are still on their way. After
                    // that, the link idled since they completed.
                    if self.lane.owed(self.cur.id()) != 0 {
                        self.phases.successors_ready += 1;
                    } else if let Some(completed) = self.completed.take() {
                        self.phases.boundary_ns += read_profile::elapsed_ns(completed);
                    }
                }
            }
            _ => {
                if self.lane.owed(self.cur.id()) == 0 {
                    self.since = self.lane.clock();
                }
            }
        }
        let started = Instant::now();
        let mut refused = false;
        let mut headers = [cell::Header::default(); PART];
        for part in &group.fill.parts[group.handed as usize..][..ready as usize] {
            let count = part.count();
            for (dst, at) in headers[..count].iter_mut().zip(&part.cells[..count]) {
                // SAFETY: the part's result was loaded with Acquire
                // (Group::ready), so its preparation's writes are visible
                // here (Fill's ordering): it left this cell's header in the
                // header's place of the slot, which is not aligned for it.
                *dst = unsafe { at.cast::<cell::Header>().read_unaligned() };
            }
            // The part's slots are the lane's (or returned to the pool) either way.
            let queued = self.lane.data_batch(
                &group.slots[group.queued..group.queued + count],
                &headers[..count],
            );
            group.queued += count;
            if !queued {
                refused = true;
                break;
            }
        }
        if refused {
            return self.closed(id).map(|_| None);
        }
        let helped = helped(group.own, group.handed, ready);
        group.handed += ready;
        if group.handed == group.count {
            // Every slot is the lane's, and every part was prepared.
            self.group = None;
        }
        self.phases.post_ns += read_profile::elapsed_ns(started);
        self.phases.send_posts += 1;
        Ok(Some(helped))
    }

    /// The lane has request `id` closed while cells of it were still to
    /// queue. A request its client cancelled ends alone, and no cell was
    /// queued. Any other is the client's protocol error: its ACK for all of
    /// a read's cells came before it had them.
    fn closed(&mut self, id: u64) -> Result<bool, Failure> {
        if !self.lane.cancelled(id) {
            return Err((libc::EPROTO, c"read_uplink"));
        }
        self.cancel(id)?;
        Ok(false)
    }

    /// Acts on one event taken while the lane serves a read. The current
    /// pass's ACK waits in the inbox, and so does the second request's
    /// until that request is the first; a BATCH behind a batch is the
    /// second request, checked at once; a CANCEL ends its request alone;
    /// anything else ends the lane.
    fn take(&mut self, event: Event) -> Result<(), Failure> {
        const STRAY: Failure = (libc::EPROTO, c"read_uplink");
        match event {
            // An ACK answers a pass whose every cell the lane has: the
            // client sends it once it received them. One for all of a
            // read's cells closed the read at the lane, which queues no
            // cell of a read that is not open.
            Event::Ack { id, next, status }
                if id == self.cur.id() && self.inbox.is_none() && self.handed() =>
            {
                self.inbox = Some((status, next));
                Ok(())
            }
            Event::Ack { id, next, status } => {
                let grouped = self
                    .group
                    .as_ref()
                    .is_some_and(|group| group.gate == Gate::Second);
                match self.next.as_mut() {
                    Some(Second {
                        id: second,
                        state:
                            State::Admitted {
                                cells,
                                filled,
                                inbox,
                                ..
                            },
                        ..
                    }) if *second == id
                        && inbox.is_none()
                        && *filled == read::window(0, cells.parts()).1
                        && !grouped =>
                    {
                        *inbox = Some((status, next));
                        Ok(())
                    }
                    _ => Err(STRAY),
                }
            }
            Event::Request { id, request } => {
                // A refusal whose SEND completed has left its place.
                self.answer(false)?;
                let same_kind = if self.cur.transfer.batch() {
                    request.operation == protocol::TLShareCellOperationBatch
                } else {
                    request.operation == protocol::TLShareCellOperationRead
                };
                if !same_kind {
                    // Behind the first's last ACK, which closed the first
                    // at the lane and waits here for the pass's SENDs, the
                    // request is the client's next and the caller's.
                    let behind = self.inbox.is_some() && !self.lane.open(self.cur.id());
                    if behind && self.next.is_none() {
                        self.lane.back(event);
                        self.follows = true;
                        return Ok(());
                    }
                    return Err(STRAY);
                }
                match &self.next {
                    None => {
                        self.took(id, Instant::now());
                        self.admit(id, &request);
                    }
                    // The first's last ACK closed it at the lane, which
                    // opened this request beside the second.
                    Some(Second {
                        state: State::Admitted { .. },
                        ..
                    }) if self.held.is_none() && !self.lane.open(self.cur.id()) => {
                        self.took(id, Instant::now());
                        self.held = Some((id, request));
                    }
                    Some(_) => return Err(STRAY),
                }
                Ok(())
            }
            Event::Data { slot, .. } => {
                self.lane.free(&[slot]);
                Err(STRAY)
            }
            Event::Cancel { id } => self.cancel(id),
        }
    }

    /// One lane-loop iteration: prepared cells queued, one poll of the
    /// lane, the next group planned, at most one part prepared on this
    /// thread, and the liveness check. It never blocks longer than one
    /// part, one second request's checks or the wait for a group's slots.
    fn step(&mut self) -> Result<(), Failure> {
        // A rest of the step before that slept its whole slice, from this
        // count: news this step finds at that count came with no signal.
        let sliced = self.sliced.take();
        let unplanned = self.group.is_none();
        let handed = self.hand()?;
        if self.over.is_some() {
            return Ok(());
        }
        let mut progress = handed.is_some();
        let before = self.lane.traffic();
        let sending = before != (0, 0);
        let stage = if sending {
            c"read_send_completion"
        } else {
            c"read_uplink"
        };
        // After a whole slice the poll looks at the inbox itself: the
        // count the rest slept on hides an event that came with no signal.
        if sliced.is_some() {
            self.lane.relook();
        }
        let started = Instant::now();
        let polled = self.lane.poll();
        let elapsed = read_profile::elapsed_ns(started);
        if sending {
            self.phases.send_poll_ns += elapsed;
            self.phases.send_polls += 1;
        } else {
            self.phases.ack_poll_ns += elapsed;
            self.phases.ack_polls += 1;
        }
        let event = polled.map_err(|error| (error, stage))?;
        // The turn posted the transaction's first cells: the cold start of
        // the request the idle lane took ends.
        if handed.is_some()
            && let Some(taken) = self.taken.take()
        {
            self.phases.cold_first_post_ns = read_profile::elapsed_ns(taken);
        }
        // The turn posted cells or took completions.
        progress |= before != self.lane.traffic();
        let took = event.is_some();
        if let Some(event) = event {
            self.take(event)?;
            // A cancelled first request left no request to serve.
            if self.over.is_some() {
                return Ok(());
            }
            progress = true;
        }
        // A batch's pass is complete and no cell of a second request
        // follows it yet.
        if self.completed.is_none() && self.awaited() && self.passed() {
            self.completed = Some(Instant::now());
        }
        // The next group's fill starts once the lane has every cell of the
        // one before it, so no thread uses the staging.
        if self.group.is_none() {
            self.group = self.plan()?;
        }
        let planned = unplanned && self.group.is_some();
        // Before this thread prepares a part itself, which moves no count.
        if let Some(from) = sliced
            && missed(
                from,
                self.lane.changes(),
                handed == Some(true),
                took,
                planned,
            )
        {
            self.phases.rest_missed += 1;
        }
        let sending = self.sending();
        // This thread prepares a part of the group being filled alongside
        // any helpers: the link thread polls the completion queues, so all
        // three parts of a group prepare in parallel rather than two helpers
        // serializing the third while this thread rests.
        if let Some(group) = self.group.as_mut().filter(|group| group.fill.claimable())
            && let Some(index) = group.fill.claim()
        {
            let started = Instant::now();
            group.fill.prepare(index);
            group.own |= 1 << index;
            self.phases.prepare_ns += read_profile::elapsed_ns(started);
            self.phases.prepare_calls += 1;
            progress = true;
        }
        if progress {
            self.idle = 0;
            return Ok(());
        }
        // An iteration is idle while cells are on their way, helpers
        // prepare the parts the lane waits for, or the pass's ACK has not
        // arrived. The SENDs and the ACK have deadlines; preparing a part
        // has none, as when this thread prepares it itself. The loop rests
        // until the lane or a helper brings what it waits for
        // (`Lane::pace`): a cell that lands, a request whose cells all
        // completed, room for the next group (`Lane::fits`), or a part a
        // helper prepared. So a batch whose second request may still arrive
        // rests too, and so does a loop whose helpers fill a group while
        // its cells cross, with the wire fed by those cells. With nothing
        // on its way, a group's parts are the only thing to wait for, and
        // the loop polls for them, as at a request's start. The rest is
        // from the count read before this loop's looks (`seen`), not from
        // the poll's: a part a helper published, or a request's last cell
        // that completed, after the look that missed it and before the
        // poll, then ends it at once.
        let filling = self
            .group
            .as_ref()
            .is_some_and(|group| group.gate != Gate::Window && group.fill.helpers);
        if !filling || sending {
            let started = Instant::now();
            if let Some(rest) = self.lane.pace_since(self.seen) {
                let rested = read_profile::elapsed_ns(started);
                let phases = &mut self.phases;
                match rest {
                    Rest::Watched => {
                        phases.rests_watched += 1;
                        phases.rest_watched_ns += rested;
                    }
                    Rest::Woken => {
                        phases.rests_woken += 1;
                        phases.rest_woken_ns += rested;
                    }
                    Rest::Slice => {
                        phases.rests_slice += 1;
                        phases.rest_slice_ns += rested;
                        self.sliced = Some(self.seen);
                    }
                }
            }
        }
        self.idle += 1;
        if self.idle == CHECK_POLLS {
            self.idle = 0;
            let stage = if sending {
                c"read_send_completion"
            } else {
                c"read_uplink"
            };
            self.lane.live().map_err(|error| (error, stage))?;
            let now = self.lane.clock();
            if sending && self.overdue(now) {
                return Err((libc::ETIMEDOUT, stage));
            }
            if !sending && self.inbox.is_none() && self.handed() {
                let since = *self.waiting.get_or_insert(now);
                if now >= since + self.lane.timeout() {
                    return Err((libc::ETIMEDOUT, stage));
                }
            }
        }
        Ok(())
    }

    /// The first request is on its final pass and no cell of a second follows
    /// yet: none is open, or none of its cells is with the lane.
    fn awaited(&self) -> bool {
        self.pass.1 == self.cur.parts()
            && self
                .next
                .as_ref()
                .is_none_or(|next| matches!(next.state, State::Admitted { started: false, .. }))
    }
}

/// Serves `first`, the read request the idle lane took at `taken` and the
/// server's checks admitted, and each same-kind successor (BATCH behind a
/// batch, or stream READ behind a stream read) its client opens in flight,
/// until the client has acknowledged all of them and the lane serves no read
/// (Ok) or the lane ends (Err), with `helpers` libdispatch workers preparing
/// each group's parts besides the calling thread (0: that thread alone).
/// `host` checks each later request and gets each transaction's outcome, the
/// failure that ends the lane included. EINVAL for a request the lane does
/// not have open as a read, and EACCES once read admission was revoked. A
/// request its client cancelled is reported to `host` as failed with
/// ECANCELED, and the lane goes on: Ok once it serves no read.
///
/// A request that lands behind the last ACK of a read with no second
/// request is not taken here once that ACK was acted on: it waits in the
/// lane for its next `poll` or `idle`. One that this took before, while
/// the ACK waited for the pass's SENDs, is handed back to the lane and
/// waits there the same way, unless it is a same-kind successor (BATCH
/// behind a batch, or stream READ behind a stream read), which is served as
/// the second request.
///
/// Of the context this takes the staging, the stop flag and the lane's
/// stripe; the slots are the lane's pool's.
///
/// # Safety
/// See ReadContext: its staging is live and disjoint from its slab, which
/// is the one the lane's pool cuts, and its stop flag is null or live. No
/// other use of the staging overlaps this call.
pub(crate) unsafe fn serve(
    context: *const ReadContext,
    lane: &mut Lane<'_>,
    first: Tx,
    taken: Instant,
    helpers: u32,
    host: &mut dyn Host,
) -> Result<(), c_int> {
    let (id, batch) = (first.id, !first.entries.is_empty());
    let channel = lane.channel();
    // A request its client cancelled before any of it was served ends here,
    // and the lane goes on.
    let cancelled = !lane.open(id) && lane.cancelled(id);
    let stage = if batch {
        c"read_batch_prepare"
    } else {
        c"read_prepare"
    };
    let cells = if cancelled {
        Err(CANCELLED)
    } else if lane.open(id) {
        // SAFETY: the caller's synchronous context contract.
        unsafe { read::staged(context) }
            .and_then(|c| Ok((c, Cells::new(c, first, helpers, channel)?)))
            .map_err(|error| (error, stage))
    } else {
        Err((libc::EINVAL, stage))
    };
    let (context, cells) = match cells {
        Ok(cells) => cells,
        Err(failure) => {
            host.finished(&Finished {
                id,
                batch,
                messages: 0,
                bytes: 0,
                failure: Some(failure),
                phases: &ServerReadPhases::default(),
            });
            return if cancelled { Ok(()) } else { Err(failure.0) };
        }
    };
    let mut pipeline = Pipeline::new(context, lane, host, cells, helpers, taken);
    pipeline.took(id, taken);
    let served = pipeline.serve();
    pipeline.close(served)
}

/// Answers a READ or BATCH the server's checks refused with `status`, an
/// errno: one FINAL that says Refused, then its SEND's completion. The
/// request is closed, and the lane is as it was before the request. Only
/// revoked admission (EACCES) also ends the lane, which is the caller's to
/// do; the client fails its session on any refusal. A request its client
/// cancelled first has the lane's FINAL, with ECANCELED, and none is queued
/// here.
pub(crate) fn refuse(lane: &mut Lane<'_>, id: u64, status: c_int) -> Result<(), Failure> {
    if let Err(error) = lane.last(id, status, true, None) {
        // Its client gave the request up first: the lane sent its FINAL.
        if lane.cancelled(id) {
            return Ok(());
        }
        return Err((error, c"read_refusal_prepare"));
    }
    let deadline = lane.clock() + lane.timeout();
    lane.settle(deadline)
        .map_err(|error| (error, c"read_refusal_completion"))
}

#[cfg(test)]
#[path = "server_read_tests.rs"]
mod tests;
