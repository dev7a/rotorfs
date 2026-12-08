//! One queue pair under the fixed-length cell rules: the only code that
//! posts on it and polls its completion queues. Every SEND and every
//! receive is exactly TLShareCellBytes, in a slot of the pool, and a work
//! request's ID is its slot's index.
//!
//! A link knows no role, no operation and no channel: the cells of every
//! channel its queue pair carries share its two queues and its one count of
//! cells in each direction. Its caller queues cells to send and takes a
//! turn, which never waits, in two halves: `collect` takes what completed,
//! hands each cell that landed to the caller and keeps up to
//! TLShareCellReceiveDepth receives posted, and `post` posts queued cells
//! while fewer than TLShareCellSendDepth SENDs are in flight, REQUEST, ACK
//! and FINAL cells before DATA cells that wait. The caller queues cells for
//! what landed between the two. Every wait is its caller's, built around a
//! turn, so no thread waits to send without also receiving. The link tells
//! a waiting caller the earliest its SENDs in flight can have crossed
//! (`crossed`), the earliest the peer's next cells can land (`landing`), and
//! the earliest the peer's answer to one DATA cell of its own can land
//! (`answer`).
//!
//! A cell that lands is checked before the caller sees it (checks 1 and 2):
//! its completion succeeded at exactly TLShareCellBytes, its header decodes,
//! and its linkSequence is the last cell's plus one. Check 3 is the
//! caller's, which knows the channels the queue pair carries: it says of
//! each cell it is handed whether it carries that cell's channel. A cell
//! that fails one of the three retires the link: the lane is fenced, and
//! that turn and every later one fail with EPROTO. Whether the request is
//! open and expects the cell (check 4), and whether the payload is intact
//! (check 5), are the caller's to check.
//!
//! A slot is in one place at a time (pool.rs). The link takes the slots of
//! its receives from the pool, and the caller owns the slot of each cell
//! handed to it whose channel it carries. The caller takes the slot of a
//! cell it sends, and the link owns it from `control` or `data` until its
//! SEND completes, then gives it back to the pool. A link holds what it has
//! posted or queued until `retire`.
use super::pool::Pool;
use crate::{cell, crc, ibv, pace, protocol, queue, verbs};
use std::{collections::VecDeque, ffi::c_int, ptr, slice, time::Instant};

const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
// One poll's records serve either queue.
const _: () = assert!(SENDS <= RECEIVES);

/// One cell that landed and passed the link's checks: the slot it is in,
/// which its receiver owns once it says it carries the cell's channel, and
/// its header. The payload follows the header in the slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Landed {
    pub(crate) slot: u16,
    pub(crate) header: cell::Header,
}
/// What one turn took from the completion queues: the cells that landed,
/// and the SENDs that completed.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct Turn {
    pub(crate) landed: u32,
    pub(crate) completed: u32,
}
/// A cell that waits to be posted: its slot, with the payload in place, and
/// its header, which is sealed when it is posted.
type Queued = (u16, cell::Header);
/// A SEND in flight: its slot, the channel, request and sequence of its
/// cell, whether that is a DATA cell, and the earliest it can have crossed
/// the link (pace.rs), as its post found it.
#[derive(Clone, Copy)]
struct Sent {
    slot: u16,
    channel: u32,
    request: u64,
    sequence: u64,
    data: bool,
    floor: Instant,
}
/// Where one DATA cell of the link's stands, for a caller that waits for
/// the peer's answer to it (`Link::answer`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Answer {
    /// The cell waits to be posted: no answer comes before the post.
    Unsent,
    /// Its SEND is in flight: the answer lands no sooner than this.
    Lands(Instant),
    /// Its SEND completed, so the answer may land at any moment; or the
    /// link never had the cell, or dropped it.
    Crossed,
}

pub(crate) struct Link {
    /// The slots of the posted receives, oldest first.
    receives: VecDeque<u16>,
    /// The SENDs in flight, oldest first.
    sends: VecDeque<Sent>,
    /// The REQUEST, ACK and FINAL cells that wait, oldest first.
    control: VecDeque<Queued>,
    /// The DATA cells that wait, oldest first.
    data: VecDeque<Queued>,
    /// The linkSequence of the last cell posted, and of the last one that
    /// landed: 0 before the first, which is 1.
    sent: u32,
    received: u32,
    /// The earliest every SEND in flight can have crossed the link
    /// (pace.rs).
    crossed: Option<Instant>,
    /// When the latest poll of the send queue began: no completion a later
    /// poll sees came before it.
    polled: Option<Instant>,
    /// The earliest the peer's next cell that no poll has found can land
    /// (`landing`): None before the first turn.
    floor: Option<Instant>,
    /// Zero, or what retired the link, which every later turn returns.
    failed: c_int,
}

/// A refused post's result as an errno, as queue::Queue::post maps it.
fn refusal(code: c_int) -> c_int {
    if code > 0 {
        code
    } else {
        queue::errno_or(libc::EIO)
    }
}
/// Takes the slot a completion's work ID names out of `posted`, when it is
/// there: the first, when completions come in the order of their posts.
fn claim(posted: &mut VecDeque<u16>, id: u64) -> Option<u16> {
    let at = posted.iter().position(|&slot| u64::from(slot) == id)?;
    posted.remove(at)
}
/// Takes the SEND a completion's work ID names out of `sends`, as `claim`
/// takes a receive.
fn sent(sends: &mut VecDeque<Sent>, id: u64) -> Option<Sent> {
    let at = sends.iter().position(|sent| u64::from(sent.slot) == id)?;
    sends.remove(at)
}
/// The earliest the peer's next cell that a turn's poll did not find can
/// land, for the poll that began at `polled` and found `found` cells, after
/// the poll that began at `previous`, if any. That cell lands after this
/// poll read the queue, so no sooner than `polled`. The cells this poll
/// found had not landed when the previous one read the queue: that poll
/// takes every completion there is, since no more receives are posted than
/// it takes. They land in order, at most at the link's rate, so the next
/// one lands no sooner than their crossing after `previous`.
fn floor(polled: Instant, previous: Option<Instant>, found: u32) -> Instant {
    let found = u64::from(found) * CELL as u64;
    previous.map_or(polled, |previous| {
        polled.max(pace::crossed(previous, found))
    })
}
/// Gives every slot of `slots` back to the pool.
fn give(pool: &Pool, slots: &mut VecDeque<u16>) {
    let (first, second) = slots.as_slices();
    pool.give(first);
    pool.give(second);
    slots.clear();
}
/// Drops the cells of `waiting` that `named` names, and gives their slots
/// back.
fn discard(waiting: &mut VecDeque<Queued>, pool: &Pool, named: impl Fn(&cell::Header) -> bool) {
    waiting.retain(|(slot, header)| {
        if !named(header) {
            return true;
        }
        pool.give(&[*slot]);
        false
    });
}

impl Link {
    /// The link of a new queue pair: nothing posted, and both directions'
    /// next cell the first.
    pub(crate) fn new() -> Self {
        Self {
            receives: VecDeque::with_capacity(RECEIVES),
            sends: VecDeque::with_capacity(SENDS),
            control: VecDeque::new(),
            data: VecDeque::new(),
            sent: 0,
            received: 0,
            crossed: None,
            polled: None,
            floor: None,
            failed: 0,
        }
    }
    /// Whether the link can turn over `pool`: what retired it, or EINVAL
    /// for a pool whose slots hold no cell.
    fn usable(&self, pool: &Pool) -> Result<(), c_int> {
        if self.failed != 0 {
            Err(self.failed)
        } else if pool.slot_bytes() < CELL {
            Err(libc::EINVAL)
        } else {
            Ok(())
        }
    }
    /// Retires the link with `code`.
    fn fail(&mut self, code: c_int) -> c_int {
        self.failed = code;
        code
    }
    /// Retires the link over a completion or a cell that failed a check:
    /// the queue pair's state is unknown, so the lane is fenced too.
    fn refuse<B: verbs::Backend>(&mut self, r: &verbs::Runtime<'_, B>) -> c_int {
        r.fence();
        self.fail(libc::EPROTO)
    }
    /// Posts the link's first receives, before the peer may send a cell.
    /// `pool` is the pool of the queue pair's registered slab, the same on
    /// every call, with slots of at least TLShareCellBytes: EINVAL
    /// otherwise. Any other error is a refused post's, which retires the
    /// link.
    pub(crate) fn start<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
    ) -> Result<(), c_int> {
        self.usable(pool)?;
        self.replenish(r, pool)
    }
    /// Queues a REQUEST, ACK or FINAL cell: the link owns `slot` from here.
    /// The caller took the slot from the pool and wrote the payload after
    /// the header's place, and nothing past the payload. The header names
    /// the cell's channel, one the queue pair carries. The link seals the
    /// header, whose linkSequence it sets, when it posts the cell, ahead of
    /// every DATA cell that waits.
    pub(crate) fn control(&mut self, slot: u16, header: cell::Header) {
        debug_assert!(header.kind != protocol::TLShareCellKindData);
        self.queue(slot, header, true);
    }
    /// Queues a DATA cell, as `control` queues the others: it is posted
    /// after the DATA cells queued before it, once no other cell waits.
    pub(crate) fn data(&mut self, slot: u16, header: cell::Header) {
        debug_assert!(header.kind == protocol::TLShareCellKindData);
        self.queue(slot, header, false);
    }
    fn queue(&mut self, slot: u16, header: cell::Header, control: bool) {
        debug_assert!(header.channel != 0);
        // The padding starts where the payload ends, within the cell.
        assert!(header.payload as usize <= PAYLOAD);
        if control {
            self.control.push_back((slot, header));
        } else {
            self.data.push_back((slot, header));
        }
    }
    /// The first half of a turn, which never waits: one poll of each
    /// completion queue, `landed` for each cell that landed, in the order
    /// the peer posted them, then the receives topped up from the pool. The
    /// slot of each completed SEND is back in the pool. It posts no queued
    /// cell, so its caller can queue cells for what landed, or drop cells
    /// that wait, before `post` in the same turn.
    ///
    /// `landed` says whether the queue pair carries the cell's channel
    /// (check 3). The slot of a cell it does is the caller's, to give back
    /// or keep. A cell it does not retires the link as one that failed the
    /// link's own checks does, and the link keeps its slot.
    ///
    /// EPROTO retires the link and fences the lane: a completion that
    /// failed or is not one the link awaits, or a cell that failed a check.
    /// The cells before it were handed out, and nothing after it is. EIO is
    /// a failed poll, which fenced the lane. Any other error is a refused
    /// post's: ENOTCONN once the lane is fenced. After an error every turn
    /// returns it again and posts nothing. EINVAL is a pool whose slots
    /// hold no cell.
    pub(crate) fn collect<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
        landed: &mut dyn FnMut(Landed) -> bool,
    ) -> Result<Turn, c_int> {
        self.usable(pool)?;
        let mut values: [verbs::Completion; RECEIVES] =
            std::array::from_fn(|_| verbs::Completion::empty());
        let previous = self.polled;
        let completed = self.complete(r, pool, &mut values)?;
        // Stage slots recycled by landed cells on this link thread so
        // `replenish` immediately reuses them without per-cell mutex locks.
        let _recycle = pool.local_recycle();
        let landed = self.land(r, pool, &mut values, landed)?;
        // The send queue's poll began before the receive queue's, so it
        // stands for both: an earlier start, and so a floor no later.
        self.floor = self.polled.map(|polled| floor(polled, previous, landed));
        self.replenish(r, pool)?;
        Ok(Turn { landed, completed })
    }
    /// Takes the SENDs that completed and gives their slots back.
    fn complete<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
        values: &mut [verbs::Completion; RECEIVES],
    ) -> Result<u32, c_int> {
        let polled = Instant::now();
        let Ok(found) = r.poll(r.c.send, values, SENDS) else {
            return Err(self.fail(libc::EIO));
        };
        let mut data = [0_u16; SENDS];
        let mut data_done = 0;
        let mut control = [0_u16; SENDS];
        let mut control_done = 0;
        for value in &values[..found] {
            // SAFETY: a record this poll returned; its work ID is read only
            // once its status is success.
            let id = unsafe {
                r.valid(value, ibv::IBV_WC_SEND, false, None, None)
                    .then(|| value.id())
            };
            let Some(sent) = id.and_then(|id| sent(&mut self.sends, id)) else {
                break;
            };
            if sent.data {
                data[data_done] = sent.slot;
                data_done += 1;
            } else {
                control[control_done] = sent.slot;
                control_done += 1;
            }
        }
        let done = data_done + control_done;
        if done != 0 {
            pool.give_completed(&data[..data_done], &control[..control_done]);
        }
        if done != found {
            return Err(self.refuse(r));
        }
        // A completion this poll saw came after the previous poll began, so
        // the SENDs still in flight cross no sooner than their bytes after
        // that.
        if done != 0
            && let Some(anchor) = self.polled
        {
            let crossed = pace::crossed(anchor, (self.sends.len() * CELL) as u64);
            self.crossed = Some(self.crossed.map_or(crossed, |old| old.max(crossed)));
        }
        self.polled = Some(polled);
        Ok(done as u32)
    }
    /// Takes the cells that landed, checks each and hands it out.
    fn land<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
        values: &mut [verbs::Completion; RECEIVES],
        landed: &mut dyn FnMut(Landed) -> bool,
    ) -> Result<u32, c_int> {
        let Ok(found) = r.poll(r.c.receive, values, RECEIVES) else {
            return Err(self.fail(libc::EIO));
        };
        for value in &values[..found] {
            // Check 1: the completion succeeded, at a cell's exact length,
            // for a receive the link posted.
            // SAFETY: a record this poll returned; its length and work ID
            // are read only once its status is success.
            let id = unsafe {
                r.valid(value, ibv::IBV_WC_RECV, true, Some(CELL as u32), None)
                    .then(|| value.id())
            };
            let Some(slot) = id.and_then(|id| claim(&mut self.receives, id)) else {
                return Err(self.refuse(r));
            };
            // SAFETY: the receive wrote a whole cell into this slot of the
            // pool's live slab, and the link alone holds the slot.
            let bytes = unsafe { slice::from_raw_parts(pool.at(slot), HEADER) };
            // Check 2: the header, and its place in the peer's count of the
            // cells it sent. Check 3: its channel, which the caller knows.
            let header = cell::Header::decode(bytes, crc::checksum)
                .filter(|header| header.link_sequence == self.received.wrapping_add(1))
                .filter(|&header| landed(Landed { slot, header }));
            let Some(header) = header else {
                // The link keeps the slot of a cell that failed a check.
                self.receives.push_back(slot);
                return Err(self.refuse(r));
            };
            self.received = header.link_sequence;
        }
        Ok(found as u32)
    }
    /// Posts receives in free slots until TLShareCellReceiveDepth are
    /// posted or the pool has none left.
    fn replenish<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
    ) -> Result<(), c_int> {
        let want = RECEIVES - self.receives.len();
        if want == 0 {
            return Ok(());
        }
        let mut slots = [0_u16; RECEIVES];
        // The slots that came back from a folder go first, in their order
        // (pool.rs).
        let mut taken = pool.reuse_batch(&mut slots[..want]);
        if taken < want {
            taken += pool.take_up_to(&mut slots[taken..want]);
        }
        for (index, &slot) in slots[..taken].iter().enumerate() {
            // From its post on, the receive may write a whole cell.
            pool.mark(slot, pool.dirty(slot).max(CELL));
            let code = r.post(false, pool.at(slot), CELL as u32, u64::from(slot));
            if code != 0 {
                pool.give(&slots[index..taken]);
                return Err(self.fail(refusal(code)));
            }
            self.receives.push_back(slot);
        }
        Ok(())
    }
    /// The second half of a turn: posts queued cells while fewer than
    /// TLShareCellSendDepth SENDs are in flight, each sealed as the next
    /// cell this end sends. Its errors are a turn's. When it returns Ok,
    /// either no cell waits or the SEND depth is in flight.
    pub(crate) fn post<B: verbs::Backend>(
        &mut self,
        r: &verbs::Runtime<'_, B>,
        pool: &Pool,
    ) -> Result<(), c_int> {
        self.usable(pool)?;
        if self.sends.len() >= SENDS || self.unsent() == 0 {
            return Ok(());
        }
        // Taken before the first post: none of these starts crossing
        // earlier, and they cross after the SENDs already in flight.
        let now = Instant::now();
        let start = match self.crossed {
            Some(crossed) if !self.sends.is_empty() => crossed.max(now),
            _ => now,
        };
        let mut posted = 0;
        let mut result = Ok(());
        while self.sends.len() < SENDS {
            let control = !self.control.is_empty();
            let waiting = if control {
                &mut self.control
            } else {
                &mut self.data
            };
            let Some((slot, header)) = waiting.pop_front() else {
                break;
            };
            let sequence = self.sent.wrapping_add(1);
            let at = pool.at(slot);
            let end = HEADER + header.payload as usize;
            let dirty = pool.dirty(slot);
            // SAFETY: a slot of the pool's live slab, at least a cell long,
            // which the link alone holds: no SEND names it. The header's
            // place is its first bytes, and the bytes from the payload's
            // end to the watermark lie within the slot.
            unsafe {
                header.seal(sequence, &mut *at.cast::<[u8; HEADER]>(), crc::checksum);
                // The padding crosses the link, so it is zero: whatever an
                // earlier cell left after this payload's end.
                if dirty > end {
                    ptr::write_bytes(at.add(end), 0, dirty - end);
                }
            }
            pool.mark(slot, end);
            let code = r.post(true, at, CELL as u32, u64::from(slot));
            if code != 0 {
                waiting.push_front((slot, header));
                result = Err(self.fail(refusal(code)));
                break;
            }
            self.sent = sequence;
            // This cell crosses after those posted before it: the newest
            // SEND's floor is the link's `crossed`.
            self.sends.push_back(Sent {
                slot,
                channel: header.channel,
                request: header.request,
                sequence: header.sequence,
                data: !control,
                floor: pace::crossed(start, (posted + 1) * CELL as u64),
            });
            posted += 1;
        }
        if posted != 0 {
            self.crossed = Some(pace::crossed(start, posted * CELL as u64));
        }
        result
    }
    /// Drops the DATA cells of `channel`'s `request` that wait, and gives
    /// their slots back: how many. A cell already posted stays in flight.
    pub(crate) fn drop_data(&mut self, channel: u32, request: u64, pool: &Pool) -> usize {
        let before = self.data.len();
        discard(&mut self.data, pool, |header| {
            header.channel == channel && header.request == request
        });
        before - self.data.len()
    }
    /// Drops the cells of `channel` that wait, of any kind, and gives their
    /// slots back: how many. A cell already posted stays in flight.
    pub(crate) fn drop_channel(&mut self, channel: u32, pool: &Pool) -> usize {
        let before = self.unsent();
        for waiting in [&mut self.control, &mut self.data] {
            discard(waiting, pool, |header| header.channel == channel);
        }
        before - self.unsent()
    }
    /// The SENDs posted and not completed.
    pub(crate) fn in_flight(&self) -> u32 {
        self.sends.len() as u32
    }
    /// The cells queued and not posted.
    pub(crate) fn unsent(&self) -> usize {
        self.control.len() + self.data.len()
    }
    /// The cells of `channel`'s `request`, of any kind, that are queued and
    /// not posted or posted and not completed: what the link still owes
    /// that request.
    pub(crate) fn owed(&self, channel: u32, request: u64) -> usize {
        let named = |of: u32, id: u64| (of, id) == (channel, request);
        let waiting = |cells: &VecDeque<Queued>| {
            cells
                .iter()
                .filter(|(_, header)| named(header.channel, header.request))
                .count()
        };
        let flying = self
            .sends
            .iter()
            .filter(|sent| named(sent.channel, sent.request));
        waiting(&self.control) + waiting(&self.data) + flying.count()
    }
    /// The cells of `channel`'s `request`, of any kind, that are queued and
    /// not posted: the part of what `owed` counts that no SEND carries yet.
    pub(crate) fn unsent_of(&self, channel: u32, request: u64) -> usize {
        let named = |(_, header): &&Queued| (header.channel, header.request) == (channel, request);
        self.control.iter().filter(named).count() + self.data.iter().filter(named).count()
    }
    /// The earliest every SEND in flight can have crossed the link, for a
    /// wait that has nothing to do until then (pace.rs); None with none in
    /// flight.
    pub(crate) fn crossed(&self) -> Option<Instant> {
        self.crossed.filter(|_| !self.sends.is_empty())
    }
    /// Where DATA cell `sequence` of `channel`'s `request` stands, for a
    /// wait toward the peer's answer to it: an ACK the cell's landing makes
    /// due, or a REQUEST it lets the peer send. While its SEND is in flight
    /// that answer lands no sooner than the cell has crossed and the answer
    /// has crossed back, a cell each way at the link's rate. A completion
    /// that moves `crossed` later moves no cell's floor, which can only be
    /// early, and so ends a wait early at worst. Only a DATA cell matches:
    /// a FINAL's sequence is 0 too.
    pub(crate) fn answer(&self, channel: u32, request: u64, sequence: u64) -> Answer {
        let named = |of: u32, id: u64, at: u64| (of, id, at) == (channel, request, sequence);
        let mut flying = self.sends.iter().rev();
        if let Some(sent) =
            flying.find(|sent| sent.data && named(sent.channel, sent.request, sent.sequence))
        {
            return Answer::Lands(pace::crossed(sent.floor, CELL as u64));
        }
        let waiting = |(_, header): &Queued| named(header.channel, header.request, header.sequence);
        if self.data.iter().any(waiting) {
            Answer::Unsent
        } else {
            Answer::Crossed
        }
    }
    /// The earliest the peer's `n`th cell from here, of those no poll has
    /// found, can land, for a wait that has nothing to do until then
    /// (pace.rs); n is at least 1. The peer's cells land in order, at most
    /// at the link's rate, so it is the next one's floor and the crossing
    /// of n - 1 cells after it. None before the link's first turn.
    pub(crate) fn landing(&self, n: u64) -> Option<Instant> {
        let behind = n.saturating_sub(1).saturating_mul(CELL as u64);
        self.floor.map(|floor| pace::crossed(floor, behind))
    }
    /// The receives posted: no more of the peer's cells than this can land
    /// before the link posts more.
    pub(crate) fn posted(&self) -> usize {
        self.receives.len()
    }
    /// Gives every slot the link holds back to the pool: those of its
    /// posted receives, its SENDs in flight and its queued cells. The link
    /// is retired, if it was not.
    ///
    /// # Safety
    /// The link's queue pair is gone, so no receive or SEND names a slot.
    pub(crate) unsafe fn retire(&mut self, pool: &Pool) {
        give(pool, &mut self.receives);
        for sent in self.sends.drain(..) {
            pool.give(&[sent.slot]);
        }
        for waiting in [&mut self.control, &mut self.data] {
            for (slot, _) in waiting.drain(..) {
                pool.give(&[slot]);
            }
        }
        if self.failed == 0 {
            self.failed = libc::ENOTCONN;
        }
    }
}

#[cfg(test)]
#[path = "link_tests.rs"]
mod tests;
