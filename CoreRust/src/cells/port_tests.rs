//! The port against a scripted Agent: each test holds the Agent's mapping of
//! the port's region and plays the Agent's half of a seat's request with the
//! region's own calls, between the port's calls or while one of them waits
//! on another thread. A wait that must block is seen asleep on its seat
//! before the Agent goes on, so no test's outcome hangs on a thread's
//! timing. A call that waits on a thread of its own reads the slowed clock
//! (`waiting`), on which the port's 10 s deadline lasts a minute of real
//! time, or a fake clock the test arms (clock_hooks). The handshake's wait
//! (`attached`) takes its deadline from the test: LONG away on the real
//! clock, or on a fake clock. Every region's name is unlinked when its test
//! lets it go, however the test ends.
use super::*;
use crate::{
    clock_hooks,
    region::{TLRegionHead, TLRegionSeat},
};
use std::{
    cell::Cell,
    ffi::CString,
    mem::offset_of,
    sync::atomic::{AtomicU32, Ordering},
    thread,
    time::Instant,
};

const OPEN_OPERATION: u32 = region::TLRegionOperationOpen;
const FEED_OPERATION: u32 = region::TLRegionOperationFeed;
const CANCEL_OPERATION: u32 = region::TLRegionOperationCancel;
const PENDING: u32 = region::TLRegionStatePending;
const ATTACHED: u32 = region::TLRegionStateAttached;
const LOST: u32 = region::TLRegionStateLost;
const FAILED: u32 = region::TLRegionStateFailed;
const DETACHED: u32 = region::TLRegionStateDetached;
const FAULTED: u32 = region::TLRegionStateFaulted;
/// A full cell's payload.
const PAYLOAD: u64 = protocol::TLShareCellPayloadBytes as u64;
/// A slab of cell slots with room for a write's window and more.
const SLOTS: u16 = 160;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
/// The channel the scripted Agent binds.
const CHANNEL: u32 = 0x1717;
/// Longer than any test waits for what must happen at once: a wait that
/// lasts this long failed.
const LONG: Duration = Duration::from_secs(60);
/// How long the scripted Agent sleeps between two looks at what the port
/// does not wake it for.
const NAP: Duration = Duration::from_micros(100);

/// A name no other test of this process and no other process uses, which is
/// unlinked when its test lets it go, however the test ends. A run that was
/// killed leaves its names, and a later process may have its ID: such a
/// name goes before a test uses it.
struct Name(CString);
impl Name {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = CString::new(format!("/rfs-p{}-{next}", std::process::id())).unwrap();
        let _ = region::unlink(&name);
        Self(name)
    }
}
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// One lane's region as its two processes hold it: the Agent's mapping,
/// which created it, the extension's port, and the pool the extension keeps
/// over the slab. The region's name is unlinked already.
struct Rig {
    agent: Region,
    port: Port,
    pool: Pool,
}
/// A region the Agent created and the extension mapped, with no channel
/// bound yet.
fn pending() -> Rig {
    let name = Name::new();
    let agent = Region::create(&name.0, SLOTS, SLOT).unwrap();
    let port = Port::map(&name.0, agent.bytes()).unwrap();
    let pool = Pool::new(port.slab(), SLOTS as usize * SLOT, SLOT, SLOTS).unwrap();
    Rig { agent, port, pool }
}
/// A region the Agent serves.
fn rig() -> Rig {
    let rig = pending();
    rig.agent.set_channel(CHANNEL);
    rig.agent.set_state(ATTACHED, 0);
    rig
}
impl Rig {
    /// Takes `count` slots from the extension's pool.
    fn slots(&self, count: usize) -> Vec<u16> {
        let mut slots = vec![0; count];
        assert!(self.pool.take(&mut slots));
        slots
    }
    /// The Agent takes the OPEN of request `id` on `seat` and checks it as
    /// it does: the request and the slots it lists.
    fn admit(&self, seat: usize, id: u64) -> (cell::Request, Vec<u16>) {
        let open = self.agent.pop().unwrap().expect("an OPEN in the ring");
        assert_eq!(
            (open.operation, open.seat, open.id),
            (OPEN_OPERATION, seat as u32, id)
        );
        let request = self.agent.request(seat).unwrap();
        let slots = self.agent.landing(seat, &request, open.a).unwrap();
        (request, slots.iter().map(|slot| slot.index()).collect())
    }
    /// The Agent takes the OPEN of request `id` on `seat` and begins it.
    fn begin(&self, seat: usize, id: u64) -> cell::Request {
        let (request, _) = self.admit(seat, id);
        self.agent.begin(seat, id).unwrap();
        request
    }
    /// The Agent publishes one count of a seat's request.
    fn set(&self, seat: usize, word: Word, value: u32) {
        self.agent.set(seat, word, value);
        self.agent.signal(seat);
    }
    /// The Agent takes every FEED in the ring, each a run of write `id`
    /// that starts where the one before ended, from cell `next`: the slots
    /// the runs list, in order.
    fn fed(&self, request: &cell::Request, id: u64, mut next: u64) -> Vec<u16> {
        let mut slots = Vec::new();
        while let Some(feed) = self.agent.pop().unwrap() {
            assert_eq!(
                (feed.operation, feed.seat, feed.id, feed.a),
                (FEED_OPERATION, WRITER as u32, id, next)
            );
            let run = self.agent.fed(WRITER, request, feed.a, feed.b).unwrap();
            slots.extend(run.iter().map(|slot| slot.index()));
            next += feed.b;
        }
        slots
    }
    /// The Agent rewinds the write to cell `next`, as its `pass`.
    fn rewind(&self, next: u32, pass: u32) {
        self.agent.set(WRITER, Word::Rewind, next);
        self.agent.set(WRITER, Word::Taken, next);
        self.agent.set(WRITER, Word::Retries, pass);
        self.set(WRITER, Word::Pass, pass);
    }
    /// The Agent takes the descriptor the port pushes next, once it is in
    /// the ring: the CANCEL of request `id` on `seat`.
    fn cancelled(&self, seat: usize, id: u64) {
        let start = Instant::now();
        // A push wakes no one here: a look every nap.
        let cancel = loop {
            if let Some(descriptor) = self.agent.pop().unwrap() {
                break descriptor;
            }
            assert!(start.elapsed() < LONG, "no CANCEL for seat {seat}");
            thread::sleep(NAP);
        };
        assert_eq!(
            cancel,
            Descriptor {
                operation: CANCEL_OPERATION,
                seat: seat as u32,
                id,
                a: 0,
                b: 0
            }
        );
    }
    /// Returns once a thread sleeps on `seat`: its call found nothing to
    /// return with and waits for the Agent.
    fn asleep(&self, seat: usize) {
        let at = offset_of!(TLRegionHead, seats)
            + seat * size_of::<TLRegionSeat>()
            + offset_of!(TLRegionSeat, sleeping);
        let head = region::TLRegionHeadBytes as usize;
        // SAFETY: an aligned word of the head, which starts `head` bytes
        // before the slab, in a mapping that lives as long as the region.
        let sleeping = unsafe { &*self.agent.slab().sub(head).add(at).cast::<AtomicU32>() };
        let start = Instant::now();
        // The port wakes no one when it sleeps: a look every nap.
        while sleeping.load(Ordering::SeqCst) == 0 {
            assert!(start.elapsed() < LONG, "no thread slept on seat {seat}");
            thread::sleep(NAP);
        }
    }
}
/// Runs `call`, a call of the port that waits, on a thread of `scope` that
/// reads the slowed clock (clock_hooks): the wait's deadline is a hang
/// guard, which the test's thread, when it runs late, does not reach.
fn waiting<'scope, R: Send + 'scope>(
    scope: &'scope thread::Scope<'scope, '_>,
    call: impl FnOnce() -> R + Send + 'scope,
) -> thread::ScopedJoinHandle<'scope, R> {
    scope.spawn(move || {
        let _clock = clock_hooks::slowed();
        call()
    })
}

fn read(length: u64) -> cell::Request {
    cell::Request {
        operation: READ,
        handle: 7,
        offset: 4096,
        length,
        ..Default::default()
    }
}
fn write(length: u64) -> cell::Request {
    cell::Request {
        operation: WRITE,
        count: 1,
        handle: 7,
        length,
        ..Default::default()
    }
}
fn batch(lengths: &[u32]) -> cell::Request {
    let mut request = cell::Request {
        operation: BATCH,
        count: lengths.len() as u32,
        ..Default::default()
    };
    for (index, length) in lengths.iter().enumerate() {
        request.entries[index] = protocol::ReadBatchEntry {
            handle: 7,
            offset: (index as u64) << 24,
            length: *length,
        };
    }
    request
}
/// A caller that is alive.
fn live() -> c_int {
    0
}
/// A caller whose liveness no call may ask for.
fn unasked() -> c_int {
    panic!("a call that does not wait asked for its caller's liveness")
}

thread_local! {
    /// This thread's fake clock: its time and what each read adds.
    static CLOCK: Cell<(f64, f64)> = const { Cell::new((0., 0.)) };
}
fn clock() -> f64 {
    let (now, step) = CLOCK.get();
    CLOCK.set((now + step, step));
    now + step
}
/// Arms this thread's fake clock at `now`, which each read moves on by
/// `step`.
fn arm(now: f64, step: f64) -> clock_hooks::Armed {
    CLOCK.set((now, step));
    clock_hooks::arm(clock, None)
}
/// A caller that is alive, and whose first answer moves this thread's fake
/// clock on by a wait's deadline. Under a clock that stands still, the wait
/// that asked passes its deadline at its next slice, and the wait for the
/// Agent's answer to the CANCEL, which starts after it, never passes its
/// own: it lasts until the Agent answers.
fn lapsing() -> impl Fn() -> c_int {
    let moved = Cell::new(false);
    move || {
        if !moved.replace(true) {
            let (now, step) = CLOCK.get();
            CLOCK.set((now + verbs::TIMEOUT, step));
        }
        0
    }
}

#[test]
fn maps_the_region_the_agent_created() {
    let rig = pending();
    let Rig { agent, port, .. } = &rig;
    assert_eq!((port.slots(), port.slot_bytes()), (SLOTS, SLOT));
    assert!(!port.slab().is_null() && port.slab() != agent.slab());
    // What the Agent writes is what the extension reads.
    assert_eq!((port.channel(), port.state()), (0, PENDING));
    // Before the Agent bound a channel nothing opens, and nothing ended.
    let slots = rig.slots(1);
    let request = batch(&[4096]);
    assert_eq!(
        port.open(1, &request, &slots, &unasked),
        Err(libc::ENOTCONN)
    );
    assert_eq!(port.open_write(1, &write(1), &unasked), Err(libc::ENOTCONN));
    assert_eq!(agent.pop(), Ok(None));
    agent.set_channel(CHANNEL);
    agent.set_state(ATTACHED, 0);
    assert_eq!((port.channel(), port.state()), (CHANNEL, ATTACHED));
    let seat = port.open(1, &request, &slots, &unasked).unwrap();
    assert_eq!(seat.id(), 1);
    assert_eq!(rig.admit(0, 1), (request, slots));
}

/// A region that reads lost, failed or detached is the loss of the lane's
/// transport: the Agent serves it no more. One that is pending or attached
/// is not, and neither is one the Agent faulted, whatever its errno: the
/// Agent closed the lane's channel for a fault of the server's, with the
/// link up, and the lane's session ends for that fault.
#[test]
fn a_region_the_agent_no_longer_serves_is_lost() {
    let rig = pending();
    let Rig { agent, port, .. } = &rig;
    assert!(!port.lost(), "a region nobody bound yet is not lost");
    agent.set_state(ATTACHED, 0);
    assert!(!port.lost());
    for state in [LOST, FAILED, DETACHED] {
        agent.set_state(state, libc::ENETDOWN as u32);
        assert!(port.lost(), "state {state}");
        agent.set_state(ATTACHED, 0);
        assert!(!port.lost());
    }
    for error in [libc::EPROTO, libc::EIO, libc::ETIMEDOUT, 0] {
        agent.set_state(FAULTED, error as u32);
        assert!(!port.lost(), "a fault with errno {error} is no loss");
    }
}

#[test]
fn refuses_a_region_no_lane_has() {
    // No object has the name.
    let name = Name::new();
    assert_eq!(
        Port::map(&name.0, 1 << 20).map(|_| ()),
        Err(libc::ENOENT),
        "a name with no object"
    );
    // A region whose slots hold no cell.
    let small = Region::create(&name.0, 8, CELL - 1).unwrap();
    assert_eq!(
        Port::map(&name.0, small.bytes()).map(|_| ()),
        Err(libc::EPROTO)
    );
    // The length the Agent said is not the region's.
    assert_eq!(
        Port::map(&name.0, small.bytes() + 1).map(|_| ()),
        Err(libc::EPROTO)
    );
}

#[test]
fn opens_only_a_request_the_agent_will_take() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let slots = rig.slots(4);
    let two = batch(&[PAYLOAD as u32 + 1]);
    let refused = |result: Result<Seat, c_int>, what: &str| {
        assert_eq!(result, Err(libc::EINVAL), "{what}");
        assert_eq!(agent.pop(), Ok(None), "{what}");
    };
    refused(port.open(0, &two, &slots[..2], &unasked), "an ID of 0");
    refused(port.open(1, &two, &slots[..1], &unasked), "a slot short");
    refused(port.open(1, &two, &slots[..3], &unasked), "a slot too many");
    refused(
        port.open(1, &two, &[slots[0], slots[0]], &unasked),
        "a slot twice",
    );
    refused(
        port.open(1, &two, &[slots[0], SLOTS], &unasked),
        "no slot of the slab",
    );
    refused(
        port.open(1, &batch(&[]), &[], &unasked),
        "a batch of no entry",
    );
    refused(port.open(1, &read(0), &[], &unasked), "a read of no byte");
    let long = read((SEAT_SLOTS as u64 + 1) * PAYLOAD);
    refused(
        port.open(1, &long, &[0; SEAT_SLOTS + 1], &unasked),
        "a read past a seat's slots",
    );
    refused(port.open(1, &write(1), &[], &unasked), "a write as a read");
    refused(port.open_write(1, &two, &unasked), "a read as a write");
    refused(
        port.open_write(1, &write(0), &unasked),
        "a write of no byte",
    );
    // What was refused drew no ID, and IDs ascend.
    let first = port.open(5, &two, &slots[..2], &unasked).unwrap();
    rig.begin(0, 5);
    refused(
        port.open(5, &two, &slots[2..], &unasked),
        "the last ID again",
    );
    refused(
        port.open(4, &two, &slots[2..], &unasked),
        "an ID below the last",
    );
    let second = port.open(6, &two, &slots[2..], &unasked).unwrap();
    assert_eq!(rig.admit(1, 6), (two, slots[2..].to_vec()));
    assert_ne!(first, second);
    // A seat of another kind, and a seat that is not open.
    assert_eq!(
        port.answer(first, false, &rig.pool, &unasked),
        Err(libc::EINVAL)
    );
    assert_eq!(
        port.feed(first, 0, rig.slots(1)[0], &rig.pool, &unasked),
        Err(libc::EINVAL)
    );
    assert_eq!(
        rig.pool.free(),
        SLOTS as usize - 4,
        "the cell's slot is back"
    );
    assert_eq!(
        port.feed(first, 0, SLOTS, &rig.pool, &unasked),
        Err(libc::EINVAL)
    );
    assert_eq!(
        port.wait(first, 3, &unasked),
        Err(Fault::Failed(libc::EINVAL))
    );
    agent.set(0, Word::Ready, 2);
    agent.finish(0, 0, false, None);
    assert_eq!(port.close(first), 0);
    assert_eq!(port.close(first), libc::EINVAL);
    assert_eq!(port.look(first), Err(Fault::Failed(libc::EINVAL)));
    assert_eq!(
        port.wait(first, 0, &unasked),
        Err(Fault::Failed(libc::EINVAL))
    );
}

/// A stream read: its cells become ready group by group, and the read ends
/// with all of them.
#[test]
fn cells_of_a_read_become_ready_in_steps() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let request = read(49 * PAYLOAD + 1);
    let slots = rig.slots(50);
    assert!(port.quiet());
    let seat = port.open(11, &request, &slots, &unasked).unwrap();
    assert!(!port.quiet());
    // Nothing is ready before the Agent took the request, and a call that
    // has what it asks for neither sleeps nor asks for its caller.
    assert_eq!(port.look(seat), Ok(0));
    assert_eq!(port.wait(seat, 0, &unasked), Ok(0));
    assert_eq!(port.close(seat), libc::EBUSY);
    assert_eq!(rig.admit(0, 11), (request, slots));
    agent.begin(0, 11).unwrap();
    assert_eq!(port.look(seat), Ok(0));
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 48, &live));
        rig.asleep(0);
        rig.set(0, Word::Ready, 48);
        assert_eq!(waiter.join().unwrap(), Ok(48));
    });
    assert_eq!(port.wait(seat, 30, &unasked), Ok(48));
    assert_eq!(port.look(seat), Ok(48));
    assert_eq!(port.close(seat), libc::EBUSY);
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 50, &live));
        rig.asleep(0);
        // A retry of the last group changes a count the port does not
        // wait on.
        rig.set(0, Word::Retries, 1);
        agent.set(0, Word::Ready, 50);
        agent.finish(0, 0, false, None);
        assert_eq!(waiter.join().unwrap(), Ok(50));
    });
    // The read is done, and open on seat 0 until its caller consumed it:
    // a second READ may pre-stage on seat 1, while a third READ, a batch, or
    // a write is EBUSY until seat 0 closes.
    assert_eq!(port.wait(seat, 50, &unasked), Ok(50));
    assert_eq!(
        port.open(12, &batch(&[1]), &rig.slots(1), &unasked),
        Err(libc::EBUSY)
    );
    assert_eq!(port.close(seat), 0);
    let next = port.open(12, &read(1), &rig.slots(1), &unasked).unwrap();
    assert_eq!((next.id(), rig.begin(0, 12)), (12, read(1)));
}

/// An OPEN carries the time of its push in its `b`, by the clock the Agent
/// reads too, so the Agent can time its wait in the ring: a read's and a
/// write's alike.
#[test]
fn an_open_carries_its_push_time() {
    let uptime = || crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    let reader = rig();
    let before = uptime();
    let seat = reader
        .port
        .open(3, &read(PAYLOAD), &reader.slots(1), &unasked);
    let after = uptime();
    let open = reader.agent.pop().unwrap().expect("an OPEN in the ring");
    assert_eq!((open.operation, open.id, open.a), (OPEN_OPERATION, 3, 1));
    assert!(
        seat.is_ok() && (before..=after).contains(&open.b),
        "{open:?}"
    );

    let writer = rig();
    let before = uptime();
    let seat = writer.port.open_write(4, &write(PAYLOAD), &unasked);
    let after = uptime();
    let open = writer.agent.pop().unwrap().expect("an OPEN in the ring");
    assert_eq!((open.operation, open.id, open.a), (OPEN_OPERATION, 4, 0));
    assert!(
        seat.is_ok() && (before..=after).contains(&open.b),
        "{open:?}"
    );
}

/// The datagrams the Agent's end of a bell holds, which this reads out.
fn datagrams(bell: &std::os::unix::net::UnixDatagram) -> usize {
    let mut byte = [0_u8; 1];
    let mut count = 0;
    while bell.recv(&mut byte).is_ok() {
        count += 1;
    }
    count
}
/// A rig whose port took a bell, and the Agent's end of the bell, which
/// does not wait.
fn belled() -> (Rig, std::os::unix::net::UnixDatagram) {
    let mut rig = rig();
    let (agent, extension) = std::os::unix::net::UnixDatagram::pair().unwrap();
    agent.set_nonblocking(true).unwrap();
    rig.port.take_bell(extension.into());
    (rig, agent)
}

/// A port sends one datagram as it takes its bell, which tells the Agent
/// that the extension holds it, and nothing more by itself.
#[test]
fn a_port_confirms_its_bell_once() {
    let (rig, bell) = belled();
    assert_eq!(datagrams(&bell), 1);
    assert_eq!(datagrams(&bell), 0);
    assert_eq!(rig.port.ended(), 0);
}

/// A push rings the bell only while the Agent's link's thread waits, and
/// once for each wait it finds: an OPEN and a FEED, which the port pushes
/// on its two paths, each ring a wait of their own, and a second push
/// during a wait rings nothing. The Agent's thread polls between its
/// waits, and a push then sends nothing.
#[test]
fn a_push_while_the_agent_polls_rings_nothing() {
    let (rig, bell) = belled();
    datagrams(&bell);
    let slots = rig.slots(4);
    let feed = |seat, sequence: u64| {
        let fed = rig.port.feed(
            seat,
            sequence,
            slots[sequence as usize],
            &rig.pool,
            &unasked,
        );
        assert_eq!(fed, Ok(true));
    };
    // A wait: the OPEN rings, the FEED behind it does not.
    rig.agent.arm(1);
    let seat = rig
        .port
        .open_write(5, &write(3 * PAYLOAD), &unasked)
        .unwrap();
    assert_eq!(datagrams(&bell), 1);
    feed(seat, 0);
    assert_eq!(datagrams(&bell), 0);
    // The next wait: a FEED rings it.
    rig.agent.disarm();
    rig.agent.arm(2);
    feed(seat, 1);
    assert_eq!(datagrams(&bell), 1);
    // The thread polls: nothing rings.
    rig.agent.disarm();
    feed(seat, 2);
    feed(seat, 3);
    assert_eq!(datagrams(&bell), 0);
    let mut fed = 0;
    while let Some(descriptor) = rig.agent.pop().unwrap() {
        fed += u64::from(descriptor.operation == FEED_OPERATION) * descriptor.b;
    }
    assert_eq!(fed, 4);
}

/// A wait returns at the request's end whatever it waited for, and a read
/// that ends ends for a waiter that asked for fewer cells too.
#[test]
fn a_wait_ends_with_its_batch() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let request = batch(&[2 * PAYLOAD as u32, 4096]);
    let seat = port.open(3, &request, &rig.slots(3), &unasked).unwrap();
    rig.begin(0, 3);
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 2, &live));
        rig.asleep(0);
        agent.set(0, Word::Ready, 3);
        agent.finish(0, 0, false, None);
        assert_eq!(waiter.join().unwrap(), Ok(3));
    });
    assert_eq!(port.close(seat), 0);
}

#[test]
fn a_refused_read_frees_its_seat() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let request = batch(&[4096, 4096]);
    let slots = rig.slots(2);
    let seat = port.open(3, &request, &slots, &unasked).unwrap();
    rig.begin(0, 3);
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 1, &live));
        rig.asleep(0);
        agent.finish(0, libc::ESTALE as u32, true, None);
        assert_eq!(
            waiter.join().unwrap(),
            Err(Fault::Refused(libc::ESTALE)),
            "the server's errno"
        );
    });
    // The refusal closed the request: its seat serves the next one, and
    // the port goes on.
    assert_eq!(port.look(seat), Err(Fault::Failed(libc::EINVAL)));
    assert_eq!(port.close(seat), libc::EINVAL);
    let next = port.open(4, &request, &slots, &unasked).unwrap();
    rig.begin(0, 4);
    // A look finds a refusal as a wait does.
    agent.finish(0, libc::EACCES as u32, true, None);
    assert_eq!(port.look(next), Err(Fault::Refused(libc::EACCES)));
    assert!(port.open(5, &request, &slots, &unasked).is_ok());
}

#[test]
fn a_failed_read_frees_its_seat_and_the_port_goes_on() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let request = read(3 * PAYLOAD);
    let slots = rig.slots(3);
    let seat = port.open(8, &request, &slots, &unasked).unwrap();
    rig.begin(0, 8);
    rig.set(0, Word::Ready, 1);
    assert_eq!(port.wait(seat, 1, &unasked), Ok(1));
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 3, &live));
        rig.asleep(0);
        // The Agent spent the read's retries.
        agent.finish(0, libc::EIO as u32, false, None);
        assert_eq!(waiter.join().unwrap(), Err(Fault::Failed(libc::EIO)));
    });
    assert_eq!(
        port.wait(seat, 1, &unasked),
        Err(Fault::Failed(libc::EINVAL))
    );
    let next = port.open(9, &request, &slots, &unasked).unwrap();
    rig.begin(0, 9);
    agent.set(0, Word::Ready, 3);
    agent.finish(0, 0, false, None);
    assert_eq!(port.wait(next, 3, &unasked), Ok(3));
    assert_eq!(port.close(next), 0);
}

/// The open-request rule: a batch beside a batch, a READ alone, a write
/// alone.
#[test]
fn seats_two_batches_or_a_read_or_a_write() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let one = batch(&[4096]);
    let slots = rig.slots(4);
    let busy = |what: &str| {
        let slot = [slots[3]];
        assert_eq!(
            port.open(90, &one, &slot, &unasked),
            Err(libc::EBUSY),
            "{what}"
        );
        assert_eq!(
            port.open(90, &read(1), &slot, &unasked),
            Err(libc::EBUSY),
            "{what}"
        );
        assert_eq!(
            port.open_write(90, &write(1), &unasked),
            Err(libc::EBUSY),
            "{what}"
        );
    };
    let first = port.open(1, &one, &slots[..1], &unasked).unwrap();
    // Beside one batch a READ and a write find no seat, and a batch does.
    assert_eq!(
        port.open(2, &read(1), &slots[1..2], &unasked),
        Err(libc::EBUSY)
    );
    assert_eq!(port.open_write(2, &write(1), &unasked), Err(libc::EBUSY));
    rig.begin(0, 1);
    thread::scope(|scope| {
        // The first batch's owner waits, and the lane's next batch opens
        // behind it at once.
        let ahead = waiting(scope, || port.wait(first, 1, &live));
        rig.asleep(0);
        let second = port.open(2, &one, &slots[1..2], &unasked).unwrap();
        busy("two batches");
        assert_eq!(rig.admit(1, 2).1, slots[1..2]);
        agent.begin(1, 2).unwrap();
        // Each seat has its own owner: the second's wait ends first.
        let behind = waiting(scope, move || port.wait(second, 1, &live));
        rig.asleep(1);
        agent.set(1, Word::Ready, 1);
        agent.finish(1, 0, false, None);
        assert_eq!(behind.join().unwrap(), Ok(1));
        rig.asleep(0);
        agent.set(0, Word::Ready, 1);
        agent.finish(0, 0, false, None);
        assert_eq!(ahead.join().unwrap(), Ok(1));
        // A done batch holds its seat until its owner closed it.
        busy("two batches, done");
        assert_eq!(port.close(first), 0);
        assert_eq!(
            port.open(3, &read(1), &slots[..1], &unasked),
            Err(libc::EBUSY)
        );
        assert_eq!(port.open_write(3, &write(1), &unasked), Err(libc::EBUSY));
        // The freed seat is the next batch's.
        let third = port.open(3, &one, &slots[2..3], &unasked).unwrap();
        rig.begin(0, 3);
        busy("two batches again");
        for (seat, index) in [(second, 1), (third, 0)] {
            agent.set(index, Word::Ready, 1);
            agent.finish(index, 0, false, None);
            assert_eq!(port.close(seat), 0);
        }
    });
    // One READ takes seat 0: a batch or write is EBUSY, while a second READ
    // may pre-stage on seat 1 (leaving no seat for a third READ).
    let stream = port.open(4, &read(1), &slots[..1], &unasked).unwrap();
    assert_eq!(
        port.open(90, &one, &slots[3..4], &unasked),
        Err(libc::EBUSY)
    );
    assert_eq!(port.open_write(90, &write(1), &unasked), Err(libc::EBUSY));
    let staged = port.open(5, &read(1), &slots[1..2], &unasked).unwrap();
    busy("two READs");
    rig.begin(0, 4);
    rig.begin(1, 5);
    agent.set(0, Word::Ready, 1);
    agent.finish(0, 0, false, None);
    assert_eq!(port.close(stream), 0);
    // Cancelling the pre-staged READ finishes and frees seat 1 cleanly.
    thread::scope(|scope| {
        let cancelling = waiting(scope, || port.cancel(staged, &live));
        rig.cancelled(1, 5);
        agent.finish(1, libc::ECANCELED as u32, false, None);
        assert_eq!(cancelling.join().unwrap(), Ok(()));
    });
    // A write is open alone, on its own seat, until its FINAL is taken.
    let writing = port.open_write(6, &write(1), &unasked).unwrap();
    busy("a write");
    let request = rig.begin(WRITER, 6);
    assert_eq!(request, write(1));
    agent.finish(WRITER, libc::EROFS as u32, true, None);
    busy("a write whose FINAL waits");
    assert_eq!(
        port.answer(writing, false, pool, &unasked),
        Ok(Some(Answer::Final {
            status: libc::EROFS as u32,
            refused: true,
            response: None,
        }))
    );
    assert_eq!(
        port.answer(writing, false, pool, &unasked),
        Err(libc::EINVAL)
    );
    assert!(port.open(7, &one, &slots[..1], &unasked).is_ok());
    assert!(port.open(8, &one, &slots[1..2], &unasked).is_ok());
}

/// A seat's words outlive its request. The port reads nothing of the
/// request before in them: neither its end nor its count.
#[test]
fn old_words_of_a_seat_are_not_its_next_request() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let slots = rig.slots(3);
    let before = port
        .open(1, &batch(&[3 * PAYLOAD as u32]), &slots, &unasked)
        .unwrap();
    rig.begin(0, 1);
    agent.set(0, Word::Ready, 3);
    agent.finish(0, 0, false, None);
    assert_eq!(port.wait(before, 3, &unasked), Ok(3));
    assert_eq!(port.close(before), 0);
    // The next request takes the seat. The Agent has not taken its OPEN:
    // the seat still says Done, with three cells ready.
    let request = batch(&[2 * PAYLOAD as u32]);
    let seat = port.open(2, &request, &slots[..2], &unasked).unwrap();
    assert_eq!(agent.serving(0), 1);
    assert_eq!(port.look(seat), Ok(0));
    assert_eq!(port.close(seat), libc::EBUSY);
    thread::scope(|scope| {
        let waiter = waiting(scope, || port.wait(seat, 1, &live));
        rig.asleep(0);
        // A change that is not this request's leaves the wait asleep or
        // puts it back to sleep.
        agent.signal(0);
        assert_eq!(rig.admit(0, 2), (request, slots[..2].to_vec()));
        agent.begin(0, 2).unwrap();
        rig.set(0, Word::Ready, 2);
        // Two cells of this request, not the three of the one before.
        assert_eq!(waiter.join().unwrap(), Ok(2));
    });
    assert_eq!(port.look(seat), Ok(2));
    assert_eq!(port.close(seat), libc::EBUSY, "ready, and not done");
    agent.finish(0, libc::ENOENT as u32, true, None);
    assert_eq!(
        port.wait(seat, 2, &unasked),
        Err(Fault::Refused(libc::ENOENT))
    );
    // The same holds on the write's seat: the refusal of the write before
    // and its counts are not the next write's.
    let old = port.open_write(4, &write(4 * PAYLOAD), &unasked).unwrap();
    let request = rig.begin(WRITER, 4);
    let cells = rig.slots(2);
    assert_eq!(port.feed(old, 0, cells[0], pool, &unasked), Ok(true));
    assert_eq!(port.feed(old, 1, cells[1], pool, &unasked), Ok(true));
    assert_eq!(rig.fed(&request, 4, 0), cells);
    agent.set(WRITER, Word::Taken, 2);
    agent.set(WRITER, Word::Rewind, 1);
    agent.set(WRITER, Word::Pass, 3);
    agent.finish(WRITER, libc::EACCES as u32, true, None);
    assert!(matches!(
        port.answer(old, false, pool, &unasked),
        Ok(Some(Answer::Final { refused: true, .. }))
    ));
    assert_eq!(pool.free(), SLOTS as usize - 3);
    let new = port.open_write(5, &write(4 * PAYLOAD), &unasked).unwrap();
    assert_eq!(port.answer(new, false, pool, &unasked), Ok(None));
    let cell = rig.slots(1)[0];
    assert_eq!(port.feed(new, 0, cell, pool, &unasked), Ok(true));
    assert_eq!(port.answer(new, false, pool, &unasked), Ok(None));
    assert_eq!(pool.free(), SLOTS as usize - 4, "the port holds the cell");
    let request = rig.begin(WRITER, 5);
    assert_eq!(rig.fed(&request, 5, 0), [cell]);
    assert_eq!(port.answer(new, false, pool, &unasked), Ok(None));
}

/// The Agent has a window of cells still to take at most: the cell past it
/// waits until the Agent took one, and each cell the Agent took gives its
/// slot back.
#[test]
fn a_write_fed_past_its_window_waits_for_the_agent() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let window = WINDOW as usize;
    // The table and 130 cells of data.
    let request = write(130 * PAYLOAD);
    let seat = port.open_write(21, &request, &unasked).unwrap();
    let slots = rig.slots(window + 2);
    // A window of cells is fed before the Agent took the OPEN, with no
    // wait: the ring holds what it has room for, and the port the rest.
    for (sequence, &slot) in slots[..window].iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, pool, &unasked),
            Ok(true),
            "cell {sequence}"
        );
    }
    assert_eq!(pool.free(), SLOTS as usize - slots.len());
    // Out of order, a cell is refused and its slot comes back.
    for sequence in [0, 127, 129, 131] {
        let stray = rig.slots(1)[0];
        let fed = port.feed(seat, sequence, stray, pool, &unasked);
        assert_eq!(fed, Err(libc::EINVAL), "cell {sequence}");
        assert_eq!(pool.free(), SLOTS as usize - slots.len());
    }
    thread::scope(|scope| {
        let (past, last) = (slots[window], slots[window + 1]);
        let feeder = waiting(scope, move || {
            let fed = port.feed(seat, WINDOW, past, pool, &live);
            (fed, port.feed(seat, WINDOW + 1, last, pool, &live))
        });
        rig.asleep(WRITER);
        // The Agent begins the write, and has taken no cell: the wait goes
        // on.
        assert_eq!(rig.admit(WRITER, 21), (request, Vec::new()));
        agent.begin(WRITER, 21).unwrap();
        // It takes the FEEDs of cells 0 and 1, which the ring had room
        // for, reads where the cells are, and copies cell 0 out.
        for sequence in 0..2 {
            let feed = agent.pop().unwrap().unwrap();
            assert_eq!(
                (feed.operation, feed.seat, feed.id, feed.a, feed.b),
                (FEED_OPERATION, WRITER as u32, 21, sequence, 1)
            );
            let listed = agent.fed(WRITER, &request, sequence, 1).unwrap();
            assert_eq!(listed[0].index(), slots[sequence as usize]);
        }
        rig.set(WRITER, Word::Taken, 1);
        // Cell 128 goes, and cell 129 waits for the next one taken.
        rig.asleep(WRITER);
        rig.set(WRITER, Word::Taken, 2);
        assert_eq!(feeder.join().unwrap(), (Ok(true), Ok(true)));
    });
    // The Agent was told of every cell, in runs that follow each other,
    // each in the place of the seat's feed that its sequence has.
    assert_eq!(rig.fed(&request, 21, 2), slots[2..]);
    // The slots of the two cells the Agent took are free again.
    assert_eq!(pool.free(), SLOTS as usize - window);
    let mut free = [0; 2];
    assert!(pool.take(&mut free));
    free.sort_unstable();
    assert_eq!(free, [slots[0].min(slots[1]), slots[0].max(slots[1])]);
    pool.give(&free);
    // The write's end gives the rest back.
    rig.set(WRITER, Word::Taken, 130);
    let record = [0x5a; RESPONSE];
    agent.finish(WRITER, 0, false, Some(&record));
    assert_eq!(
        port.feed(seat, 130, rig.slots(1)[0], pool, &unasked),
        Ok(false),
        "nothing is fed past the write's end"
    );
    assert_eq!(
        port.answer(seat, true, pool, &unasked),
        Ok(Some(Answer::Final {
            status: 0,
            refused: false,
            response: Some(record),
        }))
    );
    assert_eq!(pool.free(), SLOTS as usize);
}

/// The FEEDs of a write leave two places of the ring free. A write that
/// ends with its FEEDs still in the ring, which the Agent takes and drops
/// when it gets there, leaves room for the OPEN of each request that can
/// follow it meanwhile: two batches.
#[test]
fn the_feeds_of_a_write_leave_room_for_the_opens_behind_it() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let window = WINDOW as usize;
    let ring = region::TLRegionRingDescriptors as usize;
    let request = write(200 * PAYLOAD);
    let seat = port.open_write(21, &request, &unasked).unwrap();
    let request = rig.begin(WRITER, 21);
    // A window of cells, of which the Agent takes none: the ring holds a
    // run for each cell it has room for, and two places stay free.
    let slots = rig.slots(window);
    for (sequence, &slot) in slots.iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, pool, &unasked),
            Ok(true)
        );
    }
    // The server refuses the write.
    agent.finish(WRITER, libc::EACCES as u32, true, None);
    assert_eq!(
        port.answer(seat, false, pool, &unasked),
        Ok(Some(Answer::Final {
            status: libc::EACCES as u32,
            refused: true,
            response: None,
        }))
    );
    assert_eq!(pool.free(), SLOTS as usize);
    // The Agent has taken none of the write's FEEDs, and both batches open.
    let one = batch(&[4096]);
    let cells = rig.slots(2);
    let first = port.open(22, &one, &cells[..1], &unasked).unwrap();
    let second = port.open(23, &one, &cells[1..], &unasked).unwrap();
    // The ring is full: the FEEDs, a cell each, and the two OPENs.
    let mut runs = 0;
    while let Some(taken) = agent.pop().unwrap() {
        if taken.operation != FEED_OPERATION {
            assert_eq!(
                (taken.operation, taken.seat, taken.id),
                (OPEN_OPERATION, 0, 22)
            );
            break;
        }
        assert_eq!((taken.seat, taken.id), (WRITER as u32, 21));
        assert_eq!((taken.a, taken.b), (runs, 1));
        assert!(agent.fed(WRITER, &request, taken.a, taken.b).is_ok());
        runs += 1;
    }
    assert_eq!(runs as usize, ring - 2);
    assert_eq!(rig.begin(1, 23), one);
    assert_ne!(first, second);
}

/// A window the server found bad: the write goes on from the cell the Agent
/// names, with every slot back, however the port learns of it.
#[test]
fn a_write_goes_on_from_the_cell_of_a_retry() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let request = write(5 * PAYLOAD);
    let seat = port.open_write(31, &request, &unasked).unwrap();
    assert_eq!(rig.begin(WRITER, 31), request);
    let slots = rig.slots(6);
    for (sequence, &slot) in slots.iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, pool, &unasked),
            Ok(true)
        );
    }
    assert_eq!(rig.fed(&request, 31, 0), slots);
    assert_eq!(port.answer(seat, false, pool, &unasked), Ok(None));
    rig.set(WRITER, Word::Taken, 6);
    thread::scope(|scope| {
        // The write's owner waits for the server's answer.
        let owner = waiting(scope, || port.answer(seat, true, pool, &live));
        rig.asleep(WRITER);
        rig.rewind(2, 1);
        assert_eq!(
            owner.join().unwrap(),
            Ok(Some(Answer::Ack {
                next: 2,
                status: libc::EBADMSG as u32,
            }))
        );
    });
    assert_eq!(pool.free(), SLOTS as usize, "every slot is the caller's");
    // The retry is told once, and the cells follow from its cell.
    assert_eq!(port.answer(seat, false, pool, &unasked), Ok(None));
    for sequence in [3, 6] {
        let stray = rig.slots(1)[0];
        let fed = port.feed(seat, sequence, stray, pool, &unasked);
        assert_eq!(fed, Err(libc::EINVAL), "cell {sequence}");
    }
    assert_eq!(pool.free(), SLOTS as usize);
    let again = rig.slots(3);
    for (sequence, &slot) in (2..).zip(&again) {
        assert_eq!(port.feed(seat, sequence, slot, pool, &unasked), Ok(true));
    }
    assert_eq!(rig.fed(&request, 31, 2), again);
    // The next retry comes while the write still feeds: the cell is
    // dropped, and so is every cell until the retry was taken.
    rig.set(WRITER, Word::Taken, 4);
    rig.rewind(3, 2);
    for sequence in [5, 3] {
        let dropped = rig.slots(1)[0];
        let fed = port.feed(seat, sequence, dropped, pool, &unasked);
        assert_eq!(fed, Ok(false), "cell {sequence}");
    }
    assert_eq!(pool.free(), SLOTS as usize, "every slot is the caller's");
    assert_eq!(
        port.answer(seat, true, pool, &unasked),
        Ok(Some(Answer::Ack {
            next: 3,
            status: libc::EBADMSG as u32,
        }))
    );
    let more = rig.slots(3);
    for (sequence, &slot) in (3..).zip(&more) {
        assert_eq!(port.feed(seat, sequence, slot, pool, &unasked), Ok(true));
    }
    assert_eq!(rig.fed(&request, 31, 3), more);
    assert_eq!(agent.pop(), Ok(None));
    // The write's FINAL, with its response record.
    rig.set(WRITER, Word::Taken, 6);
    let mut record = [0; RESPONSE];
    for (index, byte) in record.iter_mut().enumerate() {
        *byte = index as u8;
    }
    thread::scope(|scope| {
        let owner = waiting(scope, || port.answer(seat, true, pool, &live));
        rig.asleep(WRITER);
        agent.finish(WRITER, libc::ENOSPC as u32, false, Some(&record));
        assert_eq!(
            owner.join().unwrap(),
            Ok(Some(Answer::Final {
                status: libc::ENOSPC as u32,
                refused: false,
                response: Some(record),
            }))
        );
    });
    assert_eq!(pool.free(), SLOTS as usize);
    // The write is closed, and the next one starts at its table.
    assert_eq!(port.answer(seat, false, pool, &unasked), Err(libc::EINVAL));
    let next = port.open_write(32, &request, &unasked).unwrap();
    let stray = rig.slots(1)[0];
    assert_eq!(port.feed(next, 1, stray, pool, &unasked), Err(libc::EINVAL));
    assert_eq!(pool.free(), SLOTS as usize);
}

/// A FINAL may land at any time: a feed that waits ends with it, and the
/// cells the Agent never took come back.
#[test]
fn a_write_that_ends_early_stops_its_feed() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let window = WINDOW as usize;
    let request = write(200 * PAYLOAD);
    let seat = port.open_write(41, &request, &unasked).unwrap();
    let slots = rig.slots(window + 1);
    for (sequence, &slot) in slots[..window].iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, pool, &unasked),
            Ok(true)
        );
    }
    let record = [7; RESPONSE];
    thread::scope(|scope| {
        let past = slots[window];
        let feeder = waiting(scope, move || port.feed(seat, WINDOW, past, pool, &live));
        rig.asleep(WRITER);
        rig.begin(WRITER, 41);
        agent.finish(WRITER, libc::EDQUOT as u32, false, Some(&record));
        assert_eq!(feeder.join().unwrap(), Ok(false));
    });
    assert_eq!(pool.free(), SLOTS as usize, "every slot is the caller's");
    let stray = rig.slots(1)[0];
    assert_eq!(port.feed(seat, WINDOW, stray, pool, &unasked), Ok(false));
    assert_eq!(
        port.answer(seat, false, pool, &unasked),
        Ok(Some(Answer::Final {
            status: libc::EDQUOT as u32,
            refused: false,
            response: Some(record),
        }))
    );
    assert_eq!(pool.free(), SLOTS as usize);
}

/// A lost region ends every seat with EIO, whatever errno the Agent stored
/// for the link: a wait that sleeps fails with it, and so does every later
/// call, an OPEN among them. A request opened after the loss fails as one
/// that was open at it, and ENOTCONN, with which a fenced link retires,
/// never reads as a region no channel is bound to yet.
#[test]
fn a_lost_region_fails_a_wait_and_every_later_call() {
    for error in [libc::ENOTCONN, libc::ENETDOWN, libc::EPROTO, 0] {
        let rig = rig();
        let Rig { agent, port, pool } = &rig;
        let request = batch(&[4096]);
        let slots = rig.slots(2);
        let seat = port.open(1, &request, &slots[..1], &unasked).unwrap();
        rig.begin(0, 1);
        thread::scope(|scope| {
            let waiter = waiting(scope, || port.wait(seat, 1, &live));
            rig.asleep(0);
            agent.set_state(LOST, error as u32);
            assert_eq!(
                waiter.join().unwrap(),
                Err(Fault::Failed(libc::EIO)),
                "errno {error}"
            );
        });
        let lost = libc::EIO;
        assert_eq!((port.state(), port.ended()), (LOST, lost));
        assert!(port.lost());
        assert_eq!(port.look(seat), Err(Fault::Failed(lost)));
        assert_eq!(port.wait(seat, 0, &unasked), Err(Fault::Failed(lost)));
        assert_eq!(port.close(seat), lost);
        assert_eq!(port.open(2, &request, &slots[1..], &unasked), Err(lost));
        assert_eq!(port.open_write(2, &write(1), &unasked), Err(lost));
        // What ended the port stays what ended it.
        agent.set_state(FAULTED, libc::EPROTO as u32);
        agent.finish(0, 0, false, None);
        assert_eq!(port.look(seat), Err(Fault::Failed(lost)));
        agent.set_state(ATTACHED, 0);
        assert_eq!(port.open(2, &request, &slots[1..], &unasked), Err(lost));
        assert_eq!(agent.pop(), Ok(None));
        assert_eq!(pool.free(), SLOTS as usize - 2);
    }
}

/// A link that retired before the lane's next request fails that request's
/// OPEN with EIO, as it fails a wait: the port never pushed the OPEN, and
/// the errno the link retired with is not the request's. The port has
/// ended, and its lane lost its transport.
#[test]
fn a_request_opened_after_the_link_is_lost_fails_as_one_open_at_the_loss() {
    for (state, error) in [
        (LOST, libc::ENOTCONN),
        (LOST, libc::ETIMEDOUT),
        (FAILED, libc::EPROTO),
        (DETACHED, 0),
    ] {
        let rig = rig();
        let Rig { agent, port, pool } = &rig;
        let slots = rig.slots(1);
        agent.set_state(state, error as u32);
        assert_eq!(port.ended(), 0, "nothing asked the port yet");
        assert_eq!(
            port.open(1, &batch(&[4096]), &slots, &unasked),
            Err(libc::EIO),
            "state {state}, errno {error}"
        );
        assert_eq!(port.open_write(2, &write(1), &unasked), Err(libc::EIO));
        assert_eq!((port.ended(), port.lost()), (libc::EIO, true));
        assert_eq!(agent.pop(), Ok(None));
        assert_eq!(pool.free(), SLOTS as usize - 1);
    }
}

/// A region the Agent faulted ends the port with the fault's errno, in a
/// wait as at an OPEN, and the lane has not lost its transport: the server
/// is at fault, and the link is up. A fault with no errno, or one no errno
/// can be, ends the port with EIO.
#[test]
fn a_faulted_region_ends_the_port_with_the_faults_errno() {
    for (error, code) in [
        (libc::EPROTO as u32, libc::EPROTO),
        (libc::ETIMEDOUT as u32, libc::ETIMEDOUT),
        (libc::EIO as u32, libc::EIO),
        (0, libc::EIO),
        (u32::MAX, libc::EIO),
    ] {
        let rig = rig();
        let Rig { agent, port, pool } = &rig;
        let request = batch(&[4096]);
        let slots = rig.slots(2);
        let seat = port.open(1, &request, &slots[..1], &unasked).unwrap();
        rig.begin(0, 1);
        thread::scope(|scope| {
            let waiter = waiting(scope, || port.wait(seat, 1, &live));
            rig.asleep(0);
            agent.set_state(FAULTED, error);
            assert_eq!(
                waiter.join().unwrap(),
                Err(Fault::Failed(code)),
                "errno {error}"
            );
        });
        assert_eq!((port.state(), port.ended()), (FAULTED, code));
        assert!(!port.lost(), "a fault of the server's is no loss");
        assert_eq!(port.look(seat), Err(Fault::Failed(code)));
        assert_eq!(port.open(2, &request, &slots[1..], &unasked), Err(code));
        assert_eq!(port.open_write(2, &write(1), &unasked), Err(code));
        assert_eq!(pool.free(), SLOTS as usize - 2);
        // Found at an OPEN, on a port that had nothing open.
        let rig = self::rig();
        let slots = rig.slots(1);
        rig.agent.set_state(FAULTED, error);
        assert_eq!(rig.port.open(1, &request, &slots, &unasked), Err(code));
        assert_eq!((rig.port.ended(), rig.port.lost()), (code, false));
        assert_eq!(rig.agent.pop(), Ok(None));
    }
}

/// A write's waits end with the region too, with EIO for a lane that lost
/// its transport and the fault's errno for one the Agent faulted, and a
/// port that ended keeps the slots it held.
#[test]
fn a_region_the_agent_let_go_fails_a_write() {
    for (state, error, code) in [
        (LOST, 0, libc::EIO),
        (LOST, libc::ENOTCONN as u32, libc::EIO),
        (FAILED, libc::EPROTO as u32, libc::EIO),
        (FAILED, 0, libc::EIO),
        (DETACHED, libc::ENOTCONN as u32, libc::EIO),
        (DETACHED, u32::MAX, libc::EIO),
        (FAULTED, libc::EPROTO as u32, libc::EPROTO),
        (FAULTED, 0, libc::EIO),
    ] {
        let rig = rig();
        let Rig { agent, port, pool } = &rig;
        let seat = port.open_write(1, &write(200 * PAYLOAD), &unasked).unwrap();
        let slots = rig.slots(WINDOW as usize + 2);
        for (sequence, &slot) in slots[..WINDOW as usize].iter().enumerate() {
            assert_eq!(
                port.feed(seat, sequence as u64, slot, pool, &unasked),
                Ok(true)
            );
        }
        thread::scope(|scope| {
            let past = slots[WINDOW as usize];
            let feeder = waiting(scope, move || port.feed(seat, WINDOW, past, pool, &live));
            rig.asleep(WRITER);
            agent.set_state(state, error);
            assert_eq!(feeder.join().unwrap(), Err(code), "state {state}");
        });
        let last = slots[WINDOW as usize + 1];
        assert_eq!(port.feed(seat, WINDOW, last, pool, &unasked), Err(code));
        assert_eq!(port.answer(seat, true, pool, &unasked), Err(code));
        assert_eq!(port.answer(seat, false, pool, &unasked), Err(code));
        assert_eq!(pool.free(), SLOTS as usize - slots.len(), "state {state}");
    }
}

/// A read's wait that passes its deadline, 10 s from its first slice,
/// gives up its request and no other: the port pushes the request's CANCEL
/// and waits for the Agent, which ends the request on the seat. The wait
/// returns ETIMEDOUT for the request, which is closed, and the port goes
/// on: the seat serves the next request, and the batch on the other seat
/// never noticed.
#[test]
fn a_read_that_passes_its_deadline_is_given_up_alone() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let request = batch(&[4096]);
    let slots = rig.slots(2);
    let seat = port.open(1, &request, &slots[..1], &unasked).unwrap();
    let other = port.open(2, &request, &slots[1..], &unasked).unwrap();
    rig.begin(0, 1);
    rig.begin(1, 2);
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            let _clock = arm(1000., 0.);
            port.wait(seat, 1, &lapsing())
        });
        rig.cancelled(0, 1);
        // Nothing ended the port while it waits for the Agent.
        assert_eq!(port.ended(), 0);
        agent.finish(0, libc::ECANCELED as u32, false, None);
        assert_eq!(waiter.join().unwrap(), Err(Fault::Failed(libc::ETIMEDOUT)));
    });
    assert_eq!(port.ended(), 0);
    // The request is closed, and its slot is its caller's again.
    assert_eq!(port.look(seat), Err(Fault::Failed(libc::EINVAL)));
    assert_eq!(port.close(seat), libc::EINVAL);
    assert_eq!(pool.free(), SLOTS as usize - 2);
    // The other batch ends as it would have.
    rig.set(1, Word::Ready, 1);
    agent.finish(1, 0, false, None);
    assert_eq!(port.wait(other, 1, &unasked), Ok(1));
    assert_eq!(port.close(other), 0);
    let next = port.open(3, &request, &slots[..1], &unasked).unwrap();
    rig.begin(0, 3);
    rig.set(0, Word::Ready, 1);
    assert_eq!(port.wait(next, 1, &unasked), Ok(1));

    // The wait for a read's end gives the read up the same way.
    agent.finish(0, 0, false, None);
    assert_eq!(port.close(next), 0);
    let seat = port.open(4, &request, &slots[..1], &unasked).unwrap();
    rig.begin(0, 4);
    rig.set(0, Word::Ready, 1);
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            let _clock = arm(1000., 0.);
            port.end(seat, &lapsing())
        });
        rig.cancelled(0, 4);
        agent.finish(0, libc::ECANCELED as u32, false, None);
        assert_eq!(waiter.join().unwrap(), Err(Fault::Failed(libc::ETIMEDOUT)));
    });
    assert_eq!(port.ended(), 0);
    assert!(port.open(5, &request, &slots[..1], &unasked).is_ok());
}

/// A read that ended by itself while its CANCEL waited in the ring ended as
/// it did: with every cell ready the wait has what it waited for, and the
/// read stays open for its caller to close; a refusal and a failure are the
/// request's own. The Agent drops a CANCEL for a request that ended.
#[test]
fn a_read_that_ends_before_its_cancel_is_taken_ends_as_it_did() {
    type End = (fn(&Rig), Result<u32, Fault>);
    let ends: [End; 3] = [
        (
            |rig| {
                rig.set(0, Word::Ready, 1);
                rig.agent.finish(0, 0, false, None);
            },
            Ok(1),
        ),
        (
            |rig| rig.agent.finish(0, libc::EACCES as u32, true, None),
            Err(Fault::Refused(libc::EACCES)),
        ),
        (
            |rig| rig.agent.finish(0, libc::EIO as u32, false, None),
            Err(Fault::Failed(libc::EIO)),
        ),
    ];
    for (end, expected) in ends {
        let rig = rig();
        let Rig { port, .. } = &rig;
        let request = batch(&[4096]);
        let slots = rig.slots(1);
        let seat = port.open(1, &request, &slots, &unasked).unwrap();
        rig.begin(0, 1);
        thread::scope(|scope| {
            let waiter = scope.spawn(|| {
                let _clock = arm(1000., 0.);
                port.wait(seat, 1, &lapsing())
            });
            // The request ended before the Agent took the descriptor,
            // which it then drops.
            rig.cancelled(0, 1);
            end(&rig);
            assert_eq!(waiter.join().unwrap(), expected);
        });
        assert_eq!(port.ended(), 0);
        if expected.is_ok() {
            assert_eq!(port.close(seat), 0);
        } else {
            assert_eq!(port.close(seat), libc::EINVAL);
        }
        assert!(port.open(2, &request, &slots, &unasked).is_ok());
    }
}

/// A write's wait that passes its deadline gives the write up: the port
/// pushes its CANCEL, the Agent ends the write on the seat, and the call
/// returns ETIMEDOUT with every slot the port held back in the pool, the
/// slot of a cell it could not feed among them. The port goes on. A write
/// whose FINAL landed before the Agent took the CANCEL has its answer.
#[test]
fn a_write_that_passes_its_deadline_is_given_up() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let seat = port.open_write(1, &write(300 * PAYLOAD), &unasked).unwrap();
    rig.begin(WRITER, 1);
    let slots = rig.slots(3);
    for (sequence, &slot) in slots.iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, pool, &unasked),
            Ok(true)
        );
    }
    assert_eq!(pool.free(), SLOTS as usize - 3);
    // The Agent has the runs the port fed, and took none of their cells.
    let request = agent.request(WRITER).unwrap();
    assert_eq!(rig.fed(&request, 1, 0), slots);
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            let _clock = arm(50., 0.);
            port.answer(seat, true, pool, &lapsing())
        });
        rig.cancelled(WRITER, 1);
        agent.finish(WRITER, libc::ECANCELED as u32, false, None);
        assert_eq!(waiter.join().unwrap(), Err(libc::ETIMEDOUT));
    });
    assert_eq!((port.ended(), pool.free()), (0, SLOTS as usize));
    assert_eq!(port.answer(seat, false, pool, &unasked), Err(libc::EINVAL));

    // A feed that waits for the Agent to take a window's cells.
    let seat = port.open_write(2, &write(300 * PAYLOAD), &unasked).unwrap();
    rig.begin(WRITER, 2);
    let slots = rig.slots(WINDOW as usize + 1);
    for sequence in 0..WINDOW {
        let slot = slots[sequence as usize];
        assert_eq!(port.feed(seat, sequence, slot, pool, &unasked), Ok(true));
    }
    thread::scope(|scope| {
        let past = slots[WINDOW as usize];
        let feeder = scope.spawn(move || {
            let _clock = arm(50., 0.);
            port.feed(seat, WINDOW, past, pool, &lapsing())
        });
        rig.asleep(WRITER);
        let request = agent.request(WRITER).unwrap();
        let mut fed = Vec::new();
        let start = Instant::now();
        // The FEEDs wait in the ring, and the CANCEL finds a place behind
        // them once the Agent took some. A push wakes no one here: a look
        // every nap.
        let cancel = loop {
            match agent.pop().unwrap() {
                Some(descriptor) if descriptor.operation == FEED_OPERATION => {
                    let run = agent.fed(WRITER, &request, descriptor.a, descriptor.b);
                    fed.extend(run.unwrap().iter().map(|slot| slot.index()));
                }
                Some(descriptor) => break descriptor,
                None => {
                    assert!(start.elapsed() < LONG, "no CANCEL for the write");
                    thread::sleep(NAP);
                }
            }
        };
        assert_eq!(
            (cancel.operation, cancel.seat, cancel.id),
            (CANCEL_OPERATION, WRITER as u32, 2)
        );
        // The runs that left name the write's cells in order. The cells of
        // a run that found no place in the ring never left.
        assert_eq!(fed, slots[..fed.len()]);
        agent.finish(WRITER, libc::ECANCELED as u32, false, None);
        assert_eq!(feeder.join().unwrap(), Err(libc::ETIMEDOUT));
    });
    assert_eq!((port.ended(), pool.free()), (0, SLOTS as usize));

    // The write's FINAL landed first: the Agent drops the CANCEL, and the
    // answer is the write's own.
    let seat = port.open_write(3, &write(PAYLOAD), &unasked).unwrap();
    rig.begin(WRITER, 3);
    let record = [7; RESPONSE];
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            let _clock = arm(50., 0.);
            port.answer(seat, true, pool, &lapsing())
        });
        rig.cancelled(WRITER, 3);
        agent.finish(WRITER, libc::ENOSPC as u32, false, Some(&record));
        let last = Answer::Final {
            status: libc::ENOSPC as u32,
            refused: false,
            response: Some(record),
        };
        assert_eq!(waiter.join().unwrap(), Ok(Some(last)));
    });
    assert_eq!((port.ended(), pool.free()), (0, SLOTS as usize));
    assert!(port.open_write(4, &write(PAYLOAD), &unasked).is_ok());
}

/// A read whose wait passes its deadline before the Agent has taken its
/// OPEN gives it up all the same: the CANCEL waits in the ring behind the
/// OPEN, and the Agent takes them in that order and ends the request.
#[test]
fn a_cancel_waits_behind_the_open_it_gives_up() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let request = batch(&[4096]);
    let slots = rig.slots(1);
    let seat = port.open(1, &request, &slots, &unasked).unwrap();
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            let _clock = arm(1000., 0.);
            port.wait(seat, 1, &lapsing())
        });
        // The Agent has not taken the OPEN yet: the CANCEL is behind it.
        rig.begin(0, 1);
        rig.cancelled(0, 1);
        agent.finish(0, libc::ECANCELED as u32, false, None);
        assert_eq!(waiter.join().unwrap(), Err(Fault::Failed(libc::ETIMEDOUT)));
    });
    assert_eq!(agent.pop(), Ok(None));
    assert_eq!((port.ended(), pool.free()), (0, SLOTS as usize - 1));
    assert_eq!(port.look(seat), Err(Fault::Failed(libc::EINVAL)));
}

/// A CANCEL the Agent does not answer ends the port: at the deadline of
/// the wait for its answer, with EIO, with its caller's errno once the
/// caller is no longer alive, and with the region's once the Agent let the
/// region go. The CANCEL is the one a wait's deadline pushes.
#[test]
fn a_cancel_the_agent_does_not_answer_ends_the_port() {
    let rig = rig();
    let Rig { port, pool, .. } = &rig;
    let slots = rig.slots(1);
    let seat = port.open(1, &batch(&[4096]), &slots, &unasked).unwrap();
    rig.begin(0, 1);
    let asked = Cell::new(0);
    let ask = || {
        asked.set(asked.get() + 1);
        0
    };
    {
        // Each read of the clock is half the deadline later: one at each
        // wait's start, one after each slice, and one at the push.
        let _clock = arm(1000., verbs::TIMEOUT / 2.);
        assert_eq!(port.wait(seat, 1, &ask), Err(Fault::Failed(libc::EIO)));
    }
    assert_eq!(asked.get(), 2, "one slice short of each deadline");
    rig.cancelled(0, 1);
    // The wait for the answer ended the port.
    assert_eq!(port.look(seat), Err(Fault::Failed(libc::EIO)));
    assert_eq!(
        port.open(2, &batch(&[4096]), &slots, &unasked),
        Err(libc::EIO)
    );
    assert_eq!(port.open_write(2, &write(1), &unasked), Err(libc::EIO));
    assert_eq!(pool.free(), SLOTS as usize - 1);

    // A write's waits have the same deadlines.
    let rig = self::rig();
    let Rig { port, pool, .. } = &rig;
    let seat = port.open_write(1, &write(1), &unasked).unwrap();
    rig.begin(WRITER, 1);
    asked.set(0);
    {
        let _clock = arm(50., verbs::TIMEOUT / 2.);
        assert_eq!(port.answer(seat, true, pool, &ask), Err(libc::EIO));
    }
    assert_eq!(asked.get(), 2);
    rig.cancelled(WRITER, 1);
    assert_eq!(port.answer(seat, false, pool, &unasked), Err(libc::EIO));

    // A caller that is no longer alive, and a region the Agent let go.
    for lost in [false, true] {
        let rig = self::rig();
        let Rig { agent, port, .. } = &rig;
        let slots = rig.slots(1);
        let seat = port.open(1, &batch(&[4096]), &slots, &unasked).unwrap();
        rig.begin(0, 1);
        // A lost region ends the port with EIO, whatever the Agent's
        // errno for the link.
        let code = if lost { libc::EIO } else { libc::ESHUTDOWN };
        thread::scope(|scope| {
            let giver = scope.spawn(move || {
                let _clock = arm(1000., 0.);
                let asked = Cell::new(0);
                // The first slice of the wait passes its deadline; the
                // second is the wait for the Agent's answer.
                let dying = || {
                    asked.set(asked.get() + 1);
                    if asked.get() == 1 {
                        return lapsing()();
                    }
                    if lost { 0 } else { code }
                };
                port.wait(seat, 1, &dying)
            });
            rig.cancelled(0, 1);
            if lost {
                rig.asleep(0);
                agent.set_state(LOST, libc::ENETDOWN as u32);
                agent.signal(0);
            }
            assert_eq!(
                giver.join().unwrap(),
                Err(Fault::Failed(code)),
                "lost {lost}"
            );
        });
        assert_eq!(port.ended(), code);
        assert_eq!(port.look(seat), Err(Fault::Failed(code)));
    }
}

/// A write of 60 cells that the server refused once the extension had fed
/// 41 of them, as request 1 on a new rig: the write is closed, and the
/// ring is full of FEEDs of cells the Agent never took. The port's own
/// FEEDs leave two places of the ring free, so two pushes of the test's
/// own fill it. The rig, and two slots for a later request.
fn stale() -> (Rig, Vec<u16>) {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let request = write(60 * PAYLOAD);
    let writing = port.open_write(1, &request, &unasked).unwrap();
    let slots = rig.slots(43);
    let feed = |cells: std::ops::Range<usize>| {
        for sequence in cells {
            let fed = port.feed(writing, sequence as u64, slots[sequence], pool, &unasked);
            assert_eq!(fed, Ok(true));
        }
    };
    // The OPEN and a FEED for each of 29 cells leave two places of the
    // ring free; the port keeps the rest for its next FEED.
    feed(0..40);
    rig.begin(WRITER, 1);
    // The place of the OPEN goes to the FEED of the cells kept.
    feed(40..41);
    agent.finish(WRITER, libc::EROFS as u32, true, None);
    assert!(matches!(
        port.answer(writing, false, pool, &unasked),
        Ok(Some(Answer::Final { refused: true, .. }))
    ));
    assert_eq!(
        pool.free(),
        SLOTS as usize - 2,
        "the write's slots are back"
    );
    // Two more FEEDs of the write that ended take the places its own left
    // free.
    for sequence in 41..43 {
        let run = Descriptor {
            operation: FEED_OPERATION,
            seat: WRITER as u32,
            id: 1,
            a: sequence,
            b: 1,
        };
        assert_eq!(port.region().push(run), Ok(()));
    }
    (rig, slots[41..].to_vec())
}

/// A write that ended early leaves the FEEDs of the cells the Agent never
/// took in the ring. An OPEN that finds the ring full waits for a place in
/// it, and has one once the Agent dropped a FEED: the request opens behind
/// the FEEDs that are left.
#[test]
fn an_open_waits_for_a_place_in_a_ring_of_stale_feeds() {
    for writes in [false, true] {
        let (rig, slots) = stale();
        let Rig { agent, port, pool } = &rig;
        let request = batch(&[4096]);
        let later = write(PAYLOAD);
        let (waited, waits) = std::sync::mpsc::channel();
        let asked = AtomicU32::new(0);
        // The first slice that ends with the ring still full says that the
        // OPEN waits.
        let ask = || {
            if asked.fetch_add(1, Ordering::SeqCst) == 0 {
                waited.send(()).unwrap();
            }
            0
        };
        let seat = thread::scope(|scope| {
            let opener = waiting(scope, || {
                if writes {
                    port.open_write(2, &later, &ask)
                } else {
                    port.open(2, &request, &slots[..1], &ask)
                }
            });
            waits.recv_timeout(LONG).expect("an OPEN that waits");
            assert_eq!(pool.free(), SLOTS as usize - 2);
            // The Agent drops the oldest FEED.
            let dropped = agent.pop().unwrap().unwrap();
            assert_eq!(
                (dropped.operation, dropped.id, dropped.a, dropped.b),
                (FEED_OPERATION, 1, 0, 1)
            );
            opener.join().unwrap().unwrap()
        });
        assert_eq!((seat.id(), port.ended()), (2, 0));
        // The wait asked after each slice that brought no place: one, and
        // one more for each slice the Agent's thread took to get here.
        assert!(asked.load(Ordering::SeqCst) >= 1);
        // The other stale FEEDs are ahead of the OPEN: one for each of the
        // cells 1 to 28, one for the cells the port had kept, and the two
        // that filled the ring.
        let runs = (1..29)
            .map(|cell| (cell, 1))
            .chain([(29, 12), (41, 1), (42, 1)]);
        for run in runs {
            let feed = agent.pop().unwrap().unwrap();
            assert_eq!((feed.operation, feed.id), (FEED_OPERATION, 1));
            assert_eq!((feed.a, feed.b), run);
        }
        if writes {
            assert_eq!(rig.begin(WRITER, 2), later);
        } else {
            assert_eq!(rig.admit(0, 2), (request, slots[..1].to_vec()));
        }
        assert_eq!(agent.pop(), Ok(None));
    }
}

/// An OPEN's wait for a place in the ring is a wait of the port: it ends
/// at the deadline, 10 s from its first slice, with EIO, and with its
/// caller's errno when the caller is no longer alive. Either ends the
/// port, and nothing was opened.
#[test]
fn an_open_gives_up_on_a_ring_that_stays_full() {
    let asked = Cell::new(0);
    let ask = || {
        asked.set(asked.get() + 1);
        0
    };
    let gone = || libc::ECANCELED;
    let request = batch(&[4096]);
    for writes in [false, true] {
        // Each read of the clock is half the deadline later: one before
        // the push that finds the ring full, one at the wait's start, and
        // one after each slice.
        let (rig, slots) = stale();
        let Rig { agent, port, pool } = &rig;
        asked.set(0);
        {
            let _clock = arm(1000., verbs::TIMEOUT / 2.);
            let opened = if writes {
                port.open_write(2, &write(1), &ask)
            } else {
                port.open(2, &request, &slots[..1], &ask)
            };
            assert_eq!(opened, Err(libc::EIO));
        }
        assert_eq!(asked.get(), 1, "one slice short of the deadline");
        // The wait ended the port, and pushed nothing.
        assert_eq!(port.ended(), libc::EIO);
        assert_eq!(
            port.open(3, &request, &slots[..1], &unasked),
            Err(libc::EIO)
        );
        assert_eq!(port.open_write(3, &write(1), &unasked), Err(libc::EIO));
        let mut ring = 0;
        while let Some(feed) = agent.pop().unwrap() {
            assert_eq!((feed.operation, feed.id), (FEED_OPERATION, 1));
            ring += 1;
        }
        assert_eq!((ring, pool.free()), (32, SLOTS as usize - 2));

        // A caller that is not alive ends the wait after its first slice.
        let (rig, slots) = stale();
        let Rig { agent, port, .. } = &rig;
        let opened = if writes {
            port.open_write(2, &write(1), &gone)
        } else {
            port.open(2, &request, &slots[..1], &gone)
        };
        assert_eq!(opened, Err(libc::ECANCELED));
        assert_eq!(port.ended(), libc::ECANCELED);
        // A place that comes later is no longer waited for.
        assert!(agent.pop().unwrap().is_some());
        assert_eq!(
            port.open(3, &request, &slots[..1], &unasked),
            Err(libc::ECANCELED)
        );
    }
}

/// A caller that is no longer alive ends its wait with its own errno, and
/// the port with it.
#[test]
fn a_wait_ends_when_its_caller_is_not_alive() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let slots = rig.slots(2);
    let seat = port
        .open(1, &batch(&[4096]), &slots[..1], &unasked)
        .unwrap();
    rig.begin(0, 1);
    let asked = Cell::new(0);
    let stopped = || {
        asked.set(asked.get() + 1);
        if asked.get() < 2 { 0 } else { libc::ECANCELED }
    };
    assert_eq!(
        port.wait(seat, 1, &stopped),
        Err(Fault::Failed(libc::ECANCELED))
    );
    assert_eq!(asked.get(), 2, "once after each slice");
    // The cells that come later are no longer waited for.
    agent.set(0, Word::Ready, 1);
    agent.finish(0, 0, false, None);
    assert_eq!(port.look(seat), Err(Fault::Failed(libc::ECANCELED)));
    assert_eq!(port.close(seat), libc::ECANCELED);

    // A feed and an answer ask the same way.
    let rig = self::rig();
    let Rig {
        port, pool: other, ..
    } = &rig;
    let seat = port.open_write(1, &write(200 * PAYLOAD), &unasked).unwrap();
    let cells = rig.slots(WINDOW as usize + 1);
    for (sequence, &slot) in cells[..WINDOW as usize].iter().enumerate() {
        assert_eq!(
            port.feed(seat, sequence as u64, slot, other, &unasked),
            Ok(true)
        );
    }
    let gone = || libc::ESHUTDOWN;
    let past = cells[WINDOW as usize];
    assert_eq!(
        port.feed(seat, WINDOW, past, other, &gone),
        Err(libc::ESHUTDOWN)
    );
    assert_eq!(port.answer(seat, true, other, &gone), Err(libc::ESHUTDOWN));
    assert_eq!(other.free(), SLOTS as usize - cells.len());
    assert_eq!(pool.free(), SLOTS as usize - 2);
}

/// The port is quiet before its first push and once it pushed nothing for
/// longer than the doorbell interval with no request open.
#[test]
fn is_quiet_past_the_doorbell_interval() {
    let rig = rig();
    let Rig { agent, port, pool } = &rig;
    let _clock = arm(100., 0.);
    let set = |now: f64| CLOCK.set((now, 0.));
    assert!(port.quiet(), "before the first push");
    let seat = port.open_write(1, &write(PAYLOAD), &unasked).unwrap();
    set(200.);
    assert!(!port.quiet(), "a request is open");
    // The latest push counts, a FEED as an OPEN.
    let slots = rig.slots(2);
    assert_eq!(port.feed(seat, 0, slots[0], pool, &unasked), Ok(true));
    set(300.);
    assert_eq!(port.feed(seat, 1, slots[1], pool, &unasked), Ok(true));
    rig.begin(WRITER, 1);
    agent.finish(WRITER, libc::EIO as u32, true, None);
    set(300.25);
    assert!(port.answer(seat, false, pool, &unasked).unwrap().is_some());
    assert!(!port.quiet(), "250 ms after the push");
    set(300. + DOORBELL);
    assert!(!port.quiet(), "at the interval");
    set(300.501);
    assert!(port.quiet(), "past the interval");
}

/// The extension trusts the Agent, and still follows no word that no
/// request of the port can have: the port ends with EPROTO.
#[test]
fn ends_on_words_no_request_can_have() {
    let read_of = |script: &dyn Fn(&Region)| {
        let rig = rig();
        let seat = rig
            .port
            .open(1, &batch(&[4096, 4096]), &rig.slots(2), &unasked)
            .unwrap();
        rig.begin(0, 1);
        script(&rig.agent);
        let fault = Err(Fault::Failed(libc::EPROTO));
        assert_eq!(rig.port.wait(seat, 2, &unasked), fault);
        assert_eq!(rig.port.look(seat), fault, "the port ended");
    };
    // More cells ready than the request has.
    read_of(&|agent| agent.set(0, Word::Ready, 3));
    // A read that ended well without all its cells.
    read_of(&|agent| {
        agent.set(0, Word::Ready, 1);
        agent.finish(0, 0, false, None);
    });
    // A refusal with no errno.
    read_of(&|agent| agent.finish(0, 0, true, None));

    let write_of = |script: &dyn Fn(&Region)| {
        let rig = rig();
        let Rig { agent, port, pool } = &rig;
        let seat = port.open_write(1, &write(8 * PAYLOAD), &unasked).unwrap();
        rig.begin(WRITER, 1);
        let slots = rig.slots(3);
        for (sequence, &slot) in slots[..2].iter().enumerate() {
            assert_eq!(
                port.feed(seat, sequence as u64, slot, pool, &unasked),
                Ok(true)
            );
        }
        script(agent);
        assert_eq!(
            port.feed(seat, 2, slots[2], pool, &unasked),
            Err(libc::EPROTO)
        );
        assert_eq!(port.answer(seat, false, pool, &unasked), Err(libc::EPROTO));
        assert_eq!(pool.free(), SLOTS as usize - 3, "the port ended");
    };
    // A cell taken that was never fed.
    write_of(&|agent| agent.set(WRITER, Word::Taken, 3));
    // A retry from a cell the server never saw.
    write_of(&|agent| {
        agent.set(WRITER, Word::Rewind, 2);
        agent.set(WRITER, Word::Pass, 1);
    });
}

/// A read whose cells are all ready has not ended before the Agent says so:
/// `end` waits for that, then frees the seat, and reports a refusal, a
/// failure and a port that ended as a wait does. `ended` is zero until a
/// call returned what ended the port.
#[test]
fn a_read_whose_cells_are_ready_waits_for_its_end() {
    let rig = rig();
    let Rig { agent, port, .. } = &rig;
    let request = batch(&[4096, 4096]);
    let slots = rig.slots(2);
    let seat = port.open(1, &request, &slots, &unasked).unwrap();
    rig.begin(0, 1);
    rig.set(0, Word::Ready, 2);
    assert_eq!(port.wait(seat, 2, &unasked), Ok(2));
    thread::scope(|scope| {
        let owner = waiting(scope, || port.end(seat, &live));
        rig.asleep(0);
        agent.finish(0, 0, false, None);
        assert_eq!(owner.join().unwrap(), Ok(()));
    });
    assert_eq!(port.close(seat), libc::EINVAL, "the read is closed");
    assert_eq!(port.end(seat, &unasked), Err(Fault::Failed(libc::EINVAL)));
    // An end that is already there needs no wait.
    let done = port.open(2, &request, &slots, &unasked).unwrap();
    rig.begin(0, 2);
    agent.set(0, Word::Ready, 2);
    agent.finish(0, 0, false, None);
    assert_eq!(port.end(done, &unasked), Ok(()));
    let refused = port.open(3, &request, &slots, &unasked).unwrap();
    rig.begin(0, 3);
    agent.finish(0, libc::EACCES as u32, true, None);
    assert_eq!(
        port.end(refused, &unasked),
        Err(Fault::Refused(libc::EACCES))
    );
    let failed = port.open(4, &request, &slots, &unasked).unwrap();
    rig.begin(0, 4);
    agent.finish(0, libc::EIO as u32, false, None);
    assert_eq!(port.end(failed, &unasked), Err(Fault::Failed(libc::EIO)));
    assert_eq!(
        port.ended(),
        0,
        "a request that ended is not the port's end"
    );
    let last = port.open(5, &request, &slots, &unasked).unwrap();
    rig.begin(0, 5);
    agent.set_state(LOST, libc::ENETDOWN as u32);
    assert_eq!(port.end(last, &unasked), Err(Fault::Failed(libc::EIO)));
    assert_eq!(port.ended(), libc::EIO);
}

/// A lane's handshake waits for the Agent to bind its channel: `attached`
/// returns once the region reads attached, with no wait when it already
/// does, and fails with the errno the Agent stored for a region it failed,
/// lost, faulted or let go, which says why no channel is bound, or with
/// ETIMEDOUT past its deadline. A failure ends the port, with what a
/// request on it would fail with: EIO, or a fault's errno.
#[test]
fn a_port_waits_until_its_region_reads_attached() {
    let far = || queue::monotonic() + LONG.as_secs_f64();
    // Bound already: no wait, and the port goes on.
    let rig = rig();
    assert_eq!(rig.port.attached(queue::monotonic()), Ok(()));
    assert_eq!((rig.port.ended(), rig.port.channel()), (0, CHANNEL));
    // Bound while the handshake sleeps on the region.
    let rig = pending();
    thread::scope(|scope| {
        let waiter = scope.spawn(|| rig.port.attached(far()));
        rig.asleep(0);
        rig.agent.set_channel(CHANNEL);
        rig.agent.set_state(ATTACHED, 0);
        assert_eq!(waiter.join().unwrap(), Ok(()));
    });
    assert_eq!((rig.port.ended(), rig.port.channel()), (0, CHANNEL));
    // A region the Agent ends while the handshake sleeps, with its errno,
    // or with the state's own when the Agent named none.
    for (state, error, expected, ended) in [
        (FAILED, libc::ESTALE, libc::ESTALE, libc::EIO),
        (FAILED, 0, libc::EIO, libc::EIO),
        (LOST, libc::ENOTCONN, libc::ENOTCONN, libc::EIO),
        (LOST, 0, libc::ECONNRESET, libc::EIO),
        (DETACHED, 0, libc::EIO, libc::EIO),
        (FAULTED, libc::EPROTO, libc::EPROTO, libc::EPROTO),
    ] {
        let rig = pending();
        thread::scope(|scope| {
            let waiter = scope.spawn(|| rig.port.attached(far()));
            rig.asleep(0);
            rig.agent.set_state(state, error as u32);
            assert_eq!(waiter.join().unwrap(), Err(expected));
        });
        assert_eq!(rig.port.ended(), ended);
        // The Agent's word on the region stays, and so does the answer.
        assert_eq!(rig.port.attached(far()), Err(expected));
        // A request on the port fails with what ended it.
        let slots = rig.slots(1);
        let opened = rig.port.open(1, &batch(&[4096]), &slots, &unasked);
        assert_eq!(opened, Err(ended), "state {state}");
    }
    // A region nobody binds: the deadline, which ends the port too.
    let rig = pending();
    assert_eq!(rig.port.attached(queue::monotonic()), Err(libc::ETIMEDOUT));
    assert_eq!(rig.port.ended(), libc::ETIMEDOUT);
    // A deadline ahead: the handshake sleeps on the region and looks at its
    // clock again until the clock reads the deadline. This thread's fake
    // clock moves on by a quarter of a second at each read.
    let rig = pending();
    let _clock = arm(100., 0.25);
    assert_eq!(rig.port.attached(101.), Err(libc::ETIMEDOUT));
    let (now, _) = CLOCK.get();
    assert!(
        now >= 101.,
        "the handshake gave up at {now}, before its deadline"
    );
    assert_eq!(rig.port.ended(), libc::ETIMEDOUT);
}

/// A port reads no cell before it mapped its link's slab, and none the
/// Agent handed over nothing for. It keeps the end of the Agent's pipe that
/// came with the slab for as long as it maps the slab: the Agent's end
/// reads the end of its stream only once the port is gone. A descriptor of
/// an object too short for a slot is refused, and its pipe's end closed.
#[test]
fn a_port_keeps_the_pipes_end_while_it_maps_its_links_slab() {
    use crate::child_process::await_end;
    use std::os::fd::{AsRawFd, OwnedFd};
    // What a read of the Agent's end finds, without waiting: -1 while the
    // other end is open, 0 at the end of the stream.
    let read = |end: &OwnedFd| {
        let mut byte = 0_u8;
        // SAFETY: a live descriptor that does not block, and one byte.
        unsafe { libc::read(end.as_raw_fd(), (&raw mut byte).cast(), 1) }
    };
    let Rig {
        mut port, agent, ..
    } = pending();
    assert_eq!(port.cell(0), None);

    let short = crate::slab::Slab::create(SLOT / 2).unwrap();
    let (let_go, held) = crate::link_client::pipe().unwrap();
    let descriptor = short.descriptor().try_clone_to_owned().unwrap();
    assert_eq!(port.take_slab(descriptor, held), Err(libc::EPROTO));
    // Each end of stream comes after a wait only while a child that is
    // mid-spawn holds a copy of the pipe's write end.
    await_end(&let_go, "the refused slab's pipe");
    assert_eq!(read(&let_go), 0);

    let link = crate::slab::Slab::create(4 * SLOT).unwrap();
    let (let_go, held) = crate::link_client::pipe().unwrap();
    let descriptor = link.descriptor().try_clone_to_owned().unwrap();
    assert_eq!(port.take_slab(descriptor, held), Ok(()));
    assert_eq!(read(&let_go), -1);
    // Mapped, and nothing handed over yet.
    assert_eq!(port.cell(0), None);
    // The Agent's own end of the region, and the link's slab, change
    // nothing of that.
    drop((agent, link));
    assert_eq!(read(&let_go), -1);
    drop(port);
    await_end(&let_go, "the mapped slab's pipe");
    assert_eq!(read(&let_go), 0);
}

#[test]
fn open_accepts_highest_region_slot_and_rejects_its_duplicate() {
    let max_slots = region::TLRegionSlots as u16;
    let last = max_slots - 1;
    let name = Name::new();
    let agent = Region::create(&name.0, max_slots, SLOT).unwrap();
    let port = Port::map(&name.0, agent.bytes()).unwrap();
    agent.set_channel(CHANNEL);
    agent.set_state(ATTACHED, 0);
    let two = read(2 * PAYLOAD);
    assert_eq!(
        port.open(1, &two, &[last, last], &unasked),
        Err(libc::EINVAL)
    );
    assert_eq!(
        port.open(1, &two, &[0, max_slots], &unasked),
        Err(libc::EINVAL)
    );
    let seat = port.open(1, &two, &[0, last], &unasked).unwrap();
    let open = agent.pop().unwrap().unwrap();
    assert_eq!((open.seat as usize, open.id), (seat.index, 1));
    let decoded = agent.request(seat.index).unwrap();
    let landed = agent.landing(seat.index, &decoded, open.a).unwrap();
    let indices: Vec<u16> = landed.iter().map(|s| s.index()).collect();
    assert_eq!(indices, vec![0, last]);
}
