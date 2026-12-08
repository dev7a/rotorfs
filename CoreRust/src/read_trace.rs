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
static RING: [AtomicU64; SLOTS * WORDS] = [const { AtomicU64::new(0) }; SLOTS * WORDS];
static HEAD: AtomicU64 = AtomicU64::new(0);
/// The next sequence to drain, and since when it has been unpublished.
struct Tail {
    next: u64,
    stalled: Option<(u64, Instant)>,
}
static TAIL: Mutex<Tail> = Mutex::new(Tail {
    next: 0,
    stalled: None,
});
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
    // CLOCK_UPTIME_RAW is the clock a reading process can stamp its own calls
    // with.
    let at = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    let lane = LANE_OWNER.with(Cell::get);
    let sequence = HEAD.fetch_add(1, Ordering::Relaxed);
    let slot = &RING[(sequence as usize % SLOTS) * WORDS..][..WORDS];
    // Unpublish before rewriting: a drain copying this slot then sees a
    // mismatch on its recheck (a seqlock). Zero never equals a live tail.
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

/// Copies up to `capacity` published events, three words each (uptime in ns,
/// kind << 56 | lane << 48 | value, id), in order. Returns the count and adds
/// the events lost to overrun to `dropped`.
fn drain(out: &mut [u64], dropped: &mut u64) -> usize {
    let mut guard = TAIL.lock().unwrap();
    let Tail {
        next: tail,
        stalled,
    } = &mut *guard;
    let head = HEAD.load(Ordering::Relaxed);
    if head - *tail > SLOTS as u64 {
        *dropped += head - SLOTS as u64 - *tail;
        *tail = head - SLOTS as u64;
    }
    let mut count = 0;
    while *tail < head && (count + 1) * 3 <= out.len() {
        let slot = &RING[(*tail as usize % SLOTS) * WORDS..][..WORDS];
        if slot[3].load(Ordering::Acquire) != *tail + 1 {
            match *stalled {
                Some((at, since)) if at == *tail && since.elapsed() >= STALL => {
                    *dropped += 1;
                    *tail += 1;
                    *stalled = None;
                    continue;
                }
                Some((at, _)) if at == *tail => {}
                _ => *stalled = Some((*tail, Instant::now())),
            }
            break;
        }
        for word in 0..3 {
            out[count * 3 + word] = slot[word].load(Ordering::Relaxed);
        }
        // A writer that lapped this slot while it was copied unpublished it
        // first; the fence orders the copy before this recheck.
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
    unsafe { drain(std::slice::from_raw_parts_mut(out, capacity), &mut *dropped) }
}

/// Events waiting to be drained, so a report can skip a busy interval.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReadTracePending() -> u64 {
    HEAD.load(Ordering::Relaxed) - TAIL.lock().unwrap().next
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The ring and its drain position are process-global.
    static SERIAL: Mutex<()> = Mutex::new(());
    /// A kind no writer records, for events only these tests make.
    const FIRST: u8 = 7;

    #[test]
    fn events_drain_in_order_with_lane_and_value() {
        let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        // Tests share the global ring: drain whatever came before.
        let mut sink = vec![0; 3 * SLOTS];
        let mut dropped = 0;
        drain(&mut sink, &mut dropped);
        own_lane(1);
        record(REQUEST, 42, 12);
        own_lane(usize::MAX);
        record(REPLY, 7, 1 << 50);
        // Other tests record concurrently: drain until both events appear.
        let request = (REQUEST, 1, 12, 42);
        let reply = (REPLY, u8::MAX, (1 << 50) & 0xffff_ffff_ffff, 7);
        let mut events = Vec::new();
        for _ in 0..1000 {
            let count = drain(&mut sink, &mut dropped);
            events.extend(sink[..count * 3].chunks(3).map(|e| {
                (
                    (e[1] >> 56) as u8,
                    (e[1] >> 48) as u8,
                    e[1] & 0xffff_ffff_ffff,
                    e[2],
                )
            }));
            if events.contains(&request) && events.contains(&reply) {
                break;
            }
            std::thread::yield_now();
        }
        let at = |event| events.iter().position(|e| *e == event).unwrap();
        assert!(at(request) < at(reply));
    }

    #[test]
    fn an_abandoned_slot_is_skipped_after_the_stall() {
        let _serial = SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let mut sink = vec![0; 3 * SLOTS];
        let mut dropped = 0;
        drain(&mut sink, &mut dropped);
        let start = HEAD.load(Ordering::Relaxed);
        record(FIRST, 501, 0);
        record(FIRST, 502, 0);
        // Other tests record concurrently: find this test's first event by
        // its kind and id, and have a stale writer republish an older
        // sequence over it.
        let slot = |sequence: u64| &RING[(sequence as usize % SLOTS) * WORDS..][..WORDS];
        let first = (start..HEAD.load(Ordering::Relaxed))
            .find(|&sequence| {
                let words = slot(sequence);
                (words[1].load(Ordering::Relaxed) >> 56) as u8 == FIRST
                    && words[2].load(Ordering::Relaxed) == 501
            })
            .unwrap();
        slot(first)[3].store(first, Ordering::Release);
        let events = |sink: &[u64], count: usize| -> Vec<(u8, u64)> {
            sink[..count * 3]
                .chunks(3)
                .map(|e| ((e[1] >> 56) as u8, e[2]))
                .collect()
        };
        let before = dropped;
        // Drain up to the damaged slot, past any event still being written
        // ahead of it.
        while TAIL.lock().unwrap().next < first {
            let count = drain(&mut sink, &mut dropped);
            assert!(!events(&sink, count).contains(&(FIRST, 501)));
        }
        let count = drain(&mut sink, &mut dropped);
        assert!(
            !events(&sink, count).contains(&(FIRST, 502)),
            "blocked behind the stall"
        );
        std::thread::sleep(STALL + Duration::from_millis(10));
        // A parallel test's slot claimed between 501 and 502 may itself
        // stall the drain, so the wait is timed: two stalls, not a count.
        let mut seen = Vec::new();
        let deadline = std::time::Instant::now() + 2 * STALL + Duration::from_millis(10);
        loop {
            let count = drain(&mut sink, &mut dropped);
            seen.extend(events(&sink, count));
            if seen.contains(&(FIRST, 502)) || std::time::Instant::now() >= deadline {
                break;
            }
            std::thread::yield_now();
        }
        assert!(seen.contains(&(FIRST, 502)) && !seen.contains(&(FIRST, 501)));
        assert!(dropped > before);
    }
}
