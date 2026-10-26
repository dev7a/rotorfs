//! Posts and completion polls over a made-up queue pair (ibv::fake): each
//! work request as the device receives it, the fields a poll reads of each
//! completion, and the waits that end with a stop, a closed channel or their
//! deadline.
use super::*;
use crate::ibv::fake::{self, Device};
use errno::{Errno, errno, set_errno};
use std::{cell::RefCell, collections::VecDeque, ptr, time::Instant};

const SLOT: usize = 4096;
const SLOTS: usize = 6;

/// What the device saw and what its CQs return: each request as (send,
/// address, length, key, work ID), and each poll's records, at most as many
/// as it asks for, as (status, opcode, work ID, length). A queued -1 is a
/// failed poll; an empty queue an empty poll. With `overclaim`, the next
/// poll that writes records claims one more than it wrote.
#[derive(Default)]
struct Script {
    requests: Vec<(bool, *mut u8, u32, u32, u64)>,
    refuse: Option<c_int>,
    polls: VecDeque<Vec<(u32, u32, u64, u32)>>,
    fail_poll: bool,
    overclaim: bool,
    limits: Vec<c_int>,
    empty: u32,
}
thread_local! { static SCRIPT: RefCell<Script> = RefCell::default(); }
fn script<R>(call: impl FnOnce(&mut Script) -> R) -> R {
    SCRIPT.with(|s| call(&mut s.borrow_mut()))
}
unsafe extern "C" fn send(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request production code posted.
    let (bytes, length, key, id) = unsafe { fake::send_of(wr) };
    script(|s| {
        s.requests.push((true, bytes, length, key, id));
        s.refuse.unwrap_or(0)
    })
}
unsafe extern "C" fn receive(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: as above.
    let (bytes, length, key, id) = unsafe { fake::receive_of(wr) };
    script(|s| {
        s.requests.push((false, bytes, length, key, id));
        s.refuse.unwrap_or(0)
    })
}
unsafe extern "C" fn poll(_: *mut ibv::ibv_cq, limit: c_int, out: *mut ibv::ibv_wc) -> c_int {
    script(|s| {
        s.limits.push(limit);
        if s.fail_poll {
            return -1;
        }
        let Some(records) = s.polls.pop_front() else {
            s.empty += 1;
            return 0;
        };
        assert!(records.len() <= limit as usize);
        for (index, &(status, opcode, id, length)) in records.iter().enumerate() {
            // SAFETY: the poll's output has room for `limit` records.
            unsafe { fake::complete(out, index, status, opcode, id, length) };
        }
        records.len() as c_int + c_int::from(std::mem::take(&mut s.overclaim))
    })
}
struct Fixture {
    device: Box<Device>,
    slab: Vec<u8>,
}
impl Fixture {
    fn new() -> Self {
        script(|s| *s = Script::default());
        Self {
            device: Device::new(send, receive, poll, 0x1234_5678),
            slab: vec![0; SLOTS * SLOT + 2 * 4096],
        }
    }
    fn queue(&mut self) -> Queue {
        let (slab, bytes) = (self.slab.as_mut_ptr(), self.slab.len());
        self.device.queue(slab, bytes, SLOTS * SLOT, SLOT as u32)
    }
    fn slot(&mut self, index: usize) -> *mut u8 {
        self.slab[index * SLOT..].as_mut_ptr()
    }
}
fn requests() -> Vec<(bool, *mut u8, u32, u32, u64)> {
    script(|s| std::mem::take(&mut s.requests))
}
const SEND: u32 = ibv::IBV_WC_SEND;
const RECV: u32 = ibv::IBV_WC_RECV;
const OK: u32 = ibv::IBV_WC_SUCCESS;
const FLUSH: u32 = ibv::IBV_WC_WR_FLUSH_ERR;

/// Full-slot SENDs and receives keep the whole registered slot, one
/// unchained request each, with the slab's key; SENDs outside the data
/// slots are refused with EINVAL before anything is posted.
#[test]
fn full_slot_sends_and_receives() {
    let mut f = Fixture::new();
    let q = f.queue();
    let key = 0x1234_5678;
    // SAFETY: the fixture's slab and device.
    unsafe { q.post_sends(31, 3, 3, None) }.unwrap();
    let expected: Vec<_> = (0..3)
        .map(|i| (true, f.slot(3 + i), SLOT as u32, key, 31 + i as u64))
        .collect();
    assert_eq!(requests(), expected);
    // SAFETY: as above.
    unsafe { q.post_sends(40, 2, 0, Some(&[65, 4096])) }.unwrap();
    assert_eq!(
        requests(),
        [
            (true, f.slot(0), 65, key, 40),
            (true, f.slot(1), 4096, key, 41)
        ]
    );
    // SAFETY: as above.
    unsafe { q.post_receives(7, 3) }.unwrap();
    let expected: Vec<_> = (0..3)
        .map(|i| (false, f.slot(i), SLOT as u32, key, 7 + i as u64))
        .collect();
    assert_eq!(requests(), expected);
    // SAFETY: as above.
    unsafe { q.post_ring_receive(17, 3, 80) }.unwrap();
    assert_eq!(requests(), [(false, f.slot(2), 80, key, 17)]);
    for (count, first) in [(0, 0), (1, SLOTS as u32), (2, SLOTS as u32 - 1), (7, 0)] {
        set_errno(Errno(0));
        // SAFETY: as above; nothing is posted.
        assert!(unsafe { q.post_sends(1, count, first, None) }.is_err());
        assert_eq!(errno().0, libc::EINVAL);
    }
    assert!(requests().is_empty());
    // Data slots are the whole slab when the data length is zero.
    let whole = Queue { data_bytes: 0, ..q };
    // SAFETY: as above.
    unsafe { whole.post_sends(1, 1, SLOTS as u32, None) }.unwrap();
    assert_eq!(requests().len(), 1);
}

/// A refusal stops the batch at the refused request and leaves the errno it
/// set; a ring receive's refusal is EIO, and a route post's is librdma's
/// positive result, or errno, EIO when that is zero.
#[test]
fn refused_posts() {
    let mut f = Fixture::new();
    let q = f.queue();
    script(|s| s.refuse = Some(-1));
    set_errno(Errno(libc::ENOMEM));
    // SAFETY: the fixture's slab and device.
    assert!(unsafe { q.post_sends(1, 3, 0, None) }.is_err());
    assert_eq!((requests().len(), errno().0), (1, libc::ENOMEM));
    // SAFETY: as above.
    assert!(unsafe { q.post_receives(1, 3) }.is_err());
    assert_eq!(requests().len(), 1);
    // SAFETY: as above.
    assert_eq!(unsafe { q.post_ring_receive(1, 3, 80) }, Err(libc::EIO));
    assert_eq!((requests().len(), errno().0), (1, libc::EIO));
    let slot = f.slot(0);
    for (refusal, error, expected) in [
        (Some(libc::ENOSPC), 0, libc::ENOSPC),
        (Some(-1), libc::EAGAIN, libc::EAGAIN),
        (Some(-1), 0, libc::EIO),
        (None, libc::EAGAIN, 0),
    ] {
        script(|s| s.refuse = refusal);
        for send in [true, false] {
            set_errno(Errno(error));
            // SAFETY: as above.
            assert_eq!(unsafe { q.post(send, slot, 80, 9) }, expected);
        }
        assert_eq!(
            requests(),
            [
                (true, slot, 80, 0x1234_5678, 9),
                (false, slot, 80, 0x1234_5678, 9)
            ]
        );
    }
}

/// Each poll's completions are checked in full: a success in the expected
/// direction, a receive at the full slot length, a work ID of the waited-for
/// range not seen before. A failed completion is refused by its status
/// alone: complete() gives it a valid opcode, work ID and length.
#[test]
fn completion_fields() {
    let mut f = Fixture::new();
    let q = f.queue();
    for fault in 0..6 {
        let receive = fault >= 3;
        let mut record = (OK, if receive { RECV } else { SEND }, 7, SLOT as u32);
        match fault {
            1 => record.0 = FLUSH,
            2 => record.2 = 8,
            4 => record.3 -= 1,
            5 => record.1 = SEND,
            _ => {}
        }
        script(|s| s.polls.push_back(vec![record]));
        // SAFETY: the fixture's device; this thread is its only consumer.
        let result = unsafe { q.poll_completions(7, 1, receive, Stop::NONE, || 0) };
        assert_eq!(result.is_ok(), fault == 0 || fault == 3, "fault {fault}");
        assert_eq!(script(|s| s.limits.len()), 1);
        script(|s| s.limits.clear());
    }
    // Every request once, in any order, over several polls; a repeat fails.
    script(|s| {
        s.polls
            .push_back(vec![(OK, SEND, 12, 0), (OK, SEND, 10, 0)]);
        s.polls.push_back(vec![]);
        s.polls.push_back(vec![(OK, SEND, 11, 0)]);
    });
    // SAFETY: as above.
    unsafe { q.poll_completions(10, 3, false, Stop::NONE, || 0) }.unwrap();
    assert_eq!(script(|s| s.limits.clone()), [16, 16, 16]);
    script(|s| {
        s.polls
            .push_back(vec![(OK, SEND, 10, 0), (OK, SEND, 10, 0)])
    });
    // SAFETY: as above.
    assert!(unsafe { q.poll_completions(10, 3, false, Stop::NONE, || 0) }.is_err());
    script(|s| s.fail_poll = true);
    // SAFETY: as above.
    assert!(unsafe { q.poll_completions(10, 3, false, Stop::NONE, || 0) }.is_err());
    // A poll that claims more records than it had room for failed, however
    // valid the ones it wrote.
    script(|s| {
        s.fail_poll = false;
        s.limits.clear();
        s.polls
            .push_back((10..26).map(|id| (OK, SEND, id, 0)).collect());
        s.overclaim = true;
    });
    // SAFETY: as above.
    assert!(unsafe { q.poll_completions(10, 17, false, Stop::NONE, || 0) }.is_err());
    assert_eq!(script(|s| s.limits.clone()), [16]);
}

/// The read loop's send poll takes what one poll returns, never waits, and
/// accepts each message's SEND once, inside the posted range.
#[test]
fn send_polls_are_one_shot() {
    let mut f = Fixture::new();
    let q = f.queue();
    let mut seen = 0;
    // Nothing completed yet: no bit, no error, no wait.
    // SAFETY: the fixture's device; this thread is its only consumer.
    assert_eq!(unsafe { q.poll_sends(40, 3, &mut seen) }, 0);
    assert_eq!((seen, script(|s| s.limits.clone())), (0, vec![3]));
    // Two of three, in any order, then the third.
    script(|s| {
        s.polls
            .push_back(vec![(OK, SEND, 42, 0), (OK, SEND, 40, 0)])
    });
    // SAFETY: as above.
    assert_eq!(unsafe { q.poll_sends(40, 3, &mut seen) }, 0);
    assert_eq!(seen, 5);
    script(|s| s.polls.push_back(vec![(OK, SEND, 41, 0)]));
    // SAFETY: as above.
    assert_eq!(unsafe { q.poll_sends(40, 3, &mut seen) }, 0);
    assert_eq!(seen, 7);
    // A repeated, out-of-range, failed or receive completion is EIO.
    for record in [
        (OK, SEND, 40, 0),
        (OK, SEND, 42, 0),
        (FLUSH, SEND, 41, 0),
        (OK, RECV, 41, SLOT as u32),
    ] {
        let mut seen = 1;
        script(|s| s.polls.push_back(vec![record]));
        // SAFETY: as above.
        assert_eq!(unsafe { q.poll_sends(40, 2, &mut seen) }, libc::EIO);
    }
    script(|s| s.fail_poll = true);
    // SAFETY: as above.
    assert_eq!(unsafe { q.poll_sends(40, 2, &mut seen) }, libc::EIO);
    // So is a poll that claims more completions than it had room for: none
    // of the valid ones it wrote is accepted.
    let mut seen = 0;
    script(|s| {
        s.fail_poll = false;
        s.polls
            .push_back((40..43).map(|id| (OK, SEND, id, 0)).collect());
        s.overclaim = true;
    });
    // SAFETY: as above.
    assert_eq!(unsafe { q.poll_sends(40, 3, &mut seen) }, libc::EIO);
    assert_eq!(seen, 0);
    // Only one group, at most TLShareDepth messages, is ever outstanding.
    for count in [0, protocol::TLShareDepth as u32 + 1] {
        // SAFETY: as above; nothing is polled.
        assert_eq!(unsafe { q.poll_sends(40, count, &mut seen) }, libc::EINVAL);
    }
}

/// A completion wait ends with EINTR once stopped, checked before every
/// poll, and with its liveness check's errno, made once per 1024 polls that
/// find nothing, well before its 10 s deadline.
#[test]
fn completion_waits_end_with_stop_and_channel() {
    let mut f = Fixture::new();
    let q = f.queue();
    let flag = AtomicI32::new(0);
    let process = AtomicI32::new(0);
    let stop = Stop {
        own: &flag,
        process: &process,
    };
    let mut checks = 0;
    let started = Instant::now();
    // SAFETY: the fixture's device; this thread is its only consumer.
    let result = unsafe {
        q.poll_completions(7, 1, true, stop, || {
            checks += 1;
            if checks == 3 { libc::ECONNRESET } else { 0 }
        })
    };
    assert!(result.is_err() && errno().0 == libc::ECONNRESET);
    assert_eq!(script(|s| s.empty), 3 * CHECK_POLLS);
    assert!(started.elapsed().as_secs_f64() < 5.);
    for flag in [&flag, &process] {
        flag.store(1, Ordering::SeqCst);
        script(|s| s.empty = 0);
        // SAFETY: as above.
        let result = unsafe { q.poll_completions(7, 1, false, stop, || 0) };
        assert!(result.is_err() && errno().0 == libc::EINTR);
        assert_eq!(script(|s| s.empty), 0, "stopped before any poll");
        flag.store(0, Ordering::SeqCst);
    }
}

/// The peer proof's frames over its endpoint: the queue its view gives, with
/// full slots from the slab's start in the view's data only, a receive and a
/// SEND each awaited with the proof's stop as the wait's only liveness, and
/// errno for each refusal. A view without a memory region gives key zero.
#[test]
fn peer_proof_frames_over_an_endpoint_view() {
    let mut f = Fixture::new();
    let (slab, bytes) = (f.slab.as_mut_ptr(), f.slab.len());
    let view = f.device.view(slab, bytes, 2 * SLOT);
    // SAFETY: the fixture's live memory region and fence.
    let q = unsafe { Queue::new(&view, SLOT as u32, &f.device.fence) };
    let flag = AtomicI32::new(0);
    let stop = Stop {
        own: &flag,
        process: ptr::null(),
    };
    let live = || if stop.requested() { libc::EINTR } else { 0 };
    // SAFETY: the fixture's view and slab.
    unsafe {
        q.post_receives(1, 1).unwrap();
        q.post_sends(2, 1, 1, None).unwrap();
    }
    let key = 0x1234_5678;
    assert_eq!(
        requests(),
        [
            (false, f.slot(0), SLOT as u32, key, 1),
            (true, f.slot(1), SLOT as u32, key, 2)
        ]
    );
    script(|s| {
        s.polls.push_back(vec![(OK, RECV, 1, SLOT as u32)]);
        s.polls.push_back(vec![(OK, SEND, 2, 0)]);
    });
    // SAFETY: as above; this thread is the device's only consumer.
    unsafe {
        q.poll_completions(1, 1, true, stop, live).unwrap();
        q.poll_completions(2, 1, false, stop, live).unwrap();
        set_errno(Errno(0));
        assert!(q.post_sends(2, 1, 2, None).is_err());
        assert_eq!(errno().0, libc::EINVAL);
        flag.store(1, Ordering::SeqCst);
        assert!(q.poll_completions(2, 1, false, stop, live).is_err());
        assert_eq!(errno().0, libc::EINTR);
    }
    assert!(requests().is_empty());
    let bare = resources::Resources {
        mr: ptr::null_mut(),
        ..view
    };
    // The stop above fenced the device's lane: this queue has its own.
    assert!(f.device.fence.is_set());
    let fence = Fence::new();
    // SAFETY: a view without a memory region, and a live fence.
    let q = unsafe { Queue::new(&bare, SLOT as u32, &fence) };
    // SAFETY: the fixture's device and slab.
    unsafe { q.post_receives(1, 1) }.unwrap();
    assert_eq!(requests(), [(false, f.slot(0), SLOT as u32, 0, 1)]);
}

/// A fenced lane connection posts nothing: each of the queue's posts is
/// refused before the provider sees it, with ENOTCONN (EIO for the write
/// ring's receive, as for any refusal there), and named on stderr as a
/// fenced lane's.
#[test]
fn a_fenced_queue_posts_nothing() {
    let mut f = Fixture::new();
    let q = f.queue();
    let slot = f.slot(0);
    assert!(!q.fenced());
    f.device.fence.set();
    assert!(q.fenced());
    set_errno(Errno(0));
    // SAFETY: the fixture's slab and device.
    unsafe {
        assert!(q.post_sends(1, 3, 0, None).is_err());
        assert_eq!(errno().0, libc::ENOTCONN);
        assert!(q.post_receives(1, 3).is_err());
        assert_eq!(errno().0, libc::ENOTCONN);
        assert_eq!(q.post_ring_receive(1, 3, 80), Err(libc::EIO));
        for send in [true, false] {
            assert_eq!(q.post(send, slot, 80, 9), libc::ENOTCONN);
        }
    }
    assert!(requests().is_empty());
}

/// Whatever ends a lane's wait as dead fences it: an error completion, a
/// failed poll, a stop and a closed channel; a completion merely outside the
/// waited-for range does not.
#[test]
fn error_completions_failed_polls_stops_and_closed_channels_fence_the_queue() {
    let flag = std::sync::atomic::AtomicI32::new(0);
    let stop = Stop {
        own: &flag,
        process: ptr::null(),
    };
    for case in 0..6 {
        let mut f = Fixture::new();
        let q = f.queue();
        let mut seen = 0;
        let (failed, fenced) = match case {
            0 => {
                script(|s| s.polls.push_back(vec![(FLUSH, SEND, 7, 0)]));
                // SAFETY: the fixture's device; this thread is its only consumer.
                (unsafe { q.poll_sends(7, 1, &mut seen) } != 0, true)
            }
            1 => {
                script(|s| s.fail_poll = true);
                // SAFETY: as above.
                (unsafe { q.poll_sends(7, 1, &mut seen) } != 0, true)
            }
            2 => {
                script(|s| s.polls.push_back(vec![(FLUSH, RECV, 7, 0)]));
                // SAFETY: as above.
                let result = unsafe { q.poll_completions(7, 1, true, Stop::NONE, || 0) };
                (result.is_err(), true)
            }
            3 => {
                flag.store(1, Ordering::SeqCst);
                // SAFETY: as above.
                let result = unsafe { q.poll_completions(7, 1, true, stop, || 0) };
                flag.store(0, Ordering::SeqCst);
                (result.is_err() && errno().0 == libc::EINTR, true)
            }
            4 => {
                // SAFETY: as above.
                let result = unsafe { q.poll_completions(7, 1, true, Stop::NONE, || libc::EPIPE) };
                (result.is_err() && errno().0 == libc::EPIPE, true)
            }
            _ => {
                script(|s| s.polls.push_back(vec![(OK, SEND, 9, 0)]));
                // SAFETY: as above.
                (unsafe { q.poll_sends(7, 1, &mut seen) } != 0, false)
            }
        };
        assert!(failed, "case {case}");
        assert_eq!(q.fenced(), fenced, "case {case}");
        script(|s| *s = Script::default());
    }
}

/// A fenced lane's completion wait ends at its next liveness check, before
/// asking the channel, 1024 polls on.
#[test]
fn a_fenced_queue_ends_its_completion_wait() {
    let mut f = Fixture::new();
    let q = f.queue();
    f.device.fence.set();
    let mut asked = 0;
    // SAFETY: the fixture's device; this thread is its only consumer.
    let result = unsafe {
        q.poll_completions(7, 1, true, Stop::NONE, || {
            asked += 1;
            0
        })
    };
    assert!(result.is_err());
    assert_eq!((errno().0, asked), (libc::ENOTCONN, 0));
    assert_eq!(script(|s| s.empty), CHECK_POLLS);
}

/// A lane connection the link watcher fences, once IOKit reports its
/// device's peer interface ended, posts nothing: every post of its queue is
/// refused before the provider sees a request.
#[test]
fn a_lane_connection_whose_peer_interface_ends_posts_nothing() {
    crate::iokit_hooks::interface(b"rdma_test60", 360);
    let mut f = Fixture::new();
    let fence = std::sync::Arc::new(Fence::new());
    let _watched = crate::link_watch::watch(b"rdma_test60", &fence);
    let (slab, bytes) = (f.slab.as_mut_ptr(), f.slab.len());
    let view = f.device.view(slab, bytes, SLOTS * SLOT);
    // SAFETY: the fixture's live memory region and the watched fence.
    let q = unsafe { Queue::new(&view, SLOT as u32, std::sync::Arc::as_ptr(&fence)) };
    let slot = f.slot(0);
    // SAFETY: the fixture's slab and device.
    unsafe { q.post_receives(1, 1) }.unwrap();
    assert_eq!(requests().len(), 1);
    assert_eq!(crate::iokit_hooks::end(Some(360)), 0);
    assert!(q.fenced());
    // SAFETY: as above.
    unsafe {
        assert!(q.post_sends(1, 3, 0, None).is_err());
        assert_eq!(errno().0, libc::ENOTCONN);
        assert!(q.post_receives(1, 3).is_err());
        assert_eq!(q.post_ring_receive(1, 3, 80), Err(libc::EIO));
        for send in [true, false] {
            assert_eq!(q.post(send, slot, 80, 9), libc::ENOTCONN);
        }
    }
    assert!(requests().is_empty());
}
