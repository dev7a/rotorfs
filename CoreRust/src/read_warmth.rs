//! Keeps the processor's clock up while a mounted folder is read.
//!
//! macOS runs a folder's read path on efficiency cores for seconds to
//! minutes at a time: the reading program's thread, FSKit's daemon, the
//! kernel's FSKit threads and the extension's threads that answer the read.
//! Each of them waits for the next most of the time, so the cores look idle
//! and their clock falls, and the read falls with it. A program that works
//! between its reads stays there throughout. One thread that stays busy
//! keeps the efficiency cores at their top clock, which can make such a
//! reader about half again as fast. It does not bring the read path to the
//! performance cores, and nothing else the extension does is known to.
//!
//! The thread spins while a read started within `HOLD_NS`, and is parked
//! otherwise. It runs at utility, which the efficiency cores take, and
//! holds no lock and touches no state of a volume. A read's start costs one
//! clock read and two atomic operations. `RotorFSReadWarmthAllow` turns it
//! off, for Low Power Mode.
use std::sync::OnceLock;
use std::sync::atomic::{
    AtomicBool, AtomicU64,
    Ordering::{Acquire, Relaxed, SeqCst},
};
use std::thread::Thread;

/// How long after a read's start the thread stays busy, in nanoseconds: far
/// longer than the gaps of a stream, and short enough that a lone read
/// costs little.
const HOLD_NS: u64 = 50_000_000;
/// Minimum spacing between `SeqCst` timestamp refreshes while the warmth
/// thread is already awake, in nanoseconds: 50x shorter than `HOLD_NS`, so
/// streaming reads avoid per-callback `SeqCst` barriers and cache-line
/// invalidations without ever risking an early park.
const TOUCH_INTERVAL_NS: u64 = 1_000_000;
/// The spin hints between two looks at the clock.
const SPINS: u32 = 256;

/// Places a hot atomic field on its own 128-byte Apple Silicon cache line so
/// read-path `touch()` calls never false-share with the spinning thread.
#[repr(align(128))]
struct CacheLine<T>(T);

pub(crate) struct Warmth {
    /// When the latest read started, on the raw uptime clock; zero before
    /// the first or after `allow(false)`.
    latest: CacheLine<AtomicU64>,
    /// The thread is parked, or about to park: a read's start then wakes it.
    parked: CacheLine<AtomicBool>,
    allowed: AtomicBool,
    /// The thread, started with the first read; none if it could not start.
    worker: OnceLock<Option<Thread>>,
    /// The spells of spinning so far, of `SPINS` hints each (tests only,
    /// isolated onto its own cache line).
    #[cfg(test)]
    spells: CacheLine<AtomicU64>,
    /// The times the thread parked so far (tests only).
    #[cfg(test)]
    parks: AtomicU64,
    /// The test's own time, which both a read's start and the thread read;
    /// zero for the raw uptime clock (tests only).
    #[cfg(test)]
    time: AtomicU64,
}

impl Warmth {
    /// A warmth that may keep the clock up, when `allowed`, until told
    /// otherwise.
    pub(crate) const fn new(allowed: bool) -> Self {
        Self {
            latest: CacheLine(AtomicU64::new(0)),
            parked: CacheLine(AtomicBool::new(false)),
            allowed: AtomicBool::new(allowed),
            worker: OnceLock::new(),
            #[cfg(test)]
            spells: CacheLine(AtomicU64::new(0)),
            #[cfg(test)]
            parks: AtomicU64::new(0),
            #[cfg(test)]
            time: AtomicU64::new(0),
        }
    }
    /// The time now: on the raw uptime clock, or in a test that set a time
    /// of its own, that time.
    fn now(&self) -> u64 {
        #[cfg(test)]
        {
            let time = self.time.load(SeqCst);
            if time != 0 {
                return time;
            }
        }
        clock()
    }
    /// A read started now. The thread looks at `latest` after it said it
    /// parks, and this looks at `parked` after it stored `latest`, so one of
    /// the two sees the other. While the thread is already awake and
    /// `latest` is within `TOUCH_INTERVAL_NS` (<< `HOLD_NS`), skip the
    /// `SeqCst` store/load completely.
    fn touch(&'static self) {
        if !self.allowed.load(Acquire) {
            return;
        }
        let now = self.now();
        let previous = self.latest.0.load(Relaxed);
        if previous != 0
            && now.saturating_sub(previous) < TOUCH_INTERVAL_NS
            && !self.parked.0.load(Relaxed)
            && self.worker.get().is_some()
        {
            return;
        }
        self.latest.0.store(now, SeqCst);
        let worker = self.worker.get_or_init(|| {
            std::thread::Builder::new()
                .name("RotorFS read warmth".into())
                .spawn(move || self.run())
                .ok()
                .map(|handle| handle.thread().clone())
        });
        if self.parked.0.load(SeqCst)
            && let Some(worker) = worker
        {
            worker.unpark();
        }
    }
    fn allow(&self, allowed: bool) {
        self.allowed.store(allowed, SeqCst);
        if !allowed {
            // Clear `latest` so the first touch after re-enabling always takes
            // the full `SeqCst` wakeup path rather than the throttled fast path.
            self.latest.0.store(0, SeqCst);
        }
    }
    /// Whether the thread is to spin at `now`.
    fn due(&self, now: u64) -> bool {
        due(now, self.latest.0.load(SeqCst), self.allowed.load(SeqCst))
    }
    fn run(&self) {
        // SAFETY: sets the class of this thread, which is this function's.
        unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_UTILITY, 0) };
        loop {
            if self.due(self.now()) {
                for _ in 0..SPINS {
                    std::hint::spin_loop();
                }
                #[cfg(test)]
                self.spells.0.fetch_add(1, SeqCst);
                continue;
            }
            self.parked.0.store(true, SeqCst);
            if !self.due(self.now()) {
                #[cfg(test)]
                self.parks.fetch_add(1, SeqCst);
                std::thread::park();
            }
            self.parked.0.store(false, SeqCst);
        }
    }
}

/// Whether a thread is to spin at `now` after a read that started at
/// `latest`, zero for none yet.
fn due(now: u64, latest: u64, allowed: bool) -> bool {
    allowed && latest != 0 && now.saturating_sub(latest) < HOLD_NS
}

fn clock() -> u64 {
    crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW)
}

/// The process's warmth. The crate's tests start it not allowed, so a test
/// that reads leaves no thread spinning beside the others.
static WARMTH: Warmth = Warmth::new(cfg!(not(test)));

/// A read of a mounted folder started.
pub(crate) fn touch() {
    WARMTH.touch();
}

/// Lets the process keep the clock up while it reads, or not. It may until
/// told otherwise. A read that starts after a change follows it.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReadWarmthAllow(allowed: bool) {
    WARMTH.allow(allowed);
}

#[cfg(test)]
#[path = "read_warmth_tests.rs"]
mod tests;
