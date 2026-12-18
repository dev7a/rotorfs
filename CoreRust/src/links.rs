//! The links of this process. A link is one proved queue pair to a peer Mac
//! with everything that goes with it: the resources of the queue pair, its
//! fence, its link watch, the lane that runs it (cells/lane.rs) and the one
//! thread that turns the lane. The registry holds the links that are up, by
//! who the peer is and which route the queue pair takes, so that a folder's
//! session can find the link its hello names and open a channel on it.
//!
//! A link starts when the call that asked the registry for it adopts a
//! proved queue pair from the thread that proved it (`Attempt::adopt`,
//! `Answering::adopt`), and from then on only the link's thread posts on the
//! queue pair, polls its completion queues or touches its lane. Every other
//! thread reaches the link through its `Handle`: `attach` and `detach` are
//! requests the link's thread applies between two turns, and `wake` ends
//! its nap or its sleep.
//!
//! The link's thread loops on the lane's turn, which never waits:
//!
//! - It polls for the keep-warm time after any cell that landed, SEND that
//!   completed, request or wake, and after any turn naps through the wire
//!   time of its own SENDs as a lane's wait does (pace.rs), and through
//!   that of the peer's cells that come before one a channel waits for.
//! - Then, with no SEND in flight, it sleeps in slices, with one turn after
//!   each slice in case a peer's cell came without a wake. A completion
//!   queue has no completion channel, so a thread that gives a channel
//!   cells to queue, or that reads a peer's doorbell, calls `wake`.
//! - A cell that lands while the thread naps or sleeps waits for its end.
//!   So while a channel says it must take a cell at once (`Channel::need`)
//!   the thread polls, and neither naps nor sleeps, and while a channel
//!   expects a cell of the peer's (`Channel::busy`) it does not sleep
//!   (`Lane::pace`). While a channel listens for a cell that may land at
//!   any moment, a served session's next REQUEST, the thread naps toward
//!   the link's other targets for pace.rs's LISTENING at most, polls when
//!   there are none, and does not sleep: it sleeps only when the pace is
//!   open.
//! - It naps and sleeps on the handle's queue (`pace::Waiter`), and only
//!   while the handle's word reads what it last saw. A wake adds to the
//!   word and rings the queue while the thread waits, so it ends a nap at
//!   once, as it ends a sleep.
//! - The queue also watches the bell of each mounted folder whose
//!   extension holds one (link_client.rs, region.rs). Before each nap or
//!   sleep the thread arms every channel under the wait's number
//!   (`Channel::arm`), and a channel whose peer has already handed it
//!   something keeps the thread from waiting. A push during the wait rings
//!   the folder's bell, which ends it, and after the wait the thread
//!   disarms the channels and reads each bell that rang (`Channel::rung`).
//!   Until a bell's first datagram has come, the thread also reads it on
//!   the turns that read the clock (`Channel::listen`).
//! - Before each sleep, and once per CHECK_POLLS turns, it checks what a
//!   turn cannot show an idle link: the fence, which the link watch sets,
//!   and the queue pair's error state.
//! - The same check ends what is owed something and gets nothing, each at
//!   its own level. A channel that expects a cell from the peer
//!   (`Channel::busy`) and for which none landed for the stall time is
//!   closed alone, with ETIMEDOUT (`Lane::stalled`): the silence may be
//!   one folder's, whose extension stopped feeding a write or whose
//!   session went quiet, and the link's other channels are not owed that
//!   cell. A channel that waits for its own side is owed nothing, however
//!   long it waits. The link itself retires when the peer stopped taking
//!   its cells: cells of the link wait or are in flight, and no SEND
//!   completed for the stall time. Without the two a peer that went quiet
//!   would keep a request, or the link and every request on it, for ever.
//!   A link nothing was attached to for the stall time after its adoption
//!   retires as well.
//! - At most once a second while it is busy, and before it sleeps, it
//!   writes what it counted of its turns, naps, sleeps and wakes to the
//!   unified log (`Runner::report`).
//!
//! A link retires on any error of its lane, on a failed check, when a
//! thread asks (`Handle::retire`), and when the last channel attached to it
//! is detached: a link does not outlive its channels. Retiring ends every
//! open channel as lost (`Channel::end`), fences the queue pair, and takes
//! the link out of the registry, so a new link for the same peer and route
//! can be adopted at once.
//!
//! A folder that is about to open a channel holds its link meanwhile
//! (`Handle::hold`): its place on the link exists before the number of its
//! channel is known (link_client.rs), and the link must not go in between
//! because another folder's channel, the last one open, was detached. A link
//! that is held does not retire for want of a channel. The holder gives the
//! hold back when it lets its place go (`Handle::leave`), with its channel if
//! it opened one, and the link retires then if that left it with no channel
//! and no hold. A hold never keeps a link whose lane failed, and the hold of
//! a link nothing was ever attached to, once given back, leaves the link as
//! new.
//!
//! Two Macs keep one link over a route, whichever of them made it, and it
//! carries both directions: the channels of the sessions this process
//! serves, and those of the folders it mounts from the peer. The link of a
//! key is made by a link hello and by nothing else: this process's own
//! (link_client.rs, `Attempt::adopt`) or the peer's, which a share of this
//! process answers (server/connection.rs, `Answering::adopt`). One link is
//! up under a key at most. It is found by its key alone, by `ensure` for a
//! folder this process mounts and by `route` for a probe, and by its key
//! and the ID its server drew, which an attaching hello names
//! (`Registry::find`), for a session this process serves.
//!
//! Either end of a link opens channels on it, each for the requests it
//! serves, and a channel has one number at both ends. The end with the
//! lower GID draws odd numbers and the other even ones (`first_channel`),
//! so the two never draw the same number, and the end that did not draw a
//! number opens its channel under the number the other end tells it
//! (`Handle::attach_as`). A link retires when the last of its channels, of
//! either kind, is detached and nothing holds it.
//!
//! A queue pair is scarce, so every path asks the registry before it
//! creates one. Under a key the registry knows, besides the link that is
//! up, this process's own call that makes the link (`ensure`) and the link
//! hello of the peer that a connection of this process answers (`answer`):
//!
//! - `ensure` returns the key's link when it is up. While a hello of the
//!   peer is answered it waits for that one's link. Otherwise it makes the
//!   link, one call at a time: the others wait for it. Each call has its
//!   caller's own stop and deadline (`Limit`), which end its own waits and
//!   no other call's: a call that waited for one whose own limit ended it
//!   asks again, and may make the link itself.
//! - A link hello of the peer that arrives while this process's own is in
//!   flight is refused with EALREADY by the end with the lower GID, whose
//!   own hello goes on. The end with the higher GID answers it, and its own
//!   call gives way: it sends no hello if it has sent none, and it waits
//!   for the link the peer brings.
//! - A call whose hello the peer refused with EALREADY waits for the link
//!   the peer brings, for the stall time or until its own deadline, and
//!   fails with ETIMEDOUT when none comes.
//! - A link hello of the peer that arrives for a key whose link is up means
//!   that the peer lost its end: every link under the key retires before
//!   the hello's queue pair is created. A hello of this process's own that
//!   the peer answers means the same of the key's link, if this process
//!   still has it up (`Attempt::accepted`). Whichever end answers a hello
//!   holds no other link of its key, so the two ends agree on the one link
//!   the hello makes.
//!
//! So when both ends ask at once, one link results, and neither end
//! creates a queue pair for an attempt that is refused or gives way. The
//! end with the lower GID makes the link when the two hellos cross. When
//! the higher end's hello arrives only once the lower end's link is up, it
//! is answered as any hello over a link that is up, and the link it makes
//! replaces the first at both ends. A link with no channel has given its
//! queue pair up when its retirement returns, so in none of these orders
//! does an end have two queue pairs alive.
//!
//! The slab outlives every thread that uses it. The pool of the link's slab is
//! shared (`Handle::pool`), and a channel's owner reads and writes slots on
//! its own threads, so the thread keeps the queue pair's resources until
//! every channel that was attached has been detached: a detach says that
//! nothing of that channel uses the pool any more. Then the thread ends the
//! link watch, destroys the resources as a connection's teardown does
//! (resources::retire), gives the lane's slots back, and ends. The detach
//! that let it go returns only then.
//!
//! Three kinds of lock, all leaves: the registry's state, the result of
//! each call that makes a link, and each handle's desk of requests and
//! answers. None is held while another is taken, across a turn, a sleep,
//! the creation of a queue pair or a call of the host, or while a channel
//! is called. A wait on the registry's condition gives its lock up.
use crate::{
    cells::{
        self,
        lane::{Channel, Hold, Lane, Pace},
        pool::Pool,
    },
    endpoint,
    fence::Fence,
    link_watch, oslog, pace, protocol, queue, region, resources, verbs,
};
use std::{
    collections::BTreeSet,
    ffi::{CStr, CString, c_int},
    mem,
    os::fd::{BorrowedFd, OwnedFd},
    ptr,
    sync::{
        Arc, Condvar, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicI32, AtomicU8, AtomicU32, AtomicU64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

/// What bounds one call of `Registry::ensure` besides the registry's own
/// times: its caller's stop and its caller's deadline. Both are the call's
/// own. They end its waits, and the waits of no other call for the key.
#[derive(Clone, Copy)]
pub(crate) struct Limit<'a> {
    /// Nonzero once the caller wants the call to end: its waits then fail
    /// with EINTR, each within a slice of the registry.
    pub(crate) stop: &'a AtomicI32,
    /// The time of the registry's clock, in seconds, at which the call's
    /// waits fail with ETIMEDOUT. Infinite for a call with no deadline.
    pub(crate) deadline: f64,
}
impl Limit<'_> {
    /// EINTR for a caller that wants its call to end, and ETIMEDOUT at its
    /// deadline, `now` being a time of the registry's clock.
    fn check(&self, now: f64) -> Result<(), c_int> {
        if self.stop.load(Ordering::SeqCst) != 0 {
            Err(libc::EINTR)
        } else if now >= self.deadline {
            Err(libc::ETIMEDOUT)
        } else {
            Ok(())
        }
    }
}

const CELL: u32 = protocol::TLShareCellBytes as u32;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// The slots of a link's slab: one pool for the channels of both kinds, and
/// the same at both ends of a link, whichever end made it.
///
/// | Part | Slots |
/// | --- | ---: |
/// | The receives the link keeps posted | 60 |
/// | A SEND depth in flight, of any channel | 48 |
/// | REQUEST, ACK and FINAL cells of the sessions served | 32 |
/// | Prepared cells of the sessions served: four at their bound of 96 | 384 |
/// | DATA cells of mounted folders' writes that wait: four calls of 12 | 48 |
/// | REQUEST, ACK and CANCEL cells of mounted folders: four of 7 | 28 |
///
/// The first four are a served session's slab (cells/server.rs, 524 slots)
/// and the last two the mounted folders' share (cells/agent_client.rs, 76).
/// The pool is one free list, so the parts are how it is sized and not a
/// partition: a channel that finds no slot waits for one and fails nothing.
pub(crate) const SLOTS: usize = cells::server::SLOTS + cells::agent_client::SLOTS;
const _: () = assert!(SLOTS == 600 && SLOTS <= u16::MAX as usize);
/// The slots a mounted folder adds to its link's slab, as one more extent
/// of the slab's shared memory, registered when the folder's channel opens:
/// one for each slot of the folder's region, which is the most cells the
/// folder's extension holds at a time. The cells of the folder's reads stay
/// in the link's slab, where they landed, and the extension reads them
/// there.
pub(crate) const EXTENT_SLOTS: usize = region::TLRegionSlots as usize;
/// An extent's length.
pub(crate) const EXTENT: usize = EXTENT_SLOTS * SLOT;
// A slot's number is 16 bits, whatever the number of extents.
const _: () = assert!(SLOTS + resources::EXTENTS * EXTENT_SLOTS <= u16::MAX as usize);
/// A link's thread reads its clock once per this many turns.
const WARM_POLLS: u32 = 16;
/// A link's thread checks its link once per this many turns, and before
/// each sleep.
const CHECK_POLLS: u32 = queue::CHECK_POLLS;
const _: () = assert!(CHECK_POLLS.is_multiple_of(WARM_POLLS));
/// The step from a channel number an end draws to the next it draws: each
/// end draws every other number.
const CHANNEL_STEP: u32 = 2;
/// The number of the first channel that the end with the GID `local` draws
/// on a link to the end with the GID `remote`, and so the parity of every
/// number it draws: 1 for the end with the lower GID, 2 for the other. The
/// two ends of a link have two GIDs, so they never draw the same number,
/// and each tells from a number which of them drew it.
pub(crate) fn first_channel(local: &[u8; 16], remote: &[u8; 16]) -> u32 {
    if local < remote { 1 } else { 2 }
}

/// How a registry's links wait.
#[derive(Clone, Copy)]
pub(crate) struct Timing {
    /// How long a link's thread polls after the last thing that happened on
    /// the link, in seconds of `clock`.
    pub(crate) warm: f64,
    /// The longest sleep of a link's thread between two turns.
    pub(crate) slice: Duration,
    /// How long a channel that expects a cell may hear none, how long a
    /// link's cells may wait with no SEND completed, how long a new link
    /// may have no channel, and how long a call of `ensure` waits for the
    /// link its peer brings, in seconds of `clock`.
    pub(crate) stall: f64,
    /// The clock of the two, in seconds.
    pub(crate) clock: fn() -> f64,
}
/// The waits of the process's links: the keep-warm time a share server's
/// lane has, slices of 250 ms, and 10 s of silence.
const PRODUCT: Timing = Timing {
    warm: protocol::TLShareUplinkKeepWarmMilliseconds as f64 / 1000.,
    slice: Duration::from_millis(250),
    stall: 10.,
    clock: queue::monotonic,
};

/// What a link's thread counts of its turns and waits, from its adoption
/// on, for the line it writes to the unified log (`Runner::report`). Counts
/// and nanoseconds only.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Profile {
    /// The lane's turns that returned Ok, the cells they found landed and
    /// the SENDs they found completed.
    pub(crate) turns: u64,
    pub(crate) landed: u64,
    pub(crate) completed: u64,
    /// The changes of the handle's word the thread saw: a request or a wake
    /// came, one or more.
    pub(crate) wakes: u64,
    /// The naps through the wire time of the link's SENDs and of the peer's
    /// cells (pace.rs, `Lane::pace`) and their time; how late the timer was
    /// for those it ended, in all, at most since the link's previous line
    /// (`written`), and how many it ended more than LATE_NS late; how many
    /// a wake of this process ended; and how many the bell of a folder's
    /// extension ended.
    pub(crate) naps: u64,
    pub(crate) nap_ns: u64,
    pub(crate) nap_late_ns: u64,
    pub(crate) nap_late_line_max_ns: u64,
    pub(crate) naps_late_100us: u64,
    pub(crate) naps_woken: u64,
    pub(crate) naps_rung: u64,
    /// Of those, the naps taken while a channel listened beside another
    /// target (`Pace::Capped`), each pace.rs's LISTENING at most, and
    /// their time.
    pub(crate) naps_capped: u64,
    pub(crate) nap_capped_ns: u64,
    /// The turns after which a channel's need held the thread polling
    /// (`Lane::pace`): no nap, and no sleep.
    pub(crate) polls_held: u64,
    /// Those turns by cause (`lane::Hold`). A turn that two causes held
    /// counts under each, so their sum may pass `polls_held`.
    pub(crate) held_listen: u64,
    pub(crate) held_tail: u64,
    pub(crate) held_expects: u64,
    pub(crate) held_starved: u64,
    pub(crate) held_answer: u64,
    pub(crate) held_client: u64,
    /// Those turns with no SEND in flight: the thread polled with nothing
    /// of its own on the wire.
    pub(crate) held_empty: u64,
    /// The sleeps on the handle's queue, and their time.
    pub(crate) sleeps: u64,
    pub(crate) sleep_ns: u64,
    /// The cells the first turn after a nap found landed, in all and at
    /// most: what waited for the thread while it napped.
    pub(crate) backlog_cells: u64,
    pub(crate) backlog_max: u64,
    /// Those of them that waited through a capped nap.
    pub(crate) backlog_capped: u64,
    /// Active time spent executing `Lane::turn`, in nanoseconds.
    pub(crate) turn_active_ns: u64,
    /// Payload CRC verification/generation time on this link thread, in
    /// nanoseconds.
    pub(crate) crc_ns: u64,
}
impl Profile {
    /// The line for the link on RDMA device `device`: its keys, in this
    /// order, are its format, which tools that read the log rely on.
    pub(crate) fn line(&self, device: &str) -> String {
        format!(
            "link_profile cumulative=1 device={device} turns={} landed={} \
             completed={} wakes={} naps={} nap_ns={} nap_late_ns={} \
             nap_late_line_max_ns={} naps_late_100us={} naps_woken={} \
             naps_rung={} naps_capped={} nap_capped_ns={} polls_held={} \
             held_listen={} held_tail={} \
             held_expects={} held_starved={} held_answer={} held_client={} \
             held_empty={} sleeps={} sleep_ns={} backlog_cells={} \
             backlog_max={} backlog_capped={} turn_active_ns={} crc_ns={}",
            self.turns,
            self.landed,
            self.completed,
            self.wakes,
            self.naps,
            self.nap_ns,
            self.nap_late_ns,
            self.nap_late_line_max_ns,
            self.naps_late_100us,
            self.naps_woken,
            self.naps_rung,
            self.naps_capped,
            self.nap_capped_ns,
            self.polls_held,
            self.held_listen,
            self.held_tail,
            self.held_expects,
            self.held_starved,
            self.held_answer,
            self.held_client,
            self.held_empty,
            self.sleeps,
            self.sleep_ns,
            self.backlog_cells,
            self.backlog_max,
            self.backlog_capped,
            self.turn_active_ns,
            self.crc_ns,
        )
    }
    /// Counts a turn after which channels held the thread polling, for the
    /// causes `hold` has, with no SEND in flight when `empty`.
    fn held(&mut self, hold: Hold, empty: bool) {
        self.polls_held += 1;
        let causes = [
            (Hold::LISTEN, &mut self.held_listen),
            (Hold::TAIL, &mut self.held_tail),
            (Hold::EXPECTS, &mut self.held_expects),
            (Hold::STARVED, &mut self.held_starved),
            (Hold::ANSWER, &mut self.held_answer),
            (Hold::CLIENT, &mut self.held_client),
        ];
        for (cause, count) in causes {
            *count += u64::from(hold.has(cause));
        }
        self.held_empty += u64::from(empty);
    }
    /// What only a link that did something moves: an idle link's slices
    /// move its turns and sleeps alone, and write no line.
    fn activity(&self) -> [u64; 4] {
        [self.landed, self.completed, self.wakes, self.naps]
    }
    /// Counts a nap that ended at `end`, as `woke` says. A nap a wake or a
    /// bell ended was early, not late.
    fn napped(&mut self, nap: pace::Nap, woke: pace::Woke, end: Instant) {
        self.naps += 1;
        self.nap_ns += nanoseconds(end.saturating_duration_since(nap.start));
        match woke {
            pace::Woke::Rung => {
                self.naps_woken += 1;
                return;
            }
            pace::Woke::Bell => {
                self.naps_rung += 1;
                return;
            }
            pace::Woke::Timer | pace::Woke::Slice => {}
        }
        let late = nanoseconds(end.saturating_duration_since(nap.until));
        self.nap_late_ns += late;
        self.nap_late_line_max_ns = self.nap_late_line_max_ns.max(late);
        self.naps_late_100us += u64::from(late > LATE_NS);
    }
    /// Counts a nap that a listening channel capped, as `napped` counted
    /// it, which ended at `end`.
    fn capped(&mut self, nap: pace::Nap, end: Instant) {
        self.naps_capped += 1;
        self.nap_capped_ns += nanoseconds(end.saturating_duration_since(nap.start));
    }
    /// The link's line was written: the maxima of a line start again, and
    /// every other count goes on.
    fn written(&mut self) {
        self.nap_late_line_max_ns = 0;
    }
}
/// How late a nap's timer must be to count among the late ones
/// (`naps_late_100us`), in nanoseconds.
const LATE_NS: u64 = 100_000;
/// A duration in nanoseconds, as a count.
fn nanoseconds(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}
/// The second of the raw monotonic clock in which a link last wrote the
/// line of this process's client channels, and the sum of the OPENs and
/// passes that line counted: one line a second at most, whichever link
/// writes it, and none when nothing moved. The counts only grow, so their
/// sum moves when any does.
static CLIENT_SECOND: AtomicU64 = AtomicU64::new(0);
static CLIENT_COUNTED: AtomicU64 = AtomicU64::new(0);

/// Who a link's peer is and which route its queue pair takes: the
/// fingerprint of the certificate the peer's TLS sessions present, and the
/// GIDs of this Mac's end and of the peer's.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Key {
    pub(crate) fingerprint: [u8; 64],
    pub(crate) local: [u8; 16],
    pub(crate) remote: [u8; 16],
}

/// Which call adopted a link, for the tests that ask. It decides nothing:
/// a link carries channels of both kinds whichever end made it.
#[cfg(test)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Origin {
    /// This process made the link, with a link hello of its own
    /// (`Attempt::adopt`).
    Made,
    /// The peer made the link, with a link hello that a share of this
    /// process answered (`Answering::adopt`).
    Answered,
}

/// What a link owns of its queue pair: the resources, the fence every post
/// on it loads, and the watch that sets the fence when the cable's peer
/// goes. Dropping it ends the watch and destroys the resources.
struct Owned {
    setup: endpoint::Setup,
    fence: Arc<Fence>,
    watch: Option<link_watch::Watched>,
}
// SAFETY: the setup's pointers name the resources of one queue pair, which
// move whole to the thread that holds this and are used by no other.
unsafe impl Send for Owned {}
impl Owned {
    /// Ends the link watch, then destroys the resources as a connection's
    /// teardown does: whether the queue pair is gone. A destructor that
    /// fails leaves its resource and those after it in the process's
    /// retirement list (resources.rs).
    fn destroy(&mut self) -> bool {
        self.watch = None;
        let owner = mem::replace(&mut self.setup.created.owner, ptr::null_mut());
        if owner.is_null() {
            return false;
        }
        // SAFETY: the unique owner creation returned, taken once; the one
        // thread that borrowed its view has stopped using it.
        let retired = resources::retire(*unsafe { Box::from_raw(owner) });
        // Stage 1 is the queue pair's own destructor.
        retired.error == 0 || retired.stage > 1
    }
}
impl Drop for Owned {
    fn drop(&mut self) {
        self.destroy();
    }
}

/// What a thread asks of a link's thread.
enum Request {
    /// Open this channel under the next number the link draws.
    Attach(Box<dyn Channel>),
    /// Open this channel under this number, which the other end drew.
    AttachAs(u32, Box<dyn Channel>),
    Detach(u32),
    /// Give a hold back, and close this channel, if one is named.
    Leave(Option<u32>),
    /// Retire the link with this code. The answer of a link with no channel
    /// waits until its queue pair is destroyed.
    Retire(c_int),
}
/// A request's answer: the channel's number, zero for a request that names
/// none, or why not.
type Answer = Result<u32, c_int>;
/// A handle's requests and their answers.
struct Desk {
    /// The ticket of the next request.
    next: u64,
    /// The requests the link's thread has not taken, by ticket.
    waiting: Vec<(u64, Request)>,
    /// The answers nobody has taken, by ticket.
    answers: Vec<(u64, Answer)>,
    /// The link's thread has ended: nothing takes a request any more.
    gone: bool,
}

/// One link, as every thread but its own sees it.
pub(crate) struct Handle {
    key: Key,
    id: [u8; 16],
    /// The RDMA device of this Mac the link's queue pair is on, when its
    /// adoption knew it.
    device: Option<CString>,
    pool: Arc<Pool>,
    /// A read-only descriptor of the link's slab, which is shared memory
    /// (slab.rs), or none for a slab that is not. It lives as long as the
    /// handle, past the link's own end: an extension that maps the slab
    /// from a duplicate reads cells it was handed until it lets them go.
    slab: Option<OwnedFd>,
    /// Every request and wake adds one, and the link's thread naps or
    /// sleeps only while the word reads what it last saw.
    word: AtomicU32,
    /// What the link's thread waits in, or is about to: AWAKE, NAPPING or
    /// SLEEPING. A wake must ring the waiter while it is not AWAKE.
    asleep: AtomicU8,
    /// The queue the link's thread naps and sleeps on, which a wake rings.
    /// The handle owns it, so no wake rings a queue that was closed.
    waiter: pace::Waiter,
    /// Zero, or what retired the link.
    retired: AtomicI32,
    /// The registry the link is in, whose lock guards `holds`.
    registry: &'static Registry,
    /// The holds on the link (`hold`). It changes only under the registry's
    /// lock, where the link's thread reads it before it retires the link for
    /// want of a channel (`Registry::vacate`).
    holds: AtomicU32,
    /// A leaf lock: its holder calls nothing.
    desk: Mutex<Desk>,
    answered: Condvar,
    /// The turns the link's thread has made.
    #[cfg(test)]
    turns: AtomicU64,
    /// The checks the link's thread has begun (`Runner::check`).
    #[cfg(test)]
    checks: AtomicU64,
    /// The thread's profile as it was at its latest clock turn.
    #[cfg(test)]
    profile: Mutex<Profile>,
    /// The word as the link's thread found it before it waited, with what
    /// it waits in above bit 32 (`marker`); zero while it does not wait.
    #[cfg(test)]
    resting: AtomicU64,
    /// How long a test makes each nap of the link's thread, in nanoseconds
    /// (`naps`), or zero for the product's.
    #[cfg(test)]
    nap: AtomicU64,
    /// The link's thread, for the test that joins it.
    #[cfg(test)]
    thread: Mutex<Option<thread::JoinHandle<()>>>,
    #[cfg(test)]
    origin: Origin,
}
/// What a link's thread waits in (`Handle::asleep`).
const AWAKE: u8 = 0;
const NAPPING: u8 = 1;
const SLEEPING: u8 = 2;
impl Handle {
    /// The handle of `link`: the errno of kqueue when its queue cannot be
    /// made.
    fn new(
        registry: &'static Registry,
        link: Link,
        pool: Arc<Pool>,
        slab: Option<OwnedFd>,
    ) -> Result<Self, c_int> {
        Ok(Self {
            key: link.key,
            id: link.id,
            device: link.device,
            pool,
            slab,
            word: AtomicU32::new(0),
            asleep: AtomicU8::new(AWAKE),
            waiter: pace::Waiter::new()?,
            retired: AtomicI32::new(0),
            registry,
            holds: AtomicU32::new(0),
            desk: Mutex::new(Desk {
                next: 0,
                waiting: Vec::new(),
                answers: Vec::new(),
                gone: false,
            }),
            answered: Condvar::new(),
            #[cfg(test)]
            turns: AtomicU64::new(0),
            #[cfg(test)]
            checks: AtomicU64::new(0),
            #[cfg(test)]
            profile: Mutex::new(Profile::default()),
            #[cfg(test)]
            resting: AtomicU64::new(0),
            #[cfg(test)]
            nap: AtomicU64::new(0),
            #[cfg(test)]
            thread: Mutex::new(None),
            #[cfg(test)]
            origin: link.origin,
        })
    }
    /// The desk holds plain data, so a panic while it was held leaves
    /// nothing half done.
    fn desk(&self) -> MutexGuard<'_, Desk> {
        self.desk.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// The link's ID, which its adoption was given and `find` matches.
    pub(crate) fn id(&self) -> &[u8; 16] {
        &self.id
    }
    /// The key the link is kept under: who its peer is, and its route.
    pub(crate) fn key(&self) -> &Key {
        &self.key
    }
    /// The pool of the link's slab, which its lane and its channels share.
    /// A channel's owner may take, write and give slots on its own threads
    /// from its `attach` until its `detach` returns, and not after: the
    /// slab goes with the link once every attached channel is detached.
    pub(crate) fn pool(&self) -> &Arc<Pool> {
        &self.pool
    }
    /// What retired the link, if anything did. A channel learns it sooner:
    /// the link's thread calls its `end` with the same code, as lost.
    pub(crate) fn retired(&self) -> Option<c_int> {
        match self.retired.load(Ordering::Acquire) {
            0 => None,
            code => Some(code),
        }
    }
    /// Opens `channel` on the link and returns its number, which the link
    /// draws: the first of this end (`first_channel`), then every other
    /// number from there, each once. The link's thread calls the channel
    /// from its next turn on, so a cell the peer sends once it learns the
    /// number finds the channel open. The other end opens its channel under
    /// the same number (`attach_as`).
    ///
    /// Any thread but the link's own may call this, holding no lock that a
    /// channel of the link takes in a call the lane makes. It waits until
    /// the link's thread, between two turns, opened the channel. An error
    /// is what retired the link, or EMFILE with as many channels open as a
    /// link carries or with every number drawn; the channel is then dropped
    /// with nothing called on it.
    pub(crate) fn attach(&self, channel: Box<dyn Channel>) -> Result<u32, c_int> {
        self.request(Request::Attach(channel))
    }
    /// A descriptor of the link's slab for the extension of a folder
    /// mounted through the link, which maps the slab from it for reading
    /// and cannot map it for writing (slab.rs). ENOTSUP for a link whose
    /// slab is not shared memory, else the errno of the duplication.
    pub(crate) fn slab(&self) -> Result<OwnedFd, c_int> {
        self.slab
            .as_ref()
            .ok_or(libc::ENOTSUP)?
            .try_clone()
            .map_err(|error| error.raw_os_error().unwrap_or(libc::EIO))
    }
    /// Opens `channel` on the link under `number`, which the other end of
    /// the link drew for the channel it opened and told this end: a
    /// server's config names it to its client. The link's thread calls the
    /// channel from its next turn on.
    ///
    /// Callers and waits are `attach`'s. EINVAL is number 0 and a number of
    /// the parity this end draws itself, which the other end never drew.
    /// EEXIST is a number that is open on this link, or was. EMFILE is as
    /// many channels open as a link carries. Any other error is what
    /// retired the link. On an error the channel is dropped with nothing
    /// called on it.
    pub(crate) fn attach_as(&self, number: u32, channel: Box<dyn Channel>) -> Result<(), c_int> {
        self.request(Request::AttachAs(number, channel)).map(drop)
    }
    /// Closes channel `channel`, which `attach` returned: the link's thread
    /// drops it, with `end` not called, drops its cells that wait, and
    /// drops the cells that still land for it. The caller's threads use
    /// the link's pool no more: once every channel attached to the link is
    /// detached, the link retires, if it had not and nothing holds it
    /// (`hold`), and its queue pair and slab are destroyed.
    ///
    /// A channel the lane ended, alone or with the link, is detached too:
    /// its detach tells the link that the pool is no longer used. On a link
    /// that retired the answer is what retired it, and the channel is
    /// detached all the same. ENOENT is a number that is not attached.
    ///
    /// Callers and waits are `attach`'s. The detach of a link's last
    /// channel returns once the link's resources are destroyed.
    pub(crate) fn detach(&self, channel: u32) -> Result<(), c_int> {
        self.request(Request::Detach(channel)).map(drop)
    }
    /// Holds the link for a caller that is about to open a channel on it:
    /// until the hold is given back (`leave`), the link does not retire for
    /// want of a channel, neither when the last channel attached to it is
    /// detached nor as a link nothing was attached to in time. Anything else
    /// still retires it, and its channels then fail as on any link that
    /// retired. The error is what retired the link, which is then held by
    /// nothing: the caller has no hold to give back.
    ///
    /// Any thread may call this; it never waits for the link's thread.
    pub(crate) fn hold(&self) -> Result<(), c_int> {
        let _state = self.registry.state();
        match self.retired() {
            Some(code) => Err(code),
            None => {
                self.holds.fetch_add(1, Ordering::Relaxed);
                Ok(())
            }
        }
    }
    /// Gives a hold back, once, and with it closes channel `channel`, if the
    /// holder opened one, as `detach` does. The link retires if that left it
    /// with no channel and no hold, unless nothing was ever attached to it:
    /// such a link is as new, and goes when nothing is attached to it in
    /// time. The answer is `detach`'s for a holder with a channel, and Ok
    /// for one with none; once the link's thread has ended it is what
    /// retired the link.
    ///
    /// Callers and waits are `attach`'s. The call that retires the link
    /// returns once the link's resources are destroyed.
    pub(crate) fn leave(&self, channel: Option<u32>) -> Result<(), c_int> {
        self.request(Request::Leave(channel)).map(drop)
    }
    /// Retires the link with `code`, unless it already retired: every open
    /// channel ends with it, as lost, and when this returns the link is out
    /// of its registry and `retired` reads what retired it. The queue pair
    /// still goes only once every channel that was attached is detached:
    /// with none attached, it is destroyed when this returns. Callers and
    /// waits are `attach`'s.
    pub(crate) fn retire(&self, code: c_int) {
        // A link whose thread has ended retired before.
        let _ = self.request(Request::Retire(code));
    }
    /// Whether the link is on a port the user turned off for folders
    /// (`inventory::off`).
    pub(crate) fn off(&self) -> bool {
        let device = self.device.as_deref();
        device.is_some_and(|device| crate::inventory::off(device.to_bytes()))
    }
    /// Ends the nap or the sleep of the link's thread at once, and keeps
    /// it polling for the keep-warm time: for a thread that gave a channel
    /// cells to queue, and for one that read the peer's doorbell. Any
    /// thread may call it; it never waits, and costs one atomic add while
    /// the thread polls and one kevent call more while it naps or sleeps.
    pub(crate) fn wake(&self) {
        // The waiting thread sets `asleep` and then reads the word; this
        // adds to the word and then reads `asleep`. In one order of the
        // four, one of the two sees the other: the thread does not wait,
        // or this rings its queue, whose trigger stays set until a wait
        // takes it. When both see the other, the trigger outlives the
        // wake: it ends a later nap early, and a later sleep goes on
        // through it (`sleep`).
        self.word.fetch_add(1, Ordering::SeqCst);
        if self.asleep.load(Ordering::SeqCst) != AWAKE {
            self.waiter.ring();
        }
    }
    /// Watches `bell`, the Agent's end of the bell of the folder on channel
    /// `number` (link_client.rs): a datagram that the folder's extension
    /// writes to it ends the nap or the sleep of the link's thread, which
    /// then reads the bell (`Channel::rung`). The link forgets the bell
    /// when its descriptor is closed. Any thread may call it; errno when
    /// the link's queue refuses.
    pub(crate) fn watch(&self, bell: BorrowedFd<'_>, number: u32) -> Result<(), c_int> {
        self.waiter.watch(bell, number)
    }
    /// Naps as `nap` plans while the word reads `seen`: the link's thread
    /// alone. What ended the nap, a wake, a bell or its timer, with the
    /// bells that rang in `bells`; None when the word had moved, so that
    /// the thread did not nap, or the wait failed.
    fn nap(&self, seen: u32, nap: pace::Nap, bells: &mut pace::Bells) -> Option<pace::Woke> {
        let wait = nap.until.saturating_duration_since(nap.start);
        self.waits(NAPPING, seen, || self.waiter.nap(wait, bells))
    }
    /// Sleeps while the word reads `seen`, for at most `slice`: the link's
    /// thread alone, with the bells that rang in `bells`. Whether it slept:
    /// not when the word had moved.
    ///
    /// A ring that finds the word at `seen` and no bell does not end the
    /// sleep. A wake adds to the word before it rings, so that ring is of a
    /// wake the thread took before it slept: one that met a wait the moved
    /// word kept the thread out of, and so left its trigger set for this
    /// one. The thread served that wake already, and a turn for it now
    /// would be a turn nothing asked for.
    fn sleep(&self, seen: u32, slice: Duration, bells: &mut pace::Bells) -> bool {
        self.waits(SLEEPING, seen, || {
            let start = Instant::now();
            loop {
                let left = slice.saturating_sub(start.elapsed());
                let woke = self.waiter.sleep(left, bells)?;
                if woke != pace::Woke::Rung
                    || !bells.numbers().is_empty()
                    || self.word.load(Ordering::SeqCst) != seen
                {
                    return Some(woke);
                }
            }
        })
        .is_some()
    }
    /// Waits as `wait` does while the word reads `seen`, with `asleep`
    /// reading `how` meanwhile, so that a wake rings the queue. None when
    /// the word had moved.
    fn waits(
        &self,
        how: u8,
        seen: u32,
        wait: impl FnOnce() -> Option<pace::Woke>,
    ) -> Option<pace::Woke> {
        self.asleep.store(how, Ordering::SeqCst);
        let woke = if self.word.load(Ordering::SeqCst) == seen {
            #[cfg(test)]
            self.resting.store(marker(how, seen), Ordering::SeqCst);
            let woke = wait();
            #[cfg(test)]
            self.resting.store(0, Ordering::SeqCst);
            woke
        } else {
            None
        };
        self.asleep.store(AWAKE, Ordering::SeqCst);
        woke
    }
    /// Hands `request` to the link's thread and waits for its answer.
    fn request(&self, request: Request) -> Answer {
        let ticket = {
            let mut desk = self.desk();
            if desk.gone {
                return Err(self.retired().unwrap_or(libc::ENOTCONN));
            }
            let ticket = desk.next;
            desk.next += 1;
            desk.waiting.push((ticket, request));
            ticket
        };
        self.wake();
        let mut desk = self.desk();
        loop {
            if let Some(at) = desk.answers.iter().position(|&(of, _)| of == ticket) {
                return desk.answers.swap_remove(at).1;
            }
            desk = self
                .answered
                .wait(desk)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }
    /// Gives requests their answers.
    fn answer(&self, answers: impl IntoIterator<Item = (u64, Answer)>) {
        self.desk().answers.extend(answers);
        self.answered.notify_all();
    }
}

/// One call of `Registry::ensure` that makes a link or waits for the peer's,
/// and what came of it, for the calls that wait for it.
#[derive(Default)]
struct Making {
    /// What came of the call, once it ended. A leaf lock: its holder calls
    /// nothing.
    made: Mutex<Option<Made>>,
    done: Condvar,
}
/// What came of a call that settled a key.
#[derive(Clone)]
struct Made {
    result: Result<Arc<Handle>, c_int>,
    /// The call failed once its own limit had ended it: its caller's stop
    /// was set, or its caller's deadline had passed. The error is then that
    /// call's and says nothing of the link, so a call that waited for it
    /// asks again.
    own: bool,
}
/// Where this process's own call for a key's link is.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    /// It makes the link: its link hello is in flight, or about to be.
    Calling,
    /// The link is the peer's to bring: a link hello of the peer is
    /// answered, or the peer refused this process's own.
    Waiting,
}
/// What is under way for a key whose link is not up, or is being replaced.
struct Pending {
    key: Key,
    /// This process's own call of `ensure`, and where it is.
    own: Option<(Arc<Making>, Stage)>,
    /// The ticket of the link hello of the peer that a connection of this
    /// process answers, or zero. A later hello takes the place of an
    /// earlier one: the peer gave the earlier one up.
    answering: u64,
}
/// What a registry's lock guards.
struct State {
    /// The links that are up.
    links: Vec<Arc<Handle>>,
    /// The keys a link is being made under.
    pending: Vec<Pending>,
    /// The ticket of the last hello answered.
    tickets: u64,
}
impl State {
    /// The link of `key` that is up.
    fn up(&self, key: &Key) -> Option<Arc<Handle>> {
        let keyed = |link: &&Arc<Handle>| link.key == *key && link.retired().is_none();
        self.links.iter().find(keyed).cloned()
    }
    /// What is under way for `key`, if anything.
    fn pending(&self, key: &Key) -> Option<&Pending> {
        self.pending.iter().find(|pending| pending.key == *key)
    }
    /// The same, to change: a record with nothing under way when there was
    /// none, which `tidy` takes away again.
    fn pending_mut(&mut self, key: &Key) -> &mut Pending {
        let at = match self.pending.iter().position(|pending| pending.key == *key) {
            Some(at) => at,
            None => {
                self.pending.push(Pending {
                    key: *key,
                    own: None,
                    answering: 0,
                });
                self.pending.len() - 1
            }
        };
        &mut self.pending[at]
    }
    /// Whether a link hello of the peer is answered under `key`.
    fn answering(&self, key: &Key) -> bool {
        self.pending(key)
            .is_some_and(|pending| pending.answering != 0)
    }
    /// Notes where this process's own call for `key` is.
    fn stage(&mut self, key: &Key, stage: Stage) {
        if let Some((_, at)) = self.pending_mut(key).own.as_mut() {
            *at = stage;
        }
        self.tidy();
    }
    /// Drops the records with nothing under way.
    fn tidy(&mut self) {
        self.pending
            .retain(|pending| pending.own.is_some() || pending.answering != 0);
    }
}
/// Ends this process's own call for a key when it drops, however the call
/// leaves: the key is free for the next call, and every call that waits has
/// the result.
struct Finish<'a> {
    registry: &'a Registry,
    key: Key,
    making: &'a Making,
    limit: Limit<'a>,
    result: Result<Arc<Handle>, c_int>,
}
impl Drop for Finish<'_> {
    fn drop(&mut self) {
        let now = (self.registry.timing.clock)();
        let own = self.result.is_err() && self.limit.check(now).is_err();
        // The key is free before the calls that waited hear of it: one
        // that asks again finds no call at the key, and makes the link.
        let mut state = self.registry.state();
        state.pending_mut(&self.key).own = None;
        state.tidy();
        drop(state);
        self.registry.changed.notify_all();
        let mut made = self
            .making
            .made
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        *made = Some(Made {
            result: self.result.clone(),
            own,
        });
        drop(made);
        self.making.done.notify_all();
    }
}

/// This process's own attempt to make the link of a key, as `ensure` hands
/// it to the call that makes the link.
pub(crate) struct Attempt {
    registry: &'static Registry,
    key: Key,
    /// The deadline of the call, a time of the registry's clock.
    deadline: f64,
}
impl Attempt {
    /// The seconds the attempt's call has until its caller's deadline:
    /// infinite for a call with none, and zero or less once it has passed.
    /// Each wait of the making is that long at most.
    pub(crate) fn left(&self) -> f64 {
        self.deadline - (self.registry.timing.clock)()
    }
    /// Whether the attempt gives way: a link hello of the peer was taken
    /// while this one was in flight, and the link is the peer's to bring.
    /// An attempt that has sent no hello then sends none.
    pub(crate) fn yielded(&self) -> bool {
        let state = self.registry.state();
        let own = state
            .pending(&self.key)
            .and_then(|pending| pending.own.as_ref());
        own.is_none_or(|(_, stage)| *stage != Stage::Calling)
    }
    /// The peer answered this attempt's link hello, and so holds no other
    /// end of the key's link: one this process still has up has no other
    /// end, and retires here with ESTALE, before the attempt creates its
    /// queue pair. A link with no channel has its queue pair destroyed when
    /// this returns.
    pub(crate) fn accepted(&self) {
        let stale = self.registry.state().up(&self.key);
        if let Some(link) = stale {
            link.retire(libc::ESTALE);
        }
    }
    /// Makes the key's link of the queue pair the attempt proved, on the
    /// RDMA device `device`, under the ID the peer drew, as
    /// `Registry::raise` describes.
    pub(crate) fn adopt(
        &self,
        device: &CStr,
        id: [u8; 16],
        setup: endpoint::Setup,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
    ) -> Result<Arc<Handle>, c_int> {
        let link = Link {
            key: self.key,
            id,
            device: Some(device.to_owned()),
            #[cfg(test)]
            origin: Origin::Made,
        };
        self.registry.raise(link, setup, fence, watch, |_| 0)
    }
}

/// A link hello of the peer that a connection of this process answers,
/// from `Registry::answer` until this drops. While it lasts, a call of
/// `ensure` for the key waits for the link it makes.
pub(crate) struct Answering {
    registry: &'static Registry,
    key: Key,
    ticket: u64,
}
impl Answering {
    /// Makes the key's link of the queue pair the hello's connection
    /// proved, under the ID its config named, as `Registry::raise`
    /// describes. ESTALE is a hello that a later one of the peer took the
    /// place of: there is no link, and the queue pair is destroyed.
    pub(crate) fn adopt(
        &self,
        id: [u8; 16],
        setup: endpoint::Setup,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
    ) -> Result<Arc<Handle>, c_int> {
        let (key, ticket) = (self.key, self.ticket);
        let link = Link {
            key,
            id,
            device: None,
            #[cfg(test)]
            origin: Origin::Answered,
        };
        self.registry.raise(link, setup, fence, watch, |state| {
            let current = state.pending(&key).map(|pending| pending.answering);
            if current == Some(ticket) {
                0
            } else {
                libc::ESTALE
            }
        })
    }
}
impl Drop for Answering {
    fn drop(&mut self) {
        let mut state = self.registry.state();
        let pending = state.pending_mut(&self.key);
        if pending.answering == self.ticket {
            pending.answering = 0;
        }
        state.tidy();
        drop(state);
        self.registry.changed.notify_all();
    }
}

/// What a link is adopted as: its key, its ID and where it runs.
struct Link {
    key: Key,
    id: [u8; 16],
    /// The link's RDMA device, when the setup does not name it.
    device: Option<CString>,
    #[cfg(test)]
    origin: Origin,
}

/// The links of a process that are up, and those being made.
pub(crate) struct Registry {
    timing: Timing,
    /// A leaf lock: its holder calls nothing, and waits only on `changed`.
    state: Mutex<State>,
    /// A link came up, or a hello's answer or this process's own call for
    /// a key ended.
    changed: Condvar,
}
static LINKS: Registry = Registry::new(PRODUCT);

/// The registry of the process's links, which every share server of the
/// process and every folder it mounts find their links in.
pub(crate) fn process() -> &'static Registry {
    &LINKS
}

/// How long the process's links wait for a peer that went quiet, and a
/// lane's port for its link to answer, as the bits of its seconds once a
/// test set it (RotorFSSetPeerWait); 0 keeps the product's ten.
static PEER_WAIT: AtomicU64 = AtomicU64::new(0);

/// The wait a test set in place of the product's, if any.
pub(crate) fn peer_wait() -> Option<f64> {
    match PEER_WAIT.load(Ordering::Relaxed) {
        0 => None,
        bits => Some(f64::from_bits(bits)),
    }
}

/// Makes the process's links wait `seconds` for a peer that went quiet, and
/// its lanes' ports as long for their link to answer, in place of the
/// product's ten. No product code calls it: only the volume concurrency
/// suite, whose gates hold a lane's cells for as long as a case needs, sets
/// it longer than any wait of its own.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSSetPeerWait(seconds: f64) {
    PEER_WAIT.store(seconds.to_bits(), Ordering::Relaxed);
}

impl Registry {
    pub(crate) const fn new(timing: Timing) -> Self {
        Self {
            timing,
            state: Mutex::new(State {
                links: Vec::new(),
                pending: Vec::new(),
                tickets: 0,
            }),
            changed: Condvar::new(),
        }
    }
    /// How long the registry's links wait for a peer that went quiet, in
    /// seconds of the timing's clock: the timing's, unless a test set
    /// another (RotorFSSetPeerWait).
    fn stall(&self) -> f64 {
        peer_wait().unwrap_or(self.timing.stall)
    }
    /// The state holds plain data, so a panic while it was held leaves
    /// nothing half done.
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Makes a link of a proved queue pair, under `link`'s key and the ID
    /// its server drew for it, and starts its thread, unless `admit`, which
    /// reads the state under the registry's lock, refuses it with an errno.
    /// The link owns the queue pair from the call on, whatever it returns:
    /// `setup`'s resources, whose slab is all cell slots, the `fence` every
    /// post on the queue pair loads, and the `watch` that sets it. The
    /// caller's thread proved the queue pair and has nothing posted on it;
    /// it posts and polls no more.
    ///
    /// This returns once the link's thread posted the link's first
    /// receives, so the caller can then tell the peer that the link is up:
    /// a cell the peer sends at once finds a receive. The link has no
    /// channel yet, and retires if none is attached within the stall time.
    ///
    /// The link of a key is adopted through the call that asked the
    /// registry for it: `Attempt::adopt` for a link this process made, and
    /// `Answering::adopt` for one a peer's hello made.
    ///
    /// On an error there is no link, and the queue pair's resources are
    /// destroyed before this returns. EEXIST is a key whose link is still
    /// up. EINVAL is a setup with no owner or queue pair, or a slab that
    /// holds no more slots than the receives a link keeps posted, or more
    /// than a slot index counts. Any other is that of kqueue, for the
    /// queue the link's thread waits on, `admit`'s, the thread's, which
    /// did not start, or the first posts'.
    fn raise(
        &'static self,
        link: Link,
        setup: endpoint::Setup,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
        admit: impl FnOnce(&State) -> c_int,
    ) -> Result<Arc<Handle>, c_int> {
        let key = link.key;
        // SAFETY: a name the setup carries lives as long as its owner's
        // device list, which the owner below keeps.
        let named = (!setup.name.is_null()).then(|| unsafe { CStr::from_ptr(setup.name) });
        let link = Link {
            device: link.device.or_else(|| named.map(CStr::to_owned)),
            ..link
        };
        // Dropped, and so destroyed, on every early return.
        let owned = Owned {
            setup,
            fence,
            watch,
        };
        let created = &owned.setup.created;
        let view = created.view;
        if created.owner.is_null()
            || view.qp.is_null()
            || view.send.is_null()
            || view.receive.is_null()
        {
            return Err(libc::EINVAL);
        }
        // The pool's slots are the slab's, and it has room for those of the
        // extents the link registers behind the slab.
        // SAFETY: the owner creation returned, live while `owned` is.
        let reserve = unsafe { (*created.owner).reserve() };
        let pool = u16::try_from(view.data_bytes.min(view.slab_bytes) / SLOT)
            .ok()
            .filter(|&slots| slots as usize > RECEIVES)
            .and_then(|slots| Pool::reserved(view.slab.cast(), reserve, SLOT, slots))
            .map(Arc::new)
            .ok_or(libc::EINVAL)?;
        // The handle's own descriptor of the slab, for the folders mounted
        // through the link: their extensions map the slab from it.
        // SAFETY: as above.
        let slab = unsafe { (*created.owner).slab_descriptor() }
            .map(|slab| slab.try_clone_to_owned())
            .transpose()
            .map_err(|error| error.raw_os_error().unwrap_or(libc::EIO))?;
        let handle = Arc::new(Handle::new(self, link, Arc::clone(&pool), slab)?);
        let refused = {
            let mut state = self.state();
            if state.up(&key).is_some() {
                libc::EEXIST
            } else {
                let refused = admit(&state);
                if refused == 0 {
                    state.links.push(Arc::clone(&handle));
                }
                refused
            }
        };
        if refused != 0 {
            return Err(refused);
        }
        let runner = Runner {
            registry: self,
            handle: Arc::clone(&handle),
            lane: Lane::new(pool),
            held: BTreeSet::new(),
            used: false,
            next: Some(first_channel(&key.local, &key.remote)),
            seen: 0,
            last: Vec::new(),
            profile: Profile::default(),
            owner: Extending(ptr::null()),
            extents: 0,
            folders: 0,
            logged: Profile::default(),
            reported: f64::NEG_INFINITY,
            wait: 0,
        };
        let (report, started) = mpsc::sync_channel(1);
        // A thread that does not start drops the runner, which takes the
        // link out of the registry, and the queue pair with it.
        let thread = thread::Builder::new()
            .name("RotorFS link".to_owned())
            .spawn(move || runner.run(owned, &report))
            .map_err(|error| error.raw_os_error().unwrap_or(libc::EAGAIN))?;
        // The thread ends by itself, with its link; only a test joins it.
        #[cfg(test)]
        handle.joins(thread);
        #[cfg(not(test))]
        drop(thread);
        let begun = match started.recv() {
            Ok(Ok(())) => Ok(handle),
            Ok(Err(code)) => Err(code),
            // The thread ended without a word.
            Err(mpsc::RecvError) => Err(libc::EIO),
        };
        // A call that waits for the key's link looks again.
        self.changed.notify_all();
        begun
    }
    /// The link that is up under exactly this key and ID: the same peer
    /// certificate, the same two GIDs and the ID its adoption was given. A
    /// link may retire at any moment after this returns it; `attach` then
    /// fails with what retired it.
    pub(crate) fn find(&self, key: &Key, id: &[u8; 16]) -> Option<Arc<Handle>> {
        let state = self.state();
        let named =
            |link: &&Arc<Handle>| link.key == *key && link.id == *id && link.retired().is_none();
        state.links.iter().find(named).cloned()
    }
    /// The key of the link that is up to the peer whose certificate has
    /// `fingerprint`, in either case, on this Mac's RDMA device `device`,
    /// whichever end made it. A link's key names its route by its two GIDs,
    /// and a host that is about to probe a route knows the device and not
    /// yet the GIDs.
    pub(crate) fn route(&self, fingerprint: &[u8], device: &CStr) -> Option<Key> {
        // A port that is off for folders proves no route, whatever is still
        // up on it. Asked before the state is locked: the lock is a leaf.
        if crate::inventory::off(device.to_bytes()) {
            return None;
        }
        let state = self.state();
        let routed = |link: &&Arc<Handle>| {
            link.retired().is_none()
                && link.device.as_deref() == Some(device)
                && link.key.fingerprint.eq_ignore_ascii_case(fingerprint)
        };
        state.links.iter().find(routed).map(|link| link.key)
    }
    /// How many links are up on this Mac's RDMA device `device`.
    pub(crate) fn up_on(&self, device: &CStr) -> usize {
        let state = self.state();
        let on = state
            .links
            .iter()
            .filter(|link| link.retired().is_none() && link.device.as_deref() == Some(device));
        on.count()
    }
    /// Retires, with `code`, every link that is up on this Mac's RDMA
    /// device `device`, to whichever peer and whichever end made it, as
    /// `retire` retires one. A link whose device was never named is on no
    /// device this can name.
    pub(crate) fn retire_device(&self, device: &CStr, code: c_int) {
        let on: Vec<_> = {
            let state = self.state();
            let on = state
                .links
                .iter()
                .filter(|link| link.device.as_deref() == Some(device));
            on.cloned().collect()
        };
        for link in on {
            link.retire(code);
        }
    }
    /// Retires, with `code`, the link that is up under this key: when this
    /// returns it is out of the registry, its channels of both kinds have
    /// ended as lost, and its queue pair is destroyed if it had no channel.
    /// Any thread but a link's own may call this, as it may call
    /// `Handle::retire`.
    pub(crate) fn retire(&self, key: &Key, code: c_int) {
        let under: Vec<_> = {
            let state = self.state();
            let under = state.links.iter().filter(|link| link.key == *key);
            under.cloned().collect()
        };
        for link in under {
            link.retire(code);
        }
    }
    /// The link of `key`: the one that is up, or else the one `make` makes,
    /// or else the one the peer brings.
    ///
    /// One call at a time settles a key: a call that finds another at it
    /// waits for that one, and returns the same link or the same error,
    /// with its own `make` not called. `make` runs on the caller's thread,
    /// with no lock held, and is given the call's attempt: it adopts the
    /// link through `Attempt::adopt`, or returns None when it gave way,
    /// because the attempt yielded (`Attempt::yielded`) or because the
    /// peer refused its hello with EALREADY. The call then waits for the
    /// link the peer brings, for the stall time: ETIMEDOUT is none in that
    /// time.
    ///
    /// While a link hello of the peer is answered under `key` (`answer`),
    /// the call waits for that hello's end before anything else: it returns
    /// the link the hello made, and calls `make` only when it made none.
    ///
    /// `limit` is the caller's own stop and deadline. Every wait of the
    /// call ends with EINTR within a slice of the caller's stop, and with
    /// ETIMEDOUT at the caller's deadline, and `make` keeps its own waits
    /// within `Attempt::left`. A link that is up is returned whatever the
    /// limit says: nothing waits for it. Another call's limit ends that
    /// call alone: a call that waited for one which failed once its own
    /// stop was set or its own deadline had passed does not take that
    /// error. It asks again, as a new call does, and makes the link itself
    /// when no other call is at the key.
    pub(crate) fn ensure(
        &'static self,
        key: Key,
        limit: &Limit<'_>,
        make: impl FnOnce(&Attempt) -> Result<Option<Arc<Handle>>, c_int>,
    ) -> Result<Arc<Handle>, c_int> {
        let clock = self.timing.clock;
        loop {
            let (making, ours) = {
                let mut state = self.state();
                let answering = state.answering(&key);
                if !answering && let Some(link) = state.up(&key) {
                    return Ok(link);
                }
                let pending = state.pending_mut(&key);
                match &pending.own {
                    Some((making, _)) => (Arc::clone(making), false),
                    None => {
                        let making = Arc::new(Making::default());
                        let stage = if answering {
                            Stage::Waiting
                        } else {
                            Stage::Calling
                        };
                        pending.own = Some((Arc::clone(&making), stage));
                        (making, true)
                    }
                }
            };
            if ours {
                // A call that does not return leaves EIO.
                let mut finish = Finish {
                    registry: self,
                    key,
                    making: &making,
                    limit: *limit,
                    result: Err(libc::EIO),
                };
                finish.result = self.settle(key, limit, make);
                return finish.result.clone();
            }
            let mut made = making.made.lock().unwrap_or_else(PoisonError::into_inner);
            let came = loop {
                if let Some(came) = made.as_ref() {
                    break came.clone();
                }
                limit.check(clock())?;
                // Neither the caller's stop nor a test's clock signals the
                // condition: the wait looks again after a slice.
                made = making
                    .done
                    .wait_timeout(made, self.timing.slice)
                    .unwrap_or_else(PoisonError::into_inner)
                    .0;
            };
            drop(made);
            if !came.own {
                return came.result;
            }
            // That call's own stop or deadline ended it. This one's has
            // not: it asks again.
            limit.check(clock())?;
        }
    }
    /// This process's own call for the link of `key`, which no other call
    /// is at.
    fn settle(
        &'static self,
        key: Key,
        limit: &Limit<'_>,
        make: impl FnOnce(&Attempt) -> Result<Option<Arc<Handle>>, c_int>,
    ) -> Result<Arc<Handle>, c_int> {
        if let Some(link) = self.brought(&key, limit, false)? {
            return Ok(link);
        }
        let attempt = Attempt {
            registry: self,
            key,
            deadline: limit.deadline,
        };
        match make(&attempt)? {
            Some(link) => Ok(link),
            None => self.brought(&key, limit, true)?.ok_or(libc::ETIMEDOUT),
        }
    }
    /// Waits for the link the peer brings under `key`, for the call of
    /// `ensure` that is this process's own for the key. A link counts once
    /// no hello of the peer is answered any more: the connection that
    /// answered has told the peer that the link is up, or has retired it.
    ///
    /// With `owed`, the peer refused this process's hello, or the call
    /// yielded: the wait lasts until the link is up, and ETIMEDOUT is none
    /// within the stall time. Without, the wait lasts only while a hello of
    /// the peer is answered, and None says that none is and no link is up:
    /// the call's own hello is in flight from there.
    ///
    /// The wait also ends as `limit` says: EINTR within a slice of the
    /// caller's stop, and ETIMEDOUT at the caller's deadline.
    fn brought(
        &self,
        key: &Key,
        limit: &Limit<'_>,
        owed: bool,
    ) -> Result<Option<Arc<Handle>>, c_int> {
        let clock = self.timing.clock;
        let deadline = clock() + self.stall();
        loop {
            let now = clock();
            let mut state = self.state();
            if !state.answering(key) {
                if let Some(link) = state.up(key) {
                    return Ok(Some(link));
                }
                if !owed {
                    state.stage(key, Stage::Calling);
                    return Ok(None);
                }
            }
            state.stage(key, Stage::Waiting);
            if now >= deadline {
                return Err(libc::ETIMEDOUT);
            }
            limit.check(now)?;
            // The clock may be a test's, which no condition follows: the
            // wait looks again after a slice.
            drop(
                self.changed
                    .wait_timeout(state, self.timing.slice)
                    .unwrap_or_else(PoisonError::into_inner),
            );
        }
    }
    /// Takes a link hello of the peer under `key`, before its connection
    /// creates a queue pair: what the connection adopts the proved queue
    /// pair through, and keeps until it has ended.
    ///
    /// EALREADY refuses the hello: this process's own link hello for the
    /// key is in flight, and this end has the lower GID, so its own goes
    /// on and the peer waits for it. The end with the higher GID takes the
    /// hello, and its own call gives way (`Attempt::yielded`).
    ///
    /// A hello that is taken means that the peer has no link under the
    /// key: the link that is up under it here retires with ESTALE before
    /// this returns, its channels of both kinds ended as lost. The queue
    /// pair of a link that had no channel is destroyed when this returns;
    /// one with channels goes once they are detached. An earlier hello of
    /// the peer whose answer is still under way makes no link any more
    /// (`Answering::adopt`).
    pub(crate) fn answer(&'static self, key: Key) -> Result<Answering, c_int> {
        let ticket = {
            let mut state = self.state();
            if let Some((_, stage)) = state.pending_mut(&key).own.as_mut()
                && *stage == Stage::Calling
            {
                if key.local < key.remote {
                    return Err(libc::EALREADY);
                }
                *stage = Stage::Waiting;
            }
            state.tickets += 1;
            let ticket = state.tickets;
            state.pending_mut(&key).answering = ticket;
            ticket
        };
        let answering = Answering {
            registry: self,
            key,
            ticket,
        };
        self.retire(&key, libc::ESTALE);
        Ok(answering)
    }
    /// Takes a link that retired out of the list.
    fn forget(&self, handle: &Arc<Handle>) {
        self.state().links.retain(|link| !Arc::ptr_eq(link, handle));
    }
    /// Retires `handle`'s link with `code` for want of a channel, unless a
    /// hold keeps it: whether the link is retired, by this call or before
    /// it. The hold is read and the link taken out of the list under one
    /// lock, the one `Handle::hold` takes, so a hold either keeps the link
    /// or is refused. The link's thread calls this, and retires its lane
    /// next.
    fn vacate(&self, handle: &Arc<Handle>, code: c_int) -> bool {
        let mut state = self.state();
        if handle.retired().is_some() {
            return true;
        }
        if handle.holds.load(Ordering::Relaxed) != 0 {
            return false;
        }
        handle.retired.store(code, Ordering::Release);
        state.links.retain(|link| !Arc::ptr_eq(link, handle));
        true
    }
    /// Gives back one hold on `handle`'s link.
    fn release(&self, handle: &Handle) {
        let _state = self.state();
        let holds = handle.holds.load(Ordering::Relaxed);
        handle
            .holds
            .store(holds.saturating_sub(1), Ordering::Relaxed);
    }
}

/// The owner of a link's resources, as the link's thread borrows it from
/// the start of its run to the resources' destruction: null outside that.
struct Extending(*const resources::Owner);
// SAFETY: the pointer names the owner the thread's own `Owned` holds, and
// only that thread follows it.
unsafe impl Send for Extending {}

/// What a link's thread owns besides the queue pair: the lane, and the
/// state only that thread reads.
struct Runner {
    registry: &'static Registry,
    handle: Arc<Handle>,
    lane: Lane,
    /// The channels that were attached and are not detached, by number: the
    /// open ones, and those the lane ended whose owners have not let go.
    held: BTreeSet<u32>,
    /// A channel was attached to the link, at some time.
    used: bool,
    /// The number the next channel takes, or none once every number was
    /// drawn.
    next: Option<u32>,
    /// The handle's word as the thread last read it.
    seen: u32,
    /// The answers that wait for the resources to go: that of the detach
    /// that let the link's last channel go, and those of the requests that
    /// retired a link with no channel.
    last: Vec<(u64, Answer)>,
    /// What the thread counted, and what its latest line said and when, on
    /// the registry's clock.
    profile: Profile,
    /// The link's resources, while the thread runs (`run`): it registers
    /// the slab's extents with them.
    owner: Extending,
    /// The extents the link registered, and the mounted folders that have
    /// one: those whose channels are open, and those that went and whose
    /// extensions may still read the cells they held (`Lane::reclaim`).
    extents: usize,
    folders: usize,
    logged: Profile,
    reported: f64,
    /// The number of the thread's latest wait, which a folder's extension
    /// rings for once (`Runner::waits`): never 0 once it waited.
    wait: u32,
}
impl Runner {
    /// The link's thread: starts the lane, turns it until the link
    /// retires, waits for the channels to let go, and destroys the queue
    /// pair. `started` hears once the first receives are posted, or, when
    /// they are not, once the resources are destroyed.
    fn run(mut self, mut owned: Owned, started: &mpsc::SyncSender<Result<(), c_int>>) {
        // The link serves requests at the class of the sessions it
        // carries: a new thread does not inherit one.
        // SAFETY: sets only this thread's own class.
        unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0)
        };
        let view = owned.setup.created.view;
        // Kept to the thread's end, past the resources' own reference.
        let fence = Arc::clone(&owned.fence);
        // SAFETY: the view's memory region is live until `owned` is
        // destroyed below, after the queue's last post, and the fence is
        // held above.
        let queue = unsafe { queue::Queue::new(&view, CELL, Arc::as_ptr(&fence)) };
        // The queue also posts in the extents the thread registers behind
        // the slab, each under its own key.
        self.owner = Extending(owned.setup.created.owner);
        // SAFETY: the owner is live until `owned` is destroyed below, after
        // the queue's last post.
        let queue = unsafe {
            match self.owner.0.as_ref() {
                Some(owner) => queue.extending(owner.keys(), EXTENT),
                None => queue,
            }
        };
        // The link's verbs context, whose posts go through `queue`, in
        // place on this thread's stack. Its data is the slab's cell slots.
        let context = verbs::Context {
            native: ptr::from_ref(&queue).cast_mut().cast(),
            send: queue.send.cast(),
            receive: queue.receive.cast(),
            slab: queue.slab,
            data: queue.data_bytes,
            slab_bytes: queue.slab_bytes,
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: queue.fence,
        };
        // SAFETY: the context names the queue above, both live to the end
        // of this call, and this thread alone posts on the queue pair and
        // polls its completion queues from here.
        let r = unsafe { verbs::Runtime::direct(&context) };
        let begun = self.lane.start(&r);
        let code = match begun {
            Ok(()) => {
                // The link's times count from its adoption, which returns
                // on this report.
                let born = (self.registry.timing.clock)();
                let _ = started.send(Ok(()));
                self.live(&r, born)
            }
            Err(code) => code,
        };
        self.hold(&r, code);
        // Nothing registers an extent from here: the owner goes.
        self.owner = Extending(ptr::null());
        if owned.destroy() {
            // SAFETY: the queue pair is destroyed.
            unsafe { self.lane.release() };
        }
        if begun.is_err() {
            let _ = started.send(Err(code));
        }
    }
    /// Turns the lane of a link adopted at `born` until the link retires:
    /// with what.
    fn live(&mut self, r: &verbs::Runtime<'_, verbs::Direct>, born: f64) -> c_int {
        let timing = self.registry.timing;
        let handle = Arc::clone(&self.handle);
        // Until when the thread polls, and since when no SEND of the link
        // has completed while cells of it waited or were in flight.
        let mut warm = born + timing.warm;
        let mut quiet = born;
        // Something happened, and a SEND completed, since the clock was
        // last read and since the last check.
        let mut active = false;
        let mut moved = false;
        let mut turns = 0_u32;
        // The previous turn ended in a nap, and whether a listening channel
        // capped it.
        let mut napped: Option<bool> = None;
        let _ = cells::agent_client::take_crc_ns();
        loop {
            let word = handle.word.load(Ordering::Acquire);
            if word != self.seen {
                self.seen = word;
                active = true;
                self.profile.wakes += 1;
                self.serve(r);
                if let Some(code) = self.lane.retired() {
                    return code;
                }
            }
            let turn_start = Instant::now();
            let turn = match self.lane.turn(r) {
                Ok(turn) => turn,
                Err(code) => return code,
            };
            let turn_ns = nanoseconds(turn_start.elapsed());
            let crc_ns = cells::agent_client::take_crc_ns();
            #[cfg(test)]
            handle.turns.fetch_add(1, Ordering::Relaxed);
            let profile = &mut self.profile;
            profile.turns += 1;
            profile.landed += u64::from(turn.landed);
            profile.completed += u64::from(turn.completed);
            profile.turn_active_ns = profile.turn_active_ns.saturating_add(turn_ns);
            profile.crc_ns = profile.crc_ns.saturating_add(crc_ns);
            if let Some(capped) = napped.take() {
                profile.backlog_cells += u64::from(turn.landed);
                profile.backlog_max = profile.backlog_max.max(u64::from(turn.landed));
                if capped {
                    profile.backlog_capped += u64::from(turn.landed);
                }
            }
            moved |= turn.completed != 0;
            if turn.landed != 0 || turn.completed != 0 {
                active = true;
            }
            // After every turn, busy or not: a channel that must take a
            // cell at once holds the thread polling, and otherwise it naps
            // until the SENDs in flight could have crossed, or the peer's
            // cell a channel waits for could have landed. A channel that
            // listens for a cell that may land at any moment caps the nap.
            let paced = self.lane.pace();
            match paced {
                // After a turn that returned Ok, nothing in flight means
                // nothing waits either.
                Pace::Poll(hold) => self.profile.held(hold, self.lane.in_flight() == 0),
                Pace::Until(_) | Pace::Capped(_) => {
                    let capped = matches!(paced, Pace::Capped(_));
                    let seen = self.seen;
                    let nap = paced.nap();
                    #[cfg(test)]
                    let nap = self.handle.test_nap(paced).or(nap);
                    if let Some(nap) = nap
                        && let Some(woke) = self.waits(|handle, bells| handle.nap(seen, nap, bells))
                    {
                        let end = Instant::now();
                        self.profile.napped(nap, woke, end);
                        if capped {
                            self.profile.capped(nap, end);
                        }
                        napped = Some(capped);
                    }
                }
                Pace::Open => {}
            }
            turns = turns.wrapping_add(1);
            if !turns.is_multiple_of(WARM_POLLS) {
                continue;
            }
            let now = (timing.clock)();
            if mem::take(&mut active) {
                warm = now + timing.warm;
            }
            // A bell whose first datagram has not come is read here: a
            // thread that polls takes no event from its queue.
            self.lane.listen();
            // After a turn that returned Ok, cells wait only with the SEND
            // depth in flight: with none in flight, the link owes the wire
            // nothing, and a sleep delays no post. Only an open pace
            // sleeps: a channel that needs the thread, listens or bounds a
            // nap keeps it awake, and so does one that expects a cell of
            // the peer's, since a sleep would leave that cell up to a slice
            // late.
            let idle = now >= warm
                && self.lane.in_flight() == 0
                && matches!(paced, Pace::Open)
                && !self.lane.busy();
            if (idle || turns.is_multiple_of(CHECK_POLLS))
                && let Some(code) = self.check(r, now, born, &mut moved, &mut quiet)
            {
                return self.lane.retire(r, code);
            }
            self.report(now, idle);
            if idle {
                let start = Instant::now();
                let seen = self.seen;
                let slept = self.waits(|handle, bells| {
                    handle
                        .sleep(seen, timing.slice, bells)
                        .then_some(pace::Woke::Slice)
                });
                if slept.is_some() {
                    self.profile.sleeps += 1;
                    self.profile.sleep_ns += nanoseconds(start.elapsed());
                }
                // One turn, then the clock again.
                turns = WARM_POLLS - 1;
            }
        }
    }
    /// Runs `wait`, a nap or a sleep of the thread on the handle's queue,
    /// with every channel armed under a new number (`Lane::arm`), so that
    /// the peer of a channel that has a bell rings it for what it hands the
    /// thread meanwhile: what `wait` returned. None, with no wait, when a
    /// channel's peer had already handed the thread something. After the
    /// wait the channels are disarmed, and then each bell that rang is
    /// read (`Lane::rung`): in that order a push after the wait rings no
    /// bell that was read already.
    fn waits(
        &mut self,
        wait: impl FnOnce(&Handle, &mut pace::Bells) -> Option<pace::Woke>,
    ) -> Option<pace::Woke> {
        self.wait = self.wait.wrapping_add(1).max(1);
        if self.lane.arm(self.wait) {
            self.lane.disarm();
            return None;
        }
        let mut bells = pace::Bells::default();
        let woke = wait(&self.handle, &mut bells);
        // When a bell ended the wait, on the clock the extension stamps its
        // OPENs with, read once and before the disarm: the channels time
        // what they take next from it.
        let at = if bells.numbers().is_empty() {
            0
        } else {
            crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW)
        };
        self.lane.disarm();
        for &number in bells.numbers() {
            self.lane.rung(number, at);
        }
        woke
    }
    /// Writes the link's line to the unified log at Info, on a turn that
    /// read the clock (`now`): once a second at most, and once more before
    /// the thread sleeps (`sleeping`), so a burst's last counts are not
    /// held back for its next one, and only when the link did something
    /// since its last line. The line of the process's client channels goes
    /// with it (`agent_client::Profile`), once a second at most for all the
    /// links together.
    fn report(&mut self, now: f64, sleeping: bool) {
        #[cfg(test)]
        {
            *self.handle.profile.lock().unwrap() = self.profile;
        }
        if self.profile.activity() == self.logged.activity()
            || (!sleeping && now - self.reported < 1.)
        {
            return;
        }
        self.reported = now;
        self.logged = self.profile;
        let device = self
            .handle
            .device
            .as_deref()
            .map_or("none".into(), CStr::to_string_lossy);
        let line = self.profile.line(&device);
        oslog::LINK.write(libc::OS_LOG_TYPE_INFO, format_args!("{line}"));
        self.profile.written();
        let clients = cells::agent_client::profile();
        let counted = (clients.opens_rung)
            .wrapping_add(clients.opens_other)
            .wrapping_add(clients.passes);
        let second = crate::clock::nanoseconds(libc::CLOCK_MONOTONIC_RAW) / 1_000_000_000;
        let previous = CLIENT_SECOND.load(Ordering::Relaxed);
        if counted == CLIENT_COUNTED.load(Ordering::Relaxed)
            || previous >= second
            || CLIENT_SECOND
                .compare_exchange(previous, second, Ordering::Relaxed, Ordering::Relaxed)
                .is_err()
        {
            return;
        }
        CLIENT_COUNTED.store(counted, Ordering::Relaxed);
        // Only the link that won the second takes the line's maximum, so a
        // wait it counted is in this line or, when counted after the take,
        // in the next.
        let line = cells::agent_client::Profile {
            open_pickup_line_max_ns: cells::agent_client::line_max(),
            ..clients
        }
        .line();
        oslog::LINK.write(libc::OS_LOG_TYPE_INFO, format_args!("{line}"));
    }
    /// What a turn does not show: why the link retires, if it does.
    /// ENOTCONN is a fenced lane or a queue pair whose state reads ERR, and
    /// ETIMEDOUT a link whose peer took none of its cells for the stall
    /// time, or that has had no channel for that long. On the way it closes, alone, each channel
    /// that expected a cell of its own for the stall time and got none:
    /// that retires no link.
    fn check(
        &mut self,
        r: &verbs::Runtime<'_, verbs::Direct>,
        now: f64,
        born: f64,
        moved: &mut bool,
        quiet: &mut f64,
    ) -> Option<c_int> {
        #[cfg(test)]
        self.handle.checks.fetch_add(1, Ordering::SeqCst);
        let stall = self.registry.stall();
        if r.fenced() || r.errored() {
            return Some(libc::ENOTCONN);
        }
        // Only a link nothing was attached to yet has no channel here,
        // or one that a hold kept past its last channel's detach: the hold
        // keeps either.
        if self.held.is_empty()
            && now - born >= stall
            && self.registry.vacate(&self.handle, libc::ETIMEDOUT)
        {
            return Some(libc::ETIMEDOUT);
        }
        // A channel's silence is its own: it ends, and stays held until
        // its owner detaches it, as one whose cell failed its check does.
        self.lane.stalled(now, stall);
        // The link's is its peer's: cells that wait or are in flight
        // while no SEND completes are cells the peer does not take.
        let owed = self.lane.in_flight() != 0 || self.lane.unsent() != 0;
        if mem::take(moved) || !owed {
            *quiet = now;
            None
        } else {
            (now - *quiet >= stall).then_some(libc::ETIMEDOUT)
        }
    }
    /// Applies the requests that wait, in the order they came, and answers
    /// them. The detach, or the hold given back, that leaves the link with
    /// no channel and no hold retires it, and its answer waits (`last`), as
    /// does that of a request that retires a link with no channel.
    fn serve(&mut self, r: &verbs::Runtime<'_, verbs::Direct>) {
        let waiting = mem::take(&mut self.handle.desk().waiting);
        if waiting.is_empty() {
            return;
        }
        let mut answers = Vec::with_capacity(waiting.len());
        for (ticket, request) in waiting {
            let answer = match request {
                Request::Attach(channel) => self.attach(channel),
                Request::AttachAs(number, channel) => self.attach_as(number, channel),
                Request::Retire(code) => {
                    let code = self.lane.retire(r, code);
                    self.gone(code);
                    if self.held.is_empty() {
                        // Nothing keeps the queue pair: the thread
                        // destroys it before it answers.
                        self.last.push((ticket, Ok(0)));
                        continue;
                    }
                    Ok(0)
                }
                Request::Detach(number) => match self.close(number) {
                    Ok(answer) if self.left(r) => {
                        self.last.push((ticket, answer));
                        continue;
                    }
                    Ok(answer) | Err(answer) => answer,
                },
                Request::Leave(channel) => {
                    let answer = match channel.map(|number| self.close(number)) {
                        Some(Ok(answer) | Err(answer)) => answer,
                        None => Ok(0),
                    };
                    self.registry.release(&self.handle);
                    if self.left(r) {
                        self.last.push((ticket, answer));
                        continue;
                    }
                    answer
                }
            };
            answers.push((ticket, answer));
        }
        self.handle.answer(answers);
    }
    /// Closes channel `number` for the owner that lets it go: the answer of
    /// its detach, as Err when the number is not attached.
    fn close(&mut self, number: u32) -> Result<Answer, Answer> {
        if !self.held.remove(&number) {
            return Err(Err(libc::ENOENT));
        }
        // None for a channel the lane ended. An open one is dropped here,
        // between two turns.
        drop(self.lane.detach(number));
        Ok(self.lane.retired().map_or(Ok(number), Err))
    }
    /// A channel was detached, or a hold given back: whether the link is
    /// left with neither, and so retires, here, unless it had retired. A
    /// link nothing was ever attached to is not left by anything: it is as
    /// new, and `check` retires it in time.
    fn left(&mut self, r: &verbs::Runtime<'_, verbs::Direct>) -> bool {
        let left =
            self.held.is_empty() && self.used && self.registry.vacate(&self.handle, libc::ENOTCONN);
        if left {
            self.lane.retire(r, libc::ENOTCONN);
        }
        left
    }
    /// Opens `channel` under the next number. A channel the lane refuses
    /// leaves the number for the next.
    fn attach(&mut self, channel: Box<dyn Channel>) -> Answer {
        let number = self.next.ok_or(libc::EMFILE)?;
        self.open(number, channel)?;
        self.next = number.checked_add(CHANNEL_STEP);
        self.held.insert(number);
        self.used = true;
        Ok(number)
    }
    /// Opens `channel` under `number`, which the other end drew: not one
    /// of the numbers this end draws.
    fn attach_as(&mut self, number: u32, channel: Box<dyn Channel>) -> Answer {
        let key = &self.handle.key;
        let own = first_channel(&key.local, &key.remote);
        if number == 0 || number % CHANNEL_STEP == own % CHANNEL_STEP {
            return Err(libc::EINVAL);
        }
        self.open(number, channel)?;
        self.held.insert(number);
        self.used = true;
        Ok(number)
    }
    /// Opens `channel` on the lane under `number`. A mounted folder's
    /// channel keeps the cells of its reads in the link's slab, as many as
    /// its region has slots at most, so the link first adds an extent of
    /// that many slots to the slab, registered with the device, and to the
    /// pool, unless one it registered before has no folder any more.
    /// ENOBUFS is a slab with no room for another extent, and an extent the
    /// device could not register for want of memory: the link and the
    /// channels on it go on. Any other error is the registration's, or the
    /// lane's refusal of the channel: a lane that retired refuses every
    /// channel, and its link registers nothing more.
    fn open(&mut self, number: u32, channel: Box<dyn Channel>) -> Result<(), c_int> {
        if let Some(code) = self.lane.retired() {
            return Err(code);
        }
        let hands = channel.hands();
        if hands {
            // A folder that went, and whose extension let the slab go
            // since, leaves its slots and its extent to this one.
            self.folders -= self.lane.reclaim();
        }
        if hands && self.folders == self.extents {
            // SAFETY: `run` set the owner, which lives until it clears it.
            let owner = unsafe { self.owner.0.as_ref() }.ok_or(libc::ENOBUFS)?;
            owner.extend(EXTENT).map_err(|code| match code {
                libc::ENOSPC | libc::ENOMEM => libc::ENOBUFS,
                code => code,
            })?;
            if !self.lane.pool().grow(EXTENT_SLOTS as u16) {
                return Err(libc::ENOBUFS);
            }
            self.extents += 1;
        }
        self.lane.attach(number, channel)?;
        if hands {
            self.folders += 1;
        }
        Ok(())
    }
    /// The link retired with `code`, the lane's: says so on the handle,
    /// and takes the link out of the registry.
    fn gone(&self, code: c_int) {
        self.handle.retired.store(code, Ordering::Release);
        self.registry.forget(&self.handle);
    }
    /// The link retired with `code`: takes it out of the registry, then
    /// waits until every channel that was attached is detached, serving
    /// the requests that still come.
    fn hold(&mut self, r: &verbs::Runtime<'_, verbs::Direct>, code: c_int) {
        self.gone(code);
        while !self.held.is_empty() {
            let word = self.handle.word.load(Ordering::Acquire);
            if word == self.seen {
                // A link that retired counts no more sleeps. Its channels
                // ended, and their bells closed with them.
                let mut bells = pace::Bells::default();
                self.handle
                    .sleep(word, self.registry.timing.slice, &mut bells);
            } else {
                self.seen = word;
                self.serve(r);
            }
        }
    }
}
/// The end of a link's thread, however it ends: the link is out of the
/// registry, every request that waits has an answer, and none is taken
/// again.
impl Drop for Runner {
    fn drop(&mut self) {
        let handle = &self.handle;
        // A thread that ends before its link retired did not start, or
        // panicked.
        let _ = handle
            .retired
            .compare_exchange(0, libc::EIO, Ordering::AcqRel, Ordering::Acquire);
        let code = handle.retired().unwrap_or(libc::EIO);
        self.registry.forget(handle);
        let mut desk = handle.desk();
        desk.gone = true;
        // A channel that was never opened is dropped with nothing called
        // on it, outside the lock.
        let waiting = mem::take(&mut desk.waiting);
        desk.answers.append(&mut self.last);
        desk.answers
            .extend(waiting.iter().map(|&(ticket, _)| (ticket, Err(code))));
        drop(desk);
        handle.answered.notify_all();
        drop(waiting);
    }
}

#[cfg(test)]
impl Handle {
    /// Keeps the link's thread for `join`.
    fn joins(&self, thread: thread::JoinHandle<()>) {
        *self.thread.lock().unwrap() = Some(thread);
    }
    /// How the link came to be.
    pub(crate) fn origin(&self) -> Origin {
        self.origin
    }
    /// Waits for the link's thread to end, once.
    pub(crate) fn join(&self) {
        let thread = self.thread.lock().unwrap().take();
        thread.expect("a thread not yet joined").join().unwrap();
    }
    /// The turns the link's thread has made.
    pub(crate) fn turns(&self) -> u64 {
        self.turns.load(Ordering::Relaxed)
    }
    /// The checks the link's thread has begun: one before each sleep, and
    /// one per CHECK_POLLS turns while it polls.
    pub(crate) fn checks(&self) -> u64 {
        self.checks.load(Ordering::SeqCst)
    }
    /// The thread's profile as it was at its latest clock turn, which comes
    /// before each of its sleeps.
    pub(crate) fn profile(&self) -> Profile {
        *self.profile.lock().unwrap()
    }
    /// Whether the link's thread sleeps, or is about to: not while it naps.
    pub(crate) fn asleep(&self) -> bool {
        self.asleep.load(Ordering::SeqCst) == SLEEPING
    }
    /// Whether the link's thread sleeps with nothing on its way to wake it:
    /// it found the word as it last saw it, and nothing has added to the
    /// word since. Unlike `asleep`, this is not true of a sleep that a wake
    /// already sent is about to end, so with no thread left to wake the
    /// link it stays true until the slice ends.
    pub(crate) fn rests(&self) -> bool {
        let word = self.word.load(Ordering::SeqCst);
        self.resting.load(Ordering::SeqCst) == marker(SLEEPING, word)
    }
    /// Makes each nap of the link's thread aim `length` past its start, in
    /// place of its pace's target, so the thread naps whenever its pace
    /// allows a nap, however long its turns take. A nap toward another
    /// channel's cells lasts `length`, even past LONGEST, so a test may
    /// make one last until a wake ends it; one beside a listening channel
    /// is capped as the product caps it.
    pub(crate) fn naps(&self, length: Duration) {
        let length = u64::try_from(length.as_nanos()).unwrap_or(u64::MAX);
        self.nap.store(length.max(1), Ordering::SeqCst);
    }
    /// The nap a test set (`naps`) in place of `paced`'s, starting at the
    /// call: None when it set none.
    fn test_nap(&self, paced: Pace) -> Option<pace::Nap> {
        let length = match self.nap.load(Ordering::SeqCst) {
            0 => return None,
            length => Duration::from_nanos(length),
        };
        let start = Instant::now();
        match paced {
            Pace::Capped(_) => Pace::Capped(start + length).nap(),
            _ => Some(pace::Nap {
                start,
                until: start + length,
            }),
        }
    }
}
/// `Handle::resting` for a thread that waits in `how` on word `seen`.
#[cfg(test)]
fn marker(how: u8, seen: u32) -> u64 {
    u64::from(how) << 32 | u64::from(seen)
}
#[cfg(test)]
impl Registry {
    /// The link of this key that is up, whatever its ID and whichever end
    /// made it: the one link to the peer over the route, which `ensure`
    /// returns.
    pub(crate) fn up(&self, key: &Key) -> Option<Arc<Handle>> {
        self.state().up(key)
    }
    /// The calls of `ensure` that wait for the one that settles `key`. A
    /// call is counted from the moment it can no longer make the link
    /// itself.
    pub(crate) fn waiting(&self, key: &Key) -> usize {
        let state = self.state();
        let own = state.pending(key).and_then(|pending| pending.own.as_ref());
        // The record's count, the call's own, and one for each call that
        // waits.
        own.map_or(0, |(making, _)| Arc::strong_count(making) - 2)
    }
    /// Whether this process's own call for `key` is under way, and whether
    /// it waits for the link the peer brings.
    pub(crate) fn calling(&self, key: &Key) -> Option<bool> {
        let state = self.state();
        let own = state.pending(key).and_then(|pending| pending.own.as_ref());
        own.map(|(_, stage)| *stage == Stage::Waiting)
    }
    /// Whether a link hello of the peer is answered under `key`.
    pub(crate) fn answers(&self, key: &Key) -> bool {
        self.state().answering(key)
    }
    /// Whether nothing is up and nothing under way in the registry.
    pub(crate) fn empty(&self) -> bool {
        let state = self.state();
        state.links.is_empty() && state.pending.is_empty()
    }
    /// The link of `key` as this process's own link hello makes it, on the
    /// RDMA device `device` and under `id`: a call of `ensure` with no
    /// limit, whose making adopts the queue pair of `setup`
    /// (`Attempt::adopt`). A key whose link is up returns that link, and
    /// leaves `setup` as it is.
    pub(crate) fn made(
        &'static self,
        key: Key,
        device: &CStr,
        id: [u8; 16],
        setup: endpoint::Setup,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
    ) -> Result<Arc<Handle>, c_int> {
        static RUNS: AtomicI32 = AtomicI32::new(0);
        let limit = Limit {
            stop: &RUNS,
            deadline: f64::INFINITY,
        };
        self.ensure(key, &limit, |attempt| {
            attempt.adopt(device, id, setup, fence, watch).map(Some)
        })
    }
    /// The link of `key` as a link hello of the peer makes it, under `id`:
    /// `answer`, which retires the link that is up under the key, and the
    /// adoption of the queue pair of `setup` (`Answering::adopt`), with the
    /// answer ended on return.
    pub(crate) fn answered(
        &'static self,
        key: Key,
        id: [u8; 16],
        setup: endpoint::Setup,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
    ) -> Result<Arc<Handle>, c_int> {
        self.answer(key)?.adopt(id, setup, fence, watch)
    }
}

#[cfg(test)]
#[path = "links_tests.rs"]
mod tests;
