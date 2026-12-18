//! One folder lane's port to the Agent: the extension's side of the region it
//! shares with the Agent (region.rs). The Agent owns the link's queue pair and
//! runs each request's cells on it. The extension's engines hand the Agent
//! whole requests through the port and wait on the words the Agent stores
//! about them. The port posts nothing, turns no link and checks no cell.
//!
//! Seats. A region has three seats, and a request holds one from its OPEN
//! until the port has seen it end. Seats 0 and 1 serve reads: a BATCH each,
//! or one READ alone. Seat 2 serves a WRITE, alone on the lane. A request
//! the rule leaves no seat for is EBUSY, and nothing is pushed for it: the
//! Agent detaches a folder that breaks the rule. Request IDs ascend, as the
//! server requires.
//!
//! A seat's words outlive its request. After the OPEN of a request the port
//! reads the seat's `serving` first, and the seat's other words only once it
//! holds that request's ID (region.rs, "A seat's request"). Until then the
//! request has no cell ready, no cell taken and no end.
//!
//! Reads. The caller takes a slab slot for every cell of the request and
//! lists them with the OPEN, in sequence order. A slot names a cell and
//! does not hold it: the Agent hands each cell that it verified over under
//! its slot, where the cell landed in the slab of the lane's link, which
//! the port maps for reading (`take_slab`, and region.rs, "Handing a cell
//! over"). The Agent acknowledges and asks again for a bad pass by itself,
//! and counts in `ready` the cells it handed over, in order. The caller
//! reads the cells below the count `wait` returned and no other, each
//! where the port says it is (`cell`), and only until it lists the cell's
//! slot for another. A read ends in one of three ways. With
//! every cell ready, the caller consumes them and frees the seat with
//! `close`, or with `end`, which first waits for the read's end. A request
//! the server refused, and one the Agent failed, free their seat in the
//! call that reports them.
//!
//! Writes. The caller prepares each cell's payload in a slot of its own,
//! after the room of a cell's header, and feeds the cells in sequence
//! order: cell 0 is the table and the data follows from cell 1. The Agent
//! copies each payload out and sends it. `taken` counts the cells it copied,
//! and the port feeds no cell at or past `taken + TLRegionSeatFeed`. The
//! port owns a fed slot until the Agent took its cell, and then gives it
//! back to the caller's pool. It feeds before the Agent began the request:
//! the ring keeps the OPEN ahead, and until the Agent's words are the
//! request's the port counts none taken. When the server found a window bad
//! the Agent sets `rewind` and counts in `pass`. The port then gives back
//! every slot it holds, and the write goes on from cell `rewind`: `answer`
//! returns the retry as an ACK with EBADMSG, and the caller prepares the
//! cells again from there. The Agent stores `rewind` before `pass`, and it
//! counts no further pass before the port fed cell `rewind` again, so the
//! `rewind` read after a new `pass` is that pass's. The write ends with its
//! FINAL, which `answer` returns with the response record. Taking it frees
//! the seat.
//!
//! The descriptors. An OPEN is pushed with its request. A FEED covers a run
//! of cells: one cell while the ring has room, and every cell fed since the
//! last FEED once it had none. A FEED leaves two places of the ring free.
//! The FEEDs of a write that ended stay in the ring until the Agent takes
//! and drops them, and the requests that can open meanwhile are two batches
//! at most: with a place for each of their OPENs, an OPEN finds room
//! however late the Agent runs. An OPEN that finds the ring full all the
//! same waits for a place, which comes when the Agent takes a descriptor.
//!
//! The bell. The Agent passes the port a socket with the server's Accepted
//! (handshake.rs), and the port sends one datagram to it at once, which
//! tells the Agent's link that the extension holds it. After each push the
//! port looks whether the Agent's link's thread waits, and sends one
//! datagram for each wait it finds (region.rs, "The ring"), which ends the
//! wait. A push while the thread polls sends nothing. A port with no bell
//! pushes the same, and the Agent takes the descriptor when its wait ends.
//!
//! Waits. A wait looks at the seat, then sleeps on the seat's `event` for a
//! slice (`Region::await_event`, which loads the word for a short time
//! first), and looks again when the Agent counted a change. A slice that
//! ends with no change checks the wait's deadline, 10 s from its first
//! slice, and calls the caller's `live`, whose errno, if it is not zero,
//! ends the wait and the port. A wait that already has what it waits for
//! returns with no slice and no check. A wait for a place in the ring, an
//! OPEN's or a CANCEL's, is the same wait on another word: the Agent's
//! count of the descriptors it took, which the Agent stores and wakes no
//! one for, so the wait looks at the count every LOOK of its slices. Past
//! its deadline it ends the port with EIO: an Agent that takes no
//! descriptor serves no request.
//!
//! Giving a request up. A wait that passes its deadline gives up its
//! request and no other: the port pushes a CANCEL for the seat's request,
//! once the ring has a place for it, and waits for the Agent to end the
//! request on the seat, which it does as it takes the descriptor, with
//! ECANCELED. The request is then closed, its
//! seat is free, its slots are its caller's again, and the wait returns
//! ETIMEDOUT for it. The port goes on, and so do the folder's other
//! requests and the link. The Agent tells the server and drops what still
//! lands for the request. A request that ended by itself before the Agent
//! took the CANCEL ended as it did: the wait returns what it waited for, or
//! the request's own failure. `cancel` gives a request up between two
//! calls, the same way. The wait for the Agent's answer is bounded as any
//! wait is, and past its own deadline the port ends with EIO: an Agent that
//! takes no descriptor serves no request.
//!
//! Failure. The port ends once, and every later call returns what ended it:
//! what a region the Agent no longer serves ends it with, a wait's `live`'s
//! errno, EIO for a ring that stayed full and for a CANCEL the Agent did
//! not answer, the kernel's refusal of a sleep, and EPROTO for words no
//! request of the port can have. A port that ended gives no slot back: its
//! pool goes with the region. ENOTCONN, EINVAL, EBUSY and a request's
//! ETIMEDOUT change nothing of the port.
//!
//! The Agent stops serving a region for one of two things, which its last
//! state tells apart (region.rs, `TLRegionState`):
//!
//! - The lane lost its transport (`lost`): the link retired, the Agent
//!   stopped serving the lane's channel for the extension's own doing, or
//!   it let the folder go. The port ends with EIO, whatever errno the Agent
//!   stored: what retired a link is the Agent's to know, a request on a
//!   lane that fails under it fails with EIO, and ENOTCONN, with which a
//!   fenced link retires, stays the port's word for a region no channel is
//!   bound to yet. A request opened after the loss and one that was open at
//!   it fail alike.
//! - The server is at fault, and the link is up (faulted): the Agent closed
//!   the lane's channel for a cell no open request expects, a read whose
//!   passes kept failing their checks, or the server's silence. The port
//!   ends with the fault's errno, and the lane has not lost its transport:
//!   its session ends for the fault, with a terminal report.
//!
//! `attached` alone returns the errno the Agent stored, whichever state it
//! came with: a handshake reports why no channel was bound.
//!
//! Sharing. The reader holds the port and its engines borrow it. A seat has
//! one owner at a time: a mutex for each seat is held for the whole of a
//! call on that seat, a wait included, so a seat's `event` has one sleeper,
//! and a call from a thread that does not own the seat waits instead of
//! racing. The owners of two seats do not wait on each other. The table of
//! open requests is under a lock of its own, which is held for no wait, so
//! an OPEN never waits behind a seat's owner. A seat's lock is taken before
//! the table's. A wait calls its caller's `live` under the seat's lock, so
//! `live` calls nothing of the port. An OPEN that waits for a place in the
//! ring holds no lock while it waits.
use super::pool::Pool;
use crate::{
    cell, protocol, queue,
    region::{self, Descriptor, REQUEST, RESPONSE, Region, SEAT_FEED, SEAT_SLOTS, Word},
    verbs,
};
use rustix::net::SendFlags;
use std::{
    ffi::{CStr, c_int},
    os::fd::OwnedFd,
    ptr::{self, NonNull},
    sync::{
        Mutex, MutexGuard, PoisonError,
        atomic::{
            AtomicI32, AtomicU64,
            Ordering::{Acquire, Relaxed},
        },
    },
    time::{Duration, Instant},
};

const CELL: usize = protocol::TLShareCellBytes as usize;
const SEATS: usize = region::TLRegionSeats as usize;
/// The seats that serve reads.
const READS: usize = 2;
/// The seat that serves a write.
const WRITER: usize = 2;
const _: () = assert!(SEATS == READS + 1);
/// The cells of a write the Agent has not taken, at most.
const WINDOW: u64 = SEAT_FEED as u64;
/// The places of the ring a FEED leaves free: one for the OPEN of each
/// request that can open behind the FEEDs of a write that ended.
const SPARE: u32 = READS as u32;
const BATCH: u32 = protocol::TLShareCellOperationBatch;
const READ: u32 = protocol::TLShareCellOperationRead;
const WRITE: u32 = protocol::TLShareCellOperationWrite;
const DONE: u32 = region::TLRegionSeatDone as u32;
const RESPONDED: u32 = region::TLRegionSeatResponse as u32;
const REFUSED: u32 = region::TLRegionSeatRefused as u32;
const RETRY: u32 = libc::EBADMSG as u32;
const CANCELLED: u32 = libc::ECANCELED as u32;
const DOORBELL: f64 = protocol::TLShareUplinkDoorbellMilliseconds as f64 / 1000.;
/// The longest a wait sleeps between two checks of its deadline and of its
/// caller's liveness.
const SLICE: Duration = Duration::from_millis(50);
/// How long an OPEN that waits for a place in the ring sleeps between two
/// looks at the Agent's count: about a turn of the Agent's lane, which
/// takes a descriptor.
const LOOK: Duration = Duration::from_micros(50);
/// How a datagram goes to the folder's bell: it never waits, and an
/// Agent's end that is gone is EPIPE, never SIGPIPE. MSG_NOSIGNAL is
/// Darwin's, which rustix does not name for it.
const BELL: SendFlags =
    SendFlags::from_bits_retain(SendFlags::DONTWAIT.bits() | libc::MSG_NOSIGNAL as u32);

/// Why a wait for a read's cells ended without them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Fault {
    /// The server refused the request, with this errno. The request is
    /// closed, and the port goes on.
    Refused(c_int),
    /// The Agent failed the request, with this errno: the request is
    /// closed, and the port goes on. ETIMEDOUT is a request the wait gave
    /// up at its deadline. Or the port ended, with this errno, which every
    /// later call returns. Or EINVAL, for a call the port cannot serve,
    /// which changed nothing.
    Failed(c_int),
}

/// Why a slice of a wait ended the wait.
enum Stop {
    /// The wait's deadline passed. The port goes on.
    Deadline,
    /// The port ended, with this errno.
    Ended(c_int),
}

/// One answer to an open write.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Answer {
    /// A retry: the server found a window bad, and the write goes on from
    /// cell `next`. The status is EBADMSG. The Agent takes the server's
    /// other ACKs itself.
    Ack { next: u64, status: u32 },
    /// The write's end: its status, whether the server refused it, and its
    /// response record, which only a refusal may leave out.
    Final {
        status: u32,
        refused: bool,
        response: Option<[u8; RESPONSE]>,
    },
}

/// An open request's seat: what the calls about the request take. It names
/// the request too, so a seat that serves a later request refuses it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Seat {
    index: usize,
    id: u64,
}
impl Seat {
    /// The request's ID. Only tests ask.
    #[cfg(test)]
    pub(crate) fn id(self) -> u64 {
        self.id
    }
}

/// One open request.
#[derive(Clone, Copy)]
struct Open {
    id: u64,
    operation: u32,
    /// The cells of its data: those the Agent lands for a read, and those
    /// the caller feeds for a write, its table among them.
    total: u64,
}

/// The port's open requests, by seat.
struct Book {
    seats: [Option<Open>; SEATS],
    /// The highest request ID the port opened.
    last: u64,
}
impl Book {
    fn idle(&self) -> bool {
        self.seats.iter().all(Option::is_none)
    }
    /// A free seat for a new request: a read seat for a batch beside at most a
    /// batch, a read seat for a READ beside at most a READ (pre-staged behind
    /// the active READ), and the write's seat for a write when nothing is open.
    fn room(&self, operation: u32) -> Option<usize> {
        let open = |operation| {
            let same = |open: &Open| open.operation == operation;
            self.seats.iter().flatten().any(same)
        };
        match operation {
            BATCH if !open(READ) && !open(WRITE) => {
                self.seats[..READS].iter().position(Option::is_none)
            }
            READ if !open(BATCH) && !open(WRITE) => {
                self.seats[..READS].iter().position(Option::is_none)
            }
            WRITE if self.idle() => Some(WRITER),
            _ => None,
        }
    }
    /// The request `seat` names, while it is open.
    fn find(&self, seat: Seat) -> Option<Open> {
        let open = self.seats.get(seat.index).copied().flatten();
        open.filter(|open| open.id == seat.id)
    }
}

/// The open write's place in its data. It is as new whenever no write is
/// open.
struct Feed {
    /// The sequence of the cell `feed` takes next.
    next: u64,
    /// The cells below this one are in a FEED the port pushed.
    pushed: u64,
    /// The cells below this one gave their slots back.
    freed: u64,
    /// The Agent's count of the write's retries, as the port last saw it.
    pass: u32,
    /// The cell a retry goes on from, until `answer` returns it.
    retry: Option<u64>,
    /// The slot of each cell from `freed` to `next`, at its sequence modulo
    /// the window, as the seat's feed lists them.
    slots: [u16; SEAT_FEED],
}
impl Feed {
    const fn new() -> Self {
        Self {
            next: 0,
            pushed: 0,
            freed: 0,
            pass: 0,
            retry: None,
            slots: [0; SEAT_FEED],
        }
    }
    /// Gives back the slots of the cells below `end` that the port still
    /// holds.
    fn release(&mut self, pool: &Pool, end: u64) {
        let mut slots = [0; SEAT_FEED];
        let mut count = 0;
        // The port holds a window of cells at most.
        for sequence in self.freed..end.min(self.next) {
            slots[count] = self.slots[(sequence % WINDOW) as usize];
            count += 1;
        }
        pool.give(&slots[..count]);
        self.freed = self.freed.max(end.min(self.next));
    }
}

/// What a look at the open write's seat found.
enum Turn {
    /// The write goes on, and the Agent took the cells below this one.
    On(u64),
    /// The server found a window bad: the write goes on from this cell.
    Retry(u64),
    /// The write ended.
    Done,
}

/// The cells of a request's data, or None for a READ longer than a seat
/// lists slots for.
fn span(request: &cell::Request) -> Option<u64> {
    match request.operation {
        BATCH => Some(
            request
                .entries()
                .iter()
                .map(|entry| cell::cells(u64::from(entry.length)))
                .sum(),
        ),
        READ => Some(cell::cells(request.length)).filter(|&cells| cells <= SEAT_SLOTS as u64),
        _ => Some(1 + cell::cells(request.length)),
    }
}

/// The errno a nonzero status word carries.
fn errno(status: u32) -> c_int {
    c_int::try_from(status).unwrap_or(libc::EIO)
}

/// The slab of the lane's link as the extension maps it: for reading only,
/// from the descriptor the Agent passed (slab.rs).
struct LinkSlab {
    base: NonNull<u8>,
    bytes: usize,
    /// The slots of the port's region's length that the slab holds.
    slots: usize,
    /// The end of the Agent's pipe that came with the slab's descriptor,
    /// closed after the mapping is gone and not before: the Agent posts
    /// receives again in the slots this lane held once its own end reads
    /// the end of the stream (link_client.rs, `Passed`).
    _held: OwnedFd,
}
// SAFETY: a read-only mapping that is the port's own until it drops.
unsafe impl Send for LinkSlab {}
// SAFETY: as above.
unsafe impl Sync for LinkSlab {}
impl Drop for LinkSlab {
    fn drop(&mut self) {
        // SAFETY: the mapping `take_slab` made, of exactly `bytes`; no
        // operation that reads a cell outlives its port.
        unsafe { libc::munmap(self.base.as_ptr().cast(), self.bytes) };
    }
}

pub(crate) struct Port {
    region: Region,
    /// The slab of the lane's link, once the handshake took its descriptor:
    /// where the cells of the lane's reads are (region.rs, "Handing a cell
    /// over").
    link: Option<LinkSlab>,
    /// A leaf lock, held for no wait.
    book: Mutex<Book>,
    /// One for each read seat, held for the whole of a call on the seat.
    reads: [Mutex<()>; READS],
    /// The write seat's, held for the whole of a call on the seat.
    feed: Mutex<Feed>,
    /// Zero, or what ended the port, which every later call returns.
    failed: AtomicI32,
    /// The clock read just before the port's latest push, in seconds, as
    /// the bits of a float: 0 before the first.
    active: AtomicU64,
    /// The extension's end of the folder's bell, which the Agent passed with
    /// the server's Accepted (handshake.rs), or None: a datagram to it ends
    /// the wait of the Agent's link's thread.
    bell: Option<OwnedFd>,
}
impl Port {
    /// Maps the region `name`, which the Agent said is `bytes` long, with
    /// the checks of `Region::open` and its errors. EPROTO too for a region
    /// whose slots hold no cell.
    pub(crate) fn map(name: &CStr, bytes: usize) -> Result<Self, c_int> {
        let region = Region::open(name, bytes)?;
        if region.slot_bytes() < CELL {
            return Err(libc::EPROTO);
        }
        Ok(Self {
            region,
            link: None,
            book: Mutex::new(Book {
                seats: [None; SEATS],
                last: 0,
            }),
            reads: [Mutex::new(()), Mutex::new(())],
            feed: Mutex::new(Feed::new()),
            failed: AtomicI32::new(0),
            active: AtomicU64::new(0),
            bell: None,
        })
    }
    /// Maps the slab of the lane's link from `descriptor`, for reading
    /// only, before the port's first request, and keeps `held`, the end of
    /// the Agent's pipe that came with it, until the mapping is gone. The
    /// slab is this user's shared memory object, of whole slots of the
    /// region's length: EACCES and EPROTO otherwise, else the errno of the
    /// step that failed.
    pub(crate) fn take_slab(&mut self, descriptor: OwnedFd, held: OwnedFd) -> Result<(), c_int> {
        use std::os::fd::AsRawFd;
        let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: a live descriptor and a writable stat record.
        if unsafe { libc::fstat(descriptor.as_raw_fd(), metadata.as_mut_ptr()) } != 0 {
            return Err(errno::errno().0);
        }
        // SAFETY: fstat succeeded and initialized the record.
        let metadata = unsafe { metadata.assume_init() };
        // SAFETY: a plain query of this process's effective user.
        if metadata.st_uid != unsafe { libc::geteuid() } {
            return Err(libc::EACCES);
        }
        let slot = self.region.slot_bytes();
        let bytes = usize::try_from(metadata.st_size).unwrap_or(0);
        if bytes < slot || bytes > isize::MAX as usize {
            return Err(libc::EPROTO);
        }
        // SAFETY: a live descriptor; the kernel picks the address of a new
        // mapping, and refuses one longer than the object.
        let base = unsafe {
            libc::mmap(
                ptr::null_mut(),
                bytes,
                libc::PROT_READ,
                libc::MAP_SHARED,
                descriptor.as_raw_fd(),
                0,
            )
        };
        if base == libc::MAP_FAILED {
            return Err(errno::errno().0);
        }
        self.link = Some(LinkSlab {
            base: NonNull::new(base.cast()).expect("a successful mmap is never at address zero"),
            bytes,
            slots: bytes / slot,
            _held: held,
        });
        Ok(())
    }
    /// Where the cell is that the Agent verified for slab slot `slot`: in
    /// the slab of the lane's link, header first, as the Agent's table of
    /// cells says. None for a slot the Agent handed no cell for, for a
    /// cell outside the slab, and for a port that mapped none. The caller
    /// asks only for a cell a seat's `ready` counts, and reads it only
    /// until it lists the slot for another cell.
    pub(crate) fn cell(&self, slot: u16) -> Option<*const u8> {
        let link = self.link.as_ref()?;
        let at = self.region.handed(slot)? as usize;
        // SAFETY: a whole slot within the mapping.
        (at < link.slots).then(|| unsafe {
            link.base
                .as_ptr()
                .add(at * self.region.slot_bytes())
                .cast_const()
        })
    }
    /// Takes the folder's bell, before the port's first request, and sends
    /// the datagram that tells the Agent's link that the extension holds
    /// it. A send that fails leaves the bell unconfirmed, as a bell that
    /// never reached the extension is.
    pub(crate) fn take_bell(&mut self, bell: OwnedFd) {
        let _ = rustix::net::send(&bell, &[0], BELL);
        self.bell = Some(bell);
    }
    /// Rings the folder's bell after a push, once for each wait of the
    /// Agent's link's thread that a push finds (`Region::rings`): a push
    /// while the thread polls sends nothing. A bell that is full, or whose
    /// Agent's end is gone, ends nothing more by ringing, so the send's
    /// result is not looked at.
    fn ring(&self) {
        if let Some(bell) = &self.bell
            && self.region.rings()
        {
            let _ = rustix::net::send(bell, &[0], BELL);
        }
    }
    /// Where the region's slab starts, for the pool its reader keeps over
    /// it: `slots()` slots of `slot_bytes()`. It lives as long as the port.
    pub(crate) fn slab(&self) -> *mut u8 {
        self.region.slab()
    }
    /// The slab's slots.
    pub(crate) fn slots(&self) -> u16 {
        self.region.slots()
    }
    /// The length of each slot, at least a cell's.
    pub(crate) fn slot_bytes(&self) -> usize {
        self.region.slot_bytes()
    }
    /// The channel the Agent bound to the region: 0 before it bound one.
    pub(crate) fn channel(&self) -> u32 {
        self.region.channel()
    }
    /// The region's state as the Agent wrote it, a `TLRegionState`.
    pub(crate) fn state(&self) -> u32 {
        self.region.state()
    }
    /// Whether the Agent no longer serves the region because the lane lost
    /// its transport: the link retired (lost), the Agent stopped serving
    /// the lane's channel for the extension's own doing (failed), or it let
    /// the folder go (detached). A region that is pending or attached is
    /// not lost, and neither is one the Agent faulted: the link is up, and
    /// the lane's session ends for the server's fault.
    pub(crate) fn lost(&self) -> bool {
        !matches!(
            self.state(),
            region::TLRegionStatePending
                | region::TLRegionStateAttached
                | region::TLRegionStateFaulted
        )
    }
    /// Whether the lane may have gone idle: no request is open, and the
    /// port pushed nothing for longer than the doorbell interval, or ever.
    /// The caller then rings the doorbell over TLS before its next OPEN:
    /// the Agent's lane thread and the server past their keep-warm sleep
    /// until one passes. The port's clock is the read taken before a push,
    /// which the Agent's post of the cells follows.
    pub(crate) fn quiet(&self) -> bool {
        let idle = self.book().idle();
        idle && queue::monotonic() - f64::from_bits(self.active.load(Relaxed)) > DOORBELL
    }
    /// The primary volume also publishes kernel read hints here.
    pub(crate) fn region(&self) -> &Region {
        &self.region
    }
    /// Zero, or what ended the port, once a call returned it. A request that
    /// failed on a port that goes on is closed, and its slots are its
    /// caller's again. A port that ended gives no slot back, and neither
    /// does its caller: the Agent may still write the slots of a request it
    /// was never told to stop.
    pub(crate) fn ended(&self) -> c_int {
        self.failed.load(Relaxed)
    }
    /// Waits until the Agent bound a channel to the region, which the
    /// region's state says, or until `deadline` on the raw monotonic clock:
    /// the last step of the handshake of the lane that mapped the region,
    /// before it opens anything. The Agent wakes every seat's sleeper when
    /// it stores the state, and nothing else sleeps on a seat before the
    /// port's first OPEN. ETIMEDOUT past the deadline. Any other error is
    /// the errno the Agent stored for a region it failed, lost, faulted or
    /// let go, which says why no channel is bound: ECONNRESET for a lost
    /// one with none, and EIO for any other. Either ended the port.
    pub(crate) fn attached(&self, deadline: f64) -> Result<(), c_int> {
        loop {
            // Loaded ahead of the state: a store the look missed ends the
            // sleep.
            let seen = self.region.event(0);
            let failed = self.failed.load(Relaxed);
            match self.service() {
                (region::TLRegionStateAttached | region::TLRegionStatePending, _)
                    if failed != 0 =>
                {
                    return Err(failed);
                }
                (region::TLRegionStateAttached, _) => return Ok(()),
                (region::TLRegionStatePending, _) => {}
                // The Agent's last word on the region, which stays: what a
                // request on the port would fail with is `over`'s.
                (state, code) => {
                    self.over(state, code);
                    return Err(code);
                }
            }
            if queue::monotonic() >= deadline {
                return Err(self.fail(libc::ETIMEDOUT));
            }
            if let Err(code) = self.region.await_event(0, seen, SLICE) {
                return Err(self.fail(code));
            }
        }
    }

    fn book(&self) -> MutexGuard<'_, Book> {
        self.book.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Ends the port with `code`, unless something already ended it.
    fn fail(&self, code: c_int) -> c_int {
        match self.failed.compare_exchange(0, code, Relaxed, Relaxed) {
            Ok(_) => code,
            Err(failed) => failed,
        }
    }
    /// The region's state, and the errno the Agent stored with one in
    /// which it no longer serves the region: ECONNRESET for a lost region
    /// with none, and EIO for any other.
    fn service(&self) -> (u32, c_int) {
        // The state first: the Agent stores the errno before it.
        let state = self.region.state();
        let lost = state == region::TLRegionStateLost;
        let unnamed = if lost { libc::ECONNRESET } else { libc::EIO };
        let code = match c_int::try_from(self.region.error()) {
            Ok(code) if code > 0 => code,
            _ => unnamed,
        };
        (state, code)
    }
    /// Ends the port for a region the Agent no longer serves, in `state`
    /// with the errno `code`: with the errno of the server's fault for a
    /// region the Agent faulted, and with EIO for a lane that lost its
    /// transport, whatever the Agent's errno for it (the module's
    /// "Failure"). What ended the port.
    fn over(&self, state: u32, code: c_int) -> c_int {
        let faulted = state == region::TLRegionStateFaulted;
        self.fail(if faulted { code } else { libc::EIO })
    }
    /// Whether the port can serve a call: what ended it, what a region the
    /// Agent no longer serves ends it with (`over`), or ENOTCONN before the
    /// Agent bound a channel. A caller asks before it does for a request
    /// what only a port that goes on needs, as ringing the lane's doorbell.
    pub(crate) fn alive(&self) -> Result<(), c_int> {
        let failed = self.failed.load(Relaxed);
        if failed != 0 {
            return Err(failed);
        }
        match self.service() {
            (region::TLRegionStateAttached, _) => Ok(()),
            (region::TLRegionStatePending, _) => Err(libc::ENOTCONN),
            (state, code) => Err(self.over(state, code)),
        }
    }
    /// Pushes one descriptor, with the clock read before it, and rings the
    /// bell if the Agent's link's thread waits.
    fn push(&self, descriptor: Descriptor) -> Result<(), c_int> {
        let stamp = queue::monotonic();
        self.region.push(descriptor)?;
        self.active.store(stamp.to_bits(), Relaxed);
        self.ring();
        Ok(())
    }
    /// Frees a seat whose request the port saw end.
    fn vacate(&self, index: usize) {
        self.book().seats[index] = None;
    }
    /// Sleeps until the seat's count of changes is no longer `seen`, for a
    /// slice at most. A slice that ends with the count unchanged checks the
    /// wait's deadline, which the wait's first slice sets, and the caller's
    /// liveness. A deadline that passed ends the wait, and any other error
    /// ended the port.
    fn pause(
        &self,
        index: usize,
        seen: u32,
        deadline: &mut Option<f64>,
        live: &dyn Fn() -> c_int,
    ) -> Result<(), Stop> {
        let deadline = *deadline.get_or_insert_with(|| {
            queue::monotonic() + crate::links::peer_wait().unwrap_or(verbs::TIMEOUT)
        });
        let code = match self.region.await_event(index, seen, SLICE) {
            Ok(event) if event != seen => return Ok(()),
            Ok(_) if queue::monotonic() >= deadline => return Err(Stop::Deadline),
            Ok(_) => live(),
            Err(code) => code,
        };
        if code == 0 {
            Ok(())
        } else {
            Err(Stop::Ended(self.fail(code)))
        }
    }
    /// Gives up request `id`, which seat `index` has open: pushes its
    /// CANCEL, once the ring has a place for it, as an OPEN waits for one
    /// (`placed`), and waits until the Agent ended the request on the seat.
    /// It waits as a wait does, with a deadline of its own. The caller
    /// holds the seat's lock, and then reads how the request ended: with
    /// ECANCELED, or as it did before the Agent took the CANCEL. A request
    /// that already ended pushes nothing.
    ///
    /// An error ended the port: what ended it before, its `live`'s errno,
    /// or EIO for an Agent that left the ring full or did not answer
    /// within the deadline.
    fn abandon(&self, index: usize, id: u64, live: &dyn Fn() -> c_int) -> Result<(), c_int> {
        // Until the Agent began this request the seat's words are another's.
        let ended = || self.region.serving(index) == id && self.region.flags(index) & DONE != 0;
        self.alive()?;
        if ended() {
            return Ok(());
        }
        let cancel = Descriptor {
            operation: region::TLRegionOperationCancel,
            seat: index as u32,
            id,
            a: 0,
            b: 0,
        };
        // The FEEDs of a write leave two places of the ring to the OPENs
        // behind it, one of which the CANCEL may take: it finds a place, or
        // waits for the Agent to take a descriptor.
        self.placed(live, || {
            self.alive()?;
            self.push(cancel)
        })?;
        let mut deadline = None;
        loop {
            let seen = self.region.event(index);
            self.alive()?;
            if ended() {
                return Ok(());
            }
            match self.pause(index, seen, &mut deadline, live) {
                Ok(()) => {}
                Err(Stop::Deadline) => return Err(self.fail(libc::EIO)),
                Err(Stop::Ended(code)) => return Err(code),
            }
        }
    }
    /// Whether the Agent ended the request on seat `index` for its CANCEL.
    /// The server's own ECANCELED says Refused or carries a response.
    fn abandoned(&self, index: usize) -> bool {
        // Flags that say Done were stored after the status.
        self.region.flags(index) == DONE && self.region.status(index) == CANCELLED
    }
    /// Gives up the read `seat` names at its wait's deadline, and says how
    /// the read ended: ETIMEDOUT for the request the Agent ended for the
    /// CANCEL, which is closed. A read that ended before the Agent took the
    /// CANCEL ended as it did: with every cell ready, which is their count,
    /// and the read stays open for its caller to close, or with its own
    /// refusal or failure, as a look at it finds them.
    fn lapse(&self, seat: Seat, open: &Open, live: &dyn Fn() -> c_int) -> Result<u32, Fault> {
        self.abandon(seat.index, seat.id, live)
            .map_err(Fault::Failed)?;
        if self.abandoned(seat.index) {
            self.vacate(seat.index);
            return Err(Fault::Failed(libc::ETIMEDOUT));
        }
        match self.ready(seat, open)? {
            (ready, true) => Ok(ready),
            // The Agent said the request ended.
            _ => Err(Fault::Failed(self.fail(libc::EPROTO))),
        }
    }
    /// Closes the write the Agent ended for its CANCEL: every slot the port
    /// held is back in `pool`, and the write's seat is free.
    fn drop_write(&self, feed: &mut Feed, pool: &Pool) {
        feed.release(pool, feed.next);
        *feed = Feed::new();
        self.vacate(WRITER);
    }
    /// Gives up the open write at its wait's deadline: ETIMEDOUT for the
    /// write the Agent ended for the CANCEL, which is closed, with every
    /// slot the port held back in `pool`. Ok for a write that ended before
    /// the Agent took the CANCEL, whose answer waits. Any other error ended
    /// the port.
    fn lapse_write(
        &self,
        feed: &mut Feed,
        open: &Open,
        pool: &Pool,
        live: &dyn Fn() -> c_int,
    ) -> Result<(), c_int> {
        self.abandon(WRITER, open.id, live)?;
        if !self.abandoned(WRITER) {
            return Ok(());
        }
        self.drop_write(feed, pool);
        Err(libc::ETIMEDOUT)
    }
    /// Opens the read `request`, a BATCH or a READ, as request `id`: writes
    /// its record and `slots` into a free read seat and pushes its OPEN.
    /// `slots` names a slab slot for each cell of the request, in sequence
    /// order: one for each cell of each entry of a batch, in the entries'
    /// order, or one for each cell of a READ's range. The caller took them
    /// from its pool, and they are the Agent's to write until the request
    /// ends. The request is open on a return of its seat.
    ///
    /// A read stays open until `close`, or until a `wait` or a `look`
    /// returns its refusal or its failure.
    ///
    /// While the ring is full the call waits for a place in it, as `wait`
    /// waits, and calls `live` as `wait` does.
    ///
    /// EINVAL, which opens nothing: a record the codec refuses or a write,
    /// a READ of more cells than a seat lists, an ID of 0 or not above the
    /// port's last, or `slots` that are not one for each cell, each a slot
    /// of the slab and none twice. EBUSY: two batches, a READ or a write
    /// are open, or a READ while anything is. ENOTCONN before the Agent
    /// bound a channel. Any other error is what ended the port: EIO for a
    /// lane that lost its transport, the errno of the fault the Agent
    /// closed the lane's channel for, or the wait's for a place, which is
    /// EIO at its deadline and otherwise what `live` returned.
    pub(crate) fn open(
        &self,
        id: u64,
        request: &cell::Request,
        slots: &[u16],
        live: &dyn Fn() -> c_int,
    ) -> Result<Seat, c_int> {
        if request.operation == WRITE {
            return Err(libc::EINVAL);
        }
        self.placed(live, || self.admit(id, request, slots))
    }
    /// Opens the write `request` as request `id`: writes its record into
    /// the write's seat and pushes its OPEN. The caller then feeds its
    /// cells. A write stays open until `answer` returns its FINAL.
    ///
    /// EINVAL, which opens nothing: a record the codec refuses or a read,
    /// or an ID of 0 or not above the port's last. EBUSY while anything is
    /// open. The wait for a place in the ring, ENOTCONN and any other
    /// error as `open`.
    pub(crate) fn open_write(
        &self,
        id: u64,
        request: &cell::Request,
        live: &dyn Fn() -> c_int,
    ) -> Result<Seat, c_int> {
        if request.operation != WRITE {
            return Err(libc::EINVAL);
        }
        self.placed(live, || self.admit(id, request, &[]))
    }
    /// Opens with `open` once the ring has a place for the OPEN, or pushes
    /// a CANCEL with it the same way. A ring that is full holds what the
    /// Agent has yet to take, so the wait is for the Agent's count of the
    /// descriptors it took to move: it looks at the count every LOOK, and
    /// after each SLICE in which the count stood it checks the wait's
    /// deadline, 10 s from the first, and the caller's liveness, as `pause`
    /// does for a seat. An error of the wait ended the port, and nothing
    /// is open or pushed.
    fn placed<T>(
        &self,
        live: &dyn Fn() -> c_int,
        open: impl Fn() -> Result<T, c_int>,
    ) -> Result<T, c_int> {
        let taken = self.region.taken();
        let mut deadline = None;
        loop {
            // Loaded ahead of the push: a descriptor the Agent takes after
            // this ends the wait below.
            let seen = taken.load(Acquire);
            match open() {
                Err(libc::EAGAIN) => {}
                opened => return opened,
            }
            let deadline = *deadline.get_or_insert_with(|| {
                queue::monotonic() + crate::links::peer_wait().unwrap_or(verbs::TIMEOUT)
            });
            let mut slice = Instant::now();
            loop {
                let code = match region::wait(taken, seen, LOOK) {
                    Ok(now) if now != seen => break,
                    Ok(_) if slice.elapsed() < SLICE => continue,
                    Ok(_) if queue::monotonic() >= deadline => libc::EIO,
                    Ok(_) => live(),
                    Err(code) => code,
                };
                if code != 0 {
                    return Err(self.fail(code));
                }
                slice = Instant::now();
            }
        }
    }
    fn admit(&self, id: u64, request: &cell::Request, slots: &[u16]) -> Result<Seat, c_int> {
        self.alive()?;
        let mut record = [0; REQUEST];
        cell::encode_request(request, &mut record);
        let (request, total) = cell::request(&record)
            .and_then(|request| span(&request).map(|total| (request, total)))
            .ok_or(libc::EINVAL)?;
        let listed = if request.operation == WRITE { 0 } else { total };
        if id == 0 || slots.len() as u64 != listed {
            return Err(libc::EINVAL);
        }
        // One bit for each slot a region can hold (at most `TLRegionSlots`).
        const SEEN_WORDS: usize = (region::TLRegionSlots as usize).div_ceil(64);
        const _: () = assert!(SEEN_WORDS * 64 >= region::TLRegionSlots as usize);
        let limit = self.region.slots();
        let mut seen = [0_u64; SEEN_WORDS];
        for &slot in slots {
            let word = slot as usize / 64;
            let bit = 1_u64 << (slot % 64);
            if slot >= limit || word >= SEEN_WORDS || seen[word] & bit != 0 {
                return Err(libc::EINVAL);
            }
            seen[word] |= bit;
        }
        let mut book = self.book();
        if id <= book.last {
            return Err(libc::EINVAL);
        }
        let index = book.room(request.operation).ok_or(libc::EBUSY)?;
        // The seat is free: the Agent reads nothing of it before the OPEN.
        self.region.put_request(index, &record);
        self.region.put_slots(index, slots);
        self.push(Descriptor {
            operation: region::TLRegionOperationOpen,
            seat: index as u32,
            id,
            a: listed,
            // The time of the push, by the clock the Agent reads too: it
            // times how long the OPEN waits in the ring, and nothing else.
            b: crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW),
        })?;
        book.last = id;
        book.seats[index] = Some(Open {
            id,
            operation: request.operation,
            total,
        });
        Ok(Seat { index, id })
    }

    /// Enters a call on the open read `seat` names: its seat's lock and its
    /// record. EINVAL for a seat that is not that open read's.
    fn reader(&self, seat: Seat) -> Result<(MutexGuard<'_, ()>, Open), c_int> {
        let lock = self.reads.get(seat.index).ok_or(libc::EINVAL)?;
        let turn = lock.lock().unwrap_or_else(PoisonError::into_inner);
        self.alive()?;
        let open = self.book().find(seat).ok_or(libc::EINVAL)?;
        Ok((turn, open))
    }
    /// One look at the open read: how many of its cells are ready, in
    /// order, and whether it ended with all of them. A refusal and a
    /// failure free the seat.
    fn ready(&self, seat: Seat, open: &Open) -> Result<(u32, bool), Fault> {
        self.alive().map_err(Fault::Failed)?;
        let index = seat.index;
        // Until the Agent began this request the seat's words are another's.
        if self.region.serving(index) != seat.id {
            return Ok((0, false));
        }
        // Flags that say Done were stored after the count and the status.
        let flags = self.region.flags(index);
        let ready = self.region.get(index, Word::Ready);
        let total = open.total as u32;
        let unknown = || Fault::Failed(self.fail(libc::EPROTO));
        if flags & DONE == 0 {
            return if ready <= total {
                Ok((ready, false))
            } else {
                Err(unknown())
            };
        }
        let status = self.region.status(index);
        let refused = flags & REFUSED != 0;
        // A refusal has an errno, and a read that succeeded every cell.
        if status == 0 {
            return if !refused && ready == total {
                Ok((total, true))
            } else {
                Err(unknown())
            };
        }
        self.vacate(index);
        Err(if refused {
            Fault::Refused(errno(status))
        } else {
            Fault::Failed(errno(status))
        })
    }
    /// How many cells of the read are ready, in order: cells 0 to that
    /// count are verified and in the slots the caller listed for them. It
    /// returns once at least `until` are, or once the read ended with all
    /// of them, and at once when that already holds: `until` is at most the
    /// read's cells. While it waits it calls `live` after each slice that
    /// brought no change: 0 to go on, or the errno that ends the wait.
    ///
    /// `Fault::Refused` is the errno of the server's refusal, and the
    /// request is closed. `Fault::Failed` is the errno the Agent failed the
    /// request with, which is closed; ETIMEDOUT for a read the wait gave up
    /// at its deadline, which is closed too, with the port going on; EINVAL
    /// for a seat that is not an open read's or an `until` past the read's
    /// cells; and any other error ended the port: the region's, `live`'s,
    /// and EIO for a CANCEL the Agent did not answer.
    pub(crate) fn wait(
        &self,
        seat: Seat,
        until: u32,
        live: &dyn Fn() -> c_int,
    ) -> Result<u32, Fault> {
        let (_turn, open) = self.reader(seat).map_err(Fault::Failed)?;
        if u64::from(until) > open.total {
            return Err(Fault::Failed(libc::EINVAL));
        }
        let mut deadline = None;
        loop {
            // Loaded ahead of the seat's other words: a change the look
            // missed ends the sleep.
            let seen = self.region.event(seat.index);
            let (ready, done) = self.ready(seat, &open)?;
            if done || ready >= until {
                return Ok(ready);
            }
            match self.pause(seat.index, seen, &mut deadline, live) {
                Ok(()) => {}
                Err(Stop::Ended(code)) => return Err(Fault::Failed(code)),
                // A read that ended with every cell while its CANCEL
                // waited has what the wait waited for.
                Err(Stop::Deadline) => return self.lapse(seat, &open, live),
            }
        }
    }
    /// How many cells of the read are ready now, in order: one look, which
    /// neither sleeps nor checks a deadline nor calls anything of its
    /// caller's. It serves an owner that must not wait. Its faults are
    /// `wait`'s.
    pub(crate) fn look(&self, seat: Seat) -> Result<u32, Fault> {
        let (_turn, open) = self.reader(seat).map_err(Fault::Failed)?;
        self.ready(seat, &open).map(|(ready, _)| ready)
    }
    /// Closes a read that ended, once its caller consumed its cells: the
    /// seat is free for the port's next OPEN, and the slots the read listed
    /// are the caller's again. Zero, or EINVAL for a seat that is not an
    /// open read's, EBUSY for a read that has not ended, which stays open,
    /// or what ended the port. The engines close a read with `end`, which
    /// waits for its end first; only tests close one this way.
    #[cfg(test)]
    pub(crate) fn close(&self, seat: Seat) -> c_int {
        let _turn = match self.reader(seat) {
            Ok((turn, _)) => turn,
            Err(code) => return code,
        };
        let index = seat.index;
        if self.region.serving(index) != seat.id || self.region.flags(index) & DONE == 0 {
            return libc::EBUSY;
        }
        self.vacate(index);
        0
    }
    /// Waits for the read to end with every cell ready, which the Agent
    /// says once its closing ACK is queued, and closes it as `close` does.
    /// It serves a caller that consumed the read's cells as they became
    /// ready: the count of ready cells reaches the read's last cell before
    /// the read ends. It waits as `wait` waits, and its faults are `wait`'s:
    /// a read it gave up at its deadline is ETIMEDOUT, and is closed.
    pub(crate) fn end(&self, seat: Seat, live: &dyn Fn() -> c_int) -> Result<(), Fault> {
        let (_turn, open) = self.reader(seat).map_err(Fault::Failed)?;
        let mut deadline = None;
        loop {
            let seen = self.region.event(seat.index);
            if self.ready(seat, &open)?.1 {
                self.vacate(seat.index);
                return Ok(());
            }
            match self.pause(seat.index, seen, &mut deadline, live) {
                Ok(()) => {}
                Err(Stop::Ended(code)) => return Err(Fault::Failed(code)),
                Err(Stop::Deadline) => {
                    // The Agent ended the read on the seat either way: one
                    // that ended with every cell first is closed as it is
                    // above.
                    self.lapse(seat, &open, live)?;
                    self.vacate(seat.index);
                    return Ok(());
                }
            }
        }
    }
    /// Cancels an open read `seat` names (such as a pre-staged successor READ
    /// that is no longer needed) and closes its seat once the Agent has
    /// finished it. On `Ok(())` the seat is free and the slots listed for it
    /// belong to the caller again; on `Err(code)` the port ended and those
    /// slots stay out of the pool.
    pub(crate) fn cancel(&self, seat: Seat, live: &dyn Fn() -> c_int) -> Result<(), c_int> {
        let (_turn, open) = self.reader(seat)?;
        self.abandon(seat.index, open.id, live)?;
        self.vacate(seat.index);
        Ok(())
    }

    /// Enters a call on the open write `seat` names: its seat's lock, with
    /// the write's place, and its record. EINVAL for a seat that is not
    /// that open write's.
    fn writer(&self, seat: Seat) -> Result<(MutexGuard<'_, Feed>, Open), c_int> {
        if seat.index != WRITER {
            return Err(libc::EINVAL);
        }
        let feed = self.feed.lock().unwrap_or_else(PoisonError::into_inner);
        self.alive()?;
        let open = self.book().find(seat).ok_or(libc::EINVAL)?;
        Ok((feed, open))
    }
    /// One look at the open write's seat. It gives back the slots of the
    /// cells the Agent took, and every slot the port holds once the write
    /// ended or goes on from an earlier cell.
    fn survey(&self, feed: &mut Feed, open: &Open, pool: &Pool) -> Result<Turn, c_int> {
        self.alive()?;
        // Until the Agent began this request the seat's words are another's,
        // and it took no cell.
        if self.region.serving(WRITER) != open.id {
            return Ok(Turn::On(0));
        }
        if self.region.flags(WRITER) & DONE != 0 {
            feed.release(pool, feed.next);
            return Ok(Turn::Done);
        }
        // The Agent stores a retry's cell and its count of taken cells
        // before the pass that tells of them.
        let pass = self.region.get(WRITER, Word::Pass);
        if pass != feed.pass {
            let rewind = u64::from(self.region.get(WRITER, Word::Rewind));
            // The server saw the cell it wants again.
            if rewind >= feed.next {
                return Err(self.fail(libc::EPROTO));
            }
            feed.release(pool, feed.next);
            feed.pass = pass;
            feed.next = rewind;
            feed.pushed = rewind;
            feed.freed = rewind;
            return Ok(Turn::Retry(rewind));
        }
        let taken = u64::from(self.region.get(WRITER, Word::Taken));
        if taken > feed.next {
            return Err(self.fail(libc::EPROTO));
        }
        feed.release(pool, taken);
        Ok(Turn::On(feed.freed))
    }
    /// Pushes the FEED of the cells fed since the last one. A ring with no
    /// place to spare leaves them for the next push, which covers them with
    /// the cells fed until then: a window of cells at most, since the Agent
    /// takes no cell before its FEED.
    fn flush(&self, feed: &mut Feed, id: u64) {
        if feed.pushed == feed.next {
            return;
        }
        let run = Descriptor {
            operation: region::TLRegionOperationFeed,
            seat: WRITER as u32,
            id,
            a: feed.pushed,
            b: feed.next - feed.pushed,
        };
        // The clock is read before the push, and the bell rung after it,
        // as `push` does.
        let stamp = queue::monotonic();
        if self.region.push_sparing(run, SPARE).is_ok() {
            self.active.store(stamp.to_bits(), Relaxed);
            feed.pushed = feed.next;
            self.ring();
        }
    }
    /// Queues DATA cell `sequence` of the open write for the Agent, which
    /// copies its payload out of `slot` and sends it. The caller took the
    /// slot from `pool` and wrote the payload after the room of a cell's
    /// header, with the length `cell::write_cell` gives the sequence; the
    /// Agent builds the header. The cells are fed in sequence order, from
    /// cell 0 or from the cell of the latest retry. The call waits while
    /// the Agent has a window of cells still to take, as `wait` waits.
    ///
    /// The port owns `slot` from the call on, whatever it returns, but a
    /// slot the slab has not, which is EINVAL. It gives a fed cell's slot
    /// back to `pool` once the Agent took the cell, in a later call on the
    /// write. Ok(true) once the cell is queued.
    ///
    /// Ok(false) when an answer waits: the write's end or a retry. The
    /// cell is dropped, its slot back in the pool, and the caller feeds no
    /// more before it took the answer with `answer`.
    ///
    /// EINVAL, with the slot back in the pool: the seat is not an open
    /// write's, or `sequence` is not the cell the write is at. ETIMEDOUT,
    /// with the slot and every slot the port held back in the pool: the
    /// wait for the Agent passed its deadline, and the port gave the write
    /// up, which is closed, and goes on. Any other error ended the port.
    pub(crate) fn feed(
        &self,
        seat: Seat,
        sequence: u64,
        slot: u16,
        pool: &Pool,
        live: &dyn Fn() -> c_int,
    ) -> Result<bool, c_int> {
        if slot >= self.region.slots() {
            return Err(libc::EINVAL);
        }
        let fed = self.queue(seat, sequence, slot, pool, live);
        // A port that ended gives nothing back.
        if fed != Ok(true) && self.failed.load(Relaxed) == 0 {
            pool.give(&[slot]);
        }
        fed
    }
    fn queue(
        &self,
        seat: Seat,
        sequence: u64,
        slot: u16,
        pool: &Pool,
        live: &dyn Fn() -> c_int,
    ) -> Result<bool, c_int> {
        let (mut feed, open) = self.writer(seat)?;
        if feed.retry.is_some() {
            return Ok(false);
        }
        if sequence != feed.next || sequence >= open.total {
            return Err(libc::EINVAL);
        }
        let mut deadline = None;
        loop {
            let seen = self.region.event(WRITER);
            match self.survey(&mut feed, &open, pool)? {
                Turn::Done => return Ok(false),
                Turn::Retry(next) => {
                    feed.retry = Some(next);
                    return Ok(false);
                }
                // The cell's place in the seat's feed is free.
                Turn::On(taken) if sequence < taken + WINDOW => break,
                Turn::On(_) => {}
            }
            // The Agent takes no cell it was not told of.
            self.flush(&mut feed, open.id);
            match self.pause(WRITER, seen, &mut deadline, live) {
                Ok(()) => {}
                Err(Stop::Ended(code)) => return Err(code),
                // A write that ended before the Agent took the CANCEL has
                // its answer waiting, which the next look finds.
                Err(Stop::Deadline) => self.lapse_write(&mut feed, &open, pool, live)?,
            }
        }
        self.region.put_feed(WRITER, sequence, slot);
        feed.slots[(sequence % WINDOW) as usize] = slot;
        feed.next += 1;
        self.flush(&mut feed, open.id);
        Ok(true)
    }
    /// The next answer to the open write: a retry, as an ACK with EBADMSG
    /// and the cell the write goes on from, or the FINAL. After a retry the
    /// caller prepares the cells again from that cell and feeds them; every
    /// slot the port held is back in `pool`. Taking the FINAL closes the
    /// write and frees its seat, with every slot the port held back in
    /// `pool`. With `wait` it waits for an answer, as `wait` waits. Without,
    /// it looks once and returns None when there is none.
    ///
    /// EINVAL for a seat that is not an open write's. ETIMEDOUT for a write
    /// the wait gave up at its deadline: the write is closed, every slot
    /// the port held is back in `pool`, and the port goes on. Any other
    /// error ended the port.
    pub(crate) fn answer(
        &self,
        seat: Seat,
        wait: bool,
        pool: &Pool,
        live: &dyn Fn() -> c_int,
    ) -> Result<Option<Answer>, c_int> {
        let (mut feed, open) = self.writer(seat)?;
        let retry = |next| Answer::Ack {
            next,
            status: RETRY,
        };
        if let Some(next) = feed.retry.take() {
            return Ok(Some(retry(next)));
        }
        let mut deadline = None;
        loop {
            let seen = self.region.event(WRITER);
            match self.survey(&mut feed, &open, pool)? {
                Turn::Done => break,
                Turn::Retry(next) => return Ok(Some(retry(next))),
                Turn::On(_) => {}
            }
            self.flush(&mut feed, open.id);
            if !wait {
                return Ok(None);
            }
            match self.pause(WRITER, seen, &mut deadline, live) {
                Ok(()) => {}
                Err(Stop::Ended(code)) => return Err(code),
                // A write that ended before the Agent took the CANCEL has
                // its FINAL waiting, which the next look finds.
                Err(Stop::Deadline) => self.lapse_write(&mut feed, &open, pool, live)?,
            }
        }
        // Flags that say Done were stored after the status and the record.
        let flags = self.region.flags(WRITER);
        let last = Answer::Final {
            status: self.region.status(WRITER),
            refused: flags & REFUSED != 0,
            response: (flags & RESPONDED != 0).then(|| self.region.response(WRITER)),
        };
        *feed = Feed::new();
        self.vacate(WRITER);
        Ok(Some(last))
    }
}

#[cfg(test)]
#[path = "port_tests.rs"]
mod tests;
