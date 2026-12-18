//! Production verbs posts, polls and proof waits with deterministic SDK
//! records, posted and polled through a made-up queue pair's own ops
//! (ibv::fake) on a fake clock (clock_hooks). The volume concurrency suite's
//! made-up verbs (Tests/RotorFSVolumeVerbs.swift) also hand the reader ibv_wc
//! values built from the SDK's own declarations, independently checking the
//! layout bridge.
use super::*;
use crate::control::Control;
use crate::control_hooks::{self, Peer};
use crate::ibv::fake::{self, Device};
use errno::errno;
use std::cell::{Cell, RefCell, UnsafeCell};

/// One frame of the route proof.
const FRAME: usize = protocol::TLRangeFrameBytes as usize;
#[derive(Clone, Copy, Default)]
struct Record {
    status: u32,
    opcode: u32,
    length: u32,
    id: u64,
}
#[derive(Default)]
struct Mock {
    /// The posts the mock received.
    posts: usize,
    polls: u32,
    clocks: u32,
    probes: u32,
    pauses: u32,
    fail_post: usize,
    empty_polls: u32,
    found: c_int,
    /// Report at most the poll's limit, as a CQ does; otherwise `found`, so
    /// a test can make the provider over-report.
    capped: bool,
    check_error: c_int,
    last_limit: c_int,
    pending: bool,
    hangup: bool,
    later: f64,
    records: [Record; protocol::TLRangeDepth as usize],
    /// Another thread's view: the poll that makes `polls` reach `fence_at`
    /// sets this fence first, as the link watcher or the control watch would.
    fence_at: u32,
    fence: Option<ptr::NonNull<crate::fence::Fence>>,
}
struct Fixture {
    mock: Box<UnsafeCell<Mock>>,
    control: Box<Control>,
    slab: Vec<u8>,
    stop: AtomicBool,
    /// The lane's queue pair, whose posts and polls reach the mock, and the
    /// view the context lends it through.
    device: Box<Device>,
    view: Box<resources::Resources>,
    _clock: crate::clock_hooks::Armed,
}
impl Fixture {
    fn new(bytes: usize) -> Self {
        let control = crate::control::create(control_hooks::open(CONTROL_IO)).unwrap();
        let mock = Box::new(UnsafeCell::new(Mock::default()));
        let native = mock.get().cast();
        let mut device = Device::with_calls(&CALLS, native, native, native);
        let mut slab = vec![0xa5; bytes];
        let view = Box::new(device.view(slab.as_mut_ptr(), slab.len(), 0));
        Self {
            mock,
            control,
            slab,
            stop: AtomicBool::new(false),
            device,
            view,
            _clock: crate::clock_hooks::arm(clock, Some(pause)),
        }
    }
    fn state<R>(&self, call: impl FnOnce(&mut Mock) -> R) -> R {
        // SAFETY: single-thread test, no state borrow crosses callbacks or escapes.
        call(unsafe { &mut *self.mock.get() })
    }
    /// A new scenario: the mock as `value`, on an unfenced lane.
    fn reset(&self, value: Mock) {
        self.state(|m| *m = value);
        self.device.fence.clear();
    }
    fn fenced(&self) -> bool {
        self.device.fence.is_set()
    }
    fn context(&mut self) -> Context {
        CURRENT.set(self.mock.get());
        Context {
            native: ptr::from_mut(self.view.as_mut()).cast(),
            send: (&raw mut self.device.send).cast(),
            receive: (&raw mut self.device.receive).cast(),
            slab: self.slab.as_mut_ptr(),
            data: self.slab.len(),
            slab_bytes: self.slab.len(),
            slot: 32,
            stop: &self.stop,
            control: ptr::from_ref(self.control.as_ref()),
            fence: &raw const self.device.fence,
        }
    }
}
unsafe fn state<R>(p: *mut c_void, call: impl FnOnce(&mut Mock) -> R) -> R {
    // SAFETY: synchronous borrowed fixture context; callbacks never reenter.
    call(unsafe { &mut *p.cast::<Mock>() })
}
unsafe extern "C" fn post(p: *mut c_void, _: bool, _: *mut u8, _: u32, _: u64) -> c_int {
    // SAFETY: reader/fixture retains context and registered allocation through return.
    unsafe {
        state(p, |m| {
            m.posts += 1;
            if m.fail_post == m.posts {
                libc::ENOMEM
            } else {
                0
            }
        })
    }
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    // SAFETY: live fixture context and SDK-aligned output bounded by limit.
    unsafe {
        state(queue, |m| {
            assert!(limit > 0 && limit as u64 <= protocol::TLRangeDepth as u64);
            m.polls += 1;
            m.last_limit = limit;
            if m.polls == m.fence_at
                && let Some(fence) = m.fence
            {
                fence.as_ref().set();
            }
            if m.polls <= m.empty_polls {
                return 0;
            }
            for i in 0..m.found.max(0).min(limit) as usize {
                let r = m.records[i];
                let p = out.cast::<u8>().add(i * size_of::<ibv::ibv_wc>());
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
                    r.status,
                );
                // Error records initialize status only. Rust must not inspect poisoned
                // opcode/id/length padding when the completion itself failed.
                if r.status != ibv::IBV_WC_SUCCESS {
                    continue;
                }
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(),
                    r.opcode,
                );
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), r.id);
                if r.opcode & ibv::IBV_WC_RECV != 0 {
                    ptr::write_unaligned(
                        p.add(offset_of!(ibv::ibv_wc, byte_len)).cast::<u32>(),
                        r.length,
                    );
                }
            }
            if m.capped {
                m.found.min(limit)
            } else {
                m.found
            }
        })
    }
}
/// This thread's raw monotonic clock: 0 at its first read, `later` after.
fn clock() -> f64 {
    // SAFETY: the current fixture's mock; the clock advances only on reads.
    unsafe {
        state(CURRENT.get().cast(), |m| {
            let first = m.clocks == 0;
            m.clocks += 1;
            if first { 0.0 } else { m.later }
        })
    }
}
/// This thread's proof pause, counted instead of slept.
fn pause() {
    // SAFETY: the current fixture's mock.
    unsafe { state(CURRENT.get().cast(), |m| m.pauses += 1) };
}
static CALLS: fake::Calls = fake::Calls { post, poll };
thread_local! {static CURRENT:Cell<*mut Mock>=const{Cell::new(ptr::null_mut())};}
fn control_poll(writing: bool, timeout: c_int) -> Result<(c_int, c_int), c_int> {
    assert!(!writing && timeout == 0);
    assert!(!CURRENT.get().is_null());
    // SAFETY: the fixture is live; no state borrow survives.
    unsafe {
        state(CURRENT.get().cast(), |m| {
            m.probes += 1;
            if m.check_error != 0 {
                return Err(m.check_error);
            }
            let events = if m.hangup {
                c_int::from(libc::POLLIN | libc::POLLHUP)
            } else if m.pending {
                c_int::from(libc::POLLIN)
            } else {
                0
            };
            Ok((i32::from(m.pending || m.hangup), events))
        })
    }
}
fn transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    panic!("unexpected data transfer")
}
fn duplicate() -> Result<c_int, c_int> {
    panic!("unexpected duplicate")
}
const CONTROL_IO: Peer = Peer {
    transfer,
    poll: control_poll,
    duplicate,
};
fn record(opcode: u32, length: u32, id: u64) -> Record {
    Record {
        status: ibv::IBV_WC_SUCCESS,
        opcode,
        length,
        id,
    }
}
/// A proof wait on `queue` whose check is its lane's control: zero while it
/// is open, else the control's errno, or EIO for one that ended with none.
///
/// # Safety
/// As `wait_proof_checked`.
unsafe fn wait_proof(
    context: *const Context,
    queue: *mut c_void,
    opcode: u32,
    id: u64,
    deadline: f64,
) -> c_int {
    // SAFETY: the caller's context.
    let r = unsafe { Runtime::new(context) };
    // SAFETY: the caller's contract.
    unsafe {
        wait_proof_checked(&r, queue, opcode, id, deadline, || {
            let control = r.control();
            if control.open {
                0
            } else if control.error != 0 {
                control.error
            } else {
                libc::EIO
            }
        })
    }
}
/// A proof wait takes exactly its completion: the opcode, the work ID and,
/// for the receive, a whole frame. It runs its check before each poll,
/// here its lane's control, pauses after an empty one, and ends at its
/// deadline or its lane's stop.
#[test]
fn proof_waits_take_only_their_completion_and_end_with_the_control() {
    let mut f = Fixture::new(2 * FRAME);
    let context = f.context();
    // SAFETY: the fixture owns the slab, both CQs and the control; polls
    // initialize only successful SDK fields.
    unsafe {
        let id = 0x8765432112345678u64;
        for fault in 0..5 {
            let mut r = record(ibv::IBV_WC_RECV, protocol::TLRangeFrameBytes as u32, id);
            match fault {
                0 => r.status = ibv::IBV_WC_WR_FLUSH_ERR,
                1 => r.opcode = ibv::IBV_WC_SEND,
                2 => r.id += 1,
                3 => r.length -= 1,
                _ => (),
            }
            f.reset(Mock {
                found: 1,
                records: [r; 3],
                ..Mock::default()
            });
            assert_eq!(
                wait_proof(&context, context.receive, ibv::IBV_WC_RECV, id, 10.0),
                if fault == 4 { 0 } else { libc::EPROTO }
            );
        }
        f.reset(Mock {
            found: 1,
            empty_polls: 1,
            records: [record(ibv::IBV_WC_SEND, 0, id); 3],
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            0
        );
        f.state(|m| assert!(m.polls == 2 && m.pauses == 1 && m.probes == 2));
        f.reset(Mock {
            check_error: libc::ECONNRESET,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ECONNRESET
        );
        assert_eq!(f.state(|m| m.polls), 0);
        f.reset(Mock {
            found: -1,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::EIO
        );
        f.reset(Mock {
            later: 10.0,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ETIMEDOUT
        );
        f.state(|m| assert!(m.polls == 1 && m.pauses == 1));
        f.stop.store(true, Ordering::Release);
        f.reset(Mock::default());
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ECANCELED
        );
        f.state(|m| assert!(m.polls == 0 && m.clocks == 0 && m.probes == 0));
    }
}

/// What the raw provider below received: each post as (send, queue pair,
/// address, length, key, work ID), and each poll as (queue, limit).
#[derive(Default)]
struct Provider {
    posts: Vec<(bool, *mut ibv::ibv_qp, *mut u8, u32, u32, u64)>,
    polls: Vec<(*mut ibv::ibv_cq, c_int)>,
    result: c_int,
    found: c_int,
}
thread_local! {static PROVIDER: RefCell<Provider> = RefCell::new(Provider::default());}
unsafe extern "C" fn raw_send(
    qp: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    bad: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request and bad-request output a post hands its provider.
    let (bytes, length, key, id) = unsafe {
        assert!((*bad).is_null(), "bad_wr starts null");
        fake::send_of(wr)
    };
    PROVIDER.with_borrow_mut(|p| {
        p.posts.push((true, qp, bytes, length, key, id));
        p.result
    })
}
unsafe extern "C" fn raw_receive(
    qp: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    bad: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: as above.
    let (bytes, length, key, id) = unsafe {
        assert!((*bad).is_null(), "bad_wr starts null");
        fake::receive_of(wr)
    };
    PROVIDER.with_borrow_mut(|p| {
        p.posts.push((false, qp, bytes, length, key, id));
        p.result
    })
}
unsafe extern "C" fn raw_poll(cq: *mut ibv::ibv_cq, limit: c_int, _: *mut ibv::ibv_wc) -> c_int {
    PROVIDER.with_borrow_mut(|p| {
        p.polls.push((cq, limit));
        p.found
    })
}

/// A client lane's post is one unchained work request on its RDMA owner's
/// queue pair: a signaled SEND, or a receive, of the range under the memory
/// region's key, which each runtime reads from the view. The provider's
/// result returns as it is, positive or negative. A poll hands the provider
/// the queue it names, its limit and the stack records, and a count below
/// zero or above the limit fails it and fences the lane.
#[test]
fn client_posts_and_polls_reach_the_owners_queue_pair_unchanged() {
    let mut device = Device::new(raw_send, raw_receive, raw_poll, 0x77);
    let mut slab = vec![0_u8; 3 * 32];
    let mut view = device.view(slab.as_mut_ptr(), slab.len(), slab.len());
    let stop = AtomicBool::new(false);
    let context = Context {
        native: ptr::from_mut(&mut view).cast(),
        send: (&raw mut device.send).cast(),
        receive: (&raw mut device.receive).cast(),
        slab: slab.as_mut_ptr(),
        data: slab.len(),
        slab_bytes: slab.len(),
        slot: 32,
        stop: &stop,
        control: ptr::null(),
        fence: &raw const device.fence,
    };
    let qp = &raw mut device.qp;
    let base = slab.as_mut_ptr();
    // SAFETY: the device, view and slab outlive every call; the provider
    // retains nothing.
    unsafe {
        let r = Runtime::new(&context);
        assert_eq!(r.post(false, base, 32, 5 << 32 ^ 9), 0);
        assert_eq!(r.post(true, base.add(32), 24, 7), 0);
        // A runtime reads the key once, when it is made.
        device.mr.lkey = 0x78;
        assert_eq!(r.post(false, base.add(64), 17, 8), 0);
        let later = Runtime::new(&context);
        assert_eq!(later.post(false, base.add(64), 17, 9), 0);
        PROVIDER.with_borrow(|p| {
            assert_eq!(
                p.posts,
                [
                    (false, qp, base, 32, 0x77, 5 << 32 ^ 9),
                    (true, qp, base.add(32), 24, 0x77, 7),
                    (false, qp, base.add(64), 17, 0x77, 8),
                    (false, qp, base.add(64), 17, 0x78, 9),
                ]
            );
        });
        for result in [-1, libc::ENOMEM, 12345] {
            PROVIDER.with_borrow_mut(|p| p.result = result);
            assert_eq!(r.post(true, base, 32, 1), result);
            assert_eq!(r.post(false, base, 32, 1), result);
        }
        PROVIDER.with_borrow_mut(|p| *p = Provider::default());
        let mut values: [Completion; 3] = std::array::from_fn(|_| Completion::empty());
        assert_eq!(r.poll(context.receive, &mut values, 3), Ok(0));
        assert_eq!(r.poll(context.send, &mut values, 2), Ok(0));
        assert!(!r.fenced());
        for found in [-1, 4] {
            device.fence.clear();
            PROVIDER.with_borrow_mut(|p| p.found = found);
            assert_eq!(r.poll(context.receive, &mut values, 3), Err(()));
            assert!(r.fenced());
        }
        PROVIDER.with_borrow(|p| {
            let (send, receive) = (&raw mut device.send, &raw mut device.receive);
            assert_eq!(
                p.polls,
                [(receive, 3), (send, 2), (receive, 3), (receive, 3)]
            );
        });
    }
}

/// A fenced lane posts nothing: a post, and the stream check, are refused
/// with ENOTCONN, also left in errno, before the provider sees a request or
/// a poll.
#[test]
fn a_fenced_lane_posts_nothing() {
    let mut f = Fixture::new(3 * 32);
    let context = f.context();
    f.device.fence.set();
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        let r = Runtime::new(&context);
        assert_eq!(r.post(false, context.slab, 32, 7), libc::ENOTCONN);
        assert_eq!(errno().0, libc::ENOTCONN);
        assert_eq!(r.post(true, context.slab, 32, 7), libc::ENOTCONN);
        assert_eq!(ready(&context), libc::ENOTCONN);
        assert!(r.fenced() && r.ended(f64::INFINITY));
        f.state(|m| assert!(m.posts == 0 && m.polls == 0));
        // Unfenced, the same lane posts again.
        f.reset(Mock::default());
        assert_eq!(r.post(false, context.slab, 32, 7), 0);
        assert!(!r.ended(f64::INFINITY));
    }
    f.state(|m| assert_eq!(m.posts, 1));
}

/// An error completion or a failed poll fences the lane; a completion that
/// succeeded but is not the one awaited is refused and leaves the fence to
/// whoever judges it.
#[test]
fn error_completions_and_failed_polls_fence_the_lane() {
    let mut f = Fixture::new(3 * 32);
    let context = f.context();
    let id = 0x1234_5678_u64;
    let flushed = Record {
        status: ibv::IBV_WC_WR_FLUSH_ERR,
        ..Record::default()
    };
    // SAFETY: the fixture owns the slab, both CQs and the control, and each
    // record judged is one the poll before it returned.
    unsafe {
        let r = Runtime::new(&context);
        let mut values = [Completion::empty()];
        for (found, records, taken, fenced) in [
            (1, [flushed; 3], false, true),
            (-1, [Record::default(); 3], false, true),
            (1, [record(ibv::IBV_WC_RECV, 31, id); 3], false, false),
            (1, [record(ibv::IBV_WC_SEND, 32, id); 3], false, false),
            (1, [record(ibv::IBV_WC_RECV, 32, id + 1); 3], false, false),
            (1, [record(ibv::IBV_WC_RECV, 32, id); 3], true, false),
        ] {
            f.reset(Mock {
                found,
                records,
                ..Mock::default()
            });
            let valid = match r.poll(context.receive, &mut values, 1) {
                Ok(1) => r.valid(&values[0], ibv::IBV_WC_RECV, true, Some(32), Some(id)),
                Ok(_) => unreachable!("the mock reports one completion"),
                Err(()) => false,
            };
            assert_eq!((valid, f.fenced()), (taken, fenced), "{found}");
            if fenced {
                // Nothing posts once fenced.
                let posts = f.state(|m| m.posts);
                assert_eq!(r.post(false, context.slab, 32, id), libc::ENOTCONN);
                assert_eq!(f.state(|m| m.posts), posts);
            }
        }
    }
}

/// What a lane's wait finds on its control: open, bytes nobody asked for,
/// or its end, which a wait that gives up over it marks as transport loss
/// and fences the lane.
#[test]
fn a_lanes_control_reads_open_unsolicited_or_closed() {
    let mut f = Fixture::new(32);
    let context = f.context();
    // SAFETY: the fixture's live control and fence.
    let r = unsafe { Runtime::new(&context) };
    assert_eq!(r.live(), Channel::Open);
    f.state(|m| m.pending = true);
    assert_eq!(r.live(), Channel::Unsolicited);
    f.state(|m| m.hangup = true);
    assert_eq!(r.live(), Channel::Closed);
    f.reset(Mock {
        check_error: libc::ECONNRESET,
        ..Mock::default()
    });
    assert_eq!(r.live(), Channel::Closed);
    assert!(!f.fenced() && !f.control.transport_failed());
    assert_eq!(r.lost(), libc::ECONNRESET);
    assert!(f.fenced() && f.control.transport_failed());
    // A lane without a control reads as closed.
    let bare = Context {
        control: ptr::null(),
        ..context
    };
    // SAFETY: as above.
    assert_eq!(unsafe { Runtime::new(&bare) }.live(), Channel::Closed);
}

/// Before a stream's first post its idle lane's fence is checked, and only
/// that: the check neither polls nor reads the queue pair's state, which on
/// libthunderboltrdma cannot show an idle lane dead (verbs::ready). An
/// unfenced lane passes even with an error completion scripted and a state
/// of ERR; a fenced one is refused.
#[test]
fn a_stream_checks_only_its_lanes_fence_before_its_first_post() {
    let mut f = Fixture::new(3 * 32 + 2 * FRAME);
    let context = f.context();
    let flushed = Record {
        status: ibv::IBV_WC_WR_FLUSH_ERR,
        ..Record::default()
    };
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        f.reset(Mock {
            found: 1,
            records: [flushed; 3],
            ..Mock::default()
        });
        f.device.qp.state = ibv::IBV_QPS_ERR;
        assert_eq!(ready(&context), 0);
        assert!(!f.fenced());
        f.device.fence.set();
        assert_eq!(ready(&context), libc::ENOTCONN);
        f.state(|m| assert!(m.polls == 0 && m.posts == 0));
    }
}

/// A lane the link watcher fences, once IOKit reports its device's peer
/// interface ended, posts nothing: its stream check and its posts are
/// refused before the provider sees a request or a poll. A lane on another
/// device posts as before.
#[test]
fn a_lane_whose_peer_interface_ends_posts_nothing() {
    crate::iokit_hooks::interface(b"rdma_test53", 353);
    crate::iokit_hooks::interface(b"rdma_test54", 354);
    let mut f = Fixture::new(3 * 32);
    let fence = std::sync::Arc::new(crate::fence::Fence::new());
    let other = std::sync::Arc::new(crate::fence::Fence::new());
    let _watched = crate::link_watch::watch(b"rdma_test53", &fence);
    let _other = crate::link_watch::watch(b"rdma_test54", &other);
    let mut context = f.context();
    context.fence = std::sync::Arc::as_ptr(&fence);
    assert_eq!(crate::iokit_hooks::end(Some(353)), 0);
    assert!(fence.is_set() && !other.is_set());
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        assert_eq!(ready(&context), libc::ENOTCONN);
        let r = Runtime::new(&context);
        assert_eq!(r.post(false, context.slab, 32, 7), libc::ENOTCONN);
        assert_eq!(r.post(true, context.slab, 32, 7), libc::ENOTCONN);
    }
    f.state(|m| assert!(m.posts == 0 && m.polls == 0));
    // The other device's lane posts.
    context.fence = std::sync::Arc::as_ptr(&other);
    // SAFETY: as above.
    let posted = unsafe { Runtime::new(&context) }.post(false, context.slab, 32, 7);
    assert_eq!(posted, 0);
    f.state(|m| assert_eq!(m.posts, 1));
}
