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
//! poll of its arrival. A wait beside a cell that may come at any moment,
//! such as the next REQUEST a served session listens for, sleeps LISTENING
//! at most, so that cell waits no longer than that and the timer's
//! lateness.
//!
//! A link's thread waits in one place, its `Waiter`: a kqueue with a user
//! event that any thread triggers (`Waiter::ring`), a timer, and the bells
//! of the folders on the link, sockets that each folder's extension writes
//! a datagram to (`Waiter::watch`). A nap arms the timer and waits for it,
//! a ring or a bell; a sleep waits for a ring or a bell, or the end of its
//! slice. A trigger stays set until a wait takes it, and so does a bell's
//! datagram, so a ring that comes just before a wait still ends it. A ring,
//! a bell or a timer that an earlier wait left can only end the next wait
//! early, which costs the thread one more turn and never loses a wake.
use crate::queue;
use std::{
    ffi::c_int,
    os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd},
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
/// The longest sleep, so a lane still takes the cells that land at least
/// this often while its SENDs cross.
pub(crate) const LONGEST: Duration = Duration::from_micros(250);
/// The longest sleep while a served session listens for a REQUEST that may
/// land at any moment (`lane::Pace::Capped`): such a REQUEST waits at most
/// this and the timer's lateness. It is the shortest sleep worth its cost:
/// a longer one would save a little more CPU and add its whole length to
/// that REQUEST's wait.
pub(crate) const LISTENING: Duration = Duration::from_micros(20);
const _: () = assert!(
    SHORTEST.as_nanos() <= LISTENING.as_nanos() && LISTENING.as_nanos() <= LONGEST.as_nanos()
);
/// A waiter's user event, which a ring triggers, and its timer. A bell is
/// a socket's read filter, whose ident is its descriptor: a filter apart.
const RING: u64 = 0;
const TIMER: u64 = 1;
/// The records one wait takes at most: the ring, the timer and the bells
/// that rang. A bell that rang past them stays for the next wait.
const EVENTS: usize = 8;

/// The earliest moment `bytes` that start crossing at `start` have crossed.
pub(crate) fn crossed(start: Instant, bytes: u64) -> Instant {
    start + Duration::from_nanos(bytes.saturating_mul(1_000_000_000) / LINK_BYTES_PER_SECOND)
}

/// A nap toward a deadline: when it began, and when its timer ends it. A
/// caller that reads the clock once the nap returns has its length and how
/// late the timer was.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Nap {
    pub(crate) start: Instant,
    pub(crate) until: Instant,
}

/// The nap toward `earliest`: from now until MARGIN before it, for at most
/// `longest`, LONGEST or LISTENING, when that is at least SHORTEST away.
/// None for a deadline that is closer, or past.
pub(crate) fn nap(earliest: Instant, longest: Duration) -> Option<Nap> {
    let start = Instant::now();
    let wait = earliest
        .checked_duration_since(start)
        .and_then(|wait| wait.checked_sub(MARGIN))
        .filter(|&wait| wait >= SHORTEST)?
        .min(longest);
    Some(Nap {
        start,
        until: start + wait,
    })
}

/// What ended a wait.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Woke {
    /// A ring, during the wait or before it.
    Rung,
    /// A bell, and no ring.
    Bell,
    /// The nap's timer, or one an earlier nap left.
    Timer,
    /// The sleep's slice passed.
    Slice,
}

/// The bells one wait found rung, by the number each is watched under.
#[derive(Debug, Default)]
pub(crate) struct Bells {
    count: usize,
    numbers: [u32; EVENTS],
}
impl Bells {
    /// The numbers of the bells that rang.
    pub(crate) fn numbers(&self) -> &[u32] {
        &self.numbers[..self.count]
    }
}

/// The queue that one thread waits on and any thread rings.
pub(crate) struct Waiter {
    queue: OwnedFd,
}
impl Waiter {
    /// A queue with its user event in place: errno when kqueue or kevent
    /// fails.
    pub(crate) fn new() -> Result<Self, c_int> {
        // SAFETY: kqueue takes no arguments; a failure is -1.
        let fd = unsafe { libc::kqueue() };
        if fd < 0 {
            return Err(queue::errno_or(libc::EMFILE));
        }
        // SAFETY: a new descriptor that nothing else owns.
        let queue = unsafe { OwnedFd::from_raw_fd(fd) };
        let waiter = Self { queue };
        // EV_CLEAR: the wait that takes a trigger resets it, so one ring
        // ends one wait.
        let ring = event(RING, libc::EVFILT_USER, libc::EV_ADD | libc::EV_CLEAR, 0, 0);
        waiter.change(ring)?;
        Ok(waiter)
    }
    /// Applies one change to the queue, without a wait.
    fn change(&self, change: libc::kevent64_s) -> Result<(), c_int> {
        // SAFETY: the waiter's own queue, one change record on the stack
        // and no event record; the flag makes the call return at once.
        let done = unsafe {
            libc::kevent64(
                self.queue.as_raw_fd(),
                &change,
                1,
                ptr::null_mut(),
                0,
                libc::KEVENT_FLAG_IMMEDIATE,
                ptr::null(),
            )
        };
        if done < 0 {
            Err(queue::errno_or(libc::EIO))
        } else {
            Ok(())
        }
    }
    /// Ends the wait under way, or else the next one. Any thread may call
    /// it, and it never waits.
    pub(crate) fn ring(&self) {
        // The queue lives as long as the waiter, so this does not fail.
        let _ = self.change(event(RING, libc::EVFILT_USER, 0, libc::NOTE_TRIGGER, 0));
    }
    /// Watches `bell`, a socket another process writes datagrams to, under
    /// `number`: a datagram that comes ends the wait under way, or else the
    /// next one, which reports the bell as rung under that number. The
    /// queue forgets the bell when its descriptor is closed. Any thread may
    /// call it; errno when kevent refuses.
    pub(crate) fn watch(&self, bell: BorrowedFd<'_>, number: u32) -> Result<(), c_int> {
        // EV_CLEAR: a datagram ends one wait, and the reader of the bell
        // takes it out; the next datagram ends the next.
        let watched = libc::kevent64_s {
            udata: u64::from(number),
            ..event(
                bell.as_raw_fd() as u64,
                libc::EVFILT_READ,
                libc::EV_ADD | libc::EV_CLEAR,
                0,
                0,
            )
        };
        self.change(watched)
    }
    /// Waits `wait` on a one-shot timer, or until a ring or a bell: what
    /// ended it, or None when the wait failed. The bells that rang are in
    /// `bells`. The timer is NOTE_CRITICAL: the system adds no coalescing
    /// leeway to it, which for these threads is half the interval.
    pub(crate) fn nap(&self, wait: Duration, bells: &mut Bells) -> Option<Woke> {
        let nanoseconds = i64::try_from(wait.as_nanos()).unwrap_or(i64::MAX);
        let timer = event(
            TIMER,
            libc::EVFILT_TIMER,
            libc::EV_ADD | libc::EV_ONESHOT,
            libc::NOTE_NSECONDS | libc::NOTE_CRITICAL,
            nanoseconds,
        );
        self.wait(&[timer], None, bells)
    }
    /// Waits until a ring or a bell, for at most `slice`: what ended the
    /// wait, or None when it failed. The bells that rang are in `bells`.
    pub(crate) fn sleep(&self, slice: Duration, bells: &mut Bells) -> Option<Woke> {
        // A nap that a ring ended left its timer set, which would end this
        // sleep early. ENOENT means no timer is set.
        let _ = self.change(event(TIMER, libc::EVFILT_TIMER, libc::EV_DELETE, 0, 0));
        let timeout = libc::timespec {
            tv_sec: libc::time_t::try_from(slice.as_secs()).unwrap_or(libc::time_t::MAX),
            tv_nsec: libc::c_long::from(slice.subsec_nanos()),
        };
        self.wait(&[], Some(&timeout), bells)
    }
    /// Applies `changes` and waits for an event, for at most `timeout`,
    /// noting the bells that rang in `bells`.
    fn wait(
        &self,
        changes: &[libc::kevent64_s],
        timeout: Option<&libc::timespec>,
        bells: &mut Bells,
    ) -> Option<Woke> {
        let mut events = [event(0, 0, 0, 0, 0); EVENTS];
        // SAFETY: the waiter's own queue, the caller's change records and
        // EVENTS event records on the stack, and the caller's timeout or
        // none.
        let found = unsafe {
            libc::kevent64(
                self.queue.as_raw_fd(),
                changes.as_ptr(),
                changes.len() as c_int,
                events.as_mut_ptr(),
                EVENTS as c_int,
                0,
                timeout.map_or(ptr::null(), ptr::from_ref),
            )
        };
        let events = &events[..usize::try_from(found).ok()?];
        // A change the queue refused comes back as an event with EV_ERROR,
        // and is no bell.
        let rang =
            |e: &&libc::kevent64_s| e.filter == libc::EVFILT_READ && e.flags & libc::EV_ERROR == 0;
        bells.count = 0;
        for bell in events.iter().filter(rang) {
            bells.numbers[bells.count] = bell.udata as u32;
            bells.count += 1;
        }
        Some(if events.iter().any(|e| e.filter == libc::EVFILT_USER) {
            Woke::Rung
        } else if bells.count != 0 {
            Woke::Bell
        } else if events.is_empty() {
            Woke::Slice
        } else {
            Woke::Timer
        })
    }
}
/// A change or event record with no user data.
fn event(ident: u64, filter: i16, flags: u16, fflags: u32, data: i64) -> libc::kevent64_s {
    libc::kevent64_s {
        ident,
        filter,
        flags,
        fflags,
        data,
        udata: 0,
        ext: [0; 2],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, thread};

    /// Longer than any test takes: a wait this long ends only on a ring, and
    /// a nap toward a deadline this far off is a whole one, however late the
    /// test plans it.
    const HOUR: Duration = Duration::from_secs(3600);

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

    /// A deadline too close, or past, gives no nap; a far one gives a nap
    /// of LONGEST, and a waiter's nap of it lasts no less, since a timer
    /// never fires early.
    #[test]
    fn sleeps_only_when_the_deadline_is_far_enough() {
        let now = Instant::now();
        assert!(nap(now, LONGEST).is_none());
        assert!(nap(now + MARGIN + SHORTEST / 2, LONGEST).is_none());
        let start = Instant::now();
        let planned = nap(start + HOUR, LONGEST).expect("a nap");
        assert!(planned.start >= start && planned.until == planned.start + LONGEST);
        let waiter = Waiter::new().unwrap();
        assert_eq!(
            waiter.nap(LONGEST, &mut Bells::default()),
            Some(Woke::Timer)
        );
        assert!(Instant::now() >= planned.until);
    }

    /// A nap beside a listening session lasts LISTENING at most however far
    /// its deadline is, where another lasts LONGEST, and a deadline too
    /// close gives neither.
    #[test]
    fn a_listening_nap_lasts_its_cap_at_most() {
        let far = Instant::now() + HOUR;
        let capped = nap(far, LISTENING).expect("a nap");
        assert_eq!(capped.until - capped.start, LISTENING);
        let open = nap(far, LONGEST).expect("a nap");
        assert_eq!(open.until - open.start, LONGEST);
        let close = Instant::now() + MARGIN + SHORTEST / 2;
        assert!(nap(close, LISTENING).is_none());
    }

    /// A ring from another thread ends a nap and a sleep that only a ring
    /// could end in the test's time.
    #[test]
    fn a_ring_ends_a_wait_at_once() {
        let waiter = Waiter::new().unwrap();
        for nap in [true, false] {
            thread::scope(|scope| {
                scope.spawn(|| {
                    thread::sleep(Duration::from_millis(1));
                    waiter.ring();
                });
                let woke = if nap {
                    waiter.nap(HOUR, &mut Bells::default())
                } else {
                    waiter.sleep(HOUR, &mut Bells::default())
                };
                assert_eq!(woke, Some(Woke::Rung), "nap: {nap}");
            });
        }
    }

    /// A ring before a wait ends that wait at once, and only that one: the
    /// next wait ends on its timer or its slice. Two rings before a wait
    /// end one wait.
    #[test]
    fn a_ring_before_the_wait_is_kept() {
        let waiter = Waiter::new().unwrap();
        waiter.ring();
        assert_eq!(waiter.nap(HOUR, &mut Bells::default()), Some(Woke::Rung));
        assert_eq!(
            waiter.nap(Duration::from_micros(100), &mut Bells::default()),
            Some(Woke::Timer)
        );
        waiter.ring();
        waiter.ring();
        assert_eq!(waiter.sleep(HOUR, &mut Bells::default()), Some(Woke::Rung));
        assert_eq!(
            waiter.sleep(Duration::from_micros(100), &mut Bells::default()),
            Some(Woke::Slice)
        );
    }

    /// The timer of a nap that a ring ended is still set, and the sleep
    /// that follows takes it off: the sleep lasts its slice.
    #[test]
    fn a_sleep_is_not_ended_by_a_stale_nap_timer() {
        let waiter = Waiter::new().unwrap();
        waiter.ring();
        assert_eq!(
            waiter.nap(Duration::from_millis(5), &mut Bells::default()),
            Some(Woke::Rung)
        );
        assert_eq!(
            waiter.sleep(Duration::from_millis(50), &mut Bells::default()),
            Some(Woke::Slice)
        );
    }

    /// A datagram on a watched bell ends a nap and a sleep that only it
    /// could end in the test's time, also when it came before the wait, and
    /// the wait names the bell by its number. A datagram ends one wait: the
    /// next ends on its timer while the first is still unread, and a ring
    /// with a bell ends a wait as a ring.
    #[test]
    fn a_bell_ends_a_wait_and_names_itself() {
        use std::os::{fd::AsFd, unix::net::UnixDatagram};
        let waiter = Waiter::new().unwrap();
        let (bell, extension) = UnixDatagram::pair().unwrap();
        let (other, _far) = UnixDatagram::pair().unwrap();
        waiter.watch(bell.as_fd(), 5).unwrap();
        waiter.watch(other.as_fd(), 6).unwrap();
        let mut bells = Bells::default();
        extension.send(&[0]).unwrap();
        assert_eq!(waiter.nap(HOUR, &mut bells), Some(Woke::Bell));
        assert_eq!(bells.numbers(), [5]);
        let short = Duration::from_millis(1);
        assert_eq!(waiter.nap(short, &mut bells), Some(Woke::Timer));
        assert!(bells.numbers().is_empty());
        thread::scope(|scope| {
            scope.spawn(|| {
                thread::sleep(Duration::from_millis(1));
                extension.send(&[0]).unwrap();
            });
            assert_eq!(waiter.sleep(HOUR, &mut bells), Some(Woke::Bell));
        });
        assert_eq!(bells.numbers(), [5]);
        extension.send(&[0]).unwrap();
        waiter.ring();
        assert_eq!(waiter.sleep(HOUR, &mut bells), Some(Woke::Rung));
        assert_eq!(bells.numbers(), [5]);
        // A bell whose descriptor closed is watched no more.
        drop(bell);
        let _ = extension.send(&[0]);
        assert_eq!(waiter.sleep(short, &mut bells), Some(Woke::Slice));
    }

    /// Prints how late NOTE_CRITICAL naps of 20 (LISTENING), 50, 100, 200
    /// and 250 us end after their deadlines, and how long a ring takes to
    /// end a nap on another thread, both at the class of a link's thread.
    /// It asserts nothing: run it at idle and under load, with
    /// `cargo test --release --lib pace::tests::lateness -- --ignored
    /// --nocapture`.
    #[test]
    #[ignore = "measures this Mac's timers"]
    fn lateness() {
        const ROUNDS: usize = 2000;
        fn initiated() {
            // SAFETY: sets only this thread's own class.
            unsafe {
                libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0)
            };
        }
        fn percentiles(what: &str, mut samples: Vec<Duration>) {
            samples.sort();
            let at = |fraction: f64| samples[((samples.len() - 1) as f64 * fraction) as usize];
            println!(
                "{what}: p50 {:?} p99 {:?} max {:?}",
                at(0.5),
                at(0.99),
                samples[samples.len() - 1]
            );
        }
        initiated();
        let waiter = Waiter::new().unwrap();
        for micros in [20, 50, 100, 200, 250] {
            let wait = Duration::from_micros(micros);
            let late = (0..ROUNDS).map(|_| {
                let start = Instant::now();
                assert_eq!(waiter.nap(wait, &mut Bells::default()), Some(Woke::Timer));
                start.elapsed().saturating_sub(wait)
            });
            percentiles(&format!("{micros} us nap, late by"), late.collect());
        }
        let (ready, napping) = mpsc::channel();
        let (ended, back) = mpsc::channel();
        let hops: Vec<Duration> = thread::scope(|scope| {
            let waiter = &waiter;
            scope.spawn(move || {
                initiated();
                for _ in 0..ROUNDS {
                    ready.send(()).unwrap();
                    assert_eq!(waiter.nap(HOUR, &mut Bells::default()), Some(Woke::Rung));
                    ended.send(Instant::now()).unwrap();
                }
            });
            (0..ROUNDS)
                .map(|_| {
                    napping.recv().unwrap();
                    // The other thread is in its wait well before this.
                    thread::sleep(Duration::from_micros(200));
                    let rung = Instant::now();
                    waiter.ring();
                    back.recv().unwrap().saturating_duration_since(rung)
                })
                .collect()
        });
        percentiles("ring to return", hops);
    }
}
