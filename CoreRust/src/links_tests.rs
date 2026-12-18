//! Links over the made-up wire (ibv_fake.rs): each test makes links of the
//! queue pairs of a wire's two ends in registries of its own, so the tests
//! run side by side, and opens scripted channels on them. A link is made as
//! the product makes one: by a call of `ensure` whose making adopts the
//! queue pair, as this process's own link hello does (`Registry::made`), or
//! by `answer` and its adoption, as a peer's link hello does
//! (`Registry::answered`). A link's thread is the real one, and the
//! resources it destroys are an owner's, over the made-up device's objects
//! (`Device::created`).
//!
//! No test depends on how long a thread takes. A registry's waits are its
//! own: most links here sleep at once and turn every millisecond, a link
//! that must stay asleep has a slice of an hour, and a link whose time
//! matters reads a clock that only its test moves. A test waits for what
//! another thread does by looking again every millisecond, and fails after
//! HORIZON.
use super::*;
use crate::{
    cell,
    cells::{
        lane::{Need, Outbox, Trigger},
        link::Landed,
        server::{self, Event, tests as session},
    },
    crc,
    ibv::{
        self,
        fake::{Device, Fate, Wire},
    },
};
use std::{
    cell::Cell,
    collections::VecDeque,
    slice,
    sync::atomic::AtomicUsize,
    thread::ScopedJoinHandle,
    time::{Duration, Instant},
};

/// The key of each end's memory region.
const LKEY: u32 = 0x77;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
/// The slots of each end's slab: the receives, the SEND depth, and more.
const SLOTS: u16 = 128;
/// The request every scripted cell belongs to, and its payload's bytes.
const REQUEST: u64 = 5;
const BYTES: usize = 24;
/// Every object of a made-up device that an owner's retirement destroys.
const ALL: u32 = ibv::fake::QUEUE_PAIR | ibv::fake::SEND_QUEUE | ibv::fake::RECEIVE_QUEUE;
/// Longer than any test takes: a wait that reaches it fails its test.
const HORIZON: Duration = Duration::from_secs(60);
/// The RDMA device a link that this process made is on.
const DEVICE: &CStr = c"rdma_en1";
/// A link that sleeps as soon as nothing happens and turns every
/// millisecond, and that silence never retires.
const QUICK: Timing = Timing {
    warm: 0.,
    slice: Duration::from_millis(1),
    stall: 1e9,
    clock: queue::monotonic,
};
/// A call of `ensure` that nothing of its caller's ends.
static RUNS: AtomicI32 = AtomicI32::new(0);
const FREE: Limit<'static> = Limit {
    stop: &RUNS,
    deadline: f64::INFINITY,
};
/// Longer than any test waits for a nap or a sleep to end on its own.
const HOUR: Duration = Duration::from_secs(3600);
/// A link that sleeps as soon as nothing happens, until it is woken.
const ASLEEP: Timing = Timing {
    slice: HOUR,
    ..QUICK
};

/// What a scripted channel is told to do, and what happened to it.
#[derive(Default)]
struct Script {
    /// The DATA cells still to queue, and the sequence of the next one.
    send: u64,
    next: u64,
    /// What the landing of a cell fails with.
    refuses: Option<c_int>,
    /// What the channel answers `busy`.
    busy: bool,
    /// Why the channel needs the link's thread to poll (`need`): no cause
    /// when it does not.
    polls: Hold,
    /// Otherwise, the channel listens for a cell that may land at any
    /// moment (`need`).
    listens: bool,
    /// Otherwise, the peer's cells to the next one the channel must take
    /// at once (`need`).
    cells: Option<u64>,
    /// Otherwise, the DATA cell of its own whose answer the channel must
    /// take at once, once the channel queued it (`need`).
    answer: Option<u64>,
    /// The sequences of the cells that landed.
    landed: Vec<u64>,
    /// Every call of `end`.
    ended: Vec<(c_int, bool)>,
    /// The channel was dropped.
    dropped: bool,
    /// The channel is a mounted folder's (`hands`): its link adds an extent
    /// to its slab before it opens.
    hands: bool,
    /// The read end of the pipe the channel leaves when it closes
    /// (`forsake`), whose other end stands for the folder's extension.
    token: Option<OwnedFd>,
    /// What `arm` answers: the peer handed the channel something.
    handed: bool,
    /// The wait the channel is armed for, 0 once it is disarmed, and the
    /// numbers of the waits it was armed for.
    armed: u32,
    waits: Vec<u32>,
    /// The Agent's end of the channel's bell, which `rung` reads, the
    /// datagrams it read, and when the last wait it rang for ended.
    bell: Option<std::os::unix::net::UnixDatagram>,
    rung: usize,
    woke: u64,
}
type Shared = Arc<Mutex<Script>>;
struct Scripted(Shared);
/// The payload of DATA cell `sequence` of `channel`.
fn pattern(channel: u32, sequence: u64) -> [u8; BYTES] {
    std::array::from_fn(|index| (index as u64 * 31 + sequence * 7 + u64::from(channel)) as u8)
}
impl Channel for Scripted {
    fn hands(&self) -> bool {
        self.0.lock().unwrap().hands
    }
    fn forsake(&mut self) -> cells::lane::Forsaken {
        cells::lane::Forsaken {
            slots: Vec::new(),
            held: self.0.lock().unwrap().token.take(),
        }
    }
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        let mut script = self.0.lock().unwrap();
        assert!(script.ended.is_empty(), "a cell for a channel that ended");
        let header = cell.header;
        // SAFETY: the cell landed whole in this slot of the live slab,
        // which nothing writes during the call.
        let payload = unsafe {
            slice::from_raw_parts(pool.at(cell.slot).add(HEADER), header.payload as usize)
        };
        assert!(header.intact(payload, crc::checksum));
        assert_eq!(payload, pattern(header.channel, header.sequence));
        if let Some(code) = script.refuses {
            return Err(code);
        }
        script.landed.push(header.sequence);
        Ok(())
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let mut script = self.0.lock().unwrap();
        assert!(script.ended.is_empty(), "a channel that ended is fed");
        while script.send != 0 && out.room() != 0 {
            let Some(slot) = out.take() else {
                break;
            };
            let sequence = script.next;
            let payload = pattern(out.channel(), sequence);
            // SAFETY: a slot the channel holds, at least a cell long.
            unsafe { ptr::copy_nonoverlapping(payload.as_ptr(), pool.at(slot).add(HEADER), BYTES) };
            pool.mark(slot, pool.dirty(slot).max(HEADER + BYTES));
            let header = cell::Header::data(
                out.channel(),
                REQUEST,
                sequence,
                sequence * PAYLOAD as u64,
                &payload,
                false,
                crc::checksum,
            );
            assert!(out.data(slot, header));
            script.send -= 1;
            script.next += 1;
        }
    }
    fn end(&mut self, code: c_int, lost: bool) {
        self.0.lock().unwrap().ended.push((code, lost));
    }
    fn busy(&self) -> bool {
        self.0.lock().unwrap().busy
    }
    fn need(&self) -> Need {
        let script = self.0.lock().unwrap();
        // A cell is named from the feed that queues it, as a session's is.
        let answer = script.answer.filter(|&sequence| sequence < script.next);
        if !script.polls.is_empty() {
            return Need::Poll(script.polls);
        }
        if script.listens {
            return Need::Listen;
        }
        match (script.cells, answer) {
            (Some(cells), _) => Need::Cells(cells),
            (None, Some(sequence)) => Need::Answer(Trigger {
                request: REQUEST,
                sequence,
            }),
            (None, None) => Need::Idle,
        }
    }
    fn arm(&self, wait: u32) -> bool {
        let mut script = self.0.lock().unwrap();
        assert_ne!(wait, 0);
        script.armed = wait;
        script.waits.push(wait);
        script.handed
    }
    fn disarm(&self) {
        self.0.lock().unwrap().armed = 0;
    }
    fn rung(&mut self, woke: u64) {
        let mut script = self.0.lock().unwrap();
        script.woke = woke;
        let mut byte = [0_u8; 1];
        while script
            .bell
            .as_ref()
            .is_some_and(|bell| bell.recv(&mut byte).is_ok())
        {
            script.rung += 1;
        }
    }
}
impl Drop for Scripted {
    fn drop(&mut self) {
        self.0.lock().unwrap().dropped = true;
    }
}
/// A scripted channel, not yet attached, and its script.
fn channel() -> (Box<dyn Channel>, Shared) {
    let script = Shared::default();
    (Box::new(Scripted(Arc::clone(&script))), script)
}
fn landed(script: &Shared) -> Vec<u64> {
    script.lock().unwrap().landed.clone()
}
fn ended(script: &Shared) -> Vec<(c_int, bool)> {
    script.lock().unwrap().ended.clone()
}
fn dropped(script: &Shared) -> bool {
    script.lock().unwrap().dropped
}

/// Looks every millisecond until `done`, and fails after HORIZON.
fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + HORIZON;
    while !done() {
        assert!(Instant::now() < deadline, "no {what} within the horizon");
        thread::sleep(Duration::from_millis(1));
    }
}

thread_local! {
    /// Where this thread counts its reads of a test's clock, if its test
    /// counts them (`counted`).
    static READS: Cell<Option<&'static AtomicUsize>> = const { Cell::new(None) };
}
/// Counts each read this thread makes of a test's clock (`read`) in
/// `reads`.
fn counted(reads: &'static AtomicUsize) {
    READS.set(Some(reads));
}
/// A test's clock, which stands at `clock` milliseconds: the read is
/// counted first, if the reading thread counts its reads, so a read counted
/// after a test moved the clock sees the time it moved it to.
fn read(clock: &AtomicU64) -> f64 {
    if let Some(reads) = READS.get() {
        reads.fetch_add(1, Ordering::SeqCst);
    }
    clock.load(Ordering::SeqCst) as f64 / 1000.
}
/// Whether `call`, whose thread counts its clock reads in `reads`, waits
/// on after the first look it began once `from` was taken from `reads`: it
/// read the clock four times since, and has not ended. A call's wait reads
/// the clock once as it begins, for its deadline, and once a look, and a
/// call that ends reads it once more as it ends (`Finish`), and then no
/// more. So a call whose wait began after `from` and ended on its first
/// look stops at three reads. That look saw the clock and the registry as
/// the test left them before it took `from`.
fn waits_on<T>(reads: &AtomicUsize, from: usize, call: &ScopedJoinHandle<'_, T>) -> bool {
    until("clock reads or end of the call", || {
        reads.load(Ordering::SeqCst) >= from + 4 || call.is_finished()
    });
    !call.is_finished()
}
/// A registry of a test's own. A link's thread borrows its registry for
/// as long as the process runs, so a test's is never freed.
fn registry(timing: Timing) -> &'static Registry {
    Box::leak(Box::new(Registry::new(timing)))
}
/// The key of a link to the peer whose certificate's fingerprint is all
/// `peer`.
fn key(peer: u8) -> Key {
    Key {
        fingerprint: [peer; 64],
        local: [0x11; 16],
        remote: [0x22; 16],
    }
}
/// The queue pair of `device` as a proved one arrives: an owner of its
/// objects and of a slab of `slots` cell slots.
/// The key the peer keeps the link `key(peer)` under, were its certificate
/// the same: the two GIDs, each at the other end.
fn far(peer: u8) -> Key {
    Key {
        fingerprint: [peer; 64],
        local: [0x22; 16],
        remote: [0x11; 16],
    }
}
fn setup(device: &mut Device, slots: usize) -> endpoint::Setup {
    endpoint::Setup {
        created: device.created(SLOT * slots),
        ..endpoint::Setup::default()
    }
}
fn fence() -> Arc<Fence> {
    Arc::new(Fence::new())
}

/// One end of a wire as a link: the device its queue pair is on, which
/// outlives the link's thread, and the link's handle.
struct End {
    registry: &'static Registry,
    device: Option<Box<Device>>,
    handle: Arc<Handle>,
    /// The scripts of the channels `open` opened, in that order.
    script: Vec<Shared>,
}
impl End {
    /// Makes the link `id` to peer `peer` of `device`'s queue pair in
    /// `registry`, as this process's own link hello does.
    fn adopt(registry: &'static Registry, device: Box<Device>, peer: u8, id: u8) -> Self {
        Self::adopt_with(registry, device, peer, id, fence(), None)
    }
    /// The same, behind `fence` and with `watch`.
    fn adopt_with(
        registry: &'static Registry,
        mut device: Box<Device>,
        peer: u8,
        id: u8,
        fence: Arc<Fence>,
        watch: Option<link_watch::Watched>,
    ) -> Self {
        let setup = setup(&mut device, SLOTS as usize);
        let adopted = registry.made(key(peer), DEVICE, [id; 16], setup, fence, watch);
        Self {
            registry,
            device: Some(device),
            handle: adopted.unwrap(),
            script: Vec::new(),
        }
    }
    /// Makes the link `id` under `key` of `device`'s queue pair in
    /// `registry`: as this process's own link hello does for
    /// `Origin::Made`, and as a link hello of the peer that this process
    /// answers does for `Origin::Answered`.
    fn adopt_as(
        registry: &'static Registry,
        mut device: Box<Device>,
        key: Key,
        id: u8,
        origin: Origin,
    ) -> Self {
        let setup = setup(&mut device, SLOTS as usize);
        let adopted = match origin {
            Origin::Made => registry.made(key, DEVICE, [id; 16], setup, fence(), None),
            Origin::Answered => registry.answered(key, [id; 16], setup, fence(), None),
        };
        let handle = adopted.unwrap();
        assert_eq!(handle.origin(), origin);
        Self {
            registry,
            device: Some(device),
            handle,
            script: Vec::new(),
        }
    }
    /// Opens a scripted channel on the link under `number`, which the
    /// other end drew.
    fn open_as(&mut self, number: u32) {
        let (channel, script) = channel();
        self.script.push(script);
        self.handle.attach_as(number, channel).unwrap();
    }
    /// What the link refuses a channel under `number` with. The channel is
    /// dropped with nothing called on it.
    fn refuses(&self, number: u32) -> c_int {
        let (channel, script) = channel();
        let refused = self.handle.attach_as(number, channel).unwrap_err();
        assert!(dropped(&script) && ended(&script).is_empty());
        refused
    }
    fn device(&self) -> &Device {
        self.device.as_ref().unwrap()
    }
    /// Opens a scripted channel on the link: its number.
    fn open(&mut self) -> u32 {
        let (channel, script) = channel();
        self.script.push(script);
        self.handle.attach(channel).unwrap()
    }
    /// Tells channel `at` of those opened to queue `count` more DATA
    /// cells, and wakes the link, as a thread that gives a channel cells
    /// does.
    fn send(&self, at: usize, count: u64) {
        self.script[at].lock().unwrap().send += count;
        self.handle.wake();
    }
    /// Waits until the link's thread polls: it makes turn after turn, and
    /// does not sleep.
    fn polls(&self) {
        self.turns(4 * u64::from(CHECK_POLLS));
        assert!(!self.handle.asleep());
    }
    /// Waits until the link's thread sleeps with nothing on its way to wake
    /// it (`Handle::rests`): it is past the check of its word, so a wake
    /// from here ends that sleep and is counted with it.
    fn sleeps(&self) {
        until("sleep", || self.handle.rests());
    }
    /// Waits until the link's thread made `count` more turns.
    fn turns(&self, count: u64) {
        let target = self.handle.turns() + count;
        until("turn", || self.handle.turns() >= target);
    }
    /// Waits until the link's thread checked its link with the clock as it
    /// read after this call, or retired: of the checks that begin from
    /// here, the second read the clock after the first began. A thread
    /// that sleeps checks before each sleep, and one that polls once per
    /// CHECK_POLLS turns.
    fn checked(&self) {
        let target = self.handle.checks() + 2;
        until("check", || {
            self.handle.checks() >= target || self.handle.retired().is_some()
        });
    }
    /// Waits until the link retired, with `code`.
    fn retired(&self, code: c_int) {
        until("retirement", || self.handle.retired().is_some());
        assert_eq!(self.handle.retired(), Some(code));
    }
    /// The link's queue pair and completion queues are destroyed, and
    /// nothing of it is on the wire, where it was end `end`.
    fn destroyed(&self, wire: &Wire, end: usize) {
        assert_eq!(self.device().destroyed(), ALL);
        assert_eq!(wire.posted(end), (0, 0));
    }
    /// The link is gone: its thread has ended, its resources are
    /// destroyed, it is out of its registry, every slot is back in its
    /// pool, every channel was dropped, and later requests fail with what
    /// retired it.
    fn gone(self, wire: &Wire, end: usize) {
        self.handle.join();
        self.destroyed(wire, end);
        let listed = |link: &Arc<Handle>| Arc::ptr_eq(link, &self.handle);
        assert!(!self.registry.state().links.iter().any(listed));
        // Every slot, with those of the extents its folders brought.
        let pool = self.handle.pool();
        assert!(pool.bytes() >= SLOTS as usize * SLOT);
        assert_eq!(pool.free(), pool.bytes() / SLOT);
        let code = self.handle.retired().unwrap();
        for script in &self.script {
            assert!(dropped(script));
        }
        let (channel, script) = channel();
        assert_eq!(self.handle.attach(channel), Err(code));
        assert!(dropped(&script) && ended(&script).is_empty());
        assert_eq!(self.handle.detach(1), Err(code));
    }
}
/// A test that fails leaves its links' threads running: they keep their
/// devices.
impl Drop for End {
    fn drop(&mut self) {
        if thread::panicking() {
            mem::forget(self.device.take());
        }
    }
}
/// A link at each end of a wire, in a registry of `timing` each, as the
/// link 7 to peer 1.
fn pair(timing: [Timing; 2]) -> (Arc<Wire>, End, End) {
    let (wire, [first, second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(timing[0]), first, 1, 7);
    let b = End::adopt(registry(timing[1]), second, 1, 7);
    (wire, a, b)
}

/// A handle goes to every thread that uses its link.
#[test]
fn a_handle_is_shared_between_threads() {
    fn shared<T: Send + Sync>() {}
    shared::<Handle>();
    shared::<Registry>();
}

/// When `adopt` returns, the link's thread has posted the receive depth:
/// a cell the peer sends at once finds a receive. The link has its ID, its
/// pool is the slab's, and it is up.
#[test]
fn adopt_returns_once_the_first_receives_are_posted() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let a = End::adopt(registry, first, 1, 7);
    assert_eq!(wire.posted(0), (0, RECEIVES));
    assert_eq!(a.handle.pool().free(), SLOTS as usize - RECEIVES);
    assert_eq!(a.handle.pool().slot_bytes(), SLOT);
    assert_eq!((a.handle.id(), a.handle.retired()), (&[7; 16], None));
    assert_eq!(a.device().destroyed(), 0);
    a.handle.retire(libc::ECANCELED);
    a.retired(libc::ECANCELED);
    a.gone(&wire, 0);
}

/// `find` returns a link that is up, for the same fingerprint, the same two
/// GIDs and the same ID, in the registry that adopted it, and nothing once
/// the link retired.
#[test]
fn find_matches_the_peer_the_route_and_the_id() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let a = End::adopt(registry, first, 1, 7);
    let found = registry.find(&key(1), &[7; 16]).unwrap();
    assert!(Arc::ptr_eq(&found, &a.handle));
    let other = [
        (key(2), [7; 16]),
        (key(1), [8; 16]),
        (
            Key {
                local: [0x12; 16],
                ..key(1)
            },
            [7; 16],
        ),
        (
            Key {
                remote: [0x21; 16],
                ..key(1)
            },
            [7; 16],
        ),
    ];
    for (key, id) in &other {
        assert!(registry.find(key, id).is_none());
    }
    // One bit of the fingerprint, and of the ID.
    let mut near = key(1);
    near.fingerprint[63] ^= 1;
    assert!(registry.find(&near, &[7; 16]).is_none());
    let mut id = [7; 16];
    id[15] ^= 0x80;
    assert!(registry.find(&key(1), &id).is_none());
    assert!(self::registry(QUICK).find(&key(1), &[7; 16]).is_none());
    a.handle.retire(libc::ECANCELED);
    a.retired(libc::ECANCELED);
    assert!(registry.find(&key(1), &[7; 16]).is_none());
    a.gone(&wire, 0);
}

/// Channels attached from other threads take the numbers 1, 3 and 5, at
/// each end, and a cell a channel queues lands in the channel of the same
/// number at the other end, in order, more of them than a turn posts. A
/// detach drops the channel with `end` not called, and the last one
/// retires the link: when it returns, the link is out of the registry and
/// its resources are destroyed.
#[test]
fn channels_attached_from_other_threads_carry_cells() {
    let (wire, mut a, mut b) = pair([QUICK; 2]);
    thread::scope(|scope| {
        for end in [&mut a, &mut b] {
            scope.spawn(|| {
                let numbers: Vec<u32> = (0..3).map(|_| end.open()).collect();
                assert_eq!(numbers, [1, 3, 5]);
            });
        }
    });
    a.send(1, 5);
    b.send(2, 150);
    until("cell", || {
        landed(&b.script[1]).len() == 5 && landed(&a.script[2]).len() == 150
    });
    assert_eq!(landed(&b.script[1]), (0..5).collect::<Vec<_>>());
    assert_eq!(landed(&a.script[2]), (0..150).collect::<Vec<_>>());
    for script in [&a.script[0], &a.script[1], &b.script[0], &b.script[2]] {
        assert_eq!(landed(script), []);
    }
    // Every SEND completes, and its slot goes back.
    until("completion", || {
        a.handle.pool().free() == SLOTS as usize - RECEIVES
            && b.handle.pool().free() == SLOTS as usize - RECEIVES
    });

    for (at, number) in [1, 3].into_iter().enumerate() {
        assert_eq!(a.handle.detach(number), Ok(()));
        assert!(dropped(&a.script[at]));
        assert_eq!(a.handle.retired(), None);
        assert_eq!(a.device().destroyed(), 0);
        assert!(a.registry.find(&key(1), &[7; 16]).is_some());
    }
    assert_eq!(a.handle.detach(5), Ok(()));
    // Nothing to wait for: the detach returned after all of it.
    assert_eq!(a.handle.retired(), Some(libc::ENOTCONN));
    assert!(a.registry.find(&key(1), &[7; 16]).is_none());
    a.destroyed(&wire, 0);
    for script in a.script.iter().chain(&b.script) {
        assert_eq!(ended(script), []);
    }
    a.gone(&wire, 0);
    for number in [5, 1, 3] {
        assert_eq!(b.handle.detach(number), Ok(()));
    }
    b.gone(&wire, 1);
}

/// A hold keeps a link that has no channel. A link nothing was ever
/// attached to is not retired by a hold that is given back: it is as new.
/// A link whose last channel is detached while it is held stays up, in its
/// registry and with its queue pair, and takes the next channel. A hold
/// given back with its channel leaves the link to the hold that is left,
/// and the last one given back retires the link: when that returns, the
/// link is out of the registry and its resources are destroyed. A link that
/// retired is held no more.
#[test]
fn a_hold_keeps_a_link_past_its_last_channel() {
    let (wire, mut a, b) = pair([QUICK; 2]);
    assert_eq!(a.handle.hold(), Ok(()));
    assert_eq!(a.handle.leave(None), Ok(()));
    assert_eq!(a.handle.retired(), None);

    assert_eq!(a.handle.hold(), Ok(()));
    let first = a.open();
    assert_eq!(a.handle.detach(first), Ok(()));
    assert!(dropped(&a.script[0]));
    assert_eq!(a.handle.retired(), None);
    assert!(a.registry.find(&key(1), &[7; 16]).is_some());
    assert_eq!(a.device().destroyed(), 0);

    assert_eq!(a.handle.hold(), Ok(()));
    let second = a.open();
    assert_eq!(second, first + 2);
    assert_eq!(a.handle.leave(Some(second)), Ok(()));
    assert!(dropped(&a.script[1]));
    assert_eq!(a.handle.retired(), None);
    assert_eq!(a.handle.leave(Some(second)), Err(libc::ENOENT));
    // Nothing to wait for: the call returned after all of it.
    assert_eq!(a.handle.retired(), Some(libc::ENOTCONN));
    assert!(a.registry.find(&key(1), &[7; 16]).is_none());
    a.destroyed(&wire, 0);
    assert_eq!(a.handle.hold(), Err(libc::ENOTCONN));
    assert_eq!(a.handle.leave(None), Err(libc::ENOTCONN));
    a.gone(&wire, 0);
    b.handle.retire(libc::ECANCELED);
    b.retired(libc::ECANCELED);
    b.gone(&wire, 1);
}

/// A wake ends the sleep of a link's thread. With nothing to do the thread
/// sleeps, and with a slice of an hour it makes no turn until it is woken;
/// each wake is one turn, and then it sleeps again. A request wakes it
/// too.
#[test]
fn a_wake_ends_the_sleep() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let mut a = End::adopt(registry(ASLEEP), first, 1, 7);
    for _ in 0..3 {
        a.sleeps();
        let turns = a.handle.turns();
        thread::sleep(Duration::from_millis(5));
        assert!(a.handle.asleep());
        assert_eq!(a.handle.turns(), turns);
        a.handle.wake();
        until("turn", || a.handle.turns() > turns);
        a.sleeps();
        assert_eq!(a.handle.turns(), turns + 1);
    }
    // Neither request would return while the thread slept.
    assert_eq!(a.open(), 1);
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
}

/// A ring left from a wake the thread already took does not end a sleep: a
/// wake that met no wait, since the thread found the word moved, leaves its
/// trigger set, and the thread's next sleep, at the word that wake left,
/// lasts its whole slice. A wake that comes during a sleep ends it, with
/// such a ring left or not. The handle has no thread of its own here.
#[test]
fn a_ring_of_a_wake_already_taken_ends_no_sleep() {
    let mut slab = vec![0; SLOT];
    let pool = Pool::new(slab.as_mut_ptr(), SLOT, SLOT, 1).unwrap();
    let link = Link {
        key: key(1),
        id: [7; 16],
        device: None,
        origin: Origin::Made,
    };
    let handle = Handle::new(registry(ASLEEP), link, Arc::new(pool), None).unwrap();
    let mut bells = pace::Bells::default();
    // The thread is about to wait as the wake comes: each sees the other,
    // so the thread does not wait and the wake rings all the same.
    let stale = handle.word.load(Ordering::SeqCst);
    handle.asleep.store(SLEEPING, Ordering::SeqCst);
    handle.wake();
    assert!(!handle.sleep(stale, Duration::from_secs(3600), &mut bells));
    // The sleep after the turn that wake brought: the ring is still set.
    let seen = handle.word.load(Ordering::SeqCst);
    let slice = Duration::from_millis(50);
    let start = Instant::now();
    assert!(handle.sleep(seen, slice, &mut bells));
    assert!(start.elapsed() >= slice);
    assert_eq!(handle.word.load(Ordering::SeqCst), seen);

    // A wake during the sleep ends it, behind another ring left set.
    handle.asleep.store(SLEEPING, Ordering::SeqCst);
    handle.wake();
    let seen = handle.word.load(Ordering::SeqCst);
    thread::scope(|scope| {
        scope.spawn(|| {
            until("the sleep", || handle.rests());
            handle.wake();
        });
        assert!(handle.sleep(seen, Duration::from_secs(3600), &mut bells));
    });
    assert_ne!(handle.word.load(Ordering::SeqCst), seen);
}

/// A wake ends a nap at once, from another thread and with the nap's timer
/// an hour off. A nap whose word moved before it began is not taken, and
/// the next one, which nothing wakes, ends on its timer. The handle has no
/// thread of its own here: the test's thread naps on it as the link's
/// thread would, and the waker wakes it once the nap is under way, past
/// the check of its word.
#[test]
fn a_wake_ends_a_nap() {
    let mut slab = vec![0; SLOT];
    let pool = Pool::new(slab.as_mut_ptr(), SLOT, SLOT, 1).unwrap();
    let link = Link {
        key: key(1),
        id: [7; 16],
        device: None,
        origin: Origin::Made,
    };
    let handle = Handle::new(registry(ASLEEP), link, Arc::new(pool), None).unwrap();
    let nap = |wait: Duration| {
        let start = Instant::now();
        pace::Nap {
            start,
            until: start + wait,
        }
    };
    let hour = Duration::from_secs(3600);
    let seen = handle.word.load(Ordering::SeqCst);
    thread::scope(|scope| {
        scope.spawn(|| {
            let napping = marker(NAPPING, seen);
            until("the nap", || {
                handle.resting.load(Ordering::SeqCst) == napping
            });
            assert!(!handle.asleep() && !handle.rests());
            handle.wake();
        });
        assert_eq!(
            handle.nap(seen, nap(hour), &mut pace::Bells::default()),
            Some(pace::Woke::Rung)
        );
    });
    assert_eq!(handle.asleep.load(Ordering::SeqCst), AWAKE);
    // The word moved: no nap.
    assert_eq!(
        handle.nap(seen, nap(hour), &mut pace::Bells::default()),
        None
    );
    // The wake was taken once: nothing is left to end the next nap.
    let seen = handle.word.load(Ordering::SeqCst);
    let short = Duration::from_millis(1);
    assert_eq!(
        handle.nap(seen, nap(short), &mut pace::Bells::default()),
        Some(pace::Woke::Timer)
    );
}

/// A nap that its timer ended counts how late the timer was, and counts as
/// late when that was more than 100 us. One that a wake ended counts as
/// woken, one that a bell ended as rung, and neither adds lateness.
#[test]
fn a_nap_counts_its_lateness_only_when_its_timer_ended_it() {
    let start = Instant::now();
    let nap = pace::Nap {
        start,
        until: start + Duration::from_micros(100),
    };
    let mut profile = Profile::default();
    profile.napped(nap, pace::Woke::Timer, nap.until + Duration::from_micros(7));
    profile.napped(nap, pace::Woke::Rung, start + Duration::from_micros(30));
    profile.napped(nap, pace::Woke::Bell, start + Duration::from_micros(20));
    assert_eq!(
        (profile.naps, profile.naps_woken, profile.naps_rung),
        (3, 1, 1)
    );
    assert_eq!(profile.nap_ns, 107_000 + 30_000 + 20_000);
    assert_eq!(
        (
            profile.nap_late_ns,
            profile.nap_late_line_max_ns,
            profile.naps_late_100us
        ),
        (7_000, 7_000, 0)
    );
    // Exactly 100 us late is not late; a nanosecond more is.
    profile.napped(
        nap,
        pace::Woke::Timer,
        nap.until + Duration::from_micros(100),
    );
    assert_eq!(profile.naps_late_100us, 0);
    profile.napped(
        nap,
        pace::Woke::Slice,
        nap.until + Duration::from_nanos(100_001),
    );
    assert_eq!(
        (
            profile.nap_late_ns,
            profile.nap_late_line_max_ns,
            profile.naps_late_100us
        ),
        (207_001, 100_001, 1)
    );
}

/// The longest a nap's timer was late is the line's: once the link wrote
/// its line the next line's maximum starts again, and the lateness in all
/// goes on.
#[test]
fn a_link_line_starts_its_lateness_maximum_again() {
    let start = Instant::now();
    let nap = pace::Nap {
        start,
        until: start + Duration::from_micros(100),
    };
    let late = |micros| nap.until + Duration::from_micros(micros);
    let mut profile = Profile::default();
    profile.napped(nap, pace::Woke::Timer, late(7));
    profile.napped(nap, pace::Woke::Timer, late(3));
    assert!(
        profile
            .line("rdma_en1")
            .contains(" nap_late_line_max_ns=7000 ")
    );
    profile.written();
    assert_eq!(
        (profile.nap_late_line_max_ns, profile.nap_late_ns),
        (0, 10_000)
    );
    assert!(
        profile
            .line("rdma_en1")
            .contains(" nap_late_line_max_ns=0 ")
    );
    profile.napped(nap, pace::Woke::Timer, late(2));
    assert!(
        profile
            .line("rdma_en1")
            .contains(" nap_late_line_max_ns=2000 ")
    );
    assert_eq!(profile.nap_late_ns, 12_000);
}

/// A datagram on a channel's bell ends the link's nap and its sleep. The
/// nap is the test's own, on a handle with no thread, with its timer an
/// hour off: it ends once the bell rings, and names the bell. The sleep is
/// the link's thread's, with a slice of an hour: it ends at the bell's
/// datagram, which the channel then reads, and the thread was armed under
/// a new number before each wait and disarmed after it. A channel whose
/// peer handed it something keeps the thread from sleeping.
#[test]
fn a_ring_on_a_channels_bell_ends_the_links_nap_and_sleep() {
    use std::os::{fd::AsFd, unix::net::UnixDatagram};
    let mut slab = vec![0; SLOT];
    let pool = Pool::new(slab.as_mut_ptr(), SLOT, SLOT, 1).unwrap();
    let link = Link {
        key: key(1),
        id: [7; 16],
        device: None,
        origin: Origin::Made,
    };
    let handle = Handle::new(registry(ASLEEP), link, Arc::new(pool), None).unwrap();
    let (bell, extension) = UnixDatagram::pair().unwrap();
    handle.watch(bell.as_fd(), 9).unwrap();
    let start = Instant::now();
    let nap = pace::Nap {
        start,
        until: start + Duration::from_secs(3600),
    };
    let seen = handle.word.load(Ordering::SeqCst);
    let mut bells = pace::Bells::default();
    thread::scope(|scope| {
        scope.spawn(|| {
            let napping = marker(NAPPING, seen);
            until("the nap", || {
                handle.resting.load(Ordering::SeqCst) == napping
            });
            extension.send(&[0]).unwrap();
        });
        assert_eq!(handle.nap(seen, nap, &mut bells), Some(pace::Woke::Bell));
    });
    assert_eq!(bells.numbers(), [9]);

    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    let (bell, extension) = UnixDatagram::pair().unwrap();
    bell.set_nonblocking(true).unwrap();
    let (channel, script) = channel();
    let number = a.handle.attach(channel).unwrap();
    a.handle.watch(bell.as_fd(), number).unwrap();
    script.lock().unwrap().bell = Some(bell);
    for round in 1..=3 {
        until("the link at rest", || a.handle.rests());
        let (armed, waits) = {
            let script = script.lock().unwrap();
            (script.armed, script.waits.len())
        };
        assert_ne!(armed, 0);
        let turns = a.handle.turns();
        let rang = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
        extension.send(&[0]).unwrap();
        until("the bell's turn", || a.handle.turns() > turns);
        until("the bell read", || script.lock().unwrap().rung == round);
        // The wake the channel was told of: after the ring, and before
        // the read it was told with.
        let read = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
        let woke = script.lock().unwrap().woke;
        assert!(
            woke != 0 && (rang..=read).contains(&woke),
            "{rang} {woke} {read}"
        );
        until("the next sleep", || {
            script.lock().unwrap().waits.len() > waits
        });
        let script = script.lock().unwrap();
        let next = *script.waits.last().unwrap();
        assert!(next != armed && next != 0, "{:?}", script.waits);
    }
    // A channel whose peer handed it something: the thread does not wait.
    script.lock().unwrap().handed = true;
    a.handle.wake();
    a.polls();
    script.lock().unwrap().handed = false;
    a.sleeps();
    assert_eq!(a.handle.detach(number), Ok(()));
    a.gone(&wire, 0);
}

/// A link's thread counts its turns, the wakes it saw and its sleeps, as
/// its profile says before each sleep: each wake ends one sleep, which is
/// counted with its time, and is one turn, and the first sleep is counted
/// only once it ends.
#[test]
fn a_link_counts_its_turns_and_sleeps() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    a.sleeps();
    let mut before = a.handle.profile();
    assert_eq!(
        (before.turns, before.sleeps, before.wakes),
        (a.handle.turns(), 0, 0)
    );
    for round in 1..=3 {
        let turns = a.handle.turns();
        // The sleep under way lasts at least as long as this thread waits
        // before its wake, which the count of its time must show.
        thread::sleep(Duration::from_millis(2));
        a.handle.wake();
        until("turn", || a.handle.turns() > turns);
        a.sleeps();
        let after = a.handle.profile();
        assert_eq!(after.turns, before.turns + 1);
        assert_eq!(after.turns, a.handle.turns());
        assert_eq!((after.sleeps, after.wakes), (round, round));
        assert!(after.sleep_ns >= before.sleep_ns + 2_000_000);
        // Nothing landed, nothing was sent, and nothing napped.
        assert_eq!((after.landed, after.completed, after.naps), (0, 0, 0));
        before = after;
    }
    a.handle.retire(libc::ECANCELED);
    a.retired(libc::ECANCELED);
    a.gone(&wire, 0);
}

/// A held turn counts once in all, once under each cause its hold has, and
/// once with nothing in flight when it had none.
#[test]
fn a_held_turn_counts_each_cause_once() {
    let mut profile = Profile::default();
    profile.held(Hold::LISTEN | Hold::EXPECTS, true);
    profile.held(Hold::LISTEN, false);
    assert_eq!(
        Profile {
            polls_held: 2,
            held_listen: 2,
            held_expects: 1,
            held_empty: 1,
            ..Profile::default()
        },
        profile
    );
}

/// The link's line names every count, each once, in its format's order,
/// after the RDMA device's name, and so does the line of the client
/// channels; each value is the count's cumulative value.
#[test]
fn a_link_profile_line_names_every_counter() {
    let profile = Profile {
        turns: 1,
        landed: 2,
        completed: 3,
        wakes: 4,
        naps: 5,
        nap_ns: 6,
        nap_late_ns: 7,
        nap_late_line_max_ns: 8,
        naps_late_100us: 9,
        naps_woken: 10,
        naps_rung: 11,
        naps_capped: 12,
        nap_capped_ns: 13,
        polls_held: 14,
        held_listen: 15,
        held_tail: 16,
        held_expects: 17,
        held_starved: 18,
        held_answer: 19,
        held_client: 20,
        held_empty: 21,
        sleeps: 22,
        sleep_ns: 23,
        backlog_cells: 24,
        backlog_max: 25,
        backlog_capped: 26,
        turn_active_ns: 27,
        crc_ns: 28,
    };
    assert_eq!(
        profile.line("rdma_en3"),
        "link_profile cumulative=1 device=rdma_en3 turns=1 landed=2 completed=3 \
         wakes=4 naps=5 nap_ns=6 nap_late_ns=7 nap_late_line_max_ns=8 \
         naps_late_100us=9 naps_woken=10 naps_rung=11 naps_capped=12 \
         nap_capped_ns=13 polls_held=14 held_listen=15 held_tail=16 \
         held_expects=17 held_starved=18 held_answer=19 held_client=20 \
         held_empty=21 sleeps=22 sleep_ns=23 backlog_cells=24 backlog_max=25 \
         backlog_capped=26 turn_active_ns=27 crc_ns=28"
    );
    let clients = cells::agent_client::Profile {
        opens_rung: 1,
        open_pickup_rung_ns: 2,
        open_wake_to_pop_ns: 3,
        opens_other: 4,
        open_pickup_other_ns: 5,
        open_pickup_line_max_ns: 6,
        passes: 7,
        turnaround_ns: 8,
    };
    assert_eq!(
        clients.line(),
        "link_client_profile cumulative=1 opens_rung=1 open_pickup_rung_ns=2 \
         open_wake_to_pop_ns=3 opens_other=4 open_pickup_other_ns=5 \
         open_pickup_line_max_ns=6 passes=7 turnaround_ns=8"
    );
}

/// A link's thread polls for the keep-warm time, on its own clock, after
/// its adoption, a wake, a request, a cell that lands and a SEND that
/// completes, and sleeps once that time has passed.
#[test]
fn a_link_polls_for_the_keep_warm_time() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let warm = Timing {
        warm: 1.,
        clock,
        ..ASLEEP
    };
    let (wire, a, mut b) = pair([warm, QUICK]);
    // The link polls until a second after the clock read `since`, in
    // milliseconds, and then sleeps.
    let warm = |since: u64| {
        a.polls();
        CLOCK.store(since + 999, Ordering::SeqCst);
        a.polls();
        CLOCK.store(since + 1001, Ordering::SeqCst);
        a.sleeps();
        since + 1001
    };
    let now = warm(0);
    a.handle.wake();
    let now = warm(now);
    let (channel, script) = channel();
    assert_eq!(a.handle.attach(channel), Ok(1));
    let now = warm(now);
    assert_eq!(b.open(), 1);
    // A cell, while the link polls for another reason.
    a.handle.wake();
    a.polls();
    CLOCK.store(now + 900, Ordering::SeqCst);
    b.send(0, 1);
    until("cell", || landed(&script).len() == 1);
    let now = warm(now + 900);
    // A SEND that completes, the same way: the channel has a cell to queue
    // and the link, which polls, is not told.
    a.handle.wake();
    a.polls();
    CLOCK.store(now + 900, Ordering::SeqCst);
    script.lock().unwrap().send = 1;
    until("cell", || landed(&b.script[0]).len() == 1);
    until("completion", || {
        a.handle.pool().free() == SLOTS as usize - RECEIVES
    });
    warm(now + 900);
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
    assert_eq!(b.handle.detach(1), Ok(()));
    b.gone(&wire, 1);
}

/// A lane's error retires the link: every open channel ends as lost, with
/// the error, the link leaves the registry at once, and a later attach
/// fails with the error. The link keeps its queue pair and slab until the
/// channels that were attached are detached; the last detach, which fails
/// with the error too, returns once they are destroyed.
#[test]
fn a_lane_error_ends_every_channel_as_lost() {
    let (wire, mut a, mut b) = pair([QUICK; 2]);
    assert_eq!((a.open(), a.open(), a.open()), (1, 3, 5));
    assert_eq!((b.open(), b.open()), (1, 3));
    // Channel 5 was never open at end 1.
    a.send(2, 1);
    b.retired(libc::EPROTO);
    for script in &b.script {
        assert_eq!(ended(script), [(libc::EPROTO, true)]);
    }
    assert!(b.registry.find(&key(1), &[7; 16]).is_none());
    let (channel, script) = channel();
    assert_eq!(b.handle.attach(channel), Err(libc::EPROTO));
    assert!(dropped(&script) && ended(&script).is_empty());
    // The queue pair's resources wait for the channels' owners: after
    // one of two detaches, and a request more, they are still there.
    assert_eq!(b.handle.detach(1), Err(libc::EPROTO));
    assert_eq!(b.handle.detach(5), Err(libc::ENOENT));
    assert_eq!(b.device().destroyed(), 0);
    // The cell took one receive, and a link that retired posts no more.
    assert_eq!(wire.posted(1).1, RECEIVES - 1);
    assert_eq!(b.handle.detach(3), Err(libc::EPROTO));
    b.destroyed(&wire, 1);
    b.gone(&wire, 1);
    // The other end's link is up, and its SEND completed when it landed.
    assert_eq!(a.handle.retired(), None);
    for number in [1, 3, 5] {
        assert_eq!(a.handle.detach(number), Ok(()));
    }
    a.gone(&wire, 0);
}

/// A link that retired is out of the registry at once: a new link for its
/// peer and route is adopted while the old one still waits for its
/// channels, and each goes its own way.
#[test]
fn a_retired_link_makes_room_for_the_next() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let (other, [third, _fourth]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let fence = fence();
    let mut old = End::adopt_with(registry, first, 1, 7, Arc::clone(&fence), None);
    assert_eq!(old.open(), 1);
    fence.set();
    old.retired(libc::ENOTCONN);
    assert_eq!(ended(&old.script[0]), [(libc::ENOTCONN, true)]);
    let mut new = End::adopt(registry, third, 1, 8);
    assert!(registry.find(&key(1), &[7; 16]).is_none());
    assert!(Arc::ptr_eq(
        &registry.find(&key(1), &[8; 16]).unwrap(),
        &new.handle
    ));
    assert_eq!(new.open(), 1);
    assert_eq!(old.device().destroyed(), 0);
    assert_eq!(old.handle.detach(1), Err(libc::ENOTCONN));
    old.gone(&wire, 0);
    assert_eq!(new.handle.retired(), None);
    assert_eq!(new.handle.detach(1), Ok(()));
    new.gone(&other, 0);
}

/// A second link under a key whose link is up is refused with EEXIST,
/// whatever its ID, and its queue pair is destroyed before the adoption
/// returns. Two calls can come to it. This process's own attempt, when a
/// link hello of the peer made the key's link while its own was in flight
/// and it adopts all the same. And the connection of an earlier link hello
/// of the peer, when a later one took its place and made the key's link
/// first. Another peer's link under the same ID is adopted beside the
/// key's: `find` tells each from the other. Once the key's link retired,
/// its key and ID are free.
#[test]
fn a_second_link_for_a_live_key_is_refused() {
    let (wire, [first, second]) = Wire::pair(LKEY, ENTRIES);
    let (other, [mut third, mut fourth]) = Wire::pair(LKEY, ENTRIES);
    let (beside, [mut fifth, _sixth]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let found = |key: Key, id: u8| registry.find(&key, &[id; 16]).unwrap();
    let setup_of = |device: &mut Device| setup(device, SLOTS as usize);
    // far(1) is the higher GID's end, which takes a hello of the peer that
    // crosses its own.
    let mut a = None;
    let gave_way = registry.ensure(far(1), &FREE, |attempt| {
        let mut up = End::adopt_as(registry, first, far(1), 7, Origin::Answered);
        assert!(attempt.yielded());
        assert_eq!(up.open(), 2);
        // The attempt adopts all the same: under the link's ID, and under
        // another.
        for (device, id) in [(&mut third, 7), (&mut fourth, 8)] {
            let refused = attempt.adopt(DEVICE, [id; 16], setup_of(device), fence(), None);
            assert_eq!(refused.err(), Some(libc::EEXIST));
            assert_eq!(device.destroyed(), ALL);
        }
        assert_eq!((other.posted(0), other.posted(1)), ((0, 0), (0, 0)));
        assert!(Arc::ptr_eq(&found(far(1), 7), &up.handle));
        assert_eq!(up.handle.retired(), None);
        a = Some(up);
        Ok(None)
    });
    let a = a.unwrap();
    assert!(Arc::ptr_eq(&gave_way.unwrap(), &a.handle));
    assert!(registry.find(&far(1), &[8; 16]).is_none());
    // Another peer on the same route, under the same ID.
    let mut b = End::adopt_as(registry, second, far(2), 7, Origin::Made);
    assert_eq!(b.open(), 2);
    assert!(Arc::ptr_eq(&found(far(2), 7), &b.handle));
    assert!(Arc::ptr_eq(&found(far(1), 7), &a.handle));
    // The key's last channel goes, and its key and ID are free again: two
    // hellos of the peer are answered at once, the later one makes the
    // key's link under the same ID, and the earlier one's adoption is the
    // second.
    assert_eq!(a.handle.detach(2), Ok(()));
    a.gone(&wire, 0);
    let earlier = registry.answer(far(1)).unwrap();
    let later = registry.answer(far(1)).unwrap();
    let again = later.adopt([7; 16], setup_of(&mut fifth), fence(), None);
    let again = again.unwrap();
    let (spare, [mut seventh, _eighth]) = Wire::pair(LKEY, ENTRIES);
    let refused = earlier.adopt([9; 16], setup_of(&mut seventh), fence(), None);
    assert_eq!(refused.err(), Some(libc::EEXIST));
    assert_eq!(seventh.destroyed(), ALL);
    assert_eq!(spare.posted(0), (0, 0));
    drop((earlier, later));
    assert!(Arc::ptr_eq(&found(far(1), 7), &again));
    assert_eq!(again.retired(), None);
    again.retire(libc::ECANCELED);
    again.join();
    assert_eq!(fifth.destroyed(), ALL);
    assert_eq!(beside.posted(0), (0, 0));
    assert_eq!(b.handle.detach(2), Ok(()));
    b.gone(&wire, 1);
    assert!(registry.empty());
}

/// A channel whose own landing fails ends alone, not as lost: the link
/// and its other channels go on. Its owner still detaches it, and only the
/// last detach of all retires the link.
#[test]
fn a_channel_that_ends_alone_leaves_the_link_up() {
    let (wire, mut a, mut b) = pair([QUICK; 2]);
    assert_eq!((a.open(), a.open()), (1, 3));
    assert_eq!((b.open(), b.open()), (1, 3));
    b.script[0].lock().unwrap().refuses = Some(libc::EBADMSG);
    a.send(0, 1);
    until("end", || !ended(&b.script[0]).is_empty());
    assert_eq!(ended(&b.script[0]), [(libc::EBADMSG, false)]);
    a.send(1, 3);
    until("cell", || landed(&b.script[1]).len() == 3);
    assert_eq!((b.handle.retired(), ended(&b.script[1])), (None, vec![]));
    // The number stays the channel's until its owner lets go.
    assert_eq!(b.handle.detach(1), Ok(()));
    assert_eq!(b.handle.detach(1), Err(libc::ENOENT));
    assert_eq!(b.open(), 5);
    assert_eq!(b.handle.retired(), None);
    assert_eq!(b.handle.detach(3), Ok(()));
    assert_eq!(b.handle.retired(), None);
    assert_eq!(b.handle.detach(5), Ok(()));
    assert_eq!(b.handle.retired(), Some(libc::ENOTCONN));
    b.gone(&wire, 1);
    for number in [3, 1] {
        assert_eq!(a.handle.detach(number), Ok(()));
    }
    a.gone(&wire, 0);
}

/// A link carries CHANNELS channels at once. One refused takes no number,
/// and a number is drawn once: the channel after 32 is 65.
#[test]
fn a_refused_channel_takes_no_number() {
    use crate::cells::lane::CHANNELS;
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let mut a = End::adopt(registry(QUICK), first, 1, 7);
    for at in 0..CHANNELS as u32 {
        assert_eq!(a.open(), 1 + 2 * at);
    }
    let (channel, script) = channel();
    assert_eq!(a.handle.attach(channel), Err(libc::EMFILE));
    assert!(dropped(&script) && ended(&script).is_empty());
    assert_eq!(a.handle.detach(2), Err(libc::ENOENT));
    assert_eq!(a.handle.detach(9), Ok(()));
    assert_eq!(a.open(), 65);
    for number in (1..=65).step_by(2).filter(|&number| number != 9) {
        assert_eq!(a.handle.detach(number), Ok(()));
    }
    a.gone(&wire, 0);
}

/// A channel that expects a cell and for which none lands for the stall
/// time is closed alone, with ETIMEDOUT, on its link's own clock: of two
/// channels of one link that both expect cells, the one cells keep landing
/// for goes on, and so does the link, which carries its cells both ways
/// afterwards. Time passes freely while a channel expects nothing, and
/// each cell that lands for it starts its time again. The channel the link
/// closed stays held until its owner detaches it, and the last detach
/// retires the link.
#[test]
fn a_channel_that_hears_nothing_it_is_owed_closes_and_its_link_goes_on() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let (wire, mut a, mut b) = pair([scripted, QUICK]);
    assert_eq!((a.open(), a.open()), (1, 3));
    assert_eq!((b.open(), b.open()), (1, 3));
    // Each check reads the clock: the link checks after the clock moved.
    // A channel that expects a cell keeps the link polling, and its checks
    // are CHECK_POLLS turns apart.
    let at = |milliseconds: u64| {
        CLOCK.store(milliseconds, Ordering::SeqCst);
        a.checked();
    };
    let expects = |at: usize, busy: bool| {
        a.script[at].lock().unwrap().busy = busy;
        a.checked();
    };
    // A cell lands for the first channel.
    let mut heard = 0;
    let mut hears = || {
        heard += 1;
        b.send(0, 1);
        until("cell", || landed(&a.script[0]).len() == heard);
        a.checked();
    };
    // Nothing is owed: an hour passes.
    at(3_600_000);
    assert_eq!(a.handle.retired(), None);
    expects(0, true);
    expects(1, true);
    // Cells keep landing for the first channel, and none for the second.
    for milliseconds in [3_604_000, 3_608_000, 3_609_900] {
        at(milliseconds);
        hears();
    }
    assert_eq!((ended(&a.script[0]), ended(&a.script[1])), (vec![], vec![]));
    at(3_610_001);
    until("the silent channel's end", || {
        !ended(&a.script[1]).is_empty()
    });
    assert_eq!(ended(&a.script[1]), [(libc::ETIMEDOUT, false)]);
    // The link and the other channel go on, well past the stall time,
    // with a cell every few seconds.
    for milliseconds in [3_615_000, 3_622_000, 3_630_000] {
        at(milliseconds);
        hears();
    }
    assert_eq!((a.handle.retired(), ended(&a.script[0])), (None, vec![]));
    a.send(0, 2);
    until("cells", || landed(&b.script[0]).len() == 2);
    // A cell for the channel that closed is dropped.
    b.send(1, 1);
    hears();
    assert!(landed(&a.script[1]).is_empty());
    // A channel that is no longer owed anything stops its time, and one
    // that is owed again starts it from then.
    expects(0, false);
    at(3_700_000);
    expects(0, true);
    at(3_709_999);
    assert_eq!(ended(&a.script[0]), []);
    at(3_710_001);
    until("the other channel's end", || {
        !ended(&a.script[0]).is_empty()
    });
    assert_eq!(ended(&a.script[0]), [(libc::ETIMEDOUT, false)]);
    // No channel is open, and the link is up: its channels are held.
    at(3_800_000);
    assert_eq!(a.handle.retired(), None);
    assert_eq!(a.handle.detach(3), Ok(()));
    assert_eq!(a.handle.retired(), None);
    assert_eq!(a.handle.detach(1), Ok(()));
    assert_eq!(a.handle.retired(), Some(libc::ENOTCONN));
    a.gone(&wire, 0);
    assert_eq!((b.handle.detach(1), b.handle.detach(3)), (Ok(()), Ok(())));
    b.gone(&wire, 1);
}

/// A link whose SENDs do not complete is owed them: it keeps polling, and
/// retires with ETIMEDOUT after the stall time, with no channel busy. Its
/// peer takes no cell, which is the link's matter and every channel's: the
/// channels end as lost. A channel of the link that expects a cell of its
/// own meanwhile ends first, alone, and changes nothing of that.
#[test]
fn a_link_whose_sends_do_not_complete_retires() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let mut a = End::adopt(registry(scripted), first, 1, 7);
    assert_eq!((a.open(), a.open()), (1, 3));
    // The second channel expects a cell from 4 s on: from here the link
    // polls, and checks once per CHECK_POLLS turns.
    CLOCK.store(4_000, Ordering::SeqCst);
    a.checked();
    a.script[1].lock().unwrap().busy = true;
    a.checked();
    // The peer posted no receive, so the wire keeps the SEND, from 6 s on.
    CLOCK.store(6_000, Ordering::SeqCst);
    a.checked();
    a.send(0, 1);
    until("SEND", || wire.posted(0).0 == 1);
    a.polls();
    // The channel that heard nothing for 10 s ends alone.
    CLOCK.store(14_001, Ordering::SeqCst);
    until("the silent channel's end", || {
        !ended(&a.script[1]).is_empty()
    });
    assert_eq!(ended(&a.script[1]), [(libc::ETIMEDOUT, false)]);
    CLOCK.store(15_999, Ordering::SeqCst);
    a.polls();
    assert_eq!((a.handle.retired(), ended(&a.script[0])), (None, vec![]));
    // The SEND did not complete for 10 s.
    CLOCK.store(16_001, Ordering::SeqCst);
    a.retired(libc::ETIMEDOUT);
    assert_eq!(ended(&a.script[0]), [(libc::ETIMEDOUT, true)]);
    assert_eq!(ended(&a.script[1]), [(libc::ETIMEDOUT, false)]);
    for number in [1, 3] {
        assert_eq!(a.handle.detach(number), Err(libc::ETIMEDOUT));
    }
    a.gone(&wire, 0);
}

/// What a scripted client's channel is told to send, and what landed for
/// it.
#[derive(Default)]
struct Asks {
    /// The REQUEST and ACK cells still to queue: each one's kind, request,
    /// sequence and payload.
    send: VecDeque<(u32, u64, u64, Vec<u8>)>,
    /// The kind, request and sequence of each cell that landed.
    landed: Vec<(u32, u64, u64)>,
}
/// A client's channel of a session: it sends what it is told to, takes
/// every cell, and answers none by itself.
struct Asking(Arc<Mutex<Asks>>);
impl Channel for Asking {
    fn land(&mut self, _: &Pool, cell: Landed) -> Result<(), c_int> {
        let header = cell.header;
        let landed = (header.kind, header.request, header.sequence);
        self.0.lock().unwrap().landed.push(landed);
        Ok(())
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let mut asks = self.0.lock().unwrap();
        while let Some((kind, id, sequence, payload)) = asks.send.front() {
            let Some(slot) = out.take() else {
                break;
            };
            // SAFETY: a slot the channel holds, at least a cell long.
            unsafe {
                ptr::copy_nonoverlapping(payload.as_ptr(), pool.at(slot).add(HEADER), payload.len())
            };
            pool.mark(slot, pool.dirty(slot).max(HEADER + payload.len()));
            let header = cell::Header {
                kind: *kind,
                sequence: *sequence,
                ..cell::Header::data(out.channel(), *id, 0, 0, payload, false, crc::checksum)
            };
            out.control(slot, header);
            asks.send.pop_front();
        }
    }
    fn end(&mut self, _: c_int, _: bool) {}
    fn busy(&self) -> bool {
        false
    }
}

/// A session that is slow to serve ends nothing: a read whose session has
/// queued nothing of it, for far longer than the stall time, expects
/// nothing from its client, and a second session's channel on the link
/// serves a read meanwhile and after. Once the session queued the read's
/// whole pass and the client has its cells, the client's ACK is owed: a
/// client that stays silent for the stall time ends that session's
/// channel, with ETIMEDOUT, and no other. The link is up, and the second
/// session serves another read on it.
#[test]
fn a_slow_session_ends_nothing_and_a_silent_client_ends_its_own_session() {
    const REQUEST_CELL: u32 = protocol::TLShareCellKindRequest;
    const DATA_CELL: u32 = protocol::TLShareCellKindData;
    const ACK_CELL: u32 = protocol::TLShareCellKindAck;
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let (wire, a, b) = pair([scripted, QUICK]);
    // Two sessions' channels on the server's link, and their clients' on
    // the peer's: each end draws 1 and 3.
    let sessions: Vec<_> = (0..2)
        .map(|_| {
            let (seat, end) = server::channel(Arc::clone(a.handle.pool()));
            let number = a.handle.attach(Box::new(end)).unwrap();
            let asks = Arc::new(Mutex::new(Asks::default()));
            let client = Box::new(Asking(Arc::clone(&asks)));
            assert_eq!(b.handle.attach(client), Ok(number));
            let wake = server::Runner::Thread(Box::new(|| a.handle.wake()));
            // SAFETY: the static table; no callback reads the native
            // pointer.
            let made = unsafe {
                server::Lane::new(seat, &session::REAL, ptr::null_mut(), 10., number, wake)
            };
            (made.unwrap(), asks)
        })
        .collect();
    let [(mut slow, slow_client), (mut quick, quick_client)] = sessions.try_into().ok().unwrap();
    assert_eq!((slow.channel(), quick.channel()), (1, 3));
    // The client queues a cell, and its link is woken for it.
    let asks = |client: &Arc<Mutex<Asks>>, kind: u32, id: u64, sequence: u64, payload: &[u8]| {
        let cell = (kind, id, sequence, payload.to_vec());
        client.lock().unwrap().send.push_back(cell);
        b.handle.wake();
    };
    let opens = |client: &Arc<Mutex<Asks>>, id: u64, cells: u64| {
        let mut record = [0; size_of::<protocol::TLShareCellRequest>()];
        cell::encode_request(&session::read(cells), &mut record);
        asks(client, REQUEST_CELL, id, 0, &record);
    };
    let took = |client: &Arc<Mutex<Asks>>| client.lock().unwrap().landed.clone();
    // The session sends the `cells` cells of read `id`.
    let serves = |lane: &mut server::Lane<'_>, id: u64, cells: u64| {
        let mut slots = vec![0; cells as usize];
        assert_eq!(lane.slots(&mut slots), Ok(()));
        for (sequence, &slot) in slots.iter().enumerate() {
            session::queues(lane, slot, id, sequence as u64);
        }
    };
    // Each check reads the clock: the link checks after the clock moved,
    // unless it retired.
    let at = |milliseconds: u64| {
        CLOCK.store(milliseconds, Ordering::SeqCst);
        a.checked();
    };

    // The slow session's client opens a read, and the session takes it
    // and queues nothing: it prepares.
    opens(&slow_client, 7, 2);
    assert!(matches!(
        session::takes(&mut slow),
        Ok(Event::Request { id: 7, .. })
    ));
    at(3_600_000);
    assert_eq!(a.handle.retired(), None);
    // The other session serves a whole read meanwhile.
    opens(&quick_client, 9, 1);
    assert!(matches!(
        session::takes(&mut quick),
        Ok(Event::Request { id: 9, .. })
    ));
    serves(&mut quick, 9, 1);
    until("the read's cell", || {
        took(&quick_client) == [(DATA_CELL, 9, 0)]
    });
    asks(&quick_client, ACK_CELL, 9, 1, &[]);
    let closing = Event::Ack {
        id: 9,
        next: 1,
        status: 0,
    };
    assert_eq!(session::takes(&mut quick), Ok(closing));
    at(7_200_000);
    assert_eq!(a.handle.retired(), None);

    // The slow session queues its read's whole pass, and the client takes
    // the cells and sends no ACK.
    serves(&mut slow, 7, 2);
    until("the pass", || {
        took(&slow_client) == [(DATA_CELL, 7, 0), (DATA_CELL, 7, 1)]
    });
    assert_eq!(slow.settle(slow.clock() + slow.timeout()), Ok(()));
    at(7_209_900);
    assert_eq!((slow.live(), a.handle.retired()), (Ok(()), None));
    CLOCK.store(7_210_001, Ordering::SeqCst);
    until("the silent client's session to end", || {
        slow.live().is_err()
    });
    // The session ends as one whose lane ended, and alone.
    assert_eq!(slow.live(), Err(libc::ETIMEDOUT));
    assert_eq!(session::takes(&mut slow), Err(libc::ETIMEDOUT));
    assert_eq!((quick.live(), a.handle.retired()), (Ok(()), None));
    // The other session serves a read on the link, past the stall time
    // again.
    opens(&quick_client, 10, 1);
    assert!(matches!(
        session::takes(&mut quick),
        Ok(Event::Request { id: 10, .. })
    ));
    at(7_300_000);
    serves(&mut quick, 10, 1);
    until("the read's cell", || {
        took(&quick_client).last() == Some(&(DATA_CELL, 10, 0))
    });
    asks(&quick_client, ACK_CELL, 10, 1, &[]);
    let closing = Event::Ack {
        id: 10,
        next: 1,
        status: 0,
    };
    assert_eq!(session::takes(&mut quick), Ok(closing));
    assert_eq!(quick.settle(quick.clock() + quick.timeout()), Ok(()));
    assert_eq!((quick.live(), a.handle.retired()), (Ok(()), None));
    drop((slow, quick));
    assert_eq!(a.handle.detach(1), Ok(()));
    assert_eq!(a.handle.retired(), None);
    assert_eq!(a.handle.detach(3), Ok(()));
    a.gone(&wire, 0);
    assert_eq!((b.handle.detach(1), b.handle.detach(3)), (Ok(()), Ok(())));
    b.gone(&wire, 1);
}

/// A link nothing is attached to within the stall time retires, and its
/// resources go at once: nothing holds them.
#[test]
fn a_link_with_no_channel_retires() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(scripted), first, 1, 7);
    CLOCK.store(9_999, Ordering::SeqCst);
    a.turns(3);
    assert_eq!(a.handle.retired(), None);
    CLOCK.store(10_001, Ordering::SeqCst);
    a.retired(libc::ETIMEDOUT);
    a.gone(&wire, 0);
}

/// The link watch fences a link whose cable lost its peer, and the link
/// retires at its next check: its channels end as lost with ENOTCONN. The
/// watch ends with the link's resources.
#[test]
fn the_link_watch_retires_the_link() {
    const NAME: &[u8] = b"rdma_links_test0";
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let fence = fence();
    let watch = Some(link_watch::watch(NAME, &fence));
    let mut a = End::adopt_with(registry(QUICK), first, 1, 7, Arc::clone(&fence), watch);
    assert_eq!(a.open(), 1);
    assert_eq!(link_watch::lost(NAME), 1);
    assert!(fence.lost());
    a.retired(libc::ENOTCONN);
    assert_eq!(ended(&a.script[0]), [(libc::ENOTCONN, true)]);
    // Still watched while the channel holds the link.
    assert_eq!(link_watch::lost(NAME), 1);
    assert_eq!(a.handle.detach(1), Err(libc::ENOTCONN));
    assert_eq!(link_watch::lost(NAME), 0);
    a.gone(&wire, 0);
}

/// A queue pair whose state reads ERR retires its link at the first check,
/// and fences it.
#[test]
fn a_queue_pair_in_the_error_state_retires_the_link() {
    let (wire, [mut first, _second]) = Wire::pair(LKEY, ENTRIES);
    // Before the link's thread exists: only that thread reads the state.
    first.qp.state = ibv::IBV_QPS_ERR;
    let fence = fence();
    let a = End::adopt_with(registry(QUICK), first, 1, 7, Arc::clone(&fence), None);
    a.retired(libc::ENOTCONN);
    assert!(fence.is_set() && !fence.lost());
    a.gone(&wire, 0);
}

/// A queue pair the link cannot run is refused with EINVAL, and what was
/// handed over is destroyed: a slab with no slot beyond the receives, and
/// a setup with no owner. A refused post of the first receives is the
/// link's error, and the queue pair is destroyed before its adoption
/// returns. The call that made the link returns the error, and leaves
/// nothing under way for its key.
#[test]
fn a_queue_pair_that_cannot_start_is_refused() {
    let registry = registry(QUICK);
    let (wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let slabless = setup(&mut first, RECEIVES);
    let refused = registry.made(key(1), DEVICE, [7; 16], slabless, fence(), None);
    assert_eq!(refused.err(), Some(libc::EINVAL));
    assert_eq!(first.destroyed(), ALL);
    let ownerless = endpoint::Setup::default();
    let refused = registry.answered(key(1), [7; 16], ownerless, fence(), None);
    assert_eq!(refused.err(), Some(libc::EINVAL));
    // A fenced queue pair refuses the first post.
    let fenced = fence();
    fenced.set();
    let setup = setup(&mut second, SLOTS as usize);
    let refused = registry.made(key(1), DEVICE, [7; 16], setup, fenced, None);
    assert_eq!(refused.err(), Some(libc::ENOTCONN));
    assert_eq!(second.destroyed(), ALL);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
    assert!(registry.find(&key(1), &[7; 16]).is_none());
    assert!(registry.empty());
}

/// A held SEND is released and lands: the wire's hold does not stop the
/// link's receives, and a link with SENDs in flight does not sleep.
#[test]
fn a_link_with_sends_in_flight_keeps_polling() {
    let (wire, mut a, mut b) = pair([ASLEEP, QUICK]);
    assert_eq!((a.open(), b.open()), (1, 1));
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    a.send(0, 2);
    until("SEND", || wire.posted(0).0 == 2);
    // The other direction still lands, with no wake: the link polls.
    b.send(0, 3);
    until("cell", || landed(&a.script[0]).len() == 3);
    a.polls();
    wire.release();
    until("cell", || landed(&b.script[0]).len() == 2);
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
    assert_eq!(b.handle.detach(1), Ok(()));
    b.gone(&wire, 1);
}

/// A turn held while the link's own SENDs are on the wire is not one with
/// nothing in flight: the thread polls, but it owes the wire those SENDs.
#[test]
fn a_held_turn_with_sends_in_flight_is_not_empty() {
    let (wire, mut a, mut b) = pair([ASLEEP, QUICK]);
    assert_eq!((a.open(), b.open()), (1, 1));
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    a.send(0, 2);
    until("SEND", || wire.posted(0).0 == 2);
    a.script[0].lock().unwrap().polls = Hold::EXPECTS;
    a.polls();
    let held = a.handle.profile();
    a.polls();
    let after = a.handle.profile();
    let polled = after.polls_held - held.polls_held;
    assert!(polled >= 2 * u64::from(CHECK_POLLS));
    assert_eq!(after.held_expects - held.held_expects, polled);
    assert_eq!(after.held_empty, held.held_empty);
    wire.release();
    until("cell", || landed(&b.script[0]).len() == 2);
    a.script[0].lock().unwrap().polls = Hold::NONE;
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
    assert_eq!(b.handle.detach(1), Ok(()));
    b.gone(&wire, 1);
}

/// A channel that needs the link's thread holds it polling: with no
/// keep-warm time and nothing in flight it neither naps nor sleeps, and
/// each such turn is counted as one the channel held, under each of the
/// channel's causes and as one with nothing in flight. Once the channel
/// needs nothing, the thread sleeps.
#[test]
fn a_link_whose_channel_polls_never_naps_or_sleeps() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    let (channel, script) = channel();
    script.lock().unwrap().polls = Hold::LISTEN | Hold::STARVED;
    assert_eq!(a.handle.attach(channel), Ok(1));
    a.polls();
    let held = a.handle.profile();
    a.polls();
    assert!(!a.handle.rests());
    let after = a.handle.profile();
    assert_eq!((after.sleeps, after.naps), (held.sleeps, 0));
    let polled = after.polls_held - held.polls_held;
    assert!(polled >= 2 * u64::from(CHECK_POLLS));
    assert_eq!(
        (
            after.held_listen - held.held_listen,
            after.held_starved - held.held_starved,
            after.held_empty - held.held_empty,
        ),
        (polled, polled, polled)
    );
    assert_eq!(after.held_tail, held.held_tail);
    script.lock().unwrap().polls = Hold::NONE;
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
}

/// A channel that awaits a count of the peer's cells lets the link's thread
/// nap, turn after turn while none lands, and keeps it from sleeping while
/// it expects them. One that must take the next cell at once, as a folder's
/// channel whose bell is not confirmed must, holds the thread polling, and
/// it naps no more. Once the channel awaits nothing, the thread sleeps.
/// Each nap lasts LONGEST here (`Handle::naps`), so the thread naps however
/// long its turns take.
#[test]
fn a_link_naps_until_a_channels_cells_are_due() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    a.handle.naps(pace::LONGEST);
    let (channel, script) = channel();
    {
        let mut script = script.lock().unwrap();
        script.busy = true;
        script.cells = Some(48);
    }
    assert_eq!(a.handle.attach(channel), Ok(1));
    // The sleep that the attach ended is counted before the first nap.
    until("a nap", || a.handle.profile().naps != 0);
    let before = a.handle.profile();
    until("naps", || a.handle.profile().naps >= before.naps + 3);
    let napped = a.handle.profile();
    assert!(napped.nap_ns > before.nap_ns);
    assert_eq!(napped.sleeps, before.sleeps);
    script.lock().unwrap().polls = Hold::CLIENT;
    a.polls();
    let held = a.handle.profile();
    a.polls();
    let after = a.handle.profile();
    assert_eq!((after.naps, after.sleeps), (held.naps, held.sleeps));
    assert!(after.polls_held >= held.polls_held + 2 * u64::from(CHECK_POLLS));
    {
        let mut script = script.lock().unwrap();
        (script.polls, script.cells, script.busy) = (Hold::NONE, None, false);
    }
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
}

/// A channel that waits for the peer's answer to a cell of its own holds
/// no turn of the link's thread while that cell is on the wire: the answer
/// cannot land before it crossed. Once the cell's SEND completed the
/// thread polls for the answer, and once the channel waits for none it
/// sleeps.
#[test]
fn a_link_holds_no_turn_while_an_answer_is_on_its_way() {
    let (wire, mut a, mut b) = pair([ASLEEP, QUICK]);
    assert_eq!((a.open(), b.open()), (1, 1));
    wire.tap(|end, _| if end == 0 { Fate::Hold } else { Fate::Deliver });
    a.script[0].lock().unwrap().answer = Some(1);
    a.send(0, 3);
    until("SEND", || wire.posted(0).0 == 3);
    let posted = a.handle.profile();
    a.turns(2 * u64::from(CHECK_POLLS));
    let after = a.handle.profile();
    assert_eq!(
        (after.polls_held, after.sleeps),
        (posted.polls_held, posted.sleeps)
    );
    wire.release();
    until("cell", || landed(&b.script[0]).len() == 3);
    until("a held turn", || {
        a.handle.profile().held_answer > after.held_answer
    });
    a.script[0].lock().unwrap().answer = None;
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
    assert_eq!(b.handle.detach(1), Ok(()));
    b.gone(&wire, 1);
}

/// A channel that listens for a cell that may land at any moment lets the
/// link's thread nap toward another channel's cells, every nap capped and
/// lasting at least its cap, and keeps it from sleeping, though nothing is
/// in flight and no channel expects a cell: only an open pace sleeps. With
/// nothing else to nap toward the listener holds the thread polling, and
/// once it listens no more the thread sleeps. The target is an hour off
/// here (`Handle::naps`), so the thread naps however long its turns take.
#[test]
fn a_listening_channel_lets_the_link_nap_only_toward_a_target_and_never_sleep() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    a.handle.naps(HOUR);
    // The listener first, so no nap comes before it listens.
    let (listener, listens) = channel();
    listens.lock().unwrap().listens = true;
    let (streamer, cells) = channel();
    cells.lock().unwrap().cells = Some(48);
    let numbers = [
        a.handle.attach(listener).unwrap(),
        a.handle.attach(streamer).unwrap(),
    ];
    until("a capped nap", || a.handle.profile().naps_capped != 0);
    let before = a.handle.profile();
    until("capped naps", || {
        a.handle.profile().naps_capped >= before.naps_capped + 3
    });
    let capped = a.handle.profile();
    assert_eq!(capped.naps, capped.naps_capped, "every nap is capped");
    // No ring ends them, and a timer never ends a nap early.
    let naps = capped.naps_capped - before.naps_capped;
    let ns = capped.nap_capped_ns - before.nap_capped_ns;
    assert!(
        ns >= naps * nanoseconds(pace::LISTENING),
        "{ns} ns in {naps}"
    );
    // Nor does any last longer than planned, LISTENING, but by its timer's
    // lateness, which the profile counts apart: the target, an hour away, is
    // past LISTENING. A wake or a ring that ended a nap past its
    // planned end adds no lateness, so the bound is read only without one.
    let late = capped.nap_late_ns - before.nap_late_ns;
    if (capped.naps_woken, capped.naps_rung) == (before.naps_woken, before.naps_rung) {
        let planned = (capped.nap_ns - before.nap_ns) - late;
        assert!(
            planned <= naps * (nanoseconds(pace::LISTENING) + 1_000),
            "{planned} ns planned in {naps}"
        );
    }
    assert_eq!(capped.sleeps, before.sleeps);
    // Nothing else to nap toward: the listener holds the thread polling.
    cells.lock().unwrap().cells = None;
    a.polls();
    let held = a.handle.profile();
    a.polls();
    let after = a.handle.profile();
    assert_eq!((after.naps, after.sleeps), (held.naps, held.sleeps));
    let polled = after.polls_held - held.polls_held;
    assert!(polled >= 2 * u64::from(CHECK_POLLS));
    assert_eq!(
        (
            after.held_listen - held.held_listen,
            after.held_empty - held.held_empty
        ),
        (polled, polled)
    );
    listens.lock().unwrap().listens = false;
    a.sleeps();
    for number in numbers {
        assert_eq!(a.handle.detach(number), Ok(()));
    }
    a.gone(&wire, 0);
}

/// A channel that starts to listen while the link's thread naps toward
/// another channel's cells wakes the thread, as a session that starts to
/// listen does (cells/server.rs, `Lane::hold`): the wake ends the nap under
/// way, which no cap bounded, and every nap after it is capped. A nap with
/// no cap lasts an hour here (`Handle::naps`), so only the wake ends it,
/// however long this thread takes to send it.
#[test]
fn listening_ends_a_long_nap_and_the_next_is_capped() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    a.handle.naps(HOUR);
    let (streamer, cells) = channel();
    let (listener, listens) = channel();
    let numbers = [
        a.handle.attach(streamer).unwrap(),
        a.handle.attach(listener).unwrap(),
    ];
    // Nothing to nap toward yet: the thread sleeps, and its profile is the
    // one it wrote before that sleep.
    a.sleeps();
    let before = a.handle.profile();
    {
        let mut script = cells.lock().unwrap();
        (script.busy, script.cells) = (true, Some(48));
    }
    a.handle.wake();
    // The thread naps toward the streamer's cells. Nothing else rings it,
    // so this nap ends only at the next wake.
    until("an uncapped nap under way", || {
        let word = a.handle.word.load(Ordering::SeqCst);
        a.handle.resting.load(Ordering::SeqCst) == marker(NAPPING, word)
    });
    listens.lock().unwrap().listens = true;
    a.handle.wake();
    until("capped naps", || {
        a.handle.profile().naps_capped >= before.naps_capped + 3
    });
    let after = a.handle.profile();
    // One nap had no cap, and the wake ended it.
    assert_eq!(after.naps_woken - before.naps_woken, 1);
    assert_eq!(
        after.naps - before.naps,
        1 + after.naps_capped - before.naps_capped,
        "every nap after the wake is capped"
    );
    {
        let mut script = cells.lock().unwrap();
        (script.busy, script.cells) = (false, None);
    }
    listens.lock().unwrap().listens = false;
    a.sleeps();
    for number in numbers {
        assert_eq!(a.handle.detach(number), Ok(()));
    }
    a.gone(&wire, 0);
}

/// A channel that expects a cell of the peer's keeps the link's thread
/// from sleeping, so the cell is taken as it lands and not up to a slice
/// later; it holds no turn, and once it expects nothing the thread sleeps.
#[test]
fn a_busy_channel_keeps_the_link_from_sleeping() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(ASLEEP), first, 1, 7);
    let (channel, script) = channel();
    script.lock().unwrap().busy = true;
    assert_eq!(a.handle.attach(channel), Ok(1));
    a.polls();
    let busy = a.handle.profile();
    a.polls();
    let after = a.handle.profile();
    assert_eq!((after.sleeps, after.polls_held), (busy.sleeps, 0));
    script.lock().unwrap().busy = false;
    a.sleeps();
    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
}

/// The two ends of a link draw their channel numbers apart: the end with
/// the lower GID the odd ones, the other the even ones. Each opens the
/// channels the other drew under the numbers it is told, and a cell lands
/// in the channel of its number, whichever end drew it. An end is refused
/// a number of its own parity, which the other end never drew, number 0,
/// and a number that is open on the link or was.
#[test]
fn each_end_draws_the_numbers_of_its_gid() {
    assert_eq!(first_channel(&[0x11; 16], &[0x22; 16]), 1);
    assert_eq!(first_channel(&[0x22; 16], &[0x11; 16]), 2);
    // The GIDs are compared whole, as bytes.
    let (mut low, mut high) = ([0xfe; 16], [0xfe; 16]);
    (low[15], high[15]) = (1, 2);
    assert_eq!(
        (first_channel(&low, &high), first_channel(&high, &low)),
        (1, 2)
    );
    let (wire, [first, second]) = Wire::pair(LKEY, ENTRIES);
    let mut low = End::adopt_as(registry(QUICK), first, key(1), 7, Origin::Made);
    let mut high = End::adopt_as(registry(QUICK), second, far(1), 7, Origin::Answered);
    assert_eq!([low.open(), low.open()], [1, 3]);
    assert_eq!([high.open(), high.open()], [2, 4]);
    for number in [2, 4] {
        low.open_as(number);
    }
    for number in [1, 3] {
        high.open_as(number);
    }
    // Channel 3 is the second of the low end and the fourth of the high
    // end; channel 2 is the first of the high end and the third of the low.
    low.send(1, 40);
    high.send(0, 70);
    until("cell", || {
        landed(&high.script[3]).len() == 40 && landed(&low.script[2]).len() == 70
    });
    for script in [&low.script[0], &low.script[1], &low.script[3]] {
        assert_eq!(landed(script), []);
    }
    for script in [&high.script[0], &high.script[1], &high.script[2]] {
        assert_eq!(landed(script), []);
    }
    // A number of the end's own parity, open or not, and number 0.
    for number in [0, 1, 5, 99] {
        assert_eq!(low.refuses(number), libc::EINVAL, "{number}");
    }
    for number in [0, 2, 6, 100] {
        assert_eq!(high.refuses(number), libc::EINVAL, "{number}");
    }
    // A number that is open, and one that was.
    assert_eq!(low.refuses(2), libc::EEXIST);
    assert_eq!(low.handle.detach(2), Ok(()));
    assert_eq!(low.refuses(2), libc::EEXIST);
    assert_eq!(high.refuses(3), libc::EEXIST);
    // A number the other end has yet to draw is taken as told, and the
    // end's own numbers go on from where they were.
    low.open_as(8);
    assert_eq!(low.open(), 5);
    assert_eq!((low.handle.retired(), high.handle.retired()), (None, None));
    for number in [1, 3, 4, 5, 8] {
        assert_eq!(low.handle.detach(number), Ok(()));
    }
    low.gone(&wire, 0);
    for number in 1..=4 {
        assert_eq!(high.handle.detach(number), Ok(()));
    }
    high.gone(&wire, 1);
}

/// One link carries channels of both kinds each way, whichever end made
/// it: each end opens the channels it serves under its own numbers
/// (`attach`) and the channels of what it mounts under the numbers the
/// other end drew (`attach_as`). With all four busy at once, no number is
/// drawn twice, and every cell lands in the channel of its number at the
/// other end, in order.
#[test]
fn one_link_carries_channels_of_both_kinds_each_way() {
    let (wire, [first, second]) = Wire::pair(LKEY, ENTRIES);
    let mut low = End::adopt_as(registry(QUICK), first, key(1), 7, Origin::Made);
    let mut high = End::adopt_as(registry(QUICK), second, far(1), 7, Origin::Answered);
    assert_eq!(
        (low.handle.origin(), high.handle.origin()),
        (Origin::Made, Origin::Answered)
    );
    // Each end serves two channels and mounts through two.
    assert_eq!([low.open(), low.open()], [1, 3]);
    assert_eq!([high.open(), high.open()], [2, 4]);
    for number in [2, 4] {
        low.open_as(number);
    }
    for number in [1, 3] {
        high.open_as(number);
    }
    // The low end's channels are 1, 3, 2, 4 in the order it opened them,
    // and the high end's 2, 4, 1, 3. Every one sends, a count of its own.
    let numbers = [[1, 3, 2, 4], [2, 4, 1, 3]];
    let counts = [[61, 7, 130, 44], [53, 97, 12, 75]];
    for (at, (&from_low, &from_high)) in counts[0].iter().zip(&counts[1]).enumerate() {
        low.send(at, from_low);
        high.send(at, from_high);
    }
    let ends = [&low, &high];
    // Where channel `number` is among those `end` opened.
    let place = |end: usize, number: u32| numbers[end].iter().position(|&n| n == number).unwrap();
    until("every cell", || {
        (0..2).all(|end| {
            (0..4).all(|at| {
                let there = &ends[1 - end].script[place(1 - end, numbers[end][at])];
                landed(there).len() as u64 == counts[end][at]
            })
        })
    });
    for end in 0..2 {
        for at in 0..4 {
            let there = &ends[1 - end].script[place(1 - end, numbers[end][at])];
            let sequences: Vec<u64> = (0..counts[end][at]).collect();
            assert_eq!(landed(there), sequences, "end {end} channel {at}");
        }
    }
    assert_eq!((low.handle.retired(), high.handle.retired()), (None, None));
    // The link stays while a channel of either kind is attached, and the
    // last one's detach retires it.
    for number in [1, 3, 2] {
        assert_eq!(low.handle.detach(number), Ok(()));
        assert_eq!(low.handle.retired(), None);
    }
    assert_eq!(low.handle.detach(4), Ok(()));
    assert_eq!(low.handle.retired(), Some(libc::ENOTCONN));
    low.gone(&wire, 0);
    for number in [2, 4, 1] {
        assert_eq!(high.handle.detach(number), Ok(()));
        assert_eq!(high.handle.retired(), None);
    }
    assert_eq!(high.handle.detach(3), Ok(()));
    high.gone(&wire, 1);
}

/// A key has one link, whichever end made it, which `up` finds by the key
/// alone and `find` by the key and its ID. `Registry::retire` retires the
/// link under a key and no other: it is out of the registry when the call
/// returns, its channels of both kinds have ended as lost with the code,
/// and its queue pair goes once they are detached.
#[test]
fn the_link_of_a_key_is_found_and_retired_by_its_key() {
    let (wire, [first, mut far_end]) = Wire::pair(LKEY, ENTRIES);
    let (third, [beside, _c]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    assert!(registry.up(&key(1)).is_none());
    let mut made = End::adopt_as(registry, first, key(1), 8, Origin::Made);
    let mut another = End::adopt_as(registry, beside, key(2), 7, Origin::Answered);
    let up = |peer: u8| registry.up(&key(peer)).unwrap();
    assert!(Arc::ptr_eq(&up(1), &made.handle));
    assert!(Arc::ptr_eq(&up(2), &another.handle));
    let found = registry.find(&key(1), &[8; 16]).unwrap();
    assert!(Arc::ptr_eq(&found, &made.handle));
    assert!(registry.find(&key(1), &[7; 16]).is_none());
    assert!(registry.up(&far(1)).is_none());
    made.open_as(2);
    assert_eq!([made.open(), made.open()], [1, 3]);
    assert_eq!(another.open(), 1);

    registry.retire(&key(1), libc::ESTALE);
    // Nothing to wait for: the retirement returned after all of it.
    assert_eq!(made.handle.retired(), Some(libc::ESTALE));
    for script in &made.script {
        assert_eq!(ended(script), [(libc::ESTALE, true)]);
    }
    // The queue pair stays until the channels that were attached let go.
    assert_eq!(made.device().destroyed(), 0);
    assert!(registry.up(&key(1)).is_none());
    assert!(registry.find(&key(1), &[8; 16]).is_none());
    assert_eq!(another.handle.retired(), None);
    assert!(Arc::ptr_eq(&up(2), &another.handle));
    assert!(ended(&another.script[0]).is_empty());
    // A retirement of a link that already retired changes nothing.
    made.handle.retire(libc::EIO);
    assert_eq!(made.handle.retired(), Some(libc::ESTALE));
    for number in [2, 1, 3] {
        assert_eq!(made.handle.detach(number), Err(libc::ESTALE));
    }
    made.gone(&wire, 0);
    // The key is free: its next link is adopted.
    let setup = setup(&mut far_end, SLOTS as usize);
    let again = registry.answered(key(1), [9; 16], setup, fence(), None);
    let again = again.unwrap();
    assert!(Arc::ptr_eq(&up(1), &again));
    // A link with no channel has its queue pair destroyed when its
    // retirement returns.
    again.retire(libc::ECONNABORTED);
    assert_eq!(again.retired(), Some(libc::ECONNABORTED));
    assert_eq!(far_end.destroyed(), ALL);
    assert_eq!(wire.posted(1), (0, 0));
    again.join();
    // Retiring the links of a key that has none does nothing.
    registry.retire(&key(1), libc::EIO);
    assert_eq!(another.handle.retired(), None);
    assert_eq!(another.handle.detach(1), Ok(()));
    another.gone(&third, 0);
    assert!(registry.empty());
}

/// The route of a key's link is found by the peer's fingerprint, in either
/// case, and the RDMA device the link's queue pair is on, whichever end
/// made the link: the device its maker named, or the one its setup names.
/// A link that retired proves no route.
#[test]
fn a_route_is_found_by_its_peer_and_device_whichever_end_made_the_link() {
    let (_wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let peer = |digit: u8| Key {
        fingerprint: [digit; 64],
        ..key(0)
    };
    // This process made the link to peer a, on the device it named.
    let made = registry.ensure(peer(b'a'), &FREE, |attempt| {
        let setup = setup(&mut first, SLOTS as usize);
        attempt
            .adopt(c"rdma_en1", [7; 16], setup, fence(), None)
            .map(Some)
    });
    let made = made.unwrap();
    assert_eq!(made.origin(), Origin::Made);
    // Peer b made its link: its setup names its device.
    let named = |device: &mut Device, name: &'static CStr| endpoint::Setup {
        name: name.as_ptr(),
        ..setup(device, SLOTS as usize)
    };
    let answering = registry.answer(peer(b'b')).unwrap();
    let answered = answering.adopt([8; 16], named(&mut second, c"rdma_en2"), fence(), None);
    let answered = answered.unwrap();
    drop(answering);
    assert_eq!(answered.origin(), Origin::Answered);

    assert_eq!(registry.route(&[b'a'; 64], c"rdma_en1"), Some(peer(b'a')));
    assert_eq!(registry.route(&[b'A'; 64], c"rdma_en1"), Some(peer(b'a')));
    assert_eq!(registry.route(&[b'b'; 64], c"rdma_en2"), Some(peer(b'b')));
    assert_eq!(registry.route(&[b'B'; 64], c"rdma_en2"), Some(peer(b'b')));
    assert_eq!(registry.route(&[b'a'; 64], c"rdma_en2"), None);
    assert_eq!(registry.route(&[b'b'; 64], c"rdma_en1"), None);
    assert_eq!(registry.route(&[b'a'; 63], c"rdma_en1"), None);
    for link in [&made, &answered] {
        link.retire(libc::ECANCELED);
        link.join();
    }
    assert_eq!(registry.route(&[b'a'; 64], c"rdma_en1"), None);
    assert_eq!(registry.route(&[b'b'; 64], c"rdma_en2"), None);
    assert!(registry.empty());
}

/// A link on a port the user turned off for folders proves no route and
/// says it is off, while it is still up: it stays up until the ports that
/// are off are retired. `retire_device` retires the links on that device
/// and no other. The devices are ones no other test names:
/// the ports that are off are the process's.
#[test]
fn a_port_that_is_off_proves_no_route_and_its_links_retire() {
    let _ports = crate::inventory::TEST_PORTS.lock();
    let (_wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let peer = |digit: u8| Key {
        fingerprint: [digit; 64],
        ..key(0)
    };
    let make = |digit: u8, name: &'static CStr, device: &mut Device| {
        let made = registry.ensure(peer(digit), &FREE, |attempt| {
            let setup = setup(device, SLOTS as usize);
            attempt
                .adopt(name, [digit; 16], setup, fence(), None)
                .map(Some)
        });
        made.unwrap()
    };
    let off = make(b'c', c"rdma_en91", &mut first);
    let on = make(b'd', c"rdma_en92", &mut second);
    assert!(!off.off() && !on.off());
    assert_eq!(registry.route(&[b'c'; 64], c"rdma_en91"), Some(peer(b'c')));
    // A link of the process's own registry, which is the one the call
    // retires links in.
    let (_other, [mut third, _]) = Wire::pair(LKEY, ENTRIES);
    let own = process().ensure(peer(b'e'), &FREE, |attempt| {
        let setup = setup(&mut third, SLOTS as usize);
        attempt
            .adopt(c"rdma_en91", [9; 16], setup, fence(), None)
            .map(Some)
    });
    let own = own.unwrap();
    // The process's registry has the product's waits: a link with no
    // channel retires after its stall time. Held, it retires only as the
    // test makes it.
    assert_eq!(own.hold(), Ok(()));
    assert_eq!(own.retired(), None);

    let names = [c"rdma_en91".as_ptr()];
    // SAFETY: one terminated name.
    let set = unsafe { crate::inventory::RotorFSSetFolderPortsOff(names.as_ptr(), 1) };
    assert_eq!(set, 0);
    assert!(off.off() && !on.off());
    // Off alone ends nothing: the link is up for the Agent to hand its
    // folders over, and the port does not read as a link that ended.
    assert_eq!(own.retired(), None);
    assert!(!crate::link_watch::lost_since(b"rdma_en91", 1));
    assert_eq!(crate::inventory::RotorFSFolderPortLinksUp(), 1);
    assert_eq!(
        (registry.up_on(c"rdma_en91"), registry.up_on(c"rdma_en92")),
        (1, 1)
    );
    crate::inventory::RotorFSRetireFolderPorts();
    assert_eq!(crate::inventory::RotorFSFolderPortLinksUp(), 0);
    // The port reads as a link that ended, and the other does not.
    assert!(crate::link_watch::lost_since(b"rdma_en91", 1));
    assert!(!crate::link_watch::lost_since(b"rdma_en92", 1));
    // The call retired the link of the process's registry on that port.
    // The registry of the test is its own, and its link is still up.
    own.join();
    assert_eq!(own.retired(), Some(libc::ENETDOWN));
    assert_eq!(off.retired(), None);
    assert_eq!(registry.route(&[b'c'; 64], c"rdma_en91"), None);
    assert_eq!(registry.route(&[b'd'; 64], c"rdma_en92"), Some(peer(b'd')));

    registry.retire_device(c"rdma_en91", libc::ENETDOWN);
    off.join();
    assert_eq!(off.retired(), Some(libc::ENETDOWN));
    assert_eq!(on.retired(), None);
    // SAFETY: no names.
    let set = unsafe { crate::inventory::RotorFSSetFolderPortsOff(ptr::null(), 0) };
    assert_eq!(set, 0);
    assert!(!off.off());
    on.retire(libc::ECANCELED);
    on.join();
    assert!(registry.empty());
}

/// One call at a time settles a key. A call that finds another at it waits
/// for that one and returns the same link, with its own maker not called,
/// while a call for another key runs its own. A call that finds the link
/// up returns it and makes nothing. A making that fails gives every call
/// that waited its error, and the next call makes again.
#[test]
fn one_call_at_a_time_makes_a_link_under_a_key() {
    let (wire, [mut first, _second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    // The calls that wait for the making under key 1.
    let waiting = || registry.waiting(&key(1));
    let link = thread::scope(|scope| {
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let device = &mut first;
        let maker = scope.spawn(move || {
            registry.ensure(key(1), &FREE, |attempt| {
                entered.send(()).unwrap();
                gone.recv().unwrap();
                assert!(!attempt.yielded());
                let setup = setup(device, SLOTS as usize);
                attempt
                    .adopt(c"rdma_en1", [7; 16], setup, fence(), None)
                    .map(Some)
            })
        });
        started.recv().unwrap();
        let waiters: Vec<_> = (0..2)
            .map(|_| {
                scope.spawn(|| {
                    registry.ensure(key(1), &FREE, |_| unreachable!("one call makes the link"))
                })
            })
            .collect();
        until("the calls that wait", || waiting() == 2);
        assert_eq!(registry.calling(&key(1)), Some(false));
        // Another key's link is made meanwhile, by its own call.
        let other = registry.ensure(key(2), &FREE, |_| Err(libc::ENODEV));
        assert_eq!(other.err(), Some(libc::ENODEV));
        assert!(registry.up(&key(1)).is_none());
        go.send(()).unwrap();
        let made = maker.join().unwrap().unwrap();
        for waiter in waiters {
            assert!(Arc::ptr_eq(&waiter.join().unwrap().unwrap(), &made));
        }
        made
    });
    assert_eq!(registry.calling(&key(1)), None);
    assert_eq!((link.origin(), link.id()), (Origin::Made, &[7; 16]));
    // The link is up: no call makes one.
    let again = registry.ensure(key(1), &FREE, |_| unreachable!("the link is up"));
    assert!(Arc::ptr_eq(&again.unwrap(), &link));
    link.retire(libc::ESTALE);
    link.join();
    assert_eq!(first.destroyed(), ALL);
    assert_eq!(wire.posted(0), (0, 0));

    // A making that fails: the same error for the call that waited.
    thread::scope(|scope| {
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let maker = scope.spawn(move || {
            registry.ensure(key(1), &FREE, |_| {
                entered.send(()).unwrap();
                gone.recv().unwrap();
                Err(libc::EHOSTUNREACH)
            })
        });
        started.recv().unwrap();
        let waiter = scope
            .spawn(|| registry.ensure(key(1), &FREE, |_| unreachable!("one call makes the link")));
        until("the call that waits", || waiting() == 1);
        go.send(()).unwrap();
        assert_eq!(maker.join().unwrap().err(), Some(libc::EHOSTUNREACH));
        assert_eq!(waiter.join().unwrap().err(), Some(libc::EHOSTUNREACH));
    });
    assert_eq!(registry.calling(&key(1)), None);
    // The next call makes again.
    let next = registry.ensure(key(1), &FREE, |_| Err(libc::EAGAIN));
    assert_eq!(next.err(), Some(libc::EAGAIN));
    assert!(registry.empty());
}

/// A link hello of the peer that arrives while this process's own is in
/// flight: the end with the lower GID refuses it with EALREADY, and its own
/// goes on and makes the link. The end with the higher GID takes it, and
/// its own call gives way: it makes nothing, and returns the link the
/// peer's hello made once that hello's answer has ended.
#[test]
fn a_hello_that_crosses_this_process_own_is_settled_by_the_gids() {
    // key(1) is the lower GID's end of its route, and far(1) the higher's.
    let (wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let (low, high) = (registry(QUICK), registry(QUICK));
    thread::scope(|scope| {
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let device = &mut first;
        let own = scope.spawn(move || {
            low.ensure(key(1), &FREE, |attempt| {
                entered.send(()).unwrap();
                gone.recv().unwrap();
                // The peer's hello was refused: this one goes on.
                assert!(!attempt.yielded());
                attempt.accepted();
                let setup = setup(device, SLOTS as usize);
                attempt
                    .adopt(c"rdma_en1", [7; 16], setup, fence(), None)
                    .map(Some)
            })
        });
        started.recv().unwrap();
        assert_eq!(low.answer(key(1)).err(), Some(libc::EALREADY));
        assert!(!low.answers(&key(1)));
        assert_eq!(low.calling(&key(1)), Some(false));
        go.send(()).unwrap();
        let made = own.join().unwrap().unwrap();
        assert_eq!(made.origin(), Origin::Made);
        made.retire(libc::ECANCELED);
        made.join();
    });
    assert_eq!(first.destroyed(), ALL);
    assert!(low.empty());

    thread::scope(|scope| {
        static LOOKS: AtomicUsize = AtomicUsize::new(0);
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let own = scope.spawn(move || {
            // The call's raw clock stands still, and counts its reads.
            let _clock = crate::clock_hooks::arm(
                || {
                    static STILL: AtomicU64 = AtomicU64::new(0);
                    read(&STILL)
                },
                None,
            );
            counted(&LOOKS);
            high.ensure(far(1), &FREE, |attempt| {
                entered.send(()).unwrap();
                gone.recv().unwrap();
                // The peer's hello was taken: this one sends none.
                assert!(attempt.yielded());
                Ok(None)
            })
        });
        started.recv().unwrap();
        assert_eq!(high.calling(&far(1)), Some(false));
        let answering = high.answer(far(1)).unwrap();
        assert!(high.answers(&far(1)));
        assert_eq!(high.calling(&far(1)), Some(true));
        let from = LOOKS.load(Ordering::SeqCst);
        go.send(()).unwrap();
        // The call gave way, and waits for the link the peer brings.
        assert!(waits_on(&LOOKS, from, &own), "the call that gave way ended");
        let setup = setup(&mut second, SLOTS as usize);
        let answered = answering.adopt([7; 16], setup, fence(), None).unwrap();
        // The link is up, and the call still waits after it looked: the
        // hello's connection has yet to tell the peer so.
        let from = LOOKS.load(Ordering::SeqCst);
        assert!(Arc::ptr_eq(&high.up(&far(1)).unwrap(), &answered));
        let late = scope.spawn(|| high.ensure(far(1), &FREE, |_| unreachable!("the peer's link")));
        until("the call that waits", || high.waiting(&far(1)) == 1);
        assert!(
            waits_on(&LOOKS, from, &own),
            "the call ended while the hello was answered"
        );
        drop(answering);
        for call in [own, late] {
            assert!(Arc::ptr_eq(&call.join().unwrap().unwrap(), &answered));
        }
        assert_eq!(answered.origin(), Origin::Answered);
        answered.retire(libc::ECANCELED);
        answered.join();
    });
    assert_eq!(second.destroyed(), ALL);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
    assert!(high.empty());
}

/// A call that gave way waits for the link the peer brings for the stall
/// time, on the registry's clock, and fails with ETIMEDOUT when none
/// comes. A hello of the peer that arrives while it waits is taken,
/// whichever end has the lower GID, and its link is what the call returns.
/// A call that starts while a hello of the peer is answered waits for it
/// too, and makes its own link when that hello made none.
#[test]
fn a_call_that_gave_way_waits_for_the_peers_link_for_the_stall_time() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        read(&CLOCK)
    }
    static LOOKS: [AtomicUsize; 2] = [AtomicUsize::new(0), AtomicUsize::new(0)];
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let (wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(scripted);
    // The lower GID's end, whose hello the peer should never refuse: it
    // waits all the same, and takes the hello that then comes.
    thread::scope(|scope| {
        let refused = scope.spawn(|| {
            counted(&LOOKS[0]);
            registry.ensure(key(1), &FREE, |_| Ok(None))
        });
        until("the call that waits", || {
            registry.calling(&key(1)) == Some(true)
        });
        CLOCK.store(9_999, Ordering::SeqCst);
        let from = LOOKS[0].load(Ordering::SeqCst);
        let waiter = scope.spawn(|| registry.ensure(key(1), &FREE, |_| unreachable!("one call")));
        until("the second call", || registry.waiting(&key(1)) == 1);
        assert!(
            waits_on(&LOOKS[0], from, &refused),
            "the call ended before its stall time"
        );
        CLOCK.store(10_000, Ordering::SeqCst);
        assert_eq!(refused.join().unwrap().err(), Some(libc::ETIMEDOUT));
        assert_eq!(waiter.join().unwrap().err(), Some(libc::ETIMEDOUT));
    });
    assert!(registry.empty());

    thread::scope(|scope| {
        let refused = scope.spawn(|| {
            counted(&LOOKS[1]);
            registry.ensure(key(1), &FREE, |_| Ok(None))
        });
        until("the call that waits", || {
            registry.calling(&key(1)) == Some(true)
        });
        // Its ten seconds count from when it gave way.
        CLOCK.store(19_999, Ordering::SeqCst);
        let from = LOOKS[1].load(Ordering::SeqCst);
        let answering = registry.answer(key(1)).unwrap();
        let setup = setup(&mut first, SLOTS as usize);
        let answered = answering.adopt([7; 16], setup, fence(), None).unwrap();
        assert!(
            waits_on(&LOOKS[1], from, &refused),
            "the call ended before its stall time"
        );
        drop(answering);
        assert!(Arc::ptr_eq(&refused.join().unwrap().unwrap(), &answered));
        answered.retire(libc::ECANCELED);
        answered.join();
    });
    assert_eq!(first.destroyed(), ALL);
    assert!(registry.empty());

    // A hello of the peer is answered, and makes no link: the call that
    // waited for it then makes its own.
    thread::scope(|scope| {
        let answering = registry.answer(key(1)).unwrap();
        let device = &mut second;
        let own = scope.spawn(move || {
            registry.ensure(key(1), &FREE, |attempt| {
                assert!(!attempt.yielded());
                let setup = setup(device, SLOTS as usize);
                attempt
                    .adopt(c"rdma_en1", [8; 16], setup, fence(), None)
                    .map(Some)
            })
        });
        until("the call that waits", || {
            registry.calling(&key(1)) == Some(true)
        });
        assert!(registry.up(&key(1)).is_none());
        drop(answering);
        let made = own.join().unwrap().unwrap();
        assert_eq!((made.origin(), made.id()), (Origin::Made, &[8; 16]));
        made.retire(libc::ECANCELED);
        made.join();
    });
    assert_eq!(second.destroyed(), ALL);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
    assert!(registry.empty());
}

/// A link hello of the peer for a key whose link is up means that the peer
/// lost its end: the link retires with ESTALE before the hello's queue
/// pair is created, its channels of both kinds end as lost, and a link
/// with no channel has its queue pair destroyed when `answer` returns. A
/// later hello of the peer takes the place of an earlier one that is still
/// answered: the earlier one's queue pair makes no link. An answer that
/// ends leaves nothing behind.
#[test]
fn a_hello_for_a_key_whose_link_is_up_retires_it_and_a_later_hello_wins() {
    let (wire, [first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let (other, [mut third, mut fourth]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let mut old = End::adopt_as(registry, first, key(1), 7, Origin::Made);
    assert_eq!(old.open(), 1);
    old.open_as(2);
    let answering = registry.answer(key(1)).unwrap();
    assert_eq!(old.handle.retired(), Some(libc::ESTALE));
    for script in &old.script {
        assert_eq!(ended(script), [(libc::ESTALE, true)]);
    }
    assert!(registry.up(&key(1)).is_none());
    // The peer asks again before the first answer ended.
    let later = registry.answer(key(1)).unwrap();
    let setup_of = |device: &mut Device| setup(device, SLOTS as usize);
    let stale = answering.adopt([8; 16], setup_of(&mut second), fence(), None);
    assert_eq!(stale.err(), Some(libc::ESTALE));
    assert_eq!(second.destroyed(), ALL);
    // The earlier answer's end leaves the later one's place.
    drop(answering);
    assert!(registry.answers(&key(1)));
    let new = later.adopt([9; 16], setup_of(&mut third), fence(), None);
    let new = new.unwrap();
    drop(later);
    assert!(!registry.answers(&key(1)));
    assert!(Arc::ptr_eq(&registry.up(&key(1)).unwrap(), &new));
    // The new link has no channel: the next hello's answer destroys its
    // queue pair before it returns.
    let again = registry.answer(key(1)).unwrap();
    assert_eq!(new.retired(), Some(libc::ESTALE));
    assert_eq!(third.destroyed(), ALL);
    assert_eq!(other.posted(0), (0, 0));
    new.join();
    let last = again.adopt([10; 16], setup_of(&mut fourth), fence(), None);
    let last = last.unwrap();
    drop(again);
    last.retire(libc::ECANCELED);
    last.join();
    assert_eq!(fourth.destroyed(), ALL);
    // The old link's queue pair went once its channels let go.
    assert_eq!(old.device().destroyed(), 0);
    assert_eq!(old.handle.detach(1), Err(libc::ESTALE));
    assert_eq!(old.handle.detach(2), Err(libc::ESTALE));
    old.gone(&wire, 0);
    assert!(registry.empty());
}

/// A hello of this process's own that the peer answers means that the
/// peer holds no other end of the key's link. Here the key's link came up
/// while the hello was in flight, from a hello of the peer that this end
/// took: once the peer has answered, that link retires with ESTALE, and
/// its queue pair is destroyed before the call creates its own. The call's
/// own queue pair then makes the key's link.
#[test]
fn an_answered_hello_retires_the_keys_link() {
    let (wire, [mut first, mut second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    let made = registry.ensure(far(1), &FREE, |attempt| {
        // The peer's hello arrives while this one is in flight: this end
        // has the higher GID, and takes it.
        let answering = registry.answer(far(1)).unwrap();
        assert!(attempt.yielded());
        let setup_of = |device: &mut Device| setup(device, SLOTS as usize);
        let answered = answering.adopt([6; 16], setup_of(&mut first), fence(), None);
        let answered = answered.unwrap();
        drop(answering);
        // The peer answers this end's hello all the same.
        attempt.accepted();
        assert_eq!(answered.retired(), Some(libc::ESTALE));
        assert_eq!(first.destroyed(), ALL);
        assert_eq!(wire.posted(0), (0, 0));
        answered.join();
        assert!(registry.up(&far(1)).is_none());
        attempt
            .adopt(c"rdma_en1", [7; 16], setup_of(&mut second), fence(), None)
            .map(Some)
    });
    let made = made.unwrap();
    assert_eq!((made.origin(), made.id()), (Origin::Made, &[7; 16]));
    assert!(Arc::ptr_eq(&registry.up(&far(1)).unwrap(), &made));
    made.retire(libc::ECANCELED);
    made.join();
    assert_eq!(second.destroyed(), ALL);
    assert!(registry.empty());
}

/// A caller's stop is its own. A call that waits for one whose stop ended
/// it takes no error from that call, whatever the error is: it asks again,
/// and makes the link itself. A call that waits returns within a slice of
/// its own stop, while the call it waited for goes on, and so does a call
/// that waits for the link the peer brings.
#[test]
fn a_callers_stop_ends_its_own_call_and_no_other() {
    let (wire, [mut first, _second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(QUICK);
    fn limited(stop: &AtomicI32) -> Limit<'_> {
        Limit {
            stop,
            deadline: f64::INFINITY,
        }
    }
    // The call that makes the link is stopped, as when its folder's session
    // ends: a link hello's read then ends with EINTR, and a connect its host
    // cancelled with ECANCELED. The call that waited makes the link.
    for (round, error) in [libc::EINTR, libc::ECANCELED].into_iter().enumerate() {
        let (stopped, running) = (AtomicI32::new(0), AtomicI32::new(0));
        let device = &mut first;
        thread::scope(|scope| {
            let (entered, started) = mpsc::channel();
            let (go, gone) = mpsc::channel::<()>();
            let maker = scope.spawn(|| {
                registry.ensure(key(1), &limited(&stopped), move |_| {
                    entered.send(()).unwrap();
                    gone.recv().unwrap();
                    Err(error)
                })
            });
            started.recv().unwrap();
            let waiter = scope.spawn(|| {
                registry.ensure(key(1), &limited(&running), move |attempt| {
                    assert!(!attempt.yielded());
                    if round == 0 {
                        // The call's own making, and its own error.
                        return Err(libc::ENODEV);
                    }
                    let setup = setup(device, SLOTS as usize);
                    attempt
                        .adopt(c"rdma_en1", [7; 16], setup, fence(), None)
                        .map(Some)
                })
            });
            until("the call that waits", || registry.waiting(&key(1)) == 1);
            stopped.store(1, Ordering::SeqCst);
            go.send(()).unwrap();
            assert_eq!(maker.join().unwrap().err(), Some(error));
            let made = waiter.join().unwrap();
            if round == 0 {
                assert_eq!(made.err(), Some(libc::ENODEV));
            } else {
                let link = made.unwrap();
                assert_eq!((link.origin(), link.id()), (Origin::Made, &[7; 16]));
                link.retire(libc::ECANCELED);
                link.join();
            }
        });
        assert!(registry.empty());
    }
    assert_eq!(first.destroyed(), ALL);
    assert_eq!(wire.posted(0), (0, 0));

    // The call that waits is stopped: it returns, and the call it waited
    // for goes on.
    let stopped = AtomicI32::new(0);
    thread::scope(|scope| {
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let maker = scope.spawn(move || {
            registry.ensure(key(1), &FREE, |_| {
                entered.send(()).unwrap();
                gone.recv().unwrap();
                Err(libc::EHOSTUNREACH)
            })
        });
        started.recv().unwrap();
        let waiter = scope.spawn(|| {
            registry.ensure(key(1), &limited(&stopped), |_| {
                unreachable!("one call makes the link")
            })
        });
        until("the call that waits", || registry.waiting(&key(1)) == 1);
        stopped.store(1, Ordering::SeqCst);
        until("the stopped call's end", || waiter.is_finished());
        assert_eq!(waiter.join().unwrap().err(), Some(libc::EINTR));
        assert_eq!(registry.calling(&key(1)), Some(false));
        go.send(()).unwrap();
        assert_eq!(maker.join().unwrap().err(), Some(libc::EHOSTUNREACH));
    });
    assert!(registry.empty());

    // A call that gave way waits for the link the peer brings, which does
    // not come: its stop ends the wait.
    let stopped = AtomicI32::new(0);
    thread::scope(|scope| {
        let gave_way = scope.spawn(|| registry.ensure(key(1), &limited(&stopped), |_| Ok(None)));
        until("the call that waits", || {
            registry.calling(&key(1)) == Some(true)
        });
        stopped.store(1, Ordering::SeqCst);
        until("the stopped call's end", || gave_way.is_finished());
        assert_eq!(gave_way.join().unwrap().err(), Some(libc::EINTR));
    });
    assert!(registry.empty());
}

/// A caller's deadline is its own, a time of the registry's clock. It ends
/// the call's wait for the link the peer brings before the stall time
/// does, and its wait for another call, each with ETIMEDOUT, and the call
/// that makes the link is told what it has left. A call that waited for
/// one whose own deadline ended it asks again, and waits until its own. A
/// link that is up is returned whatever the deadline says.
#[test]
fn a_callers_deadline_ends_its_waits() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        read(&CLOCK)
    }
    static LOOKS: [AtomicUsize; 2] = [AtomicUsize::new(0), AtomicUsize::new(0)];
    let scripted = Timing {
        stall: 10.,
        clock,
        ..QUICK
    };
    let by = |deadline| Limit {
        stop: &RUNS,
        deadline,
    };
    let (wire, [mut first, _second]) = Wire::pair(LKEY, ENTRIES);
    let registry = registry(scripted);
    // A call with 8 s gives way, and no link comes. A second call, with 9 s,
    // waits for the first.
    thread::scope(|scope| {
        let first = scope.spawn(|| {
            counted(&LOOKS[0]);
            registry.ensure(key(1), &by(8.), |attempt| {
                assert_eq!(attempt.left(), 8.);
                Ok(None)
            })
        });
        until("the call that waits", || {
            registry.calling(&key(1)) == Some(true)
        });
        let second = scope.spawn(|| {
            counted(&LOOKS[1]);
            registry.ensure(key(1), &by(9.), |attempt| {
                // The first call's deadline ended it, and this one asked
                // again: it gives way too.
                assert_eq!(attempt.left(), 1.);
                Ok(None)
            })
        });
        until("the second call", || registry.waiting(&key(1)) == 1);
        CLOCK.store(7_999, Ordering::SeqCst);
        let from = LOOKS.each_ref().map(|looks| looks.load(Ordering::SeqCst));
        assert!(
            waits_on(&LOOKS[0], from[0], &first),
            "the first call ended before its deadline"
        );
        assert!(
            waits_on(&LOOKS[1], from[1], &second),
            "the second call ended before its deadline"
        );
        CLOCK.store(8_000, Ordering::SeqCst);
        until("the first call's end", || first.is_finished());
        assert_eq!(first.join().unwrap().err(), Some(libc::ETIMEDOUT));
        // The second call is the key's own now, and waits as the first did.
        until("the second call's own wait", || {
            registry.calling(&key(1)) == Some(true) && registry.waiting(&key(1)) == 0
        });
        CLOCK.store(8_999, Ordering::SeqCst);
        let from = LOOKS[1].load(Ordering::SeqCst);
        assert!(
            waits_on(&LOOKS[1], from, &second),
            "the second call ended before its deadline"
        );
        CLOCK.store(9_000, Ordering::SeqCst);
        until("the second call's end", || second.is_finished());
        assert_eq!(second.join().unwrap().err(), Some(libc::ETIMEDOUT));
    });
    assert!(registry.empty());

    // A call that waits for another returns at its own deadline, and the
    // call it waited for goes on.
    let made = thread::scope(|scope| {
        let (entered, started) = mpsc::channel();
        let (go, gone) = mpsc::channel::<()>();
        let device = &mut first;
        let maker = scope.spawn(move || {
            registry.ensure(key(1), &FREE, |attempt| {
                assert_eq!(attempt.left(), f64::INFINITY);
                entered.send(()).unwrap();
                gone.recv().unwrap();
                let setup = setup(device, SLOTS as usize);
                attempt
                    .adopt(c"rdma_en1", [7; 16], setup, fence(), None)
                    .map(Some)
            })
        });
        started.recv().unwrap();
        let waiter = scope.spawn(|| {
            registry.ensure(key(1), &by(9.5), |_| {
                unreachable!("one call makes the link")
            })
        });
        until("the call that waits", || registry.waiting(&key(1)) == 1);
        CLOCK.store(9_500, Ordering::SeqCst);
        until("the waiting call's end", || waiter.is_finished());
        assert_eq!(waiter.join().unwrap().err(), Some(libc::ETIMEDOUT));
        assert_eq!(registry.calling(&key(1)), Some(false));
        go.send(()).unwrap();
        maker.join().unwrap().unwrap()
    });
    // The link is up: a call whose deadline has passed takes it.
    let late = registry.ensure(key(1), &by(1.), |_| unreachable!("the link is up"));
    assert!(Arc::ptr_eq(&late.unwrap(), &made));
    made.retire(libc::ECANCELED);
    made.join();
    // With no link up, such a call makes it, and its making has no time.
    let late = registry.ensure(key(1), &by(1.), |attempt| {
        assert!(attempt.left() <= 0.);
        Err(libc::ETIMEDOUT)
    });
    assert_eq!(late.err(), Some(libc::ETIMEDOUT));
    assert_eq!(first.destroyed(), ALL);
    assert_eq!(wire.posted(0), (0, 0));
    assert!(registry.empty());
}

/// A mounted folder's channel brings its link an extent: the slots of a
/// folder's region more in the link's pool, registered with the device
/// behind the slab, before the channel opens. Any other channel brings
/// none. An extent is its folder's for good: a folder that goes leaves it
/// with no other, and the next brings its own. A link registers
/// `resources::EXTENTS` extents at most, and refuses the folder past them
/// with ENOBUFS, alone: the link and its channels go on.
#[test]
fn a_folders_channel_brings_its_link_an_extent() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(QUICK), first, 1, 7);
    let pool = Arc::clone(a.handle.pool());
    let slots = || pool.bytes() / SLOT;
    let folder = || {
        let (channel, script) = channel();
        script.lock().unwrap().hands = true;
        channel
    };
    assert_eq!(slots(), SLOTS as usize);
    let plain = a.handle.attach(channel().0).unwrap();
    assert_eq!(slots(), SLOTS as usize);

    let free = pool.free();
    let one = a.handle.attach(folder()).unwrap();
    assert_eq!(slots(), SLOTS as usize + EXTENT_SLOTS);
    assert_eq!(pool.free(), free + EXTENT_SLOTS);
    // Its slots are in the slab's shared memory, behind the slab.
    let last = (slots() - 1) as u16;
    assert_eq!(pool.at(last), pool.at(0).wrapping_add(last as usize * SLOT));
    let two = a.handle.attach(folder()).unwrap();
    assert_eq!(slots(), SLOTS as usize + 2 * EXTENT_SLOTS);
    assert_eq!(a.handle.detach(one), Ok(()));
    assert_eq!(a.handle.detach(plain), Ok(()));
    let three = a.handle.attach(folder()).unwrap();
    assert_eq!(slots(), SLOTS as usize + 3 * EXTENT_SLOTS);

    // A link carries fewer channels at a time than it registers extents,
    // so folders come and go until the last extent is some folder's.
    let mut open = vec![two, three];
    for extent in 3..resources::EXTENTS {
        // The link stays up between the two: other folders are on it.
        if let Some(number) = open.pop() {
            assert_eq!(a.handle.detach(number), Ok(()));
        }
        open.push(a.handle.attach(folder()).unwrap());
        assert_eq!(slots(), SLOTS as usize + (extent + 1) * EXTENT_SLOTS);
    }
    assert_eq!(a.handle.attach(folder()), Err(libc::ENOBUFS));
    assert_eq!(slots(), SLOTS as usize + resources::EXTENTS * EXTENT_SLOTS);
    assert_eq!(a.handle.retired(), None);
    let other = a.handle.attach(channel().0).unwrap();
    assert_eq!(a.handle.detach(other), Ok(()));

    a.handle.retire(libc::ECANCELED);
    // The link's thread ends once every channel it carried is detached.
    for number in open {
        assert_eq!(a.handle.detach(number), Err(libc::ECANCELED));
    }
    a.gone(&wire, 0);
}

/// A folder that went leaves its extent to the next folder once its
/// extension let the link's slab go, and not before: the link registers no
/// extent while one it has is free.
#[test]
fn a_folder_that_let_go_leaves_its_extent_to_the_next() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(QUICK), first, 1, 7);
    let pool = Arc::clone(a.handle.pool());
    let extents = || (pool.bytes() / SLOT - SLOTS as usize) / EXTENT_SLOTS;
    // A folder's channel, and its extension's end of the pipe.
    let folder = || {
        let (channel, script) = channel();
        let (held, extension) = crate::link_client::pipe().unwrap();
        let mut script = script.lock().unwrap();
        (script.hands, script.token) = (true, Some(held));
        (channel, extension)
    };
    let (channel, one_extension) = folder();
    let one = a.handle.attach(channel).unwrap();
    let (channel, two_extension) = folder();
    let two = a.handle.attach(channel).unwrap();
    assert_eq!(extents(), 2);

    // The first folder goes, and its extension still maps the slab: the
    // next folder brings an extent of its own.
    assert_eq!(a.handle.detach(one), Ok(()));
    let (channel, three_extension) = folder();
    let three = a.handle.attach(channel).unwrap();
    assert_eq!(extents(), 3);
    // It lets go, and so does the second folder's once that one went: the
    // two folders that come next bring none.
    drop(one_extension);
    assert_eq!(a.handle.detach(two), Ok(()));
    drop(two_extension);
    let (channel, four_extension) = folder();
    let four = a.handle.attach(channel).unwrap();
    let (channel, five_extension) = folder();
    let five = a.handle.attach(channel).unwrap();
    assert_eq!(extents(), 3);
    // All three are some folder's again.
    let (channel, six_extension) = folder();
    let six = a.handle.attach(channel).unwrap();
    assert_eq!(extents(), 4);

    a.handle.retire(libc::ECANCELED);
    for number in [three, four, five, six] {
        assert_eq!(a.handle.detach(number), Err(libc::ECANCELED));
    }
    drop((
        three_extension,
        four_extension,
        five_extension,
        six_extension,
    ));
    a.gone(&wire, 0);
}

/// A link that retired registers no extent for a folder whose channel it
/// can no longer open: its thread still answers requests while a channel
/// that was attached is not detached, and refuses this one with what
/// retired the link, before anything is registered.
#[test]
fn a_retired_link_registers_no_extent() {
    let (wire, [first, _second]) = Wire::pair(LKEY, ENTRIES);
    let a = End::adopt(registry(QUICK), first, 1, 7);
    let pool = Arc::clone(a.handle.pool());
    let folder = || {
        let (channel, script) = channel();
        script.lock().unwrap().hands = true;
        channel
    };
    let one = a.handle.attach(folder()).unwrap();
    let slots = pool.bytes() / SLOT;
    assert_eq!(slots, SLOTS as usize + EXTENT_SLOTS);
    a.handle.retire(libc::ECANCELED);
    assert_eq!(a.handle.attach(folder()), Err(libc::ECANCELED));
    assert_eq!(pool.bytes() / SLOT, slots);
    assert_eq!(a.handle.detach(one), Err(libc::ECANCELED));
    a.gone(&wire, 0);
}

/// A live link records active `Lane::turn` nanoseconds (`turn_active_ns`)
/// and payload CRC nanoseconds (`crc_ns`, always bounded by
/// `turn_active_ns`) in `link_profile`. A test build counts each CRC as at
/// least 1 ns, so `crc_ns` above zero shows that the CRC was credited to
/// the turn, not how long it took.
#[test]
fn a_link_profile_records_turn_active_and_payload_crc_time() {
    use crate::region::{self, Descriptor, Region};
    use std::ffi::CString;

    static NEXT: AtomicU64 = AtomicU64::new(0);
    let raw = format!(
        "/rfs-lp-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    );
    let name = CString::new(raw).unwrap();
    // A run that was killed leaves its name, and a later process may have
    // its ID: such a name goes before the region is made.
    let _ = region::unlink(&name);
    let agent = Arc::new(Region::create(&name, 8, SLOT).unwrap());
    let extension = Region::open(&name, agent.bytes()).unwrap();
    let _ = region::unlink(&name);

    struct Sink(Arc<AtomicU64>);
    impl Channel for Sink {
        fn land(&mut self, _pool: &Pool, _cell: Landed) -> Result<(), c_int> {
            self.0.fetch_add(1, Ordering::Relaxed);
            Ok(())
        }
        fn feed(&mut self, _pool: &Pool, _out: &mut Outbox<'_>) {}
        fn end(&mut self, _code: c_int, _lost: bool) {}
        fn busy(&self) -> bool {
            false
        }
    }

    let (wire, a, b) = pair([QUICK; 2]);
    let seen = Arc::new(AtomicU64::new(0));
    assert_eq!(b.handle.attach(Box::new(Sink(Arc::clone(&seen)))), Ok(1));
    let client = cells::agent_client::Client::new(Arc::clone(&agent), 1, None).unwrap();
    assert_eq!(a.handle.attach(Box::new(client)), Ok(1));

    // Push one small READ OPEN: the Agent link thread encodes and checksums
    // the 320-byte REQUEST record (always checked since < 64 KiB).
    let req = cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: 7,
        offset: 0,
        length: PAYLOAD as u64,
        ..cell::Request::default()
    };
    let mut record = [0_u8; region::REQUEST];
    cell::encode_request(&req, &mut record);
    extension.put_request(0, &record);
    extension.put_slots(0, &[0]);
    extension
        .push(Descriptor {
            operation: region::TLRegionOperationOpen,
            seat: 0,
            id: 1,
            a: 1,
            b: 0,
        })
        .unwrap();
    a.handle.wake();
    until("REQUEST landed on peer", || {
        seen.load(Ordering::Relaxed) >= 1
    });
    // Wait for the link thread to write its profile snapshot.
    let turns = a.handle.turns();
    a.handle.wake();
    until("profile refreshed", || {
        a.handle.turns() > turns && a.handle.profile().crc_ns > 0
    });
    let profile = a.handle.profile();
    assert!(profile.turn_active_ns > 0);
    assert!(profile.crc_ns > 0);
    assert!(profile.crc_ns <= profile.turn_active_ns);

    assert_eq!(a.handle.detach(1), Ok(()));
    a.gone(&wire, 0);
    assert_eq!(b.handle.detach(1), Ok(()));
    b.gone(&wire, 1);
}
