//! Completion waits that sleep through wire time. A lane learns of a
//! completion only by polling its completion queue: libthunderboltrdma has
//! no completion channel. A wait that only polls keeps a core busy for its
//! whole transfer, yet no frame lands, and no SEND completes, before its
//! bytes have crossed the link, which carries at most LINK_BYTES_PER_SECOND.
//! A wait that knows when the bytes it waits for could start crossing
//! sleeps until MARGIN before they could have crossed, then polls: it
//! sees the completion as soon as a polling wait would, and
//! sleeps through the rest. The start is a post, or the poll before the one
//! that saw the previous completion, which a polling wait sees within one
//! poll of its arrival. A wait whose lane has other receives posted behind
//! the awaited ones can see its completion late without the link idling:
//! it dozes until the earliest moment, then in short sleeps.
use std::{
    ffi::c_int,
    ptr,
    time::{Duration, Instant},
};

/// Thunderbolt 5's 80 Gb/s, the fastest link a lane runs on: no payload
/// crosses one faster. On a faster link, waits would wake after their
/// completions by the difference.
const LINK_BYTES_PER_SECOND: u64 = 10_000_000_000;
/// How long before the earliest completion a sleep ends: it covers how late
/// the kevent timer below wakes after its deadline in nearly every 50-200 us
/// sleep.
const MARGIN: Duration = Duration::from_micros(40);
/// A sleep has a CPU cost of its own: a shorter one would save little.
const SHORTEST: Duration = Duration::from_micros(20);
/// The longest sleep, so a lane still takes its uplink frames at least this
/// often while its SENDs cross.
const LONGEST: Duration = Duration::from_micros(250);

/// The earliest moment `bytes` that start crossing at `start` have crossed.
pub(crate) fn crossed(start: Instant, bytes: u64) -> Instant {
    start + Duration::from_nanos(bytes.saturating_mul(1_000_000_000) / LINK_BYTES_PER_SECOND)
}

/// A thread's timer queue, made at its first sleep and closed when the
/// thread ends; -1 when kqueue failed, and the thread then never sleeps.
struct Timer(c_int);
impl Drop for Timer {
    fn drop(&mut self) {
        if self.0 >= 0 {
            // SAFETY: this thread's own queue, closed once.
            unsafe { libc::close(self.0) };
        }
    }
}
thread_local! {
    // SAFETY: kqueue takes no arguments; a failure is -1.
    static TIMER: Timer = Timer(unsafe { libc::kqueue() });
}

/// Sleeps until MARGIN before `earliest`, for at most LONGEST, when that is
/// at least SHORTEST away. The timer is NOTE_CRITICAL: the system adds no
/// coalescing leeway to it, which for these threads is half the interval.
/// Returns whether it slept.
pub(crate) fn nap(earliest: Instant) -> bool {
    let Some(wait) = earliest
        .checked_duration_since(Instant::now())
        .and_then(|wait| wait.checked_sub(MARGIN))
        .filter(|&wait| wait >= SHORTEST)
    else {
        return false;
    };
    sleep(wait.min(LONGEST))
}

/// Sleeps until `earliest`, for at most LONGEST, and for SHORTEST once that
/// is nearer: for a wait that may see its completion late. Returns whether
/// it slept.
pub(crate) fn doze(earliest: Instant) -> bool {
    let wait = earliest.saturating_duration_since(Instant::now());
    sleep(wait.clamp(SHORTEST, LONGEST))
}

fn sleep(wait: Duration) -> bool {
    TIMER.with(|timer| {
        if timer.0 < 0 {
            return false;
        }
        let change = libc::kevent64_s {
            ident: 0,
            filter: libc::EVFILT_TIMER,
            flags: libc::EV_ADD | libc::EV_ONESHOT,
            fflags: libc::NOTE_NSECONDS | libc::NOTE_CRITICAL,
            data: wait.as_nanos() as i64,
            udata: 0,
            ext: [0; 2],
        };
        let mut event = change;
        // SAFETY: this thread's queue; one change and one event record on
        // the stack, and no timeout: the one-shot timer ends the wait.
        unsafe { libc::kevent64(timer.0, &change, 1, &mut event, 1, 0, ptr::null()) >= 0 }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crossing_takes_the_bytes_at_the_link_rate() {
        let start = Instant::now();
        assert_eq!(crossed(start, 0), start);
        assert_eq!(crossed(start, 10_000), start + Duration::from_micros(1));
        assert_eq!(
            crossed(start, 1 << 20),
            start + Duration::from_nanos(104_857)
        );
        assert!(crossed(start, u64::MAX) > start);
    }

    /// A deadline too close, or past, returns at once; a far one sleeps no
    /// less than LONGEST, since a timer never fires early. The far deadline
    /// leaves milliseconds for a busy machine to reach the sleep.
    #[test]
    fn sleeps_only_when_the_deadline_is_far_enough() {
        let now = Instant::now();
        assert!(!nap(now));
        assert!(!nap(now + MARGIN + SHORTEST / 2));
        let start = Instant::now();
        assert!(nap(start + Duration::from_millis(10)));
        assert!(Instant::now() >= start + LONGEST);
    }

    /// A doze sleeps at least SHORTEST, even past its deadline, and no more
    /// than until a far deadline's LONGEST.
    #[test]
    fn a_doze_sleeps_at_least_its_shortest_step() {
        let start = Instant::now();
        assert!(doze(start));
        assert!(Instant::now() >= start + SHORTEST);
        let start = Instant::now();
        assert!(doze(start + Duration::from_millis(10)));
        assert!(Instant::now() >= start + LONGEST);
    }
}
