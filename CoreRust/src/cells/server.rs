//! One server session's end of an RDMA link over fixed-length cells, in two
//! halves that share one state.
//!
//! The link's queue pair carries several channels, and one thread runs it:
//! the lane's (lane.rs), which alone posts on the queue pair and polls its
//! completion queues. A session keeps its own thread, for its TLS requests,
//! its files and its reads' helpers, and reaches the link through its
//! channel:
//!
//! - `End` is the channel as the lane sees it (lane.rs, Channel). The
//!   lane's thread hands it each cell that lands for the session, lets it
//!   queue the session's cells, and tells it when the channel ends. It
//!   never waits.
//! - `Lane` is the front the session's thread uses: the requests its client
//!   has open, the events of the cells that landed, the cells it sends,
//!   and its waits. No call of it posts or polls: a wait here waits for
//!   what the lane's thread brings.
//!
//! `channel` makes the two: the `End`, which the caller attaches to the
//! lane under the session's channel number, and the session's `Seat`,
//! from which its thread makes the front once it has its TLS channel. The
//! lane ends a channel with what ended it, and a channel the lane's owner
//! detaches, or drops with the lane, ends with ENOTCONN once it is
//! dropped. A seat that is dropped leaves its channel to close at the
//! next cell that lands for it.
//!
//! A cell that lands is judged as the lane hands it over (check 4 in
//! link.rs) and becomes an event for the server's operations, handed out in
//! the order the cells landed:
//!
//! - A REQUEST opens a request. Its payload must be intact and a valid
//!   request record, and its ID above every earlier one on the channel. At
//!   most two reads are open at once, and a write is open alone.
//! - An ACK names an open read and the next cell it wants, within the read's
//!   cells. A read closes at its ACK with status 0 for all of its cells, or
//!   when `last` queues its FINAL.
//! - A DATA cell is the next cell of the open write: its sequence, offset
//!   and payload length are what the write's request gives, and cell 0, the
//!   table, is checked. A write closes when `last` queues its FINAL. When
//!   that comes before the write's last DATA cell, the channel drops the
//!   DATA of that write that still arrives, until the next REQUEST.
//! - A CANCEL names a request its client gives up. For an open request the
//!   channel closes it as the cell lands, with no wait for the session: the
//!   request's DATA cells that wait are dropped, its events not yet handed
//!   out are dropped, with the staged cells of a write, one FINAL with
//!   ECANCELED is queued, and the session learns of it from the event. The
//!   request no longer counts among the open ones, so the REQUEST that
//!   follows the CANCEL opens as after any other end. A CANCEL for a request
//!   that is not open, under an ID the channel has seen, crossed with the
//!   request's own end and is ignored. One for an ID above every REQUEST's
//!   is a protocol error.
//!
//! The session's thread may be at work on a request while its CANCEL lands,
//! so a call of the front about a request may find it closed before the
//! session took the event. `Lane::cancelled` tells that from a request the
//! front never had open, and takes the event with it.
//!
//! Any other cell is a protocol error, EPROTO, which ends the channel and
//! no other on its link: every later call of the front that polls fails
//! with it. The channel does not check a request against its session, nor
//! an ACK against what the operation sent: the handle, the authority, the
//! ranges, the window an ACK ends and the count of retries are the
//! operation's.
//!
//! A landed cell's slot is back in the lane's pool when the lane's turn
//! ends, so the link's receives never wait for a session. What must
//! outlive the turn is copied out: a REQUEST's record and an ACK's fields
//! into their events, and the payload of a write's DATA cell into the
//! channel's staging, which is not registered: STAGED slots of a cell's
//! payload, one window of a write, its table and one run more. The slot of
//! a DATA event is a staging slot, its taker's until it gives it back with
//! `free`. A client sends a window only once it has the ACK of the one
//! before, which the write sends after it freed that window's cells, so
//! the open write needs a window's slots and its table's at most. The run
//! more is for the write before it: a write its client cancels is closed
//! as the CANCEL lands, while the session may still hold the run it
//! commits (server_write.rs), and the client may send the next write's
//! first window at once. So a client that keeps the rule never finds the
//! staging full. One that sends a cell past its window ends the channel
//! with EPROTO, and so does one whose REQUESTs and ACKs wait in more than
//! EVENTS events.
//!
//! The session's cells wait in the channel until the lane feeds it: the
//! ACKs and FINALs, which take their slot from the pool then, ahead of
//! the DATA cells, which go to the link as its rounds allow (lane.rs). A
//! read takes the slots of the DATA cells it prepares with `slots`, which
//! the lane's thread takes from the pool for it, all of them or none, and
//! which waits while the pool has too few: the pool serves the channels
//! that wait in the order they found it short. No wait for slots holds a
//! slot it has not queued: a read asks for a group's slots once the lane
//! has every cell of the group before it.
//!
//! The sessions of a link share its pool, and each has a bound of its own
//! in it: PREPARED cells, prepared, queued or in flight. The lane's thread
//! takes slots for a session only while the session's cells that wait or
//! are in flight, and the slots it asks for, stay within that bound, so a
//! session that sends faster than its client takes cells waits for its own
//! SENDs and leaves the rest of the pool to the others.
//!
//! The link's thread closes a channel that expects a cell from its peer
//! and for which none landed for too long, alone, with ETIMEDOUT (lane.rs,
//! `Lane::stalled`), and asks each channel whether it expects one
//! (`busy`). The session then ends as one whose lane ended, and the link's
//! other sessions go on. A session's channel does only while the next cell
//! of one of its requests is its client's to send, whatever the session
//! does: the ACK of a read's pass once the lane has every cell of the
//! pass, and the DATA of a write's window while cells of it are still to
//! land. A session that prepares a read, waits for slots or commits a
//! write expects nothing from its client: how long that may take is the
//! session's own to bound, and no other session's channel ends for it.
//!
//! What the link owes each request, queued and in flight, is counted when
//! the lane feeds the channel, after that turn took its completions and
//! before it posts. So `owed` and `settle` know of a SEND's completion in
//! the turn that took it, and `unsent` and `in_flight` tell a cell that
//! was posted from one that waits one turn late.
//!
//! A front is made for one of two ways to run its lane (`Runner`). In the
//! product another thread turns the lane, and the front wakes that thread
//! when it queues the first cell since the lane last fed the channel or any
//! cell while the channel waits for a pool slot, when it asks for slots,
//! and for a request read from TLS, a doorbell among them. A caller that
//! runs the lane on the front's own thread gives the front its turn, and
//! every poll of the front that finds nothing turns it once: the tests'
//! form, in which one thread is both.
//!
//! A front that waits watches the count of the channel's changes for a
//! moment, then parks on it (`Lane::rest`), for a slice at most. Only the
//! changes a front waits for move the count, and each wakes a front that
//! parked: a cell that lands (a REQUEST, an ACK, a CANCEL, a write's DATA),
//! the channel's end, the slots a front waits for, a request whose last
//! cell on the link completed, the channel's cells on the link falling to
//! the mark a read set (`Lane::fits`), and a part a helper prepared
//! (`Lane::notifier`). A feed that merely counts the cells on their way
//! moves nothing, so a front parks while its cells stream. A change a front
//! does not wait for is seen at its next look, within a slice.
//!
//! The thread that turns the lane may nap between turns, and a cell that
//! lands meanwhile waits for the nap's end. So the channel holds that
//! thread polling while a write's DATA is due (`End::need`). A read's ACK
//! and a batch's or stream READ's successor REQUEST answer a DATA cell of the
//! session's own: the client sends the ACK once the pass's last cell landed,
//! and the successor once the read's successor cell did (`successor`,
//! `read_successor`). Neither lands before that cell has crossed the link
//! and the answer has crossed back, so the channel names the cell
//! (`Need::Answer`), and the thread naps no later than that and polls once
//! the cell's SEND completed. The lane's thread names it as it takes the
//! cell, under the lock, so no nap it plans after can pass the answer.
//!
//! The next REQUEST of a session that listens for one may land at any
//! moment, and the channel says so (`Need::Listen`): beside another target
//! of the link's, such as another folder's stream, the thread naps for
//! pace.rs's LISTENING at most, and with none it polls, so the REQUEST
//! waits that long and the timer's lateness at most. The session wakes the
//! thread as it starts to listen, so a nap begun before, which may be
//! longer, does not hide the REQUEST, and the lane's thread starts the
//! listening itself at the ACK or CANCEL that leaves the session no read it
//! served, so the REQUEST behind it waits no longer.
//!
//! Lock order. The state's mutex is the only lock here. The lane's thread
//! takes it inside `land`, `feed` and `end`, the session's inside the
//! front's calls, and its holder takes at most the pool's free list under
//! it, a leaf. It is never held across the runner's call, a TLS call, a
//! file operation, a payload's copy or checksum, a park, or the wake of a
//! front that parked.
use super::{
    lane::{Channel, Hold, Need, Outbox, Trigger},
    link::Landed,
    pool::Pool,
};
use crate::{
    cell, crc,
    protocol::{self, READ_SUCCESSOR_LEAD_GROUPS, ReadBatchEntry, SUCCESSOR_LEAD_BYTES},
    server_operations::Io,
};
use errno::errno;
use std::{
    cell::Cell,
    collections::VecDeque,
    ffi::{c_int, c_void},
    hint, ptr, slice,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

/// Keep-warm checks TLS once per this many polls that find nothing, on a
/// front that turns its lane itself, and the runner of a lane checks its
/// queue pair's state as often.
pub(crate) const KEEP_WARM_CONTROL_POLLS: u32 = 16;
/// A wait checks TLS and its deadline once per this many steps that find
/// nothing.
pub(crate) const CHECK_POLLS: u32 = 1024;
/// A sleeping front wakes on TLS, and looks for an event once per slice in
/// case a client missed its doorbell. The slice matches a channel wait's
/// stop poll (channel.rs, STOP_POLL_MILLISECONDS). The runner of a sleeping
/// lane turns it once per slice.
pub(crate) const SLEEP_MILLISECONDS: c_int = 250;
/// How long a front's rest watches for the lane's thread before it parks:
/// a cell that follows another within it is taken without a wake.
const SPIN: Duration = Duration::from_micros(50);
/// The longest park of a front, so a loop around it still looks at what
/// moves no count, and a change it missed costs at most this.
const SLICE: Duration = Duration::from_micros(250);
/// How long an idle front whose lane another thread turns watches for its
/// next REQUEST before it parks: a client's next small read follows the
/// previous one's end by about 50-150 us, its FSKit round trip, and is
/// taken without a wake.
const IDLE_SPIN: Duration = Duration::from_micros(250);
/// How often such a front reads TLS while it watches. TLS carries more
/// than doorbells: a primary session's client sends its metadata requests
/// there, a create, a rename or a setattr, which also follow the previous
/// request by about 100-200 us.
const KEEP_WARM_CONTROL: Duration = Duration::from_micros(5);
/// How long such a front parks at a time once it watched for IDLE_SPIN,
/// between its reads of TLS: a metadata request that comes then is read
/// within about this, where a 250 us park could leave it 300 us late. A
/// loop of these parks costs about 3% of a core (Mac Studio), and of
/// 250 us parks about 1.5%.
const KEEP_WARM_PARK: Duration = Duration::from_micros(50);
/// The pauses of a poll that found nothing on such a front, so a loop
/// around it does not load the state as fast as it can.
const PAUSES: u32 = 8;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
/// The cells of one prepared group of a read: the payloads of
/// TLShareDepth messages, 3 MiB.
const GROUP: usize = (protocol::TLShareDepth * protocol::TLSharePayloadBytes
    / protocol::TLShareCellPayloadBytes) as usize;
/// The read requests a client may have open at once.
const READS: usize = 2;
/// The cells one session holds in its link's pool at most, prepared,
/// queued or in flight: three prepared groups of its reads (9 MiB), giving
/// a read a full 6 MiB wire cushion when waiting on its bound.
pub(crate) const PREPARED: usize = 3 * GROUP;
/// The prepared-cell slots of a link's server slab: eight prepared groups
/// across the link's sessions. With the receives, the SEND depth and the
/// control cells they make the slab's 524 slots, and with the mounted
/// folders' 76, the link's 600 (links.rs, `SLOTS`). Up to three sessions
/// can hold their full bound at once in the shared pool; beyond that,
/// sessions wait in order for slots to return.
const PREPARED_SLOTS: usize = 8 * GROUP;
/// The slots a link's slab keeps for REQUEST, ACK and FINAL cells.
const CONTROL: usize = 32;
/// The slots a link's slab has for the sessions it serves: the receives, a
/// SEND depth in flight, the control cells, and the prepared cells its
/// sessions share. A link's slab has these and those of the folders mounted
/// through it (links.rs, `SLOTS`). They are one pool, so the parts are a
/// size and not a partition.
pub(crate) const SLOTS: usize = RECEIVES + SENDS + CONTROL + PREPARED_SLOTS;
const _: () = assert!(PREPARED == 144 && SLOTS == 524 && SLOTS <= u16::MAX as usize);
/// The DATA cells of one pass of a READ (24 MiB, 384 cells).
const READ_WINDOW: u64 = (protocol::TLRangeWindowMessages * protocol::TLRangePayloadBytes
    / protocol::TLShareCellPayloadBytes) as u64;
/// The DATA cells of one window of a write's data between two ACKs (12 MiB,
/// 192 cells).
const WRITE_WINDOW: u64 = (protocol::TLShareWindowMessages * protocol::TLSharePayloadBytes
    / protocol::TLShareCellPayloadBytes) as u64;
/// The data cells of one run of a write, which its session holds while it
/// commits them: one TLSharePayloadBytes of the write's data
/// (server_write.rs).
const RUN: usize = (protocol::TLSharePayloadBytes / protocol::TLShareCellPayloadBytes) as usize;
/// The slots of a channel's staging: the DATA cells of one window of a
/// write, the table that travels with the first, and one run. The run is
/// what the session may still hold of a write its client cancelled, while
/// the whole first window of the next write lands.
pub(crate) const STAGED: usize = WRITE_WINDOW as usize + 1 + RUN;
const _: () = assert!(
    READ_WINDOW == 384
        && WRITE_WINDOW == 192
        && RUN == 16
        && STAGED == 209
        && STAGED <= u16::MAX as usize
);
/// The REQUEST and ACK events that may wait at once. A client has two
/// reads open at most and sends one ACK for each pass it received, so its
/// events that wait are a few.
pub(crate) const EVENTS: usize = 16;

/// One cell that landed, for the server's operations. A REQUEST's record is
/// larger than the other events, and an event lives in the channel's queue
/// for one step; boxing the record would allocate once per request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[allow(clippy::large_enum_variant)]
pub(crate) enum Event {
    /// A valid request record under a new ID, which is open from here. The
    /// channel has not checked it against the session.
    Request { id: u64, request: cell::Request },
    /// The client's ACK for read `id`, which was open when it landed: the
    /// next cell it wants, and 0 or EBADMSG. `Lane::open` says whether it
    /// closed the read.
    Ack { id: u64, next: u64, status: u32 },
    /// DATA cell `sequence` of the open write `id`, where the write's
    /// request puts it. The payload's `payload` bytes are in staging slot
    /// `slot` (`Lane::staged`), which is the taker's from here: it gives
    /// the slot back with `Lane::free`. `intact` is whether the payload
    /// passed its check (check 5 in link.rs): the write answers a cell that
    /// did not with a retry ACK.
    Data {
        id: u64,
        sequence: u64,
        offset: u64,
        slot: u16,
        payload: u32,
        intact: bool,
    },
    /// The client's CANCEL of request `id`, which was open when it landed.
    /// The channel closed the request and queued its FINAL, with
    /// ECANCELED: the session stops its work on the request and queues no
    /// cell of it. An operation that found the request closed first took
    /// this event with `Lane::cancelled`.
    Cancel { id: u64 },
}
/// When a REQUEST landed, and whether the session's front was parked
/// then (`Lane::landed`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Landing {
    pub(crate) at: Instant,
    pub(crate) parked: bool,
}
/// How a front's rest ended (`Lane::pace`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Rest {
    /// The count moved while the front watched, or before it parked.
    Watched,
    /// The front parked, and a change it waits for, or a spurious wake,
    /// ended the park.
    Woken,
    /// The front parked its whole slice.
    Slice,
}
/// What woke an idle lane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[allow(clippy::large_enum_variant)]
pub(crate) enum Idle {
    Event(Event),
    /// TLS has a request (metadata or a doorbell) to read.
    Control,
    Stopped,
    Closed,
}

/// What runs the lane a front's channel is on.
pub(crate) enum Runner<'a> {
    /// Another thread turns the lane. The call wakes it, so that it turns
    /// now and keeps turning for its keep-warm interval. Any thread may
    /// make it, and it never waits.
    Thread(Box<dyn Fn() + 'a>),
    /// The front's own thread turns the lane: the call is one turn, with
    /// the runner's checks of the queue pair. Only tests make a front of
    /// this form.
    #[cfg(test)]
    Inline(Box<dyn FnMut() + 'a>),
}

/// An open read: its ID, the DATA cells it takes, and where its current
/// pass stands. A pass is the cells the client acknowledges together: from
/// cell 0, or from the cell its latest ACK named, a window of cells or as
/// many as the read has left. A batch is at most a window, so one pass.
struct Read {
    id: u64,
    cells: u64,
    /// The first cell of the pass.
    from: u64,
    /// The cell after the last one of the pass the session queued.
    queued: u64,
    /// A batch's or stream READ's successor cell (`successor`,
    /// `read_successor`); None for a single-group READ, which stages no
    /// successor.
    successor: Option<u64>,
    /// Where the lane took the pass's last cell, and the successor cell, in
    /// the order it took the channel's DATA cells (`End::handed`): None
    /// until it took them, and again once an ACK asks for them anew.
    last_handed: Option<u64>,
    successor_handed: Option<u64>,
}
impl Read {
    /// The session queued every cell of the pass: the next cell of the
    /// read is its client's ACK.
    fn passed(&self) -> bool {
        self.queued >= (self.from + READ_WINDOW).min(self.cells)
    }
    /// The pass's last cell, whose landing makes the client's ACK due.
    fn last(&self) -> u64 {
        (self.from + READ_WINDOW).min(self.cells).saturating_sub(1)
    }
}
/// The successor cell of a batch of `entries`: the client offers to open
/// the next batch behind this one once the batch's first entry is ready
/// and at most SUCCESSOR_LEAD_BYTES of it are not (port_batch.rs), and an
/// entry is ready only once its last cell landed. So no successor REQUEST
/// comes before the last cell of the fewest entries, one at least, after
/// which at most that many bytes are left has landed.
fn successor(entries: &[ReadBatchEntry]) -> u64 {
    let mut left: u64 = entries.iter().map(|entry| u64::from(entry.length)).sum();
    let mut end = 0;
    for entry in entries {
        end += cell::cells(u64::from(entry.length));
        left -= u64::from(entry.length);
        if left <= SUCCESSOR_LEAD_BYTES as u64 {
            break;
        }
    }
    end.saturating_sub(1)
}
/// The successor cell of a stream READ of `cells` cells: `port_read` stages
/// the next contiguous READ once at least one group (bank) has landed and at
/// most `READ_SUCCESSOR_LEAD_GROUPS` (4) groups remain
/// (`first < cells && cells - first <= READ_SUCCESSOR_LEAD_GROUPS * GROUP`),
/// so no successor REQUEST comes before that group's last cell has landed.
/// None for a READ of at most one group, which stages no successor.
fn read_successor(cells: u64) -> Option<u64> {
    let group = GROUP as u64;
    if cells <= group {
        return None;
    }
    let lead = READ_SUCCESSOR_LEAD_GROUPS as u64 * group;
    let first = cells.saturating_sub(lead).div_ceil(group).max(1) * group;
    Some(first - 1)
}
/// The open write: its ID, the ranges of its table, its data bytes, the
/// sequence its next DATA cell carries, and the cell its client sends up
/// to before it waits for an ACK.
struct Write {
    id: u64,
    count: usize,
    length: u64,
    next: u64,
    /// The cell after the last one of the window the client may send: the
    /// table and a window of data from the REQUEST, and a window more from
    /// each ACK with status 0.
    limit: u64,
}
impl Write {
    /// The write's DATA cells: the table, then the data.
    fn cells(&self) -> u64 {
        1 + cell::cells(self.length)
    }
}
/// The requests the client has open, and the events not yet handed out.
struct Requests {
    /// The events of the cells that landed, oldest first.
    inbox: VecDeque<Event>,
    /// How many of them are a REQUEST's or an ACK's.
    control: usize,
    /// The highest request ID a REQUEST has carried.
    last: u64,
    /// The open reads, in the order they opened.
    reads: Vec<Read>,
    write: Option<Write>,
    /// A write that closed before its last DATA cell: its DATA is dropped
    /// until the next REQUEST.
    ended: Option<u64>,
    /// When the REQUEST of each open request landed, until the session
    /// takes it (`Lane::landed`) or the request closes.
    landings: Vec<(u64, Landing)>,
}
impl Requests {
    /// Whether request `id` is open.
    fn open(&self, id: u64) -> bool {
        self.reads.iter().any(|read| read.id == id) || self.writes(id)
    }
    /// Whether `id` is the open write.
    fn writes(&self, id: u64) -> bool {
        self.write.as_ref().is_some_and(|write| write.id == id)
    }
    /// Queues the event of a REQUEST or an ACK: EPROTO with EVENTS of them
    /// waiting.
    fn queue(&mut self, event: Event) -> Result<(), c_int> {
        if self.control >= EVENTS {
            return Err(libc::EPROTO);
        }
        self.control += 1;
        self.inbox.push_back(event);
        Ok(())
    }
    /// The oldest event not handed out.
    fn take(&mut self) -> Option<Event> {
        let event = self.inbox.pop_front()?;
        if !matches!(event, Event::Data { .. }) {
            self.control -= 1;
        }
        Some(event)
    }
    /// A REQUEST, whose record was intact and valid: one under a new ID
    /// opens a read beside at most one other, or a write alone. Its landing
    /// is stamped now, with whether the front was parked (`parked`).
    fn opened(&mut self, id: u64, request: cell::Request, parked: bool) -> Result<Event, c_int> {
        if id <= self.last || self.write.is_some() {
            return Err(libc::EPROTO);
        }
        if request.operation == protocol::TLShareCellOperationWrite {
            if !self.reads.is_empty() {
                return Err(libc::EPROTO);
            }
            let mut write = Write {
                id,
                count: request.count as usize,
                length: request.length,
                next: 0,
                limit: 0,
            };
            write.limit = write.cells().min(1 + WRITE_WINDOW);
            self.write = Some(write);
        } else {
            if self.reads.len() == READS {
                return Err(libc::EPROTO);
            }
            let batch = request.operation == protocol::TLShareCellOperationBatch;
            let cells = if batch {
                request
                    .entries()
                    .iter()
                    .map(|entry| cell::cells(u64::from(entry.length)))
                    .sum()
            } else {
                cell::cells(request.length)
            };
            let successor = if batch {
                Some(successor(request.entries()))
            } else {
                read_successor(cells)
            };
            self.reads.push(Read {
                id,
                cells,
                from: 0,
                queued: 0,
                successor,
                last_handed: None,
                successor_handed: None,
            });
        }
        self.last = id;
        self.ended = None;
        let at = Instant::now();
        self.landings.push((id, Landing { at, parked }));
        Ok(Event::Request { id, request })
    }
    /// Forgets the landing of request `id`, which closed.
    fn forget(&mut self, id: u64) {
        self.landings.retain(|&(of, _)| of != id);
    }
    /// An ACK: an open read's, for a cell the read has. The one with status
    /// 0 for all of the read's cells closes it.
    fn acknowledged(&mut self, id: u64, header: &cell::Header) -> Result<Event, c_int> {
        let at = self
            .reads
            .iter()
            .position(|read| read.id == id)
            .ok_or(libc::EPROTO)?;
        let (next, cells) = (header.sequence, self.reads[at].cells);
        // A retry names a cell to send again.
        if next > cells || (next == cells && header.status != 0) {
            return Err(libc::EPROTO);
        }
        if next == cells {
            self.reads.remove(at);
            self.forget(id);
        } else {
            // The next pass starts at the cell the ACK names, and the
            // session has queued none of it: the lane takes its last cell
            // anew, and the successor cell when the pass sends it again.
            let read = &mut self.reads[at];
            (read.from, read.queued) = (next, next);
            read.last_handed = None;
            if read.successor.is_some_and(|cell| cell >= next) {
                read.successor_handed = None;
            }
        }
        Ok(Event::Ack {
            id,
            next,
            status: header.status,
        })
    }
    /// The lane took DATA cell `sequence` of read `id` as the `handed`th
    /// of the channel's: the pass's last cell, or the successor cell, is
    /// one an answer of the client's waits for from here.
    fn handed(&mut self, id: u64, sequence: u64, handed: u64) {
        let Some(read) = self.reads.iter_mut().find(|read| read.id == id) else {
            return;
        };
        if sequence == read.last() {
            read.last_handed.get_or_insert(handed);
        }
        if read.successor == Some(sequence) {
            read.successor_handed.get_or_insert(handed);
        }
    }
    /// A DATA cell: true for the open write's next one, which the write
    /// then counts, and false for one of a write that closed early, which
    /// is dropped.
    fn data(&mut self, header: &cell::Header) -> Result<bool, c_int> {
        let id = header.request;
        let Some(write) = self.write.as_mut().filter(|write| write.id == id) else {
            return if self.ended == Some(id) {
                Ok(false)
            } else {
                Err(libc::EPROTO)
            };
        };
        // The next cell, within the window the client may send, where the
        // request puts it, and a table that is always checked.
        if header.sequence != write.next
            || header.sequence >= write.limit
            || cell::write_cell(write.count, write.length, header.sequence)
                != Some((header.offset, header.payload))
            || (header.sequence == 0 && header.flags & CHECKED == 0)
        {
            return Err(libc::EPROTO);
        }
        write.next += 1;
        Ok(true)
    }
    /// A CANCEL of request `id`: true for an open request, which the
    /// caller closes, and false for one that is not open under an ID a
    /// REQUEST has carried, whose own end the CANCEL crossed. EPROTO for an
    /// ID no REQUEST has carried yet.
    fn cancelled(&self, id: u64) -> Result<bool, c_int> {
        if self.open(id) {
            Ok(true)
        } else if id <= self.last {
            Ok(false)
        } else {
            Err(libc::EPROTO)
        }
    }
    /// Closes request `id` as its FINAL is queued, and drops its events
    /// that were not handed out: the staging slots of a write's DATA are
    /// free again.
    fn close(&mut self, staging: &mut Staging, id: u64) {
        self.reads.retain(|read| read.id != id);
        self.forget(id);
        if let Some(write) = self.write.take_if(|write| write.id == id)
            && write.next < write.cells()
        {
            self.ended = Some(id);
        }
        let mut control = self.control;
        self.inbox.retain(|event| match *event {
            Event::Data { id: of, slot, .. } if of == id => {
                staging.free.push(slot);
                false
            }
            Event::Ack { id: of, .. } if of == id => {
                control -= 1;
                false
            }
            _ => true,
        });
        self.control = control;
    }
}

/// A channel's staging: STAGED slots of a cell's payload in memory of its
/// own, made when the first DATA cell of a write lands, and the slots no
/// event and no taker holds.
struct Staging {
    base: *mut u8,
    free: Vec<u16>,
}
// SAFETY: the staging owns its memory, which is plain bytes. Each slot has
// one holder at a time, and the state's lock orders every change of it.
unsafe impl Send for Staging {}
impl Staging {
    /// Takes a free slot: None when every slot is held.
    fn take(&mut self) -> Option<u16> {
        if self.base.is_null() {
            // Zeroed, so the pages no cell uses are never touched.
            let bytes = vec![0_u8; STAGED * PAYLOAD].into_boxed_slice();
            self.base = Box::into_raw(bytes).cast();
            self.free = (0..STAGED as u16).rev().collect();
        }
        self.free.pop()
    }
    /// Where `slot` starts.
    fn at(&self, slot: u16) -> *mut u8 {
        assert!(!self.base.is_null() && (slot as usize) < STAGED);
        // SAFETY: take() made STAGED slots of PAYLOAD bytes at the base.
        unsafe { self.base.add(slot as usize * PAYLOAD) }
    }
}
impl Drop for Staging {
    fn drop(&mut self) {
        if !self.base.is_null() {
            let bytes = ptr::slice_from_raw_parts_mut(self.base, STAGED * PAYLOAD);
            // SAFETY: the boxed slice take() made, which nothing else owns:
            // both halves of the channel are gone.
            drop(unsafe { Box::from_raw(bytes) });
        }
    }
}

/// An ACK or a FINAL that waits for the lane to feed the channel: its
/// header, a FINAL's response, and whether the request's DATA cells that
/// wait on the link are dropped before it is queued, as a read's are.
struct Control {
    header: cell::Header,
    payload: [u8; RESPONSE],
    drops: bool,
}
/// What the link owes one request, as the lane's last feed found it: its
/// cells queued or in flight, and those of them not posted.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Owed {
    id: u64,
    cells: usize,
    unsent: usize,
}

/// What the two halves of a channel share.
struct State {
    requests: Requests,
    staging: Staging,
    /// The session's cells the lane has not taken: ACKs and FINALs, and
    /// DATA cells with their slots, oldest first.
    control: VecDeque<Control>,
    data: VecDeque<(u16, cell::Header)>,
    /// What the link owes each request it holds a cell of.
    ledger: Vec<Owed>,
    /// The pool slots the front waits for, and those the lane took for it:
    /// all of them or none.
    want: usize,
    granted: Vec<u16>,
    /// Zero, or what ended the channel: EPROTO for a cell no open request
    /// expects, or what retired the link.
    ended: c_int,
    /// The front is gone: the next cell that lands closes the channel.
    left: bool,
    /// The mark a read set (`Lane::fits`): the lane's feed signals the
    /// front once the channel's cells that wait or are in flight are this
    /// many or fewer, and forgets the mark.
    low: Option<usize>,
}
impl State {
    /// What the link owes the request of `entry` once the lane has fed the
    /// channel: a FINAL that waits drops the read's DATA that waits there.
    fn link(&self, entry: &Owed) -> (usize, usize) {
        let dropped = |control: &Control| control.drops && control.header.request == entry.id;
        if self.control.iter().any(dropped) {
            (entry.cells - entry.unsent, 0)
        } else {
            (entry.cells, entry.unsent)
        }
    }
    /// The channel's cells the lane has not taken.
    fn waiting(&self) -> usize {
        self.control.len() + self.data.len()
    }
    /// Every cell of the channel that is not posted, or posted and not
    /// completed, and those of them not posted.
    fn owed(&self) -> (usize, usize) {
        let link = self.ledger.iter().map(|entry| self.link(entry));
        let (cells, unsent) = link.fold((0, 0), |sum, owed| (sum.0 + owed.0, sum.1 + owed.1));
        (self.waiting() + cells, self.waiting() + unsent)
    }
    /// How many SEND completions are needed before `low` is reached: 0 when
    /// no mark is set, the channel ended or left, or the mark is already met.
    fn refill(&self) -> u32 {
        if self.left || self.ended != 0 {
            return 0;
        }
        let Some(low) = self.low else {
            return 0;
        };
        let need = self.owed().0.saturating_sub(low);
        u32::try_from(need).unwrap_or(u32::MAX)
    }
    /// Whether the next cell of one of the channel's requests is its
    /// client's to send (`End::busy`).
    fn expects(&self) -> bool {
        if self.left {
            return false;
        }
        // A read's ACK, once the lane has every cell of the read's pass.
        let read = |read: &Read| {
            read.passed()
                && self
                    .data
                    .iter()
                    .all(|(_, queued)| queued.request != read.id)
        };
        self.requests.reads.iter().any(read) || self.writes()
    }
    /// Whether the open write's DATA is due: cells of its window are still
    /// to land, and the lane has the ACK that asked for them.
    fn writes(&self) -> bool {
        let write = |write: &Write| {
            write.next < write.limit
                && (self.control.iter()).all(|control| control.header.request != write.id)
        };
        !self.left && self.requests.write.as_ref().is_some_and(write)
    }
    /// The cell of the session's own that the client's next answer waits
    /// for (`End::need`), of those the lane took: each open read's pass's
    /// last cell, whose landing makes the read's ACK due, and the successor
    /// cell of the read the client opened last, whose landing lets the
    /// client open the next batch. A read the client opened first has the
    /// one behind it as its successor already. Of these, the one the lane
    /// took first, which the link posts first, crosses first and completes
    /// first: once its SEND completed the answer may come, and while it is
    /// in flight no other's answer can come before its own. None for a
    /// channel that ended or whose session left.
    fn answer(&self) -> Option<Trigger> {
        if self.left || self.ended != 0 {
            return None;
        }
        let reads = &self.requests.reads;
        let passes = reads
            .iter()
            .filter_map(|read| Some((read.last_handed?, read.id, read.last())));
        let successor = reads
            .last()
            .and_then(|read| Some((read.successor_handed?, read.id, read.successor?)));
        let (_, request, sequence) = passes.chain(successor).min_by_key(|&(handed, ..)| handed)?;
        Some(Trigger { request, sequence })
    }
    /// Closes the open request `id` for its client's CANCEL. Its DATA cells
    /// the lane has not taken go back to the pool, and an ACK of it that
    /// waits is dropped. Its events not yet handed out are dropped, and the
    /// staging slots of a write's DATA are free again. One FINAL with
    /// ECANCELED is queued, ahead of which the lane drops the request's
    /// DATA cells that wait on the link, and the session gets the event.
    /// EPROTO with EVENTS events waiting.
    fn cancel(&mut self, pool: &Pool, id: u64) -> Result<(), c_int> {
        self.data.retain(|&(slot, queued)| {
            if queued.request != id {
                return true;
            }
            pool.give(&[slot]);
            false
        });
        self.control.retain(|control| control.header.request != id);
        self.requests.close(&mut self.staging, id);
        self.requests.queue(Event::Cancel { id })?;
        // The lane writes the channel's number into the header.
        let header = cell::Header {
            kind: protocol::TLShareCellKindFinal,
            request: id,
            status: libc::ECANCELED as u32,
            ..cell::Header::default()
        };
        self.control.push_back(Control {
            header,
            payload: [0; RESPONSE],
            drops: true,
        });
        Ok(())
    }
    /// Gives back every pool slot the channel holds for the session: those
    /// of its DATA cells the lane has not taken, and those the lane took
    /// for it. No ACK or FINAL waits after this.
    fn release(&mut self, pool: &Pool) {
        for (slot, _) in self.data.drain(..) {
            pool.give(&[slot]);
        }
        pool.give(&self.granted);
        self.granted.clear();
        self.control.clear();
        self.want = 0;
    }
}
struct Shared {
    state: Mutex<State>,
    /// Counts the changes a front waits for: those the lane's thread made,
    /// under the lock, and the parts helpers prepared. A front that saw the
    /// state at one count knows without the lock whether anything it waits
    /// for changed since, an event among them, and parks on the count
    /// (`Lane::park`).
    version: AtomicU32,
    /// The front parks on `version`, or is about to: a change wakes it.
    parked: AtomicBool,
    /// The session queued a cell, or waits for slots: the lane's feed has
    /// something to do. The cell that sets it wakes the lane's thread, and
    /// one queued while it is set needs no wake: the feed that wake brings
    /// takes it too. A feed leaves it set only while SENDs of the link are
    /// in flight, which keep the lane's thread polling, or while the
    /// channel is `starved`.
    work: AtomicBool,
    /// The lane's last feed found no pool slot for an ACK or FINAL, or for
    /// the slots the front waits for. The link may then sleep with nothing
    /// in flight, so every cell the session queues wakes it until a feed
    /// finds the slots.
    starved: AtomicBool,
    /// The session listens for its client's next REQUEST: from its front's
    /// `idle`, and from the ACK or CANCEL that left it no read it served,
    /// which the lane's thread sees land, until a REQUEST lands.
    listening: AtomicBool,
    /// `State::writes` as last published: by the lane's thread whenever a
    /// cell lands and whenever it feeds the channel, and as false by a
    /// channel that ended and a seat that left. The session's own calls
    /// only ever turn it false, which shows at the lane's next feed: until
    /// then the lane's thread polls a little longer than it must.
    expects: AtomicBool,
    /// `State::answer` as last published, at the same times: whether there
    /// is one, and its request and cell. Only the lane's thread writes the
    /// two words, before it sets `answers`, and only it reads them. It
    /// publishes in the feed that hands a cell to the link, before the post
    /// and before it plans its wait, so no nap it plans passes the answer
    /// to a cell it posted. A channel that ended and a seat that left set
    /// `answers` false.
    answers: AtomicBool,
    answer_request: AtomicU64,
    answer_sequence: AtomicU64,
    /// SEND completions needed before `State::low` is met (0 when no mark is
    /// active): lets `Lane::pace` cap naps to the refill horizon instead of
    /// sleeping through the whole SEND depth.
    refill: AtomicU32,
    pool: Arc<Pool>,
}
impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// What the channel needs of the lane's thread (`End::need`): Poll
    /// while a write's DATA is due, or while the channel waits for a pool
    /// slot, with every flag that holds it, so the link's profile can tell
    /// the causes apart. Listen while the session listens for its next
    /// REQUEST and nothing else holds the thread. Otherwise the cell the
    /// client's next answer waits for, if any.
    fn need(&self) -> Need {
        let flags = [
            (&self.expects, Hold::EXPECTS),
            (&self.starved, Hold::STARVED),
        ];
        let mut hold = Hold::NONE;
        for (flag, cause) in flags {
            if flag.load(Ordering::Acquire) {
                hold |= cause;
            }
        }
        let answers = self.answers.load(Ordering::Acquire);
        if self.listening.load(Ordering::Acquire) {
            // A channel names one need. Beside a hold of its own the
            // listener adds its cause, and beside an answer it watches it
            // holds the thread polling, which serves both. A session
            // listens only once no read it served is left, so it watches
            // no answer then.
            return if hold.is_empty() && !answers {
                Need::Listen
            } else {
                Need::Poll(hold | Hold::LISTEN)
            };
        }
        if !hold.is_empty() {
            return Need::Poll(hold);
        }
        if answers {
            return Need::Answer(Trigger {
                request: self.answer_request.load(Ordering::Relaxed),
                sequence: self.answer_sequence.load(Ordering::Relaxed),
            });
        }
        Need::Idle
    }
    /// Publishes whether a write's DATA is due, and the cell the client's
    /// next answer waits for, as `state`, which the caller holds locked,
    /// says. Only the lane's thread publishes.
    fn publish(&self, state: &State) {
        self.expects.store(state.writes(), Ordering::Release);
        self.refill.store(state.refill(), Ordering::Release);
        match state.answer() {
            Some(cell) => {
                self.answer_request.store(cell.request, Ordering::Relaxed);
                self.answer_sequence.store(cell.sequence, Ordering::Relaxed);
                self.answers.store(true, Ordering::Release);
            }
            None => self.answers.store(false, Ordering::Release),
        }
    }
    /// The lane's thread changed the state a front waits for, which
    /// `state` holds locked: counts the change under the lock, lets the
    /// lock go, and then wakes the front if it parked.
    fn signal(&self, state: MutexGuard<'_, State>) {
        let parked = self.change();
        drop(state);
        if parked {
            unpark(&self.version);
        }
    }
    /// A helper prepared a part: counts the change, with no lock, and wakes
    /// the front if it parked. Any thread may call it.
    fn nudge(&self) {
        if self.change() {
            unpark(&self.version);
        }
    }
    /// Counts a change: whether the front parks. The front sets `parked`
    /// and then reads the count; this adds to the count and then reads
    /// `parked`. In either order one of the two sees the other: the front
    /// does not park, or it is woken. A wake that comes before the front's
    /// park finds the count moved, and the park returns at once.
    fn change(&self) -> bool {
        self.version.fetch_add(1, Ordering::SeqCst);
        self.parked.load(Ordering::SeqCst)
    }
}
/// Waits while `word` reads `seen`, for `slice` at most: whether the slice
/// passed. A wait may end early with the word unchanged; its caller looks
/// again. The word is this process's.
fn park(word: &AtomicU32, seen: u32, slice: Duration) -> bool {
    let nanoseconds = u64::try_from(slice.as_nanos()).unwrap_or(u64::MAX);
    // SAFETY: a live, aligned 32-bit word, which the kernel only reads.
    let woken = unsafe {
        libc::os_sync_wait_on_address_with_timeout(
            word.as_ptr().cast(),
            u64::from(seen),
            size_of::<u32>(),
            libc::OS_SYNC_WAIT_ON_ADDRESS_NONE,
            libc::OS_CLOCK_MACH_ABSOLUTE_TIME,
            nanoseconds,
        )
    };
    woken < 0 && errno().0 == libc::ETIMEDOUT
}
/// Wakes the thread that parks on `word`, if one does.
fn unpark(word: &AtomicU32) {
    // SAFETY: the address of a live word, which names the waiter and is
    // not read.
    unsafe {
        libc::os_sync_wake_by_address_any(
            word.as_ptr().cast(),
            size_of::<u32>(),
            libc::OS_SYNC_WAKE_BY_ADDRESS_NONE,
        )
    };
}
/// What a front did while it waited, for a test that keeps a log of its
/// thread's front (`STEPS`): each watch and each park, with how long it
/// could last and how it ended, and each look at TLS.
#[cfg(test)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Step {
    /// A watch for `spin` at most, and whether the count moved.
    Watch(Duration, bool),
    /// A park for `slice` at most, and how the rest ended.
    Park(Duration, Rest),
    /// A look at TLS.
    Readable,
}
#[cfg(test)]
thread_local! {
    /// The log a test keeps of this thread's front, if it keeps one. A test
    /// on another thread may hold the same log.
    pub(crate) static STEPS: std::cell::RefCell<Option<Arc<Mutex<Vec<Step>>>>> =
        const { std::cell::RefCell::new(None) };
}
/// Adds `step` to the log of this thread's front, if a test keeps one.
#[cfg(test)]
fn record(step: Step) {
    STEPS.with_borrow(|steps| {
        if let Some(steps) = steps {
            let mut steps = steps.lock().unwrap_or_else(PoisonError::into_inner);
            steps.push(step);
        }
    });
}

/// The channel's half that the lane's thread calls.
pub(crate) struct End {
    shared: Arc<Shared>,
    /// The requests the link holds a cell of, as far as this half knows.
    tracked: Vec<u64>,
    /// The channel's DATA cells the lane took so far: the place of each in
    /// the order the link posts them (`State::answer`).
    handed: u64,
}
/// Notes that the link holds a cell of request `id`.
fn track(tracked: &mut Vec<u64>, id: u64) {
    if !tracked.contains(&id) {
        tracked.push(id);
    }
}
impl Channel for End {
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        let Landed { slot, header } = cell;
        // SAFETY: the cell landed whole in this slot of the pool's live
        // slab, which is the channel's until this returns, and the link
        // held its payload's length to a cell's.
        let payload =
            unsafe { slice::from_raw_parts(pool.at(slot).add(HEADER), header.payload as usize) };
        let shared = &*self.shared;
        let id = header.request;
        // A session that left takes no more cells.
        let left = |state: &State| {
            if state.left {
                Err(libc::ENOTCONN)
            } else {
                Ok(())
            }
        };
        match header.kind {
            protocol::TLShareCellKindData => {
                let (place, at) = {
                    let mut state = shared.lock();
                    left(&state)?;
                    if !state.requests.data(&header)? {
                        return Ok(());
                    }
                    // The window's last cell expects no more.
                    shared.publish(&state);
                    // The cell is within its write's window, so the
                    // staging has a slot for it: the session holds a run
                    // of an earlier write at most.
                    let place = state.staging.take().ok_or(libc::EPROTO)?;
                    (place, state.staging.at(place))
                };
                // SAFETY: a staging slot of a full payload, which the lock
                // gave this cell alone and no event names yet; the slab is
                // not the staging.
                unsafe { ptr::copy_nonoverlapping(payload.as_ptr(), at, payload.len()) };
                let intact = header.intact(payload, crc::checksum);
                let mut state = shared.lock();
                // The session may have closed the write, or taken it back
                // to an earlier cell, while the payload was copied.
                let awaited = state
                    .requests
                    .write
                    .as_ref()
                    .is_some_and(|write| write.id == id && write.next == header.sequence + 1);
                if !awaited {
                    state.staging.free.push(place);
                    return Ok(());
                }
                state.requests.inbox.push_back(Event::Data {
                    id,
                    sequence: header.sequence,
                    offset: header.offset,
                    slot: place,
                    payload: header.payload,
                    intact,
                });
                shared.signal(state);
            }
            protocol::TLShareCellKindRequest => {
                // A REQUEST is sent once: a damaged record has no retry.
                let request = Some(payload)
                    .filter(|payload| header.intact(payload, crc::checksum))
                    .and_then(cell::request)
                    .ok_or(libc::EPROTO)?;
                let mut state = shared.lock();
                left(&state)?;
                let parked = shared.parked.load(Ordering::Relaxed);
                let event = state.requests.opened(id, request, parked)?;
                state.requests.queue(event)?;
                // The REQUEST the session listened for came: the session
                // takes it from here.
                shared.listening.store(false, Ordering::Release);
                // A write's first window follows its REQUEST.
                shared.publish(&state);
                shared.signal(state);
            }
            protocol::TLShareCellKindAck => {
                let mut state = shared.lock();
                left(&state)?;
                let event = state.requests.acknowledged(id, &header)?;
                state.requests.queue(event)?;
                // The last ACK of the last read: the client may send its
                // next REQUEST at once, before the session goes back to
                // listen.
                if state.requests.reads.is_empty() {
                    shared.listening.store(true, Ordering::Release);
                }
                shared.publish(&state);
                shared.signal(state);
            }
            protocol::TLShareCellKindCancel => {
                let mut state = shared.lock();
                left(&state)?;
                // One that crossed the request's own end changes nothing.
                if !state.requests.cancelled(id)? {
                    return Ok(());
                }
                // A read the session took up, whose landing it took: it
                // ends now, and the session goes back to listen.
                let requests = &state.requests;
                let served = requests.reads.iter().any(|read| read.id == id)
                    && requests.landings.iter().all(|&(of, _)| of != id);
                state.cancel(pool, id)?;
                if served && state.requests.reads.is_empty() {
                    shared.listening.store(true, Ordering::Release);
                }
                shared.work.store(true, Ordering::Release);
                shared.publish(&state);
                shared.signal(state);
            }
            // Only a server sends a FINAL.
            _ => return Err(libc::EPROTO),
        }
        Ok(())
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        // Skip locking and ledger scans when nothing is queued on this
        // channel and either the link holds no cells of ours or no SEND
        // completed or was posted since the last feed.
        if (!out.link_changed() || self.tracked.is_empty())
            && !self.shared.work.load(Ordering::Acquire)
        {
            return;
        }
        let Self {
            shared,
            tracked,
            handed,
        } = self;
        let mut state = shared.lock();
        let mut changed = false;
        // A cell or a grant this feed found no pool slot for.
        let mut short = false;
        // The ACKs and FINALs, which the link posts ahead of every DATA
        // cell. One the pool has no slot for waits, and the lane feeds the
        // channel first when slots return.
        while let Some(control) = state.control.front_mut() {
            let id = control.header.request;
            // No DATA cell of a read follows its FINAL.
            if std::mem::take(&mut control.drops) {
                out.drop_data(id);
            }
            let Some(slot) = out.take_control() else {
                short = true;
                break;
            };
            let length = control.header.payload as usize;
            // A FINAL's record goes after the header's place, under the
            // watermark: the cell may be dropped before the link posts it,
            // and its slot then goes back to the pool as it is.
            pool.mark(slot, pool.dirty(slot).max(HEADER + length));
            // SAFETY: a slot of the pool's live slab, a cell long, which
            // the channel just took and nothing else names; the payload's
            // place follows the header's within it.
            unsafe {
                ptr::copy_nonoverlapping(
                    control.payload.as_ptr(),
                    pool.at(slot).add(HEADER),
                    length,
                )
            };
            out.control(slot, control.header);
            state.control.pop_front();
            track(tracked, id);
        }
        // The DATA cells, as far as the channel's turn goes. Each one's
        // place in the order the link posts them is noted under the lock
        // that hands it over, so a cell an answer waits for is named before
        // the link posts it (`State::answer`).
        while out.room() != 0 {
            let Some((slot, header)) = state.data.pop_front() else {
                break;
            };
            let queued = out.data(slot, header);
            debug_assert!(queued);
            *handed += 1;
            state
                .requests
                .handed(header.request, header.sequence, *handed);
            track(tracked, header.request);
        }
        // Update what the link owes each request in place without allocating
        // a new Vec each turn. The front waits for a request whose last cell
        // on the link completed: a pass's ACK is acted on then, and `settle`
        // ends. It does not wait for each SEND that completes.
        state.ledger.retain_mut(|entry| {
            let cells = out.owed(entry.id);
            if cells == 0 {
                changed = true;
                return false;
            }
            entry.cells = cells;
            entry.unsent = out.unsent(entry.id);
            true
        });
        for &id in tracked.iter() {
            if state.ledger.iter().all(|entry| entry.id != id) {
                let cells = out.owed(id);
                if cells != 0 {
                    state.ledger.push(Owed {
                        id,
                        cells,
                        unsent: out.unsent(id),
                    });
                }
            }
        }
        tracked.clear();
        tracked.extend(state.ledger.iter().map(|owed| owed.id));
        // Nor does a read that waits for room for its next group wait for
        // each SEND: it waits for its mark.
        if state.low.is_some_and(|low| state.owed().0 <= low) {
            state.low = None;
            changed = true;
        }
        // The slots the front waits for: all of them, or none, so two
        // channels that wait never hold part of what each needs. They are
        // taken only while they and the channel's cells that wait or are
        // in flight are within the session's bound: past it the session
        // waits for its own SENDs, whatever the pool has free.
        if state.want != 0 && state.granted.is_empty() && state.owed().0 + state.want <= PREPARED {
            let want = state.want;
            state.granted.resize(want, 0);
            if out.take_all(&mut state.granted) {
                changed = true;
            } else {
                state.granted.clear();
                short = true;
            }
        }
        let waits = state.want != 0 && state.granted.is_empty();
        shared
            .work
            .store(state.waiting() != 0 || waits, Ordering::Release);
        shared.starved.store(short, Ordering::Release);
        // The ACK that asks for a write's next window, the cells just
        // handed over, and a read the session closed since the last feed.
        shared.publish(&state);
        if changed {
            shared.signal(state);
        }
    }
    fn end(&mut self, code: c_int, _lost: bool) {
        self.close(code);
    }
    /// Whether the next cell of one of the channel's open requests is its
    /// client's to send, so that a channel for which no cell lands is one
    /// whose client went quiet:
    ///
    /// - A read expects its client's ACK from when the session has queued
    ///   every cell of the read's pass and the lane has taken them all: the
    ///   cells from 0, or from the cell the read's latest ACK named, to a
    ///   window on or to the read's last cell. The ACK for all of the
    ///   read's cells closes the read, and any other starts the next pass,
    ///   of which the session has queued nothing.
    /// - A write expects DATA while the sequence of its next cell is below
    ///   the end of the window its client may send, the table and a window
    ///   of data from its REQUEST and a window more from each ACK with
    ///   status 0, and no ACK of the write waits for the lane to take it.
    ///   A retry ACK takes the next cell back to the one it names.
    ///
    /// Everything else is the session's own time, and expects nothing: a
    /// request the session has yet to answer, a read it prepares or waits
    /// for slots for, a pass it has queued part of, a window whose every
    /// cell landed and which it commits or has yet to acknowledge, and a
    /// request that closed, at its FINAL or at its client's CANCEL, whose
    /// FINAL is the channel's own to send. So does a session that left. The cells
    /// the channel has on the link, in flight or not yet posted, are not
    /// this answer's: the link counts them itself (links.rs), and a peer
    /// that stops taking them stops them there.
    fn busy(&self) -> bool {
        self.shared.lock().expects()
    }
    /// Poll while a cell the session must take at once may land, since a
    /// cell that lands while the lane's thread naps waits for the nap's
    /// end, and while the channel waits for a pool slot:
    ///
    /// - A write's DATA is due (`busy`).
    /// - The lane's last feed found no pool slot for the channel.
    ///
    /// Listen while the session listens for its client's next REQUEST,
    /// which may land at any moment: from its front's `idle`, and from the
    /// ACK or CANCEL that left it no read it served, which the lane's
    /// thread sees land, until a REQUEST lands. The thread then naps
    /// toward the link's other targets for LISTENING at most, and polls
    /// when there are none (`Lane::pace`). A listening session that also
    /// holds the thread for one of the causes above says Poll with both.
    ///
    /// Otherwise Answer while the client's next cell answers one of the
    /// session's own (`State::answer`): a read's ACK, which the client sends
    /// once the pass's last cell landed, and a batch's successor REQUEST,
    /// which it sends once the batch's successor cell landed, at the
    /// earliest. Neither comes before the lane took that cell.
    ///
    /// What else may land is a CANCEL, which closes its request as it
    /// lands: at most a nap late, a nap of LISTENING at most while the
    /// session listens.
    fn need(&self) -> Need {
        self.shared.need()
    }
    fn refill(&self) -> Option<usize> {
        let need = self.shared.refill.load(Ordering::Acquire) as usize;
        (need != 0).then_some(need)
    }
}
impl End {
    /// Ends the channel with `code`, unless something already ended it:
    /// the session's waits fail with it, and the pool slots the channel
    /// held for the session go back.
    fn close(&self, code: c_int) {
        let shared = &*self.shared;
        let mut state = shared.lock();
        if state.ended != 0 {
            return;
        }
        state.ended = code;
        state.release(&shared.pool);
        shared.work.store(false, Ordering::Release);
        // A channel that ended takes no cell.
        for flag in [&shared.listening, &shared.expects, &shared.answers] {
            flag.store(false, Ordering::Release);
        }
        shared.refill.store(0, Ordering::Release);
        shared.signal(state);
    }
}
impl Drop for End {
    /// A lane that lets a channel go without ending it, detached or
    /// dropped with the lane, has left its session nothing to wait for.
    fn drop(&mut self) {
        self.close(libc::ENOTCONN);
    }
}

/// A session's place on a link: the session's half of a channel, from
/// which its thread makes its front. A seat that is dropped, with its
/// front or before it had one, leaves the channel: the next cell that
/// lands for it closes the channel on its lane, unless the lane's owner
/// detaches it first.
pub(crate) struct Seat(Arc<Shared>);
impl Drop for Seat {
    fn drop(&mut self) {
        let shared = &*self.0;
        let mut state = shared.lock();
        state.left = true;
        state.release(&shared.pool);
        shared.work.store(false, Ordering::Release);
        // A session that left takes no cell.
        for flag in [&shared.listening, &shared.expects, &shared.answers] {
            flag.store(false, Ordering::Release);
        }
        shared.refill.store(0, Ordering::Release);
    }
}
/// A channel for one session on the lane whose pool is `pool`: the
/// session's seat, and the half the caller attaches to that lane
/// (lane.rs, Lane::attach) under the session's channel number. The cells
/// that land before the session's front is made wait for it.
pub(crate) fn channel(pool: Arc<Pool>) -> (Seat, End) {
    let shared = Arc::new(Shared {
        state: Mutex::new(State {
            requests: Requests {
                inbox: VecDeque::with_capacity(RECEIVES),
                control: 0,
                last: 0,
                reads: Vec::with_capacity(READS),
                write: None,
                ended: None,
                landings: Vec::with_capacity(READS),
            },
            staging: Staging {
                base: ptr::null_mut(),
                free: Vec::new(),
            },
            control: VecDeque::new(),
            data: VecDeque::new(),
            ledger: Vec::with_capacity(READS + 2),
            want: 0,
            granted: Vec::new(),
            ended: 0,
            left: false,
            low: None,
        }),
        version: AtomicU32::new(0),
        parked: AtomicBool::new(false),
        work: AtomicBool::new(false),
        starved: AtomicBool::new(false),
        listening: AtomicBool::new(false),
        expects: AtomicBool::new(false),
        answers: AtomicBool::new(false),
        answer_request: AtomicU64::new(0),
        answer_sequence: AtomicU64::new(0),
        refill: AtomicU32::new(0),
        pool,
    });
    let end = End {
        shared: Arc::clone(&shared),
        tracked: Vec::with_capacity(READS + 2),
        handed: 0,
    };
    (Seat(shared), end)
}

pub(crate) struct Lane<'a> {
    seat: Seat,
    io: &'a Io,
    native: *mut c_void,
    timeout: f64,
    /// The channel number every cell of the session carries.
    channel: u32,
    runner: Runner<'a>,
    /// The count of the lane's changes at which the front last found no
    /// event waiting; None while one may wait.
    quiet: Cell<Option<u32>>,
}
impl<'a> Lane<'a> {
    /// The front of the session in `seat`, whose channel is attached under
    /// `channel` to the lane that `runner` runs: the number the session's
    /// config named, which the header of each of its cells carries. EINVAL
    /// for channel 0, which leaves the channel as a dropped front does.
    ///
    /// The channel ends when the lane ends it or lets it go; a front that
    /// is dropped first leaves it to close at the next cell that lands
    /// for it, or to the lane's detach.
    ///
    /// # Safety
    /// The native table and the native pointer stay live for 'a.
    pub(crate) unsafe fn new(
        seat: Seat,
        io: &'a Io,
        native: *mut c_void,
        timeout: f64,
        channel: u32,
        runner: Runner<'a>,
    ) -> Result<Self, c_int> {
        if channel == 0 {
            return Err(libc::EINVAL);
        }
        Ok(Self {
            seat,
            io,
            native,
            timeout,
            channel,
            runner,
            quiet: Cell::new(None),
        })
    }
    pub(crate) fn clock(&self) -> f64 {
        // SAFETY: process-lifetime native clock has no borrowed state.
        unsafe { (self.io.clock)() }
    }
    fn readable(&self, milliseconds: c_int) -> c_int {
        #[cfg(test)]
        record(Step::Readable);
        // SAFETY: retained native channel; the callback borrows nothing.
        unsafe { (self.io.readable)(self.native, milliseconds) }
    }
    /// The session's TLS channel ended or the session is stopping.
    fn ended(&self) -> Idle {
        // SAFETY: atomic native cancellation observation.
        if unsafe { (self.io.stopped)(self.native) } {
            Idle::Stopped
        } else {
            Idle::Closed
        }
    }
    /// Wakes the thread that turns the lane, which then keeps turning for
    /// its keep-warm interval: for a request read from TLS, a doorbell
    /// among them. A front that turns its lane itself has nothing to wake.
    pub(crate) fn wake(&self) {
        match &self.runner {
            Runner::Thread(wake) => wake(),
            #[cfg(test)]
            Runner::Inline(_) => {}
        }
    }
    /// Sets a flag of the session's that the lane's thread asks between
    /// turns (`End::need`). One that turns on wakes that thread, so that a
    /// nap it began before, which may last pace.rs's LONGEST, cannot hide
    /// the cell the flag is for: it asks again after the turn the wake
    /// brings. One that the lane's thread turned on already, as it does at
    /// a read's last ACK, needs no wake: that thread asks after the turn in
    /// which it set the flag. One that turns off needs none either: the
    /// thread at worst polls, or naps LISTENING, a turn longer than it
    /// must.
    fn hold(&self, flag: &AtomicBool, on: bool) {
        if flag.load(Ordering::Relaxed) == on {
            return;
        }
        flag.store(on, Ordering::Release);
        if on {
            self.wake();
        }
    }
    /// Whether the session listens for its client's next REQUEST (`idle`):
    /// the lane's thread polls meanwhile, or naps LISTENING at most beside
    /// another target of the link's (`End::need`).
    fn listen(&self, on: bool) {
        self.hold(&self.seat.0.listening, on);
    }
    /// What a helper that prepares a part of the session's calls once it
    /// published the part: it counts a change and wakes the front if it
    /// parked, with no lock. It holds the channel's shared half, so a fill
    /// that outlives its session calls nothing that is gone.
    pub(crate) fn notifier(&self) -> Arc<dyn Fn() + Send + Sync> {
        let shared = Arc::clone(&self.seat.0);
        Arc::new(move || shared.nudge())
    }
    /// Whether `cells` more fit within `bound` cells of the channel's that
    /// wait or are in flight. When they do not, the lane's thread signals
    /// the front once that many are `bound - cells` or fewer: a read that
    /// waits for room for its next group parks until then, and not until
    /// each SEND that completes.
    pub(crate) fn fits(&self, cells: usize, bound: usize) -> bool {
        let (fits, wake) = {
            let mut state = self.seat.0.lock();
            let (owed, unsent) = state.owed();
            let fits = owed + cells <= bound;
            state.low = (!fits).then(|| bound.saturating_sub(cells));
            let refill = state.refill();
            let prev = self.seat.0.refill.swap(refill, Ordering::AcqRel);
            // If no cells wait unsent, the link thread may already be in a
            // long nap toward all in-flight SENDs; wake it so it re-paces
            // to the shorter refill horizon.
            let wake = !fits && unsent == 0 && prev == 0 && refill != 0;
            (fits, wake)
        };
        if wake {
            self.wake();
        }
        fits
    }
    /// The error that ended the channel, if one did.
    fn failed(&self) -> Result<(), c_int> {
        match self.seat.0.lock().ended {
            0 => Ok(()),
            code => Err(code),
        }
    }
    /// Ok while the channel is open, TLS is open and the session is not
    /// stopping. Unlike `readable`, this sees a closed TLS channel behind
    /// buffered bytes, such as a doorbell that arrived after its request.
    /// A channel the lane ended fails with what ended it: ENOTCONN for a
    /// link that was fenced. A loop around `poll` calls this once per
    /// CHECK_POLLS steps that found nothing, as `wait` and `settle` do.
    pub(crate) fn live(&self) -> Result<(), c_int> {
        self.failed()?;
        // SAFETY: retained native channel; the probe consumes no bytes.
        match unsafe { (self.io.closed)(self.native) } {
            0 => Ok(()),
            error => Err(error),
        }
    }
    /// How long an operation's waits may take.
    pub(crate) fn timeout(&self) -> f64 {
        self.timeout
    }
    /// The channel number the header of every cell of the session carries.
    pub(crate) fn channel(&self) -> u32 {
        self.channel
    }
    /// The pool of the lane's slab: where an operation writes the payload
    /// of each DATA cell it sends, in a slot `slots` gave it, and gives
    /// back a slot it does not queue.
    pub(crate) fn pool(&self) -> &Pool {
        &self.seat.0.pool
    }
    /// Whether request `id` is open: a read from its REQUEST until its ACK
    /// with status 0 for all of its cells lands or `last` queues its FINAL,
    /// a write from its REQUEST until `last` queues its FINAL, and either
    /// until its client's CANCEL lands.
    pub(crate) fn open(&self, id: u64) -> bool {
        self.seat.0.lock().requests.open(id)
    }
    /// When the REQUEST of request `id` landed, and whether the front was
    /// parked then: once, for the session that takes the request, and None
    /// for a request that closed, at its FINAL, its last ACK or its CANCEL.
    pub(crate) fn landed(&self, id: u64) -> Option<Landing> {
        let landings = &mut self.seat.0.lock().requests.landings;
        let at = landings.iter().position(|&(of, _)| of == id)?;
        Some(landings.swap_remove(at).1)
    }
    /// Whether the client's CANCEL closed request `id` and its event is
    /// not handed out: the call takes that event, so each CANCEL is acted
    /// on once, here or where `poll` hands it out. An operation asks when
    /// a call about its request found the request closed: `open`, `data`,
    /// `ack` or `last`. The channel queued the request's FINAL, so the
    /// operation queues none, stops its work on the request and goes on
    /// with the lane. False on a channel that ended.
    pub(crate) fn cancelled(&self, id: u64) -> bool {
        let mut state = self.seat.0.lock();
        if state.ended != 0 {
            return false;
        }
        let requests = &mut state.requests;
        let cancel = |event: &Event| *event == Event::Cancel { id };
        let Some(at) = requests.inbox.iter().position(cancel) else {
            return false;
        };
        requests.inbox.remove(at);
        requests.control -= 1;
        true
    }
    /// The channel's SENDs in flight and cells queued not yet posted, read
    /// together under one lock.
    pub(crate) fn traffic(&self) -> (u32, usize) {
        let (cells, unsent) = self.seat.0.lock().owed();
        ((cells - unsent) as u32, unsent)
    }
    /// The channel's SENDs posted and not completed.
    #[cfg(test)]
    pub(crate) fn in_flight(&self) -> u32 {
        self.traffic().0
    }
    /// The channel's cells queued and not posted.
    pub(crate) fn unsent(&self) -> usize {
        self.traffic().1
    }
    /// The cells of request `id` that are queued and not posted or posted
    /// and not completed, its FINAL included. Two reads may have cells on
    /// their way at once, and each one's ACK is acted on, and its SENDs
    /// are timed, by its own.
    pub(crate) fn owed(&self, id: u64) -> usize {
        let state = self.seat.0.lock();
        let control = state.control.iter();
        let data = state.data.iter();
        let link = state.ledger.iter().find(|entry| entry.id == id);
        control.filter(|c| c.header.request == id).count()
            + data.filter(|(_, header)| header.request == id).count()
            + link.map_or(0, |entry| state.link(entry).0)
    }
    /// Every cell of the channel that is queued or in flight, and the
    /// count of the lane's changes it was read at; or what ended the
    /// channel, whose cells are dropped.
    fn outstanding(&self) -> Result<(usize, u32), c_int> {
        let state = self.seat.0.lock();
        if state.ended != 0 {
            return Err(state.ended);
        }
        let version = self.seat.0.version.load(Ordering::Relaxed);
        Ok((state.owed().0, version))
    }
    /// The oldest event not handed out, without a turn of the lane.
    fn next(&self) -> Result<Option<Event>, c_int> {
        let shared = &*self.seat.0;
        if self.quiet.get() == Some(shared.version.load(Ordering::Acquire)) {
            return Ok(None);
        }
        let mut state = shared.lock();
        if state.ended != 0 {
            return Err(state.ended);
        }
        let event = state.requests.take();
        // The lane's thread counts its changes with the lock held.
        let version = shared.version.load(Ordering::Relaxed);
        let empty = state.requests.inbox.is_empty();
        self.quiet.set(empty.then_some(version));
        Ok(event)
    }
    /// The oldest event not handed out: never a wait, and never a read of
    /// TLS. A buffered doorbell waits for the next idle(), and live() still
    /// sees EOF behind it. A front that turns its lane itself turns it
    /// once when no event waits, and hands out what the turn brought; the
    /// turn also posts the cells that wait and takes the SENDs that
    /// completed. An operation's loop calls this on every iteration; its
    /// liveness check and its deadlines are the loop's.
    ///
    /// EPROTO is a cell that failed a check, the link's or the channel's.
    /// EIO is a failed poll, and any other error a refused post's:
    /// ENOTCONN once the link is fenced. Each ends the channel: the events
    /// of the cells that landed before it are not handed out, and every
    /// later call that polls fails the same way.
    pub(crate) fn poll(&mut self) -> Result<Option<Event>, c_int> {
        if let Some(event) = self.next()? {
            return Ok(Some(event));
        }
        let turned = match &mut self.runner {
            #[cfg(test)]
            Runner::Inline(turn) => {
                turn();
                true
            }
            Runner::Thread(_) => {
                for _ in 0..PAUSES {
                    hint::spin_loop();
                }
                false
            }
        };
        if !turned {
            return Ok(None);
        }
        self.next()
    }
    /// Hands back an event `poll` handed out and its taker did not act on:
    /// it is the oldest event again, and the next `poll` or `idle` hands it
    /// out. A read's operation hands back the REQUEST that landed behind
    /// its read's last ACK: that request is open, and is the operation's
    /// caller's to serve.
    pub(crate) fn back(&mut self, event: Event) {
        let mut state = self.seat.0.lock();
        if !matches!(event, Event::Data { .. }) {
            state.requests.control += 1;
        }
        state.requests.inbox.push_front(event);
        self.quiet.set(None);
    }
    /// Watches for a change by the lane's thread since count `seen`, for
    /// `spin` at most: whether one came.
    fn watch(&self, seen: u32, spin: Duration) -> bool {
        let version = &self.seat.0.version;
        let start = Instant::now();
        let changed = 'watch: loop {
            for _ in 0..64 {
                if version.load(Ordering::Acquire) != seen {
                    break 'watch true;
                }
                hint::spin_loop();
            }
            if start.elapsed() >= spin {
                break false;
            }
        };
        #[cfg(test)]
        record(Step::Watch(spin, changed));
        changed
    }
    /// Rests until the count of the changes the front waits for moves past
    /// `seen`: watches for SPIN, then parks for SLICE at most. How the rest
    /// ended. It wakes no thread: the lane's thread polls while a cell the
    /// session must take at once may land (`End::need`), and the front
    /// woke it for anything it queued.
    fn rest(&self, seen: u32) -> Rest {
        if self.watch(seen, SPIN) {
            return Rest::Watched;
        }
        self.park(seen, SLICE)
    }
    /// Parks until the count moves past `seen`, for `slice` at most,
    /// holding no lock: how the park ended. The count moves only for what a
    /// front waits for (`Shared::signal`), so a missed cause costs a slice.
    fn park(&self, seen: u32, slice: Duration) -> Rest {
        let shared = &*self.seat.0;
        shared.parked.store(true, Ordering::SeqCst);
        let rest = if shared.version.load(Ordering::SeqCst) != seen {
            Rest::Watched
        } else if park(&shared.version, seen, slice) {
            Rest::Slice
        } else {
            Rest::Woken
        };
        shared.parked.store(false, Ordering::Relaxed);
        #[cfg(test)]
        record(Step::Park(slice, rest));
        rest
    }
    /// Lets the lane work while the front has nothing to do: one turn of
    /// a lane the front's thread runs, or a rest until the lane's thread
    /// changed the state after count `seen`.
    fn yields(&mut self, seen: u32) {
        match &mut self.runner {
            #[cfg(test)]
            Runner::Inline(turn) => turn(),
            Runner::Thread(_) => {
                self.rest(seen);
            }
        }
    }
    /// Rests while the lane's thread has brought nothing since the last
    /// poll, which found no event: for an operation's loop that has
    /// nothing else to do until a cell lands, a SEND completes or a short
    /// slice passes. Returns how the rest ended, or None when the front did
    /// not rest. A front that turns its lane itself never rests: its next
    /// poll is the lane's next turn.
    pub(crate) fn pace(&self) -> Option<Rest> {
        match (&self.runner, self.quiet.get()) {
            (Runner::Thread(_), Some(seen)) => Some(self.rest(seen)),
            _ => None,
        }
    }
    /// The count of the changes a front waits for, for a loop that reads
    /// it before it looks at the state it then rests on (`pace_since`).
    /// Every read of that state comes after this one.
    pub(crate) fn changes(&self) -> u32 {
        self.seat.0.version.load(Ordering::Acquire)
    }
    /// `pace`, for a loop that read the count at `seen` (`changes`) before
    /// the looks that made it rest: a part's readiness, a request's cells
    /// on their way. It rests only while its last poll found no event at
    /// that count, and until the count moves past it. A change that came
    /// after those looks and before the poll, such as a helper's part or
    /// the completion of a request's last cell, is in the poll's own count,
    /// so a rest from that count would wait a slice for it.
    pub(crate) fn pace_since(&self, seen: u32) -> Option<Rest> {
        match (&self.runner, self.quiet.get()) {
            (Runner::Thread(_), Some(quiet)) if quiet == seen => Some(self.rest(seen)),
            _ => None,
        }
    }
    /// Makes the next poll look for an event under the lock even while the
    /// count has not moved, for a loop whose rest slept its whole slice:
    /// an event queued with no signal then costs that slice, and not every
    /// slice until some other change moves the count.
    pub(crate) fn relook(&self) {
        self.quiet.set(None);
    }
    /// One check of a wait, after CHECK_POLLS steps that found nothing:
    /// liveness, then its deadline.
    fn check(&self, deadline: f64) -> Result<(), c_int> {
        self.live()?;
        if self.clock() >= deadline {
            return Err(libc::ETIMEDOUT);
        }
        Ok(())
    }
    /// Waits for the next event: `poll` until it has one, resting between
    /// polls as `pace` does. Once per CHECK_POLLS polls that bring none it
    /// checks the session: what ended its channel, EINTR once it is
    /// stopping, the closed TLS channel's error, and ETIMEDOUT at
    /// `deadline`, a time of `clock`.
    pub(crate) fn wait(&mut self, deadline: f64) -> Result<Event, c_int> {
        let mut empty = 0;
        loop {
            if let Some(event) = self.poll()? {
                return Ok(event);
            }
            self.pace();
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                self.check(deadline)?;
            }
        }
    }
    /// Waits between requests, for an event or for TLS: it looks for an
    /// event and checks TLS for 1 s (keep-warm), then sleeps on TLS and
    /// looks for an event once per slice, in case a client missed its
    /// doorbell. The lane's own thread sleeps by the same rule, and its
    /// completion queues have no completion channel, so a client idle past
    /// the doorbell interval rings first: TLS wakes the session, which
    /// wakes the lane (`wake`). A channel the lane ended fails with what
    /// ended it: ENOTCONN for a link that was fenced, or whose queue
    /// pair's state read ERR. An event not yet handed out returns at once.
    ///
    /// For the keep-warm the session listens (`End::need`): the lane's
    /// thread polls, or beside another target of the link's naps LISTENING
    /// at most, so the next REQUEST lands as it comes, or that much later,
    /// and not a whole nap later. After a read's last ACK the lane's thread
    /// has set the session listening already, and the session needs no
    /// wake. A front whose lane another thread turns watches for the
    /// REQUEST for IDLE_SPIN and reads TLS every KEEP_WARM_CONTROL
    /// meanwhile, then parks KEEP_WARM_PARK at a time and reads TLS after
    /// each park: a REQUEST that lands ends the park. A request on TLS,
    /// which moves no count, waits at most that long: a doorbell, whose
    /// cell lands meanwhile since the lane's thread polls or naps briefly,
    /// or a metadata request.
    pub(crate) fn idle(&mut self) -> Result<Idle, c_int> {
        self.listen(true);
        let warm = self.keep_warm();
        self.listen(false);
        if let Some(idle) = warm? {
            return Ok(idle);
        }
        loop {
            match self.readable(SLEEP_MILLISECONDS) {
                0 => {}
                ready if ready > 0 => return Ok(Idle::Control),
                _ => return Ok(self.ended()),
            }
            if let Some(event) = self.poll()? {
                return Ok(Idle::Event(event));
            }
        }
    }
    /// The keep-warm of `idle`: what came within it, or None once it
    /// passed with nothing.
    fn keep_warm(&mut self) -> Result<Option<Idle>, c_int> {
        let warm = self.clock() + protocol::TLShareUplinkKeepWarmMilliseconds as f64 / 1000.;
        let threaded = matches!(self.runner, Runner::Thread(_));
        let mut polls = 0_u32;
        // The watch comes first, for IDLE_SPIN, whatever changes during it.
        let watched = Instant::now() + IDLE_SPIN;
        loop {
            if let Some(event) = self.poll()? {
                return Ok(Some(Idle::Event(event)));
            }
            if threaded {
                // The poll found nothing at this count: a change since, a
                // REQUEST among them, ends the watch or the park. TLS is
                // read after each that ends with no change.
                let Some(seen) = self.quiet.get() else {
                    continue;
                };
                let changed = if Instant::now() < watched {
                    self.watch(seen, KEEP_WARM_CONTROL)
                } else {
                    self.park(seen, KEEP_WARM_PARK) != Rest::Slice
                };
                if changed {
                    continue;
                }
            } else {
                polls = polls.wrapping_add(1);
                if !polls.is_multiple_of(KEEP_WARM_CONTROL_POLLS) {
                    continue;
                }
            }
            match self.readable(0) {
                0 => {}
                ready if ready > 0 => return Ok(Some(Idle::Control)),
                _ => return Ok(Some(self.ended())),
            }
            if self.clock() >= warm {
                return Ok(None);
            }
        }
    }
    /// Takes `out.len()` free slots of the lane's pool for DATA cells the
    /// caller prepares and queues with `data` or `data_batch`: when no
    /// control cell waits, the channel is not starved, the session stays
    /// within its PREPARED bound, and the pool keeps at least CONTROL slots
    /// of headroom after the grant, it takes them directly in one bulk pool
    /// lock without waking the link thread. Otherwise the lane's thread takes
    /// them, all or none, when it next feeds the channel, serving starved
    /// channels in FIFO order and preserving control-cell headroom. The
    /// caller holds no slot it has not queued while it waits.
    ///
    /// The session has a bound of its own in the pool its link's sessions
    /// share: PREPARED cells. Slots are taken only while they and the
    /// channel's cells that are queued or in flight are within it, so the
    /// call also waits for the session's own SENDs to complete, with any
    /// number of slots free. The caller asks for at most PREPARED slots, and
    /// holds none it has not queued, so the session never holds more of the
    /// pool than its bound.
    ///
    /// The wait ends with what ended the channel, EINTR once the session
    /// is stopping, the closed TLS channel's error, and ETIMEDOUT after
    /// the lane's timeout. EINVAL is more slots than the bound, which no
    /// wait would bring. An error takes no slot.
    pub(crate) fn slots(&mut self, out: &mut [u16]) -> Result<(), c_int> {
        if out.is_empty() {
            return Ok(());
        }
        if out.len() > PREPARED {
            return Err(libc::EINVAL);
        }
        {
            let mut state = self.seat.0.lock();
            if state.ended != 0 {
                return Err(state.ended);
            }
            if state.control.is_empty()
                && !self.seat.0.starved.load(Ordering::Acquire)
                && state.owed().0 + out.len() <= PREPARED
                && self.seat.0.pool.take_reserving(out, CONTROL)
            {
                return Ok(());
            }
            state.want = out.len();
            self.seat.0.work.store(true, Ordering::Release);
        }
        self.wake();
        let deadline = self.clock() + self.timeout;
        let mut empty = 0;
        loop {
            let seen = {
                let mut state = self.seat.0.lock();
                if state.granted.len() == out.len() {
                    out.copy_from_slice(&state.granted);
                    state.granted.clear();
                    state.want = 0;
                    return Ok(());
                }
                if state.ended != 0 {
                    return Err(state.ended);
                }
                self.seat.0.version.load(Ordering::Relaxed)
            };
            self.yields(seen);
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                if let Err(error) = self.check(deadline) {
                    // The lane may have taken the slots meanwhile.
                    let mut state = self.seat.0.lock();
                    self.seat.0.pool.give(&state.granted);
                    state.granted.clear();
                    state.want = 0;
                    if state.control.is_empty() {
                        self.seat.0.starved.store(false, Ordering::Release);
                    }
                    return Err(error);
                }
            }
        }
    }
    /// Queues one DATA cell of an open read, after the DATA cells queued
    /// before it: see `data_batch`.
    #[cfg(test)]
    pub(crate) fn data(&mut self, slot: u16, header: cell::Header) -> bool {
        self.data_batch(&[slot], &[header])
    }
    /// Queues a contiguous batch of DATA cells of one open read under a
    /// single state lock, in order: the channel owns `slots` from here, then
    /// the link, which gives each back to the pool when its SEND completes
    /// or `last` drops it. All headers must name the same read in ascending
    /// sequence order.
    ///
    /// False for a read that is not open, in which case none of the batch is
    /// queued and all of `slots` go back to the pool at once. A channel that
    /// ended returns true (after returning all slots), so its next poll
    /// reports what ended it.
    pub(crate) fn data_batch(&mut self, slots: &[u16], headers: &[cell::Header]) -> bool {
        assert_eq!(slots.len(), headers.len());
        let Some(last) = headers.last() else {
            return true;
        };
        let id = last.request;
        debug_assert!(headers.iter().all(|h| h.request == id));
        debug_assert!(headers.windows(2).all(|w| w[0].sequence < w[1].sequence));
        let first = {
            let mut state = self.seat.0.lock();
            let ended = state.ended != 0;
            let reads = &mut state.requests.reads;
            let Some(read) = (reads.iter_mut())
                .find(|read| read.id == id)
                .filter(|_| !ended)
            else {
                self.seat.0.pool.give(slots);
                return ended;
            };
            // A pass's cells are queued in order.
            read.queued = last.sequence + 1;
            state
                .data
                .extend(slots.iter().copied().zip(headers.iter().copied()));
            !self.seat.0.work.swap(true, Ordering::AcqRel)
        };
        self.queued(first);
        true
    }
    /// Queues an ACK or a FINAL for the lane's next feed.
    fn control(&self, mut state: MutexGuard<'_, State>, control: Control) {
        // A channel that ended sends nothing more.
        if state.ended != 0 {
            return;
        }
        state.control.push_back(control);
        let first = !self.seat.0.work.swap(true, Ordering::AcqRel);
        drop(state);
        self.queued(first);
    }
    /// Wakes the lane's thread for a cell the session queued, when it could
    /// miss the cell otherwise: the `first` since the lane last fed the
    /// channel, and every one while the channel is starved (`Shared::work`).
    /// A wake for every cell would cost a stream, for each cell, an atomic
    /// add on the word the link's thread reads every turn and a look of
    /// that thread at its desk of requests.
    fn queued(&self, first: bool) {
        if first || self.seat.0.starved.load(Ordering::Acquire) {
            self.wake();
        }
    }
    /// Queues an ACK for the open write `id`, ahead of every DATA cell
    /// that waits; the lane posts it. With status 0, `next` is the cell
    /// the write takes next: every cell before it landed. With EBADMSG,
    /// `next` is the first cell to send again, one that landed, and the
    /// write takes its cells from there again.
    ///
    /// EINVAL for anything else, and for a request that is not the open
    /// write, which queues no cell: one its client cancelled among them
    /// (`cancelled`).
    pub(crate) fn ack(&mut self, id: u64, next: u64, status: c_int) -> Result<(), c_int> {
        let mut state = self.seat.0.lock();
        let write = state.requests.write.as_mut().filter(|write| write.id == id);
        let Some(write) = write.filter(|write| match status {
            0 => next == write.next,
            libc::EBADMSG => next < write.next,
            _ => false,
        }) else {
            return Err(libc::EINVAL);
        };
        write.next = next;
        if status == 0 {
            // The client sends the next window once it has this ACK.
            write.limit = write.cells().min(next + WRITE_WINDOW);
        }
        let header = cell::Header {
            kind: protocol::TLShareCellKindAck,
            channel: self.channel,
            request: id,
            sequence: next,
            status: status as u32,
            ..cell::Header::default()
        };
        let control = Control {
            header,
            payload: [0; RESPONSE],
            drops: false,
        };
        self.control(state, control);
        Ok(())
    }
    /// Queues the FINAL of the open request `id`, ahead of every DATA cell
    /// that waits, and closes the request; the lane posts it. A write's
    /// carries its result and, with one, its response record; `refused`
    /// says the server did not start it. A read's is its refusal or its
    /// failure: an errno and no payload, since a read that succeeds ends
    /// with its client's ACK.
    ///
    /// From here the request's DATA cells that wait are dropped, so none
    /// follows the FINAL, and its events not yet handed out are dropped
    /// too. The slot of each DATA event already taken stays its taker's to
    /// give back. A write that closes before its last DATA cell landed has
    /// the rest dropped as it arrives, until the next REQUEST.
    ///
    /// EINVAL for a request that is not open, a negative status, `refused`
    /// without an errno, and a read's FINAL with status 0 or a response,
    /// which queues no cell and closes nothing. A request its client
    /// cancelled is not open, and has its FINAL (`cancelled`).
    pub(crate) fn last(
        &mut self,
        id: u64,
        status: c_int,
        refused: bool,
        response: Option<&[u8; RESPONSE]>,
    ) -> Result<(), c_int> {
        let mut state = self.seat.0.lock();
        let write = state.requests.writes(id);
        let read = !write && state.requests.open(id);
        if status < 0
            || (refused && status == 0)
            || !(write || (read && status != 0 && response.is_none()))
        {
            return Err(libc::EINVAL);
        }
        let payload = response.map_or(&[][..], |response| &response[..]);
        let mut header = cell::Header::data(self.channel, id, 0, 0, payload, false, crc::checksum);
        header.kind = protocol::TLShareCellKindFinal;
        header.status = status as u32;
        if refused {
            header.flags |= REFUSED;
        }
        // The request's DATA cells the lane has not taken go back to the
        // pool here, and those that wait on the link when the lane takes
        // the FINAL.
        let pool = &self.seat.0.pool;
        state.data.retain(|&(slot, queued)| {
            if queued.request != id {
                return true;
            }
            pool.give(&[slot]);
            false
        });
        let State {
            requests, staging, ..
        } = &mut *state;
        requests.close(staging, id);
        let control = Control {
            header,
            payload: response.copied().unwrap_or([0; RESPONSE]),
            drops: read,
        };
        self.control(state, control);
        Ok(())
    }
    /// Waits until every cell the session queued was posted and its SEND
    /// completed, which means it landed. Cells that land meanwhile are
    /// judged and their events queued for the next `poll`. Once per
    /// CHECK_POLLS steps that complete nothing it checks the session:
    /// EINTR once it is stopping, the closed TLS channel's error, and
    /// ETIMEDOUT at `deadline`, a time of `clock`. Any other error is
    /// what ended the channel, as `poll` returns it: the cells it had
    /// queued are dropped, so a channel that ended never settles.
    pub(crate) fn settle(&mut self, deadline: f64) -> Result<(), c_int> {
        let mut empty = 0;
        let (mut owed, mut seen) = self.outstanding()?;
        while owed != 0 {
            self.yields(seen);
            let before = owed;
            (owed, seen) = self.outstanding()?;
            if owed < before {
                empty = 0;
                continue;
            }
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                self.check(deadline)?;
            }
        }
        Ok(())
    }
    /// Where the payload of a DATA event's staging slot starts. Its bytes
    /// are the slot's taker's to read until it frees the slot.
    pub(crate) fn staged(&self, slot: u16) -> *const u8 {
        self.seat.0.lock().staging.at(slot)
    }
    /// Gives staging slots back, each the slot of a DATA event the caller
    /// took: the channel may put a later cell's payload in them.
    pub(crate) fn free(&self, slots: &[u16]) {
        let mut state = self.seat.0.lock();
        debug_assert!(slots.iter().all(|slot| !state.staging.free.contains(slot)));
        state.staging.free.extend(slots);
    }
    /// For a test on another thread: whether the front parks now.
    #[cfg(test)]
    pub(crate) fn parking(&self) -> impl Fn() -> bool + Send + use<> {
        let shared = Arc::clone(&self.seat.0);
        move || shared.parked.load(Ordering::SeqCst)
    }
    /// For a test: how many hold the channel's shared half. Each helper of
    /// a read's fill holds it through the fill's notifier (`notifier`)
    /// until the helper returns.
    #[cfg(test)]
    pub(crate) fn holders(&self) -> usize {
        Arc::strong_count(&self.seat.0)
    }
    /// For a test that watches the channel from inside the lane's turns:
    /// what the channel needs of the lane's thread, whether the session
    /// listens, and the cell after the last one the session queued of read
    /// `id` while it is open.
    #[cfg(test)]
    pub(crate) fn probe(&self) -> impl Fn(u64) -> (Need, bool, Option<u64>) + Clone + use<> {
        let shared = Arc::clone(&self.seat.0);
        move |id| {
            let state = shared.lock();
            let reads = &state.requests.reads;
            let queued = reads.iter().find(|read| read.id == id);
            let listening = shared.listening.load(Ordering::Acquire);
            (shared.need(), listening, queued.map(|read| read.queued))
        }
    }
}
#[cfg(test)]
#[path = "server_tests.rs"]
pub(crate) mod tests;
