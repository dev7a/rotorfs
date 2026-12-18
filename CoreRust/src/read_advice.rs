//! Read advice for a lane's transactions. A lane prepares a transaction's
//! messages a group at a time, and a group waits for its slowest pread
//! (read.rs), so on its own a lane keeps at most TLShareDepth reads at its
//! storage. When a lane admits a READ, a BATCH or a batch's successor on an
//! APFS share, the transaction joins the queue of the share's volume (its
//! st_dev, here a device), and the device's worker asks the kernel to start
//! reading each entry's pages (F_RDADVISE), an entry being a batch entry or
//! one 1 MiB message of a READ: transaction by transaction in admission
//! order, entry by entry. The lanes' preads then find the pages on their way
//! or cached, and the storage reads ahead of the groups instead of a group at
//! a time. A device holds at most ADVISED_PER_DEVICE entries advised and not
//! yet read, across every lane and session of the process: past about that
//! depth the storage this was measured on serves random reads more slowly.
//! An entry counts from its advice until its pread returns, or until its
//! transaction ends with it unread; each release wakes the worker if a
//! transaction waits. Advice only fills the serving Mac's page cache sooner:
//! what each pread returns, and when each frame may leave, are unchanged.
use std::{
    collections::VecDeque,
    ffi::{c_int, c_void},
    ptr,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{
            AtomicBool, AtomicU8, AtomicU32, AtomicU64, AtomicUsize,
            Ordering::{AcqRel, Acquire, Relaxed, SeqCst},
        },
    },
    thread,
};

/// The advised entries a device holds at most, whatever their size. A
/// Thunderbolt RAID reads random 16 KiB pages fastest at about 16 in flight,
/// and an SSD at a few more; a client takes at most about 48K pages a second,
/// which about 10 in flight cover on that RAID. Whole 1 MiB entries count one
/// each, as their reads are sequential within: three cold files streamed
/// from a 3-drive RAID stripe fastest at about 16 such entries too, against
/// 8 or 32.
pub(crate) const ADVISED_PER_DEVICE: u32 = 16;

/// A device (a share's st_dev) and the transactions waiting for its advice,
/// shared by every lane of the process.
pub(crate) struct Device {
    id: u64,
    held: AtomicU32,
    /// The most it held at once.
    peak: AtomicU32,
    /// Transactions with entries to advise, in admission order.
    queue: Mutex<VecDeque<Arc<Advice>>>,
    /// The queue holds a transaction: stored with the queue locked.
    queued: AtomicBool,
    /// A worker drains the queue: from its dispatch until it gives the queue
    /// up, which it may take back before it returns.
    running: AtomicBool,
}
static DEVICES: Mutex<Vec<Arc<Device>>> = Mutex::new(Vec::new());

/// The device `id`.
pub(crate) fn device(id: u64) -> Arc<Device> {
    let mut devices = DEVICES.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(device) = devices.iter().find(|device| device.id == id) {
        return Arc::clone(device);
    }
    let device = Arc::new(Device {
        id,
        held: AtomicU32::new(0),
        peak: AtomicU32::new(0),
        queue: Mutex::new(VecDeque::new()),
        queued: AtomicBool::new(false),
        running: AtomicBool::new(false),
    });
    devices.push(Arc::clone(&device));
    device
}

/// The most advised entries any device held at once.
pub(crate) fn peak() -> u32 {
    let devices = DEVICES.lock().unwrap_or_else(PoisonError::into_inner);
    devices
        .iter()
        .map(|device| device.peak.load(Relaxed))
        .max()
        .unwrap_or(0)
}

// libdispatch runs the workers.
unsafe extern "C" {
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut c_void;
    fn dispatch_async_f(
        queue: *mut c_void,
        context: *mut c_void,
        work: unsafe extern "C" fn(*mut c_void),
    );
    fn qos_class_self() -> u32;
}

/// How the worker left a transaction.
enum Left {
    /// Every entry was advised or read, or the transaction ended.
    Done,
    /// The device holds its limit.
    Full,
}

impl Device {
    /// Counts one more advised entry, unless the device holds its limit.
    fn acquire(&self) -> bool {
        self.held
            .try_update(SeqCst, SeqCst, |held| {
                (held < ADVISED_PER_DEVICE).then_some(held + 1)
            })
            .map(|held| self.peak.fetch_max(held + 1, Relaxed))
            .is_ok()
    }
    /// An entry it counted was read, or ended unread: a waiting transaction
    /// may take its place.
    pub(crate) fn release(self: &Arc<Self>) {
        self.held.fetch_sub(1, SeqCst);
        self.wake();
    }
    /// Advised entries it holds now.
    pub(crate) fn held(&self) -> u32 {
        self.held.load(SeqCst)
    }
    /// Dispatches the worker when a transaction waits and none runs.
    fn wake(self: &Arc<Self>) {
        if !self.queued.load(SeqCst) || self.running.swap(true, SeqCst) {
            return;
        }
        // SAFETY: a plain libdispatch call, at the calling thread's QoS.
        let queue = unsafe { dispatch_get_global_queue(qos_class_self() as isize, 0) };
        if queue.is_null() {
            self.running.store(false, SeqCst);
            return;
        }
        let context = Arc::into_raw(Arc::clone(self));
        // SAFETY: the work owns this reference to the device.
        unsafe { dispatch_async_f(queue, context.cast_mut().cast(), work) };
    }
    /// The worker: it advises the queue's transactions while the device has
    /// room.
    /// Before it returns it looks again, so a release or an admission that
    /// found it running never goes without a worker: of its store of
    /// `running` and their change to `held` or `queued`, all SeqCst, one
    /// sees the other.
    fn run(&self) {
        loop {
            self.drain();
            self.running.store(false, SeqCst);
            if !self.queued.load(SeqCst)
                || self.held() >= ADVISED_PER_DEVICE
                || self.running.swap(true, SeqCst)
            {
                return;
            }
        }
    }
    fn drain(&self) {
        loop {
            let front = {
                let queue = self.queue.lock().unwrap_or_else(PoisonError::into_inner);
                let Some(front) = queue.front() else {
                    self.queued.store(false, SeqCst);
                    return;
                };
                Arc::clone(front)
            };
            if let Left::Full = front.run(self) {
                return;
            }
            let mut queue = self.queue.lock().unwrap_or_else(PoisonError::into_inner);
            queue.pop_front();
            self.queued.store(!queue.is_empty(), SeqCst);
        }
    }
}

/// A worker: it runs the device's queue, then leaves the next dispatch to a
/// release or an admission.
unsafe extern "C" fn work(context: *mut c_void) {
    // SAFETY: Device::wake gave this work one reference.
    let device = unsafe { Arc::from_raw(context.cast_const().cast::<Device>()) };
    device.run();
}

/// An entry neither advised nor read.
const FRESH: u8 = 0;
/// Advised, or being advised: it counts on its device.
const HELD: u8 = 1;
/// Its pread started, or its transaction ended.
const READ: u8 = 2;
/// Set in Advice::next once no entry may be advised.
const STOPPED: usize = 1 << (usize::BITS - 1);

/// One batch entry or READ message: the physical ranges of its file it
/// reads.
pub(crate) struct Entry {
    descriptor: c_int,
    /// (offset, bytes); a range of no bytes is none.
    ranges: [(u64, u64); 2],
    state: AtomicU8,
}
impl Entry {
    pub(crate) fn new(descriptor: c_int, ranges: [(u64, u64); 2]) -> Self {
        Self {
            descriptor,
            ranges,
            state: AtomicU8::new(FRESH),
        }
    }
}

/// A transaction's advice, which it holds and stops before its descriptors
/// close. Its device's worker advises its entries in order.
///
/// # Safety
/// The worker counts an entry on the device and uses its descriptor only
/// between storing `inflight` and clearing it. It counts the entry, then
/// claims it by a SeqCst exchange of `next`, which fails once STOPPED is set,
/// and then it gives the count back and uses no descriptor. `stop` sets
/// STOPPED, then waits for `inflight` to clear, both SeqCst: either the
/// worker finds STOPPED, or `stop` sees it in flight and waits for its advice
/// to return. So once `stop` returned, nothing of this transaction counts on
/// the device and none of its descriptors is used; the device's queue may
/// hold it a while longer, as plain state.
pub(crate) struct Advice {
    device: Arc<Device>,
    entries: Box<[Entry]>,
    /// The next entry to advise, with STOPPED once none may be.
    next: AtomicUsize,
    inflight: AtomicBool,
    /// Entries whose advice the kernel took.
    advised: AtomicU64,
}
impl Advice {
    /// A transaction's advice, queued on its device.
    pub(crate) fn start(device: Arc<Device>, entries: Vec<Entry>) -> Arc<Self> {
        let advice = Arc::new(Self {
            device,
            entries: entries.into_boxed_slice(),
            next: AtomicUsize::new(0),
            inflight: AtomicBool::new(false),
            advised: AtomicU64::new(0),
        });
        let device = &advice.device;
        {
            let mut queue = device.queue.lock().unwrap_or_else(PoisonError::into_inner);
            queue.push_back(Arc::clone(&advice));
            device.queued.store(true, SeqCst);
        }
        device.wake();
        advice
    }
    /// Advises entries in order until none is left or the device is full.
    fn run(&self, device: &Device) -> Left {
        loop {
            self.inflight.store(true, SeqCst);
            let next = self.next.load(SeqCst);
            let Some(entry) = self.entries.get(next) else {
                self.inflight.store(false, SeqCst);
                return Left::Done;
            };
            // An entry whose pread started is passed over, uncounted.
            let fresh = entry.state.load(Acquire) == FRESH;
            if fresh && !device.acquire() {
                self.inflight.store(false, SeqCst);
                return Left::Full;
            }
            if self
                .next
                .compare_exchange(next, next + 1, SeqCst, Relaxed)
                .is_err()
            {
                // The transaction ended.
                if fresh {
                    device.held.fetch_sub(1, SeqCst);
                }
                self.inflight.store(false, SeqCst);
                return Left::Done;
            }
            if fresh {
                if entry
                    .state
                    .compare_exchange(FRESH, HELD, AcqRel, Acquire)
                    .is_ok()
                {
                    let taken = entry
                        .ranges
                        .iter()
                        .filter(|&&(_, bytes)| bytes != 0)
                        .all(|&(offset, bytes)| advise(entry.descriptor, offset, bytes));
                    if taken {
                        self.advised.fetch_add(1, Relaxed);
                    }
                } else {
                    // Its pread started meanwhile.
                    device.held.fetch_sub(1, SeqCst);
                }
            }
            self.inflight.store(false, SeqCst);
        }
    }
    /// Entry `index`'s pread starts: it is never advised after this. The
    /// device, when the entry counts there, is the caller's to release once
    /// the pread returned.
    pub(crate) fn read(&self, index: usize) -> Option<&Arc<Device>> {
        let entry = self.entries.get(index)?;
        (entry.state.swap(READ, AcqRel) == HELD).then_some(&self.device)
    }
    /// The transaction ends: once this returns no entry is advised, and none
    /// counts on the device, as no pread of the transaction runs any more (a
    /// transaction ends after its fills).
    pub(crate) fn stop(&self) {
        self.next.fetch_or(STOPPED, SeqCst);
        while self.inflight.load(SeqCst) {
            thread::yield_now();
        }
        for entry in &self.entries {
            if entry.state.swap(READ, AcqRel) == HELD {
                self.device.release();
            }
        }
    }
    /// Entries whose advice the kernel took.
    pub(crate) fn advised(&self) -> u64 {
        self.advised.load(Relaxed)
    }
}

/// Asks the kernel to start reading `bytes` at `offset` of `descriptor`. It
/// returns once the reads are queued, false if the kernel refused; a refusal
/// only loses the head start.
pub(crate) fn advise(descriptor: c_int, offset: u64, bytes: u64) -> bool {
    let advice = libc::radvisory {
        ra_offset: offset as libc::off_t,
        ra_count: bytes as c_int,
    };
    // SAFETY: Advice's contract keeps the descriptor open through this call;
    // the record is read during it only.
    unsafe { libc::fcntl(descriptor, libc::F_RDADVISE, ptr::from_ref(&advice)) == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::Write,
        os::fd::AsRawFd,
        time::{Duration, Instant},
    };

    /// How long `settle` waits: only a guard against a hang, as the worker
    /// runs on a global queue that every test of the process shares.
    const GUARD: Duration = Duration::from_secs(60);

    /// A device no file has (st_dev is 32 bits wide), one per test.
    fn unused(test: u64) -> Arc<Device> {
        device((2 << 32) + test)
    }
    /// `count` 16 KiB entries of `descriptor`.
    fn entries(descriptor: c_int, count: usize) -> Vec<Entry> {
        (0..count)
            .map(|index| Entry::new(descriptor, [(index as u64 * 16384, 16384), (0, 0)]))
            .collect()
    }
    /// Waits until the device's worker gave the queue up for good: it is
    /// empty, or the device full. A worker that just gave it up takes it back
    /// otherwise.
    fn settle(device: &Device) {
        let deadline = Instant::now() + GUARD;
        while device.running.load(SeqCst)
            || (device.queued.load(SeqCst) && device.held() < ADVISED_PER_DEVICE)
        {
            assert!(
                Instant::now() < deadline,
                "the device's worker did not settle within {GUARD:?}"
            );
            thread::sleep(Duration::from_millis(1));
        }
    }
    fn next(advice: &Advice) -> usize {
        advice.next.load(SeqCst) & !STOPPED
    }

    #[test]
    fn batches_take_their_device_in_admission_order_and_each_read_makes_room() {
        // A descriptor no file has: the kernel refuses each advice, which
        // counts all the same.
        let device = unused(1);
        let first = Advice::start(Arc::clone(&device), entries(-1, 12));
        let second = Advice::start(Arc::clone(&device), entries(-1, 12));
        settle(&device);
        assert_eq!((next(&first), next(&second), device.held()), (12, 4, 16));
        assert_eq!((first.advised(), second.advised()), (0, 0));
        // Each pread that returns makes room for one more entry, and wakes
        // the worker.
        for index in 0..3 {
            first.read(index).unwrap().release();
        }
        settle(&device);
        assert_eq!((next(&second), device.held()), (7, 16));
        // An entry whose pread starts before its advice is never advised and
        // never counted; one read twice, as a retry reads it, counts once.
        assert!(second.read(7).is_none());
        assert!(first.read(0).is_none());
        // A transaction's end releases what it still counts.
        first.stop();
        settle(&device);
        assert_eq!((next(&second), device.held()), (12, 11));
        second.stop();
        assert_eq!(device.held(), 0);
        assert_eq!(device.peak.load(Relaxed), ADVISED_PER_DEVICE);
        assert!(!device.queued.load(SeqCst));
    }

    #[test]
    fn advice_the_kernel_takes_is_counted() {
        let mut file = tempfile();
        file.write_all(&[7; 4 * 16384]).unwrap();
        let device = unused(2);
        let advice = Advice::start(Arc::clone(&device), entries(file.as_raw_fd(), 4));
        settle(&device);
        assert_eq!((advice.advised(), device.held()), (4, 4));
        for index in 0..4 {
            advice.read(index).unwrap().release();
        }
        advice.stop();
        assert_eq!(device.held(), 0);
    }

    #[test]
    fn nothing_counts_once_a_transaction_ended() {
        // However the worker and the end interleave, the end returns with
        // nothing counted, and the worker counts nothing after it.
        let device = unused(3);
        for _ in 0..200 {
            let advice = Advice::start(Arc::clone(&device), entries(-1, 12));
            advice.stop();
            assert_eq!(device.held(), 0);
            settle(&device);
            assert_eq!(device.held(), 0);
        }
    }

    /// A new file, removed once opened.
    fn tempfile() -> std::fs::File {
        let path = std::env::temp_dir().join(format!(
            "rotorfs-read-advice-{}-{:?}",
            std::process::id(),
            thread::current().id()
        ));
        // A run killed before the remove below leaves the name, and a later
        // process may have its ID: such a file goes first.
        let _ = std::fs::remove_file(&path);
        let file = std::fs::File::options()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(&path).unwrap();
        file
    }
}
