//! What the extension's operations borrow, on one thread: the doorbell
//! ahead of an OPEN, against the region's Agent side and a fake clock
//! (port_rig.rs), and the liveness a wait asks for, against a made-up
//! control (control_hooks).
use super::*;
use crate::{
    cells::{
        port::Fault,
        port_rig::{self, DOORBELLS, LOST, Rig, WRITER},
    },
    control,
    control_hooks::{self, Peer},
    fence::Fence,
    region::{self, Word},
};
use std::{
    ptr,
    sync::atomic::{AtomicBool, Ordering},
};

fn batch() -> cell::Request {
    let mut request = cell::Request {
        operation: protocol::TLShareCellOperationBatch,
        count: 1,
        ..Default::default()
    };
    request.entries[0] = protocol::ReadBatchEntry {
        handle: 7,
        offset: 4096,
        length: 4096,
    };
    request
}
fn write() -> cell::Request {
    cell::Request {
        operation: protocol::TLShareCellOperationWrite,
        count: 1,
        handle: 7,
        length: 1,
        ..Default::default()
    }
}

/// The first OPEN of a port rings, and so does one on a port that pushed
/// nothing for longer than the doorbell interval with no request open. A
/// request opened beside another never rings, however late.
#[test]
fn rings_before_an_open_on_a_quiet_port() {
    let rig = Rig::new(8);
    let _clock = port_rig::freeze(100.);
    let mut slots = [0; 4];
    assert!(rig.pool.take(&mut slots));
    // The Agent serves the one cell of the batch on `seat` and ends it.
    let serve = |seat: usize, id: u64| {
        rig.admit(seat, id);
        rig.agent.set(seat, Word::Ready, 1);
        rig.agent.finish(seat, 0, false, None);
    };
    rig.lend(|io| {
        assert!(io.sound());
        let first = io.open(1, &batch(), &slots[..1]).unwrap();
        assert_eq!(port_rig::rung(), [DOORBELLS + 1], "the port's first OPEN");
        // A batch behind it finds the Agent and the server awake.
        port_rig::set_clock(200.);
        let second = io.open(2, &batch(), &slots[1..2]).unwrap();
        assert_eq!(port_rig::rung().len(), 1, "an OPEN beside another");
        serve(0, 1);
        serve(1, 2);
        assert_eq!(io.port.end(first, io.live), Ok(()));
        assert_eq!(io.port.end(second, io.live), Ok(()));
        // The port pushed at 200: within the interval nothing rings.
        port_rig::set_clock(200.5);
        let third = io.open(3, &batch(), &slots[..1]).unwrap();
        assert_eq!(port_rig::rung().len(), 1, "at the interval");
        serve(0, 3);
        assert_eq!(io.port.end(third, io.live), Ok(()));
        // Past it the next OPEN rings, a write's as a read's, each with an
        // ID of its own.
        port_rig::set_clock(201.001);
        let fourth = io.open(4, &batch(), &slots[..1]).unwrap();
        assert_eq!(port_rig::rung(), [DOORBELLS + 1, DOORBELLS + 2]);
        serve(0, 4);
        assert_eq!(io.port.end(fourth, io.live), Ok(()));
        port_rig::set_clock(300.);
        let writing = io.open_write(5, &write()).unwrap();
        assert_eq!(
            port_rig::rung(),
            [DOORBELLS + 1, DOORBELLS + 2, DOORBELLS + 3]
        );
        rig.admit(WRITER, 5);
        rig.agent.finish(WRITER, libc::EROFS as u32, true, None);
        assert!(matches!(
            io.port.answer(writing, false, io.pool, io.live),
            Ok(Some(_))
        ));
    });
    rig.pool.give(&slots);
    assert_eq!(rig.out(), 0);
}

/// A ring that fails opens nothing: its error is the call's. Neither does a
/// port the Agent bound no channel to, or one that ended, and neither
/// rings. A lane the Agent lost fails a request that opens after the loss
/// with EIO, as it fails one that was open, whatever errno the Agent
/// stored for the link.
#[test]
fn a_failed_ring_opens_nothing() {
    let rig = Rig::new(8);
    let _clock = port_rig::freeze(100.);
    let mut slots = [0; 1];
    assert!(rig.pool.take(&mut slots));
    rig.lend(|io| {
        port_rig::deafen(libc::EPIPE);
        assert_eq!(io.open(1, &batch(), &slots), Err(libc::EPIPE));
        assert_eq!(io.open_write(1, &write()), Err(libc::EPIPE));
        assert_eq!(rig.agent.pop(), Ok(None));
        assert_eq!(port_rig::rung(), [0; 0]);
        // The control carries the next ring, and the request opens.
        port_rig::deafen(0);
        let seat = io.open(1, &batch(), &slots).unwrap();
        assert_eq!(port_rig::rung(), [DOORBELLS + 3]);
        rig.admit(0, 1);
        // The Agent lost the lane: the port ends at the next call.
        rig.agent.set_state(LOST, libc::ENETDOWN as u32);
        assert_eq!(io.port.look(seat), Err(Fault::Failed(libc::EIO)));
        assert_eq!(io.port.ended(), libc::EIO);
        port_rig::set_clock(900.);
        assert_eq!(io.open(2, &batch(), &slots), Err(libc::EIO));
        assert_eq!(io.open_write(2, &write()), Err(libc::EIO));
        assert_eq!(port_rig::rung().len(), 1, "a port that ended rings nothing");
        // A port that ended keeps its requests' slots out of the pool.
        io.give(&slots);
        assert_eq!(rig.out(), 1);
    });

    // A link the Agent lost while the lane had nothing open, retired with
    // the errno of a fenced link: the lane's next request finds it at its
    // OPEN, quiet as the port is, and fails as a request open at the loss
    // does. ENOTCONN stays a region no channel is bound to.
    let rig = Rig::new(8);
    rig.lend(|io| {
        rig.agent.set_state(LOST, libc::ENOTCONN as u32);
        assert_eq!(io.open(1, &batch(), &slots), Err(libc::EIO));
        assert_eq!((io.port.ended(), io.port.lost()), (libc::EIO, true));
        assert_eq!(io.open_write(2, &write()), Err(libc::EIO));
        assert_eq!(rig.agent.pop(), Ok(None));
    });

    // A channel the Agent closed for a fault of the server's: a read's
    // OPEN fails with EIO, as its waits do, and a write is handed the
    // fault's errno. The lane has not lost its transport.
    let rig = Rig::new(8);
    rig.lend(|io| {
        let faulted = region::TLRegionStateFaulted;
        rig.agent.set_state(faulted, libc::EPROTO as u32);
        assert_eq!(io.open(1, &batch(), &slots), Err(libc::EIO));
        assert_eq!((io.port.ended(), io.port.lost()), (libc::EPROTO, false));
        assert_eq!(io.open_write(2, &write()), Err(libc::EPROTO));
        assert_eq!(rig.agent.pop(), Ok(None));
    });

    let rig = Rig::new(8);
    rig.agent.set_state(region::TLRegionStatePending, 0);
    rig.lend(|io| {
        assert_eq!(io.open(1, &batch(), &slots), Err(libc::ENOTCONN));
        assert_eq!(io.open_write(1, &write()), Err(libc::ENOTCONN));
        assert_eq!(port_rig::rung(), [0; 0], "no channel, no ring");
        // A request that never opened gives its slots back.
        let mut taken = [0; 2];
        assert!(rig.pool.take(&mut taken));
        io.give(&taken);
        assert_eq!(rig.out(), 0);
    });
}

/// A write that ended early leaves the FEEDs of the cells the Agent never
/// took in the ring. The port's own FEEDs leave two places of the ring
/// free, so the ring here is filled by pushes of the test's own. An
/// operation's OPEN that finds the ring full waits in the port (port.rs,
/// whose tests hold the wait itself), which asks the lane's liveness: a
/// lane that ended ends the wait and the port, with nothing opened and no
/// doorbell rung for it.
#[test]
fn an_open_that_waits_for_a_place_asks_the_lanes_liveness() {
    let rig = Rig::new(64);
    let _clock = port_rig::freeze(100.);
    let mut slots = [0; 43];
    assert!(rig.pool.take(&mut slots));
    let long = cell::Request {
        length: 60 * port_rig::PAYLOAD as u64,
        ..write()
    };
    rig.lend(|io| {
        let writing = io.open_write(1, &long).unwrap();
        let feed = |cells: std::ops::Range<usize>| {
            for sequence in cells {
                let fed = io
                    .port
                    .feed(writing, sequence as u64, slots[sequence], io.pool, io.live);
                assert_eq!(fed, Ok(true));
            }
        };
        // The OPEN and a FEED for each of 29 cells leave two places of
        // the ring free; the port keeps the rest for its next FEED.
        feed(0..40);
        rig.admit(WRITER, 1);
        // The place of the OPEN goes to the FEED of the cells kept.
        feed(40..41);
        rig.agent.finish(WRITER, libc::EROFS as u32, true, None);
        assert!(matches!(
            io.port.answer(writing, false, io.pool, io.live),
            Ok(Some(_))
        ));
        assert_eq!(rig.out(), 2, "the refused write's slots are back");
        // Two more FEEDs of the write that ended take the places its own
        // left free.
        let raw = io.port.region();
        for sequence in 41..43 {
            let run = region::Descriptor {
                operation: region::TLRegionOperationFeed,
                seat: WRITER as u32,
                id: 1,
                a: sequence,
                b: 1,
            };
            assert_eq!(raw.push(run), Ok(()));
        }
        assert_eq!(port_rig::rung(), [DOORBELLS + 1]);
        // The lane ends while the OPEN waits for a place.
        rig.dead.store(libc::ECANCELED, Ordering::Relaxed);
        // A read's OPEN on a port that ended fails with EIO, as its waits
        // do; a write is handed what ended the port.
        let request = batch();
        assert_eq!(io.open(2, &request, &slots[41..42]), Err(libc::EIO));
        assert_eq!(io.port.ended(), libc::ECANCELED);
        assert_eq!(io.open_write(2, &long), Err(libc::ECANCELED));
        assert_eq!(port_rig::rung().len(), 1);
        // Nothing but the write's FEEDs is in the ring.
        let mut ring = 0;
        while let Some(feed) = rig.agent.pop().unwrap() {
            let stale = (region::TLRegionOperationFeed, 1);
            assert_eq!((feed.operation, feed.id), stale);
            ring += 1;
        }
        assert_eq!(ring, 32);
    });
    // The request that never opened keeps no slot.
    rig.pool.give(&slots[41..]);
    assert_eq!(rig.out(), 0);
}

/// A pool that is not over the port's slab is no operation's.
#[test]
fn a_pool_of_another_slab_is_unsound() {
    let rig = Rig::new(8);
    let mut slab = vec![0_u8; 2 * port_rig::SLOT];
    let other = Pool::new(slab.as_mut_ptr(), slab.len(), port_rig::SLOT, 2).unwrap();
    // The same slab in slots of another length.
    let short = Pool::new(rig.port.slab(), 8 * port_rig::SLOT, port_rig::CELL, 8).unwrap();
    rig.lend(|io| {
        for pool in [&other, &short] {
            let lent = Io {
                port: io.port,
                pool,
                control: io.control,
                doorbell: io.doorbell,
                live: io.live,
            };
            assert!(!lent.sound());
        }
        assert!(io.sound());
    });
}

thread_local! {
    /// What a poll of this thread's made-up control finds: how many
    /// descriptors are ready, and the events.
    static FOUND: Cell<(c_int, c_int)> = const { Cell::new((0, 0)) };
}
fn transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    Err(libc::ENOTSUP)
}
fn probe(writing: bool, timeout: c_int) -> Result<(c_int, c_int), c_int> {
    if writing || timeout != 0 {
        return Err(libc::ENOTSUP);
    }
    Ok(FOUND.get())
}
fn duplicate() -> Result<c_int, c_int> {
    Err(libc::ENOTSUP)
}

/// A wait's liveness checks the reader's stop, the lane's fence and the
/// control, which can end or carry bytes nobody asked for.
#[test]
fn liveness_is_the_stop_the_fence_and_the_control() {
    let peer = Peer {
        transfer,
        poll: probe,
        duplicate,
    };
    let control = control::create(control_hooks::open(peer)).unwrap();
    let stop = AtomicBool::new(false);
    let fence = Fence::new();
    let context = verbs::Context {
        native: ptr::null_mut(),
        send: ptr::null_mut(),
        receive: ptr::null_mut(),
        slab: ptr::null_mut(),
        data: 0,
        slab_bytes: 0,
        slot: 0,
        stop: &raw const stop,
        control: ptr::from_ref(control.as_ref()),
        fence: &raw const fence,
    };
    FOUND.set((0, 0));
    // SAFETY: the stop flag, the control and the fence outlive the closure.
    let live = unsafe { liveness(&context) };
    assert_eq!((live(), live()), (0, 0));
    stop.store(true, Ordering::Release);
    assert_eq!(live(), libc::EIO, "a reader that stopped");
    stop.store(false, Ordering::Release);
    fence.set();
    assert_eq!(live(), libc::EIO, "a fenced lane");
    fence.clear();
    assert_eq!(live(), 0);
    FOUND.set((1, c_int::from(libc::POLLIN)));
    assert_eq!(live(), libc::EPROTO, "bytes nobody asked for");
    assert!(!fence.is_set() && !control.transport_failed());
    // A control that ended gets one more slice, then is transport loss.
    FOUND.set((1, c_int::from(libc::POLLIN | libc::POLLHUP)));
    assert_eq!(live(), 0);
    assert!(!fence.is_set());
    assert_eq!(live(), libc::ECONNRESET);
    assert!(fence.is_set() && control.transport_failed());
    assert_eq!(live(), libc::EIO, "the lane is fenced");
    drop(live);

    // A lane with no control has none to end, and one with no stop flag
    // never stopped.
    let fence = Fence::new();
    let bare = verbs::Context {
        stop: ptr::null(),
        control: ptr::null(),
        fence: &raw const fence,
        ..context
    };
    // SAFETY: the fence outlives the closure.
    let live = unsafe { liveness(&bare) };
    assert_eq!((live(), live()), (0, libc::ECONNRESET));
}
