//! The runner of one link (link.rs) whose queue pair carries several
//! channels: the link, the pool of its slab, and the channels open on it, by
//! number. A lane knows no role and no operation. A channel is one folder's
//! end of its exchange with the peer, a client's or a server's, and all the
//! lane knows of it is the `Channel` trait: the lane hands it each cell that
//! lands for it, lets it queue cells to send, and tells it when it ends.
//!
//! One thread runs a lane, and it alone posts on the queue pair and polls
//! its completion queues. `turn` never waits. A turn:
//!
//! 1. Feeds each open channel that has something its own peer handed it
//!    (`Channel::pending`), with no DATA turn, and posts the control cells
//!    it queued. A nap leaves cells to land, each copied out of the slab,
//!    so this lets a REQUEST the peer asked for during the nap leave ahead
//!    of that backlog. It is skipped while a channel waits for a pool slot,
//!    which takes the next free one first.
//! 2. Polls both completion queues and tops the receives up
//!    (`Link::collect`). Each cell that landed goes to the channel its
//!    header names, and its slot is back in the pool when `Channel::land`
//!    returns. A channel copies out what it keeps, so the receives never
//!    wait for a channel, and the two directions cannot hold each other up.
//! 3. Lets the open channels queue cells (`Channel::feed`), in rounds.
//! 4. Posts what is queued, control cells first (`Link::post`).
//!
//! So a cell queued for one that landed leaves in the same turn, and after
//! a turn either no cell waits or the SEND depth is in flight.
//!
//! What ends what:
//!
//! - A channel whose `land` fails closes, alone: the cell passed the link's
//!   checks, so the queue pair's state is known. The lane ends the channel,
//!   drops its cells that wait and remembers its number. A channel that
//!   finds its own fault while it queues cells asks for the same
//!   (`Outbox::close`).
//! - A channel that expects a cell from the peer (`Channel::busy`) and for
//!   which none landed for too long closes the same way, alone, with
//!   ETIMEDOUT (`stalled`). The lane notes for each open channel whether a
//!   cell landed for it, and the lane's runner, which has the clock, asks
//!   between turns. The silence is that channel's: cells that land for the
//!   link's other channels do not answer for it, and its end is not theirs.
//! - A cell for a channel that was open on this link and has closed is
//!   dropped: the peer may have sent it before it learned of the close. A
//!   number is never open twice on a link, so the lane keeps every number
//!   it closed.
//! - A cell for a channel that was never open on this link retires the
//!   link, as a cell that fails the link's own checks does, and so do a
//!   failed poll, a refused post and the lane's fence. Every open channel
//!   then ends as lost, and every later turn fails the same way.
//!
//! Channels queue their cells through an `Outbox`. REQUEST, ACK and FINAL
//! cells are always taken, and the link posts them before any DATA cell.
//! DATA cells are taken in turns, so that no channel fills the link's queue
//! ahead of the others. The channels form a cycle in the order of their
//! numbers, and a channel's turn is ROUND cells. The turn passes on when
//! the channel has queued them or has no more to queue. While the link's
//! queue holds WAITING cells no channel queues DATA, and the turn stays
//! where it is, with what is left of it. A round feeds every open channel
//! once, and a turn runs rounds until one queues no DATA cell or the bound
//! is reached.
//!
//! A channel takes the slot of each cell it sends from the pool
//! (`Outbox::take`). When the pool has none, the channel queues what it can
//! without one and fails nothing: its turn is set aside with what is left
//! of it, and every later round feeds it before the cycle, in the order the
//! channels found no slot. So the first channel that found no slot is the
//! first to take one when a SEND completes.
//!
//! Between turns the runner may nap through the wire time of the link's
//! SENDs, and the lane says how long (`pace`). A cell that lands during a
//! nap waits for its end: the completion queues have no completion
//! channel. So a channel that must take a cell of the peer's at once, or
//! that waits for a pool slot, says so, and why (`Channel::need`, `Hold`),
//! and the runner then polls, and neither naps nor sleeps. A channel that
//! knows how many of the peer's cells come before the next one it must
//! take at once says that instead, and the runner may nap until that cell
//! could land, at most AHEAD cells ahead. A channel whose next such cell
//! answers a DATA cell of its own names that cell, and the runner may nap
//! until the answer could land: no sooner than the cell has crossed and
//! the answer has crossed back. Once the cell's SEND completed the answer
//! may land at any moment, and the runner polls.
//!
//! A channel that listens for a cell of the peer's that may land at any
//! moment, a served session's next REQUEST, says that too
//! (`Need::Listen`). Beside a target of the link's own, its SENDs or
//! another channel's cells or answer, the runner naps toward that target
//! for pace.rs's LISTENING at most, so the cell waits no longer than that
//! and the timer's lateness. With no such target it polls, and it never
//! sleeps while a channel listens.
//!
//! A channel whose peer is another process of this Mac, as a mounted
//! folder's extension is, may have a bell that the runner's wait watches.
//! Before each wait the runner arms the channels (`Channel::arm`), so that
//! the peer rings the bell for what it hands the channel meanwhile, and a
//! channel that already has something keeps the runner from waiting. After
//! the wait the runner disarms them and tells each channel whose bell rang
//! (`Channel::rung`).
use super::{
    link::{Answer, Landed, Link, Turn},
    pool::Pool,
};
use crate::{cell, pace, protocol, verbs};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    ffi::c_int,
    mem,
    os::fd::{AsRawFd, OwnedFd},
    sync::Arc,
    time::Instant,
};

/// The channels a link has open at most.
pub(crate) const CHANNELS: usize = 32;
/// The DATA cells of a channel's turn.
pub(crate) const ROUND: usize = 16;
/// The SEND completions a nap targets at most while cells wait behind a full
/// SEND queue or a channel waits on a SEND threshold (`Channel::refill`): one
/// 1 MiB round (16 cells, ~105 us crossing, ~65 us nap after MARGIN), leaving
/// ~32+ cells (~230+ us) in flight as cushion against timer lateness.
pub(crate) const REFILL: usize = ROUND;
const CELL: usize = protocol::TLShareCellBytes as usize;
/// The cells the link's queue holds once no channel may add a DATA cell:
/// the SEND depth. A turn posts at most that many, so a lower bound could
/// leave SENDs unused that a channel has cells for, and a higher one only
/// puts more of one channel's cells ahead of a channel that has just
/// become ready.
pub(crate) const WAITING: usize = protocol::TLShareCellSendDepth as usize;
/// The SENDs the link keeps in flight at most.
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
/// The most of the peer's cells a nap toward one a channel waits for looks
/// ahead (`Need::Cells`). The thread verifies each cell that landed while
/// it napped once the nap ends, so a nap that let more land would leave it
/// a backlog to verify, and make it late to the cell it waited for. Sixteen cells, a batch's 1 MiB entry, cross in about 105 us,
/// so a nap toward them lasts at most about 58 us (pace.rs, MARGIN).
const AHEAD: u64 = 16;
// A round keeps one bit for each open channel.
const _: () = assert!(CHANNELS <= u32::BITS as usize);

/// Why a channel holds the thread that turns its lane polling
/// (`Need::Poll`): one bit for each cause, so the link's profile can count
/// what held each turn (links.rs). A turn may have several. The default is
/// no cause.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Hold(u8);
impl Hold {
    pub(crate) const NONE: Self = Self(0);
    /// A served session listens for its client's next REQUEST
    /// (`Need::Listen`), and nothing gives the thread a nap to cap, or
    /// another cause holds it too.
    pub(crate) const LISTEN: Self = Self(1 << 0);
    /// A served batch is within its successor's lead: the client's next
    /// REQUEST may come. No channel holds for this, since a batch names its
    /// successor cell instead (`Need::Answer`), so the profile's count of
    /// it stays zero.
    pub(crate) const TAIL: Self = Self(1 << 1);
    /// A served channel expects a write's DATA.
    pub(crate) const EXPECTS: Self = Self(1 << 2);
    /// A served channel's last feed found no pool slot.
    pub(crate) const STARVED: Self = Self(1 << 3);
    /// The cell an answer of the peer's waits for has crossed
    /// (`Need::Answer`).
    pub(crate) const ANSWER: Self = Self(1 << 4);
    /// A mounted folder's channel: a descriptor waits in its ring, a
    /// control cell is due and unsent, a write awaits its answer, its bell
    /// is not confirmed, or the cells it awaits give the nap no bound.
    pub(crate) const CLIENT: Self = Self(1 << 5);
    /// Whether every cause of `other` is one of these.
    pub(crate) fn has(self, other: Self) -> bool {
        self.0 & other.0 == other.0
    }
    pub(crate) fn is_empty(self) -> bool {
        self.0 == 0
    }
}
impl std::ops::BitOr for Hold {
    type Output = Self;
    fn bitor(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }
}
impl std::ops::BitOrAssign for Hold {
    fn bitor_assign(&mut self, other: Self) {
        self.0 |= other.0;
    }
}

/// A DATA cell of a channel's own whose landing lets the peer answer
/// (`Need::Answer`): cell `sequence` of request `request`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Trigger {
    pub(crate) request: u64,
    pub(crate) sequence: u64,
}

/// What a channel needs of the thread that turns its lane, between turns
/// (`Channel::need`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Need {
    /// Nothing at once: the thread may nap through the wire time of the
    /// link's SENDs.
    Idle,
    /// A cell of the peer's that the channel must take at once may land,
    /// or the channel waits for a pool slot: the thread polls. The hold
    /// says why, and is never empty.
    Poll(Hold),
    /// The channel listens for a cell of the peer's that it must take at
    /// once and that may land at any moment, a served session's next
    /// REQUEST, and needs nothing else of the thread. The thread naps
    /// toward the link's other targets for LISTENING at most
    /// (`Pace::Capped`), so that cell waits no longer than that and the
    /// timer's lateness. With no other target it polls (`Hold::LISTEN`),
    /// and it never sleeps.
    Listen,
    /// The next cell of the peer's that the channel must take at once
    /// answers this cell of the channel's own, and the peer sends it only
    /// once that cell landed. While the cell waits to be posted nothing
    /// bounds the nap but the link's own SENDs, and no post comes during
    /// one. While its SEND is in flight the thread may nap until the cell
    /// has crossed and the answer has crossed back. Once it completed the
    /// thread polls (`Hold::ANSWER`). The channel names, of its cells that
    /// an answer waits for, the one the lane took first, whose SEND the
    /// link posts and completes first.
    Answer(Trigger),
    /// The next cell of the peer's that the channel must take at once is
    /// the peer's nth from here, counting only those no poll has found:
    /// the thread may nap until that cell could land. Others' cells may
    /// come between, which only makes it land later.
    Cells(u64),
}
/// How the thread that turns a lane may wait after a turn (`Lane::pace`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Pace {
    /// A channel needs the thread: it polls, and neither naps nor sleeps.
    /// The hold has the causes of every channel that held it.
    Poll(Hold),
    /// No SEND can complete before this, nor can a cell land that a
    /// channel must take at once, and no channel needs the thread: a nap
    /// toward it delays nothing.
    Until(Instant),
    /// As Until, while a channel listens for a cell that may land at any
    /// moment (`Need::Listen`): a nap toward it lasts LISTENING at most
    /// (pace.rs), and the thread does not sleep.
    Capped(Instant),
    /// No SEND is on its way and no channel needs or listens for the
    /// thread: it polls for its keep-warm time, then sleeps. The only pace
    /// that sleeps.
    Open,
}
impl Pace {
    /// The nap toward the pace's target, from now: LISTENING at most for a
    /// capped pace, so a cell a channel listens for waits no longer than
    /// that and the timer's lateness, and LONGEST at most for another. None
    /// for a pace that does not nap, or a target too close for a nap.
    pub(crate) fn nap(self) -> Option<pace::Nap> {
        match self {
            Pace::Until(until) => pace::nap(until, pace::LONGEST),
            Pace::Capped(until) => pace::nap(until, pace::LISTENING),
            Pace::Poll(_) | Pace::Open => None,
        }
    }
}

/// What a mounted folder's channel leaves with its lane as it closes
/// (`Channel::forsake`).
#[derive(Default)]
pub(crate) struct Forsaken {
    /// The slots the channel kept, each with a cell that the folder's
    /// extension may still read.
    pub(crate) slots: Vec<u16>,
    /// The read end of the pipe whose write end the folder's extension
    /// keeps for as long as it maps the link's slab (link_client.rs,
    /// `Attachment::bind`): it reads the end of its stream once the
    /// extension unmapped the slab or its process is gone. None for a
    /// channel with no such pipe, whose slots nothing vouches for.
    pub(crate) held: Option<OwnedFd>,
}
impl Forsaken {
    /// Whether the folder's extension let the link's slab go: its end of
    /// the pipe is closed. A read that would wait, or fails, says no.
    fn let_go(&self) -> bool {
        let Some(held) = &self.held else {
            return false;
        };
        let mut byte = 0_u8;
        // SAFETY: a live descriptor that does not block, and one writable
        // byte.
        let read = unsafe { libc::read(held.as_raw_fd(), (&raw mut byte).cast(), 1) };
        read == 0
    }
}

/// One channel of a lane. The lane's thread makes every call, and no call
/// may wait.
pub(crate) trait Channel: Send {
    /// Takes a cell that landed for the channel. It passed the link's
    /// checks and no other: whether a request is open and expects it, and
    /// whether its payload is intact, are the channel's to check (checks 4
    /// and 5 in link.rs). The cell is in `cell.slot` of `pool`, its payload
    /// after the header's place, and the slot goes back to the pool when
    /// this returns, unless the channel keeps it (`kept`): any other channel
    /// copies out what it keeps.
    ///
    /// An error closes the channel and no other: the lane calls `end` with
    /// it, drops the channel's cells that wait, and drops the cells that
    /// still land for it. A channel keeps no slot in a call that fails.
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int>;
    /// Whether the channel kept the slot of the cell that its last `land`
    /// took, which returned no error: the lane asks once after each, and
    /// then leaves the slot to the channel, which gives it back to the
    /// pool's receives itself (`Pool::recycle`). Only a channel that hands
    /// cells over keeps one (`hands`).
    fn kept(&mut self) -> bool {
        false
    }
    /// Whether the channel is a mounted folder's, which keeps the cells of
    /// its reads in the slots where they landed and hands them to the
    /// folder's extension there (cells/agent_client.rs). The link adds an
    /// extent to its slab before such a channel opens (links.rs).
    fn hands(&self) -> bool {
        false
    }
    /// Takes what the channel leaves with its lane, as it closes: the lane
    /// calls this once, after `end` or in its place, for every channel
    /// that hands cells over (`hands`). The folder's extension may still
    /// read the cells in the slots, so the lane posts no receive in them
    /// again until the extension let the link's slab go (`Lane::reclaim`),
    /// or the lane's queue pair is gone (`Lane::release`).
    fn forsake(&mut self) -> Forsaken {
        Forsaken::default()
    }
    /// Queues what the channel has to send, through `out`. The lane calls
    /// this once in every round of every turn, whether or not the channel
    /// has anything, and once more at the start of a turn, with no room for
    /// DATA, when the channel says it has something pending (`pending`).
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>);
    /// The channel ended with `code`, and the lane calls nothing after
    /// this. With `lost` the link retired, and every channel on it ends:
    /// what the channel had in flight may or may not have landed. Without,
    /// the channel's own `land` failed or its `feed` asked the lane to close
    /// it (`Outbox::close`), and the link goes on.
    fn end(&mut self, code: c_int, lost: bool);
    /// Whether the channel expects a cell from the peer: the next cell of
    /// one of its open requests is the peer's to send. The link's thread
    /// asks between turns (`Lane::stalled`): such a channel for which no
    /// cell lands for too long is closed, alone, with ETIMEDOUT, so a peer
    /// that went quiet on a request does not keep the request, and the
    /// channel's place on the link, for ever. A channel that waits for its
    /// own side, to prepare cells or to hand them over, is not busy: that
    /// wait is its own to bound.
    fn busy(&self) -> bool;
    /// What the channel needs of the link's thread between turns, which
    /// asks after every turn (`Lane::pace`). A cell that lands while the
    /// thread naps waits for the nap's end, so a channel that may have one
    /// it must take at once says Poll, and so does one that waits for a
    /// pool slot, each with its cause. A channel that listens for a cell it
    /// must take at once that may come at any moment, and needs nothing
    /// else, says Listen, and the thread naps LISTENING at most, or polls
    /// when nothing else bounds a nap. A channel that counts the peer's
    /// cells to the next one it must take at once says Cells, and the
    /// thread naps no later than that cell could land. A channel whose next
    /// such cell answers a DATA cell of its own says Answer, and the thread
    /// naps no later than the answer could land. The channel must name that
    /// cell before the lane posts it, in the feed that queues it at the
    /// latest, or a nap planned meanwhile could pass the answer. A channel
    /// that says Idle lets the thread nap.
    fn need(&self) -> Need {
        Need::Idle
    }
    /// How many SEND completions this channel waits for before its next
    /// refill step: None when it waits for no threshold on its own SENDs.
    /// `Lane::pace` bounds a nap by the crossing of that many in-flight
    /// SENDs (and by REFILL while cells wait behind a full SEND queue), so
    /// a session waiting on its bound wakes on time instead of sleeping
    /// through the whole SEND depth.
    fn refill(&self) -> Option<usize> {
        None
    }
    /// Whether the channel's peer, another process of this Mac, has handed
    /// it something that a `feed` would take and send at once. The lane
    /// then feeds the channel at the start of its next turn, before the
    /// cells that landed, with no DATA turn (the module's step 1), and
    /// feeds it again after the landing as every turn does. A channel that
    /// must not take what it has before the landing, because a cell that
    /// may be landing changes whether it may, says false. A channel with no
    /// such peer says false.
    fn pending(&self) -> bool {
        false
    }
    /// The link's thread is about to nap or sleep, as its wait `wait`, a
    /// number that is never 0: a channel whose peer is another process of
    /// this Mac, with a bell the thread watches, tells the peer so, and the
    /// peer then rings the bell for what it hands the channel. Whether the
    /// peer has already handed the channel something it has not taken, in
    /// which case the thread does not wait. A channel with no such peer
    /// says false.
    fn arm(&self, _wait: u32) -> bool {
        false
    }
    /// The link's thread waits no more: the peer rings nothing.
    fn disarm(&self) {}
    /// The channel's bell rang during the thread's wait, which ended at
    /// `woke` (CLOCK_UPTIME_RAW, in nanoseconds): the channel reads what the
    /// bell holds, without waiting, and may time what it takes in the next
    /// turn from that wake, up to that turn's `turned`.
    fn rung(&mut self, _woke: u64) {}
    /// The turn is over, and every feed of it was made: a channel that
    /// timed what it took from a wake (`rung`) stops, so that wake times
    /// all its first turn takes, whichever of the turn's feeds takes it,
    /// and nothing a later turn takes.
    fn turned(&mut self) {}
    /// Called on the turns that read the clock: a channel whose bell has
    /// not yet carried its peer's first datagram reads it, without waiting.
    fn listen(&mut self) {}
}

/// What a channel queues its cells through, for one call of its `feed`.
pub(crate) struct Outbox<'a> {
    link: &'a mut Link,
    pool: &'a Pool,
    channel: u32,
    /// The DATA cells the channel may still queue in this call.
    room: usize,
    /// Whether any SEND completed or was posted on the link since the last
    /// turn's first feed round.
    link_changed: bool,
    /// The pool had no slot when the channel asked for one.
    starved: bool,
    /// What the channel asked the lane to close it with.
    closing: Option<c_int>,
}
impl Outbox<'_> {
    /// The channel's number, which the header of each of its cells carries.
    /// The lane writes it into every header a channel queues, and a channel
    /// that builds a header of its own names it.
    pub(crate) fn channel(&self) -> u32 {
        self.channel
    }
    /// Takes a free slot of the lane's pool for a cell of the channel. The
    /// slot is the channel's: it writes the payload after the header's
    /// place, keeps the slot's dirty watermark true (pool.rs), and queues
    /// the cell or gives the slot back.
    ///
    /// None when the pool has no slot. The channel queues what it can
    /// without one, and the lane feeds it first in the rounds that follow.
    pub(crate) fn take(&mut self) -> Option<u16> {
        let mut slot = [0];
        if self.pool.take(&mut slot) {
            Some(slot[0])
        } else {
            self.starved = true;
            None
        }
    }
    /// Takes a free slot for a control cell (REQUEST, ACK, CANCEL or FINAL),
    /// preferring the pool's clean sub-pool so `Link::post` skips zeroing up
    /// to 64 KiB of trailing padding, and falling back to a general slot in
    /// the same lock acquisition. Marks the channel starved when none is free.
    pub(crate) fn take_control(&mut self) -> Option<u16> {
        if let Some(slot) = self.pool.take_control() {
            Some(slot)
        } else {
            self.starved = true;
            None
        }
    }
    /// Takes `out.len()` free slots of the lane's pool at once, all or none:
    /// false when the pool has fewer, which marks the channel starved as
    /// `take` does.
    pub(crate) fn take_all(&mut self, out: &mut [u16]) -> bool {
        if self.pool.take(out) {
            true
        } else {
            self.starved = true;
            false
        }
    }
    /// Whether any SEND completed or was posted on the link since the
    /// previous turn's first feed round: channels with no queued work of
    /// their own can skip refreshing their link ledger when false.
    pub(crate) fn link_changed(&self) -> bool {
        self.link_changed
    }
    /// The DATA cells the channel may still queue in this call: what is
    /// left of its turn, or less when the link's queue is near its bound.
    pub(crate) fn room(&self) -> usize {
        self.room
    }
    /// Queues a REQUEST, ACK or FINAL cell, which is always taken: the link
    /// owns `slot` from here and posts the cell before every DATA cell that
    /// waits. The lane writes the channel's number into the header.
    pub(crate) fn control(&mut self, slot: u16, header: cell::Header) {
        let channel = self.channel;
        self.link.control(slot, cell::Header { channel, ..header });
    }
    /// Queues a DATA cell after the DATA cells queued before it, as
    /// `control` queues the others. False with no room left, and the slot
    /// stays the channel's.
    pub(crate) fn data(&mut self, slot: u16, header: cell::Header) -> bool {
        if self.room == 0 {
            return false;
        }
        self.room -= 1;
        let channel = self.channel;
        self.link.data(slot, cell::Header { channel, ..header });
        true
    }
    /// The channel's cells of `request`, of any kind, that are queued and
    /// not posted or posted and not completed.
    pub(crate) fn owed(&self, request: u64) -> usize {
        self.link.owed(self.channel, request)
    }
    /// Those of the cells `owed` counts that are queued and not posted.
    pub(crate) fn unsent(&self, request: u64) -> usize {
        self.link.unsent_of(self.channel, request)
    }
    /// Drops the channel's DATA cells of `request` that wait, and gives
    /// their slots back to the pool: how many. A cell already posted stays
    /// in flight. A channel that ends a request this way queues its FINAL
    /// after no DATA of it.
    pub(crate) fn drop_data(&mut self, request: u64) -> usize {
        self.link.drop_data(self.channel, request, self.pool)
    }
    /// Asks the lane to close the channel with `code`, for a fault the
    /// channel finds while it queues cells and not in a cell that landed.
    /// Once this call of `feed` returns the lane feeds the channel no more,
    /// and at the end of the turn's rounds, or of its first step, it closes
    /// it as it closes a channel whose `land` failed: it calls `end` with
    /// `code`, not as lost, drops the channel's cells that wait, those this
    /// call queued among them, and drops the cells that still land for it.
    /// The link and its other channels go on. The first code asked for
    /// stands.
    pub(crate) fn close(&mut self, code: c_int) {
        self.closing.get_or_insert(code);
    }
}

/// An open channel: its number, and what the lane calls.
type Open = (u32, Box<dyn Channel>);
/// What the lane knows of an open channel's cells from the peer.
#[derive(Default)]
struct Heard {
    /// A cell landed for the channel since `stalled` last asked.
    landed: bool,
    /// Since when, on the runner's clock, the channel has expected a cell
    /// and none landed for it: the time `stalled` last found it owed
    /// nothing or heard. None until `stalled` first asks.
    quiet: Option<f64>,
}
/// What one call of a channel's `feed` did.
struct Fed {
    /// The DATA cells the channel was let queue, and how many it queued.
    room: usize,
    used: usize,
    /// The pool had no slot for it.
    starved: bool,
    /// What the channel asked the lane to close it with.
    closing: Option<c_int>,
}
impl Fed {
    /// What is left of a turn of `turn` DATA cells when the call left it
    /// unfinished: the pool had no slot, or the link's bound held back DATA
    /// the channel had. None when the turn is over.
    fn left(&self, turn: usize) -> Option<usize> {
        let held = self.used == self.room && self.room < turn;
        (self.starved || held).then_some(turn - self.used)
    }
}
/// Feeds one channel, which may queue `turn` DATA cells or as many as the
/// link's queue has room for.
fn feed(link: &mut Link, pool: &Pool, open: &mut Open, turn: usize, link_changed: bool) -> Fed {
    let room = turn.min(WAITING.saturating_sub(link.unsent()));
    let mut out = Outbox {
        link,
        pool,
        channel: open.0,
        room,
        link_changed,
        starved: false,
        closing: None,
    };
    open.1.feed(pool, &mut out);
    Fed {
        room,
        used: room - out.room,
        starved: out.starved,
        closing: out.closing,
    }
}
/// A channel leaves the lane: what a mounted folder's leaves is kept.
fn leave(forsaken: &mut Vec<Forsaken>, channel: &mut dyn Channel) {
    if channel.hands() {
        forsaken.push(channel.forsake());
    }
}
fn find(channels: &[Open], number: u32) -> Result<usize, usize> {
    channels.binary_search_by_key(&number, |open| open.0)
}

pub(crate) struct Lane {
    link: Link,
    pool: Arc<Pool>,
    /// The open channels, in the order of their numbers.
    channels: Vec<Open>,
    /// The number of every channel that was open on the link and closed.
    closed: BTreeSet<u32>,
    /// What was heard for each open channel, by its number.
    heard: BTreeMap<u32, Heard>,
    /// The channels the pool had no slot for, oldest first, each with what
    /// is left of its turn.
    starved: VecDeque<(u32, usize)>,
    /// What the mounted folders' channels that closed left
    /// (`Channel::forsake`), one for each: its slots hold cells that the
    /// folder's extension may still read, so none is posted or given out
    /// again until the extension let the slab go (`reclaim`) or the queue
    /// pair is gone (`release`).
    forsaken: Vec<Forsaken>,
    /// The channel whose turn it is, or the next open one in the cycle,
    /// and what is left of that turn.
    next: u32,
    left: usize,
    /// Whether the link posted any SEND since the previous turn's feed.
    posted: bool,
    /// Zero, or what retired the lane, which every later turn returns.
    failed: c_int,
}
impl Lane {
    /// The lane of a new queue pair, with no channel open. `pool` is the
    /// pool of the queue pair's registered slab, with slots of at least
    /// TLShareCellBytes.
    pub(crate) fn new(pool: Arc<Pool>) -> Self {
        Self {
            link: Link::new(),
            pool,
            channels: Vec::new(),
            closed: BTreeSet::new(),
            heard: BTreeMap::new(),
            starved: VecDeque::new(),
            forsaken: Vec::new(),
            next: 0,
            left: ROUND,
            posted: false,
            failed: 0,
        }
    }
    /// Posts the link's first receives, before the peer may send a cell. An
    /// error retires the lane: a refused post's, or EINVAL for a pool whose
    /// slots hold no cell.
    pub(crate) fn start<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
    ) -> Result<(), c_int> {
        if self.failed != 0 {
            return Err(self.failed);
        }
        self.link
            .start(r, &self.pool)
            .map_err(|code| self.retire(r, code))
    }
    /// Opens channel `number` on the link: its cells land in `channel` from
    /// the next turn on. EINVAL for number 0, which no cell carries; EEXIST
    /// for a number that is open or was open on this link; EMFILE with
    /// CHANNELS channels open; and what retired the lane. On an error the
    /// channel is dropped with nothing called on it.
    pub(crate) fn attach(&mut self, number: u32, channel: Box<dyn Channel>) -> Result<(), c_int> {
        if self.failed != 0 {
            return Err(self.failed);
        }
        if number == 0 {
            return Err(libc::EINVAL);
        }
        let Err(at) = find(&self.channels, number) else {
            return Err(libc::EEXIST);
        };
        if self.closed.contains(&number) {
            return Err(libc::EEXIST);
        }
        if self.channels.len() == CHANNELS {
            return Err(libc::EMFILE);
        }
        self.channels.insert(at, (number, channel));
        self.heard.insert(number, Heard::default());
        Ok(())
    }
    /// Closes channel `number` and hands it back, with nothing called on
    /// it: its cells that wait are dropped, those already posted stay in
    /// flight, and the cells that still land for it are dropped. None when
    /// the channel is not open.
    pub(crate) fn detach(&mut self, number: u32) -> Option<Box<dyn Channel>> {
        let at = find(&self.channels, number).ok()?;
        let (_, mut channel) = self.channels.remove(at);
        leave(&mut self.forsaken, channel.as_mut());
        self.closed.insert(number);
        self.forget(number);
        Some(channel)
    }
    /// Drops what the lane holds for a channel that closed: its cells that
    /// wait, its place among the channels the pool had no slot for, and
    /// what was heard for it.
    fn forget(&mut self, number: u32) {
        self.link.drop_channel(number, &self.pool);
        self.starved.retain(|&(of, _)| of != number);
        self.heard.remove(&number);
    }
    /// Closes, alone, each open channel that expects a cell from the peer
    /// (`Channel::busy`) and for which none landed for `stall` seconds of
    /// the caller's clock, which reads `now`: how many. Each ends with
    /// ETIMEDOUT, not as lost, as a channel whose `land` failed ends: its
    /// cells that wait are dropped, and the cells that still land for it.
    /// The link and its other channels go on.
    ///
    /// The lane's runner calls this between turns. A channel's time starts
    /// again at each call that finds a cell landed for it since the call
    /// before, or finds it expecting none.
    pub(crate) fn stalled(&mut self, now: f64, stall: f64) -> usize {
        if self.failed != 0 {
            return 0;
        }
        let mut silent = Vec::new();
        for (number, channel) in &self.channels {
            let heard = self.heard.entry(*number).or_default();
            if mem::take(&mut heard.landed) || !channel.busy() {
                heard.quiet = Some(now);
            } else if now - *heard.quiet.get_or_insert(now) >= stall {
                silent.push(*number);
            }
        }
        for &number in &silent {
            if let Ok(at) = find(&self.channels, number) {
                let (_, mut channel) = self.channels.remove(at);
                channel.end(libc::ETIMEDOUT, false);
                leave(&mut self.forsaken, channel.as_mut());
                self.closed.insert(number);
            }
            self.forget(number);
        }
        silent.len()
    }
    /// One turn of the lane, which never waits: what the link took from
    /// its completion queues. Each channel whose peer had handed it
    /// something was fed first and what it queued posted, then each cell
    /// that landed went to its channel, every open channel was fed, and
    /// what they queued is posted while the SEND depth allows: when this
    /// returns Ok, either `unsent` is zero or the SEND depth is in flight.
    ///
    /// The first step polls no completion queue and posts no receive, so
    /// the earliest the peer's next cell can land (`Link::landing`) is
    /// still taken from the turn's poll, which comes after it.
    ///
    /// An error retired the lane, and every later turn returns it. EPROTO
    /// is a completion or a cell that failed the link's checks, or a cell
    /// for a channel that was never open on the link. EIO is a failed poll.
    /// ENOTCONN is a fenced lane. Any other is a refused post's.
    pub(crate) fn turn<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
    ) -> Result<Turn, c_int> {
        if self.failed != 0 {
            return Err(self.failed);
        }
        // An idle link posts nothing, so no refused post would show it the
        // fence.
        if r.fenced() {
            return Err(self.retire(r, libc::ENOTCONN));
        }
        self.early(r).map_err(|code| self.retire(r, code))?;
        let turn = self.collect(r).map_err(|code| self.retire(r, code))?;
        let changed = turn.completed != 0 || mem::take(&mut self.posted);
        self.feed(changed);
        for open in &mut self.channels {
            open.1.turned();
        }
        let before = self.link.in_flight();
        let posted = self.link.post(r, &self.pool);
        self.posted = self.link.in_flight() > before;
        posted.map_err(|code| self.retire(r, code))?;
        Ok(turn)
    }
    /// The first step of a turn: each open channel whose peer has handed it
    /// something (`Channel::pending`) is fed, with no DATA turn, and what
    /// it queued is posted, ahead of the cells that wait to land. The
    /// cycle of DATA turns is left as it is. Nothing while a channel waits
    /// for a pool slot: that one takes the next free slot, and none comes
    /// back before the turn's poll. A channel fed here that finds no slot
    /// is set aside with a whole turn, as one the rounds find short is, and
    /// one that asks to close closes at once, before its cells land. A
    /// refused post's error is the turn's.
    fn early<B: verbs::Backend>(&mut self, r: &verbs::Runtime<'_, B>) -> Result<(), c_int> {
        if !self.starved.is_empty() {
            return Ok(());
        }
        let Self {
            link,
            pool,
            channels,
            starved,
            ..
        } = self;
        let pool: &Pool = pool;
        let mut closing: Vec<(u32, c_int)> = Vec::new();
        let mut fed = false;
        for open in channels.iter_mut() {
            if !open.1.pending() {
                continue;
            }
            fed = true;
            let done = feed(link, pool, open, 0, false);
            if let Some(code) = done.closing {
                closing.push((open.0, code));
            } else if done.starved {
                starved.push_back((open.0, ROUND));
            }
        }
        self.shut(closing);
        if !fed {
            return Ok(());
        }
        let before = self.link.in_flight();
        let posted = self.link.post(r, &self.pool);
        self.posted |= self.link.in_flight() > before;
        posted
    }
    /// The second step of a turn: each cell that landed goes to the channel
    /// its header names.
    fn collect<B: verbs::Backend>(&mut self, r: &verbs::Runtime<'_, B>) -> Result<Turn, c_int> {
        let Self {
            link,
            pool,
            channels,
            closed,
            heard,
            forsaken,
            ..
        } = self;
        let pool: &Pool = pool;
        // The channels whose `land` failed in this turn.
        let mut failed = Vec::new();
        let turn = link.collect(r, pool, &mut |cell| {
            let number = cell.header.channel;
            let Ok(at) = find(channels, number) else {
                // A channel that closed, whose late cells are dropped, or
                // one the queue pair never carried, whose slot the link
                // keeps.
                let late = closed.contains(&number);
                if late {
                    pool.give(&[cell.slot]);
                }
                return late;
            };
            if let Some(heard) = heard.get_mut(&number) {
                heard.landed = true;
            }
            let landed = channels[at].1.land(pool, cell);
            if landed.is_err() || !channels[at].1.kept() {
                pool.give(&[cell.slot]);
            }
            if let Err(code) = landed {
                let (_, mut channel) = channels.remove(at);
                channel.end(code, false);
                leave(forsaken, channel.as_mut());
                closed.insert(number);
                failed.push(number);
            }
            true
        });
        for number in failed {
            self.forget(number);
        }
        turn
    }
    /// The third step of a turn: rounds of the open channels, until one
    /// queues no DATA cell or the link's queue holds WAITING cells. The
    /// channels that asked to close are then closed.
    fn feed(&mut self, mut changed: bool) {
        let Self {
            link,
            pool,
            channels,
            starved,
            next,
            left,
            ..
        } = self;
        let pool: &Pool = pool;
        let count = channels.len();
        if count == 0 {
            return;
        }
        // The channels that asked to close in this turn, each with its
        // code. They stay in their places until the rounds are over, and no
        // later round feeds them.
        let mut closing: Vec<(u32, c_int)> = Vec::new();
        let asked = |closing: &[(u32, c_int)], number| closing.iter().any(|&(of, _)| of == number);
        loop {
            let mut queued = 0;
            // One bit for each channel this round has fed, by its place.
            let mut fed = 0_u32;
            // The channels the pool had no slot for go first, oldest first,
            // each with what is left of its turn. One that is still short
            // keeps its place.
            for _ in 0..starved.len() {
                let Some((number, turn)) = starved.pop_front() else {
                    break;
                };
                let Ok(at) = find(channels, number) else {
                    continue;
                };
                if asked(&closing, number) {
                    continue;
                }
                let done = feed(link, pool, &mut channels[at], turn, changed);
                fed |= 1 << at;
                if let Some(code) = done.closing {
                    closing.push((number, code));
                    continue;
                }
                queued += done.used;
                if let Some(rest) = done.left(turn) {
                    starved.push_back((number, rest));
                }
            }
            // Then the cycle, from the channel whose turn it is. The turn
            // passes on until the link's bound holds a channel's DATA back:
            // it stays there, and the channels after it queue no DATA.
            let start = channels.partition_point(|open| open.0 < *next) % count;
            if channels[start].0 != *next {
                *left = ROUND;
            }
            let mut held = None;
            for step in 0..count {
                let at = (start + step) % count;
                // A channel fed above has its turn set aside: the cycle
                // passes it, as it passes one that asked to close.
                let number = channels[at].0;
                if fed & (1 << at) != 0 || asked(&closing, number) {
                    continue;
                }
                let turn = match (held, step) {
                    (Some(_), _) => 0,
                    (None, 0) => *left,
                    (None, _) => ROUND,
                };
                let done = feed(link, pool, &mut channels[at], turn, changed);
                if let Some(code) = done.closing {
                    // What it queued is dropped below: it took no turn.
                    closing.push((number, code));
                    continue;
                }
                queued += done.used;
                match done.left(turn) {
                    // The pool had no slot: the turn is set aside, and
                    // the cycle goes on.
                    Some(rest) if done.starved => starved.push_back((number, rest)),
                    Some(rest) if held.is_none() => held = Some((number, rest)),
                    _ => {}
                }
            }
            // Subsequent rounds in the same turn observe no new completions or
            // posts since round 1.
            changed = false;
            // With no turn held, the round was the whole cycle.
            (*next, *left) = held.unwrap_or((channels[start].0, ROUND));
            if queued == 0 || link.unsent() >= WAITING {
                break;
            }
        }
        self.shut(closing);
    }
    /// Closes each channel that asked to close while it was fed
    /// (`Outbox::close`), alone, with the code it gave first, as one whose
    /// `land` failed closes: it ends, not as lost, its cells that wait are
    /// dropped, those it queued in that call among them, and so are the
    /// cells that still land for it.
    fn shut(&mut self, closing: Vec<(u32, c_int)>) {
        for &(number, code) in &closing {
            if let Ok(at) = find(&self.channels, number) {
                let (_, mut channel) = self.channels.remove(at);
                channel.end(code, false);
                leave(&mut self.forsaken, channel.as_mut());
                self.closed.insert(number);
            }
        }
        for (number, _) in closing {
            self.forget(number);
        }
    }
    /// Ends the lane with `code`, unless something already ended it: every
    /// open channel ends as lost.
    fn close(&mut self, code: c_int) -> c_int {
        if self.failed == 0 {
            self.failed = code;
            self.starved.clear();
            self.heard.clear();
            for (_, mut channel) in self.channels.drain(..) {
                channel.end(code, true);
                leave(&mut self.forsaken, channel.as_mut());
            }
        }
        self.failed
    }
    /// Retires the lane with `code` and fences it, so that nothing posts
    /// on its queue pair again: every open channel ends with `code`, as
    /// lost, and every later turn returns it. A lane that already retired
    /// keeps its first code, which this returns.
    pub(crate) fn retire<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        code: c_int,
    ) -> c_int {
        r.fence();
        self.close(code)
    }
    /// Gives every slot the link holds back to the pool: those of its
    /// receives, of its SENDs in flight and of its cells that wait, and
    /// those its channels kept and left with. A lane that had not retired
    /// ends with ENOTCONN.
    ///
    /// The pool then only counts: with the queue pair gone nothing is
    /// posted in a slot again, so a cell an extension still reads in the
    /// slab stays as it is for as long as the extension maps the slab.
    ///
    /// # Safety
    /// The lane's queue pair is gone, so no receive or SEND names a slot.
    pub(crate) unsafe fn release(&mut self) {
        self.close(libc::ENOTCONN);
        // SAFETY: the caller's.
        unsafe { self.link.retire(&self.pool) };
        while let Some(slot) = self.pool.reuse() {
            self.pool.give(&[slot]);
        }
        for left in mem::take(&mut self.forsaken) {
            self.pool.give(&left.slots);
        }
    }
    /// Gives back to the pool the slots of each mounted folder whose
    /// channel closed and whose extension has let the link's slab go
    /// since: how many folders'. Each leaves its extent of the slab to the
    /// next folder (links.rs, `Runner::open`). A folder whose extension
    /// still maps the slab keeps its slots: no timer takes them, since a
    /// slot posted under a reader would hand a caller another file's
    /// bytes.
    pub(crate) fn reclaim(&mut self) -> usize {
        let pool = &self.pool;
        let before = self.forsaken.len();
        self.forsaken.retain(|left| {
            if !left.let_go() {
                return true;
            }
            pool.give(&left.slots);
            false
        });
        before - self.forsaken.len()
    }
    /// What retired the lane, if anything did.
    pub(crate) fn retired(&self) -> Option<c_int> {
        (self.failed != 0).then_some(self.failed)
    }
    /// How many channels are open.
    #[cfg(test)]
    pub(crate) fn open(&self) -> usize {
        self.channels.len()
    }
    /// What open channel `number` needs of the thread (`Channel::need`).
    /// Only tests ask.
    #[cfg(test)]
    pub(crate) fn need(&self, number: u32) -> Option<Need> {
        let at = find(&self.channels, number).ok()?;
        Some(self.channels[at].1.need())
    }
    /// Whether an open channel expects a cell from the peer
    /// (`Channel::busy`): the link's thread does not sleep then, so the
    /// cell is taken when it lands and not up to a slice later.
    pub(crate) fn busy(&self) -> bool {
        self.channels.iter().any(|(_, channel)| channel.busy())
    }
    /// How the link's thread may wait after a turn: Poll when an open
    /// channel needs it to (`Channel::need`), or when the cell a channel's
    /// awaited answer follows has crossed, with every such channel's cause.
    /// Otherwise, when nothing waits to be posted before SENDs complete,
    /// until the earliest of three: the SENDs in flight can have crossed,
    /// the peer's cell that a channel waits for can land (`Need::Cells`),
    /// AHEAD cells ahead at most and no further than the receives posted,
    /// and the peer's answer a channel waits for can land (`Need::Answer`).
    /// While a channel listens (`Need::Listen`) that wait is Capped, and
    /// with none of the three it is Poll with LISTEN: the thread then has
    /// nothing to nap toward, and must not sleep while the cell it listens
    /// for may land. With none and no listener, Open.
    pub(crate) fn pace(&self) -> Pace {
        // Every channel is asked, so the hold names each cause that held
        // the thread, and not only the first channel's.
        let mut held = false;
        let mut hold = Hold::NONE;
        let mut listens = false;
        // The fewest of the peer's cells to one a channel must take.
        let mut ahead: Option<u64> = None;
        // The earliest an answer a channel waits for can land.
        let mut answer: Option<Instant> = None;
        // The fewest SEND completions a channel waits for to refill.
        let mut refill: Option<usize> = None;
        for (number, channel) in &self.channels {
            if let Some(cells) = channel.refill() {
                refill = Some(refill.map_or(cells, |fewest| fewest.min(cells)));
            }
            match channel.need() {
                Need::Poll(cause) => {
                    held = true;
                    hold |= cause;
                }
                Need::Listen => listens = true,
                Need::Cells(cells) => ahead = Some(ahead.map_or(cells, |fewest| fewest.min(cells))),
                Need::Answer(cell) => {
                    match self.link.answer(*number, cell.request, cell.sequence) {
                        Answer::Crossed => {
                            held = true;
                            hold |= Hold::ANSWER;
                        }
                        Answer::Lands(at) => {
                            answer = Some(answer.map_or(at, |earliest| earliest.min(at)))
                        }
                        // Cells wait only with the SEND depth in flight, whose
                        // crossing bounds the nap, and no post comes during one.
                        Answer::Unsent => {}
                    }
                }
                Need::Idle => {}
            }
        }
        // A listener counts among the causes of a turn others held.
        let listen = if listens { Hold::LISTEN } else { Hold::NONE };
        if held {
            debug_assert!(!hold.is_empty(), "a channel held the thread with no cause");
            return Pace::Poll(hold | listen);
        }
        // With nothing to nap toward, a listener holds the thread polling,
        // as a sleep would leave its cell up to a slice late.
        let open = if listens {
            Pace::Poll(Hold::LISTEN)
        } else {
            Pace::Open
        };
        // After a turn either no cell waits or the SEND depth is in
        // flight: nothing is posted until SENDs complete.
        let blocked = self.unsent() == 0 || self.in_flight() as usize == SENDS;
        if !blocked {
            return open;
        }
        let landing = match ahead {
            None => None,
            // A cell past the receives posted lands only once the thread
            // posts more, and with none posted it must post them first.
            // Only a mounted folder's channel counts cells.
            Some(cells) => match cells.min(AHEAD).min(self.link.posted() as u64) {
                0 => return Pace::Poll(Hold::CLIENT | listen),
                cells => match self.link.landing(cells) {
                    Some(landing) => Some(landing),
                    None => return Pace::Poll(Hold::CLIENT | listen),
                },
            },
        };
        // When cells wait behind a full SEND queue, or a channel waits for
        // its own SENDs to reach a threshold (`Channel::refill`), bound the
        // nap by the crossing of that many in-flight SENDs (at most REFILL
        // while cells wait) instead of all SENDs in flight.
        let mut send_cells = refill;
        if self.unsent() > 0 {
            send_cells = Some(send_cells.map_or(REFILL, |cells| cells.min(REFILL)));
        }
        let crossed = self.crossed().map(|crossed| {
            let Some(want) = send_cells else {
                return crossed;
            };
            let in_flight = self.in_flight() as usize;
            if in_flight == 0 {
                return crossed;
            }
            let want = want.clamp(1, in_flight);
            let behind = (in_flight - want) as u64 * CELL as u64;
            let lead = pace::crossed(crossed, behind).saturating_duration_since(crossed);
            crossed.checked_sub(lead).unwrap_or(crossed)
        });
        let bounds = [crossed, landing, answer];
        match bounds.into_iter().flatten().min() {
            Some(until) if listens => Pace::Capped(until),
            Some(until) => Pace::Until(until),
            None => open,
        }
    }
    /// Arms every open channel for the thread's wait `wait`
    /// (`Channel::arm`): whether a channel's peer has already handed it
    /// something, so that the thread must not wait. The channels after that
    /// one are not armed.
    pub(crate) fn arm(&self, wait: u32) -> bool {
        self.channels.iter().any(|(_, channel)| channel.arm(wait))
    }
    /// Disarms every open channel once the thread waits no more.
    pub(crate) fn disarm(&self) {
        for (_, channel) in &self.channels {
            channel.disarm();
        }
    }
    /// Tells channel `number` that its bell rang during a wait that ended
    /// at `woke` (`Channel::rung`). A channel that is no longer open is
    /// passed over.
    pub(crate) fn rung(&mut self, number: u32, woke: u64) {
        if let Ok(at) = find(&self.channels, number) {
            self.channels[at].1.rung(woke);
        }
    }
    /// Lets every open channel read a bell whose first datagram has not
    /// come (`Channel::listen`).
    pub(crate) fn listen(&mut self) {
        for (_, channel) in &mut self.channels {
            channel.listen();
        }
    }
    /// The pool of the lane's slab.
    pub(crate) fn pool(&self) -> &Arc<Pool> {
        &self.pool
    }
    /// The SENDs posted and not completed.
    pub(crate) fn in_flight(&self) -> u32 {
        self.link.in_flight()
    }
    /// The cells queued and not posted: after a turn, zero unless the SEND
    /// depth is in flight.
    pub(crate) fn unsent(&self) -> usize {
        self.link.unsent()
    }
    /// The earliest every SEND in flight can have crossed the link, for a
    /// thread that has nothing to do until then (pace.rs); None with none
    /// in flight.
    pub(crate) fn crossed(&self) -> Option<Instant> {
        self.link.crossed()
    }
}

#[cfg(test)]
#[path = "lane_tests.rs"]
mod tests;
