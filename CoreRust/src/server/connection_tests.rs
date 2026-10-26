//! A connection's lane contexts as LaneContexts::new builds them from its
//! resources' view and its native projection, over a made-up queue pair
//! (ibv::fake) whose completion queues never complete anything: the queue
//! they post on, and the stop flag and channel their waits end with.
use super::*;
use crate::{
    ibv::{
        self,
        fake::{self, Device},
    },
    server_operations,
};
use std::{
    cell::{Cell, RefCell},
    ffi::{c_char, c_void},
    sync::atomic::{AtomicI32, Ordering},
};

const SLOT: usize = protocol::TLShareSlotBytes as usize;
const DATA: usize = protocol::TLShareDepth as usize * SLOT;
const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const STAGING: usize = protocol::TLShareDepth as usize * protocol::TLSharePayloadBytes as usize;
const KEY: u32 = 0x00c0_ffee;
thread_local! {
    /// Each receive posted, as (address, length, key, work ID).
    static RECEIVES: RefCell<Vec<(*mut u8, u32, u32, u64)>> = const { RefCell::new(Vec::new()) };
    static POLLS: Cell<u32> = const { Cell::new(0) };
    /// The channel each check of the operation table's `closed` named, and
    /// what it answers.
    static CHECKS: RefCell<Vec<*mut c_void>> = const { RefCell::new(Vec::new()) };
    static CLOSED: Cell<c_int> = const { Cell::new(0) };
}
fn channel() -> *mut c_void {
    ptr::without_provenance_mut(0x7a11)
}
unsafe extern "C" fn post_send(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    unreachable!("nothing here sends")
}
unsafe extern "C" fn post_recv(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: the request the lane posted.
    let request = unsafe { fake::receive_of(wr) };
    RECEIVES.with_borrow_mut(|r| r.push(request));
    0
}
unsafe extern "C" fn poll_cq(_: *mut ibv::ibv_cq, _: c_int, _: *mut ibv::ibv_wc) -> c_int {
    POLLS.set(POLLS.get() + 1);
    0
}
unsafe extern "C" fn closed(channel: *mut c_void) -> c_int {
    CHECKS.with_borrow_mut(|c| c.push(channel));
    CLOSED.get()
}
unsafe extern "C" fn tls_read(_: *mut c_void, _: *mut u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn tls_write(_: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn finish(_: *mut c_void, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn wait(_: *mut c_void) -> c_int {
    unreachable!()
}
unsafe extern "C" fn readable(_: *mut c_void, _: c_int) -> c_int {
    unreachable!()
}
unsafe extern "C" fn stopped(_: *mut c_void) -> bool {
    unreachable!()
}
unsafe extern "C" fn clock() -> f64 {
    unreachable!()
}
unsafe extern "C" fn read_failure(_: *mut c_void, _: *const c_char, _: c_int, _: u64) {
    unreachable!()
}
unsafe extern "C" fn read_profile(_: *mut c_void, _: u64, _: u32) {
    unreachable!()
}
unsafe extern "C" fn injected_status(_: *mut c_void, _: u32) -> c_int {
    unreachable!()
}
unsafe extern "C" fn fast_reads(_: *mut c_void) -> bool {
    unreachable!()
}
/// The projection's operation table: only its `closed` check is reached.
static OPERATIONS: server_operations::Io = server_operations::Io {
    read: tls_read,
    write: tls_write,
    finish,
    wait,
    readable,
    closed,
    stopped,
    clock,
    read_failure,
    read_profile,
    injected_status,
    fast_reads,
};

/// The lane's read and write contexts and its verbs context all post on the
/// view's queue pair, with its key, over the view's slab and staging; its
/// waits end with the projection's stop flag, and a write's receive wait with
/// the projection's channel closing.
#[test]
fn lanes_post_on_their_view_and_stop_with_their_projection() {
    let mut device = Device::new(post_send, post_recv, poll_cq, KEY);
    let mut slab = vec![0_u8; DATA + 2 * FRAME];
    let mut staging = vec![0_u8; STAGING];
    let base = slab.as_mut_ptr();
    let view = resources::Resources {
        staging: staging.as_mut_ptr().cast(),
        staging_bytes: STAGING,
        ..device.view(base, slab.len(), DATA)
    };
    let stop = AtomicI32::new(0);
    let transport = Transport {
        native: channel(),
        stop: &stop,
        operations: &OPERATIONS,
    };
    let fence = Fence::new();
    // SAFETY: the device's live memory region, the static table and the
    // fence above.
    let lane = unsafe { LaneContexts::new(&view, &transport, &fence, 4, 2) };
    let q = lane.queue;
    assert_eq!(
        (q.qp, q.send, q.receive, q.lkey, q.message_bytes),
        (view.qp, view.send, view.receive, KEY, SLOT as u32)
    );
    assert_eq!(
        (q.slab, q.slab_bytes, q.data_bytes),
        (base, slab.len(), DATA)
    );
    let r = &lane.read;
    assert_eq!(
        (r.queue.qp, r.slab, r.slab_bytes, r.staging, r.staging_bytes),
        (view.qp, base, slab.len(), staging.as_mut_ptr(), STAGING)
    );
    assert_eq!(
        (r.message_bytes, r.depth, r.lanes, r.lane),
        (SLOT as u32, 3, 4, 2)
    );
    let w = &lane.write;
    assert_eq!(
        (w.queue.qp, w.slab, w.slab_bytes, w.message_bytes, w.depth),
        (view.qp, base, slab.len(), SLOT as u32, 3)
    );
    assert_eq!(w.timeout_seconds, queue::COMPLETION_TIMEOUT);
    // The verbs context posts U, the first control frame after the data.
    let verbs = lane.verbs();
    // SAFETY: the lane and its slab stay in place through the post.
    unsafe { server_uplink::post(&verbs) }.unwrap();
    let u = base.wrapping_add(DATA);
    assert_eq!(
        RECEIVES.take(),
        [(u, FRAME as u32, KEY, protocol::TLShareUplinkWorkID as u64)]
    );
    // A write's receive wait ends once the projection's channel reports
    // itself closed, checked after 1024 polls that found nothing.
    CLOSED.set(libc::ECONNRESET);
    // SAFETY: the lane's idle slots; a refused write's receives are posted,
    // each at its message's length, and waited for, and nothing is written.
    let result = unsafe { write::absorb(&lane.write, 1, 1, 1) };
    assert_eq!(result, Err(libc::ECONNRESET));
    // The table of one range, then its byte.
    let receives = [
        (base, 64 + 16, KEY, 0),
        (base.wrapping_add(SLOT), 64 + 1, KEY, 1),
    ];
    assert_eq!(RECEIVES.take(), receives);
    assert_eq!(POLLS.replace(0), queue::CHECK_POLLS);
    assert_eq!(CHECKS.take(), [channel()]);
    // The closed channel fenced the lane, which every context shares: the
    // next write posts nothing and polls nothing.
    assert!(fence.is_set() && lane.read.queue.fenced() && lane.write.queue.fenced());
    CLOSED.set(0);
    // SAFETY: as above.
    let result = unsafe { write::absorb(&lane.write, 1, 1, 1) };
    assert_eq!((result, POLLS.get()), (Err(libc::EIO), 0));
    assert!(RECEIVES.take().is_empty());
    // The stop flag ends the lane's waits before any poll, and fences the
    // lane too.
    fence.clear();
    stop.store(1, Ordering::SeqCst);
    assert!(lane.read.stop.requested() && lane.write.stop.requested());
    // SAFETY: as above.
    let result = unsafe { write::absorb(&lane.write, 1, 1, 1) };
    assert_eq!((result, POLLS.get()), (Err(libc::EINTR), 0));
    assert_eq!(RECEIVES.take(), receives);
    assert!(fence.is_set());
    stop.store(0, Ordering::SeqCst);
    assert!(!lane.read.stop.requested());
    assert!(CHECKS.take().is_empty());
}
