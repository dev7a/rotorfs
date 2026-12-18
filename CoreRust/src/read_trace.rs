//! A bounded timeline of client read events for diagnosing latency. Writers
//! claim a slot and publish it last; the telemetry report drains complete
//! slots in order. A slow drain loses the oldest events, and says how many.
use std::{
    cell::Cell,
    sync::{
        Mutex,
        atomic::{AtomicU64, Ordering, fence},
    },
    time::{Duration, Instant},
};

pub(crate) const SUBMIT: u8 = 1;
pub(crate) const ADMIT: u8 = 2;
pub(crate) const LANE: u8 = 3;
pub(crate) const REQUEST: u8 = 4;
// 5 is unused: RDMA reads have no control response; a transaction's first
// GROUP marks the server's acceptance.
pub(crate) const GROUP: u8 = 6;
// 7 is unused: a successor posts no receive of its own, since its cells
// land in the receives the lane's link keeps posted.
pub(crate) const ACK: u8 = 8;
pub(crate) const DISPATCH: u8 = 9;
pub(crate) const DONE: u8 = 10;
pub(crate) const REPLY: u8 = 11;
pub(crate) const INVOKED: u8 = 12;
// A callback answered with a failure that no lane carried, so it has no
// ADMIT or REPLY; the value is its errno.
pub(crate) const REJECT: u8 = 13;

const SLOTS: usize = 1 << 13;
/// Words per slot: time, kind/lane/value, id, publication sequence.
const WORDS: usize = 4;
/// A ring of events: its slots and the next sequence to claim. A new ring
/// is all zero bytes, so a static one takes no room in the binary; the
/// drain's position is kept apart, because its `None` is not zero bytes.
struct Ring {
    words: [AtomicU64; SLOTS * WORDS],
    head: AtomicU64,
}
/// The process's timeline.
static TRACE: Ring = Ring::new();
/// The drain's position in TRACE.
static TAIL: Mutex<Tail> = Mutex::new(Tail::new());
/// The next sequence to drain, and since when it has been unpublished.
struct Tail {
    next: u64,
    stalled: Option<(u64, Instant)>,
}
impl Tail {
    const fn new() -> Self {
        Self {
            next: 0,
            stalled: None,
        }
    }
}
/// A writer publishes within microseconds. A slot still unpublished this
/// long, across drains, was abandoned: its writer lost the slot to one that
/// wrapped the ring, and the older writer may even have republished its own
/// stale sequence there.
const STALL: Duration = Duration::from_millis(100);
static READS: AtomicU64 = AtomicU64::new(0);

thread_local! {
    /// The lane this thread currently owns; 255 outside a lane owner.
    static LANE_OWNER: Cell<u8> = const { Cell::new(u8::MAX) };
}

/// Identity of one FSKit read callback in the timeline.
pub(crate) fn next_read() -> u64 {
    READS.fetch_add(1, Ordering::Relaxed) + 1
}

pub(crate) fn own_lane(lane: usize) {
    LANE_OWNER.with(|owner| owner.set(lane.min(u8::MAX as usize) as u8));
}

pub(crate) fn record(kind: u8, id: u64, value: u64) {
    TRACE.record(kind, id, value);
}

impl Ring {
    const fn new() -> Self {
        Self {
            words: [const { AtomicU64::new(0) }; SLOTS * WORDS],
            head: AtomicU64::new(0),
        }
    }
    /// The words of the slot `sequence` claims.
    fn slot(&self, sequence: u64) -> &[AtomicU64] {
        &self.words[(sequence as usize % SLOTS) * WORDS..][..WORDS]
    }
    fn record(&self, kind: u8, id: u64, value: u64) {
        // CLOCK_UPTIME_RAW is the clock a reading process can stamp its own
        // calls with.
        let at = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
        let lane = LANE_OWNER.with(Cell::get);
        let sequence = self.head.fetch_add(1, Ordering::Relaxed);
        let slot = self.slot(sequence);
        // Unpublish before rewriting: a drain copying this slot then sees a
        // mismatch on its recheck (a seqlock). Zero never equals a live
        // tail.
        slot[3].store(0, Ordering::Relaxed);
        fence(Ordering::Release);
        slot[0].store(at, Ordering::Relaxed);
        slot[1].store(
            u64::from(kind) << 56 | u64::from(lane) << 48 | value & 0xffff_ffff_ffff,
            Ordering::Relaxed,
        );
        slot[2].store(id, Ordering::Relaxed);
        slot[3].store(sequence + 1, Ordering::Release);
    }
    /// Copies up to `capacity` published events, three words each (uptime
    /// in ns, kind << 56 | lane << 48 | value, id), in order, from the
    /// drain's `position` on. Returns the count and adds the events lost to
    /// overrun to `dropped`. A slot is abandoned once it has been
    /// unpublished for STALL before `now`.
    fn drain(
        &self,
        position: &mut Tail,
        out: &mut [u64],
        dropped: &mut u64,
        now: Instant,
    ) -> usize {
        let Tail {
            next: tail,
            stalled,
        } = position;
        let head = self.head.load(Ordering::Relaxed);
        if head - *tail > SLOTS as u64 {
            *dropped += head - SLOTS as u64 - *tail;
            *tail = head - SLOTS as u64;
        }
        let mut count = 0;
        while *tail < head && (count + 1) * 3 <= out.len() {
            let slot = self.slot(*tail);
            if slot[3].load(Ordering::Acquire) != *tail + 1 {
                match *stalled {
                    Some((at, since))
                        if at == *tail && now.saturating_duration_since(since) >= STALL =>
                    {
                        *dropped += 1;
                        *tail += 1;
                        *stalled = None;
                        continue;
                    }
                    Some((at, _)) if at == *tail => {}
                    _ => *stalled = Some((*tail, now)),
                }
                break;
            }
            for word in 0..3 {
                out[count * 3 + word] = slot[word].load(Ordering::Relaxed);
            }
            // A writer that lapped this slot while it was copied unpublished
            // it first; the fence orders the copy before this recheck.
            fence(Ordering::Acquire);
            if slot[3].load(Ordering::Relaxed) != *tail + 1 {
                *dropped += 1;
            } else {
                count += 1;
            }
            *tail += 1;
        }
        count
    }
    /// Events waiting to be drained from `position` on.
    fn pending(&self, position: &Tail) -> u64 {
        self.head.load(Ordering::Relaxed) - position.next
    }
}

/// # Safety
/// `out` must be writable for `capacity` words and `dropped` for one.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReadTraceDrain(
    out: *mut u64,
    capacity: usize,
    dropped: *mut u64,
) -> usize {
    if out.is_null() || dropped.is_null() {
        return 0;
    }
    // SAFETY: the caller lends both buffers for this synchronous call.
    let (out, dropped) = unsafe { (std::slice::from_raw_parts_mut(out, capacity), &mut *dropped) };
    TRACE.drain(&mut TAIL.lock().unwrap(), out, dropped, Instant::now())
}

/// Events waiting to be drained, so a report can skip a busy interval.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReadTracePending() -> u64 {
    TRACE.pending(&TAIL.lock().unwrap())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A kind no writer records, for events only these tests make.
    const FIRST: u8 = 7;

    /// The events of `count` drained into `sink`: (kind, lane, value, id).
    fn events(sink: &[u64], count: usize) -> Vec<(u8, u8, u64, u64)> {
        sink[..count * 3]
            .chunks(3)
            .map(|e| {
                (
                    (e[1] >> 56) as u8,
                    (e[1] >> 48) as u8,
                    e[1] & 0xffff_ffff_ffff,
                    e[2],
                )
            })
            .collect()
    }

    /// Each test records into a ring of its own, which no other writes to,
    /// and drains it from a position of its own.
    #[test]
    fn events_drain_in_order_with_lane_and_value() {
        static RING: Ring = Ring::new();
        let mut tail = Tail::new();
        own_lane(1);
        RING.record(REQUEST, 42, 12);
        own_lane(usize::MAX);
        RING.record(REPLY, 7, 1 << 50);
        assert_eq!(RING.pending(&tail), 2);
        let mut sink = vec![0; 3 * 4];
        let mut dropped = 0;
        let count = RING.drain(&mut tail, &mut sink, &mut dropped, Instant::now());
        assert_eq!(
            events(&sink, count),
            [
                (REQUEST, 1, 12, 42),
                (REPLY, u8::MAX, (1 << 50) & 0xffff_ffff_ffff, 7),
            ]
        );
        assert_eq!((dropped, RING.pending(&tail)), (0, 0));
    }

    /// A slot a stale writer republished with an older sequence holds the
    /// drain until it has been unpublished for STALL, by the times the
    /// drains are given, and is then dropped.
    #[test]
    fn an_abandoned_slot_is_skipped_after_the_stall() {
        static RING: Ring = Ring::new();
        let mut tail = Tail::new();
        RING.record(FIRST, 500, 0);
        RING.record(FIRST, 501, 0);
        RING.record(FIRST, 502, 0);
        // A stale writer republishes an older sequence over 501's slot.
        RING.slot(1)[3].store(1, Ordering::Release);
        let ids = |sink: &[u64], count: usize| -> Vec<u64> {
            events(sink, count).iter().map(|event| event.3).collect()
        };
        let mut sink = vec![0; 3 * 4];
        let mut dropped = 0;
        let start = Instant::now();
        let count = RING.drain(&mut tail, &mut sink, &mut dropped, start);
        assert_eq!(ids(&sink, count), [500], "blocked behind 501");
        let short = start + STALL - Duration::from_nanos(1);
        let count = RING.drain(&mut tail, &mut sink, &mut dropped, short);
        assert_eq!(count, 0, "still blocked just short of the stall");
        assert_eq!(dropped, 0);
        let count = RING.drain(&mut tail, &mut sink, &mut dropped, start + STALL);
        assert_eq!(ids(&sink, count), [502]);
        assert_eq!((dropped, RING.pending(&tail)), (1, 0));
    }
}
